// SPDX-License-Identifier: MIT
#include "spirv-shared-atomics.h"
#include "spirv-bindless-v3.h"
#include "mlir/Dialect/SPIRV/IR/SPIRVAttributes.h"
#include "mlir/Dialect/SPIRV/IR/SPIRVEnums.h"
#include <algorithm>
#include <limits>

namespace tsfg::unified {

namespace spv = mlir::spirv;

namespace {

void addGpuDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
                std::string msg, const HirSpan &span) {
  HirDiagnostic d;
  d.code = code.str();
  d.ruleId = "r01-gpu";
  d.phase = "semantic";
  d.severity = "error";
  d.message = std::move(msg);
  d.span = span;
  diags.push_back(std::move(d));
}

bool isValidGpuAtomicOp(llvm::StringRef op) {
  return op == "gpuAtomicAdd" || op == "gpuAtomicSub" ||
         op == "gpuAtomicMin" || op == "gpuAtomicMax" ||
         op == "gpuAtomicAnd" || op == "gpuAtomicOr" ||
         op == "gpuAtomicXor" || op == "gpuAtomicExchange" ||
         op == "gpuAtomicCompareExchange";
}

bool isGpuBindingElemAbiSafe(llvm::StringRef rawType, const HirProgram &prog,
                             std::set<std::string> &visiting, std::string &reasonOut) {
  llvm::StringRef t = rawType.trim();
  if (t.empty() || t == "void" || t == "f16" || t == "IndirectDispatchArgs") return true;
  if (isScalarType(t) && t != "undefined" && t != "null") return true;
  if (isSimdMathValueType(t)) return true;
  if (t == "string" || t == "any" || t == "unknown" || isArrayType(t) ||
      isMapType(t) || isSetType(t) || isFunctionType(t)) {
    reasonOut = "managed or dynamic type '" + t.str() + "' cannot cross @gpu_kernel boundary";
    return false;
  }
  const auto *td = prog.findType(t);
  if (!td) {
    reasonOut = "unknown or non-ABI type '" + t.str() + "'";
    return false;
  }
  if (td->kind == "class" || td->kind == "interface") {
    reasonOut = "managed class/interface '" + td->name + "' cannot cross @gpu_kernel boundary";
    return false;
  }
  if (visiting.count(td->id)) {
    reasonOut = "recursive GPU struct type cycle through '" + td->name + "'";
    return false;
  }
  visiting.insert(td->id);
  for (const auto &f : td->fields) {
    if (!isGpuBindingElemAbiSafe(f.type, prog, visiting, reasonOut)) {
      visiting.erase(td->id);
      return false;
    }
  }
  visiting.erase(td->id);
  return true;
}

void verifyGpuExpr(const HirProgram &prog, const HirFunction &fn, const HirExpr *e,
                   std::vector<HirDiagnostic> &diags) {
  if (!e) return;

  if (e->kind == "gpu_atomic") {
    if (!isValidGpuAtomicOp(e->op)) {
      addGpuDiag(diags, "r11-gpu-atomic-type",
                 "@gpu_kernel '" + fn.name + "' unknown atomic op '" + e->op + "'", e->span);
    }
    const size_t wantArgs = (e->op == "gpuAtomicCompareExchange") ? 3u : 2u;
    if (e->args.size() != wantArgs) {
      addGpuDiag(diags, "r11-gpu-atomic-type",
                 "@gpu_kernel '" + fn.name + "' " + e->op + " expects " +
                     std::to_string(wantArgs) + " arguments",
                 e->span);
    }
    std::string elemTy;
    bool validReceiver = false;
    if (e->receiver) {
      llvm::StringRef rt = e->receiver->type;
      if (isStorageBufferType(rt)) {
        elemTy = unwrapGenericArg(rt, "StorageBuffer<");
        validReceiver = true;
      } else if (isWorkgroupSharedType(rt)) {
        elemTy = unwrapGenericArg(rt, "WorkgroupShared<");
        validReceiver = true;
      }
    }
    if (!validReceiver) {
      std::string got = e->receiver ? e->receiver->type : "<missing>";
      addGpuDiag(diags, "r11-gpu-atomic-type",
                 "@gpu_kernel '" + fn.name + "' " + e->op +
                     " requires mutable StorageBuffer<i32|u32> or WorkgroupShared<i32|u32>, got '" +
                     got + "'",
                 e->span);
    }
    llvm::StringRef checkElem = !elemTy.empty() ? llvm::StringRef(elemTy)
                                : (!e->ownerType.empty() ? llvm::StringRef(e->ownerType)
                                                         : llvm::StringRef(e->type));
    if (checkElem != "i32" && checkElem != "u32") {
      addGpuDiag(diags, "r11-gpu-atomic-type",
                 "@gpu_kernel '" + fn.name + "' " + e->op +
                     " only supports 32-bit integer types i32 or u32, got '" + checkElem.str() + "'",
                 e->span);
    }
  } else if (e->kind == "gpu_shared" && e->op == "declare") {
    int64_t cnt = parseInt64Val(e->intVal);
    if (cnt <= 0) {
      addGpuDiag(diags, "r11-gpu-shared-limit",
                 "@gpu_kernel '" + fn.name + "' declareWorkgroupShared count must be > 0", e->span);
    }
    std::set<std::string> visiting;
    uint32_t sz = 0, al = 0;
    if (!computeGpuElemLayout(prog, e->ownerType, sz, al, visiting)) {
      addGpuDiag(diags, "r11-gpu-illegal-effect",
                 "@gpu_kernel '" + fn.name + "' unsupported WorkgroupShared element type '" +
                     e->ownerType + "'",
                 e->span);
    }
  }

  verifyGpuExpr(prog, fn, e->left.get(), diags);
  verifyGpuExpr(prog, fn, e->right.get(), diags);
  verifyGpuExpr(prog, fn, e->cond.get(), diags);
  verifyGpuExpr(prog, fn, e->thenExpr.get(), diags);
  verifyGpuExpr(prog, fn, e->elseExpr.get(), diags);
  verifyGpuExpr(prog, fn, e->receiver.get(), diags);
  for (const auto &a : e->args) verifyGpuExpr(prog, fn, a.get(), diags);
  for (const auto &p : e->props) verifyGpuExpr(prog, fn, p.value.get(), diags);
}

void verifyGpuStmt(const HirProgram &prog, const HirFunction &fn, const HirStmt &s,
                   std::vector<HirDiagnostic> &diags) {
  verifyGpuExpr(prog, fn, s.expr.get(), diags);
  if (s.init) verifyGpuStmt(prog, fn, *s.init, diags);
  verifyGpuExpr(prog, fn, s.cond.get(), diags);
  verifyGpuExpr(prog, fn, s.update.get(), diags);
  for (const auto &st : s.thenStmts) verifyGpuStmt(prog, fn, st, diags);
  for (const auto &st : s.elseStmts) verifyGpuStmt(prog, fn, st, diags);
  for (const auto &st : s.body) verifyGpuStmt(prog, fn, st, diags);
  for (const auto &c : s.cases) {
    verifyGpuExpr(prog, fn, c.test.get(), diags);
    for (const auto &st : c.body) verifyGpuStmt(prog, fn, st, diags);
  }
  for (const auto &st : s.catchBody) verifyGpuStmt(prog, fn, st, diags);
  for (const auto &st : s.finallyBody) verifyGpuStmt(prog, fn, st, diags);
}

void scanNonGpuExpr(const HirFunction &fn, const HirExpr *e, std::vector<HirDiagnostic> &diags) {
  if (!e) return;
  if (e->kind == "gpu_builtin" || e->kind == "gpu_shared" || e->kind == "gpu_atomic") {
    addGpuDiag(diags, "r11-gpu-illegal-effect",
               "GPU intrinsic '" + e->op + "' is only permitted inside @gpu_kernel (found in '" +
                   fn.name + "')",
               e->span);
  }
  scanNonGpuExpr(fn, e->left.get(), diags);
  scanNonGpuExpr(fn, e->right.get(), diags);
  scanNonGpuExpr(fn, e->cond.get(), diags);
  scanNonGpuExpr(fn, e->thenExpr.get(), diags);
  scanNonGpuExpr(fn, e->elseExpr.get(), diags);
  scanNonGpuExpr(fn, e->receiver.get(), diags);
  for (const auto &a : e->args) scanNonGpuExpr(fn, a.get(), diags);
  for (const auto &p : e->props) scanNonGpuExpr(fn, p.value.get(), diags);
}

void scanNonGpuStmt(const HirFunction &fn, const HirStmt &s, std::vector<HirDiagnostic> &diags) {
  scanNonGpuExpr(fn, s.expr.get(), diags);
  if (s.init) scanNonGpuStmt(fn, *s.init, diags);
  scanNonGpuExpr(fn, s.cond.get(), diags);
  scanNonGpuExpr(fn, s.update.get(), diags);
  for (const auto &st : s.thenStmts) scanNonGpuStmt(fn, st, diags);
  for (const auto &st : s.elseStmts) scanNonGpuStmt(fn, st, diags);
  for (const auto &st : s.body) scanNonGpuStmt(fn, st, diags);
  for (const auto &c : s.cases) {
    scanNonGpuExpr(fn, c.test.get(), diags);
    for (const auto &st : c.body) scanNonGpuStmt(fn, st, diags);
  }
  for (const auto &st : s.catchBody) scanNonGpuStmt(fn, st, diags);
  for (const auto &st : s.finallyBody) scanNonGpuStmt(fn, st, diags);
}

} // namespace

