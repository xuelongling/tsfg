// SPDX-License-Identifier: MIT
/* Public Windows x64 / Cross-Platform C-ABI Host & AOT Runtime Header for `tsfg_runtime.lib`. */
#ifndef TSFG_RUNTIME_H
#define TSFG_RUNTIME_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef TSFG_RT_API
#  define TSFG_RT_API
#endif

#define TSFG_RUNTIME_ABI_VERSION 1u

/* Unified TsfgVal tags (matches r05-bytecode.ValTag) */
enum TsfgValTag {
    TSFG_TAG_UNDEFINED = 0,
    TSFG_TAG_NULL      = 1,
    TSFG_TAG_BOOL      = 2,
    TSFG_TAG_I32       = 3,
    TSFG_TAG_F64       = 4,
    TSFG_TAG_REF       = 5,
    TSFG_TAG_CLOSURE   = 6,
    TSFG_TAG_ARRAY     = 7,
    TSFG_TAG_SPAN      = 8,
    TSFG_TAG_STRING    = 9,
    TSFG_TAG_I64       = 10,
    TSFG_TAG_U32       = 11,
    TSFG_TAG_U64       = 12,
    TSFG_TAG_F32       = 13,
    TSFG_TAG_MAP          = 14,
    TSFG_TAG_SET          = 15,
    TSFG_TAG_SCRATCH_SPAN = 16,
    TSFG_TAG_VEC2F        = 17,
    TSFG_TAG_VEC3F        = 18,
    TSFG_TAG_VEC4F        = 19,
    TSFG_TAG_QUATF        = 20,
    TSFG_TAG_MAT4F        = 21,
    TSFG_TAG_BYTE_READER  = 22,
    TSFG_TAG_BYTE_WRITER  = 23
};

/* Unified R01/R06 Runtime Trap Codes */
enum TsfgTrapCode {
    TSFG_TRAP_NONE            = 0,
    TSFG_TRAP_FUEL            = 1,
    TSFG_TRAP_DEPTH           = 2,
    TSFG_TRAP_DIVIDE_ZERO     = 3,
    TSFG_TRAP_BOUNDS          = 4,
    TSFG_TRAP_BORROW_CONFLICT = 5,
    TSFG_TRAP_SPAN_EXPIRED    = 6,
    TSFG_TRAP_SPAN_READONLY   = 7,
    TSFG_TRAP_SPAN_ESCAPE     = 8,
    TSFG_TRAP_UNDEF_NUMERIC   = 9,
    TSFG_TRAP_TDZ             = 10,
    TSFG_TRAP_NARROW          = 11,
    TSFG_TRAP_OOM             = 12,
    TSFG_TRAP_INVALID_HANDLE  = 13,
    TSFG_TRAP_REMAINDER_ZERO    = 14,
    TSFG_TRAP_SHIFT_COUNT       = 15,
    TSFG_TRAP_INVALID_UTF8      = 16,
    TSFG_TRAP_CAPABILITY_DENIED = 17
};

typedef struct TsfgEngineOpaque* TsfgEngineHandle;
typedef struct TsfgModuleOpaque* TsfgModuleHandle;

typedef struct TsfgResourceHandle {
    uint32_t index;
    uint32_t generation;
} TsfgResourceHandle;

typedef struct TsfgStringView {
    const uint8_t* ptr;
    size_t len;
} TsfgStringView;

typedef struct TsfgArenaMark {
    size_t   offset;
    uint32_t slot_count;
    uint32_t reserved;
    uint64_t mark_gen;
} TsfgArenaMark;

typedef struct TsfgScratchSpan {
    uint32_t slot_index;
    uint32_t len;
    uint64_t born_gen;
    uint16_t elem_tag;
    uint16_t is_mut;
    uint32_t reserved;
} TsfgScratchSpan;

typedef struct TsfgVal {
    uint16_t tag;      /* matches r05-bytecode.ValTag (0..15) */
    uint16_t flags;
    uint32_t aux;      /* e.g. span offset/len or closure fn_id */
    uint64_t payload;  /* scalar bits OR GcObject* (relocated via AotShadowFrame!) */
} TsfgVal;

typedef struct TsfgAotShadowFrame {
    uint64_t code_id;
    uint32_t pc_offset;
    uint32_t reserved;
    uint8_t* frame_mem;
    size_t   frame_len;
    struct TsfgAotShadowFrame* prev;
} TsfgAotShadowFrame;

typedef int32_t (*TsfgHotNativeFn)(
    TsfgEngineHandle eng,
    void* env_obj,
    const TsfgVal* args,
    uint32_t argc,
    TsfgVal* out_val
);

/* Module load flags for tsfg_engine_load_module_ex / tsfg_engine_load_hot_library_ex */
#define TSFG_LOAD_AUTO_INIT 1u

/* Exported AOT hot-module descriptor (`const TsfgHotModuleDesc tsfg_hot_module_desc`) */
#define TSFG_HOT_MODULE_DESC_MAGIC   0x54534647u /* 'TSFG' */
#define TSFG_HOT_MODULE_DESC_VERSION 1u

typedef struct TsfgHotExportEntry {
    const char*     name;
    TsfgHotNativeFn fn_ptr;
} TsfgHotExportEntry;

typedef struct TsfgHotModuleDesc {
    uint32_t                  magic;
    uint32_t                  version;
    uint32_t                  export_count;
    uint32_t                  init_count;
    const TsfgHotExportEntry* exports;
    const TsfgHotNativeFn*    init_fns;
} TsfgHotModuleDesc;

#define TSFG_MAX_TRAP_FRAMES 8u

typedef struct TsfgStackFrame {
    const char* function_name;
    const char* file;
    uint32_t    line;
    uint32_t    column;
    uint32_t    pc;
    uint32_t    reserved;
} TsfgStackFrame;

typedef struct TsfgTrapInfo {
    int32_t        trap_code;
    uint32_t       pc;
    uint32_t       line;
    uint32_t       column;
    const char*    trap_name;
    const char*    function_name;
    char           message[256];
    const char*    file;
    uint32_t       frame_count;
    uint32_t       reserved;
    TsfgStackFrame frames[TSFG_MAX_TRAP_FRAMES];
} TsfgTrapInfo;

typedef void (*TsfgLogCallback)(
    TsfgEngineHandle engine,
    int32_t          level,
    const uint8_t*   msg_utf8,
    uint32_t         byte_len,
    void*            user_data
);

typedef struct TsfgEngineStats {
    uint64_t gc_alloc_count;
    uint64_t gc_heap_bytes;
    uint64_t gc_collection_count;
    uint64_t scratch_peak_bytes;
    uint32_t loaded_module_count;
    uint32_t reserved;
    uint64_t total_fuel_consumed;
} TsfgEngineStats;

/* ========================================================================= */
/* Host Resource Delegation: Custom Allocator & External Job Dispatcher      */
/* ========================================================================= */
#define TSFG_MAX_JOB_WORKER_SLOTS 256u

typedef void* (*TsfgAllocFn)(void* user_data, size_t size, size_t alignment);
typedef void* (*TsfgReallocFn)(void* user_data, void* ptr, size_t old_size, size_t new_size, size_t alignment);
typedef void  (*TsfgFreeFn)(void* user_data, void* ptr, size_t size, size_t alignment);

typedef struct TsfgAllocatorDesc {
    uint32_t      struct_size;
    uint32_t      reserved;
    void*         user_data;
    TsfgAllocFn   alloc;
    TsfgReallocFn realloc; /* optional; NULL falls back to alloc + memcpy + free */
    TsfgFreeFn    free;
} TsfgAllocatorDesc;

typedef void (*TsfgParallelRangeFn)(void* task_ctx, uint32_t batch_index, uint32_t worker_slot);

typedef void (*TsfgDispatchAndWaitFn)(
    void* host_user_data,
    uint32_t batch_count,
    TsfgParallelRangeFn range_fn,
    void* task_ctx
);

typedef struct TsfgJobDispatcherDesc {
    uint32_t              struct_size;
    uint32_t              max_worker_slots; /* 1 .. 256 (WaveCommandQueue.MAX_PENDING_WORKERS) */
    void*                 host_user_data;
    TsfgDispatchAndWaitFn dispatch_and_wait;
} TsfgJobDispatcherDesc;

typedef int32_t (*TsfgBatchTaskFn)(void* user_ctx, uint32_t batch_index, uint32_t worker_slot);

typedef void (*TsfgVulkanQueueLockFn)(void* ctx);

typedef struct TsfgExternalVulkanDesc {
    uint32_t              struct_size;
    uint32_t              queue_family_index;
    void*                 vk_instance;
    void*                 vk_physical_device;
    void*                 vk_device;
    void*                 vk_queue;
    void*                 get_instance_proc_addr; /* PFN_vkGetInstanceProcAddr */
    void*                 host_queue_lock_ctx;
    TsfgVulkanQueueLockFn lock_queue;             /* optional host queue serialization hook */
    TsfgVulkanQueueLockFn unlock_queue;           /* optional host queue serialization hook */
} TsfgExternalVulkanDesc;

/* ========================================================================= */
/* Phase 3 S5: Batch Hot-Reload & Frame-End Quiescent Commit C-ABI           */
/* ========================================================================= */
#define TSFG_HOT_RELOAD_TIER_BYTECODE    0u
#define TSFG_HOT_RELOAD_TIER_NATIVE      1u

#define TSFG_HOT_RELOAD_OK                0
#define TSFG_HOT_RELOAD_ERR_INVALID_ENG  -1
#define TSFG_HOT_RELOAD_ERR_INVALID_ARG  -2
#define TSFG_HOT_RELOAD_ERR_CONTRACT     -3
#define TSFG_HOT_RELOAD_ERR_OOM          -4
#define TSFG_HOT_RELOAD_ERR_VERIFY       -5
#define TSFG_HOT_RELOAD_ERR_STOPPED      -6
#define TSFG_HOT_RELOAD_ERR_BUSY         -7
#define TSFG_HOT_RELOAD_ERR_MIGRATION    -8

