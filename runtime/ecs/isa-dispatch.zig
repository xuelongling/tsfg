// SPDX-License-Identifier: MIT
//! Runtime CPUID AVX2 + OS XGETBV YMM State Detection and Multi-Version ISA Dispatch.
//! Automatically selects `<sym>_avx2` (`+avx2,-fma,-fma4,-avx512f`) when both CPUID leaf 7
//! AVX2 and OS XGETBV XCR0 YMM state are enabled, with automatic fail-closed baseline fallback
//! to `<sym>_v2` (`x86-64-v2`) and explicit `TSFG_FORCE_ISA=x86-64-v2` override for same-host
//! differential verification.
const std = @import("std");
const platform = @import("../tsfg-platform.zig");

pub const FORCE_ISA_ENV = "TSFG_FORCE_ISA";

pub const IsaTier = enum(u8) {
    x86_64_v2 = 0,
    avx2 = 1,
    wasm_simd128 = 2,
    arm64_neon = 3,

    pub fn name(self: IsaTier) []const u8 {
        return switch (self) {
            .x86_64_v2 => "x86-64-v2",
            .avx2 => "avx2",
            .wasm_simd128 => "wasm-simd128",
            .arm64_neon => "arm64-neon",
        };
    }

    pub fn symbolSuffix(self: IsaTier) []const u8 {
        return switch (self) {
            .x86_64_v2 => "_v2",
            .avx2 => "_avx2",
            .wasm_simd128 => "",
            .arm64_neon => "_neon",
        };
    }

    pub fn suffix(self: IsaTier) []const u8 {
        return self.symbolSuffix();
    }
};

pub const DEFAULT_ISA_TIER: IsaTier = if (platform.IS_WASM)
    .wasm_simd128
else if (platform.IS_AARCH64)
    .arm64_neon
else
    .x86_64_v2;

pub const IsaProbeResult = struct {
    max_cpuid_leaf: u32 = 0,
    hw_osxsave: bool = false,
    hw_avx: bool = false,
    os_ymm_state: bool = false,
    hw_avx2: bool = false,
    hw_avx2_usable: bool = false,
    forced_baseline: bool = false,
    selected: IsaTier = DEFAULT_ISA_TIER,
};

pub const ResolvedKernelSymbol = struct {
    ptr: platform.SymbolPtr,
    isa: IsaTier,
    used_fallback: bool = false,
};

fn isForceBaselineValue(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "x86-64-v2") or
        std.ascii.eqlIgnoreCase(trimmed, "x86_64_v2") or
        std.ascii.eqlIgnoreCase(trimmed, "v2") or
        std.ascii.eqlIgnoreCase(trimmed, "baseline");
}

/// Pure deterministic ISA selection policy (fail-closed: never selects AVX2 without hardware+OS support).
pub fn selectIsaForEnv(hw_avx2_usable: bool, force_isa_env: ?[]const u8) IsaTier {
    if (comptime platform.IS_WASM) return .wasm_simd128;
    if (comptime platform.IS_AARCH64) return .arm64_neon;
    if (force_isa_env) |env_val| {
        if (isForceBaselineValue(env_val)) return .x86_64_v2;
    }
    return if (hw_avx2_usable) .avx2 else .x86_64_v2;
}

/// Probe host CPUID + OS XGETBV YMM state and apply `TSFG_FORCE_ISA` policy.
/// On `wasm32-web` and `aarch64`, returns fixed-width `.wasm_simd128` / `.arm64_neon` at comptime with zero CPUID calls.
pub fn probeHostIsa() IsaProbeResult {
    if (comptime platform.IS_WASM) {
        return .{ .selected = .wasm_simd128 };
    }
    if (comptime platform.IS_AARCH64) {
        return .{ .selected = .arm64_neon };
    }
    const hw = platform.probeX86Features();
    const usable = hw.supportsAvx2();
    var env_buf: [64]u8 = undefined;
    const env_val = platform.getEnvBuf(FORCE_ISA_ENV, &env_buf);
    const forced = if (env_val) |ev| isForceBaselineValue(ev) else false;
    const selected = selectIsaForEnv(usable, env_val);
    return .{
        .max_cpuid_leaf = hw.max_cpuid_leaf,
        .hw_osxsave = hw.osxsave,
        .hw_avx = hw.avx,
        .os_ymm_state = hw.os_ymm_state,
        .hw_avx2 = hw.avx2,
        .hw_avx2_usable = usable,
        .forced_baseline = forced,
        .selected = selected,
    };
}

