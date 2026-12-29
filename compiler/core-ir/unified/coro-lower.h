// SPDX-License-Identifier: MIT
// Unified 5-step HIR -> Core IR flat state machine lowering for stackless coroutines
// (spec Chapter 9). Shared identically by Bytecode and LLVM AOT backends so VM === AOT.
#pragma once

#include "../unified-hir.h"
#include "../unified-verify.h"
#include "coro-liveness.h"
#include <string>

namespace tsfg::unified {

// Lower all coroutine/generator functions and coroutine call sites in `prog` into pure
// synchronous factory + `__coro_step_<name>` Core IR functions and frame `HirTypeDecl`s.
// Must run only when `programHasCoroutines(prog)` is true and BEFORE `hir-opt-sroa`.
bool lowerCoroutinesInProgram(HirProgram &prog, VerifiedEffects &effects,
                              CoroModuleInfo &outInfo, std::string &errorOut);

} // namespace tsfg::unified
