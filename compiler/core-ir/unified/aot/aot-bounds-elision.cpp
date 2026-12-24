// SPDX-License-Identifier: MIT
// Unit-stride (+1) Multi-Versioned static loop bounds-check elision (BCE), raw pointer
// hoisting, pairwise `noalias` disjointness verification, and preheader batch fuel deduction
// for `ReadSpan<T>`, `Span<T>`, `ReadScratchSpan<T>`, `ScratchSpan<T>`, and non-resizing packed `T[]`.
#include "aot-bounds-elision.h"
#include "aot-vec-scratch.h"
#include "aot-module-ctx.h"
#include "../verify-scratch-vec.h"
#include <limits>
#include <map>
#include <set>

namespace tsfg::unified::aot {

namespace {

static constexpr int64_t kMaxElidedConstOffset = 1048576;

bool isEligibleIndexType(llvm::StringRef ty) {
  return ty == "u32" || ty == "usize" || ty == "i32";
}

bool isStrictSpanType(llvm::StringRef ty) {
  return !isUnionType(ty) && isSpanType(ty);
}

bool isReadScratchSpanType(llvm::StringRef ty) {
  return ty.starts_with("ReadScratchSpan<") && ty.ends_with(">");
}

bool isMutScratchSpanType(llvm::StringRef ty) {
  return ty.starts_with("ScratchSpan<") && ty.ends_with(">");
}

bool isStrictScratchSpanType(llvm::StringRef ty) {
  return !isUnionType(ty) && (isReadScratchSpanType(ty) || isMutScratchSpanType(ty));
}

bool isStrictPackedScalarArrayType(llvm::StringRef ty) {
  if (isUnionType(ty) || !isArrayType(ty)) return false;
  return packedArrayKindForElemTypeAot(unwrapArrayElemTypeAot(ty)) >= 1u;
}

bool isPureScalarElemType(llvm::StringRef elemTy) {
  std::string t = elemTy.trim().str();
  if (t.empty() || isUnionType(t) || t == "string" || t == "unknown" || t == "any") return false;
  return isScalarType(t);
}

uint32_t scalarElemByteWidth(llvm::StringRef elemTy) {
  llvm::StringRef t = elemTy.trim();
  if (t == "u8" || t == "i8" || t == "bool" || t == "boolean") return 1u;
  if (t == "u16" || t == "i16") return 2u;
  if (t == "u32" || t == "i32" || t == "f32") return 4u;
  if (t == "u64" || t == "i64" || t == "usize" || t == "isize" || t == "f64" || t == "number") return 8u;
  return 0u;
}

std::string unwrapViewElemType(llvm::StringRef viewTy) {
  std::string base = stripNullish(viewTy);
  if (isStringViewType(base)) return "u8";
  if (isReadSpanType(base)) return unwrapGenericArg(base, "ReadSpan<");
  if (isMutSpanType(base)) return unwrapGenericArg(base, "Span<");
  if (isReadScratchSpanType(base)) return unwrapGenericArg(base, "ReadScratchSpan<");
  if (isMutScratchSpanType(base)) return unwrapGenericArg(base, "ScratchSpan<");
  if (isStorageReadBufferType(base)) return unwrapGenericArg(base, "StorageReadBuffer<");
  if (isStorageBufferType(base)) return unwrapGenericArg(base, "StorageBuffer<");
  if (isArrayType(base)) return unwrapArrayElemTypeAot(base);
  return "";
}

bool isStrictPackedRefArrayType(llvm::StringRef ty, const HirProgram &prog) {
  if (isUnionType(ty) || !isArrayType(ty)) return false;
  return isPackedRefElemTypeAot(unwrapArrayElemTypeAot(ty), prog);
}

bool classifyCpuElidableViewType(llvm::StringRef ty, bool allowPackedArray,
                                 const HirProgram &prog,
                                 ElidedViewKind &kindOut, bool &isWritableOut) {
  if (!isUnionType(ty) && isStringViewType(ty)) {
    kindOut = ElidedViewKind::StringView;
    isWritableOut = false;
    return true;
  }
  if (isStrictSpanType(ty)) {
    kindOut = ElidedViewKind::Span;
    isWritableOut = isMutSpanType(ty);
    return true;
  }
  if (isStrictScratchSpanType(ty)) {
    std::string elem = unwrapViewElemType(ty);
    int32_t ek = scratchElemKindFromType(elem);
    if (ek < 0 || ek == SCRATCH_ELEM_F16) return false;
    kindOut = ElidedViewKind::ScratchSpan;
    isWritableOut = isMutScratchSpanType(ty);
    return true;
  }
  if (allowPackedArray && isStrictPackedScalarArrayType(ty)) {
    kindOut = ElidedViewKind::PackedArray;
    isWritableOut = true;
    return true;
  }
  if (allowPackedArray && isStrictPackedRefArrayType(ty, prog)) {
    kindOut = ElidedViewKind::PackedArray;
    isWritableOut = false;
    return true;
  }
  return false;
}

int32_t resolveViewKindCode(ElidedViewKind kind, llvm::StringRef elemTy, const HirProgram &prog) {
  if (kind == ElidedViewKind::StringView) {
    return 1; // u8
  }
  if (kind == ElidedViewKind::ScratchSpan) {
    return scratchElemKindFromType(elemTy);
  }
  return static_cast<int32_t>(arrayFastKindForElemTypeAot(elemTy, prog));
}

bool isLocalNamed(const HirExpr *e, llvm::StringRef name) {
  return e && e->kind == "local" && e->name == name;
}

bool tryExtractConstIntExpr(const HirExpr *e, const FnLowerer &fl, int64_t &outVal,
                            llvm::StringRef shadowedVar = {}) {
  if (!e) return false;
  if (e->kind == "int_lit") {
    outVal = parseInt64Val(e->intVal);
    return true;
  }
  if (e->kind == "convert" && e->convKind == "checked" && e->left) {
    int64_t inner = 0;
    if (!tryExtractConstIntExpr(e->left.get(), fl, inner, shadowedVar)) return false;
    if (e->type == "i32" && (inner < std::numeric_limits<int32_t>::min() ||
                             inner > std::numeric_limits<int32_t>::max())) {
      return false;
    }
    if (e->type == "u32" && (inner < 0 || inner > 0xFFFFFFFFLL)) return false;
    if (e->type == "usize" && inner < 0) return false;
    outVal = inner;
    return true;
  }
  if (e->kind == "local") {
    if (!shadowedVar.empty() && e->name == shadowedVar) return false;
    const auto *b = fl.lookupBinding(e->name);
    if (b && b->isConst && !b->isCaptured && b->hasConstInt) {
      outVal = b->constIntVal;
      return true;
    }
  }
  return false;
}

// Match `i`, `toU32(i)`, `toI32(i)`, `toUsize(i)`, `i as u32`, or `i + constOff` / `constOff + i`
// (`0 <= constOff <= kMaxElidedConstOffset`).
bool matchIndexVarWithConstOffset(const HirExpr *idxE, llvm::StringRef idxName,
                                  const FnLowerer *fl, int64_t &constOffOut) {
  if (!idxE) return false;
  if (isLocalNamed(idxE, idxName)) {
    constOffOut = 0;
    return true;
  }
  if ((idxE->kind == "convert" || idxE->kind == "cast") && idxE->left &&
      isEligibleIndexType(idxE->type)) {
    return matchIndexVarWithConstOffset(idxE->left.get(), idxName, fl, constOffOut);
  }
  if (idxE->kind == "binary" && idxE->op == "+" && isEligibleIndexType(idxE->type) &&
      idxE->left && idxE->right) {
    auto extractNonNegConst = [&](const HirExpr *ce, int64_t &cOut) -> bool {
      if (!ce) return false;
      if (ce->kind == "int_lit") {
        cOut = parseInt64Val(ce->intVal);
        return cOut >= 0 && cOut <= kMaxElidedConstOffset;
      }
      if (fl && tryExtractConstIntExpr(ce, *fl, cOut, idxName)) {
        return cOut >= 0 && cOut <= kMaxElidedConstOffset;
      }
      return false;
    };
    int64_t baseOff = 0;
    int64_t addOff = 0;
    if (matchIndexVarWithConstOffset(idxE->left.get(), idxName, fl, baseOff) &&
        extractNonNegConst(idxE->right.get(), addOff) &&
        baseOff + addOff <= kMaxElidedConstOffset) {
      constOffOut = baseOff + addOff;
      return true;
    }
    if (matchIndexVarWithConstOffset(idxE->right.get(), idxName, fl, baseOff) &&
        extractNonNegConst(idxE->left.get(), addOff) &&
        baseOff + addOff <= kMaxElidedConstOffset) {
      constOffOut = baseOff + addOff;
      return true;
    }
  }
  return false;
}

// Verify loop body contains NO calls, NO allocations, NO array resizes, and NO scope/arena rewinds
// so backing `bytes.ptr` / `arena.buf.ptr` and array lengths remain 100% invariant across the loop!
bool exprIsPureNoCallNoResize(const HirExpr *e, llvm::StringRef allowSelfCallFn = "") {
  if (!e) return true;
  llvm::StringRef k = e->kind;
  if (k == "call") {
    if (allowSelfCallFn.empty() || e->target != allowSelfCallFn) return false;
  } else if (k == "method_call" || k == "call_indirect" || k == "opt_call" ||
      k == "super_ctor" || k == "super_method" || k == "new" ||
      k == "object_lit" || k == "array_lit" || k == "tuple_lit" ||
      k == "str_lit" || k == "str_op" ||
      k == "map_op" || k == "set_op" || k == "closure" || k == "fn_ref" ||
      k == "read_span" || k == "mut_span" || k == "scratch_op" ||
      k == "typeof" || k == "ecs_cmd") {
    return false;
  }
  if (k == "string_view" && e->op != "byte_at" && e->op != "byte_length") return false;
  if (k == "seq" && llvm::StringRef(e->op).starts_with("console.")) return false;
  if (k == "vec_op" && e->ownerType != "Vec2f" && e->ownerType != "Vec3f" &&
      e->ownerType != "Vec4f" && e->ownerType != "Quatf" && e->ownerType != "Mat4f") {
    return false;
  }
  if (k == "arr_op" && e->op != "length") return false;
  if ((k == "prop_get" || k == "opt_prop" || k == "prop_set") && !e->target.empty()) return false;
  if (k == "prop_set" && e->name == "length") return false;
  if (k == "assign" && e->left && e->left->kind == "prop_get" &&
      (!e->left->target.empty() || e->left->name == "length")) {
    return false;
  }
  // Check if `elem_set` or `assign` to `elem_get` could append (`idx == arr.length`):
  // Note: if any array write inside the loop is NOT elided, `array_set` at `idx == len` could resize!
  // We handle that separately or require all `Array<T>` writes in the loop to target elided views
  // (or `ScratchSpan` / `Span`, which never resize).
  if (!exprIsPureNoCallNoResize(e->left.get(), allowSelfCallFn)) return false;
  if (!exprIsPureNoCallNoResize(e->right.get(), allowSelfCallFn)) return false;
  if (!exprIsPureNoCallNoResize(e->cond.get(), allowSelfCallFn)) return false;
  if (!exprIsPureNoCallNoResize(e->thenExpr.get(), allowSelfCallFn)) return false;
  if (!exprIsPureNoCallNoResize(e->elseExpr.get(), allowSelfCallFn)) return false;
  if (!exprIsPureNoCallNoResize(e->receiver.get(), allowSelfCallFn)) return false;
  for (const auto &a : e->args) {
    if (!exprIsPureNoCallNoResize(a.get(), allowSelfCallFn)) return false;
  }
  for (const auto &p : e->props) {
    if (!exprIsPureNoCallNoResize(p.value.get(), allowSelfCallFn)) return false;
  }
  return true;
}

bool stmtsArePureNoCallNoResize(const std::vector<HirStmt> &stmts, llvm::StringRef allowSelfCallFn = "");

bool stmtIsPureNoCallNoResize(const HirStmt &s, llvm::StringRef allowSelfCallFn = "") {
  if (s.freshEnv) return false;
  llvm::StringRef k = s.kind;
  if (k == "try" || k == "throw" || k == "scratch_scope" || k == "for_of" || k == "ecs_for_query") {
    return false;
  }
  if (k == "var" && (s.captured || s.envSlot >= 0)) return false;
  if (!exprIsPureNoCallNoResize(s.expr.get(), allowSelfCallFn)) return false;
  if (!exprIsPureNoCallNoResize(s.cond.get(), allowSelfCallFn)) return false;
  if (!exprIsPureNoCallNoResize(s.update.get(), allowSelfCallFn)) return false;
  if (s.init && !stmtIsPureNoCallNoResize(*s.init, allowSelfCallFn)) return false;
  if (!stmtsArePureNoCallNoResize(s.body, allowSelfCallFn)) return false;
  if (!stmtsArePureNoCallNoResize(s.thenStmts, allowSelfCallFn)) return false;
  if (!stmtsArePureNoCallNoResize(s.elseStmts, allowSelfCallFn)) return false;
  for (const auto &sc : s.cases) {
    if (!exprIsPureNoCallNoResize(sc.test.get(), allowSelfCallFn)) return false;
    if (!stmtsArePureNoCallNoResize(sc.body, allowSelfCallFn)) return false;
  }
  return true;
}

bool stmtsArePureNoCallNoResize(const std::vector<HirStmt> &stmts, llvm::StringRef allowSelfCallFn) {
  for (const auto &s : stmts) {
    if (!stmtIsPureNoCallNoResize(s, allowSelfCallFn)) return false;
  }
  return true;
}

// Check if there is ANY `elem_set` (or `assign`/`++`/`--` on `elem_get`) on an `Array<T>`
// in `stmts` that is NOT an elided `[i + constOff]` access (because an un-elided `arr[k] = x`
// at `k == arr.length` could grow `arr` and reallocate `arr.bytes.ptr`!).
struct IntInterval {
  bool hasLo = false;
  bool hasHi = false;
  int64_t lo = 0;
  int64_t hi = 0;
  std::string symBaseVar;

