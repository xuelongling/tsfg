// SPDX-License-Identifier: MIT
//! Native 3-Phase Hot-Reload Watch Service (`tsfgc watch` / `tsfgc service`):
//!   - Persistent `tsfg-frontend --serve-native` (`TSFGIPC1`)
//!   - In-process reusable `TsfgCoreIrContext` (`libtsfg_core_ir`)
//!   - Phase 1/2: millisecond in-memory `.tbc` emit -> incremental `patch_bytecode` RPC to `tsfg-runtime --serve`
//!   - Phase 3: background thread incremental native patch (`--emit-only-fn-ids` + LLD + `cellMap`) -> `patch_native` + `reclaim` RPC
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
const tx_mod = @import("module-tx.zig");
const tweak_mod = @import("tweak-rpc.zig");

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

    pub fn sendLineAlloc(self: *RuntimeServeConn, json_line: []const u8) ![]u8 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const sin = self.child.stdin orelse return error.RuntimeClosed;
        try sin.writeStreamingAll(self.io, json_line);
        try sin.writeStreamingAll(self.io, "\n");
        return self.readLineAlloc();
    }

    fn readLineAlloc(self: *RuntimeServeConn) ![]u8 {
        const sout = self.child.stdout orelse return error.RuntimeClosed;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        var one: [1]u8 = undefined;
        while (true) {
            const n = try sout.readStreaming(self.io, &.{&one});
            if (n == 0) {
                if (buf.items.len > 0) break;
                return error.RuntimeExited;
            }
            if (one[0] == '\n') break;
            if (one[0] != '\r') try buf.append(self.allocator, one[0]);
        }
        return buf.toOwnedSlice(self.allocator);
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
    };
    for (known) |code| {
        if (std.mem.indexOf(u8, err_msg, code) != null) return code;
    }
    return null;
}

fn appendPatchNativeRpcJson(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    t: BgTarget,
    dll_path: []const u8,
    dll_sha: []const u8,
    cell_map: []const u32,
    static_schema_hash: []const u8,
    abi_hash: []const u8,
    code_version: u64,
) !void {
    try out.appendSlice(allocator, "{\"op\":\"patch_native\",\"hirId\":");
    try ju.appendJsonString(out, allocator, t.hir_id);
    try out.print(allocator, ",\"fnIdx\":{d},\"dllPath\":", .{t.base_fn_idx});
    try ju.appendJsonString(out, allocator, dll_path);
    try out.print(allocator, ",\"sha256\":\"{s}\",\"symbol\":\"tsfg_hot_fn_{d}\",\"cellMap\":[", .{ dll_sha, t.patch_fn_idx });
    for (cell_map, 0..) |entry, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.print(allocator, "{d}", .{entry});
    }
    try out.appendSlice(allocator, "],\"sigHash\":");
    try ju.appendJsonString(out, allocator, t.sig_hash);
    try out.appendSlice(allocator, ",\"effectHash\":");
    try ju.appendJsonString(out, allocator, t.effect_hash);
    try out.appendSlice(allocator, ",\"captureLayoutHash\":");
    try ju.appendJsonString(out, allocator, t.capture_layout_hash);
    try out.appendSlice(allocator, ",\"staticSchemaHash\":");
    try ju.appendJsonString(out, allocator, static_schema_hash);
    try out.appendSlice(allocator, ",\"abiHash\":");
    try ju.appendJsonString(out, allocator, abi_hash);
    try out.print(allocator, ",\"targetTriple\":\"{s}\",\"codeVersion\":{d}}}", .{ rt.platform.TARGET_NAME, code_version });
}

