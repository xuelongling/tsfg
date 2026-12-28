<!-- SPDX-License-Identifier: MIT -->

# ECP 2026-0020: Cross-Platform GPU Compute v3, Bindless ECS v4, and DOD Layout Contracts

Status: accepted
Owner: @xuelongling
Affected boundaries: compatibility-window, contract-schema, durable-decision

## Context

`tsfg` (`dev` baseline `31df4a4c838ef786cc0c11fa0555165ed3918592`) has completed Waves P4-1 through P4-3 of the P4 productivity, GPU, and ecosystem roadmap: replayable DAP/telemetry, ergonomic `@value` containers, `VersionedCodec<T>` (`TSFGVC01`), four-language bindgen (`C`/`C++`/`Zig`/`Rust`), and zero-copy ECS column span bridges. Wave P4-4 delivers cross-platform GPU Compute v3, deterministic parallel ECS v4 with SIMD spatial acceleration and structured value-coroutine combinators, and team-scale IDE diagnostics.

Three contract metadata gaps block cross-tool parity across the compiler, runtime, and IDE without modifying the bytecode wire format:

1. **Multi-target GPU kernel and bindless layout reflection**: Existing `tsfg.tmeta` `1.5.0` omits `@gpu_kernel` reflection metadata (`KernelLayoutSpec`), leaving offline shader compilation (`spirv`, `msl`, `wgsl`, `hlsl`), host RHI delegation via `TsfgComputeBackendDesc`, typed `u32`-indexed Bindless arrays, compiler-emitted `NonUniform` divergence markers, `DispatchIndirect` capabilities, and WebGPU 1.0 Mega-Buffer virtual page-table fallback flags unverified across producer and consumer boundaries.
2. **Deterministic deferred delta channels (`Accumulate<C>`)**: Parallel ECS v4 requires static metadata identifying each system's `Accumulate<C>` target component, field, and associative reduction operation so schedulers and tooling can verify Wave barrier merge graphs without runtime atomic locks or non-deterministic CAS.
3. **Data-oriented layout reflection for IDE diagnostics**: Team-scale IDE Inlay Hints (byte size, alignment, padding bytes, SoA column count) and field-reorder QuickFixes need canonical `dodLayouts` entries in `.tmeta` emitted consistently from DataLayout analysis rather than re-derived heuristically in editor clients.

This proposal specifies the additive `tsfg.tmeta` `1.6.0` contract extension (`gpuKernels`, `accumulateQueries`, and `dodLayouts`) and records the durable architectural decisions in `docs/adr/0031-cross-platform-gpu-v3-bindless-and-deterministic-ecs-v4.md`. `tsfg.r05-bytecode` (`3.1.0`, opcodes `0..195`), `tsfg.hir` (`0.15.0`), `tsfg.abi` (`1.4.0`), and all 11 other registered contract families remain unchanged.

## Goals

1. **Optional `gpuKernels` reflection table in `tsfg.tmeta` `1.6.0`**:
   - Add an optional `gpuKernels` array of `KernelLayoutSpec` entries sorted canonically by `name` ascending.
   - Define each entry with `name` (non-empty unique string), `workgroupSize` (3-element positive integer array `[x, y, z]`), `pushConstantBytes` (integer in `0..128`), `usesSubgroups` (boolean), `indirectDispatch` (boolean), `webgpuMegaBuffer` (boolean), and `bindings` (array sorted by `binding` ascending, each carrying `binding`, `name`, `kind`, `access`, `isBindless`, and `nonUniformIndex`).
   - Support descriptor kinds `storage_buffer`, `uniform_buffer`, `sampled_texture_2d`, `storage_texture_2d`, `sampler`, `bindless_buffer_array`, and `bindless_texture_2d_array` with access modes `readonly`, `writeonly`, and `readwrite`, rejecting raw 64-bit buffer device address (BDA) pointer bindings.
2. **Optional `accumulateQueries` reflection table in `tsfg.tmeta` `1.6.0`**:
   - Add an optional `accumulateQueries` array recording deterministic `Accumulate<C>` system parameters, sorted canonically by `(systemName, compName, fieldName, opKind)`.
   - Define each entry with `systemName`, `compName`, `fieldName` (non-empty strings), and `opKind` in `{add, and, max, min, mul, or, sub, xor}`.