bool computeGpuElemLayout(const HirProgram &prog, llvm::StringRef tsfgTy,
                          uint32_t &sizeOut, uint32_t &alignOut,
                          std::set<std::string> &visiting) {
  if (tsfgTy == "i32" || tsfgTy == "u32" || tsfgTy == "f32") {
    sizeOut = 4;
    alignOut = 4;
    return true;
  }
  if (tsfgTy == "Vec2f") {
    sizeOut = 8;
    alignOut = 8;
    return true;
  }
  if (tsfgTy == "Vec3f") {
    sizeOut = 12;
    alignOut = 16;
    return true;
  }
  if (tsfgTy == "Vec4f" || tsfgTy == "Quatf") {
    sizeOut = 16;
    alignOut = 16;
    return true;
  }
  if (tsfgTy == "Mat4f") {
    sizeOut = 64;
    alignOut = 16;
    return true;
  }
  const auto *td = prog.findType(tsfgTy);
  if (!td || (td->kind != "value" && td->kind != "component") || td->fields.empty()) {
    return false;
  }
  if (visiting.count(td->id)) return false;
  visiting.insert(td->id);
  uint32_t off = 0;
  uint32_t maxAlign = 4;
  for (const auto &f : td->fields) {
    uint32_t fsz = 0, fal = 0;
    if (!computeGpuElemLayout(prog, f.type, fsz, fal, visiting)) {
      visiting.erase(td->id);
      return false;
    }
    off = (off + fal - 1) & ~(fal - 1);
    off += fsz;
    if (fal > maxAlign) maxAlign = fal;
  }
  visiting.erase(td->id);
  sizeOut = (off + maxAlign - 1) & ~(maxAlign - 1);
  alignOut = maxAlign;
  return true;
}

