// SPDX-License-Identifier: MIT
//! Canonical `.tpkg` Source Module Collector & Virtual Package Dependency Mounter.
//! Collects relative `.ts` modules inside a package root deterministically (for RF-01 `.tpkg`
//! embedding) and mounts `.tpkg` dependencies into `/node_modules/<pkgName>/...` (or legacy
//! `/__tpkg__/<pkgName>.d.ts` fallback) for real implementation linking in VM and AOT.
const std = @import("std");
const fe_mod = @import("frontend-client.zig");
const ju = @import("json-util.zig");

pub const SourceModule = struct {
    path: []u8,
    content: []u8,

    pub fn deinit(self: *SourceModule, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.content);
        self.* = undefined;
    }
};

pub const SourceModuleRef = struct {
    path: []const u8,
    content: []const u8,
};

fn stripBom(s: []const u8) []const u8 {
    if (s.len >= 3 and s[0] == 0xEF and s[1] == 0xBB and s[2] == 0xBF) return s[3..];
    return s;
}

/// Normalize a relative module path into a canonical POSIX path with no leading `./` or `/`
/// and no `..` traversal escaping the package root.
pub fn normalizeRelPosixPathAlloc(allocator: std.mem.Allocator, raw: []const u8) !?[]u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer parts.deinit(allocator);

    var it = std.mem.tokenizeAny(u8, raw, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len == 0) return null;
            _ = parts.pop();
            continue;
        }
        try parts.append(allocator, seg);
    }
    if (parts.items.len == 0) return null;
    return try std.mem.join(allocator, "/", parts.items);
}

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '$';
}

fn hasWordBefore(src: []const u8, quote_pos: usize) bool {
    var i = quote_pos;
    while (i > 0 and (src[i - 1] == ' ' or src[i - 1] == '\t' or src[i - 1] == '\r' or src[i - 1] == '\n')) {
        i -= 1;
    }
    const end = i;
    while (i > 0 and isIdentChar(src[i - 1])) {
        i -= 1;
    }
    const word = src[i..end];
    return std.mem.eql(u8, word, "from") or std.mem.eql(u8, word, "import");
}

/// Extract relative `./` or `../` module specifiers from `import`/`export ... from` statements,
/// ignoring `//` line comments and `/* ... */` block comments.
pub fn extractRelativeImportsAlloc(allocator: std.mem.Allocator, src: []const u8) ![][]u8 {
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }

    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            if (i + 1 < src.len) i += 2 else i = src.len;
            continue;
        }
        if (c == '`') {
            i += 1;
            while (i < src.len) : (i += 1) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    i += 1;
                    continue;
                }
                if (src[i] == '`') {
                    i += 1;
                    break;
                }
            }
            continue;
        }
        if (c == '"' or c == '\'') {
            const quote = c;
            const quote_pos = i;
            i += 1;
            const start = i;
            while (i < src.len and src[i] != quote and src[i] != '\n') : (i += 1) {
                if (src[i] == '\\' and i + 1 < src.len) i += 1;
            }
            const end = i;
            if (i < src.len and src[i] == quote) i += 1;

            const lit = src[start..end];
            if ((std.mem.startsWith(u8, lit, "./") or std.mem.startsWith(u8, lit, "../")) and
                hasWordBefore(src, quote_pos))
            {
                try out.append(allocator, try allocator.dupe(u8, lit));
            }
            continue;
        }
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

fn posixDirname(rel_posix: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, rel_posix, '/')) |idx| {
        return rel_posix[0..idx];
    }
    return "";
}

