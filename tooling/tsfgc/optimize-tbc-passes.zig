// SPDX-License-Identifier: MIT
//! Offline Bytecode PGO Rewrite Passes (Macro Collapsing `176..183`, Branch Peephole,
//! and Local Register Compaction `param_count .. reg_count - 1`) for `tsfgc optimize-tbc`.

const std = @import("std");
const rt = @import("tsfg_runtime");

const bc = rt.bytecode;
const predecode = rt.vm.predecode;

pub const OptLoc = struct {
    has_loc: bool = false,
    file_id: u16 = 0,
    line: u32 = 0,
    column: u32 = 0,
};

pub const OptOp = struct {
    op: bc.Op,
    dst: u16 = 0,
    a: u16 = 0,
    b: u16 = 0,
    imm32: i32 = 0,
    span: bc.SourceSpan = .{ .start = 0, .end = 1 },
    loc: OptLoc = .{},
    weight: u64 = 1,
    target_resolved: bool = false,
};

pub const PassCounters = struct {
    macros_emitted: u32 = 0,
    regs_compacted: u32 = 0,
};

pub fn buildTargetFlags(allocator: std.mem.Allocator, ops: []const OptOp, handlers: []const bc.ExceptionHandler) ![]bool {
    const is_target = try allocator.alloc(bool, ops.len);
    @memset(is_target, false);
    if (ops.len == 0) return is_target;
    is_target[0] = true;
    for (handlers) |h| {
        if (h.try_start < ops.len) is_target[h.try_start] = true;
        if (h.try_end < ops.len) is_target[h.try_end] = true;
        if (h.handler_pc < ops.len) is_target[h.handler_pc] = true;
    }
    for (ops) |ins| {
        switch (ins.op) {
            .br, .cond_br => {
                if (ins.imm32 >= 0 and @as(usize, @intCast(ins.imm32)) < ops.len) {
                    is_target[@intCast(ins.imm32)] = true;
                }
            },
            .guard_fn_id, .guard_shape, .macro_branch_loop => {
                if (ins.dst < ops.len) is_target[ins.dst] = true;
            },
            else => {},
        }
    }
    return is_target;
}

pub fn remapUnresolvedTargetsAndHandlers(
    ops: []OptOp,
    handlers: []bc.ExceptionHandler,
    old_to_new: []const u32,
) void {
    for (ops) |*ins| {
        if (ins.target_resolved) {
            ins.target_resolved = false;
            continue;
        }
        switch (ins.op) {
            .br, .cond_br => {
                ins.imm32 = @intCast(old_to_new[@intCast(ins.imm32)]);
            },
            .guard_fn_id, .guard_shape, .macro_branch_loop => {
                ins.dst = @intCast(old_to_new[ins.dst]);
            },
            else => {},
        }
    }
    for (handlers) |*h| {
        h.try_start = old_to_new[h.try_start];
        h.try_end = old_to_new[h.try_end];
        h.handler_pc = old_to_new[h.handler_pc];
    }
}

fn toDecodedSlice(allocator: std.mem.Allocator, ops: []const OptOp) ![]bc.DecodedOp {
    const dec = try allocator.alloc(bc.DecodedOp, ops.len);
    for (ops, 0..) |o, i| {
        dec[i] = .{
            .op = @intFromEnum(o.op),
            .dst = o.dst,
            .a = o.a,
            .b = o.b,
            .imm32 = o.imm32,
            .aux = @intCast(i),
        };
    }
    return dec;
}

fn isDead(allocator: std.mem.Allocator, dec: []const bc.DecodedOp, handlers: []const bc.ExceptionHandler, pc: usize, reg: u16) !bool {
    return predecode.isRegDeadAfter(allocator, dec, handlers, pc, reg) catch return error.OutOfMemory;
}

fn maybeCoalesceMov(
    allocator: std.mem.Allocator,
    ops: []const OptOp,
    dec: []const bc.DecodedOp,
    handlers: []const bc.ExceptionHandler,
    is_target: []const bool,
    mov_pc: usize,
    res_reg: u16,
) !?u16 {
    if (mov_pc >= ops.len or is_target[mov_pc]) return null;
    const m = ops[mov_pc];
    if (m.op != .mov or m.a != res_reg) return null;
    if (m.dst == res_reg or try isDead(allocator, dec, handlers, mov_pc + 1, res_reg)) return m.dst;
    return null;
}

