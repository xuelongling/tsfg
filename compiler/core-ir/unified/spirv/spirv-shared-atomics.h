// SPDX-License-Identifier: MIT
// E6 GPU Compute v2 SPIR-V Helpers:
//   - 3D Workgroup BuiltIns (`GlobalInvocationId`, `LocalInvocationId`, `WorkgroupId`, `LocalInvocationIndex`)
//   - `StorageClass::Workgroup` shared-memory arrays + `OpControlBarrier`
//   - 9 32-bit integer `OpAtomic*` instructions (`StorageBuffer` & `Workgroup`)
//   - Strict HIR verification for 3D workgroup dims, 16 KiB shared-memory budget, and atomic element legality.
#pragma once

#include "../../unified-hir.h"
#include "mlir/Dialect/SPIRV/IR/SPIRVOps.h"
#include "mlir/Dialect/SPIRV/IR/SPIRVTypes.h"
#include "mlir/IR/Builders.h"
#include "llvm/ADT/ArrayRef.h"
#include "llvm/ADT/StringRef.h"
#include "llvm/Support/JSON.h"
#include <cstdint>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

constexpr int32_t kMaxGpuWorkgroupInvocations = 1024;
constexpr int32_t kMaxGpuWorkgroupSharedBytes = 16384;

// Verify `@gpu_kernel` metadata, 3D workgroup dims, <= 16 KiB shared-memory budget,
// atomic target/element legality, and forbidden GPU effects.
void verifyGpuKernelV2(const HirProgram &prog, const HirFunction &fn,
                       const std::set<std::string> &transitiveEffects,
                       std::vector<HirDiagnostic> &diags);

// Reject GPU-only intrinsics (`gpu_builtin`, `gpu_shared`, `gpu_atomic`) outside `@gpu_kernel`.
void verifyNonGpuFunctionForGpuIntrinsics(const HirFunction &fn,
                                          std::vector<HirDiagnostic> &diags);

// Compute aligned byte size & alignment for a GPU / WorkgroupShared element type.
bool computeGpuElemLayout(const HirProgram &prog, llvm::StringRef tsfgTy,
                          uint32_t &sizeOut, uint32_t &alignOut,
                          std::set<std::string> &visiting);

// Map a tsfg value-plane type (`f32`, `i32`, `u32`, `bool`, `Vec2f..Mat4f`, `@value`/`@component`)
// into an MLIR SPIR-V type. When `explicitLayout == true` (StorageBuffer / Uniform), struct members
// carry explicit Byte Offset decorations and `Mat4f` arrays carry ArrayStride 16.
// When `explicitLayout == false` (Workgroup / Function), structs/arrays omit explicit layout decorations.
mlir::Type mapSpirvElementType(const HirProgram &prog, mlir::OpBuilder &b,
                               llvm::StringRef tsfgTy, bool explicitLayout,
                               uint32_t &sizeOut, uint32_t &alignOut,
                               std::string &errorOut);

inline uint32_t spirvAlignedStride(uint32_t size, uint32_t align) {
  uint32_t a = align < 4 ? 4 : align;
  return (size + a - 1) & ~(a - 1);
}

struct SpirvBuiltinsState {
  mlir::spirv::GlobalVariableOp gidVar;
  mlir::spirv::GlobalVariableOp lidVar;
  mlir::spirv::GlobalVariableOp widVar;
  mlir::spirv::GlobalVariableOp lidxVar;
  bool usedGid = false;
  bool usedLid = false;
  bool usedWid = false;
  bool usedLidx = false;

  void declareAll(mlir::OpBuilder &b, mlir::Location loc);

  // Lower `gpuGlobalInvocationId{X,Y,Z}`, `gpuLocalInvocationId{X,Y,Z}`,
  // `gpuWorkgroupId{X,Y,Z}`, `gpuLocalInvocationIndex`, and `gpuWorkgroupBarrier`.
  // Sets `isVoidOut = true` and returns empty `mlir::Value{}` for `gpuWorkgroupBarrier`.
  mlir::Value emitBuiltin(llvm::StringRef op, mlir::OpBuilder &b, mlir::Location loc,
                          bool &isVoidOut, std::string &errorOut);

  // Populate EntryPoint interface list with used `Input` BuiltIn variables and erase unused ones.
  void finalizeInterface(mlir::MLIRContext &ctx,
                         llvm::SmallVectorImpl<mlir::Attribute> &iface);
};

struct SpirvSharedInfo {
  mlir::spirv::GlobalVariableOp var;
  mlir::Type elemType;
  std::string tsfgElemType;
  int32_t count = 0;
  int32_t byteSize = 0;
  const HirTypeDecl *structDecl = nullptr;
};

struct SpirvWorkgroupSharedState {
  std::map<std::string, SpirvSharedInfo> bySharedName;
  std::map<std::string, std::string> localToSharedName;

  bool declareGlobals(const HirProgram &prog, const HirGpuKernel &gk,
                      mlir::OpBuilder &b, mlir::Location loc,
                      llvm::json::Array &sharedMetaOut, std::string &errorOut);

  void collectLocalBindings(const std::vector<HirStmt> &stmts);
  void collectLocalBindingStmt(const HirStmt &s);

  const SpirvSharedInfo *findByLocal(llvm::StringRef localName) const;
  bool isSharedLocal(llvm::StringRef localName) const { return findByLocal(localName) != nullptr; }

  mlir::Value emitElemPtr(const SpirvSharedInfo &si, mlir::Value idxVal,
                          mlir::OpBuilder &b, mlir::Location loc) const;
};

// Emit one of the 9 SPIR-V 32-bit integer `OpAtomic*` instructions against a pointer to `i32`
// in either `StorageBuffer` (`Scope::Device`) or `Workgroup` (`Scope::Workgroup`) memory.
// For `gpuAtomicCompareExchange`, `valueArgs` must be `{expected, desired}`; for all other 8 ops,
// `valueArgs` must be `{value}`.
mlir::Value emitSpirvAtomicOp(llvm::StringRef opName, llvm::StringRef elemTsfgType,
                              mlir::Value elemPtr, bool isWorkgroupShared,
                              llvm::ArrayRef<mlir::Value> valueArgs,
                              mlir::OpBuilder &b, mlir::Location loc,
                              std::string &errorOut);

} // namespace tsfg::unified
