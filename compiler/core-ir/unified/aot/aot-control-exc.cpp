// SPDX-License-Identifier: MIT
#include "../verify-scratch-vec.h"
#include "aot-module-ctx.h"
#include "aot-vec-scratch.h"

namespace tsfg::unified::aot {

void FnLowerer::emitStoreToLValue(const HirExpr *lhs, BoxedVal v) {
  if (!lhs) return;
  if (lhs->kind == "local") {
    if (const auto *s = lookupLocal(lhs->name)) storeSlot(*s, v);
  } else if (lhs->kind == "env_var") {
    emitEnvStore(lhs->envDepth, lhs->envSlot, v);
  } else if (lhs->kind == "global") {
    uint32_t slot = 0;
    if (const auto *g = mb.prog.findGlobal(lhs->target)) slot = static_cast<uint32_t>(g->slotIndex);
    else if (auto it = mb.staticFieldGlobalSlot.find(lhs->target); it != mb.staticFieldGlobalSlot.end()) slot = it->second;
    emitGlobalSet(slot, v);
  } else if (lhs->kind == "prop_get") {
    const bool recvNoGc = exprCannotTriggerGc(lhs->receiver.get());
    LocalSlot vSlot;
    if (!recvNoGc && mayHoldGcPtrTypeAot(lhs->type)) vSlot = rootVal(v, lhs->type);
    BoxedVal recv = lowerExpr(lhs->receiver.get());
    {
      if (vSlot.payPtr) v = loadSlot(vSlot);
      mlir::Value objPtr = mb.payToPtr(recv.pay);
      std::string recvBaseTy = lhs->receiver ? stripNullish(lhs->receiver->type) : "";
      std::string ownerTy = !lhs->ownerType.empty() ? lhs->ownerType : recvBaseTy;
      emitOptimizedObjFieldSet(objPtr, lhs->fieldIndex, ownerTy, lhs->name, lhs->type, v);
    }
  } else if (lhs->kind == "elem_get") {
    const HirExpr *idxExpr = !lhs->args.empty() ? lhs->args[0].get() : lhs->right.get();
    if (!lhs->optional && lhs->receiver && lhs->receiver->kind == "local") {
      if (const auto *sv = lookupSmallVec(lhs->receiver->name)) {
        LocalSlot vSlot = rootVal(v, sv->elemTy);
        BoxedVal idxV = lowerExpr(idxExpr);
        if (isTerminated()) return;
        mlir::Value idx32 = mb.payToI32(idxV.pay);
        BoxedVal liveV = loadSlot(vSlot);
        BoxedVal sp = loadSlot(sv->spillSlot);
        auto isInline = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                                    sp.tag, mb.cI16(TAG_UNDEF));
        auto *inlB = createBlock();
        auto *heapB = createBlock();
        auto *mergeB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), isInline, inlB, heapB);
        mb.b.setInsertionPointToStart(inlB);
        mlir::Value curLen = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, sv->lenAlloca);
        auto inBounds = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, idx32, curLen);
        auto *okB = createBlock();
        auto *trapB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), inBounds, okB, trapB);
        mb.b.setInsertionPointToStart(trapB);
        emitSetTrap(RT_TRAP_BOUNDS);
        mb.b.setInsertionPointToStart(okB);
        auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, sv->inlineBufPtr,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{idx32});
        mb.storeTsfgVal(ep, liveV);
        mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
        mb.b.setInsertionPointToStart(heapB);
        emitArraySetSlot(sv->spillSlot, idx32, liveV);
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
        mb.b.setInsertionPointToStart(mergeB);
        return;
      }
    }
    int64_t elidedOff = 0;
    if (const auto *elided = findElidedViewAccess(lhs->receiver.get(), idxExpr, elidedOff)) {
      mlir::Value idx32 = (elidedOff < 0) ? mb.payToI32(lowerExpr(idxExpr).pay)
                                          : emitElidedIndexI32(*elided, elidedOff);
      if (!isTerminated()) emitElidedSpanSet(*elided, idx32, v, lhs->type);
      return;
    }
    if (!activeScratchSpanPtrs.empty() && lhs->receiver && lhs->receiver->kind == "local") {
      std::string fastRecvTy = stripNullish(lhs->receiver->type);
      if (isScratchSpanType(fastRecvTy)) {
        if (const auto *vb = lookupBinding(lhs->receiver->name); vb && vb->bindingId != kInvalidBindingId) {
          auto cit = activeScratchSpanPtrs.find(vb->bindingId);
          if (cit != activeScratchSpanPtrs.end()) {
            const auto cs = cit->second;
            BoxedVal idx = lowerExpr(idxExpr);
            if (isTerminated()) return;
            std::string idxTy = idxExpr ? idxExpr->type : "";
            mlir::Value idx32 = (idxTy == "u32" || idxTy == "u16" || idxTy == "u8" ||
                                 idxTy == "i32" || idxTy == "i16" || idxTy == "i8")
                                    ? mb.payToI32(idx.pay)
                                    : mb.payToI32(idx.pay);
            if (idxTy != "u32" && idxTy != "u16" && idxTy != "u8" &&
                idxTy != "i32" && idxTy != "i16" && idxTy != "i8") {
              lowerScratchSpanSet(*this, loadSlot(*lookupLocal(lhs->receiver->name)), idx, v, fastRecvTy, idxTy);
              return;
            }
            setCurrentDebugLoc(lhs->span);
            emitCachedScratchStore(*this, cs, idx32, v);
            return;
          }
        }
      }
    }
    LocalSlot vSlot, recvSlot;
    vSlot = rootVal(v);
    BoxedVal recv = lowerExpr(lhs->receiver.get());
    if (isTerminated()) return;
    recvSlot = rootVal(recv);
    BoxedVal idx = lowerExpr(idxExpr);
    if (isTerminated()) return;
    {
      v = loadSlot(vSlot);
      recv = loadSlot(recvSlot);
      std::string recvBaseTy = lhs->receiver ? stripNullish(lhs->receiver->type) : "";
      std::string idxTy = idxExpr ? idxExpr->type : "";
      if (isScratchSpanType(recvBaseTy)) {
        lowerScratchSpanSet(*this, recv, idx, v, recvBaseTy, idxTy);
        return;
      }
      auto idx32 = mb.payToI32(idx.pay);
      bool isSp = isSpanType(recvBaseTy);
      uint32_t pk = (!isSp && !isUnionType(recvBaseTy) && isArrayType(recvBaseTy))
                        ? arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(recvBaseTy), mb.prog)
                        : 0u;
      if (mb.useLinuxX64FastIntrinsics() && pk >= 1u) {
        auto [lo, hi] = mb.packSysvTsfgVal(v);
        mb.callVoid("__tsfg_rt_packed_arr_set",
                    {engArg, mb.payToPtr(recv.pay), idx32, mb.cI32(static_cast<int32_t>(pk)), lo, hi});
        emitCheckTrapOrExc();
        return;
      }
      const char *setSym = isSp ? "tsfg_rt_span_set" : "tsfg_rt_array_set";
      if (mb.useSret) {
        mb.storeTsfgVal(tmpValBuf, v);
        mb.callVoid(setSym, {engArg, mb.payToPtr(recv.pay), idx32, tmpValBuf});
      } else {
        auto [lo, hi] = mb.packSysvTsfgVal(v);
        mb.callVoid(setSym, {engArg, mb.payToPtr(recv.pay), idx32, lo, hi});
      }
      emitCheckTrapOrExc();
    }
  }
}

void FnLowerer::runFinallyDownTo(size_t targetDepth) {
  size_t releasedDownTo = spanScopes.size();
  for (size_t i = tryStack.size(); i-- > targetDepth;) {
    const auto &tc = tryStack[i];
    if (tc.scopeDepth < releasedDownTo && !isTerminated()) {
      for (size_t d = releasedDownTo; d-- > tc.scopeDepth;) {
        if (d < byteViewScopes.size() && !byteViewScopes[d].empty()) {
          emitReleaseByteViewsList(*this, byteViewScopes[d], false);
        }
        if (!spanScopes[d].empty()) emitReleaseSpansList(spanScopes[d], false);
      }
      releasedDownTo = tc.scopeDepth;
    }
    if (tc.hasScratchMark && !isTerminated()) {
      emitScratchRewindMarkSlot(*this, tc.scratchMarkSlot);
    }
    const auto *fin = tc.finallyStmts;
    if (fin && !fin->empty() && !isTerminated()) {
      auto saved = tryStack;
      tryStack.resize(i);
      pushScope();
      FnLowerer::lowerStmts(*fin);
      popScope();
      tryStack = std::move(saved);
    }
  }
}

bool FnLowerer::isLoopStmtKind(llvm::StringRef k) {
  return k == "while" || k == "do_while" || k == "for" || k == "for_of" || k == "ecs_for_query";
}

bool FnLowerer::wrapsLoopChain(const HirStmt &s) {
  const HirStmt *cur = &s;
  while (cur->kind == "labeled" && cur->body.size() == 1) {
    cur = &cur->body[0];
    if (isLoopStmtKind(cur->kind)) return true;
  }
  return false;
}

std::vector<std::string> FnLowerer::takeLoopLabels(const std::string &ownLabel) {
  std::vector<std::string> outLabels = std::move(pendingContinueLabels);
  pendingContinueLabels.clear();
  if (!ownLabel.empty()) {
    if (std::find(outLabels.begin(), outLabels.end(), ownLabel) == outLabels.end()) {
      outLabels.push_back(ownLabel);
    }
  }
  return outLabels;
}

