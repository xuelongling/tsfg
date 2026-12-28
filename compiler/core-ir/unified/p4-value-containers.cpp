// SPDX-License-Identifier: MIT
// Wave P4-2 Zero-GC Value-Plane Containers, `arena.format`, and `using` Guard Lowering.
#include "p4-value-containers-internal.h"

namespace tsfg::unified {

namespace {
using namespace tsfg::unified::p4i;

bool strHasP4Token(llvm::StringRef s) {
  return s.contains("SmallVec<") || s.contains("FixedMap<") || s.contains("FixedSet<") ||
         s.contains("BitSet<") || s.contains("ScratchMarkGuard") || s.contains("ProfilerZoneGuard") ||
         s.contains("builtin:profile_zone_") || s.contains("builtin:small_vec_new") ||
         s.contains("builtin:fixed_map_new") || s.contains("builtin:fixed_set_new") ||
         s.contains("builtin:bit_set_new");
}

bool exprHasP4(const HirExpr *e) {
  if (!e) return false;
  if (e->kind == "scratch_op" && e->op == "format") return true;
  if (strHasP4Token(e->type) || strHasP4Token(e->ownerType) || strHasP4Token(e->target)) return true;
  for (const auto &ta : e->typeArgs) if (strHasP4Token(ta)) return true;
  if (exprHasP4(e->left.get()) || exprHasP4(e->right.get()) || exprHasP4(e->cond.get()) ||
      exprHasP4(e->thenExpr.get()) || exprHasP4(e->elseExpr.get()) || exprHasP4(e->receiver.get())) return true;
  for (const auto &a : e->args) if (exprHasP4(a.get())) return true;
  for (const auto &p : e->props) if (exprHasP4(p.value.get())) return true;
  return false;
}

bool stmtsHaveP4(const std::vector<HirStmt> &stmts);
bool stmtHasP4(const HirStmt &s) {
  if (strHasP4Token(s.type)) return true;
  if (exprHasP4(s.expr.get()) || exprHasP4(s.cond.get()) || exprHasP4(s.update.get())) return true;
  if (s.init && stmtHasP4(*s.init)) return true;
  if (stmtsHaveP4(s.thenStmts) || stmtsHaveP4(s.elseStmts) || stmtsHaveP4(s.body) ||
      stmtsHaveP4(s.catchBody) || stmtsHaveP4(s.finallyBody)) return true;
  for (const auto &c : s.cases) if (exprHasP4(c.test.get()) || stmtsHaveP4(c.body)) return true;
  return false;
}
bool stmtsHaveP4(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) if (stmtHasP4(s)) return true;
  return false;
}

// ============================================================================
// Part 1: `arena.format(fmt, ...args): StringView` & `using` Guards
// ============================================================================

struct FormatChunk {
  bool isPlaceholder = false;
  std::string literal;
};

bool parseFormatTemplate(llvm::StringRef fmt, std::vector<FormatChunk> &chunks, std::string &errOut) {
  std::string cur;
  for (size_t i = 0; i < fmt.size(); ++i) {
    char c = fmt[i];
    if (c == '{') {
      if (i + 1 < fmt.size() && fmt[i + 1] == '{') {
        cur.push_back('{');
        ++i;
      } else if (i + 1 < fmt.size() && fmt[i + 1] == '}') {
        if (!cur.empty()) { chunks.push_back({false, std::move(cur)}); cur.clear(); }
        chunks.push_back({true, {}});
        ++i;
      } else {
        errOut = "invalid '{' in arena.format template (use '{}' or '{{')";
        return false;
      }
    } else if (c == '}') {
      if (i + 1 < fmt.size() && fmt[i + 1] == '}') {
        cur.push_back('}');
        ++i;
      } else {
        errOut = "invalid '}' in arena.format template (use '}}' to escape)";
        return false;
      }
    } else {
      cur.push_back(c);
    }
  }
  if (!cur.empty()) chunks.push_back({false, std::move(cur)});
  return true;
}

struct FormatArgSpec {
  std::string fmtOp;
  std::string paramTy;
  uint32_t fixedBound = 0;
  bool isStrLike = false;
};

bool classifyFormatArg(llvm::StringRef rawTy, FormatArgSpec &out) {
  std::string s = stripNullish(rawTy);
  llvm::StringRef t = llvm::StringRef(s).trim();
  if (t == "bool" || t == "boolean") { out = {"fmt_bool", "bool", 5, false}; return true; }
  if (t == "i8" || t == "i16" || t == "i32") { out = {"fmt_i64", t.str(), 11, false}; return true; }
  if (t == "u8" || t == "u16" || t == "u32") { out = {"fmt_u64", t.str(), 10, false}; return true; }
  if (t == "i64" || t == "isize") { out = {"fmt_i64", "i64", 20, false}; return true; }
  if (t == "u64" || t == "usize") { out = {"fmt_u64", "u64", 20, false}; return true; }
  if (t == "f16" || t == "f32") { out = {"fmt_f32", t.str(), 64, false}; return true; }
  if (t == "f64" || t == "number") { out = {"fmt_f64", "f64", 64, false}; return true; }
  if (t == "fx32") { out = {"fmt_fx32", "i32", 24, false}; return true; }
  if (t == "fx64") { out = {"fmt_fx64", "i64", 32, false}; return true; }
  if (t == "StringView") { out = {"fmt_str_view", "StringView", 0, true}; return true; }
  if (t == "string") { out = {"fmt_str_view", "string", 0, true}; return true; }
  return false;
}

std::string eraseGuardType(llvm::StringRef t) {
  if (t == "ScratchMarkGuard" || t == "ProfilerZoneGuard") return "u64";
  return t.str();
}

struct FormatLowerer {
  std::vector<HirFunction> synthFns;
  std::vector<HirDiagnostic> &diags;
  uint32_t seq = 0;
  std::map<std::string, std::string> zoneLiteralLabels;
  std::map<std::string, std::string> zoneLocalLabels;
  std::map<std::string, std::pair<std::string, std::string>> zoneBeginHelperByLabel;
  std::map<std::string, std::pair<std::string, std::string>> zoneEndHelperByLabel;

  std::pair<std::string, std::string> ensureZoneHelper(bool isBegin, llvm::StringRef label, const HirSpan &sp) {
    auto &cache = isBegin ? zoneBeginHelperByLabel : zoneEndHelperByLabel;
    auto it = cache.find(label.str());
    if (it != cache.end()) return it->second;
    HirFunction hf;
    const std::string tag = isBegin ? "pz_begin_" : "pz_end_";
    const std::string extSym = isBegin ? "__tsfg_p4_profile_zone_begin" : "__tsfg_p4_profile_zone_end";
    hf.id = "p4:" + tag + std::to_string(seq++);
    hf.name = "__tsfg_p4_" + tag + std::to_string(seq);
    hf.kind = "function";
    hf.returnType = isBegin ? "u64" : "void";
    hf.span = sp;
    if (!isBegin) hf.params.push_back({"tok", "u64", false, false, -1, nullptr});
    hf.body.push_back(mkVar("mk", "u64", false, mkScopeMark(sp), sp));
    hf.body.push_back(mkVar("buf", "ScratchSpan<u8>", false,
                            mkScratchAlloc("u8", mkU32(static_cast<uint32_t>(label.size()), sp), sp), sp));
    hf.body.push_back(mkVar("pos", "u32", true, mkU32(0, sp), sp));
    appendLiteralWriteStmts(hf.body, label, sp);
    hf.body.push_back(mkExprStmt(mkScratchWrite("fmt_finalize", mkLocal("buf", "ScratchSpan<u8>", sp),
                                                mkLocal("pos", "u32", sp), mkU32(0, sp), sp), sp));
    std::vector<std::unique_ptr<HirExpr>> cargs;
    if (!isBegin) cargs.push_back(mkLocal("tok", "u64", sp));
    cargs.push_back(mkLocal("buf", "ScratchSpan<u8>", sp));
    auto call = mkCall("extern:" + extSym, extSym, hf.returnType, std::move(cargs), sp);
    if (isBegin) {
      hf.body.push_back(mkVar("tok", "u64", false, std::move(call), sp));
      hf.body.push_back(mkScopeRestore("mk", sp));
      hf.body.push_back(mkRet(mkLocal("tok", "u64", sp), sp));
    } else {
      hf.body.push_back(mkExprStmt(std::move(call), sp));
      hf.body.push_back(mkScopeRestore("mk", sp));
      hf.body.push_back(mkRet(nullptr, sp));
    }
    std::pair<std::string, std::string> ref{hf.id, hf.name};
    synthFns.push_back(std::move(hf));
    cache[label.str()] = ref;
    return ref;
  }