void verifyGpuKernelV2(const HirProgram &prog, const HirFunction &fn,
                       const std::set<std::string> &transitiveEffects,
                       std::vector<HirDiagnostic> &diags) {
  if (!fn.gpuKernel.has_value()) {
    addGpuDiag(diags, "r11-gpu-missing-metadata",
               "@gpu_kernel '" + fn.name + "' missing gpuKernel metadata", fn.span);
  } else {
    const auto &gk = *fn.gpuKernel;
    int64_t dx = gk.workgroupDims[0];
    int64_t dy = gk.workgroupDims[1];
    int64_t dz = gk.workgroupDims[2];
    if (dx <= 0 || dy <= 0 || dz <= 0) {
      llvm::StringRef code =
          (gk.workgroupSize <= 0 && dy == 1 && dz == 1) ? "r11-gpu-invalid-workgroup"
                                                        : "r11-gpu-workgroup-size";
      addGpuDiag(diags, code,
                 "@gpu_kernel '" + fn.name + "' workgroupSize dimensions must all be >= 1",
                 fn.span);
    } else if (dx > kMaxGpuWorkgroupInvocations || dy > kMaxGpuWorkgroupInvocations ||
               dz > kMaxGpuWorkgroupInvocations || dx * dy > kMaxGpuWorkgroupInvocations ||
               dx * dy * dz > kMaxGpuWorkgroupInvocations ||
               gk.workgroupSize > kMaxGpuWorkgroupInvocations) {
      addGpuDiag(diags, "r11-gpu-workgroup-size",
                 "@gpu_kernel '" + fn.name + "' workgroupSize [" + std::to_string(dx) + ", " +
                     std::to_string(dy) + ", " + std::to_string(dz) + "] exceeds max " +
                     std::to_string(kMaxGpuWorkgroupInvocations) + " invocations",
                 fn.span);
    }

    for (const auto &b : gk.bindings) {
      if (b.addressSpace == "bindless_texture_2d_array") continue;
      std::set<std::string> visiting;
      std::string reason;
      if (!isGpuBindingElemAbiSafe(b.elementType, prog, visiting, reason)) {
        addGpuDiag(diags, "r11-gpu-illegal-param",
                   "@gpu_kernel '" + fn.name + "' binding '" + b.name +
                       "' has non-ABI element type: " + reason,
                   fn.span);
      }
    }

    int64_t totalShared = 0;
    bool reportedSharedLimit = false;
    for (const auto &gs : gk.sharedBuffers) {
      if (gs.count <= 0) {
        addGpuDiag(diags, "r11-gpu-shared-limit",
                   "@gpu_kernel '" + fn.name + "' shared buffer '" + gs.name +
                       "' must have positive element count",
                   gs.span);
        reportedSharedLimit = true;
        continue;
      }
      std::set<std::string> visiting;
      uint32_t esz = 0, eal = 0;
      if (!computeGpuElemLayout(prog, gs.elementType, esz, eal, visiting)) {
        addGpuDiag(diags, "r11-gpu-illegal-effect",
                   "@gpu_kernel '" + fn.name + "' shared buffer '" + gs.name +
                       "' has unsupported element type '" + gs.elementType + "'",
                   gs.span);
        continue;
      }
      uint32_t stride = spirvAlignedStride(esz, eal);
      int64_t bufBytes = static_cast<int64_t>(gs.count) * static_cast<int64_t>(stride);
      if (bufBytes > kMaxGpuWorkgroupSharedBytes ||
          totalShared + bufBytes > kMaxGpuWorkgroupSharedBytes) {
        totalShared = kMaxGpuWorkgroupSharedBytes + 1;
      } else {
        totalShared += bufBytes;
      }
    }
    if (!reportedSharedLimit &&
        (totalShared > kMaxGpuWorkgroupSharedBytes ||
         gk.totalSharedBytes > kMaxGpuWorkgroupSharedBytes)) {
      addGpuDiag(diags, "r11-gpu-shared-limit",
                 "@gpu_kernel '" + fn.name + "' total WorkgroupShared size exceeds 16,384 byte limit",
                 fn.span);
    }
  }

  for (const auto &st : fn.body) {
    verifyGpuStmt(prog, fn, st, diags);
  }

  for (llvm::StringRef forbidden :
       {"alloc", "managed_ref", "throw", "host_call", "indirect_call", "async", "closure"}) {
    if (transitiveEffects.count(forbidden.str())) {
      addGpuDiag(diags, "r11-gpu-illegal-effect",
                 "@gpu_kernel '" + fn.name + "' forbids effect '" + forbidden.str() + "'",
                 fn.span);
    }
  }
}

