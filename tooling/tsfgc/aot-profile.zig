// SPDX-License-Identifier: MIT
//! Phase 6 S11: Three-Tier AOT Compilation Profiles (`dev-hotreload`, `release-patchable`,
//! `release-lto`), manifest/CLI parsing, C-ABI `emit_flags` encoding (matching
//! `include/tsfg_core_ir.h`), and `.tsfg-cache/` build-key salt helpers.
const std = @import("std");
const core_mod = @import("core-ir-bridge.zig");

/// Mirrors `TsfgCoreIrEmitFlags` profile bits in `include/tsfg_core_ir.h`.
pub const EMIT_FLAG_PROFILE_EXPLICIT: u32 = 1 << 10;
pub const EMIT_FLAG_PROFILE_SHIFT: u5 = 11;
pub const EMIT_FLAG_PROFILE_MASK: u32 = 3 << 11;
pub const EMIT_FLAG_PROFILE_DEV_HOTRELOAD: u32 = EMIT_FLAG_PROFILE_EXPLICIT | (0 << 11);
pub const EMIT_FLAG_PROFILE_RELEASE_PATCHABLE: u32 = EMIT_FLAG_PROFILE_EXPLICIT | (1 << 11);
pub const EMIT_FLAG_PROFILE_RELEASE_LTO: u32 = EMIT_FLAG_PROFILE_EXPLICIT | (2 << 11);

/// Mirrors `TsfgAotProfile` in `include/tsfg_core_ir.h`.
pub const AotProfile = enum(u32) {
    dev_hotreload = 0,
    release_patchable = 1,
    release_lto = 2,

    pub fn asStr(self: AotProfile) []const u8 {
        return switch (self) {
            .dev_hotreload => "dev-hotreload",
            .release_patchable => "release-patchable",
            .release_lto => "release-lto",
        };
    }

    pub fn cacheKeySalt(self: AotProfile) []const u8 {
        return switch (self) {
            .dev_hotreload => "aot-profile:dev-hotreload",
            .release_patchable => "aot-profile:release-patchable",
            .release_lto => "aot-profile:release-lto",
        };
    }

    pub fn usesO2(self: AotProfile) bool {
        return self != .dev_hotreload;
    }

    pub fn hasPatchRedirectTable(self: AotProfile) bool {
        return self == .release_patchable;
    }

    pub fn isLto(self: AotProfile) bool {
        return self == .release_lto;
    }

    /// Encode profile-specific `TsfgCoreIrEmitFlags` bits (explicit profile tag + `-O2` + direct calls).
    pub fn emitFlags(self: AotProfile) u32 {
        return switch (self) {
            .dev_hotreload => EMIT_FLAG_PROFILE_DEV_HOTRELOAD,
            .release_patchable => EMIT_FLAG_PROFILE_RELEASE_PATCHABLE | core_mod.EmitFlags.RELEASE_O2 | core_mod.EmitFlags.DIRECT_CALLS,
            .release_lto => EMIT_FLAG_PROFILE_RELEASE_LTO | core_mod.EmitFlags.RELEASE_O2 | core_mod.EmitFlags.DIRECT_CALLS,
        };
    }
};

pub const ParseProfileError = error{InvalidAotProfile};

/// Parse canonical profile names (`dev-hotreload`, `release-patchable`, `release-lto`)
/// plus backward-compatible aliases (`debug` -> `dev-hotreload`, `release` -> `release-patchable`).
pub fn parseProfile(raw: []const u8) ParseProfileError!AotProfile {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.eql(u8, s, "dev-hotreload") or std.mem.eql(u8, s, "debug") or std.mem.eql(u8, s, "dev")) {
        return .dev_hotreload;
    }
    if (std.mem.eql(u8, s, "release-patchable") or std.mem.eql(u8, s, "release")) {
        return .release_patchable;
    }
    if (std.mem.eql(u8, s, "release-lto") or std.mem.eql(u8, s, "lto")) {
        return .release_lto;
    }
    return error.InvalidAotProfile;
}

/// Resolve a profile string with `--fast-dev` override (`fast_dev` always forces `.dev_hotreload`).
pub fn resolveProfileString(raw: []const u8, fast_dev: bool) AotProfile {
    if (fast_dev) return .dev_hotreload;
    return parseProfile(raw) catch .release_patchable;
}

/// Parse optional `"aotProfile"` (or `"profile"`) field from a `tsfg.project.json` object.
pub fn parseManifestAotProfile(mf: std.json.ObjectMap) ParseProfileError!?AotProfile {
    if (mf.get("aotProfile")) |v| {
        if (v != .string or v.string.len == 0) return error.InvalidAotProfile;
        return try parseProfile(v.string);
    }
    if (mf.get("profile")) |v| {
        if (v != .string or v.string.len == 0) return error.InvalidAotProfile;
        return try parseProfile(v.string);
    }
    return null;
}

/// Resolve effective `AotProfile` from CLI `cli_profile`, explicit CLI flag, and manifest JSON:
/// - When `cli_explicit == true`, CLI always wins (including explicit `--profile release`).
/// - Otherwise manifest `"aotProfile"`/`"profile"` overrides the implicit default.
pub fn resolveProfileFromManifestWithExplicit(
    mf: std.json.ObjectMap,
    cli_profile: []const u8,
    cli_explicit: bool,
) ParseProfileError!AotProfile {
    const cli_parsed = try parseProfile(cli_profile);
    if (cli_explicit) return cli_parsed;
    if (try parseManifestAotProfile(mf)) |mf_prof| return mf_prof;
    return cli_parsed;
}

