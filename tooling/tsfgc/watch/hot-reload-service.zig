// SPDX-License-Identifier: MIT
//! Native 3-Phase Atomic Batch Hot-Reload Watch Service (`tsfgc watch` / `tsfgc service`):
//!   - Recursive directory-tree watcher with 80 ms sliding quiet-period debounce (`DirectoryTreeWatcher` + `DebounceWindow`)
//!   - Reverse import dependency expansion (`ReverseImportGraph`) + single `fe.invalidatePaths` batch
//!   - Persistent `tsfg-frontend --serve-native` (`TSFGIPC1`) + reusable `TsfgCoreIrContext`
//!   - Phase 1/2: single atomic `patch_batch_stage` (verify `.tbc` ONCE) + `commit_pending_hot_reload` RPC
//!   - Phase 3: background thread incremental native patch (`--emit-only-fn-ids` + LLD + `cellMap`) -> single atomic `patch_batch_native` RPC (`openLibrary` ONCE)
//!   - Wired `ModuleReloadTx` (`module-tx.zig`) + `.tmeta` `@component` schema diff (`ecs-schema-diff.zig`)
//!   - Live `.tmeta` parameter tweak file watcher (`--tweak-file` -> `tweak_components` JSON-RPC)
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("../args.zig");
const ju = @import("../json-util.zig");
const paths = @import("../paths.zig");
const fe_mod = @import("../frontend-client.zig");
const core_mod = @import("../core-ir-bridge.zig");
const aot_mod = @import("../aot-linker.zig");
const diff_mod = @import("hir-contract-diff.zig");
const ecs_diff_mod = @import("ecs-schema-diff.zig");
const tx_mod = @import("module-tx.zig");
const tweak_mod = @import("tweak-rpc.zig");
const watcher_mod = @import("workspace-watcher.zig");

pub const RuntimeServeConn = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    mutex: std.Io.Mutex = .init,
    rpc_seq: u64 = 1,

    pub fn spawn(
        allocator: std.mem.Allocator,
        io: std.Io,
        runtime_exe: []const u8,
        base_bc_path: []const u8,
        static_schema_hash: []const u8,
        manifest_path: []const u8,
        init_fn_indices: []const u32,
        tmeta_path: ?[]const u8,
    ) !struct { conn: RuntimeServeConn, ready_line: []u8 } {
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{
            runtime_exe,
            "--serve",
            base_bc_path,
            "--static-schema",
            static_schema_hash,
            "--functions-manifest",
            manifest_path,
        });
        var init_joined: ?[]u8 = null;
        defer if (init_joined) |s| allocator.free(s);
        if (init_fn_indices.len > 0) {
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            defer buf.deinit(allocator);
            for (init_fn_indices, 0..) |idx, i| {
                if (i > 0) try buf.append(allocator, ',');
                try buf.print(allocator, "{d}", .{idx});
            }
            init_joined = try buf.toOwnedSlice(allocator);
            try argv.appendSlice(allocator, &.{ "--init-fns", init_joined.? });
        }
        if (tmeta_path) |tp| {
            try argv.appendSlice(allocator, &.{ "--tmeta", tp });
        }

        var child = try std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .create_no_window = true,
        });
        errdefer child.kill(io);

        var conn = RuntimeServeConn{ .allocator = allocator, .io = io, .child = child };
        const ready = try conn.readLineAlloc();
        return .{ .conn = conn, .ready_line = ready };
    }

    pub fn nextRpcSeq(self: *RuntimeServeConn) !u64 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const seq = self.rpc_seq;
        self.rpc_seq += 1;
        return seq;
    }

    pub fn sendLineAlloc(self: *RuntimeServeConn, json_line: []const u8) ![]u8 {
        return self.sendLineWithAllocator(self.allocator, json_line);
    }

    pub fn sendLineWithAllocator(self: *RuntimeServeConn, out_alloc: std.mem.Allocator, json_line: []const u8) ![]u8 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const sin = self.child.stdin orelse return error.RuntimeClosed;
        try sin.writeStreamingAll(self.io, json_line);
        try sin.writeStreamingAll(self.io, "\n");
        return self.readLineWithAllocator(out_alloc);
    }

    fn readLineAlloc(self: *RuntimeServeConn) ![]u8 {
        return self.readLineWithAllocator(self.allocator);
    }

    const MAX_RPC_LINE_BYTES: usize = 16 * 1024 * 1024;

    fn readLineWithAllocator(self: *RuntimeServeConn, out_alloc: std.mem.Allocator) ![]u8 {
        const sout = self.child.stdout orelse return error.RuntimeClosed;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(out_alloc);
        var one: [1]u8 = undefined;
        while (true) {
            const n = try sout.readStreaming(self.io, &.{&one});
            if (n == 0) {
                if (buf.items.len > 0) break;
                return error.RuntimeExited;
            }
            if (one[0] == '\n') break;
            if (one[0] != '\r') {
                if (buf.items.len >= MAX_RPC_LINE_BYTES) return error.LineTooLong;
                try buf.append(out_alloc, one[0]);
            }
        }
        return buf.toOwnedSlice(out_alloc);
    }

    pub fn stop(self: *RuntimeServeConn) void {
        if (self.child.stdin) |*sin| {
            sin.writeStreamingAll(self.io, "{\"op\":\"shutdown\"}\n") catch {};
            sin.close(self.io);
            self.child.stdin = null;
        }
        if (self.child.stdout) |*sout| {
            sout.close(self.io);
            self.child.stdout = null;
        }
        _ = self.child.wait(self.io) catch {
            self.child.kill(self.io);
        };
    }
};

fn writeStdoutLocked(mu: *std.Io.Mutex, io: std.Io, bytes: []const u8) void {
    mu.lock(io) catch return;
    defer mu.unlock(io);
    ju.writeStdout(io, bytes) catch {};
}

fn writeStderrLocked(mu: *std.Io.Mutex, io: std.Io, bytes: []const u8) void {
    mu.lock(io) catch return;
    defer mu.unlock(io);
    ju.writeStderr(io, bytes) catch {};
}

fn extractContractDiagCode(err_msg: []const u8) ?[]const u8 {
    const known = [_][]const u8{
        "r03-effect-no-gc",
        "r03-effect-no-alloc",
        "r03-effect-no-host-io",
        "r03-span-escape",
        "r09-signature-mismatch",
        "r09-capture-layout-mismatch",
        "r09-effect-mismatch",
        "r09-static-schema-mismatch",
        "r09-export-removed",
        "r10-ecs-schema-incompatible",
        "r10-ecs-component-removed",
    };
    for (known) |code| {
        if (std.mem.indexOf(u8, err_msg, code) != null) return code;
    }
    return null;
}

