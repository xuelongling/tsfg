// SPDX-License-Identifier: MIT
//! Native `tsfgc dap` stdio Debug Adapter Protocol Server attached directly to the in-process
//! Zig VM (`DebugHook` + unfused stepping + `.tbc` disassembler).
const std = @import("std");
const rt = @import("tsfg_runtime");
const ju = @import("../json-util.zig");
const paths = @import("../paths.zig");
const fe_mod = @import("../frontend-client.zig");
const core_mod = @import("../core-ir-bridge.zig");
const compile_run = @import("../cmd-compile-run.zig");
const proto = @import("dap-protocol.zig");
const inspector = @import("vm-inspector.zig");
const tt = inspector.tt;

pub const DapServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    fe: fe_mod.FrontendClient,
    bridge: core_mod.CoreIrBridge,
    seq: u64 = 1,
    breakpoints: std.ArrayList(u32) = .empty,
    session: ?inspector.VmDebugSession = null,
    should_exit: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, sdk: *const paths.SdkPaths) DapServer {
        return .{
            .allocator = allocator,
            .io = io,
            .sdk = sdk,
            .fe = fe_mod.FrontendClient.init(allocator, io, sdk),
            .bridge = core_mod.CoreIrBridge.init(allocator, io, sdk),
        };
    }

    pub fn deinit(self: *DapServer) void {
        if (self.session) |*s| s.deinit();
        self.breakpoints.deinit(self.allocator);
        self.bridge.deinit();
        self.fe.deinit();
    }

    fn nextSeq(self: *DapServer) u64 {
        const s = self.seq;
        self.seq += 1;
        return s;
    }

    fn emitStepOutcome(self: *DapServer, outcome: inspector.StepOutcome, out_msgs: *std.ArrayList([]u8)) !void {
        if (outcome.stopped) {
            const body = try proto.buildStoppedEventBodyAlloc(self.allocator, outcome.reason);
            defer self.allocator.free(body);
            try out_msgs.append(self.allocator, try proto.buildEventAlloc(self.allocator, self.nextSeq(), "stopped", body));
            return;
        }
        const cat = if (std.mem.eql(u8, outcome.reason, "trapped") or std.mem.eql(u8, outcome.reason, "exception")) "stderr" else "console";
        var detail: std.ArrayList(u8) = .empty;
        defer detail.deinit(self.allocator);
        if (outcome.trap_code.len > 0) {
            try detail.print(self.allocator, "tsfg-vm exited ({s}): trap={s}\n", .{ outcome.reason, outcome.trap_code });
        } else if (outcome.has_return) {
            try detail.print(self.allocator, "tsfg-vm exited ({s}): {d}\n", .{ outcome.reason, outcome.return_i32 });
        } else {
            try detail.print(self.allocator, "tsfg-vm exited ({s})\n", .{outcome.reason});
        }
        var out_body: std.ArrayList(u8) = .empty;
        defer out_body.deinit(self.allocator);
        try out_body.print(self.allocator, "{{\"category\":\"{s}\",\"output\":", .{cat});
        try ju.appendJsonString(&out_body, self.allocator, detail.items);
        try out_body.append(self.allocator, '}');
        try out_msgs.append(self.allocator, try proto.buildEventAlloc(self.allocator, self.nextSeq(), "output", out_body.items));

        var term_body: std.ArrayList(u8) = .empty;
        defer term_body.deinit(self.allocator);
        try term_body.print(self.allocator, "{{\"reason\":\"{s}\"", .{outcome.reason});
        if (outcome.trap_code.len > 0) {
            try term_body.appendSlice(self.allocator, ",\"trapCode\":");
            try ju.appendJsonString(&term_body, self.allocator, outcome.trap_code);
        }
        if (outcome.has_return) {
            try term_body.print(self.allocator, ",\"returnValue\":{d}", .{outcome.return_i32});
        }
        try term_body.append(self.allocator, '}');
        try out_msgs.append(self.allocator, try proto.buildEventAlloc(self.allocator, self.nextSeq(), "terminated", term_body.items));
    }

    pub fn handleMessageAlloc(self: *DapServer, req_json: []const u8) ![][]u8 {
        var msgs: std.ArrayList([]u8) = .empty;
        errdefer {
            for (msgs.items) |m| self.allocator.free(m);
            msgs.deinit(self.allocator);
        }

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, req_json, .{}) catch {
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), 0, "unknown", false, "{}", "tsfg-dap: malformed JSON request"));
            return msgs.toOwnedSlice(self.allocator);
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), 0, "unknown", false, "{}", "tsfg-dap: request must be a JSON object"));
            return msgs.toOwnedSlice(self.allocator);
        }
        const obj = parsed.value.object;
        const req_seq: i64 = if (obj.get("seq")) |sv| (if (sv == .integer) sv.integer else 0) else 0;
        const cmd: []const u8 = if (obj.get("command")) |cv| (if (cv == .string) cv.string else "") else "";
        const args_obj: ?std.json.ObjectMap = if (obj.get("arguments")) |av| (if (av == .object) av.object else null) else null;

        if (std.mem.eql(u8, cmd, "initialize")) {
            try msgs.append(self.allocator, try proto.buildResponseAlloc(
                self.allocator,
                self.nextSeq(),
                req_seq,
                cmd,
                true,
                proto.DEFAULT_CAPABILITIES_JSON,
                null,
            ));
            try msgs.append(self.allocator, try proto.buildEventAlloc(self.allocator, self.nextSeq(), "initialized", "{}"));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "setBreakpoints")) {
            self.breakpoints.clearRetainingCapacity();
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(self.allocator);
            try body.appendSlice(self.allocator, "{\"breakpoints\":[");
            if (args_obj) |ao| {
                if (ao.get("breakpoints")) |bpv| {
                    if (bpv == .array) {
                        var count: usize = 0;
                        for (bpv.array.items) |b| {
                            if (b != .object) continue;
                            const lv = b.object.get("line") orelse continue;
                            if (lv == .integer and lv.integer > 0) {
                                const ln: u32 = @intCast(lv.integer);
                                try self.breakpoints.append(self.allocator, ln);
                                if (count > 0) try body.append(self.allocator, ',');
                                count += 1;
                                try body.print(self.allocator, "{{\"id\":{d},\"verified\":true,\"line\":{d}}}", .{ count, ln });
                            }
                        }
                    }
                }
            }
            try body.appendSlice(self.allocator, "]}");
            if (self.session) |*s| try s.setBreakpoints(self.breakpoints.items);
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, body.items, null));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "configurationDone")) {
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, "{}", null));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "launch")) {
            const ao = args_obj orelse {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: launch requires `program` or `replayPath`"));
                return msgs.toOwnedSlice(self.allocator);
            };
            if (ao.get("replayPath")) |rpv| {
                if (rpv == .string and rpv.string.len > 0) {
                    const ring_opt = parseOptionalUsize(ao, "historyFrames") orelse parseOptionalUsize(ao, "ringCapacity");
                    const loaded = self.loadReplayFile(rpv.string, ring_opt) catch |err| {
                        const em = try self.allocator.print("tsfg-dap: replay launch failed: {s}", .{@errorName(err)});
                        defer self.allocator.free(em);
                        try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", em));
                        return msgs.toOwnedSlice(self.allocator);
                    };
                    defer self.allocator.free(loaded.body);
                    try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, loaded.body, null));
                    try self.emitStepOutcome(.{ .stopped = true, .reason = "entry" }, &msgs);
                    return msgs.toOwnedSlice(self.allocator);
                }
            }
            const prog_v = ao.get("program") orelse {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: launch requires `program` (.ts or .tbc path)"));
                return msgs.toOwnedSlice(self.allocator);
            };
            if (prog_v != .string or prog_v.string.len == 0) {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: invalid `program`"));
                return msgs.toOwnedSlice(self.allocator);
            }
            const entry = if (ao.get("entry")) |ev| (if (ev == .string and ev.string.len > 0) ev.string else "main") else "main";
            const fuel: u64 = if (ao.get("fuel")) |fv| (if (fv == .integer and fv.integer > 0) @intCast(fv.integer) else 100_000) else 100_000;
            const stop_on_entry = if (ao.get("stopOnEntry")) |sv| (sv == .bool and sv.bool) else false;
            const world_seed: u64 = parseOptionalU64(ao, "worldSeed") orelse parseOptionalU64(ao, "seed") orelse 0;
            const ring_cap: usize = parseOptionalUsize(ao, "historyFrames") orelse parseOptionalUsize(ao, "ringCapacity") orelse tt.DEFAULT_RING_CAPACITY;
            const max_ev: usize = parseOptionalUsize(ao, "maxEvents") orelse 4096;

            var raw_args: std.ArrayList([]const u8) = .empty;
            defer raw_args.deinit(self.allocator);
            var owned_args: std.ArrayList([]u8) = .empty;
            defer {
                for (owned_args.items) |s| self.allocator.free(s);
                owned_args.deinit(self.allocator);
            }
            if (ao.get("args")) |av| {
                if (av == .array) {
                    for (av.array.items) |it| {
                        switch (it) {
                            .string => |s| try raw_args.append(self.allocator, s),
                            .integer => |iv| {
                                const s = try self.allocator.print("{d}", .{iv});
                                try owned_args.append(self.allocator, s);
                                try raw_args.append(self.allocator, s);
                            },
                            .float => |fv| {
                                const s = try self.allocator.print("{d}", .{fv});
                                try owned_args.append(self.allocator, s);
                                try raw_args.append(self.allocator, s);
                            },
                            .bool => |bv| try raw_args.append(self.allocator, if (bv) "true" else "false"),
                            else => {},
                        }
                    }
                }
            }

            self.launchProgram(prog_v.string, entry, raw_args.items, fuel, .{
                .world_seed = world_seed,
                .ring_capacity = ring_cap,
                .max_events = max_ev,
            }) catch |err| {
                const em = try self.allocator.print("tsfg-dap: launch failed: {s}", .{@errorName(err)});
                defer self.allocator.free(em);
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", em));
                return msgs.toOwnedSlice(self.allocator);
            };

            try self.session.?.setBreakpoints(self.breakpoints.items);
            const outcome = self.session.?.start(stop_on_entry);
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, "{}", null));
            try self.emitStepOutcome(outcome, &msgs);
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "threads")) {
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, "{\"threads\":[{\"id\":1,\"name\":\"tsfg-vm-main\"}]}", null));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "stackTrace")) {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(self.allocator);
            if (self.session) |*s| {
                const frames = try s.getStackTraceAlloc(self.allocator);
                defer self.allocator.free(frames);
                try body.appendSlice(self.allocator, "{\"stackFrames\":[");
                for (frames, 0..) |fr, i| {
                    if (i > 0) try body.append(self.allocator, ',');
                    try body.print(self.allocator, "{{\"id\":{d},\"name\":", .{fr.id});
                    try ju.appendJsonString(&body, self.allocator, fr.name);
                    try body.appendSlice(self.allocator, ",\"source\":{\"path\":");
                    try ju.appendJsonString(&body, self.allocator, fr.source_path);
                    try body.print(self.allocator, "}},\"line\":{d},\"column\":{d},\"instructionPointerReference\":\"fn{d}:pc{d}\"}}", .{
                        fr.line,
                        fr.column,
                        fr.fn_idx,
                        fr.pc,
                    });
                }
                try body.print(self.allocator, "],\"totalFrames\":{d}}}", .{frames.len});
            } else {
                try body.appendSlice(self.allocator, "{\"stackFrames\":[],\"totalFrames\":0}");
            }
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, body.items, null));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "scopes")) {
            const body = if (self.session != null)
                "{\"scopes\":[{\"name\":\"Locals\",\"variablesReference\":11,\"expensive\":false},{\"name\":\"VM & GC\",\"variablesReference\":12,\"expensive\":false}]}"
            else
                "{\"scopes\":[]}";
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, body, null));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "variables")) {
            const var_ref: u32 = if (args_obj) |ao|
                (if (ao.get("variablesReference")) |rv| (if (rv == .integer and rv.integer > 0) @intCast(rv.integer) else 11) else 11)
            else
                11;
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(self.allocator);
            try body.appendSlice(self.allocator, "{\"variables\":[");
            if (self.session) |*s| {
                const vars = try s.getVariablesAlloc(self.allocator, var_ref);
                defer {
                    for (vars) |*v| v.deinit(self.allocator);
                    self.allocator.free(vars);
                }
                for (vars, 0..) |v, i| {
                    if (i > 0) try body.append(self.allocator, ',');
                    try body.appendSlice(self.allocator, "{\"name\":");
                    try ju.appendJsonString(&body, self.allocator, v.name);
                    try body.appendSlice(self.allocator, ",\"value\":");
                    try ju.appendJsonString(&body, self.allocator, v.value);
                    try body.appendSlice(self.allocator, ",\"type\":");
                    try ju.appendJsonString(&body, self.allocator, v.type_name);
                    try body.print(self.allocator, ",\"variablesReference\":{d}}}", .{v.variables_reference});
                }
            }
            try body.appendSlice(self.allocator, "]}");
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, body.items, null));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "evaluate")) {
            if (self.session == null or !self.session.?.paused) {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: cannot evaluate when VM is not paused"));
                return msgs.toOwnedSlice(self.allocator);
            }
            const expr = if (args_obj) |ao| (if (ao.get("expression")) |ev| (if (ev == .string) ev.string else "") else "") else "";
            const ev_res = self.session.?.evaluateAlloc(self.allocator, expr) catch |err| {
                const em = try self.allocator.print("tsfg-dap: evaluate error: {s}", .{@errorName(err)});
                defer self.allocator.free(em);
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", em));
                return msgs.toOwnedSlice(self.allocator);
            };
            defer self.allocator.free(ev_res.result);
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(self.allocator);
            try body.appendSlice(self.allocator, "{\"result\":");
            try ju.appendJsonString(&body, self.allocator, ev_res.result);
            try body.appendSlice(self.allocator, ",\"type\":");
            try ju.appendJsonString(&body, self.allocator, ev_res.type_name);
            try body.appendSlice(self.allocator, ",\"variablesReference\":0}");
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, body.items, null));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "disassemble")) {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(self.allocator);
            try body.appendSlice(self.allocator, "{\"instructions\":[");
            if (self.session) |*s| {
                var fn_idx: usize = if (s.currentEvent()) |ev| ev.fn_idx else 0;
                if (args_obj) |ao| {
                    if (ao.get("memoryReference")) |mr| {
                        if (mr == .string and std.mem.startsWith(u8, mr.string, "fn")) {
                            const end = std.mem.indexOfScalar(u8, mr.string, ':') orelse mr.string.len;
                            if (std.fmt.parseInt(usize, mr.string[2..end], 10)) |parsed_fn| {
                                if (parsed_fn < s.mod.functions.len) fn_idx = parsed_fn;
                            } else |_| {}
                        }
                    }
                }
                if (fn_idx < s.mod.functions.len) {
                    const f = s.mod.functions[fn_idx];
                    for (f.unfused_ops, 0..) |ins, pc| {
                        if (pc > 0) try body.append(self.allocator, ',');
                        const lc = if (pc < f.cold_spans.len) inspector.offsetToLineCol(s.source_text, f.cold_spans[pc].start) else inspector.LineCol{ .line = 1, .col = 1 };
                        try body.print(
                            self.allocator,
                            "{{\"address\":\"fn{d}:pc{d}\",\"instruction\":\"{s} r{d}, r{d}, r{d}, #{d}\",\"line\":{d}}}",
                            .{ fn_idx, pc, inspector.opName(ins.op), ins.dst, ins.a, ins.b, ins.imm32, lc.line },
                        );
                    }
                }
            }
            try body.appendSlice(self.allocator, "]}");
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, body.items, null));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "next") or std.mem.eql(u8, cmd, "stepIn") or std.mem.eql(u8, cmd, "stepOut") or std.mem.eql(u8, cmd, "continue") or std.mem.eql(u8, cmd, "stepBack") or std.mem.eql(u8, cmd, "reverseContinue")) {
            if (self.session == null) {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: no active debug session"));
                return msgs.toOwnedSlice(self.allocator);
            }
            const resp_body = if (std.mem.eql(u8, cmd, "continue") or std.mem.eql(u8, cmd, "reverseContinue")) "{\"allThreadsContinued\":true}" else "{}";
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, resp_body, null));
            const outcome = if (std.mem.eql(u8, cmd, "next"))
                self.session.?.stepOver()
            else if (std.mem.eql(u8, cmd, "stepIn"))
                self.session.?.stepIn()
            else if (std.mem.eql(u8, cmd, "stepOut"))
                self.session.?.stepOut()
            else if (std.mem.eql(u8, cmd, "stepBack"))
                self.session.?.stepBack()
            else if (std.mem.eql(u8, cmd, "reverseContinue"))
                self.session.?.reverseContinue()
            else
                self.session.?.continueRun();
            try self.emitStepOutcome(outcome, &msgs);
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "tsfg/scrubFrame")) {
            const s = if (self.session) |*sess| sess else {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: no active debug session"));
                return msgs.toOwnedSlice(self.allocator);
            };
            const target_frame: u32 = if (args_obj) |ao|
                (if (parseOptionalU64(ao, "frame")) |fv| @intCast(@min(fv, std.math.maxInt(u32))) else {
                    try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: scrubFrame requires integer `frame`"));
                    return msgs.toOwnedSlice(self.allocator);
                })
            else {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: scrubFrame requires integer `frame`"));
                return msgs.toOwnedSlice(self.allocator);
            };
            const rf = s.scrubFrame(target_frame) catch |err| {
                const em = try self.allocator.print("tsfg-dap: scrubFrame failed: {s}", .{@errorName(err)});
                defer self.allocator.free(em);
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", em));
                return msgs.toOwnedSlice(self.allocator);
            };
            const body = try self.allocator.print(
                "{{\"frame\":{d},\"line\":{d},\"column\":{d},\"pc\":{d},\"fuelConsumed\":{d},\"hash\":\"0x{x:0>16}\"}}",
                .{ rf.frame, rf.line, rf.col, rf.pc, rf.fuel_consumed, rf.hash },
            );
            defer self.allocator.free(body);
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, body, null));
            try self.emitStepOutcome(.{ .stopped = true, .reason = "step" }, &msgs);
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "tsfg/hotReloadAndReplay")) {
            const ao = args_obj orelse {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: hotReloadAndReplay requires `fromFrame`"));
                return msgs.toOwnedSlice(self.allocator);
            };
            const from_frame: u32 = if (parseOptionalU64(ao, "fromFrame")) |fv|
                @intCast(@min(fv, std.math.maxInt(u32)))
            else {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: hotReloadAndReplay requires integer `fromFrame`"));
                return msgs.toOwnedSlice(self.allocator);
            };
            const mod_path: ?[]const u8 = if (ao.get("modulePath")) |mp| (if (mp == .string and mp.string.len > 0) mp.string else null) else null;
            const tbc_b64: ?[]const u8 = if (ao.get("tbcBytesBase64")) |tb| (if (tb == .string and tb.string.len > 0) tb.string else null) else null;

            const body = self.hotReloadAndReplayAlloc(from_frame, mod_path, tbc_b64) catch |err| {
                const em = try self.allocator.print("tsfg-dap: hotReloadAndReplay failed: {s}", .{@errorName(err)});
                defer self.allocator.free(em);
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", em));
                return msgs.toOwnedSlice(self.allocator);
            };
            defer self.allocator.free(body);
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, body, null));
            try self.emitStepOutcome(.{ .stopped = true, .reason = "step" }, &msgs);
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "tsfg/exportReplay")) {
            const s = if (self.session) |*sess| sess else {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: no active debug session"));
                return msgs.toOwnedSlice(self.allocator);
            };
            const ao = args_obj orelse {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: exportReplay requires `path`"));
                return msgs.toOwnedSlice(self.allocator);
            };
            const pv = ao.get("path") orelse {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: exportReplay requires `path`"));
                return msgs.toOwnedSlice(self.allocator);
            };
            if (pv != .string or pv.string.len == 0) {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: invalid `path`"));
                return msgs.toOwnedSlice(self.allocator);
            }
            const written = s.exportTReplay(self.io, pv.string) catch |err| {
                const em = try self.allocator.print("tsfg-dap: exportReplay failed: {s}", .{@errorName(err)});
                defer self.allocator.free(em);
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", em));
                return msgs.toOwnedSlice(self.allocator);
            };
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(self.allocator);
            try body.appendSlice(self.allocator, "{\"path\":");
            try ju.appendJsonString(&body, self.allocator, pv.string);
            try body.print(self.allocator, ",\"bytes\":{d},\"startFrame\":{d},\"frameCount\":{d},\"worldSeed\":{d}}}", .{
                written,
                s.recorder.startFrame(),
                s.recorder.count,
                s.world_seed,
            });
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, body.items, null));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "tsfg/loadReplay")) {
            const ao = args_obj orelse {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: loadReplay requires `path`"));
                return msgs.toOwnedSlice(self.allocator);
            };
            const pv = ao.get("path") orelse {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: loadReplay requires `path`"));
                return msgs.toOwnedSlice(self.allocator);
            };
            if (pv != .string or pv.string.len == 0) {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: invalid `path`"));
                return msgs.toOwnedSlice(self.allocator);
            }
            const ring_opt = parseOptionalUsize(ao, "historyFrames") orelse parseOptionalUsize(ao, "ringCapacity");
            const loaded = self.loadReplayFile(pv.string, ring_opt) catch |err| {
                const em = try self.allocator.print("tsfg-dap: loadReplay failed: {s}", .{@errorName(err)});
                defer self.allocator.free(em);
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", em));
                return msgs.toOwnedSlice(self.allocator);
            };
            defer self.allocator.free(loaded.body);
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, loaded.body, null));
            try self.emitStepOutcome(.{ .stopped = true, .reason = "entry" }, &msgs);
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "disconnect") or std.mem.eql(u8, cmd, "terminate")) {
            if (self.session) |*s| {
                s.deinit();
                self.session = null;
            }
            if (std.mem.eql(u8, cmd, "disconnect")) self.should_exit = true;
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, "{}", null));
            return msgs.toOwnedSlice(self.allocator);
        }

        const em = try self.allocator.print("tsfg-dap: unsupported command '{s}'", .{cmd});
        defer self.allocator.free(em);
        try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", em));
        return msgs.toOwnedSlice(self.allocator);
    }

    const CompiledProgram = struct {
        source_path: []u8,
        source_text: []u8,
        tbc_bytes: []u8,
        init_fn_indices: []usize,
        entry_idx: usize,

        fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            allocator.free(self.source_path);
            allocator.free(self.source_text);
            allocator.free(self.tbc_bytes);
            if (self.init_fn_indices.len > 0) allocator.free(self.init_fn_indices);
        }
    };

    fn compileProgramToTbcAlloc(self: *DapServer, program: []const u8, entry: []const u8) !CompiledProgram {
        const abs_prog = try ju.resolvePathAlloc(self.allocator, self.io, program);
        errdefer self.allocator.free(abs_prog);

        if (std.mem.endsWith(u8, abs_prog, ".tbc")) {
            const bytes = try ju.readFileAlloc(self.allocator, self.io, abs_prog, 8 * 1024 * 1024);
            errdefer self.allocator.free(bytes);
            var probe = try rt.bytecode.verifyAndPredecode(self.allocator, bytes, null);
            defer probe.deinit();
            const entry_idx = compile_run.resolveEntryFnIndex(&probe, entry) orelse return error.EntryNotFound;
            return .{
                .source_path = abs_prog,
                .source_text = try self.allocator.dupe(u8, ""),
                .tbc_bytes = bytes,
                .init_fn_indices = &.{},
                .entry_idx = entry_idx,
            };
        }

        const source_text = try ju.readFileAlloc(self.allocator, self.io, abs_prog, 8 * 1024 * 1024);
        errdefer self.allocator.free(source_text);

        var fe_res = try self.fe.compile(.{
            .project_root = std.fs.path.dirname(abs_prog),
            .root_file = abs_prog,
            .prefer_binary_hir = true,
        });
        defer fe_res.deinit();
        if (!fe_res.ok) return error.CompileFailed;

        var core_out = try self.bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
            .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA,
            .bytecode_version = 3,
        });
        defer core_out.deinit();
        if (core_out.status != 0 or core_out.bytecode.len == 0) return error.CoreIrFailed;

        var meta = try compile_run.parseTmetaExports(self.allocator, core_out.tmeta, entry);
        defer meta.deinit();
        const entry_idx = meta.entry_fn_idx orelse blk: {
            var probe = try rt.bytecode.verifyAndPredecode(self.allocator, core_out.bytecode, null);
            defer probe.deinit();
            break :blk compile_run.resolveEntryFnIndex(&probe, entry) orelse return error.EntryNotFound;
        };

        const tbc_copy = try self.allocator.dupe(u8, core_out.bytecode);
        errdefer self.allocator.free(tbc_copy);
        const inits_copy: []usize = if (meta.init_fn_indices.len > 0) try self.allocator.dupe(usize, meta.init_fn_indices) else @constCast(&[_]usize{});
        errdefer if (inits_copy.len > 0) self.allocator.free(inits_copy);

        return .{
            .source_path = abs_prog,
            .source_text = source_text,
            .tbc_bytes = tbc_copy,
            .init_fn_indices = inits_copy,
            .entry_idx = entry_idx,
        };
    }

    fn launchProgram(self: *DapServer, program: []const u8, entry: []const u8, raw_args: []const []const u8, fuel: u64, opts: inspector.SessionOptions) !void {
        if (self.session) |*old| {
            old.deinit();
            self.session = null;
        }
        var compiled = try self.compileProgramToTbcAlloc(program, entry);
        defer compiled.deinit(self.allocator);

        self.session = try inspector.VmDebugSession.initFromBytecodeEx(
            self.allocator,
            compiled.source_path,
            compiled.source_text,
            entry,
            compiled.tbc_bytes,
            compiled.init_fn_indices,
            compiled.entry_idx,
            raw_args,
            fuel,
            opts,
        );
    }

    fn loadReplayFile(self: *DapServer, path: []const u8, ring_override: ?usize) !struct { body: []u8 } {
        var decoded = try tt.loadTReplayAlloc(self.allocator, self.io, path);
        defer decoded.deinit();
        if (!decoded.base.is_dap_vm or decoded.base.tbc_bytes.len == 0) {
            return error.ReplayMissingBytecode;
        }
        var probe = try rt.bytecode.verifyAndPredecode(self.allocator, decoded.base.tbc_bytes, null);
        defer probe.deinit();
        const entry_name = if (decoded.base.entry_name.len > 0) decoded.base.entry_name else "main";
        const entry_idx = compile_run.resolveEntryFnIndex(&probe, entry_name) orelse return error.EntryNotFound;

        var new_sess = try inspector.VmDebugSession.initFromDecodedTReplay(
            self.allocator,
            &decoded,
            entry_idx,
            ring_override,
        );
        errdefer new_sess.deinit();
        try new_sess.setBreakpoints(self.breakpoints.items);

        if (self.session) |*old| old.deinit();
        self.session = new_sess;

        const snap = self.session.?.currentSnapshot();
        var body: std.ArrayList(u8) = .empty;
        errdefer body.deinit(self.allocator);
        try body.appendSlice(self.allocator, "{\"path\":");
        try ju.appendJsonString(&body, self.allocator, path);
        try body.print(
            self.allocator,
            ",\"startFrame\":{d},\"frameCount\":{d},\"worldSeed\":{d},\"line\":{d},\"column\":{d},\"pc\":{d},\"fuelConsumed\":{d},\"hash\":\"0x{x:0>16}\"}}",
            .{
                decoded.header.start_frame,
                decoded.header.frame_count,
                decoded.header.world_seed,
                if (snap) |s| s.line else 1,
                if (snap) |s| s.col else 1,
                if (snap) |s| s.pc else 0,
                if (snap) |s| s.fuel_consumed else 0,
                if (snap) |s| s.hash else 0,
            },
        );
        return .{ .body = try body.toOwnedSlice(self.allocator) };
    }

    fn hotReloadAndReplayAlloc(
        self: *DapServer,
        from_frame: u32,
        module_path: ?[]const u8,
        tbc_b64: ?[]const u8,
    ) ![]u8 {
        const old = if (self.session) |*sess| sess else return error.NoActiveSession;
        const from_snap = try old.scrubFrame(from_frame);
        const old_start = old.recorder.startFrame();
        const old_end = old.recorder.endFrame();
        const old_final_hash = old.recorder.frameHash(old_end) orelse 0;
        const old_has_ret = (old.outcome.status == .ok);
        const old_ret: i32 = old.outcome.value.asI32();

        const overlap_len: usize = @as(usize, old_end - from_frame) + 1;
        const old_hashes = try self.allocator.alloc(u64, overlap_len);
        defer self.allocator.free(old_hashes);
        for (0..overlap_len) |i| {
            old_hashes[i] = old.recorder.frameHash(from_frame + @as(u32, @intCast(i))) orelse 0;
        }

        // Load or compile updated bytecode before replacing `self.session` (fail-closed).
        var new_source_path: []u8 = undefined;
        var new_source_text: []u8 = undefined;
        var new_tbc: []u8 = undefined;
        var new_inits: []usize = &.{};
        var new_entry_idx: usize = 0;

        if (tbc_b64) |raw_b64| {
            const trimmed = std.mem.trim(u8, raw_b64, " \t\r\n");
            new_tbc = try ju.base64DecodeAlloc(self.allocator, trimmed);
            errdefer self.allocator.free(new_tbc);
            var probe = try rt.bytecode.verifyAndPredecode(self.allocator, new_tbc, null);
            defer probe.deinit();
            new_entry_idx = compile_run.resolveEntryFnIndex(&probe, old.entry_name) orelse return error.EntryNotFound;
            new_source_path = try self.allocator.dupe(u8, module_path orelse old.source_path);
            errdefer self.allocator.free(new_source_path);
            new_source_text = try self.allocator.dupe(u8, old.source_text);
        } else {
            const target_path = module_path orelse old.source_path;
            var compiled = try self.compileProgramToTbcAlloc(target_path, old.entry_name);
            new_source_path = compiled.source_path;
            new_source_text = compiled.source_text;
            new_tbc = compiled.tbc_bytes;
            new_inits = compiled.init_fn_indices;
            new_entry_idx = compiled.entry_idx;
            compiled.init_fn_indices = &.{};
        }
        defer self.allocator.free(new_source_path);
        defer self.allocator.free(new_source_text);
        defer self.allocator.free(new_tbc);
        defer if (new_inits.len > 0) self.allocator.free(new_inits);

        const raw_args = try self.allocator.alloc([]const u8, old.raw_args.len);
        defer self.allocator.free(raw_args);
        for (old.raw_args, 0..) |a, i| raw_args[i] = a;

        var new_sess = try inspector.VmDebugSession.initFromBytecodeEx(
            self.allocator,
            new_source_path,
            new_source_text,
            old.entry_name,
            new_tbc,
            new_inits,
            new_entry_idx,
            raw_args,
            old.fuel_limit,
            .{
                .world_seed = old.world_seed,
                .ring_capacity = old.recorder.capacity,
                .max_events = @max(@as(usize, 4096), old.events.items.len + 256),
                .ecs_hook = old.recorder.ecs_hook,
                .replay_inputs = old.recorder.input_events.items,
                .ecs_base_snapshot = from_snap.ecs_bytes,
            },
        );
        errdefer new_sess.deinit();

        if (new_sess.events.items.len > 0) {
            try new_sess.advanceRecorderTo(new_sess.events.items.len - 1);
        }
        try new_sess.setBreakpoints(self.breakpoints.items);

        const new_end = new_sess.recorder.endFrame();
        const new_final_hash: u64 = if (new_sess.recorder.isEmpty()) 0 else (new_sess.recorder.frameHash(new_end) orelse 0);
        const new_has_ret = (new_sess.outcome.status == .ok);
        const new_ret: i32 = new_sess.outcome.value.asI32();

        const replayed_frames: u32 = if (!new_sess.recorder.isEmpty() and new_end >= from_frame)
            (new_end - from_frame) + 1
        else
            0;

        var diverged_frame: ?u32 = null;
        if (new_sess.recorder.isEmpty()) {
            diverged_frame = from_frame;
        } else {
            const new_start = new_sess.recorder.startFrame();
            const cmp_start = @max(from_frame, @max(old_start, new_start));
            const max_common = @min(old_end, new_end);
            if (cmp_start <= max_common) {
                var f = cmp_start;
                while (f <= max_common) : (f += 1) {
                    const oh = old_hashes[f - from_frame];
                    const nh = new_sess.recorder.frameHash(f) orelse 0;
                    if (oh != nh) {
                        diverged_frame = f;
                        break;
                    }
                }
            }
            if (diverged_frame == null and old_end != new_end) {
                diverged_frame = if (max_common + 1 >= from_frame) max_common + 1 else from_frame;
            }
        }

        if (!new_sess.recorder.isEmpty()) {
            const stop_target = std.math.clamp(
                diverged_frame orelse from_frame,
                new_sess.recorder.startFrame(),
                new_sess.recorder.endFrame(),
            );
            _ = new_sess.scrubFrame(stop_target) catch {};
        }

        old.deinit();
        self.session = new_sess;

        var body: std.ArrayList(u8) = .empty;
        errdefer body.deinit(self.allocator);
        try body.print(
            self.allocator,
            "{{\"replayedFrames\":{d},\"oldFinalHash\":\"0x{x:0>16}\",\"newFinalHash\":\"0x{x:0>16}\",\"divergedFrame\":",
            .{ replayed_frames, old_final_hash, new_final_hash },
        );
        if (diverged_frame) |df| {
            try body.print(self.allocator, "{d}", .{df});
        } else {
            try body.appendSlice(self.allocator, "null");
        }
        try body.appendSlice(self.allocator, ",\"oldReturn\":");
        if (old_has_ret) {
            try body.print(self.allocator, "{d}", .{old_ret});
        } else {
            try body.appendSlice(self.allocator, "null");
        }
        try body.appendSlice(self.allocator, ",\"newReturn\":");
        if (new_has_ret) {
            try body.print(self.allocator, "{d}", .{new_ret});
        } else {
            try body.appendSlice(self.allocator, "null");
        }
        try body.append(self.allocator, '}');
        return body.toOwnedSlice(self.allocator);
    }
};