typedef struct TsfgHotReloadFnEntry {
    uint32_t        function_id;
    uint32_t        patch_fn_idx;        /* VM bytecode function index (ignored for native) */
    uint64_t        code_version;        /* 0 = auto (current + 1), otherwise strictly > current */
    const char*     symbol_name;         /* native hot-dll/hot-so symbol (optional if native_fn set) */
    TsfgHotNativeFn native_fn;           /* optional in-process native replacement */
    const char*     signature_hash;      /* 71-byte "sha256:..." digest */
    const char*     effect_hash;         /* 71-byte "sha256:..." digest */
    const char*     capture_layout_hash; /* 71-byte "sha256:..." digest */
    const char*     static_schema_hash;  /* 71-byte "sha256:..." digest */
} TsfgHotReloadFnEntry;

typedef struct TsfgHotReloadBatchDesc {
    uint32_t                    struct_size;
    uint32_t                    tier;           /* TSFG_HOT_RELOAD_TIER_BYTECODE or TSFG_HOT_RELOAD_TIER_NATIVE */
    uint32_t                    function_count;
    uint32_t                    module_count;   /* 0 defaults to 1 */
    const TsfgHotReloadFnEntry* functions;
    const uint8_t*              bytecode_ptr;   /* single .tbc verified ONCE (tier == BYTECODE) */
    size_t                      bytecode_len;
    const char*                 dll_path;       /* single hot-dll/hot-so opened ONCE (tier == NATIVE) */
    const char*                 dll_sha256;     /* expected 71-byte "sha256:..." digest for dll_path */
    const uint32_t*             cell_map;       /* optional patchFnIdx -> baseFnIdx map for native DLL */
    uint32_t                    cell_map_len;
    uint32_t                    reserved;
    const char*                 abi_hash;       /* optional 71-byte ABI digest */
    const char*                 target_triple;  /* optional target triple (NULL defaults to host target) */
    const uint8_t*              tmeta_json_ptr; /* optional .tmeta JSON for ECS schema migration hook */
    size_t                      tmeta_json_len;
} TsfgHotReloadBatchDesc;

typedef struct TsfgHotReloadCommitStats {
    uint32_t struct_size;
    uint32_t committed;             /* 1 if a pending batch was committed, 0 if none pending */
    uint64_t batch_id;
    uint64_t epoch_before;
    uint64_t epoch_after;
    uint32_t functions_committed;
    uint32_t modules_committed;
    uint32_t ecs_components_migrated;
    uint32_t reserved;
    uint64_t reclaimed_descriptors;
    uint64_t unloaded_dlls;
    uint64_t deferred_active;
} TsfgHotReloadCommitStats;

/* ========================================================================= */
/* Phase 6 S12: Signed `.tpak` Production Live-Patch & PatchRedirectTable    */
/* ========================================================================= */
#define TSFG_TPAK_MAGIC                  0x4B415054u /* "TPAK" */
#define TSFG_TPAK_FORMAT_VERSION         1u
#define TSFG_TPAK_FLAG_HAS_BYTECODE      0x0001u
#define TSFG_TPAK_FLAG_HAS_METADATA      0x0002u
#define TSFG_TPAK_FLAG_HAS_NATIVE        0x0004u
#define TSFG_TPAK_PLATFORM_PC            0x0100u
#define TSFG_TPAK_PLATFORM_ANDROID       0x0200u
#define TSFG_TPAK_PLATFORM_IOS           0x0400u
#define TSFG_TPAK_PLATFORM_CONSOLE       0x0800u
#define TSFG_TPAK_NO_SLOT                0xFFFFFFFFu

#define TSFG_TPAK_OK                      0
#define TSFG_TPAK_ERR_INVALID_ENG        -1
#define TSFG_TPAK_ERR_INVALID_ARG        -2
#define TSFG_TPAK_ERR_NO_PUBLIC_KEY      -3
#define TSFG_TPAK_ERR_FORMAT             -4
#define TSFG_TPAK_ERR_SIGNATURE          -5
#define TSFG_TPAK_ERR_BASE_HASH_MISMATCH -6
#define TSFG_TPAK_ERR_DOWNGRADE          -7
#define TSFG_TPAK_ERR_DIGEST_MISMATCH    -8
#define TSFG_TPAK_ERR_VERIFY             -9
#define TSFG_TPAK_ERR_NOT_COLD_MOUNT     -10
#define TSFG_TPAK_ERR_WX_FORBIDDEN       -11
#define TSFG_TPAK_ERR_NO_ROLLBACK        -12
#define TSFG_TPAK_ERR_OOM                -13
#define TSFG_TPAK_ERR_ABI_VERSION        -14
#define TSFG_TPAK_ERR_SLOT_MISMATCH      -15

#if !defined(TSFG_CORE_IR_H) && !defined(TSFG_PATCH_REDIRECT_ENTRY_DEFINED)
#define TSFG_PATCH_REDIRECT_ENTRY_DEFINED 1
typedef struct TsfgPatchRedirectEntry {
    uint32_t    fn_id;
    uint32_t    param_count;
    uint64_t    sig_hash;
    const char* fn_name;
    void*       original_fn_ptr;
} TsfgPatchRedirectEntry;
#endif

typedef struct TsfgTpakStatus {
    uint32_t struct_size;
    uint32_t has_public_key;
    uint32_t has_active_tpak;
    uint32_t has_last_known_good;
    uint64_t active_epoch;
    uint64_t last_known_good_epoch;
    uint32_t active_entry_count;
    uint32_t active_redirect_slots;
    uint32_t mount_count;
    uint32_t rollback_count;
    uint32_t reject_count;
    uint32_t crash_sentinel_traps;
    uint8_t  active_content_sha256[32];
    uint8_t  pinned_base_build_hash[32];
} TsfgTpakStatus;

struct TsfgHostApi;

/* ========================================================================= */
/* Engine Lifecycle & Module Evaluation                                      */
/* ========================================================================= */
uint32_t tsfg_runtime_abi_version(void);
/* Returns 1 if dynamic native library loading (dlopen/LoadLibrary) is permitted on this target,
 * or 0 on zero-JIT / sandboxed platforms (iOS, iOS Simulator, WebAssembly) where hosts MUST use
 * tsfg_engine_load_static_hot_module_ex + .tbc / signed .tpak live patching. */
uint32_t tsfg_runtime_dynamic_native_code_allowed(void);
const struct TsfgHostApi* tsfg_runtime_get_host_api(void);
TsfgEngineHandle tsfg_engine_create(size_t max_heap_bytes, size_t arena_bytes, uint32_t worker_threads);
TsfgEngineHandle tsfg_engine_create_with_allocator(
    size_t max_heap_bytes,
    size_t arena_bytes,
    uint32_t worker_threads,
    const TsfgAllocatorDesc* allocator_desc /* NULL uses default runtime allocator */
);
int32_t tsfg_engine_set_allocator(
    TsfgEngineHandle engine,
    const TsfgAllocatorDesc* allocator_desc /* NULL restores engine base allocator */
);
int32_t tsfg_engine_set_job_dispatcher(
    TsfgEngineHandle engine,
    const TsfgJobDispatcherDesc* dispatcher /* NULL restores internal WorkStealingJobSystem */
);
int32_t tsfg_engine_dispatch_parallel(
    TsfgEngineHandle engine,
    uint32_t batch_count,
    TsfgBatchTaskFn task_fn,
    void* user_ctx
);
int32_t tsfg_engine_bind_external_vulkan(
    TsfgEngineHandle engine,
    const TsfgExternalVulkanDesc* vk_desc /* NULL unbinds & detaches without destroying host handles */
);
int32_t tsfg_engine_has_pending_hot_reload(TsfgEngineHandle engine);
int32_t tsfg_engine_stage_batch_reload(
    TsfgEngineHandle engine,
    const TsfgHotReloadBatchDesc* batch_desc,
    uint64_t* out_batch_id /* optional; NULL allowed */
);
int32_t tsfg_engine_commit_pending_hot_reload(
    TsfgEngineHandle engine,
    TsfgHotReloadCommitStats* out_stats /* optional; NULL allowed */
);
int32_t tsfg_engine_discard_pending_hot_reload(TsfgEngineHandle engine);
int32_t tsfg_engine_set_tpak_public_key(
    TsfgEngineHandle engine,
    const uint8_t ed25519_pubkey[32] /* NULL clears pinned key (mount fails closed) */
);
int32_t tsfg_engine_set_tpak_base_hash(
    TsfgEngineHandle engine,
    const uint8_t base_build_hash[32] /* NULL clears pinned base build hash */
);
int32_t tsfg_engine_bind_patch_redirect_table(
    TsfgEngineHandle engine,
    void** table_ptr,
    const TsfgPatchRedirectEntry* descriptors,
    uint32_t slot_count
);
int32_t tsfg_engine_mount_tpak(
    TsfgEngineHandle engine,
    const uint8_t* tpak_bytes,
    size_t tpak_len,
    TsfgTpakStatus* out_status /* optional; NULL allowed */
);
int32_t tsfg_engine_rollback_tpak(
    TsfgEngineHandle engine,
    TsfgTpakStatus* out_status /* optional; NULL allowed */
);
int32_t tsfg_engine_get_tpak_status(
    TsfgEngineHandle engine,
    TsfgTpakStatus* out_status
);
int32_t tsfg_engine_mount_patch_package(
    TsfgEngineHandle engine,
    const uint8_t* tpak_bytes,
    size_t tpak_len,
    const uint8_t ed25519_pubkey[32]
);
int32_t tsfg_engine_rollback_patch_package(TsfgEngineHandle engine);
void tsfg_engine_destroy(TsfgEngineHandle engine);
void tsfg_engine_set_user_data(TsfgEngineHandle engine, void* user_data);
void* tsfg_engine_get_user_data(TsfgEngineHandle engine);
void tsfg_engine_set_call_budget(TsfgEngineHandle engine, uint64_t fuel, uint32_t max_depth);
void tsfg_engine_set_log_callback(TsfgEngineHandle engine, TsfgLogCallback callback, void* user_data);
bool tsfg_engine_get_stats(TsfgEngineHandle engine, TsfgEngineStats* out_stats);
bool tsfg_engine_get_last_trap_info(TsfgEngineHandle engine, TsfgTrapInfo* out_info);
bool tsfg_engine_get_last_trap_info_sized(TsfgEngineHandle engine, TsfgTrapInfo* out_info, size_t out_size);
void tsfg_rt_clear_trap_if_idle(TsfgEngineHandle engine);
void tsfg_engine_enable_profiling(TsfgEngineHandle engine, uint8_t enabled);
int32_t tsfg_engine_export_profile_json(TsfgEngineHandle engine, char** out_json_ptr, size_t* out_json_len);
void tsfg_engine_free_buffer(TsfgEngineHandle engine, void* ptr, size_t len);