fn emitTweakFileUpdate(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_mu: *std.Io.Mutex,
    conn: *RuntimeServeConn,
    tw_raw: []const u8,
) void {
    const seq = conn.nextRpcSeq() catch |err| {
        const eev = std.fmt.allocPrint(allocator, "{{\"event\":\"tmeta-tweak-error\",\"message\":\"{s}\"}}\n", .{@errorName(err)}) catch return;
        defer allocator.free(eev);
        writeStderrLocked(stdout_mu, io, eev);
        return;
    };
    const rpc_line = tweak_mod.buildTweakRpcLineAlloc(allocator, seq, tw_raw) catch |err| {
        const eev = std.fmt.allocPrint(allocator, "{{\"event\":\"tmeta-tweak-error\",\"message\":\"{s}\"}}\n", .{@errorName(err)}) catch return;
        defer allocator.free(eev);
        writeStderrLocked(stdout_mu, io, eev);
        return;
    };
    defer allocator.free(rpc_line);

    const resp = conn.sendLineAlloc(rpc_line) catch |err| {
        const eev = std.fmt.allocPrint(allocator, "{{\"event\":\"tmeta-tweak-error\",\"message\":\"{s}\"}}\n", .{@errorName(err)}) catch return;
        defer allocator.free(eev);
        writeStderrLocked(stdout_mu, io, eev);
        return;
    };
    defer allocator.free(resp);

    const tev = tweak_mod.formatTweakEventLineAlloc(allocator, resp) catch return;
    defer allocator.free(tev);
    writeStdoutLocked(stdout_mu, io, tev);
}

fn emitRejectionsEvent(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_mu: *std.Io.Mutex,
    contract_rejections: []const diff_mod.Rejection,
    ecs_rejections: []const ecs_diff_mod.SchemaRejection,
) !void {
    var rej: std.ArrayListUnmanaged(u8) = .empty;
    defer rej.deinit(allocator);
    try rej.appendSlice(allocator, "{\"event\":\"hot-reload\",\"status\":\"rejected\",\"rejected\":[");
    var emitted: usize = 0;
    for (contract_rejections) |r| {
        if (emitted > 0) try rej.append(allocator, ',');
        emitted += 1;
        try rej.appendSlice(allocator, "{\"fn\":");
        try ju.appendJsonString(&rej, allocator, r.fn_name);
        try rej.appendSlice(allocator, ",\"hirId\":");
        try ju.appendJsonString(&rej, allocator, r.hir_id);
        try rej.appendSlice(allocator, ",\"code\":");
        try ju.appendJsonString(&rej, allocator, r.code);
        try rej.appendSlice(allocator, ",\"message\":");
        try ju.appendJsonString(&rej, allocator, r.message);
        try rej.append(allocator, '}');
    }
    for (ecs_rejections) |er| {
        if (emitted > 0) try rej.append(allocator, ',');
        emitted += 1;
        try rej.appendSlice(allocator, "{\"fn\":");
        try ju.appendJsonString(&rej, allocator, er.component_name);
        try rej.appendSlice(allocator, ",\"hirId\":");
        try ju.appendJsonString(&rej, allocator, er.field_name);
        try rej.appendSlice(allocator, ",\"code\":");
        try ju.appendJsonString(&rej, allocator, er.code);
        try rej.appendSlice(allocator, ",\"message\":");
        try ju.appendJsonString(&rej, allocator, er.message);
        try rej.append(allocator, '}');
    }
    try rej.appendSlice(allocator, "]}\n");
    writeStdoutLocked(stdout_mu, io, rej.items);
}

fn tmetaDefinesAnyComponents(allocator: std.mem.Allocator, tmeta_bytes: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = std.json.parseFromSlice(std.json.Value, a, tmeta_bytes, .{}) catch return false;
    if (parsed.value != .object) return false;
    var root = parsed.value.object;
    if (root.get("family")) |fv| {
        if (fv == .string and std.mem.eql(u8, fv.string, "tsfg.tmeta")) {
            const pay_v = root.get("payload") orelse return false;
            if (pay_v != .string) return false;
            const inner = std.json.parseFromSlice(std.json.Value, a, pay_v.string, .{}) catch return false;
            if (inner.value != .object) return false;
            root = inner.value.object;
        }
    }
    if (root.get("components")) |cv| {
        if (cv == .array and cv.array.items.len > 0) return true;
    }
    if (root.get("types")) |tv| {
        if (tv == .array) {
            for (tv.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;
                if (obj.get("isComponent")) |v| {
                    if (v == .bool and v.bool) return true;
                }
                if (obj.get("kind")) |v| {
                    if (v == .string and std.mem.eql(u8, v.string, "component")) return true;
                }
                if (obj.get("componentId") != null) return true;
            }
        }
    }
    return false;
}

fn rebuildReverseGraphFromWatcher(
    allocator: std.mem.Allocator,
    io: std.Io,
    tree_watcher: *const watcher_mod.DirectoryTreeWatcher,
    rev_graph: *watcher_mod.ReverseImportGraph,
) !void {
    const tracked = try tree_watcher.listTrackedTsFilesAlloc(allocator);
    defer {
        for (tracked) |p| allocator.free(p);
        allocator.free(tracked);
    }
    const views = try allocator.alloc([]const u8, tracked.len);
    defer allocator.free(views);
    for (tracked, 0..) |p, i| views[i] = p;
    try rev_graph.rebuildFromFiles(io, views);
}

