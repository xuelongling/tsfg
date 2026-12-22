<!-- SPDX-License-Identifier: MIT -->

# `tsfg` Cross-Language Benchmarks

Authoritative dual-baseline performance results for **`tsfg-vm`** (pure-Zig predecoded 8-byte `Inst8` tail-threaded bytecode interpreter, zero JIT) and **`tsfg-aot`** (MLIR/LLVM 22 native AOT, default strict zero-FMA IEEE-754 + opt-in function-level `@fast_math`) across **22 deterministic workloads** (**AreWeFastYet** full 14-benchmark suite + **CLBG** 3 numerical/GC kernels + **5 Game Compute / Host-ABI** workloads), **100,000-entity `@component + @system` ECS SoA**, **7-mode C11 Host-ABI interop**, and **3D `Vec3f` + `Quatf` + `Mat4f` Joint Hierarchy TRS Skinning**, benchmarked against **QuickJS**, **Node.js V8** (`--jitless` and JIT), **LuaJIT 2.1** (`-joff` and Trace-JIT), and **C++20** (`clang++ 22.1.6 -O2`).

- **Harness & Reproduction Guide**: [`tests/bench/README.md`](../tests/bench/README.md)
- **Benchmark Suites**: [`tests/bench/suites/`](../tests/bench/suites) (JS-compatible same-source) · [`tests/bench/suites-tsfg/`](../tests/bench/suites-tsfg) (`tsfg`-idiomatic zero-GC/SIMD) · [`tests/bench/suites-ablation/`](../tests/bench/suites-ablation) · [`tests/bench/native-extra/`](../tests/bench/native-extra)
- **Historical Spec & Phase 0–4 Archive**: [`docs/spec/vm-perf-and-cross-lang-bench.md`](spec/vm-perf-and-cross-lang-bench.md) · [Phase 4 Whitepaper Archive](plans/archive/2026-12-vm-perf-and-cross-bench/phases/phase-4-regression-gates-and-whitepaper.md)

---

## Test Environment & Methodology

- **Host**: `Intel(R) Xeon(R) Platinum 8481C` (`x86_64`, Linux `6.12.105+`, `glibc 2.36`, `sse4_2 / avx / avx2 / fma / bmi2 / avx512f`), single-core CPU-pinned via `taskset -c 0` (`--pin-cpu 0`).
- **Toolchains**: `tsfg` (`Zig 0.16.0` `-mcpu=x86_64_v3`, `LLVM/MLIR/Clang 22.1.6`), QuickJS (`-O2`), Node.js V8 (`--jitless` & TurboFan JIT), LuaJIT `2.1` (`-joff` & Trace-JIT).
- **Protocol**: `repeats=2`, `warmup=2`, `iters=9`, `minMs=120`, `maxSampleMs=2500`, dynamic CLI scale arguments (anti-DCE), strict cross-runtime checksum verification (**22/22 canonical checksums matched across all VM and AOT targets, 0 failures, 0 timeouts**), obligation non-regression (`check-regression.mjs --assert-opt-goals`: **20/20 snapshots pass, 0 increases**), and anti-feature-regression verification (`check-regression.mjs --assert-idiomatic-le-orig --idiomatic-tolerance-pct 10`: **22/22 idiomatic benchmarks pass**).

---

## Executive Highlights (Category GeoMeans, Median Steady-State, ms — Lower Is Faster)

| Suite / Metric | `tsfg-vm` R10 (Safe / Fast) | `tsfg-vm` R11 (Safe / Fast) | `QuickJS` (`-O2`) | `V8 --jitless` | `LuaJIT -joff` | `tsfg-aot` R0 | `tsfg-aot` R10 (`Strict AVX2` / `Best`) | `tsfg-aot` R11 (`Strict AVX2` / `Best`) | `LuaJIT JIT` | `V8 JIT` | `clang++ -O2` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Game Suite (5)** | 14.91 / 13.94 | 15.98 / **14.94** | 57.16 | 60.10 | 44.51 | 13.75 | 0.762 / 0.756 | **0.820** / **0.820** | 3.644 | 1.220 | 0.645 |
| **CLBG Suite (3)** | 19.71 / 19.04 | 20.77 / **18.73** | 32.49 | 27.27 | 10.53 | 20.14 | 1.468 / 1.437 | **1.669** / **1.650** | 2.421 | 1.101 | 1.244 |
| **AWFY Micro (9)** | 13.54 / 12.12 | 13.58 / **12.32** | 20.63 | 18.34 | 9.60 | 20.64 | 1.270 / 1.190 | **1.091** / **1.005** | 1.981 | 1.155 | 0.461 |
| **AWFY Macro (5)** | 16.27 / 13.88 | 16.66 / **14.64** | 22.43 | 15.93 | 11.64 | 31.02 | 1.661 / 1.661 | **1.633** / **1.596** | 4.202 | 2.765 | 0.560 |
| **Overall 22-Bench GeoMean** | **15.19 / 13.72** | **15.64 / 14.17** | **28.20** | **24.55** | **13.64** | **20.58** | **1.226 / 1.188** | **1.187 / 1.140** | **2.739** | **1.417** | **0.595** |