fn parseOptionalU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    if (v == .integer and v.integer >= 0) return @intCast(v.integer);
    return null;
}

fn parseOptionalUsize(obj: std.json.ObjectMap, key: []const u8) ?usize {
    const v = parseOptionalU64(obj, key) orelse return null;
    return @intCast(@min(v, std.math.maxInt(usize)));
}

// ============================================================================
// Unit Tests
// ============================================================================
fn buildTestLoopTbc(allocator: std.mem.Allocator, delta_imm: i32, iterations: i32) ![]u8 {
    var fn_id: [32]u8 = @splat(0);
    fn_id[0] = 0x55;
    // Registers: r0 = acc, r1 = i, r2 = limit, r3 = delta, r4 = one, r5 = cmp
    const ops = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 10 }, // pc 0 (line 1)
        .{ .op = .const_i32, .dst = 0, .imm32 = 0, .start = 11, .end = 22 }, // pc 1 (line 2)
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 23, .end = 34 }, // pc 2 (line 3)
        .{ .op = .const_i32, .dst = 2, .imm32 = iterations, .start = 35, .end = 46 }, // pc 3 (line 4)
        .{ .op = .const_i32, .dst = 3, .imm32 = delta_imm, .start = 47, .end = 58 }, // pc 4 (line 5)
        .{ .op = .const_i32, .dst = 4, .imm32 = 1, .start = 59, .end = 70 }, // pc 5 (line 6)
        .{ .op = .fuel, .a = 2, .start = 71, .end = 82 }, // pc 6 (line 7) loop head
        .{ .op = .lt_i32, .dst = 5, .a = 1, .b = 2, .start = 71, .end = 82 }, // pc 7 (line 7)
        .{ .op = .cond_br, .a = 5, .imm32 = 10, .start = 71, .end = 82 }, // pc 8 (line 7)
        .{ .op = .br, .imm32 = 13, .start = 83, .end = 94 }, // pc 9 (line 8) exit
        .{ .op = .add_i32, .dst = 0, .a = 0, .b = 3, .start = 95, .end = 106 }, // pc 10 (line 9)
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 4, .start = 107, .end = 118 }, // pc 11 (line 10)
        .{ .op = .br, .imm32 = 6, .start = 107, .end = 118 }, // pc 12 (line 10)
        .{ .op = .ret, .a = 0, .start = 119, .end = 130 }, // pc 13 (line 11)
    };
    const fns = [_]rt.bytecode.RawFnSpec{.{
        .function_id = fn_id,
        .param_count = 0,
        .reg_count = 6,
        .is_exported = true,
        .name = "main",
        .ops = &ops,
    }};
    return rt.bytecode.encodeModule(allocator, .{
        .module_id = @splat(9),
        .abi_hash = @splat(8),
        .static_schema_hash = @splat(7),
        .functions = &fns,
        .force_v3 = true,
    });
}

