<!-- SPDX-License-Identifier: MIT -->

# Phase 2 — `dong` Consumer Upgrade & Boilerplate Removal Handoff

## Prerequisites

- GitHub Release `v1.0.0-rc.3` published with `tsfg-windows-x64-sdk.zip`.
- `archive_sha256` and `manifest_sha256` recorded in `progress.md`.

## Planned `dong` Refactor (`e:\ws\dong`, branch `feature/tsfg`)

1. Bump `dong/scripts/download_tsfg_sdk.py` to `v1.0.0-rc.3` with verified SHA-256 hashes.
2. Replace `dong/src/script/tsfg_module_slot.cpp` boilerplate with:
   - `tsfg_engine_load_module_ex(..., TSFG_LOAD_AUTO_INIT)` / `tsfg_engine_load_hot_library_ex(..., TSFG_LOAD_AUTO_INIT)`
   - `tsfg_engine_set_user_data` / `tsfg_engine_get_user_data`
   - `tsfg_engine_set_call_budget` (removing `ScopedTsfgCallBudget`)
   - `tsfg_rt_alloc_string_utf8`, `tsfg_trap_code_name`, `tsfg_rt_format_exception_utf8`, `tsfg_engine_get_last_trap_info`
   - `tsfg_rt_scratch_span_bytes`, `tsfg_rt_array_copy_u8`, and `tsfg_val_helpers.h`
3. Generate C++ host bindings via `tsfgc bindgen --lang cpp --input dong/packages/dong-ui/src/host.ts`.
4. Migrate `dong/packages/dong-ui/src/direct_draw.ts` to zero-alloc `ScratchByteWriter` / `scratchWrite*` intrinsics.
5. Verify `zig build run-tsfg-unit-tests -Dtsfg-aot=true` (16/16 PASS) and 800x600 VM === AOT parity (`max_rgb_diff = 0`).
