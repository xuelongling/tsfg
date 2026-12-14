<!-- SPDX-License-Identifier: MIT -->

# ECP 2026-0013: Host Resource Delegation, Frame-End Batch Hot-Reload, and Signed Production Live Patching

Status: draft
Owner: @ifeuille
Affected boundaries: contract-schema, compatibility-window, tier-1, release-security, durable-decision

## Context

`tsfg` (`dev` baseline `8e98f4b0`, `v1.0.0-rc.3+`) pairs a persistent incremental Go TypeScript 7.0.2 frontend (`tsfg-frontend`), an in-process C++20/MLIR/LLVM backend (`libtsfg_core_ir`), a native Zig 0.16 Master CLI (`tooling/tsfgc/`), and a zero-dependency pure Zig runtime (`runtime/`) delivering `VM === AOT(x86-64-v2) === AOT(avx2)` IEEE-754 bitwise determinism, dual-plane memory isolation, `DynamicEcsWorld` SoA/AoS storage, Vulkan 1.3 compute dispatch, and `FunctionCell` function-level hot replacement.

Empirical primary-source auditing of the `8e98f4b0` codebase identified four structural gaps blocking commercial host-engine embedding, multi-module Live Coding stability, and `W^X`-compliant online live patching:

1. **Uncoupled and exclusive internal thread pool and Vulkan device**:
   - `TsfgEngine` (`runtime/c-abi/engine.zig`) embeds `WorkStealingJobSystem` (`runtime/ecs/work-stealing-pool.zig`), lazy `PersistentThreadPool`, and `gpu_device: ?VulkanGpuDevice`, yet exposes zero C-ABI hooks in `include/tsfg_runtime.h` to delegate ECS parallel waves to an embedding engine's job scheduler or to borrow a host `VkDevice`/`VkQueue`/`VkBuffer` without cross-device buffer copies.
   - `VulkanGpuDevice.initWithOptions` (`runtime/gpu/compute-dispatch.zig`) mutates process-wide `VK_ICD_FILENAMES` when selecting software ICDs and unconditionally destroys `VkDevice` and `VkInstance` in `deinit()`, while physical GPU certification (`W5`) across discrete and integrated vendor drivers is not yet gated alongside Mesa Lavapipe.
2. **Non-atomic per-function hot-reload RPCs, split-brain C-ABI module loading, and missing frame-end quiescent barrier**:
   - `tooling/tsfgc/watch/hot-reload-service.zig` polls only a single entry source file (`abs_watch`) and loops `for (diff.changed)` issuing `N` separate `patch_bytecode` or `patch_native` JSON-RPCs. The runtime re-verifies the same `TSFGR05B` bytecode payload or calls `openLibrary` on the same `hot-dll`/`hot-so` `N` times and swaps `FunctionCell.current` pointers immediately one by one without a frame-end barrier, risking mid-frame mixed-generation execution and torn partial state if function `K` fails contract validation after `1..K-1` already swapped.
   - `tooling/tsfgc/watch/module-tx.zig` is unwired in `hot-reload-service.zig` (static schema changes abort with `r09-static-schema-mismatch`), `tsfgc build --watch` (`tooling/tsfgc/workspace-build.zig`) lacks a sliding quiet-period debounce window and directory-tree discovery for newly added modules, and public C-ABI `tsfg_engine_load_module_ex` / `tsfg_engine_load_hot_library_ex` bypass `eng.hot` (`HotReloadRuntime`).
   - `compiler/core-ir/unified/bytecode/` (`emitUnifiedBytecode`) currently emits `@component` entries in `.tmeta` with only `{ id, name, numericTypeId, layoutHash }` (omitting `HirField` descriptors), and `DynamicColumn` (`runtime/ecs/archetype-storage.zig`, `CHUNK_CAP = 64`) maintains a dual-layer `field_buffers` (16-byte-aligned SoA) + `data` (packed AoS) invariant with borrowed `field_specs` slices that lacks an in-place column schema migrator.
3. **Undifferentiated development vs shipping AOT call indirection**:
   - `compiler/core-ir/unified/aot/` currently offers only all-indirect `tsfg.call_hot` (`AutoHashMap` + `SpinLock` lease lookup, blocking MLIR inlining) or `--direct-calls` (where `TsfgFuncInlinerInterface` still blocks non-entry-block MLIR inlining due to entry `llvm.alloca`s and `aot-loop-simd.cpp` omits post-`SROA` LLVM function inlining), lacking a shipping `release-patchable` tier that inlines internal helpers while keeping a flat O(1) entry redirect table.