/// Comptime-specialized host ISA detection alias (`probeHostIsa().selected`).
pub fn detectHostIsa() IsaTier {
    if (comptime platform.IS_WASM) return .wasm_simd128;
    if (comptime platform.IS_AARCH64) return .arm64_neon;
    return probeHostIsa().selected;
}

// Atomic startup-cached ISA tier (`0 = uninitialized`, `1 = x86-64-v2`, `2 = avx2`).
var cached_isa_state = std.atomic.Value(u8).init(0);

/// Refresh the cached process-wide active ISA tier (probes CPUID + XGETBV + `TSFG_FORCE_ISA`).
pub noinline fn refreshActiveIsa() IsaTier {
    if (comptime platform.IS_WASM) return .wasm_simd128;
    if (comptime platform.IS_AARCH64) return .arm64_neon;
    const tier = probeHostIsa().selected;
    const enc: u8 = if (tier == .avx2) 2 else 1;
    cached_isa_state.store(enc, .release);
    return tier;
}

/// Return the startup-detected active ISA tier (`x86-64-v2`, `avx2`, comptime `arm64_neon`, or comptime `wasm_simd128`).
pub inline fn activeIsa() IsaTier {
    if (comptime platform.IS_WASM) return .wasm_simd128;
    if (comptime platform.IS_AARCH64) return .arm64_neon;
    const cur = cached_isa_state.load(.acquire);
    if (cur == 2) return .avx2;
    if (cur == 1) return .x86_64_v2;
    return refreshActiveIsa();
}

/// Typed multi-ISA kernel table (`v2` baseline + optional `avx2` / `neon` variants) with zero-overhead selection.
pub fn DualIsaKernelPair(comptime FnPtr: type) type {
    return struct {
        v2: FnPtr,
        avx2: ?FnPtr = null,
        neon: ?FnPtr = null,

        pub fn selectForIsa(self: @This(), tier: IsaTier) FnPtr {
            return switch (tier) {
                .avx2 => self.avx2 orelse self.v2,
                .arm64_neon => self.neon orelse self.v2,
                .x86_64_v2, .wasm_simd128 => self.v2,
            };
        }

        pub fn select(self: @This()) FnPtr {
            return self.selectForIsa(activeIsa());
        }
    };
}

fn lookupDynLibExact(lib: platform.DynLibHandle, sym_z: [*:0]const u8) ?platform.SymbolPtr {
    return platform.lookupSymbol(lib, sym_z);
}

fn lookupSuffixedWith(
    allocator: std.mem.Allocator,
    ctx: anytype,
    comptime lookup_fn: fn (@TypeOf(ctx), [*:0]const u8) ?platform.SymbolPtr,
    stem: []const u8,
    sfx: []const u8,
) ?platform.SymbolPtr {
    const full = allocator.printSentinel("{s}{s}", .{ stem, sfx }, 0) catch return null;
    defer allocator.free(full);
    return lookup_fn(ctx, full.ptr);
}

fn lookupExactWith(
    allocator: std.mem.Allocator,
    ctx: anytype,
    comptime lookup_fn: fn (@TypeOf(ctx), [*:0]const u8) ?platform.SymbolPtr,
    sym: []const u8,
) ?platform.SymbolPtr {
    const sym_z = allocator.dupeSentinel(u8, sym, 0) catch return null;
    defer allocator.free(sym_z);
    return lookup_fn(ctx, sym_z.ptr);
}

