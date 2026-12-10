// SPDX-License-Identifier: MIT
//! Native 3-Phase Hot-Reload Watch Service (`tsfgc watch` / `tsfgc service`):
//!   - Persistent `tsfg-frontend --serve-native` (`TSFGIPC1`)
//!   - In-process reusable `TsfgCoreIrContext` (`libtsfg_core_ir`)
//!   - Phase 1/2: millisecond in-memory `.tbc` emit -> `patch_bytecode` RPC to `tsfg-runtime --serve`
//!   - Phase 3: background thread incremental native patch (`--emit-only-fn-ids` + LLD) -> `patch_native` RPC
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

    const sess_dir = try std.fmt.allocPrint(allocator, "{s}/sess_{d}_{x}", .{ work_base, rt.platform.currentProcessId(), @as(u64, @bitCast(rt.platform.monotonicTicks())) });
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
        try ju.writeStderr(io, "tsfgc watch: initial compile failed\n");
        return 2;
    }

    var base_snap = try diff_mod.parseModuleSnapshotFromTmeta(allocator, core_out.tmeta);
    defer base_snap.deinit();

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

    const last_src_bytes = try ju.readFileAlloc(allocator, io, abs_watch, 8 * 1024 * 1024);
    defer allocator.free(last_src_bytes);
    var last_src_hash = try ju.sha256HexAlloc(allocator, last_src_bytes);
    defer allocator.free(last_src_hash);

    var last_tweak_hash: ?[]u8 = null;
    defer if (last_tweak_hash) |h| allocator.free(h);
    if (abs_tweak) |twp| {
        if (ju.readFileAlloc(allocator, io, twp, 2 * 1024 * 1024)) |tw_raw| {
            defer allocator.free(tw_raw);
            last_tweak_hash = try ju.sha256HexAlloc(allocator, tw_raw);
            if (tweak_mod.buildTweakRpcLineAlloc(allocator, spawned.conn.rpc_seq, tw_raw)) |rpc_line| {
                defer allocator.free(rpc_line);
                spawned.conn.rpc_seq += 1;
                if (spawned.conn.sendLineAlloc(rpc_line)) |resp| {
                    defer allocator.free(resp);
                    const ev = try std.fmt.allocPrint(allocator, "{{\"event\":\"tmeta-tweak\",\"response\":{s}}}\n", .{resp});
                    defer allocator.free(ev);
                    try ju.writeStdout(io, ev);
                } else |_| {}
            } else |_| {}
        } else |_| {}
    }

    // Emit initial watching banner matching `tooling/cli/commands.mjs`
    {
        var banner: std.ArrayListUnmanaged(u8) = .empty;
        defer banner.deinit(allocator);
        try banner.appendSlice(allocator, "{\"status\":\"watching\",\"file\":");
        try ju.appendJsonString(&banner, allocator, abs_watch);
        try banner.appendSlice(allocator, ",\"tier\":");
        try ju.appendJsonString(&banner, allocator, opts.tier);
        try banner.print(allocator, ",\"fastLink\":{s}", .{if (opts.fast_link) "true" else "false"});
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
        try ju.writeStdout(io, banner.items);
    }

    var code_version: u64 = 1;
    var patch_seq: u64 = 0;
    var edit_gen = std.atomic.Value(u64).init(0);
    var bg_thread: ?std.Thread = null;
    defer if (bg_thread) |th| th.join();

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
                    try err_ev.appendSlice(allocator, "{\"event\":\"hot-reload-error\",\"message\":");
                    try ju.appendJsonString(&err_ev, allocator, upd_fe.error_message);
                    try err_ev.appendSlice(allocator, "}\n");
                    try ju.writeStderr(io, err_ev.items);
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

                if (upd_core.status != 0 or upd_core.bytecode.len == 0 or upd_core.tmeta.len == 0) continue;

                var new_snap = diff_mod.parseModuleSnapshotFromTmeta(allocator, upd_core.tmeta) catch continue;
                defer new_snap.deinit();
                var diff = try diff_mod.diffModuleContracts(allocator, &base_snap, &new_snap);
                defer diff.deinit();

                if (diff.rejections.len > 0) {
                    var rej: std.ArrayListUnmanaged(u8) = .empty;
                    defer rej.deinit(allocator);
                    try rej.appendSlice(allocator, "{\"event\":\"hot-reload\",\"status\":\"rejected\",\"rejected\":[");
                    for (diff.rejections, 0..) |r, ri| {
                        if (ri > 0) try rej.append(allocator, ',');
                        try rej.appendSlice(allocator, "{\"fn\":");
                        try ju.appendJsonString(&rej, allocator, r.fn_name);
                        try rej.appendSlice(allocator, ",\"code\":");
                        try ju.appendJsonString(&rej, allocator, r.code);
                        try rej.appendSlice(allocator, ",\"message\":");
                        try ju.appendJsonString(&rej, allocator, r.message);
                        try rej.append(allocator, '}');
                    }
                    try rej.appendSlice(allocator, "]}\n");
                    try ju.writeStdout(io, rej.items);
                    continue;
                }

                patch_seq += 1;
                code_version += 1;
                const patch_bc = try std.fmt.allocPrint(allocator, "{s}/patch_v{d}.tbc", .{ sess_dir, patch_seq });
                defer allocator.free(patch_bc);
                try ju.writeFileBytes(io, patch_bc, upd_core.bytecode);

                var applied_count: usize = 0;
                for (diff.changed) |t| {
                    var rpc: std.ArrayListUnmanaged(u8) = .empty;
                    defer rpc.deinit(allocator);
                    try rpc.print(allocator, "{{\"op\":\"patch_bytecode\",\"hirId\":", .{});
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
                    try rpc.print(allocator, ",\"targetTriple\":\"{s}\",\"codeVersion\":{d}}}", .{ rt.platform.TARGET_TRIPLE, code_version });

                    if (spawned.conn.sendLineAlloc(rpc.items)) |resp| {
                        defer allocator.free(resp);
                        if (tx_mod.isRpcOk(allocator, resp)) applied_count += 1;
                    } else |_| {}
                }

                // Phase 3 non-blocking background native patch link (`three_phase` / `native`)
                if (applied_count > 0 and (std.mem.eql(u8, opts.tier, "three_phase") or std.mem.eql(u8, opts.tier, "native"))) {
                    if (bg_thread) |prev| {
                        prev.join();
                        bg_thread = null;
                    }
                    const gen = edit_gen.fetchAdd(1, .acq_rel) + 1;
                    const job = allocator.create(BgNativeJob) catch null;
                    if (job) |j| {
                        var targets_copy: std.ArrayListUnmanaged(BgTarget) = .empty;
                        for (diff.changed) |t| {
                            targets_copy.append(allocator, .{
                                .hir_id = allocator.dupe(u8, t.hir_id) catch continue,
                                .base_fn_idx = t.base_fn_idx,
                                .patch_fn_idx = t.patch_fn_idx,
                                .sig_hash = allocator.dupe(u8, t.sig_hash) catch continue,
                                .effect_hash = allocator.dupe(u8, t.effect_hash) catch continue,
                                .capture_layout_hash = allocator.dupe(u8, t.capture_layout_hash) catch continue,
                            }) catch {};
                        }
                        code_version += 1;
                        j.* = .{
                            .allocator = allocator,
                            .io = io,
                            .sdk = sdk,
                            .conn = &spawned.conn,
                            .edit_gen = &edit_gen,
                            .my_gen = gen,
                            .watch_path = allocator.dupe(u8, abs_watch) catch "",
                            .sess_dir = allocator.dupe(u8, sess_dir) catch "",
                            .tag = std.fmt.allocPrint(allocator, "hot_v{d}", .{patch_seq}) catch "",
                            .static_schema_hash = allocator.dupe(u8, new_snap.static_schema_hash) catch "",
                            .abi_hash = allocator.dupe(u8, base_snap.abi_hash) catch "",
                            .code_version = code_version,
                            .fast_link = opts.fast_link,
                            .targets = targets_copy.toOwnedSlice(allocator) catch &.{},
                        };
                        bg_thread = std.Thread.spawn(.{}, runBgNativePatch, .{j}) catch blk_sp: {
                            j.deinit();
                            allocator.destroy(j);
                            break :blk_sp null;
                        };
                    }
                }

                var ev: std.ArrayListUnmanaged(u8) = .empty;
                defer ev.deinit(allocator);
                try ev.print(allocator, "{{\"event\":\"hot-reload\",\"status\":\"ok\",\"appliedCount\":{d},\"codeVersion\":{d},\"tier\":\"patch_bytecode\"", .{
                    applied_count,
                    code_version,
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
                try ju.writeStdout(io, ev.items);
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
                    if (tweak_mod.buildTweakRpcLineAlloc(allocator, spawned.conn.rpc_seq, tw_raw)) |rpc_line| {
                        defer allocator.free(rpc_line);
                        spawned.conn.rpc_seq += 1;
                        if (spawned.conn.sendLineAlloc(rpc_line)) |resp| {
                            defer allocator.free(resp);
                            const tev = try std.fmt.allocPrint(allocator, "{{\"event\":\"tmeta-tweak\",\"response\":{s}}}\n", .{resp});
                            defer allocator.free(tev);
                            try ju.writeStdout(io, tev);
                        } else |_| {}
                    } else |err| {
                        const eev = try std.fmt.allocPrint(allocator, "{{\"event\":\"tmeta-tweak-error\",\"message\":\"{s}\"}}\n", .{@errorName(err)});
                        defer allocator.free(eev);
                        try ju.writeStderr(io, eev);
                    }
                }
            } else |_| {}
        }
    }

    return 0;
}

