<!-- SPDX-License-Identifier: MIT -->

# `tsfg` Cross-Language Benchmarks

Authoritative dual-baseline performance results for **`tsfg-vm`** (pure-Zig 3-plane `vals[] + tags[] + 16B vregs[]` `Inst8` `x86_64_preserve_none` 5-GPR tail-threaded bytecode interpreter with lazy `VecStore` escape pool, zero-JIT `64-Row` Tile-SIMD, opt-in Tier-0.5 `W^X` `--stencil`, and `--hybrid-aot` unboxed bridge) and **`tsfg-aot`** (MLIR/LLVM 22 native AOT, default strict zero-FMA IEEE-754 + opt-in function-level `@fast_math`) across **23 deterministic workloads** (**AreWeFastYet** full 14-benchmark suite + **CLBG** 3 numerical/GC kernels + **5 Game Compute / Host-ABI** workloads + **3D `Vec3f`/`Quatf`/`Mat4f` TRS Skinning**), **100,000-entity `@component + @system` ECS SoA**, **7-mode C11 Host-ABI interop**, **sub-32 archetype Tile-SIMD (`ecs-fragmented-sub32`)**, and **cross-tier unboxed ping-pong (`cross-tier-vec-pingpong`)**, benchmarked against **QuickJS**, **Node.js V8** (`--jitless` and JIT), **LuaJIT 2.1** (`-joff` and Trace-JIT), and **C++20** (`clang++ 22.1.6 -O2/-O3`).

- **Harness & Reproduction Guide**: [`tests/bench/README.md`](../tests/bench/README.md)
- **Benchmark Suites**: [`tests/bench/suites/`](../tests/bench/suites) (JS-compatible same-source) · [`tests/bench/suites-tsfg/`](../tests/bench/suites-tsfg) (`tsfg`-idiomatic zero-GC/SIMD) · [`tests/bench/suites-ablation/`](../tests/bench/suites-ablation) · [`tests/bench/native-extra/`](../tests/bench/native-extra)
- **Historical Spec & Phase 0–4 Archive**: [`docs/spec/vm-perf-and-cross-lang-bench.md`](spec/vm-perf-and-cross-lang-bench.md) · [Phase 4 Whitepaper Archive](plans/archive/2026-12-vm-perf-and-cross-bench/phases/phase-4-regression-gates-and-whitepaper.md)

---

## Test Environment & Methodology

- **Current Host (Wave V8–V10 Closeout, `1e5e6b0e` / post-fix `c329c473`, Pure `.tbc` Only)**: `AMD EPYC 9754 128-Core Processor` (`x64`, Windows `10.0.26100`, `sse4_2 / avx / avx2 / fma / bmi2 / avx512f / popcnt`), exclusive single-core CPU-0 pin (`--pin-cpu 0`), toolchain **`Zig 0.17.1` / `LLVM 22.1.8`**, **pure `.tbc` (`TSFGR05B 3.1.0`, zero `.tmeta` / zero `--hybrid-*`)**. `suites-tsfg`: `repeats=7, warmup=3, iters=15, minMs=200, maxSampleMs=25000`, `allChecksumsMatch = true` (`23/23` exact VM/AVX2/etc. checksums; `awfy-havlak.v2.aot.exe` `--bench-iters` pre-existing `0xC0000005` noted below), `vecStoreAllocs = 0`. `suites` (JS-compat): `repeats=5, warmup=2, iters=9, minMs=120, maxSampleMs=2500`, `allChecksumsMatch = true`, `vecStoreAllocs = 0`. Post-`c329c473` surgical review-fix re-verified `awfy-list` CPU-0 A/B (`7r x 15i, warmup=3, no-fuel`): `1.0596 ms` (`-0.56%` vs `1.0656 ms`, `insns=2479693/2479693`, `22/22` exact 4-mode parity).
- **Prior Host Snapshot (Wave V5–V7 + Review-Fix Refresh, `c670c606`)**: `AMD EPYC 9754 128-Core Processor` (`x64`, Windows `10.0.26100`, `sse4_2 / avx / avx2 / fma / bmi2 / avx512f / popcnt`), exclusive single-core CPU-0 pin (`--pin-cpu 0`), toolchain **`Zig 0.17.1` / `LLVM 22.1.8`**, protocol `repeats=3, warmup=2, iters=7, minMs=120, maxSampleMs=2500`, **`23/23` exact canonical checksums matched across `tsfg-vm-norm`, `tsfg-vm-fast`, and `tsfg-vm-stencil`**, `vecStoreAllocsTotal = 0/0/0`.
- **Historical R0–R15 Linux Host (Preserved Comparison Columns)**: `Intel(R) Xeon(R) Platinum 8481C` (`x86_64`, Linux `6.12.105+`, `glibc 2.36`, `sse4_2 / avx / avx2 / fma / bmi2 / avx512f`), single-core CPU-pinned via `taskset -c 0` (`--pin-cpu 0`), `Zig 0.16.0` `-mcpu=x86_64_v3`, `LLVM/MLIR/Clang 22.1.6`, QuickJS (`-O2`), Node.js V8 (`--jitless` & TurboFan JIT), LuaJIT `2.1` (`-joff` & Trace-JIT), `repeats=3` (`2` in R10/R11), `warmup=2`, `iters=9`, `minMs=120`, `maxSampleMs=2500`, `22/22` canonical checksums matched, `--assert-opt-goals` (`20/20`, AOT obligations `118 -> 81 -> 63 -> 54 -> 1 -> 0`), and `--assert-idiomatic-le-orig --idiomatic-tolerance-pct 10` (`22/22`).

---

## Executive Highlights (Category GeoMeans, Median Steady-State, ms — Lower Is Faster)

Historical R11/R13/R14 Linux `Xeon Platinum 8481C` columns are preserved alongside the current **Wave V5–V7 + Review-Fix (`c670c606`, `AMD EPYC 9754`, Windows x64, `Zig 0.17.1`, `suites-tsfg` & `suites`)** `tsfg-vm` columns below.

| Suite / Metric | `tsfg-vm` **V8–V10 `1e5e6b0e` `suites-tsfg`** (`norm` / `fast` / `stencil`) | `tsfg-vm` **V8–V10 `1e5e6b0e` `suites`** (`fast` / `stencil`) | `tsfg-vm` V5–V7 `c670c606` `suites-tsfg` (`norm` / `fast` / `stencil`) | `tsfg-vm` V5–V7 `c670c606` `suites` (`norm` / `fast` / `stencil`) | `tsfg-vm` R11 (Linux, Safe / Fast) | `tsfg-vm` R13 (Linux, Safe / Fast) | `QuickJS` (R11 Linux) | `V8 --jitless` (R11 Linux) | `LuaJIT -joff` (R11 Linux) | `tsfg-aot` R0 (Linux) | `tsfg-aot` R11 (`Strict AVX2` / `Best`) | `tsfg-aot` R12 (`Strict AVX2` / `Best`) | `tsfg-aot` R13 (`Raw Best` / `C++-Norm`) | `tsfg-aot` R14 (`Raw Best` / `C++-Norm`) | `LuaJIT JIT` (R11 Linux) | `V8 JIT` (R11 Linux) | `clang++ -O2` (`Ref` / `R14 Live`) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Game Suite (5; `game4` for V5–V10)** | 3.805 / 3.561 / **2.107** (`game5`: 3.732 / 3.475 / **2.053**) | 32.064 / **17.233** (`game5`: 19.394 / **9.406**) | 19.585 / 17.807 / **12.215** (`game5`: 13.918 / 12.647 / **9.011**) | 32.264 / 29.255 / **19.865** (`game5`: 21.121 / 19.210 / **13.670**) | 15.98 / **14.94** | 16.38 / 15.26 | 57.16 | 60.10 | 44.51 | 13.75 | 0.820 / 0.820 | **0.668** / **0.643** | 0.722 / 0.715 | **0.680** / **0.685** | 3.644 | 1.220 | 0.644 / 0.639 |
| **CLBG Suite (3)** | 2.954 / 2.893 / **1.500** | 5.935 / **3.068** | 7.122 / 6.738 / **4.610** | 7.390 / 6.811 / **5.870** | 20.77 / **18.73** | 21.52 / 20.36 | 32.49 | 27.27 | 10.53 | 20.14 | 1.669 / 1.650 | **1.483** / **1.451** | 1.561 / 1.462 | **1.383** / **1.347** | 2.421 | 1.101 | 1.245 / 1.278 |
| **AWFY Micro (9)** | 3.836 / 3.556 / **1.231** | 9.713 / **2.998** | 16.621 / 15.073 / **8.181** | 23.812 / 22.001 / **13.640** | 13.58 / **12.32** | 13.56 / 12.59 | 20.63 | 18.34 | 9.60 | 20.64 | 1.091 / 1.005 | 0.788 / 0.717 | 0.698 / 0.684 | **0.658** / **0.646** | 1.981 | 1.155 | 0.461 / 0.470 |
| **AWFY Macro (5)** | 21.909 / 20.557 / **8.068** | 23.007 / **7.917** | 23.400 / 22.016 / **20.961** | 26.379 / 24.835 / **21.535** | 16.66 / **14.64** | 17.20 / 15.44 | 22.43 | 15.93 | 11.64 | 31.02 | 1.633 / 1.596 | **1.587** / **1.567** | 1.709 / 1.654 | **1.426** / **1.453** | 4.202 | 2.765 | 0.559 / 0.548 |
| **Overall GeoMean (`GM22` / `GM21` / `GM23`)** | **5.394 / 5.054 / 2.143** (`GM21`: 5.515 / 5.175 / **2.160**; `GM23`: 5.376 / 5.039 / **2.173**) | **12.929 / 4.863** (`GM21`: 13.956 / **5.289**) | **15.372 / 14.144 / 9.577** (`GM21`: 16.483 / 15.178 / **10.178**; `GM23`: 15.373 / 14.138 / **9.283**) | **20.219 / 18.689 / 13.495** (`GM21`: 21.873 / 20.221 / **14.482**; `GM23`: 19.982 / 18.457 / **12.887**) | **15.64 / 14.17** | **15.91 / 14.71** | **28.20** | **24.55** | **13.64** | **20.58** | **1.187 / 1.140** | **0.970 / 0.920** | **0.962 / 0.937** | **0.875 / 0.870** | **2.739** | **1.417** | **0.595 / 0.598** |

- **Wave V8–V10 Closeout (`dev` `1e5e6b0e` + review-fix `c329c473`, `AMD EPYC 9754`, Windows x64, `Zig 0.17.1` / `LLVM 22.1.8`, CPU-0 Pinned, Pure `.tbc` Only — Full Matrices Below)**:
  - **Corrected Horizontal `GM22` (`awfy-json` fixed from `StringView` UTF-8 shim to native JS string + Run 2A filling `game-aabb-raycast`, `game-ecs-boids`, `game-host-c-abi` across all 9 external engines — zero `—` cells; `23/23` exact checksums, `vecStoreAllocs = 0`)**: **`tsfg-aot-avx2` (`0.738 ms`) beats ALL engines**, including `clang++ 22.1.6 -O2` (`0.890 ms`, `0.829x`; pre-Run-2A `0.889 ms`, `0.830x`) and corrected **`v8-jit` (`1.768 ms`) by `2.40x`**. **`tsfg-vm-stencil` (`2.143 ms`) beats `jsc-jit` (`2.633 ms`, `1.23x`), `luajit-jit` (`2.838 ms`, `1.32x`), `daScript v0.6.5` (`GM22 14.406 ms`, `6.72x` on `GM22`), `luajit-interp` (`17.503 ms`, `8.17x`), `v8-jitless` (`30.050 ms`, `14.02x`), and `quickjs` (`58.080 ms`, `27.10x`)**, and trails corrected `v8-jit` (`1.768 ms`) by `1.21x` (`ts-v8-jit 1.758 ms`, `1.22x`). *(The historical `1e5e6b0e` snapshot logged `v8-jit 2.608`, `ts-v8-jit 2.584`, `jsc-jit 4.416`, `v8-jitless 40.512`, `quickjs 80.227 ms` because `awfy-json` ran the `StringView` UTF-8 polyfill `2,447.853 ms` on V8 instead of native JS strings `0.476 ms`.)* Pure interpreted **`tsfg-vm-fast`** (zero `PROT_EXEC`) reaches `GM22 = 5.053 ms` (`2.80x` faster than `f9e70396` `14.144 ms`, `3.46x` faster than `luajit-interp 17.503 ms`). On **`suites`** (JS-compat), `tsfg-vm-stencil` reaches `GM22 = 4.863 ms` (`2.6586x` over `vm-fast 12.929 ms`).
  - **Key Headliners (`--stencil`, ECS, Compile & Post-Fix Parity)**: `awfy-nbody 11.438 ms`, `clbg-fannkuch-redux 27.226 ms`, `game-aabb-raycast 0.663 ms`, `game-packet-codec 0.411 ms` (all 4 faster than `luajit-jit` `53.994 / 47.747 / 4.786 / 1.672 ms`), `awfy-sieve 0.097 ms`, `awfy-queens 0.217 ms`, `awfy-deltablue 0.983 ms`, `awfy-richards 8.041 ms`, `awfy-storage 0.439 ms`, `awfy-list 1.0596 ms` (post-`c329c473` CPU-0 A/B, `-0.56%` vs `1.0656 ms`, `insns=2479693/2479693`, **`22/22` exact 4-mode parity**); **`100k x 60f ECS SoA`** `auto` `vmVcol = 5.693 ms` (`aotV2 5.051`, `aotAvx2 3.905 ms`), `v2` `7.415 / 4.845 / 4.275 ms`; **`ecs-fragmented-sub32`** `integrate 3.8438x`; **`cross-tier-vec-pingpong`** `25.127 ns` (`bridgeOverheadNs = 13.623 ns`, `95%/5%` `1.0674x`); warm 23-module Stencil `compile_ns` **`1.476 ms` total / `0.351 ms` max** (cold CLI `5.757 / 0.770 ms`); Linux ELF `DISPATCH_TABLE*.run` `182` entries / **`25,734 B <= 32,768 B`**, `0 callq`, `54 dualJmp`, `0` FMA/AVX/VEX.
  - **Pure-Interpreter HPC & Game Data-Parallel Parity (`0` `PROT_EXEC`, Tier-0 `tsfg-vm-fast` vs `daScript v0.6.5` `SimNode`)**: Across the **9 cross-language data-parallel/numerical kernels (`HPC-9`)**, pure interpreted `tsfg-vm-fast` achieves **`1.728 ms` GeoMean** (**`0.997x` of `tsfg-aot-v2` `1.734 ms`**, **`1.116x` of `tsfg-aot-avx2` `1.548 ms`**, **`1.063x` of `clang++ 22.1.6 -O2` `1.625 ms`**, **`2.79x` faster than `luajit-jit` `4.823 ms`**, **`19.38x` faster than `daScript v0.6.5` `SimNode` `33.484 ms`**, and **`29.78x` faster than `luajit-interp` `51.452 ms`**); adding 3D TRS skinning and `100k x 60f` ECS SoA (**`HPC-11`**), `tsfg-vm-fast` reaches **`2.109 ms` GeoMean** (**`1.100x` of `tsfg-aot-v2` `1.918 ms`**, **`1.240x` of `tsfg-aot-avx2` `1.701 ms`**, **`17.47x` faster than `daScript v0.6.5` `36.842 ms`**). Across the **11 OOP/recursion/graph workloads (`OOP-11`)**, `tsfg-vm-fast` (`7.711 ms`) trails `daScript v0.6.5` (`6.211 ms`, `0.81x`), while opt-in `tsfg-vm-stencil` (`1.802 ms`) beats `daScript v0.6.5` by **`3.45x`**. Across all 22 workloads (**`GM22`**), `tsfg-vm-fast` (`5.053 ms`) beats `daScript v0.6.5` (`14.406 ms`) by **`2.85x`** and `tsfg-vm-stencil` (`2.143 ms`) by **`6.72x`** (`GM20`: `3.934` / `1.652` vs `13.256 ms`, `3.37x` / `8.02x`). See `## Cross-Language Horizontal Fill & daScript v0.6.5 Comparison` below for full tables.
- **Wave V5–V7 + Post-Archival Review-Fix Refresh (`dev` `c670c606`, `AMD EPYC 9754`, Windows x64, `Zig 0.17.1` / `LLVM 22.1.8`, CPU-0 Pinned — Full Details in Section `Wave V5–V7` Below)**:
  - **`tsfg-vm` (`suites-tsfg`, 23/23 exact checksums, `vecStoreAllocsTotal = 0/0/0`)**: 3-plane `vals[] + tags[] + 16B vregs[]`, `VecStore` lazy escape pool (`VecStore.{loadSlots,storeSlots}` reused in `VmRegFile`), `x86_64_preserve_none` 5-GPR dispatch (`182` handlers / **`25,193 B <= 32,768 B`**, `0` `callq`, `0` FMA, `0` AVX, `54` dual-indirect-jmp), zero-JIT `64-Row` Tile-SIMD, and opt-in `W^X` `--stencil`. **`tsfg-vm-stencil`** reaches **`GM21 = 10.178 ms`** (**`-30.6%` / `1.44x`** vs Wave 6 `1fb99479` `14.668 ms`, **`1.76x` faster than Wave 6 `luajit-interp` `17.884 ms`**), **`GM22 = 9.577 ms`** (**`-29.6%` / `1.42x`**), and **`GM23 = 9.283 ms`** (**`-28.5%` / `1.40x`**); pure **`tsfg-vm-fast`** `GM21/GM22/GM23 = 15.178 / 14.144 / 14.138 ms`; **`tsfg-vm-norm`** `16.483 / 15.372 / 15.373 ms`. On **`suites`** (JS-compat), `tsfg-vm-stencil` reaches **`GM21 = 14.482 / GM22 = 13.495 / GM23 = 12.887 ms`**.
  - **Key `--stencil`, ECS & Cross-Tier Headlines (`c670c606`)**: `awfy-sieve` **`1.275 ms`** (`31.8x` vs Wave 6 `40.591 ms`), `awfy-nbody` **`151.544 ms`** (`2.76x`), `awfy-bounce` **`1.370 ms`** (`2.16x`), `awfy-queens` **`2.457 ms`** (`1.78x`), `game-aabb-raycast` **`13.154 ms`** (`3.14x`), `game-packet-codec` **`7.798 ms`** (`1.31x`), `vec3d-trs-skinning` **`4.669 ms`**; **`100k x 60f ECS SoA`** `vmVcol = 5.716 ms` (`auto`) / `6.507 ms` (`v2`, SHA-256 `1d87e2c9...24b5`); **`ecs-fragmented-sub32`** `integrate 3.8531x` / `branchingClamp 1.0054x`; **`cross-tier-vec-pingpong`** `totalCallNs = 25.433 / directAotFnNs = 10.449 / bridgeOverheadNs = 14.984 ns`, `0` boxings / `0/0/0` `vec_store` allocs, `95%/5%` hybrid frame **`1.0343x <= 1.15x`**.

- **Round 16+ Live 17-Target Cross-Language Refresh (`dev` `87cf7501`, `AMD EPYC 9754`, Windows x64 Tier-6, CPU-0 Pinned — Full Matrix in Section `Round 16+` Below)**:
  - **`tsfg-aot` (Strict-Checksum Primary, Zero `@fast_math` on `awfy-mandelbrot`)**: Overall 22-workload GeoMean **`0.741 ms`** (`avx2` alone **`0.764 ms`**) vs live `clang++ 22.1.6 -O2` **`0.889 ms`** (**`0.833x`**, `16.7%` faster; `avx2` **`0.859x`**) and `clang++ -O3 -march=native` **`0.908 ms`** (**`0.816x`**, `18.4%` faster; `0/22 > 1.35x`, max `1.309x`, `10/22` wins/ties `<= 1.01x`). Against mainstream JITs: **`4.09x` faster than `LuaJIT 2.1` Trace-JIT** (`0.816` vs `3.34 ms`, `21/21` wins), **`2.68x` faster than `Node.js v24.18.0 V8` JIT** (`0.741` vs `1.99 ms`, `21/22` wins/ties), **`2.65x` faster than `tsc 5.9.2 + V8`** (`0.741` vs `1.97 ms`, `21/22` wins/ties), and **`4.39x` faster than `Bun 1.5.0 JSC`** (`0.741` vs `3.25 ms`, `21/22` wins/ties).
  - **`tsfg-vm` (Pure-Zig Interpreter + Opt-In Tier-0.5 `W^X` Stencil)**: Baseline Wave 7 pure-Zig `GM22 = 27.21 ms` Fast / `27.25 ms` Safe+Fuel (`4.25x` over Unfused `115.8 ms`, `2.27x` faster than `QuickJS` `61.79 ms`, `1.14x` faster than `V8 --jitless` `31.12 ms`, Game `30.53` vs `LuaJIT -joff` `70.97 ms` = `2.32x`). After Wave V1–V4 + Review-Fix (`bf18737d` + `53ff26f9`, full Moving-GC / `CompactObj8` `shape` / tag-safe `OP_INT_WRAP` hardening, `181` handlers / `31,968 B <= 32,768 B` L1i, `0/0/0/0` `opt-goals`), pure **`tsfg-vm-fast`** reaches **`GM22 = 19.188 ms` / `GM21 = 20.802 ms`** (`awfy-cd` `5.480 ms`) and opt-in **`tsfg-vm-fast --stencil`** (direct runtime x86-64 SSE2 `W^X` stencil emitter `StencilCodeBuf`) reaches **`GM22 = 16.772 ms` / `GM21 = 17.966 ms`**, outperforming co-scheduled **`luajit-interp` (`-joff`, `18.052 ms`)**.
- **Round 15 (`release-lto` `CompactObj8` 8B Header, Block-0 Inline Globals, CHA Uninstantiated-Base Pruning, Single-Branch `toF32` & Loop/Backtracking Optimizations) Reaches `0.746 ms` 22-Workload `tsfg-aot` GeoMean (`0.809 ms` Strict AVX2 / `0.785 ms` Strict Best / `0.815 ms` C++-Norm, `1.37x` of Live `clang++ 22.1.6 -O2` `0.544 ms`, Outperforming `V8 JIT` `1.417 ms` by `1.90x` on `19/22` Workloads & Overtaking Live `clang++ -O2` Across BOTH Game Suite `0.93x` AND CLBG Suite `0.96x`!)**: 8-byte `CompactObj8` single-word header (`0` `gc_next_id` touches across `clbg-binary-trees` `0.066 ms` = `0.77x` C++, `awfy-richards` `0.822 ms`, `awfy-towers` `0.514 ms`) with lazy 29-bit inline identity hash + `O(1)` 3-instruction `Map.get`/`Set.has` fast-miss, zero-call Block-0 `tsfg_rt_global_get` inlining (`FastAotHeader +232/+240/+248`), lazy `stringSlice` hashing + 16-byte SIMD `tsfg_rt_string_eq` + cold `charAt` OOB empty-string sinking (`awfy-json` `0.537 -> 0.427 ms`), closed-world `instantiatedTypeIds` CHA pruning + `!tsfg.rt.alias_scopes` write-barrier `*major_marking_ptr` CSE (`awfy-cd` `0.357 -> 0.290 ms`, `awfy-deltablue` `0.220 -> 0.179 ms`, `awfy-storage` `0.535 -> 0.435 ms`), and single-branch finite `toF32` narrowing (`game-ecs-boids` `1.132 -> 0.597 ms`, `1.89x` speedup; `game-aabb-raycast` `0.594 ms` = `0.59x` C++; `game-host-c-abi` `0.077 ms` = `0.84x` C++; `awfy-mandelbrot` `32.763 ms` = `0.88x` C++).
- **Round 14 (Phase 3) Breaks Below `0.900 ms` 22-Workload `tsfg-aot` GeoMean (`0.875 ms` Raw / `0.870 ms` C++-Norm, `1.46x` of Live `clang++ 22.1.6 -O2` `0.598 ms`, Outperforming `V8 JIT` `1.417 ms` by `1.62x` on `18/22` Workloads & Shrinking AOT Obligations `54 -> 1`!)**: Whole-function SSA fuel register promotion + call-DAG coalescing (`9/10` AOT obligation snapshots at `0`), 57-instruction zero-relocation `Permute#permute.rec.nofuel` (`0.246 ms` Best / `0.241 ms` Orig), Perceus dead-node in-place reuse + cold empty-string allocation sinking (`awfy-json` `gcAllocs`: `7,912 -> 5,891`, `-25.5%`), non-entry static `Alloca` hoisting + post-SROA interference graph coloring (`awfy-havlak` `fn_28` shadow slots `133 -> 26`, stack frame `2,904 -> 1,224 B`, `0` `memset`, `151.650 ms`; `awfy-cd` `gcAllocs` `-164`, `0.357 ms`), inductive constant-arg folding (`Towers` `moveDisks` 6-GPR 0-stack-arg recursion, `0.561 ms`), and 32-byte AVX2 `vpmovmskb + tzcnt` parallel JSON string/whitespace scanning accelerated both `Idio` (`0.962 -> 0.875 ms`) and pure JS-compatible `Orig` (`1.588 -> 1.408 ms`, `-11.3%`) while preserving 100% single-step `r01-t-fuel` determinism.
- **Round 13 Cuts `awfy-permute` by `2.05x` (`0.528 -> 0.258 ms`, Overtaking `V8 JIT` `0.373 ms` by `1.45x`), Pushes AWFY Micro Below `0.70 ms` (`0.717 -> 0.698 ms` Raw / `0.684 ms` C++-Norm), Eliminates `58.5%` of `awfy-cd` Heap Allocations & Shrinks AOT Obligations `63 -> 54` (`6/10` Snapshots at `0`)**: Closed-world single-inheritance `CompactClassLayout` (`0` external `tsfg_rt_obj_get_*` / `tsfg_rt_obj_set_scalar*` relocations across `deltablue`, `richards`, `json`, `havlak`, `cd`), pure-scalar argument unboxing + non-escaping heap-alloc DCE (`cd` 10-frame `gcAllocs`: `65,673 -> 27,287`), `_sfr` depth-0 self-recursive `ShadowFrame` hoisting + latch-to-header fuel folding (`towers` `0.728 -> 0.680 ms` Strict AVX2, `towers_aot` obligations `2 -> 0`, `storage` `0.518 -> 0.491 ms`, `binary-trees` `0.102 -> 0.094 ms`), pre-sized inline Nursery `Map` (`336 B`) / `Set` (`240 B`) bumps, zero-`RootFrame` single-pass ASCII `stringSlice` (`tsfg-vm-fast` `15.21 -> 14.71 ms`), and 81-line zero-relocation `Permute#permute.rec.nofuel` specialization drove **AWFY Micro (9) to `0.698 ms` raw (`0.684 ms` C++-normalized, `1.48x` of live `cpp-o2-v2` `0.471 ms`, `1.65x` faster than V8 JIT `1.155 ms`)** and improved **pure JS-compatible `Orig` 22-workload GeoMean from `1.659 ms -> 1.588 ms`** (`permute` `2.06x`, `binary-trees` `1.17x`, `json` `1.14x`, `storage` `1.13x`, `towers` `1.12x`, `cd` `1.10x`, `richards` `1.09x`).
- **Round 12 Breaks the Sub-Millisecond 22-Workload GeoMean Barrier (`1.140 ms -> 0.920 ms` Best / `0.970 ms` Strict AVX2 = `1.55x` of `clang++ 22.1.6 -O2`, Outperforming `V8 JIT` by `1.54x` on `16/22` Workloads & Overtaking `clang++ -O2` Across the Entire Game Suite `0.643 ms` vs `0.645 ms`!)**: Bare-pointer `ScratchSpan` unpacking (`0` pairwise alias `ptrtoint` checks in `awfy-queens`), arbitrary positive-stride (`k += stride`) bulk-fuel loop multi-versioning (`4`-instruction inner loop in `awfy-sieve`), 3-instruction unified-limit Nursery allocation (`eff_nursery_limit = min(nursery_end, cursor + budget_rem)` at `FastAotHeader +216`), and inline typed `Array.push/pop` with out-of-line `cold noinline` slow paths accelerated `tsfg-aot` by **`1.24x` overall (`1.140 -> 0.920 ms`, `22.37x` over R0 `20.58 ms`)**, beating **`clang++ 22.1.6 -O2` on `4/22` workloads** (`game-aabb-raycast` `0.640 ms` = `0.55x`, `awfy-mandelbrot` `36.00 ms` `@fast_math` / `39.28 ms` Strict = `0.88x`/`0.96x`, `game-host-c-abi` `0.089 ms` = `0.89x`, `clbg-fannkuch-redux` `20.92 ms` = `1.00x`) and bringing `game-packet-codec` (`0.306 ms` = `1.07x`), `awfy-nbody` (`13.09 ms` = `1.10x`, `2.85x` over R11), `awfy-sieve` (`0.104 ms` Strict = `1.12x`, `2.57x` over R11), and `awfy-queens` (`0.140 ms`, `1.74x` over R11) within near-parity of C++.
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

### Current Refresh (`1e5e6b0e` / `c329c473`, `AMD EPYC 9754`, Windows x64, `Zig 0.17.1`, CPU-0, 5-Run Medians)

| Target Build | `vmVcol` Median (ms) | `aotV2` Median (ms) | `aotAvx2` Median (ms) | `vmVcol / aotV2`* | `vmVcol / aotAvx2`* | SHA-256 / Safety Checks |
| :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| `auto` (`x86_64_v3`) | **5.693** | 5.051 | 3.905 | `1.182x` | `1.467x` | `1d87e2c9...24b5` match, `checkedDivOk=true`, `branchingFallbackOk=true` |
| `v2` (`x86_64_v2`, zero AVX) | **7.415** | 4.845 | 4.275 | `1.511x` | `1.734x` | `1d87e2c9...24b5` match, `checkedDivOk=true`, `branchingFallbackOk=true` |

*Per-run median ratios from `final-ecs.json` (`auto` ratio of column medians: `1.127x` / `1.458x`; `v2`: `1.530x` / `1.734x`).

### Prior Refresh (`c670c606`, `AMD EPYC 9754`, Windows x64, `Zig 0.17.1`, CPU-0, 5-Run Medians)

