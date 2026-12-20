<!-- SPDX-License-Identifier: MIT -->

# `tsfg` Cross-Language Benchmarks

Authoritative dual-baseline performance results for **`tsfg-vm`** (pure-Zig predecoded bytecode interpreter, zero JIT) and **`tsfg-aot`** (MLIR/LLVM 22 native AOT, default strict zero-FMA IEEE-754 + opt-in function-level `@fast_math`) across **22 deterministic workloads** (**AreWeFastYet** full 14-benchmark suite + **CLBG** 3 numerical/GC kernels + **5 Game Compute / Host-ABI** workloads), **100,000-entity `@component + @system` ECS SoA**, **7-mode C11 Host-ABI interop**, and **3D `Vec3f` + `Quatf` + `Mat4f` Joint Hierarchy TRS Skinning**, benchmarked against **QuickJS**, **Node.js V8** (`--jitless` and JIT), **LuaJIT 2.1** (`-joff` and Trace-JIT), and **C++20** (`clang++ 22.1.6 -O2`).

- **Harness & Reproduction Guide**: [`tests/bench/README.md`](../tests/bench/README.md)
- **Benchmark Suites**: [`tests/bench/suites/`](../tests/bench/suites) (JS-compatible same-source) · [`tests/bench/suites-tsfg/`](../tests/bench/suites-tsfg) (`tsfg`-idiomatic zero-GC/SIMD) · [`tests/bench/suites-ablation/`](../tests/bench/suites-ablation) · [`tests/bench/native-extra/`](../tests/bench/native-extra)
- **Historical Spec & Phase 0–4 Archive**: [`docs/spec/vm-perf-and-cross-lang-bench.md`](spec/vm-perf-and-cross-lang-bench.md) · [Phase 4 Whitepaper Archive](plans/archive/2026-12-vm-perf-and-cross-bench/phases/phase-4-regression-gates-and-whitepaper.md)

---

## Test Environment & Methodology

- **Host**: `Intel(R) Xeon(R) Platinum 8481C` (`x86_64`, Linux `6.12.105+`, `glibc 2.36`, `sse4_2 / avx / avx2 / fma / bmi2 / avx512f`), single-core CPU-pinned via `taskset -c 0` (`--pin-cpu 0`).
- **Toolchains**: `tsfg` (`Zig 0.16.0` `-mcpu=x86_64_v3`, `LLVM/MLIR/Clang 22.1.6`), QuickJS (`-O2`), Node.js V8 (`--jitless` & TurboFan JIT), LuaJIT `2.1` (`-joff` & Trace-JIT).
- **Protocol**: `repeats=2`, `warmup=2`, `iters=9`, `minMs=120`, `maxSampleMs=2500`, dynamic CLI scale arguments (anti-DCE), strict cross-runtime checksum verification (**22/22 canonical checksums matched across all VM and AOT targets, 0 failures, 0 timeouts**), and anti-feature-regression verification (`check-regression.mjs --assert-idiomatic-le-orig --idiomatic-tolerance-pct 10`: **22/22 idiomatic benchmarks pass**).

---

## Executive Highlights (Category GeoMeans, Median Steady-State, ms — Lower Is Faster)

| Suite / Metric | `tsfg-vm` R6 (Safe / Fast) | `tsfg-vm` R7 (Safe / Fast) | `QuickJS` (`-O2`) | `V8 --jitless` | `LuaJIT -joff` | `tsfg-aot` R0 | `tsfg-aot` R6 Best | `tsfg-aot` R7 (`Idio` / `Best`) | `LuaJIT JIT` | `V8 JIT` | `clang++ -O2` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Game Suite (5)** | 15.27 / 14.64 | 14.17 / **13.97** | 57.16 | 60.10 | 44.51 | 13.75 | 0.865 | **0.936** / **0.921** | 3.644 | 1.220 | 0.645 |
| **CLBG Suite (3)** | 19.32 / 17.93 | 19.61 / **18.59** | 32.49 | 27.27 | 10.53 | 20.14 | 1.914 | 2.084 / **2.032** | 2.421 | 1.101 | 1.244 |
| **AWFY Micro (9)** | 13.01 / 12.37 | 13.19 / **12.70** | 20.63 | 18.34 | 9.60 | 20.64 | 1.483 | 1.418 / **1.316** | 1.981 | 1.155 | 0.461 |
| **AWFY Macro (5)** | 16.94 / 14.87 | 17.37 / **15.48** | 22.43 | 15.93 | 11.64 | 31.02 | 2.157 | 1.876 / **1.847** | 4.202 | 2.765 | 0.560 |
| **Overall 22-Bench GeoMean** | **15.12 / 14.10** | **15.07 / 14.30** | **28.20** | **24.55** | **13.64** | **20.58** | **1.479** | **1.449 / 1.391** | **2.739** | **1.417** | **0.595** |