/// Generic testable multi-ISA kernel symbol resolver:
///   - `arm64_neon`: resolves `<sym>_neon` (or explicit `_neon` / legacy unsuffixed); NEVER falls back to `_v2`.
///   - `wasm_simd128`: resolves unsuffixed `<sym>` per `contracts/tmeta.schema.json` 1.3.0 (and strips `_avx2` to `<sym>`); NEVER falls back to `_v2`.
///   - `avx2`: prefers `<sym>_avx2`, falling back to `<sym>_v2` on x86_64 only.
///   - `x86_64_v2`: resolves `<sym>_v2` (strictly refusing `_avx2`, `_neon`, `_simd128`).
pub fn resolveKernelSymbolWithLookup(
    allocator: std.mem.Allocator,
    ctx: anytype,
    comptime lookup_fn: fn (@TypeOf(ctx), [*:0]const u8) ?platform.SymbolPtr,
    requested_sym: []const u8,
    tier: IsaTier,
) ?ResolvedKernelSymbol {
    if (std.mem.endsWith(u8, requested_sym, "_v2")) {
        if (tier == .x86_64_v2 or tier == .avx2) {
            if (lookupExactWith(allocator, ctx, lookup_fn, requested_sym)) |ptr| {
                return .{ .ptr = ptr, .isa = .x86_64_v2, .used_fallback = false };
            }
        }
        return null;
    }
    if (std.mem.endsWith(u8, requested_sym, "_simd128")) {
        if (tier == .wasm_simd128) {
            if (lookupExactWith(allocator, ctx, lookup_fn, requested_sym)) |ptr| {
                return .{ .ptr = ptr, .isa = .wasm_simd128, .used_fallback = false };
            }
        }
        return null;
    }
    if (std.mem.endsWith(u8, requested_sym, "_neon")) {
        if (tier == .arm64_neon) {
            if (lookupExactWith(allocator, ctx, lookup_fn, requested_sym)) |ptr| {
                return .{ .ptr = ptr, .isa = .arm64_neon, .used_fallback = false };
            }
        }
        return null;
    }
    if (std.mem.endsWith(u8, requested_sym, "_avx2")) {
        if (tier == .avx2) {
            if (lookupExactWith(allocator, ctx, lookup_fn, requested_sym)) |ptr| {
                return .{ .ptr = ptr, .isa = .avx2, .used_fallback = false };
            }
        }
        const stem = requested_sym[0 .. requested_sym.len - 5];
        const fallback_tier: IsaTier = switch (tier) {
            .wasm_simd128 => .wasm_simd128,
            .arm64_neon => .arm64_neon,
            .x86_64_v2, .avx2 => .x86_64_v2,
        };
        const fallback_sfx = fallback_tier.symbolSuffix();
        const found = if (fallback_sfx.len == 0)
            lookupExactWith(allocator, ctx, lookup_fn, stem)
        else
            lookupSuffixedWith(allocator, ctx, lookup_fn, stem, fallback_sfx);
        if (found) |ptr| {
            return .{ .ptr = ptr, .isa = fallback_tier, .used_fallback = true };
        }
        return null;
    }

    switch (tier) {
        .avx2 => {
            if (lookupSuffixedWith(allocator, ctx, lookup_fn, requested_sym, "_avx2")) |ptr| {
                return .{ .ptr = ptr, .isa = .avx2, .used_fallback = false };
            }
            if (lookupSuffixedWith(allocator, ctx, lookup_fn, requested_sym, "_v2")) |ptr| {
                return .{ .ptr = ptr, .isa = .x86_64_v2, .used_fallback = true };
            }
        },
        .x86_64_v2, .arm64_neon, .wasm_simd128 => {
            const sfx = tier.symbolSuffix();
            const found = if (sfx.len == 0)
                lookupExactWith(allocator, ctx, lookup_fn, requested_sym)
            else
                lookupSuffixedWith(allocator, ctx, lookup_fn, requested_sym, sfx);
            if (found) |ptr| {
                return .{ .ptr = ptr, .isa = tier, .used_fallback = false };
            }
        },
    }

    // Legacy single-ISA un-suffixed symbol fallback (e.g. `tsfg_chunk_integrate_f32_vec4`).
    const exact = lookupExactWith(allocator, ctx, lookup_fn, requested_sym) orelse return null;
    const legacy_tier: IsaTier = switch (tier) {
        .wasm_simd128 => .wasm_simd128,
        .arm64_neon => .arm64_neon,
        .x86_64_v2, .avx2 => .x86_64_v2,
    };
    return .{ .ptr = exact, .isa = legacy_tier, .used_fallback = false };
}

/// Resolve a multi-ISA (`<sym>_avx2` / `<sym>_v2` / `<sym>_neon` / `<sym>_simd128`) or legacy
/// single-ISA (`<sym>`) native kernel symbol from `lib` for the requested `tier`.
pub fn resolveKernelSymbolForIsa(
    allocator: std.mem.Allocator,
    lib: platform.DynLibHandle,
    requested_sym: []const u8,
    tier: IsaTier,
) ?ResolvedKernelSymbol {
    return resolveKernelSymbolWithLookup(allocator, lib, lookupDynLibExact, requested_sym, tier);
}

