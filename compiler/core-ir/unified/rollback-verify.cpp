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
  HirSpan badSpan;
  std::vector<std::string> callees;
};

void scanExprForRollback(const HirExpr *e, const HirProgram &prog,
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
    scanExprForRollback(e->left.get(), prog, true, facts);
    scanExprForRollback(e->right.get(), prog, false, facts);
    return;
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
    }
  }
  scanExprForRollback(e->left.get(), prog, false, facts);
  scanExprForRollback(e->right.get(), prog, false, facts);
  scanExprForRollback(e->cond.get(), prog, false, facts);
  scanExprForRollback(e->thenExpr.get(), prog, false, facts);
  scanExprForRollback(e->elseExpr.get(), prog, false, facts);
  scanExprForRollback(e->receiver.get(), prog, false, facts);
  for (const auto &a : e->args) scanExprForRollback(a.get(), prog, false, facts);
  for (const auto &p : e->props) scanExprForRollback(p.value.get(), prog, false, facts);
}

void scanStmtsForRollback(const std::vector<HirStmt> &stmts, const HirProgram &prog,
                          FnRollbackFacts &facts);

void scanStmtForRollback(const HirStmt &s, const HirProgram &prog, FnRollbackFacts &facts) {
  scanExprForRollback(s.expr.get(), prog, false, facts);
  scanExprForRollback(s.cond.get(), prog, false, facts);
  scanExprForRollback(s.update.get(), prog, false, facts);
  if (s.init) scanStmtForRollback(*s.init, prog, facts);
  scanStmtsForRollback(s.thenStmts, prog, facts);
  scanStmtsForRollback(s.elseStmts, prog, facts);
  scanStmtsForRollback(s.body, prog, facts);
  scanStmtsForRollback(s.catchBody, prog, facts);
  scanStmtsForRollback(s.finallyBody, prog, facts);
  for (const auto &c : s.cases) {
    scanExprForRollback(c.test.get(), prog, false, facts);
    scanStmtsForRollback(c.body, prog, facts);
  }
}

