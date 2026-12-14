// SPDX-License-Identifier: MIT
//! Workspace & Incremental Project Builder (`tsfgc build`), Single-Pass Dual-Artifact
//! Emission (`--emit tbc,hot-dll|tbc,hot-so`), Content-Addressed Caching (`.tsfg-cache/`),
//! and Structured NDJSON Watch Mode (`tsfgc build --watch --json-events`).
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");
const fe_mod = @import("frontend-client.zig");
const core_mod = @import("core-ir-bridge.zig");
const aot_mod = @import("aot-linker.zig");
const pkg_mod = @import("pkg-manager.zig");
const pkg_deps = @import("pkg-deps.zig");
const pkg_tmeta = @import("pkg-tmeta-policy.zig");

pub const TopoNodeInput = struct {
    name: []const u8,
    rel_path: []const u8 = "",
    project_dir: []const u8 = "",
    out_tpkg_path: []const u8 = "",
    depends_on: []const []const u8 = &.{},
    dep_pkg_names: []const []const u8 = &.{},
    dep_pkg_paths: []const []const u8 = &.{},
};

pub const TopoSortResult = union(enum) {
    ok: []usize,
    cycle: []u8,

    pub fn deinit(self: *TopoSortResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |ord| allocator.free(ord),
            .cycle => |msg| allocator.free(msg),
        }
        self.* = undefined;
    }
};

fn normalizeComparablePathAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer parts.deinit(allocator);
    const is_abs = raw.len > 0 and (raw[0] == '/' or raw[0] == '\\' or (raw.len >= 2 and raw[1] == ':'));
    var it = std.mem.tokenizeAny(u8, raw, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
            } else if (!is_abs) {
                try parts.append(allocator, seg);
            }
            continue;
        }
        try parts.append(allocator, seg);
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    if (is_abs and (raw[0] == '/' or raw[0] == '\\')) {
        try out.append(allocator, '/');
    }
    for (parts.items, 0..) |p, idx| {
        if (idx > 0) try out.append(allocator, '/');
        for (p) |ch| {
            try out.append(allocator, if (rt.platform.IS_WINDOWS) std.ascii.toLower(ch) else ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn findTargetByRef(
    allocator: std.mem.Allocator,
    nodes: []const TopoNodeInput,
    norm_rels: []const []const u8,
    norm_dirs: []const []const u8,
    norm_tpkgs: []const []const u8,
    ref: []const u8,
) !?usize {
    if (ref.len == 0) return null;
    for (nodes, 0..) |n, i| {
        if (std.mem.eql(u8, n.name, ref)) return i;
    }
    const norm_ref = try normalizeComparablePathAlloc(allocator, ref);
    defer allocator.free(norm_ref);
    for (norm_rels, 0..) |nr, i| {
        if (nr.len > 0 and std.mem.eql(u8, nr, norm_ref)) return i;
    }
    for (norm_dirs, 0..) |ndir, i| {
        if (ndir.len > 0 and std.mem.eql(u8, ndir, norm_ref)) return i;
    }
    for (norm_tpkgs, 0..) |nt, i| {
        if (nt.len > 0 and std.mem.eql(u8, nt, norm_ref)) return i;
    }
    return null;
}

/// Deterministic Kahn topological sort over workspace targets using explicit `dependsOn`
/// plus inferred `.tpkg` package name / output path edges. Tie-breaks lexicographically
/// by `(name, rel_path)` and reports `r12-workspace-cycle` on circular graphs.
pub fn topoSortWorkspaceNodesAlloc(
    allocator: std.mem.Allocator,
    nodes: []const TopoNodeInput,
) !TopoSortResult {
    const n = nodes.len;
    if (n == 0) return .{ .ok = try allocator.alloc(usize, 0) };

    var norm_rels = try allocator.alloc([]u8, n);
    defer {
        for (norm_rels) |s| allocator.free(s);
        allocator.free(norm_rels);
    }
    var norm_dirs = try allocator.alloc([]u8, n);
    defer {
        for (norm_dirs) |s| allocator.free(s);
        allocator.free(norm_dirs);
    }
    var norm_tpkgs = try allocator.alloc([]u8, n);
    defer {
        for (norm_tpkgs) |s| allocator.free(s);
        allocator.free(norm_tpkgs);
    }
    for (nodes, 0..) |nd, i| {
        norm_rels[i] = try normalizeComparablePathAlloc(allocator, nd.rel_path);
        norm_dirs[i] = try normalizeComparablePathAlloc(allocator, nd.project_dir);
        norm_tpkgs[i] = try normalizeComparablePathAlloc(allocator, nd.out_tpkg_path);
    }

    var adj = try allocator.alloc(std.ArrayListUnmanaged(usize), n);
    for (0..n) |i| adj[i] = .empty;
    defer {
        for (adj) |*list| list.deinit(allocator);
        allocator.free(adj);
    }
    const indeg = try allocator.alloc(usize, n);
    defer allocator.free(indeg);
    @memset(indeg, 0);

    const addEdge = struct {
        fn add(
            alloc: std.mem.Allocator,
            graph: []std.ArrayListUnmanaged(usize),
            indegree: []usize,
            from: usize,
            to: usize,
        ) !void {
            if (from == to) return;
            for (graph[from].items) |existing| {
                if (existing == to) return;
            }
            try graph[from].append(alloc, to);
            indegree[to] += 1;
        }
    }.add;

    for (nodes, 0..) |nd, consumer| {
        for (nd.depends_on) |dep_ref| {
            if (try findTargetByRef(allocator, nodes, norm_rels, norm_dirs, norm_tpkgs, dep_ref)) |dep_idx| {
                if (dep_idx == consumer) {
                    const msg = try std.fmt.allocPrint(
                        allocator,
                        "r12-workspace-cycle: target '{s}' depends on itself",
                        .{nd.name},
                    );
                    return .{ .cycle = msg };
                }
                try addEdge(allocator, adj, indeg, dep_idx, consumer);
            } else {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "r12-workspace-dep-missing: target '{s}' dependsOn unknown target '{s}'",
                    .{ nd.name, dep_ref },
                );
                return .{ .cycle = msg };
            }
        }
        for (nd.dep_pkg_names) |dep_name| {
            if (try findTargetByRef(allocator, nodes, norm_rels, norm_dirs, norm_tpkgs, dep_name)) |dep_idx| {
                if (dep_idx == consumer) {
                    const msg = try std.fmt.allocPrint(
                        allocator,
                        "r12-workspace-cycle: target '{s}' depends on itself",
                        .{nd.name},
                    );
                    return .{ .cycle = msg };
                }
                try addEdge(allocator, adj, indeg, dep_idx, consumer);
            }
        }
        for (nd.dep_pkg_paths) |dep_path| {
            if (try findTargetByRef(allocator, nodes, norm_rels, norm_dirs, norm_tpkgs, dep_path)) |dep_idx| {
                if (dep_idx == consumer) {
                    const msg = try std.fmt.allocPrint(
                        allocator,
                        "r12-workspace-cycle: target '{s}' depends on itself",
                        .{nd.name},
                    );
                    return .{ .cycle = msg };
                }
                try addEdge(allocator, adj, indeg, dep_idx, consumer);
            }
        }
    }

    var ready: std.ArrayListUnmanaged(usize) = .empty;
    defer ready.deinit(allocator);
    for (0..n) |i| {
        if (indeg[i] == 0) try ready.append(allocator, i);
    }

    var ordered: std.ArrayListUnmanaged(usize) = .empty;
    errdefer ordered.deinit(allocator);

    while (ready.items.len > 0) {
        // Deterministic lexicographical tie-break by (name, rel_path)
        var best_pos: usize = 0;
        for (1..ready.items.len) |pos| {
            const a = nodes[ready.items[pos]];
            const b = nodes[ready.items[best_pos]];
            const ord_name = std.mem.order(u8, a.name, b.name);
            const better = if (ord_name != .eq)
                ord_name == .lt
            else
                std.mem.order(u8, a.rel_path, b.rel_path) == .lt;
            if (better) best_pos = pos;
        }
        const cur = ready.orderedRemove(best_pos);
        try ordered.append(allocator, cur);

        for (adj[cur].items) |nxt| {
            indeg[nxt] -= 1;
            if (indeg[nxt] == 0) try ready.append(allocator, nxt);
        }
    }

    if (ordered.items.len != n) {
        ordered.deinit(allocator);
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.appendSlice(allocator, "r12-workspace-cycle: circular dependency detected among workspace targets [");
        var first = true;
        for (0..n) |i| {
            if (indeg[i] > 0) {
                if (!first) try buf.appendSlice(allocator, ", ");
                first = false;
                try buf.appendSlice(allocator, nodes[i].name);
            }
        }
        try buf.append(allocator, ']');
        return .{ .cycle = try buf.toOwnedSlice(allocator) };
    }

    return .{ .ok = try ordered.toOwnedSlice(allocator) };
}

pub const WorkspaceTarget = struct {
    name: []u8,
    rel_path: []u8,
    project_dir: []u8,
    manifest_path: []u8,
    out_dir: []u8,
    cache_dir: []u8,
    out_tpkg_path: []u8,
    inline_manifest_json: ?[]u8 = null,
    explicit_depends_on: [][]u8,
    dep_pkg_names: [][]u8,
    dep_pkg_paths: [][]u8,
    emit_tbc: bool = true,
    emit_aot: bool = false,
    aot_mode: []u8,
    profile: []u8,

    pub fn deinit(self: *WorkspaceTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.rel_path);
        allocator.free(self.project_dir);
        allocator.free(self.manifest_path);
        allocator.free(self.out_dir);
        allocator.free(self.cache_dir);
        allocator.free(self.out_tpkg_path);
        if (self.inline_manifest_json) |j| allocator.free(j);
        for (self.explicit_depends_on) |s| allocator.free(s);
        allocator.free(self.explicit_depends_on);
        for (self.dep_pkg_names) |s| allocator.free(s);
        allocator.free(self.dep_pkg_names);
        for (self.dep_pkg_paths) |s| allocator.free(s);
        allocator.free(self.dep_pkg_paths);
        allocator.free(self.aot_mode);
        allocator.free(self.profile);
        self.* = undefined;
    }
};

pub const TargetBuildOutcome = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    project_dir: []u8,
    build_key: []u8,
    output_digest: []u8,
    reflection_mode: []u8,
    cache_hit: bool = false,
    single_pass_dual_emit: bool = false,
    abi_path: ?[]u8 = null,
    tmeta_path: ?[]u8 = null,
    bc_path: ?[]u8 = null,
    tpkg_path: ?[]u8 = null,
    zig_path: ?[]u8 = null,
    dts_path: ?[]u8 = null,
    aot_path: ?[]u8 = null,
    pdb_path: ?[]u8 = null,
    watched_files: [][]u8 = &.{},
    timings: ju.StageTimingsNs = .{},

    pub fn deinit(self: *TargetBuildOutcome) void {
        self.allocator.free(self.name);
        self.allocator.free(self.project_dir);
        self.allocator.free(self.build_key);
        self.allocator.free(self.output_digest);
        self.allocator.free(self.reflection_mode);
        if (self.abi_path) |p| self.allocator.free(p);
        if (self.tmeta_path) |p| self.allocator.free(p);
        if (self.bc_path) |p| self.allocator.free(p);
        if (self.tpkg_path) |p| self.allocator.free(p);
        if (self.zig_path) |p| self.allocator.free(p);
        if (self.dts_path) |p| self.allocator.free(p);
        if (self.aot_path) |p| self.allocator.free(p);
        if (self.pdb_path) |p| self.allocator.free(p);
        for (self.watched_files) |f| self.allocator.free(f);
        if (self.watched_files.len > 0) self.allocator.free(self.watched_files);
        self.* = undefined;
    }
};

