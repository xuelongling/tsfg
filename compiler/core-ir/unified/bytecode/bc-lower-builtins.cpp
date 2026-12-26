// SPDX-License-Identifier: MIT
#include "bc-builder.h"

namespace tsfg::unified::bc {

uint16_t FnCompiler::compileStrOpExpr(const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  if (e->op == "concat" && e->left && e->right) {
    uint16_t l = compileExpr(e->left.get());
    uint16_t r = compileExpr(e->right.get());
    emit(OP_STR_CONCAT, dst, l, r, 0, sp);
    return dst;
  }
  if (e->op == "to_string") {
    uint16_t v = compileExpr(e->left ? e->left.get() : e->receiver.get());
    std::pair<size_t, size_t> optBrs{0, 0};
    if (e->optional) optBrs = emitOptNullCheck(v, sp);
    if (mc.isV3) emit(OP_STR_TO_STRING, dst, v, 0, 0, sp);
    else emit(OP_MOV, dst, v, 0, 0, sp);
    if (e->optional) finishOptNullCheck(dst, optBrs, sp);
    return dst;
  }
  uint16_t s = compileExpr(e->receiver ? e->receiver.get() : e->left.get());
  std::pair<size_t, size_t> optBrs{0, 0};
  if (e->optional) optBrs = emitOptNullCheck(s, sp);
  if (e->op == "concat") {
    emit(OP_MOV, dst, s, 0, 0, sp);
    for (const auto &a : e->args) {
      if (a && a->kind == "spread") {
        uint16_t src = compileExpr(a->left.get());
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
        emit(OP_STR_CONCAT, dst, dst, elem, 0, sp);
        emit(OP_ADD_I32, idx, idx, one, 0, sp);
        emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
        patchJump(brExit, curPc());
        nextReg = mark;
      } else {
        uint16_t part = compileExpr(a.get());
        emit(OP_STR_CONCAT, dst, dst, part, 0, sp);
      }
    }
  } else if (e->op == "length") {
    emit(OP_STR_LEN, dst, s, 0, 0, sp);
  } else if (e->op == "index") {
    uint16_t idx = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    emitStringIndexBoundsChecked(dst, s, idx, sp);
  } else if (e->op == "charAt") {
    uint16_t idxRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                          ? compileExpr(e->args[0].get())
                          : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t idx = allocReg(), len = allocReg(), zero = allocReg(), one = allocReg();
    uint16_t cmp = allocReg(), endIdx = allocReg();
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    if (idxRaw == 0xFFFF) {
      emit(OP_MOV, idx, zero, 0, 0, sp);
    } else if (mayBeUndefinedType(e->args[0]->type)) {
      uint16_t uR = allocReg(), isU = allocReg();
      emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
      emit(OP_STRICT_EQ, isU, idxRaw, uR, 0, sp);
      size_t brU = emit(OP_COND_BR, 0, isU, 0, 0, sp);
      emit(OP_MOV, idx, idxRaw, 0, 0, sp);
      size_t brD = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brU, curPc());
      emit(OP_MOV, idx, zero, 0, 0, sp);
      patchJump(brD, curPc());
    } else {
      emit(OP_MOV, idx, idxRaw, 0, 0, sp);
    }
    emit(OP_STR_LEN, len, s, 0, 0, sp);
    emit(OP_LT_I32, cmp, idx, zero, 0, sp);
    size_t brOob1 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_GE_I32, cmp, idx, len, 0, sp);
    size_t brOob2 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_ADD_I32, endIdx, idx, one, 0, sp);
    emit(OP_STR_SLICE, dst, s, idx, static_cast<int32_t>(endIdx), sp);
    size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
    uint32_t oobPc = curPc();
    patchJump(brOob1, oobPc);
    patchJump(brOob2, oobPc);
    emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
    patchJump(brDone, curPc());
    nextReg = mark;
  } else if (e->op == "padStart" || e->op == "padEnd") {
    bool isStart = (e->op == "padStart");
    uint16_t targetLen = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    uint16_t padRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                          ? compileExpr(e->args[1].get())
                          : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t pad = allocReg(), sLen = allocReg(), padLen = allocReg();
    uint16_t zero = allocReg(), one = allocReg(), cmp = allocReg(), notCmp = allocReg();
    uint16_t needed = allocReg(), fullReps = allocReg(), rem = allocReg();
    uint16_t acc = allocReg(), k = allocReg(), remSlice = allocReg();
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    if (padRaw == 0xFFFF) {
      emit(OP_CONST_STR, pad, 0, 0, static_cast<int32_t>(mc.internStrUtf8(" ")), sp);
    } else if (mayBeUndefinedType(e->args[1]->type)) {
      uint16_t uR = allocReg(), isU = allocReg();
      emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
      emit(OP_STRICT_EQ, isU, padRaw, uR, 0, sp);
      size_t brU = emit(OP_COND_BR, 0, isU, 0, 0, sp);
      emit(OP_MOV, pad, padRaw, 0, 0, sp);
      size_t brD = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brU, curPc());
      emit(OP_CONST_STR, pad, 0, 0, static_cast<int32_t>(mc.internStrUtf8(" ")), sp);
      patchJump(brD, curPc());
    } else {
      emit(OP_MOV, pad, padRaw, 0, 0, sp);
    }
    emit(OP_STR_LEN, sLen, s, 0, 0, sp);
    emit(OP_STR_LEN, padLen, pad, 0, 0, sp);
    emit(OP_LE_I32, cmp, targetLen, sLen, 0, sp);
    size_t brNoop1 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_LE_I32, cmp, padLen, zero, 0, sp);
    size_t brNoop2 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_SUB_I32, needed, targetLen, sLen, 0, sp);
    emit(OP_DIV_I32, fullReps, needed, padLen, 0, sp);
    emit(OP_REM_I32, rem, needed, padLen, 0, sp);
    emit(OP_CONST_STR, acc, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
    emit(OP_MOV, k, zero, 0, 0, sp);
    uint32_t repHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cmp, k, fullReps, 0, sp);
    emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brRepDone = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_STR_CONCAT, acc, acc, pad, 0, sp);
    emit(OP_ADD_I32, k, k, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(repHdr), sp);
    patchJump(brRepDone, curPc());
    emit(OP_GT_I32, cmp, rem, zero, 0, sp);
    emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brNoRem = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_STR_SLICE, remSlice, pad, zero, static_cast<int32_t>(rem), sp);
    emit(OP_STR_CONCAT, acc, acc, remSlice, 0, sp);
    patchJump(brNoRem, curPc());
    if (isStart) emit(OP_STR_CONCAT, dst, acc, s, 0, sp);
    else emit(OP_STR_CONCAT, dst, s, acc, 0, sp);
    size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
    uint32_t noopPc = curPc();
    patchJump(brNoop1, noopPc);
    patchJump(brNoop2, noopPc);
    emit(OP_MOV, dst, s, 0, 0, sp);
    patchJump(brDone, curPc());
    nextReg = mark;
  } else if (e->op == "replace") {
    uint16_t needle = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    uint16_t rep = compileExpr(e->args.size() > 1 ? e->args[1].get() : nullptr);
    uint16_t mark = nextReg;
    uint16_t sLen = allocReg(), nLen = allocReg(), zero = allocReg(), negOne = allocReg();
    uint16_t found = allocReg(), cmp = allocReg(), endPos = allocReg();
    uint16_t pre = allocReg(), mid = allocReg(), tail = allocReg();
    emit(OP_STR_LEN, sLen, s, 0, 0, sp);
    emit(OP_STR_LEN, nLen, needle, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, negOne, 0, 0, -1, sp);
    emit(OP_STRICT_EQ, cmp, nLen, zero, 0, sp);
    size_t brEmpty = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emitStrIndexOfImpl(found, s, needle, zero, false, false, sp);
    emit(OP_STRICT_EQ, cmp, found, negOne, 0, sp);
    size_t brNotFound = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_STR_SLICE, pre, s, zero, static_cast<int32_t>(found), sp);
    emit(OP_STR_CONCAT, mid, pre, rep, 0, sp);
    emit(OP_ADD_I32, endPos, found, nLen, 0, sp);
    emit(OP_STR_SLICE, tail, s, endPos, static_cast<int32_t>(sLen), sp);
    emit(OP_STR_CONCAT, dst, mid, tail, 0, sp);
    size_t brDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
    patchJump(brEmpty, curPc());
    emit(OP_STR_CONCAT, dst, rep, s, 0, sp);
    size_t brDone2 = emit(OP_BR, 0, 0, 0, 0, sp);
    patchJump(brNotFound, curPc());
    emit(OP_MOV, dst, s, 0, 0, sp);
    uint32_t endPc = curPc();
    patchJump(brDone1, endPc);
    patchJump(brDone2, endPc);
    nextReg = mark;
  } else if (e->op == "replaceAll") {
    uint16_t needle = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    uint16_t rep = compileExpr(e->args.size() > 1 ? e->args[1].get() : nullptr);
    uint16_t mark = nextReg;
    uint16_t sLen = allocReg(), nLen = allocReg(), zero = allocReg(), one = allocReg(), negOne = allocReg();
    uint16_t pos = allocReg(), nextPos = allocReg(), found = allocReg(), cmp = allocReg(), notCmp = allocReg();
    uint16_t part = allocReg();
    emit(OP_STR_LEN, sLen, s, 0, 0, sp);
    emit(OP_STR_LEN, nLen, needle, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    emit(OP_CONST_I32, negOne, 0, 0, -1, sp);
    emit(OP_STRICT_EQ, cmp, nLen, zero, 0, sp);
    size_t brEmpty = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    // Non-empty needle: replace all non-overlapping matches
    emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
    emit(OP_MOV, pos, zero, 0, 0, sp);
    uint32_t loopHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emitStrIndexOfImpl(found, s, needle, pos, false, false, sp);
    emit(OP_STRICT_EQ, cmp, found, negOne, 0, sp);
    size_t brNotFound = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(found), sp);
    emit(OP_STR_CONCAT, dst, dst, part, 0, sp);
    emit(OP_STR_CONCAT, dst, dst, rep, 0, sp);
    emit(OP_ADD_I32, pos, found, nLen, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(loopHdr), sp);
    patchJump(brNotFound, curPc());
    emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(sLen), sp);
    emit(OP_STR_CONCAT, dst, dst, part, 0, sp);
    size_t brDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
    // Empty needle: insert `rep` at start, between every UTF-16 code unit, and at end
    patchJump(brEmpty, curPc());
    emit(OP_MOV, dst, rep, 0, 0, sp);
    emit(OP_MOV, pos, zero, 0, 0, sp);
    uint32_t chHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cmp, pos, sLen, 0, sp);
    emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brChDone = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_ADD_I32, nextPos, pos, one, 0, sp);
    emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(nextPos), sp);
    emit(OP_STR_CONCAT, dst, dst, part, 0, sp);
    emit(OP_STR_CONCAT, dst, dst, rep, 0, sp);
    emit(OP_MOV, pos, nextPos, 0, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(chHdr), sp);
    uint32_t endPc = curPc();
    patchJump(brDone1, endPc);
    patchJump(brChDone, endPc);
    nextReg = mark;
  } else if (e->op == "charCodeAt") {
    uint16_t idx = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    emit(OP_STR_CHAR_CODE_AT, dst, s, idx, 0, sp);
  } else if (e->op == "slice") {
    uint16_t stRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                         ? compileExpr(e->args[0].get())
                         : 0xFFFF;
    uint16_t enRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                         ? compileExpr(e->args[1].get())
                         : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t st = allocReg(), en = allocReg();
    if (stRaw == 0xFFFF) {
      emit(OP_CONST_I32, st, 0, 0, 0, sp);
    } else if (mayBeUndefinedType(e->args[0]->type)) {
      uint16_t uR = allocReg(), isU = allocReg();
      emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
      emit(OP_STRICT_EQ, isU, stRaw, uR, 0, sp);
      size_t brU = emit(OP_COND_BR, 0, isU, 0, 0, sp);
      emit(OP_MOV, st, stRaw, 0, 0, sp);
      size_t brD = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brU, curPc());
      emit(OP_CONST_I32, st, 0, 0, 0, sp);
      patchJump(brD, curPc());
    } else {
      emit(OP_MOV, st, stRaw, 0, 0, sp);
    }
    if (enRaw == 0xFFFF) {
      emit(OP_STR_LEN, en, s, 0, 0, sp);
    } else if (mayBeUndefinedType(e->args[1]->type)) {
      uint16_t uR = allocReg(), isU = allocReg();
      emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
      emit(OP_STRICT_EQ, isU, enRaw, uR, 0, sp);
      size_t brU = emit(OP_COND_BR, 0, isU, 0, 0, sp);
      emit(OP_MOV, en, enRaw, 0, 0, sp);
      size_t brD = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brU, curPc());
      emit(OP_STR_LEN, en, s, 0, 0, sp);
      patchJump(brD, curPc());
    } else {
      emit(OP_MOV, en, enRaw, 0, 0, sp);
    }
    emit(OP_STR_SLICE, dst, s, st, static_cast<int32_t>(en), sp);
    nextReg = mark;
  } else if (e->op == "substring") {
    uint16_t stRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                         ? compileExpr(e->args[0].get())
                         : 0xFFFF;
    uint16_t enRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                         ? compileExpr(e->args[1].get())
                         : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), zero = allocReg(), st = allocReg(), en = allocReg();
    emit(OP_STR_LEN, len, s, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    if (stRaw == 0xFFFF) emit(OP_MOV, st, zero, 0, 0, sp);
    else emitClampStrPos(st, stRaw, e->args[0]->type, len, zero, sp);
    if (enRaw == 0xFFFF) emit(OP_MOV, en, len, 0, 0, sp);
    else emitClampStrPos(en, enRaw, e->args[1]->type, len, len, sp);
    uint16_t cmp = allocReg(), notCmp = allocReg(), tmp = allocReg();
    emit(OP_GT_I32, cmp, st, en, 0, sp);
    emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brOk = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_MOV, tmp, st, 0, 0, sp);
    emit(OP_MOV, st, en, 0, 0, sp);
    emit(OP_MOV, en, tmp, 0, 0, sp);
    patchJump(brOk, curPc());
    emit(OP_STR_SLICE, dst, s, st, static_cast<int32_t>(en), sp);
    nextReg = mark;
  } else if (e->op == "repeat") {
    uint16_t cnt = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    uint16_t mark = nextReg;
    uint16_t zero = allocReg(), one = allocReg(), iReg = allocReg();
    uint16_t cmp = allocReg(), notCmp = allocReg();
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_LT_I32, cmp, cnt, zero, 0, sp);
    emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brNonNeg = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    // Trap r01-t-bounds on negative repeat count!
    uint16_t trapTmp = allocReg();
    emit(OP_STR_CHAR_CODE_AT, trapTmp, s, cnt, 0, sp);
    patchJump(brNonNeg, curPc());
    emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
    emit(OP_CONST_I32, iReg, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cmp, iReg, cnt, 0, sp);
    emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_STR_CONCAT, dst, dst, s, 0, sp);
    emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brExit, curPc());
    nextReg = mark;
  } else if (e->op == "startsWith") {
    uint16_t q = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    uint16_t posRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                          ? compileExpr(e->args[1].get())
                          : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t sLen = allocReg(), qLen = allocReg(), zero = allocReg(), one = allocReg();
    uint16_t st = allocReg(), rem = allocReg(), kReg = allocReg(), idx = allocReg();
    uint16_t cmp = allocReg(), notCmp = allocReg(), c1 = allocReg(), c2 = allocReg();
    emit(OP_STR_LEN, sLen, s, 0, 0, sp);
    emit(OP_STR_LEN, qLen, q, 0, 0, sp);
    emit(OP_CONST_I32, zero, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    if (posRaw == 0xFFFF) emit(OP_MOV, st, zero, 0, 0, sp);
    else emitClampStrPos(st, posRaw, e->args[1]->type, sLen, zero, sp);
    emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
    emit(OP_SUB_I32, rem, sLen, st, 0, sp);
    emit(OP_GT_I32, cmp, qLen, rem, 0, sp);
    size_t brTooLong = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_CONST_I32, kReg, 0, 0, 0, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cmp, kReg, qLen, 0, sp);
    emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brMatched = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_ADD_I32, idx, st, kReg, 0, sp);
    emit(OP_STR_CHAR_CODE_AT, c1, s, idx, 0, sp);
    emit(OP_STR_CHAR_CODE_AT, c2, q, kReg, 0, sp);
    emit(OP_STRICT_EQ, cmp, c1, c2, 1, sp);
    size_t brMismatch = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brMatched, curPc());
    emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
    uint32_t donePc = curPc();
    patchJump(brTooLong, donePc);
    patchJump(brMismatch, donePc);
    nextReg = mark;
  } else if (e->op == "endsWith") {
    uint16_t q = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    uint16_t endRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                          ? compileExpr(e->args[1].get())
                          : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t sLen = allocReg(), qLen = allocReg(), one = allocReg();
    uint16_t en = allocReg(), st = allocReg(), kReg = allocReg(), idx = allocReg();
    uint16_t cmp = allocReg(), notCmp = allocReg(), c1 = allocReg(), c2 = allocReg();
    emit(OP_STR_LEN, sLen, s, 0, 0, sp);
    emit(OP_STR_LEN, qLen, q, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    if (endRaw == 0xFFFF) emit(OP_MOV, en, sLen, 0, 0, sp);
    else emitClampStrPos(en, endRaw, e->args[1]->type, sLen, sLen, sp);
    emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
    emit(OP_GT_I32, cmp, qLen, en, 0, sp);
    size_t brTooLong = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_SUB_I32, st, en, qLen, 0, sp);
    emit(OP_CONST_I32, kReg, 0, 0, 0, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cmp, kReg, qLen, 0, sp);
    emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brMatched = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_ADD_I32, idx, st, kReg, 0, sp);
    emit(OP_STR_CHAR_CODE_AT, c1, s, idx, 0, sp);
    emit(OP_STR_CHAR_CODE_AT, c2, q, kReg, 0, sp);
    emit(OP_STRICT_EQ, cmp, c1, c2, 1, sp);
    size_t brMismatch = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brMatched, curPc());
    emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
    uint32_t donePc = curPc();
    patchJump(brTooLong, donePc);
    patchJump(brMismatch, donePc);
    nextReg = mark;
  } else if (e->op == "includes" || e->op == "indexOf" || e->op == "lastIndexOf") {
    uint16_t q = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    uint16_t posRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                          ? compileExpr(e->args[1].get())
                          : 0xFFFF;
    uint16_t mark = nextReg;
    uint16_t sLen = allocReg(), defPos = allocReg(), startPos = allocReg();
    emit(OP_STR_LEN, sLen, s, 0, 0, sp);
    bool isLast = (e->op == "lastIndexOf");
    if (isLast) emit(OP_MOV, defPos, sLen, 0, 0, sp);
    else emit(OP_CONST_I32, defPos, 0, 0, 0, sp);
    if (posRaw == 0xFFFF) emit(OP_MOV, startPos, defPos, 0, 0, sp);
    else emitClampStrPos(startPos, posRaw, e->args[1]->type, sLen, defPos, sp);
    emitStrIndexOfImpl(dst, s, q, startPos, e->op == "includes", isLast, sp);
    nextReg = mark;
  } else if (e->op == "trim") {
    uint16_t mark = nextReg;
    uint16_t len = allocReg(), st = allocReg(), en = allocReg(), one = allocReg();
    uint16_t cmp = allocReg(), notCmp = allocReg(), ch = allocReg(), idx = allocReg();
    uint16_t cSp = allocReg(), cLo = allocReg(), cHi = allocReg(), tmp1 = allocReg(), tmp2 = allocReg();
    emit(OP_STR_LEN, len, s, 0, 0, sp);
    emit(OP_CONST_I32, st, 0, 0, 0, sp);
    emit(OP_MOV, en, len, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    emit(OP_CONST_I32, cSp, 0, 0, 0x20, sp);
    emit(OP_CONST_I32, cLo, 0, 0, 0x09, sp);
    emit(OP_CONST_I32, cHi, 0, 0, 0x0D, sp);
    // Trim leading ASCII whitespace (0x20, 0x09..0x0D)
    uint32_t leadHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cmp, st, len, 0, sp);
    emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brLeadEnd = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_STR_CHAR_CODE_AT, ch, s, st, 0, sp);
    emit(OP_STRICT_EQ, cmp, ch, cSp, 0, sp);
    size_t brLeadWs1 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_GE_I32, tmp1, ch, cLo, 0, sp);
    emit(OP_BOOL_NOT, notCmp, tmp1, 0, 0, sp);
    size_t brLeadBreak1 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_LE_I32, tmp2, ch, cHi, 0, sp);
    emit(OP_BOOL_NOT, notCmp, tmp2, 0, 0, sp);
    size_t brLeadBreak2 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    patchJump(brLeadWs1, curPc());
    emit(OP_ADD_I32, st, st, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(leadHdr), sp);
    uint32_t leadDone = curPc();
    patchJump(brLeadEnd, leadDone);
    patchJump(brLeadBreak1, leadDone);
    patchJump(brLeadBreak2, leadDone);
    // Trim trailing ASCII whitespace
    uint32_t trailHdr = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_GT_I32, cmp, en, st, 0, sp);
    emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brTrailEnd = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_SUB_I32, idx, en, one, 0, sp);
    emit(OP_STR_CHAR_CODE_AT, ch, s, idx, 0, sp);
    emit(OP_STRICT_EQ, cmp, ch, cSp, 0, sp);
    size_t brTrailWs1 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_GE_I32, tmp1, ch, cLo, 0, sp);
    emit(OP_BOOL_NOT, notCmp, tmp1, 0, 0, sp);
    size_t brTrailBreak1 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    emit(OP_LE_I32, tmp2, ch, cHi, 0, sp);
    emit(OP_BOOL_NOT, notCmp, tmp2, 0, 0, sp);
    size_t brTrailBreak2 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    patchJump(brTrailWs1, curPc());
    emit(OP_MOV, en, idx, 0, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(trailHdr), sp);
    uint32_t trailDone = curPc();
    patchJump(brTrailEnd, trailDone);
    patchJump(brTrailBreak1, trailDone);
    patchJump(brTrailBreak2, trailDone);
    emit(OP_STR_SLICE, dst, s, st, static_cast<int32_t>(en), sp);
    nextReg = mark;
  } else if (e->op == "toUpperCase") {
    emit(OP_STR_TO_CASE, dst, s, 0, 1, sp);
  } else if (e->op == "toLowerCase") {
    emit(OP_STR_TO_CASE, dst, s, 0, 0, sp);
  } else if (e->op == "split") {
    uint16_t sep = (!e->args.empty() && e->args[0] && e->args[0]->kind != "undef")
                       ? compileExpr(e->args[0].get())
                       : 0xFFFF;
    emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
    if (sep == 0xFFFF) {
      emitArrayPushVal(dst, dst, s, sp);
    } else {
      uint16_t mark = nextReg;
      uint16_t sLen = allocReg(), sepLen = allocReg(), zero = allocReg(), one = allocReg();
      uint16_t pos = allocReg(), found = allocReg(), nextPos = allocReg(), part = allocReg();
      uint16_t cmp = allocReg(), notCmp = allocReg(), negOne = allocReg(), pushTmp = allocReg();
      emit(OP_STR_LEN, sLen, s, 0, 0, sp);
      emit(OP_STR_LEN, sepLen, sep, 0, 0, sp);
      emit(OP_CONST_I32, zero, 0, 0, 0, sp);
      emit(OP_CONST_I32, one, 0, 0, 1, sp);
      emit(OP_CONST_I32, negOne, 0, 0, -1, sp);
      emit(OP_STRICT_EQ, cmp, sepLen, zero, 0, sp);
      size_t brEmptySep = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
      // Non-empty separator loop
      emit(OP_MOV, pos, zero, 0, 0, sp);
      uint32_t loopHdr = curPc();
      emit(OP_FUEL, 0, 2, 0, 0, sp);
      emitStrIndexOfImpl(found, s, sep, pos, false, false, sp);
      emit(OP_STRICT_EQ, cmp, found, negOne, 0, sp);
      size_t brNotFound = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
      emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(found), sp);
      emitArrayPushVal(pushTmp, dst, part, sp);
      emit(OP_ADD_I32, pos, found, sepLen, 0, sp);
      emit(OP_BR, 0, 0, 0, static_cast<int32_t>(loopHdr), sp);
      patchJump(brNotFound, curPc());
      emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(sLen), sp);
      emitArrayPushVal(pushTmp, dst, part, sp);
      size_t brDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
      // Empty separator: split into single UTF-16 code units
      patchJump(brEmptySep, curPc());
      emit(OP_MOV, pos, zero, 0, 0, sp);
      uint32_t charHdr = curPc();
      emit(OP_FUEL, 0, 2, 0, 0, sp);
      emit(OP_LT_I32, cmp, pos, sLen, 0, sp);
      emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
      size_t brCharDone = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
      emit(OP_ADD_I32, nextPos, pos, one, 0, sp);
      emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(nextPos), sp);
      emitArrayPushVal(pushTmp, dst, part, sp);
      emit(OP_MOV, pos, nextPos, 0, 0, sp);
      emit(OP_BR, 0, 0, 0, static_cast<int32_t>(charHdr), sp);
      uint32_t donePc = curPc();
      patchJump(brDone1, donePc);
      patchJump(brCharDone, donePc);
      nextReg = mark;
    }
  } else {
    error = "r05-bytecode-unsupported-expr: unsupported string op '" + e->op + "'";
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
  }
  if (e->optional) finishOptNullCheck(dst, optBrs, sp);
  return dst;
}

