// SPDX-License-Identifier: MIT
// Genuine `tsfg` Domain MLIR Dialect (`tsfg.fuel`, `tsfg.safepoint`,
// `tsfg.call_hot`, `tsfg.borrow_begin`, `tsfg.borrow_end`, `tsfg.parallel_for`,
// `tsfg.fn_addr`) and AOT value/trap ABI types.
#pragma once

#include "mlir/Dialect/ControlFlow/IR/ControlFlowOps.h"
#include "mlir/Dialect/Func/IR/FuncOps.h"
#include "mlir/Dialect/LLVMIR/LLVMDialect.h"
#include "mlir/IR/Builders.h"
#include "mlir/IR/Dialect.h"
#include "mlir/Transforms/InliningUtils.h"
#include <cstdint>
#include <string>

namespace tsfg::unified::aot {

class TsfgFuelOp
    : public mlir::Op<TsfgFuelOp, mlir::OpTrait::OneOperand, mlir::OpTrait::OneResult,
                      mlir::OpTrait::ZeroRegions> {
public:
  using Op::Op;
  MLIR_DEFINE_EXPLICIT_INTERNAL_INLINE_TYPE_ID(TsfgFuelOp)
  static llvm::StringRef getOperationName() { return "tsfg.fuel"; }
  static llvm::ArrayRef<llvm::StringRef> getAttributeNames() {
    static const llvm::StringRef kNames[] = {"cost", "event"};
    return kNames;
  }
  static void build(mlir::OpBuilder &, mlir::OperationState &state,
                    mlir::TypeRange results, mlir::ValueRange operands) {
    state.addTypes(results);
    state.addOperands(operands);
  }
  static TsfgFuelOp create(mlir::OpBuilder &b, mlir::Location loc,
                           mlir::TypeRange results, mlir::ValueRange operands) {
    mlir::OperationState st(loc, getOperationName());
    build(b, st, results, operands);
    return llvm::cast<TsfgFuelOp>(b.create(st));
  }
};

class TsfgSafepointOp
    : public mlir::Op<TsfgSafepointOp, mlir::OpTrait::OneOperand, mlir::OpTrait::ZeroResults,
                      mlir::OpTrait::ZeroRegions> {
public:
  using Op::Op;
  MLIR_DEFINE_EXPLICIT_INTERNAL_INLINE_TYPE_ID(TsfgSafepointOp)
  static llvm::StringRef getOperationName() { return "tsfg.safepoint"; }
  static llvm::ArrayRef<llvm::StringRef> getAttributeNames() {
    static const llvm::StringRef kNames[] = {"pc_offset"};
    return kNames;
  }
  static void build(mlir::OpBuilder &, mlir::OperationState &state,
                    mlir::TypeRange results, mlir::ValueRange operands) {
    state.addTypes(results);
    state.addOperands(operands);
  }
  static TsfgSafepointOp create(mlir::OpBuilder &b, mlir::Location loc,
                                mlir::TypeRange results, mlir::ValueRange operands) {
    mlir::OperationState st(loc, getOperationName());
    build(b, st, results, operands);
    return llvm::cast<TsfgSafepointOp>(b.create(st));
  }
};

class TsfgCallHotOp
    : public mlir::Op<TsfgCallHotOp, mlir::OpTrait::NOperands<5>::Impl, mlir::OpTrait::OneResult,
                      mlir::OpTrait::ZeroRegions> {
public:
  using Op::Op;
  MLIR_DEFINE_EXPLICIT_INTERNAL_INLINE_TYPE_ID(TsfgCallHotOp)
  static llvm::StringRef getOperationName() { return "tsfg.call_hot"; }
  static llvm::ArrayRef<llvm::StringRef> getAttributeNames() {
    static const llvm::StringRef kNames[] = {"fn_id", "target_sym"};
    return kNames;
  }
  static void build(mlir::OpBuilder &, mlir::OperationState &state,
                    mlir::TypeRange results, mlir::ValueRange operands) {
    state.addTypes(results);
    state.addOperands(operands);
  }
  static TsfgCallHotOp create(mlir::OpBuilder &b, mlir::Location loc,
                              mlir::TypeRange results, mlir::ValueRange operands) {
    mlir::OperationState st(loc, getOperationName());
    build(b, st, results, operands);
    return llvm::cast<TsfgCallHotOp>(b.create(st));
  }
};

class TsfgBorrowBeginOp
    : public mlir::Op<TsfgBorrowBeginOp, mlir::OpTrait::OneOperand, mlir::OpTrait::ZeroResults,
                      mlir::OpTrait::ZeroRegions> {
public:
  using Op::Op;
  MLIR_DEFINE_EXPLICIT_INTERNAL_INLINE_TYPE_ID(TsfgBorrowBeginOp)
  static llvm::StringRef getOperationName() { return "tsfg.borrow_begin"; }
  static llvm::ArrayRef<llvm::StringRef> getAttributeNames() {
    static const llvm::StringRef kNames[] = {"mutable"};
    return kNames;
  }
  static void build(mlir::OpBuilder &, mlir::OperationState &state,
                    mlir::TypeRange results, mlir::ValueRange operands) {
    state.addTypes(results);
    state.addOperands(operands);
  }
  static TsfgBorrowBeginOp create(mlir::OpBuilder &b, mlir::Location loc,
                                  mlir::TypeRange results, mlir::ValueRange operands) {
    mlir::OperationState st(loc, getOperationName());
    build(b, st, results, operands);
    return llvm::cast<TsfgBorrowBeginOp>(b.create(st));
  }
};

class TsfgBorrowEndOp
    : public mlir::Op<TsfgBorrowEndOp, mlir::OpTrait::OneOperand, mlir::OpTrait::ZeroResults,
                      mlir::OpTrait::ZeroRegions> {
public:
  using Op::Op;
  MLIR_DEFINE_EXPLICIT_INTERNAL_INLINE_TYPE_ID(TsfgBorrowEndOp)
  static llvm::StringRef getOperationName() { return "tsfg.borrow_end"; }
  static llvm::ArrayRef<llvm::StringRef> getAttributeNames() { return {}; }
  static void build(mlir::OpBuilder &, mlir::OperationState &state,
                    mlir::TypeRange results, mlir::ValueRange operands) {
    state.addTypes(results);
    state.addOperands(operands);
  }
  static TsfgBorrowEndOp create(mlir::OpBuilder &b, mlir::Location loc,
                                mlir::TypeRange results, mlir::ValueRange operands) {
    mlir::OperationState st(loc, getOperationName());
    build(b, st, results, operands);
    return llvm::cast<TsfgBorrowEndOp>(b.create(st));
  }
};

class TsfgParallelForOp
    : public mlir::Op<TsfgParallelForOp, mlir::OpTrait::OneOperand, mlir::OpTrait::ZeroResults,
                      mlir::OpTrait::ZeroRegions> {
public:
  using Op::Op;
  MLIR_DEFINE_EXPLICIT_INTERNAL_INLINE_TYPE_ID(TsfgParallelForOp)
  static llvm::StringRef getOperationName() { return "tsfg.parallel_for"; }
  static llvm::ArrayRef<llvm::StringRef> getAttributeNames() {
    static const llvm::StringRef kNames[] = {"system_name"};
    return kNames;
  }
  static void build(mlir::OpBuilder &, mlir::OperationState &state,
                    mlir::TypeRange results, mlir::ValueRange operands) {
    state.addTypes(results);
    state.addOperands(operands);
  }
  static TsfgParallelForOp create(mlir::OpBuilder &b, mlir::Location loc,
                                  mlir::TypeRange results, mlir::ValueRange operands) {
    mlir::OperationState st(loc, getOperationName());
    build(b, st, results, operands);
    return llvm::cast<TsfgParallelForOp>(b.create(st));
  }
};

class TsfgFnAddrOp
    : public mlir::Op<TsfgFnAddrOp, mlir::OpTrait::ZeroOperands, mlir::OpTrait::OneResult,
                      mlir::OpTrait::ZeroRegions> {
public:
  using Op::Op;
  MLIR_DEFINE_EXPLICIT_INTERNAL_INLINE_TYPE_ID(TsfgFnAddrOp)
  static llvm::StringRef getOperationName() { return "tsfg.fn_addr"; }
  static llvm::ArrayRef<llvm::StringRef> getAttributeNames() {
    static const llvm::StringRef kNames[] = {"target_sym"};
    return kNames;
  }
  static void build(mlir::OpBuilder &, mlir::OperationState &state,
                    mlir::TypeRange results, mlir::ValueRange operands) {
    state.addTypes(results);
    state.addOperands(operands);
  }
  static TsfgFnAddrOp create(mlir::OpBuilder &b, mlir::Location loc,
                             mlir::TypeRange results, mlir::ValueRange operands) {
    mlir::OperationState st(loc, getOperationName());
    build(b, st, results, operands);
    return llvm::cast<TsfgFnAddrOp>(b.create(st));
  }
};

struct TsfgDialectInlinerInterface : public mlir::DialectInlinerInterface {
  using mlir::DialectInlinerInterface::DialectInlinerInterface;
  bool isLegalToInline(mlir::Operation *, mlir::Region *, bool, mlir::IRMapping &) const final {
    return true;
  }
  bool isLegalToInline(mlir::Region *, mlir::Region *, bool, mlir::IRMapping &) const final {
    return true;
  }
};

struct TsfgFuncInlinerInterface : public mlir::DialectInlinerInterface {
  using mlir::DialectInlinerInterface::DialectInlinerInterface;
  bool isLegalToInline(mlir::Operation *call, mlir::Operation *callable, bool) const final {
    auto callOp = llvm::dyn_cast<mlir::func::CallOp>(call);
    auto funcOp = llvm::dyn_cast<mlir::func::FuncOp>(callable);
    if (!callOp || !funcOp) return false;
    if (callOp.getNoInline() || funcOp.getNoInline()) return false;
    if (funcOp->hasAttr("tsfg.no_inline_boundary") || callOp->hasAttr("tsfg.no_inline_boundary")) {
      return false;
    }
    // Defer non-entry calls targeting functions with entry `llvm.alloca`s to LLVM IR post-SROA/Mem2Reg
    // `runPostSroaModuleInliner` (`release-patchable` / `release-lto`), avoiding stack growth in loops.
    bool callInEntry = (call->getBlock() == &call->getParentRegion()->front());
    if (!callInEntry) {
      bool hasAlloca = false;
      funcOp.walk([&](mlir::LLVM::AllocaOp) { hasAlloca = true; });
      if (hasAlloca) return false;
    }
    return true;
  }
  bool isLegalToInline(mlir::Operation *, mlir::Region *, bool, mlir::IRMapping &) const final {
    return true;
  }
  bool isLegalToInline(mlir::Region *, mlir::Region *, bool, mlir::IRMapping &) const final {
    return true;
  }
  void handleTerminator(mlir::Operation *op, mlir::Block *newDest) const final {
    auto retOp = llvm::dyn_cast<mlir::func::ReturnOp>(op);
    if (!retOp) return;
    mlir::OpBuilder builder(op);
    mlir::cf::BranchOp::create(builder, op->getLoc(), newDest, retOp.getOperands());
    op->erase();
  }
  void handleTerminator(mlir::Operation *op, mlir::ValueRange valuesToRepl) const final {
    auto retOp = llvm::cast<mlir::func::ReturnOp>(op);
    for (const auto &it : llvm::enumerate(retOp.getOperands())) {
      valuesToRepl[it.index()].replaceAllUsesWith(it.value());
    }
  }
};

class TsfgUnifiedDialect : public mlir::Dialect {
public:
  MLIR_DEFINE_EXPLICIT_INTERNAL_INLINE_TYPE_ID(TsfgUnifiedDialect)
  static llvm::StringRef getDialectNamespace() { return "tsfg"; }
  explicit TsfgUnifiedDialect(mlir::MLIRContext *ctx)
      : Dialect(getDialectNamespace(), ctx, mlir::TypeID::get<TsfgUnifiedDialect>()) {
    addOperations<TsfgFuelOp, TsfgSafepointOp, TsfgCallHotOp, TsfgBorrowBeginOp, TsfgBorrowEndOp,
                  TsfgParallelForOp, TsfgFnAddrOp>();
    addInterfaces<TsfgDialectInlinerInterface>();
  }
};

// Exact `TsfgTrapCode` enum matching `include/tsfg_runtime.h` lines 36-54.
enum RtTrapCode : int32_t {
  RT_TRAP_NONE = 0,
  RT_TRAP_FUEL = 1,
  RT_TRAP_DEPTH = 2,
  RT_TRAP_DIVIDE_ZERO = 3,
  RT_TRAP_BOUNDS = 4,
  RT_TRAP_BORROW_CONFLICT = 5,
  RT_TRAP_SPAN_EXPIRED = 6,
  RT_TRAP_SPAN_READONLY = 7,
  RT_TRAP_SPAN_ESCAPE = 8,
  RT_TRAP_UNDEF_NUMERIC = 9,
  RT_TRAP_TDZ = 10,
  RT_TRAP_NARROW = 11,
  RT_TRAP_OOM = 12,
  RT_TRAP_INVALID_HANDLE = 13,
  RT_TRAP_REMAINDER_ZERO = 14,
  RT_TRAP_SHIFT_COUNT = 15,
  RT_TRAP_INVALID_UTF8 = 16,
};

// Unified ValTag enum matching `tsfg-bytecode.zig` & `m2-m5-frozen-contracts.md` §3.
enum ValTag : uint16_t {
  TAG_UNDEF = 0,
  TAG_NULL = 1,
  TAG_BOOL = 2,
  TAG_I32 = 3,
  TAG_F64 = 4,
  TAG_REF = 5,
  TAG_CLOSURE = 6,
  TAG_ARRAY = 7,
  TAG_SPAN = 8,
  TAG_STRING = 9,
  TAG_I64 = 10,
  TAG_U32 = 11,
  TAG_U64 = 12,
  TAG_F32 = 13,
  TAG_MAP = 14,
  TAG_SET = 15,
  TAG_SCRATCH_SPAN = 16,
  TAG_VEC2F = 17,
  TAG_VEC3F = 18,
  TAG_VEC4F = 19,
  TAG_QUATF = 20,
  TAG_MAT4F = 21,
  TAG_BYTE_READER = 22,
  TAG_BYTE_WRITER = 23,
};

struct BoxedVal {
  mlir::Value tag; // i16
  mlir::Value pay; // i64
};

struct LocalSlot {
  mlir::Value tagPtr; // ptr -> i16 (or inside frame_mem TsfgVal)
  mlir::Value payPtr; // ptr -> i64
  mlir::Value valPtr; // ptr -> %TsfgVal (in TsfgRt mode)
  std::string tsfgType;
};

} // namespace tsfg::unified::aot