  std::pair<std::string, std::string> ensureZoneBeginHelper(llvm::StringRef label, const HirSpan &sp) {
    return ensureZoneHelper(true, label, sp);
  }

  std::pair<std::string, std::string> ensureZoneEndHelper(llvm::StringRef label, const HirSpan &sp) {
    return ensureZoneHelper(false, label, sp);
  }

  void appendLiteralWriteStmts(std::vector<HirStmt> &body, llvm::StringRef bytes, const HirSpan &sp) {
    size_t i = 0;
    while (i < bytes.size()) {
      size_t rem = bytes.size() - i;
      if (rem >= 8) {
        uint64_t v = 0;
        std::memcpy(&v, bytes.data() + i, 8);
        body.push_back(mkAssign("pos", "u32", mkScratchWrite("write_u64_le", mkLocal("buf", "ScratchSpan<u8>", sp), mkLocal("pos", "u32", sp), mkU64(v, sp), sp), sp));
        i += 8;
      } else if (rem >= 4) {
        uint32_t v = 0;
        std::memcpy(&v, bytes.data() + i, 4);
        body.push_back(mkAssign("pos", "u32", mkScratchWrite("write_u32_le", mkLocal("buf", "ScratchSpan<u8>", sp), mkLocal("pos", "u32", sp), mkU32(v, sp), sp), sp));
        i += 4;
      } else if (rem >= 2) {
        uint16_t v = 0;
        std::memcpy(&v, bytes.data() + i, 2);
        body.push_back(mkAssign("pos", "u32", mkScratchWrite("write_u16_le", mkLocal("buf", "ScratchSpan<u8>", sp), mkLocal("pos", "u32", sp), mkInt("u16", v, sp), sp), sp));
        i += 2;
      } else {
        uint8_t v = static_cast<uint8_t>(bytes[i]);
        body.push_back(mkAssign("pos", "u32", mkScratchWrite("write_u8", mkLocal("buf", "ScratchSpan<u8>", sp), mkLocal("pos", "u32", sp), mkInt("u8", v, sp), sp), sp));
        ++i;
      }
    }
  }

  void rewriteExpr(std::unique_ptr<HirExpr> &e) {
    if (!e) return;
    e->type = eraseGuardType(e->type);
    e->ownerType = eraseGuardType(e->ownerType);
    rewriteExpr(e->left); rewriteExpr(e->right); rewriteExpr(e->cond);
    rewriteExpr(e->thenExpr); rewriteExpr(e->elseExpr); rewriteExpr(e->receiver);
    for (auto &a : e->args) rewriteExpr(a);
    for (auto &p : e->props) rewriteExpr(p.value);

    if (e->kind == "call" && (e->target == "builtin:profile_zone_begin" || e->op == "profile_zone_begin")) {
      const HirSpan sp = e->span;
      if (!e->args.empty() && e->args[0] && e->args[0]->kind == "str_lit") {
        if (e->args[0]->strVal.empty()) {
          e = mkCall("extern:__tsfg_p4_profile_zone_begin", "__tsfg_p4_profile_zone_begin",
                     "u64", mkExpr1(mkU64(0, sp)), sp);
        } else {
          auto [hid, hname] = ensureZoneBeginHelper(e->args[0]->strVal, sp);
          e = mkCall(hid, hname, "u64", {}, sp);
        }
      } else {
        std::vector<std::unique_ptr<HirExpr>> cargs;
        if (!e->args.empty() && e->args[0]) cargs.push_back(std::move(e->args[0]));
        else cargs.push_back(mkU64(0, sp));
        e = mkCall("extern:__tsfg_p4_profile_zone_begin", "__tsfg_p4_profile_zone_begin",
                   "u64", std::move(cargs), sp);
      }
      return;
    }
    if (e->kind == "call" && (e->target == "builtin:profile_zone_end" || e->op == "profile_zone_end")) {
      const HirSpan sp = e->span;
      std::string guardName;
      if (!e->args.empty() && e->args[0] && e->args[0]->kind == "local") {
        guardName = e->args[0]->name;
      }
      std::unique_ptr<HirExpr> tokExpr = (!e->args.empty() && e->args[0]) ? std::move(e->args[0]) : mkU64(0, sp);
      if (!guardName.empty()) {
        auto litIt = zoneLiteralLabels.find(guardName);
        if (litIt != zoneLiteralLabels.end() && !litIt->second.empty()) {
          auto [hid, hname] = ensureZoneEndHelper(litIt->second, sp);
          e = mkCall(hid, hname, "void", mkExpr1(std::move(tokExpr)), sp);
          return;
        }
        auto locIt = zoneLocalLabels.find(guardName);
        if (locIt != zoneLocalLabels.end()) {
          std::vector<std::unique_ptr<HirExpr>> cargs;
          cargs.push_back(std::move(tokExpr));
          cargs.push_back(mkLocal(locIt->second, "string", sp));
          e = mkCall("extern:__tsfg_p4_profile_zone_end", "__tsfg_p4_profile_zone_end",
                     "void", std::move(cargs), sp);
          return;
        }
      }
      std::vector<std::unique_ptr<HirExpr>> cargs;
      cargs.push_back(std::move(tokExpr));
      cargs.push_back(mkU64(0, sp));
      e = mkCall("extern:__tsfg_p4_profile_zone_end", "__tsfg_p4_profile_zone_end",
                 "void", std::move(cargs), sp);
      return;
    }
    if (e->kind != "scratch_op" || e->op != "format") return;

    const HirSpan sp = e->span;
    if (e->args.empty() || !e->args[0] || e->args[0]->kind != "str_lit") {
      addP4Diag(diags, "r01-format-invalid", "r01-scratch",
                "arena.format requires a compile-time string literal format template", sp);
      e = mkUndef("StringView", sp);
      return;
    }
    std::vector<FormatChunk> chunks;
    std::string fmtErr;
    if (!parseFormatTemplate(e->args[0]->strVal, chunks, fmtErr)) {
      addP4Diag(diags, "r01-format-invalid", "r01-scratch", fmtErr, sp);
      e = mkUndef("StringView", sp);
      return;
    }
    size_t phCount = 0;
    uint32_t fixedCap = 0;
    for (const auto &ch : chunks) {
      if (ch.isPlaceholder) ++phCount;
      else fixedCap += static_cast<uint32_t>(ch.literal.size());
    }
    const size_t argCount = e->args.size() - 1;
    if (phCount != argCount) {
      addP4Diag(diags, "r01-format-invalid", "r01-scratch",
                "arena.format placeholder count (" + std::to_string(phCount) +
                    ") does not match argument count (" + std::to_string(argCount) + ")", sp);
      e = mkUndef("StringView", sp);
      return;
    }
    std::vector<FormatArgSpec> specs(argCount);
    std::vector<std::unique_ptr<HirExpr>> callArgs;
    callArgs.reserve(argCount);
    for (size_t i = 0; i < argCount; ++i) {
      std::string aty = e->args[i + 1] ? e->args[i + 1]->type : "";
      if (!classifyFormatArg(aty, specs[i])) {
        addP4Diag(diags, "r01-format-invalid", "r01-scratch",
                  "arena.format unsupported argument type '" + aty + "'", sp);
        e = mkUndef("StringView", sp);
        return;
      }
      fixedCap += specs[i].fixedBound;
      callArgs.push_back(std::move(e->args[i + 1]));
    }

    HirFunction hf;
    hf.id = "p4:fmt_" + std::to_string(seq++);
    hf.name = "__tsfg_arena_fmt_" + std::to_string(seq);
    hf.kind = "function";
    hf.returnType = "StringView";
    hf.span = sp;
    std::unique_ptr<HirExpr> capExpr = mkU32(fixedCap, sp);
    for (size_t i = 0; i < argCount; ++i) {
      std::string pn = "a" + std::to_string(i);
      hf.params.push_back({pn, specs[i].paramTy, false, false, -1, nullptr});
      if (specs[i].isStrLike) {
        auto blen = std::make_unique<HirExpr>();
        blen->kind = "string_view"; blen->op = "byte_length"; blen->type = "u32";
        blen->receiver = mkLocal(pn, specs[i].paramTy, sp); blen->span = sp;
        capExpr = mkBin("+", "u32", std::move(capExpr), std::move(blen), sp);
      }
    }
    hf.body.push_back(mkVar("buf", "ScratchSpan<u8>", false, mkScratchAlloc("u8", std::move(capExpr), sp), sp));
    hf.body.push_back(mkVar("pos", "u32", true, mkU32(0, sp), sp));
    size_t ai = 0;
    for (const auto &ch : chunks) {
      if (!ch.isPlaceholder) {
        appendLiteralWriteStmts(hf.body, ch.literal, sp);
      } else {
        std::string pn = "a" + std::to_string(ai);
        hf.body.push_back(mkAssign("pos", "u32",
                                   mkScratchWrite(specs[ai].fmtOp, mkLocal("buf", "ScratchSpan<u8>", sp),
                                                  mkLocal("pos", "u32", sp), mkLocal(pn, specs[ai].paramTy, sp), sp), sp));
        ++ai;
      }
    }
    hf.body.push_back(mkExprStmt(mkScratchWrite("fmt_finalize", mkLocal("buf", "ScratchSpan<u8>", sp),
                                                mkLocal("pos", "u32", sp), mkU32(0, sp), sp), sp));
    hf.body.push_back(mkRet(mkLocal("buf", "StringView", sp), sp));
    std::string fnId = hf.id;
    std::string fnName = hf.name;
    synthFns.push_back(std::move(hf));
    e = mkCall(fnId, fnName, "StringView", std::move(callArgs), sp);
  }

