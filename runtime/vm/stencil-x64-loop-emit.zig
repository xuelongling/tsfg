// SPDX-License-Identifier: MIT
//! x86-64 Stencil 2.0 pinned-loop preheader, helper emitters, and scalar/array/scratch body.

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
const loop_plan = @import("stencil-x64-loop-plan.zig");
const loop_ops = @import("stencil-x64-loop-ops.zig");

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
const StencilCodeBuf = sx.StencilCodeBuf;
const FlushPlan = sx.FlushPlan;
const probeHostHookLayout = sx.probeHostHookLayout;
const R_RAX = sx.R_RAX;
const R_CL_SCRATCH = sx.R_CL_SCRATCH;
const R_RDX = sx.R_RDX;
const R_FS = sx.R_FS;
const R_R9 = sx.R_R9;
const R_R10 = sx.R_R10;
const R_R11 = sx.R_R11;
const R_VALS = sx.R_VALS;
const R_TAGS = sx.R_TAGS;
const R_FUEL = sx.R_FUEL;
const CC_E = sx.CC_E;
const CC_NE = sx.CC_NE;
const CC_B = sx.CC_B;
const CC_AE = sx.CC_AE;
const CC_BE = sx.CC_BE;
const CC_A = sx.CC_A;
const CC_L = sx.CC_L;
const CC_GE = sx.CC_GE;
const CC_LE = sx.CC_LE;
const CC_G = sx.CC_G;
const NaturalLoop = loop_plan.NaturalLoop;
const HoistKind = loop_plan.HoistKind;
const LoopPinPlan = loop_plan.LoopPinPlan;
const BulkLoopPlan = loop_plan.BulkLoopPlan;
const OFF_FS_HOIST_PTRS = loop_plan.OFF_FS_HOIST_PTRS;
const OFF_FS_HOIST_LENS = loop_plan.OFF_FS_HOIST_LENS;
const MAX_HOIST_SLOTS = loop_plan.MAX_HOIST_SLOTS;
const OFF_FS_PHYS_OPS = sx.OFF_FS_PHYS_OPS;
const OFF_FS_PHYS_LIMIT = sx.OFF_FS_PHYS_LIMIT;
const OFF_FS_VM = sx.OFF_FS_VM;
const OFF_FS_VREGS = sx.OFF_FS_VREGS;
const OFF_FS_CUR_VREG_STRIDE = sx.OFF_FS_CUR_VREG_STRIDE;
const OFF_FS_FUEL_ENABLED = sx.OFF_FS_FUEL_ENABLED;
const OFF_FS_SC_EPOCH = sx.OFF_FS_SC_EPOCH;
const OFF_VM_RT = sx.OFF_VM_RT;
const OFF_VM_SCRATCH_CACHE = sx.OFF_VM_SCRATCH_CACHE;
const OFF_RT_BC_SLOTS_PTR = sx.OFF_RT_BC_SLOTS_PTR;
const OFF_RT_BC_SLOTS_LEN = sx.OFF_RT_BC_SLOTS_LEN;
const OFF_BCS_GEN = sx.OFF_BCS_GEN;
const OFF_BCS_BACKING = sx.OFF_BCS_BACKING;
const OFF_BCS_IS_WRITER = sx.OFF_BCS_IS_WRITER;
const OFF_BCS_OFFSET = sx.OFF_BCS_OFFSET;
const OFF_BCS_SCRATCH_HANDLE = sx.OFF_BCS_SCRATCH_HANDLE;
const OFF_SCE_HANDLE = sx.OFF_SCE_HANDLE;
const OFF_SCE_EPOCH = sx.OFF_SCE_EPOCH;
const OFF_SCE_VIEW_PTR = sx.OFF_SCE_VIEW_PTR;
const OFF_SCE_VIEW_LEN = sx.OFF_SCE_VIEW_LEN;
const OFF_SCE_VIEW_KIND = sx.OFF_SCE_VIEW_KIND;
const OFF_SCE_VIEW_MUT = sx.OFF_SCE_VIEW_MUT;
const OFF_OBJ_ID = sx.OFF_OBJ_ID;
const OFF_OBJ_KIND = sx.OFF_OBJ_KIND;
const OFF_OBJ_AUX_U32 = sx.OFF_OBJ_AUX_U32;
const OFF_OBJ_AUX_U32_2 = sx.OFF_OBJ_AUX_U32_2;
const OFF_OBJ_AUX_U64 = sx.OFF_OBJ_AUX_U64;
const OFF_OBJ_BYTES_PTR = sx.OFF_OBJ_BYTES_PTR;
const OFF_OBJ_SCALARS_PTR = sx.OFF_OBJ_SCALARS_PTR;
const OFF_OBJ_SCALARS_LEN = sx.OFF_OBJ_SCALARS_LEN;
const OFF_OBJ_EDGES_PTR = sx.OFF_OBJ_EDGES_PTR;
const OFF_OBJ_EDGES_LEN = sx.OFF_OBJ_EDGES_LEN;

pub fn emitSubR64R64(cb: *StencilCodeBuf, dst: u8, src: u8) void {
    cb.rexOpt(1, src, 0, dst, true);
    cb.b(0x29);
    cb.b(0xC0 | ((src & 7) << 3) | (dst & 7));
}

pub fn emitImulR64R64(cb: *StencilCodeBuf, dst: u8, src: u8) void {
    cb.rexOpt(1, dst, 0, src, true);
    cb.b(0x0F);
    cb.b(0xAF);
    cb.b(0xC0 | ((dst & 7) << 3) | (src & 7));
}

pub fn emitDivR64(cb: *StencilCodeBuf, divisor: u8) void {
    cb.rexOpt(1, 0, 0, divisor, true);
    cb.b(0xF7);
    cb.b(0xF0 | (divisor & 7));
}

pub fn emitMovsxdR64R32(cb: *StencilCodeBuf, dst: u8, src: u8) void {
    cb.rexOpt(1, dst, 0, src, true);
    cb.b(0x63);
    cb.b(0xC0 | ((dst & 7) << 3) | (src & 7));
}

pub fn emitCvtsi2ssR64(cb: *StencilCodeBuf, xmm: u8, gpr: u8) void {
    cb.b(0xF3);
    cb.rexOpt(1, xmm, 0, gpr, true);
    cb.b(0x0F);
    cb.b(0x2A);
    cb.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
}

pub fn emitSelectHoistSlot(cb: *StencilCodeBuf, plan: *const LoopPinPlan, slot: u8, cur_hoist_slot: *i8) void {
    if (plan.hoist_kind == .vregs_base) return;
    const s_i8: i8 = @intCast(slot);
    if (cur_hoist_slot.* == s_i8) return;
    if (cur_hoist_slot.* != (@as(i8, 0x40) | s_i8)) {
        cb.loadR64(R_R10, R_FS, OFF_FS_HOIST_PTRS + @as(i32, slot) * 8);
    }
    cb.loadR32(R_R11, R_FS, OFF_FS_HOIST_LENS + @as(i32, slot) * 4);
    cur_hoist_slot.* = s_i8;
}

pub fn emitSelectHoistPtrOnly(cb: *StencilCodeBuf, plan: *const LoopPinPlan, slot: u8, cur_hoist_slot: *i8) void {
    if (plan.hoist_kind == .vregs_base) return;
    const s_i8: i8 = @intCast(slot);
    const p_i8: i8 = @as(i8, 0x40) | s_i8;
    if (cur_hoist_slot.* == s_i8 or cur_hoist_slot.* == p_i8) return;
    cb.loadR64(R_R10, R_FS, OFF_FS_HOIST_PTRS + @as(i32, slot) * 8);
    // Tag with 0x40: R_R10 holds hoist_ptrs[slot], R_R11 is NOT valid for len checks.
    cur_hoist_slot.* = p_i8;
}

pub fn emitJsMinMaxF64Xmm01(cb: *StencilCodeBuf, is_max: bool) void {
    // Inputs: xmm0 = x, xmm1 = y. Output: xmm0 = strict JS Math.min/max (exact -0.0 & +qNaN).
    cb.ucomisdRR(0, 1);
    const j_nan = cb.jccRel32(0x8A); // jp
    const j_eq = cb.jccRel32(CC_E);
    const j_take_y = cb.jccRel32(if (is_max) CC_B else CC_A);
    const j_done1 = cb.jmpRel32();
    cb.patchRel32Here(j_take_y);
    cb.sseSdRR(0x10, 0, 1);
    const j_done2 = cb.jmpRel32();
    cb.patchRel32Here(j_eq);
    cb.ssePdRR(if (is_max) 0x54 else 0x56, 0, 1); // andpd (max) / orpd (min)
    const j_done3 = cb.jmpRel32();
    cb.patchRel32Here(j_nan);
    cb.movImm64(R_RAX, types.CANON_NAN_F64);
    cb.movqXmmFromGpr(0, R_RAX);
    cb.patchRel32Here(j_done1);
    cb.patchRel32Here(j_done2);
    cb.patchRel32Here(j_done3);
}

pub fn emitF32ClampScalar012(cb: *StencilCodeBuf) void {
    // Inputs: xmm0 = x, xmm1 = lo, xmm2 = hi. Output: xmm0 = f32Clamp(x, lo, hi).
    cb.ucomissRR(0, 1);
    const j_nan1 = cb.jccRel32(0x8A);
    cb.ucomissRR(0, 2);
    const j_nan2 = cb.jccRel32(0x8A);
    cb.ucomissRR(0, 1);
    const j_lo = cb.jccRel32(CC_B);
    cb.ucomissRR(0, 2);
    const j_hi = cb.jccRel32(CC_A);
    const j_done1 = cb.jmpRel32();
    cb.patchRel32Here(j_lo);
    cb.sseSsRR(0x10, 0, 1);
    const j_done2 = cb.jmpRel32();
    cb.patchRel32Here(j_hi);
    cb.sseSsRR(0x10, 0, 2);
    const j_done3 = cb.jmpRel32();
    cb.patchRel32Here(j_nan1);
    cb.patchRel32Here(j_nan2);
    cb.movImm32z(R_RAX, types.CANON_NAN_F32);
    cb.movdXmmFromGpr(0, R_RAX);
    cb.patchRel32Here(j_done1);
    cb.patchRel32Here(j_done2);
    cb.patchRel32Here(j_done3);
}

pub fn emitLoadVec2Low(cb: *StencilCodeBuf, xmm: u8, base: u8, disp: i32) void {
    cb.b(0xF3);
    cb.rexOpt(0, xmm, 0, base, false);
    cb.b(0x0F);
    cb.b(0x7E);
    cb.modrmDisp(xmm, base, disp);
}

pub fn emitStoreVec2Low(cb: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
    cb.b(0x66);
    cb.rexOpt(0, xmm, 0, base, false);
    cb.b(0x0F);
    cb.b(0xD6);
    cb.modrmDisp(xmm, base, disp);
}

pub fn emitVec2fClampRegs(cb: *StencilCodeBuf, tmp_gpr: u8, v_disp: i32, lo_disp: i32, hi_disp: i32, dst_disp: i32) void {
    // Lane x
    cb.sseSsMem(0x10, 0, R_VALS, v_disp);
    cb.sseSsMem(0x10, 1, R_VALS, lo_disp);
    cb.sseSsMem(0x10, 2, R_VALS, hi_disp);
    emitF32ClampScalar012(cb);
    cb.movdGprFromXmm(tmp_gpr, 0);
    // Lane y
    cb.sseSsMem(0x10, 0, R_VALS, v_disp + 4);
    cb.sseSsMem(0x10, 1, R_VALS, lo_disp + 4);
    cb.sseSsMem(0x10, 2, R_VALS, hi_disp + 4);
    emitF32ClampScalar012(cb);
    cb.movdGprFromXmm(R_RAX, 0);
    cb.storeR32(R_VALS, dst_disp, tmp_gpr);
    cb.storeR32(R_VALS, dst_disp + 4, R_RAX);
}

pub fn emitPinnedLoopLoadGpr(cb: *StencilCodeBuf, plan: *const LoopPinPlan, dst: u8, bc_reg: u16) void {
    if (plan.getGpr(bc_reg)) |g| {
        cb.movR32R32(dst, g.phys);
    } else {
        cb.loadR32(dst, R_VALS, @as(i32, bc_reg) * 8);
    }
}

pub fn emitPinnedLoopStoreGpr(cb: *StencilCodeBuf, plan: *LoopPinPlan, bc_reg: u16, src: u8) void {
    if (plan.getGprMut(bc_reg)) |g| {
        cb.movR32R32(g.phys, src);
        g.dirty = true;
        plan.dirty_gpr_mask |= (@as(u16, 1) << @intCast(g.phys));
    } else {
        cb.storeR64(R_VALS, @as(i32, bc_reg) * 8, src);
    }
}

pub fn emitPinnedLoopLoadF64(cb: *StencilCodeBuf, plan: *const LoopPinPlan, dst_xmm: u8, bc_reg: u16) void {
    if (plan.getXmm(bc_reg)) |x| {
        if (dst_xmm != x.phys) cb.sseSdRR(0x10, dst_xmm, x.phys);
    } else {
        cb.sseSdMem(0x10, dst_xmm, R_VALS, @as(i32, bc_reg) * 8);
    }
}

pub fn emitPinnedLoopLoadF32(cb: *StencilCodeBuf, plan: *const LoopPinPlan, dst_xmm: u8, bc_reg: u16) void {
    if (plan.getXmm(bc_reg)) |x| {
        if (dst_xmm != x.phys) cb.sseSsRR(0x10, dst_xmm, x.phys);
    } else {
        cb.sseSsMem(0x10, dst_xmm, R_VALS, @as(i32, bc_reg) * 8);
    }
}

pub fn emitPinnedLoopStoreF64(cb: *StencilCodeBuf, plan: *LoopPinPlan, bc_reg: u16, src_xmm: u8, may_nan: bool) void {
    if (plan.getXmmMut(bc_reg)) |x| {
        if (x.phys != src_xmm) cb.sseSdRR(0x10, x.phys, src_xmm);
        x.dirty = true;
        const bit = @as(u16, 1) << @intCast(x.phys);
        plan.dirty_xmm_mask |= bit;
        if (may_nan) {
            x.unwashed = true;
            plan.unwashed_nan_mask |= bit;
        }
    } else {
        // Unpinned spill to vals[] MUST canonicalize NaN!
        if (may_nan) cb.canonF64XmmInPlace(src_xmm);
        cb.sseSdStore(R_VALS, @as(i32, bc_reg) * 8, src_xmm);
    }
}

