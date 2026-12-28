<!-- SPDX-License-Identifier: MIT -->

# Phase 2 / Wave P4-2: Language Ergonomics & Zero-GC Value Containers

- **Parent Plan**: [../plan.md](../plan.md)
- **Tracker**: [../progress.md](../progress.md)
- **Contract Gate**: `ECP: none` (`0` diff under `contracts/**`, `TSFGR05B 3.1.0` opcodes `0..195` frozen)
- **Status**: Merged & verified (awaiting final audit)
- **ROI Tier**: S+

## 1. Objectives & Deliverables

1. **Chained Vector / Fixed-Point Methods, Swizzles & Contextual Literals**:
   - Extend `tsfg-prelude.d.ts` interfaces for `Vec2f..Vec4f`, `Quatf`, `Mat4f`, and `Vec2fx/Vec3fx` with compile-time built-in methods (`.add`, `.sub`, `.scale`, `.dot`, `.len`, `.norm`, `.rot`, `.mul`) and read-only swizzle projections (`.xy`, `.xyz`).
   - Lower 1:1 inside HIR / Core IR to existing `Op.vec_op`, `Op.vec_field_get`, and fixed-point ops with zero wrapper objects or call-frame overhead.
   - Contextual typing for unambiguous `f32` / `fx32` literal arguments in built-in ops while preserving strict no-implicit-conversion rules between typed variables.
2. **Zero-Closure Compile-Time `using` Cleanup**:
   - Support standard TypeScript `using res = ...` for built-in value cleanup handles (`ScratchMarkGuard`, borrow view guards, temporary `ByteWriter`, profiler scopes).
   - Statically emit symmetric cleanup on normal exit and early `return`/`break` paths in Core IR (semantic traps continue unwinding via runtime reset rules).
3. **Zero-GC Value-Plane Containers & `arena.format`**:
   - `SmallVec<T, Cap>`: inline buffer + `len: u32`; overflow triggers deterministic `r01-t-bounds` trap (never falls back to heap).
   - `FixedMap<K, V, Cap>` and `FixedSet<K, Cap>`: compact open-addressing linear-probing tables with deterministic integer hash (no random seed) and deterministic compact-slot iteration order.
   - `BitSet<N>`: lowered to `[ceil(N/64)]u64` with `popcnt`/`ctz` accelerated set ops and active-bit iteration.
   - `arena.format(fmt, ...args): StringView`: compile-time placeholder/type validation writing UTF-8 directly into `ScratchArena` with `0` GC allocations.

## 2. Red-Line Boundaries

- 100% official TypeScript 7.0.2 syntax & Checker compatibility (`0` custom lexer hacks).
- Zero new disk bytecode opcodes (`TSFGR05B 3.1.0` opcodes `0..195` frozen).
- Pure-value containers never allocate on the GC heap and roll back cleanly via `world.snapshot()`.
- Keep `DISPATCH_TABLE*.run <= 32,768 B`, `0` non-cold `callq`, `0` FMA, `0` unguarded AVX on `x86-64-v2`.

## 3. Acceptance Gates

- Rewrite `vec3d-trs-skinning` and combat HUD workloads using chained methods, swizzles, `using`, `FixedMap`/`SmallVec`, and `arena.format`.
- Disassembly / bytecode inspection confirms zero-allocation instruction parity with hand-written prefix forms (`gcAllocs == 0`).
- `tsfgc test --dual-tier` and `run-aot-diff` pass `200/200` bit-exact `AOT === VM`.
- Go frontend tests (`go test ./internal/tsfg/... ./cmd/tsfg-frontend/...`), Core IR rebuild, `runtime` + `tsfgc` tests, and `eng/ecp-gate.mjs` pass cleanly.

## 4. Verification Log

- **Merged Commits (`ECP: none`, `0` `contracts/**` diff)**:
  - `typescript` `dev`: `6a6a27e7842b33be1510f84ef4940b9b560e3db5` (`--no-ff` merge of `feat/p4-2a` @ `9cfdce618157238739a673eecb650af4d7a0b044`, incl. `p0_p1_features.go` free `fx64Mul`/`fx64Div`/`fx64Sqrt` fix).
  - `tcfg` `dev`: `6422f77b9d680a4e8ab8f6c0a4d32d00fd27a6db` (`--no-ff` merge of `feat/p4-2a-pre` @ `c8f91fc41ae878c808d09bcfa05713a272ce4592`), `a52e237af1532ebb38431e7cb900d28814cd943d` (`--no-ff` merge of `feat/p4-2b` @ `08ea12e654375e06512351b1953bb9887d0b900b`).