const BgTarget = struct {
    hir_id: []u8,
    base_fn_idx: u32,
    patch_fn_idx: u32,
    sig_hash: []u8,
    effect_hash: []u8,
    capture_layout_hash: []u8,

    fn deinit(self: *BgTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.hir_id);
        allocator.free(self.sig_hash);
        allocator.free(self.effect_hash);
        allocator.free(self.capture_layout_hash);
    }
};

const BgNativeJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    conn: *RuntimeServeConn,
    edit_gen: *std.atomic.Value(u64),
    my_gen: u64,
    watch_path: []u8,
    sess_dir: []u8,
    tag: []u8,
    static_schema_hash: []u8,
    abi_hash: []u8,
    code_version: u64,
    fast_link: bool,
    targets: []BgTarget,

    fn deinit(self: *BgNativeJob) void {
        if (self.watch_path.len > 0) self.allocator.free(self.watch_path);
        if (self.sess_dir.len > 0) self.allocator.free(self.sess_dir);
        if (self.tag.len > 0) self.allocator.free(self.tag);
        if (self.static_schema_hash.len > 0) self.allocator.free(self.static_schema_hash);
        if (self.abi_hash.len > 0) self.allocator.free(self.abi_hash);
        for (self.targets) |*t| t.deinit(self.allocator);
        if (self.targets.len > 0) self.allocator.free(self.targets);
    }
};