| Target Build | `vmVcol` Median (ms) | `aotV2` Median (ms) | `aotAvx2` Median (ms) | `vmVcol / aotV2` | `vmVcol / aotAvx2` | SHA-256 / Safety Checks |
| :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| `auto` (`x86_64_v3`) | **5.716** | 6.127 | 4.038 | `0.9329x` | `1.4156x` | `1d87e2c9...24b5` match, `checkedDivOk=true`, `branchingFallbackOk=true` |
| `v2` (`x86_64_v2`, zero AVX) | **6.507** | 6.752 | 4.451 | `0.9637x` | `1.4619x` | `1d87e2c9...24b5` match, `checkedDivOk=true`, `branchingFallbackOk=true` |

### Historical R9–R10 Baseline (`Intel Xeon Platinum 8481C`, Linux x64, `Zig 0.16.0`)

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

*(Historical R5–R6 Linux `Xeon Platinum 8481C` `host_all.c` table above.)* Latest **`1e5e6b0e`** unboxed cross-tier bridge refresh (`cross-tier-vec-pingpong`, `100,000` calls, `AMD EPYC 9754`, CPU-0): **`totalCallNs = 25.127 ns`**, **`directAotFnNs = 11.504 ns`**, **`bridgeOverheadNs = 13.623 ns`**, `tsfgValBoxings = 0`, `vecStoreAllocsSteady/Gc/Hybrid = 0/0/0`, `gcRelocations = 2`, `95%/5%` hybrid frame **`106.2412 ms`** vs full AOT **`99.5352 ms`** (**`1.0674x <= 1.15x`**, `hybridAotKept = 19`, `hybridVmRouted = 1`, `hybridUnboxedCount = 19`). Prior **`c670c606`** unboxed cross-tier bridge refresh (`cross-tier-vec-pingpong`, `100,000` calls, `AMD EPYC 9754`, CPU-0): **`totalCallNs = 25.433 ns`**, **`directAotFnNs = 10.449 ns`**, **`bridgeOverheadNs = 14.984 ns`**, `tsfgValBoxings = 0`, `vecStoreAllocsSteady/Gc/Hybrid = 0/0/0`, `gcRelocations = 2`, `95%/5%` hybrid frame **`106.2769 ms`** vs full AOT **`102.7573 ms`** (**`1.0343x <= 1.15x`**, `hybridAotKept = 19`, `hybridVmRouted = 1`, `hybridUnboxedCount = 19`).

---

## Table IV — 3D `Vec3f` + `Quatf` + `Mat4f` Joint Hierarchy TRS Skinning (`tests/bench/native-extra/vec3d-trs-skinning.ts`)

64 animation steps × 1,024 skeleton joints = **65,536 full 3D joint transforms** (`quatfFromAxisAngle`, `quatMul`, `quatRotateVec3`, `mat4fTRS`, `mat4Mul`, `mat4TransformVec4`, `vecAdd`), lowered to native LLVM `<4 x float>` SIMD vectors in `aot-vec-scratch.cpp` on AOT and to the 16B-aligned `vregs[]` 3rd register plane / `StencilCodeBuf` on `tsfg-vm` with **`vecStoreAllocs = 0` / `gcAllocs = 0`**.

### Current Refresh (`1e5e6b0e`, `AMD EPYC 9754`, Windows x64, `Zig 0.17.1`, CPU-0, Pure `.tbc`)

| Target | Float Mode | Checksum | `vecStoreAllocs` | `suites-tsfg` Median (ms) |
| :--- | :--- | :---: | :---: | ---: |
| **`tsfg-vm-stencil` (opt-in `W^X` Tier-0.5)** | Strict 0-FMA SSE2 + `vregs[]` + `x86_64_sysv` | **`1023377803`** | **0** | **2.948** |
| **`tsfg-vm-fast` (`ReleaseFast --no-fuel`)** | Pure-Zig `vregs[]` 3rd plane | **`1023377803`** | **0** | **4.705** |
| **`tsfg-vm-norm` (`ReleaseSafe` + fuel)** | Default deterministic interpreter | **`1023377803`** | **0** | **5.003** |

### Prior Refresh (`c670c606`, `AMD EPYC 9754`, Windows x64, `Zig 0.17.1`, CPU-0)

| Target / Suite | Float Mode | Checksum | `vecStoreAllocs` | `suites-tsfg` Median (ms) | `suites` Median (ms) |
| :--- | :--- | :---: | :---: | ---: | ---: |
| **`tsfg-vm-stencil` (opt-in `W^X` Tier-0.5)** | Strict 0-FMA SSE2 + `vregs[]` | **`1023377803`** | **0** | **4.669** | **4.674** |
| **`tsfg-vm-fast` (`ReleaseFast --no-fuel`)** | Pure-Zig `vregs[]` 3rd plane | **`1023377803`** | **0** | **13.989** | **14.033** |
| **`tsfg-vm-norm` (`ReleaseSafe` + fuel)** | Default deterministic interpreter | **`1023377803`** | **0** | **15.402** | **15.417** |

### Historical R10 Baseline (`Intel Xeon Platinum 8481C`, Linux x64, `Zig 0.16.0`)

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

## Optimization Evolution Summary (`R0` -> `Wave V8–V10`)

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
| **R12 (Bare-Pointer `ScratchSpan`, Strided Bulk-Fuel, 3-Inst Unified-Limit Nursery & Inline `Array.push/pop`)** | `__tsfg_ub_*` & preheader `ScratchSpan` bare-pointer unpacking + mutation-only `freshConsts` (`awfy-queens` `0` `ptrtoint`, `0.140 ms`, `1.74x`), scalarized `ByteCursor` + inline `div/rem` (`awfy-nbody` `13.09 ms` `@fast_math` / `20.16 ms` Strict `2.85x`, `game-packet-codec` `0.306 ms` `2.25x`, `clbg-fannkuch-redux` `20.92 ms` `1.48x` = `1.00x` C++), arbitrary positive-stride `k += stride` algebraic bulk-fuel multi-versioning (`awfy-sieve` `4`-inst loop, `0.104 ms` `2.57x`), 3-instruction `eff_nursery_limit` (`FastAotHeader +216`/`+224`) + lazy byte accounting, inline `__tsfg_rt_packed_arr_push/pop` + `__tsfg_cold_str_strict_check` & GVN `PHINode` self-recursive array hoisting (`Permute` `0.528 ms`, `Richards` `0.963 ms`, `Towers` `0.716 ms`, `Storage` `0.518 ms`) | `15.21 ms` (`Safe` `16.65 ms`) | **`0.920 ms`** (`0.970 ms` Strict AVX2 / `0.953 ms` Strict Best-ISA, **`1.24x` over R11**, **`1.55x` C++**, **`1.54x` faster than V8 JIT**, **Game suite `0.643 ms` beats C++ `0.645 ms`**) |
| **R13 (Single-Inheritance Compact Layout, Pure-Scalar Unboxing/DCE, `_sfr` Hoisting, Zero-Reloc `Permute.rec.nofuel` & Latch-to-Header Fuel Fold)** | Closed-world single-inheritance `CompactClassLayout` (`maxFamilyScalars` uniform prefix + `@value` prop exclusion -> `0` external `tsfg_rt_obj_get_*`/`set_scalar*` relocations in `deltablue`/`richards`/`json`/`havlak`/`cd`), read-only pure-scalar arg unboxing (`_sca`) + non-escaping heap-alloc DCE (`cd` 10-frame `gcAllocs`: `65,673 -> 27,287`), `_sfr` depth-0 self-recursive `ShadowFrame` hoisting + latch-to-header fuel folding (`AOT obligations: 63 -> 54`, `towers` `0.728 -> 0.680 ms` Strict AVX2, `0` unmet obligations), 81-line 0-relocation `Permute#permute.rec.nofuel` (`0.528 -> 0.258 ms`, **`2.05x`**, beats V8 JIT `0.373 ms` by **`1.45x`**), pre-sized `Map` (`336 B`) / `Set` (`240 B`) inline Nursery bumps, zero-`RootFrame` single-pass ASCII `stringSlice` | **`14.71 ms`** (`Safe` `15.91 ms`) | **`0.962 ms` raw / `0.937 ms` C++-norm** (`1.57x` live `cpp-o2-v2` `0.611 ms`, **AWFY Micro `0.698 ms` raw / `0.684 ms` C++-norm**, **`Orig` `1.659 -> 1.588 ms`**) |
| **R14 (Phase 3: Fixed-Register SSA Function Fuel, 57-Inst `Permute.rec.nofuel`, Perceus Reuse, Non-Entry `Alloca` Hoisting + Post-SROA Graph Coloring, Inductive Const-Arg Pruning & AVX2 `vpmovmskb` JSON SIMD)** | Whole-function SSA fuel register promotion + call-DAG transitive coalescing (`promoteFunctionFuelToSsaRegInFn`, `AOT obligations: 54 -> 1`, `9/10` AOT snapshots at `0`) + 57-inst 0-reloc `Permute#permute.rec.nofuel` (`0.246 ms`), Perceus dead-node in-place reuse + cold empty-string allocation sinking (`awfy-json` `gcAllocs` `7,912 -> 5,891`, `-25.5%`), non-entry static `Alloca` hoisting + post-SROA interference graph coloring (`awfy-havlak` `fn_28` shadow slots `133 -> 26`, stack frame `2,904 -> 1,224 B`, `0` `memset`, `151.650 ms`; `awfy-cd` `0.357 ms`), internal `__tsfg_ub_*` inductive constant-arg folding (`Towers` `packedTags` pruned -> 6-GPR 0-stack-arg recursion, `0.561 ms`), and 32-byte AVX2 `vpmovmskb + tzcnt` / SSE2 `pmovmskb` JSON string & whitespace scanning | **`14.32 ms`** (`Safe` `15.55 ms`) | **`0.875 ms` raw / `0.870 ms` C++-norm** (`1.46x` live `cpp-o2-v2` `0.598 ms`, **`18/22` beat V8 JIT `1.417 ms` (`1.62x` faster)**, **`Orig` `1.408 ms`**) |
| **R15 (`release-lto` `CompactObj8` 8B Header + Lazy `id29`, Block-0 Inline Globals, CHA Pruning, Single-Branch `toF32` & Write-Barrier Alias CSE)** | `CompactObj8` 8-byte single-word header (`[63:62]=0b11`, 16B min evacuation slot at `+8`, `0` `next_id` touches in `binary-trees`/`towers`/`richards`, lazy 29-bit inline identity hash + `ext_ids` overflow table), `FastAotHeader +232/+240/+248` zero-call Block-0 `tsfg_rt_global_get`, lazy `stringSlice` hash + 16B SIMD `tsfg_rt_string_eq` + cold `charAt` OOB empty string, closed-world `instantiatedTypeIds` CHA pruning, `!tsfg.rt.alias_scopes` write-barrier CSE, single-branch finite `toF32` narrowing + non-negative `sqrt` guard elision, and uniform-PHI/intrinsic `TsfgStrictLoopVectorizePass` (`1,161/1,161` Zig unit tests, `20/20` opt-goals, `22/22` 0-FMA) | `14.32 ms` | **`0.746 ms` raw / `0.815 ms` C++-norm** (`0.809 ms` Strict AVX2 / `0.785 ms` Strict Best, **`1.37x` live `cpp-o2-v2` `0.544 ms`**, **beats Live C++ on Game `0.93x` & CLBG `0.96x`**, **`19/22` beat V8 JIT `1.417 ms` (`1.90x` faster)**, **`Orig` `1.353 ms`**) |
| **R16+ (Wave 7 `f7b6b03e` + Review & Fix `87cf7501`: RegionArena, Perceus Reuse, CHA PIC, SwissTable Inline Probing, Win64 Tier-6 Unlock & 17-Target Cross-Engine Refresh)** | `RegionArena` at `FastAotHeader +256/+264/+272` + `ext_c8_ids` + Perceus reuse + closed-world value-box inlining + monotonic `detached_limit` + cycle-safe `fnMayReturnManagedPtrImpl`/`resolveConstOffsetBase`; CHA PIC + post-SROA inliner + `"tsfg_cls_dom"` TBAA + `retOnlyAggs` + pure self-TRE; SwissTable tombstone-free multi-probe + SIMD/SWAR strings + `PreserveMost` WB; Win64 Tier-6 unlock (`X86_64_SysV`, `NoRedZone`, tri-pile BCE, `IntCondAddRed` AVX2, `.hanoi_fast`, `.rf_nb`); `1,217/1,217` Zig tests, `38/38` E2E, `24/24` `--gc-stress`, `aotTotal: 0` | **`27.21 ms` Win64** (`Safe` `27.25 ms`, `2.27x` vs `QuickJS`, `1.14x` vs `V8 --jitless`, `2.32x` vs `LuaJIT -joff` Game) | **`0.741 ms` Win64 Strict Best** (`avx2` `0.764 ms`, **`0.833x` `clang++ -O2` `0.889 ms`**, **`0.816x` `clang++ -O3` `0.908 ms`**, **`4.09x` vs `LuaJIT JIT`**, **`2.68x` vs `V8 JIT`**, **`4.39x` vs `Bun JSC`**, **`0/22 > 1.35x`**) |
| **Wave V5–V7 (`1fb99479`, `Zig 0.17.1` / `LLVM 22.1.8`)** | `x86_64_preserve_none` 5-GPR dispatch (`25,361 B`, `54` dual-jmp), 16B `vregs[]` 3rd plane + lazy `VecStore`, `StencilCodeBuf 2.0` (`23/23` modules), zero-JIT `64-Row` Tile-SIMD (`100k ECS 5.855 ms`), `.tmeta 1.5.0` `functionHashes` + `__tsfg_ub_*` unboxed bridge (`8.140 ns`, `95%/5%` `1.1119x`); Phase 6 `r0/fp0` discarded (`+2.22%`) | **`suites-tsfg` `GM22`: `14.140 ms` fast / `13.604 ms` stencil** (`GM21`: `15.165 / 14.668 ms`, beats `luajit-interp` `17.884 ms`) | `0.743 ms` `aot-avx2` (`suites-tsfg` Wave 6 co-run) |
| **Wave V5–V7 Review-Fix (`c670c606`, `40821c83` + `e93beab3` + `338aa256`)** | ARM64 `MAP_JIT` APRR/`StencilCache`/`emitFunctionArm64`/`Op.fuel -1`, x64 `array_new` `bcache`, Tile-SIMD recurrence/`col_count`/preheader fixes, hybrid unboxed arg/arity guards + `loadAndBindHybridCliSession` + `VecStore.{loadSlots,storeSlots}` reuse; ELF `182` / **`25,193 B`** (`0` `callq`, `0` FMA, `0` AVX, `54` dual-jmp); `runtime 1,986/1,986`, `tsfgc 64/64` | **`suites-tsfg` `GM22`: `14.144 ms` fast / `9.577 ms` stencil** (`GM21`: `15.178 / 10.178 ms`; `GM23`: `14.138 / 9.283 ms`; `100k ECS`: `5.716 ms` auto / `6.507 ms` v2; `vec3d`: `4.669 ms`) | `run-aot-diff` `199/200` (pre-existing `type-09` post-SROA inline fuel delta) |
| **Wave 0 Hygiene & Split (`daf1e03c`)** | `VecStore` Major-GC Mark-Sweep, `type-09` ctor `fuel_tick` fix (`200/200`), `stencil-x64*.zig` / `dispatch-tile-simd.zig` split `<= 2,500`L, `LoopFrameState` fields; `runtime 2,014/2,014`, ELF `25,734 B` | `GM22`: `14.282 ms` fast / `9.654 ms` stencil (`suites GM22`: `13.340 ms`) | `run-aot-diff` **`200/200 MATCH`** |
| **Wave V8 (`a6eb7fb4`)** | 4-track parallel: multi-slot loop hoisting, on-stack `RAS`, structural `Tile-SIMD 2.0`, predecode fusion/field-CSE, `OFF_FN_ENTRY_TAGS_LEN` & even `arg_base` guard; `runtime 2,141/2,141` (+41 cached) | **`GM22`: `5.012 ms` fast / `3.064 ms` stencil** (`suites GM22`: `6.442 ms`) | `200/200`, `30/30` `--gc-stress` |
| **Wave V9 (`0cfa9958`)** | 3-track parallel: `x86_64_sysv` TRS skinning, 7-mod Tile bypass, inline nursery alloc + pair-chase + closure RAS, `Map`/`Set` fast probe + SSE2 string ops; `runtime 2,263/2,263` | **`GM22`: `5.072 ms` fast / `2.569 ms` stencil** (`GM23`: `2.584 ms`; `suites GM22`: `5.300 ms`; `vec3d`: `2.931 ms`) | `200/200`, `36/36` `--gc-stress` |
| **Wave V10 (`2c5504bd`)** | 3-track parallel: adaptive `8 MiB` nursery + remset minor GC + `shadeOldGray`, compact `5 B` cold stubs, recursive `ScratchSpan` + 4 zero-frame `GcObject` inliners + 7-op conditional getter; `runtime 2,298/2,298` | **`GM22`: `5.128 ms` fast / `2.215 ms` stencil** (`GM23`: `2.248 ms`; `suites GM22`: `5.043 ms`) | `200/200`, `20/20` `--gc-stress` |
| **Wave V10B + V10C Closeout (`2c984610` / `1e5e6b0e` / `c329c473`)** | Hotness-gated lazy compile, `ras_step_shift=7`, `fill-null` bulk loop, `wasm32` layout guard, `tryEmitInlineCompactPairChase` exact `phys_ops`, `norm_exit_desc_stub` SEH split; ELF `182` / **`25,734 B`** (`0 callq`, `54 dualJmp`, `0` FMA/AVX/VEX); `runtime 2,288/2,288` (`1e5e6b0e`: `2,326/2,326`), `tsfgc 64/64` | **`GM22`: `5.054 ms` fast / `2.143 ms` stencil** (`GM21`: `2.160 ms`; `GM23`: `2.173 ms`; `suites GM22`: `4.863 ms`; `awfy-list`: `1.0596 ms`; `100k ECS auto`: `5.693 ms`; warm `compile_ns`: `1.476 / 0.351 ms`) | `200/200`, **`22/22` exact 4-mode parity**, `0.738 ms` `aot-avx2`, `1.163 ms` `aot-v2` (`awfy-havlak`† follow-up) |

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

---

## Round 12: Bare-Pointer `ScratchSpan` Unpacking, Strided Bulk-Fuel Loops, 3-Instruction Unified-Limit Nursery & Inline Typed `Array.push/pop`

Measured on single pinned CPU core (`taskset -c 0` / `--pin-cpu 0`, `Intel Xeon Platinum 8481C`, `repeats=3, warmup=2, iters=9, minMs=120, maxSampleMs=2500`) after independent dual-track Runtime/GC-Safety + Disassembly review, with **1,160/1,160** passing Zig unit tests (**1,109/1,109** `runtime` + **51/51** `tooling/tsfgc`, `0` failures), **22/22** canonical checksums matched across `Orig` and `Idio`, **22/22** `Idio <= Orig (+10%)` pass (`rc = 0`), **20/20** `--assert-opt-goals` pass (`AOT Total: 63 <= 63`, `VM Total: 22 <= 22`, `0` obligation increases), **0** `libLLVMipo` dependencies (Win64 split MLIR SDK compliant), and **100% single-step `r01-t-fuel` bit-exact trap parity**:

### Four Completed Architectural Pillars

1. **Pillar 1 (`R12-1` & `R12-5a`: `__tsfg_ub_*` Bare-Pointer `ScratchSpan` Unpacking, Scalar Byte Cursors & Inline `div/rem`)**: Unpacked `ScratchSpan` handle validation (`gen + epoch + borrows + cap`) at module-internal `__tsfg_ub_*` boundaries and loop preheaders, fixed `collectConstAllocsAndShadowed` (`aot-module-ctx.cpp`) so fresh `const s = arena.allocSpan(...)` declarations are recognized as immutable disjoint allocations (`awfy-queens.ll` pairwise range-overlap `ptrtoint` instructions dropped from `12 -> 0`, accelerating **`awfy-queens` from `0.244 ms -> 0.140 ms`, `1.74x`**), promoted `ByteReader`/`ByteWriter` cursors to SSA registers (**`game-packet-codec` `0.689 ms -> 0.306 ms`, `2.25x`, `1.07x` of C++**), and inlined `i32`/`u32` `div`/`rem` with non-zero divisor strength reduction (`0` `tsfg_rt_div_*/rem_*` calls and `0` x86 `idiv`/`div` instructions, driving **`awfy-nbody` from `37.33 ms -> 13.09 ms` `@fast_math` / `46.42 ms -> 20.16 ms` Strict, `2.85x`** and **`clbg-fannkuch-redux` from `31.02 ms -> 20.92 ms`, `1.48x`, overtaking `clang++ -O2` `20.95 ms`**).
2. **Pillar 2 (`R12-2`: Arbitrary Positive-Stride `k += stride` Algebraic Bulk-Fuel Multi-Versioning)**: Generalized 64-bit and `PHINode` trap-continuation matching in `aot-loop-simd.cpp` to pre-deduct exact trip-count fuel (`n = (limit - start) / stride + 1`) and hoist linear index bounds checks out of arbitrary positive-stride loops while falling back to the single-step loop on insufficient fuel (`217` ok vs `216` `r01-t-fuel` bit-exact parity), shrinking `awfy-sieve`'s inner loop to **4 x86-64 instructions (`15` bytes, `0` in-loop fuel or bounds branches)** and accelerating **`awfy-sieve` from `0.267 ms -> 0.104 ms` Strict AVX2 (`2.57x`, `3.76x` faster than V8 JIT `0.391 ms`)**.
3. **Pillar 3 (`R12-3`: 3-Instruction Unified-Limit Nursery & Lazy Accounting)**: Added `eff_nursery_limit_ptr` (`FastAotHeader +216`, computing `min(nursery_end, cursor + budget_rem)`) and `nursery_synced_cursor_ptr` (`+224`, preserving the 256-byte `FastAotHeader` size) with zero-drift `flushAotNurseryAccounting` and `refreshAotNurseryLimit` synchronization across all Minor/Major GC, cross-tier thunk, hot-reload, and C-ABI boundaries, collapsing all 5 AOT inline Nursery allocators (`16a`, `16b`, `16b2`, `16c`, `16d`) to a single unified pointer comparison (`0` hot-path `live_bytes` `+176` or `young_count` `+184` memory updates, verified across `2,250,002` allocations and `21` GC cycles under a `4 MB` heap cap) — accelerating **`awfy-richards` (`1.090 -> 0.963 ms`, beating V8 JIT `1.026 ms`)**, **`awfy-towers` (`0.791 -> 0.716 ms`)**, **`awfy-storage` (`0.559 -> 0.518 ms`)**, **`awfy-list` (`0.309 -> 0.285 ms`, beating V8 JIT `0.311 ms`)**, and **`awfy-bounce` (`0.151 -> 0.130 ms`)**.
4. **Pillar 4 (`R12-4` & `R12-5b`: Inline Typed `Array.push/pop`, Cold Strict-String Outlining & GVN `PHINode` Self-Recursive Hoisting)**: Inlined spare-capacity `__tsfg_rt_packed_arr_push/pop` fast paths with full generational (`pk == 12`) card-table + SATB (`major_marking_active == 0`) write barriers, `borrows == 0` guard, `+qNaN` canonicalization, and `CAotShadowFrame` root retention on slow reallocation (`awfy-havlak` `184.6 -> 179.3 ms`), outlined cold strict-string checks into `cold noinline` `__tsfg_cold_str_strict_check` (`75` IR sites in `awfy-json` folded to `2` cold calls with `0` hot-frame `TsfgVal` allocas), and added `(argNo, edgeOff)` fixed-point `PHINode` closure in `hoistInvariantSelfRecFieldPackedArraysInFn` (`awfy-permute` `0.573 -> 0.528 ms`, exact fuel `27402` ok vs `27401` `r01-t-fuel`).

### Round 12 All-22-Workload Steady-State Matrix (`Intel Xeon Platinum 8481C`, `--pin-cpu 0`, Median, ms)

| Benchmark | Suite | Checksum | `R11 AOT Best` | `R12 AOT Orig` | `R12 AOT v2` | `R12 AOT AVX2` | `R12 AOT @fast_math` | `R12 AOT Best` | `V8 JIT` | `clang++ -O2` | `R11 / R12` | `R12 / C++` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | `awfy-micro` | `13310` | 0.151 | 0.263 | 0.130 | 0.130 | 0.134 | **0.130** | 0.226 | 0.075 | **`1.16x`** | `1.73x` |
| `awfy-cd` | `awfy-macro` | `42` | 0.385 | 0.552 | 0.597 | 0.384 | 0.434 | **0.384** | 3.581 | 0.105 | `1.00x` | `3.65x` |
| `awfy-deltablue` | `awfy-macro` | `227449` | 0.232 | 0.270 | 0.282 | 0.239 | 0.244 | **0.239** | 0.600 | 0.074 | `0.97x` | `3.23x` |
| `awfy-havlak` | `awfy-macro` | `16055213` | 184.600 | 180.508 | 179.330 | 191.095 | 185.709 | **179.330** | 117.900 | 78.810 | `1.03x` | `2.28x` |
| `awfy-json` | `awfy-macro` | `2022701561` | 0.576 | 0.835 | 0.699 | 0.597 | 0.696 | **0.597** | 0.622 | 0.239 | `0.97x` | `2.50x` |
| `awfy-list` | `awfy-micro` | `100` | 0.309 | 0.308 | 0.329 | 0.285 | 0.294 | **0.285** | 0.311 | 0.188 | `1.08x` | `1.52x` |
| `awfy-mandelbrot` | `awfy-micro` | `191` | 36.220 | 41.052 | 39.917 | 39.279 | 36.004 | **36.004** | 40.030 | 40.860 | `1.01x` | **`0.88x`** |
| `awfy-nbody` | `awfy-micro` | `-169085989` | 37.330 | 80.134 | 20.164 | 25.672 | 13.088 | **13.088** | 143.500 | 11.850 | **`2.85x`** | `1.10x` |
| `awfy-permute` | `awfy-micro` | `86600` | 0.573 | 0.548 | 0.532 | 0.528 | 0.539 | **0.528** | 0.373 | 0.190 | `1.08x` | `2.78x` |
| `awfy-queens` | `awfy-micro` | `10` | 0.244 | 0.373 | 0.146 | 0.151 | 0.140 | **0.140** | 0.317 | 0.098 | **`1.74x`** | `1.43x` |
| `awfy-richards` | `awfy-macro` | `729923` | 1.090 | 1.075 | 1.036 | 0.963 | 1.022 | **0.963** | 1.026 | 0.373 | `1.13x` | `2.58x` |
| `awfy-sieve` | `awfy-micro` | `6690` | 0.267 | 0.519 | 0.110 | 0.104 | 0.121 | **0.104** | 0.391 | 0.093 | **`2.57x`** | `1.12x` |
| `awfy-storage` | `awfy-micro` | `5461` | 0.559 | 0.586 | 0.745 | 0.518 | 0.525 | **0.518** | 0.344 | 0.284 | `1.08x` | `1.82x` |
| `awfy-towers` | `awfy-micro` | `81910` | 0.791 | 0.746 | 0.783 | 0.728 | 0.716 | **0.716** | 0.568 | 0.281 | `1.10x` | `2.55x` |
| `clbg-binary-trees` | `clbg` | `4398` | 0.088 | 0.110 | 0.244 | 0.102 | 0.104 | **0.102** | 0.049 | 0.084 | `0.87x` | `1.21x` |
| `clbg-fannkuch-redux` | `clbg` | `8629030` | 31.020 | 40.311 | 21.121 | 21.047 | 20.922 | **20.922** | 22.690 | 20.950 | **`1.48x`** | **`1.00x`** |
| `clbg-spectral-norm` | `clbg` | `127422287` | 1.652 | 1.650 | 1.839 | 1.525 | 1.437 | **1.437** | 1.202 | 1.096 | `1.15x` | `1.31x` |
| `game-aabb-raycast` | `game` | `-2001084677` | 0.693 | 1.025 | 0.645 | 0.640 | 0.946 | **0.640** | 2.658 | 1.157 | `1.08x` | **`0.55x`** |
| `game-ecs-boids` | `game` | `-1705226659` | 1.173 | 1.677 | 1.070 | 1.091 | 1.017 | **1.017** | 2.425 | 0.621 | **`1.15x`** | `1.64x` |
| `game-grid-astar` | `game` | `1952325420` | 7.056 | 38.152 | 6.457 | 6.602 | 6.232 | **6.232** | 7.062 | 5.399 | `1.13x` | `1.15x` |
| `game-host-c-abi` | `game` | `-357437796` | 0.094 | 0.144 | 0.190 | 0.092 | 0.089 | **0.089** | 0.100 | 0.100 | `1.06x` | **`0.89x`** |
| `game-packet-codec` | `game` | `1033396843` | 0.689 | 3.309 | 0.310 | 0.313 | 0.306 | **0.306** | 0.594 | 0.286 | **`2.25x`** | `1.07x` |
| **GeoMean (All 22)** | **All (22)** | **22/22 OK** | **1.141** | **1.659** | **1.107** | **0.970** | **0.965** | **0.920** | **1.417** | **0.595** | **`1.24x`** | **`1.55x`** |

---

## Round 13 (Phase 2): Single-Inheritance Compact Layout, Pure-Scalar Unboxing/DCE, `_sfr` Shadow-Frame Hoisting, Zero-Relocation `Permute.rec.nofuel` & Latch-to-Header Fuel Folding

Measured on single pinned CPU core (`taskset -c 0` / `--pin-cpu 0`, `Intel Xeon Platinum 8481C`, `repeats=3, warmup=2, iters=9, minMs=120, maxSampleMs=2500`) after independent dual-track GC/Fuel/NaN/Hot-Reload Safety + Disassembly review, with **1,160/1,160** passing Zig unit tests (**1,109/1,109** `runtime` + **51/51** `tooling/tsfgc`, `0` failures), **22/22** canonical checksums matched across `Orig` and `Idio`, **22/22** `Idio <= Orig (+10%)` pass (`rc = 0`), **20/20** `--assert-opt-goals` pass (**`AOT Total: 63 -> 54` (`-14.3%`)**, **`6/10` AOT snapshots at `0`**, `VM Total: 22 <= 22`, `0` obligation increases), **0** `libLLVMipo` dependencies, **0** governed-file edits, all 4 profiles (`dev-hotreload`, `release-patchable`, `release`, `release-lto`) verified across multi-GC runs, and **100% single-step `r01-t-fuel` bit-exact trap parity**:

