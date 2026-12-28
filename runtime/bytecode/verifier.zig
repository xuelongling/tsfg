// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const predecode = @import("../vm/predecode.zig");

const MAGIC = bc.MAGIC;
const VERSION = bc.VERSION;
const VERSION_V2 = bc.VERSION_V2;
const VERSION_V3 = bc.VERSION_V3;
const MAX_BYTES = bc.MAX_BYTES;
const MAX_FUNCTIONS = bc.MAX_FUNCTIONS;
const MAX_REGS = bc.MAX_REGS;
const MAX_OPS_PER_FN = bc.MAX_OPS_PER_FN;
const MAX_HANDLERS_PER_FN = bc.MAX_HANDLERS_PER_FN;
const MAX_TYPES = bc.MAX_TYPES;
const MAX_VTABLE_LEN = bc.MAX_VTABLE_LEN;
const MAX_FN_NAME_LEN = bc.MAX_FN_NAME_LEN;
const VerifyError = bc.VerifyError;
const TypeKind = bc.TypeKind;
const Op = bc.Op;
const DecodedOp = bc.DecodedOp;
const SourceSpan = bc.SourceSpan;
const ExceptionHandler = bc.ExceptionHandler;
const TypeEntry = bc.TypeEntry;
const VerifiedFunction = bc.VerifiedFunction;
const VerifiedModule = bc.VerifiedModule;
// ============================================================================
// Pre-Load Verifier + Sound Fuel-Stripped CFG Cycle Check + Liveness-Proved Fusion
// ============================================================================
const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *Cursor, n: usize) VerifyError![]const u8 {
        if (n > self.bytes.len - self.pos) return error.Truncated;
        const s = self.bytes[self.pos..][0..n];
        self.pos += n;
        return s;
    }

    fn readInt(self: *Cursor, comptime T: type) VerifyError!T {
        const s = try self.take(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }

    fn readBytes32(self: *Cursor) VerifyError![32]u8 {
        const s = try self.take(32);
        return s[0..32].*;
    }
};

fn isDiskOpcode(raw: u8, ver: u32) bool {
    if (ver >= VERSION_V3) {
        return switch (raw) {
            0...7, 10...195 => true,
            else => false,
        };
    }
    return switch (raw) {
        0...7, 10...105 => true,
        else => false,
    };
}

fn findHandlerForPc(handlers: []const ExceptionHandler, pc: usize) ?usize {
    const pc32: u32 = @intCast(pc);
    for (handlers) |h| {
        if (pc32 >= h.try_start and pc32 < h.try_end) return @intCast(h.handler_pc);
    }
    return null;
}

fn opCanThrow(op_e: Op) bool {
    return switch (op_e) {
        .throw_exc, .call_direct, .call_indirect, .call_method, .call_hot, .call_vtable, .call_host => true,
        else => false,
    };
}

/// Sound Fuel-Stripped CFG 3-Color Iterative DFS Cycle Detection.
/// Removes ALL outgoing edges from loop-fuel instructions (`Op.fuel` with `a == 2`,
/// and metered `Op.macro_branch_loop` sub `fuel_inc_lt_br_i32`),
/// keeps ALL normal branch/fallthrough/guard edges AND exception handler edges, and verifies
/// the resulting graph is a DAG. Returns `error.UnmeteredLoop` on ANY cycle (including
/// multi-block, irreducible, jump-over-fuel, forward-branch-only, or throw-handler cycles!).
fn verifyFuelStrippedCfgAcyclic(
    allocator: std.mem.Allocator,
    ops: []const DecodedOp,
    handlers: []const ExceptionHandler,
) VerifyError!void {
    const n = ops.len;
    const color = allocator.alloc(u8, n) catch return error.OutOfMemory;
    defer allocator.free(color);
    @memset(color, 0); // 0=white, 1=gray(on stack), 2=black(done)

    const Frame = struct {
        node: usize,
        edge_idx: u8,
    };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);

    for (0..n) |start| {
        if (color[start] != 0) continue;
        color[start] = 1;
        stack.append(allocator, .{ .node = start, .edge_idx = 0 }) catch return error.OutOfMemory;

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const u = top.node;
            const ins = ops[u];
            const op_e: Op = @enumFromInt(ins.op);

            // Strip ALL outgoing edges from loop fuel metering instructions (a == 2)
            // and unconditionally-metered `macro_branch_loop.fuel_inc_lt_br_i32`
            if ((op_e == .fuel and ins.a == 2) or
                (op_e == .macro_branch_loop and bc.unpackMacroSub(ins.imm32) == @intFromEnum(bc.MacroBranchLoop.fuel_inc_lt_br_i32)))
            {
                color[u] = 2;
                _ = stack.pop();
                continue;
            }

            // Collect up to 3 outgoing CFG edges for node `u`
            var edges: [3]usize = undefined;
            var edge_len: u8 = 0;
            switch (op_e) {
                .br => {
                    edges[edge_len] = @intCast(ins.imm32);
                    edge_len += 1;
                },
                .cond_br => {
                    edges[edge_len] = @intCast(ins.imm32);
                    edge_len += 1;
                    if (u + 1 < n) {
                        edges[edge_len] = u + 1;
                        edge_len += 1;
                    }
                },
                .guard_fn_id, .guard_shape, .macro_branch_loop => {
                    edges[edge_len] = ins.dst;
                    edge_len += 1;
                    if (u + 1 < n) {
                        edges[edge_len] = u + 1;
                        edge_len += 1;
                    }
                },
                .ret, .unreachable_trap => {},
                .throw_exc => {
                    if (findHandlerForPc(handlers, u)) |hpc| {
                        edges[edge_len] = hpc;
                        edge_len += 1;
                    }
                },
                else => {
                    if (u + 1 < n) {
                        edges[edge_len] = u + 1;
                        edge_len += 1;
                    }
                    if (opCanThrow(op_e)) {
                        if (findHandlerForPc(handlers, u)) |hpc| {
                            edges[edge_len] = hpc;
                            edge_len += 1;
                        }
                    }
                },
            }

            if (top.edge_idx < edge_len) {
                const v = edges[top.edge_idx];
                top.edge_idx += 1;
                if (color[v] == 1) return error.UnmeteredLoop; // Back-edge to gray node => UNMETERED CYCLE!
                if (color[v] == 0) {
                    color[v] = 1;
                    stack.append(allocator, .{ .node = v, .edge_idx = 0 }) catch return error.OutOfMemory;
                }
            } else {
                color[u] = 2;
                _ = stack.pop();
            }
        }
    }
}