void FnLowerer::lowerStmt(const HirStmt &s) {
  if (isTerminated() && s.kind != "coro_label") return;
  setCurrentDebugLoc(s.span);
  if (s.kind != "labeled" && !isLoopStmtKind(s.kind)) {
    pendingContinueLabels.clear();
  }

  if (s.kind == "var") {
    llvm::StringRef savedArrHint = pendingArrayLitTargetType;
    if (s.expr && s.expr->kind == "array_lit") pendingArrayLitTargetType = s.type;
    BoxedVal initV = s.expr ? emitObjCloneIfValue(lowerExpr(s.expr.get()), s.type, s.expr.get())
                            : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
    pendingArrayLitTargetType = savedArrHint;
    if (isTerminated()) return;
    if (s.captured && s.envSlot >= 0) {
      emitEnvStore(0, s.envSlot, initV, true);
    } else {
      auto slot = allocLocalSlot(s.type);
      storeSlot(slot, initV);
      scopes.back()[s.name] = slot;
    }
    recordLocalBinding(s.name, s.type, !s.mutableVar, s.captured || s.envSlot >= 0, s.expr.get());
    return;
  }
  if (s.kind == "fuel_tick") {
    emitFuelCheck(1);
    return;
  }
  if (s.kind == "expr") {
    lowerExpr(s.expr.get());
    return;
  }
  if (s.kind == "return") {
    if (directUnboxedVmBridge && directVregRetSlots > 0) {
      if (s.expr) {
        evalAndStoreDirectUnboxedVecReturn(*this, s.expr.get(), directOutVregAlloca,
                                           directVregRetSlots, fn.returnType);
      }
      if (isTerminated()) return;
      if (!tryStack.empty() || hasSpansAbove(0)) {
        FnLowerer::runFinallyDownTo(0);
        if (isTerminated()) return;
        emitSpanReleases();
      }
      mlir::cf::BranchOp::create(mb.b, loc(), normalExitBlk ? normalExitBlk : exitBlk);
      return;
    }
    BoxedVal rv = s.expr ? emitObjCloneIfValue(lowerExpr(s.expr.get()), fn.returnType, s.expr.get())
                         : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
    if (isTerminated()) return;
    if (!tryStack.empty() || hasSpansAbove(0)) {
      LocalSlot rvSlot = rootVal(rv, fn.returnType);
      FnLowerer::runFinallyDownTo(0);
      if (isTerminated()) return;
      emitSpanReleases();
      mb.storeTsfgVal(outValPtr, loadSlot(rvSlot));
    } else {
      mb.storeTsfgVal(outValPtr, rv);
    }
    mlir::cf::BranchOp::create(mb.b, loc(), normalExitBlk ? normalExitBlk : exitBlk);
    return;
  }
  if (s.kind == "throw") {
    BoxedVal v = lowerExpr(s.expr.get());
    if (isTerminated()) return;
    {
      if (mb.useSret) {
        mb.storeTsfgVal(tmpValBuf, v);
        mb.callVoid("tsfg_rt_throw", {engArg, tmpValBuf});
      } else {
        auto [lo, hi] = mb.packSysvTsfgVal(v);
        mb.callVoid("tsfg_rt_throw", {engArg, lo, hi});
      }
    }
    mlir::Block *dest = exitBlk;
    size_t targetDepth = 0;
    for (auto it = tryStack.rbegin(); it != tryStack.rend(); ++it) {
      if (it->catchBlk) { dest = it->catchBlk; targetDepth = it->scopeDepth; break; }
    }
    emitReleaseSpansDownTo(targetDepth);
    mlir::cf::BranchOp::create(mb.b, loc(), dest);
    return;
  }
  if (s.kind == "labeled" && wrapsLoopChain(s)) {
    if (!s.label.empty()) pendingContinueLabels.push_back(s.label);
    FnLowerer::lowerStmt(s.body[0]);
    pendingContinueLabels.clear();
    return;
  }
  if (s.kind == "block" || s.kind == "labeled") {
    pendingContinueLabels.clear();
    bool isBreakable = (s.kind == "labeled" || !s.label.empty());
    mlir::Block *endB = isBreakable ? createBlock() : nullptr;
    if (endB) {
      std::vector<std::string> lbls;
      if (!s.label.empty()) lbls.push_back(s.label);
      loopStack.push_back({std::move(lbls), nullptr, endB, tryStack.size(), spanScopes.size()});
    }
    pushScope();
    FnLowerer::lowerStmts(s.body);
    popScope();
    if (endB) {
      loopStack.pop_back();
      if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), endB);
      mb.b.setInsertionPointToStart(endB);
    }
    return;
  }
  if (s.kind == "if") {
    mlir::Value cond = toCondI1(lowerExpr(s.cond.get()));
    if (isTerminated()) return;
    auto *thenB = createBlock();
    auto *elseB = s.elseStmts.empty() ? nullptr : createBlock();
    auto *mergeB = createBlock();
    mlir::cf::CondBranchOp::create(mb.b, loc(), cond, thenB, elseB ? elseB : mergeB);
    mb.b.setInsertionPointToStart(thenB);
    pushScope();
    FnLowerer::lowerStmts(s.thenStmts);
    popScope();
    if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
    if (elseB) {
      mb.b.setInsertionPointToStart(elseB);
      pushScope();
      FnLowerer::lowerStmts(s.elseStmts);
      popScope();
      if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
    }
    mb.b.setInsertionPointToStart(mergeB);
    return;
  }
  if (s.kind == "while" || s.kind == "for" || s.kind == "do_while") {
    auto loopLabels = takeLoopLabels(s.label);
    if (s.kind == "for" && tryLowerUnitStrideForLoop(s, loopLabels)) {
      return;
    }
    pushScope();
    if (s.kind == "for" && s.freshEnv) emitCloneOwnEnv();
    if (s.kind == "for" && s.init) lowerStmt(*s.init);
    auto *hdrB = createBlock();
    auto *bodyB = createBlock();
    auto *stepB = createBlock();
    auto *exitLoopB = createBlock();
    if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), s.kind == "do_while" ? bodyB : hdrB);

    mb.b.setInsertionPointToStart(hdrB);
    if (s.kind != "do_while") emitFuelCheck(2);
    if (s.cond) {
      mlir::Value c = toCondI1(lowerExpr(s.cond.get()));
      if (!isTerminated()) mlir::cf::CondBranchOp::create(mb.b, loc(), c, bodyB, exitLoopB);
    } else {
      mlir::cf::BranchOp::create(mb.b, loc(), bodyB);
    }

    loopStack.push_back({std::move(loopLabels), stepB, exitLoopB, tryStack.size(), spanScopes.size()});
    mb.b.setInsertionPointToStart(bodyB);
    if (s.kind == "do_while") emitFuelCheck(2);
    if ((s.kind == "while" || s.kind == "do_while") && s.freshEnv) emitCloneOwnEnv();
    pushScope();
    FnLowerer::lowerStmts(s.body);
    popScope();
    if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), stepB);
    loopStack.pop_back();

    mb.b.setInsertionPointToStart(stepB);
    if (s.kind == "for" && s.freshEnv) emitCloneOwnEnv();
    if (s.update) lowerExpr(s.update.get());
    if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

    mb.b.setInsertionPointToStart(exitLoopB);
    popScope();
    return;
  }
  if (s.kind == "for_of") {
    auto loopLabels = takeLoopLabels(s.label);
    pushScope();
    BoxedVal iterable = lowerExpr(s.expr.get());
    if (isTerminated()) { popScope(); return; }
    std::string iterTy = s.expr ? stripNullish(s.expr->type) : "";
    const bool directInPlaceSet = isSetType(iterTy) && !isUnionType(iterTy) &&
                                  !mb.progHasSetDeleteOrClear &&
                                  !(s.expr && mayBeNullishAot(s.expr->type));
    if (directInPlaceSet) {
      std::string setElemTy = unwrapGenericArg(iterTy, "Set<");
      const bool isI32Set = (setElemTy == "i32" || setElemTy == "i16" || setElemTy == "i8");
      auto setSlot = allocLocalSlot(iterTy);
      storeSlot(setSlot, iterable);
      auto idxSlot = allocLocalSlot("i32");
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
      auto len32 = mb.callRet("tsfg_rt_set_size", mb.i32Ty, {mb.payToPtr(iterable.pay)});
      auto lenSlot = allocLocalSlot("i32");
      storeSlot(lenSlot, {mb.cI16(TAG_I32), mb.i32ToPay(len32)});

      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *stepB = createBlock();
      auto *exitLoopB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto curIdx = mb.payToI32(loadSlot(idxSlot).pay);
      auto curLen = mb.payToI32(loadSlot(lenSlot).pay);
      auto hasMore = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, curIdx, curLen);
      mlir::cf::CondBranchOp::create(mb.b, loc(), hasMore, bodyB, exitLoopB);

      loopStack.push_back({std::move(loopLabels), stepB, exitLoopB, tryStack.size(), spanScopes.size()});
      mb.b.setInsertionPointToStart(bodyB);
      if (s.freshEnv) emitCloneOwnEnv();
      pushScope();
      auto curSetPtr = mb.payToPtr(loadSlot(setSlot).pay);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto ci2 = mlir::arith::ShLIOp::create(mb.b, loc(), ci, mb.cI32(1));
      auto ci2p1 = mlir::arith::OrIOp::create(mb.b, loc(), ci2, mb.cI32(1));
      const char *setGetScSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_get_scalar_gc112" : "tsfg_rt_obj_get_scalar";
      const char *setGetRefSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_get_ref_gc112" : "tsfg_rt_obj_get_ref";
      BoxedVal elemV;
      if (isI32Set) {
        auto pay = mb.callRet(setGetScSym, mb.i64Ty, {curSetPtr, ci2p1});
        elemV = {mb.cI16(TAG_I32), pay};
      } else {
        auto t64 = mb.callRet(setGetScSym, mb.i64Ty, {curSetPtr, ci2});
        auto pay = mb.callRet(setGetScSym, mb.i64Ty, {curSetPtr, ci2p1});
        auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
        auto isRef = mb.isGcPtrTag(tag);
        auto refPtr = mb.callRet(setGetRefSym, mb.ptrTy, {curSetPtr, ci});
        auto finalPay = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay);
        elemV = {tag, finalPay};
      }
      if (s.captured && s.envSlot >= 0) {
        emitEnvStore(0, s.envSlot, elemV, true);
      } else if (!s.name.empty()) {
        auto vSlot = allocLocalSlot(s.type);
        storeSlot(vSlot, elemV);
        scopes.back()[s.name] = vSlot;
      }
      if (!s.name.empty()) {
        recordLocalBinding(s.name, s.type, false, s.captured || s.envSlot >= 0, nullptr);
      }
      FnLowerer::lowerStmts(s.body);
      popScope();
      if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), stepB);
      loopStack.pop_back();

      mb.b.setInsertionPointToStart(stepB);
      auto nextI = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextI)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

      mb.b.setInsertionPointToStart(exitLoopB);
      popScope();
      return;
    }
    bool isColl = isMapType(iterTy) || isSetType(iterTy);
    if (isColl) {
      auto arrPtr = mb.callRet(isMapType(iterTy) ? "tsfg_rt_map_entries" : "tsfg_rt_set_values",
                               mb.ptrTy, {engArg, mb.payToPtr(iterable.pay)});
      emitCheckTrapOrExc();
      iterable = {mb.cI16(TAG_ARRAY), mb.ptrToPay(arrPtr)};
    }
    auto iterSlot = allocLocalSlot(isColl ? "Array<unknown>" : (s.expr ? s.expr->type : ""));
    storeSlot(iterSlot, iterable);
    auto idxSlot = allocLocalSlot("i32");
    storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
    auto lenSlot = allocLocalSlot("i32");
    bool isScSp = s.expr && isScratchSpanType(iterTy);
    bool isSp = s.expr && isSpanType(iterTy);
    uint32_t pk = (!isColl && !isScSp && !isSp && !isUnionType(iterTy) && isArrayType(iterTy))
                      ? arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(iterTy), mb.prog)
                      : 0u;
    mlir::Value len32;
    {
      if (isScSp) {
        len32 = lowerScratchSpanLen(*this, iterable);
      } else if (isSp) {
        len32 = mb.callRet("tsfg_rt_span_len", mb.i32Ty, {engArg, mb.payToPtr(iterable.pay)});
        emitCheckTrapOrExc();
      } else {
        len32 = mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(iterable.pay)});
      }
    }
    storeSlot(lenSlot, {mb.cI16(TAG_I32), mb.i32ToPay(len32)});

    auto *hdrB = createBlock();
    auto *bodyB = createBlock();
    auto *stepB = createBlock();
    auto *exitLoopB = createBlock();
    mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

    mb.b.setInsertionPointToStart(hdrB);
    emitFuelCheck(2);
    auto curIdx = mb.payToI32(loadSlot(idxSlot).pay);
    auto curLen = mb.payToI32(loadSlot(lenSlot).pay);
    auto hasMore = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, curIdx, curLen);
    mlir::cf::CondBranchOp::create(mb.b, loc(), hasMore, bodyB, exitLoopB);

    loopStack.push_back({std::move(loopLabels), stepB, exitLoopB, tryStack.size(), spanScopes.size()});
    mb.b.setInsertionPointToStart(bodyB);
    if (s.freshEnv) emitCloneOwnEnv();
    pushScope();
    BoxedVal curIt = loadSlot(iterSlot);
    auto ci = mb.payToI32(loadSlot(idxSlot).pay);
    BoxedVal elemV;
    if (isScSp) {
      elemV = lowerScratchSpanGet(*this, curIt, {mb.cI16(TAG_U32), mb.i32ToPay(ci)}, iterTy, "u32");
    } else if (mb.useLinuxX64FastIntrinsics() && pk >= 1u) {
      auto pair = mb.callRet("__tsfg_rt_packed_arr_get", mb.sysvPairTy,
                             {engArg, mb.payToPtr(curIt.pay), ci, mb.cI32(static_cast<int32_t>(pk))});
      emitCheckTrapOrExc();
      elemV = mb.unpackSysvTsfgVal(pair);
    } else {
      mlir::Value targetPtr = mb.payToPtr(curIt.pay);
      const char *getSym = isSp ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
      if (mb.useSret) {
        mb.callVoid(getSym, {tmpValBuf, engArg, targetPtr, ci});
        emitCheckTrapOrExc();
        elemV = mb.loadTsfgVal(tmpValBuf);
      } else {
        auto pair = mb.callRet(getSym, mb.sysvPairTy, {engArg, targetPtr, ci});
        emitCheckTrapOrExc();
        elemV = mb.unpackSysvTsfgVal(pair);
      }
    }
    if (s.captured && s.envSlot >= 0) {
      emitEnvStore(0, s.envSlot, elemV, true);
    } else if (!s.name.empty()) {
      auto vSlot = allocLocalSlot(s.type);
      storeSlot(vSlot, elemV);
      scopes.back()[s.name] = vSlot;
    }
    if (!s.name.empty()) {
      recordLocalBinding(s.name, s.type, false, s.captured || s.envSlot >= 0, nullptr);
    }
    for (size_t k = 0; k < s.iterVars.size(); ++k) {
      if (s.iterVars[k].empty() || s.iterVars[k] == s.name) continue;
      std::string itTy = (k < s.iterTypes.size()) ? s.iterTypes[k] : "";
      recordLocalBinding(s.iterVars[k], itTy, false, s.captured || s.envSlot >= 0, nullptr);
    }
    FnLowerer::lowerStmts(s.body);
    popScope();
    if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), stepB);
    loopStack.pop_back();

    mb.b.setInsertionPointToStart(stepB);
    auto nextI = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
    storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextI)});
    mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

    mb.b.setInsertionPointToStart(exitLoopB);
    popScope();
    return;
  }
  if (s.kind == "ecs_for_query") {
    pendingContinueLabels.clear();
    auto pfOp = TsfgParallelForOp::create(mb.b, loc(), mlir::TypeRange{}, mlir::ValueRange{engArg});
    pfOp->setAttr("system_name", mb.b.getStringAttr(fn.name));
    return;
  }
  if (s.kind == "break" || s.kind == "continue") {
    const bool isCont = (s.kind == "continue");
    size_t idx = SIZE_MAX;
    for (size_t i = loopStack.size(); i-- > 0;) {
      if (isCont && !loopStack[i].continueBlk) continue;
      if (!s.label.empty()) {
        if (loopStack[i].hasLabel(s.label)) { idx = i; break; }
      } else {
        idx = i;
        break;
      }
    }
    if (idx != SIZE_MAX) {
      FnLowerer::runFinallyDownTo(loopStack[idx].finallyDepth);
      emitReleaseSpansDownTo(loopStack[idx].scopeDepth);
      if (!isTerminated()) {
        mlir::Block *dest = isCont ? loopStack[idx].continueBlk : loopStack[idx].breakBlk;
        if (dest) mlir::cf::BranchOp::create(mb.b, loc(), dest);
      }
    } else {
      mb.error = "[unified-aot-cf] unresolved " + s.kind +
                 (s.label.empty() ? " target" : (" label '" + s.label + "'"));
    }
    return;
  }
  if (s.kind == "switch") {
    LocalSlot discSlot = rootVal(lowerExpr(s.expr.get()), s.expr ? s.expr->type : "");
    auto *endB = createBlock();
    std::vector<std::string> swLabels;
    if (!s.label.empty()) swLabels.push_back(s.label);
    loopStack.push_back({std::move(swLabels), nullptr, endB, tryStack.size(), spanScopes.size()});
    std::vector<mlir::Block *> caseBlks(s.cases.size());
    for (size_t i = 0; i < s.cases.size(); ++i) caseBlks[i] = createBlock();
    mlir::Block *defBlk = endB;
    for (size_t i = 0; i < s.cases.size(); ++i) {
      if (!s.cases[i].test) { defBlk = caseBlks[i]; continue; }
      BoxedVal tv = lowerExpr(s.cases[i].test.get());
      auto eq = toCondI1(emitBinary("===", "bool", s.expr ? s.expr->type : "", s.cases[i].test->type, loadSlot(discSlot), tv));
      auto *nextCmp = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), eq, caseBlks[i], nextCmp);
      mb.b.setInsertionPointToStart(nextCmp);
    }
    mlir::cf::BranchOp::create(mb.b, loc(), defBlk);
    for (size_t i = 0; i < s.cases.size(); ++i) {
      mb.b.setInsertionPointToStart(caseBlks[i]);
      pushScope();
      FnLowerer::lowerStmts(s.cases[i].body);
      popScope();
      if (!isTerminated()) {
        mlir::cf::BranchOp::create(mb.b, loc(), (i + 1 < s.cases.size()) ? caseBlks[i + 1] : endB);
      }
    }
    loopStack.pop_back();
    mb.b.setInsertionPointToStart(endB);
    return;
  }
  if (s.kind == "scratch_scope") {
    lowerScratchScopeStmt(*this, s);
    return;
  }
  if (s.kind == "try") {
    bool hasFin = !s.finallyBody.empty();
    auto *catchBlk = s.hasCatch ? createBlock() : (hasFin ? createBlock() : nullptr);
    auto *afterBlk = createBlock();

    tryStack.push_back({catchBlk, hasFin ? &s.finallyBody : nullptr, spanScopes.size()});
    pushScope();
    FnLowerer::lowerStmts(s.body);
    popScope();
    tryStack.pop_back();

    if (!isTerminated()) {
      if (hasFin) { pushScope(); lowerStmts(s.finallyBody); popScope(); }
      if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), afterBlk);
    }

    auto emitTakeExc = [&]() -> BoxedVal {
      if (mb.useSret) {
        mb.callVoid("tsfg_rt_take_exc", {tmpValBuf, engArg});
        return mb.loadTsfgVal(tmpValBuf);
      }
      return mb.unpackSysvTsfgVal(mb.callRet("tsfg_rt_take_exc", mb.sysvPairTy, {engArg}));
    };
    auto emitRestoreExc = [&](BoxedVal v) {
      {
        if (mb.useSret) {
          mb.storeTsfgVal(tmpValBuf, v);
          mb.callVoid("tsfg_rt_throw", {engArg, tmpValBuf});
        } else {
          auto [lo, hi] = mb.packSysvTsfgVal(v);
          mb.callVoid("tsfg_rt_throw", {engArg, lo, hi});
        }
      }
    };

    if (s.hasCatch && catchBlk) {
      mb.b.setInsertionPointToStart(catchBlk);
      BoxedVal excVal = emitTakeExc();
      auto *rethrowFinBlk = hasFin ? createBlock() : nullptr;
      if (hasFin) tryStack.push_back({rethrowFinBlk, &s.finallyBody, spanScopes.size()});
      pushScope();
      if (s.captured && s.envSlot >= 0) {
        emitEnvStore(0, s.envSlot, excVal, true);
      } else if (!s.catchVar.empty()) {
        auto cSlot = allocLocalSlot(s.catchType);
        storeSlot(cSlot, excVal);
        scopes.back()[s.catchVar] = cSlot;
      }
      if (!s.catchVar.empty()) {
        recordLocalBinding(s.catchVar, s.catchType, false, s.captured || s.envSlot >= 0, nullptr);
      }
      FnLowerer::lowerStmts(s.catchBody);
      popScope();
      if (hasFin) tryStack.pop_back();
      if (!isTerminated()) {
        if (hasFin) { pushScope(); lowerStmts(s.finallyBody); popScope(); }
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), afterBlk);
      }
      if (rethrowFinBlk) {
        mb.b.setInsertionPointToStart(rethrowFinBlk);
        BoxedVal pendingExc = emitTakeExc();
        auto savedExcSlot = allocLocalSlot("unknown");
        storeSlot(savedExcSlot, pendingExc);
        pushScope();
        FnLowerer::lowerStmts(s.finallyBody);
        popScope();
        if (!isTerminated()) {
          emitRestoreExc(loadSlot(savedExcSlot));
          mlir::Block *outerDest = exitBlk;
          size_t outerDepth = 0;
          for (auto it = tryStack.rbegin(); it != tryStack.rend(); ++it) {
            if (it->catchBlk) { outerDest = it->catchBlk; outerDepth = it->scopeDepth; break; }
          }
          emitReleaseSpansDownTo(outerDepth);
          mlir::cf::BranchOp::create(mb.b, loc(), outerDest);
        }
      }
    } else if (hasFin && catchBlk) {
      mb.b.setInsertionPointToStart(catchBlk);
      BoxedVal pendingExc = emitTakeExc();
      auto savedExcSlot = allocLocalSlot("unknown");
      storeSlot(savedExcSlot, pendingExc);
      pushScope();
      FnLowerer::lowerStmts(s.finallyBody);
      popScope();
      if (!isTerminated()) {
        emitRestoreExc(loadSlot(savedExcSlot));
        mlir::Block *outerDest = exitBlk;
        size_t outerDepth = 0;
        for (auto it = tryStack.rbegin(); it != tryStack.rend(); ++it) {
          if (it->catchBlk) { outerDest = it->catchBlk; outerDepth = it->scopeDepth; break; }
        }
        emitReleaseSpansDownTo(outerDepth);
        mlir::cf::BranchOp::create(mb.b, loc(), outerDest);
      }
    }

    mb.b.setInsertionPointToStart(afterBlk);
    return;
  }
  if (s.kind == "coro_label") {
    mlir::Block *lblBlk = getOrCreateCoroBlock(s.label);
    if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), lblBlk);
    mb.b.setInsertionPointToStart(lblBlk);
    return;
  }
  if (s.kind == "coro_goto") {
    mlir::cf::BranchOp::create(mb.b, loc(), getOrCreateCoroBlock(s.label));
    return;
  }
  if (s.kind == "coro_cond_br") {
    mlir::Value cond = toCondI1(lowerExpr(s.cond.get()));
    if (!isTerminated()) {
      mlir::cf::CondBranchOp::create(mb.b, loc(), cond,
                                     getOrCreateCoroBlock(s.label),
                                     getOrCreateCoroBlock(s.name));
    }
    return;
  }
  if (s.kind == "coro_trap") {
    emitSetTrap(s.envSlot > 0 ? s.envSlot : RT_TRAP_INVALID_HANDLE);
    return;
  }
  if (s.kind == "coro_env_load") {
    BoxedVal envV = lowerExpr(s.expr.get());
    if (ownEnvLocal.payPtr && !isTerminated()) {
      storeSlot(ownEnvLocal, {mb.cI16(TAG_REF), envV.pay});
    }
    return;
  }
  if (s.kind == "coro_clone_env") {
    emitCloneOwnEnv();
    return;
  }
  if (s.kind == "coro_dispatch") {
    BoxedVal discV = lowerExpr(s.expr.get());
    if (isTerminated()) return;
    mlir::Value disc32 = mb.payToI32(discV.pay);
    auto *afterBlk = createBlock();
    llvm::SmallVector<int32_t, 16> caseVals;
    llvm::SmallVector<mlir::Block *, 16> caseBlocks;
    llvm::SmallVector<mlir::ValueRange, 16> caseOperands;
    for (const auto &c : s.cases) {
      if (!c.test) continue;
      caseVals.push_back(static_cast<int32_t>(parseInt64Val(c.test->intVal)));
      caseBlocks.push_back(createBlock());
      caseOperands.push_back({});
    }
    mlir::cf::SwitchOp::create(mb.b, loc(), disc32, afterBlk, mlir::ValueRange{},
                               caseVals, caseBlocks, caseOperands);
    size_t bi = 0;
    for (const auto &c : s.cases) {
      if (!c.test) continue;
      mb.b.setInsertionPointToStart(caseBlocks[bi++]);
      pushScope();
      FnLowerer::lowerStmts(c.body);
      popScope();
      if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), afterBlk);
    }
    mb.b.setInsertionPointToStart(afterBlk);
    return;
  }
  mb.error = "[unified-mlir-unsupported-stmt] unknown HIR stmt kind '" + s.kind + "'";
}


