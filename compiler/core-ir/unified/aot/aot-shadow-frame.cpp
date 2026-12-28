// SPDX-License-Identifier: MIT
#include "aot-module-ctx.h"
#include "aot-vec-scratch.h"

namespace tsfg::unified::aot {

FnLowerer::FnLowerer(MlirModuleBuilder &m, const HirFunction &f, uint32_t idx)
    : mb(m), fn(f), fnIdx(idx) {
  scopes.emplace_back();
  bindingScopes.emplace_back();
  spanScopes.emplace_back();
  byteViewScopes.emplace_back();
  smallVecScopes.emplace_back();
}

const FnLowerer::SmallVecLocal *FnLowerer::lookupSmallVec(const std::string &name) const {
  for (auto it = smallVecScopes.rbegin(); it != smallVecScopes.rend(); ++it) {
    auto f = it->find(name);
    if (f != it->end()) return &f->second;
  }
  return nullptr;
}

uint32_t FnLowerer::maxCallArgCountExpr(const HirExpr *e) const {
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
  } else if (e->kind == "vec_op") {
    m = std::max<uint32_t>(m, static_cast<uint32_t>(e->args.size()));
  } else if (e->kind == "byte_op") {
    m = std::max<uint32_t>(m, 1u);
  } else if (e->kind == "scratch_op" && e->op == "with_scratch_call") {
    m = std::max<uint32_t>(m, 1u);
  } else if (e->kind == "arr_op") {
    m = std::max<uint32_t>(m, 4u);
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

uint32_t FnLowerer::maxCallArgCountStmt(const HirStmt &s) const {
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

uint32_t FnLowerer::maxCallArgCountStmts(const std::vector<HirStmt> &stmts) const {
  uint32_t m = 0;
  for (const auto &s : stmts) m = std::max(m, maxCallArgCountStmt(s));
  return m;
}

uint32_t FnLowerer::countVarsInStmt(const HirStmt &s) const {
  uint32_t c = 0;
  if (s.kind == "var" && mayHoldGcPtrTypeAot(s.type)) {
    c++;
    if (!s.mutableVar && !s.captured && s.envSlot < 0 && s.expr && s.expr->kind == "array_lit" &&
        s.expr->args.size() <= 8) {
      c += 17;
    }
  }
  if (s.hasCatch && !s.catchVar.empty()) c++;
  if (s.kind == "try" && !s.finallyBody.empty()) c += 2 + 2 * countVarsInStmts(s.finallyBody);
  if (s.freshEnv) c += 2;
  if (s.kind == "for_of" || s.kind == "ecs_for_query" || s.kind == "scratch_scope") c += 4;
  if (s.init) c += countVarsInStmt(*s.init);
  c += countVarsInStmts(s.thenStmts);
  c += countVarsInStmts(s.elseStmts);
  c += countVarsInStmts(s.body);
  for (const auto &cs : s.cases) c += countVarsInStmts(cs.body);
  c += countVarsInStmts(s.catchBody);
  c += countVarsInStmts(s.finallyBody);
  return c;
}

static bool exprDirectlyEscapesLocalName(const HirExpr *e, const std::string &name) {
  if (!e) return false;
  if ((e->kind == "call" || e->kind == "new" || e->kind == "method_call" ||
       e->kind == "array_lit" || e->kind == "tuple_lit") ) {
    for (const auto &a : e->args) {
      if (a && a->kind == "local" && a->name == name) return true;
    }
  }
  if (e->kind == "local" && e->name == name) return false;
  return exprDirectlyEscapesLocalName(e->left.get(), name) ||
         exprDirectlyEscapesLocalName(e->right.get(), name) ||
         exprDirectlyEscapesLocalName(e->cond.get(), name) ||
         exprDirectlyEscapesLocalName(e->thenExpr.get(), name) ||
         exprDirectlyEscapesLocalName(e->elseExpr.get(), name) ||
         exprDirectlyEscapesLocalName(e->receiver.get(), name);
}

uint32_t FnLowerer::countVarsInStmts(const std::vector<HirStmt> &stmts) const {
  uint32_t c = 0;
  for (size_t i = 0; i < stmts.size(); ++i) {
    const auto &s = stmts[i];
    c += countVarsInStmt(s);
    if (s.kind == "var" && mayHoldGcPtrTypeAot(s.type) && !s.mutableVar && !s.captured &&
        s.envSlot < 0 && s.expr && s.expr->kind == "array_lit" && s.expr->args.size() <= 8) {
      bool esc = false;
      for (size_t j = i + 1; !esc && j < stmts.size(); ++j) {
        const auto &sj = stmts[j];
        if (sj.kind == "return" && sj.expr &&
            ((sj.expr->kind == "local" && sj.expr->name == s.name) ||
             exprDirectlyEscapesLocalName(sj.expr.get(), s.name))) {
          esc = true;
        } else if (sj.expr && exprDirectlyEscapesLocalName(sj.expr.get(), s.name)) {
          esc = true;
        }
      }
      // 17 = 1 (`array_lit` base expr slot) + 2 * 8 (max 8 unboxed literal element temp slots);
      // live `var` binding slots are allocated separately via `getOrAllocVarSlot`.
      if (esc && c >= 17) c -= 17;
    }
  }
  return c;
}

uint32_t FnLowerer::countExprsInExpr(const HirExpr *e) const {
  if (!e) return 0;
  uint32_t c = 1;
  if (e->kind == "arr_op") c += 28;
  else if (e->kind == "str_op") c += 16;
  else if (e->kind == "map_op" || e->kind == "set_op") c += 10;
  else if (e->kind == "scratch_op" || e->kind == "vec_op" || e->kind == "byte_op") c += 8;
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

uint32_t FnLowerer::countExprsInStmt(const HirStmt &s) const {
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

uint32_t FnLowerer::countExprsInStmts(const std::vector<HirStmt> &stmts) const {
  uint32_t c = 0;
  for (const auto &s : stmts) c += countExprsInStmt(s);
  return c;
}

mlir::Value FnLowerer::getOrAllocArgArrayBuf() {
  if (argArrayBuf) return argArrayBuf;
  const uint32_t cap = std::max<uint32_t>(1u, argBufCapacity);
  if (noGcFastFrameActive || !frameMemPtr || nextFrameSlot + cap > frameSlotCount) {
    mlir::OpBuilder::InsertionGuard g(mb.b);
    mb.b.setInsertionPointToStart(entryBlk);
    argArrayBuf = mlir::LLVM::AllocaOp::create(mb.b, mb.loc, mb.ptrTy, mb.tsfgValTy, mb.cI32(cap), 16);
    return argArrayBuf;
  }
  argArrayBuf = makeFrameSlotAt(nextFrameSlot, "").valPtr;
  nextFrameSlot += cap;
  return argArrayBuf;
}

mlir::Value FnLowerer::getOrAllocCallEnvScratch() {
  if (callEnvScratch) return callEnvScratch;
  if (noGcFastFrameActive || !frameMemPtr || nextFrameSlot >= frameSlotCount) {
    return nullptr;
  }
  callEnvScratch = makeFrameSlotAt(nextFrameSlot++, "").valPtr;
  return callEnvScratch;
}

bool FnLowerer::exprCannotTriggerGc(const HirExpr *e) const {
  if (!e) return true;
  const llvm::StringRef k = e->kind;
  if (k == "int_lit" || k == "float_lit" || k == "bool_lit" || k == "null" || k == "undef" ||
      k == "local" || k == "this" || k == "env_var" || k == "global" || k == "trap_bounds") {
    return true;
  }
  if (k == "unary") {
    return (e->op != "++" && e->op != "--") && exprCannotTriggerGc(e->left.get());
  }
  if (k == "binary") {
    if (e->type == "string" || (e->left && e->left->type == "string") || (e->right && e->right->type == "string")) {
      return false;
    }
    return exprCannotTriggerGc(e->left.get()) && exprCannotTriggerGc(e->right.get());
  }
  if (k == "ternary") {
    return exprCannotTriggerGc(e->cond.get()) &&
           exprCannotTriggerGc(e->thenExpr.get()) &&
           exprCannotTriggerGc(e->elseExpr.get());
  }
  if (k == "convert" || k == "cast" || k == "non_null") {
    return e->type != "string" && exprCannotTriggerGc(e->left.get());
  }
  if (k == "prop_get" && !e->optional && e->target.empty()) {
    return exprCannotTriggerGc(e->receiver.get());
  }
  if (k == "elem_get" && !e->optional && e->receiver) {
    bool mayBeStr = e->receiver->type.empty() || isDynamicTypeAot(e->receiver->type);
    if (!mayBeStr) {
      llvm::StringRef rest = e->receiver->type;
      while (!rest.empty()) {
        auto [head, tail] = rest.split('|');
        rest = tail;
        std::string armStr = stripNullish(head.trim());
        llvm::StringRef arm = armStr;
        if (arm.empty() || arm == "string" || isDynamicTypeAot(arm)) {
          mayBeStr = true;
          break;
        }
      }
    }
    if (!mayBeStr) {
      const HirExpr *idxE = !e->args.empty() ? e->args[0].get() : e->right.get();
      return exprCannotTriggerGc(e->receiver.get()) && exprCannotTriggerGc(idxE);
    }
  }
  if (k == "math_op") {
    for (const auto &a : e->args) if (!exprCannotTriggerGc(a.get())) return false;
    return true;
  }
  if (k == "string_view" && e->op != "from_string_lossy") {
    if (!exprCannotTriggerGc(e->receiver ? e->receiver.get() : e->left.get())) return false;
    for (const auto &a : e->args) if (!exprCannotTriggerGc(a.get())) return false;
    return true;
  }
  if (k == "vec_op") {
    for (const auto &a : e->args) if (!exprCannotTriggerGc(a.get())) return false;
    return true;
  }
  if (k == "call" && !mb.opts.useHotCalls) {
    auto fit = mb.fnIdxById.find(e->target);
    if (fit != mb.fnIdxById.end() && mb.shouldEmitFn(fit->second) &&
        !mb.hasPatchRedirectSlot(fit->second) && mb.isNoGcTriggerFn(fit->second)) {
      for (const auto &a : e->args) {
        if (a && (valueTypeNeedsDefensiveClone(a->type, a.get(), mb.prog) || !exprCannotTriggerGc(a.get()))) {
          return false;
        }
      }
      return true;
    }
  }
  return false;
}

mlir::Block *FnLowerer::createBlock() {
  auto *blk = new mlir::Block();
  funcOp.getBody().push_back(blk);
  return blk;
}

bool FnLowerer::isTerminated() const {
  auto *blk = mb.b.getInsertionBlock();
  return blk && !blk->empty() && blk->back().hasTrait<mlir::OpTrait::IsTerminator>();
}

LocalSlot FnLowerer::makeFrameSlotAt(uint32_t slotIdx, const std::string &tsfgTy) {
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

LocalSlot FnLowerer::allocLocalSlot(const std::string &tsfgTy) {
  if (mayHoldGcPtrTypeAot(tsfgTy) && nextFrameSlot < frameSlotCount) {
    return FnLowerer::makeFrameSlotAt(nextFrameSlot++, tsfgTy);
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

LocalSlot FnLowerer::rootVal(BoxedVal v, const std::string &tsfgTy) {
  auto s = allocLocalSlot(tsfgTy);
  FnLowerer::storeSlot(s, v);
  return s;
}

mlir::Value FnLowerer::loadEnvArgPtr() {
  if (!envArgLocal.payPtr) return mb.cNullPtr();
  return mb.payToPtr(loadSlot(envArgLocal).pay);
}
mlir::Value FnLowerer::loadOwnEnvPtr() {
  if (!ownEnvLocal.payPtr) return mb.cNullPtr();
  return mb.payToPtr(loadSlot(ownEnvLocal).pay);
}

void FnLowerer::storeSlot(const LocalSlot &s, BoxedVal v) {
  mlir::LLVM::StoreOp::create(mb.b, mb.loc, v.tag, s.tagPtr);
  mlir::LLVM::StoreOp::create(mb.b, mb.loc, v.pay, s.payPtr);
}

BoxedVal FnLowerer::loadSlot(const LocalSlot &s) {
  auto t = mlir::LLVM::LoadOp::create(mb.b, mb.loc, mb.i16Ty, s.tagPtr);
  auto p = mlir::LLVM::LoadOp::create(mb.b, mb.loc, mb.i64Ty, s.payPtr);
  return {t, p};
}

const LocalSlot *FnLowerer::lookupLocal(const std::string &name) const {
  for (auto it = scopes.rbegin(); it != scopes.rend(); ++it) {
    auto f = it->find(name);
    if (f != it->end()) return &f->second;
  }
  return nullptr;
}

void FnLowerer::pushScope() {
  scopes.emplace_back();
  bindingScopes.emplace_back();
  spanScopes.emplace_back();
  byteViewScopes.emplace_back();
  smallVecScopes.emplace_back();
}
void FnLowerer::popScope() {
  if (smallVecScopes.size() > 1) smallVecScopes.pop_back();
  if (byteViewScopes.size() > 1) {
    if (!isTerminated() && !byteViewScopes.back().empty()) {
      emitReleaseByteViewsList(*this, byteViewScopes.back(), true);
    }
    byteViewScopes.pop_back();
  }
  if (spanScopes.size() > 1) {
    if (!isTerminated() && !spanScopes.back().empty()) {
      FnLowerer::emitReleaseSpansList(spanScopes.back(), true);
    }
    spanScopes.pop_back();
  }
  if (bindingScopes.size() > 1) bindingScopes.pop_back();
  if (scopes.size() > 1) scopes.pop_back();
}

bool FnLowerer::hasSpansAbove(size_t targetDepth) const {
  for (size_t d = spanScopes.size(); d-- > targetDepth;) {
    if (!spanScopes[d].empty()) return true;
    if (d < byteViewScopes.size() && !byteViewScopes[d].empty()) return true;
  }
  return false;
}

void FnLowerer::emitReleaseSpansList(const std::vector<LocalSlot> &slots, bool clearAfter) {
  for (auto it = slots.rbegin(); it != slots.rend(); ++it) {
    auto spanPay = loadSlot(*it).pay;
    TsfgBorrowEndOp::create(mb.b, mb.loc, mlir::TypeRange{}, mlir::ValueRange{spanPay});
    {
      mb.callVoid("tsfg_rt_span_release", {engArg, mb.payToPtr(spanPay)});
    }
    if (clearAfter) {
      FnLowerer::storeSlot(*it, {mb.cI16(TAG_UNDEF), mb.cI64(0)});
    }
  }
}

void FnLowerer::emitReleaseSpansDownTo(size_t targetDepth) {
  if (isTerminated()) return;
  for (size_t d = spanScopes.size(); d-- > targetDepth;) {
    if (d < byteViewScopes.size() && !byteViewScopes[d].empty()) {
      emitReleaseByteViewsList(*this, byteViewScopes[d], false);
    }
    if (!spanScopes[d].empty()) emitReleaseSpansList(spanScopes[d], false);
  }
}

void FnLowerer::setCurrentDebugLoc(const HirSpan &sp) {
  if (suppressDebugLocStores || !curLineAlloca || !curColAlloca || isTerminated()) return;
  if (!sp.file.empty() || sp.end > sp.start || sp.startLine > 0 || sp.startCol > 0) {
    int32_t line = sp.startLine >= 0 ? sp.startLine + 1 : 0;
    int32_t col = sp.startCol >= 0 ? sp.startCol + 1 : 0;
    mlir::LLVM::StoreOp::create(mb.b, mb.loc, mb.cI32(line), curLineAlloca);
    mlir::LLVM::StoreOp::create(mb.b, mb.loc, mb.cI32(col), curColAlloca);
  }
}

void FnLowerer::emitSafepoint() {
  emittedAnySafepoint = true;
  uint32_t pcId = mb.safepointCounter++;
  if (shadowFramePtr) {
    auto pcPtr = mlir::LLVM::GEPOp::create(mb.b, mb.loc, mb.ptrTy, mb.shadowFrameTy,
                                                shadowFramePtr,
                                                llvm::ArrayRef<mlir::LLVM::GEPArg>{0, 1});
    mlir::LLVM::StoreOp::create(mb.b, mb.loc, mb.cI32(pcId), pcPtr);
  }
  auto spOp = TsfgSafepointOp::create(mb.b, mb.loc, mlir::TypeRange{}, mlir::ValueRange{engArg});
  spOp->setAttr("pc_offset", mb.b.getI32IntegerAttr(static_cast<int32_t>(pcId)));
}

void FnLowerer::emitFuelCheck(int32_t eventKind) {
  auto fuelOp = TsfgFuelOp::create(mb.b, mb.loc, mlir::TypeRange{mb.i32Ty}, mlir::ValueRange{engArg});
  fuelOp->setAttr("cost", mb.b.getI32IntegerAttr(1));
  fuelOp->setAttr("event", mb.b.getI32IntegerAttr(eventKind));
  mlir::Value res = fuelOp->getResult(0);
  auto trapped = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::ne, res, mb.cI32(0));
  mlir::Block *cont = createBlock();
  mlir::cf::CondBranchOp::create(mb.b, mb.loc, trapped, trapExitBlk ? trapExitBlk : exitBlk, cont);
  mb.b.setInsertionPointToStart(cont);
}

void FnLowerer::emitCheckCallStatus(mlir::Value status32) {
  auto hasErr = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::ne, status32, mb.cI32(0));
  mlir::Block *okBlk = createBlock();
  mlir::Block *errBlk = createBlock();
  mlir::cf::CondBranchOp::create(mb.b, mb.loc, hasErr, errBlk, okBlk);
  mb.b.setInsertionPointToStart(errBlk);
  FnLowerer::emitCheckTrapOrExc();
  if (!isTerminated()) mlir::cf::BranchOp::create(mb.b, mb.loc, okBlk);
  mb.b.setInsertionPointToStart(okBlk);
}

void FnLowerer::emitCheckTrapOnly() {
  mlir::Value tr = mb.callRet("tsfg_rt_get_trap", mb.i32Ty, {engArg});
  auto isTrapped = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::ne, tr, mb.cI32(0));
  mlir::Block *noTrap = createBlock();
  mlir::cf::CondBranchOp::create(mb.b, mb.loc, isTrapped, trapExitBlk ? trapExitBlk : exitBlk, noTrap);
  mb.b.setInsertionPointToStart(noTrap);
}

void FnLowerer::emitCheckTrapOrExc() {
  mlir::Value tr = mb.callRet("tsfg_rt_get_trap", mb.i32Ty, {engArg});
  auto isTrapped = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::ne, tr, mb.cI32(0));
  mlir::Block *noTrap = createBlock();
  mlir::cf::CondBranchOp::create(mb.b, mb.loc, isTrapped, trapExitBlk ? trapExitBlk : exitBlk, noTrap);
  mb.b.setInsertionPointToStart(noTrap);

  mlir::Value hasExc = mb.callRet("tsfg_rt_has_exc", mb.i32Ty, {engArg});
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
    FnLowerer::emitReleaseSpansDownTo(unwindScopeDepth);
    mlir::cf::BranchOp::create(mb.b, mb.loc, unwindDest);
  } else {
    mlir::cf::CondBranchOp::create(mb.b, mb.loc, isExc, unwindDest, noExc);
  }
  mb.b.setInsertionPointToStart(noExc);
}

void FnLowerer::emitSetTrap(int32_t code) {
  mb.callVoid("tsfg_rt_set_trap", {engArg, mb.cI32(code)});
  mlir::cf::BranchOp::create(mb.b, mb.loc, trapExitBlk ? trapExitBlk : exitBlk);
}

void FnLowerer::emitSetTrapVal(mlir::Value code32) {
  mb.callVoid("tsfg_rt_set_trap", {engArg, code32});
  mlir::cf::BranchOp::create(mb.b, mb.loc, trapExitBlk ? trapExitBlk : exitBlk);
}

void FnLowerer::emitSpanReleases() {
  FnLowerer::emitReleaseSpansDownTo(0);
}

BoxedVal FnLowerer::emitStringIndexBoundsChecked(BoxedVal s, mlir::Value idx32) {
  LocalSlot sSlot;
  sSlot = rootVal(s);
  auto strLen = mb.callRet("tsfg_rt_string_len", mb.i32Ty, {mb.payToPtr(s.pay)});
  auto oob = mlir::arith::CmpIOp::create(mb.b, mb.loc, mlir::arith::CmpIPredicate::uge, idx32, strLen);
  auto *trapB = createBlock();
  auto *okB = createBlock();
  mlir::cf::CondBranchOp::create(mb.b, mb.loc, oob, trapB, okB);
  mb.b.setInsertionPointToStart(trapB);
  FnLowerer::emitSetTrap(RT_TRAP_BOUNDS);
  mb.b.setInsertionPointToStart(okB);
  auto end32 = mlir::arith::AddIOp::create(mb.b, mb.loc, idx32, mb.cI32(1));
  s = loadSlot(sSlot);
  auto p = mb.callRet("tsfg_rt_string_slice", mb.ptrTy, {engArg, mb.payToPtr(s.pay), idx32, end32});
  FnLowerer::emitCheckTrapOnly();
  return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
}

BoxedVal FnLowerer::emitGlobalGet(uint32_t slot) {
  if (mb.useSret) {
    mb.callVoid("tsfg_rt_global_get", {tmpValBuf, engArg, mb.cI32(slot)});
    FnLowerer::emitCheckTrapOnly();
    return mb.loadTsfgVal(tmpValBuf);
  }
  auto pair = mb.callRet("tsfg_rt_global_get", mb.sysvPairTy, {engArg, mb.cI32(slot)});
  FnLowerer::emitCheckTrapOnly();
  return mb.unpackSysvTsfgVal(pair);
}

void FnLowerer::emitGlobalSet(uint32_t slot, BoxedVal v) {
  if (mb.useSret) {
    mb.storeTsfgVal(tmpValBuf, v);
    mb.callVoid("tsfg_rt_global_set", {engArg, mb.cI32(slot), tmpValBuf});
  } else {
    auto [lo, hi] = mb.packSysvTsfgVal(v);
    mb.callVoid("tsfg_rt_global_set", {engArg, mb.cI32(slot), lo, hi});
  }
}

BoxedVal FnLowerer::emitEnvLoad(int32_t envDepth, int32_t envSlot) {
  const char *getScSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_get_scalar_gc112" : "tsfg_rt_obj_get_scalar";
  const char *getRefSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_get_ref_gc112" : "tsfg_rt_obj_get_ref";
  mlir::Value curEnv = (envDepth == 0) ? loadOwnEnvPtr() : loadEnvArgPtr();
  for (int32_t hop = 1; hop < envDepth; ++hop) {
    curEnv = mb.callRet(getRefSym, mb.ptrTy, {curEnv, mb.cI32(0)});
  }
  auto tag64 = mb.callRet(getScSym, mb.i64Ty, {curEnv, mb.cI32(2 * envSlot)});
  auto pay = mb.callRet(getScSym, mb.i64Ty, {curEnv, mb.cI32(2 * envSlot + 1)});
  auto tag = mlir::arith::TruncIOp::create(mb.b, mb.loc, mb.i16Ty, tag64);
  auto isRef = mb.isGcPtrTag(tag);
  auto edgePtr = mb.callRet(getRefSym, mb.ptrTy, {curEnv, mb.cI32(1 + envSlot)});
  auto edgePay = mb.ptrToPay(edgePtr);
  auto finalPay = mlir::arith::SelectOp::create(mb.b, mb.loc, isRef, edgePay, pay);
  return {tag, finalPay};
}

void FnLowerer::emitEnvStore(int32_t envDepth, int32_t envSlot, BoxedVal v, bool isInit) {
  (void)isInit;
  const char *getRefSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_get_ref_gc112" : "tsfg_rt_obj_get_ref";
  const char *setScSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_set_scalar_gc112" : "tsfg_rt_obj_set_scalar";
  const char *setRefSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_set_ref_gc112" : "tsfg_rt_obj_set_ref";
  mlir::Value curEnv = (envDepth == 0) ? loadOwnEnvPtr() : loadEnvArgPtr();
  for (int32_t hop = 1; hop < envDepth; ++hop) {
    curEnv = mb.callRet(getRefSym, mb.ptrTy, {curEnv, mb.cI32(0)});
  }
  auto tag64 = mlir::arith::ExtUIOp::create(mb.b, mb.loc, mb.i64Ty, v.tag);
  mb.callVoid(setScSym, {curEnv, mb.cI32(2 * envSlot), tag64});
  mb.callVoid(setScSym, {curEnv, mb.cI32(2 * envSlot + 1), v.pay});
  auto isRef = mb.isGcPtrTag(v.tag);
  auto childPtr = mlir::arith::SelectOp::create(mb.b, mb.loc, isRef, mb.payToPtr(v.pay), mb.cNullPtr());
  mb.callVoid(setRefSym, {engArg, curEnv, mb.cI32(1 + envSlot), childPtr});
}

void FnLowerer::emitCloneOwnEnv() {
  if (!fn.needsEnv) return;
  const char *setScSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_set_scalar_gc112" : "tsfg_rt_obj_set_scalar";
  const char *setRefSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_set_ref_gc112" : "tsfg_rt_obj_set_ref";
  uint32_t nSlots = static_cast<uint32_t>(std::max<size_t>(fn.ownEnvSlots.size(), 1));
  auto parentEnv = loadEnvArgPtr();
  auto newEnv = mb.callRet("tsfg_rt_alloc_env", mb.ptrTy, {engArg, mb.cI32(nSlots), parentEnv});
  FnLowerer::emitCheckTrapOnly();
  auto newEnvSlot = rootVal({mb.cI16(TAG_REF), mb.ptrToPay(newEnv)});
  for (uint32_t k = 0; k < static_cast<uint32_t>(fn.ownEnvSlots.size()); ++k) {
    BoxedVal v = emitEnvLoad(0, static_cast<int32_t>(k));
    auto newEnvPtr = mb.payToPtr(loadSlot(newEnvSlot).pay);
    auto tag64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, v.tag);
    mb.callVoid(setScSym, {newEnvPtr, mb.cI32(2 * static_cast<int32_t>(k)), tag64});
    mb.callVoid(setScSym, {newEnvPtr, mb.cI32(2 * static_cast<int32_t>(k) + 1), v.pay});
    auto isRef = mb.isGcPtrTag(v.tag);
    auto childPtr = mlir::arith::SelectOp::create(mb.b, loc(), isRef, mb.payToPtr(v.pay), mb.cNullPtr());
    mb.callVoid(setRefSym, {engArg, newEnvPtr, mb.cI32(1 + static_cast<int32_t>(k)), childPtr});
  }
  FnLowerer::storeSlot(ownEnvLocal, loadSlot(newEnvSlot));
}

mlir::Value FnLowerer::logicalAssignNeedsRhsI1(const std::string &op, BoxedVal cur) {
  if (op == "||=") {
    auto t = toCondI1(cur);
    return mlir::arith::XOrIOp::create(mb.b, loc(), t, mb.cI1(true)).getResult();
  }
  if (op == "&&=") {
    return FnLowerer::toCondI1(cur);
  }
  auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cur.tag, mb.cI16(TAG_UNDEF));
  auto isN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, cur.tag, mb.cI16(TAG_NULL));
  return mlir::arith::OrIOp::create(mb.b, loc(), isU, isN).getResult();
}

