<!-- SPDX-License-Identifier: MIT -->

# Round 16 Progress

- **Base commit**: `f864b3fdd2579b908a31e6238bfc18129a369c8e`
- **Checked-`toF32` hotfix**: `bcfa66de342c49f98001cf23ffcb802b0593e530` (pushed to `origin/dev`)
- **Wave 1 merged HEAD (Tracks A + C + B)**: `1c2a7be8e5dc469f9d54c7913375c153750a6b7e` (pushed to `origin/dev`)
- **Wave 1a merged HEAD (Track D Win64 Tier-6 unlock)**: `c10f96b65546d36a143644930bd8e238613816b5` (`1,187/1,187` Zig tests, `.windows` comptime assertions active)
- **Wave 2a merged HEAD (Track B + Track A passes)**: `c536b1d550126a5cdba243a1913f0e17a9f27aef` (docs `0842551f`)
- **Wave 1b+2 merged HEAD (Track C)**: `39f521c1c385a13f9b4529837cf364d6c04312dd` (`1,199/1,199` Zig tests, 0 leaks, pushed to `origin/dev`)
- **Wave 2b (C) + Win64 stack**: `0fceae213808fa324fe3b4a692ac19463c64baf6` (docs `dbe66a95`)
- **Wave 3 merged HEAD (A+B+C+D)**: `2a05680e88681f13ee5d185ec7b766120acc64d5` (docs `3f9f6bc3`)
- **Wave 4a (D+B)**: `08d67fc816bb562e96501d62190b0982db12c26a` (Game `0.96x`, CLBG `0.90x`, Overall `1.088 ms / 1.22x`)
- **Wave 4c (C)**: `253635ac3ab72bd1e9be5294b8a9c3fcf0bfd544` (`1,211/1,211` Zig tests)
- **Wave 4 FULL (A+B+C+D)**: `a85c78253aa48878acf4daed9ea39ca3bf98744f` (`1,211/1,211` Zig tests, `22/22` 4-profile gates, **`aotTotal: 0`**, pushed to `origin/dev`)
- **Wave 5a (A+B+C+D4c)**: `0cbe586cdc6d81101abed2e00498f8e70579c557` (`0.962 ms / 1.082x` despite `dead-tag` regression on `towers`/`permute`/`queens`; Macro dropped `1.26x -> 1.18x`, Game `0.94x`, CLBG `0.65x`, `list 0.299`, `cd 0.289`, `bounce 0.191`, `astar 7.313`, `fannkuch 26.135`; `22/22` 4-profile gates, `22/22` `Idio <= Orig`, `20/20` opt-goals `aotTotal: 0`)
- **Wave 5b (B `dead-tag` fix)**: `ceee75368f4a0a43ba0ca9428878752a59322d65` (pushed to `origin/dev`; restores `.sfr`/`.nofuel`/`.rf` on `awfy-towers 27,711 B`, `awfy-permute 23,628 B`, `awfy-queens 23,836 B`)
- **Wave 5b FULL (`ceee7536` + Track D `61841afe`)**: `0e0d5b5dc3e6fd01c16d3d45bf85790548eb4dd7` (**SURPASSES live `clang++ 22.1.6 -O2`!** Best **`0.845 ms / 0.886 ms = 0.954x`**)
- **Wave 6 FULL (`A+B+C+D`)**: `25cec73efcd40141fddad3678b97fcff1188d595` (`1,211/1,211` Zig tests, `0` leaks, `22/22` 4-profile gates, `22/22` `Idio <= Orig`, `20/20` opt-goals `aotTotal: 0`, Redlines 1–5 PASS; **Best `0.746 ms / 0.888 ms = 0.840x`**, **`avx2` alone `0.772 ms = 0.870x`**, **`fastmath` alone `0.876 ms = 0.986x`**, **3/4 categories beat C++**: CLBG `0.560x`, Micro `0.787x`, Game `0.917x`, Macro `1.101x`; `11/22` wins/ties, `3/22` `> 1.35x`)
- **Wave 6b (B `awfy-list` TRE)**: `8cdd866e7b250f394e1a3713730f79f78a469c72` (pushed to `origin/dev`; `awfy-list 0.289 ms / 1.32x`)
- **Wave 7 FINAL (`ALL 22 <= 1.311x`, ARCHIVED)**: `f7b6b03eb7bd71d1c9c5ff1fd038520b1039663f` (`2b893226` -> `fa1704e9`, `c2bf473f` -> `572461d7`, `56484da7` -> `73946b49`, `ad06bb13` -> `49b18196`, `a12d9bec` -> `f7b6b03e`; **`0.727 ms / 0.886 ms = 0.820x`**, strict-chk **`0.825x`**, `avx2` alone **`0.850x`**, `0/22 > 1.35x`, max **`1.311x`**, `11/22` wins/ties, `1,211/1,211` Zig tests, `22/22` 4-profile gates, `22/22` `--gc-stress`, `22/22` `Idio <= Orig`, `20/20` opt-goals `aotTotal: 0`, Redlines 1–5 PASS).
- **Review & Fix (`f864b3fd...87cf7501` on `dev`)**: `1,217/1,217` Zig tests (`0` leaks), `38/38` E2E test files PASS (5 affected suites re-verified `19/19`), `22/22` 4-profile gates (`FMA=0`, `0` `CompactObj8` `0x98`), `24/24` `--gc-stress` PASS, `22/22` `Idio <= Orig (+10%)` on both `tsfg-aot-v2` and `tsfg-aot-avx2`, `20/20` opt-goals (`aotTotal: 0`, `vmTotal: 45`), **Strict-Checksum Best `0.741 ms / 0.882 ms = 0.841x`** (`avx2` alone **`0.867x`**, opt-in `fm` incl. `mandelbrot` `chk=-1`: `0.836x`), **`0/22 > 1.35x`** (worst `awfy-havlak 1.309x`, `awfy-list 1.307x`, `awfy-richards 1.304x`), `10/22` wins/ties, Redlines 1–5 PASS.
- **17-Target Cross-Language Refresh (`87cf7501`, CPU-0 Pinned)**: Live 17-target rerun (`tsfg-vm`, `tsfg-aot`, `QuickJS`, `V8 --jitless`, `LuaJIT -joff`, `LuaJIT JIT`, `V8 JIT`, `tsc + V8`, `Bun JSC`, `clang++ -O2`/`-O3`) verified `22/22` strict checksums across 16 strict targets (`AOT Strict Best 0.741 ms = 0.833x C++ O2 / 0.816x C++ O3 / 4.09x vs LuaJIT JIT / 2.68x vs V8 JIT / 4.39x vs Bun JSC`; `VM Fast 27.21 ms = 2.27x vs QuickJS / 1.14x vs V8 --jitless / 2.32x vs LuaJIT -joff` Game). Published in `docs/benchmarks.md`.
- **Current status**: **COMPLETE, REVIEWED & FIXED, ARCHIVED** under `docs/plans/archive/2026-12-aot-r16-surpass-cpp/`.

