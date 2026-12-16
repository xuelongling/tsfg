// SPDX-License-Identifier: MIT
//! Recursive Directory-Tree Watcher, 80 ms Sliding Quiet-Period Debounce Window,
//! Module Reverse-Import Dependency Graph, and Workspace Watch Loop
//! (`tooling/tsfgc/watch/workspace-watcher.zig`).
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

pub const DEFAULT_DEBOUNCE_MS: u64 = 80;
const NS_PER_MS: u64 = 1_000_000;
const RACILY_CLEAN_WINDOW_NS: i96 = 2 * std.time.ns_per_s;

// ============================================================================
// 1. Deterministic Sliding Quiet-Period Debounce Window (`DebounceWindow`)
// ============================================================================
pub const DebouncedBatch = struct {
    generation: u64,
    paths: [][]u8,

    pub fn deinit(self: *DebouncedBatch, allocator: std.mem.Allocator) void {
        for (self.paths) |p| allocator.free(p);
        allocator.free(self.paths);
        self.* = undefined;
    }
};

fn lessThanString(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Coalesces multi-file bursts (IDE "Save All", `git switch`, codegen scripts) into a
/// single deterministic `DebouncedBatch` once `window_ns` has elapsed since the last event.
pub const DebounceWindow = struct {
    allocator: std.mem.Allocator,
    window_ns: u64,
    dirty_paths: std.StringHashMapUnmanaged(void) = .empty,
    first_event_ns: ?u64 = null,
    last_event_ns: ?u64 = null,
    batch_generation: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, debounce_ms: u64) DebounceWindow {
        return .{
            .allocator = allocator,
            .window_ns = debounce_ms * NS_PER_MS,
        };
    }

    pub fn deinit(self: *DebounceWindow) void {
        var it = self.dirty_paths.keyIterator();
        while (it.next()) |kp| self.allocator.free(kp.*);
        self.dirty_paths.deinit(self.allocator);
        self.dirty_paths = .empty;
    }

    pub fn recordChange(self: *DebounceWindow, path: []const u8, now_ns: u64) !void {
        if (!self.dirty_paths.contains(path)) {
            const copy = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(copy);
            try self.dirty_paths.put(self.allocator, copy, {});
        }
        if (self.first_event_ns == null) self.first_event_ns = now_ns;
        self.last_event_ns = now_ns;
    }

    pub fn hasPending(self: *const DebounceWindow) bool {
        return self.dirty_paths.count() > 0;
    }

    pub fn isReadyToFlush(self: *const DebounceWindow, now_ns: u64) bool {
        if (self.dirty_paths.count() == 0) return false;
        const last = self.last_event_ns orelse return false;
        return now_ns >= last +| self.window_ns;
    }

    /// Flush all coalesced paths into a lexicographically sorted `DebouncedBatch` once quiet period expires.
    pub fn flushAlloc(self: *DebounceWindow, allocator: std.mem.Allocator, now_ns: u64) !?DebouncedBatch {
        if (!self.isReadyToFlush(now_ns)) return null;

        var out_paths: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (out_paths.items) |p| allocator.free(p);
            out_paths.deinit(allocator);
        }
        var it = self.dirty_paths.keyIterator();
        while (it.next()) |kp| {
            try out_paths.append(allocator, try allocator.dupe(u8, kp.*));
        }
        const slice = try out_paths.toOwnedSlice(allocator);
        std.mem.sort([]u8, slice, {}, lessThanString);

        // Clear pending state cleanly after ownership transferred.
        var kit = self.dirty_paths.keyIterator();
        while (kit.next()) |kp| self.allocator.free(kp.*);
        self.dirty_paths.clearRetainingCapacity();
        self.first_event_ns = null;
        self.last_event_ns = null;
        self.batch_generation += 1;

        return .{
            .generation = self.batch_generation,
            .paths = slice,
        };
    }
};

// ============================================================================
// 2. Recursive Directory-Tree Watcher (`DirectoryTreeWatcher`)
// ============================================================================
pub const FileFingerprint = struct {
    mtime_ns: i96,
    size: u64,
    sha256: [32]u8,
    seen_in_scan: bool = false,
};

