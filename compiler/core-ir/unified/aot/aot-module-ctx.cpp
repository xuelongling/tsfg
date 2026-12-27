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
  t = t.trim();
  t.consume_front("ro:");
  t = t.trim();
  if (t == "i32" || t == "i8" || t == "i16" || t == "fx32") return TAG_I32;
  if (t == "u32" || t == "u8" || t == "u16") return TAG_U32;
  if (t == "i64" || t == "isize" || t == "fx64" || t == "Vec2fx") return TAG_I64;
  if (t == "u64" || t == "usize" || t == "Entity" || isHandleType(t)) return TAG_U64;
  if (t == "f32" || t == "f16") return TAG_F32;
  if (t == "f64" || t == "number") return TAG_F64;
  if (t == "bool" || t == "boolean") return TAG_BOOL;
  if (t == "string" || isStringViewType(t)) return TAG_STRING;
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

bool mayHoldGcPtrTypeAot(llvm::StringRef rawTy) {
  llvm::StringRef t = rawTy.trim();
  if (t.empty()) return true;
  auto arms = splitUnionArmsAot(t);
  if (arms.empty()) return true;
  for (auto a : arms) {
    a.consume_front("ro:");
    a = a.trim();
    bool nonGc = (a == "void" || a == "undefined" || a == "null" ||
                  a == "bool" || a == "boolean" ||
                  a == "i8" || a == "u8" || a == "i16" || a == "u16" ||
                  a == "i32" || a == "u32" || a == "i64" || a == "u64" ||
                  a == "isize" || a == "usize" ||
                  a == "f16" || a == "f32" || a == "f64" || a == "number" ||
                  a == "Vec2f" || a == "Vec3f" || a == "Vec4f" ||
                  a == "Quatf" || a == "Mat4f" || a == "ScratchArena" ||
                  a == "Entity" || a == "ByteReader" || a == "ByteWriter" ||
                  a == "fx32" || a == "fx64" || a == "Vec2fx" ||
                  isHandleType(a) || isScratchSpanType(a));
    if (!nonGc) return true;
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

static llvm::StringRef stripBalancedOuterParensAot(llvm::StringRef x) {
  x = x.trim();
  while (x.size() >= 2 && x.front() == '(' && x.back() == ')') {
    int d = 0;
    bool wrapsAll = true;
    for (size_t i = 0; i + 1 < x.size(); ++i) {
      if (x[i] == '(') d++;
      else if (x[i] == ')') {
        d--;
        if (d == 0) { wrapsAll = false; break; }
      }
    }
    if (!wrapsAll || d != 1) break;
    x = x.slice(1, x.size() - 1).trim();
  }
  return x;
}

bool isPackedRefElemTypeAot(llvm::StringRef elemTy, const HirProgram &prog) {
  llvm::StringRef t = stripBalancedOuterParensAot(elemTy);
  if (t.empty() || isDynamicTypeAot(t)) return false;
  bool sawClassRef = false;
  for (auto arm : splitUnionArmsAot(t)) {
    arm = arm.trim();
    if (arm.empty() || isDynamicTypeAot(arm)) return false;
    if (arm == "null") continue;
    if (arm == "undefined" || arm == "void") return false;
    if (isTupleTypeAot(arm) || defaultTagForType(arm) != TAG_REF) return false;
    const HirTypeDecl *td = prog.findType(arm);
    if (!td) {
      size_t lt = arm.find('<');
      if (lt != llvm::StringRef::npos && arm.ends_with(">")) {
        td = prog.findType(arm.slice(0, lt).trim());
      }
    }
    if (!td) return false;
    if (td->kind == "class") {
      sawClassRef = true;
      continue;
    }
    if (td->kind == "interface" && !td->implementingClasses.empty()) {
      bool allClass = true;
      for (const auto &implId : td->implementingClasses) {
        const HirTypeDecl *implTd = prog.findType(implId);
        if (!implTd || implTd->kind != "class") {
          allClass = false;
          break;
        }
      }
      if (allClass) {
        sawClassRef = true;
        continue;
      }
    }
    return false;
  }
  return sawClassRef;
}

std::string unwrapArrayElemTypeAot(llvm::StringRef rawType) {
  std::string s = stripNullish(rawType);
  llvm::StringRef t = stripBalancedOuterParensAot(s);
  t.consume_front("ro:");
  t = stripBalancedOuterParensAot(t);
  if (t.starts_with("Array<") && t.ends_with(">")) return stripBalancedOuterParensAot(t.slice(6, t.size() - 1)).str();
  if (t.starts_with("ReadonlyArray<") && t.ends_with(">")) return stripBalancedOuterParensAot(t.slice(14, t.size() - 1)).str();
  if (t.ends_with("[]")) return stripBalancedOuterParensAot(t.drop_back(2)).str();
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
    if (auto it = fnIdxById.find(tok.str()); it != fnIdxById.end()) {
      if (prog.functions[it->second].kind != "gpu_kernel" && !vmTierFnMask[it->second]) {
        emitFnMask[it->second] = true;
        matched = true;
      }
    }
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
      if (useLinuxX64FastIntrinsics()) {
        MlirModuleBuilder::declareExtern("tsfg_rt_map_get_i32", voidTy, {ptrTy, ptrTy, ptrTy, i32Ty}, true);
        MlirModuleBuilder::declareExtern("tsfg_rt_map_set_i32", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false, {3u});
        MlirModuleBuilder::declareExtern("tsfg_rt_map_has_i32", i32Ty, {ptrTy, ptrTy, i32Ty});
        MlirModuleBuilder::declareExtern("tsfg_rt_set_add_i32", voidTy, {ptrTy, ptrTy, i32Ty});
        MlirModuleBuilder::declareExtern("tsfg_rt_set_has_i32", i32Ty, {ptrTy, ptrTy, i32Ty});
        MlirModuleBuilder::declareExtern("tsfg_rt_map_get_ref", voidTy, {ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, true);
        MlirModuleBuilder::declareExtern("tsfg_rt_map_set_ref", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy, ptrTy}, false, {4u});
        MlirModuleBuilder::declareExtern("tsfg_rt_map_has_ref", i32Ty, {ptrTy, ptrTy, i32Ty, ptrTy});
        MlirModuleBuilder::declareExtern("tsfg_rt_set_add_ref", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy});
        MlirModuleBuilder::declareExtern("tsfg_rt_set_has_ref", i32Ty, {ptrTy, ptrTy, i32Ty, ptrTy});
      }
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
      if (useLinuxX64FastIntrinsics()) {
        MlirModuleBuilder::declareExtern("tsfg_rt_map_get_i32", sysvPairTy, {ptrTy, ptrTy, i32Ty});
        MlirModuleBuilder::declareExtern("tsfg_rt_map_set_i32", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty});
        MlirModuleBuilder::declareExtern("tsfg_rt_map_has_i32", i32Ty, {ptrTy, ptrTy, i32Ty});
        MlirModuleBuilder::declareExtern("tsfg_rt_set_add_i32", voidTy, {ptrTy, ptrTy, i32Ty});
        MlirModuleBuilder::declareExtern("tsfg_rt_set_has_i32", i32Ty, {ptrTy, ptrTy, i32Ty});
        MlirModuleBuilder::declareExtern("tsfg_rt_map_get_ref", sysvPairTy, {ptrTy, ptrTy, i32Ty, ptrTy});
        MlirModuleBuilder::declareExtern("tsfg_rt_map_set_ref", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy, i64Ty, i64Ty});
        MlirModuleBuilder::declareExtern("tsfg_rt_map_has_ref", i32Ty, {ptrTy, ptrTy, i32Ty, ptrTy});
        MlirModuleBuilder::declareExtern("tsfg_rt_set_add_ref", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy});
        MlirModuleBuilder::declareExtern("tsfg_rt_set_has_ref", i32Ty, {ptrTy, ptrTy, i32Ty, ptrTy});
      }
    }
    if (!opts.isHotHostModule) {
      MlirModuleBuilder::declareExtern("tsfg_rt_vec4_pack", i64Ty, {ptrTy, f32Ty, f32Ty, f32Ty, f32Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_vec4_unpack", i32Ty, {ptrTy, i32Ty, i32Ty, i64Ty, ptrTy});
      MlirModuleBuilder::declareExtern("tsfg_rt_mat4_pack", i64Ty, {ptrTy, ptrTy});
      MlirModuleBuilder::declareExtern("tsfg_rt_mat4_unpack", i32Ty, {ptrTy, i32Ty, i64Ty, ptrTy});
    }
    if (useLinuxX64FastIntrinsics()) {
      MlirModuleBuilder::declareExtern("__tsfg_rt_str_strict_check", voidTy, {ptrTy, ptrTy});
      MlirModuleBuilder::declareExtern("__tsfg_noalias_view_ptr", ptrTy, {ptrTy, i32Ty, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_fuel_loop_begin", i64Ty, {ptrTy});
      MlirModuleBuilder::declareExtern("__tsfg_rt_fuel_loop_commit", voidTy, {ptrTy, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_get_scalar_direct", i64Ty, {ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_set_scalar_direct", voidTy, {ptrTy, i32Ty, i64Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_get_ref_direct", ptrTy, {ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_set_ref_direct", voidTy,
                                       {ptrTy, ptrTy, i32Ty, i32Ty, ptrTy});
      MlirModuleBuilder::declareExtern("__tsfg_rt_alloc_compact_obj", ptrTy, {ptrTy, i64Ty, i32Ty, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_get_scalar_compact16", i64Ty, {ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_set_scalar_compact16", voidTy, {ptrTy, i32Ty, i64Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_get_ref_compact16", ptrTy, {ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_set_ref_compact16", voidTy,
                                       {ptrTy, ptrTy, i32Ty, i32Ty, ptrTy});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_get_scalar_compact8", i64Ty, {ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_set_scalar_compact8", voidTy, {ptrTy, i32Ty, i64Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_get_ref_compact8", ptrTy, {ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_set_ref_compact8", voidTy,
                                       {ptrTy, ptrTy, i32Ty, i32Ty, ptrTy});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_get_scalar_gc112", i64Ty, {ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_set_scalar_gc112", voidTy, {ptrTy, i32Ty, i64Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_get_ref_gc112", ptrTy, {ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_obj_set_ref_gc112", voidTy,
                                       {ptrTy, ptrTy, i32Ty, ptrTy});
      MlirModuleBuilder::declareExtern("__tsfg_rt_packed_arr_get", sysvPairTy,
                                       {ptrTy, ptrTy, i32Ty, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_packed_arr_set", voidTy,
                                       {ptrTy, ptrTy, i32Ty, i32Ty, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_packed_arr_push", i32Ty,
                                       {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_packed_arr_pop", sysvPairTy,
                                       {ptrTy, ptrTy, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_scratch_get_typed", i64Ty,
                                       {ptrTy, i64Ty, i32Ty, i32Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_scratch_set_typed", voidTy,
                                       {ptrTy, i64Ty, i32Ty, i32Ty, i16Ty, i64Ty});
      MlirModuleBuilder::declareExtern("__tsfg_rt_byte_op_fast", sysvPairTy,
                                       {ptrTy, i32Ty, i16Ty, i64Ty, i16Ty, i64Ty});
      MlirModuleBuilder::declareExtern("tsfg_rt_string_eq", i32Ty, {ptrTy, ptrTy});
    }
    MlirModuleBuilder::declareExtern("memset", ptrTy, {ptrTy, i32Ty, usizeTy});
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

// Canonical quiet NaN guard in pure XMM float domain before bitcast (strict IEEE 754 — lets LLVM
// InstCombine cancel bitcast(bitcast(cleanF)) across promoted LocalSlots with zero GPR movq!).
mlir::Value MlirModuleBuilder::canonF64(mlir::Value f) {
  if (currentFnFastMath) {
    return mlir::arith::BitcastOp::create(b, loc, i64Ty, f);
  }
  auto isNan = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::UNO, f, f);
  auto qnanF = mlir::arith::BitcastOp::create(b, loc, f64Ty, cI64(static_cast<int64_t>(0x7ff8000000000000ULL)));
  auto cleanF = mlir::arith::SelectOp::create(b, loc, isNan, qnanF, f);
  return mlir::arith::BitcastOp::create(b, loc, i64Ty, cleanF);
}

mlir::Value MlirModuleBuilder::canonF32(mlir::Value f) {
  if (currentFnFastMath) {
    auto clean32 = mlir::arith::BitcastOp::create(b, loc, i32Ty, f);
    return mlir::arith::ExtUIOp::create(b, loc, i64Ty, clean32);
  }
  auto isNan = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::UNO, f, f);
  auto qnanF = mlir::arith::BitcastOp::create(b, loc, f32Ty, cI32(static_cast<int32_t>(0x7fc00000U)));
  auto cleanF = mlir::arith::SelectOp::create(b, loc, isNan, qnanF, f);
  auto clean32 = mlir::arith::BitcastOp::create(b, loc, i32Ty, cleanF);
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
  b.setInsertionPointToStart(entry);
  mlir::Value eng = entry->getArgument(0);
  mlir::Value a = entry->getArgument(1);
  mlir::Value bStr = entry->getArgument(2);
  if (useLinuxX64FastIntrinsics()) {
    auto eq32 = callRet("tsfg_rt_string_eq", i32Ty, {a, bStr});
    auto isEq = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::ne, eq32, cI32(0));
    mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{isEq});
    return;
  }
  auto *nonIdBlk = new mlir::Block();
  auto *lenBlk = new mlir::Block();
  auto *loopHdrBlk = new mlir::Block();
  loopHdrBlk->addArgument(i32Ty, loc);
  auto *loopBodyBlk = new mlir::Block();
  auto *retTrueBlk = new mlir::Block();
  auto *retFalseBlk = new mlir::Block();
  eqFn.getBody().push_back(nonIdBlk);
  eqFn.getBody().push_back(lenBlk);
  eqFn.getBody().push_back(loopHdrBlk);
  eqFn.getBody().push_back(loopBodyBlk);
  eqFn.getBody().push_back(retTrueBlk);
  eqFn.getBody().push_back(retFalseBlk);

  auto aPay = ptrToPay(a);
  auto bPay = ptrToPay(bStr);
  auto samePtr = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, aPay, bPay);
  mlir::cf::CondBranchOp::create(b, loc, samePtr, retTrueBlk, nonIdBlk);

  b.setInsertionPointToStart(nonIdBlk);
  auto aNull = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, aPay, cI64(0));
  auto bNull = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, bPay, cI64(0));
  auto eitherNull = mlir::arith::OrIOp::create(b, loc, aNull, bNull);
  mlir::cf::CondBranchOp::create(b, loc, eitherNull, retFalseBlk, lenBlk);

  b.setInsertionPointToStart(lenBlk);
  auto la = callRet("tsfg_rt_string_len", i32Ty, {a});
  auto lb = callRet("tsfg_rt_string_len", i32Ty, {bStr});
  auto lenEq = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, la, lb);
  mlir::cf::CondBranchOp::create(b, loc, lenEq, loopHdrBlk, mlir::ValueRange{cI32(0)},
                                 retFalseBlk, mlir::ValueRange{});

  b.setInsertionPointToStart(loopHdrBlk);
  mlir::Value idx = loopHdrBlk->getArgument(0);
  auto inRange = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::slt, idx, la);
  mlir::cf::CondBranchOp::create(b, loc, inRange, loopBodyBlk, retTrueBlk);

  b.setInsertionPointToStart(loopBodyBlk);
  auto ca = callRet("tsfg_rt_string_char_code_at", i32Ty, {eng, a, idx});
  auto cb = callRet("tsfg_rt_string_char_code_at", i32Ty, {eng, bStr, idx});
  auto chEq = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, ca, cb);
  auto nextIdx = mlir::arith::AddIOp::create(b, loc, idx, cI32(1));
  mlir::cf::CondBranchOp::create(b, loc, chEq, loopHdrBlk, mlir::ValueRange{nextIdx},
                                 retFalseBlk, mlir::ValueRange{});

  b.setInsertionPointToStart(retTrueBlk);
  mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI1(true)});

  b.setInsertionPointToStart(retFalseBlk);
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

bool MlirModuleBuilder::canUseUnboxedAbi(uint32_t idx) const {
  if (isWasm32) return false;
  if (opts.aotProfile == AotProfile::DevHotreload || opts.optLevel < 2) return false;
  if (!shouldEmitFn(idx) || idx >= prog.functions.size()) return false;
  const auto &hf = prog.functions[idx];
  if (hf.kind == "ecs_system" || hf.kind == "gpu_kernel" || hf.ecsSystem.has_value() || hf.gpuKernel.has_value()) {
    return false;
  }
  return hf.params.size() <= 16;
}

std::string MlirModuleBuilder::getUnboxedSym(uint32_t idx) const {
  const auto &hf = prog.functions[idx];
  auto it = fnSymById.find(hf.id);
  if (it == fnSymById.end()) return "";
  return "__tsfg_ub_" + it->second;
}

bool MlirModuleBuilder::isConfirmedNonGcField(llvm::StringRef ownerType, int32_t fieldIndex,
                                              llvm::StringRef fieldName) const {
  if (fieldIndex < 0) return false;
  llvm::StringRef cleanOwner = ownerType.trim();
  if (cleanOwner.empty() || isDynamicTypeAot(cleanOwner)) return false;
  bool foundAny = false;
  bool allNonGc = true;
  auto checkTd = [&](const HirTypeDecl *td) {
    bool foundInTd = false;
    for (const auto &f : td->fields) {
      if ((fieldName.empty() && f.index == fieldIndex) || (!fieldName.empty() && f.name == fieldName)) {
        foundInTd = true;
        foundAny = true;
        if (f.index != fieldIndex || f.type.empty() || mayHoldGcPtrTypeAot(f.type)) {
          allNonGc = false;
        }
        break;
      }
    }
    if (!foundInTd && !fieldName.empty()) {
      for (const HirTypeDecl *b = td->baseClass.empty() ? nullptr : prog.findType(td->baseClass);
           b != nullptr; b = b->baseClass.empty() ? nullptr : prog.findType(b->baseClass)) {
        for (const auto &bf : b->fields) {
          if (bf.name == fieldName) {
            foundInTd = true;
            foundAny = true;
            if (bf.index != fieldIndex || bf.type.empty() || mayHoldGcPtrTypeAot(bf.type)) {
              allNonGc = false;
            }
            break;
          }
        }
        if (foundInTd) break;
      }
    }
  };
  for (auto arm : splitUnionArmsAot(cleanOwner)) {
    arm = arm.trim();
    if (arm.empty() || arm == "null" || arm == "undefined") continue;
    const auto *root = prog.findType(arm);
    if (!root) return false;
    checkTd(root);
    for (const auto &implId : root->implementingClasses) {
      if (const auto *implTd = prog.findType(implId)) checkTd(implTd);
    }
    for (const auto &cand : prog.types) {
      if (cand.id == root->id) continue;
      for (const HirTypeDecl *p = cand.baseClass.empty() ? nullptr : prog.findType(cand.baseClass);
           p != nullptr; p = p->baseClass.empty() ? nullptr : prog.findType(p->baseClass)) {
        if (p->id == root->id) { checkTd(&cand); break; }
      }
    }
  }
  return foundAny && allNonGc;
}

bool MlirModuleBuilder::isConfirmedManagedRefField(llvm::StringRef ownerType, int32_t fieldIndex,
                                                   llvm::StringRef fieldName) const {
  if (fieldIndex < 0) return false;
  llvm::StringRef cleanOwner = ownerType.trim();
  if (cleanOwner.empty() || isDynamicTypeAot(cleanOwner)) return false;
  auto isRefOrNullOnly = [&](llvm::StringRef rawTy) -> bool {
    rawTy = rawTy.trim();
    if (rawTy.empty() || isDynamicTypeAot(rawTy)) return false;
    bool sawRef = false;
    for (auto arm : splitUnionArmsAot(rawTy)) {
      arm = arm.trim();
      if (arm.empty()) return false;
      if (arm == "null" || arm == "undefined") continue;
      uint16_t dt = defaultTagForType(arm);
      if ((dt >= 5 && dt <= 9) || dt == 14 || dt == 15) {
        sawRef = true;
      } else {
        return false;
      }
    }
    return sawRef;
  };
  bool foundAny = false;
  bool allRef = true;
  auto checkTd = [&](const HirTypeDecl *td) {
    for (const auto &f : td->fields) {
      if ((fieldName.empty() && f.index == fieldIndex) || (!fieldName.empty() && f.name == fieldName)) {
        foundAny = true;
        if (f.index != fieldIndex || !isRefOrNullOnly(f.type)) allRef = false;
        return;
      }
    }
    for (const HirTypeDecl *b = td->baseClass.empty() ? nullptr : prog.findType(td->baseClass);
         b != nullptr; b = b->baseClass.empty() ? nullptr : prog.findType(b->baseClass)) {
      for (const auto &bf : b->fields) {
        if (bf.name == fieldName) {
          foundAny = true;
          if (bf.index != fieldIndex || !isRefOrNullOnly(bf.type)) allRef = false;
          return;
        }
      }
    }
  };
  for (auto arm : splitUnionArmsAot(cleanOwner)) {
    arm = arm.trim();
    if (arm.empty() || arm == "null" || arm == "undefined") continue;
    const auto *root = prog.findType(arm);
    if (!root) return false;
    checkTd(root);
    for (const auto &implId : root->implementingClasses) {
      if (const auto *implTd = prog.findType(implId)) checkTd(implTd);
    }
    for (const auto &cand : prog.types) {
      if (cand.id == root->id) continue;
      for (const HirTypeDecl *p = cand.baseClass.empty() ? nullptr : prog.findType(cand.baseClass);
           p != nullptr; p = p->baseClass.empty() ? nullptr : prog.findType(p->baseClass)) {
        if (p->id == root->id) { checkTd(&cand); break; }
      }
    }
  }
  return foundAny && allRef;
}

bool MlirModuleBuilder::isConfirmedValidFieldSlot(llvm::StringRef ownerType, int32_t fieldIndex,
                                                  llvm::StringRef fieldName,
                                                  int32_t &exactTotalFieldsOut) const {
  exactTotalFieldsOut = -1;
  if (fieldIndex < 0 || fieldIndex > 1024) return false;
  llvm::StringRef cleanOwner = ownerType.trim();
  if (cleanOwner.empty() || isDynamicTypeAot(cleanOwner)) return false;

  bool foundConcrete = false;
  bool allValid = true;
  bool exactTotalConsistent = true;
  int32_t commonTotalFields = -1;

  auto inspectConcreteTd = [&](const HirTypeDecl *td) {
    if (!td) {
      allValid = false;
      return;
    }
    if (td->kind == "interface") return;
    if (td->kind != "class" && td->kind != "value" && td->kind != "struct_lit" && td->kind != "tuple") {
      allValid = false;
      return;
    }
    foundConcrete = true;
    bool matchedField = false;
    int32_t totalF = static_cast<int32_t>(std::max<size_t>(td->fields.size(), 1));
    for (const auto &f : td->fields) {
      if (f.index + 1 > totalF) totalF = f.index + 1;
      if ((fieldName.empty() && f.index == fieldIndex) || (!fieldName.empty() && f.name == fieldName)) {
        if (f.index == fieldIndex) matchedField = true;
      }
    }
    if (!matchedField && !fieldName.empty()) {
      for (const HirTypeDecl *b = td->baseClass.empty() ? nullptr : prog.findType(td->baseClass);
           b != nullptr; b = b->baseClass.empty() ? nullptr : prog.findType(b->baseClass)) {
        for (const auto &bf : b->fields) {
          if (bf.index + 1 > totalF) totalF = bf.index + 1;
          if (bf.name == fieldName && bf.index == fieldIndex) {
            matchedField = true;
            break;
          }
        }
        if (matchedField) break;
      }
    }
    if (!matchedField || fieldIndex >= totalF) {
      allValid = false;
      return;
    }
    // `struct_lit` allocated via structural typing may carry extra properties beyond `td->fields`,
    // whereas `class` (`new`), `value`, and `tuple` have exact fixed `nFields == totalF` at allocation.
    if (td->kind != "class" && td->kind != "value" && td->kind != "tuple") {
      exactTotalConsistent = false;
    } else if (commonTotalFields < 0) {
      commonTotalFields = totalF;
    } else if (commonTotalFields != totalF) {
      exactTotalConsistent = false;
    }
  };

  for (auto arm : splitUnionArmsAot(cleanOwner)) {
    arm = arm.trim();
    if (arm.empty() || arm == "null" || arm == "undefined") continue;
    const auto *root = prog.findType(arm);
    if (!root) return false;
    if (root->kind == "interface") {
      // An interface may also be satisfied by anonymous object literals (`struct_lit`), so
      // fail closed on interface receivers to preserve dynamic bounds safety.
      return false;
    }
    inspectConcreteTd(root);
    for (const auto &implId : root->implementingClasses) {
      inspectConcreteTd(prog.findType(implId));
    }
    for (const auto &cand : prog.types) {
      if (cand.id == root->id) continue;
      for (const HirTypeDecl *p = cand.baseClass.empty() ? nullptr : prog.findType(cand.baseClass);
           p != nullptr; p = p->baseClass.empty() ? nullptr : prog.findType(p->baseClass)) {
        if (p->id == root->id) {
          inspectConcreteTd(&cand);
          break;
        }
      }
    }
    if (!allValid) return false;
  }

  if (!foundConcrete || !allValid) return false;
  if (exactTotalConsistent && commonTotalFields > 0) {
    exactTotalFieldsOut = commonTotalFields;
  }
  return true;
}


namespace {

bool exprRefsThis(const HirExpr *e) {
  if (!e) return false;
  if (e->kind == "this" || (e->kind == "local" && e->name == "this")) return true;
  if (exprRefsThis(e->left.get()) || exprRefsThis(e->right.get()) || exprRefsThis(e->cond.get()) ||
      exprRefsThis(e->thenExpr.get()) || exprRefsThis(e->elseExpr.get()) || exprRefsThis(e->receiver.get())) {
    return true;
  }
  for (const auto &a : e->args) if (exprRefsThis(a.get())) return true;
  for (const auto &p : e->props) if (exprRefsThis(p.value.get())) return true;
  return false;
}

bool isThisReceiverExpr(const HirExpr *e) {
  return e && (e->kind == "this" || (e->kind == "local" && e->name == "this"));
}

bool classifyStaticFieldTag(llvm::StringRef rawTy, bool &isScalarOut, uint16_t &fixedTagOut,
                            uint16_t &nullishTagOut) {
  llvm::StringRef t = rawTy.trim();
  if (t.empty() || isDynamicTypeAot(t)) return false;
  if (!mayHoldGcPtrTypeAot(t) && !isUnionType(t) && !mayBeNullishAot(t)) {
    uint16_t dt = defaultTagForType(t);
    if (dt == TAG_I32 || dt == TAG_U32 || dt == TAG_I64 || dt == TAG_U64 ||
        dt == TAG_F32 || dt == TAG_F64 || dt == TAG_BOOL) {
      isScalarOut = true;
      fixedTagOut = dt;
      nullishTagOut = TAG_UNDEF;
      return true;
    }
    return false;
  }
  bool sawManaged = false;
  uint16_t mTag = 0;
  bool sawNull = false;
  bool sawUndef = false;
  for (auto arm : splitUnionArmsAot(t)) {
    arm = arm.trim();
    if (arm.empty() || isDynamicTypeAot(arm)) return false;
    if (arm == "null") { sawNull = true; continue; }
    if (arm == "undefined" || arm == "void") { sawUndef = true; continue; }
    uint16_t dt = defaultTagForType(arm);
    if (!((dt >= 5 && dt <= 9) || dt == 14 || dt == 15)) return false;
    if (!sawManaged) {
      sawManaged = true;
      mTag = dt;
    } else if (mTag != dt) {
      return false;
    }
  }
  if (!sawManaged || (sawNull && sawUndef)) return false;
  isScalarOut = false;
  fixedTagOut = mTag;
  nullishTagOut = sawUndef ? TAG_UNDEF : TAG_NULL;
  return true;
}

} // namespace

void MlirModuleBuilder::computeWholeProgramTier5Facts(bool hasMixedTier) {
  compactClassLayouts.clear();
  compact16EligibleTypes.clear();
  compact8EligibleTypes.clear();
  instantiatedTypeIds.clear();
  allowCompact16Objects = false;
  allObjectsCompact16 = false;
  moduleUsesCompact8 = false;
  confirmedFieldTags.clear();
  progHasSetDeleteOrClear = false;
  progHasDynamicPropSet = false;
  progHasParallelFor = false;
  fnScratchParamsPairwiseDisjoint.assign(prog.functions.size(), false);

  std::set<std::string> spreadTypes;
  std::set<std::string> objLitTypes;
  std::set<std::string> polymorphicPropNames;
  std::set<std::string> interfaceImplTypes;
  std::set<std::string> cAbiTypes;

  for (const auto &td : prog.types) {
    if (td.kind == "interface") {
      for (const auto &implId : td.implementingClasses) interfaceImplTypes.insert(implId);
    }
  }
  auto markCAbiType = [&](llvm::StringRef ty) {
    for (auto arm : splitUnionArmsAot(stripNullish(ty.str()))) {
      arm = arm.trim();
      if (arm.empty()) continue;
      if (const auto *td = prog.findType(arm)) {
        if (td->kind == "class" || td->kind == "interface" || td->kind == "value" ||
            td->kind == "struct_lit" || td->kind == "tuple") {
          cAbiTypes.insert(arm.str());
        }
      }
    }
  };
  for (const auto &[_, targetId] : prog.exports) {
    if (const auto *ef = prog.findFunction(targetId)) {
      markCAbiType(ef->returnType);
      for (const auto &pm : ef->params) markCAbiType(pm.type);
    }
  }

  bool progHasHostOrOversizedObjLit = false;
  std::function<void(const HirExpr *)> scanExpr = [&](const HirExpr *e) {
    if (!e) return;
    if (e->kind == "set_op" && (e->op == "delete" || e->op == "clear")) {
      progHasSetDeleteOrClear = true;
    }
    if (e->kind == "call_host" ||
        (e->kind == "call" && llvm::StringRef(e->target).starts_with("host:"))) {
      progHasHostOrOversizedObjLit = true;
    }
    if (e->kind == "call" && llvm::StringRef(e->target).starts_with("extern:")) {
      markCAbiType(e->type);
      for (const auto &a : e->args) if (a) markCAbiType(a->type);
    }
    if (e->kind == "new") {
      if (!e->ownerType.empty()) {
        if (const auto *otd = prog.findType(stripNullish(e->ownerType)); otd && otd->numericTypeId >= 1) {
          instantiatedTypeIds.insert(otd->numericTypeId);
        }
      }
      std::string nt = !e->name.empty() ? stripNullish(e->name) : stripNullish(e->type);
      if (const auto *ntd = prog.findType(nt); ntd && ntd->numericTypeId >= 1) {
        instantiatedTypeIds.insert(ntd->numericTypeId);
      }
    }
    if (e->kind == "object_lit" || e->kind == "obj_lit") {
      if (const auto *otd = prog.findType(stripNullish(e->type))) {
        objLitTypes.insert(otd->id);
        if (otd->numericTypeId >= 1) {
          instantiatedTypeIds.insert(otd->numericTypeId);
        }
      }
      if (1u + 2u * static_cast<uint32_t>(std::max<size_t>(e->props.size(), 1)) > 250u) {
        progHasHostOrOversizedObjLit = true;
      }
      for (const auto &p : e->props) {
        if (p.spread && p.value) {
          for (auto arm : splitUnionArmsAot(stripNullish(p.value->type))) {
            spreadTypes.insert(arm.trim().str());
          }
        }
      }
    }
    auto checkPropRecv = [&](llvm::StringRef propName, llvm::StringRef ownerTy, const HirExpr *recv, bool isWrite) {
      std::string eff = !ownerTy.empty() ? stripNullish(ownerTy.str())
                                         : (recv ? stripNullish(recv->type) : "");
      if (eff.empty() || isDynamicTypeAot(eff) || isUnionType(eff)) {
        if (!propName.empty()) polymorphicPropNames.insert(propName.str());
        if (isWrite && (eff.empty() || isDynamicTypeAot(eff))) progHasDynamicPropSet = true;
        return;
      }
      const auto *rtd = prog.findType(eff);
      if (!rtd || (rtd->kind != "class" && rtd->kind != "value") || !rtd->implementingClasses.empty() ||
          interfaceImplTypes.count(rtd->id) != 0) {
        if (!propName.empty()) polymorphicPropNames.insert(propName.str());
      } else if (!propName.empty()) {
        bool foundInClass = false;
        for (const auto &rf : rtd->fields) {
          if (rf.name == propName) { foundInClass = true; break; }
        }
        if (!foundInClass) polymorphicPropNames.insert(propName.str());
      }
    };
    if (e->kind == "prop_get" || e->kind == "opt_prop") {
      checkPropRecv(e->name, e->ownerType, e->receiver.get(), false);
    } else if (e->kind == "prop_set") {
      checkPropRecv(e->name, e->ownerType, e->receiver.get(), true);
    } else if (e->kind == "assign" && e->left && e->left->kind == "prop_get") {
      checkPropRecv(e->left->name, e->left->ownerType, e->left->receiver.get(), true);
    }
    scanExpr(e->left.get());
    scanExpr(e->right.get());
    scanExpr(e->cond.get());
    scanExpr(e->thenExpr.get());
    scanExpr(e->elseExpr.get());
    scanExpr(e->receiver.get());
    for (const auto &a : e->args) scanExpr(a.get());
    for (const auto &p : e->props) scanExpr(p.value.get());
  };
  std::function<void(const HirStmt &)> scanStmt = [&](const HirStmt &s) {
    scanExpr(s.expr.get());
    scanExpr(s.cond.get());
    scanExpr(s.update.get());
    if (s.init) scanStmt(*s.init);
    for (const auto &st : s.thenStmts) scanStmt(st);
    for (const auto &st : s.elseStmts) scanStmt(st);
    for (const auto &st : s.body) scanStmt(st);
    for (const auto &cs : s.cases) {
      scanExpr(cs.test.get());
      for (const auto &st : cs.body) scanStmt(st);
    }
    for (const auto &st : s.catchBody) scanStmt(st);
    for (const auto &st : s.finallyBody) scanStmt(st);
  };
  for (const auto &fn : prog.functions) {
    if (fn.kind == "ecs_system" || fn.ecsSystem.has_value()) progHasParallelFor = true;
    for (const auto &st : fn.body) scanStmt(st);
  }
  if (opts.aotProfile != AotProfile::ReleaseLto || hasMixedTier || progHasHostOrOversizedObjLit ||
      !cAbiTypes.empty() || !opts.staticModulePrefix.empty()) {
    instantiatedTypeIds.clear();
  }
  {
    std::function<void(const HirExpr *)> chkParE = [&](const HirExpr *e) {
      if (!e || progHasParallelFor) return;
      if (e->kind == "parallel_for") { progHasParallelFor = true; return; }
      chkParE(e->left.get()); chkParE(e->right.get()); chkParE(e->cond.get());
      chkParE(e->thenExpr.get()); chkParE(e->elseExpr.get()); chkParE(e->receiver.get());
      for (const auto &a : e->args) chkParE(a.get());
      for (const auto &pr : e->props) chkParE(pr.value.get());
    };
    std::function<void(const HirStmt &)> chkParS = [&](const HirStmt &st) {
      if (progHasParallelFor) return;
      if (st.kind == "parallel_for") { progHasParallelFor = true; return; }
      chkParE(st.expr.get()); chkParE(st.cond.get()); chkParE(st.update.get());
      if (st.init) chkParS(*st.init);
      for (const auto &x : st.thenStmts) chkParS(x);
      for (const auto &x : st.elseStmts) chkParS(x);
      for (const auto &x : st.body) chkParS(x);
      for (const auto &cs : st.cases) { chkParE(cs.test.get()); for (const auto &x : cs.body) chkParS(x); }
      for (const auto &x : st.catchBody) chkParS(x);
      for (const auto &x : st.finallyBody) chkParS(x);
    };
    for (const auto &fn : prog.functions) {
      for (const auto &st : fn.body) chkParS(st);
    }
  }

  // Whole-program inductive fixed-point analysis proving pairwise disjointness of ScratchSpan
  // parameters for internal non-escaped functions (e.g., `Queens#placeQueen`, `stepBoidsTick`,
  // `evalAtimesU`, `sieveOnce`, `encodeSnapshotPacket`).
  if (opts.optLevel >= 2 && opts.aotProfile != AotProfile::DevHotreload && !isPartialEmit && !hasMixedTier) {
    std::set<std::string> externalFnIds;
    for (const auto &[_, expId] : prog.exports) externalFnIds.insert(expId);
    for (const auto &initId : prog.initOrder) externalFnIds.insert(initId);

    const size_t nFns = prog.functions.size();
    struct ScratchParamDesc {
      size_t paramIdx;
      bool isMutable;
    };
    std::vector<std::vector<ScratchParamDesc>> fnScratchParams(nFns);
    std::vector<std::set<std::string>> fnFreshAllocConsts(nFns);
    std::vector<std::map<std::string, size_t>> fnImmScratchParamByName(nFns);

    auto collectConstAllocsAndShadowed = [&](const HirFunction &hf,
                                             std::set<std::string> &freshConsts,
                                             std::set<std::string> &redeclaredNames) {
      std::map<std::string, int> declCounts;
      std::set<std::string> candAllocs;
      std::function<void(const HirStmt &)> walk = [&](const HirStmt &st) {
        if ((st.kind == "var" || st.kind == "let" || st.kind == "const" || st.kind == "for_of") && !st.name.empty()) {
          declCounts[st.name]++;
          if (!st.mutableVar && !st.captured && isScratchSpanType(stripNullish(st.type)) &&
              st.expr && st.expr->kind == "scratch_op" &&
              (st.expr->op == "alloc_span" || st.expr->op == "alloc_read_span")) {
            candAllocs.insert(st.name);
          }
        }
        for (const auto &iv : st.iterVars) if (!iv.empty()) declCounts[iv]++;
        if (st.kind == "try" && st.hasCatch && !st.catchVar.empty()) declCounts[st.catchVar]++;
        if (st.init) walk(*st.init);
        for (const auto &x : st.thenStmts) walk(x);
        for (const auto &x : st.elseStmts) walk(x);
        for (const auto &x : st.body) walk(x);
        for (const auto &cs : st.cases) for (const auto &x : cs.body) walk(x);
        for (const auto &x : st.catchBody) walk(x);
        for (const auto &x : st.finallyBody) walk(x);
      };
      for (const auto &pm : hf.params) if (!pm.name.empty()) declCounts[pm.name]++;
      for (const auto &st : hf.body) walk(st);
      for (const auto &[nm, cnt] : declCounts) {
        if (cnt > 1) redeclaredNames.insert(nm);
      }
      std::function<bool(const HirExpr *, llvm::StringRef)> exprMutatesOrEnvCaptures =
          [&](const HirExpr *e, llvm::StringRef varName) -> bool {
        if (!e) return false;
        if (e->kind == "assign" && e->left && e->left->kind == "local" && e->left->name == varName) return true;
        if (e->kind == "unary" && (e->op == "++" || e->op == "--") &&
            e->left && e->left->kind == "local" && e->left->name == varName) {
          return true;
        }
        if (e->kind == "env_var" && e->name == varName) return true;
        if (exprMutatesOrEnvCaptures(e->left.get(), varName)) return true;
        if (exprMutatesOrEnvCaptures(e->right.get(), varName)) return true;
        if (exprMutatesOrEnvCaptures(e->cond.get(), varName)) return true;
        if (exprMutatesOrEnvCaptures(e->thenExpr.get(), varName)) return true;
        if (exprMutatesOrEnvCaptures(e->elseExpr.get(), varName)) return true;
        if (exprMutatesOrEnvCaptures(e->receiver.get(), varName)) return true;
        for (const auto &a : e->args) if (exprMutatesOrEnvCaptures(a.get(), varName)) return true;
        for (const auto &pr : e->props) if (exprMutatesOrEnvCaptures(pr.value.get(), varName)) return true;
        return false;
      };
      std::function<bool(const HirStmt &, llvm::StringRef)> stmtMutatesOrEnvCaptures =
          [&](const HirStmt &st, llvm::StringRef varName) -> bool {
        if (exprMutatesOrEnvCaptures(st.expr.get(), varName)) return true;
        if (exprMutatesOrEnvCaptures(st.cond.get(), varName)) return true;
        if (exprMutatesOrEnvCaptures(st.update.get(), varName)) return true;
        if (st.init && stmtMutatesOrEnvCaptures(*st.init, varName)) return true;
        for (const auto &x : st.thenStmts) if (stmtMutatesOrEnvCaptures(x, varName)) return true;
        for (const auto &x : st.elseStmts) if (stmtMutatesOrEnvCaptures(x, varName)) return true;
        for (const auto &x : st.body) if (stmtMutatesOrEnvCaptures(x, varName)) return true;
        for (const auto &cs : st.cases) {
          if (exprMutatesOrEnvCaptures(cs.test.get(), varName)) return true;
          for (const auto &x : cs.body) if (stmtMutatesOrEnvCaptures(x, varName)) return true;
        }
        for (const auto &x : st.catchBody) if (stmtMutatesOrEnvCaptures(x, varName)) return true;
        for (const auto &x : st.finallyBody) if (stmtMutatesOrEnvCaptures(x, varName)) return true;
        return false;
      };
      for (const auto &nm : candAllocs) {
        if (redeclaredNames.count(nm)) continue;
        bool mutated = false;
        for (const auto &st : hf.body) {
          if (stmtMutatesOrEnvCaptures(st, nm)) { mutated = true; break; }
        }
        if (!mutated) freshConsts.insert(nm);
      }
    };

    for (size_t fi = 0; fi < nFns; ++fi) {
      const auto &hf = prog.functions[fi];
      std::set<std::string> redeclared;
      collectConstAllocsAndShadowed(hf, fnFreshAllocConsts[fi], redeclared);
      for (size_t pi = 0; pi < hf.params.size(); ++pi) {
        const auto &pm = hf.params[pi];
        std::string pty = stripNullish(pm.type);
        if (!isUnionType(pty) && isScratchSpanType(pty)) {
          const bool isMut = llvm::StringRef(pty).trim().starts_with("ScratchSpan<");
          fnScratchParams[fi].push_back({pi, isMut});
          if (!pm.captured && pm.envSlot < 0 && !redeclared.count(pm.name) &&
              !isVarAssignedOrCapturedInStmts(pm.name, hf.body)) {
            fnImmScratchParamByName[fi][pm.name] = pi;
          }
        }
      }
      const uint32_t ufi = static_cast<uint32_t>(fi);
      if (fnScratchParams[fi].size() >= 2 && hf.kind == "function" &&
          shouldEmitFn(ufi) && !isVmTierFn(ufi) && !hasPatchRedirectSlot(ufi) &&
          !escapedFnIndices.count(ufi) && !externalFnIds.count(hf.id)) {
        fnScratchParamsPairwiseDisjoint[fi] = true;
      }
    }

    bool fpChanged = true;
    while (fpChanged) {
      fpChanged = false;
      for (size_t callerIdx = 0; callerIdx < nFns; ++callerIdx) {
        const auto &callerFn = prog.functions[callerIdx];
        const auto &freshSet = fnFreshAllocConsts[callerIdx];
        const auto &paramMap = fnImmScratchParamByName[callerIdx];

        std::function<void(const HirExpr *)> verifyCallsE = [&](const HirExpr *e) {
          if (!e) return;
          if (!e->target.empty()) {
            auto tit = fnIdxById.find(e->target);
            if (tit != fnIdxById.end() && fnScratchParamsPairwiseDisjoint[tit->second]) {
              const size_t calleeIdx = tit->second;
              bool siteOk = (e->kind == "call");
              for (const auto &a : e->args) {
                if (!a || a->kind == "spread") { siteOk = false; break; }
              }
              const auto &cParams = fnScratchParams[calleeIdx];
              for (size_t a = 0; siteOk && a < cParams.size(); ++a) {
                for (size_t bIdx = a + 1; siteOk && bIdx < cParams.size(); ++bIdx) {
                  if (!cParams[a].isMutable && !cParams[bIdx].isMutable) continue;
                  const size_t pa = cParams[a].paramIdx;
                  const size_t pb = cParams[bIdx].paramIdx;
                  if (pa >= e->args.size() || pb >= e->args.size()) { siteOk = false; break; }
                  const HirExpr *ea = e->args[pa].get();
                  const HirExpr *eb = e->args[pb].get();
                  if (!ea || !eb || ea->kind != "local" || eb->kind != "local" || ea->name == eb->name) {
                    siteOk = false;
                    break;
                  }
                  const bool aFresh = freshSet.count(ea->name) != 0;
                  const bool bFresh = freshSet.count(eb->name) != 0;
                  const bool aParam = paramMap.count(ea->name) != 0;
                  const bool bParam = paramMap.count(eb->name) != 0;
                  if (aFresh && bFresh) continue;
                  if ((aFresh && bParam) || (aParam && bFresh)) continue;
                  if (aParam && bParam && fnScratchParamsPairwiseDisjoint[callerIdx]) continue;
                  siteOk = false;
                }
              }
              if (!siteOk) {
                fnScratchParamsPairwiseDisjoint[calleeIdx] = false;
                fpChanged = true;
              }
            }
          }
          verifyCallsE(e->left.get()); verifyCallsE(e->right.get()); verifyCallsE(e->cond.get());
          verifyCallsE(e->thenExpr.get()); verifyCallsE(e->elseExpr.get()); verifyCallsE(e->receiver.get());
          for (const auto &a : e->args) verifyCallsE(a.get());
          for (const auto &pr : e->props) verifyCallsE(pr.value.get());
        };
        std::function<void(const HirStmt &)> verifyCallsS = [&](const HirStmt &st) {
          verifyCallsE(st.expr.get()); verifyCallsE(st.cond.get()); verifyCallsE(st.update.get());
          if (st.init) verifyCallsS(*st.init);
          for (const auto &x : st.thenStmts) verifyCallsS(x);
          for (const auto &x : st.elseStmts) verifyCallsS(x);
          for (const auto &x : st.body) verifyCallsS(x);
          for (const auto &cs : st.cases) { verifyCallsE(cs.test.get()); for (const auto &x : cs.body) verifyCallsS(x); }
          for (const auto &x : st.catchBody) verifyCallsS(x);
          for (const auto &x : st.finallyBody) verifyCallsS(x);
        };
        for (const auto &st : callerFn.body) verifyCallsS(st);
      }
    }
  }

  if (opts.optLevel < 2 || opts.aotProfile == AotProfile::DevHotreload || progHasDynamicPropSet) {
    return;
  }

  const bool allowCompactLayout = (opts.aotProfile == AotProfile::ReleaseLto) &&
                                  !isPartialEmit && !hasMixedTier && useLinuxX64FastIntrinsics();
  allowCompact16Objects = allowCompactLayout && !progHasDynamicPropSet;

  std::set<std::string> cAbiClosureTypes = cAbiTypes;
  if (allowCompact16Objects && !cAbiClosureTypes.empty()) {
    bool cAbiChanged = true;
    while (cAbiChanged) {
      cAbiChanged = false;
      for (const auto &td : prog.types) {
        const bool inSet = (cAbiClosureTypes.count(td.id) != 0) ||
                           (!td.name.empty() && cAbiClosureTypes.count(td.name) != 0);
        if (inSet) {
          if (cAbiClosureTypes.insert(td.id).second) cAbiChanged = true;
          if (!td.baseClass.empty() && cAbiClosureTypes.insert(td.baseClass).second) cAbiChanged = true;
          for (const auto &implId : td.implementingClasses) {
            if (cAbiClosureTypes.insert(implId).second) cAbiChanged = true;
          }
        } else if (!td.baseClass.empty() && cAbiClosureTypes.count(td.baseClass) != 0) {
          if (cAbiClosureTypes.insert(td.id).second) cAbiChanged = true;
        }
      }
    }
  }

  if (allowCompact16Objects) {
    auto maxFieldSlotsForTd = [&](const HirTypeDecl &td) -> uint32_t {
      uint32_t nf = static_cast<uint32_t>(std::max<size_t>(td.fields.size(), 1));
      for (const auto &f : td.fields) {
        if (f.index >= 0 && static_cast<uint32_t>(f.index + 1) > nf) {
          nf = static_cast<uint32_t>(f.index + 1);
        }
      }
      return nf;
    };
    for (const auto &td : prog.types) {
      if (td.kind != "class" && td.kind != "value" && td.kind != "struct_lit" && td.kind != "tuple") {
        continue;
      }
      if (td.numericTypeId < 1 || td.numericTypeId > 0x7FFFFFFF) continue;
      if (cAbiClosureTypes.count(td.id) != 0 || (!td.name.empty() && cAbiClosureTypes.count(td.name) != 0)) {
        continue;
      }
      uint32_t maxF = maxFieldSlotsForTd(td);
      bool familyOk = (1u + 2u * maxF <= 250u);
      for (const HirTypeDecl *p = td.baseClass.empty() ? nullptr : prog.findType(td.baseClass);
           p != nullptr && familyOk;
           p = p->baseClass.empty() ? nullptr : prog.findType(p->baseClass)) {
        if (cAbiClosureTypes.count(p->id) != 0 || p->numericTypeId < 1 || p->numericTypeId > 0x7FFFFFFF ||
            (1u + 2u * maxFieldSlotsForTd(*p) > 250u)) {
          familyOk = false;
        }
      }
      if (!familyOk) continue;
      std::vector<const HirTypeDecl *> descs;
      collectAllDescendants(td.id, descs);
      for (const auto *d : descs) {
        if (!d || cAbiClosureTypes.count(d->id) != 0 || d->numericTypeId < 1 || d->numericTypeId > 0x7FFFFFFF ||
            (1u + 2u * maxFieldSlotsForTd(*d) > 250u)) {
          familyOk = false;
          break;
        }
      }
      if (familyOk) {
        compact16EligibleTypes.insert(td.id);
      }
    }
    bool allTypesEligible = cAbiClosureTypes.empty() && !progHasHostOrOversizedObjLit;
    if (allTypesEligible) {
      for (const auto &td : prog.types) {
        if (td.kind == "class" || td.kind == "value" || td.kind == "struct_lit" || td.kind == "tuple") {
          if (td.numericTypeId < 1) continue;
          if (!compact16EligibleTypes.count(td.id)) {
            allTypesEligible = false;
            break;
          }
        }
      }
    }
    allObjectsCompact16 = allTypesEligible;
  }

  // Closed-world single-inheritance CompactClassLayout synthesis:
  // 1) Pure 0-field base/leaf classes get `{0, 0}` (`24B` CompactObj16) without padding siblings.
  // 2) Every field-bearing root `R` (whose ancestors, if any, are all eligible 0-field classes)
  //    processes its entire closed subtree `Tree(R)` all-or-nothing in topological order, preserving
  //    inherited `(sSlot, eSlot)` prefixes and unifying `numScalars = maxFamilyScalars` across `Tree(R)`
  //    so `16 + 8 * maxFamilyScalars + 8 * eSlot` is identical on base and every concrete subclass!
  auto isEligibleCompactClassDecl = [&](const HirTypeDecl *c) -> bool {
    return c && (c->kind == "class" || (c->kind == "value" && objLitTypes.count(c->id) == 0)) &&
           c->numericTypeId > 1 &&
           c->implementingClasses.empty() && interfaceImplTypes.count(c->id) == 0 &&
           spreadTypes.count(c->id) == 0 && cAbiClosureTypes.count(c->id) == 0;
  };
  std::set<std::string> validEmptyFieldClasses;
  bool emptySetGrew = true;
  while (emptySetGrew) {
    emptySetGrew = false;
    for (const auto &td : prog.types) {
      if (!td.fields.empty() || validEmptyFieldClasses.count(td.id) != 0) continue;
      if (!isEligibleCompactClassDecl(&td)) continue;
      if (!td.baseClass.empty() && validEmptyFieldClasses.count(td.baseClass) == 0) continue;
      bool ctorPureEmpty = true;
      if (!td.constructorId.empty()) {
        const HirFunction *ctor = prog.findFunction(td.constructorId);
        if (!ctor) continue;
        for (size_t si = 0; si < ctor->body.size(); ++si) {
          const auto &st = ctor->body[si];
          if ((st.kind == "let" || st.kind == "const" || st.kind == "var") && !exprRefsThis(st.expr.get())) {
            continue;
          }
          if (st.kind == "expr" && st.expr && st.expr->kind == "super_ctor") {
            const size_t startArg =
                (!st.expr->args.empty() && isThisReceiverExpr(st.expr->args[0].get())) ? 1u : 0u;
            bool argRefsThis = false;
            for (size_t ai = startArg; ai < st.expr->args.size(); ++ai) {
              if (exprRefsThis(st.expr->args[ai].get())) { argRefsThis = true; break; }
            }
            if (!argRefsThis) continue;
          }
          if (si + 1 == ctor->body.size() && st.kind == "return" && isThisReceiverExpr(st.expr.get())) {
            continue;
          }
          ctorPureEmpty = false;
          break;
        }
      }
      if (ctorPureEmpty) {
        validEmptyFieldClasses.insert(td.id);
        if (allowCompactLayout) {
          compactClassLayouts[td.id] = CompactClassLayout{};
        }
        emptySetGrew = true;
      }
    }
  }

  for (const auto &rootTd : prog.types) {
    if (rootTd.fields.empty() || !isEligibleCompactClassDecl(&rootTd)) continue;
    if (!rootTd.baseClass.empty() && validEmptyFieldClasses.count(rootTd.baseClass) == 0) continue;

    // Collect closed subtree `Tree(rootTd)` in topological order (BFS from `rootTd`).
    std::vector<const HirTypeDecl *> tree;
    tree.push_back(&rootTd);
    bool treeEligible = true;
    for (size_t qi = 0; qi < tree.size() && treeEligible; ++qi) {
      const HirTypeDecl *cur = tree[qi];
      auto sit = subclassesByBase.find(cur->id);
      if (sit == subclassesByBase.end()) continue;
      for (const auto &subId : sit->second) {
        const HirTypeDecl *subTd = prog.findType(subId);
        if (!isEligibleCompactClassDecl(subTd) || subTd->fields.empty()) {
          treeEligible = false;
          break;
        }
        if (std::find(tree.begin(), tree.end(), subTd) == tree.end()) {
          tree.push_back(subTd);
        }
      }
    }
    if (!treeEligible || tree.size() > 64) continue;

    std::map<std::string, std::set<std::string>> classInitFields;
    std::map<std::string, bool> ctorPureNoPostEscape;
    std::map<std::string, CompactClassLayout> pendingLayouts;
    std::map<std::string, std::map<int32_t, std::pair<uint16_t, uint16_t>>> pendingTags;
    uint32_t maxFamilyScalars = 0;
    uint32_t maxFamilyEdges = 0;

    for (const HirTypeDecl *c : tree) {
      const HirFunction *ctor = !c->constructorId.empty() ? prog.findFunction(c->constructorId) : nullptr;
      if (!ctor) { treeEligible = false; break; }

      const bool hasFieldParent = (c != &rootTd);
      const HirTypeDecl *parentTd = hasFieldParent ? prog.findType(c->baseClass) : nullptr;
      if (hasFieldParent && (!parentTd || pendingLayouts.find(parentTd->id) == pendingLayouts.end())) {
        treeEligible = false;
        break;
      }

      std::set<std::string> initFields;
      bool sawPostInitStmt = false;
      bool sawSuperCtor = !hasFieldParent;
      for (size_t si = 0; si < ctor->body.size(); ++si) {
        const auto &st = ctor->body[si];
        if (si + 1 == ctor->body.size() && st.kind == "return" && isThisReceiverExpr(st.expr.get())) {
          continue;
        }
        if ((st.kind == "let" || st.kind == "const" || st.kind == "var") && !exprRefsThis(st.expr.get())) {
          continue;
        }
        if (st.kind == "expr" && st.expr) {
          const HirExpr *ex = st.expr.get();
          if (ex->kind == "super_ctor") {
            const size_t startArg =
                (!ex->args.empty() && isThisReceiverExpr(ex->args[0].get())) ? 1u : 0u;
            bool argRefsThis = false;
            for (size_t ai = startArg; ai < ex->args.size(); ++ai) {
              if (exprRefsThis(ex->args[ai].get())) { argRefsThis = true; break; }
            }
            if (!argRefsThis) {
              if (hasFieldParent) {
                const bool addsNewFields = c->fields.size() > parentTd->fields.size();
                if (addsNewFields && !ctorPureNoPostEscape[parentTd->id]) {
                  sawPostInitStmt = true;
                  break;
                }
                const auto &pInits = classInitFields[parentTd->id];
                initFields.insert(pInits.begin(), pInits.end());
                if (!ctorPureNoPostEscape[parentTd->id]) sawPostInitStmt = true;
                sawSuperCtor = true;
              }
              continue;
            }
          }
          if (ex->kind == "prop_set" && (ex->op.empty() || ex->op == "=") &&
              isThisReceiverExpr(ex->receiver.get()) && !exprRefsThis(ex->right.get())) {
            initFields.insert(ex->name);
            continue;
          }
          if (ex->kind == "assign" && (ex->op.empty() || ex->op == "=") &&
              ex->left && ex->left->kind == "prop_get" &&
              isThisReceiverExpr(ex->left->receiver.get()) && !exprRefsThis(ex->right.get())) {
            initFields.insert(ex->left->name);
            continue;
          }
        }
        sawPostInitStmt = true;
        break;
      }
      if (!sawSuperCtor) { treeEligible = false; break; }

      bool allInit = true;
      int32_t maxIdx = -1;
      for (const auto &f : c->fields) {
        if (f.index < 0 || !initFields.count(f.name) || polymorphicPropNames.count(f.name)) {
          allInit = false;
          break;
        }
        if (f.index > maxIdx) maxIdx = f.index;
      }
      if (!allInit || maxIdx < 0 || maxIdx > 128) { treeEligible = false; break; }

      const size_t slotLen = static_cast<size_t>(maxIdx + 1);
      CompactClassLayout layout;
      layout.fieldToScalarSlot.assign(slotLen, -1);
      layout.fieldToEdgeSlot.assign(slotLen, -1);
      layout.fieldFixedTag.assign(slotLen, 0);
      layout.fieldNullishTag.assign(slotLen, TAG_UNDEF);

      size_t parentSlotLen = 0;
      if (hasFieldParent) {
        const auto &pl = pendingLayouts[parentTd->id];
        parentSlotLen = pl.fieldToScalarSlot.size();
        if (parentSlotLen > slotLen) { treeEligible = false; break; }
        layout.numScalars = pl.numScalars;
        layout.numEdges = pl.numEdges;
        for (size_t k = 0; k < parentSlotLen; ++k) {
          layout.fieldToScalarSlot[k] = pl.fieldToScalarSlot[k];
          layout.fieldToEdgeSlot[k] = pl.fieldToEdgeSlot[k];
          layout.fieldFixedTag[k] = pl.fieldFixedTag[k];
          layout.fieldNullishTag[k] = pl.fieldNullishTag[k];
        }
      }

      std::vector<bool> seenIdx(slotLen, false);
      bool fieldsOk = true;
      // Sort fields by index so slot assignment is deterministic regardless of declaration vector order.
      std::vector<const HirField *> sortedFields;
      sortedFields.reserve(c->fields.size());
      for (const auto &f : c->fields) sortedFields.push_back(&f);
      std::sort(sortedFields.begin(), sortedFields.end(),
                [](const HirField *a, const HirField *b) { return a->index < b->index; });

      for (const HirField *fp : sortedFields) {
        const auto &f = *fp;
        const size_t idx = static_cast<size_t>(f.index);
        if (idx >= slotLen || seenIdx[idx]) { fieldsOk = false; break; }
        bool isScalar = false;
        uint16_t fixedTag = 0;
        uint16_t nullishTag = TAG_UNDEF;
        if (!classifyStaticFieldTag(f.type, isScalar, fixedTag, nullishTag)) {
          fieldsOk = false;
          break;
        }
        seenIdx[idx] = true;
        pendingTags[c->id][f.index] = {fixedTag, nullishTag};
        if (idx < parentSlotLen) {
          // Must match parent prefix identically!
          bool pMatchName = false;
          for (const auto &pf : parentTd->fields) {
            if (pf.index == f.index && pf.name == f.name) { pMatchName = true; break; }
          }
          const bool wasScalar = (layout.fieldToScalarSlot[idx] >= 0);
          if (!pMatchName || wasScalar != isScalar ||
              layout.fieldFixedTag[idx] != fixedTag || layout.fieldNullishTag[idx] != nullishTag) {
            fieldsOk = false;
            break;
          }
        } else {
          layout.fieldFixedTag[idx] = fixedTag;
          layout.fieldNullishTag[idx] = nullishTag;
          if (isScalar) {
            layout.fieldToScalarSlot[idx] = static_cast<int32_t>(layout.numScalars++);
          } else {
            layout.fieldToEdgeSlot[idx] = static_cast<int32_t>(layout.numEdges++);
          }
        }
      }
      for (size_t k = 0; k < slotLen; ++k) {
        if (!seenIdx[k]) fieldsOk = false;
      }
      if (!fieldsOk || layout.numScalars > 250u || layout.numEdges > 250u) {
        treeEligible = false;
        break;
      }
      if (layout.numScalars > maxFamilyScalars) maxFamilyScalars = layout.numScalars;
      if (layout.numEdges > maxFamilyEdges) maxFamilyEdges = layout.numEdges;
      classInitFields[c->id] = std::move(initFields);
      ctorPureNoPostEscape[c->id] = !sawPostInitStmt;
      pendingLayouts[c->id] = std::move(layout);
    }

    if (!treeEligible || maxFamilyScalars > 250u || maxFamilyEdges > 250u) continue;

    for (const HirTypeDecl *c : tree) {
      for (const auto &[fIdx, tagPair] : pendingTags[c->id]) {
        confirmedFieldTags[c->id][fIdx] = tagPair;
      }
      if (allowCompactLayout) {
        auto &ly = pendingLayouts[c->id];
        if (tree.size() > 1) {
          ly.numScalars = maxFamilyScalars;
        }
        compactClassLayouts[c->id] = std::move(ly);
      }
    }
  }

  if (opts.aotProfile == AotProfile::ReleaseLto && allowCompact16Objects &&
      !hasMixedTier && opts.staticModulePrefix.empty()) {
    for (const auto &td : prog.types) {
      if (!compact16EligibleTypes.count(td.id)) continue;
      if (td.numericTypeId < 1 || td.numericTypeId > 0xFFFF) continue;
      std::vector<const HirTypeDecl *> descs;
      collectAllDescendants(td.id, descs);
      bool famC8 = true;
      for (const auto *d : descs) {
        if (!d || d->numericTypeId < 1 || d->numericTypeId > 0xFFFF || !compact16EligibleTypes.count(d->id)) {
          famC8 = false;
          break;
        }
        if (const auto *cl = findCompactClassLayout(d->id)) {
          if (cl->numScalars > 15u || cl->numEdges > 15u) { famC8 = false; break; }
        } else {
          uint32_t maxSlots = std::max<uint32_t>(1u, static_cast<uint32_t>(d->fields.size()));
          for (const auto &df : d->fields) {
            if (df.index >= 0 && static_cast<uint32_t>(df.index + 1) > maxSlots) {
              maxSlots = static_cast<uint32_t>(df.index + 1);
            }
          }
          uint32_t nEd = isPureScalarZeroEdgesType(d) ? 0u : maxSlots;
          if ((1u + 2u * maxSlots) > 15u || nEd > 15u) { famC8 = false; break; }
        }
      }
      if (famC8) {
        compact8EligibleTypes.insert(td.id);
        moduleUsesCompact8 = true;
      }
    }
  }
}

const CompactClassLayout *MlirModuleBuilder::findCompactClassLayout(llvm::StringRef ownerType) const {
  if (compactClassLayouts.empty()) return nullptr;
  std::string clean = stripNullish(ownerType.trim().str());
  if (clean.empty() || isUnionType(clean)) return nullptr;
  auto it = compactClassLayouts.find(clean);
  return (it != compactClassLayouts.end()) ? &it->second : nullptr;
}

bool MlirModuleBuilder::isCompact16Type(llvm::StringRef ownerType) const {
  if (!allowCompact16Objects || compact16EligibleTypes.empty()) return false;
  std::string clean = stripNullish(ownerType.trim().str());
  if (clean.empty() || isDynamicTypeAot(clean)) return false;
  bool anyArm = false;
  for (auto arm : splitUnionArmsAot(clean)) {
    arm = arm.trim();
    if (arm.empty() || arm == "null" || arm == "undefined" || arm == "void") continue;
    const auto *td = prog.findType(arm);
    if (!td || td->kind == "interface") return false;
    if (!compact16EligibleTypes.count(td->id)) return false;
    anyArm = true;
  }
  return anyArm;
}

bool MlirModuleBuilder::isCompact8Type(llvm::StringRef ownerType) const {
  if (!allowCompact16Objects || compact8EligibleTypes.empty()) return false;
  std::string clean = stripNullish(ownerType.trim().str());
  if (clean.empty() || isDynamicTypeAot(clean)) return false;
  bool anyArm = false;
  for (auto arm : splitUnionArmsAot(clean)) {
    arm = arm.trim();
    if (arm.empty() || arm == "null" || arm == "undefined" || arm == "void") continue;
    const auto *td = prog.findType(arm);
    if (!td || td->kind == "interface") return false;
    if (!compact8EligibleTypes.count(td->id)) return false;
    anyArm = true;
  }
  return anyArm;
}

bool MlirModuleBuilder::isPureScalarZeroEdgesType(const HirTypeDecl *td) const {
  if (!td || progHasDynamicPropSet || td->numericTypeId <= 1 || td->fields.empty()) return false;
  if (td->kind != "class" && td->kind != "value" && td->kind != "tuple") return false;
  if (!td->baseClass.empty() || subclassesByBase.count(td->id) != 0 || !td->implementingClasses.empty()) {
    return false;
  }
  for (const auto &f : td->fields) {
    if (f.type.empty() || isDynamicTypeAot(f.type) || mayHoldGcPtrTypeAot(f.type)) return false;
  }
  return true;
}

bool MlirModuleBuilder::resolveConfirmedFieldStaticTags(llvm::StringRef ownerType, int32_t fieldIndex,
                                                        llvm::StringRef fieldName,
                                                        uint16_t &fixedTagOut,
                                                        uint16_t &nullishTagOut) const {
  if (confirmedFieldTags.empty() || fieldIndex < 0) return false;
  std::string clean = stripNullish(ownerType.trim().str());
  if (clean.empty() || isUnionType(clean)) return false;
  const auto *td = prog.findType(clean);
  if (!td) return false;
  if (!fieldName.empty()) {
    bool matchName = false;
    for (const auto &f : td->fields) {
      if (f.index == fieldIndex && f.name == fieldName) { matchName = true; break; }
    }
    if (!matchName) return false;
  }
  auto tit = confirmedFieldTags.find(clean);
  if (tit == confirmedFieldTags.end()) return false;
  auto fit = tit->second.find(fieldIndex);
  if (fit == tit->second.end()) return false;
  fixedTagOut = fit->second.first;
  nullishTagOut = fit->second.second;
  return true;
}

static mlir::ArrayAttr makeRootClassAliasScope(MlirModuleBuilder &mb, llvm::StringRef ownerType) {
  if (mb.opts.aotProfile != AotProfile::ReleaseLto) return {};
  std::string clean = stripNullish(ownerType.trim().str());
  if (clean.empty() || isUnionType(clean)) return {};
  const auto *td = mb.prog.findType(clean);
  if (!td || td->kind != "class") return {};
  const auto *rootTd = td;
  for (int depth = 0; depth < 32 && !rootTd->baseClass.empty(); ++depth) {
    const auto *parent = mb.prog.findType(rootTd->baseClass);
    if (!parent || parent->kind != "class") return {};
    rootTd = parent;
  }
  if (!rootTd->baseClass.empty() || rootTd->id.empty()) return {};
  auto domId = mlir::StringAttr::get(&mb.ctx, "tsfg_cls_dom");
  auto dom = mlir::LLVM::AliasScopeDomainAttr::get(&mb.ctx, domId, domId);
  auto scopeId = mlir::StringAttr::get(&mb.ctx, "cls_" + rootTd->id);
  auto scope = mlir::LLVM::AliasScopeAttr::get(&mb.ctx, scopeId, dom, scopeId);
  return mlir::ArrayAttr::get(&mb.ctx, {scope});
}

void FnLowerer::emitOptimizedObjFieldSet(mlir::Value objPtr, int32_t fieldIndex,
                                         llvm::StringRef ownerType, llvm::StringRef fieldName,
                                         llvm::StringRef valType, BoxedVal v) {
  if (fieldIndex < 0 && !fieldName.empty()) {
    if (const auto *td = mb.prog.findType(stripNullish(ownerType.trim().str()))) {
      for (const auto &f : td->fields) {
        if (f.name == fieldName && f.index >= 0) { fieldIndex = f.index; break; }
      }
    }
  }
  auto getGcChildPtr = [&]() -> mlir::Value {
    llvm::StringRef vt = valType.trim();
    if (vt == "null") return mb.cNullPtr();
    if (!vt.empty()) {
      bool sawAny = false;
      bool pureRefOrNull = true;
      llvm::StringRef rest = vt;
      while (!rest.empty()) {
        auto [head, tail] = rest.split('|');
        rest = tail;
        llvm::StringRef p = head.trim();
        if (p.empty()) continue;
        sawAny = true;
        if (p == "null") continue;
        if (isDynamicTypeAot(p)) { pureRefOrNull = false; break; }
        if (isArrayType(p) || isSpanType(p)) continue;
        const auto *td = mb.prog.findType(p);
        if (td && td->kind == "class") continue;
        pureRefOrNull = false;
        break;
      }
      if (sawAny && pureRefOrNull) return mb.payToPtr(v.pay);
    }
    auto isRef = mb.isGcPtrTag(v.tag);
    return mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(v.pay), mb.cNullPtr());
  };
  const mlir::ArrayAttr clsScope = makeRootClassAliasScope(mb, ownerType);
  auto callVoidScoped = [&](llvm::StringRef sym, mlir::ValueRange args) {
    auto op = mlir::LLVM::CallOp::create(mb.b, loc(), mlir::TypeRange{},
                                         mlir::SymbolRefAttr::get(&mb.ctx, sym), args);
    if (clsScope) op.setAliasScopesAttr(clsScope);
  };
  const bool useC8 = mb.isCompact8Type(ownerType);
  const bool useC16 = !useC8 && mb.isCompact16Type(ownerType);
  if (const auto *cl = mb.findCompactClassLayout(ownerType)) {
    const bool clC8 = useC8 && cl->numScalars <= 15u && cl->numEdges <= 15u;
    const bool clC16 = !clC8 && !useC8 && useC16;
    const int32_t hdrBytes = clC8 ? 8 : ((useC16 || useC8) ? 16 : 112);
    const char *setScSym = clC8 ? "__tsfg_rt_obj_set_scalar_compact8"
                                : ((useC16 || useC8) ? "__tsfg_rt_obj_set_scalar_compact16" : "__tsfg_rt_obj_set_scalar_direct");
    const char *setRefSym = clC8 ? "__tsfg_rt_obj_set_ref_compact8"
                                 : ((useC16 || useC8) ? "__tsfg_rt_obj_set_ref_compact16" : "__tsfg_rt_obj_set_ref_direct");
    auto isPolyCompact = [&]() -> bool {
      std::string clean = stripNullish(ownerType.trim().str());
      if (clean.empty() || isUnionType(clean)) return false;
      const auto *td = mb.prog.findType(clean);
      return td && (!td->baseClass.empty() || mb.subclassesByBase.count(td->id) != 0 ||
                    !td->implementingClasses.empty());
    };
    auto makeFieldTbaa = [&](bool isC8, int32_t byteOff) -> mlir::ArrayAttr {
      auto root = mlir::LLVM::TBAARootAttr::get(
          &mb.ctx, mlir::StringAttr::get(&mb.ctx, isC8 ? "tsfg_c8_mem" : "tsfg_c16_mem"));
      std::string descId = std::string(isC8 ? "c8_off_" : "c16_off_") + std::to_string(byteOff);
      auto member = mlir::LLVM::TBAAMemberAttr::get(root, 0);
      auto td = mlir::LLVM::TBAATypeDescriptorAttr::get(&mb.ctx, descId, {member});
      auto tag = mlir::LLVM::TBAATagAttr::get(td, td, 0);
      return mlir::ArrayAttr::get(&mb.ctx, {tag});
    };
    if (fieldIndex >= 0 && static_cast<size_t>(fieldIndex) < cl->fieldToScalarSlot.size()) {
      int32_t sSlot = cl->fieldToScalarSlot[static_cast<size_t>(fieldIndex)];
      if (sSlot >= 0) {
        if (mb.opts.aotProfile == AotProfile::ReleaseLto && (clC8 || clC16) && isPolyCompact()) {
          const int32_t byteOff = hdrBytes + 8 * sSlot;
          auto nonNull = mlir::arith::CmpIOp::create(
              mb.b, loc(), mlir::arith::CmpIPredicate::ne, mb.ptrToPay(objPtr), mb.cI64(0));
          auto *stB = createBlock();
          auto *doneB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), nonNull, stB, doneB);
          mb.b.setInsertionPointToStart(stB);
          auto fp = mlir::LLVM::GEPOp::create(
              mb.b, loc(), mb.ptrTy, mb.i8Ty, objPtr,
              llvm::ArrayRef<mlir::LLVM::GEPArg>{byteOff});
          auto st = mlir::LLVM::StoreOp::create(mb.b, loc(), v.pay, fp, /*alignment=*/8);
          st.setTbaaAttr(makeFieldTbaa(clC8, byteOff));
          if (clsScope) st.setAliasScopesAttr(clsScope);
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          mb.b.setInsertionPointToStart(doneB);
          return;
        }
        callVoidScoped(setScSym, {objPtr, mb.cI32(sSlot), v.pay});
        return;
      }
      int32_t eSlot = cl->fieldToEdgeSlot[static_cast<size_t>(fieldIndex)];
      if (eSlot >= 0) {
        auto child = getGcChildPtr();
        int32_t edgeByteOff = hdrBytes + 8 * static_cast<int32_t>(cl->numScalars) + 8 * eSlot;
        callVoidScoped(setRefSym,
                       {engArg, objPtr, mb.cI32(eSlot), mb.cI32(edgeByteOff), child});
        return;
      }
    }
  }
  int32_t exactTotalFields = -1;
  const bool directFast = mb.useLinuxX64FastIntrinsics() &&
                          mb.isConfirmedValidFieldSlot(ownerType, fieldIndex, fieldName, exactTotalFields);
  const bool dirC8 = useC8;
  const char *dirSetScSym = dirC8 ? "__tsfg_rt_obj_set_scalar_compact8"
                                  : (useC16 ? "__tsfg_rt_obj_set_scalar_compact16" : "__tsfg_rt_obj_set_scalar_direct");
  const char *dirSetRefSym = dirC8 ? "__tsfg_rt_obj_set_ref_compact8"
                                   : (useC16 ? "__tsfg_rt_obj_set_ref_compact16" : "__tsfg_rt_obj_set_ref_direct");
  const int32_t dirEdgeBase = dirC8 ? 16 : (useC16 ? 24 : 120);
  auto t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, v.tag);
  if (directFast) {
    callVoidScoped(dirSetScSym, {objPtr, mb.cI32(1 + 2 * fieldIndex), t64});
    callVoidScoped(dirSetScSym, {objPtr, mb.cI32(1 + 2 * fieldIndex + 1), v.pay});
  } else {
    mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * fieldIndex), t64});
    mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * fieldIndex + 1), v.pay});
  }
  if ((valType.empty() || !mayHoldGcPtrTypeAot(valType)) &&
      mb.isConfirmedNonGcField(ownerType, fieldIndex, fieldName)) {
    return;
  }
  auto child = getGcChildPtr();
  if (directFast && exactTotalFields > 0) {
    int32_t edgeByteOff = dirEdgeBase + 16 * exactTotalFields + 8 * fieldIndex;
    callVoidScoped(dirSetRefSym,
                   {engArg, objPtr, mb.cI32(fieldIndex), mb.cI32(edgeByteOff), child});
  } else {
    mb.callVoid("tsfg_rt_obj_set_ref", {engArg, objPtr, mb.cI32(fieldIndex), child});
  }
}