## Commit & Gate Log

| Stage | Commit | Scope | Zig Tests | Opt-Goals (AOT / VM) | Overall Best (ms) | Live C++ O2 (ms) | Best / C++ | Notes |
| :--- | :--- | :--- | :--- | :--- | ---: | ---: | ---: | :--- |
| Baseline (Win64 pre-Wave-1a) | `bcfa66de` | `f864b3fd` + `aot-cast-arith.cpp:366-367` fix | `1,161/1,161` | `479 / 45` | `10.502` | `0.914` | `11.49x` | 22/22 MLIR verify pass; `mandelbrot` fastmath checksum `-1` and 5/22 `Idio <= Orig` fail prior to Wave 1a |
| Wave 1 (A+C+B) | `1c2a7be8` | `1ee6aed9` + `18950591` + `1d05d215` | `1,187/1,187` | pending Wave 1a | pending Wave 1a | pending Wave 1a | pending Wave 1a | Redlines 1-4 PASS; pushed to `origin/dev` |
| Round 16a (Wave 1a Win64 Tier-6) | `c10f96b6` (`f49e521b`) | Win64 Tier-6 unlock + `dirC8`/`probe.vchk`/`fp-contract=off` | `1,187/1,187` | `1 / 45` | `1.295` | `0.884` | `1.47x` | `22/22` `Idio <= Orig (+10%)` PASS; `20/20` `--assert-opt-goals` PASS; CLBG beats C++ (`0.96x`); `mandelbrot` checksum `191` restored |
| Wave 2a (B+A) | `0842551f` (`c536b1d5`) | `9d447620` + `eea48441` | `1,187/1,187` | `1 / 45` | `1.291` | `0.900` | `1.43x` | `22/22` `Idio <= Orig (+10%)` PASS; `20/20` `--assert-opt-goals` PASS; `FMA=0`; `deltablue` `0.303`, `richards` `1.537`, `cd` `0.464`, `json` `0.677` (`1.01x`) |
| Wave 1b+2 (C) | `39f521c1` | `a3f172f6` (`ext_c8_ids`, SIMD strings, `min_cap=4`) | `1,199/1,199` | — | — | — | — | Redlines 1-4 PASS; pushed to `origin/dev` |
| Wave 2b (B+A) | `3345e7d3` | `234f0ef1` + `4854179f` (post-SROA inliner, TBAA, RegionArena/Perceus) | `1,199/1,199` | `1 / 45` | `1.268` | `0.895` | `1.42x` | Macro `1.50x`, `havlak 256.0 (1.08x)`, `json 0.667 (1.00x)`, `richards 1.204 (2.58x)`, `deltablue 0.277 (1.58x)`; `clbg-binary-trees` jittered `0.142` vs `orig 0.125` |
| Wave 2b (C) + Win64 stack | `0fceae21` (`dc60ed11`) | `1d915373` (SwissTable multi-probe, `min_cap=10`) + `/STACK:8388608` | `1,199/1,199` | `1 / 45` | `1.271` | `0.890` | `1.43x` | `22/22` `Idio <= Orig (+10%)` PASS; CLBG `0.95x`, `json 0.650 (0.99x!)`, `havlak v2 255.7 (1.11x)`, `binary-trees 0.48x`, `storage 0.67x`, `raycast 0.54x`, `mandelbrot 0.88x`, `host-c-abi 1.00x`; `dev-hotreload` `0xC00000FD` resolved |
| Wave 3 (A+B+C+D) | `2a05680e` | `79f8b2b4` + `8387d161` + `a9cf3614` + `3087e4c0` | `1,205/1,205` | `0 / 45` | `1.157` | `0.912` | `1.27x` | `22/22` `verify-all22-gates.mjs` PASS, `22/22` `Idio <= Orig (+10%)` PASS; CLBG `0.89x`, `havlak 0.86x`, `json 0.96x`, `permute 1.16x`, `fannkuch 1.16x`, `binary-trees 0.46x` |
| Wave 4a (D+B) | `08d67fc8` | `f6f5d39e` + `20e0aa0d` (`X86_64_SysV`, `nullCmp`, `f32->i32`, binary CHA) | `1,205/1,205` | `0 / 45` | `1.088` | `0.891` | `1.22x` | Game `0.96x`, CLBG `0.90x`, `boids 0.95x`, `json 0.93x`, `richards 1.83x`, `list 1.98x`, `deltablue 1.54x` |
| Wave 4 FULL (A+B+C+D) | `a85c7825` | + `033f6546` (C) + `d960a084` (A) | **`1,211/1,211`** | **`0 / 45`** | **`0.963`** | `0.891` | **`1.08x`** | **`22/22` `verify-all22-gates.mjs` PASS (`GATES_RC=0`), `22/22` `Idio <= Orig (+10%)` PASS**; CLBG `0.63x`, Game `0.96x`, `trees 0.16x`, `storage 0.20x`, `raycast 0.53x`, `mandelbrot 0.88x`, `json 0.92x`, `boids 0.93x`, `host-c-abi 1.00x`, `deltablue 1.20x`, `cd 1.43x` |
| Wave 5a (A+B+C+D4c) | `0cbe586c` | `390b1e65` + `bfcf8137` + `536dfcb3` + `5cebe4d3` + `a157b00f` | inh. `1,211/1,211` | **`0 / 45`** | **`0.962`** | `0.888` | **`1.08x`** | `22/22` 4-profile gates PASS, `22/22` `Idio <= Orig (+10%)` PASS; Macro **`1.18x`**, Game **`0.94x`**, CLBG **`0.65x`**; `list 0.299`, `cd 0.289`, `bounce 0.191`, `astar 7.313`, `fannkuch 26.135`; caught `dead-tag` dropping `.sfr`/`.nofuel`/`.rf` on `towers`/`permute`/`queens` |
| Wave 5b (B) | `ceee7536` | `867c7b5a` (`retOnlyAggs` leaf `statusMask`) | inh. `1,211/1,211` | `0 / 45` | incl. below | — | — | Restored `.sfr`/`.nofuel`/`.rf` on `awfy-towers` (`21,083 -> 27,711 B`), `awfy-permute` (`21,614 -> 23,628 B`), `awfy-queens` (`22,094 -> 23,836 B`); 4/4 release gates PASS |
| **Wave 5b FULL (B+D5a)** | **`0e0d5b5d`** | `+ 61841afe` (D `bounce` 8-wide AVX2 + `spectral-norm` 0-fuel) | inh. `1,211/1,211` | **`0 / 45`** | **`0.845`** | **`0.886`** | **`0.954x`** | **`SURPASSES C++20 -O2`!** `avx2` alone **`0.990x`** (`0.877/0.886`); CLBG **`0.565x`**, Game **`0.914x`**, Micro **`1.035x`**, Macro **`1.181x`**; `9/22` wins/ties, `5/22` `> 1.35x`; `22/22` 4-profile gates, `22/22` `Idio <= Orig`, Redlines 1–5 PASS |
| **Wave 6 FULL (A+B+C+D)** | **`25cec73e`** | `54be79d7` + `5a7670c4` + `b6751a12` + `aa1ae98b` + `5f494e0d` | **`1,211/1,211`** | **`0 / 45`** | **`0.746`** | **`0.888`** | **`0.840x`** | **`16.0% FASTER` than C++20 `-O2`!** `avx2` **`0.870x`**, `fm` **`0.986x`**; CLBG **`0.560x`**, Micro **`0.787x`**, Game **`0.917x`**, Macro **`1.101x`**; `11/22` wins/ties (`towers 0.45x`, `cd 0.89x`, `json 0.91x`, `havlak 1.04x`, `queens 1.18x`); `3/22` `> 1.35x` |
| Wave 6b (B `awfy-list` TRE) | `8cdd866e` | `1024f074` (pure self-TRE + `hasEntryFuelSite`) | inh. `1,211/1,211` | `0 / 45` (track-b) | incl. below | — | — | `awfy-list 0.289 ms / 1.32x`; `richards 0.788 ms` preserved |
| **Wave 7 FINAL (`ALL 22 <= 1.311x`)** | **`f7b6b03e`** | `fa1704e9` + `572461d7` + `73946b49` + `49b18196` + `f7b6b03e` | **`1,211/1,211`** | **`0 / 45`** | **`0.727`** (strict chk `0.731`) | **`0.886`** | **`0.820x`** | **`0/22 > 1.35x` (max `1.311x`), `avx2` alone `0.850x`**, `11/22` wins/ties, `22/22` 4-profile gates, `22/22` `--gc-stress`, `22/22` `Idio <= Orig`, `FMA=0`, `0` `CompactObj8` `0x98`, Redlines 1–5 PASS |
| **Review & Fix (`dev`)** | `87cf7501` | Runtime/GC/VM/AOT fixes + Win64 `v2` fast intrinsics + Tier-2 scratch + `fnMayReturnManagedPtrImpl` + `resolveConstOffsetBase` | **`1,217/1,217`** | **`0 / 45`** | **`0.741`** (strict chk; all-best `0.737`) | **`0.889`** | **`0.833x`** | **`0/22 > 1.35x` (max `1.309x`), `avx2` alone `0.859x`**, `10/22` wins/ties, `38/38` E2E files PASS, `22/22` 4-profile gates, `24/24` `--gc-stress`, `22/22` `Idio <= Orig` (`v2`+`avx2`), Redlines 1–5 PASS; 17-target cross-engine matrix refreshed |

