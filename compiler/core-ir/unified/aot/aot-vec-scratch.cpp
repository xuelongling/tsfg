// SPDX-License-Identifier: MIT
// AOT MLIR/LLVM lowering for E1 (`scratch_scope`, `scratch_op`, `ScratchSpan<T>`)
// and E2 (`vec_op`, Vec field reads, `byte_op`). Uses pointer/scalar C-ABI helpers
// plus Linux x86-64 direct register-typed fast intrinsics with zero GenGc allocations.
#include "aot-vec-scratch.h"
#include "../verify-scratch-vec.h"

namespace tsfg::unified::aot {

namespace {

int32_t resolveScratchSpanElemKindAot(llvm::StringRef rawRecvTy) {
  std::string base = stripNullish(rawRecvTy);
  llvm::StringRef t = llvm::StringRef(base).trim();
  if (t.empty() || isUnionType(t)) return -1;
  std::string elem;
  if (t.starts_with("ReadScratchSpan<") && t.ends_with(">")) {
    elem = unwrapGenericArg(t, "ReadScratchSpan<");
  } else if (t.starts_with("ScratchSpan<") && t.ends_with(">")) {
    elem = unwrapGenericArg(t, "ScratchSpan<");
  } else {
    return -1;
  }
  int32_t ek = scratchElemKindFromType(elem);
  if (ek == SCRATCH_ELEM_F16) return -1;
  return ek;
}

uint16_t tagForScratchElemKindAot(int32_t ek) {
  switch (ek) {
  case SCRATCH_ELEM_BOOL: return TAG_BOOL;
  case SCRATCH_ELEM_I8:
  case SCRATCH_ELEM_I16:
  case SCRATCH_ELEM_I32: return TAG_I32;
  case SCRATCH_ELEM_U8:
  case SCRATCH_ELEM_U16:
  case SCRATCH_ELEM_U32: return TAG_U32;
  case SCRATCH_ELEM_F16:
  case SCRATCH_ELEM_F32: return TAG_F32;
  case SCRATCH_ELEM_I64:
  case SCRATCH_ELEM_ISIZE: return TAG_I64;
  case SCRATCH_ELEM_U64:
  case SCRATCH_ELEM_USIZE: return TAG_U64;
  case SCRATCH_ELEM_F64: return TAG_F64;
  default: return TAG_UNDEF;
  }
}

BoxedVal emitTakeExcVal(FnLowerer &fl) {
  auto &mb = fl.mb;
  if (mb.useSret) {
    mb.callVoid("tsfg_rt_take_exc", {fl.tmpValBuf, fl.engArg});
    return mb.loadTsfgVal(fl.tmpValBuf);
  }
  return mb.unpackSysvTsfgVal(mb.callRet("tsfg_rt_take_exc", mb.sysvPairTy, {fl.engArg}));
}

void emitRestoreExcVal(FnLowerer &fl, BoxedVal v) {
  auto &mb = fl.mb;
  if (mb.useSret) {
    mb.storeTsfgVal(fl.tmpValBuf, v);
    mb.callVoid("tsfg_rt_throw", {fl.engArg, fl.tmpValBuf});
  } else {
    auto [lo, hi] = mb.packSysvTsfgVal(v);
    mb.callVoid("tsfg_rt_throw", {fl.engArg, lo, hi});
  }
}

void emitScratchUnwindBlock(FnLowerer &fl, mlir::Block *excBlk, const LocalSlot &markSlot) {
  auto &mb = fl.mb;
  mb.b.setInsertionPointToStart(excBlk);
  BoxedVal pendingExc = emitTakeExcVal(fl);
  auto savedExcSlot = fl.rootVal(pendingExc, "unknown");
  mb.callRet("tsfg_rt_scratch_rewind_gen", mb.i32Ty, {fl.engArg, fl.loadSlot(markSlot).pay});
  emitRestoreExcVal(fl, fl.loadSlot(savedExcSlot));
  mlir::Block *outerDest = fl.exitBlk;
  size_t outerDepth = 0;
  for (auto it = fl.tryStack.rbegin(); it != fl.tryStack.rend(); ++it) {
    if (it->catchBlk) {
      outerDest = it->catchBlk;
      outerDepth = it->scopeDepth;
      break;
    }
  }
  fl.emitReleaseSpansDownTo(outerDepth);
  mlir::cf::BranchOp::create(mb.b, fl.loc(), outerDest);
}

} // namespace

void declareScratchVecRuntimeSymbols(MlirModuleBuilder &mb) {
  mb.declareExtern("tsfg_rt_scratch_mark_gen", mb.i64Ty, {mb.ptrTy});
  mb.declareExtern("tsfg_rt_scratch_rewind_gen", mb.i32Ty, {mb.ptrTy, mb.i64Ty});
  mb.declareExtern("tsfg_rt_scratch_alloc_span_h", mb.i64Ty, {mb.ptrTy, mb.i32Ty, mb.i32Ty, mb.i32Ty});
  mb.declareExtern("tsfg_rt_scratch_alloc_read_span_h", mb.i64Ty, {mb.ptrTy, mb.i32Ty, mb.ptrTy});
  mb.declareExtern("tsfg_rt_scratch_span_len_h", mb.i32Ty, {mb.ptrTy, mb.i64Ty});
  mb.declareExtern("tsfg_rt_scratch_span_get_h", mb.voidTy, {mb.ptrTy, mb.i64Ty, mb.i32Ty, mb.ptrTy});
  mb.declareExtern("tsfg_rt_scratch_span_set_h", mb.voidTy, {mb.ptrTy, mb.i64Ty, mb.i32Ty, mb.ptrTy});
  mb.declareExtern("tsfg_rt_scratch_write_op", mb.i32Ty, {mb.ptrTy, mb.i32Ty, mb.i64Ty, mb.i32Ty, mb.ptrTy});
  mb.declareExtern("tsfg_rt_vec_op", mb.voidTy, {mb.ptrTy, mb.i32Ty, mb.ptrTy, mb.i32Ty, mb.ptrTy});
  mb.declareExtern("tsfg_rt_vec_field_get", mb.voidTy, {mb.ptrTy, mb.i32Ty, mb.i32Ty, mb.ptrTy, mb.ptrTy});
  mb.declareExtern("tsfg_rt_byte_view_new", mb.voidTy, {mb.ptrTy, mb.ptrTy, mb.i32Ty, mb.ptrTy});
  mb.declareExtern("tsfg_rt_byte_view_release", mb.voidTy, {mb.ptrTy, mb.ptrTy});
  mb.declareExtern("tsfg_rt_byte_op", mb.voidTy, {mb.ptrTy, mb.i32Ty, mb.ptrTy, mb.ptrTy, mb.ptrTy});
  mb.declareExtern("llvm.bswap.i16", mb.i16Ty, {mb.i16Ty});
  mb.declareExtern("llvm.bswap.i32", mb.i32Ty, {mb.i32Ty});
  mb.declareExtern("llvm.bswap.i64", mb.i64Ty, {mb.i64Ty});
}

void emitReleaseByteViewsList(FnLowerer &fl, const std::vector<LocalSlot> &slots, bool clearAfter) {
  auto &mb = fl.mb;
  for (auto it = slots.rbegin(); it != slots.rend(); ++it) {
    BoxedVal cv = fl.loadSlot(*it);
    mb.storeTsfgVal(fl.tmpValBuf, cv);
    mb.callVoid("tsfg_rt_byte_view_release", {fl.engArg, fl.tmpValBuf});
    if (clearAfter) {
      fl.storeSlot(*it, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
    }
  }
}

void emitScratchRewindMarkSlot(FnLowerer &fl, const LocalSlot &markSlot) {
  if (fl.isTerminated()) return;
  auto &mb = fl.mb;
  mb.callRet("tsfg_rt_scratch_rewind_gen", mb.i32Ty, {fl.engArg, fl.loadSlot(markSlot).pay});
  fl.emitCheckTrapOnly();
}

void lowerScratchScopeStmt(FnLowerer &fl, const HirStmt &s) {
  auto &mb = fl.mb;
  auto mark64 = mb.callRet("tsfg_rt_scratch_mark_gen", mb.i64Ty, {fl.engArg});
  fl.emitCheckTrapOnly();
  if (fl.isTerminated()) return;

  auto markSlot = fl.allocLocalSlot("u64");
  fl.storeSlot(markSlot, {mb.cI16(TAG_U64), mark64});

  auto *excBlk = fl.createBlock();
  auto *afterBlk = fl.createBlock();

  size_t scopeDepthBefore = fl.spanScopes.size();
  size_t tryDepthBefore = fl.tryStack.size();

  std::vector<std::string> lbls;
  if (!s.label.empty()) lbls.push_back(s.label);
  fl.loopStack.push_back({std::move(lbls), nullptr, afterBlk, tryDepthBefore, scopeDepthBefore});
  fl.tryStack.push_back({excBlk, nullptr, scopeDepthBefore, markSlot, true});

  fl.pushScope();
  if (!s.name.empty()) {
    auto arenaSlot = fl.allocLocalSlot("ScratchArena");
    fl.storeSlot(arenaSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
    fl.scopes.back()[s.name] = arenaSlot;
  }
  fl.lowerStmts(s.body);
  fl.popScope();

  fl.tryStack.pop_back();
  fl.loopStack.pop_back();

  if (!fl.isTerminated()) {
    emitScratchRewindMarkSlot(fl, markSlot);
    if (!fl.isTerminated()) mlir::cf::BranchOp::create(mb.b, fl.loc(), afterBlk);
  }

  emitScratchUnwindBlock(fl, excBlk, markSlot);
  mb.b.setInsertionPointToStart(afterBlk);
}

static mlir::Value emitValidateScratchU32(FnLowerer &fl, BoxedVal v, int32_t trapCode,
                                          llvm::StringRef staticIdxTy = {}) {
  auto &mb = fl.mb;
  llvm::StringRef st = staticIdxTy.trim();
  if (st == "u32" || st == "u16" || st == "u8" ||
      (trapCode == RT_TRAP_BOUNDS && (st == "i32" || st == "i16" || st == "i8"))) {
    return mb.payToI32(v.pay);
  }
  auto isU32 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U32));
  auto isI64 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_I64));
  auto isU64 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, v.tag, mb.cI16(TAG_U64));
  auto is64 = mlir::arith::OrIOp::create(mb.b, fl.loc(), isI64, isU64);
  auto bad64 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ugt, v.pay, mb.cI64(0xFFFFFFFFLL));
  auto v32 = mb.payToI32(v.pay);
  auto neg32 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::slt, v32, mb.cI32(0));
  auto notU32 = mlir::arith::XOrIOp::create(mb.b, fl.loc(), isU32, mb.cI1(true));
  auto not64 = mlir::arith::XOrIOp::create(mb.b, fl.loc(), is64, mb.cI1(true));
  auto isSigned32 = mlir::arith::AndIOp::create(mb.b, fl.loc(), notU32, not64);
  auto badSigned32 = mlir::arith::AndIOp::create(mb.b, fl.loc(), isSigned32, neg32);
  auto bad64Guarded = mlir::arith::AndIOp::create(mb.b, fl.loc(), is64, bad64);
  auto isBad = mlir::arith::OrIOp::create(mb.b, fl.loc(), badSigned32, bad64Guarded);
  auto *trapB = fl.createBlock();
  auto *okB = fl.createBlock();
  mlir::cf::CondBranchOp::create(mb.b, fl.loc(), isBad, trapB, okB);
  mb.b.setInsertionPointToStart(trapB);
  fl.emitSetTrap(trapCode);
  mb.b.setInsertionPointToStart(okB);
  return v32;
}

BoxedVal lowerScratchOpExpr(FnLowerer &fl, const HirExpr *e) {
  auto &mb = fl.mb;
  if (e->op == "alloc_span") {
    int32_t elemKind = scratchElemKindFromType(e->ownerType);
    if (elemKind < 0) {
      mb.error = "r01-scratch-managed-elem: invalid ScratchSpan element type '" + e->ownerType + "'";
      return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    }
    const HirExpr *lenExpr = !e->args.empty() ? e->args[0].get() : nullptr;
    BoxedVal lenVal = fl.lowerExpr(lenExpr);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto len32 = emitValidateScratchU32(fl, lenVal, RT_TRAP_OOM, lenExpr ? lenExpr->type : "");

    auto handle = mb.callRet("tsfg_rt_scratch_alloc_span_h", mb.i64Ty,
                             {fl.engArg, mb.cI32(elemKind), len32, mb.cI32(1)});
    fl.emitCheckTrapOnly();
    return {mb.cI16(TAG_SCRATCH_SPAN), handle};
  }
  if (e->op == "alloc_read_span") {
    int32_t elemKind = scratchElemKindFromType(e->ownerType);
    if (elemKind < 0) {
      mb.error = "r01-scratch-managed-elem: invalid ReadScratchSpan element type '" + e->ownerType + "'";
      return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    }
    BoxedVal srcVal = fl.lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    mb.storeTsfgVal(fl.tmpValBuf, srcVal);
    auto handle = mb.callRet("tsfg_rt_scratch_alloc_read_span_h", mb.i64Ty,
                             {fl.engArg, mb.cI32(elemKind), fl.tmpValBuf});
    fl.emitCheckTrapOnly();
    return {mb.cI16(TAG_SCRATCH_SPAN), handle};
  }
  if (e->op == "with_scratch_expr") {
    auto mark64 = mb.callRet("tsfg_rt_scratch_mark_gen", mb.i64Ty, {fl.engArg});
    fl.emitCheckTrapOnly();
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};

    auto markSlot = fl.allocLocalSlot("u64");
    fl.storeSlot(markSlot, {mb.cI16(TAG_U64), mark64});
    auto resSlot = fl.allocLocalSlot(e->type);
    fl.storeSlot(resSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});

    auto *excBlk = fl.createBlock();
    auto *afterBlk = fl.createBlock();
    size_t scopeDepthBefore = fl.spanScopes.size();
    fl.tryStack.push_back({excBlk, nullptr, scopeDepthBefore, markSlot, true});

    fl.pushScope();
    if (!e->name.empty()) {
      auto arenaSlot = fl.allocLocalSlot("ScratchArena");
      fl.storeSlot(arenaSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
      fl.scopes.back()[e->name] = arenaSlot;
    }
    BoxedVal r = fl.lowerExpr(e->left.get());
    if (!fl.isTerminated()) fl.storeSlot(resSlot, r);
    fl.popScope();
    fl.tryStack.pop_back();

    if (!fl.isTerminated()) {
      emitScratchRewindMarkSlot(fl, markSlot);
      if (!fl.isTerminated()) mlir::cf::BranchOp::create(mb.b, fl.loc(), afterBlk);
    }

    emitScratchUnwindBlock(fl, excBlk, markSlot);
    mb.b.setInsertionPointToStart(afterBlk);
    return fl.loadSlot(resSlot);
  }
  if (e->op == "with_scratch_call") {
    auto mark64 = mb.callRet("tsfg_rt_scratch_mark_gen", mb.i64Ty, {fl.engArg});
    fl.emitCheckTrapOnly();
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};

    auto markSlot = fl.allocLocalSlot("u64");
    fl.storeSlot(markSlot, {mb.cI16(TAG_U64), mark64});
    auto resSlot = fl.allocLocalSlot(e->type);
    fl.storeSlot(resSlot, {mb.cI16(TAG_UNDEF), mb.cI64(0)});

    auto *excBlk = fl.createBlock();
    auto *afterBlk = fl.createBlock();
    size_t scopeDepthBefore = fl.spanScopes.size();
    fl.tryStack.push_back({excBlk, nullptr, scopeDepthBefore, markSlot, true});

    BoxedVal callRes{mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto fit = mb.fnIdxById.find(e->target);
    if (!e->target.empty() && fit != mb.fnIdxById.end()) {
      uint32_t targetIdx = fit->second;
      const HirFunction &callee = mb.prog.functions[targetIdx];
      mlir::Value cEnv = fl.resolveEnvForCallee(targetIdx);
      std::vector<BoxedVal> args;
      if (!callee.params.empty()) args.push_back({mb.cI16(TAG_UNDEF), mb.cI64(0)});
      callRes = fl.emitCallToFunction(targetIdx, e->target, cEnv, args, true);
    } else if (e->receiver) {
      BoxedVal cbVal = fl.lowerExpr(e->receiver.get());
      if (!fl.isTerminated()) {
        auto cbSlot = fl.rootVal(cbVal, e->receiver->type);
        auto arenaSlot = fl.rootVal({mb.cI16(TAG_UNDEF), mb.cI64(0)}, "ScratchArena");
        callRes = fl.emitInvokeClosureSlots(cbSlot, {arenaSlot}, 1, e->type);
      }
    } else {
      mb.error = "r01-scratch-invalid-op: with_scratch_call missing target and receiver";
    }
    if (!fl.isTerminated()) fl.storeSlot(resSlot, callRes);
    fl.tryStack.pop_back();

    if (!fl.isTerminated()) {
      emitScratchRewindMarkSlot(fl, markSlot);
      if (!fl.isTerminated()) mlir::cf::BranchOp::create(mb.b, fl.loc(), afterBlk);
    }

    emitScratchUnwindBlock(fl, excBlk, markSlot);
    mb.b.setInsertionPointToStart(afterBlk);
    return fl.loadSlot(resSlot);
  }
  if (e->op == "scope_mark") {
    auto mark64 = mb.callRet("tsfg_rt_scratch_mark_gen", mb.i64Ty, {fl.engArg});
    fl.emitCheckTrapOnly();
    return {mb.cI16(TAG_U64), mark64};
  }
  if (e->op == "scope_restore") {
    BoxedVal markVal = fl.lowerExpr(e->receiver.get());
    if (!fl.isTerminated()) {
      mb.callRet("tsfg_rt_scratch_rewind_gen", mb.i32Ty, {fl.engArg, markVal.pay});
      fl.emitCheckTrapOnly();
    }
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  if (int32_t wCode = scratchWriteOpCodeFromHir(e->op); wCode >= 0) {
    BoxedVal spanVal = fl.lowerExpr(e->receiver.get());
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto spanSlot = fl.rootVal(spanVal, e->receiver ? e->receiver->type : "ScratchSpan<u8>");

    const HirExpr *offExpr = !e->args.empty() ? e->args[0].get() : nullptr;
    BoxedVal offVal = fl.lowerExpr(offExpr);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto offSlot = fl.rootVal(offVal, offExpr ? offExpr->type : "u32");

    BoxedVal valVal = fl.lowerExpr(e->args.size() >= 2 ? e->args[1].get() : nullptr);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto valSlot = fl.rootVal(valVal, (e->args.size() >= 2 && e->args[1]) ? e->args[1]->type : "");

    auto off32 = emitValidateScratchU32(fl, fl.loadSlot(offSlot), RT_TRAP_BOUNDS, offExpr ? offExpr->type : "");
    mb.storeTsfgVal(fl.tmpValBuf, fl.loadSlot(valSlot));
    auto res32 = mb.callRet("tsfg_rt_scratch_write_op", mb.i32Ty,
                            {fl.engArg, mb.cI32(wCode), fl.loadSlot(spanSlot).pay, off32, fl.tmpValBuf});
    fl.emitCheckTrapOnly();
    return {mb.cI16(TAG_U32), mb.i32ToPay(res32)};
  }

  mb.error = "[unified-mlir-unsupported-expr] unknown scratch_op '" + e->op + "'";
  return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
}


