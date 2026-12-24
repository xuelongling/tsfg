// SPDX-License-Identifier: MIT
#include "aot-module-ctx.h"

namespace tsfg::unified::aot {

BoxedVal FnLowerer::lowerArrOpExpr(const HirExpr *e) {
  if (!e->optional && e->receiver && e->receiver->kind == "local") {
    if (const auto *sv = lookupSmallVec(e->receiver->name)) {
      if (e->op == "length") {
        BoxedVal sp = loadSlot(sv->spillSlot);
        auto isInline = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                                    sp.tag, mb.cI16(TAG_UNDEF));
        auto *inlB = createBlock();
        auto *heapB = createBlock();
        auto *mergeB = createBlock();
        auto resAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
        mlir::cf::CondBranchOp::create(mb.b, loc(), isInline, inlB, heapB);
        mb.b.setInsertionPointToStart(inlB);
        mlir::LLVM::StoreOp::create(mb.b, loc(),
                                    mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, sv->lenAlloca),
                                    resAlloca);
        mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
        mb.b.setInsertionPointToStart(heapB);
        mlir::LLVM::StoreOp::create(mb.b, loc(),
                                    emitContainerLenVal(sp, sv->arrTy),
                                    resAlloca);
        mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
        mb.b.setInsertionPointToStart(mergeB);
        return {mb.cI16(TAG_U32), mb.i32ToPay(mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, resAlloca))};
      }
      if (e->op == "push" && e->args.size() == 1 && e->args[0] && e->args[0]->kind != "spread") {
        BoxedVal ev = emitObjCloneIfValue(lowerExpr(e->args[0].get()), sv->elemTy, e->args[0].get());
        if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        BoxedVal sp = loadSlot(sv->spillSlot);
        auto isInline = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                                    sp.tag, mb.cI16(TAG_UNDEF));
        auto *inlChkB = createBlock();
        auto *inlFastB = createBlock();
        auto *spillB = createBlock();
        auto *heapPushB = createBlock();
        auto *doneB = createBlock();
        auto resLenAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
        mlir::cf::CondBranchOp::create(mb.b, loc(), isInline, inlChkB, heapPushB);