  void rewriteStmts(std::vector<HirStmt> &stmts) {
    for (auto &s : stmts) {
      s.type = eraseGuardType(s.type);
      for (auto &it : s.iterTypes) it = eraseGuardType(it);
      if (s.kind == "var" && !s.name.empty() && s.expr && s.expr->kind == "call" &&
          (s.expr->target == "builtin:profile_zone_begin" || s.expr->op == "profile_zone_begin")) {
        if (!s.expr->args.empty() && s.expr->args[0]) {
          if (s.expr->args[0]->kind == "str_lit") {
            zoneLiteralLabels[s.name] = s.expr->args[0]->strVal;
            zoneLocalLabels.erase(s.name);
          } else if (s.expr->args[0]->kind == "local") {
            zoneLocalLabels[s.name] = s.expr->args[0]->name;
            zoneLiteralLabels.erase(s.name);
          }
        }
      }
      rewriteExpr(s.expr); rewriteExpr(s.cond); rewriteExpr(s.update);
      if (s.init) {
        std::vector<HirStmt> tmp;
        tmp.push_back(std::move(*s.init));
        rewriteStmts(tmp);
        *s.init = std::move(tmp[0]);
      }
      rewriteStmts(s.thenStmts); rewriteStmts(s.elseStmts); rewriteStmts(s.body);
      rewriteStmts(s.catchBody); rewriteStmts(s.finallyBody);
      for (auto &c : s.cases) { rewriteExpr(c.test); rewriteStmts(c.body); }
    }
  }
};


} // namespace