4. **Absence of a `W^X`-compliant signed production live-patching archive (`.tpak`)**:
   - Commercial iOS and console targets prohibit downloading and mapping unsigned dynamic libraries (`hot-dll`/`hot-so` / `.dylib`) at runtime. Production hotfixes require an offline-signed, cold-mounted patch archive carrying pre-verified `TSFGR05B` bytecode and `.tmeta` routed through a zero-lock `PatchRedirectTable` with crash-safe rollback.

## Goals

1. **Host Job-System Delegation, External Vulkan Zero-Copy Sharing, and W5 Physical GPU Gate**:
   - Extend `include/tsfg_runtime.h` with `struct_size`-versioned custom allocator, `TsfgJobDispatcherDesc` (`tsfg_engine_set_job_dispatcher`), and `TsfgExternalVulkanDesc` (`tsfg_engine_bind_external_vulkan`, `tsfg_gpu_import_external_buffer`) while keeping internal `WorkStealingJobSystem` and standalone `VulkanGpuDevice` as zero-config defaults.
   - Bind per-slot `tls_current_worker_arena` and `tls_current_worker_id` (`0 .. max_worker_slots - 1`) across host worker callbacks (and fix single-worker TLS arena binding in `runtime/ecs/query-engine.zig`) so `(system_idx, chunk_id, row_idx, local_seq)` deterministic replay produces bit-identical world digests regardless of scheduler backend.
   - Add ownership flags (`owns_loader`, `owns_instance`, `owns_device`) to `VulkanGpuDevice`, avoid mutating process-wide `VK_ICD_FILENAMES` in borrowed mode, and establish the W5 multi-vendor physical GPU Vulkan 1.3 conformance suite (NVIDIA, AMD, Intel) alongside headless Mesa Lavapipe CI.
2. **Three-Tier AOT Profiles (`dev-hotreload`, `release-patchable`, `release-lto`) and `.tmeta`-Driven Dual-Layer ECS `SoA+AoS` Migration**:
   - Add `--profile=dev-hotreload | release-patchable | release-lto` across `include/tsfg_core_ir.h`, `compiler/core-ir/unified/aot/`, and `tooling/tsfgc/`:
     - `dev-hotreload`: full `FunctionCell` indirection for sub-second arbitrary function patching;
     - `release-patchable`: direct static intra-module calls with post-`SROA` LLVM inlining and strict loop SIMD, plus a cache-aligned flat `PatchRedirectTable` (`1` pointer load, zero hash lookup or lock) at `@system` and module export boundaries;
     - `release-lto`: whole-module direct static calls, `InternalLinkage` on non-exported functions, cross-function LLVM inlining/LTO, and zero redirect table.
   - Emit full `@component` field descriptors (`name`, `type`, `offset`, `byteSize`, `alignment`, `defaultVal`, `stride`, `layoutHash`) in `.tmeta` (`compiler/core-ir/unified/bytecode/` and `tooling/tsfgc/pkg-tmeta-policy.zig`), and implement borrow-checked, OOM-safe dual-layer (`field_buffers` SoA + `data` AoS) in-place column schema migration on `DynamicEcsWorld` (`runtime/ecs/schema-migrate.zig`).
3. **Directory-Tree Debounced Watch and Frame-End Atomic `BatchReloadTx` Live Coding**:
   - Upgrade `tooling/tsfgc/watch/` (serving both `tsfgc watch` and `tsfgc build --watch`) to recursive workspace directory-tree watching with an `80 ms` sliding quiet-period debounce window, `TSFGIPC1` `OpInvalidatePaths` cache eviction, and reverse-dependency caller expansion.
   - Replace per-function RPC loops with two-phase `BatchReloadTx` (`patch_batch_stage` / `patch_batch_native` + wired multi-module topological `ModuleReloadTx`): verify `TSFGR05B` bytecode or open `hot-dll`/`hot-so` once per batch, pre-validate every contract and schema diff all-or-nothing into `pending_hot_batch`, and commit atomically at the host's frame-end quiescent hook `tsfg_engine_commit_pending_hot_reload(TsfgEngineHandle)`.
4. **Signed `.tpak` Production Live Patching and Crash-Safe Rollback**:
   - Define the binary `.tpak` (`0x4B415054`, `"TPAK"`) container with mandatory `std.crypto.sign.Ed25519` (`verifyStrict`) signature block, `PatchManifest` (`base_abi_hash`, monotonic `patch_seq`, section SHA-256 digests), `TSFGR05B` bytecode section, `.tmeta` section, and optional open-platform-only `SignedNativeSection` (prohibited on iOS/console profiles).
   - Provide `tsfgc pack-patch` (`tooling/tsfgc/cmd-tpak.zig`) and cold-mount C-ABI `tsfg_engine_mount_patch_package` / `tsfg_engine_rollback_patch_package` (`runtime/hot-reload/tpak-loader.zig`), routing patched `@system` and export slots in `PatchRedirectTable` to the unified `AOT -> VM` adapter (shared with `ECP 2026-0014`) while maintaining `active_tpak` / `last_known_good_tpak` crash-sentinel rollback and ARM64 deterministic math rules.

