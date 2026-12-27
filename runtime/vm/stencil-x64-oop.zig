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

const Op = types.Op; const ValTag = types.ValTag; const ArithKind = super_mod.ArithKind;
const Inst8 = predecode.Inst8; const NO_REG8 = predecode.NO_REG8; const BlockMeta = predecode.BlockMeta;
const StencilCodeBuf = sx.StencilCodeBuf; const BlockCache = sx.BlockCache; const IslandSlot = sx.IslandSlot;
const HotHookCheckInfo = sx.HotHookCheckInfo;
const R_RAX = sx.R_RAX; const R_RCX_TMP = sx.R_RCX_TMP; const R_RDX = sx.R_RDX; const R_RBX = sx.R_RBX;
const R_RSI = sx.R_RSI; const R_FS = sx.R_FS; const R_R8 = sx.R_R8; const R_R9 = sx.R_R9;
const R_R10 = sx.R_R10; const R_R11 = sx.R_R11; const R_VALS = sx.R_VALS; const R_TAGS = sx.R_TAGS;
const R_FUEL = sx.R_FUEL; const R_CL_SCRATCH = sx.R_CL_SCRATCH; const R_IP = sx.R_IP;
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

comptime {
    if (std.mem.alignForward(usize, @sizeOf(gc_mod.GcObject), 8) != 112) {
        @compileError("Expected GcObject inline class_instance scalars at offset 112");
    }
}

fn emitRasStoreMissAndExit(
    cb: *StencilCodeBuf,
    mod: *const bc.VerifiedModule,
    target_idx_opt: ?u32,
    arg_base: u16,
    argc: u16,
    dst: u16,
    fn_idx: u32,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) void {
    cb.movImm64(R_R10, @intFromPtr(mod)); cb.storeR64(R_FS, sx.OFF_FS_CALLEE_MOD, R_R10);
    if (target_idx_opt) |tidx| {
        cb.storeImm32_32(R_FS, sx.OFF_FS_CALLEE_IDX, tidx);
    } else {
        cb.storeR32(R_FS, sx.OFF_FS_CALLEE_IDX, R_RAX);
    }
    cb.storeImm32_32(R_FS, sx.OFF_FS_HOT_SLOT, 0xFFFF_FFFF); cb.storeImm16(R_FS, sx.OFF_FS_ARG_BASE, arg_base); cb.storeImm16(R_FS, sx.OFF_FS_ARGC, argc); cb.storeImm16(R_FS, sx.OFF_FS_DST, dst); cb.storeImm8(R_FS, sx.OFF_FS_OVERLAP, 0);
    cb.storeImm8(R_FS, sx.OFF_FS_PREPEND_ENV, 0); cb.storeImm32_64(R_FS, sx.OFF_FS_ENV_OBJ, 0); cb.emitRasExitCall(fn_idx, @intCast(pc), bs, bc_cost, .call_push, false, 0);
}

fn callerAcceptsRef(func: *const bc.VerifiedFunction, dst: u16) bool {
    if (dst == 0xFFFF or dst == NO_REG8) return true;
    if (func.predecoded.is_pure_scalar_frame) return false;
    return func.predecoded.call_ready_ref_mask.isSet(dst);
}

fn emitRasArgCopy(cb: *StencilCodeBuf, arg_base: u16, argc: u16) void {
    if (argc == 0) return;
    if (argc <= 8) {
        var k: u16 = 0;
        while (k < argc) : (k += 1) {
            const sr: i32 = @as(i32, arg_base + k); cb.loadR64(R_RAX, R_VALS, sr * 8); cb.storeR64(R_R10, @as(i32, k) * 8, R_RAX); cb.loadU8z(R_RAX, R_TAGS, sr); cb.storeU8(R_R11, @intCast(k), R_RAX);
        }
    } else {
        cb.xorR32R32(R_RCX_TMP, R_RCX_TMP); const lp = @as(u32, @intCast(cb.pos)); cb.movR32R32(R_RDX, R_RCX_TMP); cb.aluR32Imm(0, R_RDX, @intCast(arg_base)); cb.loadIdxR64Scale(R_RAX, R_VALS, R_RDX, 3);
        cb.storeIdxR64(R_R10, R_RCX_TMP, R_RAX); cb.loadIdxU8Scale(R_RAX, R_TAGS, R_RDX, 0); cb.storeIdxU8(R_R11, R_RCX_TMP, R_RAX); cb.aluR32Imm(0, R_RCX_TMP, 1); cb.aluR32Imm(7, R_RCX_TMP, @intCast(argc)); const back = cb.jccRel32(CC_B);
        const rel: i64 = @as(i64, lp) - (@as(i64, back) + 4);
        std.mem.writeInt(i32, cb.buf[back..][0..4], @intCast(rel), .little);
    }
}

inline fn rmf(fn_idx: u32, pc: usize, bs: u16, bc_cost: u16, tidx: u32, arg_base: u16, argc: u16, dst: u16) sx.RasMissFixup {
    return .{ .patch_off = 0, .fn_idx = fn_idx, .bc_pc = @intCast(pc), .blk_start = bs, .blk_cost = bc_cost, .target_idx = tidx, .arg_base = arg_base, .argc = argc, .dst = dst };
}
inline fn rmfDeopt(fn_idx: u32, next_pc: usize, cost: u16) sx.RasMissFixup {
    return .{ .patch_off = 0, .fn_idx = fn_idx, .bc_pc = @intCast(next_pc), .blk_start = @intCast(next_pc), .blk_cost = cost, .target_idx = 0, .arg_base = 0, .argc = 0, .dst = 0, .is_post_deopt = true, .deopt_tgt_pc = @intCast(next_pc) };
}

fn emitRasDirectCall(
    cb: *StencilCodeBuf, alloc: std.mem.Allocator, mod: *const bc.VerifiedModule, fn_idx: u32,
    func: *const bc.VerifiedFunction, target_idx: u32, arg_base: u16, argc: u16, dst: u16,
    pc: usize, bs: u16, bc_cost: u16,
) !void {
    const callee = &mod.functions[target_idx];
    const blocks = func.predecoded.fused_blocks;
    const caller_aligned: i32 = @intCast((@as(usize, func.reg_count) + 1) & ~@as(usize, 1)); const callee_aligned: i32 = @intCast((@as(usize, callee.reg_count) + 1) & ~@as(usize, 1));
    const miss_fix = rmf(fn_idx, pc, bs, bc_cost, target_idx, arg_base, argc, dst);
    if (!cb.ras_eligible[target_idx] or argc != callee.param_count or (cb.fn_returns_ref[target_idx] and !callerAcceptsRef(func, dst))) {
        emitRasStoreMissAndExit(cb, mod, target_idx, arg_base, argc, dst, fn_idx, pc, bs, bc_cost);
        return;
    }
    cb.loadR32(R_RAX, R_FS, sx.OFF_FS_RAS_DEPTH); cb.cmpR32Mem(R_RAX, R_FS, sx.OFF_FS_RAS_MAX_DEPTH); try cb.emitRasMissJcc(alloc, CC_AE, miss_fix); cb.leaR64(R_R10, R_VALS, caller_aligned * 8);
    if (cb.ras_step_shift == 0) {
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_VM); cb.loadR64(R_RCX_TMP, R_RAX, sx.OFF_VM_REG_SCALARS_LEN); cb.shlR64Imm8(R_RCX_TMP, 3); cb.addR64Mem(R_RCX_TMP, R_RAX, sx.OFF_VM_REG_SCALARS_PTR);
        cb.leaR64(R_RDX, R_R10, callee_aligned * 8); cb.cmpR64R64(R_RDX, R_RCX_TMP); try cb.emitRasMissJcc(alloc, CC_A, miss_fix);
    }
    const callee_entry_cost: i32 = @intCast(callee.predecoded.fused_blocks[0].phys_cost); cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.leaR64(R_RDX, R_RAX, @as(i32, @intCast(bc_cost)) + callee_entry_cost);
    cb.cmpR64Mem(R_RDX, R_FS, sx.OFF_FS_PHYS_LIMIT); try cb.emitRasMissJcc(alloc, CC_A, miss_fix);
    if (!func.predecoded.is_pure_scalar_frame and argc > 0) {
        const c_pure = callee.predecoded.is_pure_scalar_frame;
        var k: u16 = 0;
        while (k < argc) : (k += 1) {
            const caller_reg = arg_base + k;
            const caller_may_ref = caller_reg >= 64 or func.predecoded.call_ready_ref_mask.isSet(caller_reg);
            const callee_accepts = !c_pure and k < 64 and callee.predecoded.call_ready_ref_mask.isSet(k);
            if (caller_may_ref and !callee_accepts) {
                cb.loadR64(R_RAX, R_VALS, @as(i32, caller_reg) * 8); cb.testR64R64(R_RAX, R_RAX); const arg_ok1 = cb.jccRel32(CC_E); cb.loadU8z(R_RAX, R_TAGS, @intCast(caller_reg)); cb.aluR32Imm(7, R_RAX, 15);
                const arg_ok2 = cb.jccRel32(CC_A); cb.movImm32z(R_RCX_TMP, 0xC3E0); cb.btR32R32(R_RCX_TMP, R_RAX); try cb.emitRasMissJcc(alloc, CC_B, miss_fix); cb.patchRel32Here(arg_ok1); cb.patchRel32Here(arg_ok2);
            }
        }
    }
    if (bc_cost != 0) {
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(bc_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
    }
    cb.leaR64(R_R11, R_TAGS, caller_aligned);
    emitRasArgCopy(cb, arg_base, argc);
    cb.movImm64(R_R8, @as(u64, fn_idx) | (@as(u64, @intCast(pc)) << 32)); cb.movImm32z(R_R9, dst); cb.addMem32Imm8Fs(sx.OFF_FS_RAS_DEPTH, 1); try cb.emitRasCallFixup(alloc, target_idx); cb.subMem32Imm8Fs(sx.OFF_FS_RAS_DEPTH, 1);
    if (dst != 0xFFFF and dst != NO_REG8) {
        cb.storeR64(R_VALS, @as(i32, dst) * 8, R_RAX); cb.storeU8(R_TAGS, @intCast(dst), R_RDX);
    }
    const next_pc = pc + 1;
    if (next_pc < blocks.len) {
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(blocks[next_pc].phys_cost)); cb.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
        try cb.emitRasMissJcc(alloc, CC_A, rmfDeopt(fn_idx, next_pc, blocks[next_pc].phys_cost));
    }
}

fn emitRasDynamicCall(
    cb: *StencilCodeBuf, alloc: std.mem.Allocator, mod: *const bc.VerifiedModule, fn_idx: u32,
    func: *const bc.VerifiedFunction, arg_base: u16, argc: u16, dst: u16,
    pc: usize, bs: u16, bc_cost: u16,
) !void {
    const blocks = func.predecoded.fused_blocks;
    const caller_aligned: i32 = @intCast((@as(usize, func.reg_count) + 1) & ~@as(usize, 1));
    const miss_fix = rmf(fn_idx, pc, bs, bc_cost, 0xFFFF_FFFF, arg_base, argc, dst);
    cb.aluR32Imm(7, R_RAX, @intCast(mod.functions.len)); try cb.emitRasMissJcc(alloc, CC_AE, miss_fix);
    const fet_fix = try cb.emitMovImm64SelfFixup(alloc, R_RSI);
    cb.self_fixups.items[fet_fix].exact_off = cb.fast_entry_table_off; cb.loadIdxR32Scale(R_RBX, R_RSI, R_RAX, 2); cb.aluR32Imm(7, R_RBX, -1); try cb.emitRasMissJcc(alloc, CC_E, miss_fix);
    cb.movR64R64(R_RDX, R_RAX); cb.imulR64Imm(R_RDX, R_RDX, @sizeOf(bc.VerifiedFunction)); cb.movImm64(R_RSI, @intFromPtr(mod.functions.ptr)); cb.addR64R64(R_RSI, R_RDX);
    cb.loadU16z(R_RCX_TMP, R_RSI, sx.OFF_FN_PARAM_COUNT); cb.aluR32Imm(7, R_RCX_TMP, @intCast(argc)); try cb.emitRasMissJcc(alloc, CC_NE, miss_fix);
    if (!callerAcceptsRef(func, dst)) { cb.cmpMem8Imm8(R_RSI, sx.OFF_FN_PURE_FRAME, 0); try cb.emitRasMissJcc(alloc, CC_E, miss_fix); }
    if (!func.predecoded.is_pure_scalar_frame and argc > 0) {
        var k: u16 = 0;
        while (k < argc) : (k += 1) {
            const creg = arg_base + k;
            if (creg >= 64 or func.predecoded.call_ready_ref_mask.isSet(creg)) {
                cb.loadR64(R_RDX, R_VALS, @as(i32, creg) * 8); cb.testR64R64(R_RDX, R_RDX); const ok_z = cb.jccRel32(CC_E);
                cb.loadU8z(R_RDX, R_TAGS, @intCast(creg)); cb.aluR32Imm(7, R_RDX, 15); const ok_hi = cb.jccRel32(CC_A);
                cb.movImm32z(R_RCX_TMP, 0xC3E0); cb.btR32R32(R_RCX_TMP, R_RDX); const ok_nr = cb.jccRel32(CC_AE);
                cb.cmpMem8Imm8(R_RSI, sx.OFF_FN_PURE_FRAME, 0); try cb.emitRasMissJcc(alloc, CC_NE, miss_fix);
                cb.testMem64Imm32(R_RSI, sx.OFF_FN_CALL_READY_MASK + @as(i32, (k / 32) * 4), @as(u32, 1) << @intCast(k & 31));
                try cb.emitRasMissJcc(alloc, CC_E, miss_fix);
                cb.patchRel32Here(ok_z); cb.patchRel32Here(ok_hi); cb.patchRel32Here(ok_nr);
            }
        }
    }
    cb.loadR32(R_RCX_TMP, R_FS, sx.OFF_FS_RAS_DEPTH); cb.cmpR32Mem(R_RCX_TMP, R_FS, sx.OFF_FS_RAS_MAX_DEPTH); try cb.emitRasMissJcc(alloc, CC_AE, miss_fix); cb.leaR64(R_R10, R_VALS, caller_aligned * 8);
    if (cb.ras_step_shift == 0) {
        cb.loadU16z(R_RDX, R_RSI, sx.OFF_FN_REG_COUNT); cb.aluR32Imm(0, R_RDX, 1); cb.andR32Imm32(R_RDX, 0xFFFF_FFFE); cb.shlR64Imm8(R_RDX, 3); cb.addR64R64(R_RDX, R_R10);
        cb.loadR64(R_R9, R_FS, sx.OFF_FS_VM); cb.loadR64(R_RCX_TMP, R_R9, sx.OFF_VM_REG_SCALARS_LEN); cb.shlR64Imm8(R_RCX_TMP, 3); cb.addR64Mem(R_RCX_TMP, R_R9, sx.OFF_VM_REG_SCALARS_PTR); cb.cmpR64R64(R_RDX, R_RCX_TMP);
        try cb.emitRasMissJcc(alloc, CC_A, miss_fix);
    }
    cb.loadR64(R_RDX, R_RSI, sx.OFF_FN_BLK_PTR); cb.loadU16z(R_RDX, R_RDX, @offsetOf(BlockMeta, "phys_cost"));
    cb.aluR64Imm(0, R_RDX, @intCast(bc_cost)); cb.addR64Mem(R_RDX, R_FS, sx.OFF_FS_PHYS_OPS); cb.cmpR64Mem(R_RDX, R_FS, sx.OFF_FS_PHYS_LIMIT); try cb.emitRasMissJcc(alloc, CC_A, miss_fix);
    const sb_fix = try cb.emitMovImm64SelfFixup(alloc, R_RSI);
    cb.self_fixups.items[sb_fix].exact_off = 0; cb.movR32R32(R_RBX, R_RBX); cb.addR64R64(R_RBX, R_RSI); cb.leaR64(R_R11, R_TAGS, caller_aligned);
    emitRasArgCopy(cb, arg_base, argc);
    cb.movImm64(R_R8, @as(u64, fn_idx) | (@as(u64, @intCast(pc)) << 32)); cb.movImm32z(R_R9, dst); cb.addMem32Imm8Fs(sx.OFF_FS_RAS_DEPTH, 1);
    if (bc_cost != 0) {
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(bc_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
    }
    cb.b(0xFF); cb.b(0xD3); // call *%rbx
    cb.subMem32Imm8Fs(sx.OFF_FS_RAS_DEPTH, 1);
    if (dst != 0xFFFF and dst != NO_REG8) {
        cb.storeR64(R_VALS, @as(i32, dst) * 8, R_RAX); cb.storeU8(R_TAGS, @intCast(dst), R_RDX);
    }
    const next_pc = pc + 1;
    if (next_pc < blocks.len) {
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(blocks[next_pc].phys_cost)); cb.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
        try cb.emitRasMissJcc(alloc, CC_A, rmfDeopt(fn_idx, next_pc, blocks[next_pc].phys_cost));
    }
}

