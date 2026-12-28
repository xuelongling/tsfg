// SPDX-License-Identifier: MIT
//! x86-64 Stencil 2.0 pinned-loop heap, vector, sidecar, math, and branch emitters.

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
const loop_emit = @import("stencil-x64-loop-emit.zig");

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
const probeHostHookLayout = sx.probeHostHookLayout;
const R_RAX = sx.R_RAX;
const R_CL_SCRATCH = sx.R_CL_SCRATCH;
const R_FS = sx.R_FS;
const R_R9 = sx.R_R9;
const R_R10 = sx.R_R10;
const R_R11 = sx.R_R11;
const R_VALS = sx.R_VALS;
const R_TAGS = sx.R_TAGS;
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
const OFF_FS_VM = sx.OFF_FS_VM;
const OFF_FS_MAJOR_MARKING = sx.OFF_FS_MAJOR_MARKING;
const OFF_FS_STENCIL_RET = sx.OFF_FS_STENCIL_RET;
const OFF_FS_STENCIL_SAVE_R9 = sx.OFF_FS_STENCIL_SAVE_R9;
const OFF_FS_HOIST_PTRS = loop_plan.OFF_FS_HOIST_PTRS;
const OFF_FS_HOIST_LENS = loop_plan.OFF_FS_HOIST_LENS;
const OFF_BCS_OFFSET = sx.OFF_BCS_OFFSET;
const OFF_OBJ_ID = sx.OFF_OBJ_ID;
const OFF_OBJ_KIND = sx.OFF_OBJ_KIND;
const OFF_OBJ_GEN = sx.OFF_OBJ_GEN;
const OFF_OBJ_IN_REM_SET = sx.OFF_OBJ_IN_REM_SET;
const OFF_OBJ_AUX_U32 = sx.OFF_OBJ_AUX_U32;
const OFF_OBJ_AUX_U32_2 = sx.OFF_OBJ_AUX_U32_2;
const OFF_OBJ_AUX_U64 = sx.OFF_OBJ_AUX_U64;
const OFF_OBJ_BYTES_PTR = sx.OFF_OBJ_BYTES_PTR;
const OFF_OBJ_BYTES_LEN = sx.OFF_OBJ_BYTES_LEN;
const OFF_OBJ_EDGES_PTR = sx.OFF_OBJ_EDGES_PTR;
const OFF_OBJ_EDGES_LEN = sx.OFF_OBJ_EDGES_LEN;
const emitPinnedLoopLoadGpr = loop_emit.emitPinnedLoopLoadGpr;
const emitPinnedLoopStoreGpr = loop_emit.emitPinnedLoopStoreGpr;
const emitPinnedLoopLoadF64 = loop_emit.emitPinnedLoopLoadF64;
const emitPinnedLoopLoadF32 = loop_emit.emitPinnedLoopLoadF32;
const emitPinnedLoopStoreF64 = loop_emit.emitPinnedLoopStoreF64;
const emitPinnedLoopStoreF32 = loop_emit.emitPinnedLoopStoreF32;
const emitPinnedLoopScratchCacheResolve = loop_emit.emitPinnedLoopScratchCacheResolve;
const emitPinnedLoopScratchGetInline = loop_emit.emitPinnedLoopScratchGetInline;
const emitPinnedLoopScratchSetInline = loop_emit.emitPinnedLoopScratchSetInline;
const emitLoopBranchOutOrIn = loop_emit.emitLoopBranchOutOrIn;
const emitLoopCondBranch = loop_emit.emitLoopCondBranch;
const emitSelectHoistSlot = loop_emit.emitSelectHoistSlot;
const emitSelectHoistPtrOnly = loop_emit.emitSelectHoistPtrOnly;
const emitJsMinMaxF64Xmm01 = loop_emit.emitJsMinMaxF64Xmm01;
const emitLoadVec2Low = loop_emit.emitLoadVec2Low;
const emitStoreVec2Low = loop_emit.emitStoreVec2Low;
const emitVec2fClampRegs = loop_emit.emitVec2fClampRegs;
const emitCvtsi2ssR64 = loop_emit.emitCvtsi2ssR64;
const hoistMatchesArray = loop_plan.hoistMatchesArray;
const hoistMatchesScratch = loop_plan.hoistMatchesScratch;

inline fn isHoistArrayOrScratchKind(hk: HoistKind) bool {
    return switch (hk) {
        .arr_i32, .arr_f64, .arr_bool, .scratch_f32, .scratch_i32, .scratch_f64, .scratch_u8, .scratch_bool,
        .arr_or_scratch_i32, .arr_or_scratch_f32, .arr_or_scratch_f64, .arr_or_scratch_bool,
        => true,
        else => false,
    };
}

pub fn isStaticIntReg(func: *const bc.VerifiedFunction, r: u16) bool {
    return r >= func.param_count and
        r < func.predecoded.entry_tags.len and
        func.predecoded.is_static_scalar.isSet(r) and
        (func.predecoded.entry_tags[r] == .i32 or func.predecoded.entry_tags[r] == .u32);
}