fn isVcolOp(op_e: Op) bool {
    return switch (op_e) {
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
        => true,
        else => false,
    };
}

/// Verify that every `vcol_*` instruction with `defer_fuel == true` chains straight-line within the
/// same basic block (no intervening jump/handler targets, control-flow, calls, or chunk-reg clobbers)
/// to a non-deferred `vcol_*` (`defer_fuel == false`) operating on the exact same chunk handle reg.
fn verifyVcolDeferFuelChains(unfused: []const DecodedOp, is_target: []const bool) VerifyError!void {
    for (unfused, 0..) |ins, pc| {
        const op_e: Op = @enumFromInt(ins.op);
        if (!isVcolOp(op_e) or !bc.unpackVcolDeferFuel(ins.dst)) continue;
        const chunk_reg = ins.a;
        var scan: usize = pc + 1;
        var found_terminator = false;
        while (scan < unfused.len) : (scan += 1) {
            if (is_target[scan]) return error.InvalidOpcode;
            const next_ins = unfused[scan];
            const next_op: Op = @enumFromInt(next_ins.op);
            if (isVcolOp(next_op)) {
                if (next_ins.a != chunk_reg) return error.InvalidOpcode;
                if (!bc.unpackVcolDeferFuel(next_ins.dst)) {
                    found_terminator = true;
                    break;
                }
                continue;
            }
            switch (next_op) {
                .br,
                .cond_br,
                .ret,
                .throw_exc,
                .unreachable_trap,
                .guard_fn_id,
                .guard_shape,
                .macro_branch_loop,
                .call_direct,
                .call_method,
                .call_indirect,
                .call_vtable,
                .call_hot,
                .call_host,
                .host_call,
                => return error.InvalidOpcode,
                .nop,
                .fuel,
                .gc_safepoint,
                .ecs_col_set,
                .field_set,
                .env_set,
                .global_set,
                .array_set,
                .span_set,
                .map_set,
                .set_add,
                .span_release,
                .byte_view_release,
                .mark_uninit,
                .mark_init,
                .check_init,
                .console_log,
                .scratch_rewind,
                => {},
                else => {
                    if (next_ins.dst == chunk_reg) return error.InvalidOpcode;
                },
            }
        }
        if (!found_terminator) return error.InvalidOpcode;
    }
}