## Non-goals

1. **Freezing upstream `typescript-go` (`tsgo`) or Zig toolchain tracking**: `tsfg` continues tracking upstream Go TypeScript 7.0+ and Zig 0.16+; binary compatibility across upgrades is enforced through `tooling/conformance/`, `tests/r00/`, and mutation fuzzing over `TSFGHIR2`, `TSFGR05B` bytecode, `.tmeta`, and `.tpak`.
2. **On-Stack Replacement (OSR) of active call frames**: neither `BatchReloadTx` nor `.tpak` migrates currently executing stack frames; all commits occur at frame-end quiescent barriers (`cur_depth == 0`, workers idle) or pre-world lobby cold mount.
3. **Mid-match runtime code injection in commercial production builds**: online `.tpak` mounting is strictly restricted to application startup, login lobby (prior to `DynamicEcsWorld` instantiation), or full-scene teardown transitions.
4. **Adding or removing top-level repository directories or shipping compiler dependencies in `runtime/`**: `tsfg_runtime` remains 100% pure Zig with zero LLVM, MLIR, `libtsfg_core_ir`, Go, or static Vulkan loader dependencies across all 6 SDK target platforms.

## Affected contracts

1. **Host Runtime C-ABI (`include/tsfg_runtime.h`, `contracts/abi.md`, `contracts/abi.schema.json`)**:
   - Advance `TSFG_HOST_API_ABI_VERSION` / `TSFG_RUNTIME_ABI_VERSION` compatibly (appending tail fields to `TsfgHostApi` after `alloc_byte_array` and guarding all new descriptor structs with `uint32_t struct_size`), adding `TsfgAllocatorDesc`, `TsfgJobDispatcherDesc`, `TsfgExternalVulkanDesc`, `tsfg_engine_set_job_dispatcher`, `tsfg_engine_bind_external_vulkan`, `tsfg_gpu_import_external_buffer`, `tsfg_engine_commit_pending_hot_reload`, `tsfg_engine_mount_patch_package`, and `tsfg_engine_rollback_patch_package`.
2. **Reflection, Hot-Reload, and Patch Archive Contracts (`contracts/tmeta.*`, `contracts/compiler-service.*`, `contracts/module-reload.*`, `contracts/native-patch.*`, `contracts/registry.json`)**:
   - Extend `tsfg.tmeta` (`1.0.0` -> `1.1.0`) to carry complete `@component` field layout records (`name`, `type`, `offset`, `byteSize`, `alignment`, `defaultVal`, `stride`, `layoutHash`).
   - Extend `tsfg.compiler-service`, `tsfg.module-reload`, and `tsfg.native-patch` (`1.0.0` -> `1.1.0`) with single-transaction `patch_batch_stage`, `patch_batch_native`, and multi-module DAG + ECS column migration descriptors while preserving single-function legacy envelopes for unit-test backward compatibility.
   - Register the `.tpak` (`tsfg.patch-package` `1.0.0`) envelope contract and atomically refresh RFC 8785 JCS `schemaHash` entries in `contracts/registry.json` alongside `runtime/identity.zig:CURRENT_CONTRACT_SET_ID`.
3. **Core IR In-Process C-ABI (`include/tsfg_core_ir.h`)**:
   - Add 3-tier build profile selection (`TSFG_PROFILE_DEV_HOTRELOAD`, `TSFG_PROFILE_RELEASE_PATCHABLE`, `TSFG_PROFILE_RELEASE_LTO`) and `PatchRedirectTable` symbol metadata emission.
4. **CI Hardware Gate and Durable Architecture Record (`docs/adr/`, `.github/workflows/`)**:
   - Record an ADR for the three-tier AOT profile + signed `.tpak` cold-mount live-patching architecture, and add optional physical-GPU W5 verification workflow hooks without altering hermetic Lavapipe Tier-1 PR blocking defaults.

## Alternatives