pub fn emitPinnedLoopHeapOrBranchOp(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    fn_idx: u32,
    f: *const bc.VerifiedFunction,
    loop: NaturalLoop,
    plan: *LoopPinPlan,
    blocks: []const BlockMeta,
    pc: usize,
    cur_blk_start: u16,
    cur_blk_cost: u16,
    flush_idx: u32,
    sc0: u8,
    ins: Inst8,
    s16: predecode.PredecodedInst,
    cur_vslot: *[256]u8,
    cur_vtag: *[256]u8,
    prev_ended: *bool,
    cur_hoist_slot: *i8,
    bulk_mode: bool,
) !void {
    _ = mod;
    switch (ins.op) {
            @intFromEnum(Op.mov) => {
                if (ins.dst != ins.a) {
                    if (plan.getXmm(ins.dst) != null or plan.getXmm(ins.a) != null) {
                        const xm = plan.getXmm(ins.dst) orelse plan.getXmm(ins.a).?;
                        const src_may_nan = if (plan.getXmm(ins.a)) |xa| (plan.unwashed_nan_mask & (@as(u16, 1) << @intCast(xa.phys))) != 0 else false;
                        if (xm.kind == .f32) {
                            emitPinnedLoopLoadF32(cb, plan, 0, ins.a);
                            emitPinnedLoopStoreF32(cb, plan, ins.dst, 0, src_may_nan);
                            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                        } else if (xm.kind == .f64) {
                            emitPinnedLoopLoadF64(cb, plan, 0, ins.a);
                            emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, src_may_nan);
                            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                        } else {
                            cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                            cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                            cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                        }
                    } else if (plan.getGpr(ins.dst) != null or plan.getGpr(ins.a) != null) {
                        const gm = plan.getGpr(ins.dst) orelse plan.getGpr(ins.a).?;
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(gm.kind.toValTag()));
                    } else {
                        cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                        cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                    }
                }
            },
            @intFromEnum(Op.array_len) => {
                if (plan.findHoist(ins.a)) |hs| {
                    const hk = plan.hoists[hs].kind;
                    if (isHoistArrayOrScratchKind(hk)) {
                        emitSelectHoistSlot(cb, plan, hs, cur_hoist_slot);
                        emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_R11);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                        return;
                    }
                }
                if (plan.hoist_kind == .vregs_base) {
                    cb.movqXmmFromGpr(3, R_R10);
                } else {
                    cur_hoist_slot.* = -1;
                }
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                if (plan.hoist_kind == .vregs_base) cb.movqGprFromXmm(R_R10, 3);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            },
            regtypes.OP_ARRAY_GET_IC => {
                const hs_opt = if (plan.findHoist(s16.a)) |hs|
                    (if (hoistMatchesArray(plan.hoists[hs].kind) != null) hs else null)
                else
                    null;
                if (hs_opt) |hs| {
                    const hk_norm = hoistMatchesArray(plan.hoists[hs].kind).?;
                    if (bulk_mode) {
                        emitSelectHoistPtrOnly(cb, plan, hs, cur_hoist_slot);
                    } else {
                        emitSelectHoistSlot(cb, plan, hs, cur_hoist_slot);
                        if (plan.getGpr(s16.b) == null and !isStaticIntReg(f, s16.b)) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ti_ok = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ti_ok);
                        }
                    }
                    emitPinnedLoopLoadGpr(cb, plan, sc0, s16.b);
                    if (!bulk_mode) {
                        cb.cmpR32R32(sc0, R_R11);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    }
                    switch (hk_norm) {
                        .arr_or_scratch_f64 => {
                            if (plan.getXmm(s16.dst)) |xd| {
                                cb.sseSdIdx(0x10, xd.phys, R_R10, sc0, 3);
                                plan.markDirtyXmm(s16.dst, false);
                            } else {
                                cb.loadIdxR64(R_RAX, R_R10, sc0);
                                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                            }
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                        },
                        .arr_or_scratch_f32 => {
                            if (plan.getXmm(s16.dst)) |xd| {
                                cb.sseSsIdx(0x10, xd.phys, R_R10, sc0, 2);
                                plan.markDirtyXmm(s16.dst, false);
                            } else {
                                cb.loadIdxR32(R_RAX, R_R10, sc0);
                                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                            }
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                        },
                        .arr_or_scratch_bool => {
                            cb.loadIdxU8z(R_RAX, R_R10, sc0);
                            cb.testR32R32(R_RAX, R_RAX);
                            cb.setccR8(0x95, R_RAX);
                            emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                        },
                        else => {
                            cb.loadIdxR32(R_RAX, R_R10, sc0);
                            emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                        },
                    }
                } else {
                    if (plan.hoist_kind == .vregs_base) {
                        cb.movqXmmFromGpr(2, R_R10);
                        cb.movqXmmFromGpr(3, R_R11);
                    } else {
                        cur_hoist_slot.* = -1;
                    }
                    if (plan.getGpr(s16.b) == null and !isStaticIntReg(f, s16.b)) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ti_ok = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ti_ok);
                    }
                    const g_ret_po = cb.leaRipRel(R_RAX);
                    cb.storeR64(R_FS, OFF_FS_STENCIL_RET, R_RAX);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                    emitPinnedLoopLoadGpr(cb, plan, R_R11, s16.b);
                    cb.jmpRel32Off(cb.thunk_arr_span_get);
                    cb.patchRel32Here(g_ret_po);
                    cb.testR32R32(R_R11, R_R11);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                    cb.storeU8(R_TAGS, @intCast(s16.dst), R_R10);
                    if (plan.hoist_kind == .vregs_base) {
                        cb.movqGprFromXmm(R_R10, 2);
                        cb.movqGprFromXmm(R_R11, 3);
                    }
                }
            },
            regtypes.OP_ARRAY_SET_IC => {
                const hs_opt = if (plan.findHoist(s16.a)) |hs|
                    (if (plan.hoists[hs].mut and hoistMatchesArray(plan.hoists[hs].kind) != null) hs else null)
                else
                    null;
                if (hs_opt) |hs| {
                    const hk_norm = hoistMatchesArray(plan.hoists[hs].kind).?;
                    if (bulk_mode) {
                        emitSelectHoistPtrOnly(cb, plan, hs, cur_hoist_slot);
                    } else {
                        emitSelectHoistSlot(cb, plan, hs, cur_hoist_slot);
                        if (plan.getGpr(s16.b) == null and !isStaticIntReg(f, s16.b)) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ti_ok = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ti_ok);
                        }
                    }
                    emitPinnedLoopLoadGpr(cb, plan, sc0, s16.b);
                    if (!bulk_mode) {
                        cb.cmpR32R32(sc0, R_R11);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    }
                    switch (hk_norm) {
                        .arr_or_scratch_f64 => {
                            const match = if (plan.getXmm(s16.dst)) |xd| xd.kind == .f64 else false;
                            if (!match) {
                                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                            emitPinnedLoopLoadF64(cb, plan, 0, s16.dst);
                            cb.canonF64XmmInPlace(0);
                            cb.sseSdStoreIdx(R_R10, sc0, 3, 0);
                        },
                        .arr_or_scratch_f32 => {
                            const match = if (plan.getXmm(s16.dst)) |xd| xd.kind == .f32 else false;
                            if (!match) {
                                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                            emitPinnedLoopLoadF32(cb, plan, 0, s16.dst);
                            cb.canonF32XmmInPlace(0);
                            cb.sseSsStoreIdx(R_R10, sc0, 2, 0);
                        },
                        .arr_or_scratch_bool => {
                            const match = if (plan.getGpr(s16.dst)) |gd| gd.kind == .bool_v else false;
                            if (!match) {
                                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                            emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.dst);
                            cb.testR32R32(R_RAX, R_RAX);
                            cb.setccR8(0x95, R_RAX);
                            cb.andR32Imm32(R_RAX, 1);
                            cb.storeIdxU8(R_R10, sc0, R_RAX);
                        },
                        else => {
                            const match = if (plan.getGpr(s16.dst)) |gd| gd.kind == .i32 else false;
                            if (!match) {
                                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                            emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.dst);
                            cb.storeIdxR32(R_R10, sc0, R_RAX);
                        },
                    }
                } else {
                    if (plan.hoist_kind == .vregs_base) {
                        cb.movqXmmFromGpr(2, R_R10);
                        cb.movqXmmFromGpr(3, R_R11);
                    } else {
                        cur_hoist_slot.* = -1;
                    }
                    if (plan.getGpr(s16.b) == null and !isStaticIntReg(f, s16.b)) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ti_ok = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ti_ok);
                    }
                    const s_ret_po = cb.leaRipRel(R_RAX);
                    cb.storeR64(R_FS, OFF_FS_STENCIL_RET, R_RAX);
                    // Pass value & tag directly in regs without polluting vals[s16.dst] with unwashed NaNs/f32 high bits!
                    cb.loadU8z(R_R10, R_TAGS, @intCast(s16.a));
                    cb.shlR64Imm8(R_R10, 40);
                    if (plan.getGpr(s16.dst)) |gd| {
                        cb.movImm32z(R_RAX, @intFromEnum(gd.kind.toValTag()));
                        cb.shlR64Imm8(R_RAX, 32);
                        cb.orR64R64(R_R10, R_RAX);
                        emitPinnedLoopLoadGpr(cb, plan, R_R11, s16.b);
                        cb.orR64R64(R_R11, R_R10);
                        cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                        cb.movR32R32(R_RAX, gd.phys);
                    } else if (plan.getXmm(s16.dst)) |xd| {
                        cb.movImm32z(R_RAX, if (xd.kind == .f64) @intFromEnum(ValTag.f64) else @intFromEnum(ValTag.f32));
                        cb.shlR64Imm8(R_RAX, 32);
                        cb.orR64R64(R_R10, R_RAX);
                        emitPinnedLoopLoadGpr(cb, plan, R_R11, s16.b);
                        cb.orR64R64(R_R11, R_R10);
                        cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                        if (xd.kind == .f64) {
                            cb.movqGprFromXmm(R_RAX, xd.phys);
                        } else {
                            cb.movdGprFromXmm(R_RAX, xd.phys);
                        }
                    } else {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
                        cb.shlR64Imm8(R_RAX, 32);
                        cb.orR64R64(R_R10, R_RAX);
                        emitPinnedLoopLoadGpr(cb, plan, R_R11, s16.b);
                        cb.orR64R64(R_R11, R_R10);
                        cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                        cb.loadR64(R_RAX, R_VALS, @as(i32, s16.dst) * 8);
                    }
                    cb.jmpRel32Off(cb.thunk_arr_span_set);
                    cb.patchRel32Here(s_ret_po);
                    cb.testR32R32(R_R11, R_R11);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    if (plan.hoist_kind == .vregs_base) {
                        cb.movqGprFromXmm(R_R10, 2);
                        cb.movqGprFromXmm(R_R11, 3);
                    }
                }
            },
            @intFromEnum(Op.super_br_if_eq_imm) => {
                const is_null = (s16.extra & 1) != 0;
                const invert = (s16.extra & 2) != 0;
                const is_u32 = (s16.extra & 4) != 0;
                if (is_null) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.@"null"));
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, if (invert) CC_NE else CC_E, @intCast(s16.imm32), flush_idx);
                } else {
                    const want_tag: u8 = if (is_u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32);
                    const imm_cmp: i32 = if (is_u32) @bitCast(@as(u32, s16.b)) else @as(i32, @as(i16, @bitCast(s16.b)));
                    const pinned_match = if (plan.getGpr(s16.a)) |ga| (ga.kind == .u32) == is_u32 else false;
                    if (pinned_match) {
                        cb.aluR32Imm(7, plan.getGpr(s16.a).?.phys, imm_cmp);
                        try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, if (invert) CC_NE else CC_E, @intCast(s16.imm32), flush_idx);
                    } else {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                        cb.aluR32Imm(7, R_RAX, want_tag);
                        const tag_miss = cb.jccRel32(CC_NE);
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                        cb.aluR32Imm(7, R_RAX, imm_cmp);
                        const take_off = cb.jccRel32(if (invert) CC_NE else CC_E);
                        const no_take_off = cb.jmpRel32();
                        cb.patchRel32Here(tag_miss);
                        const tag_miss_jmp = if (invert) cb.jmpRel32() else 0;
                        cb.patchRel32Here(no_take_off);
                        try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, pc + 1, flush_idx);
                        cb.patchRel32Here(take_off);
                        if (invert) cb.patchRel32Here(tag_miss_jmp);
                        try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, @intCast(s16.imm32), flush_idx);
                    }
                }
                prev_ended.* = true;
            },
            regtypes.OP_ARRAY_GET_PACKED_REF_IC => {
                const arr_sc: u8 = if (plan.hoist_kind == .none) R_R11 else sc0;
                if (plan.hoist_kind == .vregs_base) {
                    cb.movqXmmFromGpr(3, R_R10);
                } else {
                    cur_hoist_slot.* = -1;
                }
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 12);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                emitPinnedLoopLoadGpr(cb, plan, arr_sc, ins.b);
                cb.cmpR32Mem(arr_sc, R_R10, OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
                cb.loadIdxR64(R_RAX, R_R10, arr_sc);
                cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                cb.testR64R64(R_RAX, R_RAX);
                const ref_nz = cb.jccRel32(CC_NE);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"null"));
                const ref_done = cb.jmpRel32();
                cb.patchRel32Here(ref_nz);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.ref));
                cb.patchRel32Here(ref_done);
                if (plan.hoist_kind == .vregs_base) cb.movqGprFromXmm(R_R10, 3);
            },
            regtypes.OP_FIELD_GET_COMPACT_REF => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                if (plan.hoist_kind == .vregs_base) {
                    cb.movqXmmFromGpr(3, R_R10);
                } else {
                    cur_hoist_slot.* = -1;
                }
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.aluR32Imm(7, R_RAX, 15);
                try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.movImm32z(sc0, 0xC3E0);
                cb.btR32R32(sc0, R_RAX);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                try cb.emitColdJcc(alloc, CC_B, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                cb.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
                cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                cb.testR64R64(R_RAX, R_RAX);
                const ref_nz = cb.jccRel32(CC_NE);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"null"));
                const ref_done = cb.jmpRel32();
                cb.patchRel32Here(ref_nz);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), tag_byte);
                cb.patchRel32Here(ref_done);
                if (plan.hoist_kind == .vregs_base) cb.movqGprFromXmm(R_R10, 3);
            },
            regtypes.OP_WARM_PURE_SIDECAR => {
                switch (s16.op) {
                    @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor) => {
                        const ga = plan.getGpr(s16.a);
                        const gb = plan.getGpr(s16.b);
                        if (ga == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ta_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ta_i);
                        }
                        if (gb == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const tb_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(tb_i);
                        }
                        const any_u32_pinned = (if (ga) |g| g.kind == .u32 else false) or (if (gb) |g| g.kind == .u32 else false);
                        if (any_u32_pinned or (ga != null and gb != null)) {
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), if (any_u32_pinned) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32));
                        } else {
                            if (ga == null) {
                                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            } else {
                                cb.movImm32z(R_RAX, @intFromEnum(ValTag.i32));
                            }
                            if (gb == null) {
                                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.u32));
                                const b_nu = cb.jccRel32(CC_NE);
                                cb.movImm32z(R_RAX, @intFromEnum(ValTag.u32));
                                cb.patchRel32Here(b_nu);
                            }
                            cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                        }
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                        const opb: u8 = if (s16.op == @intFromEnum(Op.bit_and)) 0x23 else if (s16.op == @intFromEnum(Op.bit_or)) 0x0B else 0x33;
                        if (gb) |g| {
                            if (s16.op == @intFromEnum(Op.bit_and)) cb.andR32RR(R_RAX, g.phys) else if (s16.op == @intFromEnum(Op.bit_or)) cb.orR32RR(R_RAX, g.phys) else cb.xorR32RR(R_RAX, g.phys);
                        } else {
                            cb.aluR32Mem(opb, R_RAX, R_VALS, @as(i32, s16.b) * 8);
                        }
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                    },
                    @intFromEnum(Op.bit_not) => {
                        const ga = plan.getGpr(s16.a);
                        if (ga == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ta_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ta_i);
                            cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                        } else {
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), if (ga.?.kind == .u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32));
                        }
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                        cb.b(0xF7); cb.b(0xD0); // not %eax
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                    },
                    @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32) => {
                        if (plan.getGpr(s16.a) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const sa_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(sa_i);
                        }
                        if (plan.getGpr(s16.b) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const sb_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(sb_i);
                        }
                        const lim: i32 = if (s16.imm32 > 0) s16.imm32 else 32;
                        emitPinnedLoopLoadGpr(cb, plan, R_CL_SCRATCH, s16.b);
                        cb.aluR32Imm(7, R_CL_SCRATCH, lim);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .trap_shift);
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                        const ext: u8 = if (s16.op == @intFromEnum(Op.shl_i32)) 4 else if (s16.op == @intFromEnum(Op.shr_i32)) 7 else 5;
                        cb.shiftR32Cl(ext, R_RAX);
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    },
                    @intFromEnum(Op.int_wrap) => {
                        if (plan.getGpr(s16.a) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const iw_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(iw_i);
                        }
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                        switch (s16.imm32) {
                            8 => { cb.b(0x0F); cb.b(0xBE); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                            -8 => { cb.andR32Imm32(R_RAX, 0xFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                            16 => { cb.b(0x0F); cb.b(0xBF); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                            -16 => { cb.andR32Imm32(R_RAX, 0xFFFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                            -32 => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)),
                            else => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)),
                        }
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                    },
                    @intFromEnum(Op.math_binary) => {
                        if (plan.getGpr(s16.a) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ma_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ma_i);
                        }
                        if (plan.getGpr(s16.b) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const mb_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(mb_i);
                        }
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                        if (plan.getGpr(s16.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    },
                    else => unreachable,
                }
            },
            @intFromEnum(Op.int_wrap) => {
                if (plan.getGpr(ins.a) == null) {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const iw_ok = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.patchRel32Here(iw_ok);
                }
                emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                switch (ins.imm32) {
                    8 => {
                        cb.b(0x0F); cb.b(0xBE); cb.b(0xC0); // movsbl %al, %eax
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    -8 => {
                        cb.andR32Imm32(R_RAX, 0xFF);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                    },
                    16 => {
                        cb.b(0x0F); cb.b(0xBF); cb.b(0xC0); // movswl %ax, %eax
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    -16 => {
                        cb.andR32Imm32(R_RAX, 0xFFFF);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                    },
                    -32 => cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32)),
                    else => cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32)),
                }
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
            },
            regtypes.OP_FIELD_GET_COMPACT_SCALAR => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                const skip_tag = (imm_u & (1 << 23)) != 0;
                if (plan.hoist_kind == .vregs_base) cb.movqXmmFromGpr(3, R_R10) else cur_hoist_slot.* = -1;
                // Safe tag check without clobbering R_R9!
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.aluR32Imm(7, R_RAX, 15);
                try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.movImm32z(sc0, 0xC3E0);
                cb.btR32R32(sc0, R_RAX);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                try cb.emitColdJcc(alloc, CC_B, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                cb.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                if (tag_byte == @intFromEnum(ValTag.f64)) {
                    if (plan.getXmm(ins.dst)) |xd| {
                        cb.sseSdMem(0x10, xd.phys, R_R10, @as(i32, ins.b) * 8);
                        plan.markDirtyXmm(ins.dst, false);
                    } else {
                        cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    }
                } else if (tag_byte == @intFromEnum(ValTag.f32)) {
                    if (plan.getXmm(ins.dst)) |xd| {
                        cb.sseSsMem(0x10, xd.phys, R_R10, @as(i32, ins.b) * 8);
                        plan.markDirtyXmm(ins.dst, false);
                    } else {
                        cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    }
                } else {
                    cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
                    emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                }
                if (!skip_tag) cb.storeImm8(R_TAGS, @intCast(ins.dst), tag_byte);
                if (plan.hoist_kind == .vregs_base) cb.movqGprFromXmm(R_R10, 3);
            },
            regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                if (plan.hoist_kind == .vregs_base) cb.movqXmmFromGpr(3, R_R10) else cur_hoist_slot.* = -1;
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.aluR32Imm(7, R_RAX, 15);
                try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                cb.movImm32z(sc0, 0xC3E0);
                cb.btR32R32(sc0, R_RAX);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                try cb.emitColdJcc(alloc, CC_B, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                cb.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                const val_pinned_match = if (plan.getXmm(ins.dst)) |xd|
                    @intFromEnum(xd.kind.toValTag()) == tag_byte
                else if (plan.getGpr(ins.dst)) |gd|
                    @intFromEnum(gd.kind.toValTag()) == tag_byte
                else
                    false;
                if (!val_pinned_match) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.dst), tag_byte);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                }
                if (tag_byte == @intFromEnum(ValTag.f64)) {
                    emitPinnedLoopLoadF64(cb, plan, 0, ins.dst);
                    cb.canonF64XmmInPlace(0);
                    cb.sseSdStore(R_R10, @as(i32, ins.b) * 8, 0);
                } else if (tag_byte == @intFromEnum(ValTag.f32)) {
                    emitPinnedLoopLoadF32(cb, plan, 0, ins.dst);
                    cb.canonF32XmmInPlace(0);
                    cb.movdGprFromXmm(R_RAX, 0);
                    cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_RAX);
                } else {
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                    cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_RAX);
                }
                if (plan.hoist_kind == .vregs_base) cb.movqGprFromXmm(R_R10, 3);
            },
            @intFromEnum(Op.scratch_span_get) => {
                const hs_opt = if (plan.findHoist(s16.a)) |hs|
                    (if (hoistMatchesScratch(plan.hoists[hs].kind) != null) hs else null)
                else
                    null;
                if (hs_opt) |hs| {
                    const hk_use = hoistMatchesScratch(plan.hoists[hs].kind).?;
                    const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
                    if (bulk_mode) {
                        emitSelectHoistPtrOnly(cb, plan, hs, cur_hoist_slot);
                    } else {
                        emitSelectHoistSlot(cb, plan, hs, cur_hoist_slot);
                    }
                    if (const_idx) {
                        cb.movImm32z(sc0, @bitCast(s16.imm32));
                    } else {
                        if (!bulk_mode and plan.getGpr(s16.b) == null and !isStaticIntReg(f, s16.b)) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ok_i);
                        }
                        emitPinnedLoopLoadGpr(cb, plan, sc0, s16.b);
                    }
                    if (!bulk_mode) {
                        cb.cmpR32R32(sc0, R_R11);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    }
                    switch (hk_use) {
                        .scratch_f32 => {
                            if (plan.getXmm(s16.dst)) |xd| {
                                cb.sseSsIdx(0x10, xd.phys, R_R10, sc0, 2);
                                plan.markDirtyXmm(s16.dst, false);
                            } else {
                                cb.sseSsIdx(0x10, 0, R_R10, sc0, 2);
                                cb.movdGprFromXmm(R_RAX, 0);
                                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                            }
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                        },
                        .scratch_f64 => {
                            if (plan.getXmm(s16.dst)) |xd| {
                                cb.sseSdIdx(0x10, xd.phys, R_R10, sc0, 3);
                                plan.markDirtyXmm(s16.dst, false);
                            } else {
                                cb.loadIdxR64(R_RAX, R_R10, sc0);
                                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                            }
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                        },
                        .scratch_bool => {
                            cb.loadIdxU8z(R_RAX, R_R10, sc0);
                            cb.testR32R32(R_RAX, R_RAX);
                            cb.setccR8(0x95, R_RAX);
                            emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                        },
                        .scratch_i32 => {
                            cb.loadIdxR32(R_RAX, R_R10, sc0);
                            emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                        },
                        else => {
                            cb.loadIdxU8z(R_RAX, R_R10, sc0);
                            emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32));
                        },
                    }
                } else {
                    if (plan.hoist_kind != .vregs_base) cur_hoist_slot.* = -1;
                    const const_idx_opt: ?u32 = if ((s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0) @bitCast(s16.imm32) else null;
                    const static_dst = (s16.extra & 1) != 0;
                    try emitPinnedLoopScratchGetInline(cb, alloc, plan, s16.a, s16.b, s16.dst, const_idx_opt, !isStaticIntReg(f, s16.b), !static_dst, pc, cur_blk_start, cur_blk_cost);
                }
            },
            @intFromEnum(Op.scratch_span_set) => {
                const hs_opt = if (plan.findHoist(s16.a)) |hs|
                    (if (plan.hoists[hs].mut and hoistMatchesScratch(plan.hoists[hs].kind) != null) hs else null)
                else
                    null;
                const is_imm = s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT;
                if (hs_opt != null and (is_imm or s16.extra == 0 or s16.extra == super_mod.SCRATCH_SET_EXTRA_FUSED_IDX)) {
                    const hs = hs_opt.?;
                    const hk_use = hoistMatchesScratch(plan.hoists[hs].kind).?;
                    if (bulk_mode) {
                        emitSelectHoistPtrOnly(cb, plan, hs, cur_hoist_slot);
                    } else {
                        emitSelectHoistSlot(cb, plan, hs, cur_hoist_slot);
                        if (plan.getGpr(s16.b) == null and !isStaticIntReg(f, s16.b)) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ok_i);
                        }
                    }
                    emitPinnedLoopLoadGpr(cb, plan, sc0, s16.b);
                    if (!bulk_mode) {
                        cb.cmpR32R32(sc0, R_R11);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    }
                    if (is_imm) {
                        const imm_u: u32 = @bitCast(s16.imm32);
                        switch (hk_use) {
                            .scratch_bool => {
                                cb.movImm32z(R_RAX, if (imm_u != 0) 1 else 0);
                                cb.storeIdxU8(R_R10, sc0, R_RAX);
                            },
                            .scratch_u8 => {
                                cb.movImm32z(R_RAX, imm_u & 0xFF);
                                cb.storeIdxU8(R_R10, sc0, R_RAX);
                            },
                            .scratch_i32 => {
                                cb.movImm32z(R_RAX, imm_u);
                                cb.storeIdxR32(R_R10, sc0, R_RAX);
                            },
                            else => try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .cold_pure),
                        }
                    } else {
                        switch (hk_use) {
                            .scratch_f32 => {
                                if (plan.getXmm(s16.dst) == null) {
                                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                                }
                                emitPinnedLoopLoadF32(cb, plan, 0, s16.dst);
                                cb.canonF32XmmInPlace(0);
                                cb.sseSsStoreIdx(R_R10, sc0, 2, 0);
                            },
                            .scratch_f64 => {
                                if (plan.getXmm(s16.dst) == null) {
                                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                                }
                                emitPinnedLoopLoadF64(cb, plan, 0, s16.dst);
                                cb.canonF64XmmInPlace(0);
                                cb.sseSdStoreIdx(R_R10, sc0, 3, 0);
                            },
                            .scratch_bool => {
                                if (plan.getGpr(s16.dst) == null) {
                                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                                }
                                emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.dst);
                                cb.testR32R32(R_RAX, R_RAX);
                                cb.setccR8(0x95, R_RAX);
                                cb.andR32Imm32(R_RAX, 1);
                                cb.storeIdxU8(R_R10, sc0, R_RAX);
                            },
                            .scratch_i32 => {
                                if (plan.getGpr(s16.dst) == null) {
                                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                                }
                                emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.dst);
                                cb.storeIdxR32(R_R10, sc0, R_RAX);
                            },
                            else => {
                                if (plan.getGpr(s16.dst) == null) {
                                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
                                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                                    const ok_u = cb.jccRel32(CC_E);
                                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                                    cb.patchRel32Here(ok_u);
                                }
                                emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.dst);
                                cb.storeIdxU8(R_R10, sc0, R_RAX);
                            },
                        }
                    }
                } else if (is_imm or s16.extra == 0) {
                    if (plan.hoist_kind != .vregs_base) cur_hoist_slot.* = -1;
                    const imm_opt: ?u32 = if (is_imm) @bitCast(s16.imm32) else null;
                    try emitPinnedLoopScratchSetInline(cb, alloc, plan, s16.a, s16.b, s16.dst, imm_opt, !isStaticIntReg(f, s16.b), true, null, pc, cur_blk_start, cur_blk_cost);
                } else {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                }
            },
            regtypes.OP_FASTCALL_BUILTIN => {
                const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                const host_info = probeHostHookLayout();
                cb.movqXmmFromGpr(3, R_R10);
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, host_info.off, host_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                cb.movqGprFromXmm(R_R10, 3);
                switch (fc_id) {
                    @intFromEnum(regtypes.FastCallId.math_sqrt) => {
                        if (plan.getXmm(ins.a) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        }
                        if (plan.getXmm(ins.dst)) |xd| {
                            if (plan.getXmm(ins.a)) |xa| {
                                cb.sqrtsdRR(xd.phys, xa.phys);
                            } else {
                                cb.sseSdMem(0x10, 0, R_VALS, @as(i32, ins.a) * 8);
                                cb.sqrtsdRR(xd.phys, 0);
                            }
                            plan.markDirtyXmm(ins.dst, true);
                        } else {
                            emitPinnedLoopLoadF64(cb, plan, 0, ins.a);
                            cb.sqrtsdRR(0, 0);
                            emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, true);
                        }
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    },
                    @intFromEnum(regtypes.FastCallId.math_abs) => {
                        if (plan.getXmm(ins.a) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        }
                        emitPinnedLoopLoadF64(cb, plan, 0, ins.a);
                        cb.movImm64(R_RAX, 0x7FFF_FFFF_FFFF_FFFF);
                        cb.movqXmmFromGpr(1, R_RAX);
                        cb.ssePdRR(0x54, 0, 1);
                        emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, true);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    },
                    @intFromEnum(regtypes.FastCallId.math_min),
                    @intFromEnum(regtypes.FastCallId.math_max),
                    => if (ins.b >= 2) {
                        if (plan.getXmm(ins.a) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        }
                        if (plan.getXmm(ins.a + 1) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        }
                        emitPinnedLoopLoadF64(cb, plan, 0, ins.a);
                        emitPinnedLoopLoadF64(cb, plan, 1, ins.a + 1);
                        emitJsMinMaxF64Xmm01(cb, fc_id == @intFromEnum(regtypes.FastCallId.math_max));
                        emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, false);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    } else try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin),
                    @intFromEnum(regtypes.FastCallId.math_imul) => {
                        if (plan.getGpr(ins.a) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_a = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                            cb.patchRel32Here(ok_a);
                        }
                        if (plan.getGpr(ins.a + 1) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a + 1));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_b = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                            cb.patchRel32Here(ok_b);
                        }
                        emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.a + 1)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.a + 1) * 8);
                        emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    @intFromEnum(regtypes.FastCallId.math_clz32) => {
                        if (plan.getGpr(ins.a) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_a = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                            cb.patchRel32Here(ok_a);
                        }
                        emitPinnedLoopLoadGpr(cb, plan, sc0, ins.a);
                        cb.testR32R32(sc0, sc0);
                        const nz = cb.jccRel32(CC_NE);
                        cb.movImm32z(R_RAX, 32);
                        const done = cb.jmpRel32();
                        cb.patchRel32Here(nz);
                        cb.bsrR32R32(R_RAX, sc0);
                        cb.aluR32Imm(6, R_RAX, 31);
                        cb.patchRel32Here(done);
                        emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    @intFromEnum(regtypes.FastCallId.math_fround) => {
                        if (plan.getXmm(ins.a)) |xa| {
                            if (xa.kind == .f32) {
                                if (xa.phys != 0) cb.sseSsRR(0x10, 0, xa.phys);
                            } else {
                                cb.cvtsd2ssRR(0, xa.phys);
                            }
                        } else if (plan.getGpr(ins.a)) |ga| {
                            if (ga.kind == .i32) {
                                cb.cvtsi2ssR32(0, ga.phys);
                            } else if (ga.kind == .u32) {
                                cb.movR32R32(R_RAX, ga.phys);
                                emitCvtsi2ssR64(cb, 0, R_RAX);
                            } else {
                                try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                            }
                        } else {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                            const is_f64 = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                            const is_f32 = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                            cb.loadR32(sc0, R_VALS, @as(i32, ins.a) * 8);
                            cb.cvtsi2ssR32(0, sc0);
                            const di = cb.jmpRel32();
                            cb.patchRel32Here(is_f32);
                            cb.sseSsMem(0x10, 0, R_VALS, @as(i32, ins.a) * 8);
                            const df = cb.jmpRel32();
                            cb.patchRel32Here(is_f64);
                            cb.sseSdMem(0x10, 0, R_VALS, @as(i32, ins.a) * 8);
                            cb.cvtsd2ssRR(0, 0);
                            cb.patchRel32Here(di);
                            cb.patchRel32Here(df);
                        }
                        emitPinnedLoopStoreF32(cb, plan, ins.dst, 0, true);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                    },
                    @intFromEnum(regtypes.FastCallId.vec2f) => if (ins.b >= 2) {
                        if (plan.getXmm(ins.a) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        }
                        if (plan.getXmm(ins.a + 1) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        }
                        emitPinnedLoopLoadF32(cb, plan, 0, ins.a);
                        cb.canonF32XmmInPlace(0);
                        cb.sseSsStore(R_VALS, @as(i32, ins.dst) * 8, 0);
                        emitPinnedLoopLoadF32(cb, plan, 0, ins.a + 1);
                        cb.canonF32XmmInPlace(0);
                        cb.sseSsStore(R_VALS, @as(i32, ins.dst) * 8 + 4, 0);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    } else try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin),
                    @intFromEnum(regtypes.FastCallId.vec_add),
                    @intFromEnum(regtypes.FastCallId.vec_sub),
                    @intFromEnum(regtypes.FastCallId.vec_mul),
                    => if (ins.b >= 2) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        emitLoadVec2Low(cb, 0, R_VALS, @as(i32, ins.a) * 8);
                        emitLoadVec2Low(cb, 1, R_VALS, @as(i32, ins.a + 1) * 8);
                        const ps_op: u8 = if (fc_id == @intFromEnum(regtypes.FastCallId.vec_add)) 0x58 else if (fc_id == @intFromEnum(regtypes.FastCallId.vec_sub)) 0x5C else 0x59;
                        cb.ssePsRR(ps_op, 0, 1);
                        cb.canonVec4XmmInPlace(0);
                        emitStoreVec2Low(cb, R_VALS, @as(i32, ins.dst) * 8, 0);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    } else try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin),
                    @intFromEnum(regtypes.FastCallId.vec_scale) => if (ins.b >= 2) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        if (plan.getXmm(ins.a + 1) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        }
                        emitLoadVec2Low(cb, 0, R_VALS, @as(i32, ins.a) * 8);
                        emitPinnedLoopLoadF32(cb, plan, 1, ins.a + 1);
                        cb.shufPsRR(1, 1, 0x00);
                        cb.ssePsRR(0x59, 0, 1);
                        cb.canonVec4XmmInPlace(0);
                        emitStoreVec2Low(cb, R_VALS, @as(i32, ins.dst) * 8, 0);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    } else try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin),
                    @intFromEnum(regtypes.FastCallId.vec_clamp) => if (ins.b >= 3) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        emitVec2fClampRegs(cb, sc0, @as(i32, ins.a) * 8, @as(i32, ins.a + 1) * 8, @as(i32, ins.a + 2) * 8, @as(i32, ins.dst) * 8);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    } else try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin),
                    else => try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin),
                }
            },
            @intFromEnum(Op.vec_field_get) => {
                const imm_u: u32 = @bitCast(ins.imm32);
                if ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) == 0) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    if (plan.getXmm(ins.dst)) |xd| {
                        cb.sseSsMem(0x10, xd.phys, R_VALS, @as(i32, ins.a) * 8 + @as(i32, ins.b) * 4);
                        plan.markDirtyXmm(ins.dst, true);
                    } else {
                        cb.sseSsMem(0x10, 0, R_VALS, @as(i32, ins.a) * 8 + @as(i32, ins.b) * 4);
                        emitPinnedLoopStoreF32(cb, plan, ins.dst, 0, true);
                    }
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                } else {
                    const av: i32 = @intCast((imm_u >> 8) & 0xFF);
                    if (plan.getXmm(ins.dst)) |xd| {
                        cb.sseSsMem(0x10, xd.phys, R_R10, av * 16 + @as(i32, ins.b) * 4);
                        plan.markDirtyXmm(ins.dst, true);
                    } else {
                        cb.sseSsMem(0x10, 0, R_R10, av * 16 + @as(i32, ins.b) * 4);
                        emitPinnedLoopStoreF32(cb, plan, ins.dst, 0, true);
                    }
                    if ((imm_u & regtypes.VEC_FIELD_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                    }
                }
            },
            @intFromEnum(Op.vec_op) => {
                const op_u: u32 = @bitCast(ins.imm32);
                const base_op: u8 = @truncate(op_u & 0xFF);
                const vkind: u8 = @truncate((op_u >> 8) & 0xFF);
                if ((op_u & regtypes.VEC_IMM_VREG_PACKED) == 0) {
                    const da_l: i32 = @as(i32, ins.a) * 8;
                    const dd_l: i32 = @as(i32, ins.dst) * 8;
                    if (base_op == rt_mod.vec_math.VEC_OP_VEC2F) {
                        if (plan.getXmm(ins.a) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                        if (plan.getXmm(ins.a + 1) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                        emitPinnedLoopLoadF32(cb, plan, 0, ins.a);
                        cb.canonF32XmmInPlace(0);
                        cb.sseSsStore(R_VALS, dd_l, 0);
                        emitPinnedLoopLoadF32(cb, plan, 0, ins.a + 1);
                        cb.canonF32XmmInPlace(0);
                        cb.sseSsStore(R_VALS, dd_l + 4, 0);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    } else if (vkind == rt_mod.vec_math.VEC_KIND_VEC2F and base_op == rt_mod.vec_math.VEC_OP_SCALE and ins.b >= 2) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        if (plan.getXmm(ins.a + 1) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                        emitLoadVec2Low(cb, 0, R_VALS, da_l);
                        emitPinnedLoopLoadF32(cb, plan, 1, ins.a + 1);
                        cb.shufPsRR(1, 1, 0x00);
                        cb.ssePsRR(0x59, 0, 1);
                        cb.canonVec4XmmInPlace(0);
                        emitStoreVec2Low(cb, R_VALS, dd_l, 0);
                        if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    } else if (vkind == rt_mod.vec_math.VEC_KIND_VEC2F and base_op == rt_mod.vec_math.VEC_OP_CLAMP and ins.b >= 3) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        emitVec2fClampRegs(cb, sc0, da_l, da_l + 8, da_l + 16, dd_l);
                        if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    } else {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        emitLoadVec2Low(cb, 0, R_VALS, da_l);
                        emitLoadVec2Low(cb, 1, R_VALS, da_l + 8);
                        const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                        cb.ssePsRR(ps_op, 0, 1);
                        cb.canonVec4XmmInPlace(0);
                        emitStoreVec2Low(cb, R_VALS, dd_l, 0);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    }
                    return;
                }
                const dv: u8 = @truncate(s16.extra);
                const a0v: u8 = @truncate(s16.extra >> 8);
                const a1v: u8 = @truncate(s16.extra >> 16);
                const a2v: u8 = @truncate(s16.extra >> 24);
                const VSse = struct {
                    inline fn matCol(c: *StencilCodeBuf, a0_off: i32, v_x: u8, out_disp: i32) void {
                        c.ssePsRR(0x28, 0, v_x); c.shufPsRR(0, 0, 0x00); c.ssePsMem(0x59, 0, R_R10, a0_off + 0);
                        c.ssePsRR(0x28, 1, v_x); c.shufPsRR(1, 1, 0x55); c.ssePsMem(0x59, 1, R_R10, a0_off + 16);
                        c.ssePsRR(0x58, 0, 1);
                        c.ssePsRR(0x28, 1, v_x); c.shufPsRR(1, 1, 0xAA); c.ssePsMem(0x59, 1, R_R10, a0_off + 32);
                        c.ssePsRR(0x28, 2, v_x); c.shufPsRR(2, 2, 0xFF); c.ssePsMem(0x59, 2, R_R10, a0_off + 48);
                        c.ssePsRR(0x58, 1, 2);
                        c.ssePsRR(0x58, 0, 1);
                        c.ssePsStore(R_R10, out_disp, 0);
                    }
                    inline fn mul2(c: *StencilCodeBuf, xr: u8, qbase: i32, la: i32, lb: i32) void {
                        c.sseSsMem(0x10, xr, R_R10, qbase + lb * 4);
                        c.sseSsRR(0x58, xr, xr);
                        c.sseSsMem(0x59, xr, R_R10, qbase + la * 4);
                    }
                    inline fn oneSubSum(c: *StencilCodeBuf, dst_x: u8, qbase: i32, a0: i32, a1: i32, b0: i32, b1: i32) void {
                        mul2(c, 1, qbase, a0, a1);
                        mul2(c, 2, qbase, b0, b1);
                        c.sseSsRR(0x58, 1, 2);
                        c.movImm32z(R_RAX, 0x3F80_0000);
                        c.movdXmmFromGpr(dst_x, R_RAX);
                        c.sseSsRR(0x5C, dst_x, 1);
                    }
                    inline fn sumOrSub(c: *StencilCodeBuf, dst_x: u8, qbase: i32, is_sub: bool, a0: i32, a1: i32, b0: i32, b1: i32) void {
                        mul2(c, dst_x, qbase, a0, a1);
                        mul2(c, 1, qbase, b0, b1);
                        c.sseSsRR(if (is_sub) 0x5C else 0x58, dst_x, 1);
                    }
                    inline fn packVec3Store(c: *StencilCodeBuf, sbase: i32, slane: i32, ddisp: i32) void {
                        c.sseSsMem(0x10, 1, R_R10, sbase + slane * 4);
                        c.shufPsRR(1, 1, 0x00);
                        c.ssePsRR(0x57, 3, 3);
                        c.ssePsRR(0x14, 0, 4);
                        c.ssePsRR(0x14, 5, 3);
                        c.ssePsRR(0x16, 0, 5);
                        c.ssePsRR(0x59, 0, 1);
                        c.ssePsStore(R_R10, ddisp, 0);
                    }
                };
                switch (base_op) {
                    rt_mod.vec_math.VEC_OP_VEC3F => {
                        emitPinnedLoopLoadF32(cb, plan, 0, ins.a);
                        emitPinnedLoopLoadF32(cb, plan, 1, ins.a + 1);
                        emitPinnedLoopLoadF32(cb, plan, 2, ins.a + 2);
                        cb.ssePsRR(0x57, 3, 3);
                        cb.ssePsRR(0x14, 0, 1);
                        cb.ssePsRR(0x14, 2, 3);
                        cb.ssePsRR(0x16, 0, 2);
                        cb.ssePsStore(R_R10, @as(i32, dv) * 16, 0);
                    },
                    rt_mod.vec_math.VEC_OP_VEC4F => {
                        emitPinnedLoopLoadF32(cb, plan, 0, ins.a);
                        emitPinnedLoopLoadF32(cb, plan, 1, ins.a + 1);
                        emitPinnedLoopLoadF32(cb, plan, 2, ins.a + 2);
                        emitPinnedLoopLoadF32(cb, plan, 3, ins.a + 3);
                        cb.ssePsRR(0x14, 0, 1);
                        cb.ssePsRR(0x14, 2, 3);
                        cb.ssePsRR(0x16, 0, 2);
                        cb.ssePsStore(R_R10, @as(i32, dv) * 16, 0);
                    },
                    rt_mod.vec_math.VEC_OP_ADD, rt_mod.vec_math.VEC_OP_SUB, rt_mod.vec_math.VEC_OP_MUL => {
                        const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                        cb.ssePsMem(0x28, 0, R_R10, @as(i32, a0v) * 16);
                        cb.ssePsMem(ps_op, 0, R_R10, @as(i32, a1v) * 16);
                        if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) {
                            cb.ssePsRR(0x57, 1, 1);
                            cb.ssePsRR(0x28, 2, 0);
                            cb.shufPsRR(2, 2, 0x0A);
                            cb.ssePsRR(0x14, 2, 1);
                            cb.ssePsRR(0x16, 0, 2);
                        }
                        cb.ssePsStore(R_R10, @as(i32, dv) * 16, 0);
                    },
                    rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 => {
                        cb.ssePsMem(0x28, 4, R_R10, @as(i32, a0v) * 16);
                        cb.ssePsMem(0x28, 5, R_R10, @as(i32, a1v) * 16);
                        cb.ssePsRR(0x28, 0, 4); cb.shufPsRR(0, 0, 0xC9);
                        cb.ssePsRR(0x28, 1, 5); cb.shufPsRR(1, 1, 0xD2);
                        cb.ssePsRR(0x59, 0, 1);
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xD2);
                        cb.ssePsRR(0x28, 3, 5); cb.shufPsRR(3, 3, 0xC9);
                        cb.ssePsRR(0x59, 2, 3);
                        cb.ssePsRR(0x5C, 0, 2);
                        cb.movImm32z(R_RAX, 0x4000_0000);
                        cb.movdXmmFromGpr(3, R_RAX);
                        cb.shufPsRR(3, 3, 0x00);
                        cb.ssePsRR(0x59, 0, 3);
                        cb.ssePsRR(0x28, 3, 0);
                        cb.ssePsRR(0x28, 0, 4); cb.shufPsRR(0, 0, 0xC9);
                        cb.ssePsRR(0x28, 1, 3); cb.shufPsRR(1, 1, 0xD2);
                        cb.ssePsRR(0x59, 0, 1);
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xD2);
                        cb.ssePsRR(0x28, 1, 3); cb.shufPsRR(1, 1, 0xC9);
                        cb.ssePsRR(0x59, 2, 1);
                        cb.ssePsRR(0x5C, 0, 2);
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xFF);
                        cb.ssePsRR(0x59, 3, 2);
                        cb.ssePsRR(0x58, 5, 3);
                        cb.ssePsRR(0x58, 0, 5);
                        cb.ssePsRR(0x57, 1, 1);
                        cb.ssePsRR(0x28, 2, 0);
                        cb.shufPsRR(2, 2, 0x0A);
                        cb.ssePsRR(0x14, 2, 1);
                        cb.ssePsRR(0x16, 0, 2);
                        cb.ssePsStore(R_R10, @as(i32, dv) * 16, 0);
                    },
                    rt_mod.vec_math.VEC_OP_MAT4F_TRS => {
                        const tb: i32 = @as(i32, a0v) * 16;
                        const qb: i32 = @as(i32, a1v) * 16;
                        const sb: i32 = @as(i32, a2v) * 16;
                        const db_v: i32 = @as(i32, dv) * 16;
                        VSse.oneSubSum(cb, 0, qb, 1, 1, 2, 2);
                        VSse.sumOrSub(cb, 4, qb, false, 0, 1, 3, 2);
                        VSse.sumOrSub(cb, 5, qb, true, 0, 2, 3, 1);
                        VSse.packVec3Store(cb, sb, 0, db_v + 0);
                        VSse.sumOrSub(cb, 0, qb, true, 0, 1, 3, 2);
                        VSse.oneSubSum(cb, 4, qb, 0, 0, 2, 2);
                        VSse.sumOrSub(cb, 5, qb, false, 1, 2, 3, 0);
                        VSse.packVec3Store(cb, sb, 1, db_v + 16);
                        VSse.sumOrSub(cb, 0, qb, false, 0, 2, 3, 1);
                        VSse.sumOrSub(cb, 4, qb, true, 1, 2, 3, 0);
                        VSse.oneSubSum(cb, 5, qb, 0, 0, 1, 1);
                        VSse.packVec3Store(cb, sb, 2, db_v + 32);
                        cb.ssePsMem(0x28, 0, R_R10, tb);
                        cb.ssePsRR(0x28, 2, 0);
                        cb.shufPsRR(2, 2, 0x0A);
                        cb.movImm32z(R_RAX, 0x3F80_0000);
                        cb.movdXmmFromGpr(1, R_RAX);
                        cb.ssePsRR(0x14, 2, 1);
                        cb.ssePsRR(0x16, 0, 2);
                        cb.ssePsStore(R_R10, db_v + 48, 0);
                    },
                    rt_mod.vec_math.VEC_OP_MAT4_MUL => {
                        inline for (0..4) |col| {
                            cb.ssePsMem(0x28, 4, R_R10, @as(i32, a1v) * 16 + @as(i32, col) * 16);
                            VSse.matCol(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16 + @as(i32, col) * 16);
                        }
                    },
                    rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => {
                        cb.ssePsMem(0x28, 4, R_R10, @as(i32, a1v) * 16);
                        VSse.matCol(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16);
                    },
                    else => unreachable,
                }
                const dst_vt: u8 = switch (base_op) {
                    rt_mod.vec_math.VEC_OP_VEC3F, rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 => @intFromEnum(ValTag.vec3f),
                    rt_mod.vec_math.VEC_OP_VEC4F, rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => @intFromEnum(ValTag.vec4f),
                    rt_mod.vec_math.VEC_OP_ADD, rt_mod.vec_math.VEC_OP_SUB, rt_mod.vec_math.VEC_OP_MUL => if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) @intFromEnum(ValTag.vec3f) else @intFromEnum(ValTag.vec4f),
                    rt_mod.vec_math.VEC_OP_MAT4F_TRS, rt_mod.vec_math.VEC_OP_MAT4_MUL => @intFromEnum(ValTag.mat4f),
                    else => 0,
                };
                if (ins.dst < 256) {
                    cur_vslot[ins.dst] = dv;
                    cur_vtag[ins.dst] = dst_vt;
                }
            },
            regtypes.OP_VEC_MOV => {
                const dv: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                const sv = cur_vslot[ins.a];
                const svt = cur_vtag[ins.a];
                if (sv != NO_REG8 and svt != 0) {
                    if (sv != dv) {
                        cb.ssePsMem(0x28, 0, R_R10, @as(i32, sv) * 16);
                        cb.ssePsStore(R_R10, @as(i32, dv) * 16, 0);
                        if (svt == @intFromEnum(ValTag.mat4f)) {
                            inline for (1..4) |k| {
                                cb.ssePsMem(0x28, 0, R_R10, @as(i32, sv + @as(u8, k)) * 16);
                                cb.ssePsStore(R_R10, @as(i32, dv + @as(u8, k)) * 16, 0);
                            }
                        }
                    }
                    if (ins.dst < 256) {
                        cur_vslot[ins.dst] = dv;
                        cur_vtag[ins.dst] = svt;
                    }
                    // Deferred handle pack handled by `emitFlushPlan` via `plan.recordPack`!
                } else {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .vec_mov_vreg);
                }
            },
            @intFromEnum(Op.math_unary) => {
                const mop: u32 = @bitCast(s16.imm32);
                if (mop == @intFromEnum(bc.MathUnaryOp.sqrt)) {
                    if (plan.getXmm(s16.a) == null) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .math_unary_slow);
                    }
                    if (plan.getXmm(s16.dst)) |xd| {
                        if (plan.getXmm(s16.a)) |xa| {
                            cb.sqrtsdRR(xd.phys, xa.phys);
                        } else {
                            cb.sseSdMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                            cb.sqrtsdRR(xd.phys, 0);
                        }
                        plan.markDirtyXmm(s16.dst, true);
                    } else {
                        emitPinnedLoopLoadF64(cb, plan, 0, s16.a);
                        cb.sqrtsdRR(0, 0);
                        emitPinnedLoopStoreF64(cb, plan, s16.dst, 0, true);
                    }
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                } else if (mop == @intFromEnum(bc.MathUnaryOp.abs)) {
                    if (plan.getXmm(s16.a) == null) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .math_unary_slow);
                    }
                    emitPinnedLoopLoadF64(cb, plan, 0, s16.a);
                    cb.movImm64(R_RAX, 0x7FFF_FFFF_FFFF_FFFF);
                    cb.movqXmmFromGpr(1, R_RAX);
                    cb.ssePdRR(0x54, 0, 1); // andpd xmm0, xmm1
                    emitPinnedLoopStoreF64(cb, plan, s16.dst, 0, true);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                } else {
                    emitPinnedLoopLoadGpr(cb, plan, sc0, s16.a);
                    cb.testR32R32(sc0, sc0);
                    const nz = cb.jccRel32(CC_NE);
                    cb.movImm32z(R_RAX, 32);
                    const cd = cb.jmpRel32();
                    cb.patchRel32Here(nz);
                    cb.bsrR32R32(R_RAX, sc0);
                    cb.aluR32Imm(6, R_RAX, 31);
                    cb.patchRel32Here(cd);
                    emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                }
            },
            @intFromEnum(Op.math_binary) => {
                emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                if (plan.getGpr(s16.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            },
            @intFromEnum(Op.conv_scalar) => {
                const static_dst = (s16.extra != 0);
                if (s16.extra == regtypes.CONV_EXTRA_STATIC_I32_TO_U32) {
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                    cb.testR32R32(R_RAX, R_RAX);
                    try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                    return;
                }
                const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
                switch (conv) {
                    .wrap_to_i8, .wrap_to_i16, .wrap_to_i32, .bits_f32_to_i32,
                    .wrap_to_u8, .wrap_to_u16, .wrap_to_u32, .bits_f32_to_u32,
                    => {
                        if (plan.getXmm(s16.a)) |xa| {
                            cb.movdGprFromXmm(R_RAX, xa.phys);
                        } else {
                            emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                        }
                        const out_tag: ValTag = switch (conv) {
                            .wrap_to_i8 => blk: {
                                cb.b(0x0F); cb.b(0xBE); cb.b(0xC0); // movsbl %al, %eax
                                break :blk .i32;
                            },
                            .wrap_to_i16 => blk: {
                                cb.b(0x0F); cb.b(0xBF); cb.b(0xC0); // movswl %ax, %eax
                                break :blk .i32;
                            },
                            .wrap_to_u8 => blk: {
                                cb.andR32Imm32(R_RAX, 0xFF);
                                break :blk .u32;
                            },
                            .wrap_to_u16 => blk: {
                                cb.andR32Imm32(R_RAX, 0xFFFF);
                                break :blk .u32;
                            },
                            .wrap_to_u32, .bits_f32_to_u32 => .u32,
                            else => .i32,
                        };
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                        if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(out_tag));
                    },
                    .bits_u32_to_f32, .bits_i32_to_f32 => {
                        if (plan.getXmm(s16.a)) |xa| {
                            const src_nan = (plan.unwashed_nan_mask & (@as(u16, 1) << @intCast(xa.phys))) != 0;
                            if (plan.getXmm(s16.dst)) |xd| {
                                if (xd.phys != xa.phys) cb.sseSsRR(0x10, xd.phys, xa.phys);
                                plan.markDirtyXmm(s16.dst, src_nan);
                            } else {
                                emitPinnedLoopStoreF32(cb, plan, s16.dst, xa.phys, src_nan);
                            }
                        } else {
                            emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.a);
                            if (plan.getXmm(s16.dst)) |xd| {
                                cb.movdXmmFromGpr(xd.phys, R_RAX);
                                plan.markDirtyXmm(s16.dst, false);
                            } else {
                                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                            }
                        }
                        if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                    },
                    .checked_to_f64 => {
                        if (plan.getGpr(s16.a)) |ga| {
                            if (ga.kind == .u32) {
                                cb.movR32R32(R_RAX, ga.phys);
                                cb.cvtsi2sdR64(0, R_RAX);
                            } else {
                                cb.cvtsi2sdR32(0, ga.phys);
                            }
                        } else if (plan.getXmm(s16.a)) |xa| {
                            if (xa.kind == .f64) {
                                if (xa.phys != 0) cb.sseSdRR(0x10, 0, xa.phys);
                            } else {
                                cb.cvtss2sdRR(0, xa.phys);
                            }
                        } else {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const is_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            const is_u = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                            const is_f32 = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.sseSdMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                            const cd1 = cb.jmpRel32();
                            cb.patchRel32Here(is_f32);
                            cb.sseSsMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                            cb.cvtss2sdRR(0, 0);
                            const cd_f32 = cb.jmpRel32();
                            cb.patchRel32Here(is_u);
                            cb.loadR32(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                            cb.cvtsi2sdR64(0, R_RAX);
                            const cd2 = cb.jmpRel32();
                            cb.patchRel32Here(is_i);
                            cb.loadR32(sc0, R_VALS, @as(i32, s16.a) * 8);
                            cb.cvtsi2sdR32(0, sc0);
                            cb.patchRel32Here(cd1);
                            cb.patchRel32Here(cd_f32);
                            cb.patchRel32Here(cd2);
                        }
                        emitPinnedLoopStoreF64(cb, plan, s16.dst, 0, true);
                        if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                    },
                    .checked_to_f32 => {
                        if (plan.getGpr(s16.a)) |ga| {
                            if (ga.kind == .u32) {
                                cb.movR32R32(R_RAX, ga.phys);
                                emitCvtsi2ssR64(cb, 0, R_RAX);
                            } else {
                                cb.cvtsi2ssR32(0, ga.phys);
                            }
                        } else if (plan.getXmm(s16.a)) |xa| {
                            if (xa.kind == .f32) {
                                if (xa.phys != 0) cb.sseSsRR(0x10, 0, xa.phys);
                            } else {
                                cb.cvtsd2ssRR(0, xa.phys);
                                cb.movdGprFromXmm(R_RAX, 0);
                                cb.andR32Imm32(R_RAX, 0x7F80_0000);
                                cb.aluR32Imm(7, R_RAX, 0x7F80_0000);
                                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                        } else {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const is_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            const is_u = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                            const is_f64 = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.sseSsMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                            const cd1 = cb.jmpRel32();
                            cb.patchRel32Here(is_f64);
                            cb.sseSdMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                            cb.cvtsd2ssRR(0, 0);
                            cb.movdGprFromXmm(R_RAX, 0);
                            cb.andR32Imm32(R_RAX, 0x7F80_0000);
                            cb.aluR32Imm(7, R_RAX, 0x7F80_0000);
                            try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            const cd2 = cb.jmpRel32();
                            cb.patchRel32Here(is_u);
                            cb.loadR32(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                            emitCvtsi2ssR64(cb, 0, R_RAX);
                            const cd_u = cb.jmpRel32();
                            cb.patchRel32Here(is_i);
                            cb.loadR32(sc0, R_VALS, @as(i32, s16.a) * 8);
                            cb.cvtsi2ssR32(0, sc0);
                            cb.patchRel32Here(cd1);
                            cb.patchRel32Here(cd_u);
                            cb.patchRel32Here(cd2);
                        }
                        emitPinnedLoopStoreF32(cb, plan, s16.dst, 0, true);
                        if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                    },
                    .checked_to_u32 => {
                        if (plan.getGpr(s16.a)) |ga| {
                            cb.movR32R32(R_RAX, ga.phys);
                            if (ga.kind != .u32) {
                                cb.testR32R32(R_RAX, R_RAX);
                                try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                        } else {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            const is_u = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.loadR32(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                            cb.testR32R32(R_RAX, R_RAX);
                            try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            const cu_done = cb.jmpRel32();
                            cb.patchRel32Here(is_u);
                            cb.loadR32(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                            cb.patchRel32Here(cu_done);
                        }
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                        if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32));
                    },
                    .checked_to_i32 => {
                        if (plan.getXmm(s16.a)) |xa| {
                            if (xa.kind == .f32) cb.cvttss2siR32(R_RAX, xa.phys) else cb.cvttsd2siR32(R_RAX, xa.phys);
                            cb.aluR32Imm(7, R_RAX, -2147483648);
                            try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        } else if (plan.getGpr(s16.a)) |ga| {
                            cb.movR32R32(R_RAX, ga.phys);
                            if (ga.kind == .u32) {
                                cb.testR32R32(R_RAX, R_RAX);
                                try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                        } else {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                            const is_f32 = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                            const is_f64 = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            const is_u32 = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.loadR32(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                            const ci_d0 = cb.jmpRel32();
                            cb.patchRel32Here(is_u32);
                            cb.loadR32(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                            cb.testR32R32(R_RAX, R_RAX);
                            try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            const ci_d1 = cb.jmpRel32();
                            cb.patchRel32Here(is_f64);
                            cb.sseSdMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                            cb.cvttsd2siR32(R_RAX, 0);
                            cb.aluR32Imm(7, R_RAX, -2147483648);
                            try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            const ci_d2 = cb.jmpRel32();
                            cb.patchRel32Here(is_f32);
                            cb.sseSsMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                            cb.cvttss2siR32(R_RAX, 0);
                            cb.aluR32Imm(7, R_RAX, -2147483648);
                            try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ci_d0);
                            cb.patchRel32Here(ci_d1);
                            cb.patchRel32Here(ci_d2);
                        }
                        emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                        if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    },
                    else => try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .cold_pure),
                }
            },
            @intFromEnum(Op.byte_op) => {
                const bc_mod = rt_mod.binary_codec;
                const bop: u16 = @truncate(@as(u32, @bitCast(s16.imm32)));
                const is_write = switch (bop) {
                    bc_mod.BYTE_OP_WRITE_U8, bc_mod.BYTE_OP_WRITE_I8,
                    bc_mod.BYTE_OP_WRITE_U16_LE, bc_mod.BYTE_OP_WRITE_U16_BE,
                    bc_mod.BYTE_OP_WRITE_I16_LE, bc_mod.BYTE_OP_WRITE_I16_BE,
                    bc_mod.BYTE_OP_WRITE_I32_LE, bc_mod.BYTE_OP_WRITE_I32_BE,
                    bc_mod.BYTE_OP_WRITE_U32_LE, bc_mod.BYTE_OP_WRITE_U32_BE,
                    bc_mod.BYTE_OP_WRITE_F32_LE, bc_mod.BYTE_OP_WRITE_F32_BE,
                    => true,
                    else => false,
                };
                const width: u32 = switch (bop) {
                    bc_mod.BYTE_OP_READ_U8, bc_mod.BYTE_OP_READ_I8, bc_mod.BYTE_OP_WRITE_U8, bc_mod.BYTE_OP_WRITE_I8 => 1,
                    bc_mod.BYTE_OP_READ_U16_LE, bc_mod.BYTE_OP_READ_U16_BE, bc_mod.BYTE_OP_READ_I16_LE, bc_mod.BYTE_OP_READ_I16_BE,
                    bc_mod.BYTE_OP_WRITE_U16_LE, bc_mod.BYTE_OP_WRITE_U16_BE, bc_mod.BYTE_OP_WRITE_I16_LE, bc_mod.BYTE_OP_WRITE_I16_BE,
                    => 2,
                    bc_mod.BYTE_OP_READ_I32_LE, bc_mod.BYTE_OP_READ_I32_BE, bc_mod.BYTE_OP_READ_U32_LE, bc_mod.BYTE_OP_READ_U32_BE,
                    bc_mod.BYTE_OP_READ_F32_LE, bc_mod.BYTE_OP_READ_F32_BE,
                    bc_mod.BYTE_OP_WRITE_I32_LE, bc_mod.BYTE_OP_WRITE_I32_BE, bc_mod.BYTE_OP_WRITE_U32_LE, bc_mod.BYTE_OP_WRITE_U32_BE,
                    bc_mod.BYTE_OP_WRITE_F32_LE, bc_mod.BYTE_OP_WRITE_F32_BE,
                    => 4,
                    else => 0,
                };
                const is_be = switch (bop) {
                    bc_mod.BYTE_OP_READ_U16_BE, bc_mod.BYTE_OP_READ_I16_BE,
                    bc_mod.BYTE_OP_READ_I32_BE, bc_mod.BYTE_OP_READ_U32_BE, bc_mod.BYTE_OP_READ_F32_BE,
                    bc_mod.BYTE_OP_WRITE_U16_BE, bc_mod.BYTE_OP_WRITE_I16_BE,
                    bc_mod.BYTE_OP_WRITE_I32_BE, bc_mod.BYTE_OP_WRITE_U32_BE, bc_mod.BYTE_OP_WRITE_F32_BE,
                    => true,
                    else => false,
                };
                const is_f32 = (bop == bc_mod.BYTE_OP_READ_F32_LE or bop == bc_mod.BYTE_OP_READ_F32_BE or
                    bop == bc_mod.BYTE_OP_WRITE_F32_LE or bop == bc_mod.BYTE_OP_WRITE_F32_BE);
                const is_signed = (bop == bc_mod.BYTE_OP_READ_I8 or bop == bc_mod.BYTE_OP_READ_I16_LE or
                    bop == bc_mod.BYTE_OP_READ_I16_BE or bop == bc_mod.BYTE_OP_READ_I32_LE or bop == bc_mod.BYTE_OP_READ_I32_BE);
                if (width != 0 and (!is_write or s16.b != 0xFFFF)) {
                    if (plan.findCursorView(s16.a)) |cv| {
                        if (!is_write or cv.is_rw) {
                            if (is_write and !bulk_mode) {
                                if (is_f32) {
                                    if (plan.getXmm(s16.b) == null or plan.getXmm(s16.b).?.kind != .f32) {
                                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f32));
                                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .byte_op_slow);
                                    }
                                } else {
                                    const ok_int = if (plan.getGpr(s16.b)) |gb| (gb.kind == .i32 or gb.kind == .u32) else false;
                                    if (!ok_int) {
                                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                                        const ok_u = cb.jccRel32(CC_E);
                                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .byte_op_slow);
                                        cb.patchRel32Here(ok_u);
                                    }
                                }
                            }
                            emitSelectHoistPtrOnly(cb, plan, cv.view_slot, cur_hoist_slot);
                            cb.loadR64(R_R11, R_FS, OFF_FS_HOIST_PTRS + @as(i32, cv.slot_slot) * 8);
                            cur_hoist_slot.* = @as(i8, 0x40) | @as(i8, @intCast(cv.view_slot));
                            cb.loadR32(sc0, R_R11, OFF_BCS_OFFSET);
                            if (!bulk_mode) {
                                cb.loadR32(R_RAX, R_FS, OFF_FS_HOIST_LENS + @as(i32, cv.view_slot) * 4);
                                cb.movqXmmFromGpr(0, R_RAX);
                                cb.leaR64(R_RAX, sc0, @intCast(width));
                                cb.movqXmmFromGpr(1, R_R11);
                                cb.movqGprFromXmm(R_R11, 0);
                                cb.cmpR64R64(R_RAX, R_R11);
                                try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .byte_op_slow);
                                cb.movqGprFromXmm(R_R11, 1);
                            }
                            if (is_write) {
                                if (is_f32) {
                                    emitPinnedLoopLoadF32(cb, plan, 0, s16.b);
                                    cb.canonF32XmmInPlace(0);
                                    cb.movdGprFromXmm(R_RAX, 0);
                                } else {
                                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, s16.b);
                                }
                                switch (width) {
                                    1 => cb.storeIdxU8Scale(R_R10, sc0, 0, R_RAX),
                                    2 => {
                                        if (is_be) cb.rolR16Imm8(R_RAX, 8);
                                        cb.storeIdxU16Scale(R_R10, sc0, 0, R_RAX);
                                    },
                                    4 => {
                                        if (is_be) cb.bswapR32(R_RAX);
                                        cb.storeIdxR32Scale(R_R10, sc0, 0, R_RAX);
                                    },
                                    else => unreachable,
                                }
                                cb.aluR32Imm(0, sc0, @intCast(width));
                                cb.storeR32(R_R11, OFF_BCS_OFFSET, sc0);
                                return;
                            }
                            switch (width) {
                                1 => {
                                    if (is_signed) cb.loadIdxI8Scale(R_RAX, R_R10, sc0, 0) else cb.loadIdxU8Scale(R_RAX, R_R10, sc0, 0);
                                },
                                2 => {
                                    cb.loadIdxU16Scale(R_RAX, R_R10, sc0, 0);
                                    if (is_be) cb.rolR16Imm8(R_RAX, 8);
                                    if (is_signed) cb.movsxI16R32(R_RAX, R_RAX);
                                },
                                4 => {
                                    cb.loadIdxR32Scale(R_RAX, R_R10, sc0, 0);
                                    if (is_be) cb.bswapR32(R_RAX);
                                    if (is_f32) {
                                        cb.movdXmmFromGpr(0, R_RAX);
                                        cb.ucomissRR(0, 0);
                                        const rf_ok = cb.jccRel32(0x8B);
                                        cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                                        cb.patchRel32Here(rf_ok);
                                    }
                                },
                                else => unreachable,
                            }
                            cb.aluR32Imm(0, sc0, @intCast(width));
                            cb.storeR32(R_R11, OFF_BCS_OFFSET, sc0);
                            if (s16.dst != 0xFFFF) {
                                if (is_f32) {
                                    if (plan.getXmm(s16.dst)) |xd| {
                                        cb.movdXmmFromGpr(xd.phys, R_RAX);
                                        plan.markDirtyXmm(s16.dst, false);
                                    } else {
                                        cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                                    }
                                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                                } else {
                                    emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(if (is_signed) ValTag.i32 else ValTag.u32));
                                }
                            }
                            return;
                        }
                    }
                }
                try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .byte_op_slow);
            },
            @intFromEnum(Op.str_view_byte_at) => {
                if (plan.hoist_kind == .vregs_base) cb.movqXmmFromGpr(3, R_R10) else cur_hoist_slot.* = -1;
                const str_sc: u8 = if (plan.hoist_kind == .none) R_R11 else sc0;
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.string));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.string_obj));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                emitPinnedLoopLoadGpr(cb, plan, str_sc, ins.b);
                cb.cmpR64Mem(str_sc, R_R10, OFF_OBJ_BYTES_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                cb.loadIdxU8z(R_RAX, R_R10, str_sc);
                emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                if (plan.hoist_kind == .vregs_base) cb.movqGprFromXmm(R_R10, 3);
            },
            @intFromEnum(Op.array_push) => {
                if (plan.hoist_kind == .vregs_base) {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                    return;
                }
                cur_hoist_slot.* = -1;
                const push_sc: u8 = if (sc0 == R_R10 or sc0 == R_R11) R_R9 else sc0;
                const save_r9 = (push_sc == R_R9 and sc0 == R_R10);
                if (save_r9) cb.storeR64(R_FS, OFF_FS_STENCIL_SAVE_R9, R_R9);
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array)); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8); cb.testR64R64(R_R10, R_R10); try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing)); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadR64(R_RAX, R_R10, OFF_OBJ_AUX_U64);
                cb.aluR64Imm(7, R_RAX, 12); const pk_pref = cb.jccRel32(CC_E);
                cb.aluR64Imm(7, R_RAX, 6); const pk_i32 = cb.jccRel32(CC_E);
                cb.aluR64Imm(7, R_RAX, 3); const pk_bool = cb.jccRel32(CC_E);
                cb.aluR64Imm(7, R_RAX, 1); const pk_u8 = cb.jccRel32(CC_E);
                cb.aluR64Imm(7, R_RAX, 7); const pk_u32 = cb.jccRel32(CC_E);
                cb.aluR64Imm(7, R_RAX, 8); const pk_f32 = cb.jccRel32(CC_E);
                cb.aluR64Imm(7, R_RAX, 11); const pk_f64 = cb.jccRel32(CC_E);
                try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.patchRel32Here(pk_pref);
                cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadR32(push_sc, R_R10, OFF_OBJ_AUX_U32); cb.cmpR64Mem(push_sc, R_R10, OFF_OBJ_EDGES_LEN); try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null")); const pref_null = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.ref)); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadR64(R_RAX, R_VALS, @as(i32, ins.b) * 8); cb.testR64R64(R_RAX, R_RAX); try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young)); const pref_ok = cb.jccRel32(CC_E);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_IN_REM_SET, 0); try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                const pref_store = cb.jmpRel32(); cb.patchRel32Here(pref_null); cb.xorR32R32(R_RAX, R_RAX); cb.patchRel32Here(pref_ok); cb.patchRel32Here(pref_store);
                cb.loadR64(R_R11, R_R10, OFF_OBJ_EDGES_PTR); cb.storeIdxR64(R_R11, push_sc, R_RAX); const pd_pref = cb.jmpRel32();
                cb.patchRel32Here(pk_f64);
                if (plan.getXmm(ins.b) == null or plan.getXmm(ins.b).?.kind != .f64) { cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f64)); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge); }
                cb.loadR32(push_sc, R_R10, OFF_OBJ_AUX_U32); cb.leaR64(R_R11, push_sc, 1); cb.shlR64Imm8(R_R11, 3); cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR); emitPinnedLoopLoadF64(cb, plan, 0, ins.b); cb.canonF64XmmInPlace(0); cb.sseSdStoreIdx(R_R11, push_sc, 3, 0); const pd_f64 = cb.jmpRel32();
                cb.patchRel32Here(pk_f32);
                if (plan.getXmm(ins.b) == null or plan.getXmm(ins.b).?.kind != .f32) { cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge); }
                cb.loadR32(push_sc, R_R10, OFF_OBJ_AUX_U32); cb.leaR64(R_R11, push_sc, 1); cb.shlR64Imm8(R_R11, 2); cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR); emitPinnedLoopLoadF32(cb, plan, 0, ins.b); cb.canonF32XmmInPlace(0); cb.sseSsStoreIdx(R_R11, push_sc, 2, 0); const pd_f32 = cb.jmpRel32();
                cb.patchRel32Here(pk_u32);
                if (plan.getGpr(ins.b) == null or plan.getGpr(ins.b).?.kind != .u32) { cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.u32)); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge); }
                cb.loadR32(push_sc, R_R10, OFF_OBJ_AUX_U32); cb.leaR64(R_R11, push_sc, 1); cb.shlR64Imm8(R_R11, 2); cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
                if (save_r9) { cb.loadR64(R_RAX, R_VALS, @as(i32, ins.b) * 8); if (plan.getGpr(ins.b)) |gb| { if (gb.phys == R_R9) cb.loadR64(R_RAX, R_FS, OFF_FS_STENCIL_SAVE_R9) else cb.movR32R32(R_RAX, gb.phys); } } else emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.b);
                cb.storeIdxR32(R_R11, push_sc, R_RAX); const pd_u32 = cb.jmpRel32();
                cb.patchRel32Here(pk_u8);
                if (plan.getGpr(ins.b) == null) { cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); const pu8_ok = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge); cb.patchRel32Here(pu8_ok); }
                cb.loadR32(push_sc, R_R10, OFF_OBJ_AUX_U32); cb.leaR64(R_R11, push_sc, 1); cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
                if (save_r9) { cb.loadR64(R_RAX, R_VALS, @as(i32, ins.b) * 8); if (plan.getGpr(ins.b)) |gb| { if (gb.phys == R_R9) cb.loadR64(R_RAX, R_FS, OFF_FS_STENCIL_SAVE_R9) else cb.movR32R32(R_RAX, gb.phys); } } else emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.b);
                cb.storeIdxU8(R_R11, push_sc, R_RAX); const pd_u8 = cb.jmpRel32();
                cb.patchRel32Here(pk_bool);
                if (plan.getGpr(ins.b) == null or plan.getGpr(ins.b).?.kind != .bool_v) { cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.bool)); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge); }
                cb.loadR32(push_sc, R_R10, OFF_OBJ_AUX_U32); cb.leaR64(R_R11, push_sc, 1); cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
                if (save_r9) { cb.loadR64(R_RAX, R_VALS, @as(i32, ins.b) * 8); if (plan.getGpr(ins.b)) |gb| { if (gb.phys == R_R9) cb.loadR64(R_RAX, R_FS, OFF_FS_STENCIL_SAVE_R9) else cb.movR32R32(R_RAX, gb.phys); } } else emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.b);
                cb.testR32R32(R_RAX, R_RAX); cb.setccR8(0x95, R_RAX); cb.andR32Imm32(R_RAX, 1); cb.storeIdxU8(R_R11, push_sc, R_RAX); const pd_bool = cb.jmpRel32();
                cb.patchRel32Here(pk_i32);
                if (plan.getGpr(ins.b) == null or plan.getGpr(ins.b).?.kind != .i32) { cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.i32)); try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge); }
                cb.loadR32(push_sc, R_R10, OFF_OBJ_AUX_U32); cb.leaR64(R_R11, push_sc, 1); cb.shlR64Imm8(R_R11, 2); cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .dispatch_bridge);
                cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
                if (save_r9) { cb.loadR64(R_RAX, R_VALS, @as(i32, ins.b) * 8); if (plan.getGpr(ins.b)) |gb| { if (gb.phys == R_R9) cb.loadR64(R_RAX, R_FS, OFF_FS_STENCIL_SAVE_R9) else cb.movR32R32(R_RAX, gb.phys); } } else emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.b);
                cb.storeIdxR32(R_R11, push_sc, R_RAX);
                cb.patchRel32Here(pd_pref); cb.patchRel32Here(pd_f64); cb.patchRel32Here(pd_f32);
                cb.patchRel32Here(pd_u32); cb.patchRel32Here(pd_u8); cb.patchRel32Here(pd_bool);
                cb.aluR32Imm(0, push_sc, 1); cb.storeR32(R_R10, OFF_OBJ_AUX_U32, push_sc);
                if (save_r9) {
                    if (ins.dst != NO_REG8) {
                        if (plan.getGpr(ins.dst)) |gd| {
                            if (gd.phys == R_R9) cb.storeR64(R_FS, OFF_FS_STENCIL_SAVE_R9, push_sc) else cb.movR32R32(gd.phys, push_sc);
                            plan.markDirtyGpr(ins.dst);
                        } else cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, push_sc);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                    }
                    cb.loadR64(R_R9, R_FS, OFF_FS_STENCIL_SAVE_R9);
                } else if (ins.dst != NO_REG8) {
                    emitPinnedLoopStoreGpr(cb, plan, ins.dst, push_sc);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                }
            },
            @intFromEnum(Op.const_null) => { cb.xorR32R32(R_RAX, R_RAX); cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX); cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"null")); },
            // LOOP BRANCHES & BACKEDGES (0 shuffle, 0 wash on backedge!)
            @intFromEnum(Op.br) => {
                try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, @intCast(ins.imm32), flush_idx);
                prev_ended.* = true;
            },
            @intFromEnum(Op.cond_br) => {
                if (plan.getGpr(ins.a)) |ga| cb.testR32R32(ga.phys, ga.phys) else cb.cmpMem64Imm32(R_VALS, @as(i32, ins.a) * 8, 0);
                try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_NE, @intCast(ins.imm32), flush_idx);
                prev_ended.* = true;
            },
            regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_BR_IF_NE_I32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
            regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_BR_IF_LE_U32_FAST, regtypes.OP_FUEL_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LE_U32_FAST => {
                if (ins.op == regtypes.OP_FUEL_BR_IF_LT_I32_FAST or ins.op == regtypes.OP_FUEL_BR_IF_LE_I32_FAST or
                    ins.op == regtypes.OP_FUEL_BR_IF_EQ_I32_FAST or ins.op == regtypes.OP_FUEL_BR_IF_NE_I32_FAST or
                    ins.op == regtypes.OP_FUEL_BR_IF_LT_U32_FAST or ins.op == regtypes.OP_FUEL_BR_IF_LE_U32_FAST)
                {
                    try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                }
                emitPinnedLoopLoadGpr(cb, plan, sc0, ins.a);
                if (plan.getGpr(ins.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, ins.b) * 8);
                const cc: u8 = switch (ins.op) {
                    regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LT_I32_FAST => CC_L,
                    regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST => CC_LE,
                    regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST => CC_E,
                    regtypes.OP_BR_IF_NE_I32_FAST, regtypes.OP_FUEL_BR_IF_NE_I32_FAST => CC_NE,
                    regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LT_U32_FAST => CC_B,
                    else => CC_BE,
                };
                try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, cc, @intCast(ins.imm32), flush_idx);
                prev_ended.* = true;
            },
            regtypes.OP_BR_IF_LT_F64_SS, regtypes.OP_BR_IF_NLT_F64_SS, regtypes.OP_FUEL_BR_IF_LT_F64_SS, regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
            regtypes.OP_BR_IF_LE_F64_SS, regtypes.OP_BR_IF_NLE_F64_SS, regtypes.OP_FUEL_BR_IF_LE_F64_SS, regtypes.OP_FUEL_BR_IF_NLE_F64_SS => {
                if (ins.op == regtypes.OP_FUEL_BR_IF_LT_F64_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLT_F64_SS or
                    ins.op == regtypes.OP_FUEL_BR_IF_LE_F64_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F64_SS)
                {
                    try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                }
                const is_le = (ins.op == regtypes.OP_BR_IF_LE_F64_SS or ins.op == regtypes.OP_BR_IF_NLE_F64_SS or
                    ins.op == regtypes.OP_FUEL_BR_IF_LE_F64_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F64_SS);
                const is_inv = (ins.op == regtypes.OP_BR_IF_NLT_F64_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLT_F64_SS or
                    ins.op == regtypes.OP_BR_IF_NLE_F64_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F64_SS);
                emitPinnedLoopLoadF64(cb, plan, 0, ins.b);
                if (plan.getXmm(ins.a)) |xa| cb.ucomisdRR(0, xa.phys) else cb.ucomisdMem(0, R_VALS, @as(i32, ins.a) * 8);
                const cc: u8 = if (is_le) (if (is_inv) CC_B else CC_AE) else (if (is_inv) CC_BE else CC_A);
                try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, cc, @intCast(ins.imm32), flush_idx);
                prev_ended.* = true;
            },
            regtypes.OP_BR_IF_LT_F32_SS, regtypes.OP_BR_IF_NLT_F32_SS, regtypes.OP_FUEL_BR_IF_LT_F32_SS, regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
            regtypes.OP_BR_IF_LE_F32_SS, regtypes.OP_BR_IF_NLE_F32_SS, regtypes.OP_FUEL_BR_IF_LE_F32_SS, regtypes.OP_FUEL_BR_IF_NLE_F32_SS => {
                if (ins.op == regtypes.OP_FUEL_BR_IF_LT_F32_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLT_F32_SS or
                    ins.op == regtypes.OP_FUEL_BR_IF_LE_F32_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F32_SS)
                {
                    try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                }
                const is_le = (ins.op == regtypes.OP_BR_IF_LE_F32_SS or ins.op == regtypes.OP_BR_IF_NLE_F32_SS or
                    ins.op == regtypes.OP_FUEL_BR_IF_LE_F32_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F32_SS);
                const is_inv = (ins.op == regtypes.OP_BR_IF_NLT_F32_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLT_F32_SS or
                    ins.op == regtypes.OP_BR_IF_NLE_F32_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F32_SS);
                emitPinnedLoopLoadF32(cb, plan, 0, ins.b);
                if (plan.getXmm(ins.a)) |xa| cb.ucomissRR(0, xa.phys) else cb.ucomissMem(0, R_VALS, @as(i32, ins.a) * 8);
                const cc: u8 = if (is_le) (if (is_inv) CC_B else CC_AE) else (if (is_inv) CC_BE else CC_A);
                try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, cc, @intCast(ins.imm32), flush_idx);
                prev_ended.* = true;
            },
            regtypes.OP_SUPER_FOR_INC1_LT_I32_SS => {
                const idx_r = if (plan.getGpr(ins.dst)) |gd| gd.phys else sc0;
                if (plan.getGpr(ins.dst) == null) cb.loadR32(idx_r, R_VALS, @as(i32, ins.dst) * 8);
                cb.aluR32Imm(0, idx_r, 1);
                if (plan.getGpr(ins.dst)) |_| plan.markDirtyGpr(ins.dst) else cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, idx_r);
                try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                if (plan.getGpr(ins.a)) |ga| cb.cmpR32R32(idx_r, ga.phys) else cb.aluR32Mem(0x3B, idx_r, R_VALS, @as(i32, ins.a) * 8);
                try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_L, @intCast(ins.imm32), flush_idx);
                prev_ended.* = true;
            },
            regtypes.OP_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS => {
                const idx_r = if (plan.getGpr(ins.dst)) |gd| gd.phys else sc0;
                if (plan.getGpr(ins.dst) == null) cb.loadR32(idx_r, R_VALS, @as(i32, ins.dst) * 8);
                if (plan.getGpr(ins.b)) |gb| cb.addR32RR(idx_r, gb.phys) else cb.aluR32Mem(0x03, idx_r, R_VALS, @as(i32, ins.b) * 8);
                if (plan.getGpr(ins.dst)) |_| plan.markDirtyGpr(ins.dst) else cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, idx_r);
                if (ins.op == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS) try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                if (plan.getGpr(ins.a)) |ga| cb.cmpR32R32(idx_r, ga.phys) else cb.aluR32Mem(0x3B, idx_r, R_VALS, @as(i32, ins.a) * 8);
                const is_gt = ((s16.extra >> 31) & 1) != 0;
                const is_eq = ((s16.extra >> 14) & 1) != 0;
                const cc: u8 = if (is_gt) (if (is_eq) CC_GE else CC_G) else (if (is_eq) CC_LE else CC_L);
                const exit_pc: usize = @intCast((s16.extra >> 16) & 0x3FFF);
                const take_off = cb.jccRel32(cc);
                try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, exit_pc, flush_idx);
                cb.patchRel32Here(take_off);
                try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, @intCast(ins.imm32), flush_idx);
                prev_ended.* = true;
            },
            @intFromEnum(Op.super_for_inc_lt_backedge), regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS, regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS => {
                const imm_u: u32 = @bitCast(s16.imm32);
                const is_sreg = ins.op == @intFromEnum(Op.super_for_inc_lt_backedge) and ((imm_u & super_mod.STRIDE_REG_BIT) != 0);
                if (ins.op == @intFromEnum(Op.super_for_inc_lt_backedge)) {
                    const is_u32_chk = !is_sreg and ((s16.extra >> 30) & 1) != 0;
                    if (plan.getGpr(s16.dst) == null) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
                        if (is_u32_chk) {
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            const ok_u = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                            cb.patchRel32Here(ok_u);
                        } else {
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                        }
                    }
                    if (plan.getGpr(s16.a) == null) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                        if (is_u32_chk) {
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            const ok_u2 = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                            cb.patchRel32Here(ok_u2);
                        } else {
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                        }
                    }
                    if (is_sreg and plan.getGpr(s16.b) == null) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.i32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    }
                }
                const is_imm = ins.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS;
                const is_u32 = !is_sreg and ((s16.extra >> 30) & 1) != 0;
                const is_gt = ((s16.extra >> 31) & 1) != 0;
                const is_eq = ((s16.extra >> 14) & 1) != 0;
                const has_fuel = ((s16.extra >> 15) & 1) != 0;
                const idx_r = if (plan.getGpr(s16.dst)) |gd| gd.phys else sc0;
                if (plan.getGpr(s16.dst) == null) cb.loadR32(idx_r, R_VALS, @as(i32, s16.dst) * 8);
                if (is_sreg) {
                    if (plan.getGpr(s16.b)) |gb| cb.addR32RR(idx_r, gb.phys) else cb.aluR32Mem(0x03, idx_r, R_VALS, @as(i32, s16.b) * 8);
                } else {
                    const step_i32: i32 = @as(i16, @bitCast(s16.b));
                    cb.aluR32Imm(0, idx_r, step_i32);
                }
                if (plan.getGpr(s16.dst)) |_| plan.markDirtyGpr(s16.dst) else cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, idx_r);
                if (ins.op == @intFromEnum(Op.super_for_inc_lt_backedge) and plan.getGpr(s16.dst) == null) {
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(if (is_u32) ValTag.u32 else ValTag.i32));
                }
                if (has_fuel) try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                if (is_imm) {
                    const bound_imm: i32 = if (is_u32) @bitCast(@as(u32, s16.a)) else @as(i32, @as(i16, @bitCast(s16.a)));
                    cb.aluR32Imm(7, idx_r, bound_imm);
                } else {
                    if (plan.getGpr(s16.a)) |ga| cb.cmpR32R32(idx_r, ga.phys) else cb.aluR32Mem(0x3B, idx_r, R_VALS, @as(i32, s16.a) * 8);
                }
                const cc: u8 = if (is_u32)
                    (if (is_gt) (if (is_eq) CC_AE else CC_A) else (if (is_eq) CC_BE else CC_B))
                else
                    (if (is_gt) (if (is_eq) CC_GE else CC_G) else (if (is_eq) CC_LE else CC_L));
                const exit_pc: usize = @intCast((s16.extra >> 16) & 0x3FFF);
                const tgt_pc: usize = @intCast(imm_u & 0x3FFF);
                const take_off = cb.jccRel32(cc);
                try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, exit_pc, flush_idx);
                cb.patchRel32Here(take_off);
                try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, tgt_pc, flush_idx);
                prev_ended.* = true;
            },
            @intFromEnum(Op.macro_branch_loop) => {
                const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(s16.imm32));
                const tgt_pc: usize = s16.dst;
                if (sub == .fuel_inc_lt_br_i32) {
                    try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                    const idx_r = if (plan.getGpr(s16.a)) |ga| ga.phys else sc0;
                    if (plan.getGpr(s16.a) == null) cb.loadR32(idx_r, R_VALS, @as(i32, s16.a) * 8);
                    cb.aluR32Imm(0, idx_r, bc.unpackMacroImm29(s16.imm32));
                    if (plan.getGpr(s16.a)) |_| plan.markDirtyGpr(s16.a) else cb.storeR64(R_VALS, @as(i32, s16.a) * 8, idx_r);
                    if (plan.getGpr(s16.b)) |gb| cb.cmpR32R32(idx_r, gb.phys) else cb.aluR32Mem(0x3B, idx_r, R_VALS, @as(i32, s16.b) * 8);
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_L, tgt_pc, flush_idx);
                } else {
                    emitPinnedLoopLoadGpr(cb, plan, sc0, s16.a);
                    if (sub == .br_if_lt_imm_i32) {
                        cb.aluR32Imm(7, sc0, bc.unpackMacroImm29(s16.imm32));
                        try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_L, tgt_pc, flush_idx);
                    } else {
                        if (plan.getGpr(s16.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, s16.b) * 8);
                        const cc: u8 = switch (sub) {
                            .br_if_lt_i32 => CC_L,
                            .br_if_le_i32 => CC_LE,
                            .br_if_ge_i32 => CC_GE,
                            .br_if_gt_i32 => CC_G,
                            .br_if_eq_i32 => CC_E,
                            else => CC_NE,
                        };
                        try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, cc, tgt_pc, flush_idx);
                    }
                }
                prev_ended.* = true;
            },
            @intFromEnum(Op.super_br_if_lt_i32) => {
                emitPinnedLoopLoadGpr(cb, plan, sc0, ins.a);
                if (ins.dst != NO_REG8) cb.xorR32R32(R_RAX, R_RAX);
                if (plan.getGpr(ins.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, ins.b) * 8);
                if (ins.dst != NO_REG8) {
                    cb.setccR8(0x9C, R_RAX);
                    cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                    cb.testR32R32(R_RAX, R_RAX);
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_NE, @intCast(ins.imm32), flush_idx);
                } else {
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_L, @intCast(ins.imm32), flush_idx);
                }
                prev_ended.* = true;
            },
            @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
                const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
                const invert = ((s16.extra >> 8) & 1) != 0;
                if (ins.op == @intFromEnum(Op.super_fuel_br_if_cmp)) try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                var take_cc: u8 = CC_L;
                var set_cc: u8 = 0x9C;
                switch (kind) {
                    .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32 => {
                        emitPinnedLoopLoadGpr(cb, plan, sc0, s16.a);
                        if (s16.dst != 0xFFFF) cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getGpr(s16.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, s16.b) * 8);
                        take_cc = switch (kind) {
                            .lt_i32 => if (invert) CC_GE else CC_L,
                            .le_i32 => if (invert) CC_G else CC_LE,
                            .gt_i32 => if (invert) CC_LE else CC_G,
                            .ge_i32 => if (invert) CC_L else CC_GE,
                            .lt_u32 => if (invert) CC_AE else CC_B,
                            .le_u32 => if (invert) CC_A else CC_BE,
                            .gt_u32 => if (invert) CC_BE else CC_A,
                            else => if (invert) CC_B else CC_AE,
                        };
                        set_cc = switch (kind) {
                            .lt_i32 => 0x9C, .le_i32 => 0x9E, .gt_i32 => 0x9F, .ge_i32 => 0x9D,
                            .lt_u32 => 0x92, .le_u32 => 0x96, .gt_u32 => 0x97, else => 0x93,
                        };
                    },
                    .lt_f64, .le_f64, .gt_f64, .ge_f64 => {
                        const rev = (kind == .lt_f64 or kind == .le_f64);
                        const strict = (kind == .lt_f64 or kind == .gt_f64);
                        emitPinnedLoopLoadF64(cb, plan, 0, if (rev) s16.b else s16.a);
                        const rr = if (rev) s16.a else s16.b;
                        if (s16.dst != 0xFFFF) cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getXmm(rr)) |xr| cb.ucomisdRR(0, xr.phys) else cb.ucomisdMem(0, R_VALS, @as(i32, rr) * 8);
                        set_cc = if (strict) 0x97 else 0x93;
                        take_cc = if (strict) (if (invert) CC_BE else CC_A) else (if (invert) CC_B else CC_AE);
                    },
                    .lt_f32, .le_f32, .gt_f32, .ge_f32 => {
                        const rev = (kind == .lt_f32 or kind == .le_f32);
                        const strict = (kind == .lt_f32 or kind == .gt_f32);
                        emitPinnedLoopLoadF32(cb, plan, 0, if (rev) s16.b else s16.a);
                        const rr = if (rev) s16.a else s16.b;
                        if (s16.dst != 0xFFFF) cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getXmm(rr)) |xr| cb.ucomissRR(0, xr.phys) else cb.ucomissMem(0, R_VALS, @as(i32, rr) * 8);
                        set_cc = if (strict) 0x97 else 0x93;
                        take_cc = if (strict) (if (invert) CC_BE else CC_A) else (if (invert) CC_B else CC_AE);
                    },
                    else => unreachable,
                }
                if (s16.dst != 0xFFFF) {
                    cb.setccR8(set_cc, R_RAX);
                    cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    cb.testR32R32(R_RAX, R_RAX);
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, if (invert) CC_E else CC_NE, @intCast(s16.imm32), flush_idx);
                } else {
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, take_cc, @intCast(s16.imm32), flush_idx);
                }
                prev_ended.* = true;
            },
            else => unreachable,
        }
}

