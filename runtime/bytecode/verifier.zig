// SPDX-License-Identifier: MIT

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");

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
            0...7, 10...171 => true,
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
        .throw_exc, .call_direct, .call_indirect, .call_method, .call_hot, .call_vtable => true,
        else => false,
    };
}

/// Sound Fuel-Stripped CFG 3-Color Iterative DFS Cycle Detection.
/// Removes ALL outgoing edges from loop-fuel instructions (`Op.fuel` with `a == 2`),
/// keeps ALL normal branch/fallthrough edges AND exception handler edges, and verifies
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
    var stack: std.ArrayListUnmanaged(Frame) = .empty;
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
            if (op_e == .fuel and ins.a == 2) {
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

/// Exact exhaustive register-read predicate over every `Op` for sound liveness analysis.
fn opReadsReg(ins: DecodedOp, reg: u16) bool {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .nop,
        .fuel,
        .br,
        .gc_safepoint,
        .unreachable_trap,
        .const_i32,
        .const_bool,
        .const_undef,
        .const_null,
        .const_f64,
        .const_str,
        .const_i64,
        .const_u32,
        .const_u64,
        .const_f32,
        .global_get,
        .new_obj,
        .catch_take,
        .map_new,
        .set_new,
        .scratch_mark,
        => false,

        .ret => ins.a != 0xFFFF and ins.a == reg,
        .make_closure => ins.a != 0xFFFF and ins.a == reg,
        .env_new => ins.b != 0xFFFF and ins.b == reg,
        .new_obj_dyn => ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) == reg,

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
        .field_get,
        .array_len,
        .get_type_id,
        .str_len,
        .f32_round,
        .int_wrap,
        .env_get,
        .map_size,
        .set_size,
        .array_pop,
        .math_unary,
        .conv_scalar,
        .str_view,
        .str_to_string,
        .str_to_case,
        .str_view_len,
        .collection_entries,
        .f16_round,
        .typeof_op,
        .instanceof_op,
        .cond_br,
        .global_set,
        .span_release,
        .throw_exc,
        .mark_uninit,
        .mark_init,
        .check_init,
        .console_log,
        .scratch_rewind,
        .scratch_alloc_span,
        .scratch_alloc_read_span,
        .scratch_span_len,
        .vec_field_get,
        .byte_view_new,
        .byte_view_release,
        => ins.a == reg,

        .byte_op => ins.a == reg or (ins.b != 0xFFFF and ins.b == reg),

        .field_set, .env_set => ins.a == reg or ins.dst == reg,

        .array_set,
        .span_set,
        .map_set,
        .ecs_col_set,
        .scratch_span_set,
        => ins.a == reg or ins.b == reg or ins.dst == reg,

        .array_resize => ins.a == reg or ins.b == reg or (ins.dst != 0xFFFF and ins.dst == reg),

        .span_new, .span_mut_new, .str_slice => ins.a == reg or ins.b == reg or (ins.imm32 >= 0 and @as(u32, @intCast(ins.imm32)) == reg),

        .array_new, .call_direct, .call_method, .call_hot, .call_vtable, .vec_op => reg >= ins.a and @as(u32, reg) < @as(u32, ins.a) + @as(u32, ins.b),

        .call_indirect => reg >= ins.a and @as(u32, reg) < @as(u32, ins.a) + 1 + @as(u32, ins.b),

        .add_i32,
        .sub_i32,
        .mul_i32,
        .div_i32,
        .rem_i32,
        .bit_and,
        .bit_or,
        .bit_xor,
        .shl_i32,
        .shr_i32,
        .ushr_i32,
        .lt_i32,
        .le_i32,
        .gt_i32,
        .ge_i32,
        .add_f64,
        .sub_f64,
        .mul_f64,
        .div_f64,
        .lt_f64,
        .le_f64,
        .gt_f64,
        .ge_f64,
        .strict_eq,
        .array_get,
        .host_call,
        .str_concat,
        .str_char_code_at,
        .str_view_byte_at,
        .add_dyn,
        .sub_dyn,
        .mul_dyn,
        .div_dyn,
        .rem_dyn,
        .lt_dyn,
        .le_dyn,
        .gt_dyn,
        .ge_dyn,
        .add_i64,
        .sub_i64,
        .mul_i64,
        .div_i64,
        .rem_i64,
        .lt_i64,
        .le_i64,
        .gt_i64,
        .ge_i64,
        .div_u32,
        .rem_u32,
        .lt_u32,
        .le_u32,
        .gt_u32,
        .ge_u32,
        .map_get,
        .map_has,
        .map_delete,
        .set_add,
        .set_has,
        .set_delete,
        .array_push,
        .shl_i64,
        .shr_i64,
        .ushr_i64,
        .div_u64,
        .rem_u64,
        .lt_u64,
        .le_u64,
        .gt_u64,
        .ge_u64,
        .add_f32,
        .sub_f32,
        .mul_f32,
        .div_f32,
        .rem_f32,
        .lt_f32,
        .le_f32,
        .gt_f32,
        .ge_f32,
        .math_binary,
        .ecs_col_get,
        .scratch_span_get,
        => ins.a == reg or ins.b == reg,

        .super_add_i32_imm, .super_inc_local_i32 => ins.a == reg,
        .super_br_if_lt_i32 => ins.a == reg or ins.b == reg,
    };
}