void verifyNonGpuFunctionForGpuIntrinsics(const HirFunction &fn,
                                          std::vector<HirDiagnostic> &diags) {
  for (const auto &st : fn.body) {
    scanNonGpuStmt(fn, st, diags);
  }
}

mlir::Type mapSpirvElementType(const HirProgram &prog, mlir::OpBuilder &b,
                               llvm::StringRef tsfgTy, bool explicitLayout,
                               uint32_t &sizeOut, uint32_t &alignOut,
                               std::string &errorOut) {
  mlir::Type i32Ty = b.getI32Type();
  mlir::Type f32Ty = b.getF32Type();

  if (tsfgTy == "f16") {
    sizeOut = 2;
    alignOut = 2;
    return b.getF16Type();
  }
  if (tsfgTy == "IndirectDispatchArgs") {
    sizeOut = 12;
    alignOut = 4;
    if (explicitLayout) {
      return spv::StructType::get({i32Ty, i32Ty, i32Ty}, {0, 4, 8});
    }
    return spv::StructType::get({i32Ty, i32Ty, i32Ty});
  }
  if (tsfgTy == "f32" || tsfgTy == "f64" || tsfgTy == "number") {
    sizeOut = 4;
    alignOut = 4;
    return f32Ty;
  }
  if (tsfgTy == "bool" || tsfgTy == "boolean" || isIntScalarType(tsfgTy)) {
    sizeOut = 4;
    alignOut = 4;
    return i32Ty;
  }
  if (tsfgTy == "Vec2f") {
    sizeOut = 8;
    alignOut = 8;
    return mlir::VectorType::get({2}, f32Ty);
  }
  if (tsfgTy == "Vec3f") {
    sizeOut = 12;
    alignOut = 16;
    return mlir::VectorType::get({3}, f32Ty);
  }
  if (tsfgTy == "Vec4f" || tsfgTy == "Quatf") {
    sizeOut = 16;
    alignOut = 16;
    return mlir::VectorType::get({4}, f32Ty);
  }
  if (tsfgTy == "Mat4f") {
    sizeOut = 64;
    alignOut = 16;
    auto colTy = mlir::VectorType::get({4}, f32Ty);
    return explicitLayout ? spv::ArrayType::get(colTy, 4, 16) : spv::ArrayType::get(colTy, 4);
  }
  if (const auto *td = prog.findType(tsfgTy)) {
    llvm::SmallVector<mlir::Type, 8> memberTypes;
    llvm::SmallVector<spv::StructType::OffsetInfo, 8> offsets;
    uint32_t off = 0;
    uint32_t maxAlign = 4;
    for (const auto &fld : td->fields) {
      uint32_t fs = 4, fa = 4;
      mlir::Type ft = mapSpirvElementType(prog, b, fld.type, explicitLayout, fs, fa, errorOut);
      if (!ft) return nullptr;
      uint32_t align = std::max<uint32_t>(fa, 4);
      off = (off + align - 1) & ~(align - 1);
      offsets.push_back(off);
      memberTypes.push_back(ft);
      off += fs;
      if (align > maxAlign) maxAlign = align;
    }
    if (memberTypes.empty()) {
      memberTypes.push_back(i32Ty);
      offsets.push_back(0);
      off = 4;
    }
    sizeOut = (off + maxAlign - 1) & ~(maxAlign - 1);
    alignOut = maxAlign;
    if (explicitLayout) {
      return spv::StructType::get(memberTypes, offsets);
    }
    return spv::StructType::get(memberTypes);
  }
  errorOut = "[unified-spirv-type] unsupported GPU element type '" + tsfgTy.str() + "'";
  return nullptr;
}

