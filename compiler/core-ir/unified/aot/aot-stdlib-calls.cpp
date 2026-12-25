// SPDX-License-Identifier: MIT
#include "aot-module-ctx.h"

namespace tsfg::unified::aot {

BoxedVal FnLowerer::lowerStrOpExpr(const HirExpr *e) {
  if (e->op == "concat" && e->left && e->right) {
    auto lSlot = rootVal(lowerExpr(e->left.get()), "string");
    auto rSlot = rootVal(lowerExpr(e->right.get()), "string");
    return emitStrConcatSlots(lSlot, rSlot);
  }
  if (e->op == "to_string") {
    BoxedVal rawV = lowerExpr(e->left ? e->left.get() : e->receiver.get());
    return withOptionalRecv(rawV, e->optional, e->type, [&](BoxedVal v) -> BoxedVal {
      return emitValToStringBoxed(v);
    });
  }
  BoxedVal rawS = lowerExpr(e->receiver ? e->receiver.get() : e->left.get());
  return withOptionalRecv(rawS, e->optional, e->type, [&](BoxedVal s) -> BoxedVal {
    auto sSlot = rootVal(s, "string");
    if (e->op == "concat") {
      auto accSlot = rootVal(loadSlot(sSlot), "string");
      for (const auto &a : e->args) {
        if (a && a->kind == "spread") {
          auto srcSlot = rootVal(lowerExpr(a->left.get()), a->left ? a->left->type : "");
          llvm::StringRef srcTy = a->left ? llvm::StringRef(a->left->type) : llvm::StringRef("");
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
          auto elSlot = rootVal(emitContainerGetVal(loadSlot(srcSlot), ci, srcTy), "string");
          storeSlot(accSlot, emitStrConcatSlots(accSlot, elSlot));
          auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
          storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
          mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
          mb.b.setInsertionPointToStart(doneB);
        } else {
          auto pSlot = rootVal(lowerExpr(a.get()), "string");
          storeSlot(accSlot, emitStrConcatSlots(accSlot, pSlot));
        }
      }
      return loadSlot(accSlot);
    }
    if (e->op == "length") {
      return {mb.cI16(TAG_I32), mb.i32ToPay(emitStrLenVal(loadSlot(sSlot)))};
    }
    if (e->op == "index") {
      BoxedVal idx = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
      return emitStringIndexBoundsChecked(loadSlot(sSlot), mb.payToI32(idx.pay));
    }
    if (e->op == "charAt") {
      mlir::Value idx32 = mb.cI32(0);
      if (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef") {
        BoxedVal iv = lowerExpr(e->args[0].get());
        auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, iv.tag, mb.cI16(TAG_UNDEF));
        idx32 = mlir::arith::SelectOp::create(mb.b, loc(), isU, mb.cI32(0), mb.payToI32(iv.pay));
      }
      auto len32 = emitStrLenVal(loadSlot(sSlot));
      auto neg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, idx32, mb.cI32(0));
      auto ge = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, idx32, len32);
      auto oob = mlir::arith::OrIOp::create(mb.b, loc(), neg, ge);
      auto resSlot = allocLocalSlot("string");
      auto *oobB = createBlock();
      auto *inB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), oob, oobB, inB);
      mb.b.setInsertionPointToStart(oobB);
      storeSlot(resSlot, emitMakeStrLit(""));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(inB);
      auto end32 = mlir::arith::AddIOp::create(mb.b, loc(), idx32, mb.cI32(1));
      storeSlot(resSlot, emitStrSliceSlot(sSlot, idx32, end32));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (e->op == "padStart" || e->op == "padEnd") {
      bool isStart = (e->op == "padStart");
      BoxedVal targetV = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
      auto targetSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(mb.payToI32(targetV.pay))}, "i32");
      auto padSlot = allocLocalSlot("string");
      if (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef") {
        BoxedVal rawP = lowerExpr(e->args[1].get());
        storeSlot(padSlot, rawP);
        auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, rawP.tag, mb.cI16(TAG_UNDEF));
        auto *defB = createBlock();
        auto *contB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), isU, defB, contB);
        mb.b.setInsertionPointToStart(defB);
        storeSlot(padSlot, emitMakeStrLit(" "));
        mlir::cf::BranchOp::create(mb.b, loc(), contB);
        mb.b.setInsertionPointToStart(contB);
      } else {
        storeSlot(padSlot, emitMakeStrLit(" "));
      }
      auto resSlot = rootVal(loadSlot(sSlot), "string");
      auto sLen = emitStrLenVal(loadSlot(sSlot));
      auto padLen = emitStrLenVal(loadSlot(padSlot));
      auto tLen = mb.payToI32(loadSlot(targetSlot).pay);
      auto noop1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sle, tLen, sLen);
      auto noop2 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sle, padLen, mb.cI32(0));
      auto noop = mlir::arith::OrIOp::create(mb.b, loc(), noop1, noop2);
      auto *doB = createBlock();
      auto *repHdr = createBlock();
      auto *repBody = createBlock();
      auto *remChk = createBlock();
      auto *remB = createBlock();
      auto *joinB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), noop, doneB, doB);
      mb.b.setInsertionPointToStart(doB);
      auto needed = mlir::arith::SubIOp::create(mb.b, loc(), tLen, sLen);
      auto fullReps = mlir::arith::DivSIOp::create(mb.b, loc(), needed, padLen);
      auto rem = mlir::arith::RemSIOp::create(mb.b, loc(), needed, padLen);
      auto fullSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(fullReps)}, "i32");
      auto remSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(rem)}, "i32");
      auto accSlot = rootVal(emitMakeStrLit(""), "string");
      auto kSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      mlir::cf::BranchOp::create(mb.b, loc(), repHdr);
      mb.b.setInsertionPointToStart(repHdr);
      emitFuelCheck(2);
      auto ck = mb.payToI32(loadSlot(kSlot).pay);
      auto cf = mb.payToI32(loadSlot(fullSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ck, cf),
          repBody, remChk);
      mb.b.setInsertionPointToStart(repBody);
      storeSlot(accSlot, emitStrConcatSlots(accSlot, padSlot));
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ck, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), repHdr);
      mb.b.setInsertionPointToStart(remChk);
      auto cr = mb.payToI32(loadSlot(remSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, cr, mb.cI32(0)),
          remB, joinB);
      mb.b.setInsertionPointToStart(remB);
      auto remSlSlot = rootVal(emitStrSliceSlot(padSlot, mb.cI32(0), cr), "string");
      storeSlot(accSlot, emitStrConcatSlots(accSlot, remSlSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), joinB);
      mb.b.setInsertionPointToStart(joinB);
      storeSlot(resSlot, isStart ? emitStrConcatSlots(accSlot, sSlot) : emitStrConcatSlots(sSlot, accSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (e->op == "replace") {
      auto needleSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr), "string");
      auto repSlot = rootVal(lowerExpr(e->args.size() > 1 ? e->args[1].get() : nullptr), "string");
      auto resSlot = rootVal(loadSlot(sSlot), "string");
      auto sLen = emitStrLenVal(loadSlot(sSlot));
      auto nLen = emitStrLenVal(loadSlot(needleSlot));
      auto sLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(sLen)}, "i32");
      auto nLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(nLen)}, "i32");
      auto isEmpty = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, nLen, mb.cI32(0));
      auto *emptyB = createBlock();
      auto *searchB = createBlock();
      auto *hitB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isEmpty, emptyB, searchB);
      mb.b.setInsertionPointToStart(emptyB);
      storeSlot(resSlot, emitStrConcatSlots(repSlot, sSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(searchB);
      auto foundIdx = mb.payToI32(emitStrSearchImpl(sSlot, needleSlot, mb.cI32(0), false, false).pay);
      auto foundSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(foundIdx)}, "i32");
      auto isMiss = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, foundIdx, mb.cI32(-1));
      mlir::cf::CondBranchOp::create(mb.b, loc(), isMiss, doneB, hitB);
      mb.b.setInsertionPointToStart(hitB);
      auto fPos = mb.payToI32(loadSlot(foundSlot).pay);
      auto preSlot = rootVal(emitStrSliceSlot(sSlot, mb.cI32(0), fPos), "string");
      auto midSlot = rootVal(emitStrConcatSlots(preSlot, repSlot), "string");
      auto endPos = mlir::arith::AddIOp::create(mb.b, loc(), fPos, mb.payToI32(loadSlot(nLenSlot).pay));
      auto tailSlot = rootVal(emitStrSliceSlot(sSlot, endPos, mb.payToI32(loadSlot(sLenSlot).pay)), "string");
      storeSlot(resSlot, emitStrConcatSlots(midSlot, tailSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (e->op == "replaceAll") {
      auto needleSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr), "string");
      auto repSlot = rootVal(lowerExpr(e->args.size() > 1 ? e->args[1].get() : nullptr), "string");
      auto sLen = emitStrLenVal(loadSlot(sSlot));
      auto nLen = emitStrLenVal(loadSlot(needleSlot));
      auto sLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(sLen)}, "i32");
      auto nLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(nLen)}, "i32");
      auto accSlot = rootVal(emitMakeStrLit(""), "string");
      auto posSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto isEmpty = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, nLen, mb.cI32(0));
      auto *emptyInit = createBlock();
      auto *chHdr = createBlock();
      auto *chBody = createBlock();
      auto *loopHdr = createBlock();
      auto *loopHit = createBlock();
      auto *loopTail = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isEmpty, emptyInit, loopHdr);

      // Empty needle: rep + s[0] + rep + ...
      mb.b.setInsertionPointToStart(emptyInit);
      storeSlot(accSlot, loadSlot(repSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), chHdr);
      mb.b.setInsertionPointToStart(chHdr);
      emitFuelCheck(2);
      auto cp = mb.payToI32(loadSlot(posSlot).pay);
      auto sl = mb.payToI32(loadSlot(sLenSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cp, sl),
          chBody, doneB);
      mb.b.setInsertionPointToStart(chBody);
      auto np = mlir::arith::AddIOp::create(mb.b, loc(), cp, mb.cI32(1));
      auto chSlot = rootVal(emitStrSliceSlot(sSlot, cp, np), "string");
      storeSlot(accSlot, emitStrConcatSlots(accSlot, chSlot));
      storeSlot(accSlot, emitStrConcatSlots(accSlot, repSlot));
      storeSlot(posSlot, {mb.cI16(TAG_I32), mb.i32ToPay(np)});
      mlir::cf::BranchOp::create(mb.b, loc(), chHdr);

      // Non-empty needle: all non-overlapping matches
      mb.b.setInsertionPointToStart(loopHdr);
      emitFuelCheck(2);
      auto curP = mb.payToI32(loadSlot(posSlot).pay);
      auto foundIdx = mb.payToI32(emitStrSearchImpl(sSlot, needleSlot, curP, false, false).pay);
      auto foundSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(foundIdx)}, "i32");
      auto notFound = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, foundIdx, mb.cI32(-1));
      mlir::cf::CondBranchOp::create(mb.b, loc(), notFound, loopTail, loopHit);
      mb.b.setInsertionPointToStart(loopHit);
      auto curP2 = mb.payToI32(loadSlot(posSlot).pay);
      auto fPos = mb.payToI32(loadSlot(foundSlot).pay);
      auto segSlot = rootVal(emitStrSliceSlot(sSlot, curP2, fPos), "string");
      storeSlot(accSlot, emitStrConcatSlots(accSlot, segSlot));
      storeSlot(accSlot, emitStrConcatSlots(accSlot, repSlot));
      auto advP = mlir::arith::AddIOp::create(mb.b, loc(), fPos, mb.payToI32(loadSlot(nLenSlot).pay));
      storeSlot(posSlot, {mb.cI16(TAG_I32), mb.i32ToPay(advP)});
      mlir::cf::BranchOp::create(mb.b, loc(), loopHdr);
      mb.b.setInsertionPointToStart(loopTail);
      auto curP3 = mb.payToI32(loadSlot(posSlot).pay);
      auto tailSlot = rootVal(emitStrSliceSlot(sSlot, curP3, mb.payToI32(loadSlot(sLenSlot).pay)), "string");
      storeSlot(accSlot, emitStrConcatSlots(accSlot, tailSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(accSlot);
    }
    if (e->op == "charCodeAt") {
      BoxedVal idx = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
      auto cu = emitStrCharCodeAtVal(loadSlot(sSlot), mb.payToI32(idx.pay));
      return {mb.cI16(TAG_I32), mb.i32ToPay(cu)};
    }
    if (e->op == "slice") {
      mlir::Value st32 = mb.cI32(0);
      if (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef") {
        BoxedVal stV = lowerExpr(e->args[0].get());
        auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, stV.tag, mb.cI16(TAG_UNDEF));
        st32 = mlir::arith::SelectOp::create(mb.b, loc(), isU, mb.cI32(0), mb.payToI32(stV.pay));
      }
      auto stSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(st32)}, "i32");
      mlir::Value en32;
      if (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef") {
        BoxedVal enV = lowerExpr(e->args[1].get());
        auto curLen = emitStrLenVal(loadSlot(sSlot));
        auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, enV.tag, mb.cI16(TAG_UNDEF));
        en32 = mlir::arith::SelectOp::create(mb.b, loc(), isU, curLen, mb.payToI32(enV.pay));
      } else {
        en32 = emitStrLenVal(loadSlot(sSlot));
      }
      return emitStrSliceSlot(sSlot, mb.payToI32(loadSlot(stSlot).pay), en32);
    }
    if (e->op == "substring") {
      BoxedVal stRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                           ? lowerExpr(e->args[0].get())
                           : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto stRawSlot = rootVal(stRaw, "i32");
      BoxedVal enRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                           ? lowerExpr(e->args[1].get())
                           : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto len32 = emitStrLenVal(loadSlot(sSlot));
      auto st32 = emitClampStrPosVal(loadSlot(stRawSlot), len32, mb.cI32(0));
      auto en32 = emitClampStrPosVal(enRaw, len32, len32);
      auto swap = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, st32, en32);
      auto lo32 = mlir::arith::SelectOp::create(mb.b, loc(), swap, en32, st32);
      auto hi32 = mlir::arith::SelectOp::create(mb.b, loc(), swap, st32, en32);
      return emitStrSliceSlot(sSlot, lo32, hi32);
    }
    if (e->op == "repeat") {
      BoxedVal cntV = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
      auto cnt32 = mb.payToI32(cntV.pay);
      auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cnt32, mb.cI32(0));
      auto *trapB = createBlock();
      auto *okB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isNeg, trapB, okB);
      mb.b.setInsertionPointToStart(trapB);
      emitSetTrap(RT_TRAP_BOUNDS);
      mb.b.setInsertionPointToStart(okB);
      auto cntSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(cnt32)}, "i32");
      auto outSlot = rootVal(emitMakeStrLit(""), "string");
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto cc = mb.payToI32(loadSlot(cntSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cc);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      storeSlot(outSlot, emitStrConcatSlots(outSlot, sSlot));
      auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(outSlot);
    }
    if (e->op == "startsWith" || e->op == "endsWith") {
      bool isEnds = (e->op == "endsWith");
      auto qSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr), "string");
      BoxedVal posRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                            ? lowerExpr(e->args[1].get())
                            : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto sLen = emitStrLenVal(loadSlot(sSlot));
      auto qLen = emitStrLenVal(loadSlot(qSlot));
      auto resSlot = rootVal({mb.cI16(TAG_BOOL), mb.cI64(0)}, "bool");
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *hitB = createBlock();
      auto *doneB = createBlock();
      mlir::Value st32;
      mlir::Value tooLong;
      if (!isEnds) {
        st32 = emitClampStrPosVal(posRaw, sLen, mb.cI32(0));
        auto rem = mlir::arith::SubIOp::create(mb.b, loc(), sLen, st32);
        tooLong = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, qLen, rem);
      } else {
        auto en32 = emitClampStrPosVal(posRaw, sLen, sLen);
        tooLong = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, qLen, en32);
        st32 = mlir::arith::SubIOp::create(mb.b, loc(), en32, qLen);
      }
      auto kSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto stSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(st32)}, "i32");
      mlir::cf::CondBranchOp::create(mb.b, loc(), tooLong, doneB, hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ck = mb.payToI32(loadSlot(kSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ck, qLen);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, hitB);
      mb.b.setInsertionPointToStart(bodyB);
      auto idx = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(stSlot).pay), ck);
      auto c1 = emitStrCharCodeAtVal(loadSlot(sSlot), idx);
      auto c2 = emitStrCharCodeAtVal(loadSlot(qSlot), ck);
      auto chEq = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, c1, c2);
      auto nk = mlir::arith::AddIOp::create(mb.b, loc(), ck, mb.cI32(1));
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nk)});
      mlir::cf::CondBranchOp::create(mb.b, loc(), chEq, hdrB, doneB);
      mb.b.setInsertionPointToStart(hitB);
      storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (e->op == "includes" || e->op == "indexOf" || e->op == "lastIndexOf") {
      bool isLast = (e->op == "lastIndexOf");
      auto qSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr), "string");
      BoxedVal posRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                            ? lowerExpr(e->args[1].get())
                            : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto sLen = emitStrLenVal(loadSlot(sSlot));
      auto startPos = emitClampStrPosVal(posRaw, sLen, isLast ? sLen : mb.cI32(0));
      return emitStrSearchImpl(sSlot, qSlot, startPos, e->op == "includes", isLast);
    }
    if (e->op == "trim") {
      auto len32 = emitStrLenVal(loadSlot(sSlot));
      auto stSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto enSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
      auto isWs = [&](mlir::Value ch) -> mlir::Value {
        auto isSp = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, ch, mb.cI32(0x20));
        auto ge9 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, ch, mb.cI32(0x09));
        auto le13 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sle, ch, mb.cI32(0x0D));
        return mlir::arith::OrIOp::create(mb.b, loc(), isSp, mlir::arith::AndIOp::create(mb.b, loc(), ge9, le13));
      };
      auto *leadHdr = createBlock();
      auto *leadBody = createBlock();
      auto *trailHdr = createBlock();
      auto *trailBody = createBlock();
      auto *sliceB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), leadHdr);
      mb.b.setInsertionPointToStart(leadHdr);
      emitFuelCheck(2);
      auto curSt = mb.payToI32(loadSlot(stSlot).pay);
      auto hasLead = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, curSt, len32);
      mlir::cf::CondBranchOp::create(mb.b, loc(), hasLead, leadBody, trailHdr);
      mb.b.setInsertionPointToStart(leadBody);
      auto chL = emitStrCharCodeAtVal(loadSlot(sSlot), curSt);
      auto wsL = isWs(chL);
      auto *leadInc = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), wsL, leadInc, trailHdr);
      mb.b.setInsertionPointToStart(leadInc);
      storeSlot(stSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), curSt, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), leadHdr);

      mb.b.setInsertionPointToStart(trailHdr);
      emitFuelCheck(2);
      auto curEn = mb.payToI32(loadSlot(enSlot).pay);
      auto finalSt = mb.payToI32(loadSlot(stSlot).pay);
      auto hasTrail = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, curEn, finalSt);
      mlir::cf::CondBranchOp::create(mb.b, loc(), hasTrail, trailBody, sliceB);
      mb.b.setInsertionPointToStart(trailBody);
      auto prevIdx = mlir::arith::SubIOp::create(mb.b, loc(), curEn, mb.cI32(1));
      auto chR = emitStrCharCodeAtVal(loadSlot(sSlot), prevIdx);
      auto wsR = isWs(chR);
      auto *trailDec = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), wsR, trailDec, sliceB);
      mb.b.setInsertionPointToStart(trailDec);
      storeSlot(enSlot, {mb.cI16(TAG_I32), mb.i32ToPay(prevIdx)});
      mlir::cf::BranchOp::create(mb.b, loc(), trailHdr);

      mb.b.setInsertionPointToStart(sliceB);
      return emitStrSliceSlot(sSlot, mb.payToI32(loadSlot(stSlot).pay), mb.payToI32(loadSlot(enSlot).pay));
    }
    if (e->op == "toUpperCase") {
      return emitStrToCaseSlot(sSlot, true);
    }
    if (e->op == "toLowerCase") {
      return emitStrToCaseSlot(sSlot, false);
    }
    if (e->op == "split") {
      auto outArr = rootVal(emitAllocEmptyArray(), "string[]");
      if (e->args.empty() || !e->args[0] || e->args[0]->kind == "undef") {
        emitArrayPushSlot(outArr, loadSlot(sSlot));
        return loadSlot(outArr);
      }
      auto sepSlot = rootVal(lowerExpr(e->args[0].get()), "string");
      auto sLen = emitStrLenVal(loadSlot(sSlot));
      auto sepLen = emitStrLenVal(loadSlot(sepSlot));
      auto posSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto isEmptySep = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, sepLen, mb.cI32(0));
      auto *charHdr = createBlock();
      auto *charBody = createBlock();
      auto *loopHdr = createBlock();
      auto *loopFound = createBlock();
      auto *loopTail = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isEmptySep, charHdr, loopHdr);

      // Empty separator: split by UTF-16 code units
      mb.b.setInsertionPointToStart(charHdr);
      emitFuelCheck(2);
      auto curCharPos = mb.payToI32(loadSlot(posSlot).pay);
      auto hasMoreChar = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, curCharPos, sLen);
      mlir::cf::CondBranchOp::create(mb.b, loc(), hasMoreChar, charBody, doneB);
      mb.b.setInsertionPointToStart(charBody);
      auto nextCharPos = mlir::arith::AddIOp::create(mb.b, loc(), curCharPos, mb.cI32(1));
      auto chPart = emitStrSliceSlot(sSlot, curCharPos, nextCharPos);
      emitArrayPushSlot(outArr, chPart);
      storeSlot(posSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextCharPos)});
      mlir::cf::BranchOp::create(mb.b, loc(), charHdr);

      // Non-empty separator
      mb.b.setInsertionPointToStart(loopHdr);
      emitFuelCheck(2);
      auto curPos = mb.payToI32(loadSlot(posSlot).pay);
      auto foundBox = emitStrSearchImpl(sSlot, sepSlot, curPos, false, false);
      auto foundIdx = mb.payToI32(foundBox.pay);
      auto notFound = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, foundIdx, mb.cI32(-1));
      mlir::cf::CondBranchOp::create(mb.b, loc(), notFound, loopTail, loopFound);
      mb.b.setInsertionPointToStart(loopFound);
      auto segPart = emitStrSliceSlot(sSlot, curPos, foundIdx);
      emitArrayPushSlot(outArr, segPart);
      auto advPos = mlir::arith::AddIOp::create(mb.b, loc(), foundIdx, sepLen);
      storeSlot(posSlot, {mb.cI16(TAG_I32), mb.i32ToPay(advPos)});
      mlir::cf::BranchOp::create(mb.b, loc(), loopHdr);
      mb.b.setInsertionPointToStart(loopTail);
      auto tailPart = emitStrSliceSlot(sSlot, curPos, sLen);
      emitArrayPushSlot(outArr, tailPart);
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);

      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(outArr);
    }
    mb.error = "[unified-mlir-unsupported-expr] unsupported string op '" + e->op + "'";
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  });
}

