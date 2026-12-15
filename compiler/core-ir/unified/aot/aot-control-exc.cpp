// SPDX-License-Identifier: MIT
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
    LocalSlot vSlot;
    vSlot = rootVal(v);
    BoxedVal recv = lowerExpr(lhs->receiver.get());
    {
      v = loadSlot(vSlot);
      mlir::Value objPtr = mb.payToPtr(recv.pay);
      auto t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, v.tag);
      mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * lhs->fieldIndex), t64});
      mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * lhs->fieldIndex + 1), v.pay});
      auto isRef = mb.isGcPtrTag(v.tag);
      auto child = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(v.pay), mb.cNullPtr());
      mb.callVoid("tsfg_rt_obj_set_ref", {engArg, objPtr, mb.cI32(lhs->fieldIndex), child});
    }
  } else if (lhs->kind == "elem_get") {
    const HirExpr *idxExpr = !lhs->args.empty() ? lhs->args[0].get() : lhs->right.get();
    if (const auto *elided = findElidedViewAccess(lhs->receiver.get(), idxExpr)) {
      LocalSlot vSlot = rootVal(v);
      BoxedVal idx = lowerExpr(idxExpr);
      emitElidedSpanSet(*elided, mb.payToI32(idx.pay), loadSlot(vSlot), lhs->type);
      return;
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
      if (lhs->receiver && isScratchSpanType(stripNullish(lhs->receiver->type))) {
        lowerScratchSpanSet(*this, recv, idx, v);
        return;
      }
      auto idx32 = mb.payToI32(idx.pay);
      const char *setSym = (lhs->receiver && isSpanType(stripNullish(lhs->receiver->type)))
                               ? "tsfg_rt_span_set"
                               : "tsfg_rt_array_set";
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
  if (isTerminated()) return;
  setCurrentDebugLoc(s.span);
  if (s.kind != "labeled" && !isLoopStmtKind(s.kind)) {
    pendingContinueLabels.clear();
  }

  if (s.kind == "var") {
    BoxedVal initV = s.expr ? emitObjCloneIfValue(lowerExpr(s.expr.get()), s.type, s.expr.get())
                            : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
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
  if (s.kind == "expr") {
    lowerExpr(s.expr.get());
    return;
  }
  if (s.kind == "return") {
    BoxedVal rv = s.expr ? emitObjCloneIfValue(lowerExpr(s.expr.get()), fn.returnType, s.expr.get())
                         : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
    if (isTerminated()) return;
    LocalSlot rvSlot;
    rvSlot = rootVal(rv);
    FnLowerer::runFinallyDownTo(0);
    if (isTerminated()) return;
    emitSpanReleases();
    {
      mb.storeTsfgVal(outValPtr, loadSlot(rvSlot));
    }
    mlir::cf::BranchOp::create(mb.b, loc(), exitBlk);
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
    // Emit genuine MLIR `scf.if` when body has no breaks/continues/returns/throws!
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
    bool isScSp = s.expr && isScratchSpanType(stripNullish(s.expr->type));
    bool isSp = s.expr && isSpanType(stripNullish(s.expr->type));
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
      elemV = lowerScratchSpanGet(*this, curIt, {mb.cI16(TAG_I32), mb.i32ToPay(ci)});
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
  mb.error = "[unified-mlir-unsupported-stmt] unknown HIR stmt kind '" + s.kind + "'";
}

void FnLowerer::lowerStmts(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) {
    FnLowerer::lowerStmt(s);
    if (isTerminated()) break;
  }
}

bool FnLowerer::build() {
  std::string sym = mb.fnSymById[fn.id];
  mlir::OpBuilder::InsertionGuard g(mb.b);
  mb.b.setInsertionPointToEnd(mb.module->getBody());

  // Frozen `TsfgHotNativeFn`: int32_t fn(ptr eng, ptr env_obj, ptr args, i32 argc, ptr out_val)
  auto fnTy = mb.b.getFunctionType({mb.ptrTy, mb.ptrTy, mb.ptrTy, mb.i32Ty, mb.ptrTy}, {mb.i32Ty});
  funcOp = mlir::func::FuncOp::create(mb.b, loc(), sym, fnTy);
  if (mb.opts.aotProfile == AotProfile::DevHotreload) {
    funcOp.setNoInline(true);
  }
  entryBlk = funcOp.addEntryBlock();
  exitBlk = createBlock();
  trapExitBlk = createBlock();
  mb.b.setInsertionPointToStart(entryBlk);

  engArg = entryBlk->getArgument(0);
  envArg = entryBlk->getArgument(1);
  mlir::Value argsPtr = entryBlk->getArgument(2);
  mlir::Value argcVal = entryBlk->getArgument(3);
  outValPtr = entryBlk->getArgument(4);

  const bool pureScalarFastFrame = mb.isPureScalarNoGcFn(fnIdx);
  if (pureScalarFastFrame) {
    // Pure-scalar no-GC function under `release-patchable`/`release-lto`: omit the 1,600B+
    // zero-initialized shadow frame so LLVM `Mem2Reg`/`SROA` promotes all locals to SSA registers
    // before post-`SROA` module inlining.
    const uint32_t maxCallArgs = maxCallArgCountStmts(fn.body);
    argBufCapacity = maxCallArgs;
    frameSlotCount = 0;
    nextFrameSlot = 0;
    if (maxCallArgs > 0) {
      argArrayBuf = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(maxCallArgs), 16);
      tmpValBuf = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
    } else {
      tmpValBuf = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
    }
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
    // Allocate zero-initialized GC-tracked `frame_mem` + `TsfgAotShadowFrame` (code_id = 0) + push!
    // Reserved fixed GC-rooted slots in `frame_mem`:
    //   0                         : envArgLocal
    //   1                         : ownEnvLocal
    //   2..(2+argBufCapacity-1)   : argArrayBuf (dynamically sized >= 16 call args)
    //   2+argBufCapacity          : callEnvScratch
    //   2+argBufCapacity+1        : tmpValBuf
    //   2+argBufCapacity+2        : tmpValBuf2
    //   2+argBufCapacity+3..      : locals & expression roots
    argBufCapacity = std::max<uint32_t>(16u, maxCallArgCountStmts(fn.body));
    const uint32_t fixedSlots = 2u + argBufCapacity + 3u;
    frameSlotCount = fixedSlots + static_cast<uint32_t>(fn.params.size()) + countVarsInStmts(fn.body) +
                     countExprsInStmts(fn.body) * 4u + 64u;
    frameMemPtr = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(frameSlotCount), 16);
    frameMemAnchor = frameMemPtr.getDefiningOp();

    envArgLocal = makeFrameSlotAt(0, "");
    ownEnvLocal = makeFrameSlotAt(1, "");
    argArrayBuf = makeFrameSlotAt(2, "").valPtr;
    callEnvScratch = makeFrameSlotAt(2u + argBufCapacity, "").valPtr;
    tmpValBuf = makeFrameSlotAt(2u + argBufCapacity + 1u, "").valPtr;
    tmpValBuf2 = makeFrameSlotAt(2u + argBufCapacity + 2u, "").valPtr;
    nextFrameSlot = fixedSlots;

    // Compact zero-init loop over all `frameSlotCount` packed TsfgVal slots.
    const unsigned usizeAlign = mb.isWasm32 ? 4u : 8u;
    auto initIdxPtr = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.usizeTy, mb.cI32(1), usizeAlign);
    mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cUsize(0), initIdxPtr);
    shadowFramePtr = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, mb.cI32(1), 8);
    curLineAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
    curColAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
    {
      bool hasSpan = !fn.span.file.empty() || fn.span.end > fn.span.start || fn.span.startLine > 0 || fn.span.startCol > 0;
      int32_t initLine = (hasSpan && fn.span.startLine >= 0) ? (fn.span.startLine + 1) : 0;
      int32_t initCol = (hasSpan && fn.span.startCol >= 0) ? (fn.span.startCol + 1) : 0;
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(initLine), curLineAlloca);
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(initCol), curColAlloca);
    }
    auto *zeroHdr = createBlock();
    auto *zeroBody = createBlock();
    auto *zeroDone = createBlock();
    mlir::cf::BranchOp::create(mb.b, loc(), zeroHdr);

    mb.b.setInsertionPointToStart(zeroHdr);
    auto zi = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.usizeTy, initIdxPtr);
    auto zCont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, zi, mb.cUsize(frameSlotCount));
    mlir::cf::CondBranchOp::create(mb.b, loc(), zCont, zeroBody, zeroDone);

    mb.b.setInsertionPointToStart(zeroBody);
    auto zSlotPtr = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, frameMemPtr,
                                              llvm::ArrayRef<mlir::LLVM::GEPArg>{zi.getResult()});
    mb.storeTsfgVal(zSlotPtr, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
    auto zNext = mlir::arith::AddIOp::create(mb.b, loc(), zi, mb.cUsize(1));
    mlir::LLVM::StoreOp::create(mb.b, loc(), zNext, initIdxPtr);
    mlir::cf::BranchOp::create(mb.b, loc(), zeroHdr);

    mb.b.setInsertionPointToStart(zeroDone);

    // Root incoming `envArg` in `frame_mem[0]` before pushing shadow frame!
    {
      auto envPay0 = mb.ptrToPay(envArg);
      auto envNN0 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, envPay0, mb.cI64(0));
      auto envTag0 = mlir::arith::SelectOp::create(mb.b, loc(), envNN0, mb.cI16(TAG_REF), mb.cI16(TAG_UNDEF));
      storeSlot(envArgLocal, {envTag0, envPay0});
    }

    // Populate TsfgAotShadowFrame { code_id=0, pc_offset=0, reserved=0, frame_mem, frame_len, prev }
    // `code_id == 0` with `frame_len % 16 == 0` enables GenGc conservative packed-TsfgVal tracing & relocation!
    auto pCode = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 0});
    auto pPc = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 1});
    auto pRes = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 2});
    auto pMem = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 3});
    auto pLen = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 4});
    auto pPrev = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 5});
    mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI64(0), pCode);
    mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(0), pPc);
    mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(0), pRes);
    mlir::LLVM::StoreOp::create(mb.b, loc(), frameMemPtr, pMem);
    mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cUsize(static_cast<int64_t>(frameSlotCount) * 16), pLen);
    mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cNullPtr(), pPrev);
    mb.callVoid("tsfg_rt_push_shadow_frame", {engArg, shadowFramePtr});
    mb.storeTsfgVal(outValPtr, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
  }

  // Unpack args[0..params.size()-1] into local slots!
  for (size_t i = 0; i < fn.params.size(); ++i) {
    auto slot = allocLocalSlot(fn.params[i].type);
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
    scopes.back()[fn.params[i].name] = slot;
    bool paramImm = !fn.params[i].captured && fn.params[i].envSlot < 0 &&
                    !isVarAssignedOrCapturedInStmts(fn.params[i].name, fn.body);
    recordLocalBinding(fn.params[i].name, fn.params[i].type, paramImm,
                       fn.params[i].captured || fn.params[i].envSlot >= 0, nullptr);
  }

  emitFuelCheck(1);

  // Allocate own lexical environment object rooted in `frame_mem[1]` (`ownEnvLocal`) if needed!
  if (fn.needsEnv) {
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

  FnLowerer::lowerStmts(fn.body);
  if (!isTerminated()) {
    emitSpanReleases();
    if (fn.kind == "constructor") {
      if (const auto *ts = lookupLocal("this")) mb.storeTsfgVal(outValPtr, loadSlot(*ts));
    }
    mlir::cf::BranchOp::create(mb.b, loc(), exitBlk);
  }

  // Cold trap unwind block: records this frame's source location and function name (zero cost on normal returns).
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

  mb.b.setInsertionPointToStart(exitBlk);
  if (shadowFramePtr) {
    mb.callVoid("tsfg_rt_pop_shadow_frame", {engArg, shadowFramePtr});
  }
  auto tr = mb.callRet("tsfg_rt_get_trap", mb.i32Ty, {engArg});
  auto ex = mb.callRet("tsfg_rt_has_exc", mb.i32Ty, {engArg});
  auto status = mlir::arith::OrIOp::create(mb.b, loc(), tr, ex);
  mlir::func::ReturnOp::create(mb.b, loc(), mlir::ValueRange{status});
  return true;
}

} // namespace tsfg::unified::aot