/* Leak-free one-shot bytecode evaluation (destroys temporary module/VM after eval). */
int32_t tsfg_engine_eval_i32(
    TsfgEngineHandle engine,
    const uint8_t* bytecode_ptr,
    size_t bytecode_len,
    uint32_t fn_idx,
    int32_t arg0,
    int32_t arg1,
    int32_t* out_val
);

/* Reusable persistent module handle API (unified across VM `.tbc` and AOT `hot-dll`/`hot-so`). */
TsfgModuleHandle tsfg_engine_load_module(
    TsfgEngineHandle engine,
    const uint8_t* bytecode_ptr,
    size_t bytecode_len
);
TsfgModuleHandle tsfg_engine_load_module_ex(
    TsfgEngineHandle engine,
    const uint8_t* bytecode_ptr,
    size_t bytecode_len,
    uint32_t flags
);
#define TSFG_HAS_STATIC_HOT_MODULE_EX 1
#define TSFG_STATIC_HOT_MODULE_BIND_V2 1

typedef struct TsfgStaticHotModuleBind {
    uint32_t                      struct_size;
    uint32_t                      reserved;
    const TsfgHotModuleDesc*      desc;
    void**                        patch_redirect_table;
    const TsfgPatchRedirectEntry* patch_redirect_descs;
    uint32_t                      patch_redirect_count;
    const uint8_t*                companion_tbc_ptr;
    size_t                        companion_tbc_len;
    const char*                   module_name;                  /* optional logical module name for multi-module .tpak matching */
    uint32_t                      aot_fn_count;                 /* optional: tsfg_static_module_<slug>_fn_count() */
    uint32_t                      aot_fn_reserved;              /* must be 0 */
    void*                       (*aot_get_fn)(uint32_t fn_idx); /* optional: tsfg_static_module_<slug>_get_fn */
} TsfgStaticHotModuleBind;

/* Dynamic hot-library loading (fails closed returning NULL + TSFG_TRAP_CAPABILITY_DENIED on iOS/Wasm;
 * use tsfg_engine_load_static_hot_module_ex + .tbc / signed .tpak on restricted platforms). */
TsfgModuleHandle tsfg_engine_load_hot_library(
    TsfgEngineHandle engine,
    const char* path
);
TsfgModuleHandle tsfg_engine_load_hot_library_ex(
    TsfgEngineHandle engine,
    const char* path,
    uint32_t flags
);
TSFG_RT_API TsfgModuleHandle tsfg_engine_load_static_hot_module_ex(
    TsfgEngineHandle eng,
    const TsfgStaticHotModuleBind* bind,
    uint32_t flags
);
int32_t tsfg_module_run_init(
    TsfgEngineHandle engine,
    TsfgModuleHandle mod
);
void tsfg_engine_unload_module(TsfgEngineHandle engine, TsfgModuleHandle mod);
int32_t tsfg_module_eval_i32(
    TsfgModuleHandle mod,
    uint32_t fn_idx,
    int32_t arg0,
    int32_t arg1,
    int32_t* out_val
);
int32_t tsfg_module_find_export(
    TsfgModuleHandle mod,
    const char* export_name,
    uint32_t* out_fn_idx
);
int32_t tsfg_module_call(
    TsfgModuleHandle mod,
    const char* export_name,
    const TsfgVal* args,
    uint32_t argc,
    TsfgVal* out_val
);
int32_t tsfg_module_call_idx(
    TsfgModuleHandle mod,
    uint32_t fn_idx,
    const TsfgVal* args,
    uint32_t argc,
    TsfgVal* out_val
);

/* ========================================================================= */
/* AOT Execution Context, Semantic Fuel, Traps & Managed Exceptions          */
/* ========================================================================= */
void tsfg_rt_reset_call(TsfgEngineHandle eng, uint64_t fuel, uint32_t max_depth);
uint32_t tsfg_rt_enter_nested_budget(TsfgEngineHandle eng, uint64_t fuel, uint32_t rem_depth);
void tsfg_rt_leave_nested_budget(TsfgEngineHandle eng, uint32_t prev_max_depth);
uint64_t tsfg_rt_get_fuel(TsfgEngineHandle eng);
int32_t tsfg_rt_fuel_step(TsfgEngineHandle eng, uint32_t cost);
void tsfg_rt_set_trap(TsfgEngineHandle eng, int32_t trap_code);
void tsfg_rt_record_aot_frame(TsfgEngineHandle eng, const char* file, uint32_t line, uint32_t column, const char* function_name);
int32_t tsfg_rt_get_trap(TsfgEngineHandle eng);
const char* tsfg_trap_code_name(int32_t trap_code);
void tsfg_rt_throw(TsfgEngineHandle eng, TsfgVal payload);
int32_t tsfg_rt_has_exc(TsfgEngineHandle eng);
TsfgVal tsfg_rt_take_exc(TsfgEngineHandle eng);
size_t tsfg_rt_format_exception_utf8(TsfgEngineHandle eng, TsfgVal exc, uint8_t* out_buf, size_t out_cap);

/* ========================================================================= */
/* GenGc Shadow Frames, Objects, Arrays, Canonical WTF-8 Strings, Collections*/
/* ========================================================================= */
void tsfg_rt_push_shadow_frame(TsfgEngineHandle eng, TsfgAotShadowFrame* frame);
void tsfg_rt_pop_shadow_frame(TsfgEngineHandle eng, TsfgAotShadowFrame* frame);
void tsfg_rt_gc_safepoint(TsfgEngineHandle eng);

void* tsfg_rt_alloc_obj(TsfgEngineHandle eng, uint64_t type_id, uint32_t scalar_fields, uint32_t ref_fields);
uint64_t tsfg_rt_obj_type_id(void* obj);
uint64_t tsfg_rt_obj_get_scalar(void* obj, uint32_t idx);
void tsfg_rt_obj_set_scalar(void* obj, uint32_t idx, uint64_t val);
void* tsfg_rt_obj_get_ref(void* obj, uint32_t idx);
void tsfg_rt_obj_set_ref(TsfgEngineHandle eng, void* obj, uint32_t idx, void* child);

void* tsfg_rt_alloc_array(TsfgEngineHandle eng, uint32_t initial_len);
void* tsfg_rt_alloc_byte_array(TsfgEngineHandle eng, uint32_t initial_len);
void* tsfg_rt_alloc_packed_array(TsfgEngineHandle eng, uint32_t elem_kind, uint32_t initial_len);
uint32_t tsfg_rt_array_len(void* arr);
TsfgVal tsfg_rt_array_get(TsfgEngineHandle eng, void* arr, uint32_t idx);
void tsfg_rt_array_set(TsfgEngineHandle eng, void* arr, uint32_t idx, TsfgVal val);
uint32_t tsfg_rt_array_push(TsfgEngineHandle eng, void* arr, TsfgVal val);
TsfgVal tsfg_rt_array_pop(TsfgEngineHandle eng, void* arr);
void tsfg_rt_array_resize(TsfgEngineHandle eng, void* arr, uint32_t new_len);
const uint8_t* tsfg_rt_byte_array_data(void* arr_obj, uint32_t* out_len);
size_t tsfg_rt_array_copy_u8(void* arr_obj, uint8_t* out_buf, size_t out_cap);

void* tsfg_rt_alloc_span(TsfgEngineHandle eng, void* arr, uint32_t start, uint32_t len, uint32_t is_mut);
void tsfg_rt_span_release(TsfgEngineHandle eng, void* span_obj);
uint32_t tsfg_rt_span_len(TsfgEngineHandle eng, void* span_obj);
TsfgVal tsfg_rt_span_get(TsfgEngineHandle eng, void* span_obj, uint32_t idx);
void tsfg_rt_span_set(TsfgEngineHandle eng, void* span_obj, uint32_t idx, TsfgVal val);
int32_t tsfg_rt_span_is_mutable(TsfgEngineHandle eng, void* span_obj);
TsfgVal tsfg_rt_span_get_unchecked(TsfgEngineHandle eng, void* span_obj, uint32_t idx);
void tsfg_rt_span_set_unchecked(TsfgEngineHandle eng, void* span_obj, uint32_t idx, TsfgVal val);

