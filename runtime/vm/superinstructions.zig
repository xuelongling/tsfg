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
};

pub const FusionOutput = struct {
    fused_stream: []align(16) PredecodedInst,
    fused_handlers: []const ExceptionHandler,
    fused_meta: []const ColdInstMeta,
    histogram: FusionHistogram,
    skipped_by_target: u32,
    has_sentinel: bool = false,
};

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
    dead_regs: [3]u16,
};

fn matchIncSequence(ops: []const DecodedOp, is_target: []const bool, pc: usize) ?IncMatch {
    if (pc + 2 > ops.len) return null;
    const c0 = ops[pc];
    const c1 = ops[pc + 1];
    const is_i32_inc = (c0.op == @intFromEnum(Op.const_i32) and c1.op == @intFromEnum(Op.add_i32));
    const is_u32_inc = (c0.op == @intFromEnum(Op.const_u32) and c1.op == @intFromEnum(Op.add_dyn));
    if (!is_i32_inc and !is_u32_inc) return null;
    if (is_target[pc + 1]) return null;

    if (is_u32_inc) {
        const uval: u32 = @bitCast(c0.imm32);
        if (uval > 32767) return null;
    } else {
        if (c0.imm32 < -32768 or c0.imm32 > 32767) return null;
    }
    const step_i16: i16 = @intCast(c0.imm32);

    const rhs_match = (c1.b == c0.dst and c1.a != c0.dst);
    const lhs_match = (c1.a == c0.dst and c1.b != c0.dst);
    if (!rhs_match and !lhs_match) return null;
    const idx_reg = if (rhs_match) c1.a else c1.b;

    var out = IncMatch{
        .idx_reg = idx_reg,
        .step_i16 = step_i16,
        .is_u32 = is_u32_inc,
        .len = 2,
        .dead_count = 0,
        .dead_regs = [_]u16{0} ** 3,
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
    const kind = decodeCmpKind(c0.op) orelse return null;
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
    var fused_list: std.ArrayListUnmanaged(PredecodedInst) = .empty;
    defer fused_list.deinit(allocator);
    var meta_list: std.ArrayListUnmanaged(ColdInstMeta) = .empty;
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
                                    (cb.kind == .lt_u32 or cb.kind == .le_u32)
                                else
                                    (cb.kind == .lt_i32 or cb.kind == .le_i32);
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
                                            const is_le: u32 = if (cb.kind == .le_i32 or cb.kind == .le_u32) 1 else 0;
                                            const u32_bit: u32 = if (inc.is_u32) 1 else 0;
                                            const consumed = inc.len + 1;
                                            const total_phys = consumed + 1 + cb.len;
                                            const trap_phys: u8 = @intCast(consumed + 1); // inc + br + fuel(2)
                                            const extra_val: u32 =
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
                            (cb.kind == .lt_u32 or cb.kind == .le_u32)
                        else
                            (cb.kind == .lt_i32 or cb.kind == .le_i32);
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
                                const is_le: u32 = if (cb.kind == .le_i32 or cb.kind == .le_u32) 1 else 0;
                                const u32_bit: u32 = if (inc.is_u32) 1 else 0;
                                const fuel_bit: u32 = if (has_fuel) 1 else 0;
                                const consumed = end_pc - pc;
                                const trap_phys: u8 = if (has_fuel) @intCast(inc.len + 1) else 0;
                                const extra_val: u32 =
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
        // Pattern 2: Metered loop header `fuel(2) + cmp + [bool_not +] cond_br`
        // ----------------------------------------------------------------
        if (c0.op == @intFromEnum(Op.fuel) and c0.a == 2 and pc + 3 <= n) {
            if (is_target[pc + 1]) {
                if (decodeCmpKind(unfused[pc + 1].op) != null) skipped_by_target += 1;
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
            }
        }

        // ----------------------------------------------------------------
        // Pattern 9 & 10: Local i32 immediate add / sub / mul [+ mov]
        // ----------------------------------------------------------------
        if (c0.op == @intFromEnum(Op.const_i32) and pc + 2 <= n) {
            const c1 = unfused[pc + 1];
            if (c1.op == @intFromEnum(Op.add_i32) or c1.op == @intFromEnum(Op.sub_i32) or c1.op == @intFromEnum(Op.mul_i32)) {
                const rhs_match = (c1.b == c0.dst and c1.a != c0.dst);
                const lhs_match = (c1.a == c0.dst and c1.b != c0.dst);
                if (rhs_match or lhs_match) {
                    if (is_target[pc + 1]) {
                        skipped_by_target += 1;
                    } else {
                        const other_reg = if (rhs_match) c1.a else c1.b;
                        const mov_dst_opt = try maybeCoalesceTrailingMov(allocator, unfused, handlers, is_target, pc + 2, c1.dst, c0.dst);
                        const tmp_dead_2 = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                        if (mov_dst_opt != null or tmp_dead_2) {
                            const consumed: usize = if (mov_dst_opt != null) 3 else 2;
                            const final_dst = mov_dst_opt orelse c1.dst;
                            if (c1.op == @intFromEnum(Op.add_i32)) {
                                fused_list.append(allocator, .{
                                    .op = @intFromEnum(Op.super_add_i32_imm),
                                    .phys_cost = @intCast(consumed),
                                    .dst = final_dst,
                                    .a = other_reg,
                                    .b = c0.dst,
                                    .imm32 = c0.imm32,
                                    .extra = 0,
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
                                    .extra = mode,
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
        // Pattern 11: Local scalar register arith + mov (`acc += x` / `acc *= x`)
        // ----------------------------------------------------------------
        if (decodeArithKind(c0.op)) |ak| {
            if (pc + 2 <= n and unfused[pc + 1].op == @intFromEnum(Op.mov) and unfused[pc + 1].a == c0.dst) {
                if (is_target[pc + 1]) {
                    skipped_by_target += 1;
                } else {
                    const c1 = unfused[pc + 1];
                    const tmp_dead = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                    if (tmp_dead) {
                        fused_list.append(allocator, .{
                            .op = @intFromEnum(Op.super_local_arith_mov),
                            .phys_cost = 2,
                            .dst = c1.dst,
                            .a = c0.a,
                            .b = c0.b,
                            .imm32 = 0,
                            .extra = @intFromEnum(ak),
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
            .br, .cond_br, .super_br_if_lt_i32, .super_br_if_cmp_i32, .super_fuel_br_if_cmp => {
                ins.imm32 = @intCast(orig_to_fused[@intCast(ins.imm32)]);
            },
            .super_for_inc_lt_backedge => {
                ins.imm32 = @intCast(orig_to_fused[@intCast(ins.imm32)]);
                const orig_exit: usize = (ins.extra >> 16) & 0x3FFF;
                const fused_exit: u32 = orig_to_fused[orig_exit];
                const preserved_bits: u32 = ins.extra & 0xC000_FFFF;
                ins.extra = preserved_bits | (fused_exit << 16);
            },
            .guard_fn_id, .guard_shape => {
                const orig_fallback: u32 = ins.dst;
                ins.extra = orig_fallback;
                ins.dst = @intCast(orig_to_fused[orig_fallback]);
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