fn resolveRelativeCandidateAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_proj: []const u8,
    from_rel: []const u8,
    spec: []const u8,
) !?[]u8 {
    if (fe_mod.isForbiddenJsPath(spec)) return null;
    const base_dir = posixDirname(from_rel);
    const joined = if (base_dir.len > 0)
        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_dir, spec })
    else
        try allocator.dupe(u8, spec);
    defer allocator.free(joined);

    const has_ts_ext = std.mem.endsWith(u8, spec, ".ts") or std.mem.endsWith(u8, spec, ".TS");
    if (has_ts_ext) {
        const norm = (try normalizeRelPosixPathAlloc(allocator, joined)) orelse return null;
        errdefer allocator.free(norm);
        const full = try std.fs.path.join(allocator, &.{ abs_proj, norm });
        defer allocator.free(full);
        if (ju.fileExists(io, full)) return norm;
        allocator.free(norm);
        return null;
    }

    const cand1_raw = try std.fmt.allocPrint(allocator, "{s}.ts", .{joined});
    defer allocator.free(cand1_raw);
    if (try normalizeRelPosixPathAlloc(allocator, cand1_raw)) |norm1| {
        const full1 = try std.fs.path.join(allocator, &.{ abs_proj, norm1 });
        defer allocator.free(full1);
        if (ju.fileExists(io, full1)) return norm1;
        allocator.free(norm1);
    }

    const cand2_raw = try std.fmt.allocPrint(allocator, "{s}/index.ts", .{joined});
    defer allocator.free(cand2_raw);
    if (try normalizeRelPosixPathAlloc(allocator, cand2_raw)) |norm2| {
        const full2 = try std.fs.path.join(allocator, &.{ abs_proj, norm2 });
        defer allocator.free(full2);
        if (ju.fileExists(io, full2)) return norm2;
        allocator.free(norm2);
    }

    return null;
}

/// Deterministically collect `primary_rel`, `extra_rels`, and all transitively imported relative `.ts`
/// modules inside `abs_proj`. Returned slice is sorted lexicographically by canonical POSIX path.
pub fn collectPackageSourceModulesAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_proj: []const u8,
    primary_rel: []const u8,
    extra_rels: []const []const u8,
) ![]SourceModule {
    var queue: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (queue.items) |p| allocator.free(p);
        queue.deinit(allocator);
    }
    var seen = std.StringHashMapUnmanaged(void).empty;
    defer seen.deinit(allocator);

    var modules: std.ArrayListUnmanaged(SourceModule) = .empty;
    errdefer {
        for (modules.items) |*m| m.deinit(allocator);
        modules.deinit(allocator);
    }

    const enqueue = struct {
        fn add(
            alloc: std.mem.Allocator,
            q: *std.ArrayListUnmanaged([]u8),
            s: *std.StringHashMapUnmanaged(void),
            raw_rel: []const u8,
        ) !void {
            const norm = (try normalizeRelPosixPathAlloc(alloc, raw_rel)) orelse return;
            if (fe_mod.isForbiddenJsPath(norm) or s.contains(norm)) {
                alloc.free(norm);
                return;
            }
            try q.append(alloc, norm);
            try s.put(alloc, norm, {});
        }
    }.add;

    try enqueue(allocator, &queue, &seen, primary_rel);
    for (extra_rels) |r| {
        try enqueue(allocator, &queue, &seen, r);
    }

    var cursor: usize = 0;
    while (cursor < queue.items.len) : (cursor += 1) {
        const rel = queue.items[cursor];
        const full = try std.fs.path.join(allocator, &.{ abs_proj, rel });
        defer allocator.free(full);
        if (!ju.fileExists(io, full)) continue;

        const raw = try ju.readFileAlloc(allocator, io, full, 8 * 1024 * 1024);
        defer allocator.free(raw);
        const clean = stripBom(raw);

        const mod_path = try allocator.dupe(u8, rel);
        errdefer allocator.free(mod_path);
        const mod_content = try allocator.dupe(u8, clean);
        errdefer allocator.free(mod_content);
        try modules.append(allocator, .{ .path = mod_path, .content = mod_content });

        const specs = try extractRelativeImportsAlloc(allocator, clean);
        defer {
            for (specs) |sp| allocator.free(sp);
            allocator.free(specs);
        }
        for (specs) |sp| {
            if (try resolveRelativeCandidateAlloc(allocator, io, abs_proj, rel, sp)) |resolved_rel| {
                defer allocator.free(resolved_rel);
                try enqueue(allocator, &queue, &seen, resolved_rel);
            }
        }
    }

    std.mem.sort(SourceModule, modules.items, {}, struct {
        fn lt(_: void, a: SourceModule, b: SourceModule) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lt);

    return modules.toOwnedSlice(allocator);
}

pub fn wrapAmbientModuleDtsAlloc(allocator: std.mem.Allocator, pkg_name: []const u8, raw_dts: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, raw_dts, "declare module ") != null) {
        return allocator.dupe(u8, raw_dts);
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "declare module \"{s}\" {{\n", .{pkg_name});
    var lines = std.mem.splitScalar(u8, raw_dts, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "//")) continue;
        if (std.mem.startsWith(u8, line, "export declare ")) {
            try out.appendSlice(allocator, "  export ");
            try out.appendSlice(allocator, line["export declare ".len..]);
            try out.append(allocator, '\n');
        } else if (std.mem.startsWith(u8, line, "declare ")) {
            try out.appendSlice(allocator, "  ");
            try out.appendSlice(allocator, line["declare ".len..]);
            try out.append(allocator, '\n');
        } else {
            try out.appendSlice(allocator, "  ");
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
        }
    }
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