// ============================================================================
// Scope-Level Cached `{dataPtr, len32}` ScratchSpan Accessors & Native SIMD Vec2f..Mat4f
// ============================================================================

static const FnLowerer::CachedScratchSpanPtr *findCachedScratchSpanForRecv(FnLowerer &fl, const HirExpr *recvExpr) {
  if (!recvExpr || recvExpr->kind != "local" || fl.activeScratchSpanPtrs.empty()) return nullptr;
  const auto *vb = fl.lookupBinding(recvExpr->name);
  if (!vb || vb->bindingId == kInvalidBindingId) return nullptr;
  auto it = fl.activeScratchSpanPtrs.find(vb->bindingId);
  return (it != fl.activeScratchSpanPtrs.end()) ? &it->second : nullptr;
}

void bindPostAllocScratchSpanPtr(FnLowerer &fl, LexicalBindingId bid, BoxedVal spanVal, llvm::StringRef spanTy,
                                 bool nonEscapingFp, int32_t noAliasDomId, int32_t noAliasSlotSeq,
                                 int32_t knownConstLen) {
  auto &mb = fl.mb;
  if (!mb.useLinuxX64FastIntrinsics() || bid == kInvalidBindingId || fl.isTerminated()) return;
  int32_t ek = resolveScratchSpanElemKindAot(spanTy);
  if (ek < 0) return;
  auto gepI8 = [&](mlir::Value base, int64_t off) -> mlir::Value {
    if (off == 0) return base;
    return mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i8Ty, base,
                                     llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(off)});
  };
  auto loadHdr = [&](int64_t off) -> mlir::Value {
    return mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.ptrTy, gepI8(fl.engArg, off));
  };
  mlir::Value slotIdx32 = mb.payToI32(spanVal.pay);
  mlir::Value slotsBase = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.ptrTy, loadHdr(48));
  mlir::Value metaOff = mlir::arith::MulIOp::create(mb.b, fl.loc(), mb.i32ToPay(slotIdx32), mb.cI64(24));
  mlir::Value metaPtr = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i8Ty, slotsBase,
                                                  llvm::ArrayRef<mlir::LLVM::GEPArg>{metaOff});
  mlir::Value mOff64 = mb.i32ToPay(mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i32Ty, gepI8(metaPtr, 8)));
  mlir::Value mLen32 = (knownConstLen >= 0)
      ? mb.cI32(knownConstLen)
      : mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i32Ty, gepI8(metaPtr, 16)).getResult();
  mlir::Value bufBase = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.ptrTy, loadHdr(32));
  mlir::Value dataPtr = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i8Ty, bufBase,
                                                  llvm::ArrayRef<mlir::LLVM::GEPArg>{mOff64});
  if (noAliasDomId >= 0) {
    dataPtr = mb.callRet("__tsfg_noalias_view_ptr", mb.ptrTy,
                         {dataPtr, mb.cI32(noAliasDomId), mb.cI32(noAliasSlotSeq)});
  }
  const bool isFp = (ek == SCRATCH_ELEM_F32 || ek == SCRATCH_ELEM_F64);
  fl.activeScratchSpanPtrs[bid] = {dataPtr, mLen32, ek, isMutScratchSpanType(stripNullish(spanTy.str())),
                                   nonEscapingFp && isFp, mlir::Value{}, mlir::Value{}, false,
                                   noAliasDomId, (noAliasDomId >= 0) ? noAliasSlotSeq : -1, true};
}

void bindPostNewByteCursorPtr(FnLowerer &fl, LexicalBindingId cursorBid, const FnLowerer::CachedScratchSpanPtr &backingSpan,
                              bool isWriter) {
  auto &mb = fl.mb;
  if (!mb.useLinuxX64FastIntrinsics() || cursorBid == kInvalidBindingId || fl.isTerminated()) return;
  if (backingSpan.elemKind != SCRATCH_ELEM_U8 || (isWriter && !backingSpan.isWritable)) return;
  mlir::Value offAlloca;
  {
    mlir::OpBuilder::InsertionGuard ig(mb.b);
    mb.b.setInsertionPointToStart(fl.entryBlk);
    offAlloca = mlir::LLVM::AllocaOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i32Ty, mb.cI32(1), 4);
  }
  mlir::LLVM::StoreOp::create(mb.b, fl.loc(), mb.cI32(0), offAlloca);
  fl.activeByteCursorPtrs[cursorBid] = {backingSpan.dataPtr, backingSpan.len32, offAlloca, isWriter};
}

void bindParamScratchSpanPtr(FnLowerer &fl, LexicalBindingId bid, BoxedVal spanVal, llvm::StringRef spanTy,
                             int32_t noAliasDomId, int32_t noAliasSlotSeq,
                             bool strictStaticElemAndMut) {
  auto &mb = fl.mb;
  if (!mb.useLinuxX64FastIntrinsics() || bid == kInvalidBindingId || fl.isTerminated()) return;
  std::string cleanTy = stripNullish(spanTy.str());
  if (isUnionType(cleanTy)) return;
  int32_t ek = resolveScratchSpanElemKindAot(cleanTy);
  if (ek < 0) return;
  const bool isWritable = isMutScratchSpanType(cleanTy);
  const bool useTerminalTrap = !mb.progHasParallelFor;
  const bool needTrapCodePhi = useTerminalTrap && !strictStaticElemAndMut;

  auto gepI8 = [&](mlir::Value base, int64_t off) -> mlir::Value {
    if (off == 0) return base;
    return mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i8Ty, base,
                                     llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(off)});
  };
  auto loadHdr = [&](int64_t off) -> mlir::Value {
    return mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.ptrTy, gepI8(fl.engArg, off));
  };

  // Zero-false-trap validation: if handle is stale/worker-arena/wrong-kind, `len32 = 0` so unused
  // parameters never trap! When `!mb.progHasParallelFor`, any actual `span[idx]` on an invalid/OOB
  // handle branches directly to terminal `trapExitBlk` with the exact R01 trap code (0 in-loop call merges!).
  mlir::Value slotIdx32 = mb.payToI32(spanVal.pay);
  mlir::Value gen32 = mb.payToI32(mlir::arith::ShRUIOp::create(mb.b, fl.loc(), spanVal.pay, mb.cI64(32)));
  mlir::Value tc = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i32Ty, loadHdr(16));
  mlir::Value slotCnt = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i32Ty, loadHdr(56));
  mlir::Value ok0 = mlir::arith::AndIOp::create(
      mb.b, fl.loc(),
      mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, tc, mb.cI32(0)),
      mlir::arith::AndIOp::create(
          mb.b, fl.loc(),
          mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::sgt, gen32, mb.cI32(0)),
          mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ult, slotIdx32, slotCnt)));

  auto *valB = fl.createBlock();
  auto *invB = fl.createBlock();
  auto *mergeB = fl.createBlock();
  mergeB->addArgument(mb.ptrTy, fl.loc());
  mergeB->addArgument(mb.i32Ty, fl.loc());
  if (needTrapCodePhi) mergeB->addArgument(mb.i32Ty, fl.loc());
  mlir::cf::CondBranchOp::create(mb.b, fl.loc(), ok0, valB, invB);

  mb.b.setInsertionPointToStart(valB);
  mlir::Value slotsBase = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.ptrTy, loadHdr(48));
  mlir::Value metaOff = mlir::arith::MulIOp::create(mb.b, fl.loc(), mb.i32ToPay(slotIdx32), mb.cI64(24));
  mlir::Value metaPtr = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i8Ty, slotsBase,
                                                  llvm::ArrayRef<mlir::LLVM::GEPArg>{metaOff});
  mlir::Value mGen = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i64Ty, metaPtr);
  mlir::Value mOff64 = mb.i32ToPay(mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i32Ty, gepI8(metaPtr, 8)));
  mlir::Value mBlen64 = mb.i32ToPay(mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i32Ty, gepI8(metaPtr, 12)));
  mlir::Value mLen32 = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i32Ty, gepI8(metaPtr, 16));
  mlir::Value mKind8 = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i8Ty, gepI8(metaPtr, 20));
  mlir::Value bufLen64 = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i64Ty, loadHdr(40));
  mlir::Value okLive = mlir::arith::AndIOp::create(
      mb.b, fl.loc(),
      mlir::arith::AndIOp::create(
          mb.b, fl.loc(),
          mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ne, mGen, mb.cI64(0)),
          mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, mb.payToI32(mGen), gen32)),
      mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ule,
                                  mlir::arith::AddIOp::create(mb.b, fl.loc(), mOff64, mBlen64), bufLen64));
  mlir::Value okKind = mlir::arith::CmpIOp::create(
      mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, mKind8, mb.cI8(static_cast<int8_t>(ek)));
  mlir::Value okMut = mb.cI1(true);
  if (isWritable) {
    mlir::Value mMut8 = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i8Ty, gepI8(metaPtr, 21));
    okMut = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ne, mMut8, mb.cI8(0));
  }
  mlir::Value okMeta = mlir::arith::AndIOp::create(mb.b, fl.loc(), okLive,
                                                   mlir::arith::AndIOp::create(mb.b, fl.loc(), okKind, okMut));
  mlir::Value bufBase = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.ptrTy, loadHdr(32));
  mlir::Value rawPtr = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i8Ty, bufBase,
                                                 llvm::ArrayRef<mlir::LLVM::GEPArg>{mOff64});
  mlir::Value selPtr = mlir::arith::SelectOp::create(mb.b, fl.loc(), okMeta, rawPtr, mb.cNullPtr());
  mlir::Value selLen = mlir::arith::SelectOp::create(mb.b, fl.loc(), okMeta, mLen32, mb.cI32(0));
  if (needTrapCodePhi) {
    mlir::Value errTrap = mlir::arith::SelectOp::create(
        mb.b, fl.loc(), okKind, mb.cI32(RT_TRAP_SPAN_READONLY), mb.cI32(RT_TRAP_INVALID_HANDLE));
    errTrap = mlir::arith::SelectOp::create(mb.b, fl.loc(), okLive, errTrap, mb.cI32(RT_TRAP_SPAN_EXPIRED));
    mlir::Value valTrap = mlir::arith::SelectOp::create(mb.b, fl.loc(), okMeta, mb.cI32(RT_TRAP_BOUNDS), errTrap);
    mlir::cf::BranchOp::create(mb.b, fl.loc(), mergeB, mlir::ValueRange{selPtr, selLen, valTrap});
  } else {
    mlir::cf::BranchOp::create(mb.b, fl.loc(), mergeB, mlir::ValueRange{selPtr, selLen});
  }

  mb.b.setInsertionPointToStart(invB);
  if (needTrapCodePhi) {
    mlir::cf::BranchOp::create(mb.b, fl.loc(), mergeB,
                               mlir::ValueRange{mb.cNullPtr(), mb.cI32(0), mb.cI32(RT_TRAP_SPAN_EXPIRED)});
  } else {
    mlir::cf::BranchOp::create(mb.b, fl.loc(), mergeB, mlir::ValueRange{mb.cNullPtr(), mb.cI32(0)});
  }

  mb.b.setInsertionPointToStart(mergeB);
  mlir::Value finalPtr = mergeB->getArgument(0);
  mlir::Value finalLen = mergeB->getArgument(1);
  mlir::Value trapCodePhi = needTrapCodePhi ? mergeB->getArgument(2) : mlir::Value{};
  const bool hasDistinctScope = (noAliasDomId >= 0);
  if (hasDistinctScope) {
    finalPtr = mb.callRet("__tsfg_noalias_view_ptr", mb.ptrTy,
                          {finalPtr, mb.cI32(noAliasDomId), mb.cI32(noAliasSlotSeq)});
  }
  fl.activeScratchSpanPtrs[bid] = {finalPtr, finalLen, ek, isWritable, false,
                                   useTerminalTrap ? mlir::Value{} : spanVal.pay,
                                   (useTerminalTrap && needTrapCodePhi) ? trapCodePhi : mlir::Value{},
                                   useTerminalTrap && !needTrapCodePhi,
                                   hasDistinctScope ? noAliasDomId : -1,
                                   hasDistinctScope ? noAliasSlotSeq : -1,
                                   false};
}

static mlir::Value boxedScalarToF32(FnLowerer &fl, BoxedVal bv, llvm::StringRef srcTy) {
  auto &mb = fl.mb;
  std::string t = stripNullish(srcTy.str());
  if (t == "f32") {
    return mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.payToI32(bv.pay));
  }
  if (t == "f64" || t == "number") {
    auto d = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f64Ty, bv.pay);
    return mlir::LLVM::FPTruncOp::create(mb.b, fl.loc(), mb.f32Ty, d);
  }
  if (t == "i32" || t == "i16" || t == "i8") {
    return mlir::arith::SIToFPOp::create(mb.b, fl.loc(), mb.f32Ty, mb.payToI32(bv.pay));
  }
  if (t == "u32" || t == "u16" || t == "u8") {
    return mlir::arith::UIToFPOp::create(mb.b, fl.loc(), mb.f32Ty, mb.payToI32(bv.pay));
  }
  if (t == "i64" || t == "isize") {
    return mlir::arith::SIToFPOp::create(mb.b, fl.loc(), mb.f32Ty, bv.pay);
  }
  if (t == "u64" || t == "usize") {
    return mlir::arith::UIToFPOp::create(mb.b, fl.loc(), mb.f32Ty, bv.pay);
  }
  auto asF32 = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.payToI32(bv.pay)).getResult();
  auto asF64 = mlir::LLVM::FPTruncOp::create(
      mb.b, fl.loc(), mb.f32Ty,
      mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f64Ty, bv.pay)).getResult();
  auto asI32 = mlir::arith::SIToFPOp::create(mb.b, fl.loc(), mb.f32Ty, mb.payToI32(bv.pay)).getResult();
  auto asU32 = mlir::arith::UIToFPOp::create(mb.b, fl.loc(), mb.f32Ty, mb.payToI32(bv.pay)).getResult();
  auto isF32 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_F32));
  auto isI32 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_I32));
  auto isU32 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U32));
  mlir::Value r = mlir::arith::SelectOp::create(mb.b, fl.loc(), isU32, asU32, asF64);
  r = mlir::arith::SelectOp::create(mb.b, fl.loc(), isI32, asI32, r);
  r = mlir::arith::SelectOp::create(mb.b, fl.loc(), isF32, asF32, r);
  return r;
}

