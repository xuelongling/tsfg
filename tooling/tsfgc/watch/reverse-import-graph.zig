// SPDX-License-Identifier: MIT
//! Module-Level Reverse-Import Dependency Graph (`tooling/tsfgc/watch/reverse-import-graph.zig`).
//! Extracts static relative ES/TS `import`/`export ... from "..."` edges from `.ts` source files,
//! maintains `callee -> callers` reverse adjacency, and expands changed files into a deterministic
//! topological reload order (callees before callers, lexicographical tie-break).
const std = @import("std");
const ju = @import("../json-util.zig");
const ws_graph = @import("../workspace-graph.zig");

fn lessThanString(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const LexTokKind = enum { ident, str, punct };
const LexTok = struct { kind: LexTokKind, text: []const u8 };

const MiniTsLexer = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipTrivia(self: *MiniTsLexer) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
                continue;
            }
            if (c == '/' and self.pos + 1 < self.src.len) {
                const nxt = self.src[self.pos + 1];
                if (nxt == '/') {
                    self.pos += 2;
                    while (self.pos < self.src.len and self.src[self.pos] != '\n') : (self.pos += 1) {}
                    continue;
                }
                if (nxt == '*') {
                    self.pos += 2;
                    while (self.pos + 1 < self.src.len and !(self.src[self.pos] == '*' and self.src[self.pos + 1] == '/')) : (self.pos += 1) {}
                    self.pos = @min(self.pos + 2, self.src.len);
                    continue;
                }
            }
            break;
        }
    }

    fn isIdentStart(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$';
    }

    fn isIdentCont(c: u8) bool {
        return isIdentStart(c) or (c >= '0' and c <= '9');
    }

    fn next(self: *MiniTsLexer) ?LexTok {
        self.skipTrivia();
        if (self.pos >= self.src.len) return null;
        const c = self.src[self.pos];
        if (c == '\'' or c == '"') {
            const quote = c;
            self.pos += 1;
            const start = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] != quote) {
                if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                    self.pos += 2;
                } else {
                    self.pos += 1;
                }
            }
            const inner = self.src[start..self.pos];
            if (self.pos < self.src.len) self.pos += 1;
            return .{ .kind = .str, .text = inner };
        }
        if (c == '`') {
            // Skip template literal bodies so embedded strings/keywords cannot spoof imports
            self.pos += 1;
            while (self.pos < self.src.len and self.src[self.pos] != '`') {
                if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                    self.pos += 2;
                } else {
                    self.pos += 1;
                }
            }
            if (self.pos < self.src.len) self.pos += 1;
            return .{ .kind = .punct, .text = "`" };
        }
        if (isIdentStart(c)) {
            const start = self.pos;
            self.pos += 1;
            while (self.pos < self.src.len and isIdentCont(self.src[self.pos])) : (self.pos += 1) {}
            return .{ .kind = .ident, .text = self.src[start..self.pos] };
        }
        const start = self.pos;
        self.pos += 1;
        return .{ .kind = .punct, .text = self.src[start..self.pos] };
    }
};

fn appendUniqueSpec(allocator: std.mem.Allocator, specs: *std.ArrayListUnmanaged([]u8), spec: []const u8) !void {
    if (!std.mem.startsWith(u8, spec, ".")) return;
    for (specs.items) |ex| if (std.mem.eql(u8, ex, spec)) return;
    try specs.append(allocator, try allocator.dupe(u8, spec));
}

