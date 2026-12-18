<!-- SPDX-License-Identifier: MIT -->

# Flagship 100,000-Entity Swarm & Projectile Simulation (`flagship-swarm-sim`)

End-to-end engineering showcase demonstrating every core `tsfg` subsystem in one deterministic simulation project:

- **Zero-GC Value-Plane Scratch Arena (`E1`)**: Per-frame 16x16 spatial hash bucket counting and exclusive prefix-sum indexing using `withScratch` + `ScratchSpan<u32>` (`src/spatial-grid.ts`), enforced at compile time via strict `effectPolicies` in `tsfg.project.json`.
- **SIMD Value-Plane Math & Explicit-Endian Binary Codec (`E2`)**: `Vec2f` boid steering forces (`src/systems-cpu.ts`) and compact 288-byte little-endian binary world summary snapshots via `ByteWriter` / `ByteReader` with FNV-1a & IEEE CRC32 frame fingerprinting (`src/codec-snapshot.ts`).
- **Dual-ISA AOT Vectorization & Strict IEEE-754 Parity (`E3` + `E4`)**: Pure SoA `@system` (`integrateSwarmPositions`) lowered to `x86-64-v2` SSE and `AVX2` (zero-FMA) with bit-exact `VM === AOT(x86-64-v2) === AOT(avx2)` snapshot equivalence.
- **ECS v2 Filters & Deterministic Parallel `CommandBuffer` (`E5`)**: `Query<[Read<Position>, Write<Velocity>, With<AgentState>, Without<SleepingTag>, Changed<SimParams>]>` plus per-worker lock-free projectile spawn/despawn replayed in deterministic `(system_idx, chunk_id, row_idx, local_seq)` order.
- **GPU Compute v2 Multi-Pass Vulkan Pipeline (`E6`)**: `@gpu_kernel({ workgroupSize: [256, 1, 1] })` kernels (`src/kernels-gpu.ts`) using `declareWorkgroupShared<u32>(256)`, `gpuWorkgroupBarrier()`, and `gpuAtomicAdd` for two-pass spatial bucket counting and velocity/position integration on Vulkan 1.3 / Lavapipe.
- **Live Hot-Reload & `.tmeta` Parameter Tweaking (`R09` + `S3`)**: Three-phase `FunctionCell` behavior patching (`native -> bytecode -> native`) and live dual-layer `SimParams` parameter tuning via `tweaks/live.tweak.json`.
- **Native C11 Host (`host/host-main.c`)**: Links `include/tsfg_runtime.h` and `tsfg_runtime.lib` to drive 100,000 entities across 60 frames with `GenGc` allocation delta `0`, per-frame `ValueArena` zero-leak verification, multi-threaded deterministic `CommandBuffer` replay, and optional `--gpu` Vulkan verification.

## Layout

- `tsfg.project.json` — project manifest and strict `@no_alloc` / `@no_gc` / `@no_host_io` `effectPolicies`
- `tsconfig.json` — IDE TypeScript configuration referencing `tsfg-prelude.d.ts`
- `src/components.ts` — `@value @component` schemas (`Position`, `Velocity`, `SpatialCell`, `AgentState`, `ProjectileTag`, `SleepingTag`, `SimParams`)
- `src/spatial-grid.ts` — `Vec2f` cell mapping and zero-GC `withScratch` + `ScratchSpan<u32>` spatial hash histogram & prefix sum
- `src/systems-cpu.ts` — ECS `@system` definitions, boid steering, boundary bounce, and deterministic projectile lifecycle
- `src/kernels-gpu.ts` — Vulkan Compute v2 SPIR-V kernels (`gpuSpatialBucketCount`, `gpuSwarmIntegrate`)
- `src/codec-snapshot.ts` — zero-GC `ByteWriter` / `ByteReader` compact binary snapshot codec and FNV-1a/CRC32 fingerprint
- `src/main.ts` — runnable multi-module simulation entrypoints (`runZeroGcTileSimulation`, `runSwarmSimulation`, `evaluateSwarmSteeringSample`)
- `host/host-main.c` — native C11 host driver supporting `--entities`, `--frames`, `--threads`, `--verify-determinism`, and `--gpu`
- `tweaks/live.tweak.json` — live `.tmeta` parameter tweak packet for `SimParams`

## Quick Commands

```sh
# 1. Build project artifacts (.tbc, .tmeta, .tsfgabi, .tpkg) and verify effectPolicies
tsfgc build examples/flagship-swarm-sim

# 2. Run zero-GC tile simulation on the Zig Bytecode VM
tsfgc run examples/flagship-swarm-sim/src/main.ts --entry runZeroGcTileSimulation --args 256,10

# 3. Compile and run native AOT executable
tsfgc aot examples/flagship-swarm-sim/src/main.ts --entry runSwarmSimulation --args 4096,20 --run

# 4. Run built-in benchmarks and native SDK self-audit (zero Node.js required)
tsfgc bench --json
tsfgc audit --sdk .

# 5. Source-repository full automated acceptance suite (100k x 60 frames, 1T vs 4T determinism, VM/AOT/GPU parity, hot-reload + tweak)
# Run from a `tcfg` source checkout:
node --test tests/acceptance/flagship-swarm-sim.test.mjs
```
