<!-- SPDX-License-Identifier: MIT -->

# Round 16 Progress

- **Base commit**: `f864b3fdd2579b908a31e6238bfc18129a369c8e`
- **Checked-`toF32` hotfix**: `bcfa66de342c49f98001cf23ffcb802b0593e530` (pushed to `origin/dev`)
- **Wave 1 merged HEAD (Tracks A + C + B)**: `1c2a7be8e5dc469f9d54c7913375c153750a6b7e` (pushed to `origin/dev`)
- **Current status**: Wave 1 (A+C+B) merged and verified (`1,187/1,187` Zig tests, 0 leaks, Redlines 1-4 PASS). Track D Wave 1a Win64 Tier-6 unlock running CPU-0 benchmark verification. Tracks A/B/C advancing Wave 1b/2.

## Commit & Gate Log

| Stage | Commit | Scope | Zig Tests | Opt-Goals (AOT / VM) | Overall Best (ms) | Live C++ O2 (ms) | Best / C++ | Notes |
| :--- | :--- | :--- | :--- | :--- | ---: | ---: | ---: | :--- |
| Baseline (Win64 pre-Wave-1a) | `bcfa66de` | `f864b3fd` + `aot-cast-arith.cpp:366-367` fix | `1,161/1,161` | `479 / 45` | `10.502` | `0.914` | `11.49x` | 22/22 MLIR verify pass; `mandelbrot` fastmath checksum `-1` and 5/22 `Idio <= Orig` fail prior to Wave 1a |
| Wave 1 (A+C+B) | `1c2a7be8` | `1ee6aed9` + `18950591` + `1d05d215` | `1,187/1,187` | pending Wave 1a | pending Wave 1a | pending Wave 1a | pending Wave 1a | Redlines 1-4 PASS; pushed to `origin/dev` |

## Baseline Category GeoMeans (`bcfa66de`, Win64 pre-Wave-1a, CPU-0 Pinned)

| Category | Orig AVX2 (ms) | Idio v2 (ms) | Idio AVX2 (ms) | Idio `@fast_math` (ms) | Idio Best (ms) | Live C++ O2 (ms) | Best / C++ |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Game (5) | `14.129` | `16.058` | `15.702` | `15.736` | `15.595` | `0.733` | `21.26x` |
| CLBG (3) | `9.325` | `17.213` | `17.253` | `18.081` | `17.094` | `2.212` | `7.73x` |
| AWFY Micro (9) | `11.716` | `13.457` | `12.660` | `12.509` | `12.437` | `0.642` | `19.37x` |
| AWFY Macro (5) | `5.716` | `5.847` | `5.442` | `5.437` | `5.394` | `1.258` | `4.29x` |
| **Overall (22)** | **`9.821`** | **`11.337`** | **`10.636`** | **`10.688`** | **`10.502`** | **`0.914`** | **`11.49x`** |

## Next Handoff

1. Audit and merge Track D Wave 1a (Win64 Tier-6 unlock) once its CPU-0 benchmark and verifier pass complete.
2. Rebase Tracks A/B/C onto Wave 1a, wire Track A `runRegionArenaAndPerceusPass` in `aot-llvm-emit.cpp`, and execute full 22/22 post-Wave-1a CPU-0 benchmark + `Idio <= Orig` + 20/20 `--assert-opt-goals` gate.