test "Track A: bulk-fuel top_while exactFuel / exactFuel-1, 0-trip, and OOB fallback" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_u32, .dst = 2, .imm32 = 0 }, .{ .op = .const_u32, .dst = 3, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .lt_u32, .dst = 4, .a = 2, .b = 1 }, .{ .op = .bool_not, .dst = 5, .a = 4 },
        .{ .op = .cond_br, .a = 5, .imm32 = 10 }, .{ .op = .scratch_span_set, .a = 0, .b = 2, .dst = 3 },
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 }, .{ .op = .br, .imm32 = 3 }, .{ .op = .ret, .a = 2 },
    };
    var fid: [32]u8 = @splat(0); fid[0] = 201;
    const bytes = try bc.encodeModule(alloc, .{ .module_id = @splat(0x91), .abi_hash = @splat(0x92), .static_schema_hash = @splat(0x93), .functions = &.{.{ .function_id = fid, .param_count = 2, .reg_count = 6, .ops = &ops }} });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x92)));
    defer mod.deinit();
    const sp_h = try rt.arena.allocScratchHandle(values.SCRATCH_ELEM_U8, 16, true);
    const sp_tv = TypedVal{ .tag = .scratch_span, .payload = sp_h };
    // n=5: exactFuel computed from non-stencil run
    const args5 = [_]TypedVal{ sp_tv, TypedVal.fromU32(5) };
    const r_ref = vm_eval.eval_bytecode(rt, &mod, fid, &args5, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = false });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_ref.status);
    const exact = r_ref.fuel_consumed;
    const r_ok = vm_eval.eval_bytecode(rt, &mod, fid, &args5, &rt.capabilities, .{ .semantic_fuel = exact, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_ok.status);
    try std.testing.expectEqual(@as(u32, 5), r_ok.value.asU32());
    try std.testing.expectEqual(exact, r_ok.fuel_consumed);
    const r_trap = vm_eval.eval_bytecode(rt, &mod, fid, &args5, &rt.capabilities, .{ .semantic_fuel = exact - 1, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_trap.status);
    try std.testing.expectEqualStrings("r01-t-fuel", r_trap.code);
    // 0-trip and OOB fallback
    const args0 = [_]TypedVal{ sp_tv, TypedVal.fromU32(0) };
    try std.testing.expectEqual(@as(u32, 0), vm_eval.eval_bytecode(rt, &mod, fid, &args0, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM }).value.asU32());
    const args_oob = [_]TypedVal{ sp_tv, TypedVal.fromU32(20) };
    try std.testing.expectEqual(types.OutcomeStatus.trap, vm_eval.eval_bytecode(rt, &mod, fid, &args_oob, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM }).status);
}

