// SPDX-License-Identifier: MIT
//! In-Process `.tbc` Disassembler, Source Line/Offset Mapper, and Live Zig VM Debug Inspector.
//! Drives `runtime/vm` directly via `DebugHook` with automatic unfused instruction view.
const std = @import("std");
const rt = @import("tsfg_runtime");
const ju = @import("../json-util.zig");
pub const tt = @import("time-travel.zig");

pub fn opName(raw_op: u8) []const u8 {
    if (std.enums.fromInt(rt.bytecode.Op, raw_op)) |e| {
        return @tagName(e);
    }
    return "unknown_op";
}

pub fn valTagName(tag: rt.bytecode.ValTag) []const u8 {
    return @tagName(tag);
}

pub const LineCol = struct {
    line: u32,
    col: u32,
};

pub fn offsetToLineCol(source_text: []const u8, byte_offset: u32) LineCol {
    var line: u32 = 1;
    var col: u32 = 1;
    const lim = @min(@as(usize, byte_offset), source_text.len);
    for (source_text[0..lim]) |ch| {
        if (ch == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .col = col };
}

pub fn lineToOffset(source_text: []const u8, target_line: u32) u32 {
    if (target_line <= 1) return 0;
    var cur_line: u32 = 1;
    var i: usize = 0;
    while (i < source_text.len and cur_line < target_line) : (i += 1) {
        if (source_text[i] == '\n') cur_line += 1;
    }
    while (i < source_text.len and (source_text[i] == ' ' or source_text[i] == '\t')) : (i += 1) {}
    return @intCast(i);
}

/// Disassemble verified `TSFGR05B` v1/v2/v3 bytecode into JSON matching `tbc-disasm.mjs`.
pub fn inspectTbcToJsonAlloc(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var mod = try rt.bytecode.verifyAndPredecode(allocator, bytes, null);
    defer mod.deinit();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const mod_hex = std.fmt.bytesToHex(mod.module_id, .lower);
    const abi_hex = std.fmt.bytesToHex(mod.abi_hash, .lower);
    const sch_hex = std.fmt.bytesToHex(mod.static_schema_hash, .lower);

    try out.print(
        allocator,
        "{{\"formatVersion\":{d},\"magic\":\"TSFGR05B\",\"totalBytes\":{d},\"moduleIdHex\":\"{s}\",\"abiHashHex\":\"{s}\",\"staticSchemaHashHex\":\"{s}\",\"codeVersion\":{d},\"globalCount\":{d},\"capCount\":{d},\"requiredCapabilities\":[",
        .{
            mod.version,
            bytes.len,
            mod_hex,
            abi_hex,
            sch_hex,
            mod.code_version,
            mod.global_count,
            mod.required_capabilities.len,
        },
    );
    for (mod.required_capabilities, 0..) |cap, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.print(allocator, "{d}", .{cap});
    }
    try out.appendSlice(allocator, "],\"f64PoolBits\":[");
    for (mod.const_pool_f64, 0..) |bits, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.print(allocator, "\"{x:0>16}\"", .{bits});
    }
    try out.print(allocator, "],\"strCount\":{d},\"strPool\":[", .{mod.const_pool_str.len});
    for (mod.const_pool_str, 0..) |u16s, i| {
        if (i > 0) try out.append(allocator, ',');
        const utf8 = std.unicode.utf16LeToUtf8Alloc(allocator, u16s) catch try allocator.dupe(u8, "");
        defer allocator.free(utf8);
        try ju.appendJsonString(&out, allocator, utf8);
    }
    try out.appendSlice(allocator, "],\"typeTable\":[");
    for (mod.type_table, 0..) |t, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.print(
            allocator,
            "{{\"numericTypeId\":{d},\"kind\":{d},\"scalarFields\":{d},\"refFields\":{d},\"vtableFnIndices\":[",
            .{ t.numeric_type_id, @intFromEnum(t.kind), t.scalar_fields, t.ref_fields },
        );
        for (t.vtable_fn_indices, 0..) |vfn, vi| {
            if (vi > 0) try out.append(allocator, ',');
            try out.print(allocator, "{d}", .{vfn});
        }
        try out.appendSlice(allocator, "]}");
    }
    try out.appendSlice(allocator, "],\"functions\":[");
    for (mod.functions, 0..) |f, fi| {
        if (fi > 0) try out.append(allocator, ',');
        const fn_hex = std.fmt.bytesToHex(f.function_id, .lower);
        try out.print(allocator, "{{\"index\":{d},\"fnIdHex\":\"{s}\"", .{ fi, fn_hex });
        if (f.name.len > 0) {
            try out.appendSlice(allocator, ",\"name\":");
            try ju.appendJsonString(&out, allocator, f.name);
            const sig_hex = std.fmt.bytesToHex(f.sig_hash, .lower);
            const eff_hex = std.fmt.bytesToHex(f.effect_hash, .lower);
            const cap_hex = std.fmt.bytesToHex(f.capture_layout_hash, .lower);
            try out.print(
                allocator,
                ",\"isExported\":{s},\"sigHashHex\":\"{s}\",\"effectHashHex\":\"{s}\",\"captureLayoutHashHex\":\"{s}\"",
                .{ if (f.is_exported) "true" else "false", sig_hex, eff_hex, cap_hex },
            );
        }
        try out.print(
            allocator,
            ",\"paramCount\":{d},\"regCount\":{d},\"refRegMask\":\"0x{x}\",\"handlers\":[",
            .{ f.param_count, f.reg_count, f.ref_reg_mask },
        );
        for (f.handlers, 0..) |h, hi| {
            if (hi > 0) try out.append(allocator, ',');
            try out.print(
                allocator,
                "{{\"tryStart\":{d},\"tryEnd\":{d},\"handlerPc\":{d},\"isFinally\":{s}}}",
                .{ h.try_start, h.try_end, h.handler_pc, if (h.is_finally) "true" else "false" },
            );
        }
        try out.appendSlice(allocator, "],\"instructions\":[");
        for (f.unfused_ops, 0..) |ins, pc| {
            if (pc > 0) try out.append(allocator, ',');
            const span = if (pc < f.cold_spans.len) f.cold_spans[pc] else rt.bytecode.SourceSpan{ .start = 0, .end = 0 };
            try out.print(
                allocator,
                "{{\"pc\":{d},\"opcode\":{d},\"op\":\"{s}\",\"dst\":{d},\"a\":{d},\"b\":{d},\"imm32\":{d},\"span\":{{\"start\":{d},\"end\":{d}}}}}",
                .{ pc, ins.op, opName(ins.op), ins.dst, ins.a, ins.b, ins.imm32, span.start, span.end },
            );
        }
        try out.appendSlice(allocator, "]}");
    }
    try out.appendSlice(allocator, "]}");
    return out.toOwnedSlice(allocator);
}

