// SPDX-License-Identifier: MIT
//! Native `check`, `run` (in-process Zig VM — zero `tsfg-vm.exe` spawn), `inspect`, and CLI `--args`
//! static type & bit-width range checker (`r05-arg-type-mismatch`).
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");
const fe_mod = @import("frontend-client.zig");
const core_mod = @import("core-ir-bridge.zig");
const inspector = @import("dap/vm-inspector.zig");
const pkg_mod = @import("pkg-manager.zig");
const optimize_tbc = @import("cmd-optimize-tbc.zig");

pub const ArgValidationResult = union(enum) {
    ok: [][]u8,
    reject: []u8,
};

const IntBounds = struct { lo: i128, hi: i128 };

fn intTypeBounds(name: []const u8) ?IntBounds {
    if (std.mem.eql(u8, name, "i8")) return .{ .lo = -128, .hi = 127 };
    if (std.mem.eql(u8, name, "i16")) return .{ .lo = -32768, .hi = 32767 };
    if (std.mem.eql(u8, name, "i32")) return .{ .lo = -2147483648, .hi = 2147483647 };
    if (std.mem.eql(u8, name, "i64") or std.mem.eql(u8, name, "isize")) {
        return .{ .lo = -9223372036854775808, .hi = 9223372036854775807 };
    }
    if (std.mem.eql(u8, name, "u8")) return .{ .lo = 0, .hi = 255 };
    if (std.mem.eql(u8, name, "u16")) return .{ .lo = 0, .hi = 65535 };
    if (std.mem.eql(u8, name, "u32")) return .{ .lo = 0, .hi = 4294967295 };
    if (std.mem.eql(u8, name, "u64") or std.mem.eql(u8, name, "usize")) {
        return .{ .lo = 0, .hi = 18446744073709551615 };
    }
    return null;
}

fn isFloatType(name: []const u8) bool {
    return std.mem.eql(u8, name, "f16") or std.mem.eql(u8, name, "f32") or std.mem.eql(u8, name, "f64");
}

fn isExplicitPrefix(name: []const u8) bool {
    return intTypeBounds(name) != null or isFloatType(name) or
        std.mem.eql(u8, name, "bool") or std.mem.eql(u8, name, "string");
}

fn normalizeTypeMember(raw: []const u8) []const u8 {
    const s = std.mem.trim(u8, raw, " \t");
    if (std.mem.eql(u8, s, "number")) return "f64";
    if (std.mem.eql(u8, s, "boolean")) return "bool";
    return s;
}

fn isIntegerLiteral(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '-') {
        if (s.len == 1) return false;
        i = 1;
    }
    while (i < s.len) : (i += 1) {
        if (s[i] < '0' or s[i] > '9') return false;
    }
    return true;
}

fn isFloatLiteral(s: []const u8) bool {
    if (s.len == 0) return false;
    if (std.mem.indexOfScalar(u8, s, '.') == null) return false;
    _ = std.fmt.parseFloat(f64, s) catch return false;
    return true;
}

