<!-- SPDX-License-Identifier: MIT -->

# tsfg Acceptance Regression Suite (`tests/acceptance`)

Migrated from the external SDK black-box acceptance corpus into `tcfg` as a first-class regression test suite. All scratch inputs, build outputs, and optional reports are written outside the Git working tree into isolated temporary directories and cleaned up automatically.

## Suites Included

1. **`run-cases.mjs` (`cases.json` + `cases/` + `proj-demo/` + `proj-consumer/`)** — 108 language & CLI conformance cases (numeric wrapping, traps, floats, strings, objects, containers, modules, fuel budgets, CLI diagnostics, `.tbc` execution, and `.tpkg` project dependencies).
2. **`surface/run-surface.mjs` (`surface/probes-*.mjs`)** — 391 language surface probes across 29 groups (expressions, statements, fixed-width integers, shifts, floats/f16, strings/StringView, arrays/destructuring/rest/spread, closures, classes/inheritance/Error, generics, exceptions/traps, forbidden diagnostics, `Math`/`Number`, Round-11 everyday stdlib, Jai S2/S5 guards/bounds elision/Query non-escape, and E1–E6 `withScratch`/`ScratchSpan`, `Vec2f..Mat4f`/`ByteCodec`, generalized bounds elision, ECS v2 filters/`CommandBuffer`, GPU v2 3D/`WorkgroupShared`/atomics).
3. **`surface/run-deep-areas.mjs`** — 67 deep integration tests across 10 areas: ECS (`@component`/`@system`/`Query`/`.tmeta`), GPU (`@gpu_kernel`/Lavapipe), multi-hop modules & detached `.tpkg`, Span/borrow safety, GC stress, CLI/LSP/DAP/`tsfg-runtime.exe`, C ABI (`tsfg_runtime.h` vs `tsfg_runtime.dll` exports + static/dynamic C host execution), stdlib edge cases, Jai S1–S5 (`area-jai.mjs`), and E1–E7 + N6–N8 (`area-evolution.mjs`: `tsfgc bench`, ECS v2 `.tmeta`, GPU v2 build, `tsfgc init`/`trace`, and native Zig `tsfgc.exe` `version`/`check`/`run`/`aot --run`/`audit --binaries`).
4. **`surface/run-aot-diff.mjs`** — AOT-vs-VM differential parity harness comparing `tsfgc run` against `tsfgc aot --mode exe --profile release --run` across 200 curated probes (or all 322 runnable probes with `--all`), verifying `exitCode`, `status`, `code`, `tag`, return value, stdout, and `fuelConsumed`.
5. **`flagship-swarm-sim.test.mjs`** — E8 100,000-entity 60-frame showcase acceptance suite (0 GC, 1T===4T, VM===AOT(v2)===AOT(avx2)+GPU, 3-stage hot-reload & live tweak).

## Running

```powershell
# Full acceptance regression suite via node:test (against repo build)
pnpm run test:acceptance

# Run against the native Zig tsfgc.exe Master CLI (N6-N8) in repo mode
$env:TSFG_ACCEPTANCE_CLI = 'native'
pnpm run test:acceptance

# Run against an unpacked Windows x64 SDK (auto-detects N8 zero-Node bin/tsfgc.exe or legacy tooling/tsfgc.mjs)
$env:TSFG_SDK_ROOT = 'E:\tsfg-build\sdk\tsfg-windows-x64-sdk'
pnpm run test:acceptance

# Run full 322-probe AOT-vs-VM diff inside node:test
$env:TSFG_ACCEPTANCE_AOT_ALL = '1'
pnpm run test:acceptance

# Individual standalone runners (also accept --cli native|node, --sdk <dir>, --results-dir <dir>, --group, --id, --area)
pnpm run test:acceptance:cases
pnpm run test:acceptance:surface
pnpm run test:acceptance:deep
pnpm run test:acceptance:aot-diff
pnpm run test:acceptance:aot-diff-all
```
