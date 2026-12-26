// SPDX-License-Identifier: MIT
// Static verifier for frame-driven stackless coroutines (spec Chapter 8).
// Enforces all 7 coroutine diagnostics:
//   - r03-coro-borrow-across-yield
//   - r03-coro-scratch-across-yield
//   - r10-coro-ecs-escape
//   - r03-coro-gpu-forbidden
//   - r03-coro-value-ref-slot
//   - r03-coro-recursive-delegate
//   - r03-coro-map-iter-alloc
#pragma once

#include "../unified-hir.h"
#include "../unified-verify.h"
#include <vector>

namespace tsfg::unified {

// Fast check so non-coroutine modules skip all coroutine passes completely.
bool programHasCoroutines(const HirProgram &prog);

// True when function carries `@coroutine @component` (Form B zero-GC value coroutine).
bool isValueCoroutineFn(const HirFunction &fn);

// True when function carries `@coroutine` / `function*` / `isGenerator`.
bool isCoroutineFn(const HirFunction &fn);

// Verify all 7 static coroutine invariants, pairing rules, and propagate exact effects.
bool verifyCoroutines(const HirProgram &prog, VerifiedEffects &effects,
                      std::vector<HirDiagnostic> &diags);

} // namespace tsfg::unified