void SpirvBuiltinsState::declareAll(mlir::OpBuilder &b, mlir::Location loc) {
  auto i32Ty = b.getI32Type();
  auto vec3I32Ty = mlir::VectorType::get({3}, i32Ty);
  auto vec3InPtrTy = spv::PointerType::get(vec3I32Ty, spv::StorageClass::Input);
  auto scalarInPtrTy = spv::PointerType::get(i32Ty, spv::StorageClass::Input);

  gidVar = spv::GlobalVariableOp::create(b, loc, vec3InPtrTy, "tsfg_global_invocation_id",
                                         spv::BuiltIn::GlobalInvocationId);
  lidVar = spv::GlobalVariableOp::create(b, loc, vec3InPtrTy, "tsfg_local_invocation_id",
                                         spv::BuiltIn::LocalInvocationId);
  widVar = spv::GlobalVariableOp::create(b, loc, vec3InPtrTy, "tsfg_workgroup_id",
                                         spv::BuiltIn::WorkgroupId);
  lidxVar = spv::GlobalVariableOp::create(b, loc, scalarInPtrTy, "tsfg_local_invocation_index",
                                          spv::BuiltIn::LocalInvocationIndex);
}

mlir::Value SpirvBuiltinsState::emitBuiltin(llvm::StringRef op, mlir::OpBuilder &b,
                                            mlir::Location loc, bool &isVoidOut,
                                            std::string &errorOut) {
  isVoidOut = false;
  auto emitVec3Comp = [&](spv::GlobalVariableOp gv, int32_t idx) -> mlir::Value {
    auto addr = spv::AddressOfOp::create(b, loc, gv).getResult();
    auto vec = spv::LoadOp::create(b, loc, addr).getResult();
    return spv::CompositeExtractOp::create(b, loc, vec, llvm::ArrayRef<int32_t>{idx}).getResult();
  };

  if (op == "gpuGlobalInvocationIdX") { usedGid = true; return emitVec3Comp(gidVar, 0); }
  if (op == "gpuGlobalInvocationIdY") { usedGid = true; return emitVec3Comp(gidVar, 1); }
  if (op == "gpuGlobalInvocationIdZ") { usedGid = true; return emitVec3Comp(gidVar, 2); }
  if (op == "gpuLocalInvocationIdX")  { usedLid = true; return emitVec3Comp(lidVar, 0); }
  if (op == "gpuLocalInvocationIdY")  { usedLid = true; return emitVec3Comp(lidVar, 1); }
  if (op == "gpuLocalInvocationIdZ")  { usedLid = true; return emitVec3Comp(lidVar, 2); }
  if (op == "gpuWorkgroupIdX")        { usedWid = true; return emitVec3Comp(widVar, 0); }
  if (op == "gpuWorkgroupIdY")        { usedWid = true; return emitVec3Comp(widVar, 1); }
  if (op == "gpuWorkgroupIdZ")        { usedWid = true; return emitVec3Comp(widVar, 2); }
  if (op == "gpuLocalInvocationIndex") {
    usedLidx = true;
    auto addr = spv::AddressOfOp::create(b, loc, lidxVar).getResult();
    return spv::LoadOp::create(b, loc, addr).getResult();
  }
  if (op == "gpuWorkgroupBarrier") {
    spv::ControlBarrierOp::create(
        b, loc, spv::Scope::Workgroup, spv::Scope::Workgroup,
        spv::MemorySemantics::AcquireRelease | spv::MemorySemantics::WorkgroupMemory);
    isVoidOut = true;
    return mlir::Value{};
  }
  errorOut = "[unified-spirv-builtin] unsupported GPU builtin '" + op.str() + "'";
  return mlir::Value{};
}

