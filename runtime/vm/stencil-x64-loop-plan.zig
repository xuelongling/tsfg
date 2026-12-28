// SPDX-License-Identifier: MIT
//! x86-64 Stencil 2.0 natural loop analysis and register pinning planner.

const std = @import("std");
const builtin = @import("builtin");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const values = @import("../core/values.zig");
const predecode = @import("predecode.zig");
const regtypes = @import("predecode-regtypes.zig");
const super_mod = @import("superinstructions.zig");
const reg_file_mod = @import("reg-file.zig");
const call_frames_mod = @import("call-frames.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const sx = @import("stencil-x64.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const VmRegFile = reg_file_mod.VmRegFile;
const ArithKind = super_mod.ArithKind;
const Inst8 = predecode.Inst8;
const NO_REG8 = predecode.NO_REG8;
const BlockMeta = predecode.BlockMeta;
const LoopFrameState = dispatch_fast.LoopFrameState;
const TailDispatchFn = dispatch_fast.TailDispatchFn;
const TAIL_CC = dispatch_fast.TAIL_CC;
const PinKind = sx.PinKind;
const PinnedGpr = sx.PinnedGpr;
const PinnedXmm = sx.PinnedXmm;
const FlushPlan = sx.FlushPlan;
const inst8BranchTarget = sx.inst8BranchTarget;
const LOOP_GPR_POOL = sx.LOOP_GPR_POOL;
const LOOP_XMM_POOL = sx.LOOP_XMM_POOL;
const R_CL_SCRATCH = sx.R_CL_SCRATCH;
const R_R9 = sx.R_R9;
const R_R10 = sx.R_R10;
const R_R11 = sx.R_R11;

pub const OFF_FS_HOIST_PTRS: i32 = @offsetOf(LoopFrameState, "hoist_ptrs");
pub const OFF_FS_HOIST_LENS: i32 = @offsetOf(LoopFrameState, "hoist_lens");
pub const MAX_HOIST_SLOTS: usize = 8;

pub const NaturalLoop = struct {
    hdr_pc: usize,
    latch_pc: usize,
};

pub const HoistKind = enum(u8) {
    none = 0,
    vregs_base = 1,
    arr_i32 = 2,
    arr_f64 = 3,
    arr_bool = 4,
    scratch_f32 = 5,
    scratch_i32 = 6,
    scratch_f64 = 7,
    scratch_u8 = 8,
    arr_or_scratch_i32 = 9,
    arr_or_scratch_f32 = 10,
    arr_or_scratch_f64 = 11,
    arr_or_scratch_bool = 12,
    scratch_bool = 13,
    byte_cursor_view_ro = 14,
    byte_cursor_view_rw = 15,
    byte_cursor_slot = 16,
};

pub const HoistSlot = struct {
    kind: HoistKind = .none,
    reg: u8 = NO_REG8,
    mut: bool = false,
    freq: u32 = 0,
    pair_slot: u8 = NO_REG8,
};

pub const BulkAffineRef = struct {
    reg: u8 = NO_REG8,
    hoist_slot: u8 = NO_REG8,
    scale: i32 = 1,
    disp: i32 = 0,
    is_write: bool = false,
    is_cursor: bool = false,
};

pub const BulkShape = enum(u8) {
    none = 0,
    bottom_inc1_lt = 1,
    bottom_inc_stride = 2,
    bottom_inc_imm = 3,
    bottom_macro_inc_lt = 4,
    top_while = 5,
};

pub const BulkLoopPlan = struct {
    shape: BulkShape = .none,
    idx_reg: u8 = NO_REG8,
    bound_reg: u8 = NO_REG8,
    bound_imm: i32 = 0,
    bound_is_imm: bool = false,
    stride_reg: u8 = NO_REG8,
    stride_imm: i32 = 1,
    stride_is_imm: bool = true,
    is_u32: bool = false,
    is_le: bool = false,
    body_start_pc: u32 = 0,
    hdr_end_pc: u32 = 0,
    exit_pc: u32 = 0,
    hdr_fuel: u32 = 0,
    body_fuel: u32 = 0,
    hdr_phys: u32 = 0,
    body_phys: u32 = 0,
    hdr_const_reg: u8 = NO_REG8,
    hdr_const_val: i32 = 0,
    hdr_const_is_u32: bool = false,
    skip_latch_add: bool = false,
    has_fastcall: bool = false,
    refs: [32]BulkAffineRef = @splat(.{}),
    ref_len: u8 = 0,
    cursor_slot: [MAX_HOIST_SLOTS]u8 = @splat(NO_REG8),
    cursor_bytes: [MAX_HOIST_SLOTS]u32 = @splat(0),
};

pub const LoopPinPlan = struct {
    hdr_pc: usize,
    latch_pc: usize,
    gprs: [6]PinnedGpr = undefined,
    gpr_len: u8 = 0,
    xmms: [12]PinnedXmm = undefined,
    xmm_len: u8 = 0,
    gpr_slot: [256]i8 = @splat(-1),
    xmm_slot: [256]i8 = @splat(-1),
    hoist_kind: HoistKind = .none,
    hoist_reg: u8 = NO_REG8,
    hoist_mut: bool = false,
    hoist2_kind: HoistKind = .none,
    hoist2_reg: u8 = NO_REG8,
    hoist2_mut: bool = false,
    hoists: [MAX_HOIST_SLOTS]HoistSlot = @splat(.{}),
    hoist_len: u8 = 0,
    hoist_slot_map: [256]i8 = @splat(-1),
    cursor_view_slot: [256]i8 = @splat(-1),
    cursor_ptr_slot: [256]i8 = @splat(-1),
    bulk: ?BulkLoopPlan = null,
    dirty_gpr_mask: u16 = 0,
    dirty_xmm_mask: u16 = 0,
    unwashed_nan_mask: u16 = 0,
    uses_cl_shift: bool = false,
    uses_vregs: bool = false,
    // Track non-pinned wide-vector vreg indices written without per-op canon inside loop.
    dirty_vregs: [32]u8 = @splat(NO_REG8),
    dirty_vreg_len: u8 = 0,
    pack_bc: [16]u8 = @splat(NO_REG8),
    pack_vidx: [16]u8 = @splat(NO_REG8),
    pack_tag: [16]u8 = @splat(0),
    pack_len: u8 = 0,
    // Loop-invariant wide-vector bc_regs to verify (tag + VREG_INLINE_BIT) once in preheader.
    inv_vreg_bc: [16]u8 = @splat(NO_REG8),
    inv_vreg_tag: [16]u8 = @splat(0),
    inv_vreg_len: u8 = 0,
    // Unique vreg slot & tag per bc_reg inside straight-line wide-vector loops.
    vreg_slot: [256]u8 = @splat(NO_REG8),
    vreg_tag: [256]u8 = @splat(0),

    pub fn findHoist(self: *const LoopPinPlan, bc_reg: u16) ?u8 {
        if (bc_reg >= 256) return null;
        const s = self.hoist_slot_map[bc_reg];
        if (s < 0) return null;
        return @intCast(s);
    }
    pub fn findCursorView(self: *const LoopPinPlan, bc_reg: u16) ?struct { view_slot: u8, slot_slot: u8, is_rw: bool } {
        if (bc_reg >= 256) return null;
        const vs = self.cursor_view_slot[bc_reg];
        const ss = self.cursor_ptr_slot[bc_reg];
        if (vs < 0 or ss < 0) return null;
        const vu: u8 = @intCast(vs);
        const su: u8 = @intCast(ss);
        return .{ .view_slot = vu, .slot_slot = su, .is_rw = self.hoists[vu].kind == .byte_cursor_view_rw };
    }

    pub fn getGpr(self: *const LoopPinPlan, bc_reg: u16) ?*const PinnedGpr {
        if (bc_reg >= 256) return null;
        const idx = self.gpr_slot[bc_reg];
        if (idx < 0) return null;
        return &self.gprs[@intCast(idx)];
    }
    pub fn getGprMut(self: *LoopPinPlan, bc_reg: u16) ?*PinnedGpr {
        if (bc_reg >= 256) return null;
        const idx = self.gpr_slot[bc_reg];
        if (idx < 0) return null;
        return &self.gprs[@intCast(idx)];
    }
    pub fn getXmm(self: *const LoopPinPlan, bc_reg: u16) ?*const PinnedXmm {
        if (bc_reg >= 256) return null;
        const idx = self.xmm_slot[bc_reg];
        if (idx < 0) return null;
        return &self.xmms[@intCast(idx)];
    }
    pub fn getXmmMut(self: *LoopPinPlan, bc_reg: u16) ?*PinnedXmm {
        if (bc_reg >= 256) return null;
        const idx = self.xmm_slot[bc_reg];
        if (idx < 0) return null;
        return &self.xmms[@intCast(idx)];
    }
    pub fn markDirtyGpr(self: *LoopPinPlan, bc_reg: u16) void {
        if (self.getGprMut(bc_reg)) |g| {
            g.dirty = true;
            self.dirty_gpr_mask |= (@as(u16, 1) << @intCast(g.phys));
        }
    }
    pub fn markDirtyXmm(self: *LoopPinPlan, bc_reg: u16, may_produce_nan: bool) void {
        if (self.getXmmMut(bc_reg)) |x| {
            x.dirty = true;
            const bit = @as(u16, 1) << @intCast(x.phys);
            self.dirty_xmm_mask |= bit;
            if (may_produce_nan) { x.unwashed = true; self.unwashed_nan_mask |= bit; }
        }
    }
    pub fn markDirtyVreg(self: *LoopPinPlan, v_idx: u8) void {
        if (v_idx == NO_REG8) return;
        var i: usize = 0;
        while (i < self.dirty_vreg_len) : (i += 1) {
            if (self.dirty_vregs[i] == v_idx) return;
        }
        if (self.dirty_vreg_len < self.dirty_vregs.len) {
            self.dirty_vregs[self.dirty_vreg_len] = v_idx;
            self.dirty_vreg_len += 1;
        }
    }
    pub fn recordPack(self: *LoopPinPlan, bc_reg: u8, v_idx: u8, tag: u8) void {
        var i: usize = 0;
        while (i < self.pack_len) : (i += 1) {
            if (self.pack_bc[i] == bc_reg) {
                self.pack_vidx[i] = v_idx;
                self.pack_tag[i] = tag;
                return;
            }
        }
        if (self.pack_len < self.pack_bc.len) {
            self.pack_bc[self.pack_len] = bc_reg;
            self.pack_vidx[self.pack_len] = v_idx;
            self.pack_tag[self.pack_len] = tag;
            self.pack_len += 1;
        }
    }
    pub fn snapshotFlushPlan(self: *const LoopPinPlan) FlushPlan {
        return .{
            .gprs = self.gprs,
            .gpr_len = self.gpr_len,
            .xmms = self.xmms,
            .xmm_len = self.xmm_len,
            .dirty_gpr_mask = self.dirty_gpr_mask,
            .dirty_xmm_mask = self.dirty_xmm_mask,
            .xmm_unwashed_nan_mask = self.unwashed_nan_mask,
            .has_vregs_base_r10 = (self.hoist_kind == .vregs_base),
            .dirty_vregs = self.dirty_vregs,
            .dirty_vreg_len = self.dirty_vreg_len,
            .pack_bc = self.pack_bc,
            .pack_vidx = self.pack_vidx,
            .pack_tag = self.pack_tag,
            .pack_len = self.pack_len,
        };
    }
    pub fn scratchGpr(self: *const LoopPinPlan, fallback_idx: u8) u8 {
        if (self.hoist_kind == .none) return if (fallback_idx == 0) R_R10 else R_R11;
        // Pick an unpinned GPR from LOOP_GPR_POOL if available.
        var taken: u16 = 0;
        var i: usize = 0;
        while (i < self.gpr_len) : (i += 1) taken |= (@as(u16, 1) << @intCast(self.gprs[i].phys));
        if (self.uses_cl_shift) taken |= (@as(u16, 1) << R_CL_SCRATCH);
        var found: u8 = 0;
        for (LOOP_GPR_POOL) |p| {
            if ((taken & (@as(u16, 1) << @intCast(p))) == 0) {
                if (found == fallback_idx) return p;
                found += 1;
            }
        }
        return R_R9; // caller must verify hasFreeScratchGpr when hoist_kind != .none!
    }
    pub fn freeScratchGprCount(self: *const LoopPinPlan) usize {
        if (self.hoist_kind == .none) return 2;
        var taken: u16 = 0;
        var i: usize = 0;
        while (i < self.gpr_len) : (i += 1) taken |= (@as(u16, 1) << @intCast(self.gprs[i].phys));
        if (self.uses_cl_shift) taken |= (@as(u16, 1) << R_CL_SCRATCH);
        var free_cnt: usize = 0;
        for (LOOP_GPR_POOL) |p| {
            if ((taken & (@as(u16, 1) << @intCast(p))) == 0) free_cnt += 1;
        }
        return free_cnt;
    }
};

pub inline fn hoistMatchesArray(hk: HoistKind) ?HoistKind {
    return switch (hk) {
        .arr_i32, .arr_or_scratch_i32, .scratch_i32 => .arr_or_scratch_i32,
        .arr_f64, .arr_or_scratch_f64, .scratch_f64 => .arr_or_scratch_f64,
        .arr_or_scratch_f32, .scratch_f32 => .arr_or_scratch_f32,
        .arr_bool, .arr_or_scratch_bool, .scratch_bool => .arr_or_scratch_bool,
        else => null,
    };
}
pub inline fn hoistMatchesScratch(hk: HoistKind) ?HoistKind {
    return switch (hk) {
        .scratch_f32, .arr_or_scratch_f32 => .scratch_f32,
        .scratch_i32, .arr_or_scratch_i32, .arr_i32 => .scratch_i32,
        .scratch_f64, .arr_or_scratch_f64, .arr_f64 => .scratch_f64,
        .scratch_u8 => .scratch_u8,
        .scratch_bool, .arr_or_scratch_bool, .arr_bool => .scratch_bool,
        else => null,
    };
}
pub inline fn isHoistScratchDirect(hk: HoistKind) bool {
    return hk == .scratch_f32 or hk == .scratch_i32 or hk == .scratch_f64 or hk == .scratch_u8 or hk == .scratch_bool;
}

pub fn isLoopBodyOpSupported(f: *const bc.VerifiedFunction, pc: usize, ins: Inst8) bool {
    const opc = ins.op;
    return switch (opc) {
        @intFromEnum(Op.nop), @intFromEnum(Op.fuel), regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS,
        regtypes.OP_CONST_BOOL_SS, regtypes.OP_CONST_F32_SS, regtypes.OP_CONST_F64_SS, regtypes.OP_MOV_SS,
        regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS, regtypes.OP_NEG_I32_SS,
        regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS, regtypes.OP_MUL_I32_IMM_SS, regtypes.OP_BIT_AND_I32_SS,
        regtypes.OP_BIT_OR_I32_SS, regtypes.OP_BIT_XOR_I32_SS, regtypes.OP_SHL_I32_SS, regtypes.OP_SHR_I32_SS,
        regtypes.OP_USHR_I32_SS, regtypes.OP_BOOL_NOT_SS, regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS,
        regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS, regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS,
        regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS, regtypes.OP_NEG_F64_SS, regtypes.OP_LT_F64_SS,
        regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS, regtypes.OP_ADD_F32_SS,
        regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS, regtypes.OP_FMUL_FADD_F64_SS,
        regtypes.OP_FMUL_FSUB_F64_SS, regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS,
        regtypes.OP_SUPER_ADD_I32_IMM_SS, regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS, regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS,
        regtypes.OP_SUPER_ARITH2_SS, regtypes.OP_MACRO_ARITH_I32_SS, regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS,
        @intFromEnum(Op.super_for_inc_lt_backedge), regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS, @intFromEnum(Op.macro_branch_loop), @intFromEnum(Op.br),
        @intFromEnum(Op.cond_br), regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST,
        regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_BR_IF_NE_I32_FAST, regtypes.OP_FUEL_BR_IF_LT_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
        regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_BR_IF_LE_U32_FAST, regtypes.OP_FUEL_BR_IF_LT_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_U32_FAST, regtypes.OP_BR_IF_LT_F64_SS, regtypes.OP_BR_IF_NLT_F64_SS,
        regtypes.OP_FUEL_BR_IF_LT_F64_SS, regtypes.OP_FUEL_BR_IF_NLT_F64_SS, regtypes.OP_BR_IF_LE_F64_SS,
        regtypes.OP_BR_IF_NLE_F64_SS, regtypes.OP_FUEL_BR_IF_LE_F64_SS, regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
        regtypes.OP_BR_IF_LT_F32_SS, regtypes.OP_BR_IF_NLT_F32_SS, regtypes.OP_FUEL_BR_IF_LT_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F32_SS, regtypes.OP_BR_IF_LE_F32_SS, regtypes.OP_BR_IF_NLE_F32_SS,
        regtypes.OP_FUEL_BR_IF_LE_F32_SS, regtypes.OP_FUEL_BR_IF_NLE_F32_SS, @intFromEnum(Op.super_br_if_lt_i32),
        regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS,
        regtypes.OP_ARRAY_GET_PACKED_REF_IC, regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS,
        regtypes.OP_ARRAY_SET_BOOL_IC_SS, regtypes.OP_ARRAY_SWAP_I32_IC, regtypes.OP_SCRATCH_GET_SS,
        regtypes.OP_SCRATCH_SET_SS, regtypes.OP_CONV_I32_TO_U32_SS, regtypes.OP_FIELD_GET_COMPACT_SCALAR,
        regtypes.OP_FIELD_GET_COMPACT_REF, regtypes.OP_FIELD_SET_COMPACT_SCALAR, regtypes.OP_ARRAY_GET_IC,
        regtypes.OP_ARRAY_SET_IC, @intFromEnum(Op.mov), @intFromEnum(Op.array_len), @intFromEnum(Op.super_br_if_eq_imm),
        => true,
        @intFromEnum(Op.int_wrap) => blk: {
            break :blk switch (ins.imm32) {
                8, -8, 16, -16, 32, -32 => true,
                else => false,
            };
        },
        regtypes.OP_WARM_PURE_SIDECAR => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            break :blk switch (s16.op) {
                @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor), @intFromEnum(Op.bit_not),
                @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32),
                => true,
                @intFromEnum(Op.int_wrap) => switch (s16.imm32) {
                    8, -8, 16, -16, 32, -32 => true,
                    else => false,
                },
                @intFromEnum(Op.math_binary) => (@as(u32, @bitCast(s16.imm32)) == @intFromEnum(bc.MathBinaryOp.imul)),
                else => false,
            };
        },
        regtypes.OP_COLD_SIDECAR => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            break :blk switch (s16.op) {
                @intFromEnum(Op.neg_f32), @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32),
                @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64) => true,
                else => false,
            };
        },
        @intFromEnum(Op.super_field_get_ic_arith) => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            const has_imm = ((s16.extra >> 24) & 1) != 0;
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
            break :blk !has_imm and switch (ak) {
                .add_f64, .sub_f64, .mul_f64, .add_i32, .sub_i32, .mul_i32 => true,
                else => false,
            };
        },
        @intFromEnum(Op.scratch_span_get) => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
            break :blk (s16.extra & super_mod.SCRATCH_GET_EXTRA_FUSED_IDX) == 0 and (!const_idx or s16.imm32 >= 0);
        },
        @intFromEnum(Op.scratch_span_set) => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            break :blk s16.extra == 0 or s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT or s16.extra == super_mod.SCRATCH_SET_EXTRA_FUSED_IDX;
        },
        regtypes.OP_FASTCALL_BUILTIN => blk: {
            const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
            break :blk switch (fc_id) {
                @intFromEnum(regtypes.FastCallId.math_sqrt), @intFromEnum(regtypes.FastCallId.math_abs),
                @intFromEnum(regtypes.FastCallId.math_clz32), @intFromEnum(regtypes.FastCallId.math_fround),
                => ins.b >= 1,
                @intFromEnum(regtypes.FastCallId.math_imul), @intFromEnum(regtypes.FastCallId.math_min),
                @intFromEnum(regtypes.FastCallId.math_max), @intFromEnum(regtypes.FastCallId.vec2f),
                @intFromEnum(regtypes.FastCallId.vec_add), @intFromEnum(regtypes.FastCallId.vec_sub),
                @intFromEnum(regtypes.FastCallId.vec_mul), @intFromEnum(regtypes.FastCallId.vec_scale),
                => ins.b >= 2,
                @intFromEnum(regtypes.FastCallId.vec_clamp) => ins.b >= 3,
                else => false,
            };
        },
        @intFromEnum(Op.byte_op) => blk: {
            const bm = rt_mod.binary_codec;
            const s16 = f.predecoded.fused_stream[pc];
            const bop: u16 = @truncate(@as(u32, @bitCast(s16.imm32)));
            break :blk switch (bop) {
                bm.BYTE_OP_READ_U8, bm.BYTE_OP_READ_I8, bm.BYTE_OP_READ_U16_LE, bm.BYTE_OP_READ_U16_BE,
                bm.BYTE_OP_READ_I16_LE, bm.BYTE_OP_READ_I16_BE, bm.BYTE_OP_READ_I32_LE, bm.BYTE_OP_READ_I32_BE,
                bm.BYTE_OP_READ_U32_LE, bm.BYTE_OP_READ_U32_BE, bm.BYTE_OP_READ_F32_LE, bm.BYTE_OP_READ_F32_BE,
                => true,
                bm.BYTE_OP_WRITE_U8, bm.BYTE_OP_WRITE_I8, bm.BYTE_OP_WRITE_U16_LE, bm.BYTE_OP_WRITE_U16_BE,
                bm.BYTE_OP_WRITE_I16_LE, bm.BYTE_OP_WRITE_I16_BE, bm.BYTE_OP_WRITE_I32_LE, bm.BYTE_OP_WRITE_I32_BE,
                bm.BYTE_OP_WRITE_U32_LE, bm.BYTE_OP_WRITE_U32_BE, bm.BYTE_OP_WRITE_F32_LE, bm.BYTE_OP_WRITE_F32_BE,
                => s16.b != 0xFFFF,
                else => false,
            };
        },
        @intFromEnum(Op.str_view_byte_at), @intFromEnum(Op.array_push), @intFromEnum(Op.const_null),
        => true,
        @intFromEnum(Op.vec_field_get) => blk: {
            const imm_u: u32 = @bitCast(ins.imm32);
            break :blk ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) != 0 and ins.b <= 3) or
                (imm_u == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b <= 1);
        },
        @intFromEnum(Op.vec_op) => blk: {
            const op_u: u32 = @bitCast(ins.imm32);
            const base_op: u8 = @truncate(op_u & 0xFF);
            const vkind: u8 = @truncate((op_u >> 8) & 0xFF);
            if ((op_u & regtypes.VEC_IMM_VREG_PACKED) == 0) {
                break :blk (base_op == rt_mod.vec_math.VEC_OP_VEC2F and ins.b >= 2) or
                    (vkind == rt_mod.vec_math.VEC_KIND_VEC2F and
                    ((ins.b >= 2 and (base_op == rt_mod.vec_math.VEC_OP_ADD or base_op == rt_mod.vec_math.VEC_OP_SUB or base_op == rt_mod.vec_math.VEC_OP_MUL or base_op == rt_mod.vec_math.VEC_OP_SCALE)) or
                    (ins.b >= 3 and base_op == rt_mod.vec_math.VEC_OP_CLAMP)));
            }
            const extra = f.predecoded.fused_stream[pc].extra;
            const dv: u8 = @truncate(extra);
            const a0v: u8 = @truncate(extra >> 8);
            const a1v: u8 = @truncate(extra >> 16);
            const a2v: u8 = @truncate(extra >> 24);
            if (dv == NO_REG8) break :blk false;
            break :blk switch (base_op) {
                rt_mod.vec_math.VEC_OP_ADD, rt_mod.vec_math.VEC_OP_SUB, rt_mod.vec_math.VEC_OP_MUL => (vkind == rt_mod.vec_math.VEC_KIND_VEC3F or vkind == rt_mod.vec_math.VEC_KIND_VEC4F) and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8,
                rt_mod.vec_math.VEC_OP_VEC3F => ins.b >= 3,
                rt_mod.vec_math.VEC_OP_VEC4F => ins.b >= 4,
                rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 => ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and dv != a0v and dv != a1v,
                rt_mod.vec_math.VEC_OP_MAT4F_TRS => ins.b >= 3 and a0v != NO_REG8 and a1v != NO_REG8 and a2v != NO_REG8 and
                    (@as(u16, dv) + 4 <= a0v or @as(u16, dv) >= @as(u16, a0v) + 1) and
                    (@as(u16, dv) + 4 <= a1v or @as(u16, dv) >= @as(u16, a1v) + 1) and
                    (@as(u16, dv) + 4 <= a2v or @as(u16, dv) >= @as(u16, a2v) + 1),
                rt_mod.vec_math.VEC_OP_MAT4_MUL => ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                    (@as(u16, dv) + 4 <= a0v or dv >= @as(u16, a0v) + 4) and
                    (@as(u16, dv) + 4 <= a1v or dv >= @as(u16, a1v) + 4),
                rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                    (dv < a0v or @as(u16, dv) >= @as(u16, a0v) + 4),
                else => false,
            };
        },
        regtypes.OP_VEC_MOV => blk: {
            const dv: u16 = @truncate(@as(u32, @bitCast(ins.imm32)));
            break :blk dv != reg_file_mod.NO_VREG and dv < 255;
        },
        @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
            break :blk switch (kind) {
                .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32, .lt_f32, .le_f32, .gt_f32, .ge_f32 => true,
                .lt_f64, .le_f64, .gt_f64, .ge_f64 => (s16.extra & regtypes.CMP_EXTRA_STATIC_F64) != 0,
                else => false,
            };
        },
        @intFromEnum(Op.math_unary) => blk: {
            const mop: u32 = @bitCast(f.predecoded.fused_stream[pc].imm32);
            break :blk mop == @intFromEnum(bc.MathUnaryOp.sqrt) or mop == @intFromEnum(bc.MathUnaryOp.abs) or mop == @intFromEnum(bc.MathUnaryOp.clz32);
        },
        @intFromEnum(Op.math_binary) => (@as(u32, @bitCast(f.predecoded.fused_stream[pc].imm32)) == @intFromEnum(bc.MathBinaryOp.imul)),
        @intFromEnum(Op.conv_scalar) => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
            break :blk switch (conv) {
                .checked_to_f64, .checked_to_f32, .checked_to_i32, .checked_to_u32, .wrap_to_i8, .wrap_to_i16,
                .wrap_to_i32, .wrap_to_u8, .wrap_to_u16, .wrap_to_u32, .bits_f32_to_u32, .bits_u32_to_f32,
                .bits_f32_to_i32, .bits_i32_to_f32,
                => true,
                else => false,
            };
        },
        else => false,
    };
}

