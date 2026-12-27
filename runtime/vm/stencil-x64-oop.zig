// SPDX-License-Identifier: MIT
//! x86-64 Stencil 2.0 OOP, call, vtable PIC, sidecar, vector, and array emitters.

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

pub fn emitCallIntraSite(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    target_idx_opt: ?u32,
    arg_base: u16,
    argc: u16,
    dst: u16,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !void {
    if (target_idx_opt) |tidx| {
        cb.storeImm32_32(R_FS, OFF_FS_CALLEE_IDX, tidx);
    } else {
        cb.storeR32(R_FS, OFF_FS_CALLEE_IDX, R_RAX);
    }
    cb.storeImm16(R_FS, OFF_FS_ARG_BASE, arg_base);
    cb.storeImm16(R_FS, OFF_FS_ARGC, argc);
    cb.storeImm16(R_FS, OFF_FS_DST, dst);
    cb.storeImm32_64(R_FS, OFF_FS_BLK_START, bs);
    cb.storeImm32_64(R_FS, OFF_FS_BLK_COST, bc_cost);
    cb.movImm32z(R_R8, @intCast(pc));
    const ret_fix = try cb.emitMovImm64SelfFixup(alloc, R_R9);
    const jpo = cb.jmpRel32();
    const rel: i64 = @as(i64, cb.thunk_call_intra) - (@as(i64, jpo) + 4);
    std.mem.writeInt(i32, cb.buf[jpo..][0..4], @intCast(rel), .little);
    cb.self_fixups.items[ret_fix].exact_off = @intCast(cb.pos);
}


pub fn emitOopOrHeapInst(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    epoch: u64,
    hook_info: HotHookCheckInfo,
    fn_idx: u32,
    func: *const bc.VerifiedFunction,
    pc: usize,
    bs: u16,
    bc_cost: u16,
    ins: Inst8,
    fn_eligible: []const bool,
    bcache: *BlockCache,
) !bool {
    const blocks = func.predecoded.fused_blocks;
    const da: i32 = @as(i32, ins.a) * 8;
    const db: i32 = @as(i32, ins.b) * 8;
    const ddst: i32 = @as(i32, ins.dst) * 8;
    const opc = ins.op;
    switch (opc) {
        // CompactObj8 inline nursery bump + young-list append + field get/set
        regtypes.OP_NEW_COMPACT8_FAST => {
            const desc = &mod.compact_descs[@intCast(ins.imm32)];
            const ab: i32 = @intCast(desc.alloc_bytes);
            if (ab <= 248 and ab >= 16) {
                cb.loadR64(R_RAX, R_FS, OFF_FS_NURSERY_CUR);
                cb.leaR64(R_R9, R_RAX, ab);
                cb.cmpR64Mem(R_R9, R_FS, OFF_FS_EFF_NURSERY_LIMIT);
                try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .alloc_compact_slow);
                cb.movImm64(R_R10, desc.header_word);
                cb.storeR64(R_RAX, 0, R_R10);
                cb.xorR32R32(R_R10, R_R10);
                if (ab <= 64) {
                    var off: i32 = 8;
                    while (off < ab) : (off += 8) {
                        cb.storeR64(R_RAX, off, R_R10);
                    }
                } else {
                    cb.leaR64(R_R11, R_RAX, 8);
                    const lp_top = cb.pos;
                    cb.storeR64(R_R11, 0, R_R10);
                    cb.aluR64Imm(0, R_R11, 8);
                    cb.cmpR64R64(R_R11, R_R9);
                    cb.b(0x72); // jb rel8
                    const rel8: i8 = @intCast(@as(isize, @intCast(lp_top)) - @as(isize, @intCast(cb.pos + 1)));
                    cb.b(@bitCast(rel8));
                }
                cb.storeR64(R_FS, OFF_FS_NURSERY_CUR, R_R9);
                cb.loadR64(R_R9, R_FS, OFF_FS_YOUNG_PTR);
                cb.loadR64(R_R10, R_FS, OFF_FS_YOUNG_LEN);
                cb.storeIdxR64(R_R9, R_R10, R_RAX);
                cb.aluR64Imm(0, R_R10, 1);
                cb.storeR64(R_FS, OFF_FS_YOUNG_LEN, R_R10);
                cb.loadR32(R_R10, R_FS, OFF_FS_FAST_ALLOC_COUNT);
                cb.aluR32Imm(0, R_R10, 1);
                cb.storeR32(R_FS, OFF_FS_FAST_ALLOC_COUNT, R_R10);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.ref));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .alloc_compact_slow);
            return true;
        },
        regtypes.OP_FIELD_GET_COMPACT_SCALAR => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            const skip_tag = (imm_u & (1 << 23)) != 0;
            if (bcache.checkOrRecordCompact(ins.a, tid_and_shape)) {
                cb.loadR64(R_R10, R_VALS, da);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_get_miss);
                try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_get_miss);
            }
            cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
            cb.storeR64(R_VALS, ddst, R_RAX);
            if (!skip_tag) {
                cb.storeImm8(R_TAGS, @intCast(ins.dst), tag_byte);
            }
            return false;
        },
        regtypes.OP_FIELD_GET_COMPACT_REF => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            if (bcache.checkOrRecordCompact(ins.a, tid_and_shape)) {
                cb.loadR64(R_R10, R_VALS, da);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_get_miss);
                try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_get_miss);
            }
            cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.movImm32z(R_R9, tag_byte);
            cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
            cb.testR64R64(R_RAX, R_RAX);
            cb.cmovccR32R32(0x44, R_R9, R_R11); // cmove
            cb.storeU8(R_TAGS, @intCast(ins.dst), R_R9);
            return false;
        },
        regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            if (bcache.checkOrRecordCompact(ins.a, tid_and_shape)) {
                cb.loadR64(R_R10, R_VALS, da);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_set_miss);
                try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_set_miss);
            }
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.dst), tag_byte);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
            if (tag_byte == @intFromEnum(ValTag.f64)) {
                cb.sseSdMem(0x10, 0, R_VALS, ddst);
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x2E);
                cb.b(0xC0); // ucomisd %xmm0, %xmm0
                const not_nan = cb.jccRel32(0x8B); // jnp
                cb.movImm64(R_RAX, types.CANON_NAN_F64);
                const nan_done = cb.jmpRel32();
                cb.patchRel32Here(not_nan);
                cb.loadR64(R_RAX, R_VALS, ddst);
                cb.patchRel32Here(nan_done);
            } else if (tag_byte == @intFromEnum(ValTag.f32)) {
                cb.sseSsMem(0x10, 0, R_VALS, ddst);
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                const not_nan = cb.jccRel32(0x8B); // jnp
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                const nan_done = cb.jmpRel32();
                cb.patchRel32Here(not_nan);
                cb.loadR32(R_RAX, R_VALS, ddst);
                cb.patchRel32Here(nan_done);
            } else if (tag_byte == @intFromEnum(ValTag.i32) or tag_byte == @intFromEnum(ValTag.u32)) {
                cb.loadR32(R_RAX, R_VALS, ddst);
            } else {
                cb.loadR64(R_RAX, R_VALS, ddst);
            }
            cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_RAX);
            return false;
        },
        regtypes.OP_FIELD_SET_COMPACT_REF => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            if (bcache.checkOrRecordCompact(ins.a, tid_and_shape)) {
                cb.loadR64(R_R10, R_VALS, da);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_set_miss);
                try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_set_miss);
            }
            // child_tag == null or child_tag == fm.static_tag
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
            const is_null_off = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, tag_byte);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
            cb.loadR64(R_R11, R_VALS, ddst);
            const have_child_off = cb.jmpRel32();
            cb.patchRel32Here(is_null_off);
            cb.xorR32R32(R_R11, R_R11);
            cb.patchRel32Here(have_child_off);
            // Write barrier check: (flags & 0x01) == 0 && !major_marking_active
            cb.testMem8Imm8(R_R10, 2, 0x01);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
            cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
            cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_R11);
            return false;
        },
        @intFromEnum(Op.mark_init) => {
            // On CompactObj8, mark_init is a no-op; on GcObject, exit to dispatch bridge.
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.aluR32Imm(7, R_RAX, 15);
            const not_ref1 = cb.jccRel32(CC_A);
            cb.movImm32z(R_R9, 0xC3E0);
            cb.btR32R32(R_R9, R_RAX);
            const not_ref2 = cb.jccRel32(CC_AE);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            const is_null = cb.jccRel32(CC_E);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(not_ref1);
            cb.patchRel32Here(not_ref2);
            cb.patchRel32Here(is_null);
            return false;
        },
        // Monomorphic Arrays (`i32[]`, `f64[]`, `bool[]`, packed ref `[]`)
        regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS, regtypes.OP_ARRAY_GET_PACKED_REF_IC => {
            const want_kind: u32 = switch (opc) {
                regtypes.OP_ARRAY_GET_I32_IC_SS => 6,
                regtypes.OP_ARRAY_GET_F64_IC_SS => 11,
                regtypes.OP_ARRAY_GET_BOOL_IC_SS => 3,
                else => 12,
            };
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, @intCast(want_kind));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR32Mem(R_R9, R_R10, OFF_OBJ_AUX_U32);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            if (opc == regtypes.OP_ARRAY_GET_PACKED_REF_IC) {
                cb.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
                cb.loadIdxR64(R_RAX, R_R10, R_R9);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.movImm32z(R_R9, @intFromEnum(ValTag.ref));
                cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
                cb.testR64R64(R_RAX, R_RAX);
                cb.cmovccR32R32(0x44, R_R9, R_R11);
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_R9);
            } else {
                cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                switch (opc) {
                    regtypes.OP_ARRAY_GET_I32_IC_SS => {
                        cb.loadIdxR32(R_RAX, R_R10, R_R9);
                        cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    regtypes.OP_ARRAY_GET_F64_IC_SS => {
                        cb.loadIdxR64(R_RAX, R_R10, R_R9);
                        cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    },
                    else => {
                        cb.loadIdxU8z(R_R9, R_R10, R_R9);
                        cb.xorR32R32(R_RAX, R_RAX);
                        cb.testR32R32(R_R9, R_R9);
                        cb.setccR8(0x95, R_RAX); // setne
                        cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                    },
                }
            }
            return false;
        },
        regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS => {
            const want_kind: u32 = switch (opc) {
                regtypes.OP_ARRAY_SET_I32_IC_SS => 6,
                regtypes.OP_ARRAY_SET_F64_IC_SS => 11,
                else => 3,
            };
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, @intCast(want_kind));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR32Mem(R_R9, R_R10, OFF_OBJ_AUX_U32);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
            switch (opc) {
                regtypes.OP_ARRAY_SET_I32_IC_SS => {
                    cb.loadR32(R_RAX, R_VALS, ddst);
                    cb.storeIdxR32(R_R10, R_R9, R_RAX);
                },
                regtypes.OP_ARRAY_SET_F64_IC_SS => {
                    cb.loadR64(R_RAX, R_VALS, ddst);
                    cb.canonF64RaxToMem(R_R10, R_R9);
                },
                else => {
                    cb.loadR64(R_R11, R_VALS, ddst);
                    cb.xorR32R32(R_RAX, R_RAX);
                    cb.testR64R64(R_R11, R_R11);
                    cb.setccR8(0x95, R_RAX);
                    cb.storeIdxU8(R_R10, R_R9, R_RAX);
                },
            }
            return false;
        },
        @intFromEnum(Op.super_field_get_ic_arith) => {
            const s16 = func.predecoded.fused_stream[pc];
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
            const lhs_is_field = ((s16.extra >> 16) & 1) != 0;
            const has_imm = ((s16.extra >> 24) & 1) != 0;
            const is_f64 = (ak == .add_f64 or ak == .sub_f64 or ak == .mul_f64);
            const is_i32 = (ak == .add_i32 or ak == .sub_i32 or ak == .mul_i32);
            const want_tag: ValTag = if (is_f64) .f64 else .i32;
            const fidx: usize = @intCast(s16.imm32);
            var matched_descs: usize = 0;
            var sole_tid_sh: u32 = 0;
            var sole_off: i32 = 0;
            for (mod.compact_descs) |d| {
                if (fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == want_tag) {
                    matched_descs += 1;
                    sole_tid_sh = @truncate(d.header_word & 0xFF00_FFFF);
                    sole_off = @as(i32, d.fields[fidx].word_offset) * 8;
                }
            }
            if ((!is_f64 and !is_i32) or (has_imm and is_f64) or matched_descs == 0) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                return true;
            }
            if (!has_imm) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(want_tag));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            }
            if (matched_descs == 1 and s16.a < 256) {
                if (bcache.checkOrRecordCompact(@intCast(s16.a), sole_tid_sh)) {
                    cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                } else {
                    try cb.emitCheckManagedRefTagSafe(alloc, @intCast(s16.a), pc, bs, bc_cost, .dispatch_bridge);
                    try cb.emitCheckCompactHeader(alloc, @intCast(s16.a), sole_tid_sh, pc, bs, bc_cost, .dispatch_bridge);
                }
                if (is_f64) cb.sseSdMem(0x10, 0, R_R10, sole_off) else cb.loadR32(R_RAX, R_R10, sole_off);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, @intCast(s16.a), pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .dispatch_bridge);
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
                        if (is_f64) cb.sseSdMem(0x10, 0, R_R10, off_b) else cb.loadR32(R_RAX, R_R10, off_b);
                        if (done_len < done_jmps.len) {
                            done_jmps[done_len] = cb.jmpRel32();
                            done_len += 1;
                        }
                        cb.patchRel32Here(miss);
                    }
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                for (done_jmps[0..done_len]) |dj| cb.patchRel32Here(dj);
            }
            if (is_f64) {
                const opb: u8 = if (ak == .add_f64) 0x58 else if (ak == .sub_f64) 0x5C else 0x59;
                if (lhs_is_field) {
                    cb.sseSdMem(opb, 0, R_VALS, @as(i32, s16.b) * 8);
                    cb.canonF64Xmm0AndStore(@as(i32, s16.dst) * 8);
                } else {
                    cb.sseSdMem(0x10, 1, R_VALS, @as(i32, s16.b) * 8);
                    cb.sseSdRR(opb, 1, 0);
                    cb.canonF64XmmInPlace(1);
                    cb.sseSdStore(R_VALS, @as(i32, s16.dst) * 8, 1);
                }
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
            } else {
                const oimm: i32 = @as(i16, @bitCast(s16.b));
                if (has_imm) {
                    if (lhs_is_field) {
                        if (ak == .add_i32) cb.aluR32Imm(0, R_RAX, oimm) else if (ak == .sub_i32) cb.aluR32Imm(5, R_RAX, oimm) else cb.imulR32Imm(R_RAX, oimm);
                    } else {
                        cb.movImm32z(R_R9, @bitCast(oimm));
                        if (ak == .add_i32) cb.addR32RR(R_R9, R_RAX) else if (ak == .sub_i32) cb.subR32R32(R_R9, R_RAX) else cb.imulR32RR(R_R9, R_RAX);
                        cb.movR32R32(R_RAX, R_R9);
                    }
                } else if (lhs_is_field) {
                    if (ak == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, s16.b) * 8) else if (ak == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, s16.b) * 8) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                } else {
                    cb.loadR32(R_R9, R_VALS, @as(i32, s16.b) * 8);
                    if (ak == .add_i32) cb.addR32RR(R_R9, R_RAX) else if (ak == .sub_i32) cb.subR32R32(R_R9, R_RAX) else cb.imulR32RR(R_R9, R_RAX);
                    cb.movR32R32(R_RAX, R_R9);
                }
                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            }
            return false;
        },
        @intFromEnum(Op.super_field_inc_ic) => {
            const s16 = func.predecoded.fused_stream[pc];
            const has_imm = ((s16.extra >> 24) & 1) != 0;
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 16) & 0xFF)));
            const is_i32 = (ak == .add_i32 or ak == .sub_i32 or ak == .mul_i32);
            const fidx: usize = @intCast(s16.imm32);
            var matched_descs: usize = 0;
            var sole_tid_sh: u32 = 0;
            var sole_off: i32 = 0;
            for (mod.compact_descs) |d| {
                if (fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == .i32) {
                    matched_descs += 1;
                    sole_tid_sh = @truncate(d.header_word & 0xFF00_FFFF);
                    sole_off = @as(i32, d.fields[fidx].word_offset) * 8;
                }
            }
            if (!is_i32 or matched_descs != 1 or s16.a >= 256) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                return true;
            }
            if (!has_imm) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.i32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            }
            if (bcache.checkOrRecordCompact(@intCast(s16.a), sole_tid_sh)) {
                cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, @intCast(s16.a), pc, bs, bc_cost, .dispatch_bridge);
                try cb.emitCheckCompactHeader(alloc, @intCast(s16.a), sole_tid_sh, pc, bs, bc_cost, .dispatch_bridge);
            }
            cb.loadR32(R_RAX, R_R10, sole_off);
            if (has_imm) {
                const oimm: i32 = @as(i16, @bitCast(s16.b));
                if (ak == .add_i32) cb.aluR32Imm(0, R_RAX, oimm) else if (ak == .sub_i32) cb.aluR32Imm(5, R_RAX, oimm) else cb.imulR32Imm(R_RAX, oimm);
            } else {
                if (ak == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, s16.b) * 8) else if (ak == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, s16.b) * 8) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
            }
            cb.storeR64(R_R10, sole_off, R_RAX);
            if (s16.dst != 0xFFFF) {
                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            }
            return false;
        },
        regtypes.OP_CALL_INTRA_SCALAR_FAST => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
            if (target_idx < mod.functions.len and fn_eligible[target_idx]) {
                try emitCallIntraSite(cb, alloc, target_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .call_intra_fast);
            return true;
        },
        @intFromEnum(Op.ret) => {
            cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
            cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
            cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
            if (ins.a == NO_REG8) {
                cb.xorR32R32(R_RAX, R_RAX);
                cb.storeR64(R_FS, OFF_FS_RET_RAW, R_RAX);
                cb.storeImm8(R_FS, OFF_FS_RET_TAG, @intFromEnum(ValTag.@"undefined"));
            } else {
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_FS, OFF_FS_RET_RAW, R_RAX);
                cb.loadU8z(R_R9, R_TAGS, @intCast(ins.a));
                cb.storeU8(R_FS, OFF_FS_RET_TAG, R_R9);
            }
            cb.storeImm32_64(R_FS, OFF_FS_BLK_START, bs);
            cb.storeImm32_64(R_FS, OFF_FS_BLK_COST, bc_cost);
            cb.movImm32z(R_RDX, @intCast(pc));
            const jpo = cb.jmpRel32();
            const rel: i64 = @as(i64, cb.thunk_ret_intra) - (@as(i64, jpo) + 4);
            std.mem.writeInt(i32, cb.buf[jpo..][0..4], @intCast(rel), .little);
            return true;
        },
        regtypes.OP_ARRAY_SWAP_I32_IC => {
            if (ins.imm32 == 1) {
                try cb.emitScratchLookup(alloc, ins.a, pc, bs, bc_cost);
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .deopt_mid);
                cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const k1 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const k2 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.patchRel32Here(k1);
                cb.patchRel32Here(k2);
                cb.loadR32(R_R9, R_VALS, db);
                cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR32(R_R11, R_VALS, ddst);
                cb.cmpR32Mem(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                cb.loadIdxR32(R_RAX, R_R10, R_R9);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                cb.loadIdxR32(R_RAX, R_R10, R_R11);
                cb.storeIdxR32(R_R10, R_R9, R_RAX);
                cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0); // movd %xmm0, %eax
                cb.storeIdxR32(R_R10, R_R11, R_RAX);
                return false;
            }
            if (ins.imm32 == 0 or ins.imm32 == 2 or ins.imm32 == 3) {
                // Verify index tags are i32 or u32
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const ti_ok = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.patchRel32Here(ti_ok);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const tj_ok = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.patchRel32Here(tj_ok);
                // Verify GcArray header
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .deopt_mid);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                // Bounds check indices
                cb.loadR32(R_R9, R_VALS, db);
                cb.cmpR32Mem(R_R9, R_R10, OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR32(R_R11, R_VALS, ddst);
                cb.cmpR32Mem(R_R11, R_R10, OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                if (ins.imm32 == 0) {
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 6);
                    const k6 = cb.jccRel32(CC_E);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 7);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                    cb.patchRel32Here(k6);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR32(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR32(R_RAX, R_R10, R_R11);
                    cb.storeIdxR32(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR32(R_R10, R_R11, R_RAX);
                    return false;
                } else if (ins.imm32 == 2) {
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 11);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR64(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR64(R_RAX, R_R10, R_R11);
                    cb.storeIdxR64(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR64(R_R10, R_R11, R_RAX);
                    return false;
                } else {
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 11);
                    const is_f64 = cb.jccRel32(CC_E);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 6);
                    const k6 = cb.jccRel32(CC_E);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 7);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                    cb.patchRel32Here(k6);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR32(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR32(R_RAX, R_R10, R_R11);
                    cb.storeIdxR32(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR32(R_R10, R_R11, R_RAX);
                    const sw_done = cb.jmpRel32();
                    cb.patchRel32Here(is_f64);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR64(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR64(R_RAX, R_R10, R_R11);
                    cb.storeIdxR64(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR64(R_R10, R_R11, R_RAX);
                    cb.patchRel32Here(sw_done);
                    return false;
                }
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.guard_fn_id) => {
            if (ins.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched)) {
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_CODE_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            if (ins.b == @intFromEnum(bc.GuardFnMode.vtable_type_id)) {
                const want_tid: u32 = @bitCast(ins.imm32);
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_CODE_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.movImm32z(R_R9, 0xC3E0);
                cb.btR32R32(R_R9, R_RAX);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                const not_c8 = cb.jccRel32(CC_B);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFFFF);
                const cmp_tid = cb.jmpRel32();
                cb.patchRel32Here(not_c8);
                cb.cmpMem32Imm32(R_R10, 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_RAX, R_R10, OFF_OBJ_TYPE_ID);
                cb.patchRel32Here(cmp_tid);
                cb.movImm32z(R_R9, want_tid);
                cb.cmpR64R64(R_RAX, R_R9);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            if (ins.b == @intFromEnum(bc.GuardFnMode.val_tag)) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @truncate(@as(u32, @bitCast(ins.imm32))));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_hot) => {
            const s16 = func.predecoded.fused_stream[pc];
            if (s16.imm32 >= 0 and @as(u32, @intCast(s16.imm32)) < mod.functions.len and fn_eligible[@intCast(s16.imm32)]) {
                try emitCallIntraSite(cb, alloc, @intCast(s16.imm32), s16.a, s16.b, s16.dst, pc, bs, bc_cost);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method) => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
            if (target_idx < mod.functions.len and fn_eligible[target_idx]) {
                try emitCallIntraSite(cb, alloc, target_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_vtable) => {
            if (ins.imm32 >= 0) {
                const ic_idx: u32 = @intCast(ins.imm32);
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, @intFromPtr(mod));
                cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, epoch);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_HOT_PATCHES, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm32z(R_RAX, ic_idx);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CF_VT_ICS_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R11, R_R10, OFF_VM_CF_VT_ICS);
                if (ic_idx != 0) {
                    cb.imulR64Imm(R_RAX, R_RAX, @sizeOf(call_frames_mod.VtableCallSiteIc));
                    cb.addR64R64(R_R11, R_RAX);
                }
                // Check managed ref tag + non-null receiver
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                // Extract type_id: CompactObj8 (hi32 >= 0xC000_0000) or full GcObject (bit63 == 0)
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                const is_c8 = cb.jccRel32(CC_AE);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R9, R_R10, OFF_OBJ_TYPE_ID);
                const have_tid = cb.jmpRel32();
                cb.patchRel32Here(is_c8);
                cb.loadU16z(R_R9, R_R10, 0);
                cb.patchRel32Here(have_tid);
                // 8-way polymorphic IC lookup (epoch == 1, slot 0 + alt_type_ids[0..alt_count]).
                cb.cmpMem64Imm32(R_R11, OFF_VT_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpR64Mem(R_R9, R_R11, OFF_VT_EXP_TID);
                const slot0_miss = cb.jccRel32(CC_NE);
                cb.loadR32(R_RAX, R_R11, OFF_VT_FN_IDX);
                cb.aluR32Imm(7, R_RAX, -1); // 0xFFFF_FFFF
                const slot0_hit = cb.jccRel32(CC_NE);
                cb.patchRel32Here(slot0_miss);
                cb.loadU8z(R_R10, R_R11, OFF_VT_ALT_COUNT);
                cb.testR32R32(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.aluR32Imm(7, R_R10, 7);
                try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
                var alt_hits: [7]u32 = undefined;
                inline for (0..7) |ak| {
                    cb.cmpR64Mem(R_R9, R_R11, OFF_VT_ALT_TIDS + @as(i32, ak) * 8);
                    const ak_ne = cb.jccRel32(CC_NE);
                    cb.loadR32(R_RAX, R_R11, OFF_VT_ALT_FN_IDXS + @as(i32, ak) * 4);
                    cb.aluR32Imm(7, R_RAX, -1);
                    alt_hits[ak] = cb.jccRel32(CC_NE);
                    cb.patchRel32Here(ak_ne);
                    if (ak < 6) {
                        cb.aluR32Imm(7, R_R10, @intCast(ak + 1));
                        try cb.emitColdJcc(alloc, CC_BE, pc, bs, bc_cost, .dispatch_bridge);
                    }
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                cb.patchRel32Here(slot0_hit);
                inline for (0..7) |ak| cb.patchRel32Here(alt_hits[ak]);
                try emitCallIntraSite(cb, alloc, null, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        regtypes.OP_WARM_PURE_SIDECAR => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (s16.op) {
                @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(a_i);
                    cb.loadU8z(R_R9, R_TAGS, @intCast(s16.b));
                    cb.cmpR32R32(R_RAX, R_R9);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    const opb: u8 = if (s16.op == @intFromEnum(Op.bit_and)) 0x23 else if (s16.op == @intFromEnum(Op.bit_or)) 0x0B else 0x33;
                    cb.aluR32Mem(opb, R_RAX, R_VALS, sb);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const sa_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(sa_i);
                    cb.loadU8z(R_R9, R_TAGS, @intCast(s16.b));
                    cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.i32));
                    const sb_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(sb_i);
                    const lim: i32 = if (s16.imm32 > 0) s16.imm32 else 32;
                    cb.loadR32(R_R9, R_VALS, sb);
                    cb.aluR32Imm(7, R_R9, lim);
                    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .trap_shift);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.movR32R32(R_CL_SCRATCH, R_R9);
                    const ext: u8 = if (s16.op == @intFromEnum(Op.shl_i32)) 4 else if (s16.op == @intFromEnum(Op.shr_i32)) 7 else 5;
                    cb.shiftR32Cl(ext, R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.bit_not) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(a_i);
                    cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.b(0xF7); cb.b(0xD0); // not %eax
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.int_wrap) => {
                    switch (s16.imm32) {
                        8, -8, 16, -16, 32, -32 => {},
                        else => {
                            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                            return true;
                        },
                    }
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const iw_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(iw_i);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    switch (s16.imm32) {
                        8 => { cb.b(0x0F); cb.b(0xBE); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                        -8 => { cb.andR32Imm32(R_RAX, 0xFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                        16 => { cb.b(0x0F); cb.b(0xBF); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                        -16 => { cb.andR32Imm32(R_RAX, 0xFFFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                        -32 => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)),
                        else => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)),
                    }
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.math_binary) => {
                    if (@as(u32, @bitCast(s16.imm32)) != @intFromEnum(bc.MathBinaryOp.imul)) {
                        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                        return true;
                    }
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.imulR32Mem(R_RAX, R_VALS, sb);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    const rev = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.le_f32));
                    const strict = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.gt_f32));
                    const lhs_d = if (rev) sb else sa;
                    const rhs_d = if (rev) sa else sb;
                    cb.sseSsMem(0x10, 0, R_VALS, lhs_d);
                    cb.xorR32R32(R_RAX, R_RAX);
                    cb.ucomissMem(0, R_VALS, rhs_d);
                    // On x86 ucomiss, NaN sets CF=1,PF=1,ZF=1 so seta (0x97) / setae (0x93) return false for NaN!
                    cb.setccR8(if (strict) 0x97 else 0x93, R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    return false;
                },
                else => {
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
            }
        },
        regtypes.OP_COLD_SIDECAR => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (s16.op) {
                @intFromEnum(Op.neg_i32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.negR32(R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.neg_f32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.aluR32Imm(6, R_RAX, @bitCast(@as(u32, 0x8000_0000)));
                    cb.movdXmmFromGpr(0, R_RAX);
                    cb.canonF32Xmm0AndStore(sdst);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                    return false;
                },
                @intFromEnum(Op.div_i32), @intFromEnum(Op.rem_i32) => {
                    const is_rem = (s16.op == @intFromEnum(Op.rem_i32));
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_R9, R_VALS, sb);
                    cb.testR32R32(R_R9, R_R9);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.aluR32Imm(7, R_RAX, -2147483648);
                    const not_min = cb.jccRel32(CC_NE);
                    cb.aluR32Imm(7, R_R9, -1);
                    const not_m1 = cb.jccRel32(CC_NE);
                    if (is_rem) cb.xorR32R32(R_RAX, R_RAX);
                    const min_done = cb.jmpRel32();
                    cb.patchRel32Here(not_min);
                    cb.patchRel32Here(not_m1);
                    cb.b(0x99); // cdq
                    cb.idivR32(R_R9);
                    if (is_rem) cb.movR32R32(R_RAX, R_RDX);
                    cb.patchRel32Here(min_done);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.super_arith2) => {
                    const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
                    const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 4) & 0xF)));
                    const lhs_is_t0 = ((s16.extra >> 8) & 1) != 0;
                    const both_t0 = ((s16.extra >> 9) & 1) != 0;
                    const is_f64_0 = (ak0 == .add_f64 or ak0 == .sub_f64 or ak0 == .mul_f64);
                    const is_f64_1 = (ak1 == .add_f64 or ak1 == .sub_f64 or ak1 == .mul_f64);
                    if (is_f64_0 and is_f64_1) {
                        const sz: i32 = @as(i32, @intCast(s16.imm32)) * 8;
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        if (!both_t0) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(s16.imm32), @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        }
                        cb.sseSdMem(0x10, 0, R_VALS, sa);
                        cb.emitSseArithStepF64(ak0, 0, sb);
                        if (both_t0) {
                            cb.emitSseArithStepF64RR(ak1, 0, 0);
                        } else if (lhs_is_t0) {
                            cb.emitSseArithStepF64(ak1, 0, sz);
                        } else {
                            cb.sseSdMem(0x10, 1, R_VALS, sz);
                            cb.emitSseArithStepF64RR(ak1, 1, 0);
                            cb.sseSdRR(0x10, 0, 1);
                        }
                        cb.canonF64Xmm0AndStore(sdst);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                        return false;
                    }
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
                @intFromEnum(Op.super_br_if_cmp_i32) => {
                    const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
                    const invert = ((s16.extra >> 8) & 1) != 0;
                    if (s16.dst == 0xFFFF and (kind == .eq_strict or kind == .ne_strict)) {
                        const want_eq = (kind == .eq_strict) != invert;
                        cb.loadU8z(R_R10, R_TAGS, @intCast(s16.a));
                        cb.loadU8z(R_R11, R_TAGS, @intCast(s16.b));
                        cb.cmpR32R32(R_R10, R_R11);
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.@"null"));
                        const is_nu = cb.jccRel32(CC_BE);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.bool));
                        const is_i32_a = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.i32));
                        const is_i32_b = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        cb.patchRel32Here(is_i32_a);
                        cb.patchRel32Here(is_i32_b);
                        cb.loadR32(R_R9, R_VALS, sa);
                        cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
                        const take_cmp = cb.jccRel32(if (want_eq) CC_E else CC_NE);
                        const ft1 = cb.jmpRel32();
                        cb.patchRel32Here(is_nu);
                        const take_nu = if (want_eq) cb.jmpRel32() else 0;
                        cb.patchRel32Here(ft1);
                        // Fallthrough -> pc + 1
                        const next_pc = pc + 1;
                        cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                        cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
                        cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
                        cb.aluR64Imm(0, R_RAX, @intCast(blocks[next_pc].phys_cost));
                        cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
                        try cb.emitDeoptTgtJcc(alloc, CC_A, pc, bs, bc_cost, next_pc);
                        const ft_end = cb.jmpRel32();
                        cb.patchRel32Here(take_cmp);
                        if (want_eq) cb.patchRel32Here(take_nu);
                        try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, @intCast(s16.imm32));
                        cb.patchRel32Here(ft_end);
                        return true;
                    }
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
                @intFromEnum(Op.bit_not) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(a_i);
                    cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.b(0xF7); cb.b(0xD0); // not %eax
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.int_wrap) => {
                    switch (s16.imm32) {
                        8, -8, 16, -16, 32, -32 => {},
                        else => {
                            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                            return true;
                        },
                    }
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const iw_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(iw_i);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    switch (s16.imm32) {
                        8 => { cb.b(0x0F); cb.b(0xBE); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                        -8 => { cb.andR32Imm32(R_RAX, 0xFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                        16 => { cb.b(0x0F); cb.b(0xBF); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                        -16 => { cb.andR32Imm32(R_RAX, 0xFFFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                        -32 => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)),
                        else => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)),
                    }
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.math_binary) => {
                    if (@as(u32, @bitCast(s16.imm32)) != @intFromEnum(bc.MathBinaryOp.imul)) {
                        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                        return true;
                    }
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.imulR32Mem(R_RAX, R_VALS, sb);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    const rev = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.le_f32));
                    const strict = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.gt_f32));
                    const lhs_d = if (rev) sb else sa;
                    const rhs_d = if (rev) sa else sb;
                    cb.sseSsMem(0x10, 0, R_VALS, lhs_d);
                    cb.xorR32R32(R_RAX, R_RAX);
                    cb.ucomissMem(0, R_VALS, rhs_d);
                    // On x86 ucomiss, NaN sets CF=1,PF=1,ZF=1 so seta (0x97) / setae (0x93) return false for NaN!
                    cb.setccR8(if (strict) 0x97 else 0x93, R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    return false;
                },
                else => {
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
            }
        },
        @intFromEnum(Op.vec_field_get) => {
            const imm_u: u32 = @bitCast(ins.imm32);
            if ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) != 0 and ins.b <= 3) {
                const vkind: u8 = @truncate(imm_u);
                const av: i32 = @intCast((imm_u >> 8) & 0xFF);
                const exp_tag: u8 = 17 + vkind;
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), exp_tag);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
                cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                cb.sseSsMem(0x10, 0, R_R10, av * 16 + @as(i32, ins.b) * 4);
                // Canonicalize NaN -> 0x7fc00000 and zero-extend into 64-bit `vals[dst]`.
                cb.b(0x0F);
                cb.b(0x2E);
                cb.b(0xC0); // ucomiss %xmm0, %xmm0
                cb.b(0x7B);
                cb.b(0x07); // jnp +7
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.b(0xEB);
                cb.b(0x04); // jmp +4
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xC0); // movd %xmm0, %eax
                cb.storeR64(R_VALS, ddst, R_RAX);
                if ((imm_u & regtypes.VEC_FIELD_IMM_STATIC_DST) == 0) {
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                }
                return false;
            }
            if (imm_u == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b <= 1) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR32(R_RAX, R_VALS, da + @as(i32, ins.b) * 4);
                // Canonicalize NaN -> 0x7fc00000 and zero-extend into 64-bit `vals[dst]`.
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                cb.b(0x7B); cb.b(0x05); // jnp +5
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        @intFromEnum(Op.vec_op) => {
            const op_u: u32 = @bitCast(ins.imm32);
            const base_op: u8 = @truncate(op_u & 0xFF);
            const vkind: u8 = @truncate((op_u >> 8) & 0xFF);
            if ((op_u & regtypes.VEC_IMM_VREG_PACKED) != 0) {
                const extra = func.predecoded.fused_stream[pc].extra;
                const dv: u8 = @truncate(extra);
                const a0v: u8 = @truncate(extra >> 8);
                const a1v: u8 = @truncate(extra >> 16);
                if ((vkind == rt_mod.vec_math.VEC_KIND_VEC3F or vkind == rt_mod.vec_math.VEC_KIND_VEC4F) and
                    (base_op == rt_mod.vec_math.VEC_OP_ADD or base_op == rt_mod.vec_math.VEC_OP_SUB or base_op == rt_mod.vec_math.VEC_OP_MUL) and
                    ins.b >= 2 and dv != NO_REG8 and a0v != NO_REG8 and a1v != NO_REG8)
                {
                    const exp_tag: u8 = if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) @intFromEnum(ValTag.vec3f) else @intFromEnum(ValTag.vec4f);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), exp_tag);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), exp_tag);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                    cb.testMem64Imm32(R_VALS, (@as(i32, ins.a) + 1) * 8 + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                    // SSE2 packed addps/subps/mulps on 16B-aligned `fs.vregs` (zero FMA!)
                    cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                    // movaps xmm0, [r10 + a0v*16]
                    cb.rexOpt(0, 0, 0, R_R10, false);
                    cb.b(0x0F);
                    cb.b(0x28);
                    cb.modrmDisp(0, R_R10, @as(i32, a0v) * 16);
                    // addps/subps/mulps xmm0, [r10 + a1v*16]
                    const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                    cb.rexOpt(0, 0, 0, R_R10, false);
                    cb.b(0x0F);
                    cb.b(ps_op);
                    cb.modrmDisp(0, R_R10, @as(i32, a1v) * 16);
                    // Canonicalize NaN lanes -> 0x7fc00000: xmm1 = (xmm0 == xmm0) mask; blend
                    cb.b(0x0F); cb.b(0x28); cb.b(0xC8); // movaps xmm1, xmm0
                    cb.b(0x0F); cb.b(0xC2); cb.b(0xC8); cb.b(0x00); // cmpps xmm1, xmm0, 0 (EQ -> all-1s if ordered)
                    cb.b(0x0F); cb.b(0x54); cb.b(0xC1); // andps xmm0, xmm1
                    cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xD0); // movd xmm2, eax
                    cb.b(0x0F); cb.b(0xC6); cb.b(0xD2); cb.b(0x00); // shufps xmm2, xmm2, 0
                    cb.b(0x0F); cb.b(0x55); cb.b(0xCA); // andnps xmm1, xmm2
                    cb.b(0x0F); cb.b(0x56); cb.b(0xC1); // orps xmm0, xmm1
                    // movaps [r10 + dv*16], xmm0
                    cb.rexOpt(0, 0, 0, R_R10, false);
                    cb.b(0x0F);
                    cb.b(0x29);
                    cb.modrmDisp(0, R_R10, @as(i32, dv) * 16);
                    if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) {
                        cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0);
                    }
                    // vals[dst] = VREG_INLINE_BIT | (fs.cur_vreg_base + dv)
                    cb.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                    cb.rexOpt(1, R_R9, 0, R_RAX, true);
                    cb.b(0x09);
                    cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7)); // or rax, r9
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), exp_tag);
                    }
                    return false;
                } else if (base_op == rt_mod.vec_math.VEC_OP_VEC3F and ins.b >= 3 and dv != NO_REG8) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                    inline for (0..3) |lane| {
                        cb.loadR32(R_RAX, R_VALS, da + @as(i32, lane) * 8);
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                        cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                        cb.b(0x7B); cb.b(0x05); // jnp +5
                        cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                        cb.storeR32(R_R10, @as(i32, dv) * 16 + @as(i32, lane) * 4, R_RAX);
                    }
                    cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0);
                    cb.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                    cb.rexOpt(1, R_R9, 0, R_RAX, true);
                    cb.b(0x09);
                    cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7));
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec3f));
                    }
                    return false;
                } else if (base_op == rt_mod.vec_math.VEC_OP_VEC4F and ins.b >= 4 and dv != NO_REG8) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 3), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                    inline for (0..4) |lane| {
                        cb.loadR32(R_RAX, R_VALS, da + @as(i32, lane) * 8);
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                        cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                        cb.b(0x7B); cb.b(0x05); // jnp +5
                        cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                        cb.storeR32(R_R10, @as(i32, dv) * 16 + @as(i32, lane) * 4, R_RAX);
                    }
                    cb.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                    cb.rexOpt(1, R_R9, 0, R_RAX, true);
                    cb.b(0x09);
                    cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7));
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec4f));
                    }
                    return false;
                } else if (dv != NO_REG8 and (base_op == rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 or
                    base_op == rt_mod.vec_math.VEC_OP_MAT4_MUL or
                    base_op == rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 or
                    base_op == rt_mod.vec_math.VEC_OP_MAT4F_TRS))
                {
                    const a2v: u8 = @truncate(extra >> 24);
                    const Sse = struct {
                        fn loadPs(c: *StencilCodeBuf, xr: u8, base: u8, disp: i32) void {
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x28);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn storePs(c: *StencilCodeBuf, base: u8, disp: i32, xr: u8) void {
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x29);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn opPsMem(c: *StencilCodeBuf, op_b: u8, xr: u8, base: u8, disp: i32) void {
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(op_b);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn loadSs(c: *StencilCodeBuf, xr: u8, base: u8, disp: i32) void {
                            c.b(0xF3);
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x10);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn storeSs(c: *StencilCodeBuf, base: u8, disp: i32, xr: u8) void {
                            c.b(0xF3);
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x11);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn opSsMem(c: *StencilCodeBuf, op_b: u8, xr: u8, base: u8, disp: i32) void {
                            c.b(0xF3);
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(op_b);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn canonXmm0(c: *StencilCodeBuf) void {
                            c.ssePsRR(0x28, 1, 0); // movaps xmm1, xmm0
                            c.b(0x0F); c.b(0xC2); c.b(0xC8); c.b(0x00); // cmpps xmm1, xmm0, 0
                            c.ssePsRR(0x54, 0, 1); // andps xmm0, xmm1
                            c.movImm32z(R_RAX, types.CANON_NAN_F32);
                            c.b(0x66); c.b(0x0F); c.b(0x6E); c.b(0xD0); // movd xmm2, eax
                            c.shufPsRR(2, 2, 0x00);
                            c.ssePsRR(0x55, 1, 2); // andnps xmm1, xmm2
                            c.ssePsRR(0x56, 0, 1); // orps xmm0, xmm1
                        }
                        fn matColMulVec(c: *StencilCodeBuf, a0_off: i32, v_x: u8, out_disp: i32) void {
                            c.ssePsRR(0x28, 0, v_x);
                            c.shufPsRR(0, 0, 0x00);
                            opPsMem(c, 0x59, 0, R_R10, a0_off + 0);
                            c.ssePsRR(0x28, 1, v_x);
                            c.shufPsRR(1, 1, 0x55);
                            opPsMem(c, 0x59, 1, R_R10, a0_off + 16);
                            c.ssePsRR(0x58, 0, 1);
                            c.ssePsRR(0x28, 1, v_x);
                            c.shufPsRR(1, 1, 0xAA);
                            opPsMem(c, 0x59, 1, R_R10, a0_off + 32);
                            c.ssePsRR(0x28, 2, v_x);
                            c.shufPsRR(2, 2, 0xFF);
                            opPsMem(c, 0x59, 2, R_R10, a0_off + 48);
                            c.ssePsRR(0x58, 1, 2);
                            c.ssePsRR(0x58, 0, 1);
                            canonXmm0(c);
                            storePs(c, R_R10, out_disp, 0);
                        }
                        inline fn packDst(c: *StencilCodeBuf, d_v: u8, d_off: i32, dst_reg: u16, op_flags: u32, tag: ValTag) void {
                            c.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                            if (d_v != 0) c.aluR64Imm(0, R_RAX, d_v);
                            c.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                            c.rexOpt(1, R_R9, 0, R_RAX, true);
                            c.b(0x09);
                            c.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7));
                            c.storeR64(R_VALS, d_off, R_RAX);
                            if ((op_flags & regtypes.VEC_IMM_STATIC_DST) == 0) {
                                c.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(tag));
                            }
                        }
                    };
                    if (base_op == rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        (dv < a0v or @as(u16, dv) >= @as(u16, a0v) + 4))
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.mat4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        Sse.loadPs(cb, 4, R_R10, @as(i32, a1v) * 16);
                        Sse.matColMulVec(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16);
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .vec4f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_MAT4_MUL and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        (@as(u16, dv) + 4 <= a0v or dv >= @as(u16, a0v) + 4) and
                        (@as(u16, dv) + 4 <= a1v or dv >= @as(u16, a1v) + 4))
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.mat4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.mat4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        inline for (0..4) |col| {
                            Sse.loadPs(cb, 4, R_R10, @as(i32, a1v) * 16 + @as(i32, col) * 16);
                            Sse.matColMulVec(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16 + @as(i32, col) * 16);
                        }
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .mat4f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        dv != a0v and dv != a1v)
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.quatf));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec3f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        Sse.loadPs(cb, 4, R_R10, @as(i32, a0v) * 16); // xmm4 = q
                        Sse.loadPs(cb, 5, R_R10, @as(i32, a1v) * 16); // xmm5 = v
                        // q x v -> xmm0
                        cb.ssePsRR(0x28, 0, 4); cb.shufPsRR(0, 0, 0xC9);
                        cb.ssePsRR(0x28, 1, 5); cb.shufPsRR(1, 1, 0xD2);
                        cb.ssePsRR(0x59, 0, 1);
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xD2);
                        cb.ssePsRR(0x28, 3, 5); cb.shufPsRR(3, 3, 0xC9);
                        cb.ssePsRR(0x59, 2, 3);
                        cb.ssePsRR(0x5C, 0, 2);
                        // t = (q x v) * 2.0, saved to dst slot
                        cb.movImm32z(R_RAX, 0x4000_0000); // 2.0f
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xD8); // movd xmm3, eax
                        cb.shufPsRR(3, 3, 0x00);
                        cb.ssePsRR(0x59, 0, 3);
                        Sse.storePs(cb, R_R10, @as(i32, dv) * 16, 0);
                        // q x t -> xmm0 (xmm3 = t)
                        cb.ssePsRR(0x28, 3, 0);
                        cb.ssePsRR(0x28, 0, 4); cb.shufPsRR(0, 0, 0xC9);
                        cb.ssePsRR(0x28, 1, 3); cb.shufPsRR(1, 1, 0xD2);
                        cb.ssePsRR(0x59, 0, 1);
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xD2);
                        cb.ssePsRR(0x28, 1, 3); cb.shufPsRR(1, 1, 0xC9);
                        cb.ssePsRR(0x59, 2, 1);
                        cb.ssePsRR(0x5C, 0, 2);
                        // r = (v + t * q.w) + (q x t)
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xFF);
                        cb.ssePsRR(0x59, 3, 2);
                        cb.ssePsRR(0x58, 5, 3);
                        cb.ssePsRR(0x58, 0, 5);
                        Sse.canonXmm0(cb);
                        Sse.storePs(cb, R_R10, @as(i32, dv) * 16, 0);
                        cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0);
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .vec3f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_MAT4F_TRS and ins.b >= 3 and a0v != NO_REG8 and a1v != NO_REG8 and a2v != NO_REG8 and
                        (@as(u16, dv) + 4 <= a0v or @as(u16, dv) >= @as(u16, a0v) + 1) and
                        (@as(u16, dv) + 4 <= a1v or @as(u16, dv) >= @as(u16, a1v) + 1) and
                        (@as(u16, dv) + 4 <= a2v or @as(u16, dv) >= @as(u16, a2v) + 1))
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec3f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.quatf));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.vec3f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 20, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        const tb: i32 = @as(i32, a0v) * 16;
                        const qb: i32 = @as(i32, a1v) * 16;
                        const sb: i32 = @as(i32, a2v) * 16;
                        const db_v: i32 = @as(i32, dv) * 16;
                        // xmm4 = q, xmm5 = q + q (x2, y2, z2, w2)
                        Sse.loadPs(cb, 4, R_R10, qb);
                        cb.ssePsRR(0x28, 5, 4);
                        cb.ssePsRR(0x58, 5, 4);
                        // Store q*q2 temp products in [dv+0..64] temporarily? Better: compute directly into xmm0..3!
                        // Helper: mul2(xr, q_lane, q2_lane) = q[q_lane] * (q[q2_lane] + q[q2_lane])
                        const Trs = struct {
                            inline fn mul2(c: *StencilCodeBuf, xr: u8, qbase: i32, la: i32, lb: i32) void {
                                Sse.loadSs(c, xr, R_R10, qbase + lb * 4);
                                c.sseSsRR(0x58, xr, xr);
                                Sse.opSsMem(c, 0x59, xr, R_R10, qbase + la * 4);
                            }
                            inline fn oneSubSum(c: *StencilCodeBuf, qbase: i32, a0: i32, a1: i32, b0: i32, b1: i32) void {
                                // xmm0 = 1.0 - (q[a0]*q2[a1] + q[b0]*q2[b1])
                                mul2(c, 1, qbase, a0, a1);
                                mul2(c, 2, qbase, b0, b1);
                                c.sseSsRR(0x58, 1, 2);
                                c.movImm32z(R_RAX, 0x3F80_0000);
                                c.b(0x66); c.b(0x0F); c.b(0x6E); c.b(0xC0); // movd xmm0, eax
                                c.sseSsRR(0x5C, 0, 1);
                            }
                            inline fn sumOrSub(c: *StencilCodeBuf, qbase: i32, is_sub: bool, a0: i32, a1: i32, b0: i32, b1: i32) void {
                                mul2(c, 0, qbase, a0, a1);
                                mul2(c, 1, qbase, b0, b1);
                                c.sseSsRR(if (is_sub) 0x5C else 0x58, 0, 1);
                            }
                            inline fn scaleStore(c: *StencilCodeBuf, sbase: i32, slane: i32, ddisp: i32) void {
                                Sse.opSsMem(c, 0x59, 0, R_R10, sbase + slane * 4);
                                Sse.storeSs(c, R_R10, ddisp, 0);
                            }
                        };
                        // c0 = ((1-(yy+zz))*sx, (xy+wz)*sx, (xz-wy)*sx, 0)
                        Trs.oneSubSum(cb, qb, 1, 1, 2, 2); Trs.scaleStore(cb, sb, 0, db_v + 0);
                        Trs.sumOrSub(cb, qb, false, 0, 1, 3, 2); Trs.scaleStore(cb, sb, 0, db_v + 4);
                        Trs.sumOrSub(cb, qb, true, 0, 2, 3, 1); Trs.scaleStore(cb, sb, 0, db_v + 8);
                        cb.storeImm32_32(R_R10, db_v + 12, 0);
                        Sse.loadPs(cb, 0, R_R10, db_v + 0); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 0, 0);
                        // c1 = ((xy-wz)*sy, (1-(xx+zz))*sy, (yz+wx)*sy, 0)
                        Trs.sumOrSub(cb, qb, true, 0, 1, 3, 2); Trs.scaleStore(cb, sb, 1, db_v + 16);
                        Trs.oneSubSum(cb, qb, 0, 0, 2, 2); Trs.scaleStore(cb, sb, 1, db_v + 20);
                        Trs.sumOrSub(cb, qb, false, 1, 2, 3, 0); Trs.scaleStore(cb, sb, 1, db_v + 24);
                        cb.storeImm32_32(R_R10, db_v + 28, 0);
                        Sse.loadPs(cb, 0, R_R10, db_v + 16); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 16, 0);
                        // c2 = ((xz+wy)*sz, (yz-wx)*sz, (1-(xx+yy))*sz, 0)
                        Trs.sumOrSub(cb, qb, false, 0, 2, 3, 1); Trs.scaleStore(cb, sb, 2, db_v + 32);
                        Trs.sumOrSub(cb, qb, true, 1, 2, 3, 0); Trs.scaleStore(cb, sb, 2, db_v + 36);
                        Trs.oneSubSum(cb, qb, 0, 0, 1, 1); Trs.scaleStore(cb, sb, 2, db_v + 40);
                        cb.storeImm32_32(R_R10, db_v + 44, 0);
                        Sse.loadPs(cb, 0, R_R10, db_v + 32); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 32, 0);
                        // c3 = (t.x, t.y, t.z, 1.0)
                        Sse.loadPs(cb, 0, R_R10, tb); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 48, 0);
                        cb.storeImm32_32(R_R10, db_v + 60, 0x3F80_0000);
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .mat4f);
                        return false;
                    }
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .vec_op_vreg);
                return true;
            }
            if (base_op == rt_mod.vec_math.VEC_OP_VEC2F and ins.b >= 2) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR32(R_RAX, R_VALS, da);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0);
                cb.b(0x7B); cb.b(0x05);
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.movR32R32(R_R9, R_RAX);
                cb.loadR32(R_RAX, R_VALS, da + 8);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0);
                cb.b(0x7B); cb.b(0x05);
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.storeR32(R_VALS, ddst, R_R9);
                cb.storeR32(R_VALS, ddst + 4, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                return false;
            }
            if (vkind == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b >= 2 and
                (base_op == rt_mod.vec_math.VEC_OP_ADD or base_op == rt_mod.vec_math.VEC_OP_SUB or base_op == rt_mod.vec_math.VEC_OP_MUL))
            {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                // movq xmm0, [r13 + da]; movq xmm1, [r13 + da + 8]
                cb.b(0xF3); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(0, R_VALS, da);
                cb.b(0xF3); cb.rexOpt(0, 1, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(1, R_VALS, da + 8);
                const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                cb.b(0x0F); cb.b(ps_op); cb.b(0xC1); // addps/subps/mulps xmm0, xmm1
                cb.b(0x0F); cb.b(0x28); cb.b(0xC8); // movaps xmm1, xmm0
                cb.b(0x0F); cb.b(0xC2); cb.b(0xC8); cb.b(0x00); // cmpps xmm1, xmm0, 0
                cb.b(0x0F); cb.b(0x54); cb.b(0xC1); // andps xmm0, xmm1
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xD0); // movd xmm2, eax
                cb.b(0x0F); cb.b(0xC6); cb.b(0xD2); cb.b(0x00); // shufps xmm2, xmm2, 0
                cb.b(0x0F); cb.b(0x55); cb.b(0xCA); // andnps xmm1, xmm2
                cb.b(0x0F); cb.b(0x56); cb.b(0xC1); // orps xmm0, xmm1
                cb.b(0x66); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0xD6); cb.modrmDisp(0, R_VALS, ddst);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        regtypes.OP_VEC_MOV => {
            const packed_v: u32 = @bitCast(ins.imm32);
            const dv: u16 = @truncate(packed_v);
            if (dv != reg_file_mod.NO_VREG) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                // Check if tag in [vec3f..mat4f] (18..21); if not, do scalar copy.
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.vec3f));
                const sc1 = cb.jccRel32(CC_B);
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f));
                const sc2 = cb.jccRel32(CC_A);
                // Wide vector: must be inline vreg handle, else cold exit.
                cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_mov_vreg);
                cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                cb.loadR64(R_CL_SCRATCH, R_FS, OFF_FS_CUR_VREG_BASE);
                cb.loadR64(R_R11, R_VALS, da);
                cb.b(0x49); cb.b(0xD1); cb.b(0xE3); // shl r11, 1
                cb.b(0x49); cb.b(0xD1); cb.b(0xEB); // shr r11, 1
                cb.b(0x49); cb.b(0x29); cb.b(0xCB); // sub r11, rcx
                cb.b(0x49); cb.b(0xC1); cb.b(0xE3); cb.b(0x04); // shl r11, 4
                cb.b(0x4D); cb.b(0x01); cb.b(0xD3); // add r11, r10
                cb.rexOpt(0, 0, 0, R_R11, false); cb.b(0x0F); cb.b(0x28); cb.modrmDisp(0, R_R11, 0);
                cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(0x29); cb.modrmDisp(0, R_R10, @as(i32, dv) * 16);
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f));
                const not_mat4 = cb.jccRel32(CC_NE);
                inline for (1..4) |k| {
                    cb.rexOpt(0, 0, 0, R_R11, false); cb.b(0x0F); cb.b(0x28); cb.modrmDisp(0, R_R11, @as(i32, k) * 16);
                    cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(0x29); cb.modrmDisp(0, R_R10, @as(i32, dv) * 16 + @as(i32, k) * 16);
                }
                cb.patchRel32Here(not_mat4);
                if (dv != 0) cb.aluR64Imm(0, R_CL_SCRATCH, dv);
                cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                cb.rexOpt(1, R_R9, 0, R_CL_SCRATCH, true);
                cb.b(0x09);
                cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_CL_SCRATCH & 7));
                cb.storeR64(R_VALS, ddst, R_CL_SCRATCH);
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                const done_wide = cb.jmpRel32();
                cb.patchRel32Here(sc1);
                cb.patchRel32Here(sc2);
                cb.loadR64(R_R9, R_VALS, da);
                cb.storeR64(R_VALS, ddst, R_R9);
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                cb.patchRel32Here(done_wide);
                return false;
            }
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.vec3f));
            const non_w1 = cb.jccRel32(CC_B);
            cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f));
            const non_w2 = cb.jccRel32(CC_A);
            cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_mov_vreg);
            cb.patchRel32Here(non_w1);
            cb.patchRel32Here(non_w2);
            cb.loadR64(R_R9, R_VALS, da);
            cb.storeR64(R_VALS, ddst, R_R9);
            cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
            return false;
        },
        regtypes.OP_ARRAY_GET_IC => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ti_ok = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(ti_ok);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
            cb.loadR64(R_R10, R_VALS, sa);
            cb.loadR32(R_R11, R_VALS, sb);
            const g_ret_po = cb.leaRipRel(R_R9);
            cb.storeR64(R_FS, OFF_FS_STENCIL_RET, R_R9);
            cb.jmpRel32Off(cb.thunk_arr_span_get);
            cb.patchRel32Here(g_ret_po);
            cb.testR32R32(R_R11, R_R11);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.storeR64(R_VALS, sdst, R_RAX);
            cb.storeU8(R_TAGS, @intCast(s16.dst), R_R10);
            return false;
        },
        regtypes.OP_ARRAY_SET_IC => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ti_ok = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(ti_ok);
            const s_ret_po = cb.leaRipRel(R_RAX);
            cb.storeR64(R_FS, OFF_FS_STENCIL_RET, R_RAX);
            // Pack r11 = idx:u32 | (val_tag:u8 << 32) | (container_tag:u8 << 40)
            cb.loadU8z(R_R10, R_TAGS, @intCast(s16.a));
            cb.shlR64Imm8(R_R10, 40);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
            cb.shlR64Imm8(R_RAX, 32);
            cb.orR64R64(R_R10, R_RAX);
            cb.loadR32(R_R11, R_VALS, sb);
            cb.orR64R64(R_R11, R_R10);
            cb.loadR64(R_R10, R_VALS, sa);
            cb.loadR64(R_RAX, R_VALS, sdst);
            cb.jmpRel32Off(cb.thunk_arr_span_set);
            cb.patchRel32Here(s_ret_po);
            cb.testR32R32(R_R11, R_R11);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            return false;
        },
        @intFromEnum(Op.array_push) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_RAX, R_R10, OFF_OBJ_AUX_U64);
            cb.aluR64Imm(7, R_RAX, 6); // i32
            const pk_i32 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 3); // bool
            const pk_bool = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 1); // u8
            const pk_u8 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 7); // u32
            const pk_u32 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 8); // f32
            const pk_f32 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 11); // f64
            const pk_f64 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 12); // packed_ref
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            // packed_ref push (matches execArrayPushTypedLeaf + canWriteEdgeLeaf)
            cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.cmpR64Mem(R_R9, R_R10, OFF_OBJ_EDGES_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
            const pref_null = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.ref));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_RAX, R_VALS, db);
            cb.testR64R64(R_RAX, R_RAX);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            // Generational barrier: allow only young parent or already-remembered old parent.
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young));
            const pref_ok = cb.jccRel32(CC_E);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_IN_REM_SET, 0);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            const pref_store = cb.jmpRel32();
            cb.patchRel32Here(pref_null);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.patchRel32Here(pref_ok);
            cb.patchRel32Here(pref_store);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_EDGES_PTR);
            cb.storeIdxR64(R_R11, R_R9, R_RAX);
            const pd_pref = cb.jmpRel32();
            // f64 push
            cb.patchRel32Here(pk_f64);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.shlR64Imm8(R_R11, 3);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR64(R_RAX, R_VALS, db);
            cb.canonF64RaxToMem(R_R11, R_R9);
            const pd_f64 = cb.jmpRel32();
            // f32 push
            cb.patchRel32Here(pk_f32);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.shlR64Imm8(R_R11, 2);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR32(R_RAX, R_VALS, db);
            cb.canonF32EaxToMem(R_R11, R_R9);
            const pd_f32 = cb.jmpRel32();
            // u32 push
            cb.patchRel32Here(pk_u32);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.shlR64Imm8(R_R11, 2);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR32(R_RAX, R_VALS, db);
            cb.storeIdxR32(R_R11, R_R9, R_RAX);
            const pd_u32 = cb.jmpRel32();
            // u8 push
            cb.patchRel32Here(pk_u8);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            const pu8_ok = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(pu8_ok);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR32(R_RAX, R_VALS, db);
            cb.storeIdxU8(R_R11, R_R9, R_RAX);
            const pd_u8 = cb.jmpRel32();
            // bool push
            cb.patchRel32Here(pk_bool);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.bool));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR64(R_RAX, R_VALS, db);
            cb.testR64R64(R_RAX, R_RAX);
            cb.setccR8(0x95, R_RAX);
            cb.andR32Imm32(R_RAX, 1);
            cb.storeIdxU8(R_R11, R_R9, R_RAX);
            const pd_bool = cb.jmpRel32();
            // i32 push
            cb.patchRel32Here(pk_i32);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.i32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.shlR64Imm8(R_R11, 2);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR32(R_RAX, R_VALS, db);
            cb.storeIdxR32(R_R11, R_R9, R_RAX);
            cb.patchRel32Here(pd_pref);
            cb.patchRel32Here(pd_f64);
            cb.patchRel32Here(pd_f32);
            cb.patchRel32Here(pd_u32);
            cb.patchRel32Here(pd_u8);
            cb.patchRel32Here(pd_bool);
            cb.aluR32Imm(0, R_R9, 1);
            cb.storeR32(R_R10, OFF_OBJ_AUX_U32, R_R9);
            cb.storeR64(R_VALS, ddst, R_R9);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            return false;
        },
        @intFromEnum(Op.array_pop) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.testR32R32(R_R9, R_R9);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.aluR32Imm(5, R_R9, 1); // last = len - 1
            cb.loadR64(R_RAX, R_R10, OFF_OBJ_AUX_U64);
            cb.aluR64Imm(7, R_RAX, 12);
            const pop_k12 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 6);
            const pop_k6 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 7);
            const pop_k7 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 8);
            const pop_k8 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 11);
            const pop_k11 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 1);
            const pop_k1 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 3);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            // bool (3)
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxU8z(R_RAX, R_R11, R_R9);
            cb.testR32R32(R_RAX, R_RAX);
            cb.setccR8(0x95, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxU8(R_R11, R_R9, R_RAX);
            const pop_done_3 = cb.jmpRel32();
            // u8 (1)
            cb.patchRel32Here(pop_k1);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxU8z(R_RAX, R_R11, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxU8(R_R11, R_R9, R_RAX);
            const pop_done_1 = cb.jmpRel32();
            // f64 (11)
            cb.patchRel32Here(pop_k11);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxR64(R_RAX, R_R11, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxR64(R_R11, R_R9, R_RAX);
            const pop_done_11 = cb.jmpRel32();
            // i32 (6) / u32 (7) / f32 (8)
            cb.patchRel32Here(pop_k6);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxR32(R_RAX, R_R11, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxR32(R_R11, R_R9, R_RAX);
            const pop_done_6 = cb.jmpRel32();
            cb.patchRel32Here(pop_k7);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxR32(R_RAX, R_R11, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxR32(R_R11, R_R9, R_RAX);
            const pop_done_7 = cb.jmpRel32();
            cb.patchRel32Here(pop_k8);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxR32(R_RAX, R_R11, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxR32(R_R11, R_R9, R_RAX);
            const pop_done_8 = cb.jmpRel32();
            // packed_ref (12)
            cb.patchRel32Here(pop_k12);
            if (func.predecoded.is_pure_scalar_frame or !func.predecoded.may_hold_ref.isSet(ins.dst)) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            } else {
                cb.loadR64(R_R11, R_R10, OFF_OBJ_EDGES_PTR);
                cb.loadIdxR64(R_RAX, R_R11, R_R9);
                cb.testR64R64(R_RAX, R_RAX);
                const pop_null = cb.jccRel32(CC_E);
                cb.cmpMem8Imm8(R_FS, OFF_FS_CUR_PURE, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.ref));
                cb.xorR32R32(R_RAX, R_RAX);
                cb.storeIdxR64(R_R11, R_R9, R_RAX);
                const pop_nonnull_done = cb.jmpRel32();
                cb.patchRel32Here(pop_null);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"null"));
                cb.patchRel32Here(pop_nonnull_done);
            }
            cb.patchRel32Here(pop_done_3);
            cb.patchRel32Here(pop_done_1);
            cb.patchRel32Here(pop_done_11);
            cb.patchRel32Here(pop_done_6);
            cb.patchRel32Here(pop_done_7);
            cb.patchRel32Here(pop_done_8);
            cb.storeR32(R_R10, OFF_OBJ_AUX_U32, R_R9);
            return false;
        },
        @intFromEnum(Op.array_new) => {
            // Inline empty PACKED_REF array (`kind == 12`, `elem_count == 0`, `edges_cap = 10`) nursery bump.
            if (ins.b == 0 and ins.imm32 == 12 and !func.predecoded.is_pure_scalar_frame and func.predecoded.may_hold_ref.isSet(ins.dst)) {
                const hdr_size: usize = comptime std.mem.alignForward(usize, @sizeOf(gc_mod.GcObject), 8);
                const edges_cap: usize = 10;
                const layout_total: usize = comptime std.mem.alignForward(usize, hdr_size + edges_cap * @sizeOf(?*gc_mod.GcObject), 8);
                cb.cmpMem8Imm8(R_FS, OFF_FS_CUR_PURE, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_RAX, R_FS, OFF_FS_NURSERY_CUR);
                cb.leaR64(R_R9, R_RAX, @intCast(layout_total));
                cb.cmpR64Mem(R_R9, R_FS, OFF_FS_EFF_NURSERY_LIMIT);
                try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
                // Zero-fill entire GcObject header + 10 edge slots.
                cb.xorR32R32(R_R10, R_R10);
                cb.movR64R64(R_R11, R_RAX);
                const z_top = cb.pos;
                cb.storeR64(R_R11, 0, R_R10);
                cb.aluR64Imm(0, R_R11, 8);
                cb.cmpR64R64(R_R11, R_R9);
                cb.b(0x72); // jb rel8
                const z_rel8: i8 = @intCast(@as(isize, @intCast(z_top)) - @as(isize, @intCast(cb.pos + 1)));
                cb.b(@bitCast(z_rel8));
                // Populate unique non-compact id from `fs.vm.rt.gc.next_id`.
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.loadR64(R_R10, R_R10, OFF_VM_RT);
                cb.loadR64(R_R11, R_R10, OFF_RT_GC_NEXT_ID);
                cb.storeR64(R_RAX, OFF_OBJ_ID, R_R11);
                cb.aluR64Imm(0, R_R11, 1);
                cb.storeR64(R_R10, OFF_RT_GC_NEXT_ID, R_R11);
                // Initialize non-zero GcObject fields (matches `allocNurseryFullFast`).
                cb.storeImm8(R_RAX, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                cb.storeImm8(R_RAX, OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young));
                cb.storeImm8(R_RAX, OFF_OBJ_COLOR, @intFromEnum(gc_mod.MarkColor.white));
                cb.storeImm8(R_RAX, OFF_OBJ_ALLOC_MODE, @intFromEnum(gc_mod.AllocMode.nursery));
                cb.storeImm32_64(R_RAX, OFF_OBJ_SCALARS_PTR, 8);
                cb.leaR64(R_R10, R_RAX, @intCast(hdr_size));
                cb.storeR64(R_RAX, OFF_OBJ_EDGES_PTR, R_R10);
                cb.storeImm32_64(R_RAX, OFF_OBJ_EDGES_LEN, @intCast(edges_cap));
                cb.storeImm32_64(R_RAX, OFF_OBJ_BYTES_PTR, 8);
                cb.storeImm32_64(R_RAX, OFF_OBJ_AUX_U64, 12);
                cb.storeImm32_64(R_RAX, OFF_OBJ_APPROX_BYTES, @intCast(layout_total));
                // Commit nursery bump + young list append + fast_alloc_count.
                cb.storeR64(R_FS, OFF_FS_NURSERY_CUR, R_R9);
                cb.loadR64(R_R9, R_FS, OFF_FS_YOUNG_PTR);
                cb.loadR64(R_R10, R_FS, OFF_FS_YOUNG_LEN);
                cb.storeIdxR64(R_R9, R_R10, R_RAX);
                cb.aluR64Imm(0, R_R10, 1);
                cb.storeR64(R_FS, OFF_FS_YOUNG_LEN, R_R10);
                cb.loadR32(R_R10, R_FS, OFF_FS_FAST_ALLOC_COUNT);
                cb.aluR32Imm(0, R_R10, 1);
                cb.storeR32(R_FS, OFF_FS_FAST_ALLOC_COUNT, R_R10);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.array));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.field_get), @intFromEnum(Op.field_set) => {
            const is_set = (opc == @intFromEnum(Op.field_set));
            const miss_slot: IslandSlot = if (is_set) .field_set_miss else .field_get_miss;
            // Polymorphic layout-uniform CompactObj8 cluster inline fast path (handles base-class fields across subclasses).
            const fidx: usize = ins.b;
            const ClusterSig = struct { word_offset: u16, is_edge: u8, tag_byte: u8 };
            var best_sig: ClusterSig = .{ .word_offset = 0, .is_edge = 0, .tag_byte = 0 };
            var best_tids: [8]u32 = @splat(0);
            var best_cnt: usize = 0;
            for (mod.compact_descs) |*cand| {
                if (!cand.eligible or fidx >= cand.fields.len) continue;
                const fm = cand.fields[fidx];
                const sig = ClusterSig{
                    .word_offset = fm.word_offset,
                    .is_edge = fm.is_edge,
                    .tag_byte = @intFromEnum(fm.static_tag),
                };
                var tids: [8]u32 = @splat(0);
                var cnt: usize = 0;
                for (mod.compact_descs) |*d| {
                    if (!d.eligible or fidx >= d.fields.len) continue;
                    const dfm = d.fields[fidx];
                    if (dfm.word_offset == sig.word_offset and dfm.is_edge == sig.is_edge and @intFromEnum(dfm.static_tag) == sig.tag_byte) {
                        if (cnt < tids.len) {
                            tids[cnt] = @as(u32, d.type_id16) | (@as(u32, d.shape) << 24);
                            cnt += 1;
                        }
                    }
                }
                if (cnt > best_cnt) {
                    best_cnt = cnt;
                    best_sig = sig;
                    best_tids = tids;
                }
            }
            if (best_cnt > 0 and (!is_set or best_sig.is_edge != 0 or best_sig.tag_byte != @intFromEnum(ValTag.@"undefined"))) {
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, miss_slot);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, miss_slot);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, miss_slot);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                var hits: [8]u32 = undefined;
                for (0..best_cnt) |ci| {
                    cb.aluR32Imm(7, R_RAX, @bitCast(best_tids[ci]));
                    hits[ci] = cb.jccRel32(CC_E);
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, miss_slot);
                for (0..best_cnt) |ci| cb.patchRel32Here(hits[ci]);
                const woff_disp: i32 = @as(i32, best_sig.word_offset) * 8;
                if (!is_set) {
                    cb.loadR64(R_RAX, R_R10, woff_disp);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if (best_sig.is_edge != 0) {
                        cb.movImm32z(R_R9, best_sig.tag_byte);
                        cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
                        cb.testR64R64(R_RAX, R_RAX);
                        cb.cmovccR32R32(0x44, R_R9, R_R11);
                        cb.storeU8(R_TAGS, @intCast(ins.dst), R_R9);
                    } else {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), best_sig.tag_byte);
                    }
                    return false;
                }
                if (best_sig.is_edge != 0) {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
                    const is_n = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, best_sig.tag_byte);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, miss_slot);
                    cb.loadR64(R_R11, R_VALS, ddst);
                    const have_c = cb.jmpRel32();
                    cb.patchRel32Here(is_n);
                    cb.xorR32R32(R_R11, R_R11);
                    cb.patchRel32Here(have_c);
                    cb.testMem8Imm8(R_R10, 2, 0x01);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
                    cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
                    cb.storeR64(R_R10, woff_disp, R_R11);
                    return false;
                }
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.dst), best_sig.tag_byte);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, miss_slot);
                if (best_sig.tag_byte == @intFromEnum(ValTag.f64)) {
                    cb.sseSdMem(0x10, 0, R_VALS, ddst);
                    cb.ucomisdRR(0, 0);
                    const nn = cb.jccRel32(0x8B);
                    cb.movImm64(R_RAX, types.CANON_NAN_F64);
                    const nd = cb.jmpRel32();
                    cb.patchRel32Here(nn);
                    cb.loadR64(R_RAX, R_VALS, ddst);
                    cb.patchRel32Here(nd);
                } else if (best_sig.tag_byte == @intFromEnum(ValTag.f32)) {
                    cb.sseSsMem(0x10, 0, R_VALS, ddst);
                    cb.ucomissRR(0, 0);
                    const nn = cb.jccRel32(0x8B);
                    cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                    const nd = cb.jmpRel32();
                    cb.patchRel32Here(nn);
                    cb.loadR32(R_RAX, R_VALS, ddst);
                    cb.patchRel32Here(nd);
                } else if (best_sig.tag_byte == @intFromEnum(ValTag.i32) or best_sig.tag_byte == @intFromEnum(ValTag.u32)) {
                    cb.loadR32(R_RAX, R_VALS, ddst);
                } else {
                    cb.loadR64(R_RAX, R_VALS, ddst);
                }
                cb.storeR64(R_R10, woff_disp, R_RAX);
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, miss_slot);
            return true;
        },
        else => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
    }
}
