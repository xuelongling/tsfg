// SPDX-License-Identifier: MIT
// Bytecode lowering for calls, closures, constructors, property/ECS accessors, console seq, and ECS commands.
#include "bc-lower-calls.h"
#include "bc-lower-vec-scratch.h"

namespace tsfg::unified::bc {

uint16_t compileClosureExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  auto fit = fc.mc.prog.fnIndexById.find(e->target);
  if (fit == fc.mc.prog.fnIndexById.end()) {
    fc.error = "[unified-bc-fn] unknown closure/fn_ref target: " + e->target;
    fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  const auto &targetFn = fc.mc.prog.functions[fit->second];
  uint16_t envR = fc.resolveEnvRegForCallee(targetFn, sp);
  fc.emit(OP_MAKE_CLOSURE, dst, envR, 0, static_cast<int32_t>(fit->second), sp);
  return dst;
}

uint16_t compilePropGetExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  // Check ECS component column binding!
  if (e->receiver && e->receiver->kind == "local") {
    auto eit = fc.ecsBindings.find(e->receiver->name);
    if (eit != fc.ecsBindings.end() && fc.mc.isV3) {
      int32_t colAndField = (static_cast<int32_t>(eit->second.colIdx) << 16) | (e->fieldIndex & 0xFFFF);
      fc.emit(OP_ECS_COL_GET, dst, eit->second.chunkCtxReg, eit->second.rowReg, colAndField, sp);
      return dst;
    }
  }
  uint16_t recv = fc.compileExpr(e->receiver.get());
  std::pair<size_t, size_t> optBrs{0, 0};
  bool isOpt = (e->kind == "opt_prop" || e->optional);
  if (isOpt) optBrs = fc.emitOptNullCheck(recv, sp);
  std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
  if (e->name == "length" && recvBaseTy == "string") {
    fc.emit(OP_STR_LEN, dst, recv, 0, 0, sp);
  } else if (e->name == "length" && isScratchSpanType(recvBaseTy)) {
    fc.emit(OP_SCRATCH_SPAN_LEN, dst, recv, 0, 0, sp);
  } else if (e->name == "length" && (isArrayType(recvBaseTy) || isSpanType(recvBaseTy))) {
    fc.emit(OP_ARRAY_LEN, dst, recv, 0, 0, sp);
  } else if (tryCompileVecFieldGet(fc, e, dst, recv, recvBaseTy, sp)) {
  } else if (!e->target.empty() && fc.mc.prog.fnIndexById.count(e->target)) {
    // Getter call
    uint16_t argBase = fc.allocContig(1);
    fc.emit(OP_MOV, argBase, recv, 0, 0, sp);
    uint32_t fnIdx = static_cast<uint32_t>(fc.mc.prog.fnIndexById.at(e->target));
    fc.emit(fc.mc.isV3 && fc.mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, dst, argBase, 1, static_cast<int32_t>(fnIdx), sp);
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
        if (const auto *implTd = fc.mc.prog.findType(implId)) addOne(implTd);
      }
      for (const auto &cand : fc.mc.prog.types) {
        if (cand.id == root->id) continue;
        for (const HirTypeDecl *p = cand.baseClass.empty() ? nullptr : fc.mc.prog.findType(cand.baseClass);
             p != nullptr; p = p->baseClass.empty() ? nullptr : fc.mc.prog.findType(p->baseClass)) {
          if (p->id == root->id) { addOne(&cand); break; }
        }
      }
    };
    for (const auto &arm : splitUnionArms(stripNullish(ownerTy))) {
      if (const auto *td = fc.mc.prog.findType(arm)) addTypeFamily(td);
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
      fc.emit(OP_FIELD_GET, dst, recv, static_cast<uint16_t>(directIdx), static_cast<int32_t>(fc.mc.nextCacheSlot++), sp);
    } else if (armSlots.empty()) {
      fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    } else {
      uint16_t mark = fc.nextReg;
      uint16_t tidReg = fc.allocReg(), cReg = fc.allocReg(), eqReg = fc.allocReg(), notEq = fc.allocReg();
      if (e->fieldIndex >= 0) {
        fc.emit(OP_FIELD_GET, dst, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(fc.mc.nextCacheSlot++), sp);
      } else {
        fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      }
      fc.emit(OP_GET_TYPE_ID, tidReg, recv, 0, 0, sp);
      std::vector<size_t> doneJumps;
      for (size_t ai = 0; ai < armSlots.size(); ++ai) {
        fc.emit(OP_CONST_I32, cReg, 0, 0, armSlots[ai].first, sp);
        fc.emit(OP_STRICT_EQ, eqReg, tidReg, cReg, 0, sp);
        fc.emit(OP_BOOL_NOT, notEq, eqReg, 0, 0, sp);
        size_t brNext = fc.emit(OP_COND_BR, 0, notEq, 0, 0, sp);
        fc.emit(OP_FIELD_GET, dst, recv, static_cast<uint16_t>(armSlots[ai].second), static_cast<int32_t>(fc.mc.nextCacheSlot++), sp);
        doneJumps.push_back(fc.emit(OP_BR, 0, 0, 0, 0, sp));
        fc.patchJump(brNext, fc.curPc());
      }
      uint32_t endPc = fc.curPc();
      for (size_t j : doneJumps) fc.patchJump(j, endPc);
      fc.nextReg = mark;
    }
  }
  if (isOpt) fc.finishOptNullCheck(dst, optBrs, sp);
  return dst;
}

