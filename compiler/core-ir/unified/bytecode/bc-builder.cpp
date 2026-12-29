// SPDX-License-Identifier: MIT
#include "bc-builder.h"
#include "../coro-liveness.h"

namespace tsfg::unified::bc {

void ModuleCompiler::scanEnvAndClosuresInExpr(const HirExpr *e, uint32_t &maxDepth,
                                     std::vector<std::string> &childIds) {
  if (!e) return;
  if (e->kind == "env_var" && e->envDepth > 0) {
    maxDepth = std::max<uint32_t>(maxDepth, static_cast<uint32_t>(e->envDepth));
  }
  if ((e->kind == "closure" || e->kind == "fn_ref" || e->kind == "call" ||
       (e->kind == "scratch_op" && e->op == "with_scratch_call")) && !e->target.empty()) {
    childIds.push_back(e->target);
  }
  ModuleCompiler::scanEnvAndClosuresInExpr(e->left.get(), maxDepth, childIds);
  ModuleCompiler::scanEnvAndClosuresInExpr(e->right.get(), maxDepth, childIds);
  ModuleCompiler::scanEnvAndClosuresInExpr(e->cond.get(), maxDepth, childIds);
  ModuleCompiler::scanEnvAndClosuresInExpr(e->thenExpr.get(), maxDepth, childIds);
  ModuleCompiler::scanEnvAndClosuresInExpr(e->elseExpr.get(), maxDepth, childIds);
  ModuleCompiler::scanEnvAndClosuresInExpr(e->receiver.get(), maxDepth, childIds);
  for (const auto &a : e->args) scanEnvAndClosuresInExpr(a.get(), maxDepth, childIds);
  for (const auto &p : e->props) scanEnvAndClosuresInExpr(p.value.get(), maxDepth, childIds);
}

void ModuleCompiler::scanEnvAndClosuresInStmt(const HirStmt &s, uint32_t &maxDepth,
                                     std::vector<std::string> &childIds) {
  ModuleCompiler::scanEnvAndClosuresInExpr(s.expr.get(), maxDepth, childIds);
  if (s.init) scanEnvAndClosuresInStmt(*s.init, maxDepth, childIds);
  ModuleCompiler::scanEnvAndClosuresInExpr(s.cond.get(), maxDepth, childIds);
  ModuleCompiler::scanEnvAndClosuresInExpr(s.update.get(), maxDepth, childIds);
  for (const auto &st : s.thenStmts) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  for (const auto &st : s.elseStmts) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  for (const auto &st : s.body) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  for (const auto &cs : s.cases) {
    ModuleCompiler::scanEnvAndClosuresInExpr(cs.test.get(), maxDepth, childIds);
    for (const auto &st : cs.body) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  }
  for (const auto &st : s.catchBody) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  for (const auto &st : s.finallyBody) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
}

int32_t ModuleCompiler::envHopsFromParent(const HirFunction &caller, const std::string &targetParentId) const {
  if (targetParentId.empty()) return -1;
  int32_t hops = 0;
  std::string cur = caller.parentFnId;
  while (!cur.empty()) {
    if (cur == targetParentId) return hops;
    auto cit = prog.fnIndexById.find(cur);
    if (cit == prog.fnIndexById.end()) return -1;
    const HirFunction &cf = prog.functions[cit->second];
    if (cf.needsEnv) hops++;
    cur = cf.parentFnId;
  }
  return -1;
}

void ModuleCompiler::computeTransitiveEnvParams() {
  const size_t n = prog.functions.size();
  std::vector<uint32_t> maxOuterDepth(n, 0);
  std::vector<std::vector<size_t>> refs(n);
  for (size_t i = 0; i < n; ++i) {
    const auto &fn = prog.functions[i];
    if (!fn.captures.empty()) maxOuterDepth[i] = 1;
    std::vector<std::string> childIds;
    for (const auto &st : fn.body) scanEnvAndClosuresInStmt(st, maxOuterDepth[i], childIds);
    for (const auto &cid : childIds) {
      auto it = prog.fnIndexById.find(cid);
      if (it != prog.fnIndexById.end()) refs[i].push_back(it->second);
    }
    if (!fn.parentFnId.empty()) {
      auto pit = prog.fnIndexById.find(fn.parentFnId);
      if (pit != prog.fnIndexById.end()) refs[pit->second].push_back(i);
    }
  }
  bool changed = true;
  while (changed) {
    changed = false;
    for (size_t i = 0; i < n; ++i) {
      const auto &caller = prog.functions[i];
      for (size_t c : refs[i]) {
        if (maxOuterDepth[c] == 0) continue;
        const auto &target = prog.functions[c];
        uint32_t needed = 0;
        if (target.parentFnId == caller.id) {
          needed = caller.needsEnv ? (maxOuterDepth[c] - 1u) : maxOuterDepth[c];
        } else {
          int32_t hops = envHopsFromParent(caller, target.parentFnId);
          if (hops < 0) continue;
          needed = static_cast<uint32_t>(hops) + maxOuterDepth[c];
          if (needed > n) needed = static_cast<uint32_t>(n);
        }
        if (needed > maxOuterDepth[i]) {
          maxOuterDepth[i] = needed;
          changed = true;
        }
      }
    }
  }
  fnNeedsEnvParam.assign(n, false);
  for (size_t i = 0; i < n; ++i) fnNeedsEnvParam[i] = (maxOuterDepth[i] >= 1u);
}

ModuleCompiler::ModuleCompiler(const HirProgram &p, const BytecodeEmitOptions &o)
    : prog(p), opts(o), isV3(o.wireVersion >= 3) {
  totalGlobals = static_cast<uint32_t>(prog.globals.size());
  for (const auto &g : prog.globals) {
    if (g.slotIndex >= 0 && static_cast<uint32_t>(g.slotIndex) + 1u > totalGlobals) {
      totalGlobals = static_cast<uint32_t>(g.slotIndex) + 1u;
    }
  }
  for (const auto &td : prog.types) {
    if (!td.baseClass.empty()) {
      std::string baseKey = stripGenericTypeKey(td.baseClass);
      if (!baseKey.empty()) subclassesByBase[baseKey].push_back(td.id);
      if (baseKey != td.baseClass) subclassesByBase[td.baseClass].push_back(td.id);
    }
    for (const auto &sf : td.staticFields) {
      staticFieldGlobalSlot[td.id + "#" + sf.name] = totalGlobals++;
    }
  }
  ModuleCompiler::buildTypeTable();
  ModuleCompiler::computeTransitiveEnvParams();
}

uint32_t ModuleCompiler::internF64(uint64_t bits) {
  auto it = f64PoolMap.find(bits);
  if (it != f64PoolMap.end()) return it->second;
  uint32_t idx = static_cast<uint32_t>(f64Pool.size());
  f64Pool.push_back(bits);
  f64PoolMap[bits] = idx;
  return idx;
}

uint32_t ModuleCompiler::internStr(const std::vector<uint16_t> &units) {
  auto it = strPoolMap.find(units);
  if (it != strPoolMap.end()) return it->second;
  uint32_t idx = static_cast<uint32_t>(strPool.size());
  strPool.push_back(units);
  strPoolMap[units] = idx;
  return idx;
}

uint32_t ModuleCompiler::internStrUtf8(llvm::StringRef s) { return internStr(utf8ToUtf16(s)); }

uint16_t ModuleCompiler::internDebugFile(llvm::StringRef file) {
  if (file.empty()) return 0xFFFF;
  std::string key = file.str();
  auto it = debugFileMap.find(key);
  if (it != debugFileMap.end()) return it->second;
  if (debugFiles.size() >= 65534u) return 0xFFFF;
  uint16_t idx = static_cast<uint16_t>(debugFiles.size());
  debugFiles.push_back(key);
  debugFileMap[std::move(key)] = idx;
  return idx;
}

void ModuleCompiler::buildTypeTable() {
  for (const auto &td : prog.types) {
    RawTypeEntry te;
    te.numericTypeId = static_cast<uint32_t>(td.numericTypeId);
    if (td.kind == "class") te.kind = 0;
    else if (td.kind == "value") te.kind = 1;
    else if (td.kind == "component") te.kind = 2;
    else if (td.kind == "tuple") te.kind = 4;
    else te.kind = 3;

    uint16_t maxFieldCount = static_cast<uint16_t>(td.fields.size());
    for (const auto &f : td.fields) {
      if (static_cast<uint16_t>(f.index + 1) > maxFieldCount) {
        maxFieldCount = static_cast<uint16_t>(f.index + 1);
      }
    }
    uint16_t scalarCount = 0;
    uint16_t refCount = 0;
    for (const auto &f : td.fields) {
      if (isManagedRefType(f.type, prog)) refCount++;
      else scalarCount++;
    }
    if (scalarCount + refCount < maxFieldCount) {
      scalarCount = maxFieldCount - refCount;
    }
    if (scalarCount + refCount == 0) scalarCount = 1;
    te.scalarFields = scalarCount;
    te.refFields = refCount;

    int maxSlot = -1;
    for (const auto &m : td.methods) {
      if (m.kind == "method" && m.vtableSlot > maxSlot) maxSlot = m.vtableSlot;
    }
    if (maxSlot >= 0) {
      te.vtableFnIndices.assign(static_cast<size_t>(maxSlot + 1), 0xFFFFFFFFu);
      for (const auto &m : td.methods) {
        if (m.kind != "method" || m.vtableSlot < 0) continue;
        auto fit = prog.fnIndexById.find(m.functionId);
        if (fit != prog.fnIndexById.end()) {
          te.vtableFnIndices[static_cast<size_t>(m.vtableSlot)] = static_cast<uint32_t>(fit->second);
        }
      }
    }
    typeTableIndexById[td.id] = static_cast<uint32_t>(typeTable.size());
    typeTable.push_back(std::move(te));
  }
}

void ModuleCompiler::collectAllDescendants(const std::string &typeId, std::vector<const HirTypeDecl *> &out) const {
  if (const auto *td = prog.findType(typeId)) out.push_back(td);
  auto it = subclassesByBase.find(typeId);
  if (it != subclassesByBase.end()) {
    for (const auto &subId : it->second) collectAllDescendants(subId, out);
  }
}

bool ModuleCompiler::fnExpectsEnvParam(const HirFunction &fn) const {
  auto it = prog.fnIndexById.find(fn.id);
  if (it != prog.fnIndexById.end() && it->second < fnNeedsEnvParam.size()) {
    return fnNeedsEnvParam[it->second];
  }
  return !fn.captures.empty();
}

FnCompiler::FnCompiler(ModuleCompiler &m, const HirFunction &f) : mc(m), fn(f) {
  out.functionId = digestOrHash32(f.id);
  out.isExported = f.exported;
  out.name = f.name;
  out.sigHash = digestOrHash32(f.signatureHash.empty() ? f.signatureKey : f.signatureHash);
  out.effectHash = digestOrHash32(f.effectHash.empty() ? f.id + ":eff" : f.effectHash);
  out.captureLayoutHash = digestOrHash32(f.captureLayoutHash.empty() ? f.id + ":cap" : f.captureLayoutHash);
  llvm::StringRef initFile = !f.span.file.empty() ? llvm::StringRef(f.span.file) : llvm::StringRef(mc.prog.rootFile);
  if (!initFile.empty()) {
    lastDebugFileId = mc.internDebugFile(initFile);
    if (!f.span.file.empty() || f.span.end > f.span.start || f.span.startLine > 0 || f.span.startCol > 0) {
      lastDebugLine = static_cast<uint32_t>(f.span.startLine >= 0 ? f.span.startLine + 1 : 0);
      lastDebugCol = static_cast<uint32_t>(f.span.startCol >= 0 ? f.span.startCol + 1 : 0);
    }
  }
  scopes.emplace_back();
  spanScopes.emplace_back();
  byteViewScopes.emplace_back();
}

uint16_t FnCompiler::allocReg() {
  if (nextReg >= 510) {
    error = "[unified-bc-regs] register limit (512) exceeded in function '" + fn.name + "'";
    return 510;
  }
  uint16_t r = nextReg++;
  if (nextReg > maxReg) maxReg = nextReg;
  return r;
}

uint16_t FnCompiler::allocContig(uint16_t count) {
  if (count == 0) return nextReg;
  // Avoid reusing previously typed/ref-capable temp windows while keeping ample headroom
  // under Inst8's <= 255 ceiling for VM splitPolymorphicScalarWebs.
  if (nextReg < 192 && nextReg + count <= 192) {
    uint16_t cand = nextReg;
    while (cand + count <= 192) {
      bool clean = true;
      for (uint16_t k = 0; k < count; ++k) {
        if (regBankUsed[cand + k] != 0) {
          cand = static_cast<uint16_t>(cand + k + 1);
          clean = false;
          break;
        }
      }
      if (clean) {
        nextReg = static_cast<uint16_t>(cand + count);
        if (nextReg > maxReg) maxReg = nextReg;
        return cand;
      }
    }
  }
  if (nextReg + count >= 510) {
    error = "[unified-bc-regs] register limit (512) exceeded in function '" + fn.name + "'";
    return 0;
  }
  uint16_t base = nextReg;
  nextReg += count;
  if (nextReg > maxReg) maxReg = nextReg;
  return base;
}

size_t FnCompiler::emit(uint8_t op, uint16_t dst, uint16_t a, uint16_t b, int32_t imm32, const HirSpan &sp) {
  RawOp ro;
  ro.op = op;
  ro.dst = dst;
  ro.a = a;
  ro.b = b;
  ro.imm32 = imm32;
  ro.start = sp.start >= 0 ? static_cast<uint32_t>(sp.start) : 0;
  ro.end = (sp.end > sp.start) ? static_cast<uint32_t>(sp.end) : ro.start + 1;
  if (!sp.file.empty() || sp.end > sp.start || sp.startLine > 0 || sp.startCol > 0) {
    llvm::StringRef fileRef = !sp.file.empty()
                                  ? llvm::StringRef(sp.file)
                                  : (!fn.span.file.empty() ? llvm::StringRef(fn.span.file)
                                                           : llvm::StringRef(mc.prog.rootFile));
    uint16_t fid = mc.internDebugFile(fileRef);
    if (fid != 0xFFFF) {
      lastDebugFileId = fid;
      lastDebugLine = static_cast<uint32_t>(sp.startLine >= 0 ? sp.startLine + 1 : 0);
      lastDebugCol = static_cast<uint32_t>(sp.startCol >= 0 ? sp.startCol + 1 : 0);
    }
  }
  ro.debugFileId = lastDebugFileId;
  ro.debugLine = lastDebugLine;
  ro.debugCol = lastDebugCol;
  size_t idx = out.ops.size();
  out.ops.push_back(ro);
  recordEmitRegBank(op, dst, a);
  return idx;
}

void FnCompiler::patchJump(size_t opIdx, uint32_t targetPc) {
  out.ops[opIdx].imm32 = static_cast<int32_t>(targetPc);
}

void FnCompiler::pushScope() {
  scopes.emplace_back();
  spanScopes.emplace_back();
  byteViewScopes.emplace_back();
}
void FnCompiler::popScope(const HirSpan &sp) {
  if (byteViewScopes.size() > 1) {
    FnCompiler::emitReleaseByteViewsList(byteViewScopes.back(), sp);
    byteViewScopes.pop_back();
  }
  if (spanScopes.size() > 1) {
    FnCompiler::emitReleaseSpansList(spanScopes.back(), sp);
    spanScopes.pop_back();
  }
  if (scopes.size() > 1) scopes.pop_back();
}

uint16_t FnCompiler::lookupLocal(const std::string &name) const {
  for (auto it = scopes.rbegin(); it != scopes.rend(); ++it) {
    auto f = it->find(name);
    if (f != it->end()) return f->second;
  }
  return 0xFFFF;
}

void FnCompiler::defineLocal(const std::string &name, uint16_t reg, const std::string &ty) {
  scopes.back()[name] = reg;
  localTypes[name] = ty;
  if (inlineFrames.empty() && reg < 512) out.isNamedLocal[reg] = 1;
}

uint16_t FnCompiler::currentClosureEnvReg() const {
  if (ownEnvReg != 0xFFFF) return ownEnvReg;
  return parentEnvReg;
}

uint16_t FnCompiler::resolveEnvRegForCallee(const HirFunction &calleeFn, const HirSpan &sp) {
  if (!mc.fnExpectsEnvParam(calleeFn)) return 0xFFFF;
  if (calleeFn.parentFnId == fn.id) {
    return FnCompiler::currentClosureEnvReg();
  }
  if (parentEnvReg == 0xFFFF) return currentClosureEnvReg();
  uint16_t cur = parentEnvReg;
  int32_t hops = mc.envHopsFromParent(fn, calleeFn.parentFnId);
  if (mc.isV3) {
    if (hops > 0) {
      uint16_t next = allocReg();
      FnCompiler::emit(OP_ENV_GET, next, cur, static_cast<uint16_t>(hops), -1, sp);
      cur = next;
    }
  } else {
    for (int32_t h = 0; h < hops; ++h) {
      uint16_t next = allocReg();
      FnCompiler::emit(OP_FIELD_GET, next, cur, 0, static_cast<int32_t>(mc.nextCacheSlot++), sp);
      cur = next;
    }
  }
  return cur;
}

void FnCompiler::emitEnvRead(uint16_t dst, int32_t envDepth, int32_t envSlot, const HirSpan &sp) {
  if (mc.isV3) {
    if (envDepth == 0) {
      FnCompiler::emit(OP_ENV_GET, dst, ownEnvReg, 0, envSlot, sp);
    } else {
      FnCompiler::emit(OP_ENV_GET, dst, parentEnvReg, static_cast<uint16_t>(envDepth - 1), envSlot, sp);
    }
    return;
  }
  // v2 compatibility: env is an object with parent at field 0, slots at field 1 + slotIdx
  uint16_t cur = (envDepth == 0) ? ownEnvReg : parentEnvReg;
  for (int32_t hop = 1; hop < envDepth; ++hop) {
    uint16_t next = allocReg();
    FnCompiler::emit(OP_FIELD_GET, next, cur, 0, static_cast<int32_t>(mc.nextCacheSlot++), sp);
    cur = next;
  }
  FnCompiler::emit(OP_FIELD_GET, dst, cur, static_cast<uint16_t>(1 + envSlot), static_cast<int32_t>(mc.nextCacheSlot++), sp);
}

void FnCompiler::emitEnvWrite(uint16_t valReg, int32_t envDepth, int32_t envSlot, const HirSpan &sp) {
  if (mc.isV3) {
    if (envDepth == 0) {
      FnCompiler::emit(OP_ENV_SET, valReg, ownEnvReg, 0, envSlot, sp);
    } else {
      FnCompiler::emit(OP_ENV_SET, valReg, parentEnvReg, static_cast<uint16_t>(envDepth - 1), envSlot, sp);
    }
    return;
  }
  uint16_t cur = (envDepth == 0) ? ownEnvReg : parentEnvReg;
  for (int32_t hop = 1; hop < envDepth; ++hop) {
    uint16_t next = allocReg();
    FnCompiler::emit(OP_FIELD_GET, next, cur, 0, static_cast<int32_t>(mc.nextCacheSlot++), sp);
    cur = next;
  }
  FnCompiler::emit(OP_FIELD_SET, valReg, cur, static_cast<uint16_t>(1 + envSlot), static_cast<int32_t>(mc.nextCacheSlot++), sp);
}

void FnCompiler::emitCloneOwnEnv(const HirSpan &sp) {
  if (ownEnvReg == 0xFFFF) return;
  uint16_t slotCount = static_cast<uint16_t>(std::max<size_t>(1, fn.ownEnvSlots.size()));
  uint16_t newEnv = allocReg();
  if (mc.isV3) {
    FnCompiler::emit(OP_ENV_NEW, newEnv, slotCount, parentEnvReg != 0xFFFF ? parentEnvReg : 0, parentEnvReg != 0xFFFF ? 1 : 0, sp);
  } else {
    FnCompiler::emit(OP_NEW_OBJ, newEnv, static_cast<uint16_t>(slotCount + 1), static_cast<uint16_t>(slotCount + 1), 0, sp);
    if (parentEnvReg != 0xFFFF) {
      FnCompiler::emit(OP_FIELD_SET, parentEnvReg, newEnv, 0, static_cast<int32_t>(mc.nextCacheSlot++), sp);
    }
  }
  uint16_t tmp = allocReg();
  for (uint16_t k = 0; k < static_cast<uint16_t>(fn.ownEnvSlots.size()); ++k) {
    FnCompiler::emitEnvRead(tmp, 0, k, sp);
    if (mc.isV3) {
      FnCompiler::emit(OP_ENV_SET, tmp, newEnv, 0, k, sp);
    } else {
      FnCompiler::emit(OP_FIELD_SET, tmp, newEnv, static_cast<uint16_t>(k + 1), static_cast<int32_t>(mc.nextCacheSlot++), sp);
    }
  }
  FnCompiler::emit(OP_MOV, ownEnvReg, newEnv, 0, 0, sp);
}

// Emit short-circuit check for logical assignments (`||=`, `&&=`, `??=`).
// Returns jump patch indices that jump to `donePc` (skipping RHS evaluation and store).
std::vector<size_t> FnCompiler::emitLogicalAssignSkipCheck(const std::string &op, uint16_t curReg, const HirSpan &sp) {
  std::vector<size_t> skipJumps;
  if (op == "||=") {
    skipJumps.push_back(emit(OP_COND_BR, 0, curReg, 0, 0, sp));
  } else if (op == "&&=") {
    uint16_t notCur = allocReg();
    FnCompiler::emit(OP_BOOL_NOT, notCur, curReg, 0, 0, sp);
    skipJumps.push_back(emit(OP_COND_BR, 0, notCur, 0, 0, sp));
  } else if (op == "??" "=") {
    uint16_t uReg = allocReg(), nReg = allocReg(), isU = allocReg(), isN = allocReg();
    FnCompiler::emit(OP_CONST_UNDEF, uReg, 0, 0, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, isU, curReg, uReg, 0, sp);
    size_t brEval1 = emit(OP_COND_BR, 0, isU, 0, 0, sp);
    FnCompiler::emit(OP_CONST_NULL, nReg, 0, 0, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, isN, curReg, nReg, 0, sp);
    size_t brEval2 = emit(OP_COND_BR, 0, isN, 0, 0, sp);
    skipJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
    uint32_t evalPc = curPc();
    FnCompiler::patchJump(brEval1, evalPc);
    FnCompiler::patchJump(brEval2, evalPc);
  }
  return skipJumps;
}

void FnCompiler::emitValueCloneIfNeeded(uint16_t dst, uint16_t src, const std::string &type, const HirExpr *srcExpr, const HirSpan &sp) {
  if (srcExpr && (srcExpr->kind == "null" || srcExpr->kind == "undef")) {
    if (dst != src) FnCompiler::emit(OP_MOV, dst, src, 0, 0, sp);
    return;
  }
  if (valueTypeNeedsDefensiveClone(type, srcExpr, mc.prog)) {
    FnCompiler::emit(OP_CLONE_OBJ, dst, src, 0, 0, sp);
  } else if (dst != src) {
    FnCompiler::emit(OP_MOV, dst, src, 0, 0, sp);
  }
}

void FnCompiler::emitIntTagWrapIfNeeded(uint16_t reg, llvm::StringRef type, const HirSpan &sp) {
  int32_t w = intWrapImmForType(type);
  if (w != 0) emit(OP_INT_WRAP, reg, reg, 0, w, sp);
  else if (type == "u32") emit(OP_INT_WRAP, reg, reg, 0, -32, sp);
  else if (type == "u64" || type == "usize") emit(OP_INT_WRAP, reg, reg, 0, -64, sp);
}

void FnCompiler::emitSubIntWrapIfNeeded(uint16_t reg, llvm::StringRef type, const HirSpan &sp) {
  int32_t w = intWrapImmForType(type);
  if (w != 0) emit(OP_INT_WRAP, reg, reg, 0, w, sp);
}

void FnCompiler::emitReleaseSpansList(const std::vector<uint16_t> &regs, const HirSpan &sp) {
  for (auto it = regs.rbegin(); it != regs.rend(); ++it) {
    FnCompiler::emit(OP_SPAN_RELEASE, 0, *it, 0, 0, sp);
  }
}

void FnCompiler::emitReleaseByteViewsList(const std::vector<uint16_t> &regs, const HirSpan &sp) {
  for (auto it = regs.rbegin(); it != regs.rend(); ++it) {
    FnCompiler::emit(OP_BYTE_VIEW_RELEASE, 0, *it, 0, 0, sp);
  }
}

void FnCompiler::emitReleaseSpansDownTo(size_t targetScopeDepth, const HirSpan &sp) {
  for (size_t d = spanScopes.size(); d-- > targetScopeDepth;) {
    if (d < byteViewScopes.size()) FnCompiler::emitReleaseByteViewsList(byteViewScopes[d], sp);
    FnCompiler::emitReleaseSpansList(spanScopes[d], sp);
  }
}

void FnCompiler::emitSpanReleases(const HirSpan &sp) {
  FnCompiler::emitReleaseSpansDownTo(0, sp);
}

std::pair<size_t, size_t> FnCompiler::emitOptNullCheck(uint16_t recvReg, const HirSpan &sp) {
  uint16_t uR = allocReg(), nR = allocReg(), eqU = allocReg(), eqN = allocReg();
  FnCompiler::emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
  FnCompiler::emit(OP_STRICT_EQ, eqU, recvReg, uR, 0, sp);
  size_t brNull1 = emit(OP_COND_BR, 0, eqU, 0, 0, sp);
  FnCompiler::emit(OP_CONST_NULL, nR, 0, 0, 0, sp);
  FnCompiler::emit(OP_STRICT_EQ, eqN, recvReg, nR, 0, sp);
  size_t brNull2 = emit(OP_COND_BR, 0, eqN, 0, 0, sp);
  return {brNull1, brNull2};
}

void FnCompiler::finishOptNullCheck(uint16_t dst, std::pair<size_t, size_t> brs, const HirSpan &sp) {
  size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
  uint32_t nullPc = curPc();
  FnCompiler::patchJump(brs.first, nullPc);
  FnCompiler::patchJump(brs.second, nullPc);
  FnCompiler::emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
  FnCompiler::patchJump(brDone, curPc());
}

void FnCompiler::emitStringIndexBoundsChecked(uint16_t dst, uint16_t strReg, uint16_t idxReg, const HirSpan &sp) {
  // OP_STR_CHAR_CODE_AT enforces exact `0 <= idx < str.length` -> `r01-t-bounds`.
  uint16_t chk = allocReg();
  FnCompiler::emit(OP_STR_CHAR_CODE_AT, chk, strReg, idxReg, 0, sp);
  uint16_t one = allocReg(), endIdx = allocReg();
  FnCompiler::emit(OP_CONST_I32, one, 0, 0, 1, sp);
  FnCompiler::emit(OP_ADD_I32, endIdx, idxReg, one, 0, sp);
  FnCompiler::emit(OP_STR_SLICE, dst, strReg, idxReg, static_cast<int32_t>(endIdx), sp);
}

void FnCompiler::emitToF64Reg(uint16_t dst, uint16_t src, const HirSpan &sp) {
  if (mc.isV3) {
    FnCompiler::emit(OP_CONV_SCALAR, dst, src, 0, 9, sp); // checked_to_f64
  } else {
    uint16_t mark = nextReg;
    uint16_t z = allocReg();
    FnCompiler::emit(OP_CONST_F64, z, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
    FnCompiler::emit(OP_ADD_DYN, dst, src, z, 0, sp);
    rewindTempRegs(mark);
  }
}

void FnCompiler::emitIsRuntimeNumber(uint16_t dstBool, uint16_t reg, const HirSpan &sp) {
  uint16_t mark = nextReg;
  if (mc.isV3) {
    uint16_t tyStr = allocReg(), numStr = allocReg();
    FnCompiler::emit(OP_TYPEOF_OP, tyStr, reg, 0, 0, sp);
    FnCompiler::emit(OP_CONST_STR, numStr, 0, 0, static_cast<int32_t>(mc.internStrUtf8("number")), sp);
    FnCompiler::emit(OP_STRICT_EQ, dstBool, tyStr, numStr, 0, sp);
  } else {
    uint16_t z = allocReg(), probe = allocReg();
    FnCompiler::emit(OP_CONST_I32, z, 0, 0, 0, sp);
    FnCompiler::emit(OP_ADD_DYN, probe, reg, z, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, dstBool, probe, reg, 0, sp);
  }
  rewindTempRegs(mark);
}

void FnCompiler::emitStrictEqNumericSafe(uint16_t dst, uint16_t lReg, uint16_t rReg,
                             llvm::StringRef lhsType, llvm::StringRef rhsType,
                             bool isNeq, bool sameValueZero, const HirSpan &sp) {
  uint16_t mark = nextReg;
  if (!needsMixedNumericEq(lhsType, rhsType)) {
    if (!sameValueZero) {
      FnCompiler::emit(OP_STRICT_EQ, dst, lReg, rReg, isNeq ? 1 : 0, sp);
      return;
    }
    FnCompiler::emit(OP_STRICT_EQ, dst, lReg, rReg, 0, sp);
    size_t brDone1 = emit(OP_COND_BR, 0, dst, 0, 0, sp);
    uint16_t lNan = allocReg(), rNan = allocReg(), notLNan = allocReg();
    FnCompiler::emit(OP_STRICT_EQ, lNan, lReg, lReg, 1, sp);
    FnCompiler::emit(OP_BOOL_NOT, notLNan, lNan, 0, 0, sp);
    size_t brDone2 = emit(OP_COND_BR, 0, notLNan, 0, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, rNan, rReg, rReg, 1, sp);
    FnCompiler::emit(OP_MOV, dst, rNan, 0, 0, sp);
    uint32_t donePc = curPc();
    FnCompiler::patchJump(brDone1, donePc);
    FnCompiler::patchJump(brDone2, donePc);
    if (isNeq) emit(OP_BOOL_NOT, dst, dst, 0, 0, sp);
    rewindTempRegs(mark);
    return;
  }

  if (isAllSmallNumericType(lhsType) && isAllSmallNumericType(rhsType)) {
    uint16_t lf = lReg;
    if (lhsType != "f64" && lhsType != "number") {
      lf = allocReg();
      FnCompiler::emitToF64Reg(lf, lReg, sp);
    }
    uint16_t rf = rReg;
    if (rhsType != "f64" && rhsType != "number") {
      rf = allocReg();
      FnCompiler::emitToF64Reg(rf, rReg, sp);
    }
    if (!sameValueZero) {
      FnCompiler::emit(OP_STRICT_EQ, dst, lf, rf, isNeq ? 1 : 0, sp);
      rewindTempRegs(mark);
      return;
    }
    FnCompiler::emit(OP_STRICT_EQ, dst, lf, rf, 0, sp);
    size_t brDone1 = emit(OP_COND_BR, 0, dst, 0, 0, sp);
    uint16_t lNan = allocReg(), notLNan = allocReg();
    FnCompiler::emit(OP_STRICT_EQ, lNan, lf, lf, 1, sp);
    FnCompiler::emit(OP_BOOL_NOT, notLNan, lNan, 0, 0, sp);
    size_t brDone2 = emit(OP_COND_BR, 0, notLNan, 0, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, dst, rf, rf, 1, sp);
    uint32_t donePc = curPc();
    FnCompiler::patchJump(brDone1, donePc);
    FnCompiler::patchJump(brDone2, donePc);
    if (isNeq) emit(OP_BOOL_NOT, dst, dst, 0, 0, sp);
    rewindTempRegs(mark);
    return;
  }

  // General union / nullable / dynamic numeric-safe equality:
  // 1. Same-tag fast check (handles null===null, undef===undef, string, ref, exact same numeric tag).
  FnCompiler::emit(OP_STRICT_EQ, dst, lReg, rReg, 0, sp);
  std::vector<size_t> doneJumps;
  doneJumps.push_back(emit(OP_COND_BR, 0, dst, 0, 0, sp));
  // 2. SameValueZero NaN check (only when requested).
  if (sameValueZero) {
    uint16_t lNan = allocReg(), notLNan = allocReg(), rNan = allocReg();
    FnCompiler::emit(OP_STRICT_EQ, lNan, lReg, lReg, 1, sp);
    FnCompiler::emit(OP_BOOL_NOT, notLNan, lNan, 0, 0, sp);
    size_t brNotBothNan = emit(OP_COND_BR, 0, notLNan, 0, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, rNan, rReg, rReg, 1, sp);
    FnCompiler::emit(OP_MOV, dst, rNan, 0, 0, sp);
    doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
    FnCompiler::patchJump(brNotBothNan, curPc());
  }
  // 3. Cross-tag numeric comparison ONLY when BOTH operands are runtime numbers!
  if (!isAllSmallNumericType(lhsType)) {
    uint16_t isNumL = allocReg(), notNumL = allocReg();
    FnCompiler::emitIsRuntimeNumber(isNumL, lReg, sp);
    FnCompiler::emit(OP_BOOL_NOT, notNumL, isNumL, 0, 0, sp);
    doneJumps.push_back(emit(OP_COND_BR, 0, notNumL, 0, 0, sp));
  }
  if (!isAllSmallNumericType(rhsType)) {
    uint16_t isNumR = allocReg(), notNumR = allocReg();
    FnCompiler::emitIsRuntimeNumber(isNumR, rReg, sp);
    FnCompiler::emit(OP_BOOL_NOT, notNumR, isNumR, 0, 0, sp);
    doneJumps.push_back(emit(OP_COND_BR, 0, notNumR, 0, 0, sp));
  }
  uint16_t lf = allocReg(), rf = allocReg();
  FnCompiler::emitToF64Reg(lf, lReg, sp);
  FnCompiler::emitToF64Reg(rf, rReg, sp);
  FnCompiler::emit(OP_STRICT_EQ, dst, lf, rf, 0, sp);
  uint32_t donePc = curPc();
  for (size_t j : doneJumps) patchJump(j, donePc);
  if (isNeq) emit(OP_BOOL_NOT, dst, dst, 0, 0, sp);
  rewindTempRegs(mark);
}

void FnCompiler::emitArrayPushVal(uint16_t outLenReg, uint16_t arrReg, uint16_t valReg, const HirSpan &sp) {
  uint16_t mark = nextReg;
  if (mc.isV3) {
    uint16_t dstLen = (outLenReg != 0xFFFF) ? outLenReg : allocReg();
    FnCompiler::emit(OP_ARRAY_PUSH, dstLen, arrReg, valReg, 0, sp);
  } else {
    uint16_t oldLen = allocReg(), one = allocReg(), newLen = allocReg();
    FnCompiler::emit(OP_ARRAY_LEN, oldLen, arrReg, 0, 0, sp);
    FnCompiler::emit(OP_CONST_I32, one, 0, 0, 1, sp);
    FnCompiler::emit(OP_ADD_I32, newLen, oldLen, one, 0, sp);
    FnCompiler::emit(OP_ARRAY_RESIZE, valReg, arrReg, newLen, 0, sp);
    if (outLenReg != 0xFFFF) emit(OP_INT_WRAP, outLenReg, newLen, 0, -32, sp);
  }
  rewindTempRegs(mark);
}

void FnCompiler::emitArrayCopyInto(uint16_t dstArr, uint16_t srcArr, const HirSpan &sp) {
  uint16_t mark = nextReg;
  uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
  uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg();
  FnCompiler::emit(OP_ARRAY_LEN, len, srcArr, 0, 0, sp);
  FnCompiler::emit(OP_CONST_I32, idx, 0, 0, 0, sp);
  FnCompiler::emit(OP_CONST_I32, one, 0, 0, 1, sp);
  uint32_t hdrPc = curPc();
  FnCompiler::emit(OP_FUEL, 0, 2, 0, 0, sp);
  FnCompiler::emit(OP_LT_I32, cond, idx, len, 0, sp);
  FnCompiler::emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
  size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
  FnCompiler::emit(OP_ARRAY_GET, elem, srcArr, idx, 0, sp);
  FnCompiler::emitArrayPushVal(0xFFFF, dstArr, elem, sp);
  FnCompiler::emit(OP_ADD_I32, idx, idx, one, 0, sp);
  FnCompiler::emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
  FnCompiler::patchJump(brExit, curPc());
  rewindTempRegs(mark);
}

void FnCompiler::emitIsRuntimeArray(uint16_t dstBool, uint16_t reg, const HirSpan &sp) {
  uint16_t mark = nextReg;
  FnCompiler::emit(OP_CONST_BOOL, dstBool, 0, 0, 0, sp);
  std::vector<size_t> doneJumps;
  uint16_t tmp = allocReg(), cmp = allocReg();
  FnCompiler::emit(OP_CONST_NULL, tmp, 0, 0, 0, sp);
  FnCompiler::emit(OP_STRICT_EQ, cmp, reg, tmp, 0, sp);
  doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
  if (mc.isV3) {
    uint16_t tyStr = allocReg(), objStr = allocReg(), notObj = allocReg();
    FnCompiler::emit(OP_TYPEOF_OP, tyStr, reg, 0, 0, sp);
    FnCompiler::emit(OP_CONST_STR, objStr, 0, 0, static_cast<int32_t>(mc.internStrUtf8("object")), sp);
    FnCompiler::emit(OP_STRICT_EQ, cmp, tyStr, objStr, 0, sp);
    FnCompiler::emit(OP_BOOL_NOT, notObj, cmp, 0, 0, sp);
    doneJumps.push_back(emit(OP_COND_BR, 0, notObj, 0, 0, sp));
  } else {
    uint16_t probe = allocReg();
    FnCompiler::emit(OP_CONST_UNDEF, tmp, 0, 0, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, cmp, reg, tmp, 0, sp);
    doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
    FnCompiler::emit(OP_CONST_BOOL, tmp, 0, 0, 1, sp);
    FnCompiler::emit(OP_STRICT_EQ, cmp, reg, tmp, 0, sp);
    doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
    FnCompiler::emit(OP_CONST_BOOL, tmp, 0, 0, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, cmp, reg, tmp, 0, sp);
    doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
    FnCompiler::emit(OP_CONST_I32, tmp, 0, 0, 0, sp);
    FnCompiler::emit(OP_ADD_DYN, probe, reg, tmp, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, cmp, probe, reg, 0, sp);
    doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
    FnCompiler::emit(OP_STRICT_EQ, cmp, reg, reg, 1, sp);
    doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
    FnCompiler::emit(OP_CONST_STR, tmp, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
    FnCompiler::emit(OP_ADD_DYN, probe, reg, tmp, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, cmp, probe, reg, 0, sp);
    doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
  }
  uint16_t tid = allocReg(), zero = allocReg();
  FnCompiler::emit(OP_GET_TYPE_ID, tid, reg, 0, 0, sp);
  FnCompiler::emit(OP_CONST_I32, zero, 0, 0, 0, sp);
  FnCompiler::emit(OP_STRICT_EQ, dstBool, tid, zero, 0, sp);
  uint32_t donePc = curPc();
  for (size_t j : doneJumps) patchJump(j, donePc);
  rewindTempRegs(mark);
}

void FnCompiler::emitClampArrIndex(uint16_t outIdx, uint16_t rawVal, llvm::StringRef rawType,
                       uint16_t lenReg, uint16_t defaultReg, const HirSpan &sp) {
  uint16_t mark = nextReg;
  if (mayBeUndefinedType(rawType)) {
    uint16_t uR = allocReg(), isU = allocReg();
    FnCompiler::emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, isU, rawVal, uR, 0, sp);
    size_t brUseDef = emit(OP_COND_BR, 0, isU, 0, 0, sp);
    FnCompiler::emit(OP_MOV, outIdx, rawVal, 0, 0, sp);
    size_t brHave = emit(OP_BR, 0, 0, 0, 0, sp);
    FnCompiler::patchJump(brUseDef, curPc());
    FnCompiler::emit(OP_MOV, outIdx, defaultReg, 0, 0, sp);
    FnCompiler::patchJump(brHave, curPc());
  } else {
    FnCompiler::emit(OP_MOV, outIdx, rawVal, 0, 0, sp);
  }
  uint16_t zero = allocReg(), cmp = allocReg(), notCmp = allocReg();
  FnCompiler::emit(OP_CONST_I32, zero, 0, 0, 0, sp);
  // if (outIdx < 0) { outIdx = len + outIdx; if (outIdx < 0) outIdx = 0; }
  FnCompiler::emit(OP_LT_I32, cmp, outIdx, zero, 0, sp);
  FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
  size_t brNonNeg = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
  FnCompiler::emit(OP_ADD_I32, outIdx, lenReg, outIdx, 0, sp);
  FnCompiler::emit(OP_LT_I32, cmp, outIdx, zero, 0, sp);
  FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
  size_t brClamped0 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
  FnCompiler::emit(OP_MOV, outIdx, zero, 0, 0, sp);
  FnCompiler::patchJump(brClamped0, curPc());
  FnCompiler::patchJump(brNonNeg, curPc());
  // if (outIdx > len) outIdx = len;
  FnCompiler::emit(OP_GT_I32, cmp, outIdx, lenReg, 0, sp);
  FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
  size_t brLeLen = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
  FnCompiler::emit(OP_MOV, outIdx, lenReg, 0, 0, sp);
  FnCompiler::patchJump(brLeLen, curPc());
  rewindTempRegs(mark);
}

void FnCompiler::emitClampStrPos(uint16_t outIdx, uint16_t rawVal, llvm::StringRef rawType,
                     uint16_t lenReg, uint16_t defaultReg, const HirSpan &sp) {
  uint16_t mark = nextReg;
  if (mayBeUndefinedType(rawType)) {
    uint16_t uR = allocReg(), isU = allocReg();
    FnCompiler::emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
    FnCompiler::emit(OP_STRICT_EQ, isU, rawVal, uR, 0, sp);
    size_t brUseDef = emit(OP_COND_BR, 0, isU, 0, 0, sp);
    FnCompiler::emit(OP_MOV, outIdx, rawVal, 0, 0, sp);
    size_t brHave = emit(OP_BR, 0, 0, 0, 0, sp);
    FnCompiler::patchJump(brUseDef, curPc());
    FnCompiler::emit(OP_MOV, outIdx, defaultReg, 0, 0, sp);
    FnCompiler::patchJump(brHave, curPc());
  } else {
    FnCompiler::emit(OP_MOV, outIdx, rawVal, 0, 0, sp);
  }
  uint16_t zero = allocReg(), cmp = allocReg(), notCmp = allocReg();
  FnCompiler::emit(OP_CONST_I32, zero, 0, 0, 0, sp);
  FnCompiler::emit(OP_LT_I32, cmp, outIdx, zero, 0, sp);
  FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
  size_t brGe0 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
  FnCompiler::emit(OP_MOV, outIdx, zero, 0, 0, sp);
  FnCompiler::patchJump(brGe0, curPc());
  FnCompiler::emit(OP_GT_I32, cmp, outIdx, lenReg, 0, sp);
  FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
  size_t brLeLen = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
  FnCompiler::emit(OP_MOV, outIdx, lenReg, 0, 0, sp);
  FnCompiler::patchJump(brLeLen, curPc());
  rewindTempRegs(mark);
}

void FnCompiler::emitInvokeCallbackReg(uint16_t outReg, uint16_t cbReg, uint16_t cbArity,
                           const std::vector<uint16_t> &availArgs, const HirSpan &sp) {
  uint16_t mark = nextReg;
  uint16_t argc = std::min<uint16_t>(cbArity, static_cast<uint16_t>(availArgs.size()));
  uint16_t base = allocContig(static_cast<uint16_t>(1 + argc));
  FnCompiler::emit(OP_MOV, base, cbReg, 0, 0, sp);
  for (uint16_t k = 0; k < argc; ++k) {
    FnCompiler::emit(OP_MOV, static_cast<uint16_t>(base + 1 + k), availArgs[k], 0, 0, sp);
  }
  FnCompiler::emit(OP_CALL_INDIRECT, outReg, base, argc, 0, sp);
  rewindTempRegs(mark);
}

void FnCompiler::emitStrIndexOfImpl(uint16_t dst, uint16_t sReg, uint16_t qReg, uint16_t startReg,
                        bool isIncludes, bool isLast, const HirSpan &sp) {
  uint16_t mark = nextReg;
  uint16_t sLen = allocReg(), qLen = allocReg(), zero = allocReg(), one = allocReg();
  uint16_t maxStart = allocReg(), iReg = allocReg(), kReg = allocReg();
  uint16_t cmp = allocReg(), notCmp = allocReg(), pos = allocReg(), c1 = allocReg(), c2 = allocReg();
  FnCompiler::emit(OP_STR_LEN, sLen, sReg, 0, 0, sp);
  FnCompiler::emit(OP_STR_LEN, qLen, qReg, 0, 0, sp);
  FnCompiler::emit(OP_CONST_I32, zero, 0, 0, 0, sp);
  FnCompiler::emit(OP_CONST_I32, one, 0, 0, 1, sp);
  if (isIncludes) emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
  else FnCompiler::emit(OP_CONST_I32, dst, 0, 0, -1, sp);

  std::vector<size_t> doneJumps;
  FnCompiler::emit(OP_SUB_I32, maxStart, sLen, qLen, 0, sp);

  if (isLast) {
    // if (maxStart < 0) return -1;
    FnCompiler::emit(OP_LT_I32, cmp, maxStart, zero, 0, sp);
    doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
    // iReg = clamp(startReg, 0, maxStart)
    FnCompiler::emit(OP_MOV, iReg, startReg, 0, 0, sp);
    FnCompiler::emit(OP_LT_I32, cmp, iReg, zero, 0, sp);
    FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brGe0 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    FnCompiler::emit(OP_MOV, iReg, zero, 0, 0, sp);
    FnCompiler::patchJump(brGe0, curPc());
    FnCompiler::emit(OP_GT_I32, cmp, iReg, maxStart, 0, sp);
    FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brLeMax = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    FnCompiler::emit(OP_MOV, iReg, maxStart, 0, 0, sp);
    FnCompiler::patchJump(brLeMax, curPc());
    // if (qLen == 0) return iReg;
    FnCompiler::emit(OP_STRICT_EQ, cmp, qLen, zero, 0, sp);
    FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brNonEmpty = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    FnCompiler::emit(OP_MOV, dst, iReg, 0, 0, sp);
    doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
    FnCompiler::patchJump(brNonEmpty, curPc());
  } else {
    // if (qLen == 0) return isIncludes ? true : startReg;
    FnCompiler::emit(OP_STRICT_EQ, cmp, qLen, zero, 0, sp);
    FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
    size_t brNonEmpty = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
    if (isIncludes) emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
    else FnCompiler::emit(OP_MOV, dst, startReg, 0, 0, sp);
    doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
    FnCompiler::patchJump(brNonEmpty, curPc());
    FnCompiler::emit(OP_MOV, iReg, startReg, 0, 0, sp);
  }

  uint32_t outerHdr = curPc();
  FnCompiler::emit(OP_FUEL, 0, 2, 0, 0, sp);
  if (isLast) emit(OP_GE_I32, cmp, iReg, zero, 0, sp);
  else FnCompiler::emit(OP_LE_I32, cmp, iReg, maxStart, 0, sp);
  FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
  doneJumps.push_back(emit(OP_COND_BR, 0, notCmp, 0, 0, sp));

  FnCompiler::emit(OP_CONST_I32, kReg, 0, 0, 0, sp);
  uint32_t innerHdr = curPc();
  FnCompiler::emit(OP_FUEL, 0, 2, 0, 0, sp);
  FnCompiler::emit(OP_LT_I32, cmp, kReg, qLen, 0, sp);
  FnCompiler::emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
  size_t brMatched = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
  FnCompiler::emit(OP_ADD_I32, pos, iReg, kReg, 0, sp);
  FnCompiler::emit(OP_STR_CHAR_CODE_AT, c1, sReg, pos, 0, sp);
  FnCompiler::emit(OP_STR_CHAR_CODE_AT, c2, qReg, kReg, 0, sp);
  FnCompiler::emit(OP_STRICT_EQ, cmp, c1, c2, 1, sp); // c1 != c2
  size_t brMismatch = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
  FnCompiler::emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
  FnCompiler::emit(OP_BR, 0, 0, 0, static_cast<int32_t>(innerHdr), sp);

  FnCompiler::patchJump(brMatched, curPc());
  if (isIncludes) emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
  else FnCompiler::emit(OP_MOV, dst, iReg, 0, 0, sp);
  doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));

