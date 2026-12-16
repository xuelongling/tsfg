// SPDX-License-Identifier: MIT
#include "aot-module-ctx.h"
#include "aot-vec-scratch.h"

namespace tsfg::unified::aot {

std::string sanitizeSym(llvm::StringRef s) {
  std::string out;
  out.reserve(s.size());
  for (char c : s) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
      out.push_back(c);
    } else {
      out.push_back('_');
    }
  }
  return out;
}

uint16_t defaultTagForType(llvm::StringRef t) {
  if (t == "i32" || t == "i8" || t == "i16") return TAG_I32;
  if (t == "u32" || t == "u8" || t == "u16") return TAG_U32;
  if (t == "i64" || t == "isize") return TAG_I64;
  if (t == "u64" || t == "usize") return TAG_U64;
  if (t == "f32" || t == "f16") return TAG_F32;
  if (t == "f64" || t == "number") return TAG_F64;
  if (t == "bool" || t == "boolean") return TAG_BOOL;
  if (t == "string") return TAG_STRING;
  if (t == "null") return TAG_NULL;
  if (t == "undefined" || t == "void") return TAG_UNDEF;
  if (isArrayType(t)) return TAG_ARRAY;
  if (isSpanType(t)) return TAG_SPAN;
  if (isScratchSpanType(t)) return TAG_SCRATCH_SPAN;
  if (t == "Vec2f") return TAG_VEC2F;
  if (t == "Vec3f") return TAG_VEC3F;
  if (t == "Vec4f") return TAG_VEC4F;
  if (t == "Quatf") return TAG_QUATF;
  if (t == "Mat4f") return TAG_MAT4F;
  if (t == "ByteReader") return TAG_BYTE_READER;
  if (t == "ByteWriter") return TAG_BYTE_WRITER;
  if (isMapType(t)) return TAG_MAP;
  if (isSetType(t)) return TAG_SET;
  if (isFunctionType(t)) return TAG_CLOSURE;
  return TAG_REF;
}

std::vector<llvm::StringRef> splitUnionArmsAot(llvm::StringRef t) {
  std::vector<llvm::StringRef> out;
  int depth = 0;
  size_t start = 0;
  for (size_t i = 0; i <= t.size(); ++i) {
    if (i < t.size()) {
      char c = t[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>') {
        if (!(i > 0 && t[i - 1] == '-')) depth--;
      } else if (c == ')' || c == ']') depth--;
      else if (c == '|' && depth == 0) {
        auto part = t.slice(start, i).trim();
        if (!part.empty()) out.push_back(part);
        start = i + 1;
      }
    } else {
      auto part = t.slice(start, i).trim();
      if (!part.empty()) out.push_back(part);
    }
  }
  return out;
}

bool isDynamicTypeAot(llvm::StringRef t) {
  return t.empty() || t == "unknown" || t == "any";
}

bool isTupleTypeAot(llvm::StringRef t) {
  t.consume_front("ro:");
  return t.starts_with("[") && t.ends_with("]");
}

bool isArrayLikeTypeAot(llvm::StringRef t) {
  t.consume_front("ro:");
  return isArrayType(t) || isTupleTypeAot(t);
}

bool isStaticPureArrayAot(llvm::StringRef t) {
  if (isDynamicTypeAot(t) || isUnionType(t)) return false;
  return isArrayLikeTypeAot(t);
}

bool mayContainArrayAot(llvm::StringRef t) {
  if (isDynamicTypeAot(t)) return true;
  for (auto a : splitUnionArmsAot(t)) {
    if (isArrayLikeTypeAot(a) || isDynamicTypeAot(a)) return true;
  }
  return false;
}

bool mayBeNullishAot(llvm::StringRef t) {
  if (isDynamicTypeAot(t)) return true;
  for (auto a : splitUnionArmsAot(t)) {
    if (a == "undefined" || a == "null" || a == "void" || isDynamicTypeAot(a)) return true;
  }
  return false;
}

std::string unwrapArrayElemTypeAot(llvm::StringRef rawType) {
  std::string s = stripNullish(rawType);
  llvm::StringRef t = s;
  t.consume_front("ro:");
  if (t.starts_with("Array<") && t.ends_with(">")) return t.slice(6, t.size() - 1).str();
  if (t.starts_with("ReadonlyArray<") && t.ends_with(">")) return t.slice(14, t.size() - 1).str();
  if (t.ends_with("[]")) return t.drop_back(2).str();
  return "";
}

uint16_t parseFnSigParamCountAot(llvm::StringRef sig, uint16_t fallback) {
  sig = sig.trim();
  if (sig.starts_with("fn(")) {
    int depth = 0;
    size_t closeIdx = llvm::StringRef::npos;
    for (size_t i = 2; i < sig.size(); ++i) {
      char c = sig[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>') {
        if (!(i > 0 && sig[i - 1] == '-')) depth--;
      } else if (c == ')' || c == ']') {
        depth--;
        if (depth == 0 && c == ')') {
          closeIdx = i;
          break;
        }
      }
    }
    if (closeIdx != llvm::StringRef::npos) {
      llvm::StringRef inner = sig.slice(3, closeIdx).trim();
      if (inner.empty()) return 0;
      uint16_t count = 1;
      int d = 0;
      for (size_t i = 0; i < inner.size(); ++i) {
        char c = inner[i];
        if (c == '<' || c == '(' || c == '[') d++;
        else if (c == '>') {
          if (!(i > 0 && inner[i - 1] == '-')) d--;
        } else if (c == ')' || c == ']') d--;
        else if (c == ',' && d == 0) count++;
      }
      return count;
    }
  }
  return fallback;
}

uint16_t resolveCallbackArityAot(const HirExpr *cbExpr, const HirProgram &prog,
                                 uint16_t defaultArity, uint16_t maxArity) {
  uint16_t arity = defaultArity;
  if (cbExpr) {
    if ((cbExpr->kind == "closure" || cbExpr->kind == "fn_ref") && !cbExpr->target.empty()) {
      if (const auto *tfn = prog.findFunction(cbExpr->target)) {
        arity = static_cast<uint16_t>(tfn->params.size());
      }
    } else if (!cbExpr->type.empty()) {
      std::string stripped = stripNullish(cbExpr->type);
      arity = parseFnSigParamCountAot(stripped, defaultArity);
    }
  }
  return std::min<uint16_t>(arity, maxArity);
}

