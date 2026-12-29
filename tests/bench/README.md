<!-- SPDX-License-Identifier: MIT -->

# `tsfg` Cross-Language Benchmark Harness (`tests/bench`)

Authoritative, reproducible dual-baseline benchmark infrastructure comparing **`tsfg-vm`** (pure interpreter baseline) and **`tsfg-aot`** (native AOT baseline, including default strict R01 and opt-in `@fast_math`) against QuickJS, Node.js V8 (`--jitless` and JIT), TypeScript (`tsc` -> V8), Bun JSC, LuaJIT (`-joff` and Trace-JIT), and C++20 (`clang++ -O2 -march=x86-64-v2` and `-O3 -march=native`).

> Latest verified dual-baseline results across all 22 workloads + native specialty suites: [`docs/benchmarks.md`](../../docs/benchmarks.md).
>
> All benchmark sources and scripts live strictly under `tests/bench/` and are excluded from `eng/build-inputs.json`. Build artifacts and reports are written to untracked `out/bench/`.

## Directory Layout

- `tests/bench/env-probe.mjs` — Probes host CPU/OS/glibc and all 18 runtime targets (reads `<workspace>/.scratch/bench-env.json` or `TSFG_BENCH_ENV`, with automatic fallback discovery, `TSFG_CORE_IR_LIB` and `TSFG_LOCKED_ZIG` propagation, automatic `tsfg-vm --no-fuel`/`--stencil`/`--pin-cpu` capability detection, target-group aliases `vm`/`vm-core`/`aot`/`cpp`/`js`/`lua`/`ext`/`non-vm`/`non-aot` via `expandTargetSelection`, and scoped probing when `--targets` narrows the active set).
- `tests/bench/run-cross-bench.mjs` — Orchestrator running Phase 1 unpinned multi-core compilation followed by Phase 2 CPU-locked (`--cpu-lock`, stale dead-PID recovery) single-core pinned measurement, supporting `--include-native-extra` (appends 100k ECS SoA, 7-mode C11 Host-ABI, and 3D `vec3d-trs-skinning` suites), `--prefer-idiomatic-js` (runs native idiomatic `*-typed.js` siblings such as `awfy-json-typed.js` and `game-aabb-raycast-typed.js` instead of `ts-compat.ts` polyfills for JS targets, avoiding duplicate `-typed` variant rows), `--reuse-build` sidecar artifact caching (`.benchmeta.json`), `--targets` group aliases and exclusions (e.g. `vm,-tsfg-vm-pgo`), `--baseline-cache <report.json[,...]>`, target-column deep `--merge` (with cross-runtime Checksum re-verification), adaptive slow-workload budgets (`--max-sample-ms`), explicit `TIMEOUT` classification (`--timeout-ms` / `--allow-timeouts`), raw JSON output, and dual independent Markdown tables.
- `tests/bench/check-regression.mjs` — Compares historical `--baseline` vs `--candidate` reports for 100% checksum identity and statistically non-overlapping 95% CI speedups/regressions, and enforces `--assert-idiomatic-le-orig` (`--orig` vs `--idiomatic`, `--idiomatic-tolerance-pct`) so idiomatic `tsfg` features (`@value`, `StringView`, `ScratchSpan`, `Vec2f..Mat4f`, typed `Map`/`Set`) never regress against JS-compatible `suites/`.
- `tests/bench/shims/` — Language-specific timing harnesses, CPU affinity helpers, and `ts-compat.ts` same-source compatibility prelude:
  - `pin-cpu-win32.c` + `pin-cpu.mjs` — Cross-platform per-process CPU affinity launcher (`CREATE_SUSPENDED` + `SetProcessAffinityMask` + kill-on-close Job Object on Windows; `taskset -c` on Linux) plus automatic parent affinity restoration (`--unpin-pid`) when an outer shell narrowed `node.exe` to a single core.
  - `ts-compat.ts` — Prepended by the harness when compiling `.ts` suites with standard `tsc`; never imported directly by `.ts` suites.
  - `harness-tsfg.mjs` — Adapter for `tsfg-vm-norm`, `tsfg-vm-unfused`, `tsfg-vm-pgo`, `tsfg-vm-nofuel`, `tsfg-vm-fast` (`ReleaseFast` + `--no-fuel`), `tsfg-vm-stencil` (opt-in `W^X` Tier-0.5 `--stencil`), `tsfg-aot-v2`, `tsfg-aot-avx2`, and `tsfg-aot-avx2-fastmath` (automatic function-level `@fast_math` comparison column; allows expected FP-contraction checksum divergence while still checking exit code and traps).
  - `harness-node.mjs` — High-precision `hrtime.bigint` runner for Node.js (`v8-jit`, `ts-v8-jit`, `v8-jitless`) and Bun (`jsc-jit`).
  - `harness-qjs.js` — QuickJS ES-module runner (`qjs --std -m`).
  - `harness-luajit.lua` — LuaJIT FFI `CLOCK_MONOTONIC` runner (`luajit` and `luajit -joff`).
  - `harness-cpp.hpp` — Header-only C++20 `steady_clock` runner (`TSFG_BENCH_MAIN(fn)`).
