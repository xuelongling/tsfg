<!-- SPDX-License-Identifier: MIT -->

# tsfg Acceptance Regression Suite (`tests/acceptance`)

Migrated from the external SDK black-box acceptance corpus into `tcfg` as a first-class regression test suite. All scratch inputs, build outputs, and optional reports are written outside the Git working tree into isolated temporary directories and cleaned up automatically.

## Suites Included

1. **`run-cases.mjs` (`cases.json` + `cases/` + `proj-demo/` + `proj-consumer/`)** — 108 language & CLI conformance cases (numeric wrapping, traps, floats, strings, objects, containers, modules, fuel budgets, CLI diagnostics, `.tbc` execution, and `.tpkg` project dependencies).
2. **`surface/run-surface.mjs` (`surface/probes-*.mjs`)** — 373 language surface probes across 28 groups (expressions, statements, fixed-width integers, shifts, floats/f16, strings/StringView, arrays/destructuring/rest/spread, closures, classes/inheritance/Error, generics, exceptions/traps, forbidden diagnostics, `Math`/`Number`, Round-11 everyday stdlib, and Jai S2/S5 `@no_alloc`/`@no_gc`/`@no_host_io`/`assertNever`/`@must_use`/unit-stride bounds elision/`Query` non-escape).
3. **`surface/run-deep-areas.mjs`** — 62 deep integration tests across 9 areas: ECS (`@component`/`@system`/`Query`/`.tmeta`), GPU (`@gpu_kernel`/Lavapipe), multi-hop modules & detached `.tpkg`, Span/borrow safety, GC stress, CLI/LSP/DAP/`tsfg-runtime.exe`, C ABI (`tsfg_runtime.h` vs `tsfg_runtime.dll` exports + static/dynamic C host execution), stdlib edge cases, and Jai S1–S5 (`area-jai.mjs`: S1 scratch arena C-ABI host, S2 `effectPolicies`, S3 `--strip-reflection`, S4 `--timings`/`--fast-dev`).
4. **`surface/run-aot-diff.mjs`** — AOT-vs-VM differential parity harness comparing `tsfgc run` against `tsfgc aot --mode exe --profile release --run` across 191 curated probes (or all 310 runnable probes with `--all`), verifying `exitCode`, `status`, `code`, `tag`, return value, stdout, and `fuelConsumed`.

## Running

```powershell
# Full acceptance regression suite via node:test (against repo build)
pnpm run test:acceptance

# Run against an unpacked Windows x64 SDK instead of the repo build
$env:TSFG_SDK_ROOT = 'E:\tsfg-build\sdk\tsfg-windows-x64-sdk'
pnpm run test:acceptance

# Run full 303-probe AOT-vs-VM diff inside node:test
$env:TSFG_ACCEPTANCE_AOT_ALL = '1'
pnpm run test:acceptance

# Individual standalone runners (also accept --sdk <dir>, --results-dir <dir>, --group, --id, --area)
pnpm run test:acceptance:cases
pnpm run test:acceptance:surface
pnpm run test:acceptance:deep
pnpm run test:acceptance:aot-diff
pnpm run test:acceptance:aot-diff-all
```
