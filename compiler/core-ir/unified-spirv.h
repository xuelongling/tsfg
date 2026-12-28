// SPDX-License-Identifier: MIT
// Unified `@gpu_kernel` HIR -> Genuine MLIR `spirv` Dialect -> SPIR-V 1.3 Binary Serializer.
#pragma once

#include "unified-hir.h"
#include "unified/spirv/spirv-transpile-targets.h"
#include "llvm/Support/JSON.h"
#include <array>
#include <cstdint>
#include <string>
#include <vector>

namespace mlir {
class DialectRegistry;
class MLIRContext;
} // namespace mlir

namespace tsfg::unified {

struct SpirvEmitResult {
  std::string kernelName;
  int32_t workgroupSize = 1;
  std::array<int32_t, 3> workgroupDims = {1, 1, 1};
  int32_t totalSharedBytes = 0;
  uint32_t pushConstantBytes = 0;
  uint32_t nonUniformCount = 0;
  uint32_t uniformBindlessCount = 0;
  bool usesSubgroups = false;
  bool indirectDispatch = false;
  bool webgpuMegaBuffer = false;
  std::vector<uint32_t> words;
  std::string spirvMlirText;
  std::string mslSource;
  std::string wgslSource;
  std::string hlslSource;
  llvm::json::Value metadata = nullptr;
};

// Lower `@gpu_kernel` function(s) from verified `HirProgram` through MLIR `spirv` dialect
// (`MLIRSPIRVDialect`) and serialize to SPIR-V 1.3 (v2) or SPIR-V 1.5+ (v3 Bindless/Subgroups/f16)
// binary words (`MLIRSPIRVSerialization`), plus optional offline MSL 3.0 / WGSL 1.0 / HLSL SM 6.6.
// If `kernelName` is empty, lowers the first `@gpu_kernel` found in `prog`.
bool emitUnifiedSpirv(const HirProgram &prog, llvm::StringRef kernelName,
                      SpirvEmitResult &out, std::string &errorOut);

bool emitUnifiedGpuTargets(const HirProgram &prog, llvm::StringRef kernelName,
                           const GpuTargetSelection &targets,
                           SpirvEmitResult &out, std::string &errorOut);

void registerUnifiedSpirvDialects(mlir::DialectRegistry &registry);
void loadUnifiedSpirvDialects(mlir::MLIRContext &ctx);
bool emitUnifiedSpirvWithContext(const HirProgram &prog, llvm::StringRef kernelName,
                                 mlir::MLIRContext &ctx, SpirvEmitResult &out,
                                 std::string &errorOut);
bool emitUnifiedGpuTargetsWithContext(const HirProgram &prog, llvm::StringRef kernelName,
                                      const GpuTargetSelection &targets,
                                      mlir::MLIRContext &ctx, SpirvEmitResult &out,
                                      std::string &errorOut);

} // namespace tsfg::unified