void MlirModuleBuilder::scanEnvAndClosuresInExpr(const HirExpr *e, uint32_t &maxDepth,
                                     std::vector<std::string> &childIds) {
  if (!e) return;
  if (e->kind == "env_var" && e->envDepth > 0) {
    maxDepth = std::max<uint32_t>(maxDepth, static_cast<uint32_t>(e->envDepth));
  }
  if ((e->kind == "closure" || e->kind == "fn_ref" || e->kind == "call" ||
       (e->kind == "scratch_op" && e->op == "with_scratch_call")) && !e->target.empty()) {
    childIds.push_back(e->target);
  }
  MlirModuleBuilder::scanEnvAndClosuresInExpr(e->left.get(), maxDepth, childIds);
  MlirModuleBuilder::scanEnvAndClosuresInExpr(e->right.get(), maxDepth, childIds);
  MlirModuleBuilder::scanEnvAndClosuresInExpr(e->cond.get(), maxDepth, childIds);
  MlirModuleBuilder::scanEnvAndClosuresInExpr(e->thenExpr.get(), maxDepth, childIds);
  MlirModuleBuilder::scanEnvAndClosuresInExpr(e->elseExpr.get(), maxDepth, childIds);
  MlirModuleBuilder::scanEnvAndClosuresInExpr(e->receiver.get(), maxDepth, childIds);
  for (const auto &a : e->args) scanEnvAndClosuresInExpr(a.get(), maxDepth, childIds);
  for (const auto &p : e->props) scanEnvAndClosuresInExpr(p.value.get(), maxDepth, childIds);
}

void MlirModuleBuilder::scanEnvAndClosuresInStmt(const HirStmt &s, uint32_t &maxDepth,
                                     std::vector<std::string> &childIds) {
  MlirModuleBuilder::scanEnvAndClosuresInExpr(s.expr.get(), maxDepth, childIds);
  if (s.init) scanEnvAndClosuresInStmt(*s.init, maxDepth, childIds);
  MlirModuleBuilder::scanEnvAndClosuresInExpr(s.cond.get(), maxDepth, childIds);
  MlirModuleBuilder::scanEnvAndClosuresInExpr(s.update.get(), maxDepth, childIds);
  for (const auto &st : s.thenStmts) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  for (const auto &st : s.elseStmts) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  for (const auto &st : s.body) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  for (const auto &cs : s.cases) {
    MlirModuleBuilder::scanEnvAndClosuresInExpr(cs.test.get(), maxDepth, childIds);
    for (const auto &st : cs.body) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  }
  for (const auto &st : s.catchBody) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  for (const auto &st : s.finallyBody) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
}