3. **Optional `dodLayouts` reflection table in `tsfg.tmeta` `1.6.0`**:
   - Add an optional `dodLayouts` array supporting IDE DOD layout Inlay Hints and `@stage` conflict topology inspection, sorted canonically by unique `typeName` ascending.
   - Define each entry with `typeName` (non-empty unique string), `kind` in `{abi_struct, component, coroutine, struct, value}`, `byteSize` (non-negative integer), `alignment` (positive power-of-two integer), `paddingBytes` (non-negative integer `<= byteSize`), and `soaCols` (non-negative integer).
4. **Durable GPU Compute v3 and ECS v4 architecture (`ADR-0031`)**:
   - Record zero embedded RHI inside `libtsfg_runtime`, the stateless 7-function `TsfgComputeBackendDesc` host delegation vtable, GPU-resident dirty-tracked mirror columns (`GPU_AUTHORITATIVE`), typed `u32` Bindless with automatic `NonUniform` divergence injection, WebGPU 1.0 Mega-Buffer fallback, `DispatchIndirect`, 4-tuple sharded `Accumulate<C>` merges, native SIMD CoW `SpatialGrid`/`StaticBVH`, and Form B `race`/`all` reverse-lexical cancellation.
5. **Minimal contract scope**:
   - Bump only `tsfg.tmeta` (`1.5.0` -> `1.6.0`) in `contracts/` and `contracts/registry.json`, synchronizing `CURRENT_CONTRACT_SET_ID`, `SCHEMA_TMETA`, validators, and fixtures while keeping all 11 other registered contract families unchanged.

## Non-goals

1. **Bytecode wire format or opcode modifications**: `tsfg.r05-bytecode` remains at `3.1.0`, `TSFGR05B` disk encoding and opcodes `0..195` stay byte-identical, and no new VM opcodes or trap codes are added.
2. **HIR, ABI, or `TsfgVal` layout changes**: `tsfg.hir` remains at `0.15.0`, `tsfg.abi` remains at `1.4.0`, and `include/tsfg_runtime.h` keeps existing public ABI structs unchanged.
3. **Embedding an RHI or shader compiler in `libtsfg_runtime`**: DXC, Tint, SPIRV-Cross, MoltenVK, Dawn, LLVM, and graphics DLL imports stay strictly excluded from `libtsfg_runtime`; host delegation operates solely through `TsfgComputeBackendDesc`, and the built-in dynamic Vulkan/Lavapipe self-test backend compiles out on `ios-arm64` and `wasm32-web`.
4. **Raw 64-bit GPU device pointers or background threads**: `@gpu_kernel` disallows raw 64-bit BDA pointer arithmetic, and runtime execution introduces zero background threads; GPU delegation, parallel ECS barriers, and coroutine combinators remain explicitly frame-stepped.
5. **Cross-vendor floating-point determinism guarantees for GPU subgroup ops**: GPU subgroup reductions operate under an explicit opt-in GPU non-determinism contract; CPU ECS v4 `Accumulate<C>` preserves bit-exact `1`-thread == `16`-thread `world.stateHash()`.

## Affected contracts

1. **`contracts/tmeta.schema.json` & `contracts/tmeta.md` (`tsfg.tmeta` `1.5.0` -> `1.6.0`)**:
   - Extends `optionalPayload` to `["accumulateQueries","coroutines","dodLayouts","functionHashes","gpuKernels"]`.
   - Updates `reflectionDigestAlgorithm` to `"sha256(utf8(tsfg.reflection.v1 NUL canonical({abiHash,[accumulateQueries],components,[coroutines],[dodLayouts],[functionHashes],functions,[gpuKernels],queries,target,types})))"`.
   - Adds `gpuKernelLayout`, `accumulateQueryLayout`, and `dodLayout` descriptor sections and `limits.maxAccumulateQueries` (`4096`), `limits.maxDodLayouts` (`4096`), and `limits.maxGpuKernels` (`4096`).
   - Preserves envelope `version: 1`, `family: "tsfg.tmeta"`, existing payload keys, `coroutines`, `functionHashes`, `fixedBlobFieldKind`, target/ISA models, and RF-01 determinism.
