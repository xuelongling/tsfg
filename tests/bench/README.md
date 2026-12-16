<!-- SPDX-License-Identifier: MIT -->

# `tsfg` Cross-Language Benchmark Harness (`tests/bench`)

Authoritative, reproducible dual-baseline benchmark infrastructure comparing **`tsfg-vm`** (pure interpreter baseline) and **`tsfg-aot`** (native AOT baseline) against QuickJS, Node.js V8 (`--jitless` and JIT), TypeScript (`tsc` -> V8), Bun JSC, LuaJIT (`-joff` and Trace-JIT), and C++20 (`clang++ -O2 -march=x86-64-v2` and `-O3 -march=native`).

> All benchmark sources and scripts live strictly under `tests/bench/` and are excluded from `eng/build-inputs.json`. Build artifacts and reports are written to untracked `out/bench/`.

## Directory Layout

- `tests/bench/env-probe.mjs` — Probes host CPU/OS/glibc and all 16 runtime targets (reads `<workspace>/.scratch/bench-env.json` or `TSFG_BENCH_ENV`, with automatic fallback discovery).
- `tests/bench/run-cross-bench.mjs` — Orchestrator running all suites across all available runtimes, enforcing strict cross-runtime checksum equality (`CHECKSUM_MISMATCH` fails closed), and rendering dual baseline reports.
- `tests/bench/check-regression.mjs` — Compares two `baseline-report.json` snapshots for checksum identity and statistically significant speedups/regressions.
- `tests/bench/shims/` — Language-specific timing harnesses and `ts-compat.ts` same-source compatibility prelude:
  - `ts-compat.ts` — Prepended by the harness when compiling `.ts` suites with standard `tsc`; never imported directly by `.ts` suites.
  - `harness-tsfg.mjs` — Adapter for `tsfg-vm-norm`, `tsfg-vm-unfused`, `tsfg-vm-pgo`, `tsfg-vm-nofuel`, `tsfg-vm-fast`, `tsfg-aot-v2`, `tsfg-aot-avx2`.
  - `harness-node.mjs` — High-precision `hrtime.bigint` runner for Node.js (`v8-jit`, `ts-v8-jit`, `v8-jitless`) and Bun (`jsc-jit`).
  - `harness-qjs.js` — QuickJS ES-module runner (`qjs --std -m`).
  - `harness-luajit.lua` — LuaJIT FFI `CLOCK_MONOTONIC` runner (`luajit` and `luajit -joff`).
  - `harness-cpp.hpp` — Header-only C++20 `steady_clock` runner (`TSFG_BENCH_MAIN(fn)`).
- `tests/bench/suites/{awfy,clbg,game}/` — 22 deterministic cross-language workloads (AWFY 14 + CLBG 3 + Game 5).

## Benchmark File Contract

1. **`.ts` (same-source for `tsfg` and `tsc`/JS runtimes)**:
   - Line 1: `// SPDX-License-Identifier: MIT`
   - Optional metadata comments: `@bench-id`, `@bench-suite`, `@bench-default-inner`, `@bench-fuel`, `@bench-expected-checksum`.
   - Must NOT import `ts-compat.ts`.
   - Must export `export function main(inner: i32): i32` returning a deterministic signed 32-bit integer checksum.
   - Standalone `tsfg`-only decorators (`@no_gc`, `@no_alloc`, `@no_host_io`, `@value`, `@component`, `@abi`) must appear on their own line immediately above the target declaration.
2. **`.cpp`**:
   - `#include "../../shims/harness-cpp.hpp"`
   - Define `int32_t bench_main(int32_t inner)` and invoke `TSFG_BENCH_MAIN(bench_main)`.
3. **`.lua`**:
   - Return a module table `{ main = function(inner) ... return bit.tobit(checksum) end }`.

## CLI Usage

```bash
# 1. Probe hardware & runtime matrix
node tests/bench/env-probe.mjs

# 2. Run full cross-language dual-baseline suite (all 22 benchmarks)
node tests/bench/run-cross-bench.mjs --suite all --repeats 3 --iters 15 --min-ms 200

# 3. Run a filtered subset on specific targets
node tests/bench/run-cross-bench.mjs --suite awfy --filter awfy-sieve,awfy-bounce --targets tsfg-vm-norm,tsfg-aot-v2,quickjs,v8-jit,cpp-o2-v2

# 4. Pin to a single CPU core and capture perf stat counters
node tests/bench/run-cross-bench.mjs --suite all --repeats 5 --pin-cpu 0 --perf-stat

# 5. Tune adaptive slow-workload budget or merge sequential batch reports
node tests/bench/run-cross-bench.mjs --suite all --repeats 3 --iters 15 --min-ms 200 --max-sample-ms 25000 --allow-timeouts
node tests/bench/run-cross-bench.mjs --merge out/bench/b1.json,out/bench/b2.json --out-dir out/bench --allow-timeouts

# 6. Check regression between baseline and candidate JSON reports
node tests/bench/check-regression.mjs \
  --baseline out/bench/phase1-baseline.json \
  --candidate out/bench/baseline-report.json \
  --threshold-pct 5
```

## Outputs (`out/bench/`)

- `baseline-report.json` — Complete structured raw data (hardware, tool versions, per-target compile/load/first-iter/median/P95/95% CI/CoV/RSS/GC/Mops/checksums).
- `table-1-vm-baseline.md` — **Table I**: `tsfg-vm` Interpreter Baseline Matrix + relative ratios + internal overhead attribution (`Unfused->Fused`, `Fused->PGO`, `Fuel`, `ReleaseSafe->ReleaseFast`, `Mops/s`).
- `table-2-aot-baseline.md` — **Table II**: `tsfg-aot` Native AOT Baseline Matrix anchored at `cpp-o2-v2 = 1.00x`, covering both steady-state median/P95/95% CI and cold `compile/load + iter1` latency.
- `baseline-report.md` — Combined executive report with hardware header, checksum oracle verdict, Table I, and Table II.