pub const TreeScanDelta = struct {
    changed_paths: [][]u8,
    added_paths: [][]u8,
    removed_paths: [][]u8,

    pub fn deinit(self: *TreeScanDelta, allocator: std.mem.Allocator) void {
        for (self.changed_paths) |p| allocator.free(p);
        allocator.free(self.changed_paths);
        for (self.added_paths) |p| allocator.free(p);
        allocator.free(self.added_paths);
        for (self.removed_paths) |p| allocator.free(p);
        allocator.free(self.removed_paths);
        self.* = undefined;
    }

    pub fn hasChanges(self: *const TreeScanDelta) bool {
        return self.changed_paths.len > 0 or self.added_paths.len > 0 or self.removed_paths.len > 0;
    }
};

pub fn isIgnoredDirSegment(seg: []const u8) bool {
    const ignored = [_][]const u8{
        ".git",
        ".hg",
        ".svn",
        "node_modules",
        "zig-out",
        "zig-cache",
        ".zig-cache",
        ".tsfg-cache",
        ".scratch",
        "dist",
        "build",
        "tmp",
        "out",
    };
    for (ignored) |ig| {
        if (std.mem.eql(u8, seg, ig)) return true;
    }
    return false;
}

pub fn pathContainsIgnoredDir(rel_path: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, rel_path, "/\\");
    while (it.next()) |seg| {
        if (isIgnoredDirSegment(seg)) return true;
    }
    return false;
}

pub fn isWatchedProjectFile(basename: []const u8) bool {
    if (std.mem.endsWith(u8, basename, ".ts")) return true;
    if (std.mem.eql(u8, basename, "tsfg.project.json")) return true;
    if (std.mem.eql(u8, basename, "tsfg.workspace.json")) return true;
    return false;
}

