// SPDX-License-Identifier: MIT
#include "aot-module-ctx.h"
#include "aot-vec-scratch.h"

namespace tsfg::unified::aot {

BoxedVal FnLowerer::lowerExpr(const HirExpr *e) {
  if (!e || isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};

  if (e->kind == "undef") return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  if (e->kind == "null") return {mb.cI16(TAG_NULL), mb.cI64(0)};
  if (e->kind == "bool_lit") return {mb.cI16(TAG_BOOL), mb.cI64(e->boolVal ? 1 : 0)};

  if (e->kind == "int_lit") {
    if (e->type == "i64" || e->type == "isize") return {mb.cI16(TAG_I64), mb.cI64(parseInt64Val(e->intVal))};
    if (e->type == "u64" || e->type == "usize") return {mb.cI16(TAG_U64), mb.cI64(static_cast<int64_t>(parseUint64Val(e->intVal)))};
    if (e->type == "u32") return {mb.cI16(TAG_U32), mb.cI64(static_cast<uint32_t>(parseUint64Val(e->intVal)))};
    if (e->type == "u8" || e->type == "u16") return emitSubIntWrap({mb.cI16(TAG_U32), mb.cI64(static_cast<uint32_t>(parseUint64Val(e->intVal)))}, e->type);
    if (e->type == "f16") return {mb.cI16(TAG_F32), mb.cI64(parseFloat16AsF32Bits(*e))};
    if (e->type == "f32") return {mb.cI16(TAG_F32), mb.cI64(parseFloat32Bits(*e))};
    if (e->type == "f64" || e->type == "number") return {mb.cI16(TAG_F64), mb.cI64(static_cast<int64_t>(parseFloat64Bits(*e)))};
    int32_t v = static_cast<int32_t>(parseInt64Val(e->intVal));
    return emitSubIntWrap({mb.cI16(TAG_I32), mb.cI64(static_cast<uint32_t>(v))}, e->type);
  }

  if (e->kind == "float_lit") {
    if (e->type == "f16") return {mb.cI16(TAG_F32), mb.cI64(parseFloat16AsF32Bits(*e))};
    if (e->type == "f32") return {mb.cI16(TAG_F32), mb.cI64(parseFloat32Bits(*e))};
    return {mb.cI16(TAG_F64), mb.cI64(static_cast<int64_t>(parseFloat64Bits(*e)))};
  }

  if (e->kind == "str_lit") {
    std::vector<uint16_t> units = e->codeUnits.empty() && !e->strVal.empty()
                                      ? utf8ToUtf16(e->strVal)
                                      : e->codeUnits;
    auto [sym, len] = mb.internUtf16Global(units);
    mlir::Value dataPtr = (len > 0)
                              ? mlir::LLVM::AddressOfOp::create(mb.b, loc(), mb.ptrTy, sym).getResult()
                              : mb.cNullPtr();
    auto p = mb.callRet("tsfg_rt_alloc_string_u16", mb.ptrTy, {engArg, dataPtr, mb.cI32(len)});
    return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
  }

  if (e->kind == "this") {
    if (const auto *s = lookupLocal("this")) return loadSlot(*s);
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  if (e->kind == "local") {
    BoxedVal unboxedVecBoxed;
    if (isVecMathType(e->type) && tryLoadUnboxedVecLocalBoxed(*this, e->name, e->type, unboxedVecBoxed)) {
      return unboxedVecBoxed;
    }
    if (const auto *s = lookupLocal(e->name)) return loadSlot(*s);
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  if (e->kind == "env_var") {
    return emitEnvLoad(e->envDepth, e->envSlot);
  }
  if (e->kind == "global") {
    setCurrentDebugLoc(e->span);
    uint32_t slot = 0;
    if (const auto *g = mb.prog.findGlobal(e->target)) slot = static_cast<uint32_t>(g->slotIndex);
    else if (auto it = mb.staticFieldGlobalSlot.find(e->target); it != mb.staticFieldGlobalSlot.end()) slot = it->second;
    return emitGlobalGet(slot);
  }
  setCurrentDebugLoc(e->span);
  if (e->kind == "fn_ref" || e->kind == "closure") {
    auto fit = mb.fnIdxById.find(e->target);
    if (fit == mb.fnIdxById.end()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    uint32_t tidx = fit->second;
    mlir::Value resolvedEnv = resolveEnvForCallee(tidx);
    mlir::Value envPtr = resolvedEnv ? resolvedEnv : mb.cNullPtr();
    auto clPtr = mb.callRet("tsfg_rt_alloc_closure", mb.ptrTy, {engArg, mb.cI32(tidx), envPtr});
    return {mb.cI16(TAG_CLOSURE), mb.ptrToPay(clPtr)};
  }

  if (e->kind == "unary") {
    if (e->op == "++" || e->op == "--") {
      BoxedVal oldV = lowerExpr(e->left.get());
      BoxedVal one = (e->type == "f64" || e->type == "number")
                         ? BoxedVal{mb.cI16(TAG_F64), mb.cI64(0x3ff0000000000000ULL)}
                         : ((e->type == "f32" || e->type == "f16") ? BoxedVal{mb.cI16(TAG_F32), mb.cI64(0x3f800000)}
                                             : BoxedVal{mb.cI16(defaultTagForType(e->type)), mb.cI64(1)});
      BoxedVal newV = emitBinary(e->op == "++" ? "+" : "-", e->type, e->type, e->type, oldV, one);
      emitStoreToLValue(e->left.get(), newV);
      return e->prefix ? newV : oldV;
    }
    BoxedVal src = lowerExpr(e->left.get());
    if (e->op == "!") {
      auto b1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, src.pay, mb.cI64(0));
      return {mb.cI16(TAG_BOOL), mb.boolToPay(b1)};
    }
    if (e->op == "~") {
      auto inv = mlir::arith::XOrIOp::create(mb.b, loc(), mb.payToI32(src.pay), mb.cI32(-1));
      return emitSubIntWrap({mb.cI16(defaultTagForType(e->type)), mb.i32ToPay(inv)}, e->type);
    }
    if (e->op == "-") {
      if (e->type == "f64" || e->type == "number") {
        auto nf = mlir::arith::NegFOp::create(mb.b, loc(), mb.payToF64(src.pay, e->left ? e->left->type : "f64"));
        return {mb.cI16(TAG_F64), mb.canonF64(nf)};
      }
      if (e->type == "f32" || e->type == "f16") {
        auto nf = mlir::arith::NegFOp::create(mb.b, loc(), mb.payToF32(src.pay, e->left ? e->left->type : "f32"));
        return {mb.cI16(TAG_F32), mb.canonF32(nf)};
      }
      if (e->type == "i64" || e->type == "isize") {
        return {mb.cI16(TAG_I64), mlir::arith::SubIOp::create(mb.b, loc(), mb.cI64(0), src.pay)};
      }
      auto neg32 = mlir::arith::SubIOp::create(mb.b, loc(), mb.cI32(0), mb.payToI32(src.pay));
      return emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(neg32)}, e->type);
    }
    return src;
  }

  if (e->kind == "binary") {
    if (e->op == "&&" || e->op == "||") {
      auto resSlot = allocLocalSlot(e->type);
      BoxedVal lv = lowerExpr(e->left.get());
      storeSlot(resSlot, lv);
      mlir::Value isTrue = toCondI1(lv);
      auto *rhsB = createBlock();
      auto *doneB = createBlock();
      if (e->op == "&&") mlir::cf::CondBranchOp::create(mb.b, loc(), isTrue, rhsB, doneB);
      else mlir::cf::CondBranchOp::create(mb.b, loc(), isTrue, doneB, rhsB);
      mb.b.setInsertionPointToStart(rhsB);
      BoxedVal rv = lowerExpr(e->right.get());
      if (!isTerminated()) {
        storeSlot(resSlot, rv);
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      }
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    BoxedVal lv = lowerExpr(e->left.get());
    if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    std::string lhsTy = e->left ? e->left->type : "";
    if (mayHoldGcPtrTypeAot(lhsTy)) {
      auto lvSlot = rootVal(lv, lhsTy);
      BoxedVal rv = lowerExpr(e->right.get());
      if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      lv = loadSlot(lvSlot);
      setCurrentDebugLoc(e->span);
      return emitBinary(e->op, e->type, lhsTy, e->right ? e->right->type : "", lv, rv, false,
                        e->left.get(), e->right.get());
    }
    BoxedVal rv = lowerExpr(e->right.get());
    if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    setCurrentDebugLoc(e->span);
    bool elideShift = false;
    if (e->op == "<<" || e->op == ">>" || e->op == ">>>") {
      llvm::StringRef opTy = (e->type.empty() || isUnionType(e->type)) ? llvm::StringRef(lhsTy) : llvm::StringRef(e->type);
      int32_t sw = (opTy == "i64" || opTy == "u64" || opTy == "isize" || opTy == "usize") ? 64
                 : ((opTy == "i8" || opTy == "u8") ? 8 : ((opTy == "i16" || opTy == "u16") ? 16 : 32));
      elideShift = canStaticallyElideShiftCheck(e->right.get(), sw);
    }
    return emitBinary(e->op, e->type, lhsTy, e->right ? e->right->type : "", lv, rv, elideShift,
                      e->left.get(), e->right.get());
  }

  if (e->kind == "nullish") {
    auto resSlot = allocLocalSlot(e->type);
    BoxedVal lv = lowerExpr(e->left.get());
    storeSlot(resSlot, lv);
    auto isUndef = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, lv.tag, mb.cI16(TAG_UNDEF));
    auto isNull = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, lv.tag, mb.cI16(TAG_NULL));
    auto isNullish = mlir::arith::OrIOp::create(mb.b, loc(), isUndef, isNull);
    auto *rhsB = createBlock();
    auto *doneB = createBlock();
    mlir::cf::CondBranchOp::create(mb.b, loc(), isNullish, rhsB, doneB);
    mb.b.setInsertionPointToStart(rhsB);
    BoxedVal rv = lowerExpr(e->right.get());
    if (!isTerminated()) {
      storeSlot(resSlot, rv);
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
    }
    mb.b.setInsertionPointToStart(doneB);
    return loadSlot(resSlot);
  }

  if (e->kind == "ternary") {
    auto resSlot = allocLocalSlot(e->type);
    mlir::Value cond = toCondI1(lowerExpr(e->cond.get()));
    auto *thenB = createBlock();
    auto *elseB = createBlock();
    auto *doneB = createBlock();
    mlir::cf::CondBranchOp::create(mb.b, loc(), cond, thenB, elseB);
    mb.b.setInsertionPointToStart(thenB);
    BoxedVal tv = lowerExpr(e->thenExpr.get());
    if (!isTerminated()) {
      storeSlot(resSlot, tv);
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
    }
    mb.b.setInsertionPointToStart(elseB);
    BoxedVal ev = lowerExpr(e->elseExpr.get());
    if (!isTerminated()) {
      storeSlot(resSlot, ev);
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
    }
    mb.b.setInsertionPointToStart(doneB);
    return loadSlot(resSlot);
  }

