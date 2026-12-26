<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — `tsfg v1.0.0-rc.3` Runtime, Compiler & Bindgen

## Locked C ABI & Cross-Component Contract

### 1. `TsfgHotModuleDesc` (`include/tsfg_runtime.h`, emitted as `tsfg_hot_module_desc` in `hot-dll`/`hot-so`)

- `TSFG_HOT_MODULE_DESC_MAGIC = 0x54534647u` (`'TSFG'`)
- `TSFG_HOT_MODULE_DESC_VERSION = 1u`
- `TsfgHotExportEntry`: `{ const char* name; TsfgHotNativeFn fn_ptr; }` (16B, align 8)
- `TsfgHotModuleDesc`: `{ uint32_t magic; uint32_t version; uint32_t export_count; uint32_t init_count; const TsfgHotExportEntry* exports; const TsfgHotNativeFn* init_fns; }` (32B, align 8)

### 2. `TsfgHostApi` Extension (Backward-Compatible `TSFG_HOST_API_ABI_VERSION = 1u`)

- Slot 98 appended at tail (`kHostApiFnCount = 99`, `struct_size = 8 + 99 * 8 = 800` bytes on 64-bit):
  `uint32_t (*scratch_write_op)(TsfgEngineHandle eng, uint32_t op_code, uint64_t span_h, uint32_t offset, const TsfgVal* val);`
- `SCRATCH_WRITE_OP_*` codes:
  - `0`: `u8` (returns `offset + 1`)
  - `1`: `u16_le` (returns `offset + 2`)
  - `2`: `u32_le` (returns `offset + 4`)
  - `3`: `u64_le` (returns `offset + 8`)
  - `4`: `f32_le` (returns `offset + 4`)
  - `5`: `f64_le` (returns `offset + 8`)
  - `6`: `utf8` (returns `bytes_written`, 0 GC allocs)
- `ByteWriter` / `tsfg_rt_byte_op` extensions (existing slot 96 & opcode 171):
  - `BYTE_OP_WRITE_UTF8 = 39` (writes lossy UTF-8 string bytes, advances cursor, returns `TsfgVal` `u32` bytes written)
  - `BYTE_OP_RESET = 40` (resets cursor offset to 0, returns `undefined`)
- VM bytecode opcode:
  - `scratch_write = 173` (`dst = ret_u32`, `a = arg_base` for 3 contiguous regs `[span, offset, val]`, `b = 3`, `imm32 = op_code 0..6`)

### 3. New Runtime C API Functions (`include/tsfg_runtime.h` + `include/tsfg_val_helpers.h`)

- `const TsfgHostApi* tsfg_runtime_get_host_api(void);`
- `TsfgModuleHandle tsfg_engine_load_module_ex(TsfgEngineHandle engine, const uint8_t* bytecode_ptr, size_t bytecode_len, uint32_t flags);`
- `TsfgModuleHandle tsfg_engine_load_hot_library(TsfgEngineHandle engine, const char* path);`
- `TsfgModuleHandle tsfg_engine_load_hot_library_ex(TsfgEngineHandle engine, const char* path, uint32_t flags);`
- `int32_t tsfg_module_run_init(TsfgEngineHandle engine, TsfgModuleHandle mod);`
- `void tsfg_engine_set_user_data(TsfgEngineHandle eng, void* user_data);`
- `void* tsfg_engine_get_user_data(TsfgEngineHandle eng);`
- `void tsfg_engine_set_call_budget(TsfgEngineHandle eng, uint64_t fuel, uint32_t max_depth);`
- `bool tsfg_engine_get_last_trap_info(TsfgEngineHandle eng, TsfgTrapInfo* out_info);`
- `void* tsfg_rt_alloc_string_utf8(TsfgEngineHandle eng, const uint8_t* utf8, uint32_t byte_len);`
- `const char* tsfg_trap_code_name(int32_t trap_code);`
- `size_t tsfg_rt_format_exception_utf8(TsfgEngineHandle eng, TsfgVal exc, uint8_t* out_buf, size_t out_cap);`
- `const uint8_t* tsfg_rt_scratch_span_bytes(TsfgEngineHandle eng, uint64_t handle, uint32_t* out_len);`
- `const uint8_t* tsfg_rt_byte_array_data(void* arr_obj, uint32_t* out_len);`
- `size_t tsfg_rt_array_copy_u8(void* arr_obj, uint8_t* out_buf, size_t out_cap);`
- `uint32_t tsfg_rt_scratch_write_op(TsfgEngineHandle eng, uint32_t op_code, uint64_t span_h, uint32_t offset, const TsfgVal* val);`

## Workstreams

- [x] `rc3-runtime`: Runtime C APIs, `tsfg_val_helpers.h`, VM/AOT unified module loader, `host-embedding-rc3.test.mjs`
- [x] `rc3-compiler`: `tsfg_hot_module_desc` emission, `ScratchByteWriter` & `scratchWrite*` frontend/HIR/bytecode/AOT lowering
- [x] `rc3-bindgen`: Native Zig `tsfgc bindgen` (`c` & `cpp`), SDK packaging for `tsfg_val_helpers.h`, `bindgen.test.mjs`, `tbc-disasm.mjs` opcode `173`
- [x] `rc3-verifier`: Full test suites, policy check, SDK build/audit/acceptance, `origin/dev` push, `v1.0.0-rc.3` tag & GitHub Release