/// True iff `ins` unconditionally overwrites `reg` (and does NOT fail/branch away before writing).
fn opKillsRegOnNormalFlow(ins: DecodedOp, reg: u16) bool {
    const op_e: Op = @enumFromInt(ins.op);
    return switch (op_e) {
        .nop,
        .fuel,
        .br,
        .cond_br,
        .ret,
        .global_set,
        .field_set,
        .array_set,
        .span_release,
        .throw_exc,
        .gc_safepoint,
        .array_resize,
        .mark_uninit,
        .mark_init,
        .check_init,
        .unreachable_trap,
        .env_set,
        .map_set,
        .set_add,
        .span_set,
        .ecs_col_set,
        .console_log,
        .scratch_rewind,
        .scratch_span_set,
        .byte_view_release,
        => false,
        .byte_op => ins.dst != 0xFFFF and ins.dst == reg,
        else => ins.dst == reg,
    };
}

/// Sound CFG forward-reachability proof that `reg` is NEVER read along ANY reachable execution
/// path (including exception handler edges) starting at `start_pc` before being redefined.
fn isRegDeadAfter(
    allocator: std.mem.Allocator,
    ops: []const DecodedOp,
    handlers: []const ExceptionHandler,
    start_pc: usize,
    reg: u16,
) VerifyError!bool {
    if (start_pc >= ops.len) return true;
    const visited = allocator.alloc(bool, ops.len) catch return error.OutOfMemory;
    defer allocator.free(visited);
    @memset(visited, false);

    var work: std.ArrayListUnmanaged(usize) = .empty;
    defer work.deinit(allocator);
    visited[start_pc] = true;
    work.append(allocator, start_pc) catch return error.OutOfMemory;

    while (work.pop()) |u| {
        const ins = ops[u];
        const op_e: Op = @enumFromInt(ins.op);

        // If `ins` reads `reg`, `reg` is LIVE -> NOT dead!
        if (opReadsReg(ins, reg)) return false;

        // If `ins` can throw to a handler BEFORE writing `dst`, explore handler even if `ins` kills `reg` on normal path!
        if (opCanThrow(op_e)) {
            if (findHandlerForPc(handlers, u)) |hpc| {
                if (!visited[hpc]) {
                    visited[hpc] = true;
                    work.append(allocator, hpc) catch return error.OutOfMemory;
                }
            }
        }

        // If `ins` unconditionally overwrites `reg`, stop tracing normal flow past `u`!
        if (opKillsRegOnNormalFlow(ins, reg)) continue;

        switch (op_e) {
            .br => {
                const tgt: usize = @intCast(ins.imm32);
                if (!visited[tgt]) {
                    visited[tgt] = true;
                    work.append(allocator, tgt) catch return error.OutOfMemory;
                }
            },
            .cond_br => {
                const tgt: usize = @intCast(ins.imm32);
                if (!visited[tgt]) {
                    visited[tgt] = true;
                    work.append(allocator, tgt) catch return error.OutOfMemory;
                }
                if (u + 1 < ops.len and !visited[u + 1]) {
                    visited[u + 1] = true;
                    work.append(allocator, u + 1) catch return error.OutOfMemory;
                }
            },
            .ret, .throw_exc, .unreachable_trap => {},
            else => {
                if (u + 1 < ops.len and !visited[u + 1]) {
                    visited[u + 1] = true;
                    work.append(allocator, u + 1) catch return error.OutOfMemory;
                }
            },
        }
    }
    return true;
}

