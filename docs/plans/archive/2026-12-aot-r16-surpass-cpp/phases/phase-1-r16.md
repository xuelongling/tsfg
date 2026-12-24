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

## Completed (Waves 1a–7, Archived at `f7b6b03e`)

- **Wave 1a (`c10f96b6`)**: Win64 Tier-6 unlock (`fp-contract=off`, `.windows` `FastAotHeader` comptime assertions) -> `1.295 ms / 1.47x` (`aotTotal: 479 -> 1`).
- **Waves 2–4 (`c536b1d5`, `39f521c1`, `3345e7d3`, `0fceae21`, `2a05680e`, `08d67fc8`, `a85c7825`)**: Subclass layouts, TBAA, post-SROA inliner, `X86_64_SysV`, `/STACK:8388608`, SwissTable multi-probe, `.rodata` ASCII/empty singletons, `RegionArena`/`Perceus` activation -> `0.963 ms / 1.081x`, `aotTotal: 0`, `1,211/1,211` Zig tests.
- **Wave 5 (`0cbe586c`, `ceee7536`, `0e0d5b5d`)**: Dead packed value-tag elim + `retOnlyAggs` leaf `statusMask` fix, const PHI/Select SCC folding, `80B` `RBNode` region admission, packed-array header hoisting, `IntCondAddRed` 8-wide AVX2 (`awfy-bounce 0.047 ms`), `hdrCostPhi` + `fuelBB = S` (`clbg-spectral-norm 1.355 ms`) -> **`0.845 ms / 0.954x`** (surpasses C++20 `-O2`).
- **Wave 6 (`25cec73e`, `8cdd866e`)**: Inline WB `(flags & 0x09) != 0x01` + `PreserveMost` `__tsfg_wb_child_is_old`, `allocSet`/`allocPackedArray` alignment + bounded wrapper fallback (`awfy-havlak 217.4 ms`), `"tsfg_cls_dom"` + alloc-free loop field promotion, `.hanoi_fast` (`awfy-towers 0.122 ms`), `.rf_nb` (`awfy-queens 0.156 ms`), `RegionChunk.detached_limit` sentinel + `fn_45.len` (`awfy-cd gcDelta 1`, `0.235 ms`), pure self-TRE (`awfy-list 0.285 ms`) -> `0.746 ms / 0.840x`.
- **Wave 7 FINAL (`fa1704e9`, `572461d7`, `73946b49`, `49b18196`, `f7b6b03e`)**: Outer-loop Sieve hoist (`awfy-sieve 0.093 ms`), `major_marking_active` untagged dedup + `mark == 0` entry specialization (`.mark_slow`), small constant fuel-loop unroller + cold `tsfg_rt_record_aot_frame` pad splitting, and `cloneFuelFreeFastLoopInFn` (`awfy-richards 0.612 ms / 1.300x`) -> **`0.727 ms / 0.820x`** (`0.825x` strict-chk, `0.850x` `avx2` alone, **`0/22 > 1.35x`**, max `1.311x`).
- **Final Verification (`f7b6b03e`)**: `1,211/1,211` Zig tests (`0` leaks), `22/22` 4-profile gates (incl. `dev-hotreload`, `FMA=0`, `0` `CompactObj8` `0x98`), `22/22` `--gc-stress` (plus `awfy-cd --args 1000` `gcDelta=17,584` and `awfy-deltablue --args 500` `gcDelta=1,531`), `22/22` `Idio <= Orig (+10%)`, `20/20` `--assert-opt-goals` (`aotTotal: 0`, `vmTotal: 45`), Redlines 1–5 PASS.
