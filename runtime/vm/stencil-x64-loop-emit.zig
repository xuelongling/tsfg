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
const BlockCache = sx.BlockCache;
const IslandSlot = sx.IslandSlot;
const HotHookCheckInfo = sx.HotHookCheckInfo;
const PinKind = sx.PinKind;
const PinnedGpr = sx.PinnedGpr;
const PinnedXmm = sx.PinnedXmm;
const FlushPlan = sx.FlushPlan;
const ColdTrailerKey = sx.ColdTrailerKey;
const ColdExitFixup = sx.ColdExitFixup;
const BcJumpFixup = sx.BcJumpFixup;
const SelfAddrFixup = sx.SelfAddrFixup;
const next_pc_u16 = sx.next_pc_u16;
const probeHotHookLayout = sx.probeHotHookLayout;
const probeHostHookLayout = sx.probeHostHookLayout;
const ISLAND_BYTES = sx.ISLAND_BYTES;
const SLAB_DEFAULT_BYTES = sx.SLAB_DEFAULT_BYTES;
const LOOP_GPR_POOL = sx.LOOP_GPR_POOL;
const LOOP_XMM_POOL = sx.LOOP_XMM_POOL;
const R_RAX = sx.R_RAX;
const R_CL_SCRATCH = sx.R_CL_SCRATCH;
const R_RCX_TMP = sx.R_RCX_TMP;
const R_RDX = sx.R_RDX;
const R_RBX = sx.R_RBX;
const R_RSI = sx.R_RSI;
const R_FS = sx.R_FS;
const R_R8 = sx.R_R8;
const R_R9 = sx.R_R9;
const R_R10 = sx.R_R10;
const R_R11 = sx.R_R11;
const R_IP = sx.R_IP;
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
const OFF_FS_PHYS_OPS = sx.OFF_FS_PHYS_OPS;
const OFF_FS_PHYS_LIMIT = sx.OFF_FS_PHYS_LIMIT;
const OFF_FS_VM = sx.OFF_FS_VM;
const OFF_FS_ENTRY_CF_SP = sx.OFF_FS_ENTRY_CF_SP;
const OFF_FS_DEPTH_LIMIT = sx.OFF_FS_DEPTH_LIMIT;
const OFF_FS_CUR_MOD = sx.OFF_FS_CUR_MOD;
const OFF_FS_CUR_FUNC = sx.OFF_FS_CUR_FUNC;
const OFF_FS_CUR_FN_IDX = sx.OFF_FS_CUR_FN_IDX;
const OFF_FS_OPS_BASE = sx.OFF_FS_OPS_BASE;
const OFF_FS_SIDE16_BASE = sx.OFF_FS_SIDE16_BASE;
const OFF_FS_ARRAY_ICS = sx.OFF_FS_ARRAY_ICS;
const OFF_FS_BLOCKS = sx.OFF_FS_BLOCKS;
const OFF_FS_CUR_BASE_SP = sx.OFF_FS_CUR_BASE_SP;
const OFF_FS_CUR_FRAME_IDX = sx.OFF_FS_CUR_FRAME_IDX;
const OFF_FS_CUR_REG_COUNT = sx.OFF_FS_CUR_REG_COUNT;
const OFF_FS_SCALARS = sx.OFF_FS_SCALARS;
const OFF_FS_TAGS = sx.OFF_FS_TAGS;
const OFF_FS_VREGS = sx.OFF_FS_VREGS;
const OFF_FS_VREGS_EVER_ACTIVE = sx.OFF_FS_VREGS_EVER_ACTIVE;
const OFF_FS_CUR_VREG_BASE = sx.OFF_FS_CUR_VREG_BASE;
const OFF_FS_CUR_VREG_STRIDE = sx.OFF_FS_CUR_VREG_STRIDE;
const OFF_FS_CUR_MASK = sx.OFF_FS_CUR_MASK;
const OFF_FS_CUR_PURE = sx.OFF_FS_CUR_PURE;
const OFF_FS_BLK_START = sx.OFF_FS_BLK_START;
const OFF_FS_BLK_COST = sx.OFF_FS_BLK_COST;
const OFF_FS_FUEL_ENABLED = sx.OFF_FS_FUEL_ENABLED;
const OFF_FS_SC_EPOCH = sx.OFF_FS_SC_EPOCH;
const OFF_FS_NURSERY_CUR = sx.OFF_FS_NURSERY_CUR;
const OFF_FS_EFF_NURSERY_LIMIT = sx.OFF_FS_EFF_NURSERY_LIMIT;
const OFF_FS_YOUNG_PTR = sx.OFF_FS_YOUNG_PTR;
const OFF_FS_YOUNG_LEN = sx.OFF_FS_YOUNG_LEN;
const OFF_FS_FAST_ALLOC_COUNT = sx.OFF_FS_FAST_ALLOC_COUNT;
const OFF_FS_MAJOR_MARKING = sx.OFF_FS_MAJOR_MARKING;
const OFF_FS_DEOPT_TGT_PC = sx.OFF_FS_DEOPT_TGT_PC;
const OFF_FS_CALLEE_MOD = sx.OFF_FS_CALLEE_MOD;
const OFF_FS_CALLEE_IDX = sx.OFF_FS_CALLEE_IDX;
const OFF_FS_HOT_SLOT = sx.OFF_FS_HOT_SLOT;
const OFF_FS_ARG_BASE = sx.OFF_FS_ARG_BASE;
const OFF_FS_ARGC = sx.OFF_FS_ARGC;
const OFF_FS_DST = sx.OFF_FS_DST;
const OFF_FS_OVERLAP = sx.OFF_FS_OVERLAP;
const OFF_FS_PREPEND_ENV = sx.OFF_FS_PREPEND_ENV;
const OFF_FS_ENV_OBJ = sx.OFF_FS_ENV_OBJ;
const OFF_FS_RET_RAW = sx.OFF_FS_RET_RAW;
const OFF_FS_RET_TAG = sx.OFF_FS_RET_TAG;
const OFF_FS_STENCIL_RET = sx.OFF_FS_STENCIL_RET;
const OFF_FS_STENCIL_SAVE_R9 = sx.OFF_FS_STENCIL_SAVE_R9;
const OFF_FS_STENCIL_HOIST1_PTR = sx.OFF_FS_STENCIL_HOIST1_PTR;
const OFF_FS_STENCIL_HOIST1_LEN = sx.OFF_FS_STENCIL_HOIST1_LEN;
const OFF_FS_STENCIL_HOIST2_PTR = sx.OFF_FS_STENCIL_HOIST2_PTR;
const OFF_FS_STENCIL_HOIST2_LEN = sx.OFF_FS_STENCIL_HOIST2_LEN;
const OFF_VM_DEPTH = sx.OFF_VM_DEPTH;
const OFF_VM_RT = sx.OFF_VM_RT;
const OFF_VM_HOT_HOOK = sx.OFF_VM_HOT_HOOK;
const OFF_VM_HOST_HOOK = sx.OFF_VM_HOST_HOOK;
const OFF_VM_CODE_EPOCH = sx.OFF_VM_CODE_EPOCH;
const OFF_VM_HOT_PATCHES = sx.OFF_VM_HOT_PATCHES;
const OFF_VM_SCRATCH_CACHE = sx.OFF_VM_SCRATCH_CACHE;
const OFF_RT_GC_NEXT_ID = sx.OFF_RT_GC_NEXT_ID;
const OFF_RT_BC_SLOTS_PTR = sx.OFF_RT_BC_SLOTS_PTR;
const OFF_RT_BC_SLOTS_LEN = sx.OFF_RT_BC_SLOTS_LEN;
const OFF_BCS_GEN = sx.OFF_BCS_GEN;
const OFF_BCS_BACKING = sx.OFF_BCS_BACKING;
const OFF_BCS_IS_WRITER = sx.OFF_BCS_IS_WRITER;
const OFF_BCS_OFFSET = sx.OFF_BCS_OFFSET;
const OFF_BCS_SCRATCH_HANDLE = sx.OFF_BCS_SCRATCH_HANDLE;
const OFF_VM_REG_SCALARS_PTR = sx.OFF_VM_REG_SCALARS_PTR;
const OFF_VM_REG_SCALARS_LEN = sx.OFF_VM_REG_SCALARS_LEN;
const OFF_VM_REG_TAGS_PTR = sx.OFF_VM_REG_TAGS_PTR;
const OFF_VM_REG_SP = sx.OFF_VM_REG_SP;
const OFF_VM_REG_FRAMES_PTR = sx.OFF_VM_REG_FRAMES_PTR;
const OFF_VM_REG_FRAMES_LEN = sx.OFF_VM_REG_FRAMES_LEN;
const OFF_VM_REG_FRAMES_CAP = sx.OFF_VM_REG_FRAMES_CAP;
const OFF_AF_BASE = sx.OFF_AF_BASE;
const OFF_AF_MASK = sx.OFF_AF_MASK;
const OFF_AF_OVERFLOW = sx.OFF_AF_OVERFLOW;
const OFF_AF_REG_COUNT = sx.OFF_AF_REG_COUNT;
const OFF_AF_INLINE_MASK_IDX = sx.OFF_AF_INLINE_MASK_IDX;
const OFF_AF_PURE = sx.OFF_AF_PURE;
const OFF_AF_IS_OVERFLOW = sx.OFF_AF_IS_OVERFLOW;
const OFF_AF_VREG_BASE = sx.OFF_AF_VREG_BASE;
const OFF_AF_VREG_STRIDE = sx.OFF_AF_VREG_STRIDE;
const OFF_VM_CF_FRAMES = sx.OFF_VM_CF_FRAMES;
const OFF_VM_CF_FRAMES_LEN = sx.OFF_VM_CF_FRAMES_LEN;
const OFF_VM_CF_VT_ICS = sx.OFF_VM_CF_VT_ICS;
const OFF_VM_CF_VT_ICS_LEN = sx.OFF_VM_CF_VT_ICS_LEN;
const OFF_VM_CF_SP = sx.OFF_VM_CF_SP;
const OFF_VT_EXP_TID = sx.OFF_VT_EXP_TID;
const OFF_VT_EPOCH = sx.OFF_VT_EPOCH;
const OFF_VT_FN_IDX = sx.OFF_VT_FN_IDX;
const OFF_VT_ALT_COUNT = sx.OFF_VT_ALT_COUNT;
const OFF_VT_ALT_TIDS = sx.OFF_VT_ALT_TIDS;
const OFF_VT_ALT_FN_IDXS = sx.OFF_VT_ALT_FN_IDXS;
const OFF_VM_BORROWS_LEN = sx.OFF_VM_BORROWS_LEN;
const OFF_VM_BVS_LEN = sx.OFF_VM_BVS_LEN;
const OFF_SCE_HANDLE = sx.OFF_SCE_HANDLE;
const OFF_SCE_EPOCH = sx.OFF_SCE_EPOCH;
const OFF_SCE_VIEW_PTR = sx.OFF_SCE_VIEW_PTR;
const OFF_SCE_VIEW_LEN = sx.OFF_SCE_VIEW_LEN;
const OFF_SCE_VIEW_KIND = sx.OFF_SCE_VIEW_KIND;
const OFF_SCE_VIEW_MUT = sx.OFF_SCE_VIEW_MUT;
const OFF_CF_CALLER_MOD = sx.OFF_CF_CALLER_MOD;
const OFF_CF_CALLER_FUNC = sx.OFF_CF_CALLER_FUNC;
const OFF_CF_CALLER_FN_IDX = sx.OFF_CF_CALLER_FN_IDX;
const OFF_CF_RETURN_IP = sx.OFF_CF_RETURN_IP;
const OFF_CF_CALL_PC = sx.OFF_CF_CALL_PC;
const OFF_CF_DST_REG = sx.OFF_CF_DST_REG;
const OFF_CF_CALLER_BASE_SP = sx.OFF_CF_CALLER_BASE_SP;
const OFF_CF_CALLER_SCALARS = sx.OFF_CF_CALLER_SCALARS;
const OFF_CF_CALLER_TAGS = sx.OFF_CF_CALLER_TAGS;
const OFF_CF_CALLER_REG_CNT = sx.OFF_CF_CALLER_REG_CNT;
const OFF_CF_CALLER_FRAME_IDX = sx.OFF_CF_CALLER_FRAME_IDX;
const OFF_CF_CALLER_PURE = sx.OFF_CF_CALLER_PURE;
const OFF_CF_SP_RESTORE = sx.OFF_CF_SP_RESTORE;
const OFF_CF_BORROW_MARK = sx.OFF_CF_BORROW_MARK;
const OFF_CF_BV_MARK = sx.OFF_CF_BV_MARK;
const OFF_CF_HOT_SLOT = sx.OFF_CF_HOT_SLOT;
const OFF_CF_WAS_OVERLAPPED = sx.OFF_CF_WAS_OVERLAPPED;
const OFF_CF_PUSHED_AF = sx.OFF_CF_PUSHED_AF;
const OFF_CF_STENCIL_RET = sx.OFF_CF_STENCIL_RET;
const OFF_CF_STENCIL_EPOCH = sx.OFF_CF_STENCIL_EPOCH;
const OFF_OBJ_ID = sx.OFF_OBJ_ID;
const OFF_OBJ_TYPE_ID = sx.OFF_OBJ_TYPE_ID;
const OFF_OBJ_KIND = sx.OFF_OBJ_KIND;
const OFF_OBJ_GEN = sx.OFF_OBJ_GEN;
const OFF_OBJ_AGE = sx.OFF_OBJ_AGE;
const OFF_OBJ_COLOR = sx.OFF_OBJ_COLOR;
const OFF_OBJ_IN_REM_SET = sx.OFF_OBJ_IN_REM_SET;
const OFF_OBJ_ALLOC_MODE = sx.OFF_OBJ_ALLOC_MODE;
const OFF_OBJ_DETACHED = sx.OFF_OBJ_DETACHED;
const OFF_OBJ_IN_HB_LIST = sx.OFF_OBJ_IN_HB_LIST;
const OFF_OBJ_AUX_U32 = sx.OFF_OBJ_AUX_U32;
const OFF_OBJ_AUX_U32_2 = sx.OFF_OBJ_AUX_U32_2;
const OFF_OBJ_AUX_U64 = sx.OFF_OBJ_AUX_U64;
const OFF_OBJ_BYTES_PTR = sx.OFF_OBJ_BYTES_PTR;
const OFF_OBJ_BYTES_LEN = sx.OFF_OBJ_BYTES_LEN;
const OFF_OBJ_SCALARS_PTR = sx.OFF_OBJ_SCALARS_PTR;
const OFF_OBJ_SCALARS_LEN = sx.OFF_OBJ_SCALARS_LEN;
const OFF_OBJ_EDGES_PTR = sx.OFF_OBJ_EDGES_PTR;
const OFF_OBJ_EDGES_LEN = sx.OFF_OBJ_EDGES_LEN;
const OFF_OBJ_APPROX_BYTES = sx.OFF_OBJ_APPROX_BYTES;
const OFF_OBJ_BLOCK_BYTES = sx.OFF_OBJ_BLOCK_BYTES;
const OFF_OBJ_FWD_PTR = sx.OFF_OBJ_FWD_PTR;
const OFF_FN_REG_COUNT = sx.OFF_FN_REG_COUNT;
const OFF_FN_PARAM_COUNT = sx.OFF_FN_PARAM_COUNT;
const OFF_FN_PRE = sx.OFF_FN_PRE;
const OFF_FN_INST8_PTR = sx.OFF_FN_INST8_PTR;
const OFF_FN_FUSED_PTR = sx.OFF_FN_FUSED_PTR;
const OFF_FN_AIC_PTR = sx.OFF_FN_AIC_PTR;
const OFF_FN_BLK_PTR = sx.OFF_FN_BLK_PTR;
const OFF_FN_MAY_HOLD_REF = sx.OFF_FN_MAY_HOLD_REF;
const OFF_FN_CALL_READY_MASK = sx.OFF_FN_CALL_READY_MASK;
const OFF_FN_ENTRY_TAGS_PTR = sx.OFF_FN_ENTRY_TAGS_PTR;
const OFF_FN_PURE_FRAME = sx.OFF_FN_PURE_FRAME;
const OFF_FN_CAN_ELIDE_AF = sx.OFF_FN_CAN_ELIDE_AF;
const OFF_FN_VREG_STRIDE = sx.OFF_FN_VREG_STRIDE;
const OFF_FN_HAS_UNINIT_NONPARAM = sx.OFF_FN_HAS_UNINIT_NONPARAM;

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
    // Save hoisted (r10, r11) in volatile xmm2/xmm3 (canonF32/F64InPlace(0) only touches xmm0 & rax!).
    if (plan.hoist_kind != .none) {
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
    if (plan.hoist_kind != .none) {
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
    if (plan.hoist_kind != .none) {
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
            .jump_to_bc_fn = fn_idx,
            .jump_to_bc_pc = @intCast(tgt_pc),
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
                if (plan.getXmm(s16.dst)) |x| {
                    plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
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
            if (mins.op == regtypes.OP_MOV_SS or mins.op == @intFromEnum(Op.mov)) {
                if (plan.getXmm(mins.a)) |xa| {
                    if ((plan.unwashed_nan_mask & (@as(u16, 1) << @intCast(xa.phys))) != 0) {
                        if (plan.getXmm(mins.dst)) |xd| {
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

    // Guard & hoist arr0/span0 into %r10 (data_ptr) and %r11d (len).
    // On guard miss, fall back cleanly to `.deopt_mid` (unfused interpreter, guaranteed no infinite loop!).
    switch (plan.hoist_kind) {
        .none => {},
        .vregs_base => {
            // Require inline vreg frame (`cur_vreg_stride > 0`) and validate loop-invariant vector operands ONCE.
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
        },
        .arr_i32, .arr_f64, .arr_bool => {
            const want_kind: i32 = switch (plan.hoist_kind) {
                .arr_i32 => 6,
                .arr_f64 => 11,
                else => 3,
            };
            cb.cmpMem8Imm8(R_TAGS, @intCast(plan.hoist_reg), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist_reg) * 8);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, want_kind);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            if (plan.hoist_mut) {
                cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
            cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        },
        .arr_or_scratch_i32, .arr_or_scratch_f32, .arr_or_scratch_f64, .arr_or_scratch_bool => {
            const want_kind: i32 = switch (plan.hoist_kind) {
                .arr_or_scratch_i32 => 6,
                .arr_or_scratch_f32 => 8,
                .arr_or_scratch_bool => 3,
                else => 11,
            };
            const want_ek: u8 = switch (plan.hoist_kind) {
                .arr_or_scratch_i32 => values.SCRATCH_ELEM_I32,
                .arr_or_scratch_f32 => values.SCRATCH_ELEM_F32,
                .arr_or_scratch_bool => values.SCRATCH_ELEM_BOOL,
                else => values.SCRATCH_ELEM_F64,
            };
            const shift_amt: u8 = if (plan.hoist_kind == .arr_or_scratch_f64) 3 else if (plan.hoist_kind == .arr_or_scratch_bool) 0 else 2;
            cb.loadU8z(R_RAX, R_TAGS, @intCast(plan.hoist_reg));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
            const is_arr = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
            const is_span = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.scratch_span));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            // ScratchSpan preheader check
            cb.loadR64(R_RAX, R_VALS, @as(i32, plan.hoist_reg) * 8);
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
            if (plan.hoist_mut) {
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            const hoist_done1 = cb.jmpRel32();
            // Managed Span<T> / ReadSpan<T> (`span_obj`) preheader check
            cb.patchRel32Here(is_span);
            cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist_reg) * 8);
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
            cb.loadR64(R_RAX, R_R9, 8); // scalars[1]: bit 0 = live, bit 1 = mutable
            cb.testR32Imm32(R_RAX, if (plan.hoist_mut) 3 else 1);
            if (plan.hoist_mut) {
                cb.andR32Imm32(R_RAX, 3);
                cb.aluR32Imm(7, R_RAX, 3);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            } else {
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR64(R_R9, R_R9, 0); // scalars[0]: start | (len << 32)
            cb.movR32R32(R_R11, R_R9); // start (zero-ext 64-bit)
            cb.shrR64Imm8(R_R9, 32); // len (zero-ext 64-bit)
            cb.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
            cb.loadR64(R_R10, R_R10, 0); // backing GcArray
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, want_kind);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            // Overflow-safe check: start + len <= arr.aux_u32 (xmm0 unused in preheader!)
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
            // GcArray preheader check
            cb.patchRel32Here(is_arr);
            cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist_reg) * 8);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, want_kind);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            if (plan.hoist_mut) {
                cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
            cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
            cb.patchRel32Here(hoist_done1);
            cb.patchRel32Here(hoist_done);
        },
        .scratch_f32, .scratch_i32, .scratch_f64, .scratch_u8, .scratch_bool => {
            const want_ek: u8 = switch (plan.hoist_kind) {
                .scratch_f32 => values.SCRATCH_ELEM_F32,
                .scratch_i32 => values.SCRATCH_ELEM_I32,
                .scratch_f64 => values.SCRATCH_ELEM_F64,
                .scratch_bool => values.SCRATCH_ELEM_BOOL,
                else => values.SCRATCH_ELEM_U8,
            };
            cb.cmpMem8Imm8(R_TAGS, @intCast(plan.hoist_reg), @intFromEnum(ValTag.scratch_span));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.loadR64(R_RAX, R_VALS, @as(i32, plan.hoist_reg) * 8);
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
            if (plan.hoist_mut) {
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
        },
    }

    // Secondary invariant array/span preheader hoist stored in LoopFrameState L1d slots (0 XMM<->GPR crossing!).
    if (plan.hoist2_kind != .none) {
        cb.storeR64(R_FS, OFF_FS_STENCIL_HOIST1_PTR, R_R10);
        cb.storeR64(R_FS, OFF_FS_STENCIL_HOIST1_LEN, R_R11);
        switch (plan.hoist2_kind) {
            .arr_i32, .arr_f64, .arr_bool => {
                const wk: i32 = if (plan.hoist2_kind == .arr_i32) 6 else if (plan.hoist2_kind == .arr_f64) 11 else 3;
                cb.cmpMem8Imm8(R_TAGS, @intCast(plan.hoist2_reg), @intFromEnum(ValTag.array));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist2_reg) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, wk);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                if (plan.hoist2_mut) {
                    cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                }
                cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
            },
            .arr_or_scratch_i32, .arr_or_scratch_f32, .arr_or_scratch_f64, .arr_or_scratch_bool => {
                const wk: i32 = switch (plan.hoist2_kind) {
                    .arr_or_scratch_i32 => 6,
                    .arr_or_scratch_f32 => 8,
                    .arr_or_scratch_bool => 3,
                    else => 11,
                };
                const wek: u8 = switch (plan.hoist2_kind) {
                    .arr_or_scratch_i32 => values.SCRATCH_ELEM_I32,
                    .arr_or_scratch_f32 => values.SCRATCH_ELEM_F32,
                    .arr_or_scratch_bool => values.SCRATCH_ELEM_BOOL,
                    else => values.SCRATCH_ELEM_F64,
                };
                const sh2: u8 = if (plan.hoist2_kind == .arr_or_scratch_f64) 3 else if (plan.hoist2_kind == .arr_or_scratch_bool) 0 else 2;
                cb.loadU8z(R_RAX, R_TAGS, @intCast(plan.hoist2_reg));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
                const h2_arr = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
                const h2_sp = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.scratch_span));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.loadR64(R_RAX, R_VALS, @as(i32, plan.hoist2_reg) * 8);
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
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_KIND, wek);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                if (plan.hoist2_mut) {
                    cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                }
                cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                const h2_d1 = cb.jmpRel32();
                cb.patchRel32Here(h2_sp);
                cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist2_reg) * 8);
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
                if (plan.hoist2_mut) {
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
                cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, wk);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.movqXmmFromGpr(0, R_R11);
                cb.movR64R64(R_RAX, R_R11);
                cb.addR64R64(R_RAX, R_R9);
                cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                cb.cmpR64R64(R_RAX, R_R11);
                try cb.emitColdJcc(alloc, CC_A, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.movqGprFromXmm(R_R11, 0);
                if (sh2 != 0) cb.shlR64Imm8(R_R11, sh2);
                cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                cb.addR64R64(R_R10, R_R11);
                cb.movR64R64(R_R11, R_R9);
                const h2_d2 = cb.jmpRel32();
                cb.patchRel32Here(h2_arr);
                cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist2_reg) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, wk);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                if (plan.hoist2_mut) {
                    cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                }
                cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                cb.patchRel32Here(h2_d1);
                cb.patchRel32Here(h2_d2);
            },
            .scratch_f32, .scratch_i32, .scratch_f64, .scratch_u8, .scratch_bool => {
                const wek: u8 = switch (plan.hoist2_kind) {
                    .scratch_f32 => values.SCRATCH_ELEM_F32,
                    .scratch_i32 => values.SCRATCH_ELEM_I32,
                    .scratch_f64 => values.SCRATCH_ELEM_F64,
                    .scratch_bool => values.SCRATCH_ELEM_BOOL,
                    else => values.SCRATCH_ELEM_U8,
                };
                cb.cmpMem8Imm8(R_TAGS, @intCast(plan.hoist2_reg), @intFromEnum(ValTag.scratch_span));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.loadR64(R_RAX, R_VALS, @as(i32, plan.hoist2_reg) * 8);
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
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_KIND, wek);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                if (plan.hoist2_mut) {
                    cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                }
                cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            },
            else => unreachable,
        }
        cb.storeR64(R_FS, OFF_FS_STENCIL_HOIST2_PTR, R_R10);
        cb.storeR64(R_FS, OFF_FS_STENCIL_HOIST2_LEN, R_R11);
        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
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

    // 2. LOOP BODY (backedge jumps straight here — 0 shuffle, 0 reload, 0 NaN wash!)
    cb.active_flush_plan_idx = flush_idx;
    const body_hdr_off: u32 = @intCast(cb.pos);
    try hdr_body_offs.put(alloc, (@as(u64, fn_idx) << 32) | @as(u64, loop.hdr_pc), body_hdr_off);

    const sc0 = plan.scratchGpr(0);
    var cur_blk_start: u16 = hdr_bs;
    var cur_blk_cost: u16 = hdr_cost;
    var prev_ended = true;
    const isStaticIntReg = struct {
        fn check(func: *const bc.VerifiedFunction, r: u16) bool {
            return r >= func.param_count and
                r < func.predecoded.entry_tags.len and
                func.predecoded.is_static_scalar.isSet(r) and
                (func.predecoded.entry_tags[r] == .i32 or func.predecoded.entry_tags[r] == .u32);
        }
    }.check;
    // Dynamic straight-line vreg slot/tag map (seeded from loop-entry `plan.vreg_slot`/`vreg_tag`).
    var cur_vslot: [256]u8 = plan.vreg_slot;
    var cur_vtag: [256]u8 = plan.vreg_tag;

    var pc = loop.hdr_pc;
    while (pc <= loop.latch_pc) : (pc += 1) {
        if (!prev_ended and is_tgt[pc]) {
            if (cur_blk_cost > blocks[pc].phys_cost) {
                cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost - blocks[pc].phys_cost));
                cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
            }
            cur_blk_start = @intCast(pc);
            cur_blk_cost = blocks[pc].phys_cost;
        } else if (is_leader[pc]) {
            cur_blk_start = @intCast(pc);
            cur_blk_cost = blocks[pc].phys_cost;
        }
        // Record interior pc_off for intra-loop jump patching (cleared to maxInt after patching!).
        if (pc > loop.hdr_pc) {
            pc_offs[pc] = (@as(u64, cur_blk_start) << 48) | (@as(u64, cur_blk_cost) << 32) | @as(u64, @as(u32, @intCast(cb.pos)));
        }
        const ins = ops[pc];
        const s16 = f.predecoded.fused_stream[pc];
        prev_ended = false;
        switch (ins.op) {
            @intFromEnum(Op.nop) => {},
            @intFromEnum(Op.fuel) => try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost),
            regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS => {
                const u: u32 = @bitCast(ins.imm32);
                if (ins.op == regtypes.OP_CONST_F32_SS) {
                    cb.movImm32z(R_RAX, u);
                    cb.movdXmmFromGpr(0, R_RAX);
                    emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, false);
                } else {
                    cb.movImm32z(R_RAX, u);
                    emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                }
            },
            regtypes.OP_CONST_BOOL_SS => {
                cb.movImm32z(R_RAX, if (ins.imm32 != 0) 1 else 0);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_CONST_F64_SS => {
                const bits = mod.const_pool_f64[@intCast(ins.imm32)];
                cb.movImm64(R_RAX, bits);
                cb.movqXmmFromGpr(0, R_RAX);
                emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, false);
            },
            regtypes.OP_MOV_SS => {
                if (ins.dst != ins.a) {
                    if (plan.getXmm(ins.dst) != null or plan.getXmm(ins.a) != null) {
                        const is_f32 = (plan.getXmm(ins.dst) orelse plan.getXmm(ins.a).?).kind == .f32;
                        if (is_f32) {
                            emitPinnedLoopLoadF32(cb, &plan, 0, ins.a);
                            emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, true);
                        } else {
                            emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                            emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
                        }
                    } else if (plan.getGpr(ins.dst) != null or plan.getGpr(ins.a) != null) {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                    } else {
                        cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    }
                }
            },
            regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS,
            regtypes.OP_BIT_AND_I32_SS, regtypes.OP_BIT_OR_I32_SS, regtypes.OP_BIT_XOR_I32_SS => {
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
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
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_NEG_I32_SS => {
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                cb.negR32(R_RAX);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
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
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                    cb.aluR32Imm(0, R_RAX, ins.imm32);
                    if (ins.op == regtypes.OP_SUPER_ADD_I32_IMM_SS and (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0) {
                        cb.testR32R32(R_RAX, R_RAX);
                        try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    }
                    emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                }
            },
            regtypes.OP_SUB_I32_IMM_SS => {
                if (ins.b == 0) {
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                    cb.aluR32Imm(5, R_RAX, ins.imm32);
                } else {
                    cb.movImm32z(R_RAX, @bitCast(ins.imm32));
                    if (plan.getGpr(ins.a)) |ga| cb.subR32R32(R_RAX, ga.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, ins.a) * 8);
                }
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_MUL_I32_IMM_SS => {
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                cb.imulR32Imm(R_RAX, ins.imm32);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => {
                const kind = s16.extra & 3;
                if (kind == 0) {
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                    cb.aluR32Imm(5, R_RAX, ins.imm32);
                } else if (kind == 1) {
                    cb.movImm32z(R_RAX, @bitCast(ins.imm32));
                    if (plan.getGpr(ins.a)) |ga| cb.subR32R32(R_RAX, ga.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, ins.a) * 8);
                } else {
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                    cb.imulR32Imm(R_RAX, ins.imm32);
                }
                if ((s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0) {
                    cb.testR32R32(R_RAX, R_RAX);
                    try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                }
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_SHL_I32_SS, regtypes.OP_SHR_I32_SS, regtypes.OP_USHR_I32_SS => {
                const lim: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
                emitPinnedLoopLoadGpr(cb, &plan, R_CL_SCRATCH, ins.b);
                cb.aluR32Imm(7, R_CL_SCRATCH, lim);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .trap_shift);
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                const ext: u8 = if (ins.op == regtypes.OP_SHL_I32_SS) 4 else if (ins.op == regtypes.OP_SHR_I32_SS) 7 else 5;
                cb.shiftR32Cl(ext, R_RAX);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_BOOL_NOT_SS => {
                emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.a);
                cb.xorR32R32(R_RAX, R_RAX);
                cb.testR32R32(sc0, sc0);
                cb.setccR8(0x94, R_RAX);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
                cb.xorR32R32(R_RAX, R_RAX);
                emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.a);
                if (plan.getGpr(ins.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, ins.b) * 8);
                const scc: u8 = switch (ins.op) {
                    regtypes.OP_LT_I32_SS => 0x9C,
                    regtypes.OP_LE_I32_SS => 0x9E,
                    regtypes.OP_GT_I32_SS => 0x9F,
                    else => 0x9D,
                };
                cb.setccR8(scc, R_RAX);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            // LAZY +qNaN STRICT ZERO-FMA FLOAT ARITHMETIC (0 ucomisd/ucomiss inside loop!)
            regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS => {
                const opb: u8 = switch (ins.op) {
                    regtypes.OP_ADD_F64_SS => 0x58,
                    regtypes.OP_SUB_F64_SS => 0x5C,
                    regtypes.OP_MUL_F64_SS => 0x59,
                    else => 0x5E,
                };
                emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                if (plan.getXmm(ins.b)) |xb| cb.sseSdRR(opb, 0, xb.phys) else cb.sseSdMem(opb, 0, R_VALS, @as(i32, ins.b) * 8);
                emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
            },
            regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS => {
                const opb: u8 = switch (ins.op) {
                    regtypes.OP_ADD_F32_SS => 0x58,
                    regtypes.OP_SUB_F32_SS => 0x5C,
                    regtypes.OP_MUL_F32_SS => 0x59,
                    else => 0x5E,
                };
                emitPinnedLoopLoadF32(cb, &plan, 0, ins.a);
                if (plan.getXmm(ins.b)) |xb| cb.sseSsRR(opb, 0, xb.phys) else cb.sseSsMem(opb, 0, R_VALS, @as(i32, ins.b) * 8);
                emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, true);
            },
            regtypes.OP_NEG_F64_SS => {
                emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                cb.movImm64(R_RAX, 0x8000_0000_0000_0000);
                cb.movqXmmFromGpr(1, R_RAX);
                cb.ssePdRR(0x57, 0, 1); // xorpd xmm0, xmm1 (preserves -0.0 <-> +0.0 & Inf!)
                emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
            },
            regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS => {
                const z_u: u32 = @bitCast(ins.imm32);
                const z_reg: u16 = @intCast(z_u & 0xFF);
                const is_add = ins.op == regtypes.OP_FMUL_FADD_F64_SS;
                emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                if (plan.getXmm(ins.b)) |xb| cb.sseSdRR(0x59, 0, xb.phys) else cb.sseSdMem(0x59, 0, R_VALS, @as(i32, ins.b) * 8);
                if ((z_u & 0x200) != 0) {
                    cb.sseSdRR(if (is_add) 0x58 else 0x5C, 0, 0);
                } else if ((z_u & 0x100) != 0) {
                    if (plan.getXmm(z_reg)) |xz| cb.sseSdRR(if (is_add) 0x58 else 0x5C, 0, xz.phys) else cb.sseSdMem(if (is_add) 0x58 else 0x5C, 0, R_VALS, @as(i32, z_reg) * 8);
                } else {
                    emitPinnedLoopLoadF64(cb, &plan, 1, z_reg);
                    cb.sseSdRR(if (is_add) 0x58 else 0x5C, 1, 0);
                    cb.sseSdRR(0x10, 0, 1);
                }
                emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
            },
            regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => {
                const z_u: u32 = @bitCast(ins.imm32);
                const z_reg: u16 = @intCast(z_u & 0xFF);
                const is_add = ins.op == regtypes.OP_FMUL_FADD_F32_SS;
                emitPinnedLoopLoadF32(cb, &plan, 0, ins.a);
                if (plan.getXmm(ins.b)) |xb| cb.sseSsRR(0x59, 0, xb.phys) else cb.sseSsMem(0x59, 0, R_VALS, @as(i32, ins.b) * 8);
                if ((z_u & 0x200) != 0) {
                    cb.sseSsRR(if (is_add) 0x58 else 0x5C, 0, 0);
                } else if ((z_u & 0x100) != 0) {
                    if (plan.getXmm(z_reg)) |xz| cb.sseSsRR(if (is_add) 0x58 else 0x5C, 0, xz.phys) else cb.sseSsMem(if (is_add) 0x58 else 0x5C, 0, R_VALS, @as(i32, z_reg) * 8);
                } else {
                    emitPinnedLoopLoadF32(cb, &plan, 1, z_reg);
                    cb.sseSsRR(if (is_add) 0x58 else 0x5C, 1, 0);
                    cb.sseSsRR(0x10, 0, 1);
                }
                emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, true);
            },
            regtypes.OP_LT_F64_SS, regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS => {
                const is_lt_le = (ins.op == regtypes.OP_LT_F64_SS or ins.op == regtypes.OP_LE_F64_SS);
                const is_strict = (ins.op == regtypes.OP_LT_F64_SS or ins.op == regtypes.OP_GT_F64_SS);
                cb.xorR32R32(R_RAX, R_RAX);
                emitPinnedLoopLoadF64(cb, &plan, 0, if (is_lt_le) ins.b else ins.a);
                const rhs_r: u16 = if (is_lt_le) ins.a else ins.b;
                if (plan.getXmm(rhs_r)) |xr| cb.ucomisdRR(0, xr.phys) else cb.ucomisdMem(0, R_VALS, @as(i32, rhs_r) * 8);
                cb.setccR8(if (is_strict) 0x97 else 0x93, R_RAX);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra)));
                const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
                switch (ak) {
                    .add_i32, .sub_i32, .mul_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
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
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                    },
                    .add_f32, .sub_f32, .mul_f32 => {
                        const opb: u8 = if (ak == .add_f32) 0x58 else if (ak == .sub_f32) 0x5C else 0x59;
                        emitPinnedLoopLoadF32(cb, &plan, 0, s16.a);
                        if (plan.getXmm(s16.b)) |xb| cb.sseSsRR(opb, 0, xb.phys) else cb.sseSsMem(opb, 0, R_VALS, @as(i32, s16.b) * 8);
                        emitPinnedLoopStoreF32(cb, &plan, s16.dst, 0, true);
                    },
                    .add_f64, .sub_f64, .mul_f64 => {
                        const opb: u8 = if (ak == .add_f64) 0x58 else if (ak == .sub_f64) 0x5C else 0x59;
                        emitPinnedLoopLoadF64(cb, &plan, 0, s16.a);
                        if (plan.getXmm(s16.b)) |xb| cb.sseSdRR(opb, 0, xb.phys) else cb.sseSdMem(opb, 0, R_VALS, @as(i32, s16.b) * 8);
                        emitPinnedLoopStoreF64(cb, &plan, s16.dst, 0, true);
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
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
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
                            emitPinnedLoopLoadGpr(cb, &plan, sc0, sz_reg);
                            if (ak1 == .add_i32) cb.addR32RR(sc0, R_RAX) else if (ak1 == .sub_i32) cb.subR32R32(sc0, R_RAX) else cb.imulR32RR(sc0, R_RAX);
                            cb.movR32R32(R_RAX, sc0);
                        }
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                    },
                    .add_f32, .sub_f32, .mul_f32 => {
                        const op0: u8 = if (ak0 == .add_f32) 0x58 else if (ak0 == .sub_f32) 0x5C else 0x59;
                        const op1: u8 = if (ak1 == .add_f32) 0x58 else if (ak1 == .sub_f32) 0x5C else 0x59;
                        emitPinnedLoopLoadF32(cb, &plan, 0, s16.a);
                        if (plan.getXmm(s16.b)) |xb| cb.sseSsRR(op0, 0, xb.phys) else cb.sseSsMem(op0, 0, R_VALS, @as(i32, s16.b) * 8);
                        if (both_t0) {
                            cb.sseSsRR(op1, 0, 0);
                        } else if (lhs_is_t0) {
                            if (plan.getXmm(sz_reg)) |xz| cb.sseSsRR(op1, 0, xz.phys) else cb.sseSsMem(op1, 0, R_VALS, @as(i32, sz_reg) * 8);
                        } else {
                            emitPinnedLoopLoadF32(cb, &plan, 1, sz_reg);
                            cb.sseSsRR(op1, 1, 0);
                            cb.sseSsRR(0x10, 0, 1);
                        }
                        emitPinnedLoopStoreF32(cb, &plan, s16.dst, 0, true);
                    },
                    .add_f64, .sub_f64, .mul_f64 => {
                        const op0: u8 = if (ak0 == .add_f64) 0x58 else if (ak0 == .sub_f64) 0x5C else 0x59;
                        const op1: u8 = if (ak1 == .add_f64) 0x58 else if (ak1 == .sub_f64) 0x5C else 0x59;
                        emitPinnedLoopLoadF64(cb, &plan, 0, s16.a);
                        if (plan.getXmm(s16.b)) |xb| cb.sseSdRR(op0, 0, xb.phys) else cb.sseSdMem(op0, 0, R_VALS, @as(i32, s16.b) * 8);
                        if (both_t0) {
                            cb.sseSdRR(op1, 0, 0);
                        } else if (lhs_is_t0) {
                            if (plan.getXmm(sz_reg)) |xz| cb.sseSdRR(op1, 0, xz.phys) else cb.sseSdMem(op1, 0, R_VALS, @as(i32, sz_reg) * 8);
                        } else {
                            emitPinnedLoopLoadF64(cb, &plan, 1, sz_reg);
                            cb.sseSdRR(op1, 1, 0);
                            cb.sseSdRR(0x10, 0, 1);
                        }
                        emitPinnedLoopStoreF64(cb, &plan, s16.dst, 0, true);
                    },
                }
            },
            regtypes.OP_MACRO_ARITH_I32_SS => {
                const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                const reg_c: u16 = bc.unpackMacroRegC(ins.imm32);
                const imm29: i32 = bc.unpackMacroImm29(ins.imm32);
                switch (sub) {
                    .madd_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        if (plan.getGpr(reg_c)) |gc| cb.addR32RR(R_RAX, gc.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, reg_c) * 8);
                    },
                    .msub_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        if (plan.getGpr(reg_c)) |gc| cb.subR32R32(R_RAX, gc.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, reg_c) * 8);
                    },
                    .add_mul_imm_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.addR32RR(R_RAX, gb.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        cb.imulR32Imm(R_RAX, imm29);
                    },
                    .mul_add_imm_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        cb.aluR32Imm(0, R_RAX, imm29);
                    },
                    .scale_add_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        cb.imulR32Imm(R_RAX, imm29);
                        if (plan.getGpr(ins.b)) |gb| cb.addR32RR(R_RAX, gb.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, ins.b) * 8);
                    },
                    .scale_sub_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        cb.imulR32Imm(R_RAX, imm29);
                        if (plan.getGpr(ins.b)) |gb| cb.subR32R32(R_RAX, gb.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, ins.b) * 8);
                    },
                    .shl_add_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_CL_SCRATCH, ins.b);
                        cb.aluR32Imm(7, R_CL_SCRATCH, 32);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .trap_shift);
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        cb.shiftR32Cl(4, R_RAX);
                        if (plan.getGpr(reg_c)) |gc| cb.addR32RR(R_RAX, gc.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, reg_c) * 8);
                    },
                    .clamp_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                        cb.cmpR32R32(R_RAX, sc0);
                        cb.cmovccR32R32(0x4C, R_RAX, sc0);
                        emitPinnedLoopLoadGpr(cb, &plan, sc0, reg_c);
                        cb.cmpR32R32(R_RAX, sc0);
                        cb.cmovccR32R32(0x4F, R_RAX, sc0);
                    },
                }
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            // HOISTED ARRAY & SCRATCH-SPAN INDEXED LOAD/STORE (2-3 instructions when hoisted!)
            regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS => {
                const hk: HoistKind = if (ins.op == regtypes.OP_ARRAY_GET_I32_IC_SS) .arr_i32 else if (ins.op == regtypes.OP_ARRAY_GET_F64_IC_SS) .arr_f64 else .arr_bool;
                const use_h1 = plan.hoist_kind == hk and plan.hoist_reg == ins.a;
                const use_h2 = !use_h1 and plan.hoist2_kind == hk and plan.hoist2_reg == ins.a;
                emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                if (use_h1 or use_h2) {
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    if (hk == .arr_i32) {
                        cb.loadIdxR32(R_RAX, R_R10, sc0);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    } else if (hk == .arr_f64) {
                        cb.sseSdIdx(0x10, 0, R_R10, sc0, 3);
                        emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, false);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    } else {
                        cb.loadIdxU8z(R_RAX, R_R10, sc0);
                        cb.testR32R32(R_RAX, R_RAX);
                        cb.setccR8(0x95, R_RAX);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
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
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    } else if (hk == .arr_f64) {
                        cb.sseSdIdx(0x10, 0, R_RAX, sc0, 3);
                        emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, false);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    } else {
                        cb.loadIdxU8z(R_RAX, R_RAX, sc0);
                        cb.testR32R32(R_RAX, R_RAX);
                        cb.setccR8(0x95, R_RAX);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                    }
                }
            },
            regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS => {
                const hk: HoistKind = if (ins.op == regtypes.OP_ARRAY_SET_I32_IC_SS) .arr_i32 else if (ins.op == regtypes.OP_ARRAY_SET_F64_IC_SS) .arr_f64 else .arr_bool;
                const use_h1 = plan.hoist_kind == hk and plan.hoist_reg == ins.a;
                const use_h2 = !use_h1 and plan.hoist2_kind == hk and plan.hoist2_reg == ins.a;
                emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                if (use_h1 or use_h2) {
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    if (hk == .arr_i32) {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                        cb.storeIdxR32(R_R10, sc0, R_RAX);
                    } else if (hk == .arr_f64) {
                        emitPinnedLoopLoadF64(cb, &plan, 0, ins.dst);
                        cb.canonF64XmmInPlace(0);
                        cb.sseSdStoreIdx(R_R10, sc0, 3, 0);
                    } else {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                        cb.testR32R32(R_RAX, R_RAX);
                        cb.setccR8(0x95, R_RAX);
                        cb.storeIdxU8(R_R10, sc0, R_RAX);
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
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
                        if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                        cb.movR64R64(R_R10, R_RAX);
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                        cb.storeIdxR32(R_R10, sc0, R_RAX);
                        if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
                    } else if (hk == .arr_f64) {
                        emitPinnedLoopLoadF64(cb, &plan, 0, ins.dst);
                        cb.canonF64XmmInPlace(0);
                        cb.sseSdStoreIdx(R_RAX, sc0, 3, 0);
                    } else {
                        if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                        cb.movR64R64(R_R10, R_RAX);
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                        cb.testR32R32(R_RAX, R_RAX);
                        cb.setccR8(0x95, R_RAX);
                        cb.storeIdxU8(R_R10, sc0, R_RAX);
                        if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
                    }
                }
            },
            regtypes.OP_ARRAY_SWAP_I32_IC => {
                const use_h1 = plan.hoist_reg == ins.a and plan.hoist_mut and
                    ((ins.imm32 == 0 and plan.hoist_kind == .arr_i32) or
                        (ins.imm32 == 1 and plan.hoist_kind == .scratch_i32) or
                        ((ins.imm32 == 0 or ins.imm32 == 1 or ins.imm32 == 3) and plan.hoist_kind == .arr_or_scratch_i32));
                const use_h2 = !use_h1 and plan.hoist2_reg == ins.a and plan.hoist2_mut and
                    ((ins.imm32 == 0 and plan.hoist2_kind == .arr_i32) or
                        (ins.imm32 == 1 and plan.hoist2_kind == .scratch_i32) or
                        ((ins.imm32 == 0 or ins.imm32 == 1 or ins.imm32 == 3) and plan.hoist2_kind == .arr_or_scratch_i32));
                if (use_h1 or use_h2) {
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadIdxR32(R_RAX, R_R10, sc0);
                    cb.movdXmmFromGpr(0, R_RAX);
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                    cb.cmpR32R32(R_RAX, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.movdXmmFromGpr(1, R_RAX);
                    cb.loadIdxR32(R_RAX, R_R10, R_RAX);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    cb.movdGprFromXmm(sc0, 1);
                    cb.movdGprFromXmm(R_RAX, 0);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else if (ins.imm32 == 0) {
                    if (plan.hoist_kind != .none) {
                        cb.movqXmmFromGpr(2, R_R10);
                        cb.movqXmmFromGpr(3, R_R11);
                    }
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
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadIdxR32(R_RAX, R_R10, sc0);
                    cb.movdXmmFromGpr(0, R_RAX);
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                    cb.cmpR32R32(R_RAX, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.movdXmmFromGpr(1, R_RAX);
                    cb.loadIdxR32(R_RAX, R_R10, R_RAX);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    cb.movdGprFromXmm(sc0, 1);
                    cb.movdGprFromXmm(R_RAX, 0);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    if (plan.hoist_kind != .none) {
                        cb.movqGprFromXmm(R_R10, 2);
                        cb.movqGprFromXmm(R_R11, 3);
                    }
                } else if (ins.imm32 == 1) {
                    if (plan.hoist_kind != .none) {
                        cb.movqXmmFromGpr(2, R_R10);
                        cb.movqXmmFromGpr(3, R_R11);
                    }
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
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadIdxR32(R_RAX, R_R10, sc0);
                    cb.movdXmmFromGpr(0, R_RAX);
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                    cb.cmpR32R32(R_RAX, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.movdXmmFromGpr(1, R_RAX);
                    cb.loadIdxR32(R_RAX, R_R10, R_RAX);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    cb.movdGprFromXmm(sc0, 1);
                    cb.movdGprFromXmm(R_RAX, 0);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    if (plan.hoist_kind != .none) {
                        cb.movqGprFromXmm(R_R10, 2);
                        cb.movqGprFromXmm(R_R11, 3);
                    }
                } else {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                }
            },
            regtypes.OP_SCRATCH_GET_SS => {
                const use_h1 = plan.hoist_reg == ins.a and
                    (plan.hoist_kind == .scratch_f32 or plan.hoist_kind == .scratch_i32 or plan.hoist_kind == .scratch_f64 or plan.hoist_kind == .scratch_u8);
                const use_h2 = !use_h1 and plan.hoist2_reg == ins.a and
                    (plan.hoist2_kind == .scratch_f32 or plan.hoist2_kind == .scratch_i32 or plan.hoist2_kind == .scratch_f64 or plan.hoist2_kind == .scratch_u8);
                if (use_h1 or use_h2) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    if (ins.imm32 == 0 and !isStaticIntReg(f, ins.b)) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ok_i = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ok_i);
                    }
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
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
                            emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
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
                        else => {
                            cb.loadIdxU8z(R_RAX, R_R10, sc0);
                            emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        },
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    try emitPinnedLoopScratchGetInline(cb, alloc, &plan, ins.a, ins.b, ins.dst, null, ins.imm32 == 0 and !isStaticIntReg(f, ins.b), false, pc, cur_blk_start, cur_blk_cost);
                }
            },
            regtypes.OP_SCRATCH_SET_SS => {
                const use_h1 = plan.hoist_reg == ins.a and
                    (plan.hoist_kind == .scratch_f32 or plan.hoist_kind == .scratch_i32 or plan.hoist_kind == .scratch_f64 or plan.hoist_kind == .scratch_u8);
                const use_h2 = !use_h1 and plan.hoist2_reg == ins.a and
                    (plan.hoist2_kind == .scratch_f32 or plan.hoist2_kind == .scratch_i32 or plan.hoist2_kind == .scratch_f64 or plan.hoist2_kind == .scratch_u8);
                if (use_h1 or use_h2) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    // `predecode.zig` guarantees `ins.b` is statically i32/u32 and `ins.dst` is statically scalar!
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    switch (hk_use) {
                        .scratch_f32 => {
                            emitPinnedLoopLoadF32(cb, &plan, 0, ins.dst);
                            cb.canonF32XmmInPlace(0);
                            cb.sseSsStoreIdx(R_R10, sc0, 2, 0);
                        },
                        .scratch_i32 => {
                            emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                            cb.storeIdxR32(R_R10, sc0, R_RAX);
                        },
                        .scratch_f64 => {
                            emitPinnedLoopLoadF64(cb, &plan, 0, ins.dst);
                            cb.canonF64XmmInPlace(0);
                            cb.sseSdStoreIdx(R_R10, sc0, 3, 0);
                        },
                        else => {
                            emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                            cb.storeIdxU8(R_R10, sc0, R_RAX);
                        },
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    const vt_b: u8 = @intCast(ins.imm32);
                    try emitPinnedLoopScratchSetInline(cb, alloc, &plan, ins.a, ins.b, ins.dst, null, false, false, vt_b, pc, cur_blk_start, cur_blk_cost);
                }
            },
            regtypes.OP_CONV_I32_TO_U32_SS => {
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_COLD_SIDECAR => {
                switch (s16.op) {
                    @intFromEnum(Op.neg_f32) => {
                        emitPinnedLoopLoadF32(cb, &plan, 0, s16.a);
                        cb.movImm32z(R_RAX, 0x8000_0000);
                        cb.movdXmmFromGpr(1, R_RAX);
                        cb.ssePsRR(0x57, 0, 1); // xorps xmm0, xmm1
                        emitPinnedLoopStoreF32(cb, &plan, s16.dst, 0, true);
                    },
                    @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                        const rev = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.le_f32));
                        const strict = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.gt_f32));
                        const lhs_r = if (rev) s16.b else s16.a;
                        const rhs_r = if (rev) s16.a else s16.b;
                        emitPinnedLoopLoadF32(cb, &plan, 0, lhs_r);
                        cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getXmm(rhs_r)) |xr| cb.ucomissRR(0, xr.phys) else cb.ucomissMem(0, R_VALS, @as(i32, rhs_r) * 8);
                        cb.setccR8(if (strict) 0x97 else 0x93, R_RAX);
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    },
                    @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64) => {
                        const rev = (s16.op == @intFromEnum(Op.le_f64));
                        const strict = (s16.op == @intFromEnum(Op.gt_f64));
                        const lhs_r = if (rev) s16.b else s16.a;
                        const rhs_r = if (rev) s16.a else s16.b;
                        emitPinnedLoopLoadF64(cb, &plan, 0, lhs_r);
                        cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getXmm(rhs_r)) |xr| cb.ucomisdRR(0, xr.phys) else cb.ucomisdMem(0, R_VALS, @as(i32, rhs_r) * 8);
                        cb.setccR8(if (strict) 0x97 else 0x93, R_RAX);
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    },
                    else => unreachable,
                }
            },
            @intFromEnum(Op.super_field_get_ic_arith) => {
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
                    if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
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
                            emitPinnedLoopStoreF64(cb, &plan, s16.dst, 0, true);
                        } else {
                            emitPinnedLoopLoadF64(cb, &plan, 1, s16.b);
                            cb.sseSdRR(opb, 1, 0);
                            emitPinnedLoopStoreF64(cb, &plan, s16.dst, 1, true);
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
                            emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                        } else {
                            emitPinnedLoopLoadGpr(cb, &plan, f_sc, s16.b);
                            if (ak == .add_i32) cb.addR32RR(f_sc, R_RAX) else if (ak == .sub_i32) cb.subR32R32(f_sc, R_RAX) else cb.imulR32RR(f_sc, R_RAX);
                            emitPinnedLoopStoreGpr(cb, &plan, s16.dst, f_sc);
                        }
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    }
                    if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
                }
            },
            else => try loop_ops.emitPinnedLoopHeapOrBranchOp(cb, alloc, mod, fn_idx, f, loop, &plan, blocks, pc, cur_blk_start, cur_blk_cost, flush_idx, sc0, ins, s16, &cur_vslot, &cur_vtag, &prev_ended),
        }
    }

    // Update FlushPlan with final exact dirty/unwashed masks recorded during emission!
    cb.flush_plans.items[flush_idx] = plan.snapshotFlushPlan();
}
