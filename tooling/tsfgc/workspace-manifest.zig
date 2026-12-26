// SPDX-License-Identifier: MIT
//! Workspace manifest resolution, target discovery, emit overrides, artifact naming,
//! and build summary JSON helpers extracted from `workspace-build.zig`.
const std = @import("std");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const aot_mod = @import("aot-linker.zig");
const aot_profile = @import("aot-profile.zig");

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
    static_module: ?[]u8 = null,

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
        if (self.static_module) |sm| allocator.free(sm);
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
    execution_tier: []u8,
    aot_profile: []u8,
    static_module: ?[]u8 = null,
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
    debug_symbols_path: ?[]u8 = null,
    shared_aot_path: ?[]u8 = null,
    shared_debug_symbols_path: ?[]u8 = null,
    watched_files: [][]u8 = &.{},
    timings: ju.StageTimingsNs = .{},

    pub fn deinit(self: *TargetBuildOutcome) void {
        self.allocator.free(self.name);
        self.allocator.free(self.project_dir);
        self.allocator.free(self.build_key);
        self.allocator.free(self.output_digest);
        self.allocator.free(self.reflection_mode);
        self.allocator.free(self.execution_tier);
        self.allocator.free(self.aot_profile);
        if (self.static_module) |sm| self.allocator.free(sm);
        if (self.abi_path) |p| self.allocator.free(p);
        if (self.tmeta_path) |p| self.allocator.free(p);
        if (self.bc_path) |p| self.allocator.free(p);
        if (self.tpkg_path) |p| self.allocator.free(p);
        if (self.zig_path) |p| self.allocator.free(p);
        if (self.dts_path) |p| self.allocator.free(p);
        if (self.aot_path) |p| self.allocator.free(p);
        if (self.pdb_path) |p| self.allocator.free(p);
        if (self.debug_symbols_path) |p| self.allocator.free(p);
        if (self.shared_aot_path) |p| self.allocator.free(p);
        if (self.shared_debug_symbols_path) |p| self.allocator.free(p);
        for (self.watched_files) |f| self.allocator.free(f);
        if (self.watched_files.len > 0) self.allocator.free(self.watched_files);
        self.* = undefined;
    }
};

pub fn parseManifestStaticModule(mf: std.json.ObjectMap) error{InvalidStaticModule}!?[]const u8 {
    const v = mf.get("staticModule") orelse return null;
    if (v != .string or !args_mod.isValidExplicitStaticSlug(v.string)) {
        return error.InvalidStaticModule;
    }
    return v.string;
}