## Wave 7 FINAL Category GeoMeans (`f7b6b03e`, Win64 Tier-6, CPU-0 Pinned)

| Category | Orig AVX2 (ms) | Idio v2 (ms) | Idio AVX2 (ms) | Idio `@fast_math` (ms) | Idio Best (ms) | Live C++ O2 (ms) | Best / C++ |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game (5) | `2.473` | `0.929` | `0.724` | `0.756` | `0.691` | `0.754` | **`0.917x`** |
| CLBG (3) | `1.501` | `2.499` | `1.137` | `1.704` | `1.136` | `2.030` | **`0.560x`** |
| AWFY Micro (9) | `1.047` | `0.931` | `0.490` | `0.525` | `0.462` | `0.604` | **`0.764x`** |
| AWFY Macro (5) | `1.481` | `2.373` | `1.327` | `1.624` | `1.321` | `1.261` | `1.048x` |
| **Overall (22)** | **`1.446`** | **`1.317`** | **`0.753`** | **`0.866`** | **`0.727`** | **`0.886`** | **`0.820x`** |

## Wave 6 FULL Category GeoMeans (`25cec73e`, Win64 Tier-6, CPU-0 Pinned)

| Category | Orig AVX2 (ms) | Idio v2 (ms) | Idio AVX2 (ms) | Idio `@fast_math` (ms) | Idio Best (ms) | Live C++ O2 (ms) | Best / C++ |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game (5) | `2.469` | `0.930` | `0.720` | `0.755` | `0.692` | `0.754` | **`0.917x`** |
| CLBG (3) | `1.519` | `2.511` | `1.149` | `1.701` | `1.147` | `2.048` | **`0.560x`** |
| AWFY Micro (9) | `1.054` | `0.940` | `0.508` | `0.544` | `0.477` | `0.606` | **`0.787x`** |
| AWFY Macro (5) | `1.551` | `2.371` | `1.389` | `1.604` | `1.386` | `1.259` | `1.101x` |
| **Overall (22)** | **`1.468`** | **`1.323`** | **`0.772`** | **`0.876`** | **`0.746`** | **`0.888`** | **`0.840x`** |