        mb.b.setInsertionPointToStart(inlChkB);
        mlir::Value curLen = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, sv->lenAlloca);
        auto hasRoom = mlir::arith::CmpIOp::create(
            mb.b, loc(), mlir::arith::CmpIPredicate::ult, curLen, mb.cI32(static_cast<int32_t>(sv->inlineCap)));
        mlir::cf::CondBranchOp::create(mb.b, loc(), hasRoom, inlFastB, spillB);

        mb.b.setInsertionPointToStart(inlFastB);
        auto slotPtr = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, sv->inlineBufPtr,
                                                 llvm::ArrayRef<mlir::LLVM::GEPArg>{curLen});
        mb.storeTsfgVal(slotPtr, ev);
        mlir::Value nextLen = mlir::arith::AddIOp::create(mb.b, loc(), curLen, mb.cI32(1));
        mlir::LLVM::StoreOp::create(mb.b, loc(), nextLen, sv->lenAlloca);
        mlir::LLVM::StoreOp::create(mb.b, loc(), nextLen, resLenAlloca);
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);

        mb.b.setInsertionPointToStart(spillB);
        LocalSlot evSlot = rootVal(ev, sv->elemTy);
        mlir::Value spillLen = mb.cI32(static_cast<int32_t>(sv->inlineCap + 1));
        uint32_t spillKind = arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(sv->arrTy), mb.prog);
        mlir::Value spillPtr;
        if (spillKind == 1u) {
          spillPtr = mb.callRet("tsfg_rt_alloc_byte_array", mb.ptrTy, {engArg, spillLen});
        } else if (spillKind >= 2u) {
          spillPtr = mb.callRet("tsfg_rt_alloc_packed_array", mb.ptrTy,
                                {engArg, mb.cI32(static_cast<int32_t>(spillKind)), spillLen});
        } else {
          spillPtr = mb.callRet("tsfg_rt_alloc_array", mb.ptrTy, {engArg, spillLen});
        }
        emitCheckTrapOnly();
        storeSlot(sv->spillSlot, {mb.cI16(TAG_ARRAY), mb.ptrToPay(spillPtr)});
        for (uint32_t k = 0; k < sv->inlineCap; ++k) {
          auto kp = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, sv->inlineBufPtr,
                                              llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(k)});
          BoxedVal kv = mb.loadTsfgVal(kp);
          mb.storeTsfgVal(kp, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
          emitArraySetSlot(sv->spillSlot, mb.cI32(static_cast<int32_t>(k)), kv);
        }
        emitArraySetSlot(sv->spillSlot, mb.cI32(static_cast<int32_t>(sv->inlineCap)), loadSlot(evSlot));
        mlir::LLVM::StoreOp::create(mb.b, loc(), spillLen, resLenAlloca);
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);

        mb.b.setInsertionPointToStart(heapPushB);
        mlir::Value hNewLen = emitArrayPushSlot(sv->spillSlot, ev);
        mlir::LLVM::StoreOp::create(mb.b, loc(), hNewLen, resLenAlloca);
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);

        mb.b.setInsertionPointToStart(doneB);
        return {mb.cI16(TAG_U32), mb.i32ToPay(mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, resLenAlloca))};
      }
      if (e->op == "pop") {
        BoxedVal sp = loadSlot(sv->spillSlot);
        auto isInline = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                                    sp.tag, mb.cI16(TAG_UNDEF));
        auto *inlB = createBlock();
        auto *inlNonEmptyB = createBlock();
        auto *heapB = createBlock();
        auto *doneB = createBlock();
        auto resSlot = allocLocalSlot(e->type);
        storeSlot(resSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
        mlir::cf::CondBranchOp::create(mb.b, loc(), isInline, inlB, heapB);

        mb.b.setInsertionPointToStart(inlB);
        mlir::Value curLen = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, sv->lenAlloca);
        auto nonZero = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ugt, curLen, mb.cI32(0));
        mlir::cf::CondBranchOp::create(mb.b, loc(), nonZero, inlNonEmptyB, doneB);

        mb.b.setInsertionPointToStart(inlNonEmptyB);
        mlir::Value newLen = mlir::arith::SubIOp::create(mb.b, loc(), curLen, mb.cI32(1));
        mlir::LLVM::StoreOp::create(mb.b, loc(), newLen, sv->lenAlloca);
        auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, sv->inlineBufPtr,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{newLen});
        BoxedVal popped = mb.loadTsfgVal(ep);
        mb.storeTsfgVal(ep, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
        storeSlot(resSlot, popped);
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);

        mb.b.setInsertionPointToStart(heapB);
        auto arrPtr = mb.payToPtr(sp.pay);
        if (mb.useSret) {
          mb.callVoid("tsfg_rt_array_pop", {tmpValBuf, engArg, arrPtr});
          emitCheckTrapOrExc();
          if (!isTerminated()) storeSlot(resSlot, mb.loadTsfgVal(tmpValBuf));
        } else {
          auto pair = mb.callRet("tsfg_rt_array_pop", mb.sysvPairTy, {engArg, arrPtr});
          emitCheckTrapOrExc();
          if (!isTerminated()) storeSlot(resSlot, mb.unpackSysvTsfgVal(pair));
        }
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);

        mb.b.setInsertionPointToStart(doneB);
        return loadSlot(resSlot);
      }
    }
  }
  BoxedVal rawArr = lowerExpr(e->receiver.get());
  std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
  std::string arrElemTy = e->receiver ? unwrapArrayElemTypeAot(e->receiver->type) : "";
  return withOptionalRecv(rawArr, e->optional, e->type, [&](BoxedVal arr) -> BoxedVal {
    auto arrSlot = rootVal(arr, recvBaseTy);
    if (e->op == "length") {
      auto l = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
      return {mb.cI16(TAG_U32), mb.i32ToPay(l)};
    }
    if (e->op == "push") {
      if (e->args.empty()) {
        return {mb.cI16(TAG_U32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))};
      }
      mlir::Value newLen = mb.cI32(0);
      for (const auto &a : e->args) {
        if (a && a->kind == "spread") {
          auto srcSlot = rootVal(lowerExpr(a->left.get()), a->left ? a->left->type : "");
          emitArrayCopyIntoSlot(arrSlot, srcSlot, a->left ? llvm::StringRef(a->left->type) : llvm::StringRef(""));
          newLen = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
        } else {
          BoxedVal ev = lowerExpr(a.get());
          newLen = emitArrayPushSlot(arrSlot, ev);
        }
      }
      return {mb.cI16(TAG_U32), mb.i32ToPay(newLen)};
    }
    if (e->op == "pop") {
      uint32_t pk = (!isSpanType(recvBaseTy) && !isUnionType(recvBaseTy) && isArrayType(recvBaseTy))
                        ? arrayFastKindForElemTypeAot(arrElemTy, mb.prog)
                        : 0u;
      auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
      if (mb.useLinuxX64FastIntrinsics() && pk >= 1u) {
        auto pair = mb.callRet("__tsfg_rt_packed_arr_pop", mb.sysvPairTy,
                               {engArg, arrPtr, mb.cI32(static_cast<int32_t>(pk))});
        emitCheckTrapOrExc();
        return mb.unpackSysvTsfgVal(pair);
      }
      if (mb.useSret) {
        mb.callVoid("tsfg_rt_array_pop", {tmpValBuf, engArg, arrPtr});
        emitCheckTrapOrExc();
        return mb.loadTsfgVal(tmpValBuf);
      }
      auto pair = mb.callRet("tsfg_rt_array_pop", mb.sysvPairTy, {engArg, arrPtr});
      emitCheckTrapOrExc();
      return mb.unpackSysvTsfgVal(pair);
    }
    if (e->op == "includes" || e->op == "indexOf") {
      bool isInc = (e->op == "includes");
      auto valSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr));
      BoxedVal fromRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                             ? lowerExpr(e->args[1].get())
                             : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
      auto startIdx = emitClampArrIndexVal(fromRaw, len32, mb.cI32(0));
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(startIdx)}, "i32");
      auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
      auto resSlot = rootVal(isInc ? BoxedVal{mb.cI16(TAG_BOOL), mb.cI64(0)}
                                   : BoxedVal{mb.cI16(TAG_I32), mb.i32ToPay(mb.cI32(-1))},
                             e->type);
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *foundB = createBlock();
      auto *stepB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto cl = mb.payToI32(loadSlot(lenSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      auto el = emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy);
      auto targetV = loadSlot(valSlot);
      auto eq = mb.callFuncRet("tsfg_strict_eq_helper", mb.i1Ty,
                               {engArg, el.tag, el.pay, targetV.tag, targetV.pay, mb.cI1(isInc)});
      mlir::cf::CondBranchOp::create(mb.b, loc(), eq, foundB, stepB);
      mb.b.setInsertionPointToStart(foundB);
      if (isInc) storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
      else storeSlot(resSlot, loadSlot(idxSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(stepB);
      auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (e->op == "lastIndexOf") {
      auto valSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr));
      BoxedVal fromRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                             ? lowerExpr(e->args[1].get())
                             : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
      auto last32 = mlir::arith::SubIOp::create(mb.b, loc(), len32, mb.cI32(1));
      mlir::Value startIdx = last32;
      if (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef") {
        auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, fromRaw.tag, mb.cI16(TAG_UNDEF));
        auto f32 = mb.payToI32(fromRaw.pay);
        auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, f32, mb.cI32(0));
        auto fromNeg = mlir::arith::AddIOp::create(mb.b, loc(), len32, f32);
        auto tooHi = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, f32, last32);
        auto fromPos = mlir::arith::SelectOp::create(mb.b, loc(), tooHi, last32, f32);
        auto computed = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, fromNeg, fromPos);
        startIdx = mlir::arith::SelectOp::create(mb.b, loc(), isU, last32, computed);
      }
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(startIdx)}, "i32");
      auto resSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(mb.cI32(-1))}, "i32");
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *foundB = createBlock();
      auto *stepB = createBlock();
      auto *doneB = createBlock();
      auto hasEl = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, len32, mb.cI32(0));
      mlir::cf::CondBranchOp::create(mb.b, loc(), hasEl, hdrB, doneB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, ci, mb.cI32(0));
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      auto el = emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy);
      auto targetV = loadSlot(valSlot);
      auto eq = mb.callFuncRet("tsfg_strict_eq_helper", mb.i1Ty,
                               {engArg, el.tag, el.pay, targetV.tag, targetV.pay, mb.cI1(false)});
      mlir::cf::CondBranchOp::create(mb.b, loc(), eq, foundB, stepB);
      mb.b.setInsertionPointToStart(foundB);
      storeSlot(resSlot, loadSlot(idxSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(stepB);
      auto ni = mlir::arith::SubIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (e->op == "fill") {
      auto valSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr), arrElemTy);
      BoxedVal stRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                           ? lowerExpr(e->args[1].get())
                           : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto stRawSlot = rootVal(stRaw, "i32");
      BoxedVal enRaw = (e->args.size() > 2 && e->args[2] && e->args[2]->kind != "undef")
                           ? lowerExpr(e->args[2].get())
                           : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
      auto st32 = emitClampArrIndexVal(loadSlot(stRawSlot), len32, mb.cI32(0));
      auto en32 = emitClampArrIndexVal(enRaw, len32, len32);
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(st32)}, "i32");
      auto enSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(en32)}, "i32");
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto ce = mb.payToI32(loadSlot(enSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, ce);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      emitArraySetSlot(arrSlot, ci, loadSlot(valSlot));
      auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(arrSlot);
    }
    if (e->op == "slice") {
      BoxedVal stRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                           ? lowerExpr(e->args[0].get())
                           : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto stRawSlot = rootVal(stRaw, "i32");
      BoxedVal enRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                           ? lowerExpr(e->args[1].get())
                           : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
      auto st32 = emitClampArrIndexVal(loadSlot(stRawSlot), len32, mb.cI32(0));
      auto en32 = emitClampArrIndexVal(enRaw, len32, len32);
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(st32)}, "i32");
      auto enSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(en32)}, "i32");
      auto outSlot = rootVal(
          emitAllocEmptyArrayForType(!e->type.empty() ? llvm::StringRef(e->type) : llvm::StringRef(recvBaseTy)),
          e->type);
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto ce = mb.payToI32(loadSlot(enSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, ce);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      auto el = emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy);
      emitArrayPushSlot(outSlot, el);
      auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(outSlot);
    }
    if (e->op == "concat") {
      auto outSlot = rootVal(
          emitAllocEmptyArrayForType(!e->type.empty() ? llvm::StringRef(e->type) : llvm::StringRef(recvBaseTy)),
          e->type);
      emitArrayCopyIntoSlot(outSlot, arrSlot, recvBaseTy);
      auto appendItem = [&](const LocalSlot &itemSlot, llvm::StringRef itemTy) {
        if (isStaticPureArrayAot(itemTy)) {
          emitArrayCopyIntoSlot(outSlot, itemSlot, itemTy);
        } else if (mayContainArrayAot(itemTy)) {
          BoxedVal iv = loadSlot(itemSlot);
          auto isArr = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                                   iv.tag, mb.cI16(TAG_ARRAY));
          auto *copyB = createBlock();
          auto *pushB = createBlock();
          auto *doneB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), isArr, copyB, pushB);
          mb.b.setInsertionPointToStart(copyB);
          emitArrayCopyIntoSlot(outSlot, itemSlot, "");
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          mb.b.setInsertionPointToStart(pushB);
          emitArrayPushSlot(outSlot, loadSlot(itemSlot));
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          mb.b.setInsertionPointToStart(doneB);
        } else {
          emitArrayPushSlot(outSlot, loadSlot(itemSlot));
        }
      };
      for (const auto &a : e->args) {
        if (a && a->kind == "spread") {
          auto srcSlot = rootVal(lowerExpr(a->left.get()), a->left ? a->left->type : "");
          std::string spreadElemTy = a->left ? unwrapArrayElemTypeAot(a->left->type) : "";
          llvm::StringRef srcTy = a->left ? llvm::StringRef(a->left->type) : llvm::StringRef("");
          if (!mayContainArrayAot(spreadElemTy)) {
            emitArrayCopyIntoSlot(outSlot, srcSlot, srcTy);
          } else {
            auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(emitContainerLenVal(loadSlot(srcSlot), srcTy))}, "i32");
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto cl = mb.payToI32(loadSlot(lenSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            auto elSlot = rootVal(emitContainerGetVal(loadSlot(srcSlot), ci, srcTy), spreadElemTy);
            appendItem(elSlot, spreadElemTy);
            auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
          }
        } else {
          auto itemSlot = rootVal(lowerExpr(a.get()), a ? a->type : "");
          appendItem(itemSlot, a ? llvm::StringRef(a->type) : llvm::StringRef(""));
        }
      }
      return loadSlot(outSlot);
    }
    if (e->op == "reverse") {
      auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
      auto half32 = mlir::arith::ShRUIOp::create(mb.b, loc(), len32, mb.cI32(1));
      auto jInit = mlir::arith::SubIOp::create(mb.b, loc(), len32, mb.cI32(1));
      auto iSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto jSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(jInit)}, "i32");
      auto halfSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(half32)}, "i32");
      auto aSlot = allocLocalSlot(arrElemTy);
      auto bSlot = allocLocalSlot(arrElemTy);
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(iSlot).pay);
      auto ch = mb.payToI32(loadSlot(halfSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, ch);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      auto cj = mb.payToI32(loadSlot(jSlot).pay);
      storeSlot(aSlot, emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy));
      storeSlot(bSlot, emitContainerGetVal(loadSlot(arrSlot), cj, recvBaseTy));
      emitArraySetSlot(arrSlot, ci, loadSlot(bSlot));
      emitArraySetSlot(arrSlot, cj, loadSlot(aSlot));
      storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ci, mb.cI32(1)))});
      storeSlot(jSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::SubIOp::create(mb.b, loc(), cj, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(arrSlot);
    }
    if (e->op == "shift") {
      auto resSlot = rootVal({mb.cI16(TAG_UNDEF), mb.cI64(0)}, e->type);
      auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
      auto hasEl = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, len32, mb.cI32(0));
      auto *nonEmptyB = createBlock();
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *resizeB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), hasEl, nonEmptyB, doneB);
      mb.b.setInsertionPointToStart(nonEmptyB);
      storeSlot(resSlot, emitContainerGetVal(loadSlot(arrSlot), mb.cI32(0), recvBaseTy));
      auto last32 = mlir::arith::SubIOp::create(mb.b, loc(), len32, mb.cI32(1));
      auto lastSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(last32)}, "i32");
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto cl = mb.payToI32(loadSlot(lastSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, resizeB);
      mb.b.setInsertionPointToStart(bodyB);
      auto nxt = mlir::arith::AddIOp::create(mb.b, loc(), ci, mb.cI32(1));
      auto v = emitContainerGetVal(loadSlot(arrSlot), nxt, recvBaseTy);
      emitArraySetSlot(arrSlot, ci, v);
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nxt)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(resizeB);
      emitArrayResizeShrinkSlot(arrSlot, mb.payToI32(loadSlot(lastSlot).pay));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (e->op == "unshift") {
      if (e->args.empty()) {
        return {mb.cI16(TAG_U32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))};
      }
      auto prefixSlot = rootVal(emitAllocEmptyArray());
      for (const auto &a : e->args) {
        if (a && a->kind == "spread") {
          auto srcSlot = rootVal(lowerExpr(a->left.get()), a->left ? a->left->type : "");
          emitArrayCopyIntoSlot(prefixSlot, srcSlot, a->left ? llvm::StringRef(a->left->type) : llvm::StringRef(""));
        } else {
          BoxedVal ev = lowerExpr(a.get());
          emitArrayPushSlot(prefixSlot, ev);
        }
      }
      auto k32 = emitContainerLenVal(loadSlot(prefixSlot), "");
      auto oldLen32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
      auto kSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(k32)}, "i32");
      auto oldLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(oldLen32)}, "i32");
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto hasItems = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, k32, mb.cI32(0));
      auto *growHdr = createBlock();
      auto *growBody = createBlock();
      auto *shiftInit = createBlock();
      auto *shiftHdr = createBlock();
      auto *shiftBody = createBlock();
      auto *copyInit = createBlock();
      auto *copyHdr = createBlock();
      auto *copyBody = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), hasItems, growHdr, doneB);

      mb.b.setInsertionPointToStart(growHdr);
      emitFuelCheck(2);
      auto gi = mb.payToI32(loadSlot(idxSlot).pay);
      auto gk = mb.payToI32(loadSlot(kSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, gi, gk),
          growBody, shiftInit);
      mb.b.setInsertionPointToStart(growBody);
      emitArrayPushSlot(arrSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), gi, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), growHdr);

      mb.b.setInsertionPointToStart(shiftInit);
      auto sStart = mlir::arith::SubIOp::create(mb.b, loc(), mb.payToI32(loadSlot(oldLenSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(sStart)});
      mlir::cf::BranchOp::create(mb.b, loc(), shiftHdr);
      mb.b.setInsertionPointToStart(shiftHdr);
      emitFuelCheck(2);
      auto si = mb.payToI32(loadSlot(idxSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, si, mb.cI32(0)),
          shiftBody, copyInit);
      mb.b.setInsertionPointToStart(shiftBody);
      auto sv = emitContainerGetVal(loadSlot(arrSlot), si, recvBaseTy);
      auto destIdx = mlir::arith::AddIOp::create(mb.b, loc(), si, mb.payToI32(loadSlot(kSlot).pay));
      emitArraySetSlot(arrSlot, destIdx, sv);
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::SubIOp::create(mb.b, loc(), si, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), shiftHdr);

      mb.b.setInsertionPointToStart(copyInit);
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
      mlir::cf::BranchOp::create(mb.b, loc(), copyHdr);
      mb.b.setInsertionPointToStart(copyHdr);
      emitFuelCheck(2);
      auto pi = mb.payToI32(loadSlot(idxSlot).pay);
      auto pk = mb.payToI32(loadSlot(kSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, pi, pk),
          copyBody, doneB);
      mb.b.setInsertionPointToStart(copyBody);
      auto pv = emitContainerGetVal(loadSlot(prefixSlot), pi, "");
      emitArraySetSlot(arrSlot, pi, pv);
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), pi, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), copyHdr);

      mb.b.setInsertionPointToStart(doneB);
      return {mb.cI16(TAG_U32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))};
    }
    if (e->op == "map" || e->op == "filter" || e->op == "find" || e->op == "findIndex" ||
        e->op == "every" || e->op == "some" || e->op == "forEach") {
      const HirExpr *cbExpr = !e->args.empty() ? e->args[0].get() : nullptr;
      auto cbSlot = rootVal(lowerExpr(cbExpr));
      uint16_t cbArity = resolveCallbackArityAot(cbExpr, mb.prog, 1, 3);
      auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))}, "i32");
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto elemSlot = allocLocalSlot(arrElemTy);
      LocalSlot resSlot;
      if (e->op == "map" || e->op == "filter") {
        llvm::StringRef resTy = (e->op == "filter" && e->type.empty()) ? llvm::StringRef(recvBaseTy) : llvm::StringRef(e->type);
        resSlot = rootVal(emitAllocEmptyArrayForType(resTy), e->type);
      }
      else if (e->op == "findIndex") resSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(mb.cI32(-1))}, "i32");
      else if (e->op == "every") resSlot = rootVal({mb.cI16(TAG_BOOL), mb.cI64(1)}, "bool");
      else if (e->op == "some") resSlot = rootVal({mb.cI16(TAG_BOOL), mb.cI64(0)}, "bool");
      else resSlot = rootVal({mb.cI16(TAG_UNDEF), mb.cI64(0)}, e->type);

      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *stepB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto cl = mb.payToI32(loadSlot(lenSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);

      mb.b.setInsertionPointToStart(bodyB);
      storeSlot(elemSlot, emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy));
      BoxedVal cbRes = emitInvokeClosureSlots(cbSlot, {elemSlot, idxSlot, arrSlot}, cbArity, "");
      if (e->op == "map") {
        emitArrayPushSlot(resSlot, cbRes);
        mlir::cf::BranchOp::create(mb.b, loc(), stepB);
      } else if (e->op == "filter") {
        auto *pushB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(cbRes), pushB, stepB);
        mb.b.setInsertionPointToStart(pushB);
        emitArrayPushSlot(resSlot, loadSlot(elemSlot));
        mlir::cf::BranchOp::create(mb.b, loc(), stepB);
      } else if (e->op == "find") {
        auto *hitB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(cbRes), hitB, stepB);
        mb.b.setInsertionPointToStart(hitB);
        storeSlot(resSlot, loadSlot(elemSlot));
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      } else if (e->op == "findIndex") {
        auto *hitB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(cbRes), hitB, stepB);
        mb.b.setInsertionPointToStart(hitB);
        storeSlot(resSlot, loadSlot(idxSlot));
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      } else if (e->op == "every") {
        auto *failB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(cbRes), stepB, failB);
        mb.b.setInsertionPointToStart(failB);
        storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      } else if (e->op == "some") {
        auto *hitB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(cbRes), hitB, stepB);
        mb.b.setInsertionPointToStart(hitB);
        storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      } else {
        mlir::cf::BranchOp::create(mb.b, loc(), stepB);
      }

      mb.b.setInsertionPointToStart(stepB);
      auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (e->op == "reduce") {
      const HirExpr *cbExpr = !e->args.empty() ? e->args[0].get() : nullptr;
      auto cbSlot = rootVal(lowerExpr(cbExpr));
      uint16_t cbArity = resolveCallbackArityAot(cbExpr, mb.prog, 2, 4);
      bool hasInit = (e->args.size() >= 2 && e->args[1] != nullptr);
      auto accSlot = allocLocalSlot(e->type);
      auto idxSlot = allocLocalSlot("i32");
      if (hasInit) {
        storeSlot(accSlot, lowerExpr(e->args[1].get()));
        storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
      } else {
        // Traps RT_TRAP_BOUNDS if array is empty!
        storeSlot(accSlot, emitContainerGetVal(loadSlot(arrSlot), mb.cI32(0), recvBaseTy));
        storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(1)});
      }
      auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))}, "i32");
      auto elemSlot = allocLocalSlot(arrElemTy);
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto cl = mb.payToI32(loadSlot(lenSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      storeSlot(elemSlot, emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy));
      BoxedVal nextAcc = emitInvokeClosureSlots(cbSlot, {accSlot, elemSlot, idxSlot, arrSlot}, cbArity, e->type);
      storeSlot(accSlot, nextAcc);
      auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(accSlot);
    }
    if (e->op == "join") {
      LocalSlot sepSlot = allocLocalSlot("string");
      if (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef") {
        BoxedVal rawSep = lowerExpr(e->args[0].get());
        storeSlot(sepSlot, rawSep);
        auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                               rawSep.tag, mb.cI16(TAG_UNDEF));
        auto *defSepB = createBlock();
        auto *haveSepB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), isU, defSepB, haveSepB);
        mb.b.setInsertionPointToStart(defSepB);
        storeSlot(sepSlot, emitMakeStrLit(","));
        mlir::cf::BranchOp::create(mb.b, loc(), haveSepB);
        mb.b.setInsertionPointToStart(haveSepB);
      } else {
        storeSlot(sepSlot, emitMakeStrLit(","));
      }
      auto outSlot = rootVal(emitMakeStrLit(""), "string");
      auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))}, "i32");
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto elemStrSlot = allocLocalSlot("string");
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *addSepB = createBlock();
      auto *elemB = createBlock();
      auto *appendB = createBlock();
      auto *stepB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto cl = mb.payToI32(loadSlot(lenSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      auto gt0 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, ci, mb.cI32(0));
      mlir::cf::CondBranchOp::create(mb.b, loc(), gt0, addSepB, elemB);
      mb.b.setInsertionPointToStart(addSepB);
      storeSlot(outSlot, emitStrConcatSlots(outSlot, sepSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), elemB);
      mb.b.setInsertionPointToStart(elemB);
      auto el = emitContainerGetVal(loadSlot(arrSlot), mb.payToI32(loadSlot(idxSlot).pay), recvBaseTy);
      auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, el.tag, mb.cI16(TAG_UNDEF));
      auto isN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, el.tag, mb.cI16(TAG_NULL));
      auto isNullish = mlir::arith::OrIOp::create(mb.b, loc(), isU, isN);
      auto elSlot = rootVal(el, arrElemTy);
      mlir::cf::CondBranchOp::create(mb.b, loc(), isNullish, stepB, appendB);
      mb.b.setInsertionPointToStart(appendB);
      storeSlot(elemStrSlot, emitValToStringBoxed(loadSlot(elSlot)));
      storeSlot(outSlot, emitStrConcatSlots(outSlot, elemStrSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), stepB);
      mb.b.setInsertionPointToStart(stepB);
      auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(outSlot);
    }
    if (e->op == "splice") {
      auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
      auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
      auto delArrSlot = rootVal(
          emitAllocEmptyArrayForType(!e->type.empty() ? llvm::StringRef(e->type) : llvm::StringRef(recvBaseTy)),
          e->type);
      auto startSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
      auto delCntSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      if (!e->args.empty()) {
        BoxedVal stRaw = lowerExpr(e->args[0].get());
        auto st32 = mb.payToI32(stRaw.pay);
        auto curLen = mb.payToI32(loadSlot(lenSlot).pay);
        auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, st32, mb.cI32(0));
        auto negAdj = mlir::arith::AddIOp::create(mb.b, loc(), curLen, st32);
        auto negClamped = mlir::arith::SelectOp::create(
            mb.b, loc(),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, negAdj, mb.cI32(0)),
            mb.cI32(0), negAdj);
        auto posClamped = mlir::arith::SelectOp::create(
            mb.b, loc(),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, st32, curLen),
            curLen, st32);
        auto normSt = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, negClamped, posClamped);
        storeSlot(startSlot, {mb.cI16(TAG_I32), mb.i32ToPay(normSt)});
        auto maxDel = mlir::arith::SubIOp::create(mb.b, loc(), curLen, normSt);
        if (e->args.size() < 2 || !e->args[1] || e->args[1]->kind == "undef") {
          storeSlot(delCntSlot, {mb.cI16(TAG_I32), mb.i32ToPay(maxDel)});
        } else {
          auto maxDelSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(maxDel)}, "i32");
          BoxedVal dRaw = lowerExpr(e->args[1].get());
          auto md = mb.payToI32(loadSlot(maxDelSlot).pay);
          auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, dRaw.tag, mb.cI16(TAG_UNDEF));
          auto d32 = mb.payToI32(dRaw.pay);
          auto dLo = mlir::arith::SelectOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, d32, mb.cI32(0)),
              mb.cI32(0), d32);
          auto dHi = mlir::arith::SelectOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, dLo, md),
              md, dLo);
          auto normDel = mlir::arith::SelectOp::create(mb.b, loc(), isU, md, dHi);
          storeSlot(delCntSlot, {mb.cI16(TAG_I32), mb.i32ToPay(normDel)});
        }
      }
      auto insSlot = rootVal(emitAllocEmptyArray());
      for (size_t ai = 2; ai < e->args.size(); ++ai) {
        const auto &a = e->args[ai];
        if (a && a->kind == "spread") {
          auto srcSlot = rootVal(lowerExpr(a->left.get()), a->left ? a->left->type : "");
          emitArrayCopyIntoSlot(insSlot, srcSlot, a->left ? llvm::StringRef(a->left->type) : llvm::StringRef(""));
        } else {
          BoxedVal ev = lowerExpr(a.get());
          emitArrayPushSlot(insSlot, ev);
        }
      }
      auto insLen32 = emitContainerLenVal(loadSlot(insSlot), "");
      auto insLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(insLen32)}, "i32");
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");

      // 1. Copy deleted elements into delArrSlot
      auto *delHdr = createBlock();
      auto *delBody = createBlock();
      auto *shiftCheck = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), delHdr);
      mb.b.setInsertionPointToStart(delHdr);
      emitFuelCheck(2);
      auto di = mb.payToI32(loadSlot(idxSlot).pay);
      auto dc = mb.payToI32(loadSlot(delCntSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, di, dc),
          delBody, shiftCheck);
      mb.b.setInsertionPointToStart(delBody);
      auto dSrc = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(startSlot).pay), di);
      emitArrayPushSlot(delArrSlot, emitContainerGetVal(loadSlot(arrSlot), dSrc, recvBaseTy));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), di, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), delHdr);

      // 2. Shift tail left (shrink) or right (grow)
      mb.b.setInsertionPointToStart(shiftCheck);
      auto stV = mb.payToI32(loadSlot(startSlot).pay);
      auto delV = mb.payToI32(loadSlot(delCntSlot).pay);
      auto insV = mb.payToI32(loadSlot(insLenSlot).pay);
      auto origLenV = mb.payToI32(loadSlot(lenSlot).pay);
      auto tailStartV = mlir::arith::AddIOp::create(mb.b, loc(), stV, delV);
      auto tailLenV = mlir::arith::SubIOp::create(mb.b, loc(), origLenV, tailStartV);
      auto newLenV = mlir::arith::AddIOp::create(mb.b, loc(), mlir::arith::SubIOp::create(mb.b, loc(), origLenV, delV), insV);
      auto tailStartSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(tailStartV)}, "i32");
      auto tailLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(tailLenV)}, "i32");
      auto newLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(newLenV)}, "i32");

      auto isShrink = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, insV, delV);
      auto *shrinkInit = createBlock();
      auto *shLHdr = createBlock();
      auto *shLBody = createBlock();
      auto *shLResize = createBlock();
      auto *growChk = createBlock();
      auto *growInit = createBlock();
      auto *grHdr = createBlock();
      auto *grBody = createBlock();
      auto *shRInit = createBlock();
      auto *shRHdr = createBlock();
      auto *shRBody = createBlock();
      auto *insInit = createBlock();
      auto *insHdr = createBlock();
      auto *insBody = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isShrink, shrinkInit, growChk);

      mb.b.setInsertionPointToStart(shrinkInit);
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
      mlir::cf::BranchOp::create(mb.b, loc(), shLHdr);
      mb.b.setInsertionPointToStart(shLHdr);
      emitFuelCheck(2);
      auto sli = mb.payToI32(loadSlot(idxSlot).pay);
      auto sln = mb.payToI32(loadSlot(tailLenSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, sli, sln),
          shLBody, shLResize);
      mb.b.setInsertionPointToStart(shLBody);
      auto srcI = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(tailStartSlot).pay), sli);
      auto valL = emitContainerGetVal(loadSlot(arrSlot), srcI, recvBaseTy);
      auto dstI = mlir::arith::AddIOp::create(
          mb.b, loc(),
          mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(startSlot).pay), mb.payToI32(loadSlot(insLenSlot).pay)),
          sli);
      emitArraySetSlot(arrSlot, dstI, valL);
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), sli, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), shLHdr);
      mb.b.setInsertionPointToStart(shLResize);
      emitArrayResizeShrinkSlot(arrSlot, mb.payToI32(loadSlot(newLenSlot).pay));
      mlir::cf::BranchOp::create(mb.b, loc(), insInit);

      mb.b.setInsertionPointToStart(growChk);
      auto isGrow = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt,
                                               mb.payToI32(loadSlot(insLenSlot).pay), mb.payToI32(loadSlot(delCntSlot).pay));
      mlir::cf::CondBranchOp::create(mb.b, loc(), isGrow, growInit, insInit);

      mb.b.setInsertionPointToStart(growInit);
      auto diffV = mlir::arith::SubIOp::create(mb.b, loc(), mb.payToI32(loadSlot(insLenSlot).pay), mb.payToI32(loadSlot(delCntSlot).pay));
      auto diffSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(diffV)}, "i32");
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
      mlir::cf::BranchOp::create(mb.b, loc(), grHdr);
      mb.b.setInsertionPointToStart(grHdr);
      emitFuelCheck(2);
      auto gi = mb.payToI32(loadSlot(idxSlot).pay);
      auto gd = mb.payToI32(loadSlot(diffSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, gi, gd),
          grBody, shRInit);
      mb.b.setInsertionPointToStart(grBody);
      emitArrayPushSlot(arrSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), gi, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), grHdr);

      mb.b.setInsertionPointToStart(shRInit);
      auto lastTail = mlir::arith::SubIOp::create(mb.b, loc(), mb.payToI32(loadSlot(tailLenSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(lastTail)});
      mlir::cf::BranchOp::create(mb.b, loc(), shRHdr);
      mb.b.setInsertionPointToStart(shRHdr);
      emitFuelCheck(2);
      auto sri = mb.payToI32(loadSlot(idxSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, sri, mb.cI32(0)),
          shRBody, insInit);
      mb.b.setInsertionPointToStart(shRBody);
      auto rSrcI = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(tailStartSlot).pay), sri);
      auto valR = emitContainerGetVal(loadSlot(arrSlot), rSrcI, recvBaseTy);
      auto rDstI = mlir::arith::AddIOp::create(
          mb.b, loc(),
          mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(startSlot).pay), mb.payToI32(loadSlot(insLenSlot).pay)),
          sri);
      emitArraySetSlot(arrSlot, rDstI, valR);
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::SubIOp::create(mb.b, loc(), sri, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), shRHdr);

      // 3. Write inserted items into arrSlot[start .. start + insLen)
      mb.b.setInsertionPointToStart(insInit);
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
      mlir::cf::BranchOp::create(mb.b, loc(), insHdr);
      mb.b.setInsertionPointToStart(insHdr);
      emitFuelCheck(2);
      auto ii = mb.payToI32(loadSlot(idxSlot).pay);
      auto in = mb.payToI32(loadSlot(insLenSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ii, in),
          insBody, doneB);
      mb.b.setInsertionPointToStart(insBody);
      auto iv = emitContainerGetVal(loadSlot(insSlot), ii, "");
      auto iDst = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(startSlot).pay), ii);
      emitArraySetSlot(arrSlot, iDst, iv);
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ii, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), insHdr);

      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(delArrSlot);
    }
    if (e->op == "sort") {
      const HirExpr *cbExpr = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                                  ? e->args[0].get()
                                  : nullptr;
      LocalSlot cbSlot;
      uint16_t cbArity = 0;
      if (cbExpr) {
        cbSlot = rootVal(lowerExpr(cbExpr));
        cbArity = resolveCallbackArityAot(cbExpr, mb.prog, 2, 2);
      }
      auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
      auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
      auto trivial = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sle, len32, mb.cI32(1));
      auto *allocInit = createBlock();
      auto *allocFastFuelB = createBlock();
      auto *allocSlowFuelInit = createBlock();
      auto *allocSlowFuelHdr = createBlock();
      auto *allocSlowFuelStep = createBlock();
      auto *allocDoB = createBlock();
      auto *wInit = createBlock();
      auto *wHdr = createBlock();
      auto *lInit = createBlock();
      auto *lHdr = createBlock();
      auto *lBody = createBlock();
      auto *mrgHdr = createBlock();
      auto *mrgBody = createBlock();
      auto *drLHdr = createBlock();
      auto *drLBody = createBlock();
      auto *drRHdr = createBlock();
      auto *drRBody = createBlock();
      auto *cpInit = createBlock();
      auto *cpHdr = createBlock();
      auto *cpBody = createBlock();
      auto *lStep = createBlock();
      auto *wStep = createBlock();
      auto *doneB = createBlock();
      const bool tmpIsTypedArr = !isSpanType(recvBaseTy) && !isUnionType(recvBaseTy) && isArrayType(recvBaseTy);
      const std::string tmpArrTy = tmpIsTypedArr ? recvBaseTy : "";
      const uint32_t tmpKind = tmpIsTypedArr ? arrayFastKindForElemTypeAot(arrElemTy, mb.prog) : 0u;
      auto tmpSlot = allocLocalSlot(tmpArrTy);
      auto wSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(1)}, "i32");
      auto lSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto midSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto rightSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto iSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto jSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto kSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto aSlot = allocLocalSlot(arrElemTy);
      auto bSlot = allocLocalSlot(arrElemTy);
      auto takeRSlot = rootVal({mb.cI16(TAG_BOOL), mb.cI64(0)}, "bool");
      mlir::cf::CondBranchOp::create(mb.b, loc(), trivial, doneB, allocInit);

      mb.b.setInsertionPointToStart(allocInit);
      auto alInit = mb.payToI32(loadSlot(lenSlot).pay);
      auto fuelNeeded64 = mlir::arith::AddIOp::create(
          mb.b, loc(), mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, alInit), mb.cI64(1));
      mb.declareExtern("tsfg_rt_get_fuel", mb.i64Ty, {mb.ptrTy});
      auto curFuel64 = mb.callRet("tsfg_rt_get_fuel", mb.i64Ty, {engArg});
      auto hasFuel = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::uge, curFuel64, fuelNeeded64);
      auto fitsU32 = mlir::arith::CmpIOp::create(
          mb.b, loc(), mlir::arith::CmpIPredicate::ule, fuelNeeded64, mb.cI64(0xFFFFFFFFLL));
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::AndIOp::create(mb.b, loc(), hasFuel, fitsU32),
          allocFastFuelB, allocSlowFuelInit);

      mb.b.setInsertionPointToStart(allocFastFuelB);
      auto batchCost32 = mlir::arith::AddIOp::create(mb.b, loc(), alInit, mb.cI32(1));
      auto batchSt = mb.callRet("tsfg_rt_fuel_step", mb.i32Ty, {engArg, batchCost32});
      auto batchTrapped = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, batchSt, mb.cI32(0));
      mlir::cf::CondBranchOp::create(mb.b, loc(), batchTrapped, trapExitBlk ? trapExitBlk : exitBlk, allocDoB);

      // Cold path preserves exact VM single-step r01-t-fuel trap & total_fuel_consumed parity (`bc-lower-array.cpp:746-751`).
      mb.b.setInsertionPointToStart(allocSlowFuelInit);
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
      mlir::cf::BranchOp::create(mb.b, loc(), allocSlowFuelHdr);
      mb.b.setInsertionPointToStart(allocSlowFuelHdr);
      emitFuelCheck(2);
      auto ak = mb.payToI32(loadSlot(kSlot).pay);
      auto contFuel = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ak, alInit);
      mlir::cf::CondBranchOp::create(mb.b, loc(), contFuel, allocSlowFuelStep, allocDoB);
      mb.b.setInsertionPointToStart(allocSlowFuelStep);
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ak, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), allocSlowFuelHdr);

      mb.b.setInsertionPointToStart(allocDoB);
      auto al = mb.payToI32(loadSlot(lenSlot).pay);
      mlir::Value tmpPtr;
      if (tmpKind == 1u) {
        tmpPtr = mb.callRet("tsfg_rt_alloc_byte_array", mb.ptrTy, {engArg, al});
      } else if (tmpKind >= 2u) {
        tmpPtr = mb.callRet("tsfg_rt_alloc_packed_array", mb.ptrTy,
                            {engArg, mb.cI32(static_cast<int32_t>(tmpKind)), al});
      } else {
        tmpPtr = mb.callRet("tsfg_rt_alloc_array", mb.ptrTy, {engArg, al});
      }
      emitCheckTrapOnly();
      storeSlot(tmpSlot, {mb.cI16(TAG_ARRAY), mb.ptrToPay(tmpPtr)});
      mlir::cf::BranchOp::create(mb.b, loc(), wInit);

      mb.b.setInsertionPointToStart(wInit);
      storeSlot(wSlot, {mb.cI16(TAG_I32), mb.cI64(1)});
      mlir::cf::BranchOp::create(mb.b, loc(), wHdr);
      mb.b.setInsertionPointToStart(wHdr);
      emitFuelCheck(2);
      auto cw = mb.payToI32(loadSlot(wSlot).pay);
      auto clen = mb.payToI32(loadSlot(lenSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cw, clen),
          lInit, doneB);

      mb.b.setInsertionPointToStart(lInit);
      storeSlot(lSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
      mlir::cf::BranchOp::create(mb.b, loc(), lHdr);
      mb.b.setInsertionPointToStart(lHdr);
      emitFuelCheck(2);
      auto cl = mb.payToI32(loadSlot(lSlot).pay);
      auto clen2 = mb.payToI32(loadSlot(lenSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cl, clen2),
          lBody, wStep);

      mb.b.setInsertionPointToStart(lBody);
      auto curW = mb.payToI32(loadSlot(wSlot).pay);
      auto rawMid = mlir::arith::AddIOp::create(mb.b, loc(), cl, curW);
      auto cmid = mlir::arith::SelectOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, rawMid, clen2),
          clen2, rawMid);
      auto rawRight = mlir::arith::AddIOp::create(mb.b, loc(), cmid, curW);
      auto cright = mlir::arith::SelectOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, rawRight, clen2),
          clen2, rawRight);
      storeSlot(midSlot, {mb.cI16(TAG_I32), mb.i32ToPay(cmid)});
      storeSlot(rightSlot, {mb.cI16(TAG_I32), mb.i32ToPay(cright)});
      storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(cl)});
      storeSlot(jSlot, {mb.cI16(TAG_I32), mb.i32ToPay(cmid)});
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(cl)});
      mlir::cf::BranchOp::create(mb.b, loc(), mrgHdr);

      mb.b.setInsertionPointToStart(mrgHdr);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(iSlot).pay);
      auto cj = mb.payToI32(loadSlot(jSlot).pay);
      auto m1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, mb.payToI32(loadSlot(midSlot).pay));
      auto m2 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cj, mb.payToI32(loadSlot(rightSlot).pay));
      mlir::cf::CondBranchOp::create(mb.b, loc(), mlir::arith::AndIOp::create(mb.b, loc(), m1, m2), mrgBody, drLHdr);

      mb.b.setInsertionPointToStart(mrgBody);
      storeSlot(aSlot, emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy));
      storeSlot(bSlot, emitContainerGetVal(loadSlot(arrSlot), cj, recvBaseTy));
      auto emitDefaultStrCompare = [&]() {
        storeSlot(takeRSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
        BoxedVal av = loadSlot(aSlot);
        BoxedVal bv = loadSlot(bSlot);
        auto bIsU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_UNDEF));
        auto *chkA = createBlock();
        auto *setT = createBlock();
        auto *strB = createBlock();
        auto *scHdr = createBlock();
        auto *scBody = createBlock();
        auto *scLen = createBlock();
        auto *scEnd = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), bIsU, scEnd, chkA);
        mb.b.setInsertionPointToStart(chkA);
        auto aIsU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, av.tag, mb.cI16(TAG_UNDEF));
        mlir::cf::CondBranchOp::create(mb.b, loc(), aIsU, setT, strB);
        mb.b.setInsertionPointToStart(strB);
        auto saSlot = rootVal(emitValToStringBoxed(loadSlot(aSlot)), "string");
        auto sbSlot = rootVal(emitValToStringBoxed(loadSlot(bSlot)), "string");
        auto la = emitStrLenVal(loadSlot(saSlot));
        auto lb = emitStrLenVal(loadSlot(sbSlot));
        auto laSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(la)}, "i32");
        auto lbSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(lb)}, "i32");
        auto ml = mlir::arith::SelectOp::create(
            mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, la, lb), la, lb);
        auto mlSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(ml)}, "i32");
        auto sciSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
        mlir::cf::BranchOp::create(mb.b, loc(), scHdr);
        mb.b.setInsertionPointToStart(scHdr);
        emitFuelCheck(2);
        auto sci = mb.payToI32(loadSlot(sciSlot).pay);
        auto sml = mb.payToI32(loadSlot(mlSlot).pay);
        mlir::cf::CondBranchOp::create(
            mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, sci, sml),
            scBody, scLen);
        mb.b.setInsertionPointToStart(scBody);
        auto ca = emitStrCharCodeAtVal(loadSlot(saSlot), sci);
        auto cb = emitStrCharCodeAtVal(loadSlot(sbSlot), sci);
        auto *chkLt = createBlock();
        auto *scNext = createBlock();
        mlir::cf::CondBranchOp::create(
            mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, ca, cb),
            setT, chkLt);
        mb.b.setInsertionPointToStart(chkLt);
        mlir::cf::CondBranchOp::create(
            mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ca, cb),
            scEnd, scNext);
        mb.b.setInsertionPointToStart(scNext);
        storeSlot(sciSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), sci, mb.cI32(1)))});
        mlir::cf::BranchOp::create(mb.b, loc(), scHdr);
        mb.b.setInsertionPointToStart(scLen);
        auto gtLen = mlir::arith::CmpIOp::create(
            mb.b, loc(), mlir::arith::CmpIPredicate::sgt,
            mb.payToI32(loadSlot(laSlot).pay), mb.payToI32(loadSlot(lbSlot).pay));
        storeSlot(takeRSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(gtLen)});
        mlir::cf::BranchOp::create(mb.b, loc(), scEnd);
        mb.b.setInsertionPointToStart(setT);
        storeSlot(takeRSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
        mlir::cf::BranchOp::create(mb.b, loc(), scEnd);
        mb.b.setInsertionPointToStart(scEnd);
      };
      if (cbExpr) {
        auto cbVal = loadSlot(cbSlot);
        auto cbIsU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cbVal.tag, mb.cI16(TAG_UNDEF));
        auto *useDefB = createBlock();
        auto *useCbB = createBlock();
        auto *cmpJoin = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), cbIsU, useDefB, useCbB);
        mb.b.setInsertionPointToStart(useDefB);
        emitDefaultStrCompare();
        mlir::cf::BranchOp::create(mb.b, loc(), cmpJoin);
        mb.b.setInsertionPointToStart(useCbB);
        BoxedVal cmpRes = emitInvokeClosureSlots(cbSlot, {aSlot, bSlot}, cbArity, "");
        auto fromI32 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(cmpRes.pay)).getResult();
        auto fromU32 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(cmpRes.pay)).getResult();
        auto fromI64 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, cmpRes.pay).getResult();
        auto fromU64 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, cmpRes.pay).getResult();
        auto fromF32 = mb.payToF64(cmpRes.pay, "f32");
        auto asF64 = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, cmpRes.pay).getResult();
        mlir::Value d = fromI32;
        d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cmpRes.tag, mb.cI16(TAG_U32)), fromU32, d);
        d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cmpRes.tag, mb.cI16(TAG_I64)), fromI64, d);
        d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cmpRes.tag, mb.cI16(TAG_U64)), fromU64, d);
        d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cmpRes.tag, mb.cI16(TAG_F32)), fromF32, d);
        d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cmpRes.tag, mb.cI16(TAG_F64)), asF64, d);
        auto zeroF = mlir::arith::ConstantFloatOp::create(mb.b, loc(), llvm::cast<mlir::FloatType>(mb.f64Ty), llvm::APFloat(0.0));
        auto gtZero = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGT, d, zeroF);
        storeSlot(takeRSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(gtZero)});
        mlir::cf::BranchOp::create(mb.b, loc(), cmpJoin);
        mb.b.setInsertionPointToStart(cmpJoin);
      } else {
        emitDefaultStrCompare();
      }

      auto *pickL = createBlock();
      auto *pickR = createBlock();
      auto *picked = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(loadSlot(takeRSlot)), pickR, pickL);
      mb.b.setInsertionPointToStart(pickL);
      emitArraySetSlot(tmpSlot, mb.payToI32(loadSlot(kSlot).pay), loadSlot(aSlot));
      storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(iSlot).pay), mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), picked);
      mb.b.setInsertionPointToStart(pickR);
      emitArraySetSlot(tmpSlot, mb.payToI32(loadSlot(kSlot).pay), loadSlot(bSlot));
      storeSlot(jSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(jSlot).pay), mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), picked);
      mb.b.setInsertionPointToStart(picked);
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(kSlot).pay), mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), mrgHdr);

      // Drain left
      mb.b.setInsertionPointToStart(drLHdr);
      emitFuelCheck(2);
      auto dli = mb.payToI32(loadSlot(iSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, dli, mb.payToI32(loadSlot(midSlot).pay)),
          drLBody, drRHdr);
      mb.b.setInsertionPointToStart(drLBody);
      auto dlv = emitContainerGetVal(loadSlot(arrSlot), dli, recvBaseTy);
      emitArraySetSlot(tmpSlot, mb.payToI32(loadSlot(kSlot).pay), dlv);
      storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), dli, mb.cI32(1)))});
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(kSlot).pay), mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), drLHdr);

      // Drain right
      mb.b.setInsertionPointToStart(drRHdr);
      emitFuelCheck(2);
      auto drj = mb.payToI32(loadSlot(jSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, drj, mb.payToI32(loadSlot(rightSlot).pay)),
          drRBody, cpInit);
      mb.b.setInsertionPointToStart(drRBody);
      auto drv = emitContainerGetVal(loadSlot(arrSlot), drj, recvBaseTy);
      emitArraySetSlot(tmpSlot, mb.payToI32(loadSlot(kSlot).pay), drv);
      storeSlot(jSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), drj, mb.cI32(1)))});
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(kSlot).pay), mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), drRHdr);

      // Copy back tmp[left..right) -> arr[left..right)
      mb.b.setInsertionPointToStart(cpInit);
      storeSlot(kSlot, loadSlot(lSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), cpHdr);
      mb.b.setInsertionPointToStart(cpHdr);
      emitFuelCheck(2);
      auto cpk = mb.payToI32(loadSlot(kSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cpk, mb.payToI32(loadSlot(rightSlot).pay)),
          cpBody, lStep);
      mb.b.setInsertionPointToStart(cpBody);
      auto cpv = emitContainerGetVal(loadSlot(tmpSlot), cpk, tmpArrTy);
      emitArraySetSlot(arrSlot, cpk, cpv);
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), cpk, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), cpHdr);

      mb.b.setInsertionPointToStart(lStep);
      storeSlot(lSlot, loadSlot(rightSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), lHdr);

      mb.b.setInsertionPointToStart(wStep);
      auto nextW = mlir::arith::MulIOp::create(mb.b, loc(), mb.payToI32(loadSlot(wSlot).pay), mb.cI32(2));
      storeSlot(wSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextW)});
      mlir::cf::BranchOp::create(mb.b, loc(), wHdr);

      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(arrSlot);
    }
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  });
}

} // namespace tsfg::unified::aot