int32_t MlirModuleBuilder::envHopsFromParent(const HirFunction &caller, const std::string &targetParentId) const {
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

void MlirModuleBuilder::computeTransitiveEnvParams() {
  const size_t n = prog.functions.size();
  std::vector<uint32_t> maxOuterDepth(n, 0);
  std::vector<std::vector<size_t>> refs(n);
  for (size_t i = 0; i < n; ++i) {
    const auto &fn = prog.functions[i];
    if (!fn.captures.empty()) maxOuterDepth[i] = 1;
    std::vector<std::string> childIds;
    for (const auto &st : fn.body) scanEnvAndClosuresInStmt(st, maxOuterDepth[i], childIds);
    for (const auto &cid : childIds) {
      auto it = fnIdxById.find(cid);
      if (it != fnIdxById.end()) refs[i].push_back(it->second);
    }
    if (!fn.parentFnId.empty()) {
      auto pit = fnIdxById.find(fn.parentFnId);
      if (pit != fnIdxById.end()) refs[pit->second].push_back(i);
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

bool MlirModuleBuilder::fnExpectsEnvParam(uint32_t idx) const {
  return idx < fnNeedsEnvParam.size() ? fnNeedsEnvParam[idx] : false;
}

static void collectClosureTargetIdsInExpr(const HirExpr *e, std::vector<std::string> &out) {
  if (!e) return;
  if (e->kind == "closure" && !e->target.empty()) {
    out.push_back(e->target);
  }
  collectClosureTargetIdsInExpr(e->left.get(), out);
  collectClosureTargetIdsInExpr(e->right.get(), out);
  collectClosureTargetIdsInExpr(e->cond.get(), out);
  collectClosureTargetIdsInExpr(e->thenExpr.get(), out);
  collectClosureTargetIdsInExpr(e->elseExpr.get(), out);
  collectClosureTargetIdsInExpr(e->receiver.get(), out);
  for (const auto &a : e->args) collectClosureTargetIdsInExpr(a.get(), out);
  for (const auto &p : e->props) collectClosureTargetIdsInExpr(p.value.get(), out);
}

static void collectClosureTargetIdsInStmt(const HirStmt &s, std::vector<std::string> &out) {
  collectClosureTargetIdsInExpr(s.expr.get(), out);
  if (s.init) collectClosureTargetIdsInStmt(*s.init, out);
  collectClosureTargetIdsInExpr(s.cond.get(), out);
  collectClosureTargetIdsInExpr(s.update.get(), out);
  for (const auto &st : s.thenStmts) collectClosureTargetIdsInStmt(st, out);
  for (const auto &st : s.elseStmts) collectClosureTargetIdsInStmt(st, out);
  for (const auto &st : s.body) collectClosureTargetIdsInStmt(st, out);
  for (const auto &cs : s.cases) {
    collectClosureTargetIdsInExpr(cs.test.get(), out);
    for (const auto &st : cs.body) collectClosureTargetIdsInStmt(st, out);
  }
  for (const auto &st : s.catchBody) collectClosureTargetIdsInStmt(st, out);
  for (const auto &st : s.finallyBody) collectClosureTargetIdsInStmt(st, out);
}

bool MlirModuleBuilder::computeEmitFnMask() {
  const size_t n = prog.functions.size();
  emitFnMask.assign(n, false);
  vmTierFnMask.assign(n, false);
  for (size_t i = 0; i < n; ++i) {
    if (prog.functions[i].kind == "gpu_kernel" && prog.functions[i].isInterpreted()) {
      error = "[TSFG-ERR-CONFLICTING-TIER] function '" + prog.functions[i].name +
              "' cannot combine @gpu_kernel and @interpreted";
      return false;
    }
    if (isFunctionVmTier(prog, static_cast<uint32_t>(i),
                         opts.vmTierPackagePrefixes, opts.vmTierConcreteFns)) {
      vmTierFnMask[i] = true;
    }
  }
  if (opts.emitOnlyFnIds.empty()) {
    isPartialEmit = false;
    for (size_t i = 0; i < n; ++i) {
      if (prog.functions[i].kind != "gpu_kernel" && !vmTierFnMask[i]) emitFnMask[i] = true;
    }
    return true;
  }

  isPartialEmit = true;
  for (const auto &rawTok : opts.emitOnlyFnIds) {
    llvm::StringRef tok = llvm::StringRef(rawTok).trim();
    if (tok.empty()) continue;
    bool matched = false;
    // 1. Exact HIR function ID match.
    if (auto it = fnIdxById.find(tok.str()); it != fnIdxById.end()) {
      if (prog.functions[it->second].kind != "gpu_kernel" && !vmTierFnMask[it->second]) {
        emitFnMask[it->second] = true;
        matched = true;
      }
    }
    // 2. Exact exported function name match.
    if (!matched) {
      if (auto expIt = prog.exports.find(tok.str()); expIt != prog.exports.end()) {
        if (auto fit = fnIdxById.find(expIt->second); fit != fnIdxById.end()) {
          if (prog.functions[fit->second].kind != "gpu_kernel" && !vmTierFnMask[fit->second]) {
            emitFnMask[fit->second] = true;
            matched = true;
          }
        }
      }
    }
    // 3. Function name, friendly key (`get:`/`set:`/`static:`), or `Class.method` match.
    if (!matched) {
      for (size_t i = 0; i < n; ++i) {
        const auto &hf = prog.functions[i];
        if (hf.kind == "gpu_kernel" || vmTierFnMask[i]) continue;
        bool nameHit = (hf.name == tok);
        if (!nameHit && hf.kind == "getter" && tok == ("get:" + hf.name)) nameHit = true;
        if (!nameHit && hf.kind == "setter" && tok == ("set:" + hf.name)) nameHit = true;
        if (!nameHit && hf.kind == "static_method" && tok == ("static:" + hf.name)) nameHit = true;
        if (!nameHit && !hf.ownerClass.empty() && tok == (hf.ownerClass + "." + hf.name)) nameHit = true;
        if (nameHit) {
          emitFnMask[i] = true;
          matched = true;
        }
      }
    }
    // 4. Fallback: numeric pinned fn_id index (`0 .. N-1`).
    if (!matched) {
      uint32_t parsedIdx = 0;
      if (!tok.getAsInteger(10, parsedIdx) && parsedIdx < n &&
          prog.functions[parsedIdx].kind != "gpu_kernel" && !vmTierFnMask[parsedIdx]) {
        emitFnMask[parsedIdx] = true;
        matched = true;
      }
    }
    if (!matched) {
      error = "[unified-mlir-filter] --emit-only-fn-ids target '" + tok.str() + "' not found in module";
      return false;
    }
  }

  // Transitively include nested closures and nested inner functions owned by emitted functions.
  bool changed = true;
  while (changed) {
    changed = false;
    for (size_t i = 0; i < n; ++i) {
      const auto &hf = prog.functions[i];
      if (hf.kind == "gpu_kernel" || vmTierFnMask[i]) continue;
      if (!emitFnMask[i] && !hf.parentFnId.empty()) {
        auto pit = fnIdxById.find(hf.parentFnId);
        if (pit != fnIdxById.end() && emitFnMask[pit->second]) {
          emitFnMask[i] = true;
          changed = true;
        }
      }
      if (emitFnMask[i]) {
        std::vector<std::string> closureTargets;
        for (const auto &st : hf.body) collectClosureTargetIdsInStmt(st, closureTargets);
        for (const auto &cid : closureTargets) {
          auto cit = fnIdxById.find(cid);
          if (cit != fnIdxById.end() && !emitFnMask[cit->second] && !vmTierFnMask[cit->second] &&
              prog.functions[cit->second].kind == "closure") {
            emitFnMask[cit->second] = true;
            changed = true;
          }
        }
      }
    }
  }
  return true;
}

bool MlirModuleBuilder::shouldEmitFn(uint32_t idx) const {
  if (idx >= prog.functions.size()) return false;
  if (prog.functions[idx].kind == "gpu_kernel") return false;
  if (isVmTierFn(idx)) return false;
  if (!isPartialEmit) return true;
  return idx < emitFnMask.size() && emitFnMask[idx];
}

bool MlirModuleBuilder::isVmTierFn(uint32_t idx) const {
  return idx < vmTierFnMask.size() && vmTierFnMask[idx];
}

MlirModuleBuilder::MlirModuleBuilder(const HirProgram &p, const AotEmitOptions &o, mlir::MLIRContext &c)
    : prog(p), opts(o), ctx(c), b(&c), loc(b.getUnknownLoc()),
      module(mlir::ModuleOp::create(b.getUnknownLoc())),
      i1Ty(b.getI1Type()), i8Ty(b.getI8Type()), i16Ty(b.getI16Type()), i32Ty(b.getI32Type()),
      i64Ty(b.getI64Type()), f32Ty(b.getF32Type()), f64Ty(b.getF64Type()),
      voidTy(mlir::LLVM::LLVMVoidType::get(&c)),
      ptrTy(mlir::LLVM::LLVMPointerType::get(&c)),
      isWasm32(isWasm32Triple(o.targetTriple)),
      isAArch64(isAArch64Triple(o.targetTriple)),
      isMachO(isMachOTriple(o.targetTriple)),
      isWin64(!isWasm32 && isWindowsTriple(o.targetTriple)),
      useSret(isWin64 || isWasm32),
      ptrBits(isWasm32 ? 32u : 64u),
      usizeTy(isWasm32 ? i32Ty : i64Ty),
      tsfgValTy(mlir::LLVM::LLVMStructType::getLiteral(&c, {i16Ty, i16Ty, i32Ty, i64Ty})),
      shadowFrameTy(mlir::LLVM::LLVMStructType::getLiteral(&c, {i64Ty, i32Ty, i32Ty, ptrTy, usizeTy, ptrTy})),
      sysvPairTy(mlir::LLVM::LLVMStructType::getLiteral(&c, {i64Ty, i64Ty})) {
  totalGlobals = static_cast<uint32_t>(prog.globals.size());
  for (const auto &g : prog.globals) {
    if (g.slotIndex >= 0 && static_cast<uint32_t>(g.slotIndex) + 1u > totalGlobals) {
      totalGlobals = static_cast<uint32_t>(g.slotIndex) + 1u;
    }
  }
  for (const auto &td : prog.types) {
    if (!td.baseClass.empty()) subclassesByBase[td.baseClass].push_back(td.id);
    for (const auto &sf : td.staticFields) {
      staticFieldGlobalSlot[td.id + "#" + sf.name] = totalGlobals++;
    }
  }
  const std::string fnSymPrefix =
      opts.staticModulePrefix.empty() ? std::string("tsfg_hot_fn_") : (opts.staticModulePrefix + "fn_");
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const auto &fn = prog.functions[i];
    fnIdxById[fn.id] = static_cast<uint32_t>(i);
    fnSymById[fn.id] = fnSymPrefix + std::to_string(i);
  }
  MlirModuleBuilder::computeTransitiveEnvParams();
}

mlir::LLVM::LLVMFuncOp MlirModuleBuilder::declareExtern(llvm::StringRef name, mlir::Type retTy,
                                     llvm::ArrayRef<mlir::Type> paramTys,
                                     bool markSret,
                                     llvm::ArrayRef<unsigned> wasmByvalArgIndices) {
  auto it = externDecls.find(name.str());
  if (it != externDecls.end()) return it->second;
  mlir::OpBuilder::InsertionGuard g(b);
  b.setInsertionPointToStart(module->getBody());
  auto fnTy = mlir::LLVM::LLVMFunctionType::get(retTy, paramTys);
  auto fn = mlir::LLVM::LLVMFuncOp::create(b, loc, name, fnTy, mlir::LLVM::Linkage::External);
  externDecls[name.str()] = fn;
  if (markSret && useSret) win64SretFns.insert(name.str());
  if (isWasm32 && !wasmByvalArgIndices.empty()) {
    wasmByvalParams[name.str()].assign(wasmByvalArgIndices.begin(), wasmByvalArgIndices.end());
  }
  return fn;
}

void MlirModuleBuilder::declareRuntimeSymbols() {
  {
    MlirModuleBuilder::declareExtern("tsfg_rt_reset_call", voidTy, {ptrTy, i64Ty, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_fuel_step", i32Ty, {ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_set_trap", voidTy, {ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_record_aot_frame", voidTy, {ptrTy, ptrTy, i32Ty, i32Ty, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_get_trap", i32Ty, {ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_has_exc", i32Ty, {ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_push_shadow_frame", voidTy, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_pop_shadow_frame", voidTy, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_gc_safepoint", voidTy, {ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_alloc_obj", ptrTy, {ptrTy, i64Ty, i32Ty, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_obj_type_id", i64Ty, {ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_obj_get_scalar", i64Ty, {ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_obj_set_scalar", voidTy, {ptrTy, i32Ty, i64Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_obj_get_ref", ptrTy, {ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_obj_set_ref", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_alloc_array", ptrTy, {ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_alloc_byte_array", ptrTy, {ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_alloc_packed_array", ptrTy, {ptrTy, i32Ty, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_array_len", i32Ty, {ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_array_resize", voidTy, {ptrTy, ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_alloc_span", ptrTy, {ptrTy, ptrTy, i32Ty, i32Ty, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_span_release", voidTy, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_span_len", i32Ty, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_span_is_mutable", i32Ty, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_alloc_string_u16", ptrTy, {ptrTy, ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_string_len", i32Ty, {ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_string_char_code_at", i32Ty, {ptrTy, ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_string_concat", ptrTy, {ptrTy, ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_string_slice", ptrTy, {ptrTy, ptrTy, i32Ty, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_string_to_case", ptrTy, {ptrTy, ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_console_write", voidTy, {ptrTy, ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_string_to_strict_view", i32Ty, {ptrTy, ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_string_to_lossy_view", ptrTy, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_string_view_byte_len", i32Ty, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_string_view_byte_at", i32Ty, {ptrTy, ptrTy, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_map_entries", ptrTy, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_set_values", ptrTy, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_round_f16", f32Ty, {f64Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_f16_to_u16_bits", i32Ty, {f32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_u16_bits_to_f16", f32Ty, {i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_val_to_string_parts", ptrTy, {ptrTy, i16Ty, i64Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_alloc_env", ptrTy, {ptrTy, i32Ty, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_alloc_closure", ptrTy, {ptrTy, i32Ty, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_alloc_map", ptrTy, {ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_map_size", i32Ty, {ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_map_clear", voidTy, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_alloc_set", ptrTy, {ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_set_size", i32Ty, {ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_set_clear", voidTy, {ptrTy, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_div_i32", i32Ty, {ptrTy, i32Ty, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_rem_i32", i32Ty, {ptrTy, i32Ty, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_div_i64", i64Ty, {ptrTy, i64Ty, i64Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_rem_i64", i64Ty, {ptrTy, i64Ty, i64Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_shift_check", i32Ty, {ptrTy, i64Ty, i32Ty});
    MlirModuleBuilder::declareExtern("tsfg_rt_register_hot_native", i32Ty, {ptrTy, i32Ty, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_call_hot_local", i32Ty, {ptrTy, ptrTy, ptrTy, ptrTy, i32Ty, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_call_hot", i32Ty, {ptrTy, i32Ty, ptrTy, ptrTy, i32Ty, ptrTy});
    MlirModuleBuilder::declareExtern("tsfg_rt_call_host_fn", i32Ty,
                                     {ptrTy, ptrTy, usizeTy, ptrTy, i32Ty, ptrTy});

    // Functions taking or returning 16-byte TsfgVal by value follow target C ABI!
    // Both Win64 (`win64_c`) and Wasm32 (`wasm32_c`) return 16B TsfgVal via `sret` in arg 0
    // and pass 16B TsfgVal arguments via pointer (with `byval(%TsfgVal)` on wasm32).
    if (useSret) {
      MlirModuleBuilder::declareExtern("tsfg_rt_throw", voidTy, {ptrTy, ptrTy}, false, {1u});
      MlirModuleBuilder::declareExtern("tsfg_rt_take_exc", voidTy, {ptrTy, ptrTy}, true);
      MlirModuleBuilder::declareExtern("tsfg_rt_array_get", voidTy, {ptrTy, ptrTy, ptrTy, i32Ty}, true);
      MlirModuleBuilder::declareExtern("tsfg_rt_array_set", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false, {3u});
      MlirModuleBuilder::declareExtern("tsfg_rt_array_push", i32Ty, {ptrTy, ptrTy, ptrTy}, false, {2u});
      MlirModuleBuilder::declareExtern("tsfg_rt_array_pop", voidTy, {ptrTy, ptrTy, ptrTy}, true);
      MlirModuleBuilder::declareExtern("tsfg_rt_span_get", voidTy, {ptrTy, ptrTy, ptrTy, i32Ty}, true);
      MlirModuleBuilder::declareExtern("tsfg_rt_span_set", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false, {3u});
      MlirModuleBuilder::declareExtern("tsfg_rt_span_get_unchecked", voidTy, {ptrTy, ptrTy, ptrTy, i32Ty}, true);
      MlirModuleBuilder::declareExtern("tsfg_rt_span_set_unchecked", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false, {3u});
      MlirModuleBuilder::declareExtern("tsfg_rt_global_get", voidTy, {ptrTy, ptrTy, i32Ty}, true);
      MlirModuleBuilder::declareExtern("tsfg_rt_global_set", voidTy, {ptrTy, i32Ty, ptrTy}, false, {2u});
      MlirModuleBuilder::declareExtern("tsfg_rt_map_get", voidTy, {ptrTy, ptrTy, ptrTy, ptrTy}, true, {3u});
      MlirModuleBuilder::declareExtern("tsfg_rt_map_set", voidTy, {ptrTy, ptrTy, ptrTy, ptrTy}, false, {2u, 3u});
      MlirModuleBuilder::declareExtern("tsfg_rt_map_has", i32Ty, {ptrTy, ptrTy, ptrTy}, false, {2u});
      MlirModuleBuilder::declareExtern("tsfg_rt_map_delete", i32Ty, {ptrTy, ptrTy, ptrTy}, false, {2u});
      MlirModuleBuilder::declareExtern("tsfg_rt_set_add", voidTy, {ptrTy, ptrTy, ptrTy}, false, {2u});
      MlirModuleBuilder::declareExtern("tsfg_rt_set_has", i32Ty, {ptrTy, ptrTy, ptrTy}, false, {2u});
      MlirModuleBuilder::declareExtern("tsfg_rt_set_delete", i32Ty, {ptrTy, ptrTy, ptrTy}, false, {2u});
    } else {
      MlirModuleBuilder::declareExtern("tsfg_rt_throw", voidTy, {ptrTy, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_take_exc", sysvPairTy, {ptrTy});
      MlirModuleBuilder::declareExtern("tsfg_rt_array_get", sysvPairTy, {ptrTy, ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_array_set", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_array_push", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_array_pop", sysvPairTy, {ptrTy, ptrTy});
      MlirModuleBuilder::declareExtern("tsfg_rt_span_get", sysvPairTy, {ptrTy, ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_span_set", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_span_get_unchecked", sysvPairTy, {ptrTy, ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_span_set_unchecked", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_global_get", sysvPairTy, {ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_global_set", voidTy, {ptrTy, i32Ty, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_map_get", sysvPairTy, {ptrTy, ptrTy, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_map_set", voidTy, {ptrTy, ptrTy, i64Ty, i64Ty, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_map_has", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_map_delete", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_set_add", voidTy, {ptrTy, ptrTy, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_set_has", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_set_delete", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
    }
    declareScratchVecRuntimeSymbols(*this);
  }
}

std::pair<std::string, uint32_t> MlirModuleBuilder::internUtf16Global(const std::vector<uint16_t> &units) {
  auto it = strGlobals.find(units);
  if (it != strGlobals.end()) return it->second;
  std::string sym = ".tsfg_u16_" + std::to_string(strGlobals.size());
  uint32_t len = static_cast<uint32_t>(units.size());
  if (len > 0) {
    mlir::OpBuilder::InsertionGuard g(b);
    b.setInsertionPointToStart(module->getBody());
    auto arrTy = mlir::LLVM::LLVMArrayType::get(i16Ty, len);
    auto ranked = mlir::RankedTensorType::get({static_cast<int64_t>(len)}, i16Ty);
    auto dense = mlir::DenseElementsAttr::get(ranked, llvm::ArrayRef<uint16_t>(units));
    mlir::LLVM::GlobalOp::create(b, loc, arrTy, /*isConstant=*/true,
                                   mlir::LLVM::Linkage::Private, sym, dense, /*alignment=*/2);
  }
  strGlobals[units] = {sym, len};
  return {sym, len};
}

std::pair<std::string, uint32_t> MlirModuleBuilder::internUtf8Global(llvm::StringRef text) {
  std::string key = text.str();
  auto it = utf8Globals.find(key);
  if (it != utf8Globals.end()) return it->second;
  std::string sym = ".tsfg_u8_" + std::to_string(utf8Globals.size());
  uint32_t len = static_cast<uint32_t>(key.size());
  if (len > 0) {
    mlir::OpBuilder::InsertionGuard g(b);
    b.setInsertionPointToStart(module->getBody());
    std::vector<uint8_t> bytes(len + 1u, 0u);
    std::memcpy(bytes.data(), key.data(), len);
    auto arrTy = mlir::LLVM::LLVMArrayType::get(i8Ty, len + 1u);
    auto ranked = mlir::RankedTensorType::get({static_cast<int64_t>(len + 1u)}, i8Ty);
    auto dense = mlir::DenseElementsAttr::get(ranked, llvm::ArrayRef<uint8_t>(bytes));
    mlir::LLVM::GlobalOp::create(b, loc, arrTy, /*isConstant=*/true,
                                 mlir::LLVM::Linkage::Private, sym, dense, /*alignment=*/1);
  }
  utf8Globals[std::move(key)] = {sym, len};
  return {sym, len};
}

mlir::Value MlirModuleBuilder::callVoid(llvm::StringRef sym, mlir::ValueRange args) {
  mlir::LLVM::CallOp::create(b, loc, mlir::TypeRange{}, mlir::SymbolRefAttr::get(&ctx, sym), args);
  return {};
}

mlir::Value MlirModuleBuilder::callRet(llvm::StringRef sym, mlir::Type retTy, mlir::ValueRange args) {
  return mlir::LLVM::CallOp::create(b, loc, mlir::TypeRange{retTy}, mlir::SymbolRefAttr::get(&ctx, sym), args)
      .getResult();
}

void MlirModuleBuilder::callFuncVoid(llvm::StringRef sym, mlir::ValueRange args) {
  mlir::func::CallOp::create(b, loc, sym, mlir::TypeRange{}, args);
}

mlir::Value MlirModuleBuilder::callFuncRet(llvm::StringRef sym, mlir::Type retTy, mlir::ValueRange args) {
  return mlir::func::CallOp::create(b, loc, sym, mlir::TypeRange{retTy}, args).getResult(0);
}

// Canonical quiet NaN guard (strict IEEE 754 — matches R01/R05/R07 exact NaN contract!).
mlir::Value MlirModuleBuilder::canonF64(mlir::Value f) {
  auto isNan = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::UNO, f, f);
  auto bits = mlir::arith::BitcastOp::create(b, loc, i64Ty, f);
  auto qnan = cI64(static_cast<int64_t>(0x7ff8000000000000ULL));
  return mlir::arith::SelectOp::create(b, loc, isNan, qnan, bits);
}

mlir::Value MlirModuleBuilder::canonF32(mlir::Value f) {
  auto isNan = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::UNO, f, f);
  auto bits32 = mlir::arith::BitcastOp::create(b, loc, i32Ty, f);
  auto qnan32 = cI32(static_cast<int32_t>(0x7fc00000U));
  auto clean32 = mlir::arith::SelectOp::create(b, loc, isNan, qnan32, bits32);
  return mlir::arith::ExtUIOp::create(b, loc, i64Ty, clean32);
}

mlir::Value MlirModuleBuilder::payToF64(mlir::Value pay, llvm::StringRef tsfgTy) {
  if (tsfgTy == "f64" || tsfgTy == "number") return mlir::arith::BitcastOp::create(b, loc, f64Ty, pay);
  if (tsfgTy == "f32" || tsfgTy == "f16") {
    auto t32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, pay);
    mlir::Value f = mlir::arith::BitcastOp::create(b, loc, f32Ty, t32).getResult();
    return mlir::arith::ExtFOp::create(b, loc, f64Ty, f, mlir::arith::FastMathFlagsAttr{}).getResult();
  }
  if (tsfgTy == "i64" || tsfgTy == "isize") return mlir::arith::SIToFPOp::create(b, loc, f64Ty, pay);
  if (tsfgTy == "u64" || tsfgTy == "usize") return mlir::arith::UIToFPOp::create(b, loc, f64Ty, pay);
  if (tsfgTy == "u32" || tsfgTy == "u16" || tsfgTy == "u8") {
    auto t32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, pay);
    return mlir::arith::UIToFPOp::create(b, loc, f64Ty, t32);
  }
  auto t32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, pay);
  return mlir::arith::SIToFPOp::create(b, loc, f64Ty, t32);
}

mlir::Value MlirModuleBuilder::payToF32(mlir::Value pay, llvm::StringRef tsfgTy) {
  if (tsfgTy == "f32" || tsfgTy == "f16") {
    auto t32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, pay);
    return mlir::arith::BitcastOp::create(b, loc, f32Ty, t32);
  }
  auto d = payToF64(pay, tsfgTy);
  return mlir::arith::TruncFOp::create(b, loc, f32Ty, d, mlir::arith::RoundingModeAttr{},
                                         mlir::arith::FastMathFlagsAttr{}).getResult();
}

// All ValTag values whose payload holds a GC-managed `GcObject*` pointer!
mlir::Value MlirModuleBuilder::isGcPtrTag(mlir::Value tag) {
  auto t5 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_REF));
  auto t6 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_CLOSURE));
  auto t7 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_ARRAY));
  auto t8 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_SPAN));
  auto t9 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_STRING));
  auto t14 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_MAP));
  auto t15 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_SET));
  mlir::Value r = mlir::arith::OrIOp::create(b, loc, t5, t6);
  r = mlir::arith::OrIOp::create(b, loc, r, t7);
  r = mlir::arith::OrIOp::create(b, loc, r, t8);
  r = mlir::arith::OrIOp::create(b, loc, r, t9);
  r = mlir::arith::OrIOp::create(b, loc, r, t14);
  return mlir::arith::OrIOp::create(b, loc, r, t15);
}

void MlirModuleBuilder::emitTsfgRtStrEqHelper() {
mlir::OpBuilder::InsertionGuard g(b);
  b.setInsertionPointToEnd(module->getBody());
  auto fnTy = b.getFunctionType({ptrTy, ptrTy, ptrTy}, {i1Ty});
  auto eqFn = mlir::func::FuncOp::create(b, loc, "tsfg_rt_str_eq_helper", fnTy);
  eqFn.setPrivate();
  auto *entry = eqFn.addEntryBlock();
  auto *chkNull = new mlir::Block();
  auto *chkLen = new mlir::Block();
  auto *loopHdr = new mlir::Block();
  auto *loopBody = new mlir::Block();
  auto *retTrue = new mlir::Block();
  auto *retFalse = new mlir::Block();
  eqFn.getBody().push_back(chkNull);
  eqFn.getBody().push_back(chkLen);
  eqFn.getBody().push_back(loopHdr);
  eqFn.getBody().push_back(loopBody);
  eqFn.getBody().push_back(retTrue);
  eqFn.getBody().push_back(retFalse);

  b.setInsertionPointToStart(entry);
  mlir::Value eng = entry->getArgument(0);
  mlir::Value a = entry->getArgument(1);
  mlir::Value bStr = entry->getArgument(2);
  auto aInt = ptrToPay(a);
  auto bInt = ptrToPay(bStr);
  auto samePtr = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, aInt, bInt);
  mlir::cf::CondBranchOp::create(b, loc, samePtr, retTrue, chkNull);

  b.setInsertionPointToStart(chkNull);
  auto aNull = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, aInt, cI64(0));
  auto bNull = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, bInt, cI64(0));
  auto anyNull = mlir::arith::OrIOp::create(b, loc, aNull, bNull);
  mlir::cf::CondBranchOp::create(b, loc, anyNull, retFalse, chkLen);

  b.setInsertionPointToStart(chkLen);
  auto la = callRet("tsfg_rt_string_len", i32Ty, {a});
  auto lb = callRet("tsfg_rt_string_len", i32Ty, {bStr});
  auto lenEq = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, la, lb);
  auto idxSlot = mlir::LLVM::AllocaOp::create(b, loc, ptrTy, i32Ty, cI32(1), 4);
  mlir::LLVM::StoreOp::create(b, loc, cI32(0), idxSlot);
  mlir::cf::CondBranchOp::create(b, loc, lenEq, loopHdr, retFalse);

  b.setInsertionPointToStart(loopHdr);
  auto curI = mlir::LLVM::LoadOp::create(b, loc, i32Ty, idxSlot);
  auto cont = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::ult, curI, la);
  mlir::cf::CondBranchOp::create(b, loc, cont, loopBody, retTrue);

  b.setInsertionPointToStart(loopBody);
  auto ca = callRet("tsfg_rt_string_char_code_at", i32Ty, {eng, a, curI});
  auto cb = callRet("tsfg_rt_string_char_code_at", i32Ty, {eng, bStr, curI});
  auto chEq = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, ca, cb);
  auto nextI = mlir::arith::AddIOp::create(b, loc, curI, cI32(1));
  mlir::LLVM::StoreOp::create(b, loc, nextI, idxSlot);
  mlir::cf::CondBranchOp::create(b, loc, chEq, loopHdr, retFalse);

  b.setInsertionPointToStart(retTrue);
  mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI1(true)});
  b.setInsertionPointToStart(retFalse);
  mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI1(false)});
}

void MlirModuleBuilder::emitStrictEqHelper() {
  mlir::OpBuilder::InsertionGuard g(b);
  b.setInsertionPointToEnd(module->getBody());
  auto fnTy = b.getFunctionType({ptrTy, i16Ty, i64Ty, i16Ty, i64Ty, i1Ty}, {i1Ty});
  auto eqFn = mlir::func::FuncOp::create(b, loc, "tsfg_strict_eq_helper", fnTy);
  eqFn.setPrivate();
  auto *entry = eqFn.addEntryBlock();
  auto *numBlk = new mlir::Block();
  auto *nonNumBlk = new mlir::Block();
  auto *sameTagBlk = new mlir::Block();
  auto *chkStrBlk = new mlir::Block();
  auto *strBlk = new mlir::Block();
  auto *chkRefBlk = new mlir::Block();
  auto *payEqBlk = new mlir::Block();
  auto *retTrueBlk = new mlir::Block();
  auto *retFalseBlk = new mlir::Block();
  eqFn.getBody().push_back(numBlk);
  eqFn.getBody().push_back(nonNumBlk);
  eqFn.getBody().push_back(sameTagBlk);
  eqFn.getBody().push_back(chkStrBlk);
  eqFn.getBody().push_back(strBlk);
  eqFn.getBody().push_back(chkRefBlk);
  eqFn.getBody().push_back(payEqBlk);
  eqFn.getBody().push_back(retTrueBlk);
  eqFn.getBody().push_back(retFalseBlk);

  b.setInsertionPointToStart(entry);
  mlir::Value eng = entry->getArgument(0);
  mlir::Value lt = entry->getArgument(1);
  mlir::Value lp = entry->getArgument(2);
  mlir::Value rt = entry->getArgument(3);
  mlir::Value rp = entry->getArgument(4);
  mlir::Value svz = entry->getArgument(5);

  auto isSmallNum = [&](mlir::Value t) -> mlir::Value {
    auto tI32 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, t, cI16(TAG_I32));
    auto tU32 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, t, cI16(TAG_U32));
    auto tF32 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, t, cI16(TAG_F32));
    auto tF64 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, t, cI16(TAG_F64));
    return mlir::arith::OrIOp::create(b, loc,
                                      mlir::arith::OrIOp::create(b, loc, tI32, tU32),
                                      mlir::arith::OrIOp::create(b, loc, tF32, tF64));
  };
  auto bothNum = mlir::arith::AndIOp::create(b, loc, isSmallNum(lt), isSmallNum(rt));
  mlir::cf::CondBranchOp::create(b, loc, bothNum, numBlk, nonNumBlk);

  b.setInsertionPointToStart(numBlk);
  auto dynNumToF64 = [&](mlir::Value tag, mlir::Value pay) -> mlir::Value {
    auto t32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, pay);
    auto fromI32 = mlir::arith::SIToFPOp::create(b, loc, f64Ty, t32).getResult();
    auto fromU32 = mlir::arith::UIToFPOp::create(b, loc, f64Ty, t32).getResult();
    auto f32v = mlir::arith::BitcastOp::create(b, loc, f32Ty, t32).getResult();
    auto fromF32 = mlir::arith::ExtFOp::create(b, loc, f64Ty, f32v, mlir::arith::FastMathFlagsAttr{}).getResult();
    auto fromF64 = mlir::arith::BitcastOp::create(b, loc, f64Ty, pay).getResult();
    mlir::Value res = fromI32;
    res = mlir::arith::SelectOp::create(
        b, loc, mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_U32)),
        fromU32, res);
    res = mlir::arith::SelectOp::create(
        b, loc, mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_F32)),
        fromF32, res);
    res = mlir::arith::SelectOp::create(
        b, loc, mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_F64)),
        fromF64, res);
    return res;
  };
  auto lf = dynNumToF64(lt, lp);
  auto rf = dynNumToF64(rt, rp);
  auto oeq = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::OEQ, lf, rf);
  auto lNan = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::UNO, lf, lf);
  auto rNan = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::UNO, rf, rf);
  auto bothNan = mlir::arith::AndIOp::create(b, loc, lNan, rNan);
  auto svzMatch = mlir::arith::AndIOp::create(b, loc, svz, bothNan);
  auto numRes = mlir::arith::OrIOp::create(b, loc, oeq, svzMatch);
  mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{numRes});

  b.setInsertionPointToStart(nonNumBlk);
  auto sameTag = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lt, rt);
  mlir::cf::CondBranchOp::create(b, loc, sameTag, sameTagBlk, retFalseBlk);

  b.setInsertionPointToStart(sameTagBlk);
  auto isU = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lt, cI16(TAG_UNDEF));
  auto isN = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lt, cI16(TAG_NULL));
  auto isNullish = mlir::arith::OrIOp::create(b, loc, isU, isN);
  mlir::cf::CondBranchOp::create(b, loc, isNullish, retTrueBlk, chkStrBlk);

  b.setInsertionPointToStart(chkStrBlk);
  auto isStr = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lt, cI16(TAG_STRING));
  mlir::cf::CondBranchOp::create(b, loc, isStr, strBlk, chkRefBlk);

  b.setInsertionPointToStart(strBlk);
  {
    auto se = callFuncRet("tsfg_rt_str_eq_helper", i1Ty, {eng, payToPtr(lp), payToPtr(rp)});
    mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{se});
  }

  b.setInsertionPointToStart(chkRefBlk);
  mlir::cf::BranchOp::create(b, loc, payEqBlk);

  b.setInsertionPointToStart(payEqBlk);
  auto payEq = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lp, rp);
  mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{payEq});

  b.setInsertionPointToStart(retTrueBlk);
  mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI1(true)});

  b.setInsertionPointToStart(retFalseBlk);
  mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI1(false)});
}