test "Track A: 8-span hoisting pins 7 invariant scratch spans simultaneously" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");
    var ops: [32]bc.RawOpSpec = undefined;
    var n: usize = 0;
    ops[n] = .{ .op = .fuel, .a = 1 }; n += 1;
    ops[n] = .{ .op = .const_u32, .dst = 8, .imm32 = 0 }; n += 1;
    ops[n] = .{ .op = .const_u32, .dst = 9, .imm32 = 1 }; n += 1;
    ops[n] = .{ .op = .const_u32, .dst = 10, .imm32 = 4 }; n += 1;
    ops[n] = .{ .op = .const_f64, .dst = 11, .imm32 = 0 }; n += 1;
    const hdr = n;
    ops[n] = .{ .op = .fuel, .a = 2 }; n += 1;
    for (0..7) |si| {
        ops[n] = .{ .op = .scratch_span_get, .dst = 12, .a = @intCast(si), .b = 8 }; n += 1;
        ops[n] = .{ .op = .add_f64, .dst = 11, .a = 11, .b = 12 }; n += 1;
    }
    ops[n] = .{ .op = .add_i32, .dst = 8, .a = 8, .b = 9 }; n += 1;
    ops[n] = .{ .op = .lt_u32, .dst = 13, .a = 8, .b = 10 }; n += 1;
    ops[n] = .{ .op = .cond_br, .a = 13, .imm32 = @intCast(hdr) }; n += 1;
    ops[n] = .{ .op = .ret, .a = 11 }; n += 1;
    var fid: [32]u8 = @splat(0); fid[0] = 202;
    const bytes = try bc.encodeModule(alloc, .{ .module_id = @splat(0x94), .abi_hash = @splat(0x95), .static_schema_hash = @splat(0x96), .const_pool_f64 = &.{@bitCast(@as(f64, 0.0))}, .functions = &.{.{ .function_id = fid, .param_count = 7, .reg_count = 14, .ops = ops[0..n] }} });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x95)));
    defer mod.deinit();
    var args: [7]TypedVal = undefined;
    for (0..7) |si| {
        const sp_h = try rt.arena.allocScratchHandle(values.SCRATCH_ELEM_F64, 4, true);
        const bytes_s = try rt.arena.scratchHandleRawBytesMut(sp_h);
        for (0..4) |k| std.mem.writeInt(u64, bytes_s[k * 8 ..][0..8], @bitCast(@as(f64, @floatFromInt(si + 1))), .little);
        args[si] = .{ .tag = .scratch_span, .payload = sp_h };
    }
    const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(@as(f64, 112.0), @as(f64, @bitCast(r_un.value.payload)));
    try std.testing.expectEqual(r_un.value.payload, r_st.value.payload);
    try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
}