static mlir::Value boxedScalarToF64(FnLowerer &fl, BoxedVal bv) {
  auto &mb = fl.mb;
  auto asF64 = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f64Ty, bv.pay).getResult();
  auto asF32 = mlir::LLVM::FPExtOp::create(
      mb.b, fl.loc(), mb.f64Ty,
      mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.payToI32(bv.pay))).getResult();
  auto asI32 = mlir::arith::SIToFPOp::create(mb.b, fl.loc(), mb.f64Ty, mb.payToI32(bv.pay)).getResult();
  auto asU32 = mlir::arith::UIToFPOp::create(mb.b, fl.loc(), mb.f64Ty, mb.payToI32(bv.pay)).getResult();
  auto isF32 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_F32));
  auto isI32 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_I32));
  auto isU32 = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::eq, bv.tag, mb.cI16(TAG_U32));
  mlir::Value r = mlir::arith::SelectOp::create(mb.b, fl.loc(), isU32, asU32, asF64);
  r = mlir::arith::SelectOp::create(mb.b, fl.loc(), isI32, asI32, r);
  r = mlir::arith::SelectOp::create(mb.b, fl.loc(), isF32, asF32, r);
  return r;
}

BoxedVal emitCachedScratchLoad(FnLowerer &fl, const FnLowerer::CachedScratchSpanPtr &cs, mlir::Value idx32,
                               llvm::StringRef elemTy, llvm::StringRef fastRecvTy,
                               BoxedVal origIdx, llvm::StringRef origIdxTy) {
  auto &mb = fl.mb;
  auto inB = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ult, idx32, cs.len32);
  auto *okB = fl.createBlock();
  auto *trapB = fl.createBlock();
  if (cs.fallbackHandlePay) {
    auto *mergeGetB = fl.createBlock();
    mergeGetB->addArgument(mb.i16Ty, fl.loc());
    mergeGetB->addArgument(mb.i64Ty, fl.loc());
    mlir::cf::CondBranchOp::create(mb.b, fl.loc(), inB, okB, trapB);

    mb.b.setInsertionPointToStart(trapB);
    BoxedVal slowRes = lowerScratchSpanGet(fl, {mb.cI16(TAG_U64), cs.fallbackHandlePay},
                                           origIdx, fastRecvTy, origIdxTy);
    if (!fl.isTerminated()) {
      mlir::cf::BranchOp::create(mb.b, fl.loc(), mergeGetB, mlir::ValueRange{slowRes.tag, slowRes.pay});
    }

    mb.b.setInsertionPointToStart(okB);
    ElidedViewCtx tmpCtx;
    tmpCtx.elemType = elemTy.str();
    tmpCtx.hoistedDataPtr = cs.dataPtr;
    BoxedVal fastRes = fl.emitElidedSpanGet(tmpCtx, idx32, elemTy);
    mlir::cf::BranchOp::create(mb.b, fl.loc(), mergeGetB, mlir::ValueRange{fastRes.tag, fastRes.pay});

    mb.b.setInsertionPointToStart(mergeGetB);
    return {mergeGetB->getArgument(0), mergeGetB->getArgument(1)};
  }

  mlir::cf::CondBranchOp::create(mb.b, fl.loc(), inB, okB, trapB);
  mb.b.setInsertionPointToStart(trapB);
  if (cs.inferTrapFromNullPtr) {
    auto nonNullPtr = mlir::arith::CmpIOp::create(
        mb.b, fl.loc(), mlir::arith::CmpIPredicate::ne,
        mb.ptrToPay(cs.dataPtr), mb.cI64(0));
    mlir::Value tc32 = mlir::arith::SelectOp::create(
        mb.b, fl.loc(), nonNullPtr, mb.cI32(RT_TRAP_BOUNDS), mb.cI32(RT_TRAP_SPAN_EXPIRED));
    fl.emitSetTrapVal(tc32);
  } else if (cs.invalidOrOobTrapCode32) {
    fl.emitSetTrapVal(cs.invalidOrOobTrapCode32);
  } else {
    fl.emitSetTrap(RT_TRAP_BOUNDS);
  }

  mb.b.setInsertionPointToStart(okB);
  ElidedViewCtx tmpCtx;
  tmpCtx.elemType = elemTy.str();
  tmpCtx.hoistedDataPtr = cs.dataPtr;
  BoxedVal fastRes = fl.emitElidedSpanGet(tmpCtx, idx32, elemTy);
  if (!mb.currentFnFastMath && cs.nonEscapingFpBuffer) {
    if (elemTy == "f64" || elemTy == "number") {
      auto dv = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f64Ty, fastRes.pay);
      auto isNan = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, dv, dv);
      auto qnanD = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f64Ty, mb.cI64(static_cast<int64_t>(0x7ff8000000000000ULL)));
      auto cleanD = mlir::arith::SelectOp::create(mb.b, fl.loc(), isNan, qnanD, dv);
      fastRes.pay = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.i64Ty, cleanD);
    } else if (elemTy == "f32") {
      auto fv = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.payToI32(fastRes.pay));
      auto isNan = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, fv, fv);
      auto qnanF = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.cI32(static_cast<int32_t>(0x7fc00000U)));
      auto cleanF = mlir::arith::SelectOp::create(mb.b, fl.loc(), isNan, qnanF, fv);
      fastRes.pay = mb.i32ToPay(mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.i32Ty, cleanF));
    }
  }
  return fastRes;
}

void emitCachedScratchStore(FnLowerer &fl, const FnLowerer::CachedScratchSpanPtr &cs,
                            mlir::Value idx32, BoxedVal v) {
  auto &mb = fl.mb;
  if (!cs.isWritable) {
    fl.emitSetTrap(RT_TRAP_SPAN_READONLY);
    return;
  }
  auto inB = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ult, idx32, cs.len32);
  auto *okB = fl.createBlock();
  auto *trapB = fl.createBlock();
  auto *doneStoreB = cs.fallbackHandlePay ? fl.createBlock() : nullptr;
  mlir::cf::CondBranchOp::create(mb.b, fl.loc(), inB, okB, trapB);
  mb.b.setInsertionPointToStart(trapB);
  if (cs.fallbackHandlePay) {
    mb.storeTsfgVal(fl.tmpValBuf, v);
    mb.callVoid("tsfg_rt_scratch_span_set_h", {fl.engArg, cs.fallbackHandlePay, idx32, fl.tmpValBuf});
    fl.emitCheckTrapOnly();
    if (!fl.isTerminated()) mlir::cf::BranchOp::create(mb.b, fl.loc(), doneStoreB);
  } else if (cs.inferTrapFromNullPtr) {
    auto nonNullPtr = mlir::arith::CmpIOp::create(
        mb.b, fl.loc(), mlir::arith::CmpIPredicate::ne,
        mb.ptrToPay(cs.dataPtr), mb.cI64(0));
    mlir::Value tc32 = mlir::arith::SelectOp::create(
        mb.b, fl.loc(), nonNullPtr, mb.cI32(RT_TRAP_BOUNDS), mb.cI32(RT_TRAP_SPAN_EXPIRED));
    fl.emitSetTrapVal(tc32);
  } else if (cs.invalidOrOobTrapCode32) {
    fl.emitSetTrapVal(cs.invalidOrOobTrapCode32);
  } else {
    fl.emitSetTrap(RT_TRAP_BOUNDS);
  }
  mb.b.setInsertionPointToStart(okB);
  auto finishOkStore = [&]() {
    if (doneStoreB) {
      mlir::cf::BranchOp::create(mb.b, fl.loc(), doneStoreB);
      mb.b.setInsertionPointToStart(doneStoreB);
    }
  };

  mlir::Value idx64 = mlir::arith::ExtUIOp::create(mb.b, fl.loc(), mb.i64Ty, idx32);
  switch (cs.elemKind) {
  case SCRATCH_ELEM_BOOL: {
    auto ep = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i8Ty, cs.dataPtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
    auto b8 = mlir::arith::ExtUIOp::create(mb.b, fl.loc(), mb.i8Ty,
                                           mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ne, v.pay, mb.cI64(0)));
    mlir::LLVM::StoreOp::create(mb.b, fl.loc(), b8, ep);
    finishOkStore();
    return;
  }
  case SCRATCH_ELEM_I8:
  case SCRATCH_ELEM_U8: {
    auto ep = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i8Ty, cs.dataPtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
    mlir::LLVM::StoreOp::create(mb.b, fl.loc(), mlir::arith::TruncIOp::create(mb.b, fl.loc(), mb.i8Ty, v.pay), ep);
    finishOkStore();
    return;
  }
  case SCRATCH_ELEM_I16:
  case SCRATCH_ELEM_U16: {
    auto ep = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i16Ty, cs.dataPtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
    mlir::LLVM::StoreOp::create(mb.b, fl.loc(), mlir::arith::TruncIOp::create(mb.b, fl.loc(), mb.i16Ty, v.pay), ep);
    finishOkStore();
    return;
  }
  case SCRATCH_ELEM_I32:
  case SCRATCH_ELEM_U32: {
    auto ep = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i32Ty, cs.dataPtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
    mlir::LLVM::StoreOp::create(mb.b, fl.loc(), mb.payToI32(v.pay), ep);
    finishOkStore();
    return;
  }
  case SCRATCH_ELEM_F32: {
    auto ep = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.f32Ty, cs.dataPtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
    mlir::Value fv = boxedScalarToF32(fl, v, "");
    if (!mb.currentFnFastMath && !cs.nonEscapingFpBuffer) {
      auto isNan = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, fv, fv);
      auto qnanF = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.cI32(static_cast<int32_t>(0x7fc00000U)));
      fv = mlir::arith::SelectOp::create(mb.b, fl.loc(), isNan, qnanF, fv);
    }
    mlir::LLVM::StoreOp::create(mb.b, fl.loc(), fv, ep);
    finishOkStore();
    return;
  }
  case SCRATCH_ELEM_F64: {
    auto ep = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.f64Ty, cs.dataPtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
    mlir::Value dv = boxedScalarToF64(fl, v);
    if (!mb.currentFnFastMath && !cs.nonEscapingFpBuffer) {
      auto isNan = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, dv, dv);
      auto qnanD = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f64Ty, mb.cI64(static_cast<int64_t>(0x7ff8000000000000ULL)));
      dv = mlir::arith::SelectOp::create(mb.b, fl.loc(), isNan, qnanD, dv);
    }
    mlir::LLVM::StoreOp::create(mb.b, fl.loc(), dv, ep);
    finishOkStore();
    return;
  }
  default: {
    auto ep = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i64Ty, cs.dataPtr, llvm::ArrayRef<mlir::LLVM::GEPArg>{idx64});
    mlir::LLVM::StoreOp::create(mb.b, fl.loc(), v.pay, ep);
    finishOkStore();
    return;
  }
  }
}

// Native `<2 x float>` / `<4 x float>` SIMD Vector Builders
static mlir::Type getV2F32Ty(MlirModuleBuilder &mb) { return mlir::VectorType::get({2}, mb.f32Ty); }
static mlir::Type getV4F32Ty(MlirModuleBuilder &mb) { return mlir::VectorType::get({4}, mb.f32Ty); }

static mlir::Value canonScalarF32Val(FnLowerer &fl, mlir::Value f) {
  auto &mb = fl.mb;
  if (mb.currentFnFastMath) return f;
  auto isNan = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, f, f);
  auto qnanF = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.cI32(static_cast<int32_t>(0x7fc00000U)));
  return mlir::arith::SelectOp::create(mb.b, fl.loc(), isNan, qnanF, f);
}

static mlir::Value buildV2F32(FnLowerer &fl, mlir::Value x, mlir::Value y) {
  auto &mb = fl.mb;
  mlir::Value v = mlir::LLVM::UndefOp::create(mb.b, fl.loc(), getV2F32Ty(mb));
  v = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), v, x, mb.cI32(0));
  v = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), v, y, mb.cI32(1));
  return v;
}

static mlir::Value buildV4F32(FnLowerer &fl, mlir::Value x, mlir::Value y, mlir::Value z, mlir::Value w) {
  auto &mb = fl.mb;
  mlir::Value v = mlir::LLVM::UndefOp::create(mb.b, fl.loc(), getV4F32Ty(mb));
  v = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), v, x, mb.cI32(0));
  v = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), v, y, mb.cI32(1));
  v = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), v, z, mb.cI32(2));
  v = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), v, w, mb.cI32(3));
  return v;
}

static mlir::Value extractLaneF32(FnLowerer &fl, mlir::Value vec, int32_t lane) {
  return mlir::LLVM::ExtractElementOp::create(fl.mb.b, fl.loc(), vec, fl.mb.cI32(lane));
}

static BoxedVal packV2ToBoxed(FnLowerer &fl, mlir::Value v2) {
  auto &mb = fl.mb;
  mlir::Value cx = mb.canonF32(extractLaneF32(fl, v2, 0));
  mlir::Value cy = mb.canonF32(extractLaneF32(fl, v2, 1));
  mlir::Value hi = mlir::arith::ShLIOp::create(mb.b, fl.loc(), cy, mb.cI64(32));
  return {mb.cI16(TAG_VEC2F), mlir::arith::OrIOp::create(mb.b, fl.loc(), cx, hi)};
}

static mlir::Value unpackBoxedToV2(FnLowerer &fl, BoxedVal bv) {
  auto &mb = fl.mb;
  auto lo32 = mb.payToI32(bv.pay);
  auto hi32 = mb.payToI32(mlir::arith::ShRUIOp::create(mb.b, fl.loc(), bv.pay, mb.cI64(32)));
  return buildV2F32(fl,
                    mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, lo32),
                    mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, hi32));
}

static llvm::StringRef stripRoPrefix(llvm::StringRef ty) {
  ty = ty.trim();
  while (ty.starts_with("ro:")) ty = ty.drop_front(3).trim();
  return ty;
}

static uint16_t vecTagForType(llvm::StringRef rawTy) {
  const llvm::StringRef ty = stripRoPrefix(rawTy);
  if (ty == "Vec2f") return TAG_VEC2F;
  if (ty == "Vec3f") return TAG_VEC3F;
  if (ty == "Vec4f") return TAG_VEC4F;
  if (ty == "Quatf") return TAG_QUATF;
  if (ty == "Mat4f") return TAG_MAT4F;
  return TAG_UNDEF;
}

