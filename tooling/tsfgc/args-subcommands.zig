// SPDX-License-Identifier: MIT
//! Subcommand argument parsers extracted from `args.zig` for `aot`, `pkg`, `bench`,
//! `trace`, `inspect`, `watch`/`service`, `bindgen`, and `audit`.
const std = @import("std");
const args = @import("args.zig");
const aot_profile = @import("aot-profile.zig");

const Command = args.Command;

pub fn parseAot(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and args.isHelpFlag(raw_args[1])) return .{ .help = .{ .text = args.subcommandHelp("aot"), .exit_code = 0 } };
    if (raw_args.len < 2 or std.mem.startsWith(u8, raw_args[1], "-")) {
        return .{ .usage_error = "tsfgc aot usage: .ts file path required" };
    }
    var opts = args.AotOpts{ .ts_file = raw_args[1] };
    var explicit_profile = false;
    var explicit_web_threading = false;
    var i: usize = 2;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--target") or std.mem.startsWith(u8, a, "--target=")) {
            const raw_target: []const u8 = if (std.mem.startsWith(u8, a, "--target="))
                a[9..]
            else switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            const norm_target = args.normalizeTargetName(raw_target) orelse {
                return .{ .usage_error = try arena.print("tsfgc aot usage: invalid --target '{s}' (expected windows-x86_64-msvc, linux-x86_64-gnu, linux-aarch64-gnu, linux-aarch64-musl, ohos-arm64, macos-arm64, android-arm64, ios-arm64, ios-arm64-sim, or wasm32-web)", .{raw_target}) };
            };
            opts.target = norm_target;
        } else if (std.mem.eql(u8, a, "--web-threading") or std.mem.startsWith(u8, a, "--web-threading=")) {
            const raw_wt: []const u8 = if (std.mem.startsWith(u8, a, "--web-threading="))
                a[16..]
            else switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            if (!args.isValidWebThreading(raw_wt)) {
                return .{ .usage_error = try arena.print("tsfgc aot usage: invalid --web-threading '{s}' (expected auto, single, or shared)", .{raw_wt}) };
            }
            opts.web_threading = raw_wt;
            explicit_web_threading = true;
        } else if (std.mem.eql(u8, a, "--entry")) {
            switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.entry = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--entries")) {
            switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.entries = try args.splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--mode") or std.mem.startsWith(u8, a, "--mode=")) {
            const raw_mode: []const u8 = if (std.mem.startsWith(u8, a, "--mode="))
                a[7..]
            else switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            if (!args.isValidAotModeToken(raw_mode)) {
                return .{ .usage_error = try arena.print("tsfgc aot usage: invalid --mode '{s}' (expected exe, dll, so, dylib, hot-dll, hot-so, hot-dylib, wasm, hot-wasm, obj, or static-obj)", .{raw_mode}) };
            }
            opts.mode = raw_mode;
        } else if (std.mem.eql(u8, a, "--static-module") or std.mem.startsWith(u8, a, "--static-module=")) {
            const raw_slug: []const u8 = if (std.mem.startsWith(u8, a, "--static-module="))
                a[16..]
            else switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            if (!args.isValidExplicitStaticSlug(raw_slug)) {
                return .{ .usage_error = try arena.print("tsfgc aot usage: invalid --static-module '{s}' (expected C identifier [A-Za-z_][A-Za-z0-9_]*, not all underscores)", .{raw_slug}) };
            }
            opts.static_module = raw_slug;
        } else if (std.mem.eql(u8, a, "--emit") or std.mem.startsWith(u8, a, "--emit=")) {
            const raw_emit: []const u8 = if (std.mem.startsWith(u8, a, "--emit="))
                a[7..]
            else switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            switch (try args.parseEmitSpec(arena, "aot", raw_emit)) {
                .ok => |sp| {
                    opts.emit_targets = sp.targets;
                    opts.emit_tbc = sp.emit_tbc;
                    if (sp.aot_mode) |m| opts.mode = m;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--out")) {
            switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.out_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--profile") or std.mem.eql(u8, a, "--aot-profile") or
            std.mem.startsWith(u8, a, "--profile=") or std.mem.startsWith(u8, a, "--aot-profile="))
        {
            const raw_prof: []const u8 = if (std.mem.startsWith(u8, a, "--profile="))
                a["--profile=".len..]
            else if (std.mem.startsWith(u8, a, "--aot-profile="))
                a["--aot-profile=".len..]
            else switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            _ = aot_profile.parseProfile(raw_prof) catch {
                return .{ .usage_error = try arena.print("tsfgc aot usage: invalid --profile '{s}' (expected dev-hotreload, release-patchable, release-lto, debug, release, or lto)", .{raw_prof}) };
            };
            opts.profile = raw_prof;
            opts.profile_explicit = true;
            explicit_profile = true;
        } else if (std.mem.eql(u8, a, "--isa")) {
            switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.isa = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--fast-dev")) {
            opts.fast_dev = true;
        } else if (std.mem.eql(u8, a, "--emit-only-fn-ids")) {
            switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.emit_only_fn_ids = try args.splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--emit-only-fn-ids=")) {
            opts.emit_only_fn_ids = try args.splitCommaAlloc(arena, a[19..]);
        } else if (std.mem.eql(u8, a, "--timings")) {
            opts.timings = true;
        } else if (std.mem.eql(u8, a, "--report")) {
            switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.report_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--emit-opt-goals")) {
            switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.emit_opt_goals = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--emit-opt-goals=")) {
            opts.emit_opt_goals = a[17..];
        } else if (std.mem.eql(u8, a, "--gpu-targets") or std.mem.startsWith(u8, a, "--gpu-targets=")) {
            const raw_gt: []const u8 = if (std.mem.startsWith(u8, a, "--gpu-targets="))
                a[14..]
            else switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            opts.gpu_targets = raw_gt;
        } else if (std.mem.eql(u8, a, "--args")) {
            switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.args = try args.splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--fuel")) {
            switch (try args.requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.fuel = std.fmt.parseInt(u64, v, 10) catch {
                        return .{ .usage_error = try arena.print("tsfgc aot usage: invalid --fuel value '{s}'", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--run")) {
            opts.run = true;
        } else if (args.isHelpFlag(a)) {
            return .{ .help = .{ .text = args.subcommandHelp("aot"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc aot usage: unknown option '{s}'", .{a}) };
        }
    }
    if (explicit_web_threading and !std.mem.eql(u8, opts.target, "wasm32-web")) {
        return .{ .usage_error = "tsfgc aot usage: --web-threading is only valid for --target wasm32-web" };
    }
    if (opts.static_module != null and !std.mem.eql(u8, opts.mode, "static-obj")) {
        return .{ .usage_error = "tsfgc aot usage: --static-module is only valid with --mode static-obj" };
    }
    if (opts.run and std.mem.eql(u8, opts.mode, "static-obj")) {
        return .{ .usage_error = "tsfgc aot usage: --run is not supported for --mode static-obj" };
    }
    if (opts.run and (std.mem.eql(u8, opts.target, "wasm32-web") or args.isIosTarget(opts.target) or std.mem.eql(u8, opts.target, "android-arm64") or std.mem.eql(u8, opts.target, "ohos-arm64"))) {
        return .{ .usage_error = try arena.print("tsfgc aot usage: --run is not supported for --target {s}", .{opts.target}) };
    }
    if (args.isIosTarget(opts.target) and !args.isModeAllowedForTarget(opts.target, opts.mode)) {
        return .{ .usage_error = try arena.print(
            "tsfgc aot: App Store compliance violation: --target '{s}' forbids --mode '{s}' (only --mode static-obj or obj is permitted on iOS; use static AOT + .tbc/.tpak)",
            .{ opts.target, opts.mode },
        ) };
    }
    if (opts.fast_dev) {
        if (explicit_profile) {
            const parsed_prof = aot_profile.parseProfile(opts.profile) catch {
                return .{ .usage_error = try arena.print("tsfgc aot usage: invalid --profile '{s}'", .{opts.profile}) };
            };
            if (parsed_prof != .dev_hotreload) {
                return .{ .usage_error = try arena.print("tsfgc aot: --fast-dev cannot be combined with --profile {s}", .{opts.profile}) };
            }
        } else {
            opts.profile = "debug";
        }
    }
    return .{ .aot = opts };
}

pub fn parsePkg(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and args.isHelpFlag(raw_args[1])) return .{ .help = .{ .text = args.subcommandHelp("pkg"), .exit_code = 0 } };
    var opts = args.PkgOpts{};
    var idx: usize = 1;
    if (idx < raw_args.len and !std.mem.startsWith(u8, raw_args[idx], "-")) {
        const act = raw_args[idx];
        if (std.mem.eql(u8, act, "build")) {
            opts.action = .build;
            idx += 1;
        } else if (std.mem.eql(u8, act, "pack")) {
            opts.action = .pack;
            idx += 1;
        } else if (std.mem.eql(u8, act, "verify")) {
            opts.action = .verify;
            idx += 1;
        } else if (std.mem.eql(u8, act, "info")) {
            opts.action = .info;
            idx += 1;
        } else {
            opts.target = act;
            idx += 1;
        }
    }
    if (idx < raw_args.len and !std.mem.startsWith(u8, raw_args[idx], "-")) {
        opts.target = raw_args[idx];
        idx += 1;
    }
    var i = idx;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--out")) {
            switch (try args.requireVal(arena, "pkg", raw_args, i)) {
                .val => |v| {
                    opts.out_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--target") or std.mem.startsWith(u8, a, "--target=")) {
            const raw_target: []const u8 = if (std.mem.startsWith(u8, a, "--target="))
                a[9..]
            else switch (try args.requireVal(arena, "pkg", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            const norm_target = args.normalizeTargetName(raw_target) orelse {
                return .{ .usage_error = try arena.print("tsfgc pkg usage: invalid --target '{s}' (expected windows-x86_64-msvc, linux-x86_64-gnu, linux-aarch64-gnu, linux-aarch64-musl, ohos-arm64, macos-arm64, android-arm64, ios-arm64, ios-arm64-sim, or wasm32-web)", .{raw_target}) };
            };
            opts.build_target = norm_target;
        } else if (std.mem.eql(u8, a, "--abi-hash")) {
            switch (try args.requireVal(arena, "pkg", raw_args, i)) {
                .val => |v| {
                    opts.abi_hash = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--contract-set-id")) {
            switch (try args.requireVal(arena, "pkg", raw_args, i)) {
                .val => |v| {
                    opts.contract_set_id = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--clean")) {
            opts.clean = true;
        } else if (args.isHelpFlag(a)) {
            return .{ .help = .{ .text = args.subcommandHelp("pkg"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc pkg usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .pkg = opts };
}

pub fn parseBench(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and args.isHelpFlag(raw_args[1])) return .{ .help = .{ .text = args.subcommandHelp("bench"), .exit_code = 0 } };
    var opts = args.BenchOpts{};
    var start_idx: usize = 1;
    if (raw_args.len >= 2 and !std.mem.startsWith(u8, raw_args[1], "-")) {
        opts.filter = raw_args[1];
        start_idx = 2;
    }
    var i: usize = start_idx;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            opts.json = true;
        } else if (std.mem.eql(u8, a, "--compiler-incremental")) {
            opts.compiler_incremental = true;
        } else if (std.mem.eql(u8, a, "--report")) {
            switch (try args.requireVal(arena, "bench", raw_args, i)) {
                .val => |v| {
                    opts.report_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--iters")) {
            switch (try args.requireVal(arena, "bench", raw_args, i)) {
                .val => |v| {
                    const n = std.fmt.parseInt(usize, v, 10) catch 0;
                    if (n < 1) return .{ .usage_error = try arena.print("tsfgc bench usage: invalid --iters value '{s}' (expected positive integer)", .{v}) };
                    opts.iters = n;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--warmup")) {
            switch (try args.requireVal(arena, "bench", raw_args, i)) {
                .val => |v| {
                    opts.warmup = std.fmt.parseInt(usize, v, 10) catch {
                        return .{ .usage_error = try arena.print("tsfgc bench usage: invalid --warmup value '{s}' (expected non-negative integer)", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (args.isHelpFlag(a)) {
            return .{ .help = .{ .text = args.subcommandHelp("bench"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc bench usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .bench = opts };
}

pub fn parseTrace(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and args.isHelpFlag(raw_args[1])) return .{ .help = .{ .text = args.subcommandHelp("trace"), .exit_code = 0 } };
    if (raw_args.len < 2 or std.mem.startsWith(u8, raw_args[1], "-")) {
        return .{ .usage_error = "tsfgc trace usage: .ts entry file path required" };
    }
    var tier: []const u8 = "vm";
    var entry: []const u8 = "main";
    var args_list: []const []const u8 = &.{};
    var fuel: ?u64 = null;
    var out_path: ?[]const u8 = null;
    var trace_perfetto: ?[]const u8 = null;
    var include_gpu = false;

    var i: usize = 2;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--tier")) {
            switch (try args.requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    if (!std.mem.eql(u8, v, "vm") and !std.mem.eql(u8, v, "aot")) {
                        return .{ .usage_error = try arena.print("tsfgc trace usage: invalid --tier '{s}' (expected 'vm' or 'aot')", .{v}) };
                    }
                    tier = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--entry")) {
            switch (try args.requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    entry = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--args")) {
            switch (try args.requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    args_list = try args.splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--fuel")) {
            switch (try args.requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    fuel = std.fmt.parseInt(u64, v, 10) catch {
                        return .{ .usage_error = try arena.print("tsfgc trace usage: invalid --fuel value '{s}'", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--out")) {
            switch (try args.requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    out_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--trace-perfetto")) {
            switch (try args.requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    trace_perfetto = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--trace-perfetto=")) {
            const v = a["--trace-perfetto=".len..];
            if (v.len == 0) return .{ .usage_error = "tsfgc trace usage: option '--trace-perfetto' requires a value" };
            trace_perfetto = v;
        } else if (std.mem.eql(u8, a, "--gpu")) {
            include_gpu = true;
        } else if (args.isHelpFlag(a)) {
            return .{ .help = .{ .text = args.subcommandHelp("trace"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc trace usage: unknown option '{s}'", .{a}) };
        }
    }
    if (out_path == null and trace_perfetto == null) {
        return .{ .usage_error = "tsfgc trace usage: --out <trace.json> or --trace-perfetto <out.json> is required" };
    }
    return .{ .trace = .{
        .ts_file = raw_args[1],
        .tier = tier,
        .entry = entry,
        .args = args_list,
        .fuel = fuel,
        .out_path = out_path,
        .trace_perfetto = trace_perfetto,
        .include_gpu = include_gpu,
    } };
}

pub fn parseReplayDiff(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and args.isHelpFlag(raw_args[1])) {
        return .{ .help = .{ .text = args.subcommandHelp("replay-diff"), .exit_code = 0 } };
    }
    var trace_a: ?[]const u8 = null;
    var trace_b: ?[]const u8 = null;
    var json = false;
    var i: usize = 1;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (args.isHelpFlag(a)) {
            return .{ .help = .{ .text = args.subcommandHelp("replay-diff"), .exit_code = 0 } };
        } else if (std.mem.startsWith(u8, a, "-")) {
            return .{ .usage_error = try arena.print("tsfgc replay-diff usage: unknown option '{s}'", .{a}) };
        } else if (trace_a == null) {
            trace_a = a;
        } else if (trace_b == null) {
            trace_b = a;
        } else {
            return .{ .usage_error = try arena.print("tsfgc replay-diff usage: unexpected argument '{s}'", .{a}) };
        }
    }
    const fa = trace_a orelse return .{ .usage_error = "tsfgc replay-diff usage: <traceA> <traceB> required" };
    const fb = trace_b orelse return .{ .usage_error = "tsfgc replay-diff usage: <traceB> required" };
    return .{ .replay_diff = .{ .trace_a = fa, .trace_b = fb, .json = json } };
}

pub fn parseInspect(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and args.isHelpFlag(raw_args[1])) return .{ .help = .{ .text = args.subcommandHelp("inspect"), .exit_code = 0 } };
    if (raw_args.len < 2 or std.mem.startsWith(u8, raw_args[1], "-")) {
        return .{ .usage_error = "tsfgc inspect usage: artifact file path required" };
    }
    if (raw_args.len > 2) {
        return .{ .usage_error = try arena.print("tsfgc inspect usage: unexpected argument '{s}'", .{raw_args[2]}) };
    }
    return .{ .inspect = raw_args[1] };
}

pub fn parseWatch(arena: std.mem.Allocator, raw_args: []const []const u8, is_watch_alias: bool) !Command {
    const cmd_name = if (is_watch_alias) "watch" else "service";
    var opts = args.WatchOpts{ .tier = if (is_watch_alias) "three_phase" else "bytecode" };
    var start_idx: usize = 1;
    if (raw_args.len >= 2 and args.isHelpFlag(raw_args[1])) {
        return .{ .help = .{ .text = args.subcommandHelp(cmd_name), .exit_code = 0 } };
    }
    if (is_watch_alias and raw_args.len >= 2 and !std.mem.startsWith(u8, raw_args[1], "-")) {
        opts.watch_file = raw_args[1];
        start_idx = 2;
    }
    var i: usize = start_idx;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--watch")) {
            switch (try args.requireVal(arena, cmd_name, raw_args, i)) {
                .val => |v| {
                    opts.watch_file = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--tier")) {
            switch (try args.requireVal(arena, cmd_name, raw_args, i)) {
                .val => |v| {
                    opts.tier = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--tweak-file")) {
            switch (try args.requireVal(arena, cmd_name, raw_args, i)) {
                .val => |v| {
                    opts.tweak_file = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--tmeta")) {
            switch (try args.requireVal(arena, cmd_name, raw_args, i)) {
                .val => |v| {
                    opts.tmeta_file = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--fast-link")) {
            opts.fast_link = true;
        } else if (std.mem.eql(u8, a, "--timings")) {
            opts.timings = true;
        } else if (std.mem.eql(u8, a, "--debounce-ms")) {
            switch (try args.requireVal(arena, cmd_name, raw_args, i)) {
                .val => |v| {
                    opts.debounce_ms = std.fmt.parseInt(u64, v, 10) catch {
                        return .{ .usage_error = try arena.print("tsfgc {s} usage: invalid --debounce-ms '{s}' (expected non-negative integer)", .{ cmd_name, v }) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--migrate-schema")) {
            opts.allow_schema_migration = true;
        } else if (args.isHelpFlag(a)) {
            return .{ .help = .{ .text = args.subcommandHelp(cmd_name), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc {s} usage: unknown option '{s}'", .{ cmd_name, a }) };
        }
    }
    return .{ .service = opts };
}

pub fn parseBindgen(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and args.isHelpFlag(raw_args[1])) {
        return .{ .help = .{ .text = args.subcommandHelp("bindgen"), .exit_code = 0 } };
    }
    var lang: ?[]const u8 = null;
    var input_path: ?[]const u8 = null;
    var extra_inputs: std.ArrayList([]const u8) = .empty;
    var output_path: ?[]const u8 = null;
    var namespace: ?[]const u8 = null;
    var prefix: ?[]const u8 = null;
    var class_name: ?[]const u8 = null;
    var exports = false;
    var exports_class: ?[]const u8 = null;
    var exports_prefix: ?[]const u8 = null;
    var compartment = false;

    var i: usize = 1;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--lang")) {
            switch (try args.requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    if (!std.mem.eql(u8, v, "c") and !std.mem.eql(u8, v, "cpp") and
                        !std.mem.eql(u8, v, "zig") and !std.mem.eql(u8, v, "rust"))
                    {
                        return .{ .usage_error = try arena.print("tsfgc bindgen usage: invalid --lang '{s}' (expected 'c', 'cpp', 'zig', or 'rust')", .{v}) };
                    }
                    lang = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--input")) {
            switch (try args.requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    if (input_path == null) {
                        input_path = v;
                    } else {
                        try extra_inputs.append(arena, v);
                    }
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--output") or std.mem.eql(u8, a, "--out")) {
            switch (try args.requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    output_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--namespace")) {
            switch (try args.requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    namespace = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--prefix")) {
            switch (try args.requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    prefix = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--class")) {
            switch (try args.requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    class_name = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--exports")) {
            exports = true;
        } else if (std.mem.eql(u8, a, "--compartment")) {
            compartment = true;
        } else if (std.mem.eql(u8, a, "--exports-class")) {
            switch (try args.requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    exports = true;
                    exports_class = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--exports-prefix")) {
            switch (try args.requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    exports = true;
                    exports_prefix = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (args.isHelpFlag(a)) {
            return .{ .help = .{ .text = args.subcommandHelp("bindgen"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc bindgen usage: unknown option '{s}'", .{a}) };
        }
    }

    const final_lang = lang orelse return .{ .usage_error = "tsfgc bindgen usage: --lang <c|cpp|zig|rust> is required" };
    const final_input = input_path orelse return .{ .usage_error = "tsfgc bindgen usage: --input <host.d.ts|host.ts|spec.tmeta|spec.tsfgabi> is required" };
    const final_output = output_path orelse return .{ .usage_error = "tsfgc bindgen usage: --output <out> is required" };
    return .{ .bindgen = .{
        .lang = final_lang,
        .input_path = final_input,
        .extra_inputs = try extra_inputs.toOwnedSlice(arena),
        .output_path = final_output,
        .namespace = namespace,
        .prefix = prefix,
        .class_name = class_name,
        .exports = exports,
        .exports_class = exports_class,
        .exports_prefix = exports_prefix,
        .compartment = compartment,
    } };
}

pub fn parseAudit(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    var opts = args.AuditOpts{};
    var i: usize = 1;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--sdk")) {
            switch (try args.requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.sdk_dir = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--aot-toolchain")) {
            switch (try args.requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.aot_toolchain_dir = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--repo")) {
            switch (try args.requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.repo_dir = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--binaries")) {
            switch (try args.requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.binaries = try args.splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--out-sbom")) {
            switch (try args.requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.out_sbom = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--max-glibc")) {
            switch (try args.requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.max_glibc = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--require-16kb-align")) {
            opts.require_16kb_align = true;
        } else if (std.mem.eql(u8, a, "--expect-macho-platform") or std.mem.startsWith(u8, a, "--expect-macho-platform=")) {
            const raw_plat: []const u8 = if (std.mem.startsWith(u8, a, "--expect-macho-platform="))
                a[24..]
            else switch (try args.requireVal(arena, "audit", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            if (!std.mem.eql(u8, raw_plat, "macos") and
                !std.mem.eql(u8, raw_plat, "ios") and
                !std.mem.eql(u8, raw_plat, "ios-sim") and
                !std.mem.eql(u8, raw_plat, "iossimulator"))
            {
                return .{ .usage_error = try arena.print("tsfgc audit usage: invalid --expect-macho-platform '{s}' (expected macos, ios, or ios-sim)", .{raw_plat}) };
            }
            opts.expect_macho_platform = raw_plat;
        } else if (std.mem.eql(u8, a, "--skip-isa")) {
            opts.skip_isa = true;
        } else if (args.isHelpFlag(a)) {
            return .{ .help = .{ .text = args.subcommandHelp("audit"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc audit usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .audit = opts };
}

pub fn parseOptimizeTbc(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and args.isHelpFlag(raw_args[1])) {
        return .{ .help = .{ .text = args.subcommandHelp("optimize-tbc"), .exit_code = 0 } };
    }
    var input_tbc: ?[]const u8 = null;
    var profile_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var allow_stale = false;
    var min_hot_count: u64 = 4;
    var no_inline = false;
    var no_macros = false;
    var no_reg_compact = false;
    var json = false;

    var i: usize = 1;
    if (i < raw_args.len and !std.mem.startsWith(u8, raw_args[i], "-")) {
        input_tbc = raw_args[i];
        i += 1;
    }
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--input")) {
            switch (try args.requireVal(arena, "optimize-tbc", raw_args, i)) {
                .val => |v| {
                    input_tbc = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--profile") or std.mem.eql(u8, a, "--pgo-profile")) {
            switch (try args.requireVal(arena, "optimize-tbc", raw_args, i)) {
                .val => |v| {
                    profile_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--profile=")) {
            profile_path = a[10..];
        } else if (std.mem.startsWith(u8, a, "--pgo-profile=")) {
            profile_path = a[14..];
        } else if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--out") or std.mem.eql(u8, a, "--output")) {
            switch (try args.requireVal(arena, "optimize-tbc", raw_args, i)) {
                .val => |v| {
                    out_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--out=")) {
            out_path = a[6..];
        } else if (std.mem.eql(u8, a, "--allow-stale-profile")) {
            allow_stale = true;
        } else if (std.mem.eql(u8, a, "--min-hot-count")) {
            switch (try args.requireVal(arena, "optimize-tbc", raw_args, i)) {
                .val => |v| {
                    min_hot_count = std.fmt.parseInt(u64, v, 10) catch {
                        return .{ .usage_error = try arena.print("tsfgc optimize-tbc usage: invalid --min-hot-count '{s}'", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--no-inline")) {
            no_inline = true;
        } else if (std.mem.eql(u8, a, "--no-macros")) {
            no_macros = true;
        } else if (std.mem.eql(u8, a, "--no-reg-compact")) {
            no_reg_compact = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (args.isHelpFlag(a)) {
            return .{ .help = .{ .text = args.subcommandHelp("optimize-tbc"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc optimize-tbc usage: unknown option '{s}'", .{a}) };
        }
    }

    const final_in = input_tbc orelse return .{ .usage_error = "tsfgc optimize-tbc usage: input .tbc file path required" };
    const final_prof = profile_path orelse return .{ .usage_error = "tsfgc optimize-tbc usage: --profile <in.tprof> is required" };
    const final_out = out_path orelse return .{ .usage_error = "tsfgc optimize-tbc usage: -o / --out <out.tbc> is required" };
    return .{ .optimize_tbc = .{
        .input_tbc = final_in,
        .profile_path = final_prof,
        .out_path = final_out,
        .allow_stale_profile = allow_stale,
        .min_hot_count = min_hot_count,
        .no_inline = no_inline,
        .no_macros = no_macros,
        .no_reg_compact = no_reg_compact,
        .json = json,
    } };
}

pub fn parseTest(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and args.isHelpFlag(raw_args[1])) {
        return .{ .help = .{ .text = args.subcommandHelp("test"), .exit_code = 0 } };
    }
    var opts = args.TestOpts{};
    var i: usize = 1;
    if (i < raw_args.len and !std.mem.startsWith(u8, raw_args[i], "-")) {
        opts.path = raw_args[i];
        i += 1;
    }
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--dual-tier")) {
            opts.dual_tier = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            opts.json = true;
        } else if (std.mem.eql(u8, a, "--filter")) {
            switch (try args.requireVal(arena, "test", raw_args, i)) {
                .val => |v| {
                    opts.filter = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--filter=")) {
            opts.filter = a["--filter=".len..];
        } else if (std.mem.eql(u8, a, "--seed")) {
            switch (try args.requireVal(arena, "test", raw_args, i)) {
                .val => |v| {
                    opts.seed = std.fmt.parseInt(u64, v, 0) catch {
                        return .{ .usage_error = try arena.print("tsfgc test usage: invalid --seed '{s}'", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--seed=")) {
            const v = a["--seed=".len..];
            opts.seed = std.fmt.parseInt(u64, v, 0) catch {
                return .{ .usage_error = try arena.print("tsfgc test usage: invalid --seed '{s}'", .{v}) };
            };
        } else if (std.mem.eql(u8, a, "--runs") or std.mem.eql(u8, a, "--fuzz-runs")) {
            switch (try args.requireVal(arena, "test", raw_args, i)) {
                .val => |v| {
                    const n = std.fmt.parseInt(u32, v, 10) catch 0;
                    if (n == 0) return .{ .usage_error = try arena.print("tsfgc test usage: invalid {s} '{s}' (expected positive integer)", .{ a, v }) };
                    opts.runs = n;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--runs=") or std.mem.startsWith(u8, a, "--fuzz-runs=")) {
            const eq_pos = std.mem.indexOfScalar(u8, a, '=').?;
            const v = a[eq_pos + 1 ..];
            const n = std.fmt.parseInt(u32, v, 10) catch 0;
            if (n == 0) return .{ .usage_error = try arena.print("tsfgc test usage: invalid {s} '{s}' (expected positive integer)", .{ a[0..eq_pos], v }) };
            opts.runs = n;
        } else if (args.isHelpFlag(a)) {
            return .{ .help = .{ .text = args.subcommandHelp("test"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc test usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .@"test" = opts };
}
