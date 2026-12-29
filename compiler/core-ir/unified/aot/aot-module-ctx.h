// SPDX-License-Identifier: MIT
// Shared module & function lowering context for Unified HIR -> MLIR -> LLVM AOT.
#pragma once

#include "aot-bounds-elision.h"
#include "aot-dialect.h"
#include "aot-patch-redirect.h"
#include "unified-mlir-aot.h"
#include "mlir/Dialect/Arith/IR/Arith.h"
#include "mlir/Dialect/ControlFlow/IR/ControlFlowOps.h"
#include "mlir/Dialect/Func/IR/FuncOps.h"
#include "mlir/Dialect/LLVMIR/LLVMDialect.h"
#include "mlir/Dialect/SCF/IR/SCF.h"
#include "mlir/IR/Builders.h"
#include "mlir/IR/BuiltinAttributes.h"
#include "mlir/IR/BuiltinOps.h"
#include "mlir/IR/MLIRContext.h"
#include "llvm/ADT/APFloat.h"
#include "llvm/ADT/SmallVector.h"
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <functional>
#include <map>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace tsfg::unified::aot {

std::string sanitizeSym(llvm::StringRef s);
uint16_t defaultTagForType(llvm::StringRef t);
std::vector<llvm::StringRef> splitUnionArmsAot(llvm::StringRef t);
bool isDynamicTypeAot(llvm::StringRef t);
bool isTupleTypeAot(llvm::StringRef t);
bool isArrayLikeTypeAot(llvm::StringRef t);
bool isStaticPureArrayAot(llvm::StringRef t);
bool mayContainArrayAot(llvm::StringRef t);
bool mayBeNullishAot(llvm::StringRef t);
bool mayHoldGcPtrTypeAot(llvm::StringRef t);
std::string unwrapArrayElemTypeAot(llvm::StringRef rawType);
inline uint32_t packedArrayKindForElemTypeAot(llvm::StringRef elemTy) {
  auto t = elemTy.trim();
  if (t == "u8") return 1u;
  if (t == "i8") return 2u;
  if (t == "bool" || t == "boolean") return 3u;
  if (t == "i16") return 4u;
  if (t == "u16") return 5u;
  if (t == "i32") return 6u;
  if (t == "u32") return 7u;
  if (t == "f32") return 8u;
  if (t == "i64") return 9u;
  if (t == "u64") return 10u;
  if (t == "f64" || t == "number") return 11u;
  return 0u;
}
constexpr uint32_t kPackedRefArrayKind = 12u;
bool isPackedRefElemTypeAot(llvm::StringRef elemTy, const HirProgram &prog);
inline uint32_t arrayFastKindForElemTypeAot(llvm::StringRef elemTy, const HirProgram &prog) {
  uint32_t pk = packedArrayKindForElemTypeAot(elemTy);
  if (pk != 0u) return pk;
  return isPackedRefElemTypeAot(elemTy, prog) ? kPackedRefArrayKind : 0u;
}
uint16_t parseFnSigParamCountAot(llvm::StringRef sig, uint16_t fallback);
uint16_t resolveCallbackArityAot(const HirExpr *cbExpr, const HirProgram &prog,
                                 uint16_t defaultArity, uint16_t maxArity);

struct CompactClassLayout {
  uint32_t numScalars = 0;
  uint32_t numEdges = 0;
  std::vector<int32_t> fieldToScalarSlot;
  std::vector<int32_t> fieldToEdgeSlot;
  std::vector<uint16_t> fieldFixedTag;
  std::vector<uint16_t> fieldNullishTag;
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
  bool isWasm32;
  bool isAArch64;
  bool isMachO;
  bool isWin64;
  bool useSret;
  uint32_t ptrBits;
  mlir::Type usizeTy; // i32 on wasm32, i64 on x86_64 / aarch64
  mlir::LLVM::LLVMStructType tsfgValTy;     // { i16, i16, i32, i64 } = 16B
  mlir::LLVM::LLVMStructType shadowFrameTy; // { i64, i32, i32, ptr, usizeTy, ptr } = 40B (64-bit) / 32B (wasm32)
  mlir::LLVM::LLVMStructType sysvPairTy;    // { i64, i64 } for SysV x64 / AAPCS64 / DarwinPCS 16B struct return

