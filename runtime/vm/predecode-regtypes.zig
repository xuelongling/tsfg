// SPDX-License-Identifier: MIT
//! Predecode-Time SSA Def-Use Web Splitting, Dead-Initializer Elimination, Static Register Type
//! Inference, ScratchSpan Element Tag Propagation, Per-Site Vtable & ArrayKind IC Indexing,
//! Call-Window Overlap Analysis, and Specialized Static-Scalar Opcode Rewriting (VM-4B / VM-4C).

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const values = @import("../core/values.zig");
const vec_math = @import("../core/vec-math.zig");
const predecode = @import("predecode.zig");
const super_mod = @import("superinstructions.zig");

const Op = bc.Op;
const ValTag = bc.ValTag;
const RefBitSet = predecode.RefBitSet;
const PredecodedInst = predecode.PredecodedInst;
const ArithKind = super_mod.ArithKind;

// Internal Specialized Static-Scalar & Monomorphic-IC Opcodes (fused/inst8 stream only; NEVER on disk).
pub const OP_SUPER_FOR_INC_IMM_BACKEDGE_SS: u8 = 8;
pub const CONV_EXTRA_STATIC_I32_TO_U32: u32 = 2;
pub const OP_SUPER_ARITH2_SS: u8 = 197;
pub const OP_SUPER_FOR_INC1_LT_I32_SS: u8 = 199;
pub const OP_CONST_I32_SS: u8 = 213;
pub const OP_CONST_U32_SS: u8 = 214;
pub const OP_CONST_BOOL_SS: u8 = 215;
pub const OP_CONST_F32_SS: u8 = 216;
pub const OP_CONST_F64_SS: u8 = 217;
pub const OP_MOV_SS: u8 = 218;
pub const OP_ADD_I32_SS: u8 = 219;
pub const OP_SUB_I32_SS: u8 = 220;
pub const OP_MUL_I32_SS: u8 = 221;
pub const OP_NEG_I32_SS: u8 = 222;
pub const OP_LT_I32_SS: u8 = 223;
pub const OP_LE_I32_SS: u8 = 224;
pub const OP_GT_I32_SS: u8 = 225;
pub const OP_GE_I32_SS: u8 = 226;
pub const OP_ADD_F32_SS: u8 = 227;
pub const OP_SUB_F32_SS: u8 = 228;
pub const OP_MUL_F32_SS: u8 = 229;
pub const OP_DIV_F32_SS: u8 = 230;
pub const OP_ADD_F64_SS: u8 = 231;
pub const OP_SUB_F64_SS: u8 = 232;
pub const OP_MUL_F64_SS: u8 = 233;
pub const OP_DIV_F64_SS: u8 = 234;
pub const OP_NEG_F64_SS: u8 = 235;
pub const OP_LT_F64_SS: u8 = 236;
pub const OP_LE_F64_SS: u8 = 237;
pub const OP_GT_F64_SS: u8 = 238;
pub const OP_GE_F64_SS: u8 = 239;
pub const OP_BOOL_NOT_SS: u8 = 240;
pub const OP_BIT_AND_I32_SS: u8 = 241;
pub const OP_BIT_OR_I32_SS: u8 = 242;
pub const OP_BIT_XOR_I32_SS: u8 = 243;
pub const OP_SHL_I32_SS: u8 = 244;
pub const OP_SHR_I32_SS: u8 = 245;
pub const OP_USHR_I32_SS: u8 = 246;
pub const OP_SUPER_ADD_I32_IMM_SS: u8 = 247;
pub const OP_SUPER_SUB_MUL_I32_IMM_SS: u8 = 248;
pub const OP_SUPER_LOCAL_ARITH_MOV_SS: u8 = 249;
pub const OP_SUPER_FOR_INC_LT_BACKEDGE_SS: u8 = 250;
pub const OP_MACRO_ARITH_I32_SS: u8 = 251;
pub const OP_ARRAY_GET_IC: u8 = 252;
pub const OP_ARRAY_SET_IC: u8 = 253;
pub const OP_SUPER_SPAN_GET_CONST_IC: u8 = 254;
pub const OP_SUPER_SPAN_GET_ADD_IC: u8 = 255;

/// Flag in `PredecodedInst.extra` for `call_direct` / `call_method` / `call_hot` when zero-copy window overlap is proven safe.
pub const CALL_FLAG_OVERLAP_OK: u32 = 1;
/// Bit 30 in `Inst8.imm32` for `call_direct` / `call_method` / `call_hot` / `OP_CALL_INTRA_SCALAR_FAST` (zero `side16` load).
pub const CALL_IMM_OVERLAP_BIT: u32 = 1 << 30;
pub const CALL_IMM_TARGET_MASK: u32 = 0x3FFF_FFFF;

// Wave V1 internal `Inst8.op` multiplexing & `CompactObj8` / ultra-light call opcodes
// (used ONLY inside `inst8_stream`; `side16_base[pc].op` retains the original canonical `Op`).
pub const OP_COLD_SIDECAR: u8 = 212;
pub const OP_NEW_COMPACT8_FAST: u8 = 126;
pub const OP_CLONE_COMPACT8_FAST: u8 = 127;
pub const OP_FIELD_GET_COMPACT_SCALAR: u8 = 128;
pub const OP_FIELD_GET_COMPACT_REF: u8 = 129;
pub const OP_FIELD_SET_COMPACT_SCALAR: u8 = 130;
pub const OP_FIELD_SET_COMPACT_REF: u8 = 131;
pub const OP_CALL_INTRA_SCALAR_FAST: u8 = 132;

// Wave V2A sidecar-free `Inst8` superinstructions & strict zero-FMA float opcodes
// (skip 157 = hot `Op.str_view_byte_at`; colliding canonical ops map to `OP_COLD_SIDECAR`).
pub const OP_ADD_I32_IMM_SS: u8 = 133;
pub const OP_SUB_I32_IMM_SS: u8 = 134;
pub const OP_MUL_I32_IMM_SS: u8 = 139;
pub const OP_BR_IF_LT_I32_FAST: u8 = 140;
pub const OP_BR_IF_LE_I32_FAST: u8 = 141;
pub const OP_BR_IF_EQ_I32_FAST: u8 = 142;
pub const OP_BR_IF_NE_I32_FAST: u8 = 143;
pub const OP_FUEL_BR_IF_LT_I32_FAST: u8 = 144;
pub const OP_FUEL_BR_IF_LE_I32_FAST: u8 = 148;
pub const OP_FUEL_BR_IF_EQ_I32_FAST: u8 = 149;
pub const OP_FUEL_BR_IF_NE_I32_FAST: u8 = 150;
pub const OP_FOR_INC_STRIDE_LT_I32_SS: u8 = 151;
pub const OP_FUEL_FOR_INC_STRIDE_LT_I32_SS: u8 = 152;
pub const OP_FMUL_FADD_F64_SS: u8 = 153;
pub const OP_FMUL_FSUB_F64_SS: u8 = 154;
pub const OP_FMUL_FADD_F32_SS: u8 = 155;
pub const OP_FMUL_FSUB_F32_SS: u8 = 156;
pub const OP_BR_IF_LT_F64_SS: u8 = 158;
pub const OP_BR_IF_NLT_F64_SS: u8 = 159;
pub const OP_FUEL_BR_IF_LT_F64_SS: u8 = 160;
pub const OP_FUEL_BR_IF_NLT_F64_SS: u8 = 161;
pub const OP_BR_IF_LT_F32_SS: u8 = 162;
pub const OP_BR_IF_NLT_F32_SS: u8 = 163;
pub const OP_FUEL_BR_IF_LT_F32_SS: u8 = 164;
pub const OP_BR_IF_LT_U32_FAST: u8 = 183;
pub const OP_BR_IF_LE_U32_FAST: u8 = 184;
pub const OP_FUEL_BR_IF_LT_U32_FAST: u8 = 185;
pub const OP_FUEL_BR_IF_LE_U32_FAST: u8 = 186;
pub const OP_BR_IF_LE_F64_SS: u8 = 187;
pub const OP_BR_IF_NLE_F64_SS: u8 = 188;
pub const OP_FUEL_BR_IF_LE_F64_SS: u8 = 189;
pub const OP_FUEL_BR_IF_NLE_F64_SS: u8 = 190;
pub const OP_BR_IF_LE_F32_SS: u8 = 191;
pub const OP_BR_IF_NLE_F32_SS: u8 = 192;
pub const OP_FUEL_BR_IF_LE_F32_SS: u8 = 193;
pub const OP_FUEL_BR_IF_NLE_F32_SS: u8 = 194;
pub const OP_FUEL_BR_IF_NLT_F32_SS: u8 = 195;

// Wave V3A sidecar-free typed array `_SS`, packed-ref, swap, and MRU scratch-span leaf opcodes
// (colliding canonical `bc.Op` values `13..18` redirect to `OP_COLD_SIDECAR = 212`).
pub const OP_ARRAY_GET_I32_IC_SS: u8 = 13;
pub const OP_ARRAY_SET_I32_IC_SS: u8 = 14;
pub const OP_ARRAY_GET_F64_IC_SS: u8 = 15;
pub const OP_ARRAY_GET_PACKED_REF_IC: u8 = 16;
pub const OP_ARRAY_SWAP_I32_IC: u8 = 17;
pub const OP_SCRATCH_GET_SS: u8 = 18;
pub const OP_WARM_PURE_SIDECAR: u8 = 19;

// Wave V3.5A sidecar-free `f64[]` set, `bool[]` get/set, and null-branch leaf opcodes
// (colliding canonical `bc.Op` values `88..94` redirect to `OP_COLD_SIDECAR = 212`).
pub const OP_ARRAY_SET_F64_IC_SS: u8 = 88;
pub const OP_ARRAY_GET_BOOL_IC_SS: u8 = 89;
pub const OP_ARRAY_SET_BOOL_IC_SS: u8 = 90;
pub const OP_BR_IF_NULL_FAST: u8 = 91;
pub const OP_BR_IF_NOT_NULL_FAST: u8 = 92;
pub const OP_SCRATCH_SET_SS: u8 = 93;
pub const OP_CONV_I32_TO_U32_SS: u8 = 94;
pub const OP_VEC_MOV: u8 = 95;
pub const OP_FASTCALL_BUILTIN: u8 = 96;

/// `Inst8.imm32` bit flags for wide-vector `Op.vec_op` and `Op.vec_field_get` fast paths.
pub const VEC_IMM_VREG_PACKED: u32 = 1 << 16;
pub const VEC_IMM_STATIC_DST: u32 = 1 << 17;
pub const VEC_FIELD_IMM_STATIC_DST: u32 = 1 << 16;
pub const VEC_FIELD_IMM_VREG_BIT: u32 = 1 << 24;

/// Luau-style zero-frame pure non-GC builtin IDs for `OP_FASTCALL_BUILTIN`.
pub const FastCallId = enum(u8) {
    math_sin = 0,
    math_cos = 1,
    math_sqrt = 2,
    math_abs = 3,
    math_min = 4,
    math_max = 5,
    math_floor = 6,
    math_ceil = 7,
    math_imul = 8,
    math_clz32 = 9,
    math_fround = 10,
    vec2f = 11,
    vec3f = 12,
    vec4f = 13,
    quatf_identity = 14,
    quatf_from_axis_angle = 15,
    mat4f_identity = 16,
    mat4f_trs = 17,
    vec_add = 18,
    vec_sub = 19,
    vec_mul = 20,
    vec_scale = 21,
    vec_dot = 22,
    vec_length_sq = 23,
    vec_length = 24,
    vec_normalize = 25,
    vec_lerp = 26,
    vec_clamp = 27,
    quat_mul = 28,
    quat_rotate_vec3 = 29,
    mat4_mul = 30,
    mat4_transform_vec4 = 31,
};

/// Flags in `PredecodedInst.extra` for fused swap inside `fused_stream` (`op == Op.array_set`).
pub const ARRAY_SET_EXTRA_SWAP: u32 = super_mod.ARRAY_SET_EXTRA_SWAP;
pub const ARRAY_SET_EXTRA_SWAP_SCRATCH: u32 = super_mod.ARRAY_SET_EXTRA_SWAP_SCRATCH;
/// Modes in `Inst8.imm32` for `OP_SCRATCH_GET_SS` (0 = check `tags[b]`, 1 = static `i32`, 2 = static `u32`).
pub const SCRATCH_GET_SS_STATIC_I32_IDX: i32 = 1;
pub const SCRATCH_GET_SS_STATIC_U32_IDX: i32 = 2;

/// True iff `opc` is reused inside `inst8_stream` for an internal alias whose colliding canonical
/// `bc.Op` must be redirected to `OP_COLD_SIDECAR` before internal `inst8` rewrites run.
pub inline fn isInternalInst8Alias(opc: u8) bool {
    return (opc >= 13 and opc <= 19) or
        (opc >= 88 and opc <= 96) or
        (opc >= 126 and opc <= 134) or
        (opc >= 139 and opc <= 144) or
        (opc >= 148 and opc <= 156) or
        (opc >= 158 and opc <= 164) or
        (opc >= 183 and opc <= 195);
}