void SpirvBuiltinsState::finalizeInterface(mlir::MLIRContext &ctx,
                                           llvm::SmallVectorImpl<mlir::Attribute> &iface) {
  auto handleVar = [&](spv::GlobalVariableOp &gv, bool used) {
    if (!gv) return;
    if (used) {
      iface.push_back(mlir::SymbolRefAttr::get(&ctx, gv.getSymName()));
    } else {
      gv.erase();
    }
  };
  handleVar(gidVar, usedGid);
  handleVar(lidVar, usedLid);
  handleVar(widVar, usedWid);
  handleVar(lidxVar, usedLidx);
}

bool SpirvWorkgroupSharedState::declareGlobals(const HirProgram &prog, const HirGpuKernel &gk,
                                               mlir::OpBuilder &b, mlir::Location loc,
                                               llvm::json::Array &sharedMetaOut,
                                               std::string &errorOut) {
  int64_t totalBytes = 0;
  for (const auto &gs : gk.sharedBuffers) {
    if (gs.count <= 0) {
      errorOut = "[r11-gpu-shared-limit] WorkgroupShared '" + gs.name + "' count must be > 0";
      return false;
    }
    uint32_t elemSize = 4, elemAlign = 4;
    mlir::Type elemTy =
        mapSpirvElementType(prog, b, gs.elementType, /*explicitLayout=*/false,
                            elemSize, elemAlign, errorOut);
    if (!elemTy) return false;

    uint32_t stride = spirvAlignedStride(elemSize, elemAlign);
    int64_t bufBytes = static_cast<int64_t>(gs.count) * static_cast<int64_t>(stride);
    totalBytes += bufBytes;
    if (totalBytes > kMaxGpuWorkgroupSharedBytes) {
      errorOut = "[r11-gpu-shared-limit] total WorkgroupShared bytes exceed 16,384 byte limit";
      return false;
    }

    auto arrTy = spv::ArrayType::get(elemTy, static_cast<unsigned>(gs.count));
    auto ptrTy = spv::PointerType::get(arrTy, spv::StorageClass::Workgroup);
    std::string symName = "tsfg_wg_" + gs.name;
    auto gv = spv::GlobalVariableOp::create(b, loc, ptrTy, symName, mlir::FlatSymbolRefAttr{});

    bySharedName[gs.name] = {gv, elemTy, gs.elementType, gs.count,
                             static_cast<int32_t>(bufBytes), prog.findType(gs.elementType)};
    sharedMetaOut.push_back(llvm::json::Object{
        {"name", gs.name},
        {"symbol", symName},
        {"elementType", gs.elementType},
        {"count", static_cast<int64_t>(gs.count)},
        {"elementStride", static_cast<int64_t>(stride)},
        {"byteSize", bufBytes},
    });
  }
  return true;
}

