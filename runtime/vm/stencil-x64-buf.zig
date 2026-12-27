// SPDX-License-Identifier: MIT
//! x86-64 Stencil 2.0 code buffer, SSE2 assembler, fixups, and intra-module thunks.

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

pub const StencilCodeBuf = struct {
    buf: []u8,
    pos: usize = 0,
    overflow: bool = false,
    cold_fixups: std.ArrayList(ColdExitFixup) = .empty,
    flush_plans: std.ArrayList(FlushPlan) = .empty,
    bc_fixups: std.ArrayList(BcJumpFixup) = .empty,
    self_fixups: std.ArrayList(SelfAddrFixup) = .empty,
    active_flush_plan_idx: u32 = std.math.maxInt(u32),
    thunk_arr_span_get: u32 = std.math.maxInt(u32),
    thunk_arr_span_set: u32 = std.math.maxInt(u32),
    thunk_call_intra: u32 = std.math.maxInt(u32),
    thunk_ret_intra: u32 = std.math.maxInt(u32),
    fn_table_off: u32 = 0,

    pub fn deinit(self: *StencilCodeBuf, alloc: std.mem.Allocator) void {
        self.cold_fixups.deinit(alloc);
        self.flush_plans.deinit(alloc);
        self.bc_fixups.deinit(alloc);
        self.self_fixups.deinit(alloc);
    }

    pub inline fn b(self: *StencilCodeBuf, v: u8) void {
        if (self.pos < self.buf.len) {
            self.buf[self.pos] = v;
        } else {
            self.overflow = true;
        }
        self.pos += 1;
    }

    pub inline fn i32le(self: *StencilCodeBuf, v: i32) void {
        if (self.pos + 4 <= self.buf.len) {
            std.mem.writeInt(i32, self.buf[self.pos..][0..4], v, .little);
        } else {
            self.overflow = true;
        }
        self.pos += 4;
    }

    pub inline fn u32le(self: *StencilCodeBuf, v: u32) void {
        if (self.pos + 4 <= self.buf.len) {
            std.mem.writeInt(u32, self.buf[self.pos..][0..4], v, .little);
        } else {
            self.overflow = true;
        }
        self.pos += 4;
    }

    pub inline fn u64le(self: *StencilCodeBuf, v: u64) void {
        if (self.pos + 8 <= self.buf.len) {
            std.mem.writeInt(u64, self.buf[self.pos..][0..8], v, .little);
        } else {
            self.overflow = true;
        }
        self.pos += 8;
    }

    pub inline fn rexOpt(self: *StencilCodeBuf, w: u1, reg: u8, idx: u8, rm: u8, force: bool) void {
        const v: u8 = 0x40 | (@as(u8, w) << 3) | ((reg >> 3) << 2) | ((idx >> 3) << 1) | (rm >> 3);
        if (force or v != 0x40) self.b(v);
    }

    pub inline fn modrmDisp(self: *StencilCodeBuf, reg: u8, base: u8, disp: i32) void {
        const reg_lo = reg & 7;
        const base_lo = base & 7;
        if (base_lo == 4) {
            // %rsp / %r12 require SIB byte 0x24 (scale=0, index=4 [none], base=4).
            if (disp == 0) {
                self.b((reg_lo << 3) | 4);
                self.b(0x24);
            } else if (disp >= -128 and disp <= 127) {
                self.b(0x40 | (reg_lo << 3) | 4);
                self.b(0x24);
                self.b(@bitCast(@as(i8, @intCast(disp))));
            } else {
                self.b(0x80 | (reg_lo << 3) | 4);
                self.b(0x24);
                self.i32le(disp);
            }
            return;
        }
        if (disp == 0) {
            if (base_lo == 5) {
                // %rbp / %r13 with disp=0 must use Mod 01 + disp8=0x00 (Mod 00 rm=5 is RIP-relative).
                self.b(0x40 | (reg_lo << 3) | base_lo);
                self.b(0x00);
            } else {
                self.b((reg_lo << 3) | base_lo);
            }
        } else if (disp >= -128 and disp <= 127) {
            self.b(0x40 | (reg_lo << 3) | base_lo);
            self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.b(0x80 | (reg_lo << 3) | base_lo);
            self.i32le(disp);
        }
    }

    pub inline fn modrmSibDisp(self: *StencilCodeBuf, reg: u8, base: u8, idx: u8, scale_shift: u2, disp: i32) void {
        std.debug.assert(idx != 4);
        const reg_lo = reg & 7;
        const base_lo = base & 7;
        const sib: u8 = (@as(u8, scale_shift) << 6) | ((idx & 7) << 3) | base_lo;
        if (disp == 0) {
            if (base_lo == 5) {
                // %rbp / %r13 with disp=0 in SIB form must use Mod 01 + disp8=0x00.
                self.b(0x40 | (reg_lo << 3) | 4);
                self.b(sib);
                self.b(0x00);
            } else {
                self.b((reg_lo << 3) | 4);
                self.b(sib);
            }
        } else if (disp >= -128 and disp <= 127) {
            self.b(0x40 | (reg_lo << 3) | 4);
            self.b(sib);
            self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.b(0x80 | (reg_lo << 3) | 4);
            self.b(sib);
            self.i32le(disp);
        }
    }

    pub inline fn modrmSib(self: *StencilCodeBuf, reg: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.modrmSibDisp(reg, base, idx, scale_shift, 0);
    }

    // GPR moves / loads / stores
    pub fn loadR64(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(1, dst, 0, base, true);
        self.b(0x8B);
        self.modrmDisp(dst, base, disp);
    }
    pub fn storeR64(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.rexOpt(1, src, 0, base, true);
        self.b(0x89);
        self.modrmDisp(src, base, disp);
    }
    pub fn loadR32(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x8B);
        self.modrmDisp(dst, base, disp);
    }
    pub fn storeR32(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.rexOpt(0, src, 0, base, false);
        self.b(0x89);
        self.modrmDisp(src, base, disp);
    }
    pub fn storeR16(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.b(0x66);
        self.rexOpt(0, src, 0, base, false);
        self.b(0x89);
        self.modrmDisp(src, base, disp);
    }
    pub fn loadU8z(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x0F);
        self.b(0xB6);
        self.modrmDisp(dst, base, disp);
    }
    pub fn loadU16z(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x0F);
        self.b(0xB7);
        self.modrmDisp(dst, base, disp);
    }
    pub fn storeU8(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.rexOpt(0, src, 0, base, src >= 4);
        self.b(0x88);
        self.modrmDisp(src, base, disp);
    }
    pub fn storeImm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xC6);
        self.modrmDisp(0, base, disp);
        self.b(imm);
    }
    pub fn storeImm16(self: *StencilCodeBuf, base: u8, disp: i32, imm: u16) void {
        self.b(0x66);
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xC7);
        self.modrmDisp(0, base, disp);
        self.b(@truncate(imm));
        self.b(@truncate(imm >> 8));
    }
    pub fn storeImm32_64(self: *StencilCodeBuf, base: u8, disp: i32, imm: i32) void {
        self.rexOpt(1, 0, 0, base, true);
        self.b(0xC7);
        self.modrmDisp(0, base, disp);
        self.i32le(imm);
    }
    pub fn storeImm32_32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xC7);
        self.modrmDisp(0, base, disp);
        self.u32le(imm);
    }
    pub fn movImm32z(self: *StencilCodeBuf, dst: u8, imm: u32) void {
        if (imm == 0) {
            self.xorR32R32(dst, dst);
        } else {
            self.rexOpt(0, 0, 0, dst, false);
            self.b(0xB8 | (dst & 7));
            self.u32le(imm);
        }
    }
    pub fn movImm64(self: *StencilCodeBuf, dst: u8, imm: u64) void {
        self.rexOpt(1, 0, 0, dst, true);
        self.b(0xB8 | (dst & 7));
        self.u64le(imm);
    }
    pub fn movR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        if (dst == src) return;
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x89);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn movR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        if (dst == src) return;
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x89);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn leaR64(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(1, dst, 0, base, true);
        self.b(0x8D);
        self.modrmDisp(dst, base, disp);
    }
    pub fn leaR64Idx(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2, disp: i32) void {
        self.rexOpt(1, dst, idx, base, true);
        self.b(0x8D);
        self.modrmSibDisp(dst, base, idx, scale_shift, disp);
    }
    pub fn cmpMem16Imm(self: *StencilCodeBuf, base: u8, disp: i32, imm: u16) void {
        self.b(0x66);
        self.rexOpt(0, 0, 0, base, false);
        self.b(0x81);
        self.modrmDisp(7, base, disp);
        self.b(@truncate(imm));
        self.b(@truncate(imm >> 8));
    }
    pub fn loadIdxR32(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x8B);
        self.modrmSib(dst, base, idx, 2);
    }
    pub fn loadIdxR64(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void {
        self.rexOpt(1, dst, idx, base, true);
        self.b(0x8B);
        self.modrmSib(dst, base, idx, 3);
    }
    pub fn loadIdxU8z(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x0F);
        self.b(0xB6);
        self.modrmSib(dst, base, idx, 0);
    }
    pub fn storeIdxR32(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void {
        self.rexOpt(0, src, idx, base, false);
        self.b(0x89);
        self.modrmSib(src, base, idx, 2);
    }
    pub fn storeIdxR64(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void {
        self.rexOpt(1, src, idx, base, true);
        self.b(0x89);
        self.modrmSib(src, base, idx, 3);
    }
    pub fn storeIdxU8(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void {
        self.rexOpt(0, src, idx, base, src >= 4);
        self.b(0x88);
        self.modrmSib(src, base, idx, 0);
    }

    // ALU
    pub fn aluR32Mem(self: *StencilCodeBuf, op_byte: u8, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(op_byte);
        self.modrmDisp(dst, base, disp);
    }
    pub fn aluR32Imm(self: *StencilCodeBuf, ext: u8, dst: u8, imm: i32) void {
        self.rexOpt(0, 0, 0, dst, false);
        if (imm >= -128 and imm <= 127) {
            self.b(0x83);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x81);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.i32le(imm);
        }
    }
    pub fn aluR64Imm(self: *StencilCodeBuf, ext: u8, dst: u8, imm: i32) void {
        self.rexOpt(1, 0, 0, dst, true);
        if (imm >= -128 and imm <= 127) {
            self.b(0x83);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x81);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.i32le(imm);
        }
    }
    pub fn addR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x01);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn addR64Mem(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(1, dst, 0, base, true);
        self.b(0x03);
        self.modrmDisp(dst, base, disp);
    }
    pub fn subR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x29);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn imulR32Mem(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x0F);
        self.b(0xAF);
        self.modrmDisp(dst, base, disp);
    }
    pub fn imulR32Imm(self: *StencilCodeBuf, dst: u8, imm: i32) void {
        self.rexOpt(0, dst, 0, dst, false);
        if (imm >= -128 and imm <= 127) {
            self.b(0x6B);
            self.b(0xC0 | ((dst & 7) << 3) | (dst & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x69);
            self.b(0xC0 | ((dst & 7) << 3) | (dst & 7));
            self.i32le(imm);
        }
    }
    pub fn imulR64Imm(self: *StencilCodeBuf, dst: u8, src: u8, imm: i32) void {
        self.rexOpt(1, dst, 0, src, true);
        if (imm >= -128 and imm <= 127) {
            self.b(0x6B);
            self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x69);
            self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.i32le(imm);
        }
    }
    pub fn negR32(self: *StencilCodeBuf, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xF7);
        self.b(0xD8 | (r & 7));
    }
    pub fn xorR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x31);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn xorR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x31);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn orR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x09);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn andR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x21);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn btR64R64(self: *StencilCodeBuf, base_r: u8, bit_r: u8) void {
        self.rexOpt(1, bit_r, 0, base_r, true);
        self.b(0x0F);
        self.b(0xA3);
        self.b(0xC0 | ((bit_r & 7) << 3) | (base_r & 7));
    }
    pub fn jmpIsland(self: *StencilCodeBuf, slot: IslandSlot) void {
        const island_off: i64 = @intCast(@as(usize, @intFromEnum(slot)) * 16);
        self.b(0xE9);
        const rel: i64 = island_off - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
    pub fn loadIdxR64Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.rexOpt(1, dst, idx, base, true);
        self.b(0x8B);
        self.modrmSib(dst, base, idx, scale_shift);
    }
    pub fn loadIdxR32Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x8B);
        self.modrmSib(dst, base, idx, scale_shift);
    }
    pub fn loadIdxU8Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x0F);
        self.b(0xB6);
        self.modrmSib(dst, base, idx, scale_shift);
    }
    pub fn loadIdxI8Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x0F);
        self.b(0xBE);
        self.modrmSib(dst, base, idx, scale_shift);
    }
    pub fn loadIdxU16Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x0F);
        self.b(0xB7);
        self.modrmSib(dst, base, idx, scale_shift);
    }
    pub fn storeIdxR32Scale(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, src: u8) void {
        self.rexOpt(0, src, idx, base, false);
        self.b(0x89);
        self.modrmSib(src, base, idx, scale_shift);
    }
    pub fn storeIdxU16Scale(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, src: u8) void {
        self.b(0x66);
        self.rexOpt(0, src, idx, base, false);
        self.b(0x89);
        self.modrmSib(src, base, idx, scale_shift);
    }
    pub fn bswapR32(self: *StencilCodeBuf, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0x0F);
        self.b(0xC8 | (r & 7));
    }
    pub fn rolR16Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void {
        self.b(0x66);
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xC1);
        self.b(0xC0 | (r & 7));
        self.b(imm);
    }
    pub fn movsxI8R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, src >= 4);
        self.b(0x0F);
        self.b(0xBE);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn movsxI16R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0xBF);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn storeIdxU8Scale(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, src: u8) void {
        self.rexOpt(0, src, idx, base, src >= 4);
        self.b(0x88);
        self.modrmSib(src, base, idx, scale_shift);
    }
    pub fn andR32Imm32(self: *StencilCodeBuf, r: u8, imm: u32) void {
        self.aluR32Imm(4, r, @bitCast(imm));
    }
    pub fn cmpR32R32(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(0, b_r, 0, a, false);
        self.b(0x39);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    pub fn cmpR64R64(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(1, b_r, 0, a, true);
        self.b(0x39);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    pub fn cmpR64Mem(self: *StencilCodeBuf, a: u8, base: u8, disp: i32) void {
        self.rexOpt(1, a, 0, base, true);
        self.b(0x3B);
        self.modrmDisp(a, base, disp);
    }
    pub fn cmpR32Mem(self: *StencilCodeBuf, a: u8, base: u8, disp: i32) void {
        self.rexOpt(0, a, 0, base, false);
        self.b(0x3B);
        self.modrmDisp(a, base, disp);
    }
    pub fn cmpMem64Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: i32) void {
        self.rexOpt(1, 0, 0, base, true);
        if (imm >= -128 and imm <= 127) {
            self.b(0x83);
            self.modrmDisp(7, base, disp);
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x81);
            self.modrmDisp(7, base, disp);
            self.i32le(imm);
        }
    }
    pub fn cmpMem32Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0x81);
        self.modrmDisp(7, base, disp);
        self.u32le(imm);
    }
    pub fn cmpMem8Imm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0x80);
        self.modrmDisp(7, base, disp);
        self.b(imm);
    }
    pub fn testR64R64(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(1, b_r, 0, a, true);
        self.b(0x85);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    pub fn testR32R32(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(0, b_r, 0, a, false);
        self.b(0x85);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    pub fn testMem64Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        self.rexOpt(1, 0, 0, base, true);
        self.b(0xF7);
        self.modrmDisp(0, base, disp);
        self.u32le(imm);
    }
    pub fn testR32Imm32(self: *StencilCodeBuf, r: u8, imm: u32) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xF7);
        self.b(0xC0 | (r & 7));
        self.u32le(imm);
    }
    pub fn testMem8Imm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xF6);
        self.modrmDisp(0, base, disp);
        self.b(imm);
    }
    pub fn btR32R32(self: *StencilCodeBuf, base_r: u8, bit_r: u8) void {
        self.rexOpt(0, bit_r, 0, base_r, false);
        self.b(0x0F);
        self.b(0xA3);
        self.b(0xC0 | ((bit_r & 7) << 3) | (base_r & 7));
    }
    pub fn shrR64Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void {
        self.rexOpt(1, 0, 0, r, true);
        self.b(0xC1);
        self.b(0xE8 | (r & 7));
        self.b(imm);
    }
    pub fn shlR64Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void {
        self.rexOpt(1, 0, 0, r, true);
        self.b(0xC1);
        self.b(0xE0 | (r & 7));
        self.b(imm);
    }
    pub fn shiftR32Cl(self: *StencilCodeBuf, ext: u8, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xD3);
        self.b(0xC0 | (ext << 3) | (r & 7));
    }
    pub fn setccR8(self: *StencilCodeBuf, set_cc: u8, dst: u8) void {
        self.rexOpt(0, 0, 0, dst, dst >= 4);
        self.b(0x0F);
        self.b(set_cc);
        self.b(0xC0 | (dst & 7));
    }
    pub fn cmovccR32R32(self: *StencilCodeBuf, cmov_cc: u8, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(cmov_cc);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn jmpReg(self: *StencilCodeBuf, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xFF);
        self.b(0xE0 | (r & 7));
    }
    pub fn jmpMem64(self: *StencilCodeBuf, base: u8, disp: i32) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xFF);
        self.modrmDisp(4, base, disp);
    }
    pub fn leaRipRel(self: *StencilCodeBuf, dst: u8) u32 {
        self.rexOpt(1, dst, 0, 0, true);
        self.b(0x8D);
        self.b(0x05 | ((dst & 7) << 3));
        const po: u32 = @intCast(self.pos);
        self.i32le(0);
        return po;
    }
    pub fn jmpRel32Off(self: *StencilCodeBuf, tgt_off: u32) void {
        self.b(0xE9);
        const rel: i64 = @as(i64, tgt_off) - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
    pub fn callRel32Off(self: *StencilCodeBuf, tgt_off: u32) void {
        self.b(0xE8);
        const rel: i64 = @as(i64, tgt_off) - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
    pub fn retInsn(self: *StencilCodeBuf) void {
        self.b(0xC3);
    }

    // Full REX-aware SSE2 encoders (zero AVX, zero FMA, x86_64_v2-safe, xmm0..xmm15!)
    pub fn ssePsMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn ssePsStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x29); // movaps [base+disp], xmm
        self.modrmDisp(xmm, base, disp);
    }
    pub fn ssePsRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(op_byte);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn shufPsRR(self: *StencilCodeBuf, dst: u8, src: u8, imm: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0xC6);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
        self.b(imm);
    }
    pub fn cmpPsRR(self: *StencilCodeBuf, dst: u8, src: u8, imm: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0xC2);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
        self.b(imm);
    }
    pub fn ssePdRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0x66);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(op_byte);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn sseSdMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn sseSdIdx(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    pub fn sseSdStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x11);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn sseSdStoreIdx(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, xmm: u8) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F);
        self.b(0x11);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    pub fn sseSdRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(op_byte);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn ucomisdRR(self: *StencilCodeBuf, a: u8, b_x: u8) void {
        self.b(0x66);
        self.rexOpt(0, a, 0, b_x, false);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0 | ((a & 7) << 3) | (b_x & 7));
    }
    pub fn ucomisdMem(self: *StencilCodeBuf, xmm: u8, base: u8, disp: i32) void {
        self.b(0x66);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x2E);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn sseSsMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn sseSsIdx(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    pub fn sseSsStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x11);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn sseSsStoreIdx(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, xmm: u8) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F);
        self.b(0x11);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    pub fn sseSsRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(op_byte);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn ucomissRR(self: *StencilCodeBuf, a: u8, b_x: u8) void {
        self.rexOpt(0, a, 0, b_x, false);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0 | ((a & 7) << 3) | (b_x & 7));
    }
    pub fn ucomissMem(self: *StencilCodeBuf, xmm: u8, base: u8, disp: i32) void {
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x2E);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn movqXmmFromGpr(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0x66);
        self.rexOpt(1, xmm, 0, gpr, true);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn movqGprFromXmm(self: *StencilCodeBuf, gpr: u8, xmm: u8) void {
        self.b(0x66);
        self.rexOpt(1, xmm, 0, gpr, true);
        self.b(0x0F);
        self.b(0x7E);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn movdXmmFromGpr(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0x66);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn movdGprFromXmm(self: *StencilCodeBuf, gpr: u8, xmm: u8) void {
        self.b(0x66);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F);
        self.b(0x7E);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn cvtsi2sdR32(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F);
        self.b(0x2A);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn cvtsi2sdR64(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0xF2);
        self.rexOpt(1, xmm, 0, gpr, true);
        self.b(0x0F);
        self.b(0x2A);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn cvtsi2ssR32(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F);
        self.b(0x2A);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn cvtsd2ssRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0x5A);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn cvtss2sdRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0x5A);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn cvttss2siR32(self: *StencilCodeBuf, dst: u8, xmm: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, xmm, false);
        self.b(0x0F);
        self.b(0x2C);
        self.b(0xC0 | ((dst & 7) << 3) | (xmm & 7));
    }
    pub fn cvttsd2siR32(self: *StencilCodeBuf, dst: u8, xmm: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, xmm, false);
        self.b(0x0F);
        self.b(0x2C);
        self.b(0xC0 | ((dst & 7) << 3) | (xmm & 7));
    }
    pub fn sqrtsdRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0x51);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn sqrtssRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0x51);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn addR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x01);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn andR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x21);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn orR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x09);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn xorR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x31);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn imulR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0xAF);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn imulR32R32Imm(self: *StencilCodeBuf, dst: u8, src: u8, imm: i32) void {
        self.rexOpt(0, dst, 0, src, false);
        if (imm >= -128 and imm <= 127) {
            self.b(0x6B);
            self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x69);
            self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.i32le(imm);
        }
    }
    pub fn bsrR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0xBD);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn idivR32(self: *StencilCodeBuf, divisor: u8) void {
        self.rexOpt(0, 0, 0, divisor, false);
        self.b(0xF7);
        self.b(0xF8 | (divisor & 7));
    }
    pub fn pushR64(self: *StencilCodeBuf, r: u8) void {
        if (r >= 8) self.b(0x41);
        self.b(0x50 | (r & 7));
    }
    pub fn popR64(self: *StencilCodeBuf, r: u8) void {
        if (r >= 8) self.b(0x41);
        self.b(0x58 | (r & 7));
    }
    pub fn canonF64XmmInPlace(self: *StencilCodeBuf, xr: u8) void {
        self.ucomisdRR(xr, xr);
        self.b(0x7B); // jnp rel8
        const j_off = self.pos;
        self.b(0);
        self.movImm64(R_RAX, types.CANON_NAN_F64);
        self.movqXmmFromGpr(xr, R_RAX);
        if (j_off < self.buf.len) self.buf[j_off] = @intCast(self.pos - (j_off + 1));
    }
    pub fn canonF32XmmInPlace(self: *StencilCodeBuf, xr: u8) void {
        self.ucomissRR(xr, xr);
        self.b(0x7B); // jnp rel8
        const j_off = self.pos;
        self.b(0);
        self.movImm32z(R_RAX, types.CANON_NAN_F32);
        self.movdXmmFromGpr(xr, R_RAX);
        if (j_off < self.buf.len) self.buf[j_off] = @intCast(self.pos - (j_off + 1));
    }
    pub fn canonVec4XmmInPlace(self: *StencilCodeBuf, xr: u8) void {
        // Uses xmm1, xmm2, rax as scratch (xr must NOT be xmm1 or xmm2!).
        std.debug.assert(xr != 1 and xr != 2);
        self.ssePsRR(0x28, 1, xr); // movaps xmm1, xr
        self.cmpPsRR(1, xr, 0); // cmpps xmm1, xr, 0 (EQ -> all-1s if ordered)
        self.ssePsRR(0x54, xr, 1); // andps xr, xmm1
        self.movImm32z(R_RAX, types.CANON_NAN_F32);
        self.movdXmmFromGpr(2, R_RAX);
        self.shufPsRR(2, 2, 0x00);
        self.ssePsRR(0x55, 1, 2); // andnps xmm1, xmm2
        self.ssePsRR(0x56, xr, 1); // orps xr, xmm1
    }
    pub fn emitFlushPlan(self: *StencilCodeBuf, plan: *const FlushPlan) void {
        // Flush all dirty pinned scalar GPRs back to [r13 + reg*8].
        var gi: usize = 0;
        while (gi < plan.gpr_len) : (gi += 1) {
            const g = plan.gprs[gi];
            if ((plan.dirty_gpr_mask & (@as(u16, 1) << @intCast(g.phys))) != 0) {
                self.storeR64(R_VALS, @as(i32, g.bc_reg) * 8, g.phys);
            }
        }
        // Check if any dirty vec/vreg needs fs.vregs pointer in %rax or %r10.
        var need_vregs = false;
        var xi: usize = 0;
        while (xi < plan.xmm_len) : (xi += 1) {
            const x = plan.xmms[xi];
            if (x.kind.isVec() and (plan.dirty_xmm_mask & (@as(u16, 1) << @intCast(x.phys))) != 0) {
                need_vregs = true;
                break;
            }
        }
        if (plan.dirty_vreg_len > 0 or plan.pack_len > 0) need_vregs = true;
        // Flush all dirty pinned scalar XMMs first (with lazy +qNaN canonicalization!).
        xi = 0;
        while (xi < plan.xmm_len) : (xi += 1) {
            const x = plan.xmms[xi];
            const bit = @as(u16, 1) << @intCast(x.phys);
            if ((plan.dirty_xmm_mask & bit) == 0) continue;
            const unwashed = (plan.xmm_unwashed_nan_mask & bit) != 0;
            if (x.kind == .f64) {
                if (unwashed) self.canonF64XmmInPlace(x.phys);
                self.sseSdStore(R_VALS, @as(i32, x.bc_reg) * 8, x.phys);
            } else if (x.kind == .f32) {
                if (unwashed) self.canonF32XmmInPlace(x.phys);
                self.movdGprFromXmm(R_RAX, x.phys);
                self.storeR64(R_VALS, @as(i32, x.bc_reg) * 8, R_RAX);
            }
        }
        if (need_vregs) {
            // Load fs.vregs into %r11 (preserving %r10 in case cold path doesn't care; cold exits clobber r10/r11 freely).
            const vr = if (plan.has_vregs_base_r10) R_R10 else R_R11;
            if (!plan.has_vregs_base_r10) self.loadR64(vr, R_FS, OFF_FS_VREGS);
            // Wash any non-pinned dirty vregs written inside the loop without per-op canon.
            var vi: usize = 0;
            while (vi < plan.dirty_vreg_len) : (vi += 1) {
                const vslot = plan.dirty_vregs[vi];
                if (vslot == NO_REG8) continue;
                self.ssePsMem(0x28, 0, vr, @as(i32, vslot) * 16);
                self.canonVec4XmmInPlace(0);
                self.ssePsStore(vr, @as(i32, vslot) * 16, 0);
            }
            // Write deferred inline vreg handles back to vals[] / tags[] on loop exit.
            if (plan.pack_len > 0) {
                self.loadR64(R_R9, R_FS, OFF_FS_CUR_VREG_BASE);
                var pi: usize = 0;
                while (pi < plan.pack_len) : (pi += 1) {
                    const pbc = plan.pack_bc[pi];
                    if (pbc == NO_REG8) continue;
                    self.movR64R64(R_RAX, R_R9);
                    if (plan.pack_vidx[pi] != 0) self.aluR64Imm(0, R_RAX, plan.pack_vidx[pi]);
                    self.b(0x48);
                    self.b(0x0F);
                    self.b(0xBA);
                    self.b(0xE8);
                    self.b(63); // btsq $63, %rax
                    self.storeR64(R_VALS, @as(i32, pbc) * 8, R_RAX);
                    self.storeImm8(R_TAGS, @intCast(pbc), plan.pack_tag[pi]);
                }
            }
            // Flush pinned wide vectors back to vregs[v_idx*16] + vals[bc_reg] + tags[bc_reg].
            xi = 0;
            while (xi < plan.xmm_len) : (xi += 1) {
                const x = plan.xmms[xi];
                const bit = @as(u16, 1) << @intCast(x.phys);
                if (!x.kind.isVec() or (plan.dirty_xmm_mask & bit) == 0) continue;
                if ((plan.xmm_unwashed_nan_mask & bit) != 0) self.canonVec4XmmInPlace(x.phys);
                self.ssePsStore(vr, @as(i32, x.v_idx) * 16, x.phys);
                if (x.kind == .vec3f) {
                    self.storeImm32_32(vr, @as(i32, x.v_idx) * 16 + 12, 0);
                }
                self.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                if (x.v_idx != 0) self.aluR64Imm(0, R_RAX, x.v_idx);
                // btsq $63, %rax (sets VREG_INLINE_BIT with zero scratch register clobber!)
                self.b(0x48);
                self.b(0x0F);
                self.b(0xBA);
                self.b(0xE8);
                self.b(63);
                self.storeR64(R_VALS, @as(i32, x.bc_reg) * 8, R_RAX);
                self.storeImm8(R_TAGS, @intCast(x.bc_reg), @intFromEnum(x.kind.toValTag()));
            }
        }
    }
    pub fn canonF64Xmm0AndStore(self: *StencilCodeBuf, dst_disp: i32) void {
        self.canonF64XmmInPlace(0);
        self.sseSdStore(R_VALS, dst_disp, 0);
    }
    pub fn canonF32Xmm0AndStore(self: *StencilCodeBuf, dst_disp: i32) void {
        self.canonF32XmmInPlace(0);
        self.movdGprFromXmm(R_RAX, 0);
        self.storeR64(R_VALS, dst_disp, R_RAX);
    }
    pub fn emitSseArithStepF64(self: *StencilCodeBuf, ak: ArithKind, xmm: u8, disp: i32) void {
        const opb: u8 = switch (ak) {
            .add_f64 => 0x58,
            .sub_f64 => 0x5C,
            else => 0x59,
        };
        self.sseSdMem(opb, xmm, R_VALS, disp);
    }
    pub fn emitSseArithStepF32(self: *StencilCodeBuf, ak: ArithKind, xmm: u8, disp: i32) void {
        const opb: u8 = switch (ak) {
            .add_f32 => 0x58,
            .sub_f32 => 0x5C,
            else => 0x59,
        };
        self.sseSsMem(opb, xmm, R_VALS, disp);
    }
    pub fn emitSseArithStepF64RR(self: *StencilCodeBuf, ak: ArithKind, dst: u8, src: u8) void {
        const opb: u8 = switch (ak) {
            .add_f64 => 0x58,
            .sub_f64 => 0x5C,
            else => 0x59,
        };
        self.sseSdRR(opb, dst, src);
    }
    pub fn emitSseArithStepF32RR(self: *StencilCodeBuf, ak: ArithKind, dst: u8, src: u8) void {
        const opb: u8 = switch (ak) {
            .add_f32 => 0x58,
            .sub_f32 => 0x5C,
            else => 0x59,
        };
        self.sseSsRR(opb, dst, src);
    }
    pub fn emitMovImm64SelfFixup(self: *StencilCodeBuf, alloc: std.mem.Allocator, dst: u8) !usize {
        self.rexOpt(1, 0, 0, dst, true);
        self.b(0xB8 | (dst & 7));
        const po: u32 = @intCast(self.pos);
        self.u64le(0);
        try self.self_fixups.append(alloc, .{ .patch_off = po, .exact_off = 0 });
        return self.self_fixups.items.len - 1;
    }
    pub fn canonF64RaxToMem(self: *StencilCodeBuf, base: u8, idx: u8) void {
        // movq %rax, %xmm0; ucomisd %xmm0, %xmm0; jnp +10; movabsq $CANON_NAN_F64, %rax
        self.b(0x66);
        self.b(0x48);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0);
        self.b(0x66);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0);
        self.b(0x7B);
        self.b(0x0A);
        self.movImm64(R_RAX, types.CANON_NAN_F64);
        self.storeIdxR64(base, idx, R_RAX);
    }
    pub fn canonF32EaxToMem(self: *StencilCodeBuf, base: u8, idx: u8) void {
        // movd %eax, %xmm0; ucomiss %xmm0, %xmm0; jnp +5; movl $CANON_NAN_F32, %eax
        self.b(0x66);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0);
        self.b(0x7B);
        self.b(0x05);
        self.movImm32z(R_RAX, types.CANON_NAN_F32);
        self.storeIdxR32(base, idx, R_RAX);
    }

    pub fn emitLeafThunks(self: *StencilCodeBuf) void {
        // Pure-leaf shared thunks (zero island exits, zero RSP drift, 100% Win64 SEH leaf-safe).
        // Never touch %rsi/%rdx/%rcx/%r8/%r9/%rbx or %xmm2..%xmm15!
        //
        // 1. thunk_arr_span_get:
        //    In:  %r10 = container_raw, %rax = container_tag (7=array, 8=span), %r11d = idx (u32)
        //    Out: %r11d = 0 (hit: %rax = val_raw, %r10d = val_tag) | 1 (miss/OOB)
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_arr_span_get = @intCast(self.pos);
        self.movR32R32(R_R11, R_R11); // zero-ext idx to 64-bit
        self.movqXmmFromGpr(0, R_R11); // xmm0 = idx
        self.testR64R64(R_R10, R_R10);
        const g_m1 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
        const g_m2 = self.jccRel32(CC_NE);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
        const g_is_arr = self.jccRel32(CC_E);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
        const g_m3 = self.jccRel32(CC_NE);
        // Span<T> / ReadSpan<T>
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.span_obj));
        const g_m4 = self.jccRel32(CC_NE);
        self.cmpMem64Imm32(R_R10, OFF_OBJ_SCALARS_LEN, 2);
        const g_m5 = self.jccRel32(CC_B);
        self.cmpMem64Imm32(R_R10, OFF_OBJ_EDGES_LEN, 1);
        const g_m6 = self.jccRel32(CC_B);
        self.loadR64(R_R11, R_R10, OFF_OBJ_SCALARS_PTR);
        self.testMem64Imm32(R_R11, 8, 1); // live bit
        const g_m7 = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R11, 0); // start | (len << 32)
        self.movR32R32(R_R11, R_RAX); // start (zero-ext)
        self.movqXmmFromGpr(1, R_R11); // xmm1 = start
        self.shrR64Imm8(R_RAX, 32); // len (zero-ext)
        self.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
        self.loadR64(R_R10, R_R10, 0); // backing GcArray
        self.testR64R64(R_R10, R_R10);
        const g_m8 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
        const g_m9 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const g_m10 = self.jccRel32(CC_NE);
        // Check idx < len
        self.movqGprFromXmm(R_R11, 0);
        self.cmpR64R64(R_R11, R_RAX);
        const g_m11 = self.jccRel32(CC_AE);
        // Check start + len <= arr.aux_u32
        self.movqGprFromXmm(R_R11, 1);
        self.addR64R64(R_RAX, R_R11);
        self.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_RAX, R_R11);
        const g_m12 = self.jccRel32(CC_A);
        // eff_idx = start + idx -> %r11
        self.movqGprFromXmm(R_R11, 1);
        self.movqGprFromXmm(R_RAX, 0);
        self.addR64R64(R_R11, R_RAX);
        const g_have_arr = self.jmpRel32();
        // GcArray path
        self.patchRel32Here(g_is_arr);
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const g_m13 = self.jccRel32(CC_NE);
        self.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_R11, R_RAX);
        const g_m14 = self.jccRel32(CC_AE);
        // Have validated (%r10 = arr, %r11 = eff_idx)
        self.patchRel32Here(g_have_arr);
        self.loadR64(R_RAX, R_R10, OFF_OBJ_AUX_U64);
        self.aluR64Imm(7, R_RAX, 6); // i32
        const gk_i32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 7); // u32
        const gk_u32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 11); // f64
        const gk_f64 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 8); // f32
        const gk_f32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 1); // u8
        const gk_u8 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 3); // bool
        const gk_bool = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 12); // packed_ref
        const g_m15 = self.jccRel32(CC_NE);
        // packed_ref
        self.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
        self.loadIdxR64(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.ref));
        self.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
        self.testR64R64(R_RAX, R_RAX);
        self.cmovccR32R32(0x44, R_R10, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // i32
        self.patchRel32Here(gk_i32);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxR32(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.i32));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // u32
        self.patchRel32Here(gk_u32);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxR32(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.u32));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // f32
        self.patchRel32Here(gk_f32);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxR32(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.f32));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // f64
        self.patchRel32Here(gk_f64);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxR64(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.f64));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // u8 -> u32
        self.patchRel32Here(gk_u8);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxU8z(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.u32));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // bool
        self.patchRel32Here(gk_bool);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxU8z(R_R11, R_R10, R_R11);
        self.xorR32R32(R_RAX, R_RAX);
        self.testR32R32(R_R11, R_R11);
        self.setccR8(0x95, R_RAX);
        self.movImm32z(R_R10, @intFromEnum(ValTag.bool));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // miss
        inline for (.{ g_m1, g_m2, g_m3, g_m4, g_m5, g_m6, g_m7, g_m8, g_m9, g_m10, g_m11, g_m12, g_m13, g_m14, g_m15 }) |m| {
            self.patchRel32Here(m);
        }
        self.movImm32z(R_R11, 1);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);

        // 2. thunk_arr_span_set:
        //    In:  %r10 = container_raw, %rax = val_raw,
        //         %r11 = idx:u32 | (val_tag:u8 << 32) | (container_tag:u8 << 40)
        //    Out: %r11d = 0 (hit) | 1 (miss/OOB/type-mismatch/frozen)
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_arr_span_set = @intCast(self.pos);
        self.movqXmmFromGpr(1, R_R11); // xmm1 = packed (idx | val_tag<<32 | c_tag<<40)
        self.testR64R64(R_R10, R_R10);
        const s_m1 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
        const s_m2 = self.jccRel32(CC_NE);
        self.movqXmmFromGpr(0, R_RAX); // xmm0 = val_raw
        // Extract container_tag -> %rax
        self.movR64R64(R_RAX, R_R11);
        self.shrR64Imm8(R_RAX, 40);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
        const s_is_arr = self.jccRel32(CC_E);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
        const s_m3 = self.jccRel32(CC_NE);
        // Span<T> (must be live AND mutable; do NOT require backing aux_u32_2 == 0)
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.span_obj));
        const s_m4 = self.jccRel32(CC_NE);
        self.cmpMem64Imm32(R_R10, OFF_OBJ_SCALARS_LEN, 2);
        const s_m5 = self.jccRel32(CC_B);
        self.cmpMem64Imm32(R_R10, OFF_OBJ_EDGES_LEN, 1);
        const s_m6 = self.jccRel32(CC_B);
        self.loadR64(R_R11, R_R10, OFF_OBJ_SCALARS_PTR);
        self.loadR64(R_RAX, R_R11, 8);
        self.andR32Imm32(R_RAX, 3);
        self.aluR32Imm(7, R_RAX, 3); // live && mutable
        const s_m7 = self.jccRel32(CC_NE);
        // Save %r9 (may hold pinned loop GPR) in LoopFrameState — zero RSP drift!
        self.storeR64(R_FS, OFF_FS_STENCIL_SAVE_R9, R_R9);
        self.loadR64(R_R9, R_R11, 0); // start | (len << 32)
        self.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
        self.loadR64(R_R10, R_R10, 0); // backing GcArray
        self.testR64R64(R_R10, R_R10);
        const s_sm8 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
        const s_sm9 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const s_sm10 = self.jccRel32(CC_NE);
        // Check idx < len
        self.movR64R64(R_RAX, R_R9);
        self.shrR64Imm8(R_RAX, 32); // len
        self.movqGprFromXmm(R_R11, 1);
        self.movR32R32(R_R11, R_R11); // idx
        self.cmpR64R64(R_R11, R_RAX);
        const s_sm11 = self.jccRel32(CC_AE);
        // Check start + len <= arr.aux_u32
        self.movR32R32(R_R9, R_R9); // start (zero-ext)
        self.addR64R64(R_RAX, R_R9); // start + len
        self.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_RAX, R_R11);
        const s_sm12 = self.jccRel32(CC_A);
        // eff_idx = start + idx -> %r11, restore %r9
        self.movqGprFromXmm(R_R11, 1);
        self.movR32R32(R_R11, R_R11);
        self.addR64R64(R_R11, R_R9);
        self.loadR64(R_R9, R_FS, OFF_FS_STENCIL_SAVE_R9);
        const s_have_arr = self.jmpRel32();
        inline for (.{ s_sm8, s_sm9, s_sm10, s_sm11, s_sm12 }) |sm| {
            self.patchRel32Here(sm);
        }
        self.loadR64(R_R9, R_FS, OFF_FS_STENCIL_SAVE_R9);
        const s_sm_out = self.jmpRel32();
        // GcArray path
        self.patchRel32Here(s_is_arr);
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const s_m13 = self.jccRel32(CC_NE);
        self.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
        const s_m14 = self.jccRel32(CC_NE);
        self.movqGprFromXmm(R_R11, 1);
        self.movR32R32(R_R11, R_R11); // idx
        self.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_R11, R_RAX);
        const s_m15 = self.jccRel32(CC_AE);
        // Have (%r10 = arr, %r11 = eff_idx, xmm0 = val_raw, xmm1 = packed val_tag<<32)
        self.patchRel32Here(s_have_arr);
        self.loadR64(R_RAX, R_R10, OFF_OBJ_AUX_U64);
        self.aluR64Imm(7, R_RAX, 6);
        const sk_i32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 7);
        const sk_u32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 11);
        const sk_f64 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 8);
        const sk_f32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 1);
        const sk_u8 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 3);
        const sk_bool = self.jccRel32(CC_E);
        const s_m16 = self.jmpRel32();
        // i32
        self.patchRel32Here(sk_i32);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
        const s_mi = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeIdxR32(R_R10, R_R11, R_RAX);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // u32
        self.patchRel32Here(sk_u32);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
        const s_mu = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeIdxR32(R_R10, R_R11, R_RAX);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // f64
        self.patchRel32Here(sk_f64);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
        const s_mf64 = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.canonF64RaxToMem(R_R10, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // f32
        self.patchRel32Here(sk_f32);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
        const s_mf32 = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.canonF32EaxToMem(R_R10, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // u8 (accepts u32 or i32? Match runtime `valToByte`: truncate u32/i32!)
        self.patchRel32Here(sk_u8);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
        const s_u8_ok = self.jccRel32(CC_E);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
        const s_mu8 = self.jccRel32(CC_NE);
        self.patchRel32Here(s_u8_ok);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeIdxU8(R_R10, R_R11, R_RAX);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // bool
        self.patchRel32Here(sk_bool);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.bool));
        const s_mb = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.testR64R64(R_RAX, R_RAX);
        self.setccR8(0x95, R_RAX);
        self.andR32Imm32(R_RAX, 1);
        self.storeIdxU8(R_R10, R_R11, R_RAX);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // miss
        inline for (.{ s_m1, s_m2, s_m3, s_m4, s_m5, s_m6, s_m7, s_sm_out, s_m13, s_m14, s_m15, s_m16, s_mi, s_mu, s_mf64, s_mf32, s_mu8, s_mb }) |m| {
            self.patchRel32Here(m);
        }
        self.movImm32z(R_R11, 1);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
    }

    pub fn emitCallRetThunks(self: *StencilCodeBuf, alloc: std.mem.Allocator, mod: *const bc.VerifiedModule, epoch: u64, hook_info: HotHookCheckInfo) !void {
        // Reserve 4-byte-per-function entry offset table inside slab (patched after Phase 1).
        while ((self.pos & 15) != 0) self.b(0x90);
        self.fn_table_off = @intCast(self.pos);
        const tbl_bytes = mod.functions.len * 4;
        var bi: usize = 0;
        while (bi < tbl_bytes) : (bi += 1) self.b(0xFF);

        // ------------------------------------------------------------------
        // thunk_call_intra (entered via `jmp` from stencilEmitInst; %rsi..%rbx free!)
        //   Caller pre-filled: fs.callee_idx, fs.arg_base, fs.argc, fs.dst,
        //                      fs.blk_start, fs.blk_cost
        //   Regs in: %r8d = call_pc, %r9 = caller_ret_addr
        //   Handles BOTH pure-scalar AND ref/OOP/vtable-IC intra-module calls!
        // ------------------------------------------------------------------
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_call_intra = @intCast(self.pos);
        self.cmpMem8Imm8(R_FS, OFF_FS_VREGS_EVER_ACTIVE, 0);
        const c_m1 = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_FS, OFF_FS_VM);
        self.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
        const c_m2 = self.jccRel32(CC_NE);
        self.movImm64(R_RAX, @intFromPtr(mod));
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
        const c_m3 = self.jccRel32(CC_NE);
        self.movImm64(R_RAX, epoch);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
        const c_m4 = self.jccRel32(CC_NE);
        self.cmpMem64Imm32(R_R10, OFF_VM_HOT_PATCHES, 0);
        const c_m5 = self.jccRel32(CC_NE);
        self.loadR32(R_RAX, R_R10, OFF_VM_DEPTH);
        self.cmpR32Mem(R_RAX, R_FS, OFF_FS_DEPTH_LIMIT);
        const c_m6 = self.jccRel32(CC_AE);
        self.loadR64(R_RAX, R_R10, OFF_VM_CF_SP);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_CF_FRAMES_LEN);
        const c_m7 = self.jccRel32(CC_AE);

        // Lookup slab entry offset: fn_table[callee_idx]
        self.loadR32(R_RDX, R_FS, OFF_FS_CALLEE_IDX);
        self.aluR32Imm(7, R_RDX, @intCast(mod.functions.len));
        const c_m8 = self.jccRel32(CC_AE);
        const tbl_fix = try self.emitMovImm64SelfFixup(alloc, R_RSI);
        self.self_fixups.items[tbl_fix].exact_off = self.fn_table_off;
        self.loadIdxR32Scale(R_RBX, R_RSI, R_RDX, 2); // %ebx = callee_entry_off
        self.aluR32Imm(7, R_RBX, -1);
        const c_m9 = self.jccRel32(CC_E);

        // %rsi = &mod.functions[callee_idx]
        self.movR64R64(R_RAX, R_RDX);
        self.imulR64Imm(R_RAX, R_RAX, @sizeOf(bc.VerifiedFunction));
        self.movImm64(R_RSI, @intFromPtr(mod.functions.ptr));
        self.addR64R64(R_RSI, R_RAX);

        // Require vreg_stride == 0, has_uninit_nonparam_scalars == 0, argc == param_count
        self.cmpMem16Imm(R_RSI, OFF_FN_VREG_STRIDE, 0);
        const c_m10 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_RSI, OFF_FN_HAS_UNINIT_NONPARAM, 0);
        const c_m11 = self.jccRel32(CC_NE);
        self.loadU16z(R_RCX_TMP, R_FS, OFF_FS_ARGC);
        self.loadU16z(R_RAX, R_RSI, OFF_FN_PARAM_COUNT);
        self.cmpR32R32(R_RCX_TMP, R_RAX);
        const c_m12 = self.jccRel32(CC_NE);

        // Check budget: fs.phys_ops + fs.blk_cost + callee_blocks[0].phys_cost <= fs.phys_limit
        self.loadR64(R_RAX, R_RSI, OFF_FN_BLK_PTR);
        self.loadU16z(R_RAX, R_RAX, @offsetOf(BlockMeta, "phys_cost"));
        self.loadR64(R_R11, R_FS, OFF_FS_BLK_COST);
        self.addR64R64(R_RAX, R_R11);
        self.addR64Mem(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        const c_m13 = self.jccRel32(CC_A);

        // Check reg_file.sp + aligned_rc <= reg_file.scalars.len
        self.loadU16z(R_RAX, R_RSI, OFF_FN_REG_COUNT);
        self.aluR32Imm(0, R_RAX, 1);
        self.andR32Imm32(R_RAX, 0xFFFF_FFFE); // aligned_rc
        self.loadR64(R_R11, R_R10, OFF_VM_REG_SP); // callee_base_sp
        self.addR64R64(R_RAX, R_R11); // new_sp
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_REG_SCALARS_LEN);
        const c_m14 = self.jccRel32(CC_A);

        // Check ActiveRegFrame capacity if not elidable pure frame
        // xmm0 = callee_base_sp, xmm1 = new_sp
        self.movqXmmFromGpr(0, R_R11);
        self.movqXmmFromGpr(1, R_RAX);
        self.loadU8z(R_RAX, R_RSI, OFF_FN_PURE_FRAME);
        self.testR32R32(R_RAX, R_RAX);
        const c_chk_af = self.jccRel32(CC_E);
        self.loadU8z(R_RAX, R_RSI, OFF_FN_CAN_ELIDE_AF);
        self.testR32R32(R_RAX, R_RAX);
        const c_chk_af2 = self.jccRel32(CC_E);
        self.movImm64(R_RAX, epoch);
        self.aluR64Imm(7, R_RAX, 1);
        const c_af_ok = self.jccRel32(CC_E);
        self.patchRel32Here(c_chk_af);
        self.patchRel32Here(c_chk_af2);
        self.loadR64(R_RAX, R_R10, OFF_VM_REG_FRAMES_LEN);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_REG_FRAMES_CAP);
        const c_m15 = self.jccRel32(CC_AE);
        self.patchRel32Here(c_af_ok);

        // Compute c_vals (%xmm2) and c_tags (%xmm3) and verify arg refs fit in call_ready_ref_mask.masks[0]!
        self.movR64R64(R_RAX, R_R11);
        self.shlR64Imm8(R_RAX, 3);
        self.addR64Mem(R_RAX, R_R10, OFF_VM_REG_SCALARS_PTR); // c_vals
        self.movqXmmFromGpr(2, R_RAX);
        self.addR64Mem(R_R11, R_R10, OFF_VM_REG_TAGS_PTR); // c_tags
        self.movqXmmFromGpr(3, R_R11);
        // Save %r8 (call_pc) & %r9 (ret_addr) inside xmm0/xmm1 high? Use stack? No, save %r8/%r9 in fs? No, keep %r8/%r9 untouched:
        // Copy loop uses %rax (val/tmp), %rcx (k), %r11 (src_off -> dst), %r10 (vm).
        self.loadU16z(R_R11, R_FS, OFF_FS_ARG_BASE);
        self.loadU16z(R_RCX_TMP, R_FS, OFF_FS_ARGC);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_args_done = self.jccRel32(CC_E);
        // Check pure callee rejects any non-null managed ref arg; non-pure requires bit in call_ready_ref_mask.masks[0]
        const c_arg_loop = @as(u32, @intCast(self.pos));
        self.aluR32Imm(5, R_RCX_TMP, 1); // k = argc-1 .. 0
        self.movR64R64(R_RAX, R_R11);
        self.addR64R64(R_RAX, R_RCX_TMP); // arg_base + k
        // Load tag -> %r10d temporarily? Reload vm after loop!
        self.loadIdxU8Scale(R_R10, R_TAGS, R_RAX, 0);
        // Store tag to c_tags[k]
        self.movqGprFromXmm(R_RAX, 3);
        self.storeIdxU8Scale(R_RAX, R_RCX_TMP, 0, R_R10);
        // Load val -> %rax
        self.movR64R64(R_RAX, R_R11);
        self.addR64R64(R_RAX, R_RCX_TMP);
        self.loadIdxR64Scale(R_RAX, R_VALS, R_RAX, 3);
        // Store val to c_vals[k]
        self.movqGprFromXmm(R_R10, 2);
        self.storeIdxR64(R_R10, R_RCX_TMP, R_RAX);
        // Check if managed ref & non-null
        self.testR64R64(R_RAX, R_RAX);
        const c_arg_next1 = self.jccRel32(CC_E);
        self.movqGprFromXmm(R_R10, 3);
        self.loadIdxU8Scale(R_R10, R_R10, R_RCX_TMP, 0); // tag
        self.aluR32Imm(7, R_R10, 15);
        const c_arg_next2 = self.jccRel32(CC_A);
        self.movImm32z(R_RAX, 0xC3E0);
        self.btR32R32(R_RAX, R_R10);
        const c_arg_next3 = self.jccRel32(CC_AE); // not ref
        // Non-null managed ref at arg k: reject pure callee, or k >= 64, or bit k unset in call_ready_ref_mask.masks[0]
        self.cmpMem8Imm8(R_RSI, OFF_FN_PURE_FRAME, 0);
        const c_m16 = self.jccRel32(CC_NE);
        self.aluR32Imm(7, R_RCX_TMP, 64);
        const c_m17 = self.jccRel32(CC_AE);
        self.loadR64(R_RAX, R_RSI, OFF_FN_CALL_READY_MASK);
        self.btR64R64(R_RAX, R_RCX_TMP);
        const c_m18 = self.jccRel32(CC_AE);
        self.patchRel32Here(c_arg_next1);
        self.patchRel32Here(c_arg_next2);
        self.patchRel32Here(c_arg_next3);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_back = self.jccRel32(CC_NE);
        {
            const rel: i64 = @as(i64, c_arg_loop) - (@as(i64, c_back) + 4);
            std.mem.writeInt(i32, self.buf[c_back..][0..4], @intCast(rel), .little);
        }
        self.patchRel32Here(c_args_done);

        // Reload %r10 = vm (all checks passed -> COMMIT!)
        self.loadR64(R_R10, R_FS, OFF_FS_VM);
        self.movqGprFromXmm(R_RAX, 1); // new_sp
        self.storeR64(R_R10, OFF_VM_REG_SP, R_RAX);
        // fs.phys_ops += fs.blk_cost
        self.loadR64(R_RAX, R_FS, OFF_FS_BLK_COST);
        self.addR64Mem(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);

        // Seed c_tags[argc .. callee.reg_count - 1] from callee.entry_tags (8 B qwords, byte tail).
        self.loadU16z(R_RCX_TMP, R_FS, OFF_FS_ARGC);
        self.loadU16z(R_R11, R_RSI, OFF_FN_REG_COUNT);
        self.cmpR32R32(R_RCX_TMP, R_R11);
        const c_tags_done = self.jccRel32(CC_AE);
        self.loadR64(R_RAX, R_RSI, OFF_FN_ENTRY_TAGS_PTR); // src tags
        self.movqGprFromXmm(R_RDX, 3); // dst c_tags
        // Qword loop while (rcx + 8 <= r11)
        const c_tq_chk = @as(u32, @intCast(self.pos));
        self.leaR64(R_R10, R_RCX_TMP, 8);
        self.cmpR32R32(R_R10, R_R11);
        const c_tq_done = self.jccRel32(CC_A);
        self.loadIdxR64Scale(R_R10, R_RAX, R_RCX_TMP, 0);
        self.rexOpt(1, R_R10, R_RCX_TMP, R_RDX, true);
        self.b(0x89);
        self.modrmSib(R_R10, R_RDX, R_RCX_TMP, 0); // movq %r10, (%rdx, %rcx, 1)
        self.aluR32Imm(0, R_RCX_TMP, 8);
        const c_tq_back = self.jmpRel32();
        {
            const rel: i64 = @as(i64, c_tq_chk) - (@as(i64, c_tq_back) + 4);
            std.mem.writeInt(i32, self.buf[c_tq_back..][0..4], @intCast(rel), .little);
        }
        self.patchRel32Here(c_tq_done);
        self.cmpR32R32(R_RCX_TMP, R_R11);
        const c_tbyte_skip = self.jccRel32(CC_AE);
        const c_tag_loop = @as(u32, @intCast(self.pos));
        self.loadIdxU8Scale(R_R10, R_RAX, R_RCX_TMP, 0);
        self.storeIdxU8Scale(R_RDX, R_RCX_TMP, 0, R_R10);
        self.aluR32Imm(0, R_RCX_TMP, 1);
        self.cmpR32R32(R_RCX_TMP, R_R11);
        const c_tback = self.jccRel32(CC_B);
        {
            const rel: i64 = @as(i64, c_tag_loop) - (@as(i64, c_tback) + 4);
            std.mem.writeInt(i32, self.buf[c_tback..][0..4], @intCast(rel), .little);
        }
        self.patchRel32Here(c_tbyte_skip);
        self.patchRel32Here(c_tags_done);
        self.loadR64(R_R10, R_FS, OFF_FS_VM);

        // Populate VmCallFrame at frames[cf_sp]
        self.loadR64(R_RAX, R_R10, OFF_VM_CF_SP);
        self.imulR64Imm(R_RAX, R_RAX, @sizeOf(call_frames_mod.VmCallFrame));
        self.addR64Mem(R_RAX, R_R10, OFF_VM_CF_FRAMES);
        self.movqGprFromXmm(R_R11, 0);
        self.storeR64(R_RAX, OFF_CF_SP_RESTORE, R_R11);
        self.storeImm8(R_RAX, OFF_CF_WAS_OVERLAPPED, 0);
        self.movImm64(R_R11, @intFromPtr(mod));
        self.storeR64(R_RAX, OFF_CF_CALLER_MOD, R_R11);
        self.loadR64(R_R11, R_FS, OFF_FS_CUR_FUNC);
        self.storeR64(R_RAX, OFF_CF_CALLER_FUNC, R_R11);
        self.loadR32(R_R11, R_FS, OFF_FS_CUR_FN_IDX);
        self.storeR32(R_RAX, OFF_CF_CALLER_FN_IDX, R_R11);
        self.loadR64(R_R11, R_FS, OFF_FS_OPS_BASE);
        self.movR32R32(R_RCX_TMP, R_R8);
        self.leaR64Idx(R_R11, R_R11, R_RCX_TMP, 3, 8); // return_ip = ops_base + (call_pc + 1) * 8
        self.storeR64(R_RAX, OFF_CF_RETURN_IP, R_R11);
        self.storeR32(R_RAX, OFF_CF_CALL_PC, R_R8);
        self.loadU16z(R_R11, R_FS, OFF_FS_DST);
        self.storeR16(R_RAX, OFF_CF_DST_REG, R_R11);
        self.loadR64(R_R11, R_FS, OFF_FS_CUR_BASE_SP);
        self.storeR64(R_RAX, OFF_CF_CALLER_BASE_SP, R_R11);
        self.storeR64(R_RAX, OFF_CF_CALLER_SCALARS, R_VALS);
        self.storeR64(R_RAX, OFF_CF_CALLER_TAGS, R_TAGS);
        self.loadU16z(R_R11, R_FS, OFF_FS_CUR_REG_COUNT);
        self.storeR16(R_RAX, OFF_CF_CALLER_REG_CNT, R_R11);
        self.loadR64(R_R11, R_FS, OFF_FS_CUR_FRAME_IDX);
        self.storeR64(R_RAX, OFF_CF_CALLER_FRAME_IDX, R_R11);
        self.loadU8z(R_R11, R_FS, OFF_FS_CUR_PURE);
        self.storeU8(R_RAX, OFF_CF_CALLER_PURE, R_R11);
        self.loadR64(R_R11, R_R10, OFF_VM_BORROWS_LEN);
        self.storeR64(R_RAX, OFF_CF_BORROW_MARK, R_R11);
        self.loadR64(R_R11, R_R10, OFF_VM_BVS_LEN);
        self.storeR64(R_RAX, OFF_CF_BV_MARK, R_R11);
        self.storeImm32_32(R_RAX, OFF_CF_HOT_SLOT, 0xFFFF_FFFF);
        self.storeR64(R_RAX, OFF_CF_STENCIL_RET, R_R9);
        self.movImm64(R_R11, epoch);
        self.storeR64(R_RAX, OFF_CF_STENCIL_EPOCH, R_R11);

        // Push ActiveRegFrame iff not elidable pure frame
        self.loadU8z(R_RCX_TMP, R_RSI, OFF_FN_PURE_FRAME);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_push_af1 = self.jccRel32(CC_E);
        self.loadU8z(R_RCX_TMP, R_RSI, OFF_FN_CAN_ELIDE_AF);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_push_af2 = self.jccRel32(CC_E);
        self.movImm64(R_R11, epoch);
        self.aluR64Imm(7, R_R11, 1);
        const c_push_af3 = self.jccRel32(CC_NE);
        // Elided pure frame!
        self.storeImm8(R_RAX, OFF_CF_PUSHED_AF, 0);
        self.storeImm32_64(R_FS, OFF_FS_CUR_FRAME_IDX, -1);
        self.storeImm8(R_FS, OFF_FS_CUR_PURE, 1);
        self.leaR64(R_R11, R_RSI, OFF_FN_MAY_HOLD_REF);
        self.storeR64(R_FS, OFF_FS_CUR_MASK, R_R11);
        const c_af_done = self.jmpRel32();
        // Push ActiveRegFrame (inline_mask_idx = 0xFFFF)
        self.patchRel32Here(c_push_af1);
        self.patchRel32Here(c_push_af2);
        self.patchRel32Here(c_push_af3);
        self.storeImm8(R_RAX, OFF_CF_PUSHED_AF, 1);
        self.loadR64(R_RDX, R_R10, OFF_VM_REG_FRAMES_LEN);
        self.storeR64(R_FS, OFF_FS_CUR_FRAME_IDX, R_RDX);
        self.leaR64(R_R11, R_RDX, 1);
        self.storeR64(R_R10, OFF_VM_REG_FRAMES_LEN, R_R11);
        self.imulR64Imm(R_RDX, R_RDX, @sizeOf(reg_file_mod.ActiveRegFrame));
        self.addR64Mem(R_RDX, R_R10, OFF_VM_REG_FRAMES_PTR);
        self.movqGprFromXmm(R_R11, 0); // callee_base_sp
        self.storeR64(R_RDX, OFF_AF_BASE, R_R11);
        self.loadU8z(R_RCX_TMP, R_RSI, OFF_FN_PURE_FRAME);
        self.storeU8(R_RDX, OFF_AF_PURE, R_RCX_TMP);
        self.storeU8(R_FS, OFF_FS_CUR_PURE, R_RCX_TMP);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_af_p = self.jccRel32(CC_NE);
        self.leaR64(R_R11, R_RSI, OFF_FN_CALL_READY_MASK);
        const c_af_m = self.jmpRel32();
        self.patchRel32Here(c_af_p);
        self.leaR64(R_R11, R_RSI, OFF_FN_MAY_HOLD_REF);
        self.patchRel32Here(c_af_m);
        self.storeR64(R_RDX, OFF_AF_MASK, R_R11);
        self.storeR64(R_FS, OFF_FS_CUR_MASK, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.storeR64(R_RDX, OFF_AF_OVERFLOW, R_R11);
        self.storeImm8(R_RDX, OFF_AF_IS_OVERFLOW, 0);
        self.storeR64(R_RDX, OFF_AF_VREG_BASE, R_R11);
        self.storeR16(R_RDX, OFF_AF_VREG_STRIDE, R_R11);
        self.loadU16z(R_R11, R_RSI, OFF_FN_REG_COUNT);
        self.storeR16(R_RDX, OFF_AF_REG_COUNT, R_R11);
        self.storeImm16(R_RDX, OFF_AF_INLINE_MASK_IDX, 0xFFFF);
        self.patchRel32Here(c_af_done);

        // Increment cf_sp & depth
        self.loadR64(R_RAX, R_R10, OFF_VM_CF_SP);
        self.aluR64Imm(0, R_RAX, 1);
        self.storeR64(R_R10, OFF_VM_CF_SP, R_RAX);
        self.loadR32(R_RAX, R_R10, OFF_VM_DEPTH);
        self.aluR32Imm(0, R_RAX, 1);
        self.storeR32(R_R10, OFF_VM_DEPTH, R_RAX);

        // Switch %r13/%r14 and fs metadata to callee!
        self.movqGprFromXmm(R_VALS, 2);
        self.movqGprFromXmm(R_TAGS, 3);
        self.storeR64(R_FS, OFF_FS_SCALARS, R_VALS);
        self.storeR64(R_FS, OFF_FS_TAGS, R_TAGS);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeR64(R_FS, OFF_FS_CUR_BASE_SP, R_RAX);
        self.loadR32(R_RDX, R_FS, OFF_FS_CALLEE_IDX);
        self.cmpR32Mem(R_RDX, R_FS, OFF_FS_CUR_FN_IDX);
        const c_same_fn = self.jccRel32(CC_E);
        self.storeR32(R_FS, OFF_FS_CUR_FN_IDX, R_RDX);
        self.storeR64(R_FS, OFF_FS_CUR_FUNC, R_RSI);
        self.loadU16z(R_RAX, R_RSI, OFF_FN_REG_COUNT);
        self.storeR16(R_FS, OFF_FS_CUR_REG_COUNT, R_RAX);
        self.loadR64(R_RAX, R_RSI, OFF_FN_INST8_PTR);
        self.storeR64(R_FS, OFF_FS_OPS_BASE, R_RAX);
        self.loadR64(R_RAX, R_RSI, OFF_FN_FUSED_PTR);
        self.storeR64(R_FS, OFF_FS_SIDE16_BASE, R_RAX);
        self.loadR64(R_RAX, R_RSI, OFF_FN_AIC_PTR);
        self.storeR64(R_FS, OFF_FS_ARRAY_ICS, R_RAX);
        self.loadR64(R_RAX, R_RSI, OFF_FN_BLK_PTR);
        self.storeR64(R_FS, OFF_FS_BLOCKS, R_RAX);
        self.patchRel32Here(c_same_fn);

        // Jump straight to slab_base + callee_entry_off!
        const base_fix = try self.emitMovImm64SelfFixup(alloc, R_RAX);
        self.self_fixups.items[base_fix].exact_off = 0;
        self.movR32R32(R_RBX, R_RBX);
        self.addR64R64(R_RAX, R_RBX);
        self.jmpReg(R_RAX);

        // Miss trampoline -> IslandSlot.call_push
        inline for (.{ c_m1, c_m2, c_m3, c_m4, c_m5, c_m6, c_m7, c_m8, c_m9, c_m10, c_m11, c_m12, c_m13, c_m14, c_m15, c_m16, c_m17, c_m18 }) |m| {
            self.patchRel32Here(m);
        }
        self.movImm64(R_RAX, @intFromPtr(mod));
        self.storeR64(R_FS, OFF_FS_CALLEE_MOD, R_RAX);
        self.storeImm32_32(R_FS, OFF_FS_HOT_SLOT, 0xFFFF_FFFF);
        self.storeImm8(R_FS, OFF_FS_OVERLAP, 0);
        self.storeImm8(R_FS, OFF_FS_PREPEND_ENV, 0);
        self.storeImm32_64(R_FS, OFF_FS_ENV_OBJ, 0);
        self.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
        self.movR32R32(R_R8, R_R8);
        self.leaR64Idx(R_IP, R_IP, R_R8, 3, 0);
        self.jmpIsland(.call_push);

        // ------------------------------------------------------------------
        // thunk_ret_intra (entered via `jmp` from Op.ret; handles scalar & ref/OOP frames!)
        //   Caller pre-filled: fs.ret_raw, fs.ret_tag, fs.phys_ops (+= bc_cost),
        //                      fs.blk_start, fs.blk_cost
        //   Reg in: %edx = ret_pc
        // ------------------------------------------------------------------
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_ret_intra = @intCast(self.pos);
        self.cmpMem8Imm8(R_FS, OFF_FS_VREGS_EVER_ACTIVE, 0);
        const r_mv = self.jccRel32(CC_NE);
        self.loadU8z(R_RAX, R_FS, OFF_FS_RET_TAG);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f));
        const r_m0 = self.jccRel32(CC_AE);
        self.loadR64(R_R10, R_FS, OFF_FS_VM);
        self.loadR64(R_R9, R_R10, OFF_VM_CF_SP);
        self.cmpR64Mem(R_R9, R_FS, OFF_FS_ENTRY_CF_SP);
        const r_m1 = self.jccRel32(CC_BE);
        self.aluR64Imm(5, R_R9, 1); // next_sp
        self.imulR64Imm(R_RAX, R_R9, @sizeOf(call_frames_mod.VmCallFrame));
        self.loadR64(R_R11, R_R10, OFF_VM_CF_FRAMES);
        self.addR64R64(R_R11, R_RAX); // %r11 = &cf
        self.cmpMem8Imm8(R_R11, OFF_CF_WAS_OVERLAPPED, 0);
        const r_m2 = self.jccRel32(CC_NE);
        self.cmpMem32Imm32(R_R11, OFF_CF_HOT_SLOT, 0xFFFF_FFFF);
        const r_m3 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, OFF_CF_STENCIL_RET);
        self.testR64R64(R_RAX, R_RAX);
        const r_m4 = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R11, OFF_CF_STENCIL_EPOCH);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
        const r_m5 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
        const r_m6 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, OFF_CF_CALLER_MOD);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
        const r_m7 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, OFF_CF_BV_MARK);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_BVS_LEN);
        const r_m8 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, OFF_CF_BORROW_MARK);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_BORROWS_LEN);
        const r_m9 = self.jccRel32(CC_NE);

        // If pushed_active_frame != 0, require top ActiveRegFrame.inline_mask_idx == 0xFFFF
        self.cmpMem8Imm8(R_R11, OFF_CF_PUSHED_AF, 0);
        const r_no_pop_af = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R10, OFF_VM_REG_FRAMES_LEN);
        self.aluR64Imm(5, R_RAX, 1);
        self.imulR64Imm(R_RAX, R_RAX, @sizeOf(reg_file_mod.ActiveRegFrame));
        self.addR64Mem(R_RAX, R_R10, OFF_VM_REG_FRAMES_PTR);
        self.cmpMem16Imm(R_RAX, OFF_AF_INLINE_MASK_IDX, 0xFFFF);
        const r_m10 = self.jccRel32(CC_NE);
        self.patchRel32Here(r_no_pop_af);

        // Check caller ActiveRegFrame (if caller_frame_idx != -1) has inline_mask_idx == 0xFFFF
        self.loadR64(R_RSI, R_R11, OFF_CF_CALLER_FRAME_IDX);
        self.aluR64Imm(7, R_RSI, -1);
        const r_c_pure = self.jccRel32(CC_E);
        self.imulR64Imm(R_RSI, R_RSI, @sizeOf(reg_file_mod.ActiveRegFrame));
        self.addR64Mem(R_RSI, R_R10, OFF_VM_REG_FRAMES_PTR); // %rsi = caller ActiveRegFrame*
        self.cmpMem16Imm(R_RSI, OFF_AF_INLINE_MASK_IDX, 0xFFFF);
        const r_m11 = self.jccRel32(CC_NE);
        self.loadR64(R_RBX, R_RSI, OFF_AF_MASK); // %rbx = caller_mask*
        const r_have_cmask = self.jmpRel32();
        self.patchRel32Here(r_c_pure);
        self.xorR32R32(R_RSI, R_RSI); // null => pure caller frame
        self.loadR64(R_RBX, R_R11, OFF_CF_CALLER_FUNC);
        self.leaR64(R_RBX, R_RBX, OFF_FN_MAY_HOLD_REF);
        self.patchRel32Here(r_have_cmask);

        // If returning non-null managed ref, require non-pure caller & dst_reg bit set in caller_mask!
        self.loadR64(R_RAX, R_FS, OFF_FS_RET_RAW);
        self.testR64R64(R_RAX, R_RAX);
        const r_ref_ok1 = self.jccRel32(CC_E);
        self.loadU8z(R_RAX, R_FS, OFF_FS_RET_TAG);
        self.aluR32Imm(7, R_RAX, 15);
        const r_ref_ok2 = self.jccRel32(CC_A);
        self.movImm32z(R_RCX_TMP, 0xC3E0);
        self.btR32R32(R_RCX_TMP, R_RAX);
        const r_ref_ok3 = self.jccRel32(CC_AE); // not ref
        self.testR64R64(R_RSI, R_RSI);
        const r_m12 = self.jccRel32(CC_E); // ref returned into pure frame -> ret_state!
        self.loadU16z(R_RCX_TMP, R_R11, OFF_CF_DST_REG);
        self.movR32R32(R_RAX, R_RCX_TMP);
        self.shrR64Imm8(R_RAX, 6); // word_idx
        self.andR32Imm32(R_RCX_TMP, 63); // bit_idx
        self.loadIdxR64Scale(R_RAX, R_RBX, R_RAX, 3);
        self.btR64R64(R_RAX, R_RCX_TMP);
        const r_m13 = self.jccRel32(CC_AE); // dst slot not in caller_mask -> ret_state promotes!
        self.patchRel32Here(r_ref_ok1);
        self.patchRel32Here(r_ref_ok2);
        self.patchRel32Here(r_ref_ok3);

        // Check caller next_blk budget: fs.phys_ops + caller_blocks[call_pc + 1].phys_cost <= fs.phys_limit
        self.loadR64(R_RAX, R_R11, OFF_CF_CALLER_FUNC);
        self.loadR64(R_RAX, R_RAX, OFF_FN_BLK_PTR);
        self.loadR32(R_RCX_TMP, R_R11, OFF_CF_CALL_PC);
        self.aluR32Imm(0, R_RCX_TMP, 1);
        self.leaR64Idx(R_RAX, R_RAX, R_RCX_TMP, 2, @offsetOf(BlockMeta, "phys_cost"));
        self.loadU16z(R_RAX, R_RAX, 0);
        self.addR64Mem(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        const r_m14 = self.jccRel32(CC_A);

        // COMMIT POP!
        self.loadR64(R_R9, R_R10, OFF_VM_CF_SP);
        self.aluR64Imm(5, R_R9, 1);
        self.storeR64(R_R10, OFF_VM_CF_SP, R_R9);
        self.cmpMem8Imm8(R_R11, OFF_CF_PUSHED_AF, 0);
        const r_skip_dec_af = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R10, OFF_VM_REG_FRAMES_LEN);
        self.aluR64Imm(5, R_RAX, 1);
        self.storeR64(R_R10, OFF_VM_REG_FRAMES_LEN, R_RAX);
        self.patchRel32Here(r_skip_dec_af);
        self.loadR64(R_RAX, R_R11, OFF_CF_SP_RESTORE);
        self.storeR64(R_R10, OFF_VM_REG_SP, R_RAX);
        self.loadR32(R_RAX, R_R10, OFF_VM_DEPTH);
        self.aluR32Imm(5, R_RAX, 1);
        self.storeR32(R_R10, OFF_VM_DEPTH, R_RAX);

        // Switch %r13/%r14 to caller frame & write return value!
        self.loadR64(R_VALS, R_R11, OFF_CF_CALLER_SCALARS);
        self.loadR64(R_TAGS, R_R11, OFF_CF_CALLER_TAGS);
        self.loadU16z(R_R9, R_R11, OFF_CF_DST_REG);
        self.loadR64(R_RAX, R_FS, OFF_FS_RET_RAW);
        self.storeIdxR64(R_VALS, R_R9, R_RAX);
        self.loadU8z(R_RAX, R_FS, OFF_FS_RET_TAG);
        self.storeIdxU8(R_TAGS, R_R9, R_RAX);

        // Restore fs pointers + caller_mask + caller_pure
        self.storeR64(R_FS, OFF_FS_SCALARS, R_VALS);
        self.storeR64(R_FS, OFF_FS_TAGS, R_TAGS);
        self.loadR64(R_RAX, R_R11, OFF_CF_CALLER_BASE_SP);
        self.storeR64(R_FS, OFF_FS_CUR_BASE_SP, R_RAX);
        self.loadR64(R_RAX, R_R11, OFF_CF_CALLER_FRAME_IDX);
        self.storeR64(R_FS, OFF_FS_CUR_FRAME_IDX, R_RAX);
        self.storeR64(R_FS, OFF_FS_CUR_MASK, R_RBX);
        self.testR64R64(R_RSI, R_RSI);
        const r_set_p = self.jccRel32(CC_E);
        self.loadU8z(R_RAX, R_RSI, OFF_AF_PURE);
        self.storeU8(R_FS, OFF_FS_CUR_PURE, R_RAX);
        const r_set_pd = self.jmpRel32();
        self.patchRel32Here(r_set_p);
        self.storeImm8(R_FS, OFF_FS_CUR_PURE, 1);
        self.patchRel32Here(r_set_pd);

        // Restore caller func fields iff caller_fn_idx != cur_fn_idx
        self.loadR32(R_R9, R_R11, OFF_CF_CALLER_FN_IDX);
        self.cmpR32Mem(R_R9, R_FS, OFF_FS_CUR_FN_IDX);
        const r_same_fn = self.jccRel32(CC_E);
        self.storeR32(R_FS, OFF_FS_CUR_FN_IDX, R_R9);
        self.loadR64(R_R10, R_R11, OFF_CF_CALLER_FUNC);
        self.storeR64(R_FS, OFF_FS_CUR_FUNC, R_R10);
        self.loadU16z(R_RAX, R_R11, OFF_CF_CALLER_REG_CNT);
        self.storeR16(R_FS, OFF_FS_CUR_REG_COUNT, R_RAX);
        self.loadR64(R_RAX, R_R10, OFF_FN_INST8_PTR);
        self.storeR64(R_FS, OFF_FS_OPS_BASE, R_RAX);
        self.loadR64(R_RAX, R_R10, OFF_FN_FUSED_PTR);
        self.storeR64(R_FS, OFF_FS_SIDE16_BASE, R_RAX);
        self.loadR64(R_RAX, R_R10, OFF_FN_AIC_PTR);
        self.storeR64(R_FS, OFF_FS_ARRAY_ICS, R_RAX);
        self.loadR64(R_RAX, R_R10, OFF_FN_BLK_PTR);
        self.storeR64(R_FS, OFF_FS_BLOCKS, R_RAX);
        self.patchRel32Here(r_same_fn);
        self.loadR64(R_RAX, R_R11, OFF_CF_STENCIL_RET);
        self.jmpReg(R_RAX);

        // Miss trampoline -> IslandSlot.ret_state
        inline for (.{ r_mv, r_m0, r_m1, r_m2, r_m3, r_m4, r_m5, r_m6, r_m7, r_m8, r_m9, r_m10, r_m11, r_m12, r_m13, r_m14 }) |m| {
            self.patchRel32Here(m);
        }
        self.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
        self.movR32R32(R_RDX, R_RDX);
        self.leaR64Idx(R_IP, R_IP, R_RDX, 3, 0);
        self.jmpIsland(.ret_state);
    }

    // Branch fixup helpers
    pub fn jmpRel32(self: *StencilCodeBuf) u32 {
        self.b(0xE9);
        const off: u32 = @intCast(self.pos);
        self.i32le(0);
        return off;
    }
    pub fn jccRel32(self: *StencilCodeBuf, cc: u8) u32 {
        self.b(0x0F);
        self.b(cc);
        const off: u32 = @intCast(self.pos);
        self.i32le(0);
        return off;
    }
    pub fn patchRel32Here(self: *StencilCodeBuf, patch_off: u32) void {
        if (patch_off + 4 <= self.buf.len) {
            const rel: i64 = @as(i64, @intCast(self.pos)) - (@as(i64, patch_off) + 4);
            std.mem.writeInt(i32, self.buf[patch_off..][0..4], @intCast(rel), .little);
        }
    }
    pub fn emitColdJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, bc_pc: usize, blk_start: u16, blk_cost: u16, slot: IslandSlot) !void {
        const po = self.jccRel32(cc);
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = slot,
            .flush_plan_idx = self.active_flush_plan_idx,
        });
    }
    pub fn emitColdJmp(self: *StencilCodeBuf, alloc: std.mem.Allocator, bc_pc: usize, blk_start: u16, blk_cost: u16, slot: IslandSlot) !void {
        const po = self.jmpRel32();
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = slot,
            .flush_plan_idx = self.active_flush_plan_idx,
        });
    }
    pub fn emitDeoptTgtJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, bc_pc: usize, blk_start: u16, blk_cost: u16, tgt_pc: usize) !void {
        const po = self.jccRel32(cc);
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = .deopt_tgt,
            .set_deopt_tgt = true,
            .deopt_tgt_pc = @intCast(tgt_pc),
            .flush_plan_idx = self.active_flush_plan_idx,
        });
    }
    pub fn emitBcJmp(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, tgt_pc: usize) !void {
        const po = self.jmpRel32();
        try self.bc_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = fn_idx, .tgt_pc = @intCast(tgt_pc) });
    }
    pub fn emitBcJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, fn_idx: u32, tgt_pc: usize) !void {
        const po = self.jccRel32(cc);
        try self.bc_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = fn_idx, .tgt_pc = @intCast(tgt_pc) });
    }

    // Common guard helpers
    pub fn emitCheckManagedRefTagSafe(self: *StencilCodeBuf, alloc: std.mem.Allocator, tag_reg: u8, bc_pc: usize, bs: u16, bc_cost: u16, miss_slot: IslandSlot) !void {
        self.loadU8z(R_RAX, R_TAGS, @intCast(tag_reg));
        self.aluR32Imm(7, R_RAX, 15);
        try self.emitColdJcc(alloc, CC_A, bc_pc, bs, bc_cost, miss_slot);
        self.movImm32z(R_R9, 0xC3E0);
        self.btR32R32(R_R9, R_RAX);
        try self.emitColdJcc(alloc, CC_AE, bc_pc, bs, bc_cost, miss_slot); // jnc (CF==0) -> miss!
    }

    pub fn emitCheckCompactHeader(self: *StencilCodeBuf, alloc: std.mem.Allocator, obj_reg: u8, tid_and_shape: u32, bc_pc: usize, bs: u16, bc_cost: u16, miss_slot: IslandSlot) !void {
        self.loadR64(R_R10, R_VALS, @as(i32, obj_reg) * 8);
        self.testR64R64(R_R10, R_R10);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, miss_slot);
        self.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
        try self.emitColdJcc(alloc, CC_B, bc_pc, bs, bc_cost, miss_slot);
        self.loadR32(R_RAX, R_R10, 0);
        self.andR32Imm32(R_RAX, 0xFF00_FFFF);
        self.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, miss_slot);
    }

    pub fn emitFuelCheck(self: *StencilCodeBuf, alloc: std.mem.Allocator, bc_pc: usize, bs: u16, bc_cost: u16) !void {
        self.cmpMem8Imm8(R_FS, OFF_FS_FUEL_ENABLED, 0);
        const skip_off = self.jccRel32(CC_E);
        self.testR64R64(R_FUEL, R_FUEL);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, .trap_fuel);
        self.aluR64Imm(5, R_FUEL, 1); // subq $1, %r15
        self.patchRel32Here(skip_off);
    }

    pub fn emitScratchLookup(self: *StencilCodeBuf, alloc: std.mem.Allocator, span_reg: u8, bc_pc: usize, bs: u16, bc_cost: u16) !void {
        // Expects tags[span_reg] == .scratch_span (16), resolves &vm.scratch_cache[way] into %r10
        self.cmpMem8Imm8(R_TAGS, @intCast(span_reg), @intFromEnum(ValTag.scratch_span));
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
        self.loadR64(R_RAX, R_VALS, @as(i32, span_reg) * 8);
        self.testR64R64(R_RAX, R_RAX);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, .cold_pure);
        self.movR64R64(R_R9, R_RAX);
        self.shrR64Imm8(R_R9, 5);
        self.xorR64R64(R_R9, R_RAX);
        self.andR32Imm32(R_R9, 31);
        self.imulR64Imm(R_R9, R_R9, @sizeOf(interp.ScratchCacheEntry));
        self.loadR64(R_R10, R_FS, OFF_FS_VM);
        self.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
        self.addR64R64(R_R10, R_R9);
        self.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
        self.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
        self.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
    }

    pub fn emitBranchEnd(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, blocks: []const BlockMeta, bc_pc: usize, bs: u16, bc_cost: u16, tgt_pc: usize) !void {
        // addq $bc_cost, fs.phys_ops -> %rax; cmpq fs.phys_limit, %rax; ja deopt_tgt; jmp tgt_pc
        const tgt_cost: i32 = @intCast(blocks[tgt_pc].phys_cost);
        self.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        self.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
        self.aluR64Imm(0, R_RAX, tgt_cost);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        try self.emitDeoptTgtJcc(alloc, CC_A, bc_pc, bs, bc_cost, tgt_pc);
        try self.emitBcJmp(alloc, fn_idx, tgt_pc);
    }

    pub fn emitCondBranch(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, blocks: []const BlockMeta, bc_pc: usize, bs: u16, bc_cost: u16, take_cc: u8, tgt_pc: usize) !void {
        // Assumes flags set by preceding cmp/test such that `take_cc` means take branch to tgt_pc!
        const take_off = self.jccRel32(take_cc);
        // Fallthrough -> bc_pc + 1
        const next_pc = bc_pc + 1;
        const next_cost: i32 = @intCast(blocks[next_pc].phys_cost);
        self.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        self.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
        self.aluR64Imm(0, R_RAX, next_cost);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        try self.emitDeoptTgtJcc(alloc, CC_A, bc_pc, bs, bc_cost, next_pc);
        const ft_end = self.jmpRel32();
        self.patchRel32Here(take_off);
        try self.emitBranchEnd(alloc, fn_idx, blocks, bc_pc, bs, bc_cost, tgt_pc);
        self.patchRel32Here(ft_end);
    }

    pub fn emitColdTrailer(self: *StencilCodeBuf, alloc: std.mem.Allocator, fix: ColdExitFixup) !void {
        // Dirty-Register Flush Contract: flush ALL dirty pinned GPRs & XMMs (with +qNaN wash!)
        // BEFORE handing control to any exit/deopt/trap/OSR/breakpoint/yield/call/target handler.
        if (fix.flush_plan_idx != std.math.maxInt(u32)) {
            self.emitFlushPlan(&self.flush_plans.items[fix.flush_plan_idx]);
        }
        if (fix.jump_to_bc_fn != std.math.maxInt(u32)) {
            // Loop-exit flush stub: update blk_start/phys_ops & jump straight to target bytecode PC!
            self.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
            self.aluR64Imm(0, R_RAX, @intCast(fix.blk_cost));
            self.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
            self.aluR64Imm(0, R_RAX, @intCast(fix.deopt_tgt_pc)); // stores tgt_cost when jump_to_bc_fn != max
            self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
            const deopt_po = self.jccRel32(CC_A);
            try self.bc_fixups.append(alloc, .{ .patch_off = self.jmpRel32(), .tgt_fn_idx = fix.jump_to_bc_fn, .tgt_pc = fix.jump_to_bc_pc });
            self.patchRel32Here(deopt_po);
            self.storeImm32_64(R_FS, OFF_FS_BLK_START, fix.blk_start);
            self.storeImm32_64(R_FS, OFF_FS_BLK_COST, fix.blk_cost);
            self.storeImm32_64(R_FS, OFF_FS_DEOPT_TGT_PC, @intCast(fix.jump_to_bc_pc));
            self.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
            const disp_d: i32 = @intCast(fix.bc_pc * @sizeOf(Inst8));
            if (disp_d != 0) self.leaR64(R_IP, R_IP, disp_d);
            const island_d: i64 = @intCast(@as(usize, @intFromEnum(IslandSlot.deopt_tgt)) * 16);
            self.b(0xE9);
            const rel_d: i64 = island_d - (@as(i64, @intCast(self.pos)) + 4);
            self.i32le(@intCast(rel_d));
            return;
        }
        self.storeImm32_64(R_FS, OFF_FS_BLK_START, fix.blk_start);
        self.storeImm32_64(R_FS, OFF_FS_BLK_COST, fix.blk_cost);
        if (fix.set_deopt_tgt) {
            self.storeImm32_64(R_FS, OFF_FS_DEOPT_TGT_PC, @intCast(fix.deopt_tgt_pc));
        }
        self.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
        const disp: i32 = @intCast(fix.bc_pc * @sizeOf(Inst8));
        if (disp != 0) self.leaR64(R_IP, R_IP, disp);
        const island_off: i64 = @intCast(@as(usize, @intFromEnum(fix.slot)) * 16);
        self.b(0xE9);
        const rel: i64 = island_off - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
};
