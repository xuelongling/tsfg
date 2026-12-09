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
  if (t == "f32" || t == "f16") return TAG_F32;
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

std::vector<llvm::StringRef> splitUnionArmsAot(llvm::StringRef t) {
  std::vector<llvm::StringRef> out;
  int depth = 0;
  size_t start = 0;
  for (size_t i = 0; i <= t.size(); ++i) {
    if (i < t.size()) {
      char c = t[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>') {
        if (!(i > 0 && t[i - 1] == '-')) depth--;
      } else if (c == ')' || c == ']') depth--;
      else if (c == '|' && depth == 0) {
        auto part = t.slice(start, i).trim();
        if (!part.empty()) out.push_back(part);
        start = i + 1;
      }
    } else {
      auto part = t.slice(start, i).trim();
      if (!part.empty()) out.push_back(part);
    }
  }
  return out;
}

bool isDynamicTypeAot(llvm::StringRef t) {
  return t.empty() || t == "unknown" || t == "any";
}

bool isTupleTypeAot(llvm::StringRef t) {
  t.consume_front("ro:");
  return t.starts_with("[") && t.ends_with("]");
}

bool isArrayLikeTypeAot(llvm::StringRef t) {
  t.consume_front("ro:");
  return isArrayType(t) || isTupleTypeAot(t);
}

bool isStaticPureArrayAot(llvm::StringRef t) {
  if (isDynamicTypeAot(t) || isUnionType(t)) return false;
  return isArrayLikeTypeAot(t);
}

bool mayContainArrayAot(llvm::StringRef t) {
  if (isDynamicTypeAot(t)) return true;
  for (auto a : splitUnionArmsAot(t)) {
    if (isArrayLikeTypeAot(a) || isDynamicTypeAot(a)) return true;
  }
  return false;
}

bool mayBeNullishAot(llvm::StringRef t) {
  if (isDynamicTypeAot(t)) return true;
  for (auto a : splitUnionArmsAot(t)) {
    if (a == "undefined" || a == "null" || a == "void" || isDynamicTypeAot(a)) return true;
  }
  return false;
}

std::string unwrapArrayElemTypeAot(llvm::StringRef rawType) {
  std::string s = stripNullish(rawType);
  llvm::StringRef t = s;
  t.consume_front("ro:");
  if (t.starts_with("Array<") && t.ends_with(">")) return t.slice(6, t.size() - 1).str();
  if (t.starts_with("ReadonlyArray<") && t.ends_with(">")) return t.slice(14, t.size() - 1).str();
  if (t.ends_with("[]")) return t.drop_back(2).str();
  return "";
}

uint16_t parseFnSigParamCountAot(llvm::StringRef sig, uint16_t fallback) {
  sig = sig.trim();
  if (sig.starts_with("fn(")) {
    int depth = 0;
    size_t closeIdx = llvm::StringRef::npos;
    for (size_t i = 2; i < sig.size(); ++i) {
      char c = sig[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>') {
        if (!(i > 0 && sig[i - 1] == '-')) depth--;
      } else if (c == ')' || c == ']') {
        depth--;
        if (depth == 0 && c == ')') {
          closeIdx = i;
          break;
        }
      }
    }
    if (closeIdx != llvm::StringRef::npos) {
      llvm::StringRef inner = sig.slice(3, closeIdx).trim();
      if (inner.empty()) return 0;
      uint16_t count = 1;
      int d = 0;
      for (size_t i = 0; i < inner.size(); ++i) {
        char c = inner[i];
        if (c == '<' || c == '(' || c == '[') d++;
        else if (c == '>') {
          if (!(i > 0 && inner[i - 1] == '-')) d--;
        } else if (c == ')' || c == ']') d--;
        else if (c == ',' && d == 0) count++;
      }
      return count;
    }
  }
  return fallback;
}

