// SPDX-License-Identifier: MIT
//! Branch-Target-Aware, Liveness-Proved Superinstruction Fusion Planner.
//! Fuses 11 high-frequency bytecode sequences into compact 16-byte `PredecodedInst`
//! entries while strictly preserving:
//!   - Disk `.tbc` `0.12.0` wire compatibility (internal-only opcodes 200..212)
//!   - Refusal to fuse across any jump target or exception handler boundary
//!   - Sound CFG liveness (over normal, branch, and exception-handler edges)
//!   - Exact Semantic Fuel consumption & exhaustion anchors
//!   - Exact first Trap code, prior observable writes, and source-span anchors
//!   - Strict IEEE-754 single-step rounding (zero FMA, zero fast-math reassociation)
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const predecode = @import("predecode.zig");
const dispatch_super = @import("dispatch-super.zig");

const Op = bc.Op;
const DecodedOp = bc.DecodedOp;
const ExceptionHandler = bc.ExceptionHandler;
const VerifyError = bc.VerifyError;
const PredecodedInst = predecode.PredecodedInst;
const ColdInstMeta = predecode.ColdInstMeta;
const FusionHistogram = predecode.FusionHistogram;

pub const execSuperOp = dispatch_super.execSuperOp;
pub const findHandlerForPc = predecode.findHandlerForPc;
pub const opCanThrow = predecode.opCanThrow;
pub const opReadsReg = predecode.opReadsReg;
pub const opKillsRegOnNormalFlow = predecode.opKillsRegOnNormalFlow;
pub const isRegDeadAfter = predecode.isRegDeadAfter;
const isRegDeadAtBoth = predecode.isRegDeadAtBoth;

/// Flag in `PredecodedInst.extra` for `super_add_i32_imm`, `super_sub_mul_i32_imm`, and `super_local_arith_mov` when result tag is `.u32`.
pub const SUPER_ARITH_EXTRA_U32_OUT: u32 = 1 << 16;
pub const SUPER_ARITH_EXTRA_CHECKED_U32_OUT: u32 = 1 << 17;
/// Bit 30 in `PredecodedInst.imm32` for `super_for_inc_lt_backedge` indicating `ins.b` is a stride register (not `i16` immediate).
pub const STRIDE_REG_BIT: u32 = 1 << 30;
pub const SCRATCH_SET_EXTRA_IMM_INT: u32 = 1;
pub const SCRATCH_SET_EXTRA_COPY_SPAN: u32 = 2;
pub const SCRATCH_SET_EXTRA_FUSED_IDX: u32 = 4;
pub const SCRATCH_GET_EXTRA_CONST_IDX: u32 = 2;
pub const SCRATCH_GET_EXTRA_FUSED_IDX: u32 = 4;
/// Flags in `PredecodedInst.extra` for fused in-place swap (`op == Op.array_set`).
pub const ARRAY_SET_EXTRA_SWAP: u32 = 1 << 30;
pub const ARRAY_SET_EXTRA_SWAP_SCRATCH: u32 = 1 << 29;

pub const ArithKind = enum(u8) {
    add_i32 = 0,
    sub_i32 = 1,
    mul_i32 = 2,
    add_f32 = 3,
    sub_f32 = 4,
    mul_f32 = 5,
    add_f64 = 6,
    sub_f64 = 7,
    mul_f64 = 8,
};

pub const CmpKind = enum(u8) {
    lt_i32 = 0,
    le_i32 = 1,
    gt_i32 = 2,
    ge_i32 = 3,
    lt_u32 = 4,
    le_u32 = 5,
    gt_u32 = 6,
    ge_u32 = 7,
    lt_f64 = 8,
    le_f64 = 9,
    gt_f64 = 10,
    ge_f64 = 11,
    lt_f32 = 12,
    le_f32 = 13,
    gt_f32 = 14,
    ge_f32 = 15,
    eq_strict = 16,
    ne_strict = 17,
};

pub const FusionOutput = struct {
    fused_stream: []align(16) PredecodedInst,
    fused_handlers: []const ExceptionHandler,
    fused_meta: []const ColdInstMeta,
    histogram: FusionHistogram,
    skipped_by_target: u32,
    has_sentinel: bool = false,
};

inline fn arithDomain(ak: ArithKind) u2 {
    return switch (ak) {
        .add_i32, .sub_i32, .mul_i32 => 0,
        .add_f32, .sub_f32, .mul_f32 => 1,
        .add_f64, .sub_f64, .mul_f64 => 2,
    };
}

fn decodeArithKind(raw_op: u8) ?ArithKind {
    const op_e: Op = @enumFromInt(raw_op);
    return switch (op_e) {
        .add_i32 => .add_i32,
        .sub_i32 => .sub_i32,
        .mul_i32 => .mul_i32,
        .add_f32 => .add_f32,
        .sub_f32 => .sub_f32,
        .mul_f32 => .mul_f32,
        .add_f64 => .add_f64,
        .sub_f64 => .sub_f64,
        .mul_f64 => .mul_f64,
        else => null,
    };
}

fn decodeAddKind(raw_op: u8) ?u8 {
    const op_e: Op = @enumFromInt(raw_op);
    return switch (op_e) {
        .add_i32 => 0,
        .add_f32 => 1,
        .add_f64 => 2,
        else => null,
    };
}

fn decodeCmpOp(ins: DecodedOp) ?CmpKind {
    const op_e: Op = @enumFromInt(ins.op);
    if (op_e == .strict_eq) return if (ins.imm32 != 0) .ne_strict else .eq_strict;
    return decodeCmpKind(ins.op);
}

fn decodeCmpKind(raw_op: u8) ?CmpKind {
    const op_e: Op = @enumFromInt(raw_op);
    return switch (op_e) {
        .lt_i32 => .lt_i32,
        .le_i32 => .le_i32,
        .gt_i32 => .gt_i32,
        .ge_i32 => .ge_i32,
        .lt_u32 => .lt_u32,
        .le_u32 => .le_u32,
        .gt_u32 => .gt_u32,
        .ge_u32 => .ge_u32,
        .lt_f64 => .lt_f64,
        .le_f64 => .le_f64,
        .gt_f64 => .gt_f64,
        .ge_f64 => .ge_f64,
        .lt_f32 => .lt_f32,
        .le_f32 => .le_f32,
        .gt_f32 => .gt_f32,
        .ge_f32 => .ge_f32,
        else => null,
    };
}

fn anyTargetInRange(is_target: []const bool, start: usize, end_excl: usize) bool {
    var i = start;
    while (i < end_excl) : (i += 1) {
        if (is_target[i]) return true;
    }
    return false;
}

const IncMatch = struct {
    idx_reg: u16,
    step_i16: i16,
    is_u32: bool,
    len: usize,
    dead_count: u8,
    dead_regs: [4]u16,
};

fn matchIncSequence(ops: []const DecodedOp, is_target: []const bool, pc: usize) ?IncMatch {
    if (pc + 2 > ops.len) return null;
    const c0 = ops[pc];
    const c1 = ops[pc + 1];

    // Same-block CSE'd constant step (`add_i32|sub_i32` reading an earlier `const_i32|const_u32` in the same block)
    if (c0.op == @intFromEnum(Op.add_i32) or c0.op == @intFromEnum(Op.sub_i32)) {
        const is_sub = (c0.op == @intFromEnum(Op.sub_i32));
        const has_u32_wrap = (!is_sub and c1.op == @intFromEnum(Op.int_wrap) and c1.imm32 == -32 and c1.a == c0.dst and !is_target[pc + 1]);
        var found_const = false;
        var step_val: i16 = 0;
        var idx_r: u16 = 0;
        const candidates = [2]struct { creg: u16, ireg: u16 }{
            .{ .creg = c0.b, .ireg = c0.a },
            .{ .creg = c0.a, .ireg = c0.b },
        };
        const max_cand: usize = if (is_sub) 1 else 2;
        for (candidates[0..max_cand]) |cand| {
            if (cand.creg == cand.ireg) continue;
            var back: usize = 0;
            var cur = pc;
            while (cur > 0 and back < 8) : (back += 1) {
                if (is_target[cur]) break;
                cur -= 1;
                const prev = ops[cur];
                if (prev.op == @intFromEnum(Op.br) or prev.op == @intFromEnum(Op.cond_br)) break;
                if (opKillsRegOnNormalFlow(prev, cand.creg)) {
                    if (has_u32_wrap and prev.op == @intFromEnum(Op.const_u32)) {
                        const uv: u32 = @bitCast(prev.imm32);
                        if (uv <= 32767) {
                            found_const = true;
                            step_val = @intCast(prev.imm32);
                            idx_r = cand.ireg;
                        }
                    } else if (!has_u32_wrap and prev.op == @intFromEnum(Op.const_i32)) {
                        if (is_sub) {
                            if (prev.imm32 >= -32767 and prev.imm32 <= 32768) {
                                found_const = true;
                                step_val = @intCast(-@as(i64, prev.imm32));
                                idx_r = cand.ireg;
                            }
                        } else if (prev.imm32 >= -32768 and prev.imm32 <= 32767) {
                            found_const = true;
                            step_val = @intCast(prev.imm32);
                            idx_r = cand.ireg;
                        }
                    }
                    break;
                }
            }
            if (found_const) break;
        }
        if (found_const) {
            if (has_u32_wrap and c1.dst == idx_r) {
                var out_cse_u = IncMatch{
                    .idx_reg = idx_r,
                    .step_i16 = step_val,
                    .is_u32 = true,
                    .len = 2,
                    .dead_count = 0,
                    .dead_regs = @splat(0),
                };
                if (c0.dst != idx_r) {
                    out_cse_u.dead_regs[0] = c0.dst;
                    out_cse_u.dead_count = 1;
                }
                return out_cse_u;
            }
            if (!has_u32_wrap and c0.dst == idx_r) {
                return IncMatch{
                    .idx_reg = idx_r,
                    .step_i16 = step_val,
                    .is_u32 = false,
                    .len = 1,
                    .dead_count = 0,
                    .dead_regs = @splat(0),
                };
            }
        }
    }

    // Idiomatic u32 loop step: `const_u32 tmp, step; add_i32 sum, idx, tmp; int_wrap idx, sum, -32`
    if (c0.op == @intFromEnum(Op.const_u32) and c1.op == @intFromEnum(Op.add_i32) and pc + 3 <= ops.len) {
        if (!is_target[pc + 1] and !is_target[pc + 2]) {
            const c2 = ops[pc + 2];
            const uval: u32 = @bitCast(c0.imm32);
            if (uval <= 32767 and c2.op == @intFromEnum(Op.int_wrap) and c2.imm32 == -32 and c2.a == c1.dst) {
                const rhs_m = (c1.b == c0.dst and c1.a != c0.dst);
                const lhs_m = (c1.a == c0.dst and c1.b != c0.dst);
                if (rhs_m or lhs_m) {
                    const idx_r = if (rhs_m) c1.a else c1.b;
                    var out_u = IncMatch{
                        .idx_reg = idx_r,
                        .step_i16 = @intCast(c0.imm32),
                        .is_u32 = true,
                        .len = 3,
                        .dead_count = 0,
                        .dead_regs = @splat(0),
                    };
                    if (c0.dst != idx_r) {
                        out_u.dead_regs[out_u.dead_count] = c0.dst;
                        out_u.dead_count += 1;
                    }
                    if (c1.dst != idx_r and c1.dst != c0.dst) {
                        out_u.dead_regs[out_u.dead_count] = c1.dst;
                        out_u.dead_count += 1;
                    }
                    if (c2.dst == idx_r) return out_u;
                    if (pc + 4 <= ops.len and !is_target[pc + 3]) {
                        const c3 = ops[pc + 3];
                        if (c3.op == @intFromEnum(Op.mov) and c3.dst == idx_r and c3.a == c2.dst) {
                            out_u.len = 4;
                            if (c2.dst != idx_r and c2.dst != c0.dst and c2.dst != c1.dst) {
                                out_u.dead_regs[out_u.dead_count] = c2.dst;
                                out_u.dead_count += 1;
                            }
                            return out_u;
                        }
                    }
                }
            }
        }
    }

    const is_i32_inc = (c0.op == @intFromEnum(Op.const_i32) and c1.op == @intFromEnum(Op.add_i32));
    const is_i32_dec = (c0.op == @intFromEnum(Op.const_i32) and c1.op == @intFromEnum(Op.sub_i32));
    const is_u32_inc = (c0.op == @intFromEnum(Op.const_u32) and c1.op == @intFromEnum(Op.add_dyn));
    if (!is_i32_inc and !is_i32_dec and !is_u32_inc) return null;
    if (is_target[pc + 1]) return null;

    var step_i16: i16 = 0;
    if (is_u32_inc) {
        const uval: u32 = @bitCast(c0.imm32);
        if (uval > 32767) return null;
        step_i16 = @intCast(c0.imm32);
    } else if (is_i32_dec) {
        if (c0.imm32 < -32767 or c0.imm32 > 32768) return null;
        step_i16 = @intCast(-@as(i64, c0.imm32));
    } else {
        if (c0.imm32 < -32768 or c0.imm32 > 32767) return null;
        step_i16 = @intCast(c0.imm32);
    }

    const rhs_match = (c1.b == c0.dst and c1.a != c0.dst);
    const lhs_match = !is_i32_dec and (c1.a == c0.dst and c1.b != c0.dst);
    if (!rhs_match and !lhs_match) return null;
    const idx_reg = if (rhs_match) c1.a else c1.b;

    var out = IncMatch{
        .idx_reg = idx_reg,
        .step_i16 = step_i16,
        .is_u32 = is_u32_inc,
        .len = 2,
        .dead_count = 0,
        .dead_regs = @splat(0),
    };
    if (c0.dst != idx_reg) {
        out.dead_regs[out.dead_count] = c0.dst;
        out.dead_count += 1;
    }

    // 2-op direct update: `const tmp, step; add idx, idx, tmp`
    if (c1.dst == idx_reg) return out;

    // 3-op (`i += 1`): `const tmp, step; add res, idx, tmp; mov idx, res`
    if (pc + 3 > ops.len or is_target[pc + 2]) return null;
    const c2 = ops[pc + 2];
    if (c2.op != @intFromEnum(Op.mov) or c2.dst != idx_reg or c2.a != c1.dst) return null;
    out.len = 3;
    if (c1.dst != idx_reg and c1.dst != c0.dst) {
        out.dead_regs[out.dead_count] = c1.dst;
        out.dead_count += 1;
    }

    // Optional 4th op (`i++` expression value discard): `mov discard, idx|res`
    if (pc + 4 <= ops.len and !is_target[pc + 3]) {
        const c3 = ops[pc + 3];
        if (c3.op == @intFromEnum(Op.mov) and c3.dst != idx_reg and (c3.a == idx_reg or c3.a == c1.dst)) {
            out.len = 4;
            if (c3.dst != c0.dst and c3.dst != c1.dst) {
                out.dead_regs[out.dead_count] = c3.dst;
                out.dead_count += 1;
            }
        }
    }
    return out;
}