BoxedVal FnLowerer::emitObjCloneIfValue(BoxedVal v, llvm::StringRef type, const HirExpr *srcExpr) {
  if (srcExpr && (srcExpr->kind == "null" || srcExpr->kind == "undef")) return v;
  if (!valueTypeNeedsDefensiveClone(type, srcExpr, mb.prog)) return v;
  {
    const auto *td = mb.prog.findType(type);
    const bool isValueBox =
        td && (td->kind == "value" || td->kind == "struct_lit" || td->kind == "tuple");
    uint32_t nFields = td ? static_cast<uint32_t>(std::max<size_t>(td->fields.size(), 1)) : 1;
    auto srcSlot = rootVal(v, type.str());
    mlir::Value srcTid = mb.callRet("tsfg_rt_obj_type_id", mb.i64Ty, {mb.payToPtr(loadSlot(srcSlot).pay)});
    mlir::Value allocTid =
        isValueBox
            ? mlir::arith::OrIOp::create(mb.b, loc(), srcTid,
                                         mb.cI64(static_cast<int64_t>(1ULL << 63)))
                  .getResult()
            : srcTid;
    const auto *cl = td ? mb.findCompactClassLayout(td->id) : nullptr;
    const uint32_t nScalars = cl ? cl->numScalars : (1u + 2u * nFields);
    const uint32_t nEdges = cl ? cl->numEdges : (mb.isPureScalarZeroEdgesType(td) ? 0u : nFields);
    const bool useC8 = (td && mb.isCompact8Type(td->id)) &&
                       (nScalars <= 15u) && (nEdges <= 15u) &&
                       (td->numericTypeId >= 1 && td->numericTypeId <= 0xFFFF);
    const bool useC16 = !useC8 && (mb.allObjectsCompact16 || (td && mb.isCompact16Type(td->id))) &&
                        (nScalars <= 250u) && (nEdges <= 250u);
    if (useC8) {
      allocTid = mlir::arith::OrIOp::create(
          mb.b, loc(), allocTid, mb.cI64(static_cast<int64_t>(1ULL << 61))).getResult();
    } else if (useC16) {
      allocTid = mlir::arith::OrIOp::create(
          mb.b, loc(), allocTid, mb.cI64(static_cast<int64_t>(1ULL << 62))).getResult();
    }
    const char *allocSym = (useC8 || useC16) ? "__tsfg_rt_alloc_compact_obj" : "tsfg_rt_alloc_obj";
    mlir::Value dstPtr = mb.callRet(allocSym, mb.ptrTy,
                                    {engArg, allocTid, mb.cI32(nScalars), mb.cI32(nEdges)});
    FnLowerer::emitCheckTrapOnly();
    mlir::Value srcPtr = mb.payToPtr(loadSlot(srcSlot).pay);
    const bool directCopy = mb.useLinuxX64FastIntrinsics() && isValueBox;
    const char *getScSym = directCopy
                               ? (useC8 ? "__tsfg_rt_obj_get_scalar_compact8"
                                        : (useC16 ? "__tsfg_rt_obj_get_scalar_compact16" : "__tsfg_rt_obj_get_scalar_direct"))
                               : "tsfg_rt_obj_get_scalar";
    const char *setScSym = directCopy
                               ? (useC8 ? "__tsfg_rt_obj_set_scalar_compact8"
                                        : (useC16 ? "__tsfg_rt_obj_set_scalar_compact16" : "__tsfg_rt_obj_set_scalar_direct"))
                               : "tsfg_rt_obj_set_scalar";
    if (cl) {
      for (uint32_t i = 0; i < nScalars; ++i) {
        auto sVal = mb.callRet(getScSym, mb.i64Ty, {srcPtr, mb.cI32(i)});
        mb.callVoid(setScSym, {dstPtr, mb.cI32(i), sVal});
      }
      for (uint32_t eIdx = 0; eIdx < nEdges; ++eIdx) {
        auto sRef = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {srcPtr, mb.cI32(eIdx)});
        mb.callVoid("tsfg_rt_obj_set_ref", {engArg, dstPtr, mb.cI32(eIdx), sRef});
      }
    } else {
      for (uint32_t i = 0; i < nFields; ++i) {
        auto sTag = mb.callRet(getScSym, mb.i64Ty, {srcPtr, mb.cI32(1 + 2 * i)});
        auto sPay = mb.callRet(getScSym, mb.i64Ty, {srcPtr, mb.cI32(1 + 2 * i + 1)});
        mb.callVoid(setScSym, {dstPtr, mb.cI32(1 + 2 * i), sTag});
        mb.callVoid(setScSym, {dstPtr, mb.cI32(1 + 2 * i + 1), sPay});
        bool fieldNonGc = (nEdges == 0) ||
                          (td && i < td->fields.size() && !td->fields[i].type.empty() &&
                           !mayHoldGcPtrTypeAot(td->fields[i].type));
        if (!fieldNonGc) {
          auto sRef = mb.callRet("tsfg_rt_obj_get_ref", mb.ptrTy, {srcPtr, mb.cI32(i)});
          mb.callVoid("tsfg_rt_obj_set_ref", {engArg, dstPtr, mb.cI32(i), sRef});
        }
      }
    }
    return {mb.cI16(TAG_REF), mb.ptrToPay(dstPtr)};
  }
}

