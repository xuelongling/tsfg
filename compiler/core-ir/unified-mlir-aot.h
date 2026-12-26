// SPDX-License-Identifier: MIT
// Unified HIR -> Genuine MLIR (`tsfg` + `func`/`arith`/`cf`/`scf`/`llvm`)
// -> MLIR Canonicalize/CSE/Inline Passes -> `mlir::translateModuleToLLVMIR`
// -> `llvm::TargetMachine` Native x86-64 COFF `.obj` / ELF `.o` Emitter.
#pragma once

#include "unified-hir.h"
#include "unified-verify.h"
#include "llvm/Support/JSON.h"
#include <cstdint>
#include <set>
#include <string>
#include <vector>

namespace mlir {
class DialectRegistry;
class MLIRContext;
} // namespace mlir

namespace tsfg::unified {

struct CoroModuleInfo;

enum class RuntimeAbi {
  TsfgRt, // Frozen M2 C-ABI `tsfg_rt_*` + `TsfgVal` + `TsfgAotShadowFrame` + `tsfg_rt_call_hot`
};

enum class AotEmitKind {
  Mlir,
  LlvmIr,
  Object,
};

enum class AotProfile : uint32_t {
  DevHotreload = 0,
  ReleasePatchable = 1,
  ReleaseLto = 2,
};

inline const char *aotProfileName(AotProfile profile) {
  switch (profile) {
  case AotProfile::DevHotreload:
    return "dev-hotreload";
  case AotProfile::ReleasePatchable:
    return "release-patchable";
  case AotProfile::ReleaseLto:
    return "release-lto";
  }
  return "dev-hotreload";
}

inline std::string sanitizeStaticModuleSlug(const std::string &raw) {
  std::string out;
  out.reserve(raw.size() + 2);
  bool hasAlnum = false;
  for (char c : raw) {
    if (c == '@') continue;
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
      out.push_back(c);
      hasAlnum = true;
    } else {
      out.push_back('_');
    }
  }
  if (out.empty() || !hasAlnum) return "module";
  if (out[0] >= '0' && out[0] <= '9') out.insert(out.begin(), 'm');
  return out;
}

struct AotEmitOptions {
  AotEmitKind emitKind = AotEmitKind::Object;
  RuntimeAbi runtimeAbi = RuntimeAbi::TsfgRt;
  AotProfile aotProfile = AotProfile::DevHotreload;
  std::string targetTriple = "x86_64-pc-windows-msvc";
  std::string targetIsa = "x86-64-v2"; // x86-64-v2 | avx2 (strict IEEE-754, zero FMA)
  int optLevel = 2; // 0 = -O0 debug, 2 = -O2 release
  bool useHotCalls = true;
  bool isHotHostModule = false; // Win64/host hot-dll module linked against frozen TsfgHostApi shim
  bool wasmPic = false;     // Emit wasm32 PIC relocatable object (`llvm::Reloc::PIC_`) for dylink.0 side modules
  bool wasmAtomics = false; // Enable wasm32 `+atomics` feature & atomic ordering on PatchRedirectTable
  uint64_t codeIdBase = 1000;
  std::string staticModuleSlug;          // Non-empty when TSFG_EMIT_STATIC_MODULE is set
  std::string staticModulePrefix;        // "tsfg_static_module_<slug>_" when staticModuleSlug is non-empty
  std::vector<uint8_t> companionBytecode; // Optional embedded companion .tbc for @interpreted static modules
  std::vector<std::string> emitOnlyFnIds; // Empty = emit full module; non-empty = pinned fn_id partial emit
  std::vector<std::string> vmTierPackagePrefixes; // Module-path prefixes for `"vm"` `.tpkg` dependencies
  std::set<std::string> vmTierConcreteFns;        // Optional `<prefix>:<fnName>` set from `"vm"` `.tmeta`
  const CoroModuleInfo *coroInfo = nullptr;
};

// Returns true iff function `idx` executes in VM tier under `vmTierPackagePrefixes` / `vmTierConcreteFns`
// (explicit `@interpreted`, nested closure inside VM-tier fn, or concrete non-generic fn of a `"vm"` package;
// non-`@interpreted` monomorphized generics follow Caller-Tier Monomorphization and execute in AOT).
bool isFunctionVmTier(const HirProgram &prog, uint32_t idx,
                      const std::vector<std::string> &vmTierPackagePrefixes,
                      const std::set<std::string> &vmTierConcreteFns);

bool programHasVmTierFunctions(const HirProgram &prog,
                               const std::vector<std::string> &vmTierPackagePrefixes,
                               const std::set<std::string> &vmTierConcreteFns);

struct AotEmitResult {
  std::string text;             // MLIR text or LLVM IR text
  std::vector<uint8_t> objBytes; // Native COFF .obj or ELF64 .o bytes
  llvm::json::Value metadata = nullptr;
};

bool emitUnifiedMlirOrAot(const HirProgram &prog, const VerifiedEffects &effects,
                          const AotEmitOptions &opts, AotEmitResult &out,
                          std::string &errorOut);

void registerUnifiedMlirDialects(mlir::DialectRegistry &registry);
void loadUnifiedMlirDialects(mlir::MLIRContext &ctx);
bool emitUnifiedMlirOrAotWithContext(const HirProgram &prog, const VerifiedEffects &effects,
                                     const AotEmitOptions &opts, mlir::MLIRContext &ctx,
                                     AotEmitResult &out, std::string &errorOut);

} // namespace tsfg::unified
