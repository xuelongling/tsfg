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

using LexicalBindingId = uint64_t;
static constexpr LexicalBindingId kInvalidBindingId = 0;

struct LocalBindingInfo {
  LexicalBindingId bindingId = kInvalidBindingId;
  std::string type;
  bool isConst = false;
  bool isCaptured = false;
  // Set when bound as `const n = view.length` (optionally via checked convert).
  std::string lengthOfView;
  LexicalBindingId lengthOfViewBindingId = kInvalidBindingId;
  bool lengthNeedsI32Check = false;
  // Set when bound to a compile-time integer constant.
  bool hasConstInt = false;
  int64_t constIntVal = 0;
};

struct ElidedViewCtx {
  std::string viewVar;
  LexicalBindingId viewBindingId = kInvalidBindingId;
  std::string viewType;
  std::string elemType;
  std::string indexVar;
  LexicalBindingId indexBindingId = kInvalidBindingId;
  bool isWritable = false;
};

struct ConstBoundViewPlan {
  std::string viewVar;
  std::string viewType;
  LexicalBindingId viewBindingId = kInvalidBindingId;
};

struct UnitStrideLoopPlan {
  std::string indexVar;
  std::string indexType; // u32 | usize | i32
  bool hasInitConst = false;
  int64_t initConst = 0;
  bool initNonNegStatic = false; // true for u32/usize or compile-time initConst >= 0

  // True when loop bound is `view.length` (directly or via `const n = view.length`).
  bool boundIsViewLength = false;
  std::string boundViewVar;
  std::string boundViewType;
  LexicalBindingId boundViewBindingId = kInvalidBindingId;

  // True when loop bound is a compile-time constant `0 <= boundConst`.
  bool boundIsConst = false;
  int64_t boundConst = 0;

  // True when loop bound is a loop-invariant non-captured local/parameter of matching indexType.
  bool boundIsLocal = false;
  std::string boundLocalVar;
  LexicalBindingId boundLocalBindingId = kInvalidBindingId;

  std::vector<ConstBoundViewPlan> constBoundViews;
};

bool isLengthInvariantBorrowViewType(llvm::StringRef ty);
bool isVarAssignedOrCapturedInStmts(llvm::StringRef varName, const std::vector<HirStmt> &stmts);
bool isVarShadowedInStmts(llvm::StringRef varName, const std::vector<HirStmt> &stmts);
bool bodyWritesViewIndex(llvm::StringRef viewName, llvm::StringRef indexName,
                         const std::vector<HirStmt> &stmts);
bool tryExtractUnitStrideLoop(const HirStmt &s, const FnLowerer &fl, UnitStrideLoopPlan &out);

} // namespace tsfg::unified::aot