void SpirvWorkgroupSharedState::collectLocalBindingStmt(const HirStmt &s) {
  if (s.kind == "var" && !s.name.empty() && s.expr) {
    if (s.expr->kind == "gpu_shared" && s.expr->op == "declare" && !s.expr->name.empty()) {
      localToSharedName[s.name] = s.expr->name;
    } else if (s.expr->kind == "local" && isWorkgroupSharedType(s.type)) {
      auto it = localToSharedName.find(s.expr->name);
      if (it != localToSharedName.end()) {
        localToSharedName[s.name] = it->second;
      }
    }
  }
  if (s.init) collectLocalBindingStmt(*s.init);
  collectLocalBindings(s.thenStmts);
  collectLocalBindings(s.elseStmts);
  collectLocalBindings(s.body);
  for (const auto &c : s.cases) collectLocalBindings(c.body);
}

void SpirvWorkgroupSharedState::collectLocalBindings(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) collectLocalBindingStmt(s);
}

const SpirvSharedInfo *SpirvWorkgroupSharedState::findByLocal(llvm::StringRef localName) const {
  auto lit = localToSharedName.find(localName.str());
  if (lit != localToSharedName.end()) {
    auto sit = bySharedName.find(lit->second);
    if (sit != bySharedName.end()) return &sit->second;
  }
  auto direct = bySharedName.find(localName.str());
  if (direct != bySharedName.end()) return &direct->second;
  return nullptr;
}

mlir::Value SpirvWorkgroupSharedState::emitElemPtr(const SpirvSharedInfo &si,
                                                   mlir::Value idxVal,
                                                   mlir::OpBuilder &b,
                                                   mlir::Location loc) const {
  auto basePtr = spv::AddressOfOp::create(b, loc, si.var).getResult();
  auto elemPtrTy = spv::PointerType::get(si.elemType, spv::StorageClass::Workgroup);
  return spv::AccessChainOp::create(b, loc, elemPtrTy, basePtr, mlir::ValueRange{idxVal})
      .getResult();
}

