// SPDX-License-Identifier: MIT
#include "bc-builder.h"
#include "bc-lower-calls.h"
#include "bc-lower-vec-scratch.h"

namespace tsfg::unified::bc {

namespace {
bool isStrictInt32OrU32Expr(const FnCompiler &fc, const HirExpr *ex, llvm::StringRef expected,
                            bool allowNullish = false) {
  if (!ex || (expected != "i32" && expected != "u32")) return false;
  auto matches = [&](const std::string &raw) {
    return allowNullish ? (stripNullish(raw) == expected) : (llvm::StringRef(raw) == expected);
  };
  if (!matches(ex->type)) return false;
  if (ex->kind == "local") {
    auto it = fc.localTypes.find(ex->name);
    if (it != fc.localTypes.end() && !matches(it->second)) return false;
  } else if (ex->kind == "binary" && (ex->op == "&&" || ex->op == "||")) {
    return isStrictInt32OrU32Expr(fc, ex->left.get(), expected) &&
           isStrictInt32OrU32Expr(fc, ex->right.get(), expected);
  }
  return true;
}
} // namespace

uint16_t FnCompiler::compileExpr(const HirExpr *e, uint16_t preferredDst) {
  if (e && preferredDst == 0xFFFF) {
    if (e->kind == "this") {
      uint16_t r = (thisReg != 0xFFFF) ? thisReg : lookupLocal("this");
      if (r != 0xFFFF) return r;
    } else if (e->kind == "local") {
      uint16_t r = lookupLocal(e->name);
      if (r != 0xFFFF) return r;
    }
  }
  uint16_t dst = preferredDst;
  if (dst == 0xFFFF) {
    // Ops whose runtime bytecode result is untyped/dynamic in VM predecode must not
    // pool into static scalar slots under reg 192.
    if (isExprDynInPredecode(e)) {
      dst = allocDynReg(e->type);
    } else {
      const bool useTyped = e && !e->type.empty() && e->type != "any" && e->type != "unknown" &&
                            e->kind != "undef" && e->kind != "null";
      dst = useTyped ? allocTypedReg(e->type) : allocReg();
    }
  }
  if (!e) {
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, fn.span);
    return dst;
  }
  const auto &sp = e->span;