void* tsfg_rt_alloc_string_u16(TsfgEngineHandle eng, const uint16_t* units, uint32_t len);
void* tsfg_rt_alloc_string_utf8(TsfgEngineHandle eng, const uint8_t* utf8, uint32_t byte_len);
uint32_t tsfg_rt_string_len(void* str);
uint32_t tsfg_rt_string_char_code_at(TsfgEngineHandle eng, void* str, uint32_t idx);
void* tsfg_rt_string_concat(TsfgEngineHandle eng, void* a, void* b);
void* tsfg_rt_string_slice(TsfgEngineHandle eng, void* s, int32_t start, int32_t end);
void* tsfg_rt_string_to_case(TsfgEngineHandle eng, void* s, int32_t to_upper);
void tsfg_rt_console_write(TsfgEngineHandle eng, void* str, int32_t level);
int32_t tsfg_rt_string_to_strict_view(TsfgEngineHandle eng, void* str, TsfgStringView* out_view);
void* tsfg_rt_string_to_lossy_view(TsfgEngineHandle eng, void* str);
size_t tsfg_rt_string_copy_utf8_lossy(void* str, uint8_t* out_buf, size_t out_cap);
uint32_t tsfg_rt_string_view_byte_len(TsfgEngineHandle eng, void* str);
uint32_t tsfg_rt_string_view_byte_at(TsfgEngineHandle eng, void* str, int32_t idx);
void* tsfg_rt_map_entries(TsfgEngineHandle eng, void* map_obj);
void* tsfg_rt_set_values(TsfgEngineHandle eng, void* set_obj);
float tsfg_rt_round_f16(double val);
uint32_t tsfg_rt_f16_to_u16_bits(float val);
float tsfg_rt_u16_bits_to_f16(uint32_t bits);
void* tsfg_rt_val_to_string_parts(TsfgEngineHandle eng, uint16_t tag, uint64_t payload);
void* tsfg_rt_val_to_string(TsfgEngineHandle eng, TsfgVal val);

void* tsfg_rt_alloc_env(TsfgEngineHandle eng, uint32_t slot_count, void* parent_env);
void* tsfg_rt_alloc_closure(TsfgEngineHandle eng, uint32_t fn_id, void* env_obj);

void* tsfg_rt_alloc_map(TsfgEngineHandle eng);
TsfgVal tsfg_rt_map_get(TsfgEngineHandle eng, void* map_obj, TsfgVal key);
void tsfg_rt_map_set(TsfgEngineHandle eng, void* map_obj, TsfgVal key, TsfgVal val);
int32_t tsfg_rt_map_has(TsfgEngineHandle eng, void* map_obj, TsfgVal key);
int32_t tsfg_rt_map_delete(TsfgEngineHandle eng, void* map_obj, TsfgVal key);
uint32_t tsfg_rt_map_size(void* map_obj);
void tsfg_rt_map_clear(TsfgEngineHandle eng, void* map_obj);

void* tsfg_rt_alloc_set(TsfgEngineHandle eng);
void tsfg_rt_set_add(TsfgEngineHandle eng, void* set_obj, TsfgVal val);
int32_t tsfg_rt_set_has(TsfgEngineHandle eng, void* set_obj, TsfgVal val);
int32_t tsfg_rt_set_delete(TsfgEngineHandle eng, void* set_obj, TsfgVal val);
uint32_t tsfg_rt_set_size(void* set_obj);
void tsfg_rt_set_clear(TsfgEngineHandle eng, void* set_obj);

TsfgVal tsfg_rt_global_get(TsfgEngineHandle eng, uint32_t slot);
void tsfg_rt_global_set(TsfgEngineHandle eng, uint32_t slot, TsfgVal val);

/* Exact R01 Integer Division, Remainder, and Shift-Count Checks */
int32_t tsfg_rt_div_i32(TsfgEngineHandle eng, int32_t a, int32_t b);
int32_t tsfg_rt_rem_i32(TsfgEngineHandle eng, int32_t a, int32_t b);
int64_t tsfg_rt_div_i64(TsfgEngineHandle eng, int64_t a, int64_t b);
int64_t tsfg_rt_rem_i64(TsfgEngineHandle eng, int64_t a, int64_t b);
int32_t tsfg_rt_shift_check(TsfgEngineHandle eng, int64_t count, uint32_t bit_width);

/* Pure-Software Deterministic IEEE-754 Math (Bit-Identical Across Hosts, Zero libm/FMA) */
double tsfg_rt_det_sqrt_f64(double x);
double tsfg_rt_det_sin_f64(double x);
double tsfg_rt_det_cos_f64(double x);
double tsfg_rt_det_tan_f64(double x);
double tsfg_rt_det_asin_f64(double x);
double tsfg_rt_det_acos_f64(double x);
double tsfg_rt_det_atan_f64(double x);
double tsfg_rt_det_atan2_f64(double y, double x);
double tsfg_rt_det_exp_f64(double x);
double tsfg_rt_det_log_f64(double x);
double tsfg_rt_det_pow_f64(double x, double y);
double tsfg_rt_det_cbrt_f64(double x);
double tsfg_rt_det_hypot_f64(double x, double y);
double tsfg_rt_det_fmod_f64(double a, double b);
float  tsfg_rt_det_fmod_f32(float a, float b);

/* ========================================================================= */
/* Unified FunctionCell Hot-Reload Dispatch & Shared-Host Patch DLL API      */
/* ========================================================================= */
int32_t tsfg_rt_register_hot_native(TsfgEngineHandle eng, uint32_t fn_id, TsfgHotNativeFn fn_ptr);
uint32_t tsfg_rt_register_dynamic_hot_fn(TsfgEngineHandle eng, TsfgHotNativeFn fn_ptr);
int32_t tsfg_rt_call_hot(
    TsfgEngineHandle eng,
    uint32_t fn_id,
    void* env_obj,
    const TsfgVal* args,
    uint32_t argc,
    TsfgVal* out_val
);
int32_t tsfg_rt_call_hot_local(
    TsfgEngineHandle eng,
    TsfgHotNativeFn fn_ptr,
    void* env_obj,
    const TsfgVal* args,
    uint32_t argc,
    TsfgVal* out_val
);
int32_t tsfg_rt_register_host_fn(TsfgEngineHandle eng, const char* name, TsfgHotNativeFn fn_ptr);
int32_t tsfg_rt_call_host_fn(
    TsfgEngineHandle eng,
    const uint8_t* name_ptr,
    size_t name_len,
    const TsfgVal* args,
    uint32_t argc,
    TsfgVal* out_val
);

/* ========================================================================= */
/* Epoch-Guarded Value-Plane Scratch Arena (Zero GenGc Allocation)           */
/* ========================================================================= */
TsfgArenaMark   tsfg_rt_arena_mark(TsfgEngineHandle eng);
int32_t         tsfg_rt_arena_rewind(TsfgEngineHandle eng, TsfgArenaMark mark);
void            tsfg_rt_arena_reset(TsfgEngineHandle eng);
size_t          tsfg_rt_arena_used_bytes(TsfgEngineHandle eng);
size_t          tsfg_rt_arena_peak_bytes(TsfgEngineHandle eng);
TsfgScratchSpan tsfg_rt_arena_alloc_span(TsfgEngineHandle eng, uint16_t elem_tag, uint32_t len, uint32_t is_mut);
TsfgVal         tsfg_rt_arena_span_get(TsfgEngineHandle eng, TsfgScratchSpan span, uint32_t idx);
void            tsfg_rt_arena_span_set(TsfgEngineHandle eng, TsfgScratchSpan span, uint32_t idx, TsfgVal val);
uint64_t        tsfg_rt_gc_alloc_count(TsfgEngineHandle eng);
uint64_t        tsfg_rt_scratch_mark_gen(TsfgEngineHandle eng);
int32_t         tsfg_rt_scratch_rewind_gen(TsfgEngineHandle eng, uint64_t mark_gen);
uint64_t        tsfg_rt_scratch_alloc_span_h(TsfgEngineHandle eng, uint32_t elem_kind, uint32_t len, uint32_t is_mut);
uint64_t        tsfg_rt_scratch_alloc_read_span_h(TsfgEngineHandle eng, uint32_t elem_kind, const TsfgVal* src);
uint32_t        tsfg_rt_scratch_span_len_h(TsfgEngineHandle eng, uint64_t span_h);
void            tsfg_rt_scratch_span_get_h(TsfgEngineHandle eng, uint64_t span_h, uint32_t idx, TsfgVal* out_val);
void            tsfg_rt_scratch_span_set_h(TsfgEngineHandle eng, uint64_t span_h, uint32_t idx, const TsfgVal* val);
const uint8_t*  tsfg_rt_scratch_span_bytes(TsfgEngineHandle eng, uint64_t handle, uint32_t* out_len);
uint32_t        tsfg_rt_scratch_write_op(TsfgEngineHandle eng, uint32_t op_code, uint64_t span_h, uint32_t offset, const TsfgVal* val);
void            tsfg_rt_vec_op(TsfgEngineHandle eng, uint32_t op_code, const TsfgVal* args, uint32_t argc, TsfgVal* out_val);
void            tsfg_rt_vec_field_get(TsfgEngineHandle eng, uint32_t vec_kind, uint32_t field_idx, const TsfgVal* vec_val, TsfgVal* out_val);
void            tsfg_rt_byte_view_new(TsfgEngineHandle eng, const TsfgVal* view, uint32_t is_writer, TsfgVal* out_val);
void            tsfg_rt_byte_view_release(TsfgEngineHandle eng, const TsfgVal* cursor);
void            tsfg_rt_byte_op(TsfgEngineHandle eng, uint32_t op_code, const TsfgVal* cursor, const TsfgVal* arg, TsfgVal* out_val);

#define TSFG_HOST_API_ABI_VERSION 1u