BoxedVal FnLowerer::lowerMapOpExpr(const HirExpr *e) {
  
  if (e->op == "new") {
    auto mp = mb.callRet("tsfg_rt_alloc_map", mb.ptrTy, {engArg});
    emitCheckTrapOrExc();
    return {mb.cI16(TAG_MAP), mb.ptrToPay(mp)};
  }
  if (!e->receiver) {
    mb.error = "[unified-mlir-map-op] invalid or unsupported map_op '" + e->op + "' (missing receiver)";
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  const bool isRecvOnly = (e->op == "size" || e->op == "clear" || e->op == "keys" || e->op == "values" || e->op == "entries");
  const bool isArg1Op = (e->op == "get" || e->op == "has" || e->op == "delete");
  const bool isSetOp = (e->op == "set");
  if ((!isRecvOnly && !isArg1Op && !isSetOp) ||
      (isArg1Op && (e->args.size() < 1 || !e->args[0])) ||
      (isSetOp && (e->args.size() < 2 || !e->args[0] || !e->args[1]))) {
    mb.error = "[unified-mlir-map-op] invalid or unsupported map_op '" + e->op + "'";
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  BoxedVal rawRecv = lowerExpr(e->receiver.get());
  return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal m) -> BoxedVal {
    if (e->op == "size") {
      return {mb.cI16(TAG_I32), mb.i32ToPay(mb.callRet("tsfg_rt_map_size", mb.i32Ty, {mb.payToPtr(m.pay)}))};
    }
    if (e->op == "clear") {
      mb.callVoid("tsfg_rt_map_clear", {engArg, mb.payToPtr(m.pay)});
      emitCheckTrapOrExc();
      return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    }
    if (e->op == "entries" || e->op == "keys" || e->op == "values") {
      auto entPtr = mb.callRet("tsfg_rt_map_entries", mb.ptrTy, {engArg, mb.payToPtr(m.pay)});
      emitCheckTrapOrExc();
      BoxedVal entArr{mb.cI16(TAG_ARRAY), mb.ptrToPay(entPtr)};
      if (e->op == "entries") return entArr;
      auto entSlot = rootVal(entArr);
      auto outSlot = rootVal(emitAllocEmptyArray());
      auto len32 = emitContainerLenVal(loadSlot(entSlot), "");
      auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto cl = mb.payToI32(loadSlot(lenSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl),
          bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      auto pairSlot = rootVal(emitContainerGetVal(loadSlot(entSlot), ci, ""));
      auto el = emitContainerGetVal(loadSlot(pairSlot), mb.cI32(e->op == "keys" ? 0 : 1), "");
      emitArrayPushSlot(outSlot, el);
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ci, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(outSlot);
    }
    const bool fastMapOps = mb.useLinuxX64FastIntrinsics();
    const std::string keyTy = (!e->args.empty() && e->args[0]) ? e->args[0]->type : "";
    const bool isI32Key = fastMapOps && (keyTy == "i32" || keyTy == "i16" || keyTy == "i8");
    const bool isRefKey = fastMapOps && !isI32Key && !keyTy.empty() && keyTy != "string" &&
                          !isUnionType(keyTy) && !mayBeNullishAot(keyTy) &&
                          isManagedRefType(keyTy, mb.prog);
    const bool isReadOnlyLookup = (e->op == "get" || e->op == "has");
    const bool needRootM = !isReadOnlyLookup || !exprCannotTriggerGc(e->args[0].get());
    LocalSlot mSlot;
    if (needRootM) mSlot = rootVal(m);
    BoxedVal k = lowerExpr(e->args[0].get());
    if (e->op == "get") {
      auto mPtr = mb.payToPtr(needRootM ? loadSlot(mSlot).pay : m.pay);
      if (isI32Key) {
        auto k32 = mb.payToI32(k.pay);
        if (mb.useSret) {
          mb.callVoid("tsfg_rt_map_get_i32", {tmpValBuf, engArg, mPtr, k32});
          emitCheckTrapOrExc();
          return mb.loadTsfgVal(tmpValBuf);
        }
        auto pair = mb.callRet("tsfg_rt_map_get_i32", mb.sysvPairTy, {engArg, mPtr, k32});
        emitCheckTrapOrExc();
        return mb.unpackSysvTsfgVal(pair);
      }
      if (isRefKey) {
        auto kTag32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i32Ty, k.tag);
        auto kPtr = mb.payToPtr(k.pay);
        if (mb.useSret) {
          mb.callVoid("tsfg_rt_map_get_ref", {tmpValBuf, engArg, mPtr, kTag32, kPtr});
          emitCheckTrapOrExc();
          return mb.loadTsfgVal(tmpValBuf);
        }
        auto pair = mb.callRet("tsfg_rt_map_get_ref", mb.sysvPairTy, {engArg, mPtr, kTag32, kPtr});
        emitCheckTrapOrExc();
        return mb.unpackSysvTsfgVal(pair);
      }
      if (mb.useSret) {
        mb.storeTsfgVal(tmpValBuf2, k);
        mb.callVoid("tsfg_rt_map_get", {tmpValBuf, engArg, mPtr, tmpValBuf2});
        emitCheckTrapOrExc();
        return mb.loadTsfgVal(tmpValBuf);
      }
      auto [klo, khi] = mb.packSysvTsfgVal(k);
      auto pair = mb.callRet("tsfg_rt_map_get", mb.sysvPairTy, {engArg, mPtr, klo, khi});
      emitCheckTrapOrExc();
      return mb.unpackSysvTsfgVal(pair);
    }
    if (e->op == "has" || e->op == "delete") {
      auto mPtr = mb.payToPtr(needRootM ? loadSlot(mSlot).pay : m.pay);
      mlir::Value r32;
      if (isI32Key && e->op == "has") {
        r32 = mb.callRet("tsfg_rt_map_has_i32", mb.i32Ty, {engArg, mPtr, mb.payToI32(k.pay)});
      } else if (isRefKey && e->op == "has") {
        auto kTag32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i32Ty, k.tag);
        r32 = mb.callRet("tsfg_rt_map_has_ref", mb.i32Ty, {engArg, mPtr, kTag32, mb.payToPtr(k.pay)});
      } else {
        const char *sym = (e->op == "has") ? "tsfg_rt_map_has" : "tsfg_rt_map_delete";
        if (mb.useSret) {
          mb.storeTsfgVal(tmpValBuf2, k);
          r32 = mb.callRet(sym, mb.i32Ty, {engArg, mPtr, tmpValBuf2});
        } else {
          auto [klo, khi] = mb.packSysvTsfgVal(k);
          r32 = mb.callRet(sym, mb.i32Ty, {engArg, mPtr, klo, khi});
        }
      }
      emitCheckTrapOrExc();
      auto b1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, r32, mb.cI32(0));
      return {mb.cI16(TAG_BOOL), mb.boolToPay(b1)};
    }
    const bool needRootK = !isI32Key && !exprCannotTriggerGc(e->args[1].get());
    LocalSlot kSlot;
    if (needRootK) kSlot = rootVal(k, keyTy);
    BoxedVal v = lowerExpr(e->args[1].get());
    auto mPtr = mb.payToPtr(loadSlot(mSlot).pay);
    if (isI32Key) {
      auto k32 = mb.payToI32(k.pay);
      if (mb.useSret) {
        mb.storeTsfgVal(tmpValBuf2, v);
        mb.callVoid("tsfg_rt_map_set_i32", {engArg, mPtr, k32, tmpValBuf2});
      } else {
        auto [vlo, vhi] = mb.packSysvTsfgVal(v);
        mb.callVoid("tsfg_rt_map_set_i32", {engArg, mPtr, k32, vlo, vhi});
      }
    } else if (isRefKey) {
      if (needRootK) k = loadSlot(kSlot);
      auto kTag32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i32Ty, k.tag);
      auto kPtr = mb.payToPtr(k.pay);
      if (mb.useSret) {
        mb.storeTsfgVal(tmpValBuf2, v);
        mb.callVoid("tsfg_rt_map_set_ref", {engArg, mPtr, kTag32, kPtr, tmpValBuf2});
      } else {
        auto [vlo, vhi] = mb.packSysvTsfgVal(v);
        mb.callVoid("tsfg_rt_map_set_ref", {engArg, mPtr, kTag32, kPtr, vlo, vhi});
      }
    } else {
      if (needRootK) k = loadSlot(kSlot);
      if (mb.useSret) {
        mb.storeTsfgVal(tmpValBuf, k);
        mb.storeTsfgVal(tmpValBuf2, v);
        mb.callVoid("tsfg_rt_map_set", {engArg, mPtr, tmpValBuf, tmpValBuf2});
      } else {
        auto [klo, khi] = mb.packSysvTsfgVal(k);
        auto [vlo, vhi] = mb.packSysvTsfgVal(v);
        mb.callVoid("tsfg_rt_map_set", {engArg, mPtr, klo, khi, vlo, vhi});
      }
    }
    emitCheckTrapOrExc();
    return loadSlot(mSlot);
  });
}