void MlirModuleBuilder::emitValToStringHelper() {
  mlir::OpBuilder::InsertionGuard g(b);
  b.setInsertionPointToEnd(module->getBody());
  auto fnTy = b.getFunctionType({ptrTy, i16Ty, i64Ty}, {i64Ty});
  auto fn = mlir::func::FuncOp::create(b, loc, "tsfg_val_to_string_helper", fnTy);
  fn.setPrivate();
  fn.setNoInline(true);

  auto *entry = fn.addEntryBlock();
  b.setInsertionPointToStart(entry);
  {
    auto p = callRet("tsfg_rt_val_to_string_parts", ptrTy,
                     {entry->getArgument(0), entry->getArgument(1), entry->getArgument(2)});
    mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{ptrToPay(p)});
  }
}

void MlirModuleBuilder::storeTsfgVal(mlir::Value valPtr, BoxedVal v) {
  auto pTag = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 0});
  auto pFlags = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 1});
  auto pAux = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 2});
  auto pPay = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 3});
  mlir::LLVM::StoreOp::create(b, loc, v.tag, pTag);
  mlir::LLVM::StoreOp::create(b, loc, cI16(0), pFlags);
  mlir::LLVM::StoreOp::create(b, loc, cI32(0), pAux);
  mlir::LLVM::StoreOp::create(b, loc, v.pay, pPay);
}

