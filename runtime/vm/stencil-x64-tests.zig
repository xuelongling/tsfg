// SPDX-License-Identifier: MIT
//! x86-64 Stencil 2.0 unit and regression test suite.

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
const StencilSlab = sx.StencilSlab;
const StencilCache = sx.StencilCache;
const STENCIL_ENABLED_PLATFORM = sx.STENCIL_ENABLED_PLATFORM;
const resumeEntry = sx.resumeEntry;
const resumeFn = sx.resumeFn;

test "StencilCodeBuf modrmDisp and modrmSib encodings for preserve_none base registers" {
    var storage: [64]u8 = @splat(0);
    const expectBytes = struct {
        fn check(buf: []u8, expected: []const u8, comptime emit: fn (*StencilCodeBuf) void) !void {
            var cb = StencilCodeBuf{ .buf = buf };
            emit(&cb);
            try std.testing.expect(!cb.overflow);
            try std.testing.expectEqualSlices(u8, expected, buf[0..cb.pos]);
        }
    }.check;

    // [r12+0]: REX.WB=0x49, 8B, ModRM(00, rax, 4)=0x04, SIB=0x24
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x04, 0x24 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 12, 0); }
    }.f);
    // [r12+16]: REX.WB=0x49, 8B, ModRM(01, rax, 4)=0x44, SIB=0x24, disp8=0x10
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x44, 0x24, 0x10 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 12, 16); }
    }.f);
    // [r13+0]: REX.WB=0x49, 8B, ModRM(01, rax, 5)=0x45, disp8=0x00
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x45, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 13, 0); }
    }.f);
    // [r13+24]: REX.WB=0x49, 8B, ModRM(01, rax, 5)=0x45, disp8=0x18
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x45, 0x18 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 13, 24); }
    }.f);
    // [r13+rax*8+0]: REX.WB=0x49, 8B, ModRM(01, rax, 4)=0x44, SIB(scale=3, idx=0, base=5)=0xC5, disp8=0x00
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x44, 0xC5, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadIdxR64(R_RAX, 13, R_RAX); }
    }.f);
    // [rbp+0]: REX.W=0x48, 8B, ModRM(01, rax, 5)=0x45, disp8=0x00
    try expectBytes(&storage, &.{ 0x48, 0x8B, 0x45, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 5, 0); }
    }.f);
    // [r14+rax*1]: REX.B=0x41, 0F B6, ModRM(00, rax, 4)=0x04, SIB(scale=0, idx=0, base=6)=0x06
    try expectBytes(&storage, &.{ 0x41, 0x0F, 0xB6, 0x04, 0x06 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadIdxU8z(R_RAX, 14, R_RAX); }
    }.f);
    // [r15+0]: REX.WB=0x49, 8B, ModRM(00, rax, 7)=0x07
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x07 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 15, 0); }
    }.f);
    // [rdi+32]: REX.W=0x48, 8B, ModRM(01, rax, 7)=0x47, disp8=0x20
    try expectBytes(&storage, &.{ 0x48, 0x8B, 0x47, 0x20 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 7, 32); }
    }.f);
}

test "StencilCodeBuf REX SSE2 xmm8..xmm15, rsi..rbx, and btsq encodings" {
    var storage: [64]u8 = @splat(0);
    const expectBytes = struct {
        fn check(buf: []u8, expected: []const u8, comptime emit: fn (*StencilCodeBuf) void) !void {
            var cb = StencilCodeBuf{ .buf = buf };
            emit(&cb);
            try std.testing.expect(!cb.overflow);
            try std.testing.expectEqualSlices(u8, expected, buf[0..cb.pos]);
        }
    }.check;

    // movsd xmm11, xmm8: F2 45 0F 10 D8
    try expectBytes(&storage, &.{ 0xF2, 0x45, 0x0F, 0x10, 0xD8 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.sseSdRR(0x10, 11, 8); }
    }.f);
    // addsd xmm9, xmm10: F2 45 0F 58 CA
    try expectBytes(&storage, &.{ 0xF2, 0x45, 0x0F, 0x58, 0xCA }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.sseSdRR(0x58, 9, 10); }
    }.f);
    // movss xmm10, [r13 + 0]: F3 45 0F 10 55 00
    try expectBytes(&storage, &.{ 0xF3, 0x45, 0x0F, 0x10, 0x55, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.sseSsMem(0x10, 10, R_VALS, 0); }
    }.f);
    // movsd [r13 + 16], xmm8: F2 45 0F 11 45 10
    try expectBytes(&storage, &.{ 0xF2, 0x45, 0x0F, 0x11, 0x45, 0x10 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.sseSdStore(R_VALS, 16, 8); }
    }.f);
    // movl %ebx, %esi: 89 DE
    try expectBytes(&storage, &.{ 0x89, 0xDE }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.movR32R32(R_RSI, R_RBX); }
    }.f);
    // movl %r8d, %r9d: 45 89 C8
    try expectBytes(&storage, &.{ 0x45, 0x89, 0xC8 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.movR32R32(R_R8, R_R9); }
    }.f);
    // movl %eax, (%r10, %r11, 4): 43 89 04 9A
    try expectBytes(&storage, &.{ 0x43, 0x89, 0x04, 0x9A }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.storeIdxR32(R_R10, R_R11, R_RAX); }
    }.f);
}

test "StencilSlab Win64 SEH lifecycle and W^X transition" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    var slab = StencilSlab.allocRw(SLAB_DEFAULT_BYTES) orelse return error.OutOfMemory;
    defer slab.free();
    try std.testing.expect(slab.size >= SLAB_DEFAULT_BYTES);
    // Write a tiny `ret` stub right after the island and transition RW -> RX.
    slab.ptr[ISLAND_BYTES] = 0xC3;
    slab.code_end = ISLAND_BYTES + 1;
    try std.testing.expect(slab.makeRx());
    if (builtin.target.os.tag == .windows) {
        try std.testing.expect(slab.seh_registered);
        try std.testing.expect(slab.seh_table != null);
    }
}

test "Step 3.0 VmCallFrame slimming and lazy vreg_side on pure-scalar calls" {
    if (@sizeOf(usize) == 8) {
        try std.testing.expect(@sizeOf(call_frames_mod.VmCallFrame) <= 120);
    }
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const callee_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .add_i32, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .ret, .a = 1 },
    };
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 21 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
    };
    var fid0: [32]u8 = @splat(0);
    fid0[0] = 91;
    var fid1: [32]u8 = @splat(0);
    fid1[0] = 92;
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0x31),
        .abi_hash = @splat(0x33),
        .static_schema_hash = @splat(0x32),
        .functions = &.{
            .{ .function_id = fid0, .param_count = 1, .reg_count = 2, .ops = &callee_ops },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 2, .ops = &caller_ops },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x33)));
    defer mod.deinit();

    const inst = try interp.VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 1000, .enable_stencil = STENCIL_ENABLED_PLATFORM });
    defer inst.destroy();
    const out = inst.callFunction(fid1, &.{}, .{ .semantic_fuel = 1000, .enable_stencil = STENCIL_ENABLED_PLATFORM }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, out.status);
    try std.testing.expectEqual(@as(i32, 42), out.value.asI32());
    try std.testing.expectEqual(@as(usize, 0), inst.call_frames.vreg_side.len);
}

test "Guardrail #1 nan-escape-bitcast parity across unfused, vm-fast, and stencil" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // Constant pool exercises: -0.0, +0.0, +Inf, -Inf, payloaded qNaN+, qNaN-, sNaN
    const consts = [_]u64{
        0x8000_0000_0000_0000, // 0: -0.0
        0x0000_0000_0000_0000, // 1: +0.0
        0x7FF0_0000_0000_0000, // 2: +Inf
        0xFFF0_0000_0000_0000, // 3: -Inf
        0x7FF8_0000_0000_1234, // 4: payloaded +qNaN
        0xFFF8_0000_0000_5678, // 5: payloaded -qNaN
        0x7FF0_0000_0000_0001, // 6: sNaN
        0xBFF0_0000_0000_0000, // 7: -1.0
    };
    var prog = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0: entry fuel
        .{ .op = .const_f64, .dst = 1, .imm32 = 0 }, // 1: -0.0
        .{ .op = .const_f64, .dst = 2, .imm32 = 1 }, // 2: +0.0
        .{ .op = .const_f64, .dst = 3, .imm32 = 2 }, // 3: +Inf
        .{ .op = .const_f64, .dst = 4, .imm32 = 3 }, // 4: -Inf
        .{ .op = .const_f64, .dst = 5, .imm32 = 7 }, // 5: -1.0
        .{ .op = .const_i32, .dst = 6, .imm32 = 0 }, // 6
        .{ .op = .const_i32, .dst = 7, .imm32 = 4 }, // 7
        .{ .op = .const_i32, .dst = 8, .imm32 = 1 }, // 8
        // 9..11: mode 0 (0.0 / 0.0 inside loop, mid-loop break at i == 2)
        .{ .op = .const_i32, .dst = 9, .imm32 = 0 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 30 },
        // 12..14: mode 1 (-0.0 preserved through loop)
        .{ .op = .const_i32, .dst = 9, .imm32 = 1 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 39 },
        // 15..17: mode 2 (-Inf + Inf)
        .{ .op = .const_i32, .dst = 9, .imm32 = 2 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 46 },
        // 18..20: mode 3 (Math.sqrt(-1))
        .{ .op = .const_i32, .dst = 9, .imm32 = 3 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 48 },
        // 21..23: mode 4 (payloaded +qNaN + 0.0)
        .{ .op = .const_i32, .dst = 9, .imm32 = 4 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 50 },
        // 24..26: mode 5 (payloaded -qNaN + 0.0)
        .{ .op = .const_i32, .dst = 9, .imm32 = 5 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 53 },
        // 27..29: mode 6 (sNaN + 0.0, default)
        .{ .op = .const_f64, .dst = 11, .imm32 = 6 },
        .{ .op = .add_f64, .dst = 1, .a = 11, .b = 2 },
        .{ .op = .br, .imm32 = 56 },
        // 30..38: mode 0 loop (0.0/0.0 with mid-loop break at i == 2)
        .{ .op = .fuel, .a = 2 },
        .{ .op = .div_f64, .dst = 1, .a = 2, .b = 2 },
        .{ .op = .const_i32, .dst = 9, .imm32 = 2 },
        .{ .op = .strict_eq, .dst = 10, .a = 6, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 56 },
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 8 },
        .{ .op = .lt_i32, .dst = 10, .a = 6, .b = 7 },
        .{ .op = .cond_br, .a = 10, .imm32 = 30 },
        .{ .op = .br, .imm32 = 56 },
        // 39..45: mode 1 loop (-0.0 * +1.0 preserved)
        .{ .op = .fuel, .a = 2 },
        .{ .op = .mul_f64, .dst = 11, .a = 5, .b = 5 },
        .{ .op = .mul_f64, .dst = 1, .a = 1, .b = 11 },
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 8 },
        .{ .op = .lt_i32, .dst = 10, .a = 6, .b = 7 },
        .{ .op = .cond_br, .a = 10, .imm32 = 39 },
        .{ .op = .br, .imm32 = 56 },
        // 46..47: mode 2 (-Inf + Inf)
        .{ .op = .add_f64, .dst = 1, .a = 4, .b = 3 },
        .{ .op = .br, .imm32 = 56 },
        // 48..49: mode 3 (sqrt(-1))
        .{ .op = .math_unary, .dst = 1, .a = 5, .imm32 = @intFromEnum(bc.MathUnaryOp.sqrt) },
        .{ .op = .br, .imm32 = 56 },
        // 50..52: mode 4 (payloaded +qNaN + 0.0)
        .{ .op = .const_f64, .dst = 11, .imm32 = 4 },
        .{ .op = .add_f64, .dst = 1, .a = 11, .b = 2 },
        .{ .op = .br, .imm32 = 56 },
        // 53..55: mode 5 (payloaded -qNaN + 0.0)
        .{ .op = .const_f64, .dst = 11, .imm32 = 5 },
        .{ .op = .add_f64, .dst = 1, .a = 11, .b = 2 },
        .{ .op = .br, .imm32 = 56 },
        // 56..57: bitcast exit
        .{ .op = .conv_scalar, .dst = 12, .a = 1, .imm32 = @intFromEnum(bc.ConvCode.bits_f64_to_u64) },
        .{ .op = .ret, .a = 12 },
    };

    var fid: [32]u8 = @splat(0);
    fid[0] = 99;
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0x41),
        .abi_hash = @splat(0x43),
        .static_schema_hash = @splat(0x42),
        .const_pool_f64 = &consts,
        .functions = &.{
            .{ .function_id = fid, .param_count = 1, .reg_count = 13, .ops = &prog },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x43)));
    defer mod.deinit();

    const expected = [_]u64{
        0x7FF8_0000_0000_0000, // mode 0: 0.0 / 0.0 mid-loop break
        0x8000_0000_0000_0000, // mode 1: -0.0 preserved
        0x7FF8_0000_0000_0000, // mode 2: -Inf + Inf
        0x7FF8_0000_0000_0000, // mode 3: sqrt(-1)
        0x7FF8_0000_0000_0000, // mode 4: payloaded +qNaN
        0x7FF8_0000_0000_0000, // mode 5: payloaded -qNaN
        0x7FF8_0000_0000_0000, // mode 6: sNaN
    };
    for (expected, 0..) |exp_bits, mode| {
        const arg = [_]types.TypedVal{types.TypedVal.fromI32(@intCast(mode))};
        const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &arg, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
        const r_ft = vm_eval.eval_bytecode(rt, &mod, fid, &arg, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &arg, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = STENCIL_ENABLED_PLATFORM });
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_ft.status);
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_st.status);
        try std.testing.expectEqual(exp_bits, r_un.value.asU64());
        try std.testing.expectEqual(exp_bits, r_ft.value.asU64());
        try std.testing.expectEqual(exp_bits, r_st.value.asU64());
    }
}

