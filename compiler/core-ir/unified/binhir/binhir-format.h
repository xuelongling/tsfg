// SPDX-License-Identifier: MIT
// Compact Deterministic Binary HIR (`TSFGHIR2`) Wire Format Definitions.
// Shared contract between Go frontend encoder (`tsc/internal/tsfg/binhir/`)
// and C++ Core IR decoder (`compiler/core-ir/unified/binhir/`).
#pragma once

#include <cstddef>
#include <cstdint>

namespace tsfg::unified::binhir {

// 8-byte ASCII magic "TSFGHIR2"
inline constexpr char kMagic[8] = {'T', 'S', 'F', 'G', 'H', 'I', 'R', '2'};
inline constexpr uint16_t kVersionMajor = 2;
inline constexpr uint16_t kVersionMinor = 0;

// Sentinel for absent optional node / span / expression / statement reference.
inline constexpr uint32_t kInvalidId = 0xFFFFFFFFu;

// File header flags (uint64_t at offset 56..64).
inline constexpr uint64_t kFlagHasErrorDiags = 1ULL << 0;

// Hard safety limits enforced by the decoder against adversarial/fuzzed inputs.
inline constexpr size_t kHeaderBytes = 64;
inline constexpr size_t kSectionEntryBytes = 16;
inline constexpr size_t kMaxFileBytes = 128u * 1024u * 1024u; // 128 MiB
inline constexpr uint32_t kMaxSectionCount = 64u;
inline constexpr uint32_t kMaxRecordsPerSection = 4000000u;
inline constexpr uint32_t kMaxAstDepth = 512u;

// Section directory IDs (1..9 match spec §3.2.1; 10..27 hold root & flat sub-tables).
enum SectionId : uint32_t {
  SECT_STRINGS = 1,       // u32 count + u32 offsets[count+1] + UTF-8 bytes (index 0 = "")
  SECT_SPANS = 2,         // SpanRec[N] (28 B each)
  SECT_DIAGS = 3,         // DiagRec[N] (32 B each)
  SECT_TYPES = 4,         // TypeDeclRec[N] (80 B each)
  SECT_GLOBALS = 5,       // GlobalRec[N] (32 B each)
  SECT_MODULES = 6,       // ModuleRec[N] (32 B each)
  SECT_FUNCTIONS = 7,     // FunctionRec[N] (116 B each)
  SECT_STMTS = 8,         // StmtRec[N] (116 B each, pre-order)
  SECT_EXPRS = 9,         // ExprRec[N] (116 B each, pre-order)
  SECT_PROGRAM = 10,      // ProgramRec[1] (44 B)
  SECT_STR_REFS = 11,     // uint32_t[N] (4 B each; StrId lists)
  SECT_KV_PAIRS = 12,     // KvPairRec[N] (8 B each; sorted key/value StrId maps)
  SECT_FIELDS = 13,       // FieldRec[N] (24 B each)
  SECT_METHODS = 14,      // MethodSlotRec[N] (32 B each)
  SECT_PARAMS = 15,       // ParamRec[N] (24 B each)
  SECT_CAPTURES = 16,     // CaptureRec[N] (20 B each)
  SECT_ECS_SYSTEMS = 17,  // EcsSystemRec[N] (52 B each)
  SECT_ECS_ACCESSES = 18, // EcsQueryParamRec[N] (16 B each)
  SECT_ECS_FILTERS = 19,  // EcsFilterCompRec[N] (8 B each)
  SECT_GPU_KERNELS = 20,  // GpuKernelRec[N] (40 B each)
  SECT_GPU_BINDINGS = 21, // GpuBindingRec[N] (20 B each)
  SECT_GPU_SHARED = 22,   // GpuSharedRec[N] (20 B each)
  SECT_SWITCH_CASES = 23, // SwitchCaseRec[N] (16 B each)
  SECT_OBJ_PROPS = 24,    // ObjPropRec[N] (12 B each)
  SECT_STMT_REFS = 25,    // uint32_t[N] (4 B each; StmtId lists)
  SECT_EXPR_REFS = 26,    // uint32_t[N] (4 B each; ExprId lists)
  SECT_CODE_UNITS = 27,     // uint16_t[N] (2 B each; UTF-16 code units for str_lit)
  SECT_ECS_SYSTEM_V3 = 28,  // EcsSystemV3Rec[N] (52 B each; sparse ECS v3 metadata)
  SECT_FIELD_META = 29,     // FieldMetaRec[N] (40 B each; sparse @net_* field metadata)
  SECT_FN_META = 30,        // FnMetaRec[N] (32 B each; sparse @test/@rollback/@coroutine metadata)
  SECT_UNION_VARIANTS = 31, // UnionVariantRec[N] (24 B each; unboxed @value tagged union variants)
  SECT_EXPR_TYPE_ARGS = 32, // ExprTypeArgsRec[N] (12 B each; sparse call typeArgs slices)
  SECT_MAX_ID = 32,
};

// Diagnostic enum hints (lossless string IDs take precedence when non-empty).
enum DiagPhase : uint8_t {
  DIAG_PHASE_UNKNOWN = 0,
  DIAG_PHASE_PARSE = 1,
  DIAG_PHASE_TYPECHECK = 2,
  DIAG_PHASE_HIR = 3,
  DIAG_PHASE_BORROW = 4,
  DIAG_PHASE_EFFECT = 5,
  DIAG_PHASE_VERIFY = 6,
  DIAG_PHASE_MODULE = 7,
};

enum DiagSeverity : uint8_t {
  DIAG_SEV_ERROR = 0,
  DIAG_SEV_WARNING = 1,
  DIAG_SEV_INFO = 2,
  DIAG_SEV_HINT = 3,
};

// Per-record flag bit definitions.
inline constexpr uint32_t kFieldFlagReadonly = 1u << 0;
inline constexpr uint32_t kFieldFlagOptional = 1u << 1;
inline constexpr uint32_t kFieldFlagStatic = 1u << 2;

inline constexpr uint32_t kMethodFlagOverride = 1u << 0;
inline constexpr uint32_t kMethodFlagOptional = 1u << 1;

inline constexpr uint32_t kTypeFlagIsAbi = 1u << 0;

inline constexpr uint32_t kGlobalFlagMutable = 1u << 0;
inline constexpr uint32_t kGlobalFlagExported = 1u << 1;

inline constexpr uint32_t kParamFlagOptional = 1u << 0;
inline constexpr uint32_t kParamFlagCaptured = 1u << 1;

inline constexpr uint32_t kCaptureFlagMutable = 1u << 0;

inline constexpr uint32_t kFnFlagExported = 1u << 0;
inline constexpr uint32_t kFnFlagIsAbi = 1u << 1;
inline constexpr uint32_t kFnFlagNeedsEnv = 1u << 2;
inline constexpr uint32_t kFnFlagGenerator = 1u << 3;

inline constexpr uint32_t kEcsV3FlagRollbackSafe = 1u << 0;

inline constexpr uint32_t kFieldMetaNetSync = 1u << 0;
inline constexpr uint32_t kFieldMetaHasNetBits = 1u << 1;
inline constexpr uint32_t kFieldMetaHasNetQuantize = 1u << 2;

inline constexpr uint32_t kFnMetaIsTest = 1u << 0;
inline constexpr uint32_t kFnMetaTestDualTier = 1u << 1;
inline constexpr uint32_t kFnMetaHasMaxFuel = 1u << 2;
inline constexpr uint32_t kFnMetaHasMaxAllocBytes = 1u << 3;
inline constexpr uint32_t kFnMetaIsPropertyTest = 1u << 4;
inline constexpr uint32_t kFnMetaRollbackSafe = 1u << 5;
inline constexpr uint32_t kFnMetaIsCoroutine = 1u << 6;
inline constexpr uint32_t kFnMetaIsValueCoroutine = 1u << 7;

inline constexpr uint32_t kStmtFlagMutable = 1u << 0;
inline constexpr uint32_t kStmtFlagCaptured = 1u << 1;
inline constexpr uint32_t kStmtFlagHasCatch = 1u << 2;
inline constexpr uint32_t kStmtFlagFreshEnv = 1u << 3;

inline constexpr uint32_t kObjPropFlagSpread = 1u << 0;

inline constexpr uint32_t kExprFlagBoolVal = 1u << 0;
inline constexpr uint32_t kExprFlagPrefix = 1u << 1;
inline constexpr uint32_t kExprFlagOptional = 1u << 2;
inline constexpr uint32_t kExprFlagDelegate = 1u << 3;

// All wire structs are little-endian with explicit fixed field widths and zero implicit padding.
#pragma pack(push, 1)

struct FileHeader {
  char magic[8];
  uint16_t version_major;
  uint16_t version_minor;
  uint32_t section_count;
  uint64_t total_byte_len;
  uint8_t payload_sha256[32];
  uint64_t flags;
};

struct SectionEntry {
  uint32_t section_id;
  uint32_t item_count;
  uint32_t byte_offset;
  uint32_t byte_len;
};

struct SpanRec {
  uint32_t file_str;
  int32_t start;
  int32_t end;
  int32_t start_line;
  int32_t start_col;
  int32_t end_line;
  int32_t end_col;
};

struct DiagRec {
  uint32_t code_str;
  uint32_t rule_str;
  uint32_t phase_str;
  uint32_t severity_str;
  uint32_t message_str;
  uint32_t span_id;
  int32_t upstream_code;
  uint8_t phase_u8;
  uint8_t severity_u8;
  uint16_t reserved;
};

struct KvPairRec {
  uint32_t key_str;
  uint32_t val_str;
};

struct FieldRec {
  uint32_t name_str;
  uint32_t type_str;
  int32_t index;
  uint32_t flags;
  uint32_t default_expr_id;
  uint32_t span_id;
};

struct MethodSlotRec {
  uint32_t name_str;
  uint32_t function_id_str;
  uint32_t kind_str;
  int32_t vtable_slot;
  uint32_t flags;
  uint32_t param_types_first;
  uint32_t param_types_count;
  uint32_t return_type_str;
};

struct TypeDeclRec {
  uint32_t id_str;
  uint32_t name_str;
  uint32_t kind_str;
  uint32_t module_path_str;
  int32_t numeric_type_id;
  uint32_t base_class_str;
  uint32_t implements_first;
  uint32_t implements_count;
  uint32_t flags;
  uint32_t fields_first;
  uint32_t fields_count;
  uint32_t static_fields_first;
  uint32_t static_fields_count;
  uint32_t methods_first;
  uint32_t methods_count;
  uint32_t constructor_id_str;
  uint32_t impl_classes_first;
  uint32_t impl_classes_count;
  uint32_t layout_hash_str;
  uint32_t span_id;
};

struct GlobalRec {
  uint32_t id_str;
  uint32_t name_str;
  uint32_t module_path_str;
  int32_t slot_index;
  uint32_t type_str;
  uint32_t flags;
  uint32_t init_expr_id;
  uint32_t span_id;
};

struct ModuleRec {
  uint32_t path_str;
  uint32_t imports_first;
  uint32_t imports_count;
  uint32_t exports_first;
  uint32_t exports_count;
  uint32_t init_fn_id_str;
  uint32_t global_ids_first;
  uint32_t global_ids_count;
};

struct ParamRec {
  uint32_t name_str;
  uint32_t type_str;
  uint32_t flags;
  int32_t env_slot;
  uint32_t default_expr_id;
  uint32_t span_id;
};

struct CaptureRec {
  uint32_t name_str;
  uint32_t type_str;
  int32_t slot_index;
  uint32_t flags;
  int32_t depth;
};

struct EcsQueryParamRec {
  int32_t param_index;
  uint32_t component_str;
  uint32_t component_id_str;
  uint32_t access_str;
};

struct EcsFilterCompRec {
  uint32_t component_str;
  uint32_t component_id_str;
};

struct EcsSystemRec {
  uint32_t name_str;
  uint32_t query_param_str;
  uint32_t command_param_str;
  uint32_t accesses_first;
  uint32_t accesses_count;
  uint32_t with_first;
  uint32_t with_count;
  uint32_t without_first;
  uint32_t without_count;
  uint32_t changed_first;
  uint32_t changed_count;
  uint32_t scalar_params_first;
  uint32_t scalar_params_count;
};

struct GpuBindingRec {
  int32_t param_index;
  uint32_t name_str;
  int32_t binding;
  uint32_t address_space_str;
  uint32_t element_type_str;
};

struct GpuSharedRec {
  uint32_t name_str;
  uint32_t element_type_str;
  int32_t count;
  int32_t byte_size;
  uint32_t span_id;
};

struct GpuKernelRec {
  uint32_t name_str;
  int32_t workgroup_size;
  int32_t workgroup_dim_x;
  int32_t workgroup_dim_y;
  int32_t workgroup_dim_z;
  uint32_t bindings_first;
  uint32_t bindings_count;
  uint32_t shared_first;
  uint32_t shared_count;
  int32_t total_shared_bytes;
};

struct FunctionRec {
  uint32_t id_str;
  uint32_t name_str;
  uint32_t kind_str;
  uint32_t module_path_str;
  uint32_t owner_class_str;
  uint32_t parent_fn_id_str;
  uint32_t flags;
  uint32_t params_first;
  uint32_t params_count;
  uint32_t return_type_str;
  uint32_t captures_first;
  uint32_t captures_count;
  uint32_t own_env_first;
  uint32_t own_env_count;
  uint32_t markers_first;
  uint32_t markers_count;
  uint32_t effects_first;
  uint32_t effects_count;
  uint32_t direct_calls_first;
  uint32_t direct_calls_count;
  uint32_t sig_key_str;
  uint32_t sig_hash_str;
  uint32_t effect_hash_str;
  uint32_t capture_layout_hash_str;
  uint32_t ecs_system_id;
  uint32_t gpu_kernel_id;
  uint32_t body_first;
  uint32_t body_count;
  uint32_t span_id;
};

struct SwitchCaseRec {
  uint32_t test_expr_id;
  uint32_t body_first;
  uint32_t body_count;
  uint32_t span_id;
};

struct StmtRec {
  uint32_t kind_str;
  uint32_t name_str;
  uint32_t type_str;
  uint32_t flags;
  int32_t env_slot;
  uint32_t label_str;
  uint32_t expr_id;
  uint32_t init_stmt_id;
  uint32_t cond_expr_id;
  uint32_t update_expr_id;
  uint32_t then_first;
  uint32_t then_count;
  uint32_t else_first;
  uint32_t else_count;
  uint32_t body_first;
  uint32_t body_count;
  uint32_t cases_first;
  uint32_t cases_count;
  uint32_t catch_var_str;
  uint32_t catch_type_str;
  uint32_t catch_body_first;
  uint32_t catch_body_count;
  uint32_t finally_first;
  uint32_t finally_count;
  uint32_t iter_vars_first;
  uint32_t iter_vars_count;
  uint32_t iter_types_first;
  uint32_t iter_types_count;
  uint32_t span_id;
};

struct ObjPropRec {
  uint32_t key_str;
  uint32_t value_expr_id;
  uint32_t flags;
};

struct ExprRec {
  uint32_t kind_str;
  uint32_t type_str;
  uint32_t op_str;
  uint32_t name_str;
  uint32_t target_str;
  uint32_t int_val_str;
  uint32_t float_val_str;
  uint32_t float_bits_str;
  uint32_t flags;
  uint32_t str_val_str;
  uint32_t code_units_first;
  uint32_t code_units_count;
  int32_t env_depth;
  int32_t env_slot;
  int32_t field_index;
  int32_t vtable_slot;
  uint32_t owner_type_str;
  uint32_t left_expr_id;
  uint32_t right_expr_id;
  uint32_t cond_expr_id;
  uint32_t then_expr_id;
  uint32_t else_expr_id;
  uint32_t receiver_expr_id;
  uint32_t args_first;
  uint32_t args_count;
  uint32_t props_first;
  uint32_t props_count;
  uint32_t conv_kind_str;
  uint32_t span_id;
};

struct ProgramRec {
  uint32_t schema_version_str;
  uint32_t target_str;
  uint32_t root_file_str;
  uint32_t init_order_first;
  uint32_t init_order_count;
  uint32_t exports_first;
  uint32_t exports_count;
  uint32_t static_schema_key_str;
  uint32_t static_schema_hash_str;
  uint32_t abi_hash_str;
  uint32_t reserved;
};

struct EcsSystemV3Rec {
  uint32_t ecs_system_id;
  uint32_t stage_str;
  uint32_t before_first;
  uint32_t before_count;
  uint32_t after_first;
  uint32_t after_count;
  uint32_t on_add_str;
  uint32_t on_remove_str;
  uint32_t hierarchy_rel_str;
  uint32_t pairs_first;
  uint32_t pairs_count;
  uint32_t flags;
  uint32_t reserved;
};

struct FieldMetaRec {
  uint32_t field_id;
  uint32_t flags;
  uint32_t net_bits;
  uint32_t reserved;
  double quant_min;
  double quant_max;
  double quant_step;
};

struct FnMetaRec {
  uint32_t fn_id;
  uint32_t flags;
  uint64_t max_fuel;
  uint64_t max_alloc_bytes;
  uint32_t property_runs;
  uint32_t reserved;
};

struct UnionVariantRec {
  uint32_t type_id;
  uint32_t discriminant_str;
  uint16_t discriminant_bits;
  uint16_t variant_index;
  uint32_t variant_name_str;
  int32_t tag_value;
  uint32_t variant_type_str;
};

struct ExprTypeArgsRec {
  uint32_t expr_id;
  uint32_t type_args_first;
  uint32_t type_args_count;
};

#pragma pack(pop)

static_assert(sizeof(FileHeader) == 64, "FileHeader must be 64 bytes");
static_assert(sizeof(SectionEntry) == 16, "SectionEntry must be 16 bytes");
static_assert(sizeof(SpanRec) == 28, "SpanRec must be 28 bytes");
static_assert(sizeof(DiagRec) == 32, "DiagRec must be 32 bytes");
static_assert(sizeof(KvPairRec) == 8, "KvPairRec must be 8 bytes");
static_assert(sizeof(FieldRec) == 24, "FieldRec must be 24 bytes");
static_assert(sizeof(MethodSlotRec) == 32, "MethodSlotRec must be 32 bytes");
static_assert(sizeof(TypeDeclRec) == 80, "TypeDeclRec must be 80 bytes");
static_assert(sizeof(GlobalRec) == 32, "GlobalRec must be 32 bytes");
static_assert(sizeof(ModuleRec) == 32, "ModuleRec must be 32 bytes");
static_assert(sizeof(ParamRec) == 24, "ParamRec must be 24 bytes");
static_assert(sizeof(CaptureRec) == 20, "CaptureRec must be 20 bytes");
static_assert(sizeof(EcsQueryParamRec) == 16, "EcsQueryParamRec must be 16 bytes");
static_assert(sizeof(EcsFilterCompRec) == 8, "EcsFilterCompRec must be 8 bytes");
static_assert(sizeof(EcsSystemRec) == 52, "EcsSystemRec must be 52 bytes");
static_assert(sizeof(GpuBindingRec) == 20, "GpuBindingRec must be 20 bytes");
static_assert(sizeof(GpuSharedRec) == 20, "GpuSharedRec must be 20 bytes");
static_assert(sizeof(GpuKernelRec) == 40, "GpuKernelRec must be 40 bytes");
static_assert(sizeof(FunctionRec) == 116, "FunctionRec must be 116 bytes");
static_assert(sizeof(SwitchCaseRec) == 16, "SwitchCaseRec must be 16 bytes");
static_assert(sizeof(StmtRec) == 116, "StmtRec must be 116 bytes");
static_assert(sizeof(ObjPropRec) == 12, "ObjPropRec must be 12 bytes");
static_assert(sizeof(ExprRec) == 116, "ExprRec must be 116 bytes");
static_assert(sizeof(ProgramRec) == 44, "ProgramRec must be 44 bytes");
static_assert(sizeof(EcsSystemV3Rec) == 52, "EcsSystemV3Rec must be 52 bytes");
static_assert(sizeof(FieldMetaRec) == 40, "FieldMetaRec must be 40 bytes");
static_assert(sizeof(FnMetaRec) == 32, "FnMetaRec must be 32 bytes");
static_assert(sizeof(UnionVariantRec) == 24, "UnionVariantRec must be 24 bytes");
static_assert(sizeof(ExprTypeArgsRec) == 12, "ExprTypeArgsRec must be 12 bytes");

} // namespace tsfg::unified::binhir
