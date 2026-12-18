// SPDX-License-Identifier: MIT
//! Persistent `TSFGIPC1` binary-framed stdio client for `tsfg-frontend --serve-native`,
//! with automatic one-shot fallback (`--tsfg-module-graph-v1` + `--tsfg-hir-v1` / `--tsfg-hir-bin-v2`).
const std = @import("std");
const rt = @import("tsfg_runtime");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");

pub const IPC_MAGIC = "TSFGIPC1";
pub const IPC_HEADER_LEN: usize = 16;
pub const IPC_MAX_PAYLOAD_LEN: u32 = 128 * 1024 * 1024;

pub const IpcOp = enum(u16) {
    compile_hir_bin = 1,
    compile_hir_json = 2,
    invalidate_paths = 3,
    ping = 4,
    shutdown = 5,
};

pub const IpcFlags = struct {
    pub const EMIT_TIMINGS: u16 = 1 << 0;
    pub const INCLUDE_MODULE_GRAPH: u16 = 1 << 1;
    pub const STRICT_COLD_VERIFY: u16 = 1 << 2;
    pub const RESP_ERROR: u16 = 0x8000;
};

pub const FrameHeader = struct {
    op: u16,
    flags: u16,
    payload_len: u32,

    pub fn encode(self: FrameHeader) [IPC_HEADER_LEN]u8 {
        var hdr: [IPC_HEADER_LEN]u8 = undefined;
        @memcpy(hdr[0..8], IPC_MAGIC);
        std.mem.writeInt(u16, hdr[8..10], self.op, .little);
        std.mem.writeInt(u16, hdr[10..12], self.flags, .little);
        std.mem.writeInt(u32, hdr[12..16], self.payload_len, .little);
        return hdr;
    }

    pub fn decode(raw: []const u8) !FrameHeader {
        if (raw.len < IPC_HEADER_LEN) return error.TruncatedFrameHeader;
        if (!std.mem.eql(u8, raw[0..8], IPC_MAGIC)) return error.InvalidFrameMagic;
        const op = std.mem.readInt(u16, raw[8..10], .little);
        const flags = std.mem.readInt(u16, raw[10..12], .little);
        const len = std.mem.readInt(u32, raw[12..16], .little);
        if (len > IPC_MAX_PAYLOAD_LEN) return error.FramePayloadTooLarge;
        return .{ .op = op, .flags = flags, .payload_len = len };
    }
};

pub const VirtualFile = struct {
    path: []const u8,
    content: []const u8,
};

pub const CompileFrontendOpts = struct {
    project_root: ?[]const u8 = null,
    root_file: ?[]const u8 = null,
    files: []const VirtualFile = &.{},
    overlays: []const VirtualFile = &.{},
    package_dts: []const VirtualFile = &.{},
    target: ?[]const u8 = null,
    prefer_binary_hir: bool = true,
    emit_timings: bool = false,
    include_module_graph: bool = false,
    strict_cold_verify: bool = false,
    resolve_imports_from_disk: bool = true,
};

pub const FrontendCompileResult = struct {
    allocator: std.mem.Allocator,
    ok: bool = false,
    is_binary_hir: bool = false,
    hir_payload: []u8 = &.{},
    error_code: []u8 = &.{},
    error_message: []u8 = &.{},
    frontend_snapshot_ns: u64 = 0,
    hir_compile_ns: u64 = 0,

    pub fn deinit(self: *FrontendCompileResult) void {
        if (self.hir_payload.len > 0) self.allocator.free(self.hir_payload);
        if (self.error_code.len > 0) self.allocator.free(self.error_code);
        if (self.error_message.len > 0) self.allocator.free(self.error_message);
        self.* = undefined;
    }
};

pub fn isForbiddenJsPath(file_path: []const u8) bool {
    const exts = [_][]const u8{ ".js", ".mjs", ".cjs", ".jsx" };
    for (exts) |ext| {
        if (file_path.len >= ext.len and std.ascii.eqlIgnoreCase(file_path[file_path.len - ext.len ..], ext)) {
            return true;
        }
    }
    return false;
}

const WinPipe = if (rt.platform.IS_WINDOWS) struct {
    const GENERIC_READ: u32 = 0x80000000;
    const GENERIC_WRITE: u32 = 0x40000000;
    const OPEN_EXISTING: u32 = 3;
    const INVALID_HANDLE: usize = @bitCast(@as(isize, -1));
    extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: u32,
        dwShareMode: u32,
        lpSecurityAttributes: ?*anyopaque,
        dwCreationDisposition: u32,
        dwFlagsAndAttributes: u32,
        hTemplateFile: ?*anyopaque,
    ) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn ReadFile(
        hFile: *anyopaque,
        lpBuffer: [*]u8,
        nNumberOfBytesToRead: u32,
        lpNumberOfBytesRead: ?*u32,
        lpOverlapped: ?*anyopaque,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(
        hFile: *anyopaque,
        lpBuffer: [*]const u8,
        nNumberOfBytesToWrite: u32,
        lpNumberOfBytesWritten: ?*u32,
        lpOverlapped: ?*anyopaque,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) c_int;

    fn tryOpen(allocator: std.mem.Allocator, pipe_name: []const u8) ?*anyopaque {
        const wp = std.unicode.utf8ToUtf16LeAllocZ(allocator, pipe_name) catch return null;
        defer allocator.free(wp);
        const h = CreateFileW(wp, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null) orelse return null;
        if (@intFromPtr(h) == INVALID_HANDLE) return null;
        return h;
    }

    fn writeAll(h: *anyopaque, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) {
            const chunk: u32 = @intCast(@min(data.len - off, 65536));
            var written: u32 = 0;
            if (WriteFile(h, data.ptr + off, chunk, &written, null) == 0 or written == 0) return error.BrokenPipe;
            off += written;
        }
    }

    fn readExactHandle(h: *anyopaque, dst: []u8) !void {
        var off: usize = 0;
        while (off < dst.len) {
            const chunk: u32 = @intCast(@min(dst.len - off, 65536));
            var got: u32 = 0;
            if (ReadFile(h, dst.ptr + off, chunk, &got, null) == 0 or got == 0) return error.UnexpectedEndOfStream;
            off += got;
        }
    }
} else struct {};

