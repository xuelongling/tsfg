<!-- SPDX-License-Identifier: MIT -->

# `tsfg` Cross-Language Benchmarks

Authoritative dual-baseline performance results for **`tsfg-vm`** (pure-Zig predecoded bytecode interpreter, zero JIT) and **`tsfg-aot`** (MLIR/LLVM native AOT, strict zero-FMA IEEE-754) across **22 deterministic workloads** (**AreWeFastYet** full 14-benchmark suite + **CLBG** 3 numerical/GC kernels + **5 Game Compute / Host-ABI** workloads) against **QuickJS**, **Node.js V8** (`--jitless` and JIT), **TypeScript** (`tsc` -> V8), **Bun JSC**, **LuaJIT** (`-joff` and Trace-JIT), and **C++20** (`clang++ -O2 -march=x86-64-v2` and `-O3 -march=native`).

- **Harness & Reproduction Guide**: [`tests/bench/README.md`](../tests/bench/README.md)
- **Optimization Spec & Evolution Log**: [`docs/spec/vm-perf-and-cross-lang-bench.md`](spec/vm-perf-and-cross-lang-bench.md) · [Phase 4 Whitepaper Archive](plans/archive/2026-12-vm-perf-and-cross-bench/phases/phase-4-regression-gates-and-whitepaper.md)

---

## Test Environment & Methodology

- **Host**: `Intel(R) Xeon(R) CPU @ 2.30GHz` (4 logical cores, `sse4_2 / avx / avx2 / fma / bmi2 / popcnt`), Ubuntu 24.04 Linux x64 (`glibc 2.39`).
- **Toolchains**: `tsfg` (`dev` @ `40b457e2`, Zig `0.16.0`, LLVM/MLIR `22.1.6`), Clang `18.1.3`, Node.js `v22.23.5`, TypeScript `5.9.2`, Bun `1.2.14`, QuickJS (post-2025-09-13, `-O2`), LuaJIT `2.1.1703358377`.
- **Protocol**: Every `.ts` workload is compiled from the **same source** for both `tsfg` and `tsc`/JS runtimes (via [`tests/bench/shims/ts-compat.ts`](../tests/bench/shims/ts-compat.ts)), with 1:1 semantic mirrors in C++20 and LuaJIT. Every measurement uses `3` independent process repeats, `>= 15` steady-state iterations (`>= 200 ms` window), dynamic CLI scale arguments (anti-DCE), and strict cross-runtime checksum verification (**0 mismatches, 0 timeouts** across all 22 workloads).

---

## Executive Highlights

| Metric / Suite | `tsfg-vm-norm` (`ReleaseSafe` + `Fuel`) | `tsfg-vm-fast` (`ReleaseFast`, no fuel) | `QuickJS` (`-O2`) | `V8 --jitless` (Ignition) | `LuaJIT -joff` | `tsfg-aot-v2` (`-O2`, `x86-64-v2`) | `clang++ -O2` (`x86-64-v2`) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Game Suite (5, GeoMean)** | **76.56 ms** (`0.53x` QJS) | **71.31 ms** | 148.5 ms | 130.0 ms | 90.35 ms | **41.29 ms** | 0.959 ms |
| **CLBG Suite (3, GeoMean)** | **74.27 ms** (`0.95x` QJS) | **66.89 ms** | 78.11 ms | 53.27 ms | 18.99 ms | **42.53 ms** | 1.84 ms |
| **AWFY Micro (9, GeoMean)** | 84.72 ms | 76.61 ms | 53.69 ms | 34.52 ms | 17.31 ms | 48.73 ms | 0.811 ms |
| **AWFY Macro (5, GeoMean)** | 99.78 ms | 83.92 ms | 62.27 ms | 30.30 ms | 24.71 ms | 64.20 ms | 1.09 ms |
| **Overall 22-Bench GeoMean** | **84.40 ms** (`1.15x` QJS) | **75.54 ms** (`1.03x` QJS) | 73.24 ms | 47.84 ms | 26.15 ms | **49.04 ms** | 1.01 ms |

