<!-- SPDX-License-Identifier: MIT -->

# Phase 2 / Wave P4-2: Language Ergonomics & Zero-GC Value Containers

- **Parent Plan**: [../plan.md](../plan.md)
- **Tracker**: [../progress.md](../progress.md)
- **Contract Gate**: `ECP: none` (`0` diff under `contracts/**`, `TSFGR05B 3.1.0` opcodes `0..195` frozen)
- **Status**: Pending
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

_Pending execution._
