// SPDX-License-Identifier: MIT
#include "bc-builder.h"

namespace tsfg::unified::bc {

uint16_t FnCompiler::compileArrOpExpr(const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  uint16_t arr = compileExpr(e->receiver.get());
  std::pair<size_t, size_t> optBrs{0, 0};
  if (e->optional) optBrs = emitOptNullCheck(arr, sp);
  std::string arrElemTy = e->receiver ? unwrapArrayElemType(e->receiver->type) : "";
  if (e->op == "length") {
    if (mc.isV3 && e->receiver && isScratchSpanType(stripNullish(e->receiver->type))) {
      emit(OP_SCRATCH_SPAN_LEN, dst, arr, 0, 0, sp);
    } else {
      emit(OP_ARRAY_LEN, dst, arr, 0, 0, sp);
    }
  } else if (e->op == "push") {
    if (e->args.empty()) {
      emit(OP_ARRAY_LEN, dst, arr, 0, 0, sp);
    } else {
      for (const auto &a : e->args) {
        if (a && a->kind == "spread") {
          uint16_t src = compileExpr(a->left.get());
          emitArrayCopyInto(arr, src, sp);
          emit(OP_ARRAY_LEN, dst, arr, 0, 0, sp);
        } else {
          uint16_t val = compileExpr(a.get());
          emitArrayPushVal(dst, arr, val, sp);
        }
      }
    }
  } else if (e->op == "pop") {
    if (mc.isV3) {
      emit(OP_ARRAY_POP, dst, arr, 0, 0, sp);
    } else {
      uint16_t mark = nextReg;
      uint16_t len = allocReg(), zero = allocReg(), one = allocReg(), last = allocReg(), isEmpty = allocReg();
      emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
      emit(OP_CONST_I32, zero, 0, 0, 0, sp);
      emit(OP_LE_I32, isEmpty, len, zero, 0, sp);
      size_t brEmpty = emit(OP_COND_BR, 0, isEmpty, 0, 0, sp);
      emit(OP_CONST_I32, one, 0, 0, 1, sp);
      emit(OP_SUB_I32, last, len, one, 0, sp);
      emit(OP_ARRAY_GET, dst, arr, last, 0, sp);
      emit(OP_ARRAY_RESIZE, 0xFFFF, arr, last, 0, sp);
      size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brEmpty, curPc());
      emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      patchJump(brDone, curPc());
      nextReg = mark;
    }
  } else if (e->op == "includes" || e->op == "indexOf") {
    bool isInc = (e->op == "includes");
    uint16_t val = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    uint16_t fromRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                           ? compileExpr(e->args[1].get())
                           : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), zero = allocReg(), one = allocReg(), idx = allocReg();
    uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg(), eq = allocReg();
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    if (fromRaw == 0xFFFF) emit(OP_MOV, idx, zero, 0, 0, sp);
    else emitClampArrIndex(idx, fromRaw, e->args[1]->type, len, zero, sp);
    if (isInc) emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
    else emit(OP_CONST_I32, dst, 0, 0, -1, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, idx, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, elem, arr, idx, 0, sp);
    llvm::StringRef valTy = (!e->args.empty() && e->args[0]) ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("");
    emitStrictEqNumericSafe(eq, elem, val, arrElemTy, valTy, false, isInc, sp);
    size_t brFound = emit(OP_COND_BR, 0, eq, 0, 0, sp);
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brFound, curPc());
    if (isInc) emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
    else emit(OP_MOV, dst, idx, 0, 0, sp);
    patchJump(brExit, curPc());
    nextReg = mark;
  } else if (e->op == "lastIndexOf") {
    uint16_t val = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    uint16_t fromRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                           ? compileExpr(e->args[1].get())
                           : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), zero = allocReg(), one = allocReg(), lastIdx = allocReg(), idx = allocReg();
    uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg(), eq = allocReg();
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    emit(OP_CONST_I32, dst, 0, 0, -1, sp);
    emit(OP_LE_I32, cond, len, zero, 0, sp);
    size_t brEmpty = emit(OP_COND_BR, 0, cond, 0, 0, sp);
    emit(OP_SUB_I32, lastIdx, len, one, 0, sp);
    if (fromRaw == 0xFFFF) {
      emit(OP_MOV, idx, lastIdx, 0, 0, sp);
    } else {
      size_t brFromUndef = SIZE_MAX;
      if (mayBeUndefinedType(e->args[1]->type)) {
        uint16_t uR = allocReg(), isU = allocReg();
        emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, isU, fromRaw, uR, 0, sp);
        brFromUndef = emit(OP_COND_BR, 0, isU, 0, 0, sp);
      }
      emit(OP_LT_I32, cond, fromRaw, zero, 0, sp);
      size_t brNeg = emit(OP_COND_BR, 0, cond, 0, 0, sp);
      emit(OP_GT_I32, cond, fromRaw, lastIdx, 0, sp);
      size_t brTooHi = emit(OP_COND_BR, 0, cond, 0, 0, sp);
      emit(OP_MOV, idx, fromRaw, 0, 0, sp);
      size_t brD1 = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brTooHi, curPc());
      emit(OP_MOV, idx, lastIdx, 0, 0, sp);
      size_t brD2 = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brNeg, curPc());
      emit(OP_ADD_I32, idx, len, fromRaw, 0, sp);
      size_t brD3 = emit(OP_BR, 0, 0, 0, 0, sp);
      if (brFromUndef != SIZE_MAX) {
        patchJump(brFromUndef, curPc());
        emit(OP_MOV, idx, lastIdx, 0, 0, sp);
      }
      uint32_t joinPc = curPc();
      patchJump(brD1, joinPc);
      patchJump(brD2, joinPc);
      patchJump(brD3, joinPc);
    }
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_GE_I32, cond, idx, zero, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, elem, arr, idx, 0, sp);
    llvm::StringRef valTy = (!e->args.empty() && e->args[0]) ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("");
    emitStrictEqNumericSafe(eq, elem, val, arrElemTy, valTy, false, false, sp);
    size_t brFound = emit(OP_COND_BR, 0, eq, 0, 0, sp);
    emit(OP_SUB_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brFound, curPc());
    emit(OP_MOV, dst, idx, 0, 0, sp);
    uint32_t endPc = curPc();
    patchJump(brEmpty, endPc);
    patchJump(brExit, endPc);
    nextReg = mark;
  } else if (e->op == "fill") {
    uint16_t val = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    uint16_t stRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                         ? compileExpr(e->args[1].get())
                         : 0xFFFF;
    uint16_t enRaw = (e->args.size() > 2 && e->args[2] && e->args[2]->kind != "undef")
                         ? compileExpr(e->args[2].get())
                         : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), zero = allocReg(), one = allocReg();
    uint16_t st = allocReg(), en = allocReg(), cond = allocReg(), notCond = allocReg();
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    if (stRaw == 0xFFFF) emit(OP_MOV, st, zero, 0, 0, sp);
    else emitClampArrIndex(st, stRaw, e->args[1]->type, len, zero, sp);
    if (enRaw == 0xFFFF) emit(OP_MOV, en, len, 0, 0, sp);
    else emitClampArrIndex(en, enRaw, e->args[2]->type, len, len, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, st, en, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_SET, val, arr, st, 0, sp);
    emit(OP_ADD_I32, st, st, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brExit, curPc());
    emit(OP_MOV, dst, arr, 0, 0, sp);
    nextReg = mark;
  } else if (e->op == "slice") {
    uint16_t stRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                         ? compileExpr(e->args[0].get())
                         : 0xFFFF;
    uint16_t enRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                         ? compileExpr(e->args[1].get())
                         : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), zero = allocReg(), one = allocReg();
    uint16_t st = allocReg(), en = allocReg(), cond = allocReg(), notCond = allocReg(), elem = allocReg();
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    if (stRaw == 0xFFFF) emit(OP_MOV, st, zero, 0, 0, sp);
    else emitClampArrIndex(st, stRaw, e->args[0]->type, len, zero, sp);
    if (enRaw == 0xFFFF) emit(OP_MOV, en, len, 0, 0, sp);
    else emitClampArrIndex(en, enRaw, e->args[1]->type, len, len, sp);
    std::string resElemTy = !e->type.empty() ? unwrapArrayElemType(e->type) : arrElemTy;
    int32_t resArrFlag = mc.isV3 ? arrayFastKindForElemTypeBc(resElemTy, mc.prog) : (resElemTy == "u8" ? 1 : 0);
    emit(OP_ARRAY_NEW, dst, 0, 0, resArrFlag, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, st, en, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, elem, arr, st, 0, sp);
    emitArrayPushVal(0xFFFF, dst, elem, sp);
    emit(OP_ADD_I32, st, st, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brExit, curPc());
    nextReg = mark;
  } else if (e->op == "concat") {
    std::string resElemTy = !e->type.empty() ? unwrapArrayElemType(e->type) : arrElemTy;
    int32_t resArrFlag = mc.isV3 ? arrayFastKindForElemTypeBc(resElemTy, mc.prog) : (resElemTy == "u8" ? 1 : 0);
    emit(OP_ARRAY_NEW, dst, 0, 0, resArrFlag, sp);
    emitArrayCopyInto(dst, arr, sp);
    auto emitAppendConcatItem = [&](uint16_t itemReg, llvm::StringRef itemTy) {
      if (isStaticPureArrayType(itemTy)) {
        emitArrayCopyInto(dst, itemReg, sp);
      } else if (mayContainArrayType(itemTy)) {
        uint16_t mark = nextReg;
        uint16_t isArr = allocReg(), notArr = allocReg();
        emitIsRuntimeArray(isArr, itemReg, sp);
        emit(OP_BOOL_NOT, notArr, isArr, 0, 0, sp);
        size_t brPush = emit(OP_COND_BR, 0, notArr, 0, 0, sp);
        emitArrayCopyInto(dst, itemReg, sp);
        size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
        patchJump(brPush, curPc());
        emitArrayPushVal(0xFFFF, dst, itemReg, sp);
        patchJump(brDone, curPc());
        nextReg = mark;
      } else {
        emitArrayPushVal(0xFFFF, dst, itemReg, sp);
      }
    };
    for (const auto &a : e->args) {
      if (a && a->kind == "spread") {
        uint16_t src = compileExpr(a->left.get());
        std::string spreadElemTy = a->left ? unwrapArrayElemType(a->left->type) : "";
        if (!mayContainArrayType(spreadElemTy)) {
          emitArrayCopyInto(dst, src, sp);
        } else {
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
          uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg();
          emit(OP_ARRAY_LEN, len, src, 0, 0, sp);
          emit(OP_CONST_I32, idx, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, elem, src, idx, 0, sp);
          emitAppendConcatItem(elem, spreadElemTy);
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brExit, curPc());
          nextReg = mark;
        }
      } else {
        uint16_t item = compileExpr(a.get());
        emitAppendConcatItem(item, a ? llvm::StringRef(a->type) : llvm::StringRef(""));
      }
    }
  } else if (e->op == "reverse") {
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), one = allocReg(), half = allocReg();
    uint16_t iReg = allocReg(), jReg = allocReg(), cond = allocReg(), notCond = allocReg();
    uint16_t aVal = allocReg(), bVal = allocReg();
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    emit(OP_SHR_I32, half, len, one, 0, sp);
    emit(OP_CONST_I32, iReg, 0, 0, 0, sp);
    emit(OP_SUB_I32, jReg, len, one, 0, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, iReg, half, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, aVal, arr, iReg, 0, sp);
    emit(OP_ARRAY_GET, bVal, arr, jReg, 0, sp);
    emit(OP_ARRAY_SET, bVal, arr, iReg, 0, sp);
    emit(OP_ARRAY_SET, aVal, arr, jReg, 0, sp);
    emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
    emit(OP_SUB_I32, jReg, jReg, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brExit, curPc());
    emit(OP_MOV, dst, arr, 0, 0, sp);
    nextReg = mark;
  } else if (e->op == "shift") {
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), zero = allocReg(), one = allocReg(), last = allocReg();
    uint16_t iReg = allocReg(), nxt = allocReg(), cond = allocReg(), notCond = allocReg(), val = allocReg();
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_LE_I32, cond, len, zero, 0, sp);
    size_t brEmpty = emit(OP_COND_BR, 0, cond, 0, 0, sp);
    emit(OP_ARRAY_GET, dst, arr, zero, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    emit(OP_SUB_I32, last, len, one, 0, sp);
    emit(OP_CONST_I32, iReg, 0, 0, 0, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, iReg, last, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brShiftDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ADD_I32, nxt, iReg, one, 0, sp);
    emit(OP_ARRAY_GET, val, arr, nxt, 0, sp);
    emit(OP_ARRAY_SET, val, arr, iReg, 0, sp);
    emit(OP_MOV, iReg, nxt, 0, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brShiftDone, curPc());
    emit(OP_ARRAY_RESIZE, 0xFFFF, arr, last, 0, sp);
    size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
    patchJump(brEmpty, curPc());
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    patchJump(brDone, curPc());
    nextReg = mark;
  } else if (e->op == "unshift") {
    if (e->args.empty()) {
      emit(OP_ARRAY_LEN, dst, arr, 0, 0, sp);
    } else {
      uint16_t prefix = allocReg();
      emit(OP_ARRAY_NEW, prefix, 0, 0, 0, sp);
      for (const auto &a : e->args) {
        if (a && a->kind == "spread") {
          uint16_t src = compileExpr(a->left.get());
          emitArrayCopyInto(prefix, src, sp);
        } else {
          uint16_t val = compileExpr(a.get());
          emitArrayPushVal(0xFFFF, prefix, val, sp);
        }
      }
      uint16_t mark = nextReg;
      uint16_t kReg = allocReg(), oldLen = allocReg(), zero = allocReg(), one = allocReg();
      uint16_t iReg = allocReg(), dIdx = allocReg(), cond = allocReg(), notCond = allocReg();
      uint16_t val = allocReg(), uVal = allocReg();
      emit(OP_ARRAY_LEN, kReg, prefix, 0, 0, sp);
      emit(OP_ARRAY_LEN, oldLen, arr, 0, 0, sp);
      emit(OP_CONST_I32, zero, 0, 0, 0, sp);
      emit(OP_CONST_I32, one, 0, 0, 1, sp);
      emit(OP_LE_I32, cond, kReg, zero, 0, sp);
      size_t brNoItems = emit(OP_COND_BR, 0, cond, 0, 0, sp);
      // 1. Grow arr by k elements via push(undef)
      emit(OP_CONST_UNDEF, uVal, 0, 0, 0, sp);
      emit(OP_CONST_I32, iReg, 0, 0, 0, sp);
      uint32_t growHdr = curPc();
      emit(OP_FUEL, 0, 2, 0, 0, sp);
      emit(OP_LT_I32, cond, iReg, kReg, 0, sp);
      emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
      size_t brGrowDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
      emitArrayPushVal(0xFFFF, arr, uVal, sp);
      emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
      emit(OP_BR, 0, 0, 0, static_cast<int32_t>(growHdr), sp);
      patchJump(brGrowDone, curPc());
      // 2. Shift old elements right by k (from back to front)
      emit(OP_SUB_I32, iReg, oldLen, one, 0, sp);
      uint32_t shiftHdr = curPc();
      emit(OP_FUEL, 0, 2, 0, 0, sp);
      emit(OP_GE_I32, cond, iReg, zero, 0, sp);
      emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
      size_t brShiftDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
      emit(OP_ARRAY_GET, val, arr, iReg, 0, sp);
      emit(OP_ADD_I32, dIdx, iReg, kReg, 0, sp);
      emit(OP_ARRAY_SET, val, arr, dIdx, 0, sp);
      emit(OP_SUB_I32, iReg, iReg, one, 0, sp);
      emit(OP_BR, 0, 0, 0, static_cast<int32_t>(shiftHdr), sp);
      patchJump(brShiftDone, curPc());
      // 3. Copy prefix[0..k-1] into arr[0..k-1]
      emit(OP_CONST_I32, iReg, 0, 0, 0, sp);
      uint32_t copyHdr = curPc();
      emit(OP_FUEL, 0, 2, 0, 0, sp);
      emit(OP_LT_I32, cond, iReg, kReg, 0, sp);
      emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
      size_t brCopyDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
      emit(OP_ARRAY_GET, val, prefix, iReg, 0, sp);
      emit(OP_ARRAY_SET, val, arr, iReg, 0, sp);
      emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
      emit(OP_BR, 0, 0, 0, static_cast<int32_t>(copyHdr), sp);
      patchJump(brCopyDone, curPc());
      patchJump(brNoItems, curPc());
      emit(OP_ARRAY_LEN, dst, arr, 0, 0, sp);
      nextReg = mark;
    }
  } else if (e->op == "map" || e->op == "filter" || e->op == "find" || e->op == "findIndex" ||
             e->op == "every" || e->op == "some" || e->op == "forEach") {
    const HirExpr *cbExpr = !e->args.empty() ? e->args[0].get() : nullptr;
    uint16_t cbReg = compileExpr(cbExpr);
    uint16_t cbArity = resolveCallbackArity(cbExpr, mc.prog, 1, 3);
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
    uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg(), cbRes = allocReg();
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, idx, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    if (e->op == "map" || e->op == "filter") {
      std::string resElemTy = unwrapArrayElemType(e->type);
      if (resElemTy.empty() && e->op == "filter") resElemTy = arrElemTy;
      int32_t resArrFlag = mc.isV3 ? arrayFastKindForElemTypeBc(resElemTy, mc.prog) : (resElemTy == "u8" ? 1 : 0);
      emit(OP_ARRAY_NEW, dst, 0, 0, resArrFlag, sp);
    }
    else if (e->op == "findIndex") emit(OP_CONST_I32, dst, 0, 0, -1, sp);
    else if (e->op == "every") emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
    else if (e->op == "some") emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
    else emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);

    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, idx, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, elem, arr, idx, 0, sp);
    emitInvokeCallbackReg(cbRes, cbReg, cbArity, {elem, idx, arr}, sp);

    size_t brShortCircuit = SIZE_MAX;
    if (e->op == "map") {
      emitArrayPushVal(0xFFFF, dst, cbRes, sp);
    } else if (e->op == "filter") {
      uint16_t notKeep = allocReg();
      emit(OP_BOOL_NOT, notKeep, cbRes, 0, 0, sp);
      size_t brSkip = emit(OP_COND_BR, 0, notKeep, 0, 0, sp);
      emitArrayPushVal(0xFFFF, dst, elem, sp);
      patchJump(brSkip, curPc());
    } else if (e->op == "find") {
      uint16_t notHit = allocReg();
      emit(OP_BOOL_NOT, notHit, cbRes, 0, 0, sp);
      size_t brCont = emit(OP_COND_BR, 0, notHit, 0, 0, sp);
      emit(OP_MOV, dst, elem, 0, 0, sp);
      brShortCircuit = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brCont, curPc());
    } else if (e->op == "findIndex") {
      uint16_t notHit = allocReg();
      emit(OP_BOOL_NOT, notHit, cbRes, 0, 0, sp);
      size_t brCont = emit(OP_COND_BR, 0, notHit, 0, 0, sp);
      emit(OP_MOV, dst, idx, 0, 0, sp);
      brShortCircuit = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brCont, curPc());
    } else if (e->op == "every") {
      uint16_t notOk = allocReg();
      emit(OP_BOOL_NOT, notOk, cbRes, 0, 0, sp);
      size_t brFail = emit(OP_COND_BR, 0, notOk, 0, 0, sp);
      size_t brNext = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brFail, curPc());
      emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
      brShortCircuit = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brNext, curPc());
    } else if (e->op == "some") {
      size_t brHit = emit(OP_COND_BR, 0, cbRes, 0, 0, sp);
      size_t brNext = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brHit, curPc());
      emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
      brShortCircuit = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brNext, curPc());
    }
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    uint32_t exitPc = curPc();
    patchJump(brExit, exitPc);
    if (brShortCircuit != SIZE_MAX) patchJump(brShortCircuit, exitPc);
    nextReg = mark;
  } else if (e->op == "reduce") {
    const HirExpr *cbExpr = !e->args.empty() ? e->args[0].get() : nullptr;
    uint16_t cbReg = compileExpr(cbExpr);
    uint16_t cbArity = resolveCallbackArity(cbExpr, mc.prog, 2, 4);
    bool hasInit = (e->args.size() >= 2 && e->args[1] != nullptr);
    if (hasInit) {
      compileExpr(e->args[1].get(), dst);
    }
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
    uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg();
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    if (hasInit) {
      emit(OP_CONST_I32, idx, 0, 0, 0, sp);
    } else {
      uint16_t zero = allocReg();
      emit(OP_CONST_I32, zero, 0, 0, 0, sp);
      // Traps r01-t-bounds if array is empty!
      emit(OP_ARRAY_GET, dst, arr, zero, 0, sp);
      emit(OP_CONST_I32, idx, 0, 0, 1, sp);
    }
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, idx, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, elem, arr, idx, 0, sp);
    emitInvokeCallbackReg(dst, cbReg, cbArity, {dst, elem, idx, arr}, sp);
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brExit, curPc());
    nextReg = mark;
  } else if (e->op == "join") {
    uint16_t sepRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                          ? compileExpr(e->args[0].get())
                          : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t sep = allocReg(), len = allocReg(), idx = allocReg(), zero = allocReg(), one = allocReg();
    uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg(), elemStr = allocReg();
    if (sepRaw == 0xFFFF) {
      emit(OP_CONST_STR, sep, 0, 0, static_cast<int32_t>(mc.internStrUtf8(",")), sp);
    } else if (mayBeUndefinedType(e->args[0]->type)) {
      uint16_t uR = allocReg(), isU = allocReg();
      emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
      emit(OP_STRICT_EQ, isU, sepRaw, uR, 0, sp);
      size_t brU = emit(OP_COND_BR, 0, isU, 0, 0, sp);
      emit(OP_MOV, sep, sepRaw, 0, 0, sp);
      size_t brD = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brU, curPc());
      emit(OP_CONST_STR, sep, 0, 0, static_cast<int32_t>(mc.internStrUtf8(",")), sp);
      patchJump(brD, curPc());
    } else {
      emit(OP_MOV, sep, sepRaw, 0, 0, sp);
    }
    emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    emit(OP_CONST_I32, idx, 0, 0, 0, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, idx, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    // if (idx > 0) dst = dst + sep;
    emit(OP_GT_I32, cond, idx, zero, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brNoSep = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_STR_CONCAT, dst, dst, sep, 0, sp);
    patchJump(brNoSep, curPc());
    emit(OP_ARRAY_GET, elem, arr, idx, 0, sp);
    // Skip null/undefined elements (JS Array.prototype.join renders null/undefined as "")
    std::pair<size_t, size_t> elemNullBrs{0, 0};
    bool checkElemNull = mayBeNullishType(arrElemTy);
    if (checkElemNull) elemNullBrs = emitOptNullCheck(elem, sp);
    if (arrElemTy == "string") {
      emit(OP_STR_CONCAT, dst, dst, elem, 0, sp);
    } else if (mc.isV3) {
      emit(OP_STR_TO_STRING, elemStr, elem, 0, 0, sp);
      emit(OP_STR_CONCAT, dst, dst, elemStr, 0, sp);
    } else {
      emit(OP_STR_CONCAT, dst, dst, elem, 0, sp);
    }
    if (checkElemNull) {
      uint32_t afterElemPc = curPc();
      patchJump(elemNullBrs.first, afterElemPc);
      patchJump(elemNullBrs.second, afterElemPc);
    }
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brExit, curPc());
    nextReg = mark;
  } else if (e->op == "splice") {
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), zero = allocReg(), one = allocReg();
    uint16_t startReg = allocReg(), delReg = allocReg(), maxDel = allocReg();
    uint16_t cond = allocReg(), notCond = allocReg(), idx = allocReg(), tmpIdx = allocReg(), dstIdx = allocReg();
    uint16_t elem = allocReg(), uVal = allocReg(), ins = allocReg(), insLen = allocReg();
    uint16_t tailStart = allocReg(), tailLen = allocReg(), newLen = allocReg(), diff = allocReg();
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    std::string resElemTy = !e->type.empty() ? unwrapArrayElemType(e->type) : arrElemTy;
    int32_t resArrFlag = mc.isV3 ? arrayFastKindForElemTypeBc(resElemTy, mc.prog) : (resElemTy == "u8" ? 1 : 0);
    emit(OP_ARRAY_NEW, dst, 0, 0, resArrFlag, sp);
    if (e->args.empty()) {
      emit(OP_MOV, startReg, len, 0, 0, sp);
      emit(OP_MOV, delReg, zero, 0, 0, sp);
    } else {
      uint16_t stRaw = compileExpr(e->args[0].get());
      emit(OP_LT_I32, cond, stRaw, zero, 0, sp);
      size_t brNeg = emit(OP_COND_BR, 0, cond, 0, 0, sp);
      emit(OP_GT_I32, cond, stRaw, len, 0, sp);
      size_t brGt = emit(OP_COND_BR, 0, cond, 0, 0, sp);
      emit(OP_MOV, startReg, stRaw, 0, 0, sp);
      size_t brSt1 = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brGt, curPc());
      emit(OP_MOV, startReg, len, 0, 0, sp);
      size_t brSt2 = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brNeg, curPc());
      emit(OP_ADD_I32, startReg, len, stRaw, 0, sp);
      emit(OP_LT_I32, cond, startReg, zero, 0, sp);
      emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
      size_t brStOk = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
      emit(OP_MOV, startReg, zero, 0, 0, sp);
      uint32_t stDone = curPc();
      patchJump(brSt1, stDone);
      patchJump(brSt2, stDone);
      patchJump(brStOk, stDone);

      emit(OP_SUB_I32, maxDel, len, startReg, 0, sp);
      if (e->args.size() < 2 || !e->args[1] || e->args[1]->kind == "undef") {
        emit(OP_MOV, delReg, maxDel, 0, 0, sp);
      } else {
        uint16_t dRaw = compileExpr(e->args[1].get());
        size_t brDelUndef = SIZE_MAX;
        if (mayBeUndefinedType(e->args[1]->type)) {
          uint16_t uR = allocReg(), isU = allocReg();
          emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
          emit(OP_STRICT_EQ, isU, dRaw, uR, 0, sp);
          brDelUndef = emit(OP_COND_BR, 0, isU, 0, 0, sp);
        }
        emit(OP_LT_I32, cond, dRaw, zero, 0, sp);
        size_t brDelNeg = emit(OP_COND_BR, 0, cond, 0, 0, sp);
        emit(OP_GT_I32, cond, dRaw, maxDel, 0, sp);
        size_t brDelGt = emit(OP_COND_BR, 0, cond, 0, 0, sp);
        emit(OP_MOV, delReg, dRaw, 0, 0, sp);
        size_t brD1 = emit(OP_BR, 0, 0, 0, 0, sp);
        patchJump(brDelNeg, curPc());
        emit(OP_MOV, delReg, zero, 0, 0, sp);
        size_t brD2 = emit(OP_BR, 0, 0, 0, 0, sp);
        uint32_t clampMaxPc = curPc();
        if (brDelUndef != SIZE_MAX) patchJump(brDelUndef, clampMaxPc);
        patchJump(brDelGt, clampMaxPc);
        emit(OP_MOV, delReg, maxDel, 0, 0, sp);
        uint32_t delDone = curPc();
        patchJump(brD1, delDone);
        patchJump(brD2, delDone);
      }
    }
    // Collect items to insert from args[2..]
    emit(OP_ARRAY_NEW, ins, 0, 0, 0, sp);
    for (size_t ai = 2; ai < e->args.size(); ++ai) {
      const auto &a = e->args[ai];
      if (a && a->kind == "spread") {
        uint16_t src = compileExpr(a->left.get());
        emitArrayCopyInto(ins, src, sp);
      } else {
        uint16_t val = compileExpr(a.get());
        emitArrayPushVal(0xFFFF, ins, val, sp);
      }
    }
    emit(OP_ARRAY_LEN, insLen, ins, 0, 0, sp);
    // 1. Copy deleted elements into `dst`
    emit(OP_MOV, idx, zero, 0, 0, sp);
    uint32_t delHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, idx, delReg, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brDelCopyDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ADD_I32, tmpIdx, startReg, idx, 0, sp);
    emit(OP_ARRAY_GET, elem, arr, tmpIdx, 0, sp);
    emitArrayPushVal(0xFFFF, dst, elem, sp);
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(delHdr), sp);
    patchJump(brDelCopyDone, curPc());

    // 2. Shift tail left (if shrinking) or right (if growing)
    emit(OP_ADD_I32, tailStart, startReg, delReg, 0, sp);
    emit(OP_SUB_I32, tailLen, len, tailStart, 0, sp);
    emit(OP_SUB_I32, newLen, len, delReg, 0, sp);
    emit(OP_ADD_I32, newLen, newLen, insLen, 0, sp);
    emit(OP_LT_I32, cond, insLen, delReg, 0, sp);
    size_t brShrink = emit(OP_COND_BR, 0, cond, 0, 0, sp);
    emit(OP_GT_I32, cond, insLen, delReg, 0, sp);
    size_t brGrow = emit(OP_COND_BR, 0, cond, 0, 0, sp);
    size_t brShiftDone0 = emit(OP_BR, 0, 0, 0, 0, sp);

    // Shrink: shift tail left, then resize down
    patchJump(brShrink, curPc());
    emit(OP_MOV, idx, zero, 0, 0, sp);
    uint32_t shLHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, idx, tailLen, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brShLDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ADD_I32, tmpIdx, tailStart, idx, 0, sp);
    emit(OP_ARRAY_GET, elem, arr, tmpIdx, 0, sp);
    emit(OP_ADD_I32, dstIdx, startReg, insLen, 0, sp);
    emit(OP_ADD_I32, dstIdx, dstIdx, idx, 0, sp);
    emit(OP_ARRAY_SET, elem, arr, dstIdx, 0, sp);
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(shLHdr), sp);
    patchJump(brShLDone, curPc());
    emit(OP_ARRAY_RESIZE, 0xFFFF, arr, newLen, 0, sp);
    size_t brShiftDone1 = emit(OP_BR, 0, 0, 0, 0, sp);

    // Grow: push `insLen - delReg` undefs, then shift tail right from back to front
    patchJump(brGrow, curPc());
    emit(OP_SUB_I32, diff, insLen, delReg, 0, sp);
    emit(OP_CONST_UNDEF, uVal, 0, 0, 0, sp);
    emit(OP_MOV, idx, zero, 0, 0, sp);
    uint32_t grHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, idx, diff, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brGrDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emitArrayPushVal(0xFFFF, arr, uVal, sp);
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(grHdr), sp);
    patchJump(brGrDone, curPc());
    emit(OP_SUB_I32, idx, tailLen, one, 0, sp);
    uint32_t shRHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_GE_I32, cond, idx, zero, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brShRDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ADD_I32, tmpIdx, tailStart, idx, 0, sp);
    emit(OP_ARRAY_GET, elem, arr, tmpIdx, 0, sp);
    emit(OP_ADD_I32, dstIdx, startReg, insLen, 0, sp);
    emit(OP_ADD_I32, dstIdx, dstIdx, idx, 0, sp);
    emit(OP_ARRAY_SET, elem, arr, dstIdx, 0, sp);
    emit(OP_SUB_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(shRHdr), sp);
    uint32_t shiftEndPc = curPc();
    patchJump(brShRDone, shiftEndPc);
    patchJump(brShiftDone0, shiftEndPc);
    patchJump(brShiftDone1, shiftEndPc);

    // 3. Write inserted items into arr[startReg .. startReg + insLen - 1]
    emit(OP_MOV, idx, zero, 0, 0, sp);
    uint32_t insHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, idx, insLen, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brInsDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, elem, ins, idx, 0, sp);
    emit(OP_ADD_I32, dstIdx, startReg, idx, 0, sp);
    emit(OP_ARRAY_SET, elem, arr, dstIdx, 0, sp);
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(insHdr), sp);
    patchJump(brInsDone, curPc());
    nextReg = mark;
  } else if (e->op == "sort") {
    const HirExpr *cbExpr = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                                ? e->args[0].get()
                                : nullptr;
    uint16_t cbReg = cbExpr ? compileExpr(cbExpr) : 0xFFFF;
    uint16_t cbArity = cbExpr ? resolveCallbackArity(cbExpr, mc.prog, 2, 2) : 0;
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), zero = allocReg(), one = allocReg(), two = allocReg();
    uint16_t tmp = allocReg(), uVal = allocReg(), width = allocReg(), left = allocReg();
    uint16_t mid = allocReg(), right = allocReg(), iReg = allocReg(), jReg = allocReg(), kReg = allocReg();
    uint16_t aVal = allocReg(), bVal = allocReg(), cond = allocReg(), notCond = allocReg();
    uint16_t takeRight = allocReg(), zeroF64 = allocReg(), cmpVal = allocReg();
    emit(OP_MOV, dst, arr, 0, 0, sp);
    emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    emit(OP_CONST_I32, two, 0, 0, 2, sp);
    emit(OP_CONST_UNDEF, uVal, 0, 0, 0, sp);
    emit(OP_CONST_F64, zeroF64, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
    emit(OP_LE_I32, cond, len, one, 0, sp);
    size_t brTrivial = emit(OP_COND_BR, 0, cond, 0, 0, sp);

    // Allocate temp merge buffer `tmp` of length `len`
    emit(OP_ARRAY_NEW, tmp, 0, 0, 0, sp);
    emit(OP_MOV, kReg, zero, 0, 0, sp);
    uint32_t allocHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, kReg, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brAllocDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emitArrayPushVal(0xFFFF, tmp, uVal, sp);
    emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(allocHdr), sp);
    patchJump(brAllocDone, curPc());

    // Bottom-up stable merge sort: width = 1, 2, 4, ...
    emit(OP_MOV, width, one, 0, 0, sp);
    uint32_t widthHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, width, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brWidthDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);

    emit(OP_MOV, left, zero, 0, 0, sp);
    uint32_t leftHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, left, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brLeftDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);

    // mid = min(left + width, len), right = min(mid + width, len)
    emit(OP_ADD_I32, mid, left, width, 0, sp);
    emit(OP_GT_I32, cond, mid, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brMidOk = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_MOV, mid, len, 0, 0, sp);
    patchJump(brMidOk, curPc());

    emit(OP_ADD_I32, right, mid, width, 0, sp);
    emit(OP_GT_I32, cond, right, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brRightOk = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_MOV, right, len, 0, 0, sp);
    patchJump(brRightOk, curPc());

    emit(OP_MOV, iReg, left, 0, 0, sp);
    emit(OP_MOV, jReg, mid, 0, 0, sp);
    emit(OP_MOV, kReg, left, 0, 0, sp);

    // Merge arr[left..mid) and arr[mid..right) into tmp[left..right)
    uint32_t mrgHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, iReg, mid, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brMrgEnd1 = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_LT_I32, cond, jReg, right, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brMrgEnd2 = emit(OP_COND_BR, 0, notCond, 0, 0, sp);

    emit(OP_ARRAY_GET, aVal, arr, iReg, 0, sp);
    emit(OP_ARRAY_GET, bVal, arr, jReg, 0, sp);
    // Compare aVal vs bVal -> set takeRight (true iff aVal > bVal; false on <= or NaN for stability!)
    if (cbReg != 0xFFFF) {
      size_t brCbUndef = SIZE_MAX;
      if (mayBeUndefinedType(cbExpr->type)) {
        uint16_t isU = allocReg();
        emit(OP_STRICT_EQ, isU, cbReg, uVal, 0, sp);
        brCbUndef = emit(OP_COND_BR, 0, isU, 0, 0, sp);
      }
      emitInvokeCallbackReg(cmpVal, cbReg, cbArity, {aVal, bVal}, sp);
      emit(OP_LT_F64, takeRight, zeroF64, cmpVal, 0, sp);
      if (brCbUndef != SIZE_MAX) {
        size_t brCmpDone = emit(OP_BR, 0, 0, 0, 0, sp);
        patchJump(brCbUndef, curPc());
        // Default string comparison fallback when runtime compareFn === undefined
        uint16_t sa = allocReg(), sb = allocReg(), la = allocReg(), lb = allocReg(), mlen = allocReg();
        uint16_t ci = allocReg(), ca = allocReg(), cb2 = allocReg();
        emit(OP_CONST_BOOL, takeRight, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, cond, bVal, uVal, 0, sp);
        size_t brBU = emit(OP_COND_BR, 0, cond, 0, 0, sp);
        emit(OP_STRICT_EQ, cond, aVal, uVal, 0, sp);
        size_t brAU = emit(OP_COND_BR, 0, cond, 0, 0, sp);
        if (mc.isV3) {
          emit(OP_STR_TO_STRING, sa, aVal, 0, 0, sp);
          emit(OP_STR_TO_STRING, sb, bVal, 0, 0, sp);
        } else {
          emit(OP_MOV, sa, aVal, 0, 0, sp);
          emit(OP_MOV, sb, bVal, 0, 0, sp);
        }
        emit(OP_STR_LEN, la, sa, 0, 0, sp);
        emit(OP_STR_LEN, lb, sb, 0, 0, sp);
        emit(OP_LT_I32, cond, la, lb, 0, sp);
        size_t brLaLt = emit(OP_COND_BR, 0, cond, 0, 0, sp);
        emit(OP_MOV, mlen, lb, 0, 0, sp);
        size_t brMl = emit(OP_BR, 0, 0, 0, 0, sp);
        patchJump(brLaLt, curPc());
        emit(OP_MOV, mlen, la, 0, 0, sp);
        patchJump(brMl, curPc());
        emit(OP_MOV, ci, zero, 0, 0, sp);
        uint32_t scHdr = curPc();
        emit(OP_FUEL, 0, 2, 0, 0, sp);
        emit(OP_LT_I32, cond, ci, mlen, 0, sp);
        emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
        size_t brScLen = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
        emit(OP_STR_CHAR_CODE_AT, ca, sa, ci, 0, sp);
        emit(OP_STR_CHAR_CODE_AT, cb2, sb, ci, 0, sp);
        emit(OP_GT_I32, cond, ca, cb2, 0, sp);
        size_t brGtCh = emit(OP_COND_BR, 0, cond, 0, 0, sp);
        emit(OP_LT_I32, cond, ca, cb2, 0, sp);
        size_t brLtCh = emit(OP_COND_BR, 0, cond, 0, 0, sp);
        emit(OP_ADD_I32, ci, ci, one, 0, sp);
        emit(OP_BR, 0, 0, 0, static_cast<int32_t>(scHdr), sp);
        patchJump(brScLen, curPc());
        emit(OP_GT_I32, takeRight, la, lb, 0, sp);
        size_t brScDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
        uint32_t setTruePc = curPc();
        patchJump(brAU, setTruePc);
        patchJump(brGtCh, setTruePc);
        emit(OP_CONST_BOOL, takeRight, 0, 0, 1, sp);
        uint32_t scEndPc = curPc();
        patchJump(brBU, scEndPc);
        patchJump(brLtCh, scEndPc);
        patchJump(brScDone1, scEndPc);
        patchJump(brCmpDone, scEndPc);
      }
    } else {
      // Default JS lexicographic UTF-16 string sort (undefined sorts to end)
      uint16_t sa = allocReg(), sb = allocReg(), la = allocReg(), lb = allocReg(), mlen = allocReg();
      uint16_t ci = allocReg(), ca = allocReg(), cb2 = allocReg();
      emit(OP_CONST_BOOL, takeRight, 0, 0, 0, sp);
      emit(OP_STRICT_EQ, cond, bVal, uVal, 0, sp);
      size_t brBU = emit(OP_COND_BR, 0, cond, 0, 0, sp);
      emit(OP_STRICT_EQ, cond, aVal, uVal, 0, sp);
      size_t brAU = emit(OP_COND_BR, 0, cond, 0, 0, sp);
      if (mc.isV3) {
        emit(OP_STR_TO_STRING, sa, aVal, 0, 0, sp);
        emit(OP_STR_TO_STRING, sb, bVal, 0, 0, sp);
      } else {
        emit(OP_MOV, sa, aVal, 0, 0, sp);
        emit(OP_MOV, sb, bVal, 0, 0, sp);
      }
      emit(OP_STR_LEN, la, sa, 0, 0, sp);
      emit(OP_STR_LEN, lb, sb, 0, 0, sp);
      emit(OP_LT_I32, cond, la, lb, 0, sp);
      size_t brLaLt = emit(OP_COND_BR, 0, cond, 0, 0, sp);
      emit(OP_MOV, mlen, lb, 0, 0, sp);
      size_t brMl = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brLaLt, curPc());
      emit(OP_MOV, mlen, la, 0, 0, sp);
      patchJump(brMl, curPc());
      emit(OP_MOV, ci, zero, 0, 0, sp);
      uint32_t scHdr = curPc();
      emit(OP_FUEL, 0, 2, 0, 0, sp);
      emit(OP_LT_I32, cond, ci, mlen, 0, sp);
      emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
      size_t brScLen = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
      emit(OP_STR_CHAR_CODE_AT, ca, sa, ci, 0, sp);
      emit(OP_STR_CHAR_CODE_AT, cb2, sb, ci, 0, sp);
      emit(OP_GT_I32, cond, ca, cb2, 0, sp);
      size_t brGtCh = emit(OP_COND_BR, 0, cond, 0, 0, sp);
      emit(OP_LT_I32, cond, ca, cb2, 0, sp);
      size_t brLtCh = emit(OP_COND_BR, 0, cond, 0, 0, sp);
      emit(OP_ADD_I32, ci, ci, one, 0, sp);
      emit(OP_BR, 0, 0, 0, static_cast<int32_t>(scHdr), sp);
      patchJump(brScLen, curPc());
      emit(OP_GT_I32, takeRight, la, lb, 0, sp);
      size_t brScDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
      uint32_t setTruePc = curPc();
      patchJump(brAU, setTruePc);
      patchJump(brGtCh, setTruePc);
      emit(OP_CONST_BOOL, takeRight, 0, 0, 1, sp);
      uint32_t scEndPc = curPc();
      patchJump(brBU, scEndPc);
      patchJump(brLtCh, scEndPc);
      patchJump(brScDone1, scEndPc);
    }

    size_t brTakeR = emit(OP_COND_BR, 0, takeRight, 0, 0, sp);
    emit(OP_ARRAY_SET, aVal, tmp, kReg, 0, sp);
    emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
    size_t brPicked = emit(OP_BR, 0, 0, 0, 0, sp);
    patchJump(brTakeR, curPc());
    emit(OP_ARRAY_SET, bVal, tmp, kReg, 0, sp);
    emit(OP_ADD_I32, jReg, jReg, one, 0, sp);
    patchJump(brPicked, curPc());
    emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(mrgHdr), sp);

    uint32_t drainLPc = curPc();
    patchJump(brMrgEnd1, drainLPc);
    patchJump(brMrgEnd2, drainLPc);
    // Drain remaining left
    uint32_t drLHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, iReg, mid, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brDrLDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, aVal, arr, iReg, 0, sp);
    emit(OP_ARRAY_SET, aVal, tmp, kReg, 0, sp);
    emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
    emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(drLHdr), sp);
    patchJump(brDrLDone, curPc());
    // Drain remaining right
    uint32_t drRHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, jReg, right, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brDrRDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, bVal, arr, jReg, 0, sp);
    emit(OP_ARRAY_SET, bVal, tmp, kReg, 0, sp);
    emit(OP_ADD_I32, jReg, jReg, one, 0, sp);
    emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(drRHdr), sp);
    patchJump(brDrRDone, curPc());
    // Copy tmp[left..right) back into arr[left..right)
    emit(OP_MOV, kReg, left, 0, 0, sp);
    uint32_t cpHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, kReg, right, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brCpDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, aVal, tmp, kReg, 0, sp);
    emit(OP_ARRAY_SET, aVal, arr, kReg, 0, sp);
    emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(cpHdr), sp);
    patchJump(brCpDone, curPc());

    emit(OP_MOV, left, right, 0, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(leftHdr), sp);
    patchJump(brLeftDone, curPc());

    emit(OP_MUL_I32, width, width, two, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(widthHdr), sp);
    uint32_t sortEndPc = curPc();
    patchJump(brWidthDone, sortEndPc);
    patchJump(brTrivial, sortEndPc);
    nextReg = mark;
  } else {
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
  }
  if (e->optional) finishOptNullCheck(dst, optBrs, sp);
  return dst;
}

} // namespace tsfg::unified::bc
