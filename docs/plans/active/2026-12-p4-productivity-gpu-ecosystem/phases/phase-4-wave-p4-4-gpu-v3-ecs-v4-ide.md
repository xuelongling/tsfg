<!-- SPDX-License-Identifier: MIT -->

# Phase 4 / Wave P4-4: GPU Compute v3, ECS v4 & Team-Scale IDE

- **Parent Plan**: [../plan.md](../plan.md)
- **Tracker**: [../progress.md](../progress.md)
- **Contract Gate**: Single Two-Stage ECP window (`ECP 2026-0020` committed alone first, then contract bump + `ADR-0031`)
- **Status**: Pending
- **ROI Tier**: S / A+

## 1. Objectives & Parallel Subtracks

### Subtrack A: Cross-Platform GPU Compute v3
- Offline `tsfgc build --gpu-targets spirv,msl,wgsl,hlsl` transpiling `@gpu_kernel` via Core IR / MLIR SPIR-V and emitting `.tmeta` `KernelLayoutSpec` (bindings, `workgroupSize`, uniform layout).
- Zero embedded RHI inside `libtsfg_runtime`: introduce stateless 7-function `TsfgComputeBackendDesc` (`struct_size` versioned: `create_pipeline`, `ensure_buffer`, `upload_slice`, `dispatch_3d`, `dispatch_indirect`, `memory_barrier`, `readback_slice`) forwarding opaque host command-context handles.
- Header-only reference adapters in `include/extras/` (D3D12, Metal, WebGPU, Godot `RenderingDevice`, ~120 lines each, not compiled into `libtsfg_runtime.a`). Built-in dynamic Vulkan/Lavapipe retained only as default self-test backend (compiled out on `ios-arm64` and `wasm32-web`).
- Dirty-tracked GPU-resident mirror columns (`GPU_AUTHORITATIVE`) eliminating per-frame PCIe round-trips via lazy readback on CPU read, snapshot, or migration; add `gpuSubgroupAdd`, `gpuSubgroupBroadcast`, and compact `Vec4f`/`f16` buffer loads under explicit GPU non-determinism contract.
- Modern `u32`-indexed `BindlessBuffers<T>`, `BindlessTextures2D<F>`, and `PushConstants<P>` (rejecting raw 64-bit BDA pointers), automatic compiler-emitted `NonUniform` / `NonUniformResourceIndex` on divergent thread indices, WebGPU 1.0 Mega-Buffer virtual page-table fallback (static diagnostic rejecting multi-texture bindless on WebGPU 1.0), and `IndirectDispatchArgs` + `dispatch_indirect` GPU-driven pipelines.

### Subtrack B: Parallel ECS v4 & Structured Value Coroutines
- Thread-local `Accumulate<C>` deferred delta write channel deterministically merged at Wave barrier by 4-tuple sort key `(system_idx, worker_chunk_order, local_seq, target_entity)`.
- Built-in Zig `@Vector` SIMD `ResMut<SpatialGrid2D/3D>` and `Res<StaticBVH>` resources with CoW snapshot integration, counting-sort rebuild, and deterministic `ReadScratchSpan<Handle<Entity>>` query output.
- Compile-time statically unrolled `yield* race(...)` / `yield* all(...)` combinators for form-B `@coroutine @component` value coroutines with lexical-reverse `ACTION_CANCEL` on unfinished sibling branches.

### Subtrack C: Team-Scale IDE Productivity (`tsfg-frontend --lsp` & `vscode-tsfg`)
- Cross-file Find All References, Rename Symbol, Call Hierarchy, and semantic highlight tokens backed by Go frontend type graph.
- Real-time DOD layout Inlay Hints on `@component` / `@value` / `@abi` / `@coroutine` declarations (byte size, alignment, padding bytes, rows per 64 B cache line, SoA column count) + field-reorder QuickFix when padding `> 8 B`.
- Read-only `@stage` parallel Wave & conflict-edge topology panel reading `.tmeta` `queries` read/write sets and `@stage` partial-order constraints.

## 2. Two-Stage Governance Gate

1. **Stage 1**: Commit `ECP 2026-0020` alone (no contract or code edits in the same commit).
2. **Stage 2**: Commit approved contract bumps (`contracts/registry.json` + affected schemas + `ADR-0031`) and implementation across subtracks A/B/C, keeping `tsfg.r05-bytecode` frozen at `3.1.0` (opcodes `0..195`).

## 3. Red-Line Boundaries

- Zero embedded RHI, shader compiler, DXC/Tint/SPIRV-Cross, MoltenVK, or LLVM in `libtsfg_runtime`; zero graphics DLL imports in `tsfg_runtime`.
- Zero background threads; all GPU delegation, ECS parallel barriers, and coroutine combinators remain explicitly frame-stepped.
- Zero raw 64-bit BDA pointer arithmetic in `@gpu_kernel`.
- Bit-exact `1`-thread == `16`-thread `world.stateHash()` and `VM === Stencil === AOT`.

## 4. Acceptance Gates

- Single `@gpu_kernel` particle/Boids source compiles offline across `spirv`, `msl`, `wgsl`, `hlsl` targets and passes end-to-end backend execution (Vulkan/Lavapipe locally; Metal/WebGPU/D3D12 logged by real execution environment without fabrication), with `0` intermediate PCIe copy bytes across 60 GPU-resident frames.
- Bindless + `DispatchIndirect` two-pass culling across 256+ discrete ECS `DynamicChunk` slots achieves `0 B` CPU pre-pack copy and `0 B` inter-frame CPU readback wait; disassembly confirms 100% automatic `NonUniform` / `NonUniformResourceIndex` decoration on divergent thread-indexed accesses.
- 16-thread parallel `Accumulate<Health>` matches 1-thread execution `world.stateHash()` bit-for-bit after 60 frames.
- `SpatialGrid`/`FlatBVH`, `race`/`all` cancellation order, LSP references/rename/hints/topology tests, and `eng/ecp-gate.mjs` pass cleanly.

## 5. Verification Log

_Pending execution._
