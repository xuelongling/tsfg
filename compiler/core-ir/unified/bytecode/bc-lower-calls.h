// SPDX-License-Identifier: MIT
// Bytecode lowering declarations for calls, closures, constructors, property/ECS accessors, console seq, and ECS commands.
#pragma once

#include "bc-builder.h"

namespace tsfg::unified::bc {

uint16_t compileClosureExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);
uint16_t compilePropGetExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);
uint16_t compilePropSetExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);
uint16_t compileNewExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);
uint16_t compileCallExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);
uint16_t compileMethodCallExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);
uint16_t compileCallIndirectExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);
uint16_t compileSeqExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);
uint16_t compileEcsCmdExpr(FnCompiler &fc, const HirExpr *e, uint16_t dst, const HirSpan &sp);

} // namespace tsfg::unified::bc