1. **Run 100% of commercial builds inside the bytecode interpreter and drop native AOT base binaries**:
   - Rejected because pure interpretation sacrifices `5x-15x` multi-core SIMD throughput on 100,000-entity ECS simulation workloads, defeating `tsfg`'s primary performance charter. Combining a `release-patchable` AOT base binary with `.tpak` `TSFGR05B` bytecode hotfixes keeps 95%+ unpatched code at full native speed while remaining 100% `W^X`-compliant on iOS and consoles.
2. **Destroy and recreate `TsfgEngineHandle` on every multi-file edit during development**:
   - Rejected because full engine resets wipe 100,000+ live ECS entities, camera transforms, and gameplay reproduction state. Frame-end quiescent `BatchReloadTx` + `.tmeta` dual-layer `SoA+AoS` column migration preserves live world state with deterministic All-or-Nothing safety.
3. **Keep per-function streaming RPCs (`for (diff.changed)`) and mutate `FunctionCell` immediately on background threads**:
   - Rejected because uncoordinated mid-frame cell writes cause mixed-version frame tearing (corrupting deterministic frame CRC32 digests) and leave half-patched modules whenever a trailing function fails contract verification.
4. **Introduce OpenSSL or libsodium for `.tpak` cryptographic signature verification**:
   - Rejected because Zig 0.16's standard library provides audited, zero-allocation `std.crypto.sign.Ed25519` (`Signature.verifyStrict`) and `std.crypto.hash.sha2.Sha256`, keeping `tsfg_runtime` 100% self-contained across all 6 desktop and mobile targets.

## Compatibility

1. **Existing C11/C++20 Hosts (`dong`, `flagship-swarm-sim`)**: 100% source and binary compatible when recompiling against `include/tsfg_runtime.h`. Existing `tsfg_engine_create()` callers that do not configure a custom job dispatcher, external Vulkan context, or `.tpak` package retain identical standalone behavior.
2. **Existing Hot-Reload & ECS Unit Suites**: Single-function `publishBytecodeEx` and `publishHotNativeWithStackMap` remain available as `batch_size == 1` wrappers over `BatchReloadTx`. Existing `--profile debug|release` CLI flags map cleanly to `dev-hotreload` and `release-patchable` (with explicit `--profile release-lto` for closed-world builds).
3. **6-Platform Lightweight SDK Closure**: `libtsfg_runtime.a` continues compiling cleanly for `windows-x64`, `linux-x64`, `linux-arm64`, `macos-arm64`, `android-arm64`, `ios-arm64`, and `ohos-arm64` with zero new OS dynamic library dependencies.

## Migration and rollback

Execution is partitioned into additive non-governed slices followed by ECP-gated contract cutover, while first splitting over-ceiling files (`runtime/c-abi/engine.zig`, `runtime/core/values.zig`, `tooling/tsfgc/args.zig`, `tooling/tsfgc/workspace-build.zig`) below the `<= 1,200` LOC production limit:

1. **Step 1 (Additive Internal Infrastructure, `ECP: none`)**:
   - Split over-ceiling runtime/CLI files into bounded modules (`loader-abi.zig`, `host-types.zig`, `batch-publish.zig`, `ecs/schema-migrate.zig`, `gpu/external-device.zig`, `watch/workspace-watcher.zig`).
   - Land internal `BatchReloadTx` staging, directory-tree `80 ms` debounce watcher, frame-end `tsfg_engine_commit_pending_hot_reload`, dual-layer `DynamicColumn` `SoA+AoS` column migration, host job/Vulkan delegation C-ABI, and 3-tier AOT `PatchRedirectTable` emission behind additive flags while preserving existing wire schemas.
2. **Step 2 (Governed Contract Cutover & `.tpak` Activation, gated on `Status: accepted` of `ECP 2026-0013`)**:
   - Atomically update `contracts/*.schema.json`, `contracts/*.md`, `contracts/registry.json`, and `runtime/identity.zig:CURRENT_CONTRACT_SET_ID`, land `tsfgc pack-patch` + `tpak-loader.zig`, rebuild `.tpkg` fixtures, and record the `.tpak` + 3-tier AOT ADR.

**Rollback**:
- Every Step 1 slice is additive and independently revertible via `git revert` on `dev`.
- At runtime in production deployments, `tpak-loader.zig` enforces fail-closed pre-mount verification and maintains `active_tpak` + `last_known_good_tpak` dual slots: any Ed25519 failure, `base_abi_hash` mismatch, bytecode verifier error, or first-session uncaught `TsfgTrapCode` / crash-sentinel trip atomically reverts `PatchRedirectTable` to `last_known_good_tpak` or the unpatched native AOT base binary.

## Security and licensing