pub fn runWatchServiceCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.WatchOpts,
) !u8 {
    const t_start = std.Io.Timestamp.now(io, .awake);
    const work_base = try sdk.tempDirAlloc("tsfg-watch");
    defer allocator.free(work_base);

    if (opts.watch_file == null) {
        try std.Io.Dir.cwd().createDirPath(io, work_base);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(allocator);
        try out.appendSlice(allocator, "{\"status\":\"ready\",\"service\":\"tsfg-compiler-service\",\"workRoot\":");
        try ju.appendJsonString(&out, allocator, work_base);
        try out.print(allocator, ",\"fastLink\":{s},\"debounceMs\":{d}", .{
            if (opts.fast_link) "true" else "false",
            opts.debounce_ms,
        });
        if (opts.timings) {
            const tm = ju.StageTimingsNs{ .total_ns = ju.elapsedNs(t_start, io) };
            try out.appendSlice(allocator, ",\"timingsMs\":");
            try tm.appendJson(&out, allocator);
        }
        try out.appendSlice(allocator, "}\n");
        try ju.writeStdout(io, out.items);
        return 0;
    }

    const abs_watch = try ju.resolvePathAlloc(allocator, io, opts.watch_file.?);
    defer allocator.free(abs_watch);
    if (!ju.fileExists(io, abs_watch)) {
        const em = try std.fmt.allocPrint(allocator, "r01-d-input: file not found '{s}'\n", .{opts.watch_file.?});
        defer allocator.free(em);
        try ju.writeStderr(io, em);
        return 2;
    }
    var abs_tweak: ?[]u8 = null;
    defer if (abs_tweak) |p| allocator.free(p);
    if (opts.tweak_file) |tf| {
        abs_tweak = try ju.resolvePathAlloc(allocator, io, tf);
        if (!ju.fileExists(io, abs_tweak.?)) {
            const em = try std.fmt.allocPrint(allocator, "r01-d-input: tweak file not found '{s}'\n", .{tf});
            defer allocator.free(em);
            try ju.writeStderr(io, em);
            return 2;
        }
    }
    var abs_tmeta: ?[]u8 = null;
    defer if (abs_tmeta) |p| allocator.free(p);
    if (opts.tmeta_file) |tmf| {
        abs_tmeta = try ju.resolvePathAlloc(allocator, io, tmf);
        if (!ju.fileExists(io, abs_tmeta.?)) {
            const em = try std.fmt.allocPrint(allocator, "r01-d-input: tmeta file not found '{s}'\n", .{tmf});
            defer allocator.free(em);
            try ju.writeStderr(io, em);
            return 2;
        }
    }

    const sess_dir = try std.fmt.allocPrint(allocator, "{s}/sess_{d}_{x}", .{
        work_base,
        rt.platform.currentProcessId(),
        @as(u64, @bitCast(rt.platform.monotonicTicks())),
    });
    defer allocator.free(sess_dir);
    try std.Io.Dir.cwd().createDirPath(io, sess_dir);

    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();

    const watch_root = std.fs.path.dirname(abs_watch) orelse ".";

    // Initial compile
    var fe_res = try fe.compile(.{
        .project_root = watch_root,
        .root_file = abs_watch,
        .prefer_binary_hir = true,
    });
    defer fe_res.deinit();
    if (!fe_res.ok) {
        try ju.writeStderr(io, fe_res.error_message);
        try ju.writeStderr(io, "\n");
        return 2;
    }

    const t_bc0 = std.Io.Timestamp.now(io, .awake);
    var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
        .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA,
        .bytecode_version = 3,
    });
    defer core_out.deinit();
    const bc0_ns = ju.elapsedNs(t_bc0, io);

    if (core_out.status != 0 or core_out.bytecode.len == 0 or core_out.tmeta.len == 0) {
        try ju.writeStderr(io, if (core_out.error_utf8.len > 0) core_out.error_utf8 else "tsfgc watch: initial compile failed");
        try ju.writeStderr(io, "\n");
        return 2;
    }

    var base_snap = try diff_mod.parseModuleSnapshotFromTmeta(allocator, core_out.tmeta);
    defer base_snap.deinit();
    var prev_snap = try diff_mod.parseModuleSnapshotFromTmeta(allocator, core_out.tmeta);
    defer prev_snap.deinit();
    var prev_bc = try allocator.dupe(u8, core_out.bytecode);
    defer allocator.free(prev_bc);
    var prev_tmeta = try allocator.dupe(u8, core_out.tmeta);
    defer allocator.free(prev_tmeta);

    const base_bc_path = try std.fs.path.join(allocator, &.{ sess_dir, "base.tbc" });
    defer allocator.free(base_bc_path);
    try ju.writeFileBytes(io, base_bc_path, core_out.bytecode);

    const manifest_json = try diff_mod.buildRuntimeManifestJsonAlloc(allocator, &base_snap);
    defer allocator.free(manifest_json);
    const manifest_path = try std.fs.path.join(allocator, &.{ sess_dir, "functions_manifest.json" });
    defer allocator.free(manifest_path);
    try ju.writeFileBytes(io, manifest_path, manifest_json);

    const rt_exe = try sdk.resolveRuntimeExeAlloc(null);
    defer allocator.free(rt_exe);

    var spawned = RuntimeServeConn.spawn(
        allocator,
        io,
        rt_exe,
        base_bc_path,
        base_snap.static_schema_hash,
        manifest_path,
        base_snap.init_fn_indices,
        abs_tmeta,
    ) catch |err| {
        const em = try std.fmt.allocPrint(allocator, "tsfgc watch: failed to spawn '{s} --serve': {s}\n", .{ rt_exe, @errorName(err) });
        defer allocator.free(em);
        try ju.writeStderr(io, em);
        return 2;
    };
    defer spawned.conn.stop();
    defer allocator.free(spawned.ready_line);

    var stdout_mu: std.Io.Mutex = .init;

    // Seed recursive directory-tree watcher, reverse import graph, and 80ms sliding debounce window
    var tree_watcher = try watcher_mod.DirectoryTreeWatcher.init(allocator, &.{watch_root});
    defer tree_watcher.deinit();
    try tree_watcher.seedInitial(io);

    var rev_graph = watcher_mod.ReverseImportGraph.init(allocator);
    defer rev_graph.deinit();
    try rebuildReverseGraphFromWatcher(allocator, io, &tree_watcher, &rev_graph);

    var debouncer = watcher_mod.DebounceWindow.init(allocator, opts.debounce_ms);
    defer debouncer.deinit();

    // Emit initial watching banner matching `tooling/cli/commands.mjs` + additive S5 debounce metadata
    {
        var banner: std.ArrayListUnmanaged(u8) = .empty;
        defer banner.deinit(allocator);
        try banner.appendSlice(allocator, "{\"status\":\"watching\",\"file\":");
        try ju.appendJsonString(&banner, allocator, abs_watch);
        try banner.appendSlice(allocator, ",\"tier\":");
        try ju.appendJsonString(&banner, allocator, opts.tier);
        try banner.print(allocator, ",\"fastLink\":{s},\"debounceMs\":{d},\"watchedFiles\":{d},\"tweakFile\":", .{
            if (opts.fast_link) "true" else "false",
            opts.debounce_ms,
            tree_watcher.fileCount(),
        });
        if (abs_tweak) |twp| try ju.appendJsonString(&banner, allocator, twp) else try banner.appendSlice(allocator, "null");
        try banner.appendSlice(allocator, ",\"tmetaFile\":");
        if (abs_tmeta) |tmp| try ju.appendJsonString(&banner, allocator, tmp) else try banner.appendSlice(allocator, "null");
        if (opts.timings) {
            const tm = ju.StageTimingsNs{
                .frontend_snapshot_ns = fe_res.frontend_snapshot_ns,
                .hir_core_ir_ns = fe_res.hir_compile_ns,
                .bytecode_emit_ns = bc0_ns,
                .total_ns = ju.elapsedNs(t_start, io),
            };
            try banner.appendSlice(allocator, ",\"timingsMs\":");
            try tm.appendJson(&banner, allocator);
        }
        try banner.print(allocator, ",\"runtime\":{s}}}\n", .{spawned.ready_line});
        writeStdoutLocked(&stdout_mu, io, banner.items);
    }

    var last_tweak_hash: ?[]u8 = null;
    defer if (last_tweak_hash) |h| allocator.free(h);
    if (abs_tweak) |twp| {
        if (ju.readFileAlloc(allocator, io, twp, 2 * 1024 * 1024)) |tw_raw| {
            defer allocator.free(tw_raw);
            last_tweak_hash = try ju.sha256HexAlloc(allocator, tw_raw);
            emitTweakFileUpdate(allocator, io, &stdout_mu, &spawned.conn, tw_raw);
        } else |_| {}
    }

    var code_version: u64 = 1;
    var static_epoch: u64 = 1;
    var patch_seq: u64 = 0;
    var edit_gen = std.atomic.Value(u64).init(0);
    var bg_thread: ?std.Thread = null;
    var bg_job: ?*BgNativeJob = null;
    defer {
        _ = edit_gen.fetchAdd(1, .acq_rel);
        joinAndFreeBgJob(allocator, &bg_thread, &bg_job);
    }

    const scan_tick_ms: u64 = @max(@min(if (opts.debounce_ms > 0) opts.debounce_ms / 4 else 15, 20), 5);
    const t_origin = std.Io.Timestamp.now(io, .awake);

    // Watch loop: recursive directory-tree scan + sliding quiet-period debounce window
    while (true) {
        io.sleep(.fromMilliseconds(@intCast(scan_tick_ms)), .awake) catch break;
        const now_ns = ju.elapsedNs(t_origin, io);

        // 1. Scan directory tree for `.ts` / manifest changes and feed sliding debounce window
        var delta = tree_watcher.scanDeltaAlloc(io, allocator) catch null;
        if (delta) |*d| {
            defer d.deinit(allocator);
            for (d.changed_paths) |cp| debouncer.recordChange(cp, now_ns) catch {};
        }

        // 2. Check if sliding debounce quiet window has expired -> process ONE coalesced batch
        var batch_opt = debouncer.flushAlloc(allocator, now_ns) catch null;
        if (batch_opt) |*batch| {
            defer batch.deinit(allocator);

            try rebuildReverseGraphFromWatcher(allocator, io, &tree_watcher, &rev_graph);

            const changed_views = try allocator.alloc([]const u8, batch.paths.len);
            defer allocator.free(changed_views);
            for (batch.paths, 0..) |p, i| changed_views[i] = p;

            const affected = try rev_graph.expandAffectedModulesAlloc(allocator, changed_views);
            defer {
                for (affected) |p| allocator.free(p);
                allocator.free(affected);
            }

            // Invalidate ALL coalesced paths in one frontend IPC round-trip
            try fe.invalidatePaths(changed_views);

            const t_upd = std.Io.Timestamp.now(io, .awake);
            var upd_fe = try fe.compile(.{ .project_root = watch_root, .root_file = abs_watch, .prefer_binary_hir = true });
            defer upd_fe.deinit();
            if (!upd_fe.ok) {
                logPhaseError(allocator, io, &stdout_mu, "frontend", upd_fe.error_message);
                continue;
            }

            const t_pbc = std.Io.Timestamp.now(io, .awake);
            var upd_core = try bridge.compileHir(upd_fe.hir_payload, upd_fe.is_binary_hir, .{
                .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA,
                .bytecode_version = 3,
                .code_version = @intCast(code_version + 1),
            });
            defer upd_core.deinit();
            const pbc_ns = ju.elapsedNs(t_pbc, io);

            if (upd_core.status != 0 or upd_core.bytecode.len == 0 or upd_core.tmeta.len == 0) {
                const err_txt = if (upd_core.error_utf8.len > 0) upd_core.error_utf8 else "core-ir compilation failed";
                if (extractContractDiagCode(err_txt)) |diag_code| {
                    var rej: std.ArrayListUnmanaged(u8) = .empty;
                    defer rej.deinit(allocator);
                    try rej.appendSlice(allocator, "{\"event\":\"hot-reload\",\"status\":\"rejected\",\"rejected\":[{\"fn\":\"module\",\"code\":");
                    try ju.appendJsonString(&rej, allocator, diag_code);
                    try rej.appendSlice(allocator, ",\"message\":");
                    try ju.appendJsonString(&rej, allocator, err_txt);
                    try rej.appendSlice(allocator, "}]}\n");
                    writeStdoutLocked(&stdout_mu, io, rej.items);
                } else {
                    logPhaseError(allocator, io, &stdout_mu, "core-ir", err_txt);
                }
                continue;
            }

            var new_snap = diff_mod.parseModuleSnapshotFromTmeta(allocator, upd_core.tmeta) catch |err| {
                logPhaseError(allocator, io, &stdout_mu, "tmeta", @errorName(err));
                continue;
            };
            var keep_new_snap = false;
            defer if (!keep_new_snap) new_snap.deinit();

            var diff = try diff_mod.diffModuleContractsWithBytecode(allocator, &base_snap, &prev_snap, prev_bc, &new_snap, upd_core.bytecode);
            defer diff.deinit();

            var ecs_diff = try ecs_diff_mod.diffTmetaComponents(allocator, prev_tmeta, upd_core.tmeta);
            defer ecs_diff.deinit();

            const mode = tx_mod.classifyBatchReloadMode(&diff, &ecs_diff, opts.allow_schema_migration);

            switch (mode) {
                .rejected => {
                    try emitRejectionsEvent(allocator, io, &stdout_mu, diff.rejections, ecs_diff.rejections);
                    continue;
                },
                .unchanged => {
                    const unch = try std.fmt.allocPrint(allocator, "{{\"event\":\"hot-reload\",\"status\":\"unchanged\",\"appliedCount\":0,\"codeVersion\":{d},\"batchGeneration\":{d}}}\n", .{ code_version, batch.generation });
                    defer allocator.free(unch);
                    writeStdoutLocked(&stdout_mu, io, unch);
                    continue;
                },
                .multi_module_reload_plan => {
                    // Cancel any in-flight background native patch before schema migration
                    _ = edit_gen.fetchAdd(1, .acq_rel);
                    joinAndFreeBgJob(allocator, &bg_thread, &bg_job);
                    patch_seq += 1;
                    const mig_bc = try std.fmt.allocPrint(allocator, "{s}/migrate_v{d}.tbc", .{ sess_dir, patch_seq });
                    defer allocator.free(mig_bc);
                    try ju.writeFileBytes(io, mig_bc, upd_core.bytecode);

                    const mig_tmeta = try std.fmt.allocPrint(allocator, "{s}/migrate_v{d}.tmeta", .{ sess_dir, patch_seq });
                    defer allocator.free(mig_tmeta);
                    try ju.writeFileBytes(io, mig_tmeta, upd_core.tmeta);

                    var tx_res = try tx_mod.executeModuleReloadTx(allocator, &spawned.conn, mig_bc, &new_snap, diff.preserve_slots, static_epoch + 1, mig_tmeta);
                    defer tx_res.deinit(allocator);

                    if (!tx_res.committed) {
                        const err_s = tx_mod.extractRpcErrorAlloc(allocator, tx_res.response_json) catch try allocator.dupe(u8, "migration-failed");
                        defer allocator.free(err_s);
                        var rej: std.ArrayListUnmanaged(u8) = .empty;
                        defer rej.deinit(allocator);
                        try rej.print(allocator, "{{\"event\":\"hot-reload\",\"status\":\"rejected\",\"phase\":\"{s}\",\"staticEpoch\":{d},\"error\":", .{ tx_res.phase, tx_res.static_epoch });
                        try ju.appendJsonString(&rej, allocator, err_s);
                        try rej.appendSlice(allocator, "}\n");
                        writeStdoutLocked(&stdout_mu, io, rej.items);
                        continue;
                    }

                    static_epoch = tx_res.static_epoch;
                    code_version = 1;
                    base_snap.deinit();
                    base_snap = try diff_mod.parseModuleSnapshotFromTmeta(allocator, upd_core.tmeta);
                    prev_snap.deinit();
                    prev_snap = new_snap;
                    keep_new_snap = true;
                    allocator.free(prev_bc);
                    prev_bc = try allocator.dupe(u8, upd_core.bytecode);
                    allocator.free(prev_tmeta);
                    prev_tmeta = try allocator.dupe(u8, upd_core.tmeta);

                    const mev = try std.fmt.allocPrint(allocator, "{{\"event\":\"hot-reload\",\"status\":\"migrated\",\"staticEpoch\":{d},\"batchGeneration\":{d},\"affectedModules\":{d}}}\n", .{ static_epoch, batch.generation, @max(affected.len, 1) });
                    defer allocator.free(mev);
                    writeStdoutLocked(&stdout_mu, io, mev);
                    continue;
                },
                .fast_path_slot_swap => {},
            }

            // Cancel any prior in-flight background native patch before starting a new edit generation
            const gen = edit_gen.fetchAdd(1, .acq_rel) + 1;
            joinAndFreeBgJob(allocator, &bg_thread, &bg_job);

            patch_seq += 1;
            const mod_count: u32 = @intCast(@max(affected.len, 1));
            const cell_map = try diff_mod.buildCellMapAlloc(allocator, &base_snap, &new_snap);
            var transfer_cell_map = false;
            defer if (!transfer_cell_map) allocator.free(cell_map);

            const patch_tmeta = try std.fmt.allocPrint(allocator, "{s}/patch_v{d}.tmeta", .{ sess_dir, patch_seq });
            defer allocator.free(patch_tmeta);
            try ju.writeFileBytes(io, patch_tmeta, upd_core.tmeta);
            const effective_patch_tmeta: []const u8 = if (abs_tmeta) |ext_tmeta|
                (if (!tmetaDefinesAnyComponents(allocator, upd_core.tmeta)) ext_tmeta else patch_tmeta)
            else
                patch_tmeta;

            if (std.mem.eql(u8, opts.tier, "native")) {
                code_version += 1;
                const native_ver = code_version;
                const targets_copy = try copyBgTargets(allocator, diff.changed);
                defer {
                    for (targets_copy) |*t| t.deinit(allocator);
                    allocator.free(targets_copy);
                }
                const job_tag = try std.fmt.allocPrint(allocator, "hot_v{d}", .{patch_seq});
                defer allocator.free(job_tag);
                const applied_native = executeNativeBatchPatch(.{
                    .allocator = allocator, .io = io, .sdk = sdk, .conn = &spawned.conn,
                    .stdout_mu = &stdout_mu, .edit_gen = &edit_gen, .my_gen = gen,
                    .watch_path = abs_watch, .sess_dir = sess_dir, .tag = job_tag,
                    .static_schema_hash = new_snap.static_schema_hash, .abi_hash = base_snap.abi_hash,
                    .tmeta_path = effective_patch_tmeta,
                    .hir_payload = upd_fe.hir_payload, .is_binary_hir = upd_fe.is_binary_hir,
                    .code_version = native_ver, .tx_id = batch.generation, .module_count = mod_count,
                    .fast_link = opts.fast_link, .emit_timings = opts.timings,
                    .targets = targets_copy, .cell_map = cell_map,
                }, &bridge);
                if (applied_native > 0) {
                    prev_snap.deinit();
                    prev_snap = new_snap;
                    keep_new_snap = true;
                    allocator.free(prev_bc);
                    prev_bc = try allocator.dupe(u8, upd_core.bytecode);
                    allocator.free(prev_tmeta);
                    prev_tmeta = try allocator.dupe(u8, upd_core.tmeta);
                }
                continue;
            }

            // Phase 1/2: SINGLE atomic `patch_batch_stage` + `commit_pending_hot_reload` RPC (verify `.tbc` ONCE!)
            code_version += 1;
            const bc_ver = code_version;
            const patch_bc = try std.fmt.allocPrint(allocator, "{s}/patch_v{d}.tbc", .{ sess_dir, patch_seq });
            defer allocator.free(patch_bc);
            try ju.writeFileBytes(io, patch_bc, upd_core.bytecode);

            const batch_refs = try allocator.alloc(tx_mod.BatchTargetRef, diff.changed.len);
            defer allocator.free(batch_refs);
            for (diff.changed, 0..) |t, i| {
                batch_refs[i] = .{
                    .hir_id = t.hir_id,
                    .name = t.name,
                    .base_fn_idx = t.base_fn_idx,
                    .patch_fn_idx = t.patch_fn_idx,
                    .sig_hash = t.sig_hash,
                    .effect_hash = t.effect_hash,
                    .capture_layout_hash = t.capture_layout_hash,
                };
            }

            const stage_rpc = try tx_mod.buildPatchBatchStageJsonAlloc(
                allocator,
                batch.generation,
                patch_bc,
                batch_refs,
                new_snap.static_schema_hash,
                base_snap.abi_hash,
                bc_ver,
                mod_count,
                effective_patch_tmeta,
                false,
            );
            defer allocator.free(stage_rpc);

            var applied_count: usize = 0;
            var committed_batch_id: u64 = 0;
            var last_rpc_err: ?[]u8 = null;
            defer if (last_rpc_err) |e| allocator.free(e);

            if (spawned.conn.sendLineAlloc(stage_rpc)) |stage_resp| {
                defer allocator.free(stage_resp);
                if (tx_mod.isRpcOk(allocator, stage_resp)) {
                    const commit_rpc = try tx_mod.buildCommitPendingJsonAlloc(allocator);
                    defer allocator.free(commit_rpc);
                    if (spawned.conn.sendLineAlloc(commit_rpc)) |commit_resp| {
                        defer allocator.free(commit_resp);
                        if (tx_mod.isRpcOk(allocator, commit_resp)) {
                            applied_count = @intCast(tx_mod.extractRpcU64Field(allocator, commit_resp, "appliedCount") orelse diff.changed.len);
                            committed_batch_id = tx_mod.extractRpcU64Field(allocator, commit_resp, "batchId") orelse batch.generation;
                        } else {
                            last_rpc_err = tx_mod.extractRpcErrorAlloc(allocator, commit_resp) catch null;
                        }
                    } else |err| {
                        last_rpc_err = allocator.dupe(u8, @errorName(err)) catch null;
                    }
                } else {
                    last_rpc_err = tx_mod.extractRpcErrorAlloc(allocator, stage_resp) catch null;
                }
            } else |err| {
                last_rpc_err = allocator.dupe(u8, @errorName(err)) catch null;
            }

            if (applied_count == 0) {
                var rej: std.ArrayListUnmanaged(u8) = .empty;
                defer rej.deinit(allocator);
                try rej.print(allocator, "{{\"event\":\"hot-reload\",\"status\":\"rejected\",\"appliedCount\":0,\"codeVersion\":{d},\"tier\":\"patch_bytecode\",\"error\":", .{bc_ver});
                try ju.appendJsonString(&rej, allocator, last_rpc_err orelse "runtime-rejected-patch-batch-stage");
                try rej.appendSlice(allocator, "}\n");
                writeStdoutLocked(&stdout_mu, io, rej.items);
                continue;
            }

            // Commit newly patched bytecode as latest active snapshot
            prev_snap.deinit();
            prev_snap = new_snap;
            keep_new_snap = true;
            allocator.free(prev_bc);
            prev_bc = try allocator.dupe(u8, upd_core.bytecode);
            allocator.free(prev_tmeta);
            prev_tmeta = try allocator.dupe(u8, upd_core.tmeta);

            // Emit Phase 1/2 event BEFORE spawning Phase 3 background native thread
            {
                var ev: std.ArrayListUnmanaged(u8) = .empty;
                defer ev.deinit(allocator);
                try ev.print(allocator, "{{\"event\":\"hot-reload\",\"status\":\"patched\",\"appliedCount\":{d},\"changedFunctions\":[", .{applied_count});
                for (diff.changed, 0..) |t, ci| {
                    if (ci > 0) try ev.append(allocator, ',');
                    try ju.appendJsonString(&ev, allocator, t.name);
                }
                try ev.print(allocator, "],\"codeVersion\":{d},\"tier\":\"patch_bytecode\",\"batchId\":{d},\"batchGeneration\":{d},\"verifiedModules\":1", .{
                    bc_ver,
                    committed_batch_id,
                    batch.generation,
                });
                if (opts.timings) {
                    const tm = ju.StageTimingsNs{
                        .frontend_snapshot_ns = upd_fe.frontend_snapshot_ns,
                        .hir_core_ir_ns = upd_fe.hir_compile_ns,
                        .bytecode_emit_ns = pbc_ns,
                        .total_ns = ju.elapsedNs(t_upd, io),
                    };
                    try ev.appendSlice(allocator, ",\"timingsMs\":");
                    try tm.appendJson(&ev, allocator);
                }
                try ev.appendSlice(allocator, "}\n");
                writeStdoutLocked(&stdout_mu, io, ev.items);
            }

            // Phase 3 non-blocking background atomic native batch link (`three_phase`)
            // Snapshots immutable `upd_fe.hir_payload` + `patch_tmeta` so bg thread never re-reads live disk!
            if (std.mem.eql(u8, opts.tier, "three_phase")) {
                const job = allocator.create(BgNativeJob) catch null;
                if (job) |j| {
                    const targets_copy = copyBgTargets(allocator, diff.changed) catch blk_fail: {
                        allocator.destroy(j);
                        break :blk_fail null;
                    };
                    if (targets_copy) |tc| {
                        const hir_copy = allocator.dupe(u8, upd_fe.hir_payload) catch blk_hf: {
                            for (tc) |*t| t.deinit(allocator);
                            allocator.free(tc);
                            allocator.destroy(j);
                            break :blk_hf null;
                        };
                        if (hir_copy) |hc| {
                            code_version += 1;
                            const native_ver = code_version;
                            transfer_cell_map = true;
                            j.* = .{
                                .owner_allocator = allocator,
                                .io = io,
                                .sdk = sdk,
                                .conn = &spawned.conn,
                                .stdout_mu = &stdout_mu,
                                .edit_gen = &edit_gen,
                                .my_gen = gen,
                                .watch_path = allocator.dupe(u8, abs_watch) catch "",
                                .sess_dir = allocator.dupe(u8, sess_dir) catch "",
                                .tag = std.fmt.allocPrint(allocator, "hot_v{d}", .{patch_seq}) catch "",
                                .static_schema_hash = allocator.dupe(u8, prev_snap.static_schema_hash) catch "",
                                .abi_hash = allocator.dupe(u8, base_snap.abi_hash) catch "",
                                .tmeta_path = allocator.dupe(u8, effective_patch_tmeta) catch "",
                                .hir_payload = hc,
                                .is_binary_hir = upd_fe.is_binary_hir,
                                .code_version = native_ver,
                                .tx_id = batch.generation,
                                .module_count = mod_count,
                                .fast_link = opts.fast_link,
                                .timings = opts.timings,
                                .targets = tc,
                                .cell_map = cell_map,
                            };
                            if (std.Thread.spawn(.{}, runBgNativePatch, .{j})) |th| {
                                bg_thread = th;
                                bg_job = j;
                            } else |_| {
                                j.deinit();
                                allocator.destroy(j);
                            }
                        }
                    }
                }
            }
        }

        // 3. Check optional `--tweak-file`
        if (abs_tweak) |twp| {
            if (ju.readFileAlloc(allocator, io, twp, 2 * 1024 * 1024)) |tw_raw| {
                defer allocator.free(tw_raw);
                const tw_hash = try ju.sha256HexAlloc(allocator, tw_raw);
                defer allocator.free(tw_hash);
                const changed_tw = if (last_tweak_hash) |lh| !std.mem.eql(u8, lh, tw_hash) else true;
                if (changed_tw) {
                    if (last_tweak_hash) |lh| allocator.free(lh);
                    last_tweak_hash = try allocator.dupe(u8, tw_hash);
                    emitTweakFileUpdate(allocator, io, &stdout_mu, &spawned.conn, tw_raw);
                }
            } else |_| {}
        }
    }

    return 0;
}