BoxedVal FnLowerer::emitSubIntWrap(BoxedVal v, llvm::StringRef type) {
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

mlir::Value FnLowerer::toCondI1(BoxedVal v) {
  return mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, v.pay, mb.cI64(0));
}

BoxedVal FnLowerer::emitMakeStrLit(llvm::StringRef text) {
  auto units = utf8ToUtf16(text);
  auto [sym, len] = mb.internUtf16Global(units);
  mlir::Value dataPtr = (len > 0)
                            ? mlir::LLVM::AddressOfOp::create(mb.b, loc(), mb.ptrTy, sym).getResult()
                            : mb.cNullPtr();
  auto p = mb.callRet("tsfg_rt_alloc_string_u16", mb.ptrTy, {engArg, dataPtr, mb.cI32(len)});
  FnLowerer::emitCheckTrapOnly();
  return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
}

mlir::Value FnLowerer::emitStrLenVal(BoxedVal s) {
  return mb.callRet("tsfg_rt_string_len", mb.i32Ty, {mb.payToPtr(s.pay)});
}

mlir::Value FnLowerer::emitStrCharCodeAtVal(BoxedVal s, mlir::Value idx32) {
  auto cu = mb.callRet("tsfg_rt_string_char_code_at", mb.i32Ty, {engArg, mb.payToPtr(s.pay), idx32});
  FnLowerer::emitCheckTrapOnly();
  return cu;
}

