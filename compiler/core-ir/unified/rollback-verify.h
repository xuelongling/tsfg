// SPDX-License-Identifier: MIT
// Wave 3 P1-A Rollback Determinism Verifier (`r10-rollback-global-mutation`) and
// unified zero-new-opcode Core IR lowering for deterministic math (`detSinF32..detLog2F32`),
// fixed-point (`fx32`/`fx64`/`Vec2fx`/`Vec3fx`), and inline PRNGs (`Pcg32`/`Xoroshiro128Plus`).
#pragma once

#include "../unified-hir.h"
#include "../unified-verify.h"
#include <vector>

namespace tsfg::unified {

// Returns true if the program has any `@rollback_safe` function or `@system`.
bool programHasRollbackSafe(const HirProgram &prog);

// Returns true if the program references any P1-A deterministic math, fixed-point, or PRNG API/type.
bool programHasDetMathFixedPrng(const HirProgram &prog);

// Transitively enforces `r10-rollback-global-mutation` on every `@rollback_safe` function/system:
// rejects direct or transitive read/write of mutable module globals and non-rollback `extern:` calls.
// Returns true on success (no new errors appended).
bool verifyRollbackSafety(const HirProgram &prog, const VerifiedEffects &effects,
                          std::vector<HirDiagnostic> &diags);

// Lowers P1-A deterministic math, fixed-point (`fx32`/`fx64`/`Vec2fx`/`Vec3fx`), and PRNG
// (`Pcg32`/`Xoroshiro128Plus`) builtins/methods into pure unified HIR shared identically by
// both `TSFGR05B` bytecode (zero new opcodes) and LLVM AOT.
bool lowerDetMathFixedPrngInProgram(HirProgram &prog, std::vector<HirDiagnostic> &diags);

} // namespace tsfg::unified