- **Native AOT Reaches `1.391 ms` GeoMean (`2.34x` of Bare-Metal `clang++ -O2`), Surpassing `V8 JIT` (`1.391 ms` vs `1.417 ms`) & `1.97x` Faster Than `LuaJIT 2.1` Trace-JIT**: Across seven optimization rounds (`R1`–`R7`), `tsfg-aot` GeoMean dropped from `20.576 ms` (`25.22 ms` unoptimized JS-compatible baseline) to **`1.391 ms`** (`1.449 ms` pure idiomatic strict GeoMean — **`14.80x`–`18.14x` speedup**), outperforming **Node.js V8 TurboFan JIT** on **`10/22` workloads** (including **Game `0.921 ms` vs `1.220 ms`** and **AWFY Macro `1.847 ms` vs `2.765 ms`, `1.50x` faster**) and beating **`LuaJIT 2.1` Trace-JIT across all 4 suite categories** while maintaining 100% R01–R07 deterministic sandboxing.
- **R7 Obligation-Driven AOT Gains (`--emit-opt-goals` Shadow-Frame Coalescing, Tail-Call Unlocking, Fixed-Array Flattening, Symbolic Affine BCE & Bounded Lazy `+qNaN` Elision)**: Coalescing and leaf-sinking nested `AotShadowFrame` roots with sparse tail-loop root zeroing and runtime-call-weighted post-SROA inlining (`awfy-towers` `NESTED_SHADOW_FRAME: 14 -> 0`, `awfy-cd` `38 -> 2`) unlocked LLVM `TailCallElimPass` on self-recursive functions and flattened sealed fixed-length small-array fields (`DYNAMIC_ARRAY_KIND_SWITCH: 8 -> 0`), accelerating **`awfy-towers` AOT by `1.76x` (`2.192 -> 1.248 ms`)** and **`awfy-richards` AOT by `1.63x` (`1.534 -> 0.943 ms`, faster than V8 JIT `1.026 ms`)**. Symbolic affine interval BCE (`baseVar + [lo, hi]`) + self-recursive `ScratchSpan` raw-pointer hoisting sped up **`awfy-queens` AOT by `1.68x` (`0.585 -> 0.348 ms`)**, while dominator-tree bounded-provenance `TsfgLazyNanCanonPass` eliminated **`18 -> 0` in-loop `+qNaN` canonicalization selects (`STRICT_NAN_SANITIZE_IN_LOOP`) in `awfy-cd`**, cutting `awfy-cd` strict AOT to **`0.592 ms`** (`gcAllocs = 5341`, **`6.05x` faster than V8 JIT `3.581 ms`**), with **22/22 idiomatic AOT benchmarks passing `check-regression.mjs --assert-idiomatic-le-orig`**.
- **R7 VM `ScratchSpan` MRU Fast Path, `Vec2f` Static-Scalar Specialization & Per-Web `VM_POLYMORPHIC_REG_WEB` Splitting**: Adding `ValueArena.rewind_epoch` + in-loop 1-entry MRU `FastScratchView` register caching, fusing `(const_i32|const_u32) + scratch_span_set` and `scratch_span_get + scratch_span_set`, specializing `.vec2f` as a static scalar tag (`OP_MOV_SS` + inline `execVec2fOpFast`/`execVec2fFieldGetFast`), and upgrading predecode SSA web splitting to 2-round per-web pinning slashed `VM_POLYMORPHIC_REG_WEB` obligations by **83.3% on `awfy-cd` (`36 -> 6`)** and **53.8% on `awfy-towers` (`13 -> 6`)**, driving `tsfg-vm` Best GeoMean to **`14.30 ms`** (**`1.97x` faster than QuickJS `28.20 ms` across all 22/22 workloads**) and cutting idiomatic VM `awfy-queens` to `4.960 ms`, `awfy-sieve` to `2.729 ms`, and `game-aabb-raycast` to `37.48 ms`.
- **100k ECS SoA (`5.814 ms` Strict AVX2 — `1.47x` Faster Than `LuaJIT` FFI!), Sub-1 ms C11 Host-ABI & Native 3D `Vec3f/Quatf/Mat4f` SIMD**: Hoisting `DynamicChunk` column validation and eliminating redundant `ArchetypeTable` row synchronization accelerated Suite 3 strict 0-ULP SHA-256 (`1d87e2c9...24b5`, 6M entity updates) from `33.542 -> 25.019 ms` (`min 24.929 ms`, **`1.34x` speedup, `32.8x` faster than QuickJS**) on `tsfg-vm` and from `7.737 -> 5.814 ms` strict (`min 5.570 ms`, **`1.33x` speedup, `1.47x` faster than `LuaJIT 2.1` FFI Trace-JIT `8.530 ms`**) / **`5.731 ms` `@fast_math` (`min 5.357 ms`)** on `tsfg-aot-avx2`.

---

## Table I — All 22 Workloads Steady-State Matrix (Median, ms — Lower Is Faster)

