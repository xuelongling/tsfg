// SPDX-License-Identifier: MIT
//! Shared JSON formatting, 5-stage compile telemetry, SHA-256/base64, and Zig 0.16 I/O utilities.
const std = @import("std");

pub fn writeAllFile(io: std.Io, file: std.Io.File, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    var buf: [4096]u8 = undefined;
    var writer = file.writerStreaming(io, &buf);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

pub fn writeStdout(io: std.Io, bytes: []const u8) !void {
    try writeAllFile(io, std.Io.File.stdout(), bytes);
}

pub fn writeStderr(io: std.Io, bytes: []const u8) !void {
    try writeAllFile(io, std.Io.File.stderr(), bytes);
}

pub fn readFileAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8, max_bytes: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_bytes));
}

pub fn writeFileBytes(io: std.Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            std.Io.Dir.cwd().createDirPath(io, parent) catch {};
        }
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

pub fn writeFileBytesExecutable(io: std.Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            std.Io.Dir.cwd().createDirPath(io, parent) catch {};
        }
    }
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .permissions = .executable_file });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
    file.setPermissions(io, .executable_file) catch {};
}

pub fn fileExists(io: std.Io, path: []const u8) bool {
    if (path.len == 0) return false;
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

pub fn dirExists(io: std.Io, path: []const u8) bool {
    if (path.len == 0) return false;
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

pub fn appendJsonString(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0c => try out.appendSlice(allocator, "\\f"),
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

pub fn appendJsonPath(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, p: []const u8) !void {
    try appendJsonString(out, allocator, p);
}

pub fn sha256HexAlloc(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(data);
    var raw: [32]u8 = undefined;
    h.final(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    return allocator.dupe(u8, &hex);
}

pub fn sha256PrefixedAlloc(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(data);
    var raw: [32]u8 = undefined;
    h.final(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    return std.fmt.allocPrint(allocator, "sha256:{s}", .{hex});
}

pub fn base64EncodeAlloc(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const encoder = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, encoder.calcSize(bytes.len));
    _ = encoder.encode(out, bytes);
    return out;
}

pub fn base64DecodeAlloc(allocator: std.mem.Allocator, b64: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const size = try decoder.calcSizeForSlice(b64);
    const out = try allocator.alloc(u8, size);
    errdefer allocator.free(out);
    try decoder.decode(out, b64);
    return out;
}

pub const StageTimingsNs = struct {
    frontend_snapshot_ns: u64 = 0,
    hir_core_ir_ns: u64 = 0,
    bytecode_emit_ns: u64 = 0,
    mlir_llvm_codegen_ns: u64 = 0,
    lld_link_ns: u64 = 0,
    total_ns: u64 = 0,

    pub fn effectiveTotalNs(self: StageTimingsNs) u64 {
        if (self.total_ns > 0) return self.total_ns;
        return self.frontend_snapshot_ns +|
            self.hir_core_ir_ns +|
            self.bytecode_emit_ns +|
            self.mlir_llvm_codegen_ns +|
            self.lld_link_ns;
    }

    pub fn nsToMs2(ns: u64) f64 {
        const ms = @as(f64, @floatFromInt(ns)) / 1_000_000.0;
        return @round(ms * 100.0) / 100.0;
    }

    pub fn appendJson(self: StageTimingsNs, out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator) !void {
        try out.print(
            allocator,
            "{{\"frontendSnapshot\":{d:.2},\"hirCoreIr\":{d:.2},\"bytecodeEmit\":{d:.2},\"mlirLlvmCodegen\":{d:.2},\"lldLink\":{d:.2},\"total\":{d:.2}}}",
            .{
                nsToMs2(self.frontend_snapshot_ns),
                nsToMs2(self.hir_core_ir_ns),
                nsToMs2(self.bytecode_emit_ns),
                nsToMs2(self.mlir_llvm_codegen_ns),
                nsToMs2(self.lld_link_ns),
                nsToMs2(self.effectiveTotalNs()),
            },
        );
    }
};

pub fn elapsedNs(start: std.Io.Timestamp, io: std.Io) u64 {
    const ns = start.untilNow(io, .awake).toNanoseconds();
    return if (ns > 0) @intCast(ns) else 0;
}

/// Convert backslashes to POSIX forward slashes for virtual/JSON paths.
pub fn toPosixPathAlloc(allocator: std.mem.Allocator, p: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, p);
    for (out) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    return out;
}

/// Normalize a disk or virtual `.ts` file path into `/src/<name>.ts` when not already under `/src/`.
pub fn normalizeVirtualTsPathAlloc(allocator: std.mem.Allocator, file_path: []const u8) ![]u8 {
    if (file_path.len == 0) return allocator.dupe(u8, "/src/main.ts");
    const norm = try toPosixPathAlloc(allocator, file_path);
    defer allocator.free(norm);
    if (std.mem.startsWith(u8, norm, "/src/") and std.mem.endsWith(u8, norm, ".ts")) {
        return allocator.dupe(u8, norm);
    }
    const base_raw = std.fs.path.basename(norm);
    var clean: std.ArrayListUnmanaged(u8) = .empty;
    defer clean.deinit(allocator);
    for (base_raw) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '.' or c == '_' or c == '-';
        try clean.append(allocator, if (ok) c else '_');
    }
    if (clean.items.len == 0) try clean.appendSlice(allocator, "main.ts");
    if (std.mem.endsWith(u8, clean.items, ".ts")) {
        return std.fmt.allocPrint(allocator, "/src/{s}", .{clean.items});
    }
    return std.fmt.allocPrint(allocator, "/src/{s}.ts", .{clean.items});
}

/// Resolve a path against the current working directory if relative.
pub fn resolvePathAlloc(allocator: std.mem.Allocator, io: std.Io, raw_path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(raw_path)) {
        return std.fs.path.resolve(allocator, &.{raw_path});
    }
    const cwd_z = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd_z);
    return std.fs.path.resolve(allocator, &.{ cwd_z, raw_path });
}