const BgTarget = struct {
    hir_id: []u8,
    name: []u8,
    base_fn_idx: u32,
    patch_fn_idx: u32,
    sig_hash: []u8,
    effect_hash: []u8,
    capture_layout_hash: []u8,

    fn deinit(self: *BgTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.hir_id);
        allocator.free(self.name);
        allocator.free(self.sig_hash);
        allocator.free(self.effect_hash);
        allocator.free(self.capture_layout_hash);
    }
};

fn copyBgTargets(allocator: std.mem.Allocator, list: []const diff_mod.ChangedTarget) ![]BgTarget {
    var out: std.ArrayListUnmanaged(BgTarget) = .empty;
    errdefer {
        for (out.items) |*t| t.deinit(allocator);
        out.deinit(allocator);
    }
    for (list) |t| {
        try out.append(allocator, .{
            .hir_id = try allocator.dupe(u8, t.hir_id),
            .name = try allocator.dupe(u8, t.name),
            .base_fn_idx = t.base_fn_idx,
            .patch_fn_idx = t.patch_fn_idx,
            .sig_hash = try allocator.dupe(u8, t.sig_hash),
            .effect_hash = try allocator.dupe(u8, t.effect_hash),
            .capture_layout_hash = try allocator.dupe(u8, t.capture_layout_hash),
        });
    }
    return out.toOwnedSlice(allocator);
}