### Four Completed Architectural Pillars

1. **Pillar 1 (`R13-1`: Read-Only Pure-Scalar Arg Unboxing (`_sca`), Non-Escaping Heap-Alloc DCE, `_sfr` Self-Recursive `ShadowFrame` Hoisting & Pre-Sized Inline Nursery `Map`/`Set`)**: Re-ordered post-inline AOT passes (`mergeNestedShadowFramesInFn` -> `promoteReadOnlyPureScalarObjArgsInModule` -> `eliminateNonEscapingPureScalarHeapAllocsInFn` -> `markProvenInBoundsPackedScalarSetsInFn` -> `eliminateZeroGcShadowFramesInModule`) so non-escaping `Vector2D`/`Vector3D` allocations unbox across helper boundaries and vanish (**`awfy-cd` 10-frame `gcAllocs` dropped `65,673 -> 27,287` (`-58.5%`)**, `Orig` `0.552 -> 0.502 ms`); added `hoistInvariantSelfRecShadowFrameToWrapperInFn` (`_sfr`, preserving `dso_local` across `--profile release-patchable` and verifying multi-block CFG kills) to hoist depth-0 `ShadowFrame` push/pop out of self-recursive functions (**`awfy-towers` Strict AVX2 `0.728 -> 0.680 ms`, `Orig` `0.746 -> 0.668 ms`**); and added `!shouldCollectMinor` `allocNurseryBytesFast` plus pre-sized inline Nursery bumps for `Map` (`336 B`, `cap=4, buckets=8`, `224 B` AVX zeroed) and `Set` (`240 B`, `cap=4, buckets=8`, `128 B` AVX zeroed).
2. **Pillar 2 (`R13-2a`: Closed-World Single-Inheritance `CompactClassLayout` & `@value` Property Isolation)**: Excluded `@value` struct properties (`rtd->kind == "value"`) from `polymorphicPropNames` and extended `CompactClassLayout` in `aot-module-ctx.cpp` to single-inheritance class families using `{0, 0}` for zero-field base/leaf classes and `maxFamilyScalars` uniform prefix offsets for field-bearing hierarchies — eliminating **`100%` (`0` remaining) of external `tsfg_rt_obj_get_*` and `tsfg_rt_obj_set_scalar*` relocations across `awfy-deltablue`, `awfy-richards`, `awfy-json`, `awfy-havlak`, and `awfy-cd`** (`Orig` `json` `0.835 -> 0.731 ms`, `richards` `1.075 -> 0.983 ms`, `deltablue` `0.270 -> 0.259 ms`).
3. **Pillar 3 (`R13-2b`: 81-Line Zero-Relocation `Permute#permute.rec.nofuel` & Zero-`RootFrame` Single-Pass ASCII `stringSlice`)**: Extended invariant self-recursive `PackedArray` specialization in `aot-loop-simd.cpp` to unwrap `ZExt`/`SExt`/`0xFFFF` tag masks, pre-`InstCombine` `Or(vtag==3, vtag==11)`, and `tsfg_rt_record_aot_frame`, collapsing `__tsfg_ub_tsfg_hot_fn_3.rec.nofuel` from `354` assembly lines to **79 instructions (`81` lines) with `0` external call relocations, `0` bounds/tag/trap/fault checks, and `1` `jg` in the swap loop** — accelerating **`awfy-permute` from `0.528 ms -> 0.258 ms` (`2.05x` faster, beating Node.js V8 JIT `0.373 ms` by `1.45x`, `1.33x` of live `clang++ -O2` `0.194 ms`, exact fuel `27402` ok / `27401` `r01-t-fuel`)**; paired with `!invariant.load` on immutable string headers and a zero-`RootFrame` single-pass ASCII `stringSlice` (`aux_u32_2 = 1` UTF-8 validity flag) in `runtime/core/string-ops.zig` (`tsfg-vm-fast` `15.21 -> 14.71 ms`).
4. **Pillar 4 (`R13-3`: Latch-to-Header Loop Fuel Folding & Intra-Block Write-Barrier Header CSE)**: Extended `coalesceCrossBranchFuelStepsOnce` (`Pattern C`) in `aot-loop-simd.cpp` to fold loop-latch `fuel_step` instructions across backedges into unique loop headers (preserving exact 1st-iteration and `k`-th-iteration `r01-t-fuel` trap counts) and deduplicated redundant object-header loads across consecutive same-object write barriers, reducing **`UNCOALESCED_LOOP_FUEL` from `63 -> 54` (`-14.3%`)** (`cd_aot: 23 -> 18`, `json_aot: 34 -> 32`, `towers_aot: 2 -> 0`, bringing **6 of 10 AOT snapshots to `0` unmet obligations**).

### `--emit-opt-goals` Obligation Convergence (20 Snapshots, R11/R12 -> R13)

| Tier | Obligation Metric | Round 11 / 12 | Round 13 | Reduction |
| :--- | :--- | ---: | ---: | ---: |
| **AOT** | `NESTED_SHADOW_FRAME` | 0 | **0** | **0 remaining** |
| **AOT** | `DYNAMIC_ARRAY_KIND_SWITCH` | 0 | **0** | **0 remaining** |
| **AOT** | `STRICT_NAN_SANITIZE_IN_LOOP` | 0 | **0** | **0 remaining** |
| **AOT** | `BOXED_CALL_FALLBACK` | 0 | **0** | **0 remaining** |
| **AOT** | `UNCOALESCED_LOOP_FUEL` | 63 | **54** | **-14.3%** (`cd: 23->18`, `json: 34->32`, `towers: 2->0`; `6/10` AOT files at `0`) |
| **AOT Total** | **All AOT Obligations** | **63** | **54** | **-14.3% (20/20 PASS)** |
| **VM** | `DYNAMIC_ARRAY_KIND_SWITCH` | 0 | **0** | **0 remaining** |
| **VM** | `VM_COLD_DISPATCH_FALLBACK` | 0 | **0** | **0 remaining** |
| **VM** | `VM_POLYMORPHIC_REG_WEB` | 22 | **22** | **0 increases** |
| **VM Total** | **All VM Obligations** | **22** | **22** | **20/20 PASS** |

### Round 13 All-22-Workload Steady-State Matrix (`Intel Xeon Platinum 8481C`, `--pin-cpu 0`, Median, ms)

> **Host Clock Normalization Note**: Each Round 13 idiomatic run co-executes `cpp-o2-v2` (`clang++ 22.1.6 -O2 -march=x86-64-v2 -fno-fast-math`) on the same pinned core (`Live C++` GeoMean `0.611 ms` vs R11/R12 quiet-host reference `0.595 ms`, `+2.7%` sibling-tenant clock drift). Both raw unnormalized medians (`R13 Best`) and live-`cpp-o2-v2` ratios / `0.595 ms`-anchored C++-normalized equivalents (`R13 C++-Norm`) are reported side-by-side below.

| Benchmark | Suite | Checksum | `R12 Best` | `R13 Orig` | `R13 v2` | `R13 AVX2` | `R13 @fast_math` | `R13 Best` | `Live C++` (`Ref`) | `R13 / Live C++` | `R13 C++-Norm` | `V8 JIT` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | `awfy-micro` | `13310` | 0.130 | 0.268 | 0.148 | 0.147 | 0.154 | **0.147** | 0.080 (`0.075`) | `1.83x` | 0.137 | 0.226 |
| `awfy-cd` | `awfy-macro` | `42` | 0.384 | **0.502** | 0.636 | 0.423 | 0.473 | **0.423** | 0.110 (`0.105`) | `3.85x` | 0.404 | 3.581 |
| `awfy-deltablue` | `awfy-macro` | `227449` | 0.239 | **0.259** | 0.310 | 0.271 | 0.268 | **0.268** | 0.075 (`0.074`) | `3.59x` | 0.266 | 0.600 |
| `awfy-havlak` | `awfy-macro` | `16055213` | 179.330 | 199.966 | 198.942 | 209.513 | 206.114 | **198.942** | 80.857 (`78.810`) | `2.46x` | 193.906 | 117.900 |
| `awfy-json` | `awfy-macro` | `2022701561` | 0.597 | **0.731** | 0.721 | 0.652 | 0.643 | **0.643** | 0.251 (`0.239`) | `2.56x` | **0.613** | 0.622 |
| `awfy-list` | `awfy-micro` | `100` | 0.285 | 0.313 | 0.362 | 0.317 | 0.320 | **0.317** | 0.187 (`0.188`) | `1.70x` | 0.319 | 0.311 |
| `awfy-mandelbrot` | `awfy-micro` | `191` | 36.004 | **36.329** | 43.586 | 44.092 | 36.726 | **36.726** | 41.633 (`40.860`) | **`0.88x`** | **36.044** | 40.030 |
| `awfy-nbody` | `awfy-micro` | `-169085989` | 13.088 | 83.591 | 21.940 | 27.544 | 14.521 | **14.521** | 11.974 (`11.850`) | `1.21x` | 14.370 | 143.500 |
| `awfy-permute` | `awfy-micro` | `86600` | 0.528 | **0.266** | 0.299 | 0.258 | 0.266 | **0.258** | 0.194 (`0.190`) | **`1.33x`** | **0.253** | 0.373 |
| `awfy-queens` | `awfy-micro` | `10` | 0.140 | 0.397 | 0.159 | 0.159 | 0.169 | **0.159** | 0.100 (`0.098`) | `1.59x` | 0.156 | 0.317 |
| `awfy-richards` | `awfy-macro` | `729923` | 0.963 | **0.983** | 1.134 | 1.002 | 1.026 | **1.002** | 0.386 (`0.373`) | `2.60x` | **0.969** | 1.026 |
| `awfy-sieve` | `awfy-micro` | `6690` | 0.104 | **0.501** | 0.117 | 0.116 | 0.132 | **0.116** | 0.095 (`0.093`) | `1.23x` | 0.114 | 0.391 |
| `awfy-storage` | `awfy-micro` | `5461` | 0.518 | **0.519** | 0.660 | 0.520 | 0.491 | **0.491** | 0.288 (`0.284`) | `1.70x` | **0.483** | 0.344 |
| `awfy-towers` | `awfy-micro` | `81910` | 0.716 | **0.668** | 0.850 | 0.680 | 0.709 | **0.680** | 0.288 (`0.281`) | `2.36x` | **0.664** | 0.568 |
| `clbg-binary-trees` | `clbg` | `4398` | 0.102 | **0.094** | 0.262 | 0.094 | 0.108 | **0.094** | 0.089 (`0.084`) | **`1.06x`** | **0.089** | 0.049 |
| `clbg-fannkuch-redux` | `clbg` | `8629030` | 20.922 | 43.874 | 24.404 | 23.986 | 24.152 | **23.986** | 22.147 (`20.950`) | **`1.08x`** | 22.690 | 22.690 |
| `clbg-spectral-norm` | `clbg` | `127422287` | 1.437 | 1.685 | 2.122 | 1.772 | 1.690 | **1.690** | 1.197 (`1.096`) | `1.41x` | 1.548 | 1.202 |
| `game-aabb-raycast` | `game` | `-2001084677` | 0.640 | 1.113 | 0.722 | 0.676 | 1.033 | **0.676** | 1.222 (`1.157`) | **`0.55x`** | **0.640** | 2.658 |
| `game-ecs-boids` | `game` | `-1705226659` | 1.017 | 1.765 | 1.252 | 1.291 | 1.230 | **1.230** | 0.625 (`0.621`) | `1.97x` | 1.222 | 2.425 |
| `game-grid-astar` | `game` | `1952325420` | 6.232 | 41.433 | 7.345 | 7.368 | 7.291 | **7.291** | 5.230 (`5.399`) | `1.39x` | 7.527 | 7.062 |
| `game-host-c-abi` | `game` | `-357437796` | 0.089 | 0.150 | 0.204 | 0.097 | 0.096 | **0.096** | 0.098 (`0.100`) | **`0.98x`** | 0.098 | 0.100 |
| `game-packet-codec` | `game` | `1033396843` | 0.306 | 3.520 | 0.343 | 0.338 | 0.338 | **0.338** | 0.298 (`0.286`) | `1.13x` | 0.324 | 0.594 |
| **GeoMean (All 22)** | **All (22)** | **22/22 OK** | **0.920** | **1.588** | **1.171** | **1.011** | **1.010** | **0.962** | **0.611** (`0.595`) | **`1.57x`** | **0.937** | **1.417** |

---

## Round 14 (Phase 3): Fixed-Register Function Fuel, Perceus Dead-Node Reuse, Non-Entry `Alloca` Hoisting + Post-SROA Graph Coloring, Inductive Const-Arg Pruning & AVX2 `vpmovmskb` JSON Byte-Scan SIMD

Measured on single pinned CPU core (`taskset -c 0` / `--pin-cpu 0`, `Intel Xeon Platinum 8481C`, `repeats=3, warmup=2, iters=9, minMs=120, maxSampleMs=2500`) after independent dual-track Runtime/GC/Fuel/NaN Safety + Disassembly review, with **1,160/1,160** passing Zig unit tests (**1,109/1,109** `runtime` + **51/51** `tooling/tsfgc`, `0` failures), **22/22** canonical checksums matched across `Orig` and `Idio`, **22/22** `Idio <= Orig (+10%)` pass (`rc = 0`), **20/20** `--assert-opt-goals` pass (**`AOT Total: 54 -> 1` (`-98.1%`, `9/10` snapshots at `0`)**, `VM Total: 22 <= 22`, `0` obligation increases), **0** `libLLVMipo` dependencies, **0** governed-file edits, all 4 profiles (`dev-hotreload`, `release-patchable`, `release`, `release-lto`) verified across multi-GC runs, and **100% single-step `r01-t-fuel` bit-exact trap parity**:

### Four Completed Architectural Pillars

1. **Pillar 1 (`R14-1`: Whole-Function SSA Fuel Register Promotion, Call-DAG Coalescing & `.rec.nofuel` Self-Slice Synergy)**: Added `promoteFunctionFuelToSsaRegInFn`, DAG leaf budget folding, and post-zero-GC-frame `PromotePass + SROAPass` + `.nofuel`/`.rf` dead self-passthrough parameter pruning (`aot-loop-simd.cpp`), loading `eng.fuel` once via `__tsfg_rt_fuel_loop_begin` in function prologues, maintaining `rem` in a pinned GPR across loops and acyclic branches, committing `base - rem` only at cold fuel-exhaustion, trap, GC/call, and return boundaries (**`AOT obligations: 54 -> 1` (`cd: 18 -> 0`, `json: 32 -> 0`, `raycast: 1 -> 0`)**), and shrinking `Permute#permute` (`__tsfg_ub_tsfg_hot_fn_3.rec.nofuel`) from 81 assembly lines to **57 machine instructions (58 non-padding lines, `0` external relocations, `0` stack spills, 4-GPR signature)**.
2. **Pillar 2 (`R14-2`: Perceus Dead-Node In-Place Reuse & Cold Empty-String Allocation Sinking)**: Added zero-GC / dead-reference reuse specialization and `sinkColdEmptyStringAllocsInFn` across shadow-frame `CompactObj16` roots (`JsonPureStringParser#endCapture`), eliminating **`2,021` per-iteration heap allocations in `awfy-json` (`gcAllocDelta`: `7,912 -> 5,891`, `-25.5%`)** while preserving `GcObject.id` uniqueness whenever identity maps/sets are live.
3. **Pillar 3 (`R14-3`: Non-Entry Static `Alloca` Hoisting, Post-SROA Shadow-Slot Interference Graph Coloring & Inductive Const-Arg Pruning)**: Hoisted inlined dynamic-block static allocas into the entry block (`hoistStaticNonEntryAllocasInFn`) and split `compactShadowFrameSlotsInFn` into pre-SROA scalar promotion (`allowColoring=false`) followed by post-escape-analysis interference graph coloring (`allowColoring=true`, with `functionHasAnyNonSelfGcCall`-aware recursive self-call GC-safepoint barrier enforcement across `slotCrossesGc`, `elideFreshYoungWriteBarriersInFn`, and `hoistZeroGcLoopShadowLoadsInFn`), shrinking `HavlakLoopFinder#findLoops` (`__tsfg_ub_tsfg_hot_fn_28`) shadow slots from **`133 -> 26` (`2,128 -> 416 B`, `-80.5%`)** and total stack frame from **`2,904 -> 1,224 B` (`-57.9%`, `0` `memset` calls, `0` dynamic `%rsp` adjustments)** while cutting `awfy-cd` single-frame allocations `5,341 -> 5,177` (`-164`); paired with `propagateConstArgsOnInternalFnsInModule` (`awfy-towers` `moveDisks` `packedTags` folded and pruned -> **6-register zero-stack-arg recursion**, `0` `0x70(%rsp)` loads, `0` `0x30000` tag masks, stack frame `56 -> 24 B`).
4. **Pillar 4 (`R14-4`: AVX2 32-Byte `vpmovmskb + tzcnt` & SSE2 16-Byte `pmovmskb` Parallel JSON Byte-Scan SIMD)**: Vectorized single-byte JSON string (`< 0x20 || '"' || '\\'`) and whitespace (`' ' | '\t' | '\n' | '\r'`) scan loops in `vectorizeByteScanLoopsInFn` (`80` YMM `vpmovmskb` sites in `json_avx2.out`: `16` in `readStringInternal` + `16` in `skipWhiteSpace`; `96` XMM `pmovmskb` sites in `json_v2.out`) behind exact `reqFuel = (len - start + 1) * stepCost` pre-checks so sub-budget runs fall back seamlessly to the single-step scalar loop with bit-exact `r01-t-fuel` trap step parity (`exactFuel = 83410`).

### Round 14 All-22-Workload Steady-State Matrix (`Intel Xeon Platinum 8481C`, `--pin-cpu 0`, Median, ms)

| Benchmark | Suite | Checksum | `R13 Best` | `R14 Orig` | `R14 v2` | `R14 AVX2` | `R14 @fast_math` | `R14 Best` | `Live C++` (`Ref`) | `R14 / Live C++` | `R14 C++-Norm` | `V8 JIT` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | `awfy-micro` | `13310` | 0.147 | 0.202 | 0.153 | 0.138 | 0.136 | **0.136** | 0.079 (`0.075`) | `1.72x` | 0.129 | 0.226 |
| `awfy-cd` | `awfy-macro` | `42` | 0.423 | 0.381 | 0.521 | 0.357 | 0.441 | **0.357** | 0.103 (`0.105`) | `3.46x` | 0.363 | 3.581 |
| `awfy-deltablue` | `awfy-macro` | `227449` | 0.268 | 0.217 | 0.277 | 0.220 | 0.231 | **0.220** | 0.072 (`0.074`) | `3.07x` | 0.227 | 0.600 |
| `awfy-havlak` | `awfy-macro` | `16055213` | 198.942 | 184.427 | 151.650 | 177.926 | 176.380 | **151.650** | 75.528 (`78.810`) | `2.01x` | 158.240 | 117.900 |
| `awfy-json` | `awfy-macro` | `2022701561` | 0.643 | 0.518 | 0.690 | 0.537 | 0.542 | **0.537** | 0.237 (`0.239`) | `2.26x` | 0.540 | 0.622 |
| `awfy-list` | `awfy-micro` | `100` | 0.317 | 0.293 | 0.326 | 0.299 | 0.311 | **0.299** | 0.183 (`0.188`) | `1.63x` | 0.307 | 0.311 |
| `awfy-mandelbrot` | `awfy-micro` | `191` | 36.726 | 34.860 | 42.143 | 42.158 | 35.939 | **35.939** | 41.230 (`40.860`) | `0.87x` | 35.616 | 40.030 |
| `awfy-nbody` | `awfy-micro` | `-169085989` | 14.521 | 78.080 | 21.167 | 27.374 | 14.180 | **14.180** | 12.236 (`11.850`) | `1.16x` | 13.733 | 143.500 |
| `awfy-permute` | `awfy-micro` | `86600` | 0.258 | 0.241 | 0.269 | 0.250 | 0.246 | **0.246** | 0.195 (`0.190`) | `1.27x` | 0.240 | 0.373 |
| `awfy-queens` | `awfy-micro` | `10` | 0.159 | 0.392 | 0.166 | 0.154 | 0.154 | **0.154** | 0.099 (`0.098`) | `1.56x` | 0.153 | 0.317 |
| `awfy-richards` | `awfy-macro` | `729923` | 1.002 | 0.891 | 1.000 | 0.920 | 1.002 | **0.920** | 0.374 (`0.373`) | `2.46x` | 0.917 | 1.026 |
| `awfy-sieve` | `awfy-micro` | `6690` | 0.116 | 0.393 | 0.100 | 0.098 | 0.100 | **0.098** | 0.096 (`0.093`) | `1.02x` | 0.095 | 0.391 |
| `awfy-storage` | `awfy-micro` | `5461` | 0.491 | 0.526 | 0.744 | 0.535 | 0.536 | **0.535** | 0.292 (`0.284`) | `1.83x` | 0.520 | 0.344 |
| `awfy-towers` | `awfy-micro` | `81910` | 0.680 | 0.544 | 0.730 | 0.561 | 0.576 | **0.561** | 0.282 (`0.281`) | `1.99x` | 0.558 | 0.568 |
| `clbg-binary-trees` | `clbg` | `4398` | 0.094 | 0.100 | 0.251 | 0.095 | 0.102 | **0.095** | 0.084 (`0.084`) | `1.14x` | 0.096 | 0.049 |
| `clbg-fannkuch-redux` | `clbg` | `8629030` | 23.986 | 34.208 | 23.625 | 25.990 | 26.088 | **23.625** | 21.905 (`20.950`) | `1.08x` | 22.595 | 22.690 |
| `clbg-spectral-norm` | `clbg` | `127422287` | 1.690 | 1.163 | 1.176 | 1.287 | 1.228 | **1.176** | 1.138 (`1.096`) | `1.03x` | 1.132 | 1.202 |
| `game-aabb-raycast` | `game` | `-2001084677` | 0.676 | 1.105 | 0.700 | 0.666 | 1.079 | **0.666** | 1.196 (`1.157`) | `0.56x` | 0.644 | 2.658 |
| `game-ecs-boids` | `game` | `-1705226659` | 1.230 | 1.760 | 1.196 | 1.151 | 1.132 | **1.132** | 0.601 (`0.621`) | `1.88x` | 1.170 | 2.425 |
| `game-grid-astar` | `game` | `1952325420` | 7.291 | 40.245 | 6.941 | 7.131 | 6.909 | **6.909** | 5.248 (`5.399`) | `1.32x` | 7.107 | 7.062 |
| `game-host-c-abi` | `game` | `-357437796` | 0.096 | 0.138 | 0.178 | 0.087 | 0.086 | **0.086** | 0.099 (`0.100`) | `0.87x` | 0.087 | 0.100 |
| `game-packet-codec` | `game` | `1033396843` | 0.338 | 3.553 | 0.340 | 0.331 | 0.323 | **0.323** | 0.285 (`0.286`) | `1.13x` | 0.323 | 0.594 |
| **GeoMean (All 22)** | **All (22)** | **22/22 OK** | **0.962** | **1.408** | **1.065** | **0.927** | **0.927** | **0.875** | **0.598** (`0.595`) | **`1.46x`** | **0.870** | **1.417** |

---

## Round 15: `release-lto` `CompactObj8` 8-Byte Object Header, Lazy 29-Bit Identity Hash, Inline Block-0 Globals, Closed-World CHA Pruning & Single-Branch `toF32` Narrowing

Round 15 shrinks the 22-workload `tsfg-aot` geometric mean from **`0.875 ms` -> `0.746 ms` Raw Best** (**`0.809 ms` Strict AVX2** / **`0.785 ms` Strict Best** / **`0.815 ms` C++-Norm**, **`1.37x`** of co-scheduled live `clang++ 22.1.6 -O2` `0.544 ms` — down from `1.46x` in R14 and `1.92x` in R11 — and **`1.90x` faster than `Node.js V8 JIT` `1.417 ms`**, winning **`19/22`** workloads), while overtaking live `clang++ -O2` across **two entire benchmark suites**: **Game Suite (`0.539 ms` vs `0.579 ms`, `0.93x` C++)** and **CLBG Suite (`1.136 ms` vs `1.180 ms`, `0.96x` C++)**, and lowering pure JS-compatible `Orig` from **`1.408 ms` -> `1.353 ms`** (`22/22` `Idio <= Orig (+10%)` PASS, `1,161/1,161` Zig unit tests PASS, `20/20` `--assert-opt-goals` PASS, `22/22` strict `.o` `0` FMA instructions).

### Three Completed Architectural Pillars

1. **Pillar 1 (`CompactObj8` 8-Byte Single-Word Object Header & Lazy 29-Bit Identity Hashing)**: Under `--profile release-lto`, fixed-layout `class_instance` and `value_box` objects (`num_scalars <= 15`, `num_edges <= 15`, `type_id <= 65535`) pack their entire header into one 64-bit word (`+0..+1` `u16` `type_id`, `+2` `u8` `flags`, `+3` `u8` `(num_edges<<4)|num_scalars`, `+4..+7` `hi32` with `[63:62] = 0b11`, bit 0 `is_forwarded`, bits `1..29` lazy `id29` initialized to `0`), placing payload at `base + 8` (`16 B` minimum block size so Cheney evacuation stores 64-bit forwarding pointers at `base + 8`) and eliminating `100%` of `FastAotHeader +152` (`gc_next_id`) loads/increments/stores on allocation fast paths (`0` `next_id` references in `clbg-binary-trees`, `awfy-towers`, `awfy-richards`; `clbg-binary-trees` `0.095 -> 0.066 ms` = **`0.77x` Live C++**). Unhashed objects short-circuit `Map.get` / `Set.has` in 3 instructions (`id29 == 0` -> instant miss).
2. **Pillar 2 (Zero-Call Block-0 Global Loads & SIMD/Lazy-Hash String Operations)**: Bound `FastAotHeader` `rsv2..rsv4` (`+232/+240/+248`) to Block-0 `slots.items.ptr`, `init_flags.items.ptr`, and `slots.items.len` for inline zero-call `tsfg_rt_global_get` in standalone `release-lto` modules (preserving cold TDZ trap fallback), switched `stringSlice` to lazy `aux_u64 = 0` hashing, sank `charAt` OOB `""` allocation to a cold block, and replaced character-by-character `tsfg_rt_str_eq_helper` loops with 16-byte SIMD `tsfg_rt_string_eq` (`awfy-json` `0.537 -> 0.427 ms`).
3. **Pillar 3 (Closed-World `instantiatedTypeIds` CHA Pruning, Write-Barrier Alias-Scope CSE & Single-Branch `toF32` Narrowing)**: Fixed `markCAbiType` primitive export pollution so whole-program `allObjectsCompact16`, `moduleUsesCompact8`, and `instantiatedTypeIds` activate cleanly; pruned uninstantiated base classes from CHA polymorphic inline caches; tagged write-barrier `*major_marking_ptr` and header flag loads with disjoint `!tsfg.rt.alias_scopes` (`awfy-cd` `0.357 -> 0.290 ms`, `awfy-deltablue` `0.220 -> 0.179 ms`, `awfy-richards` `0.920 -> 0.822 ms`, `awfy-storage` `0.535 -> 0.435 ms`, `awfy-towers` `0.561 -> 0.514 ms`); and collapsed `toF32` checked narrowing to a single `(bitcast<i32>(f) & 0x7fffffff) < 0x7f800000` finite fast-path check (`game-ecs-boids` `1.132 -> 0.597 ms`, **`1.89x` speedup**).

### Round 15 All-22-Workload Steady-State Matrix (`Intel Xeon Platinum 8481C`, `--pin-cpu 0`, Median, ms)