fn sha256FileBytes(io: std.Io, allocator: std.mem.Allocator, full_path: []const u8) ![32]u8 {
    const bytes = try ju.readFileAlloc(allocator, io, full_path, 32 * 1024 * 1024);
    defer allocator.free(bytes);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(bytes);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// Recursively watches one or more root directories for `.ts` and `tsfg.{project,workspace}.json`
/// additions, edits, and deletions using `(mtime_ns, size)` fast-screen + SHA-256 verification.
pub const DirectoryTreeWatcher = struct {
    allocator: std.mem.Allocator,
    roots: std.ArrayListUnmanaged([]u8) = .empty,
    files: std.StringHashMapUnmanaged(FileFingerprint) = .empty,

    pub fn init(allocator: std.mem.Allocator, root_dirs: []const []const u8) !DirectoryTreeWatcher {
        var self = DirectoryTreeWatcher{ .allocator = allocator };
        errdefer self.deinit();
        for (root_dirs) |r| {
            try self.addRoot(r);
        }
        return self;
    }

    pub fn deinit(self: *DirectoryTreeWatcher) void {
        for (self.roots.items) |r| self.allocator.free(r);
        self.roots.deinit(self.allocator);
        var it = self.files.keyIterator();
        while (it.next()) |kp| self.allocator.free(kp.*);
        self.files.deinit(self.allocator);
    }

    pub fn addRoot(self: *DirectoryTreeWatcher, root_dir: []const u8) !void {
        for (self.roots.items) |existing| {
            if (std.mem.eql(u8, existing, root_dir)) return;
        }
        try self.roots.append(self.allocator, try self.allocator.dupe(u8, root_dir));
    }

    /// Seed initial snapshot without reporting existing files as deltas.
    pub fn seedInitial(self: *DirectoryTreeWatcher, io: std.Io) !void {
        var delta = try self.scanDeltaAlloc(io, self.allocator);
        delta.deinit(self.allocator);
    }

    pub fn fileCount(self: *const DirectoryTreeWatcher) usize {
        return self.files.count();
    }

    /// Scan all roots and return added, modified, and removed watched files since the previous scan.
    pub fn scanDeltaAlloc(
        self: *DirectoryTreeWatcher,
        io: std.Io,
        out_alloc: std.mem.Allocator,
    ) !TreeScanDelta {
        var changed: std.ArrayListUnmanaged([]u8) = .empty;
        var added: std.ArrayListUnmanaged([]u8) = .empty;
        var removed: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (changed.items) |p| out_alloc.free(p);
            changed.deinit(out_alloc);
            for (added.items) |p| out_alloc.free(p);
            added.deinit(out_alloc);
            for (removed.items) |p| out_alloc.free(p);
            removed.deinit(out_alloc);
        }

        var fit = self.files.valueIterator();
        while (fit.next()) |fp| fp.seen_in_scan = false;

        const now_real_ns: i96 = std.Io.Timestamp.now(io, .real).toNanoseconds();
        var scan_incomplete = false;

        var dir_stack: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (dir_stack.items) |dp| self.allocator.free(dp);
            dir_stack.deinit(self.allocator);
        }
        for (self.roots.items) |root| {
            try dir_stack.append(self.allocator, try self.allocator.dupe(u8, root));
        }

        while (dir_stack.items.len > 0) {
            const cur_dir_path = dir_stack.pop().?;
            defer self.allocator.free(cur_dir_path);

            var dir = std.Io.Dir.cwd().openDir(io, cur_dir_path, .{ .iterate = true }) catch {
                scan_incomplete = true;
                continue;
            };
            defer dir.close(io);
            var iter = dir.iterate();

            while (true) {
                const entry_opt = iter.next(io) catch {
                    scan_incomplete = true;
                    break;
                };
                const entry = entry_opt orelse break;

                if (entry.kind == .directory) {
                    // Prune ignored directories BEFORE descending into them!
                    if (isIgnoredDirSegment(entry.name)) continue;
                    const sub_path = try std.fs.path.join(self.allocator, &.{ cur_dir_path, entry.name });
                    dir_stack.append(self.allocator, sub_path) catch |err| {
                        self.allocator.free(sub_path);
                        return err;
                    };
                    continue;
                }
                if (entry.kind != .file) continue;
                if (!isWatchedProjectFile(entry.name)) continue;

                const full = try std.fs.path.join(self.allocator, &.{ cur_dir_path, entry.name });
                defer self.allocator.free(full);

                const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch {
                    scan_incomplete = true;
                    continue;
                };
                const mtime_ns = st.mtime.toNanoseconds();
                const sz = st.size;

                if (self.files.getPtr(full)) |existing| {
                    existing.seen_in_scan = true;
                    const stat_changed = (existing.mtime_ns != mtime_ns or existing.size != sz);
                    // Racily-clean check: re-hash files modified within the last 2s to defeat coarse mtime ticks.
                    const racily_recent = (now_real_ns >= mtime_ns) and ((now_real_ns - mtime_ns) < RACILY_CLEAN_WINDOW_NS);
                    if (stat_changed or racily_recent) {
                        const cur_sha = sha256FileBytes(io, self.allocator, full) catch {
                            scan_incomplete = true;
                            continue;
                        };
                        existing.mtime_ns = mtime_ns;
                        existing.size = sz;
                        if (!std.mem.eql(u8, &cur_sha, &existing.sha256)) {
                            existing.sha256 = cur_sha;
                            try changed.append(out_alloc, try out_alloc.dupe(u8, full));
                        }
                    }
                } else {
                    const cur_sha = sha256FileBytes(io, self.allocator, full) catch {
                        scan_incomplete = true;
                        continue;
                    };
                    const key = try self.allocator.dupe(u8, full);
                    errdefer self.allocator.free(key);
                    try self.files.put(self.allocator, key, .{
                        .mtime_ns = mtime_ns,
                        .size = sz,
                        .sha256 = cur_sha,
                        .seen_in_scan = true,
                    });
                    try added.append(out_alloc, try out_alloc.dupe(u8, full));
                    try changed.append(out_alloc, try out_alloc.dupe(u8, full));
                }
            }
        }

        // Only sweep deleted files when the directory scan completed without transient I/O errors!
        if (!scan_incomplete) {
            var to_remove: std.ArrayListUnmanaged([]const u8) = .empty;
            defer to_remove.deinit(self.allocator);
            var it = self.files.iterator();
            while (it.next()) |kv| {
                if (!kv.value_ptr.seen_in_scan) {
                    try to_remove.append(self.allocator, kv.key_ptr.*);
                }
            }
            for (to_remove.items) |rm_key| {
                if (self.files.fetchRemove(rm_key)) |kv| {
                    try removed.append(out_alloc, try out_alloc.dupe(u8, kv.key));
                    try changed.append(out_alloc, try out_alloc.dupe(u8, kv.key));
                    self.allocator.free(kv.key);
                }
            }
        }

        const c_slice = try changed.toOwnedSlice(out_alloc);
        std.mem.sort([]u8, c_slice, {}, lessThanString);
        const a_slice = try added.toOwnedSlice(out_alloc);
        std.mem.sort([]u8, a_slice, {}, lessThanString);
        const r_slice = try removed.toOwnedSlice(out_alloc);
        std.mem.sort([]u8, r_slice, {}, lessThanString);

        return .{
            .changed_paths = c_slice,
            .added_paths = a_slice,
            .removed_paths = r_slice,
        };
    }

    pub fn listTrackedTsFilesAlloc(self: *const DirectoryTreeWatcher, allocator: std.mem.Allocator) ![][]u8 {
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (out.items) |p| allocator.free(p);
            out.deinit(allocator);
        }
        var it = self.files.keyIterator();
        while (it.next()) |kp| {
            if (std.mem.endsWith(u8, kp.*, ".ts")) {
                try out.append(allocator, try allocator.dupe(u8, kp.*));
            }
        }
        const slice = try out.toOwnedSlice(allocator);
        std.mem.sort([]u8, slice, {}, lessThanString);
        return slice;
    }
};

