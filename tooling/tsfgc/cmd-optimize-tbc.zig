// SPDX-License-Identifier: MIT
//! Offline Bytecode PGO Optimizer (`tsfgc optimize-tbc`).
//!
//! Consumes a verified `TSFGR05B` `.tbc` module and a canonical `TSFGTPRF` `.tprof` profile,
//! rejects stale or mismatched module hashes fail-closed (unless `--allow-stale-profile`),
//! runs Pass 1 (guarded monomorphic specialization & leaf-call inlining) + Passes 2–4
//! (`optimize-tbc-passes.zig`), remaps every `ExceptionHandler` and strictly ascending
//! `TSFGDBG1` debug line table, re-hashes the 48B `.tbc` header, and self-verifies the output.

const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const passes = @import("optimize-tbc-passes.zig");

const bc = rt.bytecode;
const pgo = rt.vm.profiler_pgo;
const OptLoc = passes.OptLoc;
const OptOp = passes.OptOp;

pub const OptimizeConfig = struct {
    allow_stale_profile: bool = false,
    min_hot_count: u64 = 4,
    enable_inline: bool = true,
    enable_guards: bool = true,
    enable_macros: bool = true,
    enable_reg_compact: bool = true,
};

pub const OptimizeStats = struct {
    functions_total: u32 = 0,
    functions_optimized: u32 = 0,
    guards_inserted: u32 = 0,
    calls_inlined: u32 = 0,
    macros_emitted: u32 = 0,
    regs_compacted: u32 = 0,
    handlers_remapped: u32 = 0,
    debug_lines_remapped: u32 = 0,
    input_ops: u32 = 0,
    output_ops: u32 = 0,
    input_bytes: usize = 0,
    output_bytes: usize = 0,
};

pub const OptimizeResult = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    stats: OptimizeStats,

    pub fn deinit(self: *OptimizeResult) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

fn buildOrigLocs(allocator: std.mem.Allocator, func: *const bc.VerifiedFunction) ![]OptLoc {
    const locs = try allocator.alloc(OptLoc, func.unfused_ops.len);
    @memset(locs, .{});
    if (func.debug_lines.len == 0) return locs;
    var di: usize = 0;
    var cur = OptLoc{};
    for (0..func.unfused_ops.len) |pc| {
        while (di < func.debug_lines.len and func.debug_lines[di].pc <= pc) {
            const e = func.debug_lines[di];
            cur = .{ .has_loc = true, .file_id = e.file_id, .line = e.line, .column = e.column };
            di += 1;
        }
        locs[pc] = cur;
    }
    return locs;
}

fn specializeDynOp(op: bc.Op, observed_tags: u32) ?struct { typed_op: bc.Op, tag: bc.ValTag } {
    const ta: u8 = @truncate((observed_tags >> 8) & 0xFF);
    const tb: u8 = @truncate(observed_tags & 0xFF);
    if (ta != tb) return null;
    const tag = std.enums.fromInt(bc.ValTag, ta) orelse return null;
    return switch (op) {
        .add_dyn => switch (tag) {
            .i32 => .{ .typed_op = .add_i32, .tag = .i32 },
            .f32 => .{ .typed_op = .add_f32, .tag = .f32 },
            .f64 => .{ .typed_op = .add_f64, .tag = .f64 },
            else => null,
        },
        .sub_dyn => switch (tag) {
            .i32 => .{ .typed_op = .sub_i32, .tag = .i32 },
            .f32 => .{ .typed_op = .sub_f32, .tag = .f32 },
            .f64 => .{ .typed_op = .sub_f64, .tag = .f64 },
            else => null,
        },
        .mul_dyn => switch (tag) {
            .i32 => .{ .typed_op = .mul_i32, .tag = .i32 },
            .f32 => .{ .typed_op = .mul_f32, .tag = .f32 },
            .f64 => .{ .typed_op = .mul_f64, .tag = .f64 },
            else => null,
        },
        .lt_dyn => switch (tag) {
            .i32 => .{ .typed_op = .lt_i32, .tag = .i32 },
            .f32 => .{ .typed_op = .lt_f32, .tag = .f32 },
            .f64 => .{ .typed_op = .lt_f64, .tag = .f64 },
            else => null,
        },
        .le_dyn => switch (tag) {
            .i32 => .{ .typed_op = .le_i32, .tag = .i32 },
            .f32 => .{ .typed_op = .le_f32, .tag = .f32 },
            .f64 => .{ .typed_op = .le_f64, .tag = .f64 },
            else => null,
        },
        .gt_dyn => switch (tag) {
            .i32 => .{ .typed_op = .gt_i32, .tag = .i32 },
            .f32 => .{ .typed_op = .gt_f32, .tag = .f32 },
            .f64 => .{ .typed_op = .gt_f64, .tag = .f64 },
            else => null,
        },
        .ge_dyn => switch (tag) {
            .i32 => .{ .typed_op = .ge_i32, .tag = .i32 },
            .f32 => .{ .typed_op = .ge_f32, .tag = .f32 },
            .f64 => .{ .typed_op = .ge_f64, .tag = .f64 },
            else => null,
        },
        else => null,
    };
}