- `tests/bench/suites/{awfy,clbg,game}/` — 22 JS-intersection same-source cross-language workloads (AWFY 14 + CLBG 3 + Game 5, plus comparative `game-ecs-boids-typed.js` and C11 `game-host-c-abi.c`).
- `tests/bench/suites-tsfg/{awfy,clbg,game}/` — Complete 22/22 `tsfg`-idiomatic workloads (plus 23rd `vec3d-trs-skinning` under `native-extra/`) exercising `withScratch` / `ScratchSpan<T>`, `Vec2f..Mat4f` SIMD math, immutable `@value` structs, typed reference/scalar `Map<K,V>` & `Set<K>`, `ByteWriter`/`ByteReader`, and `StringView` with identical deterministic checksums, alongside idiomatic external comparison files (`awfy-json-typed.js`, `game-aabb-raycast-typed.js`, `game-host-c-abi.lua`).
- `tests/bench/suites-ablation/{awfy,game}/` — Packed scalar array (`f64[]` / `f32[]`) SoA ablation workloads (`awfy-nbody`, `game-aabb-raycast`).
- `tests/bench/native-extra/` — Native specialty suites, cross-language specialty orchestrator, and latest verified JSON summaries:
  - `run-cross-specialty.mjs` — Unified CPU-0 pinned cross-language runner across all 5 specialty workloads: `vec3d-trs-skinning`, `ecs-100k-soa`, `host-vec4-pingpong`, `spatial-grid-100k`, and `snapshot-cow-100k` (`--only`, `--repeats`, `--warmup`, `--iters`, `--pin-cpu`, `--out-json`, `--build-dir`, `--smoke`).
  - `systems.ts` + `s10_harness.zig` + `ecs_ref.{cpp,lua}` + `ecs_tbl.lua` + `ecs-100k-soa.mjs` + `ecs_s10_results.json` — 100,000-entity × 60-frame `@component + @system` ECS SoA benchmark (0-ULP strict IEEE-754 SHA-256 verification and opt-in `@fast_math` AVX2 FMA benchmark).
  - `host_all.c` + `host_bindgen.h` + `host_abi_results.json` — 7-mode C11 Host-ABI interop benchmark (`cpp-virt`, `tsfg_module_call`, `tsfgc bindgen --exports`, and `tsfg_module_eval_i32` across VM `.tbc` and hot-loaded AOT `.so`).
  - `vec4-host-dll.c` + `host-vec4-pingpong-ref.cpp` + `host-vec4-pingpong.lua` + `host-vec4-pingpong-{bun,node}.mjs` — 100,000-call cross-boundary host ping-pong benchmark (`direct-dll-fnptr`, `luajit-ffi-dlopen`, `bun-ffi-dlopen`, Node `js-callback-fallback` when `node_api.h` is unavailable, and `tsfg-cross-tier`).
  - `vec3d-trs-skinning.ts` + `vec3d-trs-ref.cpp` + `vec3d_trs_ref.cpp` + `vec3d-trs-skinning.lua` + `vec3d-trs-idiom.mjs` + `vec3d_trs_results.json` — 64-step × 1,024-joint (65,536 joint transforms) 3D `Vec3f` + `Quatf` + `Mat4f` hierarchy TRS skinning benchmark (`chk = 1023377803`, `gcAllocs = 0`, `vecStoreAllocs = 0`; notes `-73418614` `f64`/FMA delta on LuaJIT).
  - `spatial-grid-bench.zig` + `spatial-grid-ref.{cpp,lua,mjs}` — 100,000-point `256×256` counting-sort rebuild + 1,000 `queryRadius(12.0)` benchmark (`661,683` exact hits; `sort+unique` in C++/JS, `O(1) seen_stamp` in LuaJIT, native `rt.ecs.spatial_grid` in Zig).
  - `snapshot-cow-bench.zig` + `snapshot-cow-ref.{cpp,lua,mjs}` — 100,000-entity × 600-frame snapshot ring-buffer (`cap=64`) benchmark (`chk = -3702784`; `pureCow`/`cow1Chunk`/`cow4096Page` vs `fullCopy`/`cow4096Page`).
  - `ecs-fragmented-sub32` & `cross-tier-vec-pingpong` — Sub-32 archetype `Tile-SIMD` integration guardrail and 100k-call unboxed `VM <-> AOT` `fnSemanticHash` bridge microbenchmark (`25.127 ns`/call, `0` boxings, `95%/5%` hybrid ratio).