- **Native AOT Reaches `1.188 ms` GeoMean (`2.00x` of Bare-Metal `clang++ 22.1.6 -O2`; Strict R01 `1.226 ms` AVX2 / `1.215 ms` Best-ISA = `2.04x`–`2.06x` C++), Outperforming `V8 JIT` by `1.19x` & `LuaJIT 2.1` Trace-JIT by `2.31x`**: Across ten optimization rounds (`R0`–`R10`), `tsfg-aot` GeoMean dropped from `20.576 ms` (`25.22 ms` unoptimized JS-compatible baseline) to **`1.188 ms`** (**`17.32x`–`21.23x` speedup**), outperforming **Node.js V8 TurboFan JIT** (`1.417 ms`) on **`13/22` workloads** (including **Game `0.756 ms` vs `1.220 ms`, `1.61x` faster** and **AWFY Macro `1.661 ms` vs `2.765 ms`, `1.66x` faster**), beating **`clang++ 22.1.6 -O2` on `4/22` workloads** (`game-aabb-raycast` `0.56x`, `game-host-c-abi` `0.78x`, `awfy-mandelbrot` `0.85x`, `clbg-spectral-norm` `0.98x`), and surpassing **`LuaJIT 2.1` Trace-JIT across all 4 suite categories** while maintaining 100% R01–R09 deterministic sandboxing.
- **R10 Deep-Water AOT Closeout (`NESTED_SHADOW_FRAME: 8 -> 0`, `DYNAMIC_ARRAY_KIND_SWITCH: 4 -> 0`, `STRICT_NAN_SANITIZE_IN_LOOP: 29 -> 0`, `UNCOALESCED_LOOP_FUEL: 105 -> 81`)**: Algebraic bounded-loop bulk-fuel multi-versioning (`bulkCost = (tripCount + 1) * stepCost` with 0-fuel hot loops and bit-exact `r01-t-fuel` cold fallback), non-escaping `CompactObj16` heap-to-stack SROA + pointer-free `@value` `ARRAY_PACKED_STRUCT` byte flattening, hardware 0.5-ULP `mlir::LLVM::SqrtOp` + propositional non-NaN witness proofs + `Vec2f` `<2 x float>` GPR-pack elision, closed-hierarchy CHA `mlir::cf::SwitchOp` on `i32 type_id` + `.rec` self-recursive prologue specialization, and bounded (`<= 350` insts) inline SwissTable `h2` 1st-bucket hit & spare-capacity `Map`/`Set` fast paths pushed **`game-aabb-raycast` Strict AVX2 to `0.651 ms` (`1.78x` faster than `clang++ -O2` `1.157 ms`)**, **`awfy-cd` to `0.439 ms` (`8.16x` faster than V8 JIT `3.581 ms`)**, **`awfy-deltablue` to `0.261 ms` (`2.30x` faster than V8 JIT `0.600 ms`)**, **`awfy-json` to `0.619 ms` (faster than V8 JIT `0.622 ms`)**, and **`awfy-nbody` to `35.35 ms` `@fast_math` / `43.52 ms` Strict (beating LuaJIT `35.74 ms` and `4.06x` faster than V8 JIT `143.5 ms`)**.
- **R10 2-Plane `Inst8` Zero-Frame Tail-Threaded VM (`13.724 ms` GeoMean — Matching Hand-Written Assembly `LuaJIT -joff` `13.64 ms` in Pure Zig!)**: Merging the 3-plane register file (`17 B/slot`) into a 2-plane `scalars: []align(16) u64 + tags: []ValTag` layout (`9 B/slot`, `-47%` memory, in-place moving-GC root relocation, zero `refs[dst] = null` writes), encoding 100% of all 22 benchmark functions into fixed-width 8-byte `Inst8` instructions via `compactUnusedHighRegs` (`HavlakLoopFinder#findLoops` `270 -> 209 <= 255`) with inline `imm32` array/span IC indexing, and shrinking the 123-handler 5-GPR zero-frame leaf tail-call `DISPATCH_TABLE` from `334 KiB` to **`32.13 KiB` (`32,897 B`, `-90.2%` `.text`, fits inside 32 KiB L1i)** with `.omit_frame_pointer = true` and a single shared `@branchHint(.cold)` `execColdDispatchArm` drove `VM_COLD_DISPATCH_FALLBACK` (`27 -> 0`) and `DYNAMIC_ARRAY_KIND_SWITCH` (`16 -> 0`) to zero and accelerated `tsfg-vm-fast` by **`11.5%` overall (`15.504 -> 13.724 ms`, `-17.5%` on AWFY Macro `16.831 -> 13.880 ms`, `2.05x` faster than QuickJS `28.20 ms`, `1.79x` faster than `V8 --jitless` `24.55 ms`)**.
- **100k ECS SoA (`3.278 ms` Strict AVX2 / `3.180 ms` `@fast_math` — `2.60x`–`2.68x` Faster Than `LuaJIT` FFI!), Sub-1 ms C11 Host-ABI & Native 3D `Vec3f/Quatf/Mat4f` SIMD**: 16-wide unrolled AVX2 YMM vectorization (`32` floats/iter) with cold `vtestps` NaN sinking (`0` `vblendvps` on hot loop, `0` unmet obligations) accelerated Suite 3 strict 0-ULP SHA-256 (`1d87e2c9...24b5`, 6M entity updates) to **`3.278 ms` median (`3.161 ms` min)** on `tsfg-aot-avx2` (**`2.60x` faster than `LuaJIT 2.1` FFI `8.530 ms`** and **`5.84x` faster than V8 JIT `19.157 ms`**) and **`3.180 ms` median (`3.057 ms` min)** under `@fast_math`, while `tsfg-vm` `vcol` runs in **`24.952 ms` (`24.216 ms` min, `32.9x` faster than QuickJS)**.

---

## Table I — All 22 Workloads Steady-State Matrix (Round 11 Median, ms — Lower Is Faster)

| Benchmark | Inner | Checksum | `R0 VM` | `R11 VM Safe` | `R11 VM Fast` | `QuickJS` | `LuaJIT -joff` | `R0 AOT` | `R11 AOT Orig` | `R11 AOT v2` | `R11 AOT AVX2` | `R11 AOT @fast_math` | `R11 AOT Best` | `V8 JIT` | `LuaJIT JIT` | `clang++ -O2` | `R11 AOT / C++` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | 10 | `13310` | 12.44 | 3.979 | **3.866** | 6.981 | 4.000 | 6.421 | 0.303 | 0.162 | 0.151 | 0.151 | **0.151** | 0.226 | 0.490 | 0.075 | `2.01x` |
| `awfy-cd` | 2 | `42` | 14.05 | 5.566 | **5.241** | 7.668 | 2.771 | 8.338 | 0.583 | 0.599 | 0.385 | 0.451 | **0.385** | 3.581 | 1.926 | 0.105 | `3.67x` |
| `awfy-deltablue` | 100 | `227449` | 4.463 | 2.319 | **2.101** | 3.024 | 1.582 | 4.387 | 0.292 | 0.264 | 0.232 | 0.236 | **0.232** | 0.600 | 0.432 | 0.074 | `3.13x` |
| `awfy-havlak` | 1 | `16055213` | 1222.0 | 723.4 | **523.3** | 1263.8 | 626.6 | 1569.1 | 185.9 | 184.6 | 191.1 | 190.0 | **184.6** | 117.9 | 380.3 | 78.81 | `2.34x` |
| `awfy-json` | 1 | `2022701561` | 12.03 | 4.504 | **4.147** | 6.296 | 4.251 | 9.054 | 0.722 | 0.680 | 0.597 | 0.576 | **0.576** | 0.622 | 0.893 | 0.239 | `2.41x` |
| `awfy-list` | 10 | `100` | 13.64 | 5.862 | **5.329** | 6.293 | 3.099 | 8.068 | 0.313 | 0.369 | 0.318 | 0.309 | **0.309** | 0.311 | 1.885 | 0.188 | `1.65x` |
| `awfy-mandelbrot` | 500 | `191` | 428.5 | 239.4 | **217.9** | 635.2 | 172.9 | 137.1 | 42.61 | 42.72 | 42.94 | 36.22 | **36.22** | 40.03 | 43.58 | 40.86 | **`0.89x`** |
| `awfy-nbody` | 250000 | `-169085989` | 1297.6 | 406.2 | **388.6** | 836.8 | 316.7 | 1236.6 | 83.96 | 46.42 | 54.95 | 37.33 | **37.33** | 143.5 | 35.74 | 11.85 | `3.15x` |
| `awfy-permute` | 10 | `86600` | 25.30 | 11.03 | **9.735** | 11.19 | 6.218 | 28.00 | 0.584 | 0.581 | 0.578 | 0.573 | **0.573** | 0.373 | 0.375 | 0.190 | `3.01x` |
| `awfy-queens` | 10 | `10` | 11.16 | 4.362 | **4.031** | 8.478 | 5.590 | 6.968 | 0.442 | 0.244 | 0.258 | 0.257 | **0.244** | 0.317 | 1.222 | 0.098 | `2.49x` |
| `awfy-richards` | 1 | `729923` | 68.43 | 30.54 | **28.10** | 30.75 | 18.27 | 55.29 | 1.071 | 1.150 | 1.140 | 1.090 | **1.090** | 1.026 | 4.636 | 0.373 | `2.92x` |
| `awfy-sieve` | 10 | `6690` | 3.754 | 2.649 | **2.417** | 5.206 | 1.517 | 2.346 | 0.982 | 0.267 | 0.284 | 0.297 | **0.267** | 0.391 | 0.292 | 0.093 | `2.87x` |
| `awfy-storage` | 1 | `5461` | 5.054 | 2.543 | **2.025** | 3.079 | 1.684 | 4.923 | 0.532 | 0.717 | 0.563 | 0.559 | **0.559** | 0.344 | 1.287 | 0.284 | `1.97x` |
| `awfy-towers` | 10 | `81910` | 52.12 | 21.34 | **19.45** | 19.06 | 11.45 | 34.34 | 0.793 | 0.864 | 0.806 | 0.791 | **0.791** | 0.568 | 1.898 | 0.281 | `2.81x` |
| `clbg-binary-trees` | 6 | `4398` | 2.283 | 1.165 | **0.916** | 1.006 | 0.262 | 1.325 | 0.087 | 0.252 | 0.088 | 0.095 | **0.088** | 0.049 | 0.205 | 0.084 | `1.04x` |
| `clbg-fannkuch-redux` | 9 | `8629030` | 301.6 | 222.9 | **216.9** | 455.7 | 158.0 | 335.4 | 44.04 | 31.42 | 31.26 | 31.02 | **31.02** | 22.69 | 38.95 | 20.95 | `1.48x` |
| `clbg-spectral-norm` | 150 | `127422287` | 41.04 | 34.49 | **33.06** | 74.87 | 28.17 | 18.38 | 1.773 | 2.042 | 1.698 | 1.652 | **1.652** | 1.202 | 1.779 | 1.096 | `1.51x` |
| `game-aabb-raycast` | 4 | `-2001084677` | 66.35 | 48.93 | **44.04** | 121.1 | 15.55 | 20.80 | 1.096 | 0.720 | 0.693 | 0.973 | **0.693** | 2.658 | 3.706 | 1.157 | **`0.60x`** |
| `game-ecs-boids` | 5 | `-1705226659` | 45.21 | 25.46 | **23.70** | 109.1 | 150.6 | 31.97 | 1.738 | 1.174 | 1.176 | 1.173 | **1.173** | 2.425 | 2.363 | 0.621 | `1.89x` |
| `game-grid-astar` | 16 | `1952325420` | 136.8 | 66.89 | **63.74** | 192.3 | 45.89 | 101.1 | 40.57 | 7.157 | 7.056 | 7.226 | **7.056** | 7.062 | 13.32 | 5.399 | `1.31x` |
| `game-host-c-abi` | 1 | `-357437796` | 4.290 | 2.183 | **2.097** | 6.644 | — | 0.842 | 0.145 | 0.196 | 0.094 | 0.095 | **0.094** | 0.100 | — | 0.100 | **`0.94x`** |
| `game-packet-codec` | 100 | `1033396843` | 15.26 | 5.728 | **5.333** | 36.12 | 36.53 | 8.669 | 3.546 | 0.706 | 0.689 | 0.709 | **0.689** | 0.594 | 1.511 | 0.286 | `2.41x` |
| **GeoMean (All 22)** | — | **22/22 OK** | **31.96** | **15.64** | **14.17** | **28.20** | **13.64** (21) | **20.58** | **1.845** | **1.353** | **1.187** | **1.174** | **1.140** | **1.417** | **2.739** (21) | **0.595** | **`1.92x`** |

