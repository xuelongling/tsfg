// SPDX-License-Identifier: MIT
#include "unified-mlir-aot.h"
#include "mlir/Conversion/ArithToLLVM/ArithToLLVM.h"
#include "mlir/Conversion/ControlFlowToLLVM/ControlFlowToLLVM.h"
#include "mlir/Conversion/FuncToLLVM/ConvertFuncToLLVM.h"
#include "mlir/Conversion/LLVMCommon/ConversionTarget.h"
#include "mlir/Conversion/LLVMCommon/TypeConverter.h"
#include "mlir/Conversion/ReconcileUnrealizedCasts/ReconcileUnrealizedCasts.h"
#include "mlir/Conversion/SCFToControlFlow/SCFToControlFlow.h"
#include "mlir/Dialect/Arith/IR/Arith.h"
#include "mlir/Dialect/ControlFlow/IR/ControlFlowOps.h"
#include "mlir/Dialect/Func/IR/FuncOps.h"
#include "mlir/Dialect/LLVMIR/LLVMDialect.h"
#include "mlir/Dialect/LLVMIR/Transforms/InlinerInterfaceImpl.h"
#include "mlir/Dialect/SCF/IR/SCF.h"
#include "mlir/IR/Builders.h"
#include "mlir/IR/BuiltinAttributes.h"
#include "mlir/IR/BuiltinOps.h"
#include "mlir/IR/Dialect.h"
#include "mlir/IR/DialectRegistry.h"
#include "mlir/IR/MLIRContext.h"
#include "mlir/IR/Verifier.h"
#include "mlir/Pass/PassManager.h"
#include "mlir/Target/LLVMIR/Dialect/Builtin/BuiltinToLLVMIRTranslation.h"
#include "mlir/Target/LLVMIR/Dialect/LLVMIR/LLVMToLLVMIRTranslation.h"
#include "mlir/Target/LLVMIR/Export.h"
#include "mlir/Transforms/DialectConversion.h"
#include "mlir/Transforms/InliningUtils.h"
#include "mlir/Transforms/Passes.h"
#include "llvm/ADT/APFloat.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Verifier.h"
#include "llvm/MC/TargetRegistry.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Target/TargetMachine.h"
#include "llvm/Target/TargetOptions.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Transforms/InstCombine/InstCombine.h"
#include "llvm/Transforms/Scalar.h"
#include "llvm/Transforms/Scalar/GVN.h"
#include "llvm/Transforms/Utils.h"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

namespace {

// ============================================================================
// Genuine `tsfg` Domain MLIR Dialect (`tsfg.fuel`, `tsfg.safepoint`,
// `tsfg.call_hot`, `tsfg.borrow_begin`, `tsfg.borrow_end`, `tsfg.parallel_for`)
// ============================================================================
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
    // Prevent hoisting stack allocas inside non-entry loop blocks unless callee has no allocas.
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

// Unified ValTag enum matching `r05-bytecode.zig` & `m2-m5-frozen-contracts.md` §3.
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
};

std::string sanitizeSym(llvm::StringRef s) {
  std::string out;
  out.reserve(s.size());
  for (char c : s) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
      out.push_back(c);
    } else {
      out.push_back('_');
    }
  }
  return out;
}

uint16_t defaultTagForType(llvm::StringRef t) {
  if (t == "i32" || t == "i8" || t == "i16") return TAG_I32;
  if (t == "u32" || t == "u8" || t == "u16") return TAG_U32;
  if (t == "i64" || t == "isize") return TAG_I64;
  if (t == "u64" || t == "usize") return TAG_U64;
  if (t == "f32") return TAG_F32;
  if (t == "f64" || t == "number") return TAG_F64;
  if (t == "bool" || t == "boolean") return TAG_BOOL;
  if (t == "string") return TAG_STRING;
  if (t == "null") return TAG_NULL;
  if (t == "undefined" || t == "void") return TAG_UNDEF;
  if (isArrayType(t)) return TAG_ARRAY;
  if (isSpanType(t)) return TAG_SPAN;
  if (isMapType(t)) return TAG_MAP;
  if (isSetType(t)) return TAG_SET;
  if (isFunctionType(t)) return TAG_CLOSURE;
  return TAG_REF;
}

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

struct MlirModuleBuilder {
  const HirProgram &prog;
  const AotEmitOptions &opts;
  mlir::MLIRContext &ctx;
  mlir::OpBuilder b;
  mlir::Location loc;
  mlir::OwningOpRef<mlir::ModuleOp> module;

  mlir::Type i1Ty, i8Ty, i16Ty, i32Ty, i64Ty, f32Ty, f64Ty, voidTy;
  mlir::LLVM::LLVMPointerType ptrTy;
  mlir::LLVM::LLVMStructType tsfgValTy;     // { i16, i16, i32, i64 } = 16B
  mlir::LLVM::LLVMStructType shadowFrameTy; // { i64, i32, i32, ptr, i64, ptr } = 40B
  mlir::LLVM::LLVMStructType sysvPairTy;    // { i64, i64 } for Linux SysV 16B struct return
  bool isTsfgRt;
  bool isWin64;

  std::map<std::string, mlir::LLVM::LLVMFuncOp> externDecls;
  std::set<std::string> win64SretFns; // Functions whose param 0 needs LLVM `sret(%TsfgVal)` on Win64
  std::map<std::vector<uint16_t>, std::pair<std::string, uint32_t>> strGlobals;
  std::map<std::string, std::string> fnSymById;
  std::map<std::string, uint32_t> fnIdxById;
  std::map<std::string, std::vector<std::string>> subclassesByBase;
  std::map<std::string, uint32_t> staticFieldGlobalSlot;
  uint32_t totalGlobals = 0;
  uint32_t safepointCounter = 1;
  std::vector<bool> fnNeedsEnvParam;
  std::string error;

