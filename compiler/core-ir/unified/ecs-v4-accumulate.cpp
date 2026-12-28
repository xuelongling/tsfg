// SPDX-License-Identifier: MIT
#include "ecs-v4-accumulate.h"
#include <algorithm>
#include <cstring>
#include <set>
#include <tuple>

namespace tsfg::unified {

namespace {

void addAccDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
                std::string msg, const HirSpan &span) {
  HirDiagnostic d;
  d.code = code.str();
  d.ruleId = "r10-ecs";
  d.phase = "semantic";
  d.severity = "error";
  d.message = std::move(msg);
  d.span = span;
  diags.push_back(std::move(d));
}

bool isAccOpName(llvm::StringRef op, std::string &opKindOut, uint32_t &opCodeOut) {
  if (op == "accumulate_add") { opKindOut = "add"; opCodeOut = 0; return true; }
  if (op == "accumulate_sub") { opKindOut = "sub"; opCodeOut = 1; return true; }
  if (op == "accumulate_mul") { opKindOut = "mul"; opCodeOut = 2; return true; }
  if (op == "accumulate_min") { opKindOut = "min"; opCodeOut = 3; return true; }
  if (op == "accumulate_max") { opKindOut = "max"; opCodeOut = 4; return true; }
  if (op == "accumulate_and") { opKindOut = "and"; opCodeOut = 5; return true; }
  if (op == "accumulate_or") { opKindOut = "or"; opCodeOut = 6; return true; }
  if (op == "accumulate_xor") { opKindOut = "xor"; opCodeOut = 7; return true; }
  return false;
}

llvm::StringRef stripAccTypeDecorations(llvm::StringRef rawTy) {
  llvm::StringRef t = rawTy.trim();
  t.consume_front("ro:deep:");
  t.consume_front("ro:");
  return t;
}

const char *accScalarSuffix(llvm::StringRef rawTy) {
  std::string s = stripNullish(rawTy);
  llvm::StringRef t = stripAccTypeDecorations(s);
  if (t == "i8") return "i8";
  if (t == "i16") return "i16";
  if (t == "i32") return "i32";
  if (t == "i64" || t == "isize") return "i64";
  if (t == "u8") return "u8";
  if (t == "u16") return "u16";
  if (t == "u32") return "u32";
  if (t == "u64" || t == "usize") return "u64";
  if (t == "f32") return "f32";
  if (t == "f64" || t == "number") return "f64";
  return nullptr;
}

int accVecComponentCount(llvm::StringRef rawTy) {
  std::string s = stripNullish(rawTy);
  llvm::StringRef t = stripAccTypeDecorations(s);
  if (t == "Vec2f") return 2;
  if (t == "Vec3f") return 3;
  if (t == "Vec4f") return 4;
  return 0;
}

bool isNumericOrVecAccFieldType(llvm::StringRef rawTy) {
  return accScalarSuffix(rawTy) != nullptr || accVecComponentCount(rawTy) > 0;
}

bool exprHasAcc(const HirExpr *e) {
  if (!e) return false;
  std::string k;
  uint32_t c = 0;
  if (e->kind == "method_call" && isAccOpName(e->op, k, c)) return true;
  if (exprHasAcc(e->left.get()) || exprHasAcc(e->right.get()) ||
      exprHasAcc(e->cond.get()) || exprHasAcc(e->thenExpr.get()) ||
      exprHasAcc(e->elseExpr.get()) || exprHasAcc(e->receiver.get())) return true;
  for (const auto &a : e->args) if (exprHasAcc(a.get())) return true;
  for (const auto &p : e->props) if (exprHasAcc(p.value.get())) return true;
  return false;
}

bool stmtsHaveAcc(const std::vector<HirStmt> &stmts);
bool stmtHasAcc(const HirStmt &s) {
  if (exprHasAcc(s.expr.get()) || exprHasAcc(s.cond.get()) || exprHasAcc(s.update.get())) return true;
  if (s.init && stmtHasAcc(*s.init)) return true;
  if (stmtsHaveAcc(s.thenStmts) || stmtsHaveAcc(s.elseStmts) || stmtsHaveAcc(s.body) ||
      stmtsHaveAcc(s.catchBody) || stmtsHaveAcc(s.finallyBody)) return true;
  for (const auto &c : s.cases) if (exprHasAcc(c.test.get()) || stmtsHaveAcc(c.body)) return true;
  return false;
}
bool stmtsHaveAcc(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) if (stmtHasAcc(s)) return true;
  return false;
}