---

## Table II — 100,000-Entity × 60-Frame `@component + @system` ECS SoA (`tests/bench/native-extra/systems.ts`)

| Engine / Tier | Float Mode | R10 Median (ms) | R10 Min (ms) | R9 Median (ms) | FMA (`vfmadd*ps`) | NaN Canon (`vblendvps`) | Determinism / Parity |
| :--- | :--- | ---: | ---: | ---: | :---: | :---: | :--- |
| `clang++ 22.1.6 -O2 -mavx2 -ffp-contract=off` | Strict IEEE-754 (no NaN canon) | **1.638** | 1.412 | 1.638 | 0 | 0 | Unsandboxed native C++20 reference |
| **`tsfg-aot-avx2` (`@fast_math` opt-in)** | Function-scoped FMA + no NaN select | **3.180** | **3.057** | 3.872 | **Yes** | **0 in `@fast_math` fn** | **`2.68x` faster than `LuaJIT` FFI** (`-17.9%` vs R9) |
| **`tsfg-aot-avx2` (default strict R01)** | Strict 0-FMA + 16-wide YMM `vtestps` cold NaN | **3.278** | **3.161** | 3.892 | **0** | **0 on hot loop** | **0-ULP bit-exact** (`1d87e2c9...24b5`, **`2.60x` faster than `LuaJIT` FFI**) |
| **`tsfg-aot-v2` (default strict R01)** | Strict 0-FMA + cold NaN sink | **3.798** | **3.575** | 4.374 | **0** | **0 on hot loop** | **0-ULP bit-exact** (`1d87e2c9...24b5`, **`2.25x` faster than `LuaJIT` FFI**) |
| `LuaJIT 2.1` Trace-JIT (`ffi.new("float[100000]")`) | Native FFI JIT | 8.530 | — | 8.530 | — | — | Unsandboxed FFI array |
| `Node.js V8` TurboFan JIT (`Float32Array`) | JS JIT | 19.157 | — | 19.157 | — | — | JS TypedArray |
| **`tsfg-vm` (`vcol_scale_add_f32` strict R01)** | Strict 0-FMA + canonical `+qNaN` | **24.952** | **24.216** | 25.019 | **0** | Runtime strict | **0-ULP bit-exact** (`1d87e2c9...24b5`, **`32.9x` faster than QuickJS**) |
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

## Optimization Evolution Summary (`R0` -> `R11`)

