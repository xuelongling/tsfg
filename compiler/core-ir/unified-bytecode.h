// SPDX-License-Identifier: MIT
// Unified HIR -> Verified `TSFGR05B` v3 (and v2-compat) Binary Bytecode + `.tmeta` Metadata Emitter.
#pragma once

#include "unified-hir.h"
#include "unified-verify.h"
#include "llvm/Support/JSON.h"
#include <cstdint>
#include <string>
#include <vector>

namespace tsfg::unified {

struct CoroModuleInfo;
struct EcsV3ModuleInfo;
struct EcsV4AccumulateInfo;
struct ValueTypesModuleInfo;

struct BytecodeEmitOptions {
  uint32_t wireVersion = 3; // 3 = frozen TSFGR05B v3 (default), 2 = v2 compat
  uint64_t codeVersion = 1;
  bool useHotCalls = true; // emit call_hot (106) in v3 for hot-reloadable calls
  std::string moduleIdOverride;
  std::string abiHashOverride;
  std::string staticSchemaHashOverride;
  const CoroModuleInfo *coroInfo = nullptr;
  const EcsV3ModuleInfo *ecsV3Info = nullptr;
  const EcsV4AccumulateInfo *ecsV4AccInfo = nullptr;
  const ValueTypesModuleInfo *valueTypesInfo = nullptr;
};

struct BytecodeEmitResult {
  std::vector<uint8_t> bytes;
  llvm::json::Value tmetaJson = nullptr;
  uint32_t wireVersion = 3;
};

// Lower a verified `HirProgram` into canonical, CFG-verified `TSFGR05B` bytecode + `.tmeta` JSON.
bool emitUnifiedBytecode(const HirProgram &prog, const VerifiedEffects &effects,
                         const BytecodeEmitOptions &opts, BytecodeEmitResult &out,
                         std::string &errorOut);

} // namespace tsfg::unified