fn resolveManifestAndRootAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: args_mod.BuildOpts,
) !struct { abs_proj: []u8, manifest_path: []u8 } {
    if (opts.project_file) |pf| {
        const abs_mf = try ju.resolvePathAlloc(allocator, io, pf);
        errdefer allocator.free(abs_mf);
        const abs_dir = try allocator.dupe(u8, std.fs.path.dirname(abs_mf) orelse ".");
        return .{ .abs_proj = abs_dir, .manifest_path = abs_mf };
    }
    const abs_in = try ju.resolvePathAlloc(allocator, io, opts.project_dir);
    errdefer allocator.free(abs_in);
    if (std.mem.endsWith(u8, abs_in, ".json") and ju.fileExists(io, abs_in)) {
        const abs_dir = try allocator.dupe(u8, std.fs.path.dirname(abs_in) orelse ".");
        return .{ .abs_proj = abs_dir, .manifest_path = abs_in };
    }
    const mf = try std.fs.path.join(allocator, &.{ abs_in, "tsfg.project.json" });
    return .{ .abs_proj = abs_in, .manifest_path = mf };
}

fn parseManifestEmitOverride(
    mf: std.json.ObjectMap,
    force_cli_override: bool,
    default_emit_tbc: bool,
    default_emit_aot: bool,
    default_aot_mode: []const u8,
) struct { emit_tbc: bool, emit_aot: bool, aot_mode: []const u8 } {
    if (force_cli_override) {
        return .{
            .emit_tbc = default_emit_tbc,
            .emit_aot = default_emit_aot,
            .aot_mode = default_aot_mode,
        };
    }
    var emit_tbc = default_emit_tbc;
    var emit_aot = default_emit_aot;
    var aot_mode = default_aot_mode;
    if (mf.get("emit")) |ev| {
        if (ev == .array and ev.array.items.len > 0) {
            emit_tbc = false;
            emit_aot = false;
            for (ev.array.items) |it| {
                if (it != .string) continue;
                if (std.mem.eql(u8, it.string, "tbc") or std.mem.eql(u8, it.string, "tpkg") or std.mem.eql(u8, it.string, "bytecode")) {
                    emit_tbc = true;
                } else {
                    emit_aot = true;
                    aot_mode = it.string;
                }
            }
        } else if (ev == .string and ev.string.len > 0) {
            emit_tbc = false;
            emit_aot = false;
            var it = std.mem.splitScalar(u8, ev.string, ',');
            while (it.next()) |raw_tok| {
                const tok = std.mem.trim(u8, raw_tok, " \t");
                if (tok.len == 0) continue;
                if (std.mem.eql(u8, tok, "tbc") or std.mem.eql(u8, tok, "tpkg") or std.mem.eql(u8, tok, "bytecode")) {
                    emit_tbc = true;
                } else {
                    emit_aot = true;
                    aot_mode = tok;
                }
            }
        }
    }
    if (mf.get("aotMode")) |mv| {
        if (mv == .string and mv.string.len > 0) {
            emit_aot = true;
            aot_mode = mv.string;
        }
    }
    return .{ .emit_tbc = emit_tbc, .emit_aot = emit_aot, .aot_mode = aot_mode };
}

fn scanDepsMetadataFromManifest(
    allocator: std.mem.Allocator,
    abs_proj: []const u8,
    mf: std.json.ObjectMap,
    dep_names: *std.ArrayListUnmanaged([]u8),
    dep_paths: *std.ArrayListUnmanaged([]u8),
    explicit_deps: *std.ArrayListUnmanaged([]u8),
) !void {
    if (mf.get("dependsOn")) |dov| {
        if (dov == .array) {
            for (dov.array.items) |it| {
                if (it == .string and it.string.len > 0) {
                    const s = it.string;
                    if (std.mem.startsWith(u8, s, "./") or std.mem.startsWith(u8, s, "../") or
                        std.mem.startsWith(u8, s, ".\\") or std.mem.startsWith(u8, s, "..\\"))
                    {
                        const resolved = try std.fs.path.resolve(allocator, &.{ abs_proj, s });
                        try explicit_deps.append(allocator, resolved);
                    } else {
                        try explicit_deps.append(allocator, try allocator.dupe(u8, s));
                    }
                }
            }
        }
    }
    if (mf.get("dependencies")) |dv| {
        if (dv == .object) {
            var it = dv.object.iterator();
            while (it.next()) |ent| {
                if (ent.key_ptr.len > 0) {
                    try dep_names.append(allocator, try allocator.dupe(u8, ent.key_ptr.*));
                }
                if (ent.value_ptr.* == .string and ent.value_ptr.string.len > 0 and
                    !std.mem.startsWith(u8, ent.value_ptr.string, "workspace:"))
                {
                    const resolved = if (std.fs.path.isAbsolute(ent.value_ptr.string))
                        try allocator.dupe(u8, ent.value_ptr.string)
                    else
                        try std.fs.path.resolve(allocator, &.{ abs_proj, ent.value_ptr.string });
                    try dep_paths.append(allocator, resolved);
                }
            }
        } else if (dv == .array) {
            for (dv.array.items) |item| {
                if (item != .object) continue;
                if (item.object.get("name")) |nv| {
                    if (nv == .string and nv.string.len > 0) {
                        try dep_names.append(allocator, try allocator.dupe(u8, nv.string));
                    }
                }
                if (item.object.get("path") orelse item.object.get("packagePath")) |pv| {
                    if (pv == .string and pv.string.len > 0 and !std.mem.startsWith(u8, pv.string, "workspace:")) {
                        const resolved = if (std.fs.path.isAbsolute(pv.string))
                            try allocator.dupe(u8, pv.string)
                        else
                            try std.fs.path.resolve(allocator, &.{ abs_proj, pv.string });
                        try dep_paths.append(allocator, resolved);
                    }
                }
            }
        }
    }
}

fn sanitizeArtifactStemAlloc(allocator: std.mem.Allocator, proj_name: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    for (proj_name) |ch| {
        if (ch == '/' or ch == '\\') {
            try buf.append(allocator, '_');
        } else if (ch == '@') {
            // Strip leading scope '@' from `@scope/pkg` -> `scope_pkg`
            continue;
        } else {
            try buf.append(allocator, ch);
        }
    }
    if (buf.items.len == 0) try buf.appendSlice(allocator, "tsfg_app");
    return buf.toOwnedSlice(allocator);
}

fn buildAotOutputPathAlloc(
    allocator: std.mem.Allocator,
    out_dir: []const u8,
    proj_name: []const u8,
    target: []const u8,
    aot_mode: []const u8,
) ![]u8 {
    const stem = try sanitizeArtifactStemAlloc(allocator, proj_name);
    defer allocator.free(stem);
    const ext = aot_mod.aotOutputExt(target, aot_mode);
    const eff_mode = aot_mod.effectiveAotMode(target, aot_mode);
    const is_linux = std.mem.eql(u8, target, "linux-x86_64-gnu");
    const is_so = std.mem.eql(u8, eff_mode, "so") or std.mem.eql(u8, eff_mode, "hot-so");
    if (is_linux and is_so) {
        return std.fmt.allocPrint(allocator, "{s}/lib{s}.so", .{ out_dir, stem });
    }
    if (ext.len == 0) {
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ out_dir, stem });
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ out_dir, stem, ext });
}

fn cacheArtifactExt(target: []const u8, aot_mode: []const u8) []const u8 {
    const ext = aot_mod.aotOutputExt(target, aot_mode);
    return if (ext.len == 0) "bin" else ext;
}

fn appendUniquePath(
    allocator: std.mem.Allocator,
    list: *std.ArrayListUnmanaged([]u8),
    seen: *std.StringHashMapUnmanaged(void),
    p: []const u8,
) !void {
    if (p.len == 0 or seen.contains(p)) return;
    const dup = try allocator.dupe(u8, p);
    errdefer allocator.free(dup);
    try seen.put(allocator, dup, {});
    try list.append(allocator, dup);
}