  bool isBoundedNonNeg() const {
    return symBaseVar.empty() && hasLo && hasHi && lo >= 0 && hi >= lo && hi <= kMaxElidedConstOffset;
  }
  bool isAffineValid() const {
    return !symBaseVar.empty() && hasLo && hasHi && hi >= lo &&
           lo >= -kMaxElidedConstOffset && hi <= kMaxElidedConstOffset;
  }
  bool isAffineNonNeg() const {
    return !symBaseVar.empty() && hasLo && hasHi && lo >= 0 && hi >= lo && hi <= kMaxElidedConstOffset;
  }
};

IntInterval evalExprInterval(const HirExpr *e, const std::map<std::string, IntInterval> &env,
                             const FnLowerer &fl, llvm::StringRef shadowedVar) {
  if (!e) return {};
  int64_t cv = 0;
  if (tryExtractConstIntExpr(e, fl, cv, shadowedVar)) {
    return {true, true, cv, cv};
  }
  if (e->kind == "local") {
    auto it = env.find(e->name);
    if (it != env.end()) return it->second;
    if (shadowedVar.empty() || e->name != shadowedVar) {
      if (const auto *lb = fl.lookupBinding(e->name)) {
        if (!lb->isCaptured) {
          if (lb->isConst && lb->hasInterval) {
            return {true, true, lb->intervalLo, lb->intervalHi, ""};
          }
          if (lb->type == "i32" || lb->type == "u32") {
            return {true, true, 0, 0, e->name};
          }
        }
      }
    }
    return {};
  }
  if ((e->kind == "convert" || e->kind == "cast") && e->left && isEligibleIndexType(e->type)) {
    IntInterval in = evalExprInterval(e->left.get(), env, fl, shadowedVar);
    if (in.isBoundedNonNeg() || in.isAffineNonNeg()) return in;
    return {};
  }
  if (e->kind == "ternary" && e->cond && e->thenExpr && e->elseExpr) {
    IntInterval T = evalExprInterval(e->thenExpr.get(), env, fl, shadowedVar);
    IntInterval E = evalExprInterval(e->elseExpr.get(), env, fl, shadowedVar);
    // Recognize `X < C ? X : C` (`min(X, C)`) and `X <= C ? X : C`!
    if (e->cond->kind == "binary" && (e->cond->op == "<" || e->cond->op == "<=") &&
        T.isBoundedNonNeg() && E.isBoundedNonNeg() && E.lo == E.hi) {
      int64_t cap = E.hi;
      return {true, true, std::min(T.lo, cap), std::min(T.hi, cap)};
    }
    if (T.isBoundedNonNeg() && E.isBoundedNonNeg()) {
      return {true, true, std::min(T.lo, E.lo), std::max(T.hi, E.hi)};
    }
    return {};
  }
  if (e->kind == "binary" && e->left && e->right) {
    IntInterval L = evalExprInterval(e->left.get(), env, fl, shadowedVar);
    IntInterval R = evalExprInterval(e->right.get(), env, fl, shadowedVar);
    if (e->op == "&") {
      if (R.isBoundedNonNeg() && R.lo == R.hi) return {true, true, 0, R.hi};
      if (L.isBoundedNonNeg() && L.lo == L.hi) return {true, true, 0, L.hi};
      if (L.isBoundedNonNeg() && R.isBoundedNonNeg()) return {true, true, 0, std::min(L.hi, R.hi)};
      return {};
    }
    if (e->op == "+" && ((L.isAffineValid() && R.isBoundedNonNeg()) || (L.isBoundedNonNeg() && R.isAffineValid()))) {
      const std::string &base = !L.symBaseVar.empty() ? L.symBaseVar : R.symBaseVar;
      int64_t nlo = L.lo + R.lo, nhi = L.hi + R.hi;
      if (nlo >= -kMaxElidedConstOffset && nhi <= kMaxElidedConstOffset) {
        return {true, true, nlo, nhi, base};
      }
      return {};
    }
    if (e->op == "-" && L.isAffineValid() && R.isBoundedNonNeg()) {
      int64_t nlo = L.lo - R.hi, nhi = L.hi - R.lo;
      if (nlo >= -kMaxElidedConstOffset && nhi <= kMaxElidedConstOffset) {
        return {true, true, nlo, nhi, L.symBaseVar};
      }
      return {};
    }
    if (!L.isBoundedNonNeg() || !R.isBoundedNonNeg()) return {};
    if (e->op == "+") {
      int64_t nlo = L.lo + R.lo, nhi = L.hi + R.hi;
      if (nhi <= kMaxElidedConstOffset) return {true, true, nlo, nhi};
    } else if (e->op == "-") {
      if (L.lo >= R.hi) return {true, true, L.lo - R.hi, L.hi - R.lo};
    } else if (e->op == "*") {
      if (R.hi == 0 || L.hi <= kMaxElidedConstOffset / R.hi) {
        return {true, true, L.lo * R.lo, L.hi * R.hi};
      }
    } else if (e->op == "<<") {
      if (R.hi <= 20 && (L.hi << R.hi) <= kMaxElidedConstOffset) {
        return {true, true, L.lo << R.lo, L.hi << R.hi};
      }
    } else if (e->op == ">>" || e->op == ">>>") {
      if (R.hi <= 30) return {true, true, L.lo >> R.hi, L.hi >> R.lo};
    } else if (e->op == "|") {
      uint64_t m = static_cast<uint64_t>(L.hi | R.hi);
      uint64_t upper = 0;
      while (upper < m) upper = (upper << 1) | 1ULL;
      if (upper <= static_cast<uint64_t>(kMaxElidedConstOffset)) {
        return {true, true, 0, static_cast<int64_t>(upper)};
      }
    }
  }
  return {};
}

void invalidateModifiedLocalsExpr(const HirExpr *e, std::map<std::string, IntInterval> &env) {
  if (!e) return;
  if (e->kind == "assign" && e->left && e->left->kind == "local") env.erase(e->left->name);
  if (e->kind == "unary" && (e->op == "++" || e->op == "--") && e->left && e->left->kind == "local") {
    env.erase(e->left->name);
  }
  invalidateModifiedLocalsExpr(e->left.get(), env);
  invalidateModifiedLocalsExpr(e->right.get(), env);
  invalidateModifiedLocalsExpr(e->cond.get(), env);
  invalidateModifiedLocalsExpr(e->thenExpr.get(), env);
  invalidateModifiedLocalsExpr(e->elseExpr.get(), env);
  invalidateModifiedLocalsExpr(e->receiver.get(), env);
  for (const auto &a : e->args) invalidateModifiedLocalsExpr(a.get(), env);
  for (const auto &p : e->props) invalidateModifiedLocalsExpr(p.value.get(), env);
}

void invalidateModifiedLocalsStmts(const std::vector<HirStmt> &stmts, std::map<std::string, IntInterval> &env);

void invalidateModifiedLocalsStmt(const HirStmt &s, std::map<std::string, IntInterval> &env) {
  if (s.kind == "var" || s.kind == "for_of") env.erase(s.name);
  invalidateModifiedLocalsExpr(s.expr.get(), env);
  invalidateModifiedLocalsExpr(s.cond.get(), env);
  invalidateModifiedLocalsExpr(s.update.get(), env);
  if (s.init) invalidateModifiedLocalsStmt(*s.init, env);
  invalidateModifiedLocalsStmts(s.body, env);
  invalidateModifiedLocalsStmts(s.thenStmts, env);
  invalidateModifiedLocalsStmts(s.elseStmts, env);
  invalidateModifiedLocalsStmts(s.catchBody, env);
  invalidateModifiedLocalsStmts(s.finallyBody, env);
  for (const auto &sc : s.cases) {
    invalidateModifiedLocalsExpr(sc.test.get(), env);
    invalidateModifiedLocalsStmts(sc.body, env);
  }
}

void invalidateModifiedLocalsStmts(const std::vector<HirStmt> &stmts, std::map<std::string, IntInterval> &env) {
  for (const auto &s : stmts) invalidateModifiedLocalsStmt(s, env);
}

struct StaticViewAccessSummary {
  bool hasLinear = false;
  bool hasUnproven = false;
  int64_t maxLinearOff = 0;
  int64_t staticReqLen = 0;
  std::string symBaseVar;
  int64_t symReqAdd = 0;
  std::set<const HirExpr *> provenExprs;
};

bool tryMatchClampIfStmt(const HirStmt &s, const FnLowerer &fl, llvm::StringRef idxName,
                         std::map<std::string, IntInterval> &env) {
  if (s.kind != "if" || !s.elseStmts.empty() || s.thenStmts.size() != 1 || !s.cond) return false;
  if (s.cond->kind != "binary" || !s.cond->left || s.cond->left->kind != "local") return false;
  const std::string &var = s.cond->left->name;
  int64_t cmpC = 0;
  if (!tryExtractConstIntExpr(s.cond->right.get(), fl, cmpC, idxName)) return false;
  const HirStmt &ts = s.thenStmts[0];
  const HirExpr *asg = nullptr;
  if (ts.kind == "expr" && ts.expr) asg = ts.expr.get();
  else if (ts.kind == "block" && ts.body.size() == 1 && ts.body[0].kind == "expr") asg = ts.body[0].expr.get();
  if (!asg || asg->kind != "assign" || (!asg->op.empty() && asg->op != "=") ||
      !asg->left || asg->left->kind != "local" || asg->left->name != var) {
    return false;
  }
  int64_t setC = 0;
  if (!tryExtractConstIntExpr(asg->right.get(), fl, setC, idxName)) return false;

  IntInterval cur = env[var];
  if (s.cond->op == "<" || s.cond->op == "<=") {
    int64_t floorVal = (s.cond->op == "<") ? std::min(cmpC, setC) : std::min(cmpC + 1, setC);
    bool hadLo = cur.hasLo;
    cur.hasLo = true;
    cur.lo = hadLo ? std::max(cur.lo, floorVal) : floorVal;
    if (cur.hasHi && setC > cur.hi) cur.hi = setC;
    env[var] = cur;
    return true;
  }
  if (s.cond->op == ">=" || s.cond->op == ">") {
    int64_t ceilVal = (s.cond->op == ">=") ? std::max(cmpC - 1, setC) : std::max(cmpC, setC);
    if (!cur.hasLo || setC >= cur.lo) {
      cur.hasHi = true;
      cur.hi = ceilVal;
      env[var] = cur;
      return true;
    }
  }
  return false;
}

bool isExactUnitStrideUpdate(const HirExpr *upd, llvm::StringRef iName, const FnLowerer &fl);
void analyzeLoopBodyIntervalsStmts(const std::vector<HirStmt> &stmts, llvm::StringRef idxName,
                                   const FnLowerer &fl, std::map<std::string, IntInterval> &env,
                                   std::map<std::string, StaticViewAccessSummary> &outViews,
                                   std::set<const HirExpr *> &allProvenIdxOut);

void analyzeLoopBodyIntervalsExpr(const HirExpr *e, llvm::StringRef idxName,
                                  const FnLowerer &fl, std::map<std::string, IntInterval> &env,
                                  std::map<std::string, StaticViewAccessSummary> &outViews,
                                  std::set<const HirExpr *> &allProvenIdxOut) {
  if (!e) return;
  analyzeLoopBodyIntervalsExpr(e->left.get(), idxName, fl, env, outViews, allProvenIdxOut);
  analyzeLoopBodyIntervalsExpr(e->right.get(), idxName, fl, env, outViews, allProvenIdxOut);
  analyzeLoopBodyIntervalsExpr(e->cond.get(), idxName, fl, env, outViews, allProvenIdxOut);
  analyzeLoopBodyIntervalsExpr(e->thenExpr.get(), idxName, fl, env, outViews, allProvenIdxOut);
  analyzeLoopBodyIntervalsExpr(e->elseExpr.get(), idxName, fl, env, outViews, allProvenIdxOut);
  analyzeLoopBodyIntervalsExpr(e->receiver.get(), idxName, fl, env, outViews, allProvenIdxOut);
  for (const auto &a : e->args) analyzeLoopBodyIntervalsExpr(a.get(), idxName, fl, env, outViews, allProvenIdxOut);
  for (const auto &p : e->props) analyzeLoopBodyIntervalsExpr(p.value.get(), idxName, fl, env, outViews, allProvenIdxOut);

  if ((e->kind == "elem_get" || e->kind == "elem_set") && !e->optional &&
      e->receiver && e->receiver->kind == "local") {
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get()
                                           : (e->kind == "elem_set" ? e->left.get() : e->right.get());
    int64_t off = 0;
    if (matchIndexVarWithConstOffset(idxE, idxName, &fl, off)) {
      auto &sv = outViews[e->receiver->name];
      sv.hasLinear = true;
      if (off > sv.maxLinearOff) sv.maxLinearOff = off;
    } else if (idxE && isEligibleIndexType(idxE->type)) {
      IntInterval iv = evalExprInterval(idxE, env, fl, idxName);
      if (iv.isBoundedNonNeg()) {
        auto &sv = outViews[e->receiver->name];
        sv.staticReqLen = std::max<int64_t>(sv.staticReqLen, iv.hi + 1);
        sv.provenExprs.insert(idxE);
        allProvenIdxOut.insert(idxE);
      } else if (iv.isAffineNonNeg()) {
        auto &sv = outViews[e->receiver->name];
        if (sv.symBaseVar.empty() || sv.symBaseVar == iv.symBaseVar) {
          sv.symBaseVar = iv.symBaseVar;
          sv.symReqAdd = std::max<int64_t>(sv.symReqAdd, iv.hi + 1);
          sv.provenExprs.insert(idxE);
          allProvenIdxOut.insert(idxE);
        } else {
          sv.hasUnproven = true;
        }
      } else {
        outViews[e->receiver->name].hasUnproven = true;
      }
    } else {
      outViews[e->receiver->name].hasUnproven = true;
    }
  }
  if ((e->kind == "convert" || e->kind == "cast") && e->left && isEligibleIndexType(e->type)) {
    IntInterval civ = evalExprInterval(e->left.get(), env, fl, idxName);
    if (civ.isBoundedNonNeg() || civ.isAffineNonNeg()) {
      allProvenIdxOut.insert(e);
    }
  }
  if (e->kind == "string_view" && e->op == "byte_at" && !e->optional) {
    const HirExpr *recvE = e->receiver ? e->receiver.get() : e->left.get();
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : nullptr;
    if (recvE && recvE->kind == "local") {
      int64_t off = 0;
      if (matchIndexVarWithConstOffset(idxE, idxName, &fl, off)) {
        auto &sv = outViews[recvE->name];
        sv.hasLinear = true;
        if (off > sv.maxLinearOff) sv.maxLinearOff = off;
      } else if (idxE && isEligibleIndexType(idxE->type)) {
        IntInterval iv = evalExprInterval(idxE, env, fl, idxName);
        if (iv.isBoundedNonNeg()) {
          auto &sv = outViews[recvE->name];
          sv.staticReqLen = std::max<int64_t>(sv.staticReqLen, iv.hi + 1);
          sv.provenExprs.insert(idxE);
          allProvenIdxOut.insert(idxE);
        } else {
          outViews[recvE->name].hasUnproven = true;
        }
      } else {
        outViews[recvE->name].hasUnproven = true;
      }
    }
  }
  if (e->kind == "assign" && e->left && e->left->kind == "local") {
    if (e->op.empty() || e->op == "=") {
      env[e->left->name] = evalExprInterval(e->right.get(), env, fl, idxName);
    } else {
      env.erase(e->left->name);
    }
  } else if (e->kind == "unary" && (e->op == "++" || e->op == "--") && e->left && e->left->kind == "local") {
    env.erase(e->left->name);
  }
}

void analyzeLoopBodyIntervalsStmts(const std::vector<HirStmt> &stmts, llvm::StringRef idxName,
                                   const FnLowerer &fl, std::map<std::string, IntInterval> &env,
                                   std::map<std::string, StaticViewAccessSummary> &outViews,
                                   std::set<const HirExpr *> &allProvenIdxOut) {
  for (const auto &s : stmts) {
    if (s.kind == "var") {
      analyzeLoopBodyIntervalsExpr(s.expr.get(), idxName, fl, env, outViews, allProvenIdxOut);
      env[s.name] = evalExprInterval(s.expr.get(), env, fl, idxName);
      continue;
    }
    if (s.kind == "expr") {
      analyzeLoopBodyIntervalsExpr(s.expr.get(), idxName, fl, env, outViews, allProvenIdxOut);
      continue;
    }
    if (s.kind == "block" && s.label.empty()) {
      analyzeLoopBodyIntervalsStmts(s.body, idxName, fl, env, outViews, allProvenIdxOut);
      continue;
    }
    if (tryMatchClampIfStmt(s, fl, idxName, env)) {
      continue;
    }
    if (s.kind == "if") {
      analyzeLoopBodyIntervalsExpr(s.cond.get(), idxName, fl, env, outViews, allProvenIdxOut);
      auto envThen = env;
      auto envElse = env;
      analyzeLoopBodyIntervalsStmts(s.thenStmts, idxName, fl, envThen, outViews, allProvenIdxOut);
      analyzeLoopBodyIntervalsStmts(s.elseStmts, idxName, fl, envElse, outViews, allProvenIdxOut);
      invalidateModifiedLocalsStmts(s.thenStmts, env);
      invalidateModifiedLocalsStmts(s.elseStmts, env);
      continue;
    }
    // Propagate loop-invariant outer intervals into nested unit-stride `for (let j = initE; j < boundE; j++)`!
    if (s.kind == "for" && !s.freshEnv && s.init && s.init->kind == "var" && !s.init->name.empty() &&
        s.init->expr && s.cond && s.cond->kind == "binary" && s.cond->op == "<" &&
        isLocalNamed(s.cond->left.get(), s.init->name) &&
        isExactUnitStrideUpdate(s.update.get(), s.init->name, fl) &&
        !isVarAssignedOrCapturedInStmts(s.init->name, s.body)) {
      IntInterval initIv = evalExprInterval(s.init->expr.get(), env, fl, idxName);
      IntInterval boundIv = evalExprInterval(s.cond->right.get(), env, fl, idxName);
      invalidateModifiedLocalsStmt(s, env);
      auto innerEnv = env;
      if (initIv.isBoundedNonNeg() && boundIv.isBoundedNonNeg() && boundIv.hi > initIv.lo) {
        innerEnv[s.init->name] = {true, true, initIv.lo, boundIv.hi - 1};
      } else {
        innerEnv.erase(s.init->name);
      }
      analyzeLoopBodyIntervalsExpr(s.init->expr.get(), idxName, fl, innerEnv, outViews, allProvenIdxOut);
      analyzeLoopBodyIntervalsExpr(s.cond.get(), idxName, fl, innerEnv, outViews, allProvenIdxOut);
      analyzeLoopBodyIntervalsStmts(s.body, idxName, fl, innerEnv, outViews, allProvenIdxOut);
      continue;
    }
    invalidateModifiedLocalsStmt(s, env);
    std::map<std::string, IntInterval> emptyEnv;
    analyzeLoopBodyIntervalsExpr(s.expr.get(), idxName, fl, emptyEnv, outViews, allProvenIdxOut);
    analyzeLoopBodyIntervalsExpr(s.cond.get(), idxName, fl, emptyEnv, outViews, allProvenIdxOut);
    analyzeLoopBodyIntervalsExpr(s.update.get(), idxName, fl, emptyEnv, outViews, allProvenIdxOut);
    if (s.init) {
      invalidateModifiedLocalsStmt(*s.init, emptyEnv);
      analyzeLoopBodyIntervalsExpr(s.init->expr.get(), idxName, fl, emptyEnv, outViews, allProvenIdxOut);
    }
    analyzeLoopBodyIntervalsStmts(s.body, idxName, fl, emptyEnv, outViews, allProvenIdxOut);
    for (const auto &sc : s.cases) {
      analyzeLoopBodyIntervalsExpr(sc.test.get(), idxName, fl, emptyEnv, outViews, allProvenIdxOut);
      analyzeLoopBodyIntervalsStmts(sc.body, idxName, fl, emptyEnv, outViews, allProvenIdxOut);
    }
  }
}

bool exprHasUnelidedArrayWrite(const HirExpr *e, llvm::StringRef idxName, const FnLowerer &fl,
                               const std::set<const HirExpr *> &provenStaticIdx) {
  if (!e) return false;
  auto checkWriteTarget = [&](const HirExpr *recv, const HirExpr *idxE) -> bool {
    if (!recv) return true;
    std::string rTy = stripNullish(recv->type);
    if (isScratchSpanType(rTy) || isSpanType(rTy)) return false; // never resizes
    int64_t dummyOff = 0;
    if (recv->kind == "local" &&
        (matchIndexVarWithConstOffset(idxE, idxName, &fl, dummyOff) || provenStaticIdx.count(idxE))) {
      const auto *vb = fl.lookupBinding(recv->name);
      if (vb && vb->isConst && !vb->isCaptured && isStrictPackedScalarArrayType(vb->type)) {
        return false; // will be elided & preheader-checked `< alen`!
      }
    }
    return true;
  };
  if (e->kind == "elem_set") {
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : e->left.get();
    if (checkWriteTarget(e->receiver.get(), idxE)) return true;
  }
  if ((e->kind == "assign" || (e->kind == "unary" && (e->op == "++" || e->op == "--"))) &&
      e->left && e->left->kind == "elem_get") {
    const HirExpr *idxE = !e->left->args.empty() ? e->left->args[0].get() : e->left->right.get();
    if (checkWriteTarget(e->left->receiver.get(), idxE)) return true;
  }
  if (exprHasUnelidedArrayWrite(e->left.get(), idxName, fl, provenStaticIdx)) return true;
  if (exprHasUnelidedArrayWrite(e->right.get(), idxName, fl, provenStaticIdx)) return true;
  if (exprHasUnelidedArrayWrite(e->cond.get(), idxName, fl, provenStaticIdx)) return true;
  if (exprHasUnelidedArrayWrite(e->thenExpr.get(), idxName, fl, provenStaticIdx)) return true;
  if (exprHasUnelidedArrayWrite(e->elseExpr.get(), idxName, fl, provenStaticIdx)) return true;
  if (exprHasUnelidedArrayWrite(e->receiver.get(), idxName, fl, provenStaticIdx)) return true;
  for (const auto &a : e->args) {
    if (exprHasUnelidedArrayWrite(a.get(), idxName, fl, provenStaticIdx)) return true;
  }
  for (const auto &p : e->props) {
    if (exprHasUnelidedArrayWrite(p.value.get(), idxName, fl, provenStaticIdx)) return true;
  }
  return false;
}

bool stmtsHaveUnelidedArrayWrite(const std::vector<HirStmt> &stmts, llvm::StringRef idxName,
                                 const FnLowerer &fl, const std::set<const HirExpr *> &provenStaticIdx);

bool stmtHasUnelidedArrayWrite(const HirStmt &s, llvm::StringRef idxName, const FnLowerer &fl,
                               const std::set<const HirExpr *> &provenStaticIdx) {
  if (exprHasUnelidedArrayWrite(s.expr.get(), idxName, fl, provenStaticIdx)) return true;
  if (exprHasUnelidedArrayWrite(s.cond.get(), idxName, fl, provenStaticIdx)) return true;
  if (exprHasUnelidedArrayWrite(s.update.get(), idxName, fl, provenStaticIdx)) return true;
  if (s.init && stmtHasUnelidedArrayWrite(*s.init, idxName, fl, provenStaticIdx)) return true;
  if (stmtsHaveUnelidedArrayWrite(s.body, idxName, fl, provenStaticIdx)) return true;
  if (stmtsHaveUnelidedArrayWrite(s.thenStmts, idxName, fl, provenStaticIdx)) return true;
  if (stmtsHaveUnelidedArrayWrite(s.elseStmts, idxName, fl, provenStaticIdx)) return true;
  for (const auto &sc : s.cases) {
    if (exprHasUnelidedArrayWrite(sc.test.get(), idxName, fl, provenStaticIdx)) return true;
    if (stmtsHaveUnelidedArrayWrite(sc.body, idxName, fl, provenStaticIdx)) return true;
  }
  return false;
}

bool stmtsHaveUnelidedArrayWrite(const std::vector<HirStmt> &stmts, llvm::StringRef idxName,
                                 const FnLowerer &fl, const std::set<const HirExpr *> &provenStaticIdx) {
  for (const auto &s : stmts) {
    if (stmtHasUnelidedArrayWrite(s, idxName, fl, provenStaticIdx)) return true;
  }
  return false;
}

// Check if the loop body in `fastB` is guaranteed to execute all `T` trips without early exit
// (`break`/`continue`/`return`/`throw`), inner loops (which consume dynamic fuel), or mid-loop traps
// (so batching `(T + 1)` fuel in `fastB`'s preheader is 100% observationally identical!).
bool exprCanNeverTrapInFastB(const HirExpr *e, llvm::StringRef idxName,
                             const std::set<LexicalBindingId> &hoistedBindingIds,
                             const std::set<const HirExpr *> &allProvenIdx,
                             const FnLowerer &fl) {
  if (!e) return true;
  llvm::StringRef k = e->kind;
  if (k == "int_lit" || k == "float_lit" || k == "bool_lit" || k == "undef" || k == "null" ||
      k == "local" || k == "this") {
    return true;
  }
  if (k == "global" || k == "non_null" || k == "byte_op" || k == "env_var") {
    return false;
  }
  if (k == "convert") {
    if (e->convKind == "wrap" || e->convKind == "bitcast" || e->convKind == "widen" || e->convKind == "reinterpret") {
      return exprCanNeverTrapInFastB(e->left.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
    }
    int64_t dummyOff = 0;
    if (e->convKind == "checked" && (e->type == "u32" || e->type == "usize" || e->type == "i32") &&
        (allProvenIdx.count(e) ||
         (matchIndexVarWithConstOffset(e, idxName, &fl, dummyOff) && dummyOff == 0))) {
      return true;
    }
    // Widening / lossless int->i32 or u32->i32 when proven in range, or float->float (non-checked)
    if (e->convKind != "checked" && (e->type == "f64" || e->type == "number" || e->type == "f32")) {
      return exprCanNeverTrapInFastB(e->left.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
    }
    if (e->type == "f64" || e->type == "number") {
      return exprCanNeverTrapInFastB(e->left.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
    }
    if (e->type == "f32" && e->left &&
        (e->left->type == "f32" || e->left->type == "i32" || e->left->type == "u32" ||
         e->left->type == "i16" || e->left->type == "u16" || e->left->type == "i8" || e->left->type == "u8")) {
      return exprCanNeverTrapInFastB(e->left.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
    }
    return false;
  }
  if (k == "cast") {
    return exprCanNeverTrapInFastB(e->left.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
  }
  if (k == "unary") {
    return exprCanNeverTrapInFastB(e->left.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
  }
  if (k == "binary") {
    bool isFloatRes = (e->type == "f32" || e->type == "f64" || e->type == "number");
    if (!isFloatRes && (e->op == "/" || e->op == "%" || e->op == "**")) {
      return false;
    }
    if (e->op == "<<" || e->op == ">>" || e->op == ">>>") {
      int32_t width = (e->type == "i64" || e->type == "u64" || e->type == "isize" || e->type == "usize") ? 64
                    : ((e->type == "i8" || e->type == "u8") ? 8 : ((e->type == "i16" || e->type == "u16") ? 16 : 32));
      int64_t sh = -1;
      bool ok = (tryExtractConstIntExpr(e->right.get(), fl, sh, idxName) && sh >= 0 && sh < width) ||
                fl.canStaticallyElideShiftCheck(e->right.get(), width);
      if (!ok) return false;
    }
    return exprCanNeverTrapInFastB(e->left.get(), idxName, hoistedBindingIds, allProvenIdx, fl) &&
           exprCanNeverTrapInFastB(e->right.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
  }
  if (k == "ternary") {
    return exprCanNeverTrapInFastB(e->cond.get(), idxName, hoistedBindingIds, allProvenIdx, fl) &&
           exprCanNeverTrapInFastB(e->thenExpr.get(), idxName, hoistedBindingIds, allProvenIdx, fl) &&
           exprCanNeverTrapInFastB(e->elseExpr.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
  }
  if (k == "nullish") {
    return exprCanNeverTrapInFastB(e->left.get(), idxName, hoistedBindingIds, allProvenIdx, fl) &&
           exprCanNeverTrapInFastB(e->right.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
  }
  if (k == "math_op") {
    for (const auto &a : e->args) {
      if (!exprCanNeverTrapInFastB(a.get(), idxName, hoistedBindingIds, allProvenIdx, fl)) return false;
    }
    return true;
  }
  if (k == "vec_op" && (e->ownerType == "Vec2f" || e->ownerType == "Vec3f" ||
                        e->ownerType == "Vec4f" || e->ownerType == "Quatf")) {
    if (e->op == "vec2f" || e->op == "vec3f" || e->op == "vec4f" || e->op == "quatf" ||
        e->op == "quat_identity" || e->op == "add" || e->op == "sub" || e->op == "mul" ||
        e->op == "scale" || e->op == "dot" || e->op == "cross" || e->op == "length_sq" ||
        e->op == "length" || e->op == "normalize" || e->op == "lerp" || e->op == "clamp" ||
        e->op == "quat_mul" || e->op == "quat_normalize" || e->op == "quat_rotate_vec3") {
      for (const auto &a : e->args) {
        if (!exprCanNeverTrapInFastB(a.get(), idxName, hoistedBindingIds, allProvenIdx, fl)) return false;
      }
      return true;
    }
    return false;
  }
  if (k == "prop_get" && !e->optional && e->target.empty() && e->receiver) {
    if (e->receiver->type == "Vec2f" || e->receiver->type == "Vec3f" ||
        e->receiver->type == "Vec4f" || e->receiver->type == "Quatf") {
      return exprCanNeverTrapInFastB(e->receiver.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
    }
    // Non-null `this.scalarField` or non-null concrete class scalar field read cannot trap!
    std::string rTy = e->receiver->type;
    if (!mayBeNullishAot(rTy) && !isUnionType(rTy) &&
        (e->receiver->kind == "this" || e->receiver->kind == "local")) {
      int32_t dummyFields = -1;
      if (fl.mb.isConfirmedValidFieldSlot(rTy, e->fieldIndex, e->name, dummyFields)) {
        return true;
      }
    }
  }
  if (k == "prop_set" && !e->optional && e->target.empty() && (e->op.empty() || e->op == "=") && e->receiver) {
    std::string rTy = e->receiver->type;
    if (!mayBeNullishAot(rTy) && !isUnionType(rTy) &&
        (e->receiver->kind == "this" || e->receiver->kind == "local")) {
      int32_t dummyFields = -1;
      if (fl.mb.isConfirmedValidFieldSlot(rTy, e->fieldIndex, e->name, dummyFields) &&
          fl.mb.isConfirmedNonGcField(rTy, e->fieldIndex, e->name)) {
        return exprCanNeverTrapInFastB(e->right.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
      }
    }
  }
  if (k == "string_view" && e->op == "byte_at" && !e->optional) {
    const HirExpr *recvE = e->receiver ? e->receiver.get() : e->left.get();
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : nullptr;
    int64_t dummyOff = 0;
    if (recvE && recvE->kind == "local") {
      const auto *vb = fl.lookupBinding(recvE->name);
      if (vb && hoistedBindingIds.count(vb->bindingId) &&
          (allProvenIdx.count(idxE) || matchIndexVarWithConstOffset(idxE, idxName, &fl, dummyOff))) {
        return exprCanNeverTrapInFastB(idxE, idxName, hoistedBindingIds, allProvenIdx, fl);
      }
    }
    return false;
  }
  if (k == "elem_get" && !e->optional && e->receiver && e->receiver->kind == "local") {
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : e->right.get();
    int64_t dummyOff = 0;
    const auto *vb = fl.lookupBinding(e->receiver->name);
    if (vb && hoistedBindingIds.count(vb->bindingId) &&
        (allProvenIdx.count(idxE) || matchIndexVarWithConstOffset(idxE, idxName, &fl, dummyOff))) {
      return exprCanNeverTrapInFastB(idxE, idxName, hoistedBindingIds, allProvenIdx, fl);
    }
    return false;
  }
  if (k == "elem_set" && e->receiver && e->receiver->kind == "local") {
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : e->left.get();
    const HirExpr *rhsE = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
    int64_t dummyOff = 0;
    const auto *vb = fl.lookupBinding(e->receiver->name);
    if (!vb || !hoistedBindingIds.count(vb->bindingId) ||
        !(allProvenIdx.count(idxE) || matchIndexVarWithConstOffset(idxE, idxName, &fl, dummyOff))) {
      return false;
    }
    if (!e->op.empty() && e->op != "=") {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      bool isFloatRes = (e->type == "f32" || e->type == "f64" || e->type == "number");
      if (!isFloatRes && (binOp == "/" || binOp == "%" || binOp == "<<" || binOp == ">>" || binOp == ">>>")) {
        return false;
      }
    }
    return exprCanNeverTrapInFastB(idxE, idxName, hoistedBindingIds, allProvenIdx, fl) &&
           exprCanNeverTrapInFastB(rhsE, idxName, hoistedBindingIds, allProvenIdx, fl);
  }
  if (k == "assign" && e->left) {
    if (!e->op.empty() && e->op != "=" && e->op != "||=" && e->op != "&&=" && e->op != ("??" "=")) {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      bool isFloatRes = (e->type == "f32" || e->type == "f64" || e->type == "number");
      if (!isFloatRes && (binOp == "/" || binOp == "%" || binOp == "<<" || binOp == ">>" || binOp == ">>>")) {
        return false;
      }
    }
    if (e->left->kind == "local") {
      return exprCanNeverTrapInFastB(e->right.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
    }
    if (e->left->kind == "elem_get" && e->left->receiver && e->left->receiver->kind == "local") {
      const HirExpr *idxE = !e->left->args.empty() ? e->left->args[0].get() : e->left->right.get();
      int64_t dummyOff = 0;
      const auto *vb = fl.lookupBinding(e->left->receiver->name);
      if (vb && hoistedBindingIds.count(vb->bindingId) &&
          (allProvenIdx.count(idxE) || matchIndexVarWithConstOffset(idxE, idxName, &fl, dummyOff))) {
        return exprCanNeverTrapInFastB(idxE, idxName, hoistedBindingIds, allProvenIdx, fl) &&
               exprCanNeverTrapInFastB(e->right.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
      }
    }
    return false;
  }
  return false;
}

bool stmtsCanBatchFuelInFastB(const std::vector<HirStmt> &stmts, llvm::StringRef idxName,
                              const std::set<LexicalBindingId> &hoistedBindingIds,
                              const std::set<const HirExpr *> &allProvenIdx,
                              const FnLowerer &fl, bool &hasEarlyBreakOut);

bool stmtCanBatchFuelInFastB(const HirStmt &s, llvm::StringRef idxName,
                             const std::set<LexicalBindingId> &hoistedBindingIds,
                             const std::set<const HirExpr *> &allProvenIdx,
                             const FnLowerer &fl, bool &hasEarlyBreakOut) {
  if (s.freshEnv) return false;
  llvm::StringRef k = s.kind;
  if (k == "empty") return true;
  if (k == "continue" && s.label.empty()) return true;
  if (k == "break" && s.label.empty()) {
    hasEarlyBreakOut = true;
    return true;
  }
  if (k == "var") {
    if (s.captured || s.envSlot >= 0) return false;
    return exprCanNeverTrapInFastB(s.expr.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
  }
  if (k == "expr") {
    return exprCanNeverTrapInFastB(s.expr.get(), idxName, hoistedBindingIds, allProvenIdx, fl);
  }
  if (k == "block" && s.label.empty()) {
    return stmtsCanBatchFuelInFastB(s.body, idxName, hoistedBindingIds, allProvenIdx, fl, hasEarlyBreakOut);
  }
  if (k == "if") {
    return exprCanNeverTrapInFastB(s.cond.get(), idxName, hoistedBindingIds, allProvenIdx, fl) &&
           stmtsCanBatchFuelInFastB(s.thenStmts, idxName, hoistedBindingIds, allProvenIdx, fl, hasEarlyBreakOut) &&
           stmtsCanBatchFuelInFastB(s.elseStmts, idxName, hoistedBindingIds, allProvenIdx, fl, hasEarlyBreakOut);
  }
  return false;
}

bool stmtsCanBatchFuelInFastB(const std::vector<HirStmt> &stmts, llvm::StringRef idxName,
                              const std::set<LexicalBindingId> &hoistedBindingIds,
                              const std::set<const HirExpr *> &allProvenIdx,
                              const FnLowerer &fl, bool &hasEarlyBreakOut) {
  for (const auto &s : stmts) {
    if (!stmtCanBatchFuelInFastB(s, idxName, hoistedBindingIds, allProvenIdx, fl, hasEarlyBreakOut)) return false;
  }
  return true;
}

bool tryExtractDirectViewLength(const HirExpr *e, std::string &viewNameOut) {
  if (!e) return false;
  if (e->kind == "string_view" && e->op == "byte_length" && !e->optional) {
    const HirExpr *rv = e->receiver ? e->receiver.get() : e->left.get();
    if (rv && rv->kind == "local") {
      viewNameOut = rv->name;
      return true;
    }
  }
  if (e->kind == "arr_op" && e->op == "length" && e->receiver && e->receiver->kind == "local") {
    viewNameOut = e->receiver->name;
    return true;
  }
  if (e->kind == "prop_get" && e->name == "length" && !e->optional && e->receiver &&
      e->receiver->kind == "local") {
    viewNameOut = e->receiver->name;
    return true;
  }
  return false;
}

bool tryExtractViewLengthOrChecked(const HirExpr *e, std::string &viewNameOut,
                                   bool &needsI32CheckOut) {
  if (!e) return false;
  if (tryExtractDirectViewLength(e, viewNameOut)) {
    needsI32CheckOut = false;
    return true;
  }
  if (e->kind == "convert" && e->convKind == "checked" && e->left &&
      (e->type == "u32" || e->type == "usize" || e->type == "i32")) {
    if (tryExtractDirectViewLength(e->left.get(), viewNameOut)) {
      needsI32CheckOut = (e->type == "i32");
      return true;
    }
  }
  return false;
}

bool isExactUnitStrideUpdate(const HirExpr *upd, llvm::StringRef iName, const FnLowerer &fl) {
  if (!upd) return false;
  if (upd->kind == "unary" && upd->op == "++" && isLocalNamed(upd->left.get(), iName)) {
    return true;
  }
  if (upd->kind == "assign" && upd->op == "+=" && isLocalNamed(upd->left.get(), iName)) {
    int64_t step = 0;
    return tryExtractConstIntExpr(upd->right.get(), fl, step, iName) && step == 1;
  }
  if (upd->kind == "assign" && (upd->op.empty() || upd->op == "=") &&
      isLocalNamed(upd->left.get(), iName) && upd->right && upd->right->kind == "binary" &&
      upd->right->op == "+") {
    int64_t step = 0;
    if (isLocalNamed(upd->right->left.get(), iName) &&
        tryExtractConstIntExpr(upd->right->right.get(), fl, step, iName) && step == 1) {
      return true;
    }
    if (isLocalNamed(upd->right->right.get(), iName) &&
        tryExtractConstIntExpr(upd->right->left.get(), fl, step, iName) && step == 1) {
      return true;
    }
  }
  return false;
}

bool exprWritesOrCapturesVar(const HirExpr *e, llvm::StringRef varName) {
  if (!e) return false;
  if (e->kind == "assign" && isLocalNamed(e->left.get(), varName)) return true;
  if (e->kind == "unary" && (e->op == "++" || e->op == "--") &&
      isLocalNamed(e->left.get(), varName)) {
    return true;
  }
  if (e->kind == "env_var" && e->name == varName) return true;
  if (exprWritesOrCapturesVar(e->left.get(), varName)) return true;
  if (exprWritesOrCapturesVar(e->right.get(), varName)) return true;
  if (exprWritesOrCapturesVar(e->cond.get(), varName)) return true;
  if (exprWritesOrCapturesVar(e->thenExpr.get(), varName)) return true;
  if (exprWritesOrCapturesVar(e->elseExpr.get(), varName)) return true;
  if (exprWritesOrCapturesVar(e->receiver.get(), varName)) return true;
  for (const auto &a : e->args) {
    if (exprWritesOrCapturesVar(a.get(), varName)) return true;
  }
  for (const auto &p : e->props) {
    if (exprWritesOrCapturesVar(p.value.get(), varName)) return true;
  }
  return false;
}

bool stmtWritesOrCapturesVar(const HirStmt &s, llvm::StringRef varName) {
  if (s.kind == "var" && s.name == varName) return true;
  if (s.kind == "for_of" && s.name == varName) return true;
  if (s.kind == "for_of" || s.kind == "ecs_for_query") {
    for (const auto &iv : s.iterVars) {
      if (iv == varName) return true;
    }
  }
  if (s.kind == "try" && s.hasCatch && s.catchVar == varName) return true;
  if (exprWritesOrCapturesVar(s.expr.get(), varName)) return true;
  if (exprWritesOrCapturesVar(s.cond.get(), varName)) return true;
  if (exprWritesOrCapturesVar(s.update.get(), varName)) return true;
  if (s.init && stmtWritesOrCapturesVar(*s.init, varName)) return true;
  if (isVarAssignedOrCapturedInStmts(varName, s.body)) return true;
  if (isVarAssignedOrCapturedInStmts(varName, s.thenStmts)) return true;
  if (isVarAssignedOrCapturedInStmts(varName, s.elseStmts)) return true;
  if (isVarAssignedOrCapturedInStmts(varName, s.catchBody)) return true;
  if (isVarAssignedOrCapturedInStmts(varName, s.finallyBody)) return true;
  for (const auto &sc : s.cases) {
    if (exprWritesOrCapturesVar(sc.test.get(), varName)) return true;
    if (isVarAssignedOrCapturedInStmts(varName, sc.body)) return true;
  }
  return false;
}

bool stmtShadowsVar(const HirStmt &s, llvm::StringRef varName) {
  if ((s.kind == "var" || s.kind == "for_of") && s.name == varName) return true;
  if (s.kind == "for_of" || s.kind == "ecs_for_query") {
    for (const auto &iv : s.iterVars) {
      if (iv == varName) return true;
    }
  }
  if (s.kind == "try" && s.hasCatch && s.catchVar == varName) return true;
  if (s.init && stmtShadowsVar(*s.init, varName)) return true;
  if (isVarShadowedInStmts(varName, s.body)) return true;
  if (isVarShadowedInStmts(varName, s.thenStmts)) return true;
  if (isVarShadowedInStmts(varName, s.elseStmts)) return true;
  if (isVarShadowedInStmts(varName, s.catchBody)) return true;
  if (isVarShadowedInStmts(varName, s.finallyBody)) return true;
  for (const auto &sc : s.cases) {
    if (isVarShadowedInStmts(varName, sc.body)) return true;
  }
  return false;
}

bool exprWritesViewIdx(const HirExpr *e, llvm::StringRef viewName, llvm::StringRef idxName) {
  (void)idxName;
  if (!e) return false;
  if (e->kind == "elem_set" && isLocalNamed(e->receiver.get(), viewName)) {
    return true;
  }
  if ((e->kind == "assign" || (e->kind == "unary" && (e->op == "++" || e->op == "--"))) &&
      e->left && e->left->kind == "elem_get" && isLocalNamed(e->left->receiver.get(), viewName)) {
    return true;
  }
  if (exprWritesViewIdx(e->left.get(), viewName, idxName)) return true;
  if (exprWritesViewIdx(e->right.get(), viewName, idxName)) return true;
  if (exprWritesViewIdx(e->cond.get(), viewName, idxName)) return true;
  if (exprWritesViewIdx(e->thenExpr.get(), viewName, idxName)) return true;
  if (exprWritesViewIdx(e->elseExpr.get(), viewName, idxName)) return true;
  if (exprWritesViewIdx(e->receiver.get(), viewName, idxName)) return true;
  for (const auto &a : e->args) {
    if (exprWritesViewIdx(a.get(), viewName, idxName)) return true;
  }
  for (const auto &p : e->props) {
    if (exprWritesViewIdx(p.value.get(), viewName, idxName)) return true;
  }
  return false;
}

bool stmtWritesViewIdx(const HirStmt &s, llvm::StringRef viewName, llvm::StringRef idxName) {
  if (exprWritesViewIdx(s.expr.get(), viewName, idxName)) return true;
  if (exprWritesViewIdx(s.cond.get(), viewName, idxName)) return true;
  if (exprWritesViewIdx(s.update.get(), viewName, idxName)) return true;
  if (s.init && stmtWritesViewIdx(*s.init, viewName, idxName)) return true;
  if (bodyWritesViewIndex(viewName, idxName, s.body)) return true;
  if (bodyWritesViewIndex(viewName, idxName, s.thenStmts)) return true;
  if (bodyWritesViewIndex(viewName, idxName, s.elseStmts)) return true;
  if (bodyWritesViewIndex(viewName, idxName, s.catchBody)) return true;
  if (bodyWritesViewIndex(viewName, idxName, s.finallyBody)) return true;
  for (const auto &sc : s.cases) {
    if (exprWritesViewIdx(sc.test.get(), viewName, idxName)) return true;
    if (bodyWritesViewIndex(viewName, idxName, sc.body)) return true;
  }
  return false;
}

void collectIndexedViewsExpr(const HirExpr *e, llvm::StringRef idxName, const FnLowerer &fl,
                             std::map<std::string, int64_t> &maxOffByView) {
  if (!e) return;
  if ((e->kind == "elem_get" || e->kind == "elem_set") && !e->optional &&
      e->receiver && e->receiver->kind == "local") {
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get()
                                           : (e->kind == "elem_set" ? e->left.get() : e->right.get());
    int64_t off = 0;
    if (matchIndexVarWithConstOffset(idxE, idxName, &fl, off)) {
      auto it = maxOffByView.find(e->receiver->name);
      if (it == maxOffByView.end()) maxOffByView[e->receiver->name] = off;
      else if (off > it->second) it->second = off;
    }
  }
  if (e->kind == "string_view" && e->op == "byte_at" && !e->optional) {
    const HirExpr *rv = e->receiver ? e->receiver.get() : e->left.get();
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : nullptr;
    int64_t off = 0;
    if (rv && rv->kind == "local" && matchIndexVarWithConstOffset(idxE, idxName, &fl, off)) {
      auto it = maxOffByView.find(rv->name);
      if (it == maxOffByView.end()) maxOffByView[rv->name] = off;
      else if (off > it->second) it->second = off;
    }
  }
  collectIndexedViewsExpr(e->left.get(), idxName, fl, maxOffByView);
  collectIndexedViewsExpr(e->right.get(), idxName, fl, maxOffByView);
  collectIndexedViewsExpr(e->cond.get(), idxName, fl, maxOffByView);
  collectIndexedViewsExpr(e->thenExpr.get(), idxName, fl, maxOffByView);
  collectIndexedViewsExpr(e->elseExpr.get(), idxName, fl, maxOffByView);
  collectIndexedViewsExpr(e->receiver.get(), idxName, fl, maxOffByView);
  for (const auto &a : e->args) collectIndexedViewsExpr(a.get(), idxName, fl, maxOffByView);
  for (const auto &p : e->props) collectIndexedViewsExpr(p.value.get(), idxName, fl, maxOffByView);
}

void collectIndexedViewsStmts(const std::vector<HirStmt> &stmts, llvm::StringRef idxName,
                              const FnLowerer &fl, std::map<std::string, int64_t> &maxOffByView);

void collectIndexedViewsStmt(const HirStmt &s, llvm::StringRef idxName, const FnLowerer &fl,
                             std::map<std::string, int64_t> &maxOffByView) {
  collectIndexedViewsExpr(s.expr.get(), idxName, fl, maxOffByView);
  collectIndexedViewsExpr(s.cond.get(), idxName, fl, maxOffByView);
  collectIndexedViewsExpr(s.update.get(), idxName, fl, maxOffByView);
  if (s.init) collectIndexedViewsStmt(*s.init, idxName, fl, maxOffByView);
  collectIndexedViewsStmts(s.body, idxName, fl, maxOffByView);
  collectIndexedViewsStmts(s.thenStmts, idxName, fl, maxOffByView);
  collectIndexedViewsStmts(s.elseStmts, idxName, fl, maxOffByView);
  collectIndexedViewsStmts(s.catchBody, idxName, fl, maxOffByView);
  collectIndexedViewsStmts(s.finallyBody, idxName, fl, maxOffByView);
  for (const auto &sc : s.cases) {
    collectIndexedViewsExpr(sc.test.get(), idxName, fl, maxOffByView);
    collectIndexedViewsStmts(sc.body, idxName, fl, maxOffByView);
  }
}

void collectIndexedViewsStmts(const std::vector<HirStmt> &stmts, llvm::StringRef idxName,
                              const FnLowerer &fl, std::map<std::string, int64_t> &maxOffByView) {
  for (const auto &s : stmts) {
    collectIndexedViewsStmt(s, idxName, fl, maxOffByView);
  }
}

} // namespace

bool isLengthInvariantBorrowViewType(llvm::StringRef ty) {
  if (isUnionType(ty)) return false;
  return isReadSpanType(ty) || isMutSpanType(ty) ||
         isReadScratchSpanType(ty) || isMutScratchSpanType(ty) ||
         isStorageReadBufferType(ty) || isStorageBufferType(ty);
}

bool isVarAssignedOrCapturedInStmts(llvm::StringRef varName, const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) {
    if (stmtWritesOrCapturesVar(s, varName)) return true;
  }
  return false;
}

bool isVarShadowedInStmts(llvm::StringRef varName, const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) {
    if (stmtShadowsVar(s, varName)) return true;
  }
  return false;
}

bool bodyWritesViewIndex(llvm::StringRef viewName, llvm::StringRef indexName,
                         const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) {
    if (stmtWritesViewIdx(s, viewName, indexName)) return true;
  }
  return false;
}

bool tryExtractUnitStrideLoop(const HirStmt &s, const FnLowerer &fl, UnitStrideLoopPlan &out) {
  if (s.kind != "for" || s.freshEnv || !s.init || !s.cond || !s.update) return false;

  const HirStmt &init = *s.init;
  if (init.kind != "var" || init.captured || init.envSlot >= 0 || init.name.empty() || !init.expr) {
    return false;
  }
  if (!isEligibleIndexType(init.type)) return false;
  if (isVarAssignedOrCapturedInStmts(init.name, s.body)) return false;

  int64_t initConst = 0;
  bool hasInitConst = tryExtractConstIntExpr(init.expr.get(), fl, initConst, init.name);
  if (hasInitConst) {
    if (initConst < 0) return false;
    if (init.type == "i32" && initConst > std::numeric_limits<int32_t>::max()) return false;
    if (init.type == "u32" && initConst > 0xFFFFFFFFLL) return false;
  }
  const bool initNonNegStatic =
      (init.type == "u32" || init.type == "usize") || (hasInitConst && initConst >= 0);

  if (!isExactUnitStrideUpdate(s.update.get(), init.name, fl)) return false;

  if (s.cond->kind != "binary" || s.cond->op != "<" || !isLocalNamed(s.cond->left.get(), init.name)) {
    return false;
  }
  const HirExpr *rhs = s.cond->right.get();
  if (!rhs) return false;

  std::map<std::string, IntInterval> initEnv;
  {
    int64_t bc = 0;
    if (hasInitConst && tryExtractConstIntExpr(rhs, fl, bc, init.name) && bc > initConst) {
      initEnv[init.name] = {true, true, initConst, bc - 1};
    } else if (initNonNegStatic) {
      initEnv[init.name] = {true, false, hasInitConst ? initConst : 0, 0};
    }
  }
  std::map<std::string, StaticViewAccessSummary> viewSummaries;
  std::set<const HirExpr *> allProvenStaticIdx;
  analyzeLoopBodyIntervalsStmts(s.body, init.name, fl, initEnv, viewSummaries, allProvenStaticIdx);

  std::map<std::string, int64_t> maxOffByView;
  collectIndexedViewsStmts(s.body, init.name, fl, maxOffByView);
  for (const auto &[vName, off] : maxOffByView) {
    auto &sv = viewSummaries[vName];
    sv.hasLinear = true;
    if (off > sv.maxLinearOff) sv.maxLinearOff = off;
  }
  for (auto &[vName, sv] : viewSummaries) {
    if (sv.hasUnproven) {
      for (const HirExpr *pe : sv.provenExprs) allProvenStaticIdx.erase(pe);
      sv.provenExprs.clear();
      sv.staticReqLen = 0;
      sv.symBaseVar.clear();
      sv.symReqAdd = 0;
    }
  }

  const bool pureNoCall = stmtsArePureNoCallNoResize(s.body) &&
                          !stmtsHaveUnelidedArrayWrite(s.body, init.name, fl, allProvenStaticIdx);

  out = {};
  out.indexVar = init.name;
  out.indexType = init.type;
  out.hasInitConst = hasInitConst;
  out.initConst = initConst;
  out.initNonNegStatic = initNonNegStatic;
  out.pureNoCallNoResize = pureNoCall;

  auto collectCandidateViews = [&](llvm::StringRef excludeVar) {
    std::vector<ConstBoundViewPlan> views;
    for (const auto &[vName, sv] : viewSummaries) {
      if (vName == init.name || vName == excludeVar) continue;
      if ((!sv.hasLinear && sv.staticReqLen <= 0 && sv.symReqAdd <= 0) || (!sv.hasLinear && sv.hasUnproven)) continue;
      if (!sv.symBaseVar.empty() &&
          (isVarShadowedInStmts(sv.symBaseVar, s.body) || isVarAssignedOrCapturedInStmts(sv.symBaseVar, s.body))) {
        continue;
      }
      const auto *vb = fl.lookupBinding(vName);
      if (!vb || vb->bindingId == kInvalidBindingId || vb->isCaptured) continue;
      if (!vb->isConst && isVarAssignedOrCapturedInStmts(vName, s.body)) continue;
      ElidedViewKind vKind = ElidedViewKind::Span;
      bool vWritable = false;
      if (!classifyCpuElidableViewType(vb->type, pureNoCall, fl.mb.prog, vKind, vWritable)) continue;
      if (isVarShadowedInStmts(vName, s.body)) continue;
      if (bodyWritesViewIndex(vName, init.name, s.body) && !vWritable) continue;
      views.push_back({vName, vb->type, vb->bindingId, vKind, sv.maxLinearOff,
                       sv.hasLinear, sv.staticReqLen, sv.symBaseVar, sv.symReqAdd, sv.provenExprs});
    }
    return views;
  };

  auto tryAcceptBoundView = [&](const std::string &vName) -> bool {
    if (vName == init.name) return false;
    const auto *vb = fl.lookupBinding(vName);
    if (!vb || vb->bindingId == kInvalidBindingId || vb->isCaptured) return false;
    if (!vb->isConst && isVarAssignedOrCapturedInStmts(vName, s.body)) return false;
    ElidedViewKind vKind = ElidedViewKind::Span;
    bool vWritable = false;
    if (!classifyCpuElidableViewType(vb->type, pureNoCall, fl.mb.prog, vKind, vWritable)) return false;
    if (isVarShadowedInStmts(vName, s.body)) return false;
    if (bodyWritesViewIndex(vName, init.name, s.body) && !vWritable) return false;
    StaticViewAccessSummary primSv;
    primSv.hasLinear = true;
    if (auto it = viewSummaries.find(vName); it != viewSummaries.end()) primSv = it->second;
    out.boundIsViewLength = true;
    out.boundViewVar = vName;
    out.boundViewType = vb->type;
    out.boundViewBindingId = vb->bindingId;
    out.boundViewKind = vKind;
    out.primaryMaxConstOffset = primSv.maxLinearOff;
    out.primaryHasLinearAccess = primSv.hasLinear;
    out.primaryStaticReqLen = primSv.staticReqLen;
    out.primaryProvenIdxExprs = std::move(primSv.provenExprs);
    out.constBoundViews = collectCandidateViews(vName);
    return true;
  };

  // Case 4a: `i < view.length` (or checked convert thereof).
  std::string viewVar;
  bool needsI32 = false;
  if (tryExtractViewLengthOrChecked(rhs, viewVar, needsI32)) {
    return tryAcceptBoundView(viewVar);
  }

  // Case 4b: `i < n` where `const n = view.length` (or checked convert thereof).
  const HirExpr *boundVarExpr = rhs;
  if (rhs->kind == "convert" && rhs->convKind == "checked" && rhs->left &&
      isEligibleIndexType(rhs->type)) {
    boundVarExpr = rhs->left.get();
  }
  if (boundVarExpr && boundVarExpr->kind == "local" && boundVarExpr->name != init.name) {
    const auto *nb = fl.lookupBinding(boundVarExpr->name);
    if (nb && nb->isConst && !nb->isCaptured && !nb->lengthOfView.empty() &&
        nb->lengthOfViewBindingId != kInvalidBindingId && nb->lengthOfView != init.name) {
      const auto *vb = fl.lookupBinding(nb->lengthOfView);
      if (!vb || vb->bindingId != nb->lengthOfViewBindingId) return false;
      return tryAcceptBoundView(nb->lengthOfView);
    }
  }

  bool dummyEarlyBreak = false;
  std::set<LexicalBindingId> emptyHoisted;
  const bool canPureBatchFuelNoViews =
      fl.mb.useLinuxX64FastIntrinsics() && pureNoCall &&
      stmtsCanBatchFuelInFastB(s.body, init.name, emptyHoisted, allProvenStaticIdx, fl, dummyEarlyBreak);

  // Case 4c: `i < K` where `K` is a compile-time constant `K >= 0`.
  int64_t boundConst = 0;
  if (tryExtractConstIntExpr(rhs, fl, boundConst, init.name) && boundConst >= 0 &&
      (!hasInitConst || boundConst > initConst)) {
    if (init.type == "i32" && boundConst > std::numeric_limits<int32_t>::max()) return false;
    if (init.type == "u32" && boundConst > 0xFFFFFFFFLL) return false;
    out.constBoundViews = collectCandidateViews("");
    if (!out.constBoundViews.empty() || canPureBatchFuelNoViews) {
      out.boundIsConst = true;
      out.boundConst = boundConst;
      return true;
    }
  }

  // Case 4d: `i < end` where `end` is a loop-invariant non-captured local/parameter.
  if (boundVarExpr && boundVarExpr->kind == "local" && boundVarExpr->name != init.name) {
    const auto *bb = fl.lookupBinding(boundVarExpr->name);
    if (bb && bb->bindingId != kInvalidBindingId && bb->isConst && !bb->isCaptured &&
        bb->type == init.type && rhs->kind == "local" && bb->lengthOfView.empty() &&
        !isVarShadowedInStmts(rhs->name, s.body) &&
        !isVarAssignedOrCapturedInStmts(rhs->name, s.body)) {
      out.constBoundViews = collectCandidateViews("");
      if (!out.constBoundViews.empty() || canPureBatchFuelNoViews) {
        out.boundIsLocal = true;
        out.boundLocalVar = rhs->name;
        out.boundLocalBindingId = bb->bindingId;
        return true;
      }
    }
  }

  return false;
}

void FnLowerer::recordLocalBinding(const std::string &name, const std::string &type,
                                   bool isConst, bool isCaptured, const HirExpr *initExpr) {
  if (bindingScopes.empty() || name.empty()) return;
  LocalBindingInfo info;
  info.bindingId = nextBindingId++;
  info.type = type;
  info.isConst = isConst;
  info.isCaptured = isCaptured;
  if (isConst && !isCaptured && initExpr) {
    std::string viewName;
    bool needsI32 = false;
    if (tryExtractViewLengthOrChecked(initExpr, viewName, needsI32)) {
      const auto *vb = lookupBinding(viewName);
      if (vb && vb->bindingId != kInvalidBindingId && vb->isConst && !vb->isCaptured &&
          (isLengthInvariantBorrowViewType(vb->type) || isStrictPackedScalarArrayType(vb->type) || isStrictPackedRefArrayType(vb->type, mb.prog))) {
        info.lengthOfView = viewName;
        info.lengthOfViewBindingId = vb->bindingId;
        info.lengthNeedsI32Check = needsI32;
      }
    }
    int64_t cv = 0;
    if (tryExtractConstIntExpr(initExpr, *this, cv, name)) {
      info.hasConstInt = true;
      info.constIntVal = cv;
      if (cv >= 0 && cv <= kMaxElidedConstOffset) {
        info.hasInterval = true;
        info.intervalLo = cv;
        info.intervalHi = cv;
      }
    } else {
      std::map<std::string, IntInterval> emptyEnv;
      IntInterval iv = evalExprInterval(initExpr, emptyEnv, *this, name);
      if (iv.isBoundedNonNeg()) {
        info.hasInterval = true;
        info.intervalLo = iv.lo;
        info.intervalHi = iv.hi;
      }
    }
  }
  bindingScopes.back()[name] = std::move(info);
}

bool FnLowerer::canStaticallyElideShiftCheck(const HirExpr *rhsExpr, int32_t shiftWidth) const {
  if (!rhsExpr || shiftWidth <= 0) return false;
  int64_t cv = -1;
  if (tryExtractConstIntExpr(rhsExpr, *this, cv) && cv >= 0 && cv < shiftWidth) {
    return true;
  }
  std::map<std::string, IntInterval> emptyEnv;
  IntInterval iv = evalExprInterval(rhsExpr, emptyEnv, *this, {});
  return iv.isBoundedNonNeg() && iv.lo >= 0 && iv.hi < shiftWidth;
}

const LocalBindingInfo *FnLowerer::lookupBinding(const std::string &name) const {
  for (auto it = bindingScopes.rbegin(); it != bindingScopes.rend(); ++it) {
    auto f = it->find(name);
    if (f != it->end()) return &f->second;
  }
  return nullptr;
}

const ElidedViewCtx *FnLowerer::findElidedViewAccess(const HirExpr *recvExpr,
                                                     const HirExpr *idxExpr,
                                                     int64_t &constOffsetOut) const {
  if (!recvExpr || !idxExpr || recvExpr->kind != "local" || elidedViewStack.empty()) {
    return nullptr;
  }
  const auto *vb = lookupBinding(recvExpr->name);
  if (!vb || vb->bindingId == kInvalidBindingId) return nullptr;
  for (auto it = elidedViewStack.rbegin(); it != elidedViewStack.rend(); ++it) {
    if (it->viewBindingId != vb->bindingId) continue;
    const auto *ib = lookupBinding(it->indexVar);
    if (!ib || ib->bindingId != it->indexBindingId) continue;
    int64_t off = 0;
    if (it->hasLinearAccess &&
        matchIndexVarWithConstOffset(idxExpr, it->indexVar, this, off) &&
        off >= 0 && off <= it->maxConstOffset) {
      constOffsetOut = off;
      return &(*it);
    }
    if (it->provenIdxExprs.count(idxExpr)) {
      constOffsetOut = -1;
      return &(*it);
    }
  }
  return nullptr;
}

mlir::Value FnLowerer::emitElidedIndexI32(const ElidedViewCtx &ctx, int64_t constOff) {
  const auto *iSlot = lookupLocal(ctx.indexVar);
  mlir::Value i32v = mb.payToI32(loadSlot(*iSlot).pay);
  if (constOff > 0) {
    i32v = mlir::arith::AddIOp::create(mb.b, loc(), i32v, mb.cI32(static_cast<int32_t>(constOff)));
  }
  return i32v;
}

BoxedVal FnLowerer::emitElidedSpanGet(const ElidedViewCtx &ctx, mlir::Value idx32,
                                      llvm::StringRef elemTy) {
  std::string effTy = !ctx.elemType.empty() ? ctx.elemType : elemTy.trim().str();
  if (ctx.hoistedDataPtr) {
    mlir::Value idx64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, idx32);
    if (ctx.kind == ElidedViewKind::PackedArray &&
        ctx.kindCode == static_cast<int32_t>(kPackedRefArrayKind)) {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.ptrTy, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      auto childPtr = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, ep);
      auto pay64 = mb.ptrToPay(childPtr);
      auto nonNull = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, pay64, mb.cI64(0));
      auto tag16 = mlir::arith::SelectOp::create(mb.b, loc(), nonNull, mb.cI16(TAG_REF), mb.cI16(TAG_NULL));
      return {tag16, pay64};
    }
    llvm::StringRef t = llvm::StringRef(effTy).trim();
    if (t == "f32") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.f32Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      mlir::Value fv = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.f32Ty, ep);
      if (!mb.currentFnFastMath && ctx.nonEscapingFpBuffer) {
        auto isNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, fv, fv);
        auto qnanF = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f32Ty, mb.cI32(static_cast<int32_t>(0x7fc00000U)));
        fv = mlir::arith::SelectOp::create(mb.b, loc(), isNan, qnanF, fv);
      }
      auto b32 = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i32Ty, fv);
      return {mb.cI16(TAG_F32), mb.i32ToPay(b32)};
    }
    if (t == "f64" || t == "number") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.f64Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      mlir::Value dv = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.f64Ty, ep);
      if (!mb.currentFnFastMath && ctx.nonEscapingFpBuffer) {
        auto isNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, dv, dv);
        auto qnanD = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty,
                                                    mb.cI64(static_cast<int64_t>(0x7ff8000000000000ULL)));
        dv = mlir::arith::SelectOp::create(mb.b, loc(), isNan, qnanD, dv);
      }
      auto b64 = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, dv);
      return {mb.cI16(TAG_F64), b64};
    }
    if (t == "i32" || t == "u32") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      auto v32 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, ep);
      return {mb.cI16(t == "u32" ? TAG_U32 : TAG_I32), mb.i32ToPay(v32)};
    }
    if (t == "i64" || t == "isize" || t == "u64" || t == "usize") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i64Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      auto v64 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, ep);
      return {mb.cI16((t == "u64" || t == "usize") ? TAG_U64 : TAG_I64), v64};
    }
    if (t == "u8" || t == "i8" || t == "bool" || t == "boolean") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i8Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      auto v8 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i8Ty, ep);
      if (t == "bool" || t == "boolean") {
        auto b1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, v8, mb.cI8(0));
        return {mb.cI16(TAG_BOOL), mb.boolToPay(b1)};
      }
      if (t == "i8") {
        auto s32 = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i32Ty, v8);
        return {mb.cI16(TAG_I32), mb.i32ToPay(s32)};
      }
      return {mb.cI16(TAG_U32), mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, v8)};
    }
    if (t == "u16" || t == "i16") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i16Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      auto v16 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i16Ty, ep);
      if (t == "i16") {
        auto s32 = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i32Ty, v16);
        return {mb.cI16(TAG_I32), mb.i32ToPay(s32)};
      }
      return {mb.cI16(TAG_U32), mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, v16)};
    }
  }

  const auto *vSlot = lookupLocal(ctx.viewVar);
  BoxedVal spVal = loadSlot(*vSlot);
  if (ctx.kind == ElidedViewKind::StringView) {
    auto bval = mb.callRet("tsfg_rt_string_view_byte_at", mb.i32Ty,
                           {engArg, mb.payToPtr(spVal.pay), idx32});
    emitCheckTrapOnly();
    return {mb.cI16(TAG_U32), mb.i32ToPay(bval)};
  }
  if (ctx.kind == ElidedViewKind::ScratchSpan) {
    if (mb.useLinuxX64FastIntrinsics() && ctx.kindCode >= 0) {
      auto pay64 = mb.callRet("__tsfg_rt_scratch_get_typed", mb.i64Ty,
                              {engArg, spVal.pay, idx32, mb.cI32(ctx.kindCode)});
      return {mb.cI16(defaultTagForType(effTy)), pay64};
    }
    mb.callVoid("tsfg_rt_scratch_span_get_h", {engArg, spVal.pay, idx32, tmpValBuf});
    return mb.loadTsfgVal(tmpValBuf);
  }
  if (ctx.kind == ElidedViewKind::PackedArray) {
    mlir::Value arrPtr = mb.payToPtr(spVal.pay);
    if (mb.useLinuxX64FastIntrinsics() && ctx.kindCode >= 1) {
      auto pair = mb.callRet("__tsfg_rt_packed_arr_get", mb.sysvPairTy,
                             {engArg, arrPtr, idx32, mb.cI32(ctx.kindCode)});
      return mb.unpackSysvTsfgVal(pair);
    }
    if (mb.useSret) {
      mb.callVoid("tsfg_rt_array_get", {tmpValBuf, engArg, arrPtr, idx32});
      return mb.loadTsfgVal(tmpValBuf);
    }
    auto pair = mb.callRet("tsfg_rt_array_get", mb.sysvPairTy, {engArg, arrPtr, idx32});
    return mb.unpackSysvTsfgVal(pair);
  }
  mlir::Value spPtr = mb.payToPtr(spVal.pay);
  if (mb.useSret) {
    mb.callVoid("tsfg_rt_span_get_unchecked", {tmpValBuf, engArg, spPtr, idx32});
    return mb.loadTsfgVal(tmpValBuf);
  }
  auto pair = mb.callRet("tsfg_rt_span_get_unchecked", mb.sysvPairTy, {engArg, spPtr, idx32});
  return mb.unpackSysvTsfgVal(pair);
}