pub fn emitPinnedLoopStoreF32(cb: *StencilCodeBuf, plan: *LoopPinPlan, bc_reg: u16, src_xmm: u8, may_nan: bool) void {
    if (plan.getXmmMut(bc_reg)) |x| {
        if (x.phys != src_xmm) cb.sseSsRR(0x10, x.phys, src_xmm);
        x.dirty = true;
        const bit = @as(u16, 1) << @intCast(x.phys);
        plan.dirty_xmm_mask |= bit;
        if (may_nan) {
            x.unwashed = true;
            plan.unwashed_nan_mask |= bit;
        }
    } else {
        if (may_nan) cb.canonF32XmmInPlace(src_xmm);
        cb.movdGprFromXmm(R_RAX, src_xmm);
        cb.storeR64(R_VALS, @as(i32, bc_reg) * 8, R_RAX);
    }
}

pub fn emitPinnedLoopScratchCacheResolve(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    plan: *const LoopPinPlan,
    span_reg: u16,
    idx_reg: u16,
    const_idx: ?u32,
    check_idx_tag: bool,
    require_mut: bool,
    pc: usize,
    cur_blk_start: u16,
    cur_blk_cost: u16,
) !void {
    if (plan.hoist_kind == .vregs_base) {
        cb.movqXmmFromGpr(2, R_R10);
        cb.movqXmmFromGpr(3, R_R11);
    }
    cb.cmpMem8Imm8(R_TAGS, @intCast(span_reg), @intFromEnum(ValTag.scratch_span));
    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    cb.loadR64(R_RAX, R_VALS, @as(i32, span_reg) * 8);
    cb.testR64R64(R_RAX, R_RAX);
    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    cb.movR64R64(R_R11, R_RAX);
    cb.shrR64Imm8(R_R11, 5);
    cb.xorR64R64(R_R11, R_RAX);
    cb.andR32Imm32(R_R11, 31);
    cb.imulR64Imm(R_R11, R_R11, @sizeOf(interp.ScratchCacheEntry));
    cb.loadR64(R_R10, R_FS, OFF_FS_VM);
    cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
    cb.addR64R64(R_R10, R_R11);
    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    if (require_mut) {
        cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
        try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    }
    if (const_idx) |ci| {
        cb.movImm32z(R_R11, ci);
    } else {
        if (check_idx_tag and plan.getGpr(idx_reg) == null) {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(idx_reg));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ok_i = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
            cb.patchRel32Here(ok_i);
        }
        emitPinnedLoopLoadGpr(cb, plan, R_R11, idx_reg);
    }
    cb.cmpR32Mem(R_R11, R_R10, OFF_SCE_VIEW_LEN);
    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
    cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
}

pub fn emitPinnedLoopScratchGetInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    plan: *LoopPinPlan,
    span_reg: u16,
    idx_reg: u16,
    dst_reg: u16,
    const_idx: ?u32,
    check_idx_tag: bool,
    write_tag: bool,
    pc: usize,
    cur_blk_start: u16,
    cur_blk_cost: u16,
) !void {
    try emitPinnedLoopScratchCacheResolve(cb, alloc, plan, span_reg, idx_reg, const_idx, check_idx_tag, false, pc, cur_blk_start, cur_blk_cost);
    if (plan.getXmm(dst_reg)) |xd| {
        if (xd.kind == .f64) {
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
            cb.sseSdIdx(0x10, xd.phys, R_R10, R_R11, 3);
            plan.markDirtyXmm(dst_reg, false);
            if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.f64));
        } else {
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
            cb.sseSsIdx(0x10, xd.phys, R_R10, R_R11, 2);
            plan.markDirtyXmm(dst_reg, false);
            if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.f32));
        }
    } else if (plan.getGpr(dst_reg) != null) {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
        const k_i32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
        const k_u32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
        const k_u8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
        const k_i8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        cb.loadIdxU8z(R_R11, R_R10, R_R11);
        cb.xorR32R32(R_RAX, R_RAX);
        cb.testR32R32(R_R11, R_R11);
        cb.setccR8(0x95, R_RAX);
        emitPinnedLoopStoreGpr(cb, plan, dst_reg, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.bool));
        const e1 = cb.jmpRel32();
        cb.patchRel32Here(k_i8);
        cb.loadIdxI8Scale(R_RAX, R_R10, R_R11, 0);
        emitPinnedLoopStoreGpr(cb, plan, dst_reg, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.i32));
        const e2 = cb.jmpRel32();
        cb.patchRel32Here(k_u8);
        cb.loadIdxU8z(R_RAX, R_R10, R_R11);
        emitPinnedLoopStoreGpr(cb, plan, dst_reg, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.u32));
        const e3 = cb.jmpRel32();
        cb.patchRel32Here(k_i32);
        cb.loadIdxR32(R_RAX, R_R10, R_R11);
        emitPinnedLoopStoreGpr(cb, plan, dst_reg, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.i32));
        const e4 = cb.jmpRel32();
        cb.patchRel32Here(k_u32);
        cb.loadIdxR32(R_RAX, R_R10, R_R11);
        emitPinnedLoopStoreGpr(cb, plan, dst_reg, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.u32));
        cb.patchRel32Here(e1);
        cb.patchRel32Here(e2);
        cb.patchRel32Here(e3);
        cb.patchRel32Here(e4);
    } else {
        const sdst: i32 = @as(i32, dst_reg) * 8;
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
        const k_f64 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
        const k_i32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
        const k_u32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
        const k_f32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
        const k_u8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
        const k_i8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        cb.loadIdxU8z(R_R11, R_R10, R_R11);
        cb.xorR32R32(R_RAX, R_RAX);
        cb.testR32R32(R_R11, R_R11);
        cb.setccR8(0x95, R_RAX);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.bool));
        const e1 = cb.jmpRel32();
        cb.patchRel32Here(k_i8);
        cb.loadIdxI8Scale(R_RAX, R_R10, R_R11, 0);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.i32));
        const e2 = cb.jmpRel32();
        cb.patchRel32Here(k_u8);
        cb.loadIdxU8z(R_RAX, R_R10, R_R11);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.u32));
        const e3 = cb.jmpRel32();
        cb.patchRel32Here(k_f64);
        cb.loadIdxR64(R_RAX, R_R10, R_R11);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.f64));
        const e4 = cb.jmpRel32();
        cb.patchRel32Here(k_i32);
        cb.loadIdxR32(R_RAX, R_R10, R_R11);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.i32));
        const e5 = cb.jmpRel32();
        cb.patchRel32Here(k_u32);
        cb.loadIdxR32(R_RAX, R_R10, R_R11);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.u32));
        const e6 = cb.jmpRel32();
        cb.patchRel32Here(k_f32);
        cb.loadIdxR32(R_RAX, R_R10, R_R11);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.f32));
        cb.patchRel32Here(e1);
        cb.patchRel32Here(e2);
        cb.patchRel32Here(e3);
        cb.patchRel32Here(e4);
        cb.patchRel32Here(e5);
        cb.patchRel32Here(e6);
    }
    if (plan.hoist_kind == .vregs_base) {
        cb.movqGprFromXmm(R_R10, 2);
        cb.movqGprFromXmm(R_R11, 3);
    }
}

pub fn emitPinnedLoopScratchSetInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    plan: *const LoopPinPlan,
    span_reg: u16,
    idx_reg: u16,
    val_reg: u16,
    imm_int: ?u32,
    check_idx_tag: bool,
    check_val_tag: bool,
    val_tag_hint: ?u8,
    pc: usize,
    cur_blk_start: u16,
    cur_blk_cost: u16,
) !void {
    try emitPinnedLoopScratchCacheResolve(cb, alloc, plan, span_reg, idx_reg, null, check_idx_tag, true, pc, cur_blk_start, cur_blk_cost);
    if (imm_int) |imm_u| {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
        const k_u8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
        const k_i8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
        const k_bool = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
        const k_i32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        cb.patchRel32Here(k_i32);
        cb.movImm32z(R_RAX, imm_u);
        cb.storeIdxR32(R_R10, R_R11, R_RAX);
        const e1 = cb.jmpRel32();
        cb.patchRel32Here(k_bool);
        cb.movImm32z(R_RAX, if (imm_u != 0) 1 else 0);
        cb.storeIdxU8(R_R10, R_R11, R_RAX);
        const e2 = cb.jmpRel32();
        cb.patchRel32Here(k_u8);
        cb.patchRel32Here(k_i8);
        cb.movImm32z(R_RAX, imm_u & 0xFF);
        cb.storeIdxU8(R_R10, R_R11, R_RAX);
        cb.patchRel32Here(e1);
        cb.patchRel32Here(e2);
    } else if (val_tag_hint == @intFromEnum(ValTag.f64)) {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        if (check_val_tag and plan.getXmm(val_reg) == null) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        }
        emitPinnedLoopLoadF64(cb, plan, 0, val_reg);
        cb.canonF64XmmInPlace(0);
        cb.sseSdStoreIdx(R_R10, R_R11, 3, 0);
    } else if (val_tag_hint == @intFromEnum(ValTag.f32)) {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        if (check_val_tag and plan.getXmm(val_reg) == null) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        }
        emitPinnedLoopLoadF32(cb, plan, 0, val_reg);
        cb.canonF32XmmInPlace(0);
        cb.sseSsStoreIdx(R_R10, R_R11, 2, 0);
    } else {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
        const k_f64 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
        const k_f32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
        const k_i32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
        const k_u32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
        const k_u8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
        const k_i8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        if (check_val_tag and plan.getGpr(val_reg) == null) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.bool));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        }
        emitPinnedLoopLoadGpr(cb, plan, R_RAX, val_reg);
        cb.testR32R32(R_RAX, R_RAX);
        cb.setccR8(0x95, R_RAX);
        cb.andR32Imm32(R_RAX, 1);
        cb.storeIdxU8(R_R10, R_R11, R_RAX);
        const e1 = cb.jmpRel32();
        cb.patchRel32Here(k_u8);
        cb.patchRel32Here(k_i8);
        if (check_val_tag and plan.getGpr(val_reg) == null) {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(val_reg));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            const ok1 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
            cb.patchRel32Here(ok1);
        }
        emitPinnedLoopLoadGpr(cb, plan, R_RAX, val_reg);
        cb.storeIdxU8(R_R10, R_R11, R_RAX);
        const e2 = cb.jmpRel32();
        cb.patchRel32Here(k_i32);
        cb.patchRel32Here(k_u32);
        if (check_val_tag and plan.getGpr(val_reg) == null) {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(val_reg));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ok4 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
            cb.patchRel32Here(ok4);
        }
        emitPinnedLoopLoadGpr(cb, plan, R_RAX, val_reg);
        cb.storeIdxR32(R_R10, R_R11, R_RAX);
        const e3 = cb.jmpRel32();
        cb.patchRel32Here(k_f32);
        if (check_val_tag and plan.getXmm(val_reg) == null) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        }
        emitPinnedLoopLoadF32(cb, plan, 0, val_reg);
        cb.canonF32XmmInPlace(0);
        cb.sseSsStoreIdx(R_R10, R_R11, 2, 0);
        const e4 = cb.jmpRel32();
        cb.patchRel32Here(k_f64);
        if (check_val_tag and plan.getXmm(val_reg) == null) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        }
        emitPinnedLoopLoadF64(cb, plan, 0, val_reg);
        cb.canonF64XmmInPlace(0);
        cb.sseSdStoreIdx(R_R10, R_R11, 3, 0);
        cb.patchRel32Here(e1);
        cb.patchRel32Here(e2);
        cb.patchRel32Here(e3);
        cb.patchRel32Here(e4);
    }
    if (plan.hoist_kind == .vregs_base) {
        cb.movqGprFromXmm(R_R10, 2);
        cb.movqGprFromXmm(R_R11, 3);
    }
}

pub fn emitLoopBranchOutOrIn(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    fn_idx: u32,
    blocks: []const BlockMeta,
    loop: NaturalLoop,
    bc_pc: usize,
    bs: u16,
    bc_cost: u16,
    tgt_pc: usize,
    flush_idx: u32,
) !void {
    if (tgt_pc >= loop.hdr_pc and tgt_pc <= loop.latch_pc) {
        // Intra-loop branch or backedge: ZERO flush, ZERO shuffle, ZERO NaN wash!
        const tgt_cost: i32 = @intCast(blocks[tgt_pc].phys_cost);
        cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
        cb.aluR64Imm(0, R_RAX, tgt_cost);
        cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        try cb.emitDeoptTgtJcc(alloc, CC_A, bc_pc, bs, bc_cost, tgt_pc);
        if (tgt_pc == loop.hdr_pc) {
            // Jump directly to `loop_body_hdr` (skip preheader reload!)
            const po = cb.jmpRel32();
            try cb.bc_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = fn_idx | 0x8000_0000, .tgt_pc = @intCast(tgt_pc) });
        } else {
            try cb.emitBcJmp(alloc, fn_idx, tgt_pc);
        }
    } else {
        // Exiting loop -> cold_buf flush trailer (flushes dirty GPRs & XMMs + lazy +qNaN wash!)
        const po = cb.jmpRel32();
        try cb.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = bs,
            .blk_cost = bc_cost,
            .slot = .deopt_tgt,
            .deopt_tgt_pc = @intCast(blocks[tgt_pc].phys_cost),
            .flush_plan_idx = flush_idx,
            .jump_to_bc_fn = fn_idx, .jump_to_bc_pc = @intCast(tgt_pc),
            .in_ras = cb.in_ras, .ras_fn_idx = cb.ras_fn_idx,
        });
    }
}

pub fn emitLoopCondBranch(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    fn_idx: u32,
    blocks: []const BlockMeta,
    loop: NaturalLoop,
    bc_pc: usize,
    bs: u16,
    bc_cost: u16,
    take_cc: u8,
    tgt_pc: usize,
    flush_idx: u32,
) !void {
    const take_off = cb.jccRel32(take_cc);
    try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, bc_pc, bs, bc_cost, bc_pc + 1, flush_idx);
    cb.patchRel32Here(take_off);
    try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, bc_pc, bs, bc_cost, tgt_pc, flush_idx);
}