fn emitTweakFileUpdate(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_mu: *std.Io.Mutex,
    conn: *RuntimeServeConn,
    tw_raw: []const u8,
) void {
    const rpc_line = tweak_mod.buildTweakRpcLineAlloc(allocator, conn.rpc_seq, tw_raw) catch |err| {
        const eev = std.fmt.allocPrint(allocator, "{{\"event\":\"tmeta-tweak-error\",\"message\":\"{s}\"}}\n", .{@errorName(err)}) catch return;
        defer allocator.free(eev);
        writeStderrLocked(stdout_mu, io, eev);
        return;
    };
    defer allocator.free(rpc_line);
    conn.rpc_seq += 1;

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
        try out.print(allocator, ",\"fastLink\":{s}", .{if (opts.fast_link) "true" else "false"});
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

    // Initial compile
    var fe_res = try fe.compile(.{
        .project_root = std.fs.path.dirname(abs_watch),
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

    const last_src_bytes = try ju.readFileAlloc(allocator, io, abs_watch, 8 * 1024 * 1024);
    defer allocator.free(last_src_bytes);
    var last_src_hash = try ju.sha256HexAlloc(allocator, last_src_bytes);
    defer allocator.free(last_src_hash);

    // Emit initial watching banner matching `tooling/cli/commands.mjs`
    {
        var banner: std.ArrayListUnmanaged(u8) = .empty;
        defer banner.deinit(allocator);
        try banner.appendSlice(allocator, "{\"status\":\"watching\",\"file\":");
        try ju.appendJsonString(&banner, allocator, abs_watch);
        try banner.appendSlice(allocator, ",\"tier\":");
        try ju.appendJsonString(&banner, allocator, opts.tier);
        try banner.print(allocator, ",\"fastLink\":{s},\"tweakFile\":", .{if (opts.fast_link) "true" else "false"});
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
    var patch_seq: u64 = 0;
    var edit_gen = std.atomic.Value(u64).init(0);
    var bg_thread: ?std.Thread = null;
    defer {
        _ = edit_gen.fetchAdd(1, .acq_rel);
        if (bg_thread) |th| th.join();
    }

    // Watch polling loop (debounce 75ms via std.Io.sleep)
    while (true) {
        io.sleep(.fromMilliseconds(75), .awake) catch break;

        // 1. Check watched TypeScript source file
        if (ju.readFileAlloc(allocator, io, abs_watch, 8 * 1024 * 1024)) |cur_bytes| {
            defer allocator.free(cur_bytes);
            const cur_hash = try ju.sha256HexAlloc(allocator, cur_bytes);
            defer allocator.free(cur_hash);
            if (!std.mem.eql(u8, cur_hash, last_src_hash)) {
                allocator.free(last_src_hash);
                last_src_hash = try allocator.dupe(u8, cur_hash);

                try fe.invalidatePaths(&.{abs_watch});
                const t_upd = std.Io.Timestamp.now(io, .awake);
                var upd_fe = try fe.compile(.{
                    .project_root = std.fs.path.dirname(abs_watch),
                    .root_file = abs_watch,
                    .prefer_binary_hir = true,
                });
                defer upd_fe.deinit();
                if (!upd_fe.ok) {
                    var err_ev: std.ArrayListUnmanaged(u8) = .empty;
                    defer err_ev.deinit(allocator);
                    try err_ev.appendSlice(allocator, "{\"event\":\"hot-reload-error\",\"phase\":\"frontend\",\"message\":");
                    try ju.appendJsonString(&err_ev, allocator, upd_fe.error_message);
                    try err_ev.appendSlice(allocator, "}\n");
                    writeStderrLocked(&stdout_mu, io, err_ev.items);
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
                        var err_ev: std.ArrayListUnmanaged(u8) = .empty;
                        defer err_ev.deinit(allocator);
                        try err_ev.appendSlice(allocator, "{\"event\":\"hot-reload-error\",\"phase\":\"core-ir\",\"message\":");
                        try ju.appendJsonString(&err_ev, allocator, err_txt);
                        try err_ev.appendSlice(allocator, "}\n");
                        writeStderrLocked(&stdout_mu, io, err_ev.items);
                    }
                    continue;
                }

                var new_snap = diff_mod.parseModuleSnapshotFromTmeta(allocator, upd_core.tmeta) catch |err| {
                    const eev = try std.fmt.allocPrint(allocator, "{{\"event\":\"hot-reload-error\",\"phase\":\"tmeta\",\"message\":\"{s}\"}}\n", .{@errorName(err)});
                    defer allocator.free(eev);
                    writeStderrLocked(&stdout_mu, io, eev);
                    continue;
                };
                var keep_new_snap = false;
                defer if (!keep_new_snap) new_snap.deinit();

                var diff = try diff_mod.diffModuleContractsWithBytecode(
                    allocator,
                    &base_snap,
                    &prev_snap,
                    prev_bc,
                    &new_snap,
                    upd_core.bytecode,
                );
                defer diff.deinit();

                if (diff.rejections.len > 0) {
                    var rej: std.ArrayListUnmanaged(u8) = .empty;
                    defer rej.deinit(allocator);
                    try rej.appendSlice(allocator, "{\"event\":\"hot-reload\",\"status\":\"rejected\",\"rejected\":[");
                    for (diff.rejections, 0..) |r, ri| {
                        if (ri > 0) try rej.append(allocator, ',');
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
                    try rej.appendSlice(allocator, "]}\n");
                    writeStdoutLocked(&stdout_mu, io, rej.items);
                    continue;
                }

                if (diff.changed.len == 0) {
                    const unch = try std.fmt.allocPrint(
                        allocator,
                        "{{\"event\":\"hot-reload\",\"status\":\"unchanged\",\"appliedCount\":0,\"codeVersion\":{d}}}\n",
                        .{code_version},
                    );
                    defer allocator.free(unch);
                    writeStdoutLocked(&stdout_mu, io, unch);
                    continue;
                }

                // Cancel any prior in-flight background native patch before starting a new edit generation
                const gen = edit_gen.fetchAdd(1, .acq_rel) + 1;
                if (bg_thread) |prev| {
                    prev.join();
                    bg_thread = null;
                }

                patch_seq += 1;
                const cell_map = try diff_mod.buildCellMapAlloc(allocator, &base_snap, &new_snap);
                var transfer_cell_map = false;
                defer if (!transfer_cell_map) allocator.free(cell_map);

                if (std.mem.eql(u8, opts.tier, "native")) {
                    // Synchronous native-only hot patch
                    code_version += 1;
                    const native_ver = code_version;
                    const targets_copy = try copyBgTargets(allocator, diff.changed);
                    defer {
                        for (targets_copy) |*t| t.deinit(allocator);
                        allocator.free(targets_copy);
                    }
                    const job_tag = try std.fmt.allocPrint(allocator, "hot_v{d}", .{patch_seq});
                    defer allocator.free(job_tag);
                    const applied_native = executeNativePatch(
                        allocator,
                        io,
                        sdk,
                        &spawned.conn,
                        &stdout_mu,
                        &edit_gen,
                        gen,
                        abs_watch,
                        sess_dir,
                        job_tag,
                        new_snap.static_schema_hash,
                        base_snap.abi_hash,
                        native_ver,
                        opts.fast_link,
                        opts.timings,
                        targets_copy,
                        cell_map,
                        &fe,
                        &bridge,
                    );
                    if (applied_native > 0) {
                        prev_snap.deinit();
                        prev_snap = new_snap;
                        keep_new_snap = true;
                        allocator.free(prev_bc);
                        prev_bc = try allocator.dupe(u8, upd_core.bytecode);
                    }
                    continue;
                }

                // Phase 1/2: immediate millisecond bytecode hot patch
                code_version += 1;
                const bc_ver = code_version;
                const patch_bc = try std.fmt.allocPrint(allocator, "{s}/patch_v{d}.tbc", .{ sess_dir, patch_seq });
                defer allocator.free(patch_bc);
                try ju.writeFileBytes(io, patch_bc, upd_core.bytecode);

                var applied_count: usize = 0;
                var last_rpc_err: ?[]u8 = null;
                defer if (last_rpc_err) |e| allocator.free(e);

                for (diff.changed) |t| {
                    var rpc: std.ArrayListUnmanaged(u8) = .empty;
                    defer rpc.deinit(allocator);
                    try rpc.appendSlice(allocator, "{\"op\":\"patch_bytecode\",\"hirId\":");
                    try ju.appendJsonString(&rpc, allocator, t.hir_id);
                    try rpc.print(allocator, ",\"fnIdx\":{d},\"bcPath\":", .{t.base_fn_idx});
                    try ju.appendJsonString(&rpc, allocator, patch_bc);
                    try rpc.print(allocator, ",\"patchFnIdx\":{d},\"sigHash\":", .{t.patch_fn_idx});
                    try ju.appendJsonString(&rpc, allocator, t.sig_hash);
                    try rpc.appendSlice(allocator, ",\"effectHash\":");
                    try ju.appendJsonString(&rpc, allocator, t.effect_hash);
                    try rpc.appendSlice(allocator, ",\"captureLayoutHash\":");
                    try ju.appendJsonString(&rpc, allocator, t.capture_layout_hash);
                    try rpc.appendSlice(allocator, ",\"staticSchemaHash\":");
                    try ju.appendJsonString(&rpc, allocator, new_snap.static_schema_hash);
                    try rpc.appendSlice(allocator, ",\"abiHash\":");
                    try ju.appendJsonString(&rpc, allocator, base_snap.abi_hash);
                    try rpc.print(allocator, ",\"targetTriple\":\"{s}\",\"codeVersion\":{d}}}", .{ rt.platform.TARGET_NAME, bc_ver });

                    if (spawned.conn.sendLineAlloc(rpc.items)) |resp| {
                        defer allocator.free(resp);
                        if (tx_mod.isRpcOk(allocator, resp)) {
                            applied_count += 1;
                        } else {
                            if (last_rpc_err) |old_e| allocator.free(old_e);
                            last_rpc_err = tx_mod.extractRpcErrorAlloc(allocator, resp) catch null;
                        }
                    } else |err| {
                        if (last_rpc_err) |old_e| allocator.free(old_e);
                        last_rpc_err = allocator.dupe(u8, @errorName(err)) catch null;
                    }
                }

                if (applied_count == 0) {
                    var rej: std.ArrayListUnmanaged(u8) = .empty;
                    defer rej.deinit(allocator);
                    try rej.print(allocator, "{{\"event\":\"hot-reload\",\"status\":\"rejected\",\"appliedCount\":0,\"codeVersion\":{d},\"tier\":\"patch_bytecode\",\"error\":", .{bc_ver});
                    try ju.appendJsonString(&rej, allocator, last_rpc_err orelse "runtime-rejected-patch-bytecode");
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

                // Emit Phase 1/2 event BEFORE spawning Phase 3 background native thread
                {
                    var ev: std.ArrayListUnmanaged(u8) = .empty;
                    defer ev.deinit(allocator);
                    try ev.print(allocator, "{{\"event\":\"hot-reload\",\"status\":\"patched\",\"appliedCount\":{d},\"changedFunctions\":[", .{applied_count});
                    for (diff.changed, 0..) |t, ci| {
                        if (ci > 0) try ev.append(allocator, ',');
                        try ju.appendJsonString(&ev, allocator, t.name);
                    }
                    try ev.print(allocator, "],\"codeVersion\":{d},\"tier\":\"patch_bytecode\"", .{bc_ver});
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

                // Phase 3 non-blocking background native patch link (`three_phase`)
                if (std.mem.eql(u8, opts.tier, "three_phase")) {
                    const job = allocator.create(BgNativeJob) catch null;
                    if (job) |j| {
                        const targets_copy = copyBgTargets(allocator, diff.changed) catch blk_fail: {
                            allocator.destroy(j);
                            break :blk_fail null;
                        };
                        if (targets_copy) |tc| {
                            code_version += 1;
                            const native_ver = code_version;
                            transfer_cell_map = true;
                            j.* = .{
                                .allocator = allocator,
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
                                .code_version = native_ver,
                                .fast_link = opts.fast_link,
                                .timings = opts.timings,
                                .targets = tc,
                                .cell_map = cell_map,
                            };
                            bg_thread = std.Thread.spawn(.{}, runBgNativePatch, .{j}) catch blk_sp: {
                                j.deinit();
                                allocator.destroy(j);
                                break :blk_sp null;
                            };
                        }
                    }
                }
            }
        } else |_| {}

        // 2. Check optional `--tweak-file`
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
    allocator: std.mem.Allocator,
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
    code_version: u64,
    fast_link: bool,
    timings: bool,
    targets: []BgTarget,
    cell_map: []u32,

    fn deinit(self: *BgNativeJob) void {
        if (self.watch_path.len > 0) self.allocator.free(self.watch_path);
        if (self.sess_dir.len > 0) self.allocator.free(self.sess_dir);
        if (self.tag.len > 0) self.allocator.free(self.tag);
        if (self.static_schema_hash.len > 0) self.allocator.free(self.static_schema_hash);
        if (self.abi_hash.len > 0) self.allocator.free(self.abi_hash);
        for (self.targets) |*t| t.deinit(self.allocator);
        if (self.targets.len > 0) self.allocator.free(self.targets);
        if (self.cell_map.len > 0) self.allocator.free(self.cell_map);
    }
};

fn logNativeError(allocator: std.mem.Allocator, io: std.Io, stdout_mu: *std.Io.Mutex, msg: []const u8) void {
    var ev: std.ArrayListUnmanaged(u8) = .empty;
    defer ev.deinit(allocator);
    ev.appendSlice(allocator, "{\"event\":\"hot-reload-error\",\"phase\":\"native\",\"message\":") catch return;
    ju.appendJsonString(&ev, allocator, msg) catch return;
    ev.appendSlice(allocator, "}\n") catch return;
    writeStderrLocked(stdout_mu, io, ev.items);
}

fn executeNativePatch(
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
    code_version: u64,
    fast_link: bool,
    emit_timings: bool,
    targets: []const BgTarget,
    cell_map: []const u32,
    fe: *fe_mod.FrontendClient,
    bridge: *core_mod.CoreIrBridge,
) usize {
    if (edit_gen.load(.acquire) != my_gen) return 0;
    if (targets.len == 0 or watch_path.len == 0) return 0;

    var dirty_ids: std.ArrayListUnmanaged([]const u8) = .empty;
    defer dirty_ids.deinit(allocator);
    for (targets) |t| dirty_ids.append(allocator, t.hir_id) catch return 0;

    var art = aot_mod.compileAotArtifact(allocator, io, sdk, fe, bridge, .{
        .ts_file = watch_path,
        .mode = if (rt.platform.IS_LINUX) "hot-so" else "hot-dll",
        .profile = if (fast_link) "debug" else "release",
        .fast_dev = fast_link,
        .emit_pdb = false,
        .emit_only_fn_ids = dirty_ids.items,
        .out_dir = sess_dir,
        .tag = tag,
    }) catch |err| {
        const msg = std.fmt.allocPrint(allocator, "native patch compile/link failed: {s}", .{@errorName(err)}) catch return 0;
        defer allocator.free(msg);
        logNativeError(allocator, io, stdout_mu, msg);
        return 0;
    };
    defer art.deinit();

    if (edit_gen.load(.acquire) != my_gen) return 0;
    const dll_bytes = ju.readFileAlloc(allocator, io, art.out_path, 32 * 1024 * 1024) catch |err| {
        logNativeError(allocator, io, stdout_mu, @errorName(err));
        return 0;
    };
    defer allocator.free(dll_bytes);
    const dll_sha = ju.sha256PrefixedAlloc(allocator, dll_bytes) catch return 0;
    defer allocator.free(dll_sha);

    var upgraded: usize = 0;
    for (targets) |t| {
        if (edit_gen.load(.acquire) != my_gen) return upgraded;
        var nrpc: std.ArrayListUnmanaged(u8) = .empty;
        defer nrpc.deinit(allocator);
        appendPatchNativeRpcJson(
            &nrpc,
            allocator,
            t,
            art.out_path,
            dll_sha,
            cell_map,
            static_schema_hash,
            abi_hash,
            code_version,
        ) catch continue;

        if (conn.sendLineAlloc(nrpc.items)) |resp| {
            defer allocator.free(resp);
            if (tx_mod.isRpcOk(allocator, resp)) {
                upgraded += 1;
            } else {
                const em = tx_mod.extractRpcErrorAlloc(allocator, resp) catch null;
                defer if (em) |s| allocator.free(s);
                logNativeError(allocator, io, stdout_mu, em orelse resp);
            }
        } else |err| {
            logNativeError(allocator, io, stdout_mu, @errorName(err));
        }
    }

    if (upgraded > 0) {
        if (conn.sendLineAlloc("{\"op\":\"reclaim\"}")) |rec_resp| {
            allocator.free(rec_resp);
        } else |_| {}

        var ev: std.ArrayListUnmanaged(u8) = .empty;
        defer ev.deinit(allocator);
        ev.print(allocator, "{{\"event\":\"hot-reload\",\"phase\":\"native\",\"status\":\"patched\",\"appliedCount\":{d},\"changedFunctions\":[", .{upgraded}) catch return upgraded;
        for (targets, 0..) |t, ci| {
            if (ci > 0) ev.append(allocator, ',') catch return upgraded;
            ju.appendJsonString(&ev, allocator, t.name) catch return upgraded;
        }
        ev.print(allocator, "],\"codeVersion\":{d},\"tier\":\"patch_native\",\"artifactPath\":", .{code_version}) catch return upgraded;
        ju.appendJsonString(&ev, allocator, art.out_path) catch return upgraded;
        if (emit_timings) {
            ev.appendSlice(allocator, ",\"timingsMs\":") catch return upgraded;
            art.timings.appendJson(&ev, allocator) catch return upgraded;
        }
        ev.appendSlice(allocator, "}\n") catch return upgraded;
        writeStdoutLocked(stdout_mu, io, ev.items);
    }
    return upgraded;
}

fn runBgNativePatch(job: *BgNativeJob) void {
    defer {
        job.deinit();
        job.allocator.destroy(job);
    }
    if (job.edit_gen.load(.acquire) != job.my_gen) return;

    var fe = fe_mod.FrontendClient.init(job.allocator, job.io, job.sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(job.allocator, job.io, job.sdk);
    defer bridge.deinit();

    _ = executeNativePatch(
        job.allocator,
        job.io,
        job.sdk,
        job.conn,
        job.stdout_mu,
        job.edit_gen,
        job.my_gen,
        job.watch_path,
        job.sess_dir,
        job.tag,
        job.static_schema_hash,
        job.abi_hash,
        job.code_version,
        job.fast_link,
        job.timings,
        job.targets,
        job.cell_map,
        &fe,
        &bridge,
    );
}
