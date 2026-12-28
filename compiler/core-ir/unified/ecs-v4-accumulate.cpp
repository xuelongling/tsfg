// SPDX-License-Identifier: MIT
#include "ecs-v4-accumulate.h"
#include <algorithm>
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

bool isNumericAccFieldType(llvm::StringRef rawTy) {
  std::string s = stripNullish(rawTy);
  llvm::StringRef t = llvm::StringRef(s).trim();
  t.consume_front("ro:deep:");
  t.consume_front("ro:");
  return t == "f32" || t == "f64" || t == "number" ||
         t == "i8" || t == "i16" || t == "i32" || t == "i64" || t == "isize" ||
         t == "u8" || t == "u16" || t == "u32" || t == "u64" || t == "usize";
}

bool isFloatAccFieldType(llvm::StringRef rawTy) {
  std::string s = stripNullish(rawTy);
  llvm::StringRef t = llvm::StringRef(s).trim();
  return t == "f32" || t == "f64" || t == "number";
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

struct AccRewriteCtx {
  const HirProgram &prog;
  std::string systemName;
  uint32_t systemIdx = 0;
  uint32_t seq = 0;
  std::vector<AccumulateQueryMeta> &queries;
  std::vector<HirDiagnostic> &diags;

  void recordMeta(const std::string &compName, const std::string &fieldName, const std::string &opKind) {
    queries.push_back({systemName, compName, fieldName, opKind});
  }

  void rewriteStmts(std::vector<HirStmt> &stmts) {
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
          std::string entTmp = "__acc_ent_" + std::to_string(seq);
          std::string valTmp = "__acc_val_" + std::to_string(seq);
          ++seq;
          std::unique_ptr<HirExpr> entArg = s.expr->args.size() >= 1 ? std::move(s.expr->args[0]) : mkU64Lit(0, sp);
          std::unique_ptr<HirExpr> valArg = s.expr->args.size() >= 2 ? std::move(s.expr->args[1]) : nullptr;
          HirStmt entBind;
          entBind.kind = "var"; entBind.name = entTmp; entBind.type = entArg->type.empty() ? "u64" : entArg->type;
          entBind.expr = std::move(entArg); entBind.span = sp;
          out.push_back(std::move(entBind));
          if (valArg) {
            HirStmt valBind;
            valBind.kind = "var"; valBind.name = valTmp; valBind.type = td->id;
            valBind.expr = std::move(valArg); valBind.span = sp;
            out.push_back(std::move(valBind));
          }
          bool anyNumeric = false;
          for (const auto &f : td->fields) {
            if (f.isStatic) continue;
            if (!isNumericAccFieldType(f.type)) continue;
            anyNumeric = true;
            recordMeta(compName, f.name, opKind);
            if (!valArg && s.expr->args.size() < 2) {
              // Emitted only when delta expression exists; otherwise keep metadata only.
              continue;
            }
            const bool isFlt = isFloatAccFieldType(f.type);
            std::string sym = isFlt ? "__tsfg_p4_acc_emit_f32" : "__tsfg_p4_acc_emit_i32";
            auto entLocal = std::make_unique<HirExpr>();
            entLocal->kind = "local"; entLocal->name = entTmp; entLocal->type = "u64"; entLocal->span = sp;
            auto fldRecv = std::make_unique<HirExpr>();
            fldRecv->kind = "local"; fldRecv->name = valTmp; fldRecv->type = td->id; fldRecv->span = sp;
            auto fldGet = std::make_unique<HirExpr>();
            fldGet->kind = "prop_get"; fldGet->receiver = std::move(fldRecv);
            fldGet->ownerType = td->id; fldGet->name = f.name; fldGet->fieldIndex = f.index;
            fldGet->type = f.type; fldGet->span = sp;
            std::vector<std::unique_ptr<HirExpr>> cArgs;
            cArgs.push_back(mkU32Lit(systemIdx, sp));
            cArgs.push_back(mkU64Lit(0, sp));
            cArgs.push_back(mkU32Lit(static_cast<uint32_t>(f.index), sp));
            cArgs.push_back(std::move(entLocal));
            cArgs.push_back(mkU32Lit(static_cast<uint32_t>(f.index), sp));
            cArgs.push_back(mkU32Lit(opCode, sp));
            cArgs.push_back(isFlt ? std::move(fldGet) : std::move(fldGet));
            HirStmt callSt;
            callSt.kind = "expr";
            callSt.expr = mkExternCall(sym, "void", std::move(cArgs), sp);
            callSt.span = sp;
            out.push_back(std::move(callSt));
          }
          if (!anyNumeric) {
            addAccDiag(diags, "r10-ecs-accumulate-nonnumeric",
                       "@system '" + systemName + "' Accumulate<" + compName +
                           "> has no numeric fields", sp);
          }
          continue;
        }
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
        for (const auto &f : td->fields) {
          if (f.isStatic) continue;
          if (isNumericAccFieldType(f.type)) {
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

    AccRewriteCtx ctx{prog, sysName, sysIdx, 0, outInfo.queries, diags};
    ctx.rewriteStmts(fn.body);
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