pub fn emitPinnedLoop(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    fn_idx: u32,
    f: *const bc.VerifiedFunction,
    loop: NaturalLoop,
    plan_in: LoopPinPlan,
    is_tgt: []const bool,
    is_leader: []const bool,
    pc_offs: []u64,
    hdr_body_offs: *std.AutoHashMapUnmanaged(u64, u32),
) !void {
    var plan = plan_in;
    const ops = f.predecoded.inst8_stream;
    const blocks = f.predecoded.fused_blocks;

    // Pre-scan float/vec ops to populate conservative `unwashed_nan_mask` for exit flush stubs.
    var scan_pc = loop.hdr_pc;
    while (scan_pc <= loop.latch_pc) : (scan_pc += 1) {
        const ins = ops[scan_pc];
        const s16 = f.predecoded.fused_stream[scan_pc];
        switch (ins.op) {
            regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS,
            regtypes.OP_NEG_F64_SS, regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS,
            regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS,
            regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => {
                if (plan.getXmm(ins.dst)) |x| {
                    plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                }
            },
            regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra)));
                if (ak != .add_i32 and ak != .sub_i32 and ak != .mul_i32) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            regtypes.OP_SUPER_ARITH2_SS => {
                const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
                if (ak0 != .add_i32 and ak0 != .sub_i32 and ak0 != .mul_i32) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            @intFromEnum(Op.conv_scalar) => {
                const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
                if (conv != .bits_u32_to_f32 and conv != .bits_i32_to_f32) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            regtypes.OP_FASTCALL_BUILTIN => {
                const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                if (fc_id == @intFromEnum(regtypes.FastCallId.math_sqrt) or fc_id == @intFromEnum(regtypes.FastCallId.math_fround)) {
                    if (plan.getXmm(ins.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            @intFromEnum(Op.math_unary) => {
                const mop: u32 = @bitCast(s16.imm32);
                if (mop == @intFromEnum(bc.MathUnaryOp.sqrt) or mop == @intFromEnum(bc.MathUnaryOp.abs)) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            regtypes.OP_COLD_SIDECAR => {
                if (s16.op == @intFromEnum(Op.neg_f32)) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            @intFromEnum(Op.super_field_get_ic_arith) => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
                if (ak == .add_f64 or ak == .sub_f64 or ak == .mul_f64) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            @intFromEnum(Op.vec_field_get) => {
                if ((@as(u32, @bitCast(ins.imm32)) & regtypes.VEC_FIELD_IMM_VREG_BIT) == 0) {
                    if (plan.getXmm(ins.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            else => {},
        }
    }

    // Fixed-point propagation of `unwashed_nan_mask` across OP_MOV_SS / Op.mov (fix #608 #1).
    var nan_changed = true;
    while (nan_changed) {
        nan_changed = false;
        scan_pc = loop.hdr_pc;
        while (scan_pc <= loop.latch_pc) : (scan_pc += 1) {
            const mins = ops[scan_pc];
            const ms16 = f.predecoded.fused_stream[scan_pc];
            const is_copy = mins.op == regtypes.OP_MOV_SS or mins.op == @intFromEnum(Op.mov);
            const is_bitcast_copy = mins.op == @intFromEnum(Op.conv_scalar) and blk: {
                const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(ms16.imm32)));
                break :blk conv == .bits_u32_to_f32 or conv == .bits_i32_to_f32;
            };
            if (is_copy or is_bitcast_copy) {
                const src_r: u16 = if (is_copy) mins.a else ms16.a;
                const dst_r: u16 = if (is_copy) mins.dst else ms16.dst;
                if (plan.getXmm(src_r)) |xa| {
                    if ((plan.unwashed_nan_mask & (@as(u16, 1) << @intCast(xa.phys))) != 0) {
                        if (plan.getXmm(dst_r)) |xd| {
                            const dbit = @as(u16, 1) << @intCast(xd.phys);
                            if ((plan.unwashed_nan_mask & dbit) == 0) {
                                plan.unwashed_nan_mask |= dbit;
                                nan_changed = true;
                            }
                        }
                    }
                }
            }
        }
    }

    // Reserve FlushPlan index now (and update with final masks after emit).
    const flush_idx: u32 = @intCast(cb.flush_plans.items.len);
    try cb.flush_plans.append(alloc, plan.snapshotFlushPlan());
    // Preheader uses NO active flush plan (nothing pinned is loaded yet until end of preheader!).
    const saved_active_fp = cb.active_flush_plan_idx;
    cb.active_flush_plan_idx = std.math.maxInt(u32);
    defer cb.active_flush_plan_idx = saved_active_fp;

    // 1. PREHEADER (entry point for `all_pc_offsets[fi][hdr_pc]`!)
    while ((cb.pos & 15) != 0) cb.b(0x90);
    const hdr_bs: u16 = @intCast(loop.hdr_pc);
    const hdr_cost: u16 = blocks[loop.hdr_pc].phys_cost;
    pc_offs[loop.hdr_pc] = (@as(u64, hdr_bs) << 48) | (@as(u64, hdr_cost) << 32) | @as(u64, @as(u32, @intCast(cb.pos)));

    // Helper: validate & hoist one invariant array/span/byte_cursor into `LoopFrameState.hoist_ptrs[s]` / `hoist_lens[s]`.
    // On guard miss, fall back cleanly to `.deopt_mid` (unfused interpreter, guaranteed no infinite loop!).
    if (plan.hoist_kind == .vregs_base) {
        cb.cmpMem32Imm32(R_FS, OFF_FS_CUR_VREG_STRIDE, 0);
        try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
        var ii: usize = 0;
        while (ii < plan.inv_vreg_len) : (ii += 1) {
            const vbc = plan.inv_vreg_bc[ii];
            const vtg = plan.inv_vreg_tag[ii];
            cb.cmpMem8Imm8(R_TAGS, @intCast(vbc), vtg);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.testMem64Imm32(R_VALS, @as(i32, vbc) * 8 + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
        }
        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
    } else if (plan.hoist_len > 0) {
        var hs_i: usize = 0;
        while (hs_i < plan.hoist_len) : (hs_i += 1) {
            const hslot = plan.hoists[hs_i];
            if (hslot.kind == .byte_cursor_slot) continue; // populated alongside byte_cursor_view_*
            switch (hslot.kind) {
                .byte_cursor_view_ro, .byte_cursor_view_rw => {
                    const bm = rt_mod.binary_codec;
                    const is_rw = hslot.kind == .byte_cursor_view_rw;
                    const off_rt_arena_buf_ptr: i32 = @offsetOf(rt_mod.R06Runtime, "arena") + @offsetOf(values.ValueArena, "buf");
                    const off_rt_arena_buf_len: i32 = off_rt_arena_buf_ptr + 8;
                    const off_rt_arena_slots_ptr: i32 = @offsetOf(rt_mod.R06Runtime, "arena") + @offsetOf(values.ValueArena, "slots");
                    const off_rt_arena_slot_count: i32 = @offsetOf(rt_mod.R06Runtime, "arena") + @offsetOf(values.ValueArena, "slot_count");
                    const off_sm_gen: i32 = @offsetOf(values.ScratchSlotMeta, "generation");
                    const off_sm_byte_off: i32 = @offsetOf(values.ScratchSlotMeta, "byte_offset");
                    const off_sm_byte_len: i32 = @offsetOf(values.ScratchSlotMeta, "byte_len");
                    const off_sm_len: i32 = @offsetOf(values.ScratchSlotMeta, "len");
                    const off_sm_elem_kind: i32 = @offsetOf(values.ScratchSlotMeta, "elem_kind");
                    const off_sm_is_mut: i32 = @offsetOf(values.ScratchSlotMeta, "is_mut");

                    cb.loadU8z(R_RAX, R_TAGS, @intCast(hslot.reg));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.byte_reader));
                    const ok_br = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.byte_writer));
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.patchRel32Here(ok_br);
                    cb.loadR64(R_RAX, R_VALS, @as(i32, hslot.reg) * 8);
                    cb.movR64R64(R_R9, R_RAX);
                    cb.shrR64Imm8(R_R9, 32);
                    cb.testR32R32(R_R9, R_R9);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.b(0x89); cb.b(0xC0); // mov %eax, %eax (zero-ext handle idx)
                    cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                    cb.loadR64(R_R10, R_R10, OFF_VM_RT); // %r10 = *R06Runtime
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_RT_BC_SLOTS_LEN);
                    try cb.emitColdJcc(alloc, CC_AE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.loadR64(R_R11, R_R10, OFF_RT_BC_SLOTS_PTR);
                    cb.imulR64Imm(R_RAX, R_RAX, @sizeOf(bm.ByteCursorSlot));
                    cb.addR64R64(R_R11, R_RAX); // %r11 = *ByteCursorSlot
                    cb.cmpR32Mem(R_R9, R_R11, OFF_BCS_GEN);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem8Imm8(R_R11, OFF_BCS_BACKING, @intFromEnum(bm.BackingKind.scratch_span));
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    if (is_rw) {
                        cb.cmpMem8Imm8(R_R11, OFF_BCS_IS_WRITER, 0);
                        try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    }
                    // Save slot_ptr directly into hoist_ptrs[pair_slot].
                    cb.storeR64(R_FS, OFF_FS_HOIST_PTRS + @as(i32, hslot.pair_slot) * 8, R_R11);
                    cb.storeImm32_32(R_FS, OFF_FS_HOIST_LENS + @as(i32, hslot.pair_slot) * 4, if (is_rw) 1 else 0);
                    // Resolve `slot.scratch_handle` directly against `rt.arena` (avoids cold `vm.scratch_cache` miss!).
                    // Bail if `gen32` has bit 31 set (worker thread arena handle).
                    cb.loadR64(R_RAX, R_R11, OFF_BCS_SCRATCH_HANDLE);
                    cb.movR64R64(R_R9, R_RAX);
                    cb.shrR64Imm8(R_R9, 32); // gen32
                    cb.testR32R32(R_R9, R_R9);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.testR32Imm32(R_R9, @bitCast(@as(u32, 0x8000_0000)));
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.b(0x89); cb.b(0xC0); // mov %eax, %eax (zero-ext slot_idx)
                    cb.cmpR32Mem(R_RAX, R_R10, off_rt_arena_slot_count);
                    try cb.emitColdJcc(alloc, CC_AE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.loadR64(R_R11, R_R10, off_rt_arena_slots_ptr);
                    cb.imulR64Imm(R_RAX, R_RAX, @sizeOf(values.ScratchSlotMeta));
                    cb.addR64R64(R_R11, R_RAX); // %r11 = *ScratchSlotMeta
                    cb.cmpR32Mem(R_R9, R_R11, off_sm_gen);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem8Imm8(R_R11, off_sm_elem_kind, values.SCRATCH_ELEM_U8);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    if (is_rw) {
                        cb.cmpMem8Imm8(R_R11, off_sm_is_mut, 0);
                        try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    }
                    // Verify `u64(meta.byte_offset) + u64(meta.byte_len) <= rt.arena.buf.len`.
                    cb.loadR32(R_RAX, R_R11, off_sm_byte_off);
                    cb.loadR32(R_R9, R_R11, off_sm_byte_len);
                    cb.movqXmmFromGpr(0, R_RAX); // save byte_offset
                    cb.addR64R64(R_R9, R_RAX);
                    cb.cmpR64Mem(R_R9, R_R10, off_rt_arena_buf_len);
                    try cb.emitColdJcc(alloc, CC_A, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    // Also check `meta.len <= meta.byte_len` (guaranteed for valid U8 scratch slot; safe guard).
                    cb.loadR32(R_R9, R_R11, off_sm_len);
                    cb.cmpR32Mem(R_R9, R_R11, off_sm_byte_len);
                    try cb.emitColdJcc(alloc, CC_A, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.loadR64(R_R10, R_R10, off_rt_arena_buf_ptr);
                    cb.movqGprFromXmm(R_RAX, 0);
                    cb.addR64R64(R_R10, R_RAX); // %r10 = view_ptr
                    cb.movR32R32(R_R11, R_R9); // %r11 = view_len
                },
                .arr_i32, .arr_f64, .arr_bool => {
                    const want_kind: i32 = switch (hslot.kind) {
                        .arr_i32 => 6,
                        .arr_f64 => 11,
                        else => 3,
                    };
                    cb.cmpMem8Imm8(R_TAGS, @intCast(hslot.reg), @intFromEnum(ValTag.array));
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.loadR64(R_R10, R_VALS, @as(i32, hslot.reg) * 8);
                    cb.testR64R64(R_R10, R_R10);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, want_kind);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    if (hslot.mut) {
                        cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                        try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    }
                    cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                },
                .arr_or_scratch_i32, .arr_or_scratch_f32, .arr_or_scratch_f64, .arr_or_scratch_bool => {
                    const want_kind: i32 = switch (hslot.kind) {
                        .arr_or_scratch_i32 => 6,
                        .arr_or_scratch_f32 => 8,
                        .arr_or_scratch_bool => 3,
                        else => 11,
                    };
                    const want_ek: u8 = switch (hslot.kind) {
                        .arr_or_scratch_i32 => values.SCRATCH_ELEM_I32,
                        .arr_or_scratch_f32 => values.SCRATCH_ELEM_F32,
                        .arr_or_scratch_bool => values.SCRATCH_ELEM_BOOL,
                        else => values.SCRATCH_ELEM_F64,
                    };
                    const shift_amt: u8 = if (hslot.kind == .arr_or_scratch_f64) 3 else if (hslot.kind == .arr_or_scratch_bool) 0 else 2;
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(hslot.reg));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
                    const is_arr = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
                    const is_span = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.scratch_span));
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.loadR64(R_RAX, R_VALS, @as(i32, hslot.reg) * 8);
                    cb.testR64R64(R_RAX, R_RAX);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.movR64R64(R_R11, R_RAX);
                    cb.shrR64Imm8(R_R11, 5);
                    cb.xorR64R64(R_R11, R_RAX);
                    cb.andR32Imm32(R_R11, 31);
                    cb.imulR64Imm(R_R11, R_R11, @sizeOf(interp.ScratchCacheEntry));
                    cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                    cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
                    cb.addR64R64(R_R10, R_R11);
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_KIND, want_ek);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    if (hslot.mut) {
                        cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                        try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    }
                    cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                    cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                    const hoist_done1 = cb.jmpRel32();
                    cb.patchRel32Here(is_span);
                    cb.loadR64(R_R10, R_VALS, @as(i32, hslot.reg) * 8);
                    cb.testR64R64(R_R10, R_R10);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.span_obj));
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_SCALARS_LEN, 2);
                    try cb.emitColdJcc(alloc, CC_B, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_EDGES_LEN, 1);
                    try cb.emitColdJcc(alloc, CC_B, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.loadR64(R_R9, R_R10, OFF_OBJ_SCALARS_PTR);
                    cb.loadR64(R_RAX, R_R9, 8);
                    if (hslot.mut) {
                        cb.andR32Imm32(R_RAX, 3);
                        cb.aluR32Imm(7, R_RAX, 3);
                        try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    } else {
                        cb.testR32Imm32(R_RAX, 1);
                        try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    }
                    cb.loadR64(R_R9, R_R9, 0);
                    cb.movR32R32(R_R11, R_R9);
                    cb.shrR64Imm8(R_R9, 32);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
                    cb.loadR64(R_R10, R_R10, 0);
                    cb.testR64R64(R_R10, R_R10);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, want_kind);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.movqXmmFromGpr(0, R_R11);
                    cb.movR64R64(R_RAX, R_R11);
                    cb.addR64R64(R_RAX, R_R9);
                    cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                    cb.cmpR64R64(R_RAX, R_R11);
                    try cb.emitColdJcc(alloc, CC_A, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.movqGprFromXmm(R_R11, 0);
                    if (shift_amt != 0) cb.shlR64Imm8(R_R11, shift_amt);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.addR64R64(R_R10, R_R11);
                    cb.movR64R64(R_R11, R_R9);
                    const hoist_done = cb.jmpRel32();
                    cb.patchRel32Here(is_arr);
                    cb.loadR64(R_R10, R_VALS, @as(i32, hslot.reg) * 8);
                    cb.testR64R64(R_R10, R_R10);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, want_kind);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    if (hslot.mut) {
                        cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                        try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    }
                    cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.patchRel32Here(hoist_done1);
                    cb.patchRel32Here(hoist_done);
                },
                .scratch_f32, .scratch_i32, .scratch_f64, .scratch_u8, .scratch_bool => {
                    const want_ek: u8 = switch (hslot.kind) {
                        .scratch_f32 => values.SCRATCH_ELEM_F32,
                        .scratch_i32 => values.SCRATCH_ELEM_I32,
                        .scratch_f64 => values.SCRATCH_ELEM_F64,
                        .scratch_bool => values.SCRATCH_ELEM_BOOL,
                        else => values.SCRATCH_ELEM_U8,
                    };
                    cb.cmpMem8Imm8(R_TAGS, @intCast(hslot.reg), @intFromEnum(ValTag.scratch_span));
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.loadR64(R_RAX, R_VALS, @as(i32, hslot.reg) * 8);
                    cb.testR64R64(R_RAX, R_RAX);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.movR64R64(R_R11, R_RAX);
                    cb.shrR64Imm8(R_R11, 5);
                    cb.xorR64R64(R_R11, R_RAX);
                    cb.andR32Imm32(R_R11, 31);
                    cb.imulR64Imm(R_R11, R_R11, @sizeOf(interp.ScratchCacheEntry));
                    cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                    cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
                    cb.addR64R64(R_R10, R_R11);
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_KIND, want_ek);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    if (hslot.mut) {
                        cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                        try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                    }
                    cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                    cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                },
                else => unreachable,
            }
            cb.storeR64(R_FS, OFF_FS_HOIST_PTRS + @as(i32, @intCast(hs_i)) * 8, R_R10);
            cb.storeR32(R_FS, OFF_FS_HOIST_LENS + @as(i32, @intCast(hs_i)) * 4, R_R11);
        }
        if (plan.hoist_len == 1) {
            // Single hoisted slot stays resident in (%r10, %r11) for zero extra loads.
            cb.loadR64(R_R10, R_FS, OFF_FS_HOIST_PTRS);
            cb.loadR32(R_R11, R_FS, OFF_FS_HOIST_LENS);
        }
    }

    // Load pinned GPRs and XMMs from vals[] with dynamic-tag preheader guards (Fix #1).
    var gi: usize = 0;
    while (gi < plan.gpr_len) : (gi += 1) {
        const g = plan.gprs[gi];
        if (g.needs_guard) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(g.bc_reg), @intFromEnum(g.kind.toValTag()));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
        }
        cb.loadR32(g.phys, R_VALS, @as(i32, g.bc_reg) * 8);
    }
    var xi: usize = 0;
    while (xi < plan.xmm_len) : (xi += 1) {
        const x = plan.xmms[xi];
        if (x.needs_guard) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(x.bc_reg), @intFromEnum(x.kind.toValTag()));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
        }
        if (x.kind == .f64) {
            cb.sseSdMem(0x10, x.phys, R_VALS, @as(i32, x.bc_reg) * 8);
        } else if (x.kind == .f32) {
            cb.sseSsMem(0x10, x.phys, R_VALS, @as(i32, x.bc_reg) * 8);
        }
    }

    // 2. MULTI-VERSIONED BULK-FUEL + HOISTED-BOUNDS FAST LOOP (falls straight through to exact single-step loop on miss!)
    const sc0 = plan.scratchGpr(0);
    if (plan.bulk) |bp| {
        try emitBulkPreheaderAndLoop(cb, alloc, mod, fn_idx, f, loop, &plan, bp, blocks, is_tgt, is_leader, flush_idx, sc0);
    } else if (try loop_ops.tryEmitFillNullPushLoop(cb, alloc, fn_idx, f, loop, &plan, is_tgt, flush_idx)) {
        // Falls through cleanly on guard miss into the exact single-step loop below.
    }

    // 3. EXACT SINGLE-STEP LOOP BODY (backedge jumps straight here — 0 shuffle, 0 reload, 0 NaN wash!)
    cb.active_flush_plan_idx = flush_idx;
    const body_hdr_off: u32 = @intCast(cb.pos);
    try hdr_body_offs.put(alloc, (@as(u64, fn_idx) << 32) | @as(u64, loop.hdr_pc), body_hdr_off);

    try emitPinnedLoopBody(cb, alloc, mod, fn_idx, f, loop, &plan, is_tgt, is_leader, pc_offs, flush_idx, sc0, false, null, 0);

    // Update FlushPlan with final exact dirty/unwashed masks recorded during emission!
    cb.flush_plans.items[flush_idx] = plan.snapshotFlushPlan();
}