uint16_t FnCompiler::compileMapOpExpr(const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  if (!mc.isV3) {
    error = "r05-bytecode-v2-unsupported: map_op requires bytecode v3";
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->op == "new") {
    emit(OP_MAP_NEW, dst, 0, 0, 0, sp);
    return dst;
  }
  if (!e->receiver) {
    error = "r05-bytecode-invalid-map-op: map_op '" + e->op + "' requires receiver";
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  const bool isRecvOnly = (e->op == "size" || e->op == "clear" || e->op == "keys" || e->op == "values" || e->op == "entries");
  const bool isArg1Op = (e->op == "get" || e->op == "has" || e->op == "delete");
  const bool isSetOp = (e->op == "set");
  if (!isRecvOnly && !isArg1Op && !isSetOp) {
    error = "r05-bytecode-invalid-map-op: unsupported map_op '" + e->op + "'";
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (isArg1Op && (e->args.size() < 1 || !e->args[0])) {
    error = "r05-bytecode-invalid-map-op: map_op '" + e->op + "' requires 1 argument";
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (isSetOp && (e->args.size() < 2 || !e->args[0] || !e->args[1])) {
    error = "r05-bytecode-invalid-map-op: map_op 'set' requires 2 arguments";
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  uint16_t recv = compileExpr(e->receiver.get());
  std::pair<size_t, size_t> optBrs{0, 0};
  if (e->optional) optBrs = emitOptNullCheck(recv, sp);
  if (e->op == "size") {
    if (stripNullish(e->type) == "i32") {
      uint16_t raw = allocDynReg("u32");
      emit(OP_MAP_SIZE, raw, recv, 0, 0, sp);
      emit(OP_CONV_SCALAR, dst, raw, 0, 12, sp);
    } else {
      emit(OP_MAP_SIZE, dst, recv, 0, 0, sp);
    }
  } else if (e->op == "clear") {
    emit(OP_MAP_SIZE, dst, recv, 0, 1, sp);
  } else if (e->op == "entries") {
    emit(OP_COLLECTION_ENTRIES, dst, recv, 0, 0, sp);
  } else if (e->op == "keys" || e->op == "values") {
    uint16_t mark = nextReg;
    uint16_t snap = allocReg(), len = allocReg(), idx = allocReg(), one = allocReg();
    uint16_t slotIdx = allocReg(), cond = allocReg(), notCond = allocReg();
    uint16_t pair = allocReg(), elem = allocReg();
    emit(OP_COLLECTION_ENTRIES, snap, recv, 0, 0, sp);
    emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
    emit(OP_ARRAY_LEN, len, snap, 0, 0, sp);
    emit(OP_CONST_I32, idx, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    emit(OP_CONST_I32, slotIdx, 0, 0, e->op == "keys" ? 0 : 1, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, idx, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, pair, snap, idx, 0, sp);
    emit(OP_ARRAY_GET, elem, pair, slotIdx, 0, sp);
    emitArrayPushVal(0xFFFF, dst, elem, sp);
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brExit, curPc());
    nextReg = mark;
  } else if (isArg1Op) {
    uint8_t op = (e->op == "get") ? OP_MAP_GET : (e->op == "has" ? OP_MAP_HAS : OP_MAP_DELETE);
    emit(op, dst, recv, compileExpr(e->args[0].get()), 0, sp);
  } else {
    uint16_t k = compileExpr(e->args[0].get());
    uint16_t v = compileExpr(e->args[1].get());
    emit(OP_MAP_SET, v, recv, k, 0, sp);
    emit(OP_MOV, dst, recv, 0, 0, sp);
  }
  if (e->optional) finishOptNullCheck(dst, optBrs, sp);
  return dst;
}

uint16_t FnCompiler::compileSetOpExpr(const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  if (!mc.isV3) {
    error = "r05-bytecode-v2-unsupported: set_op requires bytecode v3";
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->op == "new") {
    emit(OP_SET_NEW, dst, 0, 0, 0, sp);
    return dst;
  }
  if (!e->receiver) {
    error = "r05-bytecode-invalid-set-op: set_op '" + e->op + "' requires receiver";
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  const bool isRecvOnly = (e->op == "size" || e->op == "clear" || e->op == "keys" || e->op == "values" || e->op == "entries");
  const bool isArg1Op = (e->op == "add" || e->op == "has" || e->op == "delete");
  if (!isRecvOnly && !isArg1Op) {
    error = "r05-bytecode-invalid-set-op: unsupported set_op '" + e->op + "'";
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (isArg1Op && (e->args.size() < 1 || !e->args[0])) {
    error = "r05-bytecode-invalid-set-op: set_op '" + e->op + "' requires 1 argument";
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  uint16_t recv = compileExpr(e->receiver.get());
  std::pair<size_t, size_t> optBrs{0, 0};
  if (e->optional) optBrs = emitOptNullCheck(recv, sp);
  if (e->op == "size") {
    if (stripNullish(e->type) == "i32") {
      uint16_t raw = allocDynReg("u32");
      emit(OP_SET_SIZE, raw, recv, 0, 0, sp);
      emit(OP_CONV_SCALAR, dst, raw, 0, 12, sp);
    } else {
      emit(OP_SET_SIZE, dst, recv, 0, 0, sp);
    }
  } else if (e->op == "clear") {
    emit(OP_SET_SIZE, dst, recv, 0, 1, sp);
  } else if (e->op == "keys" || e->op == "values") {
    emit(OP_COLLECTION_ENTRIES, dst, recv, 0, 1, sp);
  } else if (e->op == "entries") {
    uint16_t mark = nextReg;
    uint16_t snap = allocReg(), len = allocReg(), idx = allocReg(), one = allocReg();
    uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg(), pair = allocReg();
    emit(OP_COLLECTION_ENTRIES, snap, recv, 0, 1, sp);
    emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
    emit(OP_ARRAY_LEN, len, snap, 0, 0, sp);
    emit(OP_CONST_I32, idx, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    uint32_t hdrPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    emit(OP_LT_I32, cond, idx, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    emit(OP_ARRAY_GET, elem, snap, idx, 0, sp);
    uint16_t pBase = allocContig(2);
    emit(OP_MOV, pBase, elem, 0, 0, sp);
    emit(OP_MOV, pBase + 1, elem, 0, 0, sp);
    emit(OP_ARRAY_NEW, pair, pBase, 2, 0, sp);
    emitArrayPushVal(0xFFFF, dst, pair, sp);
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
    patchJump(brExit, curPc());
    nextReg = mark;
  } else if (e->op == "add") {
    uint16_t v = compileExpr(e->args[0].get());
    emit(OP_SET_ADD, 0, recv, v, 0, sp);
    emit(OP_MOV, dst, recv, 0, 0, sp);
  } else {
    uint8_t op = (e->op == "has") ? OP_SET_HAS : OP_SET_DELETE;
    emit(op, dst, recv, compileExpr(e->args[0].get()), 0, sp);
  }
  if (e->optional) finishOptNullCheck(dst, optBrs, sp);
  return dst;
}

uint16_t FnCompiler::compileMathOpExpr(const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  if (mc.isV3) {
    int uid = mathUnaryId(e->op);
    if (uid >= 0 && !e->args.empty()) {
      emit(OP_MATH_UNARY, dst, compileExpr(e->args[0].get()), 0, uid, sp);
      return dst;
    }
    int bid = mathBinaryId(e->op);
    if (bid >= 0 && e->args.size() >= 2) {
      uint16_t a = compileExpr(e->args[0].get());
      uint16_t b = compileExpr(e->args[1].get());
      emit(OP_MATH_BINARY, dst, a, b, bid, sp);
      return dst;
    }
  }
  if (e->op == "imul" && e->args.size() >= 2) {
    emit(OP_MUL_I32, dst, compileExpr(e->args[0].get()), compileExpr(e->args[1].get()), 0, sp);
  } else if (e->op == "fround" && !e->args.empty()) {
    emit(OP_F32_ROUND, dst, compileExpr(e->args[0].get()), 0, 0, sp);
  } else if (e->op == "sign" && !e->args.empty()) {
    uint16_t x = compileExpr(e->args[0].get());
    uint16_t z = allocReg(), cmp = allocReg();
    emit(OP_CONST_F64, z, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
    emit(OP_LT_F64, cmp, z, x, 0, sp);
    size_t brPos = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_LT_F64, cmp, x, z, 0, sp);
    size_t brNeg = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
    emit(OP_MOV, dst, x, 0, 0, sp);
    size_t brDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
    patchJump(brPos, curPc());
    emit(OP_CONST_F64, dst, 0, 0, static_cast<int32_t>(mc.internF64(0x3ff0000000000000ULL)), sp);
    size_t brDone2 = emit(OP_BR, 0, 0, 0, 0, sp);
    patchJump(brNeg, curPc());
    emit(OP_CONST_F64, dst, 0, 0, static_cast<int32_t>(mc.internF64(0xbff0000000000000ULL)), sp);
    uint32_t endPc = curPc();
    patchJump(brDone1, endPc);
    patchJump(brDone2, endPc);
  } else if (e->op == "abs" && !e->args.empty()) {
    uint16_t x = compileExpr(e->args[0].get());
    uint16_t z = allocReg(), isNeg = allocReg();
    emit(OP_CONST_F64, z, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
    emit(OP_LT_F64, isNeg, x, z, 0, sp);
    size_t brNeg = emit(OP_COND_BR, 0, isNeg, 0, 0, sp);
    emit(OP_MOV, dst, x, 0, 0, sp);
    size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
    patchJump(brNeg, curPc());
    emit(OP_NEG_F64, dst, x, 0, 0, sp);
    patchJump(brDone, curPc());
  } else {
    emit(OP_CONST_F64, dst, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
  }
  return dst;
}

uint16_t FnCompiler::compileBuiltinAssertNever(uint16_t dst, const HirSpan &sp) {
  // Deterministic `r01-t-narrow` (trap code 11) with source span anchor and zero heap allocation.
  emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
  emit(OP_ASSERT_NON_NULL, dst, dst, 0, 0, sp);
  return dst;
}

} // namespace tsfg::unified::bc
