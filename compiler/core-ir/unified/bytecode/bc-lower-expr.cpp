// SPDX-License-Identifier: MIT
#include "bc-builder.h"
#include "bc-lower-vec-scratch.h"

namespace tsfg::unified::bc {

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
  uint16_t dst = (preferredDst != 0xFFFF) ? preferredDst : allocReg();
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
    auto fit = mc.prog.fnIndexById.find(e->target);
    if (fit == mc.prog.fnIndexById.end()) {
      error = "[unified-bc-fn] unknown closure/fn_ref target: " + e->target;
      emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      return dst;
    }
    const auto &targetFn = mc.prog.functions[fit->second];
    uint16_t envR = resolveEnvRegForCallee(targetFn, sp);
    emit(OP_MAKE_CLOSURE, dst, envR, 0, static_cast<int32_t>(fit->second), sp);
    return dst;
  }
  if (e->kind == "unary") {
    if (e->op == "++" || e->op == "--") {
      // Prefix/postfix increment or decrement
      uint16_t oldVal = compileExpr(e->left.get());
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
    if (e->op == "&&" || e->op == "||") {
      uint16_t l = compileExpr(e->left.get(), dst);
      if (l != dst) emit(OP_MOV, dst, l, 0, 0, sp);
      uint16_t condR = dst;
      if (e->op == "&&") {
        condR = allocReg();
        emit(OP_BOOL_NOT, condR, dst, 0, 0, sp);
      }
      size_t brDone = emit(OP_COND_BR, 0, condR, 0, 0, sp);
      uint16_t r = compileExpr(e->right.get(), dst);
      if (r != dst) emit(OP_MOV, dst, r, 0, 0, sp);
      patchJump(brDone, curPc());
      if (spanScopes.back().size() == spanCnt) nextReg = exprMark;
      return dst;
    }
    uint16_t l = compileExpr(e->left.get());
    uint16_t r = compileExpr(e->right.get());
    emitBinaryOp(dst, e->op, e->type, e->left ? e->left->type : "", e->right ? e->right->type : "", l, r, sp);
    if (spanScopes.back().size() == spanCnt) nextReg = exprMark;
    return dst;
  }
  if (e->kind == "nullish") {
    uint16_t l = compileExpr(e->left.get(), dst);
    if (l != dst) emit(OP_MOV, dst, l, 0, 0, sp);
    uint16_t uReg = allocReg();
    uint16_t nReg = allocReg();
    uint16_t isU = allocReg();
    uint16_t isN = allocReg();
    emit(OP_CONST_UNDEF, uReg, 0, 0, 0, sp);
    emit(OP_STRICT_EQ, isU, dst, uReg, 0, sp);
    size_t brEvalRhs1 = emit(OP_COND_BR, 0, isU, 0, 0, sp);
    emit(OP_CONST_NULL, nReg, 0, 0, 0, sp);
    emit(OP_STRICT_EQ, isN, dst, nReg, 0, sp);
    size_t brEvalRhs2 = emit(OP_COND_BR, 0, isN, 0, 0, sp);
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
    uint16_t notC = allocReg();
    emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
    size_t brElse = emit(OP_COND_BR, 0, notC, 0, 0, sp);
    uint16_t tv = compileExpr(e->thenExpr.get(), dst);
    if (tv != dst) emit(OP_MOV, dst, tv, 0, 0, sp);
    size_t brEnd = emit(OP_BR, 0, 0, 0, 0, sp);
    patchJump(brElse, curPc());
    uint16_t ev = compileExpr(e->elseExpr.get(), dst);
    if (ev != dst) emit(OP_MOV, dst, ev, 0, 0, sp);
    patchJump(brEnd, curPc());
    return dst;
  }
  if (e->kind == "assign") {
    if (e->op.empty() || e->op == "=") {
      uint16_t r = compileExpr(e->right.get());
      emitValueCloneIfNeeded(dst, r, e->type, e->right.get(), sp);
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
    // Check ECS component column binding!
    if (e->receiver && e->receiver->kind == "local") {
      auto eit = ecsBindings.find(e->receiver->name);
      if (eit != ecsBindings.end() && mc.isV3) {
        int32_t colAndField = (static_cast<int32_t>(eit->second.colIdx) << 16) | (e->fieldIndex & 0xFFFF);
        emit(OP_ECS_COL_GET, dst, eit->second.chunkCtxReg, eit->second.rowReg, colAndField, sp);
        return dst;
      }
    }
    uint16_t recv = compileExpr(e->receiver.get());
    std::pair<size_t, size_t> optBrs{0, 0};
    bool isOpt = (e->kind == "opt_prop" || e->optional);
    if (isOpt) optBrs = emitOptNullCheck(recv, sp);
    std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
    if (e->name == "length" && recvBaseTy == "string") {
      emit(OP_STR_LEN, dst, recv, 0, 0, sp);
    } else if (e->name == "length" && isScratchSpanType(recvBaseTy)) {
      emit(OP_SCRATCH_SPAN_LEN, dst, recv, 0, 0, sp);
    } else if (e->name == "length" && (isArrayType(recvBaseTy) || isSpanType(recvBaseTy))) {
      emit(OP_ARRAY_LEN, dst, recv, 0, 0, sp);
    } else if (tryCompileVecFieldGet(*this, e, dst, recv, recvBaseTy, sp)) {
    } else if (!e->target.empty() && mc.prog.fnIndexById.count(e->target)) {
      // Getter call
      uint16_t argBase = allocContig(1);
      emit(OP_MOV, argBase, recv, 0, 0, sp);
      uint32_t fnIdx = static_cast<uint32_t>(mc.prog.fnIndexById.at(e->target));
      emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, dst, argBase, 1, static_cast<int32_t>(fnIdx), sp);
    } else {
      std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
      std::vector<std::pair<int32_t, int32_t>> armSlots;
      auto addOne = [&](const HirTypeDecl *td) {
        for (const auto &f : td->fields) {
          if (f.name == e->name && f.index >= 0) {
            for (const auto &p : armSlots) {
              if (p.first == td->numericTypeId) return;
            }
            armSlots.push_back({td->numericTypeId, f.index});
            return;
          }
        }
      };
      auto addTypeFamily = [&](const HirTypeDecl *root) {
        addOne(root);
        for (const auto &implId : root->implementingClasses) {
          if (const auto *implTd = mc.prog.findType(implId)) addOne(implTd);
        }
        for (const auto &cand : mc.prog.types) {
          if (cand.id == root->id) continue;
          for (const HirTypeDecl *p = cand.baseClass.empty() ? nullptr : mc.prog.findType(cand.baseClass);
               p != nullptr; p = p->baseClass.empty() ? nullptr : mc.prog.findType(p->baseClass)) {
            if (p->id == root->id) { addOne(&cand); break; }
          }
        }
      };
      for (const auto &arm : splitUnionArms(stripNullish(ownerTy))) {
        if (const auto *td = mc.prog.findType(arm)) addTypeFamily(td);
      }
      int32_t directIdx = -1;
      if (e->fieldIndex >= 0) {
        bool allMatch = true;
        for (const auto &p : armSlots) {
          if (p.second != e->fieldIndex) { allMatch = false; break; }
        }
        if (allMatch) directIdx = e->fieldIndex;
      } else if (!armSlots.empty()) {
        int32_t commonIdx = armSlots[0].second;
        bool allSame = true;
        for (const auto &p : armSlots) {
          if (p.second != commonIdx) { allSame = false; break; }
        }
        if (allSame) directIdx = commonIdx;
      }
      if (directIdx >= 0) {
        emit(OP_FIELD_GET, dst, recv, static_cast<uint16_t>(directIdx), static_cast<int32_t>(mc.nextCacheSlot++), sp);
      } else if (armSlots.empty()) {
        emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      } else {
        uint16_t mark = nextReg;
        uint16_t tidReg = allocReg(), cReg = allocReg(), eqReg = allocReg(), notEq = allocReg();
        if (e->fieldIndex >= 0) {
          emit(OP_FIELD_GET, dst, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
        } else {
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        }
        emit(OP_GET_TYPE_ID, tidReg, recv, 0, 0, sp);
        std::vector<size_t> doneJumps;
        for (size_t ai = 0; ai < armSlots.size(); ++ai) {
          emit(OP_CONST_I32, cReg, 0, 0, armSlots[ai].first, sp);
          emit(OP_STRICT_EQ, eqReg, tidReg, cReg, 0, sp);
          emit(OP_BOOL_NOT, notEq, eqReg, 0, 0, sp);
          size_t brNext = emit(OP_COND_BR, 0, notEq, 0, 0, sp);
          emit(OP_FIELD_GET, dst, recv, static_cast<uint16_t>(armSlots[ai].second), static_cast<int32_t>(mc.nextCacheSlot++), sp);
          doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
          patchJump(brNext, curPc());
        }
        uint32_t endPc = curPc();
        for (size_t j : doneJumps) patchJump(j, endPc);
        nextReg = mark;
      }
    }
    if (isOpt) finishOptNullCheck(dst, optBrs, sp);
    return dst;
  }
  if (e->kind == "prop_set") {
    // Check ECS component column binding!
    if (e->receiver && e->receiver->kind == "local") {
      auto eit = ecsBindings.find(e->receiver->name);
      if (eit != ecsBindings.end() && mc.isV3) {
        int32_t colAndField = (static_cast<int32_t>(eit->second.colIdx) << 16) | (e->fieldIndex & 0xFFFF);
        uint16_t valReg = compileExpr(e->right.get());
        if (!e->op.empty() && e->op != "=") {
          std::string binOp = e->op.substr(0, e->op.size() - 1);
          uint16_t oldVal = allocReg();
          emit(OP_ECS_COL_GET, oldVal, eit->second.chunkCtxReg, eit->second.rowReg, colAndField, sp);
          emitBinaryOp(dst, binOp, e->type, e->type, e->right ? e->right->type : e->type, oldVal, valReg, sp);
          valReg = dst;
        } else if (dst != valReg) {
          emit(OP_MOV, dst, valReg, 0, 0, sp);
        }
        emit(OP_ECS_COL_SET, valReg, eit->second.chunkCtxReg, eit->second.rowReg, colAndField, sp);
        return dst;
      }
    }
    uint16_t recv = compileExpr(e->receiver.get());
    bool isLogicalAssign = (e->op == "||=" || e->op == "&&=" || e->op == "??" "=");
    std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
    if (e->name == "length" && isArrayType(recvBaseTy)) {
      uint16_t valReg = compileExpr(e->right.get());
      if (!e->op.empty() && e->op != "=") {
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        uint16_t oldLen = allocReg();
        emit(OP_ARRAY_LEN, oldLen, recv, 0, 0, sp);
        emitBinaryOp(dst, binOp, e->type, "u32", e->right ? e->right->type : e->type, oldLen, valReg, sp);
      } else if (dst != valReg) {
        emit(OP_MOV, dst, valReg, 0, 0, sp);
      }
      emit(OP_ARRAY_RESIZE, 0xFFFF, recv, dst, 0, sp);
      return dst;
    }
    bool isSetterCall = !e->target.empty() && mc.prog.fnIndexById.count(e->target);
    if (isLogicalAssign) {
      uint16_t oldVal = allocReg();
      if (isSetterCall) {
        std::string getterId;
        std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
        for (const HirTypeDecl *td = mc.prog.findType(ownerTy); td != nullptr;
             td = td->baseClass.empty() ? nullptr : mc.prog.findType(td->baseClass)) {
          for (const auto &m : td->methods) {
            if (m.kind == "getter" && m.name == e->name && mc.prog.fnIndexById.count(m.functionId)) {
              getterId = m.functionId;
              break;
            }
          }
          if (!getterId.empty()) break;
        }
        if (!getterId.empty()) {
          uint16_t gArg = allocContig(1);
          emit(OP_MOV, gArg, recv, 0, 0, sp);
          uint32_t gIdx = static_cast<uint32_t>(mc.prog.fnIndexById.at(getterId));
          emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, oldVal, gArg, 1, static_cast<int32_t>(gIdx), sp);
        } else if (e->fieldIndex >= 0) {
          emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
        } else {
          error = "[unified-bc-prop-set] logical assignment on write-only setter '" + e->name + "' without getter";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
      } else {
        emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
      }
      if (oldVal != dst) emit(OP_MOV, dst, oldVal, 0, 0, sp);
      auto skips = emitLogicalAssignSkipCheck(e->op, dst, sp);
      uint16_t rhs = compileExpr(e->right.get());
      emitValueCloneIfNeeded(dst, rhs, e->type, e->right.get(), sp);
      if (isSetterCall) {
        uint16_t argBase = allocContig(2);
        emit(OP_MOV, argBase, recv, 0, 0, sp);
        emit(OP_MOV, argBase + 1, dst, 0, 0, sp);
        uint32_t fnIdx = static_cast<uint32_t>(mc.prog.fnIndexById.at(e->target));
        emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, allocReg(), argBase, 2, static_cast<int32_t>(fnIdx), sp);
      } else {
        emit(OP_FIELD_SET, dst, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
      }
      uint32_t donePc = curPc();
      for (size_t j : skips) patchJump(j, donePc);
      return dst;
    }
    uint16_t valReg = compileExpr(e->right.get());
    if (!e->op.empty() && e->op != "=") {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      uint16_t oldVal = allocReg();
      if (isSetterCall) {
        std::string getterId;
        std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
        for (const HirTypeDecl *td = mc.prog.findType(ownerTy); td != nullptr;
             td = td->baseClass.empty() ? nullptr : mc.prog.findType(td->baseClass)) {
          for (const auto &m : td->methods) {
            if (m.kind == "getter" && m.name == e->name && mc.prog.fnIndexById.count(m.functionId)) {
              getterId = m.functionId;
              break;
            }
          }
          if (!getterId.empty()) break;
        }
        if (!getterId.empty()) {
          uint16_t gArg = allocContig(1);
          emit(OP_MOV, gArg, recv, 0, 0, sp);
          uint32_t gIdx = static_cast<uint32_t>(mc.prog.fnIndexById.at(getterId));
          emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, oldVal, gArg, 1, static_cast<int32_t>(gIdx), sp);
        } else if (e->fieldIndex >= 0) {
          emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
        } else {
          error = "[unified-bc-prop-set] compound assignment on write-only setter '" + e->name + "' without getter";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
      } else {
        emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
      }
      emitBinaryOp(dst, binOp, e->type, e->type, e->right ? e->right->type : e->type, oldVal, valReg, sp);
    } else {
      emitValueCloneIfNeeded(dst, valReg, e->type, e->right.get(), sp);
    }
    if (isSetterCall) {
      uint16_t argBase = allocContig(2);
      emit(OP_MOV, argBase, recv, 0, 0, sp);
      emit(OP_MOV, argBase + 1, dst, 0, 0, sp);
      uint32_t fnIdx = static_cast<uint32_t>(mc.prog.fnIndexById.at(e->target));
      emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, allocReg(), argBase, 2, static_cast<int32_t>(fnIdx), sp);
    } else {
      emit(OP_FIELD_SET, dst, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
    }
    return dst;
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
    int32_t arrFlag = (e->kind == "array_lit" && unwrapArrayElemType(e->type) == "u8") ? 1 : 0;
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
        if (isValueType(sf.type, mc.prog)) emit(OP_CLONE_OBJ, tmp, tmp, 0, 0, sp);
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
      if (!fieldTy.empty() && isValueType(fieldTy, mc.prog) &&
          (!e->props[i].value || e->props[i].value->kind != "new")) {
        storeVal = allocReg();
        emit(OP_CLONE_OBJ, storeVal, val, 0, 0, sp);
      }
      emit(OP_FIELD_SET, storeVal, dst, fidx, static_cast<int32_t>(mc.nextCacheSlot++), sp);
    }
    return dst;
  }
  if (e->kind == "new") {
    const auto *td = mc.prog.findType(e->ownerType.empty() ? e->type : e->ownerType);
    uint16_t scalarF = 1, refF = 0;
    int32_t typeId = 1;
    std::string ctorId = e->target;
    if (td) {
      typeId = td->numericTypeId;
      if (ctorId.empty()) ctorId = td->constructorId;
      auto tit = mc.typeTableIndexById.find(td->id);
      if (tit != mc.typeTableIndexById.end()) {
        scalarF = mc.typeTable[tit->second].scalarFields;
        refF = mc.typeTable[tit->second].refFields;
      }
    }
    emit(OP_NEW_OBJ, dst, scalarF, refF, typeId, sp);
    auto fit = mc.prog.fnIndexById.find(ctorId);
    if (fit != mc.prog.fnIndexById.end()) {
      uint16_t argCount = static_cast<uint16_t>(1 + e->args.size());
      uint16_t argBase = allocContig(argCount);
      emit(OP_MOV, argBase, dst, 0, 0, sp);
      for (size_t i = 0; i < e->args.size(); ++i) {
        FnCompiler::compileExpr(e->args[i].get(), argBase + 1 + static_cast<uint16_t>(i));
      }
      uint16_t tmpRet = allocReg();
      emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT,
           tmpRet, argBase, argCount, static_cast<int32_t>(fit->second), sp);
    }
    emit(OP_MARK_INIT, 0, dst, 0, 0, sp);
    return dst;
  }
  if (e->kind == "call" || e->kind == "super_ctor" || e->kind == "super_method") {
    if (e->kind == "call" && e->target == "builtin:assertNever") {
      return compileBuiltinAssertNever(dst, sp);
    }
    auto fit = mc.prog.fnIndexById.find(e->target);
    if (fit == mc.prog.fnIndexById.end()) {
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
          error = "[unified-bc-call] empty extern host function name in target: " + e->target;
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        if (!mc.isV3) {
          error = "[unified-bc-call] extern host call '" + hostName + "' requires bytecode v3";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        uint32_t nameStrIdx = mc.internStrUtf8(hostName);
        uint16_t argc = static_cast<uint16_t>(e->args.size());
        uint16_t argBase = (argc > 0) ? allocContig(argc) : 0;
        for (uint16_t i = 0; i < argc; ++i) {
          uint16_t v = compileExpr(e->args[i].get());
          emitValueCloneIfNeeded(static_cast<uint16_t>(argBase + i), v,
                                 e->args[i] ? e->args[i]->type : "", e->args[i].get(), sp);
        }
        emit(OP_CALL_HOST, dst, argBase, argc, static_cast<int32_t>(nameStrIdx), sp);
        return dst;
      }
      error = "[unified-bc-call] unresolved call target: " + e->target;
      emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      return dst;
    }
    const auto &calleeFn = mc.prog.functions[fit->second];
    if (e->kind == "call" && mc.fnExpectsEnvParam(calleeFn)) {
      uint16_t userArgc = static_cast<uint16_t>(e->args.size());
      uint16_t callUserArgc = std::max<uint16_t>(userArgc, static_cast<uint16_t>(calleeFn.params.size()));
      uint16_t argBase = allocContig(static_cast<uint16_t>(1 + callUserArgc));
      for (uint16_t i = 0; i < userArgc; ++i) {
        uint16_t v = compileExpr(e->args[i].get());
        emitValueCloneIfNeeded(static_cast<uint16_t>(argBase + 1 + i), v,
                               e->args[i] ? e->args[i]->type : "", e->args[i].get(), sp);
      }
      for (uint16_t i = userArgc; i < callUserArgc; ++i) {
        emit(OP_CONST_UNDEF, static_cast<uint16_t>(argBase + 1 + i), 0, 0, 0, sp);
      }
      uint16_t envReg = resolveEnvRegForCallee(calleeFn, sp);
      emit(OP_MAKE_CLOSURE, argBase, envReg, 0, static_cast<int32_t>(fit->second), sp);
      emit(OP_CALL_INDIRECT, dst, argBase, callUserArgc, 0, sp);
      return dst;
    }
    bool hasRecv = (e->kind == "super_method" && e->receiver != nullptr);
    uint16_t argc = static_cast<uint16_t>(e->args.size() + (hasRecv ? 1 : 0));
    uint16_t argBase = allocContig(argc);
    uint16_t pos = 0;
    if (hasRecv) compileExpr(e->receiver.get(), argBase + pos++);
    for (const auto &a : e->args) {
      uint16_t v = compileExpr(a.get());
      emitValueCloneIfNeeded(argBase + pos++, v, a ? a->type : "", a.get(), sp);
    }
    uint8_t callOp = (mc.isV3 && mc.opts.useHotCalls && e->kind == "call") ? OP_CALL_HOT : OP_CALL_DIRECT;
    emit(callOp, dst, argBase, argc, static_cast<int32_t>(fit->second), sp);
    return dst;
  }
  if (e->kind == "method_call") {
    uint16_t argc = static_cast<uint16_t>(1 + e->args.size());
    uint16_t argBase = allocContig(argc);
    FnCompiler::compileExpr(e->receiver.get(), argBase);
    std::pair<size_t, size_t> optBrs{0, 0};
    if (e->optional) optBrs = emitOptNullCheck(argBase, sp);
    for (size_t i = 0; i < e->args.size(); ++i) {
      uint16_t v = compileExpr(e->args[i].get());
      emitValueCloneIfNeeded(argBase + 1 + static_cast<uint16_t>(i), v, e->args[i] ? e->args[i]->type : "", e->args[i].get(), sp);
    }
    // Check if virtual dispatch is needed across subclasses!
    std::vector<std::pair<int32_t, uint32_t>> overrides;
    if (!e->ownerType.empty() && e->vtableSlot >= 0) {
      std::vector<const HirTypeDecl *> desc;
      mc.collectAllDescendants(e->ownerType, desc);
      for (const auto *d : desc) {
        for (const auto &m : d->methods) {
          if (m.vtableSlot == e->vtableSlot && m.kind == "method") {
            auto fit = mc.prog.fnIndexById.find(m.functionId);
            if (fit != mc.prog.fnIndexById.end()) {
              overrides.push_back({d->numericTypeId, static_cast<uint32_t>(fit->second)});
            }
            break;
          }
        }
      }
    }
    if (mc.isV3 && overrides.size() > 1) {
      emit(OP_CALL_VTABLE, dst, argBase, argc, e->vtableSlot, sp);
    } else if (!mc.isV3 && overrides.size() > 1) {
      // v2 dynamic dispatch chain via `get_type_id`
      uint16_t tidReg = allocReg();
      emit(OP_GET_TYPE_ID, tidReg, argBase, 0, 0, sp);
      std::vector<size_t> doneJumps;
      for (size_t i = 0; i < overrides.size(); ++i) {
        if (i + 1 < overrides.size()) {
          uint16_t cReg = allocReg(), eqReg = allocReg(), neqReg = allocReg();
          emit(OP_CONST_I32, cReg, 0, 0, overrides[i].first, sp);
          emit(OP_STRICT_EQ, eqReg, tidReg, cReg, 0, sp);
          emit(OP_BOOL_NOT, neqReg, eqReg, 0, 0, sp);
          size_t brNext = emit(OP_COND_BR, 0, neqReg, 0, 0, sp);
          emit(OP_CALL_METHOD, dst, argBase, argc, static_cast<int32_t>(overrides[i].second), sp);
          doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
          patchJump(brNext, curPc());
        } else {
          emit(OP_CALL_METHOD, dst, argBase, argc, static_cast<int32_t>(overrides[i].second), sp);
        }
      }
      uint32_t endPc = curPc();
      for (size_t j : doneJumps) patchJump(j, endPc);
    } else {
      auto fit = mc.prog.fnIndexById.find(e->target);
      if (fit != mc.prog.fnIndexById.end()) {
        uint8_t op = (mc.isV3 && mc.opts.useHotCalls) ? OP_CALL_HOT : OP_CALL_METHOD;
        emit(op, dst, argBase, argc, static_cast<int32_t>(fit->second), sp);
      } else {
        emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      }
    }
    if (e->optional) finishOptNullCheck(dst, optBrs, sp);
    return dst;
  }
  if (e->kind == "call_indirect" || e->kind == "opt_call") {
    uint16_t argc = static_cast<uint16_t>(e->args.size());
    uint16_t base = allocContig(static_cast<uint16_t>(1 + argc));
    FnCompiler::compileExpr(e->receiver ? e->receiver.get() : e->left.get(), base);
    bool isOpt = (e->kind == "opt_call" || e->optional);
    std::pair<size_t, size_t> optBrs{0, 0};
    if (isOpt) optBrs = emitOptNullCheck(base, sp);
    for (uint16_t i = 0; i < argc; ++i) {
      FnCompiler::compileExpr(e->args[i].get(), base + 1 + i);
    }
    emit(OP_CALL_INDIRECT, dst, base, argc, 0, sp);
    if (isOpt) finishOptNullCheck(dst, optBrs, sp);
    return dst;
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
  if (e->kind == "seq") {
    if (e->op.rfind("console.", 0) == 0) {
      int32_t level = (e->op == "console.warn") ? 1
                      : (e->op == "console.error" || e->op == "console.assert") ? 2 : 0;
      uint16_t mark = nextReg;
      if (e->op == "console.assert") {
        size_t argStart = 0;
        size_t brPass = SIZE_MAX;
        if (!e->args.empty()) {
          uint16_t condVal = compileExpr(e->args[0].get());
          brPass = emit(OP_COND_BR, 0, condVal, 0, 0, sp);
          argStart = 1;
        }
        uint16_t msg = allocReg();
        if (argStart >= e->args.size()) {
          emit(OP_CONST_STR, msg, 0, 0, static_cast<int32_t>(mc.internStrUtf8("Assertion failed")), sp);
        } else {
          emit(OP_CONST_STR, msg, 0, 0, static_cast<int32_t>(mc.internStrUtf8("Assertion failed:")), sp);
          uint16_t spStr = allocReg();
          emit(OP_CONST_STR, spStr, 0, 0, static_cast<int32_t>(mc.internStrUtf8(" ")), sp);
          for (size_t i = argStart; i < e->args.size(); ++i) {
            uint16_t av = compileExpr(e->args[i].get());
            uint16_t as = allocReg();
            if (mc.isV3) emit(OP_STR_TO_STRING, as, av, 0, 0, sp);
            else emit(OP_MOV, as, av, 0, 0, sp);
            emit(OP_STR_CONCAT, msg, msg, spStr, 0, sp);
            emit(OP_STR_CONCAT, msg, msg, as, 0, sp);
          }
        }
        emit(OP_CONSOLE_LOG, 0, msg, 0, level, sp);
        if (brPass != SIZE_MAX) patchJump(brPass, curPc());
      } else {
        uint16_t msg = allocReg();
        if (e->args.empty()) {
          emit(OP_CONST_STR, msg, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
        } else {
          uint16_t spStr = allocReg();
          if (e->args.size() > 1) {
            emit(OP_CONST_STR, spStr, 0, 0, static_cast<int32_t>(mc.internStrUtf8(" ")), sp);
          }
          for (size_t i = 0; i < e->args.size(); ++i) {
            uint16_t av = compileExpr(e->args[i].get());
            uint16_t as = allocReg();
            if (mc.isV3) emit(OP_STR_TO_STRING, as, av, 0, 0, sp);
            else emit(OP_MOV, as, av, 0, 0, sp);
            if (i == 0) {
              emit(OP_MOV, msg, as, 0, 0, sp);
            } else {
              emit(OP_STR_CONCAT, msg, msg, spStr, 0, sp);
              emit(OP_STR_CONCAT, msg, msg, as, 0, sp);
            }
          }
        }
        emit(OP_CONSOLE_LOG, 0, msg, 0, level, sp);
      }
      nextReg = mark;
      emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      return dst;
    }
    if (e->args.empty()) {
      emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    } else {
      for (size_t i = 0; i < e->args.size(); ++i) {
        compileExpr(e->args[i].get(), (i + 1 == e->args.size()) ? dst : 0xFFFF);
      }
    }
    return dst;
  }
  if (e->kind == "spread") {
    return compileExpr(e->left.get(), dst);
  }
  if (e->kind == "gpu_builtin" || e->kind == "gpu_shared" || e->kind == "gpu_atomic") {
    emit(OP_CONST_U32, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->kind == "ecs_cmd") {
    uint16_t mark = nextReg;
    for (const auto &a : e->args) {
      compileExpr(a.get(), 0xFFFF);
    }
    nextReg = mark;
    if (e->op == "spawn") {
      emit(OP_CONST_U64, dst, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
    } else {
      emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    }
    return dst;
  }
  error = "r05-bytecode-unsupported-expr: unknown HIR expr kind '" + e->kind + "'";
  emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
  return dst;
}

} // namespace tsfg::unified::bc