  std::map<std::string, mlir::LLVM::LLVMFuncOp> externDecls;
  std::set<std::string> win64SretFns;
  std::map<std::string, std::vector<unsigned>> wasmByvalParams;
  std::map<std::vector<uint16_t>, std::pair<std::string, uint32_t>> strGlobals;
  std::map<std::string, std::pair<std::string, uint32_t>> utf8Globals;
  std::map<std::string, std::string> fnSymById;
  std::map<std::string, uint32_t> fnIdxById;
  std::map<std::string, std::vector<std::string>> subclassesByBase;
  std::map<std::string, uint32_t> staticFieldGlobalSlot;
  uint32_t totalGlobals = 0;
  uint32_t safepointCounter = 1;
  uint32_t nextNoAliasLoopDomId = 1;
  std::vector<bool> fnNeedsEnvParam;
  bool isPartialEmit = false;
  std::vector<bool> emitFnMask;
  std::vector<bool> vmTierFnMask;
  PatchRedirectPlan patchRedirectPlan;
  std::vector<bool> pureScalarNoGcMask;
  std::vector<bool> noGcTriggerMask;
  std::map<uint32_t, std::string> ubFnSymByIdx;
  std::set<uint32_t> escapedFnIndices;
  std::map<std::string, CompactClassLayout> compactClassLayouts;
  std::set<std::string> compact16EligibleTypes;
  std::set<std::string> compact8EligibleTypes;
  std::set<int64_t> instantiatedTypeIds;
  bool allowCompact16Objects = false;
  bool allObjectsCompact16 = false;
  bool moduleUsesCompact8 = false;
  std::map<std::string, std::map<int32_t, std::pair<uint16_t, uint16_t>>> confirmedFieldTags;
  bool progHasSetDeleteOrClear = false;
  bool progHasDynamicPropSet = false;
  bool progHasParallelFor = false;
  std::vector<bool> fnScratchParamsPairwiseDisjoint;
  bool currentFnFastMath = false;
  std::string error;

  MlirModuleBuilder(const HirProgram &p, const AotEmitOptions &o, mlir::MLIRContext &c);

  static void scanEnvAndClosuresInExpr(const HirExpr *e, uint32_t &maxDepth,
                                       std::vector<std::string> &childIds);
  static void scanEnvAndClosuresInStmt(const HirStmt &s, uint32_t &maxDepth,
                                       std::vector<std::string> &childIds);
  int32_t envHopsFromParent(const HirFunction &caller, const std::string &targetParentId) const;
  void computeTransitiveEnvParams();
  bool fnExpectsEnvParam(uint32_t idx) const;
  bool computeEmitFnMask();
  bool shouldEmitFn(uint32_t idx) const;
  bool isVmTierFn(uint32_t idx) const;
  bool hasPatchRedirectSlot(uint32_t idx) const {
    return patchRedirectPlan.enabled && patchRedirectPlan.slotByFnIdx.count(idx) != 0;
  }
  bool isPureScalarNoGcFn(uint32_t idx) const {
    return idx < pureScalarNoGcMask.size() && pureScalarNoGcMask[idx];
  }
  bool isNoGcTriggerFn(uint32_t idx) const {
    return (idx < noGcTriggerMask.size() && noGcTriggerMask[idx]) || isPureScalarNoGcFn(idx);
  }
  bool useLinuxX64FastIntrinsics() const {
    return !isWasm32 && !isAArch64 && !isMachO &&
           (!isWin64 || (!isPartialEmit && !opts.isHotHostModule)) &&
           opts.optLevel >= 2 && opts.aotProfile != AotProfile::DevHotreload;
  }
  bool canUseUnboxedAbi(uint32_t idx) const;
  std::string getUnboxedSym(uint32_t idx) const;
  bool isConfirmedNonGcField(llvm::StringRef ownerType, int32_t fieldIndex, llvm::StringRef fieldName) const;
  bool isConfirmedManagedRefField(llvm::StringRef ownerType, int32_t fieldIndex, llvm::StringRef fieldName) const;
  bool isConfirmedValidFieldSlot(llvm::StringRef ownerType, int32_t fieldIndex,
                                 llvm::StringRef fieldName, int32_t &exactTotalFieldsOut) const;
  void computeWholeProgramTier5Facts(bool hasMixedTier);
  const CompactClassLayout *findCompactClassLayout(llvm::StringRef ownerType) const;
  bool isCompact16Type(llvm::StringRef ownerType) const;
  bool isCompact8Type(llvm::StringRef ownerType) const;
  bool isPureScalarZeroEdgesType(const HirTypeDecl *td) const;
  bool resolveConfirmedFieldStaticTags(llvm::StringRef ownerType, int32_t fieldIndex,
                                       llvm::StringRef fieldName, uint16_t &fixedTagOut,
                                       uint16_t &nullishTagOut) const;
  void emitVmTierCrossStub(uint32_t fnIdx);