BoxedVal FnLowerer::emitStrConcatSlots(const LocalSlot &aSlot, const LocalSlot &bSlot) {
  BoxedVal a = loadSlot(aSlot);
  BoxedVal bVal = loadSlot(bSlot);
  auto p = mb.callRet("tsfg_rt_string_concat", mb.ptrTy,
                      {engArg, mb.payToPtr(a.pay), mb.payToPtr(bVal.pay)});
  FnLowerer::emitCheckTrapOnly();
  return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
}

BoxedVal FnLowerer::emitStrSliceSlot(const LocalSlot &sSlot, mlir::Value st32, mlir::Value en32) {
  BoxedVal s = loadSlot(sSlot);
  auto p = mb.callRet("tsfg_rt_string_slice", mb.ptrTy, {engArg, mb.payToPtr(s.pay), st32, en32});
  FnLowerer::emitCheckTrapOnly();
  return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
}

BoxedVal FnLowerer::emitStrToCaseSlot(const LocalSlot &sSlot, bool toUpper) {
  BoxedVal s = loadSlot(sSlot);
  auto flag = mb.cI32(toUpper ? 1 : 0);
  auto p = mb.callRet("tsfg_rt_string_to_case", mb.ptrTy, {engArg, mb.payToPtr(s.pay), flag});
  FnLowerer::emitCheckTrapOnly();
  return {mb.cI16(TAG_STRING), mb.ptrToPay(p)};
}

