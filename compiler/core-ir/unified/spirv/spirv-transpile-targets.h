// SPDX-License-Identifier: MIT
// Wave P4-4A Offline Multi-Target GPU Compute v3 Transpiler:
//   - MSL 3.0 (Argument Buffers Tier 2)
//   - WGSL 1.0 (Mega-Buffer virtual page-table fallback; static reject multi-texture Bindless)
//   - HLSL SM 6.6+ (ResourceDescriptorHeap[NonUniformResourceIndex(id)] + Root Constants)
#pragma once

#include "spirv-bindless-v3.h"
#include <string>
#include <vector>

namespace tsfg::unified {

struct GpuTargetSelection {
  bool spirv = true;
  bool msl = false;
  bool wgsl = false;
  bool hlsl = false;
};

bool parseGpuTargetsCsv(llvm::StringRef csv, GpuTargetSelection &out, std::string &errorOut);

bool emitMslV3(const HirProgram &prog, const HirFunction &fn, const HirGpuKernel &gk,
               const GpuKernelV3Analysis &analysis, std::string &outSource,
               std::string &errorOut);

bool emitWgslV3(const HirProgram &prog, const HirFunction &fn, const HirGpuKernel &gk,
                const GpuKernelV3Analysis &analysis, std::string &outSource,
                std::string &errorOut);

bool emitHlslV3(const HirProgram &prog, const HirFunction &fn, const HirGpuKernel &gk,
                const GpuKernelV3Analysis &analysis, std::string &outSource,
                std::string &errorOut);

} // namespace tsfg::unified
