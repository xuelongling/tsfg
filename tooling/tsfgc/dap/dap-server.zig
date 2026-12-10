// SPDX-License-Identifier: MIT
//! Native `tsfgc dap` stdio Debug Adapter Protocol Server attached directly to the in-process
//! Zig VM (`DebugHook` + unfused stepping + `.tbc` disassembler).
const std = @import("std");
const ju = @import("../json-util.zig");
const paths = @import("../paths.zig");
const fe_mod = @import("../frontend-client.zig");
const core_mod = @import("../core-ir-bridge.zig");
const compile_run = @import("../cmd-compile-run.zig");
const proto = @import("dap-protocol.zig");
const inspector = @import("vm-inspector.zig");

pub const DapServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    fe: fe_mod.FrontendClient,
    bridge: core_mod.CoreIrBridge,
    seq: u64 = 1,
    breakpoints: std.ArrayListUnmanaged(u32) = .empty,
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

    fn emitStepOutcome(self: *DapServer, outcome: inspector.StepOutcome, out_msgs: *std.ArrayListUnmanaged([]u8)) !void {
        if (outcome.stopped) {
            const body = try std.fmt.allocPrint(
                self.allocator,
                "{{\"reason\":\"{s}\",\"threadId\":1,\"allThreadsStopped\":true}}",
                .{outcome.reason},
            );
            defer self.allocator.free(body);
            try out_msgs.append(self.allocator, try proto.buildEventAlloc(self.allocator, self.nextSeq(), "stopped", body));
            return;
        }
        const cat = if (std.mem.eql(u8, outcome.reason, "trapped") or std.mem.eql(u8, outcome.reason, "exception")) "stderr" else "console";
        var detail: std.ArrayListUnmanaged(u8) = .empty;
        defer detail.deinit(self.allocator);
        if (outcome.trap_code.len > 0) {
            try detail.print(self.allocator, "tsfg-vm exited ({s}): trap={s}\n", .{ outcome.reason, outcome.trap_code });
        } else if (outcome.has_return) {
            try detail.print(self.allocator, "tsfg-vm exited ({s}): {d}\n", .{ outcome.reason, outcome.return_i32 });
        } else {
            try detail.print(self.allocator, "tsfg-vm exited ({s})\n", .{outcome.reason});
        }
        var out_body: std.ArrayListUnmanaged(u8) = .empty;
        defer out_body.deinit(self.allocator);
        try out_body.print(self.allocator, "{{\"category\":\"{s}\",\"output\":", .{cat});
        try ju.appendJsonString(&out_body, self.allocator, detail.items);
        try out_body.append(self.allocator, '}');
        try out_msgs.append(self.allocator, try proto.buildEventAlloc(self.allocator, self.nextSeq(), "output", out_body.items));

        var term_body: std.ArrayListUnmanaged(u8) = .empty;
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
        var msgs: std.ArrayListUnmanaged([]u8) = .empty;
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
                "{\"supportsConfigurationDoneRequest\":true,\"supportsEvaluateForHovers\":true,\"supportsStepBack\":false,\"supportsTerminateRequest\":true,\"supportsDisassembleRequest\":true}",
                null,
            ));
            try msgs.append(self.allocator, try proto.buildEventAlloc(self.allocator, self.nextSeq(), "initialized", "{}"));
            return msgs.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, cmd, "setBreakpoints")) {
            self.breakpoints.clearRetainingCapacity();
            var body: std.ArrayListUnmanaged(u8) = .empty;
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
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: launch requires `program`"));
                return msgs.toOwnedSlice(self.allocator);
            };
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

            var raw_args: std.ArrayListUnmanaged([]const u8) = .empty;
            defer raw_args.deinit(self.allocator);
            var owned_args: std.ArrayListUnmanaged([]u8) = .empty;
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
                                const s = try std.fmt.allocPrint(self.allocator, "{d}", .{iv});
                                try owned_args.append(self.allocator, s);
                                try raw_args.append(self.allocator, s);
                            },
                            .float => |fv| {
                                const s = try std.fmt.allocPrint(self.allocator, "{d}", .{fv});
                                try owned_args.append(self.allocator, s);
                                try raw_args.append(self.allocator, s);
                            },
                            .bool => |bv| try raw_args.append(self.allocator, if (bv) "true" else "false"),
                            else => {},
                        }
                    }
                }
            }

            self.launchProgram(prog_v.string, entry, raw_args.items, fuel) catch |err| {
                const em = try std.fmt.allocPrint(self.allocator, "tsfg-dap: launch failed: {s}", .{@errorName(err)});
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
            var body: std.ArrayListUnmanaged(u8) = .empty;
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
            var body: std.ArrayListUnmanaged(u8) = .empty;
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
                const em = try std.fmt.allocPrint(self.allocator, "tsfg-dap: evaluate error: {s}", .{@errorName(err)});
                defer self.allocator.free(em);
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", em));
                return msgs.toOwnedSlice(self.allocator);
            };
            defer self.allocator.free(ev_res.result);
            var body: std.ArrayListUnmanaged(u8) = .empty;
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
            var body: std.ArrayListUnmanaged(u8) = .empty;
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

        if (std.mem.eql(u8, cmd, "next") or std.mem.eql(u8, cmd, "stepIn") or std.mem.eql(u8, cmd, "stepOut") or std.mem.eql(u8, cmd, "continue")) {
            if (self.session == null) {
                try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", "tsfg-dap: no active debug session"));
                return msgs.toOwnedSlice(self.allocator);
            }
            const resp_body = if (std.mem.eql(u8, cmd, "continue")) "{\"allThreadsContinued\":true}" else "{}";
            try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, true, resp_body, null));
            const outcome = if (std.mem.eql(u8, cmd, "next"))
                self.session.?.stepOver()
            else if (std.mem.eql(u8, cmd, "stepIn"))
                self.session.?.stepIn()
            else if (std.mem.eql(u8, cmd, "stepOut"))
                self.session.?.stepOut()
            else
                self.session.?.continueRun();
            try self.emitStepOutcome(outcome, &msgs);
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

        const em = try std.fmt.allocPrint(self.allocator, "tsfg-dap: unsupported command '{s}'", .{cmd});
        defer self.allocator.free(em);
        try msgs.append(self.allocator, try proto.buildResponseAlloc(self.allocator, self.nextSeq(), req_seq, cmd, false, "{}", em));
        return msgs.toOwnedSlice(self.allocator);
    }

    fn launchProgram(self: *DapServer, program: []const u8, entry: []const u8, raw_args: []const []const u8, fuel: u64) !void {
        if (self.session) |*old| {
            old.deinit();
            self.session = null;
        }
        const abs_prog = try ju.resolvePathAlloc(self.allocator, self.io, program);
        defer self.allocator.free(abs_prog);

        if (std.mem.endsWith(u8, abs_prog, ".tbc")) {
            const bytes = try ju.readFileAlloc(self.allocator, self.io, abs_prog, 8 * 1024 * 1024);
            defer self.allocator.free(bytes);
            var probe = try @import("tsfg_runtime").bytecode.verifyAndPredecode(self.allocator, bytes, null);
            defer probe.deinit();
            const entry_idx = compile_run.resolveEntryFnIndex(&probe, entry) orelse return error.EntryNotFound;
            self.session = try inspector.VmDebugSession.initFromBytecode(
                self.allocator,
                abs_prog,
                "",
                entry,
                bytes,
                &.{},
                entry_idx,
                raw_args,
                fuel,
            );
            return;
        }

        const source_text = try ju.readFileAlloc(self.allocator, self.io, abs_prog, 8 * 1024 * 1024);
        defer self.allocator.free(source_text);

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
            var probe = try @import("tsfg_runtime").bytecode.verifyAndPredecode(self.allocator, core_out.bytecode, null);
            defer probe.deinit();
            break :blk compile_run.resolveEntryFnIndex(&probe, entry) orelse return error.EntryNotFound;
        };

        self.session = try inspector.VmDebugSession.initFromBytecode(
            self.allocator,
            abs_prog,
            source_text,
            entry,
            core_out.bytecode,
            meta.init_fn_indices,
            entry_idx,
            raw_args,
            fuel,
        );
    }
};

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
