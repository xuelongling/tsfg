// SPDX-License-Identifier: MIT
//! Workspace dependency graph, path normalization, deterministic Kahn topological sort,
//! and transitive dirty / ancestor `.tpkg` lookup helpers extracted from `workspace-build.zig`.
const std = @import("std");
const rt = @import("tsfg_runtime");
const ws_manifest = @import("workspace-manifest.zig");

const WorkspaceTarget = ws_manifest.WorkspaceTarget;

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

pub fn normalizeComparablePathAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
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

pub fn buildDownstreamAdjacency(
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

pub fn markTransitiveDirty(adj: []const std.ArrayListUnmanaged(usize), dirty: []bool, start: usize) void {
    if (dirty[start]) return;
    dirty[start] = true;
    for (adj[start].items) |nxt| {
        markTransitiveDirty(adj, dirty, nxt);
    }
}

pub fn buildTargetAncestorTpkgMapAlloc(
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
