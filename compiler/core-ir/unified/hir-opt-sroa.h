// SPDX-License-Identifier: MIT
// Tier-4 Core-IR Mid-End HIR Optimization Pass (`HirValueSroaAndFlatArrayPass`):
//   1. Proven TDZ-free immutable module-constant literal folding (`const K = ...` -> scalar literal)
//      + post-init proven TDZ-free immutable global loop-invariant local caching
//   2. `@value` & monomorphic leaf method / constructor inlining (respecting hot-reload boundaries)
//   3. Intra-procedural non-escaping `@value` & fixed-layout class Aggregate SROA
//   4. Non-escaping pure-scalar struct array (`T[]`) SoA packed-array flattening
#pragma once

#include "unified-hir.h"

namespace tsfg::unified {

struct HirSroaOptOptions {
  // True when direct/non-hot-call lowering is active (e.g. AOT `release-patchable` / `release-lto`
  // or `--direct-calls` bytecode), enabling monomorphic leaf `class` method/constructor inlining
  // in addition to `@value` inlining, TDZ-free const-global folding, and local Aggregate SROA.
  bool allowClassMethodInlining = false;
  // True when proven post-init TDZ-free immutable globals read inside loops may be cached in a
  // function-entry `const` local slot.
  bool allowGlobalLoopHoisting = true;
  // True in whole-program O2 compilation (both Release AOT and Release Bytecode) where sealed
  // non-exported classes may flatten fixed-length non-escaping small array fields into direct slots.
  bool allowSealedFieldFlattening = false;
};

struct HirSroaOptStats {
  uint32_t foldedGlobals = 0;
  uint32_t hoistedGlobals = 0;
  uint32_t inlinedCalls = 0;
  uint32_t sroaExplodedLocals = 0;
  uint32_t flattenedStructArrays = 0;
  uint32_t flattenedValueFields = 0;
  uint32_t flattenedFixedArrayFields = 0;
};

HirProgram cloneHirProgram(const HirProgram &src);
HirSroaOptStats runHirValueSroaAndFlatArrayPass(HirProgram &prog, const HirSroaOptOptions &opts);

} // namespace tsfg::unified