void FnLowerer::emitElidedSpanSet(const ElidedViewCtx &ctx, mlir::Value idx32, BoxedVal v,
                                  llvm::StringRef elemTy) {
  std::string effTy = !ctx.elemType.empty() ? ctx.elemType : elemTy.trim().str();
  if (ctx.hoistedDataPtr) {
    mlir::Value idx64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, idx32);
    llvm::StringRef t = llvm::StringRef(effTy).trim();
    if (t == "f32") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.f32Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      mlir::Value fv = mb.payToF32(v.pay, "f32");
      if (mb.currentFnFastMath || ctx.nonEscapingFpBuffer) {
        mlir::LLVM::StoreOp::create(mb.b, loc(), fv, ep);
        return;
      }
      auto isNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, fv, fv);
      auto qnanF = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f32Ty, mb.cI32(static_cast<int32_t>(0x7fc00000U)));
      auto cleanF = mlir::arith::SelectOp::create(mb.b, loc(), isNan, qnanF, fv);
      mlir::LLVM::StoreOp::create(mb.b, loc(), cleanF, ep);
      return;
    }
    if (t == "f64" || t == "number") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.f64Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      mlir::Value dv = mb.payToF64(v.pay, "f64");
      if (mb.currentFnFastMath || ctx.nonEscapingFpBuffer) {
        mlir::LLVM::StoreOp::create(mb.b, loc(), dv, ep);
        return;
      }
      auto isNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, dv, dv);
      auto qnanD = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty,
                                                  mb.cI64(static_cast<int64_t>(0x7ff8000000000000ULL)));
      auto cleanD = mlir::arith::SelectOp::create(mb.b, loc(), isNan, qnanD, dv);
      mlir::LLVM::StoreOp::create(mb.b, loc(), cleanD, ep);
      return;
    }
    if (t == "i32" || t == "u32") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.payToI32(v.pay), ep);
      return;
    }
    if (t == "i64" || t == "isize" || t == "u64" || t == "usize") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i64Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      mlir::LLVM::StoreOp::create(mb.b, loc(), v.pay, ep);
      return;
    }
    if (t == "u8" || t == "i8" || t == "bool" || t == "boolean") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i8Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      mlir::Value out8 = (t == "bool" || t == "boolean")
                             ? mlir::arith::ExtUIOp::create(
                                   mb.b, loc(), mb.i8Ty,
                                   mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne,
                                                               v.pay, mb.cI64(0)))
                                   .getResult()
                             : mlir::arith::TruncIOp::create(mb.b, loc(), mb.i8Ty, v.pay).getResult();
      mlir::LLVM::StoreOp::create(mb.b, loc(), out8, ep);
      return;
    }
    if (t == "u16" || t == "i16") {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i16Ty, ctx.hoistedDataPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
      mlir::LLVM::StoreOp::create(mb.b, loc(),
                                  mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, v.pay), ep);
      return;
    }
  }

  const auto *vSlot = lookupLocal(ctx.viewVar);
  BoxedVal spVal = loadSlot(*vSlot);
  if (ctx.kind == ElidedViewKind::ScratchSpan) {
    if (mb.useLinuxX64FastIntrinsics() && ctx.kindCode >= 0) {
      mb.callVoid("__tsfg_rt_scratch_set_typed",
                  {engArg, spVal.pay, idx32, mb.cI32(ctx.kindCode), v.tag, v.pay});
      return;
    }
    mb.storeTsfgVal(tmpValBuf, v);
    mb.callVoid("tsfg_rt_scratch_span_set_h", {engArg, spVal.pay, idx32, tmpValBuf});
    return;
  }
  if (ctx.kind == ElidedViewKind::PackedArray) {
    mlir::Value arrPtr = mb.payToPtr(spVal.pay);
    if (mb.useLinuxX64FastIntrinsics() && ctx.kindCode >= 1) {
      auto [lo, hi] = mb.packSysvTsfgVal(v);
      mb.callVoid("__tsfg_rt_packed_arr_set",
                  {engArg, arrPtr, idx32, mb.cI32(ctx.kindCode), lo, hi});
      return;
    }
    if (mb.useSret) {
      mb.storeTsfgVal(tmpValBuf, v);
      mb.callVoid("tsfg_rt_array_set", {engArg, arrPtr, idx32, tmpValBuf});
    } else {
      auto [lo, hi] = mb.packSysvTsfgVal(v);
      mb.callVoid("tsfg_rt_array_set", {engArg, arrPtr, idx32, lo, hi});
    }
    return;
  }
  mlir::Value spPtr = mb.payToPtr(spVal.pay);
  if (mb.useSret) {
    mb.storeTsfgVal(tmpValBuf, v);
    mb.callVoid("tsfg_rt_span_set_unchecked", {engArg, spPtr, idx32, tmpValBuf});
  } else {
    auto [lo, hi] = mb.packSysvTsfgVal(v);
    mb.callVoid("tsfg_rt_span_set_unchecked", {engArg, spPtr, idx32, lo, hi});
  }
  if (!isPureScalarElemType(effTy)) {
    emitCheckTrapOrExc();
  }
}