- `tests/bench/dascript/` — **`daScript v0.6.5` (`daslang`) benchmark suite (`run-dascript-bench.mjs` + 26 `.das` workloads)**: covers `HPC-9`, `vec3d-trs-skinning`, `ecs-100k-soa`, `spatial-grid-100k`, `snapshot-cow-100k`, and 13 `OOP`/macro workloads (incl. `awfy-cd`, `awfy-havlak`) running in pure `SimNode` interpreter mode (`-DDAS_LLVM_DISABLED=ON`, `-no-module-cache`, exact checksum verification).

## Benchmark File Contract

1. **`.ts` (same-source for `tsfg` and `tsc`/JS runtimes)**:
   - Line 1: `// SPDX-License-Identifier: MIT`
   - Optional metadata comments: `@bench-id`, `@bench-suite`, `@bench-default-inner`, `@bench-fuel`, `@bench-expected-checksum`.
   - Must NOT import `ts-compat.ts`.
   - Must export `export function main(inner: i32): i32` returning a deterministic signed 32-bit integer checksum.
   - Standalone `tsfg`-only decorators (`@no_gc`, `@no_alloc`, `@no_host_io`, `@fast_math`, `@fastMath`, `@value`, `@component`, `@system`, `@abi`) must appear on their own line immediately above the target declaration.
2. **`.cpp`**:
   - `#include "../../shims/harness-cpp.hpp"`
   - Define `int32_t bench_main(int32_t inner)` and invoke `TSFG_BENCH_MAIN(bench_main)`.
3. **`.lua`**:
   - Return a module table `{ main = function(inner) ... return bit.tobit(checksum) end }`.

## CLI Usage

