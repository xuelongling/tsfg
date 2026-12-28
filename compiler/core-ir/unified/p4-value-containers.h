// SPDX-License-Identifier: MIT
// Wave P4-2 Zero-GC Value-Plane Containers (`SmallVec<T, Cap>`, `FixedMap<K, V, Cap>`,
// `FixedSet<K, Cap>`, `BitSet<N>`), zero-GC `arena.format(fmt, ...args): StringView`,
// and zero-closure `using` guard type erasure (`ScratchMarkGuard`, `ProfilerZoneGuard`).
//
// Lowers purely into existing unified HIR primitives and existing opcodes `0..195`
// (zero new disk bytecode opcodes in `TSFGR05B 3.1.0`, bit-exact `VM === AOT`).
#pragma once

#include "../unified-hir.h"
#include <cstdint>
#include <string>
#include <vector>

namespace tsfg::unified {

inline constexpr uint32_t kP4ContainerMinCap = 1u;
inline constexpr uint32_t kP4ContainerMaxCap = 65536u;

// Parse `SmallVec<T,Cap>`, `FixedMap<K,V,Cap>`, `FixedSet<K,Cap>`, or `BitSet<N>`.
bool parseP4ContainerType(llvm::StringRef raw,
                          std::string &kindOut,
                          std::vector<std::string> &typeArgsOut,
                          int64_t &capOut,
                          bool &validCapOut);

// Fast check so modules without P4-2 ergonomics skip completely.
bool programHasP4Ergonomics(const HirProgram &prog);

// Runs BEFORE `lowerDetMathFixedPrngInProgram` so `arena.format` sees exact `fx32`/`fx64` types.
// Lowers `arena.format(...)`, `ScratchMarkGuard`/`ProfilerZoneGuard`, and `builtin:profile_zone_*`.
bool lowerP4ArenaFormatAndGuards(HirProgram &prog, std::vector<HirDiagnostic> &diags);

// Runs AFTER `lowerDetMathFixedPrngInProgram` and BEFORE `verifyCoroutines` / `collectAndVerifyValueTypes`.
// Lowers non-escaping local containers (in non-coroutine functions) to SoA `ScratchSpan`s (`gcAllocs == 0`),
// and escaping / `@component` / `@value` / Form B `@coroutine` containers to canonical `@value` structs
// backed by `FixedArray<...>` (rollback-safe, `.tmeta`-compatible).
bool lowerP4ValueContainers(HirProgram &prog, std::vector<HirDiagnostic> &diags);

} // namespace tsfg::unified