const StrideIncMatch = struct {
    idx_reg: u16,
    stride_reg: u16,
    len: usize,
    tmp_reg: u16, // 0xFFFF if none
};

fn matchStrideIncSequence(ops: []const DecodedOp, is_target: []const bool, pc: usize) ?StrideIncMatch {
    if (pc >= ops.len) return null;
    const c0 = ops[pc];
    if (c0.op != @intFromEnum(Op.add_i32)) return null;
    const rhs_match = (c0.a != c0.b);
    if (!rhs_match) return null;
    // Direct form: `add_i32 idx, idx, stride` or `add_i32 idx, stride, idx`
    if (c0.dst == c0.a) {
        return .{ .idx_reg = c0.a, .stride_reg = c0.b, .len = 1, .tmp_reg = 0xFFFF };
    }
    if (c0.dst == c0.b) {
        return .{ .idx_reg = c0.b, .stride_reg = c0.a, .len = 1, .tmp_reg = 0xFFFF };
    }
    // 2-op form: `add_i32 tmp, idx, stride; mov idx, tmp`
    if (pc + 2 <= ops.len and !is_target[pc + 1]) {
        const c1 = ops[pc + 1];
        if (c1.op == @intFromEnum(Op.mov) and c1.a == c0.dst) {
            if (c1.dst == c0.a) {
                return .{ .idx_reg = c0.a, .stride_reg = c0.b, .len = 2, .tmp_reg = c0.dst };
            }
            if (c1.dst == c0.b) {
                return .{ .idx_reg = c0.b, .stride_reg = c0.a, .len = 2, .tmp_reg = c0.dst };
            }
        }
    }
    return null;
}

const CmpBranchMatch = struct {
    kind: CmpKind,
    lhs: u16,
    rhs: u16,
    cond_reg: u16,
    not_reg: u16,
    target_pc: u32,
    invert: bool,
    len: usize,
};

fn matchCmpBranch(ops: []const DecodedOp, is_target: []const bool, pc: usize, skipped: *u32) ?CmpBranchMatch {
    if (pc + 2 > ops.len) return null;
    const c0 = ops[pc];
    const kind = decodeCmpOp(c0) orelse return null;
    const c1 = ops[pc + 1];

    // 3-op negated form (`cmp + bool_not + cond_br`) emitted by real `if`/`while`/`for`
    if (pc + 3 <= ops.len and c1.op == @intFromEnum(Op.bool_not) and c1.a == c0.dst) {
        const c2 = ops[pc + 2];
        if (c2.op == @intFromEnum(Op.cond_br) and c2.a == c1.dst) {
            if (anyTargetInRange(is_target, pc + 1, pc + 3)) {
                skipped.* += 1;
                return null;
            }
            return .{
                .kind = kind,
                .lhs = c0.a,
                .rhs = c0.b,
                .cond_reg = c0.dst,
                .not_reg = c1.dst,
                .target_pc = @intCast(c2.imm32),
                .invert = true,
                .len = 3,
            };
        }
    }
    // 2-op direct form (`cmp + cond_br`)
    if (c1.op == @intFromEnum(Op.cond_br) and c1.a == c0.dst) {
        if (is_target[pc + 1]) {
            skipped.* += 1;
            return null;
        }
        return .{
            .kind = kind,
            .lhs = c0.a,
            .rhs = c0.b,
            .cond_reg = c0.dst,
            .not_reg = 0xFFFF,
            .target_pc = @intCast(c1.imm32),
            .invert = false,
            .len = 2,
        };
    }
    return null;
}

fn maybeCoalesceTrailingWrapU32(
    allocator: std.mem.Allocator,
    ops: []const DecodedOp,
    handlers: []const ExceptionHandler,
    is_target: []const bool,
    wrap_pc: usize,
    res_reg: u16,
    tmp_reg_opt: ?u16,
) VerifyError!?u16 {
    if (wrap_pc >= ops.len or is_target[wrap_pc]) return null;
    const w = ops[wrap_pc];
    if (w.op != @intFromEnum(Op.int_wrap) or w.imm32 != -32 or w.a != res_reg) return null;
    const res_dead = (w.dst == res_reg) or try isRegDeadAfter(allocator, ops, handlers, wrap_pc + 1, res_reg);
    if (!res_dead) return null;
    if (tmp_reg_opt) |tmp| {
        const tmp_dead = (res_reg == tmp) or (w.dst == tmp) or try isRegDeadAfter(allocator, ops, handlers, wrap_pc + 1, tmp);
        if (!tmp_dead) return null;
    }
    return w.dst;
}

fn maybeCoalesceTrailingCheckedU32(
    allocator: std.mem.Allocator,
    ops: []const DecodedOp,
    handlers: []const ExceptionHandler,
    is_target: []const bool,
    conv_pc: usize,
    res_reg: u16,
    tmp_reg_opt: ?u16,
) VerifyError!?u16 {
    if (conv_pc >= ops.len or is_target[conv_pc]) return null;
    const w = ops[conv_pc];
    if (w.op != @intFromEnum(Op.conv_scalar) or w.imm32 != @intFromEnum(bc.ConvCode.checked_to_u32) or w.a != res_reg) return null;
    const res_dead = (w.dst == res_reg) or try isRegDeadAfter(allocator, ops, handlers, conv_pc + 1, res_reg);
    if (!res_dead) return null;
    if (tmp_reg_opt) |tmp| {
        const tmp_dead = (res_reg == tmp) or (w.dst == tmp) or try isRegDeadAfter(allocator, ops, handlers, conv_pc + 1, tmp);
        if (!tmp_dead) return null;
    }
    return w.dst;
}

fn maybeCoalesceTrailingMov(
    allocator: std.mem.Allocator,
    ops: []const DecodedOp,
    handlers: []const ExceptionHandler,
    is_target: []const bool,
    mov_pc: usize,
    res_reg: u16,
    tmp_reg_opt: ?u16,
) VerifyError!?u16 {
    if (mov_pc >= ops.len or is_target[mov_pc]) return null;
    const m = ops[mov_pc];
    if (m.op != @intFromEnum(Op.mov) or m.a != res_reg) return null;
    const res_dead = (m.dst == res_reg) or try isRegDeadAfter(allocator, ops, handlers, mov_pc + 1, res_reg);
    if (!res_dead) return null;
    if (tmp_reg_opt) |tmp| {
        const tmp_dead = (res_reg == tmp) or (m.dst == tmp) or try isRegDeadAfter(allocator, ops, handlers, mov_pc + 1, tmp);
        if (!tmp_dead) return null;
    }
    return m.dst;
}