void FnLowerer::emitConsoleWriteSlot(const LocalSlot &strSlot, int32_t level) {
  BoxedVal s = loadSlot(strSlot);
  auto lvl = mb.cI32(level);
  {
    mb.callVoid("tsfg_rt_console_write", {engArg, mb.payToPtr(s.pay), lvl});
  }
}

BoxedVal FnLowerer::emitValToStringBoxed(BoxedVal v) {
  auto spay = mb.callFuncRet("tsfg_val_to_string_helper", mb.i64Ty, {engArg, v.tag, v.pay});
  FnLowerer::emitCheckTrapOnly();
  return {mb.cI16(TAG_STRING), spay};
}

BoxedVal FnLowerer::emitAllocEmptyArray() {
  auto p = mb.callRet("tsfg_rt_alloc_array", mb.ptrTy, {engArg, mb.cI32(0)});
  FnLowerer::emitCheckTrapOnly();
  return {mb.cI16(TAG_ARRAY), mb.ptrToPay(p)};
}

BoxedVal FnLowerer::emitAllocEmptyArrayForType(llvm::StringRef arrTy) {
  uint32_t kind = arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(arrTy), mb.prog);
  mlir::Value p;
  if (kind == 1u) {
    p = mb.callRet("tsfg_rt_alloc_byte_array", mb.ptrTy, {engArg, mb.cI32(0)});
  } else if (kind >= 2u) {
    p = mb.callRet("tsfg_rt_alloc_packed_array", mb.ptrTy,
                   {engArg, mb.cI32(static_cast<int32_t>(kind)), mb.cI32(0)});
  } else {
    p = mb.callRet("tsfg_rt_alloc_array", mb.ptrTy, {engArg, mb.cI32(0)});
  }
  FnLowerer::emitCheckTrapOnly();
  return {mb.cI16(TAG_ARRAY), mb.ptrToPay(p)};
}

