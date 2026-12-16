// SPDX-License-Identifier: MIT
//! Content-addressed `.tsfg-cache/` build key hashing, cache load/store, and output
//! digest helpers extracted from `workspace-build.zig`.
const std = @import("std");
const ju = @import("json-util.zig");
const pkg_deps = @import("pkg-deps.zig");
const aot_profile = @import("aot-profile.zig");

pub const BuildKey = struct {
    hex: [64]u8,
    prefixed: []u8,
};

pub const CachedBuildArtifacts = struct {
    abi_bytes: []u8 = &.{},
    tmeta_bytes: []u8 = &.{},
    bc_bytes: []u8 = &.{},
    tpkg_bytes: []u8 = &.{},
    zig_bindings: []u8 = &.{},
    dts_text: []u8 = &.{},
    cached_aot_bytes: []u8 = &.{},
    cached_pdb_bytes: []u8 = &.{},
    cached_debug_symbols_bytes: []u8 = &.{},
    cached_shared_aot_bytes: []u8 = &.{},
    cached_shared_debug_symbols_bytes: []u8 = &.{},

    pub fn deinit(self: *CachedBuildArtifacts, allocator: std.mem.Allocator) void {
        if (self.abi_bytes.len > 0) allocator.free(self.abi_bytes);
        if (self.tmeta_bytes.len > 0) allocator.free(self.tmeta_bytes);
        if (self.bc_bytes.len > 0) allocator.free(self.bc_bytes);
        if (self.tpkg_bytes.len > 0) allocator.free(self.tpkg_bytes);
        if (self.zig_bindings.len > 0) allocator.free(self.zig_bindings);
        if (self.dts_text.len > 0) allocator.free(self.dts_text);
        if (self.cached_aot_bytes.len > 0) allocator.free(self.cached_aot_bytes);
        if (self.cached_pdb_bytes.len > 0) allocator.free(self.cached_pdb_bytes);
        if (self.cached_debug_symbols_bytes.len > 0) allocator.free(self.cached_debug_symbols_bytes);
        if (self.cached_shared_aot_bytes.len > 0) allocator.free(self.cached_shared_aot_bytes);
        if (self.cached_shared_debug_symbols_bytes.len > 0) allocator.free(self.cached_shared_debug_symbols_bytes);
        self.* = .{};
    }
};