static BoxedVal packV4ToBoxed(FnLowerer &fl, mlir::Value v4, llvm::StringRef rawVecTy) {
  auto &mb = fl.mb;
  const llvm::StringRef vecTy = stripRoPrefix(rawVecTy);
  mlir::Value x = canonScalarF32Val(fl, extractLaneF32(fl, v4, 0));
  mlir::Value y = canonScalarF32Val(fl, extractLaneF32(fl, v4, 1));
  mlir::Value z = canonScalarF32Val(fl, extractLaneF32(fl, v4, 2));
  mlir::Value w = (vecTy == "Vec3f")
                      ? mlir::arith::ConstantFloatOp::create(mb.b, fl.loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(0.0f)).getResult()
                      : canonScalarF32Val(fl, extractLaneF32(fl, v4, 3));
  if (mb.opts.isHotHostModule) {
    mlir::Value argBuf;
    mlir::Value outBuf;
    {
      mlir::OpBuilder::InsertionGuard ig(mb.b);
      mb.b.setInsertionPointToStart(fl.entryBlk);
      argBuf = mlir::LLVM::AllocaOp::create(mb.b, fl.loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(4), 16);
      outBuf = mlir::LLVM::AllocaOp::create(mb.b, fl.loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
    }
    auto storeF32Arg = [&](int32_t idx, mlir::Value f) {
      auto ep = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.tsfgValTy, argBuf,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{idx});
      mb.storeTsfgVal(ep, {mb.cI16(TAG_F32), mb.canonF32(f)});
    };
    storeF32Arg(0, x);
    storeF32Arg(1, y);
    storeF32Arg(2, z);
    const bool isV3 = (vecTy == "Vec3f");
    if (!isV3) storeF32Arg(3, w);
    const int32_t opCode = isV3 ? ((VEC_KIND_VEC3F << 8) | 1) : ((VEC_KIND_VEC4F << 8) | 2);
    const int32_t argc = isV3 ? 3 : 4;
    mb.callVoid("tsfg_rt_vec_op", {fl.engArg, mb.cI32(opCode), argBuf, mb.cI32(argc), outBuf});
    fl.emitCheckTrapOnly();
    BoxedVal packed = mb.loadTsfgVal(outBuf);
    // Vec3f/Vec4f/Quatf share `VecStore.vec4_slabs`, so rewriting the tag preserves exact handle bits.
    return {mb.cI16(vecTagForType(vecTy)), packed.pay};
  }
  mlir::Value h = mb.callRet("tsfg_rt_vec4_pack", mb.i64Ty, {fl.engArg, x, y, z, w});
  fl.emitCheckTrapOnly();
  return {mb.cI16(vecTagForType(vecTy)), h};
}

static mlir::Value unpackBoxedToV4(FnLowerer &fl, BoxedVal bv, llvm::StringRef rawExpectedTy) {
  auto &mb = fl.mb;
  const llvm::StringRef expectedTy = stripRoPrefix(rawExpectedTy);
  if (mb.opts.isHotHostModule) {
    mlir::Value inBuf;
    mlir::Value outBuf;
    {
      mlir::OpBuilder::InsertionGuard ig(mb.b);
      mb.b.setInsertionPointToStart(fl.entryBlk);
      inBuf = mlir::LLVM::AllocaOp::create(mb.b, fl.loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
      outBuf = mlir::LLVM::AllocaOp::create(mb.b, fl.loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
    }
    mb.storeTsfgVal(inBuf, bv);
    const int32_t kind = (expectedTy == "Vec3f")
                             ? VEC_KIND_VEC3F
                             : ((expectedTy == "Quatf") ? VEC_KIND_QUATF : VEC_KIND_VEC4F);
    const int32_t lanes = (kind == VEC_KIND_VEC3F) ? 3 : 4;
    mlir::Value fVals[4];
    fVals[3] = mlir::arith::ConstantFloatOp::create(
        mb.b, fl.loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(0.0f));
    for (int32_t i = 0; i < lanes; ++i) {
      mb.callVoid("tsfg_rt_vec_field_get",
                  {fl.engArg, mb.cI32(kind), mb.cI32(i), inBuf, outBuf});
      fl.emitCheckTrapOnly();
      BoxedVal fv = mb.loadTsfgVal(outBuf);
      fVals[i] = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.payToI32(fv.pay));
    }
    return buildV4F32(fl, fVals[0], fVals[1], fVals[2], fVals[3]);
  }
  mlir::Value buf;
  {
    mlir::OpBuilder::InsertionGuard ig(mb.b);
    mb.b.setInsertionPointToStart(fl.entryBlk);
    buf = mlir::LLVM::AllocaOp::create(mb.b, fl.loc(), mb.ptrTy, getV4F32Ty(mb), mb.cI32(1), 16);
  }
  uint16_t expTag = vecTagForType(expectedTy);
  auto actTag32 = mlir::arith::ExtUIOp::create(mb.b, fl.loc(), mb.i32Ty, bv.tag);
  mb.callRet("tsfg_rt_vec4_unpack", mb.i32Ty,
             {fl.engArg, mb.cI32(expTag), actTag32, bv.pay, buf});
  fl.emitCheckTrapOnly();
  return mlir::LLVM::LoadOp::create(mb.b, fl.loc(), getV4F32Ty(mb), buf);
}

static BoxedVal packMat4ToBoxed(FnLowerer &fl, const std::vector<mlir::Value> &cols) {
  auto &mb = fl.mb;
  if (mb.opts.isHotHostModule) {
    mb.error = "[unified-mlir-build] Mat4f boxing unsupported in hot-host module (missing host ABI slot)";
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  mlir::Value buf;
  {
    mlir::OpBuilder::InsertionGuard ig(mb.b);
    mb.b.setInsertionPointToStart(fl.entryBlk);
    buf = mlir::LLVM::AllocaOp::create(mb.b, fl.loc(), mb.ptrTy, getV4F32Ty(mb), mb.cI32(4), 16);
  }
  for (int c = 0; c < 4; ++c) {
    mlir::Value vc = buildV4F32(fl,
                                canonScalarF32Val(fl, extractLaneF32(fl, cols[c], 0)),
                                canonScalarF32Val(fl, extractLaneF32(fl, cols[c], 1)),
                                canonScalarF32Val(fl, extractLaneF32(fl, cols[c], 2)),
                                canonScalarF32Val(fl, extractLaneF32(fl, cols[c], 3)));
    auto cp = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, getV4F32Ty(mb), buf,
                                        llvm::ArrayRef<mlir::LLVM::GEPArg>{c});
    mlir::LLVM::StoreOp::create(mb.b, fl.loc(), vc, cp);
  }
  mlir::Value h = mb.callRet("tsfg_rt_mat4_pack", mb.i64Ty, {fl.engArg, buf});
  fl.emitCheckTrapOnly();
  return {mb.cI16(TAG_MAT4F), h};
}

static std::vector<mlir::Value> unpackBoxedToMat4(FnLowerer &fl, BoxedVal bv) {
  auto &mb = fl.mb;
  if (mb.opts.isHotHostModule) {
    mlir::Value matBuf;
    mlir::Value colBuf;
    {
      mlir::OpBuilder::InsertionGuard ig(mb.b);
      mb.b.setInsertionPointToStart(fl.entryBlk);
      matBuf = mlir::LLVM::AllocaOp::create(mb.b, fl.loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
      colBuf = mlir::LLVM::AllocaOp::create(mb.b, fl.loc(), mb.ptrTy, mb.tsfgValTy, mb.cI32(1), 16);
    }
    mb.storeTsfgVal(matBuf, bv);
    std::vector<mlir::Value> cols(4);
    for (int32_t c = 0; c < 4; ++c) {
      mb.callVoid("tsfg_rt_vec_field_get",
                  {fl.engArg, mb.cI32(VEC_KIND_MAT4F), mb.cI32(c), matBuf, colBuf});
      fl.emitCheckTrapOnly();
      cols[c] = unpackBoxedToV4(fl, mb.loadTsfgVal(colBuf), "Vec4f");
    }
    return cols;
  }
  mlir::Value buf;
  {
    mlir::OpBuilder::InsertionGuard ig(mb.b);
    mb.b.setInsertionPointToStart(fl.entryBlk);
    buf = mlir::LLVM::AllocaOp::create(mb.b, fl.loc(), mb.ptrTy, getV4F32Ty(mb), mb.cI32(4), 16);
  }
  auto actTag32 = mlir::arith::ExtUIOp::create(mb.b, fl.loc(), mb.i32Ty, bv.tag);
  mb.callRet("tsfg_rt_mat4_unpack", mb.i32Ty, {fl.engArg, actTag32, bv.pay, buf});
  fl.emitCheckTrapOnly();
  std::vector<mlir::Value> cols(4);
  for (int c = 0; c < 4; ++c) {
    auto cp = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, getV4F32Ty(mb), buf,
                                        llvm::ArrayRef<mlir::LLVM::GEPArg>{c});
    cols[c] = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), getV4F32Ty(mb), cp);
  }
  return cols;
}

static bool isVec2ExprType(const HirExpr *e) {
  return e && (e->type == "Vec2f" || e->ownerType == "Vec2f");
}
static bool isVec3ExprType(const HirExpr *e) {
  return e && (e->type == "Vec3f" || e->ownerType == "Vec3f");
}
static bool isVec4OrQuatExprType(const HirExpr *e) {
  return e && (e->type == "Vec4f" || e->type == "Quatf" || e->ownerType == "Vec4f" || e->ownerType == "Quatf");
}

static bool tryEvalUnboxedVec2Expr(FnLowerer &fl, const HirExpr *e, mlir::Value &outV2) {
  if (!e || !isVec2ExprType(e)) return false;
  auto &mb = fl.mb;
  if (e->kind == "local") {
    if (const auto *vb = fl.lookupBinding(e->name)) {
      auto it = fl.activeUnboxedVec2.find(vb->bindingId);
      if (it != fl.activeUnboxedVec2.end()) {
        outV2 = it->second;
        return true;
      }
    }
    if (e->type == "Vec2f") {
      BoxedVal bv = fl.lowerExpr(e);
      if (fl.isTerminated()) return false;
      outV2 = unpackBoxedToV2(fl, bv);
      return true;
    }
    return false;
  }
  if (e->kind != "vec_op") return false;
  if (e->op == "vec2f" && e->args.size() >= 2) {
    BoxedVal a0 = fl.lowerExpr(e->args[0].get());
    if (fl.isTerminated()) return false;
    BoxedVal a1 = fl.lowerExpr(e->args[1].get());
    if (fl.isTerminated()) return false;
    mlir::Value x = boxedScalarToF32(fl, a0, e->args[0] ? e->args[0]->type : "");
    mlir::Value y = boxedScalarToF32(fl, a1, e->args[1] ? e->args[1]->type : "");
    outV2 = buildV2F32(fl, x, y);
    return true;
  }
  if ((e->op == "vecAdd" || e->op == "vecSub" || e->op == "vecMul" ||
       e->op == "add" || e->op == "sub" || e->op == "mul") && e->args.size() >= 2) {
    mlir::Value va, vb;
    if (!tryEvalUnboxedVec2Expr(fl, e->args[0].get(), va)) return false;
    if (!tryEvalUnboxedVec2Expr(fl, e->args[1].get(), vb)) return false;
    const bool isAdd = (e->op == "vecAdd" || e->op == "add");
    const bool isSub = (e->op == "vecSub" || e->op == "sub");
    outV2 = isAdd ? mlir::arith::AddFOp::create(mb.b, fl.loc(), va, vb).getResult()
          : (isSub ? mlir::arith::SubFOp::create(mb.b, fl.loc(), va, vb).getResult()
                   : mlir::arith::MulFOp::create(mb.b, fl.loc(), va, vb).getResult());
    return true;
  }
  if ((e->op == "vecScale" || e->op == "scale") && e->args.size() >= 2) {
    mlir::Value va;
    if (!tryEvalUnboxedVec2Expr(fl, e->args[0].get(), va)) return false;
    BoxedVal sv = fl.lowerExpr(e->args[1].get());
    if (fl.isTerminated()) return false;
    mlir::Value sf = canonScalarF32Val(fl, boxedScalarToF32(fl, sv, e->args[1] ? e->args[1]->type : ""));
    mlir::Value splat = buildV2F32(fl, sf, sf);
    outV2 = mlir::arith::MulFOp::create(mb.b, fl.loc(), va, splat);
    return true;
  }
  if ((e->op == "vecLerp" || e->op == "lerp") && e->args.size() >= 3) {
    mlir::Value va, vb;
    if (!tryEvalUnboxedVec2Expr(fl, e->args[0].get(), va)) return false;
    if (!tryEvalUnboxedVec2Expr(fl, e->args[1].get(), vb)) return false;
    BoxedVal tv = fl.lowerExpr(e->args[2].get());
    if (fl.isTerminated()) return false;
    mlir::Value tf = canonScalarF32Val(fl, boxedScalarToF32(fl, tv, e->args[2] ? e->args[2]->type : ""));
    mlir::Value t2 = buildV2F32(fl, tf, tf);
    mlir::Value diff = mlir::arith::SubFOp::create(mb.b, fl.loc(), vb, va);
    mlir::Value prod = mlir::arith::MulFOp::create(mb.b, fl.loc(), diff, t2);
    outV2 = mlir::arith::AddFOp::create(mb.b, fl.loc(), va, prod);
    return true;
  }
  if ((e->op == "vecClamp" || e->op == "clamp") && e->args.size() >= 3) {
    mlir::Value vv, vlo, vhi;
    if (!tryEvalUnboxedVec2Expr(fl, e->args[0].get(), vv)) return false;
    if (!tryEvalUnboxedVec2Expr(fl, e->args[1].get(), vlo)) return false;
    if (!tryEvalUnboxedVec2Expr(fl, e->args[2].get(), vhi)) return false;
    auto qnanF = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.cI32(static_cast<int32_t>(0x7fc00000U)));
    mlir::Value qnan2 = buildV2F32(fl, qnanF, qnanF);
    auto nanX = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, vv, vlo);
    auto nanHi = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, vhi, vhi);
    auto anyNan = mlir::arith::OrIOp::create(mb.b, fl.loc(), nanX, nanHi);
    auto ltLo = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::OLT, vv, vlo);
    auto gtHi = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::OGT, vv, vhi);
    auto s1 = mlir::arith::SelectOp::create(mb.b, fl.loc(), gtHi, vhi, vv);
    auto s2 = mlir::arith::SelectOp::create(mb.b, fl.loc(), ltLo, vlo, s1);
    outV2 = mlir::arith::SelectOp::create(mb.b, fl.loc(), anyNan, qnan2, s2);
    return true;
  }
  return false;
}

static bool tryEvalUnboxedMat4Expr(FnLowerer &fl, const HirExpr *e, std::vector<mlir::Value> &outCols);

// Exact 0-ULP column-major `mat4TransformVec4` matching `vec-math.zig:511` (`vec4Dot` pairwise tree `(p0+p1) + (p2+p3)`!)
static mlir::Value emitMat4TransformV4Exact(FnLowerer &fl, const std::vector<mlir::Value> &cols, mlir::Value vv) {
  auto &mb = fl.mb;
  auto splatLane = [&](mlir::Value v, int32_t ln) {
    llvm::SmallVector<int32_t, 4> m{ln, ln, ln, ln};
    return mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), v, v, m).getResult();
  };
  auto p0 = mlir::arith::MulFOp::create(mb.b, fl.loc(), cols[0], splatLane(vv, 0));
  auto p1 = mlir::arith::MulFOp::create(mb.b, fl.loc(), cols[1], splatLane(vv, 1));
  auto p2 = mlir::arith::MulFOp::create(mb.b, fl.loc(), cols[2], splatLane(vv, 2));
  auto p3 = mlir::arith::MulFOp::create(mb.b, fl.loc(), cols[3], splatLane(vv, 3));
  auto lo = mlir::arith::AddFOp::create(mb.b, fl.loc(), p0, p1);
  auto hi = mlir::arith::AddFOp::create(mb.b, fl.loc(), p2, p3);
  return mlir::arith::AddFOp::create(mb.b, fl.loc(), lo, hi);
}

