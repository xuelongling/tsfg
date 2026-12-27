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
) !void {
    _ = mod;
    switch (ins.op) {
            @intFromEnum(Op.mov) => {
                if (ins.dst != ins.a) {
                    if (plan.getXmm(ins.dst) != null or plan.getXmm(ins.a) != null) {
                        const xm = plan.getXmm(ins.dst) orelse plan.getXmm(ins.a).?;
                        if (xm.kind == .f32) {
                            emitPinnedLoopLoadF32(cb, plan, 0, ins.a);
                            emitPinnedLoopStoreF32(cb, plan, ins.dst, 0, true);
                            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                        } else if (xm.kind == .f64) {
                            emitPinnedLoopLoadF64(cb, plan, 0, ins.a);
                            emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, true);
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
                if (ins.a == plan.hoist_reg and plan.hoist_kind != .none and plan.hoist_kind != .vregs_base) {
                    emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_R11);
                } else if (ins.a == plan.hoist2_reg and plan.hoist2_kind != .none and plan.hoist2_kind != .vregs_base) {
                    cb.loadR64(R_RAX, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    emitPinnedLoopStoreGpr(cb, plan, ins.dst, R_RAX);
                } else {
                    if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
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
                    if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
                }
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            },
            regtypes.OP_ARRAY_GET_IC => {
                const use_h1 = s16.a == plan.hoist_reg and
                    (plan.hoist_kind == .arr_or_scratch_i32 or plan.hoist_kind == .arr_or_scratch_f32 or plan.hoist_kind == .arr_or_scratch_f64 or plan.hoist_kind == .arr_or_scratch_bool);
                const use_h2 = !use_h1 and s16.a == plan.hoist2_reg and
                    (plan.hoist2_kind == .arr_or_scratch_i32 or plan.hoist2_kind == .arr_or_scratch_f32 or plan.hoist2_kind == .arr_or_scratch_f64 or plan.hoist2_kind == .arr_or_scratch_bool);
                if (use_h1 or use_h2) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    if (plan.getGpr(s16.b) == null) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ti_ok = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ti_ok);
                    }
                    emitPinnedLoopLoadGpr(cb, plan, sc0, s16.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    switch (hk_use) {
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
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    if (plan.hoist_kind != .none) {
                        cb.movqXmmFromGpr(2, R_R10);
                        cb.movqXmmFromGpr(3, R_R11);
                    }
                    if (plan.getGpr(s16.b) == null) {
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
                    if (plan.hoist_kind != .none) {
                        cb.movqGprFromXmm(R_R10, 2);
                        cb.movqGprFromXmm(R_R11, 3);
                    }
                }
            },
            regtypes.OP_ARRAY_SET_IC => {
                const use_h1 = s16.a == plan.hoist_reg and
                    (plan.hoist_kind == .arr_or_scratch_i32 or plan.hoist_kind == .arr_or_scratch_f32 or plan.hoist_kind == .arr_or_scratch_f64 or plan.hoist_kind == .arr_or_scratch_bool);
                const use_h2 = !use_h1 and s16.a == plan.hoist2_reg and
                    (plan.hoist2_kind == .arr_or_scratch_i32 or plan.hoist2_kind == .arr_or_scratch_f32 or plan.hoist2_kind == .arr_or_scratch_f64 or plan.hoist2_kind == .arr_or_scratch_bool);
                if (use_h1 or use_h2) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    if (plan.getGpr(s16.b) == null) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ti_ok = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ti_ok);
                    }
                    emitPinnedLoopLoadGpr(cb, plan, sc0, s16.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    switch (hk_use) {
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
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    if (plan.hoist_kind != .none) {
                        cb.movqXmmFromGpr(2, R_R10);
                        cb.movqXmmFromGpr(3, R_R11);
                    }
                    if (plan.getGpr(s16.b) == null) {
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
                            cb.movdGprFromXmm(R_RAX, xd.phys); // zero-extends upper 32 bits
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
                    if (plan.hoist_kind != .none) {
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
                if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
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
                if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
            },
            regtypes.OP_FIELD_GET_COMPACT_REF => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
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
                if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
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
                if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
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
                if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
            },
            regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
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
                } else if (tag_byte == @intFromEnum(ValTag.i32) or tag_byte == @intFromEnum(ValTag.u32)) {
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                    cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_RAX);
                } else {
                    emitPinnedLoopLoadGpr(cb, plan, R_RAX, ins.dst);
                    cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_RAX);
                }
                if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
            },
            @intFromEnum(Op.scratch_span_get) => {
                const use_h1 = plan.hoist_reg == s16.a and
                    (plan.hoist_kind == .scratch_f32 or plan.hoist_kind == .scratch_i32 or plan.hoist_kind == .scratch_f64 or plan.hoist_kind == .scratch_u8 or plan.hoist_kind == .scratch_bool);
                const use_h2 = !use_h1 and plan.hoist2_reg == s16.a and
                    (plan.hoist2_kind == .scratch_f32 or plan.hoist2_kind == .scratch_i32 or plan.hoist2_kind == .scratch_f64 or plan.hoist2_kind == .scratch_u8 or plan.hoist2_kind == .scratch_bool);
                if (use_h1 or use_h2) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    if (const_idx) {
                        cb.movImm32z(sc0, @bitCast(s16.imm32));
                    } else {
                        if (plan.getGpr(s16.b) == null and !isStaticIntReg(f, s16.b)) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ok_i);
                        }
                        emitPinnedLoopLoadGpr(cb, plan, sc0, s16.b);
                    }
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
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
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    const const_idx_opt: ?u32 = if ((s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0) @bitCast(s16.imm32) else null;
                    const static_dst = (s16.extra & 1) != 0;
                    try emitPinnedLoopScratchGetInline(cb, alloc, plan, s16.a, s16.b, s16.dst, const_idx_opt, !isStaticIntReg(f, s16.b), !static_dst, pc, cur_blk_start, cur_blk_cost);
                }
            },
            @intFromEnum(Op.scratch_span_set) => {
                const use_h1 = plan.hoist_reg == s16.a and
                    (plan.hoist_kind == .scratch_f32 or plan.hoist_kind == .scratch_i32 or plan.hoist_kind == .scratch_f64 or plan.hoist_kind == .scratch_u8 or plan.hoist_kind == .scratch_bool);
                const use_h2 = !use_h1 and plan.hoist2_reg == s16.a and
                    (plan.hoist2_kind == .scratch_f32 or plan.hoist2_kind == .scratch_i32 or plan.hoist2_kind == .scratch_f64 or plan.hoist2_kind == .scratch_u8 or plan.hoist2_kind == .scratch_bool);
                const is_imm = s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT;
                if ((use_h1 or use_h2) and (is_imm or s16.extra == 0)) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    if (plan.getGpr(s16.b) == null and !isStaticIntReg(f, s16.b)) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ok_i = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ok_i);
                    }
                    emitPinnedLoopLoadGpr(cb, plan, sc0, s16.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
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
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else if (is_imm or s16.extra == 0) {
                    const imm_opt: ?u32 = if (is_imm) @bitCast(s16.imm32) else null;
                    try emitPinnedLoopScratchSetInline(cb, alloc, plan, s16.a, s16.b, s16.dst, imm_opt, !isStaticIntReg(f, s16.b), true, null, pc, cur_blk_start, cur_blk_cost);
                } else {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                }
            },
            regtypes.OP_FASTCALL_BUILTIN => {
                const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                const host_info = probeHostHookLayout();
                if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, host_info.off, host_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
                switch (fc_id) {
                    @intFromEnum(regtypes.FastCallId.math_sqrt) => {
                        if (plan.getXmm(ins.a) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        }
                        emitPinnedLoopLoadF64(cb, plan, 0, ins.a);
                        cb.sqrtsdRR(0, 0);
                        emitPinnedLoopStoreF64(cb, plan, ins.dst, 0, true);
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
                    else => try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin),
                }
            },
            @intFromEnum(Op.vec_field_get) => {
                const imm_u: u32 = @bitCast(ins.imm32);
                if ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) == 0) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.sseSsMem(0x10, 0, R_VALS, @as(i32, ins.a) * 8 + @as(i32, ins.b) * 4);
                    emitPinnedLoopStoreF32(cb, plan, ins.dst, 0, true);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                } else {
                    const av: i32 = @intCast((imm_u >> 8) & 0xFF);
                    cb.sseSsMem(0x10, 0, R_R10, av * 16 + @as(i32, ins.b) * 4);
                    emitPinnedLoopStoreF32(cb, plan, ins.dst, 0, true);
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
                    } else {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.b(0xF3); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(0, R_VALS, da_l);
                        cb.b(0xF3); cb.rexOpt(0, 1, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(1, R_VALS, da_l + 8);
                        const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                        cb.ssePsRR(ps_op, 0, 1);
                        cb.canonVec4XmmInPlace(0);
                        cb.b(0x66); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0xD6); cb.modrmDisp(0, R_VALS, dd_l);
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
                    emitPinnedLoopLoadF64(cb, plan, 0, s16.a);
                    cb.sqrtsdRR(0, 0);
                    emitPinnedLoopStoreF64(cb, plan, s16.dst, 0, true);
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
                const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
                if (conv == .checked_to_f64) {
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
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.sseSdMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                        const cd1 = cb.jmpRel32();
                        cb.patchRel32Here(is_u);
                        cb.loadR32(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                        cb.cvtsi2sdR64(0, R_RAX);
                        const cd2 = cb.jmpRel32();
                        cb.patchRel32Here(is_i);
                        cb.loadR32(sc0, R_VALS, @as(i32, s16.a) * 8);
                        cb.cvtsi2sdR32(0, sc0);
                        cb.patchRel32Here(cd1);
                        cb.patchRel32Here(cd2);
                    }
                    emitPinnedLoopStoreF64(cb, plan, s16.dst, 0, true);
                    if (s16.extra == 0) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                } else if (conv == .checked_to_f32) {
                    if (plan.getGpr(s16.a)) |ga| {
                        cb.cvtsi2ssR32(0, ga.phys);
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
                        cb.patchRel32Here(is_i);
                        cb.loadR32(sc0, R_VALS, @as(i32, s16.a) * 8);
                        cb.cvtsi2ssR32(0, sc0);
                        cb.patchRel32Here(cd1);
                        cb.patchRel32Here(cd2);
                    }
                    emitPinnedLoopStoreF32(cb, plan, s16.dst, 0, true);
                    if (s16.extra == 0) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                } else {
                    // checked_to_i32: fast path for pinned/tagged f32 or f64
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
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.loadR32(R_RAX, R_VALS, @as(i32, s16.a) * 8);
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
                        cb.patchRel32Here(ci_d1);
                        cb.patchRel32Here(ci_d2);
                    }
                    emitPinnedLoopStoreGpr(cb, plan, s16.dst, R_RAX);
                    if (s16.extra == 0) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                }
            },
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
            regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS, regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS => {
                const is_imm = ins.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS;
                const is_u32 = ((s16.extra >> 30) & 1) != 0;
                const is_gt = ((s16.extra >> 31) & 1) != 0;
                const is_eq = ((s16.extra >> 14) & 1) != 0;
                const has_fuel = ((s16.extra >> 15) & 1) != 0;
                const step_i32: i32 = @as(i16, @bitCast(s16.b));
                const idx_r = if (plan.getGpr(s16.dst)) |gd| gd.phys else sc0;
                if (plan.getGpr(s16.dst) == null) cb.loadR32(idx_r, R_VALS, @as(i32, s16.dst) * 8);
                cb.aluR32Imm(0, idx_r, step_i32);
                if (plan.getGpr(s16.dst)) |_| plan.markDirtyGpr(s16.dst) else cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, idx_r);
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
                const tgt_pc: usize = @intCast(s16.imm32);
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
