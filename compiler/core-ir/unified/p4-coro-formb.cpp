// SPDX-License-Identifier: MIT
// Wave P4-2 Form B (`@coroutine @component`) pure-scalar container lowering.
// Scalars live in coroutine frame `val_slots` (`ref_slot_count == 0`, `gcAllocCount == 0`,
// zero `FixedArray` / `Array<T>` heap backing, persistent across `yield`, bit-exact `VM === AOT`).
#include "p4-value-containers-internal.h"

namespace tsfg::unified::p4i {

namespace {

struct FormBLocal {
  std::string varName;
  const P4ContainerInfo *info = nullptr;
  std::string lenOrSize;
  std::vector<std::string> words;               // BitSet: [wordCount] u64
  std::vector<std::vector<std::string>> data;   // SmallVec: [cap][leaf], FixedMap: [cap][1]
  std::vector<std::string> states;              // FixedMap/FixedSet: [cap] u8
  std::vector<std::string> keys;                // FixedMap/FixedSet: [cap] keyScalar
};

void appendIfChainRead(std::vector<HirStmt> &out, const std::string &dstVar,
                       const std::string &elemTy, const std::string &idxVar,
                       const std::vector<std::string> &slots, const HirProgram &prog,
                       const HirSpan &sp) {
  out.push_back(mkVar(dstVar, elemTy, true, mkDefaultScalarOrValue(elemTy, prog, sp), sp));
  std::vector<HirStmt> cur;
  for (size_t i = slots.size(); i-- > 0;) {
    std::vector<HirStmt> next;
    next.push_back(mkIf(mkBin("===", "bool", mkLocal(idxVar, "u32", sp), mkU32(static_cast<uint32_t>(i), sp), sp),
                        mkStmt1(mkAssign(dstVar, elemTy, mkLocal(slots[i], elemTy, sp), sp)),
                        std::move(cur), sp));
    cur = std::move(next);
  }
  for (auto &st : cur) out.push_back(std::move(st));
}

void appendIfChainWrite(std::vector<HirStmt> &out, const std::string &idxVar,
                        const std::vector<std::string> &slots, const std::string &elemTy,
                        const std::string &valVar, const HirSpan &sp) {
  std::vector<HirStmt> cur;
  for (size_t i = slots.size(); i-- > 0;) {
    std::vector<HirStmt> next;
    next.push_back(mkIf(mkBin("===", "bool", mkLocal(idxVar, "u32", sp), mkU32(static_cast<uint32_t>(i), sp), sp),
                        mkStmt1(mkAssign(slots[i], elemTy, mkLocal(valVar, elemTy, sp), sp)),
                        std::move(cur), sp));
    cur = std::move(next);
  }
  for (auto &st : cur) out.push_back(std::move(st));
}

void appendIfChainReadSlice(std::vector<HirStmt> &out, const std::string &dstVar,
                            const std::string &elemTy, const std::string &idxVar,
                            const std::vector<std::vector<std::string>> &slots, size_t leafIdx,
                            const HirProgram &prog, const HirSpan &sp) {
  std::vector<std::string> col;
  col.reserve(slots.size());
  for (const auto &row : slots) col.push_back(row[leafIdx]);
  appendIfChainRead(out, dstVar, elemTy, idxVar, col, prog, sp);
}

void appendIfChainWriteSlice(std::vector<HirStmt> &out, const std::string &idxVar,
                             const std::vector<std::vector<std::string>> &slots, size_t leafIdx,
                             const std::string &elemTy, const std::string &valVar,
                             const HirSpan &sp) {
  std::vector<std::string> col;
  col.reserve(slots.size());
  for (const auto &row : slots) col.push_back(row[leafIdx]);
  appendIfChainWrite(out, idxVar, col, elemTy, valVar, sp);
}

bool formBCandidateOk(const P4ContainerInfo *ci) {
  if (!ci) return false;
  if (ci->kind == "BitSet") return ci->wordCount >= 1u && ci->wordCount <= 8u;
  if (ci->kind == "SmallVec") {
    if (ci->cap < 1u || ci->cap > 16u || ci->valLeaves.empty()) return false;
    if (ci->cap * ci->valLeaves.size() > 16u) return false;
    for (const auto &lf : ci->valLeaves) {
      if (!isScalarType(lf.scalar) && lf.scalar != "u64") return false;
    }
    return true;
  }
  if (ci->kind == "FixedMap") {
    if (ci->cap < 1u || ci->cap > 16u || ci->valLeaves.size() != 1u) return false;
    std::string kt = normalizeKeyScalar(ci->elemOrKey);
    if (!isValidP4MapKeyType(kt) || kt == "f16") return false;
    return isScalarType(ci->valLeaves[0].scalar) || ci->valLeaves[0].scalar == "u64";
  }
  if (ci->kind == "FixedSet") {
    if (ci->cap < 1u || ci->cap > 16u) return false;
    std::string kt = normalizeKeyScalar(ci->elemOrKey);
    return isValidP4MapKeyType(kt) && kt != "f16";
  }
  return false;
}

bool isFormBValueCoro(const HirFunction &fn) {
  if (fn.fnMeta && fn.fnMeta->isValueCoroutine) return true;
  bool hasCoro = false, hasComp = false;
  for (const auto &m : fn.markers) {
    if (m == "coroutine") hasCoro = true;
    if (m == "component") hasComp = true;
  }
  return hasCoro && hasComp;
}

} // namespace

bool P4Lowerer::isFormBContainerFn(const HirFunction &fn) const {
  return isFormBValueCoro(fn);
}

void P4Lowerer::rewriteFormBBlock(std::vector<HirStmt> &stmts,
                                  std::map<std::string, FormBHandle> &activeFormB) {
  // 1. Collect non-escaping Form B local container candidates.
  std::map<std::string, const P4ContainerInfo *> cands;
  for (size_t i = 0; i < stmts.size(); ++i) {
    if (stmts[i].kind != "var" || stmts[i].name.empty() || !stmts[i].expr) continue;
    std::string cType;
    if (!isContainerNewExpr(stmts[i].expr.get(), cType)) continue;
    const P4ContainerInfo *ci = ensureContainerType(cType, stmts[i].span);
    if (!formBCandidateOk(ci)) continue;
    cands[stmts[i].name] = ci;
  }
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

  std::vector<HirStmt> out;
  std::vector<std::string> blockNames;
  auto findFB = [&](llvm::StringRef n) -> FormBLocal * {
    auto it = activeFormB.find(n.str());
    return it != activeFormB.end() ? static_cast<FormBLocal *>(it->second.ptr) : nullptr;
  };
  auto tmpName = [&](const char *pfx) { return std::string("__p4fb_") + pfx + "_" + std::to_string(tmpSeq++); };

  auto emitBSReadWord = [&](std::vector<HirStmt> &dst, FormBLocal *fb, const std::string &wiVar,
                            const std::string &wVar, const HirSpan &sp) {
    appendIfChainRead(dst, wVar, "u64", wiVar, fb->words, prog, sp);
  };
  auto emitBSWriteWord = [&](std::vector<HirStmt> &dst, FormBLocal *fb, const std::string &wiVar,
                             const std::string &wVar, const HirSpan &sp) {
    appendIfChainWrite(dst, wiVar, fb->words, "u64", wVar, sp);
  };

  auto emitMapProbe = [&](std::vector<HirStmt> &dst, FormBLocal *fb, const std::string &kVar,
                          const std::string &pOut, const std::string &foundOut,
                          const std::string &emptyOut, const HirSpan &sp) {
    const std::string kTy = normalizeKeyScalar(fb->info->elemOrKey);
    const std::string hashId = ensureHashHelper(fb->info->elemOrKey, sp);
    const std::string stVar = tmpName("st");
    const std::string pkVar = tmpName("pk");
    const std::string steps = tmpName("sp");
    dst.push_back(mkVar(pOut, "u32", true,
                        mkConv("u32", "wrap", mkBin("%", "u64",
                                                    mkCall(hashId, "__tsfg_p4_hash", "u64", mkExpr1(mkLocal(kVar, kTy, sp)), sp),
                                                    mkU64(fb->info->cap, sp), sp), sp), sp));
    dst.push_back(mkVar(foundOut, "bool", true, mkBool(false, sp), sp));
    dst.push_back(mkVar(emptyOut, "bool", true, mkBool(false, sp), sp));
    dst.push_back(mkVar(steps, "u32", true, mkU32(0, sp), sp));
    std::vector<HirStmt> lb;
    appendIfChainRead(lb, stVar, "u8", pOut, fb->states, prog, sp);
    std::vector<HirStmt> hitChk;
    appendIfChainRead(hitChk, pkVar, kTy, pOut, fb->keys, prog, sp);
    hitChk.push_back(mkIf(mkKeyEq(mkLocal(pkVar, kTy, sp), mkLocal(kVar, kTy, sp), kTy, sp),
                          mkStmt1(mkAssign(foundOut, "bool", mkBool(true, sp), sp)), {}, sp));
    lb.push_back(mkIf(mkBin("===", "bool", mkLocal(stVar, "u8", sp), mkInt("u8", 0, sp), sp),
                      mkStmt1(mkAssign(emptyOut, "bool", mkBool(true, sp), sp)),
                      std::move(hitChk), sp));
    std::vector<HirStmt> adv;
    adv.push_back(mkAssign(pOut, "u32", mkBin("%", "u32", mkBin("+", "u32", mkLocal(pOut, "u32", sp), mkU32(1, sp), sp),
                                              mkU32(fb->info->cap, sp), sp), sp));
    adv.push_back(mkAssign(steps, "u32", mkBin("+", "u32", mkLocal(steps, "u32", sp), mkU32(1, sp), sp), sp));
    lb.push_back(mkIf(mkBin("&&", "bool", mkBin("===", "bool", mkLocal(foundOut, "bool", sp), mkBool(false, sp), sp),
                            mkBin("===", "bool", mkLocal(emptyOut, "bool", sp), mkBool(false, sp), sp), sp),
                      std::move(adv), {}, sp));
    auto cont = mkBin("&&", "bool",
                      mkBin("<", "bool", mkLocal(steps, "u32", sp), mkU32(fb->info->cap, sp), sp),
                      mkBin("&&", "bool", mkBin("===", "bool", mkLocal(foundOut, "bool", sp), mkBool(false, sp), sp),
                            mkBin("===", "bool", mkLocal(emptyOut, "bool", sp), mkBool(false, sp), sp), sp), sp);
    dst.push_back(mkWhile(std::move(cont), std::move(lb), sp));
  };

  auto emitFormBReadExpr = [&](auto &&self, std::unique_ptr<HirExpr> &e, std::vector<HirStmt> &pre) -> void {
    if (!e) return;
    const HirSpan sp = e->span;
    if (e->kind == "prop_get" && e->receiver && e->receiver->kind == "local") {
      if (FormBLocal *fb = findFB(e->receiver->name)) {
        if (e->name == "length" || e->name == "size") { e = mkLocal(fb->lenOrSize, "u32", sp); return; }
        if (e->name == "capacity") { e = mkU32(fb->info->cap, sp); return; }
      }
    }
    if (e->kind == "method_call" && e->receiver && e->receiver->kind == "local") {
      if (FormBLocal *fb = findFB(e->receiver->name)) {
        std::string op = normOp(e->op, e->name);
        for (auto &a : e->args) self(self, a, pre);
        if (op == "slot_count") { e = mkU32(fb->info->cap, sp); return; }
        if (fb->info->kind == "SmallVec" && op == "get") {
          std::string iv = tmpName("i");
          pre.push_back(mkVar(iv, "u32", false, std::move(e->args[0]), sp));
          pre.push_back(mkIf(mkBin(">=", "bool", mkLocal(iv, "u32", sp), mkLocal(fb->lenOrSize, "u32", sp), sp),
                             mkStmt1(mkTrapBounds(sp)), {}, sp));
          std::vector<std::string> leafVars;
          for (size_t li = 0; li < fb->info->valLeaves.size(); ++li) {
            std::string lv = tmpName("lv");
            appendIfChainReadSlice(pre, lv, fb->info->valLeaves[li].scalar, iv, fb->data, li, prog, sp);
            leafVars.push_back(lv);
          }
          size_t cur = 0;
          e = mkReconstructValue(prog, fb->info->elemOrKey, fb->info->valLeaves, cur, [&](const LeafDesc &lf) {
            size_t li = &lf - fb->info->valLeaves.data();
            return mkLocal(leafVars[li], lf.scalar, sp);
          }, sp);
          return;
        }
        if (fb->info->kind == "BitSet") {
          if (op == "has") {
            std::string iv = tmpName("i"), wi = tmpName("wi"), wv = tmpName("w");
            pre.push_back(mkVar(iv, "u32", false, std::move(e->args[0]), sp));
            pre.push_back(mkIf(mkBin(">=", "bool", mkLocal(iv, "u32", sp), mkU32(fb->info->cap, sp), sp),
                               mkStmt1(mkTrapBounds(sp)), {}, sp));
            pre.push_back(mkVar(wi, "u32", false, mkBin(">>>", "u32", mkLocal(iv, "u32", sp), mkU32(6, sp), sp), sp));
            emitBSReadWord(pre, fb, wi, wv, sp);
            auto bit = mkBin("<<", "u64", mkU64(1, sp),
                             mkConv("u64", "wrap", mkBin("&", "u32", mkLocal(iv, "u32", sp), mkU32(63, sp), sp), sp), sp);
            e = mkBin("!==", "bool", mkBin("&", "u64", mkLocal(wv, "u64", sp), std::move(bit), sp), mkU64(0, sp), sp);
            return;
          }
          if (op == "count") {
            std::string pcId = ensurePopcnt64(sp);
            std::unique_ptr<HirExpr> sum = mkCall(pcId, "__tsfg_p4_popcnt64", "u32",
                                                  mkExpr1(mkLocal(fb->words[0], "u64", sp)), sp);
            for (size_t wi = 1; wi < fb->words.size(); ++wi) {
              sum = mkBin("+", "u32", std::move(sum),
                          mkCall(pcId, "__tsfg_p4_popcnt64", "u32", mkExpr1(mkLocal(fb->words[wi], "u64", sp)), sp), sp);
            }
            e = std::move(sum);
            return;
          }
          if (op == "next_set_bit") {
            std::string ctzId = ensureCtz64(sp);
            std::string from = tmpName("fr"), w = tmpName("wi"), mask = tmpName("mk"), v = tmpName("v"), res = tmpName("nr");
            pre.push_back(mkVar(from, "u32", false, std::move(e->args[0]), sp));
            pre.push_back(mkVar(res, "i32", true, mkI32(-1, sp), sp));
            pre.push_back(mkVar(w, "u32", true, mkBin(">>>", "u32", mkLocal(from, "u32", sp), mkU32(6, sp), sp), sp));
            pre.push_back(mkVar(mask, "u64", true,
                                mkBin("<<", "u64", mkU64(0xFFFFFFFFFFFFFFFFULL, sp),
                                      mkConv("u64", "wrap", mkBin("&", "u32", mkLocal(from, "u32", sp), mkU32(63, sp), sp), sp), sp), sp));
            std::vector<HirStmt> lb;
            emitBSReadWord(lb, fb, w, v, sp);
            lb.push_back(mkAssign(v, "u64", mkBin("&", "u64", mkLocal(v, "u64", sp), mkLocal(mask, "u64", sp), sp), sp));
            lb.push_back(mkIf(mkBin("!==", "bool", mkLocal(v, "u64", sp), mkU64(0, sp), sp),
                              mkStmt1(mkAssign(res, "i32",
                                               mkConv("i32", "wrap", mkBin("+", "u32", mkBin("<<", "u32", mkLocal(w, "u32", sp), mkU32(6, sp), sp),
                                                                           mkCall(ctzId, "__tsfg_p4_ctz64", "u32", mkExpr1(mkLocal(v, "u64", sp)), sp), sp), sp), sp)),
                              {}, sp));
            lb.push_back(mkAssign(mask, "u64", mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp));
            lb.push_back(mkAssign(w, "u32", mkBin("+", "u32", mkLocal(w, "u32", sp), mkU32(1, sp), sp), sp));
            pre.push_back(mkIf(mkBin("<", "bool", mkLocal(from, "u32", sp), mkU32(fb->info->cap, sp), sp),
                               mkStmt1(mkWhile(mkBin("&&", "bool",
                                                     mkBin("<", "bool", mkLocal(w, "u32", sp), mkU32(fb->info->wordCount, sp), sp),
                                                     mkBin("===", "bool", mkLocal(res, "i32", sp), mkI32(-1, sp), sp), sp),
                                               std::move(lb), sp)),
                               {}, sp));
            e = mkLocal(res, "i32", sp);
            return;
          }
        }
        if ((fb->info->kind == "FixedMap" || fb->info->kind == "FixedSet") &&
            (op == "get" || op == "has" || op == "key_at" || op == "value_at")) {
          const bool isMap = (fb->info->kind == "FixedMap");
          const std::string kTy = normalizeKeyScalar(fb->info->elemOrKey);
          const std::string vTy = isMap ? fb->info->valLeaves[0].scalar : "";
          if (op == "get" || op == "has") {
            std::string kv = tmpName("k"), pv = tmpName("p"), fv = tmpName("fd"), ev = tmpName("em");
            pre.push_back(mkVar(kv, kTy, false, std::move(e->args[0]), sp));
            emitMapProbe(pre, fb, kv, pv, fv, ev, sp);
            if (op == "has") { e = mkLocal(fv, "bool", sp); return; }
            std::string rv = tmpName("gv"), outv = tmpName("go");
            std::vector<HirStmt> rdB;
            appendIfChainReadSlice(rdB, rv, vTy, pv, fb->data, 0, prog, sp);
            rdB.push_back(mkAssign(outv, e->type, mkLocal(rv, vTy, sp), sp));
            pre.push_back(mkVar(outv, e->type, true, mkUndef(e->type, sp), sp));
            pre.push_back(mkIf(mkLocal(fv, "bool", sp), std::move(rdB), {}, sp));
            e = mkLocal(outv, e->type, sp);
            return;
          }
          const bool isKey = (op == "key_at");
          const std::string elTy = isKey ? kTy : vTy;
          std::string sv = tmpName("sl"), stv = tmpName("st"), rv = tmpName("rv"), outv = tmpName("ao");
          pre.push_back(mkVar(sv, "u32", false, std::move(e->args[0]), sp));
          pre.push_back(mkIf(mkBin(">=", "bool", mkLocal(sv, "u32", sp), mkU32(fb->info->cap, sp), sp),
                             mkStmt1(mkTrapBounds(sp)), {}, sp));
          appendIfChainRead(pre, stv, "u8", sv, fb->states, prog, sp);
          pre.push_back(mkVar(outv, e->type, true, mkUndef(e->type, sp), sp));
          std::vector<HirStmt> rdB;
          if (isKey) appendIfChainRead(rdB, rv, elTy, sv, fb->keys, prog, sp);
          else appendIfChainReadSlice(rdB, rv, elTy, sv, fb->data, 0, prog, sp);
          rdB.push_back(mkAssign(outv, e->type, mkLocal(rv, elTy, sp), sp));
          pre.push_back(mkIf(mkBin("===", "bool", mkLocal(stv, "u8", sp), mkInt("u8", 1, sp), sp),
                             std::move(rdB), {}, sp));
          e = mkLocal(outv, e->type, sp);
          return;
        }
      }
    }
    self(self, e->left, pre); self(self, e->right, pre); self(self, e->cond, pre);
    self(self, e->thenExpr, pre); self(self, e->elseExpr, pre); self(self, e->receiver, pre);
    for (auto &a : e->args) self(self, a, pre);
    for (auto &p : e->props) self(self, p.value, pre);
    rewriteExprPath1(e);
  };

  auto tryEmitFormBMut = [&](const HirExpr *mc, const std::string &resTarget, const std::string &resTy,
                             bool isVarDecl, const HirSpan &sp) -> bool {
    if (!mc || mc->kind != "method_call" || !mc->receiver || mc->receiver->kind != "local") return false;
    FormBLocal *fb = findFB(mc->receiver->name);
    if (!fb) return false;
    std::string op = normOp(mc->op, mc->name);
    std::vector<std::unique_ptr<HirExpr>> mArgs;
    for (const auto &a : mc->args) {
      auto ca = cloneExpr(a.get());
      emitFormBReadExpr(emitFormBReadExpr, ca, out);
      mArgs.push_back(std::move(ca));
    }
    if (fb->info->kind == "SmallVec") {
      if (op == "push") {
        std::string tv = tmpName("v");
        out.push_back(mkVar(tv, fb->info->elemOrKey, false, std::move(mArgs[0]), sp));
        out.push_back(mkIf(mkBin(">=", "bool", mkLocal(fb->lenOrSize, "u32", sp), mkU32(fb->info->cap, sp), sp),
                           mkStmt1(mkTrapBounds(sp)), {}, sp));
        for (size_t li = 0; li < fb->info->valLeaves.size(); ++li) {
          std::string lv = tmpName("lv");
          out.push_back(mkVar(lv, fb->info->valLeaves[li].scalar, false,
                              mkLeafRead(prog, mkLocal(tv, fb->info->elemOrKey, sp), fb->info->elemOrKey,
                                         fb->info->valLeaves[li].path, sp), sp));
          appendIfChainWriteSlice(out, fb->lenOrSize, fb->data, li, fb->info->valLeaves[li].scalar, lv, sp);
        }
        out.push_back(mkAssign(fb->lenOrSize, "u32", mkBin("+", "u32", mkLocal(fb->lenOrSize, "u32", sp), mkU32(1, sp), sp), sp));
        return true;
      }
      if (op == "pop") {
        out.push_back(mkIf(mkBin("===", "bool", mkLocal(fb->lenOrSize, "u32", sp), mkU32(0, sp), sp),
                           mkStmt1(mkTrapBounds(sp)), {}, sp));
        out.push_back(mkAssign(fb->lenOrSize, "u32", mkBin("-", "u32", mkLocal(fb->lenOrSize, "u32", sp), mkU32(1, sp), sp), sp));
        if (!resTarget.empty()) {
          std::vector<std::string> leafVars;
          for (size_t li = 0; li < fb->info->valLeaves.size(); ++li) {
            std::string lv = tmpName("lv");
            appendIfChainReadSlice(out, lv, fb->info->valLeaves[li].scalar, fb->lenOrSize, fb->data, li, prog, sp);
            leafVars.push_back(lv);
          }
          size_t cur = 0;
          auto rv = mkReconstructValue(prog, fb->info->elemOrKey, fb->info->valLeaves, cur, [&](const LeafDesc &lf) {
            size_t li = &lf - fb->info->valLeaves.data();
            return mkLocal(leafVars[li], lf.scalar, sp);
          }, sp);
          out.push_back(isVarDecl ? mkVar(resTarget, resTy, false, std::move(rv), sp) : mkAssign(resTarget, resTy, std::move(rv), sp));
        }
        return true;
      }
      if (op == "set") {
        std::string iv = tmpName("i"), tv = tmpName("v");
        out.push_back(mkVar(iv, "u32", false, std::move(mArgs[0]), sp));
        out.push_back(mkVar(tv, fb->info->elemOrKey, false, std::move(mArgs[1]), sp));
        out.push_back(mkIf(mkBin(">=", "bool", mkLocal(iv, "u32", sp), mkLocal(fb->lenOrSize, "u32", sp), sp),
                           mkStmt1(mkTrapBounds(sp)), {}, sp));
        for (size_t li = 0; li < fb->info->valLeaves.size(); ++li) {
          std::string lv = tmpName("lv");
          out.push_back(mkVar(lv, fb->info->valLeaves[li].scalar, false,
                              mkLeafRead(prog, mkLocal(tv, fb->info->elemOrKey, sp), fb->info->elemOrKey,
                                         fb->info->valLeaves[li].path, sp), sp));
          appendIfChainWriteSlice(out, iv, fb->data, li, fb->info->valLeaves[li].scalar, lv, sp);
        }
        return true;
      }
      if (op == "clear") { out.push_back(mkAssign(fb->lenOrSize, "u32", mkU32(0, sp), sp)); return true; }
    } else if (fb->info->kind == "BitSet") {
      if (op == "set" || op == "clear" || op == "toggle") {
        std::string iv = tmpName("i"), wi = tmpName("wi"), wv = tmpName("w"), bit = tmpName("bt");
        out.push_back(mkVar(iv, "u32", false, std::move(mArgs[0]), sp));
        out.push_back(mkIf(mkBin(">=", "bool", mkLocal(iv, "u32", sp), mkU32(fb->info->cap, sp), sp),
                           mkStmt1(mkTrapBounds(sp)), {}, sp));
        out.push_back(mkVar(wi, "u32", false, mkBin(">>>", "u32", mkLocal(iv, "u32", sp), mkU32(6, sp), sp), sp));
        out.push_back(mkVar(bit, "u64", false, mkBin("<<", "u64", mkU64(1, sp),
                            mkConv("u64", "wrap", mkBin("&", "u32", mkLocal(iv, "u32", sp), mkU32(63, sp), sp), sp), sp), sp));
        emitBSReadWord(out, fb, wi, wv, sp);
        auto nv = (op == "set") ? mkBin("|", "u64", mkLocal(wv, "u64", sp), mkLocal(bit, "u64", sp), sp)
                  : (op == "toggle") ? mkBin("^", "u64", mkLocal(wv, "u64", sp), mkLocal(bit, "u64", sp), sp)
                  : mkBin("&", "u64", mkLocal(wv, "u64", sp), mkBin("^", "u64", mkLocal(bit, "u64", sp), mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp), sp);
        out.push_back(mkAssign(wv, "u64", std::move(nv), sp));
        emitBSWriteWord(out, fb, wi, wv, sp);
        return true;
      }
      if (op == "union_with" || op == "intersect_with" || op == "difference_with") {
        FormBLocal *ofb = (!mc->args.empty() && mc->args[0] && mc->args[0]->kind == "local") ? findFB(mc->args[0]->name) : nullptr;
        if (!ofb) return false;
        for (size_t wi = 0; wi < fb->words.size(); ++wi) {
          auto lW = mkLocal(fb->words[wi], "u64", sp);
          auto rW = mkLocal(ofb->words[wi], "u64", sp);
          auto nv = (op == "union_with") ? mkBin("|", "u64", std::move(lW), std::move(rW), sp)
                    : (op == "intersect_with") ? mkBin("&", "u64", std::move(lW), std::move(rW), sp)
                    : mkBin("&", "u64", std::move(lW), mkBin("^", "u64", std::move(rW), mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp), sp);
          out.push_back(mkAssign(fb->words[wi], "u64", std::move(nv), sp));
        }
        return true;
      }
      if (op == "reset") {
        for (const auto &w : fb->words) out.push_back(mkAssign(w, "u64", mkU64(0, sp), sp));
        return true;
      }
    } else if (fb->info->kind == "FixedMap" || fb->info->kind == "FixedSet") {
      const bool isMap = (fb->info->kind == "FixedMap");
      const std::string kTy = normalizeKeyScalar(fb->info->elemOrKey);
      const std::string vTy = isMap ? fb->info->valLeaves[0].scalar : "";
      if (op == "set" || op == "add") {
        std::string kv = tmpName("k"), vv = tmpName("v"), pv = tmpName("p"), fv = tmpName("fd"), ev = tmpName("em"), one = tmpName("one");
        out.push_back(mkVar(kv, kTy, false, std::move(mArgs[0]), sp));
        if (isMap) out.push_back(mkVar(vv, vTy, false, std::move(mArgs[1]), sp));
        emitMapProbe(out, fb, kv, pv, fv, ev, sp);
        std::vector<HirStmt> insB;
        insB.push_back(mkVar(one, "u8", false, mkInt("u8", 1, sp), sp));
        appendIfChainWrite(insB, pv, fb->states, "u8", one, sp);
        appendIfChainWrite(insB, pv, fb->keys, kTy, kv, sp);
        if (isMap) appendIfChainWriteSlice(insB, pv, fb->data, 0, vTy, vv, sp);
        insB.push_back(mkAssign(fb->lenOrSize, "u32", mkBin("+", "u32", mkLocal(fb->lenOrSize, "u32", sp), mkU32(1, sp), sp), sp));
        std::vector<HirStmt> hitOrFull;
        if (isMap) {
          std::vector<HirStmt> updB;
          appendIfChainWriteSlice(updB, pv, fb->data, 0, vTy, vv, sp);
          hitOrFull.push_back(mkIf(mkLocal(fv, "bool", sp), std::move(updB), mkStmt1(mkTrapBounds(sp)), sp));
        } else {
          hitOrFull.push_back(mkIf(mkBin("===", "bool", mkLocal(fv, "bool", sp), mkBool(false, sp), sp),
                                   mkStmt1(mkTrapBounds(sp)), {}, sp));
        }
        out.push_back(mkIf(mkLocal(ev, "bool", sp), std::move(insB), std::move(hitOrFull), sp));
        if (!resTarget.empty()) {
          out.push_back(isVarDecl ? mkVar(resTarget, resTy, false, mkLocal(ev, "bool", sp), sp)
                                  : mkAssign(resTarget, resTy, mkLocal(ev, "bool", sp), sp));
        }
        return true;
      }
      if (op == "delete") {
        const std::string hashId = ensureHashHelper(fb->info->elemOrKey, sp);
        const uint32_t cap = fb->info->cap;
        auto modC = [&](std::unique_ptr<HirExpr> x) { return mkBin("%", "u32", std::move(x), mkU32(cap, sp), sp); };
        auto distC = [&](std::unique_ptr<HirExpr> f, std::unique_ptr<HirExpr> t) {
          return modC(mkBin("-", "u32", mkBin("+", "u32", std::move(t), mkU32(cap, sp), sp), std::move(f), sp));
        };
        std::string kv = tmpName("k"), pv = tmpName("p"), fv = tmpName("fd"), ev = tmpName("em");
        out.push_back(mkVar(kv, kTy, false, std::move(mArgs[0]), sp));
        emitMapProbe(out, fb, kv, pv, fv, ev, sp);
        std::vector<HirStmt> delB;
        std::string hole = tmpName("hl"), scan = tmpName("sc"), sst = tmpName("ss"), sk = tmpName("sk"), idl = tmpName("id"), sv = tmpName("sv"), z = tmpName("z");
        delB.push_back(mkVar(hole, "u32", true, mkLocal(pv, "u32", sp), sp));
        delB.push_back(mkVar(scan, "u32", true, modC(mkBin("+", "u32", mkLocal(hole, "u32", sp), mkU32(1, sp), sp)), sp));
        appendIfChainRead(delB, sst, "u8", scan, fb->states, prog, sp);
        std::vector<HirStmt> lb;
        appendIfChainRead(lb, sk, kTy, scan, fb->keys, prog, sp);
        lb.push_back(mkVar(idl, "u32", false,
                           mkConv("u32", "wrap", mkBin("%", "u64",
                                                       mkCall(hashId, "__tsfg_p4_hash", "u64", mkExpr1(mkLocal(sk, kTy, sp)), sp),
                                                       mkU64(cap, sp), sp), sp), sp));
        std::vector<HirStmt> mv;
        appendIfChainWrite(mv, hole, fb->keys, kTy, sk, sp);
        if (isMap) {
          appendIfChainReadSlice(mv, sv, vTy, scan, fb->data, 0, prog, sp);
          appendIfChainWriteSlice(mv, hole, fb->data, 0, vTy, sv, sp);
        }
        mv.push_back(mkAssign(hole, "u32", mkLocal(scan, "u32", sp), sp));
        lb.push_back(mkIf(mkBin("<", "bool", distC(mkLocal(idl, "u32", sp), mkLocal(hole, "u32", sp)),
                                distC(mkLocal(idl, "u32", sp), mkLocal(scan, "u32", sp)), sp),
                          std::move(mv), {}, sp));
        lb.push_back(mkAssign(scan, "u32", modC(mkBin("+", "u32", mkLocal(scan, "u32", sp), mkU32(1, sp), sp)), sp));
        std::string sst2 = tmpName("s2");
        appendIfChainRead(lb, sst2, "u8", scan, fb->states, prog, sp);
        lb.push_back(mkAssign(sst, "u8", mkLocal(sst2, "u8", sp), sp));
        delB.push_back(mkWhile(mkBin("===", "bool", mkLocal(sst, "u8", sp), mkInt("u8", 1, sp), sp), std::move(lb), sp));
        delB.push_back(mkVar(z, "u8", false, mkInt("u8", 0, sp), sp));
        appendIfChainWrite(delB, hole, fb->states, "u8", z, sp);
        delB.push_back(mkAssign(fb->lenOrSize, "u32", mkBin("-", "u32", mkLocal(fb->lenOrSize, "u32", sp), mkU32(1, sp), sp), sp));
        out.push_back(mkIf(mkLocal(fv, "bool", sp), std::move(delB), {}, sp));
        if (!resTarget.empty()) {
          out.push_back(isVarDecl ? mkVar(resTarget, resTy, false, mkLocal(fv, "bool", sp), sp)
                                  : mkAssign(resTarget, resTy, mkLocal(fv, "bool", sp), sp));
        }
        return true;
      }
      if (op == "clear") {
        for (const auto &st : fb->states) out.push_back(mkAssign(st, "u8", mkInt("u8", 0, sp), sp));
        out.push_back(mkAssign(fb->lenOrSize, "u32", mkU32(0, sp), sp));
        return true;
      }
    }
    return false;
  };

  for (auto &s : stmts) {
    const HirSpan sp = s.span;
    auto cit = (s.kind == "var") ? cands.find(s.name) : cands.end();
    if (cit != cands.end()) {
      const P4ContainerInfo *ci = cit->second;
      auto fb = std::make_unique<FormBLocal>();
      fb->varName = s.name;
      fb->info = ci;
      if (ci->kind == "BitSet") {
        for (uint32_t w = 0; w < ci->wordCount; ++w) {
          std::string wn = tmpName("w");
          out.push_back(mkVar(wn, "u64", true, mkU64(0, sp), sp));
          fb->words.push_back(wn);
        }
      } else if (ci->kind == "SmallVec") {
        fb->lenOrSize = tmpName("len");
        out.push_back(mkVar(fb->lenOrSize, "u32", true, mkU32(0, sp), sp));
        for (uint32_t i = 0; i < ci->cap; ++i) {
          std::vector<std::string> row;
          for (size_t li = 0; li < ci->valLeaves.size(); ++li) {
            std::string dn = tmpName("d");
            out.push_back(mkVar(dn, ci->valLeaves[li].scalar, true,
                                mkDefaultScalarOrValue(ci->valLeaves[li].scalar, prog, sp), sp));
            row.push_back(dn);
          }
          fb->data.push_back(std::move(row));
        }
      } else {
        fb->lenOrSize = tmpName("sz");
        out.push_back(mkVar(fb->lenOrSize, "u32", true, mkU32(0, sp), sp));
        std::string kt = normalizeKeyScalar(ci->elemOrKey);
        for (uint32_t i = 0; i < ci->cap; ++i) {
          std::string stn = tmpName("st"), kn = tmpName("k");
          out.push_back(mkVar(stn, "u8", true, mkInt("u8", 0, sp), sp));
          out.push_back(mkVar(kn, kt, true, mkDefaultScalarOrValue(kt, prog, sp), sp));
          fb->states.push_back(stn);
          fb->keys.push_back(kn);
          if (ci->kind == "FixedMap") {
            std::string vn = tmpName("v");
            out.push_back(mkVar(vn, ci->valLeaves[0].scalar, true,
                                mkDefaultScalarOrValue(ci->valLeaves[0].scalar, prog, sp), sp));
            fb->data.push_back({vn});
          }
        }
      }
      blockNames.push_back(s.name);
      FormBLocal *raw = fb.release();
      activeFormB[s.name] = {raw, [](void *p) { delete static_cast<FormBLocal *>(p); }};
      continue;
    }

    if (s.kind == "expr" && s.expr && tryEmitFormBMut(s.expr.get(), "", "", false, sp)) continue;
    if (s.kind == "var" && s.expr && tryEmitFormBMut(s.expr.get(), s.name, s.type, true, sp)) continue;
    if (s.kind == "expr" && s.expr && s.expr->kind == "assign" && s.expr->left && s.expr->left->kind == "local" &&
        tryEmitFormBMut(s.expr->right.get(), s.expr->left->name, s.expr->left->type, false, sp)) continue;

    if (const P4ContainerInfo *ci = ensureContainerType(s.type, sp)) s.type = ci->synthTypeId;
    for (auto &it : s.iterTypes) { if (const P4ContainerInfo *ci = ensureContainerType(it, sp)) it = ci->synthTypeId; }
    emitFormBReadExpr(emitFormBReadExpr, s.expr, out);
    emitFormBReadExpr(emitFormBReadExpr, s.cond, out);
    emitFormBReadExpr(emitFormBReadExpr, s.update, out);
    if (s.init) {
      std::vector<HirStmt> tmp; tmp.push_back(std::move(*s.init));
      rewriteFormBBlock(tmp, activeFormB);
      *s.init = std::move(tmp[0]);
    }
    rewriteFormBBlock(s.thenStmts, activeFormB);
    rewriteFormBBlock(s.elseStmts, activeFormB);
    rewriteFormBBlock(s.body, activeFormB);
    rewriteFormBBlock(s.catchBody, activeFormB);
    rewriteFormBBlock(s.finallyBody, activeFormB);
    for (auto &c : s.cases) {
      emitFormBReadExpr(emitFormBReadExpr, c.test, out);
      rewriteFormBBlock(c.body, activeFormB);
    }
    out.push_back(std::move(s));
  }

  for (const auto &bn : blockNames) {
    auto it = activeFormB.find(bn);
    if (it != activeFormB.end()) {
      if (it->second.ptr && it->second.deleter) it->second.deleter(it->second.ptr);
      activeFormB.erase(it);
    }
  }
  stmts = std::move(out);
}

} // namespace tsfg::unified::p4i