BoxedVal FnLowerer::lowerSetOpExpr(const HirExpr *e) {
  
  if (e->op == "new") {
    auto sp = mb.callRet("tsfg_rt_alloc_set", mb.ptrTy, {engArg});
    emitCheckTrapOrExc();
    return {mb.cI16(TAG_SET), mb.ptrToPay(sp)};
  }
  if (!e->receiver) {
    mb.error = "[unified-mlir-set-op] invalid or unsupported set_op '" + e->op + "' (missing receiver)";
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  const bool isRecvOnly = (e->op == "size" || e->op == "clear" || e->op == "keys" || e->op == "values" || e->op == "entries");
  const bool isArg1Op = (e->op == "add" || e->op == "has" || e->op == "delete");
  if ((!isRecvOnly && !isArg1Op) || (isArg1Op && (e->args.size() < 1 || !e->args[0]))) {
    mb.error = "[unified-mlir-set-op] invalid or unsupported set_op '" + e->op + "'";
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  BoxedVal rawRecv = lowerExpr(e->receiver.get());
  return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal s) -> BoxedVal {
    if (e->op == "size") {
      return {mb.cI16(TAG_I32), mb.i32ToPay(mb.callRet("tsfg_rt_set_size", mb.i32Ty, {mb.payToPtr(s.pay)}))};
    }
    if (e->op == "clear") {
      mb.callVoid("tsfg_rt_set_clear", {engArg, mb.payToPtr(s.pay)});
      emitCheckTrapOrExc();
      return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    }
    if (e->op == "keys" || e->op == "values" || e->op == "entries") {
      auto valsPtr = mb.callRet("tsfg_rt_set_values", mb.ptrTy, {engArg, mb.payToPtr(s.pay)});
      emitCheckTrapOrExc();
      BoxedVal valsArr{mb.cI16(TAG_ARRAY), mb.ptrToPay(valsPtr)};
      if (e->op == "keys" || e->op == "values") return valsArr;
      auto valsSlot = rootVal(valsArr);
      auto outSlot = rootVal(emitAllocEmptyArray());
      auto len32 = emitContainerLenVal(loadSlot(valsSlot), "");
      auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto ci = mb.payToI32(loadSlot(idxSlot).pay);
      auto cl = mb.payToI32(loadSlot(lenSlot).pay);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl),
          bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      auto elSlot = rootVal(emitContainerGetVal(loadSlot(valsSlot), ci, ""));
      auto pairSlot = rootVal(emitAllocEmptyArray());
      emitArrayPushSlot(pairSlot, loadSlot(elSlot));
      emitArrayPushSlot(pairSlot, loadSlot(elSlot));
      emitArrayPushSlot(outSlot, loadSlot(pairSlot));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ci, mb.cI32(1)))});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(outSlot);
    }
    const bool fastSetOps = mb.useLinuxX64FastIntrinsics();
    const std::string valTy = (!e->args.empty() && e->args[0]) ? e->args[0]->type : "";
    const bool isI32Val = fastSetOps && (valTy == "i32" || valTy == "i16" || valTy == "i8");
    const bool isRefVal = fastSetOps && !isI32Val && !valTy.empty() && valTy != "string" &&
                          !isUnionType(valTy) && !mayBeNullishAot(valTy) &&
                          isManagedRefType(valTy, mb.prog);
    const bool argNoGc = exprCannotTriggerGc(e->args[0].get());
    LocalSlot sSlot;
    if (!argNoGc || e->op == "add") sSlot = rootVal(s);
    BoxedVal v = lowerExpr(e->args[0].get());
    auto sPtr = mb.payToPtr((!argNoGc || e->op == "add") ? loadSlot(sSlot).pay : s.pay);
    if (e->op == "add") {
      if (isI32Val) {
        mb.callVoid("tsfg_rt_set_add_i32", {engArg, sPtr, mb.payToI32(v.pay)});
      } else if (isRefVal) {
        auto vTag32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i32Ty, v.tag);
        mb.callVoid("tsfg_rt_set_add_ref", {engArg, sPtr, vTag32, mb.payToPtr(v.pay)});
      } else if (mb.useSret) {
        mb.storeTsfgVal(tmpValBuf, v);
        mb.callVoid("tsfg_rt_set_add", {engArg, sPtr, tmpValBuf});
      } else {
        auto [lo, hi] = mb.packSysvTsfgVal(v);
        mb.callVoid("tsfg_rt_set_add", {engArg, sPtr, lo, hi});
      }
      emitCheckTrapOrExc();
      return loadSlot(sSlot);
    }
    mlir::Value r32;
    if (isI32Val && e->op == "has") {
      r32 = mb.callRet("tsfg_rt_set_has_i32", mb.i32Ty, {engArg, sPtr, mb.payToI32(v.pay)});
    } else if (isRefVal && e->op == "has") {
      auto vTag32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i32Ty, v.tag);
      r32 = mb.callRet("tsfg_rt_set_has_ref", mb.i32Ty, {engArg, sPtr, vTag32, mb.payToPtr(v.pay)});
    } else {
      const char *sym = (e->op == "has") ? "tsfg_rt_set_has" : "tsfg_rt_set_delete";
      if (mb.useSret) {
        mb.storeTsfgVal(tmpValBuf, v);
        r32 = mb.callRet(sym, mb.i32Ty, {engArg, sPtr, tmpValBuf});
      } else {
        auto [lo, hi] = mb.packSysvTsfgVal(v);
        r32 = mb.callRet(sym, mb.i32Ty, {engArg, sPtr, lo, hi});
      }
    }
    emitCheckTrapOrExc();
    auto b1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, r32, mb.cI32(0));
    return {mb.cI16(TAG_BOOL), mb.boolToPay(b1)};
  });
}