## Wave 5b FULL Category GeoMeans (`0e0d5b5d`, Win64 Tier-6, CPU-0 Pinned)

| Category | Orig AVX2 (ms) | Idio v2 (ms) | Idio AVX2 (ms) | Idio `@fast_math` (ms) | Idio Best (ms) | Live C++ O2 (ms) | Best / C++ |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game (5) | `2.538` | `0.935` | `0.721` | `0.755` | `0.689` | `0.754` | **`0.914x`** |
| CLBG (3) | `1.539` | `2.530` | `1.151` | `1.700` | `1.151` | `2.037` | **`0.565x`** |
| AWFY Micro (9) | `1.315` | `0.943` | `0.665` | `0.713` | `0.626` | `0.605` | `1.035x` |
| AWFY Macro (5) | `1.684` | `2.527` | `1.490` | `1.659` | `1.478` | `1.252` | `1.181x` |
| **Overall (22)** | **`1.650`** | **`1.347`** | **`0.877`** | **`0.985`** | **`0.845`** | **`0.886`** | **`0.954x`** |

## Wave 4 FULL Category GeoMeans (`a85c7825`, Win64 Tier-6, CPU-0 Pinned)

| Category | Orig AVX2 (ms) | Idio v2 (ms) | Idio AVX2 (ms) | Idio `@fast_math` (ms) | Idio Best (ms) | Live C++ O2 (ms) | Best / C++ |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game (5) | `2.492` | `0.960` | `0.766` | `0.807` | `0.724` | `0.755` | **`0.96x`** |
| CLBG (3) | `1.679` | `2.564` | `1.289` | `1.928` | `1.283` | `2.033` | **`0.63x`** |
| AWFY Micro (9) | `1.369` | `1.101` | `0.824` | `0.776` | `0.775` | `0.609` | `1.27x` |
| AWFY Macro (5) | `1.801` | `2.518` | `1.614` | `1.678` | `1.593` | `1.270` | `1.26x` |
| **Overall (22)** | **`1.717`** | **`1.445`** | **`1.004`** | **`1.056`** | **`0.963`** | **`0.891`** | **`1.08x`** |

