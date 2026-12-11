<!-- SPDX-License-Identifier: MIT -->

# tsfg Host Embedding, AOT Loader & Bindgen Overhaul (`v1.0.0-rc.3`)

## Goal

Eliminate remaining host-side boilerplate observed during the `dong` `v1.0.0-rc.2` integration by promoting shared-host AOT `hot-dll`/`hot-so` loading, `$moduleInit` execution, engine `user_data`, symmetric UTF-8 strings, trap diagnostics, zero-copy byte views, reentrant call budget stacking, `TsfgVal` C/C++ helpers, zero-alloc `ScratchByteWriter` / `scratchWrite*` intrinsics, and native `tsfgc bindgen` into the first-party `tsfg v1.0.0-rc.3` SDK.

## Scope

### Phase 1 — `tsfg v1.0.0-rc.3` (`tcfg` + `typescript`)

1. **P0-1 Unified Host API & AOT `hot-dll`/`hot-so` Loading**:
   - `const TsfgHostApi* tsfg_runtime_get_host_api(void);`
   - `TsfgModuleHandle tsfg_engine_load_hot_library(TsfgEngineHandle eng, const char* path);`
   - `TsfgModuleHandle tsfg_engine_load_hot_library_ex(TsfgEngineHandle eng, const char* path, uint32_t flags);`
   - Exported `tsfg_hot_module_desc` (`TsfgHotModuleDesc`) data symbol in every AOT `hot-dll`/`hot-so`.
   - Unified `TsfgModuleHandle` across VM `.tbc` and AOT `hot-dll`/`hot-so` for `tsfg_module_find_export`, `tsfg_module_call`, `tsfg_module_run_init`, and `tsfg_engine_unload_module`.
2. **P0-2 Built-in `$moduleInit` Runner & `TSFG_LOAD_AUTO_INIT`**:
   - `int32_t tsfg_module_run_init(TsfgEngineHandle eng, TsfgModuleHandle mod);`
   - `TsfgModuleHandle tsfg_engine_load_module_ex(TsfgEngineHandle eng, const uint8_t* bytes, size_t len, uint32_t flags);`
   - `TSFG_LOAD_AUTO_INIT = 1u`.
3. **P0-3 Engine `user_data`**:
   - `void tsfg_engine_set_user_data(TsfgEngineHandle eng, void* user_data);`
   - `void* tsfg_engine_get_user_data(TsfgEngineHandle eng);`
4. **P0-4 Symmetric UTF-8 Allocation, Trap Names, Exception Formatting & Zero-Copy Byte Views**:
   - `void* tsfg_rt_alloc_string_utf8(TsfgEngineHandle eng, const uint8_t* utf8, uint32_t byte_len);`
   - `const char* tsfg_trap_code_name(int32_t trap_code);`
   - `size_t tsfg_rt_format_exception_utf8(TsfgEngineHandle eng, TsfgVal exc, uint8_t* out_buf, size_t out_cap);`
   - `const uint8_t* tsfg_rt_scratch_span_bytes(TsfgEngineHandle eng, uint64_t handle, uint32_t* out_len);`
   - `const uint8_t* tsfg_rt_byte_array_data(void* arr_obj, uint32_t* out_len);`
   - `size_t tsfg_rt_array_copy_u8(void* arr_obj, uint8_t* out_buf, size_t out_cap);`
5. **P1-1 Reentrant Call Budget Stack, `TsfgTrapInfo` & `tsfg_val_helpers.h`**:
   - `void tsfg_engine_set_call_budget(TsfgEngineHandle eng, uint64_t fuel, uint32_t max_depth);`
   - `bool tsfg_engine_get_last_trap_info(TsfgEngineHandle eng, TsfgTrapInfo* out_info);`
   - Header-only `include/tsfg_val_helpers.h` (C99 inline value constructors/extractors + C++ `tsfg::ScopedShadowFrame`).
6. **P1-5 Zero-Alloc `ScratchByteWriter` & `scratchWrite*` Intrinsics**:
   - `uint32_t tsfg_rt_scratch_write_op(TsfgEngineHandle eng, uint32_t op_code, uint64_t span_h, uint32_t offset, const TsfgVal* val);`
   - `TsfgHostApi` tail slot 98 (`scratch_write_op`, `struct_size = 800` on 64-bit, `TSFG_HOST_API_ABI_VERSION = 1u` backward-compatible).
   - `BYTE_OP_WRITE_UTF8 = 39` and `BYTE_OP_RESET = 40` on `ByteWriter`/`ScratchByteWriter`.
   - VM bytecode opcode `scratch_write = 173`.
7. **P1-6 Native `tsfgc bindgen` & SDK Packaging**:
   - `tsfgc bindgen --lang <c|cpp> --input <host.d.ts|host.ts> --output <out.h|out.hpp> [--namespace <ns>] [--prefix <pfx>] [--class <HostClass>]`.
   - Ship `include/tsfg_val_helpers.h` and `tsfgc bindgen` in `tsfg-windows-x64-sdk.zip`.

### Phase 2 — `dong` Consumer Upgrade Handoff (`e:\ws\dong`, branch `feature/tsfg`)

- Upgrade `dong` Binary SDK pin to `v1.0.0-rc.3`.
- Delete `dong`'s manual `TsfgHostApi` table, OS `LoadLibraryA`/`dlopen` loader, manual `.tbc` `$moduleInit` scanner, UTF-8/UTF-16 converters, `ScopedTsfgCallBudget`, trap-name switch, exception formatter, and handwritten host trampoline boilerplate in favor of RC3 C APIs + `tsfgc bindgen` + zero-alloc `ScratchByteWriter`.
- Verify 16/16 C++ VM+AOT unit tests and 800x600 VM === AOT pixel parity (`max_rgb_diff = 0`).

## Gates

- `typescript`: `go test -count=1 ./internal/tsfg/... ./cmd/tsfg-frontend/...` PASS and freshly rebuilt `tsfg-frontend.exe`.
- `tcfg`: `zig build`, `host-embedding-rc2.test.mjs`, `host-embedding-rc3.test.mjs`, `bindgen.test.mjs`, full regression suite, workspace policy check (`eng/workspace-policy.json`), `tsfgc audit --sdk`, and `sdk-acceptance.test.mjs` (108/108, 200/200 AOT vs VM match) PASS.
- Release: push `typescript` and `tcfg` to `origin/dev`, tag `v1.0.0-rc.3`, publish GitHub Release with `tsfg-windows-x64-sdk.zip`.
