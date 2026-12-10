// SPDX-License-Identifier: MIT
//! Native Project Builder (`tsfgc build`) and Precompiled Package Manager (`tsfgc pkg`).
//! Handles `tsfg.project.json`, dependency topology & `.tpkg` verification, content-addressed
//! incremental build cache (`.tsfg-cache/`), canonical `.tsfgabi`/`.tmeta`/`.tbc`/`.tpkg` sealing.
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");
const fe_mod = @import("frontend-client.zig");
const core_mod = @import("core-ir-bridge.zig");
const aot_mod = @import("aot-linker.zig");

pub const LoadedTpkg = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    version: []u8,
    abi_hash: []u8,
    contract_set_id: []u8,
    digest: []u8,
    dts_declarations: []u8,
    zig_bindings: []u8,
    exports: [][]u8,
    bytecode: []u8,
    abi_bytes: []u8,
    tmeta_bytes: []u8,

    pub fn deinit(self: *LoadedTpkg) void {
        self.allocator.free(self.name);
        self.allocator.free(self.version);
        self.allocator.free(self.abi_hash);
        self.allocator.free(self.contract_set_id);
        self.allocator.free(self.digest);
        self.allocator.free(self.dts_declarations);
        self.allocator.free(self.zig_bindings);
        for (self.exports) |e| self.allocator.free(e);
        self.allocator.free(self.exports);
        self.allocator.free(self.bytecode);
        self.allocator.free(self.abi_bytes);
        self.allocator.free(self.tmeta_bytes);
        self.* = undefined;
    }
};

/// Verify and load a standalone `.tpkg` archive (100% compatible with `tooling/project/packager.mjs`).
pub fn loadAndVerifyTpkg(
    allocator: std.mem.Allocator,
    raw_bytes: []const u8,
    expected_abi_hash: ?[]const u8,
    expected_contract_set: ?[]const u8,
) !LoadedTpkg {
    const env_parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_bytes, .{}) catch return error.TpkgMalformed;
    defer env_parsed.deinit();
    if (env_parsed.value != .object) return error.TpkgMalformed;
    const env = env_parsed.value.object;

    const fam = env.get("family") orelse return error.TpkgVersion;
    const ver = env.get("version") orelse return error.TpkgVersion;
    const pay_v = env.get("payload") orelse return error.TpkgVersion;
    const dig_v = env.get("digest") orelse return error.TpkgTampered;
    if (fam != .string or !std.mem.eql(u8, fam.string, "tsfg.package")) return error.TpkgVersion;
    if (ver != .integer or ver.integer != 1) return error.TpkgVersion;
    if (pay_v != .string or dig_v != .string) return error.TpkgMalformed;

    const actual_digest = try ju.sha256PrefixedAlloc(allocator, pay_v.string);
    defer allocator.free(actual_digest);
    if (!std.mem.eql(u8, actual_digest, dig_v.string)) return error.TpkgTampered;

    const pay_parsed = std.json.parseFromSlice(std.json.Value, allocator, pay_v.string, .{}) catch return error.TpkgMalformed;
    defer pay_parsed.deinit();
    if (pay_parsed.value != .object) return error.TpkgMalformed;
    const pay = pay_parsed.value.object;

    const name_v = pay.get("name") orelse return error.TpkgMalformed;
    const ver_v = pay.get("version") orelse return error.TpkgMalformed;
    const abi_hash_v = pay.get("abiHash") orelse return error.TpkgMalformed;
    const csid_v = pay.get("contractSetId") orelse return error.TpkgMalformed;
    const bc_b64_v = pay.get("bytecodeBase64") orelse return error.TpkgMalformed;
    const abi_b64_v = pay.get("abiBase64") orelse return error.TpkgMalformed;
    const tm_b64_v = pay.get("tmetaBase64") orelse return error.TpkgMalformed;

    if (name_v != .string or ver_v != .string or abi_hash_v != .string or csid_v != .string or
        bc_b64_v != .string or abi_b64_v != .string or tm_b64_v != .string)
    {
        return error.TpkgMalformed;
    }

    if (expected_contract_set) |ecs| {
        if (!std.mem.eql(u8, csid_v.string, ecs)) return error.TpkgContractSetMismatch;
    }
    if (expected_abi_hash) |eah| {
        if (!std.mem.eql(u8, abi_hash_v.string, eah)) return error.TpkgAbiHashMismatch;
    }

    const bc_bytes = try ju.base64DecodeAlloc(allocator, bc_b64_v.string);
    errdefer allocator.free(bc_bytes);
    if (bc_bytes.len < 8 or !std.mem.eql(u8, bc_bytes[0..8], "TSFGR05B")) return error.TpkgBadBytecode;

    const abi_bytes = try ju.base64DecodeAlloc(allocator, abi_b64_v.string);
    errdefer allocator.free(abi_bytes);
    const tmeta_bytes = try ju.base64DecodeAlloc(allocator, tm_b64_v.string);
    errdefer allocator.free(tmeta_bytes);

    var exports_list: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (exports_list.items) |e| allocator.free(e);
        exports_list.deinit(allocator);
    }
    if (pay.get("exports")) |ev| {
        if (ev == .array) {
            for (ev.array.items) |it| {
                if (it == .string) try exports_list.append(allocator, try allocator.dupe(u8, it.string));
            }
        }
    }

    const dts_s = if (pay.get("dtsDeclarations")) |v| (if (v == .string) v.string else "") else "";
    const zig_s = if (pay.get("zigBindings")) |v| (if (v == .string) v.string else "") else "";

    return LoadedTpkg{
        .allocator = allocator,
        .name = try allocator.dupe(u8, name_v.string),
        .version = try allocator.dupe(u8, ver_v.string),
        .abi_hash = try allocator.dupe(u8, abi_hash_v.string),
        .contract_set_id = try allocator.dupe(u8, csid_v.string),
        .digest = try allocator.dupe(u8, dig_v.string),
        .dts_declarations = try allocator.dupe(u8, dts_s),
        .zig_bindings = try allocator.dupe(u8, zig_s),
        .exports = try exports_list.toOwnedSlice(allocator),
        .bytecode = bc_bytes,
        .abi_bytes = abi_bytes,
        .tmeta_bytes = tmeta_bytes,
    };
}

