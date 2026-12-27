// SPDX-License-Identifier: MIT
//! AArch64 Stencil 2.0 `Inst8` lowering, block jump emission, and module compiler.

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const predecode = @import("predecode.zig");
const regtypes = @import("predecode-regtypes.zig");
const types = @import("types.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const arm = @import("stencil-arm64.zig");

const Inst8 = predecode.Inst8;
const ValTag = types.ValTag;
const Op = types.Op;
const LoopFrameState = dispatch_fast.LoopFrameState;
const Arm64Buf = arm.Arm64Buf;
const EncodeError = arm.EncodeError;
const ForwardFixup = arm.ForwardFixup;
const Cond = arm.Cond;
const IslandSlot = arm.IslandSlot;
const StencilCache = arm.StencilCache;
const StencilSlab = arm.StencilSlab;
const StencilFnEntry = arm.StencilFnEntry;
const ISLAND_BYTES = arm.ISLAND_BYTES;
const DEFAULT_SLAB_BYTES = arm.DEFAULT_SLAB_BYTES;
const STENCIL_ARM64_SUPPORTED = arm.STENCIL_ARM64_SUPPORTED;
const TAIL_PARAM_IP = arm.TAIL_PARAM_IP;
const TAIL_PARAM_VALS = arm.TAIL_PARAM_VALS;
const TAIL_PARAM_TAGS = arm.TAIL_PARAM_TAGS;
const TAIL_PARAM_FUEL = arm.TAIL_PARAM_FUEL;
const TAIL_PARAM_FS = arm.TAIL_PARAM_FS;
const REG_XZR_OR_SP = arm.REG_XZR_OR_SP;
const SCRATCH_IP0 = arm.SCRATCH_IP0;
const SCRATCH_IP1 = arm.SCRATCH_IP1;
const V_SCRATCH_0 = arm.V_SCRATCH_0;
const V_SCRATCH_1 = arm.V_SCRATCH_1;
const V_SCRATCH_2 = arm.V_SCRATCH_2;
const populateIslandArm64 = arm.populateIslandArm64;

pub const Arm64FsOffsets = struct {
    ops_base: u32,
    phys_ops: u32,
    phys_limit: u32,
    blk_start: u32,
    blk_cost: u32,
    deopt_tgt_pc: u32,
    fuel_enabled: u32,
    stencil_interrupt_armed: u32 = 0,
};

pub fn loopFrameOffsets() Arm64FsOffsets {
    return .{
        .ops_base = @intCast(@offsetOf(LoopFrameState, "ops_base")),
        .phys_ops = @intCast(@offsetOf(LoopFrameState, "phys_ops")),
        .phys_limit = @intCast(@offsetOf(LoopFrameState, "phys_limit")),
        .blk_start = @intCast(@offsetOf(LoopFrameState, "blk_start")),
        .blk_cost = @intCast(@offsetOf(LoopFrameState, "blk_cost")),
        .deopt_tgt_pc = @intCast(@offsetOf(LoopFrameState, "deopt_tgt_pc")),
        .fuel_enabled = @intCast(@offsetOf(LoopFrameState, "fuel_enabled")),
        .stencil_interrupt_armed = @intCast(@offsetOf(LoopFrameState, "stencil_interrupt_armed")),
    };
}

pub fn emitLoadVals64(ab: *Arm64Buf, rt: u5, reg_idx: u16) EncodeError!void {
    const off: u32 = @as(u32, reg_idx) * 8;
    if ((off & 7) == 0 and (off >> 3) <= 0x0FFF) {
        try ab.ldr64(rt, TAIL_PARAM_VALS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.ldr64Reg(rt, TAIL_PARAM_VALS, SCRATCH_IP0, false);
    }
}

pub fn emitLoadVals32(ab: *Arm64Buf, rt: u5, reg_idx: u16) EncodeError!void {
    const off: u32 = @as(u32, reg_idx) * 8;
    if ((off & 3) == 0 and (off >> 2) <= 0x0FFF) {
        try ab.ldr32(rt, TAIL_PARAM_VALS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.addReg(true, SCRATCH_IP0, TAIL_PARAM_VALS, SCRATCH_IP0, .lsl, 0);
        try ab.ldr32(rt, SCRATCH_IP0, 0);
    }
}

pub fn emitStoreVals64(ab: *Arm64Buf, rt: u5, reg_idx: u16) EncodeError!void {
    const off: u32 = @as(u32, reg_idx) * 8;
    if ((off & 7) == 0 and (off >> 3) <= 0x0FFF) {
        try ab.str64(rt, TAIL_PARAM_VALS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.str64Reg(rt, TAIL_PARAM_VALS, SCRATCH_IP0, false);
    }
}

pub fn emitStoreVals32ZeroExt(ab: *Arm64Buf, rt: u5, reg_idx: u16) EncodeError!void {
    ab.movReg(false, rt, rt); // zero-extend 32-bit result into 64-bit X register
    try emitStoreVals64(ab, rt, reg_idx);
}

pub fn emitStoreTag(ab: *Arm64Buf, reg_idx: u16, tag: ValTag) EncodeError!void {
    const off: u32 = @as(u32, reg_idx);
    ab.movImm32(SCRATCH_IP1, @intFromEnum(tag));
    if (off <= 0x0FFF) {
        try ab.strb(SCRATCH_IP1, TAIL_PARAM_TAGS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.addReg(true, SCRATCH_IP0, TAIL_PARAM_TAGS, SCRATCH_IP0, .lsl, 0);
        try ab.strb(SCRATCH_IP1, SCRATCH_IP0, 0);
    }
}

pub fn emitIslandExit(
    ab: *Arm64Buf,
    fs_off: Arm64FsOffsets,
    slab_base_addr: u64,
    bc_pc: usize,
    blk_start: u16,
    blk_cost: u16,
    slot: IslandSlot,
) EncodeError!void {
    ab.movImm32(9, blk_start);
    ab.movImm32(10, blk_cost);
    try ab.str64(9, TAIL_PARAM_FS, fs_off.blk_start);
    try ab.str64(10, TAIL_PARAM_FS, fs_off.blk_cost);
    try ab.ldr64(TAIL_PARAM_IP, TAIL_PARAM_FS, fs_off.ops_base);
    const ip_disp: u32 = @intCast(bc_pc * @sizeOf(Inst8));
    if (ip_disp != 0) {
        if (ip_disp <= 0x0FFF) {
            ab.addImm(true, TAIL_PARAM_IP, TAIL_PARAM_IP, @intCast(ip_disp), false);
        } else {
            ab.movImm32(9, ip_disp);
            ab.addReg(true, TAIL_PARAM_IP, TAIL_PARAM_IP, 9, .lsl, 0);
        }
    }
    const island_addr = slab_base_addr + @as(u64, @intFromEnum(slot)) * 16;
    ab.movImm64(SCRATCH_IP0, island_addr);
    ab.br(SCRATCH_IP0);
}

pub fn emitStrPhysOff(ab: *Arm64Buf, rt: u5, off: u32) EncodeError!void {
    if ((off & 7) == 0 and (off >> 3) <= 0x0FFF) {
        try ab.str64(rt, TAIL_PARAM_FS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.str64Reg(rt, TAIL_PARAM_FS, SCRATCH_IP0, false);
    }
}

pub fn emitLdrPhysOff(ab: *Arm64Buf, rt: u5, off: u32) EncodeError!void {
    if ((off & 7) == 0 and (off >> 3) <= 0x0FFF) {
        try ab.ldr64(rt, TAIL_PARAM_FS, off);
    } else {
        ab.movImm32(SCRATCH_IP0, off);
        ab.ldr64Reg(rt, TAIL_PARAM_FS, SCRATCH_IP0, false);
    }
}

/// Lowers one `Inst8` into `ab` using strict IEEE-754 encodings (zero FMA, zero `x18`).
/// Returns `true` if the instruction terminated the block (branch or trampoline exit).
pub fn lowerInst8Arm64(
    ab: *Arm64Buf,
    fs_off: Arm64FsOffsets,
    slab_base_addr: u64,
    bc_pc: usize,
    blk_start: u16,
    blk_cost: u16,
    ins: Inst8,
) EncodeError!bool {
    @setFloatMode(.strict);
    switch (ins.op) {
        @intFromEnum(Op.nop) => return false,
        @intFromEnum(Op.fuel) => {
            if (fs_off.stencil_interrupt_armed != 0) {
                if (fs_off.stencil_interrupt_armed <= 0x0FFF) {
                    try ab.ldrb(9, TAIL_PARAM_FS, fs_off.stencil_interrupt_armed);
                } else {
                    ab.movImm32(SCRATCH_IP0, fs_off.stencil_interrupt_armed);
                    ab.addReg(true, SCRATCH_IP0, TAIL_PARAM_FS, SCRATCH_IP0, .lsl, 0);
                    try ab.ldrb(9, SCRATCH_IP0, 0);
                }
                const no_intr = ab.emitCbzForward(false, 9);
                ab.movImm32(11, @intCast(bc_pc));
                try emitStrPhysOff(ab, 11, fs_off.deopt_tgt_pc);
                try emitIslandExit(ab, fs_off, slab_base_addr, bc_pc, blk_start, blk_cost, .deopt_tgt);
                try ab.patchHere(no_intr);
            }
            if (fs_off.fuel_enabled <= 0x0FFF) {
                try ab.ldrb(9, TAIL_PARAM_FS, fs_off.fuel_enabled);
            } else {
                ab.movImm32(SCRATCH_IP0, fs_off.fuel_enabled);
                ab.addReg(true, SCRATCH_IP0, TAIL_PARAM_FS, SCRATCH_IP0, .lsl, 0);
                try ab.ldrb(9, SCRATCH_IP0, 0);
            }
            const skip_fuel = ab.emitCbzForward(false, 9);
            const enough = ab.emitCbnzForward(true, TAIL_PARAM_FUEL);
            try emitIslandExit(ab, fs_off, slab_base_addr, bc_pc, blk_start, blk_cost, .trap_fuel);
            try ab.patchHere(enough);
            ab.subImm(true, TAIL_PARAM_FUEL, TAIL_PARAM_FUEL, 1, false);
            try ab.patchHere(skip_fuel);
            return false;
        },
        regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_BOOL_SS, regtypes.OP_CONST_F32_SS => {
            ab.movImm32(9, @bitCast(ins.imm32));
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        @intFromEnum(Op.const_i32) => {
            ab.movImm32(9, @bitCast(ins.imm32));
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .i32);
            return false;
        },
        @intFromEnum(Op.const_u32) => {
            ab.movImm32(9, @bitCast(ins.imm32));
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .u32);
            return false;
        },
        @intFromEnum(Op.const_bool) => {
            ab.movImm32(9, if (ins.imm32 != 0) 1 else 0);
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .bool);
            return false;
        },
        @intFromEnum(Op.const_f32) => {
            ab.movImm32(9, @bitCast(ins.imm32));
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .f32);
            return false;
        },
        @intFromEnum(Op.const_undef) => {
            ab.movz(true, 9, 0, 0);
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .@"undefined");
            return false;
        },
        @intFromEnum(Op.const_null) => {
            ab.movz(true, 9, 0, 0);
            try emitStoreVals64(ab, 9, ins.dst);
            try emitStoreTag(ab, ins.dst, .@"null");
            return false;
        },
        regtypes.OP_MOV_SS => {
            try emitLoadVals64(ab, 9, ins.a);
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS,
        regtypes.OP_BIT_AND_I32_SS, regtypes.OP_BIT_OR_I32_SS, regtypes.OP_BIT_XOR_I32_SS,
        => {
            try emitLoadVals32(ab, 9, ins.a);
            try emitLoadVals32(ab, 10, ins.b);
            switch (ins.op) {
                regtypes.OP_ADD_I32_SS => ab.addReg(false, 9, 9, 10, .lsl, 0),
                regtypes.OP_SUB_I32_SS => ab.subReg(false, 9, 9, 10, .lsl, 0),
                regtypes.OP_MUL_I32_SS => ab.mul(false, 9, 9, 10),
                regtypes.OP_BIT_AND_I32_SS => ab.andReg(false, 9, 9, 10, .lsl, 0),
                regtypes.OP_BIT_OR_I32_SS => ab.orrReg(false, 9, 9, 10, .lsl, 0),
                regtypes.OP_BIT_XOR_I32_SS => ab.eorReg(false, 9, 9, 10, .lsl, 0),
                else => unreachable,
            }
            try emitStoreVals32ZeroExt(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_NEG_I32_SS => {
            try emitLoadVals32(ab, 10, ins.a);
            ab.subReg(false, 9, REG_XZR_OR_SP, 10, .lsl, 0);
            try emitStoreVals32ZeroExt(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS, regtypes.OP_MUL_I32_IMM_SS => {
            try emitLoadVals32(ab, 9, ins.a);
            ab.movImm32(10, @bitCast(ins.imm32));
            if (ins.op == regtypes.OP_ADD_I32_IMM_SS) {
                ab.addReg(false, 9, 9, 10, .lsl, 0);
            } else if (ins.op == regtypes.OP_SUB_I32_IMM_SS) {
                if (ins.b != 0) ab.subReg(false, 9, 10, 9, .lsl, 0) else ab.subReg(false, 9, 9, 10, .lsl, 0);
            } else {
                ab.mul(false, 9, 9, 10);
            }
            try emitStoreVals32ZeroExt(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_BOOL_NOT_SS => {
            try emitLoadVals64(ab, 9, ins.a);
            ab.cmpImm(true, 9, 0, false);
            ab.cset(false, 9, .eq);
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
            try emitLoadVals32(ab, 9, ins.a);
            try emitLoadVals32(ab, 10, ins.b);
            ab.cmpReg(false, 9, 10, .lsl, 0);
            const cond: Cond = switch (ins.op) {
                regtypes.OP_LT_I32_SS => .lt,
                regtypes.OP_LE_I32_SS => .le,
                regtypes.OP_GT_I32_SS => .gt,
                else => .ge,
            };
            ab.cset(false, 9, cond);
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS => {
            try emitLoadVals64(ab, 9, ins.a);
            try emitLoadVals64(ab, 10, ins.b);
            ab.fmovGprToFp(true, V_SCRATCH_0, 9);
            ab.fmovGprToFp(true, V_SCRATCH_1, 10);
            switch (ins.op) {
                regtypes.OP_ADD_F64_SS => ab.faddScalar(true, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                regtypes.OP_SUB_F64_SS => ab.fsubScalar(true, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                regtypes.OP_MUL_F64_SS => ab.fmulScalar(true, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                else => ab.fdivScalar(true, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
            }
            ab.emitCanonNanScalar(true, V_SCRATCH_0, 9, V_SCRATCH_2);
            ab.fmovFpToGpr(true, 9, V_SCRATCH_0);
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_NEG_F64_SS => {
            try emitLoadVals64(ab, 9, ins.a);
            ab.movImm64(10, 0x8000_0000_0000_0000);
            ab.eorReg(true, 9, 9, 10, .lsl, 0);
            ab.fmovGprToFp(true, V_SCRATCH_0, 9);
            ab.emitCanonNanScalar(true, V_SCRATCH_0, 10, V_SCRATCH_2);
            ab.fmovFpToGpr(true, 9, V_SCRATCH_0);
            try emitStoreVals64(ab, 9, ins.dst);
            return false;
        },
        regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS => {
            try emitLoadVals32(ab, 9, ins.a);
            try emitLoadVals32(ab, 10, ins.b);
            ab.fmovGprToFp(false, V_SCRATCH_0, 9);
            ab.fmovGprToFp(false, V_SCRATCH_1, 10);
            switch (ins.op) {
                regtypes.OP_ADD_F32_SS => ab.faddScalar(false, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                regtypes.OP_SUB_F32_SS => ab.fsubScalar(false, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                regtypes.OP_MUL_F32_SS => ab.fmulScalar(false, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
                else => ab.fdivScalar(false, V_SCRATCH_0, V_SCRATCH_0, V_SCRATCH_1),
            }
            ab.emitCanonNanScalar(false, V_SCRATCH_0, 9, V_SCRATCH_2);
            ab.fmovFpToGpr(false, 9, V_SCRATCH_0);
            try emitStoreVals32ZeroExt(ab, 9, ins.dst);
            return false;
        },
        else => {
            try emitIslandExit(ab, fs_off, slab_base_addr, bc_pc, blk_start, blk_cost, .dispatch_bridge);
            return true;
        },
    }
}

pub fn emitArm64BlockPcJump(
    ab: *Arm64Buf,
    fs_off: Arm64FsOffsets,
    slab_base_addr: u64,
    bc_pc: usize,
    blk_start: u16,
    blk_cost: u16,
    tgt_pc: usize,
    tgt_cost: u16,
    fixups: *std.ArrayList(Arm64BranchFix),
    alloc: std.mem.Allocator,
) !void {
    try emitLdrPhysOff(ab, 9, fs_off.phys_ops);
    ab.movImm32(10, blk_cost);
    ab.addReg(true, 9, 9, 10, .lsl, 0);
    try emitStrPhysOff(ab, 9, fs_off.phys_ops);
    ab.movImm32(10, tgt_cost);
    ab.addReg(true, 9, 9, 10, .lsl, 0);
    try emitLdrPhysOff(ab, 10, fs_off.phys_limit);
    ab.cmpReg(true, 9, 10, .lsl, 0);
    const ok = ab.emitBCondForward(.ls);
    ab.movImm32(11, @intCast(tgt_pc));
    try emitStrPhysOff(ab, 11, fs_off.deopt_tgt_pc);
    try emitIslandExit(ab, fs_off, slab_base_addr, bc_pc, blk_start, blk_cost, .deopt_tgt);
    try ab.patchHere(ok);
    const fj = ab.emitBForward();
    try fixups.append(alloc, .{ .fix = fj, .tgt_pc = @intCast(tgt_pc) });
}

pub const Arm64BranchFix = struct { fix: ForwardFixup, tgt_pc: u32 };

/// Pure buffer emitter for one verified function (`ops`/`blocks` from `predecode`).
/// Returns bytes emitted on success, or `null` when `buf` overflows (so callers can retry with a larger slab).
pub fn emitFunctionArm64(
    alloc: std.mem.Allocator,
    buf: []u8,
    cursor: usize,
    fs_off: Arm64FsOffsets,
    slab_base_addr: u64,
    ops: []const Inst8,
    blocks: []const predecode.BlockMeta,
    fn_offs: []u64,
    fixups: *std.ArrayList(Arm64BranchFix),
) !?usize {
    if (ops.len == 0 or blocks.len != ops.len or fn_offs.len != ops.len) return error.InvalidInput;
    var ab = Arm64Buf.init(buf);
    fixups.clearRetainingCapacity();

    var prev_ended = true;
    var cur_bs: u16 = 0;
    var cur_cost: u16 = blocks[0].phys_cost;
    for (ops, 0..) |ins, pc| {
        const is_tgt = (pc == 0) or ((blocks[pc].end_pc & 0x8000) != 0);
        if (!prev_ended and is_tgt) {
            if (cur_cost > blocks[pc].phys_cost) {
                const delta: u32 = @intCast(cur_cost - blocks[pc].phys_cost);
                try emitLdrPhysOff(&ab, 9, fs_off.phys_ops);
                ab.movImm32(10, delta);
                ab.addReg(true, 9, 9, 10, .lsl, 0);
                try emitStrPhysOff(&ab, 9, fs_off.phys_ops);
            }
            cur_bs = @intCast(pc);
            cur_cost = blocks[pc].phys_cost;
        } else if (prev_ended) {
            cur_bs = @intCast(pc);
            cur_cost = blocks[pc].phys_cost;
        }
        const abs_off = cursor + ab.pos;
        if (abs_off > std.math.maxInt(u32)) return error.OutOfRange;
        fn_offs[pc] = (@as(u64, cur_bs) << 48) | (@as(u64, cur_cost) << 32) | @as(u64, @intCast(abs_off));

        if (ins.op == @intFromEnum(Op.br)) {
            const tgt: usize = @intCast(ins.imm32);
            if (tgt >= ops.len) return error.OutOfRange;
            emitArm64BlockPcJump(&ab, fs_off, slab_base_addr, pc, cur_bs, cur_cost, tgt, blocks[tgt].phys_cost, fixups, alloc) catch |err| switch (err) {
                error.BufferOverflow => return null,
                else => return err,
            };
            prev_ended = true;
            if (ab.overflow) return null;
            continue;
        }
        if (ins.op == @intFromEnum(Op.cond_br)) {
            const tgt: usize = @intCast(ins.imm32);
            if (tgt >= ops.len or pc + 1 >= ops.len) return error.OutOfRange;
            try emitLoadVals64(&ab, 9, ins.a);
            const not_taken = ab.emitCbzForward(true, 9);
            emitArm64BlockPcJump(&ab, fs_off, slab_base_addr, pc, cur_bs, cur_cost, tgt, blocks[tgt].phys_cost, fixups, alloc) catch |err| switch (err) {
                error.BufferOverflow => return null,
                else => return err,
            };
            ab.patchHere(not_taken) catch |err| switch (err) {
                error.BufferOverflow => return null,
                else => return err,
            };
            emitArm64BlockPcJump(&ab, fs_off, slab_base_addr, pc, cur_bs, cur_cost, pc + 1, blocks[pc + 1].phys_cost, fixups, alloc) catch |err| switch (err) {
                error.BufferOverflow => return null,
                else => return err,
            };
            prev_ended = true;
            if (ab.overflow) return null;
            continue;
        }
        prev_ended = lowerInst8Arm64(&ab, fs_off, slab_base_addr, pc, cur_bs, cur_cost, ins) catch |err| switch (err) {
            error.BufferOverflow => return null,
            else => return err,
        };
        if (ab.overflow) return null;
    }

    for (fixups.items) |bf| {
        if (bf.tgt_pc >= fn_offs.len) return error.OutOfRange;
        const tgt_abs: u32 = @truncate(fn_offs[bf.tgt_pc]);
        if (tgt_abs == std.math.maxInt(u32) or tgt_abs < cursor) return error.OutOfRange;
        try ab.patchTo(bf.fix, tgt_abs - cursor);
    }
    return ab.pos;
}

pub fn compileModuleArm64(cache: *StencilCache, allocator: std.mem.Allocator, mod: *const bc.VerifiedModule) !void {
    if (comptime !STENCIL_ARM64_SUPPORTED) return;
    if (mod.functions.len == 0) return;

    var total_ops: usize = 0;
    for (mod.functions) |*f| total_ops += f.predecoded.inst8_stream.len;

    const entries = try allocator.alloc(StencilFnEntry, mod.functions.len);
    errdefer allocator.free(entries);
    @memset(entries, .{});
    const flat_offsets = try allocator.alloc(u64, total_ops);
    errdefer allocator.free(flat_offsets);
    @memset(flat_offsets, std.math.maxInt(u64));

    const fs_off = loopFrameOffsets();
    const max_slab_bytes: usize = 8 * 1024 * 1024;
    var slab_bytes = @min(max_slab_bytes, @max(DEFAULT_SLAB_BYTES, ISLAND_BYTES + total_ops * 128));
    var fixups: std.ArrayList(Arm64BranchFix) = .empty;
    defer fixups.deinit(allocator);

    while (true) {
        var slab = StencilSlab.allocRw(slab_bytes) orelse return error.OutOfMemory;
        errdefer slab.free();

        const slab_base_addr = @intFromPtr(slab.ptr);
        var cursor: usize = ISLAND_BYTES;
        var compiled_fns: u32 = 0;
        var flat_pos: usize = 0;
        var need_grow = false;
        @memset(entries, .{});
        @memset(flat_offsets, std.math.maxInt(u64));

        {
            slab.beginWrite();
            defer slab.endWrite();

            populateIslandArm64(slab.ptr, dispatch_fast.islandTargets());

            for (mod.functions, 0..) |*f, fn_idx| {
                const ops = f.predecoded.inst8_stream;
                const blocks = f.predecoded.fused_blocks;
                const fn_offs = flat_offsets[flat_pos .. flat_pos + ops.len];
                flat_pos += ops.len;
                if (ops.len == 0 or blocks.len != ops.len) continue;

                cursor = (cursor + 15) & ~@as(usize, 15);
                if (cursor >= slab.size) {
                    if (slab_bytes < max_slab_bytes) {
                        need_grow = true;
                        break;
                    }
                    continue;
                }

                const emitted_opt = emitFunctionArm64(
                    allocator,
                    slab.ptr[cursor..slab.size],
                    cursor,
                    fs_off,
                    slab_base_addr,
                    ops,
                    blocks,
                    fn_offs,
                    &fixups,
                ) catch {
                    @memset(fn_offs, std.math.maxInt(u64));
                    continue;
                };
                const emitted = emitted_opt orelse {
                    if (slab_bytes < max_slab_bytes) {
                        need_grow = true;
                        break;
                    }
                    @memset(fn_offs, std.math.maxInt(u64));
                    continue;
                };
                entries[fn_idx] = .{
                    .slab_base = slab.ptr,
                    .pc_offsets = fn_offs,
                };
                cursor += emitted;
                compiled_fns += 1;
            }
            slab.code_end = cursor;
        }

        if (need_grow) {
            slab.free();
            slab_bytes = @min(max_slab_bytes, slab_bytes * 2);
            continue;
        }
        if (compiled_fns == 0) {
            slab.free();
            allocator.free(flat_offsets);
            allocator.free(entries);
            return;
        }
        if (!slab.makeRx()) {
            slab.free();
            allocator.free(flat_offsets);
            allocator.free(entries);
            return;
        }
        try cache.slabs.append(allocator, slab);
        cache.entries = entries;
        cache.flat_pc_offsets = flat_offsets;
        cache.compiled_fns = compiled_fns;
        cache.total_fns = @intCast(mod.functions.len);
        cache.fast_code_bytes = @intCast(cursor -| ISLAND_BYTES);
        cache.cold_code_bytes = 0;
        return;
    }
}