fn runBgNativePatch(job: *BgNativeJob) void {
    defer {
        job.deinit();
        job.allocator.destroy(job);
    }
    if (job.edit_gen.load(.acquire) != job.my_gen) return;
    if (job.targets.len == 0 or job.watch_path.len == 0) return;

    var fe = fe_mod.FrontendClient.init(job.allocator, job.io, job.sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(job.allocator, job.io, job.sdk);
    defer bridge.deinit();

    var dirty_ids: std.ArrayListUnmanaged([]const u8) = .empty;
    defer dirty_ids.deinit(job.allocator);
    for (job.targets) |t| dirty_ids.append(job.allocator, t.hir_id) catch return;

    var art = aot_mod.compileAotArtifact(job.allocator, job.io, job.sdk, &fe, &bridge, .{
        .ts_file = job.watch_path,
        .mode = if (rt.platform.IS_LINUX) "hot-so" else "hot-dll",
        .profile = if (job.fast_link) "debug" else "release",
        .fast_dev = job.fast_link,
        .emit_pdb = false,
        .emit_only_fn_ids = dirty_ids.items,
        .out_dir = job.sess_dir,
        .tag = job.tag,
    }) catch return;
    defer art.deinit();

    if (job.edit_gen.load(.acquire) != job.my_gen) return;
    const dll_bytes = ju.readFileAlloc(job.allocator, job.io, art.out_path, 32 * 1024 * 1024) catch return;
    defer job.allocator.free(dll_bytes);
    const dll_sha = ju.sha256PrefixedAlloc(job.allocator, dll_bytes) catch return;
    defer job.allocator.free(dll_sha);

    var upgraded: usize = 0;
    for (job.targets) |t| {
        if (job.edit_gen.load(.acquire) != job.my_gen) return;
        var nrpc: std.ArrayListUnmanaged(u8) = .empty;
        defer nrpc.deinit(job.allocator);
        nrpc.appendSlice(job.allocator, "{\"op\":\"patch_native\",\"hirId\":") catch continue;
        ju.appendJsonString(&nrpc, job.allocator, t.hir_id) catch continue;
        nrpc.print(job.allocator, ",\"fnIdx\":{d},\"dllPath\":", .{t.base_fn_idx}) catch continue;
        ju.appendJsonString(&nrpc, job.allocator, art.out_path) catch continue;
        nrpc.print(job.allocator, ",\"sha256\":\"{s}\",\"symbol\":\"tsfg_hot_fn_{d}\",\"sigHash\":", .{ dll_sha, t.patch_fn_idx }) catch continue;
        ju.appendJsonString(&nrpc, job.allocator, t.sig_hash) catch continue;
        nrpc.appendSlice(job.allocator, ",\"effectHash\":") catch continue;
        ju.appendJsonString(&nrpc, job.allocator, t.effect_hash) catch continue;
        nrpc.appendSlice(job.allocator, ",\"captureLayoutHash\":") catch continue;
        ju.appendJsonString(&nrpc, job.allocator, t.capture_layout_hash) catch continue;
        nrpc.appendSlice(job.allocator, ",\"staticSchemaHash\":") catch continue;
        ju.appendJsonString(&nrpc, job.allocator, job.static_schema_hash) catch continue;
        nrpc.appendSlice(job.allocator, ",\"abiHash\":") catch continue;
        ju.appendJsonString(&nrpc, job.allocator, job.abi_hash) catch continue;
        nrpc.print(job.allocator, ",\"targetTriple\":\"{s}\",\"codeVersion\":{d}}}", .{ rt.platform.TARGET_TRIPLE, job.code_version }) catch continue;

        if (job.conn.sendLineAlloc(nrpc.items)) |resp| {
            defer job.allocator.free(resp);
            if (tx_mod.isRpcOk(job.allocator, resp)) upgraded += 1;
        } else |_| {}
    }

    if (upgraded > 0) {
        const note = std.fmt.allocPrint(
            job.allocator,
            "{{\"event\":\"hot-reload\",\"phase\":\"native\",\"status\":\"ok\",\"appliedCount\":{d},\"codeVersion\":{d},\"tier\":\"patch_native\"}}\n",
            .{ upgraded, job.code_version },
        ) catch return;
        defer job.allocator.free(note);
        ju.writeStdout(job.io, note) catch {};
    }
}