uint16_t compilePropSetExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  // Check ECS component column binding!
  if (e->receiver && e->receiver->kind == "local") {
    auto eit = fc.ecsBindings.find(e->receiver->name);
    if (eit != fc.ecsBindings.end() && fc.mc.isV3) {
      int32_t colAndField = (static_cast<int32_t>(eit->second.colIdx) << 16) | (e->fieldIndex & 0xFFFF);
      uint16_t valReg = fc.compileExpr(e->right.get());
      if (!e->op.empty() && e->op != "=") {
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        uint16_t oldVal = fc.allocReg();
        fc.emit(OP_ECS_COL_GET, oldVal, eit->second.chunkCtxReg, eit->second.rowReg, colAndField, sp);
        fc.emitBinaryOp(dst, binOp, e->type, e->type, e->right ? e->right->type : e->type, oldVal, valReg, sp);
        valReg = dst;
      } else if (dst != valReg) {
        fc.emit(OP_MOV, dst, valReg, 0, 0, sp);
      }
      fc.emit(OP_ECS_COL_SET, valReg, eit->second.chunkCtxReg, eit->second.rowReg, colAndField, sp);
      return dst;
    }
  }
  uint16_t recv = fc.compileExpr(e->receiver.get());
  bool isLogicalAssign = (e->op == "||=" || e->op == "&&=" || e->op == "??" "=");
  std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
  if (e->name == "length" && isArrayType(recvBaseTy)) {
    uint16_t valReg = fc.compileExpr(e->right.get());
    if (!e->op.empty() && e->op != "=") {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      uint16_t oldLen = fc.allocReg();
      fc.emit(OP_ARRAY_LEN, oldLen, recv, 0, 0, sp);
      fc.emitBinaryOp(dst, binOp, e->type, "u32", e->right ? e->right->type : e->type, oldLen, valReg, sp);
    } else if (dst != valReg) {
      fc.emit(OP_MOV, dst, valReg, 0, 0, sp);
    }
    fc.emit(OP_ARRAY_RESIZE, 0xFFFF, recv, dst, 0, sp);
    return dst;
  }
  bool isSetterCall = !e->target.empty() && fc.mc.prog.fnIndexById.count(e->target);
  if (isLogicalAssign) {
    uint16_t oldVal = fc.allocReg();
    if (isSetterCall) {
      std::string getterId;
      std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
      for (const HirTypeDecl *td = fc.mc.prog.findType(ownerTy); td != nullptr;
           td = td->baseClass.empty() ? nullptr : fc.mc.prog.findType(td->baseClass)) {
        for (const auto &m : td->methods) {
          if (m.kind == "getter" && m.name == e->name && fc.mc.prog.fnIndexById.count(m.functionId)) {
            getterId = m.functionId;
            break;
          }
        }
        if (!getterId.empty()) break;
      }
      if (!getterId.empty()) {
        uint16_t gArg = fc.allocContig(1);
        fc.emit(OP_MOV, gArg, recv, 0, 0, sp);
        uint32_t gIdx = static_cast<uint32_t>(fc.mc.prog.fnIndexById.at(getterId));
        fc.emit(fc.mc.isV3 && fc.mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, oldVal, gArg, 1, static_cast<int32_t>(gIdx), sp);
      } else if (e->fieldIndex >= 0) {
        fc.emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(fc.mc.nextCacheSlot++), sp);
      } else {
        fc.error = "[unified-bc-prop-set] logical assignment on write-only setter '" + e->name + "' without getter";
        fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        return dst;
      }
    } else {
      fc.emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(fc.mc.nextCacheSlot++), sp);
    }
    if (oldVal != dst) fc.emit(OP_MOV, dst, oldVal, 0, 0, sp);
    auto skips = fc.emitLogicalAssignSkipCheck(e->op, dst, sp);
    uint16_t rhs = fc.compileExpr(e->right.get());
    fc.emitValueCloneIfNeeded(dst, rhs, e->type, e->right.get(), sp);
    if (isSetterCall) {
      uint16_t argBase = fc.allocContig(2);
      fc.emit(OP_MOV, argBase, recv, 0, 0, sp);
      fc.emit(OP_MOV, argBase + 1, dst, 0, 0, sp);
      uint32_t fnIdx = static_cast<uint32_t>(fc.mc.prog.fnIndexById.at(e->target));
      fc.emit(fc.mc.isV3 && fc.mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, fc.allocReg(), argBase, 2, static_cast<int32_t>(fnIdx), sp);
    } else {
      fc.emit(OP_FIELD_SET, dst, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(fc.mc.nextCacheSlot++), sp);
    }
    uint32_t donePc = fc.curPc();
    for (size_t j : skips) fc.patchJump(j, donePc);
    return dst;
  }
  uint16_t valReg = fc.compileExpr(e->right.get());
  if (!e->op.empty() && e->op != "=") {
    std::string binOp = e->op.substr(0, e->op.size() - 1);
    uint16_t oldVal = fc.allocReg();
    if (isSetterCall) {
      std::string getterId;
      std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
      for (const HirTypeDecl *td = fc.mc.prog.findType(ownerTy); td != nullptr;
           td = td->baseClass.empty() ? nullptr : fc.mc.prog.findType(td->baseClass)) {
        for (const auto &m : td->methods) {
          if (m.kind == "getter" && m.name == e->name && fc.mc.prog.fnIndexById.count(m.functionId)) {
            getterId = m.functionId;
            break;
          }
        }
        if (!getterId.empty()) break;
      }
      if (!getterId.empty()) {
        uint16_t gArg = fc.allocContig(1);
        fc.emit(OP_MOV, gArg, recv, 0, 0, sp);
        uint32_t gIdx = static_cast<uint32_t>(fc.mc.prog.fnIndexById.at(getterId));
        fc.emit(fc.mc.isV3 && fc.mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, oldVal, gArg, 1, static_cast<int32_t>(gIdx), sp);
      } else if (e->fieldIndex >= 0) {
        fc.emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(fc.mc.nextCacheSlot++), sp);
      } else {
        fc.error = "[unified-bc-prop-set] compound assignment on write-only setter '" + e->name + "' without getter";
        fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        return dst;
      }
    } else {
      fc.emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(fc.mc.nextCacheSlot++), sp);
    }
    fc.emitBinaryOp(dst, binOp, e->type, e->type, e->right ? e->right->type : e->type, oldVal, valReg, sp);
  } else {
    fc.emitValueCloneIfNeeded(dst, valReg, e->type, e->right.get(), sp);
  }
  if (isSetterCall) {
    uint16_t argBase = fc.allocContig(2);
    fc.emit(OP_MOV, argBase, recv, 0, 0, sp);
    fc.emit(OP_MOV, argBase + 1, dst, 0, 0, sp);
    uint32_t fnIdx = static_cast<uint32_t>(fc.mc.prog.fnIndexById.at(e->target));
    fc.emit(fc.mc.isV3 && fc.mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, fc.allocReg(), argBase, 2, static_cast<int32_t>(fnIdx), sp);
  } else {
    fc.emit(OP_FIELD_SET, dst, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(fc.mc.nextCacheSlot++), sp);
  }
  return dst;
}