static bool tryEvalUnboxedVec4Expr(FnLowerer &fl, const HirExpr *e, mlir::Value &outV4) {
  if (!e || (!isVec3ExprType(e) && !isVec4OrQuatExprType(e))) return false;
  auto &mb = fl.mb;
  const bool isV3 = (e->type == "Vec3f" || (e->type.empty() && e->ownerType == "Vec3f"));
  if (e->kind == "local") {
    if (const auto *vb = fl.lookupBinding(e->name)) {
      auto it = fl.activeUnboxedVec4.find(vb->bindingId);
      if (it != fl.activeUnboxedVec4.end()) {
        outV4 = it->second;
        return true;
      }
    }
    if (e->type == "Vec3f" || e->type == "Vec4f" || e->type == "Quatf") {
      BoxedVal bv = fl.lowerExpr(e);
      if (fl.isTerminated()) return false;
      outV4 = unpackBoxedToV4(fl, bv, e->type);
      return true;
    }
    return false;
  }
  if (e->kind == "prop_get" && !e->optional && e->target.empty() &&
      e->receiver && e->receiver->type == "Mat4f") {
    std::vector<mlir::Value> cols;
    if (tryEvalUnboxedMat4Expr(fl, e->receiver.get(), cols)) {
      int cidx = (e->name == "c1" || e->fieldIndex == 1) ? 1
               : ((e->name == "c2" || e->fieldIndex == 2) ? 2
               : ((e->name == "c3" || e->fieldIndex == 3) ? 3 : 0));
      outV4 = cols[cidx];
      return true;
    }
  }
  if (e->kind != "vec_op") return false;
  auto zeroF = [&]() -> mlir::Value {
    return mlir::arith::ConstantFloatOp::create(mb.b, fl.loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(0.0f));
  };
  auto oneF = [&]() -> mlir::Value {
    return mlir::arith::ConstantFloatOp::create(mb.b, fl.loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(1.0f));
  };
  if (e->op == "vec3f" && e->args.size() >= 3) {
    BoxedVal a0 = fl.lowerExpr(e->args[0].get()); if (fl.isTerminated()) return false;
    BoxedVal a1 = fl.lowerExpr(e->args[1].get()); if (fl.isTerminated()) return false;
    BoxedVal a2 = fl.lowerExpr(e->args[2].get()); if (fl.isTerminated()) return false;
    outV4 = buildV4F32(fl,
                       boxedScalarToF32(fl, a0, e->args[0] ? e->args[0]->type : ""),
                       boxedScalarToF32(fl, a1, e->args[1] ? e->args[1]->type : ""),
                       boxedScalarToF32(fl, a2, e->args[2] ? e->args[2]->type : ""),
                       zeroF());
    return true;
  }
  if ((e->op == "vec4f" || e->op == "quatf") && e->args.size() >= 4) {
    BoxedVal a0 = fl.lowerExpr(e->args[0].get()); if (fl.isTerminated()) return false;
    BoxedVal a1 = fl.lowerExpr(e->args[1].get()); if (fl.isTerminated()) return false;
    BoxedVal a2 = fl.lowerExpr(e->args[2].get()); if (fl.isTerminated()) return false;
    BoxedVal a3 = fl.lowerExpr(e->args[3].get()); if (fl.isTerminated()) return false;
    outV4 = buildV4F32(fl,
                       boxedScalarToF32(fl, a0, e->args[0] ? e->args[0]->type : ""),
                       boxedScalarToF32(fl, a1, e->args[1] ? e->args[1]->type : ""),
                       boxedScalarToF32(fl, a2, e->args[2] ? e->args[2]->type : ""),
                       boxedScalarToF32(fl, a3, e->args[3] ? e->args[3]->type : ""));
    return true;
  }
  if (e->op == "quatfIdentity" || e->op == "quat_identity") {
    mlir::Value z = zeroF();
    outV4 = buildV4F32(fl, z, z, z, oneF());
    return true;
  }
  if ((e->op == "vecAdd" || e->op == "vecSub" || e->op == "vecMul" ||
       e->op == "add" || e->op == "sub" || e->op == "mul") && e->args.size() >= 2) {
    mlir::Value va, vb;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[0].get(), va)) return false;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[1].get(), vb)) return false;
    const bool isAdd = (e->op == "vecAdd" || e->op == "add");
    const bool isSub = (e->op == "vecSub" || e->op == "sub");
    mlir::Value r = isAdd ? mlir::arith::AddFOp::create(mb.b, fl.loc(), va, vb).getResult()
                  : (isSub ? mlir::arith::SubFOp::create(mb.b, fl.loc(), va, vb).getResult()
                           : mlir::arith::MulFOp::create(mb.b, fl.loc(), va, vb).getResult());
    if (isV3) r = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), r, zeroF(), mb.cI32(3));
    outV4 = r;
    return true;
  }
  if ((e->op == "vecScale" || e->op == "scale") && e->args.size() >= 2) {
    mlir::Value va;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[0].get(), va)) return false;
    BoxedVal sv = fl.lowerExpr(e->args[1].get()); if (fl.isTerminated()) return false;
    mlir::Value sf = canonScalarF32Val(fl, boxedScalarToF32(fl, sv, e->args[1] ? e->args[1]->type : ""));
    mlir::Value splat = buildV4F32(fl, sf, sf, sf, isV3 ? zeroF() : sf);
    outV4 = mlir::arith::MulFOp::create(mb.b, fl.loc(), va, splat);
    return true;
  }
  if ((e->op == "vecCross" || e->op == "cross") && e->args.size() >= 2) {
    mlir::Value va, vb;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[0].get(), va)) return false;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[1].get(), vb)) return false;
    llvm::SmallVector<int32_t, 4> yzx{1, 2, 0, 3};
    llvm::SmallVector<int32_t, 4> zxy{2, 0, 1, 3};
    auto a1 = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), va, va, yzx);
    auto b1 = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), vb, vb, zxy);
    auto a2 = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), va, va, zxy);
    auto b2 = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), vb, vb, yzx);
    auto p1 = mlir::arith::MulFOp::create(mb.b, fl.loc(), a1, b1);
    auto p2 = mlir::arith::MulFOp::create(mb.b, fl.loc(), a2, b2);
    mlir::Value r = mlir::arith::SubFOp::create(mb.b, fl.loc(), p1, p2);
    outV4 = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), r, zeroF(), mb.cI32(3));
    return true;
  }
  if ((e->op == "vecLerp" || e->op == "lerp") && e->args.size() >= 3) {
    mlir::Value va, vb;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[0].get(), va)) return false;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[1].get(), vb)) return false;
    BoxedVal tv = fl.lowerExpr(e->args[2].get()); if (fl.isTerminated()) return false;
    mlir::Value tf = canonScalarF32Val(fl, boxedScalarToF32(fl, tv, e->args[2] ? e->args[2]->type : ""));
    mlir::Value t4 = buildV4F32(fl, tf, tf, tf, isV3 ? zeroF() : tf);
    mlir::Value r = mlir::arith::AddFOp::create(mb.b, fl.loc(), va,
                                                mlir::arith::MulFOp::create(mb.b, fl.loc(),
                                                                            mlir::arith::SubFOp::create(mb.b, fl.loc(), vb, va), t4));
    if (isV3) r = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), r, zeroF(), mb.cI32(3));
    outV4 = r;
    return true;
  }
  if ((e->op == "vecClamp" || e->op == "clamp") && e->args.size() >= 3) {
    mlir::Value vv, vlo, vhi;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[0].get(), vv)) return false;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[1].get(), vlo)) return false;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[2].get(), vhi)) return false;
    auto qnanF = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.cI32(static_cast<int32_t>(0x7fc00000U)));
    mlir::Value qnan4 = buildV4F32(fl, qnanF, qnanF, qnanF, qnanF);
    auto nanX = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, vv, vlo);
    auto nanHi = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, vhi, vhi);
    auto anyNan = mlir::arith::OrIOp::create(mb.b, fl.loc(), nanX, nanHi);
    auto ltLo = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::OLT, vv, vlo);
    auto gtHi = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::OGT, vv, vhi);
    auto s1 = mlir::arith::SelectOp::create(mb.b, fl.loc(), gtHi, vhi, vv);
    auto s2 = mlir::arith::SelectOp::create(mb.b, fl.loc(), ltLo, vlo, s1);
    mlir::Value r = mlir::arith::SelectOp::create(mb.b, fl.loc(), anyNan, qnan4, s2);
    if (isV3) r = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), r, zeroF(), mb.cI32(3));
    outV4 = r;
    return true;
  }
  if ((e->op == "quatMul" || e->op == "quat_mul") && e->args.size() >= 2) {
    mlir::Value qa, qb;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[0].get(), qa)) return false;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[1].get(), qb)) return false;
    mlir::Value ax = extractLaneF32(fl, qa, 0), ay = extractLaneF32(fl, qa, 1), az = extractLaneF32(fl, qa, 2), aw = extractLaneF32(fl, qa, 3);
    mlir::Value bx = extractLaneF32(fl, qb, 0), by = extractLaneF32(fl, qb, 1), bz = extractLaneF32(fl, qb, 2), bw = extractLaneF32(fl, qb, 3);
    auto fadd = [&](mlir::Value u, mlir::Value v) { return mlir::arith::AddFOp::create(mb.b, fl.loc(), u, v).getResult(); };
    auto fsub = [&](mlir::Value u, mlir::Value v) { return mlir::arith::SubFOp::create(mb.b, fl.loc(), u, v).getResult(); };
    auto fmul = [&](mlir::Value u, mlir::Value v) { return mlir::arith::MulFOp::create(mb.b, fl.loc(), u, v).getResult(); };
    // Exact 0-ULP balanced parenthesization matching `vec-math.zig:377`!
    mlir::Value rx = fadd(fadd(fmul(aw, bx), fmul(ax, bw)), fsub(fmul(ay, bz), fmul(az, by)));
    mlir::Value ry = fadd(fadd(fmul(aw, by), fmul(ay, bw)), fsub(fmul(az, bx), fmul(ax, bz)));
    mlir::Value rz = fadd(fadd(fmul(aw, bz), fmul(az, bw)), fsub(fmul(ax, by), fmul(ay, bx)));
    mlir::Value rw = fsub(fsub(fmul(aw, bw), fmul(ax, bx)), fadd(fmul(ay, by), fmul(az, bz)));
    outV4 = buildV4F32(fl, rx, ry, rz, rw);
    return true;
  }
  if ((e->op == "quatRotateVec3" || e->op == "quat_rotate_vec3") && e->args.size() >= 2) {
    mlir::Value qv, vv;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[0].get(), qv)) return false;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[1].get(), vv)) return false;
    llvm::SmallVector<int32_t, 4> yzx{1, 2, 0, 3};
    llvm::SmallVector<int32_t, 4> zxy{2, 0, 1, 3};
    auto cross3 = [&](mlir::Value a, mlir::Value b) -> mlir::Value {
      auto a1 = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), a, a, yzx);
      auto b1 = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), b, b, zxy);
      auto a2 = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), a, a, zxy);
      auto b2 = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), b, b, yzx);
      return mlir::arith::SubFOp::create(mb.b, fl.loc(),
                                         mlir::arith::MulFOp::create(mb.b, fl.loc(), a1, b1),
                                         mlir::arith::MulFOp::create(mb.b, fl.loc(), a2, b2));
    };
    mlir::Value twoF = mlir::arith::ConstantFloatOp::create(mb.b, fl.loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(2.0f));
    mlir::Value two4 = buildV4F32(fl, twoF, twoF, twoF, zeroF());
    mlir::Value t = mlir::arith::MulFOp::create(mb.b, fl.loc(), cross3(qv, vv), two4);
    mlir::Value qw = extractLaneF32(fl, qv, 3);
    mlir::Value qw4 = buildV4F32(fl, qw, qw, qw, zeroF());
    mlir::Value qwt = mlir::arith::MulFOp::create(mb.b, fl.loc(), t, qw4);
    mlir::Value ct = cross3(qv, t);
    mlir::Value r = mlir::arith::AddFOp::create(mb.b, fl.loc(),
                                                mlir::arith::AddFOp::create(mb.b, fl.loc(), vv, qwt), ct);
    outV4 = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), r, zeroF(), mb.cI32(3));
    return true;
  }
  if ((e->op == "mat4TransformVec4" || e->op == "mat4_mul_vec4") && e->args.size() >= 2) {
    std::vector<mlir::Value> cols;
    mlir::Value vv;
    if (!tryEvalUnboxedMat4Expr(fl, e->args[0].get(), cols)) return false;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[1].get(), vv)) return false;
    outV4 = emitMat4TransformV4Exact(fl, cols, vv);
    return true;
  }
  return false;
}

static bool tryEvalUnboxedMat4Expr(FnLowerer &fl, const HirExpr *e, std::vector<mlir::Value> &outCols) {
  if (!e || (e->type != "Mat4f" && e->ownerType != "Mat4f")) return false;
  auto &mb = fl.mb;
  if (e->kind == "local") {
    if (const auto *vb = fl.lookupBinding(e->name)) {
      auto it = fl.activeUnboxedMat4.find(vb->bindingId);
      if (it != fl.activeUnboxedMat4.end()) {
        outCols = it->second;
        return true;
      }
    }
    if (e->type == "Mat4f") {
      BoxedVal bv = fl.lowerExpr(e);
      if (fl.isTerminated()) return false;
      outCols = unpackBoxedToMat4(fl, bv);
      return true;
    }
    return false;
  }
  if (e->kind != "vec_op") return false;
  auto zeroF = [&]() -> mlir::Value {
    return mlir::arith::ConstantFloatOp::create(mb.b, fl.loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(0.0f));
  };
  auto oneF = [&]() -> mlir::Value {
    return mlir::arith::ConstantFloatOp::create(mb.b, fl.loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(1.0f));
  };
  if (e->op == "mat4fIdentity" || e->op == "mat4_identity") {
    mlir::Value z = zeroF(), o = oneF();
    outCols = {buildV4F32(fl, o, z, z, z), buildV4F32(fl, z, o, z, z),
               buildV4F32(fl, z, z, o, z), buildV4F32(fl, z, z, z, o)};
    return true;
  }
  if (e->op == "mat4f" && e->args.size() >= 4) {
    outCols.resize(4);
    for (int c = 0; c < 4; ++c) {
      if (!tryEvalUnboxedVec4Expr(fl, e->args[c].get(), outCols[c])) return false;
    }
    return true;
  }
  if ((e->op == "mat4fTRS" || e->op == "mat4_from_trs") && e->args.size() >= 3) {
    mlir::Value tv, qv, sv;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[0].get(), tv)) return false;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[1].get(), qv)) return false;
    if (!tryEvalUnboxedVec4Expr(fl, e->args[2].get(), sv)) return false;
    mlir::Value qx = extractLaneF32(fl, qv, 0), qy = extractLaneF32(fl, qv, 1),
                qz = extractLaneF32(fl, qv, 2), qw = extractLaneF32(fl, qv, 3);
    mlir::Value sx = extractLaneF32(fl, sv, 0), sy = extractLaneF32(fl, sv, 1), sz = extractLaneF32(fl, sv, 2);
    auto fadd = [&](mlir::Value u, mlir::Value v) { return mlir::arith::AddFOp::create(mb.b, fl.loc(), u, v).getResult(); };
    auto fsub = [&](mlir::Value u, mlir::Value v) { return mlir::arith::SubFOp::create(mb.b, fl.loc(), u, v).getResult(); };
    auto fmul = [&](mlir::Value u, mlir::Value v) { return mlir::arith::MulFOp::create(mb.b, fl.loc(), u, v).getResult(); };
    mlir::Value x2 = fadd(qx, qx), y2 = fadd(qy, qy), z2 = fadd(qz, qz);
    mlir::Value xx = fmul(qx, x2), xy = fmul(qx, y2), xz = fmul(qx, z2);
    mlir::Value yy = fmul(qy, y2), yz = fmul(qy, z2), zz = fmul(qz, z2);
    mlir::Value wx = fmul(qw, x2), wy = fmul(qw, y2), wz = fmul(qw, z2);
    mlir::Value z = zeroF(), o = oneF();
    outCols = {
        buildV4F32(fl, fmul(fsub(o, fadd(yy, zz)), sx), fmul(fadd(xy, wz), sx), fmul(fsub(xz, wy), sx), z),
        buildV4F32(fl, fmul(fsub(xy, wz), sy), fmul(fsub(o, fadd(xx, zz)), sy), fmul(fadd(yz, wx), sy), z),
        buildV4F32(fl, fmul(fadd(xz, wy), sz), fmul(fsub(yz, wx), sz), fmul(fsub(o, fadd(xx, yy)), sz), z),
        buildV4F32(fl,
                   canonScalarF32Val(fl, extractLaneF32(fl, tv, 0)),
                   canonScalarF32Val(fl, extractLaneF32(fl, tv, 1)),
                   canonScalarF32Val(fl, extractLaneF32(fl, tv, 2)), o),
    };
    return true;
  }
  if ((e->op == "mat4Transpose" || e->op == "mat4_transpose") && e->args.size() >= 1) {
    std::vector<mlir::Value> mc;
    if (!tryEvalUnboxedMat4Expr(fl, e->args[0].get(), mc)) return false;
    auto t01_lo = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), mc[0], mc[1], llvm::SmallVector<int32_t, 4>{0, 4, 1, 5});
    auto t23_lo = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), mc[2], mc[3], llvm::SmallVector<int32_t, 4>{0, 4, 1, 5});
    auto t01_hi = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), mc[0], mc[1], llvm::SmallVector<int32_t, 4>{2, 6, 3, 7});
    auto t23_hi = mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), mc[2], mc[3], llvm::SmallVector<int32_t, 4>{2, 6, 3, 7});
    outCols = {
        mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), t01_lo, t23_lo, llvm::SmallVector<int32_t, 4>{0, 1, 4, 5}),
        mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), t01_lo, t23_lo, llvm::SmallVector<int32_t, 4>{2, 3, 6, 7}),
        mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), t01_hi, t23_hi, llvm::SmallVector<int32_t, 4>{0, 1, 4, 5}),
        mlir::LLVM::ShuffleVectorOp::create(mb.b, fl.loc(), t01_hi, t23_hi, llvm::SmallVector<int32_t, 4>{2, 3, 6, 7}),
    };
    return true;
  }
  if ((e->op == "mat4Mul" || e->op == "mat4_mul") && e->args.size() >= 2) {
    std::vector<mlir::Value> aCols, bCols;
    if (!tryEvalUnboxedMat4Expr(fl, e->args[0].get(), aCols)) return false;
    if (!tryEvalUnboxedMat4Expr(fl, e->args[1].get(), bCols)) return false;
    outCols.resize(4);
    for (int c = 0; c < 4; ++c) {
      outCols[c] = emitMat4TransformV4Exact(fl, aCols, bCols[c]);
    }
    return true;
  }
  return false;
}