/// Extracts relative TypeScript `import ... from "..."`, `import "..."`, and `export ... from "..."`
/// specifiers across single- and multi-line statements while skipping `//` & `/* */` comments and strings.
pub fn extractRelativeImportSpecifiersAlloc(
    allocator: std.mem.Allocator,
    source: []const u8,
) ![][]u8 {
    var specs: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (specs.items) |s| allocator.free(s);
        specs.deinit(allocator);
    }

    var lex = MiniTsLexer{ .src = source };
    var prev_was_dot = false;
    while (lex.next()) |tok| {
        const was_dot = prev_was_dot;
        prev_was_dot = (tok.kind == .punct and std.mem.eql(u8, tok.text, "."));
        if (was_dot or tok.kind != .ident) continue;

        const is_import = std.mem.eql(u8, tok.text, "import");
        const is_export = std.mem.eql(u8, tok.text, "export");
        if (!is_import and !is_export) continue;

        var first = lex.next() orelse break;
        if (is_import and first.kind == .str) {
            try appendUniqueSpec(allocator, &specs, first.text);
            continue;
        }
        if (is_import and first.kind == .punct and std.mem.eql(u8, first.text, "(")) {
            continue; // dynamic import(...)
        }
        if (is_export) {
            if (first.kind == .ident and std.mem.eql(u8, first.text, "type")) {
                first = lex.next() orelse break;
            }
            const ok_reexport = first.kind == .punct and (std.mem.eql(u8, first.text, "*") or std.mem.eql(u8, first.text, "{"));
            if (!ok_reexport) {
                prev_was_dot = (first.kind == .punct and std.mem.eql(u8, first.text, "."));
                continue;
            }
        }

        // Scan clause tokens tracking `{ ... }` depth until `from "<spec>"` at depth 0 or `;`.
        var brace_depth: usize = if (first.kind == .punct and std.mem.eql(u8, first.text, "{")) 1 else 0;
        while (lex.next()) |ct| {
            if (ct.kind == .punct) {
                if (std.mem.eql(u8, ct.text, "{")) {
                    brace_depth += 1;
                } else if (std.mem.eql(u8, ct.text, "}")) {
                    if (brace_depth > 0) brace_depth -= 1;
                } else if (std.mem.eql(u8, ct.text, ";") and brace_depth == 0) {
                    break;
                }
            } else if (brace_depth == 0 and ct.kind == .ident and std.mem.eql(u8, ct.text, "from")) {
                if (lex.next()) |spec_tok| {
                    if (spec_tok.kind == .str) {
                        try appendUniqueSpec(allocator, &specs, spec_tok.text);
                    }
                }
                break;
            }
        }
    }
    return specs.toOwnedSlice(allocator);
}

fn resolveRelativeTsImportAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    importer_path: []const u8,
    specifier: []const u8,
) !?[]u8 {
    const base_dir = std.fs.path.dirname(importer_path) orelse ".";
    const joined = try std.fs.path.resolve(allocator, &.{ base_dir, specifier });
    defer allocator.free(joined);

    if (std.mem.endsWith(u8, joined, ".ts") and ju.fileExists(io, joined)) {
        return try allocator.dupe(u8, joined);
    }
    if (std.mem.endsWith(u8, joined, ".js")) {
        const ts_alt = try std.fmt.allocPrint(allocator, "{s}.ts", .{joined[0 .. joined.len - 3]});
        if (ju.fileExists(io, ts_alt)) return ts_alt;
        allocator.free(ts_alt);
    }
    const with_ts = try std.fmt.allocPrint(allocator, "{s}.ts", .{joined});
    if (ju.fileExists(io, with_ts)) return with_ts;
    allocator.free(with_ts);

    const idx_ts = try std.fs.path.join(allocator, &.{ joined, "index.ts" });
    if (ju.fileExists(io, idx_ts)) return idx_ts;
    allocator.free(idx_ts);

    return null;
}