/// Resolve a multi-ISA or legacy kernel symbol using the runtime active ISA (`activeIsa()`).
pub fn resolveKernelSymbol(
    allocator: std.mem.Allocator,
    lib: platform.DynLibHandle,
    requested_sym: []const u8,
) ?ResolvedKernelSymbol {
    return resolveKernelSymbolForIsa(allocator, lib, requested_sym, activeIsa());
}

// ============================================================================
// Unit Tests
// ============================================================================
test "E3 ISA policy: selectIsaForEnv enforces hardware guard and TSFG_FORCE_ISA=x86-64-v2 fallback" {
    try std.testing.expectEqualStrings("arm64-neon", IsaTier.arm64_neon.name());
    try std.testing.expectEqualStrings("_neon", IsaTier.arm64_neon.suffix());
    try std.testing.expectEqualStrings("_neon", IsaTier.arm64_neon.symbolSuffix());

    if (comptime platform.IS_AARCH64) {
        try std.testing.expectEqual(IsaTier.arm64_neon, selectIsaForEnv(true, null));
        try std.testing.expectEqual(IsaTier.arm64_neon, selectIsaForEnv(false, null));
        try std.testing.expectEqual(IsaTier.arm64_neon, selectIsaForEnv(true, "x86-64-v2"));
        try std.testing.expectEqual(IsaTier.arm64_neon, detectHostIsa());
        return;
    }

    // Hardware + OS AVX2 available -> auto-selects AVX2 unless forced to baseline
    try std.testing.expectEqual(IsaTier.avx2, selectIsaForEnv(true, null));
    try std.testing.expectEqual(IsaTier.avx2, selectIsaForEnv(true, ""));
    try std.testing.expectEqual(IsaTier.avx2, selectIsaForEnv(true, "avx2"));
    try std.testing.expectEqual(IsaTier.x86_64_v2, selectIsaForEnv(true, "x86-64-v2"));
    try std.testing.expectEqual(IsaTier.x86_64_v2, selectIsaForEnv(true, "X86-64-V2"));
    try std.testing.expectEqual(IsaTier.x86_64_v2, selectIsaForEnv(true, "v2"));
    try std.testing.expectEqual(IsaTier.x86_64_v2, selectIsaForEnv(true, "baseline"));

    // Hardware/OS lacks AVX2 -> ALWAYS fail-closed to x86-64-v2 even if env asks for avx2
    try std.testing.expectEqual(IsaTier.x86_64_v2, selectIsaForEnv(false, null));
    try std.testing.expectEqual(IsaTier.x86_64_v2, selectIsaForEnv(false, "avx2"));
    try std.testing.expectEqual(IsaTier.x86_64_v2, selectIsaForEnv(false, "x86-64-v2"));
}

test "E3 ISA probe: real host ISA detection and TSFG_FORCE_ISA runtime toggle" {
    const allocator = std.testing.allocator;
    var saved_buf: [64]u8 = undefined;
    const prev_env = platform.getEnvBuf(FORCE_ISA_ENV, &saved_buf);
    defer {
        if (prev_env) |pv| {
            platform.setEnv(allocator, FORCE_ISA_ENV, pv);
        } else {
            platform.unsetEnv(allocator, FORCE_ISA_ENV);
        }
        _ = refreshActiveIsa();
    }

    if (comptime platform.IS_AARCH64) {
        platform.setEnv(allocator, FORCE_ISA_ENV, "x86-64-v2");
        const probe = probeHostIsa();
        try std.testing.expectEqual(@as(u32, 0), probe.max_cpuid_leaf);
        try std.testing.expect(!probe.hw_avx2_usable);
        try std.testing.expectEqual(IsaTier.arm64_neon, probe.selected);
        try std.testing.expectEqual(IsaTier.arm64_neon, detectHostIsa());
        try std.testing.expectEqual(IsaTier.arm64_neon, refreshActiveIsa());
        try std.testing.expectEqual(IsaTier.arm64_neon, activeIsa());
        return;
    }

    // 1. Force baseline x86-64-v2 via TSFG_FORCE_ISA
    platform.setEnv(allocator, FORCE_ISA_ENV, "x86-64-v2");
    const forced_probe = probeHostIsa();
    try std.testing.expect(forced_probe.forced_baseline);
    try std.testing.expectEqual(IsaTier.x86_64_v2, forced_probe.selected);
    try std.testing.expectEqual(IsaTier.x86_64_v2, refreshActiveIsa());
    try std.testing.expectEqual(IsaTier.x86_64_v2, activeIsa());

    // 2. Clear TSFG_FORCE_ISA -> matches real host CPUID + XGETBV capabilities
    platform.unsetEnv(allocator, FORCE_ISA_ENV);
    const auto_probe = probeHostIsa();
    try std.testing.expect(!auto_probe.forced_baseline);
    if (auto_probe.hw_avx2_usable) {
        try std.testing.expect(auto_probe.hw_osxsave);
        try std.testing.expect(auto_probe.hw_avx);
        try std.testing.expect(auto_probe.os_ymm_state);
        try std.testing.expect(auto_probe.hw_avx2);
        try std.testing.expectEqual(IsaTier.avx2, auto_probe.selected);
        try std.testing.expectEqual(IsaTier.avx2, refreshActiveIsa());
    } else {
        try std.testing.expectEqual(IsaTier.x86_64_v2, auto_probe.selected);
        try std.testing.expectEqual(IsaTier.x86_64_v2, refreshActiveIsa());
    }
}