| Benchmark | Suite | Checksum | `R14 Best` | `R15 Orig` | `R15 v2` | `R15 AVX2` | `R15 @fast_math` | `R15 Best` | `Live C++` (`Ref`) | `R15 / Live C++` | `R15 C++-Norm` | `V8 JIT` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | `awfy-micro` | `13310` | 0.136 | 0.209 | 0.150 | 0.141 | 0.142 | **0.141** | 0.077 (`0.075`) | `1.83x` | 0.137 | 0.226 |
| `awfy-cd` | `awfy-macro` | `42` | 0.357 | 0.337 | 0.506 | 0.290 | 0.333 | **0.290** | 0.107 (`0.105`) | `2.72x` | 0.285 | 3.581 |
| `awfy-deltablue` | `awfy-macro` | `227449` | 0.220 | 0.201 | 0.254 | 0.199 | 0.179 | **0.179** | 0.067 (`0.074`) | `2.66x` | 0.198 | 0.600 |
| `awfy-havlak` | `awfy-macro` | `16055213` | 151.650 | 196.100 | 148.270 | 176.457 | 175.369 | **148.270** | 70.599 (`78.810`) | `2.10x` | 165.514 | 117.900 |
| `awfy-json` | `awfy-macro` | `2022701561` | 0.537 | 0.519 | 0.557 | 0.427 | 0.432 | **0.427** | 0.225 (`0.239`) | `1.90x` | 0.454 | 0.622 |
| `awfy-list` | `awfy-micro` | `100` | 0.299 | 0.306 | 0.302 | 0.276 | 0.272 | **0.272** | 0.166 (`0.188`) | `1.64x` | 0.308 | 0.311 |
| `awfy-mandelbrot` | `awfy-micro` | `191` | 35.939 | 44.153 | 38.703 | 38.784 | 32.763 | **32.763** | 37.443 (`40.860`) | **`0.88x`** | 35.753 | 40.030 |
| `awfy-nbody` | `awfy-micro` | `-169085989` | 14.180 | 79.640 | 19.224 | 24.731 | 12.350 | **12.350** | 10.720 (`11.850`) | `1.15x` | 13.652 | 143.500 |
| `awfy-permute` | `awfy-micro` | `86600` | 0.246 | 0.247 | 0.238 | 0.218 | 0.218 | **0.218** | 0.172 (`0.190`) | `1.26x` | 0.241 | 0.373 |
| `awfy-queens` | `awfy-micro` | `10` | 0.154 | 0.385 | 0.144 | 0.136 | 0.134 | **0.134** | 0.084 (`0.098`) | `1.59x` | 0.156 | 0.317 |
| `awfy-richards` | `awfy-macro` | `729923` | 0.920 | 0.929 | 0.868 | 0.822 | 0.909 | **0.822** | 0.322 (`0.373`) | `2.55x` | 0.952 | 1.026 |
| `awfy-sieve` | `awfy-micro` | `6690` | 0.098 | 0.401 | 0.091 | 0.088 | 0.086 | **0.086** | 0.081 (`0.093`) | `1.06x` | 0.099 | 0.391 |
| `awfy-storage` | `awfy-micro` | `5461` | 0.535 | 0.487 | 0.590 | 0.437 | 0.435 | **0.435** | 0.257 (`0.284`) | `1.70x` | 0.481 | 0.344 |
| `awfy-towers` | `awfy-micro` | `81910` | 0.561 | 0.567 | 0.648 | 0.514 | 0.517 | **0.514** | 0.252 (`0.281`) | `2.04x` | 0.573 | 0.568 |
| `clbg-binary-trees` | `clbg` | `4398` | 0.095 | 0.075 | 0.218 | 0.066 | 0.076 | **0.066** | 0.085 (`0.084`) | **`0.77x`** | 0.065 | 0.049 |
| `clbg-fannkuch-redux` | `clbg` | `8629030` | 23.625 | 35.480 | 21.700 | 21.447 | 21.141 | **21.141** | 19.116 (`20.950`) | `1.11x` | 23.169 | 22.690 |
| `clbg-spectral-norm` | `clbg` | `127422287` | 1.176 | 1.200 | 1.184 | 1.139 | 1.058 | **1.058** | 1.010 (`1.096`) | `1.05x` | 1.148 | 1.202 |
| `game-aabb-raycast` | `game` | `-2001084677` | 0.666 | 0.760 | 0.631 | 0.594 | 0.854 | **0.594** | 1.013 (`1.157`) | **`0.59x`** | 0.678 | 2.658 |
| `game-ecs-boids` | `game` | `-1705226659` | 1.132 | 0.735 | 0.736 | 0.924 | 0.597 | **0.597** | 0.533 (`0.621`) | `1.12x` | 0.696 | 2.425 |
| `game-grid-astar` | `game` | `1952325420` | 6.909 | 40.400 | 6.340 | 6.089 | 6.071 | **6.071** | 4.919 (`5.399`) | `1.23x` | 6.663 | 7.062 |
| `game-host-c-abi` | `game` | `-357437796` | 0.086 | 0.141 | 0.162 | 0.079 | 0.077 | **0.077** | 0.092 (`0.100`) | **`0.84x`** | 0.084 | 0.100 |
| `game-packet-codec` | `game` | `1033396843` | 0.323 | 3.510 | 0.290 | 0.288 | 0.275 | **0.275** | 0.265 (`0.286`) | `1.04x` | 0.297 | 0.594 |
| **GeoMean (Game 5)** | **Game (5)** | **5/5 OK** | **0.680** | **1.970** | **0.674** | **0.597** | **0.580** | **0.539** | **0.579** (`0.644`) | **`0.93x`** | **0.599** | **1.220** |
| **GeoMean (CLBG 3)** | **CLBG (3)** | **3/3 OK** | **1.383** | **1.509** | **1.775** | **1.170** | **1.192** | **1.136** | **1.180** (`1.245`) | **`0.96x`** | **1.199** | **1.101** |
| **GeoMean (AWFY Micro 9)** | **Micro (9)** | **9/9 OK** | **0.658** | **1.045** | **0.700** | **0.654** | **0.591** | **0.590** | **0.418** (`0.461`) | **`1.41x`** | **0.650** | **1.155** |
| **GeoMean (AWFY Macro 5)** | **Macro (5)** | **5/5 OK** | **1.426** | **1.454** | **1.563** | **1.288** | **1.326** | **1.221** | **0.517** (`0.559`) | **`2.36x`** | **1.320** | **2.765** |
| **GeoMean (All 22)** | **All (22)** | **22/22 OK** | **0.875** | **1.353** | **0.945** | **0.809** | **0.779** | **0.746** | **0.544** (`0.595`) | **`1.37x`** | **0.815** | **1.417** |

## Round 16+ (Wave 7 `f7b6b03e` + Review & Fix `87cf7501`): 17-Target Cross-Language Matrix (`AMD EPYC 9754`, Windows x64 Tier-6, CPU-0 Pinned)

- **Baseline / Review Range**: `f864b3fdd2579b908a31e6238bfc18129a369c8e...87cf7501c2552ce3fb78a14a1f21124c88b92b4b` (Wave 7 `f7b6b03eb7bd71d1c9c5ff1fd038520b1039663f`, hotfix `bcfa66de`, review & fix remediation `87cf7501` on `dev`).
- **Environment & Protocol**: `AMD EPYC 9754 128-Core Processor` (Windows `10.0.26100`, `win32 x64`, `sse4_2 / avx / avx2 / fma / bmi2 / avx512f / popcnt`), all **17/17 targets live**, exclusive CPU-0 pinned via `.swarm/cpu0-lock-run.mjs` (`ProcessorAffinity=1`, `PriorityClass=High`, `repeats=3, warmup=2, iters=9, min-ms=120, max-sample-ms=2500`). Toolchains: `tsfgc 1.0.0 windows-x86_64-msvc`, `QuickJS`, `Node.js v24.18.0` (`--jitless` & V8 JIT), `tsc 5.9.2 + Node.js v24.18.0`, `Bun 1.5.0` (JSC JIT), `LuaJIT 2.1.1795877850` (`-joff` & Trace-JIT), `clang++ 22.1.6` (`-O2 -march=x86-64-v2 -fno-fast-math` & `-O3 -march=native`). Byte-identical `.cpp` and `.lua` sources across `tests/bench/suites/` and `tests/bench/suites-tsfg/` (`0` diffs). All **22/22** canonical checksums match across all **16 strict targets** (`game-host-c-abi` has no `.lua` source, so LuaJIT covers 21/22 benchmarks).

### Headline & Cross-Engine Highlights

- **`tsfg-aot` (Strict-Checksum Primary, `awfy-mandelbrot` Strict `avx2` `chk=191`)**:
  - **vs `clang++ 22.1.6 -O2` (`v2`)**: **`0.741 ms / 0.889 ms = 0.833x`** (**`16.7%` faster**; `14.2x` faster than Win64 pre-Wave-1a baseline `10.502 ms`). `tsfg-aot-avx2` alone (zero `@fast_math`): **`0.764 ms / 0.889 ms = 0.859x`**.
  - **vs `clang++ 22.1.6 -O3 -march=native`**: **`0.741 ms / 0.908 ms = 0.816x`** (**`18.4%` faster**; `avx2` alone **`0.841x`**).
  - **vs `All-Best` (incl. opt-in `@fast_math` on `mandelbrot` `38.80 ms*`, `chk=-1`)**: `0.737 ms / 0.889 ms = 0.828x`.
  - **vs Mainstream JITs**: **`4.09x` faster than `LuaJIT 2.1` Trace-JIT** (`0.816` vs `3.34 ms`, `0.244x`, wins **`21/21`**), **`2.68x` faster than `Node.js V8` JIT** (`0.741` vs `1.99 ms`, `0.373x`, wins/ties **`21/22`**, strict wins `20/22`), **`2.65x` faster than `tsc 5.9.2 + V8` JIT** (`0.741` vs `1.97 ms`, `0.377x`, wins/ties **`21/22`**), and **`4.39x` faster than `Bun 1.5.0 JSC` JIT** (`0.741` vs `3.25 ms`, `0.228x`, wins/ties **`21/22`**, strict wins `20/22`).
  - **Long-tail & C++ Parity**: **`10/22` wins/ties `<= 1.01x`** (`9/22` strict `<`), **`0/22 > 1.35x`** (worst 5: `awfy-list=1.309x`, `awfy-havlak=1.303x`, `awfy-richards=1.289x`, `awfy-queens=1.231x`, `awfy-deltablue=1.215x`).
- **`tsfg-vm` (Pure-Zig Interpreter, Zero JIT)**:
  - **Internal Efficiency**: `Unfused -> Norm`: **`4.25x`** (`Unfused -> Fast`: **`4.25x`**); Fuel overhead `(norm - nofuel) / norm = -0.46%` (within measurement noise); `Safe -> Fast = 0.16%`; `Norm -> PGO = 0.995x`; GeoMean throughput **`223.6 Mops/s`**, peak **`583.3 Mops/s`** (`awfy-sieve`).
  - **vs Pure Interpreters**: **`2.27x` faster than `QuickJS`** (`27.21` / `27.25` vs `61.79 ms`, wins **`21/22`**); **`1.14x` faster than `V8 --jitless`** (`27.21` vs `31.12 ms`, wins **`12/22`**; Game suite **`30.53` vs `80.47 ms` = `2.64x` faster**); vs **`LuaJIT -joff`** (21): `29.70` vs `18.24 ms` (`1.63x` overall; Game suite **`30.53` vs `70.97 ms` = `2.32x` faster**, wins **`3/21`** + ties `awfy-queens 1.00x`).

### XVI-A. Category GeoMeans Across All 17 Runtime Targets (ms, Lower Is Faster)

| Category | `VM Unf` | `VM Norm` | `VM PGO` | `VM NoFuel` | `VM Fast` | `QuickJS` | `V8 --jitless` | `LuaJIT -joff` | `Orig AVX2` | `AOT v2` | `AOT AVX2` | `AOT @fm` | `Strict Best` | `All Best` | `LuaJIT JIT` | `V8 JIT` | `tsc + V8` | `Bun JSC` | `C++ O2` | `C++ O3` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Game (5)** | 147.0 | 30.46 | 30.75 | 31.04 | **30.53** | 133.8 | 80.47 | 70.97 (4) | 2.54 | 0.928 | 0.723 | 0.754 | **0.690** | **0.690** | 4.15 (4) | 1.60 | 1.60 | 3.06 | 0.752 | 0.724 |
| **CLBG (3)** | 156.5 | 36.37 | 34.32 | 36.41 | **36.38** | 65.11 | 35.83 | 13.89 | 1.50 | 2.73 | 1.14 | 1.34 | **1.14** | **1.14** | 3.17 | 3.06 | 3.06 | 3.23 | 2.03 | 2.01 |
| **AWFY Micro (9)** | 112.8 | 23.22 | 23.36 | 23.24 | **23.16** | 45.12 | 23.34 | 12.46 | 1.08 | 0.937 | 0.486 | 0.539 | **0.465** | **0.458** | 2.64 | 1.73 | 1.73 | 3.35 | 0.612 | 0.657 |
| **AWFY Macro (5)** | 79.74 | 27.35 | 28.41 | 27.32 | **27.22** | 48.68 | 18.55 | 14.37 | 1.83 | 2.73 | 1.43 | 1.75 | **1.42** | **1.42** | 4.43 | 2.45 | 2.34 | 3.29 | 1.25 | 1.26 |
| **Overall (22)** | **115.8** | **27.25** | **27.40** | **27.38** | **27.21** | **61.79** | **31.12** | **18.24** (21) | **1.55** | **1.38** | **0.764** | **0.860** | **0.741** | **0.737** | **3.34** (21) | **1.99** | **1.97** | **3.25** | **0.889** | **0.908** |
| **LuaJIT-Subset (21)** | 125.3 | 29.72 | 29.91 | 29.89 | **29.70** | 66.05 | 33.11 | **18.24** | 1.70 | 1.48 | 0.842 | 0.954 | **0.816** | **0.811** | **3.34** | 2.20 | 2.18 | 3.35 | 0.982 | 1.00 |

### XVI-B. All 22 Workloads × `tsfg-vm` & Pure Interpreter Matrix (ms)

| Benchmark | Inner | Checksum | `VM Unf` | `VM Norm` (`Mops/s`) | `VM PGO` | `VM NoFuel` | `VM Fast` | `QuickJS` | `V8 --jitless` | `LuaJIT -joff` | `Fast / QJS` | `Fast / V8jl` | `Fast / LuaOff` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | 10 | `13310` | 29.02 | 6.09 (`277.0`) | 6.10 | 6.08 | **6.06** | 15.08 | 8.23 | 4.86 | `0.40x` | `0.74x` | `1.25x` |
| `awfy-cd` | 2 | `42` | 23.69 | 8.38 (`124.0`) | 9.05 | 8.44 | **8.32** | 15.06 | 5.11 | 3.45 | `0.55x` | `1.63x` | `2.41x` |
| `awfy-deltablue` | 100 | `227449` | 12.80 | 4.09 (`138.8`) | 4.62 | 4.06 | **4.07** | 6.51 | 2.82 | 1.92 | `0.63x` | `1.44x` | `2.12x` |
| `awfy-havlak` | 1 | `16055213` | 2535.1 | 1001.8 (`111.6`) | 1012.6 | 1001.4 | **1000.3** | 3510.3 | 929.8 | 687.2 | `0.28x` | `1.08x` | `1.46x` |
| `awfy-json` | 1 | `2022701561` | 24.20 | 7.86 (`147.0`) | 7.75 | 7.91 | **7.88** | 13.86 | 6.22 | 5.50 | `0.57x` | `1.27x` | `1.43x` |
| `awfy-list` | 10 | `100` | 42.51 | 10.15 (`246.3`) | 10.28 | 10.09 | **10.12** | 11.74 | 4.91 | 3.39 | `0.86x` | `2.06x` | `2.99x` |
| `awfy-mandelbrot` | 500 | `191` | 2992.2 | 529.0 (`389.3`) | 559.5 | 527.5 | **521.1** | 1000.8 | 719.0 | 235.9 | `0.52x` | `0.72x` | `2.21x` |
| `awfy-nbody` | 250000 | `-169085989` | 3685.5 | 709.2 (`261.6`) | 683.7 | 707.7 | **707.9** | 1692.2 | 1376.9 | 492.7 | `0.42x` | `0.51x` | `1.44x` |
| `awfy-permute` | 10 | `86600` | 72.53 | 21.20 (`140.1`) | 21.45 | 21.38 | **21.17** | 25.17 | 14.82 | 8.08 | `0.84x` | `1.43x` | `2.62x` |
| `awfy-queens` | 10 | `10` | 50.09 | 6.52 (`415.0`) | 6.58 | 6.54 | **6.51** | 17.55 | 9.48 | 6.54 | `0.37x` | `0.69x` | `1.00x` |
| `awfy-richards` | 1 | `729923` | 173.2 | 56.69 (`141.3`) | 56.37 | 56.07 | **55.89** | 57.34 | 26.35 | 24.46 | `0.97x` | `2.12x` | `2.29x` |
| `awfy-sieve` | 10 | `6690` | 45.54 | 4.79 (`583.3`) | 4.80 | 4.82 | **4.79** | 13.09 | 6.98 | 1.98 | `0.37x` | `0.69x` | `2.42x` |
| `awfy-storage` | 1 | `5461` | 9.40 | 2.94 (`152.0`) | 2.95 | 2.96 | **2.96** | 12.00 | 2.43 | 2.26 | `0.25x` | `1.22x` | `1.31x` |
| `awfy-towers` | 10 | `81910` | 139.2 | 43.35 (`155.9`) | 43.42 | 43.26 | **43.37** | 37.31 | 21.56 | 16.03 | `1.16x` | `2.01x` | `2.71x` |
| `clbg-binary-trees` | 6 | `4398` | 3.77 | 1.66 (`79.6`) | 1.65 | 1.67 | **1.67** | 2.75 | 0.776 | 0.377 | `0.61x` | `2.15x` | `4.42x` |
| `clbg-fannkuch-redux` | 9 | `8629030` | 2654.1 | 396.6 (`408.8`) | 400.1 | 397.4 | **398.0** | 771.1 | 577.3 | 205.3 | `0.52x` | `0.69x` | `1.94x` |
| `clbg-spectral-norm` | 150 | `127422287` | 383.7 | 72.88 (`347.1`) | 61.16 | 72.66 | **72.52** | 130.1 | 102.8 | 34.61 | `0.56x` | `0.71x` | `2.10x` |
| `game-aabb-raycast` | 4 | `-2001084677` | 445.4 | 96.27 (`299.6`) | 97.37 | 99.06 | **97.27** | 294.8 | 167.7 | 19.83 | `0.33x` | `0.58x` | `4.91x` |
| `game-ecs-boids` | 5 | `-1705226659` | 205.8 | 48.96 (`229.3`) | 50.78 | 50.40 | **49.82** | 271.5 | 170.8 | 304.5 | `0.18x` | `0.29x` | `0.16x` |
| `game-grid-astar` | 16 | `1952325420` | 568.7 | 118.0 (`289.2`) | 119.7 | 125.7 | **118.3** | 402.2 | 253.7 | 65.55 | `0.29x` | `0.47x` | `1.81x` |
| `game-host-c-abi` | 1 | `-357437796` | 22.07 | 4.41 (`298.2`) | 4.36 | 4.32 | **4.31** | 15.20 | 8.46 | — | `0.28x` | `0.51x` | `—` |
| `game-packet-codec` | 100 | `1033396843` | 59.71 | 10.69 (`328.5`) | 10.66 | 10.63 | **10.72** | 87.65 | 54.84 | 64.12 | `0.12x` | `0.20x` | `0.17x` |
| **GeoMean (All 22)** | — | **22/22 OK** | **115.8** | **27.25 (`223.6`)** | **27.40** | **27.38** | **27.21** | **61.79** | **31.12** | **18.24** (21) | **`0.44x`** | **`0.87x`** | **`1.63x`** (21) |

### XVI-C. All 22 Workloads × `tsfg-aot`, Mainstream JITs & C++20 `-O2`/`-O3` Matrix (ms)

| Benchmark | Orig AVX2 | `v2` | `AVX2` | `@fm` | Strict Best | `LuaJIT JIT` | `V8 JIT` | `tsc + V8` | `Bun JSC` | `C++ O2` | `C++ O3` | `Best / LuaJIT` | `Best / V8` | `Best / C++ O2` | Checksum | Fuel | `gcDelta` | `--gc-stress` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `awfy-bounce` | 0.366 | 0.067 | 0.047 | 0.048 | **0.047** (`avx2`) | 0.706 | 0.367 | 0.364 | 0.812 | 0.124 | 0.216 | `0.07x` | `0.13x` | `0.381x` | `13310` | `52042` | `0` | PASS |
| `awfy-cd` | 0.425 | 0.863 | 0.233 | 0.385 | **0.233** (`avx2`) | 1.66 | 0.562 | 0.554 | 0.599 | 0.270 | 0.273 | `0.14x` | `0.41x` | `0.860x` | `42` | `53632` | `0` | PASS |
| `awfy-deltablue` | 0.217 | 0.401 | 0.214 | 0.216 | **0.214** (`avx2`) | 0.509 | 0.512 | 0.400 | 1.17 | 0.176 | 0.179 | `0.42x` | `0.42x` | `1.215x` | `227449` | `52538` | `329` | PASS |
| `awfy-havlak` | 399.4 | 291.3 | 279.0 | 277.4 | **277.4** (`fm`) | 337.7 | 123.9 | 125.1 | 224.9 | 213.0 | 214.1 | `0.82x` | `2.24x` | `1.303x` | `16055213` | `8695350` | `788016` | PASS |
| `awfy-json` | 0.906 | 0.900 | 0.710 | 0.700 | **0.700** (`fm`) | 0.945 | 1.92 | 1.95 | 0.770 | 0.651 | 0.649 | `0.74x` | `0.37x` | `1.075x` | `2022701561` | `83410` | `3450` | PASS |
| `awfy-list` | 0.291 | 0.465 | 0.288 | 0.286 | **0.286** (`fm`) | 1.02 | 0.468 | 0.473 | 0.935 | 0.219 | 0.218 | `0.28x` | `0.61x` | `1.309x` | `100` | `265542` | `0` | PASS |
| `awfy-mandelbrot` | 45.94 | 44.51 | 44.35 | 38.80* | **44.35** (`avx2`) | 49.17 | 44.21 | 44.32 | 44.07 | 44.34 | 43.69 | `0.90x` | `1.00x` | `1.000x` | `191` | `8696050` | `0` | PASS |
| `awfy-nbody` | 135.5 | 28.74 | 28.11 | 19.16 | **19.16** (`fm`) | 53.35 | 217.5 | 216.3 | 34.98 | 16.24 | 16.78 | `0.36x` | `0.09x` | `1.180x` | `-169085989` | `7000030` | `0` | PASS |
| `awfy-permute` | 0.256 | 0.361 | 0.254 | 0.255 | **0.254** (`avx2`) | 1.45 | 0.772 | 0.769 | 2.90 | 0.218 | 0.219 | `0.18x` | `0.33x` | `1.164x` | `86600` | `273993` | `11` | PASS |
| `awfy-queens` | 0.681 | 0.263 | 0.159 | 0.161 | **0.159** (`avx2`) | 1.47 | 0.537 | 0.549 | 1.98 | 0.129 | 0.128 | `0.11x` | `0.30x` | `1.231x` | `10` | `112222` | `0` | PASS |
| `awfy-richards` | 0.609 | 1.67 | 0.607 | 1.02 | **0.607** (`avx2`) | 6.33 | 1.29 | 1.30 | 3.17 | 0.470 | 0.472 | `0.10x` | `0.47x` | `1.289x` | `729923` | `598365` | `0` | PASS |
| `awfy-sieve` | 0.661 | 0.086 | 0.085 | 0.084 | **0.084** (`fm`) | 0.445 | 0.654 | 0.649 | 2.66 | 0.079 | 0.088 | `0.19x` | `0.13x` | `1.070x` | `6690` | `217412` | `0` | PASS |
| `awfy-storage` | 0.208 | 1.27 | 0.210 | 0.866 | **0.210** (`avx2`) | 1.54 | 0.273 | 0.270 | 1.45 | 1.04 | 1.01 | `0.14x` | `0.77x` | `0.202x` | `5461` | `48365` | `2` | PASS |
| `awfy-towers` | 0.123 | 1.35 | 0.123 | 0.126 | **0.123** (`avx2`) | 2.22 | 1.14 | 1.13 | 2.05 | 0.268 | 0.267 | `0.06x` | `0.11x` | `0.462x` | `81910` | `328103` | `0` | PASS |
| `clbg-binary-trees` | 0.042 | 0.431 | 0.041 | 0.066 | **0.041** (`avx2`) | 0.278 | 0.084 | 0.085 | 0.371 | 0.260 | 0.258 | `0.15x` | `0.49x` | `0.159x` | `4398` | `13280` | `0` | PASS |
| `clbg-fannkuch-redux` | 59.53 | 26.21 | 26.36 | 26.26 | **26.21** (`v2`) | 49.16 | 29.76 | 29.71 | 30.40 | 23.87 | 23.29 | `0.53x` | `0.88x` | `1.098x` | `8629030` | `15571173` | `0` | PASS |
| `clbg-spectral-norm` | 1.37 | 1.80 | 1.35 | 1.38 | **1.35** (`avx2`) | 2.33 | 11.45 | 11.31 | 2.98 | 1.36 | 1.36 | `0.58x` | `0.12x` | `0.998x` | `127422287` | `1812414` | `0` | PASS |
| `game-aabb-raycast` | 0.888 | 0.823 | 0.788 | 1.21 | **0.788** (`avx2`) | 4.77 | 3.13 | 3.15 | 3.74 | 1.47 | 1.30 | `0.17x` | `0.25x` | `0.535x` | `-2001084677` | `331359` | `0` | PASS |
| `game-ecs-boids` | 1.10 | 0.916 | 0.933 | 0.764 | **0.764** (`fm`) | 2.20 | 2.16 | 2.14 | 2.88 | 0.788 | 0.818 | `0.35x` | `0.35x` | `0.970x` | `-1705226659` | `162862` | `0` | PASS |
| `game-grid-astar` | 80.96 | 7.25 | 7.34 | 7.32 | **7.25** (`v2`) | 16.18 | 9.51 | 9.50 | 9.75 | 6.07 | 5.67 | `0.45x` | `0.76x` | `1.195x` | `1952325420` | `1285768` | `0` | PASS |
| `game-host-c-abi` | 0.199 | 0.337 | 0.097 | 0.097 | **0.097** (`avx2`) | — | 0.227 | 0.225 | 1.76 | 0.110 | 0.109 | `—` | `0.43x` | `0.884x` | `-357437796` | `116906` | `0` | PASS |
| `game-packet-codec` | 6.77 | 0.372 | 0.377 | 0.369 | **0.369** (`fm`) | 1.75 | 0.718 | 0.726 | 1.45 | 0.311 | 0.301 | `0.21x` | `0.51x` | `1.187x` | `1033396843` | `218203` | `0` | PASS |
| **GeoMean (All 22)** | **1.55** | **1.38** | **0.764** | **0.860** | **0.741** | **3.34** (21) | **1.99** | **1.97** | **3.25** | **0.889** | **0.908** | **`0.24x`** (21) | **`0.37x`** | **`0.833x`** | **22/22 OK** | — | — | **24/24** |

`*` `awfy-mandelbrot` `tsfg-aot-avx2-fastmath` (`38.80 ms`, opt-in only) reports `checksum: -1` (pre-existing since baseline `f864b3fd` / `bcfa66de`); strict `v2` (`44.51 ms`), `avx2` (`44.35 ms`, `1.000x` vs C++ `44.34 ms`), and `cpp-o2-v2` all match `checksum: 191`, and the headline `0.741 ms / 0.889 ms = 0.833x` uses strict `avx2` (`chk=191`). Including opt-in `@fast_math` on `mandelbrot` yields `0.737 ms / 0.889 ms = 0.828x`.

**TypedArray JS Variant Note (`game-ecs-boids-typed`, `chk=-1705226659`, `gc=0`)**: `quickjs = 140.3 ms`, `v8-jitless = 94.64 ms`, `v8-jit = 2.07 ms`, `jsc-jit = 3.27 ms` (`tsfg-aot` `game-ecs-boids`: `0.764 ms` `@fast_math` / `0.916 ms` strict `v2`).

### XVI-D. 3D `Vec3f` + `Quatf` + `Mat4f` Joint Hierarchy TRS Skinning (`vec3d-trs-skinning`, 65,536 Transforms, `gc=0`)

| Target / Variant | Float Mode | Checksum | `fuelConsumed` | Median (ms) |
| :--- | :--- | :---: | :---: | ---: |
| `tsfg-aot-avx2-fastmath` (`@fast_math`) | Native `<4 x float>` AVX2 + FMA | `-73418614` | `65730` | **1.85** |
| `tsfg-aot-avx2` (default strict R01) | Native `<4 x float>` AVX2 + 0-ULP | `1023377803` | `65730` | **2.00** |
| `tsfg-aot-v2` (default strict R01) | Native `<4 x float>` SSE2 + 0-ULP | `1023377803` | `65730` | **2.01** |
| `tsfg-vm-unfused` | Pure-Zig bytecode interpreter | `1023377803` | `65730` | 107.3 |
| `tsfg-vm-pgo` | Macro-inlined PGO interpreter | `1023377803` | `65730` | 133.7 |
| `tsfg-vm-norm` | Default deterministic interpreter | `1023377803` | `65730` | 134.5 |
| `tsfg-vm-fast` | `ReleaseFast --no-fuel` | `1023377803` | `0` | 134.9 |
| `tsfg-vm-nofuel` | `ReleaseSafe --no-fuel` | `1023377803` | `0` | 154.4 |

Historical `clang++ 22.1.6` reference on the same `AMD EPYC 9754` Win64 machine (Round 11): `-O2 0.667 ms`, `-O3 0.494 ms` (`tests/bench/native-extra/vec3d_trs_ref.cpp` calls POSIX `clock_gettime(CLOCK_MONOTONIC, ...)` directly and is skipped in the Win64 `run-cross-bench.mjs` run; Linux x64 Table IV reference: `-O2 0.643 ms`, `-O3 0.490 ms`).

### Wave-by-Wave Progression (Overall 22-Workload Best / Live C++ O2)

`11.49x` (`bcfa66de`, `10.502 ms`) -> `1.47x` (`c10f96b6`, `1.295 ms`) -> `1.43x` (`c536b1d5`, `1.291 ms`) -> `1.42x` (`3345e7d3`, `1.268 ms`) -> `1.268x` (`2a05680e`, `1.157 ms`) -> `1.222x` (`08d67fc8`, `1.088 ms`) -> `1.081x` (`a85c7825`, `0.963 ms`) -> `1.082x` (`0cbe586c`, `0.962 ms`) -> `0.954x` (`0e0d5b5d`, `0.845 ms`) -> `0.840x` (`25cec73e`, `0.746 ms`) -> `0.825x` strict-chk (`f7b6b03e`, `0.731 ms`; `0.820x` incl. fm) -> **`0.833x` strict-chk** (`87cf7501`, **`0.741 ms`**, `avx2` alone **`0.859x`**, `0/22 > 1.35x`).

### XVI-E. Architecture Summary & Redlines 1–5 Gate Verification