fn isInlineableLeafCallee(
    mod: *const bc.VerifiedModule,
    callee_idx: u32,
    caller_idx: u32,
    cur_reg_count: u16,
) bool {
    if (callee_idx >= mod.functions.len or callee_idx == caller_idx) return false;
    const callee = &mod.functions[callee_idx];
    if (callee.handlers.len != 0) return false;
    if (callee.unfused_ops.len < 2 or callee.unfused_ops.len > 48) return false;
    if (@as(u32, cur_reg_count) + @as(u32, callee.reg_count) > bc.MAX_REGS) return false;
    for (callee.unfused_ops) |d| {
        const op_e: bc.Op = @enumFromInt(d.op);
        switch (op_e) {
            .call_direct,
            .call_method,
            .call_indirect,
            .call_vtable,
            .call_hot,
            .call_host,
            .host_call,
            .throw_exc,
            .catch_take,
            .span_new,
            .span_mut_new,
            .span_release,
            .byte_view_new,
            .byte_view_release,
            .scratch_mark,
            .scratch_rewind,
            .scratch_alloc_span,
            .scratch_alloc_read_span,
            .env_new,
            .make_closure,
            .guard_fn_id,
            .guard_shape,
            => return false,
            else => {},
        }
    }
    return true;
}

fn mergeCalleeRefMask(caller_mask: *u64, callee_mask: u64, reg_base: u16) void {
    if (reg_base >= 64) return;
    caller_mask.* |= (callee_mask << @intCast(reg_base));
}

fn projectedInlineOps(callee: *const bc.VerifiedFunction) usize {
    var ret_count: usize = 0;
    for (callee.unfused_ops) |d| {
        if (d.op == @intFromEnum(bc.Op.ret)) ret_count += 1;
    }
    // guard (1) + params/locals init (callee.reg_count) + body (ops + 1 extra br per ret) + fallback call (1)
    return 1 + @as(usize, callee.reg_count) + callee.unfused_ops.len + ret_count + 1;
}

fn emitInlinedCallee(
    allocator: std.mem.Allocator,
    out_ops: *std.ArrayListUnmanaged(OptOp),
    mod: *const bc.VerifiedModule,
    callee_idx: u32,
    call_ins: OptOp,
    arg_start: u16,
    arg_count: u16,
    reg_base: u16,
    join_patch_indices: *std.ArrayListUnmanaged(usize),
) !void {
    const callee = &mod.functions[callee_idx];
    const callee_locs = try buildOrigLocs(allocator, callee);
    defer allocator.free(callee_locs);

    for (0..arg_count) |k| {
        try out_ops.append(allocator, .{
            .op = .mov,
            .dst = reg_base + @as(u16, @intCast(k)),
            .a = arg_start + @as(u16, @intCast(k)),
            .span = call_ins.span,
            .loc = call_ins.loc,
            .weight = call_ins.weight,
        });
    }
    for (arg_count..callee.reg_count) |k| {
        try out_ops.append(allocator, .{
            .op = .const_undef,
            .dst = reg_base + @as(u16, @intCast(k)),
            .span = call_ins.span,
            .loc = call_ins.loc,
            .weight = call_ins.weight,
        });
    }

    const n = callee.unfused_ops.len;
    const c_map = try allocator.alloc(u32, n + 1);
    defer allocator.free(c_map);

    const mapper = passes.RegMapper{ .shift = reg_base };
    const body_emit_start = out_ops.items.len;
    for (callee.unfused_ops, 0..) |d, cpc| {
        c_map[cpc] = @intCast(out_ops.items.len);
        const op_e: bc.Op = @enumFromInt(d.op);
        const eff_loc = if (callee_locs[cpc].has_loc) callee_locs[cpc] else call_ins.loc;
        const eff_span = if (callee.cold_spans[cpc].end > callee.cold_spans[cpc].start) callee.cold_spans[cpc] else call_ins.span;

        if (op_e == .ret) {
            if (d.a == 0xFFFF) {
                try out_ops.append(allocator, .{
                    .op = .const_undef,
                    .dst = call_ins.dst,
                    .span = eff_span,
                    .loc = eff_loc,
                    .weight = call_ins.weight,
                });
            } else {
                try out_ops.append(allocator, .{
                    .op = .mov,
                    .dst = call_ins.dst,
                    .a = reg_base + d.a,
                    .span = eff_span,
                    .loc = eff_loc,
                    .weight = call_ins.weight,
                });
            }
            try join_patch_indices.append(allocator, out_ops.items.len);
            try out_ops.append(allocator, .{
                .op = .br,
                .imm32 = 0,
                .span = eff_span,
                .loc = eff_loc,
                .weight = call_ins.weight,
                .target_resolved = true,
            });
        } else {
            var shifted = OptOp{
                .op = op_e,
                .dst = d.dst,
                .a = d.a,
                .b = d.b,
                .imm32 = d.imm32,
                .span = eff_span,
                .loc = eff_loc,
                .weight = call_ins.weight,
            };
            passes.rewriteOpRegsWith(&shifted, mapper);
            try out_ops.append(allocator, shifted);
        }
    }
    c_map[n] = @intCast(out_ops.items.len);

    for (out_ops.items[body_emit_start..]) |*ins| {
        if (ins.target_resolved) continue;
        switch (ins.op) {
            .br, .cond_br => {
                ins.imm32 = @intCast(c_map[@intCast(ins.imm32)]);
                ins.target_resolved = true;
            },
            .macro_branch_loop => {
                ins.dst = @intCast(c_map[ins.dst]);
                ins.target_resolved = true;
            },
            else => {},
        }
    }
}

