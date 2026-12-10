/* SPDX-License-Identifier: MIT */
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

typedef enum TsfgCoreIrEmitFlags {
    TSFG_EMIT_BYTECODE       = 1u << 0,
    TSFG_EMIT_TMETA          = 1u << 1,
    TSFG_EMIT_AOT_OBJ        = 1u << 2,
    TSFG_EMIT_AOT_ENTRY_OBJ  = 1u << 3,
    TSFG_EMIT_SPIRV          = 1u << 4,
    TSFG_EMIT_DIRECT_CALLS   = 1u << 5,
    TSFG_EMIT_RELEASE_O2     = 1u << 6,
    TSFG_EMIT_ISA_AVX2       = 1u << 7,
    TSFG_EMIT_AOT_ENTRY_HOT  = 1u << 8,
    TSFG_EMIT_AOT_ENTRY_DLL  = 1u << 9
} TsfgCoreIrEmitFlags;

typedef struct TsfgCoreIrCompileOptions {
    uint32_t abi_version;          /* Must equal TSFG_CORE_IR_ABI_VERSION */
    uint32_t emit_flags;           /* Bitmask of TsfgCoreIrEmitFlags */
    uint32_t bytecode_version;     /* 0 or 3 -> TSFGR05B v3 (default), 2 -> v2 compat */
    uint32_t code_version;         /* Hot-reload generation counter (0 -> 1) */
    const char* target_triple;     /* e.g. "x86_64-pc-windows-msvc" or "x86_64-unknown-linux-gnu" */
    const char* module_id;         /* Optional module identity string */
    const char* entry_export_name; /* Optional entry symbol for TSFG_EMIT_AOT_ENTRY_OBJ (or SPIR-V kernel) */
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