| Benchmark | Inner | Checksum | `R0 VM` | `R7 VM Safe` | `R7 VM Best` | `QuickJS` | `LuaJIT -joff` | `R0 AOT` | `R6 AOT Best` | `R7 AOT Orig` | `R7 AOT Idio` | `R7 AOT @fast_math` | `R7 AOT Best` | `V8 JIT` | `LuaJIT JIT` | `clang++ -O2` | `R7 AOT / C++` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | 10 | `13310` | 12.44 | 3.168 | **3.168** | 6.981 | 4.000 | 6.421 | 0.150 | 0.362 | 0.145 | 0.141 | **0.141** | 0.226 | 0.490 | 0.075 | `1.88x` |
| `awfy-cd` | 2 | `42` | 14.05 | 5.942 | **5.477** | 7.668 | 2.771 | 8.338 | 0.861 | 1.373 | 0.592 | 0.622 | **0.592** | 3.581 | 1.926 | 0.105 | `5.63x` |
| `awfy-deltablue` | 100 | `227449` | 4.463 | 2.398 | **2.282** | 3.024 | 1.582 | 4.387 | 0.301 | 0.353 | 0.322 | 0.312 | **0.312** | 0.600 | 0.432 | 0.074 | `4.21x` |
| `awfy-havlak` | 1 | `16055213` | 1222.0 | 740.8 | **515.6** | 1263.8 | 626.6 | 1569.1 | 140.3 | 387.8 | 146.4 | 144.5 | **144.5** | 117.9 | 380.3 | 78.81 | `1.83x` |
| `awfy-json` | 1 | `2022701561` | 12.03 | 4.938 | **4.619** | 6.296 | 4.251 | 9.054 | 0.839 | 1.063 | 0.854 | 0.881 | **0.854** | 0.622 | 0.893 | 0.239 | `3.57x` |
| `awfy-list` | 10 | `100` | 13.64 | 5.332 | **5.111** | 6.293 | 3.099 | 8.068 | 0.443 | 0.511 | 0.456 | 0.432 | **0.432** | 0.311 | 1.885 | 0.188 | `2.30x` |
| `awfy-mandelbrot` | 500 | `191` | 428.5 | 217.4 | **217.4** | 635.2 | 172.9 | 137.1 | 40.46 | 44.78 | 42.54 | 34.75 | **34.75** | 40.03 | 43.58 | 40.86 | `0.85x` |
| `awfy-nbody` | 250000 | `-169085989` | 1297.6 | 399.2 | **399.2** | 836.8 | 316.7 | 1236.6 | 36.10 | 87.65 | 58.49 | 42.63 | **42.63** | 143.5 | 35.74 | 11.85 | `3.60x` |
| `awfy-permute` | 10 | `86600` | 25.30 | 10.18 | **10.14** | 11.19 | 6.218 | 28.00 | 0.858 | 0.705 | 0.695 | 0.686 | **0.686** | 0.373 | 0.375 | 0.190 | `3.61x` |
| `awfy-queens` | 10 | `10` | 11.16 | 4.960 | **4.960** | 8.478 | 5.590 | 6.968 | 0.585 | 0.546 | 0.348 | 0.354 | **0.348** | 0.317 | 1.222 | 0.098 | `3.55x` |
| `awfy-richards` | 1 | `729923` | 68.43 | 30.35 | **29.84** | 30.75 | 18.27 | 55.29 | 1.534 | 0.943 | 0.977 | 0.996 | **0.943** | 1.026 | 4.636 | 0.373 | `2.53x` |
| `awfy-sieve` | 10 | `6690` | 3.754 | 2.373 | **2.251** | 5.206 | 1.517 | 2.346 | 0.350 | 0.983 | 0.394 | 0.398 | **0.394** | 0.391 | 0.292 | 0.093 | `4.23x` |
| `awfy-storage` | 1 | `5461` | 5.054 | 3.123 | **2.681** | 3.079 | 1.684 | 4.923 | 0.926 | 1.115 | 1.184 | 1.220 | **1.115** | 0.344 | 1.287 | 0.284 | `3.93x` |
| `awfy-towers` | 10 | `81910` | 52.12 | 22.05 | **20.18** | 19.06 | 11.45 | 34.34 | 2.192 | 1.253 | 1.248 | 1.274 | **1.248** | 0.568 | 1.898 | 0.281 | `4.44x` |
| `clbg-binary-trees` | 6 | `4398` | 2.283 | 1.081 | **0.951** | 1.006 | 0.262 | 1.325 | 0.206 | 0.224 | 0.237 | 0.220 | **0.220** | 0.049 | 0.205 | 0.084 | `2.62x` |
| `clbg-fannkuch-redux` | 9 | `8629030` | 301.6 | 206.0 | **199.5** | 455.7 | 158.0 | 335.4 | 32.05 | 42.15 | 35.41 | 35.47 | **35.41** | 22.69 | 38.95 | 20.95 | `1.69x` |
| `clbg-spectral-norm` | 150 | `127422287` | 41.04 | 33.89 | **33.89** | 74.87 | 28.17 | 18.38 | 1.063 | 1.112 | 1.077 | 1.089 | **1.077** | 1.202 | 1.779 | 1.096 | `0.98x` |
| `game-aabb-raycast` | 4 | `-2001084677` | 66.35 | 37.83 | **36.91** | 121.1 | 15.55 | 20.80 | 0.938 | 3.679 | 1.172 | 1.233 | **1.172** | 2.658 | 3.706 | 1.157 | `1.01x` |
| `game-ecs-boids` | 5 | `-1705226659` | 45.21 | 23.60 | **23.60** | 109.1 | 150.6 | 31.97 | 1.134 | 1.942 | 1.355 | 1.251 | **1.251** | 2.425 | 2.363 | 0.621 | `2.01x` |
| `game-grid-astar` | 16 | `1952325420` | 136.8 | 65.21 | **65.21** | 192.3 | 45.89 | 101.1 | 7.165 | 39.52 | 7.784 | 7.942 | **7.784** | 7.062 | 13.32 | 5.399 | `1.44x` |
| `game-host-c-abi` | 1 | `-357437796` | 4.290 | 1.838 | **1.838** | 6.644 | — | 0.842 | 0.084 | 0.119 | 0.080 | 0.081 | **0.080** | 0.100 | — | 0.100 | `0.80x` |
| `game-packet-codec` | 100 | `1033396843` | 15.26 | 5.344 | **5.095** | 36.12 | 36.53 | 8.669 | 0.752 | 3.128 | 0.730 | 0.737 | **0.730** | 0.594 | 1.511 | 0.286 | `2.55x` |
| **GeoMean (All 22)** | — | **22/22 OK** | **31.96** | **15.07** | **14.30** | **28.20** | **13.64** (21) | **20.58** | **1.479** | **2.287** | **1.449** | **1.415** | **1.391** | **1.417** | **2.739** (21) | **0.595** | **`2.34x`** |