mlir::Value FnLowerer::emitContainerLenVal(BoxedVal c, llvm::StringRef ty) {
  std::string baseTy = stripNullish(ty);
  if (isScratchSpanType(baseTy)) return lowerScratchSpanLen(*this, c);
  if (isSpanType(baseTy)) {
    auto l = mb.callRet("tsfg_rt_span_len", mb.i32Ty, {engArg, mb.payToPtr(c.pay)});
    FnLowerer::emitCheckTrapOnly();
    return l;
  }
  return mb.callRet("tsfg_rt_array_len", mb.i32Ty, {mb.payToPtr(c.pay)});
}

BoxedVal FnLowerer::emitContainerGetVal(BoxedVal c, mlir::Value idx32, llvm::StringRef ty) {
  std::string baseTy = stripNullish(ty);
  if (isScratchSpanType(baseTy)) {
    return lowerScratchSpanGet(*this, c, {mb.cI16(TAG_I32), mb.i32ToPay(idx32)}, baseTy);
  }
  bool isSp = isSpanType(baseTy);
  uint32_t pk = (!isSp && !isUnionType(baseTy) && isArrayType(baseTy))
                    ? arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(baseTy), mb.prog)
                    : 0u;
  if (mb.useLinuxX64FastIntrinsics() && pk >= 1u) {
    auto pair = mb.callRet("__tsfg_rt_packed_arr_get", mb.sysvPairTy,
                           {engArg, mb.payToPtr(c.pay), idx32, mb.cI32(static_cast<int32_t>(pk))});
    FnLowerer::emitCheckTrapOnly();
    return mb.unpackSysvTsfgVal(pair);
  }
  const char *sym = isSp ? "tsfg_rt_span_get" : "tsfg_rt_array_get";
  if (mb.useSret) {
    mb.callVoid(sym, {tmpValBuf, engArg, mb.payToPtr(c.pay), idx32});
    FnLowerer::emitCheckTrapOnly();
    return mb.loadTsfgVal(tmpValBuf);
  }
  auto pair = mb.callRet(sym, mb.sysvPairTy, {engArg, mb.payToPtr(c.pay), idx32});
  FnLowerer::emitCheckTrapOnly();
  return mb.unpackSysvTsfgVal(pair);
}

void FnLowerer::emitArraySetSlot(const LocalSlot &arrSlot, mlir::Value idx32, BoxedVal v) {
  uint32_t pk = (!isUnionType(arrSlot.tsfgType) && isArrayType(arrSlot.tsfgType))
                    ? arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(arrSlot.tsfgType), mb.prog)
                    : 0u;
  if (mb.useLinuxX64FastIntrinsics() && pk >= 1u) {
    auto [lo, hi] = mb.packSysvTsfgVal(v);
    auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
    mb.callVoid("__tsfg_rt_packed_arr_set",
                {engArg, arrPtr, idx32, mb.cI32(static_cast<int32_t>(pk)), lo, hi});
    FnLowerer::emitCheckTrapOnly();
    return;
  }
  if (mb.useSret) {
    mb.storeTsfgVal(tmpValBuf, v);
    auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
    mb.callVoid("tsfg_rt_array_set", {engArg, arrPtr, idx32, tmpValBuf});
  } else {
    auto [lo, hi] = mb.packSysvTsfgVal(v);
    auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
    mb.callVoid("tsfg_rt_array_set", {engArg, arrPtr, idx32, lo, hi});
  }
  FnLowerer::emitCheckTrapOnly();
}

mlir::Value FnLowerer::emitArrayPushSlot(const LocalSlot &arrSlot, BoxedVal v) {
  uint32_t pk = (!isUnionType(arrSlot.tsfgType) && isArrayType(arrSlot.tsfgType))
                    ? arrayFastKindForElemTypeAot(unwrapArrayElemTypeAot(arrSlot.tsfgType), mb.prog)
                    : 0u;
  if (mb.useLinuxX64FastIntrinsics() && pk >= 1u) {
    auto [lo, hi] = mb.packSysvTsfgVal(v);
    auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
    auto nl = mb.callRet("__tsfg_rt_packed_arr_push", mb.i32Ty,
                         {engArg, arrPtr, mb.cI32(static_cast<int32_t>(pk)), lo, hi});
    FnLowerer::emitCheckTrapOnly();
    return nl;
  }
  mlir::Value newLen;
  if (mb.useSret) {
    mb.storeTsfgVal(tmpValBuf, v);
    auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
    newLen = mb.callRet("tsfg_rt_array_push", mb.i32Ty, {engArg, arrPtr, tmpValBuf});
  } else {
    auto [lo, hi] = mb.packSysvTsfgVal(v);
    auto arrPtr = mb.payToPtr(loadSlot(arrSlot).pay);
    newLen = mb.callRet("tsfg_rt_array_push", mb.i32Ty, {engArg, arrPtr, lo, hi});
  }
  FnLowerer::emitCheckTrapOnly();
  return newLen;
}

void FnLowerer::emitArrayResizeShrinkSlot(const LocalSlot &arrSlot, mlir::Value newLen32) {
  {
    mb.callVoid("tsfg_rt_array_resize", {engArg, mb.payToPtr(loadSlot(arrSlot).pay), newLen32});
  }
  FnLowerer::emitCheckTrapOnly();
}

void FnLowerer::emitArrayCopyIntoSlot(const LocalSlot &dstSlot, const LocalSlot &srcSlot, llvm::StringRef srcTy) {
  auto len32 = emitContainerLenVal(loadSlot(srcSlot), srcTy);
  auto lenSlot = rootVal({mb.cI16(TAG_I32), mb.i32ToPay(len32)}, "i32");
  auto idxSlot = rootVal({mb.cI16(TAG_I32), mb.cI64(0)}, "i32");
  auto *hdrB = createBlock();
  auto *bodyB = createBlock();
  auto *doneB = createBlock();
  mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
  mb.b.setInsertionPointToStart(hdrB);
  FnLowerer::emitFuelCheck(2);
  auto curI = mb.payToI32(loadSlot(idxSlot).pay);
  auto curLen = mb.payToI32(loadSlot(lenSlot).pay);
  auto cont = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, curI, curLen);
  mlir::cf::CondBranchOp::create(mb.b, loc(), cont, bodyB, doneB);
  mb.b.setInsertionPointToStart(bodyB);
  auto el = emitContainerGetVal(loadSlot(srcSlot), curI, srcTy);
  FnLowerer::emitArrayPushSlot(dstSlot, el);
  auto nextI = mlir::arith::AddIOp::create(mb.b, loc(), mb.payToI32(loadSlot(idxSlot).pay), mb.cI32(1));
  FnLowerer::storeSlot(idxSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextI)});
  mlir::cf::BranchOp::create(mb.b, loc(), hdrB);
  mb.b.setInsertionPointToStart(doneB);
}