BoxedVal FnLowerer::lowerMathOpExpr(const HirExpr *e) {
  auto cF64 = [&](double v) -> mlir::Value {
    return mlir::arith::ConstantFloatOp::create(mb.b, loc(), llvm::cast<mlir::FloatType>(mb.f64Ty),
                                                llvm::APFloat(v));
  };
  auto extractMathF64 = [&](BoxedVal bv, llvm::StringRef srcTy) -> mlir::Value {
    bool dynSrc = srcTy.empty() || srcTy == "unknown" || srcTy == "any" || srcTy == "number" ||
                  srcTy == "f64" || isUnionType(srcTy);
    if (!dynSrc) return mb.payToF64(bv.pay, srcTy);
    auto fromI32 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(bv.pay)).getResult();
    auto fromU32 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(bv.pay)).getResult();
    auto fromI64 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
    auto fromU64 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
    auto fromF32 = mb.payToF64(bv.pay, "f32");
    auto asF64 = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
    mlir::Value d = fromI32;
    d = mlir::arith::SelectOp::create(
        mb.b, loc(),
        mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U32)),
        fromU32, d);
    d = mlir::arith::SelectOp::create(
        mb.b, loc(),
        mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_I64)),
        fromI64, d);
    d = mlir::arith::SelectOp::create(
        mb.b, loc(),
        mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U64)),
        fromU64, d);
    d = mlir::arith::SelectOp::create(
        mb.b, loc(),
        mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_F32)),
        fromF32, d);
    d = mlir::arith::SelectOp::create(
        mb.b, loc(),
        mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_F64)),
        asF64, d);
    return d;
  };
  if (e->op == "imul" && e->args.size() >= 2) {
    BoxedVal a = lowerExpr(e->args[0].get());
    BoxedVal b = lowerExpr(e->args[1].get());
    auto prod = mlir::arith::MulIOp::create(mb.b, loc(), mb.payToI32(a.pay), mb.payToI32(b.pay));
    return {mb.cI16(TAG_I32), mb.i32ToPay(prod)};
  }
  if (e->op == "clz32" && !e->args.empty()) {
    BoxedVal a = lowerExpr(e->args[0].get());
    auto x = mb.payToI32(a.pay);
    auto res = mlir::LLVM::CountLeadingZerosOp::create(mb.b, loc(), mb.i32Ty, x, /*is_zero_poison=*/false);
    return {mb.cI16(TAG_I32), mb.i32ToPay(res)};
  }
  if (e->op == "fround" && !e->args.empty()) {
    BoxedVal a = lowerExpr(e->args[0].get());
    llvm::StringRef srcTy = e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64");
    mlir::Value f = (srcTy == "f32")
                        ? mb.payToF32(a.pay, "f32")
                        : mlir::arith::TruncFOp::create(mb.b, loc(), mb.f32Ty, extractMathF64(a, srcTy),
                                                        mlir::arith::RoundingModeAttr{},
                                                        mlir::arith::FastMathFlagsAttr{})
                              .getResult();
    return {mb.cI16(TAG_F32), mb.canonF32(f)};
  }
  if (e->op == "sign" && !e->args.empty()) {
    BoxedVal a = lowerExpr(e->args[0].get());
    auto x = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
    auto zero = cF64(0.0);
    auto posOne = cF64(1.0);
    auto negOne = cF64(-1.0);
    auto isPos = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGT, x, zero);
    auto isNeg = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, x, zero);
    mlir::Value res = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, negOne, x).getResult();
    res = mlir::arith::SelectOp::create(mb.b, loc(), isPos, posOne, res).getResult();
    return {mb.cI16(TAG_F64), mb.canonF64(res)};
  }
  if (e->op == "abs" && !e->args.empty()) {
    BoxedVal a = lowerExpr(e->args[0].get());
    if (e->type == "i32") {
      auto x = mb.payToI32(a.pay);
      auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, x, mb.cI32(0));
      auto neg = mlir::arith::SubIOp::create(mb.b, loc(), mb.cI32(0), x);
      return {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::SelectOp::create(mb.b, loc(), isNeg, neg, x))};
    }
    auto d = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
    auto bits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, d);
    auto cleared = mlir::arith::AndIOp::create(mb.b, loc(), bits, mb.cI64(0x7fffffffffffffffLL));
    auto absD = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, cleared);
    return {mb.cI16(TAG_F64), mb.canonF64(absD)};
  }
  if ((e->op == "floor" || e->op == "ceil" || e->op == "trunc") && !e->args.empty()) {
    BoxedVal a = lowerExpr(e->args[0].get());
    auto d = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
    mlir::Value res = (e->op == "floor")
                          ? mlir::LLVM::FFloorOp::create(mb.b, loc(), mb.f64Ty, d).getResult()
                          : ((e->op == "ceil")
                                 ? mlir::LLVM::FCeilOp::create(mb.b, loc(), mb.f64Ty, d).getResult()
                                 : mlir::LLVM::FTruncOp::create(mb.b, loc(), mb.f64Ty, d).getResult());
    return {mb.cI16(TAG_F64), mb.canonF64(res)};
  }
  if (e->op == "sqrt" && !e->args.empty()) {
    std::function<bool(const HirExpr *)> isSyntacticallyNonNegFp = [&](const HirExpr *x) -> bool {
      if (!x) return false;
      if (x->kind == "binary" && x->op == "*" && x->left && x->right &&
          x->left->kind == "var" && x->right->kind == "var" && x->left->name == x->right->name) {
        return true;
      }
      if (x->kind == "binary" && x->op == "+" && x->left && x->right) {
        return isSyntacticallyNonNegFp(x->left.get()) && isSyntacticallyNonNegFp(x->right.get());
      }
      return false;
    };
    BoxedVal a = lowerExpr(e->args[0].get());
    auto d = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
    mlir::Value safeD = d;
    if (!isSyntacticallyNonNegFp(e->args[0].get())) {
      auto isNeg = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, d, cF64(0.0));
      auto qnanF = mlir::arith::BitcastOp::create(
          mb.b, loc(), mb.f64Ty, mb.cI64(static_cast<int64_t>(0x7ff8000000000000ULL))).getResult();
      safeD = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, qnanF, d).getResult();
    }
    auto res = mlir::LLVM::SqrtOp::create(mb.b, loc(), mb.f64Ty, safeD).getResult();
    return {mb.cI16(TAG_F64), mb.canonF64(res)};
  }
  if ((e->op == "sin" || e->op == "cos" || e->op == "tan" ||
       e->op == "asin" || e->op == "acos" || e->op == "atan" ||
       e->op == "exp" || e->op == "log" || e->op == "cbrt") &&
      !e->args.empty()) {
    BoxedVal a = lowerExpr(e->args[0].get());
    auto d = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
    const std::string detSym = "tsfg_rt_det_" + e->op + "_f64";
    mb.declareExtern(detSym, mb.f64Ty, {mb.f64Ty});
    auto res = mb.callRet(detSym, mb.f64Ty, {d});
    return {mb.cI16(TAG_F64), mb.canonF64(res)};
  }
  if (e->op == "round" && !e->args.empty()) {
    BoxedVal a = lowerExpr(e->args[0].get());
    auto x = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
    auto zero = cF64(0.0);
    auto negZero = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty,
                                                  mb.cI64(static_cast<int64_t>(0x8000000000000000ULL)))
                       .getResult();
    auto half = cF64(0.5);
    auto negHalf = cF64(-0.5);
    auto one = cF64(1.0);
    auto twoPow52 = cF64(4503599627370496.0);
    auto bits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, x);
    auto absBits = mlir::arith::AndIOp::create(mb.b, loc(), bits, mb.cI64(0x7fffffffffffffffLL));
    auto absX = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, absBits);
    auto isNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, x, x);
    auto isZero = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, x, zero);
    auto isLargeOrInf = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, absX, twoPow52);
    auto keepSelf = mlir::arith::OrIOp::create(
        mb.b, loc(), mlir::arith::OrIOp::create(mb.b, loc(), isNan, isZero), isLargeOrInf);
    auto inNegHalf = mlir::arith::AndIOp::create(
        mb.b, loc(), mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, x, negHalf),
        mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, x, zero));
    auto inPosHalf = mlir::arith::AndIOp::create(
        mb.b, loc(), mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, x, zero),
        mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, x, half));
    auto fl = mlir::LLVM::FFloorOp::create(mb.b, loc(), mb.f64Ty, x).getResult();
    auto diff = mlir::arith::SubFOp::create(mb.b, loc(), x, fl);
    auto roundUp = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, diff, half);
    auto flPlus1 = mlir::arith::AddFOp::create(mb.b, loc(), fl, one);
    mlir::Value res = mlir::arith::SelectOp::create(mb.b, loc(), roundUp, flPlus1, fl).getResult();
    res = mlir::arith::SelectOp::create(mb.b, loc(), inPosHalf, zero, res).getResult();
    res = mlir::arith::SelectOp::create(mb.b, loc(), inNegHalf, negZero, res).getResult();
    res = mlir::arith::SelectOp::create(mb.b, loc(), keepSelf, x, res).getResult();
    return {mb.cI16(TAG_F64), mb.canonF64(res)};
  }
  if ((e->op == "min" || e->op == "max") && e->args.size() >= 2) {
    BoxedVal a = lowerExpr(e->args[0].get());
    BoxedVal b = lowerExpr(e->args[1].get());
    auto da = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
    auto db = extractMathF64(b, e->args[1] ? llvm::StringRef(e->args[1]->type) : llvm::StringRef("f64"));
    auto anyNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, da, db);
    auto pred = (e->op == "min") ? mlir::arith::CmpFPredicate::OLT : mlir::arith::CmpFPredicate::OGT;
    auto cmp = mlir::arith::CmpFOp::create(mb.b, loc(), pred, da, db);
    auto zero = cF64(0.0);
    auto bothZero = mlir::arith::AndIOp::create(
        mb.b, loc(),
        mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, da, zero),
        mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, db, zero));
    auto ba = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, da);
    auto bb = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, db);
    mlir::Value zeroBits = (e->op == "min")
                               ? mlir::arith::OrIOp::create(mb.b, loc(), ba, bb).getResult()
                               : mlir::arith::AndIOp::create(mb.b, loc(), ba, bb).getResult();
    auto picked = mlir::arith::SelectOp::create(mb.b, loc(), cmp, da, db);
    auto pickedBits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, picked);
    auto withZero = mlir::arith::SelectOp::create(mb.b, loc(), bothZero, zeroBits, pickedBits);
    auto qnan = mb.cI64(static_cast<int64_t>(0x7ff8000000000000ULL));
    auto finalBits = mlir::arith::SelectOp::create(mb.b, loc(), anyNan, qnan, withZero);
    return {mb.cI16(TAG_F64), finalBits};
  }
  if (e->op == "pow" && e->args.size() >= 2) {
    BoxedVal a = lowerExpr(e->args[0].get());
    BoxedVal b = lowerExpr(e->args[1].get());
    auto dx = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
    auto dy = extractMathF64(b, e->args[1] ? llvm::StringRef(e->args[1]->type) : llvm::StringRef("f64"));
    auto zero = cF64(0.0);
    auto one = cF64(1.0);
    auto posInf = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty,
                                                 mb.cI64(static_cast<int64_t>(0x7ff0000000000000ULL)))
                      .getResult();
    auto qnanF = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty,
                                                mb.cI64(static_cast<int64_t>(0x7ff8000000000000ULL)))
                     .getResult();
    auto xAbsBits = mlir::arith::AndIOp::create(
        mb.b, loc(), mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, dx), mb.cI64(0x7fffffffffffffffLL));
    auto yAbsBits = mlir::arith::AndIOp::create(
        mb.b, loc(), mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, dy), mb.cI64(0x7fffffffffffffffLL));
    auto absX = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, xAbsBits);
    auto absY = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, yAbsBits);
    auto yIsNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, dy, dy);
    auto yIsZero = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, dy, zero);
    auto absXIsOne = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, absX, one);
    auto yIsInf = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, absY, posInf);
    auto onePowInf = mlir::arith::AndIOp::create(mb.b, loc(), absXIsOne, yIsInf);
    mb.declareExtern("tsfg_rt_det_pow_f64", mb.f64Ty, {mb.f64Ty, mb.f64Ty});
    mlir::Value res = mb.callRet("tsfg_rt_det_pow_f64", mb.f64Ty, {dx, dy});
    res = mlir::arith::SelectOp::create(mb.b, loc(), onePowInf, qnanF, res).getResult();
    res = mlir::arith::SelectOp::create(mb.b, loc(), yIsZero, one, res).getResult();
    res = mlir::arith::SelectOp::create(mb.b, loc(), yIsNan, qnanF, res).getResult();
    return {mb.cI16(TAG_F64), mb.canonF64(res)};
  }
  if ((e->op == "atan2" || e->op == "hypot") && e->args.size() >= 2) {
    BoxedVal a = lowerExpr(e->args[0].get());
    BoxedVal b = lowerExpr(e->args[1].get());
    auto da = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
    auto db = extractMathF64(b, e->args[1] ? llvm::StringRef(e->args[1]->type) : llvm::StringRef("f64"));
    const std::string detSym = "tsfg_rt_det_" + e->op + "_f64";
    mb.declareExtern(detSym, mb.f64Ty, {mb.f64Ty, mb.f64Ty});
    auto res = mb.callRet(detSym, mb.f64Ty, {da, db});
    return {mb.cI16(TAG_F64), mb.canonF64(res)};
  }
  if ((e->op == "isNaN" || e->op == "Number.isNaN" ||
       e->op == "isFinite" || e->op == "Number.isFinite" ||
       e->op == "Number.isInteger") && !e->args.empty()) {
    BoxedVal a = lowerExpr(e->args[0].get());
    auto resSlot = allocLocalSlot("bool");
    storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
    auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_F64));
    auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_F32));
    auto isInt = mlir::arith::OrIOp::create(
        mb.b, loc(),
        mlir::arith::OrIOp::create(
            mb.b, loc(),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_I32)),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_I64))),
        mlir::arith::OrIOp::create(
            mb.b, loc(),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_U32)),
            mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_U64))));
    auto *f64B = createBlock();
    auto *chkF32B = createBlock();
    auto *f32B = createBlock();
    auto *chkIntB = createBlock();
    auto *doneB = createBlock();
    mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32B);

    mb.b.setInsertionPointToStart(f64B);
    mlir::Value r64;
    if (e->op == "isNaN" || e->op == "Number.isNaN") {
      auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, a.pay).getResult();
      r64 = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, d, d).getResult();
    } else {
      auto expMask = mb.cI64(0x7ff0000000000000LL);
      auto expBits = mlir::arith::AndIOp::create(mb.b, loc(), a.pay, expMask);
      auto fin = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, expBits, expMask).getResult();
      if (e->op == "Number.isInteger") {
        auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, a.pay).getResult();
        auto tr = mlir::LLVM::FTruncOp::create(mb.b, loc(), mb.f64Ty, d).getResult();
        auto eqTr = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, tr, d).getResult();
        r64 = mlir::arith::AndIOp::create(mb.b, loc(), fin, eqTr).getResult();
      } else {
        r64 = fin;
      }
    }
    storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(r64)});
    mlir::cf::BranchOp::create(mb.b, loc(), doneB);

    mb.b.setInsertionPointToStart(chkF32B);
    mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, chkIntB);

    mb.b.setInsertionPointToStart(f32B);
    mlir::Value r32;
    auto bits32 = mb.payToI32(a.pay);
    if (e->op == "isNaN" || e->op == "Number.isNaN") {
      auto f = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f32Ty, bits32).getResult();
      r32 = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, f, f).getResult();
    } else {
      auto expMask32 = mb.cI32(0x7f800000);
      auto expBits32 = mlir::arith::AndIOp::create(mb.b, loc(), bits32, expMask32);
      auto fin = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, expBits32, expMask32).getResult();
      if (e->op == "Number.isInteger") {
        auto f = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f32Ty, bits32).getResult();
        auto d = mlir::arith::ExtFOp::create(mb.b, loc(), mb.f64Ty, f).getResult();
        auto tr = mlir::LLVM::FTruncOp::create(mb.b, loc(), mb.f64Ty, d).getResult();
        auto eqTr = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, tr, d).getResult();
        r32 = mlir::arith::AndIOp::create(mb.b, loc(), fin, eqTr).getResult();
      } else {
        r32 = fin;
      }
    }
    storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(r32)});
    mlir::cf::BranchOp::create(mb.b, loc(), doneB);

    mb.b.setInsertionPointToStart(chkIntB);
    if (e->op == "isFinite" || e->op == "Number.isFinite" || e->op == "Number.isInteger") {
      storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(isInt)});
    }
    mlir::cf::BranchOp::create(mb.b, loc(), doneB);

    mb.b.setInsertionPointToStart(doneB);
    return loadSlot(resSlot);
  }
  return {mb.cI16(TAG_F64), mb.cI64(0)};
}

BoxedVal FnLowerer::lowerBuiltinAssertNever() {
  // Deterministic `TSFG_TRAP_NARROW` (11 / `r01-t-narrow`) with zero heap allocation.
  emitSetTrap(RT_TRAP_NARROW);
  auto *deadB = createBlock();
  mb.b.setInsertionPointToStart(deadB);
  return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
}

} // namespace tsfg::unified::aot