test "Track A: byte_op LE/BE loop zero-ext handle idx and array_push under hoist_kind=.none" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");
    const bm = rt_mod.binary_codec;
    // Test 1: byte_op write + read loop with gen >= 1 cursor handle (checks mov %eax, %eax zero-ext).
    const ops_b = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .byte_view_new, .dst = 1, .a = 0, .b = 1 },
        .{ .op = .const_u32, .dst = 2, .imm32 = 0 }, .{ .op = .const_u32, .dst = 3, .imm32 = 1 }, .{ .op = .const_u32, .dst = 4, .imm32 = 4 },
        .{ .op = .const_u32, .dst = 5, .imm32 = 0x1234 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .byte_op, .dst = 0xFFFF, .a = 1, .b = 5, .imm32 = bm.BYTE_OP_WRITE_U16_BE },
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 }, .{ .op = .lt_u32, .dst = 6, .a = 2, .b = 4 },
        .{ .op = .cond_br, .a = 6, .imm32 = 6 }, .{ .op = .byte_view_release, .a = 1 },
        .{ .op = .byte_view_new, .dst = 1, .a = 0, .b = 0 }, .{ .op = .const_u32, .dst = 7, .imm32 = 0 },
        .{ .op = .byte_op, .dst = 8, .a = 1, .b = 0xFFFF, .imm32 = bm.BYTE_OP_READ_U16_BE },
        .{ .op = .byte_view_release, .a = 1 }, .{ .op = .ret, .a = 8 },
    };
    var fid_b: [32]u8 = @splat(0); fid_b[0] = 203;
    // Test 2: array_push bool under hoist_kind=.none (tests sc0 != R_R10 fix).
    const ops_p = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 0, .imm32 = 8 }, .{ .op = .array_new, .dst = 1, .a = 0, .imm32 = 3 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, .{ .op = .const_i32, .dst = 3, .imm32 = 1 }, .{ .op = .const_bool, .dst = 4, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .array_push, .dst = 5, .a = 1, .b = 4 },
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 3 }, .{ .op = .lt_i32, .dst = 6, .a = 2, .b = 0 },
        .{ .op = .cond_br, .a = 6, .imm32 = 6 }, .{ .op = .ret, .a = 5 },
    };
    var fid_p: [32]u8 = @splat(0); fid_p[0] = 204;
    const bytes = try bc.encodeModule(alloc, .{ .module_id = @splat(0x97), .abi_hash = @splat(0x98), .static_schema_hash = @splat(0x99), .functions = &.{ .{ .function_id = fid_b, .param_count = 1, .reg_count = 9, .ops = &ops_b }, .{ .function_id = fid_p, .param_count = 0, .reg_count = 7, .ops = &ops_p } } });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x98)));
    defer mod.deinit();
    const sp_h = try rt.arena.allocScratchHandle(values.SCRATCH_ELEM_U8, 16, true);
    const r_b = vm_eval.eval_bytecode(rt, &mod, fid_b, &.{.{ .tag = .scratch_span, .payload = sp_h }}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_b.status);
    try std.testing.expectEqual(@as(u32, 0x1234), r_b.value.asU32());
    const r_p = vm_eval.eval_bytecode(rt, &mod, fid_p, &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = sx.STENCIL_ENABLED_PLATFORM, .gc_stress_interval = 1 });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_p.status);
    try std.testing.expectEqual(@as(u32, 8), r_p.value.asU32());
}

