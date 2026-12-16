// SPDX-License-Identifier: MIT
//! Predecode-Time Static Register Type Inference, Call-Site Vtable IC Indexing,
//! Call-Window Overlap Analysis, and Specialized Static-Scalar Opcode Rewriting.
//!
//! Computes a sound per-register static scalar `ValTag` (`entry_tags` + `is_static_scalar`)
//! via fixed-point tag lattice propagation plus a CFG basic-block forward definite-assignment
//! pass (`may_be_uninit`), proving that any slot in `is_static_scalar`:
//!   1. Never holds a managed GC reference (`!may_hold_ref.isSet(r)` and unreachable from
//!      `call_*` or parameter `.mov`/`.assert_non_null` dynamic promotion);
//!   2. Only ever receives a single deterministic scalar `ValTag`;
//!   3. Is NEVER read before being written on any reachable path from PC 0 (including handlers).

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const predecode = @import("predecode.zig");
const super_mod = @import("superinstructions.zig");

const Op = bc.Op;
const ValTag = bc.ValTag;
const RefBitSet = predecode.RefBitSet;
const PredecodedInst = predecode.PredecodedInst;
const ArithKind = super_mod.ArithKind;

// Internal Specialized Static-Scalar Opcodes (fused_stream only; NEVER serialized on disk).
// Range 213..251 — disjoint from disk opcodes (0..195) and superinstructions (200..212).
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

/// Flag in `PredecodedInst.extra` for `call_direct` / `call_method` when zero-copy window overlap is proven safe.
pub const CALL_FLAG_OVERLAP_OK: u32 = 1;

pub const StaticRegTypeInfo = struct {
    entry_tags: []const ValTag = &.{},
    is_static_scalar: RefBitSet = RefBitSet.empty,
    static_scalar_count: u16 = 0,
    vtable_ic_count: u32 = 0,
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
        .bool, .i32, .u32, .i64, .u64, .f32, .f64 => true,
        else => false,
    };
}

fn fixedScalarWriteTag(ins: bc.DecodedOp) ?ValTag {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .const_i32, .add_i32, .sub_i32, .mul_i32, .div_i32, .rem_i32, .neg_i32, .shl_i32, .shr_i32, .ushr_i32, .narrow_i32, .get_type_id, .str_len, .str_char_code_at, .str_view_len, .str_view_byte_at, .map_size, .set_size, .ecs_chunk_len, .macro_arith_i32 => .i32,
        .const_u32, .div_u32, .rem_u32, .array_len, .array_push, .scratch_span_len, .scratch_write => .u32,
        .const_i64, .add_i64, .sub_i64, .mul_i64, .div_i64, .rem_i64, .shl_i64, .shr_i64, .ushr_i64 => .i64,
        .const_u64, .div_u64, .rem_u64, .scratch_mark => .u64,
        .const_f32, .add_f32, .sub_f32, .mul_f32, .div_f32, .rem_f32, .neg_f32, .f32_round, .macro_arith_f32 => .f32,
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
        else => null,
    };
}

inline fn trackMaxReg(max_reg: *usize, r: u16) void {
    if (r < bc.MAX_REGS and @as(usize, r) + 1 > max_reg.*) max_reg.* = @as(usize, r) + 1;
}