test "Dynamic-tag loop pin guard rejects i32 in Math.abs loop" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // Function taking dynamic `x` (param 0) and calling Math.abs(x) twice inside a 2-iter loop.
    // Without preheader dynamic-tag guard, `x` gets pinned to XMM as .f64 and corrupts i32 -7 bits!
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, // 1: i = 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 2 }, // 2: limit = 2
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 }, // 3: step = 1
        .{ .op = .const_f64, .dst = 4, .imm32 = 0 }, // 4: acc = 0.0
        // loop hdr (pc=5)
        .{ .op = .fuel, .a = 2 }, // 5
        .{ .op = .math_unary, .dst = 5, .a = 0, .imm32 = @intFromEnum(bc.MathUnaryOp.abs) }, // 6
        .{ .op = .math_unary, .dst = 6, .a = 0, .imm32 = @intFromEnum(bc.MathUnaryOp.abs) }, // 7
        .{ .op = .add_f64, .dst = 4, .a = 5, .b = 6 }, // 8
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 3 }, // 9
        .{ .op = .lt_i32, .dst = 7, .a = 1, .b = 2 }, // 10
        .{ .op = .cond_br, .a = 7, .imm32 = 5 }, // 11
        .{ .op = .ret, .a = 4 }, // 12
    };
    const consts = [_]u64{0x0000_0000_0000_0000};
    var fid: [32]u8 = @splat(0);
    fid[0] = 107;
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0x51),
        .abi_hash = @splat(0x53),
        .static_schema_hash = @splat(0x52),
        .const_pool_f64 = &consts,
        .functions = &.{
            .{ .function_id = fid, .param_count = 1, .reg_count = 8, .ops = &ops },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x53)));
    defer mod.deinit();

    const cases = [_]types.TypedVal{
        types.TypedVal.fromI32(-7),
        .{ .tag = .f64, .payload = @bitCast(@as(f64, -7.5)) },
    };
    for (cases) |arg_val| {
        const args = [_]types.TypedVal{arg_val};
        const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
        const r_ft = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = STENCIL_ENABLED_PLATFORM });
        try std.testing.expectEqual(r_un.status, r_ft.status);
        try std.testing.expectEqual(r_un.status, r_st.status);
        try std.testing.expectEqual(r_un.value.tag, r_ft.value.tag);
        try std.testing.expectEqual(r_un.value.tag, r_st.value.tag);
        if (r_un.status == .ok) {
            try std.testing.expectEqual(r_un.value.payload, r_ft.value.payload);
            try std.testing.expectEqual(r_un.value.payload, r_st.value.payload);
        }
    }
}

test "BlockCache forbids mid-block resume after GcObject miss in mixed CompactObj8 module" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // fn 0(obj): two consecutive `obj.f0 += 1` in the same basic block.
    // Module contains 1 CompactObj8-eligible class (tid 201, 1 scalar field) and
    // 1 non-compact GcObject class (tid 202, 9 scalar fields).
    // Passing a tid-202 GcObject must NOT resume mid-block into an unchecked CompactObj8 store!
    const bump_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 1 }, // 1
        .{ .op = .field_get, .dst = 2, .a = 0, .b = 0, .imm32 = 0 }, // 2
        .{ .op = .add_i32, .dst = 3, .a = 2, .b = 1 }, // 3
        .{ .op = .field_set, .dst = 3, .a = 0, .b = 0, .imm32 = 0 }, // 4
        .{ .op = .field_get, .dst = 4, .a = 0, .b = 0, .imm32 = 0 }, // 5
        .{ .op = .add_i32, .dst = 5, .a = 4, .b = 1 }, // 6
        .{ .op = .field_set, .dst = 5, .a = 0, .b = 0, .imm32 = 0 }, // 7
        .{ .op = .field_get, .dst = 6, .a = 0, .b = 0, .imm32 = 0 }, // 8
        .{ .op = .ret, .a = 6 }, // 9
    };
    const driver_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 40 }, // 1
        .{ .op = .new_obj, .dst = 2, .imm32 = 202 }, // 2: >7-field GcObject
        .{ .op = .field_set, .dst = 1, .a = 2, .b = 0, .imm32 = 0 }, // 3
        .{ .op = .mov, .dst = 3, .a = 2 }, // 4
        .{ .op = .call_direct, .dst = 4, .a = 3, .b = 1, .imm32 = 0 }, // 5 -> fn 0
        .{ .op = .ret, .a = 4 }, // 6
    };
    var fid0: [32]u8 = @splat(0);
    fid0[0] = 108;
    var fid1: [32]u8 = @splat(0);
    fid1[0] = 109;
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x61),
        .abi_hash = @splat(0x62),
        .static_schema_hash = @splat(0x63),
        .type_table = &.{
            .{ .numeric_type_id = 201, .kind = .class, .scalar_fields = 1, .ref_fields = 0 },
            .{ .numeric_type_id = 202, .kind = .class, .scalar_fields = 9, .ref_fields = 0 },
        },
        .functions = &.{
            .{ .function_id = fid0, .param_count = 1, .reg_count = 8, .ops = &bump_ops },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 6, .ops = &driver_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x62)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
    const r_ft = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_ft.status);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(@as(i32, 42), r_un.value.asI32());
    try std.testing.expectEqual(@as(i32, 42), r_ft.value.asI32());
    try std.testing.expectEqual(@as(i32, 42), r_st.value.asI32());
}

test "Stencil leaf thunks preserve Win64 SEH zero RSP drift" {
    var buf: [4096]u8 = @splat(0);
    var cb = StencilCodeBuf{ .buf = &buf, .pos = 0 };
    cb.emitLeafThunks();
    try std.testing.expect(!cb.overflow);
    try std.testing.expect(cb.pos > 0);
    const code = buf[0..cb.pos];
    // Zero `push %r9` (41 51), `pop %r9` (41 59), or `sub imm8, %rsp` (48 83 EC).
    var i: usize = 0;
    while (i + 1 < code.len) : (i += 1) {
        try std.testing.expect(!(code[i] == 0x41 and (code[i + 1] == 0x51 or code[i + 1] == 0x59)));
        if (i + 2 < code.len) {
            try std.testing.expect(!(code[i] == 0x48 and code[i + 1] == 0x83 and code[i + 2] == 0xEC));
        }
    }
    // `thunk_arr_span_get`/`set` return via `jmpMem64` (`FF A7 ...`).
    try std.testing.expect(cb.thunk_gcobj_field_get > cb.thunk_arr_span_set);
    const arr_end = cb.thunk_gcobj_field_get;
    var last_arr = arr_end;
    while (last_arr > 0 and code[last_arr - 1] == 0x90) last_arr -= 1;
    try std.testing.expect(last_arr >= 6);
    try std.testing.expectEqual(@as(u8, 0xFF), code[last_arr - 6]);
    try std.testing.expectEqual(@as(u8, 0xA7), code[last_arr - 5]);
    // `thunk_gcobj_field_get`/`set` are Win64 ABI pure-leaf helpers ending with `ret` (`0xC3`).
    try std.testing.expectEqual(@as(u8, 0xC3), code[code.len - 1]);
}

test "Pinned-loop div_f64 + mov + bits_f64_to_u64 washes -qNaN to +qNaN" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    const consts = [_]u64{0x0000_0000_0000_0000};
    // Loop with NO strict_eq so emitPinnedLoop pins it; div_f64 0/0 produces -qNaN on x86-64.
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_f64, .dst = 0, .imm32 = 0 }, // 1: 0.0
        .{ .op = .const_f64, .dst = 2, .imm32 = 0 }, // 2: acc = 0.0
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, // 3: i = 0
        .{ .op = .const_i32, .dst = 4, .imm32 = 3 }, // 4: limit = 3
        .{ .op = .const_i32, .dst = 5, .imm32 = 1 }, // 5: step = 1
        // loop hdr (pc=6)
        .{ .op = .fuel, .a = 2 }, // 6
        .{ .op = .div_f64, .dst = 6, .a = 0, .b = 0 }, // 7: 0.0 / 0.0 -> -qNaN
        .{ .op = .mov, .dst = 2, .a = 6 }, // 8: copy into pinned acc
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 5 }, // 9
        .{ .op = .lt_i32, .dst = 7, .a = 3, .b = 4 }, // 10
        .{ .op = .cond_br, .a = 7, .imm32 = 6 }, // 11
        .{ .op = .conv_scalar, .dst = 8, .a = 2, .imm32 = @intFromEnum(bc.ConvCode.bits_f64_to_u64) }, // 12
        .{ .op = .ret, .a = 8 }, // 13
    };
    var fid: [32]u8 = @splat(0);
    fid[0] = 110;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0x71),
        .abi_hash = @splat(0x72),
        .static_schema_hash = @splat(0x73),
        .const_pool_f64 = &consts,
        .functions = &.{.{ .function_id = fid, .param_count = 0, .reg_count = 9, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x72)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
    const r_ft = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), r_un.value.asU64());
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), r_ft.value.asU64());
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), r_st.value.asU64());
}

test "Pinned-loop unpinned bit_and guards u64 and promotes u32|i32 tags" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // Fill all 6 GPR slots with hotter i32 regs (r2..r7) so param 0 & param 1 stay unpinned!
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // 1: i
        .{ .op = .const_i32, .dst = 3, .imm32 = 2 }, // 2: lim
        .{ .op = .const_i32, .dst = 4, .imm32 = 1 }, // 3: one
        .{ .op = .const_i32, .dst = 5, .imm32 = 0 }, // 4: h0
        .{ .op = .const_i32, .dst = 6, .imm32 = 0 }, // 5: h1
        .{ .op = .const_i32, .dst = 7, .imm32 = 0 }, // 6: h2
        .{ .op = .const_i32, .dst = 8, .imm32 = 0 }, // 7: h3
        // loop hdr (pc=8)
        .{ .op = .fuel, .a = 2 }, // 8
        .{ .op = .add_i32, .dst = 5, .a = 5, .b = 4 }, // 9
        .{ .op = .add_i32, .dst = 5, .a = 5, .b = 4 }, // 10
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 4 }, // 11
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 4 }, // 12
        .{ .op = .add_i32, .dst = 7, .a = 7, .b = 4 }, // 13
        .{ .op = .add_i32, .dst = 7, .a = 7, .b = 4 }, // 14
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 4 }, // 15
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 4 }, // 16
        .{ .op = .bit_and, .dst = 9, .a = 0, .b = 1 }, // 17: unpinned bit_and!
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 4 }, // 18
        .{ .op = .lt_i32, .dst = 10, .a = 2, .b = 3 }, // 19
        .{ .op = .cond_br, .a = 10, .imm32 = 8 }, // 20
        .{ .op = .ret, .a = 9 }, // 21
    };
    var fid: [32]u8 = @splat(0);
    fid[0] = 111;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0x81),
        .abi_hash = @splat(0x82),
        .static_schema_hash = @splat(0x83),
        .functions = &.{.{ .function_id = fid, .param_count = 2, .reg_count = 11, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x82)));
    defer mod.deinit();

    const cases = [_][2]types.TypedVal{
        .{
            .{ .tag = .u64, .payload = 0x1_0000_0005 },
            .{ .tag = .u64, .payload = 0x1_FFFF_FFFF },
        },
        .{
            .{ .tag = .u32, .payload = 0x8000_0005 },
            types.TypedVal.fromI32(-1),
        },
    };
    for (cases) |args| {
        const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
        const r_ft = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = STENCIL_ENABLED_PLATFORM });
        try std.testing.expectEqual(r_un.status, r_ft.status);
        try std.testing.expectEqual(r_un.status, r_st.status);
        try std.testing.expectEqual(r_un.value.tag, r_ft.value.tag);
        try std.testing.expectEqual(r_un.value.tag, r_st.value.tag);
        try std.testing.expectEqual(r_un.value.payload, r_ft.value.payload);
        try std.testing.expectEqual(r_un.value.payload, r_st.value.payload);
    }
}