2. **`contracts/registry.json`, mirrors, fixtures, and `ADR-0031`**:
   - Advances only `tsfg.tmeta` `semver` to `1.6.0` and updates its canonical RFC 8785 JCS `schemaHash`.
   - Synchronizes `CURRENT_CONTRACT_SET_ID`, `SCHEMA_TMETA`, and fail-closed optional validators across `runtime/identity.zig`, `compiler/tsfg-identity.mjs`, `compiler/protocols.mjs`, `runtime/protocols.zig`, `tooling/tsfgc/pkg-tmeta-policy.zig`, `tests/fixtures/r04/valid.tmeta`, and `tests/r00/contract-compatibility-fixtures.mjs`.
   - Documents the durable architectural decision in `docs/adr/0031-cross-platform-gpu-v3-bindless-and-deterministic-ecs-v4.md`.
3. **Unchanged registered contract families (11 of 12)**:
   - `tsfg.abi`: `1.4.0` (`exact`, `sha256:83f9245411a14fbc8a6924c677ae51b23f76fe96e36b8600d6bba839ee78cb41`) — unchanged.
   - `tsfg.bytecode`: `0.12.0` (`exact`, `sha256:fec456a47f509480d96f65e5c03d465c7c204d60f09630e71b19c714d4aaafa7`) — unchanged.
   - `tsfg.compiler-service`: `1.1.0` (`exact`, `sha256:5bae069488b608e440de05c6b1f67590f38c13e3d66a8b355eaa7cc5377c3f0f`) — unchanged.
   - `tsfg.core-ir-exchange`: `1.0.0` (`exact`, `sha256:f62ad55e4b8879de91097bb1a4824f076e165d1278c9a0cf1f1cf0e668c19f5c`) — unchanged.
   - `tsfg.frontend-snapshot`: `0.10.0` (`exact`, `sha256:0e3c00251aee18dafe09074ce50634a2f8f5e3143a03afa91d24310f4f3cdcd9`) — unchanged.
   - `tsfg.hir`: `0.15.0` (`exact`, `sha256:e9bb96850052241521904f7c64184e078a73ef808ef2527c60e8bde92a0e7cb5`) — unchanged.
   - `tsfg.module-reload`: `1.1.0` (`exact`, `sha256:21005e9dabd89e08a350f18c820f4991bc3d768a6d8cf6b4f5e8b71551883eed`) — unchanged.
   - `tsfg.native-patch`: `1.3.0` (`exact`, `sha256:46cd1fcad1780111f77c6fa15e50283ccc837fb9d89fbcf0e1a571735faa0bcd`) — unchanged.
   - `tsfg.package`: `1.3.0` (`backward`, `sha256:eb9850249c63dfde5d148beb4b7846cbfead998c427ef4ce5455fd46693c824e`) — unchanged.
   - `tsfg.patch-package`: `1.0.0` (`exact`, `sha256:0be1acf454d9a5775c91c8d7d58a32c9ffe7f15c70101096a0cf14c3f7195ea6`) — unchanged.
   - `tsfg.r05-bytecode`: `3.1.0` (`backward`, `sha256:00275ea64709f40285819c9c97f9051711f73f0bbf54bb71c0e512ff269e990b`) — unchanged.

## Alternatives

1. **Embedding a custom cross-platform RHI or bundling MoltenVK / Dawn / DXC / Tint inside `libtsfg_runtime`**:
   - Rejected because it bloats binary size, introduces heavy third-party license and platform-signing burdens, duplicates host engine command encoders (Godot `RenderingDevice`, D3D12, Metal, WebGPU), and breaks the zero-graphics-DLL boundary of `libtsfg_runtime`.
2. **Exposing raw 64-bit GPU buffer device addresses (BDA) inside `@gpu_kernel`**:
   - Rejected because raw pointer arithmetic defeats bounds safety, breaks WebGPU 1.0 portability, and complicates driver-portable indirect culling. Typed `u32`-indexed `BindlessBuffers<T>` / `BindlessTextures2D<F>` with compiler-emitted `NonUniform` annotations and a WebGPU Mega-Buffer page-table fallback preserve safety and portability.