/// Single source of truth for dedicated `DISPATCH_TABLE` hot leaf handlers in `Inst8.op` space.
/// All non-hot opcodes are rewritten to `OP_COLD_SIDECAR` (212) inside `inst8_stream`, keeping
/// `side16_base[pc].op` intact and unlocking 60+ `u8` slots for specialized hot handlers.
pub fn isHotInst8Opcode(comptime opc: u8) bool {
    return switch (opc) {
        OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
        OP_SUPER_ARITH2_SS,
        OP_SUPER_FOR_INC1_LT_I32_SS,
        OP_CONST_I32_SS,
        OP_CONST_U32_SS,
        OP_CONST_BOOL_SS,
        OP_CONST_F32_SS,
        OP_CONST_F64_SS,
        OP_MOV_SS,
        OP_ADD_I32_SS,
        OP_SUB_I32_SS,
        OP_MUL_I32_SS,
        OP_NEG_I32_SS,
        OP_LT_I32_SS,
        OP_LE_I32_SS,
        OP_GT_I32_SS,
        OP_GE_I32_SS,
        OP_ADD_F32_SS,
        OP_SUB_F32_SS,
        OP_MUL_F32_SS,
        OP_DIV_F32_SS,
        OP_ADD_F64_SS,
        OP_SUB_F64_SS,
        OP_MUL_F64_SS,
        OP_DIV_F64_SS,
        OP_NEG_F64_SS,
        OP_LT_F64_SS,
        OP_LE_F64_SS,
        OP_GT_F64_SS,
        OP_GE_F64_SS,
        OP_BOOL_NOT_SS,
        OP_BIT_AND_I32_SS,
        OP_BIT_OR_I32_SS,
        OP_BIT_XOR_I32_SS,
        OP_SHL_I32_SS,
        OP_SHR_I32_SS,
        OP_USHR_I32_SS,
        OP_SUPER_ADD_I32_IMM_SS,
        OP_SUPER_SUB_MUL_I32_IMM_SS,
        OP_SUPER_LOCAL_ARITH_MOV_SS,
        OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        OP_MACRO_ARITH_I32_SS,
        OP_ARRAY_GET_IC,
        OP_ARRAY_SET_IC,
        OP_SUPER_SPAN_GET_CONST_IC,
        OP_SUPER_SPAN_GET_ADD_IC,
        OP_NEW_COMPACT8_FAST,
        OP_CLONE_COMPACT8_FAST,
        OP_FIELD_GET_COMPACT_SCALAR,
        OP_FIELD_GET_COMPACT_REF,
        OP_FIELD_SET_COMPACT_SCALAR,
        OP_FIELD_SET_COMPACT_REF,
        OP_CALL_INTRA_SCALAR_FAST,
        OP_ADD_I32_IMM_SS,
        OP_SUB_I32_IMM_SS,
        OP_MUL_I32_IMM_SS,
        OP_BR_IF_LT_I32_FAST,
        OP_BR_IF_LE_I32_FAST,
        OP_BR_IF_EQ_I32_FAST,
        OP_BR_IF_NE_I32_FAST,
        OP_FUEL_BR_IF_LT_I32_FAST,
        OP_FUEL_BR_IF_LE_I32_FAST,
        OP_FUEL_BR_IF_EQ_I32_FAST,
        OP_FUEL_BR_IF_NE_I32_FAST,
        OP_FOR_INC_STRIDE_LT_I32_SS,
        OP_FUEL_FOR_INC_STRIDE_LT_I32_SS,
        OP_FMUL_FADD_F64_SS,
        OP_FMUL_FSUB_F64_SS,
        OP_FMUL_FADD_F32_SS,
        OP_FMUL_FSUB_F32_SS,
        OP_BR_IF_LT_F64_SS,
        OP_BR_IF_NLT_F64_SS,
        OP_FUEL_BR_IF_LT_F64_SS,
        OP_FUEL_BR_IF_NLT_F64_SS,
        OP_BR_IF_LT_F32_SS,
        OP_BR_IF_NLT_F32_SS,
        OP_FUEL_BR_IF_LT_F32_SS,
        OP_BR_IF_LT_U32_FAST,
        OP_BR_IF_LE_U32_FAST,
        OP_FUEL_BR_IF_LT_U32_FAST,
        OP_FUEL_BR_IF_LE_U32_FAST,
        OP_BR_IF_LE_F64_SS,
        OP_BR_IF_NLE_F64_SS,
        OP_FUEL_BR_IF_LE_F64_SS,
        OP_FUEL_BR_IF_NLE_F64_SS,
        OP_BR_IF_LE_F32_SS,
        OP_BR_IF_NLE_F32_SS,
        OP_FUEL_BR_IF_LE_F32_SS,
        OP_FUEL_BR_IF_NLE_F32_SS,
        OP_FUEL_BR_IF_NLT_F32_SS,
        OP_ARRAY_GET_I32_IC_SS,
        OP_ARRAY_SET_I32_IC_SS,
        OP_ARRAY_GET_F64_IC_SS,
        OP_ARRAY_GET_PACKED_REF_IC,
        OP_ARRAY_SWAP_I32_IC,
        OP_SCRATCH_GET_SS,
        OP_ARRAY_SET_F64_IC_SS,
        OP_ARRAY_GET_BOOL_IC_SS,
        OP_ARRAY_SET_BOOL_IC_SS,
        OP_BR_IF_NULL_FAST,
        OP_BR_IF_NOT_NULL_FAST,
        OP_SCRATCH_SET_SS,
        OP_CONV_I32_TO_U32_SS,
        OP_VEC_MOV,
        OP_FASTCALL_BUILTIN,
        @intFromEnum(Op.nop),
        @intFromEnum(Op.fuel),
        @intFromEnum(Op.const_i32),
        @intFromEnum(Op.const_u32),
        @intFromEnum(Op.const_bool),
        @intFromEnum(Op.const_undef),
        @intFromEnum(Op.const_null),
        @intFromEnum(Op.const_f64),
        @intFromEnum(Op.mov),
        @intFromEnum(Op.assert_non_null),
        @intFromEnum(Op.add_i32),
        @intFromEnum(Op.sub_i32),
        @intFromEnum(Op.mul_i32),
        @intFromEnum(Op.lt_i32),
        @intFromEnum(Op.le_i32),
        @intFromEnum(Op.gt_i32),
        @intFromEnum(Op.ge_i32),
        @intFromEnum(Op.bool_not),
        @intFromEnum(Op.strict_eq),
        @intFromEnum(Op.br),
        @intFromEnum(Op.cond_br),
        @intFromEnum(Op.ret),
        @intFromEnum(Op.field_get),
        @intFromEnum(Op.field_set),
        @intFromEnum(Op.mark_init),
        @intFromEnum(Op.array_len),
        @intFromEnum(Op.scratch_span_get),
        @intFromEnum(Op.scratch_span_set),
        @intFromEnum(Op.str_char_code_at),
        @intFromEnum(Op.str_view_byte_at),
        @intFromEnum(Op.super_field_get_ic_arith),
        @intFromEnum(Op.super_field_inc_ic),
        @intFromEnum(Op.global_get),
        @intFromEnum(Op.global_set),
        @intFromEnum(Op.call_direct),
        @intFromEnum(Op.call_method),
        @intFromEnum(Op.call_vtable),
        @intFromEnum(Op.super_add_i32_imm),
        @intFromEnum(Op.super_inc_local_i32),
        @intFromEnum(Op.super_sub_mul_i32_imm),
        @intFromEnum(Op.super_local_arith_mov),
        @intFromEnum(Op.super_br_if_lt_i32),
        @intFromEnum(Op.guard_fn_id),
        @intFromEnum(Op.guard_shape),
        @intFromEnum(Op.call_hot),
        @intFromEnum(Op.const_f32),
        @intFromEnum(Op.add_f64),
        @intFromEnum(Op.sub_f64),
        @intFromEnum(Op.mul_f64),
        @intFromEnum(Op.div_f64),
        @intFromEnum(Op.neg_f64),
        @intFromEnum(Op.lt_f64),
        @intFromEnum(Op.le_f64),
        @intFromEnum(Op.gt_f64),
        @intFromEnum(Op.ge_f64),
        @intFromEnum(Op.add_f32),
        @intFromEnum(Op.sub_f32),
        @intFromEnum(Op.mul_f32),
        @intFromEnum(Op.div_f32),
        @intFromEnum(Op.lt_u32),
        @intFromEnum(Op.le_u32),
        @intFromEnum(Op.gt_u32),
        @intFromEnum(Op.ge_u32),
        @intFromEnum(Op.int_wrap),
        @intFromEnum(Op.conv_scalar),
        @intFromEnum(Op.array_push),
        @intFromEnum(Op.super_br_if_eq_imm),
        @intFromEnum(Op.super_for_inc_imm_backedge),
        @intFromEnum(Op.super_for_inc_lt_backedge),
        @intFromEnum(Op.macro_branch_loop),
        @intFromEnum(Op.macro_arith_i32),
        @intFromEnum(Op.macro_arith_f32),
        @intFromEnum(Op.macro_arith_f64),
        @intFromEnum(Op.macro_vec_math),
        @intFromEnum(Op.macro_field_ic),
        @intFromEnum(Op.macro_array_span),
        @intFromEnum(Op.vec_op),
        @intFromEnum(Op.vec_field_get),
        @intFromEnum(Op.math_unary),
        @intFromEnum(Op.math_binary),
        @intFromEnum(Op.byte_op),
        @intFromEnum(Op.bit_not),
        @intFromEnum(Op.map_get),
        @intFromEnum(Op.set_has),
        => true,
        else => false,
    };
}

pub const HOT_INST8_OPCODE_LUT: [256]bool = blk: {
    @setEvalBranchQuota(100_000);
    var lut: [256]bool = @splat(false);
    for (0..256) |i| lut[i] = isHotInst8Opcode(@intCast(i));
    break :blk lut;
};

pub inline fn isWarmPureSidecarOp(opc: u8) bool {
    return switch (opc) {
        @intFromEnum(Op.bit_and),
        @intFromEnum(Op.bit_or),
        @intFromEnum(Op.bit_xor),
        @intFromEnum(Op.shl_i32),
        @intFromEnum(Op.shr_i32),
        @intFromEnum(Op.ushr_i32),
        => true,
        else => false,
    };
}

pub inline fn isHotInst8OpcodeRuntime(opc: u8) bool {
    return HOT_INST8_OPCODE_LUT[opc];
}

/// Precomputed `ObjectKind` hint in `PredecodedInst.extra` for `Op.new_obj` (0 = unknown, 1 = class_instance, 2 = value_box).
pub const NEW_OBJ_EXTRA_CLASS: u32 = 1;
pub const NEW_OBJ_EXTRA_VALUE_BOX: u32 = 2;

/// Flag in `PredecodedInst.extra` for `super_br_if_cmp_i32` / `super_fuel_br_if_cmp` when both operands are static `.f64`.
pub const CMP_EXTRA_STATIC_F64: u32 = 1 << 9;

/// Flag in `PredecodedInst.extra` for `scratch_span_get` when `dst` is a static-scalar slot (zero tag/ref write).
pub const SCRATCH_GET_EXTRA_STATIC_DST: u32 = 1;

/// Flags in `PredecodedInst.extra` for `macro_arith_f32` / `macro_arith_f64` static-scalar fast paths.
pub const MACRO_EXTRA_STATIC_DST: u32 = 1;
pub const MACRO_EXTRA_STATIC_F64_ALL: u32 = 2;

pub const StaticRegTypeInfo = struct {
    entry_tags: []const ValTag = &.{},
    is_static_scalar: RefBitSet = RefBitSet.empty,
    call_window_overlap_regs: RefBitSet = RefBitSet.empty,
    uninit_scalar_mask: RefBitSet = RefBitSet.empty,
    has_uninit_nonparam_scalars: bool = false,
    has_uninit_scalars: bool = false,
    static_scalar_count: u16 = 0,
    vtable_ic_count: u32 = 0,
    array_ic_count: u32 = 0,
};

const RegState = union(enum) {
    unassigned,
    static_scalar: ValTag,
    dynamic,

    inline fn join(self: RegState, other: RegState) RegState {
        return switch (self) {
            .unassigned => other,
            .dynamic => .dynamic,
            .static_scalar => |t1| switch (other) {
                .unassigned => self,
                .dynamic => .dynamic,
                .static_scalar => |t2| if (t1 == t2) self else .dynamic,
            },
        };
    }
};

inline fn isStaticScalarTag(tag: ValTag) bool {
    return switch (tag) {
        .bool, .i32, .u32, .i64, .u64, .f32, .f64, .vec2f => true,
        else => false,
    };
}

inline fn scratchElemValTag(elem_kind: u16) ?ValTag {
    return switch (elem_kind) {
        values.SCRATCH_ELEM_BOOL => .bool,
        values.SCRATCH_ELEM_I8, values.SCRATCH_ELEM_I16, values.SCRATCH_ELEM_I32 => .i32,
        values.SCRATCH_ELEM_U8, values.SCRATCH_ELEM_U16, values.SCRATCH_ELEM_U32 => .u32,
        values.SCRATCH_ELEM_F32 => .f32,
        values.SCRATCH_ELEM_I64, values.SCRATCH_ELEM_ISIZE => .i64,
        values.SCRATCH_ELEM_U64, values.SCRATCH_ELEM_USIZE => .u64,
        values.SCRATCH_ELEM_F64 => .f64,
        else => null,
    };
}

fn inferScratchSpanElemTags(unfused: []const bc.DecodedOp, param_count: u16) [bc.MAX_REGS]?ValTag {
    const SpanSt = enum(u8) { unassigned, uniform, conflict };
    var st: [bc.MAX_REGS]SpanSt = @splat(.unassigned);
    var tg: [bc.MAX_REGS]ValTag = @splat(.@"undefined");

    const p_lim = @min(@as(usize, param_count), bc.MAX_REGS);
    for (0..p_lim) |p| st[p] = .conflict;

    for (unfused) |ins| {
        const op_e: Op = @enumFromInt(ins.op);
        switch (op_e) {
            .scratch_alloc_span, .scratch_alloc_read_span => {
                if (ins.dst >= bc.MAX_REGS) continue;
                if (scratchElemValTag(ins.b)) |et| {
                    switch (st[ins.dst]) {
                        .unassigned => {
                            st[ins.dst] = .uniform;
                            tg[ins.dst] = et;
                        },
                        .uniform => if (tg[ins.dst] != et) {
                            st[ins.dst] = .conflict;
                        },
                        .conflict => {},
                    }
                } else {
                    st[ins.dst] = .conflict;
                }
            },
            .call_direct,
            .call_indirect,
            .call_method,
            .call_hot,
            .call_vtable,
            .call_host,
            .host_call,
            .global_get,
            .field_get,
            .array_get,
            .array_pop,
            .env_get,
            .map_get,
            .catch_take,
            => if (ins.dst < bc.MAX_REGS) {
                st[ins.dst] = .conflict;
            },
            // Note: `.byte_op` and `.macro_soa_ecs` never encode register indices in RegC/RegD
            // (`.byte_op` uses only `ins.a`/`ins.b`; `.macro_soa_ecs` packs sub-op & field slots).
            else => {},
        }
    }

    var changed = true;
    while (changed) {
        changed = false;
        for (unfused) |ins| {
            const op_e: Op = @enumFromInt(ins.op);
            if (op_e == .mov or op_e == .assert_non_null) {
                if (ins.dst >= bc.MAX_REGS or ins.a >= bc.MAX_REGS) continue;
                switch (st[ins.a]) {
                    .unassigned => {},
                    .conflict => if (st[ins.dst] != .conflict) {
                        st[ins.dst] = .conflict;
                        changed = true;
                    },
                    .uniform => {
                        const et = tg[ins.a];
                        switch (st[ins.dst]) {
                            .unassigned => {
                                st[ins.dst] = .uniform;
                                tg[ins.dst] = et;
                                changed = true;
                            },
                            .uniform => if (tg[ins.dst] != et) {
                                st[ins.dst] = .conflict;
                                changed = true;
                            },
                            .conflict => {},
                        }
                    },
                }
            }
        }
    }

    var out: [bc.MAX_REGS]?ValTag = @splat(null);
    for (0..bc.MAX_REGS) |r| {
        if (st[r] == .uniform) out[r] = tg[r];
    }
    return out;
}

fn fixedScalarWriteTagWithSpan(ins: bc.DecodedOp, span_elem_tags: *const [bc.MAX_REGS]?ValTag) ?ValTag {
    const op_e: Op = @enumFromInt(ins.op);
    if (op_e == .scratch_span_get) {
        return if (ins.a < bc.MAX_REGS) span_elem_tags[ins.a] else null;
    }
    return fixedScalarWriteTag(ins);
}

fn fixedScalarWriteTag(ins: bc.DecodedOp) ?ValTag {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .const_i32, .add_i32, .sub_i32, .mul_i32, .div_i32, .rem_i32, .neg_i32, .shl_i32, .shr_i32, .ushr_i32, .narrow_i32, .get_type_id, .str_len, .str_char_code_at, .ecs_chunk_len, .macro_arith_i32 => .i32,
        .const_u32, .div_u32, .rem_u32, .array_len, .array_push, .str_view_len, .str_view_byte_at, .scratch_span_len, .scratch_write => .u32,
        .map_size, .set_size => if (ins.imm32 == 0) .u32 else null,
        .const_i64, .add_i64, .sub_i64, .mul_i64, .div_i64, .rem_i64, .shl_i64, .shr_i64, .ushr_i64 => .i64,
        .const_u64, .div_u64, .rem_u64, .scratch_mark => .u64,
        .const_f32, .add_f32, .sub_f32, .mul_f32, .div_f32, .rem_f32, .neg_f32, .f32_round, .macro_arith_f32, .vec_field_get => .f32,
        .const_f64, .add_f64, .sub_f64, .mul_f64, .div_f64, .neg_f64 => .f64,
        .const_bool, .bool_not, .strict_eq, .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32, .lt_i64, .le_i64, .gt_i64, .ge_i64, .lt_u64, .le_u64, .gt_u64, .ge_u64, .lt_f32, .le_f32, .gt_f32, .ge_f32, .lt_f64, .le_f64, .gt_f64, .ge_f64, .lt_dyn, .le_dyn, .gt_dyn, .ge_dyn, .instanceof_op, .map_has, .map_delete, .set_has, .set_delete => .bool,
        .int_wrap => switch (ins.imm32) {
            8, 16 => .i32,
            -8, -16, -32 => .u32,
            64 => .i64,
            -64 => .u64,
            else => .i32,
        },
        .f16_round => if (ins.imm32 == 1) .u32 else .f32,
        .math_unary => switch (@as(bc.MathUnaryOp, @enumFromInt(@as(u32, @intCast(ins.imm32))))) {
            .clz32 => .i32,
            .is_nan, .is_finite, .is_integer => .bool,
            else => .f64,
        },
        .math_binary => if (@as(bc.MathBinaryOp, @enumFromInt(@as(u32, @intCast(ins.imm32)))) == .imul) .i32 else .f64,
        .conv_scalar => switch (@as(bc.ConvCode, @enumFromInt(@as(u32, @intCast(ins.imm32))))) {
            .checked_to_i8, .checked_to_i16, .checked_to_i32, .wrap_to_i8, .wrap_to_i16, .wrap_to_i32, .bits_f32_to_i32 => .i32,
            .checked_to_u8, .checked_to_u16, .checked_to_u32, .wrap_to_u8, .wrap_to_u16, .wrap_to_u32, .bits_f32_to_u32 => .u32,
            .checked_to_i64, .wrap_to_i64, .bits_f64_to_i64 => .i64,
            .checked_to_u64, .wrap_to_u64, .bits_f64_to_u64 => .u64,
            .checked_to_f32, .bits_u32_to_f32, .bits_i32_to_f32 => .f32,
            .checked_to_f64, .bits_u64_to_f64, .bits_i64_to_f64 => .f64,
        },
        .macro_arith_f64 => blk: {
            const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk if (sub == .madd_i64 or sub == .add_imm_i64) .i64 else .f64;
        },
        .vec_op => blk: {
            const op_code: u32 = @bitCast(ins.imm32);
            const base_op: u8 = @truncate(op_code & 0xFF);
            const kind: u8 = @truncate((op_code >> 8) & 0xFF);
            if (base_op == vec_math.VEC_OP_VEC2F) break :blk .vec2f;
            if (kind == vec_math.VEC_KIND_VEC2F) {
                break :blk switch (base_op) {
                    vec_math.VEC_OP_ADD,
                    vec_math.VEC_OP_SUB,
                    vec_math.VEC_OP_MUL,
                    vec_math.VEC_OP_SCALE,
                    vec_math.VEC_OP_NORMALIZE,
                    vec_math.VEC_OP_LERP,
                    vec_math.VEC_OP_CLAMP,
                    => .vec2f,
                    vec_math.VEC_OP_DOT,
                    vec_math.VEC_OP_LENGTH,
                    vec_math.VEC_OP_LENGTH_SQ,
                    => .f32,
                    else => null,
                };
            }
            if (kind == vec_math.VEC_KIND_VEC3F or kind == vec_math.VEC_KIND_VEC4F or kind == vec_math.VEC_KIND_QUATF) {
                if (base_op == vec_math.VEC_OP_DOT or base_op == vec_math.VEC_OP_LENGTH or base_op == vec_math.VEC_OP_LENGTH_SQ) {
                    break :blk .f32;
                }
            }
            break :blk null;
        },
        .macro_vec_math => blk: {
            const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            break :blk switch (sub) {
                .vec2_dot_regs, .vec3_dot_regs, .vec2_dist_sq_regs, .vec3_dist_sq_regs, .vec2_val_dot => .f32,
                .vec2_val_madd => .vec2f,
                else => null,
            };
        },
        else => null,
    };
}