uint16_t resolveCallbackArityAot(const HirExpr *cbExpr, const HirProgram &prog,
                                 uint16_t defaultArity, uint16_t maxArity) {
  uint16_t arity = defaultArity;
  if (cbExpr) {
    if ((cbExpr->kind == "closure" || cbExpr->kind == "fn_ref") && !cbExpr->target.empty()) {
      if (const auto *tfn = prog.findFunction(cbExpr->target)) {
        arity = static_cast<uint16_t>(tfn->params.size());
      }
    } else if (!cbExpr->type.empty()) {
      std::string stripped = stripNullish(cbExpr->type);
      arity = parseFnSigParamCountAot(stripped, defaultArity);
    }
  }
  return std::min<uint16_t>(arity, maxArity);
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
    if ((e->kind == "closure" || e->kind == "fn_ref" || e->kind == "call") && !e->target.empty()) {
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

  int32_t envHopsFromParent(const HirFunction &caller, const std::string &targetParentId) const {
    if (targetParentId.empty()) return -1;
    int32_t hops = 0;
    std::string cur = caller.parentFnId;
    while (!cur.empty()) {
      if (cur == targetParentId) return hops;
      auto cit = prog.fnIndexById.find(cur);
      if (cit == prog.fnIndexById.end()) return -1;
      const HirFunction &cf = prog.functions[cit->second];
      if (cf.needsEnv) hops++;
      cur = cf.parentFnId;
    }
    return -1;
  }

  void computeTransitiveEnvParams() {
    const size_t n = prog.functions.size();
    std::vector<uint32_t> maxOuterDepth(n, 0);
    std::vector<std::vector<size_t>> refs(n);
    for (size_t i = 0; i < n; ++i) {
      const auto &fn = prog.functions[i];
      if (!fn.captures.empty()) maxOuterDepth[i] = 1;
      std::vector<std::string> childIds;
      for (const auto &st : fn.body) scanEnvAndClosuresInStmt(st, maxOuterDepth[i], childIds);
      for (const auto &cid : childIds) {
        auto it = fnIdxById.find(cid);
        if (it != fnIdxById.end()) refs[i].push_back(it->second);
      }
      if (!fn.parentFnId.empty()) {
        auto pit = fnIdxById.find(fn.parentFnId);
        if (pit != fnIdxById.end()) refs[pit->second].push_back(i);
      }
    }
    bool changed = true;
    while (changed) {
      changed = false;
      for (size_t i = 0; i < n; ++i) {
        const auto &caller = prog.functions[i];
        for (size_t c : refs[i]) {
          if (maxOuterDepth[c] == 0) continue;
          const auto &target = prog.functions[c];
          uint32_t needed = 0;
          if (target.parentFnId == caller.id) {
            needed = caller.needsEnv ? (maxOuterDepth[c] - 1u) : maxOuterDepth[c];
          } else {
            int32_t hops = envHopsFromParent(caller, target.parentFnId);
            if (hops < 0) continue;
            needed = static_cast<uint32_t>(hops) + maxOuterDepth[c];
            if (needed > n) needed = static_cast<uint32_t>(n);
          }
          if (needed > maxOuterDepth[i]) {
            maxOuterDepth[i] = needed;
            changed = true;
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
        fnSymById[fn.id] = "tsfg_hot_fn_" + std::to_string(i);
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
      declareExtern("tsfg_rt_obj_type_id", i64Ty, {ptrTy});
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
      declareExtern("tsfg_rt_string_to_case", ptrTy, {ptrTy, ptrTy, i32Ty});
      declareExtern("tsfg_rt_console_write", voidTy, {ptrTy, ptrTy, i32Ty});
      declareExtern("tsfg_rt_string_to_strict_view", i32Ty, {ptrTy, ptrTy, ptrTy});
      declareExtern("tsfg_rt_string_to_lossy_view", ptrTy, {ptrTy, ptrTy});
      declareExtern("tsfg_rt_string_view_byte_len", i32Ty, {ptrTy, ptrTy});
      declareExtern("tsfg_rt_string_view_byte_at", i32Ty, {ptrTy, ptrTy, i32Ty});
      declareExtern("tsfg_rt_map_entries", ptrTy, {ptrTy, ptrTy});
      declareExtern("tsfg_rt_set_values", ptrTy, {ptrTy, ptrTy});
      declareExtern("tsfg_rt_round_f16", f32Ty, {f64Ty});
      declareExtern("tsfg_rt_f16_to_u16_bits", i32Ty, {f32Ty});
      declareExtern("tsfg_rt_u16_bits_to_f16", f32Ty, {i32Ty});
      declareExtern("tsfg_rt_val_to_string_parts", ptrTy, {ptrTy, i16Ty, i64Ty});
      declareExtern("tsfg_rt_alloc_env", ptrTy, {ptrTy, i32Ty, ptrTy});
      declareExtern("tsfg_rt_alloc_closure", ptrTy, {ptrTy, i32Ty, ptrTy});
      declareExtern("tsfg_rt_alloc_map", ptrTy, {ptrTy});
      declareExtern("tsfg_rt_map_size", i32Ty, {ptrTy});
      declareExtern("tsfg_rt_map_clear", voidTy, {ptrTy, ptrTy});
      declareExtern("tsfg_rt_alloc_set", ptrTy, {ptrTy});
      declareExtern("tsfg_rt_set_size", i32Ty, {ptrTy});
      declareExtern("tsfg_rt_set_clear", voidTy, {ptrTy, ptrTy});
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
      declareExtern("tsfg_eng_str_to_case", i64Ty, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_eng_console_write", voidTy, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_eng_str_view_byte_len", i32Ty, {ptrTy, i64Ty});
      declareExtern("tsfg_eng_str_view_byte_at", i32Ty, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_eng_round_f16", f32Ty, {f64Ty});
      declareExtern("tsfg_eng_f16_to_u16_bits", i32Ty, {f32Ty});
      declareExtern("tsfg_eng_u16_bits_to_f16", f32Ty, {i32Ty});
      declareExtern("tsfg_eng_str_char_code_at", i32Ty, {ptrTy, i64Ty, i32Ty});
      declareExtern("tsfg_eng_val_to_string", i64Ty, {ptrTy, i16Ty, i64Ty});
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
    if (tsfgTy == "f32" || tsfgTy == "f16") {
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
    if (tsfgTy == "f32" || tsfgTy == "f16") {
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

  void emitStrictEqHelper() {
    mlir::OpBuilder::InsertionGuard g(b);
    b.setInsertionPointToEnd(module->getBody());
    auto fnTy = b.getFunctionType({ptrTy, i16Ty, i64Ty, i16Ty, i64Ty, i1Ty}, {i1Ty});
    auto eqFn = mlir::func::FuncOp::create(b, loc, "tsfg_strict_eq_helper", fnTy);
    eqFn.setPrivate();
    auto *entry = eqFn.addEntryBlock();
    auto *numBlk = new mlir::Block();
    auto *nonNumBlk = new mlir::Block();
    auto *sameTagBlk = new mlir::Block();
    auto *chkStrBlk = new mlir::Block();
    auto *strBlk = new mlir::Block();
    auto *chkRefBlk = new mlir::Block();
    auto *refBlk = isTsfgRt ? nullptr : new mlir::Block();
    auto *payEqBlk = new mlir::Block();
    auto *retTrueBlk = new mlir::Block();
    auto *retFalseBlk = new mlir::Block();
    eqFn.getBody().push_back(numBlk);
    eqFn.getBody().push_back(nonNumBlk);
    eqFn.getBody().push_back(sameTagBlk);
    eqFn.getBody().push_back(chkStrBlk);
    eqFn.getBody().push_back(strBlk);
    eqFn.getBody().push_back(chkRefBlk);
    if (refBlk) eqFn.getBody().push_back(refBlk);
    eqFn.getBody().push_back(payEqBlk);
    eqFn.getBody().push_back(retTrueBlk);
    eqFn.getBody().push_back(retFalseBlk);

    b.setInsertionPointToStart(entry);
    mlir::Value eng = entry->getArgument(0);
    mlir::Value lt = entry->getArgument(1);
    mlir::Value lp = entry->getArgument(2);
    mlir::Value rt = entry->getArgument(3);
    mlir::Value rp = entry->getArgument(4);
    mlir::Value svz = entry->getArgument(5);

    auto isSmallNum = [&](mlir::Value t) -> mlir::Value {
      auto tI32 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, t, cI16(TAG_I32));
      auto tU32 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, t, cI16(TAG_U32));
      auto tF32 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, t, cI16(TAG_F32));
      auto tF64 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, t, cI16(TAG_F64));
      return mlir::arith::OrIOp::create(b, loc,
                                        mlir::arith::OrIOp::create(b, loc, tI32, tU32),
                                        mlir::arith::OrIOp::create(b, loc, tF32, tF64));
    };
    auto bothNum = mlir::arith::AndIOp::create(b, loc, isSmallNum(lt), isSmallNum(rt));
    mlir::cf::CondBranchOp::create(b, loc, bothNum, numBlk, nonNumBlk);

    b.setInsertionPointToStart(numBlk);
    auto dynNumToF64 = [&](mlir::Value tag, mlir::Value pay) -> mlir::Value {
      auto t32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, pay);
      auto fromI32 = mlir::arith::SIToFPOp::create(b, loc, f64Ty, t32).getResult();
      auto fromU32 = mlir::arith::UIToFPOp::create(b, loc, f64Ty, t32).getResult();
      auto f32v = mlir::arith::BitcastOp::create(b, loc, f32Ty, t32).getResult();
      auto fromF32 = mlir::arith::ExtFOp::create(b, loc, f64Ty, f32v, mlir::arith::FastMathFlagsAttr{}).getResult();
      auto fromF64 = mlir::arith::BitcastOp::create(b, loc, f64Ty, pay).getResult();
      mlir::Value res = fromI32;
      res = mlir::arith::SelectOp::create(
          b, loc, mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_U32)),
          fromU32, res);
      res = mlir::arith::SelectOp::create(
          b, loc, mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_F32)),
          fromF32, res);
      res = mlir::arith::SelectOp::create(
          b, loc, mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, tag, cI16(TAG_F64)),
          fromF64, res);
      return res;
    };
    auto lf = dynNumToF64(lt, lp);
    auto rf = dynNumToF64(rt, rp);
    auto oeq = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::OEQ, lf, rf);
    auto lNan = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::UNO, lf, lf);
    auto rNan = mlir::arith::CmpFOp::create(b, loc, mlir::arith::CmpFPredicate::UNO, rf, rf);
    auto bothNan = mlir::arith::AndIOp::create(b, loc, lNan, rNan);
    auto svzMatch = mlir::arith::AndIOp::create(b, loc, svz, bothNan);
    auto numRes = mlir::arith::OrIOp::create(b, loc, oeq, svzMatch);
    mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{numRes});

    b.setInsertionPointToStart(nonNumBlk);
    auto sameTag = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lt, rt);
    mlir::cf::CondBranchOp::create(b, loc, sameTag, sameTagBlk, retFalseBlk);

    b.setInsertionPointToStart(sameTagBlk);
    auto isU = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lt, cI16(TAG_UNDEF));
    auto isN = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lt, cI16(TAG_NULL));
    auto isNullish = mlir::arith::OrIOp::create(b, loc, isU, isN);
    mlir::cf::CondBranchOp::create(b, loc, isNullish, retTrueBlk, chkStrBlk);

    b.setInsertionPointToStart(chkStrBlk);
    auto isStr = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lt, cI16(TAG_STRING));
    mlir::cf::CondBranchOp::create(b, loc, isStr, strBlk, chkRefBlk);

    b.setInsertionPointToStart(strBlk);
    if (isTsfgRt) {
      auto se = callFuncRet("tsfg_rt_str_eq_helper", i1Ty, {eng, payToPtr(lp), payToPtr(rp)});
      mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{se});
    } else {
      auto eq32 = callRet("tsfg_eng_union_eq", i32Ty, {eng, lt, lp, rt, rp});
      auto eq1 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::ne, eq32, cI32(0));
      mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{eq1});
    }

    b.setInsertionPointToStart(chkRefBlk);
    if (refBlk) {
      auto isRef = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lt, cI16(TAG_REF));
      mlir::cf::CondBranchOp::create(b, loc, isRef, refBlk, payEqBlk);
      b.setInsertionPointToStart(refBlk);
      auto eq32 = callRet("tsfg_eng_union_eq", i32Ty, {eng, lt, lp, rt, rp});
      auto eq1 = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::ne, eq32, cI32(0));
      mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{eq1});
    } else {
      mlir::cf::BranchOp::create(b, loc, payEqBlk);
    }

    b.setInsertionPointToStart(payEqBlk);
    auto payEq = mlir::arith::CmpIOp::create(b, loc, mlir::arith::CmpIPredicate::eq, lp, rp);
    mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{payEq});

    b.setInsertionPointToStart(retTrueBlk);
    mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI1(true)});

    b.setInsertionPointToStart(retFalseBlk);
    mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI1(false)});
  }

  void emitValToStringHelper() {
    mlir::OpBuilder::InsertionGuard g(b);
    b.setInsertionPointToEnd(module->getBody());
    auto fnTy = b.getFunctionType({ptrTy, i16Ty, i64Ty}, {i64Ty});
    auto fn = mlir::func::FuncOp::create(b, loc, "tsfg_val_to_string_helper", fnTy);
    fn.setPrivate();
    fn.setNoInline(true);

    auto *entry = fn.addEntryBlock();
    b.setInsertionPointToStart(entry);
    if (isTsfgRt) {
      auto p = callRet("tsfg_rt_val_to_string_parts", ptrTy,
                       {entry->getArgument(0), entry->getArgument(1), entry->getArgument(2)});
      mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{ptrToPay(p)});
    } else {
      auto s = callRet("tsfg_eng_val_to_string", i64Ty,
                       {entry->getArgument(0), entry->getArgument(1), entry->getArgument(2)});
      mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{s});
    }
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
      if (s.kind == "try" && !s.finallyBody.empty()) c += 2 + 2 * countVarsInStmts(s.finallyBody);
      if (s.freshEnv) c += 2;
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
      if (e->kind == "arr_op") c += 28;
      else if (e->kind == "str_op") c += 16;
      else if (e->kind == "map_op" || e->kind == "set_op") c += 10;
      else if (e->kind == "array_lit" || e->kind == "tuple_lit" || e->kind == "object_lit") c += 2;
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
      c += 3 * countExprsInStmts(s.finallyBody);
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
          emitCheckTrapOrExc();
          return mb.loadTsfgVal(tmpValBuf);
        }
        auto pair = mb.callRet("tsfg_rt_global_get", mb.sysvPairTy, {engArg, mb.cI32(slot)});
        emitCheckTrapOrExc();
        return mb.unpackSysvTsfgVal(pair);
      }
      auto tag = mb.callRet("tsfg_eng_global_get_tag", mb.i16Ty, {engArg, mb.cI32(slot)});
      auto pay = mb.callRet("tsfg_eng_global_get_payload", mb.i64Ty, {engArg, mb.cI32(slot)});
      emitCheckTrapOrExc();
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

    void emitCloneOwnEnv() {
      if (!fn.needsEnv) return;
      uint32_t nSlots = static_cast<uint32_t>(std::max<size_t>(fn.ownEnvSlots.size(), 1));
      if (mb.isTsfgRt) {
        auto parentEnv = loadEnvArgPtr();
        auto newEnv = mb.callRet("tsfg_rt_alloc_env", mb.ptrTy, {engArg, mb.cI32(nSlots), parentEnv});
        emitCheckTrapOrExc();
        auto newEnvSlot = rootVal({mb.cI16(TAG_REF), mb.ptrToPay(newEnv)});
        for (uint32_t k = 0; k < static_cast<uint32_t>(fn.ownEnvSlots.size()); ++k) {
          BoxedVal v = emitEnvLoad(0, static_cast<int32_t>(k));
          auto newEnvPtr = mb.payToPtr(loadSlot(newEnvSlot).pay);
          auto tag64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, v.tag);
          mb.callVoid("tsfg_rt_obj_set_scalar", {newEnvPtr, mb.cI32(2 * static_cast<int32_t>(k)), tag64});
          mb.callVoid("tsfg_rt_obj_set_scalar", {newEnvPtr, mb.cI32(2 * static_cast<int32_t>(k) + 1), v.pay});
          auto isRef = mb.isGcPtrTag(v.tag);
          auto childPtr = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(v.pay), mb.cNullPtr());
          mb.callVoid("tsfg_rt_obj_set_ref", {engArg, newEnvPtr, mb.cI32(1 + static_cast<int32_t>(k)), childPtr});
        }
        storeSlot(ownEnvLocal, loadSlot(newEnvSlot));
        return;
      }
      if (!ownEnvSlot) return;
      auto oldId = mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, ownEnvSlot).getResult();
      auto parentId = mb.callRet("tsfg_eng_env_parent", mb.i64Ty, {engArg, oldId});
      auto newId = mb.callRet("tsfg_eng_env_alloc", mb.i64Ty, {engArg, parentId, mb.cI32(nSlots)});
      for (uint32_t k = 0; k < static_cast<uint32_t>(fn.ownEnvSlots.size()); ++k) {
        auto t = mb.callRet("tsfg_eng_env_load_tag", mb.i16Ty, {engArg, oldId, mb.cI32(k)});
        auto p = mb.callRet("tsfg_eng_env_load_payload", mb.i64Ty, {engArg, oldId, mb.cI32(k)});
        mb.callVoid("tsfg_eng_env_init_admitted", {engArg, newId, mb.cI32(k), t, p});
      }
      mlir::LLVM::StoreOp::create(mb.b, loc(), newId, ownEnvSlot);
    }

    mlir::Value logicalAssignNeedsRhsI1(const std::string &op, BoxedVal cur) {
      if (op == "||=") {
        auto t = toCondI1(cur);
        return mlir::arith::XOrIOp::create(mb.b, loc(), t, mb.cI1(true)).getResult();
      }
      if (op == "&&=") {
        return toCondI1(cur);
      }
      // "??" "="
      auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cur.tag, mb.cI16(TAG_UNDEF));
      auto isN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cur.tag, mb.cI16(TAG_NULL));
      return mlir::arith::OrIOp::create(mb.b, loc(), isU, isN).getResult();
    }

    BoxedVal emitObjCloneIfValue(BoxedVal v, llvm::StringRef type, const HirExpr *srcExpr) {
      if (!isValueType(type, mb.prog) || (srcExpr && srcExpr->kind == "new")) return v;
      if (mb.isTsfgRt) {
        const auto *td = mb.prog.findType(type);
        uint32_t nFields = td ? static_cast<uint32_t>(std::max<size_t>(td->fields.size(), 1)) : 1;
        // Root source object before alloc in case minor GC relocates it!
        auto srcSlot = rootVal(v, type.str());
        mlir::Value srcTid = mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {mb.payToPtr(loadSlot(srcSlot).pay)});
        mlir::Value dstPtr = mb.callRet("tsfg_rt_alloc_obj", mb.ptrTy,
                                        {engArg, srcTid, mb.cI32(1 + 2 * nFields), mb.cI32(nFields)});
        mlir::Value srcPtr = mb.payToPtr(loadSlot(srcSlot).pay);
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
        bool pureL = !isDynamicTypeAot(lhsTy) && !isUnionType(lhsTy);
        bool pureR = !isDynamicTypeAot(rhsTy) && !isUnionType(rhsTy);
        if (pureL && pureR && (lhsTy == "f64" || lhsTy == "number") && (rhsTy == "f64" || rhsTy == "number")) {
          auto lf = mb.payToF64(l.pay, lhsTy);
          auto rf = mb.payToF64(r.pay, rhsTy);
          eqBool = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, lf, rf);
        } else if (pureL && pureR && (lhsTy == "f32" || lhsTy == "f16") && (rhsTy == "f32" || rhsTy == "f16")) {
          auto lf = mb.payToF32(l.pay, lhsTy);
          auto rf = mb.payToF32(r.pay, rhsTy);
          eqBool = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, lf, rf);
        } else if (pureL && pureR &&
                   (((lhsTy == "i32" || lhsTy == "i16" || lhsTy == "i8") &&
                     (rhsTy == "i32" || rhsTy == "i16" || rhsTy == "i8")) ||
                    ((lhsTy == "u32" || lhsTy == "u16" || lhsTy == "u8") &&
                     (rhsTy == "u32" || rhsTy == "u16" || rhsTy == "u8")) ||
                    ((lhsTy == "i64" || lhsTy == "isize") && (rhsTy == "i64" || rhsTy == "isize")) ||
                    ((lhsTy == "u64" || lhsTy == "usize") && (rhsTy == "u64" || rhsTy == "usize")) ||
                    ((lhsTy == "bool" || lhsTy == "boolean") && (rhsTy == "bool" || rhsTy == "boolean")))) {
          auto eqTag = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, l.tag, r.tag);
          auto eqPay = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, l.pay, r.pay);
          eqBool = mlir::arith::AndIOp::create(mb.b, loc(), eqTag, eqPay);
        } else {
          eqBool = mb.callFuncRet("tsfg_strict_eq_helper", mb.i1Ty,
                                  {engArg, l.tag, l.pay, r.tag, r.pay, mb.cI1(false)});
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

      // Strict IEEE f16 (compute in f32 then round to binary16 via runtime helper; zero double-rounding)
      if (opTy == "f16") {
        auto lf = mb.payToF32(l.pay, lhsTy);
        auto rf = mb.payToF32(r.pay, rhsTy);
        auto roundF16 = [&](mlir::Value f32Val) -> BoxedVal {
          auto d = mlir::arith::ExtFOp::create(mb.b, loc(), mb.f64Ty, f32Val, mlir::arith::FastMathFlagsAttr{}).getResult();
          auto r = mb.callRet(mb.isTsfgRt ? "tsfg_rt_round_f16" : "tsfg_eng_round_f16", mb.f32Ty, {d});
          return {mb.cI16(TAG_F32), mb.canonF32(r)};
        };
        if (op == "+") return roundF16(mlir::arith::AddFOp::create(mb.b, loc(), lf, rf));
        if (op == "-") return roundF16(mlir::arith::SubFOp::create(mb.b, loc(), lf, rf));
        if (op == "*") return roundF16(mlir::arith::MulFOp::create(mb.b, loc(), lf, rf));
        if (op == "/") return roundF16(mlir::arith::DivFOp::create(mb.b, loc(), lf, rf));
        if (op == "%") return roundF16(mlir::arith::RemFOp::create(mb.b, loc(), lf, rf));
        if (op == "<") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, lf, rf))};
        if (op == "<=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLE, lf, rf))};
        if (op == ">") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGT, lf, rf))};
        if (op == ">=") return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, lf, rf))};
      }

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
        int32_t shiftWidth = (opTy == "i8" || opTy == "u8") ? 8
                           : (opTy == "i16" || opTy == "u16") ? 16 : 32;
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
          auto chk = mb.callRet("tsfg_rt_shift_check", mb.i32Ty, {engArg, cnt64, mb.cI32(shiftWidth)});
          auto bad = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, chk, mb.cI32(0));
          auto *okB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), bad, exitBlk, okB);
          mb.b.setInsertionPointToStart(okB);
        } else {
          auto widthVal = mb.cI32(shiftWidth);
          auto outOfRange = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::uge, ri, widthVal);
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

    BoxedVal emitMakeStrLit(llvm::StringRef text) {
      auto units = utf8ToUtf16(text);
      auto [sym, len] = mb.internUtf16Global(units);
      mlir::Value dataPtr = (len > 0)
                                ? mlir::LLVM::AddressOfOp::create(mb.b, loc(), mb.ptrTy, sym).getResult()
                                : mb.cNullPtr();
      if (mb.isTsfgRt) {
        auto p = mb.callRet("tsfg_rt_alloc_string_u16", mb.ptrTy, {engArg, dataPtr, mb.cI32(len)});
        emitCheckTrapOrExc();
        return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
      }
      auto h = mb.callRet("tsfg_eng_str_from_u16", mb.i64Ty, {engArg, dataPtr, mb.cI32(len)});
      emitCheckTrapOrExc();
      return {mb.cI16(TAG_STRING), h};
    }

    mlir::Value emitStrLenVal(BoxedVal s) {
      return mb.isTsfgRt ? mb.callRet("tsfg_rt_string_len", mb.i32Ty, {mb.payToPtr(s.pay)})
                         : mb.callRet("tsfg_eng_str_len", mb.i32Ty, {engArg, s.pay});
    }

    mlir::Value emitStrCharCodeAtVal(BoxedVal s, mlir::Value idx32) {
      auto cu = mb.isTsfgRt
                    ? mb.callRet("tsfg_rt_string_char_code_at", mb.i32Ty, {engArg, mb.payToPtr(s.pay), idx32})
                    : mb.callRet("tsfg_eng_str_char_code_at", mb.i32Ty, {engArg, s.pay, idx32});
      emitCheckTrapOrExc();
      return cu;
    }

    BoxedVal emitStrConcatSlots(const LocalSlot &aSlot, const LocalSlot &bSlot) {
      BoxedVal a = loadSlot(aSlot);
      BoxedVal bVal = loadSlot(bSlot);
      if (mb.isTsfgRt) {
        auto p = mb.callRet("tsfg_rt_string_concat", mb.ptrTy,
                            {engArg, mb.payToPtr(a.pay), mb.payToPtr(bVal.pay)});
        emitCheckTrapOrExc();
        return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
      }
      auto h = mb.callRet("tsfg_eng_str_concat", mb.i64Ty, {engArg, a.pay, bVal.pay});
      emitCheckTrapOrExc();
      return {mb.cI16(TAG_STRING), h};
    }

    BoxedVal emitStrSliceSlot(const LocalSlot &sSlot, mlir::Value st32, mlir::Value en32) {
      BoxedVal s = loadSlot(sSlot);
      if (mb.isTsfgRt) {
        auto p = mb.callRet("tsfg_rt_string_slice", mb.ptrTy, {engArg, mb.payToPtr(s.pay), st32, en32});
        emitCheckTrapOrExc();
        return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
      }
      auto h = mb.callRet("tsfg_eng_str_slice", mb.i64Ty, {engArg, s.pay, st32, en32});
      emitCheckTrapOrExc();
      return {mb.cI16(TAG_STRING), h};
    }

    BoxedVal emitStrToCaseSlot(const LocalSlot &sSlot, bool toUpper) {
      BoxedVal s = loadSlot(sSlot);
      auto flag = mb.cI32(toUpper ? 1 : 0);
      if (mb.isTsfgRt) {
        auto p = mb.callRet("tsfg_rt_string_to_case", mb.ptrTy, {engArg, mb.payToPtr(s.pay), flag});
        emitCheckTrapOrExc();
        return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
      }
      auto h = mb.callRet("tsfg_eng_str_to_case", mb.i64Ty, {engArg, s.pay, flag});
      emitCheckTrapOrExc();
      return {mb.cI16(TAG_STRING), h};
    }

    void emitConsoleWriteSlot(const LocalSlot &strSlot, int32_t level) {
      BoxedVal s = loadSlot(strSlot);
      auto lvl = mb.cI32(level);
      if (mb.isTsfgRt) {
        mb.callVoid("tsfg_rt_console_write", {engArg, mb.payToPtr(s.pay), lvl});
      } else {
        mb.callVoid("tsfg_eng_console_write", {engArg, s.pay, lvl});
      }
    }

    BoxedVal emitValToStringBoxed(BoxedVal v) {
      auto spay = mb.callFuncRet("tsfg_val_to_string_helper", mb.i64Ty, {engArg, v.tag, v.pay});
      emitCheckTrapOrExc();
      return {mb.cI16(TAG_STRING), spay};
    }

    BoxedVal emitAllocEmptyArray() {
      if (mb.isTsfgRt) {
        auto p = mb.callRet("tsfg_rt_alloc_array", mb.ptrTy, {engArg, mb.cI32(0)});
        emitCheckTrapOrExc();
        return {mb.cI16(TAG_ARRAY), mb.ptrToPay(p)};
      }
      auto id = mb.callRet("tsfg_eng_arr_create", mb.i64Ty, {engArg, mb.cI32(0)});
      emitCheckTrapOrExc();
      return {mb.cI16(TAG_ARRAY), id};
    }

    mlir::Value emitContainerLenVal(BoxedVal c, llvm::StringRef ty) {
      bool isSp = isSpanType(stripNullish(ty));
      if (mb.isTsfgRt) {
        if (isSp) {
          auto l = mb.callRet("tsfg_rt_span_len", mb.i32Ty, {engArg, mb.payToPtr(c.pay)});
          emitCheckTrapOrExc();
          return l;
        }
        return mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(c.pay)});
      }
      auto l = mb.callRet("tsfg_eng_recv_len", mb.i32Ty, {engArg, c.tag, c.pay});
      emitCheckTrapOrExc();
      return l;
    }

    BoxedVal emitContainerGetVal(BoxedVal c, mlir::Value idx32, llvm::StringRef ty) {
      bool isSp = isSpanType(stripNullish(ty));
      if (mb.isTsfgRt) {
        const char *sym = isSp ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
        if (mb.isWin64) {
          mb.callVoid(sym, {tmpValBuf, engArg, mb.payToPtr(c.pay), idx32});
          emitCheckTrapOrExc();
          return mb.loadTsfgVal(tmpValBuf);
        }
        auto pair = mb.callRet(sym, mb.sysvPairTy, {engArg, mb.payToPtr(c.pay), idx32});
        emitCheckTrapOrExc();
        return mb.unpackSysvTsfgVal(pair);
      }
      auto tag = mb.callRet("tsfg_eng_read_elem_tag", mb.i16Ty, {engArg, c.tag, c.pay, idx32});
      auto pay = mb.callRet("tsfg_eng_read_elem_payload", mb.i64Ty, {engArg, c.tag, c.pay, idx32});
      emitCheckTrapOrExc();
      return {tag, pay};
    }

    void emitArraySetSlot(const LocalSlot &arrSlot, mlir::Value idx32, BoxedVal v) {
      if (mb.isTsfgRt) {
        if (mb.isWin64) {
          mb.storeTsfgVal(tmpValBuf, v);
          auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
          mb.callVoid("tsfg_rt_array_set", {engArg, arrPtr, idx32, tmpValBuf});
        } else {
          auto [lo, hi] = mb.packSysvTsfgVal(v);
          auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
          mb.callVoid("tsfg_rt_array_set", {engArg, arrPtr, idx32, lo, hi});
        }
        emitCheckTrapOrExc();
        return;
      }
      mb.callVoid("tsfg_eng_arr_set", {engArg, loadSlot(arrSlot).pay, idx32, v.tag, v.pay});
      emitCheckTrapOrExc();
    }

    mlir::Value emitArrayPushSlot(const LocalSlot &arrSlot, BoxedVal v) {
      mlir::Value newLen;
      if (mb.isTsfgRt) {
        if (mb.isWin64) {
          mb.storeTsfgVal(tmpValBuf, v);
          auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
          newLen = mb.callRet("tsfg_rt_array_push", mb.i32Ty, {engArg, arrPtr, tmpValBuf});
        } else {
          auto [lo, hi] = mb.packSysvTsfgVal(v);
          auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
          newLen = mb.callRet("tsfg_rt_array_push", mb.i32Ty, {engArg, arrPtr, lo, hi});
        }
        emitCheckTrapOrExc();
        return newLen;
      }
      newLen = mb.callRet("tsfg_eng_arr_push", mb.i32Ty, {engArg, loadSlot(arrSlot).pay, v.tag, v.pay});
      emitCheckTrapOrExc();
      return newLen;
    }

    void emitArrayResizeShrinkSlot(const LocalSlot &arrSlot, mlir::Value newLen32) {
      if (mb.isTsfgRt) {
        mb.callVoid("tsfg_rt_array_resize", {engArg, mb.payToPtr(loadSlot(arrSlot).pay), newLen32});
      } else {
        mb.callVoid("tsfg_eng_arr_resize",
                    {engArg, loadSlot(arrSlot).pay, newLen32, mb.cI16(TAG_UNDEF), mb.cI64(0)});
      }
      emitCheckTrapOrExc();
    }

    void emitArrayCopyIntoSlot(const LocalSlot &dstSlot, const LocalSlot &srcSlot, llvm::StringRef srcTy) {
      auto len32 = emitContainerLenVal(loadSlot(srcSlot), srcTy);
      auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
      auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
      auto *hdrB = createBlock();
      auto *bodyB = createBlock();
      auto *doneB = createBlock();
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(hdrB);
      emitFuelCheck(2);
      auto curI = mb.payToI32(loadSlot(idxSlot).pay);
      auto curLen = mb.payToI32(loadSlot(lenSlot).pay);
      auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, curI, curLen);
      mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
      mb.b.setInsertionPointToStart(bodyB);
      auto el = emitContainerGetVal(loadSlot(srcSlot), curI, srcTy);
      emitArrayPushSlot(dstSlot, el);
      auto nextI = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
      storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextI)});
      mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
      mb.b.setInsertionPointToStart(doneB);
    }

    mlir::Value emitClampArrIndexVal(BoxedVal rawVal, mlir::Value len32, mlir::Value defVal32) {
      auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, rawVal.tag, mb.cI16(TAG_UNDEF));
      auto raw32 = mb.payToI32(rawVal.pay);
      auto v = mlir::arith::SelectOp::create(mb.b, loc(), isU, defVal32, raw32).getResult();
      auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, v, mb.cI32(0));
      auto shifted = mlir::arith::AddIOp::create(mb.b, loc(), len32, v);
      auto stillNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, shifted, mb.cI32(0));
      auto negClamped = mlir::arith::SelectOp::create(mb.b, loc(), stillNeg, mb.cI32(0), shifted);
      auto nonNeg = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, negClamped, v);
      auto gtLen = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, nonNeg, len32);
      return mlir::arith::SelectOp::create(mb.b, loc(), gtLen, len32, nonNeg).getResult();
    }

    mlir::Value emitClampStrPosVal(BoxedVal rawVal, mlir::Value len32, mlir::Value defVal32) {
      auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, rawVal.tag, mb.cI16(TAG_UNDEF));
      auto raw32 = mb.payToI32(rawVal.pay);
      auto v = mlir::arith::SelectOp::create(mb.b, loc(), isU, defVal32, raw32).getResult();
      auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, v, mb.cI32(0));
      auto ge0 = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, mb.cI32(0), v);
      auto gtLen = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, ge0, len32);
      return mlir::arith::SelectOp::create(mb.b, loc(), gtLen, len32, ge0).getResult();
    }

    BoxedVal emitInvokeClosureSlots(const LocalSlot &cbSlot, const std::vector<LocalSlot> &argSlots,
                                    uint16_t cbArity, llvm::StringRef resTy) {
      uint32_t argc = std::min<uint32_t>(cbArity, static_cast<uint32_t>(argSlots.size()));
      if (mb.isTsfgRt) {
        BoxedVal clVal = loadSlot(cbSlot);
        auto clPtr = mb.payToPtr(clVal.pay);
        auto fnId64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {clPtr, mb.cI32(0)});
        auto fnId32 = mb.payToI32(fnId64);
        auto rawEnvPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {clPtr, mb.cI32(0)});
        auto envPay = mb.ptrToPay(rawEnvPtr);
        auto envNN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, envPay, mb.cI64(0));
        auto envTag = mlir::arith::SelectOp::create(mb.b, loc(), envNN, mb.cI16(TAG_REF), mb.cI16(TAG_UNDEF));
        mb.storeTsfgVal(callEnvScratch, {envTag, envPay});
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
      BoxedVal clVal = loadSlot(cbSlot);
      std::vector<BoxedVal> cargs;
      cargs.reserve(argc);
      for (uint32_t i = 0; i < argc; ++i) cargs.push_back(loadSlot(argSlots[i]));
      auto resSlot = allocLocalSlot(resTy.str());
      storeSlot(resSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
      auto fnId = mb.callRet("tsfg_eng_closure_fn", mb.i32Ty, {engArg, clVal.pay});
      auto clEnv = mb.callRet("tsfg_eng_closure_env", mb.i64Ty, {engArg, clVal.pay});
      auto *doneB = createBlock();
      for (size_t i = 0; i < mb.prog.functions.size(); ++i) {
        const auto &cand = mb.prog.functions[i];
        if (cand.kind == "gpu_kernel") continue;
        if (cand.params.size() > cargs.size()) continue;
        auto isMatch = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, fnId,
                                                   mb.cI32(static_cast<int32_t>(i)));
        auto *callB = createBlock();
        auto *nextB = createBlock();
        mlir::cf::CondBranchOp::create(mb.b, loc(), isMatch, callB, nextB);
        mb.b.setInsertionPointToStart(callB);
        std::vector<BoxedVal> subArgs(cargs.begin(), cargs.begin() + cand.params.size());
        BoxedVal rv = emitCallToFunction(static_cast<uint32_t>(i), cand.id, clEnv, subArgs, false);
        if (!isTerminated()) {
          storeSlot(resSlot, rv);
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);
        }
        mb.b.setInsertionPointToStart(nextB);
      }
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);
      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }

    BoxedVal emitStrSearchImpl(const LocalSlot &sSlot, const LocalSlot &qSlot,
                               mlir::Value startPos32, bool isIncludes, bool isLast) {
      auto sLen = emitStrLenVal(loadSlot(sSlot));
      auto qLen = emitStrLenVal(loadSlot(qSlot));
      auto maxStart = mlir::arith::SubIOp::create(mb.b, loc(), sLen, qLen);
      auto resSlot = allocLocalSlot(isIncludes ? "bool" : "i32");
      if (isIncludes) storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
      else storeSlot(resSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mb.cI32(-1))});

      auto iSlot = allocLocalSlot("i32");
      auto kSlot = allocLocalSlot("i32");
      auto *chkEmptyB = createBlock();
      auto *emptyHitB = createBlock();
      auto *outerHdrB = createBlock();
      auto *innerInitB = createBlock();
      auto *innerHdrB = createBlock();
      auto *innerBodyB = createBlock();
      auto *matchedB = createBlock();
      auto *outerStepB = createBlock();
      auto *doneB = createBlock();

      if (isLast) {
        auto tooLong = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, maxStart, mb.cI32(0));
        auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, startPos32, mb.cI32(0));
        auto ge0 = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, mb.cI32(0), startPos32);
        auto gtMax = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, ge0, maxStart);
        auto initI = mlir::arith::SelectOp::create(mb.b, loc(), gtMax, maxStart, ge0);
        storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(initI)});
        mlir::cf::CondBranchOp::create(mb.b, loc(), tooLong, doneB, chkEmptyB);
      } else {
        storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(startPos32)});
        mlir::cf::BranchOp::create(mb.b, loc(), chkEmptyB);
      }

      mb.b.setInsertionPointToStart(chkEmptyB);
      auto qEmpty = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, qLen, mb.cI32(0));
      mlir::cf::CondBranchOp::create(mb.b, loc(), qEmpty, emptyHitB, outerHdrB);

      mb.b.setInsertionPointToStart(emptyHitB);
      if (isIncludes) storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
      else storeSlot(resSlot, loadSlot(iSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);

      mb.b.setInsertionPointToStart(outerHdrB);
      emitFuelCheck(2);
      auto curI = mb.payToI32(loadSlot(iSlot).pay);
      auto outerCont = isLast
                           ? mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, curI, mb.cI32(0))
                           : mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sle, curI, maxStart);
      mlir::cf::CondBranchOp::create(mb.b, loc(), outerCont, innerInitB, doneB);

      mb.b.setInsertionPointToStart(innerInitB);
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
      mlir::cf::BranchOp::create(mb.b, loc(), innerHdrB);

      mb.b.setInsertionPointToStart(innerHdrB);
      emitFuelCheck(2);
      auto curK = mb.payToI32(loadSlot(kSlot).pay);
      auto innerCont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, curK, qLen);
      mlir::cf::CondBranchOp::create(mb.b, loc(), innerCont, innerBodyB, matchedB);

      mb.b.setInsertionPointToStart(innerBodyB);
      auto ci2 = mb.payToI32(loadSlot(iSlot).pay);
      auto ck2 = mb.payToI32(loadSlot(kSlot).pay);
      auto pos = mlir::arith::AddIOp::create(mb.b, loc(), ci2, ck2);
      auto c1 = emitStrCharCodeAtVal(loadSlot(sSlot), pos);
      auto c2 = emitStrCharCodeAtVal(loadSlot(qSlot), ck2);
      auto chEq = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, c1, c2);
      auto nextK = mlir::arith::AddIOp::create(mb.b, loc(), ck2, mb.cI32(1));
      storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextK)});
      mlir::cf::CondBranchOp::create(mb.b, loc(), chEq, innerHdrB, outerStepB);

      mb.b.setInsertionPointToStart(matchedB);
      if (isIncludes) storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
      else storeSlot(resSlot, loadSlot(iSlot));
      mlir::cf::BranchOp::create(mb.b, loc(), doneB);

      mb.b.setInsertionPointToStart(outerStepB);
      auto ci3 = mb.payToI32(loadSlot(iSlot).pay);
      auto nextI = isLast ? mlir::arith::SubIOp::create(mb.b, loc(), ci3, mb.cI32(1)).getResult()
                          : mlir::arith::AddIOp::create(mb.b, loc(), ci3, mb.cI32(1)).getResult();
      storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextI)});
      mlir::cf::BranchOp::create(mb.b, loc(), outerHdrB);

      mb.b.setInsertionPointToStart(doneB);
      return loadSlot(resSlot);
    }

    mlir::Value resolveEnvForCallee(uint32_t targetIdx) {
      if (!mb.fnExpectsEnvParam(targetIdx)) return nullptr;
      const auto &calleeFn = mb.prog.functions[targetIdx];
      if (mb.isTsfgRt) {
        if (calleeFn.parentFnId == fn.id) {
          return fn.needsEnv ? loadOwnEnvPtr() : loadEnvArgPtr();
        }
        mlir::Value curEnv = loadEnvArgPtr();
        int32_t hops = mb.envHopsFromParent(fn, calleeFn.parentFnId);
        for (int32_t h = 0; h < hops; ++h) {
          curEnv = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {curEnv, mb.cI32(0)});
        }
        return curEnv;
      }
      if (calleeFn.parentFnId == fn.id) {
        return ownEnvSlot ? mlir::LLVM::LoadOp::create(mb.b, loc(), mb.i64Ty, ownEnvSlot).getResult()
                          : (envArg ? envArg : mb.cI64(0));
      }
      mlir::Value curEnv = envArg ? envArg : mb.cI64(0);
      int32_t hops = mb.envHopsFromParent(fn, calleeFn.parentFnId);
      for (int32_t h = 0; h < hops; ++h) {
        curEnv = mb.callRet("tsfg_eng_env_parent", mb.i64Ty, {engArg, curEnv});
      }
      return curEnv;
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
        if (e->type == "f16") return {mb.cI16(TAG_F32), mb.cI64(parseFloat16AsF32Bits(*e))};
        if (e->type == "f32") return {mb.cI16(TAG_F32), mb.cI64(parseFloat32Bits(*e))};
        if (e->type == "f64" || e->type == "number") return {mb.cI16(TAG_F64), mb.cI64(static_cast<int64_t>(parseFloat64Bits(*e)))};
        int32_t v = static_cast<int32_t>(parseInt64Val(e->intVal));
        return emitSubIntWrap({mb.cI16(TAG_I32), mb.cI64(static_cast<uint32_t>(v))}, e->type);
      }

      if (e->kind == "float_lit") {
        if (e->type == "f16") return {mb.cI16(TAG_F32), mb.cI64(parseFloat16AsF32Bits(*e))};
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
        mlir::Value resolvedEnv = resolveEnvForCallee(tidx);
        if (mb.isTsfgRt) {
          mlir::Value envPtr = resolvedEnv ? resolvedEnv : mb.cNullPtr();
          auto clPtr = mb.callRet("tsfg_rt_alloc_closure", mb.ptrTy, {engArg, mb.cI32(tidx), envPtr});
          return {mb.cI16(TAG_CLOSURE), mb.ptrToPay(clPtr)};
        }
        mlir::Value envId = resolvedEnv ? resolvedEnv : mb.cI64(0);
        auto clId = mb.callRet("tsfg_eng_closure_make", mb.i64Ty, {engArg, mb.cI32(tidx), envId});
        return {mb.cI16(TAG_CLOSURE), clId};
      }

      if (e->kind == "unary") {
        if (e->op == "++" || e->op == "--") {
          BoxedVal oldV = lowerExpr(e->left.get());
          BoxedVal one = (e->type == "f64" || e->type == "number")
                             ? BoxedVal{mb.cI16(TAG_F64), mb.cI64(0x3ff0000000000000ULL)}
                             : ((e->type == "f32" || e->type == "f16") ? BoxedVal{mb.cI16(TAG_F32), mb.cI64(0x3f800000)}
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
          if (e->type == "f32" || e->type == "f16") {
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
        if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
          BoxedVal cur = lowerExpr(e->left.get());
          auto resSlot = allocLocalSlot(e->type);
          storeSlot(resSlot, cur);
          auto needRhs = logicalAssignNeedsRhsI1(e->op, cur);
          auto *rhsB = createBlock();
          auto *doneB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), needRhs, rhsB, doneB);
          mb.b.setInsertionPointToStart(rhsB);
          BoxedVal rv = emitObjCloneIfValue(lowerExpr(e->right.get()), e->type, e->right.get());
          if (!isTerminated()) {
            emitStoreToLValue(e->left.get(), rv);
            storeSlot(resSlot, rv);
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          }
          mb.b.setInsertionPointToStart(doneB);
          return loadSlot(resSlot);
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
        std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
        bool isSetterCall = !e->target.empty() && mb.fnIdxById.count(e->target);
        if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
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
              oldV = emitCallToFunction(mb.fnIdxById.at(getterId), getterId, nullptr, {recv}, true);
              if (mb.isTsfgRt) recv = loadSlot(recvSlot);
            } else if (e->fieldIndex >= 0) {
              if (mb.isTsfgRt) {
                mlir::Value objPtr = mb.payToPtr(recv.pay);
                auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex)});
                auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1)});
                auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
                auto isRef = mb.isGcPtrTag(tag);
                auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(e->fieldIndex)});
                oldV = {tag, mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay)};
              } else {
                oldV = {mb.callRet("tsfg_eng_obj_get_field_tag", mb.i16Ty, {engArg, recv.pay, mb.cI32(e->fieldIndex)}),
                        mb.callRet("tsfg_eng_obj_get_field_payload", mb.i64Ty, {engArg, recv.pay, mb.cI32(e->fieldIndex)})};
              }
            } else {
              mb.error = "[unified-aot-prop-set] logical assignment on write-only setter '" + e->name + "' without getter";
              return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
            }
          } else if (mb.isTsfgRt) {
            mlir::Value objPtr = mb.payToPtr(recv.pay);
            auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex)});
            auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {objPtr, mb.cI32(1 + 2 * e->fieldIndex + 1)});
            auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
            auto isRef = mb.isGcPtrTag(tag);
            auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {objPtr, mb.cI32(e->fieldIndex)});
            oldV = {tag, mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay)};
          } else {
            oldV = {mb.callRet("tsfg_eng_obj_get_field_tag", mb.i16Ty, {engArg, recv.pay, mb.cI32(e->fieldIndex)}),
                    mb.callRet("tsfg_eng_obj_get_field_payload", mb.i64Ty, {engArg, recv.pay, mb.cI32(e->fieldIndex)})};
          }
          auto resSlot = allocLocalSlot(e->type);
          storeSlot(resSlot, oldV);
          auto needRhs = logicalAssignNeedsRhsI1(e->op, oldV);
          auto *rhsB = createBlock();
          auto *doneB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), needRhs, rhsB, doneB);
          mb.b.setInsertionPointToStart(rhsB);
          BoxedVal rv = emitObjCloneIfValue(lowerExpr(e->right.get()), e->type, e->right.get());
          if (!isTerminated()) {
            if (mb.isTsfgRt) recv = loadSlot(recvSlot);
            storeSlot(resSlot, rv);
            if (isSetterCall) {
              auto fit = mb.fnIdxById.find(e->target);
              emitCallToFunction(fit->second, e->target, nullptr, {recv, rv}, true);
            } else if (mb.isTsfgRt) {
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
            if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          }
          mb.b.setInsertionPointToStart(doneB);
          return loadSlot(resSlot);
        }
        BoxedVal rv = lowerExpr(e->right.get());
        if (mb.isTsfgRt) recv = loadSlot(recvSlot);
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
        if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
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
          auto resSlot = allocLocalSlot(e->type);
          storeSlot(resSlot, oldV);
          auto needRhs = logicalAssignNeedsRhsI1(e->op, oldV);
          auto *rhsB = createBlock();
          auto *doneB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), needRhs, rhsB, doneB);
          mb.b.setInsertionPointToStart(rhsB);
          BoxedVal rhs = emitObjCloneIfValue(lowerExpr(rhsNode), e->type, rhsNode);
          if (!isTerminated()) {
            storeSlot(resSlot, rhs);
            if (mb.isTsfgRt) {
              recv = loadSlot(recvSlot);
              idx = loadSlot(idxSlot);
            }
            auto idx32W = mb.payToI32(idx.pay);
            if (mb.isTsfgRt) {
              const char *setSym = isSp ? "tsfg_rt_span_set" : "tsfg_rt_array_set";
              if (mb.isWin64) {
                mb.storeTsfgVal(tmpValBuf, rhs);
                mb.callVoid(setSym, {engArg, mb.payToPtr(recv.pay), idx32W, tmpValBuf});
              } else {
                auto [lo, hi] = mb.packSysvTsfgVal(rhs);
                mb.callVoid(setSym, {engArg, mb.payToPtr(recv.pay), idx32W, lo, hi});
              }
            } else {
              mb.callVoid("tsfg_eng_arr_set", {engArg, recv.pay, idx32W, rhs.tag, rhs.pay});
            }
            emitCheckTrapOrExc();
            if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneB);
          }
          mb.b.setInsertionPointToStart(doneB);
          return loadSlot(resSlot);
        }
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
        auto arrSlot = rootVal(emitAllocEmptyArray(), e->type);
        for (const auto &a : e->args) {
          if (a && a->kind == "spread") {
            BoxedVal src = lowerExpr(a->left.get());
            auto srcSlot = rootVal(src, a->left ? a->left->type : "");
            emitArrayCopyIntoSlot(arrSlot, srcSlot, a->left ? llvm::StringRef(a->left->type) : llvm::StringRef(""));
          } else {
            BoxedVal ev = lowerExpr(a.get());
            emitArrayPushSlot(arrSlot, ev);
          }
        }
        return loadSlot(arrSlot);
      }

      if (e->kind == "object_lit") {
        const auto *td = mb.prog.findType(e->type);
        int64_t tid = td ? td->numericTypeId : 1;
        uint32_t nFields = static_cast<uint32_t>(std::max<size_t>(e->props.size(), 1));
        if (td) {
          nFields = std::max<uint32_t>(nFields, static_cast<uint32_t>(td->fields.size()));
          for (const auto &f : td->fields) {
            if (static_cast<uint32_t>(f.index + 1) > nFields) nFields = static_cast<uint32_t>(f.index + 1);
          }
        }
        LocalSlot objSlot;
        if (mb.isTsfgRt) {
          auto p0 = mb.callRet("tsfg_rt_alloc_obj", mb.ptrTy,
                               {engArg, mb.cI64(tid), mb.cI32(1 + 2 * nFields), mb.cI32(nFields)});
          objSlot = rootVal({mb.cI16(TAG_REF), mb.ptrToPay(p0)}, e->type);
        } else {
          auto id = mb.callRet("tsfg_eng_alloc_obj", mb.i64Ty, {engArg, mb.cI64(tid)});
          objSlot = rootVal({mb.cI16(TAG_REF), id}, e->type);
        }
        auto storeObjField = [&](int32_t fIdx, BoxedVal fv) {
          if (mb.isTsfgRt) {
            auto p = mb.payToPtr(loadSlot(objSlot).pay);
            auto t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, fv.tag);
            mb.callVoid("tsfg_rt_obj_set_scalar", {p, mb.cI32(1 + 2 * fIdx), t64});
            mb.callVoid("tsfg_rt_obj_set_scalar", {p, mb.cI32(1 + 2 * fIdx + 1), fv.pay});
            auto isRef = mb.isGcPtrTag(fv.tag);
            auto child = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(fv.pay), mb.cNullPtr());
            mb.callVoid("tsfg_rt_obj_set_ref", {engArg, p, mb.cI32(fIdx), child});
          } else {
            mb.callVoid("tsfg_eng_obj_set_field",
                        {engArg, loadSlot(objSlot).pay, mb.cI32(fIdx), fv.tag, fv.pay, mb.cI32(1)});
          }
        };
        auto copyFieldsFromDecl = [&](const LocalSlot &srcSlot, const HirTypeDecl *srcTd) {
          if (!srcTd || !td) return;
          for (const auto &sf : srcTd->fields) {
            if (!sf.name.empty() && sf.name[0] == '#') continue;
            int32_t dstIdx = -1;
            for (const auto &df : td->fields) {
              if (df.name == sf.name) { dstIdx = df.index; break; }
            }
            if (dstIdx < 0) continue;
            BoxedVal fv;
            if (mb.isTsfgRt) {
              auto spPtr = mb.payToPtr(loadSlot(srcSlot).pay);
              auto t64 = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {spPtr, mb.cI32(1 + 2 * sf.index)});
              auto pay = mb.callRet("tsfg_rt_obj_get_scalar", mb.i64Ty, {spPtr, mb.cI32(1 + 2 * sf.index + 1)});
              auto tag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, t64);
              auto isRef = mb.isGcPtrTag(tag);
              auto refPtr = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {spPtr, mb.cI32(sf.index)});
              auto finalPay = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.ptrToPay(refPtr), pay);
              fv = {tag, finalPay};
            } else {
              auto sId = loadSlot(srcSlot).pay;
              fv = {mb.callRet("tsfg_eng_obj_get_field_tag", mb.i16Ty, {engArg, sId, mb.cI32(sf.index)}),
                    mb.callRet("tsfg_eng_obj_get_field_payload", mb.i64Ty, {engArg, sId, mb.cI32(sf.index)})};
            }
            fv = emitObjCloneIfValue(fv, sf.type, nullptr);
            storeObjField(dstIdx, fv);
          }
        };
        for (size_t i = 0; i < e->props.size(); ++i) {
          if (e->props[i].spread) {
            BoxedVal srcV = lowerExpr(e->props[i].value.get());
            auto srcSlot = rootVal(srcV, e->props[i].value ? e->props[i].value->type : "");
            std::string rawSrcTy = e->props[i].value ? e->props[i].value->type : "";
            std::string nonNullSrcTy = stripNullish(rawSrcTy);
            auto arms = splitUnionArmsAot(nonNullSrcTy);
            std::vector<const HirTypeDecl *> srcDecls;
            for (auto arm : arms) {
              if (const auto *stdDecl = mb.prog.findType(arm)) srcDecls.push_back(stdDecl);
            }
            if (srcDecls.empty()) continue;
            bool checkNull = mayBeNullishAot(rawSrcTy);
            mlir::Block *skipB = nullptr;
            if (checkNull) {
              auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, srcV.tag, mb.cI16(TAG_UNDEF));
              auto isN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, srcV.tag, mb.cI16(TAG_NULL));
              auto isNullish = mlir::arith::OrIOp::create(mb.b, loc(), isU, isN);
              auto *copyB = createBlock();
              skipB = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), isNullish, skipB, copyB);
              mb.b.setInsertionPointToStart(copyB);
            }
            if (srcDecls.size() == 1) {
              copyFieldsFromDecl(srcSlot, srcDecls[0]);
            } else {
              BoxedVal liveSrc = loadSlot(srcSlot);
              auto srcTid = mb.isTsfgRt
                                ? mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {mb.payToPtr(liveSrc.pay)})
                                : mb.callRet("tsfg_eng_obj_type_id", mb.i64Ty, {engArg, liveSrc.pay});
              auto *doneDispatchB = createBlock();
              for (size_t ai = 0; ai < srcDecls.size(); ++ai) {
                auto *armB = createBlock();
                auto *nextB = (ai + 1 < srcDecls.size()) ? createBlock() : armB;
                if (ai + 1 < srcDecls.size()) {
                  auto m = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, srcTid,
                                                       mb.cI64(srcDecls[ai]->numericTypeId));
                  mlir::cf::CondBranchOp::create(mb.b, loc(), m, armB, nextB);
                } else {
                  mlir::cf::BranchOp::create(mb.b, loc(), armB);
                }
                mb.b.setInsertionPointToStart(armB);
                copyFieldsFromDecl(srcSlot, srcDecls[ai]);
                if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), doneDispatchB);
                if (ai + 1 < srcDecls.size()) mb.b.setInsertionPointToStart(nextB);
              }
              mb.b.setInsertionPointToStart(doneDispatchB);
            }
            if (checkNull) {
              if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), skipB);
              mb.b.setInsertionPointToStart(skipB);
            }
            continue;
          }
          int32_t fIdx = static_cast<int32_t>(i);
          std::string fieldTy;
          if (td) {
            for (const auto &f : td->fields) {
              if (f.name == e->props[i].key) { fIdx = f.index; fieldTy = f.type; break; }
            }
          }
          BoxedVal pv = lowerExpr(e->props[i].value.get());
          if (!fieldTy.empty()) pv = emitObjCloneIfValue(pv, fieldTy, e->props[i].value.get());
          storeObjField(fIdx, pv);
        }
        if (!mb.isTsfgRt) {
          mb.callVoid("tsfg_eng_mark_init", {engArg, loadSlot(objSlot).pay});
        }
        return loadSlot(objSlot);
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
          emitCallToFunction(fit->second, ctorId, nullptr, cargs, true);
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
        mlir::Value resolvedEnv = (e->kind == "call") ? resolveEnvForCallee(fit->second) : nullptr;
        return emitCallToFunction(fit->second, e->target, resolvedEnv, cargs, true);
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
            auto tid = mb.isTsfgRt ? mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {mb.payToPtr(recv.pay)})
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
            if (cand.kind == "gpu_kernel") continue;
            if (cand.params.size() > cargs.size()) continue;
            auto isMatch = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, fnId, mb.cI32(static_cast<int32_t>(i)));
            auto *callB = createBlock();
            auto *nextB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isMatch, callB, nextB);
            mb.b.setInsertionPointToStart(callB);
            std::vector<BoxedVal> subArgs(cargs.begin(), cargs.begin() + cand.params.size());
            BoxedVal rv = emitCallToFunction(static_cast<uint32_t>(i), cand.id, clEnv, subArgs, false);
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
          if (srcTy == "f16" && dstTy == "u16") {
            auto bits = mb.callRet(mb.isTsfgRt ? "tsfg_rt_f16_to_u16_bits" : "tsfg_eng_f16_to_u16_bits",
                                   mb.i32Ty, {mb.payToF32(v.pay, "f16")});
            return {mb.cI16(TAG_U32), mb.i32ToPay(bits)};
          }
          if (dstTy == "f16") {
            auto f = mb.callRet(mb.isTsfgRt ? "tsfg_rt_u16_bits_to_f16" : "tsfg_eng_u16_bits_to_f16",
                                mb.f32Ty, {mb.payToI32(v.pay)});
            return {mb.cI16(TAG_F32), mb.canonF32(f)};
          }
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

        if (dstTy == "f16") {
          auto d = extractAnyToF64(v);
          auto f = mb.callRet(mb.isTsfgRt ? "tsfg_rt_round_f16" : "tsfg_eng_round_f16", mb.f32Ty, {d});
          if (isChecked) {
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

        // 2. Checked integer conversions (`toI8`..`toU64`) matching `tsfg-vm.zig:1547-1658` bit-for-bit!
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
            if (srcTy == "f64" || srcTy == "number" || srcTy == "f32" || srcTy == "f16") {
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
        if (e->op == "byte_length") {
          BoxedVal rawRecv = lowerExpr(e->receiver ? e->receiver.get() : e->left.get());
          return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal rv) -> BoxedVal {
            auto blen = mb.isTsfgRt
                            ? mb.callRet("tsfg_rt_string_view_byte_len", mb.i32Ty, {engArg, mb.payToPtr(rv.pay)})
                            : mb.callRet("tsfg_eng_str_view_byte_len", mb.i32Ty, {engArg, rv.pay});
            emitCheckTrapOrExc();
            return {mb.cI16(TAG_U32), mb.i32ToPay(blen)};
          });
        }
        if (e->op == "byte_at") {
          BoxedVal rawRecv = lowerExpr(e->receiver ? e->receiver.get() : e->left.get());
          return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal rv) -> BoxedVal {
            auto recvSlot = rootVal(rv, "string");
            BoxedVal idx = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
            auto freshRecv = loadSlot(recvSlot);
            auto bval = mb.isTsfgRt
                            ? mb.callRet("tsfg_rt_string_view_byte_at", mb.i32Ty,
                                         {engArg, mb.payToPtr(freshRecv.pay), mb.payToI32(idx.pay)})
                            : mb.callRet("tsfg_eng_str_view_byte_at", mb.i32Ty,
                                         {engArg, freshRecv.pay, mb.payToI32(idx.pay)});
            emitCheckTrapOrExc();
            return {mb.cI16(TAG_U32), mb.i32ToPay(bval)};
          });
        }
        if (e->op == "to_string") {
          return lowerExpr(e->left ? e->left.get() : e->receiver.get());
        }
        BoxedVal src = lowerExpr(e->left ? e->left.get() : e->receiver.get());
        if (mb.isTsfgRt) {
          if (e->op == "from_string_lossy") {
            auto p = mb.callRet("tsfg_rt_string_to_lossy_view", mb.ptrTy, {engArg, mb.payToPtr(src.pay)});
            emitCheckTrapOrExc();
            return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
          }
          auto srcSlot = rootVal(src, "string");
          auto svBuf = mlir::LLVM::AllocaOp::create(mb.b, loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 8);
          mb.callRet("tsfg_rt_string_to_strict_view", mb.i32Ty, {engArg, mb.payToPtr(loadSlot(srcSlot).pay), svBuf});
          emitCheckTrapOrExc();
          return loadSlot(srcSlot);
        }
        return src;
      }

      if (e->kind == "str_op") {
        if (e->op == "concat" && e->left && e->right) {
          auto lSlot = rootVal(lowerExpr(e->left.get()), "string");
          auto rSlot = rootVal(lowerExpr(e->right.get()), "string");
          return emitStrConcatSlots(lSlot, rSlot);
        }
        if (e->op == "to_string") {
          BoxedVal rawV = lowerExpr(e->left ? e->left.get() : e->receiver.get());
          return withOptionalRecv(rawV, e->optional, e->type, [&](BoxedVal v) -> BoxedVal {
            return emitValToStringBoxed(v);
          });
        }
        BoxedVal rawS = lowerExpr(e->receiver ? e->receiver.get() : e->left.get());
        return withOptionalRecv(rawS, e->optional, e->type, [&](BoxedVal s) -> BoxedVal {
          auto sSlot = rootVal(s, "string");
          if (e->op == "concat") {
            auto accSlot = rootVal(loadSlot(sSlot), "string");
            for (const auto &a : e->args) {
              if (a && a->kind == "spread") {
                auto srcSlot = rootVal(lowerExpr(a->left.get()), a->left ? a->left->type : "");
                llvm::StringRef srcTy = a->left ? llvm::StringRef(a->left->type) : llvm::StringRef("");
                auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(emitContainerLenVal(loadSlot(srcSlot), srcTy))}, "i32");
                auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
                auto *hdrB = createBlock();
                auto *bodyB = createBlock();
                auto *doneB = createBlock();
                mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
                mb.b.setInsertionPointToStart(hdrB);
                emitFuelCheck(2);
                auto ci = mb.payToI32(loadSlot(idxSlot).pay);
                auto cl = mb.payToI32(loadSlot(lenSlot).pay);
                auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
                mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
                mb.b.setInsertionPointToStart(bodyB);
                auto elSlot = rootVal(emitContainerGetVal(loadSlot(srcSlot), ci, srcTy), "string");
                storeSlot(accSlot, emitStrConcatSlots(accSlot, elSlot));
                auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
                storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
                mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
                mb.b.setInsertionPointToStart(doneB);
              } else {
                auto pSlot = rootVal(lowerExpr(a.get()), "string");
                storeSlot(accSlot, emitStrConcatSlots(accSlot, pSlot));
              }
            }
            return loadSlot(accSlot);
          }
          if (e->op == "length") {
            return {mb.cI16(TAG_I32), mb.i32ToPay(emitStrLenVal(loadSlot(sSlot)))};
          }
          if (e->op == "index") {
            BoxedVal idx = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
            return emitStringIndexBoundsChecked(loadSlot(sSlot), mb.payToI32(idx.pay));
          }
          if (e->op == "charAt") {
            mlir::Value idx32 = mb.cI32(0);
            if (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef") {
              BoxedVal iv = lowerExpr(e->args[0].get());
              auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, iv.tag, mb.cI16(TAG_UNDEF));
              idx32 = mlir::arith::SelectOp::create(mb.b, loc(), isU, mb.cI32(0), mb.payToI32(iv.pay));
            }
            auto len32 = emitStrLenVal(loadSlot(sSlot));
            auto neg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, idx32, mb.cI32(0));
            auto ge = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, idx32, len32);
            auto oob = mlir::arith::OrIOp::create(mb.b, loc(), neg, ge);
            auto resSlot = rootVal(emitMakeStrLit(""), "string");
            auto *inB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), oob, doneB, inB);
            mb.b.setInsertionPointToStart(inB);
            auto end32 = mlir::arith::AddIOp::create(mb.b, loc(), idx32, mb.cI32(1));
            storeSlot(resSlot, emitStrSliceSlot(sSlot, idx32, end32));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (e->op == "padStart" || e->op == "padEnd") {
            bool isStart = (e->op == "padStart");
            BoxedVal targetV = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
            auto targetSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(mb.payToI32(targetV.pay))}, "i32");
            auto padSlot = allocLocalSlot("string");
            if (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef") {
              BoxedVal rawP = lowerExpr(e->args[1].get());
              storeSlot(padSlot, rawP);
              auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, rawP.tag, mb.cI16(TAG_UNDEF));
              auto *defB = createBlock();
              auto *contB = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), isU, defB, contB);
              mb.b.setInsertionPointToStart(defB);
              storeSlot(padSlot, emitMakeStrLit(" "));
              mlir::cf::BranchOp::create(mb.b, loc(), contB);
              mb.b.setInsertionPointToStart(contB);
            } else {
              storeSlot(padSlot, emitMakeStrLit(" "));
            }
            auto resSlot = rootVal(loadSlot(sSlot), "string");
            auto sLen = emitStrLenVal(loadSlot(sSlot));
            auto padLen = emitStrLenVal(loadSlot(padSlot));
            auto tLen = mb.payToI32(loadSlot(targetSlot).pay);
            auto noop1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sle, tLen, sLen);
            auto noop2 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sle, padLen, mb.cI32(0));
            auto noop = mlir::arith::OrIOp::create(mb.b, loc(), noop1, noop2);
            auto *doB = createBlock();
            auto *repHdr = createBlock();
            auto *repBody = createBlock();
            auto *remChk = createBlock();
            auto *remB = createBlock();
            auto *joinB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), noop, doneB, doB);
            mb.b.setInsertionPointToStart(doB);
            auto needed = mlir::arith::SubIOp::create(mb.b, loc(), tLen, sLen);
            auto fullReps = mlir::arith::DivSIOp::create(mb.b, loc(), needed, padLen);
            auto rem = mlir::arith::RemSIOp::create(mb.b, loc(), needed, padLen);
            auto fullSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(fullReps)}, "i32");
            auto remSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(rem)}, "i32");
            auto accSlot = rootVal(emitMakeStrLit(""), "string");
            auto kSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            mlir::cf::BranchOp::create(mb.b, loc(), repHdr);
            mb.b.setInsertionPointToStart(repHdr);
            emitFuelCheck(2);
            auto ck = mb.payToI32(loadSlot(kSlot).pay);
            auto cf = mb.payToI32(loadSlot(fullSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ck, cf),
                repBody, remChk);
            mb.b.setInsertionPointToStart(repBody);
            storeSlot(accSlot, emitStrConcatSlots(accSlot, padSlot));
            storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ck, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), repHdr);
            mb.b.setInsertionPointToStart(remChk);
            auto cr = mb.payToI32(loadSlot(remSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, cr, mb.cI32(0)),
                remB, joinB);
            mb.b.setInsertionPointToStart(remB);
            auto remSlSlot = rootVal(emitStrSliceSlot(padSlot, mb.cI32(0), cr), "string");
            storeSlot(accSlot, emitStrConcatSlots(accSlot, remSlSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), joinB);
            mb.b.setInsertionPointToStart(joinB);
            storeSlot(resSlot, isStart ? emitStrConcatSlots(accSlot, sSlot) : emitStrConcatSlots(sSlot, accSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (e->op == "replace") {
            auto needleSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr), "string");
            auto repSlot = rootVal(lowerExpr(e->args.size() > 1 ? e->args[1].get() : nullptr), "string");
            auto resSlot = rootVal(loadSlot(sSlot), "string");
            auto sLen = emitStrLenVal(loadSlot(sSlot));
            auto nLen = emitStrLenVal(loadSlot(needleSlot));
            auto sLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(sLen)}, "i32");
            auto nLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(nLen)}, "i32");
            auto isEmpty = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, nLen, mb.cI32(0));
            auto *emptyB = createBlock();
            auto *searchB = createBlock();
            auto *hitB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isEmpty, emptyB, searchB);
            mb.b.setInsertionPointToStart(emptyB);
            storeSlot(resSlot, emitStrConcatSlots(repSlot, sSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(searchB);
            auto foundIdx = mb.payToI32(emitStrSearchImpl(sSlot, needleSlot, mb.cI32(0), false, false).pay);
            auto foundSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(foundIdx)}, "i32");
            auto isMiss = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, foundIdx, mb.cI32(-1));
            mlir::cf::CondBranchOp::create(mb.b, loc(), isMiss, doneB, hitB);
            mb.b.setInsertionPointToStart(hitB);
            auto fPos = mb.payToI32(loadSlot(foundSlot).pay);
            auto preSlot = rootVal(emitStrSliceSlot(sSlot, mb.cI32(0), fPos), "string");
            auto midSlot = rootVal(emitStrConcatSlots(preSlot, repSlot), "string");
            auto endPos = mlir::arith::AddIOp::create(mb.b, loc(), fPos, mb.payToI32(loadSlot(nLenSlot).pay));
            auto tailSlot = rootVal(emitStrSliceSlot(sSlot, endPos, mb.payToI32(loadSlot(sLenSlot).pay)), "string");
            storeSlot(resSlot, emitStrConcatSlots(midSlot, tailSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (e->op == "replaceAll") {
            auto needleSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr), "string");
            auto repSlot = rootVal(lowerExpr(e->args.size() > 1 ? e->args[1].get() : nullptr), "string");
            auto sLen = emitStrLenVal(loadSlot(sSlot));
            auto nLen = emitStrLenVal(loadSlot(needleSlot));
            auto sLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(sLen)}, "i32");
            auto nLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(nLen)}, "i32");
            auto accSlot = rootVal(emitMakeStrLit(""), "string");
            auto posSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto isEmpty = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, nLen, mb.cI32(0));
            auto *emptyInit = createBlock();
            auto *chHdr = createBlock();
            auto *chBody = createBlock();
            auto *loopHdr = createBlock();
            auto *loopHit = createBlock();
            auto *loopTail = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isEmpty, emptyInit, loopHdr);

            // Empty needle: rep + s[0] + rep + ...
            mb.b.setInsertionPointToStart(emptyInit);
            storeSlot(accSlot, loadSlot(repSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), chHdr);
            mb.b.setInsertionPointToStart(chHdr);
            emitFuelCheck(2);
            auto cp = mb.payToI32(loadSlot(posSlot).pay);
            auto sl = mb.payToI32(loadSlot(sLenSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cp, sl),
                chBody, doneB);
            mb.b.setInsertionPointToStart(chBody);
            auto np = mlir::arith::AddIOp::create(mb.b, loc(), cp, mb.cI32(1));
            auto chSlot = rootVal(emitStrSliceSlot(sSlot, cp, np), "string");
            storeSlot(accSlot, emitStrConcatSlots(accSlot, chSlot));
            storeSlot(accSlot, emitStrConcatSlots(accSlot, repSlot));
            storeSlot(posSlot, {mb.cI16(TAG_I32), mb.i32ToPay(np)});
            mlir::cf::BranchOp::create(mb.b, loc(), chHdr);

            // Non-empty needle: all non-overlapping matches
            mb.b.setInsertionPointToStart(loopHdr);
            emitFuelCheck(2);
            auto curP = mb.payToI32(loadSlot(posSlot).pay);
            auto foundIdx = mb.payToI32(emitStrSearchImpl(sSlot, needleSlot, curP, false, false).pay);
            auto foundSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(foundIdx)}, "i32");
            auto notFound = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, foundIdx, mb.cI32(-1));
            mlir::cf::CondBranchOp::create(mb.b, loc(), notFound, loopTail, loopHit);
            mb.b.setInsertionPointToStart(loopHit);
            auto curP2 = mb.payToI32(loadSlot(posSlot).pay);
            auto fPos = mb.payToI32(loadSlot(foundSlot).pay);
            auto segSlot = rootVal(emitStrSliceSlot(sSlot, curP2, fPos), "string");
            storeSlot(accSlot, emitStrConcatSlots(accSlot, segSlot));
            storeSlot(accSlot, emitStrConcatSlots(accSlot, repSlot));
            auto advP = mlir::arith::AddIOp::create(mb.b, loc(), fPos, mb.payToI32(loadSlot(nLenSlot).pay));
            storeSlot(posSlot, {mb.cI16(TAG_I32), mb.i32ToPay(advP)});
            mlir::cf::BranchOp::create(mb.b, loc(), loopHdr);
            mb.b.setInsertionPointToStart(loopTail);
            auto curP3 = mb.payToI32(loadSlot(posSlot).pay);
            auto tailSlot = rootVal(emitStrSliceSlot(sSlot, curP3, mb.payToI32(loadSlot(sLenSlot).pay)), "string");
            storeSlot(accSlot, emitStrConcatSlots(accSlot, tailSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(accSlot);
          }
          if (e->op == "charCodeAt") {
            BoxedVal idx = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
            auto cu = emitStrCharCodeAtVal(loadSlot(sSlot), mb.payToI32(idx.pay));
            return {mb.cI16(TAG_I32), mb.i32ToPay(cu)};
          }
          if (e->op == "slice") {
            mlir::Value st32 = mb.cI32(0);
            if (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef") {
              BoxedVal stV = lowerExpr(e->args[0].get());
              auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, stV.tag, mb.cI16(TAG_UNDEF));
              st32 = mlir::arith::SelectOp::create(mb.b, loc(), isU, mb.cI32(0), mb.payToI32(stV.pay));
            }
            auto stSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(st32)}, "i32");
            mlir::Value en32;
            if (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef") {
              BoxedVal enV = lowerExpr(e->args[1].get());
              auto curLen = emitStrLenVal(loadSlot(sSlot));
              auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, enV.tag, mb.cI16(TAG_UNDEF));
              en32 = mlir::arith::SelectOp::create(mb.b, loc(), isU, curLen, mb.payToI32(enV.pay));
            } else {
              en32 = emitStrLenVal(loadSlot(sSlot));
            }
            return emitStrSliceSlot(sSlot, mb.payToI32(loadSlot(stSlot).pay), en32);
          }
          if (e->op == "substring") {
            BoxedVal stRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                                 ? lowerExpr(e->args[0].get())
                                 : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
            auto stRawSlot = rootVal(stRaw, "i32");
            BoxedVal enRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                 ? lowerExpr(e->args[1].get())
                                 : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
            auto len32 = emitStrLenVal(loadSlot(sSlot));
            auto st32 = emitClampStrPosVal(loadSlot(stRawSlot), len32, mb.cI32(0));
            auto en32 = emitClampStrPosVal(enRaw, len32, len32);
            auto swap = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, st32, en32);
            auto lo32 = mlir::arith::SelectOp::create(mb.b, loc(), swap, en32, st32);
            auto hi32 = mlir::arith::SelectOp::create(mb.b, loc(), swap, st32, en32);
            return emitStrSliceSlot(sSlot, lo32, hi32);
          }
          if (e->op == "repeat") {
            BoxedVal cntV = lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
            auto cnt32 = mb.payToI32(cntV.pay);
            auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cnt32, mb.cI32(0));
            auto *trapB = createBlock();
            auto *okB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isNeg, trapB, okB);
            mb.b.setInsertionPointToStart(trapB);
            emitSetTrap(RT_TRAP_BOUNDS);
            mb.b.setInsertionPointToStart(okB);
            auto cntSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(cnt32)}, "i32");
            auto outSlot = rootVal(emitMakeStrLit(""), "string");
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto cc = mb.payToI32(loadSlot(cntSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cc);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            storeSlot(outSlot, emitStrConcatSlots(outSlot, sSlot));
            auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(outSlot);
          }
          if (e->op == "startsWith" || e->op == "endsWith") {
            bool isEnds = (e->op == "endsWith");
            auto qSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr), "string");
            BoxedVal posRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                  ? lowerExpr(e->args[1].get())
                                  : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
            auto sLen = emitStrLenVal(loadSlot(sSlot));
            auto qLen = emitStrLenVal(loadSlot(qSlot));
            auto resSlot = rootVal({mb.cI16(TAG_BOOL), mb.cI64(0)}, "bool");
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *hitB = createBlock();
            auto *doneB = createBlock();
            mlir::Value st32;
            mlir::Value tooLong;
            if (!isEnds) {
              st32 = emitClampStrPosVal(posRaw, sLen, mb.cI32(0));
              auto rem = mlir::arith::SubIOp::create(mb.b, loc(), sLen, st32);
              tooLong = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, qLen, rem);
            } else {
              auto en32 = emitClampStrPosVal(posRaw, sLen, sLen);
              tooLong = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, qLen, en32);
              st32 = mlir::arith::SubIOp::create(mb.b, loc(), en32, qLen);
            }
            auto kSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto stSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(st32)}, "i32");
            mlir::cf::CondBranchOp::create(mb.b, loc(), tooLong, doneB, hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ck = mb.payToI32(loadSlot(kSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ck, qLen);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, hitB);
            mb.b.setInsertionPointToStart(bodyB);
            auto idx = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(stSlot).pay), ck);
            auto c1 = emitStrCharCodeAtVal(loadSlot(sSlot), idx);
            auto c2 = emitStrCharCodeAtVal(loadSlot(qSlot), ck);
            auto chEq = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, c1, c2);
            auto nk = mlir::arith::AddIOp::create(mb.b, loc(), ck, mb.cI32(1));
            storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nk)});
            mlir::cf::CondBranchOp::create(mb.b, loc(), chEq, hdrB, doneB);
            mb.b.setInsertionPointToStart(hitB);
            storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (e->op == "includes" || e->op == "indexOf" || e->op == "lastIndexOf") {
            bool isLast = (e->op == "lastIndexOf");
            auto qSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr), "string");
            BoxedVal posRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                  ? lowerExpr(e->args[1].get())
                                  : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
            auto sLen = emitStrLenVal(loadSlot(sSlot));
            auto startPos = emitClampStrPosVal(posRaw, sLen, isLast ? sLen : mb.cI32(0));
            return emitStrSearchImpl(sSlot, qSlot, startPos, e->op == "includes", isLast);
          }
          if (e->op == "trim") {
            auto len32 = emitStrLenVal(loadSlot(sSlot));
            auto stSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto enSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
            auto isWs = [&](mlir::Value ch) -> mlir::Value {
              auto isSp = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, ch, mb.cI32(0x20));
              auto ge9 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, ch, mb.cI32(0x09));
              auto le13 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sle, ch, mb.cI32(0x0D));
              return mlir::arith::OrIOp::create(mb.b, loc(), isSp, mlir::arith::AndIOp::create(mb.b, loc(), ge9, le13));
            };
            auto *leadHdr = createBlock();
            auto *leadBody = createBlock();
            auto *trailHdr = createBlock();
            auto *trailBody = createBlock();
            auto *sliceB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), leadHdr);
            mb.b.setInsertionPointToStart(leadHdr);
            emitFuelCheck(2);
            auto curSt = mb.payToI32(loadSlot(stSlot).pay);
            auto hasLead = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, curSt, len32);
            mlir::cf::CondBranchOp::create(mb.b, loc(), hasLead, leadBody, trailHdr);
            mb.b.setInsertionPointToStart(leadBody);
            auto chL = emitStrCharCodeAtVal(loadSlot(sSlot), curSt);
            auto wsL = isWs(chL);
            auto *leadInc = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), wsL, leadInc, trailHdr);
            mb.b.setInsertionPointToStart(leadInc);
            storeSlot(stSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), curSt, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), leadHdr);

            mb.b.setInsertionPointToStart(trailHdr);
            emitFuelCheck(2);
            auto curEn = mb.payToI32(loadSlot(enSlot).pay);
            auto finalSt = mb.payToI32(loadSlot(stSlot).pay);
            auto hasTrail = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, curEn, finalSt);
            mlir::cf::CondBranchOp::create(mb.b, loc(), hasTrail, trailBody, sliceB);
            mb.b.setInsertionPointToStart(trailBody);
            auto prevIdx = mlir::arith::SubIOp::create(mb.b, loc(), curEn, mb.cI32(1));
            auto chR = emitStrCharCodeAtVal(loadSlot(sSlot), prevIdx);
            auto wsR = isWs(chR);
            auto *trailDec = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), wsR, trailDec, sliceB);
            mb.b.setInsertionPointToStart(trailDec);
            storeSlot(enSlot, {mb.cI16(TAG_I32), mb.i32ToPay(prevIdx)});
            mlir::cf::BranchOp::create(mb.b, loc(), trailHdr);

            mb.b.setInsertionPointToStart(sliceB);
            return emitStrSliceSlot(sSlot, mb.payToI32(loadSlot(stSlot).pay), mb.payToI32(loadSlot(enSlot).pay));
          }
          if (e->op == "toUpperCase") {
            return emitStrToCaseSlot(sSlot, true);
          }
          if (e->op == "toLowerCase") {
            return emitStrToCaseSlot(sSlot, false);
          }
          if (e->op == "split") {
            auto outArr = rootVal(emitAllocEmptyArray(), "string[]");
            if (e->args.empty() || !e->args[0] || e->args[0]->kind == "undef") {
              emitArrayPushSlot(outArr, loadSlot(sSlot));
              return loadSlot(outArr);
            }
            auto sepSlot = rootVal(lowerExpr(e->args[0].get()), "string");
            auto sLen = emitStrLenVal(loadSlot(sSlot));
            auto sepLen = emitStrLenVal(loadSlot(sepSlot));
            auto posSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto isEmptySep = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, sepLen, mb.cI32(0));
            auto *charHdr = createBlock();
            auto *charBody = createBlock();
            auto *loopHdr = createBlock();
            auto *loopFound = createBlock();
            auto *loopTail = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isEmptySep, charHdr, loopHdr);

            // Empty separator: split by UTF-16 code units
            mb.b.setInsertionPointToStart(charHdr);
            emitFuelCheck(2);
            auto curCharPos = mb.payToI32(loadSlot(posSlot).pay);
            auto hasMoreChar = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, curCharPos, sLen);
            mlir::cf::CondBranchOp::create(mb.b, loc(), hasMoreChar, charBody, doneB);
            mb.b.setInsertionPointToStart(charBody);
            auto nextCharPos = mlir::arith::AddIOp::create(mb.b, loc(), curCharPos, mb.cI32(1));
            auto chPart = emitStrSliceSlot(sSlot, curCharPos, nextCharPos);
            emitArrayPushSlot(outArr, chPart);
            storeSlot(posSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextCharPos)});
            mlir::cf::BranchOp::create(mb.b, loc(), charHdr);

            // Non-empty separator
            mb.b.setInsertionPointToStart(loopHdr);
            emitFuelCheck(2);
            auto curPos = mb.payToI32(loadSlot(posSlot).pay);
            auto foundBox = emitStrSearchImpl(sSlot, sepSlot, curPos, false, false);
            auto foundIdx = mb.payToI32(foundBox.pay);
            auto notFound = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, foundIdx, mb.cI32(-1));
            mlir::cf::CondBranchOp::create(mb.b, loc(), notFound, loopTail, loopFound);
            mb.b.setInsertionPointToStart(loopFound);
            auto segPart = emitStrSliceSlot(sSlot, curPos, foundIdx);
            emitArrayPushSlot(outArr, segPart);
            auto advPos = mlir::arith::AddIOp::create(mb.b, loc(), foundIdx, sepLen);
            storeSlot(posSlot, {mb.cI16(TAG_I32), mb.i32ToPay(advPos)});
            mlir::cf::BranchOp::create(mb.b, loc(), loopHdr);
            mb.b.setInsertionPointToStart(loopTail);
            auto tailPart = emitStrSliceSlot(sSlot, curPos, sLen);
            emitArrayPushSlot(outArr, tailPart);
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);

            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(outArr);
          }
          mb.error = "[unified-mlir-unsupported-expr] unsupported string op '" + e->op + "'";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        });
      }

      if (e->kind == "arr_op") {
        BoxedVal rawArr = lowerExpr(e->receiver.get());
        std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
        std::string arrElemTy = e->receiver ? unwrapArrayElemTypeAot(e->receiver->type) : "";
        return withOptionalRecv(rawArr, e->optional, e->type, [&](BoxedVal arr) -> BoxedVal {
          auto arrSlot = rootVal(arr, recvBaseTy);
          if (e->op == "length") {
            auto l = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
            return {mb.cI16(TAG_U32), mb.i32ToPay(l)};
          }
          if (e->op == "push") {
            if (e->args.empty()) {
              return {mb.cI16(TAG_U32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))};
            }
            mlir::Value newLen = mb.cI32(0);
            for (const auto &a : e->args) {
              if (a && a->kind == "spread") {
                auto srcSlot = rootVal(lowerExpr(a->left.get()), a->left ? a->left->type : "");
                emitArrayCopyIntoSlot(arrSlot, srcSlot, a->left ? llvm::StringRef(a->left->type) : llvm::StringRef(""));
                newLen = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
              } else {
                BoxedVal ev = lowerExpr(a.get());
                newLen = emitArrayPushSlot(arrSlot, ev);
              }
            }
            return {mb.cI16(TAG_U32), mb.i32ToPay(newLen)};
          }
          if (e->op == "pop") {
            if (mb.isTsfgRt) {
              auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
              if (mb.isWin64) {
                mb.callVoid("tsfg_rt_array_pop", {tmpValBuf, engArg, arrPtr});
                emitCheckTrapOrExc();
                return mb.loadTsfgVal(tmpValBuf);
              }
              auto pair = mb.callRet("tsfg_rt_array_pop", mb.sysvPairTy, {engArg, arrPtr});
              emitCheckTrapOrExc();
              return mb.unpackSysvTsfgVal(pair);
            }
            auto resSlot = rootVal({mb.cI16(TAG_UNDEF), mb.cI64(0)}, e->type);
            auto l = mb.callRet("tsfg_eng_arr_len", mb.i32Ty, {engArg, loadSlot(arrSlot).pay});
            auto hasEl = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, l, mb.cI32(0));
            auto *nonEmptyB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), hasEl, nonEmptyB, doneB);
            mb.b.setInsertionPointToStart(nonEmptyB);
            auto last = mlir::arith::SubIOp::create(mb.b, loc(), l, mb.cI32(1));
            auto lv = emitContainerGetVal(loadSlot(arrSlot), last, recvBaseTy);
            storeSlot(resSlot, lv);
            emitArrayResizeShrinkSlot(arrSlot, last);
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (e->op == "includes" || e->op == "indexOf") {
            bool isInc = (e->op == "includes");
            auto valSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr));
            BoxedVal fromRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                   ? lowerExpr(e->args[1].get())
                                   : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
            auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
            auto startIdx = emitClampArrIndexVal(fromRaw, len32, mb.cI32(0));
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(startIdx)}, "i32");
            auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
            auto resSlot = rootVal(isInc ? BoxedVal{mb.cI16(TAG_BOOL), mb.cI64(0)}
                                         : BoxedVal{mb.cI16(TAG_I32), mb.i32ToPay(mb.cI32(-1))},
                                   e->type);
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *foundB = createBlock();
            auto *stepB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto cl = mb.payToI32(loadSlot(lenSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            auto el = emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy);
            auto targetV = loadSlot(valSlot);
            auto eq = mb.callFuncRet("tsfg_strict_eq_helper", mb.i1Ty,
                                     {engArg, el.tag, el.pay, targetV.tag, targetV.pay, mb.cI1(isInc)});
            mlir::cf::CondBranchOp::create(mb.b, loc(), eq, foundB, stepB);
            mb.b.setInsertionPointToStart(foundB);
            if (isInc) storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
            else storeSlot(resSlot, loadSlot(idxSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(stepB);
            auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (e->op == "lastIndexOf") {
            auto valSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr));
            BoxedVal fromRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                   ? lowerExpr(e->args[1].get())
                                   : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
            auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
            auto last32 = mlir::arith::SubIOp::create(mb.b, loc(), len32, mb.cI32(1));
            mlir::Value startIdx = last32;
            if (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef") {
              auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, fromRaw.tag, mb.cI16(TAG_UNDEF));
              auto f32 = mb.payToI32(fromRaw.pay);
              auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, f32, mb.cI32(0));
              auto fromNeg = mlir::arith::AddIOp::create(mb.b, loc(), len32, f32);
              auto tooHi = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, f32, last32);
              auto fromPos = mlir::arith::SelectOp::create(mb.b, loc(), tooHi, last32, f32);
              auto computed = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, fromNeg, fromPos);
              startIdx = mlir::arith::SelectOp::create(mb.b, loc(), isU, last32, computed);
            }
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(startIdx)}, "i32");
            auto resSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(mb.cI32(-1))}, "i32");
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *foundB = createBlock();
            auto *stepB = createBlock();
            auto *doneB = createBlock();
            auto hasEl = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, len32, mb.cI32(0));
            mlir::cf::CondBranchOp::create(mb.b, loc(), hasEl, hdrB, doneB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, ci, mb.cI32(0));
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            auto el = emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy);
            auto targetV = loadSlot(valSlot);
            auto eq = mb.callFuncRet("tsfg_strict_eq_helper", mb.i1Ty,
                                     {engArg, el.tag, el.pay, targetV.tag, targetV.pay, mb.cI1(false)});
            mlir::cf::CondBranchOp::create(mb.b, loc(), eq, foundB, stepB);
            mb.b.setInsertionPointToStart(foundB);
            storeSlot(resSlot, loadSlot(idxSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(stepB);
            auto ni = mlir::arith::SubIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (e->op == "fill") {
            auto valSlot = rootVal(lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr), arrElemTy);
            BoxedVal stRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                 ? lowerExpr(e->args[1].get())
                                 : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
            auto stRawSlot = rootVal(stRaw, "i32");
            BoxedVal enRaw = (e->args.size() > 2 && e->args[2] && e->args[2]->kind != "undef")
                                 ? lowerExpr(e->args[2].get())
                                 : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
            auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
            auto st32 = emitClampArrIndexVal(loadSlot(stRawSlot), len32, mb.cI32(0));
            auto en32 = emitClampArrIndexVal(enRaw, len32, len32);
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(st32)}, "i32");
            auto enSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(en32)}, "i32");
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto ce = mb.payToI32(loadSlot(enSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, ce);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            emitArraySetSlot(arrSlot, ci, loadSlot(valSlot));
            auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(arrSlot);
          }
          if (e->op == "slice") {
            BoxedVal stRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                                 ? lowerExpr(e->args[0].get())
                                 : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
            auto stRawSlot = rootVal(stRaw, "i32");
            BoxedVal enRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                 ? lowerExpr(e->args[1].get())
                                 : BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
            auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
            auto st32 = emitClampArrIndexVal(loadSlot(stRawSlot), len32, mb.cI32(0));
            auto en32 = emitClampArrIndexVal(enRaw, len32, len32);
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(st32)}, "i32");
            auto enSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(en32)}, "i32");
            auto outSlot = rootVal(emitAllocEmptyArray(), e->type);
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto ce = mb.payToI32(loadSlot(enSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, ce);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            auto el = emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy);
            emitArrayPushSlot(outSlot, el);
            auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(outSlot);
          }
          if (e->op == "concat") {
            auto outSlot = rootVal(emitAllocEmptyArray(), e->type);
            emitArrayCopyIntoSlot(outSlot, arrSlot, recvBaseTy);
            auto appendItem = [&](const LocalSlot &itemSlot, llvm::StringRef itemTy) {
              if (isStaticPureArrayAot(itemTy)) {
                emitArrayCopyIntoSlot(outSlot, itemSlot, itemTy);
              } else if (mayContainArrayAot(itemTy)) {
                BoxedVal iv = loadSlot(itemSlot);
                auto isArr = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                                         iv.tag, mb.cI16(TAG_ARRAY));
                auto *copyB = createBlock();
                auto *pushB = createBlock();
                auto *doneB = createBlock();
                mlir::cf::CondBranchOp::create(mb.b, loc(), isArr, copyB, pushB);
                mb.b.setInsertionPointToStart(copyB);
                emitArrayCopyIntoSlot(outSlot, itemSlot, "");
                mlir::cf::BranchOp::create(mb.b, loc(), doneB);
                mb.b.setInsertionPointToStart(pushB);
                emitArrayPushSlot(outSlot, loadSlot(itemSlot));
                mlir::cf::BranchOp::create(mb.b, loc(), doneB);
                mb.b.setInsertionPointToStart(doneB);
              } else {
                emitArrayPushSlot(outSlot, loadSlot(itemSlot));
              }
            };
            for (const auto &a : e->args) {
              if (a && a->kind == "spread") {
                auto srcSlot = rootVal(lowerExpr(a->left.get()), a->left ? a->left->type : "");
                std::string spreadElemTy = a->left ? unwrapArrayElemTypeAot(a->left->type) : "";
                llvm::StringRef srcTy = a->left ? llvm::StringRef(a->left->type) : llvm::StringRef("");
                if (!mayContainArrayAot(spreadElemTy)) {
                  emitArrayCopyIntoSlot(outSlot, srcSlot, srcTy);
                } else {
                  auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(emitContainerLenVal(loadSlot(srcSlot), srcTy))}, "i32");
                  auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
                  auto *hdrB = createBlock();
                  auto *bodyB = createBlock();
                  auto *doneB = createBlock();
                  mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
                  mb.b.setInsertionPointToStart(hdrB);
                  emitFuelCheck(2);
                  auto ci = mb.payToI32(loadSlot(idxSlot).pay);
                  auto cl = mb.payToI32(loadSlot(lenSlot).pay);
                  auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
                  mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
                  mb.b.setInsertionPointToStart(bodyB);
                  auto elSlot = rootVal(emitContainerGetVal(loadSlot(srcSlot), ci, srcTy), spreadElemTy);
                  appendItem(elSlot, spreadElemTy);
                  auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
                  storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
                  mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
                  mb.b.setInsertionPointToStart(doneB);
                }
              } else {
                auto itemSlot = rootVal(lowerExpr(a.get()), a ? a->type : "");
                appendItem(itemSlot, a ? llvm::StringRef(a->type) : llvm::StringRef(""));
              }
            }
            return loadSlot(outSlot);
          }
          if (e->op == "reverse") {
            auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
            auto half32 = mlir::arith::ShRUIOp::create(mb.b, loc(), len32, mb.cI32(1));
            auto jInit = mlir::arith::SubIOp::create(mb.b, loc(), len32, mb.cI32(1));
            auto iSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto jSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(jInit)}, "i32");
            auto halfSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(half32)}, "i32");
            auto aSlot = allocLocalSlot(arrElemTy);
            auto bSlot = allocLocalSlot(arrElemTy);
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(iSlot).pay);
            auto ch = mb.payToI32(loadSlot(halfSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, ch);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            auto cj = mb.payToI32(loadSlot(jSlot).pay);
            storeSlot(aSlot, emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy));
            storeSlot(bSlot, emitContainerGetVal(loadSlot(arrSlot), cj, recvBaseTy));
            emitArraySetSlot(arrSlot, ci, loadSlot(bSlot));
            emitArraySetSlot(arrSlot, cj, loadSlot(aSlot));
            storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ci, mb.cI32(1)))});
            storeSlot(jSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::SubIOp::create(mb.b, loc(), cj, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(arrSlot);
          }
          if (e->op == "shift") {
            auto resSlot = rootVal({mb.cI16(TAG_UNDEF), mb.cI64(0)}, e->type);
            auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
            auto hasEl = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, len32, mb.cI32(0));
            auto *nonEmptyB = createBlock();
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *resizeB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), hasEl, nonEmptyB, doneB);
            mb.b.setInsertionPointToStart(nonEmptyB);
            storeSlot(resSlot, emitContainerGetVal(loadSlot(arrSlot), mb.cI32(0), recvBaseTy));
            auto last32 = mlir::arith::SubIOp::create(mb.b, loc(), len32, mb.cI32(1));
            auto lastSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(last32)}, "i32");
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto cl = mb.payToI32(loadSlot(lastSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, resizeB);
            mb.b.setInsertionPointToStart(bodyB);
            auto nxt = mlir::arith::AddIOp::create(mb.b, loc(), ci, mb.cI32(1));
            auto v = emitContainerGetVal(loadSlot(arrSlot), nxt, recvBaseTy);
            emitArraySetSlot(arrSlot, ci, v);
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nxt)});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(resizeB);
            emitArrayResizeShrinkSlot(arrSlot, mb.payToI32(loadSlot(lastSlot).pay));
            mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (e->op == "unshift") {
            if (e->args.empty()) {
              return {mb.cI16(TAG_U32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))};
            }
            auto prefixSlot = rootVal(emitAllocEmptyArray());
            for (const auto &a : e->args) {
              if (a && a->kind == "spread") {
                auto srcSlot = rootVal(lowerExpr(a->left.get()), a->left ? a->left->type : "");
                emitArrayCopyIntoSlot(prefixSlot, srcSlot, a->left ? llvm::StringRef(a->left->type) : llvm::StringRef(""));
              } else {
                BoxedVal ev = lowerExpr(a.get());
                emitArrayPushSlot(prefixSlot, ev);
              }
            }
            auto k32 = emitContainerLenVal(loadSlot(prefixSlot), "");
            auto oldLen32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
            auto kSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(k32)}, "i32");
            auto oldLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(oldLen32)}, "i32");
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto hasItems = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, k32, mb.cI32(0));
            auto *growHdr = createBlock();
            auto *growBody = createBlock();
            auto *shiftInit = createBlock();
            auto *shiftHdr = createBlock();
            auto *shiftBody = createBlock();
            auto *copyInit = createBlock();
            auto *copyHdr = createBlock();
            auto *copyBody = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), hasItems, growHdr, doneB);

            mb.b.setInsertionPointToStart(growHdr);
            emitFuelCheck(2);
            auto gi = mb.payToI32(loadSlot(idxSlot).pay);
            auto gk = mb.payToI32(loadSlot(kSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, gi, gk),
                growBody, shiftInit);
            mb.b.setInsertionPointToStart(growBody);
            emitArrayPushSlot(arrSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), gi, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), growHdr);

            mb.b.setInsertionPointToStart(shiftInit);
            auto sStart = mlir::arith::SubIOp::create(mb.b, loc(), mb.payToI32(loadSlot(oldLenSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(sStart)});
            mlir::cf::BranchOp::create(mb.b, loc(), shiftHdr);
            mb.b.setInsertionPointToStart(shiftHdr);
            emitFuelCheck(2);
            auto si = mb.payToI32(loadSlot(idxSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, si, mb.cI32(0)),
                shiftBody, copyInit);
            mb.b.setInsertionPointToStart(shiftBody);
            auto sv = emitContainerGetVal(loadSlot(arrSlot), si, recvBaseTy);
            auto destIdx = mlir::arith::AddIOp::create(mb.b, loc(), si, mb.payToI32(loadSlot(kSlot).pay));
            emitArraySetSlot(arrSlot, destIdx, sv);
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::SubIOp::create(mb.b, loc(), si, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), shiftHdr);

            mb.b.setInsertionPointToStart(copyInit);
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
            mlir::cf::BranchOp::create(mb.b, loc(), copyHdr);
            mb.b.setInsertionPointToStart(copyHdr);
            emitFuelCheck(2);
            auto pi = mb.payToI32(loadSlot(idxSlot).pay);
            auto pk = mb.payToI32(loadSlot(kSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, pi, pk),
                copyBody, doneB);
            mb.b.setInsertionPointToStart(copyBody);
            auto pv = emitContainerGetVal(loadSlot(prefixSlot), pi, "");
            emitArraySetSlot(arrSlot, pi, pv);
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), pi, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), copyHdr);

            mb.b.setInsertionPointToStart(doneB);
            return {mb.cI16(TAG_U32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))};
          }
          if (e->op == "map" || e->op == "filter" || e->op == "find" || e->op == "findIndex" ||
              e->op == "every" || e->op == "some" || e->op == "forEach") {
            const HirExpr *cbExpr = !e->args.empty() ? e->args[0].get() : nullptr;
            auto cbSlot = rootVal(lowerExpr(cbExpr));
            uint16_t cbArity = resolveCallbackArityAot(cbExpr, mb.prog, 1, 3);
            auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))}, "i32");
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto elemSlot = allocLocalSlot(arrElemTy);
            LocalSlot resSlot;
            if (e->op == "map" || e->op == "filter") resSlot = rootVal(emitAllocEmptyArray(), e->type);
            else if (e->op == "findIndex") resSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(mb.cI32(-1))}, "i32");
            else if (e->op == "every") resSlot = rootVal({mb.cI16(TAG_BOOL), mb.cI64(1)}, "bool");
            else if (e->op == "some") resSlot = rootVal({mb.cI16(TAG_BOOL), mb.cI64(0)}, "bool");
            else resSlot = rootVal({mb.cI16(TAG_UNDEF), mb.cI64(0)}, e->type);

            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *stepB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto cl = mb.payToI32(loadSlot(lenSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);

            mb.b.setInsertionPointToStart(bodyB);
            storeSlot(elemSlot, emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy));
            BoxedVal cbRes = emitInvokeClosureSlots(cbSlot, {elemSlot, idxSlot, arrSlot}, cbArity, "");
            if (e->op == "map") {
              emitArrayPushSlot(resSlot, cbRes);
              mlir::cf::BranchOp::create(mb.b, loc(), stepB);
            } else if (e->op == "filter") {
              auto *pushB = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(cbRes), pushB, stepB);
              mb.b.setInsertionPointToStart(pushB);
              emitArrayPushSlot(resSlot, loadSlot(elemSlot));
              mlir::cf::BranchOp::create(mb.b, loc(), stepB);
            } else if (e->op == "find") {
              auto *hitB = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(cbRes), hitB, stepB);
              mb.b.setInsertionPointToStart(hitB);
              storeSlot(resSlot, loadSlot(elemSlot));
              mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            } else if (e->op == "findIndex") {
              auto *hitB = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(cbRes), hitB, stepB);
              mb.b.setInsertionPointToStart(hitB);
              storeSlot(resSlot, loadSlot(idxSlot));
              mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            } else if (e->op == "every") {
              auto *failB = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(cbRes), stepB, failB);
              mb.b.setInsertionPointToStart(failB);
              storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
              mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            } else if (e->op == "some") {
              auto *hitB = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(cbRes), hitB, stepB);
              mb.b.setInsertionPointToStart(hitB);
              storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
              mlir::cf::BranchOp::create(mb.b, loc(), doneB);
            } else {
              mlir::cf::BranchOp::create(mb.b, loc(), stepB);
            }

            mb.b.setInsertionPointToStart(stepB);
            auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);

            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(resSlot);
          }
          if (e->op == "reduce") {
            const HirExpr *cbExpr = !e->args.empty() ? e->args[0].get() : nullptr;
            auto cbSlot = rootVal(lowerExpr(cbExpr));
            uint16_t cbArity = resolveCallbackArityAot(cbExpr, mb.prog, 2, 4);
            bool hasInit = (e->args.size() >= 2 && e->args[1] != nullptr);
            auto accSlot = allocLocalSlot(e->type);
            auto idxSlot = allocLocalSlot("i32");
            if (hasInit) {
              storeSlot(accSlot, lowerExpr(e->args[1].get()));
              storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
            } else {
              // Traps RT_TRAP_BOUNDS if array is empty!
              storeSlot(accSlot, emitContainerGetVal(loadSlot(arrSlot), mb.cI32(0), recvBaseTy));
              storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(1)});
            }
            auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))}, "i32");
            auto elemSlot = allocLocalSlot(arrElemTy);
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto cl = mb.payToI32(loadSlot(lenSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            storeSlot(elemSlot, emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy));
            BoxedVal nextAcc = emitInvokeClosureSlots(cbSlot, {accSlot, elemSlot, idxSlot, arrSlot}, cbArity, e->type);
            storeSlot(accSlot, nextAcc);
            auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(accSlot);
          }
          if (e->op == "join") {
            LocalSlot sepSlot = allocLocalSlot("string");
            if (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef") {
              BoxedVal rawSep = lowerExpr(e->args[0].get());
              storeSlot(sepSlot, rawSep);
              auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq,
                                                     rawSep.tag, mb.cI16(TAG_UNDEF));
              auto *defSepB = createBlock();
              auto *haveSepB = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), isU, defSepB, haveSepB);
              mb.b.setInsertionPointToStart(defSepB);
              storeSlot(sepSlot, emitMakeStrLit(","));
              mlir::cf::BranchOp::create(mb.b, loc(), haveSepB);
              mb.b.setInsertionPointToStart(haveSepB);
            } else {
              storeSlot(sepSlot, emitMakeStrLit(","));
            }
            auto outSlot = rootVal(emitMakeStrLit(""), "string");
            auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(emitContainerLenVal(loadSlot(arrSlot), recvBaseTy))}, "i32");
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto elemStrSlot = allocLocalSlot("string");
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *addSepB = createBlock();
            auto *elemB = createBlock();
            auto *appendB = createBlock();
            auto *stepB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto cl = mb.payToI32(loadSlot(lenSlot).pay);
            auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl);
            mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            auto gt0 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, ci, mb.cI32(0));
            mlir::cf::CondBranchOp::create(mb.b, loc(), gt0, addSepB, elemB);
            mb.b.setInsertionPointToStart(addSepB);
            storeSlot(outSlot, emitStrConcatSlots(outSlot, sepSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), elemB);
            mb.b.setInsertionPointToStart(elemB);
            auto el = emitContainerGetVal(loadSlot(arrSlot), mb.payToI32(loadSlot(idxSlot).pay), recvBaseTy);
            auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, el.tag, mb.cI16(TAG_UNDEF));
            auto isN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, el.tag, mb.cI16(TAG_NULL));
            auto isNullish = mlir::arith::OrIOp::create(mb.b, loc(), isU, isN);
            auto elSlot = rootVal(el, arrElemTy);
            mlir::cf::CondBranchOp::create(mb.b, loc(), isNullish, stepB, appendB);
            mb.b.setInsertionPointToStart(appendB);
            storeSlot(elemStrSlot, emitValToStringBoxed(loadSlot(elSlot)));
            storeSlot(outSlot, emitStrConcatSlots(outSlot, elemStrSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), stepB);
            mb.b.setInsertionPointToStart(stepB);
            auto ni = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(ni)});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(outSlot);
          }
          if (e->op == "splice") {
            auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
            auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
            auto delArrSlot = rootVal(emitAllocEmptyArray());
            auto startSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
            auto delCntSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            if (!e->args.empty()) {
              BoxedVal stRaw = lowerExpr(e->args[0].get());
              auto st32 = mb.payToI32(stRaw.pay);
              auto curLen = mb.payToI32(loadSlot(lenSlot).pay);
              auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, st32, mb.cI32(0));
              auto negAdj = mlir::arith::AddIOp::create(mb.b, loc(), curLen, st32);
              auto negClamped = mlir::arith::SelectOp::create(
                  mb.b, loc(),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, negAdj, mb.cI32(0)),
                  mb.cI32(0), negAdj);
              auto posClamped = mlir::arith::SelectOp::create(
                  mb.b, loc(),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, st32, curLen),
                  curLen, st32);
              auto normSt = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, negClamped, posClamped);
              storeSlot(startSlot, {mb.cI16(TAG_I32), mb.i32ToPay(normSt)});
              auto maxDel = mlir::arith::SubIOp::create(mb.b, loc(), curLen, normSt);
              if (e->args.size() < 2 || !e->args[1] || e->args[1]->kind == "undef") {
                storeSlot(delCntSlot, {mb.cI16(TAG_I32), mb.i32ToPay(maxDel)});
              } else {
                auto maxDelSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(maxDel)}, "i32");
                BoxedVal dRaw = lowerExpr(e->args[1].get());
                auto md = mb.payToI32(loadSlot(maxDelSlot).pay);
                auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, dRaw.tag, mb.cI16(TAG_UNDEF));
                auto d32 = mb.payToI32(dRaw.pay);
                auto dLo = mlir::arith::SelectOp::create(
                    mb.b, loc(),
                    mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, d32, mb.cI32(0)),
                    mb.cI32(0), d32);
                auto dHi = mlir::arith::SelectOp::create(
                    mb.b, loc(),
                    mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, dLo, md),
                    md, dLo);
                auto normDel = mlir::arith::SelectOp::create(mb.b, loc(), isU, md, dHi);
                storeSlot(delCntSlot, {mb.cI16(TAG_I32), mb.i32ToPay(normDel)});
              }
            }
            auto insSlot = rootVal(emitAllocEmptyArray());
            for (size_t ai = 2; ai < e->args.size(); ++ai) {
              const auto &a = e->args[ai];
              if (a && a->kind == "spread") {
                auto srcSlot = rootVal(lowerExpr(a->left.get()), a->left ? a->left->type : "");
                emitArrayCopyIntoSlot(insSlot, srcSlot, a->left ? llvm::StringRef(a->left->type) : llvm::StringRef(""));
              } else {
                BoxedVal ev = lowerExpr(a.get());
                emitArrayPushSlot(insSlot, ev);
              }
            }
            auto insLen32 = emitContainerLenVal(loadSlot(insSlot), "");
            auto insLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(insLen32)}, "i32");
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");

            // 1. Copy deleted elements into delArrSlot
            auto *delHdr = createBlock();
            auto *delBody = createBlock();
            auto *shiftCheck = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), delHdr);
            mb.b.setInsertionPointToStart(delHdr);
            emitFuelCheck(2);
            auto di = mb.payToI32(loadSlot(idxSlot).pay);
            auto dc = mb.payToI32(loadSlot(delCntSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, di, dc),
                delBody, shiftCheck);
            mb.b.setInsertionPointToStart(delBody);
            auto dSrc = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(startSlot).pay), di);
            emitArrayPushSlot(delArrSlot, emitContainerGetVal(loadSlot(arrSlot), dSrc, recvBaseTy));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), di, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), delHdr);

            // 2. Shift tail left (shrink) or right (grow)
            mb.b.setInsertionPointToStart(shiftCheck);
            auto stV = mb.payToI32(loadSlot(startSlot).pay);
            auto delV = mb.payToI32(loadSlot(delCntSlot).pay);
            auto insV = mb.payToI32(loadSlot(insLenSlot).pay);
            auto origLenV = mb.payToI32(loadSlot(lenSlot).pay);
            auto tailStartV = mlir::arith::AddIOp::create(mb.b, loc(), stV, delV);
            auto tailLenV = mlir::arith::SubIOp::create(mb.b, loc(), origLenV, tailStartV);
            auto newLenV = mlir::arith::AddIOp::create(mb.b, loc(), mlir::arith::SubIOp::create(mb.b, loc(), origLenV, delV), insV);
            auto tailStartSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(tailStartV)}, "i32");
            auto tailLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(tailLenV)}, "i32");
            auto newLenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(newLenV)}, "i32");

            auto isShrink = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, insV, delV);
            auto *shrinkInit = createBlock();
            auto *shLHdr = createBlock();
            auto *shLBody = createBlock();
            auto *shLResize = createBlock();
            auto *growChk = createBlock();
            auto *growInit = createBlock();
            auto *grHdr = createBlock();
            auto *grBody = createBlock();
            auto *shRInit = createBlock();
            auto *shRHdr = createBlock();
            auto *shRBody = createBlock();
            auto *insInit = createBlock();
            auto *insHdr = createBlock();
            auto *insBody = createBlock();
            auto *doneB = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), isShrink, shrinkInit, growChk);

            mb.b.setInsertionPointToStart(shrinkInit);
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
            mlir::cf::BranchOp::create(mb.b, loc(), shLHdr);
            mb.b.setInsertionPointToStart(shLHdr);
            emitFuelCheck(2);
            auto sli = mb.payToI32(loadSlot(idxSlot).pay);
            auto sln = mb.payToI32(loadSlot(tailLenSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, sli, sln),
                shLBody, shLResize);
            mb.b.setInsertionPointToStart(shLBody);
            auto srcI = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(tailStartSlot).pay), sli);
            auto valL = emitContainerGetVal(loadSlot(arrSlot), srcI, recvBaseTy);
            auto dstI = mlir::arith::AddIOp::create(
                mb.b, loc(),
                mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(startSlot).pay), mb.payToI32(loadSlot(insLenSlot).pay)),
                sli);
            emitArraySetSlot(arrSlot, dstI, valL);
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), sli, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), shLHdr);
            mb.b.setInsertionPointToStart(shLResize);
            emitArrayResizeShrinkSlot(arrSlot, mb.payToI32(loadSlot(newLenSlot).pay));
            mlir::cf::BranchOp::create(mb.b, loc(), insInit);

            mb.b.setInsertionPointToStart(growChk);
            auto isGrow = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt,
                                                     mb.payToI32(loadSlot(insLenSlot).pay), mb.payToI32(loadSlot(delCntSlot).pay));
            mlir::cf::CondBranchOp::create(mb.b, loc(), isGrow, growInit, insInit);

            mb.b.setInsertionPointToStart(growInit);
            auto diffV = mlir::arith::SubIOp::create(mb.b, loc(), mb.payToI32(loadSlot(insLenSlot).pay), mb.payToI32(loadSlot(delCntSlot).pay));
            auto diffSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(diffV)}, "i32");
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
            mlir::cf::BranchOp::create(mb.b, loc(), grHdr);
            mb.b.setInsertionPointToStart(grHdr);
            emitFuelCheck(2);
            auto gi = mb.payToI32(loadSlot(idxSlot).pay);
            auto gd = mb.payToI32(loadSlot(diffSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, gi, gd),
                grBody, shRInit);
            mb.b.setInsertionPointToStart(grBody);
            emitArrayPushSlot(arrSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), gi, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), grHdr);

            mb.b.setInsertionPointToStart(shRInit);
            auto lastTail = mlir::arith::SubIOp::create(mb.b, loc(), mb.payToI32(loadSlot(tailLenSlot).pay), mb.cI32(1));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(lastTail)});
            mlir::cf::BranchOp::create(mb.b, loc(), shRHdr);
            mb.b.setInsertionPointToStart(shRHdr);
            emitFuelCheck(2);
            auto sri = mb.payToI32(loadSlot(idxSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, sri, mb.cI32(0)),
                shRBody, insInit);
            mb.b.setInsertionPointToStart(shRBody);
            auto rSrcI = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(tailStartSlot).pay), sri);
            auto valR = emitContainerGetVal(loadSlot(arrSlot), rSrcI, recvBaseTy);
            auto rDstI = mlir::arith::AddIOp::create(
                mb.b, loc(),
                mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(startSlot).pay), mb.payToI32(loadSlot(insLenSlot).pay)),
                sri);
            emitArraySetSlot(arrSlot, rDstI, valR);
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::SubIOp::create(mb.b, loc(), sri, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), shRHdr);

            // 3. Write inserted items into arrSlot[start .. start + insLen)
            mb.b.setInsertionPointToStart(insInit);
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
            mlir::cf::BranchOp::create(mb.b, loc(), insHdr);
            mb.b.setInsertionPointToStart(insHdr);
            emitFuelCheck(2);
            auto ii = mb.payToI32(loadSlot(idxSlot).pay);
            auto in = mb.payToI32(loadSlot(insLenSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ii, in),
                insBody, doneB);
            mb.b.setInsertionPointToStart(insBody);
            auto iv = emitContainerGetVal(loadSlot(insSlot), ii, "");
            auto iDst = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(startSlot).pay), ii);
            emitArraySetSlot(arrSlot, iDst, iv);
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ii, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), insHdr);

            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(delArrSlot);
          }
          if (e->op == "sort") {
            const HirExpr *cbExpr = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                                        ? e->args[0].get()
                                        : nullptr;
            LocalSlot cbSlot;
            uint16_t cbArity = 0;
            if (cbExpr) {
              cbSlot = rootVal(lowerExpr(cbExpr));
              cbArity = resolveCallbackArityAot(cbExpr, mb.prog, 2, 2);
            }
            auto len32 = emitContainerLenVal(loadSlot(arrSlot), recvBaseTy);
            auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
            auto trivial = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sle, len32, mb.cI32(1));
            auto *allocInit = createBlock();
            auto *allocHdr = createBlock();
            auto *allocBody = createBlock();
            auto *wInit = createBlock();
            auto *wHdr = createBlock();
            auto *lInit = createBlock();
            auto *lHdr = createBlock();
            auto *lBody = createBlock();
            auto *mrgHdr = createBlock();
            auto *mrgBody = createBlock();
            auto *drLHdr = createBlock();
            auto *drLBody = createBlock();
            auto *drRHdr = createBlock();
            auto *drRBody = createBlock();
            auto *cpInit = createBlock();
            auto *cpHdr = createBlock();
            auto *cpBody = createBlock();
            auto *lStep = createBlock();
            auto *wStep = createBlock();
            auto *doneB = createBlock();
            auto tmpSlot = rootVal(emitAllocEmptyArray());
            auto wSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(1)}, "i32");
            auto lSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto midSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto rightSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto iSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto jSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto kSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto aSlot = allocLocalSlot(arrElemTy);
            auto bSlot = allocLocalSlot(arrElemTy);
            auto takeRSlot = rootVal({mb.cI16(TAG_BOOL), mb.cI64(0)}, "bool");
            mlir::cf::CondBranchOp::create(mb.b, loc(), trivial, doneB, allocInit);

            mb.b.setInsertionPointToStart(allocInit);
            storeSlot(kSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
            mlir::cf::BranchOp::create(mb.b, loc(), allocHdr);
            mb.b.setInsertionPointToStart(allocHdr);
            emitFuelCheck(2);
            auto ak = mb.payToI32(loadSlot(kSlot).pay);
            auto al = mb.payToI32(loadSlot(lenSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ak, al),
                allocBody, wInit);
            mb.b.setInsertionPointToStart(allocBody);
            emitArrayPushSlot(tmpSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
            storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ak, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), allocHdr);

            mb.b.setInsertionPointToStart(wInit);
            storeSlot(wSlot, {mb.cI16(TAG_I32), mb.cI64(1)});
            mlir::cf::BranchOp::create(mb.b, loc(), wHdr);
            mb.b.setInsertionPointToStart(wHdr);
            emitFuelCheck(2);
            auto cw = mb.payToI32(loadSlot(wSlot).pay);
            auto clen = mb.payToI32(loadSlot(lenSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cw, clen),
                lInit, doneB);

            mb.b.setInsertionPointToStart(lInit);
            storeSlot(lSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
            mlir::cf::BranchOp::create(mb.b, loc(), lHdr);
            mb.b.setInsertionPointToStart(lHdr);
            emitFuelCheck(2);
            auto cl = mb.payToI32(loadSlot(lSlot).pay);
            auto clen2 = mb.payToI32(loadSlot(lenSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cl, clen2),
                lBody, wStep);

            mb.b.setInsertionPointToStart(lBody);
            auto curW = mb.payToI32(loadSlot(wSlot).pay);
            auto rawMid = mlir::arith::AddIOp::create(mb.b, loc(), cl, curW);
            auto cmid = mlir::arith::SelectOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, rawMid, clen2),
                clen2, rawMid);
            auto rawRight = mlir::arith::AddIOp::create(mb.b, loc(), cmid, curW);
            auto cright = mlir::arith::SelectOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, rawRight, clen2),
                clen2, rawRight);
            storeSlot(midSlot, {mb.cI16(TAG_I32), mb.i32ToPay(cmid)});
            storeSlot(rightSlot, {mb.cI16(TAG_I32), mb.i32ToPay(cright)});
            storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(cl)});
            storeSlot(jSlot, {mb.cI16(TAG_I32), mb.i32ToPay(cmid)});
            storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(cl)});
            mlir::cf::BranchOp::create(mb.b, loc(), mrgHdr);

            mb.b.setInsertionPointToStart(mrgHdr);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(iSlot).pay);
            auto cj = mb.payToI32(loadSlot(jSlot).pay);
            auto m1 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, mb.payToI32(loadSlot(midSlot).pay));
            auto m2 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cj, mb.payToI32(loadSlot(rightSlot).pay));
            mlir::cf::CondBranchOp::create(mb.b, loc(), mlir::arith::AndIOp::create(mb.b, loc(), m1, m2), mrgBody, drLHdr);

            mb.b.setInsertionPointToStart(mrgBody);
            storeSlot(aSlot, emitContainerGetVal(loadSlot(arrSlot), ci, recvBaseTy));
            storeSlot(bSlot, emitContainerGetVal(loadSlot(arrSlot), cj, recvBaseTy));
            auto emitDefaultStrCompare = [&]() {
              storeSlot(takeRSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
              BoxedVal av = loadSlot(aSlot);
              BoxedVal bv = loadSlot(bSlot);
              auto bIsU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_UNDEF));
              auto *chkA = createBlock();
              auto *setT = createBlock();
              auto *strB = createBlock();
              auto *scHdr = createBlock();
              auto *scBody = createBlock();
              auto *scLen = createBlock();
              auto *scEnd = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), bIsU, scEnd, chkA);
              mb.b.setInsertionPointToStart(chkA);
              auto aIsU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, av.tag, mb.cI16(TAG_UNDEF));
              mlir::cf::CondBranchOp::create(mb.b, loc(), aIsU, setT, strB);
              mb.b.setInsertionPointToStart(strB);
              auto saSlot = rootVal(emitValToStringBoxed(loadSlot(aSlot)), "string");
              auto sbSlot = rootVal(emitValToStringBoxed(loadSlot(bSlot)), "string");
              auto la = emitStrLenVal(loadSlot(saSlot));
              auto lb = emitStrLenVal(loadSlot(sbSlot));
              auto laSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(la)}, "i32");
              auto lbSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(lb)}, "i32");
              auto ml = mlir::arith::SelectOp::create(
                  mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, la, lb), la, lb);
              auto mlSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(ml)}, "i32");
              auto sciSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
              mlir::cf::BranchOp::create(mb.b, loc(), scHdr);
              mb.b.setInsertionPointToStart(scHdr);
              emitFuelCheck(2);
              auto sci = mb.payToI32(loadSlot(sciSlot).pay);
              auto sml = mb.payToI32(loadSlot(mlSlot).pay);
              mlir::cf::CondBranchOp::create(
                  mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, sci, sml),
                  scBody, scLen);
              mb.b.setInsertionPointToStart(scBody);
              auto ca = emitStrCharCodeAtVal(loadSlot(saSlot), sci);
              auto cb = emitStrCharCodeAtVal(loadSlot(sbSlot), sci);
              auto *chkLt = createBlock();
              auto *scNext = createBlock();
              mlir::cf::CondBranchOp::create(
                  mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, ca, cb),
                  setT, chkLt);
              mb.b.setInsertionPointToStart(chkLt);
              mlir::cf::CondBranchOp::create(
                  mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ca, cb),
                  scEnd, scNext);
              mb.b.setInsertionPointToStart(scNext);
              storeSlot(sciSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), sci, mb.cI32(1)))});
              mlir::cf::BranchOp::create(mb.b, loc(), scHdr);
              mb.b.setInsertionPointToStart(scLen);
              auto gtLen = mlir::arith::CmpIOp::create(
                  mb.b, loc(), mlir::arith::CmpIPredicate::sgt,
                  mb.payToI32(loadSlot(laSlot).pay), mb.payToI32(loadSlot(lbSlot).pay));
              storeSlot(takeRSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(gtLen)});
              mlir::cf::BranchOp::create(mb.b, loc(), scEnd);
              mb.b.setInsertionPointToStart(setT);
              storeSlot(takeRSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
              mlir::cf::BranchOp::create(mb.b, loc(), scEnd);
              mb.b.setInsertionPointToStart(scEnd);
            };
            if (cbExpr) {
              auto cbVal = loadSlot(cbSlot);
              auto cbIsU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cbVal.tag, mb.cI16(TAG_UNDEF));
              auto *useDefB = createBlock();
              auto *useCbB = createBlock();
              auto *cmpJoin = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), cbIsU, useDefB, useCbB);
              mb.b.setInsertionPointToStart(useDefB);
              emitDefaultStrCompare();
              mlir::cf::BranchOp::create(mb.b, loc(), cmpJoin);
              mb.b.setInsertionPointToStart(useCbB);
              BoxedVal cmpRes = emitInvokeClosureSlots(cbSlot, {aSlot, bSlot}, cbArity, "");
              auto fromI32 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(cmpRes.pay)).getResult();
              auto fromU32 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(cmpRes.pay)).getResult();
              auto fromI64 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, cmpRes.pay).getResult();
              auto fromU64 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, cmpRes.pay).getResult();
              auto fromF32 = mb.payToF64(cmpRes.pay, "f32");
              auto asF64 = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, cmpRes.pay).getResult();
              mlir::Value d = fromI32;
              d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cmpRes.tag, mb.cI16(TAG_U32)), fromU32, d);
              d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cmpRes.tag, mb.cI16(TAG_I64)), fromI64, d);
              d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cmpRes.tag, mb.cI16(TAG_U64)), fromU64, d);
              d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cmpRes.tag, mb.cI16(TAG_F32)), fromF32, d);
              d = mlir::arith::SelectOp::create(mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cmpRes.tag, mb.cI16(TAG_F64)), asF64, d);
              auto zeroF = mlir::arith::ConstantFloatOp::create(mb.b, loc(), llvm::cast<mlir::FloatType>(mb.f64Ty), llvm::APFloat(0.0));
              auto gtZero = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGT, d, zeroF);
              storeSlot(takeRSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(gtZero)});
              mlir::cf::BranchOp::create(mb.b, loc(), cmpJoin);
              mb.b.setInsertionPointToStart(cmpJoin);
            } else {
              emitDefaultStrCompare();
            }

            auto *pickL = createBlock();
            auto *pickR = createBlock();
            auto *picked = createBlock();
            mlir::cf::CondBranchOp::create(mb.b, loc(), toCondI1(loadSlot(takeRSlot)), pickR, pickL);
            mb.b.setInsertionPointToStart(pickL);
            emitArraySetSlot(tmpSlot, mb.payToI32(loadSlot(kSlot).pay), loadSlot(aSlot));
            storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(iSlot).pay), mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), picked);
            mb.b.setInsertionPointToStart(pickR);
            emitArraySetSlot(tmpSlot, mb.payToI32(loadSlot(kSlot).pay), loadSlot(bSlot));
            storeSlot(jSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(jSlot).pay), mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), picked);
            mb.b.setInsertionPointToStart(picked);
            storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(kSlot).pay), mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), mrgHdr);

            // Drain left
            mb.b.setInsertionPointToStart(drLHdr);
            emitFuelCheck(2);
            auto dli = mb.payToI32(loadSlot(iSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, dli, mb.payToI32(loadSlot(midSlot).pay)),
                drLBody, drRHdr);
            mb.b.setInsertionPointToStart(drLBody);
            auto dlv = emitContainerGetVal(loadSlot(arrSlot), dli, recvBaseTy);
            emitArraySetSlot(tmpSlot, mb.payToI32(loadSlot(kSlot).pay), dlv);
            storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), dli, mb.cI32(1)))});
            storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(kSlot).pay), mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), drLHdr);

            // Drain right
            mb.b.setInsertionPointToStart(drRHdr);
            emitFuelCheck(2);
            auto drj = mb.payToI32(loadSlot(jSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, drj, mb.payToI32(loadSlot(rightSlot).pay)),
                drRBody, cpInit);
            mb.b.setInsertionPointToStart(drRBody);
            auto drv = emitContainerGetVal(loadSlot(arrSlot), drj, recvBaseTy);
            emitArraySetSlot(tmpSlot, mb.payToI32(loadSlot(kSlot).pay), drv);
            storeSlot(jSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), drj, mb.cI32(1)))});
            storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(kSlot).pay), mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), drRHdr);

            // Copy back tmp[left..right) -> arr[left..right)
            mb.b.setInsertionPointToStart(cpInit);
            storeSlot(kSlot, loadSlot(lSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), cpHdr);
            mb.b.setInsertionPointToStart(cpHdr);
            emitFuelCheck(2);
            auto cpk = mb.payToI32(loadSlot(kSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, cpk, mb.payToI32(loadSlot(rightSlot).pay)),
                cpBody, lStep);
            mb.b.setInsertionPointToStart(cpBody);
            auto cpv = emitContainerGetVal(loadSlot(tmpSlot), cpk, "");
            emitArraySetSlot(arrSlot, cpk, cpv);
            storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), cpk, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), cpHdr);

            mb.b.setInsertionPointToStart(lStep);
            storeSlot(lSlot, loadSlot(rightSlot));
            mlir::cf::BranchOp::create(mb.b, loc(), lHdr);

            mb.b.setInsertionPointToStart(wStep);
            auto nextW = mlir::arith::MulIOp::create(mb.b, loc(), mb.payToI32(loadSlot(wSlot).pay), mb.cI32(2));
            storeSlot(wSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextW)});
            mlir::cf::BranchOp::create(mb.b, loc(), wHdr);

            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(arrSlot);
          }
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        });
      }

      if (e->kind == "map_op") {
        if (!mb.isTsfgRt) {
          mb.error = "[unified-mlir-common-engine] map_op '" + e->op +
                     "' requires --runtime-abi=tsfg_rt (unsupported on common_engine ABI)";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        if (e->op == "new") {
          auto mp = mb.callRet("tsfg_rt_alloc_map", mb.ptrTy, {engArg});
          emitCheckTrapOrExc();
          return {mb.cI16(TAG_MAP), mb.ptrToPay(mp)};
        }
        if (!e->receiver) {
          mb.error = "[unified-mlir-map-op] invalid or unsupported map_op '" + e->op + "' (missing receiver)";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        const bool isRecvOnly = (e->op == "size" || e->op == "clear" || e->op == "keys" || e->op == "values" || e->op == "entries");
        const bool isArg1Op = (e->op == "get" || e->op == "has" || e->op == "delete");
        const bool isSetOp = (e->op == "set");
        if ((!isRecvOnly && !isArg1Op && !isSetOp) ||
            (isArg1Op && (e->args.size() < 1 || !e->args[0])) ||
            (isSetOp && (e->args.size() < 2 || !e->args[0] || !e->args[1]))) {
          mb.error = "[unified-mlir-map-op] invalid or unsupported map_op '" + e->op + "'";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        BoxedVal rawRecv = lowerExpr(e->receiver.get());
        return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal m) -> BoxedVal {
          if (e->op == "size") {
            return {mb.cI16(TAG_I32), mb.i32ToPay(mb.callRet("tsfg_rt_map_size", mb.i32Ty, {mb.payToPtr(m.pay)}))};
          }
          if (e->op == "clear") {
            mb.callVoid("tsfg_rt_map_clear", {engArg, mb.payToPtr(m.pay)});
            emitCheckTrapOrExc();
            return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
          }
          if (e->op == "entries" || e->op == "keys" || e->op == "values") {
            auto entPtr = mb.callRet("tsfg_rt_map_entries", mb.ptrTy, {engArg, mb.payToPtr(m.pay)});
            emitCheckTrapOrExc();
            BoxedVal entArr{mb.cI16(TAG_ARRAY), mb.ptrToPay(entPtr)};
            if (e->op == "entries") return entArr;
            auto entSlot = rootVal(entArr);
            auto outSlot = rootVal(emitAllocEmptyArray());
            auto len32 = emitContainerLenVal(loadSlot(entSlot), "");
            auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto cl = mb.payToI32(loadSlot(lenSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl),
                bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            auto pairSlot = rootVal(emitContainerGetVal(loadSlot(entSlot), ci, ""));
            auto el = emitContainerGetVal(loadSlot(pairSlot), mb.cI32(e->op == "keys" ? 0 : 1), "");
            emitArrayPushSlot(outSlot, el);
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ci, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(outSlot);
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
        });
      }

      if (e->kind == "set_op") {
        if (!mb.isTsfgRt) {
          mb.error = "[unified-mlir-common-engine] set_op '" + e->op +
                     "' requires --runtime-abi=tsfg_rt (unsupported on common_engine ABI)";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        if (e->op == "new") {
          auto sp = mb.callRet("tsfg_rt_alloc_set", mb.ptrTy, {engArg});
          emitCheckTrapOrExc();
          return {mb.cI16(TAG_SET), mb.ptrToPay(sp)};
        }
        if (!e->receiver) {
          mb.error = "[unified-mlir-set-op] invalid or unsupported set_op '" + e->op + "' (missing receiver)";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        const bool isRecvOnly = (e->op == "size" || e->op == "clear" || e->op == "keys" || e->op == "values" || e->op == "entries");
        const bool isArg1Op = (e->op == "add" || e->op == "has" || e->op == "delete");
        if ((!isRecvOnly && !isArg1Op) || (isArg1Op && (e->args.size() < 1 || !e->args[0]))) {
          mb.error = "[unified-mlir-set-op] invalid or unsupported set_op '" + e->op + "'";
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        BoxedVal rawRecv = lowerExpr(e->receiver.get());
        return withOptionalRecv(rawRecv, e->optional, e->type, [&](BoxedVal s) -> BoxedVal {
          if (e->op == "size") {
            return {mb.cI16(TAG_I32), mb.i32ToPay(mb.callRet("tsfg_rt_set_size", mb.i32Ty, {mb.payToPtr(s.pay)}))};
          }
          if (e->op == "clear") {
            mb.callVoid("tsfg_rt_set_clear", {engArg, mb.payToPtr(s.pay)});
            emitCheckTrapOrExc();
            return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
          }
          if (e->op == "keys" || e->op == "values" || e->op == "entries") {
            auto valsPtr = mb.callRet("tsfg_rt_set_values", mb.ptrTy, {engArg, mb.payToPtr(s.pay)});
            emitCheckTrapOrExc();
            BoxedVal valsArr{mb.cI16(TAG_ARRAY), mb.ptrToPay(valsPtr)};
            if (e->op == "keys" || e->op == "values") return valsArr;
            auto valsSlot = rootVal(valsArr);
            auto outSlot = rootVal(emitAllocEmptyArray());
            auto len32 = emitContainerLenVal(loadSlot(valsSlot), "");
            auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
            auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
            auto *hdrB = createBlock();
            auto *bodyB = createBlock();
            auto *doneB = createBlock();
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(hdrB);
            emitFuelCheck(2);
            auto ci = mb.payToI32(loadSlot(idxSlot).pay);
            auto cl = mb.payToI32(loadSlot(lenSlot).pay);
            mlir::cf::CondBranchOp::create(
                mb.b, loc(), mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, ci, cl),
                bodyB, doneB);
            mb.b.setInsertionPointToStart(bodyB);
            auto elSlot = rootVal(emitContainerGetVal(loadSlot(valsSlot), ci, ""));
            auto pairSlot = rootVal(emitAllocEmptyArray());
            emitArrayPushSlot(pairSlot, loadSlot(elSlot));
            emitArrayPushSlot(pairSlot, loadSlot(elSlot));
            emitArrayPushSlot(outSlot, loadSlot(pairSlot));
            storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::AddIOp::create(mb.b, loc(), ci, mb.cI32(1)))});
            mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
            mb.b.setInsertionPointToStart(doneB);
            return loadSlot(outSlot);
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
        });
      }

      if (e->kind == "math_op") {
        auto cF64 = [&](double v) -> mlir::Value {
          return mlir::arith::ConstantFloatOp::create(mb.b, loc(), llvm::cast<mlir::FloatType>(mb.f64Ty),
                                                      llvm::APFloat(v));
        };
        auto extractMathF64 = [&](BoxedVal bv, llvm::StringRef srcTy) -> mlir::Value {
          bool dynSrc = srcTy.empty() || srcTy == "unknown" || srcTy == "any" || srcTy == "number" ||
                        srcTy == "f64" || isUnionType(srcTy);
          if (!dynSrc) return mb.payToF64(bv.pay, srcTy);
          auto fromI32 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(bv.pay)).getResult();
          auto fromU32 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, mb.payToI32(bv.pay)).getResult();
          auto fromI64 = mlir::arith::SIToFPOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
          auto fromU64 = mlir::arith::UIToFPOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
          auto fromF32 = mb.payToF64(bv.pay, "f32");
          auto asF64 = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, bv.pay).getResult();
          mlir::Value d = fromI32;
          d = mlir::arith::SelectOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U32)),
              fromU32, d);
          d = mlir::arith::SelectOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_I64)),
              fromI64, d);
          d = mlir::arith::SelectOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U64)),
              fromU64, d);
          d = mlir::arith::SelectOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_F32)),
              fromF32, d);
          d = mlir::arith::SelectOp::create(
              mb.b, loc(),
              mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_F64)),
              asF64, d);
          return d;
        };
        if (e->op == "imul" && e->args.size() >= 2) {
          BoxedVal a = lowerExpr(e->args[0].get());
          BoxedVal b = lowerExpr(e->args[1].get());
          auto prod = mlir::arith::MulIOp::create(mb.b, loc(), mb.payToI32(a.pay), mb.payToI32(b.pay));
          return {mb.cI16(TAG_I32), mb.i32ToPay(prod)};
        }
        if (e->op == "clz32" && !e->args.empty()) {
          BoxedVal a = lowerExpr(e->args[0].get());
          auto x = mb.payToI32(a.pay);
          auto res = mlir::LLVM::CountLeadingZerosOp::create(mb.b, loc(), mb.i32Ty, x, /*is_zero_poison=*/false);
          return {mb.cI16(TAG_I32), mb.i32ToPay(res)};
        }
        if (e->op == "fround" && !e->args.empty()) {
          BoxedVal a = lowerExpr(e->args[0].get());
          llvm::StringRef srcTy = e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64");
          mlir::Value f = (srcTy == "f32")
                              ? mb.payToF32(a.pay, "f32")
                              : mlir::arith::TruncFOp::create(mb.b, loc(), mb.f32Ty, extractMathF64(a, srcTy),
                                                              mlir::arith::RoundingModeAttr{},
                                                              mlir::arith::FastMathFlagsAttr{})
                                    .getResult();
          return {mb.cI16(TAG_F32), mb.canonF32(f)};
        }
        if (e->op == "sign" && !e->args.empty()) {
          BoxedVal a = lowerExpr(e->args[0].get());
          auto x = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
          auto zero = cF64(0.0);
          auto posOne = cF64(1.0);
          auto negOne = cF64(-1.0);
          auto isPos = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGT, x, zero);
          auto isNeg = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, x, zero);
          mlir::Value res = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, negOne, x).getResult();
          res = mlir::arith::SelectOp::create(mb.b, loc(), isPos, posOne, res).getResult();
          return {mb.cI16(TAG_F64), mb.canonF64(res)};
        }
        if (e->op == "abs" && !e->args.empty()) {
          BoxedVal a = lowerExpr(e->args[0].get());
          if (e->type == "i32") {
            auto x = mb.payToI32(a.pay);
            auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, x, mb.cI32(0));
            auto neg = mlir::arith::SubIOp::create(mb.b, loc(), mb.cI32(0), x);
            return {mb.cI16(TAG_I32), mb.i32ToPay(mlir::arith::SelectOp::create(mb.b, loc(), isNeg, neg, x))};
          }
          auto d = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
          auto bits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, d);
          auto cleared = mlir::arith::AndIOp::create(mb.b, loc(), bits, mb.cI64(0x7fffffffffffffffLL));
          auto absD = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, cleared);
          return {mb.cI16(TAG_F64), mb.canonF64(absD)};
        }
        if ((e->op == "floor" || e->op == "ceil" || e->op == "trunc" || e->op == "sqrt" ||
             e->op == "sin" || e->op == "cos" || e->op == "tan" || e->op == "exp" || e->op == "log") &&
            !e->args.empty()) {
          BoxedVal a = lowerExpr(e->args[0].get());
          auto d = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
          mb.declareExtern(e->op, mb.f64Ty, {mb.f64Ty});
          auto res = mb.callRet(e->op, mb.f64Ty, {d});
          return {mb.cI16(TAG_F64), mb.canonF64(res)};
        }
        if (e->op == "round" && !e->args.empty()) {
          BoxedVal a = lowerExpr(e->args[0].get());
          auto x = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
          auto zero = cF64(0.0);
          auto negZero = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty,
                                                        mb.cI64(static_cast<int64_t>(0x8000000000000000ULL)))
                             .getResult();
          auto half = cF64(0.5);
          auto negHalf = cF64(-0.5);
          auto one = cF64(1.0);
          auto twoPow52 = cF64(4503599627370496.0);
          auto bits = mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, x);
          auto absBits = mlir::arith::AndIOp::create(mb.b, loc(), bits, mb.cI64(0x7fffffffffffffffLL));
          auto absX = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, absBits);
          auto isNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, x, x);
          auto isZero = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, x, zero);
          auto isLargeOrInf = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, absX, twoPow52);
          auto keepSelf = mlir::arith::OrIOp::create(
              mb.b, loc(), mlir::arith::OrIOp::create(mb.b, loc(), isNan, isZero), isLargeOrInf);
          auto inNegHalf = mlir::arith::AndIOp::create(
              mb.b, loc(), mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, x, negHalf),
              mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, x, zero));
          auto inPosHalf = mlir::arith::AndIOp::create(
              mb.b, loc(), mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, x, zero),
              mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OLT, x, half));
          mb.declareExtern("floor", mb.f64Ty, {mb.f64Ty});
          auto fl = mb.callRet("floor", mb.f64Ty, {x});
          auto diff = mlir::arith::SubFOp::create(mb.b, loc(), x, fl);
          auto roundUp = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OGE, diff, half);
          auto flPlus1 = mlir::arith::AddFOp::create(mb.b, loc(), fl, one);
          mlir::Value res = mlir::arith::SelectOp::create(mb.b, loc(), roundUp, flPlus1, fl).getResult();
          res = mlir::arith::SelectOp::create(mb.b, loc(), inPosHalf, zero, res).getResult();
          res = mlir::arith::SelectOp::create(mb.b, loc(), inNegHalf, negZero, res).getResult();
          res = mlir::arith::SelectOp::create(mb.b, loc(), keepSelf, x, res).getResult();
          return {mb.cI16(TAG_F64), mb.canonF64(res)};
        }
        if ((e->op == "min" || e->op == "max") && e->args.size() >= 2) {
          BoxedVal a = lowerExpr(e->args[0].get());
          BoxedVal b = lowerExpr(e->args[1].get());
          auto da = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
          auto db = extractMathF64(b, e->args[1] ? llvm::StringRef(e->args[1]->type) : llvm::StringRef("f64"));
          auto anyNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, da, db);
          auto pred = (e->op == "min") ? mlir::arith::CmpFPredicate::OLT : mlir::arith::CmpFPredicate::OGT;
          auto cmp = mlir::arith::CmpFOp::create(mb.b, loc(), pred, da, db);
          auto zero = cF64(0.0);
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
        if (e->op == "pow" && e->args.size() >= 2) {
          BoxedVal a = lowerExpr(e->args[0].get());
          BoxedVal b = lowerExpr(e->args[1].get());
          auto dx = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
          auto dy = extractMathF64(b, e->args[1] ? llvm::StringRef(e->args[1]->type) : llvm::StringRef("f64"));
          auto zero = cF64(0.0);
          auto one = cF64(1.0);
          auto posInf = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty,
                                                       mb.cI64(static_cast<int64_t>(0x7ff0000000000000ULL)))
                            .getResult();
          auto qnanF = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty,
                                                      mb.cI64(static_cast<int64_t>(0x7ff8000000000000ULL)))
                           .getResult();
          auto xAbsBits = mlir::arith::AndIOp::create(
              mb.b, loc(), mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, dx), mb.cI64(0x7fffffffffffffffLL));
          auto yAbsBits = mlir::arith::AndIOp::create(
              mb.b, loc(), mlir::arith::BitcastOp::create(mb.b, loc(), mb.i64Ty, dy), mb.cI64(0x7fffffffffffffffLL));
          auto absX = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, xAbsBits);
          auto absY = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, yAbsBits);
          auto yIsNan = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, dy, dy);
          auto yIsZero = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, dy, zero);
          auto absXIsOne = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, absX, one);
          auto yIsInf = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, absY, posInf);
          auto onePowInf = mlir::arith::AndIOp::create(mb.b, loc(), absXIsOne, yIsInf);
          mb.declareExtern("pow", mb.f64Ty, {mb.f64Ty, mb.f64Ty});
          mlir::Value res = mb.callRet("pow", mb.f64Ty, {dx, dy});
          res = mlir::arith::SelectOp::create(mb.b, loc(), onePowInf, qnanF, res).getResult();
          res = mlir::arith::SelectOp::create(mb.b, loc(), yIsZero, one, res).getResult();
          res = mlir::arith::SelectOp::create(mb.b, loc(), yIsNan, qnanF, res).getResult();
          return {mb.cI16(TAG_F64), mb.canonF64(res)};
        }
        if (e->op == "atan2" && e->args.size() >= 2) {
          BoxedVal a = lowerExpr(e->args[0].get());
          BoxedVal b = lowerExpr(e->args[1].get());
          auto da = extractMathF64(a, e->args[0] ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("f64"));
          auto db = extractMathF64(b, e->args[1] ? llvm::StringRef(e->args[1]->type) : llvm::StringRef("f64"));
          mb.declareExtern("atan2", mb.f64Ty, {mb.f64Ty, mb.f64Ty});
          auto res = mb.callRet("atan2", mb.f64Ty, {da, db});
          return {mb.cI16(TAG_F64), mb.canonF64(res)};
        }
        if ((e->op == "isNaN" || e->op == "Number.isNaN" ||
             e->op == "isFinite" || e->op == "Number.isFinite" ||
             e->op == "Number.isInteger") && !e->args.empty()) {
          BoxedVal a = lowerExpr(e->args[0].get());
          auto resSlot = allocLocalSlot("bool");
          storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
          auto isF64 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_F64));
          auto isF32 = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_F32));
          auto isInt = mlir::arith::OrIOp::create(
              mb.b, loc(),
              mlir::arith::OrIOp::create(
                  mb.b, loc(),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_I32)),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_I64))),
              mlir::arith::OrIOp::create(
                  mb.b, loc(),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_U32)),
                  mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, a.tag, mb.cI16(TAG_U64))));
          auto *f64B = createBlock();
          auto *chkF32B = createBlock();
          auto *f32B = createBlock();
          auto *chkIntB = createBlock();
          auto *doneB = createBlock();
          mlir::cf::CondBranchOp::create(mb.b, loc(), isF64, f64B, chkF32B);

          mb.b.setInsertionPointToStart(f64B);
          mlir::Value r64;
          if (e->op == "isNaN" || e->op == "Number.isNaN") {
            auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, a.pay).getResult();
            r64 = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, d, d).getResult();
          } else {
            auto expMask = mb.cI64(0x7ff0000000000000LL);
            auto expBits = mlir::arith::AndIOp::create(mb.b, loc(), a.pay, expMask);
            auto fin = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, expBits, expMask).getResult();
            if (e->op == "Number.isInteger") {
              auto d = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f64Ty, a.pay).getResult();
              mb.declareExtern("trunc", mb.f64Ty, {mb.f64Ty});
              auto tr = mb.callRet("trunc", mb.f64Ty, {d});
              auto eqTr = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, tr, d).getResult();
              r64 = mlir::arith::AndIOp::create(mb.b, loc(), fin, eqTr).getResult();
            } else {
              r64 = fin;
            }
          }
          storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(r64)});
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);

          mb.b.setInsertionPointToStart(chkF32B);
          mlir::cf::CondBranchOp::create(mb.b, loc(), isF32, f32B, chkIntB);

          mb.b.setInsertionPointToStart(f32B);
          mlir::Value r32;
          auto bits32 = mb.payToI32(a.pay);
          if (e->op == "isNaN" || e->op == "Number.isNaN") {
            auto f = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f32Ty, bits32).getResult();
            r32 = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::UNO, f, f).getResult();
          } else {
            auto expMask32 = mb.cI32(0x7f800000);
            auto expBits32 = mlir::arith::AndIOp::create(mb.b, loc(), bits32, expMask32);
            auto fin = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, expBits32, expMask32).getResult();
            if (e->op == "Number.isInteger") {
              auto f = mlir::arith::BitcastOp::create(mb.b, loc(), mb.f32Ty, bits32).getResult();
              auto d = mlir::arith::ExtFOp::create(mb.b, loc(), mb.f64Ty, f).getResult();
              mb.declareExtern("trunc", mb.f64Ty, {mb.f64Ty});
              auto tr = mb.callRet("trunc", mb.f64Ty, {d});
              auto eqTr = mlir::arith::CmpFOp::create(mb.b, loc(), mlir::arith::CmpFPredicate::OEQ, tr, d).getResult();
              r32 = mlir::arith::AndIOp::create(mb.b, loc(), fin, eqTr).getResult();
            } else {
              r32 = fin;
            }
          }
          storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(r32)});
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);

          mb.b.setInsertionPointToStart(chkIntB);
          if (e->op == "isFinite" || e->op == "Number.isFinite" || e->op == "Number.isInteger") {
            storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.boolToPay(isInt)});
          }
          mlir::cf::BranchOp::create(mb.b, loc(), doneB);

          mb.b.setInsertionPointToStart(doneB);
          return loadSlot(resSlot);
        }
        return {mb.cI16(TAG_F64), mb.cI64(0)};
      }

      if (e->kind == "instanceof") {
        BoxedVal obj = lowerExpr(e->left.get());
        if (e->target == "builtin:Map") {
          auto isMap = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, obj.tag, mb.cI16(TAG_MAP));
          auto nonNull = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, obj.pay, mb.cI64(0));
          return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::AndIOp::create(mb.b, loc(), isMap, nonNull))};
        }
        if (e->target == "builtin:Set") {
          auto isSet = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, obj.tag, mb.cI16(TAG_SET));
          auto nonNull = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, obj.pay, mb.cI64(0));
          return {mb.cI16(TAG_BOOL), mb.boolToPay(mlir::arith::AndIOp::create(mb.b, loc(), isSet, nonNull))};
        }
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
        auto tid = mb.isTsfgRt ? mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {mb.payToPtr(obj.pay)})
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

      if (e->kind == "spread") {
        return lowerExpr(e->left.get());
      }

      if (e->kind == "seq") {
        if (e->op.rfind("console.", 0) == 0) {
          int32_t level = (e->op == "console.warn") ? 1
                          : (e->op == "console.error" || e->op == "console.assert") ? 2 : 0;
          if (e->op == "console.assert") {
            size_t argStart = 0;
            mlir::Block *failB = nullptr;
            mlir::Block *doneB = nullptr;
            if (!e->args.empty()) {
              BoxedVal condVal = lowerExpr(e->args[0].get());
              mlir::Value truthy = toCondI1(condVal);
              failB = createBlock();
              doneB = createBlock();
              mlir::cf::CondBranchOp::create(mb.b, loc(), truthy, doneB, failB);
              mb.b.setInsertionPointToStart(failB);
              argStart = 1;
            }
            if (argStart >= e->args.size()) {
              auto msgSlot = rootVal(emitMakeStrLit("Assertion failed"), "string");
              emitConsoleWriteSlot(msgSlot, level);
            } else {
              auto msgSlot = rootVal(emitMakeStrLit("Assertion failed:"), "string");
              auto spSlot = rootVal(emitMakeStrLit(" "), "string");
              for (size_t i = argStart; i < e->args.size(); ++i) {
                auto av = lowerExpr(e->args[i].get());
                auto asSlot = rootVal(emitValToStringBoxed(av), "string");
                storeSlot(msgSlot, emitStrConcatSlots(msgSlot, spSlot));
                storeSlot(msgSlot, emitStrConcatSlots(msgSlot, asSlot));
              }
              emitConsoleWriteSlot(msgSlot, level);
            }
            if (doneB) {
              mlir::cf::BranchOp::create(mb.b, loc(), doneB);
              mb.b.setInsertionPointToStart(doneB);
            }
          } else {
            if (e->args.empty()) {
              auto msgSlot = rootVal(emitMakeStrLit(""), "string");
              emitConsoleWriteSlot(msgSlot, level);
            } else {
              auto spSlot = rootVal(emitMakeStrLit(" "), "string");
              auto firstStr = emitValToStringBoxed(lowerExpr(e->args[0].get()));
              auto msgSlot = rootVal(firstStr, "string");
              for (size_t i = 1; i < e->args.size(); ++i) {
                auto av = lowerExpr(e->args[i].get());
                auto asSlot = rootVal(emitValToStringBoxed(av), "string");
                storeSlot(msgSlot, emitStrConcatSlots(msgSlot, spSlot));
                storeSlot(msgSlot, emitStrConcatSlots(msgSlot, asSlot));
              }
              emitConsoleWriteSlot(msgSlot, level);
            }
          }
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        BoxedVal last{mb.cI16(TAG_UNDEF), mb.cI64(0)};
        for (const auto &a : e->args) last = lowerExpr(a.get());
        return last;
      }

      mb.error = "[unified-mlir-unsupported-expr] unknown HIR expr kind '" + e->kind + "'";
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
        if (s.kind == "for" && s.freshEnv) emitCloneOwnEnv();
        if (s.kind == "for" && s.init) lowerStmt(*s.init);
        auto *hdrB = createBlock();
        auto *bodyB = createBlock();
        auto *stepB = createBlock();
        auto *exitLoopB = createBlock();
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), s.kind == "do_while" ? bodyB : hdrB);

        mb.b.setInsertionPointToStart(hdrB);
        if (s.kind != "do_while") emitFuelCheck(2);
        if (s.cond) {
          mlir::Value c = toCondI1(lowerExpr(s.cond.get()));
          if (!isTerminated()) mlir::cf::CondBranchOp::create(mb.b, loc(), c, bodyB, exitLoopB);
        } else {
          mlir::cf::BranchOp::create(mb.b, loc(), bodyB);
        }

        loopStack.push_back({std::move(loopLabels), stepB, exitLoopB, tryStack.size(), spanScopes.size()});
        mb.b.setInsertionPointToStart(bodyB);
        if (s.kind == "do_while") emitFuelCheck(2);
        if ((s.kind == "while" || s.kind == "do_while") && s.freshEnv) emitCloneOwnEnv();
        pushScope();
        lowerStmts(s.body);
        popScope();
        if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, loc(), stepB);
        loopStack.pop_back();

        mb.b.setInsertionPointToStart(stepB);
        if (s.kind == "for" && s.freshEnv) emitCloneOwnEnv();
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
        std::string iterTy = s.expr ? stripNullish(s.expr->type) : "";
        bool isColl = isMapType(iterTy) || isSetType(iterTy);
        if (mb.isTsfgRt && isColl) {
          auto arrPtr = mb.callRet(isMapType(iterTy) ? "tsfg_rt_map_entries" : "tsfg_rt_set_values",
                                   mb.ptrTy, {engArg, mb.payToPtr(iterable.pay)});
          emitCheckTrapOrExc();
          iterable = {mb.cI16(TAG_ARRAY), mb.ptrToPay(arrPtr)};
        }
        auto iterSlot = allocLocalSlot(isColl ? "Array<unknown>" : (s.expr ? s.expr->type : ""));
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
        if (s.freshEnv) emitCloneOwnEnv();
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

        auto emitTakeExc = [&]() -> BoxedVal {
          if (mb.isTsfgRt) {
            if (mb.isWin64) {
              mb.callVoid("tsfg_rt_take_exc", {tmpValBuf, engArg});
              return mb.loadTsfgVal(tmpValBuf);
            }
            return mb.unpackSysvTsfgVal(mb.callRet("tsfg_rt_take_exc", mb.sysvPairTy, {engArg}));
          }
          return {mb.callRet("tsfg_eng_take_exc_tag", mb.i16Ty, {engArg}),
                  mb.callRet("tsfg_eng_take_exc_payload", mb.i64Ty, {engArg})};
        };
        auto emitRestoreExc = [&](BoxedVal v) {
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
        };

        if (s.hasCatch && catchBlk) {
          mb.b.setInsertionPointToStart(catchBlk);
          BoxedVal excVal = emitTakeExc();
          auto *rethrowFinBlk = hasFin ? createBlock() : nullptr;
          if (hasFin) tryStack.push_back({rethrowFinBlk, &s.finallyBody, spanScopes.size()});
          pushScope();
          if (s.captured && s.envSlot >= 0) {
            emitEnvStore(0, s.envSlot, excVal, true);
          } else if (!s.catchVar.empty()) {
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
            BoxedVal pendingExc = emitTakeExc();
            auto savedExcSlot = allocLocalSlot("unknown");
            storeSlot(savedExcSlot, pendingExc);
            pushScope();
            lowerStmts(s.finallyBody);
            popScope();
            if (!isTerminated()) {
              emitRestoreExc(loadSlot(savedExcSlot));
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
          BoxedVal pendingExc = emitTakeExc();
          auto savedExcSlot = allocLocalSlot("unknown");
          storeSlot(savedExcSlot, pendingExc);
          pushScope();
          lowerStmts(s.finallyBody);
          popScope();
          if (!isTerminated()) {
            emitRestoreExc(loadSlot(savedExcSlot));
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
      mb.error = "[unified-mlir-unsupported-stmt] unknown HIR stmt kind '" + s.kind + "'";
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
          auto parentEnv = loadEnvArgPtr();
          auto envObj = mb.callRet("tsfg_rt_alloc_env", mb.ptrTy,
                                   {engArg, mb.cI32(nSlots), parentEnv});
          emitCheckTrapOrExc();
          storeSlot(ownEnvLocal, {mb.cI16(TAG_REF), mb.ptrToPay(envObj)});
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
        auto fit = prog.fnIndexById.find(initId);
        if (fit != prog.fnIndexById.end() && prog.functions[fit->second].body.empty()) continue;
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
        std::string aliasSym = "tsfg_hot_" + sanitizeSym(expName);
        if (aliasSym == it->second || module->lookupSymbol(aliasSym)) continue;
        b.setInsertionPointToEnd(module->getBody());
        auto hotTy = b.getFunctionType({ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, {i32Ty});
        auto hotFn = mlir::func::FuncOp::create(b, loc, aliasSym, hotTy);
        auto *hb = hotFn.addEntryBlock();
        b.setInsertionPointToStart(hb);
        auto rv = callFuncRet(it->second, i32Ty,
                              {hb->getArgument(0), hb->getArgument(1), hb->getArgument(2),
                               hb->getArgument(3), hb->getArgument(4)});
        mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{rv});
      }

      // 3. Emit `tsfg_hot_module_fn_count() -> i32` and `tsfg_hot_module_get_fn(i32 idx) -> ptr`
      //    for single-heap full-function hot-patch DLLs (covers every function 0..N-1).
      {
        b.setInsertionPointToEnd(module->getBody());
        auto cntTy = b.getFunctionType({}, {i32Ty});
        auto cntFn = mlir::func::FuncOp::create(b, loc, "tsfg_hot_module_fn_count", cntTy);
        auto *cb = cntFn.addEntryBlock();
        b.setInsertionPointToStart(cb);
        mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cI32(static_cast<int32_t>(prog.functions.size()))});
      }
      {
        b.setInsertionPointToEnd(module->getBody());
        auto getTy = b.getFunctionType({i32Ty}, {ptrTy});
        auto getFn = mlir::func::FuncOp::create(b, loc, "tsfg_hot_module_get_fn", getTy);
        auto *entry = getFn.addEntryBlock();
        auto *defBlk = new mlir::Block();
        getFn.getBody().push_back(defBlk);
        llvm::SmallVector<int32_t, 64> caseVals;
        llvm::SmallVector<mlir::Block *, 64> caseBlks;
        llvm::SmallVector<mlir::ValueRange, 64> caseOperands;
        for (size_t i = 0; i < prog.functions.size(); ++i) {
          const auto &hf = prog.functions[i];
          if (hf.kind == "gpu_kernel") continue;
          auto it = fnSymById.find(hf.id);
          if (it == fnSymById.end()) continue;
          auto *caseBlk = new mlir::Block();
          getFn.getBody().push_back(caseBlk);
          b.setInsertionPointToStart(caseBlk);
          auto fnAddrOp = TsfgFnAddrOp::create(b, loc, mlir::TypeRange{ptrTy}, mlir::ValueRange{});
          fnAddrOp->setAttr("target_sym", b.getStringAttr(it->second));
          mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{fnAddrOp->getResult(0)});
          caseVals.push_back(static_cast<int32_t>(i));
          caseBlks.push_back(caseBlk);
          caseOperands.push_back(mlir::ValueRange{});
        }
        b.setInsertionPointToStart(defBlk);
        mlir::func::ReturnOp::create(b, loc, mlir::ValueRange{cNullPtr()});
        b.setInsertionPointToStart(entry);
        mlir::cf::SwitchOp::create(b, loc, entry->getArgument(0), defBlk, mlir::ValueRange{},
                                   caseVals, caseBlks, caseOperands);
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
        auto fit = prog.fnIndexById.find(initId);
        if (fit != prog.fnIndexById.end() && prog.functions[fit->second].body.empty()) continue;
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
    emitStrictEqHelper();
    emitValToStringHelper();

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