/// Validate and normalize CLI `--args` against static parameter types (100% parity with `ts-driver.mjs`).
pub fn validateAndNormalizeCliArgs(
    allocator: std.mem.Allocator,
    raw_args: []const []const u8,
    param_types: ?[]const []const u8,
    entry_name: []const u8,
) !ArgValidationResult {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }

    const ptypes = param_types orelse {
        for (raw_args) |a| try out.append(allocator, try allocator.dupe(u8, a));
        return .{ .ok = try out.toOwnedSlice(allocator) };
    };

    for (raw_args, 0..) |tok, idx| {
        if (idx >= ptypes.len) {
            try out.append(allocator, try allocator.dupe(u8, tok));
            continue;
        }
        const expected = ptypes[idx];
        var members: std.ArrayList([]const u8) = .empty;
        defer members.deinit(allocator);
        var allow_any = false;
        var mit = std.mem.splitScalar(u8, expected, '|');
        while (mit.next()) |m| {
            const norm = normalizeTypeMember(m);
            if (norm.len == 0) continue;
            if (std.mem.eql(u8, norm, "unknown")) allow_any = true;
            try members.append(allocator, norm);
        }
        if (members.items.len == 0) allow_any = true;

        const hasMember = struct {
            fn check(list: []const []const u8, needle: []const u8) bool {
                for (list) |x| if (std.mem.eql(u8, x, needle)) return true;
                return false;
            }
        }.check;

        if (std.mem.indexOfScalar(u8, tok, ':')) |colon| {
            const prefix = tok[0..colon];
            if (colon > 0 and isExplicitPrefix(prefix)) {
                const val_s = tok[colon + 1 ..];
                if (intTypeBounds(prefix)) |b| {
                    if (!isIntegerLiteral(val_s)) {
                        for (out.items) |s| allocator.free(s);
                        out.deinit(allocator);
                        return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' has invalid {s} integer literal '{s}'", .{ idx, entry_name, prefix, tok }) };
                    }
                    const parsed_v = std.fmt.parseInt(i128, val_s, 10) catch {
                        for (out.items) |s| allocator.free(s);
                        out.deinit(allocator);
                        return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' value '{s}' out of range for {s}", .{ idx, entry_name, tok, prefix }) };
                    };
                    if (parsed_v < b.lo or parsed_v > b.hi) {
                        for (out.items) |s| allocator.free(s);
                        out.deinit(allocator);
                        return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' value '{s}' out of range for {s}", .{ idx, entry_name, tok, prefix }) };
                    }
                } else if (isFloatType(prefix)) {
                    const special = std.mem.eql(u8, val_s, "NaN") or std.mem.eql(u8, val_s, "Infinity") or std.mem.eql(u8, val_s, "-Infinity");
                    if (!special) {
                        const fv = std.fmt.parseFloat(f64, val_s) catch std.math.nan(f64);
                        if (!std.math.isFinite(fv)) {
                            for (out.items) |s| allocator.free(s);
                            out.deinit(allocator);
                            return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' has invalid {s} float literal '{s}'", .{ idx, entry_name, prefix, tok }) };
                        }
                    }
                } else if (std.mem.eql(u8, prefix, "bool")) {
                    if (!std.mem.eql(u8, val_s, "true") and !std.mem.eql(u8, val_s, "false")) {
                        for (out.items) |s| allocator.free(s);
                        out.deinit(allocator);
                        return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' has invalid bool literal '{s}'", .{ idx, entry_name, tok }) };
                    }
                }
                if (!allow_any and !hasMember(members.items, prefix)) {
                    for (out.items) |s| allocator.free(s);
                    out.deinit(allocator);
                    return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' has type '{s}' ({s}), expected '{s}'", .{ idx, entry_name, prefix, tok, expected }) };
                }
                try out.append(allocator, try allocator.dupe(u8, tok));
                continue;
            }
        }

        if (std.mem.eql(u8, tok, "true") or std.mem.eql(u8, tok, "false")) {
            if (!allow_any and !hasMember(members.items, "bool")) {
                for (out.items) |s| allocator.free(s);
                out.deinit(allocator);
                return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' has type 'bool' ({s}), expected '{s}'", .{ idx, entry_name, tok, expected }) };
            }
            try out.append(allocator, try allocator.dupe(u8, tok));
            continue;
        }
        if (std.mem.eql(u8, tok, "null")) {
            if (!allow_any and !hasMember(members.items, "null")) {
                for (out.items) |s| allocator.free(s);
                out.deinit(allocator);
                return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' is 'null', expected '{s}'", .{ idx, entry_name, expected }) };
            }
            try out.append(allocator, try allocator.dupe(u8, tok));
            continue;
        }
        if (std.mem.eql(u8, tok, "undefined")) {
            if (!allow_any and !hasMember(members.items, "undefined")) {
                for (out.items) |s| allocator.free(s);
                out.deinit(allocator);
                return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' is 'undefined', expected '{s}'", .{ idx, entry_name, expected }) };
            }
            try out.append(allocator, try allocator.dupe(u8, tok));
            continue;
        }
        if (isIntegerLiteral(tok)) {
            if (allow_any) {
                try out.append(allocator, try allocator.dupe(u8, tok));
                continue;
            }
            const iv = std.fmt.parseInt(i128, tok, 10) catch {
                for (out.items) |s| allocator.free(s);
                out.deinit(allocator);
                return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' integer '{s}' out of range", .{ idx, entry_name, tok }) };
            };
            var matched_int: ?[]const u8 = null;
            for (members.items) |m| {
                if (intTypeBounds(m) != null) {
                    matched_int = m;
                    break;
                }
            }
            if (matched_int) |ti| {
                const b = intTypeBounds(ti).?;
                if (iv < b.lo or iv > b.hi) {
                    for (out.items) |s| allocator.free(s);
                    out.deinit(allocator);
                    return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' integer '{s}' out of range for '{s}'", .{ idx, entry_name, tok, ti }) };
                }
                const normalized = if (std.mem.eql(u8, ti, "i32"))
                    try allocator.dupe(u8, tok)
                else
                    try allocator.print("{s}:{s}", .{ ti, tok });
                try out.append(allocator, normalized);
                continue;
            }
            var matched_flt: ?[]const u8 = null;
            for (members.items) |m| {
                if (isFloatType(m)) {
                    matched_flt = m;
                    break;
                }
            }
            if (matched_flt) |tf| {
                try out.append(allocator, try allocator.print("{s}:{s}", .{ tf, tok }));
                continue;
            }
            for (out.items) |s| allocator.free(s);
            out.deinit(allocator);
            return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' numeric literal '{s}' is not assignable to '{s}'", .{ idx, entry_name, tok, expected }) };
        }
        if (isFloatLiteral(tok)) {
            if (allow_any) {
                try out.append(allocator, try allocator.print("f64:{s}", .{tok}));
                continue;
            }
            var matched_flt: ?[]const u8 = null;
            for (members.items) |m| {
                if (isFloatType(m)) {
                    matched_flt = m;
                    break;
                }
            }
            if (matched_flt) |tf| {
                try out.append(allocator, try allocator.print("{s}:{s}", .{ tf, tok }));
                continue;
            }
            for (out.items) |s| allocator.free(s);
            out.deinit(allocator);
            return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' float literal '{s}' is not assignable to '{s}'", .{ idx, entry_name, tok, expected }) };
        }
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
        return .{ .reject = try allocator.print("r05-arg-type-mismatch: argument #{d} for '{s}' has unrecognized token '{s}' (expected '{s}')", .{ idx, entry_name, tok, expected }) };
    }

    return .{ .ok = try out.toOwnedSlice(allocator) };
}

pub const ParsedTmetaExports = struct {
    allocator: std.mem.Allocator,
    entry_fn_idx: ?usize = null,
    param_types: [][]u8 = &.{},
    init_fn_indices: []usize = &.{},

    pub fn deinit(self: *ParsedTmetaExports) void {
        for (self.param_types) |p| self.allocator.free(p);
        if (self.param_types.len > 0) self.allocator.free(self.param_types);
        if (self.init_fn_indices.len > 0) self.allocator.free(self.init_fn_indices);
        self.* = undefined;
    }
};

pub fn parseTmetaExports(allocator: std.mem.Allocator, tmeta_bytes: []const u8, entry: []const u8) !ParsedTmetaExports {
    var info = ParsedTmetaExports{ .allocator = allocator };
    if (tmeta_bytes.len == 0) return info;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, tmeta_bytes, .{}) catch return info;
    defer parsed.deinit();
    if (parsed.value != .object) return info;
    const obj = parsed.value.object;

    if (obj.get("initFnIndices")) |iv| {
        if (iv == .array) {
            var inits: std.ArrayList(usize) = .empty;
            for (iv.array.items) |item| {
                if (item == .integer and item.integer >= 0) {
                    try inits.append(allocator, @intCast(item.integer));
                }
            }
            info.init_fn_indices = try inits.toOwnedSlice(allocator);
        }
    }
    if (obj.get("exports")) |ev| {
        if (ev == .object) {
            if (ev.object.get(entry)) |exp| {
                if (exp == .object) {
                    if (exp.object.get("fnIdx")) |fi| {
                        if (fi == .integer and fi.integer >= 0) info.entry_fn_idx = @intCast(fi.integer);
                    }
                    if (exp.object.get("paramTypes")) |ptv| {
                        if (ptv == .array) {
                            var pts: std.ArrayList([]u8) = .empty;
                            for (ptv.array.items) |p| {
                                if (p == .string) try pts.append(allocator, try allocator.dupe(u8, p.string));
                            }
                            info.param_types = try pts.toOwnedSlice(allocator);
                        }
                    }
                }
            }
        }
    }
    return info;
}