typedef struct TsfgHostApi {
    uint32_t abi_version;
    uint32_t struct_size;
    void     (*reset_call)(TsfgEngineHandle eng, uint64_t fuel, uint32_t max_depth);
    uint64_t (*get_fuel)(TsfgEngineHandle eng);
    int32_t  (*fuel_step)(TsfgEngineHandle eng, uint32_t cost);
    void     (*set_trap)(TsfgEngineHandle eng, int32_t trap_code);
    int32_t  (*get_trap)(TsfgEngineHandle eng);
    void     (*throw_val)(TsfgEngineHandle eng, TsfgVal payload);
    int32_t  (*has_exc)(TsfgEngineHandle eng);
    TsfgVal  (*take_exc)(TsfgEngineHandle eng);
    void     (*push_shadow_frame)(TsfgEngineHandle eng, TsfgAotShadowFrame* frame);
    void     (*pop_shadow_frame)(TsfgEngineHandle eng, TsfgAotShadowFrame* frame);
    void     (*gc_safepoint)(TsfgEngineHandle eng);
    void*    (*alloc_obj)(TsfgEngineHandle eng, uint64_t type_id, uint32_t scalar_fields, uint32_t ref_fields);
    uint64_t (*obj_type_id)(void* obj);
    uint64_t (*obj_get_scalar)(void* obj, uint32_t idx);
    void     (*obj_set_scalar)(void* obj, uint32_t idx, uint64_t val);
    void*    (*obj_get_ref)(void* obj, uint32_t idx);
    void     (*obj_set_ref)(TsfgEngineHandle eng, void* obj, uint32_t idx, void* child);
    void*    (*alloc_array)(TsfgEngineHandle eng, uint32_t initial_len);
    uint32_t (*array_len)(void* arr);
    TsfgVal  (*array_get)(TsfgEngineHandle eng, void* arr, uint32_t idx);
    void     (*array_set)(TsfgEngineHandle eng, void* arr, uint32_t idx, TsfgVal val);
    uint32_t (*array_push)(TsfgEngineHandle eng, void* arr, TsfgVal val);
    TsfgVal  (*array_pop)(TsfgEngineHandle eng, void* arr);
    void     (*array_resize)(TsfgEngineHandle eng, void* arr, uint32_t new_len);
    void*    (*alloc_span)(TsfgEngineHandle eng, void* arr, uint32_t start, uint32_t len, uint32_t is_mut);
    void     (*span_release)(TsfgEngineHandle eng, void* span_obj);
    uint32_t (*span_len)(TsfgEngineHandle eng, void* span_obj);
    TsfgVal  (*span_get)(TsfgEngineHandle eng, void* span_obj, uint32_t idx);
    void     (*span_set)(TsfgEngineHandle eng, void* span_obj, uint32_t idx, TsfgVal val);
    void*    (*alloc_string_u16)(TsfgEngineHandle eng, const uint16_t* units, uint32_t len);
    uint32_t (*string_len)(void* str);
    uint32_t (*string_char_code_at)(TsfgEngineHandle eng, void* str, uint32_t idx);
    void*    (*string_concat)(TsfgEngineHandle eng, void* a, void* b);
    void*    (*string_slice)(TsfgEngineHandle eng, void* s, int32_t start, int32_t end);
    int32_t  (*string_to_strict_view)(TsfgEngineHandle eng, void* str, TsfgStringView* out_view);
    void*    (*val_to_string_parts)(TsfgEngineHandle eng, uint16_t tag, uint64_t payload);
    void*    (*alloc_env)(TsfgEngineHandle eng, uint32_t slot_count, void* parent_env);
    void*    (*alloc_closure)(TsfgEngineHandle eng, uint32_t fn_id, void* env_obj);
    void*    (*alloc_map)(TsfgEngineHandle eng);
    TsfgVal  (*map_get)(TsfgEngineHandle eng, void* map_obj, TsfgVal key);
    void     (*map_set)(TsfgEngineHandle eng, void* map_obj, TsfgVal key, TsfgVal val);
    int32_t  (*map_has)(TsfgEngineHandle eng, void* map_obj, TsfgVal key);
    int32_t  (*map_delete)(TsfgEngineHandle eng, void* map_obj, TsfgVal key);
    uint32_t (*map_size)(void* map_obj);
    void*    (*alloc_set)(TsfgEngineHandle eng);
    void     (*set_add)(TsfgEngineHandle eng, void* set_obj, TsfgVal val);
    int32_t  (*set_has)(TsfgEngineHandle eng, void* set_obj, TsfgVal val);
    int32_t  (*set_delete)(TsfgEngineHandle eng, void* set_obj, TsfgVal val);
    uint32_t (*set_size)(void* set_obj);
    TsfgVal  (*global_get)(TsfgEngineHandle eng, uint32_t slot);
    void     (*global_set)(TsfgEngineHandle eng, uint32_t slot, TsfgVal val);
    int32_t  (*div_i32)(TsfgEngineHandle eng, int32_t a, int32_t b);
    int32_t  (*rem_i32)(TsfgEngineHandle eng, int32_t a, int32_t b);
    int64_t  (*div_i64)(TsfgEngineHandle eng, int64_t a, int64_t b);
    int64_t  (*rem_i64)(TsfgEngineHandle eng, int64_t a, int64_t b);
    int32_t  (*shift_check)(TsfgEngineHandle eng, int64_t count, uint32_t bit_width);
    int32_t  (*register_hot_native)(TsfgEngineHandle eng, uint32_t fn_id, TsfgHotNativeFn fn_ptr);
    uint32_t (*register_dynamic_hot_fn)(TsfgEngineHandle eng, TsfgHotNativeFn fn_ptr);
    int32_t  (*call_hot)(TsfgEngineHandle eng, uint32_t fn_id, void* env_obj, const TsfgVal* args, uint32_t argc, TsfgVal* out_val);
    void     (*map_clear)(TsfgEngineHandle eng, void* map_obj);
    void     (*set_clear)(TsfgEngineHandle eng, void* set_obj);
    uint32_t (*enter_nested_budget)(TsfgEngineHandle eng, uint64_t fuel, uint32_t rem_depth);
    void     (*leave_nested_budget)(TsfgEngineHandle eng, uint32_t prev_max_depth);
    int32_t  (*call_hot_local)(TsfgEngineHandle eng, TsfgHotNativeFn fn_ptr, void* env_obj, const TsfgVal* args, uint32_t argc, TsfgVal* out_val);
    void*    (*string_to_case)(TsfgEngineHandle eng, void* s, int32_t to_upper);
    void     (*console_write)(TsfgEngineHandle eng, void* str, int32_t level);
    uint32_t (*string_view_byte_len)(TsfgEngineHandle eng, void* str);
    uint32_t (*string_view_byte_at)(TsfgEngineHandle eng, void* str, int32_t idx);
    void*    (*string_to_lossy_view)(TsfgEngineHandle eng, void* str);
    void*    (*map_entries)(TsfgEngineHandle eng, void* map_obj);
    void*    (*set_values)(TsfgEngineHandle eng, void* set_obj);
    float    (*round_f16)(double val);
    uint32_t (*f16_to_u16_bits)(float val);
    float    (*u16_bits_to_f16)(uint32_t bits);
    TsfgArenaMark   (*arena_mark)(TsfgEngineHandle eng);
    int32_t         (*arena_rewind)(TsfgEngineHandle eng, TsfgArenaMark mark);
    void            (*arena_reset)(TsfgEngineHandle eng);
    size_t          (*arena_used_bytes)(TsfgEngineHandle eng);
    size_t          (*arena_peak_bytes)(TsfgEngineHandle eng);
    TsfgScratchSpan (*arena_alloc_span)(TsfgEngineHandle eng, uint16_t elem_tag, uint32_t len, uint32_t is_mut);
    TsfgVal         (*arena_span_get)(TsfgEngineHandle eng, TsfgScratchSpan span, uint32_t idx);
    void            (*arena_span_set)(TsfgEngineHandle eng, TsfgScratchSpan span, uint32_t idx, TsfgVal val);
    int32_t         (*span_is_mutable)(TsfgEngineHandle eng, void* span_obj);
    TsfgVal         (*span_get_unchecked)(TsfgEngineHandle eng, void* span_obj, uint32_t idx);
    void            (*span_set_unchecked)(TsfgEngineHandle eng, void* span_obj, uint32_t idx, TsfgVal val);
    uint64_t        (*scratch_mark_gen)(TsfgEngineHandle eng);
    int32_t         (*scratch_rewind_gen)(TsfgEngineHandle eng, uint64_t mark_gen);
    uint64_t        (*scratch_alloc_span_h)(TsfgEngineHandle eng, uint32_t elem_kind, uint32_t len, uint32_t is_mut);
    uint64_t        (*scratch_alloc_read_span_h)(TsfgEngineHandle eng, uint32_t elem_kind, const TsfgVal* src);
    uint32_t        (*scratch_span_len_h)(TsfgEngineHandle eng, uint64_t span_h);
    void            (*scratch_span_get_h)(TsfgEngineHandle eng, uint64_t span_h, uint32_t idx, TsfgVal* out_val);
    void            (*scratch_span_set_h)(TsfgEngineHandle eng, uint64_t span_h, uint32_t idx, const TsfgVal* val);
    void            (*vec_op)(TsfgEngineHandle eng, uint32_t op_code, const TsfgVal* args, uint32_t argc, TsfgVal* out_val);
    void            (*vec_field_get)(TsfgEngineHandle eng, uint32_t vec_kind, uint32_t field_idx, const TsfgVal* vec_val, TsfgVal* out_val);
    void            (*byte_view_new)(TsfgEngineHandle eng, const TsfgVal* view, uint32_t is_writer, TsfgVal* out_val);
    void            (*byte_view_release)(TsfgEngineHandle eng, const TsfgVal* cursor);
    void            (*byte_op)(TsfgEngineHandle eng, uint32_t op_code, const TsfgVal* cursor, const TsfgVal* arg, TsfgVal* out_val);
    int32_t         (*call_host_fn)(TsfgEngineHandle eng, const uint8_t* name_ptr, size_t name_len, const TsfgVal* args, uint32_t argc, TsfgVal* out_val);
    uint32_t        (*scratch_write_op)(TsfgEngineHandle eng, uint32_t op_code, uint64_t span_h, uint32_t offset, const TsfgVal* val);
    void            (*record_aot_frame)(TsfgEngineHandle eng, const char* file, uint32_t line, uint32_t column, const char* function_name);
    void*           (*alloc_byte_array)(TsfgEngineHandle eng, uint32_t initial_len);
    void*           (*alloc_packed_array)(TsfgEngineHandle eng, uint32_t elem_kind, uint32_t initial_len);
} TsfgHostApi;