pub fn tryEmitFillNullPushLoop(
    cb: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, f: *const bc.VerifiedFunction,
    loop: NaturalLoop, plan: *LoopPinPlan, is_tgt: []const bool, flush_idx: u32,
) !bool {
    const ops = f.predecoded.inst8_stream; const blks = f.predecoded.fused_blocks;
    if (plan.hoist_kind == .vregs_base or loop.latch_pc + 1 >= ops.len or loop.latch_pc < loop.hdr_pc + 2) return false;
    for (loop.hdr_pc + 1 .. loop.latch_pc + 1) |k| if (is_tgt[k]) return false;
    var pcs: [10]usize = undefined; var n: usize = 0;
    for (loop.hdr_pc .. loop.latch_pc + 1) |k| {
        if (ops[k].op == @intFromEnum(Op.nop)) continue;
        if (n >= pcs.len) return false;
        pcs[n] = k; n += 1;
    }
    var bottom = false; var idx_reg: u8 = 0; var bound_reg: u8 = NO_REG8; var bound_imm: i32 = 0; var bound_is_imm = false;
    var is_le = false; var hfuel: u32 = 0; var null_reg: u8 = 0; var arr_reg: u8 = 0; var push_dst: u8 = 0;
    var const1_reg: u8 = NO_REG8; var cmp_dst: u8 = NO_REG8; var not_dst: u8 = NO_REG8; var body_pc: usize = 0; const exit_pc: usize = loop.latch_pc + 1;
    if (n == 3 and ops[pcs[0]].op == @intFromEnum(Op.const_null) and ops[pcs[1]].op == @intFromEnum(Op.array_push) and ops[pcs[1]].b == ops[pcs[0]].dst) {
        const lt = ops[pcs[2]]; const s16 = f.predecoded.fused_stream[pcs[2]];
        if (lt.op == regtypes.OP_SUPER_FOR_INC1_LT_I32_SS and lt.imm32 == @as(i32, @intCast(loop.hdr_pc))) {
            idx_reg = lt.dst; bound_reg = lt.a; hfuel = 1;
        } else if ((lt.op == regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS or lt.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS) and
            (@as(u32, @bitCast(s16.imm32)) & 0x3FFF) == loop.hdr_pc and ((s16.extra >> 31) & 1) == 0 and
            ((s16.extra >> 30) & 1) == 0 and ((s16.extra >> 16) & 0x3FFF) == exit_pc and @as(i16, @bitCast(s16.b)) == 1 and
            s16.dst < 256 and (lt.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS or s16.a < 256))
        {
            idx_reg = @intCast(s16.dst); is_le = ((s16.extra >> 14) & 1) != 0; hfuel = if (((s16.extra >> 15) & 1) != 0) 1 else 0;
            if (lt.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS) { bound_is_imm = true; bound_imm = @as(i16, @bitCast(s16.a)); }
            else bound_reg = @intCast(s16.a);
        } else return false;
        bottom = true; null_reg = ops[pcs[0]].dst; arr_reg = ops[pcs[1]].a; push_dst = ops[pcs[1]].dst; body_pc = pcs[0];
    } else {
        if (n < 5 or n > 8) return false;
        var p: usize = 0;
        if (ops[pcs[p]].op == @intFromEnum(Op.fuel)) { hfuel = 1; p += 1; }
        if (p + 4 > n) return false;
        const c_ins = ops[pcs[p]];
        if (c_ins.op == regtypes.OP_FUEL_BR_IF_LE_I32_FAST or c_ins.op == regtypes.OP_BR_IF_LE_I32_FAST or
            c_ins.op == regtypes.OP_FUEL_BR_IF_LT_I32_FAST or c_ins.op == regtypes.OP_BR_IF_LT_I32_FAST)
        {
            if (c_ins.imm32 != @as(i32, @intCast(exit_pc))) return false;
            if (c_ins.op == regtypes.OP_FUEL_BR_IF_LE_I32_FAST or c_ins.op == regtypes.OP_FUEL_BR_IF_LT_I32_FAST) hfuel += 1;
            bound_reg = c_ins.a; idx_reg = c_ins.b;
            is_le = (c_ins.op == regtypes.OP_FUEL_BR_IF_LT_I32_FAST or c_ins.op == regtypes.OP_BR_IF_LT_I32_FAST);
            p += 1;
        } else if (p + 2 < n and (c_ins.op == regtypes.OP_LT_I32_SS or c_ins.op == @intFromEnum(Op.lt_i32) or c_ins.op == regtypes.OP_LE_I32_SS or c_ins.op == @intFromEnum(Op.le_i32)) and
            (ops[pcs[p + 1]].op == regtypes.OP_BOOL_NOT_SS or ops[pcs[p + 1]].op == @intFromEnum(Op.bool_not)) and
            ops[pcs[p + 1]].a == c_ins.dst and ops[pcs[p + 2]].op == @intFromEnum(Op.cond_br) and
            ops[pcs[p + 2]].a == ops[pcs[p + 1]].dst and ops[pcs[p + 2]].imm32 == @as(i32, @intCast(exit_pc)))
        {
            idx_reg = c_ins.a; bound_reg = c_ins.b; cmp_dst = c_ins.dst; not_dst = ops[pcs[p + 1]].dst;
            is_le = (c_ins.op == regtypes.OP_LE_I32_SS or c_ins.op == @intFromEnum(Op.le_i32));
            p += 3;
        } else return false;
        if (p + 3 > n) return false;
        body_pc = pcs[p];
        if (ops[pcs[p]].op != @intFromEnum(Op.const_null)) return false;
        null_reg = ops[pcs[p]].dst; p += 1;
        const p_ins = ops[pcs[p]];
        if (p_ins.op != @intFromEnum(Op.array_push) or p_ins.b != null_reg) return false;
        arr_reg = p_ins.a; push_dst = p_ins.dst; p += 1;
        const inc_op = ops[pcs[p]];
        if (inc_op.op == regtypes.OP_ADD_I32_IMM_SS and inc_op.a == idx_reg and inc_op.dst == idx_reg and inc_op.imm32 == 1) { p += 1; }
        else if (p + 1 < n and (inc_op.op == regtypes.OP_CONST_I32_SS or inc_op.op == @intFromEnum(Op.const_i32)) and inc_op.imm32 == 1 and
            (ops[pcs[p + 1]].op == regtypes.OP_ADD_I32_SS or ops[pcs[p + 1]].op == @intFromEnum(Op.add_i32)) and
            ops[pcs[p + 1]].dst == idx_reg and ops[pcs[p + 1]].a == idx_reg and ops[pcs[p + 1]].b == inc_op.dst)
        { const1_reg = inc_op.dst; p += 2; } else return false;
        if (p + 1 != n or ops[pcs[p]].op != @intFromEnum(Op.br) or ops[pcs[p]].imm32 != @as(i32, @intCast(loop.hdr_pc))) return false;
    }
    if (plan.getGpr(null_reg) != null or arr_reg == idx_reg or null_reg == arr_reg or null_reg == idx_reg or
        (!bound_is_imm and (arr_reg == bound_reg or idx_reg == bound_reg or null_reg == bound_reg)) or
        (push_dst != NO_REG8 and (push_dst == arr_reg or push_dst == idx_reg or (!bound_is_imm and push_dst == bound_reg) or push_dst == null_reg)) or
        (cmp_dst != NO_REG8 and (cmp_dst == arr_reg or cmp_dst == idx_reg or (!bound_is_imm and cmp_dst == bound_reg) or cmp_dst == null_reg or (push_dst != NO_REG8 and cmp_dst == push_dst))) or
        (not_dst != NO_REG8 and (not_dst == arr_reg or not_dst == idx_reg or (!bound_is_imm and not_dst == bound_reg) or not_dst == null_reg or (push_dst != NO_REG8 and not_dst == push_dst))) or
        (const1_reg != NO_REG8 and (const1_reg == arr_reg or const1_reg == idx_reg or (!bound_is_imm and const1_reg == bound_reg) or const1_reg == null_reg or (push_dst != NO_REG8 and const1_reg == push_dst) or const1_reg == cmp_dst or const1_reg == not_dst))) return false;
    const hdr_phys: u32 = if (bottom) 0 else blks[loop.hdr_pc].phys_cost;
    const body_phys: u32 = if (bottom) blks[loop.hdr_pc].phys_cost else if (body_pc > loop.hdr_pc and body_pc < blks.len) blks[body_pc].phys_cost else 0;
    const iter_phys: u32 = hdr_phys + body_phys; const exit_cost: u32 = blks[exit_pc].phys_cost;
    var bails: [16]u32 = undefined; var bn: usize = 0;
    cb.cmpMem8Imm8(R_TAGS, @intCast(arr_reg), @intFromEnum(ValTag.array)); bails[bn] = cb.jccRel32(CC_NE); bn += 1;
    cb.loadR64(R_R10, R_VALS, @as(i32, arr_reg) * 8); cb.testR64R64(R_R10, R_R10); bails[bn] = cb.jccRel32(CC_E); bn += 1;
    cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000); bails[bn] = cb.jccRel32(CC_NE); bn += 1;
    cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing)); bails[bn] = cb.jccRel32(CC_NE); bn += 1;
    cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0); bails[bn] = cb.jccRel32(CC_NE); bn += 1;
    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 12); bails[bn] = cb.jccRel32(CC_NE); bn += 1;
    cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0); bails[bn] = cb.jccRel32(CC_NE); bn += 1;
    if (plan.getGpr(idx_reg) == null) { cb.cmpMem8Imm8(R_TAGS, @intCast(idx_reg), @intFromEnum(ValTag.i32)); bails[bn] = cb.jccRel32(CC_NE); bn += 1; }
    if (!bound_is_imm and plan.getGpr(bound_reg) == null) { cb.cmpMem8Imm8(R_TAGS, @intCast(bound_reg), @intFromEnum(ValTag.i32)); bails[bn] = cb.jccRel32(CC_NE); bn += 1; }
    if (plan.getGpr(idx_reg)) |gi| { cb.rexOpt(1, R_RAX, 0, gi.phys, true); cb.b(0x63); cb.b(0xC0 | ((R_RAX & 7) << 3) | (gi.phys & 7)); } else { cb.rexOpt(1, R_RAX, 0, R_VALS, true); cb.b(0x63); cb.modrmDisp(R_RAX, R_VALS, @as(i32, idx_reg) * 8); }
    if (bound_is_imm) {
        if (bound_imm >= 0) cb.movImm32z(R_R11, @intCast(bound_imm)) else cb.movImm64(R_R11, @bitCast(@as(i64, bound_imm)));
    } else if (plan.getGpr(bound_reg)) |gb| { cb.rexOpt(1, R_R11, 0, gb.phys, true); cb.b(0x63); cb.b(0xC0 | ((R_R11 & 7) << 3) | (gb.phys & 7)); } else { cb.rexOpt(1, R_R11, 0, R_VALS, true); cb.b(0x63); cb.modrmDisp(R_R11, R_VALS, @as(i32, bound_reg) * 8); }
    if (is_le and !bound_is_imm) { cb.aluR32Imm(7, R_R11, 0x7FFF_FFFF); bails[bn] = cb.jccRel32(CC_E); bn += 1; }
    cb.b(0x49); cb.b(0x29); cb.b(0xC3); // sub %rax, %r11 -> count
    if (is_le) cb.aluR64Imm(0, R_R11, 1);
    cb.testR64R64(R_R11, R_R11); bails[bn] = cb.jccRel32(CC_LE); bn += 1;
    cb.aluR64Imm(7, R_R11, 65536); bails[bn] = cb.jccRel32(CC_A); bn += 1;
    cb.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32); cb.movqXmmFromGpr(0, R_RAX);
    cb.addR64R64(R_RAX, R_R11); cb.cmpR64Mem(R_RAX, R_R10, OFF_OBJ_EDGES_LEN); bails[bn] = cb.jccRel32(CC_A); bn += 1;
    cb.movqXmmFromGpr(1, R_RAX);
    if (hfuel > 0) {
        cb.cmpMem8Imm8(R_FS, sx.OFF_FS_FUEL_ENABLED, 0); const sf = cb.jccRel32(CC_E);
        if (bottom) cb.movR64R64(R_RAX, R_R11) else cb.leaR64(R_RAX, R_R11, 1);
        if (hfuel > 1) cb.imulR64Imm(R_RAX, R_RAX, @intCast(hfuel));
        cb.cmpR64R64(sx.R_FUEL, R_RAX); bails[bn] = cb.jccRel32(CC_B); bn += 1; cb.patchRel32Here(sf);
    }
    cb.movR64R64(R_RAX, R_R11); if (iter_phys != 1) cb.imulR64Imm(R_RAX, R_RAX, @intCast(iter_phys));
    if (hdr_phys != 0) cb.aluR64Imm(0, R_RAX, @intCast(hdr_phys));
    cb.movqXmmFromGpr(3, R_RAX); cb.addR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(exit_cost));
    cb.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT); bails[bn] = cb.jccRel32(CC_A); bn += 1;
    if (hfuel > 0) {
        cb.cmpMem8Imm8(R_FS, sx.OFF_FS_FUEL_ENABLED, 0); const sf2 = cb.jccRel32(CC_E);
        if (bottom) cb.movR64R64(R_RAX, R_R11) else cb.leaR64(R_RAX, R_R11, 1);
        if (hfuel > 1) cb.imulR64Imm(R_RAX, R_RAX, @intCast(hfuel));
        cb.b(0x49); cb.b(0x29); cb.b(0xC7); cb.patchRel32Here(sf2); // sub %rax, %r15
    }
    cb.movqGprFromXmm(R_RAX, 3); cb.addR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
    cb.movqXmmFromGpr(2, sx.R_RCX_TMP); cb.xorR32R32(sx.R_RCX_TMP, sx.R_RCX_TMP);
    cb.movqGprFromXmm(R_R11, 0); cb.movqGprFromXmm(R_RAX, 1); cb.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
    const zlp = cb.pos; cb.storeIdxR64(R_R10, R_R11, sx.R_RCX_TMP); cb.aluR64Imm(0, R_R11, 1); cb.cmpR64R64(R_R11, R_RAX);
    const zjb = cb.jccRel32(CC_B);
    if (!cb.overflow and zjb + 4 <= cb.buf.len) std.mem.writeInt(i32, cb.buf[zjb..][0..4], @intCast(@as(i64, @intCast(zlp)) - (@as(i64, zjb) + 4)), .little);
    cb.movqGprFromXmm(sx.R_RCX_TMP, 2); cb.loadR64(R_R10, R_VALS, @as(i32, arr_reg) * 8); cb.storeR32(R_R10, OFF_OBJ_AUX_U32, R_RAX);
    if (bound_is_imm) cb.movImm32z(R_R11, @bitCast(bound_imm +% @as(i32, if (is_le) 1 else 0)))
    else if (plan.getGpr(bound_reg)) |gb| cb.movR32R32(R_R11, gb.phys) else cb.loadR32(R_R11, R_VALS, @as(i32, bound_reg) * 8);
    if (is_le and !bound_is_imm) cb.aluR32Imm(0, R_R11, 1);
    emitPinnedLoopStoreGpr(cb, plan, idx_reg, R_R11); cb.storeR64(R_VALS, @as(i32, idx_reg) * 8, R_R11); cb.storeImm8(R_TAGS, @intCast(idx_reg), @intFromEnum(ValTag.i32));
    if (push_dst != NO_REG8) { emitPinnedLoopStoreGpr(cb, plan, push_dst, R_RAX); cb.storeR64(R_VALS, @as(i32, push_dst) * 8, R_RAX); cb.storeImm8(R_TAGS, @intCast(push_dst), @intFromEnum(ValTag.u32)); }
    cb.xorR32R32(R_RAX, R_RAX); cb.storeR64(R_VALS, @as(i32, null_reg) * 8, R_RAX); cb.storeImm8(R_TAGS, @intCast(null_reg), @intFromEnum(ValTag.@"null"));
    if (const1_reg != NO_REG8) { cb.movImm32z(R_RAX, 1); emitPinnedLoopStoreGpr(cb, plan, const1_reg, R_RAX); cb.storeR64(R_VALS, @as(i32, const1_reg) * 8, R_RAX); cb.storeImm8(R_TAGS, @intCast(const1_reg), @intFromEnum(ValTag.i32)); }
    if (cmp_dst != NO_REG8) { cb.xorR32R32(R_RAX, R_RAX); emitPinnedLoopStoreGpr(cb, plan, cmp_dst, R_RAX); cb.storeR64(R_VALS, @as(i32, cmp_dst) * 8, R_RAX); cb.storeImm8(R_TAGS, @intCast(cmp_dst), @intFromEnum(ValTag.bool)); }
    if (not_dst != NO_REG8) { cb.movImm32z(R_RAX, 1); emitPinnedLoopStoreGpr(cb, plan, not_dst, R_RAX); cb.storeR64(R_VALS, @as(i32, not_dst) * 8, R_RAX); cb.storeImm8(R_TAGS, @intCast(not_dst), @intFromEnum(ValTag.bool)); }
    const ex_po = cb.jmpRel32();
    try cb.cold_fixups.append(alloc, .{ .patch_off = ex_po, .bc_pc = @intCast(loop.latch_pc), .blk_start = @intCast(loop.hdr_pc), .blk_cost = 0, .slot = .deopt_tgt, .deopt_tgt_pc = exit_cost, .flush_plan_idx = flush_idx, .jump_to_bc_fn = fn_idx, .jump_to_bc_pc = @intCast(exit_pc), .in_ras = cb.in_ras, .ras_fn_idx = cb.ras_fn_idx });
    for (bails[0..bn]) |bp| cb.patchRel32Here(bp);
    return true;
}