/// Pass 2: Sound liveness-proved hot pattern collapsing into pre-baked `W^X` macro opcodes `176..183`.
pub fn runPass2MacroCollapse(
    allocator: std.mem.Allocator,
    ops: *std.ArrayListUnmanaged(OptOp),
    handlers: []bc.ExceptionHandler,
    counters: *PassCounters,
) !void {
    const old_ops = ops.items;
    const n = old_ops.len;
    const is_target = try buildTargetFlags(allocator, old_ops, handlers);
    defer allocator.free(is_target);
    const dec = try toDecodedSlice(allocator, old_ops);
    defer allocator.free(dec);

    var out: std.ArrayListUnmanaged(OptOp) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, n);

    const old_to_new = try allocator.alloc(u32, n + 1);
    defer allocator.free(old_to_new);

    var pc: usize = 0;
    while (pc < n) {
        const new_pc: u32 = @intCast(out.items.len);
        const o0 = old_ops[pc];

        // Pattern A: ECS SoA `ecs_col_get + ecs_col_get + mul_f32 + add_f32 + ecs_col_set` -> `soa_load2_madd_store_f32`
        if (o0.op == .ecs_col_get and pc + 5 <= n and !is_target[pc + 1] and !is_target[pc + 2] and !is_target[pc + 3] and !is_target[pc + 4]) {
            const o1 = old_ops[pc + 1];
            const o2 = old_ops[pc + 2];
            const o3 = old_ops[pc + 3];
            const o4 = old_ops[pc + 4];
            if (o1.op == .ecs_col_get and o2.op == .mul_f32 and o3.op == .add_f32 and o4.op == .ecs_col_set and
                o1.a == o0.a and o1.b == o0.b and o4.a == o0.a and o4.b == o0.b and o4.imm32 == o0.imm32 and
                o4.dst == o3.dst)
            {
                const dt_reg: ?u16 = if (o2.a == o1.dst and o2.b != o1.dst) o2.b else if (o2.b == o1.dst and o2.a != o1.dst) o2.a else null;
                const add_ok = (o3.a == o0.dst and o3.b == o2.dst) or (o3.b == o0.dst and o3.a == o2.dst);
                const p0: u32 = @bitCast(o0.imm32);
                const p1: u32 = @bitCast(o1.imm32);
                const c0 = (p0 >> 16) & 0xFFFF;
                const f0 = p0 & 0xFFFF;
                const c1 = (p1 >> 16) & 0xFFFF;
                const f1 = p1 & 0xFFFF;
                const alias_ok = dt_reg != null and add_ok and
                    o0.dst != o1.dst and o0.dst != dt_reg.? and o2.dst != o0.dst and
                    o0.dst != o0.a and o0.dst != o0.b and
                    o1.dst != o0.a and o1.dst != o0.b and
                    o2.dst != o0.a and o2.dst != o0.b and
                    o3.dst != o0.a and o3.dst != o0.b;
                if (alias_ok and c0 < 64 and f0 < 64 and c1 < 64 and f1 < 64) {
                    if (try isDead(allocator, dec, handlers, pc + 5, o0.dst) and
                        try isDead(allocator, dec, handlers, pc + 5, o1.dst) and
                        try isDead(allocator, dec, handlers, pc + 5, o2.dst) and
                        try isDead(allocator, dec, handlers, pc + 5, o3.dst))
                    {
                        try out.append(allocator, .{
                            .op = .macro_soa_ecs,
                            .dst = dt_reg.?,
                            .a = o0.a,
                            .b = o0.b,
                            .imm32 = bc.packSoaMacro(@intFromEnum(bc.MacroSoaEcs.soa_load2_madd_store_f32), @intCast(c0), @intCast(f0), @intCast(c1), @intCast(f1)),
                            .span = o0.span,
                            .loc = o0.loc,
                            .weight = o0.weight,
                        });
                        for (0..5) |k| old_to_new[pc + k] = new_pc;
                        counters.macros_emitted += 1;
                        pc += 5;
                        continue;
                    }
                }
            }
        }

        // Pattern B: `field_get(f0) + mul_i32(k) + field_get(f1) + add_i32` -> `macro_field_ic.field_get_mul_add_i32`
        if (o0.op == .field_get and pc + 4 <= n and !is_target[pc + 1] and !is_target[pc + 2] and !is_target[pc + 3]) {
            const o1 = old_ops[pc + 1];
            const o2 = old_ops[pc + 2];
            const o3 = old_ops[pc + 3];
            if (o1.op == .mul_i32 and o2.op == .field_get and o3.op == .add_i32 and o2.a == o0.a and o0.b < 1024 and o2.b < 1024) {
                const k_reg: ?u16 = if (o1.a == o0.dst and o1.b != o0.dst) o1.b else if (o1.b == o0.dst and o1.a != o0.dst) o1.a else null;
                const add_ok = (o3.a == o1.dst and o3.b == o2.dst) or (o3.b == o1.dst and o3.a == o2.dst);
                if (k_reg != null and add_ok and o0.dst != o0.a and o1.dst != o0.a and o2.dst != o1.dst and o2.dst != o0.a) {
                    const mov_dst = try maybeCoalesceMov(allocator, old_ops, dec, handlers, is_target, pc + 4, o3.dst);
                    const consumed: usize = if (mov_dst != null) 5 else 4;
                    const final_dst = mov_dst orelse o3.dst;
                    const dead0 = (final_dst == o0.dst) or try isDead(allocator, dec, handlers, pc + consumed, o0.dst);
                    const dead1 = (final_dst == o1.dst) or try isDead(allocator, dec, handlers, pc + consumed, o1.dst);
                    const dead2 = (final_dst == o2.dst) or try isDead(allocator, dec, handlers, pc + consumed, o2.dst);
                    if (dead0 and dead1 and dead2) {
                        try out.append(allocator, .{
                            .op = .macro_field_ic,
                            .dst = final_dst,
                            .a = o0.a,
                            .b = k_reg.?,
                            .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroFieldIc.field_get_mul_add_i32), o0.b, o2.b, 0),
                            .span = o0.span,
                            .loc = o0.loc,
                            .weight = o0.weight,
                        });
                        for (0..consumed) |k| old_to_new[pc + k] = new_pc;
                        counters.macros_emitted += 1;
                        pc += consumed;
                        continue;
                    }
                }
            }
        }

        // Pattern C: `field_get(f0) + field_get(f1) + add_i32` -> `macro_field_ic.field_get2_add_i32`
        if (o0.op == .field_get and pc + 3 <= n and !is_target[pc + 1] and !is_target[pc + 2]) {
            const o1 = old_ops[pc + 1];
            const o2 = old_ops[pc + 2];
            if (o1.op == .field_get and o2.op == .add_i32 and o1.a == o0.a and o0.dst != o0.a and o1.dst != o0.dst and o1.b < 1024 and
                ((o2.a == o0.dst and o2.b == o1.dst) or (o2.b == o0.dst and o2.a == o1.dst)))
            {
                const mov_dst = try maybeCoalesceMov(allocator, old_ops, dec, handlers, is_target, pc + 3, o2.dst);
                const consumed: usize = if (mov_dst != null) 4 else 3;
                const final_dst = mov_dst orelse o2.dst;
                const dead0 = (final_dst == o0.dst) or try isDead(allocator, dec, handlers, pc + consumed, o0.dst);
                const dead1 = (final_dst == o1.dst) or try isDead(allocator, dec, handlers, pc + consumed, o1.dst);
                if (dead0 and dead1) {
                    try out.append(allocator, .{
                        .op = .macro_field_ic,
                        .dst = final_dst,
                        .a = o0.a,
                        .b = o0.b,
                        .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroFieldIc.field_get2_add_i32), o1.b, 0, 0),
                        .span = o0.span,
                        .loc = o0.loc,
                        .weight = o0.weight,
                    });
                    for (0..consumed) |k| old_to_new[pc + k] = new_pc;
                    counters.macros_emitted += 1;
                    pc += consumed;
                    continue;
                }
            }
        }

        // Pattern D: `const_i32(imm29) + mul_i32 + (add_i32 | sub_i32)` [+ mov] -> `scale_add_i32` / `scale_sub_i32`
        if (o0.op == .const_i32 and o0.imm32 >= bc.MACRO_IMM29_MIN and o0.imm32 <= bc.MACRO_IMM29_MAX and
            pc + 3 <= n and !is_target[pc + 1] and !is_target[pc + 2])
        {
            const o1 = old_ops[pc + 1];
            const o2 = old_ops[pc + 2];
            if (o1.op == .mul_i32 and (o2.op == .add_i32 or o2.op == .sub_i32)) {
                const src_a: ?u16 = if (o1.a == o0.dst and o1.b != o0.dst) o1.b else if (o1.b == o0.dst and o1.a != o0.dst) o1.a else null;
                if (src_a) |a_reg| {
                    const b_reg_opt: ?u16 = if (o2.op == .add_i32)
                        (if (o2.a == o1.dst and o2.b != o1.dst) o2.b else if (o2.b == o1.dst and o2.a != o1.dst) o2.a else null)
                    else
                        (if (o2.a == o1.dst and o2.b != o1.dst) o2.b else null);
                    if (b_reg_opt) |b_reg| {
                        if (b_reg != o0.dst) {
                            const mov_dst = try maybeCoalesceMov(allocator, old_ops, dec, handlers, is_target, pc + 3, o2.dst);
                            const consumed: usize = if (mov_dst != null) 4 else 3;
                            const final_dst = mov_dst orelse o2.dst;
                            const d0 = (final_dst == o0.dst) or try isDead(allocator, dec, handlers, pc + consumed, o0.dst);
                            const d1 = (final_dst == o1.dst) or try isDead(allocator, dec, handlers, pc + consumed, o1.dst);
                            if (d0 and d1) {
                                const sub: u3 = if (o2.op == .add_i32) @intFromEnum(bc.MacroArithI32.scale_add_i32) else @intFromEnum(bc.MacroArithI32.scale_sub_i32);
                                try out.append(allocator, .{
                                    .op = .macro_arith_i32,
                                    .dst = final_dst,
                                    .a = a_reg,
                                    .b = b_reg,
                                    .imm32 = bc.packMacroImm29(sub, o0.imm32),
                                    .span = o0.span,
                                    .loc = o0.loc,
                                    .weight = o0.weight,
                                });
                                for (0..consumed) |k| old_to_new[pc + k] = new_pc;
                                counters.macros_emitted += 1;
                                pc += consumed;
                                continue;
                            }
                        }
                    }
                }
            }
        }

        // Pattern E: `array_get + mul_(i32|f32) + add_(i32|f32)` [+ mov] -> `arr_get_madd_(i32|f32)`
        if (o0.op == .array_get and pc + 3 <= n and !is_target[pc + 1] and !is_target[pc + 2]) {
            const o1 = old_ops[pc + 1];
            const o2 = old_ops[pc + 2];
            const is_f32 = (o1.op == .mul_f32 and o2.op == .add_f32);
            const is_i32 = (o1.op == .mul_i32 and o2.op == .add_i32);
            if (is_f32 or is_i32) {
                const w_reg: ?u16 = if (o1.a == o0.dst and o1.b != o0.dst) o1.b else if (o1.b == o0.dst and o1.a != o0.dst) o1.a else null;
                const acc_reg: ?u16 = if (o2.a == o1.dst and o2.b != o1.dst) o2.b else if (o2.b == o1.dst and o2.a != o1.dst) o2.a else null;
                if (w_reg != null and acc_reg != null and acc_reg.? != o0.dst) {
                    const mov_dst = try maybeCoalesceMov(allocator, old_ops, dec, handlers, is_target, pc + 3, o2.dst);
                    const consumed: usize = if (mov_dst != null) 4 else 3;
                    const final_dst = mov_dst orelse o2.dst;
                    const d0 = (final_dst == o0.dst) or try isDead(allocator, dec, handlers, pc + consumed, o0.dst);
                    const d1 = (final_dst == o1.dst) or try isDead(allocator, dec, handlers, pc + consumed, o1.dst);
                    if (d0 and d1) {
                        const sub: u3 = if (is_f32) @intFromEnum(bc.MacroArraySpan.arr_get_madd_f32) else @intFromEnum(bc.MacroArraySpan.arr_get_madd_i32);
                        try out.append(allocator, .{
                            .op = .macro_array_span,
                            .dst = final_dst,
                            .a = o0.a,
                            .b = o0.b,
                            .imm32 = bc.packMacroRegs(sub, acc_reg.?, w_reg.?, 0),
                            .span = o0.span,
                            .loc = o0.loc,
                            .weight = o0.weight,
                        });
                        for (0..consumed) |k| old_to_new[pc + k] = new_pc;
                        counters.macros_emitted += 1;
                        pc += consumed;
                        continue;
                    }
                }
            }
        }

        // Pattern F: `mul_(i32|f32|f64|i64) + (add|sub)_(i32|f32|f64|i64)` [+ mov] -> `madd_*` / `msub_*` / `nmadd_*`
        if ((o0.op == .mul_i32 or o0.op == .mul_f32 or o0.op == .mul_f64 or o0.op == .mul_i64) and pc + 2 <= n and !is_target[pc + 1]) {
            const o1 = old_ops[pc + 1];
            const match_opt: ?struct { op: bc.Op, sub: u3, c_reg: u16 } = blk: {
                if (o0.op == .mul_i32 and o1.op == .add_i32) {
                    if (o1.a == o0.dst and o1.b != o0.dst) break :blk .{ .op = .macro_arith_i32, .sub = @intFromEnum(bc.MacroArithI32.madd_i32), .c_reg = o1.b };
                    if (o1.b == o0.dst and o1.a != o0.dst) break :blk .{ .op = .macro_arith_i32, .sub = @intFromEnum(bc.MacroArithI32.madd_i32), .c_reg = o1.a };
                } else if (o0.op == .mul_i32 and o1.op == .sub_i32 and o1.a == o0.dst and o1.b != o0.dst) {
                    break :blk .{ .op = .macro_arith_i32, .sub = @intFromEnum(bc.MacroArithI32.msub_i32), .c_reg = o1.b };
                } else if (o0.op == .mul_f32 and o1.op == .add_f32) {
                    if (o1.a == o0.dst and o1.b != o0.dst) break :blk .{ .op = .macro_arith_f32, .sub = @intFromEnum(bc.MacroArithF32.madd_f32), .c_reg = o1.b };
                    if (o1.b == o0.dst and o1.a != o0.dst) break :blk .{ .op = .macro_arith_f32, .sub = @intFromEnum(bc.MacroArithF32.madd_f32), .c_reg = o1.a };
                } else if (o0.op == .mul_f32 and o1.op == .sub_f32) {
                    if (o1.a == o0.dst and o1.b != o0.dst) break :blk .{ .op = .macro_arith_f32, .sub = @intFromEnum(bc.MacroArithF32.msub_f32), .c_reg = o1.b };
                    if (o1.b == o0.dst and o1.a != o0.dst) break :blk .{ .op = .macro_arith_f32, .sub = @intFromEnum(bc.MacroArithF32.nmadd_f32), .c_reg = o1.a };
                } else if (o0.op == .mul_f64 and o1.op == .add_f64) {
                    if (o1.a == o0.dst and o1.b != o0.dst) break :blk .{ .op = .macro_arith_f64, .sub = @intFromEnum(bc.MacroArithF64.madd_f64), .c_reg = o1.b };
                    if (o1.b == o0.dst and o1.a != o0.dst) break :blk .{ .op = .macro_arith_f64, .sub = @intFromEnum(bc.MacroArithF64.madd_f64), .c_reg = o1.a };
                } else if (o0.op == .mul_f64 and o1.op == .sub_f64) {
                    if (o1.a == o0.dst and o1.b != o0.dst) break :blk .{ .op = .macro_arith_f64, .sub = @intFromEnum(bc.MacroArithF64.msub_f64), .c_reg = o1.b };
                    if (o1.b == o0.dst and o1.a != o0.dst) break :blk .{ .op = .macro_arith_f64, .sub = @intFromEnum(bc.MacroArithF64.nmadd_f64), .c_reg = o1.a };
                } else if (o0.op == .mul_i64 and o1.op == .add_i64) {
                    if (o1.a == o0.dst and o1.b != o0.dst) break :blk .{ .op = .macro_arith_f64, .sub = @intFromEnum(bc.MacroArithF64.madd_i64), .c_reg = o1.b };
                    if (o1.b == o0.dst and o1.a != o0.dst) break :blk .{ .op = .macro_arith_f64, .sub = @intFromEnum(bc.MacroArithF64.madd_i64), .c_reg = o1.a };
                }
                break :blk null;
            };
            if (match_opt) |m| {
                const mov_dst = try maybeCoalesceMov(allocator, old_ops, dec, handlers, is_target, pc + 2, o1.dst);
                const consumed: usize = if (mov_dst != null) 3 else 2;
                const final_dst = mov_dst orelse o1.dst;
                const tmp_dead = (final_dst == o0.dst) or try isDead(allocator, dec, handlers, pc + consumed, o0.dst);
                if (tmp_dead) {
                    try out.append(allocator, .{
                        .op = m.op,
                        .dst = final_dst,
                        .a = o0.a,
                        .b = o0.b,
                        .imm32 = bc.packMacroRegs(m.sub, m.c_reg, 0, 0),
                        .span = o0.span,
                        .loc = o0.loc,
                        .weight = o0.weight,
                    });
                    for (0..consumed) |k| old_to_new[pc + k] = new_pc;
                    counters.macros_emitted += 1;
                    pc += consumed;
                    continue;
                }
            }
        }

        // Pattern G: `shl_i32 + add_i32` [+ mov] -> `macro_arith_i32.shl_add_i32`
        if (o0.op == .shl_i32 and (o0.imm32 == 0 or o0.imm32 == 32) and pc + 2 <= n and !is_target[pc + 1]) {
            const o1 = old_ops[pc + 1];
            if (o1.op == .add_i32) {
                const c_reg: ?u16 = if (o1.a == o0.dst and o1.b != o0.dst) o1.b else if (o1.b == o0.dst and o1.a != o0.dst) o1.a else null;
                if (c_reg) |cr| {
                    const mov_dst = try maybeCoalesceMov(allocator, old_ops, dec, handlers, is_target, pc + 2, o1.dst);
                    const consumed: usize = if (mov_dst != null) 3 else 2;
                    const final_dst = mov_dst orelse o1.dst;
                    if (final_dst == o0.dst or try isDead(allocator, dec, handlers, pc + consumed, o0.dst)) {
                        try out.append(allocator, .{
                            .op = .macro_arith_i32,
                            .dst = final_dst,
                            .a = o0.a,
                            .b = o0.b,
                            .imm32 = bc.packMacroRegs(@intFromEnum(bc.MacroArithI32.shl_add_i32), cr, 0, 0),
                            .span = o0.span,
                            .loc = o0.loc,
                            .weight = o0.weight,
                        });
                        for (0..consumed) |k| old_to_new[pc + k] = new_pc;
                        counters.macros_emitted += 1;
                        pc += consumed;
                        continue;
                    }
                }
            }
        }

        // Pattern H: Non-header `(lt|le|gt|ge)_i32 + [bool_not +] cond_br` -> `macro_branch_loop`
        if ((o0.op == .lt_i32 or o0.op == .le_i32 or o0.op == .gt_i32 or o0.op == .ge_i32) and
            !(pc > 0 and old_ops[pc - 1].op == .fuel and old_ops[pc - 1].a == 2))
        {
            const inv_match = pc + 3 <= n and !is_target[pc + 1] and !is_target[pc + 2] and
                old_ops[pc + 1].op == .bool_not and old_ops[pc + 1].a == o0.dst and
                old_ops[pc + 2].op == .cond_br and old_ops[pc + 2].a == old_ops[pc + 1].dst;
            const dir_match = !inv_match and pc + 2 <= n and !is_target[pc + 1] and
                old_ops[pc + 1].op == .cond_br and old_ops[pc + 1].a == o0.dst;
            if (inv_match or dir_match) {
                const consumed: usize = if (inv_match) 3 else 2;
                const br_ins = old_ops[pc + consumed - 1];
                const tgt_pc: usize = @intCast(br_ins.imm32);
                const c_dead = (try isDead(allocator, dec, handlers, pc + consumed, o0.dst)) and
                    (try isDead(allocator, dec, handlers, tgt_pc, o0.dst));
                const n_dead = if (inv_match)
                    ((try isDead(allocator, dec, handlers, pc + consumed, old_ops[pc + 1].dst)) and
                        (try isDead(allocator, dec, handlers, tgt_pc, old_ops[pc + 1].dst)))
                else
                    true;
                if (c_dead and n_dead and tgt_pc <= 0xFFFF) {
                    const sub: bc.MacroBranchLoop = if (inv_match) switch (o0.op) {
                        .lt_i32 => .br_if_ge_i32,
                        .le_i32 => .br_if_gt_i32,
                        .gt_i32 => .br_if_le_i32,
                        .ge_i32 => .br_if_lt_i32,
                        else => unreachable,
                    } else switch (o0.op) {
                        .lt_i32 => .br_if_lt_i32,
                        .le_i32 => .br_if_le_i32,
                        .gt_i32 => .br_if_gt_i32,
                        .ge_i32 => .br_if_ge_i32,
                        else => unreachable,
                    };
                    try out.append(allocator, .{
                        .op = .macro_branch_loop,
                        .dst = @intCast(tgt_pc),
                        .a = o0.a,
                        .b = o0.b,
                        .imm32 = @intFromEnum(sub),
                        .span = o0.span,
                        .loc = o0.loc,
                        .weight = o0.weight,
                    });
                    for (0..consumed) |k| old_to_new[pc + k] = new_pc;
                    counters.macros_emitted += 1;
                    pc += consumed;
                    continue;
                }
            }
        }

        try out.append(allocator, o0);
        old_to_new[pc] = new_pc;
        pc += 1;
    }
    old_to_new[n] = @intCast(out.items.len);

    remapUnresolvedTargetsAndHandlers(out.items, handlers, old_to_new);
    ops.deinit(allocator);
    ops.* = out;
}