test "E3 DualIsaKernelPair and multi-ISA symbol resolution (x86_64 v2/avx2 vs arm64_neon)" {
    const FnTy = *const fn (i32) i32;
    const S = struct {
        fn implV2(x: i32) i32 {
            return x + 2;
        }
        fn implAvx2(x: i32) i32 {
            return x + 200;
        }
        fn implNeon(x: i32) i32 {
            return x + 128;
        }
    };
    const pair = DualIsaKernelPair(FnTy){
        .v2 = &S.implV2,
        .avx2 = &S.implAvx2,
        .neon = &S.implNeon,
    };
    try std.testing.expectEqual(@as(i32, 12), pair.selectForIsa(.x86_64_v2)(10));
    try std.testing.expectEqual(@as(i32, 210), pair.selectForIsa(.avx2)(10));
    try std.testing.expectEqual(@as(i32, 138), pair.selectForIsa(.arm64_neon)(10));

    const v2_only = DualIsaKernelPair(FnTy){ .v2 = &S.implV2, .avx2 = null, .neon = null };
    try std.testing.expectEqual(@as(i32, 12), v2_only.selectForIsa(.avx2)(10));
    try std.testing.expectEqual(@as(i32, 12), v2_only.selectForIsa(.arm64_neon)(10));

    // Verify _neon resolution on arm64_neon and strict refusal of x86 _v2 fallback on non-x86_64.
    const alloc = std.testing.allocator;
    const FakeEntry = struct { name: []const u8, ptr: platform.SymbolPtr };
    const FakeLib = struct {
        entries: []const FakeEntry,
        fn lookup(self: @This(), sym_z: [*:0]const u8) ?platform.SymbolPtr {
            const s = std.mem.span(sym_z);
            for (self.entries) |e| {
                if (std.mem.eql(u8, e.name, s)) return e.ptr;
            }
            return null;
        }
    };

    const p_v2: platform.SymbolPtr = @ptrCast(&S.implV2);
    const p_avx2: platform.SymbolPtr = @ptrCast(&S.implAvx2);
    const p_neon: platform.SymbolPtr = @ptrCast(&S.implNeon);

    const mixed_lib = FakeLib{ .entries = &.{
        .{ .name = "sys_move_v2", .ptr = p_v2 },
        .{ .name = "sys_move_avx2", .ptr = p_avx2 },
        .{ .name = "sys_move_neon", .ptr = p_neon },
        .{ .name = "sys_legacy", .ptr = p_neon },
    } };
    const v2_only_lib = FakeLib{ .entries = &.{
        .{ .name = "sys_move_v2", .ptr = p_v2 },
    } };

    // arm64_neon resolves _neon cleanly
    const r_neon = resolveKernelSymbolWithLookup(alloc, mixed_lib, FakeLib.lookup, "sys_move", .arm64_neon).?;
    try std.testing.expectEqual(IsaTier.arm64_neon, r_neon.isa);
    try std.testing.expectEqual(p_neon, r_neon.ptr);
    try std.testing.expect(!r_neon.used_fallback);

    // Explicit _neon accepted on arm64_neon, rejected on x86_64
    const r_neon_exp = resolveKernelSymbolWithLookup(alloc, mixed_lib, FakeLib.lookup, "sys_move_neon", .arm64_neon).?;
    try std.testing.expectEqual(IsaTier.arm64_neon, r_neon_exp.isa);
    try std.testing.expectEqual(@as(?ResolvedKernelSymbol, null), resolveKernelSymbolWithLookup(alloc, mixed_lib, FakeLib.lookup, "sys_move_neon", .x86_64_v2));

    // arm64_neon MUST NOT fall back to x86 _v2
    try std.testing.expectEqual(@as(?ResolvedKernelSymbol, null), resolveKernelSymbolWithLookup(alloc, v2_only_lib, FakeLib.lookup, "sys_move", .arm64_neon));
    try std.testing.expectEqual(@as(?ResolvedKernelSymbol, null), resolveKernelSymbolWithLookup(alloc, v2_only_lib, FakeLib.lookup, "sys_move_v2", .arm64_neon));

    // x86_64 avx2 falls back to _v2 cleanly when _avx2 is absent
    const r_x86_fb = resolveKernelSymbolWithLookup(alloc, v2_only_lib, FakeLib.lookup, "sys_move", .avx2).?;
    try std.testing.expectEqual(IsaTier.x86_64_v2, r_x86_fb.isa);
    try std.testing.expect(r_x86_fb.used_fallback);

    // Legacy unsuffixed symbol resolves with arm64_neon tier on aarch64
    const r_leg = resolveKernelSymbolWithLookup(alloc, mixed_lib, FakeLib.lookup, "sys_legacy", .arm64_neon).?;
    try std.testing.expectEqual(IsaTier.arm64_neon, r_leg.isa);
    try std.testing.expectEqual(p_neon, r_leg.ptr);

    // wasm_simd128 uses empty suffix per contracts/tmeta.schema.json 1.3.0
    try std.testing.expectEqualStrings("", IsaTier.wasm_simd128.symbolSuffix());
    try std.testing.expectEqualStrings("", IsaTier.wasm_simd128.suffix());

    const wasm_lib = FakeLib{ .entries = &.{
        .{ .name = "sys_move", .ptr = p_v2 },
    } };
    const r_wasm_direct = resolveKernelSymbolWithLookup(alloc, wasm_lib, FakeLib.lookup, "sys_move", .wasm_simd128).?;
    try std.testing.expectEqual(IsaTier.wasm_simd128, r_wasm_direct.isa);
    try std.testing.expectEqual(p_v2, r_wasm_direct.ptr);
    try std.testing.expect(!r_wasm_direct.used_fallback);

    // wasm_simd128 strips _avx2 and falls back to unsuffixed "<sym>" cleanly
    const r_wasm_avx2_fb = resolveKernelSymbolWithLookup(alloc, wasm_lib, FakeLib.lookup, "sys_move_avx2", .wasm_simd128).?;
    try std.testing.expectEqual(IsaTier.wasm_simd128, r_wasm_avx2_fb.isa);
    try std.testing.expectEqual(p_v2, r_wasm_avx2_fb.ptr);
    try std.testing.expect(r_wasm_avx2_fb.used_fallback);

    // wasm_simd128 MUST NOT fall back to x86 _v2 or arm64 _neon
    try std.testing.expectEqual(@as(?ResolvedKernelSymbol, null), resolveKernelSymbolWithLookup(alloc, v2_only_lib, FakeLib.lookup, "sys_move", .wasm_simd128));
    try std.testing.expectEqual(@as(?ResolvedKernelSymbol, null), resolveKernelSymbolWithLookup(alloc, v2_only_lib, FakeLib.lookup, "sys_move_avx2", .wasm_simd128));
    try std.testing.expectEqual(@as(?ResolvedKernelSymbol, null), resolveKernelSymbolWithLookup(alloc, v2_only_lib, FakeLib.lookup, "sys_move_v2", .wasm_simd128));
    try std.testing.expectEqual(@as(?ResolvedKernelSymbol, null), resolveKernelSymbolWithLookup(alloc, mixed_lib, FakeLib.lookup, "sys_move_neon", .wasm_simd128));
}