pub fn runCheckCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.CheckOpts,
) !u8 {
    const abs_input = try ju.resolvePathAlloc(allocator, io, opts.ts_file);
    defer allocator.free(abs_input);
    if (!ju.fileExists(io, abs_input)) {
        const msg = try allocator.print("r01-d-input: file not found '{s}'\n", .{opts.ts_file});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }
    const t_total = std.Io.Timestamp.now(io, .awake);
    var deps_ctx = pkg_mod.discoverEnclosingProjectDeps(allocator, io, abs_input) catch return 2;
    defer if (deps_ctx) |*d| d.deinit();

    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();

    var res = try fe.compile(.{
        .project_root = if (deps_ctx) |*d| d.project_root else std.fs.path.dirname(abs_input),
        .root_file = abs_input,
        .package_dts = if (deps_ctx) |*d| d.virtual_files else &.{},
        .prefer_binary_hir = true,
        .emit_timings = opts.timings,
    });
    defer res.deinit();
    fe.closeInputAsync();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    if (!res.ok) {
        try out.appendSlice(allocator, "{\"status\":\"reject\",\"code\":");
        try ju.appendJsonString(&out, allocator, res.error_code);
        try out.appendSlice(allocator, ",\"message\":");
        try ju.appendJsonString(&out, allocator, res.error_message);
        try out.appendSlice(allocator, "}\n");
        try ju.writeStdout(io, out.items);
        try ju.writeStderr(io, res.error_message);
        try ju.writeStderr(io, "\n");
        return 2;
    }

    try out.appendSlice(allocator, "{\"status\":\"ok\",\"file\":");
    try ju.appendJsonString(&out, allocator, abs_input);
    try out.print(allocator, ",\"binaryHir\":{s},\"hirBytes\":{d}", .{
        if (res.is_binary_hir) "true" else "false",
        res.hir_payload.len,
    });
    if (opts.timings) {
        const timings = ju.StageTimingsNs{
            .frontend_snapshot_ns = res.frontend_snapshot_ns,
            .hir_core_ir_ns = res.hir_compile_ns,
            .total_ns = ju.elapsedNs(t_total, io),
        };
        try out.appendSlice(allocator, ",\"timingsMs\":");
        try timings.appendJson(&out, allocator);
    }
    try out.appendSlice(allocator, "}\n");
    try ju.writeStdout(io, out.items);
    return 0;
}

/// Execute verified `TSFGR05B` bytes directly in-process via imported `runtime/bytecode` + `runtime/vm`!
pub const InProcessRunOutcome = struct {
    exit_code: u8,
    result_json: []u8,
    status: rt.vm.OutcomeStatus,
    val_tag: rt.bytecode.ValTag,
    i32_val: i32,
    u32_val: u32,
    i64_val: i64,
    u64_val: u64,
    f32_bits: u32,
    f64_bits: u64,
    bool_val: bool,
    fuel_consumed: u64,
    instructions: u64,
};

pub const RunPgoOpts = struct {
    emit_profile: ?[]const u8 = null,
    pgo_profile: ?[]const u8 = null,
};

pub fn executeBytecodeInProcess(
    allocator: std.mem.Allocator,
    io: std.Io,
    tbc_bytes: []const u8,
    entry: []const u8,
    init_fn_indices_hint: []const usize,
    entry_fn_idx_hint: ?usize,
    raw_args: []const []const u8,
    param_types_opt: ?[]const []const u8,
    fuel: u64,
    unfused: bool,
    breakpoint_pc: ?u32,
    profile_trace_path: ?[]const u8,
    timings_opt: ?ju.StageTimingsNs,
) !InProcessRunOutcome {
    return executeBytecodeInProcessWithPgo(
        allocator,
        io,
        tbc_bytes,
        entry,
        init_fn_indices_hint,
        entry_fn_idx_hint,
        raw_args,
        param_types_opt,
        fuel,
        unfused,
        breakpoint_pc,
        profile_trace_path,
        timings_opt,
        .{},
    );
}