// ============================================================================
// 3. Module Reverse-Import Dependency Graph (`reverse-import-graph.zig`)
// ============================================================================
pub const reverse_import_graph = @import("reverse-import-graph.zig");
pub const ReverseImportGraph = reverse_import_graph.ReverseImportGraph;
pub const extractRelativeImportSpecifiersAlloc = reverse_import_graph.extractRelativeImportSpecifiersAlloc;

// ============================================================================
// 4. Workspace & Single-Project Build Watch Loop (`tsfgc build --watch`)
// ============================================================================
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
    mtime_ns: i96 = 0,
    size: u64 = 0,
    has_stat: bool = false,

    pub fn deinit(self: *WatchedFileState, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.sha256);
    }
};

fn statWatchedFile(io: std.Io, file_path: []const u8) ?struct { mtime_ns: i96, size: u64 } {
    const st = std.Io.Dir.cwd().statFile(io, file_path, .{}) catch return null;
    return .{ .mtime_ns = st.mtime.toNanoseconds(), .size = st.size };
}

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
    const fresh_st = statWatchedFile(io, file_path);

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
            if (fresh_st) |fs| {
                wf.mtime_ns = fs.mtime_ns;
                wf.size = fs.size;
                wf.has_stat = true;
            } else {
                wf.has_stat = false;
            }
        }
    }
}

pub fn pathIsWithinDir(norm_file: []const u8, norm_dir: []const u8) bool {
    if (!std.mem.startsWith(u8, norm_file, norm_dir)) return false;
    if (norm_file.len == norm_dir.len) return true;
    if (norm_dir.len > 0 and (norm_dir[norm_dir.len - 1] == '/' or norm_dir[norm_dir.len - 1] == '\\')) return true;
    const sep = norm_file[norm_dir.len];
    return sep == '/' or sep == '\\';
}