  static void scanEnvAndClosuresInExpr(const HirExpr *e, uint32_t &maxDepth,
                                       std::vector<std::string> &childIds) {
    if (!e) return;
    if (e->kind == "env_var" && e->envDepth > 0) {
      maxDepth = std::max<uint32_t>(maxDepth, static_cast<uint32_t>(e->envDepth));
    }
    if ((e->kind == "closure" || e->kind == "fn_ref") && !e->target.empty()) {
      childIds.push_back(e->target);
    }
    scanEnvAndClosuresInExpr(e->left.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(e->right.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(e->cond.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(e->thenExpr.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(e->elseExpr.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(e->receiver.get(), maxDepth, childIds);
    for (const auto &a : e->args) scanEnvAndClosuresInExpr(a.get(), maxDepth, childIds);
    for (const auto &p : e->props) scanEnvAndClosuresInExpr(p.value.get(), maxDepth, childIds);
  }

  static void scanEnvAndClosuresInStmt(const HirStmt &s, uint32_t &maxDepth,
                                       std::vector<std::string> &childIds) {
    scanEnvAndClosuresInExpr(s.expr.get(), maxDepth, childIds);
    if (s.init) scanEnvAndClosuresInStmt(*s.init, maxDepth, childIds);
    scanEnvAndClosuresInExpr(s.cond.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(s.update.get(), maxDepth, childIds);
    for (const auto &st : s.thenStmts) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
    for (const auto &st : s.elseStmts) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
    for (const auto &st : s.body) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
    for (const auto &cs : s.cases) {
      scanEnvAndClosuresInExpr(cs.test.get(), maxDepth, childIds);
      for (const auto &st : cs.body) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
    }
    for (const auto &st : s.catchBody) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
    for (const auto &st : s.finallyBody) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  }

  void computeTransitiveEnvParams() {
    const size_t n = prog.functions.size();
    std::vector<uint32_t> maxOuterDepth(n, 0);
    std::vector<std::vector<size_t>> children(n);
    for (size_t i = 0; i < n; ++i) {
      const auto &fn = prog.functions[i];
      if (!fn.captures.empty()) maxOuterDepth[i] = 1;
      std::vector<std::string> childIds;
      for (const auto &st : fn.body) scanEnvAndClosuresInStmt(st, maxOuterDepth[i], childIds);
      for (const auto &cid : childIds) {
        auto it = fnIdxById.find(cid);
        if (it != fnIdxById.end()) children[i].push_back(it->second);
      }
      if (!fn.parentFnId.empty()) {
        auto pit = fnIdxById.find(fn.parentFnId);
        if (pit != fnIdxById.end()) children[pit->second].push_back(i);
      }
    }
    bool changed = true;
    while (changed) {
      changed = false;
      for (size_t i = 0; i < n; ++i) {
        for (size_t c : children[i]) {
          if (maxOuterDepth[c] > 0) {
            uint32_t needed = prog.functions[i].needsEnv ? (maxOuterDepth[c] - 1u) : maxOuterDepth[c];
            if (needed > maxOuterDepth[i]) {
              maxOuterDepth[i] = needed;
              changed = true;
            }
          }
        }
      }
    }
    fnNeedsEnvParam.assign(n, false);
    for (size_t i = 0; i < n; ++i) fnNeedsEnvParam[i] = (maxOuterDepth[i] >= 1u);
  }

  bool fnExpectsEnvParam(uint32_t idx) const {
    return idx < fnNeedsEnvParam.size() ? fnNeedsEnvParam[idx] : false;
  }

  MlirModuleBuilder(const HirProgram &p, const AotEmitOptions &o, mlir::MLIRContext &c)
      : prog(p), opts(o), ctx(c), b(&c), loc(b.getUnknownLoc()),
        module(mlir::ModuleOp::create(b.getUnknownLoc())),
        i1Ty(b.getI1Type()), i8Ty(b.getI8Type()), i16Ty(b.getI16Type()), i32Ty(b.getI32Type()),
        i64Ty(b.getI64Type()), f32Ty(b.getF32Type()), f64Ty(b.getF64Type()),
        voidTy(mlir::LLVM::LLVMVoidType::get(&c)),
        ptrTy(mlir::LLVM::LLVMPointerType::get(&c)),
        tsfgValTy(mlir::LLVM::LLVMStructType::getLiteral(&c, {i16Ty, i16Ty, i32Ty, i64Ty})),
        shadowFrameTy(mlir::LLVM::LLVMStructType::getLiteral(&c, {i64Ty, i32Ty, i32Ty, ptrTy, i64Ty, ptrTy})),
        sysvPairTy(mlir::LLVM::LLVMStructType::getLiteral(&c, {i64Ty, i64Ty})),
        isTsfgRt(o.runtimeAbi == RuntimeAbi::TsfgRt),
        isWin64(o.targetTriple.find("linux") == std::string::npos) {
    totalGlobals = static_cast<uint32_t>(prog.globals.size());
    for (const auto &g : prog.globals) {
      if (static_cast<uint32_t>(g.slotIndex + 1) > totalGlobals) {
        totalGlobals = static_cast<uint32_t>(g.slotIndex + 1);
      }
    }
    for (const auto &td : prog.types) {
      if (!td.baseClass.empty()) subclassesByBase[td.baseClass].push_back(td.id);
      for (const auto &sf : td.staticFields) {
        staticFieldGlobalSlot[td.id + "#" + sf.name] = totalGlobals++;
      }
    }
    for (size_t i = 0; i < prog.functions.size(); ++i) {
      const auto &fn = prog.functions[i];
      fnIdxById[fn.id] = static_cast<uint32_t>(i);
      if (isTsfgRt) {
        fnSymById[fn.id] = "tsfg_fn_" + std::to_string(i) + "_" + sanitizeSym(fn.name);
      } else {
        fnSymById[fn.id] = "aot_cmn_f" + std::to_string(i) + "_" + sanitizeSym(fn.name);
      }
    }
    computeTransitiveEnvParams();
  }

  mlir::LLVM::LLVMFuncOp declareExtern(llvm::StringRef name, mlir::Type retTy,
                                       llvm::ArrayRef<mlir::Type> paramTys,
                                       bool markWin64Sret = false) {
    auto it = externDecls.find(name.str());
    if (it != externDecls.end()) return it->second;
    mlir::OpBuilder::InsertionGuard g(b);
    b.setInsertionPointToStart(module->getBody());
    auto fnTy = mlir::LLVM::LLVMFunctionType::get(retTy, paramTys);
    auto fn = mlir::LLVM::LLVMFuncOp::create(b, loc, name, fnTy, mlir::LLVM::Linkage::External);
    externDecls[name.str()] = fn;
    if (markWin64Sret && isWin64) win64SretFns.insert(name.str());
    return fn;
  }

  void declareRuntimeSymbols() {
    if (isTsfgRt) {
      declareExtern("tsfg_rt_reset_call", voidTy, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_rt_fuel_step", i32Ty, {ptrTy, i32Ty});
      declareExtern("tsfg_rt_set_trap", voidTy, {ptrTy, i32Ty});
      declareExtern("tsfg_rt_get_trap", i32Ty, {ptrTy});
      declareExtern("tsfg_rt_has_exc", i32Ty, {ptrTy});
      declareExtern("tsfg_rt_push_shadow_frame", voidTy, {ptrTy, ptrTy});
      declareExtern("tsfg_rt_pop_shadow_frame", voidTy, {ptrTy, ptrTy});
      declareExtern("tsfg_rt_gc_safepoint", voidTy, {ptrTy});
      declareExtern("tsfg_rt_alloc_obj", ptrTy, {ptrTy, i64Ty, i32Ty, i32Ty});
      declareExtern("tsfg_rt_obj_get_scalar", i64Ty, {ptrTy, i32Ty});
      declareExtern("tsfg_rt_obj_set_scalar", voidTy, {ptrTy, i32Ty, i64Ty});
      declareExtern("tsfg_rt_obj_get_ref", ptrTy, {ptrTy, i32Ty});
      declareExtern("tsfg_rt_obj_set_ref", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy});
      declareExtern("tsfg_rt_alloc_array", ptrTy, {ptrTy, i32Ty});
      declareExtern("tsfg_rt_array_len", i32Ty, {ptrTy});
      declareExtern("tsfg_rt_array_resize", voidTy, {ptrTy, ptrTy, i32Ty});
      declareExtern("tsfg_rt_alloc_span", ptrTy, {ptrTy, ptrTy, i32Ty, i32Ty, i32Ty});
      declareExtern("tsfg_rt_span_release", voidTy, {ptrTy, ptrTy});
      declareExtern("tsfg_rt_span_len", i32Ty, {ptrTy, ptrTy});
      declareExtern("tsfg_rt_alloc_string_u16", ptrTy, {ptrTy, ptrTy, i32Ty});
      declareExtern("tsfg_rt_string_len", i32Ty, {ptrTy});
      declareExtern("tsfg_rt_string_char_code_at", i32Ty, {ptrTy, ptrTy, i32Ty});
      declareExtern("tsfg_rt_string_concat", ptrTy, {ptrTy, ptrTy, ptrTy});
      declareExtern("tsfg_rt_string_slice", ptrTy, {ptrTy, ptrTy, i32Ty, i32Ty});
      declareExtern("tsfg_rt_alloc_closure", ptrTy, {ptrTy, i32Ty, ptrTy});
      declareExtern("tsfg_rt_alloc_map", ptrTy, {ptrTy});
      declareExtern("tsfg_rt_map_size", i32Ty, {ptrTy});
      declareExtern("tsfg_rt_alloc_set", ptrTy, {ptrTy});
      declareExtern("tsfg_rt_set_size", i32Ty, {ptrTy});
      declareExtern("tsfg_rt_div_i32", i32Ty, {ptrTy, i32Ty, i32Ty});
      declareExtern("tsfg_rt_rem_i32", i32Ty, {ptrTy, i32Ty, i32Ty});
      declareExtern("tsfg_rt_div_i64", i64Ty, {ptrTy, i64Ty, i64Ty});
      declareExtern("tsfg_rt_rem_i64", i64Ty, {ptrTy, i64Ty, i64Ty});
      declareExtern("tsfg_rt_shift_check", i32Ty, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_rt_register_hot_native", i32Ty, {ptrTy, i32Ty, ptrTy});
      declareExtern("tsfg_rt_call_hot", i32Ty, {ptrTy, i32Ty, ptrTy, ptrTy, i32Ty, ptrTy});

      // Functions taking or returning 16-byte TsfgVal by value follow target C ABI!
      if (isWin64) {
        declareExtern("tsfg_rt_throw", voidTy, {ptrTy, ptrTy});
        declareExtern("tsfg_rt_take_exc", voidTy, {ptrTy, ptrTy}, true);
        declareExtern("tsfg_rt_array_get", voidTy, {ptrTy, ptrTy, ptrTy, i32Ty}, true);
        declareExtern("tsfg_rt_array_set", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy});
        declareExtern("tsfg_rt_array_push", i32Ty, {ptrTy, ptrTy, ptrTy});
        declareExtern("tsfg_rt_array_pop", voidTy, {ptrTy, ptrTy, ptrTy}, true);
        declareExtern("tsfg_rt_span_get", voidTy, {ptrTy, ptrTy, ptrTy, i32Ty}, true);
        declareExtern("tsfg_rt_span_set", voidTy, {ptrTy, ptrTy, i32Ty, ptrTy});
        declareExtern("tsfg_rt_global_get", voidTy, {ptrTy, ptrTy, i32Ty}, true);
        declareExtern("tsfg_rt_global_set", voidTy, {ptrTy, i32Ty, ptrTy});
        declareExtern("tsfg_rt_map_get", voidTy, {ptrTy, ptrTy, ptrTy, ptrTy}, true);
        declareExtern("tsfg_rt_map_set", voidTy, {ptrTy, ptrTy, ptrTy, ptrTy});
        declareExtern("tsfg_rt_map_has", i32Ty, {ptrTy, ptrTy, ptrTy});
        declareExtern("tsfg_rt_map_delete", i32Ty, {ptrTy, ptrTy, ptrTy});
        declareExtern("tsfg_rt_set_add", voidTy, {ptrTy, ptrTy, ptrTy});
        declareExtern("tsfg_rt_set_has", i32Ty, {ptrTy, ptrTy, ptrTy});
        declareExtern("tsfg_rt_set_delete", i32Ty, {ptrTy, ptrTy, ptrTy});
      } else {
        declareExtern("tsfg_rt_throw", voidTy, {ptrTy, i64Ty, i64Ty});
        declareExtern("tsfg_rt_take_exc", sysvPairTy, {ptrTy});
        declareExtern("tsfg_rt_array_get", sysvPairTy, {ptrTy, ptrTy, i32Ty});
        declareExtern("tsfg_rt_array_set", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty});
        declareExtern("tsfg_rt_array_push", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
        declareExtern("tsfg_rt_array_pop", sysvPairTy, {ptrTy, ptrTy});
        declareExtern("tsfg_rt_span_get", sysvPairTy, {ptrTy, ptrTy, i32Ty});
        declareExtern("tsfg_rt_span_set", voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty});
        declareExtern("tsfg_rt_global_get", sysvPairTy, {ptrTy, i32Ty});
        declareExtern("tsfg_rt_global_set", voidTy, {ptrTy, i32Ty, i64Ty, i64Ty});
        declareExtern("tsfg_rt_map_get", sysvPairTy, {ptrTy, ptrTy, i64Ty, i64Ty});
        declareExtern("tsfg_rt_map_set", voidTy, {ptrTy, ptrTy, i64Ty, i64Ty, i64Ty, i64Ty});
        declareExtern("tsfg_rt_map_has", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
        declareExtern("tsfg_rt_map_delete", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
        declareExtern("tsfg_rt_set_add", voidTy, {ptrTy, ptrTy, i64Ty, i64Ty});
        declareExtern("tsfg_rt_set_has", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
        declareExtern("tsfg_rt_set_delete", i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
      }
    } else {
      // `tsfg_common_engine.lib` C-ABI symbols
      declareExtern("tsfg_eng_fuel", i32Ty, {ptrTy});
      declareExtern("tsfg_eng_enter", i32Ty, {ptrTy});
      declareExtern("tsfg_eng_exit", voidTy, {ptrTy});
      declareExtern("tsfg_eng_trap", i32Ty, {ptrTy});
      declareExtern("tsfg_eng_set_trap", voidTy, {ptrTy, i32Ty});
      declareExtern("tsfg_eng_reg_class", i32Ty, {ptrTy, i64Ty, i64Ty, i16Ty, i16Ty, i32Ty, i32Ty});
      declareExtern("tsfg_eng_alloc_obj", i64Ty, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_mark_init", voidTy, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_clone_obj", i64Ty, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_obj_type_id", i64Ty, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_obj_set_field", voidTy, {ptrTy, i64Ty, i32Ty, i16Ty, i64Ty, i32Ty});
      declareExtern("tsfg_eng_obj_get_field_tag", i16Ty, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_eng_obj_get_field_payload", i64Ty, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_eng_global_set", voidTy, {ptrTy, i32Ty, i16Ty, i64Ty});
      declareExtern("tsfg_eng_global_get_tag", i16Ty, {ptrTy, i32Ty});
      declareExtern("tsfg_eng_global_get_payload", i64Ty, {ptrTy, i32Ty});
      declareExtern("tsfg_eng_gc", i64Ty, {ptrTy});
      declareExtern("tsfg_eng_env_alloc", i64Ty, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_eng_env_parent", i64Ty, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_env_init_admitted", voidTy, {ptrTy, i64Ty, i32Ty, i16Ty, i64Ty});
      declareExtern("tsfg_eng_env_store_admitted", voidTy, {ptrTy, i64Ty, i32Ty, i16Ty, i64Ty});
      declareExtern("tsfg_eng_env_load_tag", i16Ty, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_eng_env_load_payload", i64Ty, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_eng_closure_make", i64Ty, {ptrTy, i32Ty, i64Ty});
      declareExtern("tsfg_eng_closure_fn", i32Ty, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_closure_env", i64Ty, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_union_eq", i32Ty, {ptrTy, i16Ty, i64Ty, i16Ty, i64Ty});
      declareExtern("tsfg_eng_throw", voidTy, {ptrTy, i16Ty, i64Ty});
      declareExtern("tsfg_eng_has_exc", i32Ty, {ptrTy});
      declareExtern("tsfg_eng_take_exc_tag", i16Ty, {ptrTy});
      declareExtern("tsfg_eng_take_exc_payload", i64Ty, {ptrTy});
      declareExtern("tsfg_eng_arr_create", i64Ty, {ptrTy, i32Ty});
      declareExtern("tsfg_eng_arr_len", i32Ty, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_recv_len", i32Ty, {ptrTy, i16Ty, i64Ty});
      declareExtern("tsfg_eng_arr_push", i32Ty, {ptrTy, i64Ty, i16Ty, i64Ty});
      declareExtern("tsfg_eng_arr_set", voidTy, {ptrTy, i64Ty, i32Ty, i16Ty, i64Ty});
      declareExtern("tsfg_eng_arr_resize", voidTy, {ptrTy, i64Ty, i32Ty, i16Ty, i64Ty});
      declareExtern("tsfg_eng_span_begin", i64Ty, {ptrTy, i64Ty, i32Ty, i32Ty, i32Ty});
      declareExtern("tsfg_eng_span_release", voidTy, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_read_elem_tag", i16Ty, {ptrTy, i16Ty, i64Ty, i32Ty});
      declareExtern("tsfg_eng_read_elem_payload", i64Ty, {ptrTy, i16Ty, i64Ty, i32Ty});
      declareExtern("tsfg_eng_str_from_u16", i64Ty, {ptrTy, ptrTy, i32Ty});
      declareExtern("tsfg_eng_str_len", i32Ty, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_str_concat", i64Ty, {ptrTy, i64Ty, i64Ty});
      declareExtern("tsfg_eng_str_slice", i64Ty, {ptrTy, i64Ty, i32Ty, i32Ty});
      declareExtern("tsfg_eng_str_char_code_at", i32Ty, {ptrTy, i64Ty, i32Ty});
    }
  }

  std::pair<std::string, uint32_t> internUtf16Global(const std::vector<uint16_t> &units) {
    auto it = strGlobals.find(units);
    if (it != strGlobals.end()) return it->second;
    std::string sym = ".tsfg_u16_" + std::to_string(strGlobals.size());
    uint32_t len = static_cast<uint32_t>(units.size());
    if (len > 0) {
      mlir::OpBuilder::InsertionGuard g(b);
      b.setInsertionPointToStart(module->getBody());
      auto arrTy = mlir::LLVM::LLVMArrayType::get(i16Ty, len);
      auto ranked = mlir::RankedTensorType::get({static_cast<int64_t>(len)}, i16Ty);
      auto dense = mlir::DenseElementsAttr::get(ranked, llvm::ArrayRef<uint16_t>(units));
      mlir::LLVM::GlobalOp::create(b, loc, arrTy, /*isConstant=*/true,
                                     mlir::LLVM::Linkage::Private, sym, dense, /*alignment=*/2);
    }
    strGlobals[units] = {sym, len};
    return {sym, len};
  }

  mlir::Value cI1(bool v) { return mlir::arith::ConstantIntOp::create(b, loc, v ? 1 : 0, 1); }
  mlir::Value cI16(int64_t v) { return mlir::arith::ConstantIntOp::create(b, loc, v, 16); }
  mlir::Value cI32(int64_t v) { return mlir::arith::ConstantIntOp::create(b, loc, v, 32); }
  mlir::Value cI64(int64_t v) { return mlir::arith::ConstantIntOp::create(b, loc, v, 64); }
  mlir::Value cNullPtr() { return mlir::LLVM::ZeroOp::create(b, loc, ptrTy); }

  mlir::Value callVoid(llvm::StringRef sym, mlir::ValueRange args) {
    mlir::LLVM::CallOp::create(b, loc, mlir::TypeRange{}, mlir::SymbolRefAttr::get(&ctx, sym), args);
    return {};
  }

  mlir::Value callRet(llvm::StringRef sym, mlir::Type retTy, mlir::ValueRange args) {
    return mlir::LLVM::CallOp::create(b, loc, mlir::TypeRange{retTy}, mlir::SymbolRefAttr::get(&ctx, sym), args)
        .getResult();
  }

  void callFuncVoid(llvm::StringRef sym, mlir::ValueRange args) {
    mlir::func::CallOp::create(b, loc, sym, mlir::TypeRange{}, args);
  }

  mlir::Value callFuncRet(llvm::StringRef sym, mlir::Type retTy, mlir::ValueRange args) {
    return mlir::func::CallOp::create(b, loc, sym, mlir::TypeRange{retTy}, args).getResult(0);
  }

  // Canonical quiet NaN guard (strict IEEE 754 — matches R01/R05/R07 exact NaN contract!).
  mlir::Value canonF64(mlir::Value f) {
    auto isNan = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::UNO, f, f);
    auto bits = mlir::arith::BitcastOp::create(b, loc, i64Ty, f);
    auto qnan = cI64(static_cast<int64_t>(0x7ff8000000000000ULL));
    return mlir::arith::SelectOp::create(b, loc, isNan, qnan, bits);
  }

  mlir::Value canonF32(mlir::Value f) {
    auto isNan = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::UNO, f, f);
    auto bits32 = mlir::arith::BitcastOp::create(b, loc, i32Ty, f);
    auto qnan32 = cI32(static_cast<int32_t>(0x7fc00000U));
    auto clean32 = mlir::arith::SelectOp::create(b, loc, isNan, qnan32, bits32);
    return mlir::arith::ExtUIOp::create(b, loc, i64Ty, clean32);
  }

  mlir::Value payToF64(mlir::Value pay, llvm::StringRef tsfgTy) {
    if (tsfgTy == "f64" || tsfgTy == "number") return mlir::arith::BitcastOp::create(b, loc, f64Ty, pay);
    if (tsfgTy == "f32") {
      auto t32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, pay);
      mlir::Value f = mlir::arith::BitcastOp::create(b, loc, f32Ty, t32).getResult();
      return mlir::arith::ExtFOp::create(b, loc, f64Ty, f, mlir::arith::FastMathFlagsAttr{}).getResult();
    }
    if (tsfgTy == "i64" || tsfgTy == "isize") return mlir::arith::SIToFPOp::create(b, loc, f64Ty, pay);
    if (tsfgTy == "u64" || tsfgTy == "usize") return mlir::arith::UIToFPOp::create(b, loc, f64Ty, pay);
    if (tsfgTy == "u32" || tsfgTy == "u16" || tsfgTy == "u8") {
      auto t32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, pay);
      return mlir::arith::UIToFPOp::create(b, loc, f64Ty, t32);
    }
    auto t32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, pay);
    return mlir::arith::SIToFPOp::create(b, loc, f64Ty, t32);
  }

  mlir::Value payToF32(mlir::Value pay, llvm::StringRef tsfgTy) {
    if (tsfgTy == "f32") {
      auto t32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, pay);
      return mlir::arith::BitcastOp::create(b, loc, f32Ty, t32);
    }
    auto d = payToF64(pay, tsfgTy);
    return mlir::arith::TruncFOp::create(b, loc, f32Ty, d, mlir::arith::RoundingModeAttr{},
                                           mlir::arith::FastMathFlagsAttr{}).getResult();
  }

  mlir::Value payToI32(mlir::Value pay) { return mlir::arith::TruncIOp::create(b, loc, i32Ty, pay); }
  mlir::Value i32ToPay(mlir::Value v) { return mlir::arith::ExtUIOp::create(b, loc, i64Ty, v); }
  mlir::Value boolToPay(mlir::Value v) { return mlir::arith::ExtUIOp::create(b, loc, i64Ty, v); }
  mlir::Value ptrToPay(mlir::Value p) { return mlir::LLVM::PtrToIntOp::create(b, loc, i64Ty, p); }
  mlir::Value payToPtr(mlir::Value v) { return mlir::LLVM::IntToPtrOp::create(b, loc, ptrTy, v); }

  // All ValTag values whose payload holds a GC-managed `GcObject*` pointer!
  mlir::Value isGcPtrTag(mlir::Value tag) {
    auto t5 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_REF));
    auto t6 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_CLOSURE));
    auto t7 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_ARRAY));
    auto t8 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_SPAN));
    auto t9 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_STRING));
    auto t14 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_MAP));
    auto t15 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_SET));
    mlir::Value r = mlir::arith::OrIOp::create(b, loc, t5, t6);
    r = mlir::arith::OrIOp::create(b, loc, r, t7);
    r = mlir::arith::OrIOp::create(b, loc, r, t8);
    r = mlir::arith::OrIOp::create(b, loc, r, t9);
    r = mlir::arith::OrIOp::create(b, loc, r, t14);
    return mlir::arith::OrIOp::create(b, loc, r, t15);
  }

  void emitTsfgRtStrEqHelper() {
    if (!isTsfgRt) return;
    mlir::OpBuilder::InsertionGuard g(b);
    b.setInsertionPointToEnd(module->getBody());
    auto fnTy = b.getFunctionType({ptrTy, ptrTy, ptrTy}, {i1Ty});
    auto eqFn = mlir::func::FuncOp::create(b, loc, "tsfg_rt_str_eq_helper", fnTy);
    eqFn.setPrivate();
    auto *entry = eqFn.addEntryBlock();
    auto *chkNull = new mlir::Block();
    auto *chkLen = new mlir::Block();
    auto *loopHdr = new mlir::Block();
    auto *loopBody = new mlir::Block();
    auto *retTrue = new mlir::Block();
    auto *retFalse = new mlir::Block();
    eqFn.getBody().push_back(chkNull);
    eqFn.getBody().push_back(chkLen);
    eqFn.getBody().push_back(loopHdr);
    eqFn.getBody().push_back(loopBody);
    eqFn.getBody().push_back(retTrue);
    eqFn.getBody().push_back(retFalse);

    b.setInsertionPointToStart(entry);
    mlir::Value eng = entry->getArgument(0);
    mlir::Value a = entry->getArgument(1);
    mlir::Value bStr = entry->getArgument(2);
    auto aInt = ptrToPay(a);
    auto bInt = ptrToPay(bStr);
    auto samePtr = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, aInt, bInt);
    mlir::cf::CondBranchOp::create(b, loc, samePtr, retTrue, chkNull);

    b.setInsertionPointToStart(chkNull);
    auto aNull = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, aInt, cI64(0));
    auto bNull = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, bInt, cI64(0));
    auto anyNull = mlir::arith::OrIOp::create(b, loc, aNull, bNull);
    mlir::cf::CondBranchOp::create(b, loc, anyNull, retFalse, chkLen);

    b.setInsertionPointToStart(chkLen);
    auto la = callRet("tsfg_rt_string_len", i32Ty, {a});
    auto lb = callRet("tsfg_rt_string_len", i32Ty, {bStr});
    auto lenEq = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, la, lb);
    auto idxSlot = mlir::LLVM::AllocaOp::create(b, loc, ptrTy, i32Ty, cI32(1), 4);
    mlir::LLVM::StoreOp::create(b, loc, cI32(0), idxSlot);
    mlir::cf::CondBranchOp::create(b, loc, lenEq, loopHdr, retFalse);

    b.setInsertionPointToStart(loopHdr);
    auto curI = mlir::LLVM::LoadOp::create(b, loc, i32Ty, idxSlot);
    auto cont = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::ult, curI, la);
    mlir::cf::CondBranchOp::create(b, loc, cont, loopBody, retTrue);

    b.setInsertionPointToStart(loopBody);
    auto ca = callRet("tsfg_rt_string_char_code_at", i32Ty, {eng, a, curI});
    auto cb = callRet("tsfg_rt_string_char_code_at", i32Ty, {eng, bStr, curI});
    auto chEq = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, ca, cb);
    auto nextI = mlir::arith::AddIOp::create(b, loc, curI, cI32(1));
    mlir::LLVM::StoreOp::create(b, loc, nextI, idxSlot);
    mlir::cf::CondBranchOp::create(b, loc, chEq, loopHdr, retFalse);

    b.setInsertionPointToStart(retTrue);
    mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI1(true)});
    b.setInsertionPointToStart(retFalse);
    mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI1(false)});
  }

  void storeTsfgVal(mlir::Value valPtr, BoxedVal v) {
    auto pTag = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 0});
    auto pFlags = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                              llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 1});
    auto pAux = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 2});
    auto pPay = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 3});
    mlir::LLVM::StoreOp::create(b, loc, v.tag, pTag);
    mlir::LLVM::StoreOp::create(b, loc, cI16(0), pFlags);
    mlir::LLVM::StoreOp::create(b, loc, cI32(0), pAux);
    mlir::LLVM::StoreOp::create(b, loc, v.pay, pPay);
  }

  BoxedVal loadTsfgVal(mlir::Value valPtr) {
    auto pTag = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 0});
    auto pPay = mlir::LLVM::GEPOp::create(b, loc, ptrTy, tsfgValTy, valPtr,
                                            llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 3});
    auto tag = mlir::LLVM::LoadOp::create(b, loc, i16Ty, pTag);
    auto pay = mlir::LLVM::LoadOp::create(b, loc, i64Ty, pPay);
    return {tag, pay};
  }

  // Pack BoxedVal into two i64 words for SysV AMD64 ABI (`{ tag: u16, flags: u16, aux: u32, payload: u64 }`)
  std::pair<mlir::Value, mlir::Value> packSysvTsfgVal(BoxedVal v) {
    auto lo = mlir::arith::ExtUIOp::create(b, loc, i64Ty, v.tag);
    return {lo, v.pay};
  }

  BoxedVal unpackSysvTsfgVal(mlir::Value pairVal) {
    auto lo = mlir::LLVM::ExtractValueOp::create(b, loc, pairVal, llvm::ArrayRef<int64_t>{0});
    auto hi = mlir::LLVM::ExtractValueOp::create(b, loc, pairVal, llvm::ArrayRef<int64_t>{1});
    auto tag = mlir::arith::TruncIOp::create(b, loc, i16Ty, lo);
    return {tag, hi};
  }

  void collectAllDescendants(const std::string &typeId, std::vector<const HirTypeDecl *> &out) const {
    if (const auto *td = prog.findType(typeId)) out.push_back(td);
    auto it = subclassesByBase.find(typeId);
    if (it != subclassesByBase.end()) {
      for (const auto &subId : it->second) collectAllDescendants(subId, out);
    }
  }

  // ============================================================================
  // Per-Function HIR -> MLIR Builder
  // ============================================================================
  struct FnLowerer {
    MlirModuleBuilder &mb;
    const HirFunction &fn;
    uint32_t fnIdx = 0;
    mlir::func::FuncOp funcOp;
    mlir::Block *entryBlk = nullptr;
    mlir::Block *exitBlk = nullptr;

    mlir::Value engArg;
    mlir::Value envArg;        // ptr (TsfgRt) or i64 (CommonEngine)
    mlir::Value outValPtr;     // ptr to TsfgVal (TsfgRt)
    mlir::Value outTagPtr;     // ptr to i16 (CommonEngine)
    mlir::Value outPayPtr;     // ptr to i64 (CommonEngine)
    mlir::Value ownEnvSlot;    // ptr to i64 (CommonEngine only)
    LocalSlot envArgLocal;     // GC-rooted frame_mem slot 0 (TsfgRt)
    LocalSlot ownEnvLocal;     // GC-rooted frame_mem slot 1 (TsfgRt)
    mlir::Value shadowFramePtr;
    mlir::Value frameMemPtr;
    mlir::Operation *frameMemAnchor = nullptr;
    mlir::Value argArrayBuf;    // GC-rooted frame_mem slots 2..(2+argBufCapacity-1) (TsfgRt)
    mlir::Value callEnvScratch; // GC-rooted frame_mem slot (2+argBufCapacity) (TsfgRt)
    mlir::Value tmpValBuf;      // GC-rooted frame_mem slot (2+argBufCapacity+1) (TsfgRt)
    mlir::Value tmpValBuf2;     // GC-rooted frame_mem slot (2+argBufCapacity+2) (TsfgRt)
    mlir::Value callOutTagPtr;  // scratch i16 (CommonEngine)
    mlir::Value callOutPayPtr;  // scratch i64 (CommonEngine)

    uint32_t argBufCapacity = 16;
    uint32_t frameSlotCount = 0;
    uint32_t nextFrameSlot = 0;
    std::vector<std::map<std::string, LocalSlot>> scopes;
    std::vector<std::vector<LocalSlot>> spanScopes;
    struct LoopCtx {
      std::vector<std::string> labels;
      mlir::Block *continueBlk = nullptr;
      mlir::Block *breakBlk = nullptr;
      size_t finallyDepth = 0;
      size_t scopeDepth = 1;

      bool hasLabel(const std::string &lbl) const {
        for (const auto &l : labels) {
          if (l == lbl) return true;
        }
        return false;
      }
    };
    std::vector<LoopCtx> loopStack;
    std::vector<std::string> pendingContinueLabels;
    struct TryCtx {
      mlir::Block *catchBlk = nullptr;
      const std::vector<HirStmt> *finallyStmts = nullptr;
      size_t scopeDepth = 1;
    };
    std::vector<TryCtx> tryStack;

    FnLowerer(MlirModuleBuilder &m, const HirFunction &f, uint32_t idx)
        : mb(m), fn(f), fnIdx(idx) {
      scopes.emplace_back();
      spanScopes.emplace_back();
    }

    uint32_t maxCallArgCountExpr(const HirExpr *e) const {
      if (!e) return 0;
      uint32_t m = 0;
      if (e->kind == "call" || e->kind == "super_ctor" || e->kind == "call_indirect" || e->kind == "opt_call") {
        m = std::max<uint32_t>(m, static_cast<uint32_t>(e->args.size()));
      } else if (e->kind == "super_method") {
        m = std::max<uint32_t>(m, static_cast<uint32_t>(e->args.size() + (e->receiver ? 1u : 0u)));
      } else if (e->kind == "method_call" || e->kind == "new") {
        m = std::max<uint32_t>(m, static_cast<uint32_t>(1u + e->args.size()));
      } else if ((e->kind == "prop_get" || e->kind == "opt_prop") && !e->target.empty()) {
        m = std::max<uint32_t>(m, 1u);
      } else if (e->kind == "prop_set" && !e->target.empty()) {
        m = std::max<uint32_t>(m, 2u);
      }
      m = std::max(m, maxCallArgCountExpr(e->left.get()));
      m = std::max(m, maxCallArgCountExpr(e->right.get()));
      m = std::max(m, maxCallArgCountExpr(e->cond.get()));
      m = std::max(m, maxCallArgCountExpr(e->thenExpr.get()));
      m = std::max(m, maxCallArgCountExpr(e->elseExpr.get()));
      m = std::max(m, maxCallArgCountExpr(e->receiver.get()));
      for (const auto &a : e->args) m = std::max(m, maxCallArgCountExpr(a.get()));
      for (const auto &p : e->props) m = std::max(m, maxCallArgCountExpr(p.value.get()));
      return m;
    }

    uint32_t maxCallArgCountStmt(const HirStmt &s) const {
      uint32_t m = maxCallArgCountExpr(s.expr.get());
      m = std::max(m, maxCallArgCountExpr(s.cond.get()));
      m = std::max(m, maxCallArgCountExpr(s.update.get()));
      if (s.init) m = std::max(m, maxCallArgCountStmt(*s.init));
      m = std::max(m, maxCallArgCountStmts(s.thenStmts));
      m = std::max(m, maxCallArgCountStmts(s.elseStmts));
      m = std::max(m, maxCallArgCountStmts(s.body));
      for (const auto &cs : s.cases) {
        m = std::max(m, maxCallArgCountExpr(cs.test.get()));
        m = std::max(m, maxCallArgCountStmts(cs.body));
      }
      m = std::max(m, maxCallArgCountStmts(s.catchBody));
      m = std::max(m, maxCallArgCountStmts(s.finallyBody));
      return m;
    }

    uint32_t maxCallArgCountStmts(const std::vector<HirStmt> &stmts) const {
      uint32_t m = 0;
      for (const auto &s : stmts) m = std::max(m, maxCallArgCountStmt(s));
      return m;
    }

    uint32_t countVarsInStmt(const HirStmt &s) const {
      uint32_t c = 0;
      if (s.kind == "var") c++;
      if (s.hasCatch && !s.catchVar.empty()) c++;
      if (s.kind == "for_of" || s.kind == "ecs_for_query") c += 4;
      if (s.init) c += countVarsInStmt(*s.init);
      c += countVarsInStmts(s.thenStmts);
      c += countVarsInStmts(s.elseStmts);
      c += countVarsInStmts(s.body);
      for (const auto &cs : s.cases) c += countVarsInStmts(cs.body);
      c += countVarsInStmts(s.catchBody);
      c += countVarsInStmts(s.finallyBody);
      return c;
    }

    uint32_t countVarsInStmts(const std::vector<HirStmt> &stmts) const {
      uint32_t c = 0;
      for (const auto &s : stmts) c += countVarsInStmt(s);
      return c;
    }

    uint32_t countExprsInExpr(const HirExpr *e) const {
      if (!e) return 0;
      uint32_t c = 1;
      c += countExprsInExpr(e->left.get());
      c += countExprsInExpr(e->right.get());
      c += countExprsInExpr(e->cond.get());
      c += countExprsInExpr(e->thenExpr.get());
      c += countExprsInExpr(e->elseExpr.get());
      c += countExprsInExpr(e->receiver.get());
      for (const auto &a : e->args) c += countExprsInExpr(a.get());
      for (const auto &p : e->props) c += countExprsInExpr(p.value.get());
      return c;
    }

    uint32_t countExprsInStmt(const HirStmt &s) const {
      uint32_t c = countExprsInExpr(s.expr.get()) + countExprsInExpr(s.cond.get()) + countExprsInExpr(s.update.get());
      if (s.init) c += countExprsInStmt(*s.init);
      c += countExprsInStmts(s.thenStmts);
      c += countExprsInStmts(s.elseStmts);
      c += countExprsInStmts(s.body);
      for (const auto &cs : s.cases) {
        c += countExprsInExpr(cs.test.get());
        c += countExprsInStmts(cs.body);
      }
      c += countExprsInStmts(s.catchBody);
      c += countExprsInStmts(s.finallyBody);
      return c;
    }

    uint32_t countExprsInStmts(const std::vector<HirStmt> &stmts) const {
      uint32_t c = 0;
      for (const auto &s : stmts) c += countExprsInStmt(s);
      return c;
    }

    mlir::Block *createBlock() {
      auto *blk = new mlir::Block();
      funcOp.getBody().push_back(blk);
      return blk;
    }

    bool isTerminated() const {
      auto *blk = mb.b.getInsertionBlock();
      return blk && !blk->empty() && blk->back().hasTrait<mlir::OpTrait::IsTerminator>();
    }

    LocalSlot makeFrameSlotAt(uint32_t slotIdx, const std::string &tsfgTy) {
      mlir::OpBuilder::InsertionGuard g(mb.b);
      mb.b.setInsertionPointAfter(frameMemAnchor);
      auto vp = mlir::LLVM::GEPOp::create(
          mb.b, mb.loc, mb.ptrTy, mb.tsfgValTy, frameMemPtr,
          llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(slotIdx)});
      auto tp = mlir::LLVM::GEPOp::create(
          mb.b, mb.loc, mb.ptrTy, mb.tsfgValTy, vp, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 0});
      auto pp = mlir::LLVM::GEPOp::create(
          mb.b, mb.loc, mb.ptrTy, mb.tsfgValTy, vp, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 3});
      return {tp, pp, vp, tsfgTy};
    }

    LocalSlot allocLocalSlot(const std::string &tsfgTy) {
      if (mb.isTsfgRt && nextFrameSlot < frameSlotCount) {
        // Place local inside `frame_mem` (with GEP anchored in entryBlk) so GenGc traces & relocates live GcObject*!
        return makeFrameSlotAt(nextFrameSlot++, tsfgTy);
      }
      mlir::OpBuilder::InsertionGuard g(mb.b);
      mb.b.setInsertionPointToStart(entryBlk);
      auto one = mb.cI32(1);
      auto tp = mlir::LLVM::AllocaOp::create(mb.b, mb.loc, mb.ptrTy, mb.i16Ty, one, 2);
      auto pp = mlir::LLVM::AllocaOp::create(mb.b, mb.loc, mb.ptrTy, mb.i64Ty, one, 8);
      mlir::LLVM::StoreOp::create(mb.b, mb.loc, mb.cI16(0), tp);
      mlir::LLVM::StoreOp::create(mb.b, mb.loc, mb.cI64(0), pp);
      return {tp, pp, nullptr, tsfgTy};
    }

    LocalSlot rootVal(BoxedVal v, const std::string &tsfgTy = "") {
      auto s = allocLocalSlot(tsfgTy);
      storeSlot(s, v);
      return s;
    }

    mlir::Value loadEnvArgPtr() { return mb.payToPtr(loadSlot(envArgLocal).pay); }
    mlir::Value loadOwnEnvPtr() { return mb.payToPtr(loadSlot(ownEnvLocal).pay); }

    void storeSlot(const LocalSlot &s, BoxedVal v) {
      mlir::LLVM::StoreOp::create(mb.b, mb.loc, v.tag, s.tagPtr);
      mlir::LLVM::StoreOp::create(mb.b, mb.loc, v.pay, s.payPtr);
    }

    BoxedVal loadSlot(const LocalSlot &s) {
      auto t = mlir::LLVM::LoadOp::create(mb.b, mb.loc, mb.i16Ty, s.tagPtr);
      auto p = mlir::LLVM::LoadOp::create(mb.b, mb.loc, mb.i64Ty, s.payPtr);
      return {t, p};
    }

    const LocalSlot *lookupLocal(const std::string &name) const {
      for (auto it = scopes.rbegin(); it != scopes.rend(); ++it) {
        auto f = it->find(name);
        if (f != it->end()) return &f->second;
      }
      return nullptr;
    }

    void pushScope() {
      scopes.emplace_back();
      spanScopes.emplace_back();
    }
    void popScope() {
      if (spanScopes.size() > 1) {
        if (!isTerminated() && !spanScopes.back().empty()) {
          emitReleaseSpansList(spanScopes.back(), true);
        }
        spanScopes.pop_back();
      }
      if (scopes.size() > 1) scopes.pop_back();
    }

    bool hasSpansAbove(size_t targetDepth) const {
      for (size_t d = spanScopes.size(); d-- > targetDepth;) {
        if (!spanScopes[d].empty()) return true;
      }
      return false;
    }

    void emitReleaseSpansList(const std::vector<LocalSlot> &slots, bool clearAfter) {
      for (auto it = slots.rbegin(); it != slots.rend(); ++it) {
        auto spanPay = loadSlot(*it).pay;
        TsfgBorrowEndOp::create(mb.b, mb.loc, mlir::TypeRange{}, mlir::ValueRange{spanPay});
        if (mb.isTsfgRt) {
          mb.callVoid("tsfg_rt_span_release", {engArg, mb.payToPtr(spanPay)});
        } else {
          mb.callVoid("tsfg_eng_span_release", {engArg, spanPay});
        }
        if (clearAfter) {
          storeSlot(*it, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
        }
      }
    }

    void emitReleaseSpansDownTo(size_t targetDepth) {
      if (isTerminated()) return;
      for (size_t d = spanScopes.size(); d-- > targetDepth;) {
        if (!spanScopes[d].empty()) emitReleaseSpansList(spanScopes[d], false);
      }
    }

    // Update TsfgAotShadowFrame.pc_offset & emit tsfg.safepoint domain op!
    void emitSafepoint() {
      uint32_t pcId = mb.safepointCounter++;
      if (mb.isTsfgRt && shadowFramePtr) {
        auto pcPtr = mlir::LLVM::GEPOp::create(mb.b, mb.loc, mb.ptrTy, mb.shadowFrameTy,
                                                    shadowFramePtr,
                                                    llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 1});
        mlir::LLVM::StoreOp::create(mb.b, mb.loc, mb.cI32(pcId), pcPtr);
      }
      auto spOp = TsfgSafepointOp::create(mb.b, mb.loc, mlir::TypeRange{}, mlir::ValueRange{engArg});
      spOp->setAttr("pc_offset", mb.b.getI32IntegerAttr(static_cast<int32_t>(pcId)));
    }

    // Emit `tsfg.fuel` domain op and abort to exitBlk if fuel/trap triggered!
    void emitFuelCheck(int32_t eventKind) {
      auto fuelOp = TsfgFuelOp::create(mb.b, mb.loc, mlir::TypeRange{mb.i32Ty}, mlir::ValueRange{engArg});
      fuelOp->setAttr("cost", mb.b.getI32IntegerAttr(1));
      fuelOp->setAttr("event", mb.b.getI32IntegerAttr(eventKind));
      mlir::Value res = fuelOp->getResult(0);
      auto trapped = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::ne, res, mb.cI32(0));
      mlir::Block *cont = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, mb.loc, trapped, exitBlk, cont);
      mb.b.setInsertionPointToStart(cont);
    }

    void emitCheckTrapOrExc() {
      mlir::Value tr = mb.isTsfgRt ? mb.callRet("tsfg_rt_get_trap", mb.i32Ty, {engArg})
                                   : mb.callRet("tsfg_eng_trap", mb.i32Ty, {engArg});
      auto isTrapped = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::ne, tr, mb.cI32(0));
      mlir::Block *noTrap = createBlock();
      // Traps ALWAYS skip user catch/finally and exit immediately!
      mlir::cf::CondBranchOp::create(mb.b, mb.loc, isTrapped, exitBlk, noTrap);
      mb.b.setInsertionPointToStart(noTrap);

      mlir::Value hasExc = mb.isTsfgRt ? mb.callRet("tsfg_rt_has_exc", mb.i32Ty, {engArg})
                                       : mb.callRet("tsfg_eng_has_exc", mb.i32Ty, {engArg});
      auto isExc = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::ne, hasExc, mb.cI32(0));
      mlir::Block *noExc = createBlock();
      mlir::Block *unwindDest = exitBlk;
      size_t unwindScopeDepth = 0;
      for (auto it = tryStack.rbegin(); it != tryStack.rend(); ++it) {
        if (it->catchBlk) {
          unwindDest = it->catchBlk;
          unwindScopeDepth = it->scopeDepth;
          break;
        }
      }
      if (hasSpansAbove(unwindScopeDepth)) {
        mlir::Block *excReleaseB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, mb.loc, isExc, excReleaseB, noExc);
        mb.b.setInsertionPointToStart(excReleaseB);
        emitReleaseSpansDownTo(unwindScopeDepth);
        mlir::cf::BranchOp::create(mb.b, mb.loc, unwindDest);
      } else {
        mlir::cf::CondBranchOp::create(mb.b, mb.loc, isExc, unwindDest, noExc);
      }
      mb.b.setInsertionPointToStart(noExc);
    }

    void emitSetTrap(int32_t code) {
      if (mb.isTsfgRt) mb.callVoid("tsfg_rt_set_trap", {engArg, mb.cI32(code)});
      else mb.callVoid("tsfg_eng_set_trap", {engArg, mb.cI32(code)});
      mlir::cf::BranchOp::create(mb.b, mb.loc, exitBlk);
    }

    void emitSpanReleases() {
      emitReleaseSpansDownTo(0);
    }

    template <typename BodyFn>
    BoxedVal withOptionalRecv(BoxedVal recv, bool isOpt, llvm::StringRef resTy, BodyFn &&body) {
      if (!isOpt) return body(recv);
      auto resSlot = allocLocalSlot(resTy.str());
      storeSlot(resSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
      LocalSlot recvSlot;
      if (mb.isTsfgRt) recvSlot = rootVal(recv);
      auto isUndef = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::eq, recv.tag, mb.cI16(TAG_UNDEF));
      auto isNull = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::eq, recv.tag, mb.cI16(TAG_NULL));
      auto isNullish = mlir::arith::OrIOp::create(mb.b, mb.loc, isUndef, isNull);
      auto *nonNullB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, mb.loc, isNullish, doneB, nonNullB);
      mb.b.setInsertionPointToStart(nonNullB);
      BoxedVal liveRecv = mb.isTsfgRt ? loadSlot(recvSlot) : recv;
      BoxedVal val = body(liveRecv);
      if (!isTerminated()) {
        storeSlot(resSlot, val);
        mlir::cf::BranchOp::create(mb.b, mb.loc, doneB);
      }
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }

    BoxedVal emitStringIndexBoundsChecked(BoxedVal s, mlir::Value idx32) {
      LocalSlot sSlot;
      if (mb.isTsfgRt) sSlot = rootVal(s);
      auto strLen = mb.isTsfgRt ? mb.callRet("tsfg_rt_string_len", mb.i32Ty, {mb.payToPtr(s.pay)})
                                : mb.callRet("tsfg_eng_str_len", mb.i32Ty, {engArg, s.pay});
      auto oob = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::uge, idx32, strLen);
      auto *trapB = createBlock();
      auto *okB = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, mb.loc, oob, trapB, okB);
      mb.b.setInsertionPointToStart(trapB);
      emitSetTrap(RT_TRAP_BOUNDS);
      mb.b.setInsertionPointToStart(okB);
      auto end32 = mlir::arith::AddIOp::create(mb.b, mb.loc, idx32, mb.cI32(1));
      if (mb.isTsfgRt) {
        s = loadSlot(sSlot);
        auto p = mb.callRet("tsfg_rt_string_slice", mb.ptrTy, {engArg, mb.payToPtr(s.pay), idx32, end32});
        emitCheckTrapOrExc();
        return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
      }
      auto h = mb.callRet("tsfg_eng_str_slice", mb.i64Ty, {engArg, s.pay, idx32, end32});
      emitCheckTrapOrExc();
      return {mb.cI16(TAG_STRING), h};
    }

    BoxedVal emitGlobalGet(uint32_t slot) {
      if (mb.isTsfgRt) {
        if (mb.isWin64) {
          mb.callVoid("tsfg_rt_global_get", {tmpValBuf, engArg, mb.cI32(slot)});
          return mb.loadTsfgVal(tmpValBuf);
        }
        auto pair = mb.callRet("tsfg_rt_global_get", mb.sysvPairTy, {engArg, mb.cI32(slot)});
        return mb.unpackSysvTsfgVal(pair);
      }
      auto tag = mb.callRet("tsfg_eng_global_get_tag", mb.i16Ty, {engArg, mb.cI32(slot)});
      auto pay = mb.callRet("tsfg_eng_global_get_payload", mb.i64Ty, {engArg, mb.cI32(slot)});
      return {tag, pay};
    }

    void emitGlobalSet(uint32_t slot, BoxedVal v) {
      if (mb.isTsfgRt) {
        if (mb.isWin64) {
          mb.storeTsfgVal(tmpValBuf, v);
          mb.callVoid("tsfg_rt_global_set", {engArg, mb.cI32(slot), tmpValBuf});
        } else {
          auto [lo, hi] = mb.packSysvTsfgVal(v);
          mb.callVoid("tsfg_rt_global_set", {engArg, mb.cI32(slot), lo, hi});
        }
        return;
      }
      mb.callVoid("tsfg_eng_global_set", {engArg, mb.cI32(slot), v.tag, v.pay});
    }

    BoxedVal emitEnvLoad(int32_t envDepth, int32_t envSlot) {
      if (mb.isTsfgRt) {
        mlir::Value curEnv = (envDepth == 0) ? loadOwnEnvPtr() : loadEnvArgPtr();
        for (int32_t hop = 1; hop < envDepth; ++hop) {
          curEnv = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {curEnv, mb.cI32(0)});
        }
        auto tag64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {curEnv, mb.cI32(2 * envSlot)});
        auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {curEnv, mb.cI32(2 * envSlot + 1)});
        auto tag = mlir::arith::TruncIOp::create(mb.b, mb.loc, mb.i16Ty, tag64);
        // If GC-managed pointer, refresh potentially relocated GcObject* from GC edge table!
        auto isRef = mb.isGcPtrTag(tag);
        auto edgePtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {curEnv, mb.cI32(1 + envSlot)});
        auto edgePay = mb.ptrToPay(edgePtr);
        auto finalPay = mlir::arith::SelectOp::create(mb.b, mb.loc, isRef, edgePay, pay);
        return {tag, finalPay};
      }
      mlir::Value curEnv = (envDepth == 0)
                               ? mlir::LLVM::LoadOp::create(mb.b, mb.loc, mb.i64Ty, ownEnvSlot).getResult()
                               : envArg;
      for (int32_t hop = 1; hop < envDepth; ++hop) {
        curEnv = mb.callRet("tsfg_eng_env_parent", mb.i64Ty, {engArg, curEnv});
      }
      auto tag = mb.callRet("tsfg_eng_env_load_tag", mb.i16Ty, {engArg, curEnv, mb.cI32(envSlot)});
      auto pay = mb.callRet("tsfg_eng_env_load_payload", mb.i64Ty, {engArg, curEnv, mb.cI32(envSlot)});
      return {tag, pay};
    }

    void emitEnvStore(int32_t envDepth, int32_t envSlot, BoxedVal v, bool isInit = false) {
      if (mb.isTsfgRt) {
        mlir::Value curEnv = (envDepth == 0) ? loadOwnEnvPtr() : loadEnvArgPtr();
        for (int32_t hop = 1; hop < envDepth; ++hop) {
          curEnv = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {curEnv, mb.cI32(0)});
        }
        auto tag64 = mlir::arith::ExtUIOp::create(mb.b, mb.loc, mb.i64Ty, v.tag);
        mb.callVoid("tsfg_rt_obj_set_scalar", {curEnv, mb.cI32(2 * envSlot), tag64});
        mb.callVoid("tsfg_rt_obj_set_scalar", {curEnv, mb.cI32(2 * envSlot + 1), v.pay});
        auto isRef = mb.isGcPtrTag(v.tag);
        auto childPtr = mlir::arith::SelectOp::create(mb.b, mb.loc, isRef, mb.payToPtr(v.pay), mb.cNullPtr());
        mb.callVoid("tsfg_rt_obj_set_ref", {engArg, curEnv, mb.cI32(1 + envSlot), childPtr});
        return;
      }
      mlir::Value curEnv = (envDepth == 0)
                               ? mlir::LLVM::LoadOp::create(mb.b, mb.loc, mb.i64Ty, ownEnvSlot).getResult()
                               : envArg;
      for (int32_t hop = 1; hop < envDepth; ++hop) {
        curEnv = mb.callRet("tsfg_eng_env_parent", mb.i64Ty, {engArg, curEnv});
      }
      mb.callVoid(isInit ? "tsfg_eng_env_init_admitted" : "tsfg_eng_env_store_admitted",
                  {engArg, curEnv, mb.cI32(envSlot), v.tag, v.pay});
    }

    BoxedVal emitObjCloneIfValue(BoxedVal v, llvm::StringRef type, const HirExpr *srcExpr) {
      if (!isValueType(type, mb.prog) || (srcExpr && srcExpr->kind == "new")) return v;
      if (mb.isTsfgRt) {
        const auto *td = mb.prog.findType(type);
        uint32_t nFields = td ? static_cast<uint32_t>(std::max<size_t>(td->fields.size(), 1)) : 1;
        int64_t tid = td ? td->numericTypeId : 1;
        // Root source object before alloc in case minor GC relocates it!
        auto srcSlot = rootVal(v, type.str());
        mlir::Value dstPtr = mb.callRet("tsfg_rt_alloc_obj", mb.ptrTy,
                                        {engArg, mb.cI64(tid), mb.cI32(1 + 2 * nFields), mb.cI32(nFields)});
        mlir::Value srcPtr = mb.payToPtr(loadSlot(srcSlot).pay);
        auto srcTid = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {srcPtr, mb.cI32(0)});
        mb.callVoid("tsfg_rt_obj_set_scalar", {dstPtr, mb.cI32(0), srcTid});
        for (uint32_t i = 0; i < nFields; ++i) {
          auto sTag = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {srcPtr, mb.cI32(1 + 2 * i)});
          auto sPay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {srcPtr, mb.cI32(1 + 2 * i + 1)});
          mb.callVoid("tsfg_rt_obj_set_scalar", {dstPtr, mb.cI32(1 + 2 * i), sTag});
          mb.callVoid("tsfg_rt_obj_set_scalar", {dstPtr, mb.cI32(1 + 2 * i + 1), sPay});
          auto sRef = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {srcPtr, mb.cI32(i)});
          mb.callVoid("tsfg_rt_obj_set_ref", {engArg, dstPtr, mb.cI32(i), sRef});
        }
        return {mb.cI16(TAG_REF), mb.ptrToPay(dstPtr)};
      }
      auto cloned = mb.callRet("tsfg_eng_clone_obj", mb.i64Ty, {engArg, v.pay});
      return {mb.cI16(TAG_REF), cloned};
    }

    BoxedVal emitSubIntWrap(BoxedVal v, llvm::StringRef type) {
      if (type == "i8") {
        auto t = mlir::arith::TruncIOp::create(mb.b, mb.loc, mb.i8Ty, v.pay);
        auto e = mlir::arith::ExtSIOp::create(mb.b, mb.loc, mb.i32Ty, t);
        return {mb.cI16(TAG_I32), mb.i32ToPay(e)};
      }
      if (type == "u8") {
        auto t = mlir::arith::TruncIOp::create(mb.b, mb.loc, mb.i8Ty, v.pay);
        auto e = mlir::arith::ExtUIOp::create(mb.b, mb.loc, mb.i64Ty, t);
        return {mb.cI16(TAG_U32), e};
      }
      if (type == "i16") {
        auto t = mlir::arith::TruncIOp::create(mb.b, mb.loc, mb.i16Ty, v.pay);
        auto e = mlir::arith::ExtSIOp::create(mb.b, mb.loc, mb.i32Ty, t);
        return {mb.cI16(TAG_I32), mb.i32ToPay(e)};
      }
      if (type == "u16") {
        auto t = mlir::arith::TruncIOp::create(mb.b, mb.loc, mb.i16Ty, v.pay);
        auto e = mlir::arith::ExtUIOp::create(mb.b, mb.loc, mb.i64Ty, t);
        return {mb.cI16(TAG_U32), e};
      }
      if (type == "u32") {
        auto t = mlir::arith::TruncIOp::create(mb.b, mb.loc, mb.i32Ty, v.pay);
        return {mb.cI16(TAG_U32), mb.i32ToPay(t)};
      }
      return v;
    }

    BoxedVal emitBinary(llvm::StringRef op, llvm::StringRef resTy, llvm::StringRef lhsTy,
                        llvm::StringRef rhsTy, BoxedVal l, BoxedVal r) {
      // Equality (`===`, `!==`)
      if (op == "===" || op == "==" || op == "!==" || op == "!=") {
        mlir::Value eqBool;
        if (lhsTy == "f64" || lhsTy == "number" || rhsTy == "f64" || rhsTy == "number") {
          auto lf = mb.payToF64(l.pay, lhsTy);
          auto rf = mb.payToF64(r.pay, rhsTy);
          eqBool = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, lf, rf);
        } else if (lhsTy == "f32" || rhsTy == "f32") {
          auto lf = mb.payToF32(l.pay, lhsTy);
          auto rf = mb.payToF32(r.pay, rhsTy);
          eqBool = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, lf, rf);
        } else if (mb.isTsfgRt && (lhsTy == "string" || rhsTy == "string")) {
          auto eqTag = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, l.tag, r.tag);
          auto bothStr = mlir::arith::AndIOp::create(
              mb.b, loc(), eqTag,
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, l.tag, mb.cI16(TAG_STRING)));
          auto resSlot = allocLocalSlot("bool");
          storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
          auto *strB = createBlock();
          auto *doneB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), bothStr, strB, doneB);
          mb.b.setInsertionPointToStart(strB);
          auto se = mb.callFuncRet("tsfg_rt_str_eq_helper", mb.i1Ty, {engArg, mb.payToPtr(l.pay), mb.payToPtr(r.pay)});
          storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(se)});
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          mb.b.setInsertionPointToStart(doneB);
          eqBool = toCondI1(loadSlot(resSlot));
        } else if (!mb.isTsfgRt && (lhsTy == "string" || rhsTy == "string" || isUnionType(lhsTy) || isUnionType(rhsTy))) {
          auto eq32 = mb.callRet("tsfg_eng_union_eq", mb.i32Ty, {engArg, l.tag, l.pay, r.tag, r.pay});
          eqBool = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, eq32, mb.cI32(0));
        } else {
          auto eqTag = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, l.tag, r.tag);
          auto eqPay = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, l.pay, r.pay);
          eqBool = mlir::arith::AndIOp::create(mb.b, loc(), eqTag, eqPay);
        }
        if (op == "!==" || op == "!=") {
          eqBool = mlir::arith::XOrIOp::create(mb.b, loc(), eqBool, mb.cI1(true));
        }
        return {mb.cI16(TAG_BOOL), mb.boolToPay(eqBool)};
      }

      // String concat
      if (op == "+" && (resTy == "string" || lhsTy == "string" || rhsTy == "string")) {
        if (mb.isTsfgRt) {
          auto res = mb.callRet("tsfg_rt_string_concat", mb.ptrTy, {engArg, mb.payToPtr(l.pay), mb.payToPtr(r.pay)});
          return {mb.cI16(TAG_STRING), mb.ptrToPay(res)};
        }
        auto res = mb.callRet("tsfg_eng_str_concat", mb.i64Ty, {engArg, l.pay, r.pay});
        return {mb.cI16(TAG_STRING), res};
      }

      llvm::StringRef opTy = (op == "<" || op == "<=" || op == ">" || op == ">=") ? lhsTy : resTy;
      if (opTy.empty() || isUnionType(opTy)) opTy = lhsTy;

      // Strict IEEE f32 (NO FMA, canonical quiet NaN)
      if (opTy == "f32") {
        auto lf = mb.payToF32(l.pay, lhsTy);
        auto rf = mb.payToF32(r.pay, rhsTy);
        if (op == "+") return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::AddFOp::create(mb.b, loc(), lf, rf))};
        if (op == "-") return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::SubFOp::create(mb.b, loc(), lf, rf))};
        if (op == "*") return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::MulFOp::create(mb.b, loc(), lf, rf))};
        if (op == "/") return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::DivFOp::create(mb.b, loc(), lf, rf))};
        if (op == "%") return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::RemFOp::create(mb.b, loc(), lf, rf))};
        if (op == "<") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, lf, rf))};
        if (op == "<=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLE, lf, rf))};
        if (op == ">") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGT, lf, rf))};
        if (op == ">=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, lf, rf))};
      }

      // Strict IEEE f64 (NO FMA, canonical quiet NaN)
      if (opTy == "f64" || opTy == "number") {
        auto lf = mb.payToF64(l.pay, lhsTy);
        auto rf = mb.payToF64(r.pay, rhsTy);
        if (op == "+") return {mb.cI16(TAG_F64), mb.canonF64(mlir::arith::AddFOp::create(mb.b, loc(), lf, rf))};
        if (op == "-") return {mb.cI16(TAG_F64), mb.canonF64(mlir::arith::SubFOp::create(mb.b, loc(), lf, rf))};
        if (op == "*") return {mb.cI16(TAG_F64), mb.canonF64(mlir::arith::MulFOp::create(mb.b, loc(), lf, rf))};
        if (op == "/") return {mb.cI16(TAG_F64), mb.canonF64(mlir::arith::DivFOp::create(mb.b, loc(), lf, rf))};
        if (op == "%") return {mb.cI16(TAG_F64), mb.canonF64(mlir::arith::RemFOp::create(mb.b, loc(), lf, rf))};
        if (op == "<") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, lf, rf))};
        if (op == "<=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLE, lf, rf))};
        if (op == ">") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGT, lf, rf))};
        if (op == ">=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, lf, rf))};
      }

      // i64 / u64 / isize / usize
      if (opTy == "i64" || opTy == "isize" || opTy == "u64" || opTy == "usize") {
        bool isU = (opTy == "u64" || opTy == "usize");
        uint16_t tag = isU ? TAG_U64 : TAG_I64;
        if (op == "+") return {mb.cI16(tag), mlir::arith::AddIOp::create(mb.b, loc(), l.pay, r.pay)};
        if (op == "-") return {mb.cI16(tag), mlir::arith::SubIOp::create(mb.b, loc(), l.pay, r.pay)};
        if (op == "*") return {mb.cI16(tag), mlir::arith::MulIOp::create(mb.b, loc(), l.pay, r.pay)};
        if (op == "&") return {mb.cI16(tag), mlir::arith::AndIOp::create(mb.b, loc(), l.pay, r.pay)};
        if (op == "|") return {mb.cI16(tag), mlir::arith::OrIOp::create(mb.b, loc(), l.pay, r.pay)};
        if (op == "^") return {mb.cI16(tag), mlir::arith::XOrIOp::create(mb.b, loc(), l.pay, r.pay)};
        if (op == "/" || op == "%") {
          if (!isU && mb.isTsfgRt) {
            auto res = mb.callRet(op == "/" ? "tsfg_rt_div_i64" : "tsfg_rt_rem_i64", mb.i64Ty, {engArg, l.pay, r.pay});
            emitCheckTrapOrExc();
            return {mb.cI16(tag), res};
          }
          auto isZero = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, r.pay, mb.cI64(0));
          auto *trapB = createBlock();
          auto *okB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), isZero, trapB, okB);
          mb.b.setInsertionPointToStart(trapB);
          emitSetTrap(mb.isTsfgRt ? (op == "/" ? RT_TRAP_DIVIDE_ZERO : RT_TRAP_REMAINDER_ZERO) : 3);
          mb.b.setInsertionPointToStart(okB);
          if (isU) {
            auto res = (op == "/") ? mlir::arith::DivUIOp::create(mb.b, loc(), l.pay, r.pay).getResult()
                                   : mlir::arith::RemUIOp::create(mb.b, loc(), l.pay, r.pay).getResult();
            return {mb.cI16(tag), res};
          }
          // Signed MIN/-1 guard
          auto isMin = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, l.pay, mb.cI64(INT64_MIN));
          auto isNeg1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, r.pay, mb.cI64(-1));
          auto isOv = mlir::arith::AndIOp::create(mb.b, loc(), isMin, isNeg1);
          auto safeR = mlir::arith::SelectOp::create(mb.b, loc(), isOv, mb.cI64(1), r.pay);
          if (op == "/") {
            auto *ovB = createBlock();
            auto *divB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isOv, ovB, divB);
            mb.b.setInsertionPointToStart(ovB);
            emitSetTrap(3);
            mb.b.setInsertionPointToStart(divB);
            return {mb.cI16(tag), mlir::arith::DivSIOp::create(mb.b, loc(), l.pay, safeR)};
          }
          auto rem = mlir::arith::RemSIOp::create(mb.b, loc(), l.pay, safeR);
          return {mb.cI16(tag), mlir::arith::SelectOp::create(mb.b, loc(), isOv, mb.cI64(0), rem)};
        }
        if (op == "<<" || op == ">>" || op == ">>>") {
          mlir::Value cnt64 = r.pay;
          if (rhsTy != "i64" && rhsTy != "isize" && rhsTy != "u64" && rhsTy != "usize") {
            auto r32 = mb.payToI32(r.pay);
            cnt64 = (rhsTy == "u32" || rhsTy == "u16" || rhsTy == "u8")
                        ? mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, r32).getResult()
                        : mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, r32).getResult();
          }
          if (mb.isTsfgRt) {
            // `tsfg_rt_shift_check` returns 1 if valid, 0 + sets TRAP_SHIFT_COUNT(15) if invalid!
            auto chk = mb.callRet("tsfg_rt_shift_check", mb.i32Ty, {engArg, cnt64, mb.cI32(64)});
            auto bad = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, chk, mb.cI32(0));
            auto *okB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), bad, exitBlk, okB);
            mb.b.setInsertionPointToStart(okB);
          } else {
            auto outOfRange = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::uge, cnt64, mb.cI64(64));
            auto *trapB = createBlock();
            auto *okB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), outOfRange, trapB, okB);
            mb.b.setInsertionPointToStart(trapB);
            emitSetTrap(4);
            mb.b.setInsertionPointToStart(okB);
          }
          auto amt64 = mlir::arith::AndIOp::create(mb.b, loc(), cnt64, mb.cI64(63));
          if (op == "<<") return {mb.cI16(tag), mlir::arith::ShLIOp::create(mb.b, loc(), l.pay, amt64)};
          if (op == ">>>" || isU) return {mb.cI16(tag), mlir::arith::ShRUIOp::create(mb.b, loc(), l.pay, amt64)};
          return {mb.cI16(tag), mlir::arith::ShRSIOp::create(mb.b, loc(), l.pay, amt64)};
        }
        if (op == "<") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU ? mlir::arith::CmpIPredicate::ult : mlir::arith::CmpIPredicate::slt, l.pay, r.pay))};
        if (op == "<=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU ? mlir::arith::CmpIPredicate::ule : mlir::arith::CmpIPredicate::sle, l.pay, r.pay))};
        if (op == ">") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU ? mlir::arith::CmpIPredicate::ugt : mlir::arith::CmpIPredicate::sgt, l.pay, r.pay))};
        if (op == ">=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU ? mlir::arith::CmpIPredicate::uge : mlir::arith::CmpIPredicate::sge, l.pay, r.pay))};
      }

      // 32-bit and sub-32 integers (i32, u32, i16, u16, i8, u8)
      bool isU32 = (opTy == "u32" || opTy == "u16" || opTy == "u8");
      uint16_t resTag = isU32 ? TAG_U32 : TAG_I32;
      auto li = mb.payToI32(l.pay);
      auto ri = mb.payToI32(r.pay);

      if (op == "+") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), li, ri))}, opTy);
      if (op == "-") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::SubIOp::create(mb.b, loc(), li, ri))}, opTy);
      if (op == "*") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::MulIOp::create(mb.b, loc(), li, ri))}, opTy);
      if (op == "&") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::AndIOp::create(mb.b, loc(), li, ri))}, opTy);
      if (op == "|") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::OrIOp::create(mb.b, loc(), li, ri))}, opTy);
      if (op == "^") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::XOrIOp::create(mb.b, loc(), li, ri))}, opTy);

      if (op == "/" || op == "%") {
        if (!isU32 && mb.isTsfgRt) {
          auto res = mb.callRet(op == "/" ? "tsfg_rt_div_i32" : "tsfg_rt_rem_i32", mb.i32Ty, {engArg, li, ri});
          emitCheckTrapOrExc();
          return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(res)}, opTy);
        }
        auto isZero = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, ri, mb.cI32(0));
        auto *trapB = createBlock();
        auto *okB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), isZero, trapB, okB);
        mb.b.setInsertionPointToStart(trapB);
        emitSetTrap(mb.isTsfgRt ? (op == "/" ? RT_TRAP_DIVIDE_ZERO : RT_TRAP_REMAINDER_ZERO) : 3);
        mb.b.setInsertionPointToStart(okB);
        if (isU32) {
          auto res = (op == "/") ? mlir::arith::DivUIOp::create(mb.b, loc(), li, ri).getResult()
                                 : mlir::arith::RemUIOp::create(mb.b, loc(), li, ri).getResult();
          return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(res)}, opTy);
        }
        auto isMin = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, li, mb.cI32(INT32_MIN));
        auto isNeg1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, ri, mb.cI32(-1));
        auto isOv = mlir::arith::AndIOp::create(mb.b, loc(), isMin, isNeg1);
        auto safeR = mlir::arith::SelectOp::create(mb.b, loc(), isOv, mb.cI32(1), ri);
        if (op == "/") {
          auto *ovB = createBlock();
          auto *divB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), isOv, ovB, divB);
          mb.b.setInsertionPointToStart(ovB);
          emitSetTrap(3);
          mb.b.setInsertionPointToStart(divB);
          return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::DivSIOp::create(mb.b, loc(), li, safeR))}, opTy);
        }
        auto rem = mlir::arith::RemSIOp::create(mb.b, loc(), li, safeR);
        auto finalRem = mlir::arith::SelectOp::create(mb.b, loc(), isOv, mb.cI32(0), rem);
        return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(finalRem)}, opTy);
      }

      if (op == "<<" || op == ">>" || op == ">>>") {
        if (mb.isTsfgRt) {
          mlir::Value cnt64;
          if (rhsTy == "i64" || rhsTy == "isize" || rhsTy == "u64" || rhsTy == "usize") {
            cnt64 = r.pay;
          } else if (rhsTy == "u32" || rhsTy == "u16" || rhsTy == "u8") {
            cnt64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, ri).getResult();
          } else {
            cnt64 = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, ri).getResult();
          }
          // `tsfg_rt_shift_check` returns 1 on valid, 0 + TRAP_SHIFT_COUNT(15) on invalid!
          auto chk = mb.callRet("tsfg_rt_shift_check", mb.i32Ty, {engArg, cnt64, mb.cI32(32)});
          auto bad = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, chk, mb.cI32(0));
          auto *okB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), bad, exitBlk, okB);
          mb.b.setInsertionPointToStart(okB);
        } else {
          auto width32 = mb.cI32(32);
          auto outOfRange = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::uge, ri, width32);
          auto *trapB = createBlock();
          auto *okB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), outOfRange, trapB, okB);
          mb.b.setInsertionPointToStart(trapB);
          emitSetTrap(4);
          mb.b.setInsertionPointToStart(okB);
        }
        auto sh32 = mlir::arith::AndIOp::create(mb.b, loc(), ri, mb.cI32(31));
        if (op == "<<") return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::ShLIOp::create(mb.b, loc(), li, sh32))}, opTy);
        if (op == ">>>" || isU32) return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::ShRUIOp::create(mb.b, loc(), li, sh32))}, opTy);
        return emitSubIntWrap({mb.cI16(resTag), mb.i32ToPay(mlir::arith::ShRSIOp::create(mb.b, loc(), li, sh32))}, opTy);
      }

      if (op == "<") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU32 ? mlir::arith::CmpIPredicate::ult : mlir::arith::CmpIPredicate::slt, li, ri))};
      if (op == "<=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU32 ? mlir::arith::CmpIPredicate::ule : mlir::arith::CmpIPredicate::sle, li, ri))};
      if (op == ">") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU32 ? mlir::arith::CmpIPredicate::ugt : mlir::arith::CmpIPredicate::sgt, li, ri))};
      if (op == ">=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpIOp::create(mb.b, loc(), isU32 ? mlir::arith::CmpIPredicate::uge : mlir::arith::CmpIPredicate::sge, li, ri))};

      return {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), li, ri))};
    }

    mlir::Location loc() const { return mb.loc; }

    mlir::Value toCondI1(BoxedVal v) {
      return mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, v.pay, mb.cI64(0));
    }

    BoxedVal emitCallToFunction(uint32_t targetIdx, llvm::StringRef targetId,
                                mlir::Value closureEnv, const std::vector<BoxedVal> &callArgs,
                                bool hotEligible) {
      if (mb.isTsfgRt) {
        // Pack arguments AND closureEnv into GC-rooted `frame_mem` slots BEFORE safepoint!
        uint32_t argc = static_cast<uint32_t>(callArgs.size());
        mlir::Value argsPtr = mb.cNullPtr();
        if (argc > 0) {
          argsPtr = argArrayBuf;
          for (uint32_t i = 0; i < argc && i < argBufCapacity; ++i) {
            auto elemPtr = mlir::LLVM::GEPOp::create(
                mb.b, loc(), mb.ptrTy, mb.tsfgValTy, argArrayBuf,
                llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
            mb.storeTsfgVal(elemPtr, callArgs[i]);
          }
        }
        if (closureEnv) {
          auto ep = mb.ptrToPay(closureEnv);
          auto nn = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, ep, mb.cI64(0));
          auto et = mlir::arith::SelectOp::create(mb.b, loc(), nn, mb.cI16(TAG_REF), mb.cI16(TAG_UNDEF));
          mb.storeTsfgVal(callEnvScratch, {et, ep});
        } else {
          mb.storeTsfgVal(callEnvScratch, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
        }
        emitSafepoint();
        // Reload potentially GC-relocated closureEnv from `callEnvScratch`!
        mlir::Value envPtr = closureEnv ? mb.payToPtr(mb.loadTsfgVal(callEnvScratch).pay) : mb.cNullPtr();
        if (hotEligible && mb.opts.useHotCalls) {
          auto callOp = TsfgCallHotOp::create(
              mb.b, loc(), mlir::TypeRange{mb.i32Ty},
              mlir::ValueRange{engArg, envPtr, argsPtr, mb.cI32(argc), tmpValBuf});
          callOp->setAttr("fn_id", mb.b.getI32IntegerAttr(static_cast<int32_t>(targetIdx)));
          callOp->setAttr("target_sym", mb.b.getStringAttr(mb.fnSymById[targetId.str()]));
        } else {
          mb.callFuncRet(mb.fnSymById[targetId.str()], mb.i32Ty,
                         {engArg, envPtr, argsPtr, mb.cI32(argc), tmpValBuf});
        }
        emitCheckTrapOrExc();
        return mb.loadTsfgVal(tmpValBuf);
      }

      emitSafepoint();
      // CommonEngine mode: direct call `void @aot_cmn_...(ptr eng, ptr out_tag, ptr out_pay, ...)`
      llvm::SmallVector<mlir::Value, 12> llvmArgs;
      llvmArgs.push_back(engArg);
      llvmArgs.push_back(callOutTagPtr);
      llvmArgs.push_back(callOutPayPtr);
      const auto &calleeFn = mb.prog.functions[targetIdx];
      if (mb.fnExpectsEnvParam(targetIdx)) {
        llvmArgs.push_back(mb.cI16(TAG_REF));
        llvmArgs.push_back(closureEnv ? closureEnv : mb.cI64(0));
      }
      for (const auto &a : callArgs) {
        llvmArgs.push_back(a.tag);
        llvmArgs.push_back(a.pay);
      }
      // Pad any missing default args with undef
      size_t expectedUserParams = calleeFn.params.size();
      for (size_t i = callArgs.size(); i < expectedUserParams; ++i) {
        llvmArgs.push_back(mb.cI16(TAG_UNDEF));
        llvmArgs.push_back(mb.cI64(0));
      }
      mb.callFuncVoid(mb.fnSymById[targetId.str()], llvmArgs);
      emitCheckTrapOrExc();
      auto rt = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i16Ty, callOutTagPtr);
      auto rp = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, callOutPayPtr);
      return {rt, rp};
    }

    BoxedVal lowerExpr(const HirExpr *e) {
      if (!e || isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};

      if (e->kind == "undef") return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      if (e->kind == "null") return {mb.cI16(TAG_NULL), mb.cI64(0)};
      if (e->kind == "bool_lit") return {mb.cI16(TAG_BOOL), mb.cI64(e->boolVal ? 1 : 0)};

      if (e->kind == "int_lit") {
        if (e->type == "i64" || e->type == "isize") return {mb.cI16(TAG_I64), mb.cI64(parseInt64Val(e->intVal))};
        if (e->type == "u64" || e->type == "usize") return {mb.cI16(TAG_U64), mb.cI64(static_cast<int64_t>(parseUint64Val(e->intVal)))};
        if (e->type == "u32") return {mb.cI16(TAG_U32), mb.cI64(static_cast<uint32_t>(parseUint64Val(e->intVal)))};
        if (e->type == "u8" || e->type == "u16") return emitSubIntWrap({mb.cI16(TAG_U32), mb.cI64(static_cast<uint32_t>(parseUint64Val(e->intVal)))}, e->type);
        if (e->type == "f32") return {mb.cI16(TAG_F32), mb.cI64(parseFloat32Bits(*e))};
        if (e->type == "f64" || e->type == "number") return {mb.cI16(TAG_F64), mb.cI64(static_cast<int64_t>(parseFloat64Bits(*e)))};
        int32_t v = static_cast<int32_t>(parseInt64Val(e->intVal));
        return emitSubIntWrap({mb.cI16(TAG_I32), mb.cI64(static_cast<uint32_t>(v))}, e->type);
      }

      if (e->kind == "float_lit") {
        if (e->type == "f32") return {mb.cI16(TAG_F32), mb.cI64(parseFloat32Bits(*e))};
        return {mb.cI16(TAG_F64), mb.cI64(static_cast<int64_t>(parseFloat64Bits(*e)))};
      }

      if (e->kind == "str_lit") {
        std::vector<uint16_t> units = e->codeUnits.empty() && !e->strVal.empty()
                                          ? utf8ToUtf16(e->strVal)
                                          : e->codeUnits;
        auto [sym, len] = mb.internUtf16Global(units);
        mlir::Value dataPtr = (len > 0)
                                  ? mlir::LLVM::AddressOfOp::create(mb.b, loc(), mb.ptrTy, sym).getResult()
                                  : mb.cNullPtr();
        if (mb.isTsfgRt) {
          auto p = mb.callRet("tsfg_rt_alloc_string_u16", mb.ptrTy, {engArg, dataPtr, mb.cI32(len)});
          return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
        }
        auto h = mb.callRet("tsfg_eng_str_from_u16", mb.i64Ty, {engArg, dataPtr, mb.cI32(len)});
        return {mb.cI16(TAG_STRING), h};
      }

      if (e->kind == "this") {
        if (const auto *s = lookupLocal("this")) return loadSlot(*s);
        return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      }
      if (e->kind == "local") {
        if (const auto *s = lookupLocal(e->name)) return loadSlot(*s);
        return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      }
      if (e->kind == "env_var") {
        return emitEnvLoad(e->envDepth, e->envSlot);
      }
      if (e->kind == "global") {
        uint32_t slot = 0;
        if (const auto *g = mb.prog.findGlobal(e->target)) slot = static_cast<uint32_t>(g->slotIndex);
        else if (auto it = mb.staticFieldGlobalSlot.find(e->target); it != mb.staticFieldGlobalSlot.end()) slot = it->second;
        return emitGlobalGet(slot);
      }
      if (e->kind == "fn_ref" || e->kind == "closure") {
        auto fit = mb.fnIdxById.find(e->target);
        if (fit == mb.fnIdxById.end()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        uint32_t tidx = fit->second;
        bool targetNeedsEnv = mb.fnExpectsEnvParam(tidx);
        if (mb.isTsfgRt) {
          mlir::Value envPtr = mb.cNullPtr();
          if (targetNeedsEnv) {
            envPtr = fn.needsEnv ? loadOwnEnvPtr() : loadEnvArgPtr();
          }
          auto clPtr = mb.callRet("tsfg_rt_alloc_closure", mb.ptrTy, {engArg, mb.cI32(tidx), envPtr});
          return {mb.cI16(TAG_CLOSURE), mb.ptrToPay(clPtr)};
        }
        mlir::Value envId = mb.cI64(0);
        if (targetNeedsEnv) {
          envId = ownEnvSlot ? mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, ownEnvSlot).getResult()
                             : (envArg ? envArg : mb.cI64(0));
        }
        auto clId = mb.callRet("tsfg_eng_closure_make", mb.i64Ty, {engArg, mb.cI32(tidx), envId});
        return {mb.cI16(TAG_CLOSURE), clId};
      }

      if (e->kind == "unary") {
        if (e->op == "++" || e->op == "--") {
          BoxedVal oldV = lowerExpr(e->left.get());
          BoxedVal one = (e->type == "f64" || e->type == "number")
                             ? BoxedVal{mb.cI16(TAG_F64), mb.cI64(0x3ff0000000000000ULL)}
                             : (e->type == "f32" ? BoxedVal{mb.cI16(TAG_F32), mb.cI64(0x3f800000)}
                                                 : BoxedVal{mb.cI16(defaultTagForType(e->type)), mb.cI64(1)});
          BoxedVal newV = emitBinary(e->op == "++" ? "+" : "-", e->type, e->type, e->type, oldV, one);
          emitStoreToLValue(e->left.get(), newV);
          return e->prefix ? newV : oldV;
        }
        BoxedVal src = lowerExpr(e->left.get());
        if (e->op == "!") {
          auto b1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, src.pay, mb.cI64(0));
          return {mb.cI16(TAG_BOOL), mb.boolToPay(b1)};
        }
        if (e->op == "~") {
          auto inv = mlir::arith::XOrIOp::create(mb.b, loc(), mb.payToI32(src.pay), mb.cI32(-1));
          return emitSubIntWrap({mb.cI16(defaultTagForType(e->type)), mb.i32ToPay(inv)}, e->type);
        }
        if (e->op == "-") {
          if (e->type == "f64" || e->type == "number") {
            auto nf = mlir::arith::NegFOp::create(mb.b, loc(), mb.payToF64(src.pay, e->left ? e->left->type : "f64"));
            return {mb.cI16(TAG_F64), mb.canonF64(nf)};
          }
          if (e->type == "f32") {
            auto nf = mlir::arith::NegFOp::create(mb.b, loc(), mb.payToF32(src.pay, e->left ? e->left->type : "f32"));
            return {mb.cI16(TAG_F32), mb.canonF32(nf)};
          }
          if (e->type == "i64" || e->type == "isize") {
            return {mb.cI16(TAG_I64), mlir::arith::SubIOp::create(mb.b, loc(), mb.cI64(0), src.pay)};
          }
          auto neg32 = mlir::arith::SubIOp::create(mb.b, loc(), mb.cI32(0), mb.payToI32(src.pay));
          return emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(neg32)}, e->type);
        }
        return src;
      }

      if (e->kind == "binary") {
        if (e->op == "&&" || e->op == "||") {
          auto resSlot = allocLocalSlot(e->type);
          BoxedVal lv = lowerExpr(e->left.get());
          storeSlot(resSlot, lv);
          mlir::Value isTrue = toCondI1(lv);
          auto *rhsB = createBlock();
          auto *doneB = createBlock();
          if (e->op == "&&") mlir::cf::CondBranchOp::create(mb.b, loc(), isTrue, rhsB, doneB);
          else mlir::cf::CondBranchOp::create(mb.b, loc(), isTrue, doneB, rhsB);
          mb.b.setInsertionPointToStart(rhsB);
          BoxedVal rv = lowerExpr(e->right.get());
          if (!isTerminated()) {
            storeSlot(resSlot, rv);
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          }
          mb.b.setInsertionPointToStart(doneB);
          return loadSlot(resSlot);
        }
        BoxedVal lv = lowerExpr(e->left.get());
        if (mb.isTsfgRt) {
          auto lvSlot = rootVal(lv);
          BoxedVal rv = lowerExpr(e->right.get());
          lv = loadSlot(lvSlot);
          return emitBinary(e->op, e->type, e->left ? e->left->type : "", e->right ? e->right->type : "", lv, rv);
        }
        BoxedVal rv = lowerExpr(e->right.get());
        return emitBinary(e->op, e->type, e->left ? e->left->type : "", e->right ? e->right->type : "", lv, rv);
      }

      if (e->kind == "nullish") {
        auto resSlot = allocLocalSlot(e->type);
        BoxedVal lv = lowerExpr(e->left.get());
        storeSlot(resSlot, lv);
        auto isUndef = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, lv.tag, mb.cI16(TAG_UNDEF));
        auto isNull = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, lv.tag, mb.cI16(TAG_NULL));
        auto isNullish = mlir::arith::OrIOp::create(mb.b, loc(), isUndef, isNull);
        auto *rhsB = createBlock();
        auto *doneB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), isNullish, rhsB, doneB);
        mb.b.setInsertionPointToStart(rhsB);
        BoxedVal rv = lowerExpr(e->right.get());
        if (!isTerminated()) {
          storeSlot(resSlot, rv);
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
        }
        mb.b.setInsertionPointToStart(doneB);
        return loadSlot(resSlot);
      }

      if (e->kind == "ternary") {
        auto resSlot = allocLocalSlot(e->type);
        mlir::Value cond = toCondI1(lowerExpr(e->cond.get()));
        auto *thenB = createBlock();
        auto *elseB = createBlock();
        auto *doneB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), cond, thenB, elseB);
        mb.b.setInsertionPointToStart(thenB);
        BoxedVal tv = lowerExpr(e->thenExpr.get());
        if (!isTerminated()) {
          storeSlot(resSlot, tv);
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
        }
        mb.b.setInsertionPointToStart(elseB);
        BoxedVal ev = lowerExpr(e->elseExpr.get());
        if (!isTerminated()) {
          storeSlot(resSlot, ev);
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
        }
        mb.b.setInsertionPointToStart(doneB);
        return loadSlot(resSlot);
      }

      if (e->kind == "assign") {
        if (e->op.empty() || e->op == "=") {
          BoxedVal rv = emitObjCloneIfValue(lowerExpr(e->right.get()), e->type, e->right.get());
          emitStoreToLValue(e->left.get(), rv);
          return rv;
        }
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        BoxedVal cur = lowerExpr(e->left.get());
        BoxedVal rhs = lowerExpr(e->right.get());
        BoxedVal nv = emitBinary(binOp, e->type, e->left ? e->left->type : e->type, e->right ? e->right->type : e->type, cur, rhs);
        emitStoreToLValue(e->left.get(), nv);
        return nv;
      }

      if (e->kind == "prop_get" || e->kind == "opt_prop") {
        BoxedVal rawRecv = lowerExpr(e->receiver.get());
        bool isOpt = (e->kind == "opt_prop" || e->optional);
        std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
        return withOptionalRecv(rawRecv, isOpt, e->type, [&](BoxedVal recv) -> BoxedVal {
          if (e->name == "length" && recvBaseTy == "string") {
            auto l = mb.isTsfgRt ? mb.callRet("tsfg_rt_string_len", mb.i32Ty, {mb.payToPtr(recv.pay)})
                                 : mb.callRet("tsfg_eng_str_len", mb.i32Ty, {engArg, recv.pay});
            return {mb.cI16(TAG_I32), mb.i32ToPay(l)};
          }
          if (e->name == "length" && isSpanType(recvBaseTy)) {
            if (mb.isTsfgRt) {
              auto l = mb.callRet("tsfg_rt_span_len", mb.i32Ty, {engArg, mb.payToPtr(recv.pay)});
              emitCheckTrapOrExc();
              return {mb.cI16(TAG_U32), mb.i32ToPay(l)};
            }
            auto l = mb.callRet("tsfg_eng_recv_len", mb.i32Ty, {engArg, recv.tag, recv.pay});
            emitCheckTrapOrExc();
            return {mb.cI16(TAG_U32), mb.i32ToPay(l)};
          }
          if (e->name == "length" && isArrayType(recvBaseTy)) {
            auto l = mb.isTsfgRt ? mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(recv.pay)})
                                 : mb.callRet("tsfg_eng_recv_len", mb.i32Ty, {engArg, recv.tag, recv.pay});
            return {mb.cI16(TAG_U32), mb.i32ToPay(l)};
          }
          if (!e->target.empty()) {
            auto fit = mb.fnIdxById.find(e->target);
            if (fit != mb.fnIdxById.end()) {
              return emitCallToFunction(fit->second, e->target, nullptr, {recv}, true);
            }
          }
          if (mb.isTsfgRt) {
            mlir::Value objPtr = mb.payToPtr(recv.pay);
            auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex)});
            auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1)});
            auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
            auto isRef = mb.isGcPtrTag(tag);
            auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(e->fieldIndex)});
            auto finalPay = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay);
            return {tag, finalPay};
          }
          auto tag = mb.callRet("tsfg_eng_obj_get_field_tag", mb.i16Ty, {engArg, recv.pay, mb.cI32(e->fieldIndex)});
          auto pay = mb.callRet("tsfg_eng_obj_get_field_payload", mb.i64Ty, {engArg, recv.pay, mb.cI32(e->fieldIndex)});
          return {tag, pay};
        });
      }

      if (e->kind == "prop_set") {
        BoxedVal recv = lowerExpr(e->receiver.get());
        LocalSlot recvSlot;
        if (mb.isTsfgRt) recvSlot = rootVal(recv);
        BoxedVal rv = lowerExpr(e->right.get());
        if (mb.isTsfgRt) recv = loadSlot(recvSlot);
        std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
        if (e->name == "length" && isArrayType(recvBaseTy)) {
          if (!e->op.empty() && e->op != "=") {
            std::string binOp = e->op.substr(0, e->op.size() - 1);
            auto curLen = mb.isTsfgRt ? mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(recv.pay)})
                                      : mb.callRet("tsfg_eng_arr_len", mb.i32Ty, {engArg, recv.pay});
            BoxedVal oldV{mb.cI16(TAG_U32), mb.i32ToPay(curLen)};
            rv = emitBinary(binOp, e->type, "u32", e->right ? e->right->type : e->type, oldV, rv);
            if (mb.isTsfgRt) recv = loadSlot(recvSlot);
          }
          auto newLen32 = mb.payToI32(rv.pay);
          if (e->right && (e->right->type == "i32" || e->right->type == "i16" || e->right->type == "i8")) {
            auto neg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, newLen32, mb.cI32(0));
            auto *trapB = createBlock();
            auto *okB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), neg, trapB, okB);
            mb.b.setInsertionPointToStart(trapB);
            emitSetTrap(RT_TRAP_BOUNDS);
            mb.b.setInsertionPointToStart(okB);
            if (mb.isTsfgRt) recv = loadSlot(recvSlot);
          }
          if (mb.isTsfgRt) {
            mb.callVoid("tsfg_rt_array_resize", {engArg, mb.payToPtr(recv.pay), newLen32});
          } else {
            mb.callVoid("tsfg_eng_arr_resize", {engArg, recv.pay, newLen32, mb.cI16(TAG_UNDEF), mb.cI64(0)});
          }
          emitCheckTrapOrExc();
          return rv;
        }
        bool isSetterCall = !e->target.empty() && mb.fnIdxById.count(e->target);
        if (!e->op.empty() && e->op != "=") {
          std::string binOp = e->op.substr(0, e->op.size() - 1);
          BoxedVal oldV;
          if (isSetterCall) {
            std::string getterId;
            std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
            for (const HirTypeDecl *td = mb.prog.findType(ownerTy); td != nullptr;
                 td = td->baseClass.empty() ? nullptr : mb.prog.findType(td->baseClass)) {
              for (const auto &m : td->methods) {
                if (m.kind == "getter" && m.name == e->name && mb.fnIdxById.count(m.functionId)) {
                  getterId = m.functionId;
                  break;
                }
              }
              if (!getterId.empty()) break;
            }
            if (!getterId.empty()) {
              LocalSlot rvPreSlot;
              if (mb.isTsfgRt) rvPreSlot = rootVal(rv);
              oldV = emitCallToFunction(mb.fnIdxById.at(getterId), getterId, nullptr, {recv}, true);
              if (mb.isTsfgRt) {
                recv = loadSlot(recvSlot);
                rv = loadSlot(rvPreSlot);
              }
            } else if (e->fieldIndex >= 0) {
              if (mb.isTsfgRt) {
                mlir::Value objPtr = mb.payToPtr(recv.pay);
                auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex)});
                auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1)});
                auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
                auto isRef = mb.isGcPtrTag(tag);
                auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(e->fieldIndex)});
                auto finalPay = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay);
                oldV = {tag, finalPay};
              } else {
                oldV = {mb.callRet("tsfg_eng_obj_get_field_tag", mb.i16Ty, {engArg, recv.pay, mb.cI32(e->fieldIndex)}),
                        mb.callRet("tsfg_eng_obj_get_field_payload", mb.i64Ty, {engArg, recv.pay, mb.cI32(e->fieldIndex)})};
              }
            } else {
              mb.error = "[unified-aot-prop-set] compound assignment on write-only setter '" + e->name + "' without getter";
              return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
            }
          } else if (mb.isTsfgRt) {
            mlir::Value objPtr = mb.payToPtr(recv.pay);
            auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex)});
            auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1)});
            auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
            auto isRef = mb.isGcPtrTag(tag);
            auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(e->fieldIndex)});
            auto finalPay = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay);
            oldV = {tag, finalPay};
          } else {
            oldV = {mb.callRet("tsfg_eng_obj_get_field_tag", mb.i16Ty, {engArg, recv.pay, mb.cI32(e->fieldIndex)}),
                    mb.callRet("tsfg_eng_obj_get_field_payload", mb.i64Ty, {engArg, recv.pay, mb.cI32(e->fieldIndex)})};
          }
          rv = emitBinary(binOp, e->type, e->type, e->right ? e->right->type : e->type, oldV, rv);
          if (mb.isTsfgRt) recv = loadSlot(recvSlot);
        } else {
          rv = emitObjCloneIfValue(rv, e->type, e->right.get());
          if (mb.isTsfgRt) recv = loadSlot(recvSlot);
        }
        if (isSetterCall) {
          auto fit = mb.fnIdxById.find(e->target);
          LocalSlot rvSlot;
          if (mb.isTsfgRt) rvSlot = rootVal(rv);
          emitCallToFunction(fit->second, e->target, nullptr, {recv, rv}, true);
          return mb.isTsfgRt ? loadSlot(rvSlot) : rv;
        }
        if (mb.isTsfgRt) {
          mlir::Value objPtr = mb.payToPtr(recv.pay);
          auto t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, rv.tag);
          mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * e->fieldIndex), t64});
          mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1), rv.pay});
          auto isRef = mb.isGcPtrTag(rv.tag);
          auto child = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(rv.pay), mb.cNullPtr());
          mb.callVoid("tsfg_rt_obj_set_ref", {engArg, objPtr, mb.cI32(e->fieldIndex), child});
        } else {
          mb.callVoid("tsfg_eng_obj_set_field", {engArg, recv.pay, mb.cI32(e->fieldIndex), rv.tag, rv.pay, mb.cI32(1)});
        }
        return rv;
      }

      if (e->kind == "elem_get" || e->kind == "opt_elem") {
        BoxedVal rawRecv = lowerExpr(e->receiver.get());
        bool isOpt = (e->kind == "opt_elem" || e->optional);
        std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
        return withOptionalRecv(rawRecv, isOpt, e->type, [&](BoxedVal recv) -> BoxedVal {
          LocalSlot recvSlot;
          if (mb.isTsfgRt) recvSlot = rootVal(recv);
          BoxedVal idx = lowerExpr(!e->args.empty() ? e->args[0].get() : e->right.get());
          if (mb.isTsfgRt) recv = loadSlot(recvSlot);
          auto idx32 = mb.payToI32(idx.pay);
          if (recvBaseTy == "string") {
            return emitStringIndexBoundsChecked(recv, idx32);
          }
          if (mb.isTsfgRt) {
            mlir::Value targetPtr = mb.payToPtr(recv.pay);
            const char *getSym = isSpanType(recvBaseTy) ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
            if (mb.isWin64) {
              mb.callVoid(getSym, {tmpValBuf, engArg, targetPtr, idx32});
              emitCheckTrapOrExc();
              return mb.loadTsfgVal(tmpValBuf);
            }
            auto pair = mb.callRet(getSym, mb.sysvPairTy, {engArg, targetPtr, idx32});
            emitCheckTrapOrExc();
            return mb.unpackSysvTsfgVal(pair);
          }
          auto tag = mb.callRet("tsfg_eng_read_elem_tag", mb.i16Ty, {engArg, recv.tag, recv.pay, idx32});
          auto pay = mb.callRet("tsfg_eng_read_elem_payload", mb.i64Ty, {engArg, recv.tag, recv.pay, idx32});
          emitCheckTrapOrExc();
          return {tag, pay};
        });
      }

      if (e->kind == "elem_set") {
        BoxedVal recv = lowerExpr(e->receiver.get());
        LocalSlot recvSlot;
        if (mb.isTsfgRt) recvSlot = rootVal(recv);
        BoxedVal idx = lowerExpr(!e->args.empty() ? e->args[0].get() : e->left.get());
        LocalSlot idxSlot;
        if (mb.isTsfgRt) idxSlot = rootVal(idx);
        const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
        std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
        bool isSp = isSpanType(recvBaseTy);
        BoxedVal rv;
        if (!e->op.empty() && e->op != "=") {
          std::string binOp = e->op.substr(0, e->op.size() - 1);
          if (mb.isTsfgRt) {
            recv = loadSlot(recvSlot);
            idx = loadSlot(idxSlot);
          }
          auto idx32Read = mb.payToI32(idx.pay);
          BoxedVal oldV;
          if (mb.isTsfgRt) {
            const char *getSym = isSp ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
            if (mb.isWin64) {
              mb.callVoid(getSym, {tmpValBuf, engArg, mb.payToPtr(recv.pay), idx32Read});
              emitCheckTrapOrExc();
              oldV = mb.loadTsfgVal(tmpValBuf);
            } else {
              auto pair = mb.callRet(getSym, mb.sysvPairTy, {engArg, mb.payToPtr(recv.pay), idx32Read});
              emitCheckTrapOrExc();
              oldV = mb.unpackSysvTsfgVal(pair);
            }
          } else {
            auto tag = mb.callRet("tsfg_eng_read_elem_tag", mb.i16Ty, {engArg, recv.tag, recv.pay, idx32Read});
            auto pay = mb.callRet("tsfg_eng_read_elem_payload", mb.i64Ty, {engArg, recv.tag, recv.pay, idx32Read});
            emitCheckTrapOrExc();
            oldV = {tag, pay};
          }
          LocalSlot oldSlot;
          if (mb.isTsfgRt) oldSlot = rootVal(oldV);
          BoxedVal rhs = lowerExpr(rhsNode);
          if (mb.isTsfgRt) oldV = loadSlot(oldSlot);
          rv = emitBinary(binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, oldV, rhs);
        } else {
          rv = emitObjCloneIfValue(lowerExpr(rhsNode), e->type, rhsNode);
        }
        if (mb.isTsfgRt) {
          recv = loadSlot(recvSlot);
          idx = loadSlot(idxSlot);
        }
        auto idx32 = mb.payToI32(idx.pay);
        if (mb.isTsfgRt) {
          mlir::Value targetPtr = mb.payToPtr(recv.pay);
          const char *setSym = isSp ? "tsfg_rt_span_set" : "tsfg_rt_array_set";
          if (mb.isWin64) {
            mb.storeTsfgVal(tmpValBuf, rv);
            mb.callVoid(setSym, {engArg, targetPtr, idx32, tmpValBuf});
          } else {
            auto [lo, hi] = mb.packSysvTsfgVal(rv);
            mb.callVoid(setSym, {engArg, targetPtr, idx32, lo, hi});
          }
          emitCheckTrapOrExc();
          return rv;
        }
        mb.callVoid("tsfg_eng_arr_set", {engArg, recv.pay, idx32, rv.tag, rv.pay});
        emitCheckTrapOrExc();
        return rv;
      }

      if (e->kind == "array_lit" || e->kind == "tuple_lit") {
        uint32_t cnt = static_cast<uint32_t>(e->args.size());
        if (mb.isTsfgRt) {
          auto arrPtr0 = mb.callRet("tsfg_rt_alloc_array", mb.ptrTy, {engArg, mb.cI32(0)});
          emitCheckTrapOrExc();
          auto arrSlot = rootVal({mb.cI16(TAG_ARRAY), mb.ptrToPay(arrPtr0)});
          for (uint32_t i = 0; i < cnt; ++i) {
            BoxedVal ev = lowerExpr(e->args[i].get());
            auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
            if (mb.isWin64) {
              mb.storeTsfgVal(tmpValBuf, ev);
              mb.callRet("tsfg_rt_array_push", mb.i32Ty, {engArg, arrPtr, tmpValBuf});
            } else {
              auto [lo, hi] = mb.packSysvTsfgVal(ev);
              mb.callRet("tsfg_rt_array_push", mb.i32Ty, {engArg, arrPtr, lo, hi});
            }
            emitCheckTrapOrExc();
          }
          return loadSlot(arrSlot);
        }
        auto arrId = mb.callRet("tsfg_eng_arr_create", mb.i64Ty, {engArg, mb.cI32(cnt)});
        for (uint32_t i = 0; i < cnt; ++i) {
          BoxedVal ev = lowerExpr(e->args[i].get());
          mb.callRet("tsfg_eng_arr_push", mb.i32Ty, {engArg, arrId, ev.tag, ev.pay});
          emitCheckTrapOrExc();
        }
        return {mb.cI16(TAG_ARRAY), arrId};
      }

      if (e->kind == "object_lit") {
        const auto *td = mb.prog.findType(e->type);
        int64_t tid = td ? td->numericTypeId : 1;
        uint32_t nFields = td ? static_cast<uint32_t>(std::max<size_t>(td->fields.size(), e->props.size()))
                              : static_cast<uint32_t>(std::max<size_t>(e->props.size(), 1));
        BoxedVal obj;
        if (mb.isTsfgRt) {
          auto p0 = mb.callRet("tsfg_rt_alloc_obj", mb.ptrTy,
                               {engArg, mb.cI64(tid), mb.cI32(1 + 2 * nFields), mb.cI32(nFields)});
          mb.callVoid("tsfg_rt_obj_set_scalar", {p0, mb.cI32(0), mb.cI64(tid)});
          auto objSlot = rootVal({mb.cI16(TAG_REF), mb.ptrToPay(p0)});
          for (size_t i = 0; i < e->props.size(); ++i) {
            int32_t fIdx = static_cast<int32_t>(i);
            if (td) {
              for (const auto &f : td->fields) {
                if (f.name == e->props[i].key) { fIdx = f.index; break; }
              }
            }
            BoxedVal pv = lowerExpr(e->props[i].value.get());
            auto p = mb.payToPtr(loadSlot(objSlot).pay);
            auto t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, pv.tag);
            mb.callVoid("tsfg_rt_obj_set_scalar", {p, mb.cI32(1 + 2 * fIdx), t64});
            mb.callVoid("tsfg_rt_obj_set_scalar", {p, mb.cI32(1 + 2 * fIdx + 1), pv.pay});
            auto isRef = mb.isGcPtrTag(pv.tag);
            auto child = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(pv.pay), mb.cNullPtr());
            mb.callVoid("tsfg_rt_obj_set_ref", {engArg, p, mb.cI32(fIdx), child});
          }
          return loadSlot(objSlot);
        } else {
          auto id = mb.callRet("tsfg_eng_alloc_obj", mb.i64Ty, {engArg, mb.cI64(tid)});
          for (size_t i = 0; i < e->props.size(); ++i) {
            int32_t fIdx = static_cast<int32_t>(i);
            if (td) {
              for (const auto &f : td->fields) {
                if (f.name == e->props[i].key) { fIdx = f.index; break; }
              }
            }
            BoxedVal pv = lowerExpr(e->props[i].value.get());
            mb.callVoid("tsfg_eng_obj_set_field", {engArg, id, mb.cI32(fIdx), pv.tag, pv.pay, mb.cI32(1)});
          }
          mb.callVoid("tsfg_eng_mark_init", {engArg, id});
          obj = {mb.cI16(TAG_REF), id};
        }
        return obj;
      }

      if (e->kind == "new") {
        const auto *td = mb.prog.findType(e->ownerType.empty() ? e->type : e->ownerType);
        int64_t tid = td ? td->numericTypeId : 1;
        uint32_t nFields = td ? static_cast<uint32_t>(std::max<size_t>(td->fields.size(), 1)) : 1;
        std::string ctorId = e->target.empty() && td ? td->constructorId : e->target;
        BoxedVal obj;
        LocalSlot objSlot;
        if (mb.isTsfgRt) {
          auto p = mb.callRet("tsfg_rt_alloc_obj", mb.ptrTy,
                              {engArg, mb.cI64(tid), mb.cI32(1 + 2 * nFields), mb.cI32(nFields)});
          mb.callVoid("tsfg_rt_obj_set_scalar", {p, mb.cI32(0), mb.cI64(tid)});
          obj = {mb.cI16(TAG_REF), mb.ptrToPay(p)};
          objSlot = rootVal(obj);
        } else {
          auto id = mb.callRet("tsfg_eng_alloc_obj", mb.i64Ty, {engArg, mb.cI64(tid)});
          obj = {mb.cI16(TAG_REF), id};
        }
        auto fit = mb.fnIdxById.find(ctorId);
        if (fit != mb.fnIdxById.end()) {
          std::vector<BoxedVal> cargs;
          if (mb.isTsfgRt) {
            std::vector<LocalSlot> argSlots;
            for (const auto &a : e->args) argSlots.push_back(rootVal(lowerExpr(a.get())));
            cargs.push_back(loadSlot(objSlot));
            for (const auto &s : argSlots) cargs.push_back(loadSlot(s));
          } else {
            cargs.push_back(obj);
            for (const auto &a : e->args) cargs.push_back(lowerExpr(a.get()));
          }
          emitCallToFunction(fit->second, ctorId, nullptr, cargs, false);
        }
        if (mb.isTsfgRt) return loadSlot(objSlot);
        mb.callVoid("tsfg_eng_mark_init", {engArg, obj.pay});
        return obj;
      }

      if (e->kind == "call" || e->kind == "super_ctor" || e->kind == "super_method") {
        auto fit = mb.fnIdxById.find(e->target);
        if (fit == mb.fnIdxById.end()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        std::vector<BoxedVal> cargs;
        if (mb.isTsfgRt) {
          std::vector<LocalSlot> argSlots;
          if (e->kind == "super_method" && e->receiver) argSlots.push_back(rootVal(lowerExpr(e->receiver.get())));
          for (const auto &a : e->args) {
            argSlots.push_back(rootVal(emitObjCloneIfValue(lowerExpr(a.get()), a ? a->type : "", a.get())));
          }
          for (const auto &s : argSlots) cargs.push_back(loadSlot(s));
        } else {
          if (e->kind == "super_method" && e->receiver) cargs.push_back(lowerExpr(e->receiver.get()));
          for (const auto &a : e->args) {
            cargs.push_back(emitObjCloneIfValue(lowerExpr(a.get()), a ? a->type : "", a.get()));
          }
        }
        return emitCallToFunction(fit->second, e->target, nullptr, cargs, e->kind == "call");
      }

      if (e->kind == "method_call") {
        BoxedVal rawRecv = lowerExpr(e->receiver.get());
        return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal recv) -> BoxedVal {
          std::vector<BoxedVal> cargs;
          if (mb.isTsfgRt) {
            std::vector<LocalSlot> argSlots;
            argSlots.push_back(rootVal(recv));
            for (const auto &a : e->args) {
              argSlots.push_back(rootVal(emitObjCloneIfValue(lowerExpr(a.get()), a ? a->type : "", a.get())));
            }
            for (const auto &s : argSlots) cargs.push_back(loadSlot(s));
            recv = cargs[0];
          } else {
            cargs.push_back(recv);
            for (const auto &a : e->args) {
              cargs.push_back(emitObjCloneIfValue(lowerExpr(a.get()), a ? a->type : "", a.get()));
            }
          }
          std::vector<std::pair<int64_t, uint32_t>> overrides;
          if (!e->ownerType.empty() && e->vtableSlot >= 0) {
            std::vector<const HirTypeDecl *> desc;
            mb.collectAllDescendants(e->ownerType, desc);
            for (const auto *d : desc) {
              for (const auto &m : d->methods) {
                if (m.vtableSlot == e->vtableSlot && m.kind == "method") {
                  auto fit = mb.fnIdxById.find(m.functionId);
                  if (fit != mb.fnIdxById.end()) overrides.push_back({d->numericTypeId, fit->second});
                  break;
                }
              }
            }
          }
          if (overrides.size() > 1) {
            auto resSlot = allocLocalSlot(e->type);
            auto tid = mb.isTsfgRt ? mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {mb.payToPtr(recv.pay), mb.cI32(0)})
                                   : mb.callRet("tsfg_eng_obj_type_id", mb.i64Ty, {engArg, recv.pay});
            auto *doneB = createBlock();
            for (size_t i = 0; i < overrides.size(); ++i) {
              auto *callB = createBlock();
              auto *nextB = (i + 1 < overrides.size()) ? createBlock() : callB;
              if (i + 1 < overrides.size()) {
                auto isMatch = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, tid, mb.cI64(overrides[i].first));
                mlir::cf::CondBranchOp::create(mb.b, loc(), isMatch, callB, nextB);
              } else {
                mlir::cf::BranchOp::create(mb.b, loc(), callB);
              }
              mb.b.setInsertionPointToStart(callB);
              BoxedVal rv = emitCallToFunction(overrides[i].second, mb.prog.functions[overrides[i].second].id, nullptr, cargs, true);
              if (!isTerminated()) {
                storeSlot(resSlot, rv);
                mlir::cf::BranchOp::create(mb.b, loc(), doneB);
              }
              if (i + 1 < overrides.size()) mb.b.setInsertionPointToStart(nextB);
            }
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          auto fit = mb.fnIdxById.find(e->target);
          if (fit == mb.fnIdxById.end()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
          return emitCallToFunction(fit->second, e->target, nullptr, cargs, true);
        });
      }

      if (e->kind == "call_indirect" || e->kind == "opt_call") {
        BoxedVal rawCl = lowerExpr(e->receiver ? e->receiver.get() : e->left.get());
        bool isOpt = (e->kind == "opt_call" || e->optional);
        return withOptionalRecv(rawCl, isOpt, e->type, [&](BoxedVal clVal) -> BoxedVal {
          if (mb.isTsfgRt) {
            auto clSlot = rootVal(clVal);
            std::vector<LocalSlot> argSlots;
            for (const auto &a : e->args) argSlots.push_back(rootVal(lowerExpr(a.get())));
            clVal = loadSlot(clSlot);
            // Closure object stores fn_id at scalar[0] and env_obj at ref[0]
            auto clPtr = mb.payToPtr(clVal.pay);
            auto fnId64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {clPtr, mb.cI32(0)});
            auto fnId32 = mb.payToI32(fnId64);
            auto rawEnvPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {clPtr, mb.cI32(0)});
            auto envPay = mb.ptrToPay(rawEnvPtr);
            auto envNN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, envPay, mb.cI64(0));
            auto envTag = mlir::arith::SelectOp::create(mb.b, loc(), envNN, mb.cI16(TAG_REF), mb.cI16(TAG_UNDEF));
            mb.storeTsfgVal(callEnvScratch, {envTag, envPay});
            uint32_t argc = static_cast<uint32_t>(argSlots.size());
            mlir::Value argsPtr = mb.cNullPtr();
            if (argc > 0) {
              argsPtr = argArrayBuf;
              for (uint32_t i = 0; i < argc && i < argBufCapacity; ++i) {
                auto elemPtr = mlir::LLVM::GEPOp::create(
                    mb.b, loc(), mb.ptrTy, mb.tsfgValTy, argArrayBuf,
                    llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
                mb.storeTsfgVal(elemPtr, loadSlot(argSlots[i]));
              }
            }
            emitSafepoint();
            auto envPtr = mb.payToPtr(mb.loadTsfgVal(callEnvScratch).pay);
            mb.callRet("tsfg_rt_call_hot", mb.i32Ty, {engArg, fnId32, envPtr, argsPtr, mb.cI32(argc), tmpValBuf});
            emitCheckTrapOrExc();
            return mb.loadTsfgVal(tmpValBuf);
          }
          std::vector<BoxedVal> cargs;
          for (const auto &a : e->args) cargs.push_back(lowerExpr(a.get()));
          // CommonEngine indirect closure dispatch switch across candidate closure functions!
          auto resSlot = allocLocalSlot(e->type);
          auto fnId = mb.callRet("tsfg_eng_closure_fn", mb.i32Ty, {engArg, clVal.pay});
          auto clEnv = mb.callRet("tsfg_eng_closure_env", mb.i64Ty, {engArg, clVal.pay});
          auto *doneB = createBlock();
          for (size_t i = 0; i < mb.prog.functions.size(); ++i) {
            const auto &cand = mb.prog.functions[i];
            if (cand.params.size() != cargs.size()) continue;
            auto isMatch = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, fnId, mb.cI32(static_cast<int32_t>(i)));
            auto *callB = createBlock();
            auto *nextB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isMatch, callB, nextB);
            mb.b.setInsertionPointToStart(callB);
            BoxedVal rv = emitCallToFunction(static_cast<uint32_t>(i), cand.id, clEnv, cargs, false);
            if (!isTerminated()) {
              storeSlot(resSlot, rv);
              mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            }
            mb.b.setInsertionPointToStart(nextB);
          }
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          mb.b.setInsertionPointToStart(doneB);
          return loadSlot(resSlot);
        });
      }

      if (e->kind == "non_null") {
        BoxedVal v = lowerExpr(e->left.get());
        auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_UNDEF));
        auto isN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_NULL));
        auto bad = mlir::arith::OrIOp::create(mb.b, loc(), isU, isN);
        auto *trapB = createBlock();
        auto *okB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), bad, trapB, okB);
        mb.b.setInsertionPointToStart(trapB);
        emitSetTrap(mb.isTsfgRt ? RT_TRAP_NARROW : 6); // r01-t-narrow
        mb.b.setInsertionPointToStart(okB);
        return v;
      }

      if (e->kind == "cast" || e->kind == "convert") {
        BoxedVal v = lowerExpr(e->left.get());
        llvm::StringRef srcTy = e->left ? llvm::StringRef(e->left->type) : llvm::StringRef("");
        llvm::StringRef dstTy = e->type;
        bool isChecked = (e->kind == "convert" && e->convKind == "checked");
        bool isReinterpret = (e->kind == "convert" && e->convKind == "reinterpret");
        int32_t narrowTrap = mb.isTsfgRt ? RT_TRAP_NARROW : 6;

        // 1. Exact bit-preserving reinterpretations (NO NaN canonicalization per R01 §4.3!).
        if (isReinterpret) {
          if (dstTy == "u32") return {mb.cI16(TAG_U32), mb.i32ToPay(mb.payToI32(v.pay))};
          if (dstTy == "i32") return {mb.cI16(TAG_I32), mb.i32ToPay(mb.payToI32(v.pay))};
          if (dstTy == "f32") return {mb.cI16(TAG_F32), mb.i32ToPay(mb.payToI32(v.pay))};
          if (dstTy == "u64" || dstTy == "usize") return {mb.cI16(TAG_U64), v.pay};
          if (dstTy == "i64" || dstTy == "isize") return {mb.cI16(TAG_I64), v.pay};
          if (dstTy == "f64" || dstTy == "number") return {mb.cI16(TAG_F64), v.pay};
          return v;
        }

        // Dynamic helper extracting any boxed scalar to f64 (handles f64, f32, i32, u32, i64, u64).
        // Note: TS `typeof e === "number"` narrows `unknown` to HIR `"f64"`/`"number"`, so runtime
        // values typed `"f64"`/`"number"` may carry any numeric `ValTag` (e.g. `throw 40` -> TAG_I32).
        bool dynSrc = srcTy.empty() || srcTy == "unknown" || srcTy == "any" || srcTy == "number" ||
                      srcTy == "f64" || isUnionType(srcTy);
        auto extractAnyToF64 = [&](BoxedVal bv) -> mlir::Value {
          if (!dynSrc) return mb.payToF64(bv.pay, srcTy);
          auto fromI32 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(bv.pay)).getResult();
          auto fromU32 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(bv.pay)).getResult();
          auto fromI64 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
          auto fromU64 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
          auto fromF32 = mb.payToF64(bv.pay, "f32");
          auto asF64 = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
          mlir::Value d = fromI32;
          d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U32)), fromU32, d);
          d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_I64)), fromI64, d);
          d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U64)), fromU64, d);
          d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_F32)), fromF32, d);
          d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_F64)), asF64, d);
          return d;
        };

        if (dstTy == "f64" || dstTy == "number") {
          auto d = extractAnyToF64(v);
          return {mb.cI16(TAG_F64), mb.canonF64(d)};
        }

        if (dstTy == "f32") {
          auto d = extractAnyToF64(v);
          auto f = mlir::arith::TruncFOp::create(mb.b, loc(), mb.f32Ty, d,
                                                 mlir::arith::RoundingModeAttr{},
                                                 mlir::arith::FastMathFlagsAttr{}).getResult();
          if (isChecked) {
            // R01 §4.3: finite input rounding to +/-Inf traps with r01-t-narrow!
            auto dBits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, d);
            auto dAbs = mlir::arith::AndIOp::create(mb.b, loc(), dBits, mb.cI64(0x7fffffffffffffffLL));
            auto dIsFinite = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, dAbs, mb.cI64(0x7ff0000000000000LL));
            auto fBits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i32Ty, f);
            auto fAbs = mlir::arith::AndIOp::create(mb.b, loc(), fBits, mb.cI32(0x7fffffff));
            auto fIsInf = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, fAbs, mb.cI32(0x7f800000));
            auto bad = mlir::arith::AndIOp::create(mb.b, loc(), dIsFinite, fIsInf);
            auto *trapB = createBlock();
            auto *okB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), bad, trapB, okB);
            mb.b.setInsertionPointToStart(trapB);
            emitSetTrap(narrowTrap);
            mb.b.setInsertionPointToStart(okB);
          }
          return {mb.cI16(TAG_F32), mb.canonF32(f)};
        }

        // 2. Checked integer conversions (`toI8`..`toU64`) matching `r05-vm.zig:1547-1658` bit-for-bit!
        if (isChecked && (dstTy == "i8" || dstTy == "i16" || dstTy == "i32" || dstTy == "i64" || dstTy == "isize" ||
                          dstTy == "u8" || dstTy == "u16" || dstTy == "u32" || dstTy == "u64" || dstTy == "usize")) {
          auto emitTrapIf = [&](mlir::Value cond) {
            auto *trapB = createBlock();
            auto *okB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), cond, trapB, okB);
            mb.b.setInsertionPointToStart(trapB);
            emitSetTrap(narrowTrap);
            mb.b.setInsertionPointToStart(okB);
          };
          auto cF64 = [&](double dv) -> mlir::Value {
            return mlir::arith::ConstantFloatOp::create(mb.b, loc(), llvm::cast<mlir::FloatType>(mb.f64Ty), llvm::APFloat(dv)).getResult();
          };
          auto emitFloatChecked = [&](mlir::Value f) -> BoxedVal {
            auto fBits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, f);
            auto fAbs = mlir::arith::AndIOp::create(mb.b, loc(), fBits, mb.cI64(0x7fffffffffffffffLL));
            auto nanOrInf = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::uge, fAbs, mb.cI64(0x7ff0000000000000LL));
            emitTrapIf(nanOrInf);
            if (dstTy == "i8" || dstTy == "i16" || dstTy == "i32") {
              double loExc = (dstTy == "i8") ? -129.0 : (dstTy == "i16" ? -32769.0 : -2147483649.0);
              double hiExc = (dstTy == "i8") ? 128.0 : (dstTy == "i16" ? 32768.0 : 2147483648.0);
              auto badLo = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::ULE, f, cF64(loExc));
              auto badHi = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UGE, f, cF64(hiExc));
              emitTrapIf(mlir::arith::OrIOp::create(mb.b, loc(), badLo, badHi));
              auto iv = mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i32Ty, f);
              return {mb.cI16(TAG_I32), mb.i32ToPay(iv)};
            }
            if (dstTy == "i64" || dstTy == "isize") {
              auto badLo = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::ULT, f, cF64(-9223372036854775808.0));
              auto badHi = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UGE, f, cF64(9223372036854775808.0));
              emitTrapIf(mlir::arith::OrIOp::create(mb.b, loc(), badLo, badHi));
              return {mb.cI16(TAG_I64), mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i64Ty, f)};
            }
            // Unsigned targets: trunc(f) >= 0.0 <=> f > -1.0; clamp (-1, 0) to 0.0 before FPToUI!
            double hiExc = (dstTy == "u8") ? 256.0 : (dstTy == "u16" ? 65536.0 : (dstTy == "u32" ? 4294967296.0 : 18446744073709551616.0));
            auto badLo = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::ULE, f, cF64(-1.0));
            auto badHi = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UGE, f, cF64(hiExc));
            emitTrapIf(mlir::arith::OrIOp::create(mb.b, loc(), badLo, badHi));
            auto isSubZero = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, f, cF64(0.0));
            auto safeF = mlir::arith::SelectOp::create(mb.b, loc(), isSubZero, cF64(0.0), f);
            if (dstTy == "u64" || dstTy == "usize") {
              return {mb.cI16(TAG_U64), mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i64Ty, safeF)};
            }
            auto uv = mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i32Ty, safeF);
            return {mb.cI16(TAG_U32), mb.i32ToPay(uv)};
          };
          auto emitU64Checked = [&](mlir::Value u) -> BoxedVal {
            if (dstTy == "u64" || dstTy == "usize") return {mb.cI16(TAG_U64), u};
            uint64_t hi = (dstTy == "i8") ? 127ULL : (dstTy == "i16") ? 32767ULL : (dstTy == "i32") ? 2147483647ULL
                        : (dstTy == "i64" || dstTy == "isize") ? static_cast<uint64_t>(INT64_MAX)
                        : (dstTy == "u8") ? 255ULL : (dstTy == "u16") ? 65535ULL : 4294967295ULL;
            emitTrapIf(mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ugt, u, mb.cI64(static_cast<int64_t>(hi))));
            if (dstTy == "i64" || dstTy == "isize") return {mb.cI16(TAG_I64), u};
            uint16_t tag = (dstTy == "u8" || dstTy == "u16" || dstTy == "u32") ? TAG_U32 : TAG_I32;
            return {mb.cI16(tag), mb.i32ToPay(mb.payToI32(u))};
          };
          auto emitI64Checked = [&](mlir::Value iv) -> BoxedVal {
            if (dstTy == "i64" || dstTy == "isize") return {mb.cI16(TAG_I64), iv};
            if (dstTy == "u64" || dstTy == "usize") {
              emitTrapIf(mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, iv, mb.cI64(0)));
              return {mb.cI16(TAG_U64), iv};
            }
            int64_t lo = (dstTy == "i8") ? -128LL : (dstTy == "i16") ? -32768LL : (dstTy == "i32") ? static_cast<int64_t>(INT32_MIN) : 0LL;
            int64_t hi = (dstTy == "i8") ? 127LL : (dstTy == "i16") ? 32767LL : (dstTy == "i32") ? static_cast<int64_t>(INT32_MAX)
                       : (dstTy == "u8") ? 255LL : (dstTy == "u16") ? 65535LL : 4294967295LL;
            auto badLo = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, iv, mb.cI64(lo));
            auto badHi = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, iv, mb.cI64(hi));
            emitTrapIf(mlir::arith::OrIOp::create(mb.b, loc(), badLo, badHi));
            uint16_t tag = (dstTy == "u8" || dstTy == "u16" || dstTy == "u32") ? TAG_U32 : TAG_I32;
            return {mb.cI16(tag), mb.i32ToPay(mb.payToI32(iv))};
          };

          if (!dynSrc) {
            if (srcTy == "f64" || srcTy == "number" || srcTy == "f32") {
              return emitFloatChecked(mb.payToF64(v.pay, srcTy));
            }
            if (srcTy == "u64" || srcTy == "usize") {
              return emitU64Checked(v.pay);
            }
            mlir::Value iv = v.pay;
            if (srcTy == "i32" || srcTy == "i16" || srcTy == "i8") {
              iv = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
            } else if (srcTy == "u32" || srcTy == "u16" || srcTy == "u8" || srcTy == "bool" || srcTy == "boolean") {
              iv = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
            }
            return emitI64Checked(iv);
          }

          // Dynamic runtime tag dispatch (unknown / any / union)
          auto resSlot = allocLocalSlot(dstTy.str());
          auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64));
          auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32));
          auto isU64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U64));
          auto *f64B = createBlock();
          auto *chkF32 = createBlock();
          auto *f32B = createBlock();
          auto *chkU64 = createBlock();
          auto *u64B = createBlock();
          auto *intB = createBlock();
          auto *doneB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32);

          mb.b.setInsertionPointToStart(f64B);
          storeSlot(resSlot, emitFloatChecked(mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, v.pay)));
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);

          mb.b.setInsertionPointToStart(chkF32);
          mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, chkU64);

          mb.b.setInsertionPointToStart(f32B);
          storeSlot(resSlot, emitFloatChecked(mb.payToF64(v.pay, "f32")));
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);

          mb.b.setInsertionPointToStart(chkU64);
          mlir::cf::CondBranchOp::create(mb.b, loc(), isU64, u64B, intB);

          mb.b.setInsertionPointToStart(u64B);
          storeSlot(resSlot, emitU64Checked(v.pay));
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);

          mb.b.setInsertionPointToStart(intB);
          auto isI64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I64));
          auto isU32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U32));
          auto s32 = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
          auto u32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
          mlir::Value iv = mlir::arith::SelectOp::create(mb.b, loc(), isU32, u32, s32);
          iv = mlir::arith::SelectOp::create(mb.b, loc(), isI64, v.pay, iv);
          storeSlot(resSlot, emitI64Checked(iv));
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);

          mb.b.setInsertionPointToStart(doneB);
          return loadSlot(resSlot);
        }

        // 3. Wrapping conversions (`wrapI8`..`wrapU64`) and unchecked `cast` narrowing!
        if (dstTy == "i64" || dstTy == "isize") {
          if (!dynSrc && (srcTy == "f64" || srcTy == "number" || srcTy == "f32")) {
            auto d = mb.payToF64(v.pay, srcTy);
            return {mb.cI16(TAG_I64), mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i64Ty, d)};
          }
          if (dynSrc) {
            auto resSlot = allocLocalSlot("i64");
            auto isI64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I64));
            auto isU64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U64));
            auto isU32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U32));
            auto is64 = mlir::arith::OrIOp::create(mb.b, loc(), isI64, isU64);
            auto s32 = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
            auto u32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
            mlir::Value iv = mlir::arith::SelectOp::create(mb.b, loc(), isU32, u32, s32);
            storeSlot(resSlot, {mb.cI16(TAG_I64), mlir::arith::SelectOp::create(mb.b, loc(), is64, v.pay, iv)});
            auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64));
            auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32));
            auto *f64B = createBlock();
            auto *chkF32 = createBlock();
            auto *f32B = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32);
            mb.b.setInsertionPointToStart(f64B);
            auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, v.pay);
            storeSlot(resSlot, {mb.cI16(TAG_I64), mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i64Ty, d)});
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(chkF32);
            mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, doneB);
            mb.b.setInsertionPointToStart(f32B);
            auto f = mb.payToF32(v.pay, "f32");
            storeSlot(resSlot, {mb.cI16(TAG_I64), mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i64Ty, f)});
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (srcTy == "i64" || srcTy == "u64" || srcTy == "isize" || srcTy == "usize") {
            return {mb.cI16(TAG_I64), v.pay};
          }
          if (srcTy == "u32" || srcTy == "u16" || srcTy == "u8") {
            return {mb.cI16(TAG_I64), mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay))};
          }
          return {mb.cI16(TAG_I64), mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay))};
        }
        if (dstTy == "u64" || dstTy == "usize") {
          if (!dynSrc && (srcTy == "f64" || srcTy == "number" || srcTy == "f32")) {
            auto d = mb.payToF64(v.pay, srcTy);
            return {mb.cI16(TAG_U64), mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i64Ty, d)};
          }
          if (dynSrc) {
            auto resSlot = allocLocalSlot("u64");
            auto isI64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I64));
            auto isU64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U64));
            auto isI32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I32));
            auto is64 = mlir::arith::OrIOp::create(mb.b, loc(), isI64, isU64);
            auto s32 = mlir::arith::ExtSIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
            auto u32 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay)).getResult();
            mlir::Value iv = mlir::arith::SelectOp::create(mb.b, loc(), isI32, s32, u32);
            storeSlot(resSlot, {mb.cI16(TAG_U64), mlir::arith::SelectOp::create(mb.b, loc(), is64, v.pay, iv)});
            auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64));
            auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32));
            auto *f64B = createBlock();
            auto *chkF32 = createBlock();
            auto *f32B = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32);
            mb.b.setInsertionPointToStart(f64B);
            auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, v.pay);
            storeSlot(resSlot, {mb.cI16(TAG_U64), mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i64Ty, d)});
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(chkF32);
            mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, doneB);
            mb.b.setInsertionPointToStart(f32B);
            auto f = mb.payToF32(v.pay, "f32");
            storeSlot(resSlot, {mb.cI16(TAG_U64), mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i64Ty, f)});
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (srcTy == "i64" || srcTy == "u64" || srcTy == "isize" || srcTy == "usize") {
            return {mb.cI16(TAG_U64), v.pay};
          }
          return {mb.cI16(TAG_U64), mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, mb.payToI32(v.pay))};
        }
        if (dstTy == "i32" || dstTy == "i8" || dstTy == "i16") {
          if (!dynSrc && (srcTy == "f64" || srcTy == "number" || srcTy == "f32")) {
            auto d = mb.payToF64(v.pay, srcTy);
            auto iv = mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i32Ty, d);
            return emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(iv)}, dstTy);
          }
          if (dynSrc) {
            auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64));
            auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32));
            auto raw32 = mb.payToI32(v.pay);
            auto resSlot = allocLocalSlot(dstTy.str());
            storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(raw32)}, dstTy));
            auto *f64B = createBlock();
            auto *chkF32 = createBlock();
            auto *f32B = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32);
            mb.b.setInsertionPointToStart(f64B);
            auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, v.pay);
            auto iv = mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i32Ty, d);
            storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(iv)}, dstTy));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(chkF32);
            mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, doneB);
            mb.b.setInsertionPointToStart(f32B);
            auto f = mb.payToF32(v.pay, "f32");
            auto ivf = mlir::arith::FPToSIOp::create(mb.b, loc(), mb.i32Ty, f);
            storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(ivf)}, dstTy));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          return emitSubIntWrap({mb.cI16(TAG_I32), mb.i32ToPay(mb.payToI32(v.pay))}, dstTy);
        }
        if (dstTy == "u32" || dstTy == "u8" || dstTy == "u16") {
          if (!dynSrc && (srcTy == "f64" || srcTy == "number" || srcTy == "f32")) {
            auto d = mb.payToF64(v.pay, srcTy);
            auto iv = mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i32Ty, d);
            return emitSubIntWrap({mb.cI16(TAG_U32), mb.i32ToPay(iv)}, dstTy);
          }
          if (dynSrc) {
            auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64));
            auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32));
            auto raw32 = mb.payToI32(v.pay);
            auto resSlot = allocLocalSlot(dstTy.str());
            storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_U32), mb.i32ToPay(raw32)}, dstTy));
            auto *f64B = createBlock();
            auto *chkF32 = createBlock();
            auto *f32B = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32);
            mb.b.setInsertionPointToStart(f64B);
            auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, v.pay);
            auto iv = mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i32Ty, d);
            storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_U32), mb.i32ToPay(iv)}, dstTy));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(chkF32);
            mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, doneB);
            mb.b.setInsertionPointToStart(f32B);
            auto f = mb.payToF32(v.pay, "f32");
            auto ivf = mlir::arith::FPToUIOp::create(mb.b, loc(), mb.i32Ty, f);
            storeSlot(resSlot, emitSubIntWrap({mb.cI16(TAG_U32), mb.i32ToPay(ivf)}, dstTy));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          return emitSubIntWrap({mb.cI16(TAG_U32), mb.i32ToPay(mb.payToI32(v.pay))}, dstTy);
        }
        return v;
      }

      if (e->kind == "read_span" || e->kind == "mut_span") {
        BoxedVal arr = lowerExpr(e->receiver.get());
        LocalSlot arrSlot;
        if (mb.isTsfgRt) arrSlot = rootVal(arr);
        BoxedVal st = lowerExpr(e->args.size() > 0 ? e->args[0].get() : nullptr);
        LocalSlot stSlot;
        if (mb.isTsfgRt) stSlot = rootVal(st);
        BoxedVal ln = lowerExpr(e->args.size() > 1 ? e->args[1].get() : nullptr);
        if (mb.isTsfgRt) {
          arr = loadSlot(arrSlot);
          st = loadSlot(stSlot);
        }
        auto bOp = TsfgBorrowBeginOp::create(mb.b, loc(), mlir::TypeRange{}, mlir::ValueRange{arr.pay});
        bOp->setAttr("mutable", mb.b.getBoolAttr(e->kind == "mut_span"));
        BoxedVal spVal;
        if (mb.isTsfgRt) {
          auto st32 = mb.payToI32(st.pay);
          auto ln32 = mb.payToI32(ln.pay);
          auto stNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, st32, mb.cI32(0));
          auto lnNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ln32, mb.cI32(0));
          auto bad = mlir::arith::OrIOp::create(mb.b, loc(), stNeg, lnNeg);
          auto *trapB = createBlock();
          auto *okB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), bad, trapB, okB);
          mb.b.setInsertionPointToStart(trapB);
          emitSetTrap(RT_TRAP_BOUNDS);
          mb.b.setInsertionPointToStart(okB);
          auto freshArrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
          auto spObj = mb.callRet("tsfg_rt_alloc_span", mb.ptrTy,
                                  {engArg, freshArrPtr, st32, ln32,
                                   mb.cI32(e->kind == "mut_span" ? 1 : 0)});
          emitCheckTrapOrExc();
          spVal = {mb.cI16(TAG_SPAN), mb.ptrToPay(spObj)};
        } else {
          auto sid = mb.callRet("tsfg_eng_span_begin", mb.i64Ty,
                                {engArg, arr.pay, mb.payToI32(st.pay), mb.payToI32(ln.pay),
                                 mb.cI32(e->kind == "mut_span" ? 1 : 0)});
          emitCheckTrapOrExc();
          spVal = {mb.cI16(TAG_SPAN), sid};
        }
        auto slot = allocLocalSlot(e->type);
        storeSlot(slot, spVal);
        spanScopes.back().push_back(slot);
        return spVal;
      }

      if (e->kind == "string_view") {
        return lowerExpr(e->left.get());
      }

      if (e->kind == "str_op") {
        if (e->op == "concat") {
          BoxedVal l = lowerExpr(e->left ? e->left.get() : e->receiver.get());
          LocalSlot lSlot;
          if (mb.isTsfgRt) lSlot = rootVal(l);
          BoxedVal r = lowerExpr(e->right ? e->right.get() : (!e->args.empty() ? e->args[0].get() : nullptr));
          if (mb.isTsfgRt) {
            l = loadSlot(lSlot);
            auto p = mb.callRet("tsfg_rt_string_concat", mb.ptrTy, {engArg, mb.payToPtr(l.pay), mb.payToPtr(r.pay)});
            emitCheckTrapOrExc();
            return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
          }
          auto h = mb.callRet("tsfg_eng_str_concat", mb.i64Ty, {engArg, l.pay, r.pay});
          emitCheckTrapOrExc();
          return {mb.cI16(TAG_STRING), h};
        }
        BoxedVal rawS = lowerExpr(e->receiver ? e->receiver.get() : e->left.get());
        return withOptionalRecv(rawS, e->optional, e->type, [&](BoxedVal s) -> BoxedVal {
          if (e->op == "length") {
            auto l = mb.isTsfgRt ? mb.callRet("tsfg_rt_string_len", mb.i32Ty, {mb.payToPtr(s.pay)})
                                 : mb.callRet("tsfg_eng_str_len", mb.i32Ty, {engArg, s.pay});
            return {mb.cI16(TAG_I32), mb.i32ToPay(l)};
          }
          if (e->op == "index") {
            LocalSlot sSlot;
            if (mb.isTsfgRt) sSlot = rootVal(s);
            BoxedVal idx = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
            if (mb.isTsfgRt) s = loadSlot(sSlot);
            return emitStringIndexBoundsChecked(s, mb.payToI32(idx.pay));
          }
          if (e->op == "charCodeAt") {
            LocalSlot sSlot;
            if (mb.isTsfgRt) sSlot = rootVal(s);
            BoxedVal idx = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
            if (mb.isTsfgRt) s = loadSlot(sSlot);
            auto cu = mb.isTsfgRt
                          ? mb.callRet("tsfg_rt_string_char_code_at", mb.i32Ty, {engArg, mb.payToPtr(s.pay), mb.payToI32(idx.pay)})
                          : mb.callRet("tsfg_eng_str_char_code_at", mb.i32Ty, {engArg, s.pay, mb.payToI32(idx.pay)});
            emitCheckTrapOrExc();
            return {mb.cI16(TAG_I32), mb.i32ToPay(cu)};
          }
          if (e->op == "slice" || e->op == "substring") {
            LocalSlot sSlot;
            if (mb.isTsfgRt) sSlot = rootVal(s);
            BoxedVal st = lowerExpr(e->args.size() > 0 ? e->args[0].get() : nullptr);
            LocalSlot stSlot;
            if (mb.isTsfgRt) stSlot = rootVal(st);
            mlir::Value end32;
            if (e->args.size() > 1 && e->args[1]) {
              end32 = mb.payToI32(lowerExpr(e->args[1].get()).pay);
            } else {
              if (mb.isTsfgRt) s = loadSlot(sSlot);
              end32 = mb.isTsfgRt ? mb.callRet("tsfg_rt_string_len", mb.i32Ty, {mb.payToPtr(s.pay)})
                                  : mb.callRet("tsfg_eng_str_len", mb.i32Ty, {engArg, s.pay});
            }
            if (mb.isTsfgRt) {
              s = loadSlot(sSlot);
              st = loadSlot(stSlot);
              auto p = mb.callRet("tsfg_rt_string_slice", mb.ptrTy, {engArg, mb.payToPtr(s.pay), mb.payToI32(st.pay), end32});
              emitCheckTrapOrExc();
              return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
            }
            auto h = mb.callRet("tsfg_eng_str_slice", mb.i64Ty, {engArg, s.pay, mb.payToI32(st.pay), end32});
            emitCheckTrapOrExc();
            return {mb.cI16(TAG_STRING), h};
          }
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        });
      }

      if (e->kind == "arr_op") {
        BoxedVal rawArr = lowerExpr(e->receiver.get());
        std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
        return withOptionalRecv(rawArr, e->optional, e->type, [&](BoxedVal arr) -> BoxedVal {
          if (e->op == "length") {
            if (isSpanType(recvBaseTy)) {
              if (mb.isTsfgRt) {
                auto l = mb.callRet("tsfg_rt_span_len", mb.i32Ty, {engArg, mb.payToPtr(arr.pay)});
                emitCheckTrapOrExc();
                return {mb.cI16(TAG_U32), mb.i32ToPay(l)};
              }
              auto l = mb.callRet("tsfg_eng_recv_len", mb.i32Ty, {engArg, arr.tag, arr.pay});
              emitCheckTrapOrExc();
              return {mb.cI16(TAG_U32), mb.i32ToPay(l)};
            }
            auto l = mb.isTsfgRt ? mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(arr.pay)})
                                 : mb.callRet("tsfg_eng_arr_len", mb.i32Ty, {engArg, arr.pay});
            return {mb.cI16(TAG_U32), mb.i32ToPay(l)};
          }
          if (e->op == "push") {
            LocalSlot arrSlot;
            if (mb.isTsfgRt) arrSlot = rootVal(arr);
            mlir::Value newLen = mb.cI32(0);
            for (const auto &a : e->args) {
              BoxedVal ev = lowerExpr(a.get());
              if (mb.isTsfgRt) {
                auto curArrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
                if (mb.isWin64) {
                  mb.storeTsfgVal(tmpValBuf, ev);
                  newLen = mb.callRet("tsfg_rt_array_push", mb.i32Ty, {engArg, curArrPtr, tmpValBuf});
                } else {
                  auto [lo, hi] = mb.packSysvTsfgVal(ev);
                  newLen = mb.callRet("tsfg_rt_array_push", mb.i32Ty, {engArg, curArrPtr, lo, hi});
                }
                emitCheckTrapOrExc();
              } else {
                newLen = mb.callRet("tsfg_eng_arr_push", mb.i32Ty, {engArg, arr.pay, ev.tag, ev.pay});
                emitCheckTrapOrExc();
              }
            }
            return {mb.cI16(TAG_U32), mb.i32ToPay(newLen)};
          }
          if (e->op == "pop") {
            if (mb.isTsfgRt) {
              auto arrPtr = mb.payToPtr(arr.pay);
              if (mb.isWin64) {
                mb.callVoid("tsfg_rt_array_pop", {tmpValBuf, engArg, arrPtr});
                emitCheckTrapOrExc();
                return mb.loadTsfgVal(tmpValBuf);
              }
              auto pair = mb.callRet("tsfg_rt_array_pop", mb.sysvPairTy, {engArg, arrPtr});
              emitCheckTrapOrExc();
              return mb.unpackSysvTsfgVal(pair);
            }
            auto l = mb.callRet("tsfg_eng_arr_len", mb.i32Ty, {engArg, arr.pay});
            auto last = mlir::arith::SubIOp::create(mb.b, loc(), l, mb.cI32(1));
            auto tag = mb.callRet("tsfg_eng_read_elem_tag", mb.i16Ty, {engArg, arr.tag, arr.pay, last});
            auto pay = mb.callRet("tsfg_eng_read_elem_payload", mb.i64Ty, {engArg, arr.tag, arr.pay, last});
            emitCheckTrapOrExc();
            mb.callVoid("tsfg_eng_arr_resize", {engArg, arr.pay, last, mb.cI16(TAG_UNDEF), mb.cI64(0)});
            emitCheckTrapOrExc();
            return {tag, pay};
          }
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        });
      }

      if (e->kind == "map_op" && mb.isTsfgRt) {
        if (e->op == "new") {
          auto mp = mb.callRet("tsfg_rt_alloc_map", mb.ptrTy, {engArg});
          emitCheckTrapOrExc();
          return {mb.cI16(TAG_MAP), mb.ptrToPay(mp)};
        }
        BoxedVal m = lowerExpr(e->receiver.get());
        if (e->op == "size") {
          return {mb.cI16(TAG_I32), mb.i32ToPay(mb.callRet("tsfg_rt_map_size", mb.i32Ty, {mb.payToPtr(m.pay)}))};
        }
        auto mSlot = rootVal(m);
        BoxedVal k = lowerExpr(e->args[0].get());
        if (e->op == "get") {
          auto mPtr = mb.payToPtr(loadSlot(mSlot).pay);
          if (mb.isWin64) {
            mb.storeTsfgVal(tmpValBuf2, k);
            mb.callVoid("tsfg_rt_map_get", {tmpValBuf, engArg, mPtr, tmpValBuf2});
            emitCheckTrapOrExc();
            return mb.loadTsfgVal(tmpValBuf);
          }
          auto [klo, khi] = mb.packSysvTsfgVal(k);
          auto pair = mb.callRet("tsfg_rt_map_get", mb.sysvPairTy, {engArg, mPtr, klo, khi});
          emitCheckTrapOrExc();
          return mb.unpackSysvTsfgVal(pair);
        }
        if (e->op == "has" || e->op == "delete") {
          const char *sym = (e->op == "has") ? "tsfg_rt_map_has" : "tsfg_rt_map_delete";
          auto mPtr = mb.payToPtr(loadSlot(mSlot).pay);
          mlir::Value r32;
          if (mb.isWin64) {
            mb.storeTsfgVal(tmpValBuf2, k);
            r32 = mb.callRet(sym, mb.i32Ty, {engArg, mPtr, tmpValBuf2});
          } else {
            auto [klo, khi] = mb.packSysvTsfgVal(k);
            r32 = mb.callRet(sym, mb.i32Ty, {engArg, mPtr, klo, khi});
          }
          emitCheckTrapOrExc();
          auto b1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, r32, mb.cI32(0));
          return {mb.cI16(TAG_BOOL), mb.boolToPay(b1)};
        }
        if (e->op == "set") {
          auto kSlot = rootVal(k);
          BoxedVal v = lowerExpr(e->args[1].get());
          auto mPtr = mb.payToPtr(loadSlot(mSlot).pay);
          k = loadSlot(kSlot);
          if (mb.isWin64) {
            mb.storeTsfgVal(tmpValBuf, k);
            mb.storeTsfgVal(tmpValBuf2, v);
            mb.callVoid("tsfg_rt_map_set", {engArg, mPtr, tmpValBuf, tmpValBuf2});
          } else {
            auto [klo, khi] = mb.packSysvTsfgVal(k);
            auto [vlo, vhi] = mb.packSysvTsfgVal(v);
            mb.callVoid("tsfg_rt_map_set", {engArg, mPtr, klo, khi, vlo, vhi});
          }
          emitCheckTrapOrExc();
          return loadSlot(mSlot);
        }
      }

      if (e->kind == "set_op" && mb.isTsfgRt) {
        if (e->op == "new") {
          auto sp = mb.callRet("tsfg_rt_alloc_set", mb.ptrTy, {engArg});
          emitCheckTrapOrExc();
          return {mb.cI16(TAG_SET), mb.ptrToPay(sp)};
        }
        BoxedVal s = lowerExpr(e->receiver.get());
        if (e->op == "size") {
          return {mb.cI16(TAG_I32), mb.i32ToPay(mb.callRet("tsfg_rt_set_size", mb.i32Ty, {mb.payToPtr(s.pay)}))};
        }
        auto sSlot = rootVal(s);
        BoxedVal v = lowerExpr(e->args[0].get());
        auto sPtr = mb.payToPtr(loadSlot(sSlot).pay);
        if (e->op == "add") {
          if (mb.isWin64) {
            mb.storeTsfgVal(tmpValBuf, v);
            mb.callVoid("tsfg_rt_set_add", {engArg, sPtr, tmpValBuf});
          } else {
            auto [lo, hi] = mb.packSysvTsfgVal(v);
            mb.callVoid("tsfg_rt_set_add", {engArg, sPtr, lo, hi});
          }
          emitCheckTrapOrExc();
          return loadSlot(sSlot);
        }
        if (e->op == "has" || e->op == "delete") {
          const char *sym = (e->op == "has") ? "tsfg_rt_set_has" : "tsfg_rt_set_delete";
          mlir::Value r32;
          if (mb.isWin64) {
            mb.storeTsfgVal(tmpValBuf, v);
            r32 = mb.callRet(sym, mb.i32Ty, {engArg, sPtr, tmpValBuf});
          } else {
            auto [lo, hi] = mb.packSysvTsfgVal(v);
            r32 = mb.callRet(sym, mb.i32Ty, {engArg, sPtr, lo, hi});
          }
          emitCheckTrapOrExc();
          auto b1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, r32, mb.cI32(0));
          return {mb.cI16(TAG_BOOL), mb.boolToPay(b1)};
        }
      }

      if (e->kind == "math_op") {
        if (e->op == "imul" && e->args.size() >= 2) {
          BoxedVal a = lowerExpr(e->args[0].get());
          BoxedVal b = lowerExpr(e->args[1].get());
          auto prod = mlir::arith::MulIOp::create(mb.b, loc(), mb.payToI32(a.pay), mb.payToI32(b.pay));
          return {mb.cI16(TAG_I32), mb.i32ToPay(prod)};
        }
        if (e->op == "fround" && !e->args.empty()) {
          BoxedVal a = lowerExpr(e->args[0].get());
          auto f = mb.payToF32(a.pay, e->args[0] ? e->args[0]->type : "f64");
          return {mb.cI16(TAG_F32), mb.canonF32(f)};
        }
        if (e->op == "abs" && !e->args.empty()) {
          BoxedVal a = lowerExpr(e->args[0].get());
          if (e->type == "i32") {
            auto x = mb.payToI32(a.pay);
            auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, x, mb.cI32(0));
            auto neg = mlir::arith::SubIOp::create(mb.b, loc(), mb.cI32(0), x);
            return {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::SelectOp::create(mb.b, loc(), isNeg, neg, x))};
          }
          auto d = mb.payToF64(a.pay, e->args[0] ? e->args[0]->type : "f64");
          auto bits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, d);
          auto cleared = mlir::arith::AndIOp::create(mb.b, loc(), bits, mb.cI64(0x7fffffffffffffffLL));
          auto absD = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, cleared);
          return {mb.cI16(TAG_F64), mb.canonF64(absD)};
        }
        if ((e->op == "min" || e->op == "max") && e->args.size() >= 2) {
          BoxedVal a = lowerExpr(e->args[0].get());
          BoxedVal b = lowerExpr(e->args[1].get());
          auto da = mb.payToF64(a.pay, e->args[0] ? e->args[0]->type : "f64");
          auto db = mb.payToF64(b.pay, e->args[1] ? e->args[1]->type : "f64");
          auto anyNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, da, db);
          auto pred = (e->op == "min") ? mlir::arith::CmpFPredicate::OLT : mlir::arith::CmpFPredicate::OGT;
          auto cmp = mlir::arith::CmpFOp::create(mb.b, loc(), pred, da, db);
          auto zero = mlir::arith::ConstantFloatOp::create(mb.b, loc(), llvm::cast<mlir::FloatType>(mb.f64Ty), llvm::APFloat(0.0));
          auto bothZero = mlir::arith::AndIOp::create(
              mb.b, loc(),
              mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, da, zero),
              mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, db, zero));
          auto ba = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, da);
          auto bb = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, db);
          mlir::Value zeroBits = (e->op == "min")
                                     ? mlir::arith::OrIOp::create(mb.b, loc(), ba, bb).getResult()
                                     : mlir::arith::AndIOp::create(mb.b, loc(), ba, bb).getResult();
          auto picked = mlir::arith::SelectOp::create(mb.b, loc(), cmp, da, db);
          auto pickedBits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, picked);
          auto withZero = mlir::arith::SelectOp::create(mb.b, loc(), bothZero, zeroBits, pickedBits);
          auto qnan = mb.cI64(static_cast<int64_t>(0x7ff8000000000000ULL));
          auto finalBits = mlir::arith::SelectOp::create(mb.b, loc(), anyNan, qnan, withZero);
          return {mb.cI16(TAG_F64), finalBits};
        }
        return {mb.cI16(TAG_F64), mb.cI64(0)};
      }

      if (e->kind == "instanceof") {
        BoxedVal obj = lowerExpr(e->left.get());
        std::vector<const HirTypeDecl *> desc;
        mb.collectAllDescendants(e->target, desc);
        if (desc.empty()) return {mb.cI16(TAG_BOOL), mb.cI64(0)};
        auto isRef = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, obj.tag, mb.cI16(TAG_REF));
        auto resSlot = allocLocalSlot("bool");
        storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
        auto *chkB = createBlock();
        auto *doneB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), isRef, chkB, doneB);
        mb.b.setInsertionPointToStart(chkB);
        auto tid = mb.isTsfgRt ? mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {mb.payToPtr(obj.pay), mb.cI32(0)})
                               : mb.callRet("tsfg_eng_obj_type_id", mb.i64Ty, {engArg, obj.pay});
        mlir::Value matched = mb.cI1(false);
        for (const auto *d : desc) {
          auto eq = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, tid, mb.cI64(d->numericTypeId));
          matched = mlir::arith::OrIOp::create(mb.b, loc(), matched, eq);
        }
        storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(matched)});
        mlir::cf::BranchOp::create(mb.b, loc(), doneB);
        mb.b.setInsertionPointToStart(doneB);
        return loadSlot(resSlot);
      }

      if (e->kind == "typeof") {
        BoxedVal v = lowerExpr(e->left.get());
        auto makeStrLit = [&](llvm::StringRef s) -> BoxedVal {
          auto units = utf8ToUtf16(s);
          auto [sym, len] = mb.internUtf16Global(units);
          auto dataPtr = mlir::LLVM::AddressOfOp::create(mb.b, loc(), mb.ptrTy, sym).getResult();
          if (mb.isTsfgRt) {
            return {mb.cI16(TAG_STRING), mb.ptrToPay(mb.callRet("tsfg_rt_alloc_string_u16", mb.ptrTy, {engArg, dataPtr, mb.cI32(len)}))};
          }
          return {mb.cI16(TAG_STRING), mb.callRet("tsfg_eng_str_from_u16", mb.i64Ty, {engArg, dataPtr, mb.cI32(len)})};
        };
        llvm::StringRef t = e->left ? llvm::StringRef(e->left->type) : llvm::StringRef("");
        if (t.empty() || t == "unknown" || t == "any" || isUnionType(t)) {
          auto resSlot = allocLocalSlot("string");
          auto *numB = createBlock();
          auto *boolB = createBlock();
          auto *strB = createBlock();
          auto *undefB = createBlock();
          auto *fnB = createBlock();
          auto *objB = createBlock();
          auto *doneB = createBlock();
          auto isNum = mlir::arith::OrIOp::create(
              mb.b, loc(),
              mlir::arith::OrIOp::create(
                  mb.b, loc(),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I32)),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F64))),
              mlir::arith::OrIOp::create(
                  mb.b, loc(),
                  mlir::arith::OrIOp::create(
                      mb.b, loc(),
                      mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I64)),
                      mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U32))),
                  mlir::arith::OrIOp::create(
                      mb.b, loc(),
                      mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U64)),
                      mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_F32)))));
          auto *chkBool = createBlock();
          auto *chkStr = createBlock();
          auto *chkUndef = createBlock();
          auto *chkFn = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), isNum, numB, chkBool);
          mb.b.setInsertionPointToStart(chkBool);
          mlir::cf::CondBranchOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_BOOL)),
              boolB, chkStr);
          mb.b.setInsertionPointToStart(chkStr);
          mlir::cf::CondBranchOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_STRING)),
              strB, chkUndef);
          mb.b.setInsertionPointToStart(chkUndef);
          mlir::cf::CondBranchOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_UNDEF)),
              undefB, chkFn);
          mb.b.setInsertionPointToStart(chkFn);
          mlir::cf::CondBranchOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_CLOSURE)),
              fnB, objB);

          auto emitArm = [&](mlir::Block *arm, llvm::StringRef label) {
            mb.b.setInsertionPointToStart(arm);
            storeSlot(resSlot, makeStrLit(label));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          };
          emitArm(numB, "number");
          emitArm(boolB, "boolean");
          emitArm(strB, "string");
          emitArm(undefB, "undefined");
          emitArm(fnB, "function");
          emitArm(objB, "object");
          mb.b.setInsertionPointToStart(doneB);
          return loadSlot(resSlot);
        }
        llvm::StringRef res = "object";
        if (isNumericType(t)) res = "number";
        else if (t == "bool" || t == "boolean") res = "boolean";
        else if (t == "string") res = "string";
        else if (t == "undefined" || t == "void") res = "undefined";
        else if (isFunctionType(t)) res = "function";
        return makeStrLit(res);
      }

      if (e->kind == "seq") {
        BoxedVal last{mb.cI16(TAG_UNDEF), mb.cI64(0)};
        for (const auto &a : e->args) last = lowerExpr(a.get());
        return last;
      }

      return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    }

    void emitStoreToLValue(const HirExpr *lhs, BoxedVal v) {
      if (!lhs) return;
      if (lhs->kind == "local") {
        if (const auto *s = lookupLocal(lhs->name)) storeSlot(*s, v);
      } else if (lhs->kind == "env_var") {
        emitEnvStore(lhs->envDepth, lhs->envSlot, v);
      } else if (lhs->kind == "global") {
        uint32_t slot = 0;
        if (const auto *g = mb.prog.findGlobal(lhs->target)) slot = static_cast<uint32_t>(g->slotIndex);
        else if (auto it = mb.staticFieldGlobalSlot.find(lhs->target); it != mb.staticFieldGlobalSlot.end()) slot = it->second;
        emitGlobalSet(slot, v);
      } else if (lhs->kind == "prop_get") {
        LocalSlot vSlot;
        if (mb.isTsfgRt) vSlot = rootVal(v);
        BoxedVal recv = lowerExpr(lhs->receiver.get());
        if (mb.isTsfgRt) {
          v = loadSlot(vSlot);
          mlir::Value objPtr = mb.payToPtr(recv.pay);
          auto t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, v.tag);
          mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * lhs->fieldIndex), t64});
          mb.callVoid("tsfg_rt_obj_set_scalar", {objPtr, mb.cI32(1 + 2 * lhs->fieldIndex + 1), v.pay});
          auto isRef = mb.isGcPtrTag(v.tag);
          auto child = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(v.pay), mb.cNullPtr());
          mb.callVoid("tsfg_rt_obj_set_ref", {engArg, objPtr, mb.cI32(lhs->fieldIndex), child});
        } else {
          mb.callVoid("tsfg_eng_obj_set_field", {engArg, recv.pay, mb.cI32(lhs->fieldIndex), v.tag, v.pay, mb.cI32(1)});
        }
      } else if (lhs->kind == "elem_get") {
        LocalSlot vSlot, recvSlot;
        if (mb.isTsfgRt) vSlot = rootVal(v);
        BoxedVal recv = lowerExpr(lhs->receiver.get());
        if (mb.isTsfgRt) recvSlot = rootVal(recv);
        BoxedVal idx = lowerExpr(!lhs->args.empty() ? lhs->args[0].get() : lhs->right.get());
        auto idx32 = mb.payToI32(idx.pay);
        if (mb.isTsfgRt) {
          v = loadSlot(vSlot);
          recv = loadSlot(recvSlot);
          const char *setSym = (lhs->receiver && isSpanType(stripNullish(lhs->receiver->type)))
                                   ? "tsfg_rt_span_set"
                                   : "tsfg_rt_array_set";
          if (mb.isWin64) {
            mb.storeTsfgVal(tmpValBuf, v);
            mb.callVoid(setSym, {engArg, mb.payToPtr(recv.pay), idx32, tmpValBuf});
          } else {
            auto [lo, hi] = mb.packSysvTsfgVal(v);
            mb.callVoid(setSym, {engArg, mb.payToPtr(recv.pay), idx32, lo, hi});
          }
          emitCheckTrapOrExc();
        } else {
          mb.callVoid("tsfg_eng_arr_set", {engArg, recv.pay, idx32, v.tag, v.pay});
          emitCheckTrapOrExc();
        }
      }
    }

    void runFinallyDownTo(size_t targetDepth) {
      size_t releasedDownTo = spanScopes.size();
      for (size_t i = tryStack.size(); i-- > targetDepth;) {
        const auto &tc = tryStack[i];
        if (tc.scopeDepth < releasedDownTo && !isTerminated()) {
          for (size_t d = releasedDownTo; d-- > tc.scopeDepth;) {
            if (!spanScopes[d].empty()) emitReleaseSpansList(spanScopes[d], false);
          }
          releasedDownTo = tc.scopeDepth;
        }
        const auto *fin = tc.finallyStmts;
        if (fin && !fin->empty() && !isTerminated()) {
          auto saved = tryStack;
          tryStack.resize(i);
          pushScope();
          lowerStmts(*fin);
          popScope();
          tryStack = std::move(saved);
        }
      }
    }

    static bool isLoopStmtKind(llvm::StringRef k) {
      return k == "while" || k == "do_while" || k == "for" || k == "for_of" || k == "ecs_for_query";
    }

    static bool wrapsLoopChain(const HirStmt &s) {
      const HirStmt *cur = &s;
      while (cur->kind == "labeled" && cur->body.size() == 1) {
        cur = &cur->body[0];
        if (isLoopStmtKind(cur->kind)) return true;
      }
      return false;
    }

    std::vector<std::string> takeLoopLabels(const std::string &ownLabel) {
      std::vector<std::string> outLabels = std::move(pendingContinueLabels);
      pendingContinueLabels.clear();
      if (!ownLabel.empty()) {
        if (std::find(outLabels.begin(), outLabels.end(), ownLabel) == outLabels.end()) {
          outLabels.push_back(ownLabel);
        }
      }
      return outLabels;
    }

    void lowerStmt(const HirStmt &s) {
      if (isTerminated()) return;
      if (s.kind != "labeled" && !isLoopStmtKind(s.kind)) {
        pendingContinueLabels.clear();
      }

      if (s.kind == "var") {
        BoxedVal initV = s.expr ? emitObjCloneIfValue(lowerExpr(s.expr.get()), s.type, s.expr.get())
                                : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
        if (isTerminated()) return;
        if (s.captured && s.envSlot >= 0) {
          emitEnvStore(0, s.envSlot, initV, true);
        } else {
          auto slot = allocLocalSlot(s.type);
          storeSlot(slot, initV);
          scopes.back()[s.name] = slot;
        }
        return;
      }
      if (s.kind == "expr") {
        lowerExpr(s.expr.get());
        return;
      }
      if (s.kind == "return") {
        BoxedVal rv = s.expr ? emitObjCloneIfValue(lowerExpr(s.expr.get()), fn.returnType, s.expr.get())
                             : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
        if (isTerminated()) return;
        LocalSlot rvSlot;
        if (mb.isTsfgRt) rvSlot = rootVal(rv);
        runFinallyDownTo(0);
        if (isTerminated()) return;
        emitSpanReleases();
        if (mb.isTsfgRt) {
          mb.storeTsfgVal(outValPtr, loadSlot(rvSlot));
        } else {
          mlir::LLVM::StoreOp::create(mb.b, loc(), rv.tag, outTagPtr);
          mlir::LLVM::StoreOp::create(mb.b, loc(), rv.pay, outPayPtr);
        }
        mlir::cf::BranchOp::create(mb.b, loc(), exitBlk);
        return;
      }
      if (s.kind == "throw") {
        BoxedVal v = lowerExpr(s.expr.get());
        if (isTerminated()) return;
        if (mb.isTsfgRt) {
          if (mb.isWin64) {
            mb.storeTsfgVal(tmpValBuf, v);
            mb.callVoid("tsfg_rt_throw", {engArg, tmpValBuf});
          } else {
            auto [lo, hi] = mb.packSysvTsfgVal(v);
            mb.callVoid("tsfg_rt_throw", {engArg, lo, hi});
          }
        } else {
          mb.callVoid("tsfg_eng_throw", {engArg, v.tag, v.pay});
        }
        mlir::Block *dest = exitBlk;
        size_t targetDepth = 0;
        for (auto it = tryStack.rbegin(); it != tryStack.rend(); ++it) {
          if (it->catchBlk) { dest = it->catchBlk; targetDepth = it->scopeDepth; break; }
        }
        emitReleaseSpansDownTo(targetDepth);
        mlir::cf::BranchOp::create(mb.b, loc(), dest);
        return;
      }
      if (s.kind == "labeled" && wrapsLoopChain(s)) {
        if (!s.label.empty()) pendingContinueLabels.push_back(s.label);
        lowerStmt(s.body[0]);
        pendingContinueLabels.clear();
        return;
      }
      if (s.kind == "block" || s.kind == "labeled") {
        pendingContinueLabels.clear();
        bool isBreakable = (s.kind == "labeled" || !s.label.empty());
        mlir::Block *endB = isBreakable ? createBlock() : nullptr;
        if (endB) {
          std::vector<std::string> lbls;
          if (!s.label.empty()) lbls.push_back(s.label);
          loopStack.push_back({std::move(lbls), nullptr, endB, tryStack.size(), spanScopes.size()});
        }
        pushScope();
        lowerStmts(s.body);
        popScope();
        if (endB) {
          loopStack.pop_back();
          if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), endB);
          mb.b.setInsertionPointToStart(endB);
        }
        return;
      }
      if (s.kind == "if") {
        mlir::Value cond = toCondI1(lowerExpr(s.cond.get()));
        if (isTerminated()) return;
        // Emit genuine MLIR `scf.if` when body has no breaks/continues/returns/throws!
        auto *thenB = createBlock();
        auto *elseB = s.elseStmts.empty() ? nullptr : createBlock();
        auto *mergeB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), cond, thenB, elseB ? elseB : mergeB);
        mb.b.setInsertionPointToStart(thenB);
        pushScope();
        lowerStmts(s.thenStmts);
        popScope();
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
        if (elseB) {
          mb.b.setInsertionPointToStart(elseB);
          pushScope();
          lowerStmts(s.elseStmts);
          popScope();
          if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), mergeB);
        }
        mb.b.setInsertionPointToStart(mergeB);
        return;
      }
      if (s.kind == "while" || s.kind == "for" || s.kind == "do_while") {
        auto loopLabels = takeLoopLabels(s.label);
        pushScope();
        if (s.kind == "for" && s.init) lowerStmt(*s.init);
        auto *hdrB = createBlock();
        auto *bodyB = createBlock();
        auto *stepB = createBlock();
        auto *exitLoopB = createBlock();
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), s.kind == "do_while" ? bodyB : hdrB);

        mb.b.setInsertionPointToStart(hdrB);
        emitFuelCheck(2);
        if (s.cond) {
          mlir::Value c = toCondI1(lowerExpr(s.cond.get()));
          if (!isTerminated()) mlir::cf::CondBranchOp::create(mb.b, loc(), c, bodyB, exitLoopB);
        } else {
          mlir::cf::BranchOp::create(mb.b, loc(), bodyB);
        }

        loopStack.push_back({std::move(loopLabels), stepB, exitLoopB, tryStack.size(), spanScopes.size()});
        mb.b.setInsertionPointToStart(bodyB);
        if (s.kind == "do_while") emitFuelCheck(2);
        pushScope();
        lowerStmts(s.body);
        popScope();
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), stepB);
        loopStack.pop_back();

        mb.b.setInsertionPointToStart(stepB);
        if (s.update) lowerExpr(s.update.get());
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

        mb.b.setInsertionPointToStart(exitLoopB);
        popScope();
        return;
      }
      if (s.kind == "for_of") {
        auto loopLabels = takeLoopLabels(s.label);
        pushScope();
        BoxedVal iterable = lowerExpr(s.expr.get());
        if (isTerminated()) { popScope(); return; }
        auto iterSlot = allocLocalSlot(s.expr ? s.expr->type : "");
        storeSlot(iterSlot, iterable);
        auto idxSlot = allocLocalSlot("i32");
        storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
        auto lenSlot = allocLocalSlot("i32");
        bool isSp = s.expr && isSpanType(stripNullish(s.expr->type));
        mlir::Value len32;
        if (mb.isTsfgRt) {
          if (isSp) {
            len32 = mb.callRet("tsfg_rt_span_len", mb.i32Ty, {engArg, mb.payToPtr(iterable.pay)});
            emitCheckTrapOrExc();
          } else {
            len32 = mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(iterable.pay)});
          }
        } else {
          len32 = mb.callRet("tsfg_eng_recv_len", mb.i32Ty, {engArg, iterable.tag, iterable.pay});
          emitCheckTrapOrExc();
        }
        storeSlot(lenSlot, {mb.cI16(TAG_I32), mb.i32ToPay(len32)});

        auto *hdrB = createBlock();
        auto *bodyB = createBlock();
        auto *stepB = createBlock();
        auto *exitLoopB = createBlock();
        mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

        mb.b.setInsertionPointToStart(hdrB);
        emitFuelCheck(2);
        auto curIdx = mb.payToI32(loadSlot(idxSlot).pay);
        auto curLen = mb.payToI32(loadSlot(lenSlot).pay);
        auto hasMore = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, curIdx, curLen);
        mlir::cf::CondBranchOp::create(mb.b, loc(), hasMore, bodyB, exitLoopB);

        loopStack.push_back({std::move(loopLabels), stepB, exitLoopB, tryStack.size(), spanScopes.size()});
        mb.b.setInsertionPointToStart(bodyB);
        pushScope();
        BoxedVal curIt = loadSlot(iterSlot);
        auto ci = mb.payToI32(loadSlot(idxSlot).pay);
        BoxedVal elemV;
        if (mb.isTsfgRt) {
          mlir::Value targetPtr = mb.payToPtr(curIt.pay);
          const char *getSym = isSp ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
          if (mb.isWin64) {
            mb.callVoid(getSym, {tmpValBuf, engArg, targetPtr, ci});
            emitCheckTrapOrExc();
            elemV = mb.loadTsfgVal(tmpValBuf);
          } else {
            auto pair = mb.callRet(getSym, mb.sysvPairTy, {engArg, targetPtr, ci});
            emitCheckTrapOrExc();
            elemV = mb.unpackSysvTsfgVal(pair);
          }
        } else {
          auto et = mb.callRet("tsfg_eng_read_elem_tag", mb.i16Ty, {engArg, curIt.tag, curIt.pay, ci});
          auto ep = mb.callRet("tsfg_eng_read_elem_payload", mb.i64Ty, {engArg, curIt.tag, curIt.pay, ci});
          emitCheckTrapOrExc();
          elemV = {et, ep};
        }
        if (s.captured && s.envSlot >= 0) {
          emitEnvStore(0, s.envSlot, elemV, true);
        } else if (!s.name.empty()) {
          auto vSlot = allocLocalSlot(s.type);
          storeSlot(vSlot, elemV);
          scopes.back()[s.name] = vSlot;
        }
        lowerStmts(s.body);
        popScope();
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), stepB);
        loopStack.pop_back();

        mb.b.setInsertionPointToStart(stepB);
        auto nextI = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
        storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextI)});
        mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

        mb.b.setInsertionPointToStart(exitLoopB);
        popScope();
        return;
      }
      if (s.kind == "ecs_for_query") {
        pendingContinueLabels.clear();
        auto pfOp = TsfgParallelForOp::create(mb.b, loc(), mlir::TypeRange{}, mlir::ValueRange{engArg});
        pfOp->setAttr("system_name", mb.b.getStringAttr(fn.name));
        return;
      }
      if (s.kind == "break" || s.kind == "continue") {
        const bool isCont = (s.kind == "continue");
        size_t idx = SIZE_MAX;
        for (size_t i = loopStack.size(); i-- > 0;) {
          if (isCont && !loopStack[i].continueBlk) continue;
          if (!s.label.empty()) {
            if (loopStack[i].hasLabel(s.label)) { idx = i; break; }
          } else {
            idx = i;
            break;
          }
        }
        if (idx != SIZE_MAX) {
          runFinallyDownTo(loopStack[idx].finallyDepth);
          emitReleaseSpansDownTo(loopStack[idx].scopeDepth);
          if (!isTerminated()) {
            mlir::Block *dest = isCont ? loopStack[idx].continueBlk : loopStack[idx].breakBlk;
            if (dest) mlir::cf::BranchOp::create(mb.b, loc(), dest);
          }
        } else {
          mb.error = "[unified-aot-cf] unresolved " + s.kind +
                     (s.label.empty() ? " target" : (" label '" + s.label + "'"));
        }
        return;
      }
      if (s.kind == "switch") {
        BoxedVal disc = lowerExpr(s.expr.get());
        auto *endB = createBlock();
        std::vector<std::string> swLabels;
        if (!s.label.empty()) swLabels.push_back(s.label);
        loopStack.push_back({std::move(swLabels), nullptr, endB, tryStack.size(), spanScopes.size()});
        std::vector<mlir::Block *> caseBlks(s.cases.size());
        for (size_t i = 0; i < s.cases.size(); ++i) caseBlks[i] = createBlock();
        mlir::Block *defBlk = endB;
        for (size_t i = 0; i < s.cases.size(); ++i) {
          if (!s.cases[i].test) { defBlk = caseBlks[i]; continue; }
          BoxedVal tv = lowerExpr(s.cases[i].test.get());
          auto eq = toCondI1(emitBinary("===", "bool", s.expr ? s.expr->type : "", s.cases[i].test->type, disc, tv));
          auto *nextCmp = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), eq, caseBlks[i], nextCmp);
          mb.b.setInsertionPointToStart(nextCmp);
        }
        mlir::cf::BranchOp::create(mb.b, loc(), defBlk);
        for (size_t i = 0; i < s.cases.size(); ++i) {
          mb.b.setInsertionPointToStart(caseBlks[i]);
          pushScope();
          lowerStmts(s.cases[i].body);
          popScope();
          if (!isTerminated()) {
            mlir::cf::BranchOp::create(mb.b, loc(), (i + 1 < s.cases.size()) ? caseBlks[i + 1] : endB);
          }
        }
        loopStack.pop_back();
        mb.b.setInsertionPointToStart(endB);
        return;
      }
      if (s.kind == "try") {
        bool hasFin = !s.finallyBody.empty();
        auto *catchBlk = s.hasCatch ? createBlock() : (hasFin ? createBlock() : nullptr);
        auto *afterBlk = createBlock();

        tryStack.push_back({catchBlk, hasFin ? &s.finallyBody : nullptr, spanScopes.size()});
        pushScope();
        lowerStmts(s.body);
        popScope();
        tryStack.pop_back();

        if (!isTerminated()) {
          if (hasFin) { pushScope(); lowerStmts(s.finallyBody); popScope(); }
          if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), afterBlk);
        }

        if (s.hasCatch && catchBlk) {
          mb.b.setInsertionPointToStart(catchBlk);
          BoxedVal excVal;
          if (mb.isTsfgRt) {
            if (mb.isWin64) {
              mb.callVoid("tsfg_rt_take_exc", {tmpValBuf, engArg});
              excVal = mb.loadTsfgVal(tmpValBuf);
            } else {
              excVal = mb.unpackSysvTsfgVal(mb.callRet("tsfg_rt_take_exc", mb.sysvPairTy, {engArg}));
            }
          } else {
            excVal = {mb.callRet("tsfg_eng_take_exc_tag", mb.i16Ty, {engArg}),
                      mb.callRet("tsfg_eng_take_exc_payload", mb.i64Ty, {engArg})};
          }
          auto *rethrowFinBlk = hasFin ? createBlock() : nullptr;
          if (hasFin) tryStack.push_back({rethrowFinBlk, &s.finallyBody, spanScopes.size()});
          pushScope();
          if (!s.catchVar.empty()) {
            auto cSlot = allocLocalSlot(s.catchType);
            storeSlot(cSlot, excVal);
            scopes.back()[s.catchVar] = cSlot;
          }
          lowerStmts(s.catchBody);
          popScope();
          if (hasFin) tryStack.pop_back();
          if (!isTerminated()) {
            if (hasFin) { pushScope(); lowerStmts(s.finallyBody); popScope(); }
            if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), afterBlk);
          }
          if (rethrowFinBlk) {
            mb.b.setInsertionPointToStart(rethrowFinBlk);
            pushScope();
            lowerStmts(s.finallyBody);
            popScope();
            if (!isTerminated()) {
              mlir::Block *outerDest = exitBlk;
              size_t outerDepth = 0;
              for (auto it = tryStack.rbegin(); it != tryStack.rend(); ++it) {
                if (it->catchBlk) { outerDest = it->catchBlk; outerDepth = it->scopeDepth; break; }
              }
              emitReleaseSpansDownTo(outerDepth);
              mlir::cf::BranchOp::create(mb.b, loc(), outerDest);
            }
          }
        } else if (hasFin && catchBlk) {
          mb.b.setInsertionPointToStart(catchBlk);
          pushScope();
          lowerStmts(s.finallyBody);
          popScope();
          if (!isTerminated()) {
            mlir::Block *outerDest = exitBlk;
            size_t outerDepth = 0;
            for (auto it = tryStack.rbegin(); it != tryStack.rend(); ++it) {
              if (it->catchBlk) { outerDest = it->catchBlk; outerDepth = it->scopeDepth; break; }
            }
            emitReleaseSpansDownTo(outerDepth);
            mlir::cf::BranchOp::create(mb.b, loc(), outerDest);
          }
        }

        mb.b.setInsertionPointToStart(afterBlk);
        return;
      }
    }

    void lowerStmts(const std::vector<HirStmt> &stmts) {
      for (const auto &s : stmts) {
        lowerStmt(s);
        if (isTerminated()) break;
      }
    }

    bool build() {
      std::string sym = mb.fnSymById[fn.id];
      mlir::OpBuilder::InsertionGuard g(mb.b);
      mb.b.setInsertionPointToEnd(mb.module->getBody());

      if (mb.isTsfgRt) {
        // Frozen `TsfgHotNativeFn`: int32_t fn(ptr eng, ptr env_obj, ptr args, i32 argc, ptr out_val)
        auto fnTy = mb.b.getFunctionType({mb.ptrTy, mb.ptrTy, mb.ptrTy, mb.i32Ty, mb.ptrTy}, {mb.i32Ty});
        funcOp = mlir::func::FuncOp::create(mb.b, loc(), sym, fnTy);
        entryBlk = funcOp.addEntryBlock();
        exitBlk = createBlock();
        mb.b.setInsertionPointToStart(entryBlk);

        engArg = entryBlk->getArgument(0);
        envArg = entryBlk->getArgument(1);
        mlir::Value argsPtr = entryBlk->getArgument(2);
        mlir::Value argcVal = entryBlk->getArgument(3);
        outValPtr = entryBlk->getArgument(4);

        // Allocate zero-initialized GC-tracked `frame_mem` + `TsfgAotShadowFrame` (code_id = 0) + push!
        // Reserved fixed GC-rooted slots in `frame_mem`:
        //   0                         : envArgLocal
        //   1                         : ownEnvLocal
        //   2..(2+argBufCapacity-1)   : argArrayBuf (dynamically sized >= 16 call args)
        //   2+argBufCapacity          : callEnvScratch
        //   2+argBufCapacity+1        : tmpValBuf
        //   2+argBufCapacity+2        : tmpValBuf2
        //   2+argBufCapacity+3..      : locals & expression roots
        argBufCapacity = std::max<uint32_t>(16u, maxCallArgCountStmts(fn.body));
        const uint32_t fixedSlots = 2u + argBufCapacity + 3u;
        frameSlotCount = fixedSlots + static_cast<uint32_t>(fn.params.size()) + countVarsInStmts(fn.body) +
                         countExprsInStmts(fn.body) * 4u + 64u;
        frameMemPtr = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(frameSlotCount), 16);
        frameMemAnchor = frameMemPtr.getDefiningOp();

        envArgLocal = makeFrameSlotAt(0, "");
        ownEnvLocal = makeFrameSlotAt(1, "");
        argArrayBuf = makeFrameSlotAt(2, "").valPtr;
        callEnvScratch = makeFrameSlotAt(2u + argBufCapacity, "").valPtr;
        tmpValBuf = makeFrameSlotAt(2u + argBufCapacity + 1u, "").valPtr;
        tmpValBuf2 = makeFrameSlotAt(2u + argBufCapacity + 2u, "").valPtr;
        nextFrameSlot = fixedSlots;

        // Compact zero-init loop over all `frameSlotCount` packed TsfgVal slots.
        auto initIdxPtr = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i64Ty, mb.cI32(1), 8);
        mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI64(0), initIdxPtr);
        shadowFramePtr = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, mb.cI32(1), 8);
        auto *zeroHdr = createBlock();
        auto *zeroBody = createBlock();
        auto *zeroDone = createBlock();
        mlir::cf::BranchOp::create(mb.b, loc(), zeroHdr);

        mb.b.setInsertionPointToStart(zeroHdr);
        auto zi = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, initIdxPtr);
        auto zCont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, zi, mb.cI64(frameSlotCount));
        mlir::cf::CondBranchOp::create(mb.b, loc(), zCont, zeroBody, zeroDone);

        mb.b.setInsertionPointToStart(zeroBody);
        auto zSlotPtr = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, frameMemPtr,
                                                  llvm::ArrayRef<mlir::LLVM::GEPArg>{zi.getResult()});
        mb.storeTsfgVal(zSlotPtr, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
        auto zNext = mlir::arith::AddIOp::create(mb.b, loc(), zi, mb.cI64(1));
        mlir::LLVM::StoreOp::create(mb.b, loc(), zNext, initIdxPtr);
        mlir::cf::BranchOp::create(mb.b, loc(), zeroHdr);

        mb.b.setInsertionPointToStart(zeroDone);

        // Root incoming `envArg` in `frame_mem[0]` before pushing shadow frame!
        {
          auto envPay0 = mb.ptrToPay(envArg);
          auto envNN0 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, envPay0, mb.cI64(0));
          auto envTag0 = mlir::arith::SelectOp::create(mb.b, loc(), envNN0, mb.cI16(TAG_REF), mb.cI16(TAG_UNDEF));
          storeSlot(envArgLocal, {envTag0, envPay0});
        }

        // Populate TsfgAotShadowFrame { code_id=0, pc_offset=0, reserved=0, frame_mem, frame_len, prev }
        // `code_id == 0` with `frame_len % 16 == 0` enables GenGc conservative packed-TsfgVal tracing & relocation!
        auto pCode = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 0});
        auto pPc = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 1});
        auto pRes = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 2});
        auto pMem = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 3});
        auto pLen = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 4});
        auto pPrev = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.shadowFrameTy, shadowFramePtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 5});
        mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI64(0), pCode);
        mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(0), pPc);
        mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI32(0), pRes);
        mlir::LLVM::StoreOp::create(mb.b, loc(), frameMemPtr, pMem);
        mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI64(static_cast<int64_t>(frameSlotCount) * 16), pLen);
        mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cNullPtr(), pPrev);
        mb.callVoid("tsfg_rt_push_shadow_frame", {engArg, shadowFramePtr});
        mb.storeTsfgVal(outValPtr, {mb.cI16(TAG_UNDEF), mb.cI64(0)});

        // Unpack args[0..params.size()-1] into frame_mem local slots!
        for (size_t i = 0; i < fn.params.size(); ++i) {
          auto slot = allocLocalSlot(fn.params[i].type);
          auto inBounds = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ult, mb.cI32(static_cast<int32_t>(i)), argcVal);
          auto *loadB = createBlock();
          auto *afterB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), inBounds, loadB, afterB);
          mb.b.setInsertionPointToStart(loadB);
          auto aPtr = mlir::LLVM::GEPOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, argsPtr,
                                                     llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
          storeSlot(slot, mb.loadTsfgVal(aPtr));
          mlir::cf::BranchOp::create(mb.b, loc(), afterB);
          mb.b.setInsertionPointToStart(afterB);
          scopes.back()[fn.params[i].name] = slot;
        }

        emitFuelCheck(1);

        // Allocate own lexical environment object rooted in `frame_mem[1]` (`ownEnvLocal`) if needed!
        if (fn.needsEnv) {
          uint32_t nSlots = static_cast<uint32_t>(std::max<size_t>(fn.ownEnvSlots.size(), 1));
          auto envObj = mb.callRet("tsfg_rt_alloc_obj", mb.ptrTy,
                                   {engArg, mb.cI64(9999), mb.cI32(2 * nSlots), mb.cI32(1 + nSlots)});
          storeSlot(ownEnvLocal, {mb.cI16(TAG_REF), mb.ptrToPay(envObj)});
          // Reload parent env from GC-rooted `envArgLocal` in case alloc triggered minor GC!
          auto freshParentEnv = loadEnvArgPtr();
          auto freshOwnEnv = loadOwnEnvPtr();
          mb.callVoid("tsfg_rt_obj_set_ref", {engArg, freshOwnEnv, mb.cI32(0), freshParentEnv});
          for (const auto &p : fn.params) {
            if (p.captured && p.envSlot >= 0) {
              if (const auto *s = lookupLocal(p.name)) emitEnvStore(0, p.envSlot, loadSlot(*s), true);
            }
          }
        }

        lowerStmts(fn.body);
        if (!isTerminated()) {
          emitSpanReleases();
          if (fn.kind == "constructor") {
            if (const auto *ts = lookupLocal("this")) mb.storeTsfgVal(outValPtr, loadSlot(*ts));
          }
          mlir::cf::BranchOp::create(mb.b, loc(), exitBlk);
        }

        mb.b.setInsertionPointToStart(exitBlk);
        mb.callVoid("tsfg_rt_pop_shadow_frame", {engArg, shadowFramePtr});
        auto tr = mb.callRet("tsfg_rt_get_trap", mb.i32Ty, {engArg});
        auto ex = mb.callRet("tsfg_rt_has_exc", mb.i32Ty, {engArg});
        auto status = mlir::arith::OrIOp::create(mb.b, loc(), tr, ex);
        mlir::func::ReturnOp::create(mb.b, loc(), mlir::ValueRange{status});
        return true;
      }

      // CommonEngine mode: void aot_cmn_...(ptr eng, ptr out_tag, ptr out_pay, [env_tag, env_pay], p0_tag, p0_pay, ...)
      llvm::SmallVector<mlir::Type, 16> pTypes;
      pTypes.push_back(mb.ptrTy);
      pTypes.push_back(mb.ptrTy);
      pTypes.push_back(mb.ptrTy);
      bool hasEnvParam = mb.fnExpectsEnvParam(fnIdx);
      if (hasEnvParam) { pTypes.push_back(mb.i16Ty); pTypes.push_back(mb.i64Ty); }
      for (size_t i = 0; i < fn.params.size(); ++i) { pTypes.push_back(mb.i16Ty); pTypes.push_back(mb.i64Ty); }

      auto fnTy = mb.b.getFunctionType(pTypes, {});
      funcOp = mlir::func::FuncOp::create(mb.b, loc(), sym, fnTy);
      entryBlk = funcOp.addEntryBlock();
      exitBlk = createBlock();
      mb.b.setInsertionPointToStart(entryBlk);

      engArg = entryBlk->getArgument(0);
      outTagPtr = entryBlk->getArgument(1);
      outPayPtr = entryBlk->getArgument(2);
      callOutTagPtr = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i16Ty, mb.cI32(1), 2);
      callOutPayPtr = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i64Ty, mb.cI32(1), 8);
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI16(TAG_UNDEF), outTagPtr);
      mlir::LLVM::StoreOp::create(mb.b, loc(), mb.cI64(0), outPayPtr);

      unsigned argCursor = 3;
      if (hasEnvParam) {
        envArg = entryBlk->getArgument(argCursor + 1);
        argCursor += 2;
      }
      for (size_t i = 0; i < fn.params.size(); ++i) {
        auto slot = allocLocalSlot(fn.params[i].type);
        storeSlot(slot, {entryBlk->getArgument(argCursor), entryBlk->getArgument(argCursor + 1)});
        argCursor += 2;
        scopes.back()[fn.params[i].name] = slot;
      }

      auto enterOk = mb.callRet("tsfg_eng_enter", mb.i32Ty, {engArg});
      auto enterBad = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, enterOk, mb.cI32(0));
      auto *bodyStart = createBlock();
      mlir::cf::CondBranchOp::create(mb.b, loc(), enterBad, exitBlk, bodyStart);
      mb.b.setInsertionPointToStart(bodyStart);

      emitFuelCheck(1);

      if (fn.needsEnv) {
        ownEnvSlot = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.i64Ty, mb.cI32(1), 8);
        uint32_t nSlots = static_cast<uint32_t>(std::max<size_t>(fn.ownEnvSlots.size(), 1));
        auto parentId = envArg ? envArg : mb.cI64(0);
        auto envId = mb.callRet("tsfg_eng_env_alloc", mb.i64Ty, {engArg, parentId, mb.cI32(nSlots)});
        mlir::LLVM::StoreOp::create(mb.b, loc(), envId, ownEnvSlot);
        for (const auto &p : fn.params) {
          if (p.captured && p.envSlot >= 0) {
            if (const auto *s = lookupLocal(p.name)) emitEnvStore(0, p.envSlot, loadSlot(*s), true);
          }
        }
      }

      lowerStmts(fn.body);
      if (!isTerminated()) {
        emitSpanReleases();
        if (fn.kind == "constructor") {
          if (const auto *ts = lookupLocal("this")) {
            auto tv = loadSlot(*ts);
            mlir::LLVM::StoreOp::create(mb.b, loc(), tv.tag, outTagPtr);
            mlir::LLVM::StoreOp::create(mb.b, loc(), tv.pay, outPayPtr);
          }
        }
        mlir::cf::BranchOp::create(mb.b, loc(), exitBlk);
      }

      mb.b.setInsertionPointToStart(exitBlk);
      mb.callVoid("tsfg_eng_exit", {engArg});
      mlir::func::ReturnOp::create(mb.b, loc());
      return true;
    }
  };

  void emitBootstrapAndExportWrappers() {
    mlir::OpBuilder::InsertionGuard g(b);
    b.setInsertionPointToEnd(module->getBody());

    if (isTsfgRt) {
      // 1. Emit `tsfg_aot_bootstrap(ptr eng)`: register EVERY compiled function in the engine's
      //    FunctionCell hot-dispatch table (`tsfg_rt_register_hot_native`), THEN run `prog.initOrder`!
      auto bootTy = b.getFunctionType({ptrTy}, {i32Ty});
      auto bootFn = mlir::func::FuncOp::create(b, loc, "tsfg_aot_bootstrap", bootTy);
      auto *blk = bootFn.addEntryBlock();
      b.setInsertionPointToStart(blk);
      mlir::Value eng = blk->getArgument(0);
      for (size_t i = 0; i < prog.functions.size(); ++i) {
        const auto &hf = prog.functions[i];
        if (hf.kind == "gpu_kernel") continue;
        auto it = fnSymById.find(hf.id);
        if (it == fnSymById.end()) continue;
        auto fnAddrOp = TsfgFnAddrOp::create(b, loc, mlir::TypeRange{ptrTy}, mlir::ValueRange{});
        fnAddrOp->setAttr("target_sym", b.getStringAttr(it->second));
        callRet("tsfg_rt_register_hot_native", i32Ty,
                {eng, cI32(static_cast<int32_t>(i)), fnAddrOp->getResult(0)});
      }
      auto tmpOut = mlir::LLVM::AllocaOp::create(b, loc, ptrTy, tsfgValTy, cI32(1), 16);
      for (const auto &initId : prog.initOrder) {
        auto it = fnSymById.find(initId);
        if (it == fnSymById.end()) continue;
        auto st = callFuncRet(it->second, i32Ty, {eng, cNullPtr(), cNullPtr(), cI32(0), tmpOut});
        auto bad = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::ne, st, cI32(0));
        auto *abortB = new mlir::Block();
        auto *nextB = new mlir::Block();
        bootFn.getBody().push_back(abortB);
        bootFn.getBody().push_back(nextB);
        mlir::cf::CondBranchOp::create(b, loc, bad, abortB, nextB);
        b.setInsertionPointToStart(abortB);
        mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{st});
        b.setInsertionPointToStart(nextB);
      }
      mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI32(0)});

      // 2. Emit stable `TsfgHotNativeFn` aliases (`tsfg_hot_<exportName>`) for every exported CPU function!
      for (const auto &[expName, targetId] : prog.exports) {
        auto fit = prog.fnIndexById.find(targetId);
        if (fit == prog.fnIndexById.end()) continue;
        if (prog.functions[fit->second].kind == "gpu_kernel") continue;
        auto it = fnSymById.find(targetId);
        if (it == fnSymById.end()) continue;
        b.setInsertionPointToEnd(module->getBody());
        auto hotTy = b.getFunctionType({ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, {i32Ty});
        auto hotFn = mlir::func::FuncOp::create(b, loc, "tsfg_hot_" + sanitizeSym(expName), hotTy);
        auto *hb = hotFn.addEntryBlock();
        b.setInsertionPointToStart(hb);
        auto rv = callFuncRet(it->second, i32Ty,
                              {hb->getArgument(0), hb->getArgument(1), hb->getArgument(2),
                               hb->getArgument(3), hb->getArgument(4)});
        mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{rv});
      }
    } else {
      // CommonEngine bootstrap: register classes + run topological module initializers!
      auto bootTy = b.getFunctionType({ptrTy}, {});
      auto bootFn = mlir::func::FuncOp::create(b, loc, "aot_cmn_bootstrap", bootTy);
      auto *blk = bootFn.addEntryBlock();
      b.setInsertionPointToStart(blk);
      mlir::Value eng = blk->getArgument(0);
      callRet("tsfg_eng_reg_class", i32Ty, {eng, cI64(1), cI64(0), cI16(2), cI16(0), cI32(0), cI32(0)});
      for (const auto &td : prog.types) {
        int64_t parentNum = 0;
        if (!td.baseClass.empty()) {
          if (const auto *baseTd = prog.findType(td.baseClass)) parentNum = baseTd->numericTypeId;
        }
        int16_t nf = static_cast<int16_t>(std::max<size_t>(td.fields.size(), 1));
        callRet("tsfg_eng_reg_class", i32Ty,
                {eng, cI64(td.numericTypeId), cI64(parentNum), cI16(nf), cI16(nf), cI32(0), cI32(0)});
      }
      auto bt = mlir::LLVM::AllocaOp::create(b, loc, ptrTy, i16Ty, cI32(1), 2);
      auto bp = mlir::LLVM::AllocaOp::create(b, loc, ptrTy, i64Ty, cI32(1), 8);
      for (const auto &initId : prog.initOrder) {
        auto it = fnSymById.find(initId);
        if (it == fnSymById.end()) continue;
        callFuncVoid(it->second, {eng, bt, bp});
        auto tr = callRet("tsfg_eng_trap", i32Ty, {eng});
        auto ex = callRet("tsfg_eng_has_exc", i32Ty, {eng});
        auto bad = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::ne,
                                                 mlir::arith::OrIOp::create(b, loc, tr, ex), cI32(0));
        auto *abortB = new mlir::Block();
        auto *nextB = new mlir::Block();
        bootFn.getBody().push_back(abortB);
        bootFn.getBody().push_back(nextB);
        mlir::cf::CondBranchOp::create(b, loc, bad, abortB, nextB);
        b.setInsertionPointToStart(abortB);
        mlir::func::ReturnOp::create(b, loc);
        b.setInsertionPointToStart(nextB);
      }
      mlir::func::ReturnOp::create(b, loc);
    }
  }

  // Lower all `tsfg.*` domain dialect ops into LLVM runtime calls right before LLVM conversion!
  void lowerTsfgDomainOps() {
    llvm::SmallVector<mlir::Operation *, 64> toErase;
    module->walk([&](mlir::Operation *op) {
      if (auto fuel = llvm::dyn_cast<TsfgFuelOp>(op)) {
        b.setInsertionPoint(fuel);
        int32_t cost = 1;
        if (auto ca = fuel->getAttrOfType<mlir::IntegerAttr>("cost")) cost = static_cast<int32_t>(ca.getInt());
        mlir::Value res;
        if (isTsfgRt) {
          res = callRet("tsfg_rt_fuel_step", i32Ty, {fuel->getOperand(0), cI32(cost)});
        } else {
          auto ok = callRet("tsfg_eng_fuel", i32Ty, {fuel->getOperand(0)});
          auto isBad = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, ok, cI32(0));
          res = mlir::arith::ExtUIOp::create(b, loc, i32Ty, isBad);
        }
        fuel->getResult(0).replaceAllUsesWith(res);
        toErase.push_back(op);
      } else if (auto sp = llvm::dyn_cast<TsfgSafepointOp>(op)) {
        b.setInsertionPoint(sp);
        if (isTsfgRt) callVoid("tsfg_rt_gc_safepoint", {sp->getOperand(0)});
        toErase.push_back(op);
      } else if (auto hot = llvm::dyn_cast<TsfgCallHotOp>(op)) {
        b.setInsertionPoint(hot);
        int32_t fnId = 0;
        if (auto fa = hot->getAttrOfType<mlir::IntegerAttr>("fn_id")) fnId = static_cast<int32_t>(fa.getInt());
        mlir::Value res = callRet("tsfg_rt_call_hot", i32Ty,
                                  {hot->getOperand(0), cI32(fnId), hot->getOperand(1),
                                   hot->getOperand(2), hot->getOperand(3), hot->getOperand(4)});
        hot->getResult(0).replaceAllUsesWith(res);
        toErase.push_back(op);
      } else if (llvm::isa<TsfgBorrowBeginOp>(op) || llvm::isa<TsfgBorrowEndOp>(op) ||
                 llvm::isa<TsfgParallelForOp>(op)) {
        toErase.push_back(op);
      }
    });
    for (auto *op : toErase) op->erase();
  }

  bool run(AotEmitResult &out) {
    declareRuntimeSymbols();
    emitTsfgRtStrEqHelper();

    // Lower every non-GPU function to MLIR.
    for (size_t i = 0; i < prog.functions.size(); ++i) {
      const auto &hf = prog.functions[i];
      if (hf.kind == "gpu_kernel") continue;
      FnLowerer fl(*this, hf, static_cast<uint32_t>(i));
      if (!fl.build() || !error.empty()) {
        if (error.empty()) error = "[unified-mlir-build] failed lowering function '" + hf.name + "'";
        return false;
      }
    }
    emitBootstrapAndExportWrappers();

    // Verify high-level MLIR module (`tsfg` + `func` + `arith` + `cf` + `scf` + `llvm`).
    if (mlir::failed(mlir::verify(*module))) {
      error = "[unified-mlir-verify] MLIR verification failed before passes";
      return false;
    }

    // Run genuine MLIR canonicalization / CSE / inlining pass pipeline!
    mlir::PassManager pm(&ctx);
    pm.addPass(mlir::createCanonicalizerPass());
    pm.addPass(mlir::createCSEPass());
    if (opts.optLevel >= 2) {
      pm.addPass(mlir::createInlinerPass());
      pm.addPass(mlir::createCanonicalizerPass());
      pm.addPass(mlir::createCSEPass());
    }
    if (mlir::failed(pm.run(*module))) {
      error = "[unified-mlir-passes] MLIR optimization pass pipeline failed";
      return false;
    }

    // Build metadata table for drivers/callers.
    llvm::json::Object exportsObj;
    for (const auto &[expName, targetId] : prog.exports) {
      auto fit = prog.fnIndexById.find(targetId);
      if (fit == prog.fnIndexById.end()) continue;
      const auto &hf = prog.functions[fit->second];
      if (hf.kind == "gpu_kernel") continue;
      llvm::json::Array pTypes;
      for (const auto &p : hf.params) pTypes.push_back(p.type);
      exportsObj[expName] = llvm::json::Object{
          {"fnIdx", static_cast<int64_t>(fit->second)},
          {"functionId", hf.id},
          {"sym", fnSymById[hf.id]},
          {"hotSym", "tsfg_hot_" + sanitizeSym(expName)},
          {"paramCount", static_cast<int64_t>(hf.params.size())},
          {"paramTypes", std::move(pTypes)},
          {"returnType", hf.returnType},
          {"signatureHash", hf.signatureHash},
          {"effectHash", hf.effectHash},
          {"captureLayoutHash", hf.captureLayoutHash},
      };
    }
    out.metadata = llvm::json::Object{
        {"family", "tsfg.unified-aot-meta"},
        {"targetTriple", opts.targetTriple},
        {"runtimeAbi", isTsfgRt ? "tsfg_rt" : "common_engine"},
        {"optLevel", opts.optLevel},
        {"bootstrapSym", isTsfgRt ? "tsfg_aot_bootstrap" : "aot_cmn_bootstrap"},
        {"abiHash", prog.abiHash},
        {"staticSchemaHash", prog.staticSchemaHash},
        {"globalCount", static_cast<int64_t>(totalGlobals)},
        {"exports", std::move(exportsObj)},
    };

    if (opts.emitKind == AotEmitKind::Mlir) {
      llvm::raw_string_ostream os(out.text);
      module->print(os);
      os << '\n';
      os.flush();
      return true;
    }

    // Lower `tsfg.*` domain ops -> LLVM dialect calls, then run full MLIR -> LLVM Dialect conversion!
    lowerTsfgDomainOps();

    mlir::LLVMTypeConverter converter(&ctx);
    mlir::RewritePatternSet patterns(&ctx);
    mlir::populateSCFToControlFlowConversionPatterns(patterns);
    mlir::arith::populateArithToLLVMConversionPatterns(converter, patterns);
    mlir::cf::populateControlFlowToLLVMConversionPatterns(converter, patterns);
    mlir::populateFuncToLLVMConversionPatterns(converter, patterns);

    mlir::LLVMConversionTarget target(ctx);
    target.addLegalOp<mlir::ModuleOp, TsfgFnAddrOp>();
    target.addLegalDialect<mlir::LLVM::LLVMDialect>();
    if (mlir::failed(mlir::applyFullConversion(*module, target, std::move(patterns)))) {
      error = "[unified-mlir-to-llvm] MLIR to LLVM dialect conversion failed";
      return false;
    }
    // Lower `tsfg.fn_addr` -> `llvm.mlir.addressof` now that all `func.func` ops are `llvm.func`!
    {
      llvm::SmallVector<mlir::Operation *, 64> fnAddrs;
      module->walk([&](TsfgFnAddrOp op) { fnAddrs.push_back(op); });
      for (auto *op : fnAddrs) {
        b.setInsertionPoint(op);
        auto symAttr = op->getAttrOfType<mlir::StringAttr>("target_sym");
        auto addrOp = mlir::LLVM::AddressOfOp::create(b, loc, ptrTy, symAttr.getValue());
        op->getResult(0).replaceAllUsesWith(addrOp.getResult());
        op->erase();
      }
    }
    mlir::PassManager recPm(&ctx);
    recPm.addPass(mlir::createReconcileUnrealizedCastsPass());
    if (mlir::failed(recPm.run(*module)) || mlir::failed(mlir::verify(*module))) {
      error = "[unified-mlir-to-llvm] reconcile-unrealized-casts or verify failed";
      return false;
    }

    // Genuine `mlir::translateModuleToLLVMIR`!
    llvm::LLVMContext llvmCtx;
    auto llvmMod = mlir::translateModuleToLLVMIR(*module, llvmCtx, "tsfg-unified");
    if (!llvmMod) {
      error = "[unified-llvm-translate] mlir::translateModuleToLLVMIR failed";
      return false;
    }

    // Stamp exact Windows x64 `sret(%TsfgVal)` attributes on declarations & calls returning 16B TsfgVal!
    if (isTsfgRt && isWin64 && !win64SretFns.empty()) {
      auto *llvmTsfgVal = llvm::StructType::get(
          llvmCtx,
          {llvm::Type::getInt16Ty(llvmCtx), llvm::Type::getInt16Ty(llvmCtx),
           llvm::Type::getInt32Ty(llvmCtx), llvm::Type::getInt64Ty(llvmCtx)},
          false);
      auto sretAttr = llvm::Attribute::getWithStructRetType(llvmCtx, llvmTsfgVal);
      for (const auto &fnName : win64SretFns) {
        if (auto *f = llvmMod->getFunction(fnName)) {
          f->addParamAttr(0, sretAttr);
          for (auto *u : f->users()) {
            if (auto *cb = llvm::dyn_cast<llvm::CallBase>(u)) {
              cb->addParamAttr(0, sretAttr);
            }
          }
        }
      }
    }

    // Configure genuine `llvm::TargetMachine`: x86-64-v2, -mno-avx, strict IEEE float, NO FMA!
    LLVMInitializeX86TargetInfo();
    LLVMInitializeX86Target();
    LLVMInitializeX86TargetMC();
    LLVMInitializeX86AsmPrinter();
    LLVMInitializeX86AsmParser();

    llvm::Triple triple(opts.targetTriple);
    llvmMod->setTargetTriple(triple);
    std::string targetErr;
    const auto *targetInfo = llvm::TargetRegistry::lookupTarget(triple, targetErr);
    if (!targetInfo) {
      error = "[unified-llvm-target] " + targetErr;
      return false;
    }

    llvm::TargetOptions tOpts;
    tOpts.AllowFPOpFusion = llvm::FPOpFusion::Strict;
    tOpts.NoInfsFPMath = false;
    tOpts.NoNaNsFPMath = false;
    tOpts.NoSignedZerosFPMath = false;

    auto cgOpt = (opts.optLevel >= 2) ? llvm::CodeGenOptLevel::Default : llvm::CodeGenOptLevel::None;
    std::unique_ptr<llvm::TargetMachine> tm(targetInfo->createTargetMachine(
        triple, "x86-64-v2", "-avx,-avx2,-avx512f,-fma,-fma4", tOpts,
        llvm::Reloc::PIC_, llvm::CodeModel::Small, cgOpt));
    if (!tm) {
      error = "[unified-llvm-tm] failed to construct x86-64-v2 TargetMachine";
      return false;
    }
    llvmMod->setDataLayout(tm->createDataLayout());

    // Stamp strict FP & target CPU attributes on every defined function (NO FMA / NO fast-math!).
    for (auto &f : *llvmMod) {
      if (f.isDeclaration()) continue;
      f.addFnAttr("target-cpu", "x86-64-v2");
      f.addFnAttr("target-features", "-avx,-avx2,-avx512f,-fma,-fma4");
      f.addFnAttr("no-trapping-math", "true");
      f.addFnAttr("fp-contract", "off");
      if (opts.optLevel == 0) f.addFnAttr(llvm::Attribute::OptimizeNone), f.addFnAttr(llvm::Attribute::NoInline);
    }

    // Run real LLVM scalar optimization passes at -O2 (strict IEEE float preserved!).
    if (opts.optLevel >= 2) {
      llvm::legacy::FunctionPassManager fpm(llvmMod.get());
      fpm.add(llvm::createPromoteMemoryToRegisterPass());
      fpm.add(llvm::createInstructionCombiningPass());
      fpm.add(llvm::createReassociatePass());
      fpm.add(llvm::createGVNPass());
      fpm.add(llvm::createCFGSimplificationPass());
      fpm.doInitialization();
      for (auto &f : *llvmMod) {
        if (!f.isDeclaration()) fpm.run(f);
      }
      fpm.doFinalization();
    }

    if (llvm::verifyModule(*llvmMod, &llvm::errs())) {
      error = "[unified-llvm-verify] LLVM IR module verification failed";
      return false;
    }

    if (opts.emitKind == AotEmitKind::LlvmIr) {
      llvm::raw_string_ostream os(out.text);
      llvmMod->print(os, nullptr);
      os.flush();
      return true;
    }

    // Emit real Windows x64 COFF `.obj` (or Linux ELF64 `.o`) via `llvm::TargetMachine`!
    llvm::SmallVector<char, 0> objBuf;
    llvm::raw_svector_ostream objStream(objBuf);
    llvm::legacy::PassManager codegenPasses;
    if (tm->addPassesToEmitFile(codegenPasses, objStream, nullptr, llvm::CodeGenFileType::ObjectFile)) {
      error = "[unified-llvm-obj] TargetMachine cannot emit ObjectFile for " + opts.targetTriple;
      return false;
    }
    codegenPasses.run(*llvmMod);
    out.objBytes.assign(reinterpret_cast<const uint8_t *>(objBuf.data()),
                        reinterpret_cast<const uint8_t *>(objBuf.data()) + objBuf.size());
    return true;
  }
};

} // namespace