test "RF P2-4: StencilCodeBuf ssePsRR/shufPsRR/sseSsRR emit REX prefix for xmm8..xmm15" {
    var buf: [64]u8 = @splat(0);
    var cb = StencilCodeBuf{ .buf = &buf, .pos = 0 };
    cb.ssePsRR(0x58, 8, 9); // addps xmm8, xmm9 -> 45 0F 58 C1
    cb.shufPsRR(10, 11, 0xE4); // shufps xmm10, xmm11, 0xE4 -> 45 0F C6 D3 E4
    cb.sseSsRR(0x59, 12, 13); // mulss xmm12, xmm13 -> F3 45 0F 59 E5
    try std.testing.expectEqualSlices(u8, &.{ 0x45, 0x0F, 0x58, 0xC1, 0x45, 0x0F, 0xC6, 0xD3, 0xE4, 0xF3, 0x45, 0x0F, 0x59, 0xE5 }, buf[0..cb.pos]);
}

test "Track B: movR32R32 always emits self-zero-extension (dst == src)" {
    var buf: [16]u8 = @splat(0);
    var cb = StencilCodeBuf{ .buf = &buf, .pos = 0 };
    cb.movR32R32(sx.R_R11, sx.R_R11);
    cb.movR32R32(sx.R_RAX, sx.R_RAX);
    try std.testing.expectEqualSlices(u8, &.{ 0x45, 0x89, 0xDB, 0x89, 0xC0 }, buf[0..cb.pos]);
}

test "Track B: Win64 SEH registers RasRange unwind entries for RAS slabs" {
    if (comptime !STENCIL_ENABLED_PLATFORM or builtin.target.os.tag != .windows) return;
    const alloc = std.testing.allocator;
    const helper_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .add_i32, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .ret, .a = 1 },
    };
    const driver_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 21 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
    };
    var fid0: [32]u8 = @splat(0);
    var fid1: [32]u8 = @splat(0);
    fid0[0] = 201;
    fid1[0] = 202;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xB1),
        .abi_hash = @splat(0xB2),
        .static_schema_hash = @splat(0xB3),
        .functions = &.{
            .{ .function_id = fid0, .param_count = 1, .reg_count = 4, .ops = &helper_ops },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 4, .ops = &driver_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xB2)));
    defer mod.deinit();

    var cache = sx.StencilCache{};
    defer cache.deinit(alloc);
    _ = cache.ensureModulePcFn(alloc, &mod, 1, 0, 0, true);
    try std.testing.expectEqual(@as(usize, 1), cache.slabs.items.len);
    const slab = cache.slabs.items[0];
    try std.testing.expect(slab.seh_registered);
    try std.testing.expect(slab.seh_count >= 5);

    const Win = struct {
        extern "kernel32" fn RtlLookupFunctionEntry(ControlPc: u64, ImageBase: *u64, HistoryTable: ?*anyopaque) callconv(.winapi) ?*const sx.WinRuntimeFunction;
    };
    const base = @intFromPtr(slab.ptr);
    const tbl: [*]const sx.WinRuntimeFunction = @ptrCast(@alignCast(slab.seh_table.?));
    try std.testing.expectEqual(@as(u32, 0), tbl[0].begin_address);
    var found_alloc40 = false;
    var found_alloc104 = false;
    for (0..slab.seh_count) |ri| {
        const rf = tbl[ri];
        try std.testing.expect(rf.end_address > rf.begin_address);
        var img_base: u64 = 0;
        const found = Win.RtlLookupFunctionEntry(base + rf.begin_address, &img_base, null);
        try std.testing.expect(found != null);
        try std.testing.expectEqual(base, img_base);
        const ui = slab.ptr + rf.unwind_info_address;
        if (ui[2] == 1 and ui[5] == 0x42) found_alloc40 = true;
        if (ui[2] == 1 and ui[5] == 0xC2) found_alloc104 = true;
    }
    try std.testing.expect(found_alloc40);
    try std.testing.expect(found_alloc104);
}

test "Track B: recursive RAS call rel32 exactFuel / exactFuel-1 and Moving-GC safepoint" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // fn rec(n: i32, box: GcObj) -> i32: allocates a new GcObj each frame, recurses, reads box.f0 after return!
    const rec_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // 1
        .{ .op = .le_i32, .dst = 3, .a = 0, .b = 2 }, // 2
        .{ .op = .cond_br, .a = 3, .imm32 = 13 }, // 3 -> base
        .{ .op = .new_obj, .dst = 4, .a = 10, .b = 0, .imm32 = 301 }, // 4 (GcObject > 8 fields)
        .{ .op = .field_set, .dst = 0, .a = 4, .b = 0 }, // 5: child.f0 = n
        .{ .op = .const_i32, .dst = 5, .imm32 = 1 }, // 6
        .{ .op = .sub_i32, .dst = 6, .a = 0, .b = 5 }, // 7: n - 1
        .{ .op = .mov, .dst = 7, .a = 4 }, // 8: arg1 = child
        .{ .op = .call_direct, .dst = 8, .a = 6, .b = 2, .imm32 = 0 }, // 9: rec(n-1, child)
        .{ .op = .field_get, .dst = 9, .a = 1, .b = 0 }, // 10: reload caller box.f0 across GC!
        .{ .op = .add_i32, .dst = 10, .a = 8, .b = 9 }, // 11
        .{ .op = .ret, .a = 10 }, // 12
        .{ .op = .field_get, .dst = 9, .a = 1, .b = 0 }, // 13: base
        .{ .op = .ret, .a = 9 }, // 14
    };
    const drv_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 10, .b = 0, .imm32 = 301 },
        .{ .op = .field_set, .dst = 0, .a = 1, .b = 0 },
        .{ .op = .call_direct, .dst = 2, .a = 0, .b = 2, .imm32 = 0 },
        .{ .op = .ret, .a = 2 },
    };
    var fid0: [32]u8 = @splat(0);
    var fid1: [32]u8 = @splat(0);
    fid0[0] = 203;
    fid1[0] = 204;
    const args = [_]types.TypedVal{types.TypedVal.fromI32(8)};
    const bytes2 = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xC4),
        .abi_hash = @splat(0xC2),
        .static_schema_hash = @splat(0xC3),
        .type_table = &.{.{ .numeric_type_id = 301, .kind = .class, .scalar_fields = 10, .ref_fields = 0 }},
        .functions = &.{
            .{ .function_id = fid0, .param_count = 2, .reg_count = 12, .ops = &rec_ops },
            .{ .function_id = fid1, .param_count = 1, .reg_count = 6, .ops = &drv_ops },
        },
    });
    defer alloc.free(bytes2);
    var mod2 = try bc.verifyAndPredecode(alloc, bytes2, @as([32]u8, @splat(0xC2)));
    defer mod2.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod2, fid1, &args, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod2, fid1, &args, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(r_un.value.asI32(), r_st.value.asI32());
    try std.testing.expectEqual(@as(i32, 8 + 8 + 7 + 6 + 5 + 4 + 3 + 2 + 1), r_st.value.asI32());
    try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);

    // Exact fuel boundary: exactFuel ok, exactFuel - 1 traps r01-t-fuel!
    const exact = r_un.fuel_consumed;
    const r_ok = vm_eval.eval_bytecode(rt, &mod2, fid1, &args, &rt.capabilities, .{ .semantic_fuel = exact, .use_superinstructions = true, .enable_stencil = true });
    const r_tr = vm_eval.eval_bytecode(rt, &mod2, fid1, &args, &rt.capabilities, .{ .semantic_fuel = exact - 1, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_ok.status);
    try std.testing.expectEqual(r_st.value.asI32(), r_ok.value.asI32());
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_tr.status);
    try std.testing.expectEqualStrings("r01-t-fuel", r_tr.code);

    // Moving-GC safepoint mid-recursion!
    const r_gc = vm_eval.eval_bytecode(rt, &mod2, fid1, &args, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = true, .gc_stress_interval = 1 });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_gc.status);
    try std.testing.expectEqual(r_st.value.asI32(), r_gc.value.asI32());
}

test "Track B: GcObject null edge clear, old->young write barrier, strict_eq, super_br_if_cmp NaN" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    const fconsts = [_]u64{0x7FF8_0000_0000_0000}; // +qNaN
    // Test: overwrite non-null GcObject ref edge with null, verify null read back + strict_eq + NaN cmp!
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .new_obj, .dst = 0, .a = 8, .b = 2, .imm32 = 401 }, // 1 (GcObject > 8 fields)
        .{ .op = .new_obj, .dst = 1, .a = 8, .b = 2, .imm32 = 401 }, // 2
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 1 }, // 3: obj0.next = obj1 (young->young)
        .{ .op = .field_get, .dst = 2, .a = 0, .b = 1 }, // 4: tmp = obj0.next
        .{ .op = .strict_eq, .dst = 3, .a = 2, .b = 1, .imm32 = 0 }, // 5: tmp === obj1 (true)
        .{ .op = .const_null, .dst = 4 }, // 6
        .{ .op = .field_set, .dst = 4, .a = 0, .b = 1 }, // 7: obj0.next = null (edge clear!)
        .{ .op = .field_get, .dst = 5, .a = 0, .b = 1 }, // 8: tmp2 = obj0.next (null)
        .{ .op = .strict_eq, .dst = 6, .a = 5, .b = 4, .imm32 = 0 }, // 9: tmp2 === null (true)
        .{ .op = .const_f64, .dst = 7, .imm32 = 0 }, // 10: NaN
        .{ .op = .const_i32, .dst = 8, .imm32 = 0 }, // 11: acc = 0
        .{ .op = .const_i32, .dst = 9, .imm32 = 1 }, // 12: 1
        .{ .op = .lt_f64, .dst = 10, .a = 7, .b = 7 }, // 13: NaN < NaN (false!)
        .{ .op = .cond_br, .a = 10, .imm32 = 19 }, // 14 -> skip
        .{ .op = .strict_eq, .dst = 11, .a = 7, .b = 7, .imm32 = 1 }, // 15: NaN !== NaN (true!)
        .{ .op = .cond_br, .a = 11, .imm32 = 17 }, // 16 -> ok
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 9 }, // 17: acc += 1
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 9 }, // 18: acc += 1
        .{ .op = .cond_br, .a = 3, .imm32 = 21 }, // 19
        .{ .op = .ret, .a = 8 }, // 20
        .{ .op = .cond_br, .a = 6, .imm32 = 23 }, // 21
        .{ .op = .ret, .a = 8 }, // 22
        .{ .op = .const_i32, .dst = 12, .imm32 = 40 }, // 23
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 12 }, // 24 -> 42
        .{ .op = .ret, .a = 8 }, // 25
    };
    var fid: [32]u8 = @splat(0);
    fid[0] = 205;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xD1),
        .abi_hash = @splat(0xD2),
        .static_schema_hash = @splat(0xD3),
        .const_pool_f64 = &fconsts,
        .type_table = &.{.{ .numeric_type_id = 401, .kind = .class, .scalar_fields = 8, .ref_fields = 2 }},
        .functions = &.{.{ .function_id = fid, .param_count = 0, .reg_count = 14, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xD2)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false, .enable_stencil = false });
    const r_ft = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(@as(i32, 42), r_un.value.asI32());
    try std.testing.expectEqual(@as(i32, 42), r_ft.value.asI32());
    try std.testing.expectEqual(@as(i32, 42), r_st.value.asI32());
    try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
}

test "Track B: bounded callee inline exactFuel / exactFuel-1 and super_br_if_cmp_i32 dst write" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // Leaf helper with branch & arith: if (a < b) return a + 10; return b + 20;
    const h_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .lt_i32, .dst = 2, .a = 0, .b = 1 }, // 1
        .{ .op = .cond_br, .a = 2, .imm32 = 6 }, // 2
        .{ .op = .const_i32, .dst = 3, .imm32 = 20 }, // 3
        .{ .op = .add_i32, .dst = 4, .a = 1, .b = 3 }, // 4
        .{ .op = .ret, .a = 4 }, // 5
        .{ .op = .const_i32, .dst = 3, .imm32 = 10 }, // 6
        .{ .op = .add_i32, .dst = 4, .a = 0, .b = 3 }, // 7
        .{ .op = .ret, .a = 4 }, // 8
    };
    const d_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 0, .imm32 = 3 }, // 1
        .{ .op = .const_i32, .dst = 1, .imm32 = 7 }, // 2
        .{ .op = .call_direct, .dst = 2, .a = 0, .b = 2, .imm32 = 0 }, // 3 -> 13
        .{ .op = .const_i32, .dst = 3, .imm32 = 9 }, // 4
        .{ .op = .const_i32, .dst = 4, .imm32 = 2 }, // 5
        .{ .op = .call_direct, .dst = 5, .a = 3, .b = 2, .imm32 = 0 }, // 6 -> 22
        .{ .op = .add_i32, .dst = 6, .a = 2, .b = 5 }, // 7 -> 35
        .{ .op = .ret, .a = 6 }, // 8
    };
    var fid0: [32]u8 = @splat(0);
    var fid1: [32]u8 = @splat(0);
    fid0[0] = 206;
    fid1[0] = 207;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xE1),
        .abi_hash = @splat(0xE2),
        .static_schema_hash = @splat(0xE3),
        .functions = &.{
            .{ .function_id = fid0, .param_count = 2, .reg_count = 6, .ops = &h_ops },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 8, .ops = &d_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE2)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = false, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(@as(i32, 35), r_un.value.asI32());
    try std.testing.expectEqual(@as(i32, 35), r_st.value.asI32());
    try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
    const exact = r_un.fuel_consumed;
    const r_ok = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = exact, .use_superinstructions = true, .enable_stencil = true });
    const r_tr = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = exact - 1, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_ok.status);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_tr.status);
    try std.testing.expectEqualStrings("r01-t-fuel", r_tr.code);
}