- **Game & Numerical Interpreter Lead**: Under full `ReleaseSafe` safety checks and deterministic `Fuel` metering, `tsfg-vm-norm` **beats both QuickJS (`1.89x` faster) and V8 Ignition `--jitless` (`1.67x` faster) on all 5/5 Game workloads**, beats QuickJS on CLBG (`1.05x`), beats QuickJS on **10/22** workloads overall, and beats V8 `--jitless` on **9/22** workloads.
- **Negligible Safety & Sandboxing Overhead**: Registerized `Fuel` metering adds only **`1.0%`** overall (`84.40 -> 83.53 ms`), and `ReleaseSafe -> ReleaseFast` safety checks add only **`10.5%`** (`84.40 -> 75.54 ms`). Peak VM bytecode throughput reaches **`254.9 Mops/s`** (`awfy-sieve`).
- **Low-Latency Host C-ABI**: On 50,000 `Host <-> Script` calls plus an 8 KiB zero-copy `Array<u8>` command buffer ([`game-host-c-abi.c`](../tests/bench/suites/game/game-host-c-abi.c)), `tsfg-aot` (`.so` hot-module) runs in **`6.60 ms`** — **`1.57x` faster than QuickJS C-API (`10.33 ms`)** — while `tsfg-vm` runs in `36.68 ms` (`cpp-virt` baseline: `0.126 ms`).
- **Fast Cold Compile + First-Frame Latency**: On standalone single-file kernels (`awfy-sieve`, `awfy-mandelbrot`, `clbg-binary-trees`, `game-aabb-raycast`, `game-ecs-boids`), `tsfgc aot` cold compile + first iteration is **`1.3x–4.3x` faster than `tsc + V8`** and **`3x–9x` faster than `clang++ -O2`**, with zero JIT warmup jitter once compiled.

---

## Table I — `tsfg-vm` Interpreter Baseline (Median Steady-State, ms — Lower Is Faster)

