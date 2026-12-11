// SPDX-License-Identifier: MIT
#include "bc-builder.h"
#include "bc-lower-vec-scratch.h"

namespace tsfg::unified::bc {

void FnCompiler::emitStoreToLValue(const HirExpr *lhs, uint16_t valReg, const HirSpan &sp) {
  if (!lhs) return;
  if (lhs->kind == "local") {
    uint16_t r = lookupLocal(lhs->name);
    if (r != 0xFFFF && r != valReg) emit(OP_MOV, r, valReg, 0, 0, sp);
  } else if (lhs->kind == "env_var") {
    emitEnvWrite(valReg, lhs->envDepth, lhs->envSlot, sp);
  } else if (lhs->kind == "global") {
    uint32_t slot = 0;
    if (const auto *g = mc.prog.findGlobal(lhs->target)) slot = static_cast<uint32_t>(g->slotIndex);
    else {
      auto it = mc.staticFieldGlobalSlot.find(lhs->target);
      if (it != mc.staticFieldGlobalSlot.end()) slot = it->second;
    }
    emit(OP_GLOBAL_SET, 0, valReg, 0, static_cast<int32_t>(slot), sp);
  } else if (lhs->kind == "prop_get") {
    uint16_t recv = compileExpr(lhs->receiver.get());
    emit(OP_FIELD_SET, valReg, recv, static_cast<uint16_t>(lhs->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
  } else if (lhs->kind == "elem_get") {
    uint16_t recv = compileExpr(lhs->receiver.get());
    uint16_t idx = compileExpr(!lhs->args.empty() ? lhs->args[0].get() : lhs->right.get());
    if (mc.isV3 && lhs->receiver && isScratchSpanType(stripNullish(lhs->receiver->type))) {
      emit(OP_SCRATCH_SPAN_SET, valReg, recv, idx, 0, sp);
    } else {
      emit(OP_ARRAY_SET, valReg, recv, idx, 0, sp);
    }
  }
}

void FnCompiler::runFinallyDownTo(size_t targetDepth, const HirSpan &sp) {
  size_t releasedDownTo = spanScopes.size();
  for (size_t i = activeFinallyStack.size(); i-- > targetDepth;) {
    const auto &af = activeFinallyStack[i];
    if (af.scopeDepthAtTry < releasedDownTo) {
      for (size_t d = releasedDownTo; d-- > af.scopeDepthAtTry;) {
        if (d < byteViewScopes.size()) emitReleaseByteViewsList(byteViewScopes[d], sp);
        emitReleaseSpansList(spanScopes[d], sp);
      }
      releasedDownTo = af.scopeDepthAtTry;
    }
    if (af.scratchMarkReg != 0xFFFF) {
      emit(OP_SCRATCH_REWIND, 0, af.scratchMarkReg, 0, 0, sp);
    }
    if (af.stmts && !af.stmts->empty()) {
      auto saved = activeFinallyStack;
      activeFinallyStack.resize(i);
      pushScope();
      FnCompiler::compileStmts(*af.stmts);
      popScope(sp);
      activeFinallyStack = std::move(saved);
    }
  }
}

bool FnCompiler::isLoopStmtKind(llvm::StringRef k) {
  return k == "while" || k == "do_while" || k == "for" || k == "for_of" || k == "ecs_for_query";
}

bool FnCompiler::wrapsLoopChain(const HirStmt &s) {
  const HirStmt *cur = &s;
  while (cur->kind == "labeled" && cur->body.size() == 1) {
    cur = &cur->body[0];
    if (isLoopStmtKind(cur->kind)) return true;
  }
  return false;
}

std::vector<std::string> FnCompiler::takeLoopLabels(const std::string &ownLabel) {
  std::vector<std::string> outLabels = std::move(pendingContinueLabels);
  pendingContinueLabels.clear();
  if (!ownLabel.empty()) {
    if (std::find(outLabels.begin(), outLabels.end(), ownLabel) == outLabels.end()) {
      outLabels.push_back(ownLabel);
    }
  }
  return outLabels;
}

void FnCompiler::compileStmt(const HirStmt &s) {
  const auto &sp = s.span;
  if (s.kind != "labeled" && !isLoopStmtKind(s.kind)) {
    pendingContinueLabels.clear();
  }
  if (s.kind == "var") {
    if (s.captured && s.envSlot >= 0) {
      uint16_t stmtMark = nextReg;
      size_t spanCnt = spanScopes.back().size();
      size_t bvCnt = byteViewScopes.back().size();
      uint16_t val = allocReg();
      if (s.expr) {
        uint16_t raw = compileExpr(s.expr.get());
        emitValueCloneIfNeeded(val, raw, s.type, s.expr.get(), sp);
      } else {
        emit(OP_CONST_UNDEF, val, 0, 0, 0, sp);
      }
      emitEnvWrite(val, 0, s.envSlot, sp);
      if (spanScopes.back().size() == spanCnt && byteViewScopes.back().size() == bvCnt) nextReg = stmtMark;
    } else {
      uint16_t r = allocReg();
      uint16_t stmtMark = nextReg;
      size_t spanCnt = spanScopes.back().size();
      size_t bvCnt = byteViewScopes.back().size();
      if (s.expr) {
        uint16_t raw = compileExpr(s.expr.get());
        emitValueCloneIfNeeded(r, raw, s.type, s.expr.get(), sp);
      } else {
        emit(OP_CONST_UNDEF, r, 0, 0, 0, sp);
      }
      if (spanScopes.back().size() == spanCnt && byteViewScopes.back().size() == bvCnt) nextReg = stmtMark;
      defineLocal(s.name, r, s.type);
    }
    return;
  }
  if (s.kind == "expr") {
    uint16_t stmtMark = nextReg;
    size_t spanCnt = spanScopes.back().size();
    size_t bvCnt = byteViewScopes.back().size();
    compileExpr(s.expr.get());
    if (spanScopes.back().size() == spanCnt && byteViewScopes.back().size() == bvCnt) nextReg = stmtMark;
    return;
  }
  if (s.kind == "return") {
    uint16_t retReg = 0xFFFF;
    if (s.expr) {
      retReg = allocReg();
      uint16_t raw = compileExpr(s.expr.get());
      emitValueCloneIfNeeded(retReg, raw, fn.returnType, s.expr.get(), sp);
    }
    FnCompiler::runFinallyDownTo(0, sp);
    emitSpanReleases(sp);
    emit(OP_RET, 0, retReg, 0, 0, sp);
    return;
  }
  if (s.kind == "throw") {
    uint16_t v = compileExpr(s.expr.get());
    size_t targetDepth = tryScopeDepthStack.empty() ? 0 : tryScopeDepthStack.back();
    emitReleaseSpansDownTo(targetDepth, sp);
    emit(OP_THROW_EXC, 0, v, 0, 0, sp);
    return;
  }
  if (s.kind == "block" && s.label.empty()) {
    uint16_t scopeMark = nextReg;
    pushScope();
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    if (tryOwnedSpansStack.empty()) nextReg = scopeMark;
    return;
  }
  if (s.kind == "labeled" && wrapsLoopChain(s)) {
    if (!s.label.empty()) pendingContinueLabels.push_back(s.label);
    FnCompiler::compileStmt(s.body[0]);
    pendingContinueLabels.clear();
    return;
  }
  if (s.kind == "labeled" || (s.kind == "block" && !s.label.empty())) {
    pendingContinueLabels.clear();
    std::vector<std::string> lbls;
    if (!s.label.empty()) lbls.push_back(s.label);
    loopStack.push_back({std::move(lbls), {}, {}, activeFinallyStack.size(), spanScopes.size(), false});
    pushScope();
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    uint32_t endPc = curPc();
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, endPc);
    loopStack.pop_back();
    return;
  }
  if (s.kind == "if") {
    uint16_t condMark = nextReg;
    size_t spanCnt = spanScopes.back().size();
    uint16_t c = compileExpr(s.cond.get());
    uint16_t notC = allocReg();
    emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
    size_t brElse = emit(OP_COND_BR, 0, notC, 0, 0, sp);
    if (spanScopes.back().size() == spanCnt) nextReg = condMark;
    uint16_t thenMark = nextReg;
    pushScope();
    FnCompiler::compileStmts(s.thenStmts);
    popScope(sp);
    if (tryOwnedSpansStack.empty()) nextReg = thenMark;
    if (s.elseStmts.empty()) {
      patchJump(brElse, curPc());
    } else {
      size_t brEnd = emit(OP_BR, 0, 0, 0, 0, sp);
      patchJump(brElse, curPc());
      uint16_t elseMark = nextReg;
      pushScope();
      FnCompiler::compileStmts(s.elseStmts);
      popScope(sp);
      if (tryOwnedSpansStack.empty()) nextReg = elseMark;
      patchJump(brEnd, curPc());
    }
    return;
  }
  if (s.kind == "while") {
    auto loopLabels = takeLoopLabels(s.label);
    loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
    uint32_t headerPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp); // Mandatory loop fuel!
    uint16_t c = compileExpr(s.cond.get());
    uint16_t notC = allocReg();
    emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notC, 0, 0, sp);
    pushScope();
    if (s.freshEnv) emitCloneOwnEnv(sp);
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    for (size_t cp : loopStack.back().continuePatches) patchJump(cp, headerPc);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
    uint32_t exitPc = curPc();
    patchJump(brExit, exitPc);
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
    loopStack.pop_back();
    return;
  }
  if (s.kind == "do_while") {
    auto loopLabels = takeLoopLabels(s.label);
    loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
    uint32_t bodyPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    pushScope();
    if (s.freshEnv) emitCloneOwnEnv(sp);
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    uint32_t condPc = curPc();
    for (size_t cp : loopStack.back().continuePatches) patchJump(cp, condPc);
    uint16_t c = compileExpr(s.cond.get());
    emit(OP_COND_BR, 0, c, 0, static_cast<int32_t>(bodyPc), sp);
    uint32_t exitPc = curPc();
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
    loopStack.pop_back();
    return;
  }
  if (s.kind == "for") {
    auto loopLabels = takeLoopLabels(s.label);
    pushScope();
    if (s.freshEnv) emitCloneOwnEnv(sp);
    if (s.init) compileStmt(*s.init);
    loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
    uint32_t headerPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    size_t brExit = SIZE_MAX;
    if (s.cond) {
      uint16_t c = compileExpr(s.cond.get());
      uint16_t notC = allocReg();
      emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
      brExit = emit(OP_COND_BR, 0, notC, 0, 0, sp);
    }
    pushScope();
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    uint32_t updatePc = curPc();
    for (size_t cp : loopStack.back().continuePatches) patchJump(cp, updatePc);
    if (s.freshEnv) emitCloneOwnEnv(sp);
    if (s.update) compileExpr(s.update.get());
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
    uint32_t exitPc = curPc();
    if (brExit != SIZE_MAX) patchJump(brExit, exitPc);
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
    loopStack.pop_back();
    popScope(sp);
    return;
  }
  if (s.kind == "for_of") {
    auto loopLabels = takeLoopLabels(s.label);
    pushScope();
    uint16_t iter = compileExpr(s.expr.get());
    std::string iterTy = s.expr ? stripNullish(s.expr->type) : "";
    if (mc.isV3 && (isMapType(iterTy) || isSetType(iterTy))) {
      uint16_t snap = allocReg();
      emit(OP_COLLECTION_ENTRIES, snap, iter, 0, isSetType(iterTy) ? 1 : 0, sp);
      iter = snap;
    }
    uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
    emit(OP_ARRAY_LEN, len, iter, 0, 0, sp);
    emit(OP_CONST_I32, idx, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
    uint32_t headerPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    uint16_t cond = allocReg(), notCond = allocReg();
    emit(OP_LT_I32, cond, idx, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    pushScope();
    if (s.freshEnv) emitCloneOwnEnv(sp);
    uint16_t elem = allocReg();
    emit(OP_ARRAY_GET, elem, iter, idx, 0, sp);
    if (s.captured && s.envSlot >= 0) emitEnvWrite(elem, 0, s.envSlot, sp);
    else if (!s.name.empty()) defineLocal(s.name, elem, s.type);
    else if (!s.iterVars.empty()) defineLocal(s.iterVars[0], elem, s.iterTypes.empty() ? "" : s.iterTypes[0]);
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    uint32_t stepPc = curPc();
    for (size_t cp : loopStack.back().continuePatches) patchJump(cp, stepPc);
    emit(OP_ADD_I32, idx, idx, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
    uint32_t exitPc = curPc();
    patchJump(brExit, exitPc);
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
    loopStack.pop_back();
    popScope(sp);
    return;
  }
  if (s.kind == "ecs_for_query") {
    // Chunk iteration loop over ECS query columns!
    auto loopLabels = takeLoopLabels(s.label);
    pushScope();
    uint16_t chunkCtx = lookupLocal(fn.ecsSystem ? fn.ecsSystem->queryParam : "q");
    if (chunkCtx == 0xFFFF) chunkCtx = 0;
    uint16_t len = allocReg(), row = allocReg(), one = allocReg();
    emit(OP_ARRAY_LEN, len, chunkCtx, 0, 0, sp);
    emit(OP_CONST_I32, row, 0, 0, 0, sp);
    emit(OP_CONST_I32, one, 0, 0, 1, sp);
    loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
    uint32_t headerPc = curPc();
    emit(OP_FUEL, 0, 2, 0, 0, sp);
    uint16_t cond = allocReg(), notCond = allocReg();
    emit(OP_LT_I32, cond, row, len, 0, sp);
    emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
    size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
    auto savedEcs = ecsBindings;
    for (size_t i = 0; i < s.iterVars.size(); ++i) {
      std::string compTy = (i < s.iterTypes.size()) ? s.iterTypes[i] : "";
      ecsBindings[s.iterVars[i]] = {static_cast<uint16_t>(i), compTy, chunkCtx, row};
    }
    pushScope();
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    ecsBindings = std::move(savedEcs);
    uint32_t stepPc = curPc();
    for (size_t cp : loopStack.back().continuePatches) patchJump(cp, stepPc);
    emit(OP_ADD_I32, row, row, one, 0, sp);
    emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
    uint32_t exitPc = curPc();
    patchJump(brExit, exitPc);
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
    loopStack.pop_back();
    popScope(sp);
    return;
  }
  if (s.kind == "switch") {
    uint16_t disc = compileExpr(s.expr.get());
    std::vector<std::string> swLabels;
    if (!s.label.empty()) swLabels.push_back(s.label);
    loopStack.push_back({std::move(swLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), false});
    std::vector<size_t> caseBr(s.cases.size(), SIZE_MAX);
    size_t defaultIdx = SIZE_MAX;
    for (size_t i = 0; i < s.cases.size(); ++i) {
      if (!s.cases[i].test) {
        defaultIdx = i;
        continue;
      }
      uint16_t tv = compileExpr(s.cases[i].test.get());
      uint16_t eq = allocReg();
      emitStrictEqNumericSafe(eq, disc, tv, s.expr ? s.expr->type : "", s.cases[i].test->type,
                              false, false, s.cases[i].span);
      caseBr[i] = emit(OP_COND_BR, 0, eq, 0, 0, s.cases[i].span);
    }
    size_t brDefaultOrEnd = emit(OP_BR, 0, 0, 0, 0, sp);
    for (size_t i = 0; i < s.cases.size(); ++i) {
      uint32_t cPc = curPc();
      if (i == defaultIdx) patchJump(brDefaultOrEnd, cPc);
      else if (caseBr[i] != SIZE_MAX) patchJump(caseBr[i], cPc);
      pushScope();
      FnCompiler::compileStmts(s.cases[i].body);
      popScope(sp);
    }
    uint32_t endPc = curPc();
    if (defaultIdx == SIZE_MAX) patchJump(brDefaultOrEnd, endPc);
    for (size_t bp : loopStack.back().breakPatches) patchJump(bp, endPc);
    loopStack.pop_back();
    return;
  }
  if (s.kind == "break" || s.kind == "continue") {
    const bool isCont = (s.kind == "continue");
    size_t idx = SIZE_MAX;
    for (size_t i = loopStack.size(); i-- > 0;) {
      if (isCont && !loopStack[i].canContinue) continue;
      if (!s.label.empty()) {
        if (loopStack[i].hasLabel(s.label)) { idx = i; break; }
      } else {
        idx = i;
        break;
      }
    }
    if (idx != SIZE_MAX) {
      FnCompiler::runFinallyDownTo(loopStack[idx].finallyDepthAtEntry, sp);
      emitReleaseSpansDownTo(loopStack[idx].scopeDepthAtEntry, sp);
      size_t j = emit(OP_BR, 0, 0, 0, 0, sp);
      if (!isCont) loopStack[idx].breakPatches.push_back(j);
      else loopStack[idx].continuePatches.push_back(j);
    } else {
      error = "[unified-bc-cf] unresolved " + s.kind +
              (s.label.empty() ? " target" : (" label '" + s.label + "'"));
    }
    return;
  }
  if (s.kind == "scratch_scope") {
    compileScratchScopeStmt(*this, s);
    return;
  }
  if (s.kind == "try") {
    bool hasFin = !s.finallyBody.empty();
    size_t tryScopeDepth = spanScopes.size();
    if (hasFin) activeFinallyStack.push_back({&s.finallyBody, tryScopeDepth});
    tryScopeDepthStack.push_back(tryScopeDepth);
    tryOwnedSpansStack.emplace_back();
    tryOwnedByteViewsStack.emplace_back();

    uint32_t tryStart = curPc();
    pushScope();
    FnCompiler::compileStmts(s.body);
    popScope(sp);
    uint32_t tryEnd = curPc();

    std::vector<uint16_t> tryBodySpans = std::move(tryOwnedSpansStack.back());
    tryOwnedSpansStack.pop_back();
    std::vector<uint16_t> tryBodyByteViews = std::move(tryOwnedByteViewsStack.back());
    tryOwnedByteViewsStack.pop_back();
    tryScopeDepthStack.pop_back();
    if (hasFin) activeFinallyStack.pop_back();

    // Normal fallthrough from try -> run finally -> jump past handlers!
    if (hasFin) {
      pushScope();
      FnCompiler::compileStmts(s.finallyBody);
      popScope(sp);
    }
    size_t brAfterTry = emit(OP_BR, 0, 0, 0, 0, sp);

    if (s.hasCatch) {
      uint32_t catchPc = curPc();
      if (tryEnd > tryStart) {
        out.handlers.push_back({tryStart, tryEnd, catchPc, false});
      }
      emitReleaseByteViewsList(tryBodyByteViews, sp);
      emitReleaseSpansList(tryBodySpans, sp);
      if (hasFin) activeFinallyStack.push_back({&s.finallyBody, spanScopes.size()});
      if (hasFin) tryScopeDepthStack.push_back(spanScopes.size());
      if (hasFin) tryOwnedSpansStack.emplace_back();
      if (hasFin) tryOwnedByteViewsStack.emplace_back();
      uint32_t catchBodyStart = curPc();
      pushScope();
      uint16_t excReg = allocReg();
      emit(OP_CATCH_TAKE, excReg, 0, 0, 0, sp);
      if (!s.catchVar.empty()) defineLocal(s.catchVar, excReg, s.catchType);
      FnCompiler::compileStmts(s.catchBody);
      popScope(sp);
      uint32_t catchBodyEnd = curPc();
      std::vector<uint16_t> catchBodySpans;
      std::vector<uint16_t> catchBodyByteViews;
      if (hasFin) {
        catchBodySpans = std::move(tryOwnedSpansStack.back());
        tryOwnedSpansStack.pop_back();
        catchBodyByteViews = std::move(tryOwnedByteViewsStack.back());
        tryOwnedByteViewsStack.pop_back();
        tryScopeDepthStack.pop_back();
        activeFinallyStack.pop_back();
      }

      if (hasFin) {
        pushScope();
        FnCompiler::compileStmts(s.finallyBody);
        popScope(sp);
      }
      size_t brAfterCatch = emit(OP_BR, 0, 0, 0, 0, sp);

      if (hasFin && catchBodyEnd > catchBodyStart) {
        uint32_t finHandlerPc = curPc();
        out.handlers.push_back({catchBodyStart, catchBodyEnd, finHandlerPc, true});
        emitReleaseByteViewsList(catchBodyByteViews, sp);
        emitReleaseSpansList(catchBodySpans, sp);
        uint16_t savedExc = allocReg();
        emit(OP_CATCH_TAKE, savedExc, 0, 0, 0, sp);
        pushScope();
        FnCompiler::compileStmts(s.finallyBody);
        popScope(sp);
        emit(OP_THROW_EXC, 0, savedExc, 0, 0, sp);
      }
      uint32_t endPc = curPc();
      patchJump(brAfterTry, endPc);
      patchJump(brAfterCatch, endPc);
    } else if (hasFin) {
      uint32_t finHandlerPc = curPc();
      if (tryEnd > tryStart) {
        out.handlers.push_back({tryStart, tryEnd, finHandlerPc, true});
      }
      emitReleaseByteViewsList(tryBodyByteViews, sp);
      emitReleaseSpansList(tryBodySpans, sp);
      uint16_t savedExc = allocReg();
      emit(OP_CATCH_TAKE, savedExc, 0, 0, 0, sp);
      pushScope();
      FnCompiler::compileStmts(s.finallyBody);
      popScope(sp);
      emit(OP_THROW_EXC, 0, savedExc, 0, 0, sp);
      patchJump(brAfterTry, curPc());
    } else {
      patchJump(brAfterTry, curPc());
    }
    return;
  }
  error = "r05-bytecode-unsupported-stmt: unknown HIR stmt kind '" + s.kind + "'";
}

void FnCompiler::compileStmts(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) compileStmt(s);
}

bool FnCompiler::compile() {
  // 1. Assign parameter registers (`parentEnv` first if this function captures!).
  if (mc.fnExpectsEnvParam(fn)) {
    parentEnvReg = allocReg();
  }
  for (const auto &p : fn.params) {
    uint16_t r = allocReg();
    defineLocal(p.name, r, p.type);
    if (p.name == "this") thisReg = r;
  }
  out.paramCount = nextReg;

  // 2. Entry fuel MUST be at PC 0!
  emit(OP_FUEL, 0, 1, 0, 0, fn.span);

  // 3. Allocate lexical closure environment if `needsEnv`.
  if (fn.needsEnv) {
    ownEnvReg = allocReg();
    uint16_t slotCount = static_cast<uint16_t>(std::max<size_t>(fn.ownEnvSlots.size(), 1));
    if (mc.isV3) {
      emit(OP_ENV_NEW, ownEnvReg, slotCount, parentEnvReg, 0, fn.span);
    } else {
      emit(OP_NEW_OBJ, ownEnvReg, static_cast<uint16_t>(1 + slotCount), 0, 9999, fn.span);
      if (parentEnvReg != 0xFFFF) {
        emit(OP_FIELD_SET, parentEnvReg, ownEnvReg, 0, static_cast<int32_t>(mc.nextCacheSlot++), fn.span);
      }
    }
    for (const auto &p : fn.params) {
      if (p.captured && p.envSlot >= 0) {
        uint16_t pr = lookupLocal(p.name);
        emitEnvWrite(pr, 0, p.envSlot, p.span);
      }
    }
  }

  // 4. Lower function body.
  FnCompiler::compileStmts(fn.body);

  // 5. Ensure explicit terminator (also required whenever any branch targets `curPc()`!).
  bool hasBranchToEnd = false;
  const int32_t endTarget = static_cast<int32_t>(out.ops.size());
  for (const auto &ins : out.ops) {
    if ((ins.op == OP_BR || ins.op == OP_COND_BR) && ins.imm32 == endTarget) {
      hasBranchToEnd = true;
      break;
    }
  }
  if (hasBranchToEnd || out.ops.empty() ||
      (out.ops.back().op != OP_RET && out.ops.back().op != OP_THROW_EXC &&
       out.ops.back().op != OP_UNREACHABLE_TRAP)) {
    emitSpanReleases(fn.span);
    uint16_t retReg = (fn.kind == "constructor" && thisReg != 0xFFFF) ? thisReg : 0xFFFF;
    emit(OP_RET, 0, retReg, 0, 0, fn.span);
  }

  out.regCount = std::max<uint16_t>(maxReg, 1);
  // Mark all registers up to 64 as potentially ref-traceable via runtime value tags.
  out.refRegMask = (out.regCount >= 64) ? ~0ULL : ((1ULL << out.regCount) - 1ULL);
  return error.empty();
}

} // namespace tsfg::unified::bc