uint16_t compileNewExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  const auto *td = fc.mc.prog.findType(e->ownerType.empty() ? e->type : e->ownerType);
  uint16_t scalarF = 1, refF = 0;
  int32_t typeId = 1;
  std::string ctorId = e->target;
  if (td) {
    typeId = td->numericTypeId;
    if (ctorId.empty()) ctorId = td->constructorId;
    auto tit = fc.mc.typeTableIndexById.find(td->id);
    if (tit != fc.mc.typeTableIndexById.end()) {
      scalarF = fc.mc.typeTable[tit->second].scalarFields;
      refF = fc.mc.typeTable[tit->second].refFields;
    }
  }
  fc.emit(OP_NEW_OBJ, dst, scalarF, refF, typeId, sp);
  auto fit = fc.mc.prog.fnIndexById.find(ctorId);
  if (fit != fc.mc.prog.fnIndexById.end()) {
    uint16_t argCount = static_cast<uint16_t>(1 + e->args.size());
    uint16_t argBase = fc.allocContig(argCount);
    fc.emit(OP_MOV, argBase, dst, 0, 0, sp);
    for (size_t i = 0; i < e->args.size(); ++i) {
      fc.compileExpr(e->args[i].get(), argBase + 1 + static_cast<uint16_t>(i));
    }
    uint16_t tmpRet = fc.allocReg();
    fc.emit(fc.mc.isV3 && fc.mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT,
            tmpRet, argBase, argCount, static_cast<int32_t>(fit->second), sp);
  }
  fc.emit(OP_MARK_INIT, 0, dst, 0, 0, sp);
  return dst;
}