fn renameReadOperandsOnUnpinned(ins: *bc.DecodedOp, old_r: u16, new_r: u16) void {
    const op_e: Op = @enumFromInt(ins.op);
    switch (op_e) {
        .nop, .fuel, .br, .gc_safepoint, .unreachable_trap, .const_i32, .const_bool, .const_undef, .const_null, .const_f64, .const_str, .const_i64, .const_u32, .const_u64, .const_f32, .global_get, .new_obj, .catch_take, .map_new, .set_new, .scratch_mark => {},
        .ret, .make_closure => if (ins.a == old_r) { ins.a = new_r; },
        .env_new => if (ins.b == old_r) { ins.b = new_r; },
        .guard_fn_id => if (ins.a != 0xFFFF and ins.a == old_r) { ins.a = new_r; },
        .mov, .neg_i32, .bit_not, .neg_f64, .neg_f32, .neg_dyn, .bool_not, .narrow_i32, .assert_non_null, .clone_obj, .field_get, .array_len, .get_type_id, .str_len, .f32_round, .int_wrap, .env_get, .map_size, .set_size, .array_pop, .math_unary, .conv_scalar, .str_view, .str_to_string, .str_to_case, .str_view_len, .collection_entries, .f16_round, .typeof_op, .instanceof_op, .cond_br, .global_set, .span_release, .throw_exc, .mark_uninit, .mark_init, .check_init, .console_log, .scratch_rewind, .scratch_alloc_span, .scratch_alloc_read_span, .scratch_span_len, .vec_field_get, .byte_view_new, .byte_view_release, .guard_shape, .ecs_chunk_len => {
            if (ins.a == old_r) ins.a = new_r;
        },
        .field_set, .env_set => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.dst == old_r) ins.dst = new_r;
        },
        .array_set, .span_set, .map_set, .ecs_col_set, .scratch_span_set => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            if (ins.dst == old_r) ins.dst = new_r;
        },
        .array_resize => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            if (ins.dst != 0xFFFF and ins.dst == old_r) ins.dst = new_r;
        },
        .macro_branch_loop => {
            if (ins.a == old_r) ins.a = new_r;
            if (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(ins.imm32))) != .br_if_lt_imm_i32) {
                if (ins.b == old_r) ins.b = new_r;
            }
        },
        .macro_arith_i32 => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .madd_i32, .msub_i32, .shl_add_i32, .clamp_i32 => {
                    var c = bc.unpackMacroRegC(ins.imm32);
                    if (c == old_r) {
                        c = new_r;
                        ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), c, bc.unpackMacroRegD(ins.imm32), bc.unpackMacroAux9(ins.imm32));
                    }
                },
                else => {},
            }
        },
        .macro_arith_f32 => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            const sub: bc.MacroArithF32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            var c = bc.unpackMacroRegC(ins.imm32);
            var d = bc.unpackMacroRegD(ins.imm32);
            var changed = false;
            switch (sub) {
                .madd_f32, .msub_f32, .nmadd_f32, .lerp_f32, .clamp_f32, .clamp_lerp_f32 => {
                    if (c == old_r) { c = new_r; changed = true; }
                },
                .step_damp_f32 => {
                    if (c == old_r) { c = new_r; changed = true; }
                    if (d == old_r) { d = new_r; changed = true; }
                },
                .square_add_f32 => {},
            }
            if (changed) ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), c, d, bc.unpackMacroAux9(ins.imm32));
        },
        .macro_arith_f64 => {
            if (ins.a == old_r) ins.a = new_r;
            const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            if (sub != .add_imm_i64 and ins.b == old_r) ins.b = new_r;
            switch (sub) {
                .madd_f64, .msub_f64, .nmadd_f64, .lerp_f64, .clamp_f64, .madd_i64 => {
                    var c = bc.unpackMacroRegC(ins.imm32);
                    if (c == old_r) {
                        c = new_r;
                        ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), c, bc.unpackMacroRegD(ins.imm32), bc.unpackMacroAux9(ins.imm32));
                    }
                },
                else => {},
            }
        },
        .macro_vec_math => {
            const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .vec2_val_dot => {
                    if (ins.a == old_r) ins.a = new_r;
                    if (ins.b == old_r) ins.b = new_r;
                },
                .vec2_val_madd => {
                    if (ins.a == old_r) ins.a = new_r;
                    if (ins.b == old_r) ins.b = new_r;
                    var c = bc.unpackMacroRegC(ins.imm32);
                    if (c == old_r) {
                        c = new_r;
                        ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), c, bc.unpackMacroRegD(ins.imm32), bc.unpackMacroAux9(ins.imm32));
                    }
                },
                .vec2_madd_regs, .vec3_madd_regs => {
                    var c = bc.unpackMacroRegC(ins.imm32);
                    if (c == old_r) {
                        c = new_r;
                        ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), c, bc.unpackMacroRegD(ins.imm32), bc.unpackMacroAux9(ins.imm32));
                    }
                },
                else => {},
            }
        },
        .macro_field_ic => {
            if (ins.a == old_r) ins.a = new_r;
            const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .field_get_i32_add, .field_get_f32_add, .field_get_f64_add, .field_add_i32_store, .field_add_f32_store, .field_get_mul_add_i32 => {
                    if (ins.b == old_r) ins.b = new_r;
                },
                .field_get2_add_i32 => {},
                .field_get2_madd_f32 => {
                    var d = bc.unpackMacroRegD(ins.imm32);
                    if (d == old_r) {
                        d = new_r;
                        ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), bc.unpackMacroRegC(ins.imm32), d, bc.unpackMacroAux9(ins.imm32));
                    }
                },
            }
        },
        .macro_array_span => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            const sub: bc.MacroArraySpan = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            var c = bc.unpackMacroRegC(ins.imm32);
            var d = bc.unpackMacroRegD(ins.imm32);
            var changed = false;
            switch (sub) {
                .arr_get_add_i32, .arr_get_add_f32, .arr_get_add_f64, .arr_add_store_i32 => {
                    if (c == old_r) { c = new_r; changed = true; }
                },
                .arr_get_madd_f32, .arr_get_madd_i32 => {
                    if (c == old_r) { c = new_r; changed = true; }
                    if (d == old_r) { d = new_r; changed = true; }
                },
                .arr_get_const_add_i32, .arr_get_const_add_f32 => {},
            }
            if (changed) ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), c, d, bc.unpackMacroAux9(ins.imm32));
        },
        .span_new, .span_mut_new, .str_slice => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
            if (ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) == old_r) ins.imm32 = @intCast(new_r);
        },
        .new_obj_dyn => {
            if (ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) == old_r) ins.imm32 = @intCast(new_r);
        },
        else => {
            if (ins.a == old_r) ins.a = new_r;
            if (ins.b == old_r) ins.b = new_r;
        },
    }
}

fn ufFind(parent: []u16, x: u16) u16 {
    var cur = x;
    while (parent[cur] != cur) {
        parent[cur] = parent[parent[cur]];
        cur = parent[cur];
    }
    return cur;
}

fn ufUnion(parent: []u16, a: u16, b: u16) void {
    const ra = ufFind(parent, a);
    const rb = ufFind(parent, b);
    if (ra != rb) parent[rb] = ra;
}

fn enqueueNormalSuccs(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    pc: usize,
    visited: []bool,
    work: *std.ArrayList(usize),
) bc.VerifyError!void {
    const n = unfused.len;
    const ins = unfused[pc];
    const op_e: Op = @enumFromInt(ins.op);
    switch (op_e) {
        .br => {
            const tgt: usize = @intCast(ins.imm32);
            if (tgt < n and !visited[tgt]) {
                visited[tgt] = true;
                work.append(allocator, tgt) catch return error.OutOfMemory;
            }
        },
        .cond_br => {
            const tgt: usize = @intCast(ins.imm32);
            if (tgt < n and !visited[tgt]) {
                visited[tgt] = true;
                work.append(allocator, tgt) catch return error.OutOfMemory;
            }
            if (pc + 1 < n and !visited[pc + 1]) {
                visited[pc + 1] = true;
                work.append(allocator, pc + 1) catch return error.OutOfMemory;
            }
        },
        .guard_fn_id, .guard_shape, .macro_branch_loop => {
            const tgt: usize = ins.dst;
            if (tgt < n and !visited[tgt]) {
                visited[tgt] = true;
                work.append(allocator, tgt) catch return error.OutOfMemory;
            }
            if (pc + 1 < n and !visited[pc + 1]) {
                visited[pc + 1] = true;
                work.append(allocator, pc + 1) catch return error.OutOfMemory;
            }
        },
        .ret, .throw_exc, .unreachable_trap => {},
        else => {
            if (pc + 1 < n and !visited[pc + 1]) {
                visited[pc + 1] = true;
                work.append(allocator, pc + 1) catch return error.OutOfMemory;
            }
        },
    }
}

fn isOpUsePinnedForReg(ins: bc.DecodedOp, r: u16) bool {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .array_new, .call_direct, .call_method, .call_hot, .call_vtable, .call_host, .vec_op, .scratch_write => (r >= ins.a and @as(u32, r) < @as(u32, ins.a) + @as(u32, ins.b)),
        .call_indirect => (r >= ins.a and @as(u32, r) < @as(u32, ins.a) + 1 + @as(u32, ins.b)),
        .new_obj_dyn => (ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) == r),
        .span_new, .span_mut_new, .str_slice => (ins.a == r or ins.b == r or (ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) == r)),
        .byte_op,
        .vcol_add_f32,
        .vcol_sub_f32,
        .vcol_mul_f32,
        .vcol_div_f32,
        .vcol_mul_add_f32,
        .vcol_scale_add_f32,
        .vcol_add_i32,
        .vcol_sub_i32,
        .vcol_mul_i32,
        .vcol_div_i32,
        .vcol_add_f64,
        .macro_soa_ecs,
        .macro_field_ic,
        .macro_array_span,
        => (ins.dst == r or ins.a == r or ins.b == r or bc.unpackMacroRegC(ins.imm32) == r or bc.unpackMacroRegD(ins.imm32) == r),
        .macro_vec_math => switch (@as(bc.MacroVecMath, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
            .vec2_dot_regs, .vec2_dist_sq_regs => ((r >= ins.a and @as(u32, r) < @as(u32, ins.a) + 2) or (r >= ins.b and @as(u32, r) < @as(u32, ins.b) + 2)),
            .vec3_dot_regs, .vec3_dist_sq_regs => ((r >= ins.a and @as(u32, r) < @as(u32, ins.a) + 3) or (r >= ins.b and @as(u32, r) < @as(u32, ins.b) + 3)),
            .vec2_madd_regs => ((r >= ins.a and @as(u32, r) < @as(u32, ins.a) + 2) or (r >= ins.b and @as(u32, r) < @as(u32, ins.b) + 2) or bc.unpackMacroRegC(ins.imm32) == r),
            .vec3_madd_regs => ((r >= ins.a and @as(u32, r) < @as(u32, ins.a) + 3) or (r >= ins.b and @as(u32, r) < @as(u32, ins.b) + 3) or bc.unpackMacroRegC(ins.imm32) == r),
            .vec2_val_dot => false,
            .vec2_val_madd => (bc.unpackMacroRegC(ins.imm32) == r),
        },
        .macro_branch_loop => (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(ins.imm32))) == .fuel_inc_lt_br_i32 and ins.a == r),
        .macro_arith_i32 => switch (@as(bc.MacroArithI32, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
            .madd_i32, .msub_i32, .shl_add_i32, .clamp_i32 => (bc.unpackMacroRegC(ins.imm32) == r),
            else => false,
        },
        .macro_arith_f32 => switch (@as(bc.MacroArithF32, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
            .madd_f32, .msub_f32, .nmadd_f32, .lerp_f32, .clamp_f32, .clamp_lerp_f32 => (bc.unpackMacroRegC(ins.imm32) == r),
            .step_damp_f32 => (bc.unpackMacroRegC(ins.imm32) == r or bc.unpackMacroRegD(ins.imm32) == r),
            .square_add_f32 => false,
        },
        .macro_arith_f64 => switch (@as(bc.MacroArithF64, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
            .madd_f64, .msub_f64, .nmadd_f64, .lerp_f64, .clamp_f64, .madd_i64 => (bc.unpackMacroRegC(ins.imm32) == r),
            else => false,
        },
        else => false,
    };
}

fn isOpDefPinnedForReg(ins: bc.DecodedOp, r: u16) bool {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .byte_op,
        .vcol_add_f32,
        .vcol_sub_f32,
        .vcol_mul_f32,
        .vcol_div_f32,
        .vcol_mul_add_f32,
        .vcol_scale_add_f32,
        .vcol_add_i32,
        .vcol_sub_i32,
        .vcol_mul_i32,
        .vcol_div_i32,
        .vcol_add_f64,
        .macro_soa_ecs,
        .macro_field_ic,
        .macro_array_span,
        => (ins.dst == r),
        .macro_vec_math => switch (@as(bc.MacroVecMath, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
            .vec2_madd_regs => (r >= ins.dst and @as(u32, r) < @as(u32, ins.dst) + 2),
            .vec3_madd_regs => (r >= ins.dst and @as(u32, r) < @as(u32, ins.dst) + 3),
            else => false,
        },
        .macro_branch_loop => (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(ins.imm32))) == .fuel_inc_lt_br_i32 and ins.a == r),
        else => false,
    };
}