/// Fuse verified `unfused` ops into a compacted, 16-byte aligned `PredecodedInst` stream,
/// refusing any fusion across jump/handler targets and remapping all branches & handlers.
pub fn fuseFunctionStream(
    allocator: std.mem.Allocator,
    unfused: []const DecodedOp,
    handlers: []const ExceptionHandler,
    is_target: []const bool,
) VerifyError!FusionOutput {
    const n = unfused.len;
    var fused_list: std.ArrayList(PredecodedInst) = .empty;
    defer fused_list.deinit(allocator);
    var meta_list: std.ArrayList(ColdInstMeta) = .empty;
    defer meta_list.deinit(allocator);

    const orig_to_fused = allocator.alloc(u32, n + 1) catch return error.OutOfMemory;
    defer allocator.free(orig_to_fused);
    @memset(orig_to_fused, 0);

    var hist = FusionHistogram{};
    var skipped_by_target: u32 = 0;

    var pc: usize = 0;
    while (pc < n) {
        const f_idx: u32 = @intCast(fused_list.items.len);
        const c0 = unfused[pc];

        // ----------------------------------------------------------------
        // Pattern 1: Loop induction `+step` + `<`/`<=` backedge with exact Semantic Fuel
        // ----------------------------------------------------------------
        if (matchIncSequence(unfused, is_target, pc)) |inc| {
            const after_inc = pc + inc.len;
            var fused_backedge = false;

            // Shape 1A: `inc + br header_pc` where header is `fuel(2) + (lt|le) + [bool_not +] cond_br`
            if (after_inc < n and unfused[after_inc].op == @intFromEnum(Op.br)) {
                if (is_target[after_inc]) {
                    skipped_by_target += 1;
                } else {
                    const hdr_pc: usize = @intCast(unfused[after_inc].imm32);
                    if (hdr_pc < pc and hdr_pc + 3 <= n and unfused[hdr_pc].op == @intFromEnum(Op.fuel) and unfused[hdr_pc].a == 2) {
                        var dummy_skip: u32 = 0;
                        if (!is_target[hdr_pc + 1]) {
                            if (matchCmpBranch(unfused, is_target, hdr_pc + 1, &dummy_skip)) |cb| {
                                const cmp_ok = if (inc.is_u32)
                                    (cb.kind == .lt_u32 or cb.kind == .le_u32 or cb.kind == .gt_u32 or cb.kind == .ge_u32)
                                else
                                    (cb.kind == .lt_i32 or cb.kind == .le_i32 or cb.kind == .gt_i32 or cb.kind == .ge_i32);
                                if (cmp_ok and cb.lhs == inc.idx_reg) {
                                    const hdr_end = hdr_pc + 1 + cb.len;
                                    const body_orig_pc: u32 = if (cb.invert) @intCast(hdr_end) else cb.target_pc;
                                    const exit_orig_pc: u32 = if (cb.invert) cb.target_pc else @intCast(hdr_end);
                                    var all_dead = true;
                                    for (inc.dead_regs[0..inc.dead_count]) |dr| {
                                        if (!try isRegDeadAfter(allocator, unfused, handlers, hdr_pc, dr)) {
                                            all_dead = false;
                                            break;
                                        }
                                    }
                                    if (all_dead) {
                                        const cond_dead = try isRegDeadAtBoth(allocator, unfused, handlers, hdr_end, cb.target_pc, cb.cond_reg);
                                        const not_dead = if (cb.not_reg != 0xFFFF)
                                            try isRegDeadAtBoth(allocator, unfused, handlers, hdr_end, cb.target_pc, cb.not_reg)
                                        else
                                            true;
                                        if (cond_dead and not_dead and hdr_pc < 16384 and exit_orig_pc < 16384) {
                                            const is_le: u32 = if (cb.kind == .le_i32 or cb.kind == .le_u32 or cb.kind == .ge_i32 or cb.kind == .ge_u32) 1 else 0;
                                            const gt_bit: u32 = if (cb.kind == .gt_i32 or cb.kind == .ge_i32 or cb.kind == .gt_u32 or cb.kind == .ge_u32) 1 else 0;
                                            const u32_bit: u32 = if (inc.is_u32) 1 else 0;
                                            const consumed = inc.len + 1;
                                            const total_phys = consumed + 1 + cb.len;
                                            const trap_phys: u8 = @intCast(consumed + 1); // inc + br + fuel(2)
                                            const extra_val: u32 =
                                                (gt_bit << 31) |
                                                (@as(u32, exit_orig_pc) << 16) |
                                                (u32_bit << 30) |
                                                (@as(u32, 1) << 15) | // has_fuel = 1
                                                (is_le << 14) |
                                                @as(u32, @intCast(hdr_pc));
                                            fused_list.append(allocator, .{
                                                .op = @intFromEnum(Op.super_for_inc_lt_backedge),
                                                .phys_cost = @intCast(total_phys),
                                                .dst = inc.idx_reg,
                                                .a = cb.rhs,
                                                .b = @bitCast(inc.step_i16),
                                                .imm32 = @intCast(body_orig_pc),
                                                .extra = extra_val,
                                            }) catch return error.OutOfMemory;
                                            meta_list.append(allocator, .{
                                                .orig_pc = @intCast(pc),
                                                .trap_phys_cost = trap_phys,
                                                .sub_op_count = @intCast(consumed),
                                            }) catch return error.OutOfMemory;
                                            for (0..consumed) |j| orig_to_fused[pc + j] = f_idx;
                                            hist.for_inc_lt_backedge += 1;
                                            pc += consumed;
                                            fused_backedge = true;
                                        }
                                    }
                                }
                            }
                            // Shape 1A-ImmCmp: `fuel(2) + const_{i32|u32}(bnd, imm16) + cmp + [bool_not +] cond_br`
                            if (!fused_backedge and hdr_pc + 4 <= n and !is_target[hdr_pc + 2]) {
                                const c_bnd = unfused[hdr_pc + 1];
                                var imm_ok = false;
                                var imm_a: u16 = 0;
                                if (inc.is_u32) {
                                    const u_bnd: u32 = @bitCast(c_bnd.imm32);
                                    if (c_bnd.op == @intFromEnum(Op.const_u32) and u_bnd <= 65535) {
                                        imm_ok = true;
                                        imm_a = @intCast(u_bnd);
                                    }
                                } else {
                                    if (c_bnd.op == @intFromEnum(Op.const_i32) and c_bnd.imm32 >= -32768 and c_bnd.imm32 <= 32767) {
                                        imm_ok = true;
                                        imm_a = @bitCast(@as(i16, @intCast(c_bnd.imm32)));
                                    }
                                }
                                if (imm_ok and c_bnd.dst != inc.idx_reg) {
                                    if (matchCmpBranch(unfused, is_target, hdr_pc + 2, &dummy_skip)) |cb2| {
                                        const cmp_ok2 = if (inc.is_u32)
                                            (cb2.kind == .lt_u32 or cb2.kind == .le_u32 or cb2.kind == .gt_u32 or cb2.kind == .ge_u32)
                                        else
                                            (cb2.kind == .lt_i32 or cb2.kind == .le_i32 or cb2.kind == .gt_i32 or cb2.kind == .ge_i32);
                                        if (cmp_ok2 and cb2.lhs == inc.idx_reg and cb2.rhs == c_bnd.dst) {
                                            const hdr_end2 = hdr_pc + 2 + cb2.len;
                                            const body_orig_pc2: u32 = if (cb2.invert) @intCast(hdr_end2) else cb2.target_pc;
                                            const exit_orig_pc2: u32 = if (cb2.invert) cb2.target_pc else @intCast(hdr_end2);
                                            var all_dead2 = true;
                                            for (inc.dead_regs[0..inc.dead_count]) |dr| {
                                                if (!try isRegDeadAfter(allocator, unfused, handlers, hdr_pc, dr)) {
                                                    all_dead2 = false;
                                                    break;
                                                }
                                            }
                                            if (all_dead2 and hdr_pc < 16384 and exit_orig_pc2 < 16384) {
                                                const bnd_dead = try isRegDeadAtBoth(allocator, unfused, handlers, hdr_end2, cb2.target_pc, c_bnd.dst);
                                                const cond_dead2 = try isRegDeadAtBoth(allocator, unfused, handlers, hdr_end2, cb2.target_pc, cb2.cond_reg);
                                                const not_dead2 = if (cb2.not_reg != 0xFFFF)
                                                    try isRegDeadAtBoth(allocator, unfused, handlers, hdr_end2, cb2.target_pc, cb2.not_reg)
                                                else
                                                    true;
                                                if (bnd_dead and cond_dead2 and not_dead2) {
                                                    const is_le2: u32 = if (cb2.kind == .le_i32 or cb2.kind == .le_u32 or cb2.kind == .ge_i32 or cb2.kind == .ge_u32) 1 else 0;
                                                    const gt_bit2: u32 = if (cb2.kind == .gt_i32 or cb2.kind == .ge_i32 or cb2.kind == .gt_u32 or cb2.kind == .ge_u32) 1 else 0;
                                                    const u32_bit2: u32 = if (inc.is_u32) 1 else 0;
                                                    const consumed2 = inc.len + 1;
                                                    const total_phys2 = consumed2 + 2 + cb2.len;
                                                    const trap_phys2: u8 = @intCast(consumed2 + 1);
                                                    const extra_val2: u32 =
                                                        (gt_bit2 << 31) |
                                                        (@as(u32, exit_orig_pc2) << 16) |
                                                        (u32_bit2 << 30) |
                                                        (@as(u32, 1) << 15) |
                                                        (is_le2 << 14) |
                                                        @as(u32, @intCast(hdr_pc));
                                                    fused_list.append(allocator, .{
                                                        .op = @intFromEnum(Op.super_for_inc_imm_backedge),
                                                        .phys_cost = @intCast(total_phys2),
                                                        .dst = inc.idx_reg,
                                                        .a = imm_a,
                                                        .b = @bitCast(inc.step_i16),
                                                        .imm32 = @intCast(body_orig_pc2),
                                                        .extra = extra_val2,
                                                    }) catch return error.OutOfMemory;
                                                    meta_list.append(allocator, .{
                                                        .orig_pc = @intCast(pc),
                                                        .trap_phys_cost = trap_phys2,
                                                        .sub_op_count = @intCast(consumed2),
                                                    }) catch return error.OutOfMemory;
                                                    for (0..consumed2) |j| orig_to_fused[pc + j] = f_idx;
                                                    hist.for_inc_lt_backedge += 1;
                                                    pc += consumed2;
                                                    fused_backedge = true;
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            // Shape 1A-MacroHdr: `fuel(2) + [const_i32(bnd, imm16) +] macro_branch_loop`
                            if (!fused_backedge and !inc.is_u32) {
                                const h1 = unfused[hdr_pc + 1];
                                const has_const_bnd = (h1.op == @intFromEnum(Op.const_i32) and h1.imm32 >= -32768 and h1.imm32 <= 32767 and h1.dst != inc.idx_reg and hdr_pc + 3 <= n and !is_target[hdr_pc + 2]);
                                const m_pc: usize = if (has_const_bnd) hdr_pc + 2 else hdr_pc + 1;
                                const m_ins = unfused[m_pc];
                                if (m_ins.op == @intFromEnum(Op.macro_branch_loop) and m_ins.a == inc.idx_reg and m_pc + 1 <= pc and m_ins.dst > pc) {
                                    const m_sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(m_ins.imm32));
                                    var m_ok = false;
                                    var use_imm = false;
                                    var imm_or_reg: u16 = 0;
                                    var gt_b: u32 = 0;
                                    var le_b: u32 = 0;
                                    if (has_const_bnd and m_ins.b == h1.dst) {
                                        switch (m_sub) {
                                            .br_if_ge_i32 => { m_ok = true; use_imm = true; gt_b = 0; le_b = 0; },
                                            .br_if_gt_i32 => { m_ok = true; use_imm = true; gt_b = 0; le_b = 1; },
                                            .br_if_le_i32 => { m_ok = true; use_imm = true; gt_b = 1; le_b = 0; },
                                            .br_if_lt_i32 => { m_ok = true; use_imm = true; gt_b = 1; le_b = 1; },
                                            else => {},
                                        }
                                        if (m_ok) imm_or_reg = @bitCast(@as(i16, @intCast(h1.imm32)));
                                    } else if (!has_const_bnd) {
                                        if (m_sub == .br_if_lt_imm_i32) {
                                            const imm29 = bc.unpackMacroImm29(m_ins.imm32);
                                            if (imm29 >= -32768 and imm29 <= 32767) {
                                                m_ok = true;
                                                use_imm = true;
                                                gt_b = 1;
                                                le_b = 1;
                                                imm_or_reg = @bitCast(@as(i16, @intCast(imm29)));
                                            }
                                        } else if (m_ins.b != inc.idx_reg) {
                                            switch (m_sub) {
                                                .br_if_ge_i32 => { m_ok = true; use_imm = false; gt_b = 0; le_b = 0; imm_or_reg = m_ins.b; },
                                                .br_if_gt_i32 => { m_ok = true; use_imm = false; gt_b = 0; le_b = 1; imm_or_reg = m_ins.b; },
                                                .br_if_le_i32 => { m_ok = true; use_imm = false; gt_b = 1; le_b = 0; imm_or_reg = m_ins.b; },
                                                .br_if_lt_i32 => { m_ok = true; use_imm = false; gt_b = 1; le_b = 1; imm_or_reg = m_ins.b; },
                                                else => {},
                                            }
                                        }
                                    }
                                    if (m_ok and hdr_pc < 16384 and m_ins.dst < 16384) {
                                        var all_dead_m = true;
                                        for (inc.dead_regs[0..inc.dead_count]) |dr| {
                                            if (!try isRegDeadAfter(allocator, unfused, handlers, hdr_pc, dr)) {
                                                all_dead_m = false;
                                                break;
                                            }
                                        }
                                        if (all_dead_m and has_const_bnd) {
                                            if (!try isRegDeadAtBoth(allocator, unfused, handlers, m_pc + 1, m_ins.dst, h1.dst)) {
                                                all_dead_m = false;
                                            }
                                        }
                                        if (all_dead_m) {
                                            const consumed_m = inc.len + 1;
                                            const hdr_ops_m: usize = if (has_const_bnd) 3 else 2;
                                            const extra_m: u32 =
                                                (gt_b << 31) |
                                                (@as(u32, m_ins.dst) << 16) |
                                                (@as(u32, 1) << 15) |
                                                (le_b << 14) |
                                                @as(u32, @intCast(hdr_pc));
                                            fused_list.append(allocator, .{
                                                .op = if (use_imm) @intFromEnum(Op.super_for_inc_imm_backedge) else @intFromEnum(Op.super_for_inc_lt_backedge),
                                                .phys_cost = @intCast(consumed_m + hdr_ops_m),
                                                .dst = inc.idx_reg,
                                                .a = imm_or_reg,
                                                .b = @bitCast(inc.step_i16),
                                                .imm32 = @intCast(m_pc + 1),
                                                .extra = extra_m,
                                            }) catch return error.OutOfMemory;
                                            meta_list.append(allocator, .{
                                                .orig_pc = @intCast(pc),
                                                .trap_phys_cost = @intCast(consumed_m + 1),
                                                .sub_op_count = @intCast(consumed_m),
                                            }) catch return error.OutOfMemory;
                                            for (0..consumed_m) |j| orig_to_fused[pc + j] = f_idx;
                                            hist.for_inc_lt_backedge += 1;
                                            pc += consumed_m;
                                            fused_backedge = true;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if (fused_backedge) continue;

            // Shape 1B: Inline bottom-tested backedge `inc + [fuel(2) +] (lt|le) + cond_br(body)`
            if (after_inc < n and !is_target[after_inc]) {
                var p = after_inc;
                var has_fuel = false;
                var fuel_pc: usize = 0;
                if (unfused[p].op == @intFromEnum(Op.fuel) and unfused[p].a == 2) {
                    has_fuel = true;
                    fuel_pc = p;
                    p += 1;
                }
                if (p + 2 <= n and (!has_fuel or !is_target[p])) {
                    var dummy_skip: u32 = 0;
                    if (matchCmpBranch(unfused, is_target, p, &dummy_skip)) |cb| {
                        const cmp_ok = if (inc.is_u32)
                            (cb.kind == .lt_u32 or cb.kind == .le_u32 or cb.kind == .gt_u32 or cb.kind == .ge_u32)
                        else
                            (cb.kind == .lt_i32 or cb.kind == .le_i32 or cb.kind == .gt_i32 or cb.kind == .ge_i32);
                        if (!cb.invert and cmp_ok and cb.lhs == inc.idx_reg) {
                            const end_pc = p + cb.len;
                            var all_dead = true;
                            for (inc.dead_regs[0..inc.dead_count]) |dr| {
                                if (!try isRegDeadAtBoth(allocator, unfused, handlers, end_pc, cb.target_pc, dr)) {
                                    all_dead = false;
                                    break;
                                }
                            }
                            if (all_dead and try isRegDeadAtBoth(allocator, unfused, handlers, end_pc, cb.target_pc, cb.cond_reg) and end_pc < 16384 and fuel_pc < 16384) {
                                const is_le: u32 = if (cb.kind == .le_i32 or cb.kind == .le_u32 or cb.kind == .ge_i32 or cb.kind == .ge_u32) 1 else 0;
                                const gt_bit: u32 = if (cb.kind == .gt_i32 or cb.kind == .ge_i32 or cb.kind == .gt_u32 or cb.kind == .ge_u32) 1 else 0;
                                const u32_bit: u32 = if (inc.is_u32) 1 else 0;
                                const fuel_bit: u32 = if (has_fuel) 1 else 0;
                                const consumed = end_pc - pc;
                                const trap_phys: u8 = if (has_fuel) @intCast(inc.len + 1) else 0;
                                const extra_val: u32 =
                                    (gt_bit << 31) |
                                    (@as(u32, @intCast(end_pc)) << 16) |
                                    (u32_bit << 30) |
                                    (fuel_bit << 15) |
                                    (is_le << 14) |
                                    @as(u32, @intCast(fuel_pc));
                                fused_list.append(allocator, .{
                                    .op = @intFromEnum(Op.super_for_inc_lt_backedge),
                                    .phys_cost = @intCast(consumed),
                                    .dst = inc.idx_reg,
                                    .a = cb.rhs,
                                    .b = @bitCast(inc.step_i16),
                                    .imm32 = @intCast(cb.target_pc),
                                    .extra = extra_val,
                                }) catch return error.OutOfMemory;
                                meta_list.append(allocator, .{
                                    .orig_pc = @intCast(pc),
                                    .trap_phys_cost = trap_phys,
                                    .sub_op_count = @intCast(consumed),
                                }) catch return error.OutOfMemory;
                                for (0..consumed) |j| orig_to_fused[pc + j] = f_idx;
                                hist.for_inc_lt_backedge += 1;
                                pc += consumed;
                                continue;
                            }
                        }
                    }
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 1S: Register-stride loop induction `idx += stride_reg` + `<`/`<=`/`>`/`>=` backedge
        // ----------------------------------------------------------------
        if (matchStrideIncSequence(unfused, is_target, pc)) |sinc| {
            const after_inc = pc + sinc.len;
            var fused_stride = false;
            // Shape 1S-A: `inc + br header_pc` where header is `fuel(2) + (lt|le|gt|ge)_i32 + [bool_not +] cond_br`
            if (after_inc < n and unfused[after_inc].op == @intFromEnum(Op.br) and !is_target[after_inc]) {
                const hdr_pc: usize = @intCast(unfused[after_inc].imm32);
                if (hdr_pc < pc and hdr_pc + 3 <= n and unfused[hdr_pc].op == @intFromEnum(Op.fuel) and unfused[hdr_pc].a == 2 and !is_target[hdr_pc + 1]) {
                    var dummy_skip: u32 = 0;
                    if (matchCmpBranch(unfused, is_target, hdr_pc + 1, &dummy_skip)) |cb| {
                        const cmp_ok = (cb.kind == .lt_i32 or cb.kind == .le_i32 or cb.kind == .gt_i32 or cb.kind == .ge_i32);
                        if (cmp_ok and cb.lhs == sinc.idx_reg) {
                            const hdr_end = hdr_pc + 1 + cb.len;
                            const body_orig_pc: u32 = if (cb.invert) @intCast(hdr_end) else cb.target_pc;
                            const exit_orig_pc: u32 = if (cb.invert) cb.target_pc else @intCast(hdr_end);
                            const tmp_dead = (sinc.tmp_reg == 0xFFFF) or try isRegDeadAfter(allocator, unfused, handlers, hdr_pc, sinc.tmp_reg);
                            const cond_dead = try isRegDeadAtBoth(allocator, unfused, handlers, hdr_end, cb.target_pc, cb.cond_reg);
                            const not_dead = if (cb.not_reg != 0xFFFF)
                                try isRegDeadAtBoth(allocator, unfused, handlers, hdr_end, cb.target_pc, cb.not_reg)
                            else
                                true;
                            if (tmp_dead and cond_dead and not_dead and hdr_pc < 16384 and exit_orig_pc < 16384 and body_orig_pc < 16384) {
                                const is_le: u32 = if (cb.kind == .le_i32 or cb.kind == .ge_i32) 1 else 0;
                                const gt_bit: u32 = if (cb.kind == .gt_i32 or cb.kind == .ge_i32) 1 else 0;
                                const consumed = sinc.len + 1;
                                const total_phys = consumed + 1 + cb.len;
                                const trap_phys: u8 = @intCast(consumed + 1);
                                const extra_val: u32 =
                                    (gt_bit << 31) |
                                    (@as(u32, exit_orig_pc) << 16) |
                                    (@as(u32, 1) << 15) |
                                    (is_le << 14) |
                                    @as(u32, @intCast(hdr_pc));
                                fused_list.append(allocator, .{
                                    .op = @intFromEnum(Op.super_for_inc_lt_backedge),
                                    .phys_cost = @intCast(total_phys),
                                    .dst = sinc.idx_reg,
                                    .a = cb.rhs,
                                    .b = sinc.stride_reg,
                                    .imm32 = @bitCast(STRIDE_REG_BIT | body_orig_pc),
                                    .extra = extra_val,
                                }) catch return error.OutOfMemory;
                                meta_list.append(allocator, .{
                                    .orig_pc = @intCast(pc),
                                    .trap_phys_cost = trap_phys,
                                    .sub_op_count = @intCast(consumed),
                                }) catch return error.OutOfMemory;
                                for (0..consumed) |j| orig_to_fused[pc + j] = f_idx;
                                hist.for_inc_lt_backedge += 1;
                                pc += consumed;
                                fused_stride = true;
                            }
                        }
                    }
                }
            }
            // Shape 1S-B: Inline bottom-tested backedge `inc + [fuel(2) +] (lt|le|gt|ge)_i32 + cond_br(body)`
            if (!fused_stride and after_inc < n and !is_target[after_inc]) {
                var p = after_inc;
                var has_fuel = false;
                var fuel_pc: usize = 0;
                if (unfused[p].op == @intFromEnum(Op.fuel) and unfused[p].a == 2) {
                    has_fuel = true;
                    fuel_pc = p;
                    p += 1;
                }
                if (p + 2 <= n and (!has_fuel or !is_target[p])) {
                    var dummy_skip: u32 = 0;
                    if (matchCmpBranch(unfused, is_target, p, &dummy_skip)) |cb| {
                        const cmp_ok = (cb.kind == .lt_i32 or cb.kind == .le_i32 or cb.kind == .gt_i32 or cb.kind == .ge_i32);
                        if (!cb.invert and cmp_ok and cb.lhs == sinc.idx_reg) {
                            const end_pc = p + cb.len;
                            const tmp_dead = (sinc.tmp_reg == 0xFFFF) or try isRegDeadAtBoth(allocator, unfused, handlers, end_pc, cb.target_pc, sinc.tmp_reg);
                            if (tmp_dead and try isRegDeadAtBoth(allocator, unfused, handlers, end_pc, cb.target_pc, cb.cond_reg) and end_pc < 16384 and fuel_pc < 16384 and cb.target_pc < 16384) {
                                const is_le: u32 = if (cb.kind == .le_i32 or cb.kind == .ge_i32) 1 else 0;
                                const gt_bit: u32 = if (cb.kind == .gt_i32 or cb.kind == .ge_i32) 1 else 0;
                                const fuel_bit: u32 = if (has_fuel) 1 else 0;
                                const consumed = end_pc - pc;
                                const trap_phys: u8 = if (has_fuel) @intCast(sinc.len + 1) else 0;
                                const extra_val: u32 =
                                    (gt_bit << 31) |
                                    (@as(u32, @intCast(end_pc)) << 16) |
                                    (fuel_bit << 15) |
                                    (is_le << 14) |
                                    @as(u32, @intCast(fuel_pc));
                                fused_list.append(allocator, .{
                                    .op = @intFromEnum(Op.super_for_inc_lt_backedge),
                                    .phys_cost = @intCast(consumed),
                                    .dst = sinc.idx_reg,
                                    .a = cb.rhs,
                                    .b = sinc.stride_reg,
                                    .imm32 = @bitCast(STRIDE_REG_BIT | cb.target_pc),
                                    .extra = extra_val,
                                }) catch return error.OutOfMemory;
                                meta_list.append(allocator, .{
                                    .orig_pc = @intCast(pc),
                                    .trap_phys_cost = trap_phys,
                                    .sub_op_count = @intCast(consumed),
                                }) catch return error.OutOfMemory;
                                for (0..consumed) |j| orig_to_fused[pc + j] = f_idx;
                                hist.for_inc_lt_backedge += 1;
                                pc += consumed;
                                fused_stride = true;
                            }
                        }
                    }
                }
            }
            if (fused_stride) continue;
        }

        // ----------------------------------------------------------------
        // Pattern 2: Metered loop header `fuel(2) + cmp + [bool_not +] cond_br`
        // ----------------------------------------------------------------
        if (c0.op == @intFromEnum(Op.fuel) and c0.a == 2 and pc + 3 <= n) {
            if (is_target[pc + 1]) {
                if (decodeCmpOp(unfused[pc + 1]) != null) skipped_by_target += 1;
            } else if (matchCmpBranch(unfused, is_target, pc + 1, &skipped_by_target)) |cb| {
                const end_pc = pc + 1 + cb.len;
                const cond_dead = try isRegDeadAtBoth(allocator, unfused, handlers, end_pc, cb.target_pc, cb.cond_reg);
                const not_dead = if (cb.not_reg != 0xFFFF)
                    try isRegDeadAtBoth(allocator, unfused, handlers, end_pc, cb.target_pc, cb.not_reg)
                else
                    true;
                if (!cb.invert or (cond_dead and not_dead)) {
                    const consumed = 1 + cb.len;
                    const dst_reg: u16 = if (cond_dead) 0xFFFF else cb.cond_reg;
                    const extra_val: u32 = @as(u32, @intFromEnum(cb.kind)) | (if (cb.invert) @as(u32, 1 << 8) else 0);
                    fused_list.append(allocator, .{
                        .op = @intFromEnum(Op.super_fuel_br_if_cmp),
                        .phys_cost = @intCast(consumed),
                        .dst = dst_reg,
                        .a = cb.lhs,
                        .b = cb.rhs,
                        .imm32 = @intCast(cb.target_pc),
                        .extra = extra_val,
                    }) catch return error.OutOfMemory;
                    meta_list.append(allocator, .{
                        .orig_pc = @intCast(pc),
                        .trap_phys_cost = 1,
                        .sub_op_count = @intCast(consumed),
                    }) catch return error.OutOfMemory;
                    for (0..consumed) |j| orig_to_fused[pc + j] = f_idx;
                    hist.fuel_br_if_cmp += 1;
                    pc += consumed;
                    continue;
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 3A: `(const_null | const_i32(i16) | const_u32(u16) [+ int_wrap(-8|-16|-32)]) + strict_eq + [bool_not +] cond_br`
        // ----------------------------------------------------------------
        const is_cnull = (c0.op == @intFromEnum(Op.const_null));
        const is_ci16 = (c0.op == @intFromEnum(Op.const_i32) and c0.imm32 >= -32768 and c0.imm32 <= 32767);
        const is_cu16 = (c0.op == @intFromEnum(Op.const_u32) and @as(u32, @bitCast(c0.imm32)) <= 65535);
        if ((is_cnull or is_ci16 or is_cu16) and pc + 3 <= n and !is_target[pc + 1]) {
            var has_uwrap = false;
            var const_out_reg = c0.dst;
            var eff_u16: u16 = if (is_cu16) @intCast(@as(u32, @bitCast(c0.imm32))) else 0;
            var is_eff_u32 = is_cu16;
            if ((is_ci16 or is_cu16) and pc + 4 <= n and unfused[pc + 1].op == @intFromEnum(Op.int_wrap) and
                unfused[pc + 1].a == c0.dst and !is_target[pc + 2])
            {
                const wi = unfused[pc + 1].imm32;
                const rawu: u32 = @bitCast(c0.imm32);
                if (wi == -8) { has_uwrap = true; is_eff_u32 = true; eff_u16 = @as(u8, @truncate(rawu)); const_out_reg = unfused[pc + 1].dst; }
                else if (wi == -16) { has_uwrap = true; is_eff_u32 = true; eff_u16 = @as(u16, @truncate(rawu)); const_out_reg = unfused[pc + 1].dst; }
                else if (wi == -32 and rawu <= 65535) { has_uwrap = true; is_eff_u32 = true; eff_u16 = @intCast(rawu); const_out_reg = unfused[pc + 1].dst; }
            }
            const eq_off: usize = if (has_uwrap) 2 else 1;
            const c1 = unfused[pc + eq_off];
            if (c1.op == @intFromEnum(Op.strict_eq)) {
                const rhs_c = (c1.b == const_out_reg and c1.a != const_out_reg and (!has_uwrap or c1.a != c0.dst));
                const lhs_c = (c1.a == const_out_reg and c1.b != const_out_reg and (!has_uwrap or c1.b != c0.dst));
                if (rhs_c or lhs_c) {
                    const val_reg = if (rhs_c) c1.a else c1.b;
                    const is_ne = (c1.imm32 != 0);
                    var matched_eq_br = false;
                    var take_if_ne = false;
                    var tgt_pc: u32 = 0;
                    var consumed_eq: usize = 0;
                    var not_reg_eq: u16 = 0xFFFF;

                    const c2 = unfused[pc + eq_off + 1];
                    if (pc + eq_off + 3 <= n and c2.op == @intFromEnum(Op.bool_not) and c2.a == c1.dst and unfused[pc + eq_off + 2].op == @intFromEnum(Op.cond_br) and unfused[pc + eq_off + 2].a == c2.dst) {
                        if (is_target[pc + eq_off + 1] or is_target[pc + eq_off + 2]) {
                            skipped_by_target += 1;
                        } else {
                            matched_eq_br = true;
                            take_if_ne = !is_ne;
                            tgt_pc = @intCast(unfused[pc + eq_off + 2].imm32);
                            consumed_eq = eq_off + 3;
                            not_reg_eq = c2.dst;
                        }
                    } else if (c2.op == @intFromEnum(Op.cond_br) and c2.a == c1.dst) {
                        if (is_target[pc + eq_off + 1]) {
                            skipped_by_target += 1;
                        } else {
                            matched_eq_br = true;
                            take_if_ne = is_ne;
                            tgt_pc = @intCast(c2.imm32);
                            consumed_eq = eq_off + 2;
                        }
                    }

                    if (matched_eq_br) {
                        const end_eq = pc + consumed_eq;
                        const c0_dead = try isRegDeadAtBoth(allocator, unfused, handlers, end_eq, tgt_pc, c0.dst);
                        const cw_dead = if (!has_uwrap or const_out_reg == c0.dst) c0_dead else try isRegDeadAtBoth(allocator, unfused, handlers, end_eq, tgt_pc, const_out_reg);
                        const c1_dead = if (c1.dst == const_out_reg) cw_dead else try isRegDeadAtBoth(allocator, unfused, handlers, end_eq, tgt_pc, c1.dst);
                        const not_dead_eq = if (not_reg_eq == 0xFFFF)
                            true
                        else if (not_reg_eq == const_out_reg)
                            cw_dead
                        else if (not_reg_eq == c1.dst)
                            c1_dead
                        else
                            try isRegDeadAtBoth(allocator, unfused, handlers, end_eq, tgt_pc, not_reg_eq);

                        if (c0_dead and cw_dead and c1_dead and not_dead_eq) {
                            const imm16: u16 = if (is_cnull) 0 else if (is_eff_u32) eff_u16 else @bitCast(@as(i16, @intCast(c0.imm32)));
                            const extra_eq: u32 = (if (is_cnull) @as(u32, 1) else 0) | (if (take_if_ne) @as(u32, 2) else 0) | (if (!is_cnull and is_eff_u32) @as(u32, 4) else 0);
                            fused_list.append(allocator, .{
                                .op = @intFromEnum(Op.super_br_if_eq_imm),
                                .phys_cost = @intCast(consumed_eq),
                                .dst = 0xFFFF,
                                .a = val_reg,
                                .b = imm16,
                                .imm32 = @intCast(tgt_pc),
                                .extra = extra_eq,
                            }) catch return error.OutOfMemory;
                            meta_list.append(allocator, .{
                                .orig_pc = @intCast(pc),
                                .trap_phys_cost = 0,
                                .sub_op_count = @intCast(consumed_eq),
                            }) catch return error.OutOfMemory;
                            for (0..consumed_eq) |j| orig_to_fused[pc + j] = f_idx;
                            hist.br_if_cmp += 1;
                            pc += consumed_eq;
                            continue;
                        }
                    }
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 3: Compare + branch `cmp + [bool_not +] cond_br`
        // ----------------------------------------------------------------
        if (matchCmpBranch(unfused, is_target, pc, &skipped_by_target)) |cb| {
            const end_pc = pc + cb.len;
            const cond_dead = try isRegDeadAtBoth(allocator, unfused, handlers, end_pc, cb.target_pc, cb.cond_reg);
            const not_dead = if (cb.not_reg != 0xFFFF)
                try isRegDeadAtBoth(allocator, unfused, handlers, end_pc, cb.target_pc, cb.not_reg)
            else
                true;
            if (!cb.invert or (cond_dead and not_dead)) {
                const dst_reg: u16 = if (cond_dead) 0xFFFF else cb.cond_reg;
                const extra_val: u32 = @as(u32, @intFromEnum(cb.kind)) | (if (cb.invert) @as(u32, 1 << 8) else 0);
                fused_list.append(allocator, .{
                    .op = @intFromEnum(Op.super_br_if_cmp_i32),
                    .phys_cost = @intCast(cb.len),
                    .dst = dst_reg,
                    .a = cb.lhs,
                    .b = cb.rhs,
                    .imm32 = @intCast(cb.target_pc),
                    .extra = extra_val,
                }) catch return error.OutOfMemory;
                meta_list.append(allocator, .{
                    .orig_pc = @intCast(pc),
                    .trap_phys_cost = 0,
                    .sub_op_count = @intCast(cb.len),
                }) catch return error.OutOfMemory;
                for (0..cb.len) |j| orig_to_fused[pc + j] = f_idx;
                hist.br_if_cmp += 1;
                pc += cb.len;
                continue;
            }
        }

        // ----------------------------------------------------------------
        // Pattern 4A & 5A: Field IC load + const_i32(imm16) + (add_i32|sub_i32) [+ field_set | + mov]
        // ----------------------------------------------------------------
        if (c0.op == @intFromEnum(Op.field_get) and pc + 3 <= n and !is_target[pc + 1] and !is_target[pc + 2]) {
            const c1_imm = unfused[pc + 1];
            const c2_ar = unfused[pc + 2];
            if (c1_imm.op == @intFromEnum(Op.const_i32) and c1_imm.imm32 >= -32768 and c1_imm.imm32 <= 32767 and c1_imm.dst != c0.dst and c1_imm.dst != c0.a) {
                const is_add_imm = (c2_ar.op == @intFromEnum(Op.add_i32));
                const is_sub_imm = (c2_ar.op == @intFromEnum(Op.sub_i32));
                const is_mul_imm = (c2_ar.op == @intFromEnum(Op.mul_i32));
                const lhs_f = (c2_ar.a == c0.dst and c2_ar.b == c1_imm.dst);
                const rhs_f = (is_add_imm or is_mul_imm) and (c2_ar.b == c0.dst and c2_ar.a == c1_imm.dst);
                if ((is_add_imm or is_sub_imm or is_mul_imm) and (lhs_f or rhs_f)) {
                    const ak_imm: ArithKind = if (is_sub_imm) .sub_i32 else if (is_mul_imm) .mul_i32 else .add_i32;
                    const imm16_u: u16 = @bitCast(@as(i16, @intCast(c1_imm.imm32)));
                    // Pattern 4A: `field_get(old, obj, fidx) + const_i32(c, imm16) + (add|sub)_i32(res, old, c) + field_set(res, obj, fidx)`
                    if (pc + 4 <= n and !is_target[pc + 3] and unfused[pc + 3].op == @intFromEnum(Op.field_set)) {
                        const c3_fs = unfused[pc + 3];
                        if (c3_fs.a == c0.a and c3_fs.b == c0.b and c3_fs.dst == c2_ar.dst and c0.dst != c0.a) {
                            const c1_dead = (c2_ar.dst == c1_imm.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 4, c1_imm.dst);
                            const old_dead = (c2_ar.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 4, c0.dst);
                            if (c1_dead and old_dead) {
                                const res_dead = try isRegDeadAfter(allocator, unfused, handlers, pc + 4, c2_ar.dst);
                                const cs1: u32 = @as(u32, @bitCast(c0.imm32)) % 64;
                                const cs2: u32 = @as(u32, @bitCast(c3_fs.imm32)) % 64;
                                const extra_val: u32 = cs1 | (cs2 << 8) | (@as(u32, @intFromEnum(ak_imm)) << 16) | (@as(u32, 1) << 24);
                                fused_list.append(allocator, .{
                                    .op = @intFromEnum(Op.super_field_inc_ic),
                                    .phys_cost = 4,
                                    .dst = if (res_dead) 0xFFFF else c2_ar.dst,
                                    .a = c0.a,
                                    .b = imm16_u,
                                    .imm32 = @intCast(c0.b),
                                    .extra = extra_val,
                                }) catch return error.OutOfMemory;
                                meta_list.append(allocator, .{
                                    .orig_pc = @intCast(pc),
                                    .trap_phys_cost = 1,
                                    .sub_op_count = 4,
                                }) catch return error.OutOfMemory;
                                for (0..4) |j| orig_to_fused[pc + j] = f_idx;
                                hist.field_inc_ic += 1;
                                pc += 4;
                                continue;
                            }
                        }
                    }
                    // Pattern 5A: `field_get(tmp, obj, fidx) + const_i32(c, imm16) + (add|sub)_i32(res, tmp, c) [+ mov]`
                    const mov_dst_opt = try maybeCoalesceTrailingMov(allocator, unfused, handlers, is_target, pc + 3, c2_ar.dst, c0.dst);
                    const consumed_5a: usize = if (mov_dst_opt != null) 4 else 3;
                    const final_5a = mov_dst_opt orelse c2_ar.dst;
                    const c1_dead_5a = (final_5a == c1_imm.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + consumed_5a, c1_imm.dst);
                    const tmp_dead_5a = (mov_dst_opt != null) or (c2_ar.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 3, c0.dst);
                    if (c1_dead_5a and tmp_dead_5a) {
                        const cslot: u32 = @as(u32, @bitCast(c0.imm32)) % 64;
                        const extra_val: u32 = cslot | (@as(u32, @intFromEnum(ak_imm)) << 8) | (@as(u32, 1) << 16) | (@as(u32, 1) << 24);
                        fused_list.append(allocator, .{
                            .op = @intFromEnum(Op.super_field_get_ic_arith),
                            .phys_cost = @intCast(consumed_5a),
                            .dst = final_5a,
                            .a = c0.a,
                            .b = imm16_u,
                            .imm32 = @intCast(c0.b),
                            .extra = extra_val,
                        }) catch return error.OutOfMemory;
                        meta_list.append(allocator, .{
                            .orig_pc = @intCast(pc),
                            .trap_phys_cost = 1,
                            .sub_op_count = @intCast(consumed_5a),
                        }) catch return error.OutOfMemory;
                        for (0..consumed_5a) |j| orig_to_fused[pc + j] = f_idx;
                        hist.field_get_ic_arith += 1;
                        pc += consumed_5a;
                        continue;
                    }
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 4 & 5: Field IC load + scalar arithmetic [+ field_set | + mov]
        // ----------------------------------------------------------------
        if (c0.op == @intFromEnum(Op.field_get) and pc + 2 <= n) {
            const c1 = unfused[pc + 1];
            if (decodeArithKind(c1.op)) |ak| {
                const lhs_is_field = (c1.a == c0.dst and c1.b != c0.dst);
                const rhs_is_field = (c1.b == c0.dst and c1.a != c0.dst);
                if (lhs_is_field or rhs_is_field) {
                    if (is_target[pc + 1]) {
                        skipped_by_target += 1;
                    } else {
                        const other_reg = if (lhs_is_field) c1.b else c1.a;
                        // Pattern 4: `field_get(old, obj, fidx) + arith(res, old, rhs) + field_set(res, obj, fidx)`
                        if (lhs_is_field and pc + 3 <= n and unfused[pc + 2].op == @intFromEnum(Op.field_set)) {
                            const c2 = unfused[pc + 2];
                            if (c2.a == c0.a and c2.b == c0.b and c2.dst == c1.dst and c0.dst != c0.a) {
                                if (is_target[pc + 2]) {
                                    skipped_by_target += 1;
                                } else {
                                    const old_dead = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 3, c0.dst);
                                    if (old_dead) {
                                        const res_dead = try isRegDeadAfter(allocator, unfused, handlers, pc + 3, c1.dst);
                                        const cs1: u32 = @as(u32, @bitCast(c0.imm32)) % 64;
                                        const cs2: u32 = @as(u32, @bitCast(c2.imm32)) % 64;
                                        const extra_val: u32 = cs1 | (cs2 << 8) | (@as(u32, @intFromEnum(ak)) << 16);
                                        fused_list.append(allocator, .{
                                            .op = @intFromEnum(Op.super_field_inc_ic),
                                            .phys_cost = 3,
                                            .dst = if (res_dead) 0xFFFF else c1.dst,
                                            .a = c0.a,
                                            .b = other_reg,
                                            .imm32 = @intCast(c0.b),
                                            .extra = extra_val,
                                        }) catch return error.OutOfMemory;
                                        meta_list.append(allocator, .{
                                            .orig_pc = @intCast(pc),
                                            .trap_phys_cost = 1,
                                            .sub_op_count = 3,
                                        }) catch return error.OutOfMemory;
                                        for (0..3) |j| orig_to_fused[pc + j] = f_idx;
                                        hist.field_inc_ic += 1;
                                        pc += 3;
                                        continue;
                                    }
                                }
                            }
                        }

                        // Pattern 5: `field_get(tmp, obj, fidx) + arith(res, other, tmp) [+ mov]`
                        const mov_dst_opt = try maybeCoalesceTrailingMov(allocator, unfused, handlers, is_target, pc + 2, c1.dst, c0.dst);
                        const tmp_dead_2 = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                        if (mov_dst_opt != null or tmp_dead_2) {
                            const consumed: usize = if (mov_dst_opt != null) 3 else 2;
                            const final_dst = mov_dst_opt orelse c1.dst;
                            const cslot: u32 = @as(u32, @bitCast(c0.imm32)) % 64;
                            const extra_val: u32 = cslot | (@as(u32, @intFromEnum(ak)) << 8) | (if (lhs_is_field) @as(u32, 1 << 16) else 0);
                            fused_list.append(allocator, .{
                                .op = @intFromEnum(Op.super_field_get_ic_arith),
                                .phys_cost = @intCast(consumed),
                                .dst = final_dst,
                                .a = c0.a,
                                .b = other_reg,
                                .imm32 = @intCast(c0.b),
                                .extra = extra_val,
                            }) catch return error.OutOfMemory;
                            meta_list.append(allocator, .{
                                .orig_pc = @intCast(pc),
                                .trap_phys_cost = 1,
                                .sub_op_count = @intCast(consumed),
                            }) catch return error.OutOfMemory;
                            for (0..consumed) |j| orig_to_fused[pc + j] = f_idx;
                            hist.field_get_ic_arith += 1;
                            pc += consumed;
                            continue;
                        }
                    }
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 6: ECS SoA column load + scalar arith [+ mov]
        // ----------------------------------------------------------------
        if (c0.op == @intFromEnum(Op.ecs_col_get) and pc + 2 <= n) {
            const c1 = unfused[pc + 1];
            if (decodeArithKind(c1.op)) |ak| {
                const lhs_is_col = (c1.a == c0.dst and c1.b != c0.dst);
                const rhs_is_col = (c1.b == c0.dst and c1.a != c0.dst);
                if (lhs_is_col or rhs_is_col) {
                    if (is_target[pc + 1]) {
                        skipped_by_target += 1;
                    } else {
                        const other_reg = if (lhs_is_col) c1.b else c1.a;
                        const mov_dst_opt = try maybeCoalesceTrailingMov(allocator, unfused, handlers, is_target, pc + 2, c1.dst, c0.dst);
                        const tmp_dead_2 = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                        if (mov_dst_opt != null or tmp_dead_2) {
                            const consumed: usize = if (mov_dst_opt != null) 3 else 2;
                            const final_dst = mov_dst_opt orelse c1.dst;
                            const extra_val: u32 = @as(u32, other_reg) | (@as(u32, @intFromEnum(ak)) << 16) | (if (lhs_is_col) @as(u32, 1 << 24) else 0);
                            fused_list.append(allocator, .{
                                .op = @intFromEnum(Op.super_ecs_col_get_arith),
                                .phys_cost = @intCast(consumed),
                                .dst = final_dst,
                                .a = c0.a,
                                .b = c0.b,
                                .imm32 = c0.imm32,
                                .extra = extra_val,
                            }) catch return error.OutOfMemory;
                            meta_list.append(allocator, .{
                                .orig_pc = @intCast(pc),
                                .trap_phys_cost = 1,
                                .sub_op_count = @intCast(consumed),
                            }) catch return error.OutOfMemory;
                            for (0..consumed) |j| orig_to_fused[pc + j] = f_idx;
                            hist.ecs_col_get_arith += 1;
                            pc += consumed;
                            continue;
                        }
                    }
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 7: Local Span / Array indexed get + add [+ mov]
        // ----------------------------------------------------------------
        if (c0.op == @intFromEnum(Op.array_get) and pc + 2 <= n) {
            const c1 = unfused[pc + 1];
            if (decodeAddKind(c1.op)) |add_k| {
                const rhs_match = (c1.b == c0.dst and c1.a != c0.dst);
                const lhs_match = (c1.a == c0.dst and c1.b != c0.dst);
                if (rhs_match or lhs_match) {
                    if (is_target[pc + 1]) {
                        skipped_by_target += 1;
                    } else {
                        const acc_reg = if (rhs_match) c1.a else c1.b;
                        const mov_dst_opt = try maybeCoalesceTrailingMov(allocator, unfused, handlers, is_target, pc + 2, c1.dst, c0.dst);
                        const tmp_dead_2 = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                        if (mov_dst_opt != null or tmp_dead_2) {
                            const consumed: usize = if (mov_dst_opt != null) 3 else 2;
                            const final_dst = mov_dst_opt orelse c1.dst;
                            const extra_val: u32 = @as(u32, add_k) | (if (lhs_match) @as(u32, 1 << 8) else 0);
                            fused_list.append(allocator, .{
                                .op = @intFromEnum(Op.super_span_get_add),
                                .phys_cost = @intCast(consumed),
                                .dst = final_dst,
                                .a = c0.a,
                                .b = c0.b,
                                .imm32 = @intCast(acc_reg),
                                .extra = extra_val,
                            }) catch return error.OutOfMemory;
                            meta_list.append(allocator, .{
                                .orig_pc = @intCast(pc),
                                .trap_phys_cost = 1,
                                .sub_op_count = @intCast(consumed),
                            }) catch return error.OutOfMemory;
                            for (0..consumed) |j| orig_to_fused[pc + j] = f_idx;
                            hist.span_get_add += 1;
                            pc += consumed;
                            continue;
                        }
                    }
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 8: Constant-index Span / Array get (`const_i32|const_u32 + array_get`)
        // ----------------------------------------------------------------
        const is_const_nonneg_idx =
            (c0.op == @intFromEnum(Op.const_i32) and c0.imm32 >= 0) or
            (c0.op == @intFromEnum(Op.const_u32) and @as(u32, @bitCast(c0.imm32)) <= 0x7FFF_FFFF);
        if (is_const_nonneg_idx and pc + 2 <= n) {
            const c1 = unfused[pc + 1];
            if (c1.op == @intFromEnum(Op.array_get) and c1.b == c0.dst and c1.a != c0.dst) {
                if (is_target[pc + 1]) {
                    skipped_by_target += 1;
                } else {
                    const tmp_dead = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                    if (tmp_dead) {
                        fused_list.append(allocator, .{
                            .op = @intFromEnum(Op.super_span_get_const),
                            .phys_cost = 2,
                            .dst = c1.dst,
                            .a = c1.a,
                            .b = 0,
                            .imm32 = c0.imm32,
                            .extra = 0,
                        }) catch return error.OutOfMemory;
                        meta_list.append(allocator, .{
                            .orig_pc = @intCast(pc),
                            .trap_phys_cost = 2,
                            .sub_op_count = 2,
                        }) catch return error.OutOfMemory;
                        orig_to_fused[pc] = f_idx;
                        orig_to_fused[pc + 1] = f_idx;
                        hist.span_get_const += 1;
                        pc += 2;
                        continue;
                    }
                }
            } else if (c1.op == @intFromEnum(Op.scratch_span_get) and c1.b == c0.dst and c1.a != c0.dst and !is_target[pc + 1]) {
                const tmp_dead = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                if (tmp_dead) {
                    fused_list.append(allocator, .{
                        .op = @intFromEnum(Op.scratch_span_get),
                        .phys_cost = 2,
                        .dst = c1.dst,
                        .a = c1.a,
                        .b = 0,
                        .imm32 = c0.imm32,
                        .extra = SCRATCH_GET_EXTRA_CONST_IDX,
                    }) catch return error.OutOfMemory;
                    meta_list.append(allocator, .{
                        .orig_pc = @intCast(pc),
                        .trap_phys_cost = 0,
                        .sub_op_count = 2,
                    }) catch return error.OutOfMemory;
                    orig_to_fused[pc] = f_idx;
                    orig_to_fused[pc + 1] = f_idx;
                    hist.span_get_const += 1;
                    pc += 2;
                    continue;
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 8B: Constant sub-32 integer wrap `(const_i32|const_u32) + int_wrap(±8|±16|±32)`
        // ----------------------------------------------------------------
        if ((c0.op == @intFromEnum(Op.const_i32) or c0.op == @intFromEnum(Op.const_u32)) and pc + 2 <= n) {
            const c1w = unfused[pc + 1];
            if (c1w.op == @intFromEnum(Op.int_wrap) and c1w.a == c0.dst and !is_target[pc + 1]) {
                const w_imm = c1w.imm32;
                if (w_imm == -8 or w_imm == -16 or w_imm == -32 or w_imm == 8 or w_imm == 16 or w_imm == 32) {
                    const raw_u32_pre: u32 = @bitCast(c0.imm32);
                    const wrapped_imm_pre: i32 = switch (w_imm) {
                        -8 => @intCast(@as(u8, @truncate(raw_u32_pre))),
                        -16 => @intCast(@as(u16, @truncate(raw_u32_pre))),
                        -32 => @bitCast(raw_u32_pre),
                        8 => @as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw_u32_pre))))),
                        16 => @as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw_u32_pre))))),
                        else => @bitCast(raw_u32_pre),
                    };
                    const tmp_dead = (c1w.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                    if (!tmp_dead and c1w.dst != c0.dst and pc + 3 <= n and !is_target[pc + 2]) {
                        const c2s = unfused[pc + 2];
                        if (c2s.op == @intFromEnum(Op.scratch_span_set) and
                            c2s.dst == c1w.dst and c2s.a != c1w.dst and c2s.b != c1w.dst)
                        {
                            if (try isRegDeadAfter(allocator, unfused, handlers, pc + 3, c1w.dst)) {
                                fused_list.append(allocator, .{
                                    .op = c0.op,
                                    .phys_cost = 1,
                                    .dst = c0.dst,
                                    .a = c0.a,
                                    .b = c0.b,
                                    .imm32 = c0.imm32,
                                    .extra = 0,
                                }) catch return error.OutOfMemory;
                                meta_list.append(allocator, .{
                                    .orig_pc = @intCast(pc),
                                    .trap_phys_cost = 0,
                                    .sub_op_count = 1,
                                }) catch return error.OutOfMemory;
                                orig_to_fused[pc] = f_idx;
                                const f_idx2: u32 = @intCast(fused_list.items.len);
                                fused_list.append(allocator, .{
                                    .op = @intFromEnum(Op.scratch_span_set),
                                    .phys_cost = 2,
                                    .dst = c1w.dst,
                                    .a = c2s.a,
                                    .b = c2s.b,
                                    .imm32 = wrapped_imm_pre,
                                    .extra = SCRATCH_SET_EXTRA_IMM_INT,
                                }) catch return error.OutOfMemory;
                                meta_list.append(allocator, .{
                                    .orig_pc = @intCast(pc + 1),
                                    .trap_phys_cost = 0,
                                    .sub_op_count = 2,
                                }) catch return error.OutOfMemory;
                                orig_to_fused[pc + 1] = f_idx2;
                                orig_to_fused[pc + 2] = f_idx2;
                                hist.add_i32_imm += 1;
                                pc += 3;
                                continue;
                            }
                        }
                    }
                    if (tmp_dead) {
                        const raw_u32: u32 = @bitCast(c0.imm32);
                        const wrapped_imm: i32 = switch (w_imm) {
                            -8 => @intCast(@as(u8, @truncate(raw_u32))),
                            -16 => @intCast(@as(u16, @truncate(raw_u32))),
                            -32 => @bitCast(raw_u32),
                            8 => @as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw_u32))))),
                            16 => @as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw_u32))))),
                            else => @bitCast(raw_u32),
                        };
                        if (pc + 3 <= n and !is_target[pc + 2]) {
                            const c2s = unfused[pc + 2];
                            if (c2s.op == @intFromEnum(Op.scratch_span_set) and
                                c2s.dst == c1w.dst and c2s.a != c1w.dst and c2s.b != c1w.dst and
                                c2s.a != c0.dst and c2s.b != c0.dst)
                            {
                                if (try isRegDeadAfter(allocator, unfused, handlers, pc + 3, c1w.dst)) {
                                    fused_list.append(allocator, .{
                                        .op = @intFromEnum(Op.scratch_span_set),
                                        .phys_cost = 3,
                                        .dst = c1w.dst,
                                        .a = c2s.a,
                                        .b = c2s.b,
                                        .imm32 = wrapped_imm,
                                        .extra = SCRATCH_SET_EXTRA_IMM_INT,
                                    }) catch return error.OutOfMemory;
                                    meta_list.append(allocator, .{
                                        .orig_pc = @intCast(pc),
                                        .trap_phys_cost = 0,
                                        .sub_op_count = 3,
                                    }) catch return error.OutOfMemory;
                                    orig_to_fused[pc] = f_idx;
                                    orig_to_fused[pc + 1] = f_idx;
                                    orig_to_fused[pc + 2] = f_idx;
                                    hist.add_i32_imm += 1;
                                    pc += 3;
                                    continue;
                                }
                            }
                        }
                        fused_list.append(allocator, .{
                            .op = if (w_imm < 0) @intFromEnum(Op.const_u32) else @intFromEnum(Op.const_i32),
                            .phys_cost = 2,
                            .dst = c1w.dst,
                            .a = 0,
                            .b = 0,
                            .imm32 = wrapped_imm,
                            .extra = 0,
                        }) catch return error.OutOfMemory;
                        meta_list.append(allocator, .{
                            .orig_pc = @intCast(pc),
                            .trap_phys_cost = 0,
                            .sub_op_count = 2,
                        }) catch return error.OutOfMemory;
                        orig_to_fused[pc] = f_idx;
                        orig_to_fused[pc + 1] = f_idx;
                        hist.add_i32_imm += 1;
                        pc += 2;
                        continue;
                    }
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 9 & 10: Local i32/u32 immediate add / sub / mul [+ mov | int_wrap(-32)]
        // ----------------------------------------------------------------
        if ((c0.op == @intFromEnum(Op.const_i32) or c0.op == @intFromEnum(Op.const_u32)) and pc + 2 <= n) {
            const c1 = unfused[pc + 1];
            if (c1.op == @intFromEnum(Op.add_i32) or c1.op == @intFromEnum(Op.sub_i32) or c1.op == @intFromEnum(Op.mul_i32)) {
                const rhs_match = (c1.b == c0.dst and c1.a != c0.dst);
                const lhs_match = (c1.a == c0.dst and c1.b != c0.dst);
                if (rhs_match or lhs_match) {
                    if (is_target[pc + 1]) {
                        skipped_by_target += 1;
                    } else {
                        const other_reg = if (rhs_match) c1.a else c1.b;
                        const wrap_u32_dst = try maybeCoalesceTrailingWrapU32(allocator, unfused, handlers, is_target, pc + 2, c1.dst, c0.dst);
                        const chk_u32_dst = if (wrap_u32_dst == null)
                            try maybeCoalesceTrailingCheckedU32(allocator, unfused, handlers, is_target, pc + 2, c1.dst, c0.dst)
                        else
                            null;
                        const mov_dst_opt = if (wrap_u32_dst == null and chk_u32_dst == null)
                            try maybeCoalesceTrailingMov(allocator, unfused, handlers, is_target, pc + 2, c1.dst, c0.dst)
                        else
                            null;
                        const tmp_dead_2 = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                        if (wrap_u32_dst != null or chk_u32_dst != null or mov_dst_opt != null or tmp_dead_2) {
                            const is_u32_out = (wrap_u32_dst != null);
                            const is_chk_u32_out = (chk_u32_dst != null);
                            const consumed: usize = if (is_u32_out or is_chk_u32_out or mov_dst_opt != null) 3 else 2;
                            const final_dst = wrap_u32_dst orelse (chk_u32_dst orelse (mov_dst_opt orelse c1.dst));
                            const u32_flag: u32 = if (is_u32_out) SUPER_ARITH_EXTRA_U32_OUT else if (is_chk_u32_out) SUPER_ARITH_EXTRA_CHECKED_U32_OUT else 0;
                            if (c1.op == @intFromEnum(Op.add_i32)) {
                                fused_list.append(allocator, .{
                                    .op = @intFromEnum(Op.super_add_i32_imm),
                                    .phys_cost = @intCast(consumed),
                                    .dst = final_dst,
                                    .a = other_reg,
                                    .b = c0.dst,
                                    .imm32 = c0.imm32,
                                    .extra = u32_flag,
                                }) catch return error.OutOfMemory;
                                hist.add_i32_imm += 1;
                            } else {
                                const mode: u32 = if (c1.op == @intFromEnum(Op.mul_i32))
                                    2
                                else if (rhs_match)
                                    0
                                else
                                    1;
                                fused_list.append(allocator, .{
                                    .op = @intFromEnum(Op.super_sub_mul_i32_imm),
                                    .phys_cost = @intCast(consumed),
                                    .dst = final_dst,
                                    .a = other_reg,
                                    .b = c0.dst,
                                    .imm32 = c0.imm32,
                                    .extra = mode | u32_flag,
                                }) catch return error.OutOfMemory;
                                hist.sub_mul_i32_imm += 1;
                            }
                            meta_list.append(allocator, .{
                                .orig_pc = @intCast(pc),
                                .trap_phys_cost = 0,
                                .sub_op_count = @intCast(consumed),
                            }) catch return error.OutOfMemory;
                            for (0..consumed) |j| orig_to_fused[pc + j] = f_idx;
                            pc += consumed;
                            continue;
                        }
                    }
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 10B: 2-stage same-domain scalar arithmetic chain `[+ mov]`
        // ----------------------------------------------------------------
        if (decodeArithKind(c0.op)) |ak0| {
            if (pc + 2 <= n) {
                const c1 = unfused[pc + 1];
                if (decodeArithKind(c1.op)) |ak1| {
                    if (arithDomain(ak0) == arithDomain(ak1)) {
                        const both_t0 = (c1.a == c0.dst and c1.b == c0.dst);
                        const lhs_is_t0 = (c1.a == c0.dst and c1.b != c0.dst);
                        const rhs_is_t0 = (c1.b == c0.dst and c1.a != c0.dst);
                        if (both_t0 or lhs_is_t0 or rhs_is_t0) {
                            if (is_target[pc + 1]) {
                                skipped_by_target += 1;
                            } else {
                                const z_reg: u16 = if (both_t0) 0 else if (lhs_is_t0) c1.b else c1.a;
                                const mov_dst_opt = try maybeCoalesceTrailingMov(allocator, unfused, handlers, is_target, pc + 2, c1.dst, c0.dst);
                                const tmp_dead_2 = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                                if (mov_dst_opt != null or tmp_dead_2) {
                                    const consumed: usize = if (mov_dst_opt != null) 3 else 2;
                                    const final_dst = mov_dst_opt orelse c1.dst;
                                    const extra_val: u32 =
                                        @as(u32, @intFromEnum(ak0)) |
                                        (@as(u32, @intFromEnum(ak1)) << 4) |
                                        (if (lhs_is_t0) @as(u32, 1 << 8) else 0) |
                                        (if (both_t0) @as(u32, 1 << 9) else 0);
                                    fused_list.append(allocator, .{
                                        .op = @intFromEnum(Op.super_arith2),
                                        .phys_cost = @intCast(consumed),
                                        .dst = final_dst,
                                        .a = c0.a,
                                        .b = c0.b,
                                        .imm32 = @intCast(z_reg),
                                        .extra = extra_val,
                                    }) catch return error.OutOfMemory;
                                    meta_list.append(allocator, .{
                                        .orig_pc = @intCast(pc),
                                        .trap_phys_cost = 0,
                                        .sub_op_count = @intCast(consumed),
                                    }) catch return error.OutOfMemory;
                                    for (0..consumed) |j| orig_to_fused[pc + j] = f_idx;
                                    hist.arith2 += 1;
                                    pc += consumed;
                                    continue;
                                }
                            }
                        }
                    }
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 11: Local scalar register arith + mov | int_wrap(-32) (`acc += x` / `k = k + i`)
        // ----------------------------------------------------------------
        if (decodeArithKind(c0.op)) |ak| {
            const can_wrap_u32 = (ak == .add_i32 or ak == .sub_i32 or ak == .mul_i32);
            if (pc + 2 <= n and unfused[pc + 1].a == c0.dst and
                (unfused[pc + 1].op == @intFromEnum(Op.mov) or
                    (can_wrap_u32 and unfused[pc + 1].op == @intFromEnum(Op.int_wrap) and unfused[pc + 1].imm32 == -32) or
                    (can_wrap_u32 and unfused[pc + 1].op == @intFromEnum(Op.conv_scalar) and unfused[pc + 1].imm32 == @intFromEnum(bc.ConvCode.checked_to_u32))))
            {
                if (is_target[pc + 1]) {
                    skipped_by_target += 1;
                } else {
                    const c1 = unfused[pc + 1];
                    const is_u32_wrap = (c1.op == @intFromEnum(Op.int_wrap));
                    const is_u32_chk = (c1.op == @intFromEnum(Op.conv_scalar));
                    const tmp_dead = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                    if (tmp_dead) {
                        const u32_extra: u32 = if (is_u32_wrap) SUPER_ARITH_EXTRA_U32_OUT else if (is_u32_chk) SUPER_ARITH_EXTRA_CHECKED_U32_OUT else 0;
                        fused_list.append(allocator, .{
                            .op = @intFromEnum(Op.super_local_arith_mov),
                            .phys_cost = 2,
                            .dst = c1.dst,
                            .a = c0.a,
                            .b = c0.b,
                            .imm32 = 0,
                            .extra = @as(u32, @intFromEnum(ak)) | u32_extra,
                        }) catch return error.OutOfMemory;
                        meta_list.append(allocator, .{
                            .orig_pc = @intCast(pc),
                            .trap_phys_cost = 0,
                            .sub_op_count = 2,
                        }) catch return error.OutOfMemory;
                        orig_to_fused[pc] = f_idx;
                        orig_to_fused[pc + 1] = f_idx;
                        hist.local_arith_mov += 1;
                        pc += 2;
                        continue;
                    }
                }
            }
        }

        // ----------------------------------------------------------------
        // Pattern 13: In-place element swap (`a[i], a[j] = a[j], a[i]`) for GcArray & ScratchSpan
        // ----------------------------------------------------------------
        if (pc + 4 <= n) {
            var conv_sw: usize = 0;
            var sw_cu0: u16 = 0xFFFF;
            var sw_s0: u16 = 0xFFFF;
            var sw_cu1: u16 = 0xFFFF;
            var sw_s1: u16 = 0xFFFF;
            if (c0.op == @intFromEnum(Op.conv_scalar) and c0.imm32 == @intFromEnum(bc.ConvCode.checked_to_u32)) {
                conv_sw = 1;
                sw_cu0 = c0.dst;
                sw_s0 = c0.a;
                if (pc + 1 < n and !is_target[pc + 1]) {
                    const c1sw = unfused[pc + 1];
                    if (c1sw.op == @intFromEnum(Op.conv_scalar) and c1sw.imm32 == @intFromEnum(bc.ConvCode.checked_to_u32) and
                        c1sw.dst != sw_cu0 and c1sw.a != sw_cu0)
                    {
                        conv_sw = 2;
                        sw_cu1 = c1sw.dst;
                        sw_s1 = c1sw.a;
                    }
                }
            }
            var try_sw: usize = conv_sw;
            var fused_swap = false;
            while (true) {
                const g_pc = pc + try_sw;
                const end_sw = g_pc + 4;
                if (end_sw <= n and !anyTargetInRange(is_target, pc + 1, end_sw)) {
                    const g0 = unfused[g_pc];
                    const g1 = unfused[g_pc + 1];
                    const s0 = unfused[g_pc + 2];
                    const s1 = unfused[g_pc + 3];
                    const is_arr = (try_sw == 0 and
                        g0.op == @intFromEnum(Op.array_get) and g1.op == @intFromEnum(Op.array_get) and
                        s0.op == @intFromEnum(Op.array_set) and s1.op == @intFromEnum(Op.array_set));
                    const is_sc = (g0.op == @intFromEnum(Op.scratch_span_get) and g1.op == @intFromEnum(Op.scratch_span_get) and
                        s0.op == @intFromEnum(Op.scratch_span_set) and s1.op == @intFromEnum(Op.scratch_span_set));
                    if ((is_arr or is_sc) and g1.a == g0.a and s0.a == g0.a and s1.a == g0.a) {
                        const tmp = g0.dst;
                        const t2 = g1.dst;
                        const arr_r = g0.a;
                        const raw_i = g0.b;
                        const raw_j = g1.b;
                        const store_ok = (s0.b == raw_i and s0.dst == t2 and s1.b == raw_j and s1.dst == tmp) or
                            (s0.b == raw_j and s0.dst == tmp and s1.b == raw_i and s1.dst == t2);
                        const distinct_ok = tmp != t2 and tmp != arr_r and tmp != raw_i and tmp != raw_j and
                            t2 != arr_r and t2 != raw_i and t2 != raw_j;
                        if (store_ok and distinct_ok) {
                            var used0 = false;
                            var used1 = false;
                            var i_reg = raw_i;
                            if (try_sw >= 2 and raw_i == sw_cu1) {
                                i_reg = sw_s1;
                                used1 = true;
                            } else if (try_sw >= 1 and raw_i == sw_cu0) {
                                i_reg = sw_s0;
                                used0 = true;
                            }
                            var j_reg = raw_j;
                            if (try_sw >= 2 and raw_j == sw_cu1) {
                                j_reg = sw_s1;
                                used1 = true;
                            } else if (try_sw >= 1 and raw_j == sw_cu0) {
                                j_reg = sw_s0;
                                used0 = true;
                            }
                            const spans_ok = (try_sw < 1 or arr_r != sw_cu0) and (try_sw < 2 or arr_r != sw_cu1);
                            const convs_ok = (try_sw < 1 or used0) and (try_sw < 2 or used1);
                            if (spans_ok and convs_ok) {
                                var dead_ok = try isRegDeadAfter(allocator, unfused, handlers, end_sw, tmp);
                                if (dead_ok) dead_ok = try isRegDeadAfter(allocator, unfused, handlers, end_sw, t2);
                                if (dead_ok and try_sw >= 1 and sw_cu0 != tmp and sw_cu0 != t2) {
                                    dead_ok = try isRegDeadAfter(allocator, unfused, handlers, end_sw, sw_cu0);
                                }
                                if (dead_ok and try_sw >= 2 and sw_cu1 != tmp and sw_cu1 != t2) {
                                    dead_ok = try isRegDeadAfter(allocator, unfused, handlers, end_sw, sw_cu1);
                                }
                                if (dead_ok) {
                                    const consumed_sw = try_sw + 4;
                                    fused_list.append(allocator, .{
                                        .op = @intFromEnum(Op.array_set),
                                        .phys_cost = @intCast(consumed_sw),
                                        .dst = j_reg,
                                        .a = arr_r,
                                        .b = i_reg,
                                        .imm32 = 0,
                                        .extra = ARRAY_SET_EXTRA_SWAP | (if (is_sc) ARRAY_SET_EXTRA_SWAP_SCRATCH else 0),
                                    }) catch return error.OutOfMemory;
                                    meta_list.append(allocator, .{
                                        .orig_pc = @intCast(pc),
                                        .trap_phys_cost = 0,
                                        .sub_op_count = @intCast(consumed_sw),
                                    }) catch return error.OutOfMemory;
                                    for (0..consumed_sw) |j| orig_to_fused[pc + j] = f_idx;
                                    hist.local_arith_mov += 1;
                                    pc += consumed_sw;
                                    fused_swap = true;
                                    break;
                                }
                            }
                        }
                    }
                }
                if (try_sw == 0) break;
                try_sw -= 1;
            }
            if (fused_swap) continue;
        }

        // ----------------------------------------------------------------
        // Pattern 12: ScratchSpan immediate int store `(const_i32|const_u32) + scratch_span_set`
        // and ScratchSpan element copy `scratch_span_get + scratch_span_set`
        // ----------------------------------------------------------------
        if ((c0.op == @intFromEnum(Op.const_i32) or c0.op == @intFromEnum(Op.const_u32)) and pc + 2 <= n) {
            const c1s = unfused[pc + 1];
            if (c1s.op == @intFromEnum(Op.scratch_span_set) and
                c1s.dst == c0.dst and c1s.a != c0.dst and c1s.b != c0.dst and
                !is_target[pc + 1])
            {
                if (try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst)) {
                    fused_list.append(allocator, .{
                        .op = @intFromEnum(Op.scratch_span_set),
                        .phys_cost = 2,
                        .dst = c0.dst,
                        .a = c1s.a,
                        .b = c1s.b,
                        .imm32 = c0.imm32,
                        .extra = SCRATCH_SET_EXTRA_IMM_INT,
                    }) catch return error.OutOfMemory;
                    meta_list.append(allocator, .{
                        .orig_pc = @intCast(pc),
                        .trap_phys_cost = 0,
                        .sub_op_count = 2,
                    }) catch return error.OutOfMemory;
                    orig_to_fused[pc] = f_idx;
                    orig_to_fused[pc + 1] = f_idx;
                    hist.add_i32_imm += 1;
                    pc += 2;
                    continue;
                }
            }
        }
        if (c0.op == @intFromEnum(Op.mov) and pc + 2 <= n) {
            const c1s = unfused[pc + 1];
            if (c1s.op == @intFromEnum(Op.scratch_span_set) and
                c1s.dst == c0.dst and c1s.a != c0.dst and c1s.b != c0.dst and
                !is_target[pc + 1])
            {
                if (try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst)) {
                    fused_list.append(allocator, .{
                        .op = @intFromEnum(Op.scratch_span_set),
                        .phys_cost = 2,
                        .dst = c0.a,
                        .a = c1s.a,
                        .b = c1s.b,
                        .imm32 = 0,
                        .extra = 0,
                    }) catch return error.OutOfMemory;
                    meta_list.append(allocator, .{
                        .orig_pc = @intCast(pc),
                        .trap_phys_cost = 1,
                        .sub_op_count = 2,
                    }) catch return error.OutOfMemory;
                    orig_to_fused[pc] = f_idx;
                    orig_to_fused[pc + 1] = f_idx;
                    hist.local_arith_mov += 1;
                    pc += 2;
                    continue;
                }
            }
        }
        // 2/3/4-op `[conv_scalar(checked_to_u32)] + [conv_scalar(checked_to_u32)] + scratch_span_get + scratch_span_set`
        {
            var conv_cnt: usize = 0;
            var cu0: u16 = 0xFFFF;
            var s0: u16 = 0xFFFF;
            var cu1: u16 = 0xFFFF;
            var s1: u16 = 0xFFFF;
            if (c0.op == @intFromEnum(Op.conv_scalar) and c0.imm32 == @intFromEnum(bc.ConvCode.checked_to_u32)) {
                conv_cnt = 1;
                cu0 = c0.dst;
                s0 = c0.a;
                if (pc + 1 < n and !is_target[pc + 1]) {
                    const c1c = unfused[pc + 1];
                    if (c1c.op == @intFromEnum(Op.conv_scalar) and c1c.imm32 == @intFromEnum(bc.ConvCode.checked_to_u32) and
                        c1c.dst != cu0 and c1c.a != cu0)
                    {
                        conv_cnt = 2;
                        cu1 = c1c.dst;
                        s1 = c1c.a;
                    }
                }
            }
            var try_c: usize = conv_cnt;
            var fused_copy = false;
            while (true) {
                const g_pc = pc + try_c;
                if (g_pc + 2 <= n and !anyTargetInRange(is_target, pc + 1, g_pc + 2)) {
                    const cg = unfused[g_pc];
                    const cs = unfused[g_pc + 1];
                    if (cg.op == @intFromEnum(Op.scratch_span_get) and cs.op == @intFromEnum(Op.scratch_span_set) and
                        cs.dst == cg.dst and cs.a != cg.dst and cs.b != cg.dst)
                    {
                        var used0 = false;
                        var used1 = false;
                        var src_idx_reg = cg.b;
                        if (try_c >= 2 and cg.b == cu1) {
                            src_idx_reg = s1;
                            used1 = true;
                        } else if (try_c >= 1 and cg.b == cu0) {
                            src_idx_reg = s0;
                            used0 = true;
                        }
                        var dst_idx_reg = cs.b;
                        if (try_c >= 2 and cs.b == cu1) {
                            dst_idx_reg = s1;
                            used1 = true;
                        } else if (try_c >= 1 and cs.b == cu0) {
                            dst_idx_reg = s0;
                            used0 = true;
                        }
                        const spans_clean =
                            (try_c < 1 or (cg.a != cu0 and cs.a != cu0)) and
                            (try_c < 2 or (cg.a != cu1 and cs.a != cu1));
                        const all_convs_used = (try_c < 1 or used0) and (try_c < 2 or used1);
                        if (spans_clean and all_convs_used) {
                            const end_copy = g_pc + 2;
                            var dead_ok = try isRegDeadAfter(allocator, unfused, handlers, end_copy, cg.dst);
                            if (dead_ok and try_c >= 1 and cu0 != cg.dst) {
                                dead_ok = try isRegDeadAfter(allocator, unfused, handlers, end_copy, cu0);
                            }
                            if (dead_ok and try_c >= 2 and cu1 != cg.dst) {
                                dead_ok = try isRegDeadAfter(allocator, unfused, handlers, end_copy, cu1);
                            }
                            if (dead_ok) {
                                const consumed_cp = try_c + 2;
                                fused_list.append(allocator, .{
                                    .op = @intFromEnum(Op.scratch_span_set),
                                    .phys_cost = @intCast(consumed_cp),
                                    .dst = cg.a,
                                    .a = cs.a,
                                    .b = dst_idx_reg,
                                    .imm32 = @intCast(src_idx_reg),
                                    .extra = SCRATCH_SET_EXTRA_COPY_SPAN,
                                }) catch return error.OutOfMemory;
                                meta_list.append(allocator, .{
                                    .orig_pc = @intCast(pc),
                                    .trap_phys_cost = 0,
                                    .sub_op_count = @intCast(consumed_cp),
                                }) catch return error.OutOfMemory;
                                for (0..consumed_cp) |j| orig_to_fused[pc + j] = f_idx;
                                hist.span_get_const += 1;
                                pc += consumed_cp;
                                fused_copy = true;
                                break;
                            }
                        }
                    }
                }
                if (try_c == 0) break;
                try_c -= 1;
            }
            if (fused_copy) continue;
        }
        // 2-op `conv_scalar(checked_to_u32) u0, s0 + (scratch_span_get | scratch_span_set)`
        if (c0.op == @intFromEnum(Op.conv_scalar) and c0.imm32 == @intFromEnum(bc.ConvCode.checked_to_u32) and
            pc + 2 <= n and !is_target[pc + 1])
        {
            const c1x = unfused[pc + 1];
            if (c1x.op == @intFromEnum(Op.scratch_span_get) and c1x.b == c0.dst and c1x.a != c0.dst) {
                const u_dead = (c1x.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                if (u_dead) {
                    fused_list.append(allocator, .{
                        .op = @intFromEnum(Op.scratch_span_get),
                        .phys_cost = 2,
                        .dst = c1x.dst,
                        .a = c1x.a,
                        .b = c0.a,
                        .imm32 = 0,
                        .extra = SCRATCH_GET_EXTRA_FUSED_IDX,
                    }) catch return error.OutOfMemory;
                    meta_list.append(allocator, .{
                        .orig_pc = @intCast(pc),
                        .trap_phys_cost = 0,
                        .sub_op_count = 2,
                    }) catch return error.OutOfMemory;
                    orig_to_fused[pc] = f_idx;
                    orig_to_fused[pc + 1] = f_idx;
                    hist.span_get_const += 1;
                    pc += 2;
                    continue;
                }
            } else if (c1x.op == @intFromEnum(Op.scratch_span_set) and c1x.b == c0.dst and c1x.a != c0.dst and c1x.dst != c0.dst) {
                if (try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst)) {
                    fused_list.append(allocator, .{
                        .op = @intFromEnum(Op.scratch_span_set),
                        .phys_cost = 2,
                        .dst = c1x.dst,
                        .a = c1x.a,
                        .b = c0.a,
                        .imm32 = 0,
                        .extra = SCRATCH_SET_EXTRA_FUSED_IDX,
                    }) catch return error.OutOfMemory;
                    meta_list.append(allocator, .{
                        .orig_pc = @intCast(pc),
                        .trap_phys_cost = 0,
                        .sub_op_count = 2,
                    }) catch return error.OutOfMemory;
                    orig_to_fused[pc] = f_idx;
                    orig_to_fused[pc + 1] = f_idx;
                    hist.span_get_const += 1;
                    pc += 2;
                    continue;
                }
            }
        }

        // Unfused passthrough instruction
        fused_list.append(allocator, .{
            .op = c0.op,
            .phys_cost = 1,
            .dst = c0.dst,
            .a = c0.a,
            .b = c0.b,
            .imm32 = c0.imm32,
            .extra = 0,
        }) catch return error.OutOfMemory;
        meta_list.append(allocator, .{
            .orig_pc = @intCast(pc),
            .trap_phys_cost = 0,
            .sub_op_count = 1,
        }) catch return error.OutOfMemory;
        orig_to_fused[pc] = f_idx;
        pc += 1;
    }
    orig_to_fused[n] = @intCast(fused_list.items.len);

    // Remap all jump targets into compacted fused PC space
    for (fused_list.items) |*ins| {
        const op_e: Op = @enumFromInt(ins.op);
        switch (op_e) {
            .br, .cond_br, .super_br_if_eq_imm, .super_br_if_lt_i32, .super_br_if_cmp_i32, .super_fuel_br_if_cmp => {
                ins.imm32 = @intCast(orig_to_fused[@intCast(ins.imm32)]);
            },
            .super_for_inc_lt_backedge, .super_for_inc_imm_backedge => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const stride_bit: u32 = if (op_e == .super_for_inc_lt_backedge) (imm_u & STRIDE_REG_BIT) else 0;
                ins.imm32 = @bitCast(stride_bit | orig_to_fused[imm_u & 0x3FFF]);
                const orig_exit: usize = (ins.extra >> 16) & 0x3FFF;
                const fused_exit: u32 = orig_to_fused[orig_exit];
                const preserved_bits: u32 = ins.extra & 0xC000_FFFF;
                ins.extra = preserved_bits | (fused_exit << 16);
            },
            .guard_fn_id, .guard_shape => {
                if (op_e == .guard_fn_id and ins.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched) and ins.dst == 0xFFFF) {
                    // Synthetic flattening guard: caller `orig_pc` is assigned to `extra` after fusion.
                } else {
                    const orig_fallback: u32 = ins.dst;
                    ins.extra = orig_fallback;
                    ins.dst = @intCast(orig_to_fused[orig_fallback]);
                }
            },
            .macro_branch_loop => {
                ins.dst = @intCast(orig_to_fused[ins.dst]);
            },
            else => {},
        }
    }

    // Allocate 16-byte aligned immutable fused stream (+1 safe sentinel `.ret` for pointer-stepping)
    const f_len = fused_list.items.len;
    const aligned_buf: []align(16) PredecodedInst = if (f_len > 0)
        (allocator.alignedAlloc(PredecodedInst, .@"16", f_len + 1) catch return error.OutOfMemory)
    else
        &.{};
    errdefer if (f_len > 0) allocator.free(aligned_buf);
    if (f_len > 0) {
        @memcpy(aligned_buf[0..f_len], fused_list.items);
        aligned_buf[f_len] = .{
            .op = @intFromEnum(Op.ret),
            .phys_cost = 0,
            .dst = 0,
            .a = 0xFFFF,
            .b = 0,
            .imm32 = 0,
            .extra = 0,
        };
    }

    const owned_meta = allocator.dupe(ColdInstMeta, meta_list.items) catch return error.OutOfMemory;
    errdefer allocator.free(owned_meta);

    const fused_handlers = allocator.alloc(ExceptionHandler, handlers.len) catch return error.OutOfMemory;
    errdefer allocator.free(fused_handlers);
    for (handlers, 0..) |h, i| {
        fused_handlers[i] = .{
            .try_start = orig_to_fused[h.try_start],
            .try_end = orig_to_fused[h.try_end],
            .handler_pc = orig_to_fused[h.handler_pc],
            .is_finally = h.is_finally,
        };
    }

    return .{
        .fused_stream = if (f_len > 0) aligned_buf[0..f_len] else &.{},
        .fused_handlers = fused_handlers,
        .fused_meta = owned_meta,
        .histogram = hist,
        .skipped_by_target = skipped_by_target,
        .has_sentinel = f_len > 0,
    };
}