/// Pass 3: Remove redundant fallthrough `br pc + 1` jumps left behind by inlining/guards.
pub fn runPass3PeepholeBranches(
    allocator: std.mem.Allocator,
    ops: *std.ArrayListUnmanaged(OptOp),
    handlers: []bc.ExceptionHandler,
) !void {
    const old_ops = ops.items;
    const n = old_ops.len;
    if (n <= 2) return;
    const is_target = try buildTargetFlags(allocator, old_ops, handlers);
    defer allocator.free(is_target);

    var out: std.ArrayListUnmanaged(OptOp) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, n);

    const old_to_new = try allocator.alloc(u32, n + 1);
    defer allocator.free(old_to_new);

    for (old_ops, 0..) |ins, pc| {
        old_to_new[pc] = @intCast(out.items.len);
        if (ins.op == .br and pc + 1 < n and ins.imm32 == @as(i32, @intCast(pc + 1)) and !is_target[pc]) {
            continue;
        }
        try out.append(allocator, ins);
    }
    old_to_new[n] = @intCast(out.items.len);
    remapUnresolvedTargetsAndHandlers(out.items, handlers, old_to_new);
    ops.deinit(allocator);
    ops.* = out;
}

pub const RegMapper = union(enum) {
    shift: u16,
    table: *const [bc.MAX_REGS]u16,

    pub inline fn map(self: RegMapper, r: u16) u16 {
        if (r == 0xFFFF) return 0xFFFF;
        return switch (self) {
            .shift => |base| r + base,
            .table => |tbl| if (r < bc.MAX_REGS) tbl[r] else r,
        };
    }

    pub inline fn isShift(self: RegMapper) bool {
        return self == .shift;
    }
};

