// SPDX-License-Identifier: MIT
// E3 AOT Proven `noalias` Metadata, Strict IEEE-754 `-O2` Loop/SIMD Optimization Pipeline,
// and Dual-ISA (`x86-64-v2` + `AVX2` without FMA) `@system` SoA Kernel Multi-Versioning.
#pragma once

#include "unified-hir.h"
#include "unified-mlir-aot.h"
#include <cstdint>
#include <string>
#include <vector>

namespace llvm {
class Module;
class TargetMachine;
} // namespace llvm

namespace tsfg::unified::aot {

inline constexpr const char *kIsaCpuBaseline = "x86-64-v2";
inline constexpr const char *kIsaFeaturesV2 = "-avx,-avx2,-avx512f,-fma,-fma4";
inline constexpr const char *kIsaFeaturesAvx2 = "+avx2,-fma,-fma4,-avx512f";
inline constexpr const char *kIsaCpuWasm32 = "mvp";
inline constexpr const char *kIsaFeaturesWasm32 =
    "+simd128,+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,-relaxed-simd,-reference-types,-multivalue";
inline constexpr const char *kWasm32DataLayout =
    "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20";

inline bool isWasm32Triple(llvm::StringRef triple) {
  return triple == "wasm32-web" || triple.starts_with("wasm32");
}

struct EcsSoaColumnSpec {
  int32_t accessIndex = 0;
  int32_t fieldIndex = 0;
  std::string componentName;
  std::string fieldName;
  std::string scalarType;
  bool isWrite = false;
};

struct EcsSoaKernelMeta {
  std::string systemName;
  std::string functionId;
  std::string baseSym;
  std::string symV2;
  std::string symAvx2;
  std::string symWasmSimd128;
  std::vector<EcsSoaColumnSpec> columns;
  std::vector<std::string> scalarParamTypes;
  bool canTrap = false;
  bool vectorizedV2 = false;
  bool vectorizedAvx2 = false;
  bool vectorizedWasmSimd128 = false;
};

struct LoopSimdPipelineReport {
  std::vector<EcsSoaKernelMeta> ecsKernels;
  uint32_t noaliasAnnotatedFns = 0;
  uint32_t vectorizedLoops = 0;
  uint32_t slpVectorizedGroups = 0;
  uint32_t postSroaInlinedCalls = 0;
  uint32_t internalizedFns = 0;
  uint32_t eliminatedDeadFns = 0;
  bool strictFpClean = true;
};

// Emit dual-ISA `<sym>_v2` + `<sym>_avx2` SoA column kernels on x86_64, OR single-ISA
// `+simd128,-relaxed-simd` strict-FP (no FMA, canonical NaN) vectorized SoA kernels on wasm32
// (with zero x86 `_v2`/`_avx2` CPUID dispatch and zero GC shadow frame overhead).
bool emitDualIsaEcsSoaKernels(const HirProgram &prog, const AotEmitOptions &opts,
                              llvm::Module &llvmMod,
                              std::vector<EcsSoaKernelMeta> &outKernels,
                              std::string &errorOut);

// Inject LLVM `noalias` parameter attributes and `!alias.scope` / `!noalias` metadata on
// proven non-overlapping `@system` SoA column pointers and proven pure-scalar no-GC functions.
void annotateProvenNoAliasMetadata(const HirProgram &prog, llvm::Module &llvmMod,
                                   const std::vector<bool> &pureScalarNoGcMask,
                                   LoopSimdPipelineReport &report,
                                   const std::string &staticPrefix = "");

// Run the strict-IEEE-754 `-O2` scalar, loop, and vectorization optimization pipeline
// (`Promote`/`SROA`, `EarlyCSE`, `InstCombine`, `SimplifyCFG`, `LoopRotate`, `LICM`,
// `IndVarSimplify`, `LoopVectorize`, `SLPVectorizer`, `InstCombine`, `GVN`, `SimplifyCFG`, `ADCE`)
// with zero fast-math flags, zero reassociation, and zero FMA contraction.
// `tm` may be null when emitting wasm32 LLVM IR on an x86-only MLIR SDK build.
bool runStrictLoopSimdOptPipeline(llvm::Module &llvmMod, llvm::TargetMachine *tm,
                                  const AotEmitOptions &opts,
                                  LoopSimdPipelineReport &report,
                                  std::string &errorOut);

// Enforce strict IEEE-754 invariants across the entire LLVM IR module:
// zero `llvm.fma` / `llvm.fmuladd` intrinsics, zero fast-math flags, and zero wasm relaxed-simd.
bool auditStrictIeee754Module(const llvm::Module &llvmMod, std::string &errorOut);

} // namespace tsfg::unified::aot