pub fn inspectTpkgAlloc(
    allocator: std.mem.Allocator,
    raw_bytes: []const u8,
    expected_abi_hash: ?[]const u8,
    expected_contract_set: ?[]const u8,
) ![]u8 {
    var pkg = try loadAndVerifyTpkg(allocator, raw_bytes, expected_abi_hash, expected_contract_set);
    defer pkg.deinit();

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"name\":");
    try ju.appendJsonString(&out, allocator, pkg.name);
    try out.appendSlice(allocator, ",\"version\":");
    try ju.appendJsonString(&out, allocator, pkg.version);
    try out.appendSlice(allocator, ",\"abiHash\":");
    try ju.appendJsonString(&out, allocator, pkg.abi_hash);
    try out.appendSlice(allocator, ",\"contractSetId\":");
    try ju.appendJsonString(&out, allocator, pkg.contract_set_id);
    try out.appendSlice(allocator, ",\"digest\":");
    try ju.appendJsonString(&out, allocator, pkg.digest);
    try out.appendSlice(allocator, ",\"exports\":[");
    for (pkg.exports, 0..) |e, i| {
        if (i > 0) try out.append(allocator, ',');
        try ju.appendJsonString(&out, allocator, e);
    }
    try out.print(allocator, "],\"bytecodeBytes\":{d}}}", .{pkg.bytecode.len});
    return out.toOwnedSlice(allocator);
}