pub fn computeBuildKeyFullAlloc(
    allocator: std.mem.Allocator,
    manifest_raw: []const u8,
    refl_mode: []const u8,
    execution_tier: []const u8,
    vm_tier_directives: []const u8,
    emit_tbc: bool,
    emit_aot: bool,
    target: []const u8,
    eff_aot_mode: []const u8,
    profile: []const u8,
    web_threading: []const u8,
    static_module_slug: ?[]const u8,
    aot_output_basename: ?[]const u8,
    dep_digests: []const []const u8,
    pkg_source_modules: []const pkg_deps.SourceModule,
) !BuildKey {
    const resolved_prof = aot_profile.resolveProfileString(profile, false);
    var key_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    key_hasher.update("tsfg-pkg-build-v6\x00");
    key_hasher.update(manifest_raw);
    key_hasher.update("\x00");
    key_hasher.update(refl_mode);
    key_hasher.update("\x00");
    key_hasher.update(execution_tier);
    key_hasher.update("\x00");
    key_hasher.update(vm_tier_directives);
    key_hasher.update("\x00");
    key_hasher.update(resolved_prof.cacheKeySalt());
    key_hasher.update("\x00");
    key_hasher.update(target);
    key_hasher.update("\x00");
    if (std.mem.eql(u8, target, "wasm32-web")) {
        key_hasher.update("web_threading=");
        key_hasher.update(web_threading);
        key_hasher.update("\x00");
    }
    key_hasher.update(if (emit_tbc) "tbc=1\x00" else "tbc=0\x00");
    if (emit_aot) {
        key_hasher.update("aot=1\x00");
        key_hasher.update(target);
        key_hasher.update("\x00");
        key_hasher.update(eff_aot_mode);
        key_hasher.update("\x00");
        key_hasher.update(resolved_prof.asStr());
        key_hasher.update("\x00");
        if (static_module_slug) |slug| {
            key_hasher.update("static_module=");
            key_hasher.update(slug);
            key_hasher.update("\x00");
        }
        if (aot_output_basename) |bn| {
            if (bn.len > 0) {
                key_hasher.update("aot_basename=");
                key_hasher.update(bn);
                key_hasher.update("\x00");
            }
        }
    } else {
        key_hasher.update("aot=0\x00");
    }
    for (dep_digests) |d| {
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
    const prefixed = try std.fmt.allocPrint(allocator, "sha256:{s}", .{key_hex});
    return .{ .hex = key_hex, .prefixed = prefixed };
}

pub fn computeBuildKeyWithStaticSlugAlloc(
    allocator: std.mem.Allocator,
    manifest_raw: []const u8,
    refl_mode: []const u8,
    execution_tier: []const u8,
    vm_tier_directives: []const u8,
    emit_tbc: bool,
    emit_aot: bool,
    target: []const u8,
    eff_aot_mode: []const u8,
    profile: []const u8,
    web_threading: []const u8,
    static_module_slug: ?[]const u8,
    dep_digests: []const []const u8,
    pkg_source_modules: []const pkg_deps.SourceModule,
) !BuildKey {
    return computeBuildKeyFullAlloc(
        allocator,
        manifest_raw,
        refl_mode,
        execution_tier,
        vm_tier_directives,
        emit_tbc,
        emit_aot,
        target,
        eff_aot_mode,
        profile,
        web_threading,
        static_module_slug,
        null,
        dep_digests,
        pkg_source_modules,
    );
}

pub fn computeBuildKeyWithThreadingAlloc(
    allocator: std.mem.Allocator,
    manifest_raw: []const u8,
    refl_mode: []const u8,
    execution_tier: []const u8,
    vm_tier_directives: []const u8,
    emit_tbc: bool,
    emit_aot: bool,
    target: []const u8,
    eff_aot_mode: []const u8,
    profile: []const u8,
    web_threading: []const u8,
    dep_digests: []const []const u8,
    pkg_source_modules: []const pkg_deps.SourceModule,
) !BuildKey {
    return computeBuildKeyWithStaticSlugAlloc(
        allocator,
        manifest_raw,
        refl_mode,
        execution_tier,
        vm_tier_directives,
        emit_tbc,
        emit_aot,
        target,
        eff_aot_mode,
        profile,
        web_threading,
        null,
        dep_digests,
        pkg_source_modules,
    );
}

pub fn computeBuildKeyAlloc(
    allocator: std.mem.Allocator,
    manifest_raw: []const u8,
    refl_mode: []const u8,
    execution_tier: []const u8,
    vm_tier_directives: []const u8,
    emit_tbc: bool,
    emit_aot: bool,
    target: []const u8,
    eff_aot_mode: []const u8,
    profile: []const u8,
    dep_digests: []const []const u8,
    pkg_source_modules: []const pkg_deps.SourceModule,
) !BuildKey {
    return computeBuildKeyWithThreadingAlloc(
        allocator,
        manifest_raw,
        refl_mode,
        execution_tier,
        vm_tier_directives,
        emit_tbc,
        emit_aot,
        target,
        eff_aot_mode,
        profile,
        "auto",
        dep_digests,
        pkg_source_modules,
    );
}

pub fn tryLoadCachedArtifacts(
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_file: []const u8,
    cache_aot_file: []const u8,
    cache_pdb_file: []const u8,
    cache_debug_file: ?[]const u8,
    cache_shared_aot_file: ?[]const u8,
    cache_shared_debug_file: ?[]const u8,
    build_key: []const u8,
    emit_tbc: bool,
    emit_aot: bool,
    artifacts: *CachedBuildArtifacts,
) bool {
    if (!ju.fileExists(io, cache_file)) return false;
    const craw = ju.readFileAlloc(allocator, io, cache_file, 32 * 1024 * 1024) catch return false;
    defer allocator.free(craw);
    const cp = std.json.parseFromSlice(std.json.Value, allocator, craw, .{}) catch return false;
    defer cp.deinit();
    if (cp.value != .object) return false;
    const co = cp.value.object;
    const ck = co.get("buildKey");
    if (ck == null or ck.? != .string or !std.mem.eql(u8, ck.?.string, build_key)) return false;

    var tmp = CachedBuildArtifacts{};
    var committed = false;
    defer if (!committed) tmp.deinit(allocator);

    var decode_ok = true;
    if (co.get("abiBase64")) |v| if (v == .string and v.string.len > 0) {
        if (ju.base64DecodeAlloc(allocator, v.string)) |b| tmp.abi_bytes = b else |_| decode_ok = false;
    };
    if (decode_ok) if (co.get("tmetaBase64")) |v| if (v == .string and v.string.len > 0) {
        if (ju.base64DecodeAlloc(allocator, v.string)) |b| tmp.tmeta_bytes = b else |_| decode_ok = false;
    };
    if (decode_ok) if (co.get("bytecodeBase64")) |v| if (v == .string and v.string.len > 0) {
        if (ju.base64DecodeAlloc(allocator, v.string)) |b| tmp.bc_bytes = b else |_| decode_ok = false;
    };
    if (decode_ok) if (co.get("tpkgBase64")) |v| if (v == .string and v.string.len > 0) {
        if (ju.base64DecodeAlloc(allocator, v.string)) |b| tmp.tpkg_bytes = b else |_| decode_ok = false;
    };
    if (decode_ok) if (co.get("zigBindings")) |v| if (v == .string) {
        if (allocator.dupe(u8, v.string)) |b| tmp.zig_bindings = b else |_| decode_ok = false;
    };
    if (decode_ok) if (co.get("dtsDeclarations")) |v| if (v == .string) {
        if (allocator.dupe(u8, v.string)) |b| tmp.dts_text = b else |_| decode_ok = false;
    };

    const tbc_ok = decode_ok and (!emit_tbc or (tmp.bc_bytes.len > 0 and tmp.tpkg_bytes.len > 0));
    var aot_ok = decode_ok and !emit_aot;
    if (decode_ok and emit_aot and ju.fileExists(io, cache_aot_file)) {
        if (ju.readFileAlloc(allocator, io, cache_aot_file, 128 * 1024 * 1024)) |ab| {
            const expected_sha = if (co.get("aotSha256")) |sv| (if (sv == .string) sv.string else "") else "";
            const actual_sha = ju.sha256PrefixedAlloc(allocator, ab) catch null;
            defer if (actual_sha) |s| allocator.free(s);
            if (expected_sha.len > 0 and actual_sha != null and std.mem.eql(u8, expected_sha, actual_sha.?)) {
                tmp.cached_aot_bytes = ab;
                aot_ok = true;
                if (ju.fileExists(io, cache_pdb_file)) {
                    tmp.cached_pdb_bytes = ju.readFileAlloc(allocator, io, cache_pdb_file, 128 * 1024 * 1024) catch &.{};
                }
                if (cache_debug_file) |cdf| {
                    if (ju.fileExists(io, cdf)) {
                        tmp.cached_debug_symbols_bytes = ju.readFileAlloc(allocator, io, cdf, 128 * 1024 * 1024) catch &.{};
                    }
                }
                if (cache_shared_aot_file) |csaf| {
                    const expected_shared_sha = if (co.get("sharedAotSha256")) |sv| (if (sv == .string) sv.string else "") else "";
                    if (expected_shared_sha.len == 0 or !ju.fileExists(io, csaf)) {
                        aot_ok = false;
                    } else if (ju.readFileAlloc(allocator, io, csaf, 128 * 1024 * 1024)) |sab| {
                        const actual_shared_sha = ju.sha256PrefixedAlloc(allocator, sab) catch null;
                        defer if (actual_shared_sha) |s| allocator.free(s);
                        if (actual_shared_sha != null and std.mem.eql(u8, expected_shared_sha, actual_shared_sha.?)) {
                            tmp.cached_shared_aot_bytes = sab;
                            if (cache_shared_debug_file) |csdf| {
                                if (ju.fileExists(io, csdf)) {
                                    tmp.cached_shared_debug_symbols_bytes = ju.readFileAlloc(allocator, io, csdf, 128 * 1024 * 1024) catch &.{};
                                }
                            }
                        } else {
                            allocator.free(sab);
                            aot_ok = false;
                        }
                    } else |_| {
                        aot_ok = false;
                    }
                }
            } else {
                allocator.free(ab);
            }
        } else |_| {}
    }

    if (tbc_ok and aot_ok) {
        artifacts.* = tmp;
        committed = true;
        return true;
    }
    return false;
}

pub fn writeCacheManifest(
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_file: []const u8,
    build_key: []const u8,
    artifacts: *const CachedBuildArtifacts,
    aot_sha: ?[]const u8,
    shared_aot_sha: ?[]const u8,
) !void {
    const abi_b64 = try ju.base64EncodeAlloc(allocator, artifacts.abi_bytes);
    defer allocator.free(abi_b64);
    const tm_b64 = try ju.base64EncodeAlloc(allocator, artifacts.tmeta_bytes);
    defer allocator.free(tm_b64);
    const bc_b64 = try ju.base64EncodeAlloc(allocator, artifacts.bc_bytes);
    defer allocator.free(bc_b64);
    const tp_b64 = try ju.base64EncodeAlloc(allocator, artifacts.tpkg_bytes);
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
    try ju.appendJsonString(&cache_json, allocator, artifacts.zig_bindings);
    try cache_json.appendSlice(allocator, ",\"dtsDeclarations\":");
    try ju.appendJsonString(&cache_json, allocator, artifacts.dts_text);
    if (aot_sha) |as| {
        try cache_json.appendSlice(allocator, ",\"aotSha256\":");
        try ju.appendJsonString(&cache_json, allocator, as);
    }
    if (shared_aot_sha) |sas| {
        try cache_json.appendSlice(allocator, ",\"sharedAotSha256\":");
        try ju.appendJsonString(&cache_json, allocator, sas);
    }
    try cache_json.append(allocator, '}');
    try ju.writeFileBytes(io, cache_file, cache_json.items);
}

pub fn computeOutputDigestAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    artifacts: *const CachedBuildArtifacts,
    emit_tbc: bool,
    aot_path: ?[]const u8,
) ![]u8 {
    var out_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    out_hasher.update(artifacts.abi_bytes);
    out_hasher.update(artifacts.tmeta_bytes);
    out_hasher.update(artifacts.bc_bytes);
    out_hasher.update(artifacts.tpkg_bytes);
    out_hasher.update(artifacts.zig_bindings);
    if (!emit_tbc and aot_path != null) {
        if (ju.readFileAlloc(allocator, io, aot_path.?, 128 * 1024 * 1024)) |ab| {
            defer allocator.free(ab);
            out_hasher.update(ab);
        } else |_| {}
    }
    var out_raw: [32]u8 = undefined;
    out_hasher.final(&out_raw);
    const out_hex = std.fmt.bytesToHex(out_raw, .lower);
    return std.fmt.allocPrint(allocator, "sha256:{s}", .{out_hex});
}