pub fn resolveManifestAndRootAlloc(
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

pub fn parseManifestEmitOverride(
    mf: std.json.ObjectMap,
    force_cli_override: bool,
    default_emit_tbc: bool,
    default_emit_aot: bool,
    default_aot_mode: []const u8,
) struct { emit_tbc: bool, emit_aot: bool, aot_mode: []const u8 } {
    // A package explicitly declaring `"executionTier": "vm"` builds VM `.tbc` + `.tpkg` without
    // forcing LLVM AOT compilation, even when a workspace build passes `--aot` / `--emit tbc,hot-so`.
    if (mf.get("executionTier")) |etv| {
        if (etv == .string and std.mem.eql(u8, etv.string, "vm")) {
            return .{
                .emit_tbc = true,
                .emit_aot = false,
                .aot_mode = default_aot_mode,
            };
        }
    }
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

pub fn scanDepsMetadataFromManifest(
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

pub fn sanitizeArtifactStemAlloc(allocator: std.mem.Allocator, proj_name: []const u8) ![]u8 {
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

pub fn buildAotOutputPathWithEpochAlloc(
    allocator: std.mem.Allocator,
    out_dir: []const u8,
    proj_name: []const u8,
    target: []const u8,
    aot_mode: []const u8,
    watch_epoch: u64,
) ![]u8 {
    const stem = try sanitizeArtifactStemAlloc(allocator, proj_name);
    defer allocator.free(stem);
    const norm = aot_mod.normalizeTarget(target);
    const ext = aot_mod.aotOutputExt(norm, aot_mode);
    const eff_mode = aot_mod.effectiveAotMode(norm, aot_mode);
    const is_so = std.mem.eql(u8, eff_mode, "so") or std.mem.eql(u8, eff_mode, "hot-so");
    if (aot_mod.isElfTarget(norm) and is_so) {
        return std.fmt.allocPrint(allocator, "{s}/lib{s}.so", .{ out_dir, stem });
    }
    const is_dylib = std.mem.eql(u8, eff_mode, "dylib") or std.mem.eql(u8, eff_mode, "hot-dylib");
    if (aot_mod.isMacosArm64Target(norm) and is_dylib) {
        if (watch_epoch > 0) {
            return std.fmt.allocPrint(allocator, "{s}/lib{s}.{d}.dylib", .{ out_dir, stem, watch_epoch });
        }
        return std.fmt.allocPrint(allocator, "{s}/lib{s}.dylib", .{ out_dir, stem });
    }
    if (ext.len == 0) {
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ out_dir, stem });
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ out_dir, stem, ext });
}

pub fn buildAotOutputPathAlloc(
    allocator: std.mem.Allocator,
    out_dir: []const u8,
    proj_name: []const u8,
    target: []const u8,
    aot_mode: []const u8,
) ![]u8 {
    return buildAotOutputPathWithEpochAlloc(allocator, out_dir, proj_name, target, aot_mode, 0);
}

pub fn cacheArtifactExt(target: []const u8, aot_mode: []const u8) []const u8 {
    const ext = aot_mod.aotOutputExt(target, aot_mode);
    return if (ext.len == 0) "bin" else ext;
}

pub fn appendUniquePath(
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

pub fn appendNullableJsonStr(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, val: ?[]const u8) !void {
    if (val) |v| {
        try ju.appendJsonString(out, allocator, v);
    } else {
        try out.appendSlice(allocator, "null");
    }
}

pub fn appendSingleProjectSummaryJson(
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
    try out.appendSlice(allocator, ",\"executionTier\":");
    try ju.appendJsonString(out, allocator, res.execution_tier);
    try out.appendSlice(allocator, ",\"aotProfile\":");
    try ju.appendJsonString(out, allocator, res.aot_profile);
    if (res.static_module) |sm| {
        try out.appendSlice(allocator, ",\"staticModule\":");
        try ju.appendJsonString(out, allocator, sm);
    }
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
    try out.appendSlice(allocator, ",\"debugSymbolsPath\":");
    try appendNullableJsonStr(out, allocator, res.debug_symbols_path);
    if (res.shared_aot_path) |sp| {
        try out.appendSlice(allocator, ",\"sharedAotPath\":");
        try ju.appendJsonString(out, allocator, sp);
    }
    if (res.shared_debug_symbols_path) |sdp| {
        try out.appendSlice(allocator, ",\"sharedDebugSymbolsPath\":");
        try ju.appendJsonString(out, allocator, sdp);
    }
    try out.append(allocator, '}');
    if (include_timings) {
        try out.appendSlice(allocator, ",\"timingsMs\":");
        try res.timings.appendJson(out, allocator);
    }
    try out.appendSlice(allocator, "}\n");
}

pub fn loadWorkspaceTargetsAlloc(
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
    const root_prof_cli_override = opts.profile_explicit or !std.mem.eql(u8, opts.profile, "release");
    const root_prof_resolved = aot_profile.resolveProfileFromManifestWithExplicit(root_mf, opts.profile, root_prof_cli_override) catch {
        try ju.writeStderr(io, "r12-aot-profile-invalid: aotProfile in tsfg.project.json must be \"dev-hotreload\", \"release-patchable\", or \"release-lto\"\n");
        return error.InvalidManifest;
    };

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

            const sub_static_mod = parseManifestStaticModule(smf) catch {
                try ju.writeStderr(io, "r12-static-module-invalid: staticModule in member tsfg.project.json must be a valid C identifier [A-Za-z_][A-Za-z0-9_]*\n");
                return error.InvalidManifest;
            };
            const owned_static_mod: ?[]u8 = if (sub_static_mod) |sm| try allocator.dupe(u8, sm) else null;
            errdefer if (owned_static_mod) |sm| allocator.free(sm);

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

            const sub_prof = if (root_prof_cli_override)
                root_prof_resolved
            else (aot_profile.parseManifestAotProfile(smf) catch {
                try ju.writeStderr(io, "r12-aot-profile-invalid: aotProfile in member tsfg.project.json must be \"dev-hotreload\", \"release-patchable\", or \"release-lto\"\n");
                return error.InvalidManifest;
            }) orelse root_prof_resolved;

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
                .profile = try allocator.dupe(u8, sub_prof.asStr()),
                .static_module = owned_static_mod,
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

                const obj_static_mod = (parseManifestStaticModule(obj) catch {
                    try ju.writeStderr(io, "r12-static-module-invalid: staticModule in target entry must be a valid C identifier [A-Za-z_][A-Za-z0-9_]*\n");
                    return error.InvalidManifest;
                }) orelse (parseManifestStaticModule(smf) catch {
                    try ju.writeStderr(io, "r12-static-module-invalid: staticModule in member tsfg.project.json must be a valid C identifier [A-Za-z_][A-Za-z0-9_]*\n");
                    return error.InvalidManifest;
                });
                const owned_static_mod: ?[]u8 = if (obj_static_mod) |sm| try allocator.dupe(u8, sm) else null;
                errdefer if (owned_static_mod) |sm| allocator.free(sm);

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

                const obj_prof = if (root_prof_cli_override)
                    root_prof_resolved
                else (aot_profile.parseManifestAotProfile(obj) catch {
                    try ju.writeStderr(io, "r12-aot-profile-invalid: aotProfile in target entry must be \"dev-hotreload\", \"release-patchable\", or \"release-lto\"\n");
                    return error.InvalidManifest;
                }) orelse (aot_profile.parseManifestAotProfile(smf) catch {
                    try ju.writeStderr(io, "r12-aot-profile-invalid: aotProfile in member tsfg.project.json must be \"dev-hotreload\", \"release-patchable\", or \"release-lto\"\n");
                    return error.InvalidManifest;
                }) orelse root_prof_resolved;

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
                    .profile = try allocator.dupe(u8, obj_prof.asStr()),
                    .static_module = owned_static_mod,
                });
            } else {
                // Inline target inside root tsfg.project.json `"targets"` array
                const name_s = if (obj.get("name")) |nv| (if (nv == .string and nv.string.len > 0) nv.string else "target") else "target";
                const stem_s = try sanitizeArtifactStemAlloc(allocator, name_s);
                defer allocator.free(stem_s);
                const emit_ov = parseManifestEmitOverride(obj, cli_force_emit, root_emit.emit_tbc, root_emit.emit_aot, root_emit.aot_mode);
                const inline_static_mod = parseManifestStaticModule(obj) catch {
                    try ju.writeStderr(io, "r12-static-module-invalid: staticModule in inline target must be a valid C identifier [A-Za-z_][A-Za-z0-9_]*\n");
                    return error.InvalidManifest;
                };
                const owned_static_mod: ?[]u8 = if (inline_static_mod) |sm| try allocator.dupe(u8, sm) else null;
                errdefer if (owned_static_mod) |sm| allocator.free(sm);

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

                const inline_prof = if (root_prof_cli_override)
                    root_prof_resolved
                else (aot_profile.parseManifestAotProfile(obj) catch {
                    try ju.writeStderr(io, "r12-aot-profile-invalid: aotProfile in inline target must be \"dev-hotreload\", \"release-patchable\", or \"release-lto\"\n");
                    return error.InvalidManifest;
                }) orelse root_prof_resolved;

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
                    .profile = try allocator.dupe(u8, inline_prof.asStr()),
                    .static_module = owned_static_mod,
                });
            }
        }
    }

    const norm_target = aot_mod.normalizeTarget(opts.target);
    for (targets.items) |*t| {
        const eff_mode = aot_mod.effectiveAotMode(norm_target, t.aot_mode);
        if (t.emit_aot and args_mod.isIosTarget(norm_target) and !args_mod.isModeAllowedForTarget(norm_target, eff_mode)) {
            const em = try std.fmt.allocPrint(
                allocator,
                "tsfgc build: App Store compliance violation: workspace target '{s}' forbids --mode '{s}' for --target '{s}' (only --mode static-obj or obj is permitted on iOS; use static AOT + .tbc/.tpak)\n",
                .{ t.name, eff_mode, norm_target },
            );
            defer allocator.free(em);
            try ju.writeStderr(io, em);
            return error.IosDynamicCodeForbidden;
        }
    }

    // Reject duplicate resolved static-obj slugs across targets within a workspace build.
    var seen_slugs = std.StringHashMapUnmanaged([]const u8).empty;
    defer {
        var sit = seen_slugs.keyIterator();
        while (sit.next()) |kp| allocator.free(kp.*);
        seen_slugs.deinit(allocator);
    }
    for (targets.items) |*t| {
        const is_static_obj = t.emit_aot and std.mem.eql(u8, aot_mod.effectiveAotMode(norm_target, t.aot_mode), "static-obj");
        if (!is_static_obj) continue;
        const resolved_slug = if (t.static_module) |sm|
            try allocator.dupe(u8, sm)
        else
            try aot_mod.sanitizeStaticSlugAlloc(allocator, t.name);
        errdefer allocator.free(resolved_slug);
        if (seen_slugs.get(resolved_slug)) |prev_name| {
            const em = try std.fmt.allocPrint(
                allocator,
                "r12-static-module-collision: workspace targets '{s}' and '{s}' both resolve to static-obj slug '{s}' (set distinct \"staticModule\" in tsfg.project.json)\n",
                .{ prev_name, t.name, resolved_slug },
            );
            defer allocator.free(em);
            try ju.writeStderr(io, em);
            return error.DuplicateStaticModuleSlug;
        }
        try seen_slugs.put(allocator, resolved_slug, t.name);
    }

    return try targets.toOwnedSlice(allocator);
}

pub fn readTargetManifestForWatchAlloc(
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