/// Strictly verify `bytes`, reject ANY malformed/unverified module, then predecode
/// into compact 16-byte hot instructions + cold side tables + liveness-proved fused superinstructions.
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
        for (functions[0..parsed_fns]) |f| {
            if (f.name.len > 0) allocator.free(f.name);
            allocator.free(f.unfused_ops);
            allocator.free(f.fused_ops);
            allocator.free(f.cold_spans);
            allocator.free(f.handlers);
        }
        allocator.free(functions);
    }

    for (0..fn_count) |fi| {
        const fid = try cur.readBytes32();
        for (functions[0..fi]) |prev| {
            if (std.mem.eql(u8, &prev.function_id, &fid)) return error.DuplicateFunctionId;
        }
        const param_count = try cur.readInt(u16);
        const reg_count = try cur.readInt(u16);
        if (reg_count == 0 or reg_count > MAX_REGS or param_count > reg_count) return error.InvalidRegisterCount;
        const ref_reg_mask = try cur.readInt(u64);
        if (reg_count < 64) {
            const high_mask = (~@as(u64, 0)) << @intCast(reg_count);
            if ((ref_reg_mask & high_mask) != 0) return error.InvalidRootMask;
        }

        // Per-function v3 metadata
        var is_exported = false;
        var fn_name: []u8 = &.{};
        var sig_hash: [32]u8 = [_]u8{0} ** 32;
        var effect_hash: [32]u8 = [_]u8{0} ** 32;
        var capture_layout_hash: [32]u8 = [_]u8{0} ** 32;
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
        errdefer if (fn_name.len > 0) allocator.free(fn_name);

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
        defer allocator.free(is_target);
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
                    if (base_op > 24 or vec_kind > 4) return error.InvalidOpcode;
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
                    if (ins.imm32 < 0 or ins.imm32 > 38) return error.InvalidOpcode;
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

        // Sound fuel-stripped CFG cycle check (rejects ANY cycle without loop fuel!)
        try verifyFuelStrippedCfgAcyclic(allocator, unfused, handlers);

        // Build semantics-preserving superinstruction-fused hot stream
        const fused = allocator.dupe(DecodedOp, unfused) catch return error.OutOfMemory;
        errdefer allocator.free(fused);
        var fused_count: u32 = 0;

        var pc: usize = 0;
        while (pc + 1 < fused.len) : (pc += 1) {
            if (is_target[pc + 1]) continue; // NEVER fuse into a branch or exception boundary!
            const c0 = fused[pc];
            const c1 = fused[pc + 1];

            // Pattern 1: const_i32(tmp, imm) + add_i32(dst, x, tmp) [or add_i32(dst, tmp, x)]
            // Soundness: fuse ONLY when `c0.dst` is provably dead after `pc + 1`!
            if (c0.op == @intFromEnum(Op.const_i32) and c1.op == @intFromEnum(Op.add_i32)) {
                const rhs_match = (c1.b == c0.dst and c1.a != c0.dst);
                const lhs_match = (c1.a == c0.dst and c1.b != c0.dst);
                if (rhs_match or lhs_match) {
                    const other_reg = if (rhs_match) c1.a else c1.b;
                    const dead_after = (c1.dst == c0.dst) or try isRegDeadAfter(allocator, unfused, handlers, pc + 2, c0.dst);
                    if (dead_after) {
                        fused[pc] = .{
                            .op = @intFromEnum(Op.super_add_i32_imm),
                            .flags = 1, // charge 2 physical ops
                            .dst = c1.dst,
                            .a = other_reg,
                            .b = c0.dst,
                            .imm32 = c0.imm32,
                            .aux = c1.aux,
                        };
                        fused[pc + 1] = .{ .op = @intFromEnum(Op.nop), .aux = c1.aux };
                        fused_count += 1;
                        pc += 1;
                        continue;
                    }
                }
            }

            // Pattern 2: lt_i32(cond, a, b) + cond_br(cond, tgt) -> super_br_if_lt_i32(a, b, tgt)
            // Always updates `regs[c0.dst]` with boolean result so register state is 100% identical!
            if (c0.op == @intFromEnum(Op.lt_i32) and c1.op == @intFromEnum(Op.cond_br) and c1.a == c0.dst) {
                fused[pc] = .{
                    .op = @intFromEnum(Op.super_br_if_lt_i32),
                    .flags = 1,
                    .dst = c0.dst,
                    .a = c0.a,
                    .b = c0.b,
                    .imm32 = c1.imm32,
                    .aux = c1.aux,
                };
                fused[pc + 1] = .{ .op = @intFromEnum(Op.nop), .aux = c1.aux };
                fused_count += 1;
                pc += 1;
                continue;
            }
        }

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
            .fused_ops = fused,
            .cold_spans = spans,
            .handlers = handlers,
            .fused_count = fused_count,
        };
        parsed_fns += 1;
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
        .functions = functions,
        .raw_bytes = raw_copy,
    };
}