pub fn executeBytecodeInProcessWithPgo(
    allocator: std.mem.Allocator,
    io: std.Io,
    tbc_bytes: []const u8,
    entry: []const u8,
    init_fn_indices_hint: []const usize,
    entry_fn_idx_hint: ?usize,
    raw_args: []const []const u8,
    param_types_opt: ?[]const []const u8,
    fuel: u64,
    unfused: bool,
    breakpoint_pc: ?u32,
    profile_trace_path: ?[]const u8,
    timings_opt: ?ju.StageTimingsNs,
    pgo_opts: RunPgoOpts,
) !InProcessRunOutcome {
    var owned_opt_res: ?optimize_tbc.OptimizeResult = null;
    defer if (owned_opt_res) |*r| r.deinit();

    var exec_tbc_bytes = tbc_bytes;
    if (pgo_opts.pgo_profile) |pp| {
        const abs_pp = try ju.resolvePathAlloc(allocator, io, pp);
        defer allocator.free(abs_pp);
        const prof_bytes = ju.readFileAlloc(allocator, io, abs_pp, rt.vm.profiler_pgo.MAX_TPROF_BYTES) catch |err| {
            const msg = try allocator.print("r05-pgo-profile:{s}\n", .{@errorName(err)});
            defer allocator.free(msg);
            try ju.writeStderr(io, msg);
            return .{ .exit_code = 2, .result_json = try allocator.dupe(u8, ""), .status = .invalid_request, .val_tag = .@"undefined", .i32_val = 0, .u32_val = 0, .i64_val = 0, .u64_val = 0, .f32_bits = 0, .f64_bits = 0, .bool_val = false, .fuel_consumed = 0, .instructions = 0 };
        };
        defer allocator.free(prof_bytes);
        owned_opt_res = optimize_tbc.optimizeTbcBytes(allocator, tbc_bytes, prof_bytes, .{}) catch |err| {
            const msg = try allocator.print("r05-pgo-optimize:{s}\n", .{@errorName(err)});
            defer allocator.free(msg);
            try ju.writeStderr(io, msg);
            return .{ .exit_code = 2, .result_json = try allocator.dupe(u8, ""), .status = .invalid_request, .val_tag = .@"undefined", .i32_val = 0, .u32_val = 0, .i64_val = 0, .u64_val = 0, .f32_bits = 0, .f64_bits = 0, .bool_val = false, .fuel_consumed = 0, .instructions = 0 };
        };
        exec_tbc_bytes = owned_opt_res.?.bytes;
    }

    var mod = rt.bytecode.verifyAndPredecode(allocator, exec_tbc_bytes, null) catch |err| {
        const msg = try allocator.print("r05-verify-reject:{s}\n", .{@errorName(err)});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return .{
            .exit_code = 2,
            .result_json = try allocator.dupe(u8, ""),
            .status = .invalid_request,
            .val_tag = .@"undefined",
            .i32_val = 0,
            .u32_val = 0,
            .i64_val = 0,
            .u64_val = 0,
            .f32_bits = 0,
            .f64_bits = 0,
            .bool_val = false,
            .fuel_consumed = 0,
            .instructions = 0,
        };
    };
    defer mod.deinit();

    const fn_idx = entry_fn_idx_hint orelse resolveEntryFnIndex(&mod, entry) orelse {
        const msg = try allocator.print("r05-driver-entry: exported function '{s}' not found\n", .{entry});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return .{
            .exit_code = 2,
            .result_json = try allocator.dupe(u8, ""),
            .status = .invalid_request,
            .val_tag = .@"undefined",
            .i32_val = 0,
            .u32_val = 0,
            .i64_val = 0,
            .u64_val = 0,
            .f32_bits = 0,
            .f64_bits = 0,
            .bool_val = false,
            .fuel_consumed = 0,
            .instructions = 0,
        };
    };

    // Static CLI `--args` validation
    var norm_args: [][]u8 = &.{};
    defer {
        for (norm_args) |s| allocator.free(s);
        if (norm_args.len > 0) allocator.free(norm_args);
    }
    switch (try validateAndNormalizeCliArgs(allocator, raw_args, param_types_opt, entry)) {
        .ok => |list| norm_args = list,
        .reject => |err_msg| {
            defer allocator.free(err_msg);
            var rej: std.ArrayList(u8) = .empty;
            defer rej.deinit(allocator);
            try rej.appendSlice(allocator, "{\"status\":\"reject\",\"code\":\"r05-arg-type-mismatch\",\"message\":");
            try ju.appendJsonString(&rej, allocator, err_msg);
            try rej.appendSlice(allocator, "}\n");
            try ju.writeStdout(io, rej.items);
            try ju.writeStderr(io, err_msg);
            try ju.writeStderr(io, "\n");
            return .{
                .exit_code = 2,
                .result_json = try allocator.dupe(u8, ""),
                .status = .invalid_request,
                .val_tag = .@"undefined",
                .i32_val = 0,
                .u32_val = 0,
                .i64_val = 0,
                .u64_val = 0,
                .f32_bits = 0,
                .f64_bits = 0,
                .bool_val = false,
                .fuel_consumed = 0,
                .instructions = 0,
            };
        },
    }

    var init_fids: std.ArrayList([32]u8) = .empty;
    defer init_fids.deinit(allocator);
    if (init_fn_indices_hint.len > 0) {
        for (init_fn_indices_hint) |ii| {
            if (ii < mod.functions.len and ii != fn_idx) {
                try init_fids.append(allocator, mod.functions[ii].function_id);
            }
        }
    } else {
        for (mod.functions, 0..) |f, i| {
            if (i == fn_idx) continue;
            if (isNonEmptyModuleInit(&f)) {
                try init_fids.append(allocator, f.function_id);
            }
        }
    }

    const runtime = try rt.core_rt.R06Runtime.create(allocator, 32 * 1024 * 1024, 65536);
    defer runtime.destroy();
    if (profile_trace_path != null) runtime.trace.setEnabled(true);

    var call_args: std.ArrayList(rt.vm.TypedVal) = .empty;
    defer call_args.deinit(allocator);
    for (norm_args) |tok| {
        const tv = inspector.parseVmArgToken(runtime, tok) catch {
            const em = try allocator.print("r05-arg-type-mismatch: invalid runtime argument '{s}'\n", .{tok});
            defer allocator.free(em);
            try ju.writeStderr(io, em);
            return .{
                .exit_code = 2,
                .result_json = try allocator.dupe(u8, ""),
                .status = .invalid_request,
                .val_tag = .@"undefined",
                .i32_val = 0,
                .u32_val = 0,
                .i64_val = 0,
                .u64_val = 0,
                .f32_bits = 0,
                .f64_bits = 0,
                .bool_val = false,
                .fuel_consumed = 0,
                .instructions = 0,
            };
        };
        try call_args.append(allocator, tv);
    }

    var bp_arr = [_]rt.vm.DebugBreakpoint{.{ .pc = breakpoint_pc }};
    var debug_hook = rt.vm.DebugHook{
        .breakpoints = if (breakpoint_pc != null) &bp_arr else &.{},
        .step_all = false,
    };
    defer debug_hook.deinit(allocator);

    var pgo_profiler_opt: ?rt.vm.PgoProfiler = if (pgo_opts.emit_profile != null)
        try rt.vm.PgoProfiler.init(allocator, &mod)
    else
        null;
    defer if (pgo_profiler_opt) |*p| p.deinit();

    var str_buf: std.ArrayList(u8) = .empty;
    defer str_buf.deinit(allocator);
    const gc_before = runtime.gc.next_id;
    const res = rt.vm.eval_bytecode_with_inits(
        runtime,
        &mod,
        init_fids.items,
        mod.functions[fn_idx].function_id,
        call_args.items,
        &runtime.capabilities,
        .{
            .semantic_fuel = fuel,
            .physical_instructions = @max(@as(u64, 10_000_000), fuel *| 64),
            .use_superinstructions = !unfused,
            .debug_hook = if (breakpoint_pc != null) &debug_hook else null,
            .pgo_profiler = if (pgo_profiler_opt) |*p| p else null,
        },
        &str_buf,
    );
    const gc_allocs = runtime.gc.next_id - gc_before;

    var pgo_samples_written: u64 = 0;
    if (pgo_opts.emit_profile) |ep| {
        if (pgo_profiler_opt) |*p| {
            const tprof_bytes = try p.encodeAlloc(allocator);
            defer allocator.free(tprof_bytes);
            const abs_ep = try ju.resolvePathAlloc(allocator, io, ep);
            defer allocator.free(abs_ep);
            try ju.writeFileBytes(io, abs_ep, tprof_bytes);
            pgo_samples_written = p.total_samples;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"status\":\"{s}\",\"tag\":{d},\"i32\":{d},\"i64\":{d},\"i64Str\":\"{d}\",\"u32\":{d},\"u64\":{d},\"u64Str\":\"{d}\",\"f32Bits\":\"{x:0>8}\",\"f64Bits\":\"{x:0>16}\",\"bool\":{s},\"str\":",
        .{
            @tagName(res.status),
            @intFromEnum(res.value.tag),
            res.value.asI32(),
            res.value.asI64(),
            res.value.asI64(),
            res.value.asU32(),
            res.value.asU64(),
            res.value.asU64(),
            @as(u32, @truncate(res.value.payload)),
            res.value.payload,
            if (res.value.payload != 0) "true" else "false",
        },
    );
    try ju.appendJsonString(&out, allocator, str_buf.items);
    const ps = mod.predecode_stats;
    try out.print(
        allocator,
        ",\"code\":\"{s}\",\"fuelConsumed\":{d},\"instructions\":{d},\"sourceStart\":{d},\"sourceEnd\":{d},\"gcAllocCount\":{d},\"gcAllocDelta\":{d},\"gcMinorCollections\":{d},\"gcMajorCollections\":{d},\"gcLiveBytes\":{d},\"arenaUsedBytes\":{d},\"arenaPeakBytes\":{d},\"predecodeBytes\":{d},\"hotUnfusedBytes\":{d},\"hotFusedBytes\":{d},\"coldSideTableBytes\":{d},\"fusedSuperinstructions\":{d}",
        .{
            res.code,
            res.fuel_consumed,
            res.instructions_executed,
            res.source_start,
            res.source_end,
            gc_allocs,
            res.gc_alloc_delta,
            runtime.gc.stats.minor_collections,
            runtime.gc.stats.major_collections,
            runtime.gc.stats.live_bytes,
            runtime.activeArena().usedBytes(),
            runtime.activeArena().peakBytes(),
            ps.total_predecode_bytes,
            ps.hot_unfused_bytes,
            ps.hot_fused_bytes,
            ps.cold_side_table_bytes,
            ps.superinstructions_fused,
        },
    );

    if (res.status != .ok) {
        if (mod.lookupDebugLoc(res.fail_fn_idx, res.fail_pc)) |dloc| {
            try out.appendSlice(allocator, ",\"trapFile\":");
            try ju.appendJsonString(&out, allocator, dloc.file);
            try out.print(allocator, ",\"trapLine\":{d},\"trapColumn\":{d}", .{ dloc.line, dloc.column });
        }
    }
    if (pgo_opts.emit_profile != null) {
        try out.print(allocator, ",\"pgoProfileSamples\":{d}", .{pgo_samples_written});
    }

    if (breakpoint_pc != null) {
        try out.appendSlice(allocator, ",\"debugPauses\":[");
        for (debug_hook.events.items, 0..) |ev, ei| {
            if (ei > 0) try out.append(allocator, ',');
            try out.print(
                allocator,
                "{{\"fnIdx\":{d},\"pc\":{d},\"sourceStart\":{d},\"sourceEnd\":{d},\"depth\":{d},\"locals\":[",
                .{ ev.fn_idx, ev.pc, ev.source_start, ev.source_end, ev.call_depth },
            );
            for (0..ev.local_count) |li| {
                if (li > 0) try out.append(allocator, ',');
                const loc = ev.locals[li];
                try out.print(allocator, "{{\"reg\":{d},\"tag\":{d},\"i32\":{d}}}", .{ loc.reg, @intFromEnum(loc.tag), loc.i32_val });
            }
            try out.appendSlice(allocator, "]}");
        }
        try out.append(allocator, ']');
    }

    if (profile_trace_path) |tp| {
        const trace_json = try runtime.trace.toChromeTraceJsonAlloc(allocator);
        defer allocator.free(trace_json);
        const abs_tp = try ju.resolvePathAlloc(allocator, io, tp);
        defer allocator.free(abs_tp);
        try ju.writeFileBytes(io, abs_tp, trace_json);
        try out.appendSlice(allocator, ",\"trace\":");
        try out.appendSlice(allocator, trace_json);
    }

    if (timings_opt) |tm| {
        try out.appendSlice(allocator, ",\"timingsMs\":");
        try tm.appendJson(&out, allocator);
    }
    try out.appendSlice(allocator, "}\n");

    return .{
        .exit_code = if (res.status == .ok) 0 else 2,
        .result_json = try out.toOwnedSlice(allocator),
        .status = res.status,
        .val_tag = res.value.tag,
        .i32_val = res.value.asI32(),
        .u32_val = res.value.asU32(),
        .i64_val = res.value.asI64(),
        .u64_val = res.value.asU64(),
        .f32_bits = @truncate(res.value.payload),
        .f64_bits = res.value.payload,
        .bool_val = res.value.payload != 0,
        .fuel_consumed = res.fuel_consumed,
        .instructions = res.instructions_executed,
    };
}

pub fn resolveEntryFnIndex(mod: *const rt.bytecode.VerifiedModule, entry: []const u8) ?usize {
    if (std.fmt.parseInt(usize, entry, 10)) |num| {
        return if (num < mod.functions.len) num else null;
    } else |_| {}
    for (mod.functions, 0..) |f, i| {
        if (f.is_exported and f.name.len > 0 and std.mem.eql(u8, f.name, entry)) return i;
    }
    for (mod.functions, 0..) |f, i| {
        if (f.name.len > 0 and std.mem.eql(u8, f.name, entry)) return i;
    }
    return null;
}

pub fn isNonEmptyModuleInit(f: *const rt.bytecode.VerifiedFunction) bool {
    const is_init_name = std.mem.eql(u8, f.name, "$moduleInit") or std.mem.endsWith(u8, f.name, "::$moduleInit");
    if (!is_init_name) return false;
    const ops = f.unfused_ops;
    if (ops.len == 2 and ops[0].op == @intFromEnum(rt.bytecode.Op.fuel) and ops[1].op == @intFromEnum(rt.bytecode.Op.ret)) {
        return false;
    }
    if (ops.len == 3 and ops[0].op == @intFromEnum(rt.bytecode.Op.fuel) and
        ops[1].op == @intFromEnum(rt.bytecode.Op.const_undef) and ops[2].op == @intFromEnum(rt.bytecode.Op.ret))
    {
        return false;
    }
    return true;
}

pub fn runRunCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.RunOpts,
) !u8 {
    return runRunCommandImpl(allocator, io, sdk, opts, false);
}

