// SPDX-License-Identifier: MIT
// Unit-stride (+1) static loop bounds-check elision for length-invariant borrow views
// (`ReadSpan<T>`, `Span<T>`, `StorageReadBuffer<T>`, `StorageBuffer<T>`).
#pragma once

#include "unified-hir.h"
#include "mlir/IR/Value.h"
#include <cstdint>
#include <string>
#include <vector>

namespace tsfg::unified::aot {

struct LocalSlot;
struct FnLowerer;

struct LocalBindingInfo {
  std::string type;
  bool isConst = false;
  bool isCaptured = false;
  // Set when bound as `const n = view.length` (optionally via checked convert).
  std::string lengthOfView;
  bool lengthNeedsI32Check = false;
  // Set when bound to a compile-time integer constant.
  bool hasConstInt = false;
  int64_t constIntVal = 0;
};

struct ElidedViewCtx {
  std::string viewVar;
  std::string viewType;
  std::string elemType;
  std::string indexVar;
  mlir::Value start32;
  bool isWritable = false;
};

struct UnitStrideLoopPlan {
  std::string indexVar;
  std::string indexType; // u32 | usize | i32
  int64_t initConst = 0;

  // True when loop bound is `view.length` (directly or via `const n = view.length`).
  bool boundIsViewLength = false;
  std::string boundViewVar;
  std::string boundViewType;

  // True when loop bound is a compile-time constant `0 <= boundConst`.
  bool boundIsConst = false;
  int64_t boundConst = 0;
  std::vector<std::pair<std::string, std::string>> constBoundViews; // (varName, viewType)
};

bool isLengthInvariantBorrowViewType(llvm::StringRef ty);
bool isVarAssignedOrCapturedInStmts(llvm::StringRef varName, const std::vector<HirStmt> &stmts);
bool isVarShadowedInStmts(llvm::StringRef varName, const std::vector<HirStmt> &stmts);
bool bodyWritesViewIndex(llvm::StringRef viewName, llvm::StringRef indexName,
                         const std::vector<HirStmt> &stmts);
bool tryExtractUnitStrideLoop(const HirStmt &s, const FnLowerer &fl, UnitStrideLoopPlan &out);

} // namespace tsfg::unified::aot
