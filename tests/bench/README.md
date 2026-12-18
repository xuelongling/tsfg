<!-- SPDX-License-Identifier: MIT -->

# `tsfg` Cross-Language Benchmark Harness (`tests/bench`)

Authoritative, reproducible dual-baseline benchmark infrastructure comparing **`tsfg-vm`** (pure interpreter baseline) and **`tsfg-aot`** (native AOT baseline) against QuickJS, Node.js V8 (`--jitless` and JIT), TypeScript (`tsc` -> V8), Bun JSC, LuaJIT (`-joff` and Trace-JIT), and C++20 (`clang++ -O2 -march=x86-64-v2` and `-O3 -march=native`).

> Latest verified dual-baseline results across all 22 workloads: [`docs/benchmarks.md`](../../docs/benchmarks.md).
>
> All benchmark sources and scripts live strictly under `tests/bench/` and are excluded from `eng/build-inputs.json`. Build artifacts and reports are written to untracked `out/bench/`.

## Directory Layout

- `tests/bench/env-probe.mjs` — Probes host CPU/OS/glibc and all 16 runtime targets (reads `<workspace>/.scratch/bench-env.json` or `TSFG_BENCH_ENV`, with automatic fallback discovery, `TSFG_CORE_IR_LIB` propagation, and automatic `tsfg-vm --no-fuel` capability detection).
- `tests/bench/run-cross-bench.mjs` — Orchestrator running all suites across all available runtimes, supporting adaptive slow-workload budgets (`--max-sample-ms`), explicit `TIMEOUT` classification (`--timeout-ms` / `--allow-timeouts`), sequential batch merging (`--merge`), strict cross-runtime checksum equality (`CHECKSUM_MISMATCH` fails closed with exit 3), raw JSON output, and dual independent Markdown tables.
- `tests/bench/check-regression.mjs` — Compares a baseline and candidate `baseline-report.json` for 100% checksum identity and statistically non-overlapping 95% CI speedups/regressions.
- `tests/bench/shims/` — Language-specific timing harnesses and `ts-compat.ts` same-source compatibility prelude:
  - `ts-compat.ts` — Prepended by the harness when compiling `.ts` suites with standard `tsc`; never imported directly by `.ts` suites.
  - `harness-tsfg.mjs` — Adapter for `tsfg-vm-norm`, `tsfg-vm-unfused`, `tsfg-vm-pgo`, `tsfg-vm-nofuel` (uses native `--no-fuel` flag when supported), `tsfg-vm-fast` (`ReleaseFast` + `--no-fuel`), `tsfg-aot-v2`, and `tsfg-aot-avx2`.
  - `harness-node.mjs` — High-precision `hrtime.bigint` runner for Node.js (`v8-jit`, `ts-v8-jit`, `v8-jitless`) and Bun (`jsc-jit`).
  - `harness-qjs.js` — QuickJS ES-module runner (`qjs --std -m`).
  - `harness-luajit.lua` — LuaJIT FFI `CLOCK_MONOTONIC` runner (`luajit` and `luajit -joff`).
  - `harness-cpp.hpp` — Header-only C++20 `steady_clock` runner (`TSFG_BENCH_MAIN(fn)`).
- `tests/bench/suites/{awfy,clbg,game}/` — 22 JS-intersection same-source cross-language workloads (AWFY 14 + CLBG 3 + Game 5, plus comparative `game-ecs-boids-typed.js` and C11 `game-host-c-abi.c`).
- `tests/bench/suites-tsfg/{awfy,clbg,game}/` — 22 `tsfg`-idiomatic workloads exercising `withScratch` / `ScratchSpan<T>`, `Vec2f` SIMD math, `@value` structs, `ByteWriter`/`ByteReader`, and `StringView` with identical deterministic checksums.
- `tests/bench/suites-ablation/{awfy,game}/` — Packed scalar array (`f64[]` / `f32[]`) SoA ablation workloads (`awfy-nbody`, `game-aabb-raycast`).
- `tests/bench/native-extra/` — Native specialty suites and latest verified JSON summaries:
  - `systems.ts` + `s10_harness.zig` + `ecs_s10_results.json` — 100,000-entity × 60-frame `@component + @system` ECS SoA benchmark (0-ULP strict IEEE-754 SHA-256 verification and opt-in `@fast_math` AVX2 FMA benchmark).
  - `host_all.c` + `host_bindgen.h` + `host_abi_results.json` — 7-mode C11 Host-ABI interop benchmark (`cpp-virt`, `tsfg_module_call`, `tsfgc bindgen --exports`, and `tsfg_module_eval_i32` across VM `.tbc` and hot-loaded AOT `.so`).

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
# 1. Probe hardware & 16-target runtime matrix (checks tsfg-vm --no-fuel support)
node tests/bench/env-probe.mjs --strict

# 2. Run full cross-language dual-baseline suite (all 22 benchmarks)
node tests/bench/run-cross-bench.mjs --suite all --repeats 3 --warmup 3 --iters 15 --min-ms 200 --max-sample-ms 25000

# 3. Run a filtered subset on specific targets (with optional CPU pinning / perf stat)
node tests/bench/run-cross-bench.mjs \
  --suite awfy --filter awfy-sieve,awfy-bounce \
  --targets tsfg-vm-norm,tsfg-vm-nofuel,tsfg-vm-fast,tsfg-aot-v2,quickjs,v8-jit,cpp-o2-v2 \
  --pin-cpu 0

# 4. Run sequential batches with explicit timeout budget and merge into one combined report
node tests/bench/run-cross-bench.mjs --suite awfy --repeats 3 --max-sample-ms 4000 --timeout-ms 90000 --out-dir out/bench/b-awfy
node tests/bench/run-cross-bench.mjs --suite clbg,game --repeats 3 --max-sample-ms 4000 --timeout-ms 90000 --out-dir out/bench/b-cg
node tests/bench/run-cross-bench.mjs \
  --merge out/bench/b-awfy/baseline-report.json,out/bench/b-cg/baseline-report.json \
  --out-dir out/bench/merged

# 5. Record TIMEOUT cells explicitly without masking crashes or CHECKSUM_MISMATCH (exit 3)
node tests/bench/run-cross-bench.mjs --suite all --timeout-ms 90000 --allow-timeouts

# 6. Regression gate comparing historical baseline against candidate (fails non-zero on checksum mismatch or >threshold regression)
node tests/bench/check-regression.mjs \
  --baseline out/bench/phase1-baseline.json \
  --candidate out/bench/phase3-final.json \
  --targets tsfg-vm-norm,tsfg-vm-fast,tsfg-aot-v2,tsfg-aot-avx2 \
  --threshold-pct 5
```

## Outputs (`out/bench/`)

- `baseline-report.json` — Complete structured raw data (hardware, tool versions, per-target compile/load/first-iter/median/P95/95% CI/CoV/RSS/GC/Mops/checksums).
- `table-1-vm-baseline.md` — **Table I**: `tsfg-vm` Interpreter Baseline Matrix + relative ratios + internal overhead attribution (`Unfused->Fused`, `Fused->PGO`, `Fuel` via `--no-fuel`, `ReleaseSafe->ReleaseFast`, `Mops/s`, per-iteration `GC Allocs`).
- `table-2-aot-baseline.md` — **Table II**: `tsfg-aot` Native AOT Baseline Matrix anchored at `cpp-o2-v2 = 1.00x`, covering both steady-state median/P95/95% CI and cold `compile/load + iter1` latency.
- `baseline-report.md` — Combined executive report with hardware header, checksum oracle verdict, Table I, and Table II.