/// Maintains `caller -> callees` and `callee -> callers` edges across watched `.ts` modules
/// and expands changed files into a deterministic topological reload plan (callees before callers).
pub const ReverseImportGraph = struct {
    allocator: std.mem.Allocator,
    reverse_edges: std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]u8)) = .empty,
    forward_edges: std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]u8)) = .empty,
    canonical_paths: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) ReverseImportGraph {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ReverseImportGraph) void {
        self.clear();
        self.reverse_edges.deinit(self.allocator);
        self.forward_edges.deinit(self.allocator);
        self.canonical_paths.deinit(self.allocator);
    }

    pub fn clear(self: *ReverseImportGraph) void {
        var rit = self.reverse_edges.iterator();
        while (rit.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            for (kv.value_ptr.items) |s| self.allocator.free(s);
            kv.value_ptr.deinit(self.allocator);
        }
        self.reverse_edges.clearRetainingCapacity();

        var fit = self.forward_edges.iterator();
        while (fit.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            for (kv.value_ptr.items) |s| self.allocator.free(s);
            kv.value_ptr.deinit(self.allocator);
        }
        self.forward_edges.clearRetainingCapacity();

        var cit = self.canonical_paths.iterator();
        while (cit.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.*);
        }
        self.canonical_paths.clearRetainingCapacity();
    }

    fn ensureCanonical(self: *ReverseImportGraph, orig_path: []const u8) ![]u8 {
        const norm = try ws_graph.normalizeComparablePathAlloc(self.allocator, orig_path);
        if (!self.canonical_paths.contains(norm)) {
            const k = try self.allocator.dupe(u8, norm);
            errdefer self.allocator.free(k);
            const v = try self.allocator.dupe(u8, orig_path);
            errdefer self.allocator.free(v);
            try self.canonical_paths.put(self.allocator, k, v);
        }
        return norm;
    }

    pub fn addEdge(self: *ReverseImportGraph, caller_path: []const u8, callee_path: []const u8) !void {
        const norm_caller = try self.ensureCanonical(caller_path);
        defer self.allocator.free(norm_caller);
        const norm_callee = try self.ensureCanonical(callee_path);
        defer self.allocator.free(norm_callee);
        if (std.mem.eql(u8, norm_caller, norm_callee)) return;

        try appendUniqueEdge(self.allocator, &self.forward_edges, norm_caller, norm_callee);
        try appendUniqueEdge(self.allocator, &self.reverse_edges, norm_callee, norm_caller);
    }

    fn appendUniqueEdge(
        allocator: std.mem.Allocator,
        map: *std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]u8)),
        key: []const u8,
        val: []const u8,
    ) !void {
        if (map.getPtr(key)) |list| {
            for (list.items) |ex| if (std.mem.eql(u8, ex, val)) return;
            try list.append(allocator, try allocator.dupe(u8, val));
            return;
        }
        const k_copy = try allocator.dupe(u8, key);
        errdefer allocator.free(k_copy);
        var list: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (list.items) |s| allocator.free(s);
            list.deinit(allocator);
        }
        try list.append(allocator, try allocator.dupe(u8, val));
        try map.put(allocator, k_copy, list);
    }

    /// Rebuild the reverse import graph from all tracked `.ts` files on disk.
    pub fn rebuildFromFiles(self: *ReverseImportGraph, io: std.Io, ts_files: []const []const u8) !void {
        self.clear();
        for (ts_files) |file_path| {
            const norm = try self.ensureCanonical(file_path);
            self.allocator.free(norm);
            const src = ju.readFileAlloc(self.allocator, io, file_path, 8 * 1024 * 1024) catch continue;
            defer self.allocator.free(src);
            const specs = try extractRelativeImportSpecifiersAlloc(self.allocator, src);
            defer {
                for (specs) |s| self.allocator.free(s);
                self.allocator.free(specs);
            }
            for (specs) |sp| {
                if (try resolveRelativeTsImportAlloc(self.allocator, io, file_path, sp)) |callee| {
                    defer self.allocator.free(callee);
                    try self.addEdge(file_path, callee);
                }
            }
        }
    }

    /// Expand `changed_files` transitively along reverse import edges (`callee -> callers`)
    /// and return affected modules in deterministic topological order (callees before callers).
    pub fn expandAffectedModulesAlloc(
        self: *const ReverseImportGraph,
        allocator: std.mem.Allocator,
        changed_files: []const []const u8,
    ) ![][]u8 {
        var visited = std.StringHashMapUnmanaged(void).empty;
        defer {
            var vit = visited.keyIterator();
            while (vit.next()) |kp| allocator.free(kp.*);
            visited.deinit(allocator);
        }
        var queue: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (queue.items) |q| allocator.free(q);
            queue.deinit(allocator);
        }

        for (changed_files) |cf| {
            const norm = try ws_graph.normalizeComparablePathAlloc(allocator, cf);
            if (!visited.contains(norm)) {
                try visited.put(allocator, norm, {});
                try queue.append(allocator, try allocator.dupe(u8, norm));
            } else {
                allocator.free(norm);
            }
        }

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const cur = queue.items[head];
            if (self.reverse_edges.get(cur)) |callers| {
                for (callers.items) |caller| {
                    if (!visited.contains(caller)) {
                        try visited.put(allocator, try allocator.dupe(u8, caller), {});
                        try queue.append(allocator, try allocator.dupe(u8, caller));
                    }
                }
            }
        }

        const n = queue.items.len;
        if (n == 0) return allocator.alloc([]u8, 0);

        const nodes = try allocator.alloc([]u8, n);
        defer allocator.free(nodes);
        for (queue.items, 0..) |q, i| nodes[i] = q;
        std.mem.sort([]u8, nodes, {}, lessThanString);

        var idx_map = std.StringHashMapUnmanaged(usize).empty;
        defer idx_map.deinit(allocator);
        for (nodes, 0..) |nd, i| try idx_map.put(allocator, nd, i);

        const indeg = try allocator.alloc(usize, n);
        defer allocator.free(indeg);
        @memset(indeg, 0);
        const adj = try allocator.alloc(std.ArrayListUnmanaged(usize), n);
        for (0..n) |i| adj[i] = .empty;
        defer {
            for (adj) |*l| l.deinit(allocator);
            allocator.free(adj);
        }

        for (nodes, 0..) |callee, ci| {
            if (self.reverse_edges.get(callee)) |callers| {
                for (callers.items) |caller| {
                    if (idx_map.get(caller)) |caller_i| {
                        try adj[ci].append(allocator, caller_i);
                        indeg[caller_i] += 1;
                    }
                }
            }
        }

        var ready: std.ArrayListUnmanaged(usize) = .empty;
        defer ready.deinit(allocator);
        for (0..n) |i| if (indeg[i] == 0) try ready.append(allocator, i);

        var ordered: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (ordered.items) |p| allocator.free(p);
            ordered.deinit(allocator);
        }
        const emitted = try allocator.alloc(bool, n);
        defer allocator.free(emitted);
        @memset(emitted, false);

        while (ready.items.len > 0) {
            var best: usize = 0;
            for (1..ready.items.len) |pos| {
                if (std.mem.order(u8, nodes[ready.items[pos]], nodes[ready.items[best]]) == .lt) {
                    best = pos;
                }
            }
            const u = ready.orderedRemove(best);
            emitted[u] = true;
            const orig = self.canonical_paths.get(nodes[u]) orelse nodes[u];
            try ordered.append(allocator, try allocator.dupe(u8, orig));
            for (adj[u].items) |v| {
                indeg[v] -= 1;
                if (indeg[v] == 0) try ready.append(allocator, v);
            }
        }
        for (0..n) |i| {
            if (!emitted[i]) {
                const orig = self.canonical_paths.get(nodes[i]) orelse nodes[i];
                try ordered.append(allocator, try allocator.dupe(u8, orig));
            }
        }
        return ordered.toOwnedSlice(allocator);
    }
};