fn recordOpWriteStates(ins: bc.DecodedOp, states: *[bc.MAX_REGS]RegState, max_reg: *usize) void {
    const op_e: Op = @enumFromInt(ins.op);
    if (ins.dst != 0xFFFF) trackMaxReg(max_reg, ins.dst);
    if (ins.a != 0xFFFF) trackMaxReg(max_reg, ins.a);
    if (ins.b != 0xFFFF) trackMaxReg(max_reg, ins.b);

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
    states[ins.dst] = if (fixedScalarWriteTag(ins)) |tag| states[ins.dst].join(.{ .static_scalar = tag }) else .dynamic;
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

    var blk_starts: std.ArrayListUnmanaged(u32) = .empty;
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

    var work: std.ArrayListUnmanaged(u32) = .empty;
    defer work.deinit(allocator);
    in_uninit[0] = candidates;
    visited[0] = true;
    work.append(allocator, 0) catch return error.OutOfMemory;

    var observed_uninit = RefBitSet.empty;
    const pushSucc = struct {
        fn call(alloc: std.mem.Allocator, succ_blk: u32, cur: *const RefBitSet, in_sets: []RefBitSet, vis: []bool, wl: *std.ArrayListUnmanaged(u32)) bc.VerifyError!void {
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
    var states: [bc.MAX_REGS]RegState = [_]RegState{.unassigned} ** bc.MAX_REGS;
    var max_reg: usize = 0;

    for (0..bc.MAX_REGS) |r| {
        if (may_hold_ref.isSet(r)) states[r] = .dynamic;
    }
    for (unfused) |ins| recordOpWriteStates(ins, &states, &max_reg);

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

    var candidates = RefBitSet.empty;
    for (0..max_reg) |r| {
        if (states[r] == .static_scalar and isStaticScalarTag(states[r].static_scalar) and !may_hold_ref.isSet(r)) candidates.set(r);
    }
    const observed_uninit = try computeObservedUninit(allocator, unfused, handlers, candidates);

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
        if (states[r] == .static_scalar and isStaticScalarTag(states[r].static_scalar) and !may_hold_ref.isSet(r)) {
            entry_tags[r] = states[r].static_scalar;
            is_static.set(r);
            count += 1;
        } else {
            entry_tags[r] = .@"undefined";
        }
    }
    return .{ .entry_tags = entry_tags, .is_static_scalar = is_static, .static_scalar_count = count, .vtable_ic_count = 0 };
}

inline fn isStaticTag(info: *const StaticRegTypeInfo, r: u16, expected: ValTag) bool {
    return r < info.entry_tags.len and info.is_static_scalar.isSet(r) and info.entry_tags[r] == expected;
}

fn canOverlapCallWindow(
    allocator: std.mem.Allocator,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    may_hold_ref: *const RefBitSet,
    max_reg: usize,
    call_orig_pc: usize,
    arg_base: u16,
) bc.VerifyError!bool {
    if ((arg_base & 1) != 0) return false;
    if (arg_base >= max_reg) return true;
    for (arg_base..max_reg) |r| {
        if (may_hold_ref.isSet(r)) return false;
    }
    if (predecode.findHandlerForPc(handlers, call_orig_pc)) |hpc| {
        for (arg_base..max_reg) |r| {
            if (!try predecode.isRegDeadAfter(allocator, unfused, handlers, hpc, @intCast(r))) return false;
        }
    }
    if (call_orig_pc + 1 < unfused.len) {
        for (arg_base..max_reg) |r| {
            if (!try predecode.isRegDeadAfter(allocator, unfused, handlers, call_orig_pc + 1, @intCast(r))) return false;
        }
    }
    return true;
}

pub fn specializeFusedStream(
    allocator: std.mem.Allocator,
    fused_mut: []PredecodedInst,
    fused_meta: []const predecode.ColdInstMeta,
    unfused: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    may_hold_ref: *const RefBitSet,
    info: *StaticRegTypeInfo,
) bc.VerifyError!void {
    var vtable_ic_count: u32 = 0;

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
            .super_add_i32_imm, .super_inc_local_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_SUPER_ADD_I32_IMM_SS; },
            .super_sub_mul_i32_imm => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_SUPER_SUB_MUL_I32_IMM_SS; },
            .super_local_arith_mov => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate(ins.extra)));
                const ok = switch (ak) {
                    .add_i32, .sub_i32, .mul_i32 => isStaticTag(info, ins.dst, .i32),
                    .add_f32, .sub_f32, .mul_f32 => isStaticTag(info, ins.dst, .f32),
                    .add_f64, .sub_f64, .mul_f64 => isStaticTag(info, ins.dst, .f64) and isStaticTag(info, ins.a, .f64) and isStaticTag(info, ins.b, .f64),
                };
                if (ok) ins.op = OP_SUPER_LOCAL_ARITH_MOV_SS;
            },
            .super_for_inc_lt_backedge => if (((ins.extra >> 30) & 1) == 0 and isStaticTag(info, ins.dst, .i32)) { ins.op = OP_SUPER_FOR_INC_LT_BACKEDGE_SS; },
            .macro_arith_i32 => if (isStaticTag(info, ins.dst, .i32)) { ins.op = OP_MACRO_ARITH_I32_SS; },
            .call_vtable => {
                ins.extra = vtable_ic_count;
                vtable_ic_count += 1;
            },
            .call_direct, .call_method => {
                const orig_pc: usize = if (fpc < fused_meta.len) fused_meta[fpc].orig_pc else fpc;
                if (try canOverlapCallWindow(allocator, unfused, handlers, may_hold_ref, info.entry_tags.len, orig_pc, ins.a)) {
                    ins.extra = CALL_FLAG_OVERLAP_OK;
                }
            },
            else => {},
        }
    }
    info.vtable_ic_count = vtable_ic_count;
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