fn emitSse2ArithDirectF64(cb: *StencilCodeBuf, plan: *LoopPinPlan, opb: u8, dst_r: u16, a_r: u16, b_r: u16, is_comm: bool) void {
    if (plan.getXmm(dst_r)) |xd| {
        if (dst_r == a_r) {
            if (plan.getXmm(b_r)) |xb| cb.sseSdRR(opb, xd.phys, xb.phys) else cb.sseSdMem(opb, xd.phys, R_VALS, @as(i32, b_r) * 8);
            plan.markDirtyXmm(dst_r, true);
            return;
        }
        if (is_comm and dst_r == b_r) {
            if (plan.getXmm(a_r)) |xa| cb.sseSdRR(opb, xd.phys, xa.phys) else cb.sseSdMem(opb, xd.phys, R_VALS, @as(i32, a_r) * 8);
            plan.markDirtyXmm(dst_r, true);
            return;
        }
        if (dst_r != b_r) {
            emitPinnedLoopLoadF64(cb, plan, xd.phys, a_r);
            if (plan.getXmm(b_r)) |xb| cb.sseSdRR(opb, xd.phys, xb.phys) else cb.sseSdMem(opb, xd.phys, R_VALS, @as(i32, b_r) * 8);
            plan.markDirtyXmm(dst_r, true);
            return;
        }
    }
    emitPinnedLoopLoadF64(cb, plan, 0, a_r);
    if (plan.getXmm(b_r)) |xb| cb.sseSdRR(opb, 0, xb.phys) else cb.sseSdMem(opb, 0, R_VALS, @as(i32, b_r) * 8);
    emitPinnedLoopStoreF64(cb, plan, dst_r, 0, true);
}

fn emitSse2ArithDirectF32(cb: *StencilCodeBuf, plan: *LoopPinPlan, opb: u8, dst_r: u16, a_r: u16, b_r: u16, is_comm: bool) void {
    if (plan.getXmm(dst_r)) |xd| {
        if (dst_r == a_r) {
            if (plan.getXmm(b_r)) |xb| cb.sseSsRR(opb, xd.phys, xb.phys) else cb.sseSsMem(opb, xd.phys, R_VALS, @as(i32, b_r) * 8);
            plan.markDirtyXmm(dst_r, true);
            return;
        }
        if (is_comm and dst_r == b_r) {
            if (plan.getXmm(a_r)) |xa| cb.sseSsRR(opb, xd.phys, xa.phys) else cb.sseSsMem(opb, xd.phys, R_VALS, @as(i32, a_r) * 8);
            plan.markDirtyXmm(dst_r, true);
            return;
        }
        if (dst_r != b_r) {
            emitPinnedLoopLoadF32(cb, plan, xd.phys, a_r);
            if (plan.getXmm(b_r)) |xb| cb.sseSsRR(opb, xd.phys, xb.phys) else cb.sseSsMem(opb, xd.phys, R_VALS, @as(i32, b_r) * 8);
            plan.markDirtyXmm(dst_r, true);
            return;
        }
    }
    emitPinnedLoopLoadF32(cb, plan, 0, a_r);
    if (plan.getXmm(b_r)) |xb| cb.sseSsRR(opb, 0, xb.phys) else cb.sseSsMem(opb, 0, R_VALS, @as(i32, b_r) * 8);
    emitPinnedLoopStoreF32(cb, plan, dst_r, 0, true);
}

