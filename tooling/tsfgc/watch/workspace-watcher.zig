// SPDX-License-Identifier: MIT
//! Workspace & single-project watch loop, file-change polling, and structured NDJSON
//! event emission (`tsfgc build --watch --json-events`) extracted from `workspace-build.zig`.
const std = @import("std");
const args_mod = @import("../args.zig");
const ju = @import("../json-util.zig");
const paths = @import("../paths.zig");
const fe_mod = @import("../frontend-client.zig");
const core_mod = @import("../core-ir-bridge.zig");
const ws_manifest = @import("../workspace-manifest.zig");
const ws_graph = @import("../workspace-graph.zig");
const ws_build = @import("../workspace-build.zig");

const WorkspaceTarget = ws_manifest.WorkspaceTarget;
const TargetBuildOutcome = ws_manifest.TargetBuildOutcome;

pub fn emitWatchRebuiltEvent(
    allocator: std.mem.Allocator,
    io: std.Io,
    res: *const TargetBuildOutcome,
    initial: bool,
    changed_files: []const []const u8,
) !void {
    var ev: std.ArrayListUnmanaged(u8) = .empty;
    defer ev.deinit(allocator);
    try ev.appendSlice(allocator, "{\"event\":\"rebuilt\",\"initial\":");
    try ev.appendSlice(allocator, if (initial) "true" else "false");
    try ev.appendSlice(allocator, ",\"target\":");
    try ju.appendJsonString(&ev, allocator, res.name);
    try ev.appendSlice(allocator, ",\"projectDir\":");
    try ju.appendJsonString(&ev, allocator, res.project_dir);
    try ev.appendSlice(allocator, ",\"tbc\":");
    try ws_manifest.appendNullableJsonStr(&ev, allocator, res.bc_path);
    try ev.appendSlice(allocator, ",\"tpkg\":");
    try ws_manifest.appendNullableJsonStr(&ev, allocator, res.tpkg_path);
    try ev.appendSlice(allocator, ",\"aot\":");
    try ws_manifest.appendNullableJsonStr(&ev, allocator, res.aot_path);
    try ev.appendSlice(allocator, ",\"buildKey\":");
    try ju.appendJsonString(&ev, allocator, res.build_key);
    try ev.print(allocator, ",\"cacheHit\":{s},\"skipped\":{s},\"singlePassDualEmit\":{s},\"ms\":{d:.2}", .{
        if (res.cache_hit) "true" else "false",
        if (res.cache_hit) "true" else "false",
        if (res.single_pass_dual_emit) "true" else "false",
        ju.StageTimingsNs.nsToMs2(res.timings.effectiveTotalNs()),
    });
    if (changed_files.len > 0) {
        try ev.appendSlice(allocator, ",\"changedFiles\":[");
        for (changed_files, 0..) |cf, i| {
            if (i > 0) try ev.append(allocator, ',');
            try ju.appendJsonString(&ev, allocator, cf);
        }
        try ev.append(allocator, ']');
    }
    try ev.appendSlice(allocator, "}\n");
    try ju.writeStdout(io, ev.items);
}

pub fn emitWatchErrorEvent(
    allocator: std.mem.Allocator,
    io: std.Io,
    target_name: []const u8,
    project_dir: []const u8,
    err_msg: []const u8,
    elapsed_ns: u64,
) !void {
    var ev: std.ArrayListUnmanaged(u8) = .empty;
    defer ev.deinit(allocator);
    try ev.appendSlice(allocator, "{\"event\":\"error\",\"target\":");
    try ju.appendJsonString(&ev, allocator, target_name);
    try ev.appendSlice(allocator, ",\"projectDir\":");
    try ju.appendJsonString(&ev, allocator, project_dir);
    try ev.appendSlice(allocator, ",\"message\":");
    try ju.appendJsonString(&ev, allocator, err_msg);
    try ev.print(allocator, ",\"ms\":{d:.2}}}\n", .{ju.StageTimingsNs.nsToMs2(elapsed_ns)});
    try ju.writeStdout(io, ev.items);
}

pub const WatchedFileState = struct {
    path: []u8,
    sha256: []u8,
    target_idx: usize,

    pub fn deinit(self: *WatchedFileState, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.sha256);
    }
};

pub fn hashFileOrEmptyAlloc(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8) ![]u8 {
    if (ju.readFileAlloc(allocator, io, file_path, 32 * 1024 * 1024)) |bytes| {
        defer allocator.free(bytes);
        return ju.sha256HexAlloc(allocator, bytes);
    } else |_| {
        return allocator.dupe(u8, "missing");
    }
}