bool tryBindUnboxedVecConstStmt(FnLowerer &fl, const HirStmt &s, bool mayEscapeBoxed) {
  if (s.kind != "var" || s.mutableVar || s.captured || s.envSlot >= 0 || s.name.empty() || !s.expr) {
    return false;
  }
  if (s.type == "Vec2f") {
    mlir::Value v2;
    if (!tryEvalUnboxedVec2Expr(fl, s.expr.get(), v2) || fl.isTerminated()) return false;
    auto slot = fl.allocLocalSlot(s.type);
    if (mayEscapeBoxed) fl.storeSlot(slot, packV2ToBoxed(fl, v2));
    fl.scopes.back()[s.name] = slot;
    fl.recordLocalBinding(s.name, s.type, true, false, s.expr.get());
    if (const auto *vb = fl.lookupBinding(s.name)) {
      fl.activeUnboxedVec2[vb->bindingId] = v2;
    }
    return true;
  }
  if (s.type == "Vec3f" || s.type == "Vec4f" || s.type == "Quatf") {
    mlir::Value v4;
    if (!tryEvalUnboxedVec4Expr(fl, s.expr.get(), v4) || fl.isTerminated()) return false;
    auto slot = fl.allocLocalSlot(s.type);
    if (mayEscapeBoxed) fl.storeSlot(slot, packV4ToBoxed(fl, v4, s.type));
    fl.scopes.back()[s.name] = slot;
    fl.recordLocalBinding(s.name, s.type, true, false, s.expr.get());
    if (const auto *vb = fl.lookupBinding(s.name)) {
      fl.activeUnboxedVec4[vb->bindingId] = v4;
    }
    return true;
  }
  if (s.type == "Mat4f") {
    if (mayEscapeBoxed && fl.mb.opts.isHotHostModule) return false;
    std::vector<mlir::Value> cols;
    if (!tryEvalUnboxedMat4Expr(fl, s.expr.get(), cols) || fl.isTerminated()) return false;
    auto slot = fl.allocLocalSlot(s.type);
    if (mayEscapeBoxed) fl.storeSlot(slot, packMat4ToBoxed(fl, cols));
    fl.scopes.back()[s.name] = slot;
    fl.recordLocalBinding(s.name, s.type, true, false, s.expr.get());
    if (const auto *vb = fl.lookupBinding(s.name)) {
      fl.activeUnboxedMat4[vb->bindingId] = std::move(cols);
    }
    return true;
  }
  return false;
}

bool tryLoadUnboxedVecLocalBoxed(FnLowerer &fl, llvm::StringRef varName, llvm::StringRef varTy, BoxedVal &outVal) {
  const auto *vb = fl.lookupBinding(varName.str());
  if (!vb || vb->bindingId == kInvalidBindingId) return false;
  if (varTy == "Vec2f") {
    auto it = fl.activeUnboxedVec2.find(vb->bindingId);
    if (it != fl.activeUnboxedVec2.end()) {
      outVal = packV2ToBoxed(fl, it->second);
      return true;
    }
  } else if (varTy == "Vec3f" || varTy == "Vec4f" || varTy == "Quatf") {
    auto it = fl.activeUnboxedVec4.find(vb->bindingId);
    if (it != fl.activeUnboxedVec4.end()) {
      outVal = packV4ToBoxed(fl, it->second, varTy);
      return true;
    }
  } else if (varTy == "Mat4f") {
    auto it = fl.activeUnboxedMat4.find(vb->bindingId);
    if (it != fl.activeUnboxedMat4.end()) {
      outVal = packMat4ToBoxed(fl, it->second);
      return true;
    }
  }
  return false;
}

bool tryLowerUnboxedVecFieldGet(FnLowerer &fl, const HirExpr *e, BoxedVal &outVal) {
  if (!e || !e->receiver || e->receiver->kind != "local") return false;
  const auto *vb = fl.lookupBinding(e->receiver->name);
  if (!vb || vb->bindingId == kInvalidBindingId) return false;
  auto &mb = fl.mb;
  int32_t kind = vecKindFromType(!e->ownerType.empty() ? llvm::StringRef(e->ownerType) : llvm::StringRef(e->receiver->type));
  if (kind < 0) return false;
  int32_t fidx = e->fieldIndex;
  if (fidx < 0 || fidx > 3) {
    if (e->name == "x" || e->name == "c0") fidx = 0;
    else if (e->name == "y" || e->name == "c1") fidx = 1;
    else if (e->name == "z" || e->name == "c2") fidx = 2;
    else if (e->name == "w" || e->name == "c3") fidx = 3;
    else fidx = 0;
  }
  if (kind == VEC_KIND_VEC2F && (fidx == 0 || fidx == 1)) {
    auto it2 = fl.activeUnboxedVec2.find(vb->bindingId);
    if (it2 != fl.activeUnboxedVec2.end()) {
      outVal = {mb.cI16(TAG_F32), mb.canonF32(extractLaneF32(fl, it2->second, fidx))};
      return true;
    }
  }
  if ((kind == VEC_KIND_VEC3F && fidx >= 0 && fidx <= 2) ||
      ((kind == VEC_KIND_VEC4F || kind == VEC_KIND_QUATF) && fidx >= 0 && fidx <= 3)) {
    auto it4 = fl.activeUnboxedVec4.find(vb->bindingId);
    if (it4 != fl.activeUnboxedVec4.end()) {
      outVal = {mb.cI16(TAG_F32), mb.canonF32(extractLaneF32(fl, it4->second, fidx))};
      return true;
    }
  }
  if (kind == VEC_KIND_MAT4F && fidx >= 0 && fidx <= 3) {
    auto itM = fl.activeUnboxedMat4.find(vb->bindingId);
    if (itM != fl.activeUnboxedMat4.end()) {
      outVal = packV4ToBoxed(fl, itM->second[fidx], "Vec4f");
      return true;
    }
  }
  return false;
}

void bindDirectUnboxedVecParam(FnLowerer &fl, LexicalBindingId bid, mlir::Value vregsBasePtr,
                               uint32_t vregOffset, uint32_t vSlots, llvm::StringRef rawParamTy,
                               bool paramImm, LocalSlot fallbackSlot) {
  auto &mb = fl.mb;
  const llvm::StringRef paramTy = stripRoPrefix(rawParamTy);
  mlir::Type v4Ty = getV4F32Ty(mb);
  mlir::Value zeroF = mlir::arith::ConstantFloatOp::create(
      mb.b, fl.loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(0.0f));
  mlir::Value zeroV4 = buildV4F32(fl, zeroF, zeroF, zeroF, zeroF);
  auto nonNull = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ne,
                                             mb.ptrToPay(vregsBasePtr), mb.cI64(0));

  auto loadSlotOrZero = [&](uint32_t slotIdx) -> mlir::Value {
    auto *ldB = fl.createBlock();
    auto *zB = fl.createBlock();
    auto *mgB = fl.createBlock();
    mgB->addArgument(v4Ty, fl.loc());
    mlir::cf::CondBranchOp::create(mb.b, fl.loc(), nonNull, ldB, zB);
    mb.b.setInsertionPointToStart(ldB);
    auto sp = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, v4Ty, vregsBasePtr,
                                        llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(slotIdx)});
    mlir::Value lv = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), v4Ty, sp, /*alignment=*/4);
    mlir::cf::BranchOp::create(mb.b, fl.loc(), mgB, mlir::ValueRange{lv});
    mb.b.setInsertionPointToStart(zB);
    mlir::cf::BranchOp::create(mb.b, fl.loc(), mgB, mlir::ValueRange{zeroV4});
    mb.b.setInsertionPointToStart(mgB);
    return mgB->getArgument(0);
  };

  if (vSlots == 1) {
    mlir::Value v4 = loadSlotOrZero(vregOffset);
    if (paramTy == "Vec3f") {
      v4 = mlir::LLVM::InsertElementOp::create(mb.b, fl.loc(), v4, zeroF, mb.cI32(3));
    }
    if (paramImm && bid != kInvalidBindingId) {
      fl.activeUnboxedVec4[bid] = v4;
    } else {
      fl.storeSlot(fallbackSlot, packV4ToBoxed(fl, v4, paramTy));
    }
    return;
  }
  if (vSlots == 4) {
    std::vector<mlir::Value> cols(4);
    for (uint32_t c = 0; c < 4; ++c) cols[c] = loadSlotOrZero(vregOffset + c);
    if (paramImm && bid != kInvalidBindingId) {
      fl.activeUnboxedMat4[bid] = std::move(cols);
    } else {
      fl.storeSlot(fallbackSlot, packMat4ToBoxed(fl, cols));
    }
  }
}

void evalAndStoreDirectUnboxedVecReturn(FnLowerer &fl, const HirExpr *expr,
                                        mlir::Value outVregAlloca, uint32_t vregRetSlots,
                                        llvm::StringRef rawRetTy) {
  auto &mb = fl.mb;
  const llvm::StringRef retTy = stripRoPrefix(rawRetTy);
  mlir::Type v4Ty = getV4F32Ty(mb);
  mlir::Value zeroF = mlir::arith::ConstantFloatOp::create(
      mb.b, fl.loc(), llvm::cast<mlir::FloatType>(mb.f32Ty), llvm::APFloat(0.0f));
  if (vregRetSlots == 1) {
    mlir::Value v4;
    if (!tryEvalUnboxedVec4Expr(fl, expr, v4)) {
      if (fl.isTerminated()) return;
      BoxedVal rv = fl.lowerExpr(expr);
      if (fl.isTerminated()) return;
      v4 = unpackBoxedToV4(fl, rv, retTy);
      if (fl.isTerminated()) return;
    }
    if (fl.isTerminated()) return;
    mlir::Value cv = buildV4F32(
        fl,
        canonScalarF32Val(fl, extractLaneF32(fl, v4, 0)),
        canonScalarF32Val(fl, extractLaneF32(fl, v4, 1)),
        canonScalarF32Val(fl, extractLaneF32(fl, v4, 2)),
        retTy == "Vec3f" ? zeroF : canonScalarF32Val(fl, extractLaneF32(fl, v4, 3)));
    mlir::LLVM::StoreOp::create(mb.b, fl.loc(), cv, outVregAlloca, /*alignment=*/16);
    return;
  }
  if (vregRetSlots == 4) {
    std::vector<mlir::Value> cols;
    if (!tryEvalUnboxedMat4Expr(fl, expr, cols)) {
      if (fl.isTerminated()) return;
      BoxedVal rv = fl.lowerExpr(expr);
      if (fl.isTerminated()) return;
      cols = unpackBoxedToMat4(fl, rv);
      if (fl.isTerminated()) return;
    }
    if (fl.isTerminated() || cols.size() < 4) return;
    for (int c = 0; c < 4; ++c) {
      mlir::Value cv = buildV4F32(
          fl,
          canonScalarF32Val(fl, extractLaneF32(fl, cols[c], 0)),
          canonScalarF32Val(fl, extractLaneF32(fl, cols[c], 1)),
          canonScalarF32Val(fl, extractLaneF32(fl, cols[c], 2)),
          canonScalarF32Val(fl, extractLaneF32(fl, cols[c], 3)));
      auto cp = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, v4Ty, outVregAlloca,
                                          llvm::ArrayRef<mlir::LLVM::GEPArg>{c});
      mlir::LLVM::StoreOp::create(mb.b, fl.loc(), cv, cp, /*alignment=*/16);
    }
  }
}

