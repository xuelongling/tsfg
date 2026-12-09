// SPDX-License-Identifier: MIT
// Unit-stride (+1) static loop bounds-check elision for length-invariant borrow views.
#include "aot-bounds-elision.h"
#include "aot-module-ctx.h"
#include <limits>
#include <set>

namespace tsfg::unified::aot {

namespace {

bool isEligibleIndexType(llvm::StringRef ty) {
  return ty == "u32" || ty == "usize" || ty == "i32";
}

bool isStrictSpanType(llvm::StringRef ty) {
  return !isUnionType(ty) && isSpanType(ty);
}

bool isPureScalarElemType(llvm::StringRef elemTy) {
  std::string t = elemTy.trim().str();
  if (t.empty() || isUnionType(t) || t == "string" || t == "unknown" || t == "any") return false;
  return isScalarType(t);
}

std::string unwrapViewElemType(llvm::StringRef viewTy) {
  std::string base = stripNullish(viewTy);
  if (isReadSpanType(base)) return unwrapGenericArg(base, "ReadSpan<");
  if (isMutSpanType(base)) return unwrapGenericArg(base, "Span<");
  if (isStorageReadBufferType(base)) return unwrapGenericArg(base, "StorageReadBuffer<");
  if (isStorageBufferType(base)) return unwrapGenericArg(base, "StorageBuffer<");
  return "";
}

bool isLocalNamed(const HirExpr *e, llvm::StringRef name) {
  return e && e->kind == "local" && e->name == name;
}

bool tryExtractConstIntExpr(const HirExpr *e, const FnLowerer &fl, int64_t &outVal) {
  if (!e) return false;
  if (e->kind == "int_lit") {
    outVal = parseInt64Val(e->intVal);
    return true;
  }
  if (e->kind == "convert" && e->convKind == "checked" && e->left) {
    int64_t inner = 0;
    if (!tryExtractConstIntExpr(e->left.get(), fl, inner)) return false;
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
    const auto *b = fl.lookupBinding(e->name);
    if (b && b->isConst && !b->isCaptured && b->hasConstInt) {
      outVal = b->constIntVal;
      return true;
    }
  }
  return false;
}

bool tryExtractDirectViewLength(const HirExpr *e, std::string &viewNameOut) {
  if (!e) return false;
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
    return tryExtractConstIntExpr(upd->right.get(), fl, step) && step == 1;
  }
  if (upd->kind == "assign" && (upd->op.empty() || upd->op == "=") &&
      isLocalNamed(upd->left.get(), iName) && upd->right && upd->right->kind == "binary" &&
      upd->right->op == "+") {
    int64_t step = 0;
    if (isLocalNamed(upd->right->left.get(), iName) &&
        tryExtractConstIntExpr(upd->right->right.get(), fl, step) && step == 1) {
      return true;
    }
    if (isLocalNamed(upd->right->right.get(), iName) &&
        tryExtractConstIntExpr(upd->right->left.get(), fl, step) && step == 1) {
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
  if (!e) return false;
  if (e->kind == "elem_set" && isLocalNamed(e->receiver.get(), viewName)) {
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : e->left.get();
    if (isLocalNamed(idxE, idxName)) return true;
  }
  if ((e->kind == "assign" || (e->kind == "unary" && (e->op == "++" || e->op == "--"))) &&
      e->left && e->left->kind == "elem_get" && isLocalNamed(e->left->receiver.get(), viewName)) {
    const HirExpr *idxE = !e->left->args.empty() ? e->left->args[0].get() : e->left->right.get();
    if (isLocalNamed(idxE, idxName)) return true;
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

void collectIndexedViewsExpr(const HirExpr *e, llvm::StringRef idxName, std::set<std::string> &out) {
  if (!e) return;
  if ((e->kind == "elem_get" || e->kind == "elem_set") && !e->optional &&
      e->receiver && e->receiver->kind == "local") {
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get()
                                           : (e->kind == "elem_set" ? e->left.get() : e->right.get());
    if (isLocalNamed(idxE, idxName)) {
      out.insert(e->receiver->name);
    }
  }
  collectIndexedViewsExpr(e->left.get(), idxName, out);
  collectIndexedViewsExpr(e->right.get(), idxName, out);
  collectIndexedViewsExpr(e->cond.get(), idxName, out);
  collectIndexedViewsExpr(e->thenExpr.get(), idxName, out);
  collectIndexedViewsExpr(e->elseExpr.get(), idxName, out);
  collectIndexedViewsExpr(e->receiver.get(), idxName, out);
  for (const auto &a : e->args) collectIndexedViewsExpr(a.get(), idxName, out);
  for (const auto &p : e->props) collectIndexedViewsExpr(p.value.get(), idxName, out);
}

void collectIndexedViewsStmts(const std::vector<HirStmt> &stmts, llvm::StringRef idxName,
                              std::set<std::string> &out);

void collectIndexedViewsStmt(const HirStmt &s, llvm::StringRef idxName,
                             std::set<std::string> &out) {
  collectIndexedViewsExpr(s.expr.get(), idxName, out);
  collectIndexedViewsExpr(s.cond.get(), idxName, out);
  collectIndexedViewsExpr(s.update.get(), idxName, out);
  if (s.init) collectIndexedViewsStmt(*s.init, idxName, out);
  collectIndexedViewsStmts(s.body, idxName, out);
  collectIndexedViewsStmts(s.thenStmts, idxName, out);
  collectIndexedViewsStmts(s.elseStmts, idxName, out);
  collectIndexedViewsStmts(s.catchBody, idxName, out);
  collectIndexedViewsStmts(s.finallyBody, idxName, out);
  for (const auto &sc : s.cases) {
    collectIndexedViewsExpr(sc.test.get(), idxName, out);
    collectIndexedViewsStmts(sc.body, idxName, out);
  }
}

void collectIndexedViewsStmts(const std::vector<HirStmt> &stmts, llvm::StringRef idxName,
                              std::set<std::string> &out) {
  for (const auto &s : stmts) {
    collectIndexedViewsStmt(s, idxName, out);
  }
}

} // namespace

bool isLengthInvariantBorrowViewType(llvm::StringRef ty) {
  if (isUnionType(ty)) return false;
  return isReadSpanType(ty) || isMutSpanType(ty) ||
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

  // Condition 2: `i` is a local non-captured u32/usize/i32 induction variable with no writes in body.
  const HirStmt &init = *s.init;
  if (init.kind != "var" || init.captured || init.envSlot >= 0 || init.name.empty() || !init.expr) {
    return false;
  }
  if (!isEligibleIndexType(init.type)) return false;
  if (isVarAssignedOrCapturedInStmts(init.name, s.body)) return false;

  // Condition 3: Initial value is a compile-time non-negative constant c >= 0.
  int64_t initConst = 0;
  if (!tryExtractConstIntExpr(init.expr.get(), fl, initConst)) return false;
  if (initConst < 0) return false;
  if (init.type == "i32" && initConst > std::numeric_limits<int32_t>::max()) return false;
  if (init.type == "u32" && initConst > 0xFFFFFFFFLL) return false;

  // Condition 5 (stride part): exact unit stride +1 (`i++`, `++i`, `i += 1`, `i = i + 1`).
  if (!isExactUnitStrideUpdate(s.update.get(), init.name, fl)) return false;

  // Condition 4: Loop condition is strictly `i < bound`.
  if (s.cond->kind != "binary" || s.cond->op != "<" || !isLocalNamed(s.cond->left.get(), init.name)) {
    return false;
  }
  const HirExpr *rhs = s.cond->right.get();
  if (!rhs) return false;

  out = {};
  out.indexVar = init.name;
  out.indexType = init.type;
  out.initConst = initConst;

  // Case 4a: `i < view.length` or `i < toI32(view.length)` / `i < toUsize(view.length)`.
  std::string viewVar;
  bool needsI32 = false;
  if (tryExtractViewLengthOrChecked(rhs, viewVar, needsI32)) {
    const auto *vb = fl.lookupBinding(viewVar);
    if (!vb || !vb->isConst || vb->isCaptured || !isLengthInvariantBorrowViewType(vb->type)) {
      return false;
    }
    if (!isStrictSpanType(vb->type)) return false; // CPU AOT non-nullish spans (`ReadSpan`/`Span`)
    if (isVarShadowedInStmts(viewVar, s.body)) return false;
    if (bodyWritesViewIndex(viewVar, init.name, s.body) && !isMutSpanType(vb->type)) return false;
    out.boundIsViewLength = true;
    out.boundViewVar = viewVar;
    out.boundViewType = vb->type;
    return true;
  }

  // Case 4b: `i < n` where `const n = view.length` (or checked convert thereof).
  const HirExpr *boundVarExpr = rhs;
  if (rhs->kind == "convert" && rhs->convKind == "checked" && rhs->left &&
      isEligibleIndexType(rhs->type)) {
    boundVarExpr = rhs->left.get();
  }
  if (boundVarExpr && boundVarExpr->kind == "local") {
    const auto *nb = fl.lookupBinding(boundVarExpr->name);
    if (nb && nb->isConst && !nb->isCaptured && !nb->lengthOfView.empty()) {
      const auto *vb = fl.lookupBinding(nb->lengthOfView);
      if (vb && vb->isConst && !vb->isCaptured && isStrictSpanType(vb->type) &&
          !isVarShadowedInStmts(nb->lengthOfView, s.body) &&
          (!bodyWritesViewIndex(nb->lengthOfView, init.name, s.body) || isMutSpanType(vb->type))) {
        out.boundIsViewLength = true;
        out.boundViewVar = nb->lengthOfView;
        out.boundViewType = vb->type;
        return true;
      }
    }
  }

  // Case 4c: `i < K` where `K` is a compile-time constant with `initConst < K`
  // (skip 0-trip constant loops; preheader proves `K <= view.length` on non-nullish spans).
  int64_t boundConst = 0;
  if (tryExtractConstIntExpr(rhs, fl, boundConst) && boundConst > initConst && boundConst >= 0) {
    if (init.type == "i32" && boundConst > std::numeric_limits<int32_t>::max()) return false;
    if (init.type == "u32" && boundConst > 0xFFFFFFFFLL) return false;
    std::set<std::string> candidateViews;
    collectIndexedViewsStmts(s.body, init.name, candidateViews);
    for (const auto &vName : candidateViews) {
      const auto *vb = fl.lookupBinding(vName);
      if (!vb || !vb->isConst || vb->isCaptured || !isStrictSpanType(vb->type)) continue;
      if (isVarShadowedInStmts(vName, s.body)) continue;
      out.constBoundViews.push_back({vName, vb->type});
    }
    if (!out.constBoundViews.empty()) {
      out.boundIsConst = true;
      out.boundConst = boundConst;
      return true;
    }
  }

  return false;
}

void FnLowerer::recordLocalBinding(const std::string &name, const std::string &type,
                                   bool isConst, bool isCaptured, const HirExpr *initExpr) {
  if (bindingScopes.empty() || name.empty()) return;
  LocalBindingInfo info;
  info.type = type;
  info.isConst = isConst;
  info.isCaptured = isCaptured;
  if (isConst && !isCaptured && initExpr) {
    std::string viewName;
    bool needsI32 = false;
    if (tryExtractViewLengthOrChecked(initExpr, viewName, needsI32)) {
      const auto *vb = lookupBinding(viewName);
      if (vb && vb->isConst && !vb->isCaptured && isLengthInvariantBorrowViewType(vb->type)) {
        info.lengthOfView = viewName;
        info.lengthNeedsI32Check = needsI32;
      }
    }
    int64_t cv = 0;
    if (tryExtractConstIntExpr(initExpr, *this, cv)) {
      info.hasConstInt = true;
      info.constIntVal = cv;
    }
  }
  bindingScopes.back()[name] = std::move(info);
}

const LocalBindingInfo *FnLowerer::lookupBinding(const std::string &name) const {
  for (auto it = bindingScopes.rbegin(); it != bindingScopes.rend(); ++it) {
    auto f = it->find(name);
    if (f != it->end()) return &f->second;
  }
  return nullptr;
}

const ElidedViewCtx *FnLowerer::findElidedViewAccess(const HirExpr *recvExpr,
                                                     const HirExpr *idxExpr) const {
  if (!recvExpr || !idxExpr || recvExpr->kind != "local" || idxExpr->kind != "local") {
    return nullptr;
  }
  for (auto it = elidedViewStack.rbegin(); it != elidedViewStack.rend(); ++it) {
    if (it->viewVar == recvExpr->name && it->indexVar == idxExpr->name) {
      return &(*it);
    }
  }
  return nullptr;
}

BoxedVal FnLowerer::emitElidedSpanGet(const ElidedViewCtx &ctx, mlir::Value idx32,
                                      llvm::StringRef elemTy) {
  const auto *vSlot = lookupLocal(ctx.viewVar);
  BoxedVal spVal = loadSlot(*vSlot);
  mlir::Value spPtr = mb.payToPtr(spVal.pay);
  mlir::Value arrPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {spPtr, mb.cI32(0)});
  mlir::Value rawIdx = mlir::arith::AddIOp::create(mb.b, loc(), ctx.start32, idx32);
  mlir::Value slot2 = mlir::arith::ShLIOp::create(mb.b, loc(), rawIdx, mb.cI32(1));
  mlir::Value slot2p1 = mlir::arith::OrIOp::create(mb.b, loc(), slot2, mb.cI32(1));
  mlir::Value meta = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {arrPtr, slot2});
  mlir::Value tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, meta);
  mlir::Value scalarPay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {arrPtr, slot2p1});
  std::string effElemTy = !ctx.elemType.empty() ? ctx.elemType : elemTy.str();
  if (isPureScalarElemType(effElemTy)) {
    return {tag, scalarPay};
  }
  mlir::Value refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {arrPtr, rawIdx});
  mlir::Value isRef = mb.isGcPtrTag(tag);
  mlir::Value finalPay =
      mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), scalarPay);
  return {tag, finalPay};
}

