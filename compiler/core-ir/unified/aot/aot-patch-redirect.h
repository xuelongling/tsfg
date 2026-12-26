// SPDX-License-Identifier: MIT
// Phase 6 S11: Three-Tier AOT Compilation Profiles (`dev-hotreload`, `release-patchable`,
// `release-lto`), 64-Byte Cache-Aligned Flat `PatchRedirectTable`, Pure-Scalar No-GC Frame
// Analysis, and Post-`SROA`/`Mem2Reg` LLVM Module Inliner + `release-lto` Internalization/DCE.
#pragma once

#include "aot-loop-simd.h"
#include "unified-hir.h"
#include "unified-mlir-aot.h"
#include "llvm/IR/PassManager.h"
#include "llvm/Support/JSON.h"
#include <cstdint>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace llvm {
class Module;
} // namespace llvm

namespace tsfg::unified::aot {

struct PatchRedirectSlotInfo {
  uint32_t slot = 0;
  uint32_t fnIdx = 0;
  uint32_t paramCount = 0;
  uint64_t sigHash = 0;
  std::string sigHashHex;
  std::string fnName;
  std::string origFnSym;
  std::string stubSym;
  bool isSystem = false;
};

struct PatchRedirectPlan {
  bool enabled = false;
  std::vector<PatchRedirectSlotInfo> slots;
  std::map<uint32_t, uint32_t> slotByFnIdx;
  std::map<uint32_t, std::string> stubSymByFnIdx;
  std::map<std::string, uint32_t> exportSymToSlot;
};

// Little-endian 64-bit prefix of `digestOrHash32(sig)` matching `VerifiedFunction.sig_hash[0..8]`.
uint64_t computeSignatureHashU64(const HirFunction &hf, std::string &hexOut);

// Collect all exported and `@system` boundary functions eligible for `PatchRedirectTable` slots.
PatchRedirectPlan buildPatchRedirectPlan(const HirProgram &prog,
                                         const AotEmitOptions &opts,
                                         const std::vector<bool> &emitFnMask,
                                         const std::vector<bool> &vmTierFnMask,
                                         bool isPartialEmit,
                                         const std::map<std::string, std::string> &fnSymById);

// Collect all function indices whose address escapes via `closure` or `fn_ref`.
std::set<uint32_t> computeEscapedFnIndices(const HirProgram &prog);

// Transitive fixed-point check identifying functions that never touch GC/heap/env/spans/exceptions.
// Enabled only under `release-patchable` and `release-lto` to allow full `SROA`/`Mem2Reg` promotion.
std::vector<bool> computePureScalarNoGcMask(const HirProgram &prog,
                                            const AotEmitOptions &opts,
                                            const std::vector<bool> &emitFnMask,
                                            const std::map<uint32_t, uint32_t> &patchSlotByFnIdx);

std::vector<bool> computeNoGcTriggerMask(const HirProgram &prog,
                                         const AotEmitOptions &opts,
                                         const std::vector<bool> &emitFnMask,
                                         const std::vector<bool> &fnNeedsEnvParam,
                                         const std::map<uint32_t, uint32_t> &patchSlotByFnIdx);

// Emit `int32_t tsfg_aot_profile_id(void)` (or `<staticPrefix>profile_id`) returning `0|1|2`.
void emitAotProfileIdFn(llvm::Module &llvmMod, AotProfile profile, bool isWin64,
                        const char *targetCpu, const char *targetFeatures,
                        bool isWasm32 = false, bool isMachO = false,
                        const std::string &staticPrefix = "");

// Emit 64B cache-aligned `tsfg_patch_redirect_table` (or `<staticPrefix>patch_table`),
// `tsfg_patch_redirect_descriptors` (or `<staticPrefix>redirect_descriptors`),
// C-ABI accessor/mutator exports, and rewrite boundary stubs to 1-load tail calls.
bool emitPatchRedirectTableAndStubs(llvm::Module &llvmMod, const PatchRedirectPlan &plan,
                                    bool isWin64, const char *targetCpu,
                                    const char *targetFeatures,
                                    std::string &errorOut, bool isWasm32 = false,
                                    bool wasmAtomics = false, bool isMachO = false,
                                    const std::string &staticPrefix = "");

// Mark non-exported, non-escaped internal helpers `InternalLinkage` under `release-lto`.
void internalizeForReleaseLto(const HirProgram &prog, const AotEmitOptions &opts,
                              bool hasMixedTier, bool isPartialEmit,
                              const std::set<uint32_t> &escapedFnIndices,
                              llvm::Module &llvmMod, LoopSimdPipelineReport &report);

// Run multi-round post-`SROA`/`Mem2Reg` LLVM module inlining using LLVM `InlineCost` + `InlineFunction`.
void runPostSroaModuleInliner(llvm::Module &llvmMod,
                              llvm::FunctionAnalysisManager &fam,
                              llvm::FunctionPassManager &preInlineFpm,
                              const AotEmitOptions &opts,
                              LoopSimdPipelineReport &report,
                              bool allowFastFuelIntrinsics = false);

// Delete dead `InternalLinkage` functions whose callers were completely inlined under `release-lto`.
void eliminateDeadInternalFns(llvm::Module &llvmMod, LoopSimdPipelineReport &report);

// Build `patchRedirectTable` JSON section for `aotMeta`.
llvm::json::Object buildPatchRedirectMetaJson(const PatchRedirectPlan &plan,
                                              const std::string &staticPrefix = "");

} // namespace tsfg::unified::aot