pub const FrontendClient = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    override_exe: ?[]const u8 = null,
    pipe_handle: ?*anyopaque = null,
    daemon_child: ?std.process.Child = null,
    daemon_supported: ?bool = null,
    bin_hir_supported: ?bool = null,
    use_persistent: bool = true,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, sdk: *const paths.SdkPaths) FrontendClient {
        return .{ .allocator = allocator, .io = io, .sdk = sdk };
    }

    pub fn deinit(self: *FrontendClient) void {
        self.shutdownDaemon();
    }

    /// Close the daemon's stdin early (for one-shot CLI invocations) so `tsfg-frontend --serve-native`
    /// begins graceful EOF shutdown in parallel while Core IR and the VM execute.
    pub fn closeInputAsync(self: *FrontendClient) void {
        if (comptime rt.platform.IS_WINDOWS) {
            if (self.pipe_handle) |h| {
                _ = WinPipe.CloseHandle(h);
                self.pipe_handle = null;
            }
        }
        if (self.daemon_child) |*child| {
            if (child.stdin) |*sin| {
                sin.close(self.io);
                child.stdin = null;
            }
        }
    }

    pub fn shutdownDaemon(self: *FrontendClient) void {
        if (comptime rt.platform.IS_WINDOWS) {
            if (self.pipe_handle) |h| {
                // Closing our client handle leaves a shared `--listen` daemon alive for subsequent CLI runs
                _ = WinPipe.CloseHandle(h);
                self.pipe_handle = null;
            }
        }
        if (self.daemon_child) |*child| {
            const had_stdin = child.stdin != null;
            if (child.stdin) |*sin| {
                const hdr = (FrameHeader{
                    .op = @intFromEnum(IpcOp.shutdown),
                    .flags = 0,
                    .payload_len = 0,
                }).encode();
                sin.writeStreamingAll(self.io, &hdr) catch {};
                sin.close(self.io);
                child.stdin = null;
            }
            if (child.stdout) |*sout| {
                if (had_stdin) {
                    var ack: [IPC_HEADER_LEN]u8 = undefined;
                    _ = readExact(self.io, sout.*, &ack) catch {};
                }
                sout.close(self.io);
                child.stdout = null;
            }
            if (child.stderr) |*serr| {
                serr.close(self.io);
                child.stderr = null;
            }
            _ = child.wait(self.io) catch {
                child.kill(self.io);
            };
            self.daemon_child = null;
        }
    }

    fn ensureDaemon(self: *FrontendClient) !bool {
        if (!self.use_persistent) return false;
        if (self.pipe_handle != null or self.daemon_child != null) return true;
        if (self.daemon_supported) |sup| {
            if (!sup) return false;
        }

        // Fast path on Windows: connect to an already-listening local named pipe (`TSFG_FRONTEND_PIPE` or `\\.\pipe\tsfg-fe-v1`)
        if (comptime rt.platform.IS_WINDOWS) {
            var env_buf: [256]u8 = undefined;
            const no_pipe = rt.platform.getEnvBuf("TSFG_FRONTEND_NO_PIPE", &env_buf) != null;
            if (!no_pipe) {
                const pipe_addr = rt.platform.getEnvBuf("TSFG_FRONTEND_PIPE", &env_buf) orelse "\\\\.\\pipe\\tsfg-fe-v1";
                if (WinPipe.tryOpen(self.allocator, pipe_addr)) |h| {
                    self.pipe_handle = h;
                    self.daemon_supported = true;
                    return true;
                }
            }
        }

        const exe = try self.sdk.resolveFrontendExeAlloc(self.override_exe);
        defer self.allocator.free(exe);

        const child = std.process.spawn(self.io, .{
            .argv = &.{ exe, "--serve-native" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .create_no_window = false,
        }) catch {
            self.daemon_supported = false;
            return false;
        };

        self.daemon_child = child;
        return true;
    }

    pub fn invalidatePaths(self: *FrontendClient, changed_paths: []const []const u8) !void {
        if (self.pipe_handle == null and self.daemon_child == null) return;
        var req: std.ArrayListUnmanaged(u8) = .empty;
        defer req.deinit(self.allocator);
        try req.appendSlice(self.allocator, "{\"paths\":[");
        for (changed_paths, 0..) |p, i| {
            if (i > 0) try req.append(self.allocator, ',');
            try ju.appendJsonString(&req, self.allocator, p);
        }
        try req.appendSlice(self.allocator, "]}");

        const resp = self.sendFrame(.invalidate_paths, 0, req.items) catch {
            self.shutdownDaemon();
            return;
        };
        self.allocator.free(resp.payload);
    }

    const RawFrame = struct {
        header: FrameHeader,
        payload: []u8,
    };

    pub const PendingCompile = struct {
        opts: CompileFrontendOpts,
        t0: std.Io.Timestamp,
        snap_ns: u64 = 0,
        t_hir: std.Io.Timestamp,
        req_json: ?[]u8 = null,
        flags: u16 = 0,
        op: IpcOp = .compile_hir_bin,
        in_flight: bool = false,
        early_result: ?FrontendCompileResult = null,

        pub fn deinit(self: *PendingCompile, allocator: std.mem.Allocator) void {
            if (self.req_json) |r| {
                allocator.free(r);
                self.req_json = null;
            }
            if (self.early_result) |*er| {
                er.deinit();
                self.early_result = null;
            }
        }
    };

    fn writeFrameOnly(self: *FrontendClient, op: IpcOp, flags: u16, payload: []const u8) !void {
        if (payload.len > IPC_MAX_PAYLOAD_LEN) return error.FramePayloadTooLarge;
        const hdr = (FrameHeader{
            .op = @intFromEnum(op),
            .flags = flags,
            .payload_len = @intCast(payload.len),
        }).encode();

        if (comptime rt.platform.IS_WINDOWS) {
            if (self.pipe_handle) |h| {
                if (payload.len <= 8192) {
                    var stack_buf: [IPC_HEADER_LEN + 8192]u8 = undefined;
                    @memcpy(stack_buf[0..IPC_HEADER_LEN], &hdr);
                    if (payload.len > 0) @memcpy(stack_buf[IPC_HEADER_LEN .. IPC_HEADER_LEN + payload.len], payload);
                    try WinPipe.writeAll(h, stack_buf[0 .. IPC_HEADER_LEN + payload.len]);
                } else {
                    try WinPipe.writeAll(h, &hdr);
                    try WinPipe.writeAll(h, payload);
                }
                return;
            }
        }

        const child = &(self.daemon_child orelse return error.DaemonNotRunning);
        const sin = child.stdin orelse return error.DaemonPipeClosed;
        if (payload.len <= 8192) {
            var stack_buf: [IPC_HEADER_LEN + 8192]u8 = undefined;
            @memcpy(stack_buf[0..IPC_HEADER_LEN], &hdr);
            if (payload.len > 0) @memcpy(stack_buf[IPC_HEADER_LEN .. IPC_HEADER_LEN + payload.len], payload);
            try sin.writeStreamingAll(self.io, stack_buf[0 .. IPC_HEADER_LEN + payload.len]);
        } else {
            try sin.writeStreamingAll(self.io, &hdr);
            try sin.writeStreamingAll(self.io, payload);
        }
    }

    fn readFrameOnly(self: *FrontendClient) !RawFrame {
        if (comptime rt.platform.IS_WINDOWS) {
            if (self.pipe_handle) |h| {
                var resp_hdr_raw: [IPC_HEADER_LEN]u8 = undefined;
                try WinPipe.readExactHandle(h, &resp_hdr_raw);
                const resp_hdr = try FrameHeader.decode(&resp_hdr_raw);
                const resp_body = try self.allocator.alloc(u8, resp_hdr.payload_len);
                errdefer self.allocator.free(resp_body);
                if (resp_hdr.payload_len > 0) try WinPipe.readExactHandle(h, resp_body);
                return .{ .header = resp_hdr, .payload = resp_body };
            }
        }

        const child = &(self.daemon_child orelse return error.DaemonNotRunning);
        const sout = child.stdout orelse return error.DaemonPipeClosed;
        var resp_hdr_raw: [IPC_HEADER_LEN]u8 = undefined;
        try readExact(self.io, sout, &resp_hdr_raw);
        const resp_hdr = try FrameHeader.decode(&resp_hdr_raw);
        const resp_body = try self.allocator.alloc(u8, resp_hdr.payload_len);
        errdefer self.allocator.free(resp_body);
        if (resp_hdr.payload_len > 0) {
            try readExact(self.io, sout, resp_body);
        }
        return .{ .header = resp_hdr, .payload = resp_body };
    }

    fn sendFrame(self: *FrontendClient, op: IpcOp, flags: u16, payload: []const u8) !RawFrame {
        try self.writeFrameOnly(op, flags, payload);
        return self.readFrameOnly();
    }

    /// Start a frontend compilation by spawning/connecting to `tsfg-frontend --serve-native` and
    /// immediately transmitting the `TSFGIPC1` request frame. Callers may perform local work (such
    /// as loading `tsfg_core_ir.dll`) while the frontend compiles in parallel, then call `finishCompile`.
    pub fn beginCompile(self: *FrontendClient, opts: CompileFrontendOpts) !PendingCompile {
        const t0 = std.Io.Timestamp.now(self.io, .awake);
        var pending = PendingCompile{
            .opts = opts,
            .t0 = t0,
            .t_hir = t0,
        };

        if (opts.root_file) |rf| {
            if (isForbiddenJsPath(rf)) {
                pending.early_result = .{
                    .allocator = self.allocator,
                    .ok = false,
                    .error_code = try self.allocator.dupe(u8, "r01-forbid-js-file"),
                    .error_message = try std.fmt.allocPrint(self.allocator, "r01-forbid-js-file: JS input file '{s}' is forbidden in tsfg", .{rf}),
                };
                return pending;
            }
        }
        for (opts.files) |f| {
            if (isForbiddenJsPath(f.path)) {
                pending.early_result = .{
                    .allocator = self.allocator,
                    .ok = false,
                    .error_code = try self.allocator.dupe(u8, "r01-forbid-js-file"),
                    .error_message = try std.fmt.allocPrint(self.allocator, "r01-forbid-js-file: JS input file '{s}' is forbidden in tsfg", .{f.path}),
                };
                return pending;
            }
        }

        if (try self.ensureDaemon()) {
            const req_json = try self.buildDaemonRequestJson(opts);
            errdefer self.allocator.free(req_json);
            pending.snap_ns = ju.elapsedNs(t0, self.io);
            pending.t_hir = std.Io.Timestamp.now(self.io, .awake);

            var flags: u16 = 0;
            if (opts.emit_timings) flags |= IpcFlags.EMIT_TIMINGS;
            if (opts.include_module_graph) flags |= IpcFlags.INCLUDE_MODULE_GRAPH;
            if (opts.strict_cold_verify) flags |= IpcFlags.STRICT_COLD_VERIFY;

            const want_bin = opts.prefer_binary_hir and (self.bin_hir_supported orelse true);
            const op: IpcOp = if (want_bin) .compile_hir_bin else .compile_hir_json;
            if (self.writeFrameOnly(op, flags, req_json)) {
                pending.req_json = req_json;
                pending.flags = flags;
                pending.op = op;
                pending.in_flight = true;
                return pending;
            } else |_| {
                self.allocator.free(req_json);
                self.daemon_supported = false;
                self.shutdownDaemon();
            }
        }
        return pending;
    }

    pub fn finishCompile(self: *FrontendClient, pending: *PendingCompile) !FrontendCompileResult {
        if (pending.early_result) |er| {
            pending.early_result = null;
            return er;
        }
        defer {
            if (pending.req_json) |r| {
                self.allocator.free(r);
                pending.req_json = null;
            }
            pending.in_flight = false;
        }

        if (pending.in_flight) {
            const req_json = pending.req_json.?;
            const flags = pending.flags;
            const op = pending.op;
            if (self.readFrameOnly()) |frame| {
                if (op == .compile_hir_bin and (frame.header.flags & IpcFlags.RESP_ERROR) != 0 and
                    (std.mem.indexOf(u8, frame.payload, "not enabled") != null or
                    std.mem.indexOf(u8, frame.payload, "not implemented") != null or
                    std.mem.indexOf(u8, frame.payload, "unsupported") != null))
                {
                    self.bin_hir_supported = false;
                    self.allocator.free(frame.payload);
                    if (self.sendFrame(.compile_hir_json, flags, req_json)) |json_frame| {
                        self.daemon_supported = true;
                        const hir_ns = ju.elapsedNs(pending.t_hir, self.io);
                        return self.decodeDaemonResponse(json_frame, pending.snap_ns, hir_ns);
                    } else |_| {
                        self.daemon_supported = false;
                        self.shutdownDaemon();
                    }
                } else {
                    self.daemon_supported = true;
                    if (op == .compile_hir_bin and (frame.header.flags & IpcFlags.RESP_ERROR) == 0) {
                        self.bin_hir_supported = true;
                    }
                    // If binary HIR carries error diagnostics (flags bit 0), fetch structured JSON diagnostics via op=2
                    if (op == .compile_hir_bin and frame.payload.len >= 64 and std.mem.eql(u8, frame.payload[0..8], "TSFGHIR2")) {
                        const bin_flags = std.mem.readInt(u64, frame.payload[56..64], .little);
                        if ((bin_flags & 1) != 0) {
                            if (self.sendFrame(.compile_hir_json, flags, req_json)) |diag_frame| {
                                self.allocator.free(frame.payload);
                                const hir_ns = ju.elapsedNs(pending.t_hir, self.io);
                                return self.decodeDaemonResponse(diag_frame, pending.snap_ns, hir_ns);
                            } else |_| {}
                        }
                    }
                    const hir_ns = ju.elapsedNs(pending.t_hir, self.io);
                    return self.decodeDaemonResponse(frame, pending.snap_ns, hir_ns);
                }
            } else |_| {
                self.daemon_supported = false;
                self.shutdownDaemon();
            }
        }

        return self.compileOneShot(pending.opts, pending.t0);
    }

    pub fn compile(self: *FrontendClient, opts: CompileFrontendOpts) !FrontendCompileResult {
        var pending = try self.beginCompile(opts);
        errdefer pending.deinit(self.allocator);
        return self.finishCompile(&pending);
    }

    fn buildDaemonRequestJson(self: *FrontendClient, opts: CompileFrontendOpts) ![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.allocator);
        try out.append(self.allocator, '{');
        var first = true;

        if (opts.project_root) |pr| {
            try out.appendSlice(self.allocator, "\"projectRoot\":");
            try ju.appendJsonString(&out, self.allocator, pr);
            first = false;
        }
        if (opts.root_file) |rf| {
            if (!first) try out.append(self.allocator, ',');
            try out.appendSlice(self.allocator, "\"rootFile\":");
            try ju.appendJsonString(&out, self.allocator, rf);
            first = false;
        }
        if (opts.target) |t| {
            if (!first) try out.append(self.allocator, ',');
            try out.appendSlice(self.allocator, "\"target\":");
            try ju.appendJsonString(&out, self.allocator, t);
            first = false;
        }
        if (opts.files.len > 0) {
            if (!first) try out.append(self.allocator, ',');
            try out.appendSlice(self.allocator, "\"files\":[");
            for (opts.files, 0..) |f, i| {
                if (i > 0) try out.append(self.allocator, ',');
                try out.appendSlice(self.allocator, "{\"path\":");
                try ju.appendJsonString(&out, self.allocator, f.path);
                try out.appendSlice(self.allocator, ",\"content\":");
                const rw_f = try rewriteFastMathDecoratorsAlloc(self.allocator, f.content);
                defer self.allocator.free(rw_f);
                try ju.appendJsonString(&out, self.allocator, rw_f);
                try out.append(self.allocator, '}');
            }
            try out.append(self.allocator, ']');
            first = false;
        }
        var disk_overlay_path: ?[]u8 = null;
        var disk_overlay_content: ?[]u8 = null;
        defer {
            if (disk_overlay_path) |dp| self.allocator.free(dp);
            if (disk_overlay_content) |dc| self.allocator.free(dc);
        }
        if (opts.files.len == 0 and opts.overlays.len == 0) {
            if (opts.root_file) |rf| {
                if (ju.fileExists(self.io, rf)) {
                    if (ju.readFileAlloc(self.allocator, self.io, rf, 16 * 1024 * 1024)) |disk_raw| {
                        defer self.allocator.free(disk_raw);
                        if (hasFastMathDecorator(disk_raw)) {
                            disk_overlay_path = ju.resolvePathAlloc(self.allocator, self.io, rf) catch null;
                            if (disk_overlay_path != null) {
                                disk_overlay_content = rewriteFastMathDecoratorsAlloc(self.allocator, disk_raw) catch null;
                            }
                        }
                    } else |_| {}
                }
            }
        }
        if (opts.overlays.len > 0 or (disk_overlay_path != null and disk_overlay_content != null)) {
            if (!first) try out.append(self.allocator, ',');
            try out.appendSlice(self.allocator, "\"overlays\":[");
            var ov_idx: usize = 0;
            for (opts.overlays) |f| {
                if (ov_idx > 0) try out.append(self.allocator, ',');
                ov_idx += 1;
                try out.appendSlice(self.allocator, "{\"path\":");
                try ju.appendJsonString(&out, self.allocator, f.path);
                try out.appendSlice(self.allocator, ",\"content\":");
                const rw_ov = try rewriteFastMathDecoratorsAlloc(self.allocator, f.content);
                defer self.allocator.free(rw_ov);
                try ju.appendJsonString(&out, self.allocator, rw_ov);
                try out.append(self.allocator, '}');
            }
            if (disk_overlay_path) |dp| {
                if (disk_overlay_content) |dc| {
                    if (ov_idx > 0) try out.append(self.allocator, ',');
                    try out.appendSlice(self.allocator, "{\"path\":");
                    try ju.appendJsonString(&out, self.allocator, dp);
                    try out.appendSlice(self.allocator, ",\"content\":");
                    try ju.appendJsonString(&out, self.allocator, dc);
                    try out.append(self.allocator, '}');
                }
            }
            try out.append(self.allocator, ']');
            first = false;
        }
        if (opts.package_dts.len > 0) {
            if (!first) try out.append(self.allocator, ',');
            try out.appendSlice(self.allocator, "\"packageDts\":[");
            for (opts.package_dts, 0..) |f, i| {
                if (i > 0) try out.append(self.allocator, ',');
                try out.appendSlice(self.allocator, "{\"path\":");
                try ju.appendJsonString(&out, self.allocator, f.path);
                try out.appendSlice(self.allocator, ",\"content\":");
                try ju.appendJsonString(&out, self.allocator, stripBom(f.content));
                try out.append(self.allocator, '}');
            }
            try out.append(self.allocator, ']');
        }
        try out.append(self.allocator, '}');
        return out.toOwnedSlice(self.allocator);
    }

    fn decodeDaemonResponse(self: *FrontendClient, frame: RawFrame, snap_ns: u64, hir_ns: u64) !FrontendCompileResult {
        errdefer self.allocator.free(frame.payload);
        // Raw TSFGHIR2 binary HIR response
        if (frame.payload.len >= 64 and std.mem.eql(u8, frame.payload[0..8], "TSFGHIR2")) {
            const flags_u64 = std.mem.readInt(u64, frame.payload[56..64], .little);
            const has_errors = (flags_u64 & 1) != 0;
            if (!has_errors) {
                return .{
                    .allocator = self.allocator,
                    .ok = true,
                    .is_binary_hir = true,
                    .hir_payload = frame.payload,
                    .frontend_snapshot_ns = snap_ns,
                    .hir_compile_ns = hir_ns,
                };
            }
            // Binary HIR carried error diagnostics; surface failure cleanly
            self.allocator.free(frame.payload);
            return .{
                .allocator = self.allocator,
                .ok = false,
                .error_code = try self.allocator.dupe(u8, "r05-frontend-reject"),
                .error_message = try self.allocator.dupe(u8, "r05-frontend-reject: frontend emitted error diagnostics in TSFGHIR2"),
                .frontend_snapshot_ns = snap_ns,
                .hir_compile_ns = hir_ns,
            };
        }

        // JSON response envelope (either tsfg.hir.v1 JSON or structured error response)
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, frame.payload, .{}) catch {
            const snippet = frame.payload[0..@min(frame.payload.len, 256)];
            const msg = try std.fmt.allocPrint(self.allocator, "r05-frontend-parse: invalid daemon response: {s}", .{snippet});
            self.allocator.free(frame.payload);
            return .{
                .allocator = self.allocator,
                .ok = false,
                .error_code = try self.allocator.dupe(u8, "r05-frontend-parse"),
                .error_message = msg,
                .frontend_snapshot_ns = snap_ns,
                .hir_compile_ns = hir_ns,
            };
        };
        defer parsed.deinit();

        if (parsed.value == .object) {
            const obj = parsed.value.object;
            const status_ok = if (obj.get("status")) |sv| (sv == .string and std.mem.eql(u8, sv.string, "ok")) else false;
            if (status_ok) {
                if (obj.get("hirBinBase64")) |b64v| {
                    if (b64v == .string and b64v.string.len > 0) {
                        const bin = try ju.base64DecodeAlloc(self.allocator, b64v.string);
                        self.allocator.free(frame.payload);
                        return .{
                            .allocator = self.allocator,
                            .ok = true,
                            .is_binary_hir = true,
                            .hir_payload = bin,
                            .frontend_snapshot_ns = snap_ns,
                            .hir_compile_ns = hir_ns,
                        };
                    }
                }
                if (obj.get("program") != null) {
                    return .{
                        .allocator = self.allocator,
                        .ok = true,
                        .is_binary_hir = false,
                        .hir_payload = frame.payload,
                        .frontend_snapshot_ns = snap_ns,
                        .hir_compile_ns = hir_ns,
                    };
                }
            }
            const err_info = try extractJsonErrorSummary(self.allocator, obj);
            self.allocator.free(frame.payload);
            return .{
                .allocator = self.allocator,
                .ok = false,
                .error_code = err_info.code,
                .error_message = err_info.message,
                .frontend_snapshot_ns = snap_ns,
                .hir_compile_ns = hir_ns,
            };
        }

        self.allocator.free(frame.payload);
        return .{
            .allocator = self.allocator,
            .ok = false,
            .error_code = try self.allocator.dupe(u8, "r05-frontend-parse"),
            .error_message = try self.allocator.dupe(u8, "r05-frontend-parse: non-object daemon response"),
            .frontend_snapshot_ns = snap_ns,
            .hir_compile_ns = hir_ns,
        };
    }

    fn compileOneShot(self: *FrontendClient, opts: CompileFrontendOpts, t0: std.Io.Timestamp) !FrontendCompileResult {
        const exe = try self.sdk.resolveFrontendExeAlloc(self.override_exe);
        defer self.allocator.free(exe);

        var owned_files: std.ArrayListUnmanaged(struct { path: []u8, content: []u8 }) = .empty;
        defer {
            for (owned_files.items) |f| {
                self.allocator.free(f.path);
                self.allocator.free(f.content);
            }
            owned_files.deinit(self.allocator);
        }

        var effective_root: []u8 = undefined;
        var has_effective_root = false;
        defer if (has_effective_root) self.allocator.free(effective_root);

        if (opts.files.len > 0) {
            for (opts.files) |f| {
                const vp = try ju.normalizeVirtualTsPathAlloc(self.allocator, f.path);
                errdefer self.allocator.free(vp);
                const ct = try rewriteFastMathDecoratorsAlloc(self.allocator, f.content);
                try owned_files.append(self.allocator, .{ .path = vp, .content = ct });
            }
            effective_root = if (opts.root_file) |rf|
                try ju.normalizeVirtualTsPathAlloc(self.allocator, rf)
            else
                try self.allocator.dupe(u8, owned_files.items[0].path);
            has_effective_root = true;
        } else if (opts.root_file) |rf| {
            if (opts.resolve_imports_from_disk and ju.fileExists(self.io, rf)) {
                const abs_root = try ju.resolvePathAlloc(self.allocator, self.io, rf);
                defer self.allocator.free(abs_root);
                const proj_root = if (opts.project_root) |pr|
                    try ju.resolvePathAlloc(self.allocator, self.io, pr)
                else
                    try self.allocator.dupe(u8, std.fs.path.dirname(abs_root) orelse ".");
                defer self.allocator.free(proj_root);

                var mg_req: std.ArrayListUnmanaged(u8) = .empty;
                defer mg_req.deinit(self.allocator);
                try mg_req.appendSlice(self.allocator, "{\"projectRoot\":");
                try ju.appendJsonString(&mg_req, self.allocator, proj_root);
                try mg_req.appendSlice(self.allocator, ",\"rootFile\":");
                try ju.appendJsonString(&mg_req, self.allocator, abs_root);
                try mg_req.append(self.allocator, '}');

                var mg_cap = try ju.runProcessCapture(self.allocator, self.io, &.{ exe, "--tsfg-module-graph-v1" }, mg_req.items, null);
                defer mg_cap.deinit(self.allocator);
                const mg_trim = std.mem.trim(u8, stripBom(mg_cap.stdout), " \t\r\n");
                if (mg_trim.len == 0) {
                    return .{
                        .allocator = self.allocator,
                        .ok = false,
                        .error_code = try self.allocator.dupe(u8, "r05-frontend-reject"),
                        .error_message = try self.allocator.dupe(u8, if (mg_cap.stderr.len > 0) mg_cap.stderr else "module-graph frontend failed"),
                    };
                }
                const mg_parsed = std.json.parseFromSlice(std.json.Value, self.allocator, mg_trim, .{}) catch {
                    return .{
                        .allocator = self.allocator,
                        .ok = false,
                        .error_code = try self.allocator.dupe(u8, "r05-frontend-parse"),
                        .error_message = try self.allocator.dupe(u8, "r05-frontend-parse: invalid module-graph JSON"),
                    };
                };
                defer mg_parsed.deinit();
                if (mg_parsed.value != .object) {
                    return .{
                        .allocator = self.allocator,
                        .ok = false,
                        .error_code = try self.allocator.dupe(u8, "r05-frontend-parse"),
                        .error_message = try self.allocator.dupe(u8, "r05-frontend-parse: non-object module-graph JSON"),
                    };
                }
                const mobj = mg_parsed.value.object;
                const mg_ok = if (mobj.get("status")) |sv| (sv == .string and std.mem.eql(u8, sv.string, "ok")) else false;
                if (!mg_ok) {
                    const err_info = try extractJsonErrorSummary(self.allocator, mobj);
                    return .{
                        .allocator = self.allocator,
                        .ok = false,
                        .error_code = err_info.code,
                        .error_message = err_info.message,
                    };
                }
                if (mobj.get("rootVirtualPath")) |rv| {
                    if (rv == .string) {
                        effective_root = try self.allocator.dupe(u8, rv.string);
                        has_effective_root = true;
                    }
                }
                if (mobj.get("files")) |fv| {
                    if (fv == .array) {
                        for (fv.array.items) |item| {
                            if (item != .object) continue;
                            const vp = item.object.get("virtualPath") orelse continue;
                            const ct = item.object.get("content") orelse continue;
                            if (vp != .string or ct != .string) continue;
                            try owned_files.append(self.allocator, .{
                                .path = try self.allocator.dupe(u8, vp.string),
                                .content = try rewriteFastMathDecoratorsAlloc(self.allocator, ct.string),
                            });
                        }
                    }
                }
            } else {
                const disk = try ju.readFileAlloc(self.allocator, self.io, rf, 16 * 1024 * 1024);
                defer self.allocator.free(disk);
                const vp = try ju.normalizeVirtualTsPathAlloc(self.allocator, rf);
                try owned_files.append(self.allocator, .{ .path = vp, .content = try rewriteFastMathDecoratorsAlloc(self.allocator, disk) });
                effective_root = try self.allocator.dupe(u8, vp);
                has_effective_root = true;
            }
        } else {
            return .{
                .allocator = self.allocator,
                .ok = false,
                .error_code = try self.allocator.dupe(u8, "r05-driver"),
                .error_message = try self.allocator.dupe(u8, "r05-driver: at least one TypeScript source file is required"),
            };
        }

        for (opts.package_dts) |d| {
            try owned_files.append(self.allocator, .{
                .path = try self.allocator.dupe(u8, d.path),
                .content = try self.allocator.dupe(u8, stripBom(d.content)),
            });
        }

        if (!has_effective_root and owned_files.items.len > 0) {
            effective_root = try self.allocator.dupe(u8, owned_files.items[0].path);
            has_effective_root = true;
        }

        var req: std.ArrayListUnmanaged(u8) = .empty;
        defer req.deinit(self.allocator);
        try req.appendSlice(self.allocator, "{\"rootFile\":");
        try ju.appendJsonString(&req, self.allocator, effective_root);
        try req.appendSlice(self.allocator, ",\"files\":[");
        for (owned_files.items, 0..) |f, i| {
            if (i > 0) try req.append(self.allocator, ',');
            try req.appendSlice(self.allocator, "{\"path\":");
            try ju.appendJsonString(&req, self.allocator, f.path);
            try req.appendSlice(self.allocator, ",\"content\":");
            try ju.appendJsonString(&req, self.allocator, f.content);
            try req.append(self.allocator, '}');
        }
        try req.append(self.allocator, ']');
        if (opts.target) |t| {
            try req.appendSlice(self.allocator, ",\"target\":");
            try ju.appendJsonString(&req, self.allocator, t);
        }
        try req.append(self.allocator, '}');

        const snap_ns = ju.elapsedNs(t0, self.io);
        const t_hir = std.Io.Timestamp.now(self.io, .awake);

        var cap = try ju.runProcessCapture(self.allocator, self.io, &.{ exe, "--tsfg-hir-v1" }, req.items, null);
        defer cap.deinit(self.allocator);
        const hir_ns = ju.elapsedNs(t_hir, self.io);

        const raw_out = std.mem.trim(u8, stripBom(cap.stdout), " \t\r\n");
        if (cap.exit_code != 0 and raw_out.len == 0) {
            return .{
                .allocator = self.allocator,
                .ok = false,
                .error_code = try self.allocator.dupe(u8, "r05-frontend-reject"),
                .error_message = try self.allocator.dupe(u8, if (cap.stderr.len > 0) cap.stderr else "tsfg-frontend exited non-zero"),
                .frontend_snapshot_ns = snap_ns,
                .hir_compile_ns = hir_ns,
            };
        }

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_out, .{}) catch {
            return .{
                .allocator = self.allocator,
                .ok = false,
                .error_code = try self.allocator.dupe(u8, "r05-frontend-parse"),
                .error_message = try self.allocator.dupe(u8, "r05-frontend-parse: invalid JSON from tsfg-frontend --tsfg-hir-v1"),
                .frontend_snapshot_ns = snap_ns,
                .hir_compile_ns = hir_ns,
            };
        };
        defer parsed.deinit();

        if (parsed.value == .object) {
            const obj = parsed.value.object;
            const ok = if (obj.get("status")) |sv| (sv == .string and std.mem.eql(u8, sv.string, "ok")) else false;
            if (ok and obj.get("program") != null) {
                return .{
                    .allocator = self.allocator,
                    .ok = true,
                    .is_binary_hir = false,
                    .hir_payload = try self.allocator.dupe(u8, raw_out),
                    .frontend_snapshot_ns = snap_ns,
                    .hir_compile_ns = hir_ns,
                };
            }
            const err_info = try extractJsonErrorSummary(self.allocator, obj);
            return .{
                .allocator = self.allocator,
                .ok = false,
                .error_code = err_info.code,
                .error_message = err_info.message,
                .frontend_snapshot_ns = snap_ns,
                .hir_compile_ns = hir_ns,
            };
        }

        return .{
            .allocator = self.allocator,
            .ok = false,
            .error_code = try self.allocator.dupe(u8, "r05-frontend-reject"),
            .error_message = try self.allocator.dupe(u8, "r05-frontend-reject: malformed frontend response"),
            .frontend_snapshot_ns = snap_ns,
            .hir_compile_ns = hir_ns,
        };
    }
};