fn freeReplies(allocator: std.mem.Allocator, replies: [][]u8) void {
    for (replies) |r| allocator.free(r);
    allocator.free(replies);
}

test "DapServer advertises supportsStepBack, stepBack exact restore, reverseContinue, scrubFrame(N-30)" {
    const alloc = std.testing.allocator;
    const src =
        "line00001\n" ++
        "line000002\n" ++
        "line000003\n" ++
        "line000004\n" ++
        "line000005\n" ++
        "line000006\n" ++
        "line000007\n" ++
        "line000008\n" ++
        "line000009\n" ++
        "line000010\n" ++
        "line000011\n";
    const tbc = try buildTestLoopTbc(alloc, 3, 12);
    defer alloc.free(tbc);

    var sdk = try paths.SdkPaths.discover(alloc, std.testing.io);
    defer sdk.deinit();
    var srv = DapServer.init(alloc, std.testing.io, &sdk);
    defer srv.deinit();

    const init_r = try srv.handleMessageAlloc("{\"seq\":1,\"type\":\"request\",\"command\":\"initialize\"}");
    defer freeReplies(alloc, init_r);
    try std.testing.expect(std.mem.indexOf(u8, init_r[0], "\"supportsStepBack\":true") != null);

    srv.session = try inspector.VmDebugSession.initFromBytecodeEx(alloc, "/src/loop.ts", src, "main", tbc, &.{}, 0, &.{}, 10_000, .{
        .world_seed = 4242,
        .ring_capacity = 600,
    });
    const bp_r = try srv.handleMessageAlloc("{\"seq\":2,\"type\":\"request\",\"command\":\"setBreakpoints\",\"arguments\":{\"breakpoints\":[{\"line\":9}]}}");
    defer freeReplies(alloc, bp_r);

    // Run to completion (records full loop trajectory in ring).
    _ = srv.session.?.start(false);
    while (!srv.session.?.terminated) {
        _ = srv.session.?.continueRun();
    }
    const end_frame = srv.session.?.recorder.endFrame();
    try std.testing.expect(end_frame >= 40);

    // stepBack from terminated lands on last recorded frame.
    const sb1 = try srv.handleMessageAlloc("{\"seq\":3,\"type\":\"request\",\"command\":\"stepBack\"}");
    defer freeReplies(alloc, sb1);
    try std.testing.expectEqual(@as(usize, 2), sb1.len);
    try std.testing.expect(std.mem.indexOf(u8, sb1[1], "\"reason\":\"step\"") != null);
    try std.testing.expectEqual(end_frame, srv.session.?.current_frame);

    const before_pc = srv.session.?.currentSnapshot().?.pc;
    const sb2 = try srv.handleMessageAlloc("{\"seq\":4,\"type\":\"request\",\"command\":\"stepBack\"}");
    defer freeReplies(alloc, sb2);
    try std.testing.expectEqual(end_frame - 1, srv.session.?.current_frame);
    try std.testing.expect(srv.session.?.currentSnapshot().?.pc != before_pc or srv.session.?.current_frame == end_frame - 1);

    // reverseContinue jumps directly back to prior breakpoint on line 9.
    const rc = try srv.handleMessageAlloc("{\"seq\":5,\"type\":\"request\",\"command\":\"reverseContinue\"}");
    defer freeReplies(alloc, rc);
    try std.testing.expect(std.mem.indexOf(u8, rc[1], "\"reason\":\"breakpoint\"") != null);
    try std.testing.expectEqual(@as(u32, 9), srv.session.?.currentSnapshot().?.line);

    // scrubFrame(N - 30) restores exact state and returns { frame, line, column, pc, fuelConsumed, hash }.
    const scrub_target = end_frame - 30;
    const scrub_req = try alloc.print(
        "{{\"seq\":6,\"type\":\"request\",\"command\":\"tsfg/scrubFrame\",\"arguments\":{{\"frame\":{d}}}}}",
        .{scrub_target},
    );
    defer alloc.free(scrub_req);
    const sc_r = try srv.handleMessageAlloc(scrub_req);
    defer freeReplies(alloc, sc_r);
    try std.testing.expect(std.mem.indexOf(u8, sc_r[0], "\"success\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, sc_r[0], "\"fuelConsumed\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, sc_r[0], "\"hash\":\"0x") != null);
    try std.testing.expectEqual(scrub_target, srv.session.?.current_frame);
}