pub fn findInnermostLoops(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ![]NaturalLoop {
    const ops = f.predecoded.inst8_stream;
    var loops: std.ArrayList(NaturalLoop) = .empty;
    errdefer loops.deinit(alloc);

    // 1. Collect all raw backward edges hdr <= latch.
    var raw: std.ArrayList(NaturalLoop) = .empty;
    defer raw.deinit(alloc);
    for (ops, 0..) |ins, pc| {
        if (inst8BranchTarget(f, pc, ins)) |info| {
            if (info.tgt) |t| {
                if (t <= pc and pc < ops.len) {
                    try raw.append(alloc, .{ .hdr_pc = t, .latch_pc = pc });
                }
            }
        }
    }
    if (raw.items.len == 0) return loops.toOwnedSlice(alloc);

    // 2. Keep innermost loops that are single-entry, non-overlapping, handler-free, and op-eligible.
    for (raw.items, 0..) |cand, ci| {
        var has_nested = false;
        for (raw.items, 0..) |other, oi| {
            if (oi == ci) continue;
            if (other.hdr_pc >= cand.hdr_pc and other.latch_pc <= cand.latch_pc and
                (other.hdr_pc > cand.hdr_pc or other.latch_pc < cand.latch_pc))
            {
                has_nested = true;
                break;
            }
        }
        if (has_nested) continue;
        // Skip overlaps with already accepted loops.
        var overlaps = false;
        for (loops.items) |acc| {
            if (cand.hdr_pc <= acc.latch_pc and cand.latch_pc >= acc.hdr_pc) { overlaps = true; break; }
        }
        if (overlaps) continue;
        // Reject loops containing exception handlers.
        var has_handler = false;
        for (f.predecoded.fused_handlers) |h| {
            if (h.handler_pc >= cand.hdr_pc and h.handler_pc <= cand.latch_pc) { has_handler = true; break; }
        }
        if (has_handler) continue;
        // Reject external jumps into the middle (hdr_pc .. latch_pc].
        var multi_entry = false;
        for (ops, 0..) |ins, pc| {
            if (pc >= cand.hdr_pc and pc <= cand.latch_pc) continue;
            if (inst8BranchTarget(f, pc, ins)) |info| {
                if (info.tgt) |t| {
                    if (t > cand.hdr_pc and t <= cand.latch_pc) multi_entry = true;
                }
                if (info.exit_pc) |epc| {
                    if (epc > cand.hdr_pc and epc <= cand.latch_pc) multi_entry = true;
                }
            }
            if (multi_entry) break;
        }
        if (multi_entry) continue;
        // Verify all loop-body ops are supported in our pinned loop emitter.
        var all_ok = true;
        var lpc = cand.hdr_pc;
        while (lpc <= cand.latch_pc) : (lpc += 1) {
            if (!isLoopBodyOpSupported(f, lpc, ops[lpc])) {
                all_ok = false;
                break;
            }
        }
        if (!all_ok) continue;
        try loops.append(alloc, cand);
    }
    return loops.toOwnedSlice(alloc);
}

pub fn buildLoopPinPlan(f: *const bc.VerifiedFunction, loop: NaturalLoop, is_tgt: []const bool) ?LoopPinPlan {
    const ops = f.predecoded.inst8_stream;
    var plan = LoopPinPlan{ .hdr_pc = loop.hdr_pc, .latch_pc = loop.latch_pc };
    var kinds: [256]PinKind = @splat(.none);
    var freq: [256]u32 = @splat(0);
    var written: [256]bool = @splat(false);
    var live_in: [256]bool = @splat(false);
    var arr_freq: [256]u32 = @splat(0);
    var arr_kind: [256]HoistKind = @splat(.none);
    var arr_mut: [256]bool = @splat(false);
    var cursor_freq: [256]u32 = @splat(0);
    var cursor_mut: [256]bool = @splat(false);
    var local_scratch_ek: [256]u8 = @splat(0xFF);
    const mergeScratchEk = struct {
        fn merge(tbl: *[256]u8, r: usize, ek: u8) void {
            if (r >= 256) return;
            if (tbl[r] == 0xFF) {
                tbl[r] = ek;
            } else if (tbl[r] != ek) tbl[r] = 0xFE;
        }
    }.merge;
    const intScratchHoistKind = struct {
        fn get(ek: u8) ?HoistKind {
            return switch (ek) {
                values.SCRATCH_ELEM_U8 => .scratch_u8,
                values.SCRATCH_ELEM_I32 => .scratch_i32,
                values.SCRATCH_ELEM_BOOL => .scratch_bool,
                else => null,
            };
        }
    }.get;
    for (f.predecoded.fused_stream) |s| {
        if (s.dst >= 256 or s.dst < f.param_count) continue;
        if (s.op == @intFromEnum(Op.scratch_alloc_span) or s.op == @intFromEnum(Op.scratch_alloc_read_span)) {
            mergeScratchEk(&local_scratch_ek, s.dst, @truncate(s.b));
        } else switch (s.op) {
            @intFromEnum(Op.scratch_span_set), @intFromEnum(Op.array_set), @intFromEnum(Op.field_set),
            @intFromEnum(Op.env_set), @intFromEnum(Op.global_set), @intFromEnum(Op.br), @intFromEnum(Op.cond_br),
            @intFromEnum(Op.fuel), @intFromEnum(Op.ret), @intFromEnum(Op.scratch_rewind), @intFromEnum(Op.throw_exc),
            @intFromEnum(Op.console_log), @intFromEnum(Op.guard_fn_id), @intFromEnum(Op.guard_shape),
            @intFromEnum(Op.macro_branch_loop), @intFromEnum(Op.super_br_if_cmp_i32),
            @intFromEnum(Op.super_fuel_br_if_cmp), @intFromEnum(Op.super_br_if_eq_imm), @intFromEnum(Op.scratch_write),
            @intFromEnum(Op.map_set), @intFromEnum(Op.set_add),
            => {},
            else => local_scratch_ek[s.dst] = 0xFE,
        }
    }
    // Also infer element kinds for parameter ScratchSpans (Bug 1C) from unambiguous writes in unfused_stream.
    {
        var last_def_ek: [256]u8 = @splat(0xFF);
        for (f.predecoded.unfused_stream) |u| {
            const uop: Op = @enumFromInt(u.op);
            switch (uop) {
                .br, .cond_br, .ret, .throw_exc => {
                    @memset(&last_def_ek, 0xFF);
                },
                .int_wrap => if (u.dst < 256) {
                    last_def_ek[u.dst] = switch (u.imm32) {
                        -8 => values.SCRATCH_ELEM_U8,
                        8 => values.SCRATCH_ELEM_I8,
                        -16 => values.SCRATCH_ELEM_U16,
                        16 => values.SCRATCH_ELEM_I16,
                        else => 0xFF,
                    };
                },
                .const_bool => if (u.dst < 256) { last_def_ek[u.dst] = values.SCRATCH_ELEM_BOOL; },
                .const_f32, .add_f32, .sub_f32, .mul_f32, .div_f32, .neg_f32, .f32_round => if (u.dst < 256) {
                    last_def_ek[u.dst] = values.SCRATCH_ELEM_F32;
                },
                .const_f64, .add_f64, .sub_f64, .mul_f64, .div_f64, .neg_f64 => if (u.dst < 256) {
                    last_def_ek[u.dst] = values.SCRATCH_ELEM_F64;
                },
                .scratch_span_set => if (u.a < f.param_count and u.a < 256 and u.dst < 256) {
                    const dek = last_def_ek[u.dst];
                    if (dek != 0xFF) mergeScratchEk(&local_scratch_ek, u.a, dek);
                },
                else => { if (u.dst < 256) last_def_ek[u.dst] = 0xFF; },
            }
        }
    }

    const staticScalarKind = struct {
        fn get(func: *const bc.VerifiedFunction, r: u16) PinKind {
            if (r >= 256 or r < func.param_count or r >= func.predecoded.entry_tags.len) return .none;
            if (!func.predecoded.is_static_scalar.isSet(r)) return .none;
            return switch (func.predecoded.entry_tags[r]) {
                .i32 => .i32,
                .u32 => .u32,
                .f32 => .f32,
                .f64 => .f64,
                .bool => .bool_v,
                else => .none,
            };
        }
    }.get;
    const markKind = struct {
        fn set(ks: *[256]PinKind, fq: *[256]u32, r: usize, k: PinKind) void {
            if (r >= 256) return;
            fq[r] +|= 1;
            if (ks[r] == .none) {
                ks[r] = k;
            } else if (ks[r] != k) ks[r] = .conflict;
        }
    }.set;
    // Live straight-line vreg slot/tag tracking for Pass 1 (while `plan.vreg_slot`/`plan.vreg_tag`
    // keep the loop-ENTRY slot/tag so `emitPinnedLoop` starts with the right source slot even if
    // a register like r50 is overwritten with a different vector type later in the loop!).
    var live_vslot: [256]u8 = @splat(NO_REG8);
    var live_vtag: [256]u8 = @splat(0);

    const markArr = struct {
        fn set(af: *[256]u32, ak: *[256]HoistKind, am: *[256]bool, r: usize, k: HoistKind, is_mut: bool) void {
            if (r >= 256) return;
            af[r] +|= 1;
            if (is_mut) am[r] = true;
            if (ak[r] == .none) { ak[r] = k; } else if (ak[r] != k) { ak[r] = .vregs_base; af[r] = 0; }
        }
    }.set;

    var pc = loop.hdr_pc;
    while (pc <= loop.latch_pc) : (pc += 1) {
        const ins = ops[pc];
        const s16 = f.predecoded.fused_stream[pc];
        switch (ins.op) {
            @intFromEnum(Op.nop), @intFromEnum(Op.fuel), @intFromEnum(Op.br) => {},
            regtypes.OP_CONST_I32_SS => { markKind(&kinds, &freq, ins.dst, .i32); written[ins.dst] = true; },
            regtypes.OP_CONST_U32_SS => { markKind(&kinds, &freq, ins.dst, .u32); written[ins.dst] = true; },
            regtypes.OP_CONST_BOOL_SS => { markKind(&kinds, &freq, ins.dst, .bool_v); written[ins.dst] = true; },
            regtypes.OP_CONST_F32_SS => { markKind(&kinds, &freq, ins.dst, .f32); written[ins.dst] = true; },
            regtypes.OP_CONST_F64_SS => { markKind(&kinds, &freq, ins.dst, .f64); written[ins.dst] = true; },
            regtypes.OP_MOV_SS => {
                // Propagate only if source kind is known/consistent (consulting static entry_tags); otherwise conflict.
                var sk = kinds[ins.a];
                if (sk == .none) sk = staticScalarKind(f, ins.a);
                var dk = kinds[ins.dst];
                if (dk == .none) dk = staticScalarKind(f, ins.dst);
                const k = if (sk != .none and sk != .conflict) sk else dk;
                if (k == .none or k == .conflict) {
                    kinds[ins.a] = .conflict; kinds[ins.dst] = .conflict;
                } else markKind(&kinds, &freq, ins.a, k); markKind(&kinds, &freq, ins.dst, k);
                written[ins.dst] = true;
            },
            regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS,
            regtypes.OP_BIT_AND_I32_SS, regtypes.OP_BIT_OR_I32_SS, regtypes.OP_BIT_XOR_I32_SS => {
                markKind(&kinds, &freq, ins.a, .i32); markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .i32); written[ins.dst] = true;
            },
            regtypes.OP_SHL_I32_SS, regtypes.OP_SHR_I32_SS, regtypes.OP_USHR_I32_SS => {
                plan.uses_cl_shift = true;
                markKind(&kinds, &freq, ins.a, .i32); markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .i32); written[ins.dst] = true;
            },
            regtypes.OP_NEG_I32_SS, regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS, regtypes.OP_MUL_I32_IMM_SS,
            regtypes.OP_SUPER_ADD_I32_IMM_SS, regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => {
                const is_u32_out = (s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0;
                const ak_in: PinKind = if (kinds[ins.a] == .u32 or (kinds[ins.a] == .none and staticScalarKind(f, ins.a) == .u32)) .u32 else .i32;
                markKind(&kinds, &freq, ins.a, ak_in); markKind(&kinds, &freq, ins.dst, if (is_u32_out) .u32 else .i32);
                written[ins.dst] = true;
            },
            regtypes.OP_BOOL_NOT_SS => {
                markKind(&kinds, &freq, ins.a, .bool_v); markKind(&kinds, &freq, ins.dst, .bool_v); written[ins.dst] = true;
            },
            @intFromEnum(Op.cond_br) => {
                // cond_br tests 64-bit vals[a] != 0; compatible with bool/i32/u32.
                if (kinds[ins.a] == .none) markKind(&kinds, &freq, ins.a, .bool_v)
                else if (kinds[ins.a].isGpr()) freq[ins.a] +|= 1
                else kinds[ins.a] = .conflict;
            },
            regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
                markKind(&kinds, &freq, ins.a, .i32); markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .bool_v); written[ins.dst] = true;
            },
            regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_BR_IF_NE_I32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
            @intFromEnum(Op.super_br_if_lt_i32) => {
                markKind(&kinds, &freq, ins.a, .i32); markKind(&kinds, &freq, ins.b, .i32);
                if (ins.op == @intFromEnum(Op.super_br_if_lt_i32) and ins.dst != NO_REG8) {
                    kinds[ins.dst] = .conflict; written[ins.dst] = true;
                }
            },
            regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_BR_IF_LE_U32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LE_U32_FAST => {
                markKind(&kinds, &freq, ins.a, .u32); markKind(&kinds, &freq, ins.b, .u32);
            },
            regtypes.OP_SUPER_FOR_INC1_LT_I32_SS => {
                markKind(&kinds, &freq, ins.dst, .i32); markKind(&kinds, &freq, ins.a, .i32); written[ins.dst] = true;
            },
            regtypes.OP_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS => {
                markKind(&kinds, &freq, ins.dst, .i32); markKind(&kinds, &freq, ins.a, .i32);
                markKind(&kinds, &freq, ins.b, .i32); written[ins.dst] = true;
            },
            @intFromEnum(Op.super_for_inc_lt_backedge), regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS => {
                const gk: PinKind = if (((s16.extra >> 30) & 1) != 0) .u32 else .i32;
                const is_sreg = ins.op == @intFromEnum(Op.super_for_inc_lt_backedge) and ((@as(u32, @bitCast(s16.imm32)) & super_mod.STRIDE_REG_BIT) != 0);
                markKind(&kinds, &freq, s16.dst, gk); markKind(&kinds, &freq, s16.a, gk);
                if (is_sreg) markKind(&kinds, &freq, s16.b, gk);
                written[s16.dst] = true;
            },
            regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS => {
                const gk: PinKind = if (((s16.extra >> 30) & 1) != 0) .u32 else .i32;
                markKind(&kinds, &freq, s16.dst, gk); written[s16.dst] = true;
            },
            @intFromEnum(Op.macro_branch_loop) => {
                const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(s16.imm32));
                markKind(&kinds, &freq, s16.a, .i32);
                if (sub != .br_if_lt_imm_i32) markKind(&kinds, &freq, s16.b, .i32);
                if (sub == .fuel_inc_lt_br_i32) written[s16.a] = true;
            },
            regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS => {
                markKind(&kinds, &freq, ins.a, .f64); markKind(&kinds, &freq, ins.b, .f64);
                markKind(&kinds, &freq, ins.dst, .f64); written[ins.dst] = true;
            },
            regtypes.OP_NEG_F64_SS => {
                markKind(&kinds, &freq, ins.a, .f64); markKind(&kinds, &freq, ins.dst, .f64); written[ins.dst] = true;
            },
            regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS => {
                const z_u: u32 = @bitCast(ins.imm32);
                markKind(&kinds, &freq, ins.a, .f64); markKind(&kinds, &freq, ins.b, .f64);
                if ((z_u & 0x200) == 0) markKind(&kinds, &freq, z_u & 0xFF, .f64);
                markKind(&kinds, &freq, ins.dst, .f64); written[ins.dst] = true;
            },
            regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS => {
                markKind(&kinds, &freq, ins.a, .f32); markKind(&kinds, &freq, ins.b, .f32);
                markKind(&kinds, &freq, ins.dst, .f32); written[ins.dst] = true;
            },
            regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => {
                const z_u: u32 = @bitCast(ins.imm32);
                markKind(&kinds, &freq, ins.a, .f32); markKind(&kinds, &freq, ins.b, .f32);
                if ((z_u & 0x200) == 0) markKind(&kinds, &freq, z_u & 0xFF, .f32);
                markKind(&kinds, &freq, ins.dst, .f32); written[ins.dst] = true;
            },
            regtypes.OP_LT_F64_SS, regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS => {
                markKind(&kinds, &freq, ins.a, .f64); markKind(&kinds, &freq, ins.b, .f64);
                markKind(&kinds, &freq, ins.dst, .bool_v); written[ins.dst] = true;
            },
            regtypes.OP_BR_IF_LT_F64_SS, regtypes.OP_BR_IF_NLT_F64_SS, regtypes.OP_FUEL_BR_IF_LT_F64_SS, regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
            regtypes.OP_BR_IF_LE_F64_SS, regtypes.OP_BR_IF_NLE_F64_SS, regtypes.OP_FUEL_BR_IF_LE_F64_SS, regtypes.OP_FUEL_BR_IF_NLE_F64_SS => {
                markKind(&kinds, &freq, ins.a, .f64); markKind(&kinds, &freq, ins.b, .f64);
            },
            regtypes.OP_BR_IF_LT_F32_SS, regtypes.OP_BR_IF_NLT_F32_SS, regtypes.OP_FUEL_BR_IF_LT_F32_SS, regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
            regtypes.OP_BR_IF_LE_F32_SS, regtypes.OP_BR_IF_NLE_F32_SS, regtypes.OP_FUEL_BR_IF_LE_F32_SS, regtypes.OP_FUEL_BR_IF_NLE_F32_SS => {
                markKind(&kinds, &freq, ins.a, .f32); markKind(&kinds, &freq, ins.b, .f32);
            },
            regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra)));
                const k: PinKind = switch (ak) {
                    .add_i32, .sub_i32, .mul_i32 => .i32,
                    .add_f32, .sub_f32, .mul_f32 => .f32,
                    .add_f64, .sub_f64, .mul_f64 => .f64,
                };
                const chk_u32 = (s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0;
                if (k == .i32) {
                    const ak_a: PinKind = if (kinds[s16.a] == .u32 or (kinds[s16.a] == .none and staticScalarKind(f, s16.a) == .u32)) .u32 else .i32;
                    const ak_b: PinKind = if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) .u32 else .i32;
                    markKind(&kinds, &freq, s16.a, ak_a); markKind(&kinds, &freq, s16.b, ak_b);
                    markKind(&kinds, &freq, s16.dst, if (chk_u32) .u32 else .i32);
                } else {
                    if (chk_u32) {
                        kinds[s16.dst] = .conflict;
                    } else markKind(&kinds, &freq, s16.dst, k);
                    markKind(&kinds, &freq, s16.a, k); markKind(&kinds, &freq, s16.b, k);
                }
                written[s16.dst] = true;
            },
            regtypes.OP_SUPER_ARITH2_SS => {
                const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
                const k: PinKind = switch (ak0) {
                    .add_i32, .sub_i32, .mul_i32 => .i32,
                    .add_f32, .sub_f32, .mul_f32 => .f32,
                    .add_f64, .sub_f64, .mul_f64 => .f64,
                };
                markKind(&kinds, &freq, s16.a, k); markKind(&kinds, &freq, s16.b, k);
                markKind(&kinds, &freq, @intCast(s16.imm32), k); markKind(&kinds, &freq, s16.dst, k); written[s16.dst] = true;
            },
            regtypes.OP_MACRO_ARITH_I32_SS => {
                const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub == .shl_add_i32) plan.uses_cl_shift = true;
                markKind(&kinds, &freq, ins.a, .i32); markKind(&kinds, &freq, ins.b, .i32);
                if (sub == .madd_i32 or sub == .msub_i32 or sub == .shl_add_i32 or sub == .clamp_i32) {
                    markKind(&kinds, &freq, bc.unpackMacroRegC(ins.imm32), .i32);
                }
                markKind(&kinds, &freq, ins.dst, .i32); written[ins.dst] = true;
            },
            regtypes.OP_ARRAY_GET_I32_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_i32, false);
                kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.b, .i32); markKind(&kinds, &freq, ins.dst, .i32);
                written[ins.dst] = true;
            },
            regtypes.OP_ARRAY_SET_I32_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_i32, true);
                kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.b, .i32); markKind(&kinds, &freq, ins.dst, .i32);
            },
            regtypes.OP_ARRAY_GET_F64_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_f64, false);
                kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.b, .i32); markKind(&kinds, &freq, ins.dst, .f64);
                written[ins.dst] = true;
            },
            regtypes.OP_ARRAY_SET_F64_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_f64, true);
                kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.b, .i32); markKind(&kinds, &freq, ins.dst, .f64);
            },
            regtypes.OP_ARRAY_GET_BOOL_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_bool, false);
                kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.b, .i32); markKind(&kinds, &freq, ins.dst, .bool_v);
                written[ins.dst] = true;
            },
            regtypes.OP_ARRAY_SET_BOOL_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_bool, true);
                kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.b, .i32); markKind(&kinds, &freq, ins.dst, .bool_v);
            },
            regtypes.OP_ARRAY_GET_PACKED_REF_IC => {
                kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.b, .i32); kinds[ins.dst] = .conflict;
                written[ins.dst] = true;
            },
            regtypes.OP_FIELD_GET_COMPACT_REF => { kinds[ins.a] = .conflict; kinds[ins.dst] = .conflict; written[ins.dst] = true; },
            @intFromEnum(Op.int_wrap) => {
                const dk: PinKind = if (ins.imm32 == -8 or ins.imm32 == -16 or ins.imm32 == -32) .u32 else .i32;
                markKind(&kinds, &freq, ins.a, dk); markKind(&kinds, &freq, ins.dst, dk); written[ins.dst] = true;
            },
            regtypes.OP_FIELD_GET_COMPACT_SCALAR => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tb: u8 = @truncate((imm_u >> 16) & 0x7F);
                kinds[ins.a] = .conflict;
                if (tb == @intFromEnum(ValTag.f64)) {
                    markKind(&kinds, &freq, ins.dst, .f64);
                } else if (tb == @intFromEnum(ValTag.f32)) {
                    markKind(&kinds, &freq, ins.dst, .f32);
                } else if (tb == @intFromEnum(ValTag.i32)) {
                    markKind(&kinds, &freq, ins.dst, .i32);
                } else if (tb == @intFromEnum(ValTag.u32)) {
                    markKind(&kinds, &freq, ins.dst, .u32);
                } else if (tb == @intFromEnum(ValTag.bool)) {
                    markKind(&kinds, &freq, ins.dst, .bool_v);
                } else kinds[ins.dst] = .conflict;
                written[ins.dst] = true;
            },
            regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tb: u8 = @truncate((imm_u >> 16) & 0x7F);
                kinds[ins.a] = .conflict;
                if (tb == @intFromEnum(ValTag.f64)) {
                    markKind(&kinds, &freq, ins.dst, .f64);
                } else if (tb == @intFromEnum(ValTag.f32)) {
                    markKind(&kinds, &freq, ins.dst, .f32);
                } else if (tb == @intFromEnum(ValTag.i32)) {
                    markKind(&kinds, &freq, ins.dst, .i32);
                } else if (tb == @intFromEnum(ValTag.u32)) {
                    markKind(&kinds, &freq, ins.dst, .u32);
                } else if (tb == @intFromEnum(ValTag.bool)) {
                    markKind(&kinds, &freq, ins.dst, .bool_v);
                } else kinds[ins.dst] = .conflict;
            },
            regtypes.OP_CONV_I32_TO_U32_SS => {
                markKind(&kinds, &freq, ins.a, .i32); markKind(&kinds, &freq, ins.dst, .u32); written[ins.dst] = true;
            },
            regtypes.OP_COLD_SIDECAR => {
                switch (s16.op) {
                    @intFromEnum(Op.neg_f32) => {
                        markKind(&kinds, &freq, s16.a, .f32); markKind(&kinds, &freq, s16.dst, .f32); written[s16.dst] = true;
                    },
                    @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                        markKind(&kinds, &freq, s16.a, .f32); markKind(&kinds, &freq, s16.b, .f32);
                        markKind(&kinds, &freq, s16.dst, .bool_v); written[s16.dst] = true;
                    },
                    @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64) => {
                        markKind(&kinds, &freq, s16.a, .f64); markKind(&kinds, &freq, s16.b, .f64);
                        markKind(&kinds, &freq, s16.dst, .bool_v); written[s16.dst] = true;
                    },
                    else => {},
                }
            },
            @intFromEnum(Op.super_field_get_ic_arith) => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
                kinds[s16.a] = .conflict;
                const pk: PinKind = if (ak == .add_f64 or ak == .sub_f64 or ak == .mul_f64) .f64 else .i32;
                markKind(&kinds, &freq, s16.b, pk); markKind(&kinds, &freq, s16.dst, pk); written[s16.dst] = true;
            },
            @intFromEnum(Op.scratch_span_get) => {
                kinds[s16.a] = .conflict;
                const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
                if (!const_idx) {
                    const ik: PinKind = if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) .u32 else .i32;
                    markKind(&kinds, &freq, s16.b, ik);
                }
                written[s16.dst] = true;
            },
            @intFromEnum(Op.scratch_span_set) => {
                kinds[s16.a] = .conflict;
                const ik: PinKind = if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) .u32 else .i32;
                markKind(&kinds, &freq, s16.b, ik);
                if (s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT) arr_freq[s16.a] +|= 1;
            },
            @intFromEnum(Op.vec_field_get) => {
                const imm_u: u32 = @bitCast(ins.imm32);
                if ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) == 0) {
                    kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.dst, .f32); written[ins.dst] = true;
                } else {
                    plan.uses_vregs = true;
                    const vkind: u8 = @truncate(imm_u);
                    const av: u8 = @truncate((imm_u >> 8) & 0xFF);
                    kinds[ins.a] = .conflict;
                    if (plan.vreg_slot[ins.a] == NO_REG8 and !written[ins.a]) plan.vreg_slot[ins.a] = av;
                    if (plan.vreg_tag[ins.a] == 0 and !written[ins.a]) plan.vreg_tag[ins.a] = 17 + vkind;
                    if (live_vslot[ins.a] == NO_REG8) live_vslot[ins.a] = av;
                    if (live_vtag[ins.a] == 0) live_vtag[ins.a] = 17 + vkind;
                    if (!written[ins.a]) {
                        var found_inv = false;
                        var ii: usize = 0;
                        while (ii < plan.inv_vreg_len) : (ii += 1) {
                            if (plan.inv_vreg_bc[ii] == ins.a) { found_inv = true; break; }
                        }
                        if (!found_inv and plan.inv_vreg_len < plan.inv_vreg_bc.len) {
                            plan.inv_vreg_bc[plan.inv_vreg_len] = ins.a;
                            plan.inv_vreg_tag[plan.inv_vreg_len] = 17 + vkind;
                            plan.inv_vreg_len += 1;
                        }
                    }
                    markKind(&kinds, &freq, ins.dst, .f32); written[ins.dst] = true;
                }
            },
            @intFromEnum(Op.vec_op) => {
                const op_u: u32 = @bitCast(ins.imm32);
                const base_op: u8 = @truncate(op_u & 0xFF);
                const vkind: u8 = @truncate((op_u >> 8) & 0xFF);
                if ((op_u & regtypes.VEC_IMM_VREG_PACKED) == 0) {
                    if (base_op == rt_mod.vec_math.VEC_OP_VEC2F) {
                        markKind(&kinds, &freq, ins.a, .f32); markKind(&kinds, &freq, ins.a + 1, .f32);
                    } else if (vkind == rt_mod.vec_math.VEC_KIND_VEC2F) {
                        kinds[ins.a] = .conflict; kinds[ins.a + 1] = .conflict;
                    }
                    kinds[ins.dst] = .conflict; written[ins.dst] = true;
                    continue;
                }
                plan.uses_vregs = true;
                const dv: u8 = @truncate(s16.extra);
                const a0v: u8 = @truncate(s16.extra >> 8);
                const a1v: u8 = @truncate(s16.extra >> 16);
                const a2v: u8 = @truncate(s16.extra >> 24);
                const addInv = struct {
                    fn add(p: *LoopPinPlan, lvs: *[256]u8, lvt: *[256]u8, wr: *const [256]bool, bc_r: u16, tag_v: u8, slot_v: u8) void {
                        if (bc_r >= 256) return;
                        if (lvs[bc_r] == NO_REG8) lvs[bc_r] = slot_v;
                        if (lvt[bc_r] == 0) lvt[bc_r] = tag_v;
                        if (wr[bc_r]) return;
                        if (p.vreg_slot[bc_r] == NO_REG8) p.vreg_slot[bc_r] = slot_v;
                        if (p.vreg_tag[bc_r] == 0) p.vreg_tag[bc_r] = tag_v;
                        var ii: usize = 0;
                        while (ii < p.inv_vreg_len) : (ii += 1) {
                            if (p.inv_vreg_bc[ii] == @as(u8, @intCast(bc_r))) return;
                        }
                        if (p.inv_vreg_len < p.inv_vreg_bc.len) {
                            p.inv_vreg_bc[p.inv_vreg_len] = @intCast(bc_r);
                            p.inv_vreg_tag[p.inv_vreg_len] = tag_v;
                            p.inv_vreg_len += 1;
                        }
                    }
                }.add;
                var dst_vt: u8 = 0;
                switch (base_op) {
                    rt_mod.vec_math.VEC_OP_VEC3F => {
                        markKind(&kinds, &freq, ins.a, .f32); markKind(&kinds, &freq, ins.a + 1, .f32);
                        markKind(&kinds, &freq, ins.a + 2, .f32);
                        plan.markDirtyVreg(dv);
                        dst_vt = @intFromEnum(ValTag.vec3f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    rt_mod.vec_math.VEC_OP_VEC4F => {
                        markKind(&kinds, &freq, ins.a, .f32); markKind(&kinds, &freq, ins.a + 1, .f32);
                        markKind(&kinds, &freq, ins.a + 2, .f32); markKind(&kinds, &freq, ins.a + 3, .f32);
                        plan.markDirtyVreg(dv);
                        dst_vt = @intFromEnum(ValTag.vec4f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    rt_mod.vec_math.VEC_OP_ADD, rt_mod.vec_math.VEC_OP_SUB, rt_mod.vec_math.VEC_OP_MUL => {
                        const t: u8 = if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) @intFromEnum(ValTag.vec3f) else @intFromEnum(ValTag.vec4f);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a, t, a0v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 1, t, a1v);
                        plan.markDirtyVreg(dv);
                        dst_vt = t;
                        plan.recordPack(@intCast(ins.dst), dv, t);
                    },
                    rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 => {
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a, @intFromEnum(ValTag.quatf), a0v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 1, @intFromEnum(ValTag.vec3f), a1v);
                        plan.markDirtyVreg(dv);
                        dst_vt = @intFromEnum(ValTag.vec3f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    rt_mod.vec_math.VEC_OP_MAT4F_TRS => {
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a, @intFromEnum(ValTag.vec3f), a0v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 1, @intFromEnum(ValTag.quatf), a1v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 2, @intFromEnum(ValTag.vec3f), a2v);
                        inline for (0..4) |col| plan.markDirtyVreg(dv + @as(u8, col));
                        dst_vt = @intFromEnum(ValTag.mat4f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    rt_mod.vec_math.VEC_OP_MAT4_MUL => {
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a, @intFromEnum(ValTag.mat4f), a0v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 1, @intFromEnum(ValTag.mat4f), a1v);
                        inline for (0..4) |col| plan.markDirtyVreg(dv + @as(u8, col));
                        dst_vt = @intFromEnum(ValTag.mat4f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => {
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a, @intFromEnum(ValTag.mat4f), a0v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 1, @intFromEnum(ValTag.vec4f), a1v);
                        plan.markDirtyVreg(dv);
                        dst_vt = @intFromEnum(ValTag.vec4f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    else => {},
                }
                kinds[ins.dst] = .conflict;
                live_vslot[ins.dst] = dv;
                live_vtag[ins.dst] = dst_vt;
                written[ins.dst] = true;
            },
            regtypes.OP_VEC_MOV => {
                plan.uses_vregs = true;
                const dv: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                kinds[ins.a] = .conflict; kinds[ins.dst] = .conflict;
                if (!written[ins.a] and plan.vreg_slot[ins.a] == NO_REG8 and ins.a < f.predecoded.vreg_map.len and f.predecoded.vreg_map[ins.a] < 255) {
                    plan.vreg_slot[ins.a] = @intCast(f.predecoded.vreg_map[ins.a]);
                }
                if (live_vslot[ins.a] == NO_REG8 and ins.a < f.predecoded.vreg_map.len and f.predecoded.vreg_map[ins.a] < 255) {
                    live_vslot[ins.a] = @intCast(f.predecoded.vreg_map[ins.a]);
                }
                const src_vt = live_vtag[ins.a];
                if (src_vt == @intFromEnum(ValTag.mat4f)) {
                    inline for (0..4) |k| plan.markDirtyVreg(dv + @as(u8, k));
                } else plan.markDirtyVreg(dv);
                if (src_vt != 0) plan.recordPack(@intCast(ins.dst), dv, src_vt);
                live_vslot[ins.dst] = dv;
                live_vtag[ins.dst] = src_vt;
                written[ins.dst] = true;
            },
            regtypes.OP_WARM_PURE_SIDECAR => {
                switch (s16.op) {
                    @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor) => {
                        const pk: PinKind = if (kinds[s16.a] == .u32 and kinds[s16.b] == .u32) .u32 else .i32;
                        markKind(&kinds, &freq, s16.a, pk); markKind(&kinds, &freq, s16.b, pk);
                        markKind(&kinds, &freq, s16.dst, pk); written[s16.dst] = true;
                    },
                    @intFromEnum(Op.bit_not) => {
                        const pk: PinKind = if (kinds[s16.a] == .u32) .u32 else .i32;
                        markKind(&kinds, &freq, s16.a, pk); markKind(&kinds, &freq, s16.dst, pk); written[s16.dst] = true;
                    },
                    @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32) => {
                        plan.uses_cl_shift = true;
                        markKind(&kinds, &freq, s16.a, .i32); markKind(&kinds, &freq, s16.b, .i32);
                        markKind(&kinds, &freq, s16.dst, .i32); written[s16.dst] = true;
                    },
                    @intFromEnum(Op.int_wrap) => {
                        const dk: PinKind = if (s16.imm32 == -8 or s16.imm32 == -16 or s16.imm32 == -32) .u32 else .i32;
                        markKind(&kinds, &freq, s16.a, dk); markKind(&kinds, &freq, s16.dst, dk); written[s16.dst] = true;
                    },
                    @intFromEnum(Op.math_binary) => {
                        markKind(&kinds, &freq, s16.a, .i32); markKind(&kinds, &freq, s16.b, .i32);
                        markKind(&kinds, &freq, s16.dst, .i32); written[s16.dst] = true;
                    },
                    else => {},
                }
            },
            @intFromEnum(Op.mov) => {
                var sk = kinds[ins.a];
                if (sk == .none) sk = staticScalarKind(f, ins.a);
                if (sk != .none and sk != .conflict and (kinds[ins.dst] == .none or kinds[ins.dst] == sk)) {
                    markKind(&kinds, &freq, ins.a, sk); markKind(&kinds, &freq, ins.dst, sk);
                } else kinds[ins.a] = .conflict; kinds[ins.dst] = .conflict;
                written[ins.dst] = true;
            },
            @intFromEnum(Op.array_len) => {
                kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.dst, .u32); written[ins.dst] = true;
            },
            @intFromEnum(Op.super_br_if_eq_imm) => {
                const is_null = (s16.extra & 1) != 0;
                if (is_null) {
                    kinds[s16.a] = .conflict;
                } else {
                    const is_u32 = (s16.extra & 4) != 0;
                    markKind(&kinds, &freq, s16.a, if (is_u32) .u32 else .i32);
                }
            },
            regtypes.OP_ARRAY_GET_IC => {
                kinds[s16.a] = .conflict;
                const ik: PinKind = if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) .u32 else .i32;
                markKind(&kinds, &freq, s16.b, ik); written[s16.dst] = true;
            },
            regtypes.OP_ARRAY_SET_IC => {
                kinds[s16.a] = .conflict;
                const ik: PinKind = if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) .u32 else .i32;
                markKind(&kinds, &freq, s16.b, ik);
            },
            regtypes.OP_ARRAY_SWAP_I32_IC => {
                kinds[ins.a] = .conflict;
                if (ins.imm32 == 0) {
                    markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_i32, true);
                } else if (ins.imm32 == 1) markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .scratch_i32, true);
                markKind(&kinds, &freq, ins.b, .i32); markKind(&kinds, &freq, ins.dst, .i32);
            },
            regtypes.OP_SCRATCH_GET_SS => {
                kinds[ins.a] = .conflict;
                if (ins.imm32 != 0) {
                    const ik: PinKind = if (ins.imm32 == regtypes.SCRATCH_GET_SS_STATIC_U32_IDX) .u32 else .i32;
                    markKind(&kinds, &freq, ins.b, ik);
                } else kinds[ins.b] = .conflict;
                // Pass 2 below propagates downstream usage of `ins.dst` to `arr_kind[ins.a]`!
                written[ins.dst] = true;
            },
            regtypes.OP_SCRATCH_SET_SS => {
                kinds[ins.a] = .conflict;
                const ik: PinKind = if (kinds[ins.b] == .u32 or (kinds[ins.b] == .none and staticScalarKind(f, ins.b) == .u32)) .u32 else .i32;
                markKind(&kinds, &freq, ins.b, ik);
                const vt_b: u8 = @intCast(ins.imm32);
                if (vt_b == @intFromEnum(ValTag.f32)) {
                    markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .scratch_f32, true);
                    markKind(&kinds, &freq, ins.dst, .f32);
                } else if (vt_b == @intFromEnum(ValTag.f64)) {
                    markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .scratch_f64, true);
                    markKind(&kinds, &freq, ins.dst, .f64);
                } else if (vt_b == @intFromEnum(ValTag.i32) or vt_b == @intFromEnum(ValTag.u32)) {
                    if (intScratchHoistKind(local_scratch_ek[ins.a])) |hk_int| {
                        markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, hk_int, true);
                    } else arr_freq[ins.a] = 0;
                    markKind(&kinds, &freq, ins.dst, if (vt_b == @intFromEnum(ValTag.u32)) .u32 else .i32);
                } else kinds[ins.dst] = .conflict;
            },
            regtypes.OP_FASTCALL_BUILTIN => {
                const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                switch (fc_id) {
                    @intFromEnum(regtypes.FastCallId.math_sqrt), @intFromEnum(regtypes.FastCallId.math_abs),
                    => { markKind(&kinds, &freq, ins.a, .f64); markKind(&kinds, &freq, ins.dst, .f64); },
                    @intFromEnum(regtypes.FastCallId.math_min), @intFromEnum(regtypes.FastCallId.math_max),
                    => {
                        markKind(&kinds, &freq, ins.a, .f64); markKind(&kinds, &freq, ins.a + 1, .f64);
                        markKind(&kinds, &freq, ins.dst, .f64);
                    },
                    @intFromEnum(regtypes.FastCallId.math_imul) => {
                        markKind(&kinds, &freq, ins.a, .i32); markKind(&kinds, &freq, ins.a + 1, .i32);
                        markKind(&kinds, &freq, ins.dst, .i32);
                    },
                    @intFromEnum(regtypes.FastCallId.math_clz32) => {
                        markKind(&kinds, &freq, ins.a, .i32); markKind(&kinds, &freq, ins.dst, .i32);
                    },
                    @intFromEnum(regtypes.FastCallId.math_fround) => {
                        kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.dst, .f32);
                    },
                    @intFromEnum(regtypes.FastCallId.vec2f) => {
                        markKind(&kinds, &freq, ins.a, .f32); markKind(&kinds, &freq, ins.a + 1, .f32);
                        kinds[ins.dst] = .conflict;
                    },
                    @intFromEnum(regtypes.FastCallId.vec_scale) => {
                        kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.a + 1, .f32); kinds[ins.dst] = .conflict;
                    },
                    else => kinds[ins.dst] = .conflict,
                }
                written[ins.dst] = true;
            },
            @intFromEnum(Op.byte_op) => {
                const bm = rt_mod.binary_codec;
                const bop: u16 = @truncate(@as(u32, @bitCast(s16.imm32)));
                const is_write = switch (bop) {
                    bm.BYTE_OP_WRITE_U8, bm.BYTE_OP_WRITE_I8, bm.BYTE_OP_WRITE_U16_LE, bm.BYTE_OP_WRITE_U16_BE,
                    bm.BYTE_OP_WRITE_I16_LE, bm.BYTE_OP_WRITE_I16_BE, bm.BYTE_OP_WRITE_I32_LE, bm.BYTE_OP_WRITE_I32_BE,
                    bm.BYTE_OP_WRITE_U32_LE, bm.BYTE_OP_WRITE_U32_BE, bm.BYTE_OP_WRITE_F32_LE, bm.BYTE_OP_WRITE_F32_BE,
                    => true,
                    else => false,
                };
                if (s16.a < 256) {
                    kinds[s16.a] = .conflict;
                    cursor_freq[s16.a] +|= 1;
                    if (is_write) cursor_mut[s16.a] = true;
                }
                const is_f32 = (bop == bm.BYTE_OP_READ_F32_LE or bop == bm.BYTE_OP_READ_F32_BE or
                    bop == bm.BYTE_OP_WRITE_F32_LE or bop == bm.BYTE_OP_WRITE_F32_BE);
                const is_signed = (bop == bm.BYTE_OP_READ_I8 or bop == bm.BYTE_OP_READ_I16_LE or
                    bop == bm.BYTE_OP_READ_I16_BE or bop == bm.BYTE_OP_READ_I32_LE or bop == bm.BYTE_OP_READ_I32_BE);
                if (is_write) {
                    if (s16.b < 256) {
                        if (is_f32) {
                            markKind(&kinds, &freq, s16.b, .f32);
                        } else if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) {
                            markKind(&kinds, &freq, s16.b, .u32);
                        } else if (kinds[s16.b] == .i32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .i32)) {
                            markKind(&kinds, &freq, s16.b, .i32);
                        } else kinds[s16.b] = .conflict;
                    }
                } else if (s16.dst < 256) {
                    markKind(&kinds, &freq, s16.dst, if (is_f32) .f32 else if (is_signed) .i32 else .u32);
                    written[s16.dst] = true;
                }
            },
            @intFromEnum(Op.str_view_byte_at) => {
                kinds[ins.a] = .conflict; markKind(&kinds, &freq, ins.b, .i32); markKind(&kinds, &freq, ins.dst, .u32);
                written[ins.dst] = true;
            },
            @intFromEnum(Op.const_null) => { kinds[ins.dst] = .conflict; written[ins.dst] = true; },
            @intFromEnum(Op.array_push) => {
                kinds[ins.a] = .conflict; kinds[ins.b] = .conflict;
                if (ins.dst != NO_REG8) { markKind(&kinds, &freq, ins.dst, .u32); written[ins.dst] = true; }
            },
            @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
                const ck: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
                const pk: PinKind = switch (ck) {
                    .lt_i32, .le_i32, .gt_i32, .ge_i32 => .i32,
                    .lt_u32, .le_u32, .gt_u32, .ge_u32 => .u32,
                    .lt_f32, .le_f32, .gt_f32, .ge_f32 => .f32,
                    .lt_f64, .le_f64, .gt_f64, .ge_f64 => .f64,
                    else => .conflict,
                };
                markKind(&kinds, &freq, s16.a, pk); markKind(&kinds, &freq, s16.b, pk);
                if (s16.dst != 0xFFFF) { kinds[s16.dst] = .conflict; written[s16.dst] = true; }
            },
            @intFromEnum(Op.math_unary) => {
                const mop: u32 = @bitCast(s16.imm32);
                if (mop == @intFromEnum(bc.MathUnaryOp.clz32)) {
                    markKind(&kinds, &freq, s16.a, .i32); markKind(&kinds, &freq, s16.dst, .i32);
                } else markKind(&kinds, &freq, s16.a, .f64); markKind(&kinds, &freq, s16.dst, .f64);
                written[s16.dst] = true;
            },
            @intFromEnum(Op.math_binary) => {
                markKind(&kinds, &freq, s16.a, .i32); markKind(&kinds, &freq, s16.b, .i32);
                markKind(&kinds, &freq, s16.dst, .i32); written[s16.dst] = true;
            },
            @intFromEnum(Op.conv_scalar) => {
                const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
                switch (conv) {
                    .checked_to_f64 => markKind(&kinds, &freq, s16.dst, .f64),
                    .checked_to_f32, .bits_u32_to_f32, .bits_i32_to_f32 => markKind(&kinds, &freq, s16.dst, .f32),
                    .checked_to_u32, .wrap_to_u8, .wrap_to_u16, .wrap_to_u32, .bits_f32_to_u32 => markKind(&kinds, &freq, s16.dst, .u32),
                    else => markKind(&kinds, &freq, s16.dst, .i32),
                }
                written[s16.dst] = true;
            },
            else => {
                if (ins.dst != NO_REG8) { kinds[ins.dst] = .conflict; written[ins.dst] = true; }
            },
        }
    }

    // Pass 2: Infer `OP_SCRATCH_GET_SS` / `OP_ARRAY_GET_IC` / `OP_ARRAY_SET_IC` span/array element kinds
    // and back-propagate wide-vector tags across `OP_VEC_MOV` so loop-invariant inputs (qStep/parentTrs/acc)
    // are validated once in the preheader!
    var pc2 = loop.hdr_pc;
    while (pc2 <= loop.latch_pc) : (pc2 += 1) {
        const ins = ops[pc2];
        const s16 = f.predecoded.fused_stream[pc2];
        if (ins.op == regtypes.OP_SCRATCH_GET_SS or ins.op == @intFromEnum(Op.scratch_span_get)) {
            const arr_r: u16 = if (ins.op == regtypes.OP_SCRATCH_GET_SS) ins.a else s16.a;
            const dst_r: u16 = if (ins.op == regtypes.OP_SCRATCH_GET_SS) ins.dst else s16.dst;
            var dk = kinds[dst_r];
            if (dk == .none and ins.op == @intFromEnum(Op.scratch_span_get)) dk = staticScalarKind(f, dst_r);
            if (dk == .f32) { markArr(&arr_freq, &arr_kind, &arr_mut, arr_r, .scratch_f32, false); freq[dst_r] +|= 1; }
            else if (dk == .f64) { markArr(&arr_freq, &arr_kind, &arr_mut, arr_r, .scratch_f64, false); freq[dst_r] +|= 1; }
            else if (dk == .i32 or dk == .u32) {
                if (intScratchHoistKind(local_scratch_ek[arr_r])) |hk_int| markArr(&arr_freq, &arr_kind, &arr_mut, arr_r, hk_int, false);
                freq[dst_r] +|= 1;
            } else if (dk == .bool_v) { markArr(&arr_freq, &arr_kind, &arr_mut, arr_r, .scratch_bool, false); freq[dst_r] +|= 1; }
            else if (dk == .none) kinds[dst_r] = .conflict;
        } else if (ins.op == @intFromEnum(Op.scratch_span_set)) {
            if (s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT) {
                if (intScratchHoistKind(local_scratch_ek[s16.a])) |hk_int| markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, hk_int, true)
                else if (s16.a < 256) arr_mut[s16.a] = true;
            } else {
                var vk = kinds[s16.dst];
                if (vk == .none) vk = staticScalarKind(f, s16.dst);
                if (vk == .f32) markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .scratch_f32, true)
                else if (vk == .f64) markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .scratch_f64, true)
                else if (vk == .i32 or vk == .u32) {
                    if (intScratchHoistKind(local_scratch_ek[s16.a])) |hk_int| markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, hk_int, true);
                } else if (vk == .bool_v) markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .scratch_bool, true);
            }
        } else if (ins.op == regtypes.OP_ARRAY_GET_IC) {
            const dk = kinds[s16.dst];
            if (dk == .f32) { markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_f32, false); freq[s16.dst] +|= 1; }
            else if (dk == .f64) { markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_f64, false); freq[s16.dst] +|= 1; }
            else if (dk == .i32 or dk == .u32) { markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_i32, false); freq[s16.dst] +|= 1; }
            else if (dk == .bool_v) { markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_bool, false); freq[s16.dst] +|= 1; }
            else if (dk == .none) kinds[s16.dst] = .conflict;
        } else if (ins.op == regtypes.OP_ARRAY_SET_IC) {
            var vk = kinds[s16.dst];
            if (vk == .none) vk = staticScalarKind(f, s16.dst);
            if (vk == .f32) markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_f32, true)
            else if (vk == .f64) markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_f64, true)
            else if (vk == .i32 or vk == .u32) markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_i32, true)
            else if (vk == .bool_v) markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_bool, true);
        }
    }
    if (plan.uses_vregs) {
        var bpc = loop.latch_pc;
        while (true) {
            const ins = ops[bpc];
            if (ins.op == regtypes.OP_VEC_MOV) {
                const dv: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                const dvt = live_vtag[ins.dst];
                if (dvt != 0) {
                    if (live_vtag[ins.a] == 0) live_vtag[ins.a] = dvt;
                    var written_before = false;
                    var spc = loop.hdr_pc;
                    while (spc < bpc) : (spc += 1) {
                        if (ops[spc].dst == ins.a) { written_before = true; break; }
                    }
                    if (!written_before) {
                        if (plan.vreg_tag[ins.a] == 0) plan.vreg_tag[ins.a] = dvt;
                        if (plan.vreg_slot[ins.a] == NO_REG8 and ins.a < f.predecoded.vreg_map.len and f.predecoded.vreg_map[ins.a] < 255) {
                            plan.vreg_slot[ins.a] = @intCast(f.predecoded.vreg_map[ins.a]);
                        }
                        var found_inv = false;
                        var ii: usize = 0;
                        while (ii < plan.inv_vreg_len) : (ii += 1) {
                            if (plan.inv_vreg_bc[ii] == ins.a) { found_inv = true; break; }
                        }
                        if (!found_inv and plan.inv_vreg_len < plan.inv_vreg_bc.len) {
                            plan.inv_vreg_bc[plan.inv_vreg_len] = ins.a;
                            plan.inv_vreg_tag[plan.inv_vreg_len] = dvt;
                            plan.inv_vreg_len += 1;
                        }
                    }
                    if (dvt == @intFromEnum(ValTag.mat4f)) {
                        inline for (0..4) |k| plan.markDirtyVreg(dv + @as(u8, k));
                    } else plan.markDirtyVreg(dv);
                    plan.recordPack(@intCast(ins.dst), dv, dvt);
                }
            }
            if (bpc == loop.hdr_pc) break;
            bpc -= 1;
        }
    }

    // Invalidate any hoist candidate written inside the loop.
    for (0..256) |r| {
        if (written[r]) { arr_freq[r] = 0; cursor_freq[r] = 0; }
    }

    // Pick top-8 hoist candidates into `plan.hoists[0..hoist_len]`, backed by `LoopFrameState.hoist_ptrs[8]`/`hoist_lens[8]`.
    // Slot 0 also mirrors into `plan.hoist_*` and stays cached in (%r10 = data_ptr, %r11 = len) when `hoist_len == 1`.
    if (plan.uses_vregs) {
        plan.hoist_kind = .vregs_base;
    } else {
        // First hoist up to 2 ByteCursors (each takes 2 slots: view_ptr/view_len and slot_ptr).
        var cursors_added: usize = 0;
        while (cursors_added < 2 and plan.hoist_len + 2 <= MAX_HOIST_SLOTS) : (cursors_added += 1) {
            var best_cf: u32 = 0;
            var best_cr: i32 = -1;
            for (0..256) |r| {
                if (cursor_freq[r] > best_cf and plan.cursor_view_slot[r] < 0) {
                    best_cf = cursor_freq[r];
                    best_cr = @intCast(r);
                }
            }
            if (best_cr < 0) break;
            const cru: u8 = @intCast(best_cr);
            const vs: u8 = plan.hoist_len;
            const ss: u8 = vs + 1;
            plan.hoists[vs] = .{
                .kind = if (cursor_mut[cru]) .byte_cursor_view_rw else .byte_cursor_view_ro,
                .reg = cru,
                .mut = cursor_mut[cru],
                .freq = best_cf,
                .pair_slot = ss,
            };
            plan.hoists[ss] = .{
                .kind = .byte_cursor_slot,
                .reg = cru,
                .mut = cursor_mut[cru],
                .freq = best_cf,
                .pair_slot = vs,
            };
            plan.cursor_view_slot[cru] = @intCast(vs);
            plan.cursor_ptr_slot[cru] = @intCast(ss);
            plan.hoist_len += 2;
        }
        // Fill remaining hoist slots with top invariant arrays / managed spans / scratch spans.
        while (plan.hoist_len < MAX_HOIST_SLOTS) {
            var best_af: u32 = 0;
            var best_ar: i32 = -1;
            for (0..256) |r| {
                if (plan.hoist_slot_map[r] >= 0) continue;
                if (arr_freq[r] > best_af and arr_kind[r] != .none and arr_kind[r] != .vregs_base) {
                    best_af = arr_freq[r];
                    best_ar = @intCast(r);
                }
            }
            if (best_ar < 0) break;
            const aru: u8 = @intCast(best_ar);
            const slot: u8 = plan.hoist_len;
            plan.hoists[slot] = .{
                .kind = arr_kind[aru],
                .reg = aru,
                .mut = arr_mut[aru],
                .freq = best_af,
            };
            plan.hoist_slot_map[aru] = @intCast(slot);
            plan.hoist_len += 1;
        }
        if (plan.hoist_len >= 1) {
            plan.hoist_kind = plan.hoists[0].kind;
            plan.hoist_reg = plan.hoists[0].reg;
            plan.hoist_mut = plan.hoists[0].mut;
        }
        if (plan.hoist_len >= 2) {
            plan.hoist2_kind = plan.hoists[1].kind;
            plan.hoist2_reg = plan.hoists[1].reg;
            plan.hoist2_mut = plan.hoists[1].mut;
        }
    }
    // Verify OP_MOV_SS / Op.mov kind consistency across the full loop (fix #608 #2).
    var mov_changed = true;
    while (mov_changed) {
        mov_changed = false;
        var mpc = loop.hdr_pc;
        while (mpc <= loop.latch_pc) : (mpc += 1) {
            const mins = ops[mpc];
            if (mins.op == regtypes.OP_MOV_SS or mins.op == @intFromEnum(Op.mov)) {
                if (kinds[mins.a] != kinds[mins.dst] or kinds[mins.a] == .none or kinds[mins.a] == .conflict) {
                    if (kinds[mins.a] != .conflict) { kinds[mins.a] = .conflict; mov_changed = true; }
                    if (kinds[mins.dst] != .conflict) { kinds[mins.dst] = .conflict; mov_changed = true; }
                }
            }
        }
    }

    // Clear any OP_SCRATCH_GET_SS / scratch_span_get / OP_ARRAY_GET_IC dst whose span/arr was NOT selected as hoisted.
    pc2 = loop.hdr_pc;
    while (pc2 <= loop.latch_pc) : (pc2 += 1) {
        const ins = ops[pc2];
        if (ins.op == regtypes.OP_SCRATCH_GET_SS) {
            const ok = if (plan.findHoist(ins.a)) |s| switch (plan.hoists[s].kind) {
                .scratch_f32, .scratch_i32, .scratch_f64, .scratch_u8, .scratch_bool => true,
                else => false,
            } else false;
            if (!ok) kinds[ins.dst] = .conflict;
        } else if (ins.op == @intFromEnum(Op.scratch_span_get)) {
            const s16 = f.predecoded.fused_stream[pc2];
            const ok = if (plan.findHoist(s16.a)) |s| switch (plan.hoists[s].kind) {
                .scratch_f32, .scratch_i32, .scratch_f64, .scratch_u8, .scratch_bool => true,
                else => false,
            } else false;
            if (!ok) kinds[s16.dst] = .conflict;
        } else if (ins.op == regtypes.OP_ARRAY_GET_IC) {
            const s16 = f.predecoded.fused_stream[pc2];
            const ok = if (plan.findHoist(s16.a)) |s| switch (plan.hoists[s].kind) {
                .arr_or_scratch_i32, .arr_or_scratch_f32, .arr_or_scratch_f64, .arr_or_scratch_bool => true,
                else => false,
            } else false;
            if (!ok) kinds[s16.dst] = .conflict;
        }
    }

    // Rank Top-6 GPRs (leaving >= 1 scratch GPR if hoisting uses %r10/%r11).
    const isStaticOk = struct {
        fn check(func: *const bc.VerifiedFunction, r: u8, k: PinKind) bool {
            return r >= func.param_count and
                r < func.predecoded.entry_tags.len and
                func.predecoded.is_static_scalar.isSet(r) and
                func.predecoded.entry_tags[r] == k.toValTag();
        }
    }.check;
    // Conservative live-in detection across loop body (marks any reg read before an unconditional write).
    var li_pc = loop.hdr_pc;
    var li_written: [256]bool = @splat(false);
    while (li_pc <= loop.latch_pc) : (li_pc += 1) {
        if (li_pc != loop.hdr_pc and li_pc < is_tgt.len and is_tgt[li_pc]) @memset(&li_written, false);
        const lins = ops[li_pc];
        const ls16 = f.predecoded.fused_stream[li_pc];
        // Read operands (a, b, and extra/dst when read) before marking dst written.
        const markRead = struct {
            fn m(li: *[256]bool, wr: *const [256]bool, r: u16) void {
                if (r < 256 and !wr[r]) li[r] = true;
            }
        }.m;
        if (lins.op == regtypes.OP_COLD_SIDECAR) {
            markRead(&live_in, &li_written, ls16.a);
            if (ls16.op != @intFromEnum(Op.neg_f32)) markRead(&live_in, &li_written, ls16.b);
        } else if (lins.op == @intFromEnum(Op.scratch_span_get)) {
            markRead(&live_in, &li_written, ls16.a);
            if ((ls16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) == 0) { markRead(&live_in, &li_written, ls16.b); }
        } else if (lins.op == @intFromEnum(Op.scratch_span_set)) {
            markRead(&live_in, &li_written, ls16.a);
            markRead(&live_in, &li_written, ls16.b);
            if (ls16.extra != super_mod.SCRATCH_SET_EXTRA_IMM_INT) markRead(&live_in, &li_written, ls16.dst);
        } else if (lins.op == regtypes.OP_WARM_PURE_SIDECAR) {
            markRead(&live_in, &li_written, ls16.a);
            if (ls16.op != @intFromEnum(Op.bit_not) and ls16.op != @intFromEnum(Op.int_wrap)) {
                markRead(&live_in, &li_written, ls16.b);
            }
        } else if (lins.op == regtypes.OP_FASTCALL_BUILTIN or lins.op == @intFromEnum(Op.vec_op)) {
            var ai: u16 = 0;
            const argc: u16 = if (lins.b <= 4) lins.b else 0;
            while (ai < argc) : (ai += 1) {
                markRead(&live_in, &li_written, @as(u16, lins.a) + ai);
            }
        } else if (lins.op == @intFromEnum(Op.byte_op)) {
            markRead(&live_in, &li_written, ls16.a);
            markRead(&live_in, &li_written, ls16.b);
        } else if (lins.op == @intFromEnum(Op.super_field_get_ic_arith) or
            lins.op == @intFromEnum(Op.super_br_if_cmp_i32) or
            lins.op == @intFromEnum(Op.super_fuel_br_if_cmp) or
            lins.op == @intFromEnum(Op.math_unary) or
            lins.op == @intFromEnum(Op.math_binary) or
            lins.op == @intFromEnum(Op.conv_scalar) or
            lins.op == regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS or
            lins.op == regtypes.OP_SUPER_ARITH2_SS or
            lins.op == regtypes.OP_ARRAY_GET_IC or
            lins.op == regtypes.OP_ARRAY_SET_IC or
            lins.op == @intFromEnum(Op.super_for_inc_lt_backedge))
        {
            markRead(&live_in, &li_written, ls16.a);
            markRead(&live_in, &li_written, ls16.b);
            if (lins.op == regtypes.OP_SUPER_ARITH2_SS) markRead(&live_in, &li_written, @intCast(@as(u32, @bitCast(ls16.imm32)) & 0xFF));
            if (lins.op == regtypes.OP_ARRAY_SET_IC or lins.op == @intFromEnum(Op.super_for_inc_lt_backedge)) markRead(&live_in, &li_written, ls16.dst);
        } else {
            if (lins.op != regtypes.OP_CONST_I32_SS and lins.op != regtypes.OP_CONST_U32_SS and
                lins.op != regtypes.OP_CONST_BOOL_SS and lins.op != regtypes.OP_CONST_F32_SS and
                lins.op != regtypes.OP_CONST_F64_SS and lins.op != @intFromEnum(Op.nop) and
                lins.op != @intFromEnum(Op.fuel) and lins.op != @intFromEnum(Op.br) and lins.op != @intFromEnum(Op.const_null))
            {
                markRead(&live_in, &li_written, lins.a);
                markRead(&live_in, &li_written, lins.b);
            }
            if (lins.op == regtypes.OP_SUPER_FOR_INC1_LT_I32_SS or
                lins.op == regtypes.OP_FOR_INC_STRIDE_LT_I32_SS or
                lins.op == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS or
                lins.op == regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS or
                lins.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS or
                lins.op == regtypes.OP_ARRAY_SET_I32_IC_SS or
                lins.op == regtypes.OP_ARRAY_SET_F64_IC_SS or
                lins.op == regtypes.OP_ARRAY_SET_BOOL_IC_SS or
                lins.op == regtypes.OP_SCRATCH_SET_SS or
                lins.op == regtypes.OP_FIELD_SET_COMPACT_SCALAR or
                lins.op == regtypes.OP_ARRAY_SWAP_I32_IC)
            {
                markRead(&live_in, &li_written, lins.dst);
            }
            if (lins.op == regtypes.OP_FMUL_FADD_F64_SS or lins.op == regtypes.OP_FMUL_FSUB_F64_SS or
                lins.op == regtypes.OP_FMUL_FADD_F32_SS or lins.op == regtypes.OP_FMUL_FSUB_F32_SS)
            {
                const z_u: u32 = @bitCast(lins.imm32);
                if ((z_u & 0x200) == 0) markRead(&live_in, &li_written, @intCast(z_u & 0xFF));
            }
        }
        if (lins.op == regtypes.OP_COLD_SIDECAR or lins.op == regtypes.OP_WARM_PURE_SIDECAR or lins.op == @intFromEnum(Op.scratch_span_get)) {
            if (ls16.dst < 256) li_written[ls16.dst] = true;
        } else switch (lins.op) {
            @intFromEnum(Op.nop), @intFromEnum(Op.fuel), @intFromEnum(Op.br), @intFromEnum(Op.cond_br),
            @intFromEnum(Op.gc_safepoint), @intFromEnum(Op.super_br_if_eq_imm), @intFromEnum(Op.macro_branch_loop),
            regtypes.OP_BR_IF_NULL_FAST, regtypes.OP_BR_IF_NOT_NULL_FAST, regtypes.OP_BR_IF_LT_I32_FAST,
            regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_BR_IF_NE_I32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST,
            regtypes.OP_FUEL_BR_IF_NE_I32_FAST, regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_BR_IF_LE_U32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LE_U32_FAST, regtypes.OP_BR_IF_LT_F64_SS,
            regtypes.OP_BR_IF_NLT_F64_SS, regtypes.OP_FUEL_BR_IF_LT_F64_SS, regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
            regtypes.OP_BR_IF_LE_F64_SS, regtypes.OP_BR_IF_NLE_F64_SS, regtypes.OP_FUEL_BR_IF_LE_F64_SS,
            regtypes.OP_FUEL_BR_IF_NLE_F64_SS, regtypes.OP_BR_IF_LT_F32_SS, regtypes.OP_BR_IF_NLT_F32_SS,
            regtypes.OP_FUEL_BR_IF_LT_F32_SS, regtypes.OP_FUEL_BR_IF_NLT_F32_SS, regtypes.OP_BR_IF_LE_F32_SS,
            regtypes.OP_BR_IF_NLE_F32_SS, regtypes.OP_FUEL_BR_IF_LE_F32_SS, regtypes.OP_FUEL_BR_IF_NLE_F32_SS,
            regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS,
            regtypes.OP_SCRATCH_SET_SS, regtypes.OP_FIELD_SET_COMPACT_SCALAR, regtypes.OP_FIELD_SET_COMPACT_REF,
            regtypes.OP_ARRAY_SET_IC, regtypes.OP_ARRAY_SWAP_I32_IC,
            => {},
            @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
                if (ls16.dst < 256) li_written[ls16.dst] = true;
            },
            @intFromEnum(Op.super_field_get_ic_arith) => { if (ls16.dst < 256) li_written[ls16.dst] = true; },
            @intFromEnum(Op.byte_op) => { if (ls16.dst < 256) li_written[ls16.dst] = true; },
            else => { if (lins.dst != NO_REG8) li_written[lins.dst] = true; },
        }
    }

    const prio = detectBulkControlRegs(f, loop);
    const max_gprs: usize = if (plan.uses_cl_shift) 4 else if (plan.hoist_kind != .none) 5 else 6;
    var gpr_used: [256]bool = @splat(false);
    var gpr_pool_idx: usize = 0;
    // First reserve GPR slots for bulk-loop control regs (idx, bound, stride) even when freq == 1!
    for ([3]u16{ prio.idx, prio.bound, prio.stride }) |pr| {
        if (pr >= 256 or gpr_used[pr] or plan.gpr_len >= max_gprs) continue;
        if (!kinds[pr].isGpr() or f.predecoded.may_hold_ref.isSet(pr)) continue;
        if (!live_in[pr] and !isStaticOk(f, @intCast(pr), kinds[pr])) continue;
        while (gpr_pool_idx < LOOP_GPR_POOL.len) {
            const phys = LOOP_GPR_POOL[gpr_pool_idx];
            gpr_pool_idx += 1;
            if (plan.uses_cl_shift and phys == R_CL_SCRATCH) continue;
            const ru: u8 = @intCast(pr);
            gpr_used[ru] = true;
            plan.gpr_slot[ru] = @intCast(plan.gpr_len);
            const li = live_in[ru];
            plan.gprs[plan.gpr_len] = .{
                .bc_reg = ru,
                .phys = phys,
                .kind = kinds[ru],
                .live_in = li,
                .needs_guard = li and !isStaticOk(f, ru, kinds[ru]),
            };
            plan.gpr_len += 1;
            break;
        }
    }
    while (plan.gpr_len < max_gprs and gpr_pool_idx < LOOP_GPR_POOL.len) {
        const phys = LOOP_GPR_POOL[gpr_pool_idx];
        gpr_pool_idx += 1;
        if (plan.uses_cl_shift and phys == R_CL_SCRATCH) continue;
        var best_f: u32 = 1; // pin only regs used >= 2 times in loop!
        var best_r: i32 = -1;
        for (0..256) |r| {
            if (gpr_used[r] or !kinds[r].isGpr()) continue;
            // P2-1: Never pin ref-capable or unguarded non-static dynamic regs (0-trip flush corrupts 64-bit values).
            if (f.predecoded.may_hold_ref.isSet(r)) continue;
            if (!live_in[r] and !isStaticOk(f, @intCast(r), kinds[r])) continue;
            if (freq[r] > best_f) { best_f = freq[r]; best_r = @intCast(r); }
        }
        if (best_r < 0) break;
        const ru: u8 = @intCast(best_r);
        gpr_used[ru] = true;
        plan.gpr_slot[ru] = @intCast(plan.gpr_len);
        const li = live_in[ru];
        plan.gprs[plan.gpr_len] = .{
            .bc_reg = ru,
            .phys = phys,
            .kind = kinds[ru],
            .live_in = li,
            .needs_guard = li and !isStaticOk(f, ru, kinds[ru]),
        };
        plan.gpr_len += 1;
    }

    // Rank Top-12 XMMs (`%xmm4..%xmm15`, reserving xmm4/xmm5 for vregs; hoist2 lives in LoopFrameState L1d!).
    var xmm_used: [256]bool = @splat(false);
    for (LOOP_XMM_POOL) |phys| {
        if (plan.uses_vregs and phys < 6) continue;
        var best_f: u32 = 1;
        var best_r: i32 = -1;
        for (0..256) |r| {
            if (xmm_used[r] or !kinds[r].isXmmScalar()) continue;
            // P2-1: Never pin ref-capable or unguarded non-static dynamic regs (0-trip flush corrupts 64-bit values).
            if (f.predecoded.may_hold_ref.isSet(r)) continue;
            if (!live_in[r] and !isStaticOk(f, @intCast(r), kinds[r])) continue;
            if (freq[r] > best_f) { best_f = freq[r]; best_r = @intCast(r); }
        }
        if (best_r < 0) break;
        const ru: u8 = @intCast(best_r);
        xmm_used[ru] = true;
        plan.xmm_slot[ru] = @intCast(plan.xmm_len);
        const li = live_in[ru];
        plan.xmms[plan.xmm_len] = .{
            .bc_reg = ru,
            .phys = phys,
            .kind = kinds[ru],
            .live_in = li,
            .needs_guard = li and !isStaticOk(f, ru, kinds[ru]),
        };
        plan.xmm_len += 1;
    }

    // Require at least 1 pinned register or hoist to justify preheader setup.
    if (plan.gpr_len == 0 and plan.xmm_len == 0 and plan.hoist_kind == .none) return null;
            // Mark all written pinned regs dirty conservatively so EVERY loop-exit/cold-exit flush is 100% sound.
    for (0..plan.gpr_len) |gi| {
        const g = &plan.gprs[gi];
        if (written[g.bc_reg]) { g.dirty = true; plan.dirty_gpr_mask |= (@as(u16, 1) << @intCast(g.phys)); }
    }
    for (0..plan.xmm_len) |xi| {
        const x = &plan.xmms[xi];
        if (written[x.bc_reg]) {
            x.dirty = true;
            plan.dirty_xmm_mask |= (@as(u16, 1) << @intCast(x.phys));
            // Conservative: mark unwashed only if written by a float op below (updated per-op during emit)!
        }
    }
    plan.bulk = analyzeBulkLoop(f, loop, &plan, is_tgt);
    return plan;
}