/// Sound SSA Def-Use Web Splitting & Dead-Initializer Elimination (`r >= param_count`).
///   1. Replaces proven-dead `const_undef` / `const_null` initializers (zero reachable reads on any
///      normal or exception-handler path) with `Op.nop` (preserving exact PC & physical budget!).
///   2. Splits disjoint scalar webs AND vacates unpinned dynamic/call-result webs off registers that
///      also host pinned static-scalar webs (e.g. `const_i32` call arguments), keeping `reg_count <= 255`
///      whenever the input function fits in `Inst8` (`reg_count <= 255`).
/// Soundly compact unused high virtual registers (`>= @max(param_count, 64)`) so functions
/// with sparse compiler SSA temporaries (such as `HavlakLoopFinder#findLoops` with 270 slots,
/// 61 unused) fit cleanly into the 8-byte `Inst8` (`<= 255` registers) fast dispatch stream.
/// Leaves `0 .. @max(param_count, 64) - 1` untouched so `param_count` and 64-bit `ref_reg_mask`
/// remain bit-exact, and marks entire contiguous register spans (`call_*`, `array_new`, `vec_op`,
/// `scratch_write`, `macro_vec_math`) as used so span adjacency is preserved monotonically.
fn compactUnusedHighRegs(unfused: []bc.DecodedOp, param_count: u16, reg_count: *u16) void {
    const rcnt: usize = reg_count.*;
    if (rcnt <= 255 or rcnt > bc.MAX_REGS) return;
    var floor: usize = @max(@as(usize, param_count), 64);

    // Ensure any 8-bit packed RegC/RegD inside `macro_*` imm32 stays below `floor` so imm32 bits remain valid.
    for (unfused) |ins| {
        const op_e: Op = @enumFromInt(ins.op);
        switch (op_e) {
            .macro_arith_i32 => {
                const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                switch (sub) {
                    .madd_i32, .msub_i32, .shl_add_i32, .clamp_i32 => floor = @max(floor, @as(usize, bc.unpackMacroRegC(ins.imm32)) + 1),
                    else => {},
                }
            },
            .macro_arith_f32 => {
                const sub: bc.MacroArithF32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                switch (sub) {
                    .madd_f32, .msub_f32, .nmadd_f32, .lerp_f32, .clamp_f32, .clamp_lerp_f32 => floor = @max(floor, @as(usize, bc.unpackMacroRegC(ins.imm32)) + 1),
                    .step_damp_f32 => {
                        floor = @max(floor, @as(usize, bc.unpackMacroRegC(ins.imm32)) + 1);
                        floor = @max(floor, @as(usize, bc.unpackMacroRegD(ins.imm32)) + 1);
                    },
                    .square_add_f32 => {},
                }
            },
            .macro_arith_f64 => {
                const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                switch (sub) {
                    .madd_f64, .msub_f64, .nmadd_f64, .lerp_f64, .clamp_f64, .madd_i64 => floor = @max(floor, @as(usize, bc.unpackMacroRegC(ins.imm32)) + 1),
                    .square_add_f64, .add_imm_i64 => {},
                }
            },
            .macro_vec_math => {
                const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                switch (sub) {
                    .vec2_madd_regs, .vec3_madd_regs, .vec2_val_madd => floor = @max(floor, @as(usize, bc.unpackMacroRegC(ins.imm32)) + 1),
                    else => {},
                }
            },
            .macro_field_ic => {
                const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub == .field_get2_madd_f32) floor = @max(floor, @as(usize, bc.unpackMacroRegD(ins.imm32)) + 1);
            },
            .macro_array_span => {
                const sub: bc.MacroArraySpan = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                switch (sub) {
                    .arr_get_add_i32, .arr_get_add_f32, .arr_get_add_f64, .arr_add_store_i32 => floor = @max(floor, @as(usize, bc.unpackMacroRegC(ins.imm32)) + 1),
                    .arr_get_madd_f32, .arr_get_madd_i32 => {
                        floor = @max(floor, @as(usize, bc.unpackMacroRegC(ins.imm32)) + 1);
                        floor = @max(floor, @as(usize, bc.unpackMacroRegD(ins.imm32)) + 1);
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
    if (floor >= rcnt) return;

    var used: [bc.MAX_REGS]bool = @splat(false);
    for (0..floor) |r| used[r] = true;

    const markReg = struct {
        inline fn f(u: *[bc.MAX_REGS]bool, r: u16, lim: usize) void {
            if (r != 0xFFFF and r < lim) u[r] = true;
        }
        inline fn span(u: *[bc.MAX_REGS]bool, base: u16, cnt: usize, lim: usize) void {
            if (base == 0xFFFF) return;
            const end = @min(@as(usize, base) + cnt, lim);
            if (base < end) {
                for (@as(usize, base)..end) |k| u[k] = true;
            }
        }
    };

    for (unfused) |ins| {
        const op_e: Op = @enumFromInt(ins.op);
        switch (op_e) {
            .nop, .gc_safepoint, .unreachable_trap, .fuel, .br => {},
            .cond_br, .throw_exc, .span_release, .mark_uninit, .mark_init, .check_init, .console_log, .scratch_rewind, .byte_view_release, .global_set, .guard_shape => {
                markReg.f(&used, ins.a, rcnt);
            },
            .ret => markReg.f(&used, ins.a, rcnt),
            .const_i32, .const_u32, .const_f32, .const_bool, .const_undef, .const_null, .const_f64, .const_i64, .const_u64, .const_str, .catch_take, .map_new, .set_new, .scratch_mark, .new_obj, .global_get => {
                markReg.f(&used, ins.dst, rcnt);
            },
            .new_obj_dyn => {
                markReg.f(&used, ins.dst, rcnt);
                if (ins.imm32 >= 0) markReg.f(&used, @intCast(ins.imm32), rcnt);
            },
            .str_slice, .span_new, .span_mut_new => {
                markReg.f(&used, ins.dst, rcnt);
                markReg.f(&used, ins.a, rcnt);
                markReg.f(&used, ins.b, rcnt);
                if (ins.imm32 >= 0) markReg.f(&used, @intCast(ins.imm32), rcnt);
            },
            .call_direct, .call_hot, .call_host, .call_vtable, .call_method, .array_new, .vec_op => {
                markReg.f(&used, ins.dst, rcnt);
                markReg.span(&used, ins.a, ins.b, rcnt);
            },
            .scratch_write => {
                markReg.f(&used, ins.dst, rcnt);
                markReg.span(&used, ins.a, 3, rcnt);
            },
            .call_indirect => {
                markReg.f(&used, ins.dst, rcnt);
                markReg.span(&used, ins.a, 1 + @as(usize, ins.b), rcnt);
            },
            .make_closure => {
                markReg.f(&used, ins.dst, rcnt);
                markReg.f(&used, ins.a, rcnt);
            },
            .env_new => {
                markReg.f(&used, ins.dst, rcnt);
                markReg.f(&used, ins.b, rcnt);
            },
            .set_add => {
                markReg.f(&used, ins.a, rcnt);
                markReg.f(&used, ins.b, rcnt);
            },
            .guard_fn_id => markReg.f(&used, ins.a, rcnt),
            .macro_branch_loop => {
                markReg.f(&used, ins.a, rcnt);
                const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub != .br_if_lt_imm_i32) markReg.f(&used, ins.b, rcnt);
            },
            .macro_arith_f64 => {
                markReg.f(&used, ins.dst, rcnt);
                markReg.f(&used, ins.a, rcnt);
                const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub != .add_imm_i64) markReg.f(&used, ins.b, rcnt);
            },
            .macro_vec_math => {
                const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                switch (sub) {
                    .vec2_dot_regs, .vec2_dist_sq_regs => { markReg.f(&used, ins.dst, rcnt); markReg.span(&used, ins.a, 2, rcnt); markReg.span(&used, ins.b, 2, rcnt); },
                    .vec3_dot_regs, .vec3_dist_sq_regs => { markReg.f(&used, ins.dst, rcnt); markReg.span(&used, ins.a, 3, rcnt); markReg.span(&used, ins.b, 3, rcnt); },
                    .vec2_madd_regs => { markReg.span(&used, ins.dst, 2, rcnt); markReg.span(&used, ins.a, 2, rcnt); markReg.span(&used, ins.b, 2, rcnt); },
                    .vec3_madd_regs => { markReg.span(&used, ins.dst, 3, rcnt); markReg.span(&used, ins.a, 3, rcnt); markReg.span(&used, ins.b, 3, rcnt); },
                    .vec2_val_dot, .vec2_val_madd => { markReg.f(&used, ins.dst, rcnt); markReg.f(&used, ins.a, rcnt); markReg.f(&used, ins.b, rcnt); },
                }
            },
            .macro_field_ic => {
                markReg.f(&used, ins.dst, rcnt);
                markReg.f(&used, ins.a, rcnt);
                const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub != .field_get2_add_i32 and sub != .field_get2_madd_f32) markReg.f(&used, ins.b, rcnt);
            },
            .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32, .vcol_mul_add_f32, .vcol_scale_add_f32, .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32, .vcol_add_f64 => {
                markReg.f(&used, ins.a, rcnt);
                markReg.f(&used, ins.b, rcnt);
            },
            .env_get, .env_set, .math_unary, .conv_scalar, .mov, .neg_i32, .bit_not, .neg_f64, .neg_f32, .neg_dyn, .bool_not, .narrow_i32, .assert_non_null, .clone_obj, .array_len, .get_type_id, .str_len, .f32_round, .int_wrap, .array_pop, .str_view, .str_to_string, .str_to_case, .str_view_len, .collection_entries, .f16_round, .typeof_op, .instanceof_op, .scratch_span_len, .map_size, .set_size, .scratch_alloc_span, .scratch_alloc_read_span, .vec_field_get, .byte_view_new, .ecs_chunk_len, .field_get, .field_set => {
                markReg.f(&used, ins.dst, rcnt);
                markReg.f(&used, ins.a, rcnt);
            },
            else => {
                markReg.f(&used, ins.dst, rcnt);
                markReg.f(&used, ins.a, rcnt);
                markReg.f(&used, ins.b, rcnt);
            },
        }
    }

    var remap: [bc.MAX_REGS]u16 = @splat(0);
    var next_id: u16 = 0;
    for (0..rcnt) |r| {
        if (used[r]) {
            remap[r] = next_id;
            next_id += 1;
        }
    }
    if (next_id == rcnt) return;

    const mapOpt = struct {
        inline fn f(m: *const [bc.MAX_REGS]u16, r: u16, lim: usize) u16 {
            return if (r != 0xFFFF and r < lim) m[r] else r;
        }
    }.f;

    for (unfused) |*ins| {
        const op_e: Op = @enumFromInt(ins.op);
        switch (op_e) {
            .nop, .gc_safepoint, .unreachable_trap, .fuel, .br => {},
            .cond_br, .throw_exc, .span_release, .mark_uninit, .mark_init, .check_init, .console_log, .scratch_rewind, .byte_view_release, .global_set, .guard_shape => {
                ins.a = mapOpt(&remap, ins.a, rcnt);
            },
            .ret => ins.a = mapOpt(&remap, ins.a, rcnt),
            .const_i32, .const_u32, .const_f32, .const_bool, .const_undef, .const_null, .const_f64, .const_i64, .const_u64, .const_str, .catch_take, .map_new, .set_new, .scratch_mark, .new_obj, .global_get => {
                ins.dst = mapOpt(&remap, ins.dst, rcnt);
            },
            .new_obj_dyn => {
                ins.dst = mapOpt(&remap, ins.dst, rcnt);
                if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) < rcnt) ins.imm32 = @intCast(remap[@intCast(ins.imm32)]);
            },
            .str_slice, .span_new, .span_mut_new => {
                ins.dst = mapOpt(&remap, ins.dst, rcnt);
                ins.a = mapOpt(&remap, ins.a, rcnt);
                ins.b = mapOpt(&remap, ins.b, rcnt);
                if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) < rcnt) ins.imm32 = @intCast(remap[@intCast(ins.imm32)]);
            },
            .call_direct, .call_hot, .call_host, .call_vtable, .call_method, .array_new => {
                ins.dst = mapOpt(&remap, ins.dst, rcnt);
                ins.a = if (ins.b == 0) 0 else mapOpt(&remap, ins.a, rcnt);
            },
            .vec_op, .scratch_write, .call_indirect, .make_closure => {
                ins.dst = mapOpt(&remap, ins.dst, rcnt);
                ins.a = mapOpt(&remap, ins.a, rcnt);
            },
            .env_new => {
                ins.dst = mapOpt(&remap, ins.dst, rcnt);
                ins.b = mapOpt(&remap, ins.b, rcnt);
            },
            .set_add => {
                ins.a = mapOpt(&remap, ins.a, rcnt);
                ins.b = mapOpt(&remap, ins.b, rcnt);
            },
            .guard_fn_id => ins.a = mapOpt(&remap, ins.a, rcnt),
            .macro_branch_loop => {
                ins.a = mapOpt(&remap, ins.a, rcnt);
                const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub != .br_if_lt_imm_i32) ins.b = mapOpt(&remap, ins.b, rcnt);
            },
            .macro_arith_f64 => {
                ins.dst = mapOpt(&remap, ins.dst, rcnt);
                ins.a = mapOpt(&remap, ins.a, rcnt);
                const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub != .add_imm_i64) ins.b = mapOpt(&remap, ins.b, rcnt);
            },
            .macro_field_ic => {
                ins.dst = mapOpt(&remap, ins.dst, rcnt);
                ins.a = mapOpt(&remap, ins.a, rcnt);
                const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub != .field_get2_add_i32 and sub != .field_get2_madd_f32) ins.b = mapOpt(&remap, ins.b, rcnt);
            },
            .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32, .vcol_mul_add_f32, .vcol_scale_add_f32, .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32, .vcol_add_f64 => {
                ins.a = mapOpt(&remap, ins.a, rcnt);
                ins.b = mapOpt(&remap, ins.b, rcnt);
            },
            .env_get, .env_set, .math_unary, .conv_scalar, .mov, .neg_i32, .bit_not, .neg_f64, .neg_f32, .neg_dyn, .bool_not, .narrow_i32, .assert_non_null, .clone_obj, .array_len, .get_type_id, .str_len, .f32_round, .int_wrap, .array_pop, .str_view, .str_to_string, .str_to_case, .str_view_len, .collection_entries, .f16_round, .typeof_op, .instanceof_op, .scratch_span_len, .map_size, .set_size, .scratch_alloc_span, .scratch_alloc_read_span, .vec_field_get, .byte_view_new, .ecs_chunk_len, .field_get, .field_set => {
                ins.dst = mapOpt(&remap, ins.dst, rcnt);
                ins.a = mapOpt(&remap, ins.a, rcnt);
            },
            else => {
                ins.dst = mapOpt(&remap, ins.dst, rcnt);
                ins.a = mapOpt(&remap, ins.a, rcnt);
                ins.b = mapOpt(&remap, ins.b, rcnt);
            },
        }
    }
    reg_count.* = next_id;
}

