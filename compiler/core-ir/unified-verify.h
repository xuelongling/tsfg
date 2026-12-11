// SPDX-License-Identifier: MIT
// Unified HIR Interprocedural Borrow/Escape/Effect Verifier and Real LLVM DataLayout ABI Engine.
#pragma once

#include "unified-hir.h"
#include "llvm/Support/JSON.h"
#include <map>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

struct VerifiedEffects {
  std::map<std::string, std::set<std::string>> transitiveEffectsByFn;
  std::map<std::string, bool> mutatesArrayStructByFn;
};

struct AbiFieldLayout {
  std::string name;
  std::string type;
  uint64_t offset = 0;
  uint64_t size = 0;
  uint64_t align = 1;
  bool readonly = false;
};

struct AbiPaddingRange {
  uint64_t start = 0;
  uint64_t end = 0;
};

struct AbiTypeLayout {
  std::string id;
  std::string name;
  std::string kind; // scalar | struct | value | component | enum | handle | span | read_span | string_view | fn_ptr | tagged_union
  uint64_t byteSize = 0;
  uint64_t align = 1;
  uint64_t stride = 0;
  uint64_t payloadOffset = 0;
  uint64_t payloadSize = 0;
  uint64_t payloadAlign = 1;
  std::string tagType;
  std::string underlyingType;
  std::string elementType;
  bool isAbi = false;
  std::vector<AbiFieldLayout> fields;
  std::vector<AbiPaddingRange> padding;
  std::string layoutHash;
};

struct AbiTargetReport {
  std::string target;
  std::string triple;
  std::string llvmDataLayout;
  uint32_t pointerBits = 64;
  std::vector<AbiTypeLayout> types;
  std::string abiHash;
};

// Verify interprocedural borrow/escape/stability, kernel/ECS effects, and @abi type safety.
// Returns false with diagnostics on any contract violation.
bool verifyUnifiedHir(const HirProgram &prog, VerifiedEffects &outEffects,
                      std::vector<HirDiagnostic> &diags);

// Compute genuine llvm::DataLayout-driven struct/value/component layouts for a target triple
// (`x86_64-pc-windows-msvc` or `x86_64-unknown-linux-gnu`).
bool computeHirAbiReport(const HirProgram &prog, llvm::StringRef triple,
                         AbiTargetReport &outReport, std::string &errorOut);

// Emit complete JSON report covering both `x86_64-pc-windows-msvc` and `x86_64-unknown-linux-gnu`.
bool emitHirAbiJson(const HirProgram &prog, llvm::StringRef primaryTriple,
                    llvm::json::Value &outJson, std::string &errorOut);

// Compute genuine llvm::DataLayout-driven layouts for a standalone R04 ABI spec request JSON
// (`{ "kind": "tsfg.abi-layout-request", "triple": "...", "types": [...] }`).
bool computeAbiSpecJson(const llvm::json::Object &req, llvm::json::Value &outJson,
                        std::string &errorOut);

// Query the real LLVM TargetMachine DataLayout string for the given x86_64 triple.
std::string getTargetDataLayoutString(llvm::StringRef triple);

} // namespace tsfg::unified