const BgNativeJob = struct {
    owner_allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    conn: *RuntimeServeConn,
    stdout_mu: *std.Io.Mutex,
    edit_gen: *std.atomic.Value(u64),
    my_gen: u64,
    watch_path: []u8,
    sess_dir: []u8,
    tag: []u8,
    static_schema_hash: []u8,
    abi_hash: []u8,
    tmeta_path: []u8,
    hir_payload: []u8,
    is_binary_hir: bool,
    code_version: u64,
    tx_id: u64,
    module_count: u32,
    fast_link: bool,
    timings: bool,
    targets: []BgTarget,
    cell_map: []u32,

    fn deinit(self: *BgNativeJob) void {
        const a = self.owner_allocator;
        if (self.watch_path.len > 0) a.free(self.watch_path);
        if (self.sess_dir.len > 0) a.free(self.sess_dir);
        if (self.tag.len > 0) a.free(self.tag);
        if (self.static_schema_hash.len > 0) a.free(self.static_schema_hash);
        if (self.abi_hash.len > 0) a.free(self.abi_hash);
        if (self.tmeta_path.len > 0) a.free(self.tmeta_path);
        if (self.hir_payload.len > 0) a.free(self.hir_payload);
        for (self.targets) |*t| t.deinit(a);
        if (self.targets.len > 0) a.free(self.targets);
        if (self.cell_map.len > 0) a.free(self.cell_map);
    }
};

