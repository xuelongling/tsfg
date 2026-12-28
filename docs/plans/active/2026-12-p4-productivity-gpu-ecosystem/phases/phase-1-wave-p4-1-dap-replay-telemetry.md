<!-- SPDX-License-Identifier: MIT -->

# Phase 1 / Wave P4-1: Time-Travel DAP, `replay-diff` & Telemetry

- **Parent Plan**: [../plan.md](../plan.md)
- **Tracker**: [../progress.md](../progress.md)
- **Contract Gate**: `ECP: none` (`0` diff under `contracts/**`, `TSFGR05B 3.1.0` opcodes `0..195` frozen)
- **Status**: Pending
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

_Pending execution._
