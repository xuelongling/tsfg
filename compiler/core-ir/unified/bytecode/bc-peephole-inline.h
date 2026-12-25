// SPDX-License-Identifier: MIT
// Core IR Bytecode Micro-Leaf Function Inlining, Post-Emit Peephole Optimization,
// and Default Deterministic Macro-Op Lowering (`TSFGR05B` v3 compatible).
#pragma once

#include "bc-builder.h"

namespace tsfg::unified::bc {

// Attempt to inline a small, private, same-module leaf function or closed-world
// monomorphic class method call into `fc`.
// Preserves exact evaluation order, `OP_ASSERT_NON_NULL` trap anchor for method
// receivers, lexical hygiene, `this` binding, exact Semantic Fuel (`OP_FUEL a=1`
// entry step), and live hot-patch guards (`OP_GUARD_FN_ID direct_fn_unpatched`)
// whenever `useHotCalls` is enabled.
// Returns `true` if the call was lowered inline into `dst`.
bool tryInlineMicroLeafCall(FnCompiler &fc, const HirExpr *e, const HirFunction &calleeFn,
                            uint32_t calleeFnIdx, uint16_t dst, const HirSpan &callSpan);

// Run sound post-emit bytecode peephole optimizations and deterministic v3 macro-op
// lowering on `fn` prior to `.tbc` verification and serialization:
//   1. Dead adjacent `OP_MOV` coalescing, self-`OP_MOV` / `MOV+RET` / fallthrough `OP_BR` cleanup
//   2. Redundant `OP_INT_WRAP` elimination before wrapping scalar conversions
//   3. Deterministic `OP_MACRO_ARITH_I32` (`scale_add/sub`, `add_mul_imm`, `mul_add_imm`,
//      `madd/msub`, `shl_add`) and `OP_MACRO_BRANCH_LOOP` / inverted compare-branch folding
//      (strictly preserving loop-header `fuel(2) + cmp + bool_not + cond_br` for VM backedge fusion)
//   4. Basic-block-local scalar constant register reuse (preserving `super_for_inc_lt_backedge`)
// Remaps all jump targets and exception handler `[tryStart, tryEnd, handlerPc)` ranges cleanly.
void optimizeBytecodeFn(RawFn &fn, const HirFunction &hirFn, const HirProgram &prog, bool isV3);

} // namespace tsfg::unified::bc