mlir::Value FnLowerer::emitClampArrIndexVal(BoxedVal rawVal, mlir::Value len32, mlir::Value defVal32) {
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

mlir::Value FnLowerer::emitClampStrPosVal(BoxedVal rawVal, mlir::Value len32, mlir::Value defVal32) {
  auto isU = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, rawVal.tag, mb.cI16(TAG_UNDEF));
  auto raw32 = mb.payToI32(rawVal.pay);
  auto v = mlir::arith::SelectOp::create(mb.b, loc(), isU, defVal32, raw32).getResult();
  auto isNeg = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::slt, v, mb.cI32(0));
  auto ge0 = mlir::arith::SelectOp::create(mb.b, loc(), isNeg, mb.cI32(0), v);
  auto gtLen = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sgt, ge0, len32);
  return mlir::arith::SelectOp::create(mb.b, loc(), gtLen, len32, ge0).getResult();
}

BoxedVal FnLowerer::emitInvokeClosureSlots(const LocalSlot &cbSlot, const std::vector<LocalSlot> &argSlots,
                                uint16_t cbArity, llvm::StringRef resTy) {
  (void)resTy;
  uint32_t argc = std::min<uint32_t>(cbArity, static_cast<uint32_t>(argSlots.size()));
  BoxedVal clVal = loadSlot(cbSlot);
  const char *clGetScSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_get_scalar_gc112" : "tsfg_rt_obj_get_scalar";
  const char *clGetRefSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_get_ref_gc112" : "tsfg_rt_obj_get_ref";
  auto clPtr = mb.payToPtr(clVal.pay);
  auto fnId64 = mb.callRet(clGetScSym, mb.i64Ty, {clPtr, mb.cI32(0)});
  auto fnId32 = mb.payToI32(fnId64);
  auto rawEnvPtr = mb.callRet(clGetRefSym, mb.ptrTy, {clPtr, mb.cI32(0)});
  auto envPay = mb.ptrToPay(rawEnvPtr);
  mlir::Value ceBuf = getOrAllocCallEnvScratch();
  if (ceBuf) {
    auto envNN = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, envPay, mb.cI64(0));
    auto envTag = mlir::arith::SelectOp::create(mb.b, loc(), envNN, mb.cI16(TAG_REF), mb.cI16(TAG_UNDEF));
    mb.storeTsfgVal(ceBuf, {envTag, envPay});
  }
  mlir::Value argsPtr = mb.cNullPtr();
  if (argc > 0) {
    mlir::Value aaBuf = getOrAllocArgArrayBuf();
    if (aaBuf) {
      argsPtr = aaBuf;
      for (uint32_t i = 0; i < argc && i < argBufCapacity; ++i) {
        auto elemPtr = mlir::LLVM::GEPOp::create(
            mb.b, loc(), mb.ptrTy, mb.tsfgValTy, aaBuf,
            llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
        mb.storeTsfgVal(elemPtr, loadSlot(argSlots[i]));
      }
    }
  }
  FnLowerer::emitSafepoint();
  auto envPtr = ceBuf ? mb.payToPtr(mb.loadTsfgVal(ceBuf).pay) : rawEnvPtr;
  mb.callRet("tsfg_rt_call_hot", mb.i32Ty, {engArg, fnId32, envPtr, argsPtr, mb.cI32(argc), tmpValBuf});
  FnLowerer::emitCheckTrapOrExc();
  return mb.loadTsfgVal(tmpValBuf);
}

BoxedVal FnLowerer::emitStrSearchImpl(const LocalSlot &sSlot, const LocalSlot &qSlot,
                           mlir::Value startPos32, bool isIncludes, bool isLast) {
  auto sLen = emitStrLenVal(loadSlot(sSlot));
  auto qLen = emitStrLenVal(loadSlot(qSlot));
  auto maxStart = mlir::arith::SubIOp::create(mb.b, loc(), sLen, qLen);
  auto resSlot = allocLocalSlot(isIncludes ? "bool" : "i32");
  if (isIncludes) storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(0)});
  else FnLowerer::storeSlot(resSlot, {mb.cI16(TAG_I32), mb.i32ToPay(mb.cI32(-1))});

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
    FnLowerer::storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(initI)});
    mlir::cf::CondBranchOp::create(mb.b, loc(), tooLong, doneB, chkEmptyB);
  } else {
    FnLowerer::storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(startPos32)});
    mlir::cf::BranchOp::create(mb.b, loc(), chkEmptyB);
  }

  mb.b.setInsertionPointToStart(chkEmptyB);
  auto qEmpty = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::eq, qLen, mb.cI32(0));
  mlir::cf::CondBranchOp::create(mb.b, loc(), qEmpty, emptyHitB, outerHdrB);

  mb.b.setInsertionPointToStart(emptyHitB);
  if (isIncludes) storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
  else FnLowerer::storeSlot(resSlot, loadSlot(iSlot));
  mlir::cf::BranchOp::create(mb.b, loc(), doneB);

  mb.b.setInsertionPointToStart(outerHdrB);
  FnLowerer::emitFuelCheck(2);
  auto curI = mb.payToI32(loadSlot(iSlot).pay);
  auto outerCont = isLast
                       ? mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sge, curI, mb.cI32(0))
                       : mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::sle, curI, maxStart);
  mlir::cf::CondBranchOp::create(mb.b, loc(), outerCont, innerInitB, doneB);

  mb.b.setInsertionPointToStart(innerInitB);
  FnLowerer::storeSlot(kSlot, {mb.cI16(TAG_I32), mb.cI64(0)});
  mlir::cf::BranchOp::create(mb.b, loc(), innerHdrB);

  mb.b.setInsertionPointToStart(innerHdrB);
  FnLowerer::emitFuelCheck(2);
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
  FnLowerer::storeSlot(kSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextK)});
  mlir::cf::CondBranchOp::create(mb.b, loc(), chEq, innerHdrB, outerStepB);

  mb.b.setInsertionPointToStart(matchedB);
  if (isIncludes) storeSlot(resSlot, {mb.cI16(TAG_BOOL), mb.cI64(1)});
  else FnLowerer::storeSlot(resSlot, loadSlot(iSlot));
  mlir::cf::BranchOp::create(mb.b, loc(), doneB);

  mb.b.setInsertionPointToStart(outerStepB);
  auto ci3 = mb.payToI32(loadSlot(iSlot).pay);
  auto nextI = isLast ? mlir::arith::SubIOp::create(mb.b, loc(), ci3, mb.cI32(1)).getResult()
                      : mlir::arith::AddIOp::create(mb.b, loc(), ci3, mb.cI32(1)).getResult();
  FnLowerer::storeSlot(iSlot, {mb.cI16(TAG_I32), mb.i32ToPay(nextI)});
  mlir::cf::BranchOp::create(mb.b, loc(), outerHdrB);

  mb.b.setInsertionPointToStart(doneB);
  return FnLowerer::loadSlot(resSlot);
}

