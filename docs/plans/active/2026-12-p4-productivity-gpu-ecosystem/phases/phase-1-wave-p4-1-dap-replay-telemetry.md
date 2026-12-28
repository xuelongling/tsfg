<!-- SPDX-License-Identifier: MIT -->

# Phase 1 / Wave P4-1: Time-Travel DAP, `replay-diff` & Telemetry

- **Parent Plan**: [../plan.md](../plan.md)
- **Tracker**: [../progress.md](../progress.md)
- **Contract Gate**: `ECP: none` (`0` diff under `contracts/**`, `TSFGR05B 3.1.0` opcodes `0..195` frozen)
- **Status**: Merged & verified (awaiting final Wave P4-1 audit)
- **ROI Tier**: S++

## 1. Objectives & Deliverables

1. **DAP Time-Travel Reverse Debugging (`tsfgc dap`)**:
   - Enable opt-in paged CoW `SnapshotRing` recording (default 600–1,200 frames) plus deterministic per-frame external input & host-callback event log when a DAP session starts.
   - Implement DAP `supportsStepBack` (`stepBack`, `reverseContinue`, and arbitrary frame scrubbing) backed by `world.restore()`.
   - Implement **edit-and-replay from past frame**: step back to frame `N - k`, hot-reload modified `.ts` logic, and replay recorded input stream forward deterministically.
   - Export compact deterministic flight-recorder archive (`.treplay`: base snapshot + N-frame input log) for offline 100%-reproducible crash playback.
2. **Desync Automatic Bisector (`tsfgc replay-diff`)**:
   - Opt-in per-`@system` boundary incremental column digest recording under replay/diagnostic mode.
   - `tsfgc replay-diff <traceA> <traceB>` hierarchically bisects: first divergent frame -> first divergent `@stage` & `@system` -> first divergent Archetype & column -> first divergent `EntityHandle` and old/new field values.
3. **Perfetto Export & Zero-Cost Profiler Hooks**:
   - Optional nullable `TsfgProfilerHooks` callback table (zero-branch null skip when unset) in runtime C headers (`include/`), CLI `--trace-perfetto <out.json>` exporting parallel ECS Wave lanes, `@system` runtime/row counts, `GenGc` evacuation spans, `TsfgCompartment` fuel/memory shares, and GPU pass timestamps when available.

## 2. Red-Line Boundaries

- Zero background event loops or implicit recorder threads; recording and replay are explicitly frame-stepped.
- Production builds with DAP/profiling disabled incur `0.0%` binary and frame-time overhead.
- `0` diff under `contracts/**`; `0` new bytecode opcodes.

## 3. Acceptance Gates

- 100k-entity combat scene with 600-frame time-travel recording adds `< 50 us/frame` overhead.
- Injecting a single 1-bit divergence in one field between two runs (including cross-arch fixture) causes `tsfgc replay-diff` to report exact frame number, `@system`, `EntityHandle`, and field name (100%).
- Production build (DAP off) shows `0.0%` frame-time and binary change against baseline.
- `runtime` + `tsfgc` targeted unit tests, `--gc-stress`, and `eng/ecp-gate.mjs` pass cleanly.

## 4. Verification Log

- **Track Merges (`--no-ff` on `tcfg` `dev`, base `7b3ae714`)**:
  - Track A (`runtime/ecs/replay-recorder.zig`, `TsfgProfilerHooks`, hierarchical ECS digests, `.treplay` codec): `04e7b1ce` merged as `6934f788`
  - Track B (`tooling/tsfgc/dap/time-travel.zig`, reverse DAP, `hotReloadAndReplay`, `TSFGREP1` codec): `591e42be` merged as `5a985df1`
  - Track C (`tooling/tsfgc/cmd-replay-diff.zig`, `--trace-perfetto`): `100ee1f0` merged as `0ac2ff4b`
- **Integration Registrations**:
  - Registered `tooling/tsfgc/cmd-replay-diff.zig` and `tooling/tsfgc/dap/time-travel.zig` in canonical sorted RFC 8785 JCS `eng/build-inputs.json` (`469` entries, `108,790 B`, single line + LF; `runtime/ecs/replay-recorder.zig` added in `04e7b1ce`).
  - Wired `cmd-replay-diff.zig` and `cmd-init-bench-trace.zig` into `tooling/tsfgc/tests.zig` `test {}` discovery block.
- **Canonical Build & Dual-Sync**:
  - Rebuilt `runtime` (`ReleaseSafe` + `ReleaseFast`) and `tsfgc` (`<win-closure-12ca761a>` Zig `0.17.1`), dual-synced flat + `bin/` + `<sdk-bin>`: `HASH_MISMATCH=0` across all 11 updated pairs (`tsfg-vm.exe` safe `54DC9CF6...` / fast `07966831...`, `tsfg-runtime.exe` safe `A832C326...` / fast `86D48D0C...`, `tsfg_runtime.dll` safe `01088C11...` / fast `7480F83F...`, `tsfgc.exe` `78F04F06...`). Repo-local `.zig-cache` directories remain absent.
- **Automated Verification**:
  - `runtime` `zig build test --summary all`: `17/17` steps succeeded, `2,345/2,345` tests passed (`0` fail, `0` leaks).
  - `ReplayRing` `100k x 600f` Debug benchmark: `0.067–0.077 us/frame` (`66–77 ns/frame`, total `40–46 us`) pure CoW snapshot (`digest=none`); `25.828–26.714 us/frame` (`< 50 us/frame` gate) with 1 chunk CoW mutation + 1 event/frame.
  - `tooling/tsfgc` `zig build test --summary all`: `4/4` steps succeeded, `73/73` tests passed (`0` fail, `0` leaks; discovers `cmd-replay-diff.zig`, `cmd-init-bench-trace.zig`, `dap/time-travel.zig`, and `dap/dap-server.zig` tests).
  - `node --test tests/devtools/p4-1-timetravel-replay-diff.test.mjs`: `3/3` passed (`1,644.65 ms`):
    - DAP stdio time-travel (`supportsStepBack: true`, `stepBack`, `reverseContinue` to prior line-5 visit, `tsfg/scrubFrame`, `tsfg/hotReloadAndReplay` `oldReturn: 18 -> newReturn: 42`, `tsfg/exportReplay` -> fresh `replayPath` launch): `696.99 ms`.
    - `tsfgc replay-diff` binary `.treplay` (`1,200` frames, identical exit `0`, 1-bit mutation at frame `873` `@physics`/`integrateVelocity`/`Health`/`entityId=42:5`/`hp` offset `4` `xorBitDelta=0x00000008` `firstDifferingBit=3` exit `1` in `< 1s`, corrupt magic exit `2`): `186.00 ms`.
    - `tsfgc trace --trace-perfetto` (`displayTimeUnit: "ns"`, non-empty `traceEvents`): `627.67 ms`.
  - Win64 PE ISA check (`llvm-objdump -d` on `ReleaseFast`): `tsfg-vm.exe` (`616,619` insns) and `tsfg_runtime.dll` (`753,705` insns) both report `fma=0, avx=0, vex=0, evex=0, vexBytes=0, evexBytes=0, fmaOps=0`.
  - `eng/ecp-gate.mjs` (`7b3ae714..0ac2ff4b`, `ECP: none`): `status: "passed"`, `issues: []`, `requiredBoundaries: []`, `0` diff under `contracts/**`.