pub fn splitPolymorphicScalarWebs(
    allocator: std.mem.Allocator,
    unfused: []bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    param_count: u16,
    reg_count: *u16,
    ref_reg_mask: u64,
) bc.VerifyError!void {
    const n = unfused.len;
    if (n == 0 or n > bc.MAX_OPS_PER_FN or reg_count.* >= bc.MAX_REGS or param_count >= reg_count.*) return;
    if (reg_count.* > 255) compactUnusedHighRegs(unfused, param_count, reg_count);
    const split_reg_cap: u16 = if (reg_count.* <= 255) 255 else bc.MAX_REGS;

    // Step 0: Eliminate proven-dead `const_undef` / `const_null` stores on non-param registers
    // so dead variable declaration initializers never pollute single-type scalar registers.
    for (unfused, 0..) |*ins, pc| {
        if ((ins.op == @intFromEnum(Op.const_undef) or ins.op == @intFromEnum(Op.const_null)) and
            ins.dst >= param_count and ins.dst < reg_count.*)
        {
            if (try predecode.isRegDeadAfter(allocator, unfused, handlers, pc + 1, ins.dst)) {
                ins.* = .{ .op = @intFromEnum(Op.nop), .dst = 0, .a = 0, .b = 0, .imm32 = 0, .aux = ins.aux };
            }
        }
    }

    const visited = allocator.alloc(bool, n) catch return error.OutOfMemory;
    defer allocator.free(visited);
    const pc_to_use = allocator.alloc(u16, n) catch return error.OutOfMemory;
    defer allocator.free(pc_to_use);

    var work: std.ArrayList(usize) = .empty;
    defer work.deinit(allocator);
    var def_pcs: std.ArrayList(u32) = .empty;
    defer def_pcs.deinit(allocator);
    var use_pcs: std.ArrayList(u32) = .empty;
    defer use_pcs.deinit(allocator);
    var parent: std.ArrayList(u16) = .empty;
    defer parent.deinit(allocator);
    var use_first_def: std.ArrayList(u16) = .empty;
    defer use_first_def.deinit(allocator);

    var round: usize = 0;
    while (round < 3) : (round += 1) {
        const cur_regs: usize = reg_count.*;
        if (cur_regs >= split_reg_cap or param_count >= cur_regs) break;

        const ref_info = predecode.analyzeMayHoldRef(unfused, ref_reg_mask);
        const span_elem_tags = inferScratchSpanElemTags(unfused, param_count);
        const prelim = try analyzeStaticRegTypesWithParams(allocator, unfused, handlers, &ref_info.mask, param_count);
        defer if (prelim.entry_tags.len > 0) allocator.free(prelim.entry_tags);

        const inferDefScalarTag = struct {
            fn call(
                ins: bc.DecodedOp,
                self_r: u16,
                sp_tags: *const [bc.MAX_REGS]?ValTag,
                pr: *const StaticRegTypeInfo,
            ) ?ValTag {
                if (fixedScalarWriteTagWithSpan(ins, sp_tags)) |t| return t;
                const op_e: Op = @enumFromInt(ins.op);
                if (op_e == .mov and ins.a != self_r and ins.a < pr.entry_tags.len and pr.is_static_scalar.isSet(ins.a)) {
                    return pr.entry_tags[ins.a];
                }
                if ((op_e == .bit_and or op_e == .bit_or or op_e == .bit_xor) and
                    ins.a < pr.entry_tags.len and ins.b < pr.entry_tags.len and
                    pr.is_static_scalar.isSet(ins.a) and pr.is_static_scalar.isSet(ins.b) and
                    pr.entry_tags[ins.a] == pr.entry_tags[ins.b])
                {
                    return switch (pr.entry_tags[ins.a]) {
                        .i32, .u32, .i64, .u64 => pr.entry_tags[ins.a],
                        else => null,
                    };
                }
                return null;
            }
        }.call;

        var def_counts: [bc.MAX_REGS]u16 = @splat(0);
        var has_static_def: [bc.MAX_REGS]bool = @splat(false);

        for (unfused) |ins| {
            const op_e: Op = @enumFromInt(ins.op);
            switch (op_e) {
                .nop, .fuel, .br, .cond_br, .ret, .global_set, .field_set, .array_set, .span_release, .throw_exc, .gc_safepoint, .array_resize, .mark_uninit, .mark_init, .check_init, .unreachable_trap, .env_set, .map_set, .set_add, .span_set, .ecs_col_set, .console_log, .scratch_rewind, .scratch_span_set, .byte_view_release, .guard_fn_id, .guard_shape, .macro_branch_loop, .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32, .vcol_mul_add_f32, .vcol_scale_add_f32, .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32, .vcol_add_f64 => continue,
                else => {},
            }
            if (ins.dst >= cur_regs) continue;
            def_counts[ins.dst] +|= 1;
            if (op_e == .mov and ins.a == ins.dst) continue;
            if (inferDefScalarTag(ins, ins.dst, &span_elem_tags, &prelim) != null) {
                has_static_def[ins.dst] = true;
            }
        }

        var split_any_in_round = false;
        for (param_count..cur_regs) |r_idx| {
            if (reg_count.* >= split_reg_cap) break;
            const r: u16 = @intCast(r_idx);
            const in_ref_mask = ref_info.mask.isSet(r);
            if (!has_static_def[r]) continue;
            if (r < prelim.entry_tags.len and prelim.is_static_scalar.isSet(r)) continue;
            if (def_counts[r] < 2 and !in_ref_mask) continue;

            def_pcs.clearRetainingCapacity();
            use_pcs.clearRetainingCapacity();
            @memset(pc_to_use, 0xFFFF);

            for (unfused, 0..) |ins, pc| {
                if (predecode.opReadsReg(ins, r)) {
                    pc_to_use[pc] = @intCast(use_pcs.items.len);
                    use_pcs.append(allocator, @intCast(pc)) catch return error.OutOfMemory;
                }
                if (predecode.opKillsRegOnNormalFlow(ins, r)) {
                    def_pcs.append(allocator, @intCast(pc)) catch return error.OutOfMemory;
                }
            }
            const d_len = def_pcs.items.len;
            if (d_len == 0 or (d_len < 2 and !in_ref_mask)) continue;

            const entry_def: u16 = @intCast(d_len);
            parent.clearRetainingCapacity();
            for (0..d_len + 1) |i| parent.append(allocator, @intCast(i)) catch return error.OutOfMemory;

            use_first_def.clearRetainingCapacity();
            use_first_def.appendNTimes(allocator, 0xFFFF, use_pcs.items.len) catch return error.OutOfMemory;

            // 1. Reachability from function entry (uninitialized live-in path)
            @memset(visited, false);
            work.clearRetainingCapacity();
            visited[0] = true;
            work.append(allocator, 0) catch return error.OutOfMemory;
            while (work.pop()) |p| {
                const u_idx = pc_to_use[p];
                if (u_idx != 0xFFFF) {
                    use_first_def.items[u_idx] = entry_def;
                }
                const p_ins = unfused[p];
                const p_op: Op = @enumFromInt(p_ins.op);
                if (predecode.opCanThrow(p_op)) {
                    if (predecode.findHandlerForPc(handlers, p)) |hpc| {
                        if (hpc < n and !visited[hpc]) {
                            visited[hpc] = true;
                            work.append(allocator, hpc) catch return error.OutOfMemory;
                        }
                    }
                }
                if (predecode.opKillsRegOnNormalFlow(p_ins, r)) continue;
                try enqueueNormalSuccs(allocator, unfused, p, visited, &work);
            }

            // 2. Reachability from each definition `di`
            for (def_pcs.items, 0..) |d_pc_u32, di_usize| {
                const di: u16 = @intCast(di_usize);
                const d_pc: usize = d_pc_u32;
                @memset(visited, false);
                work.clearRetainingCapacity();
                try enqueueNormalSuccs(allocator, unfused, d_pc, visited, &work);

                while (work.pop()) |p| {
                    const u_idx = pc_to_use[p];
                    if (u_idx != 0xFFFF) {
                        const prev_d = use_first_def.items[u_idx];
                        if (prev_d == 0xFFFF) {
                            use_first_def.items[u_idx] = di;
                        } else {
                            ufUnion(parent.items, di, prev_d);
                        }
                    }
                    const p_ins = unfused[p];
                    const p_op: Op = @enumFromInt(p_ins.op);
                    if (predecode.opCanThrow(p_op)) {
                        if (predecode.findHandlerForPc(handlers, p)) |hpc| {
                            if (hpc < n and !visited[hpc]) {
                                visited[hpc] = true;
                                work.append(allocator, hpc) catch return error.OutOfMemory;
                            }
                        }
                    }
                    if (predecode.opKillsRegOnNormalFlow(p_ins, r)) continue;
                    try enqueueNormalSuccs(allocator, unfused, p, visited, &work);
                }
            }

            // 3. Evaluate web static-scalar uniformity & per-web pinning per Union-Find root
            const entry_root = ufFind(parent.items, entry_def);
            var comp_state = allocator.alloc(RegState, d_len + 1) catch return error.OutOfMemory;
            defer allocator.free(comp_state);
            for (comp_state) |*cs| cs.* = .unassigned;
            comp_state[entry_root] = .dynamic;

            var comp_pinned = allocator.alloc(bool, d_len + 1) catch return error.OutOfMemory;
            defer allocator.free(comp_pinned);
            @memset(comp_pinned, false);
            comp_pinned[entry_root] = true;

            for (def_pcs.items, 0..) |d_pc, di| {
                const root = ufFind(parent.items, @intCast(di));
                const ins = unfused[d_pc];
                if (isOpDefPinnedForReg(ins, r)) comp_pinned[root] = true;
                if (ins.op == @intFromEnum(Op.mov) and ins.a == r) continue;
                if (inferDefScalarTag(ins, r, &span_elem_tags, &prelim)) |t| {
                    comp_state[root] = comp_state[root].join(.{ .static_scalar = t });
                } else {
                    comp_state[root] = .dynamic;
                }
            }
            var entry_has_use = false;
            for (use_pcs.items, 0..) |u_pc, ui| {
                const fd = use_first_def.items[ui];
                if (fd == 0xFFFF) {
                    entry_has_use = true;
                    continue;
                }
                const root = ufFind(parent.items, fd);
                if (root == entry_root) entry_has_use = true;
                if (isOpUsePinnedForReg(unfused[u_pc], r)) comp_pinned[root] = true;
            }

            // Check if `r` hosts a unique pinned `.static_scalar` web while all other webs on `r`
            // are unpinned (e.g. a `const_i32` call argument sharing `r` with an unpinned `call_direct` `dst`).
            const in_header_ref_mask = (r < 64) and ((ref_reg_mask & (@as(u64, 1) << @intCast(r))) != 0);
            var unique_pinned_static_root: u16 = 0xFFFF;
            var pinned_non_entry_roots: usize = 0;
            var unpinned_other_roots: usize = 0;
            if (!in_header_ref_mask and !entry_has_use) {
                var seen_root = allocator.alloc(bool, d_len + 1) catch return error.OutOfMemory;
                defer allocator.free(seen_root);
                @memset(seen_root, false);
                for (0..d_len) |di| {
                    const root = ufFind(parent.items, @intCast(di));
                    if (root == entry_root or seen_root[root]) continue;
                    seen_root[root] = true;
                    if (comp_pinned[root]) {
                        pinned_non_entry_roots += 1;
                        if (comp_state[root] == .static_scalar and isStaticScalarTag(comp_state[root].static_scalar)) {
                            unique_pinned_static_root = root;
                        }
                    } else {
                        unpinned_other_roots += 1;
                    }
                }
            }

            var comp_new_reg = allocator.alloc(u16, d_len + 1) catch return error.OutOfMemory;
            defer allocator.free(comp_new_reg);
            @memset(comp_new_reg, 0xFFFF);

            var did_pinned_split = false;
            if (pinned_non_entry_roots >= 1 and unpinned_other_roots > 0 and
                @as(usize, reg_count.*) + unpinned_other_roots <= split_reg_cap)
            {
                var split_worthy = (pinned_non_entry_roots == 1 and unique_pinned_static_root != 0xFFFF);
                if (!split_worthy) {
                    for (0..d_len) |di| {
                        const root = ufFind(parent.items, @intCast(di));
                        if (root == entry_root or comp_pinned[root]) continue;
                        if (comp_state[root] == .static_scalar and isStaticScalarTag(comp_state[root].static_scalar)) {
                            split_worthy = true;
                            break;
                        }
                    }
                }
                if (split_worthy) {
                    // Keep all pinned webs on `r` and evacuate every unpinned web to a fresh register!
                    for (0..d_len) |di| {
                        const root = ufFind(parent.items, @intCast(di));
                        if (root == entry_root or comp_new_reg[root] != 0xFFFF) continue;
                        if (comp_pinned[root]) {
                            comp_new_reg[root] = r;
                        } else {
                            const fresh = reg_count.*;
                            reg_count.* += 1;
                            comp_new_reg[root] = fresh;
                            split_any_in_round = true;
                        }
                    }
                    did_pinned_split = true;
                }
            }
            if (!did_pinned_split) {
                // Unobservable `const_undef rX` typed-zero specialization on single-scalar-tag webs (`rX >= param_count`).
                for (0..d_len) |di| {
                    const d_pc_u = def_pcs.items[di];
                    const d_ins = unfused[d_pc_u];
                    if (d_ins.op != @intFromEnum(Op.const_undef) or d_ins.dst != r) continue;
                    const u_root = ufFind(parent.items, @intCast(di));
                    if (u_root == entry_root) continue;
                    var inferred_tag: ?ValTag = null;
                    var all_other_same_scalar = true;
                    var other_cnt: usize = 0;
                    for (def_pcs.items, 0..) |od_pc, odi| {
                        if (ufFind(parent.items, @intCast(odi)) != u_root) continue;
                        const oins = unfused[od_pc];
                        if (oins.op == @intFromEnum(Op.const_undef) and oins.dst == r) continue;
                        if (oins.op == @intFromEnum(Op.mov) and oins.a == r) continue;
                        if (inferDefScalarTag(oins, r, &span_elem_tags, &prelim)) |st| {
                            if (st != .i32 and st != .u32 and st != .bool and st != .f32) {
                                all_other_same_scalar = false;
                                break;
                            }
                            if (inferred_tag) |prev_t| {
                                if (prev_t != st) {
                                    all_other_same_scalar = false;
                                    break;
                                }
                            } else {
                                inferred_tag = st;
                            }
                            other_cnt += 1;
                        } else {
                            all_other_same_scalar = false;
                            break;
                        }
                    }
                    if (!all_other_same_scalar or other_cnt == 0 or inferred_tag == null) continue;
                    const t_zero = inferred_tag.?;
                    var undef_observable = false;
                    @memset(visited, false);
                    work.clearRetainingCapacity();
                    try enqueueNormalSuccs(allocator, unfused, d_pc_u, visited, &work);
                    while (work.pop()) |p| {
                        const p_ins = unfused[p];
                        if (predecode.opReadsReg(p_ins, r)) {
                            const pop: Op = @enumFromInt(p_ins.op);
                            const safe_zero_read = switch (pop) {
                                .add_i32, .sub_i32, .mul_i32, .div_i32, .rem_i32, .div_u32, .rem_u32, .neg_i32,
                                .shl_i32, .shr_i32, .ushr_i32,
                                .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32,
                                .add_f32, .sub_f32, .mul_f32, .div_f32, .neg_f32, .lt_f32, .le_f32, .gt_f32, .ge_f32,
                                .cond_br, .bool_not, .int_wrap,
                                => true,
                                .bit_and, .bit_or, .bit_xor, .bit_not => t_zero == .i32,
                                else => false,
                            };
                            if (!safe_zero_read) {
                                undef_observable = true;
                                break;
                            }
                        }
                        if (predecode.opCanThrow(@enumFromInt(p_ins.op))) {
                            if (predecode.findHandlerForPc(handlers, p)) |hpc| {
                                if (hpc < n and !visited[hpc]) {
                                    undef_observable = true;
                                    break;
                                }
                            }
                        }
                        if (predecode.opKillsRegOnNormalFlow(p_ins, r)) continue;
                        try enqueueNormalSuccs(allocator, unfused, p, visited, &work);
                    }
                    if (!undef_observable) {
                        unfused[d_pc_u].op = switch (t_zero) {
                            .i32 => @intFromEnum(Op.const_i32),
                            .u32 => @intFromEnum(Op.const_u32),
                            .bool => @intFromEnum(Op.const_bool),
                            .f32 => @intFromEnum(Op.const_f32),
                            else => unreachable,
                        };
                        unfused[d_pc_u].imm32 = 0;
                        split_any_in_round = true;
                    }
                }

                var must_vacate_r = in_ref_mask or entry_has_use;
                if (!must_vacate_r) {
                    for (0..d_len) |di| {
                        const root = ufFind(parent.items, @intCast(di));
                        if (comp_state[root] == .dynamic or comp_pinned[root]) {
                            must_vacate_r = true;
                            break;
                        }
                    }
                }

                var kept_static_root: u16 = 0xFFFF;
                for (0..d_len) |di| {
                    const root = ufFind(parent.items, @intCast(di));
                    if (root == entry_root or comp_new_reg[root] != 0xFFFF) continue;
                    if (!comp_pinned[root] and comp_state[root] == .static_scalar and isStaticScalarTag(comp_state[root].static_scalar)) {
                        if (!must_vacate_r and kept_static_root == 0xFFFF) {
                            kept_static_root = root;
                            comp_new_reg[root] = r;
                        } else if (reg_count.* < split_reg_cap) {
                            const fresh = reg_count.*;
                            reg_count.* += 1;
                            comp_new_reg[root] = fresh;
                            split_any_in_round = true;
                        } else {
                            comp_new_reg[root] = r;
                        }
                    } else {
                        comp_new_reg[root] = r;
                    }
                }
            }

            // 4. Rename read operands first, then write operands on relocated webs
            for (use_pcs.items, 0..) |u_pc, ui| {
                const fd = use_first_def.items[ui];
                if (fd == 0xFFFF) continue;
                const root = ufFind(parent.items, fd);
                const target_r = comp_new_reg[root];
                if (target_r != 0xFFFF and target_r != r) {
                    renameReadOperandsOnUnpinned(&unfused[u_pc], r, target_r);
                }
            }
            for (def_pcs.items, 0..) |d_pc, di| {
                const root = ufFind(parent.items, @intCast(di));
                const target_r = comp_new_reg[root];
                if (target_r != 0xFFFF and target_r != r) {
                    unfused[d_pc].dst = target_r;
                }
            }
        }
        // Relocate contiguous single-call-site argument spans `[arg_base .. arg_base + argc)` when
        // pinned call sites collide on overlapping windows and `reg_count + argc <= split_reg_cap`.
        if (!split_any_in_round and reg_count.* < split_reg_cap) {
            const cur_r2: usize = reg_count.*;
            var call_pc: usize = 0;
            while (call_pc < n and reg_count.* < split_reg_cap) : (call_pc += 1) {
                const c_ins = unfused[call_pc];
                const cop: Op = @enumFromInt(c_ins.op);
                if (cop != .call_direct and cop != .call_method and cop != .call_hot and cop != .call_vtable and cop != .call_host) continue;
                const ab: usize = c_ins.a;
                const ac: usize = c_ins.b;
                if (ac == 0 or ac > 16 or ab < param_count or ab + ac > cur_r2) continue;
                if (@as(usize, reg_count.*) + ac > split_reg_cap) continue;
                var has_conflict = false;
                for (ab..ab + ac) |ar| {
                    if (ar < prelim.entry_tags.len and !prelim.is_static_scalar.isSet(ar)) {
                        has_conflict = true;
                        break;
                    }
                }
                if (!has_conflict) continue;

                // Collect unique immediate reaching defs strictly feeding this single call site (no other reads or kills in between).
                var def_for_slot: [16]usize = @splat(std.math.maxInt(usize));
                var can_reloc = true;
                for (0..ac) |k| {
                    const slot_r: u16 = @intCast(ab + k);
                    if (ref_info.mask.isSet(slot_r)) {
                        // Allow relocating only non-pinned non-ref-mask scalar-conflict slots cleanly.
                    }
                    var scan = call_pc;
                    var found_def = false;
                    var steps: usize = 0;
                    while (scan > 0 and steps < 24) : (steps += 1) {
                        scan -= 1;
                        const s_ins = unfused[scan];
                        const s_op: Op = @enumFromInt(s_ins.op);
                        if (s_op == .br or s_op == .cond_br or s_op == .ret or s_op == .throw_exc or
                            s_op == .call_direct or s_op == .call_method or s_op == .call_hot or s_op == .call_vtable or
                            s_op == .call_host or s_op == .call_indirect or s_op == .guard_fn_id or s_op == .guard_shape or
                            s_op == .macro_branch_loop or s_op == .host_call or s_op == .unreachable_trap) break;
                        if (predecode.opCanThrow(s_op) and predecode.findHandlerForPc(handlers, scan) != null) break;
                        if (predecode.opReadsReg(s_ins, slot_r)) {
                            can_reloc = false;
                            break;
                        }
                        if (predecode.opKillsRegOnNormalFlow(s_ins, slot_r)) {
                            if (isOpDefPinnedForReg(s_ins, slot_r)) {
                                can_reloc = false;
                            } else {
                                // Confirm `slot_r` is dead immediately after `call_pc` AND on any exception handler
                                // reachable if `call_pc` throws (note `c_ins.dst` is not written when `call_pc` throws).
                                var dead_after = try predecode.isRegDeadAfter(allocator, unfused, handlers, call_pc + 1, slot_r);
                                if (dead_after) {
                                    if (predecode.findHandlerForPc(handlers, call_pc)) |hpc| {
                                        dead_after = try predecode.isRegDeadAfter(allocator, unfused, handlers, hpc, slot_r);
                                    }
                                }
                                // Ensure `scan` is not jumped over by any branch/guard/macro_branch_loop/handler target in `(scan .. call_pc]`.
                                var any_tgt = false;
                                if (dead_after) {
                                    for (unfused) |tj| {
                                        const top: Op = @enumFromInt(tj.op);
                                        if ((top == .br or top == .cond_br) and tj.imm32 > @as(i32, @intCast(scan)) and tj.imm32 <= @as(i32, @intCast(call_pc))) {
                                            any_tgt = true;
                                            break;
                                        }
                                        if ((top == .guard_fn_id or top == .guard_shape or top == .macro_branch_loop) and tj.dst > scan and tj.dst <= call_pc) {
                                            any_tgt = true;
                                            break;
                                        }
                                    }
                                    for (handlers) |h| {
                                        if (h.handler_pc > scan and h.handler_pc <= call_pc) {
                                            any_tgt = true;
                                            break;
                                        }
                                    }
                                }
                                if (dead_after and !any_tgt and s_ins.dst == slot_r) {
                                    def_for_slot[k] = scan;
                                    found_def = true;
                                } else {
                                    can_reloc = false;
                                }
                            }
                            break;
                        }
                    }
                    if (!can_reloc or !found_def) {
                        can_reloc = false;
                        break;
                    }
                }
                if (!can_reloc) continue;
                const fresh_base = reg_count.*;
                reg_count.* += @intCast(ac);
                for (0..ac) |k| {
                    unfused[def_for_slot[k]].dst = fresh_base + @as(u16, @intCast(k));
                }
                unfused[call_pc].a = fresh_base;
                split_any_in_round = true;
                break;
            }
        }
        if (!split_any_in_round) break;
    }
}

