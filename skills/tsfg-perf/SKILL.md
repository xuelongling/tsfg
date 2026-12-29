---
name: tsfg-perf
description: Dual-tier (VM + AOT) performance diagnosis, obligation-driven optimization (--emit-opt-goals), and R01-R07 deterministic sandbox regression gating for tsfg.
---

# tsfg Dual-Tier Performance Optimization Skill

## 1. Non-Negotiable Semantic Invariants (R01-R07)
- **Strict IEEE-754 0-ULP Determinism**: Default `"fp-contract"="off"`, zero implicit FMA on unannotated functions, canonical `+qNaN` (`0x7fc00000` / `0x7ff8000000000000`) on arithmetic outputs while pure moves/loads preserve raw bit patterns.
- **Exact Trap & Fuel Ordering**: Preserve exact trap codes (`r01-t-fuel`, `r01-t-bounds`, `r01-t-span-expired`, `r01-t-divide-zero`, `r01-t-shift-count`, `r01-t-invalid-handle`) and exact post-trap fuel balances (`fuel` and `total_fuel_consumed`).
- **Governed Contract Files**: Never edit `eng/build-inputs.json`, `contracts/*`, or `compiler/core-ir/sources.json` without regenerating governed lockfiles.

## 2. Obligation-Driven Workflow (`--emit-opt-goals`)
1. Emit structured optimization obligations for both tiers before editing passes:
   - AOT: `tsfgc build <entry.ts> --aot-profile release-lto --emit-opt-goals out-aot.json`
   - VM: `tsfg-vm --emit-opt-goals out-vm.json <module.tbc>`
2. Inspect the 7 obligation counters under `summary.byKind`:
   - `NESTED_SHADOW_FRAME`: Eliminate via `mergeNestedShadowFramesInFn`, `eliminateSelfTailRecursionInFn`, and zero-GC leaf sinking.
   - `UNCOALESCED_LOOP_FUEL`: Eliminate via SESE dominated fuel coalescing and `hoistLoopFuelToRegInFn` register countdowns with deferred exit writebacks.
   - `STRICT_NAN_SANITIZE_IN_LOOP`: Eliminate via `TsfgLazyNanCanonPass` dominator-proved finite elision, payload-insensitive loop accumulator sinking, and signed/unsigned exponent-check invariance.
   - `DYNAMIC_ARRAY_KIND_SWITCH` / `BOXED_CALL_FALLBACK`: Eliminate via whole-program monomorphic packing, `CompactObj16` 16-byte headers (`tsfg.all_objs_c16`), and unboxed `__tsfg_ub_*` fast internal ABIs.
   - `VM_COLD_DISPATCH_FALLBACK` / `VM_POLYMORPHIC_REG_WEB`: Eliminate via per-PC web splitting (`predecode-regtypes.zig`), 3-op/2-op `ScratchSpan` superinstructions, and 4-way `sc_epoch`-cached `ScratchSpan` views.

## 3. Single-Core Verification & Regression Gate
- Pin benchmarks to a single core (`taskset -c 0` / `--pin-cpu 0`) and verify all 22 canonical checksums plus Suite 3 `100k x 60` ECS SHA-256 `1d87e2c93df113a535011d1a47b158d095156b7b6e2c5866b928dcf24d1f24b5`.
- Run `node tests/bench/check-regression.mjs` to enforce zero checksum drift, VM `Idio <= Orig` parity, and AOT/VM latency ceilings.
