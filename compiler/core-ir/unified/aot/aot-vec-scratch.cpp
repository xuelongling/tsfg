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
  if (st == "u32" || st == "u16" || st == "u8") {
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

BoxedVal lowerVecOpExpr(FnLowerer &fl, const HirExpr *e) {
  auto &mb = fl.mb;
  int32_t opCode = vecOpCodeFromHir(e->op, e->ownerType);
  if (opCode < 0) {
    mb.error = "r01-vec-invalid-op: unknown vec_op '" + e->op + "' for '" + e->ownerType + "'";
    return {mb.cI16(TAG_UNDEF), mb.cI64(0)};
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
