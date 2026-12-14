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
              auto lvSlot = rootVal(lv);
      BoxedVal rv = lowerExpr(e->right.get());
      lv = loadSlot(lvSlot);
      setCurrentDebugLoc(e->span);
      return emitBinary(e->op, e->type, e->left ? e->left->type : "", e->right ? e->right->type : "", lv, rv);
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
      BoxedVal rv = emitObjCloneIfValue(lowerExpr(e->right.get()), e->type, e->right.get());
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

  if (e->kind == "prop_get" || e->kind == "opt_prop") {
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
        emitCheckTrapOrExc();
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
    BoxedVal recv = lowerExpr(e->receiver.get());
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
          {
            mlir::Value objPtr = mb.payToPtr(recv.pay);
            auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex)});
            auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1)});
            auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
            auto isRef = mb.isGcPtrTag(tag);
            auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(e->fieldIndex)});
            oldV = {tag, mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay)};
          }
        } else {
          mb.error = "[unified-aot-prop-set] logical assignment on write-only setter '" + e->name + "' without getter";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
      } else {
        mlir::Value objPtr = mb.payToPtr(recv.pay);
        auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex)});
        auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1)});
        auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
        auto isRef = mb.isGcPtrTag(tag);
        auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(e->fieldIndex)});
        oldV = {tag, mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay)};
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
          auto t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, rv.tag);
          mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * e->fieldIndex), t64});
          mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1), rv.pay});
          auto isRef = mb.isGcPtrTag(rv.tag);
          auto child = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(rv.pay), mb.cNullPtr());
          mb.callVoid("tsfg_rt_obj_set_ref", {engArg, objPtr, mb.cI32(e->fieldIndex), child});
        }
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      }
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    BoxedVal rv = lowerExpr(e->right.get());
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
      emitCheckTrapOrExc();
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
          {
            mlir::Value objPtr = mb.payToPtr(recv.pay);
            auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex)});
            auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1)});
            auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
            auto isRef = mb.isGcPtrTag(tag);
            auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(e->fieldIndex)});
            auto finalPay = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay);
            oldV = {tag, finalPay};
          }
        } else {
          mb.error = "[unified-aot-prop-set] compound assignment on write-only setter '" + e->name + "' without getter";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
      } else {
        mlir::Value objPtr = mb.payToPtr(recv.pay);
        auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex)});
        auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1)});
        auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
        auto isRef = mb.isGcPtrTag(tag);
        auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(e->fieldIndex)});
        auto finalPay = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay);
        oldV = {tag, finalPay};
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
      auto t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, rv.tag);
      mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * e->fieldIndex), t64});
      mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1), rv.pay});
      auto isRef = mb.isGcPtrTag(rv.tag);
      auto child = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(rv.pay), mb.cNullPtr());
      mb.callVoid("tsfg_rt_obj_set_ref", {engArg, objPtr, mb.cI32(e->fieldIndex), child});
    }
    return rv;
  }

  if (e->kind == "elem_get" || e->kind == "opt_elem") {
    bool isOpt = (e->kind == "opt_elem" || e->optional);
    const HirExpr *idxExpr = !e->args.empty() ? e->args[0].get() : e->right.get();
    if (!isOpt) {
      if (const auto *elided = findElidedViewAccess(e->receiver.get(), idxExpr)) {
        BoxedVal idx = lowerExpr(idxExpr);
        return emitElidedSpanGet(*elided, mb.payToI32(idx.pay), e->type);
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
        return lowerScratchSpanGet(*this, recv, idx);
      }
      auto idx32 = mb.payToI32(idx.pay);
      if (recvBaseTy == "string") {
        return emitStringIndexBoundsChecked(recv, idx32);
      }
                  mlir::Value targetPtr = mb.payToPtr(recv.pay);
        const char *getSym = isSpanType(recvBaseTy) ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
        if (mb.isWin64) {
          mb.callVoid(getSym, {tmpValBuf, engArg, targetPtr, idx32});
          emitCheckTrapOrExc();
          return mb.loadTsfgVal(tmpValBuf);
        }
        auto pair = mb.callRet(getSym, mb.sysvPairTy, {engArg, targetPtr, idx32});
        emitCheckTrapOrExc();
        return mb.unpackSysvTsfgVal(pair);
});
  }

  if (e->kind == "elem_set") {
    if (e->receiver && isScratchSpanType(stripNullish(e->receiver->type))) {
      return lowerScratchElemSet(*this, e);
    }
    const HirExpr *idxExpr = !e->args.empty() ? e->args[0].get() : e->left.get();
    const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
    if (const auto *elided = findElidedViewAccess(e->receiver.get(), idxExpr)) {
      BoxedVal idx = lowerExpr(idxExpr);
      LocalSlot idxSlot = rootVal(idx);
      if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
        BoxedVal oldV = emitElidedSpanGet(*elided, mb.payToI32(loadSlot(idxSlot).pay), e->type);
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
          emitElidedSpanSet(*elided, mb.payToI32(loadSlot(idxSlot).pay), rhs, e->type);
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
        }
        mb.b.setInsertionPointToStart(doneB);
        return loadSlot(resSlot);
      }
      BoxedVal rv;
      if (!e->op.empty() && e->op != "=") {
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        BoxedVal oldV = emitElidedSpanGet(*elided, mb.payToI32(loadSlot(idxSlot).pay), e->type);
        LocalSlot oldSlot = rootVal(oldV);
        BoxedVal rhs = lowerExpr(rhsNode);
        rv = emitBinary(binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, loadSlot(oldSlot), rhs);
      } else {
        rv = emitObjCloneIfValue(lowerExpr(rhsNode), e->type, rhsNode);
      }
      if (!isTerminated()) {
        emitElidedSpanSet(*elided, mb.payToI32(loadSlot(idxSlot).pay), rv, e->type);
      }
      return rv;
    }
    BoxedVal recv = lowerExpr(e->receiver.get());
    LocalSlot recvSlot;
    recvSlot = rootVal(recv);
    BoxedVal idx = lowerExpr(idxExpr);
    LocalSlot idxSlot;
    idxSlot = rootVal(idx);
    std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
    bool isSp = isSpanType(recvBaseTy);
    BoxedVal rv;
    if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
      {
        recv = loadSlot(recvSlot);
        idx = loadSlot(idxSlot);
      }
      auto idx32Read = mb.payToI32(idx.pay);
      BoxedVal oldV;
      {
        const char *getSym = isSp ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
        if (mb.isWin64) {
          mb.callVoid(getSym, {tmpValBuf, engArg, mb.payToPtr(recv.pay), idx32Read});
          emitCheckTrapOrExc();
          oldV = mb.loadTsfgVal(tmpValBuf);
        } else {
          auto pair = mb.callRet(getSym, mb.sysvPairTy, {engArg, mb.payToPtr(recv.pay), idx32Read});
          emitCheckTrapOrExc();
          oldV = mb.unpackSysvTsfgVal(pair);
        }
      }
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
        {
          recv = loadSlot(recvSlot);
          idx = loadSlot(idxSlot);
        }
        auto idx32W = mb.payToI32(idx.pay);
        {
          const char *setSym = isSp ? "tsfg_rt_span_set" : "tsfg_rt_array_set";
          if (mb.isWin64) {
            mb.storeTsfgVal(tmpValBuf, rhs);
            mb.callVoid(setSym, {engArg, mb.payToPtr(recv.pay), idx32W, tmpValBuf});
          } else {
            auto [lo, hi] = mb.packSysvTsfgVal(rhs);
            mb.callVoid(setSym, {engArg, mb.payToPtr(recv.pay), idx32W, lo, hi});
          }
        }
        emitCheckTrapOrExc();
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      }
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }
    if (!e->op.empty() && e->op != "=") {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      {
        recv = loadSlot(recvSlot);
        idx = loadSlot(idxSlot);
      }
      auto idx32Read = mb.payToI32(idx.pay);
      BoxedVal oldV;
      {
        const char *getSym = isSp ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
        if (mb.isWin64) {
          mb.callVoid(getSym, {tmpValBuf, engArg, mb.payToPtr(recv.pay), idx32Read});
          emitCheckTrapOrExc();
          oldV = mb.loadTsfgVal(tmpValBuf);
        } else {
          auto pair = mb.callRet(getSym, mb.sysvPairTy, {engArg, mb.payToPtr(recv.pay), idx32Read});
          emitCheckTrapOrExc();
          oldV = mb.unpackSysvTsfgVal(pair);
        }
      }
      LocalSlot oldSlot;
      oldSlot = rootVal(oldV);
      BoxedVal rhs = lowerExpr(rhsNode);
      oldV = loadSlot(oldSlot);
      rv = emitBinary(binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, oldV, rhs);
    } else {
      rv = emitObjCloneIfValue(lowerExpr(rhsNode), e->type, rhsNode);
    }
    {
      recv = loadSlot(recvSlot);
      idx = loadSlot(idxSlot);
    }
    auto idx32 = mb.payToI32(idx.pay);
              mlir::Value targetPtr = mb.payToPtr(recv.pay);
      const char *setSym = isSp ? "tsfg_rt_span_set" : "tsfg_rt_array_set";
      if (mb.isWin64) {
        mb.storeTsfgVal(tmpValBuf, rv);
        mb.callVoid(setSym, {engArg, targetPtr, idx32, tmpValBuf});
      } else {
        auto [lo, hi] = mb.packSysvTsfgVal(rv);
        mb.callVoid(setSym, {engArg, targetPtr, idx32, lo, hi});
      }
      emitCheckTrapOrExc();
      return rv;
}

  if (e->kind == "array_lit" || e->kind == "tuple_lit") {
    auto arrSlot = rootVal(e->kind == "array_lit" ? emitAllocEmptyArrayForType(e->type) : emitAllocEmptyArray(), e->type);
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
    const auto *td = mb.prog.findType(e->type);
    int64_t tid = td ? td->numericTypeId : 1;
    uint32_t nFields = static_cast<uint32_t>(std::max<size_t>(e->props.size(), 1));
    if (td) {
      nFields = std::max<uint32_t>(nFields, static_cast<uint32_t>(td->fields.size()));
      for (const auto &f : td->fields) {
        if (static_cast<uint32_t>(f.index + 1) > nFields) nFields = static_cast<uint32_t>(f.index + 1);
      }
    }
    LocalSlot objSlot;
    {
      auto p0 = mb.callRet("tsfg_rt_alloc_obj", mb.ptrTy,
                           {engArg, mb.cI64(tid), mb.cI32(1 + 2 * nFields), mb.cI32(nFields)});
      objSlot = rootVal({mb.cI16(TAG_REF), mb.ptrToPay(p0)}, e->type);
    }
    auto storeObjField = [&](int32_t fIdx, BoxedVal fv) {
      {
        auto p = mb.payToPtr(loadSlot(objSlot).pay);
        auto t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, fv.tag);
        mb.callVoid("tsfg_rt_obj_set_scalar", {p, mb.cI32(1 + 2 * fIdx), t64});
        mb.callVoid("tsfg_rt_obj_set_scalar", {p, mb.cI32(1 + 2 * fIdx + 1), fv.pay});
        auto isRef = mb.isGcPtrTag(fv.tag);
        auto child = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(fv.pay), mb.cNullPtr());
        mb.callVoid("tsfg_rt_obj_set_ref", {engArg, p, mb.cI32(fIdx), child});
      }
    };
    auto copyFieldsFromDecl = [&](const LocalSlot &srcSlot, const HirTypeDecl *srcTd) {
      if (!srcTd || !td) return;
      for (const auto &sf : srcTd->fields) {
        if (!sf.name.empty() && sf.name[0] == '#') continue;
        int32_t dstIdx = -1;
        for (const auto &df : td->fields) {
          if (df.name == sf.name) { dstIdx = df.index; break; }
        }
        if (dstIdx < 0) continue;
        BoxedVal fv;
        {
          auto spPtr = mb.payToPtr(loadSlot(srcSlot).pay);
          auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {spPtr, mb.cI32(1 + 2 * sf.index)});
          auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {spPtr, mb.cI32(1 + 2 * sf.index + 1)});
          auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
          auto isRef = mb.isGcPtrTag(tag);
          auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {spPtr, mb.cI32(sf.index)});
          auto finalPay = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay);
          fv = {tag, finalPay};
        }
        fv = emitObjCloneIfValue(fv, sf.type, nullptr);
        storeObjField(dstIdx, fv);
      }
    };
    for (size_t i = 0; i < e->props.size(); ++i) {
      if (e->props[i].spread) {
        BoxedVal srcV = lowerExpr(e->props[i].value.get());
        auto srcSlot = rootVal(srcV, e->props[i].value ? e->props[i].value->type : "");
        std::string rawSrcTy = e->props[i].value ? e->props[i].value->type : "";
        std::string nonNullSrcTy = stripNullish(rawSrcTy);
        auto arms = splitUnionArmsAot(nonNullSrcTy);
        std::vector<const HirTypeDecl *> srcDecls;
        for (auto arm : arms) {
          if (const auto *stdDecl = mb.prog.findType(arm)) srcDecls.push_back(stdDecl);
        }
        if (srcDecls.empty()) continue;
        bool checkNull = mayBeNullishAot(rawSrcTy);
        mlir::Block *skipB = nullptr;
        if (checkNull) {
          auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, srcV.tag, mb.cI16(TAG_UNDEF));
          auto isN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, srcV.tag, mb.cI16(TAG_NULL));
          auto isNullish = mlir::arith::OrIOp::create(mb.b, loc(), isU, isN);
          auto *copyB = createBlock();
          skipB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), isNullish, skipB, copyB);
          mb.b.setInsertionPointToStart(copyB);
        }
        if (srcDecls.size() == 1) {
          copyFieldsFromDecl(srcSlot, srcDecls[0]);
        } else {
          BoxedVal liveSrc = loadSlot(srcSlot);
          auto srcTid = mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {mb.payToPtr(liveSrc.pay)});
          auto *doneDispatchB = createBlock();
          for (size_t ai = 0; ai < srcDecls.size(); ++ai) {
            auto *armB = createBlock();
            auto *nextB = (ai + 1 < srcDecls.size()) ? createBlock() : armB;
            if (ai + 1 < srcDecls.size()) {
              auto m = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, srcTid,
                                                   mb.cI64(srcDecls[ai]->numericTypeId));
              mlir::cf::CondBranchOp::create(mb.b, loc(), m, armB, nextB);
            } else {
              mlir::cf::BranchOp::create(mb.b, loc(), armB);
            }
            mb.b.setInsertionPointToStart(armB);
            copyFieldsFromDecl(srcSlot, srcDecls[ai]);
            if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneDispatchB);
            if (ai + 1 < srcDecls.size()) mb.b.setInsertionPointToStart(nextB);
          }
          mb.b.setInsertionPointToStart(doneDispatchB);
        }
        if (checkNull) {
          if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), skipB);
          mb.b.setInsertionPointToStart(skipB);
        }
        continue;
      }
      int32_t fIdx = static_cast<int32_t>(i);
      std::string fieldTy;
      if (td) {
        for (const auto &f : td->fields) {
          if (f.name == e->props[i].key) { fIdx = f.index; fieldTy = f.type; break; }
        }
      }
      BoxedVal pv = lowerExpr(e->props[i].value.get());
      if (!fieldTy.empty()) pv = emitObjCloneIfValue(pv, fieldTy, e->props[i].value.get());
      storeObjField(fIdx, pv);
    }
    
    return loadSlot(objSlot);
  }

  if (e->kind == "new") {
    const auto *td = mb.prog.findType(e->ownerType.empty() ? e->type : e->ownerType);
    int64_t tid = td ? td->numericTypeId : 1;
    uint32_t nFields = td ? static_cast<uint32_t>(std::max<size_t>(td->fields.size(), 1)) : 1;
    std::string ctorId = e->target.empty() && td ? td->constructorId : e->target;
    BoxedVal obj;
    LocalSlot objSlot;
    {
      auto p = mb.callRet("tsfg_rt_alloc_obj", mb.ptrTy,
                          {engArg, mb.cI64(tid), mb.cI32(1 + 2 * nFields), mb.cI32(nFields)});
      obj = {mb.cI16(TAG_REF), mb.ptrToPay(p)};
      objSlot = rootVal(obj);
    }
    auto fit = mb.fnIdxById.find(ctorId);
    if (fit != mb.fnIdxById.end()) {
      std::vector<BoxedVal> cargs;
      {
        std::vector<LocalSlot> argSlots;
        for (const auto &a : e->args) argSlots.push_back(rootVal(lowerExpr(a.get())));
        cargs.push_back(loadSlot(objSlot));
        for (const auto &s : argSlots) cargs.push_back(loadSlot(s));
      }
      emitCallToFunction(fit->second, ctorId, nullptr, cargs, true);
    }
    return loadSlot(objSlot);
}

  if (e->kind == "call" || e->kind == "super_ctor" || e->kind == "super_method") {
    if (e->kind == "call" && e->target == "builtin:assertNever") {
      return lowerBuiltinAssertNever();
    }
    auto fit = mb.fnIdxById.find(e->target);
    if (fit == mb.fnIdxById.end()) {
      if (e->kind == "call" && llvm::StringRef(e->target).starts_with("extern:")) {
        std::string hostName = e->name;
        if (hostName.empty()) {
          llvm::StringRef t(e->target);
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
          argsPtr = argArrayBuf;
          for (uint32_t i = 0; i < argc && i < argBufCapacity; ++i) {
            auto elemPtr = mlir::LLVM::GEPOp::create(
                mb.b, loc(), mb.ptrTy, mb.tsfgValTy, argArrayBuf,
                llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
            mb.storeTsfgVal(elemPtr, loadSlot(argSlots[i]));
          }
        }
        emitSafepoint();
        auto [nameSym, nameLen] = mb.internUtf8Global(hostName);
        mlir::Value namePtr = (nameLen > 0)
                                  ? mlir::LLVM::AddressOfOp::create(mb.b, loc(), mb.ptrTy, nameSym).getResult()
                                  : mb.cNullPtr();
        mb.storeTsfgVal(tmpValBuf, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
        mb.callRet("tsfg_rt_call_host_fn", mb.i32Ty,
                   {engArg, namePtr, mb.cI64(nameLen), argsPtr, mb.cI32(argc), tmpValBuf});
        emitCheckTrapOrExc();
        return mb.loadTsfgVal(tmpValBuf);
      }
      mb.error = "[unified-mlir-call] unresolved call target: " + e->target;
      return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    }
    std::vector<BoxedVal> cargs;
    {
      std::vector<LocalSlot> argSlots;
      if (e->kind == "super_method" && e->receiver) argSlots.push_back(rootVal(lowerExpr(e->receiver.get())));
      for (const auto &a : e->args) {
        argSlots.push_back(rootVal(emitObjCloneIfValue(lowerExpr(a.get()), a ? a->type : "", a.get())));
      }
      for (const auto &s : argSlots) cargs.push_back(loadSlot(s));
    }
    mlir::Value resolvedEnv = (e->kind == "call") ? resolveEnvForCallee(fit->second) : nullptr;
    setCurrentDebugLoc(e->span);
    return emitCallToFunction(fit->second, e->target, resolvedEnv, cargs, true);
  }

  if (e->kind == "method_call") {
    BoxedVal rawRecv = lowerExpr(e->receiver.get());
    return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal recv) -> BoxedVal {
      std::vector<BoxedVal> cargs;
      {
        std::vector<LocalSlot> argSlots;
        argSlots.push_back(rootVal(recv));
        for (const auto &a : e->args) {
          argSlots.push_back(rootVal(emitObjCloneIfValue(lowerExpr(a.get()), a ? a->type : "", a.get())));
        }
        for (const auto &s : argSlots) cargs.push_back(loadSlot(s));
        recv = cargs[0];
      }
      setCurrentDebugLoc(e->span);
      std::vector<std::pair<int64_t, uint32_t>> overrides;
      if (!e->ownerType.empty() && e->vtableSlot >= 0) {
        std::vector<const HirTypeDecl *> desc;
        mb.collectAllDescendants(e->ownerType, desc);
        for (const auto *d : desc) {
          for (const auto &m : d->methods) {
            if (m.vtableSlot == e->vtableSlot && m.kind == "method") {
              auto fit = mb.fnIdxById.find(m.functionId);
              if (fit != mb.fnIdxById.end()) overrides.push_back({d->numericTypeId, fit->second});
              break;
            }
          }
        }
      }
      if (overrides.size() > 1) {
        auto resSlot = allocLocalSlot(e->type);
        auto tid = mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {mb.payToPtr(recv.pay)});
        auto *doneB = createBlock();
        for (size_t i = 0; i < overrides.size(); ++i) {
          auto *callB = createBlock();
          auto *nextB = (i + 1 < overrides.size()) ? createBlock() : callB;
          if (i + 1 < overrides.size()) {
            auto isMatch = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, tid, mb.cI64(overrides[i].first));
            mlir::cf::CondBranchOp::create(mb.b, loc(), isMatch, callB, nextB);
          } else {
            mlir::cf::BranchOp::create(mb.b, loc(), callB);
          }
          mb.b.setInsertionPointToStart(callB);
          BoxedVal rv = emitCallToFunction(overrides[i].second, mb.prog.functions[overrides[i].second].id, nullptr, cargs, true);
          if (!isTerminated()) {
            storeSlot(resSlot, rv);
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          }
          if (i + 1 < overrides.size()) mb.b.setInsertionPointToStart(nextB);
        }
        mb.b.setInsertionPointToStart(doneB);
        return loadSlot(resSlot);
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
        // Closure object stores fn_id at scalar[0] and env_obj at ref[0]
        auto clPtr = mb.payToPtr(clVal.pay);
        auto fnId64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {clPtr, mb.cI32(0)});
        auto fnId32 = mb.payToI32(fnId64);
        auto rawEnvPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {clPtr, mb.cI32(0)});
        auto envPay = mb.ptrToPay(rawEnvPtr);
        auto envNN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, envPay, mb.cI64(0));
        auto envTag = mlir::arith::SelectOp::create(mb.b, loc(), envNN, mb.cI16(TAG_REF), mb.cI16(TAG_UNDEF));
        mb.storeTsfgVal(callEnvScratch, {envTag, envPay});
        uint32_t argc = static_cast<uint32_t>(argSlots.size());
        mlir::Value argsPtr = mb.cNullPtr();
        if (argc > 0) {
          argsPtr = argArrayBuf;
          for (uint32_t i = 0; i < argc && i < argBufCapacity; ++i) {
            auto elemPtr = mlir::LLVM::GEPOp::create(
                mb.b, loc(), mb.ptrTy, mb.tsfgValTy, argArrayBuf,
                llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
            mb.storeTsfgVal(elemPtr, loadSlot(argSlots[i]));
          }
        }
        emitSafepoint();
        auto envPtr = mb.payToPtr(mb.loadTsfgVal(callEnvScratch).pay);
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
    emitSetTrap(RT_TRAP_NARROW); // r01-t-narrow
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
    if (e->op == "byte_length") {
      BoxedVal rawRecv = lowerExpr(e->receiver ? e->receiver.get() : e->left.get());
      return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal rv) -> BoxedVal {
        auto blen = mb.callRet("tsfg_rt_string_view_byte_len", mb.i32Ty, {engArg, mb.payToPtr(rv.pay)});
        emitCheckTrapOrExc();
        return {mb.cI16(TAG_U32), mb.i32ToPay(blen)};
      });
    }
    if (e->op == "byte_at") {
      BoxedVal rawRecv = lowerExpr(e->receiver ? e->receiver.get() : e->left.get());
      return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal rv) -> BoxedVal {
        auto recvSlot = rootVal(rv, "string");
        BoxedVal idx = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
        auto freshRecv = loadSlot(recvSlot);
        auto bval = mb.callRet("tsfg_rt_string_view_byte_at", mb.i32Ty,
                                     {engArg, mb.payToPtr(freshRecv.pay), mb.payToI32(idx.pay)});
        emitCheckTrapOrExc();
        return {mb.cI16(TAG_U32), mb.i32ToPay(bval)};
      });
    }
    if (e->op == "to_string") {
      return lowerExpr(e->left ? e->left.get() : e->receiver.get());
    }
    BoxedVal src = lowerExpr(e->left ? e->left.get() : e->receiver.get());
              if (e->op == "from_string_lossy") {
        auto p = mb.callRet("tsfg_rt_string_to_lossy_view", mb.ptrTy, {engArg, mb.payToPtr(src.pay)});
        emitCheckTrapOrExc();
        return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
      }
      auto srcSlot = rootVal(src, "string");
      auto svBuf = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 8);
      mb.callRet("tsfg_rt_string_to_strict_view", mb.i32Ty, {engArg, mb.payToPtr(loadSlot(srcSlot).pay), svBuf});
      emitCheckTrapOrExc();
      return loadSlot(srcSlot);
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

  mb.error = "[unified-mlir-unsupported-expr] unknown HIR expr kind '" + e->kind + "'";
  return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
}

} // namespace tsfg::unified::aot
