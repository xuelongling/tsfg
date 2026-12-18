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
const pkg_deps = @import("pkg-deps.zig");
const pkg_tmeta = @import("pkg-tmeta-policy.zig");
const workspace_build = @import("workspace-build.zig");

pub const ExecutionTier = enum {
    aot,
    vm,

    pub fn asStr(self: ExecutionTier) []const u8 {
        return switch (self) {
            .aot => "aot",
            .vm => "vm",
        };
    }

    pub fn parse(raw: []const u8) ?ExecutionTier {
        if (std.mem.eql(u8, raw, "aot")) return .aot;
        if (std.mem.eql(u8, raw, "vm")) return .vm;
        return null;
    }
};

pub fn parseManifestExecutionTier(mf: std.json.ObjectMap) error{InvalidExecutionTier}!ExecutionTier {
    const raw = mf.get("executionTier") orelse return .aot;
    if (raw == .null) return .aot;
    if (raw != .string) return error.InvalidExecutionTier;
    return ExecutionTier.parse(raw.string) orelse error.InvalidExecutionTier;
}

pub const LoadedTpkg = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    version: []u8,
    abi_hash: []u8,
    contract_set_id: []u8,
    digest: []u8,
    execution_tier: ExecutionTier = .aot,
    dts_declarations: []u8,
    zig_bindings: []u8,
    entry_module: []u8,
    source_modules: []pkg_deps.SourceModule,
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
        self.allocator.free(self.entry_module);
        for (self.source_modules) |*m| m.deinit(self.allocator);
        self.allocator.free(self.source_modules);
        for (self.exports) |e| self.allocator.free(e);
        self.allocator.free(self.exports);
        self.allocator.free(self.bytecode);
        self.allocator.free(self.abi_bytes);
        self.allocator.free(self.tmeta_bytes);
        self.* = undefined;
    }
};