  FnCompiler::patchJump(brMismatch, curPc());
  if (isLast) emit(OP_SUB_I32, iReg, iReg, one, 0, sp);
  else FnCompiler::emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
  FnCompiler::emit(OP_BR, 0, 0, 0, static_cast<int32_t>(outerHdr), sp);

  uint32_t donePc = curPc();
  for (size_t j : doneJumps) patchJump(j, donePc);
  rewindTempRegs(mark);
}

void FnCompiler::emitBinaryOp(uint16_t dst, llvm::StringRef op, llvm::StringRef resType,
                  llvm::StringRef lhsType, llvm::StringRef rhsType,
                  uint16_t lReg, uint16_t rReg, const HirSpan &sp) {
  // Equality
  if (op == "===" || op == "==" || op == "!==" || op == "!=") {
    bool isNeq = (op == "!==" || op == "!=");
    FnCompiler::emitStrictEqNumericSafe(dst, lReg, rReg, lhsType, rhsType, isNeq, false, sp);
    return;
  }

  // String concatenation
  if (op == "+" && (resType == "string" || lhsType == "string" || rhsType == "string")) {
    FnCompiler::emit(OP_STR_CONCAT, dst, lReg, rReg, 0, sp);
    return;
  }

  llvm::StringRef opType = (op == "<" || op == "<=" || op == ">" || op == ">=") ? lhsType : resType;
  if (opType.empty() || isUnionType(opType)) opType = lhsType;

  // f16 (IEEE-754 binary16: compute in f32 then round to binary16; exact with zero double-rounding for p=11 in p=24)
  if (opType == "f16") {
    if (mc.isV3) {
      if (op == "+") { emit(OP_ADD_F32, dst, lReg, rReg, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); return; }
      if (op == "-") { emit(OP_SUB_F32, dst, lReg, rReg, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); return; }
      if (op == "*") { emit(OP_MUL_F32, dst, lReg, rReg, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); return; }
      if (op == "/") { emit(OP_DIV_F32, dst, lReg, rReg, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); return; }
      if (op == "%") { emit(OP_REM_F32, dst, lReg, rReg, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); return; }
      if (op == "<") { emit(OP_LT_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == "<=") { emit(OP_LE_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == ">") { emit(OP_GT_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == ">=") { emit(OP_GE_F32, dst, lReg, rReg, 0, sp); return; }
    }
  }

  // f32
  if (opType == "f32") {
    if (mc.isV3) {
      if (op == "+") { emit(OP_ADD_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == "-") { emit(OP_SUB_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == "*") { emit(OP_MUL_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == "/") { emit(OP_DIV_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == "%") { emit(OP_REM_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == "<") { emit(OP_LT_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == "<=") { emit(OP_LE_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == ">") { emit(OP_GT_F32, dst, lReg, rReg, 0, sp); return; }
      if (op == ">=") { emit(OP_GE_F32, dst, lReg, rReg, 0, sp); return; }
    } else {
      // v2 compat: compute with strict f64 ops + f32_round!
      if (op == "+") { emit(OP_ADD_DYN, dst, lReg, rReg, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); return; }
      if (op == "-") { emit(OP_SUB_DYN, dst, lReg, rReg, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); return; }
      if (op == "*") { emit(OP_MUL_DYN, dst, lReg, rReg, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); return; }
      if (op == "/") { emit(OP_DIV_DYN, dst, lReg, rReg, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); return; }
      if (op == "%") { emit(OP_REM_DYN, dst, lReg, rReg, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); return; }
      if (op == "<") { emit(OP_LT_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == "<=") { emit(OP_LE_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == ">") { emit(OP_GT_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == ">=") { emit(OP_GE_DYN, dst, lReg, rReg, 0, sp); return; }
    }
  }

  // f64 / number
  if (opType == "f64" || opType == "number") {
    if (op == "+") { emit(OP_ADD_F64, dst, lReg, rReg, 0, sp); return; }
    if (op == "-") { emit(OP_SUB_F64, dst, lReg, rReg, 0, sp); return; }
    if (op == "*") { emit(OP_MUL_F64, dst, lReg, rReg, 0, sp); return; }
    if (op == "/") { emit(OP_DIV_F64, dst, lReg, rReg, 0, sp); return; }
    if (op == "%") { emit(OP_REM_DYN, dst, lReg, rReg, 0, sp); return; }
    if (op == "<") { emit(OP_LT_F64, dst, lReg, rReg, 0, sp); return; }
    if (op == "<=") { emit(OP_LE_F64, dst, lReg, rReg, 0, sp); return; }
    if (op == ">") { emit(OP_GT_F64, dst, lReg, rReg, 0, sp); return; }
    if (op == ">=") { emit(OP_GE_F64, dst, lReg, rReg, 0, sp); return; }
  }

  // u64 / usize
  if (opType == "u64" || opType == "usize") {
    if (op == "+") { emit(OP_ADD_I64, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
    if (op == "-") { emit(OP_SUB_I64, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
    if (op == "*") { emit(OP_MUL_I64, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
    if (op == "/") { emit(mc.isV3 ? OP_DIV_U64 : OP_DIV_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "%") { emit(mc.isV3 ? OP_REM_U64 : OP_REM_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "<") { emit(mc.isV3 ? OP_LT_U64 : OP_LT_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "<=") { emit(mc.isV3 ? OP_LE_U64 : OP_LE_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == ">") { emit(mc.isV3 ? OP_GT_U64 : OP_GT_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == ">=") { emit(mc.isV3 ? OP_GE_U64 : OP_GE_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "<<") { emit(mc.isV3 ? OP_SHL_I64 : OP_SHL_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
    if (op == ">>") { emit(mc.isV3 ? OP_USHR_I64 : OP_USHR_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
    if (op == ">>>") { emit(mc.isV3 ? OP_USHR_I64 : OP_USHR_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
  }

  // i64 / isize
  if (opType == "i64" || opType == "isize") {
    if (op == "+") { emit(OP_ADD_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "-") { emit(OP_SUB_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "*") { emit(OP_MUL_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "/") { emit(OP_DIV_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "%") { emit(OP_REM_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "<") { emit(OP_LT_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "<=") { emit(OP_LE_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == ">") { emit(OP_GT_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == ">=") { emit(OP_GE_I64, dst, lReg, rReg, 0, sp); return; }
    if (op == "<<") { emit(mc.isV3 ? OP_SHL_I64 : OP_SHL_I32, dst, lReg, rReg, 0, sp); return; }
    if (op == ">>") { emit(mc.isV3 ? OP_SHR_I64 : OP_SHR_I32, dst, lReg, rReg, 0, sp); return; }
    if (op == ">>>") { emit(mc.isV3 ? OP_USHR_I64 : OP_USHR_I32, dst, lReg, rReg, 0, sp); return; }
  }

  // u32 / u8 / u16
  if (opType == "u32" || opType == "u8" || opType == "u16") {
    if (op == "+") { emit(OP_ADD_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, opType == "u32" ? -32 : intWrapImmForType(opType), sp); return; }
    if (op == "-") { emit(OP_SUB_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, opType == "u32" ? -32 : intWrapImmForType(opType), sp); return; }
    if (op == "*") { emit(OP_MUL_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, opType == "u32" ? -32 : intWrapImmForType(opType), sp); return; }
    if (op == "/") { emit(OP_DIV_U32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
    if (op == "%") { emit(OP_REM_U32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
    if (op == "<") { emit(OP_LT_U32, dst, lReg, rReg, 0, sp); return; }
    if (op == "<=") { emit(OP_LE_U32, dst, lReg, rReg, 0, sp); return; }
    if (op == ">") { emit(OP_GT_U32, dst, lReg, rReg, 0, sp); return; }
    if (op == ">=") { emit(OP_GE_U32, dst, lReg, rReg, 0, sp); return; }
  }

  // i32 / i8 / i16 / bitwise
  if (op == "&") { emit(OP_BIT_AND, dst, lReg, rReg, 0, sp); emitIntTagWrapIfNeeded(dst, opType, sp); return; }
  if (op == "|") { emit(OP_BIT_OR, dst, lReg, rReg, 0, sp); emitIntTagWrapIfNeeded(dst, opType, sp); return; }
  if (op == "^") { emit(OP_BIT_XOR, dst, lReg, rReg, 0, sp); emitIntTagWrapIfNeeded(dst, opType, sp); return; }
  if (op == "<<" || op == ">>" || op == ">>>") {
    int32_t shiftWidth = (opType == "i8" || opType == "u8") ? 8
                       : (opType == "i16" || opType == "u16") ? 16 : 32;
    if (!mc.isV3) {
      uint16_t lim = allocReg(), inRange = allocReg();
      FnCompiler::emit(OP_CONST_U32, lim, 0, 0, shiftWidth, sp);
      FnCompiler::emit(OP_LT_U32, inRange, rReg, lim, 0, sp);
      size_t brOk = emit(OP_COND_BR, 0, inRange, 0, 0, sp);
      FnCompiler::emit(OP_UNREACHABLE_TRAP, 0, 0, 0, 0, sp);
      FnCompiler::patchJump(brOk, curPc());
    }
    if (op == "<<") emit(OP_SHL_I32, dst, lReg, rReg, shiftWidth, sp);
    else if (op == ">>>" || opType == "u32" || opType == "u16" || opType == "u8") emit(OP_USHR_I32, dst, lReg, rReg, shiftWidth, sp);
    else FnCompiler::emit(OP_SHR_I32, dst, lReg, rReg, shiftWidth, sp);
    FnCompiler::emitIntTagWrapIfNeeded(dst, opType, sp);
    return;
  }

  if (opType == "i32" || opType == "i8" || opType == "i16") {
    if (op == "+") { emit(OP_ADD_I32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
    if (op == "-") { emit(OP_SUB_I32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
    if (op == "*") { emit(OP_MUL_I32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
    if (op == "/") { emit(OP_DIV_I32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
    if (op == "%") { emit(OP_REM_I32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
    if (op == "<") { emit(OP_LT_I32, dst, lReg, rReg, 0, sp); return; }
    if (op == "<=") { emit(OP_LE_I32, dst, lReg, rReg, 0, sp); return; }
    if (op == ">") { emit(OP_GT_I32, dst, lReg, rReg, 0, sp); return; }
    if (op == ">=") { emit(OP_GE_I32, dst, lReg, rReg, 0, sp); return; }
  }

  // Dynamic / union numeric fallback
  if (op == "+") { emit(OP_ADD_DYN, dst, lReg, rReg, 0, sp); return; }
  if (op == "-") { emit(OP_SUB_DYN, dst, lReg, rReg, 0, sp); return; }
  if (op == "*") { emit(OP_MUL_DYN, dst, lReg, rReg, 0, sp); return; }
  if (op == "/") { emit(OP_DIV_DYN, dst, lReg, rReg, 0, sp); return; }
  if (op == "%") { emit(OP_REM_DYN, dst, lReg, rReg, 0, sp); return; }
  if (op == "<") { emit(OP_LT_DYN, dst, lReg, rReg, 0, sp); return; }
  if (op == "<=") { emit(OP_LE_DYN, dst, lReg, rReg, 0, sp); return; }
  if (op == ">") { emit(OP_GT_DYN, dst, lReg, rReg, 0, sp); return; }
  if (op == ">=") { emit(OP_GE_DYN, dst, lReg, rReg, 0, sp); return; }
  FnCompiler::emit(OP_ADD_DYN, dst, lReg, rReg, 0, sp);
}

uint64_t alignUpU64(uint64_t value, uint64_t align) {
  if (align <= 1) return value;
  const uint64_t rem = value % align;
  return rem == 0 ? value : (value + (align - rem));
}

llvm::json::Array finalizeDodLayoutsJson(std::vector<DodLayoutEntry> &entries,
                                         const HirProgram &prog,
                                         const CoroModuleInfo *coroInfo) {
  if (coroInfo && !coroInfo->empty()) {
    for (const auto &c : coroInfo->coroutines) {
      const HirFunction *cf = prog.findFunction(c.stepFnId);
      std::string cname = (cf && !cf->name.empty()) ? cf->name : c.stepFnId;
      uint64_t maxEnd = 0, rawBytes = 0, maxAlign = 1, maxCols = 0;
      for (const auto &spMeta : c.suspendPoints) {
        std::set<std::string> spVisit;
        uint64_t spRaw = 0;
        for (const auto &ls : spMeta.liveSlots) {
          auto [fsz, fal] = computeTypeSizeAlignPair(ls.type, prog, spVisit);
          maxEnd = std::max(maxEnd, static_cast<uint64_t>(std::max<int64_t>(0, ls.slotOffset)) + fsz);
          spRaw += fsz;
          maxAlign = std::max(maxAlign, fal);
        }
        rawBytes = std::max(rawBytes, spRaw);
        maxCols = std::max(maxCols, static_cast<uint64_t>(spMeta.liveSlots.size()));
      }
      uint64_t byteSize = alignUpU64(maxEnd, maxAlign);
      entries.push_back({std::move(cname), "coroutine", {byteSize, maxAlign, byteSize >= rawBytes ? byteSize - rawBytes : 0, maxCols}});
    }
  }
  std::sort(entries.begin(), entries.end(), [](const DodLayoutEntry &a, const DodLayoutEntry &b) {
    return (a.typeName != b.typeName) ? (a.typeName < b.typeName) : (a.kind < b.kind);
  });
  if (entries.size() > 4096) entries.resize(4096);
  llvm::json::Array arr;
  for (const auto &e : entries) {
    arr.push_back(llvm::json::Object{
        {"alignment", static_cast<int64_t>(e.sum.alignment)},
        {"byteSize", static_cast<int64_t>(e.sum.byteSize)},
        {"kind", e.kind},
        {"paddingBytes", static_cast<int64_t>(e.sum.paddingBytes)},
        {"soaCols", static_cast<int64_t>(e.sum.soaCols)},
        {"typeName", e.typeName},
    });
  }
  return arr;
}

} // namespace tsfg::unified::bc