test "Track B (#797-1): polymorphic CompactObj8 null edge clear triggers SATB write barrier" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // Helper creates CompactObj8 instances of types 501 & 502 and links edge 0 so predecode emits 2 isomorphic descs.
    const mk_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 0, .a = 0, .b = 1, .imm32 = 501 },
        .{ .op = .new_obj, .dst = 1, .a = 0, .b = 1, .imm32 = 502 },
        .{ .op = .const_null, .dst = 2 },
        .{ .op = .field_set, .dst = 2, .a = 1, .b = 0 },
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .ret, .a = 0 },
    };
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_null, .dst = 1 }, // 1
        .{ .op = .field_set, .dst = 1, .a = 0, .b = 0 }, // 2: obj.edge0 = null (must hit SATB barrier!)
        .{ .op = .field_get, .dst = 2, .a = 0, .b = 0 }, // 3
        .{ .op = .strict_eq, .dst = 3, .a = 2, .b = 1, .imm32 = 0 }, // 4
        .{ .op = .ret, .a = 3 }, // 5
    };
    var fid_mk: [32]u8 = @splat(0);
    var fid: [32]u8 = @splat(0);
    fid_mk[0] = 207;
    fid[0] = 208;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xF1),
        .abi_hash = @splat(0xF2),
        .static_schema_hash = @splat(0xF3),
        .type_table = &.{
            .{ .numeric_type_id = 501, .kind = .class, .scalar_fields = 0, .ref_fields = 1 },
            .{ .numeric_type_id = 502, .kind = .class, .scalar_fields = 0, .ref_fields = 1 },
        },
        .functions = &.{
            .{ .function_id = fid_mk, .param_count = 0, .reg_count = 3, .ops = &mk_ops },
            .{ .function_id = fid, .param_count = 1, .reg_count = 5, .ops = &ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();
    try std.testing.expectEqual(@as(usize, 2), mod.compact_descs.len);

    const r_mk = vm_eval.eval_bytecode(rt, &mod, fid_mk, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = false });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_mk.status);
    var parent = r_mk.value.obj_ptr.?;
    try std.testing.expect(parent.isCompact8());
    var child = parent.asCompact8().getEdgesConst()[0].?;
    var roots = [_]gc_mod.RootSlot{
        .{ .kind = .live_ref, .ptr = parent },
        .{ .kind = .live_ref, .ptr = child },
    };
    var rf = gc_mod.RootFrame{ .slots = &roots };
    rt.gc.pushRootFrame(&rf);
    {
        defer rt.gc.popRootFrame(&rf);
        try rt.gc.collectMinor();
        try rt.gc.collectMinor();
    }
    parent = roots[0].ptr.?;
    child = roots[1].ptr.?;
    try std.testing.expect(parent.isCompact8());
    try std.testing.expectEqual(gc_mod.Generation.old, child.getGeneration());
    child.setColor(.white);
    rt.gc.major_marking_active = true;
    defer {
        rt.gc.major_marking_active = false;
        rt.gc.gray_stack.clearRetainingCapacity();
    }
    const args = [_]types.TypedVal{types.TypedVal.fromManaged(.ref, parent)};
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(types.ValTag.bool, r_st.value.tag);
    try std.testing.expect(r_st.value.payload != 0);
    try std.testing.expectEqual(@as(?*gc_mod.GcObject, null), parent.asCompact8().getEdgesConst()[0]);
    try std.testing.expectEqual(gc_mod.MarkColor.gray, child.getColor());
}

test "Track B (#797-4): BlockCache invalidates dst on strict_eq/conv_scalar overwrite in same block" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // Same basic block: allocate CompactObj8(510), read r0.f0 (populates bcache[r0]), overwrite r0 via strict_eq/conv_scalar, then read r0.f0 again!
    const ops_eq = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 0, .imm32 = 510 }, // 1
        .{ .op = .const_i32, .dst = 3, .imm32 = 42 }, // 2
        .{ .op = .field_set, .dst = 3, .a = 0, .b = 0 }, // 3: initializes f0 & populates bcache[r0]
        .{ .op = .field_get, .dst = 1, .a = 0, .b = 0 }, // 4: bcache hit on r0
        .{ .op = .strict_eq, .dst = 0, .a = 0, .b = 0, .imm32 = 0 }, // 5: overwrites r0 with bool(true)!
        .{ .op = .field_get, .dst = 2, .a = 0, .b = 0 }, // 6: must NOT dereference bool(1) as CompactObj8!
        .{ .op = .ret, .a = 2 }, // 7
    };
    const ops_conv = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .new_obj, .dst = 0, .a = 1, .b = 0, .imm32 = 510 }, // 1
        .{ .op = .const_i32, .dst = 3, .imm32 = 7 }, // 2
        .{ .op = .field_set, .dst = 3, .a = 0, .b = 0 }, // 3: initializes f0 & populates bcache[r0]
        .{ .op = .field_get, .dst = 1, .a = 0, .b = 0 }, // 4: bcache hit on r0
        .{ .op = .conv_scalar, .dst = 0, .a = 3, .imm32 = @intFromEnum(bc.ConvCode.wrap_to_u8) }, // 5: overwrites r0 with u32(7)!
        .{ .op = .field_get, .dst = 2, .a = 0, .b = 0 }, // 6: must NOT dereference u32(7) as CompactObj8!
        .{ .op = .ret, .a = 2 }, // 7
    };
    var fid0: [32]u8 = @splat(0);
    var fid1: [32]u8 = @splat(0);
    fid0[0] = 209;
    fid1[0] = 210;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xF4),
        .abi_hash = @splat(0xF2),
        .static_schema_hash = @splat(0xF3),
        .type_table = &.{.{ .numeric_type_id = 510, .kind = .class, .scalar_fields = 1, .ref_fields = 0 }},
        .functions = &.{
            .{ .function_id = fid0, .param_count = 0, .reg_count = 4, .ops = &ops_eq },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 4, .ops = &ops_conv },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();
    try std.testing.expectEqual(@as(usize, 1), mod.compact_descs.len);

    for ([_][32]u8{ fid0, fid1 }) |fid| {
        const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = false, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = true });
        try std.testing.expectEqual(types.OutcomeStatus.trap, r_un.status);
        try std.testing.expectEqual(r_un.status, r_st.status);
        try std.testing.expectEqualStrings(r_un.code, r_st.code);
    }
}

test "Track B (#797-2): bounded callee inline enforces depth_limit via ras_max_depth" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    const leaf_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 1 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const drv_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 41 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
    };
    var fid0: [32]u8 = @splat(0);
    var fid1: [32]u8 = @splat(0);
    fid0[0] = 211;
    fid1[0] = 212;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xF5),
        .abi_hash = @splat(0xF2),
        .static_schema_hash = @splat(0xF3),
        .functions = &.{
            .{ .function_id = fid0, .param_count = 1, .reg_count = 4, .ops = &leaf_ops },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 4, .ops = &drv_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .call_depth = 1, .use_superinstructions = false, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .call_depth = 1, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_un.status);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_st.status);
    try std.testing.expectEqualStrings(r_un.code, r_st.code);
}

test "Wave 1 fix (#812-1): overlapping call window with odd arg_base preserves even reg_file.sp" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // `driver` calls `mid` with odd `arg_base = 1` (dead tail after call -> CALL_FLAG_OVERLAP_OK).
    // `mid` triggers a `guard_fn_id` mismatch into `execUnfusedFrom -> execCallVtableSlow -> execFunctionInModuleArgs`,
    // which asserts `(base_sp & 1) == 0`.
    const leaf_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 42 },
        .{ .op = .ret, .a = 1 },
    };
    const mid_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .guard_fn_id, .dst = 2, .a = 0, .b = @intFromEnum(bc.GuardFnMode.vtable_type_id), .imm32 = 999 },
        .{ .op = .call_vtable, .dst = 2, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 2 },
    };
    const drv_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .new_obj, .dst = 1, .a = 0, .b = 0, .imm32 = 601 },
        .{ .op = .call_direct, .dst = 0, .a = 1, .b = 1, .imm32 = 1 },
        .{ .op = .ret, .a = 0 },
    };
    var fid0: [32]u8 = @splat(0);
    var fid1: [32]u8 = @splat(0);
    var fid2: [32]u8 = @splat(0);
    fid0[0] = 221;
    fid1[0] = 222;
    fid2[0] = 223;
    const vtbl = [_]u32{0};
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xF6),
        .abi_hash = @splat(0xF2),
        .static_schema_hash = @splat(0xF3),
        .type_table = &.{.{ .numeric_type_id = 601, .kind = .class, .scalar_fields = 0, .ref_fields = 0, .vtable_fn_indices = &vtbl }},
        .functions = &.{
            .{ .function_id = fid0, .param_count = 1, .reg_count = 3, .ops = &leaf_ops },
            .{ .function_id = fid1, .param_count = 1, .reg_count = 4, .ops = &mid_ops },
            .{ .function_id = fid2, .param_count = 0, .reg_count = 6, .ops = &drv_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, fid2, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = false, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid2, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(@as(u64, 42), r_st.value.payload);
    try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
}

test "Wave 1 fix (#812-2): emitRasProlog seeds entry_tags and zeroes tail when entry_tags.len < reg_count" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // Mirrors Permute#permute shape: `reg_count = 58` (`rcnt - pcnt = 56 > 48` loop path),
    // recursive `OP_MOV_SS` into `r33`, base-case `super_br_if_eq_imm` checking `tags[1] == .i32`.
    const rec_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 0 },
        .{ .op = .strict_eq, .dst = 6, .a = 1, .b = 7 },
        .{ .op = .cond_br, .a = 6, .imm32 = 10 },
        .{ .op = .const_i32, .dst = 9, .imm32 = 1 },
        .{ .op = .sub_i32, .dst = 5, .a = 1, .b = 9 },
        .{ .op = .mov, .dst = 32, .a = 0 },
        .{ .op = .mov, .dst = 33, .a = 5 },
        .{ .op = .call_direct, .dst = 10, .a = 32, .b = 2, .imm32 = 0 },
        .{ .op = .ret, .a = 10 },
        .{ .op = .const_i32, .dst = 11, .imm32 = 77 },
        .{ .op = .ret, .a = 11 },
    };
    const drv_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 6 },
        .{ .op = .call_direct, .dst = 2, .a = 0, .b = 2, .imm32 = 0 },
        .{ .op = .ret, .a = 2 },
    };
    var fid0: [32]u8 = @splat(0);
    var fid1: [32]u8 = @splat(0);
    fid0[0] = 224;
    fid1[0] = 225;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xF7),
        .abi_hash = @splat(0xF2),
        .static_schema_hash = @splat(0xF3),
        .functions = &.{
            .{ .function_id = fid0, .param_count = 2, .reg_count = 58, .ops = &rec_ops },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 4, .ops = &drv_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    // Force `entry_tags.len < reg_count` (34 < 58) with `r33` still inside `entry_tags`,
    // exercising both copy loop and tail zero-fill in `emitRasProlog` (`emitSeedEntryTags`).
    const orig_et = mod.functions[0].predecoded.entry_tags;
    const trunc_len: usize = @min(@as(usize, 34), orig_et.len);
    const trunc_et = try alloc.dupe(ValTag, orig_et[0..trunc_len]);
    defer alloc.free(trunc_et);
    mod.functions[0].predecoded.entry_tags = trunc_et;
    defer mod.functions[0].predecoded.entry_tags = orig_et;
    try std.testing.expect(mod.functions[0].predecoded.entry_tags.len < mod.functions[0].reg_count);

    const r_un = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .call_depth = 32, .use_superinstructions = false, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .call_depth = 32, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(@as(u64, 77), r_st.value.payload);
    try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
}