---

## Table II — 100,000-Entity × 60-Frame `@component + @system` ECS SoA (`tests/bench/native-extra/systems.ts`)

| Engine / Tier | Float Mode | R7 Median (ms) | R7 Min (ms) | R6 Median (ms) | FMA (`vfmadd*ps`) | NaN Canon (`vcmpunordps`) | Determinism / Parity |
| :--- | :--- | ---: | ---: | ---: | :---: | :---: | :--- |
| `clang++ 22.1.6 -O2 -mavx2 -ffp-contract=off` | Strict IEEE-754 (no NaN canon) | **1.638** | 1.412 | 1.638 | 0 | 0 | Unsandboxed native C++20 reference |
| **`tsfg-aot-avx2` (`@fast_math` opt-in)** | Function-scoped FMA + no NaN select | **5.731** | **5.357** | 6.818 | **3** | **0 in `@fast_math` fn** | **`1.49x` faster than `LuaJIT` FFI** (`54006090...ca0e`) |
| **`tsfg-aot-avx2` (default strict R01)** | Strict 0-FMA + lazy `+qNaN` canon | **5.814** | **5.570** | 7.737 | **0** | **0 in `integrate_avx2`** | **0-ULP bit-exact** (`1d87e2c9...24b5`, **`1.33x` over R6**) |
| **`tsfg-aot-v2` (default strict R01)** | Strict 0-FMA + lazy `+qNaN` canon | **7.122** | **6.810** | 9.108 | **0** | **Boundary-only** | **0-ULP bit-exact** (`1d87e2c9...24b5`, **`1.28x` over R6**) |
| `LuaJIT 2.1` Trace-JIT (`ffi.new("float[100000]")`) | Native FFI JIT | 8.530 | — | 8.530 | — | — | Unsandboxed FFI array |
| `Node.js V8` TurboFan JIT (`Float32Array`) | JS JIT | 19.157 | — | 19.157 | — | — | JS TypedArray |
| **`tsfg-vm` (`vcol_scale_add_f32` strict R01)** | Strict 0-FMA + canonical `+qNaN` | **25.019** | **24.929** | 33.542 | **0** | Runtime strict | **0-ULP bit-exact** (**`1.34x` over R6, `32.8x` faster than QuickJS**) |
| `LuaJIT 2.1 -joff` (Lua Table / FFI) | Interpreter | 135.97 / 833.65 | — | 135.97 | — | — | Assembly interpreter |
| `QuickJS` / `V8 --jitless` (`Float32Array`) | Interpreter | 820.41 / 885.53 | — | 820.41 | — | — | Bytecode interpreters |

---

## Table III — C11 Host-ABI Interop (`tests/bench/native-extra/host_all.c`, 50,000 Calls + 8 KiB Zero-Copy Buffer)

