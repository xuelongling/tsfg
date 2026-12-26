// SPDX-License-Identifier: MIT
/* Versioned C-ABI for the Unified `libtsfg_core_ir` Compiler Backend (N5). */
#ifndef TSFG_CORE_IR_H
#define TSFG_CORE_IR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#  if defined(TSFG_CORE_IR_BUILD_DLL)
#    define TSFG_CORE_IR_API __declspec(dllexport)
#  elif defined(TSFG_CORE_IR_STATIC)
#    define TSFG_CORE_IR_API
#  else
#    define TSFG_CORE_IR_API __declspec(dllimport)
#  endif
#elif defined(__GNUC__) || defined(__clang__)
#  define TSFG_CORE_IR_API __attribute__((visibility("default")))
#else
#  define TSFG_CORE_IR_API
#endif

#define TSFG_CORE_IR_ABI_VERSION 1u

typedef enum TsfgCoreIrStatus {
    TSFG_CORE_IR_OK              = 0,
    TSFG_CORE_IR_ERR_INVALID_ARG = 1,
    TSFG_CORE_IR_ERR_PARSE       = 2,
    TSFG_CORE_IR_ERR_VERIFY      = 3,
    TSFG_CORE_IR_ERR_EMIT        = 4
} TsfgCoreIrStatus;

typedef struct TsfgCoreIrContext TsfgCoreIrContext;

typedef enum TsfgAotProfile {
    TSFG_AOT_PROFILE_DEV_HOTRELOAD     = 0u,
    TSFG_AOT_PROFILE_RELEASE_PATCHABLE = 1u,
    TSFG_AOT_PROFILE_RELEASE_LTO       = 2u
} TsfgAotProfile;

typedef enum TsfgCoreIrEmitFlags {
    TSFG_EMIT_BYTECODE                  = 1u << 0,
    TSFG_EMIT_TMETA                     = 1u << 1,
    TSFG_EMIT_AOT_OBJ                   = 1u << 2,
    TSFG_EMIT_AOT_ENTRY_OBJ             = 1u << 3,
    TSFG_EMIT_SPIRV                     = 1u << 4,
    TSFG_EMIT_DIRECT_CALLS              = 1u << 5,
    TSFG_EMIT_RELEASE_O2                = 1u << 6,
    TSFG_EMIT_ISA_AVX2                  = 1u << 7,
    TSFG_EMIT_AOT_ENTRY_HOT             = 1u << 8,
    TSFG_EMIT_AOT_ENTRY_DLL             = 1u << 9,
    TSFG_EMIT_PROFILE_EXPLICIT          = 1u << 10,
    TSFG_EMIT_PROFILE_SHIFT             = 11u,
    TSFG_EMIT_PROFILE_MASK              = 3u << 11,
    TSFG_EMIT_PROFILE_DEV_HOTRELOAD     = (1u << 10) | (0u << 11),
    TSFG_EMIT_PROFILE_RELEASE_PATCHABLE = (1u << 10) | (1u << 11),
    TSFG_EMIT_PROFILE_RELEASE_LTO       = (1u << 10) | (2u << 11),
    TSFG_EMIT_WASM_PIC                  = 1u << 13,
    TSFG_EMIT_WASM_ATOMICS              = 1u << 14,
    TSFG_EMIT_STATIC_MODULE             = 1u << 15
} TsfgCoreIrEmitFlags;