test "Wave 2 (v9-cv): checked_to_f32 f64 fast path, -0.0, NaN canon, and overflow trap parity" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    const f64_pool = [_]u64{
        @bitCast(@as(f64, 0.00390625)),
        @bitCast(@as(f64, -0.0)),
        types.CANON_NAN_F64,
        @bitCast(@as(f64, 1.0e40)), // overflows f32 -> r01-t-narrow
    };
    const mkOps = struct {
        fn make(comptime cidx: i32) [4]bc.RawOpSpec {
            return .{
                .{ .op = .fuel, .a = 1 },
                .{ .op = .const_f64, .dst = 0, .imm32 = cidx },
                .{ .op = .conv_scalar, .dst = 1, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.checked_to_f32) },
                .{ .op = .ret, .a = 1 },
            };
        }
    }.make;
    const ops0 = mkOps(0);
    const ops1 = mkOps(1);
    const ops2 = mkOps(2);
    const ops3 = mkOps(3);
    const ops_dyn = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .conv_scalar, .dst = 1, .a = 0, .imm32 = @intFromEnum(bc.ConvCode.checked_to_f32) },
        .{ .op = .ret, .a = 1 },
    };
    var fids: [5][32]u8 = @splat(@splat(0));
    for (0..5) |i| fids[i][0] = @intCast(230 + i);
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xF8),
        .abi_hash = @as([32]u8, @splat(0xF2)),
        .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .const_pool_f64 = &f64_pool,
        .functions = &.{
            .{ .function_id = fids[0], .param_count = 0, .reg_count = 2, .ops = &ops0 },
            .{ .function_id = fids[1], .param_count = 0, .reg_count = 2, .ops = &ops1 },
            .{ .function_id = fids[2], .param_count = 0, .reg_count = 2, .ops = &ops2 },
            .{ .function_id = fids[3], .param_count = 0, .reg_count = 2, .ops = &ops3 },
            .{ .function_id = fids[4], .param_count = 1, .reg_count = 2, .ops = &ops_dyn },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    for (0..4) |i| {
        const r_un = vm_eval.eval_bytecode(rt, &mod, fids[i], &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = false, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fids[i], &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = true });
        try std.testing.expectEqual(r_un.status, r_st.status);
        try std.testing.expectEqualStrings(r_un.code, r_st.code);
        try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
        if (r_un.status == .ok) try std.testing.expectEqual(r_un.value.payload, r_st.value.payload);
    }
    const arg_neg0 = TypedVal.fromF64Bits(@bitCast(@as(f64, -0.0)));
    const arg_ovf = TypedVal.fromF64Bits(@bitCast(@as(f64, 1.0e40)));
    const r_d0 = vm_eval.eval_bytecode(rt, &mod, fids[4], &.{arg_neg0}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_d0.status);
    try std.testing.expectEqual(@as(u64, 0x8000_0000), r_d0.value.payload);
    const r_d1 = vm_eval.eval_bytecode(rt, &mod, fids[4], &.{arg_ovf}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_d1.status);
    try std.testing.expectEqualStrings("r01-t-narrow", r_d1.code);
}

test "Wave 2 (v9-cv): direct_slab compile stats, retireAll/reclaimRetired, and init-only skip" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const init_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 7 },
        .{ .op = .global_set, .a = 0, .imm32 = 0 },
        .{ .op = .ret },
    };
    const hot_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 42 },
        .{ .op = .ret, .a = 0 },
    };
    var fid0: [32]u8 = @splat(0);
    var fid1: [32]u8 = @splat(0);
    fid0[0] = 240;
    fid1[0] = 241;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xF9),
        .abi_hash = @as([32]u8, @splat(0xF2)),
        .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .global_count = 1,
        .functions = &.{
            .{ .function_id = fid0, .param_count = 0, .reg_count = 1, .ops = &init_ops },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 1, .ops = &hot_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    var cache: StencilCache = .{};
    defer cache.deinit(alloc);
    try std.testing.expect(cache.ensureModulePcFn(alloc, &mod, 1, 0, 0, true) == null);
    try std.testing.expectEqual(@as(usize, 0), cache.slabs.items.len);
    const sfn = cache.ensureModulePcFn(alloc, &mod, 1, 1, 0, true);
    try std.testing.expect(sfn != null);
    try std.testing.expectEqual(@as(usize, 1), cache.slabs.items.len);
    try std.testing.expectEqual(cache.cumulative_compile_ns, cache.compile_ns);
    try std.testing.expect(cache.initial_compile_ns > 0);
    if (builtin.target.os.tag == .windows) try std.testing.expect(cache.slabs.items[0].seh_registered);
    cache.retireAll(alloc, false);
    try std.testing.expectEqual(@as(usize, 1), cache.retired_slabs.items.len);
    try std.testing.expectEqual(@as(u64, 1), cache.reclaimRetired(alloc, true));
    try std.testing.expectEqual(@as(usize, 0), cache.retired_slabs.items.len);
}

test "Wave 2 (v9-cv): callTrsSkinDirect x86_64_sysv parity, 0 VecStore allocs, and fallback" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 256);
    defer rt.destroy();
    const interp_mod = @import("interpreter.zig");

    var v_desc = [_]predecode.VecChainDesc{
        .{ .dst = 0, .r0 = 0, .r1 = 1, .r2 = 0xFF, .r3 = 3, .r4 = 4, .r5 = 5, .dst_vreg = 0, .flags = 0 },
        .{ .dst = 2, .r0 = 0, .r1 = 0, .r2 = 2, .r3 = 6, .r4 = 0xFF, .r5 = 0xFF, .dst_vreg = 6, .flags = 0 },
        .{ .dst = 0, .r0 = 7, .r1 = 8, .r2 = 9, .r3 = 0xFF, .r4 = 0xFF, .r5 = 0xFF, .dst_vreg = 0, .flags = 0 },
    };
    const dummy_ops = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .ret } };
    var fid0: [32]u8 = @splat(0);
    fid0[0] = 242;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xFA),
        .abi_hash = @as([32]u8, @splat(0xF2)),
        .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .functions = &.{.{ .function_id = fid0, .param_count = 0, .reg_count = 10, .ops = &dummy_ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();
    const inst = try interp_mod.VmInstance.create(rt, &mod, &rt.capabilities, .{});
    defer inst.destroy();
    try inst.reg_file.ensureVregCapacity(rt.allocator, 16);
    const vp = inst.reg_file.vregs;
    vp[0] = .{ 1, 0, 0, 0 }; vp[1] = .{ 0, 1, 0, 0 }; vp[2] = .{ 0, 0, 1, 0 }; vp[3] = .{ 1, 2, 3, 1 };
    vp[4] = .{ 0, 0, 0, 1 }; // identity quat
    vp[5] = .{ 0, 0, 0, 0 }; // acc
    var vals: [10]u64 = @splat(0);
    var tags: [10]ValTag = @splat(.f32);
    vals[0] = reg_file_mod.packInlineVregRaw(0); tags[0] = .mat4f;
    vals[1] = reg_file_mod.packInlineVregRaw(4); tags[1] = .quatf;
    vals[2] = reg_file_mod.packInlineVregRaw(5); tags[2] = .vec3f;
    inline for (.{ 3, 4, 5, 6 }) |r| vals[r] = @as(u32, @bitCast(@as(f32, 1.0)));
    vals[7] = @as(u32, @bitCast(@as(f32, 2.0)));
    vals[8] = @as(u32, @bitCast(@as(f32, 3.0)));
    vals[9] = @as(u32, @bitCast(@as(f32, 4.0)));
    var fs = LoopFrameState{
        .vm = inst, .phys_ops = 0, .entry_fctx = undefined, .entry_cf_sp = 0, .entry_cs_len = 0, .depth_limit = 32,
        .cur_mod = &mod, .cur_func = &mod.functions[0], .cur_fn_idx = 0,
        .const_f64 = mod.const_pool_f64.ptr, .ops_base = mod.functions[0].predecoded.inst8_stream.ptr,
        .side16_base = mod.functions[0].predecoded.fused_stream.ptr, .array_ics = mod.functions[0].predecoded.array_ics.ptr,
        .blocks = mod.functions[0].predecoded.fused_blocks.ptr, .cur_base_sp = 0, .cur_frame_idx = 0,
        .cur_reg_count = 10, .scalars = &vals, .tags = &tags, .vregs = vp.ptr,
        .cur_mask = &mod.functions[0].predecoded.may_hold_ref, .cur_pure = true,
        .blk_start = 0, .blk_cost = 1, .phys_limit = 1000, .fuel_enabled = false,
        .sc_epoch = 0, .fuel_snap = 0, .active_arena = rt.activeArena(),
        .callee_mod = &mod, .compact_descs = mod.compact_descs.ptr,
    };
    const allocs_before = rt.vec_store.getAllocCount();
    try std.testing.expectEqual(@as(u8, 1), sx.callTrsSkinDirect(&fs, &vals, &tags, &v_desc));
    try std.testing.expectEqual(allocs_before, rt.vec_store.getAllocCount());
    try std.testing.expectEqual(ValTag.vec3f, tags[2]);
    const out = vp[6];
    // Local pos=(2,3,4), parent trans=(1,2,3) -> world trans=(3,5,7), world*(2,3,4,1)=(5,8,11)
    try std.testing.expectEqual(@as(f32, 5.0), out[0]);
    try std.testing.expectEqual(@as(f32, 8.0), out[1]);
    try std.testing.expectEqual(@as(f32, 11.0), out[2]);
    // Tag mismatch returns 0 so caller falls back to .fastcall_builtin.
    tags[7] = .i32;
    try std.testing.expectEqual(@as(u8, 0), sx.callTrsSkinDirect(&fs, &vals, &tags, &v_desc));
}

test "Wave V10 (v10-cb): BlockCache snapshot/restore, single-pred preservation, and merge-target clear" {
    const alloc = std.testing.allocator;
    var bc_state = BlockCache{};
    try std.testing.expect(!bc_state.has_any);
    try std.testing.expect(!bc_state.checkOrRecordCompact(3, 0x0100_0005));
    try std.testing.expect(bc_state.has_any);
    try std.testing.expect(bc_state.checkOrRecordCompact(3, 0x0100_0005));
    var pairs: std.ArrayList(sx.BcachePair) = .empty;
    defer pairs.deinit(alloc);
    const sn = (try bc_state.snapshot(alloc, &pairs)).?;
    try std.testing.expectEqual(@as(u16, 1), sn.len);
    bc_state.invalidate(3);
    try std.testing.expect(!bc_state.checkOrRecordCompact(3, 0x0100_0005));
    bc_state.clear();
    try std.testing.expect(!bc_state.has_any);
    bc_state.restore(pairs.items[sn.start..][0..sn.len]);
    try std.testing.expect(bc_state.has_any);
    try std.testing.expect(bc_state.checkOrRecordCompact(3, 0x0100_0005));

    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");
    // CompactObj8 (2 scalar fields -> fits inline!). Keep fn non-RAS so getPcFn returns raw body offset (or null if bcache-warm!).
    // pc=0: fuel, 1: new_obj(r1), 2: const 10(r2), 3: field_set r1.f0=r2, 4: const 20(r3), 5: field_set r1.f1=r3,
    // 6: field_get r4=r1.f0 (warms bcache[r1]), 7: cond_br r0 -> pc 10 (single-pred then!),
    // 8 (else, pred=1): field_get r5=r1.f1, 9: br -> pc 11 (merge!),
    // 10 (then, pred=1): field_get r5=r1.f1,
    // 11 (merge, pred=2): add_i32 r6=r4+r5, 12: ret r6.
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .new_obj, .dst = 1, .a = 2, .b = 0, .imm32 = 501 }, // 1
        .{ .op = .const_i32, .dst = 2, .imm32 = 10 }, // 2
        .{ .op = .field_set, .a = 1, .b = 0, .dst = 2 }, // 3
        .{ .op = .const_i32, .dst = 3, .imm32 = 20 }, // 4
        .{ .op = .field_set, .a = 1, .b = 1, .dst = 3 }, // 5
        .{ .op = .field_get, .dst = 4, .a = 1, .b = 0 }, // 6
        .{ .op = .cond_br, .a = 0, .imm32 = 10 }, // 7
        .{ .op = .field_get, .dst = 5, .a = 1, .b = 1 }, // 8 (else, single-pred)
        .{ .op = .br, .imm32 = 11 }, // 9
        .{ .op = .field_get, .dst = 5, .a = 1, .b = 1 }, // 10 (then, single-pred)
        .{ .op = .add_i32, .dst = 6, .a = 4, .b = 5 }, // 11 (merge, pred=2)
        .{ .op = .ret, .a = 6 }, // 12
    };
    var fid: [32]u8 = @splat(0);
    fid[0] = 244;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xFB),
        .abi_hash = @as([32]u8, @splat(0xF2)),
        .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .type_table = &.{.{ .numeric_type_id = 501, .kind = .class, .scalar_fields = 2, .ref_fields = 0 }},
        .functions = &.{.{ .function_id = fid, .param_count = 1, .reg_count = 7, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    var cache: StencilCache = .{};
    defer cache.deinit(alloc);
    try std.testing.expect(cache.ensureModulePcFn(alloc, &mod, 1, 0, 0, true) != null);
    // Find fused PCs of the single-pred else/then field_get and the merge add_i32.
    const fops = mod.functions[0].predecoded.inst8_stream;
    var found_merge = false;
    for (fops, 0..) |ins, pc| {
        if (ins.op == @intFromEnum(Op.add_i32) or ins.op == regtypes.OP_ADD_I32_SS) {
            try std.testing.expect(cache.getPcFn(0, pc) != null);
            found_merge = true;
        } else if (pc > 0 and (ins.op == regtypes.OP_FIELD_GET_COMPACT_SCALAR)) {
            if (fops[pc - 1].op == @intFromEnum(Op.cond_br) or fops[pc - 1].op == @intFromEnum(Op.br)) {
                try std.testing.expect(cache.getPcFn(0, pc) == null);
            }
        }
    }
    try std.testing.expect(found_merge);

    for ([_]bool{ false, true }) |cond| {
        const arg = TypedVal.fromBool(cond);
        const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &.{arg}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = false, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &.{arg}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = true });
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
        try std.testing.expectEqual(r_un.status, r_st.status);
        try std.testing.expectEqual(@as(i32, 30), r_st.value.asI32());
        try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
        const exact = r_st.fuel_consumed;
        const r_ok = vm_eval.eval_bytecode(rt, &mod, fid, &.{arg}, &rt.capabilities, .{ .semantic_fuel = exact, .use_superinstructions = true, .enable_stencil = true });
        const r_tr = vm_eval.eval_bytecode(rt, &mod, fid, &.{arg}, &rt.capabilities, .{ .semantic_fuel = exact - 1, .use_superinstructions = true, .enable_stencil = true });
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_ok.status);
        try std.testing.expectEqual(types.OutcomeStatus.trap, r_tr.status);
        try std.testing.expectEqualStrings("r01-t-fuel", r_tr.code);
    }
}