std::string extractAccCompType(llvm::StringRef ownerType) {
  std::string t = stripNullish(ownerType);
  if (llvm::StringRef(t).starts_with("Accumulate<")) {
    return unwrapGenericArg(t, "Accumulate<");
  }
  return t;
}

std::unique_ptr<HirExpr> mkU32Lit(uint32_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "int_lit"; e->type = "u32"; e->intVal = std::to_string(v); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkU64Lit(uint64_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "int_lit"; e->type = "u64"; e->intVal = std::to_string(v); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkF32Zero(const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "float_lit"; e->type = "f32"; e->floatVal = "0.0"; e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkExternCall(const std::string &sym, const std::string &retTy,
                                      std::vector<std::unique_ptr<HirExpr>> args,
                                      const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "call";
  e->target = "extern:" + sym;
  e->name = sym;
  e->op = sym;
  e->type = retTy;
  e->args = std::move(args);
  e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkLocalVar(const std::string &name, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "local"; e->name = name; e->type = ty; e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkAccScratchWrite(const std::string &op, const std::string &bufName,
                                           std::unique_ptr<HirExpr> off, std::unique_ptr<HirExpr> val,
                                           const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "scratch_op"; e->op = op; e->type = "u32";
  e->receiver = mkLocalVar(bufName, "ScratchSpan<u8>", sp);
  e->args.push_back(std::move(off));
  e->args.push_back(std::move(val));
  e->span = sp;
  return e;
}

HirStmt mkAccVar(const std::string &name, const std::string &ty, bool mut,
                 std::unique_ptr<HirExpr> init, const HirSpan &sp) {
  HirStmt s;
  s.kind = "var"; s.name = name; s.type = ty; s.mutableVar = mut; s.expr = std::move(init); s.span = sp;
  return s;
}

HirStmt mkAccAssign(const std::string &name, const std::string &ty,
                    std::unique_ptr<HirExpr> rhs, const HirSpan &sp) {
  auto a = std::make_unique<HirExpr>();
  a->kind = "assign"; a->op = "="; a->type = ty;
  a->left = mkLocalVar(name, ty, sp); a->right = std::move(rhs); a->span = sp;
  HirStmt s; s.kind = "expr"; s.expr = std::move(a); s.span = sp;
  return s;
}

void emitCompNameScratchStmts(std::vector<HirStmt> &out, const std::string &markName,
                               const std::string &bufName, const std::string &posName,
                               llvm::StringRef compName, const HirSpan &sp) {
  auto mk = std::make_unique<HirExpr>();
  mk->kind = "scratch_op"; mk->op = "scope_mark"; mk->type = "u64"; mk->span = sp;
  out.push_back(mkAccVar(markName, "u64", false, std::move(mk), sp));

  auto al = std::make_unique<HirExpr>();
  al->kind = "scratch_op"; al->op = "alloc_span"; al->ownerType = "u8"; al->type = "ScratchSpan<u8>";
  al->args.push_back(mkU32Lit(static_cast<uint32_t>(compName.size()), sp)); al->span = sp;
  out.push_back(mkAccVar(bufName, "ScratchSpan<u8>", false, std::move(al), sp));
  out.push_back(mkAccVar(posName, "u32", true, mkU32Lit(0, sp), sp));

  size_t i = 0;
  while (i < compName.size()) {
    size_t rem = compName.size() - i;
    if (rem >= 8) {
      uint64_t v = 0; std::memcpy(&v, compName.data() + i, 8);
      out.push_back(mkAccAssign(posName, "u32", mkAccScratchWrite("write_u64_le", bufName, mkLocalVar(posName, "u32", sp), mkU64Lit(v, sp), sp), sp));
      i += 8;
    } else if (rem >= 4) {
      uint32_t v = 0; std::memcpy(&v, compName.data() + i, 4);
      out.push_back(mkAccAssign(posName, "u32", mkAccScratchWrite("write_u32_le", bufName, mkLocalVar(posName, "u32", sp), mkU32Lit(v, sp), sp), sp));
      i += 4;
    } else if (rem >= 2) {
      uint16_t v = 0; std::memcpy(&v, compName.data() + i, 2);
      auto lit = mkU32Lit(v, sp); lit->type = "u16";
      out.push_back(mkAccAssign(posName, "u32", mkAccScratchWrite("write_u16_le", bufName, mkLocalVar(posName, "u32", sp), std::move(lit), sp), sp));
      i += 2;
    } else {
      auto lit = mkU32Lit(static_cast<uint8_t>(compName[i]), sp); lit->type = "u8";
      out.push_back(mkAccAssign(posName, "u32", mkAccScratchWrite("write_u8", bufName, mkLocalVar(posName, "u32", sp), std::move(lit), sp), sp));
      ++i;
    }
  }
  HirStmt fin;
  fin.kind = "expr";
  fin.expr = mkAccScratchWrite("fmt_finalize", bufName, mkLocalVar(posName, "u32", sp), mkU32Lit(0, sp), sp);
  fin.span = sp;
  out.push_back(std::move(fin));
}

void emitScopeRestoreStmt(std::vector<HirStmt> &out, const std::string &markName, const HirSpan &sp) {
  auto r = std::make_unique<HirExpr>();
  r->kind = "scratch_op"; r->op = "scope_restore"; r->type = "void";
  r->receiver = mkLocalVar(markName, "u64", sp); r->span = sp;
  HirStmt s; s.kind = "expr"; s.expr = std::move(r); s.span = sp;
  out.push_back(std::move(s));
}

struct AccRewriteCtx {
  const HirProgram &prog;
  std::string systemName;
  uint32_t systemIdx = 0;
  uint32_t seq = 0;
  std::string chunkOrderCtrVar;
  std::string localSeqCtrVar;
  std::vector<AccumulateQueryMeta> &queries;
  std::vector<HirDiagnostic> &diags;

  void recordMeta(const std::string &compName, const std::string &fieldName, const std::string &opKind) {
    queries.push_back({systemName, compName, fieldName, opKind});
  }

  void emitIncCounterStmt(std::vector<HirStmt> &out, const std::string &ctrVar,
                          const std::string &ty, const HirSpan &sp) {
    auto inc = std::make_unique<HirExpr>();
    inc->kind = "binary";
    inc->op = "+";
    inc->type = ty;
    inc->left = mkLocalVar(ctrVar, ty, sp);
    inc->right = (ty == "u64") ? mkU64Lit(1, sp) : mkU32Lit(1, sp);
    inc->span = sp;
    out.push_back(mkAccAssign(ctrVar, ty, std::move(inc), sp));
  }

  void emitAccCall(std::vector<HirStmt> &out, const std::string &sym,
                   const std::string &chunkOrdTmp, const std::string &entTmp,
                   uint32_t packedFieldId, uint32_t opCode,
                   std::unique_ptr<HirExpr> valExpr, const std::string &bufTmp,
                   const HirSpan &sp) {
    std::vector<std::unique_ptr<HirExpr>> cArgs;
    cArgs.push_back(mkU32Lit(systemIdx, sp));
    cArgs.push_back(mkLocalVar(chunkOrdTmp, "u64", sp));
    cArgs.push_back(mkLocalVar(localSeqCtrVar, "u32", sp));
    cArgs.push_back(mkLocalVar(entTmp, "u64", sp));
    cArgs.push_back(mkU32Lit(packedFieldId, sp));
    cArgs.push_back(mkU32Lit(opCode, sp));
    cArgs.push_back(std::move(valExpr));
    cArgs.push_back(mkLocalVar(bufTmp, "ScratchSpan<u8>", sp));
    HirStmt callSt;
    callSt.kind = "expr";
    callSt.expr = mkExternCall(sym, "void", std::move(cArgs), sp);
    callSt.span = sp;
    out.push_back(std::move(callSt));
    emitIncCounterStmt(out, localSeqCtrVar, "u32", sp);
  }

  void rewriteStmts(std::vector<HirStmt> &stmts) {
    static constexpr const char *kVecComps[4] = {"x", "y", "z", "w"};
    std::vector<HirStmt> out;
    out.reserve(stmts.size());
    for (auto &s : stmts) {
      if (s.kind == "expr" && s.expr && s.expr->kind == "method_call") {
        std::string opKind;
        uint32_t opCode = 0;
        if (isAccOpName(s.expr->op, opKind, opCode)) {
          const HirSpan sp = s.span;
          std::string compKey = extractAccCompType(!s.expr->ownerType.empty() ? s.expr->ownerType
                                                   : (s.expr->receiver ? s.expr->receiver->type : ""));
          const HirTypeDecl *td = prog.findType(compKey);
          std::string compName = td ? td->name : compKey;
          if (!td || (td->kind != "component" && td->kind != "value")) {
            addAccDiag(diags, "r10-component-nonvalue",
                       "@system '" + systemName + "' Accumulate<" + compName +
                           "> requires a @component or @value type", sp);
            continue;
          }
          const uint32_t bindId = seq++;
          std::string entTmp = "__acc_ent_" + std::to_string(bindId);
          std::string valTmp = "__acc_val_" + std::to_string(bindId);
          std::string mkTmp = "__acc_mk_" + std::to_string(bindId);
          std::string bufTmp = "__acc_comp_" + std::to_string(bindId);
          std::string posTmp = "__acc_pos_" + std::to_string(bindId);
          std::unique_ptr<HirExpr> entArg = s.expr->args.size() >= 1 ? std::move(s.expr->args[0]) : mkU64Lit(0, sp);
          std::unique_ptr<HirExpr> valArg = s.expr->args.size() >= 2 ? std::move(s.expr->args[1]) : nullptr;
          std::string entTy = entArg->type.empty() ? "u64" : entArg->type;
          out.push_back(mkAccVar(entTmp, std::move(entTy), false, std::move(entArg), sp));
          if (valArg) {
            out.push_back(mkAccVar(valTmp, td->id, false, std::move(valArg), sp));
          }
          std::string chunkOrdTmp = "__acc_co_" + std::to_string(bindId);
          const bool hasEmitCall = (valArg != nullptr || s.expr->args.size() >= 2);
          if (hasEmitCall) {
            out.push_back(mkAccVar(chunkOrdTmp, "u64", false, mkLocalVar(chunkOrderCtrVar, "u64", sp), sp));
            emitCompNameScratchStmts(out, mkTmp, bufTmp, posTmp, compName, sp);
          }

          bool anyNumeric = false;
          uint32_t declFieldIdx = 0;
          for (const auto &f : td->fields) {
            if (f.isStatic) continue;
            const uint32_t baseFieldIdx = (f.index >= 0) ? static_cast<uint32_t>(f.index) : declFieldIdx;
            ++declFieldIdx;
            const int vecLen = accVecComponentCount(f.type);
            if (vecLen > 0) {
              anyNumeric = true;
              for (int vi = 0; vi < vecLen; ++vi) {
                recordMeta(compName, f.name + "." + kVecComps[vi], opKind);
                if (hasEmitCall) {
                  auto fldGet = std::make_unique<HirExpr>();
                  fldGet->kind = "prop_get"; fldGet->receiver = mkLocalVar(valTmp, td->id, sp);
                  fldGet->ownerType = td->id; fldGet->name = f.name; fldGet->fieldIndex = f.index;
                  fldGet->type = f.type; fldGet->span = sp;

                  auto compGet = std::make_unique<HirExpr>();
                  compGet->kind = "prop_get"; compGet->receiver = std::move(fldGet);
                  compGet->ownerType = stripAccTypeDecorations(f.type).str();
                  compGet->name = kVecComps[vi]; compGet->fieldIndex = vi;
                  compGet->type = "f32"; compGet->span = sp;

                  const uint32_t packedFieldId =
                      (baseFieldIdx & 0xFFFFu) | ((static_cast<uint32_t>(vi) & 0xFu) << 16);
                  emitAccCall(out, "__tsfg_p4_acc_emit_f32", chunkOrdTmp, entTmp,
                              packedFieldId, opCode, std::move(compGet), bufTmp, sp);
                }
              }
              continue;
            }
            const char *suffix = accScalarSuffix(f.type);
            if (!suffix) continue;
            anyNumeric = true;
            recordMeta(compName, f.name, opKind);
            if (hasEmitCall) {
              std::string sym = std::string("__tsfg_p4_acc_emit_") + suffix;
              auto fldGet = std::make_unique<HirExpr>();
              fldGet->kind = "prop_get"; fldGet->receiver = mkLocalVar(valTmp, td->id, sp);
              fldGet->ownerType = td->id; fldGet->name = f.name; fldGet->fieldIndex = f.index;
              fldGet->type = f.type; fldGet->span = sp;
              const uint32_t packedFieldId = (baseFieldIdx & 0xFFFFu);
              emitAccCall(out, sym, chunkOrdTmp, entTmp,
                          packedFieldId, opCode, std::move(fldGet), bufTmp, sp);
            }
          }
          if (hasEmitCall) {
            emitScopeRestoreStmt(out, mkTmp, sp);
          }
          if (!anyNumeric) {
            addAccDiag(diags, "r10-ecs-accumulate-nonnumeric",
                       "@system '" + systemName + "' Accumulate<" + compName +
                           "> has no numeric fields", sp);
          }
          continue;
        }
      }
      if (s.kind == "ecs_for_query" && stmtHasAcc(s)) {
        const HirSpan sp = s.span;
        rewriteStmts(s.body);
        std::vector<HirStmt> newBody;
        newBody.reserve(s.body.size() + 1);
        emitIncCounterStmt(newBody, chunkOrderCtrVar, "u64", sp);
        for (auto &bs : s.body) newBody.push_back(std::move(bs));
        s.body = std::move(newBody);
        out.push_back(std::move(s));
        continue;
      }
      if (s.init) {
        std::vector<HirStmt> one;
        one.push_back(std::move(*s.init));
        rewriteStmts(one);
        *s.init = std::move(one[0]);
      }
      rewriteStmts(s.thenStmts);
      rewriteStmts(s.elseStmts);
      rewriteStmts(s.body);
      rewriteStmts(s.catchBody);
      rewriteStmts(s.finallyBody);
      for (auto &c : s.cases) rewriteStmts(c.body);
      out.push_back(std::move(s));
    }
    stmts = std::move(out);
  }
};

} // namespace

bool programHasEcsV4Accumulate(const HirProgram &prog) {
  for (const auto &fn : prog.functions) {
    if (fn.ecsSystem.has_value()) {
      for (const auto &acc : fn.ecsSystem->accesses) {
        if (acc.access == "accumulate") return true;
      }
    }
    if (stmtsHaveAcc(fn.body)) return true;
  }
  return false;
}

bool verifyAndLowerEcsV4Accumulate(HirProgram &prog,
                                   EcsV4AccumulateInfo &outInfo,
                                   std::vector<HirDiagnostic> &diags) {
  outInfo = EcsV4AccumulateInfo{};
  const size_t startDiags = diags.size();
  uint32_t sysIdx = 0;

  for (auto &fn : prog.functions) {
    const std::string sysName = fn.ecsSystem.has_value() && !fn.ecsSystem->name.empty()
                                    ? fn.ecsSystem->name
                                    : fn.name;
    if (fn.ecsSystem.has_value()) {
      bool sawWrite = false;
      std::set<std::string> writeComps;
      for (const auto &acc : fn.ecsSystem->accesses) {
        if (acc.access == "write" || acc.access == "lookup_write") {
          sawWrite = true;
          writeComps.insert(acc.componentId.empty() ? acc.component : acc.componentId);
        }
      }
      for (const auto &acc : fn.ecsSystem->accesses) {
        if (acc.access != "accumulate") continue;
        std::string key = acc.componentId.empty() ? acc.component : acc.componentId;
        const HirTypeDecl *td = prog.findType(key);
        std::string compName = td ? td->name : acc.component;
        if (!td || (td->kind != "component" && td->kind != "value")) {
          addAccDiag(diags, "r10-component-nonvalue",
                     "@system '" + sysName + "' Accumulate<" + compName +
                         "> requires a @component or @value type", fn.span);
          continue;
        }
        if (sawWrite && writeComps.count(key)) {
          addAccDiag(diags, "r10-query-alias-conflict",
                     "@system '" + sysName + "' aliases component '" + compName +
                         "' with conflicting write/accumulate access", fn.span);
          continue;
        }
        bool hasNum = false;
        static constexpr const char *kVecComps[4] = {"x", "y", "z", "w"};
        for (const auto &f : td->fields) {
          if (f.isStatic) continue;
          const int vecLen = accVecComponentCount(f.type);
          if (vecLen > 0) {
            hasNum = true;
            for (int vi = 0; vi < vecLen; ++vi) {
              outInfo.queries.push_back({sysName, compName, f.name + "." + kVecComps[vi], "add"});
            }
          } else if (accScalarSuffix(f.type) != nullptr) {
            hasNum = true;
            outInfo.queries.push_back({sysName, compName, f.name, "add"});
          }
        }
        if (!hasNum) {
          addAccDiag(diags, "r10-ecs-accumulate-nonnumeric",
                     "@system '" + sysName + "' Accumulate<" + compName +
                         "> requires at least one numeric field", fn.span);
        }
      }
    }

    if (stmtsHaveAcc(fn.body)) {
      const std::string coCtr = "__acc_chunk_ord_ctr";
      const std::string seqCtr = "__acc_local_seq_ctr";
      AccRewriteCtx ctx{prog, sysName, sysIdx, 0, coCtr, seqCtr, outInfo.queries, diags};
      ctx.rewriteStmts(fn.body);
      std::vector<HirStmt> prefixed;
      prefixed.reserve(fn.body.size() + 2);
      prefixed.push_back(mkAccVar(coCtr, "u64", true, mkU64Lit(0, fn.span), fn.span));
      prefixed.push_back(mkAccVar(seqCtr, "u32", true, mkU32Lit(0, fn.span), fn.span));
      for (auto &bs : fn.body) prefixed.push_back(std::move(bs));
      fn.body = std::move(prefixed);
    }
    if (fn.ecsSystem.has_value()) ++sysIdx;
  }

  // Canonical sort & dedup matching contracts/tmeta.schema.json 1.6.0 `accumulateQueryLayout`.
  auto keyOf = [](const AccumulateQueryMeta &q) {
    return std::tie(q.systemName, q.compName, q.fieldName, q.opKind);
  };
  std::sort(outInfo.queries.begin(), outInfo.queries.end(),
            [&](const AccumulateQueryMeta &a, const AccumulateQueryMeta &b) {
              return keyOf(a) < keyOf(b);
            });
  outInfo.queries.erase(
      std::unique(outInfo.queries.begin(), outInfo.queries.end(),
                  [&](const AccumulateQueryMeta &a, const AccumulateQueryMeta &b) {
                    return keyOf(a) == keyOf(b);
                  }),
      outInfo.queries.end());

  return diags.size() == startDiags;
}

llvm::json::Array buildAccumulateQueriesJson(const EcsV4AccumulateInfo &info) {
  llvm::json::Array arr;
  for (const auto &q : info.queries) {
    arr.push_back(llvm::json::Object{
        {"compName", q.compName},
        {"fieldName", q.fieldName},
        {"opKind", q.opKind},
        {"systemName", q.systemName},
    });
  }
  return arr;
}

} // namespace tsfg::unified