/// Unified register rewriter shared by Pass 1 callee shifting (`shift`) and Pass 4 compaction (`table`).
pub fn rewriteOpRegsWith(ins: *OptOp, mapper: RegMapper) void {
    switch (ins.op) {
        .nop, .fuel, .br, .gc_safepoint, .unreachable_trap => {},
        .cond_br, .global_set, .throw_exc, .span_release, .mark_uninit, .mark_init, .check_init, .console_log, .scratch_rewind, .byte_view_release, .ret, .guard_fn_id, .guard_shape => {
            ins.a = mapper.map(ins.a);
        },
        .const_i32, .const_u32, .const_f32, .const_bool, .const_undef, .const_null, .const_f64, .const_i64, .const_u64, .const_str, .global_get, .new_obj, .catch_take, .map_new, .set_new, .scratch_mark => {
            ins.dst = mapper.map(ins.dst);
        },
        .new_obj_dyn => {
            ins.dst = mapper.map(ins.dst);
            ins.imm32 = @intCast(mapper.map(@intCast(ins.imm32)));
        },
        .str_slice, .span_new, .span_mut_new => {
            ins.dst = mapper.map(ins.dst);
            ins.a = mapper.map(ins.a);
            ins.b = mapper.map(ins.b);
            ins.imm32 = @intCast(mapper.map(@intCast(ins.imm32)));
        },
        .call_direct, .call_method, .call_hot, .call_vtable, .call_host, .array_new, .vec_op => {
            ins.dst = mapper.map(ins.dst);
            if (mapper.isShift()) {
                ins.a = mapper.map(ins.a);
            } else if (ins.b == 0) {
                ins.a = 0;
            }
        },
        .call_indirect, .scratch_write => {
            ins.dst = mapper.map(ins.dst);
            if (mapper.isShift()) ins.a = mapper.map(ins.a);
        },
        .make_closure => {
            ins.dst = mapper.map(ins.dst);
            ins.a = mapper.map(ins.a);
        },
        .env_new => {
            ins.dst = mapper.map(ins.dst);
            ins.b = mapper.map(ins.b);
        },
        .field_get, .field_set, .env_get, .env_set, .vec_field_get, .byte_view_new, .scratch_alloc_span, .scratch_alloc_read_span, .mov, .neg_i32, .bit_not, .neg_f64, .neg_f32, .neg_dyn, .bool_not, .narrow_i32, .assert_non_null, .clone_obj, .array_len, .get_type_id, .str_len, .f32_round, .int_wrap, .array_pop, .math_unary, .conv_scalar, .str_view, .str_to_string, .str_to_case, .str_view_len, .collection_entries, .f16_round, .typeof_op, .instanceof_op, .map_size, .set_size, .scratch_span_len => {
            ins.dst = mapper.map(ins.dst);
            ins.a = mapper.map(ins.a);
        },
        .set_add => {
            ins.a = mapper.map(ins.a);
            ins.b = mapper.map(ins.b);
        },
        .macro_arith_i32 => {
            ins.dst = mapper.map(ins.dst);
            ins.a = mapper.map(ins.a);
            ins.b = mapper.map(ins.b);
            const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .madd_i32, .msub_i32, .shl_add_i32, .clamp_i32 => {
                    ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), mapper.map(bc.unpackMacroRegC(ins.imm32)), 0, 0);
                },
                else => {},
            }
        },
        .macro_arith_f32 => {
            ins.dst = mapper.map(ins.dst);
            ins.a = mapper.map(ins.a);
            ins.b = mapper.map(ins.b);
            const sub: bc.MacroArithF32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .madd_f32, .msub_f32, .nmadd_f32, .lerp_f32, .clamp_f32, .clamp_lerp_f32 => {
                    ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), mapper.map(bc.unpackMacroRegC(ins.imm32)), 0, 0);
                },
                .step_damp_f32 => {
                    ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), mapper.map(bc.unpackMacroRegC(ins.imm32)), mapper.map(bc.unpackMacroRegD(ins.imm32)), 0);
                },
                .square_add_f32 => {},
            }
        },
        .macro_arith_f64 => {
            ins.dst = mapper.map(ins.dst);
            ins.a = mapper.map(ins.a);
            const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            if (sub != .add_imm_i64) ins.b = mapper.map(ins.b);
            switch (sub) {
                .madd_f64, .msub_f64, .nmadd_f64, .lerp_f64, .clamp_f64, .madd_i64 => {
                    ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), mapper.map(bc.unpackMacroRegC(ins.imm32)), 0, 0);
                },
                else => {},
            }
        },
        .macro_vec_math => {
            const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            if (mapper.isShift()) {
                ins.dst = mapper.map(ins.dst);
                ins.a = mapper.map(ins.a);
                ins.b = mapper.map(ins.b);
            } else switch (sub) {
                .vec2_dot_regs, .vec3_dot_regs, .vec2_dist_sq_regs, .vec3_dist_sq_regs => ins.dst = mapper.map(ins.dst),
                .vec2_madd_regs, .vec3_madd_regs => {},
                .vec2_val_dot, .vec2_val_madd => {
                    ins.dst = mapper.map(ins.dst);
                    ins.a = mapper.map(ins.a);
                    ins.b = mapper.map(ins.b);
                },
            }
            switch (sub) {
                .vec2_madd_regs, .vec3_madd_regs, .vec2_val_madd => {
                    ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), mapper.map(bc.unpackMacroRegC(ins.imm32)), 0, 0);
                },
                else => {},
            }
        },
        .macro_branch_loop => {
            ins.a = mapper.map(ins.a);
            const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            if (sub != .br_if_lt_imm_i32) ins.b = mapper.map(ins.b);
        },
        .macro_field_ic => {
            ins.dst = mapper.map(ins.dst);
            ins.a = mapper.map(ins.a);
            const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .field_get_i32_add, .field_get_f32_add, .field_get_f64_add, .field_add_i32_store, .field_add_f32_store, .field_get_mul_add_i32 => ins.b = mapper.map(ins.b),
                .field_get2_add_i32 => {},
                .field_get2_madd_f32 => {
                    ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), bc.unpackMacroRegC(ins.imm32), mapper.map(bc.unpackMacroRegD(ins.imm32)), 0);
                },
            }
        },
        .macro_array_span => {
            ins.dst = mapper.map(ins.dst);
            ins.a = mapper.map(ins.a);
            ins.b = mapper.map(ins.b);
            const sub: bc.MacroArraySpan = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            switch (sub) {
                .arr_get_add_i32, .arr_get_add_f32, .arr_get_add_f64, .arr_add_store_i32 => {
                    ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), mapper.map(bc.unpackMacroRegC(ins.imm32)), 0, 0);
                },
                .arr_get_madd_f32, .arr_get_madd_i32 => {
                    ins.imm32 = bc.packMacroRegs(@intFromEnum(sub), mapper.map(bc.unpackMacroRegC(ins.imm32)), mapper.map(bc.unpackMacroRegD(ins.imm32)), 0);
                },
                .arr_get_const_add_i32, .arr_get_const_add_f32 => {},
            }
        },
        .ecs_chunk_len => {
            ins.dst = mapper.map(ins.dst);
            ins.a = mapper.map(ins.a);
        },
        .vcol_add_f32,
        .vcol_sub_f32,
        .vcol_mul_f32,
        .vcol_div_f32,
        .vcol_mul_add_f32,
        .vcol_scale_add_f32,
        .vcol_add_i32,
        .vcol_sub_i32,
        .vcol_mul_i32,
        .vcol_div_i32,
        .vcol_add_f64,
        => {
            // `ins.dst` is packed `(dst_col | dst_field<<6 | defer_fuel<<12)`, never a register index.
            ins.a = mapper.map(ins.a);
            if (ins.b != 0xFFFF) ins.b = mapper.map(ins.b);
        },
        else => {
            ins.dst = mapper.map(ins.dst);
            ins.a = mapper.map(ins.a);
            ins.b = mapper.map(ins.b);
        },
    }
}