test "Wave V10 (v10-cb): compact cold-exit / ras_miss_desc_stub nested RAS, exactFuel, and SEH unwind" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");
    // fn 0: init-only callee (skipped by stencilFnShouldCompile -> forces ras_miss_desc_stub / call_push at depth >= 2!).
    const cold_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 5 },
        .{ .op = .global_set, .a = 1, .imm32 = 0 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    // fn 1: recursive RAS fn calling fn 1 down to 0, then calling ineligible fn 0 (triggers m_compact at nested depth!).
    const rec_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, // 1
        .{ .op = .le_i32, .dst = 2, .a = 0, .b = 1 }, // 2
        .{ .op = .cond_br, .a = 2, .imm32 = 8 }, // 3
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 }, // 4
        .{ .op = .sub_i32, .dst = 4, .a = 0, .b = 3 }, // 5
        .{ .op = .call_direct, .dst = 5, .a = 4, .b = 1, .imm32 = 1 }, // 6
        .{ .op = .ret, .a = 5 }, // 7
        .{ .op = .call_direct, .dst = 6, .a = 0, .b = 1, .imm32 = 0 }, // 8 -> cold fn 0!
        .{ .op = .ret, .a = 6 }, // 9
    };
    var fid0: [32]u8 = @splat(0); var fid1: [32]u8 = @splat(0);
    fid0[0] = 245; fid1[0] = 246;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xFC),
        .abi_hash = @as([32]u8, @splat(0xF2)),
        .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .global_count = 1,
        .functions = &.{
            .{ .function_id = fid0, .param_count = 1, .reg_count = 3, .ops = &cold_ops },
            .{ .function_id = fid1, .param_count = 1, .reg_count = 7, .ops = &rec_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    const arg = TypedVal.fromI32(4);
    const r_un = vm_eval.eval_bytecode(rt, &mod, fid1, &.{arg}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = false, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid1, &.{arg}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(r_un.status, r_st.status);
    try std.testing.expectEqual(@as(i32, 5), r_st.value.asI32());
    try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
    const exact = r_st.fuel_consumed;
    const r_ok = vm_eval.eval_bytecode(rt, &mod, fid1, &.{arg}, &rt.capabilities, .{ .semantic_fuel = exact, .use_superinstructions = true, .enable_stencil = true });
    const r_tr = vm_eval.eval_bytecode(rt, &mod, fid1, &.{arg}, &rt.capabilities, .{ .semantic_fuel = exact - 1, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_ok.status);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_tr.status);
    try std.testing.expectEqualStrings("r01-t-fuel", r_tr.code);

    if (builtin.target.os.tag == .windows) {
        var cache: StencilCache = .{};
        defer cache.deinit(alloc);
        try std.testing.expect(cache.ensureModulePcFn(alloc, &mod, 1, 1, 0, true) != null);
        const slab = cache.slabs.items[0];
        const Win = struct {
            extern "kernel32" fn RtlLookupFunctionEntry(ControlPc: u64, ImageBase: *u64, HistoryTable: ?*anyopaque) callconv(.winapi) ?*const sx.WinRuntimeFunction;
        };
        const tbl: [*]const sx.WinRuntimeFunction = @ptrCast(@alignCast(slab.seh_table.?));
        const base = @intFromPtr(slab.ptr);
        for (0..slab.seh_count) |ri| {
            var ib: u64 = 0;
            try std.testing.expect(Win.RtlLookupFunctionEntry(base + tbl[ri].begin_address, &ib, null) != null);
            try std.testing.expectEqual(base, ib);
        }
    }
}

test "Wave V10 (v10-cb): emitCallRetThunks(need_call=false) skips thunk_call_intra cleanly" {
    const alloc = std.testing.allocator;
    const ops = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .ret } };
    var fid: [32]u8 = @splat(0);
    fid[0] = 247;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xFD),
        .abi_hash = @as([32]u8, @splat(0xF2)),
        .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .functions = &.{.{ .function_id = fid, .param_count = 0, .reg_count = 1, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    var buf: [4096]u8 = @splat(0);
    var cb = StencilCodeBuf{ .buf = &buf, .pos = 0 };
    defer cb.self_fixups.deinit(alloc);
    try cb.emitCallRetThunks(alloc, &mod, 1, probeHotHookLayout(), false);
    try std.testing.expect(!cb.overflow);
    try std.testing.expectEqual(std.math.maxInt(u32), cb.thunk_call_intra);
    try std.testing.expect(cb.thunk_ret_intra < cb.pos);
    for (cb.self_fixups.items) |sf| {
        try std.testing.expect(sf.patch_off + 8 <= cb.pos);
    }
}

test "Wave 3B (v10b): hotness-gated lazy compilation promotes deferred helper and stub on 2nd call" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 256);
    defer rt.destroy();
    const interp_mod = @import("interpreter.zig");
    const vm_eval = @import("eval-bridge.zig");

    // 14 functions total (> 12) and > 520 ops via padding nops in cold functions so Slab 0 defers non-loop fns.
    const pad_n = 55;
    var pad_ops: [pad_n + 2]bc.RawOpSpec = undefined;
    pad_ops[0] = .{ .op = .fuel, .a = 1 };
    for (1..pad_n + 1) |k| pad_ops[k] = .{ .op = .nop };
    pad_ops[pad_n + 1] = .{ .op = .ret, .a = 0 };

    // fn 0: main(x) -> calls helper(fn 1) twice + stub(fn 2) twice + loop(fn 3)
    const main_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
        .{ .op = .call_direct, .dst = 2, .a = 1, .b = 1, .imm32 = 1 },
        .{ .op = .call_direct, .dst = 3, .a = 0, .b = 0, .imm32 = 2 },
        .{ .op = .call_direct, .dst = 4, .a = 0, .b = 0, .imm32 = 2 },
        .{ .op = .call_direct, .dst = 5, .a = 2, .b = 1, .imm32 = 3 },
        .{ .op = .add_i32, .dst = 6, .a = 5, .b = 3 },
        .{ .op = .add_i32, .dst = 7, .a = 6, .b = 4 },
        .{ .op = .ret, .a = 7 },
    };
    // fn 1: deferred non-loop helper (adds 5)
    const helper_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 5 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 }, .{ .op = .ret, .a = 2 },
    };
    // fn 2: trivial stub (<= 4 ops, returns const_i32 7) -> must NOT be permanently blocked!
    const stub_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 0, .imm32 = 7 }, .{ .op = .ret, .a = 0 },
    };
    // fn 3: loop fn (sums 0..n-1)
    const loop_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, .{ .op = .const_i32, .dst = 2, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 }, .{ .op = .fuel, .a = 2 },
        .{ .op = .lt_i32, .dst = 4, .a = 1, .b = 0 }, .{ .op = .bool_not, .dst = 5, .a = 4 },
        .{ .op = .cond_br, .a = 5, .imm32 = 11 }, .{ .op = .add_i32, .dst = 2, .a = 2, .b = 1 },
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 3 }, .{ .op = .br, .imm32 = 4 }, .{ .op = .ret, .a = 2 },
    };
    var fids: [14][32]u8 = @splat(@splat(0));
    var fspecs: [14]bc.RawFnSpec = undefined;
    for (0..14) |i| fids[i][0] = @intCast(210 + i);
    fspecs[0] = .{ .function_id = fids[0], .param_count = 1, .reg_count = 8, .ops = &main_ops };
    fspecs[1] = .{ .function_id = fids[1], .param_count = 1, .reg_count = 3, .ops = &helper_ops };
    fspecs[2] = .{ .function_id = fids[2], .param_count = 0, .reg_count = 1, .ops = &stub_ops };
    fspecs[3] = .{ .function_id = fids[3], .param_count = 1, .reg_count = 6, .ops = &loop_ops };
    for (4..14) |i| fspecs[i] = .{ .function_id = fids[i], .param_count = 1, .reg_count = 1, .ops = &pad_ops };

    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xFE), .abi_hash = @as([32]u8, @splat(0xF2)), .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .functions = &fspecs,
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    const inst = try interp_mod.VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 500, .enable_stencil = true });
    defer inst.destroy();
    const arg = TypedVal.fromI32(2);
    // Run 1: Slab 0 compiles only fn 0 (requested) + fn 3 (loop); fn 1 & fn 2 hit 2 calls -> promoted for Slab 1!
    const r1 = inst.callFunction(fids[0], &.{arg}, .{ .semantic_fuel = 500, .enable_stencil = true }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r1.status);
    try std.testing.expectEqual(@as(i32, 80), r1.value.asI32()); // x=2 -> 12 -> sum(0..11)=66 + 7 + 7 = 80
    try std.testing.expect(inst.stencil_cache.deferred_any);
    try std.testing.expectEqual(@as(u32, 2), inst.stencil_cache.compiled_fns);
    try std.testing.expect(inst.stencil_cache.needs_tier_up);
    const init_ns = inst.stencil_cache.initial_compile_ns;
    // Run 2: triggers quiescent tier-up into Slab 1 containing fn 0, 1, 2, 3 (cold pad fns 4..13 stay uncompiled!).
    const r2 = inst.callFunction(fids[0], &.{arg}, .{ .semantic_fuel = 500, .enable_stencil = true }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r2.status);
    try std.testing.expectEqual(@as(i32, 80), r2.value.asI32());
    try std.testing.expectEqual(@as(u32, 4), inst.stencil_cache.compiled_fns);
    try std.testing.expect(inst.stencil_cache.cumulative_compile_ns >= init_ns);
    try std.testing.expect(inst.stencil_cache.getPcFn(1, 0) != null);
    try std.testing.expect(inst.stencil_cache.getPcFn(2, 0) != null);
    try std.testing.expect(inst.stencil_cache.getPcFn(4, 0) == null);
    // Direct ensureModulePcFn for deferred fn 5 promotes it immediately without waiting for 2nd call.
    try std.testing.expect(inst.stencil_cache.ensureModulePcFn(alloc, &mod, inst.code_version_epoch, 5, 0, true) != null);
    try std.testing.expectEqual(@as(u32, 5), inst.stencil_cache.compiled_fns);
    try std.testing.expect(inst.stencil_cache.getPcFn(6, 0) == null);

    const r_un = vm_eval.eval_bytecode(rt, &mod, fids[0], &.{arg}, &rt.capabilities, .{ .semantic_fuel = 500, .use_superinstructions = false, .enable_stencil = false });
    try std.testing.expectEqual(r_un.fuel_consumed, r1.fuel_consumed);
    try std.testing.expectEqual(r_un.fuel_consumed, r2.fuel_consumed);
    const exact = r2.fuel_consumed;
    const r_ok = vm_eval.eval_bytecode(rt, &mod, fids[0], &.{arg}, &rt.capabilities, .{ .semantic_fuel = exact, .use_superinstructions = true, .enable_stencil = true });
    const r_tr = vm_eval.eval_bytecode(rt, &mod, fids[0], &.{arg}, &rt.capabilities, .{ .semantic_fuel = exact - 1, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_ok.status);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_tr.status);
    try std.testing.expectEqualStrings("r01-t-fuel", r_tr.code);
}