test "ReverseImportGraph expands callee edits transitively in topological callee-first order" {
    const alloc = std.testing.allocator;
    var graph = ReverseImportGraph.init(alloc);
    defer graph.deinit();

    try graph.addEdge("/game/app.ts", "/game/physics.ts");
    try graph.addEdge("/game/physics.ts", "/game/math.ts");
    try graph.addEdge("/game/hud.ts", "/game/math.ts");

    const affected = try graph.expandAffectedModulesAlloc(alloc, &.{"/game/math.ts"});
    defer {
        for (affected) |p| alloc.free(p);
        alloc.free(affected);
    }
    try std.testing.expectEqual(@as(usize, 4), affected.len);
    try std.testing.expectEqualStrings("/game/math.ts", affected[0]);
    var pos_phys: usize = 99;
    var pos_app: usize = 99;
    for (affected, 0..) |p, i| {
        if (std.mem.eql(u8, p, "/game/physics.ts")) pos_phys = i;
        if (std.mem.eql(u8, p, "/game/app.ts")) pos_app = i;
    }
    try std.testing.expect(pos_phys < pos_app);

    const src =
        \\// import { ignored } from "./nope";
        \\/*
        \\import { blocked } from "./in-block-comment";
        \\*/
        \\const str = "import { fake } from './in-string'";
        \\import {
        \\  vec,
        \\  mat,
        \\} from "./math";
        \\import { ui } from "@dong/ui";
        \\export {
        \\  step,
        \\} from "./sub/physics.ts";
        \\import "./side-effect";
        \\export * as helpers from "./helpers";
    ;
    const specs = try extractRelativeImportSpecifiersAlloc(alloc, src);
    defer {
        for (specs) |s| alloc.free(s);
        alloc.free(specs);
    }
    try std.testing.expectEqual(@as(usize, 4), specs.len);
    try std.testing.expectEqualStrings("./math", specs[0]);
    try std.testing.expectEqualStrings("./sub/physics.ts", specs[1]);
    try std.testing.expectEqualStrings("./side-effect", specs[2]);
    try std.testing.expectEqualStrings("./helpers", specs[3]);
}
