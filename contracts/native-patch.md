<!-- SPDX-License-Identifier: MIT -->

# tsfg.native-patch 1.3.0 (`.tpatch`)

`tsfg.native-patch` defines the versioned native hot-reload patch package
exchanged between the hot-reload service and the Zig Runtime loader. It binds
cross-tier call contracts, AOT GC safepoint root maps, three-tier AOT profile
metadata, and `FunctionCell` / `PatchRedirectTable` publication rules per
`docs/execution-boundary-acceptance.md`.

## Envelope & Compatibility Rules

- Canonical JCS JSON envelope + single LF (`\n`), max 8 MiB.
- Fields: `family` (`"tsfg.native-patch"`), `version` (`1`), `schemaHash`,
  `payload`, `payloadHash` (`sha256("tsfg.native-patch.v1\0" + exact payload
  UTF-8 bytes)`).
- Payload binds:
  - `patchId`, `moduleId`, `codeVersion` (strictly monotonic u64 > 0),
    `epoch` (u64), `target`, `triple`, `abiHash`, `staticSchemaHash`.
  - `artifact`: `format` (`"coff-dll"` | `"coff-obj"` | `"elf-so"` |
    `"elf-static-obj"` | `"macho-dylib"` | `"macho-static-obj"` |
    `"wasm-dylink"` | `"wasm-module"`), `byteSize`, `sha256` digest of native
    binary bytes.
  - `functions[]`: each entry binds `functionId`, `entrySymbol`,
    `tierAdapter` (`"direct_c_abi"` | `"vm_trampoline"` | `"aot_to_vm_thunk"` |
    `"wasm_table_slot"`), `signatureHash`, `effectHash`, `captureLayoutHash`,
    `abiCallConv`, and `stackMap` (explicit safepoint table with `pcOffset`,
    `frameSize`, and typed `roots[]` distinguishing `live_ref`, `nullable_ref`,
    `union_active_ref`, `derived_span`, and never marking pure scalar or
    uninitialized slots).
  - `forbidDataMigration`: `true` (function-level patches MUST reject any
    `staticSchemaHash` change; schema migration requires `tsfg.module-reload`).
- Admission rejects mismatched `signatureHash`, `effectHash`,
  `captureLayoutHash`, `staticSchemaHash`, `abiHash`, target triple,
  non-monotonic `codeVersion`, invalid/overlapping root slots, or corrupted
  digests.

## Three-Tier AOT Profiles & Batch Native Publication (1.1.0, ECP 2026-0013)

1. **AOT Profiles (`include/tsfg_core_ir.h`, `tooling/tsfgc/aot-profile.zig`)**:
   - `dev-hotreload`: full `tsfg_rt_call_hot` `FunctionCell` indirection for
     sub-second per-function patching during development.
   - `release-patchable`: static intra-module direct calls with post-`SROA`
     LLVM inlining and pure-scalar shadow-frame elimination, plus a 64-byte
     aligned flat `PatchRedirectTable` (`maxSlots: 256`, lock-free single
     pointer load, descriptor fields `fn_id`, `param_count`, `sig_hash`,
     `fn_name`, `original_fn_ptr`) at `@system` and module export boundaries.
   - `release-lto`: whole-module direct static calls, `InternalLinkage` + DCE
     on non-exported helpers, and zero redirect table.
2. **Batch Native Publication**: `BatchReloadTx` (`patch_batch_native`) opens a
   merged patch library once per batch behind a reference-counted
   `NativePatchHandle`, pre-resolves every symbol, and atomically swaps all
   target cells at the host frame-end quiescent barrier.

## Platform Security Enforcement (`1.2.0` / `1.3.0`, ECP 2026-0015 & ECP 2026-0016)

1. **Web Hot-Reload (`webHotReload`)**: Two-tier `WebAssembly.Table` slot
   free-list reclamation gated by write-once `dynamic_native_code` (`false` in
   minigames, returning `CapabilityDenied`).
2. **macOS ARM64 Mandatory Ad-Hoc Codesign (`macosAdhocCodesign`)**: All
   `macho-dylib` payloads linked via `ld64.lld` carry `LC_CODE_SIGNATURE`;
   hot-reloads MUST write epoch-unique filenames or atomically replace fresh
   inodes and never overwrite `mmap`-mapped `.dylib` files in place.
3. **iOS Dynamic Native Code Denial (`iosDynamicNativeCodeDenied`)**: On
   `ios-arm64` and `ios-arm64-sim`, `dynamic_native_code` is compile-time
   `false`; CLI rejects dynamic library modes, runtime `dlopen` is forbidden
   and returns `CapabilityDenied`, and production + live updates use
   `macho-static-obj` + Ed25519-signed `.tpak` packages exclusively.
