// SPDX-License-Identifier: MIT
// AOT MLIR/LLVM lowering declarations for E1 (withScratch / ScratchSpan)
// and E2 (Vec2f..Mat4f / ByteReader / ByteWriter).
#pragma once

#include "aot-module-ctx.h"

namespace tsfg::unified::aot {

void declareScratchVecRuntimeSymbols(MlirModuleBuilder &mb);
void lowerScratchScopeStmt(FnLowerer &fl, const HirStmt &s);
BoxedVal lowerScratchOpExpr(FnLowerer &fl, const HirExpr *e);
BoxedVal lowerVecOpExpr(FnLowerer &fl, const HirExpr *e);
bool tryLowerVecFieldGet(FnLowerer &fl, const HirExpr *e, BoxedVal recv,
                         llvm::StringRef recvBaseTy, BoxedVal &outVal);
BoxedVal lowerByteOpExpr(FnLowerer &fl, const HirExpr *e);
mlir::Value lowerScratchSpanLen(FnLowerer &fl, BoxedVal recv);
BoxedVal lowerScratchSpanGet(FnLowerer &fl, BoxedVal recv, BoxedVal idx,
                             llvm::StringRef recvTy = {}, llvm::StringRef idxTy = {});
void lowerScratchSpanSet(FnLowerer &fl, BoxedVal recv, BoxedVal idx, BoxedVal val,
                         llvm::StringRef recvTy = {}, llvm::StringRef idxTy = {});
BoxedVal lowerScratchElemSet(FnLowerer &fl, const HirExpr *e);
void emitReleaseByteViewsList(FnLowerer &fl, const std::vector<LocalSlot> &slots, bool clearAfter);
void emitScratchRewindMarkSlot(FnLowerer &fl, const LocalSlot &markSlot);
bool tryBindUnboxedVecConstStmt(FnLowerer &fl, const HirStmt &s, bool mayEscapeBoxed);
bool tryLoadUnboxedVecLocalBoxed(FnLowerer &fl, llvm::StringRef varName, llvm::StringRef varTy, BoxedVal &outVal);
bool tryLowerUnboxedVecFieldGet(FnLowerer &fl, const HirExpr *e, BoxedVal &outVal);
void bindDirectUnboxedVecParam(FnLowerer &fl, LexicalBindingId bid, mlir::Value vregsBasePtr,
                               uint32_t vregOffset, uint32_t vSlots, llvm::StringRef paramTy,
                               bool paramImm, LocalSlot fallbackSlot);
void evalAndStoreDirectUnboxedVecReturn(FnLowerer &fl, const HirExpr *expr,
                                        mlir::Value outVregAlloca, uint32_t vregRetSlots,
                                        llvm::StringRef retTy);
bool fnNeedsMat4BoxInHotHost(const HirFunction &fn);
void bindPostAllocScratchSpanPtr(FnLowerer &fl, LexicalBindingId bid, BoxedVal spanVal, llvm::StringRef spanTy,
                                 bool nonEscapingFp = false, int32_t noAliasDomId = -1, int32_t noAliasSlotSeq = 0,
                                 int32_t knownConstLen = -1);
void bindParamScratchSpanPtr(FnLowerer &fl, LexicalBindingId bid, BoxedVal spanVal, llvm::StringRef spanTy,
                             int32_t noAliasDomId = -1, int32_t noAliasSlotSeq = 0,
                             bool strictStaticElemAndMut = false);
void bindPostNewByteCursorPtr(FnLowerer &fl, LexicalBindingId cursorBid, const FnLowerer::CachedScratchSpanPtr &backingSpan,
                              bool isWriter);
BoxedVal emitCachedScratchLoad(FnLowerer &fl, const FnLowerer::CachedScratchSpanPtr &cs, mlir::Value idx32,
                               llvm::StringRef elemTy, llvm::StringRef fastRecvTy,
                               BoxedVal origIdx, llvm::StringRef origIdxTy);
void emitCachedScratchStore(FnLowerer &fl, const FnLowerer::CachedScratchSpanPtr &cs,
                            mlir::Value idx32, BoxedVal v);

} // namespace tsfg::unified::aot
