// SPDX-License-Identifier: MIT
// Unified HIR -> Genuine MLIR (`tsfg` + `func`/`arith`/`cf`/`scf`/`llvm`)
// -> MLIR Canonicalize/CSE/Inline Passes -> `mlir::translateModuleToLLVMIR`
// -> `llvm::TargetMachine` Native x86-64 COFF `.obj` / ELF `.o` Emitter.
#pragma once

#include "unified-hir.h"
#include "unified-verify.h"
#include "llvm/Support/JSON.h"
#include <cstdint>
#include <string>
#include <vector>

namespace mlir {
class DialectRegistry;
class MLIRContext;
} // namespace mlir

namespace tsfg::unified {

enum class RuntimeAbi {
  TsfgRt, // Frozen M2 C-ABI `tsfg_rt_*` + `TsfgVal` + `TsfgAotShadowFrame` + `tsfg_rt_call_hot`
};

enum class AotEmitKind {
  Mlir,
  LlvmIr,
  Object,
};

struct AotEmitOptions {
  AotEmitKind emitKind = AotEmitKind::Object;
  RuntimeAbi runtimeAbi = RuntimeAbi::TsfgRt;
  std::string targetTriple = "x86_64-pc-windows-msvc";
  std::string targetIsa = "x86-64-v2"; // x86-64-v2 | avx2 (strict IEEE-754, zero FMA)
  int optLevel = 2; // 0 = -O0 debug, 2 = -O2 release
  bool useHotCalls = true;
  uint64_t codeIdBase = 1000;
  std::vector<std::string> emitOnlyFnIds; // Empty = emit full module; non-empty = pinned fn_id partial emit
};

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
