// SPDX-License-Identifier: MIT
// Reusable `TsfgCoreIrContext` & Result Buffer Containers for `libtsfg_core_ir` C-ABI.
#pragma once

#include "tsfg_core_ir.h"
#include "unified-hir.h"
#include "mlir/IR/DialectRegistry.h"
#include "mlir/IR/MLIRContext.h"
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

struct TsfgCoreIrResult {
  std::vector<uint8_t> bytecode;
  std::vector<uint8_t> tmeta;
  std::vector<uint8_t> aotObj;
  std::vector<uint8_t> aotEntryObj;
  std::vector<uint8_t> aotMeta;
  std::vector<uint8_t> spirv;
  std::string errorUtf8;
};

struct TsfgCoreIrContext {
  // Periodic MLIRContext recycle cap prevents unbounded interned attribute growth
  // over 1,000+ compiles of distinct modules while preserving hot dialect reuse.
  static constexpr uint64_t kMaxMlirCompilesPerContext = 256;

  std::mutex mu;
  mlir::DialectRegistry dialectRegistry;
  std::unique_ptr<mlir::MLIRContext> mlirCtx;
  uint64_t mlirCompileCount = 0;

  TsfgCoreIrContext();
  ~TsfgCoreIrContext();

  mlir::MLIRContext &acquireMlirContextLocked();

  int32_t compileProgram(const tsfg::unified::HirProgram &prog,
                         const TsfgCoreIrCompileOptions &opts,
                         TsfgCoreIrResult &outRes);
};
