// SPDX-License-Identifier: MIT
//! Unified Standalone Cross-Platform `tsfg-runtime` CLI (Windows x64 MSVC & Linux x86_64 GNU).
//! Single zero-compiler-dependency runtime host supporting:
//!   - `--version` / `--info` (reports ABI version, CPU target, subsystems)
//!   - `--verify <bc-file>` (strict R05 bytecode verification)
//!   - `--run <bc-file> <fn_idx> [--init-fns i0,i1] [--args ...] [--frames N] [--profile-trace]`
//!   - `--serve <bc-file> [--init-fns i0,i1] [--exports name=idx=sig,...]`
//!     Persistent JSON-RPC live runtime supporting zero-restart function-level hot reload
//!     (both verified R05 bytecode patches and native AOT `.dll`/`.so` patches, signature
//!     contract enforcement, and instant rollback while preserving module globals & GC heap).
const std = @import("std");
const engine = @import("tsfg-runtime.zig");
const platform = @import("tsfg-platform.zig");

fn writeStdout(io: std.Io, bytes: []const u8) !void {
    const stdout_file = std.Io.File.stdout();
    var write_buf: [4096]u8 = undefined;
    var writer = stdout_file.writer(io, &write_buf);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn appendJsonEscaped(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (c < 0x20) {
                    try out.print(allocator, "\\u{x:0>4}", .{c});
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

fn parseArgToken(inst: *engine.vm.VmInstance, allocator: std.mem.Allocator, tok: []const u8) !engine.vm.TypedVal {
    if (std.mem.eql(u8, tok, "undefined")) return engine.vm.TypedVal.undef();
    if (std.mem.eql(u8, tok, "null")) return engine.vm.TypedVal.nullVal();
    if (std.mem.eql(u8, tok, "true")) return engine.vm.TypedVal.fromBool(true);
    if (std.mem.eql(u8, tok, "false")) return engine.vm.TypedVal.fromBool(false);
    if (std.mem.startsWith(u8, tok, "f64:")) {
        const d = try std.fmt.parseFloat(f64, tok[4..]);
        return engine.vm.TypedVal.fromF64Bits(@bitCast(d));
    }
    if (std.mem.startsWith(u8, tok, "f32:")) {
        const f = try std.fmt.parseFloat(f32, tok[4..]);
        return engine.vm.TypedVal.fromF32Bits(@bitCast(f));
    }
    if (std.mem.startsWith(u8, tok, "i64:")) {
        const v = try std.fmt.parseInt(i64, tok[4..], 10);
        return engine.vm.TypedVal.fromI64(v);
    }
    if (std.mem.startsWith(u8, tok, "u32:")) {
        const v = try std.fmt.parseInt(u32, tok[4..], 10);
        return engine.vm.TypedVal.fromU32(v);
    }
    if (std.mem.startsWith(u8, tok, "string:")) {
        const utf16 = try std.unicode.utf8ToUtf16LeAlloc(allocator, tok[7..]);
        defer allocator.free(utf16);
        return try inst.allocString(utf16);
    }
    const n = try std.fmt.parseInt(i32, tok, 10);
    return engine.vm.TypedVal.fromI32(n);
}

const ExportBinding = struct {
    name: []const u8,
    fn_idx: u32,
};

const ServeReq = struct {
    op: []const u8,
    @"fn": ?[]const u8 = null,
    fnIdx: ?u32 = null,
    args: ?[]const []const u8 = null,
    bcPath: ?[]const u8 = null,
    patchFnIdx: ?u32 = null,
    dllPath: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    symbol: ?[]const u8 = null,
    sigHash: ?[]const u8 = null,
    effectHash: ?[]const u8 = null,
    captureLayoutHash: ?[]const u8 = null,
    staticSchemaHash: ?[]const u8 = null,
    abiHash: ?[]const u8 = null,
    targetTriple: ?[]const u8 = null,
    codeVersion: ?u64 = null,
};

fn buildPatchContract(req: ServeReq) engine.vm.PatchContract {
    return .{
        .sig_hash = req.sigHash orelse "",
        .effect_hash = req.effectHash orelse "",
        .capture_layout_hash = req.captureLayoutHash orelse "",
        .static_schema_hash = req.staticSchemaHash orelse "",
        .abi_hash = req.abiHash orelse "",
        .target_triple = req.targetTriple orelse "",
    };
}

fn readNextLine(reader: anytype, allocator: std.mem.Allocator, line_buf: *std.ArrayListUnmanaged(u8)) !bool {
    while (true) {
        line_buf.clearRetainingCapacity();
        var saw_any = false;
        while (true) {
            var byte_slice: [1]u8 = undefined;
            const got = reader.interface.readSliceShort(&byte_slice) catch 0;
            if (got == 0) break;
            saw_any = true;
            if (byte_slice[0] == '\n') break;
            if (byte_slice[0] != '\r') {
                try line_buf.append(allocator, byte_slice[0]);
            }
        }
        if (line_buf.items.len > 0) return true;
        if (!saw_any) return false;
    }
}

fn resolveTargetFnIdx(exports: []const ExportBinding, req: ServeReq, fn_count: usize) ?u32 {
    if (req.fnIdx) |idx| {
        if (idx >= fn_count) return null;
        return idx;
    }
    if (req.@"fn") |name| {
        for (exports) |ex| {
            if (std.mem.eql(u8, ex.name, name)) {
                if (ex.fn_idx >= fn_count) return null;
                return ex.fn_idx;
            }
        }
    }
    return null;
}

fn runServeMode(allocator: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    const bc_bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], allocator, .limited(8 * 1024 * 1024));
    defer allocator.free(bc_bytes);

    var init_indices: std.ArrayListUnmanaged(usize) = .empty;
    defer init_indices.deinit(allocator);
    var export_bindings: std.ArrayListUnmanaged(ExportBinding) = .empty;
    defer export_bindings.deinit(allocator);

    const schema = "sha256:0000000000000000000000000000000000000000000000000000000000000000";
    const eng = try engine.TsfgEngine.create(allocator, 16 * 1024 * 1024, 65536, 4, schema);
    defer eng.destroy();

    const inst = try eng.loadBytecodeInstance(bc_bytes, null);

    var ai: usize = 3;
    while (ai < args.len) : (ai += 1) {
        if (std.mem.eql(u8, args[ai], "--init-fns") and ai + 1 < args.len) {
            ai += 1;
            var it = std.mem.splitScalar(u8, args[ai], ',');
            while (it.next()) |tok| {
                if (tok.len == 0) continue;
                try init_indices.append(allocator, try std.fmt.parseInt(usize, tok, 10));
            }
        } else if (std.mem.eql(u8, args[ai], "--exports") and ai + 1 < args.len) {
            ai += 1;
            var it = std.mem.splitScalar(u8, args[ai], ',');
            while (it.next()) |entry| {
                if (entry.len == 0) continue;
                // Format: name=idx or name=idx=sigHash[=effectHash=captureHash=staticSchemaHash]
                var parts = std.mem.splitScalar(u8, entry, '=');
                const name = parts.next() orelse return error.InvalidExportBinding;
                const idx_s = parts.next() orelse return error.InvalidExportBinding;
                if (name.len == 0 or idx_s.len == 0) return error.InvalidExportBinding;
                const sig_opt = parts.next() orelse "";
                const eff_opt = parts.next() orelse "";
                const cap_opt = parts.next() orelse "";
                const schema_opt = parts.next() orelse "";
                if (parts.next() != null) return error.InvalidExportBinding;
                const fn_idx = try std.fmt.parseInt(u32, idx_s, 10);
                if (fn_idx >= inst.mod.functions.len) return error.InvalidFunctionIndex;
                try export_bindings.append(allocator, .{ .name = name, .fn_idx = fn_idx });
                if (sig_opt.len > 0 or eff_opt.len > 0 or cap_opt.len > 0 or schema_opt.len > 0) {
                    try inst.registerFunctionContract(fn_idx, .{
                        .sig_hash = sig_opt,
                        .effect_hash = eff_opt,
                        .capture_layout_hash = cap_opt,
                        .static_schema_hash = schema_opt,
                    });
                }
            }
        }
    }

    for (init_indices.items) |ii| {
        if (ii < inst.mod.functions.len) {
            _ = inst.callFunction(inst.mod.functions[ii].function_id, &.{}, .{}, null);
        }
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"status\":\"ready\",\"target\":\"{s}\",\"functions\":{d},\"exports\":{d}}}\n",
        .{ platform.TARGET_NAME, inst.mod.functions.len, export_bindings.items.len },
    );
    try writeStdout(io, out.items);

    const stdin_file = std.Io.File.stdin();
    var line_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer line_buf.deinit(allocator);
    var read_chunk: [1024]u8 = undefined;
    var reader = stdin_file.reader(io, &read_chunk);

    while (try readNextLine(&reader, allocator, &line_buf)) {
        out.clearRetainingCapacity();
        const parsed = std.json.parseFromSlice(ServeReq, allocator, line_buf.items, .{ .ignore_unknown_fields = true }) catch |err| {
            try out.print(allocator, "{{\"ok\":false,\"error\":\"json-parse:{s}\"}}\n", .{@errorName(err)});
            try writeStdout(io, out.items);
            continue;
        };
        defer parsed.deinit();
        const req = parsed.value;

        if (std.mem.eql(u8, req.op, "shutdown")) {
            try out.appendSlice(allocator, "{\"ok\":true,\"status\":\"shutdown\"}\n");
            try writeStdout(io, out.items);
            break;
        }

        if (std.mem.eql(u8, req.op, "status")) {
            try out.print(
                allocator,
                "{{\"ok\":true,\"patches\":{d},\"rejections\":{d},\"rollbacks\":{d},\"reclaimed\":{d},\"gcMinor\":{d},\"gcRelocated\":{d},\"slots\":[",
                .{ inst.total_hot_patches, inst.total_hot_rejections, inst.total_hot_rollbacks, inst.total_patches_reclaimed, eng.rt.gc.stats.minor_collections, eng.rt.gc.stats.objects_relocated },
            );
            for (export_bindings.items, 0..) |ex, ei| {
                if (ei > 0) try out.append(allocator, ',');
                const sl = &inst.hot_slots[ex.fn_idx];
                try out.appendSlice(allocator, "{\"fn\":");
                try appendJsonEscaped(&out, allocator, ex.name);
                try out.print(
                    allocator,
                    ",\"idx\":{d},\"codeVersion\":{d},\"tier\":\"{s}\",\"historyDepth\":{d}}}",
                    .{ ex.fn_idx, sl.current.code_version, @tagName(sl.current.tier), sl.history.items.len },
                );
            }
            try out.appendSlice(allocator, "]}\n");
            try writeStdout(io, out.items);
            continue;
        }

        const is_known_fn_op = std.mem.eql(u8, req.op, "call") or
            std.mem.eql(u8, req.op, "patch_bc") or
            std.mem.eql(u8, req.op, "patch_native") or
            std.mem.eql(u8, req.op, "rollback");
        if (!is_known_fn_op) {
            try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"unknown-op\"}\n");
            try writeStdout(io, out.items);
            continue;
        }

        const target_idx = resolveTargetFnIdx(export_bindings.items, req, inst.mod.functions.len) orelse {
            try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"unknown-function\"}\n");
            try writeStdout(io, out.items);
            continue;
        };

        if (std.mem.eql(u8, req.op, "call")) {
            var call_args: std.ArrayListUnmanaged(engine.vm.TypedVal) = .empty;
            defer call_args.deinit(allocator);
            var arg_err = false;
            if (req.args) |raw_args| {
                for (raw_args) |tok| {
                    const tv = parseArgToken(inst, allocator, tok) catch {
                        try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"invalid-arg\"}\n");
                        try writeStdout(io, out.items);
                        arg_err = true;
                        break;
                    };
                    try call_args.append(allocator, tv);
                }
            }
            if (arg_err) continue;
            var str_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer str_buf.deinit(allocator);
            const res = inst.callFunction(inst.mod.functions[target_idx].function_id, call_args.items, .{}, &str_buf);
            const sl = &inst.hot_slots[target_idx];
            try out.print(
                allocator,
                "{{\"ok\":{s},\"status\":\"{s}\",\"tag\":{d},\"i32\":{d},\"f64Bits\":\"{x:0>16}\",\"bool\":{s},\"str\":",
                .{
                    if (res.status == .ok) "true" else "false",
                    @tagName(res.status),
                    @intFromEnum(res.value.tag),
                    res.value.asI32(),
                    res.value.payload,
                    if (res.value.payload != 0) "true" else "false",
                },
            );
            try appendJsonEscaped(&out, allocator, str_buf.items);
            try out.print(
                allocator,
                ",\"code\":\"{s}\",\"codeVersion\":{d},\"tier\":\"{s}\",\"gcMinor\":{d}}}\n",
                .{ res.code, sl.current.code_version, @tagName(sl.current.tier), eng.rt.gc.stats.minor_collections },
            );
            try writeStdout(io, out.items);
            continue;
        }

        if (std.mem.eql(u8, req.op, "patch_bc")) {
            const bc_path = req.bcPath orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"missing-bcPath\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const p_bytes = std.Io.Dir.cwd().readFileAlloc(io, bc_path, allocator, .limited(8 * 1024 * 1024)) catch {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"bc-read-failed\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            defer allocator.free(p_bytes);
            const p_idx = req.patchFnIdx orelse 0;
            const contract = buildPatchContract(req);
            const ver = req.codeVersion orelse (inst.hot_slots[target_idx].current.code_version + 1);
            inst.patchFunctionBytecode(target_idx, p_bytes, p_idx, contract, ver) catch |err| {
                try out.print(allocator, "{{\"ok\":false,\"error\":\"{s}\"}}\n", .{@errorName(err)});
                try writeStdout(io, out.items);
                continue;
            };
            const sl = &inst.hot_slots[target_idx];
            try out.print(
                allocator,
                "{{\"ok\":true,\"fnIdx\":{d},\"codeVersion\":{d},\"tier\":\"{s}\"}}\n",
                .{ target_idx, sl.current.code_version, @tagName(sl.current.tier) },
            );
            try writeStdout(io, out.items);
            continue;
        }

        if (std.mem.eql(u8, req.op, "patch_native")) {
            const dll_path = req.dllPath orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"missing-dllPath\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const sym_s = req.symbol orelse {
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"missing-symbol\"}\n");
                try writeStdout(io, out.items);
                continue;
            };
            const sym_z = try allocator.dupeZ(u8, sym_s);
            defer allocator.free(sym_z);
            const expected_sha = req.sha256 orelse "";
            const contract = buildPatchContract(req);
            const ver = req.codeVersion orelse (inst.hot_slots[target_idx].current.code_version + 1);
            inst.patchFunctionNative(target_idx, dll_path, expected_sha, sym_z, contract, ver, io) catch |err| {
                try out.print(allocator, "{{\"ok\":false,\"error\":\"{s}\"}}\n", .{@errorName(err)});
                try writeStdout(io, out.items);
                continue;
            };
            const sl = &inst.hot_slots[target_idx];
            try out.print(
                allocator,
                "{{\"ok\":true,\"fnIdx\":{d},\"codeVersion\":{d},\"tier\":\"{s}\"}}\n",
                .{ target_idx, sl.current.code_version, @tagName(sl.current.tier) },
            );
            try writeStdout(io, out.items);
            continue;
        }

        if (std.mem.eql(u8, req.op, "rollback")) {
            const restored_ver = inst.rollbackFunction(target_idx) catch |err| {
                try out.print(allocator, "{{\"ok\":false,\"error\":\"{s}\"}}\n", .{@errorName(err)});
                try writeStdout(io, out.items);
                continue;
            };
            const sl = &inst.hot_slots[target_idx];
            try out.print(
                allocator,
                "{{\"ok\":true,\"fnIdx\":{d},\"codeVersion\":{d},\"tier\":\"{s}\",\"reclaimed\":{d}}}\n",
                .{ target_idx, restored_ver, @tagName(sl.current.tier), inst.total_patches_reclaimed },
            );
            try writeStdout(io, out.items);
            continue;
        }

        try out.appendSlice(allocator, "{\"ok\":false,\"error\":\"unknown-op\"}\n");
        try writeStdout(io, out.items);
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len < 2 or std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "--info")) {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(allocator);
        try out.print(
            allocator,
            "{{\"runtime\":\"tsfg-runtime\",\"abiVersion\":{d},\"target\":\"{s}\",\"subsystems\":[\"r04-abi\",\"r05-vm\",\"r06-gen-gc\",\"r09-hot-reload\",\"r10-ecs-jobs\",\"r11-vulkan-gpu\",\"qpc-profiler\",\"live-serve\"]}}\n",
            .{ engine.ABI_VERSION, platform.TARGET_NAME },
        );
        try writeStdout(io, out.items);
        return;
    }

    if (std.mem.eql(u8, args[1], "--serve") and args.len >= 3) {
        try runServeMode(allocator, io, args);
        return;
    }

    if (std.mem.eql(u8, args[1], "--verify") and args.len >= 3) {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], allocator, .limited(8 * 1024 * 1024));
        defer allocator.free(bytes);
        var mod = engine.bytecode.verifyAndPredecode(allocator, bytes, null) catch |err| {
            std.debug.print("tsfg-runtime-verify-reject:{s}\n", .{@errorName(err)});
            std.process.exit(4);
        };
        defer mod.deinit();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(allocator);
        try out.print(allocator, "{{\"status\":\"verified\",\"functions\":{d},\"globals\":{d}}}\n", .{ mod.functions.len, mod.global_count });
        try writeStdout(io, out.items);
        return;
    }

    if (std.mem.eql(u8, args[1], "--run") and args.len >= 4) {
        const bc_bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], allocator, .limited(8 * 1024 * 1024));
        defer allocator.free(bc_bytes);
        const fn_idx = try std.fmt.parseInt(usize, args[3], 10);

        var frames: usize = 1;
        var profile = false;
        var init_indices: std.ArrayListUnmanaged(usize) = .empty;
        defer init_indices.deinit(allocator);
        var call_args: std.ArrayListUnmanaged(engine.vm.TypedVal) = .empty;
        defer call_args.deinit(allocator);

        const schema = "sha256:0000000000000000000000000000000000000000000000000000000000000000";
        const eng = try engine.TsfgEngine.create(allocator, 16 * 1024 * 1024, 65536, 4, schema);
        defer eng.destroy();

        const inst = try eng.loadBytecodeInstance(bc_bytes, null);

        var ai: usize = 4;
        while (ai < args.len) : (ai += 1) {
            if (std.mem.eql(u8, args[ai], "--profile-trace")) {
                profile = true;
            } else if (std.mem.eql(u8, args[ai], "--frames") and ai + 1 < args.len) {
                ai += 1;
                frames = try std.fmt.parseInt(usize, args[ai], 10);
            } else if (std.mem.eql(u8, args[ai], "--init-fns") and ai + 1 < args.len) {
                ai += 1;
                var it = std.mem.splitScalar(u8, args[ai], ',');
                while (it.next()) |tok| {
                    if (tok.len == 0) continue;
                    try init_indices.append(allocator, try std.fmt.parseInt(usize, tok, 10));
                }
            } else if (std.mem.eql(u8, args[ai], "--args") and ai + 1 < args.len) {
                ai += 1;
                var it = std.mem.splitScalar(u8, args[ai], ',');
                while (it.next()) |tok| {
                    if (tok.len == 0) continue;
                    try call_args.append(allocator, try parseArgToken(inst, allocator, tok));
                }
            }
        }
        eng.enableProfiling(profile);

        if (fn_idx >= inst.mod.functions.len) std.process.exit(5);
        for (init_indices.items) |ii| {
            if (ii < inst.mod.functions.len) {
                _ = inst.callFunction(inst.mod.functions[ii].function_id, &.{}, .{}, null);
            }
        }

        var last = engine.vm.ExecutionOutcome{ .status = .ok };
        var str_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer str_buf.deinit(allocator);
        for (0..frames) |_| {
            str_buf.clearRetainingCapacity();
            last = inst.callFunction(inst.mod.functions[fn_idx].function_id, call_args.items, .{}, &str_buf);
            if (last.status != .ok) break;
        }

        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(allocator);
        try out.print(
            allocator,
            "{{\"status\":\"{s}\",\"frames\":{d},\"i32\":{d},\"code\":\"{s}\",\"gcMinor\":{d},\"gcRelocated\":{d}",
            .{ @tagName(last.status), frames, last.value.asI32(), last.code, eng.rt.gc.stats.minor_collections, eng.rt.gc.stats.objects_relocated },
        );
        if (profile) {
            const tj = try eng.exportChromeTraceJsonAlloc(allocator);
            defer allocator.free(tj);
            try out.appendSlice(allocator, ",\"trace\":");
            try out.appendSlice(allocator, tj);
        }
        try out.appendSlice(allocator, "}\n");
        try writeStdout(io, out.items);
        return;
    }

    std.debug.print("tsfg-runtime-usage: --info | --verify <file.tbc> | --run <file.tbc> <fn_idx> | --serve <file.tbc>\n", .{});
    std.process.exit(2);
}