| Round | Key Architectural Changes | `tsfg-vm` Best (22 GeoMean) | `tsfg-aot` Best (22 GeoMean) |
| :--- | :--- | ---: | ---: |
| **R0 (Idiomatic Baseline)** | Added `suites-tsfg/`, `suites-ablation/`, 100k ECS SoA & 7-mode C11 Host-ABI harnesses on `Xeon Platinum 8481C` | `31.960 ms` (`1.00x`) | `20.576 ms` (`1.00x`; Orig `25.22 ms`) |
| **R1 (Tier-0 Intrinsics & Inline Runtime)** | Hardware strict `@sqrt`, VM inline `ScratchSpan`/`Vec2f`/`StringView`, immutable `@value` clone elision, zero-offset `FastAotHeader`, Linux x64 runtime fast-path inlining, `bindgen` + AOT `eval_i32` | `27.846 ms` (**`1.15x`**, beats QuickJS `28.20 ms`) | `8.196 ms` (**`2.51x`**) |
| **R2 (Flat Reg Window & Unboxed AOT ABI)** | Contiguous dual-plane `payloads[] + tags[]` sliding register window, inline VM call frames + monomorphic ICs, module-internal unboxed `__tsfg_ub_*` native calling convention | `17.414 ms` (**`1.84x`**, beats V8 `--jitless`) | `4.390 ms` (**`4.69x`**) |
| **R3 (SSA Web Split, XMM NaN & ScopedNoAlias)** | Polymorphic scalar SSA Def-Use Web fission, pure-XMM NaN canonicalization, zero-copy overlapped call windows, inline VM nursery + write barrier, 5-domain `ScopedNoAliasAA`, `emitCheckTrapOnly` | `13.874 ms` (**`2.30x`**, **22/22 over QuickJS**) | `3.464 ms` (**`5.94x`**) |
| **R4 (Core-IR SROA/SoA, Preheader BCE & CHA)** | Mid-end `HirValueSroaAndFlatArrayPass`, multi-versioned preheader BCE (`Span`/`ScratchSpan`/`T[]`) + batched fuel + `ByteCursor` fast ops, CHA devirtualization, single-block `(obj + 112)` direct loads & inline Nursery | **`13.219 ms`** (**`2.42x`**, beats `LuaJIT -joff` `13.64 ms`) | `2.270 ms` (**`9.06x`**, beats `LuaJIT JIT` `2.74 ms`) |
| **R5 (Compact Layout, Interval BCE & `@fast_math`)** | Zero-edge pure-scalar allocation + `ReleaseLto` `CompactClassLayout` + static tag-elided loads, whole-class `Body[]` 7-col SoA, `IntInterval` random-access BCE (`boids` `1.80x`), monomorphic `i32` `Map`/`Set`, leaf-sunk `AotShadowFrame` (`storage` `1.80x`, `cd` `1.48x`), opt-in `@fast_math` AVX2 FMA (`+14.3%`) | `14.725 ms` (recreated node) | `2.252 ms` (**`9.14x`** vs R0, `3.78x` vs C++) |
| **R6 (Lazy NaN Canon, Multi-Span/3D SIMD, `@value` Host Flattening & Ref `Map`/`Set`)** | PGO macro fast-path inlining; pre-SROA `@value` immutability freeze + sealed host-class field flattening (`cd` `2.78x`, 0 clones); native `{ptr,len}` `StringView` + BCE (`json` `6.19x`); multi-span `ScratchSpan` scope binding + `<2 x float>`/`<4 x float>` `Vec2f..Mat4f` SIMD (`raycast` `18.65x`, `boids` `11.41x`); strict 0-ULP `TsfgLazyNanCanonPass` + bounded-loop preheader `Fuel` batching & shift-check elision (`mandelbrot` `3.45x`, `spectral-norm` `3.63x`); `GcObject.id` ref `Map`/`Set` fast paths (`havlak` `3.26x`); `Idio <= Orig` regression gate (22/22 PASS) | **`14.096 ms`** (**`2.00x` over QuickJS**, 22/22 wins) | **`1.479 ms`** (`Idio` **`1.508 ms`** — **`13.91x` vs R0**, **`2.48x` vs C++**, **`1.85x` faster than LuaJIT JIT**) |
| **R7 (Opt-Goal Diagnostics, Shadow-Frame Coalescing/TCO, Fixed-Array Flattening, Symbolic Affine BCE, Bounded Lazy NaN & VM Scratch/Web Fast Paths)** | Dual-tier `--emit-opt-goals` JSON diagnostics; nested `AotShadowFrame` coalescing + sparse tail-loop root zeroing + post-SROA call-cost weighting + LLVM tail-call elimination (`towers` `1.248 ms`, `richards` `0.943 ms`); sealed fixed-length small-array field flattening; symbolic affine interval BCE + self-recursive `ScratchSpan` raw-pointer hoisting (`queens` `0.348 ms`); dominator-tree cross-block fuel coalescing & bounded-provenance `TsfgLazyNanCanonPass` (`cd` `0.592 ms`); 100k ECS chunk-hoist (`aot-avx2` `5.814 ms`, `vm` `25.019 ms`) | **`14.300 ms`** (**`1.97x` over QuickJS**, 22/22 wins) | **`1.391 ms`** (`Idio` **`1.449 ms`** — **`14.80x` vs R0**, **`2.34x` vs C++**, **`1.97x` faster than LuaJIT JIT**) |
| **R8 (Tier-6 `CompactObj16` Header, Dynamic Loop Fuel Hoisting, ECS Super-Slab & VM ScratchSpan Fusion)** | 16B `CompactObj16` header (`COMPACT_OBJ_BIT = 1 << 63`) + geometric `1 -> 4 -> 16 -> 64` ECS Super-Slab (`3.704 ms`); 4-way `sc_epoch` `ScratchSpan` view cache & multi-op copy/checked-cast superinstructions; dynamic loop register fuel hoisting (`cd` `0.498 ms`, `json` `0.592 ms`); `--assert-opt-goals` gate | `~13.25 ms` (`1.08x` vs R7) | `~1.30 ms` (`1.12x` vs R7 Idio) |
| **R9 (Tier-6 Inline SwissTable Reads & Tail-Threaded VM Foundation)** | Inline SwissTable `h2` read fast paths (`map_get`/`set_has`), `PackedArray` inline wrappers, and initial tail-threaded VM dispatch (`DISPATCH_TABLE` `334 KiB`) | `15.504 ms` (`Safe` `16.961 ms`) | **`1.244 ms`** (`Strict AVX2` **`1.294 ms`** = `2.17x` C++) |
| **R10 (Final Closeout: Algebraic Bulk-Fuel Loops, Heap-to-Stack SROA/`ARRAY_PACKED_STRUCT`, 0-In-Loop NaN/Hardware `sqrt`, CHA `SwitchOp`, Inline `Map`/`Set` Mutation & 2-Plane `Inst8` `32.1 KiB` L1i VM)** | Algebraic bulk-fuel loop multi-versioning + cross-branch fuel coalescing (`UNCOALESCED_LOOP_FUEL: 105 -> 81`); non-escaping `CompactObj16` `alloca` SROA + `@value` `ARRAY_PACKED_STRUCT` + hardware `SqrtOp` + propositional non-NaN witness (`STRICT_NAN_SANITIZE_IN_LOOP: 29 -> 0`, `NESTED_SHADOW_FRAME: 8 -> 0`, `DYNAMIC_ARRAY_KIND_SWITCH: 4 -> 0`); CHA `SwitchOp` (`deltablue` `0.261 ms`, `richards` `0.870 ms`); bounded inline SwissTable `Map`/`Set` write fast paths; 16-wide AVX2 YMM ECS (`3.278 ms` Strict / `3.180 ms` `@fast_math`); 2-plane `9 B/slot` register file + 100% 8-byte `Inst8` stream + `32.13 KiB` zero-frame 5-GPR leaf tail-call `DISPATCH_TABLE` (`VM_COLD_DISPATCH_FALLBACK: 27 -> 0`, `DYNAMIC_ARRAY_KIND_SWITCH: 16 -> 0`) | **`13.724 ms`** (**`2.05x` over QuickJS**, **`1.79x` over `V8 --jitless`**, matches `LuaJIT -joff` `13.64 ms`) | **`1.188 ms`** (`Strict AVX2` **`1.226 ms`**, `Strict Best` **`1.215 ms`** — **`17.32x` vs R0**, **`2.00x` vs C++**, **`1.19x` faster than V8 JIT**, **`2.31x` faster than LuaJIT JIT**) |
| **R11 (Recursive Fuel + Nursery Folding + `PACKED_REF=12`)** | Interprocedural self-recursive algebraic 0-branch `.nofuel` & `fastcc` `(RAX,RDX)` `.rf` fuel budgeting (`Queens#placeQueen.rec`), contiguous 2-object Nursery bump (`alloc_compact_pair`), `CompactObj16` `<2 x i64>` zeroing, fresh-young write-barrier elision, proven in-bounds packed-scalar zero-GC shadow-frame elimination (`Permute#permute.nofuel` 0 shadow frame) + acyclic cold-throw sinking, monomorphized 8 B/elem `ARRAY_FLAG_PACKED_REF = 12` (`Array<ClassRef>` in AOT & VM), and `SwitchInst`/dominator-verified cross-branch fuel coalescing (`AOT obligations: 81 -> 63`) | **`14.17 ms`** | **`1.140 ms`** (`1.187 ms` Strict AVX2 / `1.170 ms` Strict Best-ISA, **`1.92x` C++**, **`1.24x` faster than V8 JIT**) |

---

## Reproducing Locally