fn markPinnedRange(pinned: *[bc.MAX_REGS]bool, start: u16, count: u16) void {
    for (0..count) |k| {
        const r = @as(usize, start) + k;
        if (r < bc.MAX_REGS) pinned[r] = true;
    }
}

fn noteReg(weights: *[bc.MAX_REGS]u64, used: *[bc.MAX_REGS]bool, r: u16, w: u64) void {
    if (r < bc.MAX_REGS) {
        used[r] = true;
        weights[r] +|= w;
    }
}

fn collectRegUsageAndPins(
    ops: []const OptOp,
    param_count: u16,
    pinned: *[bc.MAX_REGS]bool,
    used: *[bc.MAX_REGS]bool,
    weights: *[bc.MAX_REGS]u64,
) void {
    markPinnedRange(pinned, 0, param_count);
    for (0..param_count) |p| if (p < bc.MAX_REGS) {
        used[p] = true;
    };
    for (ops) |ins| {
        const w = @max(ins.weight, 1);
        switch (ins.op) {
            .nop, .fuel, .br, .gc_safepoint, .unreachable_trap => {},
            .cond_br, .global_set, .throw_exc, .span_release, .mark_uninit, .mark_init, .check_init, .console_log, .scratch_rewind, .byte_view_release, .ret, .guard_fn_id, .guard_shape => noteReg(weights, used, ins.a, w),
            .const_i32, .const_u32, .const_f32, .const_bool, .const_undef, .const_null, .const_f64, .const_i64, .const_u64, .const_str, .global_get, .new_obj, .catch_take, .map_new, .set_new, .scratch_mark => noteReg(weights, used, ins.dst, w),
            .new_obj_dyn => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, @intCast(ins.imm32), w);
            },
            .str_slice, .span_new, .span_mut_new => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.a, w);
                noteReg(weights, used, ins.b, w);
                noteReg(weights, used, @intCast(ins.imm32), w);
            },
            .call_direct, .call_method, .call_hot, .call_vtable, .call_host, .array_new, .vec_op, .scratch_write => {
                noteReg(weights, used, ins.dst, w);
                markPinnedRange(pinned, ins.a, ins.b);
                for (0..ins.b) |k| noteReg(weights, used, ins.a + @as(u16, @intCast(k)), w);
            },
            .call_indirect => {
                noteReg(weights, used, ins.dst, w);
                markPinnedRange(pinned, ins.a, ins.b + 1);
                for (0..ins.b + 1) |k| noteReg(weights, used, ins.a + @as(u16, @intCast(k)), w);
            },
            .make_closure => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.a, w);
            },
            .env_new => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.b, w);
            },
            .field_get, .field_set, .env_get, .env_set, .vec_field_get, .byte_view_new, .scratch_alloc_span, .scratch_alloc_read_span, .mov, .neg_i32, .bit_not, .neg_f64, .neg_f32, .neg_dyn, .bool_not, .narrow_i32, .assert_non_null, .clone_obj, .array_len, .get_type_id, .str_len, .f32_round, .int_wrap, .array_pop, .math_unary, .conv_scalar, .str_view, .str_to_string, .str_to_case, .str_view_len, .collection_entries, .f16_round, .typeof_op, .instanceof_op, .map_size, .set_size, .scratch_span_len => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.a, w);
            },
            .set_add => {
                noteReg(weights, used, ins.a, w);
                noteReg(weights, used, ins.b, w);
            },
            .macro_arith_i32 => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.a, w);
                noteReg(weights, used, ins.b, w);
                switch (@as(bc.MacroArithI32, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
                    .madd_i32, .msub_i32, .shl_add_i32, .clamp_i32 => noteReg(weights, used, bc.unpackMacroRegC(ins.imm32), w),
                    else => {},
                }
            },
            .macro_arith_f32 => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.a, w);
                noteReg(weights, used, ins.b, w);
                switch (@as(bc.MacroArithF32, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
                    .madd_f32, .msub_f32, .nmadd_f32, .lerp_f32, .clamp_f32, .clamp_lerp_f32 => noteReg(weights, used, bc.unpackMacroRegC(ins.imm32), w),
                    .step_damp_f32 => {
                        noteReg(weights, used, bc.unpackMacroRegC(ins.imm32), w);
                        noteReg(weights, used, bc.unpackMacroRegD(ins.imm32), w);
                    },
                    .square_add_f32 => {},
                }
            },
            .macro_arith_f64 => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.a, w);
                const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub != .add_imm_i64) noteReg(weights, used, ins.b, w);
                switch (sub) {
                    .madd_f64, .msub_f64, .nmadd_f64, .lerp_f64, .clamp_f64, .madd_i64 => noteReg(weights, used, bc.unpackMacroRegC(ins.imm32), w),
                    else => {},
                }
            },
            .macro_vec_math => {
                const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                const span_len: u16 = switch (sub) {
                    .vec2_dot_regs, .vec2_dist_sq_regs, .vec2_madd_regs => 2,
                    .vec3_dot_regs, .vec3_dist_sq_regs, .vec3_madd_regs => 3,
                    .vec2_val_dot, .vec2_val_madd => 1,
                };
                if (span_len > 1) {
                    markPinnedRange(pinned, ins.a, span_len);
                    markPinnedRange(pinned, ins.b, span_len);
                    if (sub == .vec2_madd_regs or sub == .vec3_madd_regs) {
                        markPinnedRange(pinned, ins.dst, span_len);
                        for (0..span_len) |k| noteReg(weights, used, ins.dst + @as(u16, @intCast(k)), w);
                    } else {
                        noteReg(weights, used, ins.dst, w);
                    }
                    for (0..span_len) |k| {
                        noteReg(weights, used, ins.a + @as(u16, @intCast(k)), w);
                        noteReg(weights, used, ins.b + @as(u16, @intCast(k)), w);
                    }
                } else {
                    noteReg(weights, used, ins.dst, w);
                    noteReg(weights, used, ins.a, w);
                    noteReg(weights, used, ins.b, w);
                }
                if (sub == .vec2_madd_regs or sub == .vec3_madd_regs or sub == .vec2_val_madd) {
                    noteReg(weights, used, bc.unpackMacroRegC(ins.imm32), w);
                }
            },
            .macro_branch_loop => {
                noteReg(weights, used, ins.a, w);
                if (@as(bc.MacroBranchLoop, @enumFromInt(bc.unpackMacroSub(ins.imm32))) != .br_if_lt_imm_i32) {
                    noteReg(weights, used, ins.b, w);
                }
            },
            .macro_field_ic => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.a, w);
                switch (@as(bc.MacroFieldIc, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
                    .field_get_i32_add, .field_get_f32_add, .field_get_f64_add, .field_add_i32_store, .field_add_f32_store, .field_get_mul_add_i32 => noteReg(weights, used, ins.b, w),
                    .field_get2_add_i32 => {},
                    .field_get2_madd_f32 => noteReg(weights, used, bc.unpackMacroRegD(ins.imm32), w),
                }
            },
            .macro_array_span => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.a, w);
                noteReg(weights, used, ins.b, w);
                switch (@as(bc.MacroArraySpan, @enumFromInt(bc.unpackMacroSub(ins.imm32)))) {
                    .arr_get_add_i32, .arr_get_add_f32, .arr_get_add_f64, .arr_add_store_i32 => noteReg(weights, used, bc.unpackMacroRegC(ins.imm32), w),
                    .arr_get_madd_f32, .arr_get_madd_i32 => {
                        noteReg(weights, used, bc.unpackMacroRegC(ins.imm32), w);
                        noteReg(weights, used, bc.unpackMacroRegD(ins.imm32), w);
                    },
                    .arr_get_const_add_i32, .arr_get_const_add_f32 => {},
                }
            },
            .ecs_chunk_len => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.a, w);
            },
            .vcol_add_f32,
            .vcol_sub_f32,
            .vcol_mul_f32,
            .vcol_div_f32,
            .vcol_mul_add_f32,
            .vcol_scale_add_f32,
            .vcol_add_i32,
            .vcol_sub_i32,
            .vcol_mul_i32,
            .vcol_div_i32,
            .vcol_add_f64,
            => {
                // `ins.dst` is packed ECS column/field/defer_fuel metadata, never a register index.
                noteReg(weights, used, ins.a, w);
                if (ins.b != 0xFFFF) noteReg(weights, used, ins.b, w);
            },
            else => {
                noteReg(weights, used, ins.dst, w);
                noteReg(weights, used, ins.a, w);
                noteReg(weights, used, ins.b, w);
            },
        }
    }
}