pub const ProjectDepsContext = struct {
    allocator: std.mem.Allocator,
    project_root: []u8,
    virtual_files: []fe_mod.VirtualFile,
    owned: [][]u8,
    dep_digests: [][]u8,
    dep_paths: [][]u8 = &.{},
    vm_tier_directives: []u8 = &.{},

    pub fn deinit(self: *ProjectDepsContext) void {
        self.allocator.free(self.project_root);
        for (self.owned) |s| self.allocator.free(s);
        self.allocator.free(self.owned);
        for (self.dep_digests) |d| self.allocator.free(d);
        self.allocator.free(self.dep_digests);
        for (self.dep_paths) |p| self.allocator.free(p);
        if (self.dep_paths.len > 0) self.allocator.free(self.dep_paths);
        if (self.vm_tier_directives.len > 0) self.allocator.free(self.vm_tier_directives);
        self.allocator.free(self.virtual_files);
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

    const exec_tier: ExecutionTier = if (pay.get("executionTier")) |etv| blk: {
        if (etv == .null) break :blk .aot;
        if (etv != .string) return error.TpkgInvalidExecutionTier;
        break :blk ExecutionTier.parse(etv.string) orelse return error.TpkgInvalidExecutionTier;
    } else .aot;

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
    const entry_s = if (pay.get("entryModule")) |v| (if (v == .string) v.string else "") else "";

    var src_mods: std.ArrayListUnmanaged(pkg_deps.SourceModule) = .empty;
    errdefer {
        for (src_mods.items) |*m| m.deinit(allocator);
        src_mods.deinit(allocator);
    }
    if (pay.get("sourceModules")) |smv| {
        if (smv != .array) return error.TpkgMalformed;
        for (smv.array.items) |it| {
            if (it != .object) return error.TpkgMalformed;
            const pv = it.object.get("path") orelse return error.TpkgMalformed;
            const cv = it.object.get("content") orelse return error.TpkgMalformed;
            if (pv != .string or cv != .string or pv.string.len == 0) return error.TpkgMalformed;
            const p_dup = try allocator.dupe(u8, pv.string);
            errdefer allocator.free(p_dup);
            const c_dup = try allocator.dupe(u8, cv.string);
            errdefer allocator.free(c_dup);
            try src_mods.append(allocator, .{ .path = p_dup, .content = c_dup });
        }
    }

    return LoadedTpkg{
        .allocator = allocator,
        .name = try allocator.dupe(u8, name_v.string),
        .version = try allocator.dupe(u8, ver_v.string),
        .abi_hash = try allocator.dupe(u8, abi_hash_v.string),
        .contract_set_id = try allocator.dupe(u8, csid_v.string),
        .digest = try allocator.dupe(u8, dig_v.string),
        .execution_tier = exec_tier,
        .dts_declarations = try allocator.dupe(u8, dts_s),
        .zig_bindings = try allocator.dupe(u8, zig_s),
        .entry_module = try allocator.dupe(u8, entry_s),
        .source_modules = try src_mods.toOwnedSlice(allocator),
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
    try out.appendSlice(allocator, ",\"executionTier\":");
    try ju.appendJsonString(&out, allocator, pkg.execution_tier.asStr());
    try out.appendSlice(allocator, ",\"abiHash\":");
    try ju.appendJsonString(&out, allocator, pkg.abi_hash);
    try out.appendSlice(allocator, ",\"contractSetId\":");
    try ju.appendJsonString(&out, allocator, pkg.contract_set_id);
    try out.appendSlice(allocator, ",\"digest\":");
    try ju.appendJsonString(&out, allocator, pkg.digest);
    if (pkg.entry_module.len > 0) {
        try out.appendSlice(allocator, ",\"entryModule\":");
        try ju.appendJsonString(&out, allocator, pkg.entry_module);
    }
    try out.appendSlice(allocator, ",\"exports\":[");
    for (pkg.exports, 0..) |e, i| {
        if (i > 0) try out.append(allocator, ',');
        try ju.appendJsonString(&out, allocator, e);
    }
    try out.print(allocator, "],\"sourceModuleCount\":{d},\"bytecodeBytes\":{d}}}", .{ pkg.source_modules.len, pkg.bytecode.len });
    return out.toOwnedSlice(allocator);
}

pub const SealedTpkg = struct {
    bytes: []u8,
    digest: []u8,
};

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
) !SealedTpkg {
    return sealTpkgFullAlloc(
        allocator,
        name,
        version,
        abi_hash,
        abi_bytes,
        tmeta_bytes,
        bytecode_bytes,
        exports,
        dts_declarations,
        zig_bindings,
        "",
        &.{},
        .aot,
    );
}

pub fn sealTpkgWithSourcesAlloc(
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
    entry_module: []const u8,
    source_modules: []const pkg_deps.SourceModuleRef,
) !SealedTpkg {
    return sealTpkgFullAlloc(
        allocator,
        name,
        version,
        abi_hash,
        abi_bytes,
        tmeta_bytes,
        bytecode_bytes,
        exports,
        dts_declarations,
        zig_bindings,
        entry_module,
        source_modules,
        .aot,
    );
}

pub const WASM32_WEB_DATALAYOUT = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20";
pub const AARCH64_ELF_DATALAYOUT = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32";
pub const AARCH64_DARWIN_DATALAYOUT = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32";

pub const TargetAbiSpec = struct {
    target: []const u8,
    triple: []const u8,
    calling_convention: []const u8,
    pointer_bits: u32,
    llvm_data_layout: []const u8,
};

pub fn resolveTargetAbiSpec(target: []const u8) error{UnsupportedTarget}!TargetAbiSpec {
    const norm = args_mod.normalizeTargetName(target) orelse return error.UnsupportedTarget;
    if (std.mem.eql(u8, norm, "windows-x86_64-msvc")) {
        return .{
            .target = rt.r04_identity.TARGET_NAME,
            .triple = rt.r04_identity.TARGET_TRIPLE,
            .calling_convention = "win64_c",
            .pointer_bits = 64,
            .llvm_data_layout = rt.r04_identity.WINDOWS_X64_DATALAYOUT,
        };
    }
    if (std.mem.eql(u8, norm, "wasm32-web")) {
        return .{
            .target = "wasm32-web",
            .triple = "wasm32-unknown-unknown",
            .calling_convention = "wasm32_c",
            .pointer_bits = 32,
            .llvm_data_layout = WASM32_WEB_DATALAYOUT,
        };
    }
    if (std.mem.eql(u8, norm, "linux-x86_64-gnu")) {
        return .{
            .target = "linux-x86_64-gnu",
            .triple = "x86_64-unknown-linux-gnu",
            .calling_convention = "sysv_c",
            .pointer_bits = 64,
            .llvm_data_layout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128",
        };
    }
    if (std.mem.eql(u8, norm, "linux-aarch64-gnu")) {
        return .{
            .target = "linux-aarch64-gnu",
            .triple = "aarch64-unknown-linux-gnu",
            .calling_convention = "aapcs64_c",
            .pointer_bits = 64,
            .llvm_data_layout = AARCH64_ELF_DATALAYOUT,
        };
    }
    if (std.mem.eql(u8, norm, "linux-aarch64-musl")) {
        return .{
            .target = "linux-aarch64-musl",
            .triple = "aarch64-unknown-linux-musl",
            .calling_convention = "aapcs64_c",
            .pointer_bits = 64,
            .llvm_data_layout = AARCH64_ELF_DATALAYOUT,
        };
    }
    if (std.mem.eql(u8, norm, "ohos-arm64")) {
        return .{
            .target = "ohos-arm64",
            .triple = "aarch64-linux-ohos",
            .calling_convention = "aapcs64_c",
            .pointer_bits = 64,
            .llvm_data_layout = AARCH64_ELF_DATALAYOUT,
        };
    }
    if (std.mem.eql(u8, norm, "android-arm64")) {
        return .{
            .target = "android-arm64",
            .triple = "aarch64-linux-android24",
            .calling_convention = "aapcs64_c",
            .pointer_bits = 64,
            .llvm_data_layout = AARCH64_ELF_DATALAYOUT,
        };
    }
    if (std.mem.eql(u8, norm, "macos-arm64")) {
        return .{
            .target = "macos-arm64",
            .triple = "aarch64-apple-macosx13.0.0",
            .calling_convention = "darwin_arm64_c",
            .pointer_bits = 64,
            .llvm_data_layout = AARCH64_DARWIN_DATALAYOUT,
        };
    }
    if (std.mem.eql(u8, norm, "ios-arm64")) {
        return .{
            .target = "ios-arm64",
            .triple = "aarch64-apple-ios16.0",
            .calling_convention = "darwin_arm64_c",
            .pointer_bits = 64,
            .llvm_data_layout = AARCH64_DARWIN_DATALAYOUT,
        };
    }
    if (std.mem.eql(u8, norm, "ios-arm64-sim")) {
        return .{
            .target = "ios-arm64-sim",
            .triple = "aarch64-apple-ios16.0-simulator",
            .calling_convention = "darwin_arm64_c",
            .pointer_bits = 64,
            .llvm_data_layout = AARCH64_DARWIN_DATALAYOUT,
        };
    }
    return error.UnsupportedTarget;
}

pub fn sealTpkgFullAlloc(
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
    entry_module: []const u8,
    source_modules: []const pkg_deps.SourceModuleRef,
    execution_tier: ExecutionTier,
) !SealedTpkg {
    return sealTpkgForTargetAlloc(
        allocator,
        name,
        version,
        abi_hash,
        abi_bytes,
        tmeta_bytes,
        bytecode_bytes,
        exports,
        dts_declarations,
        zig_bindings,
        entry_module,
        source_modules,
        execution_tier,
        rt.r04_identity.TARGET_NAME,
    );
}

pub fn sealTpkgForTargetAlloc(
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
    entry_module: []const u8,
    source_modules: []const pkg_deps.SourceModuleRef,
    execution_tier: ExecutionTier,
    target: []const u8,
) !SealedTpkg {
    const abi_spec = try resolveTargetAbiSpec(target);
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

    const sorted_sources = try allocator.alloc(pkg_deps.SourceModuleRef, source_modules.len);
    defer allocator.free(sorted_sources);
    @memcpy(sorted_sources, source_modules);
    std.mem.sort(pkg_deps.SourceModuleRef, sorted_sources, {}, struct {
        fn lt(_: void, a: pkg_deps.SourceModuleRef, b: pkg_deps.SourceModuleRef) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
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
    if (entry_module.len > 0) {
        try pay.appendSlice(allocator, ",\"entryModule\":");
        try ju.appendJsonString(&pay, allocator, entry_module);
    }
    try pay.appendSlice(allocator, ",\"executionTier\":");
    try ju.appendJsonString(&pay, allocator, execution_tier.asStr());
    try pay.appendSlice(allocator, ",\"exportEffects\":{},\"exports\":[");
    for (sorted_exports, 0..) |e, i| {
        if (i > 0) try pay.append(allocator, ',');
        try ju.appendJsonString(&pay, allocator, e);
    }
    try pay.appendSlice(allocator, "],\"format\":\"tsfg.package\",\"formatVersion\":1,\"genericTemplates\":[],\"genericTemplatesDigest\":");
    try ju.appendJsonString(&pay, allocator, empty_tmpl_digest);
    try pay.appendSlice(allocator, ",\"hirProgram\":null,\"name\":");
    try ju.appendJsonString(&pay, allocator, name);
    if (sorted_sources.len > 0) {
        try pay.appendSlice(allocator, ",\"sourceModules\":[");
        for (sorted_sources, 0..) |sm, i| {
            if (i > 0) try pay.append(allocator, ',');
            try pay.appendSlice(allocator, "{\"content\":");
            try ju.appendJsonString(&pay, allocator, sm.content);
            try pay.appendSlice(allocator, ",\"path\":");
            try ju.appendJsonString(&pay, allocator, sm.path);
            try pay.append(allocator, '}');
        }
        try pay.append(allocator, ']');
    }
    try pay.print(
        allocator,
        ",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":{d},\"target\":\"{s}\",\"triple\":\"{s}\"}},\"tmetaBase64\":",
        .{ abi_spec.llvm_data_layout, abi_spec.pointer_bits, abi_spec.target, abi_spec.triple },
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

pub const CanonicalAbiEnvelope = struct {
    bytes: []u8,
    abi_hash: []u8,
};

pub fn buildCanonicalAbiEnvelopeAlloc(allocator: std.mem.Allocator, project_name: []const u8) !CanonicalAbiEnvelope {
    return buildCanonicalAbiEnvelopeForTargetAlloc(allocator, project_name, rt.r04_identity.TARGET_NAME);
}

pub fn buildCanonicalAbiEnvelopeForTargetAlloc(
    allocator: std.mem.Allocator,
    project_name: []const u8,
    target: []const u8,
) !CanonicalAbiEnvelope {
    const abi_spec = try resolveTargetAbiSpec(target);
    const core_json = try std.fmt.allocPrint(
        allocator,
        "{{\"callingConvention\":\"{s}\",\"functions\":[],\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":{d},\"target\":\"{s}\",\"triple\":\"{s}\"}},\"types\":[]}}",
        .{ abi_spec.calling_convention, abi_spec.llvm_data_layout, abi_spec.pointer_bits, abi_spec.target, abi_spec.triple },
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
        "{{\"abiHash\":\"{s}\",\"callingConvention\":\"{s}\",\"contractSetId\":\"{s}\",\"functions\":[],\"handleLayout\":{{\"align\":4,\"fields\":[{{\"name\":\"index\",\"offset\":0,\"type\":\"u32\"}},{{\"name\":\"generation\",\"offset\":4,\"type\":\"u32\"}}],\"size\":8,\"stride\":8}},\"moduleId\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":{d},\"target\":\"{s}\",\"triple\":\"{s}\"}},\"types\":[]}}",
        .{
            abi_hash,
            abi_spec.calling_convention,
            rt.r04_identity.CURRENT_CONTRACT_SET_ID,
            mod_id_buf,
            abi_spec.llvm_data_layout,
            abi_spec.pointer_bits,
            abi_spec.target,
            abi_spec.triple,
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

pub fn findExportedFnHeaderInSource(src: []const u8, fn_name: []const u8) ?[]const u8 {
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

fn isMonoGenericFnName(name: []const u8) bool {
    return std.mem.indexOf(u8, name, "__") != null;
}

fn hasInterpretedFnMarker(fn_obj: std.json.ObjectMap) bool {
    if (fn_obj.get("executionTier")) |tv| {
        if (tv == .string and std.mem.eql(u8, tv.string, "vm")) return true;
    }
    if (fn_obj.get("markers")) |mv| {
        if (mv == .array) {
            for (mv.array.items) |it| {
                if (it == .string and std.mem.eql(u8, it.string, "interpreted")) return true;
            }
        }
    }
    return false;
}

fn resolveDepRelPathAlloc(
    allocator: std.mem.Allocator,
    dep_name: []const u8,
    raw_path: []const u8,
    source_modules: []const pkg_deps.SourceModule,
) !?[]u8 {
    if (raw_path.len == 0) return null;
    const norm = try allocator.alloc(u8, raw_path.len);
    defer allocator.free(norm);
    for (raw_path, 0..) |c, i| norm[i] = if (c == '\\') '/' else c;

    var s: []const u8 = norm;
    while (std.mem.startsWith(u8, s, "./")) s = s[2..];
    const nm_pfx = try std.fmt.allocPrint(allocator, "/node_modules/{s}/", .{dep_name});
    defer allocator.free(nm_pfx);
    if (std.mem.startsWith(u8, s, nm_pfx)) {
        s = s[nm_pfx.len..];
    } else if (std.mem.startsWith(u8, s, nm_pfx[1..])) {
        s = s[nm_pfx.len - 1 ..];
    }

    for (source_modules) |m| {
        if (std.mem.eql(u8, s, m.path)) return try allocator.dupe(u8, m.path);
        if (s.len > m.path.len and std.mem.endsWith(u8, s, m.path) and s[s.len - m.path.len - 1] == '/') {
            return try allocator.dupe(u8, m.path);
        }
    }
    if (s.len > 0 and s[0] != '/' and
        std.mem.indexOfScalar(u8, s, ',') == null and
        std.mem.indexOfScalar(u8, s, ':') == null and
        std.mem.indexOf(u8, s, "..") == null)
    {
        return try allocator.dupe(u8, s);
    }
    return null;
}

fn appendUniqueVmFnDirective(
    allocator: std.mem.Allocator,
    dep_name: []const u8,
    rel_path: ?[]const u8,
    fn_name: []const u8,
    seen: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayListUnmanaged(u8),
) !void {
    if (fn_name.len == 0 or std.mem.indexOfScalar(u8, fn_name, ',') != null) return;
    const token = if (rel_path) |rp|
        if (rp.len > 0 and std.mem.indexOfScalar(u8, rp, ',') == null and std.mem.indexOfScalar(u8, rp, ':') == null)
            try std.fmt.allocPrint(allocator, "@vm-fn:/node_modules/{s}/:{s}:{s}", .{ dep_name, rp, fn_name })
        else
            try std.fmt.allocPrint(allocator, "@vm-fn:/node_modules/{s}/:{s}", .{ dep_name, fn_name })
    else
        try std.fmt.allocPrint(allocator, "@vm-fn:/node_modules/{s}/:{s}", .{ dep_name, fn_name });
    errdefer allocator.free(token);
    if (seen.contains(token)) {
        allocator.free(token);
        return;
    }
    try out.ensureUnusedCapacity(allocator, 1 + token.len);
    try seen.put(allocator, token, {});
    out.appendAssumeCapacity(',');
    out.appendSliceAssumeCapacity(token);
}

pub fn appendVmTierDirectivesForDep(
    allocator: std.mem.Allocator,
    dep_name: []const u8,
    tmeta_bytes: []const u8,
    bc_bytes: []const u8,
    source_modules: []const pkg_deps.SourceModule,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    if (out.items.len > 0) try out.append(allocator, ',');
    try out.print(allocator, "@vm-pkg:/node_modules/{s}/", .{dep_name});

    var seen = std.StringHashMapUnmanaged(void).empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        seen.deinit(allocator);
    }

    var mod_opt: ?rt.bytecode.VerifiedModule = if (bc_bytes.len > 0)
        (rt.bytecode.verifyAndPredecode(allocator, bc_bytes, null) catch null)
    else
        null;
    defer if (mod_opt) |*m| m.deinit();

    // 1. Prefer concrete non-generic `(relPath, fnName)` descriptors from `.tmeta`,
    //    filtering out non-`@interpreted` `__` generic monomorphizations so AOT callers
    //    follow Caller-Tier Monomorphization.
    var emitted_from_tmeta = false;
    if (tmeta_bytes.len > 0) {
        if (std.json.parseFromSlice(std.json.Value, allocator, tmeta_bytes, .{})) |top_parsed| {
            defer top_parsed.deinit();
            var pay_parsed_opt: ?std.json.Parsed(std.json.Value) = null;
            defer if (pay_parsed_opt) |*pp| pp.deinit();

            const root_opt: ?std.json.ObjectMap = blk: {
                if (top_parsed.value != .object) break :blk null;
                const top = top_parsed.value.object;
                if (top.get("family")) |fv| {
                    if (fv == .string and std.mem.eql(u8, fv.string, "tsfg.tmeta")) {
                        if (top.get("payload")) |pv| {
                            if (pv == .string) {
                                pay_parsed_opt = std.json.parseFromSlice(std.json.Value, allocator, pv.string, .{}) catch null;
                                if (pay_parsed_opt) |pp| {
                                    if (pp.value == .object) break :blk pp.value.object;
                                }
                            }
                        }
                        break :blk null;
                    }
                }
                break :blk top;
            };

            if (root_opt) |root| {
                if (root.get("functions")) |fv| {
                    if (fv == .array and fv.array.items.len > 0) {
                        for (fv.array.items) |item| {
                            if (item != .object) continue;
                            const fn_obj = item.object;
                            const name_v = fn_obj.get("name") orelse continue;
                            if (name_v != .string or name_v.string.len == 0) continue;
                            if (fn_obj.get("kind")) |kv| {
                                if (kv == .string and std.mem.eql(u8, kv.string, "closure")) continue;
                            }
                            const is_interp = hasInterpretedFnMarker(fn_obj);
                            const owner_mono = if (fn_obj.get("ownerClass")) |ov|
                                (ov == .string and isMonoGenericFnName(ov.string))
                            else
                                false;
                            if ((isMonoGenericFnName(name_v.string) or owner_mono) and !is_interp) continue;

                            var raw_path: ?[]const u8 = null;
                            if (fn_obj.get("modulePath")) |mpv| {
                                if (mpv == .string and mpv.string.len > 0) raw_path = mpv.string;
                            }
                            if (raw_path == null) {
                                if (fn_obj.get("file")) |fpv| {
                                    if (fpv == .string and fpv.string.len > 0) raw_path = fpv.string;
                                }
                            }
                            if (raw_path == null) {
                                if (mod_opt) |*m| {
                                    if (fn_obj.get("index")) |iv| {
                                        if (iv == .integer and iv.integer >= 0 and @as(usize, @intCast(iv.integer)) < m.functions.len) {
                                            const bf = m.functions[@intCast(iv.integer)];
                                            if (bf.debug_lines.len > 0 and bf.debug_lines[0].file_id < m.debug_files.len) {
                                                raw_path = m.debug_files[bf.debug_lines[0].file_id];
                                            }
                                        }
                                    }
                                }
                            }

                            const rel_opt = if (raw_path) |rp|
                                try resolveDepRelPathAlloc(allocator, dep_name, rp, source_modules)
                            else
                                null;
                            defer if (rel_opt) |rp| allocator.free(rp);
                            try appendUniqueVmFnDirective(allocator, dep_name, rel_opt, name_v.string, &seen, out);
                            emitted_from_tmeta = true;
                        }
                    }
                }
            }
        } else |_| {}
    }
    if (emitted_from_tmeta) return;

    // 2. Fallback to `.tbc` function table + `TSFGDBG1` debug files when `.tmeta` omits `functions`.
    //    Skip `__` generic specializations (non-`@interpreted` follow Caller-Tier Monomorphization;
    //    `@interpreted` generics are unconditionally classified VM-tier by `aot-object-alloc.cpp`).
    if (mod_opt) |*mod| {
        for (mod.functions) |f| {
            if (f.name.len == 0 or isMonoGenericFnName(f.name)) continue;
            const raw_path: ?[]const u8 = if (f.debug_lines.len > 0 and f.debug_lines[0].file_id < mod.debug_files.len)
                mod.debug_files[f.debug_lines[0].file_id]
            else
                null;
            const rel_opt = if (raw_path) |rp|
                try resolveDepRelPathAlloc(allocator, dep_name, rp, source_modules)
            else
                null;
            defer if (rel_opt) |rp| allocator.free(rp);
            try appendUniqueVmFnDirective(allocator, dep_name, rel_opt, f.name, &seen, out);
        }
    }
}

fn loadSingleProjectDep(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_proj: []const u8,
    dep_name: []const u8,
    dep_rel: []const u8,
    expected_abi_hash: ?[]const u8,
    workspace_overrides: ?*const std.StringHashMapUnmanaged([]const u8),
    mounted_paths: *std.StringHashMapUnmanaged(void),
    dep_digests: *std.ArrayListUnmanaged([]u8),
    dep_paths: *std.ArrayListUnmanaged([]u8),
    dep_owned: *std.ArrayListUnmanaged([]u8),
    dep_files: *std.ArrayListUnmanaged(fe_mod.VirtualFile),
    vm_directives: *std.ArrayListUnmanaged(u8),
) !bool {
    const dep_path = blk: {
        if (workspace_overrides) |ov| {
            if (ov.get(dep_name)) |ws_tpkg| {
                if (dep_rel.len == 0 or std.mem.startsWith(u8, dep_rel, "workspace:") or std.mem.eql(u8, dep_rel, "workspace")) {
                    break :blk try allocator.dupe(u8, ws_tpkg);
                }
            }
        }
        if (std.fs.path.isAbsolute(dep_rel)) {
            break :blk try allocator.dupe(u8, dep_rel);
        }
        const joined = try std.fs.path.resolve(allocator, &.{ abs_proj, dep_rel });
        if (!ju.fileExists(io, joined)) {
            if (workspace_overrides) |ov| {
                if (ov.get(dep_name)) |ws_tpkg| {
                    allocator.free(joined);
                    break :blk try allocator.dupe(u8, ws_tpkg);
                }
            }
        }
        break :blk joined;
    };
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

    try dep_digests.append(allocator, try allocator.dupe(u8, loaded.digest));
    try dep_paths.append(allocator, try allocator.dupe(u8, dep_path));
    if (loaded.execution_tier == .vm) {
        try appendVmTierDirectivesForDep(allocator, dep_name, loaded.tmeta_bytes, loaded.bytecode, loaded.source_modules, vm_directives);
    }
    try pkg_deps.mountTpkgVirtualFiles(
        allocator,
        dep_name,
        loaded.entry_module,
        loaded.source_modules,
        loaded.dts_declarations,
        mounted_paths,
        dep_owned,
        dep_files,
    );
    return true;
}

pub fn loadProjectDepsFromManifestObject(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_proj: []const u8,
    mf: std.json.ObjectMap,
) !ProjectDepsContext {
    return loadProjectDepsFromManifestWithOverrides(allocator, io, abs_proj, mf, null);
}

pub fn loadProjectDepsFromManifestWithOverrides(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_proj: []const u8,
    mf: std.json.ObjectMap,
    workspace_overrides: ?*const std.StringHashMapUnmanaged([]const u8),
) !ProjectDepsContext {
    var dep_files: std.ArrayListUnmanaged(fe_mod.VirtualFile) = .empty;
    errdefer dep_files.deinit(allocator);
    var dep_owned: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (dep_owned.items) |s| allocator.free(s);
        dep_owned.deinit(allocator);
    }
    var dep_digests: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (dep_digests.items) |d| allocator.free(d);
        dep_digests.deinit(allocator);
    }
    var dep_paths: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (dep_paths.items) |p| allocator.free(p);
        dep_paths.deinit(allocator);
    }
    var vm_directives: std.ArrayListUnmanaged(u8) = .empty;
    errdefer vm_directives.deinit(allocator);
    var mounted = std.StringHashMapUnmanaged(void).empty;
    defer mounted.deinit(allocator);
    var loaded_names = std.StringHashMapUnmanaged(void).empty;
    defer loaded_names.deinit(allocator);

    if (mf.get("dependencies")) |dv| {
        if (dv == .object) {
            var keys: std.ArrayListUnmanaged([]const u8) = .empty;
            defer keys.deinit(allocator);
            var it = dv.object.iterator();
            while (it.next()) |dep| try keys.append(allocator, dep.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lt);
            for (keys.items) |dep_name| {
                const val = dv.object.get(dep_name).?;
                if (val != .string) continue;
                const ok = try loadSingleProjectDep(
                    allocator,
                    io,
                    abs_proj,
                    dep_name,
                    val.string,
                    null,
                    workspace_overrides,
                    &mounted,
                    &dep_digests,
                    &dep_paths,
                    &dep_owned,
                    &dep_files,
                    &vm_directives,
                );
                if (!ok) return error.ProjectDepFailed;
                try loaded_names.put(allocator, dep_name, {});
            }
        } else if (dv == .array) {
            for (dv.array.items) |item| {
                if (item != .object) continue;
                const name_v = item.object.get("name") orelse continue;
                if (name_v != .string or name_v.string.len == 0) continue;
                const path_v = item.object.get("path") orelse item.object.get("packagePath");
                const dep_rel: []const u8 = if (path_v) |pv| blk: {
                    if (pv != .string or pv.string.len == 0) {
                        const em = try std.fmt.allocPrint(allocator, "r12-dep-path-missing: dependency '{s}' requires non-empty string 'path'\n", .{name_v.string});
                        defer allocator.free(em);
                        try ju.writeStderr(io, em);
                        return error.ProjectDepFailed;
                    }
                    break :blk pv.string;
                } else blk: {
                    if (workspace_overrides) |ov| {
                        if (ov.contains(name_v.string)) break :blk "workspace:*";
                    }
                    const em = try std.fmt.allocPrint(allocator, "r12-dep-path-missing: dependency '{s}' requires 'path'\n", .{name_v.string});
                    defer allocator.free(em);
                    try ju.writeStderr(io, em);
                    return error.ProjectDepFailed;
                };
                const exp_abi: ?[]const u8 = if (item.object.get("expectedAbiHash")) |av|
                    (if (av == .string and av.string.len > 0) av.string else null)
                else
                    null;
                const ok = try loadSingleProjectDep(
                    allocator,
                    io,
                    abs_proj,
                    name_v.string,
                    dep_rel,
                    exp_abi,
                    workspace_overrides,
                    &mounted,
                    &dep_digests,
                    &dep_paths,
                    &dep_owned,
                    &dep_files,
                    &vm_directives,
                );
                if (!ok) return error.ProjectDepFailed;
                try loaded_names.put(allocator, name_v.string, {});
            }
        }
    }

    if (workspace_overrides) |ov| {
        var extra_names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer extra_names.deinit(allocator);
        var oit = ov.iterator();
        while (oit.next()) |ent| {
            if (!loaded_names.contains(ent.key_ptr.*)) {
                try extra_names.append(allocator, ent.key_ptr.*);
            }
        }
        std.mem.sort([]const u8, extra_names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        for (extra_names.items) |dep_name| {
            const ok = try loadSingleProjectDep(
                allocator,
                io,
                abs_proj,
                dep_name,
                "workspace:*",
                null,
                workspace_overrides,
                &mounted,
                &dep_digests,
                &dep_paths,
                &dep_owned,
                &dep_files,
                &vm_directives,
            );
            if (!ok) return error.ProjectDepFailed;
        }
    }

    return ProjectDepsContext{
        .allocator = allocator,
        .project_root = try allocator.dupe(u8, abs_proj),
        .virtual_files = try dep_files.toOwnedSlice(allocator),
        .owned = try dep_owned.toOwnedSlice(allocator),
        .dep_digests = try dep_digests.toOwnedSlice(allocator),
        .dep_paths = try dep_paths.toOwnedSlice(allocator),
        .vm_tier_directives = try vm_directives.toOwnedSlice(allocator),
    };
}

/// Walk up parent directories from `abs_file` (up to 6 levels) looking for `tsfg.project.json`.
/// When found, loads and verifies all declared `.tpkg` dependencies so `tsfgc run`, `tsfgc aot`,
/// and `tsfgc check` resolve `.tpkg` imports identically to `tsfgc build`.
pub fn discoverEnclosingProjectDeps(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_file: []const u8,
) !?ProjectDepsContext {
    const start_dir = std.fs.path.dirname(abs_file) orelse return null;
    var cur = try allocator.dupe(u8, start_dir);
    defer allocator.free(cur);

    for (0..6) |_| {
        const mf_path = try std.fs.path.join(allocator, &.{ cur, "tsfg.project.json" });
        defer allocator.free(mf_path);
        if (ju.fileExists(io, mf_path)) {
            const raw = ju.readFileAlloc(allocator, io, mf_path, 4 * 1024 * 1024) catch return null;
            defer allocator.free(raw);
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
            defer parsed.deinit();
            if (parsed.value != .object) return null;
            return try loadProjectDepsFromManifestObject(allocator, io, cur, parsed.value.object);
        }
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        const next = try allocator.dupe(u8, parent);
        allocator.free(cur);
        cur = next;
    }
    return null;
}

pub fn extractTmetaRootExportNamesAlloc(allocator: std.mem.Allocator, tmeta_bytes: []const u8) ![][]u8 {
    var names: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    if (tmeta_bytes.len == 0) return names.toOwnedSlice(allocator);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, tmeta_bytes, .{}) catch return names.toOwnedSlice(allocator);
    defer parsed.deinit();
    if (parsed.value != .object) return names.toOwnedSlice(allocator);
    const ev = parsed.value.object.get("exports") orelse return names.toOwnedSlice(allocator);
    if (ev != .object) return names.toOwnedSlice(allocator);
    var it = ev.object.iterator();
    while (it.next()) |ent| {
        if (ent.key_ptr.len > 0) try names.append(allocator, try allocator.dupe(u8, ent.key_ptr.*));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return names.toOwnedSlice(allocator);
}

pub fn runBuildCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.BuildOpts,
) !u8 {
    return workspace_build.runBuildOrWorkspaceCommand(allocator, io, sdk, opts);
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
                .target = opts.build_target,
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