fn emitBulkPreheaderAndLoop(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    fn_idx: u32,
    f: *const bc.VerifiedFunction,
    loop: NaturalLoop,
    plan: *LoopPinPlan,
    bp: BulkLoopPlan,
    blocks: []const BlockMeta,
    is_tgt: []const bool,
    is_leader: []const bool,
    flush_idx: u32,
    sc0: u8,
) !void {
    const idx_p = plan.getGpr(bp.idx_reg).?.phys;
    const bound_p: u8 = if (bp.bound_is_imm) 0 else plan.getGpr(bp.bound_reg).?.phys;
    const stride_p: u8 = if (bp.stride_is_imm) 0 else plan.getGpr(bp.stride_reg).?.phys;
    const need_div = !bp.stride_is_imm or bp.stride_imm != 1;
    // Save %rdx if pinned and we use unsigned 64-bit `div` (`rdx:rax`).
    const rdx_pinned = need_div and blk: {
        var i: usize = 0;
        while (i < plan.gpr_len) : (i += 1) {
            if (plan.gprs[i].phys == R_RDX) break :blk true;
        }
        break :blk false;
    };
    const rdx_eff: u8 = if (rdx_pinned) blk: {
        cb.movqXmmFromGpr(2, R_RDX);
        break :blk R_RDX;
    } else R_RDX;
    _ = rdx_eff;
    var fallback_jmps: [64]u32 = undefined;
    var fb_len: usize = 0;
    const addFb = struct {
        fn add(arr: *[64]u32, len: *usize, po: u32) bool {
            if (len.* >= arr.len) return false;
            arr[len.*] = po;
            len.* += 1;
            return true;
        }
    }.add;

    // 1. Validate stride > 0 (when runtime reg), start < bound (or <=).
    // Keep start in xmm0, last_idx in xmm1, trips in xmm3 (all volatile scratch unused in preheader!).
    if (!bp.stride_is_imm) {
        const sp_src: u8 = if (rdx_pinned and stride_p == R_RDX) blk: {
            cb.movqGprFromXmm(R_R10, 2);
            break :blk R_R10;
        } else stride_p;
        cb.testR32R32(sp_src, sp_src);
        _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(CC_LE));
    }
    const idx_src: u8 = if (rdx_pinned and idx_p == R_RDX) blk: {
        cb.movqGprFromXmm(R_RAX, 2);
        break :blk R_RAX;
    } else idx_p;
    if (bp.is_u32) cb.movR32R32(R_R10, idx_src) else emitMovsxdR64R32(cb, R_R10, idx_src);
    if (bp.bound_is_imm) {
        if (bp.is_u32) {
            cb.movImm32z(R_R11, @bitCast(bp.bound_imm));
        } else {
            cb.movImm64(R_R11, @bitCast(@as(i64, bp.bound_imm)));
        }
    } else {
        const bp_src: u8 = if (rdx_pinned and bound_p == R_RDX) blk: {
            cb.movqGprFromXmm(R_R11, 2);
            break :blk R_R11;
        } else bound_p;
        if (bp.is_u32) cb.movR32R32(R_R11, bp_src) else emitMovsxdR64R32(cb, R_R11, bp_src);
    }
    cb.cmpR64R64(R_R10, R_R11);
    _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(if (bp.is_le) CC_G else CC_GE));
    // Compute max_val in r11: if (!is_le) r11 -= 1 (safe because r10 < r11 in i64/u64!).
    if (!bp.is_le) cb.aluR64Imm(5, R_R11, 1);
    cb.movqXmmFromGpr(0, R_R10); // xmm0 = start (i64/u64)
    cb.movR64R64(R_RAX, R_R11);
    emitSubR64R64(cb, R_RAX, R_R10); // rax = diff = max_val - start >= 0
    if (bp.stride_is_imm and bp.stride_imm == 1) {
        // trips = diff + 1; last_idx = max_val
        cb.movqXmmFromGpr(1, R_R11); // xmm1 = last_idx
        cb.aluR64Imm(0, R_RAX, 1); // rax = trips
        cb.movqXmmFromGpr(3, R_RAX); // xmm3 = trips
        cb.movImm64(R_R10, 1); // r10 = stride
    } else {
        if (bp.stride_is_imm) {
            cb.movImm32z(R_R11, @bitCast(bp.stride_imm));
        } else {
            const sp_src: u8 = if (rdx_pinned and stride_p == R_RDX) blk: {
                cb.movqGprFromXmm(R_R11, 2);
                break :blk R_R11;
            } else stride_p;
            cb.movR32R32(R_R11, sp_src);
        }
        cb.xorR32R32(R_RDX, R_RDX);
        emitDivR64(cb, R_R11); // rax = diff / stride
        cb.movR64R64(R_R10, R_RAX);
        emitImulR64R64(cb, R_R10, R_R11); // r10 = (diff / stride) * stride
        cb.movqGprFromXmm(R_RDX, 0); // start
        cb.addR64R64(R_R10, R_RDX); // r10 = last_idx
        cb.movqXmmFromGpr(1, R_R10);
        cb.aluR64Imm(0, R_RAX, 1); // rax = trips
        cb.movqXmmFromGpr(3, R_RAX);
        cb.movR64R64(R_R10, R_R11); // r10 = stride
    }
    // Wrap-around safety: last_idx + stride <= INT32_MAX (signed) or UINT32_MAX (unsigned).
    cb.movqGprFromXmm(R_R11, 1); // last_idx
    cb.addR64R64(R_R11, R_R10); // last_idx + stride
    cb.movImm64(R_RAX, if (bp.is_u32) 0xFFFF_FFFF else 0x7FFF_FFFF);
    cb.cmpR64R64(R_R11, R_RAX);
    _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(if (bp.is_u32) CC_A else CC_G));

    // Reject huge trip counts so trips * (fuel|phys|bytes) never overflows u64.
    cb.movqGprFromXmm(R_RAX, 3); // trips
    cb.movImm64(R_R11, 0x00FF_FFFF);
    cb.cmpR64R64(R_RAX, R_R11);
    _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(CC_A));

    // If bulk loop contains OP_FASTCALL_BUILTIN, fall back when a host hook is attached.
    if (bp.has_fastcall) {
        const host_info = probeHostHookLayout();
        cb.loadR64(R_R10, R_FS, OFF_FS_VM);
        cb.cmpMem8Imm8(R_R10, host_info.off, host_info.null_val);
        _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(CC_NE));
    }

    // 2. Fuel check: if fuel_enabled != 0, require fuel_rem >= trips * (hdr_fuel + body_fuel) + hdr_fuel.
    const iter_fuel: u64 = @as(u64, bp.hdr_fuel) + @as(u64, bp.body_fuel);
    const need_fuel_check = iter_fuel > 0 or bp.hdr_fuel > 0;
    if (need_fuel_check) {
        cb.cmpMem8Imm8(R_FS, OFF_FS_FUEL_ENABLED, 0);
        const f_skip = cb.jccRel32(CC_E);
        cb.movqGprFromXmm(R_RAX, 3);
        cb.imulR64Imm(R_RAX, R_RAX, @intCast(iter_fuel));
        if (bp.hdr_fuel > 0) cb.aluR64Imm(0, R_RAX, @intCast(bp.hdr_fuel));
        cb.cmpR64R64(R_FUEL, R_RAX);
        _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(CC_B));
        cb.patchRel32Here(f_skip);
    }

    // 3. Phys_ops check: fs.phys_ops + trips * (hdr_phys + body_phys) + hdr_phys <= fs.phys_limit.
    const iter_phys: u64 = @as(u64, bp.hdr_phys) + @as(u64, bp.body_phys);
    cb.movqGprFromXmm(R_RAX, 3);
    cb.imulR64Imm(R_RAX, R_RAX, @intCast(iter_phys));
    if (bp.hdr_phys > 0) cb.aluR64Imm(0, R_RAX, @intCast(bp.hdr_phys));
    cb.addR64Mem(R_RAX, R_FS, OFF_FS_PHYS_OPS);
    _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(0x82)); // jc overflow
    cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
    _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(CC_A));

    // 4. Bounds checks for every affine array/span reference: [min_idx >= 0 && max_idx < hoist_lens[s]].
    var ri: usize = 0;
    while (ri < bp.ref_len) : (ri += 1) {
        const rf = bp.refs[ri];
        const len_off = OFF_FS_HOIST_LENS + @as(i32, rf.hoist_slot) * 4;
        if (rf.scale == 0) {
            if (rf.disp < 0) {
                // Always out of bounds!
                _ = addFb(&fallback_jmps, &fb_len, cb.jmpRel32());
                continue;
            }
            cb.movImm64(R_RAX, @intCast(@as(u64, @intCast(rf.disp))));
            cb.loadR32(R_R11, R_FS, len_off);
            cb.cmpR64R64(R_RAX, R_R11);
            _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(CC_AE));
        } else {
            // Compute idx_at_start in r10, idx_at_last in r11.
            cb.movqGprFromXmm(R_R10, 0);
            cb.movqGprFromXmm(R_R11, 1);
            if (rf.scale != 1) {
                cb.imulR64Imm(R_R10, R_R10, rf.scale);
                cb.imulR64Imm(R_R11, R_R11, rf.scale);
            }
            if (rf.disp != 0) {
                cb.aluR64Imm(0, R_R10, rf.disp);
                cb.aluR64Imm(0, R_R11, rf.disp);
            }
            const lo_r = if (rf.scale > 0) R_R10 else R_R11;
            const hi_r = if (rf.scale > 0) R_R11 else R_R10;
            cb.testR64R64(lo_r, lo_r);
            _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(CC_L));
            cb.loadR32(R_RAX, R_FS, len_off);
            cb.cmpR64R64(hi_r, R_RAX);
            _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(CC_AE));
        }
    }

    // 5. Bounds checks for hoisted ByteCursors: u64(slot.offset) + trips * cursor_bytes <= view_len,
    // and bail to single-step loop if two active cursor registers alias the same *ByteCursorSlot.
    for (0..MAX_HOIST_SLOTS) |v1| {
        if (bp.cursor_bytes[v1] == 0 or bp.cursor_slot[v1] == NO_REG8) continue;
        var v2 = v1 + 1;
        while (v2 < MAX_HOIST_SLOTS) : (v2 += 1) {
            if (bp.cursor_bytes[v2] == 0 or bp.cursor_slot[v2] == NO_REG8) continue;
            cb.loadR64(R_R10, R_FS, OFF_FS_HOIST_PTRS + @as(i32, bp.cursor_slot[v1]) * 8);
            cb.cmpR64Mem(R_R10, R_FS, OFF_FS_HOIST_PTRS + @as(i32, bp.cursor_slot[v2]) * 8);
            _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(CC_E));
        }
    }
    for (0..MAX_HOIST_SLOTS) |vs| {
        const cbytes = bp.cursor_bytes[vs];
        if (cbytes == 0) continue;
        const ss = bp.cursor_slot[vs];
        if (ss == NO_REG8) continue;
        cb.loadR64(R_R10, R_FS, OFF_FS_HOIST_PTRS + @as(i32, ss) * 8);
        cb.loadR32(R_R11, R_R10, OFF_BCS_OFFSET);
        cb.movqGprFromXmm(R_RAX, 3); // trips
        cb.imulR64Imm(R_RAX, R_RAX, @intCast(cbytes));
        cb.addR64R64(R_RAX, R_R11);
        _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(0x82)); // jc overflow
        cb.loadR32(R_R11, R_FS, OFF_FS_HOIST_LENS + @as(i32, @intCast(vs)) * 4);
        cb.cmpR64R64(R_RAX, R_R11);
        _ = addFb(&fallback_jmps, &fb_len, cb.jccRel32(CC_A));
    }

    // 6. All bulk guards passed! Commit bulk fuel & phys_ops deductions ONCE.
    if (need_fuel_check) {
        cb.cmpMem8Imm8(R_FS, OFF_FS_FUEL_ENABLED, 0);
        const f_skip2 = cb.jccRel32(CC_E);
        cb.movqGprFromXmm(R_RAX, 3);
        cb.imulR64Imm(R_RAX, R_RAX, @intCast(iter_fuel));
        if (bp.hdr_fuel > 0) cb.aluR64Imm(0, R_RAX, @intCast(bp.hdr_fuel));
        emitSubR64R64(cb, R_FUEL, R_RAX);
        cb.patchRel32Here(f_skip2);
    }
    cb.movqGprFromXmm(R_RAX, 3);
    cb.imulR64Imm(R_RAX, R_RAX, @intCast(iter_phys));
    if (bp.hdr_phys > 0) cb.aluR64Imm(0, R_RAX, @intCast(bp.hdr_phys));
    cb.addR64Mem(R_RAX, R_FS, OFF_FS_PHYS_OPS);
    cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);

    // Restore saved %rdx (if pinned) and slot 0 (%r10/%r11).
    if (rdx_pinned) cb.movqGprFromXmm(R_RDX, 2);
    // Materialize `top_while` header constant register before jumping straight into `body_start_pc`.
    if (bp.hdr_const_reg != NO_REG8) {
        const cu: u32 = @bitCast(bp.hdr_const_val);
        if (plan.getGpr(bp.hdr_const_reg)) |gd| {
            if (cu == 0) cb.xorR32R32(gd.phys, gd.phys) else cb.movImm32z(gd.phys, cu);
            plan.markDirtyGpr(bp.hdr_const_reg);
        } else {
            cb.movImm32z(R_RAX, cu);
            cb.storeR64(R_VALS, @as(i32, bp.hdr_const_reg) * 8, R_RAX);
        }
        cb.storeImm8(R_TAGS, bp.hdr_const_reg, if (bp.hdr_const_is_u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32));
    }
    if (plan.hoist_len >= 1 and plan.hoist_kind != .vregs_base) {
        cb.loadR64(R_R10, R_FS, OFF_FS_HOIST_PTRS);
        cb.loadR32(R_R11, R_FS, OFF_FS_HOIST_LENS);
    }

    // 7. Tight zero-fuel, zero-phys_ops, zero-bounds-check bulk loop body!
    const bulk_top_off: u32 = @intCast(cb.pos);
    var dummy_offs: [0]u64 = .{};
    try emitPinnedLoopBody(cb, alloc, mod, fn_idx, f, loop, plan, is_tgt, is_leader, &dummy_offs, flush_idx, sc0, true, bp, bulk_top_off);

    // Bulk exit -> shared exit flush stub (`blk_cost = 0`, exact phys_ops already committed!).
    const bulk_exit_po = cb.jmpRel32();
    try cb.cold_fixups.append(alloc, .{
        .patch_off = bulk_exit_po,
        .bc_pc = @intCast(loop.latch_pc),
        .blk_start = @intCast(loop.hdr_pc),
        .blk_cost = 0,
        .slot = .deopt_tgt,
        .deopt_tgt_pc = @intCast(blocks[bp.exit_pc].phys_cost),
        .flush_plan_idx = flush_idx,
        .jump_to_bc_fn = fn_idx, .jump_to_bc_pc = bp.exit_pc,
        .in_ras = cb.in_ras, .ras_fn_idx = cb.ras_fn_idx,
    });

    // Guard miss fallback -> restore %rdx & slot 0 and fall straight into exact single-step loop!
    const fb_done_jmp = if (rdx_pinned) cb.jmpRel32() else 0;
    for (fallback_jmps[0..fb_len]) |fpo| cb.patchRel32Here(fpo);
    if (rdx_pinned) {
        cb.movqGprFromXmm(R_RDX, 2);
        cb.patchRel32Here(fb_done_jmp);
    }
    if (plan.hoist_len == 1 and plan.hoist_kind != .vregs_base) {
        cb.loadR64(R_R10, R_FS, OFF_FS_HOIST_PTRS);
        cb.loadR32(R_R11, R_FS, OFF_FS_HOIST_LENS);
    }
}