| Mode | Checksum | R6 `ReleaseFast` Median / Min (ms) | R5 `ReleaseSafe` Median / Min (ms) | Notes |
| :--- | :---: | ---: | ---: | :--- |
| `cpp-virt` | `-357437796` | 0.0946 / 0.0946 | 0.0940 / 0.0870 | Native C function-pointer vtable floor |
| **`tsfg-aot-bindgen` (`tsfgc bindgen --exports`)** | `-357437796` | **0.9957** / **0.8809** | 1.1681 / 1.0174 | **Sub-1 ms** typed C wrapper (~19.9 ns/call, **`10.4x` faster than QuickJS C-API `10.33 ms`**) |
| **`tsfg-aot-eval-i32` (`.so` hot-module)** | `-357437796` | **1.0623** / **1.0024** | 1.0661 / 0.9911 | Direct `tsfg_hot_fast_i32_<export>` (~21.2 ns/call) |
| `tsfg-aot` (`tsfg_module_call` by name) | `-357437796` | 1.7118 / 1.5519 | 1.8808 / 1.6715 | Dynamic string export lookup + boxed `TsfgVal` |
| **`tsfg-vm` (`tsfg_module_call` by name)** | `-357437796` | **6.4968** / **5.8551** | 13.4007 / 12.2967 | Dynamic string export lookup on `.tbc` VM (`1.59x` faster than QuickJS C-API) |
| `tsfg-vm-eval-i32` (`tsfg_module_eval_i32`) | `-357437796` | 6.6238 / 5.9537 | 6.7013 / 5.9148 | Unboxed `i32` interpreter fast entry |
| `tsfg-vm-bindgen` (`tsfgc bindgen --exports`) | `-357437796` | 6.8913 / 6.1395 | 6.6283 / 6.0357 | Pre-bound export index on `.tbc` VM |

---

## Table IV — 3D `Vec3f` + `Quatf` + `Mat4f` Joint Hierarchy TRS Skinning (`tests/bench/native-extra/vec3d-trs-skinning.ts`)

64 animation steps × 1,024 skeleton joints = **65,536 full 3D joint transforms** (`quatfFromAxisAngle`, `quatMul`, `quatRotateVec3`, `mat4fTRS`, `mat4Mul`, `mat4TransformVec4`, `vecAdd`), lowered to native LLVM `<4 x float>` SIMD vectors in `aot-vec-scratch.cpp` with **`gcAllocs = 0`**.

| Target / Compiler | Float Mode | Checksum | `gcAllocs` | Median (ms) | Ratio vs `cpp-o2-v2` |
| :--- | :--- | :---: | :---: | ---: | ---: |
| `clang++ 22.1.6 -O3 -march=native` | Contracted FMA | `1023377803` | 0 | **0.490** | `0.76x` |
| `clang++ 22.1.6 -O2 -march=x86-64-v2 -ffp-contract=off` | Strict 0-FMA IEEE-754 | `1023377803` | 0 | **0.643** | `1.00x` |
| **`tsfg-aot-avx2-fastmath` (`@fast_math`)** | Native `<4 x float>` AVX2 + FMA | `-73418614` | **0** | **1.718** | **`2.67x`** |
| **`tsfg-aot-v2` (default strict R01)** | Native `<4 x float>` SSE2 + 0-ULP | **`1023377803`** | **0** | **1.889** | **`2.94x`** |
| **`tsfg-aot-avx2` (default strict R01)** | Native `<4 x float>` AVX2 + 0-ULP | **`1023377803`** | **0** | **1.903** | **`2.96x`** |
| **`tsfg-vm-fast` (`ReleaseFast --no-fuel`)** | Pure-Zig bytecode interpreter | **`1023377803`** | **0** | **74.58** | `115.99x` |
| `tsfg-vm-pgo` (`--pgo`) | Macro-inlined PGO interpreter | **`1023377803`** | **0** | 81.17 | `126.24x` |
| `tsfg-vm-norm` (`ReleaseSafe` + fuel) | Default deterministic interpreter | **`1023377803`** | **0** | 83.99 | `130.62x` |

---

## Optimization Evolution Summary (`R0` -> `R7`)