pub fn runRunCommandCli(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.RunOpts,
) !u8 {
    return runRunCommandImpl(allocator, io, sdk, opts, true);
}

fn runRunCommandImpl(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.RunOpts,
    fast_process_exit: bool,
) !u8 {
    const abs_input = try ju.resolvePathAlloc(allocator, io, opts.input_file);
    defer allocator.free(abs_input);
    if (!ju.fileExists(io, abs_input)) {
        const msg = try allocator.print("r01-d-input: file not found '{s}'\n", .{opts.input_file});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }

    const fuel = opts.fuel orelse 100_000;
    const run_pgo_opts = RunPgoOpts{
        .emit_profile = opts.emit_profile,
        .pgo_profile = opts.pgo_profile,
    };
    if (std.mem.endsWith(u8, abs_input, ".tbc")) {
        const bytes = try ju.readFileAlloc(allocator, io, abs_input, 8 * 1024 * 1024);
        defer allocator.free(bytes);
        if (opts.emit_opt_goals) |gp| {
            var vmod = rt.bytecode.verifyAndPredecode(allocator, bytes, null) catch return 2;
            defer vmod.deinit();
            const gjson = try rt.bytecode.predecode.emitVmOptGoalsJsonAlloc(allocator, &vmod);
            defer allocator.free(gjson);
            if (std.mem.eql(u8, gp, "-")) {
                try ju.writeStdout(io, gjson);
            } else {
                const abs_gp = try ju.resolvePathAlloc(allocator, io, gp);
                defer allocator.free(abs_gp);
                try ju.writeFileBytes(io, abs_gp, gjson);
            }
        }
        if (opts.hybrid_aot) {
            const schema = "sha256:0000000000000000000000000000000000000000000000000000000000000000";
            const eng = try rt.TsfgEngine.create(allocator, 32 * 1024 * 1024, 65536, 4, schema);
            defer eng.destroy();
            if (opts.profile_trace != null) eng.enableProfiling(true);

            const inst = eng.loadBytecodeInstance(bytes, null) catch return 2;
            const fn_idx = resolveEntryFnIndex(inst.mod, opts.entry) orelse {
                const em = try allocator.print("r01-d-entry: function '{s}' not found\n", .{opts.entry});
                defer allocator.free(em);
                try ju.writeStderr(io, em);
                return 2;
            };

            var base_mod_opt: ?rt.bytecode.VerifiedModule = null;
            defer if (base_mod_opt) |*bm| bm.deinit();
            var matched: u32 = 0;
            var changed: u32 = 0;
            if (opts.hybrid_base) |bp| {
                const abs_bp = try ju.resolvePathAlloc(allocator, io, bp);
                defer allocator.free(abs_bp);
                const base_bytes = try ju.readFileAlloc(allocator, io, abs_bp, 8 * 1024 * 1024);
                defer allocator.free(base_bytes);
                base_mod_opt = rt.bytecode.verifyAndPredecode(allocator, base_bytes, null) catch return 2;
                const bm = &base_mod_opt.?;
                for (0..inst.mod.functions.len) |fi| {
                    const h_new = rt.cross_tier.computeFnSemanticHash(inst.mod, @intCast(fi));
                    const f = &inst.mod.functions[fi];
                    const is_match = if (bm.findFunctionByName(f.name)) |bi|
                        rt.cross_tier.computeFnSemanticHash(bm, bi) == h_new
                    else if (fi < bm.functions.len)
                        rt.cross_tier.computeFnSemanticHash(bm, @intCast(fi)) == h_new
                    else
                        false;
                    if (is_match) matched += 1 else changed += 1;
                }
            } else {
                changed = @intCast(inst.mod.functions.len);
            }

            var tmeta_hashes_opt: ?[]rt.r04_protocols.TmetaFunctionHash = null;
            defer if (tmeta_hashes_opt) |th| rt.hot_reload.cross_tier.freeTmetaFunctionHashes(allocator, th);
            if (opts.hybrid_tmeta) |tp| {
                const abs_tp = try ju.resolvePathAlloc(allocator, io, tp);
                defer allocator.free(abs_tp);
                const tm_bytes = try ju.readFileAlloc(allocator, io, abs_tp, 8 * 1024 * 1024);
                defer allocator.free(tm_bytes);
                tmeta_hashes_opt = rt.hot_reload.cross_tier.parseTmetaFunctionHashesAlloc(allocator, tm_bytes) catch null;
            } else if (opts.hybrid_lib) |lp| {
                const abs_lp = try ju.resolvePathAlloc(allocator, io, lp);
                defer allocator.free(abs_lp);
                const probes = [_][]const u8{ abs_lp, abs_input };
                for (probes) |probe_src| {
                    const cand_path = try rt.hot_reload.cross_tier.deriveSiblingTmetaPathAlloc(allocator, probe_src);
                    defer allocator.free(cand_path);
                    if (!ju.fileExists(io, cand_path)) continue;
                    const tm_bytes = try ju.readFileAlloc(allocator, io, cand_path, 8 * 1024 * 1024);
                    defer allocator.free(tm_bytes);
                    tmeta_hashes_opt = rt.hot_reload.cross_tier.parseTmetaFunctionHashesAlloc(allocator, tm_bytes) catch null;
                    break;
                }
            }

            var hybrid_lib_handle: ?*anyopaque = null;
            defer if (hybrid_lib_handle) |lh| rt.tsfg_engine_unload_module(eng, lh);
            var aot_candidates: std.ArrayList(rt.HybridAotFnCandidate) = .empty;
            defer aot_candidates.deinit(allocator);
            if (opts.hybrid_lib) |lp| {
                const abs_lp = try ju.resolvePathAlloc(allocator, io, lp);
                defer allocator.free(abs_lp);
                const abs_lp_z = try allocator.alloc(u8, abs_lp.len + 1);
                defer allocator.free(abs_lp_z);
                @memcpy(abs_lp_z[0..abs_lp.len], abs_lp);
                abs_lp_z[abs_lp.len] = 0;
                hybrid_lib_handle = rt.tsfg_engine_load_hot_library_ex(eng, @ptrCast(abs_lp_z.ptr), 0) orelse {
                    const em = try allocator.print("r09-hybrid-load: failed to load --hybrid-lib '{s}'\n", .{lp});
                    defer allocator.free(em);
                    try ju.writeStderr(io, em);
                    return 2;
                };
                try rt.collectHybridAotCandidatesFromModule(
                    allocator,
                    &aot_candidates,
                    hybrid_lib_handle.?,
                    if (base_mod_opt) |*bm| bm else null,
                );
            }

            var hybrid_report: rt.HybridBindReport = .{};
            if (aot_candidates.items.len > 0 or hybrid_lib_handle != null) {
                hybrid_report = eng.bindHybridPatchBySemanticHash(
                    inst.mod,
                    inst,
                    aot_candidates.items,
                    tmeta_hashes_opt,
                    null,
                    inst.mod.code_version,
                ) catch |err| {
                    if (err == error.HybridTmetaRequiredForNativeLib) {
                        const em = try allocator.print("r09-hybrid-tmeta-required: --hybrid-lib '{s}' exports HIR-domain fnSemanticHash metadata; pass --hybrid-tmeta <file.tmeta> or place a sibling <stem>.tmeta beside the library or bytecode\n", .{opts.hybrid_lib orelse ""});
                        defer allocator.free(em);
                        try ju.writeStderr(io, em);
                        return 2;
                    }
                    return err;
                };
            } else {
                hybrid_report.vm_routed = @intCast(inst.mod.functions.len);
            }

            var call_args: std.ArrayList(rt.vm.TypedVal) = .empty;
            defer call_args.deinit(allocator);
            for (opts.args) |tok| {
                const tv = inspector.parseVmArgToken(eng.rt, tok) catch {
                    const em = try allocator.print("r05-arg-type-mismatch: invalid runtime argument '{s}'\n", .{tok});
                    defer allocator.free(em);
                    try ju.writeStderr(io, em);
                    return 2;
                };
                try call_args.append(allocator, tv);
            }

            const run_limits = rt.vm.RequestLimits{
                .semantic_fuel = fuel,
                .physical_instructions = @max(@as(u64, 10_000_000), fuel *| 64),
                .use_superinstructions = !opts.unfused,
            };
            for (inst.mod.functions, 0..) |f, i| {
                if (i == fn_idx) continue;
                if (isNonEmptyModuleInit(&f)) {
                    _ = inst.callFunction(f.function_id, &.{}, run_limits, null);
                }
            }
            var str_buf: std.ArrayList(u8) = .empty;
            defer str_buf.deinit(allocator);
            const res = inst.callFunction(inst.mod.functions[fn_idx].function_id, call_args.items, run_limits, &str_buf);

            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(allocator);
            try out.print(
                allocator,
                "{{\"status\":\"{s}\",\"tag\":{d},\"i32\":{d},\"i64\":{d},\"i64Str\":\"{d}\",\"u32\":{d},\"u64\":{d},\"u64Str\":\"{d}\",\"f32Bits\":\"{x:0>8}\",\"f64Bits\":\"{x:0>16}\",\"bool\":{s},\"str\":",
                .{
                    @tagName(res.status),
                    @intFromEnum(res.value.tag),
                    res.value.asI32(),
                    res.value.asI64(),
                    res.value.asI64(),
                    res.value.asU32(),
                    res.value.asU64(),
                    res.value.asU64(),
                    @as(u32, @truncate(res.value.payload)),
                    res.value.payload,
                    if (res.value.payload != 0) "true" else "false",
                },
            );
            try ju.appendJsonString(&out, allocator, str_buf.items);
            try out.print(
                allocator,
                ",\"code\":\"{s}\",\"fuelConsumed\":{d},\"instructions\":{d},\"gcMinorCollections\":{d},\"gcMajorCollections\":{d},\"hybridAot\":true,\"aotKept\":{d},\"vmRouted\":{d},\"unboxedCount\":{d},\"hashMatched\":{d},\"hashChanged\":{d},\"tmetaFunctionHashes\":{d}}}\n",
                .{
                    res.code,
                    res.fuel_consumed,
                    res.instructions_executed,
                    eng.rt.gc.stats.minor_collections,
                    eng.rt.gc.stats.major_collections,
                    hybrid_report.aot_kept,
                    hybrid_report.vm_routed,
                    hybrid_report.unboxed_count,
                    matched,
                    changed,
                    if (tmeta_hashes_opt) |th| th.len else 0,
                },
            );
            try ju.writeStdout(io, out.items);
            return if (res.status == .ok) 0 else 2;
        }
        const exec = try executeBytecodeInProcessWithPgo(
            allocator,
            io,
            bytes,
            opts.entry,
            &.{},
            null,
            opts.args,
            null,
            fuel,
            opts.unfused,
            opts.breakpoint_pc,
            opts.profile_trace,
            null,
            run_pgo_opts,
        );
        defer allocator.free(exec.result_json);
        if (exec.result_json.len > 0) try ju.writeStdout(io, exec.result_json);
        return exec.exit_code;
    }

    const t_total = std.Io.Timestamp.now(io, .awake);
    var deps_ctx = pkg_mod.discoverEnclosingProjectDeps(allocator, io, abs_input) catch return 2;
    defer if (deps_ctx) |*d| d.deinit();

    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer if (!fast_process_exit) fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer if (!fast_process_exit) bridge.deinit();

    // Pipeline: spawn `tsfg-frontend --serve-native` and write the TSFGIPC1 request FIRST (zero
    // Windows Loader Lock contention), then load `tsfg_core_ir.dll` + create `TsfgCoreIrContext`
    // synchronously while the Go frontend boots and compiles in its own process!
    var pending = try fe.beginCompile(.{
        .project_root = if (deps_ctx) |*d| d.project_root else std.fs.path.dirname(abs_input),
        .root_file = abs_input,
        .package_dts = if (deps_ctx) |*d| d.virtual_files else &.{},
        .prefer_binary_hir = true,
        .emit_timings = opts.timings,
    });
    errdefer pending.deinit(allocator);
    if (pending.in_flight) {
        bridge.preload();
    }
    var fe_res = try fe.finishCompile(&pending);
    defer fe_res.deinit();
    fe.closeInputAsync();

    if (!fe_res.ok) {
        try ju.writeStderr(io, fe_res.error_message);
        try ju.writeStderr(io, "\n");
        return 2;
    }

    const t_bc = std.Io.Timestamp.now(io, .awake);
    var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
        .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA | core_mod.EmitFlags.RELEASE_O2,
        .bytecode_version = 3,
    });
    defer core_out.deinit();
    const bc_ns = ju.elapsedNs(t_bc, io);

    if (core_out.status != 0 or core_out.bytecode.len == 0) {
        try ju.writeStderr(io, if (core_out.error_utf8.len > 0) core_out.error_utf8 else "r05-core-ir-reject: bytecode emission failed");
        try ju.writeStderr(io, "\n");
        return 2;
    }

    if (opts.emit_opt_goals) |gp| {
        var vmod = rt.bytecode.verifyAndPredecode(allocator, core_out.bytecode, null) catch return 2;
        defer vmod.deinit();
        const gjson = try rt.bytecode.predecode.emitVmOptGoalsJsonAlloc(allocator, &vmod);
        defer allocator.free(gjson);
        if (std.mem.eql(u8, gp, "-")) {
            try ju.writeStdout(io, gjson);
        } else {
            const abs_gp = try ju.resolvePathAlloc(allocator, io, gp);
            defer allocator.free(abs_gp);
            try ju.writeFileBytes(io, abs_gp, gjson);
        }
    }
    var meta = try parseTmetaExports(allocator, core_out.tmeta, opts.entry);
    defer meta.deinit();

    const ptypes_slice: ?[]const []const u8 = if (meta.param_types.len > 0) meta.param_types else null;
    const timings_opt: ?ju.StageTimingsNs = if (opts.timings) .{
        .frontend_snapshot_ns = fe_res.frontend_snapshot_ns,
        .hir_core_ir_ns = fe_res.hir_compile_ns,
        .bytecode_emit_ns = bc_ns,
        .total_ns = ju.elapsedNs(t_total, io),
    } else null;

    const exec = try executeBytecodeInProcessWithPgo(
        allocator,
        io,
        core_out.bytecode,
        opts.entry,
        meta.init_fn_indices,
        meta.entry_fn_idx,
        opts.args,
        ptypes_slice,
        fuel,
        opts.unfused,
        opts.breakpoint_pc,
        opts.profile_trace,
        timings_opt,
        run_pgo_opts,
    );
    defer allocator.free(exec.result_json);
    if (exec.result_json.len > 0) try ju.writeStdout(io, exec.result_json);
    if (fast_process_exit) {
        // Stdout is flushed and frontend stdin is already closed for clean EOF exit; exit directly
        // so the OS reclaims the 51 MB Core IR DLL mapping without blocking on C++ global dtors.
        std.process.exit(exec.exit_code);
    }
    return exec.exit_code;
}