/// Pass 4: Compact & hotness-order local registers in `[param_count .. reg_count - 1]`
/// while strictly pinning `0 .. param_count - 1` and every contiguous multi-register window.
pub fn runPass4LocalRegCompaction(
    ops: []OptOp,
    param_count: u16,
    reg_count: *u16,
    ref_reg_mask: *u64,
    counters: *PassCounters,
) void {
    const old_rc: usize = reg_count.*;
    if (old_rc <= param_count) return;

    var pinned = [_]bool{false} ** bc.MAX_REGS;
    var used = [_]bool{false} ** bc.MAX_REGS;
    var weights = [_]u64{0} ** bc.MAX_REGS;
    collectRegUsageAndPins(ops, param_count, &pinned, &used, &weights);

    var reg_map: [bc.MAX_REGS]u16 = undefined;
    for (0..bc.MAX_REGS) |i| reg_map[i] = @intCast(i);

    const RegRank = struct { reg: u16, weight: u64 };
    var candidates: [bc.MAX_REGS]RegRank = undefined;
    var cand_len: usize = 0;
    for (param_count..old_rc) |r| {
        if (used[r] and !pinned[r]) {
            candidates[cand_len] = .{ .reg = @intCast(r), .weight = weights[r] };
            cand_len += 1;
        }
    }

    for (1..cand_len) |i| {
        const key = candidates[i];
        var j = i;
        while (j > 0 and (candidates[j - 1].weight < key.weight or
            (candidates[j - 1].weight == key.weight and candidates[j - 1].reg > key.reg)))
        {
            candidates[j] = candidates[j - 1];
            j -= 1;
        }
        candidates[j] = key;
    }

    var next_slot: usize = param_count;
    for (candidates[0..cand_len]) |c| {
        while (next_slot < bc.MAX_REGS and pinned[next_slot]) : (next_slot += 1) {}
        if (next_slot >= bc.MAX_REGS) break;
        reg_map[c.reg] = @intCast(next_slot);
        next_slot += 1;
    }

    const mapper = RegMapper{ .table = &reg_map };
    for (ops) |*ins| rewriteOpRegsWith(ins, mapper);

    var max_reg: usize = if (param_count > 0) param_count - 1 else 0;
    for (0..old_rc) |r| {
        if (used[r] or pinned[r]) {
            const nr: usize = reg_map[r];
            if (nr > max_reg) max_reg = nr;
        }
    }
    const new_rc: u16 = @intCast(@max(@as(usize, param_count), max_reg + 1));

    // Recompute `ref_reg_mask` across all compacted ops (seeded with remapped incoming bits)
    // so registers compacted from `>= 64` down into `< 64` retain accurate GC ref metadata.
    var mask_bits = predecode.RefBitSet.empty;
    for (0..@min(old_rc, 64)) |r| {
        if (((ref_reg_mask.* >> @intCast(r)) & 1) != 0) {
            const nr = reg_map[r];
            if (nr < new_rc and nr < bc.MAX_REGS) mask_bits.set(nr);
        }
    }
    for (ops) |ins| {
        const dec_ins = bc.DecodedOp{
            .op = @intFromEnum(ins.op),
            .dst = ins.dst,
            .a = ins.a,
            .b = ins.b,
            .imm32 = ins.imm32,
            .aux = 0,
        };
        if (predecode.opMayWriteManagedRefStatic(ins.op) and ins.dst < bc.MAX_REGS) {
            mask_bits.set(ins.dst);
        }
        predecode.markOpManagedRefReads(dec_ins, &mask_bits);
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (ops) |ins| {
            if (ins.op == .mov or ins.op == .assert_non_null) {
                if (ins.a < bc.MAX_REGS and ins.dst < bc.MAX_REGS and mask_bits.isSet(ins.a) and !mask_bits.isSet(ins.dst)) {
                    mask_bits.set(ins.dst);
                    changed = true;
                }
            }
        }
    }
    var new_mask: u64 = 0;
    for (0..@min(@as(usize, new_rc), 64)) |r| {
        if (mask_bits.isSet(r)) {
            new_mask |= (@as(u64, 1) << @intCast(r));
        }
    }
    if (new_rc < reg_count.*) counters.regs_compacted += reg_count.* - new_rc;
    reg_count.* = new_rc;
    ref_reg_mask.* = new_mask;
}