/// Strictly verify `bytes`, reject ANY malformed/unverified module, then predecode
/// into 16-byte aligned compact hot `PredecodedInst` streams + cold diagnostic side tables
/// + branch-target-aware, liveness-proved fused superinstructions.
pub fn verifyAndPredecode(allocator: std.mem.Allocator, bytes: []const u8, expected_abi_hash: ?[32]u8) VerifyError!VerifiedModule {
    if (bytes.len < 48 or bytes.len > MAX_BYTES) return error.SizeLimit;
    var cur = Cursor{ .bytes = bytes };

    const magic = try cur.take(8);
    if (!std.mem.eql(u8, magic, MAGIC)) return error.BadMagic;
    const ver = try cur.readInt(u32);
    if (ver != VERSION and ver != VERSION_V2 and ver != VERSION_V3) return error.VersionMismatch;
    const total_len = try cur.readInt(u32);
    if (total_len != bytes.len) return error.SizeLimit;
    const expected_digest = try cur.readBytes32();
    var actual_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[48..], &actual_digest, .{});
    if (!std.mem.eql(u8, &expected_digest, &actual_digest)) return error.IntegrityMismatch;

    const module_id = try cur.readBytes32();
    const abi_hash = try cur.readBytes32();
    if (expected_abi_hash) |exp| {
        if (!std.mem.eql(u8, &abi_hash, &exp)) return error.AbiHashMismatch;
    }
    const static_schema_hash = try cur.readBytes32();
    const code_version = try cur.readInt(u64);
    const global_count = try cur.readInt(u16);

    const cap_count = try cur.readInt(u16);
    if (cap_count > 128) return error.SizeLimit;
    const caps = allocator.alloc(u32, cap_count) catch return error.OutOfMemory;
    errdefer allocator.free(caps);
    for (caps) |*c| c.* = try cur.readInt(u32);

    const f64_count = try cur.readInt(u16);
    if (f64_count > 4096) return error.SizeLimit;
    const f64_pool = allocator.alloc(u64, f64_count) catch return error.OutOfMemory;
    errdefer allocator.free(f64_pool);
    for (f64_pool) |*bits| bits.* = try cur.readInt(u64);

    const str_count: usize = if (ver >= VERSION_V2) try cur.readInt(u16) else 0;
    if (str_count > 4096) return error.SizeLimit;
    const str_pool = allocator.alloc([]u16, str_count) catch return error.OutOfMemory;
    var parsed_strs: usize = 0;
    errdefer {
        for (str_pool[0..parsed_strs]) |s| allocator.free(s);
        allocator.free(str_pool);
    }
    for (0..str_count) |si| {
        const slen = try cur.readInt(u32);
        if (slen > 65536) return error.SizeLimit;
        const buf = allocator.alloc(u16, slen) catch return error.OutOfMemory;
        errdefer allocator.free(buf);
        for (buf) |*cu| cu.* = try cur.readInt(u16);
        str_pool[si] = buf;
        parsed_strs += 1;
    }

    // v3 Type Table (classes, @value, @component, struct_lit, tuple + vtables)
    const type_count: usize = if (ver >= VERSION_V3) try cur.readInt(u16) else 0;
    if (type_count > MAX_TYPES) return error.InvalidTypeTable;
    const type_table: []TypeEntry = if (type_count > 0)
        allocator.alloc(TypeEntry, type_count) catch return error.OutOfMemory
    else
        &.{};
    var parsed_types: usize = 0;
    errdefer {
        for (type_table[0..parsed_types]) |t| {
            if (t.vtable_fn_indices.len > 0) allocator.free(t.vtable_fn_indices);
        }
        if (type_table.len > 0) allocator.free(type_table);
    }
    for (0..type_count) |ti| {
        const numeric_type_id = try cur.readInt(u32);
        const raw_kind = try cur.readInt(u8);
        if (raw_kind > 4) return error.InvalidTypeTable;
        const scalar_fields = try cur.readInt(u16);
        const ref_fields = try cur.readInt(u16);
        const vtable_len = try cur.readInt(u16);
        if (vtable_len > MAX_VTABLE_LEN) return error.InvalidTypeTable;
        const vtable: []u32 = if (vtable_len > 0)
            allocator.alloc(u32, vtable_len) catch return error.OutOfMemory
        else
            &.{};
        errdefer if (vtable.len > 0) allocator.free(vtable);
        for (vtable) |*vfn| vfn.* = try cur.readInt(u32);
        type_table[ti] = .{
            .numeric_type_id = numeric_type_id,
            .kind = @enumFromInt(raw_kind),
            .scalar_fields = scalar_fields,
            .ref_fields = ref_fields,
            .vtable_fn_indices = vtable,
        };
        parsed_types += 1;
    }

    const fn_count = try cur.readInt(u16);
    if (fn_count == 0 or fn_count > MAX_FUNCTIONS) return error.InvalidFunctionCount;

    // Validate all vtable function indices against `fn_count`
    for (type_table) |t| {
        for (t.vtable_fn_indices) |vfn| {
            if (vfn != 0xFFFFFFFF and vfn >= fn_count) return error.InvalidCallTarget;
        }
    }

    var functions = allocator.alloc(VerifiedFunction, fn_count) catch return error.OutOfMemory;
    var parsed_fns: usize = 0;
    errdefer {
        for (functions[0..parsed_fns]) |*f| {
            if (f.name.len > 0) allocator.free(f.name);
            f.predecoded.deinit(allocator);
            allocator.free(f.unfused_ops);
            allocator.free(f.cold_spans);
            allocator.free(f.handlers);
        }
        allocator.free(functions);
    }
    var mod_predecode_stats = predecode.PredecodeMemoryStats{
        .raw_tbc_bytes = bytes.len,
    };

    const fn_targets = allocator.alloc([]bool, fn_count) catch return error.OutOfMemory;
    var parsed_targets: usize = 0;
    defer {
        for (fn_targets[0..parsed_targets]) |t| allocator.free(t);
        allocator.free(fn_targets);
    }

    for (0..fn_count) |fi| {
        const fid = try cur.readBytes32();
        for (functions[0..fi]) |prev| {
            if (std.mem.eql(u8, &prev.function_id, &fid)) return error.DuplicateFunctionId;
        }
        const param_count = try cur.readInt(u16);
        var reg_count = try cur.readInt(u16);
        if (reg_count == 0 or reg_count > MAX_REGS or param_count > reg_count) return error.InvalidRegisterCount;
        const ref_reg_mask = try cur.readInt(u64);
        if (reg_count < 64) {
            const high_mask = (~@as(u64, 0)) << @intCast(reg_count);
            if ((ref_reg_mask & high_mask) != 0) return error.InvalidRootMask;
        }

        // Per-function v3 metadata
        var is_exported = false;
        var fn_name: []u8 = &.{};
        errdefer if (fn_name.len > 0) allocator.free(fn_name);
        var sig_hash: [32]u8 = @splat(0);
        var effect_hash: [32]u8 = @splat(0);
        var capture_layout_hash: [32]u8 = @splat(0);
        if (ver >= VERSION_V3) {
            const exp_b = try cur.readInt(u8);
            if (exp_b > 1) return error.InvalidOpcode;
            is_exported = (exp_b == 1);
            const name_len = try cur.readInt(u16);
            if (name_len > MAX_FN_NAME_LEN) return error.SizeLimit;
            if (name_len > 0) {
                const raw_name = try cur.take(name_len);
                fn_name = allocator.dupe(u8, raw_name) catch return error.OutOfMemory;
            }
            sig_hash = try cur.readBytes32();
            effect_hash = try cur.readBytes32();
            capture_layout_hash = try cur.readBytes32();
        }

        const handler_count = try cur.readInt(u16);
        if (handler_count > MAX_HANDLERS_PER_FN) return error.InvalidHandler;
        const handlers = allocator.alloc(ExceptionHandler, handler_count) catch return error.OutOfMemory;
        errdefer allocator.free(handlers);
        for (handlers) |*h| {
            h.try_start = try cur.readInt(u32);
            h.try_end = try cur.readInt(u32);
            h.handler_pc = try cur.readInt(u32);
            const fin = try cur.readInt(u8);
            if (fin > 1) return error.InvalidHandler;
            h.is_finally = fin == 1;
        }

        const op_count = try cur.readInt(u32);
        if (op_count == 0 or op_count > MAX_OPS_PER_FN) return error.InvalidOpCount;
        const unfused = allocator.alloc(DecodedOp, op_count) catch return error.OutOfMemory;
        errdefer allocator.free(unfused);
        const spans = allocator.alloc(SourceSpan, op_count) catch return error.OutOfMemory;
        errdefer allocator.free(spans);

        for (0..op_count) |pc| {
            const raw_op = try cur.readInt(u8);
            const flags = try cur.readInt(u8);
            if (flags != 0 or !isDiskOpcode(raw_op, ver)) return error.InvalidOpcode;
            const dst = try cur.readInt(u16);
            const a = try cur.readInt(u16);
            const b = try cur.readInt(u16);
            const imm32 = try cur.readInt(i32);
            const start = try cur.readInt(u32);
            const end = try cur.readInt(u32);
            if (end < start) return error.InvalidOpcode;

            unfused[pc] = .{
                .op = raw_op,
                .flags = 0,
                .dst = dst,
                .a = a,
                .b = b,
                .imm32 = imm32,
                .aux = @intCast(pc),
            };
            spans[pc] = .{ .start = start, .end = end };
        }

        // Verify exception handlers in bounds
        for (handlers) |h| {
            if (h.try_start >= h.try_end or h.try_end > op_count or h.handler_pc >= op_count) {
                return error.InvalidHandler;
            }
        }

        // Verify entry fuel & function termination
        if (unfused[0].op != @intFromEnum(Op.fuel) or unfused[0].a != 1) {
            return error.MissingEntryFuel;
        }
        const last_op: Op = @enumFromInt(unfused[op_count - 1].op);
        if (last_op != .ret and last_op != .br and last_op != .throw_exc and last_op != .unreachable_trap) {
            return error.UnterminatedFunction;
        }

        // Track jump & handler boundaries for superinstruction safety
        const is_target = allocator.alloc(bool, op_count) catch return error.OutOfMemory;
        errdefer if (parsed_targets == fi) allocator.free(is_target);
        @memset(is_target, false);
        is_target[0] = true;
        for (handlers) |h| {
            is_target[h.try_start] = true;
            if (h.try_end < op_count) is_target[h.try_end] = true;
            is_target[h.handler_pc] = true;
        }

        // Verify all instruction operands, registers, jump targets, and immediate ranges
        for (unfused) |ins| {
            const op_e: Op = @enumFromInt(ins.op);
            switch (op_e) {
                .fuel => {
                    if (ins.a != 1 and ins.a != 2) return error.InvalidOpcode;
                },
                .br => {
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= op_count) return error.InvalidJumpTarget;
                    is_target[@intCast(ins.imm32)] = true;
                },
                .cond_br => {
                    if (ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= op_count) return error.InvalidJumpTarget;
                    is_target[@intCast(ins.imm32)] = true;
                },
                .ret => {
                    if (ins.a != 0xFFFF and ins.a >= reg_count) return error.InvalidRegister;
                },
                .const_f64, .const_i64, .const_u64 => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= f64_pool.len) return error.InvalidOpcode;
                },
                .const_str => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= str_pool.len) return error.InvalidOpcode;
                },
                .str_slice, .span_new, .span_mut_new => {
                    if (ins.dst >= reg_count or ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= reg_count) return error.InvalidRegister;
                },
                .array_resize => {
                    if (ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                    if (ins.dst != 0xFFFF and ins.dst >= reg_count) return error.InvalidRegister;
                },
                .new_obj_dyn => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= reg_count) return error.InvalidRegister;
                },
                .global_get => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= global_count) return error.InvalidRegister;
                },
                .global_set => {
                    if (ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= global_count) return error.InvalidRegister;
                },
                .call_direct => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= fn_count) return error.InvalidCallTarget;
                    if (@as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .call_hot => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0) return error.InvalidCallTarget;
                    if (@as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .call_host => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(usize, @intCast(ins.imm32)) >= str_pool.len) return error.InvalidOpcode;
                    if (@as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .call_vtable => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0) return error.InvalidCallTarget;
                    if (ins.b == 0 or @as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .make_closure => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.a != 0xFFFF and ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= fn_count) return error.InvalidCallTarget;
                },
                .call_indirect => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (@as(u32, ins.a) + 1 + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .call_method => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= fn_count) return error.InvalidCallTarget;
                    if (ins.b == 0 or @as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                },
                .array_new => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (@as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or ins.imm32 > 12) return error.InvalidOpcode;
                },
                .env_new => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.a > 4096) return error.SizeLimit;
                    if (ins.b != 0xFFFF and ins.b >= reg_count) return error.InvalidRegister;
                },
                .env_get => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < -1) return error.InvalidRegister;
                },
                .env_set => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0) return error.InvalidRegister;
                },
                .math_unary => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or ins.imm32 > 14) return error.InvalidOpcode;
                },
                .math_binary => {
                    if (ins.dst >= reg_count or ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or ins.imm32 > 4) return error.InvalidOpcode;
                },
                .conv_scalar => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or ins.imm32 > 25) return error.InvalidOpcode;
                },
                .set_add => {
                    if (ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                },
                .nop, .gc_safepoint, .unreachable_trap => {},
                .const_i32, .const_u32, .const_f32, .const_bool, .const_undef, .const_null, .catch_take, .map_new, .set_new, .scratch_mark => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                },
                .scratch_alloc_span => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.b > 13 or (ins.imm32 != 0 and ins.imm32 != 1)) return error.InvalidOpcode;
                },
                .scratch_alloc_read_span => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.b > 13) return error.InvalidOpcode;
                },
                .vec_op => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.b > 8 or @as(u32, ins.a) + @as(u32, ins.b) > reg_count) return error.InvalidRegister;
                    const raw_op: u32 = @bitCast(ins.imm32);
                    const base_op = raw_op & 0xFF;
                    const vec_kind = (raw_op >> 8) & 0xFF;
                    if (base_op > 30 or vec_kind > 4) return error.InvalidOpcode;
                },
                .vec_field_get => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.b > 3 or ins.imm32 < 0 or ins.imm32 > 4) return error.InvalidOpcode;
                },
                .byte_view_new => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.b > 1) return error.InvalidOpcode;
                },
                .byte_op => {
                    if (ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.dst != 0xFFFF and ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.b != 0xFFFF and ins.b >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or ins.imm32 > 40) return error.InvalidOpcode;
                },
                .scratch_write => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                    if (ins.b != 3 or @as(u32, ins.a) + 3 > reg_count) return error.InvalidRegister;
                    if (ins.imm32 < 0 or ins.imm32 > 15) return error.InvalidOpcode;
                },
                .guard_fn_id => {
                    if (ins.dst >= op_count) return error.InvalidJumpTarget;
                    if (ins.b > 3) return error.InvalidOpcode;
                    if (ins.b == 0) {
                        if (ins.a >= reg_count) return error.InvalidRegister;
                        if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= fn_count) return error.InvalidCallTarget;
                    } else if (ins.b == 1) {
                        if (ins.a >= reg_count) return error.InvalidRegister;
                        if (ins.imm32 < 0 or ins.imm32 > 23) return error.InvalidOpcode;
                    } else if (ins.b == 2) {
                        if (ins.a >= reg_count) return error.InvalidRegister;
                    } else {
                        if (ins.a != 0xFFFF and ins.a >= reg_count) return error.InvalidRegister;
                        if (ins.imm32 < 0 or @as(u32, @intCast(ins.imm32)) >= fn_count) return error.InvalidCallTarget;
                    }
                    is_target[ins.dst] = true;
                },
                .guard_shape => {
                    if (ins.dst >= op_count) return error.InvalidJumpTarget;
                    if (ins.a >= reg_count) return error.InvalidRegister;
                    is_target[ins.dst] = true;
                },
                .macro_arith_i32 => {
                    if (ins.dst >= reg_count or ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                    const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                    switch (sub) {
                        .madd_i32, .msub_i32, .shl_add_i32, .clamp_i32 => {
                            if (bc.unpackMacroRegC(ins.imm32) >= reg_count) return error.InvalidRegister;
                        },
                        .add_mul_imm_i32, .mul_add_imm_i32, .scale_add_i32, .scale_sub_i32 => {},
                    }
                },
                .macro_arith_f32 => {
                    if (ins.dst >= reg_count or ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                    const sub: bc.MacroArithF32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                    switch (sub) {
                        .madd_f32, .msub_f32, .nmadd_f32, .lerp_f32, .clamp_f32, .clamp_lerp_f32 => {
                            if (bc.unpackMacroRegC(ins.imm32) >= reg_count) return error.InvalidRegister;
                        },
                        .step_damp_f32 => {
                            if (bc.unpackMacroRegC(ins.imm32) >= reg_count or bc.unpackMacroRegD(ins.imm32) >= reg_count) {
                                return error.InvalidRegister;
                            }
                        },
                        .square_add_f32 => {},
                    }
                },
                .macro_arith_f64 => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    const sub: bc.MacroArithF64 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                    if (sub != .add_imm_i64 and ins.b >= reg_count) return error.InvalidRegister;
                    switch (sub) {
                        .madd_f64, .msub_f64, .nmadd_f64, .lerp_f64, .clamp_f64, .madd_i64 => {
                            if (bc.unpackMacroRegC(ins.imm32) >= reg_count) return error.InvalidRegister;
                        },
                        .square_add_f64, .add_imm_i64 => {},
                    }
                },
                .macro_vec_math => {
                    const sub: bc.MacroVecMath = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                    switch (sub) {
                        .vec2_dot_regs, .vec2_dist_sq_regs => {
                            if (ins.dst >= reg_count or @as(u32, ins.a) + 2 > reg_count or @as(u32, ins.b) + 2 > reg_count) {
                                return error.InvalidRegister;
                            }
                        },
                        .vec3_dot_regs, .vec3_dist_sq_regs => {
                            if (ins.dst >= reg_count or @as(u32, ins.a) + 3 > reg_count or @as(u32, ins.b) + 3 > reg_count) {
                                return error.InvalidRegister;
                            }
                        },
                        .vec2_madd_regs => {
                            if (@as(u32, ins.dst) + 2 > reg_count or @as(u32, ins.a) + 2 > reg_count or
                                @as(u32, ins.b) + 2 > reg_count or bc.unpackMacroRegC(ins.imm32) >= reg_count)
                            {
                                return error.InvalidRegister;
                            }
                        },
                        .vec3_madd_regs => {
                            if (@as(u32, ins.dst) + 3 > reg_count or @as(u32, ins.a) + 3 > reg_count or
                                @as(u32, ins.b) + 3 > reg_count or bc.unpackMacroRegC(ins.imm32) >= reg_count)
                            {
                                return error.InvalidRegister;
                            }
                        },
                        .vec2_val_dot => {
                            if (ins.dst >= reg_count or ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                        },
                        .vec2_val_madd => {
                            if (ins.dst >= reg_count or ins.a >= reg_count or ins.b >= reg_count or
                                bc.unpackMacroRegC(ins.imm32) >= reg_count)
                            {
                                return error.InvalidRegister;
                            }
                        },
                    }
                },
                .macro_branch_loop => {
                    if (ins.dst >= op_count) return error.InvalidJumpTarget;
                    if (ins.a >= reg_count) return error.InvalidRegister;
                    const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                    if (sub != .br_if_lt_imm_i32 and ins.b >= reg_count) return error.InvalidRegister;
                    is_target[ins.dst] = true;
                },
                .macro_field_ic => {
                    if (ins.a >= reg_count) return error.InvalidRegister;
                    const sub: bc.MacroFieldIc = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                    switch (sub) {
                        .field_get_i32_add, .field_get_f32_add, .field_get_f64_add, .field_get_mul_add_i32 => {
                            if (ins.dst >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                        },
                        .field_add_i32_store, .field_add_f32_store => {
                            if ((ins.dst != 0xFFFF and ins.dst >= reg_count) or ins.b >= reg_count) return error.InvalidRegister;
                        },
                        .field_get2_add_i32 => {
                            if (ins.dst >= reg_count) return error.InvalidRegister;
                        },
                        .field_get2_madd_f32 => {
                            if (ins.dst >= reg_count or bc.unpackMacroRegD(ins.imm32) >= reg_count) return error.InvalidRegister;
                        },
                    }
                },
                .macro_array_span => {
                    if (ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                    const sub: bc.MacroArraySpan = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                    switch (sub) {
                        .arr_get_add_i32, .arr_get_add_f32, .arr_get_add_f64 => {
                            if (ins.dst >= reg_count or bc.unpackMacroRegC(ins.imm32) >= reg_count) return error.InvalidRegister;
                        },
                        .arr_get_madd_f32, .arr_get_madd_i32 => {
                            if (ins.dst >= reg_count or bc.unpackMacroRegC(ins.imm32) >= reg_count or
                                bc.unpackMacroRegD(ins.imm32) >= reg_count)
                            {
                                return error.InvalidRegister;
                            }
                        },
                        .arr_add_store_i32 => {
                            if ((ins.dst != 0xFFFF and ins.dst >= reg_count) or bc.unpackMacroRegC(ins.imm32) >= reg_count) {
                                return error.InvalidRegister;
                            }
                        },
                        .arr_get_const_add_i32, .arr_get_const_add_f32 => {
                            if (ins.dst >= reg_count) return error.InvalidRegister;
                            if (bc.unpackMacroImm29(ins.imm32) < 0) return error.InvalidOpcode;
                        },
                    }
                },
                .macro_soa_ecs => {
                    if (ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                    const sub: bc.MacroSoaEcs = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                    switch (sub) {
                        .soa_load2_add_store_f32, .soa_load2_sub_store_f32 => {
                            if (ins.dst != 0xFFFF and ins.dst >= reg_count) return error.InvalidRegister;
                        },
                        else => {
                            if (ins.dst >= reg_count) return error.InvalidRegister;
                        },
                    }
                },
                .ecs_chunk_len => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.b != 0 or ins.imm32 != 0) return error.InvalidOpcode;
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
                    if (ins.a >= reg_count) return error.InvalidRegister;
                    if ((ins.dst & bc.VCOL_DST_RESERVED_MASK) != 0) return error.InvalidOpcode;
                    const imm_u: u32 = @bitCast(ins.imm32);
                    if ((imm_u & bc.VCOL_IMM_RESERVED_MASK) != 0) return error.InvalidOpcode;
                    if (op_e == .vcol_scale_add_f32) {
                        if (ins.b >= reg_count) return error.InvalidRegister;
                    } else if (op_e == .vcol_mul_add_f32) {
                        if (ins.b != 0xFFFF) return error.InvalidOpcode;
                    } else if (ins.b != 0xFFFF) {
                        if (ins.b >= reg_count) return error.InvalidRegister;
                        if ((imm_u >> 16) != 0) return error.InvalidOpcode;
                    }
                },
                .mov,
                .neg_i32,
                .bit_not,
                .neg_f64,
                .neg_f32,
                .neg_dyn,
                .bool_not,
                .narrow_i32,
                .assert_non_null,
                .clone_obj,
                .array_len,
                .get_type_id,
                .str_len,
                .f32_round,
                .int_wrap,
                .array_pop,
                .str_view,
                .str_to_string,
                .str_to_case,
                .str_view_len,
                .collection_entries,
                .f16_round,
                .typeof_op,
                .instanceof_op,
                .scratch_span_len,
                => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                },
                .map_size,
                .set_size,
                => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                    if (ins.imm32 != 0 and ins.imm32 != 1) return error.InvalidOpcode;
                },
                .throw_exc, .span_release, .mark_uninit, .mark_init, .check_init, .console_log, .scratch_rewind, .byte_view_release => {
                    if (ins.a >= reg_count) return error.InvalidRegister;
                },
                .new_obj => {
                    if (ins.dst >= reg_count) return error.InvalidRegister;
                },
                .field_get, .field_set => {
                    if (ins.dst >= reg_count or ins.a >= reg_count) return error.InvalidRegister;
                },
                else => {
                    if (ins.dst >= reg_count or ins.a >= reg_count or ins.b >= reg_count) return error.InvalidRegister;
                },
            }
        }

        // Verify straight-line basic-block chaining for deferred-fuel vcol_* ops
        try verifyVcolDeferFuelChains(unfused, is_target);

        // Sound fuel-stripped CFG cycle check (rejects ANY cycle without loop fuel!)
        try verifyFuelStrippedCfgAcyclic(allocator, unfused, handlers);

        // Split polymorphic scalar webs before module-wide CompactObj8 inference & predecode.
        try predecode.regtypes.splitPolymorphicScalarWebs(allocator, unfused, handlers, param_count, &reg_count, ref_reg_mask);

        functions[fi] = .{
            .function_id = fid,
            .param_count = param_count,
            .reg_count = reg_count,
            .ref_reg_mask = ref_reg_mask,
            .is_exported = is_exported,
            .name = fn_name,
            .sig_hash = sig_hash,
            .effect_hash = effect_hash,
            .capture_layout_hash = capture_layout_hash,
            .unfused_ops = unfused,
            .predecoded = .{},
            .cold_spans = spans,
            .handlers = handlers,
            .fused_count = 0,
        };
        fn_targets[fi] = is_target;
        parsed_targets += 1;
        parsed_fns += 1;
    }

    var debug_files: [][]u8 = &.{};
    var parsed_dbg_files: usize = 0;
    errdefer {
        for (debug_files[0..parsed_dbg_files]) |df| {
            if (df.len > 0) allocator.free(df);
        }
        if (debug_files.len > 0) allocator.free(debug_files);
        for (functions[0..parsed_fns]) |f| {
            if (f.debug_lines.len > 0) allocator.free(f.debug_lines);
        }
    }

    if (ver >= VERSION_V3 and cur.pos < bytes.len) {
        const rem = bytes.len - cur.pos;
        if (rem < 8) return error.TrailingBytes;
        const dbg_magic = try cur.take(8);
        if (!std.mem.eql(u8, dbg_magic, bc.DEBUG_MAGIC)) return error.TrailingBytes;

        const file_count = try cur.readInt(u16);
        if (file_count > 0) {
            debug_files = allocator.alloc([]u8, file_count) catch return error.OutOfMemory;
            for (0..file_count) |fi_idx| {
                const flen = try cur.readInt(u16);
                const fbytes = try cur.take(flen);
                debug_files[fi_idx] = if (flen > 0)
                    (allocator.dupe(u8, fbytes) catch return error.OutOfMemory)
                else
                    &.{};
                parsed_dbg_files += 1;
            }
        }
        const dbg_fn_count = try cur.readInt(u16);
        if (dbg_fn_count != functions.len) return error.InvalidFunctionCount;
        for (0..dbg_fn_count) |fi_idx| {
            const entry_count = try cur.readInt(u32);
            if (entry_count > functions[fi_idx].unfused_ops.len) return error.InvalidOpCount;
            if (entry_count > 0) {
                const lines = allocator.alloc(bc.DebugLineEntry, entry_count) catch return error.OutOfMemory;
                errdefer allocator.free(lines);
                var prev_pc: u32 = 0;
                for (0..entry_count) |ei| {
                    const entry_pc = try cur.readInt(u32);
                    const file_id = try cur.readInt(u16);
                    const line = try cur.readInt(u32);
                    const column = try cur.readInt(u32);
                    if (entry_pc >= functions[fi_idx].unfused_ops.len) {
                        return error.InvalidOpCount;
                    }
                    if (ei > 0 and entry_pc <= prev_pc) {
                        return error.InvalidOpCount;
                    }
                    if ((file_count > 0 and file_id >= file_count) or (file_count == 0 and file_id != 0)) {
                        return error.InvalidOpCount;
                    }
                    prev_pc = entry_pc;
                    lines[ei] = .{
                        .pc = entry_pc,
                        .file_id = file_id,
                        .line = line,
                        .column = column,
                    };
                }
                functions[fi_idx].debug_lines = lines;
            }
        }
    }

    if (cur.pos != bytes.len) return error.TrailingBytes;

    // Cross-function call arity verification
    for (functions) |f| {
        for (f.unfused_ops) |ins| {
            if (ins.op == @intFromEnum(Op.call_direct)) {
                const callee = functions[@intCast(ins.imm32)];
                if (ins.b != callee.param_count) return error.InvalidArity;
            }
        }
    }

    // Module-wide CompactObj8 layout & field-tag inference (Pitfall D)
    var compact_tbl = try predecode.inferAndBuildCompactClasses(allocator, type_table, global_count, functions);
    errdefer compact_tbl.deinit(allocator);

    // Build post-verification predecoded hot/cold streams using inferred CompactObj8 layouts.
    for (functions, 0..) |*f, fi| {
        const site_tids: []const u16 = if (fi < compact_tbl.site_tids.len) compact_tbl.site_tids[fi] else &.{};
        var predecoded_fn = try predecode.buildPredecodedFunctionWithCompact(
            allocator,
            f.unfused_ops,
            f.cold_spans,
            f.handlers,
            fn_targets[fi],
            f.ref_reg_mask,
            f.param_count,
            type_table,
            compact_tbl.descs,
            compact_tbl.idx_by_tid,
            site_tids,
            str_pool,
        );
        errdefer predecoded_fn.deinit(allocator);
        mod_predecode_stats.addFunctionStats(predecoded_fn.stats);
        f.predecoded = predecoded_fn;
        f.fused_count = predecoded_fn.stats.superinstructions_fused;
    }
    compact_tbl.deinitSiteTids(allocator);
    predecode.tile_simd.analyzeModuleTilePrograms(allocator, functions, f64_pool);
    predecode.finalizeInst8CrossFnHints(functions);
    predecode.finalizeFastCalls(functions, str_pool);

    const raw_copy = allocator.dupe(u8, bytes) catch return error.OutOfMemory;
    return .{
        .allocator = allocator,
        .version = ver,
        .module_id = module_id,
        .abi_hash = abi_hash,
        .static_schema_hash = static_schema_hash,
        .code_version = code_version,
        .global_count = global_count,
        .required_capabilities = caps,
        .const_pool_f64 = f64_pool,
        .const_pool_str = str_pool,
        .type_table = type_table,
        .compact_descs = compact_tbl.descs,
        .compact_desc_idx_by_tid = compact_tbl.idx_by_tid,
        .debug_files = debug_files,
        .functions = functions,
        .raw_bytes = raw_copy,
        .predecode_stats = mod_predecode_stats,
    };
}