namespace {

bool stmtTreeMayAllocOrRewindScratchExpr(const HirExpr *e, const HirProgram &prog) {
  if (!e) return false;
  if (e->kind == "scratch_op") return true;
  if (e->kind == "call_indirect" || e->kind == "opt_call") return true;
  if (e->kind == "call" || e->kind == "method_call" || e->kind == "super_method" || e->kind == "new") {
    if (llvm::StringRef(e->target).starts_with("extern:")) return true;
    const HirFunction *cf = prog.findFunction(e->target);
    if (!cf) return true;
    bool hasNoAlloc = false;
    for (const auto &mk : cf->markers) {
      if (mk == "no_alloc" || mk == "@no_alloc") { hasNoAlloc = true; break; }
    }
    if (!hasNoAlloc) return true;
  }
  if (stmtTreeMayAllocOrRewindScratchExpr(e->left.get(), prog)) return true;
  if (stmtTreeMayAllocOrRewindScratchExpr(e->right.get(), prog)) return true;
  if (stmtTreeMayAllocOrRewindScratchExpr(e->cond.get(), prog)) return true;
  if (stmtTreeMayAllocOrRewindScratchExpr(e->thenExpr.get(), prog)) return true;
  if (stmtTreeMayAllocOrRewindScratchExpr(e->elseExpr.get(), prog)) return true;
  if (stmtTreeMayAllocOrRewindScratchExpr(e->receiver.get(), prog)) return true;
  for (const auto &a : e->args) if (stmtTreeMayAllocOrRewindScratchExpr(a.get(), prog)) return true;
  for (const auto &p : e->props) if (stmtTreeMayAllocOrRewindScratchExpr(p.value.get(), prog)) return true;
  return false;
}

bool stmtTreeMayAllocOrRewindScratchStmt(const HirStmt &s, const HirProgram &prog) {
  if (s.kind == "scratch_scope") return true;
  if (stmtTreeMayAllocOrRewindScratchExpr(s.expr.get(), prog)) return true;
  if (stmtTreeMayAllocOrRewindScratchExpr(s.cond.get(), prog)) return true;
  if (stmtTreeMayAllocOrRewindScratchExpr(s.update.get(), prog)) return true;
  if (s.init && stmtTreeMayAllocOrRewindScratchStmt(*s.init, prog)) return true;
  for (const auto &x : s.thenStmts) if (stmtTreeMayAllocOrRewindScratchStmt(x, prog)) return true;
  for (const auto &x : s.elseStmts) if (stmtTreeMayAllocOrRewindScratchStmt(x, prog)) return true;
  for (const auto &x : s.body) if (stmtTreeMayAllocOrRewindScratchStmt(x, prog)) return true;
  for (const auto &x : s.catchBody) if (stmtTreeMayAllocOrRewindScratchStmt(x, prog)) return true;
  for (const auto &x : s.finallyBody) if (stmtTreeMayAllocOrRewindScratchStmt(x, prog)) return true;
  for (const auto &cs : s.cases) {
    if (stmtTreeMayAllocOrRewindScratchExpr(cs.test.get(), prog)) return true;
    for (const auto &x : cs.body) if (stmtTreeMayAllocOrRewindScratchStmt(x, prog)) return true;
  }
  return false;
}

bool checkSmallVecEscapesExpr(const HirExpr *e, llvm::StringRef varName);

bool isAllowedSmallVecParentExpr(const HirExpr *e, llvm::StringRef varName) {
  if (!e) return false;
  if (e->kind == "prop_get" && !e->optional && e->target.empty() && e->name == "length" &&
      e->receiver && e->receiver->kind == "local" && e->receiver->name == varName) {
    return true;
  }
  if (e->kind == "arr_op" && !e->optional && e->receiver &&
      e->receiver->kind == "local" && e->receiver->name == varName) {
    if (e->op == "length" && e->args.empty()) return true;
    if (e->op == "pop" && e->args.empty()) return true;
    if (e->op == "push" && e->args.size() == 1 && e->args[0] && e->args[0]->kind != "spread") {
      return !checkSmallVecEscapesExpr(e->args[0].get(), varName);
    }
    return false;
  }
  if (e->kind == "elem_get" && !e->optional && e->receiver &&
      e->receiver->kind == "local" && e->receiver->name == varName) {
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : e->right.get();
    return idxE && !checkSmallVecEscapesExpr(idxE, varName);
  }
  if (e->kind == "elem_set" && !e->optional && (e->op.empty() || e->op == "=") &&
      e->receiver && e->receiver->kind == "local" && e->receiver->name == varName) {
    const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : e->left.get();
    const HirExpr *rhsE = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
    return idxE && rhsE && !checkSmallVecEscapesExpr(idxE, varName) &&
           !checkSmallVecEscapesExpr(rhsE, varName);
  }
  if (e->kind == "assign" && (e->op.empty() || e->op == "=") && e->left &&
      e->left->kind == "elem_get" && !e->left->optional && e->left->receiver &&
      e->left->receiver->kind == "local" && e->left->receiver->name == varName) {
    const HirExpr *idxE = !e->left->args.empty() ? e->left->args[0].get() : e->left->right.get();
    return idxE && e->right && !checkSmallVecEscapesExpr(idxE, varName) &&
           !checkSmallVecEscapesExpr(e->right.get(), varName);
  }
  return false;
}

bool checkSmallVecEscapesExpr(const HirExpr *e, llvm::StringRef varName) {
  if (!e) return false;
  if (isAllowedSmallVecParentExpr(e, varName)) return false;
  if (e->kind == "local" && e->name == varName) return true;
  if (e->kind == "env_var" && e->name == varName) return true;
  if (checkSmallVecEscapesExpr(e->left.get(), varName)) return true;
  if (checkSmallVecEscapesExpr(e->right.get(), varName)) return true;
  if (checkSmallVecEscapesExpr(e->cond.get(), varName)) return true;
  if (checkSmallVecEscapesExpr(e->thenExpr.get(), varName)) return true;
  if (checkSmallVecEscapesExpr(e->elseExpr.get(), varName)) return true;
  if (checkSmallVecEscapesExpr(e->receiver.get(), varName)) return true;
  for (const auto &a : e->args) if (checkSmallVecEscapesExpr(a.get(), varName)) return true;
  for (const auto &p : e->props) if (checkSmallVecEscapesExpr(p.value.get(), varName)) return true;
  return false;
}

bool checkSmallVecEscapesOrShadowedStmt(const HirStmt &s, llvm::StringRef varName) {
  if (s.freshEnv) return true;
  if ((s.kind == "var" || s.kind == "for_of") && s.name == varName) return true;
  for (const auto &iv : s.iterVars) if (iv == varName) return true;
  if (s.kind == "try" && s.hasCatch && s.catchVar == varName) return true;
  if (checkSmallVecEscapesExpr(s.expr.get(), varName)) return true;
  if (checkSmallVecEscapesExpr(s.cond.get(), varName)) return true;
  if (checkSmallVecEscapesExpr(s.update.get(), varName)) return true;
  if (s.init && checkSmallVecEscapesOrShadowedStmt(*s.init, varName)) return true;
  for (const auto &x : s.thenStmts) if (checkSmallVecEscapesOrShadowedStmt(x, varName)) return true;
  for (const auto &x : s.elseStmts) if (checkSmallVecEscapesOrShadowedStmt(x, varName)) return true;
  for (const auto &x : s.body) if (checkSmallVecEscapesOrShadowedStmt(x, varName)) return true;
  for (const auto &x : s.catchBody) if (checkSmallVecEscapesOrShadowedStmt(x, varName)) return true;
  for (const auto &x : s.finallyBody) if (checkSmallVecEscapesOrShadowedStmt(x, varName)) return true;
  for (const auto &cs : s.cases) {
    if (checkSmallVecEscapesExpr(cs.test.get(), varName)) return true;
    for (const auto &x : cs.body) if (checkSmallVecEscapesOrShadowedStmt(x, varName)) return true;
  }
  return false;
}

bool vecLocalMayEscapeBoxedExpr(const HirExpr *e, llvm::StringRef varName) {
  if (!e) return false;
  if (e->kind == "prop_get" && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->kind == "local" && e->receiver->name == varName) {
    return false;
  }
  if (e->kind == "vec_op") {
    for (const auto &a : e->args) {
      if (a && a->kind == "local" && a->name == varName) continue;
      if (vecLocalMayEscapeBoxedExpr(a.get(), varName)) return true;
    }
    return false;
  }
  if (e->kind == "local" && e->name == varName) return true;
  if (vecLocalMayEscapeBoxedExpr(e->left.get(), varName)) return true;
  if (vecLocalMayEscapeBoxedExpr(e->right.get(), varName)) return true;
  if (vecLocalMayEscapeBoxedExpr(e->cond.get(), varName)) return true;
  if (vecLocalMayEscapeBoxedExpr(e->thenExpr.get(), varName)) return true;
  if (vecLocalMayEscapeBoxedExpr(e->elseExpr.get(), varName)) return true;
  if (vecLocalMayEscapeBoxedExpr(e->receiver.get(), varName)) return true;
  for (const auto &a : e->args) if (vecLocalMayEscapeBoxedExpr(a.get(), varName)) return true;
  for (const auto &p : e->props) if (vecLocalMayEscapeBoxedExpr(p.value.get(), varName)) return true;
  return false;
}

bool vecLocalMayEscapeBoxedStmt(const HirStmt &s, llvm::StringRef varName, bool allowDirectReturn = false) {
  if (s.kind == "return" && allowDirectReturn && s.expr && s.expr->kind == "local" && s.expr->name == varName) {
    return false;
  }
  if (s.kind == "return" && allowDirectReturn && s.expr && s.expr->kind == "vec_op") {
    return vecLocalMayEscapeBoxedExpr(s.expr.get(), varName);
  }
  if (vecLocalMayEscapeBoxedExpr(s.expr.get(), varName)) return true;
  if (vecLocalMayEscapeBoxedExpr(s.cond.get(), varName)) return true;
  if (vecLocalMayEscapeBoxedExpr(s.update.get(), varName)) return true;
  if (s.init && vecLocalMayEscapeBoxedStmt(*s.init, varName, allowDirectReturn)) return true;
  for (const auto &x : s.thenStmts) if (vecLocalMayEscapeBoxedStmt(x, varName, allowDirectReturn)) return true;
  for (const auto &x : s.elseStmts) if (vecLocalMayEscapeBoxedStmt(x, varName, allowDirectReturn)) return true;
  for (const auto &x : s.body) if (vecLocalMayEscapeBoxedStmt(x, varName, allowDirectReturn)) return true;
  for (const auto &x : s.catchBody) if (vecLocalMayEscapeBoxedStmt(x, varName, allowDirectReturn)) return true;
  for (const auto &x : s.finallyBody) if (vecLocalMayEscapeBoxedStmt(x, varName, allowDirectReturn)) return true;
  for (const auto &cs : s.cases) {
    if (vecLocalMayEscapeBoxedExpr(cs.test.get(), varName)) return true;
    for (const auto &x : cs.body) if (vecLocalMayEscapeBoxedStmt(x, varName, allowDirectReturn)) return true;
  }
  return false;
}

} // namespace