uint16_t compileCallExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  if (e->kind == "call" && e->target == "builtin:assertNever") {
    return fc.compileBuiltinAssertNever(dst, sp);
  }
  auto fit = fc.mc.prog.fnIndexById.find(e->target);
  if (fit == fc.mc.prog.fnIndexById.end()) {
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
        fc.error = "[unified-bc-call] empty extern host function name in target: " + e->target;
        fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        return dst;
      }
      if (!fc.mc.isV3) {
        fc.error = "[unified-bc-call] extern host call '" + hostName + "' requires bytecode v3";
        fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        return dst;
      }
      uint32_t nameStrIdx = fc.mc.internStrUtf8(hostName);
      uint16_t argc = static_cast<uint16_t>(e->args.size());
      uint16_t argBase = (argc > 0) ? fc.allocContig(argc) : 0;
      for (uint16_t i = 0; i < argc; ++i) {
        uint16_t v = fc.compileExpr(e->args[i].get());
        fc.emitValueCloneIfNeeded(static_cast<uint16_t>(argBase + i), v,
                                  e->args[i] ? e->args[i]->type : "", e->args[i].get(), sp);
      }
      fc.emit(OP_CALL_HOST, dst, argBase, argc, static_cast<int32_t>(nameStrIdx), sp);
      return dst;
    }
    fc.error = "[unified-bc-call] unresolved call target: " + e->target;
    fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  const auto &calleeFn = fc.mc.prog.functions[fit->second];
  if (e->kind == "call" && fc.mc.fnExpectsEnvParam(calleeFn)) {
    uint16_t userArgc = static_cast<uint16_t>(e->args.size());
    uint16_t callUserArgc = std::max<uint16_t>(userArgc, static_cast<uint16_t>(calleeFn.params.size()));
    uint16_t argBase = fc.allocContig(static_cast<uint16_t>(1 + callUserArgc));
    for (uint16_t i = 0; i < userArgc; ++i) {
      uint16_t v = fc.compileExpr(e->args[i].get());
      fc.emitValueCloneIfNeeded(static_cast<uint16_t>(argBase + 1 + i), v,
                                e->args[i] ? e->args[i]->type : "", e->args[i].get(), sp);
    }
    for (uint16_t i = userArgc; i < callUserArgc; ++i) {
      fc.emit(OP_CONST_UNDEF, static_cast<uint16_t>(argBase + 1 + i), 0, 0, 0, sp);
    }
    uint16_t envReg = fc.resolveEnvRegForCallee(calleeFn, sp);
    fc.emit(OP_MAKE_CLOSURE, argBase, envReg, 0, static_cast<int32_t>(fit->second), sp);
    fc.emit(OP_CALL_INDIRECT, dst, argBase, callUserArgc, 0, sp);
    return dst;
  }
  bool hasRecv = (e->kind == "super_method" && e->receiver != nullptr);
  uint16_t argc = static_cast<uint16_t>(e->args.size() + (hasRecv ? 1 : 0));
  uint16_t argBase = fc.allocContig(argc);
  uint16_t pos = 0;
  if (hasRecv) fc.compileExpr(e->receiver.get(), argBase + pos++);
  for (const auto &a : e->args) {
    uint16_t v = fc.compileExpr(a.get());
    fc.emitValueCloneIfNeeded(argBase + pos++, v, a ? a->type : "", a.get(), sp);
  }
  uint8_t callOp = (fc.mc.isV3 && fc.mc.opts.useHotCalls && e->kind == "call") ? OP_CALL_HOT : OP_CALL_DIRECT;
  fc.emit(callOp, dst, argBase, argc, static_cast<int32_t>(fit->second), sp);
  return dst;
}