1. **Zero new third-party dependencies or licenses**: All new runtime, compiler, and CLI modules are 100% first-party `MIT` code in `tcfg` (using Zig 0.16 stdlib `std.crypto.sign.Ed25519` and `Sha256`).
2. **Fail-closed `.tpak` verification before parsing or execution**: `tsfg_engine_mount_patch_package` strictly executes (a) 64-byte header magic/size bounds checks, (b) cofactorless RFC 8032 / ZIP-215 `Ed25519.Signature.verifyStrict` over header + manifest + section table using the host-supplied 32-byte public key, (c) `base_abi_hash` exact match and monotonic `patch_seq >= active_patch_seq` anti-rollback enforcement, (d) per-section SHA-256 verification, and (e) full `verifyAndPredecode` static `TSFGR05B` bytecode verification (including 3-color DFS fuel-stripped CFG acyclicity) before binding any `PatchRedirectTable` entry.
3. **`W^X` store compliance**: `tsfgc pack-patch --platform ios|console` statically rejects `SignedNativeSection` emission, and `tsfg_runtime` compiled for iOS/console targets compiles out dynamic native patch loading inside `tpak-loader.zig`.
4. **Borrowed resource isolation**: External `VkDevice`/`VkBuffer` handles and host worker threads never transfer ownership to `tsfg_runtime`, never mutate global environment variables (`VK_ICD_FILENAMES`), and reject ECS schema migration whenever `chunk.hasActiveBorrows()` is non-zero.

## Verification evidence

Implementation pull requests referencing this ECP must provide green automated evidence for:

1. **M1 — Multi-Module `BatchReloadTx` & Frame-End Quiescence (`runtime/hot-reload/`, `tooling/tsfgc/watch/`)**:
   - Concurrent edit test across 3 modules and 12 mutually calling functions under 60 FPS multi-threaded simulation: verify zero mid-frame mixed-generation execution (deterministic frame CRC32 transitions cleanly on the exact commit frame) and 100% All-or-Nothing rollback (injecting a contract mismatch into function #12 leaves functions #1..#11 untouched).
2. **M2 — `.tmeta` Dual-Layer ECS `SoA+AoS` In-Place Migration (`runtime/ecs/schema-migrate.zig`)**:
   - Mid-run schema evolution on 100,000 live `DynamicEcsWorld` entities (adding 2 fields with defaults, removing 1 field, reordering fields, and widening `f32 -> f64` across multi-module `@system` signature updates): verify 100% survival of existing entity handles and preserved field values, `countSoaPackedMismatches == 0` between `field_buffers` and packed `data`, and zero `GenGc` / `ValueArena` memory leaks (including simulated OOM rollback).
3. **M3 — Host Job Delegation, External Vulkan Zero-Copy & W5 Physical GPU Matrix (`runtime/ecs/`, `runtime/gpu/`)**:
   - C++ host harness injecting a custom thread pool (`max_worker_slots = 8`) and external `VkDevice` + `VkBuffer` into `TsfgEngineHandle`: verify 100,000-entity 60-frame world CRC32 matches internal `WorkStealingJobSystem` bit-for-bit, zero `vkDestroyDevice` on host handles, and 100% pass on `@gpu_kernel` shared-memory/barrier/atomic tests across Mesa Lavapipe CI and qualified physical GPU drivers.
4. **M4 — `release-patchable` Overhead & Signed `.tpak` Lockstep Determinism (`compiler/core-ir/`, `runtime/hot-reload/tpak-loader.zig`)**:
   - Steady-state unpatched `release-patchable` frame time within `<= 1.5%` of `release-lto` on `flagship-swarm-sim`; 100% interception of 1-byte bit-flip mutations across every `.tpak` header/manifest/signature/section byte (250+ fuzz rounds); and bit-for-bit identical world snapshot bytes after 10,000 frames between a `.tpak`-patched (`TSFGR05B` bytecode redirect) client and a freshly compiled `release-lto` native client.
5. **Governance & Policy Gates**:
   - All modified `tcfg` production files `<= 1,200` LOC (tests `<= 1,500` LOC), `workspace-policy` / `contract-compatibility` / `ecp-gate` 100% green, and `tsfgc audit --sdk` passing with 0 violations across lightweight SDK and AOT toolchain bundles.

## Decision

Drafted for human owner (`@ifeuille`) review based on the `8e98f4b0` codebase audit (`ECP 2026-0013` paired with `ECP 2026-0014`). Additive internal refactoring and runtime/compiler infrastructure may proceed under `ECP: none` per `docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md`; governed `contracts/` schema updates, `.tpak` registry activation, and ADR publication remain gated until `@ifeuille` transitions this proposal to `Status: accepted`.
