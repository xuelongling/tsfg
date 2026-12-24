// SPDX-License-Identifier: MIT
// Unit-stride (+1) static loop bounds-check elision for length-invariant borrow views
// (`ReadSpan<T>`, `Span<T>`, `ReadScratchSpan<T>`, `ScratchSpan<T>`, `StorageReadBuffer<T>`,
// `StorageBuffer<T>`) and non-resizing packed scalar arrays (`T[]`).
#pragma once

#include "unified-hir.h"
#include "mlir/IR/Value.h"
#include <cstdint>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified::aot {

struct LocalSlot;
struct FnLowerer;

using LexicalBindingId = uint64_t;
static constexpr LexicalBindingId kInvalidBindingId = 0;

enum class ElidedViewKind : uint8_t {
  Span = 0,
  ScratchSpan = 1,
  PackedArray = 2,
  StringView = 3,
};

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
  // Set when bound to a statically bounded non-negative integer interval `[intervalLo, intervalHi]`.
  bool hasInterval = false;
  int64_t intervalLo = 0;
  int64_t intervalHi = 0;
};

struct ElidedViewCtx {
  std::string viewVar;
  LexicalBindingId viewBindingId = kInvalidBindingId;
  std::string viewType;
  std::string elemType;
  std::string indexVar;
  LexicalBindingId indexBindingId = kInvalidBindingId;
  ElidedViewKind kind = ElidedViewKind::Span;
  int32_t kindCode = 0; // PackedArrayKind (1..11) or ScratchElemKind (0..13)
  int64_t maxConstOffset = 0;
  bool hasLinearAccess = true;
  int64_t staticReqLen = 0;
  std::string symBaseVar;
  int64_t symReqAdd = 0;
  std::set<const HirExpr *> provenIdxExprs;
  bool isWritable = false;
  bool isWrittenInBody = false;
  bool nonEscapingFpBuffer = false;
  int32_t existingNoAliasDomId = -1;
  int32_t existingNoAliasSlotSeq = -1;
  mlir::Value hoistedDataPtr;
};

struct ConstBoundViewPlan {
  std::string viewVar;
  std::string viewType;
  LexicalBindingId viewBindingId = kInvalidBindingId;
  ElidedViewKind kind = ElidedViewKind::Span;
  int64_t maxConstOffset = 0;
  bool hasLinearAccess = true;
  int64_t staticReqLen = 0;
  std::string symBaseVar;
  int64_t symReqAdd = 0;
  std::set<const HirExpr *> provenIdxExprs;
};

struct UnitStrideLoopPlan {
  std::string indexVar;
  std::string indexType; // u32 | usize | i32
  bool hasInitConst = false;
  int64_t initConst = 0;
  bool initNonNegStatic = false; // true for u32/usize or compile-time initConst >= 0
  bool pureNoCallNoResize = false;

  // True when loop bound is `view.length` (directly or via `const n = view.length`).
  bool boundIsViewLength = false;
  std::string boundViewVar;
  std::string boundViewType;
  LexicalBindingId boundViewBindingId = kInvalidBindingId;
  ElidedViewKind boundViewKind = ElidedViewKind::Span;
  int64_t primaryMaxConstOffset = 0;
  bool primaryHasLinearAccess = true;
  int64_t primaryStaticReqLen = 0;
  std::set<const HirExpr *> primaryProvenIdxExprs;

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