```bash
# 1. Probe hardware & 18-target runtime matrix (checks tsfg-vm --no-fuel, --stencil, --pin-cpu & TSFG_LOCKED_ZIG)
node tests/bench/env-probe.mjs --strict

# 2. Capture external engine baseline once (pass --pin-cpu 0 directly; NEVER wrap node in taskset or ProcessorAffinity=1)
node tests/bench/run-cross-bench.mjs --suites-dir tests/bench/suites-tsfg --targets ext --repeats 3 --warmup 2 --iters 9 --min-ms 120 --max-sample-ms 2500 --pin-cpu 0 --allow-timeouts --out-dir out/bench/ext-cache

# 3. Run VM-only changes (multi-core compile, CPU-0 locked measurement) and deep-merge with cached external baselines
node tests/bench/run-cross-bench.mjs --suites-dir tests/bench/suites-tsfg --targets vm --baseline-cache out/bench/ext-cache/baseline-report.json --repeats 3 --warmup 2 --iters 9 --min-ms 120 --max-sample-ms 2500 --pin-cpu 0 --reuse-build --out-dir out/bench/idiomatic

# 4. Track-local tuning subset (fast iteration with --reuse-build and vm-core target group)
node tests/bench/run-cross-bench.mjs \
  --suites-dir tests/bench/suites-tsfg --filter awfy-cd,awfy-json,awfy-mandelbrot,game-aabb-raycast \
  --targets vm-core,tsfg-aot-v2,tsfg-aot-avx2,tsfg-aot-avx2-fastmath,cpp-o2-v2 \
  --repeats 3 --min-ms 80 --reuse-build --pin-cpu 0

# 5. Deep-merge disjoint target-column reports manually (re-verifies cross-runtime checksums)
node tests/bench/run-cross-bench.mjs \
  --merge out/bench/vm/baseline-report.json,out/bench/ext-cache/baseline-report.json \
  --out-dir out/bench/merged

# 6. Anti-feature-regression gate (asserts 22/22 idiomatic benchmarks never regress vs JS-compatible suites)
node tests/bench/check-regression.mjs \
  --orig out/bench/orig/baseline-report.json \
  --idiomatic out/bench/idiomatic/baseline-report.json \
  --targets tsfg-aot-v2,tsfg-aot-avx2 \
  --assert-idiomatic-le-orig \
  --idiomatic-tolerance-pct 10

# 7. Historical baseline vs candidate regression gate
node tests/bench/check-regression.mjs \
  --baseline out/bench/orig/baseline-report.json \
  --candidate out/bench/idiomatic/baseline-report.json \
  --targets tsfg-vm-norm,tsfg-vm-fast,tsfg-aot-v2,tsfg-aot-avx2 \
  --threshold-pct 5
# 8. Idiomatic JS external fill (replaces ts-compat StringView polyfills with *-typed.js siblings)
node tests/bench/run-cross-bench.mjs \
  --suites-dir tests/bench/suites-tsfg --filter awfy-json,game-aabb-raycast,game-ecs-boids,game-host-c-abi \
  --targets ext --prefer-idiomatic-js --repeats 7 --warmup 3 --iters 15 --min-ms 200 --pin-cpu 0

# 9. Cross-language 5-specialty suite & daScript v0.6.5 pure SimNode interpreter suite
node tests/bench/native-extra/run-cross-specialty.mjs --repeats 5 --warmup 2 --iters 7 --pin-cpu 0 --out-json out/bench/specialty.json
node tests/bench/dascript/run-dascript-bench.mjs --repeats 5 --warmup 3 --iters 5 --pin-cpu 0 --out-json out/bench/dascript.json
```

## Outputs (`out/bench/`)

- `baseline-report.json` — Complete structured raw data (hardware, tool versions, per-target compile/load/first-iter/median/P95/95% CI/CoV/RSS/GC/Mops/checksums, plus `nativeExtra` when `--include-native-extra` is enabled).
- `table-1-vm-baseline.md` — **Table I**: `tsfg-vm` Interpreter Baseline Matrix + relative ratios + internal overhead attribution (`Unfused->Fused`, `Fused->PGO`, `Fuel` via `--no-fuel`, `ReleaseSafe->ReleaseFast`, `Mops/s`, per-iteration `GC Allocs`).
- `table-2-aot-baseline.md` — **Table II**: `tsfg-aot` Native AOT Baseline Matrix anchored at `cpp-o2-v2 = 1.00x`, covering steady-state median/P95/95% CI, opt-in `@fast_math` column, and cold `compile/load + iter1` latency.
- `baseline-report.md` — Combined executive report with hardware header, checksum oracle verdict, Table I, and Table II.