pub fn sealTpkgAlloc(
    allocator: std.mem.Allocator,
    name: []const u8,
    version: []const u8,
    abi_hash: []const u8,
    abi_bytes: []const u8,
    tmeta_bytes: []const u8,
    bytecode_bytes: []const u8,
    exports: []const []const u8,
    dts_declarations: []const u8,
    zig_bindings: []const u8,
) !struct { bytes: []u8, digest: []u8 } {
    const abi_b64 = try ju.base64EncodeAlloc(allocator, abi_bytes);
    defer allocator.free(abi_b64);
    const tmeta_b64 = try ju.base64EncodeAlloc(allocator, tmeta_bytes);
    defer allocator.free(tmeta_b64);
    const bc_b64 = try ju.base64EncodeAlloc(allocator, bytecode_bytes);
    defer allocator.free(bc_b64);

    // Build canonical sorted-key payload JSON matching `sealLocalPackage`
    const sorted_exports = try allocator.alloc([]const u8, exports.len);
    defer allocator.free(sorted_exports);
    @memcpy(sorted_exports, exports);
    std.mem.sort([]const u8, sorted_exports, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    const empty_tmpl_digest = try ju.sha256PrefixedAlloc(allocator, "[]");
    defer allocator.free(empty_tmpl_digest);

    var pay: std.ArrayListUnmanaged(u8) = .empty;
    defer pay.deinit(allocator);
    try pay.appendSlice(allocator, "{\"abiBase64\":");
    try ju.appendJsonString(&pay, allocator, abi_b64);
    try pay.appendSlice(allocator, ",\"abiHash\":");
    try ju.appendJsonString(&pay, allocator, abi_hash);
    try pay.appendSlice(allocator, ",\"bytecodeBase64\":");
    try ju.appendJsonString(&pay, allocator, bc_b64);
    try pay.appendSlice(allocator, ",\"contractSetId\":");
    try ju.appendJsonString(&pay, allocator, rt.r04_identity.CURRENT_CONTRACT_SET_ID);
    try pay.appendSlice(allocator, ",\"dtsDeclarations\":");
    try ju.appendJsonString(&pay, allocator, dts_declarations);
    try pay.appendSlice(allocator, ",\"exportEffects\":{},\"exports\":[");
    for (sorted_exports, 0..) |e, i| {
        if (i > 0) try pay.append(allocator, ',');
        try ju.appendJsonString(&pay, allocator, e);
    }
    try pay.appendSlice(allocator, "],\"format\":\"tsfg.package\",\"formatVersion\":1,\"genericTemplates\":[],\"genericTemplatesDigest\":");
    try ju.appendJsonString(&pay, allocator, empty_tmpl_digest);
    try pay.appendSlice(allocator, ",\"hirProgram\":null,\"name\":");
    try ju.appendJsonString(&pay, allocator, name);
    try pay.print(
        allocator,
        ",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"{s}\",\"triple\":\"{s}\"}},\"tmetaBase64\":",
        .{ rt.r04_identity.WINDOWS_X64_DATALAYOUT, rt.r04_identity.TARGET_NAME, rt.r04_identity.TARGET_TRIPLE },
    );
    try ju.appendJsonString(&pay, allocator, tmeta_b64);
    try pay.appendSlice(allocator, ",\"version\":");
    try ju.appendJsonString(&pay, allocator, version);
    try pay.appendSlice(allocator, ",\"zigBindings\":");
    try ju.appendJsonString(&pay, allocator, zig_bindings);
    try pay.append(allocator, '}');

    const digest = try ju.sha256PrefixedAlloc(allocator, pay.items);
    errdefer allocator.free(digest);

    var env: std.ArrayListUnmanaged(u8) = .empty;
    errdefer env.deinit(allocator);
    try env.appendSlice(allocator, "{\"digest\":");
    try ju.appendJsonString(&env, allocator, digest);
    try env.appendSlice(allocator, ",\"family\":\"tsfg.package\",\"payload\":");
    try ju.appendJsonString(&env, allocator, pay.items);
    try env.appendSlice(allocator, ",\"version\":1}");

    return .{
        .bytes = try env.toOwnedSlice(allocator),
        .digest = digest,
    };
}

fn buildCanonicalAbiEnvelopeAlloc(allocator: std.mem.Allocator, project_name: []const u8) !struct { bytes: []u8, abi_hash: []u8 } {
    const core_json = try std.fmt.allocPrint(
        allocator,
        "{{\"callingConvention\":\"win64_c\",\"functions\":[],\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"{s}\",\"triple\":\"{s}\"}},\"types\":[]}}",
        .{ rt.r04_identity.WINDOWS_X64_DATALAYOUT, rt.r04_identity.TARGET_NAME, rt.r04_identity.TARGET_TRIPLE },
    );
    defer allocator.free(core_json);
    const ah_buf = rt.r04_identity.abiHashFromCanonical(core_json);
    const abi_hash = try allocator.dupe(u8, &ah_buf);
    errdefer allocator.free(abi_hash);

    const mod_id_buf = rt.r04_identity.sha256Parts(&.{ "mod:", project_name });
    var pay: std.ArrayListUnmanaged(u8) = .empty;
    defer pay.deinit(allocator);
    try pay.print(
        allocator,
        "{{\"abiHash\":\"{s}\",\"callingConvention\":\"win64_c\",\"contractSetId\":\"{s}\",\"functions\":[],\"handleLayout\":{{\"align\":4,\"fields\":[{{\"name\":\"index\",\"offset\":0,\"type\":\"u32\"}},{{\"name\":\"generation\",\"offset\":4,\"type\":\"u32\"}}],\"size\":8,\"stride\":8}},\"moduleId\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"{s}\",\"triple\":\"{s}\"}},\"types\":[]}}",
        .{
            abi_hash,
            rt.r04_identity.CURRENT_CONTRACT_SET_ID,
            mod_id_buf,
            rt.r04_identity.WINDOWS_X64_DATALAYOUT,
            rt.r04_identity.TARGET_NAME,
            rt.r04_identity.TARGET_TRIPLE,
        },
    );

    const p_hash = rt.r04_identity.payloadHash("tsfg.abi", "1", pay.items);
    var env: std.ArrayListUnmanaged(u8) = .empty;
    errdefer env.deinit(allocator);
    try env.appendSlice(allocator, "{\"family\":\"tsfg.abi\",\"payload\":");
    try ju.appendJsonString(&env, allocator, pay.items);
    try env.print(
        allocator,
        ",\"payloadHash\":\"{s}\",\"schemaHash\":\"{s}\",\"version\":1}}\n",
        .{ p_hash, rt.r04_identity.SCHEMA_ABI },
    );
    return .{ .bytes = try env.toOwnedSlice(allocator), .abi_hash = abi_hash };
}

fn buildCanonicalTmetaEnvelopeAlloc(
    allocator: std.mem.Allocator,
    project_name: []const u8,
    abi_hash: []const u8,
) ![]u8 {
    const core_json = try std.fmt.allocPrint(
        allocator,
        "{{\"abiHash\":\"{s}\",\"components\":[],\"functions\":[],\"queries\":[],\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"{s}\",\"triple\":\"{s}\"}},\"types\":[]}}",
        .{ abi_hash, rt.r04_identity.WINDOWS_X64_DATALAYOUT, rt.r04_identity.TARGET_NAME, rt.r04_identity.TARGET_TRIPLE },
    );
    defer allocator.free(core_json);
    const refl = rt.r04_identity.reflectionDigestFromCanonical(core_json);
    const input_id = rt.r04_identity.sha256Parts(&.{ "input:", project_name });

    var pay: std.ArrayListUnmanaged(u8) = .empty;
    defer pay.deinit(allocator);
    try pay.print(
        allocator,
        "{{\"abiHash\":\"{s}\",\"components\":[],\"contractSetId\":\"{s}\",\"functions\":[],\"inputIdentity\":\"{s}\",\"queries\":[],\"reflectionDigest\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"{s}\",\"triple\":\"{s}\"}},\"types\":[]}}",
        .{
            abi_hash,
            rt.r04_identity.CURRENT_CONTRACT_SET_ID,
            input_id,
            refl,
            rt.r04_identity.WINDOWS_X64_DATALAYOUT,
            rt.r04_identity.TARGET_NAME,
            rt.r04_identity.TARGET_TRIPLE,
        },
    );

    const p_hash = rt.r04_identity.payloadHash("tsfg.tmeta", "1", pay.items);
    var env: std.ArrayListUnmanaged(u8) = .empty;
    errdefer env.deinit(allocator);
    try env.appendSlice(allocator, "{\"family\":\"tsfg.tmeta\",\"payload\":");
    try ju.appendJsonString(&env, allocator, pay.items);
    try env.print(
        allocator,
        ",\"payloadHash\":\"{s}\",\"schemaHash\":\"{s}\",\"version\":1}}\n",
        .{ p_hash, rt.r04_identity.SCHEMA_TMETA },
    );
    return env.toOwnedSlice(allocator);
}

fn wrapAmbientModuleDtsAlloc(allocator: std.mem.Allocator, pkg_name: []const u8, raw_dts: []const u8) ![]u8 {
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

fn findExportedFnHeaderInSource(src: []const u8, fn_name: []const u8) ?[]const u8 {
    var pos: usize = 0;
    const prefix = "export function ";
    while (std.mem.indexOfPos(u8, src, pos, prefix)) |idx| {
        const name_start = idx + prefix.len;
        if (name_start + fn_name.len < src.len and
            std.mem.eql(u8, src[name_start .. name_start + fn_name.len], fn_name))
        {
            const after = src[name_start + fn_name.len];
            if (after == '(' or after == '<' or after == ' ') {
                if (std.mem.indexOfScalarPos(u8, src, name_start, '{')) |brace| {
                    return std.mem.trimEnd(u8, src[name_start..brace], " \t\r\n");
                }
            }
        }
        pos = name_start;
    }
    return null;
}

fn loadSingleProjectDep(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_proj: []const u8,
    dep_name: []const u8,
    dep_rel: []const u8,
    expected_abi_hash: ?[]const u8,
    key_hasher: *std.crypto.hash.sha2.Sha256,
    dep_owned: *std.ArrayListUnmanaged([]u8),
    dep_dts: *std.ArrayListUnmanaged(fe_mod.VirtualFile),
) !bool {
    const dep_path = if (std.fs.path.isAbsolute(dep_rel))
        try allocator.dupe(u8, dep_rel)
    else
        try std.fs.path.join(allocator, &.{ abs_proj, dep_rel });
    defer allocator.free(dep_path);

    if (!ju.fileExists(io, dep_path)) {
        const em = try std.fmt.allocPrint(allocator, "r12-dep-missing: dependency '{s}' not found at '{s}'\n", .{ dep_name, dep_path });
        defer allocator.free(em);
        try ju.writeStderr(io, em);
        return false;
    }
    const dep_bytes = try ju.readFileAlloc(allocator, io, dep_path, 16 * 1024 * 1024);
    defer allocator.free(dep_bytes);
    var loaded = loadAndVerifyTpkg(allocator, dep_bytes, expected_abi_hash, rt.r04_identity.CURRENT_CONTRACT_SET_ID) catch |err| {
        const em = try std.fmt.allocPrint(allocator, "r12-dep-invalid: failed verifying '{s}': {s}\n", .{ dep_name, @errorName(err) });
        defer allocator.free(em);
        try ju.writeStderr(io, em);
        return false;
    };
    defer loaded.deinit();
    key_hasher.update(loaded.digest);
    const vp = try std.fmt.allocPrint(allocator, "/__tpkg__/{s}.d.ts", .{dep_name});
    const dt = try wrapAmbientModuleDtsAlloc(allocator, dep_name, loaded.dts_declarations);
    try dep_owned.append(allocator, vp);
    try dep_owned.append(allocator, dt);
    try dep_dts.append(allocator, .{ .path = vp, .content = dt });
    return true;
}

pub fn runBuildCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.BuildOpts,
) !u8 {
    const t_total = std.Io.Timestamp.now(io, .awake);
    const abs_proj = try ju.resolvePathAlloc(allocator, io, opts.project_dir);
    defer allocator.free(abs_proj);

    const manifest_path = try std.fs.path.join(allocator, &.{ abs_proj, "tsfg.project.json" });
    defer allocator.free(manifest_path);
    if (!ju.fileExists(io, manifest_path)) {
        const msg = try std.fmt.allocPrint(allocator, "r12-project-manifest: tsfg.project.json not found in '{s}'\n", .{abs_proj});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }

    const manifest_raw = try ju.readFileAlloc(allocator, io, manifest_path, 4 * 1024 * 1024);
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
    const mf = mf_parsed.value.object;
    const proj_name = if (mf.get("name")) |v| (if (v == .string and v.string.len > 0) v.string else "tsfg_app") else "tsfg_app";
    const proj_ver = if (mf.get("version")) |v| (if (v == .string and v.string.len > 0) v.string else "0.1.0") else "0.1.0";
    const entry_fn = if (mf.get("entryFunction")) |v| (if (v == .string and v.string.len > 0) v.string else "main") else "main";
    const refl_mode: []const u8 = opts.reflection_mode orelse
        (if (mf.get("reflection")) |rv| (if (rv == .string) rv.string else "full") else "full");

    // Collect entry source files from manifest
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

    // Load dependencies (if any `.tpkg` referenced in `dependencies`)
    var dep_dts: std.ArrayListUnmanaged(fe_mod.VirtualFile) = .empty;
    var dep_owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (dep_owned.items) |s| allocator.free(s);
        dep_owned.deinit(allocator);
        dep_dts.deinit(allocator);
    }
    var key_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    key_hasher.update(manifest_raw);
    key_hasher.update(refl_mode);

    if (mf.get("dependencies")) |dv| {
        if (dv == .object) {
            var it = dv.object.iterator();
            while (it.next()) |dep| {
                if (dep.value_ptr.* != .string) continue;
                const ok = try loadSingleProjectDep(
                    allocator,
                    io,
                    abs_proj,
                    dep.key_ptr.*,
                    dep.value_ptr.string,
                    null,
                    &key_hasher,
                    &dep_owned,
                    &dep_dts,
                );
                if (!ok) return 2;
            }
        } else if (dv == .array) {
            for (dv.array.items) |item| {
                if (item != .object) continue;
                const name_v = item.object.get("name") orelse continue;
                if (name_v != .string or name_v.string.len == 0) continue;
                const path_v = item.object.get("path") orelse item.object.get("packagePath") orelse {
                    const em = try std.fmt.allocPrint(allocator, "r12-dep-path-missing: dependency '{s}' requires 'path'\n", .{name_v.string});
                    defer allocator.free(em);
                    try ju.writeStderr(io, em);
                    return 2;
                };
                if (path_v != .string or path_v.string.len == 0) {
                    const em = try std.fmt.allocPrint(allocator, "r12-dep-path-missing: dependency '{s}' requires non-empty string 'path'\n", .{name_v.string});
                    defer allocator.free(em);
                    try ju.writeStderr(io, em);
                    return 2;
                }
                const exp_abi: ?[]const u8 = if (item.object.get("expectedAbiHash")) |av|
                    (if (av == .string and av.string.len > 0) av.string else null)
                else
                    null;
                const ok = try loadSingleProjectDep(
                    allocator,
                    io,
                    abs_proj,
                    name_v.string,
                    path_v.string,
                    exp_abi,
                    &key_hasher,
                    &dep_owned,
                    &dep_dts,
                );
                if (!ok) return 2;
            }
        }
    }

    // Hash all listed sources for deterministic content-addressed buildKey
    for (src_rels.items) |rel| {
        const full = try std.fs.path.join(allocator, &.{ abs_proj, rel });
        defer allocator.free(full);
        if (ju.fileExists(io, full)) {
            const sb = try ju.readFileAlloc(allocator, io, full, 8 * 1024 * 1024);
            defer allocator.free(sb);
            key_hasher.update(rel);
            key_hasher.update(sb);
        }
    }
    var raw_key: [32]u8 = undefined;
    key_hasher.final(&raw_key);
    const key_hex = std.fmt.bytesToHex(raw_key, .lower);
    const build_key = try std.fmt.allocPrint(allocator, "sha256:{s}", .{key_hex});
    defer allocator.free(build_key);

    const out_dir = if (opts.out_dir) |od|
        try ju.resolvePathAlloc(allocator, io, od)
    else
        try std.fs.path.join(allocator, &.{ abs_proj, "dist" });
    defer allocator.free(out_dir);
    const cache_dir = if (opts.cache_dir) |cd|
        try ju.resolvePathAlloc(allocator, io, cd)
    else
        try std.fs.path.join(allocator, &.{ abs_proj, ".tsfg-cache" });
    defer allocator.free(cache_dir);

    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    try std.Io.Dir.cwd().createDirPath(io, cache_dir);

    const cache_file = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ cache_dir, key_hex[0..16] });
    defer allocator.free(cache_file);

    var abi_bytes: []u8 = &.{};
    var tmeta_bytes: []u8 = &.{};
    var bc_bytes: []u8 = &.{};
    var tpkg_bytes: []u8 = &.{};
    var zig_bindings: []u8 = &.{};
    var dts_text: []u8 = &.{};
    defer {
        if (abi_bytes.len > 0) allocator.free(abi_bytes);
        if (tmeta_bytes.len > 0) allocator.free(tmeta_bytes);
        if (bc_bytes.len > 0) allocator.free(bc_bytes);
        if (tpkg_bytes.len > 0) allocator.free(tpkg_bytes);
        if (zig_bindings.len > 0) allocator.free(zig_bindings);
        if (dts_text.len > 0) allocator.free(dts_text);
    }

    var cache_hit = false;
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
                        if (co.get("abiBase64")) |v| if (v == .string) {
                            abi_bytes = try ju.base64DecodeAlloc(allocator, v.string);
                        };
                        if (co.get("tmetaBase64")) |v| if (v == .string) {
                            tmeta_bytes = try ju.base64DecodeAlloc(allocator, v.string);
                        };
                        if (co.get("bytecodeBase64")) |v| if (v == .string) {
                            bc_bytes = try ju.base64DecodeAlloc(allocator, v.string);
                        };
                        if (co.get("tpkgBase64")) |v| if (v == .string) {
                            tpkg_bytes = try ju.base64DecodeAlloc(allocator, v.string);
                        };
                        if (co.get("zigBindings")) |v| if (v == .string) {
                            zig_bindings = try allocator.dupe(u8, v.string);
                        };
                        if (co.get("dtsDeclarations")) |v| if (v == .string) {
                            dts_text = try allocator.dupe(u8, v.string);
                        };
                        if (bc_bytes.len > 0 and tpkg_bytes.len > 0) cache_hit = true;
                    }
                }
            } else |_| {}
        } else |_| {}
    }

    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();

    const primary_abs = try std.fs.path.join(allocator, &.{ abs_proj, primary_rel });
    defer allocator.free(primary_abs);

    if (!cache_hit) {
        if (!ju.fileExists(io, primary_abs)) {
            const em = try std.fmt.allocPrint(allocator, "r12-project-entry: entry file '{s}' not found\n", .{primary_rel});
            defer allocator.free(em);
            try ju.writeStderr(io, em);
            return 2;
        }
        var fe_res = try fe.compile(.{
            .project_root = abs_proj,
            .root_file = primary_abs,
            .package_dts = dep_dts.items,
            .prefer_binary_hir = true,
            .emit_timings = opts.timings,
        });
        defer fe_res.deinit();
        if (!fe_res.ok) {
            try ju.writeStderr(io, fe_res.error_message);
            try ju.writeStderr(io, "\n");
            return 2;
        }
        timings.frontend_snapshot_ns = fe_res.frontend_snapshot_ns;
        timings.hir_core_ir_ns = fe_res.hir_compile_ns;

        const t_bc = std.Io.Timestamp.now(io, .awake);
        var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
            .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA,
            .bytecode_version = 3,
        });
        defer core_out.deinit();
        timings.bytecode_emit_ns = ju.elapsedNs(t_bc, io);

        if (core_out.status != 0 or core_out.bytecode.len == 0) {
            try ju.writeStderr(io, if (core_out.error_utf8.len > 0) core_out.error_utf8 else "tsfgc build: bytecode emit failed");
            try ju.writeStderr(io, "\n");
            return 2;
        }

        const abi_env = try buildCanonicalAbiEnvelopeAlloc(allocator, proj_name);
        abi_bytes = abi_env.bytes;
        defer allocator.free(abi_env.abi_hash);
        tmeta_bytes = try buildCanonicalTmetaEnvelopeAlloc(allocator, proj_name, abi_env.abi_hash);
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
        var exp_names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer exp_names.deinit(allocator);
        var dts_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer dts_buf.deinit(allocator);
        try dts_buf.print(allocator, "// SPDX-License-Identifier: MIT\n// Declarations for {s}\n", .{proj_name});
        for (mod.functions) |f| {
            if (f.is_exported and f.name.len > 0) {
                try exp_names.append(allocator, f.name);
                if (primary_src_opt) |src_text| {
                    if (findExportedFnHeaderInSource(src_text, f.name)) |sig| {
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
        dts_text = try dts_buf.toOwnedSlice(allocator);

        const sealed = try sealTpkgAlloc(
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
        );
        defer allocator.free(sealed.digest);
        tpkg_bytes = sealed.bytes;

        // Write incremental cache entry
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
        try cache_json.append(allocator, '}');
        try ju.writeFileBytes(io, cache_file, cache_json.items);
    }

    const abi_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tsfgabi", .{ out_dir, proj_name });
    defer allocator.free(abi_path);
    const tmeta_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tmeta", .{ out_dir, proj_name });
    defer allocator.free(tmeta_path);
    const bc_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tbc", .{ out_dir, proj_name });
    defer allocator.free(bc_path);
    const tpkg_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tpkg", .{ out_dir, proj_name });
    defer allocator.free(tpkg_path);
    const zig_path = try std.fmt.allocPrint(allocator, "{s}/{s}_abi.zig", .{ out_dir, proj_name });
    defer allocator.free(zig_path);
    const dts_path = try std.fmt.allocPrint(allocator, "{s}/{s}.d.ts", .{ out_dir, proj_name });
    defer allocator.free(dts_path);

    try ju.writeFileBytes(io, abi_path, abi_bytes);
    try ju.writeFileBytes(io, tmeta_path, tmeta_bytes);
    try ju.writeFileBytes(io, bc_path, bc_bytes);
    try ju.writeFileBytes(io, tpkg_path, tpkg_bytes);
    try ju.writeFileBytes(io, zig_path, zig_bindings);
    try ju.writeFileBytes(io, dts_path, dts_text);

    var aot_path: ?[]u8 = null;
    defer if (aot_path) |p| allocator.free(p);
    var pdb_path: ?[]u8 = null;
    defer if (pdb_path) |p| allocator.free(p);

    if (opts.emit_aot) {
        const aot_out = try std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ out_dir, proj_name, opts.aot_mode });
        defer allocator.free(aot_out);
        var art = aot_mod.compileAotArtifact(allocator, io, sdk, &fe, &bridge, .{
            .ts_file = primary_abs,
            .entry = entry_fn,
            .mode = opts.aot_mode,
            .profile = opts.profile,
            .out_dir = out_dir,
            .out_path = aot_out,
            .tag = proj_name,
            .emit_pdb = true,
        }) catch return 2;
        defer art.deinit();
        aot_path = try allocator.dupe(u8, art.out_path);
        if (art.pdb_path) |pp| pdb_path = try allocator.dupe(u8, pp);
        timings.mlir_llvm_codegen_ns += art.timings.mlir_llvm_codegen_ns;
        timings.lld_link_ns += art.timings.lld_link_ns;
    }

    var out_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    out_hasher.update(abi_bytes);
    out_hasher.update(tmeta_bytes);
    out_hasher.update(bc_bytes);
    out_hasher.update(tpkg_bytes);
    out_hasher.update(zig_bindings);
    var out_raw: [32]u8 = undefined;
    out_hasher.final(&out_raw);
    const out_hex = std.fmt.bytesToHex(out_raw, .lower);
    timings.total_ns = ju.elapsedNs(t_total, io);

    var summary: std.ArrayListUnmanaged(u8) = .empty;
    defer summary.deinit(allocator);
    try summary.print(
        allocator,
        "{{\"status\":\"ok\",\"buildKey\":\"{s}\",\"cacheHit\":{s},\"outputDigest\":\"sha256:{s}\",\"reflectionMode\":\"{s}\",\"usedRealTsPipeline\":true,\"paths\":{{\"abiPath\":",
        .{ build_key, if (cache_hit) "true" else "false", out_hex, refl_mode },
    );
    try ju.appendJsonString(&summary, allocator, abi_path);
    try summary.appendSlice(allocator, ",\"tmetaPath\":");
    try ju.appendJsonString(&summary, allocator, tmeta_path);
    try summary.appendSlice(allocator, ",\"bytecodePath\":");
    try ju.appendJsonString(&summary, allocator, bc_path);
    try summary.appendSlice(allocator, ",\"tpkgPath\":");
    try ju.appendJsonString(&summary, allocator, tpkg_path);
    try summary.appendSlice(allocator, ",\"zigBindingsPath\":");
    try ju.appendJsonString(&summary, allocator, zig_path);
    try summary.appendSlice(allocator, ",\"dtsPath\":");
    try ju.appendJsonString(&summary, allocator, dts_path);
    try summary.appendSlice(allocator, ",\"aotPath\":");
    if (aot_path) |ap| try ju.appendJsonString(&summary, allocator, ap) else try summary.appendSlice(allocator, "null");
    try summary.appendSlice(allocator, ",\"pdbPath\":");
    if (pdb_path) |pp| try ju.appendJsonString(&summary, allocator, pp) else try summary.appendSlice(allocator, "null");
    try summary.append(allocator, '}');
    if (opts.timings) {
        try summary.appendSlice(allocator, ",\"timingsMs\":");
        try timings.appendJson(&summary, allocator);
    }
    try summary.appendSlice(allocator, "}\n");

    if (opts.report_path) |rp| {
        const abs_rp = try ju.resolvePathAlloc(allocator, io, rp);
        defer allocator.free(abs_rp);
        try ju.writeFileBytes(io, abs_rp, summary.items);
    }
    try ju.writeStdout(io, summary.items);
    return 0;
}

