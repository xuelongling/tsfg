// SPDX-License-Identifier: MIT
// Wave P4-4A GPU Compute v3:
//   - Typed u32-indexed BindlessBuffers<T>, BindlessTextures2D<F>, PushConstants<P>
//   - IndirectDispatchArgs, subgroup ops, packed f16/Vec4f support
//   - Static rejection of raw 64-bit BDA pointers and WebGPU 1.0 multi-texture Bindless
//   - 100% automatic Core IR dataflow divergence analysis -> SPIR-V NonUniform injection
//   - Canonical tsfg.tmeta 1.6.0 gpuKernels layout emission
#pragma once

#include "../../unified-hir.h"
#include "llvm/ADT/StringRef.h"
#include "llvm/Support/JSON.h"
#include <cstdint>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

constexpr uint32_t kMaxGpuPushConstantBytes = 128;

bool isBindlessBuffersType(llvm::StringRef t);
bool isBindlessTextures2DType(llvm::StringRef t);
bool isPushConstantsType(llvm::StringRef t);
bool isGpuTexture2DType(llvm::StringRef t);
bool isIndirectDispatchArgsType(llvm::StringRef t);
bool isGpuV3AddressSpace(llvm::StringRef addrSpace);
bool isForbiddenBdaTypeNameV3(llvm::StringRef raw);
bool isForbiddenBdaIntrinsicV3(llvm::StringRef name);
bool isWebGpuTargetTriple(llvm::StringRef target);

// Extended layout supporting f16 (2 B) and IndirectDispatchArgs (12 B).
bool computeGpuElemLayoutV3(const HirProgram &prog, llvm::StringRef tsfgTy,
                            uint32_t &sizeOut, uint32_t &alignOut,
                            std::set<std::string> &visiting);

struct GpuBindingLayoutV3 {
  int32_t paramIndex = 0;
  int32_t binding = 0;
  std::string name;
  std::string addressSpace; // raw HIR addressSpace
  std::string kind;         // canonical tmeta 1.6.0 binding kind
  std::string access;       // readonly | writeonly | readwrite
  std::string elementType;
  uint32_t elementStride = 4;
  bool isBindless = false;
  bool isPushConstant = false;
  bool nonUniformIndex = false;
};

struct GpuKernelV3Analysis {
  bool usesV3Features = false;
  bool usesBindlessBuffers = false;
  bool usesBindlessTextures = false;
  bool usesPushConstants = false;
  bool usesSubgroups = false;
  bool usesFloat16 = false;
  bool usesPackedHalf = false;
  bool indirectDispatch = false;
  bool webgpuMegaBuffer = false;
  uint32_t pushConstantBytes = 0;
  uint32_t nonUniformCount = 0;
  uint32_t uniformBindlessCount = 0;
  std::string pushConstantName;
  std::string pushConstantElementType;
  std::vector<GpuBindingLayoutV3> descriptorBindings;
  std::vector<GpuBindingLayoutV3> allBindings;
  // Exact per-expression verdict for every Bindless elem_get/elem_set node.
  std::map<const HirExpr *, bool> exprIsDivergentBindless;
  // Tracks which descriptor bindings are referenced by any Bindless non-uniform access.
  std::set<std::string> nonUniformBindings;
  std::set<std::string> bindlessBindingNames;
};

// Analyze and verify a `@gpu_kernel` function under P4-4A rules.
// Returns false if any fatal diagnostic (BDA, push-constant overflow, WebGPU multi-texture) fired.
bool analyzeGpuKernelV3(const HirProgram &prog, const HirFunction &fn,
                        bool wantWgslTarget, GpuKernelV3Analysis &out,
                        std::vector<HirDiagnostic> &diags);

// Convenience verifier used by `unified-verify.cpp`.
void verifyGpuKernelV3(const HirProgram &prog, const HirFunction &fn,
                       bool wantWgslTarget, std::vector<HirDiagnostic> &diags);

// Post-process serialized SPIR-V binary words to automatically inject:
//   - Version 1.5 header upgrade (when v3 descriptor indexing / NonUniform is present)
//   - SPV_EXT_descriptor_indexing + RuntimeDescriptorArray / ShaderNonUniform /
//     {StorageBuffer,SampledImage}ArrayNonUniformIndexing capabilities
//   - `OpDecorate %id NonUniform` (5300) strictly on divergent Bindless accesses
//     (leaving uniform accesses untagged).
bool patchSpirvBinaryNonUniform(std::vector<uint32_t> &words,
                                const std::set<std::string> &bindlessBindingNames,
                                uint32_t &nonUniformDecoratedOut,
                                std::string &errorOut);

// Build canonical `tsfg.tmeta 1.6.0` `gpuKernels[]` entry matching `contracts/tmeta.schema.json`.
llvm::json::Object buildTmetaGpuKernelV3Json(const HirFunction &fn,
                                             const HirGpuKernel &gk,
                                             const GpuKernelV3Analysis &analysis);

} // namespace tsfg::unified