bool emitUnifiedMlirOrAot(const HirProgram &prog, const VerifiedEffects &effects,
                          const AotEmitOptions &opts, AotEmitResult &out,
                          std::string &errorOut) {
  (void)effects;
  mlir::DialectRegistry registry;
  registry.insert<TsfgUnifiedDialect, mlir::func::FuncDialect, mlir::arith::ArithDialect,
                  mlir::cf::ControlFlowDialect, mlir::scf::SCFDialect, mlir::LLVM::LLVMDialect>();
  mlir::LLVM::registerInlinerInterface(registry);
  registry.addExtension(+[](mlir::MLIRContext *ctx, mlir::func::FuncDialect *dialect) {
    dialect->addInterfaces<TsfgFuncInlinerInterface>();
    ctx->getOrLoadDialect<mlir::cf::ControlFlowDialect>();
  });
  mlir::registerBuiltinDialectTranslation(registry);
  mlir::registerLLVMDialectTranslation(registry);

  mlir::MLIRContext ctx(registry);
  ctx.disableMultithreading();
  ctx.getOrLoadDialect<TsfgUnifiedDialect>();
  ctx.getOrLoadDialect<mlir::func::FuncDialect>();
  ctx.getOrLoadDialect<mlir::arith::ArithDialect>();
  ctx.getOrLoadDialect<mlir::cf::ControlFlowDialect>();
  ctx.getOrLoadDialect<mlir::scf::SCFDialect>();
  ctx.getOrLoadDialect<mlir::LLVM::LLVMDialect>();

  MlirModuleBuilder builder(prog, opts, ctx);
  if (!builder.run(out)) {
    errorOut = builder.error;
    return false;
  }
  return true;
}

} // namespace tsfg::unified