test "Wave 3B (v10b): fill-null packed_ref array_push bulk loop parity, grow fallback, and exactFuel" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .array_new, .dst = 1, .a = 0, .b = 0, .imm32 = 12 }, // 1
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // 2: i = 0
        .{ .op = .fuel, .a = 2 }, // 3
        .{ .op = .lt_i32, .dst = 3, .a = 2, .b = 0 }, // 4
        .{ .op = .bool_not, .dst = 4, .a = 3 }, // 5
        .{ .op = .cond_br, .a = 4, .imm32 = 11 }, // 6
        .{ .op = .const_null, .dst = 5 }, // 7
        .{ .op = .array_push, .dst = 6, .a = 1, .b = 5 }, // 8
        .{ .op = .const_i32, .dst = 7, .imm32 = 1 }, // 9
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 7 }, // 10
        .{ .op = .br, .imm32 = 3 }, // 11 (Wait: fix cond_br target to 12!)
        .{ .op = .array_len, .dst = 8, .a = 1 }, // 12
        .{ .op = .ret, .a = 8 }, // 13
    };
    var ops_fixed = ops;
    ops_fixed[6].imm32 = 12;
    var fid: [32]u8 = @splat(0); fid[0] = 248;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xE1), .abi_hash = @as([32]u8, @splat(0xF2)), .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .functions = &.{.{ .function_id = fid, .param_count = 1, .reg_count = 9, .ops = &ops_fixed }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    for ([_]i32{ 0, 1, 7, 10, 12 }) |n| {
        const arg = TypedVal.fromI32(n);
        const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &.{arg}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &.{arg}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = true });
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
        try std.testing.expectEqual(r_un.status, r_st.status);
        try std.testing.expectEqual(@as(u32, @intCast(n)), r_st.value.asU32());
        try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
        const exact = r_st.fuel_consumed;
        const r_ok = vm_eval.eval_bytecode(rt, &mod, fid, &.{arg}, &rt.capabilities, .{ .semantic_fuel = exact, .use_superinstructions = true, .enable_stencil = true });
        const r_tr = vm_eval.eval_bytecode(rt, &mod, fid, &.{arg}, &rt.capabilities, .{ .semantic_fuel = exact - 1, .use_superinstructions = true, .enable_stencil = true });
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_ok.status);
        try std.testing.expectEqual(types.OutcomeStatus.trap, r_tr.status);
        try std.testing.expectEqualStrings("r01-t-fuel", r_tr.code);
    }
}

test "Wave 3B (v10b): ras_step_shift=7 with 74-reg loop fn and excluded 150-reg non-loop wrapper" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 256);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    const wrap_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 1 },
        .{ .op = .ret, .a = 1 },
    };
    const rec_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 0 },
        .{ .op = .le_i32, .dst = 2, .a = 0, .b = 1 }, .{ .op = .cond_br, .a = 2, .imm32 = 9 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 }, .{ .op = .sub_i32, .dst = 4, .a = 0, .b = 3 },
        .{ .op = .call_direct, .dst = 5, .a = 4, .b = 1, .imm32 = 1 },
        .{ .op = .add_i32, .dst = 6, .a = 5, .b = 0 }, .{ .op = .ret, .a = 6 },
        .{ .op = .ret, .a = 1 },
    };
    var fid0: [32]u8 = @splat(0); var fid1: [32]u8 = @splat(0);
    fid0[0] = 249; fid1[0] = 250;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xE2), .abi_hash = @as([32]u8, @splat(0xF2)), .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .functions = &.{
            .{ .function_id = fid0, .param_count = 1, .reg_count = 150, .ops = &wrap_ops },
            .{ .function_id = fid1, .param_count = 1, .reg_count = 74, .ops = &rec_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    const arg = TypedVal.fromI32(10);
    const r_un = vm_eval.eval_bytecode(rt, &mod, fid0, &.{arg}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = false, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid0, &.{arg}, &rt.capabilities, .{ .semantic_fuel = 100, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(@as(i32, 55), r_st.value.asI32());
    try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
    const exact = r_st.fuel_consumed;
    const r_ok = vm_eval.eval_bytecode(rt, &mod, fid0, &.{arg}, &rt.capabilities, .{ .semantic_fuel = exact, .use_superinstructions = true, .enable_stencil = true });
    const r_tr = vm_eval.eval_bytecode(rt, &mod, fid0, &.{arg}, &rt.capabilities, .{ .semantic_fuel = exact - 1, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_ok.status);
    try std.testing.expectEqual(types.OutcomeStatus.trap, r_tr.status);
    try std.testing.expectEqualStrings("r01-t-fuel", r_tr.code);
}

test "Wave 3B (v10b): RAS fill-null phys_limit exit, cmp/not exit materialization, and deferred vtable getter bounds" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 512);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // 1. Self-recursive RAS fn (depth 2) with top-tested fill-null loop reading cmp_dst, not_dst, and aliased cmp==not.
    const ras_fn_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, // 1
        .{ .op = .le_i32, .dst = 2, .a = 0, .b = 1 }, // 2
        .{ .op = .cond_br, .a = 2, .imm32 = 17 }, // 3 -> base case
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 }, // 4
        .{ .op = .sub_i32, .dst = 4, .a = 0, .b = 3 }, // 5
        .{ .op = .call_direct, .dst = 5, .a = 4, .b = 1, .imm32 = 0 }, // 6
        .{ .op = .array_new, .dst = 6, .a = 0, .b = 0, .imm32 = 12 }, // 7
        .{ .op = .const_i32, .dst = 7, .imm32 = 0 }, // 8: i = 0
        .{ .op = .const_i32, .dst = 8, .imm32 = 4 }, // 9: bound = 4
        .{ .op = .fuel, .a = 2 }, // 10: hdr
        .{ .op = .lt_i32, .dst = 9, .a = 7, .b = 8 }, // 11: cmp_dst = r9
        .{ .op = .bool_not, .dst = 10, .a = 9 }, // 12: not_dst = r10
        .{ .op = .cond_br, .a = 10, .imm32 = 18 }, // 13 -> exit
        .{ .op = .const_null, .dst = 11 }, // 14
        .{ .op = .array_push, .dst = 12, .a = 6, .b = 11 }, // 15
        .{ .op = .add_i32, .dst = 7, .a = 7, .b = 3 }, // 16
        .{ .op = .br, .imm32 = 10 }, // 17 (fixed below)
        .{ .op = .cond_br, .a = 9, .imm32 = 22 }, // 18: if cmp_dst still true -> bad (-1)!
        .{ .op = .cond_br, .a = 10, .imm32 = 20 }, // 19: if not_dst true -> good!
        .{ .op = .const_i32, .dst = 13, .imm32 = 100 }, // 20 (fixed below)
        .{ .op = .add_i32, .dst = 13, .a = 13, .b = 5 }, // 21
        .{ .op = .ret, .a = 13 }, // 22
        .{ .op = .const_i32, .dst = 14, .imm32 = -1 }, // 23
        .{ .op = .ret, .a = 14 }, // 24
    };
    var rops = ras_fn_ops;
    rops[3].imm32 = 25; rops[13].imm32 = 18; rops[17].imm32 = 10; rops[18].imm32 = 23; rops[19].imm32 = 21;
    // Append base case returning 0 at pc 25
    const rops_full = rops ++ [_]bc.RawOpSpec{ .{ .op = .const_i32, .dst = 15, .imm32 = 0 }, .{ .op = .ret, .a = 15 } };
    // Fix pc 20/21/22: if not_dst false -> -1, else 100+rec
    var rf = rops_full;
    rf[19] = .{ .op = .cond_br, .a = 10, .imm32 = 20 };
    rf[20] = .{ .op = .const_i32, .dst = 13, .imm32 = 100 };
    var rf2: [28]bc.RawOpSpec = undefined;
    @memcpy(rf2[0..19], rf[0..19]);
    rf2[19] = .{ .op = .cond_br, .a = 10, .imm32 = 21 }; // true -> good
    rf2[20] = .{ .op = .br, .imm32 = 24 }; // false -> bad
    rf2[21] = .{ .op = .const_i32, .dst = 13, .imm32 = 100 };
    rf2[22] = .{ .op = .add_i32, .dst = 13, .a = 13, .b = 5 };
    rf2[23] = .{ .op = .ret, .a = 13 };
    rf2[24] = .{ .op = .const_i32, .dst = 14, .imm32 = -1 };
    rf2[25] = .{ .op = .ret, .a = 14 };
    rf2[26] = .{ .op = .const_i32, .dst = 15, .imm32 = 0 };
    rf2[27] = .{ .op = .ret, .a = 15 };
    rf2[3].imm32 = 26; rf2[18].imm32 = 24;
    // Aliased cmp_dst == not_dst (r9) test
    const alias_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .array_new, .dst = 1, .a = 0, .b = 0, .imm32 = 12 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, .{ .op = .const_i32, .dst = 3, .imm32 = 4 }, .{ .op = .const_i32, .dst = 4, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .lt_i32, .dst = 9, .a = 2, .b = 3 }, .{ .op = .bool_not, .dst = 9, .a = 9 },
        .{ .op = .cond_br, .a = 9, .imm32 = 13 }, .{ .op = .const_null, .dst = 5 }, .{ .op = .array_push, .dst = 6, .a = 1, .b = 5 },
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 4 }, .{ .op = .br, .imm32 = 5 }, .{ .op = .ret, .a = 9 },
    };
    var fid_r: [32]u8 = @splat(0); fid_r[0] = 251;
    var fid_a: [32]u8 = @splat(0); fid_a[0] = 252;
    const b1 = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xE3), .abi_hash = @as([32]u8, @splat(0xF2)), .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .functions = &.{
            .{ .function_id = fid_r, .param_count = 1, .reg_count = 16, .ops = &rf2 },
            .{ .function_id = fid_a, .param_count = 0, .reg_count = 12, .ops = &alias_ops },
        },
    });
    defer alloc.free(b1);
    var m1 = try bc.verifyAndPredecode(alloc, b1, @as([32]u8, @splat(0xF2)));
    defer m1.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &m1, fid_r, &.{TypedVal.fromI32(2)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &m1, fid_r, &.{TypedVal.fromI32(2)}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(@as(i32, 200), r_un.value.asI32());
    try std.testing.expectEqual(@as(i32, 200), r_st.value.asI32());
    try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
    // Sweep tight physical_instructions around exact boundary to hit RAS loop-exit phys_limit deopt at depth >= 1!
    const exact_p = r_st.instructions_executed;
    const p_ok = vm_eval.eval_bytecode(rt, &m1, fid_r, &.{TypedVal.fromI32(2)}, &rt.capabilities, .{ .semantic_fuel = 1000, .physical_instructions = exact_p, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, p_ok.status);
    try std.testing.expectEqual(@as(i32, 200), p_ok.value.asI32());
    for (1..@min(@as(u64, 12), exact_p)) |delta| {
        const p_un = vm_eval.eval_bytecode(rt, &m1, fid_r, &.{TypedVal.fromI32(2)}, &rt.capabilities, .{ .semantic_fuel = 1000, .physical_instructions = exact_p - delta, .use_superinstructions = false, .enable_stencil = false });
        const p_tr = vm_eval.eval_bytecode(rt, &m1, fid_r, &.{TypedVal.fromI32(2)}, &rt.capabilities, .{ .semantic_fuel = 1000, .physical_instructions = exact_p - delta, .use_superinstructions = true, .enable_stencil = true });
        try std.testing.expectEqual(types.OutcomeStatus.execution_abort, p_tr.status);
        try std.testing.expectEqual(p_un.status, p_tr.status);
        try std.testing.expectEqualStrings(p_un.code, p_tr.code);
    }
    const r_al = vm_eval.eval_bytecode(rt, &m1, fid_a, &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_al.status);
    try std.testing.expectEqual(types.ValTag.bool, r_al.value.tag);
    try std.testing.expectEqual(@as(u64, 1), r_al.value.payload);

    // 2. Large module (>12 fns, >520 ops): caller (reg_count=8, ras_step_shift=4) inlines deferred vtable getter (reg_count=32 > 16).
    const getter_ops = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .field_get, .dst = 1, .a = 0, .imm32 = 0 }, .{ .op = .ret, .a = 1 } };
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, .{ .op = .new_obj, .dst = 1, .imm32 = 701 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 77 }, .{ .op = .field_set, .dst = 2, .a = 1, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, .{ .op = .const_i32, .dst = 4, .imm32 = 1 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 3 }, .{ .op = .const_i32, .dst = 6, .imm32 = 0 },
        .{ .op = .fuel, .a = 2 }, .{ .op = .call_vtable, .dst = 7, .a = 1, .b = 1, .imm32 = 0 },
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 7 }, .{ .op = .add_i32, .dst = 3, .a = 3, .b = 4 },
        .{ .op = .lt_i32, .dst = 7, .a = 3, .b = 5 }, .{ .op = .cond_br, .a = 7, .imm32 = 8 }, .{ .op = .ret, .a = 6 },
    };
    var pad_ops: [60]bc.RawOpSpec = undefined;
    pad_ops[0] = .{ .op = .fuel, .a = 1 };
    for (1..59) |k| pad_ops[k] = .{ .op = .const_i32, .dst = 1, .imm32 = @intCast(k) };
    pad_ops[59] = .{ .op = .ret, .a = 1 };
    var fids_v: [14][32]u8 = undefined;
    var fspecs_v: [14]bc.RawFnSpec = undefined;
    for (0..14) |i| { fids_v[i] = @splat(0); fids_v[i][0] = @intCast(230 - i); }
    fspecs_v[0] = .{ .function_id = fids_v[0], .param_count = 0, .reg_count = 8, .ops = &caller_ops };
    fspecs_v[1] = .{ .function_id = fids_v[1], .param_count = 1, .reg_count = 32, .ops = &getter_ops };
    for (2..14) |i| fspecs_v[i] = .{ .function_id = fids_v[i], .param_count = 0, .reg_count = 4, .ops = &pad_ops };
    const vtbl_v = [_]u32{1};
    const b2 = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xE4), .abi_hash = @as([32]u8, @splat(0xF2)), .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .type_table = &.{.{ .numeric_type_id = 701, .kind = .class, .scalar_fields = 1, .ref_fields = 0, .vtable_fn_indices = &vtbl_v }},
        .functions = &fspecs_v,
    });
    defer alloc.free(b2);
    var m2 = try bc.verifyAndPredecode(alloc, b2, @as([32]u8, @splat(0xF2)));
    defer m2.deinit();
    const rv = vm_eval.eval_bytecode(rt, &m2, fids_v[0], &.{}, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, rv.status);
    try std.testing.expectEqual(@as(i32, 231), rv.value.asI32());
}