// ============================================================================
// Multi-Tenant Compartment Capability Allow-List Verification (Spec Ch.5.2)
// ============================================================================
pub const CAP_DENIED_CODE: []const u8 = "r05-verify-cap-denied";

pub const CapabilityCheckResult = struct {
    ok: bool = true,
    denied_cap_id: u32 = 0,
    code: []const u8 = "",
    message_buf: [160]u8 = @splat(0),
    message_len: usize = 0,

    pub fn message(self: *const CapabilityCheckResult) []const u8 {
        return self.message_buf[0..self.message_len];
    }
};

fn makeCapDeniedId(cap_id: u32) CapabilityCheckResult {
    var res = CapabilityCheckResult{
        .ok = false,
        .denied_cap_id = cap_id,
        .code = CAP_DENIED_CODE,
    };
    const msg = std.fmt.bufPrint(&res.message_buf, "{s}: capability id {d} is not permitted by compartment policy", .{
        CAP_DENIED_CODE,
        cap_id,
    }) catch CAP_DENIED_CODE;
    res.message_len = msg.len;
    return res;
}

fn makeCapDeniedName(name: []const u8) CapabilityCheckResult {
    var res = CapabilityCheckResult{
        .ok = false,
        .denied_cap_id = 0,
        .code = CAP_DENIED_CODE,
    };
    const msg = std.fmt.bufPrint(&res.message_buf, "{s}: host function '{s}' is not permitted by compartment policy", .{
        CAP_DENIED_CODE,
        name,
    }) catch CAP_DENIED_CODE;
    res.message_len = msg.len;
    return res;
}