fn detectBulkControlRegs(f: *const bc.VerifiedFunction, loop: NaturalLoop) struct { idx: u16 = 0xFFFF, bound: u16 = 0xFFFF, stride: u16 = 0xFFFF } {
    if (loop.latch_pc < loop.hdr_pc) return .{};
    const ops = f.predecoded.inst8_stream;
    if (loop.latch_pc >= ops.len) return .{};
    const latch_ins = ops[loop.latch_pc];
    const latch_s16 = f.predecoded.fused_stream[loop.latch_pc];
    if (latch_ins.op == regtypes.OP_SUPER_FOR_INC1_LT_I32_SS) {
        return .{ .idx = latch_ins.dst, .bound = latch_ins.a };
    }
    if (latch_ins.op == regtypes.OP_FOR_INC_STRIDE_LT_I32_SS or latch_ins.op == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS) {
        return .{ .idx = latch_ins.dst, .bound = latch_ins.a, .stride = latch_ins.b };
    }
    if (latch_ins.op == @intFromEnum(Op.super_for_inc_lt_backedge) or latch_ins.op == regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS or latch_ins.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS) {
        const is_imm = latch_ins.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS;
        const is_sreg = latch_ins.op == @intFromEnum(Op.super_for_inc_lt_backedge) and ((@as(u32, @bitCast(latch_s16.imm32)) & super_mod.STRIDE_REG_BIT) != 0);
        return .{ .idx = latch_s16.dst, .bound = if (is_imm) 0xFFFF else latch_s16.a, .stride = if (is_sreg) latch_s16.b else 0xFFFF };
    }
    if (latch_ins.op == @intFromEnum(Op.macro_branch_loop) and
        @as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(latch_s16.imm32))) == .fuel_inc_lt_br_i32)
    {
        return .{ .idx = latch_s16.a, .bound = latch_s16.b };
    }
    if (latch_ins.op == @intFromEnum(Op.br) and latch_ins.imm32 == @as(i32, @intCast(loop.hdr_pc)) and loop.latch_pc >= loop.hdr_pc + 2) {
        var hpc = loop.hdr_pc;
        if (ops[hpc].op == @intFromEnum(Op.fuel)) hpc += 1;
        var hc_reg: u16 = 0xFFFF;
        if (hpc < loop.latch_pc and (ops[hpc].op == regtypes.OP_CONST_I32_SS or ops[hpc].op == regtypes.OP_CONST_U32_SS)) {
            hc_reg = ops[hpc].dst;
            hpc += 1;
        }
        if (hpc >= loop.latch_pc) return .{};
        const ci = ops[hpc];
        const cs = f.predecoded.fused_stream[hpc];
        var idx: u16 = 0xFFFF;
        var bound: u16 = 0xFFFF;
        var stride: u16 = 0xFFFF;
        switch (ci.op) {
            regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
            regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_BR_IF_LE_U32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
            => {
                idx = ci.b;
                bound = if (ci.a == hc_reg) 0xFFFF else ci.a;
            },
            @intFromEnum(Op.super_fuel_br_if_cmp), @intFromEnum(Op.super_br_if_cmp_i32) => {
                if (cs.dst == 0xFFFF) { idx = cs.a; bound = if (cs.b == hc_reg) 0xFFFF else cs.b; }
            },
            else => return .{},
        }
        var ipc = loop.latch_pc - 1;
        if (ipc > hpc and ops[ipc].op == @intFromEnum(Op.int_wrap) and ops[ipc].imm32 == -32 and ops[ipc].dst == idx) ipc -= 1;
        if (ipc > hpc) {
            const ii = ops[ipc];
            const is16 = f.predecoded.fused_stream[ipc];
            if (ii.op == regtypes.OP_ADD_I32_SS) {
                stride = if (ii.a == idx) ii.b else if (ii.b == idx) ii.a else 0xFFFF;
            } else if (ii.op == regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS and @as(ArithKind, @enumFromInt(@as(u8, @truncate(is16.extra)))) == .add_i32) {
                stride = if (is16.a == idx) is16.b else if (is16.b == idx) is16.a else 0xFFFF;
            }
        }
        return .{ .idx = idx, .bound = bound, .stride = stride };
    }
    return .{};
}