fn stripBom(s: []const u8) []const u8 {
    if (s.len >= 3 and s[0] == 0xEF and s[1] == 0xBB and s[2] == 0xBF) return s[3..];
    return s;
}

fn isTsIdentByte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '$';
}

pub fn hasFastMathDecorator(s: []const u8) bool {
    return std.mem.indexOf(u8, s, "@fast_math") != null or std.mem.indexOf(u8, s, "@fastMath") != null;
}

pub fn rewriteFastMathDecoratorsAlloc(allocator: std.mem.Allocator, raw_in: []const u8) ![]u8 {
    const src = stripBom(raw_in);
    if (!hasFastMathDecorator(src)) return allocator.dupe(u8, src);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, src.len + 64);

    var i: usize = 0;
    var pending = false;
    var saw_open = false;
    var saw_close = false;
    var paren_depth: usize = 0;
    var bracket_depth: usize = 0;
    var type_brace_depth: usize = 0;
    var after_colon = false;

    while (i < src.len) {
        const ch = src[i];
        if (ch == '/' and i + 1 < src.len and src[i + 1] == '/') {
            const start = i;
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            if (i < src.len) i += 1;
            try out.appendSlice(allocator, src[start..i]);
            continue;
        }
        if (ch == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const start = i;
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            i = if (i + 1 < src.len) i + 2 else src.len;
            try out.appendSlice(allocator, src[start..i]);
            continue;
        }
        if (ch == '"' or ch == '\'' or ch == '`') {
            const q = ch;
            try out.append(allocator, ch);
            i += 1;
            while (i < src.len) {
                const c2 = src[i];
                try out.append(allocator, c2);
                i += 1;
                if (c2 == '\\' and i < src.len) {
                    try out.append(allocator, src[i]);
                    i += 1;
                    continue;
                }
                if (c2 == q) break;
            }
            continue;
        }
        if (ch == '@') {
            if (std.mem.startsWith(u8, src[i..], "@fast_math") and (i + 10 >= src.len or !isTsIdentByte(src[i + 10]))) {
                try out.appendSlice(allocator, "          ");
                i += 10;
                pending = true;
                saw_open = false;
                saw_close = false;
                paren_depth = 0;
                bracket_depth = 0;
                type_brace_depth = 0;
                after_colon = false;
                continue;
            }
            if (std.mem.startsWith(u8, src[i..], "@fastMath") and (i + 9 >= src.len or !isTsIdentByte(src[i + 9]))) {
                try out.appendSlice(allocator, "         ");
                i += 9;
                pending = true;
                saw_open = false;
                saw_close = false;
                paren_depth = 0;
                bracket_depth = 0;
                type_brace_depth = 0;
                after_colon = false;
                continue;
            }
        }
        if (pending) {
            if (ch == '(' and type_brace_depth == 0) {
                if (!saw_close) saw_open = true;
                paren_depth += 1;
            } else if (ch == ')' and type_brace_depth == 0) {
                if (paren_depth > 0) paren_depth -= 1;
                if (saw_open and paren_depth == 0) saw_close = true;
            } else if (ch == '[') {
                bracket_depth += 1;
            } else if (ch == ']') {
                if (bracket_depth > 0) bracket_depth -= 1;
            } else if (saw_close and paren_depth == 0 and bracket_depth == 0) {
                if (ch == ':' and type_brace_depth == 0) {
                    after_colon = true;
                } else if (ch == '{') {
                    var prev_ch: u8 = 0;
                    var p = out.items.len;
                    while (p > 0) {
                        p -= 1;
                        const pc = out.items[p];
                        if (pc != ' ' and pc != '\t' and pc != '\r' and pc != '\n') {
                            prev_ch = pc;
                            break;
                        }
                    }
                    if (after_colon and (prev_ch == ':' or prev_ch == '|' or prev_ch == '&' or type_brace_depth > 0)) {
                        type_brace_depth += 1;
                    } else if (type_brace_depth == 0) {
                        try out.appendSlice(allocator, "{ 0x7A573A74;");
                        i += 1;
                        pending = false;
                        continue;
                    }
                } else if (ch == '}' and type_brace_depth > 0) {
                    type_brace_depth -= 1;
                }
            }
        }
        try out.append(allocator, ch);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn readExact(io: std.Io, file: std.Io.File, dst: []u8) !void {
    var filled: usize = 0;
    while (filled < dst.len) {
        const n = try file.readStreaming(io, &.{dst[filled..]});
        if (n == 0) return error.UnexpectedEndOfStream;
        filled += n;
    }
}

fn extractJsonErrorSummary(allocator: std.mem.Allocator, obj: std.json.ObjectMap) !struct { code: []u8, message: []u8 } {
    var msg: std.ArrayListUnmanaged(u8) = .empty;
    errdefer msg.deinit(allocator);
    var first_code: []const u8 = "r05-frontend-reject";

    if (obj.get("code")) |cv| {
        if (cv == .string and cv.string.len > 0) first_code = cv.string;
    }
    if (obj.get("diagnostics")) |dv| {
        if (dv == .array and dv.array.items.len > 0) {
            for (dv.array.items, 0..) |d, i| {
                if (d != .object) continue;
                if (i > 0) try msg.appendSlice(allocator, "; ");
                const dc = if (d.object.get("code")) |c| (if (c == .string) c.string else "diag") else "diag";
                const dm = if (d.object.get("message")) |m| (if (m == .string) m.string else "") else "";
                if (i == 0 and dc.len > 0) first_code = dc;
                try msg.print(allocator, "{s}: {s}", .{ dc, dm });
            }
        }
    }
    if (msg.items.len == 0) {
        if (obj.get("message")) |mv| {
            if (mv == .string and mv.string.len > 0) {
                try msg.print(allocator, "{s}: {s}", .{ first_code, mv.string });
            }
        }
    }
    if (msg.items.len == 0) {
        try msg.appendSlice(allocator, "r05-frontend-reject: unknown frontend error");
    }
    return .{
        .code = try allocator.dupe(u8, first_code),
        .message = try msg.toOwnedSlice(allocator),
    };
}
