// SPDX-License-Identifier: MIT
// Wave 3 P1-A Rollback Determinism Verifier (`r10-rollback-global-mutation`) and
// unified Core IR lowering for `detSinF32..detLog2F32`, `fx32`/`fx64`/`Vec2fx`/`Vec3fx`,
// `Pcg32`, and `Xoroshiro128Plus`. Zero new `.tbc` opcodes; VM === AOT bit-exact.
#include "rollback-verify.h"
#include <algorithm>
#include <map>
#include <queue>
#include <set>
#include <string>

namespace tsfg::unified {

namespace {

void addRbDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
               std::string msg, const HirSpan &span) {
  HirDiagnostic d;
  d.code = code.str();
  d.ruleId = "r10-rollback";
  d.phase = "semantic";
  d.severity = "error";
  d.message = std::move(msg);
  d.span = span;
  diags.push_back(std::move(d));
}

bool isFnRollbackSafe(const HirFunction &fn) {
  if (fn.fnMeta && fn.fnMeta->rollbackSafe) return true;
  if (fn.ecsSystem && fn.ecsSystem->rollbackSafe) return true;
  for (const auto &m : fn.markers) {
    if (m == "rollback_safe") return true;
  }
  return false;
}

bool hasRbDiagForFn(const std::vector<HirDiagnostic> &diags, llvm::StringRef fnName) {
  std::string needle = "'" + fnName.str() + "'";
  for (const auto &d : diags) {
    if (d.code == "r10-rollback-global-mutation" &&
        d.message.find(needle) != std::string::npos) {
      return true;
    }
  }
  return false;
}

bool isDetMathFixedPrngOp(llvm::StringRef op) {
  return op == "detSinF32" || op == "detSinF64" ||
         op == "detCosF32" || op == "detCosF64" ||
         op == "detSinCosF32" ||
         op == "detAtan2F32" || op == "detAtan2F64" ||
         op == "detAcosF32" || op == "detExpF32" || op == "detLog2F32" ||
         op == "fx32FromI32" || op == "fx32ToI32" ||
         op == "fx32FromRaw" || op == "fx32ToRaw" ||
         op == "fx64FromI64" || op == "fx64ToI64" ||
         op == "fx64FromRaw" || op == "fx64ToRaw" ||
         op == "fxMul" || op == "fxDiv" || op == "fxSqrt" ||
         op == "fx64Mul" || op == "fx64Div" || op == "fx64Sqrt" ||
         op == "fxSin" || op == "fxCos" ||
         op == "vec2fx" || op == "vec3fx" ||
         op == "pcg32Seed" || op == "xoroshiro128PlusSeed";
}

bool isPrngMethodOp(const HirExpr *e) {
  if (!e || e->kind != "method_call") return false;
  return e->op == "pcg32_next" || e->op == "xoro_next" ||
         (e->ownerType == "Pcg32" && e->name == "nextU32") ||
         (e->ownerType == "Xoroshiro128Plus" && e->name == "nextU64");
}

bool isFxTypeName(llvm::StringRef t) {
  return t == "fx32" || t == "fx64" || t == "Vec2fx" || t == "Vec3fx" ||
         t == "Pcg32" || t == "Xoroshiro128Plus";
}

// ============================================================================
// Part 1: Transitive `r10-rollback-global-mutation` Verifier
// ============================================================================

struct FnRollbackFacts {
  std::string mutableGlobal;
  std::string mutableGlobalKind; // "mutates" | "reads"
  std::string externCall;
  bool indirectCall = false;
  HirSpan badSpan;
  std::vector<std::string> callees;
};

using TypeChildrenMap = std::map<std::string, std::vector<std::string>>;

void collectTypeAndDescendants(llvm::StringRef rawType, const HirProgram &prog,
                               const TypeChildrenMap &childrenMap,
                               std::vector<const HirTypeDecl *> &out,
                               std::set<std::string> &seen) {
  std::string s = stripNullish(rawType);
  llvm::StringRef ref(s);
  int depth = 0;
  size_t start = 0;
  for (size_t i = 0; i <= ref.size(); ++i) {
    if (i < ref.size()) {
      char c = ref[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>' || c == ')' || c == ']') depth--;
      else if (c != '|' || depth != 0) continue;
    }
    llvm::StringRef part = ref.slice(start, i).trim();
    start = i + 1;
    if (part.empty()) continue;
    const HirTypeDecl *td = prog.findType(part);
    if (!td) continue;
    std::vector<std::string> work;
    work.push_back(td->id);
    while (!work.empty()) {
      std::string cur = std::move(work.back());
      work.pop_back();
      if (!seen.insert(cur).second) continue;
      if (const HirTypeDecl *ctd = prog.findType(cur)) {
        out.push_back(ctd);
        auto it = childrenMap.find(cur);
        if (it != childrenMap.end()) {
          for (const auto &ch : it->second) work.push_back(ch);
        }
      }
    }
  }
}

void addMethodCallees(const HirExpr *e, const HirProgram &prog,
                      const TypeChildrenMap &childrenMap,
                      llvm::StringRef kind, FnRollbackFacts &facts) {
  std::string owner = !e->ownerType.empty()
                          ? e->ownerType
                          : (e->receiver ? e->receiver->type : std::string());
  if (owner.empty()) return;
  std::vector<const HirTypeDecl *> tds;
  std::set<std::string> seen;
  collectTypeAndDescendants(owner, prog, childrenMap, tds, seen);
  for (const HirTypeDecl *td : tds) {
    for (const auto &m : td->methods) {
      if (m.kind != kind) continue;
      bool match = (!e->name.empty() && m.name == e->name) ||
                   (kind == "method" && e->vtableSlot >= 0 && m.vtableSlot == e->vtableSlot);
      if (!match || m.functionId.empty()) continue;
      if (llvm::StringRef(m.functionId).starts_with("extern:")) {
        if (facts.externCall.empty()) {
          facts.externCall = !m.name.empty() ? m.name : m.functionId;
          facts.badSpan = e->span;
        }
      } else if (prog.findFunction(m.functionId)) {
        facts.callees.push_back(m.functionId);
      }
    }
  }
}

void scanExprForRollback(const HirExpr *e, const HirProgram &prog,
                         const TypeChildrenMap &childrenMap,
                         bool inWriteTarget, FnRollbackFacts &facts) {
  if (!e) return;
  if (e->kind == "global") {
    const HirGlobal *g = prog.findGlobal(e->target);
    bool isMut = (!g || g->mutableVar);
    if (isMut && facts.mutableGlobal.empty()) {
      facts.mutableGlobal = g ? g->name : (!e->name.empty() ? e->name : e->target);
      facts.mutableGlobalKind = inWriteTarget ? "mutates" : "reads";
      facts.badSpan = e->span;
    } else if (isMut && inWriteTarget && facts.mutableGlobalKind == "reads") {
      facts.mutableGlobal = g ? g->name : (!e->name.empty() ? e->name : e->target);
      facts.mutableGlobalKind = "mutates";
      facts.badSpan = e->span;
    }
    return;
  }
  if (e->kind == "assign" || e->kind == "update") {
    scanExprForRollback(e->left.get(), prog, childrenMap, true, facts);
    scanExprForRollback(e->right.get(), prog, childrenMap, false, facts);
    return;
  }
  if (e->kind == "call_indirect" || e->kind == "opt_call") {
    if (!facts.indirectCall) {
      facts.indirectCall = true;
      if (facts.badSpan.file.empty()) facts.badSpan = e->span;
    }
  }
  if (e->kind == "call" || e->kind == "method_call" ||
      e->kind == "super_method" || e->kind == "new" ||
      e->kind == "closure" || e->kind == "fn_ref") {
    if (llvm::StringRef(e->target).starts_with("extern:")) {
      if (facts.externCall.empty()) {
        facts.externCall = !e->name.empty() ? e->name : e->target;
        facts.badSpan = e->span;
      }
    } else if (!e->target.empty() && prog.findFunction(e->target)) {
      facts.callees.push_back(e->target);
    } else if (e->kind == "method_call" && e->target.empty()) {
      addMethodCallees(e, prog, childrenMap, "method", facts);
    }
  }
  if (e->kind == "prop_get") {
    addMethodCallees(e, prog, childrenMap, "getter", facts);
  } else if (e->kind == "prop_set") {
    addMethodCallees(e, prog, childrenMap, "setter", facts);
  }
  scanExprForRollback(e->left.get(), prog, childrenMap, false, facts);
  scanExprForRollback(e->right.get(), prog, childrenMap, false, facts);
  scanExprForRollback(e->cond.get(), prog, childrenMap, false, facts);
  scanExprForRollback(e->thenExpr.get(), prog, childrenMap, false, facts);
  scanExprForRollback(e->elseExpr.get(), prog, childrenMap, false, facts);
  scanExprForRollback(e->receiver.get(), prog, childrenMap, false, facts);
  for (const auto &a : e->args) scanExprForRollback(a.get(), prog, childrenMap, false, facts);
  for (const auto &p : e->props) scanExprForRollback(p.value.get(), prog, childrenMap, false, facts);
}

void scanStmtsForRollback(const std::vector<HirStmt> &stmts, const HirProgram &prog,
                          const TypeChildrenMap &childrenMap, FnRollbackFacts &facts);

void scanStmtForRollback(const HirStmt &s, const HirProgram &prog,
                         const TypeChildrenMap &childrenMap, FnRollbackFacts &facts) {
  scanExprForRollback(s.expr.get(), prog, childrenMap, false, facts);
  scanExprForRollback(s.cond.get(), prog, childrenMap, false, facts);
  scanExprForRollback(s.update.get(), prog, childrenMap, false, facts);
  if (s.init) scanStmtForRollback(*s.init, prog, childrenMap, facts);
  scanStmtsForRollback(s.thenStmts, prog, childrenMap, facts);
  scanStmtsForRollback(s.elseStmts, prog, childrenMap, facts);
  scanStmtsForRollback(s.body, prog, childrenMap, facts);
  scanStmtsForRollback(s.catchBody, prog, childrenMap, facts);
  scanStmtsForRollback(s.finallyBody, prog, childrenMap, facts);
  for (const auto &c : s.cases) {
    scanExprForRollback(c.test.get(), prog, childrenMap, false, facts);
    scanStmtsForRollback(c.body, prog, childrenMap, facts);
  }
}

void scanStmtsForRollback(const std::vector<HirStmt> &stmts, const HirProgram &prog,
                          const TypeChildrenMap &childrenMap, FnRollbackFacts &facts) {
  for (const auto &s : stmts) scanStmtForRollback(s, prog, childrenMap, facts);
}

bool exprUsesP1A(const HirExpr *e) {
  if (!e) return false;
  if (e->kind == "math_op" && isDetMathFixedPrngOp(e->op)) return true;
  if (isPrngMethodOp(e)) return true;
  if (isFxTypeName(e->type) || isFxTypeName(e->ownerType)) return true;
  if (exprUsesP1A(e->left.get()) || exprUsesP1A(e->right.get()) ||
      exprUsesP1A(e->cond.get()) || exprUsesP1A(e->thenExpr.get()) ||
      exprUsesP1A(e->elseExpr.get()) || exprUsesP1A(e->receiver.get())) {
    return true;
  }
  for (const auto &a : e->args) if (exprUsesP1A(a.get())) return true;
  for (const auto &p : e->props) if (exprUsesP1A(p.value.get())) return true;
  return false;
}

bool stmtsUseP1A(const std::vector<HirStmt> &stmts);

bool stmtUsesP1A(const HirStmt &s) {
  if (isFxTypeName(s.type)) return true;
  if (exprUsesP1A(s.expr.get()) || exprUsesP1A(s.cond.get()) || exprUsesP1A(s.update.get())) {
    return true;
  }
  if (s.init && stmtUsesP1A(*s.init)) return true;
  if (stmtsUseP1A(s.thenStmts) || stmtsUseP1A(s.elseStmts) ||
      stmtsUseP1A(s.body) || stmtsUseP1A(s.catchBody) || stmtsUseP1A(s.finallyBody)) {
    return true;
  }
  for (const auto &c : s.cases) {
    if (exprUsesP1A(c.test.get()) || stmtsUseP1A(c.body)) return true;
  }
  return false;
}

bool stmtsUseP1A(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) if (stmtUsesP1A(s)) return true;
  return false;
}

// ============================================================================
// Part 2: Pure HIR Builders & Synthetic Helpers
// ============================================================================