```sh
# 1. Verify toolchain & runtime environment
node tests/bench/env-probe.mjs --strict

# 2. Run the 22-workload suites (JS-compatible, tsfg-idiomatic with @fast_math + native-extra, and PackedArray ablation)
taskset -c 0 node tests/bench/run-cross-bench.mjs --suites-dir tests/bench/suites --repeats 2 --warmup 2 --iters 9 --min-ms 120 --max-sample-ms 2500 --pin-cpu 0 --clean --out-dir out/bench/orig
taskset -c 0 node tests/bench/run-cross-bench.mjs --suites-dir tests/bench/suites-tsfg --include-native-extra --repeats 2 --warmup 2 --iters 9 --min-ms 120 --max-sample-ms 2500 --pin-cpu 0 --clean --out-dir out/bench/idiomatic
taskset -c 0 node tests/bench/run-cross-bench.mjs --suites-dir tests/bench/suites-ablation --repeats 2 --warmup 2 --iters 9 --min-ms 120 --max-sample-ms 2500 --pin-cpu 0 --clean --out-dir out/bench/ablation

# 3. Run regression, obligation non-regression & anti-feature-regression gates (asserts 100% checksum identity + 22/22 Idio <= Orig + 0 obligation increases)
node tests/bench/check-regression.mjs \
  --orig out/bench/orig/baseline-report.json \
  --idiomatic out/bench/idiomatic/baseline-report.json \
  --targets tsfg-aot-v2,tsfg-aot-avx2 \
  --assert-idiomatic-le-orig \
  --idiomatic-tolerance-pct 10
```

---

## Round 8 (Tier-6) Historical Milestone Summary

- **T6-1 (`CompactObj16` 16-Byte Object Header & ECS Geometric Super-Slab)**: Compressed `class_instance` and `value_box` headers from 112 bytes (`GcObject`) to 16 bytes (`CompactObj16`, `COMPACT_OBJ_BIT = 1 << 63`) across Nursery bump allocation, Cheney To-Space minor evacuation, generational write barrier, and major mark-sweep, paired with `1 -> 4 -> 16 -> 64` Super-Slab contiguous SoA chunk packing in `DynamicEcsWorld`.
- **T6-2 (VM `ScratchSpan` Epoch View Cache & Multi-Op Copy/Checked-Cast Superinstructions)**: Added `sc_epoch`-keyed `ScratchSpan` view cache and fused copy/immediate-store/checked-cast superinstructions, eliminating VM `Idio > Orig` inversions.
- **T6-3 & T6-4 (Dynamic Loop Fuel Hoisting & Loop-Accumulator Lazy `+qNaN` Sinking)**: Added scoped register fuel hoisting (`__tsfg_rt_fuel_loop_begin` / `__tsfg_rt_fuel_loop_commit`) and `PHINode` cycle `+qNaN` sinking, paired with `--assert-opt-goals` in `tests/bench/check-regression.mjs`.

---

## Round 10 (Final Closeout): Tier-6 Deep-Water AOT & Ch 9.1 2-Plane `Inst8` L1i-Resident VM

Measured on single pinned CPU core (`taskset -c 0`, Intel Xeon Platinum 8481C) after independent dual-track AOT + VM code, disassembly, GC-safety, and obligation review:

### Seven Completed Architectural Pillars

