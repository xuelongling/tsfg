// SPDX-License-Identifier: MIT
// Native LLVM IR -> MC ObjectFile AOT Entry & Host-Shim Emitter (eliminates clang-cl C stubs).
#pragma once

#include "unified-hir.h"
#include <cstdint>
#include <string>
#include <vector>

namespace tsfg::unified::cabi {

enum class AotEntryKind {
  ExeMain,    // Standalone executable `main(argc, argv)` matching `generateTsfgRtExeHarnessC`
  HotHostDll, // Shared-host hot-patch `.dll`/`.so` forwarding shim (`TsfgHostApi`)
  SharedLib,  // Standalone shared library `.dll`/`.so` C-ABI harness (`tsfg_aot_create`, etc.)
};

struct AotEntryEmitOptions {
  AotEntryKind kind = AotEntryKind::ExeMain;
  std::string targetTriple = "x86_64-pc-windows-msvc";
  int optLevel = 2;
  std::string defaultEntry = "main";
  bool wasmPic = false;
  bool wasmAtomics = false;
  std::vector<std::string> emitOnlyFnIds;
  std::vector<uint8_t> companionBytecode;
};

// Ensure LLVM X86 TargetInfo/Target/TargetMC/AsmPrinter/AsmParser are initialized once safely.
void ensureLlvmX86TargetsInitialized();

// Ensure LLVM WebAssembly TargetInfo/Target/TargetMC/AsmPrinter/AsmParser are initialized once safely
// when built with `TSFG_HAS_LLVM_WASM_TARGET` (no-op on x86-only SDK builds).
void ensureLlvmWebAssemblyTargetsInitialized();

// Ensure LLVM AArch64 TargetInfo/Target/TargetMC/AsmPrinter/AsmParser are initialized once safely
// when built with `TSFG_HAS_LLVM_AARCH64_TARGET` (no-op on builds without AArch64 backend).
void ensureLlvmAArch64TargetsInitialized();

// Normalize CLI/C-ABI target names and triples (x86_64, wasm32, and all AArch64 Linux/macOS/Android/iOS
// targets) to canonical LLVM target triples while preserving explicit OS/API version suffixes.
std::string normalizeAotTargetTriple(llvm::StringRef raw);

// Emit native COFF `.obj` (Windows x64), ELF64 `.o` (Linux x86_64/AArch64, Android ARM64),
// Mach-O 64 `.o` (macOS/iOS ARM64), or Wasm32 `.o` entry/shim object bytes directly through
// LLVM IRBuilder + TargetMachine (zero C compiler subprocess or headers).
bool emitNativeAotEntryObj(const HirProgram &prog, const AotEntryEmitOptions &opts,
                           std::vector<uint8_t> &outObjBytes, std::string &errorOut);

// Internal helpers implemented in `aot-shim-emit.cpp` for HotHostDll and SharedLib modes.
bool emitNativeHotHostShimObj(const HirProgram &prog, const AotEntryEmitOptions &opts,
                              std::vector<uint8_t> &outObjBytes, std::string &errorOut);
bool emitNativeSharedLibShimObj(const HirProgram &prog, const AotEntryEmitOptions &opts,
                                std::vector<uint8_t> &outObjBytes, std::string &errorOut);

} // namespace tsfg::unified::cabi