/* Cache-aligned flat PatchRedirectTable descriptor exported by `release-patchable` AOT modules.
 * Exported symbols on `release-patchable` builds (64-byte aligned tables):
 *   - void*  tsfg_patch_redirect_table[N]              (mutable flat function pointer table)
 *   - const TsfgPatchRedirectEntry tsfg_patch_redirect_descriptors[N]
 *   - void** tsfg_patch_redirect_table_ptr(void)
 *   - uint32_t tsfg_patch_redirect_table_len(void)
 *   - const TsfgPatchRedirectEntry* tsfg_patch_redirect_descriptors_ptr(void)
 *   - int32_t tsfg_patch_redirect_set(uint32_t slot, void* target_fn)
 *   - void   tsfg_patch_redirect_reset_all(void)
 *   - int32_t tsfg_aot_profile_id(void)                (0=dev-hotreload, 1=release-patchable, 2=release-lto)
 *
 * When `TSFG_EMIT_STATIC_MODULE` is set, `<slug>` is read from `entry_export_name` (or `module_id`)
 * and all external symbols are isolated under `tsfg_static_module_<slug>_`:
 *   - const TsfgHotModuleDesc tsfg_static_module_<slug>_desc
 *   - const TsfgHotModuleDesc* tsfg_static_module_<slug>_desc_ptr(void)
 *   - void** tsfg_static_module_<slug>_redirect_table_ptr(void)
 *   - uint32_t tsfg_static_module_<slug>_redirect_table_len(void)
 *   - const TsfgPatchRedirectEntry* tsfg_static_module_<slug>_redirect_descriptors_ptr(void)
 *   - const uint8_t* tsfg_static_module_<slug>_companion_tbc_ptr(void)
 *   - size_t tsfg_static_module_<slug>_companion_tbc_len(void)
 *   - void* tsfg_static_module_<slug>_patch_table[N] (release-patchable)
 *   - const TsfgPatchRedirectEntry tsfg_static_module_<slug>_redirect_descriptors[N] (release-patchable)
 */
#ifndef TSFG_PATCH_REDIRECT_ENTRY_DEFINED
#define TSFG_PATCH_REDIRECT_ENTRY_DEFINED
typedef struct TsfgPatchRedirectEntry {
    uint32_t fn_id;
    uint32_t param_count;
    uint64_t sig_hash;
    const char* fn_name;
    void* original_fn_ptr;
} TsfgPatchRedirectEntry;
#endif

typedef struct TsfgCoreIrCompileOptions {
    uint32_t abi_version;          /* Must equal TSFG_CORE_IR_ABI_VERSION */
    uint32_t emit_flags;           /* Bitmask of TsfgCoreIrEmitFlags */
    uint32_t bytecode_version;     /* 0 or 3 -> TSFGR05B v3 (default), 2 -> v2 compat */
    uint32_t code_version;         /* Hot-reload generation counter (0 -> 1) */
    const char* target_triple;     /* e.g. "x86_64-pc-windows-msvc" or "x86_64-unknown-linux-gnu" */
    const char* module_id;         /* Optional module identity string */
    const char* entry_export_name; /* Optional entry symbol (or static module slug when TSFG_EMIT_STATIC_MODULE is set) */
    const char* emit_only_fn_ids;  /* Optional comma-separated fn IDs for incremental hot patch */
} TsfgCoreIrCompileOptions;

typedef struct TsfgCoreIrByteSlice {
    const uint8_t* ptr;
    size_t len;
} TsfgCoreIrByteSlice;

typedef struct TsfgCoreIrResult TsfgCoreIrResult;

TSFG_CORE_IR_API uint32_t tsfg_core_ir_abi_version(void);
TSFG_CORE_IR_API TsfgCoreIrContext* tsfg_core_ir_context_create(void);
TSFG_CORE_IR_API void tsfg_core_ir_context_destroy(TsfgCoreIrContext* ctx);

TSFG_CORE_IR_API int32_t tsfg_core_ir_compile_hir_bin(
    TsfgCoreIrContext* ctx,
    const uint8_t* hir_bin_ptr,
    size_t hir_bin_len,
    const TsfgCoreIrCompileOptions* opts,
    TsfgCoreIrResult** out_result
);

TSFG_CORE_IR_API int32_t tsfg_core_ir_compile_hir_json(
    TsfgCoreIrContext* ctx,
    const uint8_t* hir_json_ptr,
    size_t hir_json_len,
    const TsfgCoreIrCompileOptions* opts,
    TsfgCoreIrResult** out_result
);

TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_bytecode(const TsfgCoreIrResult* res);
TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_tmeta(const TsfgCoreIrResult* res);
TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_aot_obj(const TsfgCoreIrResult* res);
TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_aot_entry_obj(const TsfgCoreIrResult* res);
TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_aot_meta(const TsfgCoreIrResult* res);
TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_spirv(const TsfgCoreIrResult* res);
TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_error_utf8(const TsfgCoreIrResult* res);
TSFG_CORE_IR_API void tsfg_core_ir_result_destroy(TsfgCoreIrResult* res);

#ifdef __cplusplus
}
#endif

#endif /* TSFG_CORE_IR_H */