/// Build a single target using shared `FrontendClient` and `CoreIrBridge` instances.
/// When both `.tbc` and an AOT artifact are requested (`--emit tbc,hot-dll|tbc,hot-so` or `--aot`),
/// executes ONE frontend compile + ONE Core IR verification/codegen pass and caches both outputs.
pub fn buildSingleTargetWithClients(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    fe: *fe_mod.FrontendClient,
    bridge: *core_mod.CoreIrBridge,
    abs_proj: []const u8,
    manifest_path: []const u8,
    manifest_raw: []const u8,
    out_dir_override: ?[]const u8,
    cache_dir_override: ?[]const u8,
    opts: args_mod.BuildOpts,
    emit_tbc: bool,
    emit_aot: bool,
    aot_mode: []const u8,
    profile: []const u8,
    workspace_tpkg_overrides: ?*const std.StringHashMapUnmanaged([]const u8),
) !TargetBuildOutcome {
    const t_total = std.Io.Timestamp.now(io, .awake);

    const mf_parsed = std.json.parseFromSlice(std.json.Value, allocator, manifest_raw, .{}) catch {
        try ju.writeStderr(io, "r12-project-manifest: invalid JSON in tsfg.project.json\n");
        return error.InvalidManifest;
    };
    defer mf_parsed.deinit();
    if (mf_parsed.value != .object) {
        try ju.writeStderr(io, "r12-project-manifest: root must be a JSON object\n");
        return error.InvalidManifest;
    }
    const mf = mf_parsed.value.object;
    const proj_name = if (mf.get("name")) |v| (if (v == .string and v.string.len > 0) v.string else "tsfg_app") else "tsfg_app";
    const proj_ver = if (mf.get("version")) |v| (if (v == .string and v.string.len > 0) v.string else "0.1.0") else "0.1.0";
    const entry_fn = if (mf.get("entryFunction")) |v| (if (v == .string and v.string.len > 0) v.string else "main") else "main";
    const refl_mode: []const u8 = opts.reflection_mode orelse
        (if (mf.get("reflection")) |rv| (if (rv == .string) rv.string else "full") else "full");

    var effect_policies = try pkg_tmeta.parseEffectPoliciesAlloc(allocator, mf);
    defer effect_policies.deinit(allocator);
    switch (effect_policies) {
        .err_msg => |msg| {
            try ju.writeStderr(io, msg);
            try ju.writeStderr(io, "\n");
            return error.InvalidEffectPolicy;
        },
        .ok => {},
    }

    var src_rels: std.ArrayListUnmanaged([]const u8) = .empty;
    defer src_rels.deinit(allocator);
    if (mf.get("entries")) |ev| {
        if (ev == .array) {
            for (ev.array.items) |it| {
                if (it == .string and it.string.len > 0) try src_rels.append(allocator, it.string);
            }
        }
    }
    var primary_rel: []const u8 = if (mf.get("entryFile")) |ef|
        (if (ef == .string and ef.string.len > 0) ef.string else "")
    else
        "";
    if (primary_rel.len == 0 and src_rels.items.len > 0) primary_rel = src_rels.items[src_rels.items.len - 1];
    if (primary_rel.len == 0) primary_rel = "src/main.ts";

    var deps_ctx = pkg_mod.loadProjectDepsFromManifestWithOverrides(
        allocator,
        io,
        abs_proj,
        mf,
        workspace_tpkg_overrides,
    ) catch return error.ProjectDepFailed;
    defer deps_ctx.deinit();

    const pkg_source_modules = try pkg_deps.collectPackageSourceModulesAlloc(allocator, io, abs_proj, primary_rel, src_rels.items);
    defer {
        for (pkg_source_modules) |*m| m.deinit(allocator);
        allocator.free(pkg_source_modules);
    }
    const primary_norm_opt = try pkg_deps.normalizeRelPosixPathAlloc(allocator, primary_rel);
    defer if (primary_norm_opt) |pn| allocator.free(pn);
    const primary_norm: []const u8 = primary_norm_opt orelse primary_rel;

    // Collect absolute watched files (manifest + all resolved source modules + dep .tpkg files)
    var watched_list: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (watched_list.items) |w| allocator.free(w);
        watched_list.deinit(allocator);
    }
    var watched_seen = std.StringHashMapUnmanaged(void).empty;
    defer watched_seen.deinit(allocator);
    if (ju.fileExists(io, manifest_path)) {
        try appendUniquePath(allocator, &watched_list, &watched_seen, manifest_path);
    }
    for (pkg_source_modules) |m| {
        const full_src = try std.fs.path.join(allocator, &.{ abs_proj, m.path });
        defer allocator.free(full_src);
        try appendUniquePath(allocator, &watched_list, &watched_seen, full_src);
    }
    for (deps_ctx.dep_paths) |dp| {
        try appendUniquePath(allocator, &watched_list, &watched_seen, dp);
    }

    const eff_aot_mode = aot_mod.effectiveAotMode(opts.target, aot_mode);

    var key_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    key_hasher.update("tsfg-pkg-build-v3\x00");
    key_hasher.update(manifest_raw);
    key_hasher.update("\x00");
    key_hasher.update(refl_mode);
    key_hasher.update("\x00");
    key_hasher.update(if (emit_tbc) "tbc=1\x00" else "tbc=0\x00");
    if (emit_aot) {
        key_hasher.update("aot=1\x00");
        key_hasher.update(opts.target);
        key_hasher.update("\x00");
        key_hasher.update(eff_aot_mode);
        key_hasher.update("\x00");
        key_hasher.update(profile);
        key_hasher.update("\x00");
    } else {
        key_hasher.update("aot=0\x00");
    }
    for (deps_ctx.dep_digests) |d| {
        key_hasher.update(d);
        key_hasher.update("\x00");
    }
    for (pkg_source_modules) |m| {
        key_hasher.update(m.path);
        key_hasher.update("\x00");
        key_hasher.update(m.content);
        key_hasher.update("\x00");
    }
    var raw_key: [32]u8 = undefined;
    key_hasher.final(&raw_key);
    const key_hex = std.fmt.bytesToHex(raw_key, .lower);
    const build_key = try std.fmt.allocPrint(allocator, "sha256:{s}", .{key_hex});
    errdefer allocator.free(build_key);

    const manifest_out_rel: ?[]const u8 = if (mf.get("outDir")) |ov|
        (if (ov == .string and ov.string.len > 0) ov.string else null)
    else
        null;
    const out_dir = if (out_dir_override) |od|
        try ju.resolvePathAlloc(allocator, io, od)
    else if (manifest_out_rel) |mor|
        if (std.fs.path.isAbsolute(mor)) try allocator.dupe(u8, mor) else try std.fs.path.join(allocator, &.{ abs_proj, mor })
    else
        try std.fs.path.join(allocator, &.{ abs_proj, "dist" });
    defer allocator.free(out_dir);

    const cache_dir = if (cache_dir_override) |cd|
        try ju.resolvePathAlloc(allocator, io, cd)
    else
        try std.fs.path.join(allocator, &.{ abs_proj, ".tsfg-cache" });
    defer allocator.free(cache_dir);

    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    try std.Io.Dir.cwd().createDirPath(io, cache_dir);

    const cache_file = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ cache_dir, key_hex[0..16] });
    defer allocator.free(cache_file);
    const cache_aot_file = try std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ cache_dir, key_hex[0..16], cacheArtifactExt(opts.target, eff_aot_mode) });
    defer allocator.free(cache_aot_file);
    const cache_pdb_file = try std.fmt.allocPrint(allocator, "{s}/{s}.pdb", .{ cache_dir, key_hex[0..16] });
    defer allocator.free(cache_pdb_file);

    var abi_bytes: []u8 = &.{};
    var tmeta_bytes: []u8 = &.{};
    var bc_bytes: []u8 = &.{};
    var tpkg_bytes: []u8 = &.{};
    var zig_bindings: []u8 = &.{};
    var dts_text: []u8 = &.{};
    var cached_aot_bytes: []u8 = &.{};
    var cached_pdb_bytes: []u8 = &.{};
    defer {
        if (abi_bytes.len > 0) allocator.free(abi_bytes);
        if (tmeta_bytes.len > 0) allocator.free(tmeta_bytes);
        if (bc_bytes.len > 0) allocator.free(bc_bytes);
        if (tpkg_bytes.len > 0) allocator.free(tpkg_bytes);
        if (zig_bindings.len > 0) allocator.free(zig_bindings);
        if (dts_text.len > 0) allocator.free(dts_text);
        if (cached_aot_bytes.len > 0) allocator.free(cached_aot_bytes);
        if (cached_pdb_bytes.len > 0) allocator.free(cached_pdb_bytes);
    }

    var cache_hit = false;
    var single_pass_dual = false;
    var timings = ju.StageTimingsNs{};

    if (!opts.clean and ju.fileExists(io, cache_file)) {
        if (ju.readFileAlloc(allocator, io, cache_file, 32 * 1024 * 1024)) |craw| {
            defer allocator.free(craw);
            if (std.json.parseFromSlice(std.json.Value, allocator, craw, .{})) |cp| {
                defer cp.deinit();
                if (cp.value == .object) {
                    const co = cp.value.object;
                    const ck = co.get("buildKey");
                    if (ck != null and ck.? == .string and std.mem.eql(u8, ck.?.string, build_key)) {
                        var tmp_abi: []u8 = &.{};
                        var tmp_tmeta: []u8 = &.{};
                        var tmp_bc: []u8 = &.{};
                        var tmp_tpkg: []u8 = &.{};
                        var tmp_zig: []u8 = &.{};
                        var tmp_dts: []u8 = &.{};
                        var tmp_aot: []u8 = &.{};
                        var tmp_pdb: []u8 = &.{};
                        var committed = false;
                        defer if (!committed) {
                            if (tmp_abi.len > 0) allocator.free(tmp_abi);
                            if (tmp_tmeta.len > 0) allocator.free(tmp_tmeta);
                            if (tmp_bc.len > 0) allocator.free(tmp_bc);
                            if (tmp_tpkg.len > 0) allocator.free(tmp_tpkg);
                            if (tmp_zig.len > 0) allocator.free(tmp_zig);
                            if (tmp_dts.len > 0) allocator.free(tmp_dts);
                            if (tmp_aot.len > 0) allocator.free(tmp_aot);
                            if (tmp_pdb.len > 0) allocator.free(tmp_pdb);
                        };
                        var decode_ok = true;
                        if (co.get("abiBase64")) |v| if (v == .string and v.string.len > 0) {
                            if (ju.base64DecodeAlloc(allocator, v.string)) |b| tmp_abi = b else |_| decode_ok = false;
                        };
                        if (decode_ok) if (co.get("tmetaBase64")) |v| if (v == .string and v.string.len > 0) {
                            if (ju.base64DecodeAlloc(allocator, v.string)) |b| tmp_tmeta = b else |_| decode_ok = false;
                        };
                        if (decode_ok) if (co.get("bytecodeBase64")) |v| if (v == .string and v.string.len > 0) {
                            if (ju.base64DecodeAlloc(allocator, v.string)) |b| tmp_bc = b else |_| decode_ok = false;
                        };
                        if (decode_ok) if (co.get("tpkgBase64")) |v| if (v == .string and v.string.len > 0) {
                            if (ju.base64DecodeAlloc(allocator, v.string)) |b| tmp_tpkg = b else |_| decode_ok = false;
                        };
                        if (decode_ok) if (co.get("zigBindings")) |v| if (v == .string) {
                            if (allocator.dupe(u8, v.string)) |b| tmp_zig = b else |_| decode_ok = false;
                        };
                        if (decode_ok) if (co.get("dtsDeclarations")) |v| if (v == .string) {
                            if (allocator.dupe(u8, v.string)) |b| tmp_dts = b else |_| decode_ok = false;
                        };
                        const tbc_ok = decode_ok and (!emit_tbc or (tmp_bc.len > 0 and tmp_tpkg.len > 0));
                        var aot_ok = decode_ok and !emit_aot;
                        if (decode_ok and emit_aot and ju.fileExists(io, cache_aot_file)) {
                            if (ju.readFileAlloc(allocator, io, cache_aot_file, 128 * 1024 * 1024)) |ab| {
                                const expected_sha = if (co.get("aotSha256")) |sv| (if (sv == .string) sv.string else "") else "";
                                const actual_sha = ju.sha256PrefixedAlloc(allocator, ab) catch null;
                                defer if (actual_sha) |s| allocator.free(s);
                                if (expected_sha.len > 0 and actual_sha != null and std.mem.eql(u8, expected_sha, actual_sha.?)) {
                                    tmp_aot = ab;
                                    aot_ok = true;
                                    if (ju.fileExists(io, cache_pdb_file)) {
                                        tmp_pdb = ju.readFileAlloc(allocator, io, cache_pdb_file, 128 * 1024 * 1024) catch &.{};
                                    }
                                } else {
                                    allocator.free(ab);
                                }
                            } else |_| {}
                        }
                        if (tbc_ok and aot_ok) {
                            abi_bytes = tmp_abi;
                            tmeta_bytes = tmp_tmeta;
                            bc_bytes = tmp_bc;
                            tpkg_bytes = tmp_tpkg;
                            zig_bindings = tmp_zig;
                            dts_text = tmp_dts;
                            cached_aot_bytes = tmp_aot;
                            cached_pdb_bytes = tmp_pdb;
                            committed = true;
                            cache_hit = true;
                            single_pass_dual = emit_tbc and emit_aot;
                        }
                    }
                }
            } else |_| {}
        } else |_| {}
    }

    const primary_abs = try std.fs.path.join(allocator, &.{ abs_proj, primary_rel });
    defer allocator.free(primary_abs);

    var aot_path: ?[]u8 = null;
    errdefer if (aot_path) |p| allocator.free(p);
    var pdb_path: ?[]u8 = null;
    errdefer if (pdb_path) |p| allocator.free(p);

    if (!cache_hit) {
        if (!ju.fileExists(io, primary_abs)) {
            const em = try std.fmt.allocPrint(allocator, "r12-project-entry: entry file '{s}' not found\n", .{primary_rel});
            defer allocator.free(em);
            try ju.writeStderr(io, em);
            return error.MissingEntryFile;
        }

        // 1. SINGLE Frontend pass (pipelining Core IR library preload behind frontend startup)
        var pending = try fe.beginCompile(.{
            .project_root = abs_proj,
            .root_file = primary_abs,
            .package_dts = deps_ctx.virtual_files,
            .target = opts.target,
            .prefer_binary_hir = true,
            .emit_timings = opts.timings,
        });
        errdefer pending.deinit(allocator);
        if (pending.in_flight and bridge.ctx == null) {
            bridge.preload();
        }
        var fe_res = try fe.finishCompile(&pending);
        defer fe_res.deinit();
        if (!fe_res.ok) {
            try ju.writeStderr(io, fe_res.error_message);
            try ju.writeStderr(io, "\n");
            return error.FrontendCompileFailed;
        }
        timings.frontend_snapshot_ns = fe_res.frontend_snapshot_ns;
        timings.hir_core_ir_ns = fe_res.hir_compile_ns;

        // 2. SINGLE Core IR pass: emit BOTH bytecode+tmeta AND AOT obj+entry in one call!
        const need_tmeta = emit_tbc or effect_policies.ok.len > 0;
        var emit_flags: u32 = 0;
        if (emit_tbc) emit_flags |= core_mod.EmitFlags.BYTECODE;
        if (need_tmeta) emit_flags |= core_mod.EmitFlags.TMETA;
        if (emit_aot) {
            emit_flags |= aot_mod.buildCoreIrEmitFlags(
                opts.target,
                eff_aot_mode,
                profile,
                false,
                null,
                false,
            );
        }
        single_pass_dual = emit_tbc and emit_aot;

        const triple = aot_mod.targetToTriple(opts.target);
        const t_core = std.Io.Timestamp.now(io, .awake);
        var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
            .emit_flags = emit_flags,
            .bytecode_version = 3,
            .target_triple = triple,
            .entry_export_name = entry_fn,
        });
        defer core_out.deinit();
        const core_ns = ju.elapsedNs(t_core, io);
        if (emit_aot) {
            timings.mlir_llvm_codegen_ns = core_ns;
        } else {
            timings.bytecode_emit_ns = core_ns;
        }

        if (core_out.status != 0 or (emit_tbc and core_out.bytecode.len == 0) or (emit_aot and core_out.aot_obj.len == 0)) {
            try ju.writeStderr(io, if (core_out.error_utf8.len > 0) core_out.error_utf8 else "tsfgc build: core-ir emit failed");
            try ju.writeStderr(io, "\n");
            return error.CoreIrEmitFailed;
        }

        if (effect_policies.ok.len > 0) {
            if (try pkg_tmeta.checkEffectPoliciesAlloc(allocator, effect_policies.ok, core_out.tmeta)) |policy_err| {
                defer allocator.free(policy_err);
                try ju.writeStderr(io, policy_err);
                try ju.writeStderr(io, "\n");
                return error.EffectPolicyViolation;
            }
        }

        if (emit_tbc) {
            const abi_env = try pkg_mod.buildCanonicalAbiEnvelopeAlloc(allocator, proj_name);
            abi_bytes = abi_env.bytes;
            defer allocator.free(abi_env.abi_hash);
            tmeta_bytes = try pkg_tmeta.buildCanonicalTmetaEnvelopeFromCoreAlloc(allocator, proj_name, abi_env.abi_hash, core_out.tmeta);
            bc_bytes = try allocator.dupe(u8, core_out.bytecode);
            zig_bindings = try std.fmt.allocPrint(
                allocator,
                "// SPDX-License-Identifier: MIT\n// Auto-generated tsfg ABI bindings for {s}\npub const ABI_HASH = \"{s}\";\n",
                .{ proj_name, abi_env.abi_hash },
            );

            var mod = try rt.bytecode.verifyAndPredecode(allocator, bc_bytes, null);
            defer mod.deinit();
            const primary_src_opt: ?[]u8 = ju.readFileAlloc(allocator, io, primary_abs, 4 * 1024 * 1024) catch null;
            defer if (primary_src_opt) |s| allocator.free(s);
            const root_tmeta_exports = try pkg_mod.extractTmetaRootExportNamesAlloc(allocator, core_out.tmeta);
            defer {
                for (root_tmeta_exports) |en| allocator.free(en);
                allocator.free(root_tmeta_exports);
            }
            var exp_names: std.ArrayListUnmanaged([]const u8) = .empty;
            defer exp_names.deinit(allocator);
            var dts_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer dts_buf.deinit(allocator);
            try dts_buf.print(allocator, "// SPDX-License-Identifier: MIT\n// Declarations for {s}\n", .{proj_name});
            if (root_tmeta_exports.len > 0) {
                for (root_tmeta_exports) |exp_n| {
                    try exp_names.append(allocator, exp_n);
                    if (primary_src_opt) |src_text| {
                        if (pkg_mod.findExportedFnHeaderInSource(src_text, exp_n)) |sig| {
                            try dts_buf.print(allocator, "export declare function {s};\n", .{sig});
                            continue;
                        }
                    }
                    var param_cnt: usize = 0;
                    for (mod.functions) |f| {
                        if (f.is_exported and std.mem.eql(u8, f.name, exp_n)) {
                            param_cnt = f.param_count;
                            break;
                        }
                    }
                    try dts_buf.print(allocator, "export declare function {s}(", .{exp_n});
                    for (0..param_cnt) |pi| {
                        if (pi > 0) try dts_buf.appendSlice(allocator, ", ");
                        try dts_buf.print(allocator, "p{d}: i32", .{pi});
                    }
                    try dts_buf.appendSlice(allocator, "): i32;\n");
                }
            } else {
                for (mod.functions) |f| {
                    if (f.is_exported and f.name.len > 0) {
                        try exp_names.append(allocator, f.name);
                        if (primary_src_opt) |src_text| {
                            if (pkg_mod.findExportedFnHeaderInSource(src_text, f.name)) |sig| {
                                try dts_buf.print(allocator, "export declare function {s};\n", .{sig});
                                continue;
                            }
                        }
                        try dts_buf.print(allocator, "export declare function {s}(", .{f.name});
                        for (0..f.param_count) |pi| {
                            if (pi > 0) try dts_buf.appendSlice(allocator, ", ");
                            try dts_buf.print(allocator, "p{d}: i32", .{pi});
                        }
                        try dts_buf.appendSlice(allocator, "): i32;\n");
                    }
                }
            }
            dts_text = try dts_buf.toOwnedSlice(allocator);

            const source_refs = try allocator.alloc(pkg_deps.SourceModuleRef, pkg_source_modules.len);
            defer allocator.free(source_refs);
            for (pkg_source_modules, 0..) |m, si| {
                source_refs[si] = .{ .path = m.path, .content = m.content };
            }

            const sealed = try pkg_mod.sealTpkgWithSourcesAlloc(
                allocator,
                proj_name,
                proj_ver,
                abi_env.abi_hash,
                abi_bytes,
                tmeta_bytes,
                bc_bytes,
                exp_names.items,
                dts_text,
                zig_bindings,
                primary_norm,
                source_refs,
            );
            defer allocator.free(sealed.digest);
            tpkg_bytes = sealed.bytes;
        }

        var aot_sha: ?[]u8 = null;
        defer if (aot_sha) |s| allocator.free(s);
        if (emit_aot) {
            const aot_out = try buildAotOutputPathAlloc(allocator, out_dir, proj_name, opts.target, eff_aot_mode);
            defer allocator.free(aot_out);
            var art = try aot_mod.linkAotFromCoreOutput(allocator, io, sdk, &core_out, .{
                .target = opts.target,
                .mode = eff_aot_mode,
                .profile = profile,
                .fast_dev = false,
                .emit_pdb = true,
                .out_dir = out_dir,
                .out_path = aot_out,
                .tag = proj_name,
                .source_hint = primary_abs,
                .frontend_snapshot_ns = fe_res.frontend_snapshot_ns,
                .hir_core_ir_ns = fe_res.hir_compile_ns,
                .mlir_llvm_codegen_ns = core_ns,
            });
            defer art.deinit();
            aot_path = try allocator.dupe(u8, art.out_path);
            if (art.pdb_path) |pp| pdb_path = try allocator.dupe(u8, pp);
            timings.lld_link_ns = art.timings.lld_link_ns;

            // Cache the linked AOT binary & optional PDB inside `.tsfg-cache/`
            if (ju.readFileAlloc(allocator, io, art.out_path, 128 * 1024 * 1024)) |ab| {
                defer allocator.free(ab);
                aot_sha = try ju.sha256PrefixedAlloc(allocator, ab);
                try ju.writeFileBytes(io, cache_aot_file, ab);
            } else |_| {}
            if (art.pdb_path) |pp| {
                if (ju.readFileAlloc(allocator, io, pp, 128 * 1024 * 1024)) |pb| {
                    defer allocator.free(pb);
                    try ju.writeFileBytes(io, cache_pdb_file, pb);
                } else |_| {}
            }
        }

        // Write incremental cache manifest
        const abi_b64 = try ju.base64EncodeAlloc(allocator, abi_bytes);
        defer allocator.free(abi_b64);
        const tm_b64 = try ju.base64EncodeAlloc(allocator, tmeta_bytes);
        defer allocator.free(tm_b64);
        const bc_b64 = try ju.base64EncodeAlloc(allocator, bc_bytes);
        defer allocator.free(bc_b64);
        const tp_b64 = try ju.base64EncodeAlloc(allocator, tpkg_bytes);
        defer allocator.free(tp_b64);

        var cache_json: std.ArrayListUnmanaged(u8) = .empty;
        defer cache_json.deinit(allocator);
        try cache_json.appendSlice(allocator, "{\"buildKey\":");
        try ju.appendJsonString(&cache_json, allocator, build_key);
        try cache_json.appendSlice(allocator, ",\"abiBase64\":");
        try ju.appendJsonString(&cache_json, allocator, abi_b64);
        try cache_json.appendSlice(allocator, ",\"tmetaBase64\":");
        try ju.appendJsonString(&cache_json, allocator, tm_b64);
        try cache_json.appendSlice(allocator, ",\"bytecodeBase64\":");
        try ju.appendJsonString(&cache_json, allocator, bc_b64);
        try cache_json.appendSlice(allocator, ",\"tpkgBase64\":");
        try ju.appendJsonString(&cache_json, allocator, tp_b64);
        try cache_json.appendSlice(allocator, ",\"zigBindings\":");
        try ju.appendJsonString(&cache_json, allocator, zig_bindings);
        try cache_json.appendSlice(allocator, ",\"dtsDeclarations\":");
        try ju.appendJsonString(&cache_json, allocator, dts_text);
        if (aot_sha) |as| {
            try cache_json.appendSlice(allocator, ",\"aotSha256\":");
            try ju.appendJsonString(&cache_json, allocator, as);
        }
        try cache_json.append(allocator, '}');
        try ju.writeFileBytes(io, cache_file, cache_json.items);
    }

    var abi_path: ?[]u8 = null;
    var tmeta_path: ?[]u8 = null;
    var bc_path: ?[]u8 = null;
    var tpkg_path: ?[]u8 = null;
    var zig_path: ?[]u8 = null;
    var dts_path: ?[]u8 = null;
    errdefer {
        if (abi_path) |p| allocator.free(p);
        if (tmeta_path) |p| allocator.free(p);
        if (bc_path) |p| allocator.free(p);
        if (tpkg_path) |p| allocator.free(p);
        if (zig_path) |p| allocator.free(p);
        if (dts_path) |p| allocator.free(p);
    }

    if (emit_tbc) {
        const artifact_stem = try sanitizeArtifactStemAlloc(allocator, proj_name);
        defer allocator.free(artifact_stem);
        abi_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tsfgabi", .{ out_dir, artifact_stem });
        tmeta_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tmeta", .{ out_dir, artifact_stem });
        bc_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tbc", .{ out_dir, artifact_stem });
        tpkg_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tpkg", .{ out_dir, artifact_stem });
        zig_path = try std.fmt.allocPrint(allocator, "{s}/{s}_abi.zig", .{ out_dir, artifact_stem });
        dts_path = try std.fmt.allocPrint(allocator, "{s}/{s}.d.ts", .{ out_dir, artifact_stem });

        try ju.writeFileBytes(io, abi_path.?, abi_bytes);
        try ju.writeFileBytes(io, tmeta_path.?, tmeta_bytes);
        try ju.writeFileBytes(io, bc_path.?, bc_bytes);
        try ju.writeFileBytes(io, tpkg_path.?, tpkg_bytes);
        try ju.writeFileBytes(io, zig_path.?, zig_bindings);
        try ju.writeFileBytes(io, dts_path.?, dts_text);
    }

    if (cache_hit and emit_aot) {
        aot_path = try buildAotOutputPathAlloc(allocator, out_dir, proj_name, opts.target, eff_aot_mode);
        var need_write_aot = true;
        if (ju.readFileAlloc(allocator, io, aot_path.?, 128 * 1024 * 1024)) |existing| {
            defer allocator.free(existing);
            if (std.mem.eql(u8, existing, cached_aot_bytes)) need_write_aot = false;
        } else |_| {}
        if (need_write_aot) {
            try ju.writeFileBytesExecutable(io, aot_path.?, cached_aot_bytes);
        }
        if (cached_pdb_bytes.len > 0) {
            const ext = std.fs.path.extension(aot_path.?);
            const stem = if (ext.len > 0) aot_path.?[0 .. aot_path.?.len - ext.len] else aot_path.?;
            pdb_path = try std.fmt.allocPrint(allocator, "{s}.pdb", .{stem});
            try ju.writeFileBytes(io, pdb_path.?, cached_pdb_bytes);
        }
    }

    var out_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    out_hasher.update(abi_bytes);
    out_hasher.update(tmeta_bytes);
    out_hasher.update(bc_bytes);
    out_hasher.update(tpkg_bytes);
    out_hasher.update(zig_bindings);
    if (!emit_tbc and aot_path != null) {
        if (ju.readFileAlloc(allocator, io, aot_path.?, 128 * 1024 * 1024)) |ab| {
            defer allocator.free(ab);
            out_hasher.update(ab);
        } else |_| {}
    }
    var out_raw: [32]u8 = undefined;
    out_hasher.final(&out_raw);
    const out_hex = std.fmt.bytesToHex(out_raw, .lower);
    const output_digest = try std.fmt.allocPrint(allocator, "sha256:{s}", .{out_hex});
    errdefer allocator.free(output_digest);

    timings.total_ns = ju.elapsedNs(t_total, io);

    return TargetBuildOutcome{
        .allocator = allocator,
        .name = try allocator.dupe(u8, proj_name),
        .project_dir = try allocator.dupe(u8, abs_proj),
        .build_key = build_key,
        .output_digest = output_digest,
        .reflection_mode = try allocator.dupe(u8, refl_mode),
        .cache_hit = cache_hit,
        .single_pass_dual_emit = single_pass_dual,
        .abi_path = abi_path,
        .tmeta_path = tmeta_path,
        .bc_path = bc_path,
        .tpkg_path = tpkg_path,
        .zig_path = zig_path,
        .dts_path = dts_path,
        .aot_path = aot_path,
        .pdb_path = pdb_path,
        .watched_files = try watched_list.toOwnedSlice(allocator),
        .timings = timings,
    };
}

