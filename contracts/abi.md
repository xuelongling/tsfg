<!-- SPDX-License-Identifier: MIT -->

# tsfg.abi 1.4.0 (`.tsfgabi`)

`tsfg.abi` is the canonical single source of truth for DataLayout-driven native
layouts, target C ABI parameter/return classification, calling conventions,
integer extension rules, enum backing types, host runtime C-ABI extensions, and
tsfg ↔ Zig ↔ C binding generation.

## Envelope & Integrity

- Canonical JCS JSON envelope + single LF (`\n`), max 4 MiB.
- Fields: `family` (`"tsfg.abi"`), `version` (`1`), `schemaHash`, `payload`,
  `payloadHash` (`sha256("tsfg.abi.v1\0" + exact payload UTF-8 bytes)`).
- `abiHash` binds the target triple, LLVM DataLayout, calling convention,
  canonical type catalog (sizes, alignments, strides, field offsets, enum
  underlying types, explicit union discriminants), and canonical function
  signatures with explicit parameter/return ABI classifications.

## Layout & ABI Rules

1. **DataLayout-driven layout**: All `size`, `align`, `offset`, `stride`, and
   padding intervals are computed from LLVM `DataLayout`
   (`e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128`).
2. **ABI-safe type domain**:
   - Scalars: `bool` (ABI `u8`, values `0 | 1`), `i8`, `u8`, `i16`, `u16`,
     `i32`, `u32`, `i64`, `u64`, `isize`, `usize`, `f32`, `f64`, `void`.
   - `enum`: explicit integer underlying type (`i8..i64`, `u8..u64`).
   - `struct`: fixed-layout `extern struct` (values, components, explicit
     aggregates).
   - `tagged_union`: explicit discriminant tag + aligned payload layout.
   - `handle`: `Handle<T> = extern struct { index: u32, generation: u32 }`
     (size 8, align 4). Bare GC pointers are rejected.
   - `span` / `read_span`: `extern struct { ptr: *T / *const T, len: usize }`
     (size 16, align 8 on x86_64).
   - `string_view`: `extern struct { ptr: *const u8, len: usize }` (size 16,
     align 8 on x86_64; strict UTF-8 borrowed byte view).
   - `fn_ptr`: fixed C-ABI function pointer with explicit signature.
3. **Windows x64 C ABI classification (`win64_c`)**:
   - Aggregates of byte size `{1, 2, 4, 8}` pass/return by value in a single GP
     register (`RCX, RDX, R8, R9` / `RAX`).
   - Aggregates of any other size (including 12-byte, 16-byte, and >16-byte
     structs) pass indirectly via caller-owned temporary copy (`by_ref_copy`,
     preserving value semantics) and return via hidden `sret` pointer in `RCX`
     (shifting explicit parameters by 1 slot).
   - Sub-32-bit integers carry explicit `signext` / `zeroext` extension rules;
     `bool` carries `zeroext` with canonical `{0, 1}` range.
   - Slots 0..3 map to `RCX/XMM0 .. R9/XMM3`; slot 4+ spill to 8-byte stack
     slots.
4. **Bidirectional Single Source of Truth**:
   - Compiler generates `.zig`, `.d.ts`, and `.h` bindings with static layout
     assertions (`@sizeOf`, `@alignOf`, `@offsetOf`, enum backing checks,
     `_Static_assert`) and runtime `verifyAbiHandshake(abiHash, targetTriple)`.
   - Zig `comptime` exports existing Zig `extern` definitions into identical
     `.tsfgabi` documents.

## Host Runtime C-ABI Extensions (1.1.0, ECP 2026-0013)

`include/tsfg_runtime.h` keeps `TSFG_RUNTIME_ABI_VERSION == 1` and
`TSFG_HOST_API_ABI_VERSION == 1` backward-compatible by guarding every new
descriptor struct with a leading `uint32_t struct_size` field and exporting
additive entrypoints (`libtsfg_runtime.a` exports 209 `tsfg_*` symbols with
zero static Vulkan loader or compiler dependencies):

- **Host Allocator & Job-System Delegation**: `TsfgAllocatorDesc`,
  `TsfgJobDispatcherDesc` (`max_worker_slots` in `1..256`),
  `tsfg_engine_create_with_allocator`, `tsfg_engine_set_allocator`,
  `tsfg_engine_set_job_dispatcher`, `tsfg_engine_dispatch_parallel`, and
  `tsfg_ecs_dispatch_chunk_wave`. Passing `NULL` restores the internal
  allocator or `WorkStealingJobSystem`.