pub fn runInspectCommand(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8) !u8 {
    if (!ju.fileExists(io, file_path)) {
        const msg = try allocator.print("r01-d-input: file not found '{s}'\n", .{file_path});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }
    const bytes = try ju.readFileAlloc(allocator, io, file_path, 16 * 1024 * 1024);
    defer allocator.free(bytes);

    if (std.mem.endsWith(u8, file_path, ".tbc")) {
        const json = inspector.inspectTbcToJsonAlloc(allocator, bytes) catch |err| {
            const msg = try allocator.print("r12-inspect-tbc: {s}\n", .{@errorName(err)});
            defer allocator.free(msg);
            try ju.writeStderr(io, msg);
            return 2;
        };
        defer allocator.free(json);
        try ju.writeStdout(io, json);
        try ju.writeStdout(io, "\n");
        return 0;
    }
    if (std.mem.endsWith(u8, file_path, ".tmeta")) {
        rt.r04_protocols.validateTmetaEnvelope(allocator, bytes, null) catch |err| {
            const msg = try allocator.print("r12-inspect-tmeta: {s}\n", .{@errorName(err)});
            defer allocator.free(msg);
            try ju.writeStderr(io, msg);
            return 2;
        };
        const env = try std.json.parseFromSlice(rt.r04_identity.RawEnvelope, allocator, std.mem.trimEnd(u8, bytes, "\r\n"), .{});
        defer env.deinit();
        try ju.writeStdout(io, env.value.payload);
        try ju.writeStdout(io, "\n");
        return 0;
    }
    if (std.mem.endsWith(u8, file_path, ".tsfgabi")) {
        var verified = rt.r04_abi.validateAbiEnvelope(allocator, bytes) catch |err| {
            const msg = try allocator.print("r12-inspect-abi: {s}\n", .{@errorName(err)});
            defer allocator.free(msg);
            try ju.writeStderr(io, msg);
            return 2;
        };
        defer verified.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try out.appendSlice(allocator, "{\"abiHash\":");
        try ju.appendJsonString(&out, allocator, verified.payload.abiHash);
        try out.appendSlice(allocator, ",\"target\":");
        try ju.appendJsonString(&out, allocator, verified.payload.target.target);
        try out.appendSlice(allocator, ",\"functions\":[");
        for (verified.payload.functions, 0..) |f, i| {
            if (i > 0) try out.append(allocator, ',');
            try ju.appendJsonString(&out, allocator, f.name);
        }
        try out.appendSlice(allocator, "],\"types\":[");
        for (verified.payload.types, 0..) |t, i| {
            if (i > 0) try out.append(allocator, ',');
            try out.appendSlice(allocator, "{\"name\":");
            try ju.appendJsonString(&out, allocator, t.name);
            try out.print(allocator, ",\"size\":{d},\"align\":{d}}}", .{ t.byteSize, t.@"align" });
        }
        try out.appendSlice(allocator, "]}\n");
        try ju.writeStdout(io, out.items);
        return 0;
    }
    if (std.mem.endsWith(u8, file_path, ".tpkg")) {
        const pkg = @import("pkg-manager.zig");
        const json = pkg.inspectTpkgAlloc(allocator, bytes, null, null) catch |err| {
            const msg = try allocator.print("r12-inspect-tpkg: {s}\n", .{@errorName(err)});
            defer allocator.free(msg);
            try ju.writeStderr(io, msg);
            return 2;
        };
        defer allocator.free(json);
        try ju.writeStdout(io, json);
        try ju.writeStdout(io, "\n");
        return 0;
    }
    if (std.mem.endsWith(u8, file_path, ".d.ts")) {
        const abs = try ju.resolvePathAlloc(allocator, io, file_path);
        defer allocator.free(abs);
        var line_count: usize = 1;
        for (bytes) |b| if (b == '\n') {
            line_count += 1;
        };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try out.appendSlice(allocator, "{\"kind\":\"d.ts\",\"path\":");
        try ju.appendJsonString(&out, allocator, abs);
        try out.print(allocator, ",\"bytes\":{d},\"lines\":{d}}}\n", .{ bytes.len, line_count });
        try ju.writeStdout(io, out.items);
        return 0;
    }

    const msg = try allocator.print("tsfgc inspect: unsupported extension for '{s}'\n", .{file_path});
    defer allocator.free(msg);
    try ju.writeStderr(io, msg);
    return 2;
}