bool fnNeedsMat4BoxInHotHost(const HirFunction &fn) {
  const bool allowDirectReturn = (wideVecVregSlotsForType(fn.returnType) > 0u);
  for (const auto &pm : fn.params) {
    if (wideVecVregSlotsForType(pm.type) != 4u) continue;
    if (pm.captured || pm.envSlot >= 0 || isVarAssignedOrCapturedInStmts(pm.name, fn.body)) {
      return true;
    }
    for (const auto &st : fn.body) {
      if (vecLocalMayEscapeBoxedStmt(st, pm.name, allowDirectReturn)) return true;
    }
  }
  return false;
}

void FnLowerer::lowerStmts(const std::vector<HirStmt> &stmts) {
  struct PendingScratchBind {
    LexicalBindingId bid;
    LocalSlot slot;
    std::string type;
    bool nonEscaping;
    bool isFreshAlloc;
    int32_t knownConstLen;
  };
  std::vector<PendingScratchBind> pendingScratchSpans;
  for (size_t i = 0; i < stmts.size(); ++i) {
    const HirStmt &s = stmts[i];

    // (a) Non-escaping local `const arr: T[] = [...]` -> 16-slot stack/frame_mem SmallVec!
    if (s.kind == "var" && !s.mutableVar && !s.captured && s.envSlot < 0 && !s.name.empty() &&
        !isUnionType(s.type) && isArrayType(s.type) &&
        s.expr && s.expr->kind == "array_lit" && s.expr->args.size() <= 8) {
      bool allNonSpread = true;
      for (const auto &el : s.expr->args) {
        if (!el || el->kind == "spread") { allNonSpread = false; break; }
      }
      bool escapes = !allNonSpread;
      for (size_t j = i + 1; !escapes && j < stmts.size(); ++j) {
        if (checkSmallVecEscapesOrShadowedStmt(stmts[j], s.name)) escapes = true;
      }
      if (!escapes) {
        setCurrentDebugLoc(s.span);
        std::string elemTy = unwrapArrayElemTypeAot(s.type);
        const uint32_t cap = mayHoldGcPtrTypeAot(elemTy) ? 6u : 16u;
        mlir::Value lenAlloca;
        mlir::Value inlineBuf;
        {
          mlir::OpBuilder::InsertionGuard ig(mb.b);
          mb.b.setInsertionPointToStart(entryBlk);
          lenAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
        }
        if (mayHoldGcPtrTypeAot(elemTy) && !noGcFastFrameActive && frameMemPtr &&
            nextFrameSlot + cap <= frameSlotCount) {
          inlineBuf = makeFrameSlotAt(nextFrameSlot, elemTy).valPtr;
          nextFrameSlot += cap;
        } else {
          mlir::OpBuilder::InsertionGuard ig(mb.b);
          mb.b.setInsertionPointToStart(entryBlk);
          inlineBuf = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(cap), 16);
        }
        LocalSlot spillSlot = allocLocalSlot(s.type);
        storeSlot(spillSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
        mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(0), lenAlloca);
        for (size_t k = 0; k < s.expr->args.size(); ++k) {
          BoxedVal ev = emitObjCloneIfValue(lowerExpr(s.expr->args[k].get()), elemTy, s.expr->args[k].get());
          if (isTerminated()) break;
          auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, inlineBuf,
                                              llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(k)});
          mb.storeTsfgVal(ep, ev);
          mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(static_cast<int32_t>(k + 1)), lenAlloca);
        }
        if (isTerminated()) break;
        SmallVecLocal sv;
        sv.inlineCap = cap;
        sv.lenAlloca = lenAlloca;
        sv.spillSlot = spillSlot;
        sv.inlineBufPtr = inlineBuf;
        sv.arrTy = s.type;
        sv.elemTy = elemTy;
        smallVecScopes.back()[s.name] = std::move(sv);
        recordLocalBinding(s.name, s.type, true, false, nullptr);
        continue;
      }
    }

    // (b) Immutable `const v: Vec2f | Vec3f | Vec4f | Quatf | Mat4f = ...` -> Unboxed SIMD SSA!
    if (s.kind == "var" && !s.mutableVar && !s.captured && s.envSlot < 0 && !s.name.empty() &&
        isVecMathType(s.type) && s.expr) {
      bool allowDirectRet = (directUnboxedVmBridge && directVregRetSlots > 0);
      bool mayEsc = false;
      for (size_t j = i + 1; !mayEsc && j < stmts.size(); ++j) {
        if (vecLocalMayEscapeBoxedStmt(stmts[j], s.name, allowDirectRet)) mayEsc = true;
      }
      setCurrentDebugLoc(s.span);
      if (tryBindUnboxedVecConstStmt(*this, s, mayEsc)) {
        if (isTerminated()) break;
        continue;
      }
    }

    FnLowerer::lowerStmt(s);
    if (isTerminated()) {
      while (i + 1 < stmts.size() && stmts[i + 1].kind != "coro_label") ++i;
      if (i + 1 >= stmts.size()) break;
    }

    // (c) Scope-level `{dataPtr, len32}` binding for `const sp = arena.allocSpan<T>(...)`
    //     when NO subsequent statement in `stmts` can allocate/grow/rewind the scratch arena!
    if (s.kind == "var" && !s.mutableVar && !s.captured && s.envSlot < 0 && !s.name.empty() &&
        isScratchSpanType(s.type) && s.expr && s.expr->kind == "scratch_op" &&
        (s.expr->op == "alloc_span" || s.expr->op == "alloc_read_span")) {
      const auto *vb = lookupBinding(s.name);
      const auto *sl = lookupLocal(s.name);
      bool escapes = false;
      for (size_t j = i + 1; !escapes && j < stmts.size(); ++j) {
        if (checkSmallVecEscapesOrShadowedStmt(stmts[j], s.name)) escapes = true;
      }
      if (vb && sl) {
        int32_t cLen = -1;
        if (s.expr->op == "alloc_span" && !s.expr->args.empty() && s.expr->args[0] &&
            s.expr->args[0]->kind == "int_lit") {
          int64_t pv = -1;
          if (!llvm::StringRef(s.expr->args[0]->intVal).getAsInteger(10, pv) && pv >= 0 && pv <= 0x7FFFFFFF) {
            cLen = static_cast<int32_t>(pv);
          }
        }
        pendingScratchSpans.push_back({vb->bindingId, *sl, s.type, !escapes, s.expr->op == "alloc_span", cLen});
      }
      bool laterScratchTouch = false;
      for (size_t j = i + 1; !laterScratchTouch && j < stmts.size(); ++j) {
        if (stmtTreeMayAllocOrRewindScratchStmt(stmts[j], mb.prog)) laterScratchTouch = true;
      }
      if (!laterScratchTouch) {
        const int32_t domId = static_cast<int32_t>(mb.nextNoAliasLoopDomId++);
        int32_t slotSeq = 0;
        for (const auto &ps : pendingScratchSpans) {
          const int32_t useDom = (ps.isFreshAlloc && ps.nonEscaping) ? domId : -1;
          const int32_t useSeq = (useDom >= 0) ? (slotSeq++) : 0;
          bindPostAllocScratchSpanPtr(*this, ps.bid, loadSlot(ps.slot), ps.type, ps.nonEscaping, useDom, useSeq, ps.knownConstLen);
        }
        pendingScratchSpans.clear();
      }
    }

    // (d) Scope-level unboxed ByteReader / ByteWriter cursor binding over cached ScratchSpan<u8>
    if (s.kind == "var" && !s.mutableVar && !s.captured && s.envSlot < 0 && !s.name.empty() &&
        !activeScratchSpanPtrs.empty() && s.expr && s.expr->kind == "byte_op" &&
        (s.expr->op == "reader_new" || s.expr->op == "writer_new") &&
        s.expr->receiver && s.expr->receiver->kind == "local") {
      const auto *curVb = lookupBinding(s.name);
      const auto *backVb = lookupBinding(s.expr->receiver->name);
      if (curVb && backVb && curVb->bindingId != kInvalidBindingId && backVb->bindingId != kInvalidBindingId) {
        auto csIt = activeScratchSpanPtrs.find(backVb->bindingId);
        if (csIt != activeScratchSpanPtrs.end() && csIt->second.elemKind == SCRATCH_ELEM_U8) {
          bool onlyDirectOps = true;
          std::function<void(const HirExpr *)> chkCurE = [&](const HirExpr *e) {
            if (!e || !onlyDirectOps) return;
            if (e->kind == "byte_op" && e->op != "reader_new" && e->op != "writer_new" && e->op != "write_utf8" &&
                e->receiver && e->receiver->kind == "local" && e->receiver->name == s.name) {
              for (const auto &a : e->args) {
                if (!a) continue;
                std::string at = stripNullish(a->type);
                if (at.empty() || isDynamicTypeAot(at) || isUnionType(at) || !isScalarType(at) || at == "string") {
                  onlyDirectOps = false;
                  return;
                }
                chkCurE(a.get());
              }
              return;
            }
            if ((e->kind == "local" || e->kind == "env_var") && e->name == s.name) {
              onlyDirectOps = false;
              return;
            }
            chkCurE(e->left.get()); chkCurE(e->right.get()); chkCurE(e->cond.get());
            chkCurE(e->thenExpr.get()); chkCurE(e->elseExpr.get()); chkCurE(e->receiver.get());
            for (const auto &a : e->args) chkCurE(a.get());
            for (const auto &pr : e->props) chkCurE(pr.value.get());
          };
          std::function<void(const HirStmt &)> chkCurS = [&](const HirStmt &st) {
            if (!onlyDirectOps) return;
            if (st.freshEnv || ((st.kind == "var" || st.kind == "let" || st.kind == "const" || st.kind == "for_of") && st.name == s.name)) {
              onlyDirectOps = false;
              return;
            }
            for (const auto &iv : st.iterVars) if (iv == s.name) { onlyDirectOps = false; return; }
            if (st.kind == "try") { onlyDirectOps = false; return; }
            chkCurE(st.expr.get()); chkCurE(st.cond.get()); chkCurE(st.update.get());
            if (st.init) chkCurS(*st.init);
            for (const auto &x : st.thenStmts) chkCurS(x);
            for (const auto &x : st.elseStmts) chkCurS(x);
            for (const auto &x : st.body) chkCurS(x);
            for (const auto &cs : st.cases) { chkCurE(cs.test.get()); for (const auto &x : cs.body) chkCurS(x); }
          };
          for (size_t j = i + 1; onlyDirectOps && j < stmts.size(); ++j) {
            if (stmtTreeMayAllocOrRewindScratchStmt(stmts[j], mb.prog)) { onlyDirectOps = false; break; }
            chkCurS(stmts[j]);
          }
          if (onlyDirectOps) {
            bindPostNewByteCursorPtr(*this, curVb->bindingId, csIt->second, s.expr->op == "writer_new");
          }
        }
      }
    }
  }
}