fn matchPathToTargetIdx(
    allocator: std.mem.Allocator,
    targets: []const WorkspaceTarget,
    file_path: []const u8,
) !?usize {
    const norm_f = try ws_graph.normalizeComparablePathAlloc(allocator, file_path);
    defer allocator.free(norm_f);
    var best_idx: ?usize = null;
    var best_len: usize = 0;
    for (targets, 0..) |t, idx| {
        const norm_dir = try ws_graph.normalizeComparablePathAlloc(allocator, t.project_dir);
        defer allocator.free(norm_dir);
        if (pathIsWithinDir(norm_f, norm_dir) and norm_dir.len >= best_len) {
            best_len = norm_dir.len;
            best_idx = idx;
        }
    }
    return best_idx;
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

    var tree_watcher = try DirectoryTreeWatcher.init(allocator, &.{});
    defer tree_watcher.deinit();
    for (targets) |t| try tree_watcher.addRoot(t.project_dir);

    // 1. Initial build pass in topological order
    for (order) |idx| {
        const t = &targets[idx];
        const mf_raw = try ws_manifest.readTargetManifestForWatchAlloc(allocator, io, t);
        defer allocator.free(mf_raw);

        var ancestor_tpkgs = try ws_graph.buildTargetAncestorTpkgMapAlloc(allocator, targets, adj, idx, &tpkg_map);
        defer ancestor_tpkgs.deinit(allocator);

        var init_opts = opts;
        init_opts.watch_epoch = 1;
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
            init_opts,
            t.emit_tbc,
            t.emit_aot,
            t.aot_mode,
            t.profile,
            t.static_module,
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
            const wst = statWatchedFile(io, wf);
            try watched.append(allocator, .{
                .path = try allocator.dupe(u8, wf),
                .sha256 = h,
                .target_idx = idx,
                .mtime_ns = if (wst) |s| s.mtime_ns else 0,
                .size = if (wst) |s| s.size else 0,
                .has_stat = wst != null,
            });
        }
        try emitWatchRebuiltEvent(allocator, io, &res, true, &.{});
    }

    try tree_watcher.seedInitial(io);

    var debouncer = DebounceWindow.init(allocator, opts.debounce_ms);
    defer debouncer.deinit();

    // Emit ready banner for host LiveReloader
    {
        var ready_ev: std.ArrayListUnmanaged(u8) = .empty;
        defer ready_ev.deinit(allocator);
        try ready_ev.appendSlice(allocator, "{\"event\":\"watching\",\"project\":");
        try ju.appendJsonString(&ready_ev, allocator, abs_root);
        try ready_ev.print(allocator, ",\"workspace\":{s},\"targetCount\":{d},\"watchedFiles\":{d},\"debounceMs\":{d}}}\n", .{
            if (is_workspace) "true" else "false",
            targets.len,
            @max(watched.items.len, tree_watcher.fileCount()),
            opts.debounce_ms,
        });
        try ju.writeStdout(io, ready_ev.items);
    }

    var rebuilt_events: usize = 0;
    var watch_epoch: u64 = 1;
    const scan_tick_ms: u64 = @max(@min(opts.poll_ms, 20), 5);
    const t_origin = std.Io.Timestamp.now(io, .awake);

    // 2. Directory-tree + sliding debounce watch loop
    while (true) {
        if (opts.max_events) |limit| {
            if (rebuilt_events >= limit) return 0;
        }
        io.sleep(.fromMilliseconds(@intCast(scan_tick_ms)), .awake) catch break;
        const now_ns = ju.elapsedNs(t_origin, io);
        const now_real_ns: i96 = std.Io.Timestamp.now(io, .real).toNanoseconds();

        // Stat-gated scan of explicit watched files (e.g. external .tpkg deps) + pruned recursive dir tree
        for (watched.items) |*wf| {
            const wst = statWatchedFile(io, wf.path);
            const need_hash = if (wst) |s| blk: {
                const stat_changed = (!wf.has_stat) or (wf.mtime_ns != s.mtime_ns) or (wf.size != s.size);
                const racily_recent = (now_real_ns >= s.mtime_ns) and ((now_real_ns - s.mtime_ns) < RACILY_CLEAN_WINDOW_NS);
                break :blk stat_changed or racily_recent;
            } else (wf.has_stat or !std.mem.eql(u8, wf.sha256, "missing"));

            if (!need_hash) continue;

            const cur_h = try hashFileOrEmptyAlloc(allocator, io, wf.path);
            if (wst) |s| {
                wf.mtime_ns = s.mtime_ns;
                wf.size = s.size;
                wf.has_stat = true;
            } else {
                wf.has_stat = false;
            }
            if (!std.mem.eql(u8, cur_h, wf.sha256)) {
                allocator.free(wf.sha256);
                wf.sha256 = cur_h;
                try debouncer.recordChange(wf.path, now_ns);
            } else {
                allocator.free(cur_h);
            }
        }
        var tree_delta = try tree_watcher.scanDeltaAlloc(io, allocator);
        defer tree_delta.deinit(allocator);
        for (tree_delta.changed_paths) |cp| {
            try debouncer.recordChange(cp, now_ns);
        }

        var batch_opt = try debouncer.flushAlloc(allocator, now_ns);
        if (batch_opt == null) continue;
        defer batch_opt.?.deinit(allocator);
        const batch = batch_opt.?;

        const dirty = try allocator.alloc(bool, targets.len);
        defer allocator.free(dirty);
        @memset(dirty, false);

        const failed_upstream = try allocator.alloc(bool, targets.len);
        defer allocator.free(failed_upstream);
        @memset(failed_upstream, false);

        var changed_slices: std.ArrayListUnmanaged([]const u8) = .empty;
        defer changed_slices.deinit(allocator);

        for (batch.paths) |bp| {
            try changed_slices.append(allocator, bp);
            var matched = false;
            const norm_bp = try ws_graph.normalizeComparablePathAlloc(allocator, bp);
            defer allocator.free(norm_bp);
            for (watched.items) |wf| {
                const norm_wf = try ws_graph.normalizeComparablePathAlloc(allocator, wf.path);
                defer allocator.free(norm_wf);
                if (std.mem.eql(u8, norm_wf, norm_bp)) {
                    ws_graph.markTransitiveDirty(adj, dirty, wf.target_idx);
                    matched = true;
                }
            }
            if (!matched) {
                if (try matchPathToTargetIdx(allocator, targets, bp)) |tidx| {
                    ws_graph.markTransitiveDirty(adj, dirty, tidx);
                }
            }
        }

        fe.invalidatePaths(changed_slices.items) catch {};

        watch_epoch += 1;
        var rebuild_opts = opts;
        rebuild_opts.clean = false;
        rebuild_opts.watch_epoch = watch_epoch;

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

            var mf_parsed_opt: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, allocator, mf_raw, .{}) catch null;
            defer if (mf_parsed_opt) |*p| p.deinit();

            var eff_emit_tbc = t.emit_tbc;
            var eff_emit_aot = t.emit_aot;
            var eff_aot_mode: []const u8 = t.aot_mode;
            var eff_profile: []const u8 = t.profile;
            var eff_static_mod: ?[]const u8 = t.static_module;

            if (mf_parsed_opt) |mp| {
                if (mp.value == .object) {
                    const mf_obj = mp.value.object;
                    const cli_force_emit = opts.emit_targets.len > 0 or opts.emit_aot;
                    const base_emit_tbc = if (is_workspace) t.emit_tbc else opts.emit_tbc;
                    const base_emit_aot = if (is_workspace) t.emit_aot else opts.emit_aot;
                    const base_aot_mode = if (is_workspace) t.aot_mode else opts.aot_mode;
                    const emit_ov = ws_manifest.parseManifestEmitOverride(mf_obj, cli_force_emit, base_emit_tbc, base_emit_aot, base_aot_mode);
                    eff_emit_tbc = emit_ov.emit_tbc;
                    eff_emit_aot = emit_ov.emit_aot;
                    eff_aot_mode = emit_ov.aot_mode;
                    if (!opts.profile_explicit and std.mem.eql(u8, opts.profile, "release")) {
                        if (mf_obj.get("aotProfile") orelse mf_obj.get("profile")) |pv| {
                            if (pv == .string and pv.string.len > 0) eff_profile = pv.string;
                        }
                    }
                    if (ws_manifest.parseManifestStaticModule(mf_obj) catch null) |sm| {
                        eff_static_mod = sm;
                    }
                }
            }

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
                eff_emit_tbc,
                eff_emit_aot,
                eff_aot_mode,
                eff_profile,
                eff_static_mod,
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
                try refreshWatchedHashForPath(allocator, io, watched.items, tp);
            }

            for (res.watched_files) |new_wf| {
                var exists_w = false;
                const wst = statWatchedFile(io, new_wf);
                for (watched.items) |*existing| {
                    if (existing.target_idx == idx and std.mem.eql(u8, existing.path, new_wf)) {
                        const fresh_h = try hashFileOrEmptyAlloc(allocator, io, new_wf);
                        allocator.free(existing.sha256);
                        existing.sha256 = fresh_h;
                        if (wst) |s| {
                            existing.mtime_ns = s.mtime_ns;
                            existing.size = s.size;
                            existing.has_stat = true;
                        } else {
                            existing.has_stat = false;
                        }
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
                        .mtime_ns = if (wst) |s| s.mtime_ns else 0,
                        .size = if (wst) |s| s.size else 0,
                        .has_stat = wst != null,
                    });
                }
            }

            try emitWatchRebuiltEvent(allocator, io, &res, false, changed_slices.items);
            rebuilt_events += 1;
            if (opts.max_events) |limit| {
                if (rebuilt_events >= limit) return 0;
            }
        }
    }

    return 0;
}