/* ========================================================================= */
/* E5 Dynamic ECS World, Change-Tick & Deterministic CommandBuffer C-ABI     */
/* ========================================================================= */
typedef struct TsfgEcsCmdQueueOpaque* TsfgEcsCmdQueueHandle;

typedef struct TsfgEcsCmdReplayStats {
    uint64_t recorded;
    uint64_t replayed;
    uint64_t spawned;
    uint64_t despawned;
    uint64_t added_components;
    uint64_t updated_components;
    uint64_t removed_components;
    uint64_t rejected_stale;
    uint64_t rejected_invalid;
    uint64_t replay_tick;
} TsfgEcsCmdReplayStats;

uint64_t tsfg_ecs_change_tick(TsfgEngineHandle eng);
uint64_t tsfg_ecs_advance_tick(TsfgEngineHandle eng);
size_t   tsfg_ecs_live_count(TsfgEngineHandle eng);
int32_t  tsfg_ecs_register_component(TsfgEngineHandle eng, const char* name, size_t stride, size_t alignment);
int32_t  tsfg_ecs_spawn(TsfgEngineHandle eng, uint64_t mask, TsfgResourceHandle* out_handle);
int32_t  tsfg_ecs_despawn(TsfgEngineHandle eng, TsfgResourceHandle entity);
int32_t  tsfg_ecs_set_component_bytes(TsfgEngineHandle eng, TsfgResourceHandle entity, uint32_t comp_id, const uint8_t* bytes, size_t len);
int32_t  tsfg_ecs_get_component_bytes(TsfgEngineHandle eng, TsfgResourceHandle entity, uint32_t comp_id, uint8_t* out_bytes, size_t len);
int32_t  tsfg_ecs_world_digest(TsfgEngineHandle eng, uint8_t out_sha256[32]);

TsfgEcsCmdQueueHandle tsfg_ecs_cmd_queue_create(TsfgEngineHandle eng, uint32_t worker_count);
void    tsfg_ecs_cmd_queue_destroy(TsfgEngineHandle eng, TsfgEcsCmdQueueHandle queue);
int32_t tsfg_ecs_cmd_spawn(TsfgEcsCmdQueueHandle queue, uint32_t worker_idx, uint32_t sys_idx, uint64_t chunk_id, uint32_t row_idx, uint32_t local_seq, const uint32_t* comp_ids, const uint8_t* const* payloads, const size_t* payload_lens, uint32_t comp_count, TsfgResourceHandle* out_placeholder);
int32_t tsfg_ecs_cmd_despawn(TsfgEcsCmdQueueHandle queue, uint32_t worker_idx, uint32_t sys_idx, uint64_t chunk_id, uint32_t row_idx, uint32_t local_seq, TsfgResourceHandle entity);
int32_t tsfg_ecs_cmd_add_component(TsfgEcsCmdQueueHandle queue, uint32_t worker_idx, uint32_t sys_idx, uint64_t chunk_id, uint32_t row_idx, uint32_t local_seq, TsfgResourceHandle entity, uint32_t comp_id, const uint8_t* bytes, size_t len);
int32_t tsfg_ecs_cmd_remove_component(TsfgEcsCmdQueueHandle queue, uint32_t worker_idx, uint32_t sys_idx, uint64_t chunk_id, uint32_t row_idx, uint32_t local_seq, TsfgResourceHandle entity, uint32_t comp_id);
int32_t tsfg_ecs_cmd_replay(TsfgEngineHandle eng, TsfgEcsCmdQueueHandle queue, TsfgEcsCmdReplayStats* out_stats);

typedef struct TsfgEcsChunkView {
    uint64_t                  chunk_id;
    uint32_t                  row_count;
    uint32_t                  worker_slot;
    uint32_t                  comp_count;
    uint32_t                  reserved;
    const TsfgResourceHandle* entities;
    uint8_t* const*           comp_data;
    const size_t*             comp_strides;
    TsfgEcsCmdQueueHandle     cmd_queue;
} TsfgEcsChunkView;

typedef int32_t (*TsfgEcsChunkKernelFn)(
    TsfgEngineHandle engine,
    const TsfgEcsChunkView* chunk,
    void* user_ctx
);

int32_t tsfg_ecs_dispatch_chunk_wave(
    TsfgEngineHandle eng,
    uint32_t sys_idx,
    const uint32_t* comp_ids,
    const uint8_t* is_write_flags,
    uint32_t comp_count,
    TsfgEcsChunkKernelFn kernel_fn,
    void* user_ctx,
    TsfgEcsCmdReplayStats* out_replay_stats
);

typedef struct TsfgEcsColumnSpanView {
    uint32_t                  struct_size;
    uint32_t                  archetype_id;
    uint64_t                  chunk_id;
    uint32_t                  row_count;
    uint32_t                  comp_id;
    uint32_t                  elem_stride;
    uint32_t                  field_count;
    uint64_t                  last_changed_tick;
    const TsfgResourceHandle* entities;
    const uint8_t*            aos_data;
    const uint8_t* const*     soa_columns;
    const size_t*             soa_column_strides;
} TsfgEcsColumnSpanView;

/* Return 0 to continue iteration; any non-zero value stops early and is propagated. */
typedef int32_t (*TsfgEcsColumnSpanVisitorFn)(
    const TsfgEcsColumnSpanView* view,
    void* user_ctx
);

/* Zero-copy, zero-allocation read-only Archetype column span iterator.
 * Acquires a read borrow guard on each matching chunk column while invoking `visitor`
 * (blocking structural mutations on that chunk), skipping chunks with
 * `last_changed_tick < min_changed_tick`.
 * Return codes: 0 ok, -1 invalid engine, -2 invalid arg/comp_id/field_count,
 * -3 BorrowConflict (active writer on a matching column), or visitor's non-zero code. */
TSFG_RT_API int32_t tsfg_ecs_iter_component_columns_ro(
    TsfgEngineHandle eng,
    uint32_t comp_id,
    uint64_t min_changed_tick,
    TsfgEcsColumnSpanVisitorFn visitor,
    void* user_ctx,
    uint32_t* out_chunks_visited,
    uint64_t* out_rows_visited
);

/* ========================================================================= */
/* S8 External Vulkan 1.3 Zero-Copy Buffer Interop & Compute Dispatch C-ABI  */
/* ========================================================================= */
#define TSFG_GPU_BUFFER_READ    0x01u
#define TSFG_GPU_BUFFER_WRITE   0x02u
#define TSFG_GPU_BUFFER_UNIFORM 0x04u

typedef struct TsfgGpuExternalBufferBinding {
    uint32_t binding;
    uint32_t buffer_handle;
    uint64_t offset_bytes; /* relative offset within imported buffer slice */
    uint64_t range_bytes;  /* 0 means full remaining range of imported slice */
} TsfgGpuExternalBufferBinding;

typedef struct TsfgGpuComputeDispatchDesc {
    uint32_t                            struct_size;
    uint32_t                            binding_count;
    const uint8_t*                      spirv_bytes;
    size_t                              spirv_len;
    const char*                         entry_point; /* optional; NULL uses SPIR-V OpEntryPoint */
    const TsfgGpuExternalBufferBinding* bindings;
    uint32_t                            group_count_x;
    uint32_t                            group_count_y;
    uint32_t                            group_count_z;
    uint32_t                            push_constant_bytes;
    const void*                         push_constants;
    void*                               host_command_buffer; /* optional VkCommandBuffer; NULL submits on borrowed VkQueue */
} TsfgGpuComputeDispatchDesc;

/* Return codes: 0 ok, -1 invalid engine, -2 invalid arg/desc/handle/range,
   -3 missing GPU device or required Vulkan proc/compute queue, -4 OOM,
   -5 unsupported Vulkan API version (< 1.3), -6 Vulkan call/device-lost/fence failure. */
int32_t tsfg_gpu_import_external_buffer(
    TsfgEngineHandle engine,
    void* vk_buffer,
    uint64_t offset_bytes,
    uint64_t size_bytes,
    uint32_t flags,
    uint32_t* out_buffer_handle
);

int32_t tsfg_gpu_release_external_buffer(
    TsfgEngineHandle engine,
    uint32_t buffer_handle
);

int32_t tsfg_gpu_dispatch_external_compute(
    TsfgEngineHandle engine,
    const TsfgGpuComputeDispatchDesc* desc
);

int32_t tsfg_gpu_reclaim_recorded(TsfgEngineHandle engine);

/* ========================================================================= */
/* WebAssembly (wasm32-web) Freestanding Runtime Exports & LinearShadowStack */
/* ========================================================================= */
#define TSFG_WEB_ABI_VERSION          1u
#define TSFG_WEB_THREADING_SINGLE     1u
#define TSFG_WEB_THREADING_SHARED     2u
#define TSFG_WEB_CAPABILITY_DENIED    (-100)
#define TSFG_WEB_CAPABILITY_LOCKED    (-101)
#define TSFG_WEB_INVALID_TABLE_SLOT   0xFFFFFFFFu

typedef struct TsfgLinearRootFrameHeader {
    uint32_t prev;
    uint32_t descriptor_id;
} TsfgLinearRootFrameHeader;