/// Backward-compatible wrapper inferring CLI explicitness from `cli_profile != "release"`.
pub fn resolveProfileFromManifest(mf: std.json.ObjectMap, cli_profile: []const u8) ParseProfileError!AotProfile {
    return resolveProfileFromManifestWithExplicit(mf, cli_profile, !std.mem.eql(u8, cli_profile, "release"));
}

/// Exported `PatchRedirectTable` symbol list required on Windows PE32+ `/EXPORT:` flags.
pub const PATCH_REDIRECT_EXPORT_SYMS = [_][]const u8{
    "tsfg_patch_redirect_table",
    "tsfg_patch_redirect_descriptors",
    "tsfg_patch_redirect_table_ptr",
    "tsfg_patch_redirect_table_len",
    "tsfg_patch_redirect_descriptors_ptr",
    "tsfg_patch_redirect_set",
    "tsfg_patch_redirect_reset_all",
};

test "S11 aot-profile parses canonical names, aliases, and rejects invalid values" {
    try std.testing.expectEqual(AotProfile.dev_hotreload, try parseProfile("dev-hotreload"));
    try std.testing.expectEqual(AotProfile.dev_hotreload, try parseProfile("debug"));
    try std.testing.expectEqual(AotProfile.release_patchable, try parseProfile("release-patchable"));
    try std.testing.expectEqual(AotProfile.release_patchable, try parseProfile("release"));
    try std.testing.expectEqual(AotProfile.release_lto, try parseProfile("release-lto"));
    try std.testing.expectError(error.InvalidAotProfile, parseProfile(""));
    try std.testing.expectError(error.InvalidAotProfile, parseProfile("fast-unsafe"));
}

test "S11 aot-profile emitFlags match include/tsfg_core_ir.h and cacheKeySalt is distinct" {
    const dev_f = AotProfile.dev_hotreload.emitFlags();
    const patch_f = AotProfile.release_patchable.emitFlags();
    const lto_f = AotProfile.release_lto.emitFlags();

    try std.testing.expect((dev_f & EMIT_FLAG_PROFILE_EXPLICIT) != 0);
    try std.testing.expectEqual(@as(u32, 0), (dev_f & EMIT_FLAG_PROFILE_MASK) >> EMIT_FLAG_PROFILE_SHIFT);
    try std.testing.expect((dev_f & core_mod.EmitFlags.RELEASE_O2) == 0);
    try std.testing.expect((dev_f & core_mod.EmitFlags.DIRECT_CALLS) == 0);

    try std.testing.expect((patch_f & EMIT_FLAG_PROFILE_EXPLICIT) != 0);
    try std.testing.expectEqual(@as(u32, 1), (patch_f & EMIT_FLAG_PROFILE_MASK) >> EMIT_FLAG_PROFILE_SHIFT);
    try std.testing.expect((patch_f & core_mod.EmitFlags.RELEASE_O2) != 0);
    try std.testing.expect((patch_f & core_mod.EmitFlags.DIRECT_CALLS) != 0);

    try std.testing.expect((lto_f & EMIT_FLAG_PROFILE_EXPLICIT) != 0);
    try std.testing.expectEqual(@as(u32, 2), (lto_f & EMIT_FLAG_PROFILE_MASK) >> EMIT_FLAG_PROFILE_SHIFT);
    try std.testing.expect((lto_f & core_mod.EmitFlags.RELEASE_O2) != 0);
    try std.testing.expect((lto_f & core_mod.EmitFlags.DIRECT_CALLS) != 0);

    try std.testing.expect(!std.mem.eql(u8, AotProfile.dev_hotreload.cacheKeySalt(), AotProfile.release_patchable.cacheKeySalt()));
    try std.testing.expect(!std.mem.eql(u8, AotProfile.release_patchable.cacheKeySalt(), AotProfile.release_lto.cacheKeySalt()));
    try std.testing.expect(!std.mem.eql(u8, AotProfile.dev_hotreload.cacheKeySalt(), AotProfile.release_lto.cacheKeySalt()));

    try std.testing.expectEqual(AotProfile.dev_hotreload, resolveProfileString("release-lto", true));
}

test "S11 aot-profile manifest parsing and CLI precedence" {
    const alloc = std.testing.allocator;
    const p1 = try std.json.parseFromSlice(std.json.Value, alloc, "{\"name\":\"app\",\"aotProfile\":\"release-lto\"}", .{});
    defer p1.deinit();
    try std.testing.expectEqual(AotProfile.release_lto, (try parseManifestAotProfile(p1.value.object)).?);
    try std.testing.expectEqual(AotProfile.release_lto, try resolveProfileFromManifest(p1.value.object, "release"));
    try std.testing.expectEqual(AotProfile.release_lto, try resolveProfileFromManifestWithExplicit(p1.value.object, "release", false));
    try std.testing.expectEqual(AotProfile.release_patchable, try resolveProfileFromManifestWithExplicit(p1.value.object, "release", true));
    try std.testing.expectEqual(AotProfile.dev_hotreload, try resolveProfileFromManifest(p1.value.object, "dev-hotreload"));
    try std.testing.expectEqual(AotProfile.release_patchable, try resolveProfileFromManifest(p1.value.object, "release-patchable"));

    const p2 = try std.json.parseFromSlice(std.json.Value, alloc, "{\"name\":\"app\",\"aotProfile\":\"bogus\"}", .{});
    defer p2.deinit();
    try std.testing.expectError(error.InvalidAotProfile, parseManifestAotProfile(p2.value.object));

    const p3 = try std.json.parseFromSlice(std.json.Value, alloc, "{\"name\":\"app\"}", .{});
    defer p3.deinit();
    try std.testing.expect((try parseManifestAotProfile(p3.value.object)) == null);
    try std.testing.expectEqual(AotProfile.release_patchable, try resolveProfileFromManifest(p3.value.object, "release"));
}