- **Track A (`region-perceus`)**: `RegionArena` bump allocator appended at `FastAotHeader` `+256/+264/+272` (`region_cur_ptr`, `region_end_ptr: ?[*]u8`, `region_mark_ptr`; `rsv2..4` untouched), `ext_c8_ids`, Perceus in-place reuse, closed-world value-box inlining, `80B` `RBNode` + boxed-value region arrays (`tsfg_rt_region_alloc_array`), `fn_45.len` length-only cloning, monotonic `RegionChunk.detached_limit` (`% 8 in {1, 7}`) rewind sentinel, cycle-safe interprocedural `fnMayReturnManagedPtrImpl` + `resolveConstOffsetBase`, and Tier-2 non-factory scratch containers (`awfy-cd` `gcDelta = 0`, `0.233 ms / 0.860x`; `clbg-binary-trees` `0.041 ms / 0.159x`; `awfy-list` `0.286 ms / 1.309x`).
- **Track B (`cha-tbaa`)**: Closed-world CHA PIC, post-SROA module inliner, mono TBAA, dead packed value-tag elimination + `retOnlyAggs` leaf `statusMask` pushing, const PHI/Select SCC folding, `"tsfg_cls_dom"` non-aliasing root-class scopes + alloc-free loop field promotion, pure self-TRE + `hasEntryFuelSite`, and `cloneFuelFreeFastLoopInFn` (`awfy-richards 0.607 ms / 1.289x`).
- **Track C (`containers-json`)**: Single-pass tombstone-free SwissTable probing with multi-probe loops, `ext_c8_ids` wiring, SIMD/SWAR strings, `.rodata` ASCII/empty singletons, growable-guarded packed-array header hoisting, inline write-barrier `(flags & 0x09) != 0x01` + `PreserveMost` `__tsfg_wb_child_is_old`, `allocSet`/`allocPackedArray` nursery alignment + bounded `NoInline` wrapper fallback (`awfy-havlak 277.4 ms / 1.303x`), and `mark == 0` entry specialization (`.mark_slow`).
- **Track D (`win64-tier6`)**: Win64 Tier-6 unlock (`fp-contract=off`, `.windows` `FastAotHeader` comptime assertions, `X86_64_SysV` + `NoRedZone` + `NoUnwind`), Step 0B fuel fusion, tri-pile BCE, `IntCondAddRed` 8-wide AVX2 (`awfy-bounce 0.047 ms / 0.381x`), `hdrCostPhi` + `fuelBB = S` (`clbg-spectral-norm 1.35 ms / 0.998x`), `.hanoi_fast` (`awfy-towers 0.123 ms / 0.462x`), `.rf_nb` (`awfy-queens 0.159 ms / 1.231x`), outer-loop Sieve hoist (`awfy-sieve 0.084 ms / 1.070x`), small constant fuel-loop unroller, and cold `tsfg_rt_record_aot_frame` pad splitting.
- **Zig unit tests**: **`1,217 / 1,217`** (`0` leaks), covering `TRAP_OOM = 12` and 500-round Moving-GC / `gc_stress_mode` paths.
- **4-profile parity (`dev-hotreload`, `release-patchable`, `release`, `release-lto`)**: **`22/22 PASS`**, exact 3-release `fuelConsumed`, single-step `r01-t-fuel` (`exactFuel` ok, `exactFuel - 1` traps), **`0` FMA**, **`0` `CompactObj8` `0x98`**.
- **Explicit `--gc-stress`**: **`24/24 PASS`** bit-exact (`i32` + `fuelConsumed`) across all 22 `release-lto` executables plus `awfy-cd(10)` (`gcDelta=6 -> 4,726`, `i32=390`, `fuel=602350`) and `awfy-deltablue(500)` (`gcDelta=1,529 -> 4,555`, `i32=1624849`, `fuel=257338`).
- **Contract & regression gates**: **`22/22` `Idio <= Orig (+10%)` PASS (`tsfg-aot-v2` + `tsfg-aot-avx2`)**, **`20/20` `--assert-opt-goals` PASS (`aotTotal: 0`, `vmTotal: 45`)**, **`38/38` E2E test files PASS** (5 affected suites re-verified **`19/19 PASS`** post-fix), Redline 1 (zero governed diffs / zero unregistered sources), Redline 2 (zero `LLVMipo`), Redline 3 (Round 11 section byte-exact `9,798 B`, SHA-256 `10559884f5eb31ea70e3b62ca59a125cde7765e3019953b4aabf4b5d946a795e`), and Redline 4 (`FastAotHeader` `+232/+240/+248` reserved, `totalFields: 35`).

---

## Wave V4 Refresh & Review-Fix Closure: Pure `tsfg-vm`, Opt-In Tier-0.5 `W^X` `--stencil` & Full 17-Target Ecosystem (`AMD EPYC 9754`, Windows x64, CPU-0 Pinned)

- **Commits**: Initial Wave V4 `7fed6ca8` (`swarm/vm-stencil`, paired with Wave V3.5B `75190246`); **Review-Fix Closure** `bf18737d` (`swarm/fix-bc`) + `53ff26f9` (`swarm/fix-vm`) merged onto `dev` (`76faa4cc`; redline anchor `f864b3fd`).
- **Methodology**: Locked single-core CPU-0 (`--pin-cpu 0`), `3` repeats, `2` warmup + `7` measured runs (`suites-tsfg` 22 canonical workloads + `vec3d-trs-skinning`; cross-ecosystem `quickjs`/`v8-jitless`/`v8-jit`/`ts-v8-jit`/`jsc-jit` and `tsfg-aot-*` columns below preserve the Wave V4 17-target sweep on the same host). Pure G1 interpreters (`tsfg-vm-norm`, `tsfg-vm-nofuel`, `tsfg-vm-fast`, `0` executable memory allocations) are strictly separated from opt-in Tier-0.5 `W^X` Stencil (`--stencil` / `TSFG_VM_STENCIL=1`, a **direct runtime x86-64 SSE2 `W^X` stencil emitter `StencilCodeBuf`**, NOT `callconv(.naked)` `memcpy` templates; 2-phase Win64 `VirtualProtect` `PAGE_READWRITE -> PAGE_EXECUTE_READ` + `FlushInstructionCache` / POSIX `std.c.mprotect` & `std.os.linux.mprotect`, zero `RWX`).
- **Post-Review-Fix Headline Results (`fix-bench-report.json`, with Full Safety Hardening)**:
  - **Pure G1 Interpreter (`tsfg-vm-fast`, zero `PROT_EXEC`)**: **`GM22 = 19.188 ms` / `GM21 = 20.802 ms`** (`tsfg-vm-norm` `21.297 / 23.121 ms`, `tsfg-vm-nofuel` `21.273 / 23.108 ms`; Wave V4 pre-fix reference: `18.017 / 19.500 ms`). Carrying full Moving-GC non-pure ref-passthrough & active-frame safety (`execCallIntraScalarFast` ref scan + `(!can_overlap or fs.cur_pure)`), `CompactObj8` `shape` checks, fallback-ctor `computeCtorMustInit` intersection, cross-module `fs.compact_descs`, and tag-safe `OP_INT_WRAP` (`awfy-cd` improved vs Wave V4: `6.561 -> 5.480 ms` pure, `6.877 -> 5.774 ms` `--stencil`).
  - **Opt-In Tier-0.5 `W^X` Stencil (`tsfg-vm-fast --stencil`)**: **`GM22 = 16.772 ms` / `GM21 = 17.966 ms`**, continuing to **beat co-scheduled `luajit-interp` (`-joff`, `18.052 ms`)** (`tsfg-vm-norm --stencil` `17.857 / 19.170 ms`; Wave V4 pre-fix reference: `15.501 / 16.595 ms`). Fixes in `53ff26f9` add packed `(blk_start << 48) | (blk_cost << 32) | off_u32` `pc_offsets` exact `phys_ops` resume accounting, inline `GuardFnMode.vtable_type_id`, re-entrant `prev_stencil_fs`/`stencil_depth` Gates A/B/C OSR, removal of 22 non-inline bridge-only ops from `stencilOpcodeSupported`, and the `ucomisd %xmm0, %xmm0` (`66 0F 2E C0`) encoding fix for `.f64` `CompactObj8` field writes.
  - **Native AOT (`tsfg-aot-avx2` strict R01 `Idio`, Wave V4 sweep)**: **`GM22 = 0.748 ms`** vs live `clang++ 22.1.6 -O2` **`0.885 ms` (`0.844x`)** and `clang++ -O3 -march=native` **`0.906 ms` (`0.825x`)**; `Idio <= Orig (+10%)` PASS.
  - **Post-Review-Fix Gates & E2E**: G1 PASS (redlines `5/5`, policy OK, `0` governed diffs, `0` `LLVMipo`), G2 PASS (`runtime 1,397/1,397`, `tsfgc 51/51`, `0` leaks, POSIX `x86_64-linux-gnu` `ReleaseFast` ELF64 verified), G3 PASS (**`23/23`** `checksum` + exact `fuelConsumed` + exact `instructions` parity across `unfused`, `norm`, `nofuel`, `fast`, `norm --stencil`, `fast --stencil`, incl. `vec3d-trs-skinning` `1023377803` / `4,003,149` insts), G4 PASS (`7/7` exact `fuel - 1` `r01-t-fuel` + byte-offset `SourceSpan` across all 5 tiers), G5 PASS (`0` FMA in `tsfg_runtime.lib` and `tsfg-vm.exe` fast/safe), G6 PASS (`500` rounds × 4 benches + `2` rounds `awfy-havlak` in both pure and `--stencil`, `10/10`), G8 PASS (**`0/0/0/0` `opt-goals`** across all 22 benches + 20 AOT/VM obligation snapshots, L1i **`181` `DISPATCH_TABLE.run` handlers / `31,968 B` / `31.22 KiB <= 32,768 B`**, `800 B` headroom, `0` `callq`, `0` stack spills), `devtools` **`15/15`**, `sdk-acceptance` **`4/4`** (`108/108` cases, `391/391` probes, `67/67` deep areas, **`200/200` AOT-vs-VM diff parity: `MATCH 200 / DIFF 0 / AOT_ERR 0 / VM_ERR 0`**), `hot-reload` **`7/8`** (only pre-existing `regressions-a` `tsfg_rt_alloc_packed_array` link item).

### V4-A. Multi-Target Category GeoMeans (ms — Lower Is Faster)

| Target | GM22 | GM21 | `awfy-micro` (9) | `awfy-macro` (5) | `clbg` (3) | `game` (5 / 4 LJ) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `tsfg-vm-norm` (Review-Fix Pure G1, Fuel) | 21.297 | 23.121 | 17.227 | 24.603 | 26.750 | 23.553 |
| `tsfg-vm-nofuel` (Review-Fix Pure G1, `--no-fuel`) | 21.273 | 23.108 | 17.200 | 24.501 | 26.798 | 23.576 |
| `tsfg-vm-fast` (Review-Fix Pure G1, ReleaseFast) | 19.188 | 20.802 | 15.352 | 22.339 | 23.760 | 21.662 |
| `tsfg-vm-norm --stencil` (Review-Fix Opt-in `W^X` Tier-0.5, Fuel) | 17.857 | 19.170 | 12.656 | 25.551 | 16.159 | 24.626 |
| **`tsfg-vm-fast --stencil` (Review-Fix Opt-in `W^X` Tier-0.5)** | **16.772** | **17.966** | **12.108** | 23.168 | **15.410** | **22.967** |
| `luajit-interp` (`-joff`, Review-Fix co-run, `n=21`) | — | 18.052 | 12.237 | 14.650 | 13.669 | 69.230 |
| `tsfg-vm-fast` (Wave V4 pre-fix reference) | 18.017 | 19.500 | 14.287 | 21.096 | 23.128 | 20.109 |
| `tsfg-vm-fast --stencil` (Wave V4 pre-fix reference) | 15.501 | 16.595 | 11.242 | 21.772 | 14.038 | 20.884 |
| `luajit-interp` (`-joff`, Wave V4 reference, `n=21`) | — | 18.007 | 12.322 | 14.332 | 13.684 | 69.091 |
| `v8-jitless` (`Orig`, Wave V4 sweep) | 31.021 | 33.053 | 23.378 | 18.563 | 35.772 | 79.195 |
| `quickjs` (`Orig`, Wave V4 sweep) | 61.644 | 65.988 | 45.135 | 48.477 | 64.922 | 133.171 |
| `jsc-jit` (`Orig`, Wave V4 sweep) | 3.937 | 3.948 | 3.881 | 5.152 | 3.255 | 3.463 |
| `luajit-jit` (`n=21`, Wave V4 sweep) | — | 3.396 | 2.622 | 4.870 | 3.161 | 4.088 |
| `ts-v8-jit` (`Orig`, Wave V4 sweep) | 1.861 | 2.058 | 1.726 | 1.879 | 3.054 | 1.570 |
| `v8-jit` (`Orig`, Wave V4 sweep) | 1.823 | 2.015 | 1.717 | 1.749 | 3.006 | 1.569 |
| `tsfg-aot-avx2` (`Orig`, Wave V4 sweep) | 1.471 | 1.624 | 1.055 | 1.557 | 1.515 | 2.482 |
| `tsfg-aot-v2` (`Idio`, Wave V4 sweep) | 1.299 | 1.385 | 0.900 | 2.384 | 2.483 | 0.929 |
| `cpp-o3-native` (`clang++ -O3`, Wave V4 sweep) | 0.906 | 1.002 | 0.658 | 1.248 | 2.025 | 0.721 |
| `cpp-o2-v2` (`clang++ -O2`, Wave V4 sweep) | 0.885 | 0.978 | 0.604 | 1.254 | 2.041 | 0.753 |
| `tsfg-aot-avx2-fastmath` (`@fast_math`, Wave V4 sweep) | 0.842 | 0.933 | 0.522 | 1.618 | 1.420 | 0.756 |
| **`tsfg-aot-avx2` (`Idio`, strict R01, Wave V4 sweep)** | 0.748 | 0.824 | 0.482 | 1.295 | 1.177 | 0.723 |

### V4-B. All 22 Workloads × Review-Fix Pure `tsfg-vm`, Tier-0.5 `--stencil` & Pure Interpreters (ms)

| Benchmark | Checksum | `VM Norm` | `VM NoFuel` | `VM Fast` | `Norm --stencil` | `Fast --stencil` | `Pure / Stencil` | `LuaJIT -joff` | `StFast / LJ` | `V8 --jitless` (V4) | `QuickJS` (V4) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | `13310` | 3.565 | 3.562 | 3.344 | 1.877 | **1.847** | `1.811x` | 4.815 | `0.383x` | 8.248 | 15.066 |
| `awfy-cd` | `42` | 5.977 | 5.961 | 5.480 | 6.235 | **5.774** | `0.949x` | 3.475 | `1.662x` | 5.065 | 14.930 |
| `awfy-deltablue` | `227449` | 4.264 | 4.220 | 3.772 | 4.461 | **4.028** | `0.936x` | 2.001 | `2.013x` | 2.822 | 6.534 |
| `awfy-havlak` | `16055213` | 990.314 | 992.255 | 883.985 | 1032.646 | **878.102** | `1.007x` | 718.327 | `1.222x` | 940.734 | 3631.674 |
| `awfy-json` | `2022701561` | 7.732 | 7.655 | 7.180 | 7.921 | **7.524** | `0.954x` | 5.555 | `1.355x` | 6.213 | 14.048 |
| `awfy-list` | `100` | 7.987 | 7.992 | 7.027 | 7.081 | **6.785** | `1.036x` | 3.369 | `2.014x` | 4.940 | 11.789 |
| `awfy-mandelbrot` | `191` | 325.702 | 325.473 | 272.347 | 154.438 | **154.454** | `1.763x` | 230.436 | `0.670x` | 722.101 | 1005.933 |
| `awfy-nbody` | `-169085989` | 450.401 | 445.494 | 427.071 | 241.742 | **239.684** | `1.782x` | 476.313 | `0.503x` | 1383.346 | 1697.799 |
| `awfy-permute` | `86600` | 19.155 | 19.212 | 17.092 | 20.197 | **18.141** | `0.942x` | 7.991 | `2.270x` | 14.738 | 25.091 |
| `awfy-queens` | `10` | 5.215 | 5.242 | 4.400 | 4.383 | **4.322** | `1.018x` | 6.438 | `0.671x` | 9.481 | 17.265 |
| `awfy-richards` | `729923` | 46.197 | 46.202 | 42.399 | 47.872 | **43.442** | `0.976x` | 24.330 | `1.786x` | 26.382 | 53.792 |
| `awfy-sieve` | `6690` | 3.673 | 3.657 | 3.288 | 2.128 | **2.076** | `1.584x` | 1.945 | `1.067x` | 6.993 | 13.239 |
| `awfy-storage` | `5461` | 2.020 | 2.061 | 1.818 | 2.084 | **1.871** | `0.972x` | 2.241 | `0.835x` | 2.445 | 12.005 |
| `awfy-towers` | `81910` | 43.162 | 42.057 | 38.553 | 42.762 | **39.614** | `0.973x` | 15.417 | `2.569x` | 21.450 | 37.220 |
| `clbg-binary-trees` | `4398` | 1.138 | 1.141 | 1.002 | 1.153 | **1.062** | `0.944x` | 0.375 | `2.830x` | 0.776 | 2.697 |
| `clbg-fannkuch-redux` | `8629030` | 262.769 | 263.426 | 236.569 | 119.206 | **114.820** | `2.060x` | 205.912 | `0.558x` | 577.451 | 776.451 |
| `clbg-spectral-norm` | `127422287` | 64.013 | 64.001 | 56.572 | 30.686 | **30.019** | `1.885x` | 33.069 | `0.908x` | 102.153 | 130.689 |
| `game-aabb-raycast` | `-2001084677` | 45.462 | 45.529 | 39.461 | 46.436 | **40.543** | `0.973x` | 19.925 | `2.035x` | 166.732 | 296.323 |
| `game-ecs-boids` | `-1705226659` | 39.033 | 39.039 | 37.694 | 39.080 | **38.072** | `0.990x` | 298.513 | `0.128x` | 169.570 | 272.121 |
| `game-grid-astar` | `1952325420` | 98.638 | 100.025 | 90.491 | 102.761 | **94.059** | `0.962x` | 63.459 | `1.482x` | 251.266 | 397.666 |
| `game-host-c-abi` | `-357437796` | 3.793 | 3.742 | 3.520 | 4.025 | **3.957** | `0.889x` | — | — | 8.187 | 14.749 |
| `game-packet-codec` | `1033396843` | 10.920 | 10.948 | 10.066 | 12.065 | **11.122** | `0.905x` | 60.859 | `0.183x` | 53.564 | 88.560 |

### V4-C. All 22 Workloads × `tsfg-aot`, Mainstream JITs & C++20 `-O2`/`-O3` (ms)

| Benchmark | `AOT Orig` | `AOT v2` | `AOT AVX2` | `AOT @fm` | `LuaJIT JIT` | `V8 JIT` | `tsc + V8` | `Bun JSC` | `C++ O2` | `C++ O3` | `AVX2 / C++ O2` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | 0.340 | 0.067 | **0.047** | 0.047 | 0.684 | 0.369 | 0.366 | 1.777 | 0.112 | 0.216 | `0.423x` |
| `awfy-cd` | 0.395 | 0.767 | **0.224** | 0.392 | 2.451 | 0.429 | 0.557 | 2.179 | 0.271 | 0.272 | `0.824x` |
| `awfy-deltablue` | 0.202 | 0.354 | **0.205** | 0.209 | 0.520 | 0.535 | 0.582 | 1.159 | 0.176 | 0.177 | `1.168x` |
| `awfy-havlak` | 300.404 | 236.868 | **218.114** | 219.226 | 336.054 | 126.233 | 128.281 | 228.323 | 210.427 | 208.140 | `1.037x` |
| `awfy-json` | 0.630 | 0.720 | **0.600** | 0.610 | 0.998 | 0.435 | 0.433 | 1.982 | 0.646 | 0.646 | `0.929x` |
| `awfy-list` | 0.287 | 0.458 | **0.287** | 0.286 | 1.024 | 0.479 | 0.472 | 1.338 | 0.218 | 0.218 | `1.318x` |
| `awfy-mandelbrot` | 47.077 | 44.520 | **44.317** | 38.705 | 49.460 | 44.230 | 44.258 | 44.083 | 44.360 | 43.626 | `0.999x` |
| `awfy-nbody` | 135.743 | 28.763 | **28.034** | 19.334 | 53.941 | 217.893 | 218.264 | 34.950 | 16.236 | 16.785 | `1.727x` |
| `awfy-permute` | 0.254 | 0.361 | **0.254** | 0.255 | 1.464 | 0.771 | 0.767 | 2.872 | 0.220 | 0.221 | `1.154x` |
| `awfy-queens` | 0.674 | 0.266 | **0.156** | 0.161 | 1.411 | 0.542 | 0.540 | 3.171 | 0.129 | 0.127 | `1.210x` |
| `awfy-richards` | 0.607 | 1.659 | **0.606** | 1.010 | 6.414 | 1.299 | 1.300 | 3.175 | 0.478 | 0.469 | `1.268x` |
| `awfy-sieve` | 0.600 | 0.085 | **0.084** | 0.085 | 0.432 | 0.652 | 0.659 | 2.514 | 0.081 | 0.088 | `1.041x` |
| `awfy-storage` | 0.208 | 0.900 | **0.209** | 0.662 | 1.561 | 0.246 | 0.264 | 1.133 | 1.002 | 1.011 | `0.208x` |
| `awfy-towers` | 0.121 | 1.340 | **0.121** | 0.124 | 2.245 | 1.139 | 1.130 | 2.102 | 0.267 | 0.269 | `0.452x` |
| `clbg-binary-trees` | 0.042 | 0.326 | **0.041** | 0.066 | 0.279 | 0.081 | 0.085 | 0.383 | 0.262 | 0.261 | `0.158x` |
| `clbg-fannkuch-redux` | 61.357 | 26.122 | **28.903** | 31.483 | 49.297 | 29.740 | 29.726 | 30.296 | 24.015 | 23.406 | `1.204x` |
| `clbg-spectral-norm` | 1.366 | 1.801 | **1.365** | 1.388 | 2.293 | 11.238 | 11.245 | 2.974 | 1.350 | 1.362 | `1.011x` |
| `game-aabb-raycast` | 0.896 | 0.821 | **0.786** | 1.217 | 4.839 | 3.202 | 3.152 | 3.682 | 1.472 | 1.291 | `0.534x` |
| `game-ecs-boids` | 1.096 | 0.917 | **0.929** | 0.762 | 2.166 | 2.041 | 2.052 | 2.641 | 0.787 | 0.817 | `1.180x` |
| `game-grid-astar` | 80.982 | 7.367 | **7.401** | 7.422 | 15.789 | 9.368 | 9.397 | 9.684 | 6.101 | 5.635 | `1.213x` |
| `game-host-c-abi` | 0.183 | 0.336 | **0.098** | 0.098 | — | 0.225 | 0.225 | 3.729 | 0.110 | 0.109 | `0.890x` |
| `game-packet-codec` | 6.464 | 0.371 | **0.376** | 0.368 | 1.688 | 0.691 | 0.697 | 1.418 | 0.312 | 0.301 | `1.204x` |

### V4-D. 3D TRS Skinning (`vec3d-trs-skinning`, `chk=1023377803`)

- `tsfg-vm-norm`: `125.97 ms` · `tsfg-vm-nofuel`: `126.69 ms` · `tsfg-vm-fast`: `112.47 ms` · `tsfg-vm-norm --stencil`: `130.67 ms` · `tsfg-vm-fast --stencil`: `118.06 ms`
- `tsfg-aot-v2`: `1.804 ms` · `tsfg-aot-avx2`: `1.777 ms` · `tsfg-aot-avx2-fastmath`: `1.594 ms`

### V4-E. Stencil Coverage & Partial-Fallback Opcodes (Next Iteration Notes)

- **100% Stencil Hot Kernels**: `clbg-spectral-norm` (`2.23x` vs pure), `clbg-fannkuch-redux` (`2.10x`), `awfy-bounce` (`1.82x`), `awfy-mandelbrot` (`1.77x`), `awfy-nbody` (`1.75x`), `awfy-sieve` (`1.58x`), `awfy-list` (`1.05x`), `awfy-queens` (`1.03x`).
- **Partial / Skipped Stencil Functions (1–2 Fallback Opcodes)**:
  - `game-aabb-raycast`, `game-ecs-boids`, `vec3d-trs-skinning`: `vec_op`, `vec_field_get`.
  - `game-packet-codec`, `game-host-c-abi`: `byte_view_new`, `byte_op`.
  - `awfy-json`: `str_view_byte_at`, `const_str`.
  - `awfy-permute`, `game-grid-astar`: `OP_ARRAY_GET_IC` / `OP_ARRAY_SET_IC` on param/field arrays (`inferLocalArrayKinds == 0xFF`).
  - `awfy-deltablue`, `awfy-richards`, `awfy-havlak`: non-`CompactObj8` (`>8`-word) or polymorphic `field_get` / `field_set` + `array_push` / `set_add`.
  - `awfy-cd`, `awfy-towers`, `clbg-binary-trees`, `awfy-storage`: leaf stencils compiled; recursive ref-holding calls cross the 256B Trampoline Island (`execStateCallPush` / `execStateReturn`).

---

## Wave V5–V7 Next-Generation VM Transformation & Post-Archival Review-Fix (`AMD EPYC 9754`, Windows x64, CPU-0 Pinned)

Final post-archival review-fix closeout verified on `tcfg` `dev` HEAD `c670c606c2f792c5660612a8795b9128bfdc1219` (merging `fix/rf-vm-stencil` `40821c83`, `fix/rf-tile-simd` `e93beab3`, `fix/rf-hybrid-coreir` `338aa256`, plus `VecStore.{loadSlots,storeSlots}` wiring `c670c606`; Zig `0.17.1` / LLVM `22.1.8`, `x86_64_preserve_none` 5-GPR dispatch, SDK digest `sha256:3d11a35ac234db8efc3bb93e5b15872ca48d46f9132ed715099d53cf0b4196d3`, `tsfg-sdk-windows-x64.zip` SHA-256 `db0665f66d1420cb3fbf61b574d7328b483b62cf4f59a0e9c6aa28e180626595`, `tsfg-aot-toolchain-windows-x64.zip` SHA-256 `498730aa1b9b7e9e32c36cf77bce396f2ecee9d37e5a3caa6011c54a7ce54ed9`, `allChecksumsMatch = true` across all 23 benchmarks, `vecStoreAllocsTotal = 0/0/0`). All runs pinned exclusively to CPU-0 (`--pin-cpu 0`, `repeats=3, warmup=2, iters=7, minMs=120, maxSampleMs=2500`). Historical Wave 6 (`1fb99479`) cross-engine reference columns (`aot-v2`, `aot-avx2`, `luajit-interp`, `luajit-jit`, `v8-jit`, `v8-jitless`, `quickjs`, `cpp-o2-v2`) are explicitly labeled below.

### Binary, SDK & Hard-Red-Line Audit (`c670c606`)

