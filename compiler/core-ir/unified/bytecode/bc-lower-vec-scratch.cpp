// SPDX-License-Identifier: MIT
// Bytecode lowering for E1 (`scratch_scope`, `scratch_op`) and E2 (`vec_op`, Vec field reads, `byte_op`).
#include "bc-lower-vec-scratch.h"
#include "../verify-scratch-vec.h"

namespace tsfg::unified::bc {

void compileScratchScopeStmt(FnCompiler &fc, const HirStmt &s) {
  const auto &sp = s.span;
  uint16_t markReg = fc.allocReg();
  fc.emit(OP_SCRATCH_MARK, markReg, 0, 0, 0, sp);

  size_t scopeDepthBefore = fc.spanScopes.size();
  size_t finallyDepthBefore = fc.activeFinallyStack.size();

  std::vector<std::string> lbls;
  if (!s.label.empty()) lbls.push_back(s.label);
  fc.loopStack.push_back({std::move(lbls), {}, {}, finallyDepthBefore, scopeDepthBefore, false});

  fc.activeFinallyStack.push_back({nullptr, scopeDepthBefore, markReg});
  fc.tryScopeDepthStack.push_back(scopeDepthBefore);
  fc.tryOwnedSpansStack.emplace_back();
  fc.tryOwnedByteViewsStack.emplace_back();

  uint32_t tryStart = fc.curPc();
  fc.pushScope();
  if (!s.name.empty()) {
    uint16_t arenaReg = fc.allocReg();
    fc.emit(OP_CONST_UNDEF, arenaReg, 0, 0, 0, sp);
    fc.defineLocal(s.name, arenaReg, "ScratchArena");
  }
  fc.compileStmts(s.body);
  fc.popScope(sp);
  uint32_t tryEnd = fc.curPc();

  std::vector<uint16_t> ownedSpans = std::move(fc.tryOwnedSpansStack.back());
  fc.tryOwnedSpansStack.pop_back();
  std::vector<uint16_t> ownedByteViews = std::move(fc.tryOwnedByteViewsStack.back());
  fc.tryOwnedByteViewsStack.pop_back();
  fc.tryScopeDepthStack.pop_back();
  fc.activeFinallyStack.pop_back();

  // Normal fallthrough path (e.g. void callback or falloff): rewind once then jump past handler.
  fc.emit(OP_SCRATCH_REWIND, 0, markReg, 0, 0, sp);
  size_t brAfter = fc.emit(OP_BR, 0, 0, 0, 0, sp);

  // Exception unwind path: release owned views, rewind arena mark, and rethrow to enclosing catch!
  if (tryEnd > tryStart) {
    uint32_t excPc = fc.curPc();
    fc.out.handlers.push_back({tryStart, tryEnd, excPc, true});
    fc.emitReleaseByteViewsList(ownedByteViews, sp);
    fc.emitReleaseSpansList(ownedSpans, sp);
    uint16_t savedExc = fc.allocReg();
    fc.emit(OP_CATCH_TAKE, savedExc, 0, 0, 0, sp);
    fc.emit(OP_SCRATCH_REWIND, 0, markReg, 0, 0, sp);
    fc.emit(OP_THROW_EXC, 0, savedExc, 0, 0, sp);
  }

  uint32_t afterPc = fc.curPc();
  fc.patchJump(brAfter, afterPc);
  for (size_t bp : fc.loopStack.back().breakPatches) fc.patchJump(bp, afterPc);
  fc.loopStack.pop_back();
}

uint16_t compileScratchOpExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  if (e->op == "alloc_span") {
    int32_t elemKind = scratchElemKindFromType(e->ownerType);
    if (elemKind < 0) {
      fc.error = "r01-scratch-managed-elem: invalid ScratchSpan element type '" + e->ownerType + "'";
      fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      return dst;
    }
    uint16_t lenReg = fc.compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    fc.emit(OP_SCRATCH_ALLOC_SPAN, dst, lenReg, static_cast<uint16_t>(elemKind), 1, sp);
    return dst;
  }
  if (e->op == "alloc_read_span") {
    int32_t elemKind = scratchElemKindFromType(e->ownerType);
    if (elemKind < 0) {
      fc.error = "r01-scratch-managed-elem: invalid ReadScratchSpan element type '" + e->ownerType + "'";
      fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      return dst;
    }
    uint16_t srcReg = fc.compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    fc.emit(OP_SCRATCH_ALLOC_READ_SPAN, dst, srcReg, static_cast<uint16_t>(elemKind), 0, sp);
    return dst;
  }
  if (e->op == "with_scratch_expr") {
    uint16_t markReg = fc.allocReg();
    fc.emit(OP_SCRATCH_MARK, markReg, 0, 0, 0, sp);

    size_t scopeDepthBefore = fc.spanScopes.size();
    fc.activeFinallyStack.push_back({nullptr, scopeDepthBefore, markReg});
    fc.tryScopeDepthStack.push_back(scopeDepthBefore);
    fc.tryOwnedSpansStack.emplace_back();
    fc.tryOwnedByteViewsStack.emplace_back();

    uint32_t tryStart = fc.curPc();
    fc.pushScope();
    if (!e->name.empty()) {
      uint16_t arenaReg = fc.allocReg();
      fc.emit(OP_CONST_UNDEF, arenaReg, 0, 0, 0, sp);
      fc.defineLocal(e->name, arenaReg, "ScratchArena");
    }
    uint16_t r = fc.compileExpr(e->left.get(), dst);
    if (r != dst) fc.emit(OP_MOV, dst, r, 0, 0, sp);
    fc.popScope(sp);
    uint32_t tryEnd = fc.curPc();

    std::vector<uint16_t> ownedSpans = std::move(fc.tryOwnedSpansStack.back());
    fc.tryOwnedSpansStack.pop_back();
    std::vector<uint16_t> ownedByteViews = std::move(fc.tryOwnedByteViewsStack.back());
    fc.tryOwnedByteViewsStack.pop_back();
    fc.tryScopeDepthStack.pop_back();
    fc.activeFinallyStack.pop_back();

    fc.emit(OP_SCRATCH_REWIND, 0, markReg, 0, 0, sp);
    size_t brAfter = fc.emit(OP_BR, 0, 0, 0, 0, sp);

    if (tryEnd > tryStart) {
      uint32_t excPc = fc.curPc();
      fc.out.handlers.push_back({tryStart, tryEnd, excPc, true});
      fc.emitReleaseByteViewsList(ownedByteViews, sp);
      fc.emitReleaseSpansList(ownedSpans, sp);
      uint16_t savedExc = fc.allocReg();
      fc.emit(OP_CATCH_TAKE, savedExc, 0, 0, 0, sp);
      fc.emit(OP_SCRATCH_REWIND, 0, markReg, 0, 0, sp);
      fc.emit(OP_THROW_EXC, 0, savedExc, 0, 0, sp);
    }
    fc.patchJump(brAfter, fc.curPc());
    return dst;
  }
  if (e->op == "with_scratch_call") {
    uint16_t markReg = fc.allocReg();
    fc.emit(OP_SCRATCH_MARK, markReg, 0, 0, 0, sp);

    uint32_t tryStart = fc.curPc();
    if (!e->target.empty() && fc.mc.prog.fnIndexById.count(e->target)) {
      uint32_t fnIdx = static_cast<uint32_t>(fc.mc.prog.fnIndexById.at(e->target));
      const HirFunction &callee = fc.mc.prog.functions[fnIdx];
      bool needsEnv = fc.mc.fnExpectsEnvParam(callee);
      uint16_t argc = static_cast<uint16_t>((needsEnv ? 1 : 0) + (callee.params.empty() ? 0 : 1));
      uint16_t argBase = fc.allocContig(argc > 0 ? argc : 1);
      uint16_t pos = 0;
      if (needsEnv) {
        uint16_t envReg = fc.resolveEnvRegForCallee(callee, sp);
        if (envReg != 0xFFFF) fc.emit(OP_MOV, argBase + pos, envReg, 0, 0, sp);
        else fc.emit(OP_CONST_NULL, argBase + pos, 0, 0, 0, sp);
        pos++;
      }
      if (!callee.params.empty()) {
        fc.emit(OP_CONST_UNDEF, argBase + pos, 0, 0, 0, sp);
        pos++;
      }
      uint8_t callOp = (fc.mc.isV3 && fc.mc.opts.useHotCalls) ? OP_CALL_HOT : OP_CALL_DIRECT;
      fc.emit(callOp, dst, argBase, pos, static_cast<int32_t>(fnIdx), sp);
    } else if (e->receiver) {
      uint16_t cbReg = fc.compileExpr(e->receiver.get());
      uint16_t base = fc.allocContig(2);
      fc.emit(OP_MOV, base, cbReg, 0, 0, sp);
      fc.emit(OP_CONST_UNDEF, base + 1, 0, 0, 0, sp);
      fc.emit(OP_CALL_INDIRECT, dst, base, 1, 0, sp);
    } else {
      fc.error = "r01-scratch-invalid-op: with_scratch_call missing target and receiver";
      fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    }
    uint32_t tryEnd = fc.curPc();

    fc.emit(OP_SCRATCH_REWIND, 0, markReg, 0, 0, sp);
    size_t brAfter = fc.emit(OP_BR, 0, 0, 0, 0, sp);

    if (tryEnd > tryStart) {
      uint32_t excPc = fc.curPc();
      fc.out.handlers.push_back({tryStart, tryEnd, excPc, true});
      uint16_t savedExc = fc.allocReg();
      fc.emit(OP_CATCH_TAKE, savedExc, 0, 0, 0, sp);
      fc.emit(OP_SCRATCH_REWIND, 0, markReg, 0, 0, sp);
      fc.emit(OP_THROW_EXC, 0, savedExc, 0, 0, sp);
    }
    fc.patchJump(brAfter, fc.curPc());
    return dst;
  }
  if (e->op == "scope_mark") {
    fc.emit(OP_SCRATCH_MARK, dst, 0, 0, 0, sp);
    return dst;
  }
  if (e->op == "scope_restore") {
    uint16_t markReg = fc.compileExpr(e->receiver.get());
    fc.emit(OP_SCRATCH_REWIND, 0, markReg, 0, 0, sp);
    fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  if (int32_t wCode = scratchWriteOpCodeFromHir(e->op); wCode >= 0) {
    uint16_t spanR = fc.allocReg();
    uint16_t spanV = fc.compileExpr(e->receiver.get(), spanR);
    if (spanV != spanR) fc.emit(OP_MOV, spanR, spanV, 0, 0, sp);

    uint16_t offR = fc.allocReg();
    uint16_t offV = fc.compileExpr(!e->args.empty() ? e->args[0].get() : nullptr, offR);
    if (offV != offR) fc.emit(OP_MOV, offR, offV, 0, 0, sp);

    uint16_t valR = fc.allocReg();
    uint16_t valV = fc.compileExpr(e->args.size() >= 2 ? e->args[1].get() : nullptr, valR);
    if (valV != valR) fc.emit(OP_MOV, valR, valV, 0, 0, sp);

    uint16_t argBase = fc.allocContig(3);
    fc.emit(OP_MOV, argBase + 0, spanR, 0, 0, sp);
    fc.emit(OP_MOV, argBase + 1, offR, 0, 0, sp);
    fc.emit(OP_MOV, argBase + 2, valR, 0, 0, sp);
    fc.emit(OP_SCRATCH_WRITE, dst, argBase, 3, wCode, sp);
    return dst;
  }

  fc.error = "r05-bytecode-unsupported-expr: unknown scratch_op '" + e->op + "'";
  fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
  return dst;
}

uint16_t compileVecOpExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  int32_t opCode = vecOpCodeFromHir(e->op, e->ownerType);
  if (opCode < 0) {
    fc.error = "r01-vec-invalid-op: unknown vec_op '" + e->op + "' for '" + e->ownerType + "'";
    fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  std::vector<uint16_t> evalRegs;
  evalRegs.reserve(e->args.size());
  for (const auto &a : e->args) {
    uint16_t r = fc.allocReg();
    uint16_t v = fc.compileExpr(a.get(), r);
    if (v != r) fc.emit(OP_MOV, r, v, 0, 0, sp);
    evalRegs.push_back(r);
  }
  uint16_t argc = static_cast<uint16_t>(evalRegs.size());
  uint16_t argBase = argc > 0 ? fc.allocContig(argc) : 0;
  for (uint16_t i = 0; i < argc; ++i) {
    if (evalRegs[i] != argBase + i) {
      fc.emit(OP_MOV, argBase + i, evalRegs[i], 0, 0, sp);
    }
  }
  fc.emit(OP_VEC_OP, dst, argBase, argc, opCode, sp);
  return dst;
}

bool tryCompileVecFieldGet(FnCompiler &fc, const HirExpr *e, uint16_t dst, uint16_t recv,
                           llvm::StringRef recvBaseTy, const HirSpan &sp) {
  int32_t kind = vecKindFromType(!e->ownerType.empty() ? llvm::StringRef(e->ownerType) : recvBaseTy);
  if (kind < 0) return false;
  int32_t fidx = e->fieldIndex;
  if (fidx < 0 || fidx > 3) {
    if (e->name == "x" || e->name == "c0") fidx = 0;
    else if (e->name == "y" || e->name == "c1") fidx = 1;
    else if (e->name == "z" || e->name == "c2") fidx = 2;
    else if (e->name == "w" || e->name == "c3") fidx = 3;
    else fidx = 0;
  }
  fc.emit(OP_VEC_FIELD_GET, dst, recv, static_cast<uint16_t>(fidx), kind, sp);
  return true;
}

uint16_t compileByteOpExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp) {
  if (e->op == "reader_new" || e->op == "writer_new") {
    uint16_t viewReg = fc.compileExpr(e->receiver.get());
    uint16_t isWriter = (e->op == "writer_new") ? 1 : 0;
    fc.emit(OP_BYTE_VIEW_NEW, dst, viewReg, isWriter, 0, sp);
    fc.byteViewScopes.back().push_back(dst);
    for (auto &tryBv : fc.tryOwnedByteViewsStack) tryBv.push_back(dst);
    return dst;
  }
  int32_t code = byteOpCodeFromHir(e->op);
  if (code < 0) {
    fc.error = "r01-binary-invalid-op: unknown byte_op '" + e->op + "'";
    fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
    return dst;
  }
  uint16_t recv = fc.compileExpr(e->receiver.get());
  uint16_t argReg = 0xFFFF;
  if (byteOpTakesArg(code) && !e->args.empty()) {
    argReg = fc.compileExpr(e->args[0].get());
  }
  uint16_t outReg = byteOpHasReturnVal(code) ? dst : 0xFFFF;
  fc.emit(OP_BYTE_OP, outReg, recv, argReg, code, sp);
  if (!byteOpHasReturnVal(code)) {
    fc.emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
  }
  return dst;
}

} // namespace tsfg::unified::bc