mlir::Value FnLowerer::resolveEnvForCallee(uint32_t targetIdx) {
  if (!mb.fnExpectsEnvParam(targetIdx)) return nullptr;
  const auto &calleeFn = mb.prog.functions[targetIdx];
  if (calleeFn.parentFnId == fn.id) {
    return fn.needsEnv ? loadOwnEnvPtr() : loadEnvArgPtr();
  }
  mlir::Value curEnv = loadEnvArgPtr();
  const char *envGetRefSym = mb.useLinuxX64FastIntrinsics() ? "__tsfg_rt_obj_get_ref_gc112" : "tsfg_rt_obj_get_ref";
  int32_t hops = mb.envHopsFromParent(fn, calleeFn.parentFnId);
  for (int32_t h = 0; h < hops; ++h) {
    curEnv = mb.callRet(envGetRefSym, mb.ptrTy, {curEnv, mb.cI32(0)});
  }
  return curEnv;
}

BoxedVal FnLowerer::emitCallToFunction(uint32_t targetIdx, llvm::StringRef targetId,
                            mlir::Value closureEnv, const std::vector<BoxedVal> &callArgs,
                            bool hotEligible) {
  const uint32_t argc = static_cast<uint32_t>(callArgs.size());
  const bool forceHotCall = !mb.shouldEmitFn(targetIdx);
  const bool useHotCall = forceHotCall || (hotEligible && mb.opts.useHotCalls);
  const bool usePatchStub = !useHotCall && mb.hasPatchRedirectSlot(targetIdx);
  const bool noGcCallee = !useHotCall && !usePatchStub && mb.isNoGcTriggerFn(targetIdx);
  const bool useUnboxedDirect = !useHotCall && !usePatchStub && mb.canUseUnboxedAbi(targetIdx);

  if (useUnboxedDirect) {
    const auto &calleeFn = mb.prog.functions[targetIdx];
    const size_t nParams = calleeFn.params.size();
    const size_t nTagWords = (nParams + 3) / 4;
    std::vector<BoxedVal> effArgs(nParams, BoxedVal{mb.cI16(TAG_UNDEF), mb.cI64(0)});
    for (size_t i = 0; i < nParams && i < callArgs.size(); ++i) {
      effArgs[i] = callArgs[i];
    }

    mlir::Value envPtr = closureEnv ? closureEnv : mb.cNullPtr();

    llvm::SmallVector<mlir::Value, 4> packedTagWords(nTagWords, mb.cI64(0));
    for (size_t i = 0; i < nParams; ++i) {
      mlir::Value t64 = mlir::arith::ExtUIOp::create(mb.b, loc(), mb.i64Ty, effArgs[i].tag);
      const size_t w = i / 4;
      const size_t sub = i % 4;
      if (sub > 0) {
        t64 = mlir::arith::ShLIOp::create(mb.b, loc(), t64, mb.cI64(static_cast<int64_t>(16 * sub)));
      }
      packedTagWords[w] =
          (sub == 0) ? t64 : mlir::arith::OrIOp::create(mb.b, loc(), packedTagWords[w], t64).getResult();
    }

    llvm::SmallVector<mlir::Value, 24> ubArgs;
    ubArgs.push_back(engArg);
    if (mb.fnExpectsEnvParam(targetIdx)) ubArgs.push_back(envPtr);
    for (size_t w = 0; w < nTagWords; ++w) ubArgs.push_back(packedTagWords[w]);
    for (size_t i = 0; i < nParams; ++i) ubArgs.push_back(effArgs[i].pay);

    std::string ubSym = mb.getUnboxedSym(targetIdx);
    mlir::Value pairRes = mb.callFuncRet(ubSym, mb.sysvPairTy, ubArgs);
    mlir::Value lo = mlir::LLVM::ExtractValueOp::create(mb.b, loc(), pairRes, llvm::ArrayRef<int64_t>{0});
    mlir::Value hi = mlir::LLVM::ExtractValueOp::create(mb.b, loc(), pairRes, llvm::ArrayRef<int64_t>{1});
    mlir::Value st64 = mlir::arith::ShRUIOp::create(mb.b, loc(), lo, mb.cI64(32));
    mlir::Value st32 = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i32Ty, st64);
    FnLowerer::emitCheckCallStatus(st32);
    mlir::Value rTag = mlir::arith::TruncIOp::create(mb.b, loc(), mb.i16Ty, lo);
    return {rTag, hi};
  }

  mlir::Value argsPtr = mb.cNullPtr();
  if (argc > 0) {
    mlir::Value aaBuf = getOrAllocArgArrayBuf();
    if (aaBuf) {
      argsPtr = aaBuf;
      for (uint32_t i = 0; i < argc && i < argBufCapacity; ++i) {
        auto elemPtr = mlir::LLVM::GEPOp::create(
            mb.b, loc(), mb.ptrTy, mb.tsfgValTy, aaBuf,
            llvm::ArrayRef<mlir::LLVM::GEPArg>{static_cast<int32_t>(i)});
        mb.storeTsfgVal(elemPtr, callArgs[i]);
      }
    }
  }
  mlir::Value ceBuf = closureEnv ? getOrAllocCallEnvScratch() : nullptr;
  if (ceBuf) {
    auto ep = mb.ptrToPay(closureEnv);
    auto nn = mlir::arith::CmpIOp::create(mb.b, loc(), mlir::arith::CmpIPredicate::ne, ep, mb.cI64(0));
    auto et = mlir::arith::SelectOp::create(mb.b, loc(), nn, mb.cI16(TAG_REF), mb.cI16(TAG_UNDEF));
    mb.storeTsfgVal(ceBuf, {et, ep});
  }
  if (!noGcCallee && !mb.isNoGcTriggerFn(fnIdx)) {
    FnLowerer::emitSafepoint();
  }
  mlir::Value envPtr = ceBuf
                           ? mb.payToPtr(mb.loadTsfgVal(ceBuf).pay)
                           : (closureEnv ? closureEnv : mb.cNullPtr());
  mlir::Value callStatus;
  if (useHotCall) {
    auto callOp = TsfgCallHotOp::create(
        mb.b, loc(), mlir::TypeRange{mb.i32Ty},
        mlir::ValueRange{engArg, envPtr, argsPtr, mb.cI32(argc), tmpValBuf});
    callOp->setAttr("fn_id", mb.b.getI32IntegerAttr(static_cast<int32_t>(targetIdx)));
    callOp->setAttr("target_sym", mb.b.getStringAttr(mb.fnSymById[targetId.str()]));
    callStatus = callOp->getResult(0);
  } else if (usePatchStub) {
    const std::string &stubSym = mb.patchRedirectPlan.stubSymByFnIdx.at(targetIdx);
    auto callOp = mlir::func::CallOp::create(
        mb.b, loc(), stubSym, mlir::TypeRange{mb.i32Ty},
        mlir::ValueRange{engArg, envPtr, argsPtr, mb.cI32(argc), tmpValBuf});
    callOp->setAttr("tsfg.no_inline_boundary", mb.b.getUnitAttr());
    callStatus = callOp->getResult(0);
  } else {
    callStatus = mb.callFuncRet(mb.fnSymById[targetId.str()], mb.i32Ty,
                                {engArg, envPtr, argsPtr, mb.cI32(argc), tmpValBuf});
  }
  FnLowerer::emitCheckCallStatus(callStatus);
  return mb.loadTsfgVal(tmpValBuf);
}

} // namespace tsfg::unified::aot
