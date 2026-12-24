<!-- SPDX-License-Identifier: MIT -->

# Phase 1: Baseline Anchor, Wave 1 (A+C+B), and Wave 1a (Win64 Tier-6)

## Completed

- **Hotfix `bcfa66de`**: Removed 2 dead post-terminator ops (`StoreOp` + `BranchOp`) after `emitSetTrap(narrowTrap)` in `compiler/core-ir/unified/aot/aot-cast-arith.cpp:366-367`, unblocking MLIR verification on `game-aabb-raycast`, `game-ecs-boids`, and `game-packet-codec`.
- **Baseline verification (`bcfa66de`, Win64 pre-Wave-1a)**:
  - Zig unit tests: `1,161/1,161` (`runtime 1,110/1,110`, `tooling/tsfgc 51/51`, 0 leaks).
  - Redlines 1-4 PASS; R11 `docs/benchmarks.md` preserved (`9,798` B, SHA-256 `10559884f5eb31ea70e3b62ca59a125cde7765e3019953b4aabf4b5d946a795e`).
  - Opt-goals (20 snapshots: 10 AOT + 10 VM): AOT `479` (pre-Wave-1a Win64 `!isWin64` gate), VM `45`.
  - CPU-0 pinned 22-workload baseline: `Orig AVX2 9.821 ms`, `Idio Best 10.502 ms`, `Live C++ O2 0.914 ms` (`11.49x`).
  - Pre-Wave-1a gaps noted: `awfy-mandelbrot` `tsfg-aot-avx2-fastmath` checksum `-1` vs `191`; 5/22 `Idio <= Orig (+10%)` failures (`awfy-bounce`, `clbg-fannkuch-redux`, `clbg-spectral-norm`, `game-aabb-raycast`, `game-ecs-boids`) caused by `!isWin64` disabling Tier-6 fast paths.
- **Wave 1 merge `1c2a7be8`**:
  - Track A (`1ee6aed9`): `RegionArena` (`FastAotHeader +256/+264/+272`), `ext_c8_ids`, Perceus `CompactObj8` in-place reuse, and `runRegionArenaAndPerceusPass` foundation (`+14` runtime unit tests).
  - Track C (`18950591`): Single-pass SwissTable probing, tombstone-free `clearBucketOnDelete`, zero-alloc in-place compaction, `writeEdgeFast`, typed `Array` fast paths, and O(1) `SmallVecLocal`/`arr.sort()` pre-allocation with R01 fuel parity (`+12` runtime unit tests).
  - Track B (`1d05d215`): Closed-world CHA PIC (`CompactObj8`/`CompactObj16` direct `type_id` load, linearly-separable 2-group `icmp ult`, empty-void method merging, `SwitchOp` `default: unreachable`) with exact null-receiver 4-profile parity.
  - Gate: Redlines 1-4 PASS; Zig unit tests `1,187/1,187` (`runtime 1,136/1,136`, `tooling/tsfgc 51/51`, 0 leaks); pushed to `origin/dev`.

## In Progress

- Track D Wave 1a: Win64 Tier-6 unlock (`useLinuxX64FastIntrinsics`, `canUseUnboxedAbi`, `expandLinuxX64InlineRuntimeFastPaths`, `fp-contract=off`, `.windows` `FastAotHeader` comptime assertions).
- Tracks A/B/C Wave 1b/2 development isolated from `aot-llvm-emit.cpp` and `aot-patch-redirect.cpp` until Wave 1a lands.