BoxedVal FnLowerer::emitObjFieldGet(mlir::Value objPtr, int32_t fieldIndex, llvm::StringRef ownerType,
                                    llvm::StringRef fieldName, llvm::StringRef resType) {
  if (fieldIndex < 0 && !fieldName.empty()) {
    std::string cleanOw = stripNullish(ownerType.trim().str());
    if (!cleanOw.empty() && !isUnionType(cleanOw)) {
      if (const auto *td = mb.prog.findType(cleanOw)) {
        if ((td->baseClass.empty() && mb.subclassesByBase.count(td->id) == 0 && td->implementingClasses.empty()) ||
            mb.findCompactClassLayout(cleanOw) != nullptr) {
          for (const auto &f : td->fields) {
            if (f.name == fieldName && f.index >= 0) { fieldIndex = f.index; break; }
          }
        }
      }
    }
  }
  const mlir::ArrayAttr clsScope = makeRootClassAliasScope(mb, ownerType);
  auto callRetScoped = [&](llvm::StringRef sym, mlir::Type retTy, mlir::ValueRange args) -> mlir::Value {
    auto op = mlir::LLVM::CallOp::create(mb.b, loc(), mlir::TypeRange{retTy},
                                         mlir::SymbolRefAttr::get(&mb.ctx, sym), args);
    if (clsScope) op.setAliasScopesAttr(clsScope);
    return op.getResult();
  };
  const bool useC8 = mb.isCompact8Type(ownerType);
  const bool useC16 = !useC8 && mb.isCompact16Type(ownerType);
  if (const auto *cl = mb.findCompactClassLayout(ownerType)) {
    const bool clC8 = useC8 && cl->numScalars <= 15u && cl->numEdges <= 15u;
    const bool clC16 = !clC8 && !useC8 && useC16;
    const int32_t hdrBytes = clC8 ? 8 : ((useC16 || useC8) ? 16 : 112);
    const char *getScSym = clC8 ? "__tsfg_rt_obj_get_scalar_compact8"
                                : ((useC16 || useC8) ? "__tsfg_rt_obj_get_scalar_compact16" : "__tsfg_rt_obj_get_scalar_direct");
    const char *getRefSym = clC8 ? "__tsfg_rt_obj_get_ref_compact8"
                                 : ((useC16 || useC8) ? "__tsfg_rt_obj_get_ref_compact16" : "__tsfg_rt_obj_get_ref_direct");
    auto isPolyCompact = [&]() -> bool {
      std::string clean = stripNullish(ownerType.trim().str());
      if (clean.empty() || isUnionType(clean)) return false;
      const auto *td = mb.prog.findType(clean);
      return td && (!td->baseClass.empty() || mb.subclassesByBase.count(td->id) != 0 ||
                    !td->implementingClasses.empty());
    };
    auto makeFieldTbaa = [&](bool isC8, int32_t byteOff) -> mlir::ArrayAttr {
      auto root = mlir::LLVM::TBAARootAttr::get(
          &mb.ctx, mlir::StringAttr::get(&mb.ctx, isC8 ? "tsfg_c8_mem" : "tsfg_c16_mem"));
      std::string descId = std::string(isC8 ? "c8_off_" : "c16_off_") + std::to_string(byteOff);
      auto member = mlir::LLVM::TBAAMemberAttr::get(root, 0);
      auto td = mlir::LLVM::TBAATypeDescriptorAttr::get(&mb.ctx, descId, {member});
      auto tag = mlir::LLVM::TBAATagAttr::get(td, td, 0);
      return mlir::ArrayAttr::get(&mb.ctx, {tag});
    };
    if (fieldIndex >= 0 && static_cast<size_t>(fieldIndex) < cl->fieldToScalarSlot.size()) {
      int32_t sSlot = cl->fieldToScalarSlot[static_cast<size_t>(fieldIndex)];
      if (sSlot >= 0) {
        mlir::Value pay;
        if (mb.opts.aotProfile == AotProfile::ReleaseLto && (clC8 || clC16) && isPolyCompact()) {
          const int32_t byteOff = hdrBytes + 8 * sSlot;
          auto nonNull = mlir::arith::CmpIOp::create(
              mb.b, loc(), mlir::arith::CmpIPredicate::ne, mb.ptrToPay(objPtr), mb.cI64(0));
          auto *okB = createBlock();
          auto *zeroB = createBlock();
          auto *mergeB = createBlock();
          mergeB->addArgument(mb.i64Ty, loc());
          mlir::cf::CondBranchOp::create(mb.b, loc(), nonNull, okB, zeroB);
          mb.b.setInsertionPointToStart(okB);
          auto fp = mlir::LLVM::GEPOp::create(
              mb.b, loc(), mb.ptrTy, mb.i8Ty, objPtr,
              llvm::ArrayRef<mlir::LLVM::GEPArg>{byteOff});
          auto ld = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, fp, /*alignment=*/8);
          ld.setTbaaAttr(makeFieldTbaa(clC8, byteOff));
          if (clsScope) ld.setAliasScopesAttr(clsScope);
          mlir::cf::BranchOp::create(mb.b, loc(), mergeB, mlir::ValueRange{ld});
          mb.b.setInsertionPointToStart(zeroB);
          mlir::cf::BranchOp::create(mb.b, loc(), mergeB, mlir::ValueRange{mb.cI64(0)});
          mb.b.setInsertionPointToStart(mergeB);
          pay = mergeB->getArgument(0);
        } else {
          pay = callRetScoped(getScSym, mb.i64Ty, {objPtr, mb.cI32(sSlot)});
        }
        return {mb.cI16(cl->fieldFixedTag[static_cast<size_t>(fieldIndex)]), pay};
      }
      int32_t eSlot = cl->fieldToEdgeSlot[static_cast<size_t>(fieldIndex)];
      if (eSlot >= 0) {
        int32_t edgeByteOff = hdrBytes + 8 * static_cast<int32_t>(cl->numScalars) + 8 * eSlot;
        mlir::Value refPtr;
        if (mb.opts.aotProfile == AotProfile::ReleaseLto && (clC8 || clC16) && isPolyCompact()) {
          auto nonNull = mlir::arith::CmpIOp::create(
              mb.b, loc(), mlir::arith::CmpIPredicate::ne, mb.ptrToPay(objPtr), mb.cI64(0));
          auto *okB = createBlock();
          auto *nullB = createBlock();
          auto *mergeB = createBlock();
          mergeB->addArgument(mb.ptrTy, loc());
          mlir::cf::CondBranchOp::create(mb.b, loc(), nonNull, okB, nullB);
          mb.b.setInsertionPointToStart(okB);
          auto fp = mlir::LLVM::GEPOp::create(
              mb.b, loc(), mb.ptrTy, mb.i8Ty, objPtr,
              llvm::ArrayRef<mlir::LLVM::GEPArg>{edgeByteOff});
          auto ld = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.ptrTy, fp, /*alignment=*/8);
          ld.setTbaaAttr(makeFieldTbaa(clC8, edgeByteOff));
          if (clsScope) ld.setAliasScopesAttr(clsScope);
          mlir::cf::BranchOp::create(mb.b, loc(), mergeB, mlir::ValueRange{ld});
          mb.b.setInsertionPointToStart(nullB);
          mlir::cf::BranchOp::create(mb.b, loc(), mergeB, mlir::ValueRange{mb.cNullPtr()});
          mb.b.setInsertionPointToStart(mergeB);
          refPtr = mergeB->getArgument(0);
        } else {
          refPtr = callRetScoped(getRefSym, mb.ptrTy, {objPtr, mb.cI32(edgeByteOff)});
        }
        auto pPay = mb.ptrToPay(refPtr);
        auto nonNull = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, pPay, mb.cI64(0));
        auto tag = mlir::arith::SelectOp::create(
            mb.b, loc(), nonNull,
            mb.cI16(cl->fieldFixedTag[static_cast<size_t>(fieldIndex)]),
            mb.cI16(cl->fieldNullishTag[static_cast<size_t>(fieldIndex)]));
        return {tag, pPay};
      }
    }
  }
  const bool confirmedNonGc = !mayHoldGcPtrTypeAot(resType) &&
                              mb.isConfirmedNonGcField(ownerType, fieldIndex, fieldName);
  const bool confirmedRefOnly = !confirmedNonGc &&
                                mb.isConfirmedManagedRefField(ownerType, fieldIndex, fieldName);
  int32_t exactTotalFields = -1;
  const bool directFast = mb.useLinuxX64FastIntrinsics() && fieldIndex >= 0 &&
                          mb.isConfirmedValidFieldSlot(ownerType, fieldIndex, fieldName, exactTotalFields);
  const bool dirC8 = useC8;
  const char *dirGetScSym = dirC8 ? "__tsfg_rt_obj_get_scalar_compact8"
                                  : (useC16 ? "__tsfg_rt_obj_get_scalar_compact16" : "__tsfg_rt_obj_get_scalar_direct");
  const char *dirGetRefSym = dirC8 ? "__tsfg_rt_obj_get_ref_compact8"
                                   : (useC16 ? "__tsfg_rt_obj_get_ref_compact16" : "__tsfg_rt_obj_get_ref_direct");
  const int32_t dirEdgeBase = dirC8 ? 16 : (useC16 ? 24 : 120);
  auto loadAt = [&](int32_t idx) -> BoxedVal {
    const bool useDirect = directFast && (idx == fieldIndex);
    const char *getScalarSym = useDirect ? dirGetScSym : "tsfg_rt_obj_get_scalar";
    auto loadEdge = [&]() -> mlir::Value {
      if (useDirect && exactTotalFields > 0) {
        int32_t edgeByteOff = dirEdgeBase + 16 * exactTotalFields + 8 * idx;
        return callRetScoped(dirGetRefSym, mb.ptrTy, {objPtr, mb.cI32(edgeByteOff)});
      }
      return mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(idx)});
    };
    auto loadScalar = [&](int32_t slot) -> mlir::Value {
      return useDirect ? callRetScoped(getScalarSym, mb.i64Ty, {objPtr, mb.cI32(slot)})
                       : mb.callRet(getScalarSym, mb.i64Ty, {objPtr, mb.cI32(slot)});
    };
    uint16_t staticFixedTag = 0;
    uint16_t staticNullishTag = TAG_UNDEF;
    const bool hasStaticTags = (idx == fieldIndex) &&
        mb.resolveConfirmedFieldStaticTags(ownerType, idx, fieldName, staticFixedTag, staticNullishTag);
    if (confirmedNonGc && idx == fieldIndex) {
      auto pay = loadScalar(1 + 2 * idx + 1);
      if (hasStaticTags) {
        return {mb.cI16(staticFixedTag), pay};
      }
      auto t64 = loadScalar(1 + 2 * idx);
      auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
      return {tag, pay};
    }
    if (confirmedRefOnly && idx == fieldIndex) {
      auto refPtr = loadEdge();
      auto pPay = mb.ptrToPay(refPtr);
      if (hasStaticTags) {
        auto nonNull = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, pPay, mb.cI64(0));
        auto tag = mlir::arith::SelectOp::create(mb.b, loc(), nonNull, mb.cI16(staticFixedTag), mb.cI16(staticNullishTag));
        return {tag, pPay};
      }
      auto t64 = loadScalar(1 + 2 * idx);
      auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
      return {tag, pPay};
    }
    auto t64 = loadScalar(1 + 2 * idx);
    auto pay = loadScalar(1 + 2 * idx + 1);
    auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
    auto isRef = mb.isGcPtrTag(tag);
    auto refPtr = loadEdge();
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