/// Pass 1: Guarded monomorphic specialization (`guard_fn_id` / `guard_shape`) & leaf-call inlining.
fn runPass1GuardsAndInline(
    allocator: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    fn_idx: u32,
    fn_prof: *const pgo.FnProfile,
    ops: *std.ArrayListUnmanaged(OptOp),
    handlers: []bc.ExceptionHandler,
    reg_count: *u16,
    ref_reg_mask: *u64,
    cfg: OptimizeConfig,
    stats: *OptimizeStats,
) !void {
    const old_ops = ops.items;
    var out: std.ArrayListUnmanaged(OptOp) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, old_ops.len + 16);

    const old_to_new = try allocator.alloc(u32, old_ops.len + 1);
    defer allocator.free(old_to_new);

    var join_patches: std.ArrayListUnmanaged(usize) = .empty;
    defer join_patches.deinit(allocator);

    for (old_ops, 0..) |ins, pc| {
        old_to_new[pc] = @intCast(out.items.len);
        const remaining_ops = old_ops.len - (pc + 1);
        const sample_opt = fn_prof.findPc(@intCast(pc));

        // 1A. Guarded monomorphic dynamic arithmetic/comparison specialization
        if (cfg.enable_guards) {
            if (sample_opt) |sp| {
                if (sp.kind == .operand_tag and sp.isMonomorphic(cfg.min_hot_count, 95)) {
                    if (specializeDynOp(ins.op, sp.dominant_id)) |spec| {
                        const add_ops: usize = if (ins.b != ins.a) 5 else 4;
                        if (out.items.len + add_ops + remaining_ops <= bc.MAX_OPS_PER_FN) {
                            const g0_idx = out.items.len;
                            try out.append(allocator, .{
                                .op = .guard_fn_id,
                                .dst = 0,
                                .a = ins.a,
                                .b = @intFromEnum(bc.GuardFnMode.val_tag),
                                .imm32 = @intFromEnum(spec.tag),
                                .span = ins.span,
                                .loc = ins.loc,
                                .weight = ins.weight,
                                .target_resolved = true,
                            });
                            var g1_idx_opt: ?usize = null;
                            if (ins.b != ins.a) {
                                g1_idx_opt = out.items.len;
                                try out.append(allocator, .{
                                    .op = .guard_fn_id,
                                    .dst = 0,
                                    .a = ins.b,
                                    .b = @intFromEnum(bc.GuardFnMode.val_tag),
                                    .imm32 = @intFromEnum(spec.tag),
                                    .span = ins.span,
                                    .loc = ins.loc,
                                    .weight = ins.weight,
                                    .target_resolved = true,
                                });
                            }
                            try out.append(allocator, .{
                                .op = spec.typed_op,
                                .dst = ins.dst,
                                .a = ins.a,
                                .b = ins.b,
                                .imm32 = ins.imm32,
                                .span = ins.span,
                                .loc = ins.loc,
                                .weight = ins.weight,
                            });
                            const br_idx = out.items.len;
                            try out.append(allocator, .{
                                .op = .br,
                                .imm32 = 0,
                                .span = ins.span,
                                .loc = ins.loc,
                                .weight = ins.weight,
                                .target_resolved = true,
                            });
                            const fb_pc: u16 = @intCast(out.items.len);
                            try out.append(allocator, ins);
                            const join_pc: i32 = @intCast(out.items.len);
                            out.items[g0_idx].dst = fb_pc;
                            if (g1_idx_opt) |g1i| out.items[g1i].dst = fb_pc;
                            out.items[br_idx].imm32 = join_pc;
                            stats.guards_inserted += if (g1_idx_opt != null) 2 else 1;
                            continue;
                        }
                    }
                }
            }
        }

        // 1B. Guarded monomorphic `call_indirect` / `call_vtable` & hot `call_direct` leaf inlining
        if (cfg.enable_inline and cfg.enable_guards) {
            if (ins.op == .call_indirect) {
                if (sample_opt) |sp| {
                    const callee_idx = sp.dominant_id;
                    if (sp.isMonomorphic(cfg.min_hot_count, 95) and
                        isInlineableLeafCallee(mod, callee_idx, fn_idx, reg_count.*) and
                        mod.functions[callee_idx].param_count == ins.b and
                        out.items.len + projectedInlineOps(&mod.functions[callee_idx]) + remaining_ops <= bc.MAX_OPS_PER_FN)
                    {
                        const guard_idx = out.items.len;
                        try out.append(allocator, .{
                            .op = .guard_fn_id,
                            .dst = 0,
                            .a = ins.a,
                            .b = @intFromEnum(bc.GuardFnMode.closure_fn_id),
                            .imm32 = @intCast(callee_idx),
                            .span = ins.span,
                            .loc = ins.loc,
                            .weight = ins.weight,
                            .target_resolved = true,
                        });
                        const reg_base = reg_count.*;
                        reg_count.* += mod.functions[callee_idx].reg_count;
                        mergeCalleeRefMask(ref_reg_mask, mod.functions[callee_idx].ref_reg_mask, reg_base);
                        join_patches.clearRetainingCapacity();
                        try emitInlinedCallee(allocator, &out, mod, callee_idx, ins, ins.a + 1, ins.b, reg_base, &join_patches);
                        const fb_pc: u16 = @intCast(out.items.len);
                        try out.append(allocator, ins);
                        const join_pc: i32 = @intCast(out.items.len);
                        out.items[guard_idx].dst = fb_pc;
                        for (join_patches.items) |ji| out.items[ji].imm32 = join_pc;
                        stats.guards_inserted += 1;
                        stats.calls_inlined += 1;
                        continue;
                    }
                }
            } else if (ins.op == .call_vtable) {
                if (sample_opt) |sp| {
                    if (sp.isMonomorphic(cfg.min_hot_count, 95)) {
                        const tid = sp.dominant_id;
                        const vslot: usize = @intCast(ins.imm32);
                        if (mod.findTypeEntry(tid)) |te| {
                            if (vslot < te.vtable_fn_indices.len) {
                                const callee_idx = te.vtable_fn_indices[vslot];
                                if (callee_idx != 0xFFFFFFFF and
                                    isInlineableLeafCallee(mod, callee_idx, fn_idx, reg_count.*) and
                                    mod.functions[callee_idx].param_count == ins.b and
                                    out.items.len + projectedInlineOps(&mod.functions[callee_idx]) + remaining_ops <= bc.MAX_OPS_PER_FN)
                                {
                                    const guard_idx = out.items.len;
                                    try out.append(allocator, .{
                                        .op = .guard_fn_id,
                                        .dst = 0,
                                        .a = ins.a,
                                        .b = @intFromEnum(bc.GuardFnMode.vtable_type_id),
                                        .imm32 = @bitCast(tid),
                                        .span = ins.span,
                                        .loc = ins.loc,
                                        .weight = ins.weight,
                                        .target_resolved = true,
                                    });
                                    const reg_base = reg_count.*;
                                    reg_count.* += mod.functions[callee_idx].reg_count;
                                    mergeCalleeRefMask(ref_reg_mask, mod.functions[callee_idx].ref_reg_mask, reg_base);
                                    join_patches.clearRetainingCapacity();
                                    try emitInlinedCallee(allocator, &out, mod, callee_idx, ins, ins.a, ins.b, reg_base, &join_patches);
                                    const fb_pc: u16 = @intCast(out.items.len);
                                    try out.append(allocator, ins);
                                    const join_pc: i32 = @intCast(out.items.len);
                                    out.items[guard_idx].dst = fb_pc;
                                    for (join_patches.items) |ji| out.items[ji].imm32 = join_pc;
                                    stats.guards_inserted += 1;
                                    stats.calls_inlined += 1;
                                    continue;
                                }
                            }
                        }
                    }
                }
            } else if (ins.op == .call_direct) {
                const callee_idx: u32 = @intCast(ins.imm32);
                const hot_site = if (sample_opt) |sp| sp.exec_count >= cfg.min_hot_count else false;
                if (hot_site and
                    isInlineableLeafCallee(mod, callee_idx, fn_idx, reg_count.*) and
                    mod.functions[callee_idx].param_count == ins.b and
                    out.items.len + projectedInlineOps(&mod.functions[callee_idx]) + remaining_ops <= bc.MAX_OPS_PER_FN)
                {
                    const guard_idx = out.items.len;
                    try out.append(allocator, .{
                        .op = .guard_fn_id,
                        .dst = 0,
                        .a = 0xFFFF,
                        .b = @intFromEnum(bc.GuardFnMode.direct_fn_unpatched),
                        .imm32 = @intCast(callee_idx),
                        .span = ins.span,
                        .loc = ins.loc,
                        .weight = ins.weight,
                        .target_resolved = true,
                    });
                    const reg_base = reg_count.*;
                    reg_count.* += mod.functions[callee_idx].reg_count;
                    mergeCalleeRefMask(ref_reg_mask, mod.functions[callee_idx].ref_reg_mask, reg_base);
                    join_patches.clearRetainingCapacity();
                    try emitInlinedCallee(allocator, &out, mod, callee_idx, ins, ins.a, ins.b, reg_base, &join_patches);
                    const fb_pc: u16 = @intCast(out.items.len);
                    try out.append(allocator, ins);
                    const join_pc: i32 = @intCast(out.items.len);
                    out.items[guard_idx].dst = fb_pc;
                    for (join_patches.items) |ji| out.items[ji].imm32 = join_pc;
                    stats.guards_inserted += 1;
                    stats.calls_inlined += 1;
                    continue;
                }
            }
        }

        try out.append(allocator, ins);
    }
    old_to_new[old_ops.len] = @intCast(out.items.len);

    passes.remapUnresolvedTargetsAndHandlers(out.items, handlers, old_to_new);
    ops.deinit(allocator);
    ops.* = out;
}