uint32_t tsfg_web_abi_version(void);
uint32_t tsfg_web_threading_mode(void);
int32_t  tsfg_web_init_host_capabilities(uint32_t dynamic_native_code);
uint32_t tsfg_web_alloc(uint32_t size, uint32_t align);
void     tsfg_web_free(uint32_t ptr, uint32_t size, uint32_t align);
void     tsfg_web_trap_stub(void);
uint32_t tsfg_web_table_alloc_slot(void);
int32_t  tsfg_web_table_free_slot(uint32_t slot);
int32_t  tsfg_web_patch_bytecode(TsfgEngineHandle eng, uint32_t mod_id, const uint8_t* bc_ptr, uint32_t bc_len);
int32_t  tsfg_web_prepare_native_patch(TsfgEngineHandle eng, const uint8_t* patch_ptr, uint32_t patch_len);
int32_t  tsfg_web_commit_native_patch(TsfgEngineHandle eng, uint32_t fn_id, uint32_t table_slot);
uint32_t tsfg_web_reclaim_epoch(TsfgEngineHandle eng);
void     tsfg_web_worker_init(uint32_t tls_base);
int32_t  tsfg_web_worker_invoke(uint32_t cb_table_idx, uint32_t task_idx, uint32_t ctx_ptr, uint32_t worker_slot);
int32_t  tsfg_web_ecs_run_wave(TsfgEngineHandle eng, uint32_t entity_count, uint32_t iterations, uint8_t* out_hash_32);
void     tsfg_web_gc_shadow_push(uint32_t frame_ptr);
void     tsfg_web_gc_shadow_pop(void);
uint32_t tsfg_web_gc_collect(TsfgEngineHandle eng);

/* Monomorphic i32-keyed Map / Set C-ABI Fast Paths */
TSFG_RT_API TsfgVal tsfg_rt_map_get_i32(TsfgEngineHandle eng, void* map_raw, int32_t key_i32);
TSFG_RT_API void    tsfg_rt_map_set_i32(TsfgEngineHandle eng, void* map_raw, int32_t key_i32, TsfgVal val);
TSFG_RT_API int32_t tsfg_rt_map_has_i32(TsfgEngineHandle eng, void* map_raw, int32_t key_i32);
TSFG_RT_API int32_t tsfg_rt_set_has_i32(TsfgEngineHandle eng, void* set_raw, int32_t val_i32);
TSFG_RT_API void    tsfg_rt_set_add_i32(TsfgEngineHandle eng, void* set_raw, int32_t val_i32);

/* Monomorphic Object-Reference-keyed Map / Set C-ABI Fast Paths */
TSFG_RT_API TsfgVal tsfg_rt_map_get_ref(TsfgEngineHandle eng, void* map_raw, uint32_t key_tag, void* key_raw);
TSFG_RT_API void    tsfg_rt_map_set_ref(TsfgEngineHandle eng, void* map_raw, uint32_t key_tag, void* key_raw, TsfgVal val);
TSFG_RT_API int32_t tsfg_rt_map_has_ref(TsfgEngineHandle eng, void* map_raw, uint32_t key_tag, void* key_raw);
TSFG_RT_API int32_t tsfg_rt_set_has_ref(TsfgEngineHandle eng, void* set_raw, uint32_t val_tag, void* val_raw);
TSFG_RT_API void    tsfg_rt_set_add_ref(TsfgEngineHandle eng, void* set_raw, uint32_t val_tag, void* val_raw);

/* Direct Unboxed Value-Plane Vec3f/Vec4f/Quatf/Mat4f Pack/Unpack Helpers */
TSFG_RT_API uint64_t tsfg_rt_vec4_pack(TsfgEngineHandle eng, float x, float y, float z, float w);
TSFG_RT_API int32_t  tsfg_rt_vec4_unpack(TsfgEngineHandle eng, uint32_t expected_tag, uint32_t actual_tag, uint64_t payload, float* out_xyzw);
TSFG_RT_API uint64_t tsfg_rt_mat4_pack(TsfgEngineHandle eng, const float* cols_f32x16);
TSFG_RT_API int32_t  tsfg_rt_mat4_unpack(TsfgEngineHandle eng, uint32_t actual_tag, uint64_t payload, float* out_f32x16);

/* ========================================================================= */
/* Multi-Tenant UGC / Mod Capability Isolation Compartment ABI (`1.4.0`)     */
/* ========================================================================= */
typedef struct TsfgCompartmentOpaque* TsfgCompartmentHandle;

typedef enum TsfgCompartmentState {
    TSFG_COMPARTMENT_ACTIVE   = 0,
    TSFG_COMPARTMENT_FAULTED  = 1,
    TSFG_COMPARTMENT_UNLOADED = 2
} TsfgCompartmentState;

typedef void (*TsfgCompartmentDiscardFn)(void* user_data);
typedef void (*TsfgCompartmentRollbackFn)(void* user_data, uint64_t rollback_token);
typedef void (*TsfgCompartmentFaultFn)(
    void* user_data,
    int32_t trap_code,
    const uint8_t* reason_utf8,
    size_t reason_len,
    uint32_t line,
    uint32_t column
);

typedef struct TsfgCompartmentPolicy {
    uint32_t                  struct_size;
    uint32_t                  max_call_depth;
    size_t                    max_heap_bytes;
    uint64_t                  frame_fuel_limit;
    size_t                    arena_bytes;
    const char* const*        allowed_host_fns;
    uint32_t                  allowed_host_fn_count;
    uint32_t                  allowed_ecs_read_count;
    const uint32_t*           allowed_ecs_read;
    const uint32_t*           allowed_ecs_write;
    uint32_t                  allowed_ecs_write_count;
    uint32_t                  max_consecutive_faults;
    void*                     callback_user_data;
    TsfgCompartmentDiscardFn  discard_pending_fn;
    TsfgCompartmentRollbackFn rollback_fn;
    TsfgCompartmentFaultFn    fault_callback_fn;
    const char*               mod_name;
    const char*               mod_pubkey_fingerprint;
} TsfgCompartmentPolicy;

typedef struct TsfgCompartmentStats {
    uint32_t struct_size;
    uint32_t state;
    uint32_t is_tripped;
    uint32_t fault_count;
    int32_t  last_trap_code;
    uint32_t last_trap_line;
    uint32_t last_trap_column;
    uint32_t loaded_modules;
    uint64_t fuel_remaining;
    uint64_t total_fuel_used;
    size_t   heap_live_bytes;
    size_t   heap_peak_bytes;
    size_t   max_heap_bytes;
    uint64_t rollback_count;
    uint64_t discard_count;
    uint64_t denied_cap_count;
    char     last_reason[128];
} TsfgCompartmentStats;

TSFG_RT_API TsfgCompartmentHandle tsfg_compartment_create(TsfgEngineHandle eng, const TsfgCompartmentPolicy* policy);
TSFG_RT_API void                  tsfg_compartment_destroy(TsfgCompartmentHandle comp);
TSFG_RT_API int32_t               tsfg_compartment_unload(TsfgCompartmentHandle comp);
TSFG_RT_API int32_t               tsfg_compartment_get_status(TsfgCompartmentHandle comp, uint32_t* out_state);
TSFG_RT_API TsfgModuleHandle      tsfg_compartment_load_module(TsfgCompartmentHandle comp, const uint8_t* bytecode_ptr, size_t bytecode_len);
TSFG_RT_API int32_t               tsfg_compartment_verify_tmeta(TsfgCompartmentHandle comp, const uint8_t* tmeta_ptr, size_t tmeta_len);
TSFG_RT_API TsfgModuleHandle      tsfg_compartment_load_module_with_tmeta(TsfgCompartmentHandle comp, const uint8_t* bytecode_ptr, size_t bytecode_len, const uint8_t* tmeta_ptr, size_t tmeta_len);
TSFG_RT_API int32_t               tsfg_compartment_reset_frame(TsfgCompartmentHandle comp);
TSFG_RT_API int32_t               tsfg_compartment_set_rollback_token(TsfgCompartmentHandle comp, uint64_t rollback_token);
TSFG_RT_API int32_t               tsfg_compartment_check_capability(TsfgCompartmentHandle comp, const char* host_fn_name);
TSFG_RT_API int32_t               tsfg_compartment_check_ecs_access(TsfgCompartmentHandle comp, uint32_t comp_id, uint32_t is_write);
TSFG_RT_API int32_t               tsfg_compartment_trip(TsfgCompartmentHandle comp, int32_t trap_code, const char* reason_utf8);
TSFG_RT_API int32_t               tsfg_compartment_is_tripped(TsfgCompartmentHandle comp);
TSFG_RT_API int32_t               tsfg_compartment_stats(TsfgCompartmentHandle comp, TsfgCompartmentStats* out_stats);
TSFG_RT_API int32_t               tsfg_compartment_register_host_fn(TsfgCompartmentHandle comp, const char* name, TsfgHotNativeFn fn_ptr);
TSFG_RT_API int32_t               tsfg_compartment_call_i32(TsfgCompartmentHandle comp, TsfgModuleHandle mod, uint32_t fn_idx, int32_t arg0, int32_t arg1, int32_t* out_val);
TSFG_RT_API int32_t               tsfg_compartment_call(TsfgCompartmentHandle comp, TsfgModuleHandle mod, const char* export_name, const TsfgVal* args, uint32_t argc, TsfgVal* out_val);
TSFG_RT_API size_t                tsfg_compartment_get_last_error(TsfgCompartmentHandle comp, char* out_buf, size_t out_cap);

/* ========================================================================= */
/* Wave P4-1: Opt-In Zero-Overhead Profiler Hooks (Perfetto / Tracy)         */
/* ========================================================================= */
typedef void (*TsfgProfilerZoneBeginFn)(
    void*       user_ctx,
    const char* name,
    uint32_t    name_len,
    const char* category,
    uint32_t    tid,
    uint64_t    extra_u64
);
typedef void (*TsfgProfilerZoneEndFn)(
    void*       user_ctx,
    const char* name,
    uint32_t    name_len,
    uint32_t    tid,
    uint64_t    extra_u64
);
typedef void (*TsfgProfilerCounterFn)(
    void*       user_ctx,
    const char* name,
    uint32_t    name_len,
    int64_t     value_i64,
    uint32_t    tid
);
typedef void (*TsfgProfilerFrameMarkFn)(
    void*    user_ctx,
    uint32_t frame_idx,
    uint64_t frame_ns
);