test "v10c: tryEmitInlineCompactPairChase exact phys_ops parity and non-RAS norm_exit_desc_stub SEH" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 512);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    const shorter_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .mov, .dst = 2, .a = 0 }, // 1: x
        .{ .op = .mov, .dst = 3, .a = 1 }, // 2: y
        .{ .op = .fuel, .a = 2 }, // 3
        .{ .op = .const_null, .dst = 5 }, // 4
        .{ .op = .strict_eq, .dst = 4, .a = 3, .b = 5, .imm32 = 0 }, // 5: y === null
        .{ .op = .cond_br, .a = 4, .imm32 = 15 }, // 6
        .{ .op = .const_null, .dst = 8 }, // 7
        .{ .op = .strict_eq, .dst = 7, .a = 2, .b = 8, .imm32 = 1 }, // 8: x !== null
        .{ .op = .cond_br, .a = 7, .imm32 = 12 }, // 9
        .{ .op = .const_bool, .dst = 7, .imm32 = 1 }, // 10
        .{ .op = .ret, .a = 7 }, // 11
        .{ .op = .field_get, .dst = 2, .a = 2, .b = 0, .imm32 = 0 }, // 12: x = x.next
        .{ .op = .field_get, .dst = 3, .a = 3, .b = 0, .imm32 = 0 }, // 13: y = y.next
        .{ .op = .br, .imm32 = 3 }, // 14
        .{ .op = .const_bool, .dst = 14, .imm32 = 0 }, // 15
        .{ .op = .ret, .a = 14 }, // 16
    };
    // Build list of length `a` in r2 and length `b` in r3, then call isShorterThan(x, y).
    const driver_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_null, .dst = 2 }, // 1: x = null
        .{ .op = .const_i32, .dst = 4, .imm32 = 0 }, // 2: i = 0
        .{ .op = .const_i32, .dst = 5, .imm32 = 1 }, // 3: one = 1
        .{ .op = .fuel, .a = 2 }, // 4: loop build x
        .{ .op = .lt_i32, .dst = 6, .a = 4, .b = 0 }, // 5
        .{ .op = .bool_not, .dst = 6, .a = 6 }, // 6
        .{ .op = .cond_br, .a = 6, .imm32 = 12 }, // 7
        .{ .op = .new_obj, .dst = 7, .imm32 = 710 }, // 8
        .{ .op = .field_set, .dst = 2, .a = 7, .b = 0, .imm32 = 0 }, // 9: n.next = x
        .{ .op = .mov, .dst = 2, .a = 7 }, // 10
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 5 }, // 11 (Wait: jump back below)
        .{ .op = .const_null, .dst = 3 }, // 12: y = null
        .{ .op = .const_i32, .dst = 4, .imm32 = 0 }, // 13
        .{ .op = .fuel, .a = 2 }, // 14: loop build y
        .{ .op = .lt_i32, .dst = 6, .a = 4, .b = 1 }, // 15
        .{ .op = .bool_not, .dst = 6, .a = 6 }, // 16
        .{ .op = .cond_br, .a = 6, .imm32 = 22 }, // 17
        .{ .op = .new_obj, .dst = 7, .imm32 = 710 }, // 18
        .{ .op = .field_set, .dst = 3, .a = 7, .b = 0, .imm32 = 0 }, // 19: n.next = y
        .{ .op = .mov, .dst = 3, .a = 7 }, // 20
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 5 }, // 21
        .{ .op = .const_i32, .dst = 8, .imm32 = 0 }, // 22 (replaced with br 14)
        .{ .op = .call_direct, .dst = 9, .a = 2, .b = 2, .imm32 = 1 }, // 23
        .{ .op = .ret, .a = 9 }, // 24
    };
    var dops: [27]bc.RawOpSpec = undefined;
    @memcpy(dops[0..12], driver_ops[0..12]);
    dops[7].imm32 = 13;
    dops[12] = .{ .op = .br, .imm32 = 4 };
    @memcpy(dops[13..23], driver_ops[12..22]);
    dops[18].imm32 = 24;
    dops[23] = .{ .op = .br, .imm32 = 15 };
    dops[24] = .{ .op = .call_direct, .dst = 9, .a = 2, .b = 2, .imm32 = 1 };
    dops[25] = .{ .op = .ret, .a = 9 };
    dops[26] = .{ .op = .ret, .a = 9 };

    var fid_d: [32]u8 = @splat(0); fid_d[0] = 240;
    var fid_s: [32]u8 = @splat(0); fid_s[0] = 241;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xD5), .abi_hash = @as([32]u8, @splat(0xF2)), .static_schema_hash = @as([32]u8, @splat(0xF3)),
        .type_table = &.{.{ .numeric_type_id = 710, .kind = .class, .scalar_fields = 0, .ref_fields = 1 }},
        .functions = &.{
            .{ .function_id = fid_d, .param_count = 2, .reg_count = 10, .ops = dops[0..26] },
            .{ .function_id = fid_s, .param_count = 2, .reg_count = 15, .ops = &shorter_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xF2)));
    defer mod.deinit();

    // Ensure bytecode actually matched `tryEmitInlineCompactPairChase` shape (`OP_FIELD_GET_COMPACT_REF` + 13 ops).
    try std.testing.expectEqual(@as(usize, 13), mod.functions[1].predecoded.inst8_stream.len);
    try std.testing.expectEqual(regtypes.OP_FIELD_GET_COMPACT_REF, mod.functions[1].predecoded.inst8_stream[8].op);

    for ([_][2]i32{ .{ 0, 0 }, .{ 2, 0 }, .{ 0, 2 }, .{ 3, 3 }, .{ 4, 2 }, .{ 2, 5 } }) |pair| {
        const args = [_]TypedVal{ TypedVal.fromI32(pair[0]), TypedVal.fromI32(pair[1]) };
        const r_un = vm_eval.eval_bytecode(rt, &mod, fid_d, &args, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = false, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fid_d, &args, &rt.capabilities, .{ .semantic_fuel = 1000, .use_superinstructions = true, .enable_stencil = true });
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_st.status);
        try std.testing.expectEqual(pair[0] < pair[1], r_st.value.payload != 0);
        try std.testing.expectEqual(r_un.fuel_consumed, r_st.fuel_consumed);
        try std.testing.expectEqual(r_un.instructions_executed, r_st.instructions_executed);
        // Sweep tight physical_instructions boundary around exact completion cost.
        const exact_p = r_st.instructions_executed;
        const p_ok = vm_eval.eval_bytecode(rt, &mod, fid_d, &args, &rt.capabilities, .{ .semantic_fuel = 1000, .physical_instructions = exact_p, .use_superinstructions = true, .enable_stencil = true });
        try std.testing.expectEqual(types.OutcomeStatus.ok, p_ok.status);
        try std.testing.expectEqual(exact_p, p_ok.instructions_executed);
        for (1..@min(@as(u64, 16), exact_p)) |delta| {
            const p_un = vm_eval.eval_bytecode(rt, &mod, fid_d, &args, &rt.capabilities, .{ .semantic_fuel = 1000, .physical_instructions = exact_p - delta, .use_superinstructions = false, .enable_stencil = false });
            const p_tr = vm_eval.eval_bytecode(rt, &mod, fid_d, &args, &rt.capabilities, .{ .semantic_fuel = 1000, .physical_instructions = exact_p - delta, .use_superinstructions = true, .enable_stencil = true });
            try std.testing.expectEqual(types.OutcomeStatus.execution_abort, p_tr.status);
            try std.testing.expectEqual(p_un.status, p_tr.status);
            try std.testing.expectEqualStrings(p_un.code, p_tr.code);
        }
        // Fuel boundary: exact ok, exact - 1 traps with r01-t-fuel.
        const f_ok = vm_eval.eval_bytecode(rt, &mod, fid_d, &args, &rt.capabilities, .{ .semantic_fuel = r_st.fuel_consumed, .use_superinstructions = true, .enable_stencil = true });
        const f_tr = vm_eval.eval_bytecode(rt, &mod, fid_d, &args, &rt.capabilities, .{ .semantic_fuel = r_st.fuel_consumed - 1, .use_superinstructions = true, .enable_stencil = true });
        try std.testing.expectEqual(types.OutcomeStatus.ok, f_ok.status);
        try std.testing.expectEqual(types.OutcomeStatus.trap, f_tr.status);
        try std.testing.expectEqualStrings("r01-t-fuel", f_tr.code);
    }

    if (builtin.target.os.tag == .windows) {
        const non_ras_ops = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .const_i32, .dst = 1, .imm32 = 7 }, .{ .op = .ret, .a = 1 } };
        var fid_nr: [32]u8 = @splat(0); fid_nr[0] = 242;
        const b_nr = try bc.encodeModule(alloc, .{
            .module_id = @splat(0xD6), .abi_hash = @as([32]u8, @splat(0xF2)), .static_schema_hash = @as([32]u8, @splat(0xF3)),
            .functions = &.{.{ .function_id = fid_nr, .param_count = 0, .reg_count = 150, .ops = &non_ras_ops }},
        });
        defer alloc.free(b_nr);
        var m_nr = try bc.verifyAndPredecode(alloc, b_nr, @as([32]u8, @splat(0xF2)));
        defer m_nr.deinit();
        var cache = sx.StencilCache{};
        defer cache.deinit(alloc);
        _ = cache.ensureModulePcFn(alloc, &m_nr, 1, 0, 0, true);
        try std.testing.expectEqual(@as(usize, 1), cache.slabs.items.len);
        const slab = cache.slabs.items[0];
        const tbl: [*]const sx.WinRuntimeFunction = @ptrCast(@alignCast(slab.seh_table.?));
        var prev_end: u32 = 0;
        var found_kind4 = false;
        for (0..slab.seh_count) |ri| {
            const rf = tbl[ri];
            try std.testing.expect(rf.begin_address >= prev_end);
            try std.testing.expect(rf.end_address > rf.begin_address);
            prev_end = rf.end_address;
            const ui = slab.ptr + rf.unwind_info_address;
            if (ui[2] == 1 and ui[5] == 0x02) {
                found_kind4 = true;
                try std.testing.expect(ri + 1 < slab.seh_count);
                const next_rf = tbl[ri + 1];
                try std.testing.expectEqual(rf.end_address, next_rf.begin_address);
                const next_ui = slab.ptr + next_rf.unwind_info_address;
                try std.testing.expectEqual(@as(u8, 0), next_ui[2]); // leaf kind=0
                try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xE0 }, slab.ptr[next_rf.begin_address..next_rf.end_address]); // jmp %rax
            }
        }
        try std.testing.expect(found_kind4);
    }
}