BoxedVal lowerVecOpExpr(FnLowerer &fl, const HirExpr *e) {
  auto &mb = fl.mb;
  int32_t opCode = vecOpCodeFromHir(e->op, e->ownerType);
  if (opCode < 0) {
    mb.error = "r01-vec-invalid-op: unknown vec_op '" + e->op + "' for '" + e->ownerType + "'";
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  if (e->type == "Vec2f") {
    mlir::Value v2;
    if (tryEvalUnboxedVec2Expr(fl, e, v2)) return packV2ToBoxed(fl, v2);
  }
  if (e->type == "Vec3f" || e->type == "Vec4f" || e->type == "Quatf") {
    mlir::Value v4;
    if (tryEvalUnboxedVec4Expr(fl, e, v4)) return packV4ToBoxed(fl, v4, e->type);
  }
  if (e->type == "Mat4f" && !mb.opts.isHotHostModule) {
    std::vector<mlir::Value> cols;
    if (tryEvalUnboxedMat4Expr(fl, e, cols)) return packMat4ToBoxed(fl, cols);
  }
  llvm::StringRef arg0Ty = (!e->args.empty() && e->args[0]) ? llvm::StringRef(e->args[0]->type) : llvm::StringRef(e->ownerType);
  if (arg0Ty == "Vec2f" && (e->op == "vecDot" || e->op == "dot" || e->op == "vecLengthSq" || e->op == "length_sq")) {
    mlir::Value va, vb;
    if ((e->op == "vecDot" || e->op == "dot") && e->args.size() >= 2 &&
        tryEvalUnboxedVec2Expr(fl, e->args[0].get(), va) &&
        tryEvalUnboxedVec2Expr(fl, e->args[1].get(), vb)) {
      mlir::Value prod = mlir::arith::MulFOp::create(mb.b, fl.loc(), va, vb);
      mlir::Value s = mlir::arith::AddFOp::create(mb.b, fl.loc(), extractLaneF32(fl, prod, 0), extractLaneF32(fl, prod, 1));
      return {mb.cI16(TAG_F32), mb.canonF32(s)};
    }
    if ((e->op == "vecLengthSq" || e->op == "length_sq") && e->args.size() >= 1 &&
        tryEvalUnboxedVec2Expr(fl, e->args[0].get(), va)) {
      mlir::Value prod = mlir::arith::MulFOp::create(mb.b, fl.loc(), va, va);
      mlir::Value s = mlir::arith::AddFOp::create(mb.b, fl.loc(), extractLaneF32(fl, prod, 0), extractLaneF32(fl, prod, 1));
      return {mb.cI16(TAG_F32), mb.canonF32(s)};
    }
  }
  if ((arg0Ty == "Vec3f" || arg0Ty == "Vec4f") &&
      (e->op == "vecDot" || e->op == "dot" || e->op == "vecLengthSq" || e->op == "length_sq")) {
    mlir::Value va, vb;
    const bool isV3 = (arg0Ty == "Vec3f");
    auto reduceDot4 = [&](mlir::Value prod) -> mlir::Value {
      mlir::Value lo = mlir::arith::AddFOp::create(mb.b, fl.loc(), extractLaneF32(fl, prod, 0), extractLaneF32(fl, prod, 1));
      if (isV3) {
        return mlir::arith::AddFOp::create(mb.b, fl.loc(), lo, extractLaneF32(fl, prod, 2));
      }
      // Exact 0-ULP pairwise reduction `(p0 + p1) + (p2 + p3)` matching `vec-math.zig:302`!
      mlir::Value hi = mlir::arith::AddFOp::create(mb.b, fl.loc(), extractLaneF32(fl, prod, 2), extractLaneF32(fl, prod, 3));
      return mlir::arith::AddFOp::create(mb.b, fl.loc(), lo, hi);
    };
    if ((e->op == "vecDot" || e->op == "dot") && e->args.size() >= 2 &&
        tryEvalUnboxedVec4Expr(fl, e->args[0].get(), va) &&
        tryEvalUnboxedVec4Expr(fl, e->args[1].get(), vb)) {
      mlir::Value prod = mlir::arith::MulFOp::create(mb.b, fl.loc(), va, vb);
      return {mb.cI16(TAG_F32), mb.canonF32(reduceDot4(prod))};
    }
    if ((e->op == "vecLengthSq" || e->op == "length_sq") && e->args.size() >= 1 &&
        tryEvalUnboxedVec4Expr(fl, e->args[0].get(), va)) {
      mlir::Value prod = mlir::arith::MulFOp::create(mb.b, fl.loc(), va, va);
      return {mb.cI16(TAG_F32), mb.canonF32(reduceDot4(prod))};
    }
  }
  if (e->ownerType == "Vec2f" &&
      (e->op == "vec2f" || e->op == "add" || e->op == "sub" || e->op == "mul" ||
       e->op == "scale" || e->op == "dot" || e->op == "length_sq" || e->op == "lerp" ||
       e->op == "clamp")) {
    auto unpack2 = [&](BoxedVal v) -> std::pair<mlir::Value, mlir::Value> {
      auto lo32 = mb.payToI32(v.pay);
      auto hi32 = mb.payToI32(mlir::arith::ShRUIOp::create(mb.b, fl.loc(), v.pay, mb.cI64(32)));
      return {mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, lo32),
              mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, hi32)};
    };
    auto pack2 = [&](mlir::Value x, mlir::Value y) -> BoxedVal {
      auto cx = mb.canonF32(x);
      auto cy = mb.canonF32(y);
      auto hi = mlir::arith::ShLIOp::create(mb.b, fl.loc(), cy, mb.cI64(32));
      return {mb.cI16(TAG_VEC2F), mlir::arith::OrIOp::create(mb.b, fl.loc(), cx, hi)};
    };
    auto cf32 = [&](mlir::Value f) -> mlir::Value {
      auto c64 = mb.canonF32(f);
      return mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, mb.payToI32(c64));
    };
    std::vector<BoxedVal> avs;
    avs.reserve(e->args.size());
    for (const auto &a : e->args) {
      BoxedVal av = fl.lowerExpr(a.get());
      if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      std::string aTy = a ? a->type : "f32";
      if (mayHoldGcPtrTypeAot(aTy)) {
        auto s = fl.rootVal(av, aTy);
        avs.push_back(fl.loadSlot(s));
      } else {
        avs.push_back(av);
      }
    }
    if (e->op == "vec2f" && avs.size() >= 2) {
      auto x = mb.payToF32(avs[0].pay, e->args[0] ? e->args[0]->type : "f32");
      auto y = mb.payToF32(avs[1].pay, e->args[1] ? e->args[1]->type : "f32");
      return pack2(x, y);
    }
    if ((e->op == "add" || e->op == "sub" || e->op == "mul") && avs.size() >= 2) {
      auto [ax, ay] = unpack2(avs[0]);
      auto [bx, by] = unpack2(avs[1]);
      mlir::Value rx = (e->op == "add") ? mlir::arith::AddFOp::create(mb.b, fl.loc(), ax, bx).getResult()
                     : ((e->op == "sub") ? mlir::arith::SubFOp::create(mb.b, fl.loc(), ax, bx).getResult()
                                         : mlir::arith::MulFOp::create(mb.b, fl.loc(), ax, bx).getResult());
      mlir::Value ry = (e->op == "add") ? mlir::arith::AddFOp::create(mb.b, fl.loc(), ay, by).getResult()
                     : ((e->op == "sub") ? mlir::arith::SubFOp::create(mb.b, fl.loc(), ay, by).getResult()
                                         : mlir::arith::MulFOp::create(mb.b, fl.loc(), ay, by).getResult());
      return pack2(rx, ry);
    }
    if (e->op == "scale" && avs.size() >= 2) {
      auto [vx, vy] = unpack2(avs[0]);
      auto s = cf32(mb.payToF32(avs[1].pay, e->args[1] ? e->args[1]->type : "f32"));
      return pack2(mlir::arith::MulFOp::create(mb.b, fl.loc(), vx, s),
                   mlir::arith::MulFOp::create(mb.b, fl.loc(), vy, s));
    }
    if (e->op == "dot" && avs.size() >= 2) {
      auto [ax, ay] = unpack2(avs[0]);
      auto [bx, by] = unpack2(avs[1]);
      auto p0 = cf32(mlir::arith::MulFOp::create(mb.b, fl.loc(), ax, bx));
      auto p1 = cf32(mlir::arith::MulFOp::create(mb.b, fl.loc(), ay, by));
      return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::AddFOp::create(mb.b, fl.loc(), p0, p1))};
    }
    if (e->op == "length_sq" && avs.size() >= 1) {
      auto [vx, vy] = unpack2(avs[0]);
      auto p0 = cf32(mlir::arith::MulFOp::create(mb.b, fl.loc(), vx, vx));
      auto p1 = cf32(mlir::arith::MulFOp::create(mb.b, fl.loc(), vy, vy));
      return {mb.cI16(TAG_F32), mb.canonF32(mlir::arith::AddFOp::create(mb.b, fl.loc(), p0, p1))};
    }
    if (e->op == "lerp" && avs.size() >= 3) {
      auto [ax, ay] = unpack2(avs[0]);
      auto [bx, by] = unpack2(avs[1]);
      auto t = cf32(mb.payToF32(avs[2].pay, e->args[2] ? e->args[2]->type : "f32"));
      auto dx = cf32(mlir::arith::SubFOp::create(mb.b, fl.loc(), bx, ax));
      auto dy = cf32(mlir::arith::SubFOp::create(mb.b, fl.loc(), by, ay));
      auto mx = cf32(mlir::arith::MulFOp::create(mb.b, fl.loc(), dx, t));
      auto my = cf32(mlir::arith::MulFOp::create(mb.b, fl.loc(), dy, t));
      return pack2(mlir::arith::AddFOp::create(mb.b, fl.loc(), ax, mx),
                   mlir::arith::AddFOp::create(mb.b, fl.loc(), ay, my));
    }
    if (e->op == "clamp" && avs.size() >= 3) {
      auto [vx, vy] = unpack2(avs[0]);
      auto [lox, loy] = unpack2(avs[1]);
      auto [hix, hiy] = unpack2(avs[2]);
      auto qnanF = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty,
                                                  mb.cI32(static_cast<int32_t>(0x7fc00000U))).getResult();
      auto clamp1 = [&](mlir::Value x, mlir::Value lo, mlir::Value hi) -> mlir::Value {
        auto nanX = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, x, lo);
        auto nanHi = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::UNO, hi, hi);
        auto anyNan = mlir::arith::OrIOp::create(mb.b, fl.loc(), nanX, nanHi);
        auto ltLo = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::OLT, x, lo);
        auto gtHi = mlir::arith::CmpFOp::create(mb.b, fl.loc(), mlir::arith::CmpFPredicate::OGT, x, hi);
        auto s1 = mlir::arith::SelectOp::create(mb.b, fl.loc(), gtHi, hi, x);
        auto s2 = mlir::arith::SelectOp::create(mb.b, fl.loc(), ltLo, lo, s1);
        return mlir::arith::SelectOp::create(mb.b, fl.loc(), anyNan, qnanF, s2).getResult();
      };
      return pack2(clamp1(vx, lox, hix), clamp1(vy, loy, hiy));
    }
  }
  std::vector<LocalSlot> argSlots;
  argSlots.reserve(e->args.size());
  for (const auto &a : e->args) {
    BoxedVal av = fl.lowerExpr(a.get());
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    argSlots.push_back(fl.rootVal(av, a ? a->type : ""));
  }
  uint32_t argc = static_cast<uint32_t>(argSlots.size());
  mlir::Value argsPtr = mb.cNullPtr();
  if (argc > 0) {
    argsPtr = fl.getOrAllocArgArrayBuf();
    for (uint32_t i = 0; i < argc && i < fl.argBufCapacity; ++i) {
      auto elemPtr = mlir::LLVM::GEPOp::create(
          mb.b, fl.loc(), mb.ptrTy, mb.tsfgValTy, fl.getOrAllocArgArrayBuf(),
          llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
      mb.storeTsfgVal(elemPtr, fl.loadSlot(argSlots[i]));
    }
  }
  mb.callVoid("tsfg_rt_vec_op", {fl.engArg, mb.cI32(opCode), argsPtr, mb.cI32(static_cast<int32_t>(argc)), fl.tmpValBuf});
  fl.emitCheckTrapOnly();
  return mb.loadTsfgVal(fl.tmpValBuf);
}

bool tryLowerVecFieldGet(FnLowerer &fl, const HirExpr *e, BoxedVal recv,
                         llvm::StringRef recvBaseTy, BoxedVal &outVal) {
  auto &mb = fl.mb;
  int32_t kind = vecKindFromType(!e->ownerType.empty() ? llvm::StringRef(e->ownerType) : recvBaseTy);
  if (kind < 0) return false;
  int32_t fidx = e->fieldIndex;
  if (fidx < 0 || fidx > 3) {
    if (e->name == "x" || e->name == "c0") fidx = 0;
    else if (e->name == "y" || e->name == "c1") fidx = 1;
    else if (e->name == "z" || e->name == "c2") fidx = 2;
    else if (e->name == "w" || e->name == "c3") fidx = 3;
    else fidx = 0;
  }
  if (e->receiver && e->receiver->kind == "local") {
    if (const auto *vb = fl.lookupBinding(e->receiver->name)) {
      if (kind == VEC_KIND_VEC2F && (fidx == 0 || fidx == 1)) {
        auto it2 = fl.activeUnboxedVec2.find(vb->bindingId);
        if (it2 != fl.activeUnboxedVec2.end()) {
          outVal = {mb.cI16(TAG_F32), mb.canonF32(extractLaneF32(fl, it2->second, fidx))};
          return true;
        }
      }
      if ((kind == VEC_KIND_VEC3F && fidx >= 0 && fidx <= 2) ||
          ((kind == VEC_KIND_VEC4F || kind == VEC_KIND_QUATF) && fidx >= 0 && fidx <= 3)) {
        auto it4 = fl.activeUnboxedVec4.find(vb->bindingId);
        if (it4 != fl.activeUnboxedVec4.end()) {
          outVal = {mb.cI16(TAG_F32), mb.canonF32(extractLaneF32(fl, it4->second, fidx))};
          return true;
        }
      }
      if (kind == VEC_KIND_MAT4F && fidx >= 0 && fidx <= 3) {
        auto itM = fl.activeUnboxedMat4.find(vb->bindingId);
        if (itM != fl.activeUnboxedMat4.end()) {
          outVal = packV4ToBoxed(fl, itM->second[fidx], "Vec4f");
          return true;
        }
      }
    }
  }
  if (kind == VEC_KIND_VEC2F && (fidx == 0 || fidx == 1)) {
    mlir::Value bits32 = (fidx == 0)
        ? mb.payToI32(recv.pay)
        : mb.payToI32(mlir::arith::ShRUIOp::create(mb.b, fl.loc(), recv.pay, mb.cI64(32)));
    mlir::Value f = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, bits32);
    outVal = {mb.cI16(TAG_F32), mb.canonF32(f)};
    return true;
  }
  mb.storeTsfgVal(fl.tmpValBuf, recv);
  mb.callVoid("tsfg_rt_vec_field_get",
              {fl.engArg, mb.cI32(kind), mb.cI32(fidx), fl.tmpValBuf, fl.tmpValBuf2});
  fl.emitCheckTrapOnly();
  outVal = mb.loadTsfgVal(fl.tmpValBuf2);
  return true;
}