/// Reconstruct strictly ascending `TSFGDBG1` line entries from per-instruction `OptLoc`.
fn buildAscendingDebugLines(allocator: std.mem.Allocator, ops: []const OptOp) ![]bc.DebugLineEntry {
    var list: std.ArrayListUnmanaged(bc.DebugLineEntry) = .empty;
    errdefer list.deinit(allocator);
    var have_prev = false;
    var prev_file: u16 = 0;
    var prev_line: u32 = 0;
    var prev_col: u32 = 0;
    for (ops, 0..) |ins, pc| {
        if (!ins.loc.has_loc) continue;
        if (!have_prev or ins.loc.file_id != prev_file or ins.loc.line != prev_line or ins.loc.column != prev_col) {
            try list.append(allocator, .{
                .pc = @intCast(pc),
                .file_id = ins.loc.file_id,
                .line = ins.loc.line,
                .column = ins.loc.column,
            });
            have_prev = true;
            prev_file = ins.loc.file_id;
            prev_line = ins.loc.line;
            prev_col = ins.loc.column;
        }
    }
    return list.toOwnedSlice(allocator);
}

/// Core offline PGO rewriter: verifies `.tbc` & `.tprof` (fail-closed on hash mismatch),
/// optimizes hot functions, remaps handlers & strictly ascending `TSFGDBG1` lines, re-encodes
/// with fresh 48B SHA-256 header, and self-verifies the output via `verifyAndPredecode`.
pub fn optimizeTbcBytes(
    allocator: std.mem.Allocator,
    in_tbc_bytes: []const u8,
    tprof_bytes: []const u8,
    cfg: OptimizeConfig,
) !OptimizeResult {
    var mod = try bc.verifyAndPredecode(allocator, in_tbc_bytes, null);
    defer mod.deinit();

    const expected_sha: ?[32]u8 = if (cfg.allow_stale_profile) null else pgo.computeModuleSha256(in_tbc_bytes);
    var prof = try pgo.decodeProfile(allocator, tprof_bytes, expected_sha);
    defer prof.deinit();

    var stats = OptimizeStats{
        .functions_total = @intCast(mod.functions.len),
        .input_bytes = in_tbc_bytes.len,
    };

    const raw_types = try allocator.alloc(bc.RawTypeSpec, mod.type_table.len);
    defer allocator.free(raw_types);
    for (mod.type_table, 0..) |t, ti| {
        raw_types[ti] = .{
            .numeric_type_id = t.numeric_type_id,
            .kind = t.kind,
            .scalar_fields = t.scalar_fields,
            .ref_fields = t.ref_fields,
            .vtable_fn_indices = t.vtable_fn_indices,
        };
    }

    const raw_strs = try allocator.alloc([]const u16, mod.const_pool_str.len);
    defer allocator.free(raw_strs);
    for (mod.const_pool_str, 0..) |s, si| raw_strs[si] = s;

    const raw_dbg_files = try allocator.alloc([]const u8, mod.debug_files.len);
    defer allocator.free(raw_dbg_files);
    for (mod.debug_files, 0..) |df, di| raw_dbg_files[di] = df;

    const out_fns = try allocator.alloc(bc.RawFnSpec, mod.functions.len);
    defer allocator.free(out_fns);
    const owned_ops = try allocator.alloc([]bc.RawOpSpec, mod.functions.len);
    const owned_handlers = try allocator.alloc([]bc.ExceptionHandler, mod.functions.len);
    const owned_lines = try allocator.alloc([]bc.DebugLineEntry, mod.functions.len);
    var built_fns: usize = 0;
    defer {
        for (0..built_fns) |bi| {
            allocator.free(owned_ops[bi]);
            if (owned_handlers[bi].len > 0) allocator.free(owned_handlers[bi]);
            if (owned_lines[bi].len > 0) allocator.free(owned_lines[bi]);
        }
        allocator.free(owned_ops);
        allocator.free(owned_handlers);
        allocator.free(owned_lines);
    }

    for (mod.functions, 0..) |*f, fi| {
        stats.input_ops += @intCast(f.unfused_ops.len);
        const fn_prof_opt = prof.findFnById(f.function_id) orelse prof.findFn(@intCast(fi));
        const is_hot = if (fn_prof_opt) |fp|
            (fp.call_count >= cfg.min_hot_count or fp.maxPcExec() >= cfg.min_hot_count)
        else
            false;

        const orig_locs = try buildOrigLocs(allocator, f);
        defer allocator.free(orig_locs);

        var opt_ops: std.ArrayListUnmanaged(OptOp) = .empty;
        defer opt_ops.deinit(allocator);
        try opt_ops.ensureTotalCapacity(allocator, f.unfused_ops.len);
        for (f.unfused_ops, 0..) |d, pc| {
            const w: u64 = if (fn_prof_opt) |fp| (if (fp.findPc(@intCast(pc))) |e| e.exec_count else 1) else 1;
            try opt_ops.append(allocator, .{
                .op = @enumFromInt(d.op),
                .dst = d.dst,
                .a = d.a,
                .b = d.b,
                .imm32 = d.imm32,
                .span = f.cold_spans[pc],
                .loc = orig_locs[pc],
                .weight = w,
            });
        }

        const handlers_copy: []bc.ExceptionHandler = if (f.handlers.len > 0) try allocator.dupe(bc.ExceptionHandler, f.handlers) else &.{};
        errdefer if (handlers_copy.len > 0) allocator.free(handlers_copy);
        var cur_reg_count: u16 = f.reg_count;
        var cur_ref_mask: u64 = f.ref_reg_mask;

        if (is_hot) {
            stats.functions_optimized += 1;
            if (fn_prof_opt) |fp| {
                try runPass1GuardsAndInline(allocator, &mod, @intCast(fi), fp, &opt_ops, handlers_copy, &cur_reg_count, &cur_ref_mask, cfg, &stats);
            }
            var pass_cnt = passes.PassCounters{};
            if (cfg.enable_macros) {
                try passes.runPass2MacroCollapse(allocator, &opt_ops, handlers_copy, &pass_cnt);
            }
            try passes.runPass3PeepholeBranches(allocator, &opt_ops, handlers_copy);
            if (cfg.enable_reg_compact) {
                passes.runPass4LocalRegCompaction(opt_ops.items, f.param_count, &cur_reg_count, &cur_ref_mask, &pass_cnt);
            }
            stats.macros_emitted += pass_cnt.macros_emitted;
            stats.regs_compacted += pass_cnt.regs_compacted;
            stats.handlers_remapped += @intCast(handlers_copy.len);
        }

        const raw_ops = try allocator.alloc(bc.RawOpSpec, opt_ops.items.len);
        errdefer allocator.free(raw_ops);
        for (opt_ops.items, 0..) |o, oi| {
            raw_ops[oi] = .{
                .op = o.op,
                .dst = o.dst,
                .a = o.a,
                .b = o.b,
                .imm32 = o.imm32,
                .start = o.span.start,
                .end = o.span.end,
            };
        }

        const dbg_lines = try buildAscendingDebugLines(allocator, opt_ops.items);
        errdefer if (dbg_lines.len > 0) allocator.free(dbg_lines);
        if (is_hot) stats.debug_lines_remapped += @intCast(dbg_lines.len);
        stats.output_ops += @intCast(raw_ops.len);

        owned_ops[fi] = raw_ops;
        owned_handlers[fi] = handlers_copy;
        owned_lines[fi] = dbg_lines;
        built_fns += 1;

        out_fns[fi] = .{
            .function_id = f.function_id,
            .param_count = f.param_count,
            .reg_count = cur_reg_count,
            .ref_reg_mask = cur_ref_mask,
            .is_exported = f.is_exported,
            .name = f.name,
            .sig_hash = f.sig_hash,
            .effect_hash = f.effect_hash,
            .capture_layout_hash = f.capture_layout_hash,
            .ops = raw_ops,
            .handlers = handlers_copy,
            .debug_lines = dbg_lines,
        };
    }

    const out_bytes = try bc.encodeModule(allocator, .{
        .module_id = mod.module_id,
        .abi_hash = mod.abi_hash,
        .static_schema_hash = mod.static_schema_hash,
        .code_version = mod.code_version,
        .global_count = mod.global_count,
        .required_capabilities = mod.required_capabilities,
        .const_pool_f64 = mod.const_pool_f64,
        .const_pool_str = raw_strs,
        .type_table = raw_types,
        .debug_files = raw_dbg_files,
        .functions = out_fns,
        .force_v3 = true,
    });
    errdefer allocator.free(out_bytes);

    var verified = try bc.verifyAndPredecode(allocator, out_bytes, null);
    verified.deinit();

    stats.output_bytes = out_bytes.len;
    return .{
        .allocator = allocator,
        .bytes = out_bytes,
        .stats = stats,
    };
}

