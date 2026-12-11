<!-- SPDX-License-Identifier: MIT -->

# Progress — `v1.0.0-rc.3` Host Embedding, AOT Loader & Bindgen

## Status Summary

- **Current Phase**: Phase 1 — `tsfg v1.0.0-rc.3` Runtime, Compiler, Bindgen & SDK Release
- **Active Branch**: `dev` (in `tcfg` and `typescript`)
- **Contract Status**: C ABI, `TsfgHotModuleDesc`, `TsfgHostApi` slot 98 (`scratch_write_op`), `BYTE_OP_WRITE_UTF8=39`/`BYTE_OP_RESET=40`, and VM opcode `scratch_write=173` locked and broadcast.

## Cross-Repository Commit Tracking

| Repository | Branch | Commit OID | Status |
| :--- | :--- | :--- | :--- |
| `typescript` | `dev` | `PENDING` | In progress (`rc3-compiler`) |
| `tcfg` | `dev` | `PENDING` | In progress (`rc3-runtime`, `rc3-compiler`, `rc3-bindgen`) |
| `dong` | `feature/tsfg` | `PENDING` | Queued for Phase 2 handoff |

## Phase Checklist

- [ ] Phase 1 (`phases/phase-1.md`): Runtime C APIs, AOT `tsfg_hot_module_desc`, `ScratchByteWriter`/`scratchWrite*`, `tsfgc bindgen`, SDK build & `v1.0.0-rc.3` release
- [ ] Phase 2 (`phases/phase-2.md`): `dong` RC3 SDK upgrade & boilerplate removal

## Verification Log

- `rc3-runtime`:
  - `tcfg/runtime`: `zig build test` (all Zig unit tests including new RC3 P0+P1 suite) + `zig build --release=safe` PASS.
  - `node --test tests/host-embedding-rc3.test.mjs tests/abi/host-embedding-rc2.test.mjs`: **5/5 PASS** (RC2 3/3 + RC3 2/2 across VM `.tbc`, AOT `hot-dll` with `tsfg_hot_module_desc`, dual-engine refcount survival, C++20 `tsfg_val_helpers.h`).