## Round 16a Category GeoMeans (`f49e521b`, Win64 Tier-6, CPU-0 Pinned)

| Category | Orig AVX2 (ms) | Idio v2 (ms) | Idio AVX2 (ms) | Idio `@fast_math` (ms) | Idio Best (ms) | Live C++ O2 (ms) | Best / C++ |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game (5) | `3.443` | `1.083` | `0.833` | `0.875` | `0.802` | `0.754` | `1.06x` |
| CLBG (3) | `2.379` | `2.747` | `1.953` | `2.077` | `1.944` | `2.027` | **`0.96x`** |
| AWFY Micro (9) | `1.911` | `1.303` | `1.177` | `1.107` | `1.106` | `0.603` | `1.83x` |
| AWFY Macro (5) | `2.313` | `2.730` | `2.218` | `2.267` | `2.180` | `1.251` | `1.74x` |
| **Overall (22)** | **`2.350`** | **`1.636`** | **`1.346`** | **`1.346`** | **`1.295`** | **`0.884`** | **`1.47x`** |

## Round 16a Per-Workload Matrix (`f49e521b`, Win64 Tier-6, CPU-0 Pinned, ms)

| Benchmark | Suite | Checksum | Orig AVX2 | v2 | AVX2 | `@fast_math` | Best | Live C++ O2 | Best / C++ |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `awfy-bounce` | awfy-micro | `13310` | 0.342 | 0.239 | 0.239 | 0.241 | **0.239** | 0.112 | `2.13x` |
| `awfy-cd` | awfy-macro | `42` | 0.510 | 0.829 | 0.471 | 0.494 | **0.471** | 0.270 | `1.74x` |
| `awfy-deltablue` | awfy-macro | `227449` | 0.344 | 0.386 | 0.337 | 0.338 | **0.337** | 0.180 | `1.87x` |
| `awfy-havlak` | awfy-macro | `16055213` | 300.152 | 260.768 | 283.293 | 286.929 | **260.768** | 207.464 | `1.26x` |
| `awfy-json` | awfy-macro | `2022701561` | 0.720 | 0.964 | 0.677 | 0.675 | **0.675** | 0.650 | `1.04x` |
| `awfy-list` | awfy-micro | `100` | 0.583 | 0.654 | 0.582 | 0.581 | **0.581** | 0.219 | `2.65x` |
| `awfy-mandelbrot` | awfy-micro | `191` | 44.461 | 44.796 | 44.458 | 38.902 | **38.902** | 44.601 | **`0.87x`** |
| `awfy-nbody` | awfy-micro | `-169085989` | 135.934 | 27.005 | 27.346 | 18.700 | **18.700** | 16.374 | `1.14x` |
| `awfy-permute` | awfy-micro | `86600` | 1.028 | 1.065 | 1.023 | 1.024 | **1.023** | 0.219 | `4.67x` |
| `awfy-queens` | awfy-micro | `10` | 0.673 | 0.276 | 0.257 | 0.249 | **0.249** | 0.129 | `1.94x` |
| `awfy-richards` | awfy-macro | `729923` | 1.747 | 1.887 | 1.767 | 1.854 | **1.767** | 0.468 | `3.77x` |
| `awfy-sieve` | awfy-micro | `6690` | 0.599 | 0.153 | 0.152 | 0.150 | **0.150** | 0.078 | `1.92x` |
| `awfy-storage` | awfy-micro | `5461` | 0.714 | 0.894 | 0.671 | 0.672 | **0.671** | 1.008 | **`0.67x`** |
| `awfy-towers` | awfy-micro | `81910` | 0.953 | 1.422 | 0.956 | 0.952 | **0.952** | 0.267 | `3.57x` |
| `clbg-binary-trees` | clbg | `4398` | 0.128 | 0.354 | 0.126 | 0.152 | **0.126** | 0.259 | **`0.49x`** |
| `clbg-fannkuch-redux` | clbg | `8629030` | 57.828 | 32.493 | 32.846 | 32.879 | **32.493** | 23.774 | `1.37x` |
| `clbg-spectral-norm` | clbg | `127422287` | 1.825 | 1.801 | 1.802 | 1.797 | **1.797** | 1.354 | `1.33x` |
| `game-aabb-raycast` | game | `-2001084677` | 2.062 | 0.831 | 0.796 | 1.226 | **0.796** | 1.476 | **`0.54x`** |
| `game-ecs-boids` | game | `-1705226659` | 2.346 | 1.525 | 1.352 | 1.136 | **1.136** | 0.789 | `1.44x` |
| `game-grid-astar` | game | `1952325420` | 77.874 | 8.900 | 8.652 | 8.667 | **8.652** | 6.153 | `1.41x` |
| `game-host-c-abi` | game | `-357437796` | 0.199 | 0.338 | 0.110 | 0.110 | **0.110** | 0.110 | **`1.00x`** |
| `game-packet-codec` | game | `1033396843` | 6.439 | 0.392 | 0.392 | 0.387 | **0.387** | 0.310 | `1.25x` |