fn sliceContainsU32(haystack: []const u32, needle: u32) bool {
    for (haystack) |item| {
        if (item == needle) return true;
    }
    return false;
}

fn sliceContainsStr(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Optional load-time capability ID allow-list check for `VerifiedModule.required_capabilities`
/// and every `Op.host_call` instruction. Passing `null` leaves unrestricted loads unchanged.
pub fn verifyRequiredCapabilities(
    mod: *const VerifiedModule,
    allowed_cap_ids: ?[]const u32,
) CapabilityCheckResult {
    const allow = allowed_cap_ids orelse return .{};
    for (mod.required_capabilities) |cap_id| {
        if (!sliceContainsU32(allow, cap_id)) return makeCapDeniedId(cap_id);
    }
    for (mod.functions) |f| {
        for (f.unfused_ops) |ins| {
            if (ins.op == @intFromEnum(Op.host_call)) {
                const cap_id: u32 = @bitCast(ins.imm32);
                if (!sliceContainsU32(allow, cap_id)) return makeCapDeniedId(cap_id);
            }
        }
    }
    return .{};
}

/// Optional load-time capability check mapping capability IDs to host function names via `resolve_name`.
/// Validates every `mod.required_capabilities` entry and every `Op.host_call` instruction against
/// `allowed_host_fns`, returning exact `r05-verify-cap-denied` on unknown or forbidden capabilities.
pub fn verifyRequiredCapabilityNames(
    mod: *const VerifiedModule,
    allowed_host_fns: ?[]const []const u8,
    ctx: ?*anyopaque,
    resolve_name: *const fn (ctx: ?*anyopaque, cap_id: u32) ?[]const u8,
) CapabilityCheckResult {
    const allow = allowed_host_fns orelse return .{};
    for (mod.required_capabilities) |cap_id| {
        const cap_name = resolve_name(ctx, cap_id) orelse return makeCapDeniedId(cap_id);
        if (!sliceContainsStr(allow, cap_name)) return makeCapDeniedName(cap_name);
    }
    for (mod.functions) |f| {
        for (f.unfused_ops) |ins| {
            if (ins.op == @intFromEnum(Op.host_call)) {
                const cap_id: u32 = @bitCast(ins.imm32);
                const cap_name = resolve_name(ctx, cap_id) orelse return makeCapDeniedId(cap_id);
                if (!sliceContainsStr(allow, cap_name)) return makeCapDeniedName(cap_name);
            }
        }
    }
    return .{};
}

/// Optional load-time host function name allow-list check across all `Op.call_host` instructions.
/// Passing `null` leaves unrestricted loads unchanged.
pub fn verifyHostFnAllowList(
    mod: *const VerifiedModule,
    allowed_host_fns: ?[]const []const u8,
) CapabilityCheckResult {
    const allow = allowed_host_fns orelse return .{};
    var stack_buf: [256]u8 = undefined;
    for (mod.functions) |f| {
        for (f.unfused_ops) |ins| {
            if (ins.op != @intFromEnum(Op.call_host)) continue;
            const str_idx: usize = @intCast(ins.imm32);
            if (str_idx >= mod.const_pool_str.len) return makeCapDeniedName("<invalid-str-idx>");
            const name_u16 = mod.const_pool_str[str_idx];
            var heap_buf: ?[]u8 = null;
            defer if (heap_buf) |hb| mod.allocator.free(hb);
            const name_utf8: []const u8 = blk: {
                var all_ascii = name_u16.len <= stack_buf.len;
                if (all_ascii) {
                    for (name_u16, 0..) |cu, i| {
                        if (cu >= 0x80) {
                            all_ascii = false;
                            break;
                        }
                        stack_buf[i] = @intCast(cu);
                    }
                    if (all_ascii) break :blk stack_buf[0..name_u16.len];
                }
                const owned = std.unicode.utf16LeToUtf8Alloc(mod.allocator, name_u16) catch {
                    return makeCapDeniedName("<utf8-decode-error>");
                };
                heap_buf = owned;
                break :blk owned;
            };
            if (!sliceContainsStr(allow, name_utf8)) return makeCapDeniedName(name_utf8);
        }
    }
    return .{};
}