| Benchmark | Inner | Checksum | `tsfg-vm-norm` | `tsfg-vm-unfused` | `tsfg-vm-nofuel` | `tsfg-vm-fast` | `quickjs` | `v8-jitless` | `luajit-interp` | `v8-jit` | `ts-v8-jit` | `jsc-jit` | `luajit-jit` | `tsfg-aot-v2` | `cpp-o2-v2` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-deltablue` | 100 | `227449` | 11.42 | 19.88 | 11.28 | 10.18 | 7.64 | 4.08 | 2.84 | 0.527 | 0.570 | 0.403 | 0.757 | 9.40 | 0.135 |
| `awfy-json` | 1 | `2022701561` | 30.86 | 41.20 | 29.12 | 25.41 | 15.67 | 9.42 | 9.19 | 0.945 | 0.946 | 1.23 | 1.97 | 16.88 | 0.533 |
| `awfy-richards` | 1 | `729923` | 182.4 | 265.4 | 192.8 | 164.8 | 82.25 | 41.52 | 32.95 | 2.41 | 2.41 | 2.15 | 8.15 | 106.6 | 0.569 |
| `awfy-cd` | 2 | `42` | 36.13 | 46.77 | 35.07 | 33.50 | 20.93 | 9.87 | 5.92 | 1.30 | 0.703 | 0.632 | 3.47 | 16.46 | 0.211 |
| `awfy-havlak` | 1 | `16055213` | **4259.1** | 5923.3 | 4175.6 | 2913.2 | 4544.9 | 1619.5 | 1811.6 | 322.4 | 304.7 | 433.5 | 1210.6 | 3918.7 | 177.9 |
| `awfy-bounce` | 10 | `13310` | 39.35 | 60.20 | 38.59 | 35.04 | 20.12 | 13.02 | 6.43 | 0.699 | 0.698 | 0.860 | 1.04 | 31.47 | 0.182 |
| `awfy-list` | 10 | `100` | 32.42 | 59.98 | 32.54 | 30.49 | 18.91 | 6.99 | 5.14 | 0.739 | 0.764 | 0.749 | 3.20 | 14.67 | 0.274 |
| `awfy-mandelbrot` | 500 | `191` | **847.2** | 3962.0 | 842.1 | 851.1 | 1254.6 | 930.0 | 284.4 | 75.98 | 76.11 | 72.96 | 77.63 | 203.6 | 73.60 |
| `awfy-nbody` | 250000 | `-169085989` | 3764.6 | 6689.5 | 3725.0 | 3493.3 | 2049.2 | 1992.3 | 556.1 | 349.4 | 334.8 | 51.90 | 65.43 | 2047.2 | 24.09 |
| `awfy-permute` | 10 | `86600` | 68.66 | 108.5 | 69.81 | 62.18 | 29.65 | 23.89 | 12.75 | 0.922 | 0.935 | 1.11 | 0.856 | 48.79 | 0.271 |
| `awfy-queens` | 10 | `10` | 48.12 | 80.96 | 47.67 | 42.65 | 19.06 | 14.17 | 9.21 | 0.778 | 0.777 | 0.776 | 2.06 | 31.60 | 0.178 |
| `awfy-sieve` | 10 | `6690` | **8.64** | 42.05 | 8.62 | 8.07 | 12.26 | 9.62 | 2.88 | 0.794 | 0.820 | 0.982 | 0.766 | 5.37 | 0.175 |
| `awfy-storage` | 1 | `5461` | 14.77 | 19.18 | 15.10 | 11.75 | 10.89 | 3.76 | 3.68 | 0.805 | 0.808 | 0.444 | 2.75 | 14.07 | 0.556 |
| `awfy-towers` | 10 | `81910` | 131.1 | 172.2 | 128.3 | 113.8 | 50.24 | 33.66 | 21.40 | 1.60 | 1.58 | 1.22 | 3.80 | 69.07 | 0.368 |
| `clbg-binary-trees` | 6 | `4398` | 6.25 | 7.02 | 6.31 | 5.49 | 2.83 | 1.26 | 0.566 | 0.110 | 0.106 | 0.111 | 0.453 | 2.83 | 0.153 |
| `clbg-fannkuch-redux` | 9 | `8629030` | **677.1** | 3830.2 | 654.0 | 645.8 | 1007.1 | 813.0 | 264.9 | 40.74 | 41.10 | 38.81 | 64.78 | 662.3 | 27.32 |
| `clbg-spectral-norm` | 150 | `127422287` | **96.77** | 519.8 | 92.43 | 84.40 | 166.9 | 148.0 | 45.67 | 2.35 | 2.38 | 3.44 | 3.51 | 40.99 | 1.48 |
| `game-aabb-raycast` | 4 | `-2001084677` | **155.2** | 596.3 | 149.1 | 137.4 | 332.8 | 348.6 | 27.84 | 5.32 | 4.87 | 6.12 | 7.52 | 53.82 | 1.77 |
| `game-ecs-boids` | 5 | `-1705226659` | **110.6** | 393.9 | 111.8 | 104.4 | 298.0 | 277.7 | 358.6 | 4.90 | 4.87 | 3.63 | 4.77 | 81.12 | 1.11 |
| `game-ecs-boids-typed` | 5 | `-1705226659` | — | — | — | — | 167.3 | 144.0 | — | 5.67 | — | 2.01 | — | — | — |
| `game-packet-codec` | 100 | `1033396843` | **48.40** | 183.1 | 47.29 | 45.82 | 90.56 | 75.70 | 81.56 | 1.05 | 1.06 | 1.09 | 2.35 | 40.86 | 0.400 |
| `game-grid-astar` | 16 | `1952325420` | **314.6** | 1221.2 | 307.4 | 307.7 | 476.3 | 416.2 | 81.84 | 13.22 | 12.65 | 13.10 | 23.46 | 280.9 | 7.75 |
| `game-host-c-abi` | 1 | `-357437796` | **10.07** | 32.07 | 10.19 | 9.12 | 14.98 | 11.01 | — | 0.134 | 0.135 | 0.137 | — | 2.39 | 0.133 |
| **GeoMean (Overall 22)** | — | — | **84.40** | 191.7 | 83.53 | **75.54** | 73.24 | 47.84 | 26.15 | 2.68 | 2.59 | 2.39 | 5.41 | 49.04 | 1.01 |

> Bold values in `tsfg-vm-norm` indicate workloads where `tsfg-vm-norm` (`ReleaseSafe` + `Fuel`) outperforms QuickJS; on `awfy-mandelbrot`, `awfy-sieve`, `clbg-fannkuch-redux`, `clbg-spectral-norm`, and all 5 `game-*` workloads it also outperforms V8 Ignition `--jitless`, and on `game-ecs-boids` / `game-packet-codec` it outperforms LuaJIT `-joff`.

---

## Table II — `tsfg-aot` Native AOT Baseline & Cold Start

### Steady-State Ratios & Cold Compile + First Iteration (`compile+load / iter1 = total ms`)

| Benchmark | `tsfg-aot-v2` (ms) | `tsfg-aot-avx2` (ms) | `cpp-o2-v2` (ms) | `cpp-o3-native` (ms) | `v8-jit` (ms) | `ts-v8-jit` Cold Total | `tsfg-aot-v2` Cold Total | `clang++ -O2` Cold Total |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-mandelbrot` | 203.6 | 229.4 | 73.60 | 74.17 | 75.98 | 1107.1 ms | **462.2 ms** | 2380.1 ms |
| `awfy-sieve` | 5.37 | 5.59 | 0.175 | 0.127 | 0.794 | 1152.9 ms | **265.0 ms** | 2425.9 ms |
| `clbg-binary-trees` | 2.83 | 2.87 | 0.153 | 0.153 | 0.110 | 1204.3 ms | **296.9 ms** | 2381.4 ms |
| `game-aabb-raycast` | 53.82 | 51.88 | 1.77 | 1.84 | 5.32 | 1168.6 ms | **630.5 ms** | 2489.9 ms |
| `game-ecs-boids` | 81.12 | 80.40 | 1.11 | 1.26 | 4.90 | 1136.3 ms | **848.2 ms** | 2404.0 ms |
| `game-host-c-abi` | 2.39 | 2.26 | 0.133 | 0.151 | 0.134 | 1021.1 ms | **417.5 ms** | 2371.4 ms |
| **Overall 22 GeoMean** | **49.04** | **49.97** | **1.01** | **1.00** | 2.68 | — | — | — |