## Baseline Category GeoMeans (`bcfa66de`, Win64 pre-Wave-1a, CPU-0 Pinned)

| Category | Orig AVX2 (ms) | Idio v2 (ms) | Idio AVX2 (ms) | Idio `@fast_math` (ms) | Idio Best (ms) | Live C++ O2 (ms) | Best / C++ |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game (5) | `11.049` | `12.108` | `10.911` | `11.071` | `10.834` | `0.761` | `14.24x` |
| CLBG (3) | `9.324` | `17.210` | `17.251` | `18.114` | `17.049` | `2.204` | `7.74x` |
| AWFY Micro (9) | `9.659` | `10.675` | `10.074` | `9.960` | `9.917` | `0.608` | `16.31x` |
| AWFY Macro (5) | `9.279` | `9.209` | `8.553` | `8.535` | `8.439` | `1.351` | `6.25x` |
| **Overall (22)** | **`9.821`** | **`11.337`** | **`10.636`** | **`10.688`** | **`10.502`** | **`0.914`** | **`11.49x`** |

## Closeout

All Round 16 goals achieved and verified after `review & fix` (`f864b3fd...87cf7501` on `dev`): 17-target live refresh strict-checksum Best **`0.741 ms / 0.889 ms = 0.833x`** (`0.816x` vs `C++ O3`, `avx2` alone **`0.859x`**, opt-in `fm` incl. `mandelbrot` `chk=-1`: `0.828x`), **`0/22 > 1.35x`** (worst `1.309x`), `10/22` wins/ties, **`4.09x` vs `LuaJIT JIT`**, **`2.68x` vs `V8 JIT`**, **`4.39x` vs `Bun JSC`**, `VM Fast` **`27.21 ms`** (`2.27x` vs `QuickJS`, `1.14x` vs `V8 --jitless`), `1,217/1,217` Zig tests (`0` leaks), `38/38` E2E test files PASS (5 affected suites re-verified `19/19`), `22/22` 4-profile gates (`FMA=0`, `0` `CompactObj8` `0x98`), `24/24` `--gc-stress`, `22/22` `Idio <= Orig (+10%)` (`tsfg-aot-v2` + `tsfg-aot-avx2`), `20/20` opt-goals (`aotTotal: 0`, `vmTotal: 45`), Redlines 1–5 PASS. Full matrix published in `docs/benchmarks.md`.