pub fn runOptimizeTbcCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: args_mod.OptimizeTbcOpts,
) !u8 {
    const abs_in = try ju.resolvePathAlloc(allocator, io, opts.input_tbc);
    defer allocator.free(abs_in);
    if (!ju.fileExists(io, abs_in)) {
        const msg = try std.fmt.allocPrint(allocator, "r05-pgo-input: input .tbc file not found '{s}'\n", .{opts.input_tbc});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }

    const abs_prof = try ju.resolvePathAlloc(allocator, io, opts.profile_path);
    defer allocator.free(abs_prof);
    if (!ju.fileExists(io, abs_prof)) {
        const msg = try std.fmt.allocPrint(allocator, "r05-pgo-profile: profile .tprof file not found '{s}'\n", .{opts.profile_path});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }

    const in_bytes = try ju.readFileAlloc(allocator, io, abs_in, bc.MAX_BYTES);
    defer allocator.free(in_bytes);
    const prof_bytes = try ju.readFileAlloc(allocator, io, abs_prof, pgo.MAX_TPROF_BYTES);
    defer allocator.free(prof_bytes);

    var res = optimizeTbcBytes(allocator, in_bytes, prof_bytes, .{
        .allow_stale_profile = opts.allow_stale_profile,
        .min_hot_count = opts.min_hot_count,
        .enable_inline = !opts.no_inline,
        .enable_macros = !opts.no_macros,
        .enable_reg_compact = !opts.no_reg_compact,
    }) catch |err| {
        const code = switch (err) {
            error.ModuleHashMismatch => "r05-pgo-hash-mismatch",
            error.BadMagic, error.VersionMismatch, error.InvalidFlags, error.IntegrityMismatch, error.Truncated, error.TrailingBytes, error.InvalidProfile, error.SizeLimit => "r05-pgo-invalid-profile",
            else => "r05-pgo-optimize-failed",
        };
        if (opts.json) {
            var jbuf: std.ArrayListUnmanaged(u8) = .empty;
            defer jbuf.deinit(allocator);
            try jbuf.print(allocator, "{{\"status\":\"reject\",\"code\":\"{s}\",\"error\":\"{s}\"}}\n", .{ code, @errorName(err) });
            try ju.writeStdout(io, jbuf.items);
        }
        const emsg = try std.fmt.allocPrint(allocator, "{s}: {s}\n", .{ code, @errorName(err) });
        defer allocator.free(emsg);
        try ju.writeStderr(io, emsg);
        return 2;
    };
    defer res.deinit();

    const abs_out = try ju.resolvePathAlloc(allocator, io, opts.out_path);
    defer allocator.free(abs_out);
    try ju.writeFileBytes(io, abs_out, res.bytes);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    if (opts.json) {
        try out.appendSlice(allocator, "{\"status\":\"ok\",\"input\":");
        try ju.appendJsonString(&out, allocator, abs_in);
        try out.appendSlice(allocator, ",\"profile\":");
        try ju.appendJsonString(&out, allocator, abs_prof);
        try out.appendSlice(allocator, ",\"output\":");
        try ju.appendJsonString(&out, allocator, abs_out);
        try out.print(
            allocator,
            ",\"functionsTotal\":{d},\"functionsOptimized\":{d},\"guardsInserted\":{d},\"callsInlined\":{d},\"macrosEmitted\":{d},\"regsCompacted\":{d},\"handlersRemapped\":{d},\"debugLinesRemapped\":{d},\"inputOps\":{d},\"outputOps\":{d},\"inputBytes\":{d},\"outputBytes\":{d}}}\n",
            .{
                res.stats.functions_total,
                res.stats.functions_optimized,
                res.stats.guards_inserted,
                res.stats.calls_inlined,
                res.stats.macros_emitted,
                res.stats.regs_compacted,
                res.stats.handlers_remapped,
                res.stats.debug_lines_remapped,
                res.stats.input_ops,
                res.stats.output_ops,
                res.stats.input_bytes,
                res.stats.output_bytes,
            },
        );
    } else {
        try out.print(
            allocator,
            "tsfgc optimize-tbc: {s} -> {s} (optFns={d}/{d}, guards={d}, inlined={d}, macros={d}, regsCompacted={d}, ops {d}->{d})\n",
            .{
                opts.input_tbc,
                opts.out_path,
                res.stats.functions_optimized,
                res.stats.functions_total,
                res.stats.guards_inserted,
                res.stats.calls_inlined,
                res.stats.macros_emitted,
                res.stats.regs_compacted,
                res.stats.input_ops,
                res.stats.output_ops,
            },
        );
    }
    try ju.writeStdout(io, out.items);
    return 0;
}