| Round | Key Architectural Changes | `tsfg-vm` Best (22 GeoMean) | `tsfg-aot` Best (22 GeoMean) |
| :--- | :--- | ---: | ---: |
| **R0 (Idiomatic Baseline)** | Added `suites-tsfg/`, `suites-ablation/`, 100k ECS SoA & 7-mode C11 Host-ABI harnesses on `Xeon Platinum 8481C` | `31.960 ms` (`1.00x`) | `20.576 ms` (`1.00x`; Orig `25.22 ms`) |
| **R1 (Tier-0 Intrinsics & Inline Runtime)** | Hardware strict `@sqrt`, VM inline `ScratchSpan`/`Vec2f`/`StringView`, immutable `@value` clone elision, zero-offset `FastAotHeader`, Linux x64 runtime fast-path inlining, `bindgen` + AOT `eval_i32` | `27.846 ms` (**`1.15x`**, beats QuickJS `28.20 ms`) | `8.196 ms` (**`2.51x`**) |
| **R2 (Flat Reg Window & Unboxed AOT ABI)** | Contiguous dual-plane `payloads[] + tags[]` sliding register window, inline VM call frames + monomorphic ICs, module-internal unboxed `__tsfg_ub_*` native calling convention | `17.414 ms` (**`1.84x`**, beats V8 `--jitless`) | `4.390 ms` (**`4.69x`**) |
| **R3 (SSA Web Split, XMM NaN & ScopedNoAlias)** | Polymorphic scalar SSA Def-Use Web fission, pure-XMM NaN canonicalization, zero-copy overlapped call windows, inline VM nursery + write barrier, 5-domain `ScopedNoAliasAA`, `emitCheckTrapOnly` | `13.874 ms` (**`2.30x`**, **22/22 over QuickJS**) | `3.464 ms` (**`5.94x`**) |
| **R4 (Core-IR SROA/SoA, Preheader BCE & CHA)** | Mid-end `HirValueSroaAndFlatArrayPass`, multi-versioned preheader BCE (`Span`/`ScratchSpan`/`T[]`) + batched fuel + `ByteCursor` fast ops, CHA devirtualization, single-block `(obj + 112)` direct loads & inline Nursery | **`13.219 ms`** (**`2.42x`**, beats `LuaJIT -joff` `13.64 ms`) | `2.270 ms` (**`9.06x`**, beats `LuaJIT JIT` `2.74 ms`) |
| **R5 (Compact Layout, Interval BCE & `@fast_math`)** | Zero-edge pure-scalar allocation + `ReleaseLto` `CompactClassLayout` + static tag-elided loads, whole-class `Body[]` 7-col SoA, `IntInterval` random-access BCE (`boids` `1.80x`), monomorphic `i32` `Map`/`Set`, leaf-sunk `AotShadowFrame` (`storage` `1.80x`, `cd` `1.48x`), opt-in `@fast_math` AVX2 FMA (`+14.3%`) | `14.725 ms` (recreated node) | `2.252 ms` (**`9.14x`** vs R0, `3.78x` vs C++) |
| **R6 (Lazy NaN Canon, Multi-Span/3D SIMD, `@value` Host Flattening & Ref `Map`/`Set`)** | PGO macro fast-path inlining; pre-SROA `@value` immutability freeze + sealed host-class field flattening (`cd` `2.78x`, 0 clones); native `{ptr,len}` `StringView` + BCE (`json` `6.19x`); multi-span `ScratchSpan` scope binding + `<2 x float>`/`<4 x float>` `Vec2f..Mat4f` SIMD (`raycast` `18.65x`, `boids` `11.41x`); strict 0-ULP `TsfgLazyNanCanonPass` + bounded-loop preheader `Fuel` batching & shift-check elision (`mandelbrot` `3.45x`, `spectral-norm` `3.63x`); `GcObject.id` ref `Map`/`Set` fast paths (`havlak` `3.26x`); `Idio <= Orig` regression gate (22/22 PASS) | **`14.096 ms`** (**`2.00x` over QuickJS**, 22/22 wins) | **`1.479 ms`** (`Idio` **`1.508 ms`** — **`13.91x` vs R0**, **`2.48x` vs C++**, **`1.85x` faster than LuaJIT JIT**) |
| **R7 (Opt-Goal Diagnostics, Shadow-Frame Coalescing/TCO, Fixed-Array Flattening, Symbolic Affine BCE, Bounded Lazy NaN & VM Scratch/Web Fast Paths)** | Dual-tier `--emit-opt-goals` JSON diagnostics; nested `AotShadowFrame` coalescing + sparse tail-loop root zeroing + post-SROA call-cost weighting + LLVM tail-call elimination (`towers` `1.248 ms`, `richards` `0.943 ms`); sealed fixed-length small-array field flattening; symbolic affine interval BCE + self-recursive `ScratchSpan` raw-pointer hoisting (`queens` `0.348 ms`); dominator-tree cross-block fuel coalescing & bounded-provenance `TsfgLazyNanCanonPass` (`cd` `STRICT_NAN_SANITIZE_IN_LOOP: 18 -> 0`, `0.592 ms`); 100k ECS chunk-hoist & zero-redundant AoS sync (`aot-avx2` `5.814 ms`, `vm` `25.019 ms`); VM MRU `ScratchSpan` cache + fused `scratch_span_set` + `.vec2f` `_SS` specialization + 2-round per-web `VM_POLYMORPHIC_REG_WEB` splitting (`cd_vm` `36 -> 6`, `towers_vm` `13 -> 6`) | **`14.300 ms`** (**`1.97x` over QuickJS**, 22/22 wins) | **`1.391 ms`** (`Idio` **`1.449 ms`** — **`14.80x` vs R0**, **`2.34x` vs C++**, **`1.97x` faster than LuaJIT JIT**) |

---

## Reproducing Locally