  if (e->kind == "assign") {
    if (e->op.empty() || e->op == "=") {
      llvm::StringRef savedArrHint = pendingArrayLitTargetType;
      if (e->right && e->right->kind == "array_lit") {
        pendingArrayLitTargetType = (e->left && !e->left->type.empty()) ? llvm::StringRef(e->left->type) : llvm::StringRef(e->type);
      }
      BoxedVal rhsRaw = lowerExpr(e->right.get());
      pendingArrayLitTargetType = savedArrHint;
      BoxedVal rv = emitObjCloneIfValue(rhsRaw, e->type, e->right.get());
      setCurrentDebugLoc(e->span);
      emitStoreToLValue(e->left.get(), rv);
      return rv;
    }
    if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
      BoxedVal cur = lowerExpr(e->left.get());
      auto resSlot = allocLocalSlot(e->type);
      storeSlot(resSlot, cur);
      auto needRhs = logicalAssignNeedsRhsI1(e->op, cur);
      auto *rhsB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), needRhs, rhsB, doneB);
      mb.b.setInsertionPointToStart(rhsB);
      BoxedVal rv = emitObjCloneIfValue(lowerExpr(e->right.get()), e->type, e->right.get());
      if (!isTerminated()) {
        setCurrentDebugLoc(e->span);
        emitStoreToLValue(e->left.get(), rv);
        storeSlot(resSlot, rv);
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      }
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    std::string binOp = e->op.substr(0, e->op.size() - 1);
    BoxedVal cur = lowerExpr(e->left.get());
    BoxedVal rhs = lowerExpr(e->right.get());
    setCurrentDebugLoc(e->span);
    BoxedVal nv = emitBinary(binOp, e->type, e->left ? e->left->type : e->type, e->right ? e->right->type : e->type, cur, rhs);
    emitStoreToLValue(e->left.get(), nv);
    return nv;
  }

  if (e->kind == "prop_get" && !e->optional && e->target.empty() && e->receiver &&
      e->receiver->kind == "local" && isVecMathType(e->receiver->type)) {
    BoxedVal vecFieldFast;
    if (tryLowerUnboxedVecFieldGet(*this, e, vecFieldFast)) {
      return vecFieldFast;
    }
  }
  if (e->kind == "prop_get" || e->kind == "opt_prop") {
    if (e->kind == "prop_get" && !e->optional && e->name == "length" &&
        e->receiver && e->receiver->kind == "local") {
      if (const auto *sv = lookupSmallVec(e->receiver->name)) {
        BoxedVal sp = loadSlot(sv->spillSlot);
        auto isInline = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                                    sp.tag, mb.cI16(TAG_UNDEF));
        auto *inlB = createBlock();
        auto *heapB = createBlock();
        auto *mergeB = createBlock();
        auto resAlloca = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
        mlir::cf::CondBranchOp::create(mb.b, loc(), isInline, inlB, heapB);
        mb.b.setInsertionPointToStart(inlB);
        mlir::Value inlLen = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, sv->lenAlloca);
        mlir::LLVM::StoreOp::create(mb.b, loc(), inlLen, resAlloca);
        mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
        mb.b.setInsertionPointToStart(heapB);
        mlir::Value hLen = mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(sp.pay)});
        mlir::LLVM::StoreOp::create(mb.b, loc(), hLen, resAlloca);
        mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
        mb.b.setInsertionPointToStart(mergeB);
        mlir::Value finalLen = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, resAlloca);
        return {mb.cI16(TAG_U32), mb.i32ToPay(finalLen)};
      }
    }
    if (e->kind != "opt_prop" && !e->optional && e->name == "length" &&
        e->receiver && e->receiver->kind == "local" && !activeScratchSpanPtrs.empty()) {
      std::string fastRecvTy = stripNullish(e->receiver->type);
      if (isScratchSpanType(fastRecvTy)) {
        if (const auto *vb = lookupBinding(e->receiver->name); vb && vb->bindingId != kInvalidBindingId) {
          auto cit = activeScratchSpanPtrs.find(vb->bindingId);
          if (cit != activeScratchSpanPtrs.end() && !cit->second.fallbackHandlePay && !cit->second.invalidOrOobTrapCode32) {
            return {mb.cI16(TAG_U32), mb.i32ToPay(cit->second.len32)};
          }
        }
      }
    }
    BoxedVal rawRecv = lowerExpr(e->receiver.get());
    bool isOpt = (e->kind == "opt_prop" || e->optional);
    std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
    return withOptionalRecv(rawRecv, isOpt, e->type, [&](BoxedVal recv) -> BoxedVal {
      if (e->name == "length" && recvBaseTy == "string") {
        auto l = mb.callRet("tsfg_rt_string_len", mb.i32Ty, {mb.payToPtr(recv.pay)});
        return {mb.cI16(TAG_I32), mb.i32ToPay(l)};
      }
      if (e->name == "length" && isScratchSpanType(recvBaseTy)) {
        return {mb.cI16(TAG_U32), mb.i32ToPay(lowerScratchSpanLen(*this, recv))};
      }
      if (e->name == "length" && isSpanType(recvBaseTy)) {
        auto l = mb.callRet("tsfg_rt_span_len", mb.i32Ty, {engArg, mb.payToPtr(recv.pay)});
        emitCheckTrapOnly();
        return {mb.cI16(TAG_U32), mb.i32ToPay(l)};
      }
      if (e->name == "length" && isArrayType(recvBaseTy)) {
        auto l = mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(recv.pay)});
        return {mb.cI16(TAG_U32), mb.i32ToPay(l)};
      }
      BoxedVal vecFieldOut;
      if (tryLowerVecFieldGet(*this, e, recv, recvBaseTy, vecFieldOut)) {
        return vecFieldOut;
      }
      if (!e->target.empty()) {
        auto fit = mb.fnIdxById.find(e->target);
        if (fit != mb.fnIdxById.end()) {
          return emitCallToFunction(fit->second, e->target, nullptr, {recv}, true);
        }
      }
      mlir::Value objPtr = mb.payToPtr(recv.pay);
      std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
      return emitObjFieldGet(objPtr, e->fieldIndex, ownerTy, e->name, e->type);
    });
  }

  if (e->kind == "prop_set") {
    auto resolvePropFieldType = [&]() -> llvm::StringRef {
      std::string rBase = e->receiver ? stripNullish(e->receiver->type) : "";
      std::string own = !e->ownerType.empty() ? e->ownerType : rBase;
      size_t lt = own.find('<');
      llvm::StringRef ownKey = (lt != std::string::npos) ? llvm::StringRef(own).slice(0, lt).trim() : llvm::StringRef(own).trim();
      for (const HirTypeDecl *td = mb.prog.findType(ownKey); td != nullptr;
           td = td->baseClass.empty() ? nullptr : mb.prog.findType(td->baseClass)) {
        for (const auto &fld : td->fields) {
          if (fld.name == e->name && !fld.type.empty()) return fld.type;
        }
      }
      return e->type;
    };
    BoxedVal recv = lowerExpr(e->receiver.get());
    const bool simpleDirectSet = e->target.empty() && e->name != "length" &&
                                 (e->op.empty() || e->op == "=") &&
                                 !valueTypeNeedsDefensiveClone(e->type, e->right.get(), mb.prog) &&
                                 exprCannotTriggerGc(e->right.get());
    if (simpleDirectSet) {
      llvm::StringRef savedArrHint = pendingArrayLitTargetType;
      if (e->right && e->right->kind == "array_lit") pendingArrayLitTargetType = resolvePropFieldType();
      BoxedVal rv = lowerExpr(e->right.get());
      pendingArrayLitTargetType = savedArrHint;
      if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
      mlir::Value objPtr = mb.payToPtr(recv.pay);
      std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
      emitOptimizedObjFieldSet(objPtr, e->fieldIndex, ownerTy, e->name, e->type, rv);
      return rv;
    }
    LocalSlot recvSlot;
    recvSlot = rootVal(recv);
    std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
    bool isSetterCall = !e->target.empty() && mb.fnIdxById.count(e->target);
    if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
      BoxedVal oldV;
      if (isSetterCall) {
        std::string getterId;
        std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
        for (const HirTypeDecl *td = mb.prog.findType(ownerTy); td != nullptr;
             td = td->baseClass.empty() ? nullptr : mb.prog.findType(td->baseClass)) {
          for (const auto &m : td->methods) {
            if (m.kind == "getter" && m.name == e->name && mb.fnIdxById.count(m.functionId)) {
              getterId = m.functionId;
              break;
            }
          }
          if (!getterId.empty()) break;
        }
        if (!getterId.empty()) {
          oldV = emitCallToFunction(mb.fnIdxById.at(getterId), getterId, nullptr, {recv}, true);
          recv = loadSlot(recvSlot);
        } else if (e->fieldIndex >= 0) {
          mlir::Value objPtr = mb.payToPtr(recv.pay);
          std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
          oldV = emitObjFieldGet(objPtr, e->fieldIndex, ownerTy, e->name, e->type);
        } else {
          mb.error = "[unified-aot-prop-set] logical assignment on write-only setter '" + e->name + "' without getter";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
      } else {
        mlir::Value objPtr = mb.payToPtr(recv.pay);
        std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
        oldV = emitObjFieldGet(objPtr, e->fieldIndex, ownerTy, e->name, e->type);
      }
      auto resSlot = allocLocalSlot(e->type);
      storeSlot(resSlot, oldV);
      auto needRhs = logicalAssignNeedsRhsI1(e->op, oldV);
      auto *rhsB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), needRhs, rhsB, doneB);
      mb.b.setInsertionPointToStart(rhsB);
      BoxedVal rv = emitObjCloneIfValue(lowerExpr(e->right.get()), e->type, e->right.get());
      if (!isTerminated()) {
        recv = loadSlot(recvSlot);
        storeSlot(resSlot, rv);
        if (isSetterCall) {
          auto fit = mb.fnIdxById.find(e->target);
          emitCallToFunction(fit->second, e->target, nullptr, {recv, rv}, true);
        } else {
          mlir::Value objPtr = mb.payToPtr(recv.pay);
          std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
          emitOptimizedObjFieldSet(objPtr, e->fieldIndex, ownerTy, e->name, e->type, rv);
        }
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      }
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    llvm::StringRef savedArrHint = pendingArrayLitTargetType;
    if ((e->op.empty() || e->op == "=") && e->right && e->right->kind == "array_lit") {
      pendingArrayLitTargetType = resolvePropFieldType();
    }
    BoxedVal rv = lowerExpr(e->right.get());
    pendingArrayLitTargetType = savedArrHint;
    recv = loadSlot(recvSlot);
    if (e->name == "length" && isArrayType(recvBaseTy)) {
      if (!e->op.empty() && e->op != "=") {
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        auto curLen = mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(recv.pay)});
        BoxedVal oldV{mb.cI16(TAG_U32), mb.i32ToPay(curLen)};
        rv = emitBinary(binOp, e->type, "u32", e->right ? e->right->type : e->type, oldV, rv);
        recv = loadSlot(recvSlot);
      }
      auto newLen32 = mb.payToI32(rv.pay);
      if (e->right && (e->right->type == "i32" || e->right->type == "i16" || e->right->type == "i8")) {
        auto neg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, newLen32, mb.cI32(0));
        auto *trapB = createBlock();
        auto *okB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), neg, trapB, okB);
        mb.b.setInsertionPointToStart(trapB);
        emitSetTrap(RT_TRAP_BOUNDS);
        mb.b.setInsertionPointToStart(okB);
        recv = loadSlot(recvSlot);
      }
      {
        mb.callVoid("tsfg_rt_array_resize", {engArg, mb.payToPtr(recv.pay), newLen32});
      }
      emitCheckTrapOnly();
      return rv;
    }
    if (!e->op.empty() && e->op != "=") {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      BoxedVal oldV;
      if (isSetterCall) {
        std::string getterId;
        std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
        for (const HirTypeDecl *td = mb.prog.findType(ownerTy); td != nullptr;
             td = td->baseClass.empty() ? nullptr : mb.prog.findType(td->baseClass)) {
          for (const auto &m : td->methods) {
            if (m.kind == "getter" && m.name == e->name && mb.fnIdxById.count(m.functionId)) {
              getterId = m.functionId;
              break;
            }
          }
          if (!getterId.empty()) break;
        }
        if (!getterId.empty()) {
          LocalSlot rvPreSlot;
          rvPreSlot = rootVal(rv);
          oldV = emitCallToFunction(mb.fnIdxById.at(getterId), getterId, nullptr, {recv}, true);
          {
            recv = loadSlot(recvSlot);
            rv = loadSlot(rvPreSlot);
          }
        } else if (e->fieldIndex >= 0) {
          mlir::Value objPtr = mb.payToPtr(recv.pay);
          std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
          oldV = emitObjFieldGet(objPtr, e->fieldIndex, ownerTy, e->name, e->type);
        } else {
          mb.error = "[unified-aot-prop-set] compound assignment on write-only setter '" + e->name + "' without getter";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
      } else {
        mlir::Value objPtr = mb.payToPtr(recv.pay);
        std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
        oldV = emitObjFieldGet(objPtr, e->fieldIndex, ownerTy, e->name, e->type);
      }
      rv = emitBinary(binOp, e->type, e->type, e->right ? e->right->type : e->type, oldV, rv);
      recv = loadSlot(recvSlot);
    } else {
      rv = emitObjCloneIfValue(rv, e->type, e->right.get());
      recv = loadSlot(recvSlot);
    }
    if (isSetterCall) {
      auto fit = mb.fnIdxById.find(e->target);
      LocalSlot rvSlot;
      rvSlot = rootVal(rv);
      emitCallToFunction(fit->second, e->target, nullptr, {recv, rv}, true);
      return loadSlot(rvSlot);
    }
    {
      mlir::Value objPtr = mb.payToPtr(recv.pay);
      std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
      emitOptimizedObjFieldSet(objPtr, e->fieldIndex, ownerTy, e->name, e->type, rv);
    }
    return rv;
  }

  if (e->kind == "elem_get" || e->kind == "opt_elem") {
    bool isOpt = (e->kind == "opt_elem" || e->optional);
    const HirExpr *idxExpr = !e->args.empty() ? e->args[0].get() : e->right.get();
    if (!isOpt) {
      if (e->receiver && e->receiver->kind == "local") {
        if (const auto *sv = lookupSmallVec(e->receiver->name)) {
          BoxedVal idxV = lowerExpr(idxExpr);
          if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
          mlir::Value idx32 = mb.payToI32(idxV.pay);
          BoxedVal sp = loadSlot(sv->spillSlot);
          auto isInline = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                                      sp.tag, mb.cI16(TAG_UNDEF));
          auto *inlB = createBlock();
          auto *heapB = createBlock();
          auto *mergeB = createBlock();
          auto resSlot = allocLocalSlot(e->type);
          mlir::cf::CondBranchOp::create(mb.b, loc(), isInline, inlB, heapB);
          mb.b.setInsertionPointToStart(inlB);
          mlir::Value curLen = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, sv->lenAlloca);
          auto inBounds = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, idx32, curLen);
          auto *okB = createBlock();
          auto *trapB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), inBounds, okB, trapB);
          mb.b.setInsertionPointToStart(trapB);
          setCurrentDebugLoc(e->span);
          emitSetTrap(RT_TRAP_BOUNDS);
          mb.b.setInsertionPointToStart(okB);
          auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, sv->inlineBufPtr,
                                              llvm::ArrayRef<mlir::LLVM::GEPArg>{idx32});
          storeSlot(resSlot, mb.loadTsfgVal(ep));
          mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
          mb.b.setInsertionPointToStart(heapB);
          setCurrentDebugLoc(e->span);
          storeSlot(resSlot, emitContainerGetVal(sp, idx32, sv->arrTy));
          if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
          mb.b.setInsertionPointToStart(mergeB);
          return loadSlot(resSlot);
        }
      }
      int64_t elidedOff = 0;
      if (const auto *elided = findElidedViewAccess(e->receiver.get(), idxExpr, elidedOff)) {
        mlir::Value idx32 = (elidedOff < 0)
                                ? mb.payToI32(lowerExpr(idxExpr).pay)
                                : emitElidedIndexI32(*elided, elidedOff);
        if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        return emitElidedSpanGet(*elided, idx32, e->type);
      }
    }
    if (!isOpt && e->receiver && e->receiver->kind == "local" && !activeScratchSpanPtrs.empty() &&
        idxExpr && (idxExpr->type == "u32" || idxExpr->type == "u16" || idxExpr->type == "u8" ||
                    idxExpr->type == "i32" || idxExpr->type == "i16" || idxExpr->type == "i8")) {
      std::string fastRecvTy = stripNullish(e->receiver->type);
      if (isScratchSpanType(fastRecvTy)) {
        if (const auto *vb = lookupBinding(e->receiver->name)) {
          auto cit = activeScratchSpanPtrs.find(vb->bindingId);
          if (cit != activeScratchSpanPtrs.end()) {
            const auto cs = cit->second;
            BoxedVal idx = lowerExpr(idxExpr);
            if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
            setCurrentDebugLoc(e->span);
            mlir::Value idx32 = mb.payToI32(idx.pay);
            return emitCachedScratchLoad(*this, cs, idx32, e->type, fastRecvTy, idx, idxExpr->type);
          }
        }
      }
    }
    BoxedVal rawRecv = lowerExpr(e->receiver.get());
    std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
    return withOptionalRecv(rawRecv, isOpt, e->type, [&](BoxedVal recv) -> BoxedVal {
      LocalSlot recvSlot;
      recvSlot = rootVal(recv);
      BoxedVal idx = lowerExpr(idxExpr);
      if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      recv = loadSlot(recvSlot);
      setCurrentDebugLoc(e->span);
      if (isScratchSpanType(recvBaseTy)) {
        return lowerScratchSpanGet(*this, recv, idx, recvBaseTy, idxExpr ? idxExpr->type : "");
      }
      auto idx32 = mb.payToI32(idx.pay);
      if (recvBaseTy == "string") {
        return emitStringIndexBoundsChecked(recv, idx32);
      }
      mlir::Value targetPtr = mb.payToPtr(recv.pay);
      bool isSp = isSpanType(recvBaseTy);
      uint32_t pk = (!isSp && !isUnionType(recvBaseTy) && isArrayType(recvBaseTy))
                        ? arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(recvBaseTy), mb.prog)
                        : 0u;
      if (mb.useLinuxX64FastIntrinsics() && pk >= 1u) {
        auto pair = mb.callRet("__tsfg_rt_packed_arr_get", mb.sysvPairTy,
                               {engArg, targetPtr, idx32, mb.cI32(static_cast<int32_t>(pk))});
        emitCheckTrapOnly();
        return mb.unpackSysvTsfgVal(pair);
      }
      const char *getSym = isSp ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
      if (mb.useSret) {
        mb.callVoid(getSym, {tmpValBuf, engArg, targetPtr, idx32});
        emitCheckTrapOnly();
        return mb.loadTsfgVal(tmpValBuf);
      }
      auto pair = mb.callRet(getSym, mb.sysvPairTy, {engArg, targetPtr, idx32});
      emitCheckTrapOnly();
      return mb.unpackSysvTsfgVal(pair);
    });
  }

  if (e->kind == "elem_set") {
    if (e->receiver && isScratchSpanType(stripNullish(e->receiver->type))) {
      return lowerScratchElemSet(*this, e);
    }
    const HirExpr *idxExpr = !e->args.empty() ? e->args[0].get() : e->left.get();
    const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
    if ((e->op.empty() || e->op == "=") && e->receiver && e->receiver->kind == "local") {
      if (const auto *sv = lookupSmallVec(e->receiver->name)) {
        BoxedVal idxV = lowerExpr(idxExpr);
        if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        LocalSlot idxSlot = rootVal(idxV, idxExpr ? idxExpr->type : "i32");
        BoxedVal rv = emitObjCloneIfValue(lowerExpr(rhsNode), e->type, rhsNode);
        if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        mlir::Value idx32 = mb.payToI32(loadSlot(idxSlot).pay);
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
        setCurrentDebugLoc(e->span);
        emitSetTrap(RT_TRAP_BOUNDS);
        mb.b.setInsertionPointToStart(okB);
        auto ep = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, sv->inlineBufPtr,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{idx32});
        mb.storeTsfgVal(ep, rv);
        mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
        mb.b.setInsertionPointToStart(heapB);
        setCurrentDebugLoc(e->span);
        emitArraySetSlot(sv->spillSlot, idx32, rv);
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
        mb.b.setInsertionPointToStart(mergeB);
        return rv;
      }
    }
    int64_t elidedOff = 0;
    if (const auto *elided = findElidedViewAccess(e->receiver.get(), idxExpr, elidedOff)) {
      auto evalElidedIdx = [&]() -> mlir::Value {
        return (elidedOff < 0) ? mb.payToI32(lowerExpr(idxExpr).pay)
                               : emitElidedIndexI32(*elided, elidedOff);
      };
      if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
        mlir::Value idx32 = evalElidedIdx();
        if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        BoxedVal oldV = emitElidedSpanGet(*elided, idx32, e->type);
        auto resSlot = allocLocalSlot(e->type);
        storeSlot(resSlot, oldV);
        auto needRhs = logicalAssignNeedsRhsI1(e->op, oldV);
        auto *rhsB = createBlock();
        auto *doneB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), needRhs, rhsB, doneB);
        mb.b.setInsertionPointToStart(rhsB);
        BoxedVal rhs = emitObjCloneIfValue(lowerExpr(rhsNode), e->type, rhsNode);
        if (!isTerminated()) {
          storeSlot(resSlot, rhs);
          emitElidedSpanSet(*elided, idx32, rhs, e->type);
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
        }
        mb.b.setInsertionPointToStart(doneB);
        return loadSlot(resSlot);
      }
      mlir::Value idx32 = evalElidedIdx();
      if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      BoxedVal rv;
      if (!e->op.empty() && e->op != "=") {
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        BoxedVal oldV = emitElidedSpanGet(*elided, idx32, e->type);
        LocalSlot oldSlot = rootVal(oldV, e->type);
        BoxedVal rhs = lowerExpr(rhsNode);
        rv = emitBinary(binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, loadSlot(oldSlot), rhs);
      } else {
        rv = emitObjCloneIfValue(lowerExpr(rhsNode), e->type, rhsNode);
      }
      if (!isTerminated()) {
        emitElidedSpanSet(*elided, idx32, rv, e->type);
      }
      return rv;
    }
    BoxedVal recv = lowerExpr(e->receiver.get());
    LocalSlot recvSlot;
    recvSlot = rootVal(recv);
    BoxedVal idx = lowerExpr(idxExpr);
    LocalSlot idxSlot;
    idxSlot = rootVal(idx, idxExpr ? idxExpr->type : "i32");
    std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
    bool isSp = isSpanType(recvBaseTy);
    uint32_t pk = (!isSp && !isUnionType(recvBaseTy) && isArrayType(recvBaseTy))
                      ? arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(recvBaseTy), mb.prog)
                      : 0u;
    const bool useFastPacked = mb.useLinuxX64FastIntrinsics() && pk >= 1u;
    auto emitArrOrSpanRead = [&](mlir::Value ptr, mlir::Value i32v) -> BoxedVal {
      if (useFastPacked) {
        auto pair = mb.callRet("__tsfg_rt_packed_arr_get", mb.sysvPairTy,
                               {engArg, ptr, i32v, mb.cI32(static_cast<int32_t>(pk))});
        emitCheckTrapOnly();
        return mb.unpackSysvTsfgVal(pair);
      }
      const char *getSym = isSp ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
      if (mb.useSret) {
        mb.callVoid(getSym, {tmpValBuf, engArg, ptr, i32v});
        emitCheckTrapOnly();
        return mb.loadTsfgVal(tmpValBuf);
      }
      auto pair = mb.callRet(getSym, mb.sysvPairTy, {engArg, ptr, i32v});
      emitCheckTrapOnly();
      return mb.unpackSysvTsfgVal(pair);
    };
    auto emitArrOrSpanWrite = [&](mlir::Value ptr, mlir::Value i32v, BoxedVal wv) {
      if (useFastPacked) {
        auto [lo, hi] = mb.packSysvTsfgVal(wv);
        mb.callVoid("__tsfg_rt_packed_arr_set",
                    {engArg, ptr, i32v, mb.cI32(static_cast<int32_t>(pk)), lo, hi});
        emitCheckTrapOnly();
        return;
      }
      const char *setSym = isSp ? "tsfg_rt_span_set" : "tsfg_rt_array_set";
      if (mb.useSret) {
        mb.storeTsfgVal(tmpValBuf, wv);
        mb.callVoid(setSym, {engArg, ptr, i32v, tmpValBuf});
      } else {
        auto [lo, hi] = mb.packSysvTsfgVal(wv);
        mb.callVoid(setSym, {engArg, ptr, i32v, lo, hi});
      }
      emitCheckTrapOnly();
    };

    BoxedVal rv;
    if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
      recv = loadSlot(recvSlot);
      idx = loadSlot(idxSlot);
      BoxedVal oldV = emitArrOrSpanRead(mb.payToPtr(recv.pay), mb.payToI32(idx.pay));
      auto resSlot = allocLocalSlot(e->type);
      storeSlot(resSlot, oldV);
      auto needRhs = logicalAssignNeedsRhsI1(e->op, oldV);
      auto *rhsB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), needRhs, rhsB, doneB);
      mb.b.setInsertionPointToStart(rhsB);
      BoxedVal rhs = emitObjCloneIfValue(lowerExpr(rhsNode), e->type, rhsNode);
      if (!isTerminated()) {
        storeSlot(resSlot, rhs);
        recv = loadSlot(recvSlot);
        idx = loadSlot(idxSlot);
        emitArrOrSpanWrite(mb.payToPtr(recv.pay), mb.payToI32(idx.pay), rhs);
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      }
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (!e->op.empty() && e->op != "=") {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      recv = loadSlot(recvSlot);
      idx = loadSlot(idxSlot);
      BoxedVal oldV = emitArrOrSpanRead(mb.payToPtr(recv.pay), mb.payToI32(idx.pay));
      LocalSlot oldSlot = rootVal(oldV, e->type);
      BoxedVal rhs = lowerExpr(rhsNode);
      oldV = loadSlot(oldSlot);
      rv = emitBinary(binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, oldV, rhs);
    } else {
      rv = emitObjCloneIfValue(lowerExpr(rhsNode), e->type, rhsNode);
    }
    recv = loadSlot(recvSlot);
    idx = loadSlot(idxSlot);
    emitArrOrSpanWrite(mb.payToPtr(recv.pay), mb.payToI32(idx.pay), rv);
    return rv;
  }

  if (e->kind == "array_lit" || e->kind == "tuple_lit") {
    llvm::StringRef hintTy = pendingArrayLitTargetType;
    pendingArrayLitTargetType = "";
    llvm::StringRef allocArrTy = e->type;
    if (e->kind == "array_lit") {
      uint32_t ownKind = (!isUnionType(allocArrTy) && isArrayType(allocArrTy))
                             ? arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(allocArrTy), mb.prog)
                             : 0u;
      if (ownKind == 0u && !hintTy.empty() && !isUnionType(hintTy) && isArrayType(hintTy)) {
        uint32_t hintKind = arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(hintTy), mb.prog);
        bool compat = false;
        if (hintKind >= 1u && e->args.empty()) {
          compat = true;
        } else if (hintKind == kPackedRefArrayKind) {
          compat = true;
          for (const auto &a : e->args) {
            if (!a || a->kind == "spread") { compat = false; break; }
            bool isNullEl = (a->kind == "null_lit" || a->kind == "null" || a->type == "null");
            bool isClassEl = !isNullEl && !isDynamicTypeAot(a->type) && isPackedRefElemTypeAot(a->type, mb.prog);
            if (!isNullEl && !isClassEl) { compat = false; break; }
          }
        }
        if (compat) allocArrTy = hintTy;
      }
    }
    auto arrSlot = rootVal(e->kind == "array_lit" ? emitAllocEmptyArrayForType(allocArrTy) : emitAllocEmptyArray(), allocArrTy.str());
    for (const auto &a : e->args) {
      if (a && a->kind == "spread") {
        BoxedVal src = lowerExpr(a->left.get());
        auto srcSlot = rootVal(src, a->left ? a->left->type : "");
        emitArrayCopyIntoSlot(arrSlot, srcSlot, a->left ? llvm::StringRef(a->left->type) : llvm::StringRef(""));
      } else {
        BoxedVal ev = lowerExpr(a.get());
        emitArrayPushSlot(arrSlot, ev);
      }
    }
    return loadSlot(arrSlot);
  }

  if (e->kind == "object_lit") {
    return lowerObjectLitExpr(e);
  }

  if (e->kind == "new") {
    return lowerNewExpr(e);
  }

  if (e->kind == "call" || e->kind == "super_ctor" || e->kind == "super_method") {
    if (e->kind == "call" && e->target == "builtin:assertNever") {
      return lowerBuiltinAssertNever();
    }
    auto fit = mb.fnIdxById.find(e->target);
    if (fit == mb.fnIdxById.end()) {
      if (e->kind == "call" && llvm::StringRef(e->target).starts_with("extern:")) {
        llvm::StringRef t(e->target);
        std::string hostName = t.starts_with("extern:__tsfg_p4_") ? t.drop_front(7).str() : e->name;
        if (hostName.empty()) {
          size_t colon = t.rfind(':');
          if (colon != llvm::StringRef::npos && colon + 1 < t.size()) {
            hostName = t.drop_front(colon + 1).str();
          }
        }
        if (hostName.empty()) {
          mb.error = "[unified-mlir-call] empty extern host function name in target: " + e->target;
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        std::vector<LocalSlot> argSlots;
        argSlots.reserve(e->args.size());
        for (const auto &a : e->args) {
          BoxedVal av = lowerExpr(a.get());
          if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
          argSlots.push_back(rootVal(emitObjCloneIfValue(av, a ? a->type : "", a.get())));
        }
        uint32_t argc = static_cast<uint32_t>(argSlots.size());
        mlir::Value argsPtr = mb.cNullPtr();
        if (argc > 0) {
          mlir::Value aaBuf = getOrAllocArgArrayBuf();
          if (aaBuf) {
            argsPtr = aaBuf;
            for (uint32_t i = 0; i < argc && i < argBufCapacity; ++i) {
              auto elemPtr = mlir::LLVM::GEPOp::create(
                  mb.b, loc(), mb.ptrTy, mb.tsfgValTy, aaBuf,
                  llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
              mb.storeTsfgVal(elemPtr, loadSlot(argSlots[i]));
            }
          }
        }
        emitSafepoint();
        auto [nameSym, nameLen] = mb.internUtf8Global(hostName);
        mlir::Value namePtr = (nameLen > 0)
                                  ? mlir::LLVM::AddressOfOp::create(mb.b, loc(), mb.ptrTy, nameSym).getResult()
                                  : mb.cNullPtr();
        mb.storeTsfgVal(tmpValBuf, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
        mb.callRet("tsfg_rt_call_host_fn", mb.i32Ty,
                   {engArg, namePtr, mb.cUsize(nameLen), argsPtr, mb.cI32(argc), tmpValBuf});
        emitCheckTrapOrExc();
        return mb.loadTsfgVal(tmpValBuf);
      }
      mb.error = "[unified-mlir-call] unresolved call target: " + e->target;
      return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    }
    std::vector<BoxedVal> cargs;
    {
      struct EvalArg { bool rooted; LocalSlot slot; BoxedVal val; };
      std::vector<EvalArg> evals;
      evals.reserve(e->args.size() + 1);
      if (e->kind == "super_method" && e->receiver) {
        std::string rTy = e->receiver->type;
        BoxedVal rv0 = lowerExpr(e->receiver.get());
        if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        evals.push_back({true, rootVal(rv0, rTy), {}});
      }
      const llvm::StringRef targetRef(e->target);
      const bool isP4Method = targetRef.starts_with("p4:m_");
      const bool isP4BsBin = isP4Method && (targetRef.ends_with("_union_with") ||
                                            targetRef.ends_with("_intersect_with") ||
                                            targetRef.ends_with("_difference_with"));
      for (size_t ai = 0; ai < e->args.size(); ++ai) {
        const auto &a = e->args[ai];
        std::string aTy = a ? a->type : "";
        const bool skipP4Clone = (isP4Method && ai == 0) || (isP4BsBin && ai == 1);
        BoxedVal av = skipP4Clone ? lowerExpr(a.get()) : emitObjCloneIfValue(lowerExpr(a.get()), aTy, a.get());
        if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        bool laterMayGc = false;
        for (size_t aj = ai + 1; aj < e->args.size(); ++aj) {
          const auto &na = e->args[aj];
          const bool skipNaClone = isP4BsBin && aj == 1;
          if (na && ((!skipNaClone && valueTypeNeedsDefensiveClone(na->type, na.get(), mb.prog)) || !exprCannotTriggerGc(na.get()))) {
            laterMayGc = true;
            break;
          }
        }
        const bool isNullLit = a && (a->kind == "null" || a->kind == "undef");
        if (laterMayGc && !isNullLit && mayHoldGcPtrTypeAot(aTy)) {
          evals.push_back({true, rootVal(av, aTy), {}});
        } else {
          evals.push_back({false, {}, av});
        }
      }
      cargs.reserve(evals.size());
      for (const auto &ea : evals) cargs.push_back(ea.rooted ? loadSlot(ea.slot) : ea.val);
    }
    mlir::Value resolvedEnv = (e->kind == "call") ? resolveEnvForCallee(fit->second) : nullptr;
    setCurrentDebugLoc(e->span);
    return emitCallToFunction(fit->second, e->target, resolvedEnv, cargs, true);
  }

  if (e->kind == "method_call") {
    BoxedVal rawRecv = lowerExpr(e->receiver.get());
    std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
    return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal recv) -> BoxedVal {
      std::vector<BoxedVal> cargs;
      {
        struct EvalArg { bool rooted; LocalSlot slot; BoxedVal val; };
        std::vector<EvalArg> evals;
        evals.reserve(e->args.size() + 1);
        std::string rTy = e->receiver ? e->receiver->type : "";
        if (!e->args.empty()) {
          bool anyArgMayGc = false;
          for (const auto &a : e->args) {
            if (a && (valueTypeNeedsDefensiveClone(a->type, a.get(), mb.prog) || !exprCannotTriggerGc(a.get()))) {
              anyArgMayGc = true;
              break;
            }
          }
          if (anyArgMayGc && mayHoldGcPtrTypeAot(rTy)) {
            evals.push_back({true, rootVal(recv, rTy), {}});
          } else {
            evals.push_back({false, {}, recv});
          }
          for (size_t ai = 0; ai < e->args.size(); ++ai) {
            const auto &a = e->args[ai];
            std::string aTy = a ? a->type : "";
            BoxedVal av = emitObjCloneIfValue(lowerExpr(a.get()), aTy, a.get());
            if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
            bool laterMayGc = false;
            for (size_t aj = ai + 1; aj < e->args.size(); ++aj) {
              const auto &na = e->args[aj];
              if (na && (valueTypeNeedsDefensiveClone(na->type, na.get(), mb.prog) || !exprCannotTriggerGc(na.get()))) {
                laterMayGc = true;
                break;
              }
            }
            const bool isNullLit = a && (a->kind == "null" || a->kind == "undef");
            if (laterMayGc && !isNullLit && mayHoldGcPtrTypeAot(aTy)) {
              evals.push_back({true, rootVal(av, aTy), {}});
            } else {
              evals.push_back({false, {}, av});
            }
          }
          cargs.reserve(evals.size());
          for (const auto &ea : evals) cargs.push_back(ea.rooted ? loadSlot(ea.slot) : ea.val);
          recv = cargs[0];
        } else {
          cargs.push_back(recv);
        }
      }
      setCurrentDebugLoc(e->span);

      // Closed-World Class Hierarchy Analysis (CHA):
      // 1. Narrow `ownerType` to `recvBaseTy` when `recvBaseTy` is a concrete class descendant of `e->ownerType`.
      std::string chaRootType = e->ownerType;
      if (!recvBaseTy.empty() && !isUnionType(recvBaseTy) && recvBaseTy != chaRootType) {
        if (const auto *rtd = mb.prog.findType(recvBaseTy); rtd && rtd->kind == "class") {
          for (const HirTypeDecl *p = rtd; p != nullptr;
               p = p->baseClass.empty() ? nullptr : mb.prog.findType(p->baseClass)) {
            if (p->id == chaRootType) {
              chaRootType = recvBaseTy;
              break;
            }
          }
        }
      }

      struct ChaOverride {
        int64_t typeId;
        uint32_t fnIdx;
        const HirTypeDecl *typeDecl;
      };
      std::vector<ChaOverride> overrides;
      bool anyInstantiatedDesc = false;
      if (!chaRootType.empty() && e->vtableSlot >= 0) {
        std::vector<const HirTypeDecl *> desc;
        mb.collectAllDescendants(chaRootType, desc);
        // Also include implementing classes if `chaRootType` is an interface!
        if (const auto *rootTd = mb.prog.findType(chaRootType); rootTd && rootTd->kind == "interface") {
          for (const auto &implId : rootTd->implementingClasses) {
            mb.collectAllDescendants(implId, desc);
          }
        }
        if (!mb.instantiatedTypeIds.empty()) {
          for (const auto *d : desc) {
            if (d && d->kind != "interface" && mb.instantiatedTypeIds.count(d->numericTypeId)) {
              anyInstantiatedDesc = true;
              break;
            }
          }
        }
        std::set<int64_t> seenTypeIds;
        for (const auto *d : desc) {
          if (!d || d->kind == "interface") continue;
          if (anyInstantiatedDesc && !mb.instantiatedTypeIds.count(d->numericTypeId)) continue;
          if (!seenTypeIds.insert(d->numericTypeId).second) continue;
          // Resolve the effective method implementation on `d` (walking up `baseClass` if inherited).
          for (const HirTypeDecl *cur = d; cur != nullptr;
               cur = cur->baseClass.empty() ? nullptr : mb.prog.findType(cur->baseClass)) {
            bool foundSlot = false;
            for (const auto &m : cur->methods) {
              if (m.vtableSlot == e->vtableSlot && m.kind == "method") {
                auto fit = mb.fnIdxById.find(m.functionId);
                if (fit != mb.fnIdxById.end()) {
                  overrides.push_back({d->numericTypeId, fit->second, d});
                }
                foundSlot = true;
                break;
              }
            }
            if (foundSlot) break;
          }
        }
      }

      auto isTrivialEmptyVoidMethod = [&](uint32_t fnIdx) -> bool {
        if (mb.opts.aotProfile != AotProfile::ReleaseLto || mb.opts.useHotCalls) return false;
        if (fnIdx >= mb.prog.functions.size()) return false;
        if (!mb.shouldEmitFn(fnIdx) || mb.isVmTierFn(fnIdx) || mb.hasPatchRedirectSlot(fnIdx)) return false;
        if (mb.fnExpectsEnvParam(fnIdx)) return false;
        const auto &hf = mb.prog.functions[fnIdx];
        if (hf.kind != "method" || hf.needsEnv || hf.ecsSystem.has_value() || hf.gpuKernel.has_value()) {
          return false;
        }
        return hf.body.empty() &&
               (hf.returnType.empty() || hf.returnType == "void" || hf.returnType == "undefined");
      };

      // 2. If all concrete descendants in the hierarchy resolve to ONE unique `fnIdx`
      //    (either leaf class, un-overridden base method, or single implementing class of an interface),
      //    or all are trivial empty void methods under closed-world `release-lto`,
      //    devirtualize directly (`emitCallToFunction` preserves `FunctionCell` under `dev-hotreload`
      //    and `PatchRedirectTable` under `release-patchable`!).
      if (!overrides.empty()) {
        uint32_t commonFnIdx = overrides[0].fnIdx;
        bool allSameFn = true;
        bool allEmptyVoid = isTrivialEmptyVoidMethod(commonFnIdx);
        for (size_t i = 1; i < overrides.size(); ++i) {
          if (overrides[i].fnIdx != commonFnIdx) allSameFn = false;
          if (allEmptyVoid && !isTrivialEmptyVoidMethod(overrides[i].fnIdx)) allEmptyVoid = false;
        }
        if (allEmptyVoid) {
          emitFuelCheck(1);
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        if (allSameFn) {
          return emitCallToFunction(commonFnIdx, mb.prog.functions[commonFnIdx].id, nullptr, cargs, true);
        }
      }

      if (overrides.size() > 1) {
        const bool closedWorldLto =
            anyInstantiatedDesc && mb.opts.aotProfile == AotProfile::ReleaseLto && !mb.opts.useHotCalls;
        bool allOverridesC8 = mb.isCompact8Type(chaRootType);
        bool allOverridesC16 = !allOverridesC8 && mb.isCompact16Type(chaRootType);
        if (!allOverridesC8 && closedWorldLto && !mb.compact8EligibleTypes.empty()) {
          bool okC8 = true;
          for (const auto &ov : overrides) {
            if (!ov.typeDecl || !mb.isCompact8Type(ov.typeDecl->id)) { okC8 = false; break; }
          }
          allOverridesC8 = okC8;
        }
        if (!allOverridesC8 && !allOverridesC16 && closedWorldLto && !mb.compact16EligibleTypes.empty()) {
          bool okC16 = true;
          for (const auto &ov : overrides) {
            if (!ov.typeDecl || !mb.isCompact16Type(ov.typeDecl->id)) { okC16 = false; break; }
          }
          allOverridesC16 = okC16;
        }
        const bool recvKnownNonNull = (e->receiver && e->receiver->kind == "this");

        // Group concrete descendant type IDs that share the same resolved target fnIdx
        // (and merge trivial empty void methods under closed-world `release-lto`).
        struct ChaTargetGroup {
          uint32_t fnIdx = 0;
          bool emptyVoid = false;
          llvm::SmallVector<int32_t, 4> typeIds;
          mlir::Block *blk = nullptr;
        };
        llvm::SmallVector<ChaTargetGroup, 8> groups;
        for (const auto &ov : overrides) {
          const bool ovEmptyVoid = isTrivialEmptyVoidMethod(ov.fnIdx);
          bool appended = false;
          for (auto &g : groups) {
            if ((ovEmptyVoid && g.emptyVoid) || (!ovEmptyVoid && !g.emptyVoid && g.fnIdx == ov.fnIdx)) {
              g.typeIds.push_back(static_cast<int32_t>(ov.typeId));
              appended = true;
              break;
            }
          }
          if (!appended) {
            ChaTargetGroup ng;
            ng.fnIdx = ov.fnIdx;
            ng.emptyVoid = ovEmptyVoid;
            ng.typeIds.push_back(static_cast<int32_t>(ov.typeId));
            ng.blk = createBlock();
            groups.push_back(std::move(ng));
          }
        }
        for (auto &g : groups) {
          std::sort(g.typeIds.begin(), g.typeIds.end());
        }
        std::sort(groups.begin(), groups.end(), [](const ChaTargetGroup &a, const ChaTargetGroup &b) {
          if (a.emptyVoid != b.emptyVoid) return !a.emptyVoid;
          if (a.typeIds.size() != b.typeIds.size()) return a.typeIds.size() < b.typeIds.size();
          return a.typeIds[0] < b.typeIds[0];
        });

        auto *doneB = createBlock();
        doneB->addArgument(mb.i16Ty, loc());
        doneB->addArgument(mb.i64Ty, loc());

        mlir::Value recvPtr = mb.payToPtr(recv.pay);
        mlir::Block *loadTidB = mb.b.getInsertionBlock();
        mlir::Block *nullB = nullptr;
        if (closedWorldLto && !recvKnownNonNull) {
          auto nonNull = mlir::arith::CmpIOp::create(
              mb.b, loc(), mlir::arith::CmpIPredicate::ne, recv.pay, mb.cI64(0));
          loadTidB = createBlock();
          nullB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), nonNull, loadTidB, nullB);
          mb.b.setInsertionPointToStart(nullB);
          // Match dev-hotreload/release-patchable/release null-receiver dispatch (`tid32 == 0` -> `groups.back().blk`)
          mlir::cf::BranchOp::create(mb.b, loc(), groups.back().blk);
          mb.b.setInsertionPointToStart(loadTidB);
        }

        // Load `type_id` directly for proven homogeneous CompactObj8/CompactObj16 hierarchies
        // so EarlyCSE/GVN/JumpThreading see the load before post-SROA inlining & fast-path expansion.
        // Tag with byte-offset TBAA (`tsfg_c8_mem:c8_hdr` / `tsfg_c16_mem:c16_hdr`, constant=false,
        // NO `!invariant.load`) so `type_id` stays disjoint from payload fields while remaining safe
        // across Perceus dead-slot reuse (which rewrites the header after last use).
        auto makeChaHdrTbaa = [&](bool isC8) -> mlir::ArrayAttr {
          auto root = mlir::LLVM::TBAARootAttr::get(
              &mb.ctx, mlir::StringAttr::get(&mb.ctx, isC8 ? "tsfg_c8_mem" : "tsfg_c16_mem"));
          auto member = mlir::LLVM::TBAAMemberAttr::get(root, 0);
          auto td = mlir::LLVM::TBAATypeDescriptorAttr::get(
              &mb.ctx, isC8 ? "c8_hdr" : "c16_hdr", {member});
          auto tag = mlir::LLVM::TBAATagAttr::get(td, td, 0);
          return mlir::ArrayAttr::get(&mb.ctx, {tag});
        };
        mlir::Value tid32;
        if (allOverridesC8) {
          const auto hdrTbaa = makeChaHdrTbaa(true);
          mlir::Value tid16;
          if (closedWorldLto || recvKnownNonNull) {
            auto ld = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i16Ty, recvPtr, /*alignment=*/8);
            ld.setTbaaAttr(hdrTbaa);
            tid16 = ld;
          } else {
            auto nonNull = mlir::arith::CmpIOp::create(
                mb.b, loc(), mlir::arith::CmpIPredicate::ne, recv.pay, mb.cI64(0));
            auto *okLoadB = createBlock();
            auto *zeroTidB = createBlock();
            auto *mergeTidB = createBlock();
            mergeTidB->addArgument(mb.i16Ty, loc());
            mlir::cf::CondBranchOp::create(mb.b, loc(), nonNull, okLoadB, zeroTidB);
            mb.b.setInsertionPointToStart(okLoadB);
            auto lv = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i16Ty, recvPtr, /*alignment=*/8);
            lv.setTbaaAttr(hdrTbaa);
            mlir::cf::BranchOp::create(mb.b, loc(), mergeTidB, mlir::ValueRange{lv});
            mb.b.setInsertionPointToStart(zeroTidB);
            mlir::cf::BranchOp::create(mb.b, loc(), mergeTidB, mlir::ValueRange{mb.cI16(0)});
            mb.b.setInsertionPointToStart(mergeTidB);
            tid16 = mergeTidB->getArgument(0);
          }
          tid32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i32Ty, tid16);
        } else if (allOverridesC16) {
          const auto hdrTbaa = makeChaHdrTbaa(false);
          auto loadC16 = [&]() -> mlir::Value {
            auto tidPtr = mlir::LLVM::GEPOp::create(
                mb.b, loc(), mb.ptrTy, mb.i8Ty, recvPtr,
                llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(8)});
            auto ld = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, tidPtr, /*alignment=*/4);
            ld.setTbaaAttr(hdrTbaa);
            return ld;
          };
          if (closedWorldLto || recvKnownNonNull) {
            tid32 = loadC16();
          } else {
            auto nonNull = mlir::arith::CmpIOp::create(
                mb.b, loc(), mlir::arith::CmpIPredicate::ne, recv.pay, mb.cI64(0));
            auto *okLoadB = createBlock();
            auto *zeroTidB = createBlock();
            auto *mergeTidB = createBlock();
            mergeTidB->addArgument(mb.i32Ty, loc());
            mlir::cf::CondBranchOp::create(mb.b, loc(), nonNull, okLoadB, zeroTidB);
            mb.b.setInsertionPointToStart(okLoadB);
            auto lv = loadC16();
            mlir::cf::BranchOp::create(mb.b, loc(), mergeTidB, mlir::ValueRange{lv});
            mb.b.setInsertionPointToStart(zeroTidB);
            mlir::cf::BranchOp::create(mb.b, loc(), mergeTidB, mlir::ValueRange{mb.cI32(0)});
            mb.b.setInsertionPointToStart(mergeTidB);
            tid32 = mergeTidB->getArgument(0);
          }
        } else {
          auto tid64 = mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {recvPtr});
          tid32 = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i32Ty, tid64);
        }
        auto *dispB = mb.b.getInsertionBlock();

        for (auto &g : groups) {
          mb.b.setInsertionPointToStart(g.blk);
          BoxedVal rv{mb.cI16(TAG_UNDEF), mb.cI64(0)};
          if (g.emptyVoid) {
            emitFuelCheck(1);
          } else {
            rv = emitCallToFunction(g.fnIdx, mb.prog.functions[g.fnIdx].id, nullptr, cargs, true);
          }
          if (!isTerminated()) {
            mlir::cf::BranchOp::create(mb.b, loc(), doneB, mlir::ValueRange{rv.tag, rv.pay});
          }
        }

        mb.b.setInsertionPointToEnd(dispB);
        if (groups.size() == 2 && groups[0].typeIds.size() == 1) {
          auto isMatch = mlir::arith::CmpIOp::create(
              mb.b, loc(), mlir::arith::CmpIPredicate::eq, tid32, mb.cI32(groups[0].typeIds[0]));
          mlir::cf::CondBranchOp::create(mb.b, loc(), isMatch, groups[0].blk, groups[1].blk);
        } else if (groups.size() == 2 && closedWorldLto &&
                   groups[0].typeIds.back() < groups[1].typeIds.front()) {
          auto isFirst = mlir::arith::CmpIOp::create(
              mb.b, loc(), mlir::arith::CmpIPredicate::ult, tid32, mb.cI32(groups[1].typeIds.front()));
          mlir::cf::CondBranchOp::create(mb.b, loc(), isFirst, groups[0].blk, groups[1].blk);
        } else if (groups.size() == 2 && closedWorldLto &&
                   groups[1].typeIds.back() < groups[0].typeIds.front()) {
          auto isSecond = mlir::arith::CmpIOp::create(
              mb.b, loc(), mlir::arith::CmpIPredicate::ult, tid32, mb.cI32(groups[0].typeIds.front()));
          mlir::cf::CondBranchOp::create(mb.b, loc(), isSecond, groups[1].blk, groups[0].blk);
        } else if (closedWorldLto && groups.size() >= 3 && groups.size() <= 4) {
          llvm::SmallVector<const ChaTargetGroup *, 4> sortedGroups;
          for (const auto &g : groups) sortedGroups.push_back(&g);
          std::sort(sortedGroups.begin(), sortedGroups.end(),
                    [](const ChaTargetGroup *a, const ChaTargetGroup *b) {
                      return a->typeIds.front() < b->typeIds.front();
                    });
          bool strictlyPartitioned = true;
          for (size_t i = 0; i + 1 < sortedGroups.size(); ++i) {
            if (sortedGroups[i]->typeIds.back() >= sortedGroups[i + 1]->typeIds.front()) {
              strictlyPartitioned = false;
              break;
            }
          }
          if (strictlyPartitioned) {
            auto emitSubTree = [&](auto &&self, size_t lo, size_t hi) -> void {
              const size_t mid = (lo + hi + 1) / 2;
              auto *leftBlk = (mid - lo == 1) ? sortedGroups[lo]->blk : createBlock();
              auto *rightBlk = (hi - mid == 1) ? sortedGroups[mid]->blk : createBlock();
              auto isLeft = mlir::arith::CmpIOp::create(
                  mb.b, loc(), mlir::arith::CmpIPredicate::ult, tid32,
                  mb.cI32(sortedGroups[mid]->typeIds.front()));
              mlir::cf::CondBranchOp::create(mb.b, loc(), isLeft, leftBlk, rightBlk);
              if (mid - lo > 1) {
                mb.b.setInsertionPointToStart(leftBlk);
                self(self, lo, mid);
              }
              if (hi - mid > 1) {
                mb.b.setInsertionPointToStart(rightBlk);
                self(self, mid, hi);
              }
            };
            emitSubTree(emitSubTree, 0, sortedGroups.size());
          } else {
            auto *unreachB = createBlock();
            mb.b.setInsertionPointToStart(unreachB);
            mlir::LLVM::UnreachableOp::create(mb.b, loc());
            mb.b.setInsertionPointToEnd(dispB);
            llvm::SmallVector<int32_t, 16> caseVals;
            llvm::SmallVector<mlir::Block *, 16> caseBlks;
            llvm::SmallVector<mlir::ValueRange, 16> caseOps;
            for (const auto &g : groups) {
              for (int32_t tidVal : g.typeIds) {
                caseVals.push_back(tidVal);
                caseBlks.push_back(g.blk);
                caseOps.push_back(mlir::ValueRange{});
              }
            }
            mlir::cf::SwitchOp::create(mb.b, loc(), tid32, unreachB, mlir::ValueRange{},
                                       caseVals, caseBlks, caseOps);
          }
        } else if (closedWorldLto && groups.size() >= 2) {
          auto *unreachB = createBlock();
          mb.b.setInsertionPointToStart(unreachB);
          mlir::LLVM::UnreachableOp::create(mb.b, loc());
          mb.b.setInsertionPointToEnd(dispB);
          llvm::SmallVector<int32_t, 16> caseVals;
          llvm::SmallVector<mlir::Block *, 16> caseBlks;
          llvm::SmallVector<mlir::ValueRange, 16> caseOps;
          for (const auto &g : groups) {
            for (int32_t tidVal : g.typeIds) {
              caseVals.push_back(tidVal);
              caseBlks.push_back(g.blk);
              caseOps.push_back(mlir::ValueRange{});
            }
          }
          mlir::cf::SwitchOp::create(mb.b, loc(), tid32, unreachB, mlir::ValueRange{},
                                     caseVals, caseBlks, caseOps);
        } else {
          llvm::SmallVector<int32_t, 16> caseVals;
          llvm::SmallVector<mlir::Block *, 16> caseBlks;
          llvm::SmallVector<mlir::ValueRange, 16> caseOps;
          for (size_t gi = 0; gi + 1 < groups.size(); ++gi) {
            for (int32_t tidVal : groups[gi].typeIds) {
              caseVals.push_back(tidVal);
              caseBlks.push_back(groups[gi].blk);
              caseOps.push_back(mlir::ValueRange{});
            }
          }
          mlir::cf::SwitchOp::create(mb.b, loc(), tid32, groups.back().blk, mlir::ValueRange{},
                                     caseVals, caseBlks, caseOps);
        }

        mb.b.setInsertionPointToStart(doneB);
        if (doneB->hasNoPredecessors()) {
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        return {doneB->getArgument(0), doneB->getArgument(1)};
      }
      auto fit = mb.fnIdxById.find(e->target);
      if (fit == mb.fnIdxById.end()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      return emitCallToFunction(fit->second, e->target, nullptr, cargs, true);
    });
  }

  if (e->kind == "call_indirect" || e->kind == "opt_call") {
    BoxedVal rawCl = lowerExpr(e->receiver ? e->receiver.get() : e->left.get());
    bool isOpt = (e->kind == "opt_call" || e->optional);
    return withOptionalRecv(rawCl, isOpt, e->type, [&](BoxedVal clVal) -> BoxedVal {
      auto clSlot = rootVal(clVal);
      std::vector<LocalSlot> argSlots;
      for (const auto &a : e->args) argSlots.push_back(rootVal(lowerExpr(a.get())));
      clVal = loadSlot(clSlot);
      setCurrentDebugLoc(e->span);
      const char *clGetScSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_get_scalar_gc112" : "tsfg_rt_obj_get_scalar";
      const char *clGetRefSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_get_ref_gc112" : "tsfg_rt_obj_get_ref";
      auto clPtr = mb.payToPtr(clVal.pay);
      auto fnId64 = mb.callRet(clGetScSym, mb.i64Ty, {clPtr, mb.cI32(0)});
      auto fnId32 = mb.payToI32(fnId64);
      auto rawEnvPtr = mb.callRet(clGetRefSym, mb.ptrTy, {clPtr, mb.cI32(0)});
      auto envPay = mb.ptrToPay(rawEnvPtr);
      mlir::Value ceBuf = getOrAllocCallEnvScratch();
      if (ceBuf) {
        auto envNN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, envPay, mb.cI64(0));
        auto envTag = mlir::arith::SelectOp::create(mb.b, loc(), envNN, mb.cI16(TAG_REF), mb.cI16(TAG_UNDEF));
        mb.storeTsfgVal(ceBuf, {envTag, envPay});
      }
      uint32_t argc = static_cast<uint32_t>(argSlots.size());
      mlir::Value argsPtr = mb.cNullPtr();
      if (argc > 0) {
        mlir::Value aaBuf = getOrAllocArgArrayBuf();
        if (aaBuf) {
          argsPtr = aaBuf;
          for (uint32_t i = 0; i < argc && i < argBufCapacity; ++i) {
            auto elemPtr = mlir::LLVM::GEPOp::create(
                mb.b, loc(), mb.ptrTy, mb.tsfgValTy, aaBuf,
                llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
            mb.storeTsfgVal(elemPtr, loadSlot(argSlots[i]));
          }
        }
      }
      emitSafepoint();
      auto envPtr = ceBuf ? mb.payToPtr(mb.loadTsfgVal(ceBuf).pay) : rawEnvPtr;
      mb.callRet("tsfg_rt_call_hot", mb.i32Ty, {engArg, fnId32, envPtr, argsPtr, mb.cI32(argc), tmpValBuf});
      emitCheckTrapOrExc();
      return mb.loadTsfgVal(tmpValBuf);
    });
  }

  if (e->kind == "non_null") {
    BoxedVal v = lowerExpr(e->left.get());
    setCurrentDebugLoc(e->span);
    auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_UNDEF));
    auto isN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_NULL));
    auto bad = mlir::arith::OrIOp::create(mb.b, loc(), isU, isN);
    auto *trapB = createBlock();
    auto *okB = createBlock();
    mlir::cf::CondBranchOp::create(mb.b, loc(), bad, trapB, okB);
    mb.b.setInsertionPointToStart(trapB);
    emitSetTrap(RT_TRAP_NARROW);
    mb.b.setInsertionPointToStart(okB);
    return v;
  }

  if (e->kind == "cast" || e->kind == "convert") return lowerCastConvertExpr(e);

  if (e->kind == "read_span" || e->kind == "mut_span") {
    BoxedVal arr = lowerExpr(e->receiver.get());
    LocalSlot arrSlot;
    arrSlot = rootVal(arr);
    BoxedVal st = lowerExpr(e->args.size() > 0 ? e->args[0].get() : nullptr);
    LocalSlot stSlot;
    stSlot = rootVal(st);
    BoxedVal ln = lowerExpr(e->args.size() > 1 ? e->args[1].get() : nullptr);
    {
      arr = loadSlot(arrSlot);
      st = loadSlot(stSlot);
    }
    auto bOp = TsfgBorrowBeginOp::create(mb.b, loc(), mlir::TypeRange{}, mlir::ValueRange{arr.pay});
    bOp->setAttr("mutable", mb.b.getBoolAttr(e->kind == "mut_span"));
    BoxedVal spVal;
    {
      auto st32 = mb.payToI32(st.pay);
      auto ln32 = mb.payToI32(ln.pay);
      auto stNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, st32, mb.cI32(0));
      auto lnNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ln32, mb.cI32(0));
      auto bad = mlir::arith::OrIOp::create(mb.b, loc(), stNeg, lnNeg);
      auto *trapB = createBlock();
      auto *okB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), bad, trapB, okB);
      mb.b.setInsertionPointToStart(trapB);
      emitSetTrap(RT_TRAP_BOUNDS);
      mb.b.setInsertionPointToStart(okB);
      auto freshArrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
      auto spObj = mb.callRet("tsfg_rt_alloc_span", mb.ptrTy,
                              {engArg, freshArrPtr, st32, ln32,
                               mb.cI32(e->kind == "mut_span" ? 1 : 0)});
      emitCheckTrapOrExc();
      spVal = {mb.cI16(TAG_SPAN), mb.ptrToPay(spObj)};
    }
    auto slot = allocLocalSlot(e->type);
    storeSlot(slot, spVal);
    spanScopes.back().push_back(slot);
    return spVal;
  }

  if (e->kind == "string_view") {
    const HirExpr *recvNode = e->receiver ? e->receiver.get() : e->left.get();
    if (e->op == "byte_length") {
      BoxedVal rawRecv = lowerExpr(recvNode);
      return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal rv) -> BoxedVal {
        auto isScratch = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, rv.tag, mb.cI16(TAG_SCRATCH_SPAN));
        auto *scrB = createBlock();
        auto *strB = createBlock();
        auto *joinB = createBlock();
        auto lenSlot = allocLocalSlot("u32");
        mlir::cf::CondBranchOp::create(mb.b, loc(), isScratch, scrB, strB);
        mb.b.setInsertionPointToStart(scrB);
        auto slen = mb.callRet("tsfg_rt_scratch_span_len_h", mb.i32Ty, {engArg, rv.pay});
        emitCheckTrapOnly();
        storeSlot(lenSlot, {mb.cI16(TAG_U32), mb.i32ToPay(slen)});
        mlir::cf::BranchOp::create(mb.b, loc(), joinB);
        mb.b.setInsertionPointToStart(strB);
        auto blen = mb.callRet("tsfg_rt_string_view_byte_len", mb.i32Ty, {engArg, mb.payToPtr(rv.pay)});
        emitCheckTrapOnly();
        storeSlot(lenSlot, {mb.cI16(TAG_U32), mb.i32ToPay(blen)});
        mlir::cf::BranchOp::create(mb.b, loc(), joinB);
        mb.b.setInsertionPointToStart(joinB);
        return loadSlot(lenSlot);
      });
    }
    if (e->op == "byte_at") {
      const HirExpr *idxNode = !e->args.empty() ? e->args[0].get() : nullptr;
      if (!e->optional) {
        int64_t elidedOff = 0;
        if (const auto *elided = findElidedViewAccess(recvNode, idxNode, elidedOff)) {
          mlir::Value idx32 = (elidedOff < 0)
                                  ? mb.payToI32(lowerExpr(idxNode).pay)
                                  : emitElidedIndexI32(*elided, elidedOff);
          if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
          return emitElidedSpanGet(*elided, idx32, "u8");
        }
      }
      BoxedVal rawRecv = lowerExpr(recvNode);
      const bool idxNoGc = exprCannotTriggerGc(idxNode);
      return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal rv) -> BoxedVal {
        LocalSlot recvSlot;
        if (!idxNoGc) recvSlot = rootVal(rv, "string");
        BoxedVal idx = lowerExpr(idxNode);
        if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        BoxedVal freshRecv = idxNoGc ? rv : loadSlot(recvSlot);
        setCurrentDebugLoc(e->span);
        auto isScratch = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, freshRecv.tag, mb.cI16(TAG_SCRATCH_SPAN));
        auto *scrB = createBlock();
        auto *strB = createBlock();
        auto *joinB = createBlock();
        auto outSlot = allocLocalSlot("u32");
        auto idx32 = mb.payToI32(idx.pay);
        mlir::cf::CondBranchOp::create(mb.b, loc(), isScratch, scrB, strB);
        mb.b.setInsertionPointToStart(scrB);
        auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, idx32, mb.cI32(0));
        auto *trapB = createBlock();
        auto *okB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), isNeg, trapB, okB);
        mb.b.setInsertionPointToStart(trapB);
        emitSetTrap(RT_TRAP_BOUNDS);
        mb.b.setInsertionPointToStart(okB);
        mb.callVoid("tsfg_rt_scratch_span_get_h", {engArg, freshRecv.pay, idx32, tmpValBuf});
        emitCheckTrapOnly();
        BoxedVal sbv = mb.loadTsfgVal(tmpValBuf);
        storeSlot(outSlot, {mb.cI16(TAG_U32), mb.i32ToPay(mb.payToI32(sbv.pay))});
        mlir::cf::BranchOp::create(mb.b, loc(), joinB);
        mb.b.setInsertionPointToStart(strB);
        auto bval = mb.callRet("tsfg_rt_string_view_byte_at", mb.i32Ty,
                               {engArg, mb.payToPtr(freshRecv.pay), idx32});
        emitCheckTrapOnly();
        storeSlot(outSlot, {mb.cI16(TAG_U32), mb.i32ToPay(bval)});
        mlir::cf::BranchOp::create(mb.b, loc(), joinB);
        mb.b.setInsertionPointToStart(joinB);
        return loadSlot(outSlot);
      });
    }
    if (e->op == "to_string") {
      BoxedVal src = lowerExpr(e->left ? e->left.get() : e->receiver.get());
      if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      auto isScratch = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, src.tag, mb.cI16(TAG_SCRATCH_SPAN));
      auto *scrB = createBlock();
      auto *joinB = createBlock();
      auto outSlot = allocLocalSlot("string");
      storeSlot(outSlot, src);
      mlir::cf::CondBranchOp::create(mb.b, loc(), isScratch, scrB, joinB);
      mb.b.setInsertionPointToStart(scrB);
      mb.declareExtern("tsfg_rt_scratch_span_bytes", mb.ptrTy, {mb.ptrTy, mb.i64Ty, mb.ptrTy});
      mb.declareExtern("tsfg_rt_alloc_string_utf8", mb.ptrTy, {mb.ptrTy, mb.ptrTy, mb.i32Ty});
      auto lenBuf = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
      auto bytesPtr = mb.callRet("tsfg_rt_scratch_span_bytes", mb.ptrTy, {engArg, src.pay, lenBuf});
      auto lenVal = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i32Ty, lenBuf);
      auto sobj = mb.callRet("tsfg_rt_alloc_string_utf8", mb.ptrTy, {engArg, bytesPtr, lenVal});
      emitCheckTrapOrExc();
      storeSlot(outSlot, {mb.cI16(TAG_STRING), mb.ptrToPay(sobj)});
      mlir::cf::BranchOp::create(mb.b, loc(), joinB);
      mb.b.setInsertionPointToStart(joinB);
      return loadSlot(outSlot);
    }
    BoxedVal src = lowerExpr(e->left ? e->left.get() : e->receiver.get());
    if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto isScratch = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, src.tag, mb.cI16(TAG_SCRATCH_SPAN));
    auto *strCheckB = createBlock();
    auto *doneCheckB = createBlock();
    auto resSlot = allocLocalSlot("StringView");
    storeSlot(resSlot, src);
    mlir::cf::CondBranchOp::create(mb.b, loc(), isScratch, doneCheckB, strCheckB);
    mb.b.setInsertionPointToStart(strCheckB);
    if (e->op == "from_string_lossy") {
      auto p = mb.callRet("tsfg_rt_string_to_lossy_view", mb.ptrTy, {engArg, mb.payToPtr(src.pay)});
      emitCheckTrapOrExc();
      storeSlot(resSlot, {mb.cI16(TAG_STRING), mb.ptrToPay(p)});
    } else if (mb.useLinuxX64FastIntrinsics()) {
      setCurrentDebugLoc(e->span);
      mb.callVoid("__tsfg_rt_str_strict_check", {engArg, mb.payToPtr(src.pay)});
      emitCheckTrapOnly();
    } else {
      auto svBuf = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 8);
      mb.callRet("tsfg_rt_string_to_strict_view", mb.i32Ty, {engArg, mb.payToPtr(src.pay), svBuf});
      emitCheckTrapOnly();
    }
    mlir::cf::BranchOp::create(mb.b, loc(), doneCheckB);
    mb.b.setInsertionPointToStart(doneCheckB);
    return loadSlot(resSlot);
  }

  if (e->kind == "str_op") return lowerStrOpExpr(e);
  if (e->kind == "arr_op") return lowerArrOpExpr(e);
  if (e->kind == "map_op") return lowerMapOpExpr(e);
  if (e->kind == "set_op") return lowerSetOpExpr(e);
  if (e->kind == "math_op") return lowerMathOpExpr(e);
  if (e->kind == "scratch_op") return lowerScratchOpExpr(*this, e);
  if (e->kind == "vec_op") return lowerVecOpExpr(*this, e);
  if (e->kind == "byte_op") return lowerByteOpExpr(*this, e);

  if (e->kind == "instanceof") {
    BoxedVal obj = lowerExpr(e->left.get());
    if (e->target == "builtin:Map") {
      auto isMap = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, obj.tag, mb.cI16(TAG_MAP));
      auto nonNull = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, obj.pay, mb.cI64(0));
      return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::AndIOp::create(mb.b, loc(), isMap, nonNull))};
    }
    if (e->target == "builtin:Set") {
      auto isSet = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, obj.tag, mb.cI16(TAG_SET));
      auto nonNull = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, obj.pay, mb.cI64(0));
      return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::AndIOp::create(mb.b, loc(), isSet, nonNull))};
    }
    std::vector<const HirTypeDecl *> desc;
    mb.collectAllDescendants(e->target, desc);
    if (desc.empty()) return {mb.cI16(TAG_BOOL), mb.cI64(0)};
    auto isRef = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, obj.tag, mb.cI16(TAG_REF));
    auto resSlot = allocLocalSlot("bool");
    storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
    auto *chkB = createBlock();
    auto *doneB = createBlock();
    mlir::cf::CondBranchOp::create(mb.b, loc(), isRef, chkB, doneB);
    mb.b.setInsertionPointToStart(chkB);
    auto tid = mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {mb.payToPtr(obj.pay)});
    mlir::Value matched = mb.cI1(false);
    for (const auto *d : desc) {
      auto eq = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, tid, mb.cI64(d->numericTypeId));
      matched = mlir::arith::OrIOp::create(mb.b, loc(), matched, eq);
    }
    storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(matched)});
    mlir::cf::BranchOp::create(mb.b, loc(), doneB);
    mb.b.setInsertionPointToStart(doneB);
    return loadSlot(resSlot);
  }

  if (e->kind == "typeof") {
    BoxedVal v = lowerExpr(e->left.get());
    auto makeStrLit = [&](llvm::StringRef s) -> BoxedVal {
      auto units = utf8ToUtf16(s);
      auto [sym, len] = mb.internUtf16Global(units);
      auto dataPtr = mlir::LLVM::AddressOfOp::create(mb.b, loc(), mb.ptrTy, sym).getResult();
      return {mb.cI16(TAG_STRING), mb.ptrToPay(mb.callRet("tsfg_rt_alloc_string_u16", mb.ptrTy, {engArg, dataPtr, mb.cI32(len)}))};
    };
    llvm::StringRef t = e->left ? llvm::StringRef(e->left->type) : llvm::StringRef("");
    if (t.empty() || t == "unknown" || t == "any" || isUnionType(t)) {
      auto resSlot = allocLocalSlot("string");
      auto *numB = createBlock();
      auto *boolB = createBlock();
      auto *strB = createBlock();
      auto *undefB = createBlock();
      auto *fnB = createBlock();
      auto *objB = createBlock();
      auto *doneB = createBlock();
      auto isNum = mlir::arith::OrIOp::create(
          mb.b, loc(),
          mlir::arith::OrIOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I32)),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64))),
          mlir::arith::OrIOp::create(
              mb.b, loc(),
              mlir::arith::OrIOp::create(
                  mb.b, loc(),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I64)),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U32))),
              mlir::arith::OrIOp::create(
                  mb.b, loc(),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U64)),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32)))));
      auto *chkBool = createBlock();
      auto *chkStr = createBlock();
      auto *chkUndef = createBlock();
      auto *chkFn = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), isNum, numB, chkBool);
      mb.b.setInsertionPointToStart(chkBool);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(),
          mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_BOOL)),
          boolB, chkStr);
      mb.b.setInsertionPointToStart(chkStr);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(),
          mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_STRING)),
          strB, chkUndef);
      mb.b.setInsertionPointToStart(chkUndef);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(),
          mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_UNDEF)),
          undefB, chkFn);
      mb.b.setInsertionPointToStart(chkFn);
      mlir::cf::CondBranchOp::create(
          mb.b, loc(),
          mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_CLOSURE)),
          fnB, objB);

      auto emitArm = [&](mlir::Block *arm, llvm::StringRef label) {
        mb.b.setInsertionPointToStart(arm);
        storeSlot(resSlot, makeStrLit(label));
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      };
      emitArm(numB, "number");
      emitArm(boolB, "boolean");
      emitArm(strB, "string");
      emitArm(undefB, "undefined");
      emitArm(fnB, "function");
      emitArm(objB, "object");
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    llvm::StringRef res = "object";
    if (isNumericType(t)) res = "number";
    else if (t == "bool" || t == "boolean") res = "boolean";
    else if (t == "string") res = "string";
    else if (t == "undefined" || t == "void") res = "undefined";
    else if (isFunctionType(t)) res = "function";
    return makeStrLit(res);
  }

  if (e->kind == "fuel_tick") {
    emitFuelCheck(1);
    if (isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    return e->left ? lowerExpr(e->left.get()) : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }

  if (e->kind == "spread") {
    return lowerExpr(e->left.get());
  }

  if (e->kind == "seq") {
    if (e->op.rfind("console.", 0) == 0) {
      int32_t level = (e->op == "console.warn") ? 1
                      : (e->op == "console.error" || e->op == "console.assert") ? 2 : 0;
      if (e->op == "console.assert") {
        size_t argStart = 0;
        mlir::Block *failB = nullptr;
        mlir::Block *doneB = nullptr;
        if (!e->args.empty()) {
          BoxedVal condVal = lowerExpr(e->args[0].get());
          mlir::Value truthy = toCondI1(condVal);
          failB = createBlock();
          doneB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), truthy, doneB, failB);
          mb.b.setInsertionPointToStart(failB);
          argStart = 1;
        }
        if (argStart >= e->args.size()) {
          auto msgSlot = rootVal(emitMakeStrLit("Assertion failed"), "string");
          emitConsoleWriteSlot(msgSlot, level);
        } else {
          auto msgSlot = rootVal(emitMakeStrLit("Assertion failed:"), "string");
          auto spSlot = rootVal(emitMakeStrLit(" "), "string");
          for (size_t i = argStart; i < e->args.size(); ++i) {
            auto av = lowerExpr(e->args[i].get());
            auto asSlot = rootVal(emitValToStringBoxed(av), "string");
            storeSlot(msgSlot, emitStrConcatSlots(msgSlot, spSlot));
            storeSlot(msgSlot, emitStrConcatSlots(msgSlot, asSlot));
          }
          emitConsoleWriteSlot(msgSlot, level);
        }
        if (doneB) {
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          mb.b.setInsertionPointToStart(doneB);
        }
      } else {
        if (e->args.empty()) {
          auto msgSlot = rootVal(emitMakeStrLit(""), "string");
          emitConsoleWriteSlot(msgSlot, level);
        } else {
          auto spSlot = rootVal(emitMakeStrLit(" "), "string");
          auto firstStr = emitValToStringBoxed(lowerExpr(e->args[0].get()));
          auto msgSlot = rootVal(firstStr, "string");
          for (size_t i = 1; i < e->args.size(); ++i) {
            auto av = lowerExpr(e->args[i].get());
            auto asSlot = rootVal(emitValToStringBoxed(av), "string");
            storeSlot(msgSlot, emitStrConcatSlots(msgSlot, spSlot));
            storeSlot(msgSlot, emitStrConcatSlots(msgSlot, asSlot));
          }
          emitConsoleWriteSlot(msgSlot, level);
        }
      }
      return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    }
    BoxedVal last{mb.cI16(TAG_UNDEF), mb.cI64(0)};
    for (const auto &a : e->args) last = lowerExpr(a.get());
    return last;
  }

  if (e->kind == "ecs_cmd") {
    for (const auto &a : e->args) {
      (void)lowerExpr(a.get());
    }
    if (e->op == "spawn") {
      return {mb.cI16(TAG_U64), mb.cI64(0)};
    }
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }

  if (e->kind == "trap_bounds") {
    setCurrentDebugLoc(e->span);
    BoxedVal dummy{mb.cI16(TAG_UNDEF), mb.cI64(0)};
    emitSetTrap(RT_TRAP_BOUNDS);
    return dummy;
  }
  if (e->kind == "trap_invalid_handle") {
    setCurrentDebugLoc(e->span);
    BoxedVal dummy{mb.cI16(TAG_UNDEF), mb.cI64(0)};
    emitSetTrap(RT_TRAP_INVALID_HANDLE);
    return dummy;
  }

  if (e->kind == "coro_env_save") {
    if (ownEnvLocal.payPtr) {
      mlir::Value ep = loadOwnEnvPtr();
      return {mb.cI16(TAG_REF), mb.ptrToPay(ep)};
    }
    return {mb.cI16(TAG_NULL), mb.cI64(0)};
  }

  if (e->kind == "coro_collection_entries") {
    BoxedVal iter = lowerExpr(e->left.get());
    auto arrPtr = mb.callRet(e->boolVal ? "tsfg_rt_set_values" : "tsfg_rt_map_entries",
                             mb.ptrTy, {engArg, mb.payToPtr(iter.pay)});
    emitCheckTrapOrExc();
    return {mb.cI16(TAG_ARRAY), mb.ptrToPay(arrPtr)};
  }

  if (e->kind == "coro_bitcast_u32_f32") {
    BoxedVal src = lowerExpr(e->left.get());
    mlir::Value bits = mb.payToI32(src.pay);
    return {mb.cI16(TAG_F32), mb.i32ToPay(bits)};
  }

  if (e->kind == "coro_bitcast_f32_u32") {
    BoxedVal src = lowerExpr(e->left.get());
    mlir::Value bits = mb.payToI32(src.pay);
    return {mb.cI16(TAG_U32), mb.i32ToPay(bits)};
  }

  if (e->kind == "coro_get_type_id") {
    BoxedVal src = lowerExpr(e->left.get());
    auto tid64 = mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {mb.payToPtr(src.pay)});
    auto tid32 = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i32Ty, tid64);
    return {mb.cI16(TAG_I32), mb.i32ToPay(tid32)};
  }

  mb.error = "[unified-mlir-unsupported-expr] unknown HIR expr kind '" + e->kind + "'";
  return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
}

} // namespace tsfg::unified::aot