mlir::Value emitSpirvAtomicOp(llvm::StringRef opName, llvm::StringRef elemTsfgType,
                              mlir::Value elemPtr, bool isWorkgroupShared,
                              llvm::ArrayRef<mlir::Value> valueArgs,
                              mlir::OpBuilder &b, mlir::Location loc,
                              std::string &errorOut) {
  if (!elemPtr) {
    errorOut = "[r11-gpu-atomic-type] null pointer target for " + opName.str();
    return nullptr;
  }
  auto ptrTy = llvm::dyn_cast<spv::PointerType>(elemPtr.getType());
  if (!ptrTy || !ptrTy.getPointeeType().isInteger(32)) {
    errorOut = "[r11-gpu-atomic-type] " + opName.str() +
               " requires pointer to 32-bit integer (i32/u32)";
    return nullptr;
  }
  if (elemTsfgType != "i32" && elemTsfgType != "u32") {
    errorOut = "[r11-gpu-atomic-type] " + opName.str() +
               " only supports i32 or u32, got '" + elemTsfgType.str() + "'";
    return nullptr;
  }

  mlir::Type i32Ty = b.getI32Type();
  const spv::Scope scope = isWorkgroupShared ? spv::Scope::Workgroup : spv::Scope::Device;
  const spv::MemorySemantics sem = spv::MemorySemantics::None;
  const bool isSigned = (elemTsfgType == "i32");

  if (opName == "gpuAtomicCompareExchange") {
    if (valueArgs.size() != 2 || !valueArgs[0] || !valueArgs[1]) {
      errorOut = "[r11-gpu-atomic-type] gpuAtomicCompareExchange requires expected and desired values";
      return nullptr;
    }
    // Note SPIR-V operand order: (pointer, scope, equalSem, unequalSem, value=desired, comparator=expected).
    return spv::AtomicCompareExchangeOp::create(
               b, loc, i32Ty, elemPtr, scope, sem, sem,
               /*value=desired*/ valueArgs[1],
               /*comparator=expected*/ valueArgs[0])
        .getResult();
  }

  if (valueArgs.size() != 1 || !valueArgs[0]) {
    errorOut = "[r11-gpu-atomic-type] " + opName.str() + " requires a 32-bit integer value operand";
    return nullptr;
  }
  mlir::Value val = valueArgs[0];

  if (opName == "gpuAtomicAdd") {
    return spv::AtomicIAddOp::create(b, loc, i32Ty, elemPtr, scope, sem, val).getResult();
  }
  if (opName == "gpuAtomicSub") {
    return spv::AtomicISubOp::create(b, loc, i32Ty, elemPtr, scope, sem, val).getResult();
  }
  if (opName == "gpuAtomicMin") {
    return isSigned
               ? spv::AtomicSMinOp::create(b, loc, i32Ty, elemPtr, scope, sem, val).getResult()
               : spv::AtomicUMinOp::create(b, loc, i32Ty, elemPtr, scope, sem, val).getResult();
  }
  if (opName == "gpuAtomicMax") {
    return isSigned
               ? spv::AtomicSMaxOp::create(b, loc, i32Ty, elemPtr, scope, sem, val).getResult()
               : spv::AtomicUMaxOp::create(b, loc, i32Ty, elemPtr, scope, sem, val).getResult();
  }
  if (opName == "gpuAtomicAnd") {
    return spv::AtomicAndOp::create(b, loc, i32Ty, elemPtr, scope, sem, val).getResult();
  }
  if (opName == "gpuAtomicOr") {
    return spv::AtomicOrOp::create(b, loc, i32Ty, elemPtr, scope, sem, val).getResult();
  }
  if (opName == "gpuAtomicXor") {
    return spv::AtomicXorOp::create(b, loc, i32Ty, elemPtr, scope, sem, val).getResult();
  }
  if (opName == "gpuAtomicExchange") {
    return spv::AtomicExchangeOp::create(b, loc, i32Ty, elemPtr, scope, sem, val).getResult();
  }

  errorOut = "[r11-gpu-atomic-type] unsupported GPU atomic op '" + opName.str() + "'";
  return nullptr;
}

} // namespace tsfg::unified