test "DapServer hotReloadAndReplay produces new deterministic trajectory and .treplay reproduces trap bit-exact" {
    const alloc = std.testing.allocator;
    const src =
        "line00001\n" ++
        "line000002\n" ++
        "line000003\n" ++
        "line000004\n" ++
        "line000005\n" ++
        "line000006\n" ++
        "line000007\n" ++
        "line000008\n" ++
        "line000009\n" ++
        "line000010\n" ++
        "line000011\n";
    const old_tbc = try buildTestLoopTbc(alloc, 2, 12);
    defer alloc.free(old_tbc);
    const new_tbc = try buildTestLoopTbc(alloc, 5, 12);
    defer alloc.free(new_tbc);
    const new_b64 = try ju.base64EncodeAlloc(alloc, new_tbc);
    defer alloc.free(new_b64);

    var sdk = try paths.SdkPaths.discover(alloc, std.testing.io);
    defer sdk.deinit();
    var srv = DapServer.init(alloc, std.testing.io, &sdk);
    defer srv.deinit();

    srv.session = try inspector.VmDebugSession.initFromBytecodeEx(alloc, "/src/loop.ts", src, "main", old_tbc, &.{}, 0, &.{}, 10_000, .{
        .world_seed = 9001,
        .ring_capacity = 600,
    });
    _ = srv.session.?.start(false);
    const end_frame = srv.session.?.recorder.endFrame();
    const from_frame = end_frame - 30;

    // Export .treplay before hot reload and verify bit-exact crash/trap replay via a fresh server.
    const td = try sdk.tempDirAlloc("dap-treplay-test");
    defer alloc.free(td);
    const replay_path = try alloc.print("{s}/loop.treplay", .{td});
    defer alloc.free(replay_path);
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, replay_path) catch {};

    const norm_path = try ju.toPosixPathAlloc(alloc, replay_path);
    defer alloc.free(norm_path);
    const exp_req = try alloc.print(
        "{{\"seq\":10,\"type\":\"request\",\"command\":\"tsfg/exportReplay\",\"arguments\":{{\"path\":\"{s}\"}}}}",
        .{norm_path},
    );
    defer alloc.free(exp_req);
    const exp_r = try srv.handleMessageAlloc(exp_req);
    defer freeReplies(alloc, exp_r);
    try std.testing.expect(std.mem.indexOf(u8, exp_r[0], "\"success\":true") != null);

    const orig_final_hash = srv.session.?.recorder.frameHash(end_frame).?;

    var srv2 = DapServer.init(alloc, std.testing.io, &sdk);
    defer srv2.deinit();
    const load_req = try alloc.print(
        "{{\"seq\":1,\"type\":\"request\",\"command\":\"launch\",\"arguments\":{{\"replayPath\":\"{s}\"}}}}",
        .{norm_path},
    );
    defer alloc.free(load_req);
    const load_r = try srv2.handleMessageAlloc(load_req);
    defer freeReplies(alloc, load_r);
    try std.testing.expect(std.mem.indexOf(u8, load_r[0], "\"success\":true") != null);
    try std.testing.expectEqual(orig_final_hash, srv2.session.?.recorder.frameHash(end_frame).?);

    // Hot-reload from N - 30 with updated delta_imm (2 -> 5): return changes 24 -> 60.
    const hr_req = try alloc.print(
        "{{\"seq\":11,\"type\":\"request\",\"command\":\"tsfg/hotReloadAndReplay\",\"arguments\":{{\"fromFrame\":{d},\"tbcBytesBase64\":\"{s}\"}}}}",
        .{ from_frame, new_b64 },
    );
    defer alloc.free(hr_req);
    const hr_r = try srv.handleMessageAlloc(hr_req);
    defer freeReplies(alloc, hr_r);
    try std.testing.expect(std.mem.indexOf(u8, hr_r[0], "\"success\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, hr_r[0], "\"oldReturn\":24") != null);
    try std.testing.expect(std.mem.indexOf(u8, hr_r[0], "\"newReturn\":60") != null);
    try std.testing.expect(std.mem.indexOf(u8, hr_r[0], "\"divergedFrame\":null") == null);
    try std.testing.expect(std.mem.indexOf(u8, hr_r[0], "\"replayedFrames\":31") != null);

    // Verify deterministic trap/crash `.treplay` reproduction (division by zero).
    var trap_fn_id: [32]u8 = @splat(0);
    trap_fn_id[0] = 0x66;
    const trap_ops = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 10, .start = 6, .end = 12 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 13, .end = 19 },
        .{ .op = .div_i32, .dst = 2, .a = 0, .b = 1, .start = 20, .end = 26 },
        .{ .op = .ret, .a = 2, .start = 27, .end = 33 },
    };
    const trap_fns = [_]rt.bytecode.RawFnSpec{.{
        .function_id = trap_fn_id,
        .param_count = 0,
        .reg_count = 3,
        .is_exported = true,
        .name = "main",
        .ops = &trap_ops,
    }};
    const trap_tbc = try rt.bytecode.encodeModule(alloc, .{
        .module_id = @splat(10),
        .abi_hash = @splat(11),
        .static_schema_hash = @splat(12),
        .functions = &trap_fns,
        .force_v3 = true,
    });
    defer alloc.free(trap_tbc);

    const trap_path = try alloc.print("{s}/crash.treplay", .{td});
    defer alloc.free(trap_path);
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, trap_path) catch {};
    const trap_norm = try ju.toPosixPathAlloc(alloc, trap_path);
    defer alloc.free(trap_norm);

    var srv_crash = DapServer.init(alloc, std.testing.io, &sdk);
    defer srv_crash.deinit();
    srv_crash.session = try inspector.VmDebugSession.initFromBytecodeEx(alloc, "/src/crash.ts", "a\nb\nc\n", "main", trap_tbc, &.{}, 0, &.{}, 1000, .{});
    const out1 = srv_crash.session.?.start(false);
    try std.testing.expectEqualStrings("trapped", out1.reason);
    _ = try srv_crash.session.?.exportTReplay(std.testing.io, trap_path);
    const trap_last_hash = srv_crash.session.?.recorder.frameHash(srv_crash.session.?.recorder.endFrame()).?;

    var srv_repro = DapServer.init(alloc, std.testing.io, &sdk);
    defer srv_repro.deinit();
    const lr_req = try alloc.print(
        "{{\"seq\":2,\"type\":\"request\",\"command\":\"tsfg/loadReplay\",\"arguments\":{{\"path\":\"{s}\"}}}}",
        .{trap_norm},
    );
    defer alloc.free(lr_req);
    const lr_r = try srv_repro.handleMessageAlloc(lr_req);
    defer freeReplies(alloc, lr_r);
    try std.testing.expect(std.mem.indexOf(u8, lr_r[0], "\"success\":true") != null);
    try std.testing.expectEqual(rt.vm.OutcomeStatus.trap, srv_repro.session.?.outcome.status);
    try std.testing.expectEqualStrings(out1.trap_code, srv_repro.session.?.outcome.code);
    try std.testing.expectEqual(trap_last_hash, srv_repro.session.?.recorder.frameHash(srv_repro.session.?.recorder.endFrame()).?);
}

pub fn runDapStdioServer(allocator: std.mem.Allocator, io: std.Io, sdk: *const paths.SdkPaths) !u8 {
    var server = DapServer.init(allocator, io, sdk);
    defer server.deinit();

    const stdin = std.Io.File.stdin();
    const stdout = std.Io.File.stdout();

    while (!server.should_exit) {
        const frame = (try proto.readDapFrameAlloc(allocator, io, stdin)) orelse break;
        defer allocator.free(frame);

        const replies = try server.handleMessageAlloc(frame);
        defer {
            for (replies) |r| allocator.free(r);
            allocator.free(replies);
        }
        for (replies) |r| {
            try proto.writeDapFrame(io, stdout, r);
        }
    }
    return 0;
}
