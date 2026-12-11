// SPDX-License-Identifier: MIT
// AOT MLIR/LLVM lowering for E1 (`scratch_scope`, `scratch_op`, `ScratchSpan<T>`)
// and E2 (`vec_op`, Vec field reads, `byte_op`). Uses pointer/scalar C-ABI helpers
// so Windows x64 MSVC and Linux x86-64 SysV share identical codegen with zero GenGc allocations.
#include "aot-vec-scratch.h"
#include "../verify-scratch-vec.h"

namespace tsfg::unified::aot {

namespace {

BoxedVal emitTakeExcVal(FnLowerer &fl) {
  auto &mb = fl.mb;
  if (mb.isWin64) {
    mb.callVoid("tsfg_rt_take_exc", {fl.tmpValBuf, fl.engArg});
    return mb.loadTsfgVal(fl.tmpValBuf);
  }
  return mb.unpackSysvTsfgVal(mb.callRet("tsfg_rt_take_exc", mb.sysvPairTy, {fl.engArg}));
}

void emitRestoreExcVal(FnLowerer &fl, BoxedVal v) {
  auto &mb = fl.mb;
  if (mb.isWin64) {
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
  fl.emitCheckTrapOrExc();
}

void lowerScratchScopeStmt(FnLowerer &fl, const HirStmt &s) {
  auto &mb = fl.mb;
  auto mark64 = mb.callRet("tsfg_rt_scratch_mark_gen", mb.i64Ty, {fl.engArg});
  fl.emitCheckTrapOrExc();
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

static mlir::Value emitValidateScratchU32(FnLowerer &fl, BoxedVal v, int32_t trapCode) {
  auto &mb = fl.mb;
  // Exact VM parity (dispatch-scratch-vec.zig + TypedVal.asI64):
  // - TAG_U32: always in [0, 0xFFFF_FFFF]
  // - TAG_I64 / TAG_U64: trap iff ugt(pay, 0xFFFF_FFFF) (catches both negative i64 and >= 2^32)
  // - TAG_I32 (and other tags): trap iff slt(trunc32(pay), 0)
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
    BoxedVal lenVal = fl.lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto len32 = emitValidateScratchU32(fl, lenVal, RT_TRAP_OOM);

    auto handle = mb.callRet("tsfg_rt_scratch_alloc_span_h", mb.i64Ty,
                             {fl.engArg, mb.cI32(elemKind), len32, mb.cI32(1)});
    fl.emitCheckTrapOrExc();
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
    fl.emitCheckTrapOrExc();
    return {mb.cI16(TAG_SCRATCH_SPAN), handle};
  }
  if (e->op == "with_scratch_expr") {
    auto mark64 = mb.callRet("tsfg_rt_scratch_mark_gen", mb.i64Ty, {fl.engArg});
    fl.emitCheckTrapOrExc();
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
    fl.emitCheckTrapOrExc();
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
  if (int32_t wCode = scratchWriteOpCodeFromHir(e->op); wCode >= 0) {
    BoxedVal spanVal = fl.lowerExpr(e->receiver.get());
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto spanSlot = fl.rootVal(spanVal, e->receiver ? e->receiver->type : "ScratchSpan<u8>");

    BoxedVal offVal = fl.lowerExpr(!e->args.empty() ? e->args[0].get() : nullptr);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto offSlot = fl.rootVal(offVal, (!e->args.empty() && e->args[0]) ? e->args[0]->type : "u32");

    BoxedVal valVal = fl.lowerExpr(e->args.size() >= 2 ? e->args[1].get() : nullptr);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto valSlot = fl.rootVal(valVal, (e->args.size() >= 2 && e->args[1]) ? e->args[1]->type : "");

    auto off32 = emitValidateScratchU32(fl, fl.loadSlot(offSlot), RT_TRAP_BOUNDS);
    mb.storeTsfgVal(fl.tmpValBuf, fl.loadSlot(valSlot));
    auto res32 = mb.callRet("tsfg_rt_scratch_write_op", mb.i32Ty,
                            {fl.engArg, mb.cI32(wCode), fl.loadSlot(spanSlot).pay, off32, fl.tmpValBuf});
    fl.emitCheckTrapOrExc();
    return {mb.cI16(TAG_U32), mb.i32ToPay(res32)};
  }

  mb.error = "[unified-mlir-unsupported-expr] unknown scratch_op '" + e->op + "'";
  return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
}

BoxedVal lowerVecOpExpr(FnLowerer &fl, const HirExpr *e) {
  auto &mb = fl.mb;
  int32_t opCode = vecOpCodeFromHir(e->op, e->ownerType);
  if (opCode < 0) {
    mb.error = "r01-vec-invalid-op: unknown vec_op '" + e->op + "' for '" + e->ownerType + "'";
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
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
    argsPtr = fl.argArrayBuf;
    for (uint32_t i = 0; i < argc && i < fl.argBufCapacity; ++i) {
      auto elemPtr = mlir::LLVM::GEPOp::create(
          mb.b, fl.loc(), mb.ptrTy, mb.tsfgValTy, fl.argArrayBuf,
          llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
      mb.storeTsfgVal(elemPtr, fl.loadSlot(argSlots[i]));
    }
  }
  mb.callVoid("tsfg_rt_vec_op", {fl.engArg, mb.cI32(opCode), argsPtr, mb.cI32(static_cast<int32_t>(argc)), fl.tmpValBuf});
  fl.emitCheckTrapOrExc();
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
  mb.storeTsfgVal(fl.tmpValBuf, recv);
  mb.callVoid("tsfg_rt_vec_field_get",
              {fl.engArg, mb.cI32(kind), mb.cI32(fidx), fl.tmpValBuf, fl.tmpValBuf2});
  fl.emitCheckTrapOrExc();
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
    fl.emitCheckTrapOrExc();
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
  BoxedVal recvVal = fl.lowerExpr(e->receiver.get());
  if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  auto recvSlot = fl.rootVal(recvVal, e->receiver ? e->receiver->type : "");

  BoxedVal argVal{mb.cI16(TAG_UNDEF), mb.cI64(0)};
  if (byteOpTakesArg(code) && !e->args.empty()) {
    argVal = fl.lowerExpr(e->args[0].get());
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  mb.storeTsfgVal(fl.tmpValBuf, fl.loadSlot(recvSlot));
  mb.storeTsfgVal(fl.tmpValBuf2, argVal);
  mb.callVoid("tsfg_rt_byte_op",
              {fl.engArg, mb.cI32(code), fl.tmpValBuf, fl.tmpValBuf2, fl.argArrayBuf});
  fl.emitCheckTrapOrExc();
  if (!byteOpHasReturnVal(code)) {
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  }
  return mb.loadTsfgVal(fl.argArrayBuf);
}

mlir::Value lowerScratchSpanLen(FnLowerer &fl, BoxedVal recv) {
  auto &mb = fl.mb;
  auto len32 = mb.callRet("tsfg_rt_scratch_span_len_h", mb.i32Ty, {fl.engArg, recv.pay});
  fl.emitCheckTrapOrExc();
  return len32;
}

BoxedVal lowerScratchSpanGet(FnLowerer &fl, BoxedVal recv, BoxedVal idx) {
  auto &mb = fl.mb;
  auto idx32 = emitValidateScratchU32(fl, idx, RT_TRAP_BOUNDS);
  mb.callVoid("tsfg_rt_scratch_span_get_h", {fl.engArg, recv.pay, idx32, fl.tmpValBuf});
  fl.emitCheckTrapOrExc();
  return mb.loadTsfgVal(fl.tmpValBuf);
}

void lowerScratchSpanSet(FnLowerer &fl, BoxedVal recv, BoxedVal idx, BoxedVal val) {
  auto &mb = fl.mb;
  auto idx32 = emitValidateScratchU32(fl, idx, RT_TRAP_BOUNDS);
  mb.storeTsfgVal(fl.tmpValBuf, val);
  mb.callVoid("tsfg_rt_scratch_span_set_h", {fl.engArg, recv.pay, idx32, fl.tmpValBuf});
  fl.emitCheckTrapOrExc();
}

BoxedVal lowerScratchElemSet(FnLowerer &fl, const HirExpr *e) {
  auto &mb = fl.mb;
  const HirExpr *idxExpr = !e->args.empty() ? e->args[0].get() : e->left.get();
  const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
  BoxedVal recv = fl.lowerExpr(e->receiver.get());
  if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  auto recvSlot = fl.rootVal(recv, e->receiver ? e->receiver->type : "");
  BoxedVal idx = fl.lowerExpr(idxExpr);
  if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
  auto idxSlot = fl.rootVal(idx, idxExpr ? idxExpr->type : "i32");

  if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
    BoxedVal oldV = lowerScratchSpanGet(fl, fl.loadSlot(recvSlot), fl.loadSlot(idxSlot));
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
      lowerScratchSpanSet(fl, fl.loadSlot(recvSlot), fl.loadSlot(idxSlot), rhs);
      if (!fl.isTerminated()) mlir::cf::BranchOp::create(mb.b, fl.loc(), doneB);
    }
    mb.b.setInsertionPointToStart(doneB);
    return fl.loadSlot(resSlot);
  }

  BoxedVal rv;
  if (!e->op.empty() && e->op != "=") {
    std::string binOp = e->op.substr(0, e->op.size() - 1);
    BoxedVal oldV = lowerScratchSpanGet(fl, fl.loadSlot(recvSlot), fl.loadSlot(idxSlot));
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    auto oldSlot = fl.rootVal(oldV, e->type);
    BoxedVal rhs = fl.lowerExpr(rhsNode);
    if (fl.isTerminated()) return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
    rv = fl.emitBinary(binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, fl.loadSlot(oldSlot), rhs);
  } else {
    rv = fl.lowerExpr(rhsNode);
  }
  if (!fl.isTerminated()) {
    lowerScratchSpanSet(fl, fl.loadSlot(recvSlot), fl.loadSlot(idxSlot), rv);
  }
  return rv;
}

} // namespace tsfg::unified::aot