// ============================================================================
// Unit Tests: Sliding Debounce Window, DirectoryTreeWatcher & ReverseImportGraph
// ============================================================================
test "DebounceWindow coalesces multi-file burst across sliding 80ms quiet window" {
    const alloc = std.testing.allocator;
    var db = DebounceWindow.init(alloc, DEFAULT_DEBOUNCE_MS);
    defer db.deinit();

    // Save All burst: 3 files modified at t=0ms, t=30ms, t=60ms
    try db.recordChange("/proj/src/c.ts", 0 * NS_PER_MS);
    try db.recordChange("/proj/src/a.ts", 30 * NS_PER_MS);
    try db.recordChange("/proj/src/b.ts", 60 * NS_PER_MS);
    try db.recordChange("/proj/src/a.ts", 65 * NS_PER_MS); // duplicate path slides window to 65+80=145ms

    try std.testing.expect(db.hasPending());
    try std.testing.expect(!db.isReadyToFlush(144 * NS_PER_MS));
    try std.testing.expect((try db.flushAlloc(alloc, 144 * NS_PER_MS)) == null);

    // At t=145ms quiet window expires -> ONE sorted deduplicated batch!
    var batch = (try db.flushAlloc(alloc, 145 * NS_PER_MS)).?;
    defer batch.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 1), batch.generation);
    try std.testing.expectEqual(@as(usize, 3), batch.paths.len);
    try std.testing.expectEqualStrings("/proj/src/a.ts", batch.paths[0]);
    try std.testing.expectEqualStrings("/proj/src/b.ts", batch.paths[1]);
    try std.testing.expectEqualStrings("/proj/src/c.ts", batch.paths[2]);
    try std.testing.expect(!db.hasPending());
}