### C11 Host-ABI Interop (`tests/bench/suites/game/game-host-c-abi.c`, 50,000 Calls + 8 KiB Zero-Copy Buffer)

| Mode | Checksum | Steady Median (ms) | Notes |
| :--- | :---: | ---: | :--- |
| `cpp-virt` | `-357437796` | 0.126 | Native C++ virtual-call ceiling |
| **`tsfg-aot` (`.so` hot-module)** | `-357437796` | **6.60** | **`1.57x` faster than QuickJS C-API** |
| `qjs` (QuickJS C-API) | `-357437796` | 10.33 | Embedded JS C-API reference |
| **`tsfg-vm` (`.tbc` bytecode)** | `-357437796` | **36.68** | Zero-JIT sandboxed interpreter |

> **Known Next-Gen AOT Optimization Targets**: While the bump-pointer nursery + `c_allocator` + thresholded safepoint fixes delivered a **`7.21x`** AOT GeoMean speedup (up to **`1,463x`** on allocation-heavy benchmarks), `tsfg-aot` currently still calls C-ABI helpers (`tsfg_rt_array_get/set`, `tsfg_rt_field_get/set`) inside hot loops instead of emitting inline GEP loads/stores and coarsened loop fuel checks. Closing those three LLVM lowering gaps is tracked as the next dedicated AOT codegen effort.

---

## Optimization Evolution Summary (`2026-12-vm-perf-and-cross-bench`)

| Stage | Key Changes | `tsfg-vm-norm` (22 GeoMean) | `tsfg-aot-v2` (21/22 GeoMean) |
| :--- | :--- | ---: | ---: |
| **Phase 1 (Initial Baseline)** | Split-plane 3-array VM, 11 load-time superinstructions, `Array<u8>` packed only | `206.0 ms` (`1.00x`) | `287.1 ms` (`1.00x`, `havlak` TIMEOUT) |
| **Phase 2 (VM Core `P4`–`P5`)** | Zig 0.16 labeled-`switch` threaded dispatch, sentinel pointer loop, mixed-frame inline fast paths, static reg-tag specialization, registerized `Fuel` + `--no-fuel`, non-recursive `VmCallFrame`, per-call-site `VtableCallSiteIc` | `112.7 ms` (**`1.83x`**) | — |
| **Phase 3 (Core IR + GC + Packed Arrays `P6`–`P8`)** | Private micro-leaf inlining & peephole/macro lowering (`-16.7%` to `-27.6%` dyn ops), `ARRAY_PACKED_SCALAR` (`1..11`, zero GC edges), single-block objects + bump-pointer young nursery, AOT `c_allocator` + thresholded safepoint | **`84.40 ms`** (**`2.44x`**) | **`39.81 ms`** (**`7.21x`**) / **`49.04 ms`** (all 22, 0 timeouts) |

---

## Reproducing Locally

```sh
# 1. Verify toolchain & 16-target environment
node tests/bench/env-probe.mjs --strict

# 2. Run the full 22-workload dual-baseline suite (outputs JSON + Table I + Table II under out/bench/)
node tests/bench/run-cross-bench.mjs --suite all --repeats 3 --warmup 3 --iters 15 --min-ms 200 --max-sample-ms 4000

# 3. Run regression gate against a saved baseline JSON
node tests/bench/check-regression.mjs \
  --baseline out/bench/phase1-baseline.json \
  --candidate out/bench/phase3-final.json \
  --targets tsfg-vm-norm,tsfg-vm-fast,tsfg-aot-v2,tsfg-aot-avx2 \
  --threshold-pct 5
```