fn appendNullableJsonStr(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, val: ?[]const u8) !void {
    if (val) |v| {
        try ju.appendJsonString(out, allocator, v);
    } else {
        try out.appendSlice(allocator, "null");
    }
}

fn appendSingleProjectSummaryJson(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    res: *const TargetBuildOutcome,
    include_timings: bool,
) !void {
    try out.appendSlice(allocator, "{\"status\":\"ok\",\"name\":");
    try ju.appendJsonString(out, allocator, res.name);
    try out.appendSlice(allocator, ",\"buildKey\":");
    try ju.appendJsonString(out, allocator, res.build_key);
    try out.print(allocator, ",\"cacheHit\":{s},\"skipped\":{s},\"singlePassDualEmit\":{s},\"outputDigest\":", .{
        if (res.cache_hit) "true" else "false",
        if (res.cache_hit) "true" else "false",
        if (res.single_pass_dual_emit) "true" else "false",
    });
    try ju.appendJsonString(out, allocator, res.output_digest);
    try out.appendSlice(allocator, ",\"reflectionMode\":");
    try ju.appendJsonString(out, allocator, res.reflection_mode);
    try out.appendSlice(allocator, ",\"usedRealTsPipeline\":true,\"paths\":{\"abiPath\":");
    try appendNullableJsonStr(out, allocator, res.abi_path);
    try out.appendSlice(allocator, ",\"tmetaPath\":");
    try appendNullableJsonStr(out, allocator, res.tmeta_path);
    try out.appendSlice(allocator, ",\"bytecodePath\":");
    try appendNullableJsonStr(out, allocator, res.bc_path);
    try out.appendSlice(allocator, ",\"tpkgPath\":");
    try appendNullableJsonStr(out, allocator, res.tpkg_path);
    try out.appendSlice(allocator, ",\"zigBindingsPath\":");
    try appendNullableJsonStr(out, allocator, res.zig_path);
    try out.appendSlice(allocator, ",\"dtsPath\":");
    try appendNullableJsonStr(out, allocator, res.dts_path);
    try out.appendSlice(allocator, ",\"aotPath\":");
    try appendNullableJsonStr(out, allocator, res.aot_path);
    try out.appendSlice(allocator, ",\"pdbPath\":");
    try appendNullableJsonStr(out, allocator, res.pdb_path);
    try out.append(allocator, '}');
    if (include_timings) {
        try out.appendSlice(allocator, ",\"timingsMs\":");
        try res.timings.appendJson(out, allocator);
    }
    try out.appendSlice(allocator, "}\n");
}

fn loadWorkspaceTargetsAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_root: []const u8,
    root_manifest_path: []const u8,
    root_mf: std.json.ObjectMap,
    opts: args_mod.BuildOpts,
) !?[]WorkspaceTarget {
    const arr_val = root_mf.get("workspace") orelse root_mf.get("projects") orelse root_mf.get("targets") orelse return null;
    if (arr_val != .array) return null;

    var targets: std.ArrayListUnmanaged(WorkspaceTarget) = .empty;
    errdefer {
        for (targets.items) |*t| t.deinit(allocator);
        targets.deinit(allocator);
    }

    const cli_force_emit = opts.emit_targets.len > 0 or opts.emit_aot;
    const root_emit = parseManifestEmitOverride(root_mf, cli_force_emit, opts.emit_tbc, opts.emit_aot, opts.aot_mode);

    for (arr_val.array.items) |entry| {
        if (entry == .string) {
            const sub_rel = entry.string;
            if (sub_rel.len == 0) continue;
            const resolved_sub = if (std.fs.path.isAbsolute(sub_rel))
                try allocator.dupe(u8, sub_rel)
            else
                try std.fs.path.resolve(allocator, &.{ abs_root, sub_rel });
            defer allocator.free(resolved_sub);

            const sub_is_json = std.mem.endsWith(u8, resolved_sub, ".json");
            const sub_mf_path = if (sub_is_json)
                try allocator.dupe(u8, resolved_sub)
            else
                try std.fs.path.join(allocator, &.{ resolved_sub, "tsfg.project.json" });
            errdefer allocator.free(sub_mf_path);

            const sub_dir = if (sub_is_json)
                try allocator.dupe(u8, std.fs.path.dirname(resolved_sub) orelse abs_root)
            else
                try allocator.dupe(u8, resolved_sub);
            errdefer allocator.free(sub_dir);

            if (!ju.fileExists(io, sub_mf_path)) {
                const em = try std.fmt.allocPrint(allocator, "r12-workspace-member-missing: '{s}' not found\n", .{sub_mf_path});
                defer allocator.free(em);
                try ju.writeStderr(io, em);
                return error.WorkspaceMemberMissing;
            }
            const sub_raw = try ju.readFileAlloc(allocator, io, sub_mf_path, 4 * 1024 * 1024);
            defer allocator.free(sub_raw);
            const sub_parsed = std.json.parseFromSlice(std.json.Value, allocator, sub_raw, .{}) catch {
                try ju.writeStderr(io, "r12-project-manifest: invalid JSON in workspace member manifest\n");
                return error.InvalidManifest;
            };
            defer sub_parsed.deinit();
            if (sub_parsed.value != .object) return error.InvalidManifest;
            const smf = sub_parsed.value.object;

            const name_s = if (smf.get("name")) |v| (if (v == .string and v.string.len > 0) v.string else std.fs.path.basename(sub_dir)) else std.fs.path.basename(sub_dir);
            const stem_s = try sanitizeArtifactStemAlloc(allocator, name_s);
            defer allocator.free(stem_s);
            const emit_ov = parseManifestEmitOverride(smf, cli_force_emit, root_emit.emit_tbc, root_emit.emit_aot, root_emit.aot_mode);

            const sub_out_rel: ?[]const u8 = if (smf.get("outDir")) |ov| (if (ov == .string and ov.string.len > 0) ov.string else null) else null;
            const out_dir = if (opts.out_dir) |cli_out| blk: {
                const abs_cli = try ju.resolvePathAlloc(allocator, io, cli_out);
                defer allocator.free(abs_cli);
                break :blk try std.fs.path.join(allocator, &.{ abs_cli, stem_s });
            } else if (sub_out_rel) |sor|
                if (std.fs.path.isAbsolute(sor)) try allocator.dupe(u8, sor) else try std.fs.path.join(allocator, &.{ sub_dir, sor })
            else
                try std.fs.path.join(allocator, &.{ sub_dir, "dist" });
            errdefer allocator.free(out_dir);

            const cache_dir = if (opts.cache_dir) |cli_cache| blk: {
                const abs_cc = try ju.resolvePathAlloc(allocator, io, cli_cache);
                defer allocator.free(abs_cc);
                break :blk try std.fs.path.join(allocator, &.{ abs_cc, stem_s });
            } else try std.fs.path.join(allocator, &.{ sub_dir, ".tsfg-cache" });
            errdefer allocator.free(cache_dir);

            var dep_names: std.ArrayListUnmanaged([]u8) = .empty;
            var dep_paths: std.ArrayListUnmanaged([]u8) = .empty;
            var exp_deps: std.ArrayListUnmanaged([]u8) = .empty;
            errdefer {
                for (dep_names.items) |s| allocator.free(s);
                dep_names.deinit(allocator);
                for (dep_paths.items) |s| allocator.free(s);
                dep_paths.deinit(allocator);
                for (exp_deps.items) |s| allocator.free(s);
                exp_deps.deinit(allocator);
            }
            try scanDepsMetadataFromManifest(allocator, sub_dir, smf, &dep_names, &dep_paths, &exp_deps);

            try targets.append(allocator, .{
                .name = try allocator.dupe(u8, name_s),
                .rel_path = try allocator.dupe(u8, sub_rel),
                .project_dir = sub_dir,
                .manifest_path = sub_mf_path,
                .out_dir = out_dir,
                .cache_dir = cache_dir,
                .out_tpkg_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tpkg", .{ out_dir, stem_s }),
                .inline_manifest_json = null,
                .explicit_depends_on = try exp_deps.toOwnedSlice(allocator),
                .dep_pkg_names = try dep_names.toOwnedSlice(allocator),
                .dep_pkg_paths = try dep_paths.toOwnedSlice(allocator),
                .emit_tbc = emit_ov.emit_tbc,
                .emit_aot = emit_ov.emit_aot,
                .aot_mode = try allocator.dupe(u8, emit_ov.aot_mode),
                .profile = try allocator.dupe(u8, opts.profile),
            });
        } else if (entry == .object) {
            const obj = entry.object;
            const path_v = obj.get("path") orelse obj.get("project");
            if (path_v != null and path_v.? == .string and path_v.?.string.len > 0) {
                const sub_rel = path_v.?.string;
                const resolved_sub = if (std.fs.path.isAbsolute(sub_rel))
                    try allocator.dupe(u8, sub_rel)
                else
                    try std.fs.path.resolve(allocator, &.{ abs_root, sub_rel });
                defer allocator.free(resolved_sub);

                const sub_is_json = std.mem.endsWith(u8, resolved_sub, ".json");
                const sub_mf_path = if (sub_is_json)
                    try allocator.dupe(u8, resolved_sub)
                else
                    try std.fs.path.join(allocator, &.{ resolved_sub, "tsfg.project.json" });
                errdefer allocator.free(sub_mf_path);

                const sub_dir = if (sub_is_json)
                    try allocator.dupe(u8, std.fs.path.dirname(resolved_sub) orelse abs_root)
                else
                    try allocator.dupe(u8, resolved_sub);
                errdefer allocator.free(sub_dir);

                if (!ju.fileExists(io, sub_mf_path)) {
                    const em = try std.fmt.allocPrint(allocator, "r12-workspace-member-missing: '{s}' not found\n", .{sub_mf_path});
                    defer allocator.free(em);
                    try ju.writeStderr(io, em);
                    return error.WorkspaceMemberMissing;
                }
                const sub_raw = try ju.readFileAlloc(allocator, io, sub_mf_path, 4 * 1024 * 1024);
                defer allocator.free(sub_raw);
                const sub_parsed = std.json.parseFromSlice(std.json.Value, allocator, sub_raw, .{}) catch return error.InvalidManifest;
                defer sub_parsed.deinit();
                if (sub_parsed.value != .object) return error.InvalidManifest;
                const smf = sub_parsed.value.object;

                const name_s = if (obj.get("name")) |nv|
                    (if (nv == .string and nv.string.len > 0) nv.string else "tsfg_app")
                else if (smf.get("name")) |nv|
                    (if (nv == .string and nv.string.len > 0) nv.string else std.fs.path.basename(sub_dir))
                else
                    std.fs.path.basename(sub_dir);
                const stem_s = try sanitizeArtifactStemAlloc(allocator, name_s);
                defer allocator.free(stem_s);

                const emit_from_sub = parseManifestEmitOverride(smf, cli_force_emit, root_emit.emit_tbc, root_emit.emit_aot, root_emit.aot_mode);
                const emit_ov = parseManifestEmitOverride(obj, cli_force_emit, emit_from_sub.emit_tbc, emit_from_sub.emit_aot, emit_from_sub.aot_mode);

                const obj_out: ?[]const u8 = if (obj.get("outDir")) |ov| (if (ov == .string and ov.string.len > 0) ov.string else null) else null;
                const sub_out: ?[]const u8 = if (smf.get("outDir")) |ov| (if (ov == .string and ov.string.len > 0) ov.string else null) else null;
                const out_dir = if (opts.out_dir) |cli_out| blk: {
                    const abs_cli = try ju.resolvePathAlloc(allocator, io, cli_out);
                    defer allocator.free(abs_cli);
                    break :blk try std.fs.path.join(allocator, &.{ abs_cli, stem_s });
                } else if (obj_out) |oo|
                    if (std.fs.path.isAbsolute(oo)) try allocator.dupe(u8, oo) else try std.fs.path.resolve(allocator, &.{ abs_root, oo })
                else if (sub_out) |so|
                    if (std.fs.path.isAbsolute(so)) try allocator.dupe(u8, so) else try std.fs.path.join(allocator, &.{ sub_dir, so })
                else
                    try std.fs.path.join(allocator, &.{ sub_dir, "dist" });
                errdefer allocator.free(out_dir);

                const cache_dir = if (opts.cache_dir) |cli_cache| blk: {
                    const abs_cc = try ju.resolvePathAlloc(allocator, io, cli_cache);
                    defer allocator.free(abs_cc);
                    break :blk try std.fs.path.join(allocator, &.{ abs_cc, stem_s });
                } else try std.fs.path.join(allocator, &.{ sub_dir, ".tsfg-cache" });
                errdefer allocator.free(cache_dir);

                var dep_names: std.ArrayListUnmanaged([]u8) = .empty;
                var dep_paths: std.ArrayListUnmanaged([]u8) = .empty;
                var exp_deps: std.ArrayListUnmanaged([]u8) = .empty;
                errdefer {
                    for (dep_names.items) |s| allocator.free(s);
                    dep_names.deinit(allocator);
                    for (dep_paths.items) |s| allocator.free(s);
                    dep_paths.deinit(allocator);
                    for (exp_deps.items) |s| allocator.free(s);
                    exp_deps.deinit(allocator);
                }
                try scanDepsMetadataFromManifest(allocator, sub_dir, smf, &dep_names, &dep_paths, &exp_deps);
                try scanDepsMetadataFromManifest(allocator, abs_root, obj, &dep_names, &dep_paths, &exp_deps);

                const prof_s = if (obj.get("profile")) |pv| (if (pv == .string and pv.string.len > 0) pv.string else opts.profile) else opts.profile;

                try targets.append(allocator, .{
                    .name = try allocator.dupe(u8, name_s),
                    .rel_path = try allocator.dupe(u8, sub_rel),
                    .project_dir = sub_dir,
                    .manifest_path = sub_mf_path,
                    .out_dir = out_dir,
                    .cache_dir = cache_dir,
                    .out_tpkg_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tpkg", .{ out_dir, stem_s }),
                    .inline_manifest_json = null,
                    .explicit_depends_on = try exp_deps.toOwnedSlice(allocator),
                    .dep_pkg_names = try dep_names.toOwnedSlice(allocator),
                    .dep_pkg_paths = try dep_paths.toOwnedSlice(allocator),
                    .emit_tbc = emit_ov.emit_tbc,
                    .emit_aot = emit_ov.emit_aot,
                    .aot_mode = try allocator.dupe(u8, emit_ov.aot_mode),
                    .profile = try allocator.dupe(u8, prof_s),
                });
            } else {
                // Inline target inside root tsfg.project.json `"targets"` array
                const name_s = if (obj.get("name")) |nv| (if (nv == .string and nv.string.len > 0) nv.string else "target") else "target";
                const stem_s = try sanitizeArtifactStemAlloc(allocator, name_s);
                defer allocator.free(stem_s);
                const emit_ov = parseManifestEmitOverride(obj, cli_force_emit, root_emit.emit_tbc, root_emit.emit_aot, root_emit.aot_mode);
                const obj_out: ?[]const u8 = if (obj.get("outDir")) |ov| (if (ov == .string and ov.string.len > 0) ov.string else null) else null;
                const out_dir = if (opts.out_dir) |cli_out| blk: {
                    const abs_cli = try ju.resolvePathAlloc(allocator, io, cli_out);
                    defer allocator.free(abs_cli);
                    break :blk try std.fs.path.join(allocator, &.{ abs_cli, stem_s });
                } else if (obj_out) |oo|
                    if (std.fs.path.isAbsolute(oo)) try allocator.dupe(u8, oo) else try std.fs.path.resolve(allocator, &.{ abs_root, oo })
                else
                    try std.fs.path.join(allocator, &.{ abs_root, "dist", stem_s });
                errdefer allocator.free(out_dir);

                const cache_dir = if (opts.cache_dir) |cli_cache| blk: {
                    const abs_cc = try ju.resolvePathAlloc(allocator, io, cli_cache);
                    defer allocator.free(abs_cc);
                    break :blk try std.fs.path.join(allocator, &.{ abs_cc, stem_s });
                } else try std.fs.path.join(allocator, &.{ abs_root, ".tsfg-cache", stem_s });
                errdefer allocator.free(cache_dir);

                var dep_names: std.ArrayListUnmanaged([]u8) = .empty;
                var dep_paths: std.ArrayListUnmanaged([]u8) = .empty;
                var exp_deps: std.ArrayListUnmanaged([]u8) = .empty;
                errdefer {
                    for (dep_names.items) |s| allocator.free(s);
                    dep_names.deinit(allocator);
                    for (dep_paths.items) |s| allocator.free(s);
                    dep_paths.deinit(allocator);
                    for (exp_deps.items) |s| allocator.free(s);
                    exp_deps.deinit(allocator);
                }
                try scanDepsMetadataFromManifest(allocator, abs_root, obj, &dep_names, &dep_paths, &exp_deps);

                var canon_buf: std.ArrayListUnmanaged(u8) = .empty;
                errdefer canon_buf.deinit(allocator);
                try ju.appendCanonicalJsonValue(&canon_buf, allocator, entry);
                const inline_json = try canon_buf.toOwnedSlice(allocator);
                errdefer allocator.free(inline_json);

                const prof_s = if (obj.get("profile")) |pv| (if (pv == .string and pv.string.len > 0) pv.string else opts.profile) else opts.profile;

                try targets.append(allocator, .{
                    .name = try allocator.dupe(u8, name_s),
                    .rel_path = try allocator.dupe(u8, name_s),
                    .project_dir = try allocator.dupe(u8, abs_root),
                    .manifest_path = try allocator.dupe(u8, root_manifest_path),
                    .out_dir = out_dir,
                    .cache_dir = cache_dir,
                    .out_tpkg_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tpkg", .{ out_dir, stem_s }),
                    .inline_manifest_json = inline_json,
                    .explicit_depends_on = try exp_deps.toOwnedSlice(allocator),
                    .dep_pkg_names = try dep_names.toOwnedSlice(allocator),
                    .dep_pkg_paths = try dep_paths.toOwnedSlice(allocator),
                    .emit_tbc = emit_ov.emit_tbc,
                    .emit_aot = emit_ov.emit_aot,
                    .aot_mode = try allocator.dupe(u8, emit_ov.aot_mode),
                    .profile = try allocator.dupe(u8, prof_s),
                });
            }
        }
    }

    return try targets.toOwnedSlice(allocator);
}

