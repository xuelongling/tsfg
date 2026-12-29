<!-- SPDX-License-Identifier: MIT -->

# Phase 4 / Wave P4-4: GPU Compute v3, ECS v4 & Team-Scale IDE

- **Parent Plan**: [../plan.md](../plan.md)
- **Tracker**: [../progress.md](../progress.md)
- **Contract Gate**: Single Two-Stage ECP window (`ECP 2026-0020` committed alone first, then contract bump + `ADR-0031`)
- **Status**: Complete (archived)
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

- **Two-Stage Governance (`ECP 2026-0020`, `tsfg.tmeta 1.6.0`, `ADR-0031`)**:
  - Proposal-only base: `3cfbabfd49cd2a717bd9306aa50d270ec5bebccb`
  - Contract bump + `ADR-0031` + mirrors: `3a1d092b0fdf56ef87e24522e3a3e54af3d58bd1` (`tsfg.tmeta` `1.6.0` `schemaHash`: `sha256:8519495b12a2f519e23672f0ab13c7e9a99e7b8cd28ddf64878325618a131465`; `contractSetId`: `sha256:528786714e9c17323d78ee3c795b924ef53f1158382ed1c4511b36f588a15ecd`; `tsfg.r05-bytecode 3.1.0` opcodes `0..195` frozen; `0` `contracts/**` diff since `3a1d092b`).
- **Integration Commits (`--no-ff`)**:
  - `typescript` `dev`: `1818e3633e2274b6f541813b667b62eaff0e5f8f` (Track A `21c51b13`), `c020933a36c1867a22cb4f4d6221bfe88b7b66ae` (Track B `07085114`, resolved shared `type_conditional.go`/`type_mapped.go`/`type_resolve.go`), `97e1acbd65c9910692a83f0887c4edb8a4f87a8c` (Track C `d0317fd8`).
  - `tcfg` `dev`: `71d90de1652678e7364a328dd7eb3af5ac54f424` (Track A `c7b02a6d`), `f98438a29d51a2913aa492b925d4eafa3e8fb814` (Track B `b4bbeb3a`), `1ac80e3543bc6847ec86b5de7eac5477544c538a` (Track C `86fbef0f`), plus closeout commit updating `eng/build-inputs.json` (`502` sorted RFC 8785 JCS entries / `111,243 B`, `0` missing), `eng/build-{windows,linux}-sdk.mjs` (`REQUIRED_EXTRAS_HEADERS` +4 GPU adapters), and plan docs.
- **Canonical Rebuild & SDK Packaging**:
  - `tsfg-frontend.exe` (`30,405,632 B`), `tsfg-core-ir.exe` (`58,716,160 B`), `tsfg_core_ir.dll` (`58,653,696 B`, `LLVMipo=0`), `runtime` ReleaseSafe & ReleaseFast (`x86-64-v2`), `tsfgc` ReleaseSafe.
  - Windows SDK repackaged with `buildWindowsX64ProductSdk(..., { includeToolchain: false, includeLavapipe: false })`: `82` files, stripped `lib/tsfg_runtime.lib` `5,873,664 B`, core runtime+lib set `18,689,540 B` (`17.82 MB < 30 MB`), `SYNC_PAIRS=24 HASH_MISMATCH=0`, `0` stray `zig-out` in `tcfg`.