// Emit inline GcObject (.class_instance) field_get when %r10 is known non-null non-compact!
fn emitGcObjFieldGet(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    func: *const bc.VerifiedFunction,
    dst_reg: u8,
    fidx: usize,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !void {
    const ddst: i32 = @as(i32, dst_reg) * 8;
    const can_ref = !func.predecoded.is_pure_scalar_frame and func.predecoded.may_hold_ref.isSet(dst_reg);
    const need_sl: i32 = @intCast(2 * fidx + 3); const tag_disp: i32 = @intCast(120 + fidx * 16); const val_disp: i32 = @intCast(128 + fidx * 16); const edge_disp: i32 = @intCast(fidx * 8);
    cb.cmpMem32Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .field_get_miss); cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.class_instance));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_get_miss); cb.testMem8Imm8(R_R10, sx.OFF_OBJ_DETACHED, gc_mod.DETACHED_SCALARS); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_get_miss);
    cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_SCALARS_LEN, need_sl); try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .field_get_miss); cb.loadU8z(R_RAX, R_R10, tag_disp); cb.aluR32Imm(7, R_RAX, 23); const bad_tag = cb.jccRel32(CC_A);
    cb.aluR32Imm(7, R_RAX, 15); const not_ref1 = cb.jccRel32(CC_A); cb.movImm32z(R_R11, 0xC3E0); cb.btR32R32(R_R11, R_RAX); const not_ref2 = cb.jccRel32(CC_AE);
    if (!can_ref) {
        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .field_get_miss);
    } else {
        cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); const no_edge = cb.jccRel32(CC_B); cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.loadR64(R_R11, R_R11, edge_disp); cb.testR64R64(R_R11, R_R11);
        const null_edge = cb.jccRel32(CC_E); cb.storeR64(R_VALS, ddst, R_R11); cb.storeU8(R_TAGS, @intCast(dst_reg), R_RAX); const done_ref = cb.jmpRel32(); cb.patchRel32Here(no_edge); cb.patchRel32Here(null_edge);
        cb.storeImm32_64(R_VALS, ddst, 0); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.@"null"));
        const done_null = cb.jmpRel32(); cb.patchRel32Here(not_ref1); cb.patchRel32Here(not_ref2); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f)); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .field_get_miss);
        cb.loadR64(R_R11, R_R10, val_disp); cb.storeR64(R_VALS, ddst, R_R11); cb.storeU8(R_TAGS, @intCast(dst_reg), R_RAX); const done_sc = cb.jmpRel32(); cb.patchRel32Here(bad_tag);
        cb.storeImm32_64(R_VALS, ddst, 0); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.@"undefined"));
        cb.patchRel32Here(done_ref); cb.patchRel32Here(done_null); cb.patchRel32Here(done_sc);
        return;
    }
    cb.patchRel32Here(not_ref1); cb.patchRel32Here(not_ref2); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f)); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .field_get_miss);
    cb.loadR64(R_R11, R_R10, val_disp); cb.storeR64(R_VALS, ddst, R_R11); cb.storeU8(R_TAGS, @intCast(dst_reg), R_RAX); const done_sc2 = cb.jmpRel32(); cb.patchRel32Here(bad_tag);
    cb.storeImm32_64(R_VALS, ddst, 0); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.@"undefined"));
    cb.patchRel32Here(done_sc2);
}

// Emit inline GcObject (.class_instance) field_set fast path (young/null/scalar inline; old->young ref via thunk!).
fn emitGcObjFieldSet(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    dst_reg: u8,
    fidx: usize,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !void {
    const ddst: i32 = @as(i32, dst_reg) * 8; const need_sl: i32 = @intCast(2 * fidx + 3); const tag_disp: i32 = @intCast(120 + fidx * 16); const val_disp: i32 = @intCast(128 + fidx * 16); const edge_disp: i32 = @intCast(fidx * 8);
    cb.cmpMem32Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .field_set_miss); cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.class_instance));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss); cb.testMem8Imm8(R_R10, sx.OFF_OBJ_DETACHED, gc_mod.DETACHED_SCALARS); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
    cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_SCALARS_LEN, need_sl); try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .field_set_miss);
    cb.loadU8z(R_RAX, R_TAGS, @intCast(dst_reg)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
    const not_null = cb.jccRel32(CC_NE); cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1));
    const null_no_edge = cb.jccRel32(CC_B); cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.storeImm32_64(R_R11, edge_disp, 0); cb.patchRel32Here(null_no_edge);
    cb.storeImm32_64(R_R10, tag_disp, @intFromEnum(ValTag.@"null")); cb.storeImm32_64(R_R10, val_disp, 0);
    const done_null = cb.jmpRel32(); cb.patchRel32Here(not_null); cb.aluR32Imm(7, R_RAX, 15); const sc1 = cb.jccRel32(CC_A); cb.movImm32z(R_R11, 0xC3E0); cb.btR32R32(R_R11, R_RAX); const sc2 = cb.jccRel32(CC_AE);
    // Managed ref store: inline young->young non-compact fast path, fall back to shared leaf thunk for old/compact/marking!
    cb.loadR64(R_R11, R_VALS, ddst); cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); const call_th1 = cb.jccRel32(CC_NE); cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young)); const call_th2 = cb.jccRel32(CC_NE);
    cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .field_set_miss); cb.testR64R64(R_R11, R_R11); const ref_is_null = cb.jccRel32(CC_E);
    cb.cmpMem32Imm32(R_R11, sx.OFF_OBJ_ID + 4, 0x8000_0000); const call_th3 = cb.jccRel32(CC_AE); cb.storeR64(R_R10, tag_disp, R_RAX); cb.loadR64(R_RAX, R_R11, sx.OFF_OBJ_ID); cb.storeR64(R_R10, val_disp, R_RAX);
    cb.loadR64(R_RAX, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.storeR64(R_RAX, edge_disp, R_R11); const ref_inl_done = cb.jmpRel32(); cb.patchRel32Here(ref_is_null);
    cb.storeR64(R_R10, tag_disp, R_RAX); cb.storeImm32_64(R_R10, val_disp, 0); cb.loadR64(R_RAX, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.storeImm32_64(R_RAX, edge_disp, 0); const ref_null_done = cb.jmpRel32();
    cb.patchRel32Here(call_th1); cb.patchRel32Here(call_th2); cb.patchRel32Here(call_th3); cb.movR32R32(R_R11, R_RAX); cb.shlR64Imm8(R_R11, 16);
    if (fidx != 0) cb.aluR32Imm(1, R_R11, @intCast(fidx));
    cb.loadR64(R_RAX, R_VALS, ddst); cb.callRel32Off(cb.thunk_gcobj_field_set); cb.testR32R32(R_R11, R_R11); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
    cb.patchRel32Here(ref_inl_done); cb.patchRel32Here(ref_null_done); const done_ref = cb.jmpRel32(); cb.patchRel32Here(sc1); cb.patchRel32Here(sc2); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f));
    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .field_set_miss); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); const sc_no_edge = cb.jccRel32(CC_B);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.cmpMem64Imm32(R_R11, edge_disp, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss); cb.patchRel32Here(sc_no_edge);
    cb.storeR64(R_R10, tag_disp, R_RAX); cb.loadR64(R_R11, R_VALS, ddst); cb.storeR64(R_R10, val_disp, R_R11); cb.patchRel32Here(done_null); cb.patchRel32Here(done_ref);
}

fn emitArrayPopInline(
    cb: *StencilCodeBuf, alloc: std.mem.Allocator, func: *const bc.VerifiedFunction,
    arr_reg: u16, dst_reg: u16, pc: usize, bs: u16, bc_cost: u16,
) !void {
    const da: i32 = @as(i32, arr_reg) * 8; const ddst: i32 = @as(i32, dst_reg) * 8; cb.cmpMem8Imm8(R_TAGS, @intCast(arr_reg), @intFromEnum(ValTag.array)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem32Imm32(R_R10, sx.OFF_OBJ_AUX_U32_2, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.testR32R32(R_R9, R_R9); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge); cb.aluR32Imm(5, R_R9, 1); cb.loadR64(R_RAX, R_R10, sx.OFF_OBJ_AUX_U64);
    const spec = [_]struct { k: i32, w: u8, tag: ValTag }{
        .{ .k = 1, .w = 1, .tag = .u32 }, .{ .k = 3, .w = 1, .tag = .bool },
        .{ .k = 6, .w = 4, .tag = .i32 }, .{ .k = 7, .w = 4, .tag = .u32 },
        .{ .k = 8, .w = 4, .tag = .f32 }, .{ .k = 11, .w = 8, .tag = .f64 },
    };
    cb.aluR64Imm(7, R_RAX, 12); const pop_k12 = cb.jccRel32(CC_E);
    var k_jccs: [spec.len]u32 = undefined;
    inline for (spec, 0..) |s, si| { cb.aluR64Imm(7, R_RAX, s.k); k_jccs[si] = cb.jccRel32(CC_E); }
    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
    var done_jccs: [spec.len]u32 = undefined;
    inline for (spec, 0..) |s, si| {
        cb.patchRel32Here(k_jccs[si]); cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR);
        if (s.w == 1) { cb.loadIdxU8z(R_RAX, R_R11, R_R9); } else if (s.w == 4) { cb.loadIdxR32(R_RAX, R_R11, R_R9); } else { cb.loadIdxR64(R_RAX, R_R11, R_R9); }
        if (s.tag == .bool) { cb.testR32R32(R_RAX, R_RAX); cb.setccR8(0x95, R_RAX); }
        cb.storeR64(R_VALS, ddst, R_RAX); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(s.tag)); cb.xorR32R32(R_RAX, R_RAX);
        if (s.w == 1) { cb.storeIdxU8(R_R11, R_R9, R_RAX); } else if (s.w == 4) { cb.storeIdxR32(R_R11, R_R9, R_RAX); } else { cb.storeIdxR64(R_R11, R_R9, R_RAX); }
        done_jccs[si] = cb.jmpRel32();
    }
    cb.patchRel32Here(pop_k12);
    if (func.predecoded.is_pure_scalar_frame or !func.predecoded.may_hold_ref.isSet(dst_reg)) {
        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
    } else {
        cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.loadIdxR64(R_RAX, R_R11, R_R9); cb.testR64R64(R_RAX, R_RAX); const pop_null = cb.jccRel32(CC_E);
        if (!cb.in_ras) { cb.cmpMem8Imm8(R_FS, sx.OFF_FS_CUR_PURE, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); }
        cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.storeR64(R_VALS, ddst, R_RAX); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.ref));
        cb.xorR32R32(R_RAX, R_RAX); cb.storeIdxR64(R_R11, R_R9, R_RAX); const pop_nonnull_done = cb.jmpRel32(); cb.patchRel32Here(pop_null);
        cb.storeR64(R_VALS, ddst, R_RAX); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.@"null"));
        cb.patchRel32Here(pop_nonnull_done);
    }
    for (done_jccs) |dj| cb.patchRel32Here(dj);
    cb.storeR32(R_R10, sx.OFF_OBJ_AUX_U32, R_R9);
}

fn emitGcObjNurseryBump(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    obj_kind: gc_mod.ObjectKind,
    type_id: u32,
    scalars_cap: usize,
    edges_cap: usize,
    bytes_cap: usize,
    aux_u64: u32,
    dst_reg: u16,
    dst_tag: ValTag,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !void {
    const hdr_size: usize = comptime std.mem.alignForward(usize, @sizeOf(gc_mod.GcObject), 8);
    const scalars_bytes: usize = scalars_cap * 8;
    const edges_bytes: usize = edges_cap * @sizeOf(?*gc_mod.GcObject);
    const layout_total: usize = std.mem.alignForward(usize, hdr_size + scalars_bytes + edges_bytes + bytes_cap, 8);
    if (!cb.in_ras) {
        cb.cmpMem8Imm8(R_FS, sx.OFF_FS_CUR_PURE, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    }
    cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_RAX, R_FS, sx.OFF_FS_NURSERY_CUR); cb.leaR64(R_R9, R_RAX, @intCast(layout_total));
    cb.cmpR64Mem(R_R9, R_FS, sx.OFF_FS_EFF_NURSERY_LIMIT); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge); cb.xorR32R32(R_R10, R_R10); cb.movR64R64(R_R11, R_RAX);
    const z_top = cb.pos;
    cb.storeR64(R_R11, 0, R_R10); cb.aluR64Imm(0, R_R11, 8); cb.cmpR64R64(R_R11, R_R9); cb.b(0x72); const z_rel8: i8 = @intCast(@as(isize, @intCast(z_top)) - @as(isize, @intCast(cb.pos + 1))); cb.b(@bitCast(z_rel8));
    cb.loadR64(R_R10, R_FS, sx.OFF_FS_VM); cb.loadR64(R_R10, R_R10, sx.OFF_VM_RT); cb.loadR64(R_R11, R_R10, sx.OFF_RT_GC_NEXT_ID);
    cb.storeR64(R_RAX, sx.OFF_OBJ_ID, R_R11); cb.aluR64Imm(0, R_R11, 1); cb.storeR64(R_R10, sx.OFF_RT_GC_NEXT_ID, R_R11);
    if (type_id != 0) {
        cb.movImm32z(R_R10, type_id); cb.storeR64(R_RAX, sx.OFF_OBJ_TYPE_ID, R_R10);
    }
    cb.storeImm8(R_RAX, sx.OFF_OBJ_KIND, @intFromEnum(obj_kind)); cb.storeImm8(R_RAX, sx.OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young)); cb.storeImm8(R_RAX, sx.OFF_OBJ_COLOR, @intFromEnum(gc_mod.MarkColor.white));
    cb.storeImm8(R_RAX, sx.OFF_OBJ_ALLOC_MODE, @intFromEnum(gc_mod.AllocMode.nursery));
    if (scalars_cap > 0) {
        cb.leaR64(R_R10, R_RAX, @intCast(hdr_size)); cb.storeR64(R_RAX, sx.OFF_OBJ_SCALARS_PTR, R_R10); cb.storeImm32_64(R_RAX, sx.OFF_OBJ_SCALARS_LEN, @intCast(scalars_cap));
    } else {
        cb.storeImm32_64(R_RAX, sx.OFF_OBJ_SCALARS_PTR, 8);
    }
    if (edges_cap > 0) {
        cb.leaR64(R_R10, R_RAX, @intCast(hdr_size + scalars_bytes)); cb.storeR64(R_RAX, sx.OFF_OBJ_EDGES_PTR, R_R10); cb.storeImm32_64(R_RAX, sx.OFF_OBJ_EDGES_LEN, @intCast(edges_cap));
    } else {
        cb.storeImm32_64(R_RAX, sx.OFF_OBJ_EDGES_PTR, 8);
    }
    if (bytes_cap > 0) {
        cb.leaR64(R_R10, R_RAX, @intCast(hdr_size + scalars_bytes + edges_bytes)); cb.storeR64(R_RAX, sx.OFF_OBJ_BYTES_PTR, R_R10); cb.storeImm32_64(R_RAX, sx.OFF_OBJ_BYTES_LEN, @intCast(bytes_cap));
    } else {
        cb.storeImm32_64(R_RAX, sx.OFF_OBJ_BYTES_PTR, 8);
    }
    if (aux_u64 != 0) cb.storeImm32_64(R_RAX, sx.OFF_OBJ_AUX_U64, @intCast(aux_u64));
    cb.storeImm32_64(R_RAX, sx.OFF_OBJ_APPROX_BYTES, @intCast(layout_total)); cb.storeR64(R_FS, sx.OFF_FS_NURSERY_CUR, R_R9);
    cb.loadR64(R_R9, R_FS, sx.OFF_FS_YOUNG_PTR); cb.loadR64(R_R10, R_FS, sx.OFF_FS_YOUNG_LEN); cb.storeIdxR64(R_R9, R_R10, R_RAX);
    cb.aluR64Imm(0, R_R10, 1); cb.storeR64(R_FS, sx.OFF_FS_YOUNG_LEN, R_R10); cb.loadR32(R_R10, R_FS, sx.OFF_FS_FAST_ALLOC_COUNT); cb.aluR32Imm(0, R_R10, 1); cb.storeR32(R_FS, sx.OFF_FS_FAST_ALLOC_COUNT, R_R10);
    cb.storeR64(R_VALS, @as(i32, dst_reg) * 8, R_RAX); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(dst_tag));
}

fn emitArrayNewInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    func: *const bc.VerifiedFunction,
    elem_count: u16,
    kind_i32: i32,
    dst_reg: u16,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !bool {
    if (elem_count == 0 and kind_i32 >= 0 and kind_i32 <= 12 and !func.predecoded.is_pure_scalar_frame and func.predecoded.may_hold_ref.isSet(dst_reg)) {
        const k: u32 = @intCast(kind_i32);
        const sc: usize = if (k == 0) 8 else 0;
        const ec: usize = if (k == 12) 10 else if (k == 0) 4 else 0;
        const bc_cap: usize = if (k >= 1 and k <= 8) 16 else if (k >= 9 and k <= 11) 32 else 0;
        try emitGcObjNurseryBump(cb, alloc, .array_backing, 0, sc, ec, bc_cap, k, dst_reg, .array, pc, bs, bc_cost);
        return false;
    }
    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
    return true;
}