  if (e->kind == "undef") {
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->kind == "null") {
    emit(OP_CONST_NULL, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->kind == "bool_lit") {
    emit(OP_CONST_BOOL, dst, 0, 0, e->boolVal ? 1 : 0, sp);
    return dst;
  }
  if (e->kind == "int_lit") {
    if (e->type == "i64" || e->type == "isize") {
      uint64_t bits = static_cast<uint64_t>(parseInt64Val(e->intVal));
      uint32_t idx = mc.internF64(bits);
      emit(OP_CONST_I64, dst, 0, 0, static_cast<int32_t>(idx), sp);
    } else if (e->type == "u64" || e->type == "usize") {
      uint64_t bits = parseUint64Val(e->intVal);
      uint32_t idx = mc.internF64(bits);
      emit(OP_CONST_U64, dst, 0, 0, static_cast<int32_t>(idx), sp);
    } else if (e->type == "u32") {
      uint32_t u = static_cast<uint32_t>(parseUint64Val(e->intVal));
      emit(OP_CONST_U32, dst, 0, 0, static_cast<int32_t>(u), sp);
    } else if (e->type == "u8" || e->type == "u16") {
      uint32_t u = static_cast<uint32_t>(parseUint64Val(e->intVal));
      emit(OP_CONST_U32, dst, 0, 0, static_cast<int32_t>(u), sp);
      emitSubIntWrapIfNeeded(dst, e->type, sp);
    } else if (e->type == "f16") {
      uint32_t bits = parseFloat16AsF32Bits(*e);
      emit(OP_CONST_F32, dst, 0, 0, static_cast<int32_t>(bits), sp);
    } else if (e->type == "f32") {
      uint32_t bits = parseFloat32Bits(*e);
      emit(OP_CONST_F32, dst, 0, 0, static_cast<int32_t>(bits), sp);
    } else if (e->type == "f64" || e->type == "number") {
      uint64_t bits = parseFloat64Bits(*e);
      uint32_t idx = mc.internF64(bits);
      emit(OP_CONST_F64, dst, 0, 0, static_cast<int32_t>(idx), sp);
    } else {
      int32_t v = static_cast<int32_t>(parseInt64Val(e->intVal));
      emit(OP_CONST_I32, dst, 0, 0, v, sp);
      emitSubIntWrapIfNeeded(dst, e->type, sp);
    }
    return dst;
  }
  if (e->kind == "float_lit") {
    if (e->type == "f16") {
      uint32_t bits = parseFloat16AsF32Bits(*e);
      emit(OP_CONST_F32, dst, 0, 0, static_cast<int32_t>(bits), sp);
    } else if (e->type == "f32") {
      uint32_t bits = parseFloat32Bits(*e);
      emit(OP_CONST_F32, dst, 0, 0, static_cast<int32_t>(bits), sp);
    } else {
      uint64_t bits = parseFloat64Bits(*e);
      uint32_t idx = mc.internF64(bits);
      emit(OP_CONST_F64, dst, 0, 0, static_cast<int32_t>(idx), sp);
    }
    return dst;
  }
  if (e->kind == "str_lit") {
    std::vector<uint16_t> units = e->codeUnits.empty() && !e->strVal.empty()
                                      ? utf8ToUtf16(e->strVal)
                                      : e->codeUnits;
    uint32_t idx = mc.internStr(units);
    emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(idx), sp);
    return dst;
  }
  if (e->kind == "this") {
    uint16_t r = (thisReg != 0xFFFF) ? thisReg : lookupLocal("this");
    if (r != 0xFFFF) {
      if (preferredDst == 0xFFFF) return r;
      emit(OP_MOV, dst, r, 0, 0, sp);
    } else {
      emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    }
    return dst;
  }
  if (e->kind == "local") {
    uint16_t r = lookupLocal(e->name);
    if (r != 0xFFFF) {
      if (preferredDst == 0xFFFF) return r;
      emit(OP_MOV, dst, r, 0, 0, sp);
    } else {
      emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    }
    return dst;
  }
  if (e->kind == "env_var") {
    emitEnvRead(dst, e->envDepth, e->envSlot, sp);
    return dst;
  }
  if (e->kind == "global") {
    uint32_t slot = 0;
    if (const auto *g = mc.prog.findGlobal(e->target)) slot = static_cast<uint32_t>(g->slotIndex);
    else {
      auto it = mc.staticFieldGlobalSlot.find(e->target);
      if (it != mc.staticFieldGlobalSlot.end()) slot = it->second;
    }
    emit(OP_GLOBAL_GET, dst, 0, 0, static_cast<int32_t>(slot), sp);
    return dst;
  }
  if (e->kind == "fn_ref" || e->kind == "closure") {
    return compileClosureExpr(*this, e, dst, sp);
  }
  if (e->kind == "unary") {
    if (e->op == "++" || e->op == "--") {
      // Prefix/postfix increment or decrement
      uint16_t oldVal = compileExpr(e->left.get());
      if (!e->prefix && e->left && (e->left->kind == "local" || e->left->kind == "this")) {
        uint16_t saved = allocReg();
        emit(OP_MOV, saved, oldVal, 0, 0, sp);
        oldVal = saved;
      }
      uint16_t one = allocReg();
      if (e->type == "f64" || e->type == "number") {
        uint64_t bits = 0x3ff0000000000000ULL;
        emit(OP_CONST_F64, one, 0, 0, static_cast<int32_t>(mc.internF64(bits)), sp);
      } else if (e->type == "f32" || e->type == "f16") {
        emit(OP_CONST_F32, one, 0, 0, 0x3f800000, sp);
      } else if (e->type == "i64" || e->type == "isize") {
        emit(OP_CONST_I64, one, 0, 0, static_cast<int32_t>(mc.internF64(1ULL)), sp);
      } else if (e->type == "u64" || e->type == "usize") {
        emit(OP_CONST_U64, one, 0, 0, static_cast<int32_t>(mc.internF64(1ULL)), sp);
      } else if (e->type == "u32") {
        emit(OP_CONST_U32, one, 0, 0, 1, sp);
      } else {
        emit(OP_CONST_I32, one, 0, 0, 1, sp);
      }
      uint16_t newVal = allocReg();
      emitBinaryOp(newVal, e->op == "++" ? "+" : "-", e->type, e->type, e->type, oldVal, one, sp);
      emitStoreToLValue(e->left.get(), newVal, sp);
      emit(OP_MOV, dst, e->prefix ? newVal : oldVal, 0, 0, sp);
      return dst;
    }
    uint16_t src = compileExpr(e->left.get());
    if (e->op == "!") {
      emit(OP_BOOL_NOT, dst, src, 0, 0, sp);
    } else if (e->op == "~") {
      emit(OP_BIT_NOT, dst, src, 0, 0, sp);
      emitIntTagWrapIfNeeded(dst, e->type, sp);
    } else if (e->op == "-") {
      if (e->type == "f16") {
        if (mc.isV3) { emit(OP_NEG_F32, dst, src, 0, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); }
        else { emit(OP_NEG_DYN, dst, src, 0, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); }
      } else if (e->type == "f32") {
        if (mc.isV3) emit(OP_NEG_F32, dst, src, 0, 0, sp);
        else { emit(OP_NEG_DYN, dst, src, 0, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); }
      } else if (e->type == "f64" || e->type == "number") {
        emit(OP_NEG_F64, dst, src, 0, 0, sp);
      } else if (e->type == "i32" || e->type == "i8" || e->type == "i16") {
        emit(OP_NEG_I32, dst, src, 0, 0, sp);
        emitSubIntWrapIfNeeded(dst, e->type, sp);
      } else {
        emit(OP_NEG_DYN, dst, src, 0, 0, sp);
      }
    } else {
      emit(OP_MOV, dst, src, 0, 0, sp);
    }
    return dst;
  }
  if (e->kind == "binary") {
    uint16_t exprMark = nextReg;
    size_t spanCnt = spanScopes.back().size();
    size_t bvCnt = byteViewScopes.back().size();
    if (e->op == "&&" || e->op == "||") {
      uint16_t l = compileExpr(e->left.get(), dst);
      if (l != dst) emit(OP_MOV, dst, l, 0, 0, sp);
      uint16_t condR = dst;
      if (e->op == "&&") {
        condR = allocTypedReg("bool");
        emit(OP_BOOL_NOT, condR, dst, 0, 0, sp);
      }
      size_t brDone = emit(OP_COND_BR, 0, condR, 0, 0, sp);
      uint16_t r = compileExpr(e->right.get(), dst);
      if (r != dst) emit(OP_MOV, dst, r, 0, 0, sp);
      patchJump(brDone, curPc());
      if (spanScopes.back().size() == spanCnt && byteViewScopes.back().size() == bvCnt) {
        rewindTempRegs(exprMark);
      }
      return dst;
    }
    uint16_t l = compileExpr(e->left.get());
    uint16_t r = compileExpr(e->right.get());
    emitBinaryOp(dst, e->op, e->type, e->left ? e->left->type : "", e->right ? e->right->type : "", l, r, sp);
    if (spanScopes.back().size() == spanCnt && byteViewScopes.back().size() == bvCnt) {
      rewindTempRegs(exprMark);
    }
    return dst;
  }
  if (e->kind == "nullish") {
    const bool i32Nullish =
        (e->type == "i32" || e->type == "u32") && e->left && isExprDynInPredecode(e->left.get()) &&
        isStrictInt32OrU32Expr(*this, e->left.get(), e->type, /*allowNullish=*/true) &&
        e->right && e->right->kind == "int_lit" && e->right->type == e->type;
    uint16_t l = i32Nullish ? compileExpr(e->left.get()) : compileExpr(e->left.get(), dst);
    if (!i32Nullish && l != dst) emit(OP_MOV, dst, l, 0, 0, sp);
    uint16_t chkReg = i32Nullish ? l : dst;
    uint16_t uReg = allocReg();
    uint16_t nReg = allocReg();
    uint16_t isU = allocTypedReg("bool");
    uint16_t isN = allocTypedReg("bool");
    emit(OP_CONST_UNDEF, uReg, 0, 0, 0, sp);
    emit(OP_STRICT_EQ, isU, chkReg, uReg, 0, sp);
    size_t brEvalRhs1 = emit(OP_COND_BR, 0, isU, 0, 0, sp);
    emit(OP_CONST_NULL, nReg, 0, 0, 0, sp);
    emit(OP_STRICT_EQ, isN, chkReg, nReg, 0, sp);
    size_t brEvalRhs2 = emit(OP_COND_BR, 0, isN, 0, 0, sp);
    if (i32Nullish) emit(OP_INT_WRAP, dst, l, 0, (e->type == "i32") ? 32 : -32, sp);
    size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
    uint32_t rhsPc = curPc();
    patchJump(brEvalRhs1, rhsPc);
    patchJump(brEvalRhs2, rhsPc);
    uint16_t r = compileExpr(e->right.get(), dst);
    if (r != dst) emit(OP_MOV, dst, r, 0, 0, sp);
    patchJump(brDone, curPc());
    return dst;
  }
  if (e->kind == "ternary") {
    uint16_t c = compileExpr(e->cond.get());
    uint16_t notC = allocTypedReg("bool");
    emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
    size_t brElse = emit(OP_COND_BR, 0, notC, 0, 0, sp);
    const bool i32Tern = (e->type == "i32" || e->type == "u32");
    const bool dynT = i32Tern && isExprDynInPredecode(e->thenExpr.get()) &&
                      isStrictInt32OrU32Expr(*this, e->thenExpr.get(), e->type);
    const bool dynE = i32Tern && isExprDynInPredecode(e->elseExpr.get()) &&
                      isStrictInt32OrU32Expr(*this, e->elseExpr.get(), e->type);
    const bool mixIntLit = (dynT && e->elseExpr && e->elseExpr->kind == "int_lit" && e->elseExpr->type == e->type) ||
                           (dynE && e->thenExpr && e->thenExpr->kind == "int_lit" && e->thenExpr->type == e->type);
    const int32_t wrapImm = (e->type == "i32") ? 32 : -32;
    uint16_t tv = (mixIntLit && dynT) ? compileExpr(e->thenExpr.get()) : compileExpr(e->thenExpr.get(), dst);
    if (mixIntLit && dynT) emit(OP_INT_WRAP, dst, tv, 0, wrapImm, sp);
    else if (tv != dst) emit(OP_MOV, dst, tv, 0, 0, sp);
    size_t brEnd = emit(OP_BR, 0, 0, 0, 0, sp);
    patchJump(brElse, curPc());
    uint16_t ev = (mixIntLit && dynE) ? compileExpr(e->elseExpr.get()) : compileExpr(e->elseExpr.get(), dst);
    if (mixIntLit && dynE) emit(OP_INT_WRAP, dst, ev, 0, wrapImm, sp);
    else if (ev != dst) emit(OP_MOV, dst, ev, 0, 0, sp);
    patchJump(brEnd, curPc());
    return dst;
  }
  if (e->kind == "assign") {
    if (e->op.empty() || e->op == "=") {
      llvm::StringRef savedArrHint = pendingArrayLitTargetType;
      if (e->right && e->right->kind == "array_lit") {
        pendingArrayLitTargetType = (e->left && !e->left->type.empty()) ? llvm::StringRef(e->left->type) : llvm::StringRef(e->type);
      }
      uint16_t r = compileExpr(e->right.get());
      pendingArrayLitTargetType = savedArrHint;
      bool emittedTyped = false;
      if (e->left && e->left->kind == "local" && e->right) {
        auto lit = localTypes.find(e->left->name);
        if (lit != localTypes.end()) {
          llvm::StringRef lt = lit->second;
          const bool dynRhs = isExprDynInPredecode(e->right.get()) ||
                              (e->right->kind == "local" && dynInitLocals.count(e->right->name) != 0) ||
                              (e->right->kind == "binary" &&
                               (e->right->op == "&&" || e->right->op == "||") &&
                               (isExprDynInPredecode(e->right->left.get()) ||
                                isExprDynInPredecode(e->right->right.get())));
          if (dynRhs && (lt == "i32" || lt == "u32") &&
              isStrictInt32OrU32Expr(*this, e->right.get(), lt)) {
            emit(OP_INT_WRAP, dst, r, 0, (lt == "i32") ? 32 : -32, sp);
            emittedTyped = true;
          } else if (dynRhs && (lt == "bool" || lt == "boolean") &&
                     (e->right->type == "bool" || e->right->type == "boolean")) {
            uint16_t nb = allocTypedReg("bool");
            emit(OP_BOOL_NOT, nb, r, 0, 0, sp);
            emit(OP_BOOL_NOT, dst, nb, 0, 0, sp);
            emittedTyped = true;
          }
        }
      }
      if (!emittedTyped) emitValueCloneIfNeeded(dst, r, e->type, e->right.get(), sp);
      emitStoreToLValue(e->left.get(), dst, sp);
      return dst;
    }
    if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
      uint16_t cur = compileExpr(e->left.get());
      if (cur != dst) emit(OP_MOV, dst, cur, 0, 0, sp);
      auto skips = emitLogicalAssignSkipCheck(e->op, dst, sp);
      uint16_t r = compileExpr(e->right.get());
      emitValueCloneIfNeeded(dst, r, e->type, e->right.get(), sp);
      emitStoreToLValue(e->left.get(), dst, sp);
      uint32_t donePc = curPc();
      for (size_t j : skips) patchJump(j, donePc);
      return dst;
    }
    // Compound assignment: `+=`, `-=`, etc.
    std::string binOp = e->op.substr(0, e->op.size() - 1);
    uint16_t cur = compileExpr(e->left.get());
    uint16_t rhs = compileExpr(e->right.get());
    emitBinaryOp(dst, binOp, e->type, e->left ? e->left->type : e->type, e->right ? e->right->type : e->type, cur, rhs, sp);
    emitStoreToLValue(e->left.get(), dst, sp);
    return dst;
  }
  if (e->kind == "prop_get" || e->kind == "opt_prop") {
    return compilePropGetExpr(*this, e, dst, sp);
  }
  if (e->kind == "prop_set") {
    return compilePropSetExpr(*this, e, dst, sp);
  }
  if (e->kind == "elem_get" || e->kind == "opt_elem") {
    uint16_t recv = compileExpr(e->receiver.get());
    bool isOpt = (e->kind == "opt_elem" || e->optional);
    std::pair<size_t, size_t> optBrs{0, 0};
    if (isOpt) optBrs = emitOptNullCheck(recv, sp);
    uint16_t idx = compileExpr(!e->args.empty() ? e->args[0].get() : e->right.get());
    std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
    if (recvBaseTy == "string") {
      emitStringIndexBoundsChecked(dst, recv, idx, sp);
    } else if (isScratchSpanType(recvBaseTy)) {
      emit(OP_SCRATCH_SPAN_GET, dst, recv, idx, 0, sp);
    } else {
      emit(OP_ARRAY_GET, dst, recv, idx, 0, sp);
    }
    if (isOpt) finishOptNullCheck(dst, optBrs, sp);
    return dst;
  }
  if (e->kind == "elem_set") {
    uint16_t recv = compileExpr(e->receiver.get());
    uint16_t idx = compileExpr(!e->args.empty() ? e->args[0].get() : e->left.get());
    const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
    bool isScratchRecv = mc.isV3 && e->receiver && isScratchSpanType(stripNullish(e->receiver->type));
    uint8_t getOp = isScratchRecv ? OP_SCRATCH_SPAN_GET : OP_ARRAY_GET;
    if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
      uint16_t oldVal = allocReg();
      emit(getOp, oldVal, recv, idx, 0, sp);
      if (oldVal != dst) emit(OP_MOV, dst, oldVal, 0, 0, sp);
      auto skips = emitLogicalAssignSkipCheck(e->op, dst, sp);
      uint16_t rhs = compileExpr(rhsNode);
      emitValueCloneIfNeeded(dst, rhs, e->type, rhsNode, sp);
      if (isScratchRecv) {
        emit(OP_SCRATCH_SPAN_SET, dst, recv, idx, 0, sp);
      } else if (mc.isV3 && e->receiver && isMutSpanType(e->receiver->type)) {
        emit(OP_SPAN_SET, dst, recv, idx, 0, sp);
      } else {
        emit(OP_ARRAY_SET, dst, recv, idx, 0, sp);
      }
      uint32_t donePc = curPc();
      for (size_t j : skips) patchJump(j, donePc);
      return dst;
    }
    if (!e->op.empty() && e->op != "=") {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      uint16_t oldVal = allocReg();
      if (isScratchRecv) {
        emit(OP_SCRATCH_SPAN_GET, oldVal, recv, idx, 0, sp);
        uint16_t rhs = compileExpr(rhsNode);
        emitBinaryOp(dst, binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, oldVal, rhs, sp);
      } else {
        uint16_t rhs = compileExpr(rhsNode);
        emit(OP_ARRAY_GET, oldVal, recv, idx, 0, sp);
        emitBinaryOp(dst, binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, oldVal, rhs, sp);
      }
    } else {
      uint16_t rhs = compileExpr(rhsNode);
      emitValueCloneIfNeeded(dst, rhs, e->type, rhsNode, sp);
    }
    if (isScratchRecv) {
      emit(OP_SCRATCH_SPAN_SET, dst, recv, idx, 0, sp);
    } else if (mc.isV3 && e->receiver && isMutSpanType(e->receiver->type)) {
      emit(OP_SPAN_SET, dst, recv, idx, 0, sp);
    } else {
      emit(OP_ARRAY_SET, dst, recv, idx, 0, sp);
    }
    return dst;
  }
  if (e->kind == "array_lit" || e->kind == "tuple_lit") {
    llvm::StringRef hintTy = pendingArrayLitTargetType;
    pendingArrayLitTargetType = "";
    std::string elemTy = (e->kind == "array_lit") ? unwrapArrayElemType(e->type) : "";
    int32_t arrFlag = mc.isV3 ? arrayFastKindForElemTypeBc(elemTy, mc.prog) : (elemTy == "u8" ? 1 : 0);
    if (mc.isV3 && e->kind == "array_lit" && arrFlag == 0 && !hintTy.empty() && !isUnionType(hintTy) && isArrayType(hintTy)) {
      int32_t hintKind = arrayFastKindForElemTypeBc(unwrapArrayElemType(hintTy), mc.prog);
      bool compat = false;
      if (hintKind >= 1 && e->args.empty()) {
        compat = true;
      } else if (hintKind == 12) {
        compat = true;
        for (const auto &a : e->args) {
          if (!a || a->kind == "spread") { compat = false; break; }
          bool isNullEl = (a->kind == "null_lit" || a->kind == "null" || a->type == "null");
          bool isClassEl = !isNullEl && arrayFastKindForElemTypeBc(a->type, mc.prog) == 12;
          if (!isNullEl && !isClassEl) { compat = false; break; }
        }
      }
      if (compat) arrFlag = hintKind;
    }
    bool hasSpread = false;
    for (const auto &a : e->args) {
      if (a && a->kind == "spread") { hasSpread = true; break; }
    }
    if (!hasSpread) {
      uint16_t cnt = static_cast<uint16_t>(e->args.size());
      uint16_t base = allocContig(cnt);
      for (uint16_t i = 0; i < cnt; ++i) {
        FnCompiler::compileExpr(e->args[i].get(), base + i);
      }
      emit(OP_ARRAY_NEW, dst, base, cnt, arrFlag, sp);
      return dst;
    }
    emit(OP_ARRAY_NEW, dst, 0, 0, arrFlag, sp);
    for (const auto &a : e->args) {
      if (a && a->kind == "spread") {
        uint16_t src = compileExpr(a->left.get());
        emitArrayCopyInto(dst, src, sp);
      } else {
        uint16_t val = compileExpr(a.get());
        emitArrayPushVal(0xFFFF, dst, val, sp);
      }
    }
    return dst;
  }
  if (e->kind == "object_lit") {
    const auto *td = mc.prog.findType(e->type);
    uint16_t scalarF = static_cast<uint16_t>(std::max<size_t>(e->props.size(), 1));
    uint16_t refF = 0;
    int32_t typeId = 1;
    if (td) {
      typeId = td->numericTypeId;
      auto tit = mc.typeTableIndexById.find(td->id);
      if (tit != mc.typeTableIndexById.end()) {
        scalarF = mc.typeTable[tit->second].scalarFields;
        refF = mc.typeTable[tit->second].refFields;
      }
    }
    emit(OP_NEW_OBJ, dst, scalarF, refF, typeId, sp);
    auto emitCopyFieldsFromDecl = [&](uint16_t srcReg, const HirTypeDecl *srcTd) {
      if (!srcTd || !td) return;
      uint16_t mark = nextReg;
      uint16_t tmp = allocReg();
      for (const auto &sf : srcTd->fields) {
        if (!sf.name.empty() && sf.name[0] == '#') continue;
        int32_t dstIdx = -1;
        for (const auto &df : td->fields) {
          if (df.name == sf.name) { dstIdx = df.index; break; }
        }
        if (dstIdx < 0) continue;
        emit(OP_FIELD_GET, tmp, srcReg, static_cast<uint16_t>(sf.index), static_cast<int32_t>(mc.nextCacheSlot++), sp);
        if (valueTypeNeedsDefensiveClone(sf.type, nullptr, mc.prog)) emit(OP_CLONE_OBJ, tmp, tmp, 0, 0, sp);
        emit(OP_FIELD_SET, tmp, dst, static_cast<uint16_t>(dstIdx), static_cast<int32_t>(mc.nextCacheSlot++), sp);
      }
      nextReg = mark;
    };
    for (size_t i = 0; i < e->props.size(); ++i) {
      if (e->props[i].spread) {
        uint16_t srcReg = compileExpr(e->props[i].value.get());
        std::string rawSrcTy = e->props[i].value ? e->props[i].value->type : "";
        std::string nonNullSrcTy = stripNullish(rawSrcTy);
        std::pair<size_t, size_t> nullBrs{0, 0};
        bool checkNull = mayBeNullishType(rawSrcTy);
        if (checkNull) nullBrs = emitOptNullCheck(srcReg, sp);
        auto arms = splitUnionArms(nonNullSrcTy);
        std::vector<const HirTypeDecl *> srcDecls;
        for (auto arm : arms) {
          if (const auto *stdDecl = mc.prog.findType(arm)) srcDecls.push_back(stdDecl);
        }
        if (srcDecls.size() == 1) {
          emitCopyFieldsFromDecl(srcReg, srcDecls[0]);
        } else if (srcDecls.size() > 1) {
          uint16_t mark = nextReg;
          uint16_t tidReg = allocReg(), cReg = allocReg(), eqReg = allocReg(), notEq = allocReg();
          emit(OP_GET_TYPE_ID, tidReg, srcReg, 0, 0, sp);
          std::vector<size_t> doneJumps;
          for (size_t ai = 0; ai < srcDecls.size(); ++ai) {
            if (ai + 1 < srcDecls.size()) {
              emit(OP_CONST_I32, cReg, 0, 0, srcDecls[ai]->numericTypeId, sp);
              emit(OP_STRICT_EQ, eqReg, tidReg, cReg, 0, sp);
              emit(OP_BOOL_NOT, notEq, eqReg, 0, 0, sp);
              size_t brNext = emit(OP_COND_BR, 0, notEq, 0, 0, sp);
              emitCopyFieldsFromDecl(srcReg, srcDecls[ai]);
              doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
              patchJump(brNext, curPc());
            } else {
              emitCopyFieldsFromDecl(srcReg, srcDecls[ai]);
            }
          }
          uint32_t endPc = curPc();
          for (size_t j : doneJumps) patchJump(j, endPc);
          nextReg = mark;
        }
        if (checkNull) {
          uint32_t skipPc = curPc();
          patchJump(nullBrs.first, skipPc);
          patchJump(nullBrs.second, skipPc);
        }
        continue;
      }
      uint16_t fidx = static_cast<uint16_t>(i);
      std::string fieldTy;
      if (td) {
        for (const auto &f : td->fields) {
          if (f.name == e->props[i].key) { fidx = static_cast<uint16_t>(f.index); fieldTy = f.type; break; }
        }
      }
      uint16_t val = compileExpr(e->props[i].value.get());
      uint16_t storeVal = val;
      if (!fieldTy.empty() && valueTypeNeedsDefensiveClone(fieldTy, e->props[i].value.get(), mc.prog) &&
          (!e->props[i].value || e->props[i].value->kind != "new")) {
        storeVal = allocReg();
        emit(OP_CLONE_OBJ, storeVal, val, 0, 0, sp);
      }
      emit(OP_FIELD_SET, storeVal, dst, fidx, static_cast<int32_t>(mc.nextCacheSlot++), sp);
    }
    return dst;
  }
  if (e->kind == "new") {
    return compileNewExpr(*this, e, dst, sp);
  }
  if (e->kind == "call" || e->kind == "super_ctor" || e->kind == "super_method") {
    return compileCallExpr(*this, e, dst, sp);
  }
  if (e->kind == "method_call") {
    return compileMethodCallExpr(*this, e, dst, sp);
  }
  if (e->kind == "call_indirect" || e->kind == "opt_call") {
    return compileCallIndirectExpr(*this, e, dst, sp);
  }
  if (e->kind == "non_null") {
    uint16_t src = compileExpr(e->left.get());
    emit(OP_ASSERT_NON_NULL, dst, src, 0, 0, sp);
    return dst;
  }
  if (e->kind == "cast") {
    uint16_t src = compileExpr(e->left.get(), dst);
    llvm::StringRef srcTy = e->left ? llvm::StringRef(e->left->type) : llvm::StringRef("");
    if (srcTy == e->type) {
      if (dst != src) emit(OP_MOV, dst, src, 0, 0, sp);
    } else if (e->type == "u8" || e->type == "u16" || e->type == "i8" || e->type == "i16") {
      if (mc.isV3) {
        emit(OP_CONV_SCALAR, dst, src, 0, flatConvScalarCode(e->type, srcTy, "wrap"), sp);
      } else {
        if (e->type == "i8" || e->type == "i16") emit(OP_NARROW_I32, dst, src, 0, 0, sp);
        else if (dst != src) emit(OP_MOV, dst, src, 0, 0, sp);
        emitSubIntWrapIfNeeded(dst, e->type, sp);
      }
    } else if (e->type == "i32") {
      emit(OP_NARROW_I32, dst, src, 0, 0, sp);
    } else if (dst != src) {
      emit(OP_MOV, dst, src, 0, 0, sp);
    }
    return dst;
  }
  if (e->kind == "convert") {
    uint16_t src = compileExpr(e->left.get());
    llvm::StringRef srcTy = e->left ? llvm::StringRef(e->left->type) : llvm::StringRef("");
    if (mc.isV3) {
      if (e->convKind == "reinterpret" && srcTy == "f16" && e->type == "u16") {
        emit(OP_F16_ROUND, dst, src, 0, 1, sp);
      } else if (e->convKind == "reinterpret" && e->type == "f16") {
        emit(OP_F16_ROUND, dst, src, 0, 2, sp);
      } else if (e->type == "f16") {
        emit(OP_F16_ROUND, dst, src, 0, e->convKind == "checked" ? 3 : 0, sp);
      } else {
        int32_t code = flatConvScalarCode(e->type, srcTy, e->convKind);
        emit(OP_CONV_SCALAR, dst, src, 0, code, sp);
      }
    } else {
      if (e->type == "f32") {
        emit(OP_F32_ROUND, dst, src, 0, 0, sp);
      } else if (e->type == "f64" || e->type == "number") {
        uint16_t z = allocReg();
        emit(OP_CONST_F64, z, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
        emit(OP_ADD_DYN, dst, src, z, 0, sp);
      } else if (e->type == "i64" || e->type == "isize" || e->type == "u64" || e->type == "usize") {
        uint16_t z = allocReg();
        emit(OP_CONST_I64, z, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
        emit(OP_ADD_I64, dst, src, z, 0, sp);
      } else if (intWrapImmForType(e->type) != 0) {
        emit(OP_INT_WRAP, dst, src, 0, intWrapImmForType(e->type), sp);
      } else if (e->type == "i32") {
        emit(OP_INT_WRAP, dst, src, 0, 32, sp);
      } else if (e->type == "u32") {
        emit(OP_INT_WRAP, dst, src, 0, -32, sp);
      } else {
        emit(OP_MOV, dst, src, 0, 0, sp);
      }
    }
    return dst;
  }
  if (e->kind == "read_span" || e->kind == "mut_span") {
    uint16_t arr = compileExpr(e->receiver.get());
    uint16_t st = compileExpr(e->args.size() > 0 ? e->args[0].get() : nullptr);
    uint16_t ln = compileExpr(e->args.size() > 1 ? e->args[1].get() : nullptr);
    uint8_t op = (e->kind == "mut_span" && mc.isV3) ? OP_SPAN_MUT_NEW : OP_SPAN_NEW;
    emit(op, dst, arr, st, static_cast<int32_t>(ln), sp);
    spanScopes.back().push_back(dst);
    for (auto &trySpans : tryOwnedSpansStack) trySpans.push_back(dst);
    return dst;
  }
  if (e->kind == "string_view") {
    if (e->op == "byte_length") {
      uint16_t recv = compileExpr(e->receiver ? e->receiver.get() : e->left.get());
      std::pair<size_t, size_t> optBrs{0, 0};
      if (e->optional) optBrs = emitOptNullCheck(recv, sp);
      if (mc.isV3) emit(OP_STR_VIEW_LEN, dst, recv, 0, 0, sp);
      else emit(OP_STR_LEN, dst, recv, 0, 0, sp);
      if (e->optional) finishOptNullCheck(dst, optBrs, sp);
      return dst;
    }
    if (e->op == "byte_at") {
      uint16_t recv = compileExpr(e->receiver ? e->receiver.get() : e->left.get());
      std::pair<size_t, size_t> optBrs{0, 0};
      if (e->optional) optBrs = emitOptNullCheck(recv, sp);
      uint16_t idx = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
      if (mc.isV3) emit(OP_STR_VIEW_BYTE_AT, dst, recv, idx, 0, sp);
      else emit(OP_STR_CHAR_CODE_AT, dst, recv, idx, 0, sp);
      if (e->optional) finishOptNullCheck(dst, optBrs, sp);
      return dst;
    }
    if (e->op == "to_string") {
      uint16_t src = compileExpr(e->left ? e->left.get() : e->receiver.get());
      emit(OP_MOV, dst, src, 0, 0, sp);
      return dst;
    }
    uint16_t src = compileExpr(e->left ? e->left.get() : e->receiver.get());
    if (mc.isV3) {
      emit(OP_STR_VIEW, dst, src, 0, e->op == "from_string_lossy" ? 1 : 0, sp);
    } else {
      emit(OP_MOV, dst, src, 0, 0, sp);
    }
    return dst;
  }
  if (e->kind == "str_op") return compileStrOpExpr(e, dst, sp);
  if (e->kind == "arr_op") return compileArrOpExpr(e, dst, sp);
  if (e->kind == "map_op") return compileMapOpExpr(e, dst, sp);
  if (e->kind == "set_op") return compileSetOpExpr(e, dst, sp);
  if (e->kind == "math_op") return compileMathOpExpr(e, dst, sp);
  if (e->kind == "scratch_op") return compileScratchOpExpr(*this, e, dst, sp);
  if (e->kind == "vec_op") return compileVecOpExpr(*this, e, dst, sp);
  if (e->kind == "byte_op") return compileByteOpExpr(*this, e, dst, sp);
  if (e->kind == "typeof") {
    uint16_t v = compileExpr(e->left.get());
    if (mc.isV3) {
      emit(OP_TYPEOF_OP, dst, v, 0, 0, sp);
    } else {
      llvm::StringRef t = e->left ? llvm::StringRef(e->left->type) : llvm::StringRef("");
      if (t.empty() || t == "unknown" || t == "any" || isUnionType(t)) {
        uint16_t tmp = allocReg(), cmp = allocReg(), probe = allocReg();
        std::vector<size_t> doneJumps;
        // 1. undefined?
        emit(OP_CONST_UNDEF, tmp, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, cmp, v, tmp, 0, sp);
        size_t brUndef = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
        // 2. null? -> "object"
        emit(OP_CONST_NULL, tmp, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, cmp, v, tmp, 0, sp);
        size_t brNull = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
        // 3. boolean?
        emit(OP_CONST_BOOL, tmp, 0, 0, 1, sp);
        emit(OP_STRICT_EQ, cmp, v, tmp, 0, sp);
        size_t brBoolT = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
        emit(OP_CONST_BOOL, tmp, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, cmp, v, tmp, 0, sp);
        size_t brBoolF = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
        // 4. number? (add_dyn(v, 0) === v || v !== v)
        emit(OP_CONST_I32, tmp, 0, 0, 0, sp);
        emit(OP_ADD_DYN, probe, v, tmp, 0, sp);
        emit(OP_STRICT_EQ, cmp, probe, v, 0, sp);
        size_t brNum1 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
        emit(OP_STRICT_EQ, cmp, v, v, 1, sp); // v !== v (NaN)
        size_t brNum2 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
        // 5. string? (add_dyn(v, "") === v)
        emit(OP_CONST_STR, tmp, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
        emit(OP_ADD_DYN, probe, v, tmp, 0, sp);
        emit(OP_STRICT_EQ, cmp, probe, v, 0, sp);
        size_t brStr = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
        // Default: "object"
        patchJump(brNull, curPc());
        emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("object")), sp);
        doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
        patchJump(brUndef, curPc());
        emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("undefined")), sp);
        doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
        patchJump(brBoolT, curPc());
        patchJump(brBoolF, curPc());
        emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("boolean")), sp);
        doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
        patchJump(brNum1, curPc());
        patchJump(brNum2, curPc());
        emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("number")), sp);
        doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
        patchJump(brStr, curPc());
        emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("string")), sp);
        uint32_t endPc = curPc();
        for (size_t j : doneJumps) patchJump(j, endPc);
        return dst;
      }
      llvm::StringRef res = "object";
      if (isNumericType(t)) res = "number";
      else if (t == "bool" || t == "boolean") res = "boolean";
      else if (t == "string") res = "string";
      else if (t == "undefined" || t == "void") res = "undefined";
      else if (isFunctionType(t)) res = "function";
      emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8(res)), sp);
    }
    return dst;
  }
  if (e->kind == "instanceof") {
    uint16_t obj = compileExpr(e->left.get());
    if (e->target == "builtin:Map" || e->target == "builtin:Set") {
      int32_t sentinel = (e->target == "builtin:Map") ? -1 : -2;
      if (mc.isV3) {
        emit(OP_INSTANCEOF_OP, dst, obj, 0, sentinel, sp);
      } else {
        emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
      }
      return dst;
    }
    std::vector<const HirTypeDecl *> desc;
    mc.collectAllDescendants(e->target, desc);
    if (desc.empty()) {
      emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
      return dst;
    }
    if (desc.size() == 1) {
      int32_t targetTid = desc[0]->numericTypeId;
      if (mc.isV3) {
        emit(OP_INSTANCEOF_OP, dst, obj, 0, targetTid, sp);
      } else {
        uint16_t tid = allocReg(), exp = allocReg();
        emit(OP_GET_TYPE_ID, tid, obj, 0, 0, sp);
        emit(OP_CONST_I32, exp, 0, 0, targetTid, sp);
        emit(OP_STRICT_EQ, dst, tid, exp, 0, sp);
      }
      return dst;
    }
    emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
    std::vector<size_t> hitJumps;
    uint16_t matchedReg = allocReg();
    uint16_t objTidReg = mc.isV3 ? 0 : allocReg();
    uint16_t expTidReg = mc.isV3 ? 0 : allocReg();
    if (!mc.isV3) {
      emit(OP_GET_TYPE_ID, objTidReg, obj, 0, 0, sp);
    }
    for (const auto *d : desc) {
      if (mc.isV3) {
        emit(OP_INSTANCEOF_OP, matchedReg, obj, 0, d->numericTypeId, sp);
      } else {
        emit(OP_CONST_I32, expTidReg, 0, 0, d->numericTypeId, sp);
        emit(OP_STRICT_EQ, matchedReg, objTidReg, expTidReg, 0, sp);
      }
      hitJumps.push_back(emit(OP_COND_BR, 0, matchedReg, 0, 0, sp));
    }
    size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
    uint32_t hitPc = curPc();
    for (size_t j : hitJumps) patchJump(j, hitPc);
    emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
    patchJump(brDone, curPc());
    return dst;
  }
  if (e->kind == "fuel_tick") {
    emit(OP_FUEL, 0, 1, 0, 0, sp);
    if (e->left) return compileExpr(e->left.get(), dst);
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->kind == "seq") {
    return compileSeqExpr(*this, e, dst, sp);
  }
  if (e->kind == "spread") {
    return compileExpr(e->left.get(), dst);
  }
  if (e->kind == "gpu_builtin" || e->kind == "gpu_shared" || e->kind == "gpu_atomic" ||
      e->kind == "gpu_indirect_args" || e->kind == "gpu_subgroup" ||
      e->kind == "gpu_tex" || e->kind == "gpu_packed") {
    emit(OP_CONST_U32, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->kind == "ecs_cmd") {
    return compileEcsCmdExpr(*this, e, dst, sp);
  }
  if (e->kind == "trap_bounds") {
    emit(OP_UNREACHABLE_TRAP, 0, 0, 0, 4, sp);
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->kind == "trap_invalid_handle") {
    emit(OP_UNREACHABLE_TRAP, 0, 0, 0, 13, sp);
    emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->kind == "coro_env_save") {
    if (ownEnvReg != 0xFFFF) emit(OP_MOV, dst, ownEnvReg, 0, 0, sp);
    else emit(OP_CONST_NULL, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->kind == "coro_collection_entries") {
    uint16_t iter = compileExpr(e->left.get());
    if (mc.isV3) emit(OP_COLLECTION_ENTRIES, dst, iter, 0, e->boolVal ? 1 : 0, sp);
    else emit(OP_MOV, dst, iter, 0, 0, sp);
    return dst;
  }
  if (e->kind == "coro_bitcast_u32_f32") {
    uint16_t src = compileExpr(e->left.get());
    if (mc.isV3) emit(OP_CONV_SCALAR, dst, src, 0, 19, sp);
    else emit(OP_MOV, dst, src, 0, 0, sp);
    return dst;
  }
  if (e->kind == "coro_bitcast_f32_u32") {
    uint16_t src = compileExpr(e->left.get());
    if (mc.isV3) emit(OP_CONV_SCALAR, dst, src, 0, 18, sp);
    else emit(OP_MOV, dst, src, 0, 0, sp);
    return dst;
  }
  if (e->kind == "coro_get_type_id") {
    uint16_t src = compileExpr(e->left.get());
    emit(OP_GET_TYPE_ID, dst, src, 0, 0, sp);
    return dst;
  }
  error = "r05-bytecode-unsupported-expr: unknown HIR expr kind '" + e->kind + "'";
  emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
  return dst;
}

} // namespace tsfg::unified::bc