fn emitWatchRebuiltEvent(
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
    try appendNullableJsonStr(&ev, allocator, res.bc_path);
    try ev.appendSlice(allocator, ",\"tpkg\":");
    try appendNullableJsonStr(&ev, allocator, res.tpkg_path);
    try ev.appendSlice(allocator, ",\"aot\":");
    try appendNullableJsonStr(&ev, allocator, res.aot_path);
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

fn emitWatchErrorEvent(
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

const WatchedFileState = struct {
    path: []u8,
    sha256: []u8,
    target_idx: usize,

    fn deinit(self: *WatchedFileState, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.sha256);
    }
};

fn hashFileOrEmptyAlloc(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8) ![]u8 {
    if (ju.readFileAlloc(allocator, io, file_path, 32 * 1024 * 1024)) |bytes| {
        defer allocator.free(bytes);
        return ju.sha256HexAlloc(allocator, bytes);
    } else |_| {
        return allocator.dupe(u8, "missing");
    }
}

fn buildDownstreamAdjacency(
    allocator: std.mem.Allocator,
    targets: []const WorkspaceTarget,
) ![]std.ArrayListUnmanaged(usize) {
    const n = targets.len;
    var norm_rels = try allocator.alloc([]u8, n);
    defer {
        for (norm_rels) |s| allocator.free(s);
        allocator.free(norm_rels);
    }
    var norm_dirs = try allocator.alloc([]u8, n);
    defer {
        for (norm_dirs) |s| allocator.free(s);
        allocator.free(norm_dirs);
    }
    var norm_tpkgs = try allocator.alloc([]u8, n);
    defer {
        for (norm_tpkgs) |s| allocator.free(s);
        allocator.free(norm_tpkgs);
    }
    var nodes = try allocator.alloc(TopoNodeInput, n);
    defer allocator.free(nodes);
    for (targets, 0..) |t, i| {
        norm_rels[i] = try normalizeComparablePathAlloc(allocator, t.rel_path);
        norm_dirs[i] = try normalizeComparablePathAlloc(allocator, t.project_dir);
        norm_tpkgs[i] = try normalizeComparablePathAlloc(allocator, t.out_tpkg_path);
        nodes[i] = .{
            .name = t.name,
            .rel_path = t.rel_path,
            .project_dir = t.project_dir,
            .out_tpkg_path = t.out_tpkg_path,
            .depends_on = t.explicit_depends_on,
            .dep_pkg_names = t.dep_pkg_names,
            .dep_pkg_paths = t.dep_pkg_paths,
        };
    }

    var adj = try allocator.alloc(std.ArrayListUnmanaged(usize), n);
    for (0..n) |i| adj[i] = .empty;
    errdefer {
        for (adj) |*l| l.deinit(allocator);
        allocator.free(adj);
    }

    for (nodes, 0..) |nd, consumer| {
        for (nd.depends_on) |ref| {
            if (try findTargetByRef(allocator, nodes, norm_rels, norm_dirs, norm_tpkgs, ref)) |dep_i| {
                if (dep_i != consumer) try adj[dep_i].append(allocator, consumer);
            }
        }
        for (nd.dep_pkg_names) |ref| {
            if (try findTargetByRef(allocator, nodes, norm_rels, norm_dirs, norm_tpkgs, ref)) |dep_i| {
                if (dep_i != consumer) try adj[dep_i].append(allocator, consumer);
            }
        }
        for (nd.dep_pkg_paths) |ref| {
            if (try findTargetByRef(allocator, nodes, norm_rels, norm_dirs, norm_tpkgs, ref)) |dep_i| {
                if (dep_i != consumer) try adj[dep_i].append(allocator, consumer);
            }
        }
    }
    return adj;
}

fn markTransitiveDirty(adj: []const std.ArrayListUnmanaged(usize), dirty: []bool, start: usize) void {
    if (dirty[start]) return;
    dirty[start] = true;
    for (adj[start].items) |nxt| {
        markTransitiveDirty(adj, dirty, nxt);
    }
}

fn readTargetManifestForWatchAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    t: *const WorkspaceTarget,
) ![]u8 {
    if (t.inline_manifest_json) |fallback_ij| {
        const root_raw = ju.readFileAlloc(allocator, io, t.manifest_path, 4 * 1024 * 1024) catch {
            return allocator.dupe(u8, fallback_ij);
        };
        defer allocator.free(root_raw);
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, root_raw, .{}) catch {
            return allocator.dupe(u8, fallback_ij);
        };
        defer parsed.deinit();
        if (parsed.value == .object) {
            const root_obj = parsed.value.object;
            if (root_obj.get("workspace") orelse root_obj.get("projects") orelse root_obj.get("targets")) |arr_v| {
                if (arr_v == .array) {
                    for (arr_v.array.items) |entry| {
                        if (entry != .object) continue;
                        const eo = entry.object;
                        if (eo.get("path") != null or eo.get("project") != null) continue;
                        const ename = if (eo.get("name")) |nv| (if (nv == .string and nv.string.len > 0) nv.string else "target") else "target";
                        if (std.mem.eql(u8, ename, t.name)) {
                            var canon_buf: std.ArrayListUnmanaged(u8) = .empty;
                            errdefer canon_buf.deinit(allocator);
                            try ju.appendCanonicalJsonValue(&canon_buf, allocator, entry);
                            return canon_buf.toOwnedSlice(allocator);
                        }
                    }
                }
            }
        }
        return allocator.dupe(u8, fallback_ij);
    }
    return ju.readFileAlloc(allocator, io, t.manifest_path, 4 * 1024 * 1024);
}