  mlir::LLVM::LLVMFuncOp declareExtern(llvm::StringRef name, mlir::Type retTy,
                                       llvm::ArrayRef<mlir::Type> paramTys,
                                       bool markSret = false,
                                       llvm::ArrayRef<unsigned> wasmByvalArgIndices = {});
  void declareRuntimeSymbols();
  std::pair<std::string, uint32_t> internUtf16Global(const std::vector<uint16_t> &units);
  std::pair<std::string, uint32_t> internUtf8Global(llvm::StringRef text);

  mlir::Value cI1(bool v) { return mlir::arith::ConstantIntOp::create(b, loc, v ? 1 : 0, 1); }
  mlir::Value cI8(int64_t v) { return mlir::arith::ConstantIntOp::create(b, loc, v, 8); }
  mlir::Value cI16(int64_t v) { return mlir::arith::ConstantIntOp::create(b, loc, v, 16); }
  mlir::Value cI32(int64_t v) { return mlir::arith::ConstantIntOp::create(b, loc, v, 32); }
  mlir::Value cI64(int64_t v) { return mlir::arith::ConstantIntOp::create(b, loc, v, 64); }
  mlir::Value cUsize(int64_t v) { return isWasm32 ? cI32(v) : cI64(v); }
  mlir::Value cNullPtr() { return mlir::LLVM::ZeroOp::create(b, loc, ptrTy); }

  mlir::Value callVoid(llvm::StringRef sym, mlir::ValueRange args);
  mlir::Value callRet(llvm::StringRef sym, mlir::Type retTy, mlir::ValueRange args);
  void callFuncVoid(llvm::StringRef sym, mlir::ValueRange args);
  mlir::Value callFuncRet(llvm::StringRef sym, mlir::Type retTy, mlir::ValueRange args);

  mlir::Value canonF64(mlir::Value f);
  mlir::Value canonF32(mlir::Value f);
  mlir::Value payToF64(mlir::Value pay, llvm::StringRef tsfgTy);
  mlir::Value payToF32(mlir::Value pay, llvm::StringRef tsfgTy);

  mlir::Value payToI32(mlir::Value pay) { return mlir::arith::TruncIOp::create(b, loc, i32Ty, pay); }
  mlir::Value i32ToPay(mlir::Value v) { return mlir::arith::ExtUIOp::create(b, loc, i64Ty, v); }
  mlir::Value boolToPay(mlir::Value v) { return mlir::arith::ExtUIOp::create(b, loc, i64Ty, v); }
  mlir::Value ptrToPay(mlir::Value p) {
    if (isWasm32) {
      auto p32 = mlir::LLVM::PtrToIntOp::create(b, loc, i32Ty, p);
      return mlir::arith::ExtUIOp::create(b, loc, i64Ty, p32.getResult());
    }
    return mlir::LLVM::PtrToIntOp::create(b, loc, i64Ty, p);
  }
  mlir::Value payToPtr(mlir::Value v) {
    if (isWasm32) {
      auto v32 = mlir::arith::TruncIOp::create(b, loc, i32Ty, v);
      return mlir::LLVM::IntToPtrOp::create(b, loc, ptrTy, v32.getResult());
    }
    return mlir::LLVM::IntToPtrOp::create(b, loc, ptrTy, v);
  }

  mlir::Value isGcPtrTag(mlir::Value tag);
  void emitTsfgRtStrEqHelper();
  void emitStrictEqHelper();
  void emitValToStringHelper();
  void storeTsfgVal(mlir::Value valPtr, BoxedVal v);
  BoxedVal loadTsfgVal(mlir::Value valPtr);
  std::pair<mlir::Value, mlir::Value> packSysvTsfgVal(BoxedVal v);
  BoxedVal unpackSysvTsfgVal(mlir::Value pairVal);
  void collectAllDescendants(const std::string &typeId,
                             std::vector<const HirTypeDecl *> &out) const;

