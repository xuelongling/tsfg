// SPDX-License-Identifier: MIT
// Unified `@gpu_kernel` HIR -> Genuine MLIR `spirv` Dialect -> SPIR-V 1.3 Binary Serializer.
#pragma once

#include "unified-hir.h"
#include "llvm/Support/JSON.h"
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
  std::vector<uint32_t> words;
  std::string spirvMlirText;
  llvm::json::Value metadata = nullptr;
};

// Lower `@gpu_kernel` function(s) from verified `HirProgram` through MLIR `spirv` dialect
// (`MLIRSPIRVDialect`) and serialize to SPIR-V 1.3 binary words (`MLIRSPIRVSerialization`).
// If `kernelName` is empty, lowers the first `@gpu_kernel` found in `prog`.
bool emitUnifiedSpirv(const HirProgram &prog, llvm::StringRef kernelName,
                      SpirvEmitResult &out, std::string &errorOut);

void registerUnifiedSpirvDialects(mlir::DialectRegistry &registry);
void loadUnifiedSpirvDialects(mlir::MLIRContext &ctx);
bool emitUnifiedSpirvWithContext(const HirProgram &prog, llvm::StringRef kernelName,
                                 mlir::MLIRContext &ctx, SpirvEmitResult &out,
                                 std::string &errorOut);

} // namespace tsfg::unified