void scanStmtsForRollback(const std::vector<HirStmt> &stmts, const HirProgram &prog,
                          FnRollbackFacts &facts) {
  for (const auto &s : stmts) scanStmtForRollback(s, prog, facts);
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
    hf.body.push_back(mkVar("xd", "f64", false, mkConv("f64", "checked", mkLocal("x", "f32", sp), sp), sp));
    auto isBad = mkBin("||", "bool",
                       mkBin("!==", "bool", mkLocal("xd", "f64", sp), mkLocal("xd", "f64", sp), sp),
                       mkBin("<", "bool", mkLocal("xd", "f64", sp),
                             mkFloatBits("f64", "0000000000000000", "0.0", sp), sp), sp);
    hf.body.push_back(mkIf(std::move(isBad), stmts1(mkRet(mkFloatBits("f32", "7fc00000", "NaN", sp), sp)), {}, sp));
    hf.body.push_back(mkIf(mkBin("===", "bool", mkLocal("xd", "f64", sp),
                                 mkFloatBits("f64", "0000000000000000", "0.0", sp), sp),
                           stmts1(mkRet(mkFloatBits("f32", "ff800000", "-Infinity", sp), sp)), {}, sp));
    hf.body.push_back(mkIf(mkBin("===", "bool", mkLocal("xd", "f64", sp),
                                 mkFloatBits("f64", "7ff0000000000000", "Infinity", sp), sp),
                           stmts1(mkRet(mkFloatBits("f32", "7f800000", "Infinity", sp), sp)), {}, sp));
    hf.body.push_back(mkIf(mkBin("===", "bool", mkLocal("xd", "f64", sp),
                                 mkFloatBits("f64", "3ff0000000000000", "1.0", sp), sp),
                           stmts1(mkRet(mkFloatBits("f32", "00000000", "0.0", sp), sp)), {}, sp));
    hf.body.push_back(mkVar("bits", "u32", false,
                            mkConv("u32", "reinterpret", mkLocal("x", "f32", sp), sp), sp));
    auto mantZero = mkBin("===", "bool",
                          mkBin("&", "u32", mkLocal("bits", "u32", sp), mkU32(0x007FFFFFu, sp), sp),
                          mkU32(0u, sp), sp);
    std::vector<HirStmt> pow2Body;
    pow2Body.push_back(mkVar("bexp", "i32", false,
                             mkConv("i32", "wrap",
                                    mkBin("&", "u32",
                                          mkBin(">>>", "u32", mkLocal("bits", "u32", sp), mkU32(23u, sp), sp),
                                          mkU32(0xFFu, sp), sp), sp), sp));
    pow2Body.push_back(mkIf(mkBin("!==", "bool", mkLocal("bexp", "i32", sp), mkI32(0, sp), sp),
                            stmts1(mkRet(mkFround(mkConv("f64", "checked",
                                                         mkBin("-", "i32", mkLocal("bexp", "i32", sp), mkI32(127, sp), sp),
                                                         sp), sp), sp)),
                            {}, sp));
    hf.body.push_back(mkIf(std::move(mantZero), std::move(pow2Body), {}, sp));
    hf.body.push_back(mkRet(mkFround(mkBin("*", "f64",
                                           mkMath1("log", "f64", mkLocal("xd", "f64", sp), sp),
                                           mkFloatBits("f64", "3ff71547652b82fe", "1.4426950408889634", sp), sp),
                                     sp), sp));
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

  std::unique_ptr<HirExpr> rewriteExpr(std::unique_ptr<HirExpr> e, std::vector<HirStmt> &hoist) {
    if (!e) return nullptr;
    const HirSpan sp = e->span;
    e->type = normalizeFxType(e->type);

    // Handle PRNG methods by hoisting in-place field mutation directly on the receiver.
    if (isPrngMethodOp(e.get())) {
      auto recv = rewriteExpr(std::move(e->receiver), hoist);
      if (e->op == "pcg32_next" || (e->ownerType == "Pcg32" && e->name == "nextU32")) {
        ensurePcg32();
        std::string outFn = ensurePcg32Out(sp);
        std::string oldVar = freshTmp("old");
        std::string outVar = freshTmp("pcg");
        hoist.push_back(mkVar(oldVar, "u64", false,
                              mkPropGet(cloneExpr(recv.get()), "Pcg32", "state", 0, "u64", sp), sp));
        auto incRead = mkPropGet(cloneExpr(recv.get()), "Pcg32", "inc", 1, "u64", sp);
        auto nextSt = mkBin("+", "u64",
                            mkBin("*", "u64", mkLocal(oldVar, "u64", sp),
                                  mkU64(6364136223846793005ULL, sp), sp),
                            std::move(incRead), sp);
        hoist.push_back(mkExprStmt(mkPropSet(std::move(recv), "Pcg32", "state", 0, "u64",
                                             std::move(nextSt), sp), sp));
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
                            mkPropGet(cloneExpr(recv.get()), "Xoroshiro128Plus", "s0", 0, "u64", sp), sp));
      hoist.push_back(mkVar(s1Var, "u64", false,
                            mkPropGet(cloneExpr(recv.get()), "Xoroshiro128Plus", "s1", 1, "u64", sp), sp));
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
      hoist.push_back(mkExprStmt(mkPropSet(cloneExpr(recv.get()), "Xoroshiro128Plus", "s0", 0, "u64",
                                           std::move(newS0), sp), sp));
      hoist.push_back(mkExprStmt(mkPropSet(std::move(recv), "Xoroshiro128Plus", "s1", 1, "u64",
                                           std::move(newS1), sp), sp));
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
  (void)effects;
  const size_t initialDiags = diags.size();
  std::map<std::string, FnRollbackFacts> factsById;
  for (const auto &fn : prog.functions) {
    FnRollbackFacts facts;
    for (const auto &dc : fn.directCalls) {
      if (prog.findFunction(dc)) facts.callees.push_back(dc);
    }
    scanStmtsForRollback(fn.body, prog, facts);
    factsById[fn.id] = std::move(facts);
  }

  for (const auto &root : prog.functions) {
    if (!isFnRollbackSafe(root)) continue;
    if (hasRbDiagForFn(diags, root.name)) continue;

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

      if (!facts.mutableGlobal.empty() || !facts.externCall.empty()) {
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
        } else {
          msg = "@rollback_safe function '" + root.name +
                "' calls non-rollback extern host function '" + facts.externCall + "'";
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
    rw.rewriteStmts(fn.body);
  }
  for (auto &hf : rw.helpers) {
    prog.functions.push_back(std::move(hf));
  }
  prog.buildIndexes();
  return true;
}

} // namespace tsfg::unified