BoxedVal lowerByteOpExpr(FnLowerer &fl, const HirExpr *e) {
  auto &mb = fl.mb;
  if (e->op == "reader_new" || e->op == "writer_new") {
    BoxedVal viewVal = fl.lowerExpr(e->receiver.get());
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    mb.storeTsfgVal(fl.tmpValBuf, viewVal);
    int32_t isWriter = (e->op == "writer_new") ? 1 : 0;
    mb.callVoid("tsfg_rt_byte_view_new", {fl.engArg, fl.tmpValBuf, mb.cI32(isWriter), fl.tmpValBuf2});
    fl.emitCheckTrapOnly();
    BoxedVal bv = mb.loadTsfgVal(fl.tmpValBuf2);
    auto slot = fl.allocLocalSlot(e->type);
    fl.storeSlot(slot, bv);
    fl.byteViewScopes.back().push_back(slot);
    return bv;
  }
  int32_t code = byteOpCodeFromHir(e->op);
  if (code < 0) {
    mb.error = "r01-binary-invalid-op: unknown byte_op '" + e->op + "'";
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  // Scope-level unboxed `ByteReader` / `ByteWriter` over `ScratchSpan<u8>` (`R12-5`):
  // promotes cursor `offset` to an SSA register and emits direct unaligned loads/stores + `bswap`!
  if (code != 39 && !fl.activeByteCursorPtrs.empty() && e->receiver && e->receiver->kind == "local") {
    if (const auto *vb = fl.lookupBinding(e->receiver->name); vb && vb->bindingId != kInvalidBindingId) {
      auto bcIt = fl.activeByteCursorPtrs.find(vb->bindingId);
      if (bcIt != fl.activeByteCursorPtrs.end()) {
        const auto bc = bcIt->second;
        BoxedVal argVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
        if (byteOpTakesArg(code) && !e->args.empty()) {
          argVal = fl.lowerExpr(e->args[0].get());
          if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        fl.setCurrentDebugLoc(e->span);
        mlir::Value curOff32 = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), mb.i32Ty, bc.offAlloca);
        mlir::Value curOff64 = mlir::arith::ExtUIOp::create(mb.b, fl.loc(), mb.i64Ty, curOff32);
        mlir::Value totalLen64 = mlir::arith::ExtUIOp::create(mb.b, fl.loc(), mb.i64Ty, bc.len32);
        if (code == 0) { // OFFSET
          return {mb.cI16(TAG_U32), curOff64};
        }
        if (code == 1) { // REMAINING
          auto okRem = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ule, curOff32, bc.len32);
          auto rem32 = mlir::arith::SelectOp::create(mb.b, fl.loc(), okRem,
                                                     mlir::arith::SubIOp::create(mb.b, fl.loc(), bc.len32, curOff32),
                                                     mb.cI32(0));
          return {mb.cI16(TAG_U32), mb.i32ToPay(rem32)};
        }
        if (code == 40) { // RESET
          mlir::LLVM::StoreOp::create(mb.b, fl.loc(), mb.cI32(0), bc.offAlloca);
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        if (code == 2) { // SEEK
          mlir::Value tgt32 = emitValidateScratchU32(fl, argVal, RT_TRAP_BOUNDS,
                                                     (!e->args.empty() && e->args[0]) ? e->args[0]->type : "");
          if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
          auto inB = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ule, tgt32, bc.len32);
          auto *okB = fl.createBlock();
          auto *trapB = fl.createBlock();
          mlir::cf::CondBranchOp::create(mb.b, fl.loc(), inB, okB, trapB);
          mb.b.setInsertionPointToStart(trapB);
          fl.emitSetTrap(RT_TRAP_BOUNDS);
          mb.b.setInsertionPointToStart(okB);
          mlir::LLVM::StoreOp::create(mb.b, fl.loc(), tgt32, bc.offAlloca);
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
        if (code >= 3 && code <= 20) {
          struct RdSpec { uint32_t w; uint16_t tag; bool be; bool sSub32; bool f32; bool f64; };
          static const RdSpec kRd[18] = {
              {1, TAG_U32, false, false, false, false}, // 3: READ_U8
              {1, TAG_I32, false, true,  false, false}, // 4: READ_I8
              {2, TAG_U32, false, false, false, false}, // 5: READ_U16_LE
              {2, TAG_U32, true,  false, false, false}, // 6: READ_U16_BE
              {2, TAG_I32, false, true,  false, false}, // 7: READ_I16_LE
              {2, TAG_I32, true,  true,  false, false}, // 8: READ_I16_BE
              {4, TAG_I32, false, false, false, false}, // 9: READ_I32_LE
              {4, TAG_I32, true,  false, false, false}, // 10: READ_I32_BE
              {4, TAG_U32, false, false, false, false}, // 11: READ_U32_LE
              {4, TAG_U32, true,  false, false, false}, // 12: READ_U32_BE
              {8, TAG_I64, false, false, false, false}, // 13: READ_I64_LE
              {8, TAG_I64, true,  false, false, false}, // 14: READ_I64_BE
              {8, TAG_U64, false, false, false, false}, // 15: READ_U64_LE
              {8, TAG_U64, true,  false, false, false}, // 16: READ_U64_BE
              {4, TAG_F32, false, false, true,  false}, // 17: READ_F32_LE
              {4, TAG_F32, true,  false, true,  false}, // 18: READ_F32_BE
              {8, TAG_F64, false, false, false, true }, // 19: READ_F64_LE
              {8, TAG_F64, true,  false, false, true }, // 20: READ_F64_BE
          };
          const auto sp = kRd[code - 3];
          mlir::Value end64 = mlir::arith::AddIOp::create(mb.b, fl.loc(), curOff64, mb.cI64(sp.w));
          auto inB = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ule, end64, totalLen64);
          auto *okB = fl.createBlock();
          auto *trapB = fl.createBlock();
          mlir::cf::CondBranchOp::create(mb.b, fl.loc(), inB, okB, trapB);
          mb.b.setInsertionPointToStart(trapB);
          fl.emitSetTrap(RT_TRAP_BOUNDS);
          mb.b.setInsertionPointToStart(okB);
          mlir::Type memTy = (sp.w == 1) ? mb.i8Ty : ((sp.w == 2) ? mb.i16Ty : ((sp.w == 4) ? mb.i32Ty : mb.i64Ty));
          auto addr = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i8Ty, bc.dataPtr,
                                                llvm::ArrayRef<mlir::LLVM::GEPArg>{curOff64});
          mlir::Value val = mlir::LLVM::LoadOp::create(mb.b, fl.loc(), memTy, addr, /*alignment=*/1);
          mlir::LLVM::StoreOp::create(mb.b, fl.loc(), mb.payToI32(end64), bc.offAlloca);
          if (sp.be) {
            if (sp.w == 2) val = mb.callRet("llvm.bswap.i16", mb.i16Ty, {val});
            else if (sp.w == 4) val = mb.callRet("llvm.bswap.i32", mb.i32Ty, {val});
            else if (sp.w == 8) val = mb.callRet("llvm.bswap.i64", mb.i64Ty, {val});
          }
          mlir::Value hi;
          if (sp.f32) {
            auto fv = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f32Ty, val);
            hi = mb.canonF32(fv);
          } else if (sp.f64) {
            auto dv = mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f64Ty, val);
            hi = mb.canonF64(dv);
          } else if (sp.sSub32) {
            hi = mb.i32ToPay(mlir::arith::ExtSIOp::create(mb.b, fl.loc(), mb.i32Ty, val));
          } else if (sp.w == 8) {
            hi = val;
          } else {
            hi = mlir::arith::ExtUIOp::create(mb.b, fl.loc(), mb.i64Ty, val);
          }
          return {mb.cI16(sp.tag), hi};
        }
        if (code >= 21 && code <= 38 && bc.isWriter) {
          struct WrSpec { uint32_t w; bool be; int mode; };
          static const WrSpec kWr[18] = {
              {1, false, 0}, {1, false, 0}, // 21, 22: U8, I8
              {2, false, 0}, {2, true,  0}, // 23, 24: U16_LE, U16_BE
              {2, false, 0}, {2, true,  0}, // 25, 26: I16_LE, I16_BE
              {4, false, 0}, {4, true,  0}, // 27, 28: I32_LE, I32_BE
              {4, false, 0}, {4, true,  0}, // 29, 30: U32_LE, U32_BE
              {8, false, 1}, {8, true,  1}, // 31, 32: I64_LE, I64_BE
              {8, false, 1}, {8, true,  1}, // 33, 34: U64_LE, U64_BE
              {4, false, 2}, {4, true,  2}, // 35, 36: F32_LE, F32_BE
              {8, false, 3}, {8, true,  3}, // 37, 38: F64_LE, F64_BE
          };
          const auto sp = kWr[code - 21];
          mlir::Value end64 = mlir::arith::AddIOp::create(mb.b, fl.loc(), curOff64, mb.cI64(sp.w));
          auto inB = mlir::arith::CmpIOp::create(mb.b, fl.loc(), mlir::arith::CmpIPredicate::ule, end64, totalLen64);
          auto *okB = fl.createBlock();
          auto *trapB = fl.createBlock();
          mlir::cf::CondBranchOp::create(mb.b, fl.loc(), inB, okB, trapB);
          mb.b.setInsertionPointToStart(trapB);
          fl.emitSetTrap(RT_TRAP_BOUNDS);
          mb.b.setInsertionPointToStart(okB);
          mlir::Type memTy = (sp.w == 1) ? mb.i8Ty : ((sp.w == 2) ? mb.i16Ty : ((sp.w == 4) ? mb.i32Ty : mb.i64Ty));
          std::string aTy = (!e->args.empty() && e->args[0]) ? stripNullish(e->args[0]->type) : "";
          mlir::Value val;
          if (sp.mode == 0) {
            val = (sp.w == 4) ? mb.payToI32(argVal.pay) : mlir::arith::TruncIOp::create(mb.b, fl.loc(), memTy, argVal.pay).getResult();
          } else if (sp.mode == 1) {
            if (aTy == "i32" || aTy == "i16" || aTy == "i8") {
              val = mlir::arith::ExtSIOp::create(mb.b, fl.loc(), mb.i64Ty, mb.payToI32(argVal.pay));
            } else if (aTy == "u32" || aTy == "u16" || aTy == "u8") {
              val = mb.i32ToPay(mb.payToI32(argVal.pay));
            } else {
              val = argVal.pay;
            }
          } else if (sp.mode == 2) {
            mlir::Value fv = boxedScalarToF32(fl, argVal, aTy);
            val = mb.payToI32(mb.canonF32(fv));
          } else {
            mlir::Value dv = (aTy == "f64" || aTy == "number")
                ? mlir::arith::BitcastOp::create(mb.b, fl.loc(), mb.f64Ty, argVal.pay).getResult()
                : boxedScalarToF64(fl, argVal);
            val = mb.canonF64(dv);
          }
          if (sp.be) {
            if (sp.w == 2) val = mb.callRet("llvm.bswap.i16", mb.i16Ty, {val});
            else if (sp.w == 4) val = mb.callRet("llvm.bswap.i32", mb.i32Ty, {val});
            else if (sp.w == 8) val = mb.callRet("llvm.bswap.i64", mb.i64Ty, {val});
          }
          auto addr = mlir::LLVM::GEPOp::create(mb.b, fl.loc(), mb.ptrTy, mb.i8Ty, bc.dataPtr,
                                                llvm::ArrayRef<mlir::LLVM::GEPArg>{curOff64});
          mlir::LLVM::StoreOp::create(mb.b, fl.loc(), val, addr, /*alignment=*/1);
          mlir::LLVM::StoreOp::create(mb.b, fl.loc(), mb.payToI32(end64), bc.offAlloca);
          return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        }
      }
    }
  }
  BoxedVal recvVal = fl.lowerExpr(e->receiver.get());
  if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};

  // Note: `ByteReader` and `ByteWriter` payloads are 64-bit integer handles (`gen<<32 | idx`),
  // never GC pointers, so `recvVal` does not need GC rooting while evaluating `arg`!
  BoxedVal argVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
  if (byteOpTakesArg(code) && !e->args.empty()) {
    argVal = fl.lowerExpr(e->args[0].get());
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }

  // Linux x64 fast inline path for all fixed-width byte_ops (`code != 39`, i.e., non-WRITE_UTF8):
  // passes `(cTag, cPay, aTag, aPay)` in registers and folds `switch(code)` at compile time!
  if (mb.useLinuxX64FastIntrinsics() && code != 39) {
    auto pair = mb.callRet("__tsfg_rt_byte_op_fast", mb.sysvPairTy,
                           {fl.engArg, mb.cI32(code), recvVal.tag, recvVal.pay, argVal.tag, argVal.pay});
    fl.emitCheckTrapOnly();
    if (!byteOpHasReturnVal(code)) {
      return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    }
    return mb.unpackSysvTsfgVal(pair);
  }

  mb.storeTsfgVal(fl.tmpValBuf, recvVal);
  mb.storeTsfgVal(fl.tmpValBuf2, argVal);
  mb.callVoid("tsfg_rt_byte_op",
              {fl.engArg, mb.cI32(code), fl.tmpValBuf, fl.tmpValBuf2, fl.getOrAllocArgArrayBuf()});
  fl.emitCheckTrapOnly();
  if (!byteOpHasReturnVal(code)) {
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  return mb.loadTsfgVal(fl.getOrAllocArgArrayBuf());
}

mlir::Value lowerScratchSpanLen(FnLowerer &fl, BoxedVal recv) {
  auto &mb = fl.mb;
  auto len32 = mb.callRet("tsfg_rt_scratch_span_len_h", mb.i32Ty, {fl.engArg, recv.pay});
  fl.emitCheckTrapOnly();
  return len32;
}

BoxedVal lowerScratchSpanGet(FnLowerer &fl, BoxedVal recv, BoxedVal idx,
                             llvm::StringRef recvTy, llvm::StringRef idxTy) {
  auto &mb = fl.mb;
  auto idx32 = emitValidateScratchU32(fl, idx, RT_TRAP_BOUNDS, idxTy);
  int32_t ek = resolveScratchSpanElemKindAot(recvTy);
  if (mb.useLinuxX64FastIntrinsics() && ek >= 0) {
    auto pay64 = mb.callRet("__tsfg_rt_scratch_get_typed", mb.i64Ty,
                            {fl.engArg, recv.pay, idx32, mb.cI32(ek)});
    fl.emitCheckTrapOnly();
    return {mb.cI16(tagForScratchElemKindAot(ek)), pay64};
  }
  mb.callVoid("tsfg_rt_scratch_span_get_h", {fl.engArg, recv.pay, idx32, fl.tmpValBuf});
  fl.emitCheckTrapOnly();
  return mb.loadTsfgVal(fl.tmpValBuf);
}

void lowerScratchSpanSet(FnLowerer &fl, BoxedVal recv, BoxedVal idx, BoxedVal val,
                         llvm::StringRef recvTy, llvm::StringRef idxTy) {
  auto &mb = fl.mb;
  auto idx32 = emitValidateScratchU32(fl, idx, RT_TRAP_BOUNDS, idxTy);
  int32_t ek = resolveScratchSpanElemKindAot(recvTy);
  if (mb.useLinuxX64FastIntrinsics() && ek >= 0) {
    mb.callVoid("__tsfg_rt_scratch_set_typed",
                {fl.engArg, recv.pay, idx32, mb.cI32(ek), val.tag, val.pay});
    fl.emitCheckTrapOnly();
    return;
  }
  mb.storeTsfgVal(fl.tmpValBuf, val);
  mb.callVoid("tsfg_rt_scratch_span_set_h", {fl.engArg, recv.pay, idx32, fl.tmpValBuf});
  fl.emitCheckTrapOnly();
}

BoxedVal lowerScratchElemSet(FnLowerer &fl, const HirExpr *e) {
  auto &mb = fl.mb;
  const HirExpr *idxExpr = !e->args.empty() ? e->args[0].get() : e->left.get();
  const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
  std::string recvTy = e->receiver ? e->receiver->type : "";
  std::string idxTy = idxExpr ? idxExpr->type : "";

  int64_t constOff = 0;
  if (const auto *elided = fl.findElidedViewAccess(e->receiver.get(), idxExpr, constOff)) {
    mlir::Value idx32 = (constOff < 0)
                            ? mb.payToI32(fl.lowerExpr(idxExpr).pay)
                            : fl.emitElidedIndexI32(*elided, constOff);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
      BoxedVal oldV = fl.emitElidedSpanGet(*elided, idx32, e->type);
      auto resSlot = fl.allocLocalSlot(e->type);
      fl.storeSlot(resSlot, oldV);
      auto needRhs = fl.logicalAssignNeedsRhsI1(e->op, oldV);
      auto *rhsB = fl.createBlock();
      auto *doneB = fl.createBlock();
      mlir::cf::CondBranchOp::create(mb.b, fl.loc(), needRhs, rhsB, doneB);
      mb.b.setInsertionPointToStart(rhsB);
      BoxedVal rhs = fl.lowerExpr(rhsNode);
      if (!fl.isTerminated()) {
        fl.storeSlot(resSlot, rhs);
        fl.emitElidedSpanSet(*elided, idx32, rhs, e->type);
        mlir::cf::BranchOp::create(mb.b, fl.loc(), doneB);
      }
      mb.b.setInsertionPointToStart(doneB);
      return fl.loadSlot(resSlot);
    }
    BoxedVal rv;
    if (!e->op.empty() && e->op != "=") {
      std::string binOp = e->op.substr(0, e->op.size() - 1);
      BoxedVal oldV = fl.emitElidedSpanGet(*elided, idx32, e->type);
      BoxedVal rhs = fl.lowerExpr(rhsNode);
      if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      rv = fl.emitBinary(binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, oldV, rhs);
    } else {
      rv = fl.lowerExpr(rhsNode);
    }
    if (!fl.isTerminated()) {
      fl.emitElidedSpanSet(*elided, idx32, rv, e->type);
    }
    return rv;
  }

  if (!fl.activeScratchSpanPtrs.empty() && e->op != "||=" && e->op != "&&=" && e->op != "??" "=") {
    if (const auto *csPtr = findCachedScratchSpanForRecv(fl, e->receiver.get())) {
      const auto cs = *csPtr;
      BoxedVal idx = fl.lowerExpr(idxExpr);
      if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      mlir::Value idx32 = emitValidateScratchU32(fl, idx, RT_TRAP_BOUNDS, idxTy);
      if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
      BoxedVal rv;
      if (!e->op.empty() && e->op != "=") {
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        BoxedVal oldV = emitCachedScratchLoad(fl, cs, idx32, e->type, stripNullish(recvTy), idx, idxTy);
        if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        BoxedVal rhs = fl.lowerExpr(rhsNode);
        if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
        rv = fl.emitBinary(binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, oldV, rhs);
      } else {
        rv = fl.lowerExpr(rhsNode);
      }
      if (!fl.isTerminated()) emitCachedScratchStore(fl, cs, idx32, rv);
      return rv;
    }
  }
  BoxedVal recv = fl.lowerExpr(e->receiver.get());
  if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  auto recvSlot = fl.rootVal(recv, recvTy);
  BoxedVal idx = fl.lowerExpr(idxExpr);
  if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  auto idxSlot = fl.rootVal(idx, !idxTy.empty() ? idxTy : "i32");

  if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
    BoxedVal oldV = lowerScratchSpanGet(fl, fl.loadSlot(recvSlot), fl.loadSlot(idxSlot), recvTy, idxTy);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto resSlot = fl.allocLocalSlot(e->type);
    fl.storeSlot(resSlot, oldV);
    auto needRhs = fl.logicalAssignNeedsRhsI1(e->op, oldV);
    auto *rhsB = fl.createBlock();
    auto *doneB = fl.createBlock();
    mlir::cf::CondBranchOp::create(mb.b, fl.loc(), needRhs, rhsB, doneB);
    mb.b.setInsertionPointToStart(rhsB);
    BoxedVal rhs = fl.lowerExpr(rhsNode);
    if (!fl.isTerminated()) {
      fl.storeSlot(resSlot, rhs);
      lowerScratchSpanSet(fl, fl.loadSlot(recvSlot), fl.loadSlot(idxSlot), rhs, recvTy, idxTy);
      if (!fl.isTerminated()) mlir::cf::BranchOp::create(mb.b, fl.loc(), doneB);
    }
    mb.b.setInsertionPointToStart(doneB);
    return fl.loadSlot(resSlot);
  }

  BoxedVal rv;
  if (!e->op.empty() && e->op != "=") {
    std::string binOp = e->op.substr(0, e->op.size() - 1);
    BoxedVal oldV = lowerScratchSpanGet(fl, fl.loadSlot(recvSlot), fl.loadSlot(idxSlot), recvTy, idxTy);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto oldSlot = fl.rootVal(oldV, e->type);
    BoxedVal rhs = fl.lowerExpr(rhsNode);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    rv = fl.emitBinary(binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, fl.loadSlot(oldSlot), rhs);
  } else {
    rv = fl.lowerExpr(rhsNode);
  }
  if (!fl.isTerminated()) {
    lowerScratchSpanSet(fl, fl.loadSlot(recvSlot), fl.loadSlot(idxSlot), rv, recvTy, idxTy);
  }
  return rv;
}

} // namespace tsfg::unified::aot
