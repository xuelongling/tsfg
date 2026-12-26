// SPDX-License-Identifier: MIT
// E3 AOT Proven `noalias` Metadata, Strict IEEE-754 `-O2` Loop/SIMD Optimization Pipeline,
// and Dual-ISA (`x86-64-v2` + `AVX2` without FMA) `@system` SoA Kernel Multi-Versioning.
#pragma once

#include "unified-hir.h"
#include "unified-mlir-aot.h"
#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace llvm {
class Function;
class Module;
class TargetMachine;
} // namespace llvm

namespace tsfg::unified::aot {

inline constexpr const char *kIsaCpuBaseline = "x86-64-v2";
inline constexpr const char *kIsaCpuAvx2 = "x86-64-v3";
inline constexpr const char *kIsaFeaturesV2 = "-avx,-avx2,-avx512f,-fma,-fma4";
inline constexpr const char *kIsaFeaturesAvx2 = "+avx2,-fma,-fma4,-avx512f";
inline constexpr const char *kIsaCpuWasm32 = "mvp";
inline constexpr const char *kIsaFeaturesWasm32 =
    "+simd128,+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,-relaxed-simd,-reference-types,-multivalue";
inline constexpr const char *kWasm32DataLayout =
    "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20";
inline constexpr const char *kIsaCpuAArch64 = "generic";
inline constexpr const char *kIsaFeaturesAArch64 = "+neon";
inline constexpr const char *kAArch64ElfDataLayout =
    "e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32";
inline constexpr const char *kAArch64MachODataLayout =
    "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32";

inline bool isWasm32Triple(llvm::StringRef triple) {
  return triple == "wasm32-web" || triple.starts_with("wasm32");
}

inline bool isAArch64Triple(llvm::StringRef triple) {
  return triple.starts_with("aarch64") || triple.starts_with("arm64") ||
         triple == "linux-arm64" || triple == "linux-aarch64-gnu" ||
         triple == "linux-aarch64-musl" || triple == "macos-arm64" ||
         triple == "android-arm64" || triple == "ios-arm64" ||
         triple == "ios-arm64-sim";
}

inline bool isMachOTriple(llvm::StringRef triple) {
  return triple.contains("-apple-") || triple.starts_with("macos-") ||
         triple.starts_with("ios-") || triple.contains("darwin") ||
         triple.contains("macosx") || triple.contains("-ios");
}

inline bool isWindowsTriple(llvm::StringRef triple) {
  if (triple.empty()) return true;
  return triple.contains("windows") || triple.contains("msvc") ||
         triple.contains("mingw") || triple.contains("win32");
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
  std::string symNeon;
  std::vector<EcsSoaColumnSpec> columns;
  std::vector<std::string> scalarParamTypes;
  bool canTrap = false;
  bool vectorizedV2 = false;
  bool vectorizedAvx2 = false;
  bool vectorizedWasmSimd128 = false;
  bool vectorizedNeon = false;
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

// Emit dual-ISA `<sym>_v2` + `<sym>_avx2` SoA column kernels on x86_64, single-ISA
// `+simd128,-relaxed-simd` strict-FP vectorized SoA kernels on wasm32, OR single-ISA
// 128-bit `+neon` strict-FP (no FMA) vectorized SoA kernels on aarch64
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
void expandNoAliasViewPtrMarkers(llvm::Module &llvmMod);
void mergeAndCompactShadowFramesInFn(llvm::Function &F);
void optimizePreInlineRuntimeCalls(llvm::Module &llvmMod, bool coalesceFuel);
bool runStrictLoopSimdOptPipeline(llvm::Module &llvmMod, llvm::TargetMachine *tm,
                                  const AotEmitOptions &opts,
                                  LoopSimdPipelineReport &report,
                                  std::string &errorOut,
                                  std::function<void(llvm::Module &)> postInlineExpandFn = {});

// Build `tsfg.opt-goals.v1` structured optimization-obligation JSON from the optimized LLVM IR module.
llvm::json::Value buildAotOptGoalsJson(const HirProgram &prog,
                                       const AotEmitOptions &opts,
                                       llvm::Module &llvmMod,
                                       const LoopSimdPipelineReport &report,
                                       llvm::StringRef fnSymPrefix,
                                       llvm::StringRef staticPrefix);

// Enforce strict IEEE-754 invariants across the entire LLVM IR module:
// zero `llvm.fma` / `llvm.fmuladd` intrinsics, zero fast-math flags, and zero wasm relaxed-simd.
bool auditStrictIeee754Module(const llvm::Module &llvmMod, std::string &errorOut);

} // namespace tsfg::unified::aot