BoxedVal MlirModuleBuilder::loadTsfgVal(mlir::Value valPtr) {
  auto pTag = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 0});
  auto pPay = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 3});
  auto tag = mlir::LLVM::LoadOp::create(b, loc, i16Ty, pTag);
  auto pay = mlir::LLVM::LoadOp::create(b, loc, i64Ty, pPay);
  return {tag, pay};
}

// Pack BoxedVal into two i64 words for SysV AMD64 ABI (`{ tag: u16, flags: u16, aux: u32, payload: u64 }`)
std::pair<mlir::Value, mlir::Value> MlirModuleBuilder::packSysvTsfgVal(BoxedVal v) {
  auto lo = mlir::arith::ExtUIOp::create(b, loc, i64Ty, v.tag);
  return {lo, v.pay};
}

BoxedVal MlirModuleBuilder::unpackSysvTsfgVal(mlir::Value pairVal) {
  auto lo = mlir::LLVM::ExtractValueOp::create(b, loc, pairVal, llvm::ArrayRef<int64_t>{0});
  auto hi = mlir::LLVM::ExtractValueOp::create(b, loc, pairVal, llvm::ArrayRef<int64_t>{1});
  auto tag = mlir::arith::TruncIOp::create(b, loc, i16Ty, lo);
  return {tag, hi};
}