bool FnLowerer::build(bool asDirectUnboxedVmBridge, llvm::StringRef overrideSymbol) {
  std::string sym = overrideSymbol.empty() ? mb.fnSymById[fn.id] : overrideSymbol.str();
  const bool emitUnboxed = !asDirectUnboxedVmBridge && mb.canUseUnboxedAbi(fnIdx);
  const bool expectsEnv = !asDirectUnboxedVmBridge && mb.fnExpectsEnvParam(fnIdx);
  const size_t nParams = fn.params.size();
  const size_t nTagWords = (nParams + 3) / 4;
  buildingUnboxedBody = emitUnboxed;
  directUnboxedVmBridge = asDirectUnboxedVmBridge;
  directVregRetSlots = asDirectUnboxedVmBridge ? wideVecVregSlotsForType(fn.returnType) : 0u;

  mlir::OpBuilder::InsertionGuard g(mb.b);
  mb.b.setInsertionPointToEnd(mb.module->getBody());

  if (asDirectUnboxedVmBridge) {
    // Public C-ABI unboxed VM-bridge signature:
    //   int32_t __tsfg_ub_<symbol>(void* eng, const uint64_t* scalars_base,
    //                              const float* vregs_base, uint64_t* out_scalar, float* out_vreg);
    auto bridgeFnTy = mb.b.getFunctionType({mb.ptrTy, mb.ptrTy, mb.ptrTy, mb.ptrTy, mb.ptrTy}, {mb.i32Ty});
    funcOp = mlir::func::FuncOp::create(mb.b, loc(), sym, bridgeFnTy);
  } else if (emitUnboxed) {
    llvm::SmallVector<mlir::Type, 24> ubParamTys;
    ubParamTys.push_back(mb.ptrTy); // eng
    if (expectsEnv) ubParamTys.push_back(mb.ptrTy); // env
    for (size_t w = 0; w < nTagWords; ++w) ubParamTys.push_back(mb.i64Ty); // packedTags[w]
    for (size_t i = 0; i < nParams; ++i) ubParamTys.push_back(mb.i64Ty);   // pay_i
    auto ubFnTy = mb.b.getFunctionType(ubParamTys, {mb.sysvPairTy});
    funcOp = mlir::func::FuncOp::create(mb.b, loc(), mb.getUnboxedSym(fnIdx), ubFnTy);
    funcOp.setPrivate();
  } else {
    auto fnTy = mb.b.getFunctionType({mb.ptrTy, mb.ptrTy, mb.ptrTy, mb.i32Ty, mb.ptrTy}, {mb.i32Ty});
    funcOp = mlir::func::FuncOp::create(mb.b, loc(), sym, fnTy);
    if (mb.opts.aotProfile == AotProfile::DevHotreload) {
      funcOp.setNoInline(true);
    }
  }

  entryBlk = funcOp.addEntryBlock();
  normalExitBlk = createBlock();
  exitBlk = createBlock();
  trapExitBlk = createBlock();
  mb.b.setInsertionPointToStart(entryBlk);

  mlir::Value argsPtr;
  mlir::Value argcVal;
  llvm::SmallVector<mlir::Value, 4> ubTagWords;
  llvm::SmallVector<mlir::Value, 16> ubPays;

  if (asDirectUnboxedVmBridge) {
    engArg = entryBlk->getArgument(0);
    envArg = mb.cNullPtr();
    directScalarsBasePtr = entryBlk->getArgument(1);
    directVregsBasePtr = entryBlk->getArgument(2);
    directOutScalarPtr = entryBlk->getArgument(3);
    directOutVregPtr = entryBlk->getArgument(4);
    outValPtr = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
    if (directVregRetSlots > 0u) {
      mlir::Type v4Ty = mlir::VectorType::get({4}, mb.f32Ty);
      directOutVregAlloca = mlir::LLVM::AllocaOp::create(
          mb.b, loc(), mb.ptrTy, v4Ty, mb.cI32(static_cast<int32_t>(directVregRetSlots)), 16);
      mlir::Value zeroF = mlir::arith::ConstantFloatOp::create(
          mb.b, loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(0.0f));
      mlir::Value zeroV4 = mlir::LLVM::UndefOp::create(mb.b, loc(), v4Ty);
      for (int ln = 0; ln < 4; ++ln) {
        zeroV4 = mlir::LLVM::InsertElementOp::create(mb.b, loc(), zeroV4, zeroF, mb.cI32(ln));
      }
      for (uint32_t c = 0; c < directVregRetSlots; ++c) {
        auto cp = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, v4Ty, directOutVregAlloca,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(c)});
        mlir::LLVM::StoreOp::create(mb.b, loc(), zeroV4, cp, /*alignment=*/16);
      }
    }
  } else if (emitUnboxed) {
    unsigned ai = 0;
    engArg = entryBlk->getArgument(ai++);
    envArg = expectsEnv ? entryBlk->getArgument(ai++) : mb.cNullPtr();
    for (size_t w = 0; w < nTagWords; ++w) ubTagWords.push_back(entryBlk->getArgument(ai++));
    for (size_t i = 0; i < nParams; ++i) ubPays.push_back(entryBlk->getArgument(ai++));
    outValPtr = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
  } else {
    engArg = entryBlk->getArgument(0);
    envArg = entryBlk->getArgument(1);
    argsPtr = entryBlk->getArgument(2);
    argcVal = entryBlk->getArgument(3);
    outValPtr = entryBlk->getArgument(4);
  }

  mb.currentFnFastMath = fn.isFastMath();
  struct FastMathResetGuard {
    bool &flag;
    ~FastMathResetGuard() { flag = false; }
  } fmGuard{mb.currentFnFastMath};

  const bool noGcFastFrame = mb.isNoGcTriggerFn(fnIdx);
  noGcFastFrameActive = noGcFastFrame;
  mlir::LLVM::AllocaOp frameAllocaOp;
  mlir::LLVM::AllocaOp shadowFrameAllocaOp;
  mlir::LLVM::MemsetOp frameZeroMemsetOp;
  mlir::LLVM::StoreOp shadowLenStoreOp;
  llvm::SmallVector<mlir::Operation *, 16> shadowSetupOps;

  if (noGcFastFrame) {
    const uint32_t maxCallArgs = maxCallArgCountStmts(fn.body);
    argBufCapacity = maxCallArgs;
    frameSlotCount = 0;
    nextFrameSlot = 0;
    tmpValBuf = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
    tmpValBuf2 = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
    curLineAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
    curColAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
    {
      bool hasSpan = !fn.span.file.empty() || fn.span.end > fn.span.start || fn.span.startLine > 0 || fn.span.startCol > 0;
      int32_t initLine = (hasSpan && fn.span.startLine >= 0) ? (fn.span.startLine + 1) : 0;
      int32_t initCol = (hasSpan && fn.span.startCol >= 0) ? (fn.span.startCol + 1) : 0;
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(initLine), curLineAlloca);
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(initCol), curColAlloca);
    }
    mb.storeTsfgVal(outValPtr, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
  } else {
    const uint32_t maxCallArgs = maxCallArgCountStmts(fn.body);
    argBufCapacity = maxCallArgs;
    const bool needEnvArgSlot = (expectsEnv || fn.needsEnv);
    const bool needOwnEnvSlot = fn.needsEnv;
    const bool needCallEnvSlot = (maxCallArgs > 0);
    const uint32_t fixedSlots =
        (needEnvArgSlot ? 1u : 0u) + (needOwnEnvSlot ? 1u : 0u) +
        argBufCapacity + (needCallEnvSlot ? 1u : 0u) + 2u;
    uint32_t gcParams = 0;
    for (const auto &pm : fn.params) if (mayHoldGcPtrTypeAot(pm.type)) gcParams++;
    frameSlotCount = fixedSlots + gcParams + countVarsInStmts(fn.body) +
                     countExprsInStmts(fn.body) * 2u + 24u;
    frameAllocaOp = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(frameSlotCount), 16);
    frameMemPtr = frameAllocaOp.getResult();
    frameMemAnchor = frameMemPtr.getDefiningOp();

    uint32_t curFixed = 0;
    if (needEnvArgSlot) envArgLocal = makeFrameSlotAt(curFixed++, "");
    if (needOwnEnvSlot) ownEnvLocal = makeFrameSlotAt(curFixed++, "");
    nextFrameSlot = curFixed;

    tmpValBuf = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
    tmpValBuf2 = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
    shadowFrameAllocaOp = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, mb.cI32(1), 8);
    shadowFramePtr = shadowFrameAllocaOp.getResult();
    curLineAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
    curColAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
    {
      bool hasSpan = !fn.span.file.empty() || fn.span.end > fn.span.start || fn.span.startLine > 0 || fn.span.startCol > 0;
      int32_t initLine = (hasSpan && fn.span.startLine >= 0) ? (fn.span.startLine + 1) : 0;
      int32_t initCol = (hasSpan && fn.span.startCol >= 0) ? (fn.span.startCol + 1) : 0;
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(initLine), curLineAlloca);
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(initCol), curColAlloca);
    }

    // Single-block SIMD-expanded `llvm.memset` zeroing (TAG_UNDEF == 0, pay == 0):
    // LLVM lowers small fixed-byte memsets into inline `movaps %xmm0` stores with zero branches!
    mlir::Value initBytes = mb.cUsize(static_cast<int64_t>(frameSlotCount) * 16);
    frameZeroMemsetOp = mlir::LLVM::MemsetOp::create(mb.b, loc(), frameMemPtr, mb.cI8(0), initBytes, /*isVolatile=*/false);

    if (needEnvArgSlot) {
      auto envPay0 = mb.ptrToPay(envArg);
      auto envNN0 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, envPay0, mb.cI64(0));
      auto envTag0 = mlir::arith::SelectOp::create(mb.b, loc(), envNN0, mb.cI16(TAG_REF), mb.cI16(TAG_UNDEF));
      storeSlot(envArgLocal, {envTag0, envPay0});
    }

    auto pCode = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 0});
    auto pPc = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 1});
    auto pRes = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 2});
    auto pMem = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 3});
    auto pLen = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 4});
    auto pPrev = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 5});
    auto stCode = mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI64(0), pCode);
    auto stPc = mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(0), pPc);
    auto stRes = mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(0), pRes);
    auto stMem = mlir::LLVM::StoreOp::create(mb.b, loc(), frameMemPtr, pMem);
    shadowLenStoreOp = mlir::LLVM::StoreOp::create(mb.b, loc(), initBytes, pLen);
    auto stPrev = mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cNullPtr(), pPrev);
    auto pushCall = mlir::LLVM::CallOp::create(mb.b, loc(), mlir::TypeRange{},
                                               mlir::SymbolRefAttr::get(&mb.ctx, "tsfg_rt_push_shadow_frame"),
                                               mlir::ValueRange{engArg, shadowFramePtr});
    shadowSetupOps = {pushCall.getOperation(), stPrev.getOperation(), shadowLenStoreOp.getOperation(),
                      stMem.getOperation(), stRes.getOperation(), stPc.getOperation(), stCode.getOperation(),
                      pPrev.getOperation(), pLen.getOperation(), pMem.getOperation(), pRes.getOperation(),
                      pPc.getOperation(), pCode.getOperation(), frameZeroMemsetOp.getOperation(),
                      shadowFrameAllocaOp.getOperation(), frameAllocaOp.getOperation()};
    mb.storeTsfgVal(outValPtr, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
  }

  // Bind parameters into local slots!
  uint32_t bridgeScalarIdx = 0;
  uint32_t bridgeVregIdx = 0;
  for (size_t i = 0; i < nParams; ++i) {
    bool paramImm = !fn.params[i].captured && fn.params[i].envSlot < 0 &&
                    !isVarAssignedOrCapturedInStmts(fn.params[i].name, fn.body);
    if (asDirectUnboxedVmBridge) {
      uint32_t vSlots = wideVecVregSlotsForType(fn.params[i].type);
      if (vSlots > 0u) {
        LocalSlot fallbackSlot;
        if (!paramImm) fallbackSlot = allocLocalSlot(fn.params[i].type);
        recordLocalBinding(fn.params[i].name, fn.params[i].type, paramImm, false, nullptr);
        const auto *vb = lookupBinding(fn.params[i].name);
        bindDirectUnboxedVecParam(*this, vb ? vb->bindingId : kInvalidBindingId,
                                  directVregsBasePtr, bridgeVregIdx, vSlots,
                                  fn.params[i].type, paramImm, fallbackSlot);
        if (!paramImm) scopes.back()[fn.params[i].name] = fallbackSlot;
        bridgeVregIdx += vSlots;
        continue;
      }
      auto slot = allocLocalSlot(fn.params[i].type);
      auto hasScalars = mlir::arith::CmpIOp::create(
          mb.b, loc(), mlir::arith::CmpIPredicate::ne,
          mb.ptrToPay(directScalarsBasePtr), mb.cI64(0));
      auto *ldB = createBlock();
      auto *zB = createBlock();
      auto *mgB = createBlock();
      mgB->addArgument(mb.i64Ty, loc());
      mlir::cf::CondBranchOp::create(mb.b, loc(), hasScalars, ldB, zB);
      mb.b.setInsertionPointToStart(ldB);
      auto sp = mlir::LLVM::GEPOp::create(
          mb.b, loc(), mb.ptrTy, mb.i64Ty, directScalarsBasePtr,
          llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(bridgeScalarIdx)});
      mlir::Value lv = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, sp, /*alignment=*/8);
      mlir::cf::BranchOp::create(mb.b, loc(), mgB, mlir::ValueRange{lv});
      mb.b.setInsertionPointToStart(zB);
      mlir::cf::BranchOp::create(mb.b, loc(), mgB, mlir::ValueRange{mb.cI64(0)});
      mb.b.setInsertionPointToStart(mgB);
      mlir::Value rawPay = mgB->getArgument(0);
      llvm::StringRef pty = llvm::StringRef(fn.params[i].type).trim();
      mlir::Value pTag;
      if (isUnionType(pty)) {
        std::string nonNull = stripNullish(pty);
        uint16_t nnTag = defaultTagForType(nonNull);
        auto isNullPay = mlir::arith::CmpIOp::create(
            mb.b, loc(), mlir::arith::CmpIPredicate::eq, rawPay, mb.cI64(0));
        pTag = mlir::arith::SelectOp::create(mb.b, loc(), isNullPay, mb.cI16(TAG_NULL), mb.cI16(nnTag));
      } else {
        pTag = mb.cI16(defaultTagForType(pty));
      }
      storeSlot(slot, {pTag, rawPay});
      scopes.back()[fn.params[i].name] = slot;
      recordLocalBinding(fn.params[i].name, fn.params[i].type, paramImm, false, nullptr);
      bridgeScalarIdx += 1u;
      continue;
    }
    auto slot = allocLocalSlot(fn.params[i].type);
    if (emitUnboxed) {
      const size_t w = i / 4;
      const size_t sub = i % 4;
      mlir::Value word = ubTagWords[w];
      mlir::Value shifted = (sub == 0)
                                ? word
                                : mlir::arith::ShRUIOp::create(mb.b, loc(), word,
                                                               mb.cI64(static_cast<int64_t>(16 * sub)))
                                      .getResult();
      mlir::Value tag16 = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, shifted);
      storeSlot(slot, {tag16, ubPays[i]});
    } else {
      auto inBounds = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, mb.cI32(static_cast<int32_t>(i)), argcVal);
      auto *loadB = createBlock();
      auto *afterB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), inBounds, loadB, afterB);
      mb.b.setInsertionPointToStart(loadB);
      auto aPtr = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, argsPtr,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
      storeSlot(slot, mb.loadTsfgVal(aPtr));
      mlir::cf::BranchOp::create(mb.b, loc(), afterB);
      mb.b.setInsertionPointToStart(afterB);
    }
    scopes.back()[fn.params[i].name] = slot;
    recordLocalBinding(fn.params[i].name, fn.params[i].type, paramImm,
                       fn.params[i].captured || fn.params[i].envSlot >= 0, nullptr);
  }

  emitFuelCheck(1);

  if (fn.needsEnv && fn.id.rfind("coro_step:", 0) != 0) {
    uint32_t nSlots = static_cast<uint32_t>(std::max<size_t>(fn.ownEnvSlots.size(), 1));
    auto parentEnv = loadEnvArgPtr();
    auto envObj = mb.callRet("tsfg_rt_alloc_env", mb.ptrTy,
                             {engArg, mb.cI32(nSlots), parentEnv});
    emitCheckTrapOrExc();
    storeSlot(ownEnvLocal, {mb.cI16(TAG_REF), mb.ptrToPay(envObj)});
    for (const auto &p : fn.params) {
      if (p.captured && p.envSlot >= 0) {
        if (const auto *s = lookupLocal(p.name)) emitEnvStore(0, p.envSlot, loadSlot(*s), true);
      }
    }
  }

  // Interprocedural `ScratchSpan<T>` / `ReadScratchSpan<T>` parameter unpacking (`T6-2` + `R12-1`):
  // When `fn.body` never allocates or rewinds the scratch arena, unpack parameter handles into
  // `{dataPtr, len32}` SSA registers once at entry with pairwise `!noalias` scopes and terminal OOB traps!
  if (nParams > 0 && mb.useLinuxX64FastIntrinsics()) {
    size_t scratchParamCnt = 0;
    for (size_t i = 0; i < nParams; ++i) {
      std::string pty = stripNullish(fn.params[i].type);
      if (!isUnionType(pty) && isScratchSpanType(pty)) ++scratchParamCnt;
    }
    if (scratchParamCnt > 0) {
      bool bodyTouchesScratch = false;
      for (const auto &st : fn.body) {
        if (stmtTreeMayAllocOrRewindScratchStmt(st, mb.prog)) {
          bodyTouchesScratch = true;
          break;
        }
      }
      if (!bodyTouchesScratch) {
        const bool pairwiseDisjoint =
            (scratchParamCnt == 1) ||
            (fnIdx < mb.fnScratchParamsPairwiseDisjoint.size() && mb.fnScratchParamsPairwiseDisjoint[fnIdx]);
        const bool strictInternalTyped =
            buildingUnboxedBody && (fnIdx < mb.fnScratchParamsPairwiseDisjoint.size() &&
                                    (mb.fnScratchParamsPairwiseDisjoint[fnIdx] ||
                                     (!mb.escapedFnIndices.count(fnIdx) && fn.kind == "function")));
        const int32_t paramDomId = static_cast<int32_t>(mb.nextNoAliasLoopDomId++);
        int32_t paramSlotSeq = 0;
        for (size_t i = 0; i < nParams; ++i) {
          const auto &pm = fn.params[i];
          std::string pty = stripNullish(pm.type);
          if (pm.captured || pm.envSlot >= 0 || isUnionType(pty) || !isScratchSpanType(pty)) continue;
          const auto *vb = lookupBinding(pm.name);
          const auto *sl = lookupLocal(pm.name);
          if (vb && vb->isConst && sl) {
            const int32_t seq = pairwiseDisjoint ? (paramSlotSeq++) : 0;
            bindParamScratchSpanPtr(*this, vb->bindingId, loadSlot(*sl), pm.type,
                                    paramDomId, seq, strictInternalTyped);
            if (!pairwiseDisjoint) {
              // Shared slotSeq=0 gives noalias vs fuel/trap/gc_ctrl/scratch_meta, not vs other ScratchSpan params
              activeScratchSpanPtrs[vb->bindingId].noAliasDomId = -1;
              activeScratchSpanPtrs[vb->bindingId].noAliasSlotSeq = -1;
            }
          }
        }
      }
    }
  }

  FnLowerer::lowerStmts(fn.body);
  if (!isTerminated()) {
    emitSpanReleases();
    if (fn.kind == "constructor") {
      if (const auto *ts = lookupLocal("this")) mb.storeTsfgVal(outValPtr, loadSlot(*ts));
    }
    mlir::cf::BranchOp::create(mb.b, loc(), normalExitBlk);
  }

  // Eliminate ShadowFrame completely when `nextFrameSlot == 0` and no safepoint used `shadowFramePtr`,
  // or shrink `frame_mem` allocation, `llvm.memset` length, and `frame_len` to EXACT `nextFrameSlot`!
  if (!noGcFastFrame && nextFrameSlot == 0 && !emittedAnySafepoint) {
    shadowFramePtr = nullptr;
    frameMemPtr = nullptr;
    for (mlir::Operation *op : shadowSetupOps) {
      if (op && op->use_empty()) op->erase();
    }
  } else if (!noGcFastFrame && nextFrameSlot < frameSlotCount) {
    const uint32_t exactSlots = std::max<uint32_t>(1u, nextFrameSlot);
    mlir::OpBuilder::InsertionGuard sg(mb.b);
    mb.b.setInsertionPointToStart(entryBlk);
    mlir::Value exactI32 = mb.cI32(exactSlots);
    mlir::Value exactBytes = mb.cUsize(static_cast<int64_t>(exactSlots) * 16);
    frameAllocaOp.getArraySizeMutable().assign(exactI32);
    frameZeroMemsetOp.getLenMutable().assign(exactBytes);
    shadowLenStoreOp.getValueMutable().assign(exactBytes);
  }

  // Cold trap unwind block
  mb.b.setInsertionPointToStart(trapExitBlk);
  {
    auto dbgLine = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, curLineAlloca);
    auto dbgCol = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, curColAlloca);
    std::string dbgFileStr = !fn.span.file.empty() ? fn.span.file : mb.prog.rootFile;
    auto [dbgFileSym, dbgFileLen] = mb.internUtf8Global(dbgFileStr);
    mlir::Value dbgFilePtr = (dbgFileLen > 0)
                                 ? mlir::LLVM::AddressOfOp::create(mb.b, loc(), mb.ptrTy, dbgFileSym).getResult()
                                 : mb.cNullPtr();
    auto [dbgFnSym, dbgFnLen] = mb.internUtf8Global(fn.name);
    mlir::Value dbgFnPtr = (dbgFnLen > 0)
                               ? mlir::LLVM::AddressOfOp::create(mb.b, loc(), mb.ptrTy, dbgFnSym).getResult()
                               : mb.cNullPtr();
    mb.callVoid("tsfg_rt_record_aot_frame", {engArg, dbgFilePtr, dbgLine, dbgCol, dbgFnPtr});
    mlir::cf::BranchOp::create(mb.b, loc(), exitBlk);
  }

  // Fast normal exit block (`status == 0`: zero `get_trap` / `has_exc` loads!)
  mb.b.setInsertionPointToStart(normalExitBlk);
  {
    if (shadowFramePtr) {
      mb.callVoid("tsfg_rt_pop_shadow_frame", {engArg, shadowFramePtr});
    }
    if (asDirectUnboxedVmBridge) {
      if (directVregRetSlots > 0u) {
        auto hasOutV = mlir::arith::CmpIOp::create(
            mb.b, loc(), mlir::arith::CmpIPredicate::ne,
            mb.ptrToPay(directOutVregPtr), mb.cI64(0));
        auto *wrB = createBlock();
        auto *doneB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), hasOutV, wrB, doneB);
        mb.b.setInsertionPointToStart(wrB);
        mlir::Type v4Ty = mlir::VectorType::get({4}, mb.f32Ty);
        for (uint32_t c = 0; c < directVregRetSlots; ++c) {
          auto srcP = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, v4Ty, directOutVregAlloca,
                                                llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(c)});
          auto dstP = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, v4Ty, directOutVregPtr,
                                                llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(c)});
          mlir::Value vv = mlir::LLVM::LoadOp::create(mb.b, loc(), v4Ty, srcP, /*alignment=*/16);
          mlir::LLVM::StoreOp::create(mb.b, loc(), vv, dstP, /*alignment=*/16);
        }
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);
        mb.b.setInsertionPointToStart(doneB);
      } else {
        auto hasOutS = mlir::arith::CmpIOp::create(
            mb.b, loc(), mlir::arith::CmpIPredicate::ne,
            mb.ptrToPay(directOutScalarPtr), mb.cI64(0));
        auto *wrB = createBlock();
        auto *doneB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), hasOutS, wrB, doneB);
        mb.b.setInsertionPointToStart(wrB);
        llvm::StringRef rty = llvm::StringRef(fn.returnType).trim();
        mlir::Value payVal = (rty == "void" || rty == "undefined")
                                 ? mb.cI64(0)
                                 : mb.loadTsfgVal(outValPtr).pay;
        mlir::LLVM::StoreOp::create(mb.b, loc(), payVal, directOutScalarPtr, /*alignment=*/8);
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);
        mb.b.setInsertionPointToStart(doneB);
      }
      mlir::func::ReturnOp::create(mb.b, loc(), mlir::ValueRange{mb.cI32(0)});
    } else if (emitUnboxed) {
      BoxedVal rv = mb.loadTsfgVal(outValPtr);
      mlir::Value lo = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, rv.tag);
      mlir::Value agg = mlir::LLVM::UndefOp::create(mb.b, loc(), mb.sysvPairTy);
      agg = mlir::LLVM::InsertValueOp::create(mb.b, loc(), agg, lo, llvm::ArrayRef<int64_t>{0});
      agg = mlir::LLVM::InsertValueOp::create(mb.b, loc(), agg, rv.pay, llvm::ArrayRef<int64_t>{1});
      mlir::func::ReturnOp::create(mb.b, loc(), mlir::ValueRange{agg});
    } else {
      mlir::func::ReturnOp::create(mb.b, loc(), mlir::ValueRange{mb.cI32(0)});
    }
  }

  // Abnormal exit block (trap or uncaught exception)
  mb.b.setInsertionPointToStart(exitBlk);
  {
    if (shadowFramePtr) {
      mb.callVoid("tsfg_rt_pop_shadow_frame", {engArg, shadowFramePtr});
    }
    auto tr = mb.callRet("tsfg_rt_get_trap", mb.i32Ty, {engArg});
    auto ex = mb.callRet("tsfg_rt_has_exc", mb.i32Ty, {engArg});
    auto status = mlir::arith::OrIOp::create(mb.b, loc(), tr, ex);
    if (emitUnboxed) {
      BoxedVal rv = mb.loadTsfgVal(outValPtr);
      mlir::Value tag64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, rv.tag);
      mlir::Value st64 = mlir::arith::ShLIOp::create(mb.b, loc(),
                                                     mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, status),
                                                     mb.cI64(32));
      mlir::Value lo = mlir::arith::OrIOp::create(mb.b, loc(), tag64, st64);
      mlir::Value agg = mlir::LLVM::UndefOp::create(mb.b, loc(), mb.sysvPairTy);
      agg = mlir::LLVM::InsertValueOp::create(mb.b, loc(), agg, lo, llvm::ArrayRef<int64_t>{0});
      agg = mlir::LLVM::InsertValueOp::create(mb.b, loc(), agg, rv.pay, llvm::ArrayRef<int64_t>{1});
      mlir::func::ReturnOp::create(mb.b, loc(), mlir::ValueRange{agg});
    } else {
      mlir::func::ReturnOp::create(mb.b, loc(), mlir::ValueRange{status});
    }
  }

  // Emit thin `TsfgHotNativeFn` public adapter `sym` forwarding to `__tsfg_ub_<sym>`!
  if (emitUnboxed) {
    mb.b.setInsertionPointToEnd(mb.module->getBody());
    auto pubFnTy = mb.b.getFunctionType({mb.ptrTy, mb.ptrTy, mb.ptrTy, mb.i32Ty, mb.ptrTy}, {mb.i32Ty});
    auto pubFn = mlir::func::FuncOp::create(mb.b, loc(), sym, pubFnTy);
    auto *wEntry = pubFn.addEntryBlock();
    mb.b.setInsertionPointToStart(wEntry);
    mlir::Value wEng = wEntry->getArgument(0);
    mlir::Value wEnv = wEntry->getArgument(1);
    mlir::Value wArgs = wEntry->getArgument(2);
    mlir::Value wArgc = wEntry->getArgument(3);
    mlir::Value wOut = wEntry->getArgument(4);

    llvm::SmallVector<mlir::Value, 4> packedTagWords(nTagWords, mb.cI64(0));
    llvm::SmallVector<mlir::Value, 16> wPays;
    for (size_t i = 0; i < nParams; ++i) {
      auto tAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i16Ty, mb.cI32(1), 2);
      auto pAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i64Ty, mb.cI32(1), 8);
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI16(TAG_UNDEF), tAlloca);
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI64(0), pAlloca);

      auto inB = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult,
                                             mb.cI32(static_cast<int32_t>(i)), wArgc);
      auto *ldB = new mlir::Block();
      pubFn.getBody().push_back(ldB);
      auto *nxB = new mlir::Block();
      pubFn.getBody().push_back(nxB);
      mlir::cf::CondBranchOp::create(mb.b, loc(), inB, ldB, nxB);

      mb.b.setInsertionPointToStart(ldB);
      auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, wArgs,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
      BoxedVal av = mb.loadTsfgVal(ep);
      mlir::LLVM::StoreOp::create(mb.b, loc(), av.tag, tAlloca);
      mlir::LLVM::StoreOp::create(mb.b, loc(), av.pay, pAlloca);
      mlir::cf::BranchOp::create(mb.b, loc(), nxB);

      mb.b.setInsertionPointToStart(nxB);
      mlir::Value tg = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i16Ty, tAlloca);
      mlir::Value py = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, pAlloca);
      mlir::Value t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, tg);
      const size_t w = i / 4;
      const size_t sub = i % 4;
      if (sub > 0) t64 = mlir::arith::ShLIOp::create(mb.b, loc(), t64, mb.cI64(static_cast<int64_t>(16 * sub)));
      packedTagWords[w] = (sub == 0) ? t64 : mlir::arith::OrIOp::create(mb.b, loc(), packedTagWords[w], t64).getResult();
      wPays.push_back(py);
    }

    llvm::SmallVector<mlir::Value, 24> callUbArgs;
    callUbArgs.push_back(wEng);
    if (expectsEnv) callUbArgs.push_back(wEnv);
    for (size_t w = 0; w < nTagWords; ++w) callUbArgs.push_back(packedTagWords[w]);
    for (size_t i = 0; i < nParams; ++i) callUbArgs.push_back(wPays[i]);
    mlir::Value pairRes = mb.callFuncRet(mb.getUnboxedSym(fnIdx), mb.sysvPairTy, callUbArgs);
    mlir::Value lo = mlir::LLVM::ExtractValueOp::create(mb.b, loc(), pairRes, llvm::ArrayRef<int64_t>{0});
    mlir::Value hi = mlir::LLVM::ExtractValueOp::create(mb.b, loc(), pairRes, llvm::ArrayRef<int64_t>{1});
    mlir::Value rTag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, lo);
    mb.storeTsfgVal(wOut, {rTag, hi});
    mlir::Value st64 = mlir::arith::ShRUIOp::create(mb.b, loc(), lo, mb.cI64(32));
    mlir::Value st32 = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i32Ty, st64);
    mlir::func::ReturnOp::create(mb.b, loc(), mlir::ValueRange{st32});
  }

  return true;
}

} // namespace tsfg::unified::aot