3. **Runtime atomic locks or CAS on `Lookup<Write<C>>` for parallel ECS reductions**:
   - Rejected because execution-order races break deterministic `world.stateHash()` replay across thread counts. Sharded thread-local `Accumulate<C>` merged by `(system_idx, worker_chunk_order, local_seq, target_entity)` guarantees bit-exact determinism.
4. **Creating separate sidecar contract families instead of extending optional `tsfg.tmeta` sections**:
   - Rejected because splitting kernel, accumulator, and DOD layout reflection out of `tsfg.tmeta` fragments RF-01 digest integrity and forces consumers to synchronize three extra envelope versions when `tsfg.tmeta` already serves as the single canonical metadata envelope.

## Compatibility

1. **Exact-match contract advancement for `tsfg.tmeta`**: `tsfg.tmeta` remains an `exact` development-format family; `contracts/tmeta.schema.json`, `contracts/registry.json`, `runtime/identity.zig`, `compiler/tsfg-identity.mjs`, `tests/r00/contract-compatibility-fixtures.mjs`, and `tests/fixtures/r04/valid.tmeta` advance together to `1.6.0` and the new `Contract Set ID`.
2. **Optional payload sections preserve existing projections**: Envelopes omitting `gpuKernels`, `accumulateQueries`, and `dodLayouts` remain valid `tsfg.tmeta` `1.6.0` artifacts and retain identical canonical `reflectionDigest` inputs over `{abiHash,components,[coroutines],[functionHashes],functions,queries,target,types}`. Empty optional arrays are omitted canonically.
3. **Legacy Core IR sidecar normalization**: `tooling/tsfgc/pkg-tmeta-policy.zig` normalizes legacy `tsfg.unified-tmeta` `gpuKernels` entries (`workgroupSize` integer scalar and `addressSpace` binding tags) into canonical `tsfg.tmeta` `1.6.0` `KernelLayoutSpec` shape while validating canonical envelopes fail-closed.
4. **Unchanged bytecode and public C-ABI**: Existing verified bytecode payloads targeting `tsfg.r05-bytecode` `3.1.0`, `tsfg.hir` `0.15.0`, `tsfg.abi` `1.4.0`, and `include/tsfg_runtime.h` require zero wire migration.

## Migration and rollback

1. **Two-stage governed commit sequence**:
   - **Commit 1 (this base commit)**: Commit `docs/proposals/2026-0020-p4-gpu-v3-bindless-ecs-v4-and-dod-contracts.md` (`Status: accepted`) alone onto `dev`. This proposal stays frozen in all subsequent commits.
   - **Commit 2 (contract bump, `ADR-0031`, and mirrors)**: Reference `ECP: docs/proposals/2026-0020-p4-gpu-v3-bindless-ecs-v4-and-dod-contracts.md`; update `contracts/tmeta.schema.json`, `contracts/tmeta.md`, `contracts/registry.json`, `docs/adr/0031-cross-platform-gpu-v3-bindless-and-deterministic-ecs-v4.md`, `compiler/tsfg-identity.mjs`, `compiler/protocols.mjs`, `runtime/identity.zig`, `runtime/protocols.zig`, `tooling/tsfgc/pkg-tmeta-policy.zig`, `tests/fixtures/r04/valid.tmeta`, and `tests/r00/contract-compatibility-fixtures.mjs`; rebuild and synchronize runtime/CLI binaries containing compiled contract IDs.
   - **Subsequent Wave P4-4 implementation commits**: Deliver GPU Compute v3 (`--gpu-targets`, `TsfgComputeBackendDesc`, `include/extras/` adapters, Bindless/auto-`NonUniform`/`DispatchIndirect`/Mega-Buffer fallback), ECS v4 (`Accumulate<C>`, SIMD CoW `SpatialGrid`/`StaticBVH`, Form B `race`/`all`), and LSP/IDE features (references, rename, DOD Inlay Hints, `@stage` Wave topology panel).