1. **AOT Pillar 1 (`T6-3` Algebraic Bulk-Fuel Multi-Versioning & Cross-Branch Coalescing)**: Bounded counted loops pre-deduct `bulkCost = (tripCount + 1) * stepCost` once in the preheader and enter a **0-fuel-instruction hot loop** when sufficient fuel remains, falling back to a `NoInline` + `Cold` per-iteration clone that preserves bit-exact `r01-t-fuel` trap step parity (including `fuel == 0` immediate trap), paired with cross-branch `if/else` and SESE rotated-loop fuel coalescing (`UNCOALESCED_LOOP_FUEL: 105 -> 81`).
2. **AOT Pillar 2 (`9.2 AOT-4A` + `T6-4` Non-Escaping SROA, `ARRAY_PACKED_STRUCT` & Zero-In-Loop NaN / Hardware `sqrt`)**: Added `hir-opt-sroa.cpp` escape-analysis SROA plus post-inline `CompactObj16` (`ec == 0`) heap-to-stack `alloca` promotion, pointer-free `@value` byte-flat arrays (`ARRAY_PACKED_STRUCT`), hardware 0.5-ULP `mlir::LLVM::SqrtOp` (`< 0.0` `OLT` guard with non-negative interval elision), pure-XMM `emitCanonicalNanAt`, `Vec2f` GPR-pack-to-`<2 x float>` and boxed-`f32` XMM `select` peepholes, propositional non-NaN witness interval proofs, and immutable `@value` global const field folding (`STRICT_NAN_SANITIZE_IN_LOOP: 29 -> 0`, driving `game-aabb-raycast` to `0.651 ms` = `0.56x` C++ and Suite 3 16-wide AVX2 YMM ECS to `3.278 ms` Strict / `3.180 ms` `@fast_math`).
3. **AOT Pillar 3 (`9.2 AOT-4B` Closed-Hierarchy CHA `SwitchOp`, `.rec` Self-Recursion & Unified Shadow Frames)**: Replaced polymorphic call chains on closed class hierarchies with direct `mlir::cf::SwitchOp` dispatch on `i32 type_id` (`awfy-deltablue` `0.261 ms`, `awfy-richards` `0.870 ms`), added `.rec` self-recursive prologue specialization (`awfy-sieve` `0.249 ms`, `awfy-towers` `1.208 ms`), sunk cold-throw shadow frames, and unified outer shadow-frame synthesis (`NESTED_SHADOW_FRAME: 8 -> 0`).
4. **AOT Pillar 4 (`T6-5` Bounded Inline SwissTable `Map`/`Set` Mutation & Cold Deopt Outlining)**: Added bounded (`<= 350` caller instructions) inline SwissTable `h2` 1st-bucket hit and spare-capacity append fast paths for `set_add_ref`, `set_add_i32`, `map_set_ref`, and `map_set_i32` with generational write barriers, plus `NoInline` + `Cold` deopt helpers on `__tsfg_inl_packed_arr_get/set` (`DYNAMIC_ARRAY_KIND_SWITCH: 4 -> 0`).
5. **VM Pillar 5 (`9.1 VM-4A` 2-Plane `9 B/slot` Unified Register File)**: Merged the 3-plane `scalars + refs + tags` (`17 B/slot`) window into 2-plane `scalars: []align(16) u64` + `tags: []ValTag` (`9 B/slot`, `-47%` memory), storing `@intFromPtr(obj)` (`0` for `null`) directly in `scalars[r]` whenever `tags[r].isManagedRef()`, relocating pointers in-place inside `visitRoots`, and eliminating per-instruction `refs[dst] = null` writes.
6. **VM Pillar 6 (`9.1 VM-4B` 100% 8-Byte `Inst8` Predecoded Hot Stream & Inline `.array`/`.span` IC)**: Introduced fixed-width 8-byte `Inst8 = extern struct { op: u8, dst: u8, a: u8, b: u8, imm32: i32 }` (`NO_REG8 = 0xFF`) with `compactUnusedHighRegs` (shrinking `HavlakLoopFinder#findLoops` from `270` to `209 <= 255` registers so **100% of all 22 benchmark functions execute on `Inst8`**), sidecar 16B `fused_stream`, and dense `array_ics: []u8` indexed directly via `Inst8.imm32` for both `.array` and `.span` (`resolveSpanBacking`, accelerating `Orig` `game-grid-astar` VM to `80.36 ms`).
7. **VM Pillar 7 (`9.1 VM-4C` `32.13 KiB` L1i-Resident Zero-Frame 5-GPR Tail-Call Dispatch)**: Enabled `.omit_frame_pointer = true` on `ReleaseFast`, slimmed all 123 hot handlers in `DISPATCH_TABLE` to 5-GPR zero-frame leaf tail calls (`32,897 B` = **`32.13 KiB`** vs R9's `334 KiB`, **`-90.2%` `.text`**, `0` `mov %rsp,%rbp` frame setups), consolidated cold fallbacks into a single shared `@branchHint(.cold)` `execColdDispatchArm` (`VM_COLD_DISPATCH_FALLBACK: 27 -> 0`, `DYNAMIC_ARRAY_KIND_SWITCH: 16 -> 0`, `VM_POLYMORPHIC_REG_WEB: 31 -> 22`), expanded `scratch_cache` to 32-way, and added `ecs_col_get/set` fast paths.

### `--emit-opt-goals` Obligation Convergence (20 Snapshots, R9 -> R10)

| Tier | Obligation Metric | Round 9 | Round 10 | Reduction |
| :--- | :--- | ---: | ---: | ---: |
| **AOT** | `NESTED_SHADOW_FRAME` | 8 | **0** | **-100.0%** |
| **AOT** | `DYNAMIC_ARRAY_KIND_SWITCH` | 4 | **0** | **-100.0%** |
| **AOT** | `STRICT_NAN_SANITIZE_IN_LOOP` | 1 (29 mid-wave) | **0** | **-100.0%** |
| **AOT** | `BOXED_CALL_FALLBACK` | 0 | **0** | **0 remaining** |
| **AOT** | `UNCOALESCED_LOOP_FUEL` | 105 | **81** | **-22.9%** |
| **AOT Total** | **All AOT Obligations** | **118** | **81** | **-31.4%** |
| **VM** | `DYNAMIC_ARRAY_KIND_SWITCH` | 16 | **0** | **-100.0%** |
| **VM** | `VM_COLD_DISPATCH_FALLBACK` | 27 | **0** | **-100.0%** |
| **VM** | `VM_POLYMORPHIC_REG_WEB` | 31 | **22** | **-29.0%** |
| **VM Total** | **All VM Obligations** | **74** | **22** | **-70.3%** |

---

## Round 11: Interprocedural Recursive Fuel Budgeting, Nursery Allocation Folding & Monomorphized Reference Containers

Measured on single pinned CPU core (`taskset -c 0`, Intel Xeon Platinum 8481C) with **1,152/1,152** Zig unit tests (`1,101/1,101` runtime + `51/51` `tsfgc`), **22/22** canonical checksums matched across all VM and AOT targets, **22/22** `Idio <= Orig (+10%)` pass, **20/20** `--assert-opt-goals` pass (`AOT Total: 81 -> 63`, `VM Total: 22`), and **100% single-step `r01-t-fuel` bit-exact trap parity**:

### Three Completed Architectural Pillars

1. **Pillar 1 (Interprocedural Recursive Fuel Budgeting — `.rec` + `.nofuel` + `fastcc` `.rf`)**: Extended `.rec` invariant prologue hoisting (`Queens#placeQueen.rec` hoisting `ScratchSpan` views out of recursive steps) and introduced dual self-recursive fuel clones: an algebraic bounded-tree **0-fuel-branch `.nofuel` fast clone** (supporting `2^d`, `4^(d+1)`, and factorial depth bounds with `0x000000FFFFFFFFFF` overflow protection and a single depth-0 `__tsfg_rt_fuel_loop_commit`) paired with a **`fastcc` `(RAX, RDX)` register-carried `.rf` fuel clone** (`~0ULL` fault sentinel and cold trap flush) plus `.orig_u64max` overflow fallback — driving **`awfy-queens` to `0.244 ms`** (beating V8 JIT `0.317 ms`), **`awfy-towers` to `0.791 ms`** (`1.53x` faster than R10 `1.208 ms`), **`awfy-permute` to `0.573 ms`**, **`awfy-storage` to `0.559 ms`** (`1.60x` faster than R10 `0.894 ms`), and **`clbg-binary-trees` to `0.088 ms`** (matching bare-metal `clang++ -O2` `0.084 ms`!).
2. **Pillar 2 (Nursery Contiguous Allocation Folding & Region/Shadow-Frame Escape)**: Unrolled `CompactObj16` zeroing with `<2 x i64>` stores (`words <= 8`), raised empty-array initial capacity (`min_cap = 10`), added `child == null` write-barrier header-load bypass and RPO fresh-young write-barrier elision (`elideFreshYoungWriteBarriersInFn`), folded adjacent Nursery allocations across `fuel_step`/`has_exc` single-predecessor chains into single-bump `__tsfg_inl_alloc_compact_pair`, compacted non-GC-crossing shadow slots (`compactShadowFrameSlotsInFn` + `PromotePass`), proved dynamic `idx < aux_u32` in-bounds scalar packed-array writes GC-free (`markProvenInBoundsPackedScalarSetsInFn`, giving `Permute#permute.nofuel` **0 shadow frame** with 100% Moving-GC safety), and sank shadow frames into acyclic cold-GC/throw subgraphs (`Towers#popDiskFrom`).
3. **Pillar 3 (Monomorphized Reference Container `ARRAY_FLAG_PACKED_REF = 12` across AOT & VM)**: Added an 8 B/elem edge-only array representation (`scalars.len = 0, bytes.len = 0, aux_u64 = 12`) with `192 B` `cap = 10` inline Nursery allocation (`maxCallerInsts = 1600`), 3-instruction indexed reads, zero-`child.id`-load writes/push/pop with SATB barriers, `promotePackedRefToBoxed` (`12 -> 0`) deopt safety, read-only zero-GC loop `edges.ptr` preheader hoisting, balanced-parenthesis `(ClassRef | null)[]` & `var`/`assign`/`prop_set` field-type target inference, and VM `OP_ARRAY_NEW imm32 = 12` fast paths — accelerating **`awfy-cd` to `0.385 ms`** (`9.30x` faster than V8 JIT `3.581 ms`), **`awfy-deltablue` to `0.232 ms`** (`2.59x` faster than V8 JIT `0.600 ms`), **`awfy-json` to `0.576 ms`** (faster than V8 JIT `0.622 ms`), and **`awfy-havlak` to `184.6 ms`**, pushing the **22-workload `tsfg-aot` Best GeoMean from `1.188 ms` down to `1.140 ms` (`1.187 ms` Strict AVX2, `1.24x` faster than Node.js V8 JIT)**.

### `--emit-opt-goals` Obligation Convergence (20 Snapshots, R10 -> R11)

| Tier | Obligation Metric | Round 10 | Round 11 | Reduction |
| :--- | :--- | ---: | ---: | ---: |
| **AOT** | `NESTED_SHADOW_FRAME` | 0 | **0** | **0 remaining** |
| **AOT** | `DYNAMIC_ARRAY_KIND_SWITCH` | 0 | **0** | **0 remaining** |
| **AOT** | `STRICT_NAN_SANITIZE_IN_LOOP` | 0 | **0** | **0 remaining** |
| **AOT** | `BOXED_CALL_FALLBACK` | 0 | **0** | **0 remaining** |
| **AOT** | `UNCOALESCED_LOOP_FUEL` | 81 | **63** | **-22.2%** (`cd: 34->23`, `storage: 2->0`, `towers: 4->2`, `json: 35->34`) |
| **AOT Total** | **All AOT Obligations** | **81** | **63** | **-22.2% (20/20 PASS)** |
| **VM** | `DYNAMIC_ARRAY_KIND_SWITCH` | 0 | **0** | **0 remaining** |
| **VM** | `VM_COLD_DISPATCH_FALLBACK` | 0 | **0** | **0 remaining** |
| **VM** | `VM_POLYMORPHIC_REG_WEB` | 22 | **22** | **0 increases** |
| **VM Total** | **All VM Obligations** | **22** | **22** | **20/20 PASS** |

---

## Round 11 Cross-Platform 17-Target Verification (`AMD EPYC 9754`, Windows x64 + Linux x64 Tier-6 ABI)

Full 17-target cross-language reproduction on **`AMD EPYC 9754 128-Core Processor`** (`x86_64` Zen 4c, 32 logical cores, 64 GiB RAM, `sse4_2 / avx / avx2 / fma / bmi2 / avx512f / popcnt`, Windows `10.0.26100` + WSL Linux x64 `glibc 2.43` single-core pinned via `taskset -c 4`), adding **`clang++ 22.1.6 -O3 -march=native`**, **`Bun 1.5.0` (JavaScriptCore JIT)**, and **`TypeScript 5.9.2` (`tsc` -> Node.js `v24.18.0` V8)** alongside **`QuickJS`**, **`Node.js v24.18.0`** (`--jitless` & V8 JIT), **`LuaJIT 2.1.1795877850`** (`-joff` & Trace-JIT), and **`clang++ 22.1.6 -O2 -march=x86-64-v2 -fno-fast-math`**. All **22/22** canonical checksums match 100% across every interpreter, JIT, AOT, and C++20 target.

### V-A. Category GeoMeans Across All Runtime Families (Median Steady-State, ms — Lower Is Faster)

| Suite / Category | `tsfg-vm` Unfused | `tsfg-vm` Safe (Fuel) | `tsfg-vm` Fast | `QuickJS` | `V8 --jitless` | `LuaJIT -joff` | `tsfg-aot` Win64 AVX2 | `tsfg-aot` Tier-6 AVX2 | `tsfg-aot` Tier-6 Best | `LuaJIT JIT` | `V8 JIT` | `tsc + V8` | `Bun JSC` | `clang++ -O2` (`v2`) | `clang++ -O3` (`native`) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Game (5)** | 144.26 | 29.38 | **24.93** | 131.31 | 78.94 | 68.76 (4) | 10.86 | **1.096** | **1.095** | 4.059 (4) | 1.322 | 1.356 | 1.550 | **0.755** | 0.722 |
| **CLBG (3)** | 153.47 | 35.61 | **31.79** | 64.65 | 35.59 | 13.59 | 16.60 | **3.008** | **2.991** | 3.105 | 2.854 | 2.850 | 1.791 | **2.025** | 2.021 |
| **AWFY Micro (9)** | 108.58 | 22.55 | **19.71** | 44.60 | 23.30 | 12.17 | 9.40 | **1.755** | **1.703** | 2.472 | 1.659 | 1.681 | 1.436 | **0.610** | 0.660 |
| **AWFY Macro (5)** | 80.08 | 27.62 | **24.37** | 48.27 | 18.62 | 14.48 | 7.20 | **3.261** | **3.241** | 4.506 | 1.602 | 1.592 | 1.657 | **1.242** | 1.224 |
| **Overall 22-Bench GeoMean** | **113.30** | **26.69** | **23.29** | **61.05** | **30.95** | **17.92** (21) | **9.88** | **1.954** | **1.925** | **3.238** (21) | **1.683** | **1.699** | **1.555** | **0.887** | **0.903** |

- **Interpreter Parity (`tsfg-vm` on Windows x64)**: `tsfg-vm-fast` (`23.29 ms` overall GeoMean; `26.69 ms` `ReleaseSafe + Fuel` with **`0.5%` fuel overhead** and **`4.25x`–`4.87x` superinstruction speedup** over `--unfused` `113.30 ms`) beats **QuickJS on 22/22 workloads (`2.62x` overall, `5.27x` on Game)**, beats **Node.js V8 `--jitless` (`1.33x` overall, `3.17x` on Game)**, and outperforms **LuaJIT `-joff` on Game (`24.93 ms` vs `68.76 ms`, `2.76x` faster)** with peak dispatch throughput reaching **`591.7 Mops/s`** (`awfy-sieve`).
- **Native AOT vs `clang++ -O2`/`-O3` & Mainstream JITs**: Full Tier-6 `tsfg-aot` reaches **`1.925 ms`** Best GeoMean (**`1.954 ms`** Strict R01 AVX2 = **`2.17x` of `clang++ -O2` `0.887 ms`** and **`2.13x` of `clang++ -O3 -march=native` `0.903 ms`**), outperforming **LuaJIT 2.1 Trace-JIT (`3.238 ms`) by `1.68x` across all 4 categories**, beating **V8 JIT (`1.322 ms`) and Bun JSC (`1.550 ms`) on the Game suite (`1.095 ms`)**, and beating bare-metal `clang++ -O2` on `game-aabb-raycast` (`0.796 ms` vs `1.487 ms`, **`0.54x`**), `awfy-mandelbrot` (`38.85 ms` `@fast_math` vs `44.29 ms`, **`0.88x`**), and `clbg-binary-trees` (`0.241 ms` vs `0.261 ms`, **`0.92x`**).
- **Windows x64 vs Linux x64 AOT Fast-Path Gate Note**: On `windows-x86_64-msvc` (`9.88 ms` GeoMean), `useLinuxX64FastIntrinsics()`, `canUseUnboxedAbi()`, and `expandLinuxX64InlineRuntimeFastPaths()` remain gated behind `!isWin64` due to Win64 `sret` ABI differences on 16-byte `TsfgVal` returns, whereas pure-vector `@system` ECS SoA DLL kernels (`3.740 ms` Strict AVX2 / `3.571 ms` `@fast_math` on 100k entities × 60 frames) and 3D `<4 x float>` SIMD (`2.058 ms` Win64 AVX2 vs `0.667 ms` `clang++ -O2`) execute at full native vector speed on Windows x64.

### V-B. All 22 Workloads × 17-Target Steady-State Matrix (`AMD EPYC 9754`, Median, ms)

| Benchmark | Inner | Checksum | `VM Safe` (`Mops/s`) | `VM Fast` | `QuickJS` | `V8 --jitless` | `LuaJIT -joff` | `Win64 AOT` | `Tier-6 AOT v2` | `Tier-6 AOT AVX2` | `Tier-6 @fast_math` | `V8 JIT` | `Bun JSC` | `LuaJIT JIT` | `clang++ -O2` | `clang++ -O3` | `AOT Best / C++ O2` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | 10 | `13310` | 5.959 (`283.1`) | **5.360** | 15.01 | 8.293 | 4.821 | 6.587 | 0.254 | **0.240** | 0.240 | 0.371 | 0.366 | 0.685 | 0.124 | 0.216 | `1.93x` |
| `awfy-cd` | 2 | `42` | 8.155 (`127.4`) | **7.703** | 14.84 | 5.035 | 3.457 | 1.088 | 1.562 | **0.857** | 0.890 | 0.395 | 0.448 | 1.589 | 0.273 | 0.270 | `3.14x` |
| `awfy-deltablue` | 100 | `227449` | 3.988 (`142.4`) | **3.694** | 6.551 | 2.863 | 1.963 | 1.085 | 0.651 | **0.513** | 0.520 | 0.353 | 0.292 | 0.522 | 0.175 | 0.175 | `2.93x` |
| `awfy-havlak` | 1 | `16055213` | 1103.7 (`101.3`) | **908.3** | 3702.4 | 948.6 | 682.1 | 937.2 | **305.1** | 314.7 | 314.2 | 117.0 | 153.1 | 342.8 | 212.5 | 208.3 | `1.44x` |
| `awfy-json` | 1 | `2022701561` | 7.508 (`153.9`) | **6.836** | 13.86 | 6.215 | 5.525 | 1.918 | 1.703 | **1.446** | 1.496 | 0.390 | 0.405 | 1.042 | 0.624 | 0.601 | `2.32x` |
| `awfy-list` | 10 | `100` | 10.03 (`249.4`) | **9.024** | 11.70 | 4.891 | 3.420 | 1.793 | 0.632 | **0.582** | 0.582 | 0.464 | 0.557 | 1.001 | 0.218 | 0.218 | `2.67x` |
| `awfy-mandelbrot` | 500 | `191` | 509.0 (`404.6`) | **360.0** | 996.2 | 716.9 | 227.5 | 45.71 | 44.63 | 44.24 | **38.85** | 44.22 | 44.05 | 48.04 | 44.29 | 43.67 | **`0.88x`** |
| `awfy-nbody` | 250000 | `-169085989` | 706.1 (`262.7`) | **591.6** | 1700.3 | 1406.8 | 464.6 | 982.3 | 77.98 | 72.02 | **64.01** | 215.9 | 34.84 | 51.96 | 16.21 | 16.78 | `3.95x` |
| `awfy-permute` | 10 | `86600` | 20.91 (`142.0`) | **18.86** | 24.85 | 14.77 | 7.995 | 7.474 | 1.114 | 1.100 | **1.089** | 0.767 | 0.868 | 0.966 | 0.219 | 0.221 | `4.97x` |
| `awfy-queens` | 10 | `10` | 6.433 (`420.8`) | **5.591** | 17.05 | 9.516 | 6.463 | 4.094 | 0.441 | **0.429** | 0.440 | 0.532 | 0.525 | 1.421 | 0.129 | 0.127 | `3.33x` |
| `awfy-richards` | 1 | `729923` | 59.60 (`134.4`) | **48.66** | 52.52 | 26.32 | 24.93 | 9.097 | 2.178 | **1.842** | 1.879 | 1.660 | 1.538 | 6.270 | 0.466 | 0.467 | `3.95x` |
| `awfy-sieve` | 10 | `6690` | 4.720 (`591.7`) | **4.327** | 12.99 | 6.974 | 1.916 | 3.541 | **0.370** | 0.375 | 0.372 | 0.532 | 0.428 | 0.425 | 0.078 | 0.088 | `4.76x` |
| `awfy-storage` | 1 | `5461` | 2.906 (`154.0`) | **2.734** | 11.83 | 2.362 | 2.199 | 1.137 | 1.829 | **1.424** | 1.493 | 0.239 | 0.402 | 1.527 | 1.014 | 1.003 | `1.40x` |
| `awfy-towers` | 10 | `81910` | 38.09 (`177.5`) | **34.90** | 36.07 | 21.36 | 15.39 | 8.752 | 1.604 | **1.414** | 1.424 | 1.116 | 1.058 | 2.259 | 0.273 | 0.278 | `5.19x` |
| `clbg-binary-trees` | 6 | `4398` | 1.615 (`82.0`) | **1.565** | 2.696 | 0.769 | 0.376 | 0.377 | 0.847 | **0.241** | 0.270 | 0.070 | 0.069 | 0.274 | 0.261 | 0.262 | **`0.92x`** |
| `clbg-fannkuch-redux` | 9 | `8629030` | 399.1 (`406.3`) | **353.2** | 772.9 | 573.8 | 202.3 | 603.0 | **43.81** | 44.11 | 43.99 | 29.70 | 30.11 | 47.73 | 23.68 | 23.27 | `1.85x` |
| `clbg-spectral-norm` | 150 | `127422287` | 70.05 (`361.2`) | **58.14** | 129.7 | 102.2 | 32.97 | 20.15 | 3.321 | 2.561 | **2.537** | 11.23 | 2.763 | 2.286 | 1.343 | 1.356 | `1.89x` |
| `game-aabb-raycast` | 4 | `-2001084677` | 94.92 (`303.9`) | **75.88** | 290.4 | 166.1 | 19.50 | 25.25 | 0.856 | **0.796** | 1.237 | 2.893 | 3.468 | 4.777 | 1.487 | 1.300 | **`0.54x`** |
| `game-ecs-boids` | 5 | `-1705226659` | 45.08 (`249.1`) | **37.94** | 269.1 | 169.7 | 297.0 | 23.05 | 1.549 | **1.399** | 1.490 | 2.039 | 2.487 | 2.158 | 0.785 | 0.816 | `1.78x` |
| `game-grid-astar` | 16 | `1952325420` | 115.6 (`295.3`) | **94.56** | 397.3 | 249.3 | 63.09 | 82.92 | 9.409 | 9.416 | **9.381** | 9.289 | 9.606 | 15.76 | 6.056 | 5.607 | `1.55x` |
| `game-host-c-abi` | 1 | `-357437796` | 4.218 (`312.0`) | **3.716** | 14.54 | 8.156 | — | 0.470 | 0.364 | **0.159** | 0.160 | 0.108 | 0.130 | — | 0.110 | 0.109 | `1.45x` |
| `game-packet-codec` | 100 | `1033396843` | 10.50 (`334.4`) | **9.522** | 86.52 | 53.50 | 61.18 | 6.678 | 0.978 | **0.949** | 0.960 | 0.683 | 0.829 | 1.672 | 0.316 | 0.303 | `3.00x` |
| **GeoMean (All 22)** | — | **22/22 OK** | **26.69** | **23.29** | **61.05** | **30.95** | **17.92** (21) | **9.88** | **2.377** | **1.954** | **2.002** | **1.683** | **1.555** | **3.238** (21) | **0.887** | **0.903** | **`2.17x`** |

### V-C. Native Specialty Benchmarks on `AMD EPYC 9754` (Windows x64)

- **3D `Vec3f` + `Quatf` + `Mat4f` Joint Hierarchy TRS Skinning** (`65,536` transforms, `gcAllocs = 0`): `clang++ 22.1.6 -O3 -march=native` **`0.494 ms`** (`0.74x`), `clang++ 22.1.6 -O2 -march=x86-64-v2 -fno-fast-math` **`0.667 ms`** (`1.00x`), **`tsfg-aot` Win64 AVX2 (Strict R01)** **`2.058 ms`** (`2.020 ms` min, `3.09x`), **`tsfg-aot` Linux AVX2 (`@fast_math`)** **`2.189 ms`** (`2.175 ms` min, `3.28x`), **`tsfg-aot` Linux AVX2 (Strict R01)** **`2.282 ms`** (`2.256 ms` min, `3.42x`), **`tsfg-vm-fast`** **`114.89 ms`**, `tsfg-vm-norm` `131.42 ms` (`chk = 1023377803` across all strict targets).
- **100,000-Entity × 60-Frame `@component + @system` ECS SoA** (`s10_harness.zig`, native Windows x64 `.dll`): **`tsfg-aot-avx2` (`@fast_math`)** **`3.571 ms` median (`3.515 ms` min, `58.6 us`/frame)**, **`tsfg-aot-avx2` (default strict R01)** **`3.740 ms` median (`3.686 ms` min, `61.4 us`/frame)**, **`tsfg-aot-v2`** **`4.808 ms` Strict / `4.221 ms` `@fast_math`**, with 100% bit-exact SHA-256 parity (`1d87e2c93df113a535011d1a47b158d095156b7b6e2c5866b928dcf24d1f24b5`), `checkedDivOk = true`, and `branchingFallbackOk = true`.