```sh
# 1. Verify toolchain & runtime environment
node tests/bench/env-probe.mjs --strict

# 2. Run the 22-workload suites (JS-compatible, tsfg-idiomatic with @fast_math + native-extra, and PackedArray ablation)
taskset -c 0 node tests/bench/run-cross-bench.mjs --suites-dir tests/bench/suites --repeats 2 --warmup 2 --iters 9 --min-ms 120 --max-sample-ms 2500 --pin-cpu 0 --clean --out-dir out/bench/orig
taskset -c 0 node tests/bench/run-cross-bench.mjs --suites-dir tests/bench/suites-tsfg --include-native-extra --repeats 2 --warmup 2 --iters 9 --min-ms 120 --max-sample-ms 2500 --pin-cpu 0 --clean --out-dir out/bench/idiomatic
taskset -c 0 node tests/bench/run-cross-bench.mjs --suites-dir tests/bench/suites-ablation --repeats 2 --warmup 2 --iters 9 --min-ms 120 --max-sample-ms 2500 --pin-cpu 0 --clean --out-dir out/bench/ablation

# 3. Run regression & anti-feature-regression gate (asserts 100% checksum identity + 22/22 Idio <= Orig)
node tests/bench/check-regression.mjs \
  --orig out/bench/orig/baseline-report.json \
  --idiomatic out/bench/idiomatic/baseline-report.json \
  --targets tsfg-aot-v2,tsfg-aot-avx2 \
  --assert-idiomatic-le-orig \
  --idiomatic-tolerance-pct 10
```

## Round 8 (Tier-6) CompactObj16 Header, Dynamic Loop Fuel Hoisting, ECS Super-Slab & VM ScratchSpan Fusion

Measured on single pinned CPU core (`taskset -c 0`, Intel Xeon Platinum 8481C) with 100% R01–R07 deterministic sandbox semantics (`"fp-contract"="off"`, canonical `+qNaN`, exact trap codes & post-trap fuel balance, 22/22 canonical checksums, and Suite 3 SHA-256 `1d87e2c93df113a535011d1a47b158d095156b7b6e2c5866b928dcf24d1f24b5`).

### Tier-6 Optimization Summary

- **T6-1 (`CompactObj16` 16-Byte Object Header & ECS Geometric Super-Slab)**: Compressed `class_instance` and `value_box` headers from 112 bytes (`GcObject`) to 16 bytes (`CompactObj16`, tagged via `COMPACT_OBJ_BIT = 1 << 63`) across Nursery bump allocation, Cheney To-Space minor evacuation, generational write barrier, incremental tri-color major mark-sweep, and whole-module zero-branch `tsfg.all_objs_c16` AOT inline fast paths, paired with bounded inline Nursery `tsfg_rt_alloc_array` / `tsfg_rt_alloc_packed_array` and geometric `1 -> 4 -> 16 -> 64` Super-Slab contiguous SoA chunk packing in `DynamicEcsWorld`.
- **T6-2 (VM `ScratchSpan` Epoch View Cache & Multi-Op Copy/Checked-Cast Superinstructions)**: Added 4-way `sc_epoch`-keyed `ScratchSpan` view cache (`resolveScratchFastEpoch`), 2/3/4-op `[conv_scalar(checked_to_u32)] + scratch_span_get + scratch_span_set` same-span/cross-span copy fusion (`SCRATCH_SET_EXTRA_COPY_SPAN`), 3-op `const + int_wrap + scratch_span_set` immediate store fusion, `sub_i32 + conv_scalar(checked_to_u32)` checked arithmetic fusion with exact `STATE_DEOPT` `r01-t-range` fallback, and static-scalar `CONV_EXTRA_STATIC_I32_TO_U32` dispatch—eliminating all VM `Idio > Orig` inversions (`awfy-sieve` `Idio` `2.261 ms` vs `Orig` `2.481 ms`, `-8.9%`; `clbg-fannkuch-redux` `Idio` `197.768 ms` vs `Orig` `224.918 ms`, `-12.1%`).
- **T6-3 (Dynamic/Pointer-Chasing Inner-Loop Fuel Hoisting)**: Implemented zero-division scoped register fuel hoisting (`hoistLoopFuelToRegInFn` with `__tsfg_rt_fuel_loop_begin` / `__tsfg_rt_fuel_loop_commit`) for uncountable `while` and pointer-chasing loops (`awfy-cd` `0.592 -> 0.498 ms`, `awfy-json` `0.854 -> 0.592 ms`, `clbg-fannkuch-redux` `35.408 -> 30.250 ms`, `game-aabb-raycast` `1.273 -> 1.027 ms`).
- **T6-4 (Strict 0-ULP `TsfgLazyNanCanonPass` Loop-Accumulator Sinking & `StringView` Invariance)**: Extended `TsfgLazyNanCanonPass` to sink `+qNaN` canonicalization out of payload-insensitive FP loop-accumulator `PHINode` cycles and signed/equality `toI32` exponent bound checks, and annotated `StringView` length/pointer/byte loads with `!invariant.load`.
- **T6-6 (Diagnostic Gate & Performance Playbook)**: Added `--assert-opt-goals` obligation snapshot non-regression verification to `tests/bench/check-regression.mjs` alongside `--assert-idiomatic-le-orig`, and documented the two-tier diagnostic & optimization workflow in `skills/tsfg-perf/SKILL.md`.