- **Linux ELF (`runtime-linux-x64-fast/tsfg-vm`)**: `182` handlers / **`25,193 B <= 32,768 B`** (`7,575 B` margin), `callq=0`, `hotFma=0`, `hotAvx=0`, `dualJmp=54`, `fullFma=0`, `fullYmmZmm=0`, `fullVexFp=0`.
- **Windows PE (`runtime-release-fast/tsfg-vm.exe`)**: `fma=0`, `ymmZmm=0`, `vexFp=0` (`@setFloatMode(.strict)`).
- **Split Windows SDK & Core Artifacts (`HASH_MISMATCH=0` across all 13 flat/`bin\` pairs)**:
  - `tsfg-sdk-windows-x64.zip`: `74` files / `110,336,505 B`, `sdkDigest: sha256:3d11a35ac234db8efc3bb93e5b15872ca48d46f9132ed715099d53cf0b4196d3`, zip SHA-256 `db0665f66d1420cb3fbf61b574d7328b483b62cf4f59a0e9c6aa28e180626595`.
  - `tsfg-aot-toolchain-windows-x64.zip`: `3,198` files / `463,844,017 B`, zip SHA-256 `498730aa1b9b7e9e32c36cf77bce396f2ecee9d37e5a3caa6011c54a7ce54ed9`.
  - `tsfg-core-ir.exe`: `87C30EB3A7C0CEC2B240589CE4AD20E178A74E1B69E1A02BC2CCC75B97074D70`; `tsfg_core_ir.dll`: `5F3FB63A0E0AD5224629EEC06212A88543A09F2B669A49C59BC22B7006E94E4F`; `tsfgc.exe`: `A460D9888D7EB7B11223B8273782737D56D42E89618165CDE04063C05E0AD5F4`.
- **Regression & Governance Gates**: `runtime` **`1,986/1,986`** (`17/17` steps, `0` fail, `0` leaks), `tooling/tsfgc` **`64/64`** (`4/4` steps, `0` fail), `aarch64-{linux-gnu,macos-none}` `-Dlib-only=true --release=fast` exit `0` (`aarch64-linux-android` blocked on pre-existing `tsfg-platform.zig` Bionic externs; no native ARM64 hardware benchmark run yet), `contract-compatibility-cli` **`14/14`** (clean idle run, `826.9 s`), `tests/abi` **`15/15`**, `tests/web` **`24/24`**, `hardening-and-release-gates` **`6/6`**, `linux-cross-build` **`3/3`**, `arm64-platforms` **`1/7`** (`6` Windows skips, `0` fail), `run-aot-diff` **`199/200`** (`MATCH 199 / DIFF 1 / AOT_ERR 0 / VM_ERR 0`; single diff `type-09` `Box<i32>` matches `i32=7`, pre-existing AOT post-SROA inliner fuel delta: `dev-hotreload` `fuelConsumed=3, gcAllocDelta=1, postSroaInlinedCalls=0` vs `release-patchable`/`release`/`release-lto` `fuelConsumed=2, gcAllocDelta=0, postSroaInlinedCalls=3`), `500`-round `--gc-stress` **`5/5` `--stencil` + `5/5` pure**, live `--hybrid-lib` E2E **`PASS [1]-[6]`** (`gcMinor=4, gcRelocated=122, VM==hybrid (2582)`), `eng/ecp-gate.mjs` (`619fe054..b5c13049` and `b5c13049..c670c606`) **`passed`** (`issues=[]`). Non-elevated `verify-workspace` fails only at `establish dynamic WFP boundary: Access is denied. (5)`.

### Category GeoMeans (Steady-State Median, ms — Lower Is Faster)

| Suite / Target | Provenance | `GM21` | `GM22` | `GM23` | `awfyMicro` | `awfyMacro` | `clbg` | `game4` / `game5` | Notes |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **`suites-tsfg` / `tsfg-vm-norm`** | **`c670c606`** | **16.483** | **15.372** | **15.373** | 16.621 | 23.400 | 7.122 | 19.585 / 13.918 | `vecStoreAllocsTotal=0` |
| **`suites-tsfg` / `tsfg-vm-fast`** | **`c670c606`** | **15.178** | **14.144** | **14.138** | 15.073 | 22.016 | 6.738 | 17.807 / 12.647 | Pure interpreted zero `PROT_EXEC` |
| **`suites-tsfg` / `tsfg-vm-stencil`** | **`c670c606`** | **10.178** | **9.577** | **9.283** | **8.181** | **20.961** | **4.610** | **12.215 / 9.011** | **`-30.6%` (`1.44x`)** vs `1fb99479` `GM21`; **`1.76x`** faster than `luajit-interp` |
| **`suites` (JS-compat) / `tsfg-vm-norm`** | **`c670c606`** | **21.873** | **20.219** | **19.982** | 23.812 | 26.379 | 7.390 | 32.264 / 21.121 | Same-source JS-compat (`vecStoreAllocsTotal=0`) |
| **`suites` (JS-compat) / `tsfg-vm-fast`** | **`c670c606`** | **20.221** | **18.689** | **18.457** | 22.001 | 24.835 | 6.811 | 29.255 / 19.210 | Pure interpreted zero `PROT_EXEC` |
| **`suites` (JS-compat) / `tsfg-vm-stencil`** | **`c670c606`** | **14.482** | **13.495** | **12.887** | **13.640** | **21.535** | **5.870** | **19.865 / 13.670** | Opt-in `W^X` Tier-0.5 |
| `suites-tsfg` / `tsfg-vm-stencil` | `1fb99479` (Wave 6) | 14.668 | 13.604 | 12.985 | — | — | — | — | Pre-fix Wave 6 closeout |
| `suites-tsfg` / `tsfg-aot-v2` | `1fb99479` (Wave 6) | 1.555 | 1.450 | 1.465 | — | — | — | — | Shipping `x86-64-v2` zero-FMA baseline |
| `suites-tsfg` / `tsfg-aot-avx2` | `1fb99479` (Wave 6) | 0.819 | 0.743 | 0.771 | — | — | — | — | Host AVX2 zero-FMA |
| `suites-tsfg` / `cpp-o2-v2` | `1fb99479` (Wave 6) | 0.974 | 0.882 | 0.882 | — | — | — | — | Native C++ `-O2` `x86-64-v2` (22) |
| `suites-tsfg` / `v8-jit` | `1fb99479` (Wave 6) | 2.722 | 2.423 | 2.423 | — | — | — | — | 20 comparable (`GM21`: 19) |
| `suites-tsfg` / `luajit-jit` | `1fb99479` (Wave 6) | 3.136 | 3.136 | 3.136 | — | — | — | — | 21 comparable |
| `suites-tsfg` / `luajit-interp` | `1fb99479` (Wave 6) | 17.884 | 17.884 | 17.884 | — | — | — | — | 21 comparable (`-joff`) |
| `suites-tsfg` / `v8-jitless` | `1fb99479` (Wave 6) | 43.578 | 40.183 | 40.183 | — | — | — | — | 20 comparable (`GM21`: 19) |
| `suites-tsfg` / `quickjs` | `1fb99479` (Wave 6) | 86.679 | 79.626 | 79.626 | — | — | — | — | 20 comparable (`GM21`: 19) |

### All 23 Workloads — `c670c606` Post-Fix (`suites-tsfg` & `suites`) + Wave 6 `1fb99479` Reference Columns (ms)

| Workload | `c670c606` `suites-tsfg` `vm-norm` | `c670c606` `suites-tsfg` `vm-fast` | `c670c606` `suites-tsfg` `vm-stencil` | `c670c606` `suites` `vm-norm` | `c670c606` `suites` `vm-fast` | `c670c606` `suites` `vm-stencil` | `1fb99479` `aot-v2` | `1fb99479` `aot-avx2` | `1fb99479` `luajit-interp` | `1fb99479` `luajit-jit` | `1fb99479` `v8-jit` | `1fb99479` `cpp-o2-v2` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | 3.409 | 3.085 | **1.370** | 7.848 | 7.357 | 3.812 | 0.065 | 0.045 | 4.810 | 0.688 | 0.324 | 0.112 |
| `awfy-cd` | 5.618 | 5.327 | **4.498** | 6.147 | 5.891 | 4.979 | 0.751 | 0.222 | 3.446 | 1.731 | 0.368 | 0.271 |
| `awfy-deltablue` | 4.168 | 3.898 | 4.500 | 4.217 | 3.901 | 4.502 | 0.346 | 0.207 | 1.930 | 0.520 | 0.321 | 0.181 |
| `awfy-havlak` | 880.217 | 836.061 | 858.413 | 1118.550 | 1106.658 | 1091.973 | 230.934 | 211.506 | 688.753 | 327.961 | 114.379 | 217.303 |
| `awfy-json`* | 7.232 | 6.951 | **5.061** | 9.392 | 8.690 | 4.179 | 0.705 | 0.601 | 5.597 | 0.948 | 2413.989* | 0.602 |
| `awfy-list` | 8.177 | 7.374 | **4.447** | 8.133 | 7.399 | 4.459 | 0.460 | 0.286 | 3.320 | 1.012 | 0.468 | 0.218 |
| `awfy-mandelbrot` | 320.343 | 262.265 | **98.204** | 320.082 | 262.404 | 97.405 | 44.533 | 44.176 | 225.704 | 47.806 | 44.210 | 44.325 |
| `awfy-nbody` | 454.230 | 418.318 | **151.544** | 848.959 | 782.420 | 209.735 | 28.752 | 27.984 | 466.693 | 52.128 | 39.654 | 16.281 |
| `awfy-permute` | 18.184 | 17.023 | **14.021** | 18.178 | 17.162 | 14.120 | 1.393 | 0.253 | 7.984 | 0.498 | 0.766 | 0.218 |
| `awfy-queens` | 4.922 | 4.267 | **2.457** | 15.125 | 14.527 | 10.072 | 0.463 | 0.159 | 6.415 | 1.571 | 0.559 | 0.129 |
| `awfy-richards` | 47.072 | 42.855 | 46.021 | 46.914 | 42.759 | 45.273 | 1.669 | 0.605 | 24.039 | 6.250 | 1.648 | 0.469 |
| `awfy-sieve` | 3.497 | 3.016 | **1.275** | 6.730 | 5.926 | 7.050 | 0.117 | 0.091 | 1.937 | 0.427 | 0.299 | 0.078 |
| `awfy-storage` | 1.755 | 1.812 | **1.433** | 1.754 | 1.790 | 1.421 | 0.873 | 0.210 | 2.217 | 1.541 | 0.239 | 1.014 |
| `awfy-towers` | 43.453 | 40.543 | **28.764** | 43.703 | 40.870 | 33.023 | 1.862 | 0.120 | 15.333 | 2.221 | 1.114 | 0.267 |
| `clbg-binary-trees` | 1.091 | 1.018 | **0.736** | 1.308 | 1.159 | 0.746 | 0.350 | 0.041 | 0.373 | 0.275 | 0.071 | 0.259 |
| `clbg-fannkuch-redux` | 276.917 | 249.526 | **111.087** | 254.905 | 223.419 | 223.597 | 26.068 | 26.053 | 203.445 | 47.608 | 29.637 | 23.715 |
| `clbg-spectral-norm` | 1.196 | 1.204 | **1.199** | 1.210 | 1.221 | 1.212 | 1.780 | 1.352 | 32.998 | 2.269 | 15.490 | 1.347 |
| `game-aabb-raycast` | 41.232 | 37.711 | **13.154** | 62.713 | 55.222 | 22.250 | 0.822 | 0.783 | 19.547 | 4.747 | — | 1.472 |
| `game-ecs-boids` | 3.454 | 3.263 | 3.478 | 4.360 | 4.011 | 3.357 | 0.914 | 0.926 | 297.179 | 2.076 | — | 0.787 |
| `game-grid-astar` | 101.887 | 90.211 | **62.395** | 154.470 | 135.738 | 111.428 | 7.197 | 7.268 | 63.764 | 15.650 | 9.293 | 6.123 |
| `game-host-c-abi` | 3.550 | 3.217 | **2.668** | 3.879 | 3.572 | 3.066 | 0.334 | 0.096 | — | — | 0.265 | 0.110 |
| `game-packet-codec` | 10.138 | 9.056 | **7.798** | 25.653 | 24.364 | 18.713 | 0.371 | 0.375 | 61.775 | 1.671 | 1.239 | 0.310 |
| `vec3d-trs-skinning` | 15.402 | 13.989 | **4.669** | 15.417 | 14.033 | 4.674 | 1.829 | 1.750 | — | — | — | — |

`*` `suites-tsfg/awfy-json` footnote: `suites-tsfg/awfy/awfy-json.ts` targets `tsfg`'s native zero-allocation `StringView` slice abstraction, whereas Wave 6 `v8-jit` (`2,413.989 ms`), `v8-jitless` (`21,625.920 ms`), and `quickjs` (`53,427.999 ms`) run the pure-JS `StringView` UTF-8 codec polyfill in `tests/bench/shims/ts-compat.ts` rather than native JS strings; use `suites/` (JS-compat) for apples-to-apples JS JSON parsing comparisons. Also on Wave 6 `game-ecs-boids-typed`: `v8-jit = 2.038 ms`, `v8-jitless = 91.727 ms`, `quickjs = 133.715 ms`. On `suites-tsfg`, post-fix `40821c83` resolved the `array_new` `bcache` regression (`awfy-sieve` `--stencil`: `40.591 -> 1.275 ms`, **`31.8x`**; `awfy-nbody`: `418.196 -> 151.544 ms`, **`2.76x`**; `awfy-bounce`: `2.953 -> 1.370 ms`, **`2.16x`**; `awfy-queens`: `4.385 -> 2.457 ms`, **`1.78x`**; `game-aabb-raycast`: `41.267 -> 13.154 ms`, **`3.14x`**; `game-packet-codec`: `10.211 -> 7.798 ms`, **`1.31x`**), and `clbg-fannkuch-redux` holds **`111.087 ms`** (`1.83x` faster than Wave 6 `luajit-interp`). On `clbg-spectral-norm` (`1.196–1.204 ms`), `tsfg-vm` beats Wave 6 `cpp-o2-v2` (`1.347 ms`), `tsfg-aot-avx2` (`1.352 ms`), `luajit-jit` (`2.269 ms`), and `luajit-interp` (`32.998 ms`).

### `100k x 60f` ECS SoA & Guardrail Microbenchmarks (`c670c606`, CPU-0)

- **`100k x 60f` ECS SoA (`5`-run median, SHA-256 `1d87e2c93df113a535011d1a47b158d095156b7b6e2c5866b928dcf24d1f24b5` exact match, `checkedDivOk = true`, `branchingFallbackOk = true`)**:
  - `auto` (`x86_64_v3`): `vmVcol = 5.716 ms` (**`4.84x`** faster than `V4-Zig0171` `27.688 ms`) · `aotV2 = 6.127 ms` (`0.9329x`) · `aotAvx2 = 4.038 ms` (`1.4156x`).
  - `v2` (`x86_64_v2`): `vmVcol = 6.507 ms` · `aotV2 = 6.752 ms` (`0.9637x`) · `aotAvx2 = 4.451 ms` (`1.4619x`).
- **Guardrail #1 (`nan-escape-bitcast`)**: PASS (`runtime` `1,986/1,986`).
- **Guardrail #2 (`ecs-fragmented-sub32`, `2,000` archetypes x `30` frames, `7` repeats)**: `integrate` `4.621 ms` ON vs `17.806 ms` OFF (**`3.8531x`**, `parity = true`); `branchingClamp` `75.504 ms` ON vs `75.913 ms` OFF (**`1.0054x`**, `parity = true`).
- **Guardrail #3 (`cross-tier-vec-pingpong`, `100,000` calls)**: `totalCallNs = 25.433 ns`, `directAotFnNs = 10.449 ns`, **`bridgeOverheadNs = 14.984 ns`**, `tsfgValBoxings = 0`, `vecStoreAllocsSteady/Gc/Hybrid = 0/0/0`, `gcRelocations = 2`; `95%/5%` hybrid frame `106.2769 ms` vs `102.7573 ms` full AOT (**`1.0343x <= 1.15x`**, `hybridAotKept = 19`, `hybridVmRouted = 1`, `hybridUnboxedCount = 19`).

### Wave-by-Wave Progression (`GM22`, ms — Lower Is Faster)

| Milestone | Commit | L1i `DISPATCH_TABLE` | `vm-norm` | `vm-fast` | `vm-stencil` | Key Advance |
| :--- | :--- | ---: | ---: | ---: | ---: | :--- |
| `V4-Zig0171` | `619fe054` | `30,613 B` (`181`) | 20.857 | 18.525 | 16.036 | Zig `0.17.1` / LLVM `22.1.8` baseline |
| Phase 1 | `4ce142e0` | `22,377 B` (`180`) | 18.470 | 18.347 | 16.116 | `x86_64_preserve_none` + cold-tail split (`-26.9%` L1i) |
| Phase 2 | `3d4b709c` | `24,539 B` (`182`) | 23.603 | 21.454 | 18.409 | 16B `vregs[]` 3rd plane (`vec3d` `7.4x–9.7x`, `0` allocs) |
| Phase 3 | `2ac8d0f3` | `24,673 B` (`182`) | 27.251 | 24.839 | 18.131 | `StencilCodeBuf 2.0` (`23/23` modules, `vec3d` `4.670 ms`) + ARM64 backend |
| Phase 4 | `f1f1ba63` | `24,673 B` (`182`) | 20.207 | 18.746 | 14.355 | Zero-JIT `64-Row` Tile-SIMD (`100k ECS` `5.631 ms`, `boids` `14–16x`, `spectral-norm` `42x`) |
| Phase 5 | `e46c19c6` | `24,673 B` (`182`) | — | — | — | `.tmeta 1.5.0` `functionHashes` + `__tsfg_ub_*` unboxed bridge (`8.113 ns`, `1.0654x`) |
| **Phase 6 (Discard)** | `exp` (dropped) | `26,808 B` (`204`) | — | 18.790 vs 18.382 base | — | `r0/fp0` + 256-bit `ACC_FUSION_MASK`: `+2.22%` `GM22` (`+2.42%` `GM23`), `+2,135 B` L1i, `%rsi` spill in `Op.vec_op`; discarded empirically |
| Wave 6 (`suites`) | `1fb99479` | `25,361 B` (`182`) | 20.089 | 18.577 | 14.318 | Swap/backedge/`.tmeta`/`.scratch_i32`/cache-warm/`.scratch_u8` fixes (`54` dual-jmp) |
| Wave 6 (`suites-tsfg`) | `1fb99479` | `25,361 B` (`182`) | 15.313 | 14.140 | 13.604 | `GM21` `15.165 / 14.668 ms` (beats `luajit-interp` `17.884 ms`); `GM23` `12.985 ms` |
| **Review-Fix (`suites`)** | **`c670c606`** | **`25,193 B`** (`182`) | **20.219** | **18.689** | **13.495** | Post-archival fixes (`40821c83`/`e93beab3`/`338aa256` + `c670c606`); `GM21 14.482`, `GM23 12.887` |
| **Review-Fix (`suites-tsfg`)** | **`c670c606`** | **`25,193 B`** (`182`) | **15.372** | **14.144** | **9.577** | **`GM21 10.178 ms` (`1.76x` vs `luajit-interp` `17.884 ms`), `GM23 9.283 ms`, `sieve 1.275 ms`, `100k ECS 5.716 ms`** |

---

## Wave V8–V10: daScript-Parity VM Convergence & Full 15-Target Cross-Engine Refresh (`AMD EPYC 9754`, Windows x64, CPU-0 Pinned)

Final archived closeout of `2026-12-vm-dascript-parity` on `tcfg` `dev` HEAD `c329c473a592d470ee2c97877b31e7d83263b4a6` (merge `2c984610` `feat/v10b` + `wasm32` guard `1e5e6b0e` + two-axis review-fix `c329c473`; Zig `0.17.1` / LLVM `22.1.8`, **pure `.tbc` only — `TSFGR05B 3.1.0`, zero `.tmeta`, zero `--hybrid-*`**). Full matrix numbers below come directly from CPU-0 locked runs on `1e5e6b0e` (`suites-tsfg`: `repeats=7, warmup=3, iters=15, minMs=200, maxSampleMs=25000`, `23/23` exact checksums for VM/AVX2/etc., `vecStoreAllocs=0`; `suites`: `repeats=5, warmup=2, iters=9, minMs=120, maxSampleMs=2500`, `22/22` exact checksums, `vecStoreAllocs=0`), plus the post-`c329c473` surgical review-fix re-check on `awfy-list` (`1.0596 ms`, `-0.56%` vs `1.0656 ms`, `insns=2479693/2479693`, `22/22` exact 4-mode parity).

### Binary, SDK, ISA & Governance Gate Summary (`c329c473` / `1e5e6b0e`)

- **Split Windows SDK & Dual-Sync (`c329c473`, `HASH_MISMATCH=0` across `74` manifest files)**:
  - `sdkDigest`: `sha256:470d718f30332b220ff0b151b74292495fbdbc75a1f2d748bebed4dfabb0988a` (`74` files, `112,541,132 B`).
  - `tsfg-sdk-windows-x64.zip`: `928776e6c2e1c072bc9a2e92ffac8337d7dabd679aee12b0cf436076daa430bf`.
  - `tsfg-aot-toolchain-windows-x64.zip`: `a2647c8667ff2f2238d2c60a32d61e49c2e3d5caf1aa0a6a6654d9ab4494205b`.
  - `tsfgc.exe` (`tsfgc.exe`, `bin/tsfgc.exe`, and `sdk/bin/tsfgc.exe` synced): `60FAEA0BE6971086E4CD2F84FDD77E201A6AF9EE48F688B14CB0594610B9F7E9`.
- **ISA & Dispatch L1i Audit (`llvm-objdump`)**:
  - **Linux ELF (`runtime-linux-x64-fast/bin/tsfg-vm`, `x86_64_v2`, SHA-256 `789670ED...`)**: `DISPATCH_TABLE*.run` `182` entries, exact ELF symbol sum **`25,734 B <= 32,768 B`** (historical Wave 2/3 script reported `26,970 B`), `callq=0`, `dualJmp=54`, `fma=0`, `avx=0`, `vex=0`.
  - **Windows PE (`runtime-release-fast` & `runtime` `tsfg-vm.exe` / `tsfg_runtime.dll`)**: `9/9 PASS` (`vex=0, evex=0, avx=0, fma=0`).
  - **ARM64 Cross-Compiles (`-Dlib-only=true --release=fast`)**: `aarch64-linux-gnu` (`stencilFns=13`, `stencil(fma=0, x18=0)`) and `aarch64-macos-none` (`stencilFns=14`, `stencil(fma=0, x18=0)`); `stencil-arm64*.zig` static scan `0` code uses of `x18`/`fmla`/`fmls`. **`aarch64-windows-msvc`** blocked by upstream Zig `0.17.1` stdlib bug (`std/debug/SelfInfo/Windows.zig:668:9: @ptrCast increases pointer alignment`).
- **Regression, Parity & Policy Gates**:
  - `runtime` `zig build test --summary all`: **`2,288/2,288`** post-`c329c473` (`17/17` steps, `0` fail, `0` leaks; `2,326/2,326` reported on `1e5e6b0e`).
  - `tooling/tsfgc` `zig build test --summary all`: **`64/64`** (`4/4` steps, `0` fail, `0` leaks).
  - `tests/acceptance/surface/run-aot-diff.mjs`: **`200/200 MATCH`** (`DIFF=0, AOT_ERR=0, VM_ERR=0, SKIP_REJECT=0`).
  - `tests/abi/*.test.mjs`: **`15/15`** · `tests/web/*.test.mjs` (post-`1e5e6b0e` guard): **`24/24`** · `tests/release/hardening-and-release-gates.test.mjs`: **`6/6`** · `tests/release/linux-cross-build.test.mjs`: **`3/3`** · `tests/r00/contract-compatibility-cli.test.mjs`: **`14/14`** · `tests/aot/arm64-platforms.test.mjs`: **`1 pass / 6 skip / 0 fail`**.
  - **4-mode `.tbc` parity (post-`c329c473`, 22 benchmarks)**: **`22/22` exact `checksum`, `fuelConsumed`, `ef-1=trap:r01-t-fuel`, AND `instructions`** (`awfy-list`: `chk=100, fuel=265542/265542, insns=2479693/2479693`, `CHK_BAD=0, FUEL_BAD=0, INSN_OR_OTHER_BAD=0`).
  - **Moving-GC `--gc-stress`** (9 benchmarks `500r` + `awfy-havlak 5r`, `pure` + `--stencil`): **`20/20 OK`** (`BAD=0`); post-`c329c473` `awfy-list` `500r` `pure` & `stencil` both `ok chk=100`.
  - `eng/ecp-gate.mjs` (`f9e70396..c329c473`): **`status: "passed"`, `issues: []`**; `0` diff vs `f9e70396` on `contracts/**` and `compiler/core-ir/sources.json`; `0` `libLLVMipo` in `compiler/core-ir/`; all 11 `runtime/vm/stencil-*.zig <= 2,500` lines (`max = 2,498`).

### Category GeoMeans (`1e5e6b0e`, Pure `.tbc`, Steady-State Median, ms — Lower Is Faster)

| Suite / Target | `GM21` | `GM22` | `GM23` | `awfyMicro` | `awfyMacro` | `clbg` | `game4` / `game5` | Notes |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| `suites-tsfg` / `tsfg-vm-norm` | **5.515** (21) | **5.394** (22) | **5.376** (23) | 3.836 | 21.909 | 2.954 | 3.805 / 3.732 | Pure `.tbc` `--release=safe` + `--fuel` (`vecStoreAllocs=0`) |
| `suites-tsfg` / `tsfg-vm-fast` | **5.175** (21) | **5.054** (22) | **5.039** (23) | 3.556 | 20.557 | 2.893 | 3.561 / 3.475 | Pure `.tbc` interpreted zero `PROT_EXEC` (`2.80x` vs `f9e70396`, `3.59x` vs `luajit-interp`) |
| `suites-tsfg` / `tsfg-vm-stencil` | **2.160** (21) | **2.143** (22) | **2.173** (23) | 1.231 | 8.068 | 1.500 | 2.107 / 2.053 | Pure `.tbc` opt-in `W^X` Tier-0.5 (`4.47x` vs `f9e70396`; beats `v8-jit`, `ts-v8-jit`, `luajit-jit`, `jsc-jit`, pre-shim-fix) |
| `suites-tsfg` / `tsfg-aot-v2` | **1.238** (20) | **1.163** (21) | **1.187** (22) | 1.215 | 0.764 | 2.612 | 1.300 / 1.036 | Shipping `x86-64-v2` zero-FMA (`awfy-havlak`† crash under `--bench-iters`, see note) |
| `suites-tsfg` / `tsfg-aot-avx2` | **0.813** (21) | **0.738** (22) | **0.766** (23) | 0.487 | 1.228 | 1.137 | 1.289 / 0.837 | Host AVX2 zero-FMA (`23/23` OK) |
| `suites-tsfg` / `tsfg-aot-avx2-fastmath` | **0.921** (21) | **0.832** (22) | **0.855** (23) | 0.537 | 1.518 | 1.334 | 1.319 / 0.854 | Opt-in function-scoped `@fast_math` |
| `suites-tsfg` / `cpp-o2-v2` | **0.982** (21) | **0.889** (22) | **0.889** (22) | 0.609 | 1.261 | 2.035 | 1.217 / 0.752 | Native `clang++ 22.1.6 -O2` `x86-64-v2` (22 comparable) |
| `suites-tsfg` / `cpp-o3-native` | **1.005** (21) | **0.908** (22) | **0.908** (22) | 0.660 | 1.258 | 2.019 | 1.156 / 0.722 | Native `clang++ 22.1.6 -O3 -march=native` (22 comparable) |
| `suites-tsfg` / `v8-jit` | **2.941** (19) | **2.608** (20) | **2.608** (20) | 1.363 | 10.514 | 3.223 | 3.386 / 1.451 | Pre-fix `1e5e6b0e` snapshot (`awfy-json`* shim; corrected `GM22 = 1.768 ms` below) |
| `suites-tsfg` / `ts-v8-jit` | **2.914** (19) | **2.584** (20) | **2.584** (20) | 1.344 | 10.405 | 3.213 | 3.391 / 1.448 | Pre-fix `1e5e6b0e` snapshot (`awfy-json`* shim; corrected `GM22 = 1.758 ms` below) |
| `suites-tsfg` / `luajit-jit` | **3.157** (21) | **3.157** (21) | **3.157** (21) | 2.317 | 4.549 | 3.109 | 4.058 / 4.058 | Pre-fix `1e5e6b0e` (21 comparable; full 22/22 `GM22 = 2.838 ms` below) |
| `suites-tsfg` / `jsc-jit` | **4.724** (19) | **4.416** (20) | **4.416** (20) | 2.581 | 19.369 | 3.209 | 3.761 / 2.589 | Pre-fix `1e5e6b0e` snapshot (`awfy-json`* shim; corrected `GM22 = 2.633 ms` below) |
| `suites-tsfg` / `luajit-interp` | **18.126** (21) | **18.126** (21) | **18.126** (21) | 12.352 | 14.539 | 13.715 | 69.754 / 69.754 | Pre-fix `1e5e6b0e` (21 comparable; full 22/22 `GM22 = 17.503 ms` below) |
| `suites-tsfg` / `v8-jitless` | **43.942** (19) | **40.512** (20) | **40.512** (20) | 23.992 | 92.446 | 39.567 | 121.980 / 50.491 | Pre-fix `1e5e6b0e` snapshot (`awfy-json`* shim; corrected `GM22 = 30.050 ms` below) |
| `suites-tsfg` / `quickjs` | **87.455** (19) | **80.227** (20) | **80.227** (20) | 42.225 | 245.593 | 76.442 | 214.467 / 89.485 | Pre-fix `1e5e6b0e` snapshot (`awfy-json`* shim; corrected `GM22 = 58.080 ms` below) |
| `suites` / `tsfg-vm-fast` | **13.956** (21) | **12.929** (22) | **12.929** (22) | 9.713 | 23.007 | 5.935 | 32.064 / 19.394 | Pure `.tbc` interpreted zero `PROT_EXEC` |
| `suites` / `tsfg-vm-stencil` | **5.289** (21) | **4.863** (22) | **4.863** (22) | 2.998 | 7.917 | 3.068 | 17.233 / 9.406 | Pure `.tbc` opt-in `W^X` Tier-0.5 (`2.6586x` over `vm-fast`, `21/22` `st <= fast`) |
| `suites` / `tsfg-aot-v2` | **2.949** (21) | **2.698** (22) | **2.698** (22) | 2.238 | 2.911 | 3.483 | 4.923 / 3.004 | Shipping `x86-64-v2` zero-FMA (`22/22` OK) |
| `suites` / `tsfg-aot-avx2` | **1.600** (21) | **1.449** (22) | **1.449** (22) | 1.045 | 1.514 | 1.502 | 4.691 / 2.446 | Host AVX2 zero-FMA (`22/22` OK) |
| `suites` / `quickjs` | **66.068** (21) | **61.750** (22) | **61.750** (22) | 44.988 | 48.540 | 65.142 | 233.053 / 134.524 | QuickJS interpreter |
| `suites` / `v8-jitless` | **33.200** (21) | **31.151** (22) | **31.151** (22) | 23.472 | 18.713 | 35.868 | 139.958 / 79.309 | Node.js V8 `--jitless` |
| `suites` / `luajit-interp` | **18.316** (21) | **18.316** (21) | **18.316** (21) | 12.374 | 15.100 | 13.796 | 69.685 / 69.685 | LuaJIT 2.1 `-joff` (21 comparable) |
| `suites` / `v8-jit` | **2.170** (21) | **1.958** (22) | **1.958** (22) | 1.791 | 2.242 | 2.913 | 2.574 / 1.583 | Node.js V8 TurboFan JIT |
| `suites` / `jsc-jit` | **3.134** (21) | **3.050** (22) | **3.050** (22) | 3.001 | 3.222 | 3.071 | 3.386 / 2.958 | Bun JSC JIT |
| `suites` / `luajit-jit` | **3.191** (21) | **3.191** (21) | **3.191** (21) | 2.370 | 4.563 | 3.118 | 4.055 / 4.055 | LuaJIT 2.1 Trace-JIT (21 comparable) |
| `suites` / `cpp-o2-v2` | **0.988** (21) | **0.894** (22) | **0.894** (22) | 0.613 | 1.279 | 2.030 | 1.221 / 0.754 | Native `clang++ 22.1.6 -O2` `x86-64-v2` |

### All 23 `suites-tsfg` Workloads — 15 Targets (`1e5e6b0e`, CPU-0, Pure `.tbc`, ms)

| Workload | `vm-norm` | `vm-fast` | `vm-stencil` | `aot-v2` | `aot-avx2` | `aot-avx2-fm` | `cpp-o2-v2` | `cpp-o3-nat` | `v8-jit` | `ts-v8-jit` | `luajit-jit` | `jsc-jit` | `lj-interp` | `v8-jitless` | `quickjs` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | 0.179 | 0.162 | **0.164** | 0.065 | 0.045 | 0.045 | 0.112 | 0.217 | 0.341 | 0.330 | 0.687 | 0.590 | 4.794 | 7.148 | 9.957 |
| `awfy-cd` | 5.544 | 5.306 | **1.629** | 0.814 | 0.223 | 0.389 | 0.271 | 0.273 | 0.573 | 0.543 | 1.752 | 0.690 | 3.515 | 5.046 | 14.862 |
| `awfy-deltablue` | 4.126 | 3.850 | **0.983** | 0.356 | 0.210 | 0.210 | 0.180 | 0.181 | 0.543 | 0.537 | 0.522 | 1.054 | 1.942 | 2.809 | 6.498 |
| `awfy-havlak`† | 779.951 | 721.499 | **511.128** | ERR† | 167.003 | 165.995 | 215.553 | 212.602 | 124.474 | 125.562 | 341.562 | 149.875 | 690.656 | 901.266 | 3167.121 |
| `awfy-json`* | 6.544 | 6.224 | **5.193** | 0.700 | 0.587 | 0.589 | 0.641 | 0.640 | 2447.853 | 2439.584 | 0.988 | 7493.345 | 5.554 | 20122.835 | 54009.632 |
| `awfy-list`‡ | 8.312 | 7.557 | **1.066** | 0.461 | 0.287 | 0.289 | 0.219 | 0.222 | 0.476 | 0.476 | 1.005 | 1.524 | 3.505 | 4.950 | 11.719 |
| `awfy-mandelbrot` | 23.398 | 23.527 | **23.653** | 44.649 | 44.300 | 38.838 | 44.425 | 43.788 | 44.356 | 44.366 | 47.911 | 44.131 | 229.217 | 721.052 | 1012.263 |
| `awfy-nbody` | 11.107 | 11.502 | **11.438** | 31.371 | 28.218 | 23.653 | 16.447 | 16.967 | 39.675 | 39.832 | 53.994 | 30.273 | 476.247 | 1325.988 | 1396.438 |
| `awfy-permute` | 10.377 | 9.473 | **2.115** | 1.401 | 0.255 | 0.254 | 0.219 | 0.217 | 0.776 | 0.771 | 0.512 | 3.140 | 8.037 | 14.824 | 24.844 |
| `awfy-queens` | 5.022 | 4.296 | **0.217** | 0.465 | 0.159 | 0.159 | 0.130 | 0.128 | 0.567 | 0.560 | 1.437 | 0.761 | 6.436 | 16.889 | 32.610 |
| `awfy-richards` | 43.237 | 40.015 | **8.041** | 1.679 | 0.608 | 1.011 | 0.471 | 0.470 | 1.356 | 1.364 | 6.314 | 3.337 | 24.804 | 26.267 | 54.088 |
| `awfy-sieve` | 0.122 | 0.097 | **0.097** | 0.118 | 0.092 | 0.093 | 0.082 | 0.088 | 0.298 | 0.294 | 0.428 | 0.635 | 1.933 | 5.935 | 7.452 |
| `awfy-storage` | 1.814 | 1.836 | **0.439** | 0.952 | 0.209 | 0.677 | 1.024 | 1.020 | 0.380 | 0.360 | 1.568 | 1.320 | 2.332 | 2.440 | 11.947 |
| `awfy-towers` | 40.426 | 37.651 | **7.037** | 1.886 | 0.122 | 0.122 | 0.268 | 0.268 | 1.136 | 1.134 | 2.186 | 2.111 | 15.649 | 21.477 | 35.863 |
| `clbg-binary-trees` | 1.080 | 1.020 | **0.143** | 0.382 | 0.041 | 0.066 | 0.262 | 0.261 | 0.073 | 0.072 | 0.276 | 0.323 | 0.374 | 0.781 | 2.679 |
| `clbg-fannkuch-redux` | 27.166 | 27.123 | **27.226** | 26.208 | 26.182 | 26.117 | 23.746 | 23.245 | 29.639 | 29.747 | 47.747 | 29.950 | 207.744 | 573.239 | 797.968 |
| `clbg-spectral-norm` | 0.879 | 0.875 | **0.869** | 1.782 | 1.357 | 1.378 | 1.355 | 1.357 | 15.513 | 15.547 | 2.277 | 3.419 | 33.211 | 138.383 | 208.980 |
| `game-aabb-raycast` | 1.087 | 1.022 | **0.663** | 0.827 | 0.794 | 1.222 | 1.479 | 1.294 | — | — | 4.818 | — | 19.594 | — | — |
| `game-ecs-boids` | 3.522 | 3.230 | **1.270** | 0.917 | 0.930 | 0.765 | 0.786 | 0.816 | — | — | 2.135 | — | 310.244 | — | — |
| `game-grid-astar` | 99.228 | 89.543 | **40.711** | 7.277 | 7.396 | 7.323 | 6.071 | 5.629 | 9.285 | 9.245 | 15.770 | 9.761 | 63.573 | 224.984 | 385.524 |
| `game-host-c-abi` | 3.389 | 3.077 | **1.802** | 0.334 | 0.097 | 0.097 | 0.110 | 0.109 | 0.266 | 0.264 | — | 1.226 | — | 8.651 | 15.579 |
| `game-packet-codec` | 0.420 | 0.412 | **0.411** | 0.372 | 0.377 | 0.368 | 0.311 | 0.301 | 1.235 | 1.244 | 1.672 | 1.449 | 61.262 | 66.134 | 119.308 |
| `vec3d-trs-skinning` | 5.003 | 4.705 | **2.948** | 1.811 | 1.730 | 1.585 | — | — | — | — | — | — | — | — | — |

- `*` `suites-tsfg/awfy-json`: uses `tsfg`'s zero-allocation `StringView`, whereas JS engines run the pure-JS `StringView` UTF-8 codec shim in `tests/bench/shims/ts-compat.ts`; use `suites/` below for apples-to-apples JS JSON comparisons.
- `†` `suites-tsfg/awfy-havlak.v2.aot.exe` (**pre-existing AOT `v2` codegen follow-up, zero VM/GC involvement**): passes single-shot (`16055213`) and `--gc-stress`, yet hits `0xC0000005` (`-1073741819`) under `--bench-iters`. Root cause diagnosed in `#901`: `LoopStructureGraph.createNewLoop` (`__tsfg_ub_fn_2`) leaves incoming ref `bb` (`%r9`, spilled to `%r13`) unrooted in `SF[0]` across `tsfg_rt_new_obj` (`new SimpleLoop`), so a `collectMinor()` leaves stale From-Space `%r13` written into `SF[0]+0x38`. `tsfg-aot-avx2` (`167.003 ms`), `suites/awfy-havlak` `tsfg-aot-v2` (`379.506 ms`), and all VM/Stencil modes pass cleanly.
- `‡` Post-`c329c473` CPU-0 `awfy-list` A/B (`7r x 15i, warmup=3, no-fuel`): **`1.0596 ms`** (`min=1.0581`, `max=1.0671`, `insns=2479693/2479693`, `-0.56%` vs `1.0656 ms` above). `suites-tsfg` `st <= fast` holds on `20/23` workloads (3 Tile-bypass noise ties: `awfy-bounce 0.164 vs 0.162`, `awfy-mandelbrot 23.653 vs 23.527`, `clbg-fannkuch-redux 27.226 vs 27.123 ms`).

### Pure-Interpreter HPC & Game Data-Parallel Parity (`HPC-9` / `HPC-11`, daScript `SimNode` Alignment & Near-AOT Tier-0)

Derived directly from the verified `1e5e6b0e` CPU-0 matrix above (zero additional bench runs; pure `.tbc`, `0` `PROT_EXEC` on `tsfg-vm-fast` for iOS / Console / Minigame / Wasm targets):

| Subset | `vm-fast` (`0` `PROT_EXEC`) | `vm-stencil` (Opt-in `W^X`) | `aot-v2` | `aot-avx2` | `cpp-o2-v2` | `luajit-jit` | `luajit-interp` | `vm-fast / aot-v2` | `vm-fast / aot-avx2` | `vm-fast / cpp-o2-v2` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`HPC-9` GeoMean** (9 cross-lang kernels) | **1.728 ms** | **1.486 ms** | 1.734 ms | 1.548 ms | 1.623 ms | 4.827 ms | 51.613 ms | **`0.997x`** | **`1.116x`** | **`1.065x`** |
| **`HPC-11` GeoMean** (`HPC-9` + `vec3d` + `100k ECS`) | **2.109 ms** | **1.786 ms** | 1.918 ms | 1.701 ms | — | — | — | **`1.100x`** | **`1.240x`** | — |

- **`HPC-9` kernels (`suites-tsfg`, pure `tsfg-vm-fast` vs `aot-v2` / `aot-avx2` / `cpp-o2-v2` / `v8-jit`, ms)**:
  - `awfy-sieve`: `0.097` vs `0.118 / 0.092 / 0.082 / 0.298` (`1.05x` `aot-avx2`, `1.18x` `cpp-o2-v2`)
  - `game-packet-codec`: `0.412` vs `0.372 / 0.377 / 0.311 / 1.235` (`1.11x` `aot-v2`, `3.00x` faster than `v8-jit`)
  - `game-aabb-raycast`: `1.022` (`--stencil 0.663`) vs `0.827 / 0.794 / 1.479` (`0.69x` `cpp-o2-v2`, `4.71x` faster than `luajit-jit 4.818`)
  - `clbg-fannkuch-redux`: `27.123` vs `26.208 / 26.182 / 23.746 / 29.639` (`1.03x` `aot-v2`, beats `v8-jit`)
  - `clbg-spectral-norm`: `0.875` vs `1.782 / 1.357 / 1.355 / 15.513` (`0.65x` `cpp-o2-v2`)
  - `awfy-nbody`: `11.502` vs `31.371 / 28.218 / 16.447 / 39.675` (`0.70x` `cpp-o2-v2`, `3.45x` faster than `v8-jit`)
  - `awfy-mandelbrot`: `23.527` vs `44.649 / 44.300 / 44.425 / 44.356` (`0.53x` `aot-avx2` via 64-Row `Tile-SIMD 2.0`)
  - `awfy-bounce`: `0.162` vs `0.065 / 0.045 / 0.112 / 0.341` (`2.10x` faster than `v8-jit`)
  - `game-ecs-boids`: `3.230` (`--stencil 1.270`) vs `0.917 / 0.930 / 0.786` (`3.52x` `aot-v2`; `--stencil 1.38x`)
- **Extended `HPC-11` game compute kernels**:
  - `vec3d-trs-skinning` (65,536 3D joint transforms, `vecStoreAllocs = 0`): `vm-fast 4.705 ms` (`--stencil 2.948 ms`) vs `aot-v2 1.811 ms` / `aot-avx2 1.730 ms`
  - `100k x 60f ECS SoA` (`auto` `x86_64_v3`, 6M entity updates): `vmVcol 5.693 ms` vs `aotV2 5.051 ms` (`1.127x`) / `aotAvx2 3.905 ms` (`1.458x`)
- **Why pure Tier-0 aligns with daScript & reaches AOT-level HPC throughput**: parameterized `64-Row` L1d `Tile-SIMD 2.0` (`tile-simd-match.zig` + `dispatch-tile-simd.zig`), `vregs[]` 16B third register plane + `SimNode`-style `FC_TRS_SKIN_ACCUM` macro-fusion (`dispatch-macro.zig`), and dual-ISA `vcol_*` ECS column kernels (`dispatch-simd.zig` + `ecs-fragmented-sub32 3.8438x`) eliminate per-iteration bytecode dispatch and `VecStore` allocations while preserving `@setFloatMode(.strict)` zero-FMA determinism and exact single-step `r01-t-fuel`.
- **Full-suite OOP / pointer-chasing boundary**: across all 22 workloads including graph/OOP workloads (`awfy-havlak`, `awfy-richards`, `awfy-deltablue`, `awfy-towers`, `game-grid-astar`), pure `0` `PROT_EXEC` `tsfg-vm-fast` finishes at `GM22 = 5.053 ms` (`3.46x` faster than `luajit-interp 17.503 ms`), opt-in single-pass `--stencil` (`1.476 ms` warm 23-module compile) closes the gap to `GM22 = 2.143 ms` (faster than `jsc-jit 2.633 ms`, `luajit-jit 2.838 ms`, and `daScript v0.6.5` `GM22 14.406 ms`, and `1.21x` behind corrected `v8-jit 1.768 ms`), and native `tsfg-aot-avx2` achieves `GM22 = 0.738 ms` (`0.829x` of `cpp-o2-v2 0.890 ms`, `2.40x` faster than corrected `v8-jit 1.768 ms`). See the cross-language horizontal fill section below for the complete zero-`—` matrix and `daScript v0.6.5` comparison.

### All 22 `suites` (JS-Compat) Workloads — 11 Targets (`1e5e6b0e`, CPU-0, Pure `.tbc`, ms)

| Workload | `vm-fast` | `vm-stencil` | `aot-v2` | `aot-avx2` | `quickjs` | `v8-jitless` | `lj-interp` | `v8-jit` | `jsc-jit` | `luajit-jit` | `cpp-o2-v2` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | 7.470 | **1.627** | 0.424 | 0.343 | 15.010 | 8.274 | 4.853 | 0.370 | 0.826 | 0.682 | 0.119 |
| `awfy-cd` | 5.886 | **1.960** | 1.231 | 0.405 | 15.321 | 5.220 | 3.750 | 0.419 | 0.517 | 1.738 | 0.272 |
| `awfy-deltablue` | 3.914 | **1.122** | 0.356 | 0.211 | 6.529 | 2.828 | 1.942 | 0.493 | 1.170 | 0.518 | 0.188 |
| `awfy-havlak` | 862.075 | **626.146** | 379.506 | 239.014 | 3603.758 | 952.923 | 675.686 | 126.774 | 229.691 | 354.378 | 216.122 |
| `awfy-json` | 8.569 | **2.816** | 0.745 | 0.642 | 14.077 | 6.203 | 6.427 | 1.652 | 0.782 | 0.974 | 0.655 |
| `awfy-list` | 7.421 | **1.069** | 0.461 | 0.287 | 11.698 | 4.917 | 3.425 | 0.473 | 1.244 | 1.018 | 0.218 |
| `awfy-mandelbrot` | 20.027 | **20.015** | 44.591 | 44.411 | 1014.870 | 726.963 | 230.364 | 44.289 | 44.284 | 50.067 | 45.646 |
| `awfy-nbody` | 792.093 | **200.958** | 140.715 | 133.629 | 1727.737 | 1411.573 | 477.653 | 217.170 | 34.973 | 52.410 | 16.310 |
| `awfy-permute` | 9.495 | **2.107** | 1.404 | 0.254 | 25.349 | 14.864 | 8.193 | 0.769 | 2.885 | 0.520 | 0.221 |
| `awfy-queens` | 12.079 | **3.039** | 0.749 | 0.676 | 17.377 | 9.572 | 6.898 | 0.545 | 0.759 | 1.716 | 0.130 |
| `awfy-richards` | 37.874 | **8.018** | 1.687 | 0.606 | 53.101 | 26.300 | 24.819 | 1.307 | 3.199 | 6.370 | 0.473 |
| `awfy-sieve` | 0.117 | **0.119** | 0.604 | 0.586 | 13.011 | 7.002 | 1.906 | 0.573 | 2.036 | 0.425 | 0.080 |
| `awfy-storage` | 1.836 | **0.530** | 0.961 | 0.208 | 11.838 | 2.425 | 2.219 | 0.398 | 1.341 | 1.542 | 1.028 |
| `awfy-towers` | 35.453 | **6.912** | 1.885 | 0.122 | 36.138 | 21.443 | 15.562 | 1.178 | 2.075 | 2.214 | 0.268 |
| `clbg-binary-trees` | 1.021 | **0.145** | 0.385 | 0.042 | 2.708 | 0.774 | 0.375 | 0.074 | 0.318 | 0.279 | 0.260 |
| `clbg-fannkuch-redux` | 230.399 | **226.571** | 60.462 | 59.567 | 781.520 | 581.788 | 211.815 | 29.565 | 30.249 | 47.646 | 23.791 |
| `clbg-spectral-norm` | 0.889 | **0.881** | 1.817 | 1.367 | 130.641 | 102.446 | 33.034 | 11.280 | 3.009 | 2.278 | 1.353 |
| `game-aabb-raycast` | 85.360 | **22.808** | 0.943 | 0.894 | 299.655 | 167.028 | 19.951 | 3.190 | 3.693 | 4.770 | 1.485 |
| `game-ecs-boids` | 4.021 | **2.743** | 1.214 | 1.101 | 277.356 | 169.601 | 299.982 | 2.043 | 2.593 | 2.118 | 0.790 |
| `game-ecs-boids-typed` | — | — | — | — | 134.219 | 91.978 | — | 2.051 | 1.512 | — | — |
| `game-grid-astar` | 133.416 | **115.269** | 81.691 | 78.608 | 404.586 | 252.373 | 63.807 | 9.639 | 9.671 | 16.008 | 6.084 |
| `game-host-c-abi` | 2.596 | **0.835** | 0.416 | 0.181 | 14.934 | 8.178 | — | 0.226 | 1.723 | — | 0.110 |
| `game-packet-codec` | 23.086 | **12.229** | 6.281 | 6.265 | 87.731 | 53.669 | 61.750 | 0.699 | 1.419 | 1.672 | 0.311 |

`suites` `st <= fast` holds on `21/22` workloads (single noise tie: `awfy-sieve 0.119 vs 0.117 ms`); `game-ecs-boids-typed` (JS-only variant): `quickjs 134.219`, `v8-jitless 91.978`, `v8-jit 2.051`, `jsc-jit 1.512 ms`.

### `100k x 60f` ECS SoA, `ecs-fragmented-sub32` & `cross-tier-vec-pingpong` (`1e5e6b0e`, CPU-0)

- **`100k x 60f` ECS SoA** (`5`-run medians, `-Ofast -mcpu` on both `-Mroot` and `-Mrt`, SHA-256 `1d87e2c93df113a535011d1a47b158d095156b7b6e2c5866b928dcf24d1f24b5`, `checkedDivOk=true`, `branchingFallbackOk=true`):
  - `auto` (`x86_64_v3`): `vmVcol = 5.693 ms`, `aotV2 = 5.051 ms`, `aotAvx2 = 3.905 ms` (per-run median ratios `1.182x / 1.467x`).
  - `v2` (`x86_64_v2`): `vmVcol = 7.415 ms`, `aotV2 = 4.845 ms`, `aotAvx2 = 4.275 ms` (per-run median ratios `1.511x / 1.734x`).
- **`ecs-fragmented-sub32`** (`2000` archetypes x `30` frames, `7` repeats): `integrate` `4.336` ON vs `16.667` OFF (**`3.8438x`**, `parity=true`); `branchingClamp` `75.797` ON vs `75.481` OFF (**`0.9958x`**, `parity=true`).
- **`cross-tier-vec-pingpong`** (`100000` calls): `totalCallNs = 25.127 ns`, `directAotFnNs = 11.504 ns`, **`bridgeOverheadNs = 13.623 ns`**, `tsfgValBoxings = 0`, `vecStoreAllocsSteady/Gc/Hybrid = 0/0/0`, `gcRelocations = 2`, `95%/5%` hybrid `106.2412 ms` vs full AOT `99.5352 ms` (**`1.0674x <= 1.15x`**).

### 23-Module Stencil `compile_ns` (`final-compile.json`, CPU-0)

Warm in-process `15`-run median total = **`1.476 ms`**, max = **`0.351 ms`** (`awfy-json`). Cold CLI total = **`5.757 ms`**, max = **`0.770 ms`** (`awfy-havlak`). *(Reference: Wave 3B `v10b` `3d56d339` measured `1.402 ms` total / `0.245 ms` max warm and `5.672 ms` / `0.711 ms` cold.)*

| Module | Warm Median (us) | Warm Min (us) | Warm Fns | Fast B | Cold B | Cold CLI (ms) | Cold Fns | Ops |
| :--- | ---: | ---: | :---: | ---: | ---: | ---: | :---: | ---: |
| `awfy-bounce` | 9.4 | 9.0 | 2/3 | 3024 | 452 | 0.000 | 0/0 | 153 |
| `awfy-cd` | 220.6 | 212.7 | 12/49 | 89328 | 13902 | 0.594 | 12/49 | 2069 |
| `awfy-deltablue` | 197.0 | 189.4 | 12/78 | 75008 | 11788 | 0.620 | 12/78 | 1562 |
| `awfy-havlak` | 199.9 | 193.6 | 9/40 | 63696 | 8978 | 0.770 | 10/40 | 1118 |
| `awfy-json` | 351.1 | 130.6 | 8/57 | 36336 | 6000 | 0.407 | 8/57 | 1200 |
| `awfy-list` | 26.6 | 25.8 | 8/8 | 10304 | 2564 | 0.214 | 8/8 | 139 |
| `awfy-mandelbrot` | 12.5 | 12.1 | 2/3 | 4784 | 762 | 0.000 | 0/0 | 129 |
| `awfy-nbody` | 0.0 | 0.0 | 0/2 | 0 | 0 | 0.000 | 0/0 | 372 |
| `awfy-permute` | 25.9 | 25.0 | 6/6 | 12496 | 1496 | 0.251 | 6/6 | 105 |
| `awfy-queens` | 29.3 | 28.2 | 4/4 | 14400 | 1890 | 0.234 | 4/4 | 158 |
| `awfy-richards` | 38.8 | 37.9 | 3/30 | 15344 | 1474 | 0.312 | 3/30 | 794 |
| `awfy-sieve` | 11.7 | 11.3 | 2/3 | 5344 | 352 | 0.000 | 0/0 | 89 |
| `awfy-storage` | 37.2 | 35.9 | 8/8 | 14928 | 2496 | 0.346 | 8/8 | 154 |
| `awfy-towers` | 53.1 | 51.0 | 10/10 | 23904 | 4114 | 0.310 | 10/10 | 243 |
| `clbg-binary-trees` | 23.9 | 23.1 | 5/5 | 10352 | 2020 | 0.202 | 5/5 | 107 |
| `clbg-fannkuch-redux` | 6.7 | 6.5 | 1/2 | 1024 | 16 | 0.000 | 0/0 | 149 |
| `clbg-spectral-norm` | 28.3 | 27.6 | 4/6 | 9920 | 1758 | 0.000 | 0/0 | 187 |
| `game-aabb-raycast` | 29.7 | 29.1 | 3/6 | 14016 | 2006 | 0.238 | 3/6 | 422 |
| `game-ecs-boids` | 32.6 | 31.0 | 4/6 | 13424 | 2110 | 0.296 | 4/6 | 514 |
| `game-grid-astar` | 77.1 | 71.1 | 4/5 | 30400 | 5148 | 0.375 | 4/5 | 509 |
| `game-host-c-abi` | 33.6 | 32.8 | 8/10 | 13408 | 2050 | 0.383 | 8/10 | 244 |
| `game-packet-codec` | 11.3 | 10.9 | 1/4 | 5216 | 320 | 0.000 | 0/0 | 230 |
| `vec3d-trs-skinning` | 19.7 | 18.7 | 3/3 | 7584 | 842 | 0.206 | 3/3 | 154 |

### Wave V8–V10 Progression (`suites-tsfg` & `suites`, CPU-0, ms)

| Milestone | Commit | ELF `DISPATCH_TABLE` | `suites-tsfg` `vm-fast` `GM22` | `suites-tsfg` `vm-stencil` `GM22` | `suites` `vm-stencil` `GM22` | `runtime` Tests |
| :--- | :--- | ---: | ---: | ---: | ---: | :---: |
| Review-Fix Baseline | `f9e70396` | `25,193 B` (`182`) | 14.144 | 9.577 | 13.495 | `1,986/1,986` |
| Wave 0 Hygiene & Split | `daf1e03c` | `25,734 B` (`182`) | 14.282 | 9.654 | 13.340 | `2,014/2,014` |
| Wave V8 (4-track) | `a6eb7fb4` | `25,734 B` (`182`) | 5.012 | 3.064 | 6.442 | `2,141/2,141` (+41 cached) |
| Wave V9 (3-track) | `0cfa9958` | `26,970 B`* (`182`) | 5.072 | 2.569 | 5.300 | `2,263/2,263` |
| Wave V10 (3-track) | `2c5504bd` | `26,970 B`* (`182`) | 5.128 | 2.215 | 5.043 | `2,298/2,298` |
| **Wave V10B + V10C Final** | **`1e5e6b0e` / `c329c473`** | **`25,734 B` (`182`)** | **5.054** | **2.143** | **4.863** | **`2,288/2,288`** (`1e5e6b0e`: `2,326/2,326`) |

*Historical Wave 2/3 script reported `26,970 B`; direct `llvm-objdump -t` ELF symbol sum on `c329c473` `runtime-linux-x64-fast/bin/tsfg-vm` is `25,734 B` (`182` entries, `callq=0`, `dualJmp=54`, `fma=0`, `avx=0`, `vex=0`).

---

## Cross-Language Horizontal Fill & `daScript v0.6.5` Comparison (`AMD EPYC 9754`, Windows x64, CPU-0 Pinned)

Complete apples-to-apples horizontal fill closing every missing `—` cell across the 22-workload `GM22` suite (Run 2A, replacing the `StringView` UTF-8 shim on `awfy-json` with native JS string recursive descent and adding missing JS/LuaJIT entries), clock-anchor verification against `1e5e6b0e` (Run 2B), 5 cross-language native specialty benchmarks (Run 2C), and a full 26-workload **`daScript v0.6.5` pure `SimNode` interpreter** evaluation (Run 2D).

### Tool Versions & Methodology

- **Host & Affinity**: `AMD EPYC 9754 128-Core Processor` (`x64`, Windows `10.0.26100`, 32 logical cores, 64,511 MiB RAM), exclusive single-core CPU-0 pin via `--pin-cpu 0` (`run-cross-bench.mjs`, `run-cross-specialty.mjs`, `run-dascript-bench.mjs`).
- **Toolchains**: `tsfgc 1.0.0 (windows-x86_64-msvc)` (`Zig 0.17.1` / `LLVM 22.1.8`, pure `.tbc`), `Node.js v24.18.0` (`v8-jit` & `v8-jitless`), `TypeScript 5.9.2 + Node.js v24.18.0` (`ts-v8-jit`), `Bun 1.5.0` (`jsc-jit`), `QuickJS` (`quickjs`), `LuaJIT 2.1.1795877850` (`luajit-jit` & `luajit-interp -joff`), `clang++ 22.1.6` (`-O2 -march=x86-64-v2` & `-O3 -march=native`), and **`daScript v0.6.5`** (`daslang`, Release AVX2 build with **`-DDAS_LLVM_DISABLED=ON -DDAS_TOOLS_DISABLED=OFF`**, pure `SimNode` interpreter — default `daScript` execution mode, `[sideeffects]` on benchmark entries to prevent constant folding, `-no-module-cache`).
- **Idiomatic Layout, Identical Workload**: Each language uses its native idiomatic data layout (e.g., native JS strings in `awfy-json-typed.js`, `Float32Array` / `Int32Array` in `game-aabb-raycast-typed.js`, LuaJIT FFI/table in `game-host-c-abi.lua`, native structs/SoA/arrays in `.das`) while executing identical workload math and matching deterministic 32-bit checksums (with explicit IEEE-754/FMA/f64-intermediate delta annotations where noted).
- **Sampling Protocols**: Run 2A (`suites-fill`): `7r x 15i, warmup=3, minMs=200, maxSampleMs=25000, --prefer-idiomatic-js`, `allChecksumsMatch = true`. Run 2B (`anchor`): `5r x 15i, warmup=3, minMs=200`, `allChecksumsMatch = true`. Run 2C (`specialty`): `5r`, `--pin-cpu 0`. Run 2D (`dascript`): `5r x 5i, warmup=3, --pin-cpu 0`, `26/26` `checksumOk = true`.

### Run 2B — Clock-Anchor Alignment (`1e5e6b0e` vs Current Host, `5r x 15i`, CPU-0, ms)

| Benchmark | `tsfg-vm-fast` (`1e5e6b0e` -> Run 2B) | Δ | `tsfg-vm-stencil` (`1e5e6b0e` -> Run 2B) | Δ | `cpp-o2-v2` (`1e5e6b0e` -> Run 2B) | Δ |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-deltablue` | 3.850 -> **3.855** | `+0.14%` | 0.983 -> **0.994** | `+1.13%` | 0.180 -> **0.183** | `+1.78%` |
| `awfy-nbody` | 11.502 -> **11.334** | `-1.46%` | 11.438 -> **11.314** | `-1.08%` | 16.447 -> **16.251** | `-1.19%` |
| `awfy-sieve` | 0.097 -> **0.120**\* | `+23.71%` | 0.097 -> **0.120**\* | `+23.81%` | 0.082 -> **0.079** | `-3.54%` |

\*`awfy-sieve` sub-millisecond `tsfg-vm.exe` anchor records `minMs = 0.0971 ms` (`p95 = 0.1218 ms`, `covPct = 5.73%`) on `tsfg-vm-fast` and `minMs = 0.1126 ms` (`p95 = 0.1216 ms`, `covPct = 3.66%`) on `tsfg-vm-stencil`, reflecting short `0.1 ms` scheduling/timer granularity; longer anchors (`awfy-deltablue`, `awfy-nbody`) and `cpp-o2-v2` across all 3 benchmarks align within `-3.54%` to `+1.78%`.

### Run 2A — Replacement Rows & Honest `awfy-json` Correction (`7r x 15i`, `--prefer-idiomatic-js`, CPU-0, ms)

Replacing the old `ts-compat.ts` `StringView` UTF-8 codec polyfill on `awfy-json` (`2,447.853 ms` on `v8-jit`, `20,122.835 ms` on `v8-jitless`, `54,009.632 ms` on `quickjs`, `7,493.345 ms` on `jsc-jit`) with native JS string recursive descent (`tests/bench/suites-tsfg/awfy/awfy-json-typed.js`) speeds up JS JSON parsing by **`4,167x`–`13,415x`** and corrects the `suites-tsfg` `GM22` comparison to true apples-to-apples native-string performance.

| Benchmark | Checksum | `v8-jit` | `ts-v8-jit` | `jsc-jit` | `luajit-jit` | `luajit-interp` | `v8-jitless` | `quickjs` | `cpp-o2-v2` | `cpp-o3-native` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-json` | `2022701561` | **0.476** *(was 2447.853)* | **0.485** *(was 2439.584)* | **0.559** *(was 7493.345)* | **0.930** *(was 0.988)* | **5.540** *(was 5.554)* | **4.829** *(was 20122.835)* | **11.611** *(was 54009.632)* | 0.652 | 0.650 |
| `game-aabb-raycast` | `-2001084677` | **3.152** *(was —)* | **3.180** *(was —)* | **2.924** *(was —)* | 4.786 | 19.623 | **103.442** *(was —)* | **182.618** *(was —)* | 1.479 | 1.289 |
| `game-ecs-boids` | `-1705226659` | **2.039** *(was —)* | **2.099** *(was —)* | **1.493** *(was —)* | 2.134 | 301.178 | **92.308** *(was —)* | **134.510** *(was —)* | 0.795 | 0.824 |
| `game-host-c-abi` | `-357437796` | 0.277 | 0.274 | 0.842 | **0.325** *(was —)* | **8.662** *(was —)* | 8.666 | 15.556 | 0.110 | 0.110 |

*(Raw 4-decimal medians from `suites-fill/baseline-report.json`: `awfy-json` `v8-jit 0.4758`, `ts-v8-jit 0.4852`, `jsc-jit 0.5586`, `luajit-jit 0.9296`, `luajit-interp 5.5396`, `v8-jitless 4.8286`, `quickjs 11.6110`, `cpp-o2-v2 0.6515`, `cpp-o3-native 0.6499`; `game-aabb-raycast` `v8-jit 3.1520`, `ts-v8-jit 3.1798`, `jsc-jit 2.9242`, `luajit-jit 4.7863`, `luajit-interp 19.6226`, `v8-jitless 103.4421`, `quickjs 182.6179`, `cpp-o2-v2 1.4785`, `cpp-o3-native 1.2886`; `game-ecs-boids` `v8-jit 2.0391`, `ts-v8-jit 2.0985`, `jsc-jit 1.4931`, `luajit-jit 2.1339`, `luajit-interp 301.1778`, `v8-jitless 92.3081`, `quickjs 134.5101`, `cpp-o2-v2 0.7945`, `cpp-o3-native 0.8237`; `game-host-c-abi` `v8-jit 0.2770`, `ts-v8-jit 0.2742`, `jsc-jit 0.8418`, `luajit-jit 0.3245`, `luajit-interp 8.6616`, `v8-jitless 8.6656`, `quickjs 15.5558`, `cpp-o2-v2 0.1103`, `cpp-o3-native 0.1099`.)*

**Old vs Corrected `GM22` (Programmatically Computed Across All 22 Workloads)**:

| Engine | Old `GM22` (`1e5e6b0e`, `n`) | Corrected `GM22` (Run 2A, `n=22`) | Key Comparison |
| :--- | ---: | ---: | :--- |
| `v8-jit` | 2.608 (`20`) | **1.768** (`22`) | `tsfg-aot-avx2` (`0.738 ms`) is **`2.40x` faster**; `tsfg-vm-stencil` (`2.143 ms`) trails by **`1.21x`** |
| `ts-v8-jit` | 2.584 (`20`) | **1.758** (`22`) | `tsfg-vm-stencil` (`2.143 ms`) trails by **`1.22x`** |
| `jsc-jit` | 4.416 (`20`) | **2.633** (`22`) | `tsfg-vm-stencil` (`2.143 ms`) is **`1.23x` faster** |
| `luajit-jit` | 3.157 (`21`) | **2.838** (`22`) | `tsfg-vm-stencil` (`2.143 ms`) is **`1.32x` faster** |
| `luajit-interp` | 18.126 (`21`) | **17.503** (`22`) | `tsfg-vm-fast` (`5.053 ms`) is **`3.46x` faster** |
| `v8-jitless` | 40.512 (`20`) | **30.050** (`22`) | `tsfg-vm-fast` (`5.053 ms`) is **`5.95x` faster** |
| `quickjs` | 80.227 (`20`) | **58.080** (`22`) | `tsfg-vm-fast` (`5.053 ms`) is **`11.49x` faster** |
| `cpp-o2-v2` | 0.889 (`22`) | **0.890** (`22`) | `tsfg-aot-avx2` (`0.738 ms`) is **`0.829x`** (`17.1%` faster) |
| `cpp-o3-native` | 0.908 (`22`) | **0.910** (`22`) | `tsfg-aot-avx2` (`0.738 ms`) is **`0.811x`** (`18.9%` faster) |

### Complete 22-Workload Horizontal Matrix & Category GeoMeans (Zero `—` Cells for External Engines, ms)

Rows marked `§` use the verified Run 2A replacement medians; all other rows use the verified `1e5e6b0e` CPU-0 matrix (with `daScript v0.6.5` from Run 2D + `dascript-extra.json`). `GM22` now covers all 22 workloads across every engine including `daScript v0.6.5`; `GM20` is preserved for historical `HPC-9` + `OOP-11` comparison (excluding `awfy-cd` and `awfy-havlak`). `Game (5)` covers `game-aabb-raycast`, `game-ecs-boids`, `game-grid-astar`, `game-host-c-abi`, and `game-packet-codec`; `Game (4)` excludes `game-host-c-abi`.

| Workload / Subset | `vm-norm` | `vm-fast` | `vm-stencil` | `aot-v2` | `aot-avx2` | `cpp-o2-v2` | `cpp-o3-nat` | `v8-jit` | `ts-v8-jit` | `jsc-jit` | `luajit-jit` | `lj-interp` | `v8-jitless` | `quickjs` | `daScript` (`SimNode`) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | 0.179 | 0.162 | **0.164** | 0.065 | 0.045 | 0.112 | 0.217 | 0.341 | 0.330 | 0.590 | 0.687 | 4.794 | 7.148 | 9.957 | 4.159 |
| `awfy-cd` | 5.544 | 5.306 | **1.629** | 0.814 | 0.223 | 0.271 | 0.273 | 0.573 | 0.543 | 0.690 | 1.752 | 3.515 | 5.046 | 14.862 | 2.529 |
| `awfy-deltablue` | 4.126 | 3.850 | **0.983** | 0.356 | 0.210 | 0.180 | 0.181 | 0.543 | 0.537 | 1.054 | 0.522 | 1.942 | 2.809 | 6.498 | 1.636 |
| `awfy-havlak`† | 779.951 | 721.499 | **511.128** | ERR† | 167.003 | 215.553 | 212.602 | 124.474 | 125.562 | 149.875 | 341.562 | 690.656 | 901.266 | 3167.121 | 433.139 |
| `awfy-json`§ | 6.544 | 6.224 | **5.193** | 0.700 | 0.587 | 0.652 | 0.650 | 0.476 | 0.485 | 0.559 | 0.930 | 5.540 | 4.829 | 11.611 | 146.077 |
| `awfy-list`‡ | 8.312 | 7.557 | **1.066** | 0.461 | 0.287 | 0.219 | 0.222 | 0.476 | 0.476 | 1.524 | 1.005 | 3.505 | 4.950 | 11.719 | 4.605 |
| `awfy-mandelbrot` | 23.398 | 23.527 | **23.653** | 44.649 | 44.300 | 44.425 | 43.788 | 44.356 | 44.366 | 44.131 | 47.911 | 229.217 | 721.052 | 1012.263 | 314.965 |
| `awfy-nbody` | 11.107 | 11.502 | **11.438** | 31.371 | 28.218 | 16.447 | 16.967 | 39.675 | 39.832 | 30.273 | 53.994 | 476.247 | 1325.988 | 1396.438 | 337.245 |
| `awfy-permute` | 10.377 | 9.473 | **2.115** | 1.401 | 0.255 | 0.219 | 0.217 | 0.776 | 0.771 | 3.140 | 0.512 | 8.037 | 14.824 | 24.844 | 7.843 |
| `awfy-queens` | 5.022 | 4.296 | **0.217** | 0.465 | 0.159 | 0.130 | 0.128 | 0.567 | 0.560 | 0.761 | 1.437 | 6.436 | 16.889 | 32.610 | 3.942 |
| `awfy-richards` | 43.237 | 40.015 | **8.041** | 1.679 | 0.608 | 0.471 | 0.470 | 1.356 | 1.364 | 3.337 | 6.314 | 24.804 | 26.267 | 54.088 | 22.979 |
| `awfy-sieve` | 0.122 | 0.097 | **0.097** | 0.118 | 0.092 | 0.082 | 0.088 | 0.298 | 0.294 | 0.635 | 0.428 | 1.933 | 5.935 | 7.452 | 2.265 |
| `awfy-storage` | 1.814 | 1.836 | **0.439** | 0.952 | 0.209 | 1.024 | 1.020 | 0.380 | 0.360 | 1.320 | 1.568 | 2.332 | 2.440 | 11.947 | 0.900 |
| `awfy-towers` | 40.426 | 37.651 | **7.037** | 1.886 | 0.122 | 0.268 | 0.268 | 1.136 | 1.134 | 2.111 | 2.186 | 15.649 | 21.477 | 35.863 | 13.237 |
| `clbg-binary-trees` | 1.080 | 1.020 | **0.143** | 0.382 | 0.041 | 0.262 | 0.261 | 0.073 | 0.072 | 0.323 | 0.276 | 0.374 | 0.781 | 2.679 | 0.290 |
| `clbg-fannkuch-redux` | 27.166 | 27.123 | **27.226** | 26.208 | 26.182 | 23.746 | 23.245 | 29.639 | 29.747 | 29.950 | 47.747 | 207.744 | 573.239 | 797.968 | 274.804 |
| `clbg-spectral-norm` | 0.879 | 0.875 | **0.869** | 1.782 | 1.357 | 1.355 | 1.357 | 15.513 | 15.547 | 3.419 | 2.277 | 33.211 | 138.383 | 208.980 | 35.896 |
| `game-aabb-raycast`§ | 1.087 | 1.022 | **0.663** | 0.827 | 0.794 | 1.479 | 1.289 | 3.152 | 3.180 | 2.924 | 4.786 | 19.623 | 103.442 | 182.618 | 23.091 |
| `game-ecs-boids`§ | 3.522 | 3.230 | **1.270** | 0.917 | 0.930 | 0.795 | 0.824 | 2.039 | 2.099 | 1.493 | 2.134 | 301.178 | 92.308 | 134.510 | 20.662 |
| `game-grid-astar` | 99.228 | 89.543 | **40.711** | 7.277 | 7.396 | 6.071 | 5.629 | 9.285 | 9.245 | 9.761 | 15.770 | 63.573 | 224.984 | 385.524 | 90.459 |
| `game-host-c-abi`§ | 3.389 | 3.077 | **1.802** | 0.334 | 0.097 | 0.110 | 0.110 | 0.277 | 0.274 | 0.842 | 0.325 | 8.662 | 8.666 | 15.556 | 2.172 |
| `game-packet-codec` | 0.420 | 0.412 | **0.411** | 0.372 | 0.377 | 0.311 | 0.301 | 1.235 | 1.244 | 1.449 | 1.672 | 61.262 | 66.134 | 119.308 | 11.235 |
| **`GM22` (22)** | **5.395** | **5.053** | **2.143** | 1.164 (21) | **0.738** | 0.890 | 0.910 | 1.768 | 1.758 | 2.633 | 2.838 | 17.503 | 30.050 | 58.080 | **14.406** |
| **`GM21` (21)** | 5.516 | 5.174 | **2.160** | 1.239 (20) | **0.813** | 0.983 | 1.006 | 1.931 | 1.920 | 2.780 | 3.147 | 18.099 | 31.883 | 61.840 | **15.764** |
| **`GM23` (+`vec3d`)** | 5.377 | 5.038 | **2.173** | 1.187 (22) | **0.766** | 0.890 (22) | 0.910 (22) | 1.768 (22) | 1.758 (22) | 2.633 (22) | 2.838 (22) | 17.503 (22) | 30.050 (22) | 58.080 (22) | **14.184** |
| **`AWFY Micro` (9)** | 3.837 | 3.554 | **1.231** | 1.216 | **0.487** | 0.609 | 0.660 | 1.362 | 1.345 | 2.581 | 2.317 | 12.352 | 23.992 | 42.225 | 10.605 |
| **`AWFY Macro` (5)** | 21.909 | 20.557 | **8.068** | 0.764 (4) | **1.228** | 1.264 | 1.263 | 1.903 | 1.892 | 2.895 | 4.494 | 14.531 | 17.455 | 45.363 | **22.691** |
| **`CLBG` (3)** | 2.954 | 2.893 | **1.501** | 2.613 | **1.134** | 2.035 | 2.019 | 3.226 | 3.217 | 3.210 | 3.107 | 13.716 | 39.569 | 76.446 | 14.196 |
| **`Game` (4 / 5)** | 3.554 / 3.520 | 3.322 / 3.271 | **1.937 / 1.910** | 1.197 / 0.927 | **1.198 / 0.725** | 1.220 / 0.755 | 1.158 / 0.723 | 2.930 / 1.828 | 2.960 / 1.839 | 2.803 / 2.204 | 4.051 / 2.445 | 69.265 / 45.701 | 109.176 / 65.775 | 183.339 / 111.939 | 26.388 / 16.014 |
| **`HPC-9` (9)** | 1.819 | **1.728** | **1.486** | 1.734 | 1.548 | 1.625 | 1.736 | 4.427 | 4.431 | 4.096 | 4.823 | 51.452 | 108.196 | 154.873 | **33.484** |
| **`HPC-11` (11)** | — | **2.109** | **1.786** | 1.918 | **1.701** | 1.569 | 1.562 | 5.635 | — | 4.890 | 5.679 | 87.010 | 153.754 | 219.564 | **36.842** |
| **`OOP-11` (11)** | 8.334 | **7.711** | **1.802** | 0.868 | **0.274** | 0.368 | 0.364 | 0.628 | 0.623 | 1.434 | 1.243 | 6.001 | 9.095 | 20.486 | **6.211** |
| **`GM20` (20)** | 4.201 | **3.934** | **1.652** | 1.185 | **0.597** | 0.718 | 0.736 | 1.512 | 1.506 | 2.300 | 2.288 | 15.782 | 27.717 | 50.909 | **13.256** |

*Note on `HPC-11`: `tsfg` cells use `1e5e6b0e` `vec3d-trs-skinning` (`vm-fast 4.705 / vm-stencil 2.948 / aot-v2 1.811 / aot-avx2 1.730`) + `100k x 60f ECS SoA` (`auto`: `vmVcol 5.693 / aotV2 5.051 / aotAvx2 3.905`). Substituting Run 2C `vec3d` + `tsfg-s10-harness` (`4.673 / 6.945`) gives `tsfg-vm-fast HPC-11 = 2.146 ms`. External engines use Run 2C `vec3d-trs-skinning` and `ecs-100k-soa` medians directly.*

### Run 2C — 5 Cross-Language Specialty Benchmarks (`5r`, CPU-0)

#### 1. `vec3d-trs-skinning` (64 steps × 1,024 joints = 65,536 3D TRS transforms, canonical `chk = 1023377803`)

| Engine | Median (ms) | Checksum | Canonical / Notes |
| :--- | ---: | ---: | :--- |
| `cpp-o3-native` | **0.490** (`0.4895`) | `1023377803` | Exact match |
| `cpp-o2-v2` | **0.666** (`0.6661`) | `1023377803` | Exact match |
| **`tsfg-aot-avx2`** | **1.712** (`1.7115`) | `1023377803` | Exact match, `gcAllocs = 0` |
| **`tsfg-aot-v2`** | **1.832** (`1.8318`) | `1023377803` | Exact match, `gcAllocs = 0` |
| **`tsfg-vm-stencil`** | **2.902** (`2.9018`) | `1023377803` | Exact match, `gcAllocs = 0` |
| **`tsfg-vm-fast`** | **4.673** (`4.6725`) | `1023377803` | Exact match, `gcAllocs = 0` |
| `jsc-jit` | 6.434 (`6.4337`) | `1023377803` | Exact match |
| `luajit-jit` | 6.507 (`6.5073`) | `-73418614` | Δ vs `1023377803` (`f64` intermediate / FMA contraction) |
| `daScript v0.6.5` (`SimNode`) | 10.075 (`10.0746`) | `-73418614` | Δ vs `1023377803` (`dag_vecMath` `v_mat44_mul`/`v_madd` FMA; steps 1–16 exact, step 32 differs by 1 LSB) |
| `v8-jit` | 10.353 (`10.3529`) | `1023377803` | Exact match |
| `v8-jitless` | 433.453 (`433.4531`) | `1023377803` | Exact match |
| `luajit-interp` | 448.769 (`448.7691`) | `-73418614` | Δ vs `1023377803` (`f64` intermediate / FMA contraction) |
| `quickjs` | 709.753 (`709.7528`) | `1023377803` | Exact match |

#### 2. `ecs-100k-soa` (100,000 entities × 60 frames = 6M updates, canonical `chk = -1063894641`)

| Engine | Median (ms) | Checksum | Canonical / Notes |
| :--- | ---: | ---: | :--- |
| `cpp-o3-native` | **1.933** (`1.9328`) | `57074825` | Δ vs `-1063894641` (FMA / `f64` intermediate on entity-0 triplet) |
| `cpp-o2-v2` | **2.701** (`2.7013`) | `-1063894641` | Exact match |
| **`tsfg-s10-harness` (`aotAvx2`)** | **4.725** (`1e5e6b0e`: `3.905`) | `-1063894641` | Exact match, SHA-256 `1d87e2c9...24b5`, `checkedDivOk=true`, `branchingFallbackOk=true` |
| **`tsfg-s10-harness` (`aotV2`)** | **5.450** (`1e5e6b0e`: `5.051`) | `-1063894641` | Exact match, SHA-256 `1d87e2c9...24b5` |
| **`tsfg-s10-harness` (`vmVcol`)** | **6.945** (`1e5e6b0e`: `5.693`) | `-1063894641` | Exact match, SHA-256 `1d87e2c9...24b5` |
| `jsc-jit` | 18.330 (`18.3303`) | `-1063894641` | Exact match |
| `luajit-jit` (`ffi`) | 21.547 (`21.5466`) | `57074825` | Δ vs `-1063894641` (FMA / `f64` intermediate on entity-0 triplet) |
| `luajit-tbl-f64-jit` (pure `f64` table) | 25.898 (`25.8981`) | `-1852564285` | Pure `f64` Lua table delta |
| `v8-jit` (`Float32Array`) | 26.940 (`26.9403`) | `-1063894641` | Exact match |
| `daScript v0.6.5` (`SimNode`) | 318.483 (`318.4832`) | `-1063894641` | Exact match |
| `v8-jitless` | 1,288.966 (`1288.9657`) | `-1063894641` | Exact match |
| `quickjs` | 1,571.454 (`1571.4540`) | `-1063894641` | Exact match |
| `luajit-interp` (`ffi`) | 1,908.321 (`1908.3213`) | `57074825` | Δ vs `-1063894641` (FMA / `f64` intermediate on entity-0 triplet) |

#### 3. `host-vec4-pingpong` (100,000 host boundary calls, canonical `chk = 25734863`)

| Engine | Total (ms) | `ns/call` | Mechanism |
| :--- | ---: | ---: | :--- |
| `cpp-o2-v2` | **1.003** (`1.0034`) | **10.034** | `direct-dll-fnptr` |
| `cpp-o3-native` | **1.004** (`1.0042`) | **10.042** | `direct-dll-fnptr` |
| `luajit-jit` | **1.013** (`1.0128`) | **10.128** | `luajit-ffi-dlopen` |
| `v8-jit` | 1.532 (`1.5324`) | 15.324 | `js-callback-fallback (node_api.h unavailable)` |
| `jsc-jit` | 1.681 (`1.6812`) | 16.812 | `bun-ffi-dlopen` |
| **`tsfg-cross-tier`** | — | **25.353** (`directAotFnNs 10.811`, `bridgeOverheadNs 14.542`) | `tsfg-unboxed-vm-aot-pingpong` (`95%/5%`: `106.3592` vs `101.2128 ms`, **`1.0508x`**) |
| `luajit-interp` | 15.591 (`15.5909`) | 155.909 | `luajit-ffi-dlopen` |
| `v8-jitless` | 94.224 (`94.2239`) | 942.239 | `js-callback-fallback (node_api.h unavailable)` |

*Mechanism note: `node_api.h` is not installed on this Windows host, so Node `v8-jit`/`v8-jitless` execute `js-callback-fallback` rather than a native N-API DLL addon, while Bun executes real `bun:ffi` `dlopen` (`bun-ffi-dlopen`) and LuaJIT executes real `ffi.load` (`luajit-ffi-dlopen`).*

#### 4. `spatial-grid-100k` (100,000 points in `256×256`, `cellSize=4.0`, counting-sort rebuild + 1,000 `queryRadius(12.0)`, all `661683` hits)

| Engine | Rebuild (ms) | Query (ms) | Total (ms) | Deduplication Strategy |
| :--- | ---: | ---: | ---: | :--- |
| `jsc-jit` | 0.842 | **12.632** | **13.474** | `sort+unique` |
| `luajit-jit` | 0.836 | **15.442** | **16.278** | `O(1) seen_stamp` |
| `cpp-o3-native` | **0.669** | 31.089 | 31.759 | `sort+unique` |
| `cpp-o2-v2` | 0.718 | 31.262 | 31.980 | `sort+unique` |
| **`tsfg-runtime-releasefast`** | 1.200 | 32.849 | **34.048** | Native `rt.ecs.spatial_grid` (`SpatialGrid2D`) |
| `v8-jit` | 1.690 | 35.275 | 36.965 | `sort+unique` |
| `daScript v0.6.5` (`SimNode`) | — | — | **96.182** | `O(1) seen_stamp` |
| `luajit-interp` | 85.477 | 235.774 | 321.251 | `O(1) seen_stamp` |
| `v8-jitless` | 45.812 | 295.742 | 341.554 | `sort+unique` |
| `quickjs` | 68.670 | 473.963 | 542.633 | `sort+unique` |

*Dedup note: C++ (`spatial-grid-ref.cpp`) and JS (`spatial-grid-ref.mjs`) deduplicate candidate hits via `sort+unique`, whereas LuaJIT (`spatial-grid-ref.lua`) and `daScript` (`spatial-grid-100k.das`) use an `O(1) seen_stamp` epoch array; all 10 engines return exact `661,683` unique hits.*

#### 5. `snapshot-cow-100k` (100,000 entities × 600 frames, ring cap `64`, all `chk = -3702784`)

| Engine | Primary Snapshot Mode Total (ms) | `us/frame` | CoW 4,096-Page Total (ms) | `us/frame` |
| :--- | ---: | ---: | ---: | ---: |
| **`tsfg-runtime-releasefast`** | **0.024** (`pureCow`, `restoreOk=true`) / **0.486** (`cow1Chunk`) | **0.039** / **0.810** | 10.992 (`cow4096Page`) | 18.320 |
| `cpp-o2-v2` | 37.699 (`fullCopy`) | 62.832 | **4.616** | **7.693** |
| `cpp-o3-native` | 37.623 (`fullCopy`) | 62.705 | 6.508 | 10.847 |
| `luajit-jit` | 40.230 (`fullCopy`) | 67.051 | 19.234 | 32.056 |
| `daScript v0.6.5` (`SimNode`) | 73.524 (`fullCopy`) | 122.539 | 95.462 | 159.103 |
| `jsc-jit` | 180.867 (`fullCopy`) | 301.445 | 45.773 | 76.287 |
| `v8-jit` | 257.700 (`fullCopy`) | 429.500 | 33.904 | 56.507 |
| `v8-jitless` | 631.508 (`fullCopy`) | 1,052.514 | 396.762 | 661.269 |
| `quickjs` | 719.575 (`fullCopy`) | 1,199.292 | 475.818 | 793.031 |
| `luajit-interp` | 1,832.151 (`fullCopy`) | 3,053.586 | 1,734.572 | 2,890.954 |

*`daScript` note: `fullCopy` uses a single C `memcpy` (`1.6 MB/frame`), whereas `cow4096Page` maintains per-page ref-counts (`25` pages/frame) plus `new`/`delete` inside the pure `SimNode` interpreter.*

### Run 2D — `daScript v0.6.5` Pure `SimNode` Interpreter (Full 26 Workloads, `5r x 5i, warmup=3`, CPU-0)

Built in Release AVX2 mode with `-DDAS_LLVM_DISABLED=ON -DDAS_TOOLS_DISABLED=OFF` (`daslang` pure `SimNode` interpreter, `-no-module-cache`, `[sideeffects]` on benchmark entries). Ratios are `daScript / target` (values `> 1.00x` mean `tsfg` / `cpp` is faster).

| Workload | Group | `daScript` (ms) | Checksum | vs `vm-fast` | vs `vm-stencil` | vs `aot-avx2` | vs `cpp-o2-v2` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-sieve` | `hpc9` | 2.265 (`2.2648`) | `6690` | `23.35x` | `23.35x` | `24.62x` | `27.62x` |
| `game-packet-codec` | `hpc9` | 11.235 (`11.2350`) | `1033396843` | `27.27x` | `27.34x` | `29.80x` | `36.13x` |
| `game-aabb-raycast` | `hpc9` | 23.091 (`23.0910`) | `-2001084677` | `22.59x` | `34.83x` | `29.08x` | `15.62x` |
| `clbg-fannkuch-redux` | `hpc9` | 274.804 (`274.8042`) | `8629030` | `10.13x` | `10.09x` | `10.50x` | `11.57x` |
| `clbg-spectral-norm` | `hpc9` | 35.896 (`35.8958`) | `127422287` | `41.02x` | `41.31x` | `26.45x` | `26.49x` |
| `awfy-nbody` | `hpc9` | 337.245 (`337.2450`) | `-169085989` | `29.32x` | `29.48x` | `11.95x` | `20.50x` |
| `awfy-mandelbrot` | `hpc9` | 314.965 (`314.9646`) | `191` | `13.39x` | `13.32x` | `7.11x` | `7.09x` |
| `awfy-bounce` | `hpc9` | 4.159 (`4.1590`) | `13310` | `25.67x` | `25.36x` | `92.42x` | `37.13x` |
| `game-ecs-boids` | `hpc9` | 20.662 (`20.6624`) | `-1705226659` | `6.40x` | `16.27x` | `22.22x` | `26.01x` |
| `vec3d-trs-skinning`* | `hpc11` | 10.075 (`10.0746`) | `-73418614`* | `2.14x` | `3.42x` | `5.82x` | `15.12x` |
| `ecs-100k-soa` | `hpc11` | 318.483 (`318.4832`) | `-1063894641` | `55.94x` | `55.94x` | `81.56x` | `117.90x` |
| `spatial-grid-100k` | `specialty` | 96.182 (`96.1818`) | `661683` | `2.82x`† | `2.82x`† | `2.82x`† | `3.01x` |
| `awfy-queens` | `oop` | 3.942 (`3.9416`) | `10` | `0.92x` | `18.16x` | `24.79x` | `30.32x` |
| `awfy-permute` | `oop` | 7.843 (`7.8426`) | `86600` | `0.83x` | `3.71x` | `30.76x` | `35.81x` |
| `awfy-towers` | `oop` | 13.237 (`13.2368`) | `81910` | `0.35x` | `1.88x` | `108.50x` | `49.39x` |
| `awfy-list` | `oop` | 4.605 (`4.6050`) | `100` | `0.61x` | `4.32x` | `16.05x` | `21.03x` |
| `awfy-storage` | `oop` | 0.900 (`0.9002`) | `5461` | `0.49x` | `2.05x` | `4.31x` | `0.88x` |
| `clbg-binary-trees` | `oop` | 0.290 (`0.2900`) | `4398` | `0.28x` | `2.03x` | `7.07x` | `1.11x` |
| `game-grid-astar` | `oop` | 90.459 (`90.4586`) | `1952325420` | `1.01x` | `2.22x` | `12.23x` | `14.90x` |
| `awfy-deltablue` | `oop` | 1.636 (`1.6358`) | `227449` | `0.42x` | `1.66x` | `7.79x` | `9.09x` |
| `awfy-richards` | `oop` | 22.979 (`22.9788`) | `729923` | `0.57x` | `2.86x` | `37.79x` | `48.79x` |
| `awfy-json` | `oop` | 146.077 (`146.0770`) | `2022701561` | `23.47x` | `28.13x` | `248.85x` | `224.22x` |
| `game-host-c-abi` | `oop` | 2.172 (`2.1722`) | `-357437796` | `0.71x` | `1.21x` | `22.39x` | `19.69x` |
| `awfy-cd` | `oop` | 2.529 (`2.5292`) | `42` | `0.48x` | `1.55x` | `11.34x` | `9.33x` |
| `awfy-havlak` | `oop` | 433.139 (`433.1390`) | `16055213` | `0.60x` | `0.85x` | `2.59x` | `2.01x` |
| `snapshot-cow-100k`‡ | `specialty` | 95.462 (`cow4096Page`, `full 73.524`) | `-3702784` | `8.68x`‡ | `8.68x`‡ | `8.68x`‡ | `20.68x`‡ |
| **GeoMean `HPC-9`** | `9` | **33.484** | `9/9 OK` | **`19.38x`** | **`22.54x`** | **`21.63x`** | **`20.61x`** |
| **GeoMean `HPC-11`** | `11` | **36.842** | `10/11` + FMA* | **`17.47x`** | **`20.63x`** | **`21.66x`** | — |
| **GeoMean `OOP-11`** | `11` | **6.211** | `11/11 OK` | **`0.81x`** | **`3.45x`** | **`22.67x`** | **`16.88x`** |
| **GeoMean `OOP-13`** | `13` | **8.035** | `13/13 OK` | **`0.76x`** | **`2.91x`** | **`18.19x`** | **`13.69x`** |
| **GeoMean `GM20`** | `20` | **13.256** | `20/20 OK` | **`3.37x`** | **`8.02x`** | **`22.20x`** | **`18.46x`** |
| **GeoMean `GM22`** | `22` | **14.406** | `22/22 OK` | **`2.85x`** | **`6.72x`** | **`19.52x`** | **`16.19x`** |

- `*` `vec3d-trs-skinning` checksum `-73418614`: `daScript` native `dag_vecMath` `v_mat44_mul`/`v_madd` FMA produces 1-LSB drift versus strict scalar non-FMA `1023377803` (steps `1, 2, 8, 16` match bit-for-bit; step `32` differs by 1 LSB).
- `†` `spatial-grid-100k` compares against `tsfg-runtime-releasefast` (`34.048 ms`); `vec3d-trs-skinning` and `ecs-100k-soa` compare against `1e5e6b0e` (`4.705 / 2.948 / 1.730 ms` and `5.693 / 5.693 / 3.905 ms`).
- `‡` `snapshot-cow-100k` compares `cow4096Page` (`95.4620 ms`) against `tsfg-runtime-releasefast` (`10.9921 ms`; `pureCow = 0.0235 ms`, `cow1Chunk = 0.4860 ms`) and `cpp-o2-v2` (`4.6160 ms`).