void FnLowerer::emitElidedSpanSet(const ElidedViewCtx &ctx, mlir::Value idx32, BoxedVal v,
                                  llvm::StringRef elemTy) {
  const auto *vSlot = lookupLocal(ctx.viewVar);
  BoxedVal spVal = loadSlot(*vSlot);
  mlir::Value spPtr = mb.payToPtr(spVal.pay);
  mlir::Value arrPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {spPtr, mb.cI32(0)});
  mlir::Value rawIdx = mlir::arith::AddIOp::create(mb.b, loc(), ctx.start32, idx32);
  mlir::Value slot2 = mlir::arith::ShLIOp::create(mb.b, loc(), rawIdx, mb.cI32(1));
  mlir::Value slot2p1 = mlir::arith::OrIOp::create(mb.b, loc(), slot2, mb.cI32(1));
  mlir::Value meta = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, v.tag);
  mb.callVoid("tsfg_rt_obj_set_scalar", {arrPtr, slot2, meta});
  mb.callVoid("tsfg_rt_obj_set_scalar", {arrPtr, slot2p1, v.pay});
  std::string effElemTy = !ctx.elemType.empty() ? ctx.elemType : elemTy.str();
  if (!isPureScalarElemType(effElemTy)) {
    mlir::Value isRef = mb.isGcPtrTag(v.tag);
    mlir::Value child =
        mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(v.pay), mb.cNullPtr());
    mb.callVoid("tsfg_rt_obj_set_ref", {engArg, arrPtr, rawIdx, child});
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
  if (!iSlotPtr) {
    popScope();
    return false;
  }
  LocalSlot iSlot = *iSlotPtr;

  auto emitLoopBodyWithCond = [&](auto &&emitCond, const std::vector<ElidedViewCtx> &ctxs) {
    auto *hdrB = createBlock();
    auto *bodyB = createBlock();
    auto *stepB = createBlock();
    auto *exitLoopB = createBlock();
    if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

    mb.b.setInsertionPointToStart(hdrB);
    emitFuelCheck(2);
    mlir::Value condI1 = emitCond();
    if (!isTerminated()) mlir::cf::CondBranchOp::create(mb.b, loc(), condI1, bodyB, exitLoopB);

    size_t prevElidedSize = elidedViewStack.size();
    for (const auto &c : ctxs) elidedViewStack.push_back(c);
    loopStack.push_back({loopLabels, stepB, exitLoopB, tryStack.size(), spanScopes.size()});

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

    mb.b.setInsertionPointToStart(exitLoopB);
  };

  if (plan.boundIsViewLength) {
    const LocalSlot *viewSlot = lookupLocal(plan.boundViewVar);
    if (!viewSlot) {
      popScope();
      return false;
    }
    BoxedVal spVal = loadSlot(*viewSlot);
    mlir::Value spPtr = mb.payToPtr(spVal.pay);
    mlir::Value len32 = mb.callRet("tsfg_rt_span_len", mb.i32Ty, {engArg, spPtr});
    emitCheckTrapOrExc();
    // Reload after potential safepoint/trap check; extract immutable start offset.
    spPtr = mb.payToPtr(loadSlot(*viewSlot).pay);
    mlir::Value packed0 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {spPtr, mb.cI32(0)});
    mlir::Value start32 = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i32Ty, packed0);

    // Condition 4 (signed i32): preheader guard `bound <= 2147483647` proves zero signed overflow wrap.
    if (plan.indexType == "i32") {
      auto tooBig = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ugt,
                                                len32, mb.cI32(2147483647));
      auto *trapB = createBlock();
      auto *okB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), tooBig, trapB, okB);
      mb.b.setInsertionPointToStart(trapB);
      emitSetTrap(RT_TRAP_NARROW);
      mb.b.setInsertionPointToStart(okB);
    }

    // If loop writes `view[i]`, verify mutability once in preheader when trip count > 0.
    bool writesView = bodyWritesViewIndex(plan.boundViewVar, plan.indexVar, s.body);
    bool isWritable = isMutSpanType(plan.boundViewType);
    if (writesView) {
      auto hasTrip = mlir::arith::CmpIOp::create(
          mb.b, loc(), mlir::arith::CmpIPredicate::ult,
          mb.cI32(static_cast<int32_t>(plan.initConst)), len32);
      mlir::Value flags = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty,
                                     {mb.payToPtr(loadSlot(*viewSlot).pay), mb.cI32(1)});
      mlir::Value mutBit = mlir::arith::AndIOp::create(mb.b, loc(), flags, mb.cI64(2));
      mlir::Value isRo = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                                     mutBit, mb.cI64(0));
      mlir::Value badRo = mlir::arith::AndIOp::create(mb.b, loc(), hasTrip, isRo);
      auto *roTrapB = createBlock();
      auto *roOkB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), badRo, roTrapB, roOkB);
      mb.b.setInsertionPointToStart(roTrapB);
      emitSetTrap(RT_TRAP_SPAN_READONLY);
      mb.b.setInsertionPointToStart(roOkB);
    }

    ElidedViewCtx ctx;
    ctx.viewVar = plan.boundViewVar;
    ctx.viewType = plan.boundViewType;
    ctx.elemType = unwrapViewElemType(plan.boundViewType);
    ctx.indexVar = plan.indexVar;
    ctx.start32 = start32;
    ctx.isWritable = isWritable;

    emitLoopBodyWithCond(
        [&]() -> mlir::Value {
          mlir::Value iv = loadSlot(iSlot).pay;
          if (plan.indexType == "usize") {
            return mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult,
                                               iv, mb.i32ToPay(len32));
          }
          mlir::Value i32v = mb.payToI32(iv);
          auto pred = (plan.indexType == "i32") ? mlir::arith::CmpIPredicate::slt
                                                : mlir::arith::CmpIPredicate::ult;
          return mlir::arith::CmpIOp::create(mb.b, loc(), pred, i32v, len32);
        },
        {ctx});
    popScope();
    return true;
  }

  // Case 4c: constant bound `0 <= boundConst` — prove `boundConst <= view.length` once in preheader.
  mlir::Value allOk = mb.cI1(true);
  std::vector<ElidedViewCtx> ctxs;
  for (const auto &[vName, vTy] : plan.constBoundViews) {
    const LocalSlot *vSlot = lookupLocal(vName);
    if (!vSlot) continue;
    mlir::Value spPtr = mb.payToPtr(loadSlot(*vSlot).pay);
    mlir::Value len32 = mb.callRet("tsfg_rt_span_len", mb.i32Ty, {engArg, spPtr});
    emitCheckTrapOrExc();
    spPtr = mb.payToPtr(loadSlot(*vSlot).pay);
    mlir::Value packed0 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {spPtr, mb.cI32(0)});
    mlir::Value start32 = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i32Ty, packed0);
    mlir::Value boundOk = mlir::arith::CmpIOp::create(
        mb.b, loc(), mlir::arith::CmpIPredicate::ule,
        mb.cI64(plan.boundConst), mb.i32ToPay(len32));
    allOk = mlir::arith::AndIOp::create(mb.b, loc(), allOk, boundOk);
    if (bodyWritesViewIndex(vName, plan.indexVar, s.body)) {
      mlir::Value flags = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {spPtr, mb.cI32(1)});
      mlir::Value mutBit = mlir::arith::AndIOp::create(mb.b, loc(), flags, mb.cI64(2));
      mlir::Value isMut = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne,
                                                      mutBit, mb.cI64(0));
      allOk = mlir::arith::AndIOp::create(mb.b, loc(), allOk, isMut);
    }
    ElidedViewCtx ctx;
    ctx.viewVar = vName;
    ctx.viewType = vTy;
    ctx.elemType = unwrapViewElemType(vTy);
    ctx.indexVar = plan.indexVar;
    ctx.start32 = start32;
    ctx.isWritable = isMutSpanType(vTy);
    ctxs.push_back(std::move(ctx));
  }

  auto *fastB = createBlock();
  auto *slowB = createBlock();
  auto *doneB = createBlock();
  mlir::cf::CondBranchOp::create(mb.b, loc(), allOk, fastB, slowB);

  uint32_t savedSlot = nextFrameSlot;
  mb.b.setInsertionPointToStart(fastB);
  emitLoopBodyWithCond(
      [&]() -> mlir::Value {
        mlir::Value iv = loadSlot(iSlot).pay;
        if (plan.indexType == "usize") {
          return mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult,
                                             iv, mb.cI64(plan.boundConst));
        }
        mlir::Value i32v = mb.payToI32(iv);
        auto pred = (plan.indexType == "i32") ? mlir::arith::CmpIPredicate::slt
                                              : mlir::arith::CmpIPredicate::ult;
        return mlir::arith::CmpIOp::create(mb.b, loc(), pred, i32v,
                                           mb.cI32(static_cast<int32_t>(plan.boundConst)));
      },
      ctxs);
  if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);
  uint32_t afterFastSlot = nextFrameSlot;

  nextFrameSlot = savedSlot;
  mb.b.setInsertionPointToStart(slowB);
  emitLoopBodyWithCond(
      [&]() -> mlir::Value { return toCondI1(lowerExpr(s.cond.get())); },
      {});
  if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);
  nextFrameSlot = std::max(afterFastSlot, nextFrameSlot);

  mb.b.setInsertionPointToStart(doneB);
  popScope();
  return true;
}

} // namespace tsfg::unified::aot