pub fn runPkgCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.PkgOpts,
) !u8 {
    switch (opts.action) {
        .build, .pack => {
            return runBuildCommand(allocator, io, sdk, .{
                .project_dir = opts.target,
                .out_dir = opts.out_path,
                .clean = opts.clean,
            });
        },
        .verify, .info => {
            const abs_p = try ju.resolvePathAlloc(allocator, io, opts.target);
            defer allocator.free(abs_p);
            if (!ju.fileExists(io, abs_p)) {
                const em = try std.fmt.allocPrint(allocator, "r12-tpkg-not-found: '{s}'\n", .{opts.target});
                defer allocator.free(em);
                try ju.writeStderr(io, em);
                return 2;
            }
            const raw = try ju.readFileAlloc(allocator, io, abs_p, 32 * 1024 * 1024);
            defer allocator.free(raw);
            const info_json = inspectTpkgAlloc(allocator, raw, opts.abi_hash, opts.contract_set_id) catch |err| {
                const em = try std.fmt.allocPrint(allocator, "r12-tpkg-verify-failed: {s}\n", .{@errorName(err)});
                defer allocator.free(em);
                try ju.writeStderr(io, em);
                return 2;
            };
            defer allocator.free(info_json);
            try ju.writeStdout(io, "{\"status\":\"ok\",\"package\":");
            try ju.writeStdout(io, info_json);
            try ju.writeStdout(io, "}\n");
            return 0;
        },
    }
}