// ============================================================================
// Unit Tests: Offline PGO Rewriting, Handler & DebugLine Remapping, Fail-Closed
// ============================================================================
fn testFnId(tag: u8) [32]u8 {
    var out = [_]u8{0} ** 32;
    out[0] = tag;
    return out;
}

test "S9 optimize-tbc: profile capture -> optimize -> guards + macros + handler & TSFGDBG1 parity + stale hash reject" {
    const alloc = std.testing.allocator;
    const core_rt = try rt.core_rt.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer core_rt.destroy();

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .add_dyn, .dst = 2, .a = 0, .b = 1, .start = 10, .end = 18 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 3, .start = 20, .end = 24 },
        .{ .op = .mul_i32, .dst = 6, .a = 2, .b = 5, .start = 24, .end = 28 },
        .{ .op = .add_i32, .dst = 3, .a = 6, .b = 1, .start = 28, .end = 32 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 0, .start = 40, .end = 44 },
        .{ .op = .lt_i32, .dst = 8, .a = 0, .b = 7, .start = 44, .end = 48 },
        .{ .op = .bool_not, .dst = 9, .a = 8, .start = 44, .end = 48 },
        .{ .op = .cond_br, .a = 9, .imm32 = 10, .start = 44, .end = 48 },
        .{ .op = .throw_exc, .a = 3, .start = 50, .end = 56 },
        .{ .op = .ret, .a = 3, .start = 60, .end = 66 },
        .{ .op = .catch_take, .dst = 4, .start = 70, .end = 76 },
        .{ .op = .const_i32, .dst = 7, .imm32 = 100, .start = 76, .end = 80 },
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 7, .start = 80, .end = 86 },
        .{ .op = .ret, .a = 4, .start = 86, .end = 92 },
    };
    const handlers = [_]bc.ExceptionHandler{
        .{ .try_start = 5, .try_end = 10, .handler_pc = 11, .is_finally = false },
    };
    const dbg_lines = [_]bc.DebugLineEntry{
        .{ .pc = 0, .file_id = 0, .line = 1, .column = 1 },
        .{ .pc = 1, .file_id = 0, .line = 2, .column = 5 },
        .{ .pc = 2, .file_id = 0, .line = 3, .column = 5 },
        .{ .pc = 9, .file_id = 0, .line = 6, .column = 9 },
        .{ .pc = 11, .file_id = 0, .line = 8, .column = 5 },
    };

    const in_bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x51} ** 32,
        .abi_hash = [_]u8{0x52} ** 32,
        .static_schema_hash = [_]u8{0x53} ** 32,
        .debug_files = &.{"pgo_unit.ts"},
        .functions = &.{.{
            .function_id = testFnId(1),
            .param_count = 2,
            .reg_count = 12,
            .is_exported = true,
            .name = "work",
            .ops = &ops,
            .handlers = &handlers,
            .debug_lines = &dbg_lines,
        }},
    });
    defer alloc.free(in_bytes);

    var base_mod = try bc.verifyAndPredecode(alloc, in_bytes, null);
    defer base_mod.deinit();

    var profiler = try pgo.PgoProfiler.init(alloc, &base_mod);
    defer profiler.deinit();

    for (0..8) |iter| {
        const res = rt.vm.eval_bytecode(core_rt, &base_mod, testFnId(1), &.{
            rt.vm.TypedVal.fromI32(@intCast(iter + 1)),
            rt.vm.TypedVal.fromI32(4),
        }, &core_rt.capabilities, .{ .pgo_profiler = &profiler });
        try std.testing.expectEqual(rt.vm.OutcomeStatus.ok, res.status);
    }

    const tprof_bytes = try profiler.encodeAlloc(alloc);
    defer alloc.free(tprof_bytes);

    var opt_res = try optimizeTbcBytes(alloc, in_bytes, tprof_bytes, .{ .min_hot_count = 4 });
    defer opt_res.deinit();
    try std.testing.expectEqual(@as(u32, 1), opt_res.stats.functions_optimized);
    try std.testing.expect(opt_res.stats.guards_inserted >= 2);
    try std.testing.expect(opt_res.stats.macros_emitted >= 1);
    try std.testing.expectEqual(@as(u32, 1), opt_res.stats.handlers_remapped);
    try std.testing.expect(opt_res.stats.debug_lines_remapped >= 4);

    // Stale/mismatched profile MUST fail closed
    const bad_tbc = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = [_]u8{0x99} ** 32,
        .abi_hash = [_]u8{0x52} ** 32,
        .static_schema_hash = [_]u8{0x53} ** 32,
        .functions = &.{.{ .function_id = testFnId(1), .param_count = 2, .reg_count = 12, .ops = &ops }},
    });
    defer alloc.free(bad_tbc);
    try std.testing.expectError(error.ModuleHashMismatch, optimizeTbcBytes(alloc, bad_tbc, tprof_bytes, .{}));

    var opt_mod = try bc.verifyAndPredecode(alloc, opt_res.bytes, null);
    defer opt_mod.deinit();

    const base_ok = rt.vm.eval_bytecode(core_rt, &base_mod, testFnId(1), &.{ rt.vm.TypedVal.fromI32(5), rt.vm.TypedVal.fromI32(4) }, &core_rt.capabilities, .{});
    const opt_ok = rt.vm.eval_bytecode(core_rt, &opt_mod, testFnId(1), &.{ rt.vm.TypedVal.fromI32(5), rt.vm.TypedVal.fromI32(4) }, &core_rt.capabilities, .{});
    try std.testing.expectEqual(@as(i32, 31), opt_ok.value.asI32());
    try std.testing.expectEqual(base_ok.value.asI32(), opt_ok.value.asI32());

    const base_exc = rt.vm.eval_bytecode(core_rt, &base_mod, testFnId(1), &.{ rt.vm.TypedVal.fromI32(-2), rt.vm.TypedVal.fromI32(4) }, &core_rt.capabilities, .{});
    const opt_exc = rt.vm.eval_bytecode(core_rt, &opt_mod, testFnId(1), &.{ rt.vm.TypedVal.fromI32(-2), rt.vm.TypedVal.fromI32(4) }, &core_rt.capabilities, .{});
    try std.testing.expectEqual(rt.vm.OutcomeStatus.ok, opt_exc.status);
    try std.testing.expectEqual(@as(i32, 110), opt_exc.value.asI32());
    try std.testing.expectEqual(base_exc.value.asI32(), opt_exc.value.asI32());

    const f_a = rt.vm.TypedVal.fromF64Bits(@bitCast(@as(f64, 5.0)));
    const f_b = rt.vm.TypedVal.fromF64Bits(@bitCast(@as(f64, 4.0)));
    const opt_deopt_f = rt.vm.eval_bytecode(core_rt, &opt_mod, testFnId(1), &.{ f_a, f_b }, &core_rt.capabilities, .{ .use_superinstructions = true });
    const opt_deopt_u = rt.vm.eval_bytecode(core_rt, &opt_mod, testFnId(1), &.{ f_a, f_b }, &core_rt.capabilities, .{ .use_superinstructions = false });
    try std.testing.expectEqual(opt_deopt_u.status, opt_deopt_f.status);
    try std.testing.expectEqual(opt_deopt_u.value.asI32(), opt_deopt_f.value.asI32());
    try std.testing.expectEqual(opt_deopt_u.instructions_executed, opt_deopt_f.instructions_executed);
}