- **Integration Fixes Applied During Wave P4-2 Closeout**:
  - `compiler/core-ir/c-abi/core-ir-context.cpp`: wired `lowerP4ArenaFormatAndGuards` (before `lowerDetMathFixedPrngInProgram`) and `lowerP4ValueContainers` (after `lowerDetMathFixedPrngInProgram`), matching `unified-pipeline.cpp` so `tsfg_core_ir.dll` matches `tsfg-core-ir.exe`.
  - `compiler/core-ir/unified/hir-opt-sroa.cpp`: prevented free-function inlining of `p4:m_*` container methods so Release AOT preserves in-place receiver mutation instead of cloning `c = dmg` (fixing Path 1 `SmallVec.readSpan()`).
  - `compiler/core-ir/unified/p4-value-containers.cpp`: treated mutating container calls nested inside compound expressions (such as `return t + dmg.pop()`) as escaping to Path 1 while keeping top-level statements and direct assignment RHS on zero-GC Path 2.
  - `runtime/vm/dispatch-fast-helpers.zig`: mapped `OP_CONST_I32_SS..OP_BIT_XOR_I32_SS` (`213..243`) back to canonical `bc.Op` in `reconstructSlowInst`, eliminating the `--stencil` slow-op `@enumFromInt` panic on static-scalar fused streams.
- **Canonical Build & Sync**:
  - Registered all 5 new `compiler/core-ir/unified/p4-*.{h,cpp}` files in canonical sorted RFC 8785 JCS `eng/build-inputs.json` (`474` entries, `109,184 B`, LF-only).
  - Rebuilt and synced `tsfg-frontend.exe`, `tsfg-prelude.d.ts`, `tsfg_core_ir.dll`, `tsfg-core-ir.exe`, `runtime` (`ReleaseSafe` + `ReleaseFast`), and `tsfgc.exe` (`ALL_HASH_MISMATCH=0` across `20/20` pairs; `LLVMipo` hits `0`).
- **Acceptance & Regression Gates**:
  - `tests/acceptance/p4-2-ergonomics-and-value-containers.test.mjs`: `3/3` passed (`67.76s`) — `vec3d-trs-skinning` chained/swizzle/contextual-literal rewrite matches prefix checksum with `VM === Stencil === AOT` and `gcAllocCount=0`; combat HUD (`using guard = arena.scopeMark()`, `profilerZone`, `SmallVec`, `FixedMap`, `FixedSet`, `BitSet`, `arena.format`) matches `VM === Stencil === AOT` with `627`, `gcAllocCount=0`, `arenaUsedBytes=0`, plus Path 1 `SmallVec.readSpan()` & nested `pop`, deterministic `r01-t-bounds` traps, and 3 compile-time negative rejections (`f64 -> f32`, `arena.format` placeholder mismatch, `r03-scratch-escape`).
  - `tests/devtools/module-graph-and-prelude-parity.test.mjs`: `3/3` passed (`1.36s`).
  - `runtime` `zig build test --summary all`: `17/17` steps succeeded, `2,300/2,300` passed + cached `test-core-runtime` (`45`) = `2,345/2,345` (`0` fail, `0` leaks).
  - `tooling/tsfgc` `zig build test --summary all`: `4/4` steps succeeded, `73/73` passed (`0` fail, `0` leaks).
  - `tests/acceptance/surface/run-aot-diff.mjs`: `200/200 MATCH` (`DIFF 0 / AOT_ERR 0 / VM_ERR 0 / SKIP_REJECT 0`, `116.5s`).
  - Win64 PE ISA check (`runtime-release-fast`): `tsfg-vm.exe` (`620,663` lines) `fma=0, avx=0`; `tsfg_runtime.dll` (`758,278` lines) `fma=0, avx=0`.
  - Worktrees `wt-p4-2a-ts`, `wt-p4-2a-pre`, `wt-p4-2b`, branches `feat/p4-2a`, `feat/p4-2a-pre`, `feat/p4-2b`, and temporary build/cache directories removed cleanly.