pub fn analyzeBulkLoop(
    f: *const bc.VerifiedFunction,
    loop: NaturalLoop,
    plan: *const LoopPinPlan,
    is_tgt: []const bool,
) ?BulkLoopPlan {
    if (loop.latch_pc < loop.hdr_pc) return null;
    const ops = f.predecoded.inst8_stream;
    const blocks = f.predecoded.fused_blocks;
    if (loop.latch_pc >= ops.len or loop.hdr_pc >= blocks.len) return null;

    var bp = BulkLoopPlan{};
    const hdr_ins = ops[loop.hdr_pc];
    const hdr_s16 = f.predecoded.fused_stream[loop.hdr_pc];
    const latch_ins = ops[loop.latch_pc];
    const latch_s16 = f.predecoded.fused_stream[loop.latch_pc];

    // 1. Match loop termination shape (bottom-tested counted OR top-tested while/for).
    if (plan.hoist_kind == .vregs_base) return null;
    if (latch_ins.op == regtypes.OP_SUPER_FOR_INC1_LT_I32_SS and
        latch_ins.imm32 == @as(i32, @intCast(loop.hdr_pc)) and
        loop.latch_pc + 1 < ops.len)
    {
        bp.shape = .bottom_inc1_lt;
        bp.idx_reg = latch_ins.dst;
        bp.bound_reg = latch_ins.a;
        bp.stride_imm = 1;
        bp.stride_is_imm = true;
        bp.is_u32 = false;
        bp.is_le = false;
        bp.body_start_pc = @intCast(loop.hdr_pc);
        bp.exit_pc = @intCast(loop.latch_pc + 1);
        bp.hdr_fuel = 0;
        bp.body_fuel = 1;
        bp.hdr_phys = 0;
        bp.body_phys = blocks[loop.hdr_pc].phys_cost;
    } else if ((latch_ins.op == regtypes.OP_FOR_INC_STRIDE_LT_I32_SS or
        latch_ins.op == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS) and
        latch_ins.imm32 == @as(i32, @intCast(loop.hdr_pc)) and
        ((latch_s16.extra >> 31) & 1) == 0 and
        ((latch_s16.extra >> 16) & 0x3FFF) == loop.latch_pc + 1)
    {
        bp.shape = .bottom_inc_stride;
        bp.idx_reg = latch_ins.dst;
        bp.bound_reg = latch_ins.a;
        bp.stride_reg = latch_ins.b;
        bp.stride_is_imm = false;
        bp.is_u32 = false;
        bp.is_le = ((latch_s16.extra >> 14) & 1) != 0;
        bp.body_start_pc = @intCast(loop.hdr_pc);
        bp.exit_pc = @intCast(loop.latch_pc + 1);
        bp.hdr_fuel = 0;
        bp.body_fuel = if (latch_ins.op == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS) 1 else 0;
        bp.hdr_phys = 0;
        bp.body_phys = blocks[loop.hdr_pc].phys_cost;
    } else if ((latch_ins.op == @intFromEnum(Op.super_for_inc_lt_backedge) or
        latch_ins.op == regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS or
        latch_ins.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS) and
        (@as(u32, @bitCast(latch_s16.imm32)) & 0x3FFF) == loop.hdr_pc and
        ((latch_s16.extra >> 31) & 1) == 0 and
        ((latch_s16.extra >> 16) & 0x3FFF) == loop.latch_pc + 1)
    {
        const is_sreg = latch_ins.op == @intFromEnum(Op.super_for_inc_lt_backedge) and
            ((@as(u32, @bitCast(latch_s16.imm32)) & super_mod.STRIDE_REG_BIT) != 0);
        const is_imm = latch_ins.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS;
        const is_u32 = !is_sreg and ((latch_s16.extra >> 30) & 1) != 0;
        if (!is_sreg) {
            const step_i32: i32 = @as(i16, @bitCast(latch_s16.b));
            if (step_i32 <= 0) return null;
            bp.stride_imm = step_i32;
            bp.stride_is_imm = true;
            bp.shape = .bottom_inc_imm;
        } else {
            bp.stride_reg = @intCast(latch_s16.b);
            bp.stride_is_imm = false;
            bp.shape = .bottom_inc_stride;
        }
        bp.idx_reg = @intCast(latch_s16.dst);
        bp.bound_is_imm = is_imm;
        if (is_imm) {
            bp.bound_imm = if (is_u32) @bitCast(@as(u32, latch_s16.a)) else @as(i32, @as(i16, @bitCast(latch_s16.a)));
        } else bp.bound_reg = @intCast(latch_s16.a);
        bp.is_u32 = is_u32;
        bp.is_le = ((latch_s16.extra >> 14) & 1) != 0;
        bp.body_start_pc = @intCast(loop.hdr_pc);
        bp.exit_pc = @intCast(loop.latch_pc + 1);
        bp.hdr_fuel = 0;
        bp.body_fuel = if (((latch_s16.extra >> 15) & 1) != 0) 1 else 0;
        bp.hdr_phys = 0;
        bp.body_phys = blocks[loop.hdr_pc].phys_cost;
    } else if (latch_ins.op == @intFromEnum(Op.macro_branch_loop) and
        @as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(latch_s16.imm32))) == .fuel_inc_lt_br_i32 and
        latch_s16.dst == loop.hdr_pc and
        loop.latch_pc + 1 < ops.len)
    {
        const step_i32: i32 = bc.unpackMacroImm29(latch_s16.imm32);
        if (step_i32 <= 0) return null;
        bp.shape = .bottom_macro_inc_lt;
        bp.idx_reg = @intCast(latch_s16.a);
        bp.bound_reg = @intCast(latch_s16.b);
        bp.stride_imm = step_i32;
        bp.stride_is_imm = true;
        bp.is_u32 = false;
        bp.is_le = false;
        bp.body_start_pc = @intCast(loop.hdr_pc);
        bp.exit_pc = @intCast(loop.latch_pc + 1);
        bp.hdr_fuel = 0;
        bp.body_fuel = 1;
        bp.hdr_phys = 0;
        bp.body_phys = blocks[loop.hdr_pc].phys_cost;
    } else if (latch_ins.op == @intFromEnum(Op.br) and latch_ins.imm32 == @as(i32, @intCast(loop.hdr_pc)) and loop.latch_pc >= loop.hdr_pc + 2) {
        // Shape E: top-tested while/for loop (`[fuel;] [const bound;] br_if_exit -> exit_pc; body; idx += step; [int_wrap;] br -> hdr_pc`).
        var hpc = loop.hdr_pc;
        var hfuel: u32 = 0;
        if (hdr_ins.op == @intFromEnum(Op.fuel)) {
            hfuel = 1;
            hpc += 1;
        }
        var hdr_const_reg: u16 = 0xFFFF;
        var hdr_const_val: i32 = 0;
        if (hpc < loop.latch_pc and (ops[hpc].op == regtypes.OP_CONST_I32_SS or ops[hpc].op == regtypes.OP_CONST_U32_SS)) {
            hdr_const_reg = ops[hpc].dst;
            hdr_const_val = ops[hpc].imm32;
            hpc += 1;
        }
        if (hpc >= loop.latch_pc) return null;
        const cmp_ins = ops[hpc];
        const cmp_s16 = f.predecoded.fused_stream[hpc];
        // Parse exit-on-condition: when loop continues, condition is `<` or `<=` (signed/unsigned).
        var ok_hdr = false;
        switch (cmp_ins.op) {
            regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
            regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_BR_IF_LE_U32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
            => {
                if (cmp_ins.op == regtypes.OP_FUEL_BR_IF_LT_I32_FAST or cmp_ins.op == regtypes.OP_FUEL_BR_IF_LE_I32_FAST or
                    cmp_ins.op == regtypes.OP_FUEL_BR_IF_LT_U32_FAST or cmp_ins.op == regtypes.OP_FUEL_BR_IF_LE_U32_FAST)
                {
                    hfuel += 1;
                }
                if (cmp_ins.imm32 == @as(i32, @intCast(loop.latch_pc + 1))) {
                    // `predecode` swaps operands so `a < b -> exit` means continue while `b <= a`
                    // and `a <= b -> exit` means continue while `b < a`.
                    bp.idx_reg = cmp_ins.b;
                    bp.is_u32 = (cmp_ins.op == regtypes.OP_BR_IF_LT_U32_FAST or cmp_ins.op == regtypes.OP_BR_IF_LE_U32_FAST or
                        cmp_ins.op == regtypes.OP_FUEL_BR_IF_LT_U32_FAST or cmp_ins.op == regtypes.OP_FUEL_BR_IF_LE_U32_FAST);
                    bp.is_le = (cmp_ins.op == regtypes.OP_BR_IF_LT_I32_FAST or cmp_ins.op == regtypes.OP_FUEL_BR_IF_LT_I32_FAST or
                        cmp_ins.op == regtypes.OP_BR_IF_LT_U32_FAST or cmp_ins.op == regtypes.OP_FUEL_BR_IF_LT_U32_FAST);
                    if (cmp_ins.a == hdr_const_reg) {
                        bp.bound_is_imm = true;
                        bp.bound_imm = hdr_const_val;
                    } else bp.bound_reg = cmp_ins.a;
                    ok_hdr = true;
                }
            },
            @intFromEnum(Op.super_fuel_br_if_cmp), @intFromEnum(Op.super_br_if_cmp_i32) => {
                if (cmp_ins.op == @intFromEnum(Op.super_fuel_br_if_cmp)) hfuel += 1;
                if (cmp_s16.dst == 0xFFFF and cmp_s16.imm32 == @as(i32, @intCast(loop.latch_pc + 1))) {
                    const ck: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(cmp_s16.extra & 0xFF)));
                    const inv = ((cmp_s16.extra >> 8) & 1) != 0;
                    if (inv) {
                        switch (ck) {
                            .lt_i32, .le_i32, .lt_u32, .le_u32 => {
                                bp.idx_reg = @intCast(cmp_s16.a);
                                bp.is_u32 = (ck == .lt_u32 or ck == .le_u32);
                                bp.is_le = (ck == .le_i32 or ck == .le_u32);
                                if (cmp_s16.b == hdr_const_reg) {
                                    bp.bound_is_imm = true;
                                    bp.bound_imm = hdr_const_val;
                                } else bp.bound_reg = @intCast(cmp_s16.b);
                                ok_hdr = true;
                            },
                            else => {},
                        }
                    } else {
                        switch (ck) {
                            .ge_i32, .gt_i32, .ge_u32, .gt_u32 => {
                                bp.idx_reg = @intCast(cmp_s16.a);
                                bp.is_u32 = (ck == .ge_u32 or ck == .gt_u32);
                                bp.is_le = (ck == .gt_i32 or ck == .gt_u32);
                                if (cmp_s16.b == hdr_const_reg) {
                                    bp.bound_is_imm = true;
                                    bp.bound_imm = hdr_const_val;
                                } else bp.bound_reg = @intCast(cmp_s16.b);
                                ok_hdr = true;
                            },
                            else => {},
                        }
                    }
                }
            },
            else => {},
        }
        if (hdr_const_reg != 0xFFFF and !bp.bound_is_imm) return null;
        if (!ok_hdr) return null;
        // Identify latch increment right before `br -> hdr_pc`.
        var inc_pc = loop.latch_pc - 1;
        var has_wrap_u32 = false;
        if (inc_pc > hpc and ops[inc_pc].op == @intFromEnum(Op.int_wrap) and
            ops[inc_pc].imm32 == -32 and ops[inc_pc].dst == bp.idx_reg)
        {
            has_wrap_u32 = true;
            inc_pc -= 1;
        }
        if (inc_pc <= hpc) return null;
        const inc_ins = ops[inc_pc];
        const inc_src_dst = if (has_wrap_u32) ops[inc_pc + 1].a else bp.idx_reg;
        if (inc_ins.dst != inc_src_dst) return null;
        if (inc_ins.op == regtypes.OP_ADD_I32_IMM_SS or inc_ins.op == regtypes.OP_SUPER_ADD_I32_IMM_SS) {
            if (inc_ins.a != bp.idx_reg or inc_ins.imm32 <= 0) return null;
            bp.stride_is_imm = true;
            bp.stride_imm = inc_ins.imm32;
        } else if (inc_ins.op == regtypes.OP_ADD_I32_SS) {
            if (inc_ins.a == bp.idx_reg) {
                bp.stride_is_imm = false;
                bp.stride_reg = inc_ins.b;
            } else if (inc_ins.b == bp.idx_reg) {
                bp.stride_is_imm = false;
                bp.stride_reg = inc_ins.a;
            } else return null;
        } else if (inc_ins.op == regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS) {
            const is16 = f.predecoded.fused_stream[inc_pc];
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate(is16.extra)));
            const chk_u32 = (is16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
            if (ak != .add_i32 or chk_u32) return null;
            if (is16.a == bp.idx_reg) {
                bp.stride_is_imm = false;
                bp.stride_reg = @intCast(is16.b);
            } else if (is16.b == bp.idx_reg) {
                bp.stride_is_imm = false;
                bp.stride_reg = @intCast(is16.a);
            } else return null;
        } else return null;
        bp.shape = .top_while;
        bp.hdr_end_pc = @intCast(hpc);
        bp.body_start_pc = @intCast(hpc + 1);
        bp.exit_pc = @intCast(loop.latch_pc + 1);
        bp.hdr_fuel = hfuel;
        bp.body_fuel = 0;
        bp.hdr_phys = blocks[loop.hdr_pc].phys_cost;
        bp.body_phys = blocks[bp.body_start_pc].phys_cost;
        if (hdr_const_reg != 0xFFFF) {
            if (hdr_const_reg >= 256 or hdr_const_reg == bp.idx_reg or (!bp.stride_is_imm and hdr_const_reg == bp.stride_reg)) return null;
            const hc_pc = if (hdr_ins.op == @intFromEnum(Op.fuel)) loop.hdr_pc + 1 else loop.hdr_pc;
            bp.hdr_const_reg = @intCast(hdr_const_reg);
            bp.hdr_const_val = hdr_const_val;
            bp.hdr_const_is_u32 = ops[hc_pc].op == regtypes.OP_CONST_U32_SS;
        }
        _ = hdr_s16;
    } else return null;

    // Require pinned GPR for `idx_reg` and (when reg) `bound_reg` & `stride_reg`.
    if (plan.getGpr(bp.idx_reg) == null) return null;
    if (!bp.bound_is_imm and plan.getGpr(bp.bound_reg) == null) return null;
    if (!bp.stride_is_imm and plan.getGpr(bp.stride_reg) == null) return null;
    if (bp.idx_reg == bp.bound_reg) return null;
    if (!bp.stride_is_imm and bp.stride_reg == bp.idx_reg) return null;
    if (bp.exit_pc >= ops.len or bp.exit_pc >= blocks.len) return null;

    // 2. Verify body is 100% branch-free, trap-free, and track affine index expressions for bounds hoisting.
    const isCtl = struct {
        fn hit(b: *const BulkLoopPlan, r: u16) bool {
            return r == b.idx_reg or (!b.bound_is_imm and r == b.bound_reg) or (!b.stride_is_imm and r == b.stride_reg) or (b.hdr_const_reg != NO_REG8 and r == b.hdr_const_reg);
        }
    }.hit;
    const Affine = struct { valid: bool = false, scale: i32 = 0, disp: i32 = 0 };
    var aff: [256]Affine = @splat(.{});
    var cval: [256]struct { valid: bool = false, val: i32 = 0 } = @splat(.{});
    var always_tag: [256]u8 = @splat(0);
    const setTag = struct { fn s(tbl: *[256]u8, r: u16, t: u8) void { if (r < 256) tbl[r] = t; } }.s;
    const isIntTag = struct {
        fn ok(p: *const LoopPinPlan, tbl: *const [256]u8, r: u16) bool {
            if (p.getGpr(r)) |g| return g.kind == .i32 or g.kind == .u32;
            return r < 256 and (tbl[r] == @intFromEnum(ValTag.i32) or tbl[r] == @intFromEnum(ValTag.u32));
        }
    }.ok;
    aff[bp.idx_reg] = .{ .valid = true, .scale = 1, .disp = 0 };
    setTag(&always_tag, bp.idx_reg, if (bp.is_u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32));
    if (!bp.bound_is_imm) setTag(&always_tag, bp.bound_reg, if (bp.is_u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32));
    if (!bp.stride_is_imm) setTag(&always_tag, bp.stride_reg, @intFromEnum(ValTag.i32));
    if (bp.hdr_const_reg != NO_REG8) {
        cval[bp.hdr_const_reg] = .{ .valid = true, .val = bp.hdr_const_val };
        setTag(&always_tag, bp.hdr_const_reg, if (bp.hdr_const_is_u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32));
    }
    const recordRef = struct {
        fn add(b: *BulkLoopPlan, reg: u16, slot: u8, scale: i32, disp: i32, is_write: bool) bool {
            if (b.ref_len >= b.refs.len) return false;
            b.refs[b.ref_len] = .{ .reg = @intCast(reg), .hoist_slot = slot, .scale = scale, .disp = disp, .is_write = is_write };
            b.ref_len += 1;
            return true;
        }
    }.add;

    var pc: usize = bp.body_start_pc;
    const scan_end: usize = loop.latch_pc;
    while (pc < scan_end) : (pc += 1) {
        if (pc != bp.body_start_pc and pc < is_tgt.len and is_tgt[pc]) return null;
        if (bp.shape == .top_while) {
            const skip_tail_wrap = ops[loop.latch_pc - 1].op == @intFromEnum(Op.int_wrap) and
                ops[loop.latch_pc - 1].imm32 == -32 and ops[loop.latch_pc - 1].dst == bp.idx_reg;
            const inc_pc_w = if (skip_tail_wrap) loop.latch_pc - 2 else loop.latch_pc - 1;
            if (pc == inc_pc_w or (skip_tail_wrap and pc == loop.latch_pc - 1)) continue;
        }
        const ins = ops[pc];
        const s16 = f.predecoded.fused_stream[pc];
        const keep_u32 = ins.op == regtypes.OP_CONST_U32_SS or ins.op == regtypes.OP_CONST_I32_SS or
            ins.op == regtypes.OP_CONST_F32_SS or ins.op == regtypes.OP_CONST_F64_SS or
            ins.op == regtypes.OP_CONST_BOOL_SS or ins.op == regtypes.OP_MOV_SS or
            ins.op == @intFromEnum(Op.conv_scalar) or ins.op == @intFromEnum(Op.byte_op) or
            ins.op == @intFromEnum(Op.nop) or ins.op == @intFromEnum(Op.fuel) or
            ins.op == @intFromEnum(Op.scratch_span_set) or ins.op == regtypes.OP_SCRATCH_SET_SS or
            ins.op == regtypes.OP_ARRAY_SET_I32_IC_SS or ins.op == regtypes.OP_ARRAY_SET_F64_IC_SS or
            ins.op == regtypes.OP_ARRAY_SET_BOOL_IC_SS or ins.op == regtypes.OP_ARRAY_SET_IC;
        if (!keep_u32) {
            if (ins.op == regtypes.OP_COLD_SIDECAR or ins.op == regtypes.OP_WARM_PURE_SIDECAR or ins.op == @intFromEnum(Op.scratch_span_get)) {
                setTag(&always_tag, s16.dst, 0);
            } else setTag(&always_tag, ins.dst, 0);
        }
        switch (ins.op) {
            @intFromEnum(Op.nop) => {},
            @intFromEnum(Op.fuel) => bp.body_fuel += 1,
            regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS => {
                if (isCtl(&bp, ins.dst)) return null;
                cval[ins.dst] = .{ .valid = true, .val = ins.imm32 }; aff[ins.dst] = .{};
                setTag(&always_tag, ins.dst, if (ins.op == regtypes.OP_CONST_U32_SS) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32));
            },
            regtypes.OP_CONST_F32_SS, regtypes.OP_CONST_F64_SS, regtypes.OP_CONST_BOOL_SS => {
                if (isCtl(&bp, ins.dst)) return null;
                cval[ins.dst] = .{}; aff[ins.dst] = .{};
                setTag(&always_tag, ins.dst, if (ins.op == regtypes.OP_CONST_F32_SS) @intFromEnum(ValTag.f32) else if (ins.op == regtypes.OP_CONST_F64_SS) @intFromEnum(ValTag.f64) else @intFromEnum(ValTag.bool));
            },
            regtypes.OP_MOV_SS => {
                if (isCtl(&bp, ins.dst) or (plan.getGpr(ins.a) == null and plan.getXmm(ins.a) == null and always_tag[ins.a] == 0)) return null;
                cval[ins.dst] = cval[ins.a]; aff[ins.dst] = aff[ins.a]; always_tag[ins.dst] = always_tag[ins.a];
            },
            regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS, regtypes.OP_MUL_I32_IMM_SS,
            regtypes.OP_SUPER_ADD_I32_IMM_SS, regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => {
                if (ins.op == regtypes.OP_SUPER_ADD_I32_IMM_SS or ins.op == regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS) {
                    if ((s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0) return null;
                }
                if (isCtl(&bp, ins.dst)) {
                    if (bp.shape == .top_while and pc + 1 == loop.latch_pc and ins.dst == bp.idx_reg) continue;
                    return null;
                }
                if (!isIntTag(plan, &always_tag, ins.a)) return null;
                setTag(&always_tag, ins.dst, @intFromEnum(ValTag.i32));
                const a_aff = aff[ins.a];
                const is_add = ins.op == regtypes.OP_ADD_I32_IMM_SS or ins.op == regtypes.OP_SUPER_ADD_I32_IMM_SS;
                const is_sub = ins.op == regtypes.OP_SUB_I32_IMM_SS or (ins.op == regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS and (s16.extra & 3) == 0);
                const is_mul = ins.op == regtypes.OP_MUL_I32_IMM_SS or (ins.op == regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS and (s16.extra & 3) == 2);
                if (a_aff.valid and is_add) {
                    const nd = std.math.add(i32, a_aff.disp, ins.imm32) catch return null;
                    aff[ins.dst] = .{ .valid = true, .scale = a_aff.scale, .disp = nd };
                } else if (a_aff.valid and is_sub and (ins.op != regtypes.OP_SUB_I32_IMM_SS or ins.b == 0)) {
                    const nd = std.math.sub(i32, a_aff.disp, ins.imm32) catch return null;
                    aff[ins.dst] = .{ .valid = true, .scale = a_aff.scale, .disp = nd };
                } else if (a_aff.valid and is_mul) {
                    const ns = std.math.mul(i32, a_aff.scale, ins.imm32) catch return null;
                    const nd = std.math.mul(i32, a_aff.disp, ins.imm32) catch return null;
                    aff[ins.dst] = .{ .valid = true, .scale = ns, .disp = nd };
                } else {
                    aff[ins.dst] = .{};
                }
                cval[ins.dst] = .{};
            },
            regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS => {
                if (isCtl(&bp, ins.dst)) {
                    if (bp.shape == .top_while and (pc + 1 == loop.latch_pc or pc + 2 == loop.latch_pc) and ins.dst == bp.idx_reg) continue;
                    return null;
                }
                if (!isIntTag(plan, &always_tag, ins.a) or !isIntTag(plan, &always_tag, ins.b)) return null;
                setTag(&always_tag, ins.dst, @intFromEnum(ValTag.i32));
                const aa = aff[ins.a];
                const ab = aff[ins.b];
                const ca = cval[ins.a];
                const cb_v = cval[ins.b];
                if (ins.op == regtypes.OP_ADD_I32_SS and aa.valid and cb_v.valid) {
                    const nd = std.math.add(i32, aa.disp, cb_v.val) catch return null;
                    aff[ins.dst] = .{ .valid = true, .scale = aa.scale, .disp = nd };
                } else if (ins.op == regtypes.OP_ADD_I32_SS and ab.valid and ca.valid) {
                    const nd = std.math.add(i32, ab.disp, ca.val) catch return null;
                    aff[ins.dst] = .{ .valid = true, .scale = ab.scale, .disp = nd };
                } else if (ins.op == regtypes.OP_SUB_I32_SS and aa.valid and cb_v.valid) {
                    const nd = std.math.sub(i32, aa.disp, cb_v.val) catch return null;
                    aff[ins.dst] = .{ .valid = true, .scale = aa.scale, .disp = nd };
                } else if (ins.op == regtypes.OP_MUL_I32_SS and aa.valid and cb_v.valid) {
                    const ns = std.math.mul(i32, aa.scale, cb_v.val) catch return null;
                    const nd = std.math.mul(i32, aa.disp, cb_v.val) catch return null;
                    aff[ins.dst] = .{ .valid = true, .scale = ns, .disp = nd };
                } else if (ins.op == regtypes.OP_MUL_I32_SS and ab.valid and ca.valid) {
                    const ns = std.math.mul(i32, ab.scale, ca.val) catch return null;
                    const nd = std.math.mul(i32, ab.disp, ca.val) catch return null;
                    aff[ins.dst] = .{ .valid = true, .scale = ns, .disp = nd };
                } else {
                    aff[ins.dst] = .{};
                }
                cval[ins.dst] = .{};
            },
            regtypes.OP_SHL_I32_SS, regtypes.OP_SHR_I32_SS, regtypes.OP_USHR_I32_SS => {
                if (!isIntTag(plan, &always_tag, ins.a) or !isIntTag(plan, &always_tag, ins.b)) return null;
                const lim: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
                if (!cval[ins.b].valid or cval[ins.b].val < 0 or cval[ins.b].val >= lim) return null;
                if (isCtl(&bp, ins.dst)) return null;
                aff[ins.dst] = .{};
                cval[ins.dst] = .{};
                setTag(&always_tag, ins.dst, @intFromEnum(ValTag.i32));
            },
            regtypes.OP_BIT_AND_I32_SS, regtypes.OP_BIT_OR_I32_SS, regtypes.OP_BIT_XOR_I32_SS,
            regtypes.OP_NEG_I32_SS, regtypes.OP_BOOL_NOT_SS,
            regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS,
            regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS, regtypes.OP_SUPER_ARITH2_SS,
            regtypes.OP_MACRO_ARITH_I32_SS => {
                if (ins.op == regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS and (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0) return null;
                if (ins.op == regtypes.OP_MACRO_ARITH_I32_SS and @as(bc.MacroArithI32, @enumFromInt(bc.unpackMacroSub(ins.imm32))) == .shl_add_i32) return null;
                if (isCtl(&bp, ins.dst)) {
                    if (ins.op == regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS and bp.shape == .top_while and (pc + 1 == loop.latch_pc or pc + 2 == loop.latch_pc) and ins.dst == bp.idx_reg) continue;
                    return null;
                }
                aff[ins.dst] = .{};
                cval[ins.dst] = .{};
            },
            @intFromEnum(Op.int_wrap) => {
                if (plan.getGpr(ins.a) == null) return null;
                if (ins.imm32 == -32 or ins.imm32 == 32) {
                    if (bp.shape == .top_while and pc + 1 == loop.latch_pc and ins.dst == bp.idx_reg) continue;
                    aff[ins.dst] = aff[ins.a];
                } else aff[ins.dst] = .{};
                if (isCtl(&bp, ins.dst)) return null;
                cval[ins.dst] = cval[ins.a];
            },
            regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS,
            regtypes.OP_NEG_F64_SS, regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS,
            regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS,
            regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS,
            regtypes.OP_LT_F64_SS, regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS => {
                if (isCtl(&bp, ins.dst)) return null;
                aff[ins.dst] = .{};
                cval[ins.dst] = .{};
                setTag(&always_tag, ins.dst, switch (ins.op) {
                    regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS, regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => @intFromEnum(ValTag.f32),
                    regtypes.OP_LT_F64_SS, regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS => @intFromEnum(ValTag.bool),
                    else => @intFromEnum(ValTag.f64),
                });
            },
            regtypes.OP_COLD_SIDECAR => {
                switch (s16.op) {
                    @intFromEnum(Op.neg_f32), @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32),
                    @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64) => {
                        if (plan.getXmm(s16.a) == null) return null;
                        if (s16.op != @intFromEnum(Op.neg_f32) and plan.getXmm(s16.b) == null) return null;
                    },
                    else => return null,
                }
                if (isCtl(&bp, s16.dst)) return null;
                if (s16.dst < 256) { aff[s16.dst] = .{}; cval[s16.dst] = .{}; }
            },
            regtypes.OP_WARM_PURE_SIDECAR => {
                if (isCtl(&bp, s16.dst)) return null;
                switch (s16.op) {
                    @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor), @intFromEnum(Op.math_binary) => {
                        if (!isIntTag(plan, &always_tag, s16.a) or !isIntTag(plan, &always_tag, s16.b)) return null;
                        setTag(&always_tag, s16.dst, @intFromEnum(ValTag.i32));
                    },
                    @intFromEnum(Op.bit_not) => {
                        if (!isIntTag(plan, &always_tag, s16.a)) return null;
                        setTag(&always_tag, s16.dst, @intFromEnum(ValTag.i32));
                    },
                    @intFromEnum(Op.int_wrap) => {
                        if (!isIntTag(plan, &always_tag, s16.a)) return null;
                        setTag(&always_tag, s16.dst, if (s16.imm32 < 0) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32));
                    },
                    @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32) => {
                        if (!isIntTag(plan, &always_tag, s16.a) or !isIntTag(plan, &always_tag, s16.b)) return null;
                        const lim: i32 = if (s16.imm32 > 0) s16.imm32 else 32;
                        if (!cval[s16.b].valid or cval[s16.b].val < 0 or cval[s16.b].val >= lim) return null;
                        setTag(&always_tag, s16.dst, @intFromEnum(ValTag.i32));
                    },
                    else => return null,
                }
                if (s16.dst < 256) {
                    aff[s16.dst] = if (s16.op == @intFromEnum(Op.int_wrap) and (s16.imm32 == -32 or s16.imm32 == 32)) aff[s16.a] else .{};
                    cval[s16.dst] = .{};
                }
            },
            @intFromEnum(Op.math_unary) => {
                if (isCtl(&bp, s16.dst)) return null;
                const mop: u32 = @bitCast(s16.imm32);
                if (mop == @intFromEnum(bc.MathUnaryOp.clz32)) {
                    if (plan.getGpr(s16.a) == null) return null;
                } else if (mop == @intFromEnum(bc.MathUnaryOp.sqrt) or mop == @intFromEnum(bc.MathUnaryOp.abs)) {
                    if (plan.getXmm(s16.a) == null) return null;
                } else return null;
                if (s16.dst < 256) { aff[s16.dst] = .{}; cval[s16.dst] = .{}; }
            },
            @intFromEnum(Op.math_binary) => {
                if (isCtl(&bp, s16.dst)) return null;
                if (@as(u32, @bitCast(s16.imm32)) != @intFromEnum(bc.MathBinaryOp.imul)) return null;
                if (plan.getGpr(s16.a) == null or plan.getGpr(s16.b) == null) return null;
                if (s16.dst < 256) { aff[s16.dst] = .{}; cval[s16.dst] = .{}; }
            },
            @intFromEnum(Op.conv_scalar) => {
                if (isCtl(&bp, s16.dst)) return null;
                const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
                switch (conv) {
                    .wrap_to_i8, .wrap_to_i16, .wrap_to_i32, .wrap_to_u8, .wrap_to_u16, .wrap_to_u32 => {
                        if (!isIntTag(plan, &always_tag, s16.a)) return null;
                    },
                    .bits_f32_to_u32, .bits_f32_to_i32 => {
                        if (plan.getXmm(s16.a) == null and always_tag[s16.a] != @intFromEnum(ValTag.f32)) return null;
                    },
                    .bits_u32_to_f32, .bits_i32_to_f32 => {
                        if (!isIntTag(plan, &always_tag, s16.a)) return null;
                    },
                    .checked_to_f64 => {
                        const ga = plan.getGpr(s16.a); const at = always_tag[s16.a];
                        if ((ga == null or (ga.?.kind != .i32 and ga.?.kind != .u32)) and plan.getXmm(s16.a) == null and
                            at != @intFromEnum(ValTag.i32) and at != @intFromEnum(ValTag.u32) and at != @intFromEnum(ValTag.f32) and at != @intFromEnum(ValTag.f64)) return null;
                    },
                    .checked_to_f32 => {
                        const ga = plan.getGpr(s16.a); const xa = plan.getXmm(s16.a); const at = always_tag[s16.a];
                        if ((ga == null or (ga.?.kind != .i32 and ga.?.kind != .u32)) and (xa == null or xa.?.kind != .f32) and
                            at != @intFromEnum(ValTag.f32) and at != @intFromEnum(ValTag.i32) and at != @intFromEnum(ValTag.u32)) return null;
                    },
                    .checked_to_u32 => {
                        const ga = plan.getGpr(s16.a);
                        if (always_tag[s16.a] != @intFromEnum(ValTag.u32) and (ga == null or ga.?.kind != .u32)) return null;
                    },
                    else => return null,
                }
                if (s16.dst < 256) {
                    aff[s16.dst] = .{};
                    cval[s16.dst] = .{};
                    always_tag[s16.dst] = switch (conv) {
                        .wrap_to_u8, .wrap_to_u16, .wrap_to_u32, .bits_f32_to_u32, .checked_to_u32 => @intFromEnum(ValTag.u32),
                        .wrap_to_i8, .wrap_to_i16, .wrap_to_i32, .bits_f32_to_i32 => @intFromEnum(ValTag.i32),
                        .bits_u32_to_f32, .bits_i32_to_f32, .checked_to_f32 => @intFromEnum(ValTag.f32),
                        .checked_to_f64 => @intFromEnum(ValTag.f64),
                        else => 0,
                    };
                }
            },
            regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS,
            regtypes.OP_SCRATCH_GET_SS => {
                if (isCtl(&bp, ins.dst)) return null;
                const hs = plan.findHoist(ins.a) orelse return null;
                const hk = plan.hoists[hs].kind;
                const hk_ok = switch (ins.op) {
                    regtypes.OP_ARRAY_GET_I32_IC_SS => hk == .arr_i32,
                    regtypes.OP_ARRAY_GET_F64_IC_SS => hk == .arr_f64,
                    regtypes.OP_ARRAY_GET_BOOL_IC_SS => hk == .arr_bool,
                    else => isHoistScratchDirect(hk),
                };
                if (!hk_ok) return null;
                const ia = aff[ins.b];
                if (!ia.valid or !recordRef(&bp, ins.a, hs, ia.scale, ia.disp, false)) return null;
                aff[ins.dst] = .{}; cval[ins.dst] = .{};
            },
            regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS, regtypes.OP_SCRATCH_SET_SS => {
                const hs = plan.findHoist(ins.a) orelse return null;
                const hk = plan.hoists[hs].kind;
                const hk_ok = plan.hoists[hs].mut and switch (ins.op) {
                    regtypes.OP_ARRAY_SET_I32_IC_SS => hk == .arr_i32,
                    regtypes.OP_ARRAY_SET_F64_IC_SS => hk == .arr_f64,
                    regtypes.OP_ARRAY_SET_BOOL_IC_SS => hk == .arr_bool,
                    else => isHoistScratchDirect(hk),
                };
                if (!hk_ok) return null;
                const ia = aff[ins.b];
                if (!ia.valid or !recordRef(&bp, ins.a, hs, ia.scale, ia.disp, true)) return null;
            },
            @intFromEnum(Op.scratch_span_get) => {
                if (isCtl(&bp, s16.dst)) return null;
                const hs = plan.findHoist(s16.a) orelse return null;
                if (hoistMatchesScratch(plan.hoists[hs].kind) == null) return null;
                const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
                if (const_idx) { if (!recordRef(&bp, s16.a, hs, 0, s16.imm32, false)) return null; }
                else { const ia = aff[s16.b]; if (!ia.valid or !recordRef(&bp, s16.a, hs, ia.scale, ia.disp, false)) return null; }
                if (s16.dst < 256) { aff[s16.dst] = .{}; cval[s16.dst] = .{}; }
            },
            @intFromEnum(Op.scratch_span_set) => {
                const hs = plan.findHoist(s16.a) orelse return null;
                const hk_s = hoistMatchesScratch(plan.hoists[hs].kind) orelse return null;
                if (!plan.hoists[hs].mut) return null;
                const is_imm = s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT;
                if (!is_imm and s16.extra != 0 and s16.extra != super_mod.SCRATCH_SET_EXTRA_FUSED_IDX) return null;
                const ia = aff[s16.b];
                if (!ia.valid or !recordRef(&bp, s16.a, hs, ia.scale, ia.disp, true)) return null;
                if (is_imm) {
                    if (hk_s != .scratch_bool and hk_s != .scratch_u8 and hk_s != .scratch_i32) return null;
                } else {
                    const hk = plan.hoists[hs].kind;
                    const vk_ok = switch (hk) {
                        .scratch_f64 => if (plan.getXmm(s16.dst)) |x| x.kind == .f64 else false,
                        .scratch_f32 => if (plan.getXmm(s16.dst)) |x| x.kind == .f32 else false,
                        .scratch_bool => if (plan.getGpr(s16.dst)) |g| g.kind == .bool_v else false,
                        .scratch_i32 => if (plan.getGpr(s16.dst)) |g| g.kind == .i32 else false,
                        .scratch_u8 => if (plan.getGpr(s16.dst)) |g| (g.kind == .u32 or g.kind == .i32) else false,
                        else => false,
                    };
                    if (!vk_ok) return null;
                }
            },
            regtypes.OP_ARRAY_GET_IC => {
                if (isCtl(&bp, s16.dst)) return null;
                const hs = plan.findHoist(s16.a) orelse return null;
                if (hoistMatchesArray(plan.hoists[hs].kind) == null) return null;
                const ia = aff[s16.b];
                if (!ia.valid or !recordRef(&bp, s16.a, hs, ia.scale, ia.disp, false)) return null;
                if (s16.dst < 256) { aff[s16.dst] = .{}; cval[s16.dst] = .{}; }
            },
            regtypes.OP_ARRAY_SET_IC => {
                const hs = plan.findHoist(s16.a) orelse return null;
                if (!plan.hoists[hs].mut or hoistMatchesArray(plan.hoists[hs].kind) == null) return null;
                const ia = aff[s16.b];
                if (!ia.valid or !recordRef(&bp, s16.a, hs, ia.scale, ia.disp, true)) return null;
                const hk = plan.hoists[hs].kind;
                const vk_ok = switch (hk) {
                    .arr_or_scratch_f64 => if (plan.getXmm(s16.dst)) |x| x.kind == .f64 else false,
                    .arr_or_scratch_f32 => if (plan.getXmm(s16.dst)) |x| x.kind == .f32 else false,
                    .arr_or_scratch_bool => if (plan.getGpr(s16.dst)) |g| g.kind == .bool_v else false,
                    .arr_or_scratch_i32 => if (plan.getGpr(s16.dst)) |g| g.kind == .i32 else false,
                    else => false,
                };
                if (!vk_ok) return null;
            },
            regtypes.OP_FASTCALL_BUILTIN => {
                const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                bp.has_fastcall = true;
                switch (fc_id) {
                    @intFromEnum(regtypes.FastCallId.math_sqrt), @intFromEnum(regtypes.FastCallId.math_abs) => if (plan.getXmm(ins.a) == null) return null,
                    @intFromEnum(regtypes.FastCallId.math_min), @intFromEnum(regtypes.FastCallId.math_max), @intFromEnum(regtypes.FastCallId.vec2f) => if (plan.getXmm(ins.a) == null or plan.getXmm(ins.a + 1) == null) return null,
                    @intFromEnum(regtypes.FastCallId.math_imul) => if (plan.getGpr(ins.a) == null or plan.getGpr(ins.a + 1) == null) return null,
                    @intFromEnum(regtypes.FastCallId.math_clz32) => if (plan.getGpr(ins.a) == null) return null,
                    @intFromEnum(regtypes.FastCallId.math_fround) => {
                        if (plan.getXmm(ins.a) == null) { const ga = plan.getGpr(ins.a) orelse return null; if (ga.kind != .i32) return null; }
                    },
                    else => return null,
                }
                if (isCtl(&bp, ins.dst)) return null;
                aff[ins.dst] = .{}; cval[ins.dst] = .{};
            },
            @intFromEnum(Op.byte_op) => {
                if (s16.dst != 0xFFFF and isCtl(&bp, s16.dst)) return null;
                const ci = plan.findCursorView(s16.a) orelse return null;
                const bm = rt_mod.binary_codec;
                const bop: u16 = @truncate(@as(u32, @bitCast(s16.imm32)));
                const is_write = switch (bop) {
                    bm.BYTE_OP_WRITE_U8, bm.BYTE_OP_WRITE_I8, bm.BYTE_OP_WRITE_U16_LE, bm.BYTE_OP_WRITE_U16_BE, bm.BYTE_OP_WRITE_I16_LE, bm.BYTE_OP_WRITE_I16_BE, bm.BYTE_OP_WRITE_I32_LE, bm.BYTE_OP_WRITE_I32_BE, bm.BYTE_OP_WRITE_U32_LE, bm.BYTE_OP_WRITE_U32_BE, bm.BYTE_OP_WRITE_F32_LE, bm.BYTE_OP_WRITE_F32_BE => true,
                    else => false,
                };
                if (is_write) {
                    if (bop == bm.BYTE_OP_WRITE_F32_LE or bop == bm.BYTE_OP_WRITE_F32_BE) {
                        if ((plan.getXmm(s16.b) orelse return null).kind != .f32) return null;
                    } else { const gb = plan.getGpr(s16.b) orelse return null; if (gb.kind != .i32 and gb.kind != .u32) return null; }
                }
                const w: u32 = switch (bop) {
                    bm.BYTE_OP_READ_U8, bm.BYTE_OP_READ_I8, bm.BYTE_OP_WRITE_U8, bm.BYTE_OP_WRITE_I8 => 1,
                    bm.BYTE_OP_READ_U16_LE, bm.BYTE_OP_READ_U16_BE, bm.BYTE_OP_READ_I16_LE, bm.BYTE_OP_READ_I16_BE, bm.BYTE_OP_WRITE_U16_LE, bm.BYTE_OP_WRITE_U16_BE, bm.BYTE_OP_WRITE_I16_LE, bm.BYTE_OP_WRITE_I16_BE => 2,
                    bm.BYTE_OP_READ_I32_LE, bm.BYTE_OP_READ_I32_BE, bm.BYTE_OP_READ_U32_LE, bm.BYTE_OP_READ_U32_BE, bm.BYTE_OP_READ_F32_LE, bm.BYTE_OP_READ_F32_BE, bm.BYTE_OP_WRITE_I32_LE, bm.BYTE_OP_WRITE_I32_BE, bm.BYTE_OP_WRITE_U32_LE, bm.BYTE_OP_WRITE_U32_BE, bm.BYTE_OP_WRITE_F32_LE, bm.BYTE_OP_WRITE_F32_BE => 4,
                    else => return null,
                };
                bp.cursor_slot[ci.view_slot] = ci.slot_slot;
                bp.cursor_bytes[ci.view_slot] += w;
                if (s16.dst < 256) {
                    aff[s16.dst] = .{}; cval[s16.dst] = .{};
                    always_tag[s16.dst] = if (is_write) 0 else switch (bop) {
                        bm.BYTE_OP_READ_F32_LE, bm.BYTE_OP_READ_F32_BE => @intFromEnum(ValTag.f32),
                        bm.BYTE_OP_READ_U8, bm.BYTE_OP_READ_U16_LE, bm.BYTE_OP_READ_U16_BE, bm.BYTE_OP_READ_U32_LE, bm.BYTE_OP_READ_U32_BE => @intFromEnum(ValTag.u32),
                        bm.BYTE_OP_READ_I8, bm.BYTE_OP_READ_I16_LE, bm.BYTE_OP_READ_I16_BE, bm.BYTE_OP_READ_I32_LE, bm.BYTE_OP_READ_I32_BE => @intFromEnum(ValTag.i32),
                        else => 0,
                    };
                }
            },
            else => return null,
        }
    }
    if (bp.body_phys == 0) return null;
    return bp;
}