uint16_t compileMethodCallExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  uint16_t argc = static_cast<uint16_t>(1 + e->args.size());
  uint16_t argBase = fc.allocContig(argc);
  fc.compileExpr(e->receiver.get(), argBase);
  std::pair<size_t, size_t> optBrs{0, 0};
  if (e->optional) optBrs = fc.emitOptNullCheck(argBase, sp);
  for (size_t i = 0; i < e->args.size(); ++i) {
    uint16_t v = fc.compileExpr(e->args[i].get());
    fc.emitValueCloneIfNeeded(argBase + 1 + static_cast<uint16_t>(i), v, e->args[i] ? e->args[i]->type : "", e->args[i].get(), sp);
  }
  // Check if virtual dispatch is needed across subclasses!
  std::vector<std::pair<int32_t, uint32_t>> overrides;
  if (!e->ownerType.empty() && e->vtableSlot >= 0) {
    std::vector<const HirTypeDecl *> desc;
    fc.mc.collectAllDescendants(e->ownerType, desc);
    for (const auto *d : desc) {
      for (const auto &m : d->methods) {
        if (m.vtableSlot == e->vtableSlot && m.kind == "method") {
          auto fit = fc.mc.prog.fnIndexById.find(m.functionId);
          if (fit != fc.mc.prog.fnIndexById.end()) {
            overrides.push_back({d->numericTypeId, static_cast<uint32_t>(fit->second)});
          }
          break;
        }
      }
    }
  }
  if (fc.mc.isV3 && overrides.size() > 1) {
    fc.emit(OP_CALL_VTABLE, dst, argBase, argc, e->vtableSlot, sp);
  } else if (!fc.mc.isV3 && overrides.size() > 1) {
    // v2 dynamic dispatch chain via `get_type_id`
    uint16_t tidReg = fc.allocReg();
    fc.emit(OP_GET_TYPE_ID, tidReg, argBase, 0, 0, sp);
    std::vector<size_t> doneJumps;
    for (size_t i = 0; i < overrides.size(); ++i) {
      if (i + 1 < overrides.size()) {
        uint16_t cReg = fc.allocReg(), eqReg = fc.allocReg(), neqReg = fc.allocReg();
        fc.emit(OP_CONST_I32, cReg, 0, 0, overrides[i].first, sp);
        fc.emit(OP_STRICT_EQ, eqReg, tidReg, cReg, 0, sp);
        fc.emit(OP_BOOL_NOT, neqReg, eqReg, 0, 0, sp);
        size_t brNext = fc.emit(OP_COND_BR, 0, neqReg, 0, 0, sp);
        fc.emit(OP_CALL_METHOD, dst, argBase, argc, static_cast<int32_t>(overrides[i].second), sp);
        doneJumps.push_back(fc.emit(OP_BR, 0, 0, 0, 0, sp));
        fc.patchJump(brNext, fc.curPc());
      } else {
        fc.emit(OP_CALL_METHOD, dst, argBase, argc, static_cast<int32_t>(overrides[i].second), sp);
      }
    }
    uint32_t endPc = fc.curPc();
    for (size_t j : doneJumps) fc.patchJump(j, endPc);
  } else {
    auto fit = fc.mc.prog.fnIndexById.find(e->target);
    if (fit != fc.mc.prog.fnIndexById.end()) {
      uint8_t op = (fc.mc.isV3 && fc.mc.opts.useHotCalls) ? OP_CALL_HOT : OP_CALL_METHOD;
      fc.emit(op, dst, argBase, argc, static_cast<int32_t>(fit->second), sp);
    } else {
      fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    }
  }
  if (e->optional) fc.finishOptNullCheck(dst, optBrs, sp);
  return dst;
}

uint16_t compileCallIndirectExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  uint16_t argc = static_cast<uint16_t>(e->args.size());
  uint16_t base = fc.allocContig(static_cast<uint16_t>(1 + argc));
  fc.compileExpr(e->receiver ? e->receiver.get() : e->left.get(), base);
  bool isOpt = (e->kind == "opt_call" || e->optional);
  std::pair<size_t, size_t> optBrs{0, 0};
  if (isOpt) optBrs = fc.emitOptNullCheck(base, sp);
  for (uint16_t i = 0; i < argc; ++i) {
    fc.compileExpr(e->args[i].get(), base + 1 + i);
  }
  fc.emit(OP_CALL_INDIRECT, dst, base, argc, 0, sp);
  if (isOpt) fc.finishOptNullCheck(dst, optBrs, sp);
  return dst;
}