pub const StepOutcome = struct {
    stopped: bool = false,
    reason: []const u8 = "exited",
    trap_code: []const u8 = "",
    return_i32: i32 = 0,
    has_return: bool = false,
};

pub const DapStackFrame = struct {
    id: u32,
    name: []const u8,
    source_path: []const u8,
    line: u32,
    column: u32,
    fn_idx: u32,
    pc: u32,
};

pub const DapVariable = struct {
    name: []u8,
    value: []u8,
    type_name: []const u8,
    variables_reference: u32 = 0,

    pub fn deinit(self: *DapVariable, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }
};

pub const SessionOptions = struct {
    world_seed: u64 = 0,
    ring_capacity: usize = tt.DEFAULT_RING_CAPACITY,
    max_events: usize = 4096,
    ecs_hook: ?tt.EcsSnapshotHook = null,
    replay_inputs: []const tt.InputEvent = &.{},
    ecs_base_snapshot: ?[]const u8 = null,
};

/// Live In-Process Zig VM Debugging Session backed by `runtime/vm` `DebugHook` and a
/// time-travel snapshot ring (`TimeTravelRecorder`) supporting `stepBack`, `reverseContinue`,
/// `scrubFrame`, Edit-and-Replay, and `"TSFGREP1"` `.treplay` Flight Recorder export/load.
pub const VmDebugSession = struct {
    allocator: std.mem.Allocator,
    source_path: []u8,
    source_text: []u8,
    entry_name: []u8,
    tbc_bytes: []u8,
    init_fn_indices: []usize,
    raw_args: [][]u8,
    fuel_limit: u64,
    world_seed: u64,
    mod: rt.bytecode.VerifiedModule,
    runtime: *rt.core_rt.R06Runtime,
    events: std.ArrayList(rt.vm.DebugPauseEvent) = .empty,
    outcome: rt.vm.ExecutionOutcome = .{ .status = .ok },
    recorder: tt.TimeTravelRecorder,
    shadow_globals: []tt.GlobalSnapshot,
    shadow_fuel_consumed: u64 = 0,
    next_record_cursor: usize = 0,
    ecs_base_snapshot: ?[]u8 = null,
    cursor: usize = 0,
    current_frame: u32 = 0,
    paused: bool = false,
    terminated: bool = false,
    breakpoint_lines: std.ArrayList(u32) = .empty,

    pub fn initFromBytecode(
        allocator: std.mem.Allocator,
        source_path: []const u8,
        source_text: []const u8,
        entry_name: []const u8,
        tbc_bytes: []const u8,
        init_fn_indices: []const usize,
        entry_fn_idx: usize,
        raw_args: []const []const u8,
        fuel: u64,
    ) !VmDebugSession {
        return initFromBytecodeEx(
            allocator,
            source_path,
            source_text,
            entry_name,
            tbc_bytes,
            init_fn_indices,
            entry_fn_idx,
            raw_args,
            fuel,
            .{},
        );
    }

    pub fn initFromBytecodeEx(
        allocator: std.mem.Allocator,
        source_path: []const u8,
        source_text: []const u8,
        entry_name: []const u8,
        tbc_bytes: []const u8,
        init_fn_indices: []const usize,
        entry_fn_idx: usize,
        raw_args: []const []const u8,
        fuel: u64,
        opts: SessionOptions,
    ) !VmDebugSession {
        var mod = try rt.bytecode.verifyAndPredecode(allocator, tbc_bytes, null);
        errdefer mod.deinit();

        const runtime = try rt.core_rt.R06Runtime.create(allocator, 32 * 1024 * 1024, 65536);
        errdefer runtime.destroy();

        var init_fids: std.ArrayList([32]u8) = .empty;
        defer init_fids.deinit(allocator);
        for (init_fn_indices) |ii| {
            if (ii < mod.functions.len and ii != entry_fn_idx) {
                try init_fids.append(allocator, mod.functions[ii].function_id);
            }
        }

        var call_args: std.ArrayList(rt.vm.TypedVal) = .empty;
        defer call_args.deinit(allocator);
        for (raw_args) |tok| {
            try call_args.append(allocator, parseVmArgToken(runtime, tok) catch rt.vm.TypedVal.fromI32(0));
        }

        var dbg_hook = rt.vm.DebugHook{
            .step_all = true,
            .max_events = std.math.clamp(opts.max_events, 1, 65536),
        };
        errdefer dbg_hook.deinit(allocator);

        var str_buf: std.ArrayList(u8) = .empty;
        defer str_buf.deinit(allocator);

        const target_fid = mod.functions[entry_fn_idx].function_id;
        const exec_out = rt.vm.eval_bytecode_with_inits(
            runtime,
            &mod,
            init_fids.items,
            target_fid,
            call_args.items,
            &runtime.capabilities,
            .{
                .semantic_fuel = fuel,
                .physical_instructions = @max(@as(u64, 10_000_000), fuel *| 64),
                .use_superinstructions = false, // Always unfused view for exact PC/line debugging
                .debug_hook = &dbg_hook,
            },
            &str_buf,
        );

        const sp_copy = try allocator.dupe(u8, source_path);
        errdefer allocator.free(sp_copy);
        const st_copy = try allocator.dupe(u8, source_text);
        errdefer allocator.free(st_copy);
        const en_copy = try allocator.dupe(u8, entry_name);
        errdefer allocator.free(en_copy);
        const tbc_copy = try allocator.dupe(u8, tbc_bytes);
        errdefer allocator.free(tbc_copy);
        const inits_copy: []usize = if (init_fn_indices.len > 0) try allocator.dupe(usize, init_fn_indices) else @constCast(&[_]usize{});
        errdefer if (inits_copy.len > 0) allocator.free(inits_copy);
        const args_copy = try cloneStringSliceAlloc(allocator, raw_args);
        errdefer freeStringSlice(allocator, args_copy);
        const ecs_copy: ?[]u8 = if (opts.ecs_base_snapshot) |eb|
            (if (eb.len > 0) try allocator.dupe(u8, eb) else null)
        else
            null;
        errdefer if (ecs_copy) |ec| allocator.free(ec);

        const shadow_globals: []tt.GlobalSnapshot = if (mod.global_count > 0) blk: {
            const gs = try allocator.alloc(tt.GlobalSnapshot, mod.global_count);
            @memset(gs, .{});
            break :blk gs;
        } else @constCast(&[_]tt.GlobalSnapshot{});
        errdefer if (shadow_globals.len > 0) allocator.free(shadow_globals);

        var recorder = try tt.TimeTravelRecorder.init(allocator, opts.ring_capacity, opts.world_seed);
        errdefer recorder.deinit();
        recorder.setEcsHook(opts.ecs_hook);
        for (opts.replay_inputs) |ev| {
            try recorder.recordInputEvent(ev.frame, ev.kind, ev.key_or_id, ev.data);
        }

        var sess = VmDebugSession{
            .allocator = allocator,
            .source_path = sp_copy,
            .source_text = st_copy,
            .entry_name = en_copy,
            .tbc_bytes = tbc_copy,
            .init_fn_indices = inits_copy,
            .raw_args = args_copy,
            .fuel_limit = fuel,
            .world_seed = opts.world_seed,
            .mod = mod,
            .runtime = runtime,
            .events = dbg_hook.events,
            .outcome = exec_out,
            .recorder = recorder,
            .shadow_globals = shadow_globals,
            .ecs_base_snapshot = ecs_copy,
        };
        if (sess.events.items.len > 0) {
            try sess.advanceRecorderTo(0);
        }
        return sess;
    }

    pub fn initFromDecodedTReplay(
        allocator: std.mem.Allocator,
        decoded: *const tt.DecodedTReplay,
        entry_fn_idx: usize,
        ring_capacity_override: ?usize,
    ) !VmDebugSession {
        if (!decoded.base.is_dap_vm or decoded.base.tbc_bytes.len == 0) {
            return error.ReplayMissingBytecode;
        }
        var init_indices: std.ArrayList(usize) = .empty;
        defer init_indices.deinit(allocator);
        for (decoded.base.init_fn_indices) |ii| try init_indices.append(allocator, ii);

        const raw_args = try allocator.alloc([]const u8, decoded.base.raw_args.len);
        defer allocator.free(raw_args);
        for (decoded.base.raw_args, 0..) |a, i| raw_args[i] = a;

        const target_ring = ring_capacity_override orelse std.math.clamp(
            @max(@as(usize, decoded.header.frame_count), tt.MIN_DEFAULT_RING_CAPACITY),
            1,
            tt.MAX_RING_CAPACITY,
        );
        const max_ev = @max(@as(usize, 4096), @as(usize, decoded.header.start_frame) + @as(usize, decoded.header.frame_count) + 1);
        var sess = try initFromBytecodeEx(
            allocator,
            decoded.base.source_path,
            decoded.base.source_text,
            decoded.base.entry_name,
            decoded.base.tbc_bytes,
            init_indices.items,
            entry_fn_idx,
            raw_args,
            decoded.base.fuel_limit,
            .{
                .world_seed = decoded.header.world_seed,
                .ring_capacity = target_ring,
                .max_events = max_ev,
                .replay_inputs = decoded.events,
                .ecs_base_snapshot = if (decoded.base.ecs_snapshot_bytes.len > 0) decoded.base.ecs_snapshot_bytes else null,
            },
        );
        errdefer sess.deinit();

        if (decoded.header.frame_count > 0 and sess.events.items.len > 0) {
            const target_end_excl = @min(
                @as(usize, decoded.header.start_frame) + @as(usize, decoded.header.frame_count),
                sess.events.items.len,
            );
            if (target_end_excl > 0) {
                try sess.advanceRecorderTo(target_end_excl - 1);
            }
            for (decoded.digests) |dig| {
                if (sess.recorder.frameHash(dig.frame)) |actual_hash| {
                    if (actual_hash != dig.hash) return error.ReplayHashMismatch;
                }
            }
            const restore_target = std.math.clamp(
                decoded.header.start_frame,
                sess.recorder.startFrame(),
                sess.recorder.endFrame(),
            );
            _ = try sess.scrubFrame(restore_target);
        }
        return sess;
    }

    pub fn deinit(self: *VmDebugSession) void {
        self.events.deinit(self.allocator);
        self.breakpoint_lines.deinit(self.allocator);
        self.recorder.deinit();
        if (self.shadow_globals.len > 0) self.allocator.free(self.shadow_globals);
        if (self.ecs_base_snapshot) |ec| self.allocator.free(ec);
        self.runtime.destroy();
        self.mod.deinit();
        self.allocator.free(self.source_path);
        self.allocator.free(self.source_text);
        self.allocator.free(self.entry_name);
        self.allocator.free(self.tbc_bytes);
        if (self.init_fn_indices.len > 0) self.allocator.free(self.init_fn_indices);
        freeStringSlice(self.allocator, self.raw_args);
        self.* = undefined;
    }

    pub fn advanceRecorderTo(self: *VmDebugSession, target_cursor: usize) !void {
        if (self.events.items.len == 0) return;
        const clamped = @min(target_cursor, self.events.items.len - 1);
        while (self.next_record_cursor <= clamped) {
            const idx = self.next_record_cursor;
            const ev = self.events.items[idx];
            const lc = offsetToLineCol(self.source_text, ev.source_start);
            const ecs_bytes: ?[]const u8 = if (self.recorder.ecs_hook == null) self.ecs_base_snapshot else null;
            _ = try self.recorder.recordFrame(.{
                .event_cursor = @intCast(idx),
                .fn_idx = ev.fn_idx,
                .pc = ev.pc,
                .source_start = ev.source_start,
                .source_end = ev.source_end,
                .line = lc.line,
                .col = lc.col,
                .call_depth = ev.call_depth,
                .call_stack_len = ev.call_stack_len,
                .call_stack = ev.call_stack,
                .local_count = ev.local_count,
                .locals = ev.locals,
                .fuel_consumed = self.shadow_fuel_consumed,
                .world_seed = self.world_seed,
                .globals = self.shadow_globals,
                .ecs_bytes = ecs_bytes,
            });
            // Advance deterministic shadow fuel and global state for the next step.
            if (ev.fn_idx < self.mod.functions.len) {
                const f = self.mod.functions[ev.fn_idx];
                if (ev.pc < f.unfused_ops.len) {
                    const ins = f.unfused_ops[ev.pc];
                    if (ins.op == @intFromEnum(rt.bytecode.Op.fuel)) {
                        self.shadow_fuel_consumed += 1;
                    } else if (ins.op == @intFromEnum(rt.bytecode.Op.global_set)) {
                        if (ins.imm32 >= 0) {
                            const slot: usize = @intCast(ins.imm32);
                            if (slot < self.shadow_globals.len) {
                                for (0..ev.local_count) |li| {
                                    if (ev.locals[li].reg == ins.a) {
                                        self.shadow_globals[slot] = .{
                                            .tag = ev.locals[li].tag,
                                            .payload = ev.locals[li].payload,
                                        };
                                        break;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            self.next_record_cursor += 1;
        }
    }

    pub fn setBreakpoints(self: *VmDebugSession, lines: []const u32) !void {
        self.breakpoint_lines.clearRetainingCapacity();
        for (lines) |l| try self.breakpoint_lines.append(self.allocator, l);
    }

    pub fn start(self: *VmDebugSession, stop_on_entry: bool) StepOutcome {
        self.cursor = 0;
        self.current_frame = 0;
        if (self.events.items.len == 0) {
            self.paused = false;
            self.terminated = true;
            return self.terminatedOutcome();
        }
        self.advanceRecorderTo(0) catch {};
        if (stop_on_entry) {
            self.paused = true;
            self.terminated = false;
            _ = self.recorder.restoreFrame(0) catch {};
            return .{ .stopped = true, .reason = "entry" };
        }
        return self.continueFrom(0);
    }

    pub fn continueRun(self: *VmDebugSession) StepOutcome {
        if (self.terminated) return self.terminatedOutcome();
        var next_idx = self.cursor + 1;
        if (self.paused and self.cursor < self.events.items.len) {
            const cur = self.events.items[self.cursor];
            const cur_line = offsetToLineCol(self.source_text, cur.source_start).line;
            while (next_idx < self.events.items.len) : (next_idx += 1) {
                const ev = self.events.items[next_idx];
                if (ev.fn_idx != cur.fn_idx or ev.call_depth != cur.call_depth) break;
                if (offsetToLineCol(self.source_text, ev.source_start).line != cur_line) break;
            }
        }
        return self.continueFrom(next_idx);
    }

    fn continueFrom(self: *VmDebugSession, start_idx: usize) StepOutcome {
        var i = start_idx;
        while (i < self.events.items.len) : (i += 1) {
            if (self.matchesBreakpoint(self.events.items[i])) {
                self.cursor = i;
                self.current_frame = @intCast(i);
                self.advanceRecorderTo(i) catch {};
                _ = self.recorder.restoreFrame(@intCast(i)) catch {};
                self.paused = true;
                return .{ .stopped = true, .reason = "breakpoint" };
            }
        }
        if (self.events.items.len > 0) {
            self.advanceRecorderTo(self.events.items.len - 1) catch {};
            self.cursor = self.events.items.len - 1;
            self.current_frame = @intCast(self.cursor);
        }
        self.paused = false;
        self.terminated = true;
        return self.terminatedOutcome();
    }

    pub fn stepIn(self: *VmDebugSession) StepOutcome {
        if (self.terminated or self.cursor + 1 >= self.events.items.len) {
            if (self.events.items.len > 0) {
                self.advanceRecorderTo(self.events.items.len - 1) catch {};
                self.cursor = self.events.items.len - 1;
                self.current_frame = @intCast(self.cursor);
            }
            self.paused = false;
            self.terminated = true;
            return self.terminatedOutcome();
        }
        self.cursor += 1;
        self.current_frame = @intCast(self.cursor);
        self.advanceRecorderTo(self.cursor) catch {};
        _ = self.recorder.restoreFrame(self.current_frame) catch {};
        self.paused = true;
        return .{ .stopped = true, .reason = "step" };
    }

    pub fn stepOver(self: *VmDebugSession) StepOutcome {
        if (self.terminated or self.cursor >= self.events.items.len) {
            self.paused = false;
            self.terminated = true;
            return self.terminatedOutcome();
        }
        const cur = self.events.items[self.cursor];
        const cur_line = offsetToLineCol(self.source_text, cur.source_start).line;
        var i = self.cursor + 1;
        while (i < self.events.items.len) : (i += 1) {
            const ev = self.events.items[i];
            const ev_line = offsetToLineCol(self.source_text, ev.source_start).line;
            const same_line_visit = (ev.fn_idx == cur.fn_idx and ev.call_depth == cur.call_depth and ev_line == cur_line);
            if (!same_line_visit and self.matchesBreakpoint(ev)) {
                self.cursor = i;
                self.current_frame = @intCast(i);
                self.advanceRecorderTo(i) catch {};
                _ = self.recorder.restoreFrame(self.current_frame) catch {};
                self.paused = true;
                return .{ .stopped = true, .reason = "breakpoint" };
            }
            if (ev.call_depth <= cur.call_depth) {
                if (ev.call_depth < cur.call_depth or ev_line != cur_line or ev.fn_idx != cur.fn_idx) {
                    self.cursor = i;
                    self.current_frame = @intCast(i);
                    self.advanceRecorderTo(i) catch {};
                    _ = self.recorder.restoreFrame(self.current_frame) catch {};
                    self.paused = true;
                    return .{ .stopped = true, .reason = "step" };
                }
            }
        }
        if (self.events.items.len > 0) {
            self.advanceRecorderTo(self.events.items.len - 1) catch {};
            self.cursor = self.events.items.len - 1;
            self.current_frame = @intCast(self.cursor);
        }
        self.paused = false;
        self.terminated = true;
        return self.terminatedOutcome();
    }

    pub fn stepOut(self: *VmDebugSession) StepOutcome {
        if (self.terminated or self.cursor >= self.events.items.len) {
            self.paused = false;
            self.terminated = true;
            return self.terminatedOutcome();
        }
        const cur_depth = self.events.items[self.cursor].call_depth;
        var i = self.cursor + 1;
        while (i < self.events.items.len) : (i += 1) {
            const ev = self.events.items[i];
            if (self.matchesBreakpoint(ev)) {
                self.cursor = i;
                self.current_frame = @intCast(i);
                self.advanceRecorderTo(i) catch {};
                _ = self.recorder.restoreFrame(self.current_frame) catch {};
                self.paused = true;
                return .{ .stopped = true, .reason = "breakpoint" };
            }
            if (ev.call_depth < cur_depth) {
                self.cursor = i;
                self.current_frame = @intCast(i);
                self.advanceRecorderTo(i) catch {};
                _ = self.recorder.restoreFrame(self.current_frame) catch {};
                self.paused = true;
                return .{ .stopped = true, .reason = "step" };
            }
        }
        if (self.events.items.len > 0) {
            self.advanceRecorderTo(self.events.items.len - 1) catch {};
            self.cursor = self.events.items.len - 1;
            self.current_frame = @intCast(self.cursor);
        }
        self.paused = false;
        self.terminated = true;
        return self.terminatedOutcome();
    }

    pub fn stepBack(self: *VmDebugSession) StepOutcome {
        if (self.recorder.isEmpty()) return self.terminatedOutcome();
        if (self.terminated) {
            const last = self.recorder.endFrame();
            if (self.recorder.restoreFrame(last)) |rf| {
                self.cursor = rf.event_cursor;
                self.current_frame = rf.frame;
                self.paused = true;
                self.terminated = false;
                return .{ .stopped = true, .reason = "step" };
            } else |_| return self.terminatedOutcome();
        }
        if (self.recorder.stepBack() catch null) |rf| {
            self.cursor = rf.event_cursor;
            self.current_frame = rf.frame;
            self.paused = true;
            self.terminated = false;
            return .{ .stopped = true, .reason = "step" };
        }
        const ring_start = self.recorder.startFrame();
        if (self.recorder.restoreFrame(ring_start)) |rf| {
            self.cursor = rf.event_cursor;
            self.current_frame = rf.frame;
            self.paused = true;
            self.terminated = false;
            return .{ .stopped = true, .reason = "entry" };
        } else |_| return self.terminatedOutcome();
    }

    pub fn reverseContinue(self: *VmDebugSession) StepOutcome {
        if (self.recorder.isEmpty()) return self.terminatedOutcome();
        if (self.terminated) {
            const last = self.recorder.endFrame();
            if (self.recorder.restoreFrame(last)) |rf| {
                self.cursor = rf.event_cursor;
                self.current_frame = rf.frame;
                self.paused = true;
                self.terminated = false;
                const lc = rf.line;
                for (self.breakpoint_lines.items) |bp| {
                    if (lc == bp) return .{ .stopped = true, .reason = "breakpoint" };
                }
            } else |_| return self.terminatedOutcome();
        }
        if (self.recorder.reverseContinue(self.breakpoint_lines.items) catch null) |rf| {
            self.cursor = rf.event_cursor;
            self.current_frame = rf.frame;
            self.paused = true;
            self.terminated = false;
            return .{ .stopped = true, .reason = "breakpoint" };
        }
        const ring_start = self.recorder.startFrame();
        if (self.recorder.restoreFrame(ring_start)) |rf| {
            self.cursor = rf.event_cursor;
            self.current_frame = rf.frame;
            self.paused = true;
            self.terminated = false;
            return .{ .stopped = true, .reason = "entry" };
        } else |_| return self.terminatedOutcome();
    }

    pub fn scrubFrame(self: *VmDebugSession, target_frame: u32) !tt.RestoredFrame {
        const rf = try self.recorder.restoreFrame(target_frame);
        self.cursor = rf.event_cursor;
        self.current_frame = rf.frame;
        self.paused = true;
        self.terminated = false;
        return rf;
    }

    pub fn exportTReplay(self: *const VmDebugSession, io: std.Io, path: []const u8) !usize {
        const raw_args = try self.allocator.alloc([]const u8, self.raw_args.len);
        defer self.allocator.free(raw_args);
        for (self.raw_args, 0..) |a, i| raw_args[i] = a;
        return self.recorder.exportTReplay(io, path, .{
            .source_path = self.source_path,
            .source_text = self.source_text,
            .entry_name = self.entry_name,
            .tbc_bytes = self.tbc_bytes,
            .init_fn_indices = self.init_fn_indices,
            .raw_args = raw_args,
            .fuel_limit = self.fuel_limit,
        });
    }

    pub fn currentSnapshot(self: *const VmDebugSession) ?tt.RestoredFrame {
        if (!self.paused) return null;
        return self.recorder.peekFrame(self.current_frame);
    }

    fn matchesBreakpoint(self: *const VmDebugSession, ev: rt.vm.DebugPauseEvent) bool {
        if (self.breakpoint_lines.items.len == 0) return false;
        const lc = offsetToLineCol(self.source_text, ev.source_start);
        for (self.breakpoint_lines.items) |bp_line| {
            if (lc.line == bp_line) return true;
        }
        return false;
    }

    fn terminatedOutcome(self: *const VmDebugSession) StepOutcome {
        return switch (self.outcome.status) {
            .ok => .{
                .stopped = false,
                .reason = "exited",
                .return_i32 = self.outcome.value.asI32(),
                .has_return = true,
            },
            .trap => .{
                .stopped = false,
                .reason = "trapped",
                .trap_code = self.outcome.code,
            },
            .managed_exception => .{
                .stopped = false,
                .reason = "exception",
                .trap_code = self.outcome.code,
            },
            else => .{
                .stopped = false,
                .reason = "aborted",
                .trap_code = self.outcome.code,
            },
        };
    }

    pub fn currentEvent(self: *const VmDebugSession) ?rt.vm.DebugPauseEvent {
        if (!self.paused or self.cursor >= self.events.items.len) return null;
        return self.events.items[self.cursor];
    }

    pub fn getStackTraceAlloc(self: *const VmDebugSession, allocator: std.mem.Allocator) ![]DapStackFrame {
        const ev = self.currentEvent() orelse return allocator.alloc(DapStackFrame, 0);
        const lc = offsetToLineCol(self.source_text, ev.source_start);
        const count = @max(@as(usize, 1), @as(usize, ev.call_stack_len));
        var frames = try allocator.alloc(DapStackFrame, count);
        for (0..count) |i| {
            const rev_idx = count - 1 - i;
            const fidx = if (ev.call_stack_len > 0) ev.call_stack[rev_idx] else ev.fn_idx;
            const fname: []const u8 = if (fidx < self.mod.functions.len and self.mod.functions[fidx].name.len > 0)
                self.mod.functions[fidx].name
            else
                self.entry_name;
            const caller_lc: LineCol = if (i == 0)
                lc
            else if (fidx < self.mod.functions.len and self.mod.functions[fidx].cold_spans.len > 0)
                offsetToLineCol(self.source_text, self.mod.functions[fidx].cold_spans[0].start)
            else
                .{ .line = 1, .col = 1 };
            frames[i] = .{
                .id = @intCast(i + 1),
                .name = fname,
                .source_path = self.source_path,
                .line = caller_lc.line,
                .column = caller_lc.col,
                .fn_idx = fidx,
                .pc = if (i == 0) ev.pc else 0,
            };
        }
        return frames;
    }

    pub fn getVariablesAlloc(self: *const VmDebugSession, allocator: std.mem.Allocator, var_ref: u32) ![]DapVariable {
        const ev = self.currentEvent() orelse return allocator.alloc(DapVariable, 0);
        var list: std.ArrayList(DapVariable) = .empty;
        errdefer {
            for (list.items) |*v| v.deinit(allocator);
            list.deinit(allocator);
        }
        if (var_ref == 11 or var_ref == 1) {
            for (0..ev.local_count) |i| {
                const loc = ev.locals[i];
                const name = try allocator.print("r{d}", .{loc.reg});
                errdefer allocator.free(name);
                const val_str = try formatLocalSnapshotAlloc(allocator, loc);
                try list.append(allocator, .{
                    .name = name,
                    .value = val_str,
                    .type_name = valTagName(loc.tag),
                    .variables_reference = 0,
                });
            }
        } else if (var_ref == 12) {
            const stats = self.runtime.gc.stats;
            try list.append(allocator, .{
                .name = try allocator.dupe(u8, "gc.liveBytes"),
                .value = try allocator.print("{d}", .{stats.live_bytes}),
                .type_name = "u64",
            });
            try list.append(allocator, .{
                .name = try allocator.dupe(u8, "gc.minorCollections"),
                .value = try allocator.print("{d}", .{stats.minor_collections}),
                .type_name = "u64",
            });
            try list.append(allocator, .{
                .name = try allocator.dupe(u8, "pc"),
                .value = try allocator.print("{d}", .{ev.pc}),
                .type_name = "u32",
            });
            try list.append(allocator, .{
                .name = try allocator.dupe(u8, "timeTravel.frame"),
                .value = try allocator.print("{d}", .{self.current_frame}),
                .type_name = "u32",
            });
            try list.append(allocator, .{
                .name = try allocator.dupe(u8, "timeTravel.startFrame"),
                .value = try allocator.print("{d}", .{self.recorder.startFrame()}),
                .type_name = "u32",
            });
            try list.append(allocator, .{
                .name = try allocator.dupe(u8, "timeTravel.endFrame"),
                .value = try allocator.print("{d}", .{self.recorder.endFrame()}),
                .type_name = "u32",
            });
            if (self.currentSnapshot()) |snap| {
                try list.append(allocator, .{
                    .name = try allocator.dupe(u8, "timeTravel.fuelConsumed"),
                    .value = try allocator.print("{d}", .{snap.fuel_consumed}),
                    .type_name = "u64",
                });
                try list.append(allocator, .{
                    .name = try allocator.dupe(u8, "timeTravel.hash"),
                    .value = try allocator.print("0x{x:0>16}", .{snap.hash}),
                    .type_name = "u64",
                });
                try list.append(allocator, .{
                    .name = try allocator.dupe(u8, "timeTravel.worldSeed"),
                    .value = try allocator.print("{d}", .{snap.world_seed}),
                    .type_name = "u64",
                });
            }
        }
        return list.toOwnedSlice(allocator);
    }

    pub fn evaluateAlloc(self: *const VmDebugSession, allocator: std.mem.Allocator, expr: []const u8) !struct { result: []u8, type_name: []const u8 } {
        const ev = self.currentEvent() orelse return error.NotPaused;
        const trimmed = std.mem.trim(u8, expr, " \t\r\n");
        if (trimmed.len >= 2 and trimmed[0] == 'r') {
            if (std.fmt.parseInt(u16, trimmed[1..], 10)) |reg| {
                for (0..ev.local_count) |i| {
                    if (ev.locals[i].reg == reg) {
                        return .{
                            .result = try formatLocalSnapshotAlloc(allocator, ev.locals[i]),
                            .type_name = valTagName(ev.locals[i].tag),
                        };
                    }
                }
            } else |_| {}
        }
        if (std.mem.eql(u8, trimmed, "$pc") or std.mem.eql(u8, trimmed, "pc")) {
            return .{ .result = try allocator.print("{d}", .{ev.pc}), .type_name = "u32" };
        }
        if (std.mem.eql(u8, trimmed, "$depth")) {
            return .{ .result = try allocator.print("{d}", .{ev.call_depth}), .type_name = "u32" };
        }
        if (std.mem.eql(u8, trimmed, "$fnIdx")) {
            return .{ .result = try allocator.print("{d}", .{ev.fn_idx}), .type_name = "u32" };
        }
        if (std.mem.eql(u8, trimmed, "$frame")) {
            return .{ .result = try allocator.print("{d}", .{self.current_frame}), .type_name = "u32" };
        }
        if (std.mem.eql(u8, trimmed, "$seed")) {
            return .{ .result = try allocator.print("{d}", .{self.world_seed}), .type_name = "u64" };
        }
        if (std.mem.eql(u8, trimmed, "$fuel")) {
            const fc = if (self.currentSnapshot()) |s| s.fuel_consumed else 0;
            return .{ .result = try allocator.print("{d}", .{fc}), .type_name = "u64" };
        }
        if (std.mem.eql(u8, trimmed, "$hash")) {
            const h = if (self.currentSnapshot()) |s| s.hash else 0;
            return .{ .result = try allocator.print("0x{x:0>16}", .{h}), .type_name = "u64" };
        }
        if (std.fmt.parseInt(i64, trimmed, 10)) |iv| {
            return .{ .result = try allocator.print("{d}", .{iv}), .type_name = "i64" };
        } else |_| {}
        return error.UnknownExpression;
    }
};

fn cloneStringSliceAlloc(allocator: std.mem.Allocator, src: []const []const u8) ![][]u8 {
    if (src.len == 0) return &.{};
    const out = try allocator.alloc([]u8, src.len);
    var filled: usize = 0;
    errdefer {
        for (0..filled) |i| allocator.free(out[i]);
        allocator.free(out);
    }
    while (filled < src.len) : (filled += 1) {
        out[filled] = try allocator.dupe(u8, src[filled]);
    }
    return out;
}

fn freeStringSlice(allocator: std.mem.Allocator, slice: [][]u8) void {
    for (slice) |s| allocator.free(s);
    if (slice.len > 0) allocator.free(slice);
}

fn formatLocalSnapshotAlloc(allocator: std.mem.Allocator, loc: rt.vm.DebugLocalSnapshot) ![]u8 {
    return switch (loc.tag) {
        .@"undefined" => allocator.dupe(u8, "undefined"),
        .@"null" => allocator.dupe(u8, "null"),
        .bool => allocator.dupe(u8, if (loc.payload != 0) "true" else "false"),
        .i32 => allocator.print("{d}", .{loc.i32_val}),
        .u32 => allocator.print("{d}", .{@as(u32, @truncate(loc.payload))}),
        .i64 => allocator.print("{d}", .{@as(i64, @bitCast(loc.payload))}),
        .u64 => allocator.print("{d}", .{loc.payload}),
        .f32 => allocator.print("{d}", .{@as(f32, @bitCast(@as(u32, @truncate(loc.payload))))}),
        .f64 => allocator.print("{d}", .{@as(f64, @bitCast(loc.payload))}),
        .vec3f => if (loc.has_vec_data)
            allocator.print("Vec3f({d}, {d}, {d})", .{ loc.vec_data[0][0], loc.vec_data[0][1], loc.vec_data[0][2] })
        else
            allocator.print("vec3f(0x{x})", .{loc.payload}),
        .vec4f => if (loc.has_vec_data)
            allocator.print("Vec4f({d}, {d}, {d}, {d})", .{ loc.vec_data[0][0], loc.vec_data[0][1], loc.vec_data[0][2], loc.vec_data[0][3] })
        else
            allocator.print("vec4f(0x{x})", .{loc.payload}),
        .quatf => if (loc.has_vec_data)
            allocator.print("Quatf({d}, {d}, {d}, {d})", .{ loc.vec_data[0][0], loc.vec_data[0][1], loc.vec_data[0][2], loc.vec_data[0][3] })
        else
            allocator.print("quatf(0x{x})", .{loc.payload}),
        .mat4f => if (loc.has_vec_data)
            allocator.print("Mat4f([{d}, {d}, {d}, {d}], [{d}, {d}, {d}, {d}], [{d}, {d}, {d}, {d}], [{d}, {d}, {d}, {d}])", .{
                loc.vec_data[0][0], loc.vec_data[0][1], loc.vec_data[0][2], loc.vec_data[0][3],
                loc.vec_data[1][0], loc.vec_data[1][1], loc.vec_data[1][2], loc.vec_data[1][3],
                loc.vec_data[2][0], loc.vec_data[2][1], loc.vec_data[2][2], loc.vec_data[2][3],
                loc.vec_data[3][0], loc.vec_data[3][1], loc.vec_data[3][2], loc.vec_data[3][3],
            })
        else
            allocator.print("mat4f(0x{x})", .{loc.payload}),
        .ref, .closure, .array, .span, .string, .map, .set => allocator.print("Handle<{s}>#{d}", .{ valTagName(loc.tag), loc.payload }),
        else => allocator.print("{s}(0x{x})", .{ valTagName(loc.tag), loc.payload }),
    };
}

/// Read a live wide-vector local directly from `vm.reg_file.vregs[frame.vreg_base + v_idx]`
/// using `func.predecoded.vreg_map`, bypassing `rt.vec_store`.
pub fn inspectLiveVregLocalAlloc(
    allocator: std.mem.Allocator,
    vm_inst: *const rt.vm.VmInstance,
    func: *const rt.bytecode.VerifiedFunction,
    frame: *const rt.vm.ActiveRegFrame,
    logical_reg: u16,
) !?[]u8 {
    if (logical_reg >= func.predecoded.vreg_map.len) return null;
    const v_idx = func.predecoded.vreg_map[logical_reg];
    if (v_idx == rt.vm.reg_file.NO_VREG) return null;
    const base_sc = if (frame.is_overflow) frame.overflow.?.scalars.ptr else vm_inst.reg_file.scalars.ptr + frame.base;
    const base_tg = if (frame.is_overflow) frame.overflow.?.tags.ptr else vm_inst.reg_file.tags.ptr + frame.base;
    const tag = base_tg[logical_reg];
    if (!rt.vm.reg_file.isWideVecTag(tag) or !rt.vm.reg_file.isInlineVregRaw(base_sc[logical_reg])) return null;
    const abs_idx = frame.vreg_base + v_idx;
    const n = rt.vm.reg_file.vregSlotCountForTag(tag);
    if (abs_idx + n > vm_inst.reg_file.vregs.len) return null;
    var snap = rt.vm.DebugLocalSnapshot{
        .reg = logical_reg,
        .tag = tag,
        .i32_val = 0,
        .payload = base_sc[logical_reg],
        .has_vec_data = true,
    };
    var k: usize = 0;
    while (k < n) : (k += 1) snap.vec_data[k] = vm_inst.reg_file.vregs[abs_idx + k];
    return try formatLocalSnapshotAlloc(allocator, snap);
}

pub fn parseVmArgToken(runtime: *rt.core_rt.R06Runtime, tok: []const u8) !rt.vm.TypedVal {
    if (std.mem.eql(u8, tok, "undefined")) return rt.vm.TypedVal.undef();
    if (std.mem.eql(u8, tok, "null")) return rt.vm.TypedVal.nullVal();
    if (std.mem.eql(u8, tok, "true")) return rt.vm.TypedVal.fromBool(true);
    if (std.mem.eql(u8, tok, "false")) return rt.vm.TypedVal.fromBool(false);
    if (std.mem.startsWith(u8, tok, "bool:")) {
        const v = tok[5..];
        if (std.mem.eql(u8, v, "true")) return rt.vm.TypedVal.fromBool(true);
        if (std.mem.eql(u8, v, "false")) return rt.vm.TypedVal.fromBool(false);
        return error.InvalidCharacter;
    }
    if (std.mem.startsWith(u8, tok, "f64:")) {
        const f = try std.fmt.parseFloat(f64, tok[4..]);
        return rt.vm.TypedVal.fromF64Bits(@bitCast(f));
    }
    if (std.mem.startsWith(u8, tok, "f32:")) {
        const f = try std.fmt.parseFloat(f32, tok[4..]);
        return rt.vm.TypedVal.fromF32Bits(@bitCast(f));
    }
    if (std.mem.startsWith(u8, tok, "f16:")) {
        const f = try std.fmt.parseFloat(f32, tok[4..]);
        const h: f16 = @floatCast(f);
        const f32v: f32 = @floatCast(h);
        return rt.vm.TypedVal.fromF32Bits(@bitCast(f32v));
    }
    if (std.mem.startsWith(u8, tok, "i8:")) return rt.vm.TypedVal.fromI32(try std.fmt.parseInt(i8, tok[3..], 10));
    if (std.mem.startsWith(u8, tok, "i16:")) return rt.vm.TypedVal.fromI32(try std.fmt.parseInt(i16, tok[4..], 10));
    if (std.mem.startsWith(u8, tok, "i32:")) return rt.vm.TypedVal.fromI32(try std.fmt.parseInt(i32, tok[4..], 10));
    if (std.mem.startsWith(u8, tok, "i64:")) return rt.vm.TypedVal.fromI64(try std.fmt.parseInt(i64, tok[4..], 10));
    if (std.mem.startsWith(u8, tok, "isize:")) return rt.vm.TypedVal.fromI64(try std.fmt.parseInt(i64, tok[6..], 10));
    if (std.mem.startsWith(u8, tok, "u8:")) return rt.vm.TypedVal.fromU32(try std.fmt.parseInt(u8, tok[3..], 10));
    if (std.mem.startsWith(u8, tok, "u16:")) return rt.vm.TypedVal.fromU32(try std.fmt.parseInt(u16, tok[4..], 10));
    if (std.mem.startsWith(u8, tok, "u32:")) return rt.vm.TypedVal.fromU32(try std.fmt.parseInt(u32, tok[4..], 10));
    if (std.mem.startsWith(u8, tok, "u64:")) return rt.vm.TypedVal.fromU64(try std.fmt.parseInt(u64, tok[4..], 10));
    if (std.mem.startsWith(u8, tok, "usize:")) return rt.vm.TypedVal.fromU64(try std.fmt.parseInt(u64, tok[6..], 10));
    if (std.mem.startsWith(u8, tok, "string:")) {
        const sobj = try runtime.allocStringUtf8(tok[7..]);
        return rt.vm.TypedVal.fromStringObj(sobj);
    }
    return rt.vm.TypedVal.fromI32(try std.fmt.parseInt(i32, tok, 10));
}