fn joinAndFreeBgJob(allocator: std.mem.Allocator, bg_thread: *?std.Thread, bg_job: *?*BgNativeJob) void {
    if (bg_thread.*) |th| {
        th.join();
        bg_thread.* = null;
    }
    if (bg_job.*) |old_j| {
        old_j.deinit();
        allocator.destroy(old_j);
        bg_job.* = null;
    }
}

fn logPhaseError(allocator: std.mem.Allocator, io: std.Io, stdout_mu: *std.Io.Mutex, phase: []const u8, msg: []const u8) void {
    var ev: std.ArrayListUnmanaged(u8) = .empty;
    defer ev.deinit(allocator);
    ev.print(allocator, "{{\"event\":\"hot-reload-error\",\"phase\":\"{s}\",\"message\":", .{phase}) catch return;
    ju.appendJsonString(&ev, allocator, msg) catch return;
    ev.appendSlice(allocator, "}\n") catch return;
    writeStderrLocked(stdout_mu, io, ev.items);
}

const NativeBatchParams = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    conn: *RuntimeServeConn,
    stdout_mu: *std.Io.Mutex,
    edit_gen: *std.atomic.Value(u64),
    my_gen: u64,
    watch_path: []const u8,
    sess_dir: []const u8,
    tag: []const u8,
    static_schema_hash: []const u8,
    abi_hash: []const u8,
    tmeta_path: ?[]const u8,
    hir_payload: []const u8,
    is_binary_hir: bool,
    code_version: u64,
    tx_id: u64,
    module_count: u32,
    fast_link: bool,
    emit_timings: bool,
    targets: []const BgTarget,
    cell_map: []const u32,
};