fn refreshWatchedHashForPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    watched: []WatchedFileState,
    file_path: []const u8,
) !void {
    const norm_target = try normalizeComparablePathAlloc(allocator, file_path);
    defer allocator.free(norm_target);
    var fresh_hash: ?[]u8 = null;
    defer if (fresh_hash) |fh| allocator.free(fh);

    for (watched) |*wf| {
        const norm_wf = try normalizeComparablePathAlloc(allocator, wf.path);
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

fn buildTargetAncestorTpkgMapAlloc(
    allocator: std.mem.Allocator,
    targets: []const WorkspaceTarget,
    downstream_adj: []const std.ArrayListUnmanaged(usize),
    target_idx: usize,
    all_tpkg_map: *const std.StringHashMapUnmanaged([]const u8),
) !std.StringHashMapUnmanaged([]const u8) {
    const n = targets.len;
    const is_ancestor = try allocator.alloc(bool, n);
    defer allocator.free(is_ancestor);
    @memset(is_ancestor, false);

    var stack: std.ArrayListUnmanaged(usize) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, target_idx);

    while (stack.items.len > 0) {
        const cur = stack.pop().?;
        for (downstream_adj, 0..) |children, parent_idx| {
            if (is_ancestor[parent_idx] or parent_idx == target_idx) continue;
            for (children.items) |ch| {
                if (ch == cur) {
                    is_ancestor[parent_idx] = true;
                    try stack.append(allocator, parent_idx);
                    break;
                }
            }
        }
    }

    var out = std.StringHashMapUnmanaged([]const u8).empty;
    errdefer out.deinit(allocator);
    for (targets, 0..) |t, i| {
        if (!is_ancestor[i]) continue;
        if (all_tpkg_map.get(t.name)) |tp| {
            try out.put(allocator, t.name, tp);
        }
    }
    return out;
}

fn runBuildWatchLoop(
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

    const adj = try buildDownstreamAdjacency(allocator, targets);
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
        const mf_raw = try readTargetManifestForWatchAlloc(allocator, io, t);
        defer allocator.free(mf_raw);

        var ancestor_tpkgs = try buildTargetAncestorTpkgMapAlloc(allocator, targets, adj, idx, &tpkg_map);
        defer ancestor_tpkgs.deinit(allocator);

        const t_step = std.Io.Timestamp.now(io, .awake);
        var res = buildSingleTargetWithClients(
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
                markTransitiveDirty(adj, dirty, wf.target_idx);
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
            const mf_raw = readTargetManifestForWatchAlloc(allocator, io, t) catch |err| {
                markTransitiveDirty(adj, failed_upstream, idx);
                try emitWatchErrorEvent(allocator, io, t.name, t.project_dir, @errorName(err), 0);
                rebuilt_events += 1;
                if (opts.max_events) |limit| {
                    if (rebuilt_events >= limit) return 0;
                }
                continue;
            };
            defer allocator.free(mf_raw);

            var ancestor_tpkgs = try buildTargetAncestorTpkgMapAlloc(allocator, targets, adj, idx, &tpkg_map);
            defer ancestor_tpkgs.deinit(allocator);

            const t_step = std.Io.Timestamp.now(io, .awake);
            var res = buildSingleTargetWithClients(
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
                markTransitiveDirty(adj, failed_upstream, idx);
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

/// Unified entry point for `tsfgc build` (single project, multi-target workspace, dual emit, and `--watch --json-events`).
pub fn runBuildOrWorkspaceCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.BuildOpts,
) !u8 {
    const t_total = std.Io.Timestamp.now(io, .awake);
    const resolved = try resolveManifestAndRootAlloc(allocator, io, opts);
    defer allocator.free(resolved.abs_proj);
    defer allocator.free(resolved.manifest_path);

    if (!ju.fileExists(io, resolved.manifest_path)) {
        const msg = try std.fmt.allocPrint(allocator, "r12-project-manifest: tsfg.project.json not found in '{s}'\n", .{resolved.abs_proj});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }

    const manifest_raw = try ju.readFileAlloc(allocator, io, resolved.manifest_path, 4 * 1024 * 1024);
    defer allocator.free(manifest_raw);
    const mf_parsed = std.json.parseFromSlice(std.json.Value, allocator, manifest_raw, .{}) catch {
        try ju.writeStderr(io, "r12-project-manifest: invalid JSON in tsfg.project.json\n");
        return 2;
    };
    defer mf_parsed.deinit();
    if (mf_parsed.value != .object) {
        try ju.writeStderr(io, "r12-project-manifest: root must be a JSON object\n");
        return 2;
    }
    const root_mf = mf_parsed.value.object;

    // Check if root manifest is a workspace / multi-target manifest
    const ws_targets_opt = loadWorkspaceTargetsAlloc(allocator, io, resolved.abs_proj, resolved.manifest_path, root_mf, opts) catch return 2;
    if (ws_targets_opt) |ws_targets| {
        defer {
            for (ws_targets) |*t| t.deinit(allocator);
            allocator.free(ws_targets);
        }

        const topo_nodes = try allocator.alloc(TopoNodeInput, ws_targets.len);
        defer allocator.free(topo_nodes);
        for (ws_targets, 0..) |t, i| {
            topo_nodes[i] = .{
                .name = t.name,
                .rel_path = t.rel_path,
                .project_dir = t.project_dir,
                .out_tpkg_path = t.out_tpkg_path,
                .depends_on = t.explicit_depends_on,
                .dep_pkg_names = t.dep_pkg_names,
                .dep_pkg_paths = t.dep_pkg_paths,
            };
        }

        var topo_res = try topoSortWorkspaceNodesAlloc(allocator, topo_nodes);
        defer topo_res.deinit(allocator);
        const order = switch (topo_res) {
            .ok => |o| o,
            .cycle => |msg| {
                try ju.writeStderr(io, msg);
                try ju.writeStderr(io, "\n");
                return 2;
            },
        };

        if (opts.watch) {
            return runBuildWatchLoop(allocator, io, sdk, resolved.abs_proj, true, ws_targets, order, opts);
        }

        const ws_adj = try buildDownstreamAdjacency(allocator, ws_targets);
        defer {
            for (ws_adj) |*l| l.deinit(allocator);
            allocator.free(ws_adj);
        }

        var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
        defer fe.deinit();
        var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
        defer bridge.deinit();

        var tpkg_map = std.StringHashMapUnmanaged([]const u8).empty;
        defer tpkg_map.deinit(allocator);
        var tpkg_owned: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (tpkg_owned.items) |s| allocator.free(s);
            tpkg_owned.deinit(allocator);
        }

        var outcomes: std.ArrayListUnmanaged(TargetBuildOutcome) = .empty;
        defer {
            for (outcomes.items) |*o| o.deinit();
            outcomes.deinit(allocator);
        }

        var rebuilt_count: usize = 0;
        var cache_hit_count: usize = 0;
        var agg_timings = ju.StageTimingsNs{};

        for (order) |idx| {
            const t = &ws_targets[idx];
            const t_mf_raw = if (t.inline_manifest_json) |ij|
                try allocator.dupe(u8, ij)
            else
                try ju.readFileAlloc(allocator, io, t.manifest_path, 4 * 1024 * 1024);
            defer allocator.free(t_mf_raw);

            var ancestor_tpkgs = try buildTargetAncestorTpkgMapAlloc(allocator, ws_targets, ws_adj, idx, &tpkg_map);
            defer ancestor_tpkgs.deinit(allocator);

            const res = buildSingleTargetWithClients(
                allocator,
                io,
                sdk,
                &fe,
                &bridge,
                t.project_dir,
                t.manifest_path,
                t_mf_raw,
                t.out_dir,
                t.cache_dir,
                opts,
                t.emit_tbc,
                t.emit_aot,
                t.aot_mode,
                t.profile,
                &ancestor_tpkgs,
            ) catch return 2;

            if (res.tpkg_path) |tp| {
                const tp_copy = try allocator.dupe(u8, tp);
                try tpkg_owned.append(allocator, tp_copy);
                try tpkg_map.put(allocator, t.name, tp_copy);
            }
            if (res.cache_hit) {
                cache_hit_count += 1;
            } else {
                rebuilt_count += 1;
            }
            agg_timings.frontend_snapshot_ns +|= res.timings.frontend_snapshot_ns;
            agg_timings.hir_core_ir_ns +|= res.timings.hir_core_ir_ns;
            agg_timings.bytecode_emit_ns +|= res.timings.bytecode_emit_ns;
            agg_timings.mlir_llvm_codegen_ns +|= res.timings.mlir_llvm_codegen_ns;
            agg_timings.lld_link_ns +|= res.timings.lld_link_ns;

            try outcomes.append(allocator, res);
            if (opts.json_events) {
                try emitWatchRebuiltEvent(allocator, io, &outcomes.items[outcomes.items.len - 1], true, &.{});
            }
        }
        agg_timings.total_ns = ju.elapsedNs(t_total, io);

        var summary: std.ArrayListUnmanaged(u8) = .empty;
        defer summary.deinit(allocator);
        try summary.appendSlice(allocator, "{\"status\":\"ok\",\"workspace\":true,\"buildOrder\":[");
        for (order, 0..) |idx, i| {
            if (i > 0) try summary.append(allocator, ',');
            try ju.appendJsonString(&summary, allocator, ws_targets[idx].name);
        }
        try summary.print(allocator, "],\"targetCount\":{d},\"rebuiltCount\":{d},\"cacheHitCount\":{d},\"targets\":[", .{
            ws_targets.len,
            rebuilt_count,
            cache_hit_count,
        });
        for (outcomes.items, 0..) |*o, i| {
            if (i > 0) try summary.append(allocator, ',');
            try summary.appendSlice(allocator, "{\"name\":");
            try ju.appendJsonString(&summary, allocator, o.name);
            try summary.appendSlice(allocator, ",\"projectDir\":");
            try ju.appendJsonString(&summary, allocator, o.project_dir);
            try summary.appendSlice(allocator, ",\"buildKey\":");
            try ju.appendJsonString(&summary, allocator, o.build_key);
            try summary.print(allocator, ",\"cacheHit\":{s},\"skipped\":{s},\"singlePassDualEmit\":{s},\"outputDigest\":", .{
                if (o.cache_hit) "true" else "false",
                if (o.cache_hit) "true" else "false",
                if (o.single_pass_dual_emit) "true" else "false",
            });
            try ju.appendJsonString(&summary, allocator, o.output_digest);
            try summary.appendSlice(allocator, ",\"paths\":{\"abiPath\":");
            try appendNullableJsonStr(&summary, allocator, o.abi_path);
            try summary.appendSlice(allocator, ",\"tmetaPath\":");
            try appendNullableJsonStr(&summary, allocator, o.tmeta_path);
            try summary.appendSlice(allocator, ",\"bytecodePath\":");
            try appendNullableJsonStr(&summary, allocator, o.bc_path);
            try summary.appendSlice(allocator, ",\"tpkgPath\":");
            try appendNullableJsonStr(&summary, allocator, o.tpkg_path);
            try summary.appendSlice(allocator, ",\"zigBindingsPath\":");
            try appendNullableJsonStr(&summary, allocator, o.zig_path);
            try summary.appendSlice(allocator, ",\"dtsPath\":");
            try appendNullableJsonStr(&summary, allocator, o.dts_path);
            try summary.appendSlice(allocator, ",\"aotPath\":");
            try appendNullableJsonStr(&summary, allocator, o.aot_path);
            try summary.appendSlice(allocator, ",\"pdbPath\":");
            try appendNullableJsonStr(&summary, allocator, o.pdb_path);
            try summary.appendSlice(allocator, "}}");
        }
        try summary.append(allocator, ']');
        if (opts.timings) {
            try summary.appendSlice(allocator, ",\"timingsMs\":");
            try agg_timings.appendJson(&summary, allocator);
        }
        try summary.appendSlice(allocator, "}\n");

        if (opts.report_path) |rp| {
            const abs_rp = try ju.resolvePathAlloc(allocator, io, rp);
            defer allocator.free(abs_rp);
            try ju.writeFileBytes(io, abs_rp, summary.items);
        }
        if (!opts.json_events) {
            try ju.writeStdout(io, summary.items);
        }
        return 0;
    }

    // Single-project build (or single-project watch mode)
    const proj_name = if (root_mf.get("name")) |v| (if (v == .string and v.string.len > 0) v.string else "tsfg_app") else "tsfg_app";
    const emit_ov = parseManifestEmitOverride(root_mf, opts.emit_targets.len > 0 or opts.emit_aot, opts.emit_tbc, opts.emit_aot, opts.aot_mode);

    if (opts.watch) {
        const mf_out_rel: ?[]const u8 = if (root_mf.get("outDir")) |ov| (if (ov == .string and ov.string.len > 0) ov.string else null) else null;
        const out_dir = if (opts.out_dir) |od|
            try ju.resolvePathAlloc(allocator, io, od)
        else if (mf_out_rel) |mor|
            if (std.fs.path.isAbsolute(mor)) try allocator.dupe(u8, mor) else try std.fs.path.resolve(allocator, &.{ resolved.abs_proj, mor })
        else
            try std.fs.path.join(allocator, &.{ resolved.abs_proj, "dist" });
        const cache_dir = if (opts.cache_dir) |cd|
            try ju.resolvePathAlloc(allocator, io, cd)
        else
            try std.fs.path.join(allocator, &.{ resolved.abs_proj, ".tsfg-cache" });
        const stem_s = try sanitizeArtifactStemAlloc(allocator, proj_name);
        defer allocator.free(stem_s);

        var single = [_]WorkspaceTarget{.{
            .name = try allocator.dupe(u8, proj_name),
            .rel_path = try allocator.dupe(u8, "."),
            .project_dir = try allocator.dupe(u8, resolved.abs_proj),
            .manifest_path = try allocator.dupe(u8, resolved.manifest_path),
            .out_dir = out_dir,
            .cache_dir = cache_dir,
            .out_tpkg_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tpkg", .{ out_dir, stem_s }),
            .inline_manifest_json = null,
            .explicit_depends_on = try allocator.alloc([]u8, 0),
            .dep_pkg_names = try allocator.alloc([]u8, 0),
            .dep_pkg_paths = try allocator.alloc([]u8, 0),
            .emit_tbc = emit_ov.emit_tbc,
            .emit_aot = emit_ov.emit_aot,
            .aot_mode = try allocator.dupe(u8, emit_ov.aot_mode),
            .profile = try allocator.dupe(u8, opts.profile),
        }};
        defer single[0].deinit(allocator);
        const ord = [_]usize{0};
        return runBuildWatchLoop(allocator, io, sdk, resolved.abs_proj, false, &single, &ord, opts);
    }

    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();

    var outcome = buildSingleTargetWithClients(
        allocator,
        io,
        sdk,
        &fe,
        &bridge,
        resolved.abs_proj,
        resolved.manifest_path,
        manifest_raw,
        opts.out_dir,
        opts.cache_dir,
        opts,
        emit_ov.emit_tbc,
        emit_ov.emit_aot,
        emit_ov.aot_mode,
        opts.profile,
        null,
    ) catch return 2;
    defer outcome.deinit();

    if (opts.json_events) {
        try emitWatchRebuiltEvent(allocator, io, &outcome, true, &.{});
        return 0;
    }

    var summary: std.ArrayListUnmanaged(u8) = .empty;
    defer summary.deinit(allocator);
    try appendSingleProjectSummaryJson(&summary, allocator, &outcome, opts.timings);

    if (opts.report_path) |rp| {
        const abs_rp = try ju.resolvePathAlloc(allocator, io, rp);
        defer allocator.free(abs_rp);
        try ju.writeFileBytes(io, abs_rp, summary.items);
    }
    try ju.writeStdout(io, summary.items);
    return 0;
}