bool FnLowerer::tryLowerUnitStrideForLoop(const HirStmt &s, std::vector<std::string> loopLabels) {
  UnitStrideLoopPlan plan;
  if (!tryExtractUnitStrideLoop(s, *this, plan)) return false;

  pushScope();
  lowerStmt(*s.init);
  if (isTerminated()) {
    popScope();
    return true;
  }
  const LocalSlot *iSlotPtr = lookupLocal(plan.indexVar);
  const LocalBindingInfo *iBinding = lookupBinding(plan.indexVar);
  if (!iSlotPtr || !iBinding || iBinding->bindingId == kInvalidBindingId) {
    popScope();
    return false;
  }
  LocalSlot iSlot = *iSlotPtr;
  LexicalBindingId indexBindingId = iBinding->bindingId;

  auto emitLoopBodyWithCond = [&](auto &&emitCond, const std::vector<ElidedViewCtx> &ctxs,
                                  bool skipFuelAndDbgInBody) {
    auto *hdrB = createBlock();
    auto *bodyB = createBlock();
    auto *stepB = createBlock();
    auto *exitLoopB = createBlock();
    if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

    mb.b.setInsertionPointToStart(hdrB);
    if (!skipFuelAndDbgInBody) emitFuelCheck(2);
    mlir::Value condI1 = emitCond();
    if (!isTerminated()) mlir::cf::CondBranchOp::create(mb.b, loc(), condI1, bodyB, exitLoopB);

    size_t prevElidedSize = elidedViewStack.size();
    for (const auto &c : ctxs) elidedViewStack.push_back(c);
    loopStack.push_back({loopLabels, stepB, exitLoopB, tryStack.size(), spanScopes.size()});

    bool prevSuppressDbg = suppressDebugLocStores;
    if (skipFuelAndDbgInBody) suppressDebugLocStores = true;

    mb.b.setInsertionPointToStart(bodyB);
    pushScope();
    lowerStmts(s.body);
    popScope();
    if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), stepB);

    loopStack.pop_back();
    elidedViewStack.resize(prevElidedSize);

    mb.b.setInsertionPointToStart(stepB);
    lowerExpr(s.update.get());
    if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

    suppressDebugLocStores = prevSuppressDbg;
    mb.b.setInsertionPointToStart(exitLoopB);
  };

  auto emitInitNonNegI1 = [&]() -> mlir::Value {
    if (plan.initNonNegStatic) return mb.cI1(true);
    mlir::Value init32 = mb.payToI32(loadSlot(iSlot).pay);
    return mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge,
                                       init32, mb.cI32(0));
  };

  auto emitInitLtBoundI1 = [&](mlir::Value boundPay) -> mlir::Value {
    mlir::Value initPay = loadSlot(iSlot).pay;
    if (plan.indexType == "usize") {
      return mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult,
                                         initPay, boundPay);
    }
    mlir::Value init32 = mb.payToI32(initPay);
    mlir::Value bound32 = mb.payToI32(boundPay);
    auto pred = (plan.indexType == "i32") ? mlir::arith::CmpIPredicate::slt
                                          : mlir::arith::CmpIPredicate::ult;
    return mlir::arith::CmpIOp::create(mb.b, loc(), pred, init32, bound32);
  };

  auto emitReadViewLen32 = [&](const LocalSlot &vSlot, ElidedViewKind kind,
                               LexicalBindingId viewBid = kInvalidBindingId) -> mlir::Value {
    if (kind == ElidedViewKind::ScratchSpan && viewBid != kInvalidBindingId) {
      auto csIt = activeScratchSpanPtrs.find(viewBid);
      if (csIt != activeScratchSpanPtrs.end() && csIt->second.provenValidNonNull) {
        return csIt->second.len32;
      }
    }
    BoxedVal vv = loadSlot(vSlot);
    if (kind == ElidedViewKind::ScratchSpan) {
      mlir::Value len32 = mb.callRet("tsfg_rt_scratch_span_len_h", mb.i32Ty, {engArg, vv.pay});
      emitCheckTrapOnly();
      return len32;
    }
    if (kind == ElidedViewKind::StringView) {
      mlir::Value len32 = mb.callRet("tsfg_rt_string_view_byte_len", mb.i32Ty, {engArg, mb.payToPtr(vv.pay)});
      emitCheckTrapOnly();
      return len32;
    }
    if (kind == ElidedViewKind::PackedArray) {
      return mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(vv.pay)});
    }
    mlir::Value len32 = mb.callRet("tsfg_rt_span_len", mb.i32Ty, {engArg, mb.payToPtr(vv.pay)});
    emitCheckTrapOrExc();
    return len32;
  };

  // Resolve boundPay & build candidate ElidedViewCtx list!
  mlir::Value boundPay;
  mlir::Value boundLen32;
  std::vector<ElidedViewCtx> allCtxs;

  if (plan.boundIsViewLength) {
    const LocalSlot *viewSlot = lookupLocal(plan.boundViewVar);
    if (!viewSlot) {
      popScope();
      return false;
    }
    boundLen32 = emitReadViewLen32(*viewSlot, plan.boundViewKind, plan.boundViewBindingId);
    if (isTerminated()) {
      popScope();
      return true;
    }
    if (plan.indexType == "i32") {
      auto tooBig = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ugt,
                                                boundLen32, mb.cI32(2147483647));
      auto *trapB = createBlock();
      auto *okB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), tooBig, trapB, okB);
      mb.b.setInsertionPointToStart(trapB);
      emitSetTrap(RT_TRAP_NARROW);
      mb.b.setInsertionPointToStart(okB);
    }
    boundPay = mb.i32ToPay(boundLen32);

    ElidedViewCtx primaryCtx;
    primaryCtx.viewVar = plan.boundViewVar;
    primaryCtx.viewBindingId = plan.boundViewBindingId;
    primaryCtx.viewType = plan.boundViewType;
    primaryCtx.elemType = unwrapViewElemType(plan.boundViewType);
    primaryCtx.indexVar = plan.indexVar;
    primaryCtx.indexBindingId = indexBindingId;
    primaryCtx.kind = plan.boundViewKind;
    primaryCtx.kindCode = resolveViewKindCode(plan.boundViewKind, primaryCtx.elemType, mb.prog);
    primaryCtx.maxConstOffset = plan.primaryMaxConstOffset;
    primaryCtx.hasLinearAccess = plan.primaryHasLinearAccess;
    primaryCtx.staticReqLen = plan.primaryStaticReqLen;
    primaryCtx.provenIdxExprs = plan.primaryProvenIdxExprs;
    primaryCtx.isWritable = (plan.boundViewKind == ElidedViewKind::PackedArray && primaryCtx.kindCode != static_cast<int32_t>(kPackedRefArrayKind)) ||
                            isMutSpanType(plan.boundViewType) ||
                            isMutScratchSpanType(plan.boundViewType);
    primaryCtx.isWrittenInBody = bodyWritesViewIndex(plan.boundViewVar, plan.indexVar, s.body);
    allCtxs.push_back(std::move(primaryCtx));
  } else if (plan.boundIsConst) {
    boundPay = mb.cI64(plan.boundConst);
  } else {
    const LocalSlot *bSlot = lookupLocal(plan.boundLocalVar);
    if (!bSlot) {
      popScope();
      return false;
    }
    boundPay = loadSlot(*bSlot).pay;
  }

  for (const auto &cv : plan.constBoundViews) {
    if (!lookupLocal(cv.viewVar)) continue;
    ElidedViewCtx ctx;
    ctx.viewVar = cv.viewVar;
    ctx.viewBindingId = cv.viewBindingId;
    ctx.viewType = cv.viewType;
    ctx.elemType = unwrapViewElemType(cv.viewType);
    ctx.indexVar = plan.indexVar;
    ctx.indexBindingId = indexBindingId;
    ctx.kind = cv.kind;
    ctx.kindCode = resolveViewKindCode(cv.kind, ctx.elemType, mb.prog);
    ctx.maxConstOffset = cv.maxConstOffset;
    ctx.hasLinearAccess = cv.hasLinearAccess;
    ctx.staticReqLen = cv.staticReqLen;
    ctx.symBaseVar = cv.symBaseVar;
    ctx.symReqAdd = cv.symReqAdd;
    ctx.provenIdxExprs = cv.provenIdxExprs;
    ctx.isWritable = (cv.kind == ElidedViewKind::PackedArray && ctx.kindCode != static_cast<int32_t>(kPackedRefArrayKind)) ||
                     isMutSpanType(cv.viewType) ||
                     isMutScratchSpanType(cv.viewType);
    ctx.isWrittenInBody = bodyWritesViewIndex(cv.viewVar, plan.indexVar, s.body);
    allCtxs.push_back(std::move(ctx));
  }

  std::set<const HirExpr *> unionProvenIdx = plan.primaryProvenIdxExprs;
  for (const auto &c : allCtxs) {
    unionProvenIdx.insert(c.provenIdxExprs.begin(), c.provenIdxExprs.end());
  }
  {
    // Include loop-body proven intervals even for pure loops with zero views!
    std::map<std::string, IntInterval> tmpEnv;
    if (plan.hasInitConst && plan.boundIsConst && plan.boundConst > plan.initConst) {
      tmpEnv[plan.indexVar] = {true, true, plan.initConst, plan.boundConst - 1};
    } else if (plan.initNonNegStatic) {
      tmpEnv[plan.indexVar] = {true, false, plan.hasInitConst ? plan.initConst : 0, 0};
    }
    std::map<std::string, StaticViewAccessSummary> tmpViews;
    analyzeLoopBodyIntervalsStmts(s.body, plan.indexVar, *this, tmpEnv, tmpViews, unionProvenIdx);
  }
  if (allCtxs.empty()) {
    bool dummyBrk = false;
    std::set<LexicalBindingId> emptyH;
    if (!(mb.useLinuxX64FastIntrinsics() && plan.pureNoCallNoResize &&
          stmtsCanBatchFuelInFastB(s.body, plan.indexVar, emptyH, unionProvenIdx, *this, dummyBrk))) {
      popScope();
      return false;
    }
  }
  const bool canHoistRawPtrsEarly = mb.useLinuxX64FastIntrinsics() && plan.pureNoCallNoResize;
  const bool canHoistScratchPtrs =
      mb.useLinuxX64FastIntrinsics() &&
      (plan.pureNoCallNoResize ||
       (!mb.opts.useHotCalls && !fn.id.empty() && stmtsArePureNoCallNoResize(fn.body, fn.id)));
  if (!canHoistRawPtrsEarly) {
    bool anyBeneficial = false;
    for (const auto &c : allCtxs) {
      if (c.kind == ElidedViewKind::Span ||
          (c.kind == ElidedViewKind::ScratchSpan && canHoistScratchPtrs &&
           scalarElemByteWidth(c.elemType) > 0 && c.kindCode >= 0)) {
        anyBeneficial = true;
        break;
      }
    }
    if (!anyBeneficial) {
      popScope();
      return false;
    }
  }

  mlir::Value initNonNeg = emitInitNonNegI1();
  mlir::Value hasTrip = emitInitLtBoundI1(boundPay);
  mlir::Value enterCheck = mlir::arith::AndIOp::create(mb.b, loc(), initNonNeg, hasTrip);

  mlir::Value initPay0 = loadSlot(iSlot).pay;
  mlir::Value initU64 = (plan.indexType == "usize") ? initPay0 : mb.i32ToPay(mb.payToI32(initPay0));
  mlir::Value boundU64 = (plan.indexType == "usize") ? boundPay : mb.i32ToPay(mb.payToI32(boundPay));

  auto *checkB = createBlock();
  auto *fastB = createBlock();
  auto *slowB = createBlock();
  auto *doneB = createBlock();
  mlir::cf::CondBranchOp::create(mb.b, loc(), enterCheck, checkB, slowB);

  mb.b.setInsertionPointToStart(checkB);

  // Helper to emit a short-circuit boolean guard in `checkB` branching to `slowB` on failure.
  auto requireGuardOrSlow = [&](mlir::Value condI1) {
    auto *nextGuardB = createBlock();
    mlir::cf::CondBranchOp::create(mb.b, loc(), condI1, nextGuardB, slowB);
    mb.b.setInsertionPointToStart(nextGuardB);
  };

  auto gepI8Const = [&](mlir::Value basePtr, int64_t byteOff) -> mlir::Value {
    if (byteOff == 0) return basePtr;
    return mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i8Ty, basePtr,
                                     llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(byteOff)});
  };
  auto loadHdrPtr = [&](int64_t hdrOff) -> mlir::Value {
    return mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, gepI8Const(engArg, hdrOff));
  };

  const bool canHoistRawPtrs = canHoistRawPtrsEarly;
  bool anyUncachedHoistCand = false;
  if (canHoistRawPtrs || canHoistScratchPtrs) {
    for (const auto &c : allCtxs) {
      if (c.kind == ElidedViewKind::ScratchSpan) {
        auto csIt = activeScratchSpanPtrs.find(c.viewBindingId);
        if (csIt != activeScratchSpanPtrs.end() && csIt->second.elemKind == c.kindCode) {
          continue;
        }
      }
      anyUncachedHoistCand = true;
      break;
    }
  }
  if ((canHoistRawPtrs || canHoistScratchPtrs) && anyUncachedHoistCand) {
    mlir::Value tc = mb.callRet("tsfg_rt_get_trap", mb.i32Ty, {engArg});
    requireGuardOrSlow(mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, tc, mb.cI32(0)));
  }

  std::map<std::string, mlir::Value> checkedSymBaseU64;
  auto computeCtxReqLenU64 = [&](const ElidedViewCtx &c) -> mlir::Value {
    mlir::Value res = c.hasLinearAccess
                          ? ((c.maxConstOffset > 0)
                                 ? mlir::arith::AddIOp::create(mb.b, loc(), boundU64, mb.cI64(c.maxConstOffset)).getResult()
                                 : boundU64)
                          : mb.cI64(0);
    if (c.staticReqLen > 0) {
      mlir::Value st = mb.cI64(c.staticReqLen);
      if (!c.hasLinearAccess) {
        res = st;
      } else {
        auto gt = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ugt, st, res);
        res = mlir::arith::SelectOp::create(mb.b, loc(), gt, st, res).getResult();
      }
    }
    if (!c.symBaseVar.empty() && c.symReqAdd > 0) {
      mlir::Value baseU64;
      auto it = checkedSymBaseU64.find(c.symBaseVar);
      if (it != checkedSymBaseU64.end()) {
        baseU64 = it->second;
      } else {
        const LocalSlot *bs = lookupLocal(c.symBaseVar);
        if (!bs) {
          requireGuardOrSlow(mb.cI1(false));
          baseU64 = mb.cI64(0);
        } else {
          BoxedVal bv = loadSlot(*bs);
          mlir::Value bTagOk = mlir::arith::OrIOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_I32)),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U32)));
          mlir::Value b32 = mb.payToI32(bv.pay);
          mlir::Value bRangeOk = mlir::arith::CmpIOp::create(
              mb.b, loc(), mlir::arith::CmpIPredicate::ult, b32, mb.cI32(1073741824));
          requireGuardOrSlow(mlir::arith::AndIOp::create(mb.b, loc(), bTagOk, bRangeOk));
          baseU64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, b32);
        }
        checkedSymBaseU64[c.symBaseVar] = baseU64;
      }
      mlir::Value symReq = mlir::arith::AddIOp::create(mb.b, loc(), baseU64, mb.cI64(c.symReqAdd));
      auto gtS = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ugt, symReq, res);
      res = mlir::arith::SelectOp::create(mb.b, loc(), gtS, symReq, res).getResult();
    }
    return res;
  };

  std::set<LexicalBindingId> hoistedBindingIds;
  for (size_t idx = 0; idx < allCtxs.size(); ++idx) {
    auto &ctx = allCtxs[idx];
    const LocalSlot *vSlot = lookupLocal(ctx.viewVar);
    if (!vSlot) continue;
    mlir::Value reqLenU64 = computeCtxReqLenU64(ctx);
    uint32_t elemBytes = scalarElemByteWidth(ctx.elemType);
    const bool isHoistablePackedRef =
        (ctx.kind == ElidedViewKind::PackedArray &&
         ctx.kindCode == static_cast<int32_t>(kPackedRefArrayKind) &&
         !ctx.isWrittenInBody && canHoistRawPtrs);

    if (isHoistablePackedRef ||
        (elemBytes > 0 &&
         ((ctx.kind == ElidedViewKind::ScratchSpan && canHoistScratchPtrs && ctx.kindCode >= 0) ||
          (ctx.kind != ElidedViewKind::ScratchSpan && canHoistRawPtrs && ctx.kindCode >= 1)))) {
      if (ctx.kind == ElidedViewKind::ScratchSpan) {
        auto csIt = activeScratchSpanPtrs.find(ctx.viewBindingId);
        if (csIt != activeScratchSpanPtrs.end() && csIt->second.elemKind == ctx.kindCode) {
          const auto &cs = csIt->second;
          if (ctx.isWrittenInBody && !cs.isWritable) {
            requireGuardOrSlow(mb.cI1(false));
          } else {
            mlir::Value lenOk = mlir::arith::CmpIOp::create(
                mb.b, loc(), mlir::arith::CmpIPredicate::ule, reqLenU64, mb.i32ToPay(cs.len32));
            if (!cs.provenValidNonNull) {
              mlir::Value ptrOk = mlir::arith::CmpIOp::create(
                  mb.b, loc(), mlir::arith::CmpIPredicate::ne, mb.ptrToPay(cs.dataPtr), mb.cI64(0));
              lenOk = mlir::arith::AndIOp::create(mb.b, loc(), ptrOk, lenOk);
            }
            requireGuardOrSlow(lenOk);
            ctx.hoistedDataPtr = cs.dataPtr;
            ctx.nonEscapingFpBuffer = cs.nonEscapingFpBuffer;
            ctx.existingNoAliasDomId = cs.noAliasDomId;
            ctx.existingNoAliasSlotSeq = cs.noAliasSlotSeq;
            hoistedBindingIds.insert(ctx.viewBindingId);
          }
          continue;
        }
      }
      BoxedVal vv = loadSlot(*vSlot);
      if (ctx.kind == ElidedViewKind::ScratchSpan) {
        mlir::Value spanH = vv.pay;
        mlir::Value slotIdx32 = mb.payToI32(spanH);
        mlir::Value gen32 = mb.payToI32(mlir::arith::ShRUIOp::create(mb.b, loc(), spanH, mb.cI64(32)));
        mlir::Value slotCnt32 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, loadHdrPtr(56));
        mlir::Value ok0 = mlir::arith::AndIOp::create(
            mb.b, loc(),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, gen32, mb.cI32(0)),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, slotIdx32, slotCnt32));
        requireGuardOrSlow(ok0);

        mlir::Value slotsBase = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, loadHdrPtr(48));
        mlir::Value metaOff = mlir::arith::MulIOp::create(mb.b, loc(), mb.i32ToPay(slotIdx32), mb.cI64(24));
        mlir::Value metaPtr = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i8Ty, slotsBase,
                                                        llvm::ArrayRef<mlir::LLVM::GEPArg>{metaOff});
        mlir::Value mGen = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, metaPtr);
        mlir::Value mOff64 = mb.i32ToPay(mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, gepI8Const(metaPtr, 8)));
        mlir::Value mBlen64 = mb.i32ToPay(mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, gepI8Const(metaPtr, 12)));
        mlir::Value mLen64 = mb.i32ToPay(mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, gepI8Const(metaPtr, 16)));
        mlir::Value mKind8 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i8Ty, gepI8Const(metaPtr, 20));
        mlir::Value mMut8 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i8Ty, gepI8Const(metaPtr, 21));
        mlir::Value bufLen64 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, loadHdrPtr(40));

        mlir::Value ok1 = mlir::arith::AndIOp::create(
            mb.b, loc(),
            mlir::arith::AndIOp::create(
                mb.b, loc(),
                mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, mGen, mb.cI64(0)),
                mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, mb.payToI32(mGen), gen32)),
            mlir::arith::AndIOp::create(
                mb.b, loc(),
                mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, mKind8, mb.cI8(ctx.kindCode)),
                mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, reqLenU64, mLen64)));
        mlir::Value reqBytes = mlir::arith::MulIOp::create(mb.b, loc(), reqLenU64, mb.cI64(elemBytes));
        mlir::Value ok2 = mlir::arith::AndIOp::create(
            mb.b, loc(),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, reqBytes, mBlen64),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule,
                                        mlir::arith::AddIOp::create(mb.b, loc(), mOff64, mBlen64), bufLen64));
        mlir::Value okAll = mlir::arith::AndIOp::create(mb.b, loc(), ok1, ok2);
        if (ctx.isWrittenInBody) {
          okAll = mlir::arith::AndIOp::create(
              mb.b, loc(), okAll,
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, mMut8, mb.cI8(0)));
        }
        requireGuardOrSlow(okAll);

        mlir::Value bufBase = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, loadHdrPtr(32));
        ctx.hoistedDataPtr = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i8Ty, bufBase,
                                                       llvm::ArrayRef<mlir::LLVM::GEPArg>{mOff64});
        hoistedBindingIds.insert(ctx.viewBindingId);
        continue;
      }

      if (ctx.kind == ElidedViewKind::StringView) {
        mlir::Value strPtr = mb.payToPtr(vv.pay);
        requireGuardOrSlow(mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, vv.pay, mb.cI64(0)));
        mlir::Value objKind = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i8Ty, gepI8Const(strPtr, 104));
        mlir::Value blen64 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, gepI8Const(strPtr, 56));
        requireGuardOrSlow(mlir::arith::AndIOp::create(
            mb.b, loc(),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, objKind, mb.cI8(3)),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, reqLenU64, blen64)));
        ctx.hoistedDataPtr = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, gepI8Const(strPtr, 48));
        hoistedBindingIds.insert(ctx.viewBindingId);
        continue;
      }

      if (ctx.kind == ElidedViewKind::PackedArray) {
        mlir::Value arrPtr = mb.payToPtr(vv.pay);
        requireGuardOrSlow(mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, vv.pay, mb.cI64(0)));
        mlir::Value objKind = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i8Ty, gepI8Const(arrPtr, 104));
        mlir::Value aux64 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, gepI8Const(arrPtr, 64));
        mlir::Value alen64 = mb.i32ToPay(mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, gepI8Const(arrPtr, 96)));
        if (ctx.kindCode == static_cast<int32_t>(kPackedRefArrayKind)) {
          mlir::Value elen64 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, gepI8Const(arrPtr, 40));
          mlir::Value okArr = mlir::arith::AndIOp::create(
              mb.b, loc(),
              mlir::arith::AndIOp::create(
                  mb.b, loc(),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, objKind, mb.cI8(2)),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, aux64, mb.cI64(ctx.kindCode))),
              mlir::arith::AndIOp::create(
                  mb.b, loc(),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, reqLenU64, alen64),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, reqLenU64, elen64)));
          requireGuardOrSlow(okArr);
          ctx.hoistedDataPtr = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, gepI8Const(arrPtr, 32));
          hoistedBindingIds.insert(ctx.viewBindingId);
          continue;
        }
        mlir::Value blen64 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, gepI8Const(arrPtr, 56));
        mlir::Value reqBytes = mlir::arith::MulIOp::create(mb.b, loc(), reqLenU64, mb.cI64(elemBytes));
        mlir::Value okArr = mlir::arith::AndIOp::create(
            mb.b, loc(),
            mlir::arith::AndIOp::create(
                mb.b, loc(),
                mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, objKind, mb.cI8(2)),
                mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, aux64, mb.cI64(ctx.kindCode))),
            mlir::arith::AndIOp::create(
                mb.b, loc(),
                mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, reqLenU64, alen64),
                mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, reqBytes, blen64)));
        requireGuardOrSlow(okArr);

        ctx.hoistedDataPtr = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, gepI8Const(arrPtr, 48));
        hoistedBindingIds.insert(ctx.viewBindingId);
        continue;
      }

      // `ElidedViewKind::Span` backed by a packed scalar array:
      mlir::Value spPtr = mb.payToPtr(vv.pay);
      requireGuardOrSlow(mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, vv.pay, mb.cI64(0)));
      mlir::Value spKind = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i8Ty, gepI8Const(spPtr, 104));
      mlir::Value sLen = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, gepI8Const(spPtr, 24));
      mlir::Value eLen = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, gepI8Const(spPtr, 40));
      requireGuardOrSlow(mlir::arith::AndIOp::create(
          mb.b, loc(),
          mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, spKind, mb.cI8(8)),
          mlir::arith::AndIOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::uge, sLen, mb.cI64(2)),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::uge, eLen, mb.cI64(1)))));

      mlir::Value sPtr = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, gepI8Const(spPtr, 16));
      mlir::Value ePtr = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, gepI8Const(spPtr, 32));
      mlir::Value sp0 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, sPtr);
      mlir::Value spFlags = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, gepI8Const(sPtr, 8));
      mlir::Value spStart64 = mb.i32ToPay(mb.payToI32(sp0));
      mlir::Value spLen64 = mb.i32ToPay(mb.payToI32(mlir::arith::ShRUIOp::create(mb.b, loc(), sp0, mb.cI64(32))));
      mlir::Value arrPtr = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, ePtr);
      uint64_t reqMask = ctx.isWrittenInBody ? 3ULL : 1ULL;
      mlir::Value flagsOk = mlir::arith::CmpIOp::create(
          mb.b, loc(), mlir::arith::CmpIPredicate::eq,
          mlir::arith::AndIOp::create(mb.b, loc(), spFlags, mb.cI64(static_cast<int64_t>(reqMask))),
          mb.cI64(static_cast<int64_t>(reqMask)));
      mlir::Value arrNonNull = mlir::arith::CmpIOp::create(
          mb.b, loc(), mlir::arith::CmpIPredicate::ne, mb.ptrToPay(arrPtr), mb.cI64(0));
      requireGuardOrSlow(mlir::arith::AndIOp::create(
          mb.b, loc(), flagsOk,
          mlir::arith::AndIOp::create(
              mb.b, loc(), arrNonNull,
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, reqLenU64, spLen64))));

      mlir::Value arrKind = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i8Ty, gepI8Const(arrPtr, 104));
      mlir::Value aux64 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, gepI8Const(arrPtr, 64));
      mlir::Value alen64 = mb.i32ToPay(mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, gepI8Const(arrPtr, 96)));
      mlir::Value blen64 = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, gepI8Const(arrPtr, 56));
      mlir::Value endElem64 = mlir::arith::AddIOp::create(mb.b, loc(), spStart64, reqLenU64);
      mlir::Value endBytes64 = mlir::arith::MulIOp::create(mb.b, loc(), endElem64, mb.cI64(elemBytes));
      requireGuardOrSlow(mlir::arith::AndIOp::create(
          mb.b, loc(),
          mlir::arith::AndIOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, arrKind, mb.cI8(2)),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, aux64, mb.cI64(ctx.kindCode))),
          mlir::arith::AndIOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, endElem64, alen64),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, endBytes64, blen64))));

      mlir::Value arrBytes = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, gepI8Const(arrPtr, 48));
      mlir::Value startBytes = mlir::arith::MulIOp::create(mb.b, loc(), spStart64, mb.cI64(elemBytes));
      ctx.hoistedDataPtr = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.i8Ty, arrBytes,
                                                     llvm::ArrayRef<mlir::LLVM::GEPArg>{startBytes});
      hoistedBindingIds.insert(ctx.viewBindingId);
      continue;
    }

    // Fallback non-hoisted view validation (e.g., Win64 / Wasm32 / AArch64 / boxed Span<Obj>):
    mlir::Value vLen32 = (idx == 0 && plan.boundIsViewLength) ? boundLen32 : emitReadViewLen32(*vSlot, ctx.kind);
    if (isTerminated()) {
      popScope();
      return true;
    }
    requireGuardOrSlow(mlir::arith::CmpIOp::create(
        mb.b, loc(), mlir::arith::CmpIPredicate::ule, reqLenU64, mb.i32ToPay(vLen32)));
    if (ctx.isWrittenInBody && ctx.kind == ElidedViewKind::Span) {
      mlir::Value isMutI32 = mb.callRet("tsfg_rt_span_is_mutable", mb.i32Ty,
                                        {engArg, mb.payToPtr(loadSlot(*vSlot).pay)});
      emitCheckTrapOrExc();
      if (isTerminated()) {
        popScope();
        return true;
      }
      requireGuardOrSlow(mlir::arith::CmpIOp::create(
          mb.b, loc(), mlir::arith::CmpIPredicate::ne, isMutI32, mb.cI32(0)));
    } else if (ctx.isWrittenInBody && ctx.kind == ElidedViewKind::ScratchSpan && !ctx.isWritable) {
      requireGuardOrSlow(mb.cI1(false));
    }
  }

  // Pairwise pointer disjointness check for written hoisted buffers -> enables `ScopedNoAliasAA`
  // so `TsfgStrictLoopVectorizePass` vectorizes multi-buffer loops (`posX`/`posY`/`velX`/`velY`, `u`/`v`)!
  bool anyHoistedWrite = false;
  size_t hoistedCount = 0;
  for (const auto &c : allCtxs) {
    if (c.hoistedDataPtr) {
      hoistedCount++;
      if (c.isWrittenInBody) anyHoistedWrite = true;
    }
  }
  if ((canHoistRawPtrs || canHoistScratchPtrs) && anyHoistedWrite && hoistedCount >= 2) {
    for (size_t a = 0; a < allCtxs.size(); ++a) {
      if (!allCtxs[a].hoistedDataPtr) continue;
      uint32_t ebA = scalarElemByteWidth(allCtxs[a].elemType);
      mlir::Value reqA = computeCtxReqLenU64(allCtxs[a]);
      mlir::Value startA = mb.ptrToPay(allCtxs[a].hoistedDataPtr);
      mlir::Value endA = mlir::arith::AddIOp::create(
          mb.b, loc(), startA, mlir::arith::MulIOp::create(mb.b, loc(), reqA, mb.cI64(ebA)));
      for (size_t bIdx = a + 1; bIdx < allCtxs.size(); ++bIdx) {
        if (!allCtxs[bIdx].hoistedDataPtr) continue;
        if (!allCtxs[a].isWrittenInBody && !allCtxs[bIdx].isWrittenInBody) continue;
        if (allCtxs[a].existingNoAliasDomId >= 0 &&
            allCtxs[a].existingNoAliasDomId == allCtxs[bIdx].existingNoAliasDomId &&
            allCtxs[a].existingNoAliasSlotSeq >= 0 &&
            allCtxs[bIdx].existingNoAliasSlotSeq >= 0 &&
            allCtxs[a].existingNoAliasSlotSeq != allCtxs[bIdx].existingNoAliasSlotSeq) {
          continue;
        }
        uint32_t ebB = scalarElemByteWidth(allCtxs[bIdx].elemType);
        mlir::Value reqB = computeCtxReqLenU64(allCtxs[bIdx]);
        mlir::Value startB = mb.ptrToPay(allCtxs[bIdx].hoistedDataPtr);
        mlir::Value endB = mlir::arith::AddIOp::create(
            mb.b, loc(), startB, mlir::arith::MulIOp::create(mb.b, loc(), reqB, mb.cI64(ebB)));
        mlir::Value disj = mlir::arith::OrIOp::create(
            mb.b, loc(),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, endA, startB),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ule, endB, startA));
        requireGuardOrSlow(disj);
      }
    }
  }

  // Batch fuel reservation in `fastB` preheader (with exact exit compensation when `hasEarlyBreak` holds)!
  bool hasEarlyBreak = false;
  const bool batchFuel = canHoistRawPtrs && plan.pureNoCallNoResize &&
                         stmtsCanBatchFuelInFastB(s.body, plan.indexVar, hoistedBindingIds, unionProvenIdx, *this, hasEarlyBreak);
  mlir::Value fuelPtrVal;
  mlir::Value curFuelVal;
  mlir::Value batchFuelCost64;
  if (batchFuel) {
    mlir::Value tripCnt64 = mlir::arith::SubIOp::create(mb.b, loc(), boundU64, initU64);
    batchFuelCost64 = mlir::arith::AddIOp::create(mb.b, loc(), tripCnt64, mb.cI64(1));
    fuelPtrVal = loadHdrPtr(0);
    curFuelVal = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, fuelPtrVal);
    // Reserve max possible fuel `(tripCount + 1)` up front; if remaining fuel is smaller, branch to
    // `slowB` so `r01-t-fuel` traps on the EXACT iteration!
    requireGuardOrSlow(mlir::arith::CmpIOp::create(
        mb.b, loc(), mlir::arith::CmpIPredicate::uge, curFuelVal, batchFuelCost64));
  }

  mlir::cf::BranchOp::create(mb.b, loc(), fastB);

  // Emit `fastB`!
  uint32_t savedSlot = nextFrameSlot;
  mb.b.setInsertionPointToStart(fastB);
  if (batchFuel && !hasEarlyBreak) {
    mlir::Value newFuel = mlir::arith::SubIOp::create(mb.b, loc(), curFuelVal, batchFuelCost64);
    mlir::LLVM::StoreOp::create(mb.b, loc(), newFuel, fuelPtrVal);
    mlir::Value totPtr = loadHdrPtr(8);
    mlir::Value oldTot = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, totPtr);
    mlir::Value rawSum = mlir::arith::AddIOp::create(mb.b, loc(), oldTot, batchFuelCost64);
    mlir::Value ovf = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, rawSum, oldTot);
    mlir::Value satSum = mlir::arith::SelectOp::create(mb.b, loc(), ovf, mb.cI64(-1), rawSum);
    mlir::LLVM::StoreOp::create(mb.b, loc(), satSum, totPtr);
  }
  if (canHoistRawPtrs && hoistedCount >= 1) {
    bool allAlreadyScoped = true;
    int32_t sharedDom = -1;
    std::set<int32_t> seenSeqs;
    for (const auto &c : allCtxs) {
      if (!c.hoistedDataPtr) continue;
      if (c.existingNoAliasDomId < 0 || c.existingNoAliasSlotSeq < 0 ||
          (sharedDom >= 0 && c.existingNoAliasDomId != sharedDom) ||
          !seenSeqs.insert(c.existingNoAliasSlotSeq).second) {
        allAlreadyScoped = false;
        break;
      }
      sharedDom = c.existingNoAliasDomId;
    }
    if (!allAlreadyScoped) {
      const int32_t domId = static_cast<int32_t>(mb.nextNoAliasLoopDomId++);
      int32_t slotSeq = 0;
      for (auto &c : allCtxs) {
        if (!c.hoistedDataPtr) continue;
        if (!anyHoistedWrite || hoistedCount == 1 || (anyHoistedWrite && hoistedCount >= 2)) {
          c.hoistedDataPtr = mb.callRet("__tsfg_noalias_view_ptr", mb.ptrTy,
                                        {c.hoistedDataPtr, mb.cI32(domId), mb.cI32(slotSeq++)});
        }
      }
    }
  }
  auto emitFastCond = [&]() -> mlir::Value {
    mlir::Value iv = loadSlot(iSlot).pay;
    if (plan.indexType == "usize") {
      return mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult,
                                         iv, boundPay);
    }
    mlir::Value i32v = mb.payToI32(iv);
    mlir::Value b32v = plan.boundIsViewLength ? boundLen32 : mb.payToI32(boundPay);
    auto pred = (plan.indexType == "i32") ? mlir::arith::CmpIPredicate::slt
                                          : mlir::arith::CmpIPredicate::ult;
    return mlir::arith::CmpIOp::create(mb.b, loc(), pred, i32v, b32v);
  };
  emitLoopBodyWithCond(emitFastCond, allCtxs, batchFuel);
  if (batchFuel && hasEarlyBreak && !isTerminated()) {
    // Exact executed header checks = `(curI - initU64) + 1` for BOTH normal completion (`curI == bound`)
    // AND early `break` on iteration `curI` (`init <= curI < bound`)!
    mlir::Value endPay = loadSlot(iSlot).pay;
    mlir::Value endU64 = (plan.indexType == "usize") ? endPay : mb.i32ToPay(mb.payToI32(endPay));
    mlir::Value actualCost64 = mlir::arith::AddIOp::create(
        mb.b, loc(), mlir::arith::SubIOp::create(mb.b, loc(), endU64, initU64), mb.cI64(1));
    mlir::Value newFuel = mlir::arith::SubIOp::create(mb.b, loc(), curFuelVal, actualCost64);
    mlir::LLVM::StoreOp::create(mb.b, loc(), newFuel, fuelPtrVal);
    mlir::Value totPtr = loadHdrPtr(8);
    mlir::Value oldTot = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, totPtr);
    mlir::Value rawSum = mlir::arith::AddIOp::create(mb.b, loc(), oldTot, actualCost64);
    mlir::Value ovf = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, rawSum, oldTot);
    mlir::Value satSum = mlir::arith::SelectOp::create(mb.b, loc(), ovf, mb.cI64(-1), rawSum);
    mlir::LLVM::StoreOp::create(mb.b, loc(), satSum, totPtr);
  }
  if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);
  uint32_t afterFastSlot = nextFrameSlot;

  // Emit `slowB` (100% exact per-iteration fuel & bounds trap fallback)!
  nextFrameSlot = savedSlot;
  mb.b.setInsertionPointToStart(slowB);
  emitLoopBodyWithCond([&]() -> mlir::Value { return toCondI1(lowerExpr(s.cond.get())); }, {}, false);
  if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);
  nextFrameSlot = std::max(afterFastSlot, nextFrameSlot);

  mb.b.setInsertionPointToStart(doneB);
  popScope();
  return true;
}

} // namespace tsfg::unified::aot