- **External Vulkan 1.3 Borrowed Mode & Zero-Copy Buffers**:
  `TsfgExternalVulkanDesc`, `TsfgGpuExternalBufferBinding`,
  `TsfgGpuComputeDispatchDesc`, `tsfg_engine_bind_external_vulkan`,
  `tsfg_gpu_import_external_buffer`, `tsfg_gpu_release_external_buffer`,
  `tsfg_gpu_dispatch_external_compute`, and `tsfg_gpu_reclaim_recorded`.
  Borrowed mode tracks explicit ownership flags (`owns_loader`,
  `owns_instance`, `owns_device`, `owns_buffer`), never mutates process-wide
  `VK_ICD_FILENAMES`, and never destroys host Vulkan handles on teardown.
- **Frame-End Batch Hot-Reload**: `TsfgHotReloadFnEntry`,
  `TsfgHotReloadBatchDesc`, `TsfgHotReloadCommitStats`,
  `tsfg_engine_has_pending_hot_reload`, `tsfg_engine_stage_batch_reload`,
  `tsfg_engine_commit_pending_hot_reload`, and
  `tsfg_engine_discard_pending_hot_reload`.
- **Signed `.tpak` Live Patching & `PatchRedirectTable`**:
  `TsfgPatchRedirectEntry`, `TsfgTpakStatus`,
  `tsfg_engine_set_tpak_public_key`, `tsfg_engine_set_tpak_base_hash`,
  `tsfg_engine_bind_patch_redirect_table`, `tsfg_engine_mount_tpak`,
  `tsfg_engine_rollback_tpak`, `tsfg_engine_get_tpak_status`,
  `tsfg_engine_mount_patch_package`, and
  `tsfg_engine_rollback_patch_package`.
- **Pure-Software Deterministic Math (`runtime/core/numeric-ops.zig`)**:
  All 13 strict IEEE-754 transcendental and root functions (`detSqrt`,
  `detSin`, `detCos`, `detTan`, `detAsin`, `detAcos`, `detAtan`, `detAtan2`,
  `detExp`, `detLog`, `detPow`, `detCbrt`, `detHypot` in `f64` and `f32`,
  zero `libm`/FMA, Canonical Quiet NaN) provide cross-architecture lockstep
  determinism between native AOT and `.tpak` bytecode execution.

## Multi-Target Extensions: `wasm32-web` (1.2.0) & ARM64 Platforms (1.3.0, ECP 2026-0016)

- **`wasm32-web` (`1.2.0`, ECP 2026-0015)**: Adds `wasm32_c` (`pointerBits: 32`,
  `wasm32-unknown-unknown`, DataLayout
  `e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20`),
  `tsfg_web_host_v1`, `LinearShadowStack`, and `webRuntimeEntrypoints`.
- **ARM64 Calling Conventions & Verified LLVM 22.1.6 DataLayouts (`1.3.0`)**:
  - `aapcs64_c` (`linux-aarch64-gnu` / `aarch64-unknown-linux-gnu`,
    `android-arm64` / `aarch64-linux-android24`): `X0`–`X7`, `V0`–`V7`,
    `sret_x8`, 8-byte stack slots, 16-byte stack alignment, 0-byte red zone,
    unprefixed ELF64 symbols, DataLayout
    `e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32`.
  - `darwin_arm64_c` (`macos-arm64` / `aarch64-apple-macosx13.0.0`,
    `ios-arm64` / `aarch64-apple-ios16.0`, `ios-arm64-sim` /
    `aarch64-apple-ios16.0-simulator`): `X0`–`X7`, `V0`–`V7`, `sret_x8`,
    compact `<8B` stack parameter packing, caller-enforced narrow integer
    `signext`/`zeroext`, 128-byte red zone, Mach-O leading `_` symbol prefix,
    DataLayout
    `e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32`.
- **Static Multi-Module AOT Host ABI (`1.3.0`)**: Registers
  `TsfgStaticHotModuleBind` (`struct_size`-versioned 80B/align 8 descriptor)
  and `tsfg_engine_load_static_hot_module_ex` for symbol-isolated static AOT
  modules across all desktop, Web, and mobile targets.

## Multi-Tenant UGC Compartment ABI (`1.4.0`, ECP 2026-0017)

`include/tsfg_runtime.h` keeps `TSFG_RUNTIME_ABI_VERSION == 1` and
`TSFG_HOST_API_ABI_VERSION == 1` backward-compatible by adding opaque
`TsfgCompartmentHandle` and `struct_size`-versioned `TsfgCompartmentPolicy`
(`allowed_host_fns`, `allowed_ecs_read`, `allowed_ecs_write`,
`max_heap_bytes`, `frame_fuel_limit`, `max_call_depth`) alongside additive
entrypoints `tsfg_compartment_create`, `tsfg_compartment_load_module`,
`tsfg_compartment_get_status`, `tsfg_compartment_unload`, and
`tsfg_compartment_destroy`. Each compartment owns an isolated `GenGc` heap,
enforces load-time capability allow-lists (`r05-verify-cap-denied`), contains
traps without running user `catch`/`finally` (ADR-0017), transitions through
`active` / `faulted` / `unloaded`, and reclaims heap memory in `O(1)`.