2. **Rollback**:
   - Reverting Wave P4-4 implementation commits disables the new GPU v3, ECS v4, and IDE features without affecting `tsfg.r05-bytecode` `3.1.0` or existing C-ABI consumers. Reverting Commit 2 cleanly restores `tsfg.tmeta` `1.5.0` and the prior `Contract Set ID` at `31df4a4c838ef786cc0c11fa0555165ed3918592`.

## Security and licensing

1. **Zero new third-party dependencies**: All schema, validator, adapter, runtime, compiler, and tooling work uses first-party MIT code under the locked Zig `0.17.1`, LLVM `22.1.8`, and Node.js `24.20.0` toolchain closure.
2. **Fail-closed metadata validation**: Both JS (`compiler/protocols.mjs`) and Zig (`runtime/protocols.zig`) reject non-canonical JCS envelopes, duplicate kernel names, duplicate binding slots, zero or non-3-element `workgroupSize`, `pushConstantBytes > 128`, invalid binding `kind`/`access` enums, empty `systemName`/`compName`/`fieldName`/`typeName`, invalid `opKind`/`kind` enums, non-power-of-two `alignment`, `paddingBytes > byteSize`, and duplicate `dodLayouts` `typeName` entries.
3. **Memory-safe host delegation**: `TsfgComputeBackendDesc` uses `struct_size` versioning, typed `u32` bindless indices (forbidding raw 64-bit BDA pointer arithmetic), opaque host command handles, and explicit `W^X` compliance with zero dynamic code generation.
4. **Repository policy compliance**: All added and modified files use UTF-8 without BOM, LF line endings, line-1 MIT SPDX headers on annotatable files, ASCII lowercase kebab-case paths, and remain within `eng/workspace-policy.json` bounds with zero host-specific absolute paths in repository docs.

## Verification evidence

Commits referencing this accepted ECP must provide passing automated evidence for:

1. **Commit 1 proposal gate**: `eng/ecp-gate.mjs` exits `0` (`status: "passed"`, `issues: []`) against `31df4a4c838ef786cc0c11fa0555165ed3918592`, and the file satisfies UTF-8 no BOM, LF, SPDX MIT, and zero host-absolute path checks.
2. **Commit 2 contract bump and mirrors**: `eng/ecp-gate.mjs` exits `0` (`status: "passed"`, `issues: []`) against Commit 1 with `ECP: docs/proposals/2026-0020-p4-gpu-v3-bindless-ecs-v4-and-dod-contracts.md`; `runtime` and `tooling/tsfgc` `zig build test` pass with zero leaks; `tests/r00/contract-compatibility-cli.test.mjs`, `tests/abi/contract-kit.test.mjs`, and `tests/abi/protocols-and-rf01.test.mjs` pass confirming JS/Zig parity and `1.6.0` optional-section validation.
3. **Wave P4-4 implementation acceptance**: Single `@gpu_kernel` compiles offline across `spirv`, `msl`, `wgsl`, and `hlsl` with `0` intermediate PCIe copy bytes across 60 GPU-resident frames and automatic `NonUniform` disassembly verification; 16-thread parallel `Accumulate<Health>` matches 1-thread `world.stateHash()` bit-for-bit after 60 frames; `SpatialGrid`/`StaticBVH`, Form B `race`/`all` reverse-lexical cancel, and LSP references/rename/hints/topology suites pass cleanly.

## Decision

Accepted by owner `@xuelongling` on 2026-12-28 onto the `dev` baseline (`31df4a4c838ef786cc0c11fa0555165ed3918592`). Authorized for Wave P4-4 Stage P4-4.0 (additive `tsfg.tmeta` `1.5.0` -> `1.6.0` contract bump for optional `gpuKernels`, `accumulateQueries`, and `dodLayouts`, `ADR-0031`, and JS/Zig/tooling mirror synchronization) followed by GPU Compute v3, ECS v4, and IDE implementation, leaving `tsfg.r05-bytecode` (`3.1.0`), `tsfg.hir` (`0.15.0`), `tsfg.abi` (`1.4.0`), and the 11 other registered contract families unchanged.