inline fn trackMaxReg(max_reg: *usize, r: u16) void {
    if (r < bc.MAX_REGS and @as(usize, r) + 1 > max_reg.*) max_reg.* = @as(usize, r) + 1;
}

fn recordOpWriteStates(
    ins: bc.DecodedOp,
    span_elem_tags: *const [bc.MAX_REGS]?ValTag,
    states: *[bc.MAX_REGS]RegState,
    max_reg: *usize,
) void {
    const op_e: Op = @enumFromInt(ins.op);
    switch (op_e) {
        .nop, .gc_safepoint, .unreachable_trap, .fuel, .br => {},
        .guard_fn_id, .guard_shape, .cond_br, .ret, .throw_exc, .span_release, .mark_uninit, .mark_init, .check_init, .console_log, .scratch_rewind, .byte_view_release, .global_set => {
            if (ins.a != 0xFFFF) trackMaxReg(max_reg, ins.a);
        },
        .macro_branch_loop => {
            if (ins.a != 0xFFFF) trackMaxReg(max_reg, ins.a);
            if (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(ins.imm32))) != .br_if_lt_imm_i32 and ins.b != 0xFFFF) {
                trackMaxReg(max_reg, ins.b);
            }
        },
        .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32, .vcol_mul_add_f32, .vcol_scale_add_f32, .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32, .vcol_add_f64 => {
            if (ins.a != 0xFFFF) trackMaxReg(max_reg, ins.a);
            if (ins.b != 0xFFFF) trackMaxReg(max_reg, ins.b);
        },
        .const_i32, .const_u32, .const_f32, .const_bool, .const_undef, .const_null, .const_f64, .const_i64, .const_u64, .const_str, .catch_take, .map_new, .set_new, .scratch_mark, .new_obj, .global_get => {
            if (ins.dst != 0xFFFF) trackMaxReg(max_reg, ins.dst);
        },
        .new_obj_dyn => {
            if (ins.dst != 0xFFFF) trackMaxReg(max_reg, ins.dst);
            if (ins.imm32 >= 0) trackMaxReg(max_reg, @intCast(ins.imm32));
        },
        .str_slice, .span_new, .span_mut_new => {
            if (ins.dst != 0xFFFF) trackMaxReg(max_reg, ins.dst);
            if (ins.a != 0xFFFF) trackMaxReg(max_reg, ins.a);
            if (ins.b != 0xFFFF) trackMaxReg(max_reg, ins.b);
            if (ins.imm32 >= 0) trackMaxReg(max_reg, @intCast(ins.imm32));
        },
        .call_direct, .call_hot, .call_host, .call_vtable, .call_method, .array_new, .vec_op => {
            if (ins.dst != 0xFFFF) trackMaxReg(max_reg, ins.dst);
            if (ins.a != 0xFFFF) trackMaxReg(max_reg, if (ins.b > 0) ins.a + ins.b - 1 else ins.a);
        },
        .call_indirect => {
            if (ins.dst != 0xFFFF) trackMaxReg(max_reg, ins.dst);
            if (ins.a != 0xFFFF) trackMaxReg(max_reg, ins.a + ins.b);
        },
        .scratch_write => {
            if (ins.dst != 0xFFFF) trackMaxReg(max_reg, ins.dst);
            if (ins.a != 0xFFFF) trackMaxReg(max_reg, ins.a + 2);
        },
        .env_new => {
            if (ins.dst != 0xFFFF) trackMaxReg(max_reg, ins.dst);
            if (ins.b != 0xFFFF) trackMaxReg(max_reg, ins.b);
        },
        .field_get, .field_set, .env_get, .env_set, .math_unary, .conv_scalar, .mov, .neg_i32, .bit_not, .neg_f64, .neg_f32, .neg_dyn, .bool_not, .narrow_i32, .assert_non_null, .clone_obj, .array_len, .get_type_id, .str_len, .f32_round, .int_wrap, .array_pop, .str_view, .str_to_string, .str_to_case, .str_view_len, .collection_entries, .f16_round, .typeof_op, .instanceof_op, .scratch_span_len, .map_size, .set_size, .scratch_alloc_span, .scratch_alloc_read_span, .vec_field_get, .byte_view_new, .ecs_chunk_len, .make_closure => {
            if (ins.dst != 0xFFFF) trackMaxReg(max_reg, ins.dst);
            if (ins.a != 0xFFFF) trackMaxReg(max_reg, ins.a);
        },
        else => {
            if (ins.dst != 0xFFFF) trackMaxReg(max_reg, ins.dst);
            if (ins.a != 0xFFFF) trackMaxReg(max_reg, ins.a);
            if (ins.b != 0xFFFF) trackMaxReg(max_reg, ins.b);
        },
    }

    switch (op_e) {
        .nop, .fuel, .br, .cond_br, .ret, .global_set, .field_set, .array_set, .span_set, .span_release, .throw_exc, .gc_safepoint, .array_resize, .mark_uninit, .mark_init, .check_init, .unreachable_trap, .env_set, .map_set, .set_add, .ecs_col_set, .console_log, .scratch_rewind, .scratch_span_set, .byte_view_release, .guard_fn_id, .guard_shape, .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32, .vcol_mul_add_f32, .vcol_scale_add_f32, .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32, .vcol_add_f64, .mov, .bit_and, .bit_or, .bit_xor, .bit_not => return,
        .macro_branch_loop => {
            if (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(ins.imm32))) == .fuel_inc_lt_br_i32 and ins.a < bc.MAX_REGS) {
                states[ins.a] = states[ins.a].join(.{ .static_scalar = .i32 });
            }
            return;
        },
        .macro_vec_math => {
            const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .vec2_madd_regs => if (ins.dst + 1 < bc.MAX_REGS) {
                    states[ins.dst] = states[ins.dst].join(.{ .static_scalar = .f32 });
                    states[ins.dst + 1] = states[ins.dst + 1].join(.{ .static_scalar = .f32 });
                    trackMaxReg(max_reg, ins.dst + 1);
                },
                .vec3_madd_regs => if (ins.dst + 2 < bc.MAX_REGS) {
                    states[ins.dst] = states[ins.dst].join(.{ .static_scalar = .f32 });
                    states[ins.dst + 1] = states[ins.dst + 1].join(.{ .static_scalar = .f32 });
                    states[ins.dst + 2] = states[ins.dst + 2].join(.{ .static_scalar = .f32 });
                    trackMaxReg(max_reg, ins.dst + 2);
                },
                .vec2_val_madd => if (ins.dst < bc.MAX_REGS) {
                    states[ins.dst] = .dynamic;
                },
                else => if (ins.dst < bc.MAX_REGS) {
                    states[ins.dst] = states[ins.dst].join(.{ .static_scalar = .f32 });
                },
            }
            return;
        },
        .macro_field_ic => {
            if (ins.dst == 0xFFFF or ins.dst >= bc.MAX_REGS) return;
            const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            const t: ValTag = switch (sub) {
                .field_get_f32_add, .field_add_f32_store, .field_get2_madd_f32 => .f32,
                .field_get_f64_add => .f64,
                else => .i32,
            };
            states[ins.dst] = states[ins.dst].join(.{ .static_scalar = t });
            return;
        },
        .macro_array_span => {
            if (ins.dst == 0xFFFF or ins.dst >= bc.MAX_REGS) return;
            const sub: bc.MacroArraySpan = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            const t: ValTag = switch (sub) {
                .arr_get_add_f32, .arr_get_madd_f32, .arr_get_const_add_f32 => .f32,
                .arr_get_add_f64 => .f64,
                else => .i32,
            };
            states[ins.dst] = states[ins.dst].join(.{ .static_scalar = t });
            return;
        },
        .macro_soa_ecs => {
            if (ins.dst >= bc.MAX_REGS) return;
            const sub: bc.MacroSoaEcs = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            if (sub == .soa_load2_add_i32) states[ins.dst] = states[ins.dst].join(.{ .static_scalar = .i32 });
            if (sub == .soa_load2_madd_f32) states[ins.dst] = states[ins.dst].join(.{ .static_scalar = .f32 });
            return;
        },
        .byte_op => {
            if (ins.dst < bc.MAX_REGS) states[ins.dst] = .dynamic;
            return;
        },
        else => {},
    }

    if (ins.dst >= bc.MAX_REGS) return;
    states[ins.dst] = if (fixedScalarWriteTagWithSpan(ins, span_elem_tags)) |tag| states[ins.dst].join(.{ .static_scalar = tag }) else .dynamic;
}

inline fn checkReadSlot(r: u16, cur: *const RefBitSet, obs: *RefBitSet) void {
    if (r < bc.MAX_REGS and cur.isSet(r)) obs.set(r);
}

inline fn checkReadRange(start: u16, count: u16, cur: *const RefBitSet, obs: *RefBitSet) void {
    const end = @min(@as(usize, start) + @as(usize, count), bc.MAX_REGS);
    for (start..end) |r| {
        if (cur.isSet(r)) obs.set(r);
    }
}

