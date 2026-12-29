<!-- SPDX-License-Identifier: MIT -->

# tsfg.patch-package 1.0.0 (`.tpak`)

`tsfg.patch-package` defines the signed binary production live-patching archive
(`.tpak`, magic `"TPAK"` / `0x4B415054`) built offline by `tsfgc pack-patch`
(`tooling/tsfgc/cmd-tpak.zig`) and cold-mounted by the pure Zig runtime loader
(`runtime/hot-reload/tpak-loader.zig`) for `W^X`-compliant online hotfixes
across PC, Android, iOS, and consoles.

## Binary Layout (Little-Endian)

1. **`TpakHeader` (64 bytes, offset `0..64`)**:
   - `magic` (`[4]u8 = "TPAK"`, `0x4B415054`), `format_version` (`u16 = 1`),
     `flags` (`u16`: `0x0001` `HAS_BYTECODE`, `0x0002` `HAS_METADATA`,
     `0x0004` `HAS_NATIVE`, platform mask `0x0100` PC / `0x0200` Android /
     `0x0400` iOS / `0x0800` Console).
   - `patch_epoch` (`u64 > 0`, strictly monotonic anti-downgrade counter),
     `min_runtime_abi_version` (`u32 = 1`), `total_size` (`u32`, exact match in
     `296 .. 16,777,216` bytes).
   - Contiguous, non-overlapping section `(offset: u32, len: u32)` pairs for
     `manifest` (starting at offset `128`), `bytecode`, `metadata`, and
     `native`, followed by `entry_count` (`u32 <= 4,096`) and `reserved` (`u32 = 0`).
2. **`SignatureBlock` (64 bytes, offset `64..128`)**:
   - Deterministic RFC 8032 Ed25519 signature computed over
     `"TSFG-TPAK-V1" || Header[0..64] || Body[128..total_size]`.
3. **`PatchManifest` (starting at offset `128`)**:
   - Fixed 168-byte header: `base_build_hash` (32B SHA-256), `content_sha256`
     (32B SHA-256 over `bytecode || metadata || native`), `bytecode_sha256`
     (32B), `metadata_sha256` (32B), `native_sha256` (32B), `entry_count`
     (`u32`), `module_count` (`u32 <= 256`).
   - Followed by `entry_count` records binding `slot_id` (`0..255` or
     `0xFFFFFFFF`), `function_id`, `patch_fn_idx`, `param_count`,
     `entry_flags` (`0x0001` redirect slot, `0x0002` ECS system, `0x0004`
     export, `0x0008` native symbol), `sig_hash` (`u64`), `sig_sha256` (32B),
     deduplicated `bytecode_offset`/`bytecode_len`, `entry_sha256` (32B),
     followed by `[u16 module_name_len][u16 fn_name_len][module_name_utf8][fn_name_utf8]`
     (both lengths first, then both UTF-8 strings; each `1..256` bytes, no NUL).
4. **Contiguous Sections**:
   - `BytecodeSection`: deduplicated `TSFGR05B` v3 bytecode modules.
   - `MetadataSection`: canonical `.tmeta` JSON (optional).
   - `SignedNativeSection`: optional open-platform native payload; strictly
     prohibited whenever `TSFG_TPAK_PLATFORM_IOS` or
     `TSFG_TPAK_PLATFORM_CONSOLE` is set and compiled out on iOS targets.

## Fail-Closed Verification, Cold-Mount, and Dual-Slot Rollback

`verifyAndParseTpak` and `mountTpak` enforce the exact fail-closed sequence
before modifying any runtime state:

1. Header magic, format version, ABI version, size/overflow, section contiguity,
   and `W^X` platform policy checks.
2. Cofactorless RFC 8032 `std.crypto.sign.Ed25519.Verifier.verifyStrict`
   against the host-pinned 32-byte public key (rejects small-order/identity
   keys and malleable signatures).
3. Exact `base_build_hash` match (when pinned) and strictly monotonic
   `patch_epoch > active_epoch` anti-downgrade enforcement.
4. `content_sha256`, per-section SHA-256, and per-entry `.tbc` SHA-256 checks.
5. Full `bc.verifyAndPredecode` static verification of every deduplicated
   `TSFGR05B` module plus `PatchRedirectTable` slot/signature/arity matching.
6. **Cold-Mount Gate**: mounting is allowed only when the engine is quiescent
   and `DynamicEcsWorld` / legacy world have `live_count == 0`.
7. **Dual-Slot Rollback**: commits rotate `active_tpak -> last_known_good_tpak`
   and bind redirect slots to compile-time `W^X` trampolines routing into
   `aotToVmThunk`. Calling `tsfg_engine_rollback_tpak` /
   `tsfg_engine_rollback_patch_package` (or tripping the first-session crash
   sentinel) atomically restores `last_known_good_tpak` or unpatched AOT base
   pointers.