- **Test & Gate Results**:
  - `go test ./internal/tsfg/... ./cmd/tsfg-frontend/...`: `11/11` tested packages PASS (`schema` has no test files).
  - `tests/gpu/p4-4a-gpu-v3-bindless-indirect.test.mjs`: `3/3` PASS + live Lavapipe Zig tests `2/2` PASS (`vulkan-gpu.test_0`, `gpu.tests.test_0`).
  - `tests/ecs/p4-4b-ecs-v4-and-coro-race.test.mjs`: `2/2` PASS (`VM === Stencil === AOT`).
  - `tests/devtools/p4-4c-lsp-dod-and-wave-topology.test.mjs`: `4/4` PASS; `native-lsp-launch.test.mjs`: `3/3` PASS; `vscode-extension-and-cli-dx.test.mjs`: `5/5` PASS.
  - `tests/devtools/module-graph-and-prelude-parity.test.mjs`: `3/3` PASS.
  - `runtime` `zig build test --summary all`: `17/17` steps, `2,418/2,418` PASS (`0` fail, `0` leaks).
  - `tooling/tsfgc` `zig build test --summary all`: `4/4` steps, `76/76` PASS (`0` fail, `0` leaks).
  - `tests/acceptance/surface/run-aot-diff.mjs`: `200/200 MATCH` (`87.2s`, `0` DIFF/ERR/SKIP).
  - Win64 PE / ISA: `tsfg-vm.exe` (`647,961` L) `fma=0 avx=0`; `tsfg_runtime.dll` (`791,221` L) `fma=0 avx=0`; `tsfg_runtime.dll` imports `KERNEL32.dll` + `ntdll.dll` only; max `DISPATCH_TABLE*.run` `1,530 B` (`<= 32,768 B`, `182` handlers, `0` `callq`); `docs/benchmarks.md` Round 11 slice intact (`9,798 B`, SHA-256 `10559884f5eb31ea70e3b62ca59a125cde7765e3019953b4aabf4b5d946a795e`).
- **GPU Backend Verification Scope (Exact)**:
  - **SPIR-V 1.5**: real MLIR SPIR-V 1.5 + automatic `OpDecorate NonUniform` + `spirv-val --target-env vulkan1.2` PASS.
  - **HLSL SM 6.6**: real transpilation (`NonUniformResourceIndex` on divergent accesses) + `dxc -T cs_6_6` PASS.
  - **Vulkan 1.3 / Lavapipe**: live runtime execution PASS (`2/2`).
  - **MSL 3.0 & WGSL 1.0**: offline source emission verified (Mega-Buffer page-table fallback + WebGPU multi-texture Bindless static reject); no Apple/WebGPU compiler or hardware runs on this host.
  - **Mirror columns & `DispatchIndirect` 2-pass**: mock 7-function delegate unit tests PASS (`0 B` intermediate PCIe copy across 60 frames; `0 B` CPU pre-pack copy / inter-frame readback wait across 256+ chunks).
  - **4 SDK adapters (`d3d12`, `metal`, `webgpu`, `godot_rd`)**: syntax-only `clang-cl /W4 /WX /Zs` PASS (C and C++20); no native D3D12/Metal/WebGPU/Godot hardware runs claimed.
- **Wave P4-5 Remediation Summary (`7ccf4a4a` / `716c8aa6`)**:
  - Live Lavapipe `VulkanBackendVtable` + `GpuMirrorTable` (`60` frames, `256`-chunk `vkCmdDispatchIndirect` 2-pass, `>16` binding dynamic descriptor pool, `CAT_GPU` spans) verified via `p4-4a` (`5/5`) and `runtime` `zig build test`.
  - Read-only HLSL `StructuredBuffer<float4>` + WGSL aliased bindless Mega-Buffer (`tsfg_page_table`/`tsfg_mega_Vec4f`) verified via `dxc -T cs_6_6` and `spirv-val --target-env vulkan1.2`.
  - `Accumulate<C>` 10-scalar + `Vec2f/3f/4f` decomposition, monotonic `local_seq` (`10` `tsfg_rt_call_host_fn` emits), and `DynamicEcsWorld` merge verified via `p4-4b` (`3/3`).
  - `.tmeta 1.6.0` canonical sorted `dodLayouts` (`component`, `value`, `abi_struct`, `coroutine`) verified via `p4-4c` (`5/5`).
  - Fixed `runtime/c-abi/engine.zig:1317` 32-bit `wasm32` clamp (`@as(u64, std.math.maxInt(i64))`).