  void emitBootstrapAndExportWrappers();
  void lowerTsfgDomainOps();
  bool run(AotEmitResult &out);
};

struct FnLowerer {
  MlirModuleBuilder &mb;
  const HirFunction &fn;
  uint32_t fnIdx = 0;
  mlir::func::FuncOp funcOp;
  mlir::Block *entryBlk = nullptr;
  mlir::Block *normalExitBlk = nullptr;
  mlir::Block *exitBlk = nullptr;
  mlir::Block *trapExitBlk = nullptr;
  bool buildingUnboxedBody = false;
  bool directUnboxedVmBridge = false;
  uint32_t directVregRetSlots = 0;
  bool suppressDebugLocStores = false;
  bool emittedAnySafepoint = false;
  bool noGcFastFrameActive = false;
  llvm::StringRef pendingArrayLitTargetType;

  mlir::Value engArg;
  mlir::Value envArg;                 // ptr (TsfgRt)
  mlir::Value outValPtr;              // ptr to TsfgVal (TsfgRt)
  mlir::Value directScalarsBasePtr;   // const uint64_t* scalars_base (directUnboxedVmBridge)
  mlir::Value directVregsBasePtr;     // const float* vregs_base (align 16, directUnboxedVmBridge)
  mlir::Value directOutScalarPtr;     // uint64_t* out_scalar (directUnboxedVmBridge)
  mlir::Value directOutVregPtr;       // float* out_vreg (align 16, directUnboxedVmBridge)
  mlir::Value directOutVregAlloca;    // entry <4 x float> or [4 x <4 x float>] (directUnboxedVmBridge)
  mlir::Value curLineAlloca; // ptr to i32 (1-based source line for trap diagnostics)
  mlir::Value curColAlloca;  // ptr to i32 (1-based source column for trap diagnostics)
  LocalSlot envArgLocal;     // GC-rooted frame_mem slot (when expectsEnv || fn.needsEnv)
  LocalSlot ownEnvLocal;     // GC-rooted frame_mem slot (when fn.needsEnv)
  mlir::Value shadowFramePtr;
  mlir::Value frameMemPtr;
  mlir::Operation *frameMemAnchor = nullptr;
  mlir::Value argArrayBuf;    // GC-rooted frame_mem slots for call args
  mlir::Value callEnvScratch; // GC-rooted frame_mem slot for call env
  mlir::Value tmpValBuf;      // GC-rooted frame_mem slot
  mlir::Value tmpValBuf2;     // GC-rooted frame_mem slot

  uint32_t argBufCapacity = 16;
  uint32_t frameSlotCount = 0;
  uint32_t nextFrameSlot = 0;
  std::vector<std::map<std::string, LocalSlot>> scopes;
  std::vector<std::map<std::string, LocalBindingInfo>> bindingScopes;
  LexicalBindingId nextBindingId = 1;
  std::vector<std::vector<LocalSlot>> spanScopes;
  std::vector<std::vector<LocalSlot>> byteViewScopes;
  std::vector<ElidedViewCtx> elidedViewStack;

  // Scope-level cached `{dataPtr, len32}` for ScratchSpan bindings inside `withScratch` & pure callees
  struct CachedScratchSpanPtr {
    mlir::Value dataPtr;
    mlir::Value len32;
    int32_t elemKind = -1;
    bool isWritable = false;
    bool nonEscapingFpBuffer = false;
    mlir::Value fallbackHandlePay{};
    mlir::Value invalidOrOobTrapCode32{};
    bool inferTrapFromNullPtr = false;
    int32_t noAliasDomId = -1;
    int32_t noAliasSlotSeq = -1;
    bool provenValidNonNull = false;
  };
  std::map<LexicalBindingId, CachedScratchSpanPtr> activeScratchSpanPtrs;

  struct CachedByteCursorPtr {
    mlir::Value dataPtr;
    mlir::Value len32;
    mlir::Value offAlloca;
    bool isWriter = false;
  };
  std::map<LexicalBindingId, CachedByteCursorPtr> activeByteCursorPtrs;