uint16_t compileSeqExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  if (e->op.rfind("console.", 0) == 0) {
    int32_t level = (e->op == "console.warn") ? 1
                    : (e->op == "console.error" || e->op == "console.assert") ? 2 : 0;
    uint16_t mark = fc.nextReg;
    if (e->op == "console.assert") {
      size_t argStart = 0;
      size_t brPass = SIZE_MAX;
      if (!e->args.empty()) {
        uint16_t condVal = fc.compileExpr(e->args[0].get());
        brPass = fc.emit(OP_COND_BR, 0, condVal, 0, 0, sp);
        argStart = 1;
      }
      uint16_t msg = fc.allocReg();
      if (argStart >= e->args.size()) {
        fc.emit(OP_CONST_STR, msg, 0, 0, static_cast<int32_t>(fc.mc.internStrUtf8("Assertion failed")), sp);
      } else {
        fc.emit(OP_CONST_STR, msg, 0, 0, static_cast<int32_t>(fc.mc.internStrUtf8("Assertion failed:")), sp);
        uint16_t spStr = fc.allocReg();
        fc.emit(OP_CONST_STR, spStr, 0, 0, static_cast<int32_t>(fc.mc.internStrUtf8(" ")), sp);
        for (size_t i = argStart; i < e->args.size(); ++i) {
          uint16_t av = fc.compileExpr(e->args[i].get());
          uint16_t as = fc.allocReg();
          if (fc.mc.isV3) fc.emit(OP_STR_TO_STRING, as, av, 0, 0, sp);
          else fc.emit(OP_MOV, as, av, 0, 0, sp);
          fc.emit(OP_STR_CONCAT, msg, msg, spStr, 0, sp);
          fc.emit(OP_STR_CONCAT, msg, msg, as, 0, sp);
        }
      }
      fc.emit(OP_CONSOLE_LOG, 0, msg, 0, level, sp);
      if (brPass != SIZE_MAX) fc.patchJump(brPass, fc.curPc());
    } else {
      uint16_t msg = fc.allocReg();
      if (e->args.empty()) {
        fc.emit(OP_CONST_STR, msg, 0, 0, static_cast<int32_t>(fc.mc.internStrUtf8("")), sp);
      } else {
        uint16_t spStr = fc.allocReg();
        if (e->args.size() > 1) {
          fc.emit(OP_CONST_STR, spStr, 0, 0, static_cast<int32_t>(fc.mc.internStrUtf8(" ")), sp);
        }
        for (size_t i = 0; i < e->args.size(); ++i) {
          uint16_t av = fc.compileExpr(e->args[i].get());
          uint16_t as = fc.allocReg();
          if (fc.mc.isV3) fc.emit(OP_STR_TO_STRING, as, av, 0, 0, sp);
          else fc.emit(OP_MOV, as, av, 0, 0, sp);
          if (i == 0) {
            fc.emit(OP_MOV, msg, as, 0, 0, sp);
          } else {
            fc.emit(OP_STR_CONCAT, msg, msg, spStr, 0, sp);
            fc.emit(OP_STR_CONCAT, msg, msg, as, 0, sp);
          }
        }
      }
      fc.emit(OP_CONSOLE_LOG, 0, msg, 0, level, sp);
    }
    fc.nextReg = mark;
    fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->args.empty()) {
    fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
  } else {
    for (size_t i = 0; i < e->args.size(); ++i) {
      fc.compileExpr(e->args[i].get(), (i + 1 == e->args.size()) ? dst : 0xFFFF);
    }
  }
  return dst;
}

uint16_t compileEcsCmdExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  uint16_t mark = fc.nextReg;
  for (const auto &a : e->args) {
    fc.compileExpr(a.get(), 0xFFFF);
  }
  fc.nextReg = mark;
  if (e->op == "spawn") {
    fc.emit(OP_CONST_U64, dst, 0, 0, static_cast<int32_t>(fc.mc.internF64(0ULL)), sp);
  } else {
    fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
  }
  return dst;
}

} // namespace tsfg::unified::bc