typedef struct TsfgProfilerHooks {
    uint32_t                struct_size;
    uint32_t                flags;
    void*                   user_ctx;
    TsfgProfilerZoneBeginFn on_zone_begin;
    TsfgProfilerZoneEndFn   on_zone_end;
    TsfgProfilerCounterFn   on_counter;
    TsfgProfilerFrameMarkFn on_frame_mark;
} TsfgProfilerHooks;

/* Passing NULL detaches cleanly with zero production hot-path overhead. */
TSFG_RT_API int32_t tsfg_engine_set_profiler_hooks(TsfgEngineHandle eng, const TsfgProfilerHooks* hooks);
TSFG_RT_API void    tsfg_profiler_record_zone(TsfgEngineHandle eng, const char* category, const char* name, uint64_t duration_ns, uint64_t extra_u64);
TSFG_RT_API void    tsfg_profiler_record_counter(TsfgEngineHandle eng, const char* name, int64_t value_i64);
TSFG_RT_API void    tsfg_profiler_frame_mark(TsfgEngineHandle eng, uint32_t frame_idx, uint64_t frame_ns);
TSFG_RT_API void    tsfg_profiler_emit_compartment_counters(TsfgEngineHandle eng);

/* ========================================================================= */
/* Wave P4-1: ECS Flight Recorder, ReplayRing & `.treplay` ("TSFGREP1") ABI  */
/* ========================================================================= */
typedef struct TsfgEcsReplayOpaque* TsfgEcsReplayHandle;

enum TsfgReplayDigestMode {
    TSFG_REPLAY_DIGEST_NONE           = 0,
    TSFG_REPLAY_DIGEST_FRAME_HASH     = 1,
    TSFG_REPLAY_DIGEST_FULL_HIERARCHY = 2
};

enum TsfgReplayEventKind {
    TSFG_REPLAY_EVENT_CUSTOM    = 0,
    TSFG_REPLAY_EVENT_INPUT     = 1,
    TSFG_REPLAY_EVENT_HOST_CALL = 2,
    TSFG_REPLAY_EVENT_RNG_SEED  = 3,
    TSFG_REPLAY_EVENT_SPAWN     = 4,
    TSFG_REPLAY_EVENT_DESPAWN   = 5
};

TSFG_RT_API TsfgEcsReplayHandle tsfg_ecs_replay_create(TsfgEngineHandle eng, uint32_t capacity, uint64_t world_seed, uint32_t digest_mode);
TSFG_RT_API void                tsfg_ecs_replay_destroy(TsfgEngineHandle eng, TsfgEcsReplayHandle replay);
TSFG_RT_API int32_t             tsfg_ecs_replay_set_digest_mode(TsfgEcsReplayHandle replay, uint32_t digest_mode);
TSFG_RT_API int32_t             tsfg_ecs_replay_capture_base(TsfgEngineHandle eng, TsfgEcsReplayHandle replay);
TSFG_RT_API int32_t             tsfg_ecs_replay_record_event(TsfgEcsReplayHandle replay, uint32_t frame_idx, uint16_t event_kind, uint64_t key_or_id, const uint8_t* raw_bytes, uint32_t raw_len);
TSFG_RT_API int32_t             tsfg_ecs_replay_record_frame(TsfgEngineHandle eng, TsfgEcsReplayHandle replay, uint32_t frame_idx);
TSFG_RT_API int32_t             tsfg_ecs_replay_restore_frame(TsfgEngineHandle eng, TsfgEcsReplayHandle replay, uint32_t frame_idx);
TSFG_RT_API int32_t             tsfg_ecs_replay_get_frame_hash(TsfgEcsReplayHandle replay, uint32_t frame_idx, uint64_t* out_hash);
TSFG_RT_API uint32_t            tsfg_ecs_replay_active_frames(TsfgEcsReplayHandle replay);
TSFG_RT_API int32_t             tsfg_ecs_replay_export(TsfgEngineHandle eng, TsfgEcsReplayHandle replay, uint8_t** out_ptr, size_t* out_len);

/* ========================================================================= */
/* Wave P4-4A: Zero-Embedded-RHI 7-Function Compute Backend Delegate         */
/* ========================================================================= */
#define TSFG_GPU_BACKEND_UNKNOWN   0u
#define TSFG_GPU_BACKEND_VULKAN    1u
#define TSFG_GPU_BACKEND_D3D12     2u
#define TSFG_GPU_BACKEND_METAL     3u
#define TSFG_GPU_BACKEND_WEBGPU    4u
#define TSFG_GPU_BACKEND_GODOT_RD  5u
#define TSFG_GPU_BACKEND_MOCK      6u

#define TSFG_GPU_TARGET_SPIRV      0u
#define TSFG_GPU_TARGET_DXIL       1u
#define TSFG_GPU_TARGET_HLSL       2u
#define TSFG_GPU_TARGET_MSL        3u
#define TSFG_GPU_TARGET_WGSL       4u

#define TSFG_GPU_BUF_STORAGE       0x01u
#define TSFG_GPU_BUF_UNIFORM       0x02u
#define TSFG_GPU_BUF_INDIRECT      0x04u
#define TSFG_GPU_BUF_READBACK      0x08u
#define TSFG_GPU_BUF_UPLOAD        0x10u

#define TSFG_GPU_BARRIER_COMPUTE_TO_COMPUTE   0x01u
#define TSFG_GPU_BARRIER_COMPUTE_TO_INDIRECT  0x02u
#define TSFG_GPU_BARRIER_TRANSFER_TO_COMPUTE  0x04u
#define TSFG_GPU_BARRIER_COMPUTE_TO_TRANSFER  0x08u

#define TSFG_GPU_CAP_BINDLESS_BUFFERS   0x01u
#define TSFG_GPU_CAP_BINDLESS_TEXTURES  0x02u
#define TSFG_GPU_CAP_DISPATCH_INDIRECT  0x04u
#define TSFG_GPU_CAP_SUBGROUPS          0x08u
#define TSFG_GPU_CAP_FLOAT16            0x10u

typedef struct TsfgGpuPipelineDesc {
    uint32_t    struct_size;
    uint32_t    target_format;       /* TSFG_GPU_TARGET_* */
    uint32_t    workgroup_size[3];
    uint32_t    push_constant_bytes;
    uint32_t    binding_count;
    uint32_t    flags;
    const char* entry_name;
    const void* code_ptr;
    size_t      code_len;
} TsfgGpuPipelineDesc;

typedef struct TsfgGpuBindingEntry {
    uint32_t binding;
    uint32_t kind;         /* 0=storage, 1=uniform, 2=bindless_buf_array, 3=bindless_tex_array */
    uint32_t access;       /* 0=readonly, 1=writeonly, 2=readwrite */
    uint32_t is_bindless;
    uint64_t buffer_handle;
    size_t   offset;
    size_t   size;
} TsfgGpuBindingEntry;

typedef struct TsfgGpuBindGroupDesc {
    uint32_t                   struct_size;
    uint32_t                   binding_count;
    uint32_t                   push_constants_len;
    uint32_t                   reserved;
    const TsfgGpuBindingEntry* entries;
    const void*                push_constants_ptr;
} TsfgGpuBindGroupDesc;

typedef int32_t (*TsfgGpuCreatePipelineFn)(void* user_ctx, const TsfgGpuPipelineDesc* desc, uint64_t* out_pipeline);
typedef int32_t (*TsfgGpuEnsureBufferFn)(void* user_ctx, uint64_t buffer_key, size_t byte_size, uint32_t usage_flags, uint64_t* out_buffer);
typedef int32_t (*TsfgGpuUploadSliceFn)(void* user_ctx, void* cmd_ctx, uint64_t buffer, size_t dst_offset, const void* src_ptr, size_t byte_len);
typedef int32_t (*TsfgGpuDispatch3DFn)(void* user_ctx, void* cmd_ctx, uint64_t pipeline, const TsfgGpuBindGroupDesc* bind_group, uint32_t group_x, uint32_t group_y, uint32_t group_z);
typedef int32_t (*TsfgGpuDispatchIndirectFn)(void* user_ctx, void* cmd_ctx, uint64_t pipeline, const TsfgGpuBindGroupDesc* bind_group, uint64_t args_buffer, size_t args_offset);
typedef int32_t (*TsfgGpuMemoryBarrierFn)(void* user_ctx, void* cmd_ctx, uint32_t barrier_flags);
typedef int32_t (*TsfgGpuReadbackSliceFn)(void* user_ctx, void* cmd_ctx, uint64_t buffer, size_t src_offset, void* dst_ptr, size_t byte_len);

/* Pure-C 7-function host compute delegate (struct_size versioned, zero embedded RHI). */
typedef struct TsfgComputeBackendDesc {
    uint32_t                  struct_size;
    uint32_t                  backend_kind;
    uint32_t                  flags;
    uint32_t                  reserved;
    void*                     user_ctx;
    TsfgGpuCreatePipelineFn   create_pipeline;
    TsfgGpuEnsureBufferFn     ensure_buffer;
    TsfgGpuUploadSliceFn      upload_slice;
    TsfgGpuDispatch3DFn       dispatch_3d;
    TsfgGpuDispatchIndirectFn dispatch_indirect;
    TsfgGpuMemoryBarrierFn    memory_barrier;
    TsfgGpuReadbackSliceFn    readback_slice;
} TsfgComputeBackendDesc;

TSFG_RT_API int32_t tsfg_engine_set_compute_backend(TsfgEngineHandle eng, const TsfgComputeBackendDesc* desc);
TSFG_RT_API int32_t tsfg_engine_has_compute_backend(TsfgEngineHandle eng);

#ifdef __cplusplus
}
#endif

#endif /* TSFG_RUNTIME_H */