  // Scope-level unboxed SIMD SSA values (`vector<2xf32>`, `vector<4xf32>`, `4 x vector<4xf32>`)
  // for immutable non-captured `const v: Vec2f | Vec3f | Vec4f | Quatf | Mat4f` locals
  std::map<LexicalBindingId, mlir::Value> activeUnboxedVec2;
  std::map<LexicalBindingId, mlir::Value> activeUnboxedVec4;
  std::map<LexicalBindingId, std::vector<mlir::Value>> activeUnboxedMat4;

  // Stack-inlined 16-slot GC-rooted SmallVec for non-escaping local `const arr: T[] = []`
  struct SmallVecLocal {
    uint32_t inlineCap = 16;
    mlir::Value lenAlloca;
    LocalSlot spillSlot;
    mlir::Value inlineBufPtr;
    std::string arrTy;
    std::string elemTy;
  };
  std::vector<std::map<std::string, SmallVecLocal>> smallVecScopes;
  const SmallVecLocal *lookupSmallVec(const std::string &name) const;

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
    LocalSlot scratchMarkSlot{};
    bool hasScratchMark = false;
  };
  std::vector<TryCtx> tryStack;
  std::map<std::string, mlir::Block *> coroBlocks;
  mlir::Block *getOrCreateCoroBlock(const std::string &lbl) {
    auto it = coroBlocks.find(lbl);
    if (it != coroBlocks.end()) return it->second;
    mlir::Block *nb = createBlock();
    coroBlocks[lbl] = nb;
    return nb;
  }

  FnLowerer(MlirModuleBuilder &m, const HirFunction &f, uint32_t idx);

  mlir::Location loc() const { return mb.loc; }

  // Shadow frame, slot sizing, scope, span, safepoint, fuel, trap/exc, env/global, and runtime helpers.
  uint32_t maxCallArgCountExpr(const HirExpr *e) const;
  uint32_t maxCallArgCountStmt(const HirStmt &s) const;
  uint32_t maxCallArgCountStmts(const std::vector<HirStmt> &stmts) const;
  uint32_t countVarsInStmt(const HirStmt &s) const;
  uint32_t countVarsInStmts(const std::vector<HirStmt> &stmts) const;
  uint32_t countExprsInExpr(const HirExpr *e) const;
  uint32_t countExprsInStmt(const HirStmt &s) const;
  uint32_t countExprsInStmts(const std::vector<HirStmt> &stmts) const;
  mlir::Value getOrAllocArgArrayBuf();
  mlir::Value getOrAllocCallEnvScratch();
  bool exprCannotTriggerGc(const HirExpr *e) const;

  mlir::Block *createBlock();
  bool isTerminated() const;
  LocalSlot makeFrameSlotAt(uint32_t slotIdx, const std::string &tsfgTy);
  LocalSlot allocLocalSlot(const std::string &tsfgTy);
  LocalSlot rootVal(BoxedVal v, const std::string &tsfgTy = "");
  mlir::Value loadEnvArgPtr();
  mlir::Value loadOwnEnvPtr();
  void storeSlot(const LocalSlot &s, BoxedVal v);
  BoxedVal loadSlot(const LocalSlot &s);
  const LocalSlot *lookupLocal(const std::string &name) const;
  void pushScope();
  void popScope();
  bool hasSpansAbove(size_t targetDepth) const;
  void emitReleaseSpansList(const std::vector<LocalSlot> &slots, bool clearAfter);
  void emitReleaseSpansDownTo(size_t targetDepth);
  void setCurrentDebugLoc(const HirSpan &sp);
  void emitSafepoint();
  void emitFuelCheck(int32_t eventKind);
  void emitCheckTrapOnly();
  void emitCheckTrapOrExc();
  void emitCheckCallStatus(mlir::Value status32);
  void emitOptimizedObjFieldSet(mlir::Value objPtr, int32_t fieldIndex,
                                llvm::StringRef ownerType, llvm::StringRef fieldName,
                                llvm::StringRef valType, BoxedVal v);
  void emitSetTrap(int32_t code);
  void emitSetTrapVal(mlir::Value code32);
  void emitSpanReleases();

  template <typename BodyFn>
  BoxedVal withOptionalRecv(BoxedVal recv, bool isOpt, llvm::StringRef resTy, BodyFn &&body) {
    if (!isOpt) return body(recv);
    auto resSlot = allocLocalSlot(resTy.str());
    storeSlot(resSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
    LocalSlot recvSlot = rootVal(recv);
    auto isUndef =
        mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::eq, recv.tag, mb.cI16(TAG_UNDEF));
    auto isNull =
        mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::eq, recv.tag, mb.cI16(TAG_NULL));
    auto isNullish = mlir::arith::OrIOp::create(mb.b, mb.loc, isUndef, isNull);
    auto *nonNullB = createBlock();
    auto *doneB = createBlock();
    mlir::cf::CondBranchOp::create(mb.b, mb.loc, isNullish, doneB, nonNullB);
    mb.b.setInsertionPointToStart(nonNullB);
    BoxedVal liveRecv = loadSlot(recvSlot);
    BoxedVal val = body(liveRecv);
    if (!isTerminated()) {
      storeSlot(resSlot, val);
      mlir::cf::BranchOp::create(mb.b, mb.loc, doneB);
    }
    mb.b.setInsertionPointToStart(doneB);
    return loadSlot(resSlot);
  }

  BoxedVal emitStringIndexBoundsChecked(BoxedVal s, mlir::Value idx32);
  BoxedVal emitGlobalGet(uint32_t slot);
  void emitGlobalSet(uint32_t slot, BoxedVal v);
  BoxedVal emitEnvLoad(int32_t envDepth, int32_t envSlot);
  void emitEnvStore(int32_t envDepth, int32_t envSlot, BoxedVal v, bool isInit = false);
  void emitCloneOwnEnv();
  mlir::Value logicalAssignNeedsRhsI1(const std::string &op, BoxedVal cur);
  BoxedVal emitObjCloneIfValue(BoxedVal v, llvm::StringRef type, const HirExpr *srcExpr);
  BoxedVal emitSubIntWrap(BoxedVal v, llvm::StringRef type);

  mlir::Value toCondI1(BoxedVal v);
  BoxedVal emitMakeStrLit(llvm::StringRef text);
  mlir::Value emitStrLenVal(BoxedVal s);
  mlir::Value emitStrCharCodeAtVal(BoxedVal s, mlir::Value idx32);
  BoxedVal emitStrConcatSlots(const LocalSlot &aSlot, const LocalSlot &bSlot);
  BoxedVal emitStrSliceSlot(const LocalSlot &sSlot, mlir::Value st32, mlir::Value en32);
  BoxedVal emitStrToCaseSlot(const LocalSlot &sSlot, bool toUpper);
  void emitConsoleWriteSlot(const LocalSlot &strSlot, int32_t level);
  BoxedVal emitValToStringBoxed(BoxedVal v);
  BoxedVal emitAllocEmptyArray();
  BoxedVal emitAllocEmptyArrayForType(llvm::StringRef arrTy);
  mlir::Value emitContainerLenVal(BoxedVal c, llvm::StringRef ty);
  BoxedVal emitContainerGetVal(BoxedVal c, mlir::Value idx32, llvm::StringRef ty);
  void emitArraySetSlot(const LocalSlot &arrSlot, mlir::Value idx32, BoxedVal v);
  mlir::Value emitArrayPushSlot(const LocalSlot &arrSlot, BoxedVal v);
  void emitArrayResizeShrinkSlot(const LocalSlot &arrSlot, mlir::Value newLen32);
  void emitArrayCopyIntoSlot(const LocalSlot &dstSlot, const LocalSlot &srcSlot, llvm::StringRef srcTy);
  mlir::Value emitClampArrIndexVal(BoxedVal rawVal, mlir::Value len32, mlir::Value defVal32);
  mlir::Value emitClampStrPosVal(BoxedVal rawVal, mlir::Value len32, mlir::Value defVal32);
  BoxedVal emitInvokeClosureSlots(const LocalSlot &cbSlot, const std::vector<LocalSlot> &argSlots,
                                  uint16_t cbArity, llvm::StringRef resTy);
  BoxedVal emitStrSearchImpl(const LocalSlot &sSlot, const LocalSlot &qSlot,
                             mlir::Value startPos32, bool isIncludes, bool isLast);
  mlir::Value resolveEnvForCallee(uint32_t targetIdx);
  BoxedVal emitCallToFunction(uint32_t targetIdx, llvm::StringRef targetId,
                              mlir::Value closureEnv, const std::vector<BoxedVal> &callArgs,
                              bool hotEligible);

  // Binary arithmetic & cast/convert lowering (`aot-cast-arith.cpp`).
  BoxedVal emitBinary(llvm::StringRef op, llvm::StringRef resTy, llvm::StringRef lhsTy,
                      llvm::StringRef rhsTy, BoxedVal l, BoxedVal r, bool elideShiftCheck = false,
                      const HirExpr *lhsExpr = nullptr, const HirExpr *rhsExpr = nullptr);
  bool canStaticallyElideShiftCheck(const HirExpr *rhsExpr, int32_t shiftWidth) const;
  BoxedVal lowerCastConvertExpr(const HirExpr *e);

  // Core expression lowering (`aot-expr-ops.cpp`, `aot-object-alloc.cpp`).
  BoxedVal emitObjFieldGet(mlir::Value objPtr, int32_t fieldIndex, llvm::StringRef ownerType,
                           llvm::StringRef fieldName, llvm::StringRef resType);
  BoxedVal lowerObjectLitExpr(const HirExpr *e);
  BoxedVal lowerNewExpr(const HirExpr *e);
  BoxedVal lowerExpr(const HirExpr *e);

  // Array stdlib lowering (`aot-array-ops.cpp`).
  BoxedVal lowerArrOpExpr(const HirExpr *e);

  // String / Map / Set / Math stdlib lowering (`aot-stdlib-calls.cpp`).
  BoxedVal lowerStrOpExpr(const HirExpr *e);
  BoxedVal lowerMapOpExpr(const HirExpr *e);
  BoxedVal lowerSetOpExpr(const HirExpr *e);
  BoxedVal lowerMathOpExpr(const HirExpr *e);
  BoxedVal lowerBuiltinAssertNever();

  // Unit-stride (+1) static loop bounds-check elision (`aot-bounds-elision.cpp`).
  void recordLocalBinding(const std::string &name, const std::string &type,
                          bool isConst, bool isCaptured, const HirExpr *initExpr);
  const LocalBindingInfo *lookupBinding(const std::string &name) const;
  const ElidedViewCtx *findElidedViewAccess(const HirExpr *recvExpr, const HirExpr *idxExpr,
                                            int64_t &constOffsetOut) const;
  const ElidedViewCtx *findElidedViewAccess(const HirExpr *recvExpr, const HirExpr *idxExpr) const {
    int64_t dummyOff = 0;
    return findElidedViewAccess(recvExpr, idxExpr, dummyOff);
  }
  mlir::Value emitElidedIndexI32(const ElidedViewCtx &ctx, int64_t constOff);
  BoxedVal emitElidedSpanGet(const ElidedViewCtx &ctx, mlir::Value idx32, llvm::StringRef elemTy);
  void emitElidedSpanSet(const ElidedViewCtx &ctx, mlir::Value idx32, BoxedVal v, llvm::StringRef elemTy);
  bool tryLowerUnitStrideForLoop(const HirStmt &s, std::vector<std::string> loopLabels);

  // Statement, control-flow, exception & function lowering (`aot-control-exc.cpp`).
  void emitStoreToLValue(const HirExpr *lhs, BoxedVal v);
  void runFinallyDownTo(size_t targetDepth);
  static bool isLoopStmtKind(llvm::StringRef k);
  static bool wrapsLoopChain(const HirStmt &s);
  std::vector<std::string> takeLoopLabels(const std::string &ownLabel);
  void lowerStmt(const HirStmt &s);
  void lowerStmts(const std::vector<HirStmt> &stmts);
  bool build(bool asDirectUnboxedVmBridge = false, llvm::StringRef overrideSymbol = "");
};

bool emitUnifiedMlirOrAotImpl(const HirProgram &prog, const VerifiedEffects &effects,
                              const AotEmitOptions &opts, AotEmitResult &out,
                              std::string &errorOut);
void registerUnifiedMlirDialectsImpl(mlir::DialectRegistry &registry);
void loadUnifiedMlirDialectsImpl(mlir::MLIRContext &ctx);
bool emitUnifiedMlirOrAotWithContextImpl(const HirProgram &prog, const VerifiedEffects &effects,
                                         const AotEmitOptions &opts, mlir::MLIRContext &ctx,
                                         AotEmitResult &out, std::string &errorOut);

} // namespace tsfg::unified::aot