std::unique_ptr<HirExpr> mkLocal(const std::string &name, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "local"; e->name = name; e->type = ty; e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkInt(const std::string &ty, const std::string &val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = ty; e->intVal = val; e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkI32(int32_t v, const HirSpan &sp) { return mkInt("i32", std::to_string(v), sp); }
std::unique_ptr<HirExpr> mkU32(uint32_t v, const HirSpan &sp) { return mkInt("u32", std::to_string(v), sp); }
std::unique_ptr<HirExpr> mkI64(int64_t v, const HirSpan &sp) { return mkInt("i64", std::to_string(v), sp); }
std::unique_ptr<HirExpr> mkU64(uint64_t v, const HirSpan &sp) { return mkInt("u64", std::to_string(v), sp); }
std::unique_ptr<HirExpr> mkFloatBits(const std::string &ty, const std::string &hexBits,
                                     const std::string &textVal, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "float_lit"; e->type = ty; e->floatBits = hexBits; e->floatVal = textVal; e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkUnary(const std::string &op, const std::string &ty,
                                 std::unique_ptr<HirExpr> inner, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "unary"; e->op = op; e->type = ty; e->left = std::move(inner); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkBin(const std::string &op, const std::string &ty,
                               std::unique_ptr<HirExpr> l, std::unique_ptr<HirExpr> r,
                               const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "binary"; e->op = op; e->type = ty; e->left = std::move(l); e->right = std::move(r); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkConv(const std::string &dstTy, const std::string &convKind,
                                std::unique_ptr<HirExpr> src, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "convert"; e->type = dstTy; e->convKind = convKind; e->left = std::move(src); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkMathOp(const std::string &op, const std::string &retTy,
                                  std::vector<std::unique_ptr<HirExpr>> args, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "math_op"; e->op = op; e->name = op; e->type = retTy; e->args = std::move(args); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkMath1(const std::string &op, const std::string &retTy,
                                 std::unique_ptr<HirExpr> a, const HirSpan &sp) {
  std::vector<std::unique_ptr<HirExpr>> args; args.push_back(std::move(a)); return mkMathOp(op, retTy, std::move(args), sp);
}
std::unique_ptr<HirExpr> mkMath2(const std::string &op, const std::string &retTy,
                                 std::unique_ptr<HirExpr> a, std::unique_ptr<HirExpr> b, const HirSpan &sp) {
  std::vector<std::unique_ptr<HirExpr>> args; args.push_back(std::move(a)); args.push_back(std::move(b)); return mkMathOp(op, retTy, std::move(args), sp);
}
std::unique_ptr<HirExpr> mkFround(std::unique_ptr<HirExpr> f64Expr, const HirSpan &sp) {
  return mkMath1("fround", "f32", std::move(f64Expr), sp);
}
std::unique_ptr<HirExpr> mkCall(const std::string &target, const std::string &name, const std::string &retTy,
                                std::vector<std::unique_ptr<HirExpr>> args, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "call"; e->target = target; e->name = name; e->type = retTy; e->args = std::move(args); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkPropGet(std::unique_ptr<HirExpr> recv, const std::string &ownerTy,
                                   const std::string &fieldName, int32_t fieldIdx,
                                   const std::string &fieldTy, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "prop_get"; e->ownerType = ownerTy; e->name = fieldName;
  e->fieldIndex = fieldIdx; e->type = fieldTy; e->receiver = std::move(recv); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkPropSet(std::unique_ptr<HirExpr> recv, const std::string &ownerTy,
                                   const std::string &fieldName, int32_t fieldIdx,
                                   const std::string &fieldTy, std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "prop_set"; e->op = "="; e->ownerType = ownerTy; e->name = fieldName;
  e->fieldIndex = fieldIdx; e->type = fieldTy; e->receiver = std::move(recv); e->right = std::move(val); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkAssignLocal(const std::string &name, const std::string &ty,
                                       std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "assign"; e->op = "="; e->type = ty; e->left = mkLocal(name, ty, sp); e->right = std::move(val); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkNew(const std::string &typeName, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "new"; e->type = typeName; e->ownerType = typeName; e->span = sp; return e;
}
std::unique_ptr<HirExpr> cloneExpr(const HirExpr *e) {
  if (!e) return nullptr;
  auto out = std::make_unique<HirExpr>();
  out->kind = e->kind; out->type = e->type; out->op = e->op; out->name = e->name; out->target = e->target;
  out->intVal = e->intVal; out->floatVal = e->floatVal; out->floatBits = e->floatBits;
  out->boolVal = e->boolVal; out->strVal = e->strVal; out->codeUnits = e->codeUnits;
  out->envDepth = e->envDepth; out->envSlot = e->envSlot; out->fieldIndex = e->fieldIndex;
  out->vtableSlot = e->vtableSlot; out->ownerType = e->ownerType;
  out->left = cloneExpr(e->left.get()); out->right = cloneExpr(e->right.get());
  out->cond = cloneExpr(e->cond.get()); out->thenExpr = cloneExpr(e->thenExpr.get());
  out->elseExpr = cloneExpr(e->elseExpr.get()); out->receiver = cloneExpr(e->receiver.get());
  for (const auto &a : e->args) out->args.push_back(cloneExpr(a.get()));
  for (const auto &p : e->props) out->props.push_back({p.key, cloneExpr(p.value.get()), p.spread});
  out->prefix = e->prefix; out->optional = e->optional; out->delegate = e->delegate;
  out->typeArgs = e->typeArgs;
  out->convKind = e->convKind;
  out->span = e->span;
  return out;
}

HirStmt mkVar(const std::string &name, const std::string &ty, bool mut,
              std::unique_ptr<HirExpr> init, const HirSpan &sp) {
  HirStmt s; s.kind = "var"; s.name = name; s.type = ty;
  s.mutableVar = mut; s.expr = std::move(init); s.span = sp;
  return s;
}

HirStmt mkExprStmt(std::unique_ptr<HirExpr> e, const HirSpan &sp) {
  HirStmt s; s.kind = "expr"; s.expr = std::move(e); s.span = sp;
  return s;
}

HirStmt mkRet(std::unique_ptr<HirExpr> e, const HirSpan &sp) {
  HirStmt s; s.kind = "return"; s.expr = std::move(e); s.span = sp;
  return s;
}

HirStmt mkIf(std::unique_ptr<HirExpr> cond, std::vector<HirStmt> thenB,
             std::vector<HirStmt> elseB, const HirSpan &sp) {
  HirStmt s; s.kind = "if"; s.cond = std::move(cond);
  s.thenStmts = std::move(thenB); s.elseStmts = std::move(elseB); s.span = sp;
  return s;
}

HirStmt mkWhile(std::unique_ptr<HirExpr> cond, std::vector<HirStmt> body,
                const HirSpan &sp) {
  HirStmt s; s.kind = "while"; s.cond = std::move(cond);
  s.body = std::move(body); s.span = sp;
  return s;
}

std::vector<HirStmt> stmts1(HirStmt a) {
  std::vector<HirStmt> v;
  v.push_back(std::move(a));
  return v;
}

std::vector<HirStmt> stmts2(HirStmt a, HirStmt b) {
  std::vector<HirStmt> v;
  v.reserve(2);
  v.push_back(std::move(a));
  v.push_back(std::move(b));
  return v;
}

std::vector<std::unique_ptr<HirExpr>> exprs1(std::unique_ptr<HirExpr> a) {
  std::vector<std::unique_ptr<HirExpr>> v;
  v.push_back(std::move(a));
  return v;
}

std::vector<std::unique_ptr<HirExpr>> exprs2(std::unique_ptr<HirExpr> a,
                                             std::unique_ptr<HirExpr> b) {
  std::vector<std::unique_ptr<HirExpr>> v;
  v.reserve(2);
  v.push_back(std::move(a));
  v.push_back(std::move(b));
  return v;
}

std::vector<std::unique_ptr<HirExpr>> exprs3(std::unique_ptr<HirExpr> a,
                                             std::unique_ptr<HirExpr> b,
                                             std::unique_ptr<HirExpr> c) {
  std::vector<std::unique_ptr<HirExpr>> v;
  v.reserve(3);
  v.push_back(std::move(a));
  v.push_back(std::move(b));
  v.push_back(std::move(c));
  return v;
}

std::string normalizeFxType(llvm::StringRef t) {
  if (t == "fx32") return "i32";
  if (t == "fx64") return "i64";
  return t.str();
}

std::unique_ptr<HirExpr> coerceTo(std::unique_ptr<HirExpr> e, llvm::StringRef dstTy,
                                  const HirSpan &sp) {
  if (!e) return nullptr;
  std::string src = normalizeFxType(e->type);
  e->type = src;
  if (src == dstTy) return e;
  if (dstTy == "f64") return mkConv("f64", "checked", std::move(e), sp);
  if (dstTy == "f32") {
    if (src == "f64" || src == "number") return mkFround(std::move(e), sp);
    return mkFround(mkConv("f64", "checked", std::move(e), sp), sp);
  }
  if (dstTy == "i32") return mkConv("i32", "wrap", std::move(e), sp);
  if (dstTy == "i64") {
    if (src == "i32" || src == "i16" || src == "i8") {
      return mkConv("i64", "checked", std::move(e), sp);
    }
    return mkConv("i64", "wrap", std::move(e), sp);
  }
  if (dstTy == "u64") return mkConv("u64", "wrap", std::move(e), sp);
  return e;
}

// ============================================================================
// Part 3: Low-Level Rewrite Context
// ============================================================================

struct P1ARewriter {
  HirProgram &prog;
  std::vector<HirFunction> helpers;
  std::set<std::string> createdHelpers;
  int32_t nextTypeId = 1000;
  uint32_t tmpSeq = 0;

  P1ARewriter(HirProgram &p) : prog(p) {
    for (const auto &td : prog.types) {
      if (td.numericTypeId >= nextTypeId) nextTypeId = td.numericTypeId + 1;
    }
  }

  std::string freshTmp(llvm::StringRef prefix) {
    return "__tsfg_p1a_" + prefix.str() + "_" + std::to_string(tmpSeq++);
  }

  void ensureType(llvm::StringRef name, const std::vector<std::pair<std::string, std::string>> &fields) {
    if (prog.findType(name)) return;
    HirTypeDecl td;
    td.id = name.str();
    td.name = name.str();
    td.kind = "value";
    td.numericTypeId = nextTypeId++;
    for (size_t i = 0; i < fields.size(); ++i) {
      HirField f;
      f.name = fields[i].first;
      f.type = fields[i].second;
      f.index = static_cast<int32_t>(i);
      td.fields.push_back(std::move(f));
    }
    prog.types.push_back(std::move(td));
    prog.buildIndexes();
  }

  void ensureVec2fx() { ensureType("Vec2fx", {{"x", "i32"}, {"y", "i32"}}); }
  void ensureVec3fx() { ensureType("Vec3fx", {{"x", "i32"}, {"y", "i32"}, {"z", "i32"}}); }
  void ensurePcg32() { ensureType("Pcg32", {{"state", "u64"}, {"inc", "u64"}}); }
  void ensureXoro() { ensureType("Xoroshiro128Plus", {{"s0", "u64"}, {"s1", "u64"}}); }

  std::string ensureDetSinCosF32(const HirSpan &sp) {
    const std::string id = "p1a:det_sincos_f32";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_det_sincos_f32"; hf.kind = "function";
    hf.returnType = "Vec2f"; hf.span = sp;
    hf.params.push_back({"x", "f32", false, false, -1, nullptr});
    hf.body.push_back(mkVar("xd", "f64", false, mkConv("f64", "checked", mkLocal("x", "f32", sp), sp), sp));
    std::vector<std::unique_ptr<HirExpr>> vargs;
    vargs.push_back(mkFround(mkMath1("sin", "f64", mkLocal("xd", "f64", sp), sp), sp));
    vargs.push_back(mkFround(mkMath1("cos", "f64", mkLocal("xd", "f64", sp), sp), sp));
    auto ve = std::make_unique<HirExpr>();
    ve->kind = "vec_op"; ve->op = "vec2f"; ve->ownerType = "Vec2f"; ve->type = "Vec2f";
    ve->args = std::move(vargs); ve->span = sp;
    hf.body.push_back(mkRet(std::move(ve), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureDetAcosF32(const HirSpan &sp) {
    const std::string id = "p1a:det_acos_f32";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_det_acos_f32"; hf.kind = "function";
    hf.returnType = "f32"; hf.span = sp;
    hf.params.push_back({"x", "f32", false, false, -1, nullptr});
    hf.body.push_back(mkVar("xd", "f64", false, mkConv("f64", "checked", mkLocal("x", "f32", sp), sp), sp));
    auto isBad = mkBin("||", "bool",
                       mkBin("!==", "bool", mkLocal("xd", "f64", sp), mkLocal("xd", "f64", sp), sp),
                       mkBin("||", "bool",
                             mkBin("<", "bool", mkLocal("xd", "f64", sp),
                                   mkFloatBits("f64", "bff0000000000000", "-1.0", sp), sp),
                             mkBin(">", "bool", mkLocal("xd", "f64", sp),
                                   mkFloatBits("f64", "3ff0000000000000", "1.0", sp), sp), sp), sp);
    std::vector<HirStmt> badBody;
    badBody.push_back(mkRet(mkFloatBits("f32", "7fc00000", "NaN", sp), sp));
    hf.body.push_back(mkIf(std::move(isBad), std::move(badBody), {}, sp));
    auto oneMinus = mkBin("-", "f64", mkFloatBits("f64", "3ff0000000000000", "1.0", sp),
                          mkLocal("xd", "f64", sp), sp);
    auto onePlus = mkBin("+", "f64", mkFloatBits("f64", "3ff0000000000000", "1.0", sp),
                         mkLocal("xd", "f64", sp), sp);
    hf.body.push_back(mkVar("s", "f64", false,
                            mkMath1("sqrt", "f64", mkBin("*", "f64", std::move(oneMinus), std::move(onePlus), sp), sp), sp));
    hf.body.push_back(mkRet(mkFround(mkMath2("atan2", "f64", mkLocal("s", "f64", sp),
                                             mkLocal("xd", "f64", sp), sp), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureDetLog2F32(const HirSpan &sp) {
    const std::string id = "p1a:det_log2_f32";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_det_log2_f32"; hf.kind = "function";
    hf.returnType = "f32"; hf.span = sp;
    hf.params.push_back({"x", "f32", false, false, -1, nullptr});
    // Exact doubled-precision fdlibm e_log2 matching runtime/core/det-math.zig:106-171 (0 ULP).
    auto f64Hex = [&](const char *hex, const char *txt) {
      return mkFloatBits("f64", hex, txt, sp);
    };
    auto reintU64 = [&](std::unique_ptr<HirExpr> v) {
      return mkConv("u64", "reinterpret", std::move(v), sp);
    };
    auto reintF64 = [&](std::unique_ptr<HirExpr> v) {
      return mkConv("f64", "reinterpret", std::move(v), sp);
    };
    hf.body.push_back(mkVar("xd", "f64", true, mkConv("f64", "checked", mkLocal("x", "f32", sp), sp), sp));
    auto isBad = mkBin("||", "bool",
                       mkBin("!==", "bool", mkLocal("xd", "f64", sp), mkLocal("xd", "f64", sp), sp),
                       mkBin("<", "bool", mkLocal("xd", "f64", sp), f64Hex("0000000000000000", "0.0"), sp), sp);
    hf.body.push_back(mkIf(std::move(isBad), stmts1(mkRet(mkFloatBits("f32", "7fc00000", "NaN", sp), sp)), {}, sp));
    hf.body.push_back(mkIf(mkBin("===", "bool", mkLocal("xd", "f64", sp), f64Hex("0000000000000000", "0.0"), sp),
                           stmts1(mkRet(mkFloatBits("f32", "ff800000", "-Infinity", sp), sp)), {}, sp));
    hf.body.push_back(mkIf(mkBin("===", "bool", mkLocal("xd", "f64", sp), f64Hex("7ff0000000000000", "Infinity"), sp),
                           stmts1(mkRet(mkFloatBits("f32", "7f800000", "Infinity", sp), sp)), {}, sp));
    hf.body.push_back(mkIf(mkBin("===", "bool", mkLocal("xd", "f64", sp), f64Hex("3ff0000000000000", "1.0"), sp),
                           stmts1(mkRet(mkFloatBits("f32", "00000000", "0.0", sp), sp)), {}, sp));

    hf.body.push_back(mkVar("k", "i32", true, mkI32(0, sp), sp));
    hf.body.push_back(mkVar("bits", "u64", true, reintU64(mkLocal("xd", "f64", sp)), sp));
    std::vector<HirStmt> subBody;
    subBody.push_back(mkExprStmt(mkAssignLocal("xd", "f64",
                                               mkBin("*", "f64", mkLocal("xd", "f64", sp),
                                                     f64Hex("4350000000000000", "18014398509481984.0"), sp), sp), sp));
    subBody.push_back(mkExprStmt(mkAssignLocal("k", "i32", mkI32(-54, sp), sp), sp));
    subBody.push_back(mkExprStmt(mkAssignLocal("bits", "u64", reintU64(mkLocal("xd", "f64", sp)), sp), sp));
    hf.body.push_back(mkIf(mkBin("===", "bool",
                                 mkBin(">>", "u64", mkLocal("bits", "u64", sp), mkU64(52, sp), sp),
                                 mkU64(0, sp), sp),
                           std::move(subBody), {}, sp));

    auto rawExp = mkConv("i32", "wrap",
                         mkBin("&", "u64",
                               mkBin(">>", "u64", mkLocal("bits", "u64", sp), mkU64(52, sp), sp),
                               mkU64(0x7FFu, sp), sp), sp);
    hf.body.push_back(mkExprStmt(mkAssignLocal("k", "i32",
                                               mkBin("+", "i32", mkLocal("k", "i32", sp),
                                                     mkBin("-", "i32", std::move(rawExp), mkI32(1023, sp), sp), sp), sp), sp));
    hf.body.push_back(mkVar("mant", "u64", false,
                            mkBin("&", "u64", mkLocal("bits", "u64", sp),
                                  mkU64(0x000FFFFFFFFFFFFFULL, sp), sp), sp));
    hf.body.push_back(mkIf(mkBin("===", "bool", mkLocal("mant", "u64", sp), mkU64(0, sp), sp),
                           stmts1(mkRet(mkFround(mkConv("f64", "checked", mkLocal("k", "i32", sp), sp), sp), sp)),
                           {}, sp));

    hf.body.push_back(mkVar("frac_bits", "u64", true,
                            mkBin("|", "u64", mkLocal("mant", "u64", sp),
                                  mkU64(1023ULL << 52, sp), sp), sp));
    hf.body.push_back(mkIf(mkBin(">", "bool", mkLocal("mant", "u64", sp),
                                 mkU64(0x0006A09E667F3BCDULL, sp), sp),
                           stmts2(mkExprStmt(mkAssignLocal("k", "i32",
                                                           mkBin("+", "i32", mkLocal("k", "i32", sp), mkI32(1, sp), sp), sp), sp),
                                  mkExprStmt(mkAssignLocal("frac_bits", "u64",
                                                           mkBin("|", "u64", mkLocal("mant", "u64", sp),
                                                                 mkU64(1022ULL << 52, sp), sp), sp), sp)),
                           {}, sp));
    hf.body.push_back(mkVar("m", "f64", false, reintF64(mkLocal("frac_bits", "u64", sp)), sp));
    hf.body.push_back(mkVar("f", "f64", false,
                            mkBin("-", "f64", mkLocal("m", "f64", sp), f64Hex("3ff0000000000000", "1.0"), sp), sp));
    hf.body.push_back(mkVar("s", "f64", false,
                            mkBin("/", "f64", mkLocal("f", "f64", sp),
                                  mkBin("+", "f64", f64Hex("4000000000000000", "2.0"),
                                        mkLocal("f", "f64", sp), sp), sp), sp));
    hf.body.push_back(mkVar("z", "f64", false,
                            mkBin("*", "f64", mkLocal("s", "f64", sp), mkLocal("s", "f64", sp), sp), sp));
    hf.body.push_back(mkVar("w", "f64", false,
                            mkBin("*", "f64", mkLocal("z", "f64", sp), mkLocal("z", "f64", sp), sp), sp));

    auto oddPoly = mkBin("+", "f64", f64Hex("3fe5555555555593", "LG1"),
                         mkBin("*", "f64", mkLocal("w", "f64", sp),
                               mkBin("+", "f64", f64Hex("3fd2492494229359", "LG3"),
                                     mkBin("*", "f64", mkLocal("w", "f64", sp),
                                           mkBin("+", "f64", f64Hex("3fc7466496cb03de", "LG5"),
                                                 mkBin("*", "f64", mkLocal("w", "f64", sp),
                                                       f64Hex("3fc2f112df3e5244", "LG7"), sp), sp), sp), sp), sp), sp);
    auto evenPoly = mkBin("+", "f64", f64Hex("3fd999999997fa04", "LG2"),
                          mkBin("*", "f64", mkLocal("w", "f64", sp),
                                mkBin("+", "f64", f64Hex("3fcc71c51d8e78af", "LG4"),
                                      mkBin("*", "f64", mkLocal("w", "f64", sp),
                                            f64Hex("3fc39a09d078c69f", "LG6"), sp), sp), sp), sp);
    hf.body.push_back(mkVar("r", "f64", false,
                            mkBin("+", "f64",
                                  mkBin("*", "f64", mkLocal("z", "f64", sp), std::move(oddPoly), sp),
                                  mkBin("*", "f64", mkLocal("w", "f64", sp), std::move(evenPoly), sp), sp), sp));
    hf.body.push_back(mkVar("hfsq", "f64", false,
                            mkBin("*", "f64",
                                  mkBin("*", "f64", f64Hex("3fe0000000000000", "0.5"),
                                        mkLocal("f", "f64", sp), sp),
                                  mkLocal("f", "f64", sp), sp), sp));
    hf.body.push_back(mkVar("b_hi", "f64", false,
                            mkBin("-", "f64", mkLocal("f", "f64", sp), mkLocal("hfsq", "f64", sp), sp), sp));
    hf.body.push_back(mkVar("b_lo", "f64", false,
                            mkBin("+", "f64",
                                  mkBin("-", "f64",
                                        mkBin("-", "f64", mkLocal("f", "f64", sp), mkLocal("b_hi", "f64", sp), sp),
                                        mkLocal("hfsq", "f64", sp), sp),
                                  mkBin("*", "f64", mkLocal("s", "f64", sp),
                                        mkBin("+", "f64", mkLocal("hfsq", "f64", sp), mkLocal("r", "f64", sp), sp), sp), sp), sp));
    hf.body.push_back(mkVar("ln_hi", "f64", false,
                            reintF64(mkBin("&", "u64",
                                           reintU64(mkBin("+", "f64", mkLocal("b_hi", "f64", sp),
                                                          mkLocal("b_lo", "f64", sp), sp)),
                                           mkU64(0xFFFFFFFFF8000000ULL, sp), sp)), sp));
    hf.body.push_back(mkVar("ln_lo", "f64", false,
                            mkBin("+", "f64",
                                  mkBin("-", "f64", mkLocal("b_hi", "f64", sp), mkLocal("ln_hi", "f64", sp), sp),
                                  mkLocal("b_lo", "f64", sp), sp), sp));

    auto ivln2Hi = f64Hex("3ff71547652b82fe", "IVLN2_HI");
    auto ivln2Lo = f64Hex("3c7777d0ffda0d24", "IVLN2_LO");
    hf.body.push_back(mkVar("p_hi", "f64", false,
                            mkBin("*", "f64", mkLocal("ln_hi", "f64", sp), std::move(ivln2Hi), sp), sp));
    hf.body.push_back(mkVar("p_lo", "f64", false,
                            mkBin("+", "f64",
                                  mkBin("+", "f64",
                                        mkBin("*", "f64", mkLocal("ln_hi", "f64", sp), cloneExpr(ivln2Lo.get()), sp),
                                        mkBin("*", "f64", mkLocal("ln_lo", "f64", sp), f64Hex("3ff71547652b82fe", "IVLN2_HI"), sp), sp),
                                  mkBin("*", "f64", mkLocal("ln_lo", "f64", sp), std::move(ivln2Lo), sp), sp), sp));
    hf.body.push_back(mkVar("dk", "f64", false, mkConv("f64", "checked", mkLocal("k", "i32", sp), sp), sp));
    hf.body.push_back(mkVar("sum_hi", "f64", false,
                            mkBin("+", "f64", mkLocal("dk", "f64", sp), mkLocal("p_hi", "f64", sp), sp), sp));
    auto errCond = mkBin(">=", "bool",
                         mkMath1("abs", "f64", mkLocal("dk", "f64", sp), sp),
                         mkMath1("abs", "f64", mkLocal("p_hi", "f64", sp), sp), sp);
    auto errTern = std::make_unique<HirExpr>();
    errTern->kind = "ternary"; errTern->type = "f64"; errTern->span = sp;
    errTern->cond = std::move(errCond);
    errTern->thenExpr = mkBin("+", "f64",
                              mkBin("-", "f64", mkLocal("dk", "f64", sp), mkLocal("sum_hi", "f64", sp), sp),
                              mkLocal("p_hi", "f64", sp), sp);
    errTern->elseExpr = mkBin("+", "f64",
                              mkBin("-", "f64", mkLocal("p_hi", "f64", sp), mkLocal("sum_hi", "f64", sp), sp),
                              mkLocal("dk", "f64", sp), sp);
    hf.body.push_back(mkVar("err", "f64", false, std::move(errTern), sp));
    hf.body.push_back(mkRet(mkFround(mkBin("+", "f64",
                                           mkLocal("sum_hi", "f64", sp),
                                           mkBin("+", "f64", mkLocal("err", "f64", sp),
                                                 mkLocal("p_lo", "f64", sp), sp), sp), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureFx32Mul(const HirSpan &sp) {
    const std::string id = "p1a:fx32_mul";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_fx32_mul"; hf.kind = "function";
    hf.returnType = "i32"; hf.span = sp;
    hf.params.push_back({"a", "i32", false, false, -1, nullptr});
    hf.params.push_back({"b", "i32", false, false, -1, nullptr});
    auto prod = mkBin("*", "i64",
                      mkConv("i64", "checked", mkLocal("a", "i32", sp), sp),
                      mkConv("i64", "checked", mkLocal("b", "i32", sp), sp), sp);
    hf.body.push_back(mkRet(mkConv("i32", "wrap", mkBin(">>", "i64", std::move(prod), mkI64(16, sp), sp), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureFx32Div(const HirSpan &sp) {
    const std::string id = "p1a:fx32_div";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_fx32_div"; hf.kind = "function";
    hf.returnType = "i32"; hf.span = sp;
    hf.params.push_back({"a", "i32", false, false, -1, nullptr});
    hf.params.push_back({"b", "i32", false, false, -1, nullptr});
    // Deterministic R01 divide-by-zero trap (zero UB).
    hf.body.push_back(mkIf(mkBin("===", "bool", mkLocal("b", "i32", sp), mkI32(0, sp), sp),
                           stmts1(mkRet(mkBin("/", "i32", mkLocal("a", "i32", sp), mkLocal("b", "i32", sp), sp), sp)),
                           {}, sp));
    auto num = mkBin("<<", "i64", mkConv("i64", "checked", mkLocal("a", "i32", sp), sp), mkI64(16, sp), sp);
    hf.body.push_back(mkRet(mkConv("i32", "wrap",
                                   mkBin("/", "i64", std::move(num),
                                         mkConv("i64", "checked", mkLocal("b", "i32", sp), sp), sp), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureFx32Sqrt(const HirSpan &sp) {
    const std::string id = "p1a:fx32_sqrt";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_fx32_sqrt"; hf.kind = "function";
    hf.returnType = "i32"; hf.span = sp;
    hf.params.push_back({"v", "i32", false, false, -1, nullptr});
    hf.body.push_back(mkIf(mkBin("<=", "bool", mkLocal("v", "i32", sp), mkI32(0, sp), sp),
                           stmts1(mkRet(mkI32(0, sp), sp)), {}, sp));
    hf.body.push_back(mkVar("n", "u64", true,
                            mkBin("<<", "u64", mkConv("u64", "checked", mkLocal("v", "i32", sp), sp), mkU64(16, sp), sp), sp));
    hf.body.push_back(mkVar("root", "u64", true, mkU64(0, sp), sp));
    hf.body.push_back(mkVar("bit", "u64", true, mkU64(1ULL << 46, sp), sp));
    hf.body.push_back(mkWhile(mkBin(">", "bool", mkLocal("bit", "u64", sp), mkLocal("n", "u64", sp), sp),
                              stmts1(mkExprStmt(mkAssignLocal("bit", "u64",
                                                              mkBin(">>>", "u64", mkLocal("bit", "u64", sp), mkU64(2, sp), sp), sp), sp)),
                              sp));
    std::vector<HirStmt> loopBody;
    loopBody.push_back(mkVar("trial", "u64", false,
                             mkBin("+", "u64", mkLocal("root", "u64", sp), mkLocal("bit", "u64", sp), sp), sp));
    std::vector<HirStmt> thenB;
    thenB.push_back(mkExprStmt(mkAssignLocal("n", "u64",
                                             mkBin("-", "u64", mkLocal("n", "u64", sp), mkLocal("trial", "u64", sp), sp), sp), sp));
    thenB.push_back(mkExprStmt(mkAssignLocal("root", "u64",
                                             mkBin("+", "u64",
                                                   mkBin(">>>", "u64", mkLocal("root", "u64", sp), mkU64(1, sp), sp),
                                                   mkLocal("bit", "u64", sp), sp), sp), sp));
    std::vector<HirStmt> elseB;
    elseB.push_back(mkExprStmt(mkAssignLocal("root", "u64",
                                             mkBin(">>>", "u64", mkLocal("root", "u64", sp), mkU64(1, sp), sp), sp), sp));
    loopBody.push_back(mkIf(mkBin(">=", "bool", mkLocal("n", "u64", sp), mkLocal("trial", "u64", sp), sp),
                            std::move(thenB), std::move(elseB), sp));
    loopBody.push_back(mkExprStmt(mkAssignLocal("bit", "u64",
                                                mkBin(">>>", "u64", mkLocal("bit", "u64", sp), mkU64(2, sp), sp), sp), sp));
    hf.body.push_back(mkWhile(mkBin("!==", "bool", mkLocal("bit", "u64", sp), mkU64(0, sp), sp),
                              std::move(loopBody), sp));
    hf.body.push_back(mkRet(mkConv("i32", "wrap", mkLocal("root", "u64", sp), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureFx64Mul(const HirSpan &sp) {
    const std::string id = "p4:fx64_mul";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_fx64_mul"; hf.kind = "function";
    hf.returnType = "i64"; hf.span = sp;
    hf.params.push_back({"a", "i64", false, false, -1, nullptr});
    hf.params.push_back({"b", "i64", false, false, -1, nullptr});
    // Exact signed 128-bit product shifted right by 32 using 32-bit limbs (matches `fixed-point.zig:fx64Mul`).
    auto u64Neg = [&](std::unique_ptr<HirExpr> x) {
      return mkBin("-", "u64", mkU64(0, sp), std::move(x), sp);
    };
    hf.body.push_back(mkVar("negA", "bool", false, mkBin("<", "bool", mkLocal("a", "i64", sp), mkI64(0, sp), sp), sp));
    hf.body.push_back(mkVar("negB", "bool", false, mkBin("<", "bool", mkLocal("b", "i64", sp), mkI64(0, sp), sp), sp));
    hf.body.push_back(mkVar("neg", "bool", false, mkBin("!==", "bool", mkLocal("negA", "bool", sp), mkLocal("negB", "bool", sp), sp), sp));
    auto uaT = std::make_unique<HirExpr>(); uaT->kind = "ternary"; uaT->type = "u64"; uaT->span = sp;
    uaT->cond = mkLocal("negA", "bool", sp);
    uaT->thenExpr = u64Neg(mkConv("u64", "wrap", mkLocal("a", "i64", sp), sp));
    uaT->elseExpr = mkConv("u64", "wrap", mkLocal("a", "i64", sp), sp);
    hf.body.push_back(mkVar("ua", "u64", false, std::move(uaT), sp));
    auto ubT = std::make_unique<HirExpr>(); ubT->kind = "ternary"; ubT->type = "u64"; ubT->span = sp;
    ubT->cond = mkLocal("negB", "bool", sp);
    ubT->thenExpr = u64Neg(mkConv("u64", "wrap", mkLocal("b", "i64", sp), sp));
    ubT->elseExpr = mkConv("u64", "wrap", mkLocal("b", "i64", sp), sp);
    hf.body.push_back(mkVar("ub", "u64", false, std::move(ubT), sp));
    hf.body.push_back(mkVar("a0", "u64", false, mkBin("&", "u64", mkLocal("ua", "u64", sp), mkU64(0xFFFFFFFFULL, sp), sp), sp));
    hf.body.push_back(mkVar("a1", "u64", false, mkBin(">>>", "u64", mkLocal("ua", "u64", sp), mkU64(32, sp), sp), sp));
    hf.body.push_back(mkVar("b0", "u64", false, mkBin("&", "u64", mkLocal("ub", "u64", sp), mkU64(0xFFFFFFFFULL, sp), sp), sp));
    hf.body.push_back(mkVar("b1", "u64", false, mkBin(">>>", "u64", mkLocal("ub", "u64", sp), mkU64(32, sp), sp), sp));
    hf.body.push_back(mkVar("p00", "u64", false, mkBin("*", "u64", mkLocal("a0", "u64", sp), mkLocal("b0", "u64", sp), sp), sp));
    hf.body.push_back(mkVar("p01", "u64", false, mkBin("*", "u64", mkLocal("a0", "u64", sp), mkLocal("b1", "u64", sp), sp), sp));
    hf.body.push_back(mkVar("p10", "u64", false, mkBin("*", "u64", mkLocal("a1", "u64", sp), mkLocal("b0", "u64", sp), sp), sp));
    hf.body.push_back(mkVar("p11", "u64", false, mkBin("*", "u64", mkLocal("a1", "u64", sp), mkLocal("b1", "u64", sp), sp), sp));
    // Two's complement 128-bit negate `(hi, lo)` if `neg` before arithmetic `>> 32`.
    hf.body.push_back(mkVar("mid", "u64", false,
                            mkBin("+", "u64",
                                  mkBin("+", "u64",
                                        mkBin(">>>", "u64", mkLocal("p00", "u64", sp), mkU64(32, sp), sp),
                                        mkBin("&", "u64", mkLocal("p01", "u64", sp), mkU64(0xFFFFFFFFULL, sp), sp), sp),
                                  mkBin("&", "u64", mkLocal("p10", "u64", sp), mkU64(0xFFFFFFFFULL, sp), sp), sp), sp));
    hf.body.push_back(mkVar("lo", "u64", true,
                            mkBin("|", "u64",
                                  mkBin("&", "u64", mkLocal("p00", "u64", sp), mkU64(0xFFFFFFFFULL, sp), sp),
                                  mkBin("<<", "u64", mkLocal("mid", "u64", sp), mkU64(32, sp), sp), sp), sp));
    hf.body.push_back(mkVar("hi", "u64", true,
                            mkBin("+", "u64",
                                  mkBin("+", "u64",
                                        mkBin("+", "u64", mkLocal("p11", "u64", sp),
                                              mkBin(">>>", "u64", mkLocal("p01", "u64", sp), mkU64(32, sp), sp), sp),
                                        mkBin(">>>", "u64", mkLocal("p10", "u64", sp), mkU64(32, sp), sp), sp),
                                  mkBin(">>>", "u64", mkLocal("mid", "u64", sp), mkU64(32, sp), sp), sp), sp));
    std::vector<HirStmt> negBody;
    negBody.push_back(mkVar("invLo", "u64", false, mkBin("^", "u64", mkLocal("lo", "u64", sp), mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp), sp));
    negBody.push_back(mkVar("invHi", "u64", false, mkBin("^", "u64", mkLocal("hi", "u64", sp), mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp), sp));
    negBody.push_back(mkExprStmt(mkAssignLocal("lo", "u64", mkBin("+", "u64", mkLocal("invLo", "u64", sp), mkU64(1, sp), sp), sp), sp));
    auto carryT = std::make_unique<HirExpr>(); carryT->kind = "ternary"; carryT->type = "u64"; carryT->span = sp;
    carryT->cond = mkBin("===", "bool", mkLocal("lo", "u64", sp), mkU64(0, sp), sp);
    carryT->thenExpr = mkU64(1, sp);
    carryT->elseExpr = mkU64(0, sp);
    negBody.push_back(mkExprStmt(mkAssignLocal("hi", "u64", mkBin("+", "u64", mkLocal("invHi", "u64", sp), std::move(carryT), sp), sp), sp));
    hf.body.push_back(mkIf(mkLocal("neg", "bool", sp), std::move(negBody), {}, sp));
    auto out = mkBin("|", "u64",
                     mkBin(">>>", "u64", mkLocal("lo", "u64", sp), mkU64(32, sp), sp),
                     mkBin("<<", "u64", mkLocal("hi", "u64", sp), mkU64(32, sp), sp), sp);
    hf.body.push_back(mkRet(mkConv("i64", "wrap", std::move(out), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureFx64Div(const HirSpan &sp) {
    const std::string id = "p4:fx64_div";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_fx64_div"; hf.kind = "function";
    hf.returnType = "i64"; hf.span = sp;
    hf.params.push_back({"a", "i64", false, false, -1, nullptr});
    hf.params.push_back({"b", "i64", false, false, -1, nullptr});
    // Trigger exact `r01-t-div-zero` when b === 0 (mirrors `fx32Div`).
    hf.body.push_back(mkVar("zeroChk", "i64", false, mkBin("/", "i64", mkI64(0, sp), mkLocal("b", "i64", sp), sp), sp));
    (void)hf.body.back();
    auto u64Neg = [&](std::unique_ptr<HirExpr> x) {
      return mkBin("-", "u64", mkU64(0, sp), std::move(x), sp);
    };
    hf.body.push_back(mkVar("negA", "bool", false, mkBin("<", "bool", mkLocal("a", "i64", sp), mkI64(0, sp), sp), sp));
    hf.body.push_back(mkVar("negB", "bool", false, mkBin("<", "bool", mkLocal("b", "i64", sp), mkI64(0, sp), sp), sp));
    hf.body.push_back(mkVar("neg", "bool", false, mkBin("!==", "bool", mkLocal("negA", "bool", sp), mkLocal("negB", "bool", sp), sp), sp));
    auto uaT = std::make_unique<HirExpr>(); uaT->kind = "ternary"; uaT->type = "u64"; uaT->span = sp;
    uaT->cond = mkLocal("negA", "bool", sp);
    uaT->thenExpr = u64Neg(mkConv("u64", "wrap", mkLocal("a", "i64", sp), sp));
    uaT->elseExpr = mkConv("u64", "wrap", mkLocal("a", "i64", sp), sp);
    hf.body.push_back(mkVar("ua", "u64", false, std::move(uaT), sp));
    auto ubT = std::make_unique<HirExpr>(); ubT->kind = "ternary"; ubT->type = "u64"; ubT->span = sp;
    ubT->cond = mkLocal("negB", "bool", sp);
    ubT->thenExpr = u64Neg(mkConv("u64", "wrap", mkLocal("b", "i64", sp), sp));
    ubT->elseExpr = mkConv("u64", "wrap", mkLocal("b", "i64", sp), sp);
    hf.body.push_back(mkVar("ub", "u64", false, std::move(ubT), sp));
    // Exact binary long division of `((ua << 32) / ub)` truncated to low 64 bits (matches `@divTrunc(i128(a)<<32, i128(b))`).
    hf.body.push_back(mkVar("nHi", "u64", true, mkBin(">>>", "u64", mkLocal("ua", "u64", sp), mkU64(32, sp), sp), sp));
    hf.body.push_back(mkVar("nLo", "u64", true, mkBin("<<", "u64", mkLocal("ua", "u64", sp), mkU64(32, sp), sp), sp));
    hf.body.push_back(mkVar("rem", "u64", true, mkU64(0, sp), sp));
    hf.body.push_back(mkVar("quo", "u64", true, mkU64(0, sp), sp));
    hf.body.push_back(mkVar("bit", "i32", true, mkI32(95, sp), sp));
    std::vector<HirStmt> loopBody;
    auto nbT = std::make_unique<HirExpr>(); nbT->kind = "ternary"; nbT->type = "u64"; nbT->span = sp;
    nbT->cond = mkBin(">=", "bool", mkLocal("bit", "i32", sp), mkI32(64, sp), sp);
    nbT->thenExpr = mkBin("&", "u64", mkBin(">>>", "u64", mkLocal("nHi", "u64", sp), mkConv("u64", "wrap", mkBin("-", "i32", mkLocal("bit", "i32", sp), mkI32(64, sp), sp), sp), sp), mkU64(1, sp), sp);
    nbT->elseExpr = mkBin("&", "u64", mkBin(">>>", "u64", mkLocal("nLo", "u64", sp), mkConv("u64", "wrap", mkLocal("bit", "i32", sp), sp), sp), mkU64(1, sp), sp);
    loopBody.push_back(mkVar("inBit", "u64", false, std::move(nbT), sp));
    loopBody.push_back(mkVar("rCarry", "bool", false, mkBin("===", "bool", mkBin(">>>", "u64", mkLocal("rem", "u64", sp), mkU64(63, sp), sp), mkU64(1, sp), sp), sp));
    loopBody.push_back(mkExprStmt(mkAssignLocal("rem", "u64", mkBin("|", "u64", mkBin("<<", "u64", mkLocal("rem", "u64", sp), mkU64(1, sp), sp), mkLocal("inBit", "u64", sp), sp), sp), sp));
    loopBody.push_back(mkExprStmt(mkAssignLocal("quo", "u64", mkBin("<<", "u64", mkLocal("quo", "u64", sp), mkU64(1, sp), sp), sp), sp));
    std::vector<HirStmt> subB;
    subB.push_back(mkExprStmt(mkAssignLocal("rem", "u64", mkBin("-", "u64", mkLocal("rem", "u64", sp), mkLocal("ub", "u64", sp), sp), sp), sp));
    subB.push_back(mkExprStmt(mkAssignLocal("quo", "u64", mkBin("|", "u64", mkLocal("quo", "u64", sp), mkU64(1, sp), sp), sp), sp));
    loopBody.push_back(mkIf(mkBin("||", "bool", mkLocal("rCarry", "bool", sp),
                                  mkBin(">=", "bool", mkLocal("rem", "u64", sp), mkLocal("ub", "u64", sp), sp), sp),
                            std::move(subB), {}, sp));
    loopBody.push_back(mkExprStmt(mkAssignLocal("bit", "i32", mkBin("-", "i32", mkLocal("bit", "i32", sp), mkI32(1, sp), sp), sp), sp));
    hf.body.push_back(mkWhile(mkBin(">=", "bool", mkLocal("bit", "i32", sp), mkI32(0, sp), sp), std::move(loopBody), sp));
    auto resT = std::make_unique<HirExpr>(); resT->kind = "ternary"; resT->type = "u64"; resT->span = sp;
    resT->cond = mkLocal("neg", "bool", sp);
    resT->thenExpr = u64Neg(mkLocal("quo", "u64", sp));
    resT->elseExpr = mkLocal("quo", "u64", sp);
    hf.body.push_back(mkRet(mkConv("i64", "wrap", std::move(resT), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureFx64Sqrt(const HirSpan &sp) {
    const std::string id = "p4:fx64_sqrt";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_fx64_sqrt"; hf.kind = "function";
    hf.returnType = "i64"; hf.span = sp;
    hf.params.push_back({"v", "i64", false, false, -1, nullptr});
    hf.body.push_back(mkIf(mkBin("<=", "bool", mkLocal("v", "i64", sp), mkI64(0, sp), sp),
                           stmts1(mkRet(mkI64(0, sp), sp)), {}, sp));
    // Exact integer floor sqrt of `u128(v) << 32` using `(nHi, nLo)` 128-bit pair.
    hf.body.push_back(mkVar("uv", "u64", false, mkConv("u64", "wrap", mkLocal("v", "i64", sp), sp), sp));
    hf.body.push_back(mkVar("nHi", "u64", true, mkBin(">>>", "u64", mkLocal("uv", "u64", sp), mkU64(32, sp), sp), sp));
    hf.body.push_back(mkVar("nLo", "u64", true, mkBin("<<", "u64", mkLocal("uv", "u64", sp), mkU64(32, sp), sp), sp));
    hf.body.push_back(mkVar("rHi", "u64", true, mkU64(0, sp), sp));
    hf.body.push_back(mkVar("rLo", "u64", true, mkU64(0, sp), sp));
    hf.body.push_back(mkVar("bHi", "u64", true, mkU64(1ULL << 30, sp), sp));
    hf.body.push_back(mkVar("bLo", "u64", true, mkU64(0, sp), sp));
    std::vector<HirStmt> shiftLoop;
    shiftLoop.push_back(mkVar("loCarry", "u64", false, mkBin("<<", "u64", mkBin("&", "u64", mkLocal("bHi", "u64", sp), mkU64(3, sp), sp), mkU64(62, sp), sp), sp));
    shiftLoop.push_back(mkExprStmt(mkAssignLocal("bHi", "u64", mkBin(">>>", "u64", mkLocal("bHi", "u64", sp), mkU64(2, sp), sp), sp), sp));
    shiftLoop.push_back(mkExprStmt(mkAssignLocal("bLo", "u64", mkBin("|", "u64", mkBin(">>>", "u64", mkLocal("bLo", "u64", sp), mkU64(2, sp), sp), mkLocal("loCarry", "u64", sp), sp), sp), sp));
    auto bGtN = mkBin("||", "bool",
                      mkBin(">", "bool", mkLocal("bHi", "u64", sp), mkLocal("nHi", "u64", sp), sp),
                      mkBin("&&", "bool", mkBin("===", "bool", mkLocal("bHi", "u64", sp), mkLocal("nHi", "u64", sp), sp),
                            mkBin(">", "bool", mkLocal("bLo", "u64", sp), mkLocal("nLo", "u64", sp), sp), sp), sp);
    hf.body.push_back(mkWhile(std::move(bGtN), std::move(shiftLoop), sp));
    std::vector<HirStmt> sqLoop;
    sqLoop.push_back(mkVar("tLo", "u64", false, mkBin("+", "u64", mkLocal("rLo", "u64", sp), mkLocal("bLo", "u64", sp), sp), sp));
    auto tCarryT = std::make_unique<HirExpr>(); tCarryT->kind = "ternary"; tCarryT->type = "u64"; tCarryT->span = sp;
    tCarryT->cond = mkBin("<", "bool", mkLocal("tLo", "u64", sp), mkLocal("rLo", "u64", sp), sp);
    tCarryT->thenExpr = mkU64(1, sp);
    tCarryT->elseExpr = mkU64(0, sp);
    sqLoop.push_back(mkVar("tHi", "u64", false, mkBin("+", "u64", mkBin("+", "u64", mkLocal("rHi", "u64", sp), mkLocal("bHi", "u64", sp), sp), std::move(tCarryT), sp), sp));
    auto nGeT = mkBin("||", "bool",
                      mkBin(">", "bool", mkLocal("nHi", "u64", sp), mkLocal("tHi", "u64", sp), sp),
                      mkBin("&&", "bool", mkBin("===", "bool", mkLocal("nHi", "u64", sp), mkLocal("tHi", "u64", sp), sp),
                            mkBin(">=", "bool", mkLocal("nLo", "u64", sp), mkLocal("tLo", "u64", sp), sp), sp), sp);
    auto rShiftExprs = [&](std::vector<HirStmt> &dst) {
      dst.push_back(mkVar("rLoCarry", "u64", false, mkBin("<<", "u64", mkBin("&", "u64", mkLocal("rHi", "u64", sp), mkU64(1, sp), sp), mkU64(63, sp), sp), sp));
      dst.push_back(mkExprStmt(mkAssignLocal("rHi", "u64", mkBin(">>>", "u64", mkLocal("rHi", "u64", sp), mkU64(1, sp), sp), sp), sp));
      dst.push_back(mkExprStmt(mkAssignLocal("rLo", "u64", mkBin("|", "u64", mkBin(">>>", "u64", mkLocal("rLo", "u64", sp), mkU64(1, sp), sp), mkLocal("rLoCarry", "u64", sp), sp), sp), sp));
    };
    std::vector<HirStmt> sqThen;
    auto brwT = std::make_unique<HirExpr>(); brwT->kind = "ternary"; brwT->type = "u64"; brwT->span = sp;
    brwT->cond = mkBin("<", "bool", mkLocal("nLo", "u64", sp), mkLocal("tLo", "u64", sp), sp);
    brwT->thenExpr = mkU64(1, sp);
    brwT->elseExpr = mkU64(0, sp);
    sqThen.push_back(mkVar("borrow", "u64", false, std::move(brwT), sp));
    sqThen.push_back(mkExprStmt(mkAssignLocal("nLo", "u64", mkBin("-", "u64", mkLocal("nLo", "u64", sp), mkLocal("tLo", "u64", sp), sp), sp), sp));
    sqThen.push_back(mkExprStmt(mkAssignLocal("nHi", "u64", mkBin("-", "u64", mkBin("-", "u64", mkLocal("nHi", "u64", sp), mkLocal("tHi", "u64", sp), sp), mkLocal("borrow", "u64", sp), sp), sp), sp));
    rShiftExprs(sqThen);
    sqThen.push_back(mkVar("nrLo", "u64", false, mkBin("+", "u64", mkLocal("rLo", "u64", sp), mkLocal("bLo", "u64", sp), sp), sp));
    auto aCarryT = std::make_unique<HirExpr>(); aCarryT->kind = "ternary"; aCarryT->type = "u64"; aCarryT->span = sp;
    aCarryT->cond = mkBin("<", "bool", mkLocal("nrLo", "u64", sp), mkLocal("rLo", "u64", sp), sp);
    aCarryT->thenExpr = mkU64(1, sp);
    aCarryT->elseExpr = mkU64(0, sp);
    sqThen.push_back(mkExprStmt(mkAssignLocal("rHi", "u64", mkBin("+", "u64", mkBin("+", "u64", mkLocal("rHi", "u64", sp), mkLocal("bHi", "u64", sp), sp), std::move(aCarryT), sp), sp), sp));
    sqThen.push_back(mkExprStmt(mkAssignLocal("rLo", "u64", mkLocal("nrLo", "u64", sp), sp), sp));
    std::vector<HirStmt> sqElse;
    rShiftExprs(sqElse);
    sqLoop.push_back(mkIf(std::move(nGeT), std::move(sqThen), std::move(sqElse), sp));
    sqLoop.push_back(mkVar("loCarry", "u64", false, mkBin("<<", "u64", mkBin("&", "u64", mkLocal("bHi", "u64", sp), mkU64(3, sp), sp), mkU64(62, sp), sp), sp));
    sqLoop.push_back(mkExprStmt(mkAssignLocal("bHi", "u64", mkBin(">>>", "u64", mkLocal("bHi", "u64", sp), mkU64(2, sp), sp), sp), sp));
    sqLoop.push_back(mkExprStmt(mkAssignLocal("bLo", "u64", mkBin("|", "u64", mkBin(">>>", "u64", mkLocal("bLo", "u64", sp), mkU64(2, sp), sp), mkLocal("loCarry", "u64", sp), sp), sp), sp));
    auto bNz = mkBin("!==", "bool", mkBin("|", "u64", mkLocal("bHi", "u64", sp), mkLocal("bLo", "u64", sp), sp), mkU64(0, sp), sp);
    hf.body.push_back(mkWhile(std::move(bNz), std::move(sqLoop), sp));
    hf.body.push_back(mkRet(mkConv("i64", "wrap", mkLocal("rLo", "u64", sp), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureFx32Trig(bool wantCos, const HirSpan &sp) {
    const std::string id = wantCos ? "p1a:fx32_cos" : "p1a:fx32_sin";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id;
    hf.name = wantCos ? "__tsfg_fx32_cos" : "__tsfg_fx32_sin";
    hf.kind = "function";
    hf.returnType = "i32";
    hf.span = sp;
    hf.params.push_back({"v", "i32", false, false, -1, nullptr});

    hf.body.push_back(mkVar("xq", "i64", false,
                            mkBin("<<", "i64", mkConv("i64", "checked", mkLocal("v", "i32", sp), sp), mkI64(12, sp), sp), sp));
    hf.body.push_back(mkVar("neg", "bool", false,
                            mkBin("<", "bool", mkLocal("xq", "i64", sp), mkI64(0, sp), sp), sp));
    auto axExpr = std::make_unique<HirExpr>();
    axExpr->kind = "ternary"; axExpr->type = "i64"; axExpr->span = sp;
    axExpr->cond = mkLocal("neg", "bool", sp);
    axExpr->thenExpr = mkUnary("-", "i64", mkLocal("xq", "i64", sp), sp);
    axExpr->elseExpr = mkLocal("xq", "i64", sp);
    hf.body.push_back(mkVar("ax", "i64", false, std::move(axExpr), sp));
    hf.body.push_back(mkVar("k", "i64", false,
                            mkBin("/", "i64",
                                  mkBin("+", "i64", mkLocal("ax", "i64", sp), mkI64(210828714, sp), sp),
                                  mkI64(421657428, sp), sp), sp));
    hf.body.push_back(mkVar("t", "i64", false,
                            mkBin(">>", "i64",
                                  mkBin("-", "i64", mkLocal("ax", "i64", sp),
                                        mkBin("*", "i64", mkLocal("k", "i64", sp), mkI64(421657428, sp), sp), sp),
                                  mkI64(4, sp), sp), sp));
    hf.body.push_back(mkVar("t2", "i64", false,
                            mkBin(">>", "i64",
                                  mkBin("*", "i64", mkLocal("t", "i64", sp), mkLocal("t", "i64", sp), sp),
                                  mkI64(24, sp), sp), sp));
    hf.body.push_back(mkVar("quad", "i64", false,
                            mkBin("&", "i64",
                                  wantCos ? mkBin("+", "i64", mkLocal("k", "i64", sp), mkI64(1, sp), sp)
                                          : mkLocal("k", "i64", sp),
                                  mkI64(3, sp), sp), sp));

    auto evalSin = [&]() {
      auto p0 = mkBin("-", "i64", mkI64(139810, sp),
                      mkBin(">>", "i64", mkBin("*", "i64", mkLocal("t2", "i64", sp), mkI64(3329, sp), sp), mkI64(24, sp), sp), sp);
      auto p1 = mkBin("-", "i64", mkI64(2796203, sp),
                      mkBin(">>", "i64", mkBin("*", "i64", mkLocal("t2", "i64", sp), std::move(p0), sp), mkI64(24, sp), sp), sp);
      auto p2 = mkBin("-", "i64", mkI64(16777216, sp),
                      mkBin(">>", "i64", mkBin("*", "i64", mkLocal("t2", "i64", sp), std::move(p1), sp), mkI64(24, sp), sp), sp);
      return mkBin(">>", "i64", mkBin("*", "i64", mkLocal("t", "i64", sp), std::move(p2), sp), mkI64(24, sp), sp);
    };
    auto evalCos = [&]() {
      auto q0 = mkBin("-", "i64", mkI64(23302, sp),
                      mkBin(">>", "i64", mkBin("*", "i64", mkLocal("t2", "i64", sp), mkI64(416, sp), sp), mkI64(24, sp), sp), sp);
      auto q1 = mkBin("-", "i64", mkI64(699051, sp),
                      mkBin(">>", "i64", mkBin("*", "i64", mkLocal("t2", "i64", sp), std::move(q0), sp), mkI64(24, sp), sp), sp);
      auto q2 = mkBin("-", "i64", mkI64(8388608, sp),
                      mkBin(">>", "i64", mkBin("*", "i64", mkLocal("t2", "i64", sp), std::move(q1), sp), mkI64(24, sp), sp), sp);
      return mkBin("-", "i64", mkI64(16777216, sp),
                   mkBin(">>", "i64", mkBin("*", "i64", mkLocal("t2", "i64", sp), std::move(q2), sp), mkI64(24, sp), sp), sp);
    };

    hf.body.push_back(mkVar("mag", "i64", true, mkI64(0, sp), sp));
    hf.body.push_back(mkIf(
        mkBin("===", "bool", mkLocal("quad", "i64", sp), mkI64(0, sp), sp),
        stmts1(mkExprStmt(mkAssignLocal("mag", "i64", evalSin(), sp), sp)),
        stmts1(mkIf(
            mkBin("===", "bool", mkLocal("quad", "i64", sp), mkI64(1, sp), sp),
            stmts1(mkExprStmt(mkAssignLocal("mag", "i64", evalCos(), sp), sp)),
            stmts1(mkIf(
                mkBin("===", "bool", mkLocal("quad", "i64", sp), mkI64(2, sp), sp),
                stmts1(mkExprStmt(mkAssignLocal("mag", "i64", mkUnary("-", "i64", evalSin(), sp), sp), sp)),
                stmts1(mkExprStmt(mkAssignLocal("mag", "i64", mkUnary("-", "i64", evalCos(), sp), sp), sp)),
                sp)),
            sp)),
        sp));

    if (!wantCos) {
      hf.body.push_back(mkIf(mkLocal("neg", "bool", sp),
                             stmts1(mkExprStmt(mkAssignLocal("mag", "i64",
                                                             mkUnary("-", "i64", mkLocal("mag", "i64", sp), sp), sp), sp)),
                             {}, sp));
    }
    auto posRound = mkConv("i32", "wrap",
                           mkBin(">>", "i64", mkBin("+", "i64", mkLocal("mag", "i64", sp), mkI64(128, sp), sp),
                                 mkI64(8, sp), sp), sp);
    auto negRound = mkConv("i32", "wrap",
                           mkUnary("-", "i64",
                                   mkBin(">>", "i64",
                                         mkBin("+", "i64", mkUnary("-", "i64", mkLocal("mag", "i64", sp), sp), mkI64(128, sp), sp),
                                         mkI64(8, sp), sp), sp), sp);
    auto retTern = std::make_unique<HirExpr>();
    retTern->kind = "ternary"; retTern->type = "i32"; retTern->span = sp;
    retTern->cond = mkBin(">=", "bool", mkLocal("mag", "i64", sp), mkI64(0, sp), sp);
    retTern->thenExpr = std::move(posRound);
    retTern->elseExpr = std::move(negRound);
    hf.body.push_back(mkRet(std::move(retTern), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureVec2fxMake(const HirSpan &sp) {
    ensureVec2fx();
    const std::string id = "p1a:vec2fx_make";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_vec2fx_make"; hf.kind = "function";
    hf.returnType = "Vec2fx"; hf.span = sp;
    hf.params.push_back({"x", "i32", false, false, -1, nullptr});
    hf.params.push_back({"y", "i32", false, false, -1, nullptr});
    hf.body.push_back(mkVar("v", "Vec2fx", false, mkNew("Vec2fx", sp), sp));
    hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("v", "Vec2fx", sp), "Vec2fx", "x", 0, "i32",
                                           mkLocal("x", "i32", sp), sp), sp));
    hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("v", "Vec2fx", sp), "Vec2fx", "y", 1, "i32",
                                           mkLocal("y", "i32", sp), sp), sp));
    hf.body.push_back(mkRet(mkLocal("v", "Vec2fx", sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureVec3fxMake(const HirSpan &sp) {
    ensureVec3fx();
    const std::string id = "p1a:vec3fx_make";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_vec3fx_make"; hf.kind = "function";
    hf.returnType = "Vec3fx"; hf.span = sp;
    hf.params.push_back({"x", "i32", false, false, -1, nullptr});
    hf.params.push_back({"y", "i32", false, false, -1, nullptr});
    hf.params.push_back({"z", "i32", false, false, -1, nullptr});
    hf.body.push_back(mkVar("v", "Vec3fx", false, mkNew("Vec3fx", sp), sp));
    hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("v", "Vec3fx", sp), "Vec3fx", "x", 0, "i32",
                                           mkLocal("x", "i32", sp), sp), sp));
    hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("v", "Vec3fx", sp), "Vec3fx", "y", 1, "i32",
                                           mkLocal("y", "i32", sp), sp), sp));
    hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("v", "Vec3fx", sp), "Vec3fx", "z", 2, "i32",
                                           mkLocal("z", "i32", sp), sp), sp));
    hf.body.push_back(mkRet(mkLocal("v", "Vec3fx", sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensurePcg32Out(const HirSpan &sp) {
    const std::string id = "p1a:pcg32_out";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_pcg32_out"; hf.kind = "function";
    hf.returnType = "u32"; hf.span = sp;
    hf.params.push_back({"old", "u64", false, false, -1, nullptr});
    auto xs = mkConv("u32", "wrap",
                     mkBin(">>", "u64",
                           mkBin("^", "u64",
                                 mkBin(">>", "u64", mkLocal("old", "u64", sp), mkU64(18, sp), sp),
                                 mkLocal("old", "u64", sp), sp),
                           mkU64(27, sp), sp), sp);
    hf.body.push_back(mkVar("xs", "u32", false, std::move(xs), sp));
    hf.body.push_back(mkVar("rot", "u32", false,
                            mkConv("u32", "wrap",
                                   mkBin(">>", "u64", mkLocal("old", "u64", sp), mkU64(59, sp), sp), sp), sp));
    auto invRot = mkBin("&", "u32", mkBin("-", "u32", mkU32(32, sp), mkLocal("rot", "u32", sp), sp), mkU32(31, sp), sp);
    hf.body.push_back(mkRet(mkBin("|", "u32",
                                  mkBin(">>>", "u32", mkLocal("xs", "u32", sp), mkLocal("rot", "u32", sp), sp),
                                  mkBin("<<", "u32", mkLocal("xs", "u32", sp), std::move(invRot), sp), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensurePcg32Seed(const HirSpan &sp) {
    ensurePcg32();
    const std::string id = "p1a:pcg32_seed";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_pcg32_seed"; hf.kind = "function";
    hf.returnType = "Pcg32"; hf.span = sp;
    hf.params.push_back({"seed", "u64", false, false, -1, nullptr});
    hf.params.push_back({"stream", "u64", false, false, -1, nullptr});
    hf.body.push_back(mkVar("inc", "u64", false,
                            mkBin("|", "u64",
                                  mkBin("<<", "u64", mkLocal("stream", "u64", sp), mkU64(1, sp), sp),
                                  mkU64(1, sp), sp), sp));
    hf.body.push_back(mkVar("st", "u64", true, mkLocal("inc", "u64", sp), sp));
    hf.body.push_back(mkExprStmt(mkAssignLocal("st", "u64",
                                               mkBin("+", "u64", mkLocal("st", "u64", sp), mkLocal("seed", "u64", sp), sp), sp), sp));
    hf.body.push_back(mkExprStmt(mkAssignLocal("st", "u64",
                                               mkBin("+", "u64",
                                                     mkBin("*", "u64", mkLocal("st", "u64", sp),
                                                           mkU64(6364136223846793005ULL, sp), sp),
                                                     mkLocal("inc", "u64", sp), sp), sp), sp));
    hf.body.push_back(mkVar("r", "Pcg32", false, mkNew("Pcg32", sp), sp));
    hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("r", "Pcg32", sp), "Pcg32", "state", 0, "u64",
                                           mkLocal("st", "u64", sp), sp), sp));
    hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("r", "Pcg32", sp), "Pcg32", "inc", 1, "u64",
                                           mkLocal("inc", "u64", sp), sp), sp));
    hf.body.push_back(mkRet(mkLocal("r", "Pcg32", sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  std::string ensureXoroSeed(const HirSpan &sp) {
    ensureXoro();
    const std::string id = "p1a:xoro_seed";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_xoro_seed"; hf.kind = "function";
    hf.returnType = "Xoroshiro128Plus"; hf.span = sp;
    hf.params.push_back({"s0", "u64", false, false, -1, nullptr});
    hf.params.push_back({"s1", "u64", false, false, -1, nullptr});
    hf.body.push_back(mkVar("a", "u64", true, mkLocal("s0", "u64", sp), sp));
    hf.body.push_back(mkVar("b", "u64", true, mkLocal("s1", "u64", sp), sp));
    auto bothZero = mkBin("&&", "bool",
                          mkBin("===", "bool", mkLocal("a", "u64", sp), mkU64(0, sp), sp),
                          mkBin("===", "bool", mkLocal("b", "u64", sp), mkU64(0, sp), sp), sp);
    hf.body.push_back(mkIf(std::move(bothZero),
                           stmts2(mkExprStmt(mkAssignLocal("a", "u64", mkU64(0x9E3779B97F4A7C15ULL, sp), sp), sp),
                                  mkExprStmt(mkAssignLocal("b", "u64", mkU64(0xBF58476D1CE4E5B9ULL, sp), sp), sp)),
                           {}, sp));
    hf.body.push_back(mkVar("r", "Xoroshiro128Plus", false, mkNew("Xoroshiro128Plus", sp), sp));
    hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("r", "Xoroshiro128Plus", sp), "Xoroshiro128Plus", "s0", 0, "u64",
                                           mkLocal("a", "u64", sp), sp), sp));
    hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("r", "Xoroshiro128Plus", sp), "Xoroshiro128Plus", "s1", 1, "u64",
                                           mkLocal("b", "u64", sp), sp), sp));
    hf.body.push_back(mkRet(mkLocal("r", "Xoroshiro128Plus", sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  static bool exprHasPrngCall(const HirExpr *e) {
    if (!e) return false;
    if (isPrngMethodOp(e)) return true;
    if (exprHasPrngCall(e->left.get()) || exprHasPrngCall(e->right.get()) ||
        exprHasPrngCall(e->cond.get()) || exprHasPrngCall(e->thenExpr.get()) ||
        exprHasPrngCall(e->elseExpr.get()) || exprHasPrngCall(e->receiver.get())) {
      return true;
    }
    for (const auto &a : e->args) if (exprHasPrngCall(a.get())) return true;
    for (const auto &p : e->props) if (exprHasPrngCall(p.value.get())) return true;
    return false;
  }

  static bool stmtsHavePrngCall(const std::vector<HirStmt> &stmts) {
    for (const auto &s : stmts) {
      if (exprHasPrngCall(s.expr.get()) || exprHasPrngCall(s.cond.get()) ||
          exprHasPrngCall(s.update.get())) return true;
      if (s.init) {
        if (exprHasPrngCall(s.init->expr.get()) || exprHasPrngCall(s.init->cond.get()) ||
            exprHasPrngCall(s.init->update.get())) return true;
      }
      if (stmtsHavePrngCall(s.thenStmts) || stmtsHavePrngCall(s.elseStmts) ||
          stmtsHavePrngCall(s.body) || stmtsHavePrngCall(s.catchBody) ||
          stmtsHavePrngCall(s.finallyBody)) return true;
      for (const auto &c : s.cases) {
        if (exprHasPrngCall(c.test.get()) || stmtsHavePrngCall(c.body)) return true;
      }
    }
    return false;
  }

  static void rewriteContinues(std::vector<HirStmt> &stmts, const HirExpr *update,
                               const HirExpr *doCond, const std::string &targetLabel) {
    for (auto &s : stmts) {
      if (s.kind == "continue") {
        bool matches = targetLabel.empty() ? s.name.empty() : (s.name == targetLabel);
        if (!matches) continue;
        HirStmt blk; blk.kind = "block"; blk.span = s.span;
        if (update) {
          blk.body.push_back(mkExprStmt(cloneExpr(update), s.span));
        } else if (doCond) {
          HirStmt brk; brk.kind = "break"; brk.span = s.span;
          blk.body.push_back(mkIf(mkUnary("!", "bool", cloneExpr(doCond), s.span),
                                  stmts1(std::move(brk)), {}, s.span));
        }
        blk.body.push_back(std::move(s));
        s = std::move(blk);
        continue;
      }
      bool isLoop = (s.kind == "for" || s.kind == "while" || s.kind == "do_while" ||
                     s.kind == "for_of" || s.kind == "ecs_for_query");
      if (isLoop && targetLabel.empty()) continue;
      rewriteContinues(s.thenStmts, update, doCond, targetLabel);
      rewriteContinues(s.elseStmts, update, doCond, targetLabel);
      rewriteContinues(s.body, update, doCond, targetLabel);
      rewriteContinues(s.catchBody, update, doCond, targetLabel);
      rewriteContinues(s.finallyBody, update, doCond, targetLabel);
      for (auto &c : s.cases) rewriteContinues(c.body, update, doCond, targetLabel);
    }
  }

  static void desugarPrngLoops(std::vector<HirStmt> &stmts, const std::string &curLabel = "") {
    for (auto &s : stmts) {
      if (s.kind == "labeled" && s.body.size() == 1) {
        desugarPrngLoops(s.body, s.name);
        continue;
      }
      desugarPrngLoops(s.thenStmts);
      desugarPrngLoops(s.elseStmts);
      desugarPrngLoops(s.body);
      desugarPrngLoops(s.catchBody);
      desugarPrngLoops(s.finallyBody);
      for (auto &c : s.cases) desugarPrngLoops(c.body);

      if (s.kind == "for" && (exprHasPrngCall(s.cond.get()) || exprHasPrngCall(s.update.get()))) {
        const HirSpan sp = s.span;
        auto always = std::make_unique<HirExpr>();
        always->kind = "bool_lit"; always->type = "bool"; always->boolVal = true; always->span = sp;
        std::vector<HirStmt> loopBody;
        if (s.cond) {
          HirStmt brk; brk.kind = "break"; brk.span = sp;
          loopBody.push_back(mkIf(mkUnary("!", "bool", std::move(s.cond), sp),
                                  stmts1(std::move(brk)), {}, sp));
        }
        if (s.update) {
          rewriteContinues(s.body, s.update.get(), nullptr, "");
          if (!curLabel.empty()) rewriteContinues(s.body, s.update.get(), nullptr, curLabel);
        }
        for (auto &bs : s.body) loopBody.push_back(std::move(bs));
        if (s.update) loopBody.push_back(mkExprStmt(std::move(s.update), sp));
        HirStmt w = mkWhile(std::move(always), std::move(loopBody), sp);
        if (s.init) {
          HirStmt blk; blk.kind = "block"; blk.span = sp;
          blk.body.push_back(std::move(*s.init));
          blk.body.push_back(std::move(w));
          s = std::move(blk);
        } else {
          s = std::move(w);
        }
      } else if (s.kind == "while" && exprHasPrngCall(s.cond.get())) {
        const HirSpan sp = s.span;
        auto always = std::make_unique<HirExpr>();
        always->kind = "bool_lit"; always->type = "bool"; always->boolVal = true; always->span = sp;
        std::vector<HirStmt> loopBody;
        HirStmt brk; brk.kind = "break"; brk.span = sp;
        loopBody.push_back(mkIf(mkUnary("!", "bool", std::move(s.cond), sp),
                                stmts1(std::move(brk)), {}, sp));
        for (auto &bs : s.body) loopBody.push_back(std::move(bs));
        s = mkWhile(std::move(always), std::move(loopBody), sp);
      } else if (s.kind == "do_while" && exprHasPrngCall(s.cond.get())) {
        const HirSpan sp = s.span;
        auto always = std::make_unique<HirExpr>();
        always->kind = "bool_lit"; always->type = "bool"; always->boolVal = true; always->span = sp;
        rewriteContinues(s.body, nullptr, s.cond.get(), "");
        if (!curLabel.empty()) rewriteContinues(s.body, nullptr, s.cond.get(), curLabel);
        std::vector<HirStmt> loopBody = std::move(s.body);
        HirStmt brk; brk.kind = "break"; brk.span = sp;
        loopBody.push_back(mkIf(mkUnary("!", "bool", std::move(s.cond), sp),
                                stmts1(std::move(brk)), {}, sp));
        s = mkWhile(std::move(always), std::move(loopBody), sp);
      }
    }
  }

  static std::unique_ptr<HirExpr> mkDefaultForType(llvm::StringRef ty, const HirSpan &sp) {
    auto e = std::make_unique<HirExpr>();
    e->span = sp; e->type = ty.str();
    if (ty == "bool" || ty == "boolean") { e->kind = "bool_lit"; e->boolVal = false; }
    else if (ty == "f16" || ty == "f32" || ty == "f64" || ty == "number") { e->kind = "float_lit"; e->floatVal = "0.0"; }
    else if (isIntScalarType(ty)) { e->kind = "int_lit"; e->intVal = "0"; }
    else if (ty == "string") { e->kind = "str_lit"; }
    else { e->kind = "undef"; }
    return e;
  }

  std::unique_ptr<HirExpr> rewriteExpr(std::unique_ptr<HirExpr> e, std::vector<HirStmt> &hoist) {
    if (!e) return nullptr;
    const HirSpan sp = e->span;
    e->type = normalizeFxType(e->type);

    // Desugar short-circuiting logical/nullish/ternary operators whose RHS or branches
    // contain PRNG mutations so hoisting preserves exact evaluation order.
    if (e->kind == "binary" && (e->op == "&&" || e->op == "||") && exprHasPrngCall(e->right.get())) {
      std::string ty = e->type.empty() ? "bool" : e->type;
      auto l = rewriteExpr(std::move(e->left), hoist);
      std::string tmp = freshTmp("sc");
      hoist.push_back(mkVar(tmp, ty, true, std::move(l), sp));
      std::vector<HirStmt> rHoist;
      auto r = rewriteExpr(std::move(e->right), rHoist);
      rHoist.push_back(mkExprStmt(mkAssignLocal(tmp, ty, std::move(r), sp), sp));
      auto cond = (e->op == "&&")
                      ? mkLocal(tmp, ty, sp)
                      : mkUnary("!", "bool", mkLocal(tmp, ty, sp), sp);
      hoist.push_back(mkIf(std::move(cond), std::move(rHoist), {}, sp));
      return mkLocal(tmp, ty, sp);
    }
    if ((e->kind == "nullish" || (e->kind == "binary" && e->op == "??")) && exprHasPrngCall(e->right.get())) {
      std::string ty = e->type;
      auto l = rewriteExpr(std::move(e->left), hoist);
      std::string tmp = freshTmp("nc");
      hoist.push_back(mkVar(tmp, ty, true, std::move(l), sp));
      std::vector<HirStmt> rHoist;
      auto r = rewriteExpr(std::move(e->right), rHoist);
      rHoist.push_back(mkExprStmt(mkAssignLocal(tmp, ty, std::move(r), sp), sp));
      auto undef = std::make_unique<HirExpr>(); undef->kind = "undef"; undef->type = "undefined"; undef->span = sp;
      auto nul = std::make_unique<HirExpr>(); nul->kind = "null"; nul->type = "null"; nul->span = sp;
      auto isNullish = mkBin("||", "bool",
                             mkBin("===", "bool", mkLocal(tmp, ty, sp), std::move(nul), sp),
                             mkBin("===", "bool", mkLocal(tmp, ty, sp), std::move(undef), sp), sp);
      hoist.push_back(mkIf(std::move(isNullish), std::move(rHoist), {}, sp));
      return mkLocal(tmp, ty, sp);
    }
    if (e->kind == "ternary" && (exprHasPrngCall(e->thenExpr.get()) || exprHasPrngCall(e->elseExpr.get()))) {
      std::string ty = e->type;
      auto c = rewriteExpr(std::move(e->cond), hoist);
      std::string tmp = freshTmp("tn");
      hoist.push_back(mkVar(tmp, ty, true, mkDefaultForType(ty, sp), sp));
      std::vector<HirStmt> thenB, elseB;
      auto tv = rewriteExpr(std::move(e->thenExpr), thenB);
      thenB.push_back(mkExprStmt(mkAssignLocal(tmp, ty, std::move(tv), sp), sp));
      auto ev = rewriteExpr(std::move(e->elseExpr), elseB);
      elseB.push_back(mkExprStmt(mkAssignLocal(tmp, ty, std::move(ev), sp), sp));
      hoist.push_back(mkIf(std::move(c), std::move(thenB), std::move(elseB), sp));
      return mkLocal(tmp, ty, sp);
    }

    // Handle PRNG methods by hoisting in-place field mutation directly on the receiver,
    // pinning non-local receivers once with explicit L-value writeback (bc-lower-calls clones @value args).
    if (isPrngMethodOp(e.get())) {
      auto recv = rewriteExpr(std::move(e->receiver), hoist);
      std::unique_ptr<HirExpr> curRecv;
      std::string writebackKind; // "" | "elem" | "prop"
      std::string wbBaseVar, wbBaseTy, wbIdxVar, wbIdxTy, wbPropName, wbOwnerTy, wbCurVar, wbCurTy;
      int32_t wbFieldIdx = -1;
      if (recv && recv->kind == "local") {
        curRecv = std::move(recv);
      } else if (recv && recv->kind == "elem_get" && recv->receiver && !recv->args.empty()) {
        writebackKind = "elem";
        wbBaseVar = freshTmp("rng_base");
        wbBaseTy = recv->receiver->type;
        wbIdxVar = freshTmp("rng_idx");
        wbIdxTy = recv->args[0]->type;
        wbCurVar = freshTmp("rng_cur");
        wbCurTy = recv->type;
        hoist.push_back(mkVar(wbBaseVar, wbBaseTy, false, std::move(recv->receiver), sp));
        hoist.push_back(mkVar(wbIdxVar, wbIdxTy, false, std::move(recv->args[0]), sp));
        auto eg = std::make_unique<HirExpr>();
        eg->kind = "elem_get"; eg->type = wbCurTy; eg->span = sp;
        eg->receiver = mkLocal(wbBaseVar, wbBaseTy, sp);
        eg->args.push_back(mkLocal(wbIdxVar, wbIdxTy, sp));
        hoist.push_back(mkVar(wbCurVar, wbCurTy, true, std::move(eg), sp));
        curRecv = mkLocal(wbCurVar, wbCurTy, sp);
      } else if (recv && recv->kind == "prop_get" && recv->receiver) {
        writebackKind = "prop";
        wbBaseVar = freshTmp("rng_obj");
        wbBaseTy = recv->receiver->type;
        wbOwnerTy = recv->ownerType;
        wbPropName = recv->name;
        wbFieldIdx = recv->fieldIndex;
        wbCurVar = freshTmp("rng_cur");
        wbCurTy = recv->type;
        hoist.push_back(mkVar(wbBaseVar, wbBaseTy, false, std::move(recv->receiver), sp));
        hoist.push_back(mkVar(wbCurVar, wbCurTy, true,
                              mkPropGet(mkLocal(wbBaseVar, wbBaseTy, sp), wbOwnerTy, wbPropName, wbFieldIdx, wbCurTy, sp), sp));
        curRecv = mkLocal(wbCurVar, wbCurTy, sp);
      } else {
        wbCurVar = freshTmp("rng_cur");
        wbCurTy = recv ? recv->type : e->ownerType;
        hoist.push_back(mkVar(wbCurVar, wbCurTy, true, std::move(recv), sp));
        curRecv = mkLocal(wbCurVar, wbCurTy, sp);
      }

      auto emitWriteback = [&]() {
        if (writebackKind == "elem") {
          auto es = std::make_unique<HirExpr>();
          es->kind = "elem_set"; es->op = "="; es->type = wbCurTy; es->span = sp;
          es->receiver = mkLocal(wbBaseVar, wbBaseTy, sp);
          es->args.push_back(mkLocal(wbIdxVar, wbIdxTy, sp));
          es->args.push_back(mkLocal(wbCurVar, wbCurTy, sp));
          hoist.push_back(mkExprStmt(std::move(es), sp));
        } else if (writebackKind == "prop") {
          hoist.push_back(mkExprStmt(
              mkPropSet(mkLocal(wbBaseVar, wbBaseTy, sp), wbOwnerTy, wbPropName, wbFieldIdx, wbCurTy,
                        mkLocal(wbCurVar, wbCurTy, sp), sp), sp));
        }
      };

      if (e->op == "pcg32_next" || (e->ownerType == "Pcg32" && e->name == "nextU32")) {
        ensurePcg32();
        std::string outFn = ensurePcg32Out(sp);
        std::string oldVar = freshTmp("old");
        std::string outVar = freshTmp("pcg");
        hoist.push_back(mkVar(oldVar, "u64", false,
                              mkPropGet(cloneExpr(curRecv.get()), "Pcg32", "state", 0, "u64", sp), sp));
        auto incRead = mkPropGet(cloneExpr(curRecv.get()), "Pcg32", "inc", 1, "u64", sp);
        auto nextSt = mkBin("+", "u64",
                            mkBin("*", "u64", mkLocal(oldVar, "u64", sp),
                                  mkU64(6364136223846793005ULL, sp), sp),
                            std::move(incRead), sp);
        hoist.push_back(mkExprStmt(mkPropSet(std::move(curRecv), "Pcg32", "state", 0, "u64",
                                             std::move(nextSt), sp), sp));
        emitWriteback();
        std::vector<std::unique_ptr<HirExpr>> cargs;
        cargs.push_back(mkLocal(oldVar, "u64", sp));
        hoist.push_back(mkVar(outVar, "u32", false,
                              mkCall(outFn, "__tsfg_pcg32_out", "u32", std::move(cargs), sp), sp));
        return mkLocal(outVar, "u32", sp);
      }
      // xoro_next
      ensureXoro();
      std::string s0Var = freshTmp("xs0");
      std::string s1Var = freshTmp("xs1");
      std::string tVar = freshTmp("xt");
      std::string outVar = freshTmp("xoro");
      hoist.push_back(mkVar(s0Var, "u64", false,
                            mkPropGet(cloneExpr(curRecv.get()), "Xoroshiro128Plus", "s0", 0, "u64", sp), sp));
      hoist.push_back(mkVar(s1Var, "u64", false,
                            mkPropGet(cloneExpr(curRecv.get()), "Xoroshiro128Plus", "s1", 1, "u64", sp), sp));
      hoist.push_back(mkVar(outVar, "u64", false,
                            mkBin("+", "u64", mkLocal(s0Var, "u64", sp), mkLocal(s1Var, "u64", sp), sp), sp));
      hoist.push_back(mkVar(tVar, "u64", false,
                            mkBin("^", "u64", mkLocal(s1Var, "u64", sp), mkLocal(s0Var, "u64", sp), sp), sp));
      auto rot24 = mkBin("|", "u64",
                         mkBin("<<", "u64", mkLocal(s0Var, "u64", sp), mkU64(24, sp), sp),
                         mkBin(">>", "u64", mkLocal(s0Var, "u64", sp), mkU64(40, sp), sp), sp);
      auto newS0 = mkBin("^", "u64",
                         mkBin("^", "u64", std::move(rot24), mkLocal(tVar, "u64", sp), sp),
                         mkBin("<<", "u64", mkLocal(tVar, "u64", sp), mkU64(16, sp), sp), sp);
      auto newS1 = mkBin("|", "u64",
                         mkBin("<<", "u64", mkLocal(tVar, "u64", sp), mkU64(37, sp), sp),
                         mkBin(">>", "u64", mkLocal(tVar, "u64", sp), mkU64(27, sp), sp), sp);
      hoist.push_back(mkExprStmt(mkPropSet(cloneExpr(curRecv.get()), "Xoroshiro128Plus", "s0", 0, "u64",
                                           std::move(newS0), sp), sp));
      hoist.push_back(mkExprStmt(mkPropSet(std::move(curRecv), "Xoroshiro128Plus", "s1", 1, "u64",
                                           std::move(newS1), sp), sp));
      emitWriteback();
      return mkLocal(outVar, "u64", sp);
    }

    // Recurse children in strict left-to-right evaluation order.
    e->receiver = rewriteExpr(std::move(e->receiver), hoist);
    e->left = rewriteExpr(std::move(e->left), hoist);
    e->right = rewriteExpr(std::move(e->right), hoist);
    e->cond = rewriteExpr(std::move(e->cond), hoist);
    e->thenExpr = rewriteExpr(std::move(e->thenExpr), hoist);
    e->elseExpr = rewriteExpr(std::move(e->elseExpr), hoist);
    for (auto &a : e->args) a = rewriteExpr(std::move(a), hoist);
    for (auto &p : e->props) p.value = rewriteExpr(std::move(p.value), hoist);

    if (e->kind != "math_op" || !isDetMathFixedPrngOp(e->op)) {
      return e;
    }

    const std::string op = e->op;
    auto arg = [&](size_t i, llvm::StringRef dstTy) -> std::unique_ptr<HirExpr> {
      if (i >= e->args.size() || !e->args[i]) return mkI32(0, sp);
      return coerceTo(std::move(e->args[i]), dstTy, sp);
    };

    if (op == "detSinF64") return mkMath1("sin", "f64", arg(0, "f64"), sp);
    if (op == "detCosF64") return mkMath1("cos", "f64", arg(0, "f64"), sp);
    if (op == "detAtan2F64") return mkMath2("atan2", "f64", arg(0, "f64"), arg(1, "f64"), sp);
    if (op == "detSinF32") return mkFround(mkMath1("sin", "f64", arg(0, "f64"), sp), sp);
    if (op == "detCosF32") return mkFround(mkMath1("cos", "f64", arg(0, "f64"), sp), sp);
    if (op == "detAtan2F32") return mkFround(mkMath2("atan2", "f64", arg(0, "f64"), arg(1, "f64"), sp), sp);
    if (op == "detExpF32") return mkFround(mkMath1("exp", "f64", arg(0, "f64"), sp), sp);
    if (op == "detSinCosF32") {
      std::string id = ensureDetSinCosF32(sp);
      return mkCall(id, "__tsfg_det_sincos_f32", "Vec2f", exprs1(arg(0, "f32")), sp);
    }
    if (op == "detAcosF32") {
      std::string id = ensureDetAcosF32(sp);
      return mkCall(id, "__tsfg_det_acos_f32", "f32", exprs1(arg(0, "f32")), sp);
    }
    if (op == "detLog2F32") {
      std::string id = ensureDetLog2F32(sp);
      return mkCall(id, "__tsfg_det_log2_f32", "f32", exprs1(arg(0, "f32")), sp);
    }
    if (op == "fx32FromI32") return mkBin("<<", "i32", arg(0, "i32"), mkI32(16, sp), sp);
    if (op == "fx32ToI32") return mkBin(">>", "i32", arg(0, "i32"), mkI32(16, sp), sp);
    if (op == "fx32FromRaw" || op == "fx32ToRaw") return arg(0, "i32");
    if (op == "fx64FromI64") return mkBin("<<", "i64", arg(0, "i64"), mkI64(32, sp), sp);
    if (op == "fx64ToI64") return mkBin(">>", "i64", arg(0, "i64"), mkI64(32, sp), sp);
    if (op == "fx64FromRaw" || op == "fx64ToRaw") return arg(0, "i64");
    if (op == "fxMul") {
      std::string id = ensureFx32Mul(sp);
      return mkCall(id, "__tsfg_fx32_mul", "i32", exprs2(arg(0, "i32"), arg(1, "i32")), sp);
    }
    if (op == "fxDiv") {
      std::string id = ensureFx32Div(sp);
      return mkCall(id, "__tsfg_fx32_div", "i32", exprs2(arg(0, "i32"), arg(1, "i32")), sp);
    }
    if (op == "fxSqrt") {
      std::string id = ensureFx32Sqrt(sp);
      return mkCall(id, "__tsfg_fx32_sqrt", "i32", exprs1(arg(0, "i32")), sp);
    }
    if (op == "fx64Mul") {
      std::string id = ensureFx64Mul(sp);
      return mkCall(id, "__tsfg_fx64_mul", "i64", exprs2(arg(0, "i64"), arg(1, "i64")), sp);
    }
    if (op == "fx64Div") {
      std::string id = ensureFx64Div(sp);
      return mkCall(id, "__tsfg_fx64_div", "i64", exprs2(arg(0, "i64"), arg(1, "i64")), sp);
    }
    if (op == "fx64Sqrt") {
      std::string id = ensureFx64Sqrt(sp);
      return mkCall(id, "__tsfg_fx64_sqrt", "i64", exprs1(arg(0, "i64")), sp);
    }
    if (op == "fxSin") {
      std::string id = ensureFx32Trig(false, sp);
      return mkCall(id, "__tsfg_fx32_sin", "i32", exprs1(arg(0, "i32")), sp);
    }
    if (op == "fxCos") {
      std::string id = ensureFx32Trig(true, sp);
      return mkCall(id, "__tsfg_fx32_cos", "i32", exprs1(arg(0, "i32")), sp);
    }
    if (op == "vec2fx") {
      std::string id = ensureVec2fxMake(sp);
      return mkCall(id, "__tsfg_vec2fx_make", "Vec2fx", exprs2(arg(0, "i32"), arg(1, "i32")), sp);
    }
    if (op == "vec3fx") {
      std::string id = ensureVec3fxMake(sp);
      return mkCall(id, "__tsfg_vec3fx_make", "Vec3fx", exprs3(arg(0, "i32"), arg(1, "i32"), arg(2, "i32")), sp);
    }
    if (op == "pcg32Seed") {
      std::string id = ensurePcg32Seed(sp);
      return mkCall(id, "__tsfg_pcg32_seed", "Pcg32", exprs2(arg(0, "u64"), arg(1, "u64")), sp);
    }
    if (op == "xoroshiro128PlusSeed") {
      std::string id = ensureXoroSeed(sp);
      return mkCall(id, "__tsfg_xoro_seed", "Xoroshiro128Plus", exprs2(arg(0, "u64"), arg(1, "u64")), sp);
    }
    return e;
  }

  void rewriteStmts(std::vector<HirStmt> &stmts) {
    std::vector<HirStmt> out;
    out.reserve(stmts.size());
    for (auto &s : stmts) {
      std::vector<HirStmt> hoist;
      s.type = normalizeFxType(s.type);
      if (s.init) {
        std::vector<HirStmt> initVec;
        initVec.push_back(std::move(*s.init));
        rewriteStmts(initVec);
        if (initVec.size() == 1) {
          *s.init = std::move(initVec[0]);
        } else {
          for (size_t i = 0; i + 1 < initVec.size(); ++i) hoist.push_back(std::move(initVec[i]));
          *s.init = std::move(initVec.back());
        }
      }
      if (s.kind == "while" || s.kind == "do_while") {
        std::vector<HirStmt> condHoist;
        s.cond = rewriteExpr(std::move(s.cond), condHoist);
        rewriteStmts(s.body);
        if (!condHoist.empty()) {
          if (s.kind == "while") {
            std::vector<HirStmt> newBody;
            for (auto &ch : condHoist) newBody.push_back(std::move(ch));
            HirStmt brk;
            brk.kind = "break";
            brk.span = s.span;
            newBody.push_back(mkIf(mkUnary("!", "bool", std::move(s.cond), s.span),
                                   stmts1(std::move(brk)), {}, s.span));
            for (auto &bs : s.body) newBody.push_back(std::move(bs));
            s.body = std::move(newBody);
            auto always = std::make_unique<HirExpr>();
            always->kind = "bool_lit"; always->type = "bool"; always->boolVal = true; always->span = s.span;
            s.cond = std::move(always);
          } else {
            for (auto &ch : condHoist) s.body.push_back(std::move(ch));
          }
        }
      } else {
        s.expr = rewriteExpr(std::move(s.expr), hoist);
        s.cond = rewriteExpr(std::move(s.cond), hoist);
        s.update = rewriteExpr(std::move(s.update), hoist);
        rewriteStmts(s.thenStmts);
        rewriteStmts(s.elseStmts);
        rewriteStmts(s.body);
        rewriteStmts(s.catchBody);
        rewriteStmts(s.finallyBody);
        for (auto &c : s.cases) {
          c.test = rewriteExpr(std::move(c.test), hoist);
          rewriteStmts(c.body);
        }
      }
      for (auto &h : hoist) out.push_back(std::move(h));
      out.push_back(std::move(s));
    }
    stmts = std::move(out);
  }
};

} // namespace

bool programHasRollbackSafe(const HirProgram &prog) {
  for (const auto &fn : prog.functions) {
    if (isFnRollbackSafe(fn)) return true;
  }
  return false;
}

bool programHasDetMathFixedPrng(const HirProgram &prog) {
  for (const auto &fn : prog.functions) {
    if (isFxTypeName(fn.returnType)) return true;
    for (const auto &p : fn.params) {
      if (isFxTypeName(p.type)) return true;
    }
    if (stmtsUseP1A(fn.body)) return true;
  }
  return false;
}

bool verifyRollbackSafety(const HirProgram &prog, const VerifiedEffects &effects,
                          std::vector<HirDiagnostic> &diags) {
  const size_t initialDiags = diags.size();
  TypeChildrenMap childrenMap;
  for (const auto &td : prog.types) {
    if (!td.baseClass.empty()) childrenMap[td.baseClass].push_back(td.id);
    for (const auto &iface : td.implements) childrenMap[iface].push_back(td.id);
    for (const auto &implId : td.implementingClasses) childrenMap[td.id].push_back(implId);
  }
  std::map<std::string, FnRollbackFacts> factsById;
  for (const auto &fn : prog.functions) {
    FnRollbackFacts facts;
    for (const auto &dc : fn.directCalls) {
      if (prog.findFunction(dc)) facts.callees.push_back(dc);
    }
    scanStmtsForRollback(fn.body, prog, childrenMap, facts);
    factsById[fn.id] = std::move(facts);
  }

  for (const auto &root : prog.functions) {
    if (!isFnRollbackSafe(root)) continue;
    if (hasRbDiagForFn(diags, root.name)) continue;

    // Enforce @no_gc / @no_alloc on @rollback_safe functions per Spec §4.1.2.
    auto eit = effects.transitiveEffectsByFn.find(root.id);
    if (eit != effects.transitiveEffectsByFn.end() &&
        (eit->second.count("alloc") || eit->second.count("managed_ref"))) {
      std::string effName = eit->second.count("alloc") ? "alloc" : "managed_ref";
      addRbDiag(diags, "r10-rollback-global-mutation",
                "@rollback_safe function '" + root.name + "' violates @no_gc/@no_alloc (effect '" +
                    effName + "')",
                root.span);
      continue;
    }

    // BFS transitive walk over callees recording first offending path.
    std::queue<std::string> q;
    std::map<std::string, std::string> parent;
    std::set<std::string> visited;
    q.push(root.id);
    visited.insert(root.id);

    bool reported = false;
    while (!q.empty() && !reported) {
      std::string curId = q.front();
      q.pop();
      auto fit = factsById.find(curId);
      if (fit == factsById.end()) continue;
      const auto &facts = fit->second;

      if (!facts.mutableGlobal.empty() || !facts.externCall.empty() || facts.indirectCall) {
        std::vector<std::string> chain;
        for (std::string walk = curId; !walk.empty();) {
          const HirFunction *wf = prog.findFunction(walk);
          chain.push_back(wf ? wf->name : walk);
          auto pit = parent.find(walk);
          walk = (pit != parent.end()) ? pit->second : std::string();
        }
        std::reverse(chain.begin(), chain.end());
        std::string pathStr;
        for (size_t i = 0; i < chain.size(); ++i) {
          if (i > 0) pathStr += " -> ";
          pathStr += chain[i];
        }
        std::string msg;
        if (!facts.mutableGlobal.empty()) {
          msg = "@rollback_safe function '" + root.name + "' " + facts.mutableGlobalKind +
                " mutable module global '" + facts.mutableGlobal + "'";
        } else if (!facts.externCall.empty()) {
          msg = "@rollback_safe function '" + root.name +
                "' calls non-rollback extern host function '" + facts.externCall + "'";
        } else {
          msg = "@rollback_safe function '" + root.name +
                "' performs forbidden indirect/optional call";
        }
        if (chain.size() > 1) msg += " (via " + pathStr + ")";
        addRbDiag(diags, "r10-rollback-global-mutation", std::move(msg),
                  facts.badSpan.file.empty() ? root.span : facts.badSpan);
        reported = true;
        break;
      }

      for (const auto &callee : facts.callees) {
        if (visited.insert(callee).second) {
          parent[callee] = curId;
          q.push(callee);
        }
      }
    }
  }
  return diags.size() == initialDiags;
}

bool lowerDetMathFixedPrngInProgram(HirProgram &prog, std::vector<HirDiagnostic> &diags) {
  (void)diags;
  if (!programHasDetMathFixedPrng(prog)) return true;

  P1ARewriter rw(prog);
  const size_t origCount = prog.functions.size();
  for (size_t i = 0; i < origCount; ++i) {
    auto &fn = prog.functions[i];
    fn.returnType = normalizeFxType(fn.returnType);
    for (auto &p : fn.params) p.type = normalizeFxType(p.type);
    if (P1ARewriter::stmtsHavePrngCall(fn.body)) {
      P1ARewriter::desugarPrngLoops(fn.body);
    }
    rw.rewriteStmts(fn.body);
  }
  for (auto &hf : rw.helpers) {
    prog.functions.push_back(std::move(hf));
  }
  prog.buildIndexes();
  return true;
}

} // namespace tsfg::unified