/// Compile ONE incremental `hot-so`/`hot-dll` directly from snapshotted HIR bytes (ZERO disk re-read / TOCTOU)
/// and commit them in ONE atomic `patch_batch_native` RPC (`openLibrary` ONCE, shared refcounted handle).
fn executeNativeBatchPatch(p: NativeBatchParams, bridge: *core_mod.CoreIrBridge) usize {
    const allocator = p.allocator;
    if (p.edit_gen.load(.acquire) != p.my_gen) return 0;
    if (p.targets.len == 0 or p.watch_path.len == 0 or p.hir_payload.len == 0) return 0;

    var dirty_ids: std.ArrayListUnmanaged([]const u8) = .empty;
    defer dirty_ids.deinit(allocator);
    for (p.targets) |t| dirty_ids.append(allocator, t.hir_id) catch return 0;

    const only_joined = std.mem.join(allocator, ",", dirty_ids.items) catch return 0;
    defer allocator.free(only_joined);

    const mode = if (rt.platform.IS_DARWIN) "hot-dylib" else if (rt.platform.IS_LINUX) "hot-so" else "hot-dll";
    const profile = if (p.fast_link) "debug" else "release";
    const emit_flags = aot_mod.buildCoreIrEmitFlags(rt.platform.TARGET_NAME, mode, profile, p.fast_link, null, false);
    const triple = aot_mod.targetToTriple(rt.platform.TARGET_NAME) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "native patch unsupported host target '{s}': {s}", .{ rt.platform.TARGET_NAME, @errorName(err) }) catch return 0;
        defer allocator.free(msg);
        logPhaseError(allocator, p.io, p.stdout_mu, "native", msg);
        return 0;
    };

    const t_cg = std.Io.Timestamp.now(p.io, .awake);
    var core_out = bridge.compileHir(p.hir_payload, p.is_binary_hir, .{
        .emit_flags = emit_flags,
        .bytecode_version = 3,
        .target_triple = triple,
        .emit_only_fn_ids = only_joined,
    }) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "native patch compile failed: {s}", .{@errorName(err)}) catch return 0;
        defer allocator.free(msg);
        logPhaseError(allocator, p.io, p.stdout_mu, "native", msg);
        return 0;
    };
    defer core_out.deinit();
    const codegen_ns = ju.elapsedNs(t_cg, p.io);

    if (p.edit_gen.load(.acquire) != p.my_gen) return 0;
    var art = aot_mod.linkAotFromCoreOutput(allocator, p.io, p.sdk, &core_out, .{
        .target = rt.platform.TARGET_NAME,
        .mode = mode,
        .profile = profile,
        .fast_dev = p.fast_link,
        .emit_pdb = false,
        .out_dir = p.sess_dir,
        .tag = p.tag,
        .source_hint = p.watch_path,
        .mlir_llvm_codegen_ns = codegen_ns,
    }) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "native patch link failed: {s}", .{@errorName(err)}) catch return 0;
        defer allocator.free(msg);
        logPhaseError(allocator, p.io, p.stdout_mu, "native", msg);
        return 0;
    };
    defer art.deinit();

    if (p.edit_gen.load(.acquire) != p.my_gen) return 0;
    const dll_bytes = ju.readFileAlloc(allocator, p.io, art.out_path, 32 * 1024 * 1024) catch |err| {
        logPhaseError(allocator, p.io, p.stdout_mu, "native", @errorName(err));
        return 0;
    };
    defer allocator.free(dll_bytes);
    const dll_sha = ju.sha256PrefixedAlloc(allocator, dll_bytes) catch return 0;
    defer allocator.free(dll_sha);

    const refs = allocator.alloc(tx_mod.BatchTargetRef, p.targets.len) catch return 0;
    defer allocator.free(refs);
    for (p.targets, 0..) |t, i| {
        refs[i] = .{
            .hir_id = t.hir_id,
            .name = t.name,
            .base_fn_idx = t.base_fn_idx,
            .patch_fn_idx = t.patch_fn_idx,
            .sig_hash = t.sig_hash,
            .effect_hash = t.effect_hash,
            .capture_layout_hash = t.capture_layout_hash,
        };
    }

    const nrpc = tx_mod.buildPatchBatchNativeJsonAlloc(
        allocator, p.tx_id, art.out_path, dll_sha, p.cell_map, refs,
        p.static_schema_hash, p.abi_hash, p.code_version, p.module_count, p.tmeta_path, false,
    ) catch return 0;
    defer allocator.free(nrpc);

    if (p.edit_gen.load(.acquire) != p.my_gen) return 0;

    var upgraded: usize = 0;
    var batch_id: u64 = p.tx_id;
    if (p.conn.sendLineWithAllocator(allocator, nrpc)) |resp| {
        defer allocator.free(resp);
        if (tx_mod.isRpcOk(allocator, resp)) {
            upgraded = @intCast(tx_mod.extractRpcU64Field(allocator, resp, "appliedCount") orelse p.targets.len);
            batch_id = tx_mod.extractRpcU64Field(allocator, resp, "batchId") orelse p.tx_id;
        } else {
            const em = tx_mod.extractRpcErrorAlloc(allocator, resp) catch null;
            defer if (em) |s| allocator.free(s);
            logPhaseError(allocator, p.io, p.stdout_mu, "native", em orelse resp);
        }
    } else |err| {
        logPhaseError(allocator, p.io, p.stdout_mu, "native", @errorName(err));
    }

    if (upgraded > 0) {
        var ev: std.ArrayListUnmanaged(u8) = .empty;
        defer ev.deinit(allocator);
        ev.print(allocator, "{{\"event\":\"hot-reload\",\"phase\":\"native\",\"status\":\"patched\",\"appliedCount\":{d},\"changedFunctions\":[", .{upgraded}) catch return upgraded;
        for (p.targets, 0..) |t, ci| {
            if (ci > 0) ev.append(allocator, ',') catch return upgraded;
            ju.appendJsonString(&ev, allocator, t.name) catch return upgraded;
        }
        ev.print(allocator, "],\"codeVersion\":{d},\"tier\":\"patch_native\",\"batchId\":{d},\"nativeOpens\":1,\"artifactPath\":", .{ p.code_version, batch_id }) catch return upgraded;
        ju.appendJsonString(&ev, allocator, art.out_path) catch return upgraded;
        if (p.emit_timings) {
            ev.appendSlice(allocator, ",\"timingsMs\":") catch return upgraded;
            art.timings.appendJson(&ev, allocator) catch return upgraded;
        }
        ev.appendSlice(allocator, "}\n") catch return upgraded;
        writeStdoutLocked(p.stdout_mu, p.io, ev.items);
    }
    return upgraded;
}