test "workspace-watcher regressions: path boundary check and ignored directory pruning" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // 1. Path boundary check: `/ws/pkg-extra/a.ts` MUST NOT match `/ws/pkg`!
    try std.testing.expect(pathIsWithinDir("/ws/pkg/src/a.ts", "/ws/pkg"));
    try std.testing.expect(pathIsWithinDir("/ws/pkg/a.ts", "/ws/pkg/"));
    try std.testing.expect(!pathIsWithinDir("/ws/pkg-extra/a.ts", "/ws/pkg"));

    // 2. DirectoryTreeWatcher prunes `.git` and `node_modules` BEFORE descent
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(tmp_abs);

    const good_ts = try std.fs.path.join(alloc, &.{ tmp_abs, "src", "main.ts" });
    defer alloc.free(good_ts);
    const ignored_ts = try std.fs.path.join(alloc, &.{ tmp_abs, "node_modules", "dep", "index.ts" });
    defer alloc.free(ignored_ts);
    try ju.writeFileBytes(io, good_ts, "export const x = 1;\n");
    try ju.writeFileBytes(io, ignored_ts, "export const y = 2;\n");

    var watcher = try DirectoryTreeWatcher.init(alloc, &.{tmp_abs});
    defer watcher.deinit();
    try watcher.seedInitial(io);
    try std.testing.expectEqual(@as(usize, 1), watcher.fileCount());
}

test {
    _ = reverse_import_graph;
}