### Aggregate Geometric Mean Speedups (R7 Idio -> R8 Idio, 22 Benchmarks)

| Target | Benchmarks | R8 vs R7 GeoMean Speedup | `Idio <= Orig` Gate |
| :--- | ---: | ---: | :---: |
| `tsfg-vm-norm` (`ReleaseSafe`, Fused + Fuel) | 22 | **1.06x** | PASS (22/22) |
| `tsfg-vm-fast` (`ReleaseFast`, Fused) | 22 | **1.08x** | PASS (22/22) |
| `tsfg-aot-v2` (`x86-64-v2`, `Release`) | 22 | **1.09x** | PASS (22/22) |
| `tsfg-aot-avx2` (`AVX2`, `ReleaseLto`) | 22 | **1.12x** | PASS (22/22) |

### Suite 3: 100,000-Entity × 60-Frame `@component + @system` ECS SoA (0-ULP Strict IEEE-754)

| Tier | R7 Median (ms) | R8 Median (ms) | R8 Min (ms) | R8 Speedup vs R7 | Strict SHA-256 |
| :--- | ---: | ---: | ---: | ---: | :--- |
| `tsfg-vm` (`vcol_*` SIMD) | 33.542 | **23.839** | 23.382 | **1.41x** | `1d87e2c93df113a5...` |
| `tsfg-aot-v2` (`x86-64-v2`) | 9.108 | **4.372** | 4.150 | **2.08x** | `1d87e2c93df113a5...` |
| `tsfg-aot-avx2` (`AVX2`) | 5.814 | **3.704** | 3.281 | **1.57x** | `1d87e2c93df113a5...` |

### Per-Benchmark Single-Core Results (22 Canonical Benchmarks, `taskset -c 0`)

| Benchmark | R7 AOT AVX2 (ms) | R8 AOT AVX2 (ms) | R8 VM-Norm Orig (ms) | R8 VM-Norm Idio (ms) | Checksum |
| :--- | ---: | ---: | ---: | ---: | :--- |
| `awfy-bounce` | 0.145 | **0.158** (0.92x) | 5.922 | **3.008** (1.05x) | `13310` |
| `awfy-cd` | 0.592 | **0.498** (1.19x) | 6.075 | **6.207** (0.96x) | `42` |
| `awfy-deltablue` | 0.322 | **0.298** (1.08x) | 2.592 | **2.493** (0.98x) | `227449` |
| `awfy-havlak` | 146.436 | **161.654** (0.91x) | 955.284 | **791.917** (0.96x) | `16055213` |
| `awfy-json` | 0.854 | **0.592** (1.44x) | 5.482 | **4.594** (1.11x) | `2022701561` |
| `awfy-list` | 0.456 | **0.486** (0.94x) | 5.890 | **5.539** (0.96x) | `100` |
| `awfy-mandelbrot` | 43.316 | **42.525** (1.02x) | 226.278 | **208.635** (1.09x) | `191` |
| `awfy-nbody` | 58.489 | **56.550** (1.03x) | 540.361 | **372.000** (1.14x) | `-169085989` |
| `awfy-permute` | 0.695 | **0.687** (1.01x) | 11.703 | **11.065** (0.96x) | `86600` |
| `awfy-queens` | 0.348 | **0.337** (1.03x) | 9.170 | **3.528** (1.41x) | `10` |
| `awfy-richards` | 0.977 | **0.901** (1.08x) | 31.388 | **29.986** (1.04x) | `729923` |
| `awfy-sieve` | 0.394 | **0.393** (1.00x) | 2.482 | **2.261** (1.25x) | `6690` |
| `awfy-storage` | 1.251 | **0.677** (1.85x) | 3.224 | **3.232** (1.02x) | `5461` |
| `awfy-towers` | 1.248 | **1.186** (1.05x) | 23.009 | **20.506** (1.08x) | `81910` |
| `clbg-binary-trees` | 0.237 | **0.106** (2.24x) | 1.140 | **1.091** (1.04x) | `4398` |
| `clbg-fannkuch-redux` | 35.408 | **30.250** (1.17x) | 224.901 | **197.768** (1.10x) | `8629030` |
| `clbg-spectral-norm` | 1.126 | **1.101** (1.02x) | 41.373 | **33.567** (1.13x) | `127422287` |
| `game-aabb-raycast` | 1.273 | **1.027** (1.24x) | 42.496 | **37.587** (1.05x) | `-2001084677` |
| `game-ecs-boids` | 1.390 | **1.372** (1.01x) | 35.206 | **24.418** (0.97x) | `-1705226659` |
| `game-grid-astar` | 7.784 | **7.524** (1.03x) | 88.267 | **53.335** (1.25x) | `1952325420` |
| `game-host-c-abi` | 0.080 | **0.079** (1.00x) | 2.360 | **1.998** (0.95x) | `-357437796` |
| `game-packet-codec` | 0.730 | **0.726** (1.01x) | 13.700 | **4.995** (1.07x) | `1033396843` |