fn stripTsExt(p: []const u8) []const u8 {
    if (p.len >= 3 and (std.mem.endsWith(u8, p, ".ts") or std.mem.endsWith(u8, p, ".TS"))) {
        return p[0 .. p.len - 3];
    }
    return p;
}

/// Mount a verified `.tpkg` dependency into virtual files for `tsfg-frontend`.
/// When `source_modules` are present, mounts real `.ts` implementations under
/// `/node_modules/<dep_name>/...` (plus a synthetic `index.ts` re-export shim when
/// `entry_module != "index.ts"`) so TS `ModuleResolutionKindBundler` resolves bare and
/// scoped package imports to real linked code with zero `r05-module-escape`.
/// Falls back to ambient `/__tpkg__/<dep_name>.d.ts` for legacy v1 `.tpkg` archives.
pub fn mountTpkgVirtualFiles(
    allocator: std.mem.Allocator,
    dep_name: []const u8,
    entry_module: []const u8,
    source_modules: []const SourceModule,
    dts_declarations: []const u8,
    mounted_paths: *std.StringHashMapUnmanaged(void),
    dep_owned: *std.ArrayListUnmanaged([]u8),
    dep_files: *std.ArrayListUnmanaged(fe_mod.VirtualFile),
) !void {
    if (source_modules.len == 0) {
        const vp = try std.fmt.allocPrint(allocator, "/__tpkg__/{s}.d.ts", .{dep_name});
        if (mounted_paths.contains(vp)) {
            allocator.free(vp);
            return;
        }
        const dt = try wrapAmbientModuleDtsAlloc(allocator, dep_name, dts_declarations);
        try dep_owned.append(allocator, vp);
        try dep_owned.append(allocator, dt);
        try mounted_paths.put(allocator, vp, {});
        try dep_files.append(allocator, .{ .path = vp, .content = dt });
        return;
    }

    var has_root_index = false;
    var entry_content: []const u8 = source_modules[0].content;
    const norm_entry_opt = if (entry_module.len > 0) try normalizeRelPosixPathAlloc(allocator, entry_module) else null;
    defer if (norm_entry_opt) |ne| allocator.free(ne);
    const effective_entry: []const u8 = norm_entry_opt orelse source_modules[0].path;

    for (source_modules) |m| {
        const norm_rel = (try normalizeRelPosixPathAlloc(allocator, m.path)) orelse continue;
        defer allocator.free(norm_rel);
        if (std.mem.eql(u8, norm_rel, "index.ts")) has_root_index = true;
        if (std.mem.eql(u8, norm_rel, effective_entry)) entry_content = m.content;

        const vp = try std.fmt.allocPrint(allocator, "/node_modules/{s}/{s}", .{ dep_name, norm_rel });
        if (mounted_paths.contains(vp)) {
            allocator.free(vp);
            continue;
        }
        const ct = try allocator.dupe(u8, stripBom(m.content));
        try dep_owned.append(allocator, vp);
        try dep_owned.append(allocator, ct);
        try mounted_paths.put(allocator, vp, {});
        try dep_files.append(allocator, .{ .path = vp, .content = ct });
    }

    if (!has_root_index) {
        const idx_vp = try std.fmt.allocPrint(allocator, "/node_modules/{s}/index.ts", .{dep_name});
        if (mounted_paths.contains(idx_vp)) {
            allocator.free(idx_vp);
            return;
        }
        const entry_no_ext = stripTsExt(effective_entry);
        const has_default = std.mem.indexOf(u8, entry_content, "export default") != null;
        const shim = if (has_default)
            try std.fmt.allocPrint(allocator, "export * from \"./{s}\";\nexport {{ default }} from \"./{s}\";\n", .{ entry_no_ext, entry_no_ext })
        else
            try std.fmt.allocPrint(allocator, "export * from \"./{s}\";\n", .{entry_no_ext});
        try dep_owned.append(allocator, idx_vp);
        try dep_owned.append(allocator, shim);
        try mounted_paths.put(allocator, idx_vp, {});
        try dep_files.append(allocator, .{ .path = idx_vp, .content = shim });
    }
}
