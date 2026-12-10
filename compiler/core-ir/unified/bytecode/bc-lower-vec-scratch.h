// SPDX-License-Identifier: MIT
// Bytecode lowering declarations for E1 (withScratch / ScratchSpan) and E2 (Vec2f..Mat4f / ByteReader / ByteWriter).
#pragma once

#include "bc-builder.h"

namespace tsfg::unified::bc {

void compileScratchScopeStmt(FnCompiler &fc, const HirStmt &s);
uint16_t compileScratchOpExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);
uint16_t compileVecOpExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);
bool tryCompileVecFieldGet(FnCompiler &fc, const HirExpr *e, uint16_t dst, uint16_t recv,
                           llvm::StringRef recvBaseTy, const HirSpan &sp);
uint16_t compileByteOpExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);

} // namespace tsfg::unified::bc