fn checkOpReadsUninit(ins: bc.DecodedOp, cur: *const RefBitSet, obs: *RefBitSet) void {
    const op_e: Op = @enumFromInt(ins.op);
    switch (op_e) {
        .nop, .fuel, .br, .gc_safepoint, .unreachable_trap, .const_i32, .const_bool, .const_undef, .const_null, .const_f64, .const_str, .const_i64, .const_u32, .const_u64, .const_f32, .global_get, .new_obj, .catch_take, .map_new, .set_new, .scratch_mark => {},
        .ret, .make_closure => if (ins.a != 0xFFFF) checkReadSlot(ins.a, cur, obs),
        .env_new => if (ins.b != 0xFFFF) checkReadSlot(ins.b, cur, obs),
        .new_obj_dyn => if (ins.imm32 >= 0) checkReadSlot(@intCast(ins.imm32), cur, obs),
        .mov, .neg_i32, .bit_not, .neg_f64, .neg_f32, .neg_dyn, .bool_not, .narrow_i32, .assert_non_null, .clone_obj, .field_get, .array_len, .get_type_id, .str_len, .f32_round, .int_wrap, .env_get, .map_size, .set_size, .array_pop, .math_unary, .conv_scalar, .str_view, .str_to_string, .str_to_case, .str_view_len, .collection_entries, .f16_round, .typeof_op, .instanceof_op, .cond_br, .global_set, .span_release, .throw_exc, .mark_uninit, .mark_init, .check_init, .console_log, .scratch_rewind, .scratch_alloc_span, .scratch_alloc_read_span, .scratch_span_len, .vec_field_get, .byte_view_new, .byte_view_release, .guard_fn_id, .guard_shape, .ecs_chunk_len => checkReadSlot(ins.a, cur, obs),
        .byte_op, .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32, .vcol_mul_add_f32, .vcol_scale_add_f32, .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32, .vcol_add_f64 => {
            checkReadSlot(ins.a, cur, obs);
            if (ins.b != 0xFFFF) checkReadSlot(ins.b, cur, obs);
        },
        .field_set, .env_set => {
            checkReadSlot(ins.a, cur, obs);
            checkReadSlot(ins.dst, cur, obs);
        },
        .array_set, .span_set, .map_set, .ecs_col_set, .scratch_span_set => {
            checkReadSlot(ins.a, cur, obs);
            checkReadSlot(ins.b, cur, obs);
            checkReadSlot(ins.dst, cur, obs);
        },
        .array_resize => {
            checkReadSlot(ins.a, cur, obs);
            checkReadSlot(ins.b, cur, obs);
            if (ins.dst != 0xFFFF) checkReadSlot(ins.dst, cur, obs);
        },
        .span_new, .span_mut_new, .str_slice => {
            checkReadSlot(ins.a, cur, obs);
            checkReadSlot(ins.b, cur, obs);
            if (ins.imm32 >= 0) checkReadSlot(@intCast(ins.imm32), cur, obs);
        },
        .array_new, .call_direct, .call_method, .call_hot, .call_vtable, .call_host, .vec_op, .scratch_write => checkReadRange(ins.a, ins.b, cur, obs),
        .call_indirect => checkReadRange(ins.a, ins.b +| 1, cur, obs),
        .macro_arith_i32 => {
            checkReadSlot(ins.a, cur, obs);
            checkReadSlot(ins.b, cur, obs);
            switch (@as(bc.MacroArithI32, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
                .madd_i32, .msub_i32, .shl_add_i32, .clamp_i32 => checkReadSlot(bc.unpackMacroRegC(ins.imm32), cur, obs),
                else => {},
            }
        },
        .macro_arith_f32 => {
            checkReadSlot(ins.a, cur, obs);
            checkReadSlot(ins.b, cur, obs);
            switch (@as(bc.MacroArithF32, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
                .madd_f32, .msub_f32, .nmadd_f32, .lerp_f32, .clamp_f32, .clamp_lerp_f32 => checkReadSlot(bc.unpackMacroRegC(ins.imm32), cur, obs),
                .step_damp_f32 => {
                    checkReadSlot(bc.unpackMacroRegC(ins.imm32), cur, obs);
                    checkReadSlot(bc.unpackMacroRegD(ins.imm32), cur, obs);
                },
                .square_add_f32 => {},
            }
        },
        .macro_arith_f64 => {
            const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            checkReadSlot(ins.a, cur, obs);
            if (sub != .add_imm_i64) {
                checkReadSlot(ins.b, cur, obs);
                switch (sub) {
                    .madd_f64, .msub_f64, .nmadd_f64, .lerp_f64, .clamp_f64, .madd_i64 => checkReadSlot(bc.unpackMacroRegC(ins.imm32), cur, obs),
                    else => {},
                }
            }
        },
        .macro_vec_math => switch (@as(bc.MacroVecMath, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
            .vec2_dot_regs, .vec2_dist_sq_regs => {
                checkReadRange(ins.a, 2, cur, obs);
                checkReadRange(ins.b, 2, cur, obs);
            },
            .vec3_dot_regs, .vec3_dist_sq_regs => {
                checkReadRange(ins.a, 3, cur, obs);
                checkReadRange(ins.b, 3, cur, obs);
            },
            .vec2_madd_regs => {
                checkReadRange(ins.a, 2, cur, obs);
                checkReadRange(ins.b, 2, cur, obs);
                checkReadSlot(bc.unpackMacroRegC(ins.imm32), cur, obs);
            },
            .vec3_madd_regs => {
                checkReadRange(ins.a, 3, cur, obs);
                checkReadRange(ins.b, 3, cur, obs);
                checkReadSlot(bc.unpackMacroRegC(ins.imm32), cur, obs);
            },
            .vec2_val_dot => {
                checkReadSlot(ins.a, cur, obs);
                checkReadSlot(ins.b, cur, obs);
            },
            .vec2_val_madd => {
                checkReadSlot(ins.a, cur, obs);
                checkReadSlot(ins.b, cur, obs);
                checkReadSlot(bc.unpackMacroRegC(ins.imm32), cur, obs);
            },
        },
        .macro_branch_loop => {
            checkReadSlot(ins.a, cur, obs);
            if (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(ins.imm32))) != .br_if_lt_imm_i32) checkReadSlot(ins.b, cur, obs);
        },
        .macro_field_ic => {
            checkReadSlot(ins.a, cur, obs);
            switch (@as(bc.MacroFieldIc, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
                .field_get_i32_add, .field_get_f32_add, .field_get_f64_add, .field_add_i32_store, .field_add_f32_store, .field_get_mul_add_i32 => checkReadSlot(ins.b, cur, obs),
                .field_get2_add_i32 => {},
                .field_get2_madd_f32 => checkReadSlot(bc.unpackMacroRegD(ins.imm32), cur, obs),
            }
        },
        .macro_array_span => {
            checkReadSlot(ins.a, cur, obs);
            checkReadSlot(ins.b, cur, obs);
            switch (@as(bc.MacroArraySpan, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
                .arr_get_add_i32, .arr_get_add_f32, .arr_get_add_f64, .arr_add_store_i32 => checkReadSlot(bc.unpackMacroRegC(ins.imm32), cur, obs),
                .arr_get_madd_f32, .arr_get_madd_i32 => {
                    checkReadSlot(bc.unpackMacroRegC(ins.imm32), cur, obs);
                    checkReadSlot(bc.unpackMacroRegD(ins.imm32), cur, obs);
                },
                .arr_get_const_add_i32, .arr_get_const_add_f32 => {},
            }
        },
        .macro_soa_ecs => {
            checkReadSlot(ins.a, cur, obs);
            checkReadSlot(ins.b, cur, obs);
            switch (@as(bc.MacroSoaEcs, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
                .soa_load_add_store_f32, .soa_load2_madd_store_f32, .soa_load_mul_store_f32, .soa_load_add_store_i32, .soa_load2_madd_f32 => checkReadSlot(ins.dst, cur, obs),
                else => {},
            }
        },
        else => {
            checkReadSlot(ins.a, cur, obs);
            checkReadSlot(ins.b, cur, obs);
        },
    }
}

fn clearOpKilledRegs(ins: bc.DecodedOp, cur: *RefBitSet) void {
    const op_e: Op = @enumFromInt(ins.op);
    switch (op_e) {
        .nop, .fuel, .br, .cond_br, .ret, .global_set, .field_set, .array_set, .span_release, .throw_exc, .gc_safepoint, .array_resize, .mark_uninit, .mark_init, .check_init, .unreachable_trap, .env_set, .map_set, .set_add, .span_set, .ecs_col_set, .console_log, .scratch_rewind, .scratch_span_set, .byte_view_release, .guard_fn_id, .guard_shape, .vcol_add_f32, .vcol_sub_f32, .vcol_mul_f32, .vcol_div_f32, .vcol_mul_add_f32, .vcol_scale_add_f32, .vcol_add_i32, .vcol_sub_i32, .vcol_mul_i32, .vcol_div_i32, .vcol_add_f64 => {},
        .macro_branch_loop => {
            if (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(ins.imm32))) == .fuel_inc_lt_br_i32 and ins.a < bc.MAX_REGS) cur.unset(ins.a);
        },
        .macro_vec_math => switch (@as(bc.MacroVecMath, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
            .vec2_madd_regs => if (ins.dst + 1 < bc.MAX_REGS) {
                cur.unset(ins.dst);
                cur.unset(ins.dst + 1);
            },
            .vec3_madd_regs => if (ins.dst + 2 < bc.MAX_REGS) {
                cur.unset(ins.dst);
                cur.unset(ins.dst + 1);
                cur.unset(ins.dst + 2);
            },
            else => if (ins.dst < bc.MAX_REGS) cur.unset(ins.dst),
        },
        .macro_soa_ecs => {
            const sub: bc.MacroSoaEcs = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            if ((sub == .soa_load2_add_i32 or sub == .soa_load2_madd_f32) and ins.dst < bc.MAX_REGS) cur.unset(ins.dst);
        },
        else => if (ins.dst < bc.MAX_REGS) cur.unset(ins.dst),
    }
}

fn computeObservedUninit(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    candidates: RefBitSet,
) bc.VerifyError!RefBitSet {
    const n = unfused.len;
    if (n == 0 or candidates.count() == 0) return RefBitSet.empty;

    const pc_to_blk = allocator.alloc(u32, n) catch return error.OutOfMemory;
    defer allocator.free(pc_to_blk);
    const is_leader = allocator.alloc(bool, n) catch return error.OutOfMemory;
    defer allocator.free(is_leader);
    @memset(is_leader, false);
    is_leader[0] = true;

    for (handlers) |h| {
        if (h.try_start < n) is_leader[h.try_start] = true;
        if (h.try_end < n) is_leader[h.try_end] = true;
        if (h.handler_pc < n) is_leader[h.handler_pc] = true;
    }
    for (unfused, 0..) |ins, i| {
        const op_e: Op = @enumFromInt(ins.op);
        switch (op_e) {
            .br, .cond_br => {
                if (@as(usize, @intCast(ins.imm32)) < n) is_leader[@intCast(ins.imm32)] = true;
                if (i + 1 < n) is_leader[i + 1] = true;
            },
            .guard_fn_id, .guard_shape, .macro_branch_loop => {
                if (ins.dst < n) is_leader[ins.dst] = true;
                if (i + 1 < n) is_leader[i + 1] = true;
            },
            .ret, .throw_exc, .unreachable_trap => if (i + 1 < n) {
                is_leader[i + 1] = true;
            },
            else => {},
        }
    }

    var blk_starts: std.ArrayList(u32) = .empty;
    defer blk_starts.deinit(allocator);
    var cur_blk: u32 = 0;
    for (0..n) |i| {
        if (is_leader[i]) {
            cur_blk = @intCast(blk_starts.items.len);
            blk_starts.append(allocator, @intCast(i)) catch return error.OutOfMemory;
        }
        pc_to_blk[i] = cur_blk;
    }

    const num_blks = blk_starts.items.len;
    const in_uninit = allocator.alloc(RefBitSet, num_blks) catch return error.OutOfMemory;
    defer allocator.free(in_uninit);
    for (in_uninit) |*bs| bs.* = RefBitSet.empty;

    const visited = allocator.alloc(bool, num_blks) catch return error.OutOfMemory;
    defer allocator.free(visited);
    @memset(visited, false);

    var work: std.ArrayList(u32) = .empty;
    defer work.deinit(allocator);
    in_uninit[0] = candidates;
    visited[0] = true;
    work.append(allocator, 0) catch return error.OutOfMemory;

    var observed_uninit = RefBitSet.empty;
    const pushSucc = struct {
        fn call(alloc: std.mem.Allocator, succ_blk: u32, cur: *const RefBitSet, in_sets: []RefBitSet, vis: []bool, wl: *std.ArrayList(u32)) bc.VerifyError!void {
            const before = in_sets[succ_blk];
            in_sets[succ_blk].setUnion(cur.*);
            if (!vis[succ_blk] or !in_sets[succ_blk].eql(before)) {
                vis[succ_blk] = true;
                wl.append(alloc, succ_blk) catch return error.OutOfMemory;
            }
        }
    }.call;

    while (work.pop()) |b| {
        const b_start: usize = blk_starts.items[b];
        const b_end: usize = if (@as(usize, b) + 1 < num_blks) blk_starts.items[b + 1] else n;
        var cur = in_uninit[b];
        for (b_start..b_end) |pc| {
            const ins = unfused[pc];
            const op_e: Op = @enumFromInt(ins.op);
            checkOpReadsUninit(ins, &cur, &observed_uninit);
            if (predecode.opCanThrow(op_e)) {
                if (predecode.findHandlerForPc(handlers, pc)) |hpc| try pushSucc(allocator, pc_to_blk[hpc], &cur, in_uninit, visited, &work);
            }
            clearOpKilledRegs(ins, &cur);
            if (pc + 1 == b_end) {
                switch (op_e) {
                    .br => try pushSucc(allocator, pc_to_blk[@intCast(ins.imm32)], &cur, in_uninit, visited, &work),
                    .cond_br => {
                        try pushSucc(allocator, pc_to_blk[@intCast(ins.imm32)], &cur, in_uninit, visited, &work);
                        if (pc + 1 < n) try pushSucc(allocator, pc_to_blk[pc + 1], &cur, in_uninit, visited, &work);
                    },
                    .guard_fn_id, .guard_shape, .macro_branch_loop => {
                        try pushSucc(allocator, pc_to_blk[ins.dst], &cur, in_uninit, visited, &work);
                        if (pc + 1 < n) try pushSucc(allocator, pc_to_blk[pc + 1], &cur, in_uninit, visited, &work);
                    },
                    .ret, .throw_exc, .unreachable_trap => {},
                    else => if (pc + 1 < n) try pushSucc(allocator, pc_to_blk[pc + 1], &cur, in_uninit, visited, &work),
                }
            }
        }
    }
    return observed_uninit;
}

pub fn analyzeStaticRegTypes(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    may_hold_ref: *const RefBitSet,
) bc.VerifyError!StaticRegTypeInfo {
    return analyzeStaticRegTypesWithParams(allocator, unfused, handlers, may_hold_ref, 0);
}

pub fn analyzeStaticRegTypesWithParams(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    may_hold_ref: *const RefBitSet,
    param_count: u16,
) bc.VerifyError!StaticRegTypeInfo {
    var states: [bc.MAX_REGS]RegState = @splat(.unassigned);
    var max_reg: usize = 0;

    for (0..bc.MAX_REGS) |r| {
        if (may_hold_ref.isSet(r)) states[r] = .dynamic;
    }
    const span_elem_tags = inferScratchSpanElemTags(unfused, param_count);
    for (unfused) |ins| recordOpWriteStates(ins, &span_elem_tags, &states, &max_reg);

    var changed = true;
    while (changed) {
        changed = false;
        for (unfused) |ins| {
            const op_e: Op = @enumFromInt(ins.op);
            switch (op_e) {
                .mov => {
                    if (ins.dst >= bc.MAX_REGS or ins.a >= bc.MAX_REGS) continue;
                    const src_st: RegState = if (states[ins.a] == .unassigned) .dynamic else states[ins.a];
                    const next = states[ins.dst].join(src_st);
                    if (!std.meta.eql(next, states[ins.dst])) {
                        states[ins.dst] = next;
                        changed = true;
                    }
                },
                .bit_and, .bit_or, .bit_xor => {
                    if (ins.dst >= bc.MAX_REGS or ins.a >= bc.MAX_REGS or ins.b >= bc.MAX_REGS) continue;
                    const out_st: RegState = if (states[ins.a] == .static_scalar and states[ins.b] == .static_scalar and states[ins.a].static_scalar == states[ins.b].static_scalar)
                        switch (states[ins.a].static_scalar) {
                            .i32, .u32, .i64, .u64 => states[ins.a],
                            else => .dynamic,
                        }
                    else
                        .dynamic;
                    const next = states[ins.dst].join(out_st);
                    if (!std.meta.eql(next, states[ins.dst])) {
                        states[ins.dst] = next;
                        changed = true;
                    }
                },
                .bit_not => {
                    if (ins.dst >= bc.MAX_REGS or ins.a >= bc.MAX_REGS) continue;
                    const out_st: RegState = switch (states[ins.a]) {
                        .static_scalar => |ta| switch (ta) {
                            .i32, .u32, .i64, .u64 => .{ .static_scalar = ta },
                            else => .{ .static_scalar = .i32 },
                        },
                        else => .dynamic,
                    };
                    const next = states[ins.dst].join(out_st);
                    if (!std.meta.eql(next, states[ins.dst])) {
                        states[ins.dst] = next;
                        changed = true;
                    }
                },
                else => {},
            }
        }
    }

    var all_regs = RefBitSet.empty;
    var candidates = RefBitSet.empty;
    for (0..max_reg) |r| {
        all_regs.set(r);
        if (states[r] == .static_scalar and isStaticScalarTag(states[r].static_scalar) and !may_hold_ref.isSet(r)) candidates.set(r);
    }
    const observed_uninit_all = try computeObservedUninit(allocator, unfused, handlers, all_regs);
    var observed_uninit = observed_uninit_all;
    observed_uninit.setIntersection(candidates);

    var has_uninit_nonparam = false;
    if (param_count < max_reg) {
        for (param_count..max_reg) |r| {
            if (observed_uninit_all.isSet(r)) {
                has_uninit_nonparam = true;
                break;
            }
        }
    }

    var demoted = false;
    for (0..max_reg) |r| {
        if (observed_uninit.isSet(r) and states[r] != .dynamic) {
            states[r] = .dynamic;
            demoted = true;
        }
    }
    while (demoted) {
        demoted = false;
        for (unfused) |ins| {
            const op_e: Op = @enumFromInt(ins.op);
            switch (op_e) {
                .mov, .bit_not => if (ins.a < bc.MAX_REGS and ins.dst < bc.MAX_REGS and states[ins.a] == .dynamic and states[ins.dst] != .dynamic) {
                    states[ins.dst] = .dynamic;
                    demoted = true;
                },
                .bit_and, .bit_or, .bit_xor => if (ins.a < bc.MAX_REGS and ins.b < bc.MAX_REGS and ins.dst < bc.MAX_REGS and (states[ins.a] == .dynamic or states[ins.b] == .dynamic) and states[ins.dst] != .dynamic) {
                    states[ins.dst] = .dynamic;
                    demoted = true;
                },
                else => {},
            }
        }
    }

    const entry_tags: []ValTag = if (max_reg > 0) (allocator.alloc(ValTag, max_reg) catch return error.OutOfMemory) else &.{};
    var is_static = RefBitSet.empty;
    var count: u16 = 0;
    for (0..max_reg) |r| {
        if (r >= param_count and states[r] == .static_scalar and isStaticScalarTag(states[r].static_scalar) and !may_hold_ref.isSet(r)) {
            entry_tags[r] = states[r].static_scalar;
            is_static.set(r);
            count += 1;
        } else {
            entry_tags[r] = .@"undefined";
        }
    }
    return .{
        .entry_tags = entry_tags,
        .is_static_scalar = is_static,
        .uninit_scalar_mask = observed_uninit_all,
        .has_uninit_nonparam_scalars = has_uninit_nonparam,
        .has_uninit_scalars = (observed_uninit_all.count() > 0),
        .static_scalar_count = count,
        .vtable_ic_count = 0,
        .array_ic_count = 0,
    };
}

inline fn isStaticTag(info: *const StaticRegTypeInfo, r: u16, expected: ValTag) bool {
    return r < info.entry_tags.len and info.is_static_scalar.isSet(r) and info.entry_tags[r] == expected;
}

fn canOverlapCallWindow(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    may_hold_ref: *const RefBitSet,
    is_static_scalar: *const RefBitSet,
    max_reg: usize,
    call_orig_pc: usize,
    arg_base: u16,
    argc: u16,
) bc.VerifyError!bool {
    const eff_max = @max(max_reg, @as(usize, arg_base) + @as(usize, argc));
    if (arg_base >= eff_max) return true;
    var has_high_ref_mask = false;
    for (1..may_hold_ref.masks.len) |wi| {
        if (may_hold_ref.masks[wi] != 0) {
            has_high_ref_mask = true;
            break;
        }
    }
    if (eff_max > 64 or has_high_ref_mask) {
        for (arg_base..eff_max) |r| {
            if (may_hold_ref.isSet(r)) return false;
        }
    }
    const tail_start = @as(usize, arg_base) + @as(usize, argc);
    if (tail_start < eff_max) {
        for (tail_start..eff_max) |r| {
            if (is_static_scalar.isSet(r)) return false;
        }
    }
    if (predecode.findHandlerForPc(handlers, call_orig_pc)) |hpc| {
        for (arg_base..eff_max) |r| {
            if (!try predecode.isRegDeadAfter(allocator, unfused, handlers, hpc, @intCast(r))) return false;
        }
    }
    if (call_orig_pc + 1 < unfused.len) {
        for (arg_base..eff_max) |r| {
            if (!try predecode.isRegDeadAfter(allocator, unfused, handlers, call_orig_pc + 1, @intCast(r))) return false;
        }
    }
    return true;
}

fn findTypeEntryInSlice(type_table: []const bc.TypeEntry, tid: u32) ?bc.TypeEntry {
    for (type_table) |te| {
        if (te.numeric_type_id == tid) return te;
    }
    return null;
}

pub fn specializeFusedStream(
    allocator: std.mem.Allocator,
    fused_mut: []PredecodedInst,
    fused_meta: []const predecode.ColdInstMeta,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    may_hold_ref: *const RefBitSet,
    type_table: []const bc.TypeEntry,
    info: *StaticRegTypeInfo,
) bc.VerifyError!void {
    var vtable_ic_count: u32 = 0;
    var array_ic_count: u32 = 0;

    // Pre-pass: determine overlapping call windows FIRST and demote any `is_static_scalar`
    // register `r >= ins.a` so callee tag writes in the shared window can never desync `_SS` ops!
    var demote_args = RefBitSet.empty;
    for (fused_mut, 0..) |*ins, fpc| {
        const op_e: Op = @enumFromInt(ins.op);
        switch (op_e) {
            .call_direct, .call_method, .call_hot => {
                const orig_pc: usize = if (fpc < fused_meta.len) fused_meta[fpc].orig_pc else fpc;
                if (try canOverlapCallWindow(allocator, unfused, handlers, may_hold_ref, &info.is_static_scalar, info.entry_tags.len, orig_pc, ins.a, ins.b)) {
                    ins.extra = CALL_FLAG_OVERLAP_OK;
                    const end_arg = @min(@as(usize, ins.a) + @as(usize, ins.b), info.entry_tags.len);
                    for (ins.a..end_arg) |r| demote_args.set(r);
                }
            },
            else => {},
        }
    }
    for (0..info.entry_tags.len) |r| {
        if (demote_args.isSet(r) and info.is_static_scalar.isSet(r)) {
            info.call_window_overlap_regs.set(r);
            info.is_static_scalar.unset(r);
            @constCast(info.entry_tags.ptr)[r] = .@"undefined";
            info.static_scalar_count -= 1;
        }
    }

    for (fused_mut, 0..) |*ins, fpc| {
        const op_e: Op = @enumFromInt(ins.op);
        switch (op_e) {
            .const_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_CONST_I32_SS; },
            .const_u32 => if (isStaticTag(info, ins.dst, .u32)) { ins.op = OP_CONST_U32_SS; },
            .const_bool => if (isStaticTag(info, ins.dst, .bool)) { ins.op = OP_CONST_BOOL_SS; },
            .const_f32 => if (isStaticTag(info, ins.dst, .f32)) { ins.op = OP_CONST_F32_SS; },
            .const_f64 => if (isStaticTag(info, ins.dst, .f64)) { ins.op = OP_CONST_F64_SS; },
            .mov => if (ins.dst < info.entry_tags.len and info.is_static_scalar.isSet(ins.dst) and ins.a < info.entry_tags.len and info.is_static_scalar.isSet(ins.a) and info.entry_tags[ins.dst] == info.entry_tags[ins.a]) { ins.op = OP_MOV_SS; },
            .add_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_ADD_I32_SS; },
            .sub_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_SUB_I32_SS; },
            .mul_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_MUL_I32_SS; },
            .neg_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_NEG_I32_SS; },
            .lt_i32 => if (isStaticTag(info, ins.dst, .bool)) { ins.op = OP_LT_I32_SS; },
            .le_i32 => if (isStaticTag(info, ins.dst, .bool)) { ins.op = OP_LE_I32_SS; },
            .gt_i32 => if (isStaticTag(info, ins.dst, .bool)) { ins.op = OP_GT_I32_SS; },
            .ge_i32 => if (isStaticTag(info, ins.dst, .bool)) { ins.op = OP_GE_I32_SS; },
            .add_f32 => if (isStaticTag(info, ins.dst, .f32)) { ins.op = OP_ADD_F32_SS; },
            .sub_f32 => if (isStaticTag(info, ins.dst, .f32)) { ins.op = OP_SUB_F32_SS; },
            .mul_f32 => if (isStaticTag(info, ins.dst, .f32)) { ins.op = OP_MUL_F32_SS; },
            .div_f32 => if (isStaticTag(info, ins.dst, .f32)) { ins.op = OP_DIV_F32_SS; },
            .add_f64 => if (isStaticTag(info, ins.dst, .f64) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64)) { ins.op = OP_ADD_F64_SS; },
            .sub_f64 => if (isStaticTag(info, ins.dst, .f64) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64)) { ins.op = OP_SUB_F64_SS; },
            .mul_f64 => if (isStaticTag(info, ins.dst, .f64) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64)) { ins.op = OP_MUL_F64_SS; },
            .div_f64 => if (isStaticTag(info, ins.dst, .f64) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64)) { ins.op = OP_DIV_F64_SS; },
            .neg_f64 => if (isStaticTag(info, ins.dst, .f64) and isStaticTag(info, ins.a, .f64)) { ins.op = OP_NEG_F64_SS; },
            .lt_f64 => if (isStaticTag(info, ins.dst, .bool) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64)) { ins.op = OP_LT_F64_SS; },
            .le_f64 => if (isStaticTag(info, ins.dst, .bool) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64)) { ins.op = OP_LE_F64_SS; },
            .gt_f64 => if (isStaticTag(info, ins.dst, .bool) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64)) { ins.op = OP_GT_F64_SS; },
            .ge_f64 => if (isStaticTag(info, ins.dst, .bool) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64)) { ins.op = OP_GE_F64_SS; },
            .bool_not => if (isStaticTag(info, ins.dst, .bool)) { ins.op = OP_BOOL_NOT_SS; },
            .bit_and => if (isStaticTag(info, ins.dst, .i32) and isStaticTag(info, ins.a, .i32) and isStaticTag(info, ins.b, .i32)) { ins.op = OP_BIT_AND_I32_SS; },
            .bit_or => if (isStaticTag(info, ins.dst, .i32) and isStaticTag(info, ins.a, .i32) and isStaticTag(info, ins.b, .i32)) { ins.op = OP_BIT_OR_I32_SS; },
            .bit_xor => if (isStaticTag(info, ins.dst, .i32) and isStaticTag(info, ins.a, .i32) and isStaticTag(info, ins.b, .i32)) { ins.op = OP_BIT_XOR_I32_SS; },
            .shl_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_SHL_I32_SS; },
            .shr_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_SHR_I32_SS; },
            .ushr_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_USHR_I32_SS; },
            .super_add_i32_imm, .super_inc_local_i32 => {
                const exp_t: ValTag = if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
                if (isStaticTag(info, ins.dst, exp_t)) ins.op = OP_SUPER_ADD_I32_IMM_SS;
            },
            .super_sub_mul_i32_imm => {
                const exp_t: ValTag = if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
                if (isStaticTag(info, ins.dst, exp_t)) ins.op = OP_SUPER_SUB_MUL_I32_IMM_SS;
            },
            .super_arith2 => {
                const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xF)));
                const both_t0 = ((ins.extra >> 9) & 1) != 0;
                const z_reg: u16 = @intCast(ins.imm32);
                const ok = switch (ak0) {
                    .add_i32, .sub_i32, .mul_i32 => isStaticTag(info, ins.dst, .i32),
                    .add_f32, .sub_f32, .mul_f32 => isStaticTag(info, ins.dst, .f32),
                    .add_f64, .sub_f64, .mul_f64 => isStaticTag(info, ins.dst, .f64) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64) and (both_t0 or isStaticTag(info, z_reg, .f64)),
                };
                if (ok) ins.op = OP_SUPER_ARITH2_SS;
            },
            .super_local_arith_mov => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra)));
                const exp_int: ValTag = if ((ins.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
                const ok = switch (ak) {
                    .add_i32, .sub_i32, .mul_i32 => isStaticTag(info, ins.dst, exp_int),
                    .add_f32, .sub_f32, .mul_f32 => isStaticTag(info, ins.dst, .f32),
                    .add_f64, .sub_f64, .mul_f64 => isStaticTag(info, ins.dst, .f64) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64),
                };
                if (ok) ins.op = OP_SUPER_LOCAL_ARITH_MOV_SS;
            },
            .super_for_inc_lt_backedge => {
                if ((@as(u32, @bitCast(ins.imm32)) & super_mod.STRIDE_REG_BIT) != 0) {
                    // Stride-register loop stays `super_for_inc_lt_backedge` in `fused_stream`;
                    // `predecode.zig` emits `OP_FOR_INC_STRIDE_LT_I32_SS` / `OP_FUEL_FOR_INC_STRIDE_LT_I32_SS` in `inst8_stream`.
                } else {
                    const is_u32 = ((ins.extra >> 30) & 1) != 0;
                    if ((is_u32 and isStaticTag(info, ins.dst, .u32)) or (!is_u32 and isStaticTag(info, ins.dst, .i32))) {
                        const is_gt = ((ins.extra >> 31) & 1) != 0;
                        const is_le = ((ins.extra >> 14) & 1) != 0;
                        const has_fuel = ((ins.extra >> 15) & 1) != 0;
                        const exit_pc: usize = (ins.extra >> 16) & 0x3FFF;
                        if (!is_u32 and !is_gt and !is_le and has_fuel and ins.b == 1 and exit_pc == fpc + 1) {
                            ins.op = OP_SUPER_FOR_INC1_LT_I32_SS;
                        } else {
                            ins.op = OP_SUPER_FOR_INC_LT_BACKEDGE_SS;
                        }
                    }
                }
            },
            .super_for_inc_imm_backedge => {
                const is_u32 = ((ins.extra >> 30) & 1) != 0;
                if ((is_u32 and isStaticTag(info, ins.dst, .u32)) or (!is_u32 and isStaticTag(info, ins.dst, .i32))) {
                    ins.op = OP_SUPER_FOR_INC_IMM_BACKEDGE_SS;
                }
            },
            .super_br_if_cmp_i32, .super_fuel_br_if_cmp => {
                const ck: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(ins.extra & 0xFF)));
                switch (ck) {
                    .lt_f64, .le_f64, .gt_f64, .ge_f64 => {
                        if (isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64)) {
                            ins.extra |= CMP_EXTRA_STATIC_F64;
                        }
                    },
                    else => {},
                }
            },
            .scratch_span_get => {
                if (ins.dst < info.entry_tags.len and info.is_static_scalar.isSet(ins.dst)) {
                    ins.extra |= SCRATCH_GET_EXTRA_STATIC_DST;
                }
            },
            .new_obj => {
                if (type_table.len > 0) {
                    const tid: u32 = @bitCast(ins.imm32);
                    if (findTypeEntryInSlice(type_table, tid)) |te| {
                        ins.extra = if (te.kind == .value or te.kind == .struct_lit or te.kind == .tuple)
                            NEW_OBJ_EXTRA_VALUE_BOX
                        else
                            NEW_OBJ_EXTRA_CLASS;
                    } else {
                        ins.extra = NEW_OBJ_EXTRA_CLASS;
                    }
                }
            },
            .conv_scalar => {
                if (ins.imm32 == @intFromEnum(bc.ConvCode.checked_to_u32) and
                    isStaticTag(info, ins.dst, .u32) and isStaticTag(info, ins.a, .i32))
                {
                    ins.extra = CONV_EXTRA_STATIC_I32_TO_U32;
                } else if (ins.dst < info.entry_tags.len and info.is_static_scalar.isSet(ins.dst)) {
                    ins.extra = MACRO_EXTRA_STATIC_DST;
                }
            },
            .vec_op, .vec_field_get => {
                if (ins.dst < info.entry_tags.len and info.is_static_scalar.isSet(ins.dst)) {
                    ins.extra = MACRO_EXTRA_STATIC_DST;
                }
            },
            .macro_vec_math => {
                const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub != .vec2_madd_regs and sub != .vec3_madd_regs and
                    ins.dst < info.entry_tags.len and info.is_static_scalar.isSet(ins.dst))
                {
                    ins.extra = MACRO_EXTRA_STATIC_DST;
                }
            },
            .macro_arith_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_MACRO_ARITH_I32_SS; },
            .macro_arith_f32 => if (isStaticTag(info, ins.dst, .f32)) { ins.extra = MACRO_EXTRA_STATIC_DST; },
            .macro_arith_f64 => {
                const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub == .madd_i64 or sub == .add_imm_i64) {
                    if (isStaticTag(info, ins.dst, .i64)) ins.extra = MACRO_EXTRA_STATIC_DST;
                } else if (isStaticTag(info, ins.dst, .f64)) {
                    var flags: u32 = MACRO_EXTRA_STATIC_DST;
                    const c_ok = (sub == .square_add_f64) or isStaticTag(info, bc.unpackMacroRegC(ins.imm32), .f64);
                    if (isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64) and c_ok) {
                        flags |= MACRO_EXTRA_STATIC_F64_ALL;
                    }
                    ins.extra = flags;
                }
            },
            .call_vtable => {
                ins.extra = vtable_ic_count;
                vtable_ic_count += 1;
            },
            .array_get => {
                ins.op = OP_ARRAY_GET_IC;
                ins.imm32 = @intCast(array_ic_count);
                ins.extra = array_ic_count;
                array_ic_count += 1;
            },
            .array_set => {
                if ((ins.extra & ARRAY_SET_EXTRA_SWAP) != 0) continue;
                ins.op = OP_ARRAY_SET_IC;
                ins.imm32 = @intCast(array_ic_count);
                ins.extra = array_ic_count;
                array_ic_count += 1;
            },
            .super_span_get_const => {
                ins.op = OP_SUPER_SPAN_GET_CONST_IC;
                ins.extra = array_ic_count;
                array_ic_count += 1;
            },
            .super_span_get_add => {
                if (array_ic_count < 0xFFFF) {
                    ins.op = OP_SUPER_SPAN_GET_ADD_IC;
                    ins.extra = (ins.extra & 0xFFFF) | (array_ic_count << 16);
                    array_ic_count += 1;
                }
            },
            else => {},
        }
    }
    info.vtable_ic_count = vtable_ic_count;
    info.array_ic_count = array_ic_count;
}