/// Run a child process with optional stdin payload and return exit code + stdout/stderr.
pub const ChildCapture = struct {
    exit_code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *ChildCapture, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.* = undefined;
    }
};

pub fn runProcessCapture(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    stdin_data: ?[]const u8,
    cwd: ?[]const u8,
) !ChildCapture {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd) |d| .{ .path = d } else .inherit,
        .stdin = if (stdin_data != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = false,
    });
    errdefer child.kill(io);

    if (stdin_data) |data| {
        if (child.stdin) |*sin| {
            try sin.writeStreamingAll(io, data);
            sin.close(io);
            child.stdin = null;
        }
    }

    var multi_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(allocator, io, multi_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    const max_stream: usize = 64 * 1024 * 1024;
    while (mr.fill(4096, .none)) |_| {
        if (mr.reader(0).buffered().len > max_stream or mr.reader(1).buffered().len > max_stream) {
            child.kill(io);
            return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try mr.checkAnyError();

    const term = try child.wait(io);
    const stdout_slice = try mr.toOwnedSlice(0);
    errdefer allocator.free(stdout_slice);
    const stderr_slice = try mr.toOwnedSlice(1);
    errdefer allocator.free(stderr_slice);

    const code: u8 = switch (term) {
        .exited => |c| c,
        .signal => 128,
        .stopped => 128,
        .unknown => 1,
    };
    return .{
        .exit_code = code,
        .stdout = stdout_slice,
        .stderr = stderr_slice,
    };
}

/// Separate console output prefix lines written before the final JSON line.
pub const SplitJsonLine = struct {
    console_prefix: []const u8,
    json_line: []const u8,
};

pub fn splitStdoutJsonLine(raw: []const u8) SplitJsonLine {
    const trimmed = std.mem.trimEnd(u8, raw, " \t\r\n");
    if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |nl| {
        return .{
            .console_prefix = trimmed[0 .. nl + 1],
            .json_line = std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r"),
        };
    }
    return .{
        .console_prefix = "",
        .json_line = std.mem.trim(u8, trimmed, " \t\r"),
    };
}

/// Format an arbitrary `std.json.Value` canonically (keys sorted lexicographically by UTF-8 bytes).
pub fn appendCanonicalJsonValue(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, val: std.json.Value) !void {
    switch (val) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |i| try out.print(allocator, "{d}", .{i}),
        .float => |f| try out.print(allocator, "{d}", .{f}),
        .number_string => |s| try out.appendSlice(allocator, s),
        .string => |s| try appendJsonString(out, allocator, s),
        .array => |arr| {
            try out.append(allocator, '[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.append(allocator, ',');
                try appendCanonicalJsonValue(out, allocator, item);
            }
            try out.append(allocator, ']');
        },
        .object => |obj| {
            var keys: std.ArrayListUnmanaged([]const u8) = .empty;
            defer keys.deinit(allocator);
            var it = obj.iterator();
            while (it.next()) |e| {
                try keys.append(allocator, e.key_ptr.*);
            }
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lt);
            try out.append(allocator, '{');
            for (keys.items, 0..) |k, i| {
                if (i > 0) try out.append(allocator, ',');
                try appendJsonString(out, allocator, k);
                try out.append(allocator, ':');
                try appendCanonicalJsonValue(out, allocator, obj.get(k).?);
            }
            try out.append(allocator, '}');
        },
    }
}