namespace p4i {

bool P4Lowerer::isContainerNewExpr(const HirExpr *e, std::string &typeOut) const {
    if (!e) return false;
    if (e->kind == "call" &&
        (e->target == "builtin:small_vec_new" || e->target == "builtin:fixed_map_new" ||
         e->target == "builtin:fixed_set_new" || e->target == "builtin:bit_set_new")) {
      typeOut = stripNullish(e->type);
      return true;
    }
    if (e->kind == "new") {
      std::string k; std::vector<std::string> ta; int64_t cap = 0; bool ok = false;
      if (parseP4ContainerType(stripNullish(e->type), k, ta, cap, ok)) {
        typeOut = stripNullish(e->type);
        return true;
      }
    }
    return false;
  }

void P4Lowerer::scanLocalEscapeExpr(const HirExpr *e, const std::string &name, bool isDirectRecv,
                           bool isBitSetArg, bool &escaped,
                           std::set<std::string> &bitSetPeers,
                           const std::map<std::string, const P4ContainerInfo *> &cands,
                           bool unsafeBranch) const {
    if (!e || escaped) return;
    if (e->kind == "local" && e->name == name) {
      if (!isDirectRecv && !isBitSetArg) { escaped = true; }
      return;
    }
    if (e->kind == "method_call" && e->receiver && e->receiver->kind == "local") {
      bool isBsOp = (e->op == "union_with" || e->op == "unionWith" || e->op == "intersect_with" ||
                     e->op == "intersectWith" || e->op == "difference_with" || e->op == "differenceWith");
      if (e->receiver->name == name) {
        if (e->name == "readSpan" || e->op == "readSpan") { escaped = true; return; }
        if (unsafeBranch && (e->op == "set" || e->op == "add" || e->op == "delete" || e->op == "push" || e->op == "pop" ||
                             e->op == "clear" || e->op == "toggle" || e->op == "reset" || isBsOp)) {
          escaped = true; return;
        }
        auto selfIt = cands.find(name);
        for (size_t i = 0; i < e->args.size(); ++i) {
          if (isBsOp && i == 0 && e->args[i] && e->args[i]->kind == "local") {
            auto pit = cands.find(e->args[i]->name);
            if (pit != cands.end() && selfIt != cands.end() &&
                pit->second->kind == "BitSet" && pit->second->cap == selfIt->second->cap) {
              bitSetPeers.insert(e->args[i]->name);
              continue;
            }
            escaped = true;
            return;
          }
          scanLocalEscapeExpr(e->args[i].get(), name, false, false, escaped, bitSetPeers, cands, unsafeBranch);
        }
        return;
      }
      if (isBsOp && !e->args.empty() && e->args[0] && e->args[0]->kind == "local" && e->args[0]->name == name) {
        auto recvIt = cands.find(e->receiver->name);
        auto selfIt = cands.find(name);
        if (recvIt != cands.end() && selfIt != cands.end() &&
            recvIt->second->kind == "BitSet" && selfIt->second->kind == "BitSet" &&
            recvIt->second->cap == selfIt->second->cap) {
          bitSetPeers.insert(e->receiver->name);
          for (size_t i = 1; i < e->args.size(); ++i) {
            scanLocalEscapeExpr(e->args[i].get(), name, false, false, escaped, bitSetPeers, cands, unsafeBranch);
          }
          return;
        }
      }
    }
    if (e->kind == "prop_get" && e->receiver && e->receiver->kind == "local" && e->receiver->name == name) {
      return;
    }
    if (e->kind == "assign" && e->left && e->left->kind == "local" && e->left->name == name) {
      escaped = true; return;
    }
    if (e->kind == "assign") {
      // Allow direct mutating call on RHS (`x = sv.pop()` / `ok = fm.delete(k)`), but not nested sub-expressions.
      scanLocalEscapeExpr(e->left.get(), name, false, false, escaped, bitSetPeers, cands, true);
      scanLocalEscapeExpr(e->right.get(), name, false, false, escaped, bitSetPeers, cands, unsafeBranch);
      return;
    }
    // Mutating container calls nested inside compound expressions (`return t + sv.pop()`) are not lowered by Path 2.
    scanLocalEscapeExpr(e->left.get(), name, false, false, escaped, bitSetPeers, cands, true);
    scanLocalEscapeExpr(e->right.get(), name, false, false, escaped, bitSetPeers, cands, true);
    scanLocalEscapeExpr(e->cond.get(), name, false, false, escaped, bitSetPeers, cands, true);
    scanLocalEscapeExpr(e->thenExpr.get(), name, false, false, escaped, bitSetPeers, cands, true);
    scanLocalEscapeExpr(e->elseExpr.get(), name, false, false, escaped, bitSetPeers, cands, true);
    scanLocalEscapeExpr(e->receiver.get(), name, false, false, escaped, bitSetPeers, cands, true);
    for (const auto &a : e->args) scanLocalEscapeExpr(a.get(), name, false, false, escaped, bitSetPeers, cands, true);
    for (const auto &p : e->props) scanLocalEscapeExpr(p.value.get(), name, false, false, escaped, bitSetPeers, cands, true);
  }

void P4Lowerer::scanLocalEscapeStmt(const HirStmt &s, const std::string &name,
                            bool &escaped, std::set<std::string> &bitSetPeers,
                            const std::map<std::string, const P4ContainerInfo *> &cands,
                            bool &returnsStrViewShadow) const {
    (void)returnsStrViewShadow;
    {
      if (escaped) return;
      if (s.kind == "var" && s.name == name) { escaped = true; return; }
      const bool exprUnsafe = !(s.kind == "expr" || s.kind == "var");
      scanLocalEscapeExpr(s.expr.get(), name, false, false, escaped, bitSetPeers, cands, exprUnsafe);
      scanLocalEscapeExpr(s.cond.get(), name, false, false, escaped, bitSetPeers, cands, s.kind == "while" || s.kind == "for" || s.kind == "do_while");
      scanLocalEscapeExpr(s.update.get(), name, false, false, escaped, bitSetPeers, cands, true);
      if (s.init) scanLocalEscapeStmt(*s.init, name, escaped, bitSetPeers, cands, returnsStrViewShadow);
      scanLocalEscapeStmts(s.thenStmts, name, escaped, bitSetPeers, cands, returnsStrViewShadow);
      scanLocalEscapeStmts(s.elseStmts, name, escaped, bitSetPeers, cands, returnsStrViewShadow);
      scanLocalEscapeStmts(s.body, name, escaped, bitSetPeers, cands, returnsStrViewShadow);
      scanLocalEscapeStmts(s.catchBody, name, escaped, bitSetPeers, cands, returnsStrViewShadow);
      scanLocalEscapeStmts(s.finallyBody, name, escaped, bitSetPeers, cands, returnsStrViewShadow);
      for (const auto &c : s.cases) {
        scanLocalEscapeExpr(c.test.get(), name, false, false, escaped, bitSetPeers, cands, true);
        scanLocalEscapeStmts(c.body, name, escaped, bitSetPeers, cands, returnsStrViewShadow);
      }
    }
}

void P4Lowerer::scanLocalEscapeStmts(const std::vector<HirStmt> &stmts, const std::string &name,
                            bool &escaped, std::set<std::string> &bitSetPeers,
                            const std::map<std::string, const P4ContainerInfo *> &cands,
                            bool &returnsStrViewShadow) const {
  for (const auto &s : stmts) {
    if (escaped) return;
    scanLocalEscapeStmt(s, name, escaped, bitSetPeers, cands, returnsStrViewShadow);
  }
}

std::string P4Lowerer::normOp(llvm::StringRef op, llvm::StringRef name) {
    llvm::StringRef s = !op.empty() ? op : name;
    if (s == "keyAt") return "key_at";
    if (s == "valueAt") return "value_at";
    if (s == "slotCount") return "slot_count";
    if (s == "nextSetBit") return "next_set_bit";
    if (s == "unionWith") return "union_with";
    if (s == "intersectWith") return "intersect_with";
    if (s == "differenceWith") return "difference_with";
    return s.str();
  }

void P4Lowerer::rewriteExprPath1(std::unique_ptr<HirExpr> &e) {
    if (!e) return;
    const HirSpan sp = e->span;
    std::string cType;
    if (isContainerNewExpr(e.get(), cType)) {
      if (const P4ContainerInfo *ci = ensureContainerType(cType, sp)) {
        std::string id = ensureStructNewHelper(*ci, sp);
        e = mkCall(id, "__tsfg_p4_new_" + ci->synthTypeName, ci->synthTypeId, {}, sp);
        return;
      }
    }
    if (const P4ContainerInfo *ci = ensureContainerType(e->type, e->span)) {
      e->type = ci->synthTypeId;
    }
    if (const P4ContainerInfo *ci = ensureContainerType(e->ownerType, e->span)) {
      e->ownerType = ci->synthTypeId;
    }
    // Note: save original raw ownerType before rewriting receiver!
    std::string rawOwner = e->receiver ? stripNullish(e->receiver->type) : "";
    rewriteExprPath1(e->left); rewriteExprPath1(e->right); rewriteExprPath1(e->cond);
    rewriteExprPath1(e->thenExpr); rewriteExprPath1(e->elseExpr); rewriteExprPath1(e->receiver);
    for (auto &a : e->args) rewriteExprPath1(a);
    for (auto &p : e->props) rewriteExprPath1(p.value);
    const P4ContainerInfo *ci = nullptr;
    if (!rawOwner.empty()) {
      auto it = containers.find(rawOwner);
      if (it != containers.end()) ci = &it->second;
    }
    if (!ci && e->receiver) {
      for (const auto &[k, info] : containers) {
        if (e->receiver->type == info.synthTypeId) { ci = &info; break; }
      }
    }
    if (!ci) return;
    if (e->kind == "prop_get") {
      if (ci->kind == "SmallVec" && e->name == "length") {
        e = mkPropGet(std::move(e->receiver), ci->synthTypeId, "len", 1, "u32", sp);
      } else if ((ci->kind == "FixedMap" || ci->kind == "FixedSet") && e->name == "size") {
        e = mkPropGet(std::move(e->receiver), ci->synthTypeId, "size", ci->kind == "FixedMap" ? 3 : 2, "u32", sp);
      } else if (e->name == "capacity") {
        e = mkU32(ci->cap, sp);
      }
    } else if (e->kind == "method_call") {
      std::string op = normOp(e->op, e->name);
      if (op == "slot_count") { e = mkU32(ci->cap, sp); return; }
      if (ci->kind == "SmallVec" && op == "readSpan") {
        // Inline readSpan at call site so the returned borrow stays alive in the caller's frame.
        std::string dataTy = "FixedArray<" + ci->elemOrKey + "," + std::to_string(ci->cap) + ">";
        auto spE = std::make_unique<HirExpr>();
        spE->kind = "read_span";
        spE->type = "ReadSpan<" + ci->elemOrKey + ">";
        spE->receiver = mkPropGet(cloneExpr(e->receiver.get()), ci->synthTypeId, "data", 0, dataTy, sp);
        spE->args.push_back(mkU32(0, sp));
        spE->args.push_back(mkPropGet(std::move(e->receiver), ci->synthTypeId, "len", 1, "u32", sp));
        spE->span = sp;
        e = std::move(spE);
        return;
      }
      std::string hid = ensureStructMethod(*ci, op, sp);
      std::vector<std::unique_ptr<HirExpr>> cargs;
      cargs.push_back(std::move(e->receiver));
      for (auto &a : e->args) cargs.push_back(std::move(a));
      std::string retTy = e->type;
      e = mkCall(hid, "__tsfg_p4_" + op, retTy, std::move(cargs), sp);
    }
  }

void P4Lowerer::rewriteBlock(std::vector<HirStmt> &stmts, bool allowScratch, bool inTry,
                    std::map<std::string, ScratchLocal> &activeScratch,
                    std::vector<std::string> &fnMarks,
                    std::vector<std::string> &breakMarks,
                    std::vector<std::string> &continueMarks,
                    std::vector<std::string> &throwMarks,
                    std::vector<std::pair<std::string, bool>> &markOrder) {
    // 1. Identify non-escaping local container candidates in this block (when `allowScratch && !inTry`).
    std::map<std::string, const P4ContainerInfo *> cands;
    if (allowScratch && !inTry) {
      for (size_t i = 0; i < stmts.size(); ++i) {
        if (stmts[i].kind != "var" || stmts[i].name.empty() || !stmts[i].expr) continue;
        std::string cType;
        if (!isContainerNewExpr(stmts[i].expr.get(), cType)) continue;
        const P4ContainerInfo *ci = ensureContainerType(cType, stmts[i].span);
        if (!ci) continue;
        if (ci->kind == "SmallVec" && !leavesSupportScratch(ci->valLeaves)) continue;
        if (ci->kind == "FixedMap" && (!leavesSupportScratch(ci->valLeaves) || scratchElemKindFromType(normalizeKeyScalar(ci->elemOrKey)) < 0 || scratchElemKindFromType(normalizeKeyScalar(ci->elemOrKey)) == SCRATCH_ELEM_F16)) continue;
        if (ci->kind == "FixedSet" && (scratchElemKindFromType(normalizeKeyScalar(ci->elemOrKey)) < 0 || scratchElemKindFromType(normalizeKeyScalar(ci->elemOrKey)) == SCRATCH_ELEM_F16)) continue;
        if (ci->kind == "FixedMap" && ci->valLeaves.size() > 8) continue;
        if (ci->kind == "SmallVec" && ci->valLeaves.size() > 8) continue;
        cands[stmts[i].name] = ci;
      }
      // Fixed-point escape pruning (including BitSet peer checks).
      bool changed = true;
      while (changed) {
        changed = false;
        for (auto it = cands.begin(); it != cands.end(); ) {
          bool escaped = false;
          std::set<std::string> peers;
          bool dummy = false;
          for (size_t i = 0; i < stmts.size(); ++i) {
            if (stmts[i].kind == "var" && stmts[i].name == it->first) {
              for (size_t j = i + 1; j < stmts.size(); ++j) {
                scanLocalEscapeStmt(stmts[j], it->first, escaped, peers, cands, dummy);
              }
              break;
            }
          }
          for (const auto &pn : peers) {
            if (!cands.count(pn)) { escaped = true; break; }
          }
          if (escaped) { it = cands.erase(it); changed = true; }
          else ++it;
        }
      }
    }

    // 2. Rewrite each statement in order.
    std::vector<HirStmt> out;
    std::vector<std::string> blockMarks;
    std::vector<std::string> localUserMarks;
    std::set<std::string> justRestored;
    auto findSL = [&](llvm::StringRef n) -> ScratchLocal * {
      auto it = activeScratch.find(n.str());
      return it != activeScratch.end() ? &it->second : nullptr;
    };

    auto rewriteScratchPureExpr = [&](auto &&self, std::unique_ptr<HirExpr> &e) -> void {
      if (!e) return;
      if (e->kind == "prop_get" && e->receiver && e->receiver->kind == "local") {
        if (ScratchLocal *sl = findSL(e->receiver->name)) {
          if (e->name == "length" || e->name == "size") { e = mkLocal(sl->lenOrSizeName, "u32", e->span); return; }
          if (e->name == "capacity") { e = mkU32(sl->info->cap, e->span); return; }
        }
      }
      if (e->kind == "method_call" && e->receiver && e->receiver->kind == "local") {
        if (ScratchLocal *sl = findSL(e->receiver->name)) {
          const HirSpan sp = e->span;
          std::string op = normOp(e->op, e->name);
          for (auto &a : e->args) self(self, a);
          if (op == "slot_count") { e = mkU32(sl->info->cap, sp); return; }
          if (sl->info->kind == "SmallVec" && op == "get") {
            std::vector<HirStmt> dummy;
            std::string fnId = "p4:svget_" + sl->info->synthTypeName;
            if (createdHelpers.insert(fnId).second) {
              HirFunction hf; hf.id = fnId; hf.name = "__tsfg_p4_svget"; hf.kind = "function";
              hf.returnType = sl->info->elemOrKey; hf.span = sp;
              for (size_t i = 0; i < sl->info->valLeaves.size(); ++i) {
                hf.params.push_back({"d" + std::to_string(i), "ScratchSpan<" + sl->info->valLeaves[i].scalar + ">", false, false, -1, nullptr});
              }
              hf.params.push_back({"len", "u32", false, false, -1, nullptr});
              hf.params.push_back({"i", "u32", false, false, -1, nullptr});
              hf.body.push_back(mkIf(mkBin(">=", "bool", mkLocal("i", "u32", sp), mkLocal("len", "u32", sp), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
              size_t cur = 0;
              hf.body.push_back(mkRet(mkReconstructValue(prog, sl->info->elemOrKey, sl->info->valLeaves, cur, [&](const LeafDesc &lf) {
                size_t li = &lf - sl->info->valLeaves.data();
                return mkElemGet(mkLocal("d" + std::to_string(li), "ScratchSpan<" + lf.scalar + ">", sp), mkLocal("i", "u32", sp), lf.scalar, sp);
              }, sp), sp));
              helpers.push_back(std::move(hf));
            }
            std::vector<std::unique_ptr<HirExpr>> cargs;
            for (size_t i = 0; i < sl->dataSpanNames.size(); ++i) {
              cargs.push_back(mkLocal(sl->dataSpanNames[i], "ScratchSpan<" + sl->info->valLeaves[i].scalar + ">", sp));
            }
            cargs.push_back(mkLocal(sl->lenOrSizeName, "u32", sp));
            cargs.push_back(std::move(e->args[0]));
            e = mkCall(fnId, "__tsfg_p4_svget", sl->info->elemOrKey, std::move(cargs), sp);
            return;
          }
          if ((sl->info->kind == "FixedMap" || sl->info->kind == "FixedSet") &&
              (op == "get" || op == "has" || op == "key_at" || op == "value_at")) {
            std::string hid = ensureScratchMapSetHelper(*sl->info, op, sp);
            std::vector<std::unique_ptr<HirExpr>> cargs;
            cargs.push_back(mkLocal(sl->statesName, "ScratchSpan<u8>", sp));
            cargs.push_back(mkLocal(sl->keysName, "ScratchSpan<" + normalizeKeyScalar(sl->info->elemOrKey) + ">", sp));
            if (sl->info->kind == "FixedMap" && (op == "get" || op == "value_at")) {
              for (size_t i = 0; i < sl->dataSpanNames.size(); ++i) {
                cargs.push_back(mkLocal(sl->dataSpanNames[i], "ScratchSpan<" + sl->info->valLeaves[i].scalar + ">", sp));
              }
            }
            for (auto &a : e->args) cargs.push_back(std::move(a));
            e = mkCall(hid, "__tsfg_p4_sm_" + op, e->type, std::move(cargs), sp);
            return;
          }
          if (sl->info->kind == "BitSet" && (op == "has" || op == "count" || op == "next_set_bit")) {
            std::string hid = ensureScratchBitSetHelper(*sl->info, op, sp);
            std::vector<std::unique_ptr<HirExpr>> cargs;
            cargs.push_back(mkLocal(sl->dataSpanNames[0], "ScratchSpan<u64>", sp));
            for (auto &a : e->args) cargs.push_back(std::move(a));
            e = mkCall(hid, "__tsfg_p4_sb_" + op, e->type, std::move(cargs), sp);
            return;
          }
        }
      }
      self(self, e->left); self(self, e->right); self(self, e->cond);
      self(self, e->thenExpr); self(self, e->elseExpr); self(self, e->receiver);
      for (auto &a : e->args) self(self, a);
      for (auto &p : e->props) self(self, p.value);
      rewriteExprPath1(e);
    };

    auto tryEmitScratchMutCall = [&](const HirExpr *mc, const std::string &resTarget, const std::string &resTy,
                                     bool isVarDecl, const HirSpan &sp) -> bool {
      if (!mc || mc->kind != "method_call" || !mc->receiver || mc->receiver->kind != "local") return false;
      ScratchLocal *sl = findSL(mc->receiver->name);
      if (!sl) return false;
      std::string op = normOp(mc->op, mc->name);
      std::vector<std::unique_ptr<HirExpr>> mArgs;
      for (const auto &a : mc->args) { auto ca = cloneExpr(a.get()); rewriteScratchPureExpr(rewriteScratchPureExpr, ca); mArgs.push_back(std::move(ca)); }

      if (sl->info->kind == "SmallVec") {
        if (op == "push") {
          std::string tv = "__p4_t_" + std::to_string(tmpSeq++);
          out.push_back(mkVar(tv, sl->info->elemOrKey, false, std::move(mArgs[0]), sp));
          out.push_back(mkIf(mkBin(">=", "bool", mkLocal(sl->lenOrSizeName, "u32", sp), mkU32(sl->info->cap, sp), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
          for (size_t i = 0; i < sl->info->valLeaves.size(); ++i) {
            const auto &lf = sl->info->valLeaves[i];
            auto lv = mkLeafRead(prog, mkLocal(tv, sl->info->elemOrKey, sp), sl->info->elemOrKey, lf.path, sp);
            out.push_back(mkExprStmt(mkElemSet(mkLocal(sl->dataSpanNames[i], "ScratchSpan<" + lf.scalar + ">", sp),
                                               mkLocal(sl->lenOrSizeName, "u32", sp), std::move(lv), lf.scalar, sp), sp));
          }
          out.push_back(mkAssign(sl->lenOrSizeName, "u32", mkBin("+", "u32", mkLocal(sl->lenOrSizeName, "u32", sp), mkU32(1, sp), sp), sp));
          return true;
        }
        if (op == "pop") {
          out.push_back(mkIf(mkBin("===", "bool", mkLocal(sl->lenOrSizeName, "u32", sp), mkU32(0, sp), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
          out.push_back(mkAssign(sl->lenOrSizeName, "u32", mkBin("-", "u32", mkLocal(sl->lenOrSizeName, "u32", sp), mkU32(1, sp), sp), sp));
          if (!resTarget.empty()) {
            size_t cur = 0;
            auto rv = mkReconstructValue(prog, sl->info->elemOrKey, sl->info->valLeaves, cur, [&](const LeafDesc &lf) {
              size_t li = &lf - sl->info->valLeaves.data();
              return mkElemGet(mkLocal(sl->dataSpanNames[li], "ScratchSpan<" + lf.scalar + ">", sp),
                               mkLocal(sl->lenOrSizeName, "u32", sp), lf.scalar, sp);
            }, sp);
            out.push_back(isVarDecl ? mkVar(resTarget, resTy, false, std::move(rv), sp) : mkAssign(resTarget, resTy, std::move(rv), sp));
          }
          return true;
        }
        if (op == "set") {
          std::string iv = "__p4_i_" + std::to_string(tmpSeq++);
          std::string tv = "__p4_t_" + std::to_string(tmpSeq++);
          out.push_back(mkVar(iv, "u32", false, std::move(mArgs[0]), sp));
          out.push_back(mkVar(tv, sl->info->elemOrKey, false, std::move(mArgs[1]), sp));
          out.push_back(mkIf(mkBin(">=", "bool", mkLocal(iv, "u32", sp), mkLocal(sl->lenOrSizeName, "u32", sp), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
          for (size_t i = 0; i < sl->info->valLeaves.size(); ++i) {
            const auto &lf = sl->info->valLeaves[i];
            auto lv = mkLeafRead(prog, mkLocal(tv, sl->info->elemOrKey, sp), sl->info->elemOrKey, lf.path, sp);
            out.push_back(mkExprStmt(mkElemSet(mkLocal(sl->dataSpanNames[i], "ScratchSpan<" + lf.scalar + ">", sp),
                                               mkLocal(iv, "u32", sp), std::move(lv), lf.scalar, sp), sp));
          }
          return true;
        }
        if (op == "clear") {
          out.push_back(mkAssign(sl->lenOrSizeName, "u32", mkU32(0, sp), sp));
          return true;
        }
      } else if (sl->info->kind == "FixedMap" || sl->info->kind == "FixedSet") {
        const bool isMap = (sl->info->kind == "FixedMap");
        if (op == "set" || op == "add" || op == "delete") {
          std::string hid = ensureScratchMapSetHelper(*sl->info, op, sp);
          std::vector<std::unique_ptr<HirExpr>> cargs;
          cargs.push_back(mkLocal(sl->statesName, "ScratchSpan<u8>", sp));
          cargs.push_back(mkLocal(sl->keysName, "ScratchSpan<" + normalizeKeyScalar(sl->info->elemOrKey) + ">", sp));
          if (isMap && (op == "set" || op == "delete")) {
            for (size_t i = 0; i < sl->dataSpanNames.size(); ++i) {
              cargs.push_back(mkLocal(sl->dataSpanNames[i], "ScratchSpan<" + sl->info->valLeaves[i].scalar + ">", sp));
            }
          }
          cargs.push_back(std::move(mArgs[0]));
          if (isMap && op == "set") {
            std::string tv = "__p4_mv_" + std::to_string(tmpSeq++);
            out.push_back(mkVar(tv, sl->info->valTy, false, std::move(mArgs[1]), sp));
            for (const auto &lf : sl->info->valLeaves) {
              cargs.push_back(mkLeafRead(prog, mkLocal(tv, sl->info->valTy, sp), sl->info->valTy, lf.path, sp));
            }
          }
          std::string rv = !resTarget.empty() && isVarDecl ? resTarget : ("__p4_rb_" + std::to_string(tmpSeq++));
          out.push_back(mkVar(rv, "bool", false, mkCall(hid, "__tsfg_p4_sm_" + op, "bool", std::move(cargs), sp), sp));
          auto delta = (op == "delete") ? mkBin("-", "u32", mkLocal(sl->lenOrSizeName, "u32", sp), mkU32(1, sp), sp)
                                        : mkBin("+", "u32", mkLocal(sl->lenOrSizeName, "u32", sp), mkU32(1, sp), sp);
          out.push_back(mkIf(mkLocal(rv, "bool", sp), mkStmt1(mkAssign(sl->lenOrSizeName, "u32", std::move(delta), sp)), {}, sp));
          if (!resTarget.empty() && !isVarDecl) out.push_back(mkAssign(resTarget, resTy, mkLocal(rv, "bool", sp), sp));
          return true;
        }
        if (op == "clear") {
          std::string hid = ensureScratchMapSetHelper(*sl->info, "clear", sp);
          out.push_back(mkExprStmt(mkCall(hid, "__tsfg_p4_sm_clear", "void", mkExpr1(mkLocal(sl->statesName, "ScratchSpan<u8>", sp)), sp), sp));
          out.push_back(mkAssign(sl->lenOrSizeName, "u32", mkU32(0, sp), sp));
          return true;
        }
      } else if (sl->info->kind == "BitSet") {
        if (op == "set" || op == "clear" || op == "toggle" || op == "reset" ||
            op == "union_with" || op == "intersect_with" || op == "difference_with") {
          std::string hid = ensureScratchBitSetHelper(*sl->info, op, sp);
          std::vector<std::unique_ptr<HirExpr>> cargs;
          cargs.push_back(mkLocal(sl->dataSpanNames[0], "ScratchSpan<u64>", sp));
          if (op == "union_with" || op == "intersect_with" || op == "difference_with") {
            ScratchLocal *osl = (!mc->args.empty() && mc->args[0] && mc->args[0]->kind == "local") ? findSL(mc->args[0]->name) : nullptr;
            if (!osl) return false;
            cargs.push_back(mkLocal(osl->dataSpanNames[0], "ScratchSpan<u64>", sp));
          } else if (op != "reset") {
            cargs.push_back(std::move(mArgs[0]));
          }
          out.push_back(mkExprStmt(mkCall(hid, "__tsfg_p4_sb_" + op, "void", std::move(cargs), sp), sp));
          return true;
        }
      }
      return false;
    };

    auto emitRestores = [&](const std::vector<std::string> &marks, const HirSpan &sp) {
      for (auto it = marks.rbegin(); it != marks.rend(); ++it) {
        if (!justRestored.count(*it)) out.push_back(mkScopeRestore(*it, sp));
      }
    };

    for (auto &s : stmts) {
      const HirSpan sp = s.span;
      const bool isUserRestore = (s.kind == "expr" && s.expr && s.expr->kind == "scratch_op" &&
                                  s.expr->op == "scope_restore" && s.expr->receiver &&
                                  s.expr->receiver->kind == "local");
      const bool isUserMark = (s.kind == "var" && s.expr && s.expr->kind == "scratch_op" &&
                               s.expr->op == "scope_mark" && !s.name.empty());
      if (isUserRestore) {
        const std::string &target = s.expr->receiver->name;
        for (size_t mi = markOrder.size(); mi-- > 0;) {
          if (markOrder[mi].first == target) {
            for (size_t j = markOrder.size(); j-- > mi + 1;) {
              if (markOrder[j].second && !justRestored.count(markOrder[j].first)) {
                out.push_back(mkScopeRestore(markOrder[j].first, sp));
                justRestored.insert(markOrder[j].first);
              }
            }
            break;
          }
        }
        out.push_back(std::move(s));
        continue;
      }
      const bool isControlExit = (s.kind == "return" || s.kind == "throw" ||
                                  s.kind == "break" || s.kind == "continue");
      if (!isControlExit) justRestored.clear();
      if (isUserMark) {
        markOrder.push_back({s.name, false});
        localUserMarks.push_back(s.name);
      }
      auto cit = (s.kind == "var") ? cands.find(s.name) : cands.end();
      if (cit != cands.end()) {
        const P4ContainerInfo *ci = cit->second;
        ScratchLocal sl;
        sl.varName = s.name;
        sl.info = ci;
        sl.markName = "__p4_mk_" + s.name + "_" + std::to_string(tmpSeq++);
        out.push_back(mkVar(sl.markName, "u64", false, mkScopeMark(sp), sp));
        blockMarks.push_back(sl.markName);
        fnMarks.push_back(sl.markName);
        breakMarks.push_back(sl.markName);
        continueMarks.push_back(sl.markName);
        throwMarks.push_back(sl.markName);
        markOrder.push_back({sl.markName, true});
        if (ci->kind == "SmallVec") {
          sl.lenOrSizeName = "__p4_len_" + s.name + "_" + std::to_string(tmpSeq++);
          out.push_back(mkVar(sl.lenOrSizeName, "u32", true, mkU32(0, sp), sp));
          for (size_t i = 0; i < ci->valLeaves.size(); ++i) {
            std::string sn = "__p4_sd_" + s.name + "_" + std::to_string(i) + "_" + std::to_string(tmpSeq++);
            out.push_back(mkVar(sn, "ScratchSpan<" + ci->valLeaves[i].scalar + ">", false,
                                mkScratchAlloc(ci->valLeaves[i].scalar, mkU32(ci->cap, sp), sp), sp));
            sl.dataSpanNames.push_back(sn);
          }
        } else if (ci->kind == "FixedMap" || ci->kind == "FixedSet") {
          sl.lenOrSizeName = "__p4_sz_" + s.name + "_" + std::to_string(tmpSeq++);
          sl.statesName = "__p4_st_" + s.name + "_" + std::to_string(tmpSeq++);
          sl.keysName = "__p4_ks_" + s.name + "_" + std::to_string(tmpSeq++);
          out.push_back(mkVar(sl.lenOrSizeName, "u32", true, mkU32(0, sp), sp));
          out.push_back(mkVar(sl.statesName, "ScratchSpan<u8>", false, mkScratchAlloc("u8", mkU32(ci->cap, sp), sp), sp));
          std::string kt = normalizeKeyScalar(ci->elemOrKey);
          out.push_back(mkVar(sl.keysName, "ScratchSpan<" + kt + ">", false, mkScratchAlloc(kt, mkU32(ci->cap, sp), sp), sp));
          if (ci->kind == "FixedMap") {
            for (size_t i = 0; i < ci->valLeaves.size(); ++i) {
              std::string vn = "__p4_vd_" + s.name + "_" + std::to_string(i) + "_" + std::to_string(tmpSeq++);
              out.push_back(mkVar(vn, "ScratchSpan<" + ci->valLeaves[i].scalar + ">", false,
                                  mkScratchAlloc(ci->valLeaves[i].scalar, mkU32(ci->cap, sp), sp), sp));
              sl.dataSpanNames.push_back(vn);
            }
          }
        } else { // BitSet
          std::string wn = "__p4_bs_" + s.name + "_" + std::to_string(tmpSeq++);
          out.push_back(mkVar(wn, "ScratchSpan<u64>", false, mkScratchAlloc("u64", mkU32(ci->wordCount, sp), sp), sp));
          sl.dataSpanNames.push_back(wn);
        }
        activeScratch[s.name] = std::move(sl);
        continue;
      }

      if (s.kind == "expr" && s.expr && tryEmitScratchMutCall(s.expr.get(), "", "", false, sp)) continue;
      if (s.kind == "var" && s.expr && tryEmitScratchMutCall(s.expr.get(), s.name, s.type, true, sp)) continue;
      if (s.kind == "expr" && s.expr && s.expr->kind == "assign" && s.expr->left && s.expr->left->kind == "local" &&
          tryEmitScratchMutCall(s.expr->right.get(), s.expr->left->name, s.expr->left->type, false, sp)) continue;
      if (s.kind == "return" && s.expr && s.expr->kind == "method_call" && s.expr->receiver &&
          s.expr->receiver->kind == "local" && findSL(s.expr->receiver->name)) {
        std::string op = normOp(s.expr->op, s.expr->name);
        if (op == "pop" || op == "add" || op == "delete") {
          std::string rv = "__p4_ret_" + std::to_string(tmpSeq++);
          if (tryEmitScratchMutCall(s.expr.get(), rv, s.expr->type, true, sp)) {
            emitRestores(fnMarks, sp);
            out.push_back(mkRet(mkLocal(rv, s.expr->type, sp), sp));
            continue;
          }
        }
      }

      if (const P4ContainerInfo *ci = ensureContainerType(s.type, sp)) s.type = ci->synthTypeId;
      for (auto &it : s.iterTypes) { if (const P4ContainerInfo *ci = ensureContainerType(it, sp)) it = ci->synthTypeId; }
      rewriteScratchPureExpr(rewriteScratchPureExpr, s.expr);
      rewriteScratchPureExpr(rewriteScratchPureExpr, s.cond);
      rewriteScratchPureExpr(rewriteScratchPureExpr, s.update);
      if (s.init) {
        std::vector<HirStmt> tmp; tmp.push_back(std::move(*s.init));
        std::vector<std::string> noFn, noBrk, noCont, noThr;
        std::vector<std::pair<std::string, bool>> noOrder;
        rewriteBlock(tmp, false, inTry, activeScratch, noFn, noBrk, noCont, noThr, noOrder);
        *s.init = std::move(tmp[0]);
      }

      if (s.kind == "return" || s.kind == "throw") {
        // Evaluate return/throw expr into a temp before rewinding arena marks!
        if (s.kind == "return" && s.expr && !fnMarks.empty()) {
          std::string rv = "__p4_ret_" + std::to_string(tmpSeq++);
          std::string retTy = s.expr->type;
          out.push_back(mkVar(rv, retTy, false, std::move(s.expr), sp));
          emitRestores(fnMarks, sp);
          out.push_back(mkRet(mkLocal(rv, retTy, sp), sp));
          justRestored.clear();
          continue;
        }
        if (s.kind == "throw") {
          if (s.expr && !throwMarks.empty()) {
            std::string tv = "__p4_thr_" + std::to_string(tmpSeq++);
            std::string thrTy = s.expr->type.empty() ? "unknown" : s.expr->type;
            out.push_back(mkVar(tv, thrTy, false, std::move(s.expr), sp));
            emitRestores(throwMarks, sp);
            s.expr = mkLocal(tv, thrTy, sp);
          } else {
            emitRestores(throwMarks, sp);
          }
          justRestored.clear();
          out.push_back(std::move(s));
          continue;
        }
        emitRestores(fnMarks, sp);
        justRestored.clear();
        out.push_back(std::move(s));
        continue;
      }
      if (s.kind == "break") {
        emitRestores(breakMarks, sp);
        justRestored.clear();
        out.push_back(std::move(s));
        continue;
      }
      if (s.kind == "continue") {
        emitRestores(continueMarks, sp);
        justRestored.clear();
        out.push_back(std::move(s));
        continue;
      }

      const bool childInTry = inTry || (s.kind == "try");
      const bool hasTryHandler = (s.kind == "try") && (s.hasCatch || !s.finallyBody.empty());
      const bool isLoop = (s.kind == "while" || s.kind == "for" || s.kind == "do_while" || s.kind == "for_of");
      const bool isSwitch = (s.kind == "switch");
      std::vector<std::string> freshBreakMarks, freshContinueMarks, freshThrowMarks;
      std::vector<std::string> &subBreakMarks = (isLoop || isSwitch) ? freshBreakMarks : breakMarks;
      std::vector<std::string> &subContinueMarks = isLoop ? freshContinueMarks : continueMarks;
      std::vector<std::string> &subThrowMarks = hasTryHandler ? freshThrowMarks : throwMarks;
      std::vector<std::string> noFn, noBrk, noCont, noThr;
      std::vector<std::pair<std::string, bool>> noOrder;
      rewriteBlock(s.thenStmts, allowScratch, childInTry, activeScratch, fnMarks, subBreakMarks, subContinueMarks, subThrowMarks, markOrder);
      rewriteBlock(s.elseStmts, allowScratch, childInTry, activeScratch, fnMarks, subBreakMarks, subContinueMarks, subThrowMarks, markOrder);
      rewriteBlock(s.body, allowScratch, childInTry, activeScratch, fnMarks, subBreakMarks, subContinueMarks, subThrowMarks, markOrder);
      rewriteBlock(s.catchBody, false, true, activeScratch, noFn, noBrk, noCont, noThr, noOrder);
      rewriteBlock(s.finallyBody, false, true, activeScratch, noFn, noBrk, noCont, noThr, noOrder);
      for (auto &c : s.cases) {
        rewriteScratchPureExpr(rewriteScratchPureExpr, c.test);
        rewriteBlock(c.body, false, childInTry, activeScratch, fnMarks, subBreakMarks, subContinueMarks, subThrowMarks, markOrder);
      }
      out.push_back(std::move(s));
    }

    // Pop block-local scratch marks on normal exit.
    emitRestores(blockMarks, !out.empty() ? out.back().span : HirSpan{});
    for (const auto &m : blockMarks) {
      for (auto it = activeScratch.begin(); it != activeScratch.end(); ) {
        if (it->second.markName == m) it = activeScratch.erase(it);
        else ++it;
      }
      fnMarks.erase(std::remove(fnMarks.begin(), fnMarks.end(), m), fnMarks.end());
      breakMarks.erase(std::remove(breakMarks.begin(), breakMarks.end(), m), breakMarks.end());
      continueMarks.erase(std::remove(continueMarks.begin(), continueMarks.end(), m), continueMarks.end());
      throwMarks.erase(std::remove(throwMarks.begin(), throwMarks.end(), m), throwMarks.end());
      markOrder.erase(std::remove_if(markOrder.begin(), markOrder.end(),
                                     [&](const auto &p) { return p.first == m; }), markOrder.end());
    }
    for (const auto &m : localUserMarks) {
      markOrder.erase(std::remove_if(markOrder.begin(), markOrder.end(),
                                     [&](const auto &p) { return p.first == m; }), markOrder.end());
    }
    stmts = std::move(out);
}

} // namespace p4i

bool parseP4ContainerType(llvm::StringRef raw,
                          std::string &kindOut,
                          std::vector<std::string> &typeArgsOut,
                          int64_t &capOut,
                          bool &validCapOut) {
  std::string s = stripNullish(raw);
  llvm::StringRef t = llvm::StringRef(s).trim();
  const char *prefixes[] = {"SmallVec<", "FixedMap<", "FixedSet<", "BitSet<"};
  size_t expectedArgs[] = {2, 3, 2, 1};
  const char *names[] = {"SmallVec", "FixedMap", "FixedSet", "BitSet"};
  for (int i = 0; i < 4; ++i) {
    llvm::StringRef pfx(prefixes[i]);
    if (t.starts_with(pfx) && t.ends_with(">")) {
      std::vector<std::string> parts = splitTopLevelArgs(t.slice(pfx.size(), t.size() - 1));
      if (parts.size() != expectedArgs[i]) return false;
      kindOut = names[i];
      llvm::StringRef capStr = llvm::StringRef(parts.back()).trim();
      validCapOut = !capStr.empty() && !capStr.getAsInteger(10, capOut);
      typeArgsOut = std::move(parts);
      return true;
    }
  }
  return false;
}

bool programHasP4Ergonomics(const HirProgram &prog) {
  for (const auto &td : prog.types) {
    for (const auto &f : td.fields) if (strHasP4Token(f.type)) return true;
    for (const auto &f : td.staticFields) if (strHasP4Token(f.type)) return true;
  }
  for (const auto &g : prog.globals) {
    if (strHasP4Token(g.type) || exprHasP4(g.initExpr.get())) return true;
  }
  for (const auto &fn : prog.functions) {
    if (strHasP4Token(fn.returnType)) return true;
    for (const auto &p : fn.params) if (strHasP4Token(p.type)) return true;
    if (stmtsHaveP4(fn.body)) return true;
  }
  return false;
}

bool lowerP4ArenaFormatAndGuards(HirProgram &prog, std::vector<HirDiagnostic> &diags) {
  const size_t initialDiags = diags.size();
  FormatLowerer fl{{}, diags, 0, {}, {}, {}, {}};
  for (auto &td : prog.types) {
    for (auto &f : td.fields) f.type = eraseGuardType(f.type);
    for (auto &f : td.staticFields) f.type = eraseGuardType(f.type);
    for (auto &m : td.methods) {
      for (auto &pt : m.paramTypes) pt = eraseGuardType(pt);
      m.returnType = eraseGuardType(m.returnType);
    }
  }
  for (auto &g : prog.globals) {
    g.type = eraseGuardType(g.type);
    fl.zoneLiteralLabels.clear();
    fl.zoneLocalLabels.clear();
    fl.rewriteExpr(g.initExpr);
  }
  for (auto &fn : prog.functions) {
    fn.returnType = eraseGuardType(fn.returnType);
    for (auto &p : fn.params) p.type = eraseGuardType(p.type);
    fl.zoneLiteralLabels.clear();
    fl.zoneLocalLabels.clear();
    fl.rewriteStmts(fn.body);
  }
  for (auto &hf : fl.synthFns) prog.functions.push_back(std::move(hf));
  prog.buildIndexes();
  return diags.size() == initialDiags;
}

bool lowerP4ValueContainers(HirProgram &prog, std::vector<HirDiagnostic> &diags) {
  const size_t initialDiags = diags.size();
  int32_t maxTid = 5000;
  for (const auto &td : prog.types) maxTid = std::max(maxTid, td.numericTypeId);
  P4Lowerer lw{prog, diags, {}, {}, {}, maxTid, 0};

  // Pre-collect container types on structs, globals, and function signatures (Path 1).
  const size_t origTypeCount = prog.types.size();
  for (size_t ti = 0; ti < origTypeCount; ++ti) {
    for (size_t fi = 0; fi < prog.types[ti].fields.size(); ++fi) {
      std::string ft = prog.types[ti].fields[fi].type;
      if (const P4ContainerInfo *ci = lw.ensureContainerType(ft, prog.types[ti].fields[fi].span)) {
        prog.types[ti].fields[fi].type = ci->synthTypeId;
      }
      lw.rewriteExprPath1(prog.types[ti].fields[fi].defaultVal);
    }
    for (size_t fi = 0; fi < prog.types[ti].staticFields.size(); ++fi) {
      std::string ft = prog.types[ti].staticFields[fi].type;
      if (const P4ContainerInfo *ci = lw.ensureContainerType(ft, prog.types[ti].staticFields[fi].span)) {
        prog.types[ti].staticFields[fi].type = ci->synthTypeId;
      }
      lw.rewriteExprPath1(prog.types[ti].staticFields[fi].defaultVal);
    }
  }
  for (auto &g : prog.globals) {
    if (const P4ContainerInfo *ci = lw.ensureContainerType(g.type, g.span)) g.type = ci->synthTypeId;
    lw.rewriteExprPath1(g.initExpr);
  }

  const size_t origFnCount = prog.functions.size();
  for (size_t fi = 0; fi < origFnCount; ++fi) {
    auto &fn = prog.functions[fi];
    const bool allowScratch = !fn.isCoroutine() && !isStringViewType(stripNullish(fn.returnType));
    for (auto &p : fn.params) {
      if (const P4ContainerInfo *ci = lw.ensureContainerType(p.type, p.span)) p.type = ci->synthTypeId;
    }
    if (const P4ContainerInfo *ci = lw.ensureContainerType(fn.returnType, fn.span)) fn.returnType = ci->synthTypeId;
    if (lw.isFormBContainerFn(fn)) {
      std::map<std::string, P4Lowerer::FormBHandle> activeFormB;
      lw.rewriteFormBBlock(fn.body, activeFormB);
    }
    std::map<std::string, P4Lowerer::ScratchLocal> activeScratch;
    std::vector<std::string> fnMarks, breakMarks, continueMarks, throwMarks;
    std::vector<std::pair<std::string, bool>> markOrder;
    lw.rewriteBlock(fn.body, allowScratch, false, activeScratch, fnMarks, breakMarks, continueMarks, throwMarks, markOrder);
  }

  for (auto &hf : lw.helpers) prog.functions.push_back(std::move(hf));
  prog.buildIndexes();
  return diags.size() == initialDiags;
}

} // namespace tsfg::unified