fn runBgNativePatch(job: *const BgNativeJob) void {
    if (job.edit_gen.load(.acquire) != job.my_gen) return;
    // Thread-owned allocator: background thread NEVER mutates main thread's allocator!
    var bg_gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = bg_gpa.deinit();
    const bg_alloc = bg_gpa.allocator();

    // Thread-local SdkPaths copy so every `resolve*Alloc` allocates and frees on `bg_alloc`.
    var bg_sdk = job.sdk.*;
    bg_sdk.allocator = bg_alloc;

    var bridge = core_mod.CoreIrBridge.init(bg_alloc, job.io, &bg_sdk);
    defer bridge.deinit();
    const tmeta_opt: ?[]const u8 = if (job.tmeta_path.len > 0) job.tmeta_path else null;
    _ = executeNativeBatchPatch(.{
        .allocator = bg_alloc, .io = job.io, .sdk = &bg_sdk, .conn = job.conn,
        .stdout_mu = job.stdout_mu, .edit_gen = job.edit_gen, .my_gen = job.my_gen,
        .watch_path = job.watch_path, .sess_dir = job.sess_dir, .tag = job.tag,
        .static_schema_hash = job.static_schema_hash, .abi_hash = job.abi_hash,
        .tmeta_path = tmeta_opt,
        .hir_payload = job.hir_payload, .is_binary_hir = job.is_binary_hir,
        .code_version = job.code_version, .tx_id = job.tx_id, .module_count = job.module_count,
        .fast_link = job.fast_link, .emit_timings = job.timings, .targets = job.targets, .cell_map = job.cell_map,
    }, &bridge);
}