pub fn refreshWatchedHashForPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    watched: []WatchedFileState,
    file_path: []const u8,
) !void {
    const norm_target = try ws_graph.normalizeComparablePathAlloc(allocator, file_path);
    defer allocator.free(norm_target);
    var fresh_hash: ?[]u8 = null;
    defer if (fresh_hash) |fh| allocator.free(fh);

    for (watched) |*wf| {
        const norm_wf = try ws_graph.normalizeComparablePathAlloc(allocator, wf.path);
        defer allocator.free(norm_wf);
        if (std.mem.eql(u8, norm_wf, norm_target)) {
            if (fresh_hash == null) {
                fresh_hash = try hashFileOrEmptyAlloc(allocator, io, file_path);
            }
            const dup = try allocator.dupe(u8, fresh_hash.?);
            allocator.free(wf.sha256);
            wf.sha256 = dup;
        }
    }
}

pub fn runBuildWatchLoop(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    abs_root: []const u8,
    is_workspace: bool,
    targets: []const WorkspaceTarget,
    order: []const usize,
    opts: args_mod.BuildOpts,
) !u8 {
    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();

    const adj = try ws_graph.buildDownstreamAdjacency(allocator, targets);
    defer {
        for (adj) |*l| l.deinit(allocator);
        allocator.free(adj);
    }

    var tpkg_map = std.StringHashMapUnmanaged([]const u8).empty;
    defer tpkg_map.deinit(allocator);
    var tpkg_owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (tpkg_owned.items) |s| allocator.free(s);
        tpkg_owned.deinit(allocator);
    }

    var watched: std.ArrayListUnmanaged(WatchedFileState) = .empty;
    defer {
        for (watched.items) |*w| w.deinit(allocator);
        watched.deinit(allocator);
    }

    // 1. Initial build pass in topological order
    for (order) |idx| {
        const t = &targets[idx];
        const mf_raw = try ws_manifest.readTargetManifestForWatchAlloc(allocator, io, t);
        defer allocator.free(mf_raw);

        var ancestor_tpkgs = try ws_graph.buildTargetAncestorTpkgMapAlloc(allocator, targets, adj, idx, &tpkg_map);
        defer ancestor_tpkgs.deinit(allocator);

        const t_step = std.Io.Timestamp.now(io, .awake);
        var res = ws_build.buildSingleTargetWithClients(
            allocator,
            io,
            sdk,
            &fe,
            &bridge,
            t.project_dir,
            t.manifest_path,
            mf_raw,
            t.out_dir,
            t.cache_dir,
            opts,
            t.emit_tbc,
            t.emit_aot,
            t.aot_mode,
            t.profile,
            &ancestor_tpkgs,
        ) catch |err| {
            try emitWatchErrorEvent(allocator, io, t.name, t.project_dir, @errorName(err), ju.elapsedNs(t_step, io));
            return 2;
        };
        defer res.deinit();

        if (res.tpkg_path) |tp| {
            const tp_copy = try allocator.dupe(u8, tp);
            try tpkg_owned.append(allocator, tp_copy);
            try tpkg_map.put(allocator, t.name, tp_copy);
        }
        for (res.watched_files) |wf| {
            const h = try hashFileOrEmptyAlloc(allocator, io, wf);
            try watched.append(allocator, .{
                .path = try allocator.dupe(u8, wf),
                .sha256 = h,
                .target_idx = idx,
            });
        }
        try emitWatchRebuiltEvent(allocator, io, &res, true, &.{});
    }

    // Emit ready banner for host LiveReloader
    {
        var ready_ev: std.ArrayListUnmanaged(u8) = .empty;
        defer ready_ev.deinit(allocator);
        try ready_ev.appendSlice(allocator, "{\"event\":\"watching\",\"project\":");
        try ju.appendJsonString(&ready_ev, allocator, abs_root);
        try ready_ev.print(allocator, ",\"workspace\":{s},\"targetCount\":{d},\"watchedFiles\":{d}}}\n", .{
            if (is_workspace) "true" else "false",
            targets.len,
            watched.items.len,
        });
        try ju.writeStdout(io, ready_ev.items);
    }

    var rebuilt_events: usize = 0;
    const poll_ns = @max(opts.poll_ms, 10);

    // 2. Polling watch loop
    while (true) {
        if (opts.max_events) |limit| {
            if (rebuilt_events >= limit) return 0;
        }
        io.sleep(.fromMilliseconds(@intCast(poll_ns)), .awake) catch break;

        const dirty = try allocator.alloc(bool, targets.len);
        defer allocator.free(dirty);
        @memset(dirty, false);

        const failed_upstream = try allocator.alloc(bool, targets.len);
        defer allocator.free(failed_upstream);
        @memset(failed_upstream, false);

        var changed_paths: std.ArrayListUnmanaged([]const u8) = .empty;
        defer changed_paths.deinit(allocator);

        for (watched.items) |*wf| {
            const cur_h = try hashFileOrEmptyAlloc(allocator, io, wf.path);
            if (!std.mem.eql(u8, cur_h, wf.sha256)) {
                allocator.free(wf.sha256);
                wf.sha256 = cur_h;
                ws_graph.markTransitiveDirty(adj, dirty, wf.target_idx);
                try changed_paths.append(allocator, wf.path);
            } else {
                allocator.free(cur_h);
            }
        }

        if (changed_paths.items.len == 0) continue;

        fe.invalidatePaths(changed_paths.items) catch {};

        var rebuild_opts = opts;
        rebuild_opts.clean = false;

        for (order) |idx| {
            if (!dirty[idx]) continue;
            if (failed_upstream[idx]) continue;
            const t = &targets[idx];
            const mf_raw = ws_manifest.readTargetManifestForWatchAlloc(allocator, io, t) catch |err| {
                ws_graph.markTransitiveDirty(adj, failed_upstream, idx);
                try emitWatchErrorEvent(allocator, io, t.name, t.project_dir, @errorName(err), 0);
                rebuilt_events += 1;
                if (opts.max_events) |limit| {
                    if (rebuilt_events >= limit) return 0;
                }
                continue;
            };
            defer allocator.free(mf_raw);

            var ancestor_tpkgs = try ws_graph.buildTargetAncestorTpkgMapAlloc(allocator, targets, adj, idx, &tpkg_map);
            defer ancestor_tpkgs.deinit(allocator);

            const t_step = std.Io.Timestamp.now(io, .awake);
            var res = ws_build.buildSingleTargetWithClients(
                allocator,
                io,
                sdk,
                &fe,
                &bridge,
                t.project_dir,
                t.manifest_path,
                mf_raw,
                t.out_dir,
                t.cache_dir,
                rebuild_opts,
                t.emit_tbc,
                t.emit_aot,
                t.aot_mode,
                t.profile,
                &ancestor_tpkgs,
            ) catch |err| {
                ws_graph.markTransitiveDirty(adj, failed_upstream, idx);
                try emitWatchErrorEvent(allocator, io, t.name, t.project_dir, @errorName(err), ju.elapsedNs(t_step, io));
                rebuilt_events += 1;
                if (opts.max_events) |limit| {
                    if (rebuilt_events >= limit) return 0;
                }
                continue;
            };
            defer res.deinit();

            if (res.tpkg_path) |tp| {
                const tp_copy = try allocator.dupe(u8, tp);
                try tpkg_owned.append(allocator, tp_copy);
                try tpkg_map.put(allocator, t.name, tp_copy);
                // Refresh any downstream watched entry pointing at this rebuilt .tpkg
                // so the next poll does not treat our own emitted output as a new edit.
                try refreshWatchedHashForPath(allocator, io, watched.items, tp);
            }

            // Register newly discovered source modules and refresh watched hashes for this target
            for (res.watched_files) |new_wf| {
                var exists_w = false;
                for (watched.items) |*existing| {
                    if (existing.target_idx == idx and std.mem.eql(u8, existing.path, new_wf)) {
                        const fresh_h = try hashFileOrEmptyAlloc(allocator, io, new_wf);
                        allocator.free(existing.sha256);
                        existing.sha256 = fresh_h;
                        exists_w = true;
                        break;
                    }
                }
                if (!exists_w) {
                    const h = try hashFileOrEmptyAlloc(allocator, io, new_wf);
                    try watched.append(allocator, .{
                        .path = try allocator.dupe(u8, new_wf),
                        .sha256 = h,
                        .target_idx = idx,
                    });
                }
            }

            try emitWatchRebuiltEvent(allocator, io, &res, false, changed_paths.items);
            rebuilt_events += 1;
            if (opts.max_events) |limit| {
                if (rebuilt_events >= limit) return 0;
            }
        }
    }

    return 0;
}