fn emitPinnedLoopBody(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    fn_idx: u32,
    f: *const bc.VerifiedFunction,
    loop: NaturalLoop,
    plan: *LoopPinPlan,
    is_tgt: []const bool,
    is_leader: []const bool,
    pc_offs: []u64,
    flush_idx: u32,
    sc0: u8,
    bulk_mode: bool,
    bulk_plan: ?BulkLoopPlan,
    bulk_top_off: u32,
) !void {
    const ops = f.predecoded.inst8_stream;
    const blocks = f.predecoded.fused_blocks;
    const hdr_bs: u16 = @intCast(loop.hdr_pc);
    const hdr_cost: u16 = blocks[loop.hdr_pc].phys_cost;

    var cur_blk_start: u16 = hdr_bs;
    var cur_blk_cost: u16 = hdr_cost;
    var prev_ended = true;
    var cur_hoist_slot: i8 = if (plan.hoist_len == 1 and plan.hoist_kind != .vregs_base) 0 else -1;
    // Dynamic straight-line vreg slot/tag map (seeded from loop-entry `plan.vreg_slot`/`vreg_tag`).
    var cur_vslot: [256]u8 = plan.vreg_slot;
    var cur_vtag: [256]u8 = plan.vreg_tag;

    const start_pc: usize = if (bulk_mode and bulk_plan != null and bulk_plan.?.shape == .top_while) bulk_plan.?.body_start_pc else loop.hdr_pc;
    const end_pc: usize = loop.latch_pc;

    var pc = start_pc;
    while (pc <= end_pc) : (pc += 1) {
        if (bulk_mode and pc == loop.latch_pc) {
            // Emit tight bulk latch: idx += stride; cmp idx, bound; jcc bulk_top (0 fuel/phys_ops/deopt!).
            const bp = bulk_plan.?;
            const idx_p = plan.getGpr(bp.idx_reg).?.phys;
            if (bp.stride_is_imm) {
                cb.aluR32Imm(0, idx_p, bp.stride_imm);
            } else {
                cb.addR32RR(idx_p, plan.getGpr(bp.stride_reg).?.phys);
            }
            plan.markDirtyGpr(bp.idx_reg);
            if (bp.bound_is_imm) {
                cb.aluR32Imm(7, idx_p, bp.bound_imm);
            } else {
                cb.cmpR32R32(idx_p, plan.getGpr(bp.bound_reg).?.phys);
            }
            const cc: u8 = if (bp.is_u32)
                (if (bp.is_le) CC_BE else CC_B)
            else
                (if (bp.is_le) CC_LE else CC_L);
            const jpo = cb.jccRel32(cc);
            const rel: i64 = @as(i64, bulk_top_off) - (@as(i64, jpo) + 4);
            std.mem.writeInt(i32, cb.buf[jpo..][0..4], @intCast(rel), .little);
            break;
        }
        if (bulk_mode and bulk_plan != null and bulk_plan.?.shape == .top_while) {
            const skip_tail_wrap = ops[loop.latch_pc - 1].op == @intFromEnum(Op.int_wrap) and
                ops[loop.latch_pc - 1].imm32 == -32 and ops[loop.latch_pc - 1].dst == bulk_plan.?.idx_reg;
            const inc_pc_w = if (skip_tail_wrap) loop.latch_pc - 2 else loop.latch_pc - 1;
            if (pc == inc_pc_w or (skip_tail_wrap and pc == loop.latch_pc - 1)) continue;
        }
        if (!bulk_mode) {
            if (!prev_ended and is_tgt[pc]) {
                if (cur_blk_cost > blocks[pc].phys_cost) {
                    cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                    cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost - blocks[pc].phys_cost));
                    cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
                }
                cur_blk_start = @intCast(pc);
                cur_blk_cost = blocks[pc].phys_cost;
                cur_hoist_slot = -1;
            } else if (is_leader[pc]) {
                cur_blk_start = @intCast(pc);
                cur_blk_cost = blocks[pc].phys_cost;
                cur_hoist_slot = -1;
            }
            if (pc > loop.hdr_pc and pc < pc_offs.len) {
                pc_offs[pc] = (@as(u64, cur_blk_start) << 48) | (@as(u64, cur_blk_cost) << 32) | @as(u64, @as(u32, @intCast(cb.pos)));
            }
        }
        const ins = ops[pc];
        const s16 = f.predecoded.fused_stream[pc];
        prev_ended = false;
        switch (ins.op) {
            @intFromEnum(Op.nop) => {},
            @intFromEnum(Op.fuel) => {
                if (!bulk_mode) try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
            },
            regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS => {
                const u: u32 = @bitCast(ins.imm32);
                if (ins.op == regtypes.OP_CONST_F32_SS) {
                    if (plan.getXmm(ins.dst)) |xd| {
                        cb.movImm32z(R_RAX, u);
                        cb.movdXmmFromGpr(xd.phys, R_RAX);
                        plan.markDirtyXmm(ins.dst, false);
                    } else {
                        cb.movImm32z(R_RAX, u);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    }
                } else {
                    if (plan.getGpr(ins.dst)) |gd| {
                        if (u == 0) cb.xorR32R32(gd.phys, gd.phys) else cb.movImm32z(gd.phys, u);
                        plan.markDirtyGpr(ins.dst);
                    } else {
                        cb.movImm32z(R_RAX, u);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    }
                }
            },
            regtypes.OP_CONST_BOOL_SS => {
                const u: u32 = if (ins.imm32 != 0) 1 else 0;
                if (plan.getGpr(ins.dst)) |gd| {
                    if (u == 0) cb.xorR32R32(gd.phys, gd.phys) else cb.movImm32z(gd.phys, u);
                    plan.markDirtyGpr(ins.dst);
                } else {
                    cb.movImm32z(R_RAX, u);
                    cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                }
            },
            regtypes.OP_CONST_F64_SS => {
                const bits = mod.const_pool_f64[@intCast(ins.imm32)];
                cb.movImm64(R_RAX, bits);
                if (plan.getXmm(ins.dst)) |xd| {
                    cb.movqXmmFromGpr(xd.phys, R_RAX);
                    plan.markDirtyXmm(ins.dst, false);
                } else {
                    cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                }
            },
            regtypes.OP_MOV_SS => {
                if (ins.dst != ins.a) {
                    if (plan.getXmm(ins.dst) != null or plan.getXmm(ins.a) != null) {
                        const is_f32 = (plan.getXmm(ins.dst) orelse plan.getXmm(ins.a).?).kind == .f32;
                        const src_may_nan = if (plan.getXmm(ins.a)) |xa| (plan.unwashed_nan_mask & (@as(u16, 1) << @intCast(xa.phys))) != 0 else false;
                        if (plan.getXmm(ins.dst)) |xd| {
                            if (is_f32) emitPinnedLoopLoadF32(cb, plan, xd.phys, ins.a) else emitPinnedLoopLoadF64(cb, plan, xd.phys, ins.a);
                            plan.markDirtyXmm(ins.dst, src_may_nan);
                        } else if (is_f32) {
                            emitPinnedLoopLoadF32(cb, plan, 0, ins.a);
                            emitPinnedLoopStoreF32(cb, plan, ins.dst, 0, src_may_nan);
                        } else {
                            emitPinnedLoopLoadF64(cb, plan, 0, ins.a);
                            emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, src_may_nan);
                        }
                    } else if (plan.getGpr(ins.dst) != null or plan.getGpr(ins.a) != null) {
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                    } else {
                        cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    }
                }
            },
            regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS,
            regtypes.OP_BIT_AND_I32_SS, regtypes.OP_BIT_OR_I32_SS, regtypes.OP_BIT_XOR_I32_SS => {
                emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                if (plan.getGpr(ins.b)) |gb| {
                    switch (ins.op) {
                        regtypes.OP_ADD_I32_SS => cb.addR32RR(R_RAX, gb.phys),
                        regtypes.OP_SUB_I32_SS => cb.subR32R32(R_RAX, gb.phys),
                        regtypes.OP_MUL_I32_SS => cb.imulR32RR(R_RAX, gb.phys),
                        regtypes.OP_BIT_AND_I32_SS => cb.andR32RR(R_RAX, gb.phys),
                        regtypes.OP_BIT_OR_I32_SS => cb.orR32RR(R_RAX, gb.phys),
                        else => cb.xorR32RR(R_RAX, gb.phys),
                    }
                } else {
                    const db: i32 = @as(i32, ins.b) * 8;
                    switch (ins.op) {
                        regtypes.OP_ADD_I32_SS => cb.aluR32Mem(0x03, R_RAX, R_VALS, db),
                        regtypes.OP_SUB_I32_SS => cb.aluR32Mem(0x2B, R_RAX, R_VALS, db),
                        regtypes.OP_MUL_I32_SS => cb.imulR32Mem(R_RAX, R_VALS, db),
                        regtypes.OP_BIT_AND_I32_SS => cb.aluR32Mem(0x23, R_RAX, R_VALS, db),
                        regtypes.OP_BIT_OR_I32_SS => cb.aluR32Mem(0x0B, R_RAX, R_VALS, db),
                        else => cb.aluR32Mem(0x33, R_RAX, R_VALS, db),
                    }
                }
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            regtypes.OP_NEG_I32_SS => {
                emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                cb.negR32(R_RAX);
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUPER_ADD_I32_IMM_SS => {
                var emitted_in_place = false;
                if (plan.getGpr(ins.dst)) |gd| {
                    if (ins.dst == ins.a and (ins.op != regtypes.OP_SUPER_ADD_I32_IMM_SS or (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) == 0)) {
                        cb.aluR32Imm(0, gd.phys, ins.imm32);
                        plan.markDirtyGpr(ins.dst);
                        emitted_in_place = true;
                    }
                }
                if (!emitted_in_place) {
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                    cb.aluR32Imm(0, R_RAX, ins.imm32);
                    if (ins.op == regtypes.OP_SUPER_ADD_I32_IMM_SS and (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0) {
                        cb.testR32R32(R_RAX, R_RAX);
                        try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    }
                    emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                }
            },
            regtypes.OP_SUB_I32_IMM_SS => {
                if (ins.b == 0) {
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                    cb.aluR32Imm(5, R_RAX, ins.imm32);
                } else {
                    cb.movImm32z(R_RAX, @bitCast(ins.imm32));
                    if (plan.getGpr(ins.a)) |ga| cb.subR32R32(R_RAX, ga.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, ins.a) * 8);
                }
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            regtypes.OP_MUL_I32_IMM_SS => {
                emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                cb.imulR32Imm(R_RAX, ins.imm32);
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => {
                const kind = s16.extra & 3;
                if (kind == 0) {
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                    cb.aluR32Imm(5, R_RAX, ins.imm32);
                } else if (kind == 1) {
                    cb.movImm32z(R_RAX, @bitCast(ins.imm32));
                    if (plan.getGpr(ins.a)) |ga| cb.subR32R32(R_RAX, ga.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, ins.a) * 8);
                } else {
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                    cb.imulR32Imm(R_RAX, ins.imm32);
                }
                if ((s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0) {
                    cb.testR32R32(R_RAX, R_RAX);
                    try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                }
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            regtypes.OP_SHL_I32_SS, regtypes.OP_SHR_I32_SS, regtypes.OP_USHR_I32_SS => {
                const lim: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
                emitPinnedLoopLoadGpr(cb, plan, R_CL_SCRATCH, ins.b);
                cb.aluR32Imm(7, R_CL_SCRATCH, lim);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .trap_shift);
                emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                const ext: u8 = if (ins.op == regtypes.OP_SHL_I32_SS) 4 else if (ins.op == regtypes.OP_SHR_I32_SS) 7 else 5;
                cb.shiftR32Cl(ext, R_RAX);
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            regtypes.OP_BOOL_NOT_SS => {
                emitPinnedLoopLoadGpr(cb, plan, sc0, ins.a);
                cb.xorR32R32(R_RAX, R_RAX);
                cb.testR32R32(sc0, sc0);
                cb.setccR8(0x94, R_RAX);
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
                cb.xorR32R32(R_RAX, R_RAX);
                emitPinnedLoopLoadGpr(cb, plan, sc0, ins.a);
                if (plan.getGpr(ins.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, ins.b) * 8);
                const scc: u8 = switch (ins.op) {
                    regtypes.OP_LT_I32_SS => 0x9C,
                    regtypes.OP_LE_I32_SS => 0x9E,
                    regtypes.OP_GT_I32_SS => 0x9F,
                    else => 0x9D,
                };
                cb.setccR8(scc, R_RAX);
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            // DIRECT-TARGET 2-ADDRESS LAZY +qNaN STRICT ZERO-FMA FLOAT ARITHMETIC!
            regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS => {
                const opb: u8 = switch (ins.op) {
                    regtypes.OP_ADD_F64_SS => 0x58,
                    regtypes.OP_SUB_F64_SS => 0x5C,
                    regtypes.OP_MUL_F64_SS => 0x59,
                    else => 0x5E,
                };
                const is_comm = (ins.op == regtypes.OP_ADD_F64_SS or ins.op == regtypes.OP_MUL_F64_SS);
                emitSse2ArithDirectF64(cb, plan, opb, ins.dst, ins.a, ins.b, is_comm);
            },
            regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS => {
                const opb: u8 = switch (ins.op) {
                    regtypes.OP_ADD_F32_SS => 0x58,
                    regtypes.OP_SUB_F32_SS => 0x5C,
                    regtypes.OP_MUL_F32_SS => 0x59,
                    else => 0x5E,
                };
                const is_comm = (ins.op == regtypes.OP_ADD_F32_SS or ins.op == regtypes.OP_MUL_F32_SS);
                emitSse2ArithDirectF32(cb, plan, opb, ins.dst, ins.a, ins.b, is_comm);
            },
            regtypes.OP_NEG_F64_SS => {
                const dst_x: u8 = if (plan.getXmm(ins.dst)) |xd| xd.phys else 0;
                emitPinnedLoopLoadF64(cb, plan, dst_x, ins.a);
                cb.movImm64(R_RAX, 0x8000_0000_0000_0000);
                cb.movqXmmFromGpr(1, R_RAX);
                cb.ssePdRR(0x57, dst_x, 1);
                if (plan.getXmm(ins.dst) != null) plan.markDirtyXmm(ins.dst, true) else emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, true);
            },
            regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS => {
                const z_u: u32 = @bitCast(ins.imm32);
                const z_reg: u16 = @intCast(z_u & 0xFF);
                const is_add = ins.op == regtypes.OP_FMUL_FADD_F64_SS;
                const op_add: u8 = if (is_add) 0x58 else 0x5C;
                emitPinnedLoopLoadF64(cb, plan, 0, ins.a);
                if (plan.getXmm(ins.b)) |xb| cb.sseSdRR(0x59, 0, xb.phys) else cb.sseSdMem(0x59, 0, R_VALS, @as(i32, ins.b) * 8);
                if ((z_u & 0x200) != 0) {
                    cb.sseSdRR(op_add, 0, 0);
                } else if ((z_u & 0x100) != 0) {
                    if (plan.getXmm(z_reg)) |xz| cb.sseSdRR(op_add, 0, xz.phys) else cb.sseSdMem(op_add, 0, R_VALS, @as(i32, z_reg) * 8);
                } else if (plan.getXmm(ins.dst)) |xd| {
                    if (ins.dst == z_reg) {
                        cb.sseSdRR(op_add, xd.phys, 0);
                        plan.markDirtyXmm(ins.dst, true);
                        continue;
                    }
                    emitPinnedLoopLoadF64(cb, plan, 1, z_reg);
                    cb.sseSdRR(op_add, 1, 0);
                    cb.sseSdRR(0x10, xd.phys, 1);
                    plan.markDirtyXmm(ins.dst, true);
                    continue;
                } else {
                    emitPinnedLoopLoadF64(cb, plan, 1, z_reg);
                    cb.sseSdRR(op_add, 1, 0);
                    cb.sseSdRR(0x10, 0, 1);
                }
                emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, true);
            },
            regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => {
                const z_u: u32 = @bitCast(ins.imm32);
                const z_reg: u16 = @intCast(z_u & 0xFF);
                const is_add = ins.op == regtypes.OP_FMUL_FADD_F32_SS;
                const op_add: u8 = if (is_add) 0x58 else 0x5C;
                emitPinnedLoopLoadF32(cb, plan, 0, ins.a);
                if (plan.getXmm(ins.b)) |xb| cb.sseSsRR(0x59, 0, xb.phys) else cb.sseSsMem(0x59, 0, R_VALS, @as(i32, ins.b) * 8);
                if ((z_u & 0x200) != 0) {
                    cb.sseSsRR(op_add, 0, 0);
                } else if ((z_u & 0x100) != 0) {
                    if (plan.getXmm(z_reg)) |xz| cb.sseSsRR(op_add, 0, xz.phys) else cb.sseSsMem(op_add, 0, R_VALS, @as(i32, z_reg) * 8);
                } else if (plan.getXmm(ins.dst)) |xd| {
                    if (ins.dst == z_reg) {
                        cb.sseSsRR(op_add, xd.phys, 0);
                        plan.markDirtyXmm(ins.dst, true);
                        continue;
                    }
                    emitPinnedLoopLoadF32(cb, plan, 1, z_reg);
                    cb.sseSsRR(op_add, 1, 0);
                    cb.sseSsRR(0x10, xd.phys, 1);
                    plan.markDirtyXmm(ins.dst, true);
                    continue;
                } else {
                    emitPinnedLoopLoadF32(cb, plan, 1, z_reg);
                    cb.sseSsRR(op_add, 1, 0);
                    cb.sseSsRR(0x10, 0, 1);
                }
                emitPinnedLoopStoreF32(cb, plan, ins.dst, 0, true);
            },
            regtypes.OP_LT_F64_SS, regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS => {
                const is_lt_le = (ins.op == regtypes.OP_LT_F64_SS or ins.op == regtypes.OP_LE_F64_SS);
                const is_strict = (ins.op == regtypes.OP_LT_F64_SS or ins.op == regtypes.OP_GT_F64_SS);
                const lhs_r: u16 = if (is_lt_le) ins.b else ins.a;
                const rhs_r: u16 = if (is_lt_le) ins.a else ins.b;
                cb.xorR32R32(R_RAX, R_RAX);
                if (plan.getXmm(lhs_r)) |xl| {
                    if (plan.getXmm(rhs_r)) |xr| cb.ucomisdRR(xl.phys, xr.phys) else cb.ucomisdMem(xl.phys, R_VALS, @as(i32, rhs_r) * 8);
                } else {
                    emitPinnedLoopLoadF64(cb, plan, 0, lhs_r);
                    if (plan.getXmm(rhs_r)) |xr| cb.ucomisdRR(0, xr.phys) else cb.ucomisdMem(0, R_VALS, @as(i32, rhs_r) * 8);
                }
                cb.setccR8(if (is_strict) 0x97 else 0x93, R_RAX);
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra)));
                const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
                switch (ak) {
                    .add_i32, .sub_i32, .mul_i32 => {
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                        if (plan.getGpr(s16.b)) |gb| {
                            if (ak == .add_i32) cb.addR32RR(R_RAX, gb.phys) else if (ak == .sub_i32) cb.subR32R32(R_RAX, gb.phys) else cb.imulR32RR(R_RAX, gb.phys);
                        } else {
                            const sb: i32 = @as(i32, s16.b) * 8;
                            if (ak == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, sb) else if (ak == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, sb) else cb.imulR32Mem(R_RAX, R_VALS, sb);
                        }
                        if (chk_u32) {
                            cb.testR32R32(R_RAX, R_RAX);
                            try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                        }
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                    },
                    .add_f32, .sub_f32, .mul_f32 => {
                        const opb: u8 = if (ak == .add_f32) 0x58 else if (ak == .sub_f32) 0x5C else 0x59;
                        emitSse2ArithDirectF32(cb, plan, opb, s16.dst, s16.a, s16.b, ak != .sub_f32);
                    },
                    .add_f64, .sub_f64, .mul_f64 => {
                        const opb: u8 = if (ak == .add_f64) 0x58 else if (ak == .sub_f64) 0x5C else 0x59;
                        emitSse2ArithDirectF64(cb, plan, opb, s16.dst, s16.a, s16.b, ak != .sub_f64);
                    },
                }
            },
            regtypes.OP_SUPER_ARITH2_SS => {
                const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
                const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 4) & 0xF)));
                const lhs_is_t0 = ((s16.extra >> 8) & 1) != 0;
                const both_t0 = ((s16.extra >> 9) & 1) != 0;
                const sz_reg: u16 = @intCast(s16.imm32);
                switch (ak0) {
                    .add_i32, .sub_i32, .mul_i32 => {
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                        if (plan.getGpr(s16.b)) |gb| {
                            if (ak0 == .add_i32) cb.addR32RR(R_RAX, gb.phys) else if (ak0 == .sub_i32) cb.subR32R32(R_RAX, gb.phys) else cb.imulR32RR(R_RAX, gb.phys);
                        } else {
                            const sb: i32 = @as(i32, s16.b) * 8;
                            if (ak0 == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, sb) else if (ak0 == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, sb) else cb.imulR32Mem(R_RAX, R_VALS, sb);
                        }
                        if (both_t0) {
                            if (ak1 == .add_i32) cb.addR32RR(R_RAX, R_RAX) else if (ak1 == .sub_i32) cb.xorR32R32(R_RAX, R_RAX) else cb.imulR32RR(R_RAX, R_RAX);
                        } else if (lhs_is_t0) {
                            if (plan.getGpr(sz_reg)) |gz| {
                                if (ak1 == .add_i32) cb.addR32RR(R_RAX, gz.phys) else if (ak1 == .sub_i32) cb.subR32R32(R_RAX, gz.phys) else cb.imulR32RR(R_RAX, gz.phys);
                            } else {
                                if (ak1 == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, sz_reg) * 8) else if (ak1 == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, sz_reg) * 8) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, sz_reg) * 8);
                            }
                        } else {
                            emitPinnedLoopLoadGpr(cb, plan, sc0, sz_reg);
                            if (ak1 == .add_i32) cb.addR32RR(sc0, R_RAX) else if (ak1 == .sub_i32) cb.subR32R32(sc0, R_RAX) else cb.imulR32RR(sc0, R_RAX);
                            cb.movR32R32(R_RAX, sc0);
                        }
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                    },
                    .add_f32, .sub_f32, .mul_f32 => {
                        const op0: u8 = if (ak0 == .add_f32) 0x58 else if (ak0 == .sub_f32) 0x5C else 0x59;
                        const op1: u8 = if (ak1 == .add_f32) 0x58 else if (ak1 == .sub_f32) 0x5C else 0x59;
                        emitPinnedLoopLoadF32(cb, plan, 0, s16.a);
                        if (plan.getXmm(s16.b)) |xb| cb.sseSsRR(op0, 0, xb.phys) else cb.sseSsMem(op0, 0, R_VALS, @as(i32, s16.b) * 8);
                        if (both_t0) {
                            cb.sseSsRR(op1, 0, 0);
                        } else if (lhs_is_t0) {
                            if (plan.getXmm(sz_reg)) |xz| cb.sseSsRR(op1, 0, xz.phys) else cb.sseSsMem(op1, 0, R_VALS, @as(i32, sz_reg) * 8);
                        } else {
                            emitPinnedLoopLoadF32(cb, plan, 1, sz_reg);
                            cb.sseSsRR(op1, 1, 0);
                            cb.sseSsRR(0x10, 0, 1);
                        }
                        emitPinnedLoopStoreF32(cb, plan, s16.dst, 0, true);
                    },
                    .add_f64, .sub_f64, .mul_f64 => {
                        const op0: u8 = if (ak0 == .add_f64) 0x58 else if (ak0 == .sub_f64) 0x5C else 0x59;
                        const op1: u8 = if (ak1 == .add_f64) 0x58 else if (ak1 == .sub_f64) 0x5C else 0x59;
                        emitPinnedLoopLoadF64(cb, plan, 0, s16.a);
                        if (plan.getXmm(s16.b)) |xb| cb.sseSdRR(op0, 0, xb.phys) else cb.sseSdMem(op0, 0, R_VALS, @as(i32, s16.b) * 8);
                        if (both_t0) {
                            cb.sseSdRR(op1, 0, 0);
                        } else if (lhs_is_t0) {
                            if (plan.getXmm(sz_reg)) |xz| cb.sseSdRR(op1, 0, xz.phys) else cb.sseSdMem(op1, 0, R_VALS, @as(i32, sz_reg) * 8);
                        } else {
                            emitPinnedLoopLoadF64(cb, plan, 1, sz_reg);
                            cb.sseSdRR(op1, 1, 0);
                            cb.sseSdRR(0x10, 0, 1);
                        }
                        emitPinnedLoopStoreF64(cb, plan, s16.dst, 0, true);
                    },
                }
            },
            regtypes.OP_MACRO_ARITH_I32_SS => {
                const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                const reg_c: u16 = bc.unpackMacroRegC(ins.imm32);
                const imm29: i32 = bc.unpackMacroImm29(ins.imm32);
                switch (sub) {
                    .madd_i32 => {
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        if (plan.getGpr(reg_c)) |gc| cb.addR32RR(R_RAX, gc.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, reg_c) * 8);
                    },
                    .msub_i32 => {
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        if (plan.getGpr(reg_c)) |gc| cb.subR32R32(R_RAX, gc.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, reg_c) * 8);
                    },
                    .add_mul_imm_i32 => {
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.addR32RR(R_RAX, gb.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        cb.imulR32Imm(R_RAX, imm29);
                    },
                    .mul_add_imm_i32 => {
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        cb.aluR32Imm(0, R_RAX, imm29);
                    },
                    .scale_add_i32 => {
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        cb.imulR32Imm(R_RAX, imm29);
                        if (plan.getGpr(ins.b)) |gb| cb.addR32RR(R_RAX, gb.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, ins.b) * 8);
                    },
                    .scale_sub_i32 => {
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        cb.imulR32Imm(R_RAX, imm29);
                        if (plan.getGpr(ins.b)) |gb| cb.subR32R32(R_RAX, gb.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, ins.b) * 8);
                    },
                    .shl_add_i32 => {
                        emitPinnedLoopLoadGpr(cb, plan, R_CL_SCRATCH, ins.b);
                        cb.aluR32Imm(7, R_CL_SCRATCH, 32);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .trap_shift);
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        cb.shiftR32Cl(4, R_RAX);
                        if (plan.getGpr(reg_c)) |gc| cb.addR32RR(R_RAX, gc.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, reg_c) * 8);
                    },
                    .clamp_i32 => {
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        emitPinnedLoopLoadGpr(cb, plan, sc0, ins.b);
                        cb.cmpR32R32(R_RAX, sc0);
                        cb.cmovccR32R32(0x4C, R_RAX, sc0);
                        emitPinnedLoopLoadGpr(cb, plan, sc0, reg_c);
                        cb.cmpR32R32(R_RAX, sc0);
                        cb.cmovccR32R32(0x4F, R_RAX, sc0);
                    },
                }
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            // 8-SLOT HOISTED ARRAY & SCRATCH-SPAN INDEXED LOAD/STORE (0 bounds check in bulk_mode!)
            regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS => {
                const hk: HoistKind = if (ins.op == regtypes.OP_ARRAY_GET_I32_IC_SS) .arr_i32 else if (ins.op == regtypes.OP_ARRAY_GET_F64_IC_SS) .arr_f64 else .arr_bool;
                emitPinnedLoopLoadGpr(cb, plan, sc0, ins.b);
                if (plan.findHoist(ins.a)) |hs| {
                    if (plan.hoists[hs].kind == hk) {
                        if (bulk_mode) emitSelectHoistPtrOnly(cb, plan, hs, &cur_hoist_slot) else emitSelectHoistSlot(cb, plan, hs, &cur_hoist_slot);
                        if (!bulk_mode) {
                            cb.cmpR32R32(sc0, R_R11);
                            try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                        if (hk == .arr_i32) {
                            cb.loadIdxR32(R_RAX, R_R10, sc0);
                            emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                            if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                        } else if (hk == .arr_f64) {
                            if (plan.getXmm(ins.dst)) |xd| {
                                cb.sseSdIdx(0x10, xd.phys, R_R10, sc0, 3);
                                plan.markDirtyXmm(ins.dst, false);
                            } else {
                                cb.sseSdIdx(0x10, 0, R_R10, sc0, 3);
                                emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, false);
                            }
                            if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                        } else {
                            cb.loadIdxU8z(R_RAX, R_R10, sc0);
                            cb.testR32R32(R_RAX, R_RAX);
                            cb.setccR8(0x95, R_RAX);
                            emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                            if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                        }
                        continue;
                    }
                }
                const want_kind: i32 = if (hk == .arr_i32) 6 else if (hk == .arr_f64) 11 else 3;
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.testMem64Imm32(R_RAX, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpMem8Imm8(R_RAX, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpMem64Imm32(R_RAX, OFF_OBJ_AUX_U64, want_kind);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpR32Mem(sc0, R_RAX, OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_RAX, R_RAX, OFF_OBJ_BYTES_PTR);
                if (hk == .arr_i32) {
                    cb.loadIdxR32(R_RAX, R_RAX, sc0);
                    emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                    if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                } else if (hk == .arr_f64) {
                    cb.sseSdIdx(0x10, 0, R_RAX, sc0, 3);
                    emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, false);
                    if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                } else {
                    cb.loadIdxU8z(R_RAX, R_RAX, sc0);
                    cb.testR32R32(R_RAX, R_RAX);
                    cb.setccR8(0x95, R_RAX);
                    emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                    if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                }
            },
            regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS => {
                const hk: HoistKind = if (ins.op == regtypes.OP_ARRAY_SET_I32_IC_SS) .arr_i32 else if (ins.op == regtypes.OP_ARRAY_SET_F64_IC_SS) .arr_f64 else .arr_bool;
                emitPinnedLoopLoadGpr(cb, plan, sc0, ins.b);
                if (plan.findHoist(ins.a)) |hs| {
                    if (plan.hoists[hs].kind == hk) {
                        if (bulk_mode) emitSelectHoistPtrOnly(cb, plan, hs, &cur_hoist_slot) else emitSelectHoistSlot(cb, plan, hs, &cur_hoist_slot);
                        if (!bulk_mode) {
                            cb.cmpR32R32(sc0, R_R11);
                            try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                        if (hk == .arr_i32) {
                            emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                            cb.storeIdxR32(R_R10, sc0, R_RAX);
                        } else if (hk == .arr_f64) {
                            emitPinnedLoopLoadF64(cb, plan, 0, ins.dst);
                            cb.canonF64XmmInPlace(0);
                            cb.sseSdStoreIdx(R_R10, sc0, 3, 0);
                        } else {
                            emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                            cb.testR32R32(R_RAX, R_RAX);
                            cb.setccR8(0x95, R_RAX);
                            cb.storeIdxU8(R_R10, sc0, R_RAX);
                        }
                        continue;
                    }
                }
                const want_kind: i32 = if (hk == .arr_i32) 6 else if (hk == .arr_f64) 11 else 3;
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.testMem64Imm32(R_RAX, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpMem8Imm8(R_RAX, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpMem64Imm32(R_RAX, OFF_OBJ_AUX_U64, want_kind);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpR32Mem(sc0, R_RAX, OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_RAX, R_RAX, OFF_OBJ_BYTES_PTR);
                cur_hoist_slot = -1;
                const set_base: u8 = if (plan.hoist_kind == .none) R_R11 else R_R10;
                cb.movR64R64(set_base, R_RAX);
                if (hk == .arr_i32) {
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                    cb.storeIdxR32(set_base, sc0, R_RAX);
                } else if (hk == .arr_f64) {
                    emitPinnedLoopLoadF64(cb, plan, 0, ins.dst);
                    cb.canonF64XmmInPlace(0);
                    cb.sseSdStoreIdx(set_base, sc0, 3, 0);
                } else {
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                    cb.testR32R32(R_RAX, R_RAX);
                    cb.setccR8(0x95, R_RAX);
                    cb.storeIdxU8(set_base, sc0, R_RAX);
                }
            },
            regtypes.OP_ARRAY_SWAP_I32_IC => {
                if (plan.findHoist(ins.a)) |hs| {
                    const hk = plan.hoists[hs].kind;
                    if (plan.hoists[hs].mut and
                        ((ins.imm32 == 0 and hk == .arr_i32) or
                            (ins.imm32 == 1 and hk == .scratch_i32) or
                            ((ins.imm32 == 0 or ins.imm32 == 1 or ins.imm32 == 3) and hk == .arr_or_scratch_i32)))
                    {
                        emitSelectHoistSlot(cb, plan, hs, &cur_hoist_slot);
                        emitPinnedLoopLoadGpr(cb, plan, sc0, ins.b);
                        cb.cmpR32R32(sc0, R_R11);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                        cb.loadIdxR32(R_RAX, R_R10, sc0);
                        cb.movdXmmFromGpr(0, R_RAX);
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                        cb.cmpR32R32(R_RAX, R_R11);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                        cb.movdXmmFromGpr(1, R_RAX);
                        cb.loadIdxR32(R_RAX, R_R10, R_RAX);
                        cb.storeIdxR32(R_R10, sc0, R_RAX);
                        cb.movdGprFromXmm(sc0, 1);
                        cb.movdGprFromXmm(R_RAX, 0);
                        cb.storeIdxR32(R_R10, sc0, R_RAX);
                        continue;
                    }
                }
                cur_hoist_slot = -1;
                if (ins.imm32 == 0) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                    cb.testR64R64(R_R10, R_R10);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 6);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    emitPinnedLoopLoadGpr(cb, plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadIdxR32(R_RAX, R_R10, sc0);
                    cb.movdXmmFromGpr(0, R_RAX);
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                    cb.cmpR32R32(R_RAX, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.movdXmmFromGpr(1, R_RAX);
                    cb.loadIdxR32(R_RAX, R_R10, R_RAX);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    cb.movdGprFromXmm(sc0, 1);
                    cb.movdGprFromXmm(R_RAX, 0);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                } else if (ins.imm32 == 1) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.scratch_span));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                    cb.testR64R64(R_RAX, R_RAX);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.movR64R64(R_R11, R_RAX);
                    cb.shrR64Imm8(R_R11, 5);
                    cb.xorR64R64(R_R11, R_RAX);
                    cb.andR32Imm32(R_R11, 31);
                    cb.imulR64Imm(R_R11, R_R11, @sizeOf(interp.ScratchCacheEntry));
                    cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                    cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
                    cb.addR64R64(R_R10, R_R11);
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
                    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                    const ok_i32 = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                    const ok_u32 = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.patchRel32Here(ok_i32);
                    cb.patchRel32Here(ok_u32);
                    cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                    cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                    emitPinnedLoopLoadGpr(cb, plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadIdxR32(R_RAX, R_R10, sc0);
                    cb.movdXmmFromGpr(0, R_RAX);
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                    cb.cmpR32R32(R_RAX, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.movdXmmFromGpr(1, R_RAX);
                    cb.loadIdxR32(R_RAX, R_R10, R_RAX);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    cb.movdGprFromXmm(sc0, 1);
                    cb.movdGprFromXmm(R_RAX, 0);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                } else {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                }
            },
            regtypes.OP_SCRATCH_GET_SS => {
                if (plan.findHoist(ins.a)) |hs| {
                    const hk_use = plan.hoists[hs].kind;
                    if (hk_use == .scratch_f32 or hk_use == .scratch_i32 or hk_use == .scratch_f64 or hk_use == .scratch_u8 or hk_use == .scratch_bool) {
                        if (bulk_mode) emitSelectHoistPtrOnly(cb, plan, hs, &cur_hoist_slot) else emitSelectHoistSlot(cb, plan, hs, &cur_hoist_slot);
                        if (!bulk_mode and ins.imm32 == 0 and !loop_ops.isStaticIntReg(f, ins.b)) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ok_i);
                        }
                        emitPinnedLoopLoadGpr(cb, plan, sc0, ins.b);
                        if (!bulk_mode) {
                            cb.cmpR32R32(sc0, R_R11);
                            try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                        switch (hk_use) {
                            .scratch_f32 => {
                                if (plan.getXmm(ins.dst)) |xd| {
                                    cb.sseSsIdx(0x10, xd.phys, R_R10, sc0, 2);
                                    plan.markDirtyXmm(ins.dst, false);
                                } else {
                                    cb.sseSsIdx(0x10, 0, R_R10, sc0, 2);
                                    cb.movdGprFromXmm(R_RAX, 0);
                                    cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                                }
                            },
                            .scratch_i32 => {
                                cb.loadIdxR32(R_RAX, R_R10, sc0);
                                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                            },
                            .scratch_f64 => {
                                if (plan.getXmm(ins.dst)) |xd| {
                                    cb.sseSdIdx(0x10, xd.phys, R_R10, sc0, 3);
                                    plan.markDirtyXmm(ins.dst, false);
                                } else {
                                    cb.loadIdxR64(R_RAX, R_R10, sc0);
                                    cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                                }
                            },
                            .scratch_bool => {
                                cb.loadIdxU8z(R_RAX, R_R10, sc0);
                                cb.testR32R32(R_RAX, R_RAX);
                                cb.setccR8(0x95, R_RAX);
                                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                            },
                            else => {
                                cb.loadIdxU8z(R_RAX, R_R10, sc0);
                                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                            },
                        }
                        continue;
                    }
                }
                cur_hoist_slot = -1;
                try emitPinnedLoopScratchGetInline(cb, alloc, plan, ins.a, ins.b, ins.dst, null, ins.imm32 == 0 and !loop_ops.isStaticIntReg(f, ins.b), false, pc, cur_blk_start, cur_blk_cost);
            },
            regtypes.OP_SCRATCH_SET_SS => {
                if (plan.findHoist(ins.a)) |hs| {
                    const hk_use = plan.hoists[hs].kind;
                    if (hk_use == .scratch_f32 or hk_use == .scratch_i32 or hk_use == .scratch_f64 or hk_use == .scratch_u8 or hk_use == .scratch_bool) {
                        if (bulk_mode) emitSelectHoistPtrOnly(cb, plan, hs, &cur_hoist_slot) else emitSelectHoistSlot(cb, plan, hs, &cur_hoist_slot);
                        emitPinnedLoopLoadGpr(cb, plan, sc0, ins.b);
                        if (!bulk_mode) {
                            cb.cmpR32R32(sc0, R_R11);
                            try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                        switch (hk_use) {
                            .scratch_f32 => {
                                emitPinnedLoopLoadF32(cb, plan, 0, ins.dst);
                                cb.canonF32XmmInPlace(0);
                                cb.sseSsStoreIdx(R_R10, sc0, 2, 0);
                            },
                            .scratch_i32 => {
                                emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                                cb.storeIdxR32(R_R10, sc0, R_RAX);
                            },
                            .scratch_f64 => {
                                emitPinnedLoopLoadF64(cb, plan, 0, ins.dst);
                                cb.canonF64XmmInPlace(0);
                                cb.sseSdStoreIdx(R_R10, sc0, 3, 0);
                            },
                            .scratch_bool => {
                                emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                                cb.testR32R32(R_RAX, R_RAX);
                                cb.setccR8(0x95, R_RAX);
                                cb.storeIdxU8(R_R10, sc0, R_RAX);
                            },
                            else => {
                                emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                                cb.storeIdxU8(R_R10, sc0, R_RAX);
                            },
                        }
                        continue;
                    }
                }
                cur_hoist_slot = -1;
                const vt_b: u8 = @intCast(ins.imm32);
                try emitPinnedLoopScratchSetInline(cb, alloc, plan, ins.a, ins.b, ins.dst, null, false, false, vt_b, pc, cur_blk_start, cur_blk_cost);
            },
            regtypes.OP_CONV_I32_TO_U32_SS => {
                emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            regtypes.OP_COLD_SIDECAR => {
                switch (s16.op) {
                    @intFromEnum(Op.neg_f32) => {
                        const dx: u8 = if (plan.getXmm(s16.dst)) |xd| xd.phys else 0;
                        emitPinnedLoopLoadF32(cb, plan, dx, s16.a);
                        cb.movImm32z(R_RAX, 0x8000_0000);
                        cb.movdXmmFromGpr(1, R_RAX);
                        cb.ssePsRR(0x57, dx, 1);
                        if (plan.getXmm(s16.dst) != null) plan.markDirtyXmm(s16.dst, true) else emitPinnedLoopStoreF32(cb, plan, s16.dst, 0, true);
                    },
                    @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                        const rev = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.le_f32));
                        const strict = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.gt_f32));
                        const lhs_r = if (rev) s16.b else s16.a;
                        const rhs_r = if (rev) s16.a else s16.b;
                        cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getXmm(lhs_r)) |xl| {
                            if (plan.getXmm(rhs_r)) |xr| cb.ucomissRR(xl.phys, xr.phys) else cb.ucomissMem(xl.phys, R_VALS, @as(i32, rhs_r) * 8);
                        } else {
                            emitPinnedLoopLoadF32(cb, plan, 0, lhs_r);
                            if (plan.getXmm(rhs_r)) |xr| cb.ucomissRR(0, xr.phys) else cb.ucomissMem(0, R_VALS, @as(i32, rhs_r) * 8);
                        }
                        cb.setccR8(if (strict) 0x97 else 0x93, R_RAX);
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    },
                    @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64) => {
                        const rev = (s16.op == @intFromEnum(Op.le_f64));
                        const strict = (s16.op == @intFromEnum(Op.gt_f64));
                        const lhs_r = if (rev) s16.b else s16.a;
                        const rhs_r = if (rev) s16.a else s16.b;
                        cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getXmm(lhs_r)) |xl| {
                            if (plan.getXmm(rhs_r)) |xr| cb.ucomisdRR(xl.phys, xr.phys) else cb.ucomisdMem(xl.phys, R_VALS, @as(i32, rhs_r) * 8);
                        } else {
                            emitPinnedLoopLoadF64(cb, plan, 0, lhs_r);
                            if (plan.getXmm(rhs_r)) |xr| cb.ucomisdRR(0, xr.phys) else cb.ucomisdMem(0, R_VALS, @as(i32, rhs_r) * 8);
                        }
                        cb.setccR8(if (strict) 0x97 else 0x93, R_RAX);
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    },
                    else => unreachable,
                }
            },
            @intFromEnum(Op.super_field_get_ic_arith) => {
                cur_hoist_slot = -1;
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
                const lhs_is_field = ((s16.extra >> 16) & 1) != 0;
                const is_f64 = (ak == .add_f64 or ak == .sub_f64 or ak == .mul_f64);
                const want_tag: ValTag = if (is_f64) .f64 else .i32;
                const fidx: usize = @intCast(s16.imm32);
                const f_sc: u8 = if (plan.hoist_kind == .none) R_R11 else sc0;
                var matched_descs: usize = 0;
                for (mod.compact_descs) |d| {
                    if (fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == want_tag) {
                        matched_descs += 1;
                    }
                }
                if (matched_descs == 0) {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                } else {
                    if (plan.hoist_kind == .vregs_base) cb.movqXmmFromGpr(3, R_R10);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, 15);
                    try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.movImm32z(f_sc, 0xC3E0);
                    cb.btR32R32(f_sc, R_RAX);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    const rhs_pinned_match = if (is_f64)
                        (if (plan.getXmm(s16.b)) |xb| xb.kind == .f64 else false)
                    else
                        (if (plan.getGpr(s16.b)) |gb| gb.kind == .i32 else false);
                    if (!rhs_pinned_match) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(want_tag));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    }
                    cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                    cb.testR64R64(R_R10, R_R10);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                    try cb.emitColdJcc(alloc, CC_B, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.loadR32(R_RAX, R_R10, 0);
                    cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                    var done_jmps: [16]u32 = undefined;
                    var done_len: usize = 0;
                    for (mod.compact_descs) |d| {
                        if (fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == want_tag) {
                            const tid_sh: u32 = @truncate(d.header_word & 0xFF00_FFFF);
                            const off_b: i32 = @as(i32, d.fields[fidx].word_offset) * 8;
                            cb.aluR32Imm(7, R_RAX, @bitCast(tid_sh));
                            const miss = cb.jccRel32(CC_NE);
                            if (is_f64) {
                                cb.sseSdMem(0x10, 0, R_R10, off_b);
                            } else {
                                cb.loadR32(R_RAX, R_R10, off_b);
                            }
                            if (done_len < done_jmps.len) {
                                done_jmps[done_len] = cb.jmpRel32();
                                done_len += 1;
                            }
                            cb.patchRel32Here(miss);
                        }
                    }
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    for (done_jmps[0..done_len]) |dj| cb.patchRel32Here(dj);
                    if (is_f64) {
                        const opb: u8 = if (ak == .add_f64) 0x58 else if (ak == .sub_f64) 0x5C else 0x59;
                        if (lhs_is_field) {
                            if (plan.getXmm(s16.b)) |xb| cb.sseSdRR(opb, 0, xb.phys) else cb.sseSdMem(opb, 0, R_VALS, @as(i32, s16.b) * 8);
                            emitPinnedLoopStoreF64(cb, plan, s16.dst, 0, true);
                        } else {
                            emitPinnedLoopLoadF64(cb, plan, 1, s16.b);
                            cb.sseSdRR(opb, 1, 0);
                            emitPinnedLoopStoreF64(cb, plan, s16.dst, 1, true);
                        }
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                    } else {
                        if (lhs_is_field) {
                            if (ak == .add_i32) {
                                if (plan.getGpr(s16.b)) |gb| cb.addR32RR(R_RAX, gb.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, s16.b) * 8);
                            } else if (ak == .sub_i32) {
                                if (plan.getGpr(s16.b)) |gb| cb.subR32R32(R_RAX, gb.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, s16.b) * 8);
                            } else {
                                if (plan.getGpr(s16.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                            }
                            emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                        } else {
                            emitPinnedLoopLoadGpr(cb, plan, f_sc, s16.b);
                            if (ak == .add_i32) cb.addR32RR(f_sc, R_RAX) else if (ak == .sub_i32) cb.subR32R32(f_sc, R_RAX) else cb.imulR32RR(f_sc, R_RAX);
                            emitPinnedLoopStoreGpr(cb, plan, s16.dst, f_sc);
                        }
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    }
                    if (plan.hoist_kind == .vregs_base) cb.movqGprFromXmm(R_R10, 3);
                }
            },
            else => try loop_ops.emitPinnedLoopHeapOrBranchOp(cb, alloc, mod, fn_idx, f, loop, plan, blocks, pc, cur_blk_start, cur_blk_cost, flush_idx, sc0, ins, s16, &cur_vslot, &cur_vtag, &prev_ended, &cur_hoist_slot, bulk_mode),
        }
    }
}