fn emitNewObjInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    func: *const bc.VerifiedFunction,
    s16: predecode.PredecodedInst,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !bool {
    const fc: usize = @max(@as(usize, s16.a) + @as(usize, s16.b), 1);
    if (fc <= 16 and !func.predecoded.is_pure_scalar_frame and func.predecoded.may_hold_ref.isSet(s16.dst)) {
        const tid: u32 = @bitCast(s16.imm32);
        const obj_kind: gc_mod.ObjectKind = if (s16.extra == regtypes.NEW_OBJ_EXTRA_VALUE_BOX)
            .value_box
        else if (s16.extra == regtypes.NEW_OBJ_EXTRA_CLASS)
            .class_instance
        else if (mod.findTypeEntry(tid)) |te|
            (if (te.kind == .value or te.kind == .struct_lit or te.kind == .tuple) .value_box else .class_instance)
        else
            .class_instance;
        try emitGcObjNurseryBump(cb, alloc, obj_kind, tid, 1 + 2 * fc, fc, 0, 0, s16.dst, .ref, pc, bs, bc_cost);
        return false;
    }
    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
    return true;
}

// Single-pass bounded callee inlining (<= 24 acyclic Inst8 ops, depth <= 2, zero allocs/calls).
fn tryEmitInlineCallee(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    caller_fn_idx: u32,
    caller: *const bc.VerifiedFunction,
    target_idx: u32,
    arg_base: u16,
    argc: u16,
    dst: u16,
    caller_pc: usize,
    caller_bs: u16,
    caller_bc_cost: u16,
) !bool {
    if (!cb.in_ras or cb.inline_depth >= 2) return false;
    if (target_idx >= cb.fn_inline_ok.len or !cb.fn_inline_ok[target_idx]) return false;
    if (target_idx == caller_fn_idx) return false;
    for (cb.inline_active) |act| {
        if (act == target_idx) return false;
    }
    const callee = &mod.functions[target_idx];
    if (argc != callee.param_count or callee.reg_count > 64) return false;
    if (cb.fn_returns_ref[target_idx] and !callerAcceptsRef(caller, dst)) return false;

    const ops = callee.predecoded.inst8_stream;
    const blocks = callee.predecoded.fused_blocks;
    const caller_aligned: i32 = @intCast((@as(usize, caller.reg_count) + 1) & ~@as(usize, 1)); const callee_aligned: i32 = @intCast((@as(usize, callee.reg_count) + 1) & ~@as(usize, 1));
    const worst_fuel: i32 = @intCast(cb.fn_inline_fuel[target_idx]); const worst_phys: i32 = @intCast(cb.fn_inline_cost[target_idx]);
    const snap_pos = cb.pos;

    var bail_jmps: std.ArrayList(u32) = .empty;
    defer bail_jmps.deinit(alloc);

    // Pre-entry checks (zero mutations yet -> clean bail to direct RAS call!)
    cb.loadR32(R_RAX, R_FS, sx.OFF_FS_RAS_DEPTH); cb.cmpR32Mem(R_RAX, R_FS, sx.OFF_FS_RAS_MAX_DEPTH); try bail_jmps.append(alloc, cb.jccRel32(CC_AE));
    if (worst_fuel > 0) {
        cb.cmpMem8Imm8(R_FS, sx.OFF_FS_FUEL_ENABLED, 0); const skip_f = cb.jccRel32(CC_E); cb.movImm32z(R_RAX, @intCast(worst_fuel)); cb.cmpR64R64(R_FUEL, R_RAX); try bail_jmps.append(alloc, cb.jccRel32(CC_B)); cb.patchRel32Here(skip_f);
    }
    cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @as(i32, @intCast(caller_bc_cost)) + worst_phys); cb.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT); try bail_jmps.append(alloc, cb.jccRel32(CC_A));

    // Check callee scratch tail fits in vm.reg_file.scalars (skip when module max_ras_aligned > 0 covers it!)
    if (cb.ras_step_shift == 0) {
        cb.leaR64(R_R10, R_VALS, caller_aligned * 8); cb.loadR64(R_RAX, R_FS, sx.OFF_FS_VM); cb.loadR64(R_RCX_TMP, R_RAX, sx.OFF_VM_REG_SCALARS_LEN); cb.shlR64Imm8(R_RCX_TMP, 3);
        cb.addR64Mem(R_RCX_TMP, R_RAX, sx.OFF_VM_REG_SCALARS_PTR); cb.leaR64(R_RDX, R_R10, callee_aligned * 8); cb.cmpR64R64(R_RDX, R_RCX_TMP); try bail_jmps.append(alloc, cb.jccRel32(CC_A));
    }

    // For mutating callees, verify single-receiver CompactObj8/GcObject preconditions before emitting!
    // Simple exact check: verify arg refs fit callee's mask just like call.
    if (!caller.predecoded.is_pure_scalar_frame and argc > 0) {
        const c_pure = callee.predecoded.is_pure_scalar_frame;
        var k: u16 = 0;
        while (k < argc) : (k += 1) {
            const caller_reg = arg_base + k;
            const caller_may_ref = caller_reg >= 64 or caller.predecoded.call_ready_ref_mask.isSet(caller_reg);
            const callee_accepts = !c_pure and k < 64 and callee.predecoded.call_ready_ref_mask.isSet(k);
            if (caller_may_ref and !callee_accepts) {
                cb.loadR64(R_RAX, R_VALS, @as(i32, caller_reg) * 8); cb.testR64R64(R_RAX, R_RAX); const arg_ok1 = cb.jccRel32(CC_E); cb.loadU8z(R_RAX, R_TAGS, @intCast(caller_reg)); cb.aluR32Imm(7, R_RAX, 15);
                const arg_ok2 = cb.jccRel32(CC_A); cb.movImm32z(R_RCX_TMP, 0xC3E0); cb.btR32R32(R_RCX_TMP, R_RAX); try bail_jmps.append(alloc, cb.jccRel32(CC_B)); cb.patchRel32Here(arg_ok1); cb.patchRel32Here(arg_ok2);
            }
        }
    }

    // Also: for pure-scalar or read-only callees, ALL bail points go straight to `bail_jmps`!
    // For mutating callees, disallow ANY bail point after the first heap write (guaranteed by pre-check!).
    const base_reg: i32 = caller_aligned;
    const base_v: i32 = base_reg * 8;

    // Copy args into caller tail window `[base_reg .. base_reg + argc)`
    var ak: u16 = 0;
    while (ak < argc) : (ak += 1) {
        const sr: i32 = @intCast(arg_base + ak);
        const dr: i32 = base_reg + ak;
        cb.loadR64(R_RAX, R_VALS, sr * 8); cb.storeR64(R_VALS, dr * 8, R_RAX); cb.loadU8z(R_RAX, R_TAGS, sr); cb.storeU8(R_TAGS, dr, R_RAX);
    }
    // Seed entry_tags[argc .. callee.reg_count]
    if (argc < callee.reg_count and callee.predecoded.entry_tags.len >= callee.reg_count) {
        const et: []const u8 = @ptrCast(callee.predecoded.entry_tags);
        var tk: usize = argc;
        while (tk + 8 <= callee.reg_count) : (tk += 8) {
            const q = std.mem.readInt(u64, et[tk..][0..8], .little);
            if (q == 0) {
                cb.storeImm32_64(R_TAGS, base_reg + @as(i32, @intCast(tk)), 0); cb.storeImm32_32(R_TAGS, base_reg + @as(i32, @intCast(tk + 4)), 0);
            } else {
                cb.movImm64(R_RAX, q); cb.storeR64(R_TAGS, base_reg + @as(i32, @intCast(tk)), R_RAX);
            }
        }
        while (tk < callee.reg_count) : (tk += 1) {
            cb.storeImm8(R_TAGS, base_reg + @as(i32, @intCast(tk)), et[tk]);
        }
    }

    // Track per-callee checked CompactObj8 receiver & validated array (arr, idx, kind) pairs!
    var checked_compact_tid: [64]u32 = @splat(0);
    var checked_gcobj_len: [64]u32 = @splat(0);
    var checked_arr_a: [4]u8 = @splat(NO_REG8);
    var checked_arr_i: [4]u8 = @splat(NO_REG8);
    var checked_arr_k: [4]u8 = @splat(0);
    var checked_arr_cnt: u8 = 0;
    var pc_offs: [29]u32 = @splat(0);
    const LocalFix = struct { patch_off: u32, tgt_pc: u32 };
    var local_fixes: std.ArrayList(LocalFix) = .empty;
    defer local_fixes.deinit(alloc);
    var ret_jmps: std.ArrayList(u32) = .empty;
    defer ret_jmps.deinit(alloc);

    // Emit callee body (rollback `cb.pos = snap_pos` on any unsupported op).
    var has_written = false;
    var cur_blk_cost: u16 = blocks[0].phys_cost;
    var emitted_ok = true;
    var is_lbl: [29]bool = @splat(false);
    for (ops, 0..) |ci, cpc| {
        if (sx.inst8BranchTarget(callee, cpc, ci)) |bi| {
            if (bi.tgt) |t| if (t < ops.len) {
                is_lbl[t] = true;
            };
        }
    }
    var prev_term = true;
    // Note: if any branch joins, clear receiver cache at target!
    if (caller_bc_cost != 0) {
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(caller_bc_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
    }

    for (ops, 0..) |ci, cpc| {
        if (is_lbl[cpc]) {
            if (!prev_term) {
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
            }
            cur_blk_cost = blocks[cpc].phys_cost;
            @memset(&checked_compact_tid, 0);
            @memset(&checked_gcobj_len, 0);
        }
        pc_offs[cpc] = @intCast(cb.pos);
        prev_term = false;
        const da: i32 = base_v + @as(i32, ci.a) * 8;
        const db: i32 = base_v + @as(i32, ci.b) * 8;
        const dd: i32 = base_v + @as(i32, ci.dst) * 8;
        const ta: i32 = base_reg + @as(i32, ci.a);
        const tb: i32 = base_reg + @as(i32, ci.b);
        const td: i32 = base_reg + @as(i32, ci.dst);
        // Invalidate cached receiver / checked array pair when dst register is overwritten.
        switch (ci.op) {
            @intFromEnum(Op.nop), @intFromEnum(Op.fuel), @intFromEnum(Op.br), @intFromEnum(Op.cond_br),
            regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_BR_IF_EQ_I32_FAST,
            regtypes.OP_BR_IF_NE_I32_FAST, @intFromEnum(Op.super_br_if_eq_imm), @intFromEnum(Op.ret),
            regtypes.OP_FIELD_SET_COMPACT_SCALAR, regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS,
            regtypes.OP_ARRAY_SET_BOOL_IC_SS, regtypes.OP_ARRAY_SWAP_I32_IC,
            => {},
            @intFromEnum(Op.super_add_i32_imm), regtypes.OP_SUPER_ADD_I32_IMM_SS, @intFromEnum(Op.super_inc_local_i32),
            regtypes.OP_WARM_PURE_SIDECAR,
            => {
                const s16_inv = callee.predecoded.fused_stream[cpc];
                if (s16_inv.dst < 64) {
                    checked_compact_tid[s16_inv.dst] = 0;
                    for (0..checked_arr_cnt) |aki| {
                        if (checked_arr_a[aki] == s16_inv.dst or checked_arr_i[aki] == s16_inv.dst) checked_arr_a[aki] = NO_REG8;
                    }
                }
            },
            else => {
                if (ci.dst < 64) {
                    checked_compact_tid[ci.dst] = 0;
                    for (0..checked_arr_cnt) |aki| {
                        if (checked_arr_a[aki] == ci.dst or checked_arr_i[aki] == ci.dst) checked_arr_a[aki] = NO_REG8;
                    }
                }
            },
        }
        switch (ci.op) {
            @intFromEnum(Op.nop) => {},
            @intFromEnum(Op.fuel) => {
                cb.cmpMem8Imm8(R_FS, sx.OFF_FS_FUEL_ENABLED, 0); const sf = cb.jccRel32(CC_E); cb.aluR64Imm(5, R_FUEL, 1); cb.patchRel32Here(sf);
            },
            regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS => {
                cb.movImm32z(R_RAX, @bitCast(ci.imm32)); cb.storeR64(R_VALS, dd, R_RAX);
            },
            regtypes.OP_CONST_BOOL_SS => cb.storeImm32_64(R_VALS, dd, if (ci.imm32 != 0) 1 else 0),
            regtypes.OP_CONST_F64_SS => {
                cb.movImm64(R_RAX, mod.const_pool_f64[@intCast(ci.imm32)]); cb.storeR64(R_VALS, dd, R_RAX);
            },
            @intFromEnum(Op.const_i32) => {
                cb.movImm32z(R_RAX, @bitCast(ci.imm32)); cb.storeR64(R_VALS, dd, R_RAX); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.i32));
            },
            @intFromEnum(Op.const_u32) => {
                cb.movImm32z(R_RAX, @bitCast(ci.imm32)); cb.storeR64(R_VALS, dd, R_RAX); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.u32));
            },
            @intFromEnum(Op.const_bool) => {
                cb.storeImm32_64(R_VALS, dd, if (ci.imm32 != 0) 1 else 0); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.bool));
            },
            @intFromEnum(Op.const_undef) => {
                cb.storeImm32_64(R_VALS, dd, 0); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.@"undefined"));
            },
            @intFromEnum(Op.const_null) => {
                cb.storeImm32_64(R_VALS, dd, 0); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.@"null"));
            },
            regtypes.OP_MOV_SS => {
                if (ci.dst != ci.a) {
                    cb.loadR64(R_RAX, R_VALS, da); cb.storeR64(R_VALS, dd, R_RAX);
                }
            },
            @intFromEnum(Op.mov) => {
                if (ci.dst != ci.a) {
                    cb.loadR64(R_RAX, R_VALS, da); cb.storeR64(R_VALS, dd, R_RAX); cb.loadU8z(R_RAX, R_TAGS, ta); cb.storeU8(R_TAGS, td, R_RAX);
                }
            },
            regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS => {
                cb.loadR32(R_RAX, R_VALS, da);
                if (ci.op == regtypes.OP_ADD_I32_SS) cb.aluR32Mem(0x03, R_RAX, R_VALS, db) else if (ci.op == regtypes.OP_SUB_I32_SS) cb.aluR32Mem(0x2B, R_RAX, R_VALS, db) else cb.imulR32Mem(R_RAX, R_VALS, db);
                cb.storeR64(R_VALS, dd, R_RAX);
            },
            @intFromEnum(Op.add_i32), @intFromEnum(Op.sub_i32), @intFromEnum(Op.mul_i32) => {
                cb.loadR32(R_RAX, R_VALS, da);
                if (ci.op == @intFromEnum(Op.add_i32)) cb.aluR32Mem(0x03, R_RAX, R_VALS, db) else if (ci.op == @intFromEnum(Op.sub_i32)) cb.aluR32Mem(0x2B, R_RAX, R_VALS, db) else cb.imulR32Mem(R_RAX, R_VALS, db);
                cb.storeR64(R_VALS, dd, R_RAX); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.i32));
            },
            regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS, regtypes.OP_MUL_I32_IMM_SS => {
                cb.loadR32(R_RAX, R_VALS, da);
                if (ci.op == regtypes.OP_ADD_I32_IMM_SS) cb.aluR32Imm(0, R_RAX, ci.imm32) else if (ci.op == regtypes.OP_SUB_I32_IMM_SS) cb.aluR32Imm(5, R_RAX, ci.imm32) else cb.imulR32Imm(R_RAX, ci.imm32);
                cb.storeR64(R_VALS, dd, R_RAX);
            },
            regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
                cb.xorR32R32(R_RAX, R_RAX); cb.loadR32(R_R9, R_VALS, da); cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
                const scc: u8 = switch (ci.op) {
                    regtypes.OP_LT_I32_SS => 0x9C,
                    regtypes.OP_LE_I32_SS => 0x9E,
                    regtypes.OP_GT_I32_SS => 0x9F,
                    else => 0x9D,
                };
                cb.setccR8(scc, R_RAX); cb.storeR64(R_VALS, dd, R_RAX);
            },
            @intFromEnum(Op.lt_i32), @intFromEnum(Op.le_i32), @intFromEnum(Op.gt_i32), @intFromEnum(Op.ge_i32) => {
                cb.xorR32R32(R_RAX, R_RAX); cb.loadR32(R_R9, R_VALS, da); cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
                const scc: u8 = switch (ci.op) {
                    @intFromEnum(Op.lt_i32) => 0x9C,
                    @intFromEnum(Op.le_i32) => 0x9E,
                    @intFromEnum(Op.gt_i32) => 0x9F,
                    else => 0x9D,
                };
                cb.setccR8(scc, R_RAX); cb.storeR64(R_VALS, dd, R_RAX); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.bool));
            },
            regtypes.OP_BOOL_NOT_SS => {
                cb.loadR64(R_R9, R_VALS, da); cb.xorR32R32(R_RAX, R_RAX); cb.testR64R64(R_R9, R_R9); cb.setccR8(0x94, R_RAX); cb.storeR64(R_VALS, dd, R_RAX);
            },
            @intFromEnum(Op.bool_not) => {
                cb.loadR64(R_R9, R_VALS, da); cb.xorR32R32(R_RAX, R_RAX); cb.testR64R64(R_R9, R_R9); cb.setccR8(0x94, R_RAX); cb.storeR64(R_VALS, dd, R_RAX); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.bool));
            },
            @intFromEnum(Op.strict_eq) => {
                if (has_written) {
                    emitted_ok = false;
                    break;
                }
                cb.loadU8z(R_R10, R_TAGS, ta); cb.loadU8z(R_R11, R_TAGS, tb); cb.cmpR32R32(R_R10, R_R11); const neq_tag = cb.jccRel32(CC_NE);
                cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.@"null"));
                const eq_nu = cb.jccRel32(CC_BE); cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.f32)); const is_fp = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.f64)); const is_fp2 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.string)); try bail_jmps.append(alloc, cb.jccRel32(CC_E)); cb.loadR64(R_RAX, R_VALS, da); cb.cmpR64Mem(R_RAX, R_VALS, db); const set_eq = cb.jmpRel32();
                cb.patchRel32Here(is_fp); cb.patchRel32Here(is_fp2); try bail_jmps.append(alloc, cb.jmpRel32()); cb.patchRel32Here(set_eq); cb.xorR32R32(R_RAX, R_RAX); cb.setccR8(0x94, R_RAX); const eq_d1 = cb.jmpRel32();
                cb.patchRel32Here(neq_tag); cb.xorR32R32(R_RAX, R_RAX); const eq_d2 = cb.jmpRel32(); cb.patchRel32Here(eq_nu); cb.movImm32z(R_RAX, 1); cb.patchRel32Here(eq_d1); cb.patchRel32Here(eq_d2);
                if (ci.imm32 != 0) cb.aluR32Imm(6, R_RAX, 1);
                cb.storeR64(R_VALS, dd, R_RAX); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.bool));
            },
            @intFromEnum(Op.super_add_i32_imm), regtypes.OP_SUPER_ADD_I32_IMM_SS => {
                const s16 = callee.predecoded.fused_stream[cpc];
                cb.loadR32(R_RAX, R_VALS, base_v + @as(i32, s16.a) * 8); cb.aluR32Imm(0, R_RAX, s16.imm32); cb.storeR64(R_VALS, base_v + @as(i32, s16.dst) * 8, R_RAX);
                if (ci.op == @intFromEnum(Op.super_add_i32_imm)) cb.storeImm8(R_TAGS, base_reg + @as(i32, s16.dst), @intFromEnum(ValTag.i32));
            },
            @intFromEnum(Op.super_inc_local_i32) => {
                const s16 = callee.predecoded.fused_stream[cpc];
                cb.loadR32(R_RAX, R_VALS, base_v + @as(i32, s16.dst) * 8); cb.aluR32Imm(0, R_RAX, s16.imm32); cb.storeR64(R_VALS, base_v + @as(i32, s16.dst) * 8, R_RAX);
                cb.storeImm8(R_TAGS, base_reg + @as(i32, s16.dst), @intFromEnum(ValTag.i32));
            },
            regtypes.OP_WARM_PURE_SIDECAR => {
                const s16 = callee.predecoded.fused_stream[cpc];
                const sa: i32 = base_v + @as(i32, s16.a) * 8;
                const sb: i32 = base_v + @as(i32, s16.b) * 8;
                const sd: i32 = base_v + @as(i32, s16.dst) * 8;
                if (has_written) {
                    emitted_ok = false;
                    break;
                }
                switch (s16.op) {
                    @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor) => {
                        cb.loadU8z(R_RAX, R_TAGS, base_reg + @as(i32, s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const ai_ok = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.patchRel32Here(ai_ok); cb.loadU8z(R_R9, R_TAGS, base_reg + @as(i32, s16.b)); cb.cmpR32R32(R_RAX, R_R9); try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
                        cb.storeU8(R_TAGS, base_reg + @as(i32, s16.dst), R_RAX); cb.loadR32(R_RAX, R_VALS, sa);
                        const opb: u8 = if (s16.op == @intFromEnum(Op.bit_and)) 0x23 else if (s16.op == @intFromEnum(Op.bit_or)) 0x0B else 0x33;
                        cb.aluR32Mem(opb, R_RAX, R_VALS, sb); cb.storeR64(R_VALS, sd, R_RAX);
                    },
                    @intFromEnum(Op.bit_not) => {
                        cb.loadU8z(R_RAX, R_TAGS, base_reg + @as(i32, s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const ai_ok = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.patchRel32Here(ai_ok); cb.storeU8(R_TAGS, base_reg + @as(i32, s16.dst), R_RAX); cb.loadR32(R_RAX, R_VALS, sa); cb.b(0xF7); cb.b(0xD0);
                        cb.storeR64(R_VALS, sd, R_RAX);
                    },
                    else => {
                        emitted_ok = false;
                        break;
                    },
                }
            },
            regtypes.OP_FIELD_GET_COMPACT_SCALAR, regtypes.OP_FIELD_GET_COMPACT_REF => {
                const imm_u: u32 = @bitCast(ci.imm32);
                const tid_sh: u32 = imm_u & 0xFF00_FFFF;
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                const is_ref = (ci.op == regtypes.OP_FIELD_GET_COMPACT_REF);
                if (checked_compact_tid[ci.a] == (tid_sh | 0x0080_0000)) {
                    cb.loadR64(R_R10, R_VALS, da);
                } else {
                    if (has_written) {
                        emitted_ok = false;
                        break;
                    }
                    cb.loadU8z(R_RAX, R_TAGS, ta); cb.aluR32Imm(7, R_RAX, 15); try bail_jmps.append(alloc, cb.jccRel32(CC_A)); cb.movImm32z(R_R9, 0xC3E0); cb.btR32R32(R_R9, R_RAX); try bail_jmps.append(alloc, cb.jccRel32(CC_AE));
                    cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try bail_jmps.append(alloc, cb.jccRel32(CC_E)); cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000); try bail_jmps.append(alloc, cb.jccRel32(CC_B));
                    cb.loadR32(R_RAX, R_R10, 0); cb.andR32Imm32(R_RAX, 0xFF00_FFFF); cb.aluR32Imm(7, R_RAX, @bitCast(tid_sh)); try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
                    checked_compact_tid[ci.a] = tid_sh | 0x0080_0000;
                }
                cb.loadR64(R_RAX, R_R10, @as(i32, ci.b) * 8); cb.storeR64(R_VALS, dd, R_RAX);
                if (is_ref) {
                    cb.movImm32z(R_R9, tag_byte); cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null")); cb.testR64R64(R_RAX, R_RAX);
                    cb.cmovccR32R32(0x44, R_R9, R_R11); cb.storeU8(R_TAGS, td, R_R9);
                } else {
                    cb.storeImm8(R_TAGS, td, tag_byte);
                }
                checked_compact_tid[ci.dst] = 0;
                checked_gcobj_len[ci.dst] = 0;
            },
            regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS, regtypes.OP_ARRAY_GET_PACKED_REF_IC => {
                if (has_written) {
                    emitted_ok = false;
                    break;
                }
                const want_kind: u32 = switch (ci.op) {
                    regtypes.OP_ARRAY_GET_I32_IC_SS => 6,
                    regtypes.OP_ARRAY_GET_F64_IC_SS => 11,
                    regtypes.OP_ARRAY_GET_BOOL_IC_SS => 3,
                    else => 12,
                };
                cb.cmpMem8Imm8(R_TAGS, ta, @intFromEnum(ValTag.array)); try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try bail_jmps.append(alloc, cb.jccRel32(CC_E));
                cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, @intCast(want_kind)); try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.loadR32(R_R9, R_VALS, db);
                cb.cmpR32Mem(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); try bail_jmps.append(alloc, cb.jccRel32(CC_AE));
                if (ci.op == regtypes.OP_ARRAY_GET_PACKED_REF_IC) {
                    cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.loadIdxR64(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, dd, R_RAX); cb.movImm32z(R_R9, @intFromEnum(ValTag.ref));
                    cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null")); cb.testR64R64(R_RAX, R_RAX);
                    cb.cmovccR32R32(0x44, R_R9, R_R11); cb.storeU8(R_TAGS, td, R_R9);
                } else {
                    cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR);
                    switch (ci.op) {
                        regtypes.OP_ARRAY_GET_I32_IC_SS => {
                            cb.loadIdxR32(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, dd, R_RAX);
                            if (ci.imm32 == 0) cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.i32));
                        },
                        regtypes.OP_ARRAY_GET_F64_IC_SS => {
                            cb.loadIdxR64(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, dd, R_RAX);
                            if (ci.imm32 == 0) cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.f64));
                        },
                        else => {
                            cb.loadIdxU8z(R_R9, R_R10, R_R9); cb.xorR32R32(R_RAX, R_RAX); cb.testR32R32(R_R9, R_R9); cb.setccR8(0x95, R_RAX); cb.storeR64(R_VALS, dd, R_RAX);
                            if (ci.imm32 == 0) cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.bool));
                        },
                    }
                }
                if (checked_arr_cnt < 4) {
                    checked_arr_a[checked_arr_cnt] = ci.a;
                    checked_arr_i[checked_arr_cnt] = ci.b;
                    checked_arr_k[checked_arr_cnt] = @intCast(want_kind);
                    checked_arr_cnt += 1;
                }
                for (0..checked_arr_cnt) |aki| {
                    if (checked_arr_a[aki] == ci.dst or checked_arr_i[aki] == ci.dst) checked_arr_a[aki] = NO_REG8;
                }
                checked_compact_tid[ci.dst] = 0;
            },
            regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS => {
                const want_kind: u32 = switch (ci.op) {
                    regtypes.OP_ARRAY_SET_I32_IC_SS => 6,
                    regtypes.OP_ARRAY_SET_F64_IC_SS => 11,
                    else => 3,
                };
                var pair_ok = false;
                for (0..checked_arr_cnt) |aki| {
                    if (checked_arr_a[aki] == ci.a and checked_arr_i[aki] == ci.b and checked_arr_k[aki] == @as(u8, @intCast(want_kind))) {
                        pair_ok = true;
                        break;
                    }
                }
                if (pair_ok) {
                    cb.loadR64(R_R10, R_VALS, da); cb.loadR32(R_R9, R_VALS, db);
                } else {
                    if (has_written) {
                        emitted_ok = false;
                        break;
                    }
                    cb.cmpMem8Imm8(R_TAGS, ta, @intFromEnum(ValTag.array)); try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try bail_jmps.append(alloc, cb.jccRel32(CC_E));
                    cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                    try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, @intCast(want_kind)); try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.loadR32(R_R9, R_VALS, db);
                    cb.cmpR32Mem(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); try bail_jmps.append(alloc, cb.jccRel32(CC_AE));
                    if (checked_arr_cnt < 4) {
                        checked_arr_a[checked_arr_cnt] = ci.a;
                        checked_arr_i[checked_arr_cnt] = ci.b;
                        checked_arr_k[checked_arr_cnt] = @intCast(want_kind);
                        checked_arr_cnt += 1;
                    }
                }
                cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR);
                switch (ci.op) {
                    regtypes.OP_ARRAY_SET_I32_IC_SS => {
                        cb.loadR32(R_RAX, R_VALS, dd); cb.storeIdxR32(R_R10, R_R9, R_RAX);
                    },
                    regtypes.OP_ARRAY_SET_F64_IC_SS => {
                        cb.loadR64(R_RAX, R_VALS, dd); cb.canonF64RaxToMem(R_R10, R_R9);
                    },
                    else => {
                        cb.loadR64(R_R11, R_VALS, dd); cb.xorR32R32(R_RAX, R_RAX); cb.testR64R64(R_R11, R_R11); cb.setccR8(0x95, R_RAX); cb.storeIdxU8(R_R10, R_R9, R_RAX);
                    },
                }
                has_written = true;
            },
            regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
                const imm_u: u32 = @bitCast(ci.imm32);
                const tid_sh: u32 = imm_u & 0xFF00_FFFF;
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                if (checked_compact_tid[ci.a] == (tid_sh | 0x0080_0000)) {
                    cb.loadR64(R_R10, R_VALS, da);
                } else {
                    if (has_written) {
                        emitted_ok = false;
                        break;
                    }
                    cb.loadU8z(R_RAX, R_TAGS, ta); cb.aluR32Imm(7, R_RAX, 15); try bail_jmps.append(alloc, cb.jccRel32(CC_A)); cb.movImm32z(R_R9, 0xC3E0); cb.btR32R32(R_R9, R_RAX); try bail_jmps.append(alloc, cb.jccRel32(CC_AE));
                    cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try bail_jmps.append(alloc, cb.jccRel32(CC_E)); cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000); try bail_jmps.append(alloc, cb.jccRel32(CC_B));
                    cb.loadR32(R_RAX, R_R10, 0); cb.andR32Imm32(R_RAX, 0xFF00_FFFF); cb.aluR32Imm(7, R_RAX, @bitCast(tid_sh)); try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
                    checked_compact_tid[ci.a] = tid_sh | 0x0080_0000;
                }
                if (has_written) {
                    if (tag_byte == @intFromEnum(ValTag.f64) or tag_byte == @intFromEnum(ValTag.f32)) {
                        emitted_ok = false;
                        break;
                    }
                } else {
                    cb.cmpMem8Imm8(R_TAGS, td, tag_byte); try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
                }
                if (tag_byte == @intFromEnum(ValTag.i32) or tag_byte == @intFromEnum(ValTag.u32)) {
                    cb.loadR32(R_RAX, R_VALS, dd);
                } else {
                    cb.loadR64(R_RAX, R_VALS, dd);
                }
                cb.storeR64(R_R10, @as(i32, ci.b) * 8, R_RAX);
                has_written = true;
            },
            regtypes.OP_ARRAY_SWAP_I32_IC => {
                if (has_written or ci.imm32 != 0) {
                    emitted_ok = false;
                    break;
                }
                cb.loadU8z(R_RAX, R_TAGS, tb); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const ti_ok = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
                cb.patchRel32Here(ti_ok); cb.loadU8z(R_RAX, R_TAGS, td); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const tj_ok = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.patchRel32Here(tj_ok); cb.cmpMem8Imm8(R_TAGS, ta, @intFromEnum(ValTag.array)); try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
                cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try bail_jmps.append(alloc, cb.jccRel32(CC_E)); cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
                cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing)); try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.loadR32(R_R9, R_VALS, db); cb.cmpR32Mem(R_R9, R_R10, sx.OFF_OBJ_AUX_U32);
                try bail_jmps.append(alloc, cb.jccRel32(CC_AE)); cb.loadR32(R_R11, R_VALS, dd); cb.cmpR32Mem(R_R11, R_R10, sx.OFF_OBJ_AUX_U32); try bail_jmps.append(alloc, cb.jccRel32(CC_AE)); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, 6);
                const k6 = cb.jccRel32(CC_E); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, 7); try bail_jmps.append(alloc, cb.jccRel32(CC_NE)); cb.patchRel32Here(k6);
                cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadIdxR32(R_RAX, R_R10, R_R9); cb.movdXmmFromGpr(0, R_RAX); cb.loadIdxR32(R_RAX, R_R10, R_R11); cb.storeIdxR32(R_R10, R_R9, R_RAX); cb.movdGprFromXmm(R_RAX, 0);
                cb.storeIdxR32(R_R10, R_R11, R_RAX);
                has_written = true;
            },
            @intFromEnum(Op.br) => {
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                try local_fixes.append(alloc, .{ .patch_off = cb.jmpRel32(), .tgt_pc = @intCast(ci.imm32) });
                prev_term = true;
            },
            @intFromEnum(Op.cond_br) => {
                cb.cmpMem64Imm32(R_VALS, da, 0); const take_po = cb.jccRel32(CC_NE);
                const saved_cost = cur_blk_cost;
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(saved_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                cur_blk_cost = if (cpc + 1 < blocks.len) blocks[cpc + 1].phys_cost else 0;
                const ft_end = cb.jmpRel32(); cb.patchRel32Here(take_po); cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(saved_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                try local_fixes.append(alloc, .{ .patch_off = cb.jmpRel32(), .tgt_pc = @intCast(ci.imm32) });
                cb.patchRel32Here(ft_end);
                prev_term = true;
            },
            regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_BR_IF_EQ_I32_FAST,
            regtypes.OP_BR_IF_NE_I32_FAST,
            => {
                cb.loadR32(R_R9, R_VALS, da); cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
                const cc: u8 = switch (ci.op) {
                    regtypes.OP_BR_IF_LT_I32_FAST => CC_L,
                    regtypes.OP_BR_IF_LE_I32_FAST => CC_LE,
                    regtypes.OP_BR_IF_EQ_I32_FAST => CC_E,
                    else => CC_NE,
                };
                const take_po = cb.jccRel32(cc);
                const saved_cost = cur_blk_cost;
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(saved_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                cur_blk_cost = if (cpc + 1 < blocks.len) blocks[cpc + 1].phys_cost else 0;
                const ft_end = cb.jmpRel32(); cb.patchRel32Here(take_po); cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(saved_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                try local_fixes.append(alloc, .{ .patch_off = cb.jmpRel32(), .tgt_pc = @intCast(ci.imm32) });
                cb.patchRel32Here(ft_end);
                prev_term = true;
            },
            @intFromEnum(Op.super_br_if_eq_imm) => {
                const s16 = callee.predecoded.fused_stream[cpc];
                const is_null = (s16.extra & 1) != 0;
                const invert = (s16.extra & 2) != 0;
                const is_u32 = (s16.extra & 4) != 0;
                const sa: i32 = base_v + @as(i32, s16.a) * 8;
                const sta: i32 = base_reg + @as(i32, s16.a);
                var take_po: u32 = 0;
                var take_tag_miss: u32 = 0;
                if (is_null) {
                    cb.loadU8z(R_RAX, R_TAGS, sta); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
                    take_po = cb.jccRel32(if (invert) CC_NE else CC_E);
                } else {
                    const want_tag: u8 = if (is_u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32);
                    const imm_cmp: i32 = if (is_u32) @bitCast(@as(u32, s16.b)) else @as(i32, @as(i16, @bitCast(s16.b)));
                    cb.loadU8z(R_RAX, R_TAGS, sta); cb.aluR32Imm(7, R_RAX, want_tag); const tag_miss = cb.jccRel32(CC_NE); cb.loadR32(R_R9, R_VALS, sa); cb.aluR32Imm(7, R_R9, imm_cmp);
                    take_po = cb.jccRel32(if (invert) CC_NE else CC_E);
                    const no_take = cb.jmpRel32(); cb.patchRel32Here(tag_miss);
                    if (invert) take_tag_miss = cb.jmpRel32();
                    cb.patchRel32Here(no_take);
                }
                const saved_cost = cur_blk_cost;
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(saved_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                cur_blk_cost = if (cpc + 1 < blocks.len) blocks[cpc + 1].phys_cost else 0;
                const ft_end = cb.jmpRel32(); cb.patchRel32Here(take_po);
                if (take_tag_miss != 0) cb.patchRel32Here(take_tag_miss);
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(saved_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                try local_fixes.append(alloc, .{ .patch_off = cb.jmpRel32(), .tgt_pc = @intCast(s16.imm32) });
                cb.patchRel32Here(ft_end);
                prev_term = true;
            },
            @intFromEnum(Op.ret) => {
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                if (dst != 0xFFFF and dst != NO_REG8) {
                    if (ci.a == NO_REG8) {
                        cb.storeImm32_64(R_VALS, @as(i32, dst) * 8, 0);
                        cb.storeImm8(R_TAGS, @intCast(dst), @intFromEnum(ValTag.@"undefined"));
                    } else {
                        cb.loadR64(R_RAX, R_VALS, da); cb.storeR64(R_VALS, @as(i32, dst) * 8, R_RAX); cb.loadU8z(R_RAX, R_TAGS, ta); cb.storeU8(R_TAGS, @intCast(dst), R_RAX);
                    }
                }
                if (cpc + 1 < ops.len) {
                    try ret_jmps.append(alloc, cb.jmpRel32());
                }
                prev_term = true;
            },
            else => {
                emitted_ok = false;
                break;
            },
        }
    }

    if (!emitted_ok) {
        cb.pos = snap_pos;
        return false;
    }

    for (local_fixes.items) |lf| {
        if (lf.tgt_pc >= ops.len) {
            cb.pos = snap_pos;
            return false;
        }
        if (!cb.overflow and lf.patch_off + 4 <= cb.buf.len) {
            const rel: i64 = @as(i64, pc_offs[lf.tgt_pc]) - (@as(i64, lf.patch_off) + 4);
            std.mem.writeInt(i32, cb.buf[lf.patch_off..][0..4], @intCast(rel), .little);
        }
    }
    const done_jmp = if (bail_jmps.items.len > 0) cb.jmpRel32() else 0;
    for (bail_jmps.items) |bj| cb.patchRel32Here(bj);
    if (bail_jmps.items.len > 0) {
        try emitRasDirectCall(cb, alloc, mod, caller_fn_idx, caller, target_idx, arg_base, argc, dst, caller_pc, caller_bs, caller_bc_cost);
        cb.patchRel32Here(done_jmp);
    }
    for (ret_jmps.items) |rj| cb.patchRel32Here(rj);
    return true;
}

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
        cb.storeImm32_32(R_FS, sx.OFF_FS_CALLEE_IDX, tidx);
    } else {
        cb.storeR32(R_FS, sx.OFF_FS_CALLEE_IDX, R_RAX);
    }
    cb.storeImm16(R_FS, sx.OFF_FS_ARG_BASE, arg_base); cb.storeImm16(R_FS, sx.OFF_FS_ARGC, argc); cb.storeImm16(R_FS, sx.OFF_FS_DST, dst); cb.storeImm32_64(R_FS, sx.OFF_FS_BLK_START, bs);
    cb.storeImm32_64(R_FS, sx.OFF_FS_BLK_COST, bc_cost); cb.movImm32z(R_R8, @intCast(pc));
    const ret_fix = try cb.emitMovImm64SelfFixup(alloc, R_R9);
    const jpo = cb.jmpRel32(); const rel: i64 = @as(i64, cb.thunk_call_intra) - (@as(i64, jpo) + 4);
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
    const da: i32 = @as(i32, ins.a) * 8; const db: i32 = @as(i32, ins.b) * 8; const ddst: i32 = @as(i32, ins.dst) * 8; const opc = ins.op;
    switch (opc) {
        // CompactObj8 inline nursery bump + young-list append + field get/set
        regtypes.OP_NEW_COMPACT8_FAST => {
            const desc = &mod.compact_descs[@intCast(ins.imm32)];
            const ab: i32 = @intCast(desc.alloc_bytes);
            if (ab <= 248 and ab >= 16) {
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_NURSERY_CUR); cb.leaR64(R_R9, R_RAX, ab); cb.cmpR64Mem(R_R9, R_FS, sx.OFF_FS_EFF_NURSERY_LIMIT); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .alloc_compact_slow);
                cb.movImm64(R_R10, desc.header_word); cb.storeR64(R_RAX, 0, R_R10); cb.xorR32R32(R_R10, R_R10);
                if (ab <= 64) {
                    var off: i32 = 8;
                    while (off < ab) : (off += 8) {
                        cb.storeR64(R_RAX, off, R_R10);
                    }
                } else {
                    cb.leaR64(R_R11, R_RAX, 8);
                    const lp_top = cb.pos;
                    cb.storeR64(R_R11, 0, R_R10); cb.aluR64Imm(0, R_R11, 8); cb.cmpR64R64(R_R11, R_R9);
                    cb.b(0x72); // jb rel8
                    const rel8: i8 = @intCast(@as(isize, @intCast(lp_top)) - @as(isize, @intCast(cb.pos + 1))); cb.b(@bitCast(rel8));
                }
                cb.storeR64(R_FS, sx.OFF_FS_NURSERY_CUR, R_R9); cb.loadR64(R_R9, R_FS, sx.OFF_FS_YOUNG_PTR); cb.loadR64(R_R10, R_FS, sx.OFF_FS_YOUNG_LEN); cb.storeIdxR64(R_R9, R_R10, R_RAX); cb.aluR64Imm(0, R_R10, 1);
                cb.storeR64(R_FS, sx.OFF_FS_YOUNG_LEN, R_R10); cb.loadR32(R_R10, R_FS, sx.OFF_FS_FAST_ALLOC_COUNT); cb.aluR32Imm(0, R_R10, 1); cb.storeR32(R_FS, sx.OFF_FS_FAST_ALLOC_COUNT, R_R10); cb.storeR64(R_VALS, ddst, R_RAX);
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
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_get_miss); try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_get_miss);
            }
            cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8); cb.storeR64(R_VALS, ddst, R_RAX);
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
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_get_miss); try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_get_miss);
            }
            cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8); cb.storeR64(R_VALS, ddst, R_RAX); cb.movImm32z(R_R9, tag_byte);
            cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null")); cb.testR64R64(R_RAX, R_RAX);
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
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_set_miss); try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_set_miss);
            }
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.dst), tag_byte); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
            if (tag_byte == @intFromEnum(ValTag.f64)) {
                cb.sseSdMem(0x10, 0, R_VALS, ddst); cb.b(0x66); cb.b(0x0F); cb.b(0x2E);
                cb.b(0xC0); // ucomisd %xmm0, %xmm0
                const not_nan = cb.jccRel32(0x8B); // jnp
                cb.movImm64(R_RAX, types.CANON_NAN_F64); const nan_done = cb.jmpRel32(); cb.patchRel32Here(not_nan); cb.loadR64(R_RAX, R_VALS, ddst); cb.patchRel32Here(nan_done);
            } else if (tag_byte == @intFromEnum(ValTag.f32)) {
                cb.sseSsMem(0x10, 0, R_VALS, ddst);
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                const not_nan = cb.jccRel32(0x8B); // jnp
                cb.movImm32z(R_RAX, types.CANON_NAN_F32); const nan_done = cb.jmpRel32(); cb.patchRel32Here(not_nan); cb.loadR32(R_RAX, R_VALS, ddst); cb.patchRel32Here(nan_done);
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
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_set_miss); try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_set_miss);
            }
            // child_tag == null or child_tag == fm.static_tag
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
            const is_null_off = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, tag_byte); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss); cb.loadR64(R_R11, R_VALS, ddst); const have_child_off = cb.jmpRel32();
            cb.patchRel32Here(is_null_off); cb.xorR32R32(R_R11, R_R11); cb.patchRel32Here(have_child_off);
            // Write barrier check: (flags & 0x01) == 0 && !major_marking_active
            cb.testMem8Imm8(R_R10, 2, 0x01); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow); cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
            cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_R11);
            return false;
        },
        @intFromEnum(Op.mark_init) => {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a)); cb.aluR32Imm(7, R_RAX, 15); const not_ref1 = cb.jccRel32(CC_A); cb.movImm32z(R_R9, 0xC3E0); cb.btR32R32(R_R9, R_RAX); const not_ref2 = cb.jccRel32(CC_AE);
            cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); const is_null = cb.jccRel32(CC_E); cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); const is_compact = cb.jccRel32(CC_NE);
            cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_SCALARS_LEN, 0); const no_scalars = cb.jccRel32(CC_BE); cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_SCALARS_PTR);
            cb.b(0x49); cb.b(0x83); cb.b(0x23); cb.b(0xFE); // andq $-2, (%r11)
            cb.patchRel32Here(not_ref1); cb.patchRel32Here(not_ref2); cb.patchRel32Here(is_null); cb.patchRel32Here(is_compact); cb.patchRel32Here(no_scalars);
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
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure); cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, @intCast(want_kind));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.loadR32(R_R9, R_VALS, db); cb.cmpR32Mem(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            if (opc == regtypes.OP_ARRAY_GET_PACKED_REF_IC) {
                cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.loadIdxR64(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, ddst, R_RAX); cb.movImm32z(R_R9, @intFromEnum(ValTag.ref));
                cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null")); cb.testR64R64(R_RAX, R_RAX);
                cb.cmovccR32R32(0x44, R_R9, R_R11); cb.storeU8(R_TAGS, @intCast(ins.dst), R_R9);
            } else {
                cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR);
                switch (opc) {
                    regtypes.OP_ARRAY_GET_I32_IC_SS => {
                        cb.loadIdxR32(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    regtypes.OP_ARRAY_GET_F64_IC_SS => {
                        cb.loadIdxR64(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    },
                    else => {
                        cb.loadIdxU8z(R_R9, R_R10, R_R9); cb.xorR32R32(R_RAX, R_RAX); cb.testR32R32(R_R9, R_R9);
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
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure); cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, @intCast(want_kind));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.loadR32(R_R9, R_VALS, db); cb.cmpR32Mem(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR);
            switch (opc) {
                regtypes.OP_ARRAY_SET_I32_IC_SS => {
                    cb.loadR32(R_RAX, R_VALS, ddst); cb.storeIdxR32(R_R10, R_R9, R_RAX);
                },
                regtypes.OP_ARRAY_SET_F64_IC_SS => {
                    cb.loadR64(R_RAX, R_VALS, ddst); cb.canonF64RaxToMem(R_R10, R_R9);
                },
                else => {
                    cb.loadR64(R_R11, R_VALS, ddst); cb.xorR32R32(R_RAX, R_RAX); cb.testR64R64(R_R11, R_R11); cb.setccR8(0x95, R_RAX); cb.storeIdxU8(R_R10, R_R9, R_RAX);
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
            if ((!is_f64 and !is_i32) or (has_imm and is_f64)) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                return true;
            }
            if (!has_imm) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(want_tag)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            }
            var done_jmps: [17]u32 = undefined;
            var done_len: usize = 0;
            if (matched_descs == 1 and s16.a < 256 and bcache.checkOrRecordCompact(@intCast(s16.a), sole_tid_sh)) {
                cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                if (is_f64) cb.sseSdMem(0x10, 0, R_R10, sole_off) else cb.loadR32(R_RAX, R_R10, sole_off);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, @intCast(s16.a), pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8); cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000); const is_non_compact = cb.jccRel32(CC_B);
                if (matched_descs > 0) {
                    cb.loadR32(R_RAX, R_R10, 0); cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                    for (mod.compact_descs) |d| {
                        if (fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == want_tag) {
                            const tid_sh: u32 = @truncate(d.header_word & 0xFF00_FFFF);
                            const off_b: i32 = @as(i32, d.fields[fidx].word_offset) * 8; cb.aluR32Imm(7, R_RAX, @bitCast(tid_sh)); const miss = cb.jccRel32(CC_NE);
                            if (is_f64) cb.sseSdMem(0x10, 0, R_R10, off_b) else cb.loadR32(R_RAX, R_R10, off_b);
                            if (done_len < 16) {
                                done_jmps[done_len] = cb.jmpRel32();
                                done_len += 1;
                            }
                            cb.patchRel32Here(miss);
                        }
                    }
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(is_non_compact); cb.movImm32z(R_R11, @intCast(fidx)); cb.callRel32Off(cb.thunk_gcobj_field_get); cb.testR32R32(R_R11, R_R11);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.aluR32Imm(7, R_R10, @intFromEnum(want_tag)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                if (is_f64) cb.movqXmmFromGpr(0, R_RAX);
                for (done_jmps[0..done_len]) |dj| cb.patchRel32Here(dj);
            }
            if (is_f64) {
                const opb: u8 = if (ak == .add_f64) 0x58 else if (ak == .sub_f64) 0x5C else 0x59;
                if (lhs_is_field) {
                    cb.sseSdMem(opb, 0, R_VALS, @as(i32, s16.b) * 8); cb.canonF64Xmm0AndStore(@as(i32, s16.dst) * 8);
                } else {
                    cb.sseSdMem(0x10, 1, R_VALS, @as(i32, s16.b) * 8); cb.sseSdRR(opb, 1, 0); cb.canonF64XmmInPlace(1); cb.sseSdStore(R_VALS, @as(i32, s16.dst) * 8, 1);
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
                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            }
            return false;
        },
        @intFromEnum(Op.super_field_inc_ic) => {
            const s16 = func.predecoded.fused_stream[pc];
            const has_imm = ((s16.extra >> 24) & 1) != 0;
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 16) & 0xFF)));
            const is_i32 = (ak == .add_i32 or ak == .sub_i32 or ak == .mul_i32);
            const fidx: usize = @intCast(s16.imm32);
            if (!is_i32 or s16.a >= 256) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                return true;
            }
            if (!has_imm) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.i32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            }
            var tids: [8]u32 = undefined;
            var offs: [8]i32 = undefined;
            var mcnt: usize = 0;
            for (mod.compact_descs) |d| {
                if (d.eligible and fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == .i32) {
                    if (mcnt < 8) {
                        tids[mcnt] = @truncate(d.header_word & 0xFF00_FFFF);
                        offs[mcnt] = @as(i32, d.fields[fidx].word_offset) * 8;
                        mcnt += 1;
                    }
                }
            }
            const oimm: i32 = @as(i16, @bitCast(s16.b));
            if (mcnt == 1 and bcache.checkOrRecordCompact(@intCast(s16.a), tids[0])) {
                cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8); cb.loadR32(R_RAX, R_R10, offs[0]);
                if (has_imm) {
                    if (ak == .add_i32) cb.aluR32Imm(0, R_RAX, oimm) else if (ak == .sub_i32) cb.aluR32Imm(5, R_RAX, oimm) else cb.imulR32Imm(R_RAX, oimm);
                } else {
                    if (ak == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, s16.b) * 8) else if (ak == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, s16.b) * 8) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                }
                cb.storeR64(R_R10, offs[0], R_RAX);
                if (s16.dst != 0xFFFF) {
                    cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                }
                return false;
            }
            try cb.emitCheckManagedRefTagSafe(alloc, @intCast(s16.a), pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8); cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000); const is_non_compact = cb.jccRel32(CC_B);
            var c_done: [8]u32 = undefined;
            if (mcnt > 0) {
                cb.loadR32(R_RAX, R_R10, 0); cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                for (0..mcnt) |mi| {
                    cb.aluR32Imm(7, R_RAX, @bitCast(tids[mi])); const m_ne = cb.jccRel32(CC_NE); cb.loadR32(R_RAX, R_R10, offs[mi]);
                    if (has_imm) {
                        if (ak == .add_i32) cb.aluR32Imm(0, R_RAX, oimm) else if (ak == .sub_i32) cb.aluR32Imm(5, R_RAX, oimm) else cb.imulR32Imm(R_RAX, oimm);
                    } else {
                        if (ak == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, s16.b) * 8) else if (ak == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, s16.b) * 8) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                    }
                    cb.storeR64(R_R10, offs[mi], R_RAX);
                    c_done[mi] = cb.jmpRel32();
                    cb.patchRel32Here(m_ne);
                }
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            // Full GcObject (.class_instance) path via shared leaf thunks!
            cb.patchRel32Here(is_non_compact); cb.movImm32z(R_R11, @intCast(fidx)); cb.callRel32Off(cb.thunk_gcobj_field_get); cb.testR32R32(R_R11, R_R11); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.i32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            if (has_imm) {
                if (ak == .add_i32) cb.aluR32Imm(0, R_RAX, oimm) else if (ak == .sub_i32) cb.aluR32Imm(5, R_RAX, oimm) else cb.imulR32Imm(R_RAX, oimm);
            } else {
                if (ak == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, s16.b) * 8) else if (ak == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, s16.b) * 8) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
            }
            cb.movR32R32(R_RAX, R_RAX); // zero-ext i32 -> u64
            if (s16.dst != 0xFFFF) cb.storeR64(R_FS, sx.OFF_FS_STENCIL_SAVE_R9, R_RAX);
            cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8); cb.movImm32z(R_R11, @as(u32, @intCast(fidx)) | (@as(u32, @intFromEnum(ValTag.i32)) << 16)); cb.callRel32Off(cb.thunk_gcobj_field_set); cb.testR32R32(R_R11, R_R11);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            if (s16.dst != 0xFFFF) cb.loadR64(R_RAX, R_FS, sx.OFF_FS_STENCIL_SAVE_R9);
            for (0..mcnt) |mi| cb.patchRel32Here(c_done[mi]);
            if (s16.dst != 0xFFFF) {
                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            }
            return false;
        },
        regtypes.OP_CALL_INTRA_SCALAR_FAST => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
            if (cb.in_ras and target_idx < mod.functions.len) {
                if (try tryEmitInlineCallee(cb, alloc, mod, fn_idx, func, target_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost)) {
                    return true;
                }
                try emitRasDirectCall(cb, alloc, mod, fn_idx, func, target_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                return true;
            }
            if (target_idx < mod.functions.len and fn_eligible[target_idx]) {
                try emitCallIntraSite(cb, alloc, target_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .call_intra_fast);
            return true;
        },
        @intFromEnum(Op.ret) => {
            cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(bc_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
            if (cb.in_ras) {
                if (ins.a == NO_REG8) {
                    cb.xorR32R32(R_RAX, R_RAX); cb.movImm32z(R_RDX, @intFromEnum(ValTag.@"undefined"));
                } else {
                    cb.loadR64(R_RAX, R_VALS, da); cb.loadU8z(R_RDX, R_TAGS, @intCast(ins.a));
                }
                cb.loadR64(R_VALS, 4, 16); // restore caller R_VALS
                cb.loadR64(R_TAGS, 4, 24); // restore caller R_TAGS
                cb.b(0x48); cb.b(0x83); cb.b(0xC4);
                cb.b(40); // add $40, %rsp
                cb.retInsn();
                return true;
            }
            if (ins.a == NO_REG8) {
                cb.xorR32R32(R_RAX, R_RAX); cb.storeR64(R_FS, sx.OFF_FS_RET_RAW, R_RAX);
                cb.storeImm8(R_FS, sx.OFF_FS_RET_TAG, @intFromEnum(ValTag.@"undefined"));
            } else {
                cb.loadR64(R_RAX, R_VALS, da); cb.storeR64(R_FS, sx.OFF_FS_RET_RAW, R_RAX); cb.loadU8z(R_R9, R_TAGS, @intCast(ins.a)); cb.storeU8(R_FS, sx.OFF_FS_RET_TAG, R_R9);
            }
            cb.storeImm32_64(R_FS, sx.OFF_FS_BLK_START, bs); cb.storeImm32_64(R_FS, sx.OFF_FS_BLK_COST, bc_cost); cb.movImm32z(R_RDX, @intCast(pc)); const jpo = cb.jmpRel32();
            const rel: i64 = @as(i64, cb.thunk_ret_intra) - (@as(i64, jpo) + 4);
            std.mem.writeInt(i32, cb.buf[jpo..][0..4], @intCast(rel), .little);
            return true;
        },
        regtypes.OP_ARRAY_SWAP_I32_IC => {
            if (ins.imm32 == 1) {
                try cb.emitScratchLookup(alloc, ins.a, pc, bs, bc_cost); cb.cmpMem8Imm8(R_R10, sx.OFF_SCE_VIEW_MUT, 0); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .deopt_mid);
                cb.loadU8z(R_RAX, R_R10, sx.OFF_SCE_VIEW_KIND); cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32); const k1 = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32); const k2 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid); cb.patchRel32Here(k1); cb.patchRel32Here(k2); cb.loadR32(R_R9, R_VALS, db);
                cb.cmpR32Mem(R_R9, R_R10, sx.OFF_SCE_VIEW_LEN); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid); cb.loadR32(R_R11, R_VALS, ddst); cb.cmpR32Mem(R_R11, R_R10, sx.OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid); cb.loadR64(R_R10, R_R10, sx.OFF_SCE_VIEW_PTR); cb.loadIdxR32(R_RAX, R_R10, R_R9);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                cb.loadIdxR32(R_RAX, R_R10, R_R11); cb.storeIdxR32(R_R10, R_R9, R_RAX);
                cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0); // movd %xmm0, %eax
                cb.storeIdxR32(R_R10, R_R11, R_RAX);
                return false;
            }
            if (ins.imm32 == 0 or ins.imm32 == 2 or ins.imm32 == 3) {
                // Verify index tags are i32 or u32
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const ti_ok = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid); cb.patchRel32Here(ti_ok); cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const tj_ok = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid); cb.patchRel32Here(tj_ok);
                // Verify GcArray header
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid); cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .deopt_mid); cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                // Bounds check indices
                cb.loadR32(R_R9, R_VALS, db); cb.cmpR32Mem(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid); cb.loadR32(R_R11, R_VALS, ddst); cb.cmpR32Mem(R_R11, R_R10, sx.OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                if (ins.imm32 == 0) {
                    cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, 6); const k6 = cb.jccRel32(CC_E); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, 7); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid); cb.patchRel32Here(k6);
                    cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadIdxR32(R_RAX, R_R10, R_R9); cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); cb.loadIdxR32(R_RAX, R_R10, R_R11); cb.storeIdxR32(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0); cb.storeIdxR32(R_R10, R_R11, R_RAX);
                    return false;
                } else if (ins.imm32 == 2) {
                    cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, 11); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid); cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadIdxR64(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); cb.loadIdxR64(R_RAX, R_R10, R_R11); cb.storeIdxR64(R_R10, R_R9, R_RAX); cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR64(R_R10, R_R11, R_RAX);
                    return false;
                } else {
                    cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, 11); const is_f64 = cb.jccRel32(CC_E); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, 6); const k6 = cb.jccRel32(CC_E); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_AUX_U64, 7);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid); cb.patchRel32Here(k6); cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadIdxR32(R_RAX, R_R10, R_R9); cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR32(R_RAX, R_R10, R_R11); cb.storeIdxR32(R_R10, R_R9, R_RAX); cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0); cb.storeIdxR32(R_R10, R_R11, R_RAX); const sw_done = cb.jmpRel32(); cb.patchRel32Here(is_f64);
                    cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadIdxR64(R_RAX, R_R10, R_R9); cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); cb.loadIdxR64(R_RAX, R_R10, R_R11); cb.storeIdxR64(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0); cb.storeIdxR64(R_R10, R_R11, R_RAX); cb.patchRel32Here(sw_done);
                    return false;
                }
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.guard_fn_id) => {
            if (ins.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched)) {
                cb.loadR64(R_R10, R_FS, sx.OFF_FS_VM); cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem64Imm32(R_R10, sx.OFF_VM_CODE_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            if (ins.b == @intFromEnum(bc.GuardFnMode.vtable_type_id)) {
                const want_tid: u32 = @bitCast(ins.imm32); cb.loadR64(R_R10, R_FS, sx.OFF_FS_VM); cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, sx.OFF_VM_CODE_EPOCH, 1); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a)); cb.movImm32z(R_R9, 0xC3E0); cb.btR32R32(R_R9, R_RAX);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000); const not_c8 = cb.jccRel32(CC_B); cb.loadR32(R_RAX, R_R10, 0); cb.andR32Imm32(R_RAX, 0xFFFF); const cmp_tid = cb.jmpRel32(); cb.patchRel32Here(not_c8);
                cb.cmpMem32Imm32(R_R10, 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_RAX, R_R10, sx.OFF_OBJ_TYPE_ID); cb.patchRel32Here(cmp_tid); cb.movImm32z(R_R9, want_tid);
                cb.cmpR64R64(R_RAX, R_R9); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            if (ins.b == @intFromEnum(bc.GuardFnMode.val_tag)) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @truncate(@as(u32, @bitCast(ins.imm32)))); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            if (ins.b == @intFromEnum(bc.GuardFnMode.closure_fn_id)) {
                cb.loadR64(R_R10, R_FS, sx.OFF_FS_VM); cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem64Imm32(R_R10, sx.OFF_VM_CODE_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.closure)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge); cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.closure_obj)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem32Imm32(R_R10, sx.OFF_OBJ_AUX_U32, @bitCast(ins.imm32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_SCALARS_LEN, 2);
                try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_R10, R_R10, sx.OFF_OBJ_SCALARS_PTR); cb.movImm64(R_R9, @intFromPtr(mod)); cb.cmpR64Mem(R_R9, R_R10, 8);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_hot) => {
            const s16 = func.predecoded.fused_stream[pc];
            if (s16.imm32 >= 0 and @as(u32, @intCast(s16.imm32)) < mod.functions.len) {
                const tidx: u32 = @intCast(s16.imm32);
                if (cb.in_ras) {
                    if (try tryEmitInlineCallee(cb, alloc, mod, fn_idx, func, tidx, s16.a, s16.b, s16.dst, pc, bs, bc_cost)) {
                        return true;
                    }
                    try emitRasDirectCall(cb, alloc, mod, fn_idx, func, tidx, s16.a, s16.b, s16.dst, pc, bs, bc_cost);
                    return true;
                }
                if (fn_eligible[tidx]) {
                    try emitCallIntraSite(cb, alloc, tidx, s16.a, s16.b, s16.dst, pc, bs, bc_cost);
                    return true;
                }
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method) => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
            if (target_idx < mod.functions.len) {
                if (cb.in_ras) {
                    if (try tryEmitInlineCallee(cb, alloc, mod, fn_idx, func, target_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost)) {
                        return true;
                    }
                    try emitRasDirectCall(cb, alloc, mod, fn_idx, func, target_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                    return true;
                }
                if (fn_eligible[target_idx]) {
                    try emitCallIntraSite(cb, alloc, target_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                    return true;
                }
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_vtable) => {
            const s16 = func.predecoded.fused_stream[pc];
            // Compile-time <= 8-target polymorphic vtable dispatch -> inline or direct call rel32!
            if (cb.in_ras and s16.imm32 >= 0) {
                const vslot: usize = @intCast(s16.imm32);
                const TargetGroup = struct { fn_idx: u32, tids: [16]u32 = @splat(0), tid_cnt: u8 = 0 };
                var groups: [8]TargetGroup = undefined;
                var group_cnt: usize = 0;
                var overflow_groups = false;
                for (mod.type_table) |te| {
                    if (vslot >= te.vtable_fn_indices.len) continue;
                    const t_fn = te.vtable_fn_indices[vslot];
                    if (t_fn == 0xFFFF_FFFF or t_fn >= mod.functions.len) continue;
                    var matched: ?usize = null;
                    for (0..group_cnt) |gi| {
                        if (groups[gi].fn_idx == t_fn) {
                            matched = gi;
                            break;
                        }
                    }
                    if (matched) |gi| {
                        if (groups[gi].tid_cnt < 16) {
                            groups[gi].tids[groups[gi].tid_cnt] = te.numeric_type_id;
                            groups[gi].tid_cnt += 1;
                        } else {
                            overflow_groups = true;
                            break;
                        }
                    } else if (group_cnt < 8) {
                        groups[group_cnt] = .{ .fn_idx = t_fn };
                        groups[group_cnt].tids[0] = te.numeric_type_id;
                        groups[group_cnt].tid_cnt = 1;
                        group_cnt += 1;
                    } else {
                        overflow_groups = true;
                        break;
                    }
                }
                if (!overflow_groups and group_cnt > 0 and group_cnt <= 8) {
                    try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000); const is_c8 = cb.jccRel32(CC_AE); cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR64(R_R9, R_R10, sx.OFF_OBJ_TYPE_ID); const have_tid = cb.jmpRel32(); cb.patchRel32Here(is_c8); cb.loadU16z(R_R9, R_R10, 0); cb.patchRel32Here(have_tid);

                    var done_jmps: [8]u32 = undefined;
                    for (0..group_cnt) |gi| {
                        const g = groups[gi];
                        var arm_hits: [16]u32 = undefined;
                        for (0..g.tid_cnt) |ti| {
                            cb.movImm32z(R_RAX, g.tids[ti]); cb.cmpR64R64(R_R9, R_RAX);
                            arm_hits[ti] = cb.jccRel32(CC_E);
                        }
                        const skip_arm = cb.jmpRel32();
                        for (0..g.tid_cnt) |ti| cb.patchRel32Here(arm_hits[ti]);
                        if (mod.functions[g.fn_idx].predecoded.inst8_stream.len > 10 or
                            !try tryEmitInlineCallee(cb, alloc, mod, fn_idx, func, g.fn_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost))
                        {
                            try emitRasDirectCall(cb, alloc, mod, fn_idx, func, g.fn_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                        }
                        done_jmps[gi] = cb.jmpRel32();
                        cb.patchRel32Here(skip_arm);
                    }
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    for (0..group_cnt) |gi| cb.patchRel32Here(done_jmps[gi]);
                    return true;
                }
            }
            if (ins.imm32 >= 0) {
                const ic_idx: u32 = @intCast(ins.imm32); cb.loadR64(R_R10, R_FS, sx.OFF_FS_VM); cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, @intFromPtr(mod)); cb.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_CUR_MOD); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.movImm64(R_RAX, epoch);
                cb.cmpR64Mem(R_RAX, R_R10, sx.OFF_VM_CODE_EPOCH); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem64Imm32(R_R10, sx.OFF_VM_HOT_PATCHES, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.movImm32z(R_RAX, ic_idx); cb.cmpR64Mem(R_RAX, R_R10, sx.OFF_VM_CF_VT_ICS_LEN); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R11, R_R10, sx.OFF_VM_CF_VT_ICS);
                if (ic_idx != 0) {
                    cb.imulR64Imm(R_RAX, R_RAX, @sizeOf(call_frames_mod.VtableCallSiteIc)); cb.addR64R64(R_R11, R_RAX);
                }
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000); const is_c8 = cb.jccRel32(CC_AE); cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R9, R_R10, sx.OFF_OBJ_TYPE_ID); const have_tid = cb.jmpRel32(); cb.patchRel32Here(is_c8); cb.loadU16z(R_R9, R_R10, 0); cb.patchRel32Here(have_tid); cb.cmpMem64Imm32(R_R11, sx.OFF_VT_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpR64Mem(R_R9, R_R11, sx.OFF_VT_EXP_TID); const slot0_miss = cb.jccRel32(CC_NE);
                cb.loadR32(R_RAX, R_R11, sx.OFF_VT_FN_IDX); cb.aluR32Imm(7, R_RAX, -1); const slot0_hit = cb.jccRel32(CC_NE); cb.patchRel32Here(slot0_miss); cb.loadU8z(R_R10, R_R11, sx.OFF_VT_ALT_COUNT); cb.testR32R32(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge); cb.aluR32Imm(7, R_R10, 7); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
                var alt_hits: [7]u32 = undefined;
                inline for (0..7) |ak| {
                    cb.cmpR64Mem(R_R9, R_R11, sx.OFF_VT_ALT_TIDS + @as(i32, ak) * 8); const ak_ne = cb.jccRel32(CC_NE); cb.loadR32(R_RAX, R_R11, sx.OFF_VT_ALT_FN_IDXS + @as(i32, ak) * 4); cb.aluR32Imm(7, R_RAX, -1);
                    alt_hits[ak] = cb.jccRel32(CC_NE);
                    cb.patchRel32Here(ak_ne);
                    if (ak < 6) {
                        cb.aluR32Imm(7, R_R10, @intCast(ak + 1)); try cb.emitColdJcc(alloc, CC_BE, pc, bs, bc_cost, .dispatch_bridge);
                    }
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(slot0_hit);
                inline for (0..7) |ak| cb.patchRel32Here(alt_hits[ak]);
                if (cb.in_ras) {
                    try emitRasDynamicCall(cb, alloc, mod, fn_idx, func, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                    return true;
                }
                try emitCallIntraSite(cb, alloc, null, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        regtypes.OP_WARM_PURE_SIDECAR => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8; const sb: i32 = @as(i32, s16.b) * 8; const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (s16.op) {
                @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const a_i = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(a_i); cb.loadU8z(R_R9, R_TAGS, @intCast(s16.b)); cb.cmpR32R32(R_RAX, R_R9);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX); cb.loadR32(R_RAX, R_VALS, sa);
                    const opb: u8 = if (s16.op == @intFromEnum(Op.bit_and)) 0x23 else if (s16.op == @intFromEnum(Op.bit_or)) 0x0B else 0x33;
                    cb.aluR32Mem(opb, R_RAX, R_VALS, sb); cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const sa_i = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(sa_i); cb.loadU8z(R_R9, R_TAGS, @intCast(s16.b)); cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.i32)); const sb_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.u32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(sb_i);
                    const lim: i32 = if (s16.imm32 > 0) s16.imm32 else 32;
                    cb.loadR32(R_R9, R_VALS, sb); cb.aluR32Imm(7, R_R9, lim); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .trap_shift); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); cb.loadR32(R_RAX, R_VALS, sa);
                    cb.movR32R32(R_CL_SCRATCH, R_R9);
                    const ext: u8 = if (s16.op == @intFromEnum(Op.shl_i32)) 4 else if (s16.op == @intFromEnum(Op.shr_i32)) 7 else 5;
                    cb.shiftR32Cl(ext, R_RAX); cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.bit_not) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const a_i = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(a_i); cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX); cb.loadR32(R_RAX, R_VALS, sa);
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
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const iw_i = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(iw_i); cb.loadR32(R_RAX, R_VALS, sa);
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
                    cb.loadR32(R_RAX, R_VALS, sa); cb.imulR32Mem(R_RAX, R_VALS, sb); cb.storeR64(R_VALS, sdst, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    const rev = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.le_f32));
                    const strict = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.gt_f32));
                    const lhs_d = if (rev) sb else sa;
                    const rhs_d = if (rev) sa else sb;
                    cb.sseSsMem(0x10, 0, R_VALS, lhs_d); cb.xorR32R32(R_RAX, R_RAX); cb.ucomissMem(0, R_VALS, rhs_d);
                    // On x86 ucomiss, NaN sets CF=1,PF=1,ZF=1 so seta (0x97) / setae (0x93) return false for NaN!
                    cb.setccR8(if (strict) 0x97 else 0x93, R_RAX); cb.storeR64(R_VALS, sdst, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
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
            const sa: i32 = @as(i32, s16.a) * 8; const sb: i32 = @as(i32, s16.b) * 8; const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (s16.op) {
                @intFromEnum(Op.neg_i32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.i32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.loadR32(R_RAX, R_VALS, sa); cb.negR32(R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.neg_f32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_RAX, R_VALS, sa); cb.aluR32Imm(6, R_RAX, @bitCast(@as(u32, 0x8000_0000))); cb.movdXmmFromGpr(0, R_RAX); cb.canonF32Xmm0AndStore(sdst); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                    return false;
                },
                @intFromEnum(Op.div_i32), @intFromEnum(Op.rem_i32) => {
                    const is_rem = (s16.op == @intFromEnum(Op.rem_i32));
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.i32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.loadR32(R_R9, R_VALS, sb); cb.testR32R32(R_R9, R_R9); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_RAX, R_VALS, sa); cb.aluR32Imm(7, R_RAX, -2147483648); const not_min = cb.jccRel32(CC_NE); cb.aluR32Imm(7, R_R9, -1); const not_m1 = cb.jccRel32(CC_NE);
                    if (is_rem) cb.xorR32R32(R_RAX, R_RAX);
                    const min_done = cb.jmpRel32(); cb.patchRel32Here(not_min); cb.patchRel32Here(not_m1);
                    cb.b(0x99); // cdq
                    cb.idivR32(R_R9);
                    if (is_rem) cb.movR32R32(R_RAX, R_RDX);
                    cb.patchRel32Here(min_done); cb.storeR64(R_VALS, sdst, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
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
                        const sz: i32 = @as(i32, @intCast(s16.imm32)) * 8; cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f64)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        if (!both_t0) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(s16.imm32), @intFromEnum(ValTag.f64)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        }
                        cb.sseSdMem(0x10, 0, R_VALS, sa); cb.emitSseArithStepF64(ak0, 0, sb);
                        if (both_t0) {
                            cb.emitSseArithStepF64RR(ak1, 0, 0);
                        } else if (lhs_is_t0) {
                            cb.emitSseArithStepF64(ak1, 0, sz);
                        } else {
                            cb.sseSdMem(0x10, 1, R_VALS, sz); cb.emitSseArithStepF64RR(ak1, 1, 0); cb.sseSdRR(0x10, 0, 1);
                        }
                        cb.canonF64Xmm0AndStore(sdst); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                        return false;
                    }
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
                @intFromEnum(Op.super_br_if_cmp_i32) => {
                    const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
                    const invert = ((s16.extra >> 8) & 1) != 0;
                    const k_raw = @intFromEnum(kind);
                    if (k_raw <= 7) {
                        const is_u32 = k_raw >= 4;
                        const want_tag: u8 = if (is_u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32);
                        const cc_base: u8 = switch (k_raw) {
                            0 => CC_L,
                            1 => CC_LE,
                            2 => CC_G,
                            3 => CC_GE,
                            4 => CC_B,
                            5 => CC_BE,
                            6 => CC_A,
                            else => CC_AE,
                        };
                        const setcc_base: u8 = cc_base + 0x10;
                        const cc_eff: u8 = if (invert) (cc_base ^ 1) else cc_base;
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), want_tag); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), want_tag);
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        if (s16.dst != 0xFFFF) cb.xorR32R32(R_RAX, R_RAX);
                        cb.loadR32(R_R9, R_VALS, sa); cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
                        if (s16.dst != 0xFFFF) {
                            cb.setccR8(setcc_base, R_RAX); cb.storeR64(R_VALS, sdst, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                        }
                        try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc_eff, @intCast(s16.imm32));
                        return true;
                    }
                    if (k_raw >= 8 and k_raw <= 15) {
                        const is_f64 = k_raw <= 11;
                        const sub = k_raw & 3; // 0=lt, 1=le, 2=gt, 3=ge
                        const rev = (sub == 0 or sub == 1);
                        const strict = (sub == 0 or sub == 2);
                        const want_tag: u8 = if (is_f64) @intFromEnum(ValTag.f64) else @intFromEnum(ValTag.f32);
                        const cc_base: u8 = if (strict) CC_A else CC_AE;
                        const cc_eff: u8 = if (invert) (cc_base ^ 1) else cc_base;
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), want_tag); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), want_tag);
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        if (s16.dst != 0xFFFF) cb.xorR32R32(R_RAX, R_RAX);
                        const lhs_d = if (rev) sb else sa;
                        const rhs_d = if (rev) sa else sb;
                        if (is_f64) {
                            cb.sseSdMem(0x10, 0, R_VALS, lhs_d); cb.ucomisdMem(0, R_VALS, rhs_d);
                        } else {
                            cb.sseSsMem(0x10, 0, R_VALS, lhs_d); cb.ucomissMem(0, R_VALS, rhs_d);
                        }
                        if (s16.dst != 0xFFFF) {
                            cb.setccR8(cc_base + 0x10, R_RAX); cb.storeR64(R_VALS, sdst, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                        }
                        try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc_eff, @intCast(s16.imm32));
                        return true;
                    }
                    if (kind == .eq_strict or kind == .ne_strict) {
                        const want_eq = (kind == .eq_strict) != invert;
                        cb.loadU8z(R_R10, R_TAGS, @intCast(s16.a)); cb.loadU8z(R_R11, R_TAGS, @intCast(s16.b)); cb.cmpR32R32(R_R10, R_R11); const tag_ne = cb.jccRel32(CC_NE);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.@"null"));
                        const is_eq_const = cb.jccRel32(CC_BE); cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.bool)); const is_i32_a = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.i32)); const is_i32_b = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.u32)); const is_i32_c = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.f64)); const is_f64 = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_R10, 15);
                        try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
                        cb.movImm32z(R_R9, 0xC1E0); // ref/closure/array/span/map/set (no string)
                        cb.btR32R32(R_R9, R_R10); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                        // 64-bit managed ref identity compare
                        cb.loadR64(R_R9, R_VALS, sa); cb.cmpR64Mem(R_R9, R_VALS, sb); const cmp_done_r = cb.jmpRel32();
                        // f64 compare
                        cb.patchRel32Here(is_f64); cb.sseSdMem(0x10, 0, R_VALS, sa); cb.ucomisdMem(0, R_VALS, sb);
                        const f64_nan = cb.jccRel32(0x8A); // jp (NaN -> unequal)
                        const cmp_done_f = cb.jmpRel32();
                        // 32-bit scalar compare
                        cb.patchRel32Here(is_i32_a); cb.patchRel32Here(is_i32_b); cb.patchRel32Here(is_i32_c); cb.loadR32(R_R9, R_VALS, sa); cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
                        // Common ZF path (flags valid!)
                        cb.patchRel32Here(cmp_done_r); cb.patchRel32Here(cmp_done_f);
                        cb.setccR8(0x94, R_R10); // r10b = eq (0 or 1)
                        const have_eq = cb.jmpRel32(); cb.patchRel32Here(tag_ne); cb.patchRel32Here(f64_nan);
                        cb.xorR32R32(R_R10, R_R10); // eq = 0
                        const have_eq_n = cb.jmpRel32(); cb.patchRel32Here(is_eq_const);
                        cb.movImm32z(R_R10, 1); // eq = 1
                        cb.patchRel32Here(have_eq); cb.patchRel32Here(have_eq_n);
                        if (s16.dst != 0xFFFF) {
                            cb.movR32R32(R_RAX, R_R10);
                            if (kind == .ne_strict) cb.aluR32Imm(6, R_RAX, 1);
                            cb.andR32Imm32(R_RAX, 1); cb.storeR64(R_VALS, sdst, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                        }
                        cb.aluR32Imm(7, R_R10, if (want_eq) 1 else 0); try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_E, @intCast(s16.imm32));
                        return true;
                    }
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
                @intFromEnum(Op.bit_not) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const a_i = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(a_i); cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX); cb.loadR32(R_RAX, R_VALS, sa);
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
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const iw_i = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(iw_i); cb.loadR32(R_RAX, R_VALS, sa);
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
                    cb.loadR32(R_RAX, R_VALS, sa); cb.imulR32Mem(R_RAX, R_VALS, sb); cb.storeR64(R_VALS, sdst, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    const rev = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.le_f32));
                    const strict = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.gt_f32));
                    const lhs_d = if (rev) sb else sa;
                    const rhs_d = if (rev) sa else sb;
                    cb.sseSsMem(0x10, 0, R_VALS, lhs_d); cb.xorR32R32(R_RAX, R_RAX); cb.ucomissMem(0, R_VALS, rhs_d);
                    // On x86 ucomiss, NaN sets CF=1,PF=1,ZF=1 so seta (0x97) / setae (0x93) return false for NaN!
                    cb.setccR8(if (strict) 0x97 else 0x93, R_RAX); cb.storeR64(R_VALS, sdst, R_RAX); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    return false;
                },
                @intFromEnum(Op.array_new) => {
                    return try emitArrayNewInline(cb, alloc, func, s16.b, s16.imm32, s16.dst, pc, bs, bc_cost);
                },
                @intFromEnum(Op.array_pop) => {
                    try emitArrayPopInline(cb, alloc, func, s16.a, s16.dst, pc, bs, bc_cost);
                    return false;
                },
                @intFromEnum(Op.new_obj) => {
                    return try emitNewObjInline(cb, alloc, mod, func, s16, pc, bs, bc_cost);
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
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), exp_tag); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
                cb.loadR64(R_R10, R_FS, sx.OFF_FS_VREGS); cb.sseSsMem(0x10, 0, R_R10, av * 16 + @as(i32, ins.b) * 4);
                // Canonicalize NaN -> 0x7fc00000 and zero-extend into 64-bit `vals[dst]`.
                cb.b(0x0F); cb.b(0x2E);
                cb.b(0xC0); // ucomiss %xmm0, %xmm0
                cb.b(0x7B);
                cb.b(0x07); // jnp +7
                cb.movImm32z(R_RAX, types.CANON_NAN_F32); cb.b(0xEB);
                cb.b(0x04); // jmp +4
                cb.b(0x66); cb.b(0x0F); cb.b(0x7E);
                cb.b(0xC0); // movd %xmm0, %eax
                cb.storeR64(R_VALS, ddst, R_RAX);
                if ((imm_u & regtypes.VEC_FIELD_IMM_STATIC_DST) == 0) {
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                }
                return false;
            }
            if (imm_u == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b <= 1) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.loadR32(R_RAX, R_VALS, da + @as(i32, ins.b) * 4);
                // Canonicalize NaN -> 0x7fc00000 and zero-extend into 64-bit `vals[dst]`.
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                cb.b(0x7B); cb.b(0x05); // jnp +5
                cb.movImm32z(R_RAX, types.CANON_NAN_F32); cb.storeR64(R_VALS, ddst, R_RAX); cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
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
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), exp_tag); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), exp_tag);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                    cb.testMem64Imm32(R_VALS, (@as(i32, ins.a) + 1) * 8 + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                    // SSE2 packed addps/subps/mulps on 16B-aligned `fs.vregs` (zero FMA!)
                    cb.loadR64(R_R10, R_FS, sx.OFF_FS_VREGS);
                    // movaps xmm0, [r10 + a0v*16]
                    cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(0x28); cb.modrmDisp(0, R_R10, @as(i32, a0v) * 16);
                    // addps/subps/mulps xmm0, [r10 + a1v*16]
                    const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                    cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(ps_op); cb.modrmDisp(0, R_R10, @as(i32, a1v) * 16);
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
                    cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(0x29); cb.modrmDisp(0, R_R10, @as(i32, dv) * 16);
                    if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) {
                        cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0);
                    }
                    // vals[dst] = VREG_INLINE_BIT | (fs.cur_vreg_base + dv)
                    cb.loadR64(R_RAX, R_FS, sx.OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT); cb.rexOpt(1, R_R9, 0, R_RAX, true); cb.b(0x09);
                    cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7)); // or rax, r9
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), exp_tag);
                    }
                    return false;
                } else if (base_op == rt_mod.vec_math.VEC_OP_VEC3F and ins.b >= 3 and dv != NO_REG8) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.loadR64(R_R10, R_FS, sx.OFF_FS_VREGS);
                    inline for (0..3) |lane| {
                        cb.loadR32(R_RAX, R_VALS, da + @as(i32, lane) * 8);
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                        cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                        cb.b(0x7B); cb.b(0x05); // jnp +5
                        cb.movImm32z(R_RAX, types.CANON_NAN_F32); cb.storeR32(R_R10, @as(i32, dv) * 16 + @as(i32, lane) * 4, R_RAX);
                    }
                    cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0); cb.loadR64(R_RAX, R_FS, sx.OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT); cb.rexOpt(1, R_R9, 0, R_RAX, true); cb.b(0x09); cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7)); cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec3f));
                    }
                    return false;
                } else if (base_op == rt_mod.vec_math.VEC_OP_VEC4F and ins.b >= 4 and dv != NO_REG8) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 3), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.loadR64(R_R10, R_FS, sx.OFF_FS_VREGS);
                    inline for (0..4) |lane| {
                        cb.loadR32(R_RAX, R_VALS, da + @as(i32, lane) * 8);
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                        cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                        cb.b(0x7B); cb.b(0x05); // jnp +5
                        cb.movImm32z(R_RAX, types.CANON_NAN_F32); cb.storeR32(R_R10, @as(i32, dv) * 16 + @as(i32, lane) * 4, R_RAX);
                    }
                    cb.loadR64(R_RAX, R_FS, sx.OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT); cb.rexOpt(1, R_R9, 0, R_RAX, true); cb.b(0x09); cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7)); cb.storeR64(R_VALS, ddst, R_RAX);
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
                            c.loadR64(R_RAX, R_FS, sx.OFF_FS_CUR_VREG_BASE);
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
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.mat4f)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg); cb.loadR64(R_R10, R_FS, sx.OFF_FS_VREGS);
                        Sse.loadPs(cb, 4, R_R10, @as(i32, a1v) * 16);
                        Sse.matColMulVec(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16);
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .vec4f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_MAT4_MUL and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        (@as(u16, dv) + 4 <= a0v or dv >= @as(u16, a0v) + 4) and
                        (@as(u16, dv) + 4 <= a1v or dv >= @as(u16, a1v) + 4))
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.mat4f)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.mat4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg); cb.loadR64(R_R10, R_FS, sx.OFF_FS_VREGS);
                        inline for (0..4) |col| {
                            Sse.loadPs(cb, 4, R_R10, @as(i32, a1v) * 16 + @as(i32, col) * 16);
                            Sse.matColMulVec(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16 + @as(i32, col) * 16);
                        }
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .mat4f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        dv != a0v and dv != a1v)
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.quatf)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec3f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg); cb.loadR64(R_R10, R_FS, sx.OFF_FS_VREGS);
                        Sse.loadPs(cb, 4, R_R10, @as(i32, a0v) * 16); // xmm4 = q
                        Sse.loadPs(cb, 5, R_R10, @as(i32, a1v) * 16); // xmm5 = v
                        // q x v -> xmm0
                        cb.ssePsRR(0x28, 0, 4); cb.shufPsRR(0, 0, 0xC9); cb.ssePsRR(0x28, 1, 5); cb.shufPsRR(1, 1, 0xD2); cb.ssePsRR(0x59, 0, 1); cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xD2);
                        cb.ssePsRR(0x28, 3, 5); cb.shufPsRR(3, 3, 0xC9); cb.ssePsRR(0x59, 2, 3); cb.ssePsRR(0x5C, 0, 2);
                        // t = (q x v) * 2.0, saved to dst slot
                        cb.movImm32z(R_RAX, 0x4000_0000); // 2.0f
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xD8); // movd xmm3, eax
                        cb.shufPsRR(3, 3, 0x00); cb.ssePsRR(0x59, 0, 3);
                        Sse.storePs(cb, R_R10, @as(i32, dv) * 16, 0);
                        // q x t -> xmm0 (xmm3 = t)
                        cb.ssePsRR(0x28, 3, 0); cb.ssePsRR(0x28, 0, 4); cb.shufPsRR(0, 0, 0xC9); cb.ssePsRR(0x28, 1, 3); cb.shufPsRR(1, 1, 0xD2); cb.ssePsRR(0x59, 0, 1); cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xD2);
                        cb.ssePsRR(0x28, 1, 3); cb.shufPsRR(1, 1, 0xC9); cb.ssePsRR(0x59, 2, 1); cb.ssePsRR(0x5C, 0, 2);
                        // r = (v + t * q.w) + (q x t)
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xFF); cb.ssePsRR(0x59, 3, 2); cb.ssePsRR(0x58, 5, 3); cb.ssePsRR(0x58, 0, 5);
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
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec3f)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.quatf));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.vec3f)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg); cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg); cb.testMem64Imm32(R_VALS, da + 20, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, sx.OFF_FS_VREGS); const tb: i32 = @as(i32, a0v) * 16; const qb: i32 = @as(i32, a1v) * 16; const sb: i32 = @as(i32, a2v) * 16; const db_v: i32 = @as(i32, dv) * 16;
                        // xmm4 = q, xmm5 = q + q (x2, y2, z2, w2)
                        Sse.loadPs(cb, 4, R_R10, qb);
                        cb.ssePsRR(0x28, 5, 4); cb.ssePsRR(0x58, 5, 4);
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
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.loadR32(R_RAX, R_VALS, da); cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); cb.b(0x7B); cb.b(0x05);
                cb.movImm32z(R_RAX, types.CANON_NAN_F32); cb.movR32R32(R_R9, R_RAX); cb.loadR32(R_RAX, R_VALS, da + 8); cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); cb.b(0x7B); cb.b(0x05);
                cb.movImm32z(R_RAX, types.CANON_NAN_F32); cb.storeR32(R_VALS, ddst, R_R9); cb.storeR32(R_VALS, ddst + 4, R_RAX); cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                return false;
            }
            if (vkind == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b >= 2 and
                (base_op == rt_mod.vec_math.VEC_OP_ADD or base_op == rt_mod.vec_math.VEC_OP_SUB or base_op == rt_mod.vec_math.VEC_OP_MUL))
            {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                // movq xmm0, [r13 + da]; movq xmm1, [r13 + da + 8]
                cb.b(0xF3); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(0, R_VALS, da); cb.b(0xF3); cb.rexOpt(0, 1, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(1, R_VALS, da + 8);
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
                cb.b(0x66); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0xD6); cb.modrmDisp(0, R_VALS, ddst); cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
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
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.vec3f)); const sc1 = cb.jccRel32(CC_B); cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f)); const sc2 = cb.jccRel32(CC_A);
                // Wide vector: must be inline vreg handle, else cold exit.
                cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_mov_vreg); cb.loadR64(R_R10, R_FS, sx.OFF_FS_VREGS); cb.loadR64(R_CL_SCRATCH, R_FS, sx.OFF_FS_CUR_VREG_BASE);
                cb.loadR64(R_R11, R_VALS, da);
                cb.b(0x49); cb.b(0xD1); cb.b(0xE3); // shl r11, 1
                cb.b(0x49); cb.b(0xD1); cb.b(0xEB); // shr r11, 1
                cb.b(0x49); cb.b(0x29); cb.b(0xCB); // sub r11, rcx
                cb.b(0x49); cb.b(0xC1); cb.b(0xE3); cb.b(0x04); // shl r11, 4
                cb.b(0x4D); cb.b(0x01); cb.b(0xD3); // add r11, r10
                cb.rexOpt(0, 0, 0, R_R11, false); cb.b(0x0F); cb.b(0x28); cb.modrmDisp(0, R_R11, 0); cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(0x29); cb.modrmDisp(0, R_R10, @as(i32, dv) * 16);
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f)); const not_mat4 = cb.jccRel32(CC_NE);
                inline for (1..4) |k| {
                    cb.rexOpt(0, 0, 0, R_R11, false); cb.b(0x0F); cb.b(0x28); cb.modrmDisp(0, R_R11, @as(i32, k) * 16); cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(0x29); cb.modrmDisp(0, R_R10, @as(i32, dv) * 16 + @as(i32, k) * 16);
                }
                cb.patchRel32Here(not_mat4);
                if (dv != 0) cb.aluR64Imm(0, R_CL_SCRATCH, dv);
                cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT); cb.rexOpt(1, R_R9, 0, R_CL_SCRATCH, true); cb.b(0x09); cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_CL_SCRATCH & 7));
                cb.storeR64(R_VALS, ddst, R_CL_SCRATCH); cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX); const done_wide = cb.jmpRel32(); cb.patchRel32Here(sc1); cb.patchRel32Here(sc2);
                cb.loadR64(R_R9, R_VALS, da); cb.storeR64(R_VALS, ddst, R_R9); cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX); cb.patchRel32Here(done_wide);
                return false;
            }
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a)); cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.vec3f)); const non_w1 = cb.jccRel32(CC_B); cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f)); const non_w2 = cb.jccRel32(CC_A);
            cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_mov_vreg); cb.patchRel32Here(non_w1); cb.patchRel32Here(non_w2);
            cb.loadR64(R_R9, R_VALS, da); cb.storeR64(R_VALS, ddst, R_R9); cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
            return false;
        },
        regtypes.OP_ARRAY_GET_IC => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8; const sb: i32 = @as(i32, s16.b) * 8; const sdst: i32 = @as(i32, s16.dst) * 8; cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ti_ok = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(ti_ok);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a)); cb.loadR64(R_R10, R_VALS, sa); cb.loadR32(R_R11, R_VALS, sb);
            const g_ret_po = cb.leaRipRel(R_R9);
            cb.storeR64(R_FS, sx.OFF_FS_STENCIL_RET, R_R9); cb.jmpRel32Off(cb.thunk_arr_span_get); cb.patchRel32Here(g_ret_po); cb.testR32R32(R_R11, R_R11); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.storeR64(R_VALS, sdst, R_RAX); cb.storeU8(R_TAGS, @intCast(s16.dst), R_R10);
            return false;
        },
        regtypes.OP_ARRAY_SET_IC => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8; const sb: i32 = @as(i32, s16.b) * 8; const sdst: i32 = @as(i32, s16.dst) * 8; cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ti_ok = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(ti_ok);
            const s_ret_po = cb.leaRipRel(R_RAX);
            cb.storeR64(R_FS, sx.OFF_FS_STENCIL_RET, R_RAX);
            // Pack r11 = idx:u32 | (val_tag:u8 << 32) | (container_tag:u8 << 40)
            cb.loadU8z(R_R10, R_TAGS, @intCast(s16.a)); cb.shlR64Imm8(R_R10, 40); cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst)); cb.shlR64Imm8(R_RAX, 32); cb.orR64R64(R_R10, R_RAX); cb.loadR32(R_R11, R_VALS, sb); cb.orR64R64(R_R11, R_R10);
            cb.loadR64(R_R10, R_VALS, sa); cb.loadR64(R_RAX, R_VALS, sdst); cb.jmpRel32Off(cb.thunk_arr_span_set); cb.patchRel32Here(s_ret_po); cb.testR32R32(R_R11, R_R11);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            return false;
        },
        @intFromEnum(Op.array_push) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge); cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.cmpMem32Imm32(R_R10, sx.OFF_OBJ_AUX_U32_2, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_RAX, R_R10, sx.OFF_OBJ_AUX_U64);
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
            cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.cmpR64Mem(R_R9, R_R10, sx.OFF_OBJ_EDGES_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
            const pref_null = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.ref)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_RAX, R_VALS, db); cb.testR64R64(R_RAX, R_RAX);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            // Generational barrier: allow only young parent or already-remembered old parent.
            cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young)); const pref_ok = cb.jccRel32(CC_E); cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_IN_REM_SET, 0);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge); const pref_store = cb.jmpRel32(); cb.patchRel32Here(pref_null); cb.xorR32R32(R_RAX, R_RAX); cb.patchRel32Here(pref_ok); cb.patchRel32Here(pref_store);
            cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.storeIdxR64(R_R11, R_R9, R_RAX); const pd_pref = cb.jmpRel32();
            // f64 push
            cb.patchRel32Here(pk_f64); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f64)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.shlR64Imm8(R_R11, 3); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR64(R_RAX, R_VALS, db); cb.canonF64RaxToMem(R_R11, R_R9); const pd_f64 = cb.jmpRel32();
            // f32 push
            cb.patchRel32Here(pk_f32); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.shlR64Imm8(R_R11, 2); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR32(R_RAX, R_VALS, db); cb.canonF32EaxToMem(R_R11, R_R9); const pd_f32 = cb.jmpRel32();
            // u32 push
            cb.patchRel32Here(pk_u32); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.u32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.shlR64Imm8(R_R11, 2); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR32(R_RAX, R_VALS, db); cb.storeIdxR32(R_R11, R_R9, R_RAX); const pd_u32 = cb.jmpRel32();
            // u8 push
            cb.patchRel32Here(pk_u8); cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); const pu8_ok = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(pu8_ok); cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge); cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR32(R_RAX, R_VALS, db); cb.storeIdxU8(R_R11, R_R9, R_RAX); const pd_u8 = cb.jmpRel32();
            // bool push
            cb.patchRel32Here(pk_bool); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.bool)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR64(R_RAX, R_VALS, db); cb.testR64R64(R_RAX, R_RAX); cb.setccR8(0x95, R_RAX); cb.andR32Imm32(R_RAX, 1); cb.storeIdxU8(R_R11, R_R9, R_RAX); const pd_bool = cb.jmpRel32();
            // i32 push
            cb.patchRel32Here(pk_i32); cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.i32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.shlR64Imm8(R_R11, 2); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR32(R_RAX, R_VALS, db); cb.storeIdxR32(R_R11, R_R9, R_RAX); cb.patchRel32Here(pd_pref); cb.patchRel32Here(pd_f64); cb.patchRel32Here(pd_f32); cb.patchRel32Here(pd_u32);
            cb.patchRel32Here(pd_u8); cb.patchRel32Here(pd_bool); cb.aluR32Imm(0, R_R9, 1); cb.storeR32(R_R10, sx.OFF_OBJ_AUX_U32, R_R9); cb.storeR64(R_VALS, ddst, R_R9); cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            return false;
        },
        @intFromEnum(Op.array_pop) => {
            try emitArrayPopInline(cb, alloc, func, ins.a, ins.dst, pc, bs, bc_cost);
            return false;
        },
        @intFromEnum(Op.array_new) => {
            return try emitArrayNewInline(cb, alloc, func, ins.b, ins.imm32, ins.dst, pc, bs, bc_cost);
        },
        @intFromEnum(Op.field_get), @intFromEnum(Op.field_set) => {
            const is_set = (opc == @intFromEnum(Op.field_set));
            const miss_slot: IslandSlot = if (is_set) .field_set_miss else .field_get_miss;
            const fidx: usize = ins.b;
            // Multi-cluster layout-isomorphic CompactObj8 + full GcObject (.class_instance) inline fast path!
            const ClusterSig = struct { word_offset: u16, is_edge: u8, tag_byte: u8 };
            const Cluster = struct { sig: ClusterSig = .{ .word_offset = 0, .is_edge = 0, .tag_byte = 0 }, tids: [16]u32 = @splat(0), cnt: usize = 0 };
            var clusters: [3]Cluster = .{ .{}, .{}, .{} };
            var cluster_len: usize = 0;
            for (mod.compact_descs) |*d| {
                if (!d.eligible or fidx >= d.fields.len) continue;
                const fm = d.fields[fidx];
                if (is_set and fm.is_edge == 0 and fm.static_tag == .@"undefined") continue;
                const sig = ClusterSig{
                    .word_offset = fm.word_offset,
                    .is_edge = fm.is_edge,
                    .tag_byte = @intFromEnum(fm.static_tag),
                };
                var placed = false;
                for (0..cluster_len) |ci| {
                    if (clusters[ci].sig.word_offset == sig.word_offset and
                        clusters[ci].sig.is_edge == sig.is_edge and
                        clusters[ci].sig.tag_byte == sig.tag_byte)
                    {
                        if (clusters[ci].cnt < 16) {
                            clusters[ci].tids[clusters[ci].cnt] = @as(u32, d.type_id16) | (@as(u32, d.shape) << 24);
                            clusters[ci].cnt += 1;
                        }
                        placed = true;
                        break;
                    }
                }
                if (!placed and cluster_len < 3) {
                    clusters[cluster_len].sig = sig;
                    clusters[cluster_len].tids[0] = @as(u32, d.type_id16) | (@as(u32, d.shape) << 24);
                    clusters[cluster_len].cnt = 1;
                    cluster_len += 1;
                }
            }
            try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, miss_slot); cb.loadR64(R_R10, R_VALS, da); cb.testR64R64(R_R10, R_R10); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, miss_slot);
            if (cluster_len > 0) {
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000); const is_non_compact = cb.jccRel32(CC_B); cb.loadR32(R_RAX, R_R10, 0); cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                var cluster_done: [3]u32 = undefined;
                for (0..cluster_len) |ci| {
                    const cl = clusters[ci];
                    var hits: [16]u32 = undefined;
                    for (0..cl.cnt) |ti| {
                        cb.aluR32Imm(7, R_RAX, @bitCast(cl.tids[ti]));
                        hits[ti] = cb.jccRel32(CC_E);
                    }
                    const next_cl = cb.jmpRel32();
                    for (0..cl.cnt) |ti| cb.patchRel32Here(hits[ti]);
                    const woff_disp: i32 = @as(i32, cl.sig.word_offset) * 8;
                    if (!is_set) {
                        cb.loadR64(R_RAX, R_R10, woff_disp); cb.storeR64(R_VALS, ddst, R_RAX);
                        if (cl.sig.is_edge != 0) {
                            cb.movImm32z(R_R9, cl.sig.tag_byte); cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
                            cb.testR64R64(R_RAX, R_RAX); cb.cmovccR32R32(0x44, R_R9, R_R11); cb.storeU8(R_TAGS, @intCast(ins.dst), R_R9);
                        } else {
                            cb.storeImm8(R_TAGS, @intCast(ins.dst), cl.sig.tag_byte);
                        }
                    } else if (cl.sig.is_edge != 0) {
                        cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
                        const is_n = cb.jccRel32(CC_E); cb.aluR32Imm(7, R_RAX, cl.sig.tag_byte); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, miss_slot);
                        cb.loadR64(R_R11, R_VALS, ddst); cb.testMem8Imm8(R_R10, 2, 0x01); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
                        const have_c = cb.jmpRel32(); cb.patchRel32Here(is_n); cb.xorR32R32(R_R11, R_R11); cb.patchRel32Here(have_c); cb.storeR64(R_R10, woff_disp, R_R11);
                    } else {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.dst), cl.sig.tag_byte); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, miss_slot);
                        if (cl.sig.tag_byte == @intFromEnum(ValTag.f64)) {
                            cb.sseSdMem(0x10, 0, R_VALS, ddst); cb.ucomisdRR(0, 0); const nn = cb.jccRel32(0x8B); cb.movImm64(R_RAX, types.CANON_NAN_F64); const nd = cb.jmpRel32(); cb.patchRel32Here(nn); cb.loadR64(R_RAX, R_VALS, ddst);
                            cb.patchRel32Here(nd);
                        } else if (cl.sig.tag_byte == @intFromEnum(ValTag.f32)) {
                            cb.sseSsMem(0x10, 0, R_VALS, ddst); cb.ucomissRR(0, 0); const nn = cb.jccRel32(0x8B); cb.movImm32z(R_RAX, types.CANON_NAN_F32); const nd = cb.jmpRel32(); cb.patchRel32Here(nn); cb.loadR32(R_RAX, R_VALS, ddst);
                            cb.patchRel32Here(nd);
                        } else if (cl.sig.tag_byte == @intFromEnum(ValTag.i32) or cl.sig.tag_byte == @intFromEnum(ValTag.u32)) {
                            cb.loadR32(R_RAX, R_VALS, ddst);
                        } else {
                            cb.loadR64(R_RAX, R_VALS, ddst);
                        }
                        cb.storeR64(R_R10, woff_disp, R_RAX);
                    }
                    cluster_done[ci] = cb.jmpRel32();
                    cb.patchRel32Here(next_cl);
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, miss_slot); cb.patchRel32Here(is_non_compact);
                if (!is_set) {
                    try emitGcObjFieldGet(cb, alloc, func, ins.dst, fidx, pc, bs, bc_cost);
                } else {
                    try emitGcObjFieldSet(cb, alloc, ins.dst, fidx, pc, bs, bc_cost);
                }
                for (0..cluster_len) |ci| cb.patchRel32Here(cluster_done[ci]);
                return false;
            }
            // No CompactObj8 matches at this field index -> pure full GcObject inline path!
            if (!is_set) {
                try emitGcObjFieldGet(cb, alloc, func, ins.dst, fidx, pc, bs, bc_cost);
            } else {
                try emitGcObjFieldSet(cb, alloc, ins.dst, fidx, pc, bs, bc_cost);
            }
            return false;
        },
        else => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
    }
}