test "StaticRegTypes: infers deterministic static scalar tags, rejects params/uninit/polymorphic/ref slots" {
    const alloc = std.testing.allocator;
    const ops = [_]bc.DecodedOp{
        .{ .op = @intFromEnum(Op.fuel), .a = 1 },
        .{ .op = @intFromEnum(Op.const_i32), .dst = 1, .imm32 = 0 },
        .{ .op = @intFromEnum(Op.const_f64), .dst = 2, .imm32 = 0 },
        .{ .op = @intFromEnum(Op.const_i32), .dst = 3, .imm32 = 1 },
        .{ .op = @intFromEnum(Op.const_f64), .dst = 3, .imm32 = 0 },
        .{ .op = @intFromEnum(Op.new_obj), .dst = 4, .a = 1, .b = 0, .imm32 = 1 },
        .{ .op = @intFromEnum(Op.add_i32), .dst = 1, .a = 1, .b = 0 },
        .{ .op = @intFromEnum(Op.add_f64), .dst = 2, .a = 2, .b = 2 },
        .{ .op = @intFromEnum(Op.mov), .dst = 5, .a = 1 },
        .{ .op = @intFromEnum(Op.ret), .a = 5 },
    };
    const ref_info = predecode.analyzeMayHoldRef(&ops, 0);
    const rtypes = try analyzeStaticRegTypes(alloc, &ops, &.{}, &ref_info.mask);
    defer if (rtypes.entry_tags.len > 0) alloc.free(rtypes.entry_tags);

    try std.testing.expect(!rtypes.is_static_scalar.isSet(0));
    try std.testing.expect(rtypes.is_static_scalar.isSet(1));
    try std.testing.expectEqual(ValTag.i32, rtypes.entry_tags[1]);
    try std.testing.expect(rtypes.is_static_scalar.isSet(2));
    try std.testing.expectEqual(ValTag.f64, rtypes.entry_tags[2]);
    try std.testing.expect(!rtypes.is_static_scalar.isSet(3));
    try std.testing.expect(!rtypes.is_static_scalar.isSet(4));
    try std.testing.expect(rtypes.is_static_scalar.isSet(5));
    try std.testing.expectEqual(ValTag.i32, rtypes.entry_tags[5]);
    try std.testing.expectEqual(@as(u16, 3), rtypes.static_scalar_count);
}

test "StaticRegTypes: splitPolymorphicScalarWebs monomorphizes disjoint f64/bool/i32 scratch webs" {
    const alloc = std.testing.allocator;
    var ops = [_]bc.DecodedOp{
        .{ .op = @intFromEnum(Op.fuel), .a = 1 },
        .{ .op = @intFromEnum(Op.const_f64), .dst = 1, .imm32 = 0 },
        .{ .op = @intFromEnum(Op.add_f64), .dst = 2, .a = 1, .b = 1 },
        .{ .op = @intFromEnum(Op.gt_f64), .dst = 2, .a = 2, .b = 1 },
        .{ .op = @intFromEnum(Op.cond_br), .a = 2, .imm32 = 7 },
        .{ .op = @intFromEnum(Op.const_i32), .dst = 2, .imm32 = 42 },
        .{ .op = @intFromEnum(Op.ret), .a = 2 },
        .{ .op = @intFromEnum(Op.const_i32), .dst = 3, .imm32 = 7 },
        .{ .op = @intFromEnum(Op.ret), .a = 3 },
    };
    var reg_count: u16 = 4;
    try splitPolymorphicScalarWebs(alloc, &ops, &.{}, 1, &reg_count, 0);
    try std.testing.expectEqual(@as(u16, 6), reg_count);

    const ref_info = predecode.analyzeMayHoldRef(&ops, 0);
    const rtypes = try analyzeStaticRegTypesWithParams(alloc, &ops, &.{}, &ref_info.mask, 1);
    defer if (rtypes.entry_tags.len > 0) alloc.free(rtypes.entry_tags);

    try std.testing.expect(rtypes.is_static_scalar.isSet(2));
    try std.testing.expect(rtypes.is_static_scalar.isSet(4));
    try std.testing.expect(rtypes.is_static_scalar.isSet(5));
}

test "StaticRegTypes: map_clear/set_clear (imm32=1) do not claim static i32 tag" {
    const alloc = std.testing.allocator;
    const ops = [_]bc.DecodedOp{
        .{ .op = @intFromEnum(Op.fuel), .a = 1 },
        .{ .op = @intFromEnum(Op.set_new), .dst = 0 },
        .{ .op = @intFromEnum(Op.set_size), .dst = 1, .a = 0, .imm32 = 1 }, // s.clear() writes .undefined!
        .{ .op = @intFromEnum(Op.const_i32), .dst = 1, .imm32 = 0 },
        .{ .op = @intFromEnum(Op.set_size), .dst = 2, .a = 0, .imm32 = 0 }, // s.size writes .u32!
        .{ .op = @intFromEnum(Op.ret), .a = 1 },
    };
    const ref_info = predecode.analyzeMayHoldRef(&ops, 0);
    const rtypes = try analyzeStaticRegTypes(alloc, &ops, &.{}, &ref_info.mask);
    defer if (rtypes.entry_tags.len > 0) alloc.free(rtypes.entry_tags);

    try std.testing.expect(!rtypes.is_static_scalar.isSet(1));
    try std.testing.expect(rtypes.is_static_scalar.isSet(2));
    try std.testing.expectEqual(ValTag.u32, rtypes.entry_tags[2]);
}