void MlirModuleBuilder::collectAllDescendants(const std::string &typeId, std::vector<const HirTypeDecl *> &out) const {
  if (const auto *td = prog.findType(typeId)) out.push_back(td);
  auto it = subclassesByBase.find(typeId);
  if (it != subclassesByBase.end()) {
    for (const auto &subId : it->second) collectAllDescendants(subId, out);
  }
}

BoxedVal FnLowerer::emitObjFieldGet(mlir::Value objPtr, int32_t fieldIndex, llvm::StringRef ownerType,
                                    llvm::StringRef fieldName, llvm::StringRef resType) {
  auto loadAt = [&](int32_t idx) -> BoxedVal {
    auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * idx)});
    auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * idx + 1)});
    auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
    auto isRef = mb.isGcPtrTag(tag);
    auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(idx)});
    auto finalPay = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay);
    return {tag, finalPay};
  };

  std::vector<std::pair<int64_t, int32_t>> armSlots;
  auto addOne = [&](const HirTypeDecl *td) {
    for (const auto &f : td->fields) {
      if (f.name == fieldName && f.index >= 0) {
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
      if (const auto *implTd = mb.prog.findType(implId)) addOne(implTd);
    }
    for (const auto &cand : mb.prog.types) {
      if (cand.id == root->id) continue;
      for (const HirTypeDecl *p = cand.baseClass.empty() ? nullptr : mb.prog.findType(cand.baseClass);
           p != nullptr; p = p->baseClass.empty() ? nullptr : mb.prog.findType(p->baseClass)) {
        if (p->id == root->id) { addOne(&cand); break; }
      }
    }
  };
  for (const auto &arm : splitUnionArmsAot(stripNullish(ownerType))) {
    if (const auto *td = mb.prog.findType(arm)) addTypeFamily(td);
  }

  if (fieldIndex >= 0) {
    bool allMatchDirect = true;
    for (const auto &p : armSlots) {
      if (p.second != fieldIndex) { allMatchDirect = false; break; }
    }
    if (allMatchDirect) return loadAt(fieldIndex);
  } else {
    if (armSlots.empty()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    int32_t commonIdx = armSlots[0].second;
    bool allSame = true;
    for (const auto &p : armSlots) {
      if (p.second != commonIdx) { allSame = false; break; }
    }
    if (allSame) return loadAt(commonIdx);
  }

  auto resSlot = allocLocalSlot(resType.str());
  storeSlot(resSlot, fieldIndex >= 0 ? loadAt(fieldIndex) : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)});
  auto tid = mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {objPtr});
  auto *doneB = createBlock();
  for (size_t i = 0; i < armSlots.size(); ++i) {
    auto *hitB = createBlock();
    auto *nextB = (i + 1 < armSlots.size()) ? createBlock() : doneB;
    auto eq = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, tid,
                                          mb.cI64(armSlots[i].first));
    mlir::cf::CondBranchOp::create(mb.b, loc(), eq, hitB, nextB);
    mb.b.setInsertionPointToStart(hitB);
    storeSlot(resSlot, loadAt(armSlots[i].second));
    mlir::cf::BranchOp::create(mb.b, loc(), doneB);
    if (i + 1 < armSlots.size()) mb.b.setInsertionPointToStart(nextB);
  }
  mb.b.setInsertionPointToStart(doneB);
  return loadSlot(resSlot);
}

} // namespace tsfg::unified::aot
