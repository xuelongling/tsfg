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

    pub fn name(self: IsaTier) []const u8 {
        return switch (self) {
            .x86_64_v2 => "x86-64-v2",
            .avx2 => "avx2",
            .wasm_simd128 => "wasm-simd128",
        };
    }

    pub fn symbolSuffix(self: IsaTier) []const u8 {
        return switch (self) {
            .x86_64_v2 => "_v2",
            .avx2 => "_avx2",
            .wasm_simd128 => "_simd128",
        };
    }
};

pub const IsaProbeResult = struct {
    max_cpuid_leaf: u32 = 0,
    hw_osxsave: bool = false,
    hw_avx: bool = false,
    os_ymm_state: bool = false,
    hw_avx2: bool = false,
    hw_avx2_usable: bool = false,
    forced_baseline: bool = false,
    selected: IsaTier = if (platform.IS_WASM) .wasm_simd128 else .x86_64_v2,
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
    if (force_isa_env) |env_val| {
        if (isForceBaselineValue(env_val)) return .x86_64_v2;
    }
    return if (hw_avx2_usable) .avx2 else .x86_64_v2;
}

/// Probe host CPUID + OS XGETBV YMM state and apply `TSFG_FORCE_ISA` policy.
/// On `wasm32-web`, returns fixed-width `.wasm_simd128` at comptime with zero CPUID calls.
pub fn probeHostIsa() IsaProbeResult {
    if (comptime platform.IS_WASM) {
        return .{ .selected = .wasm_simd128 };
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

// Atomic startup-cached ISA tier (`0 = uninitialized`, `1 = x86-64-v2`, `2 = avx2`).
var cached_isa_state = std.atomic.Value(u8).init(0);

/// Refresh the cached process-wide active ISA tier (probes CPUID + XGETBV + `TSFG_FORCE_ISA`).
pub fn refreshActiveIsa() IsaTier {
    if (comptime platform.IS_WASM) return .wasm_simd128;
    const tier = probeHostIsa().selected;
    const enc: u8 = if (tier == .avx2) 2 else 1;
    cached_isa_state.store(enc, .release);
    return tier;
}

/// Return the startup-detected active ISA tier (`x86-64-v2`, `avx2`, or comptime `wasm_simd128`).
pub fn activeIsa() IsaTier {
    if (comptime platform.IS_WASM) return .wasm_simd128;
    const cur = cached_isa_state.load(.acquire);
    if (cur == 1) return .x86_64_v2;
    if (cur == 2) return .avx2;
    return refreshActiveIsa();
}

/// Typed dual-ISA kernel pair (`v2` baseline + optional `avx2` variant) with zero-overhead selection.
pub fn DualIsaKernelPair(comptime FnPtr: type) type {
    return struct {
        v2: FnPtr,
        avx2: ?FnPtr = null,

        pub fn selectForIsa(self: @This(), tier: IsaTier) FnPtr {
            if (tier == .avx2) {
                if (self.avx2) |fast| return fast;
            }
            return self.v2;
        }

        pub fn select(self: @This()) FnPtr {
            return self.selectForIsa(activeIsa());
        }
    };
}

fn lookupSuffixed(
    allocator: std.mem.Allocator,
    lib: platform.DynLibHandle,
    stem: []const u8,
    suffix: []const u8,
) ?platform.SymbolPtr {
    const full = std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ stem, suffix }, 0) catch return null;
    defer allocator.free(full);
    return platform.lookupSymbol(lib, full.ptr);
}

fn lookupExact(
    allocator: std.mem.Allocator,
    lib: platform.DynLibHandle,
    sym: []const u8,
) ?platform.SymbolPtr {
    const sym_z = allocator.dupeZ(u8, sym) catch return null;
    defer allocator.free(sym_z);
    return platform.lookupSymbol(lib, sym_z.ptr);
}

/// Resolve a dual-ISA (`<sym>_avx2` / `<sym>_v2`) or legacy single-ISA (`<sym>`) native kernel
/// symbol from `lib` for the requested `tier`, strictly refusing `_avx2` when `tier == .x86_64_v2`.
pub fn resolveKernelSymbolForIsa(
    allocator: std.mem.Allocator,
    lib: platform.DynLibHandle,
    requested_sym: []const u8,
    tier: IsaTier,
) ?ResolvedKernelSymbol {
    if (std.mem.endsWith(u8, requested_sym, "_v2")) {
        const ptr = lookupExact(allocator, lib, requested_sym) orelse return null;
        return .{ .ptr = ptr, .isa = .x86_64_v2, .used_fallback = false };
    }
    if (std.mem.endsWith(u8, requested_sym, "_simd128")) {
        if (tier == .wasm_simd128) {
            if (lookupExact(allocator, lib, requested_sym)) |ptr| {
                return .{ .ptr = ptr, .isa = .wasm_simd128, .used_fallback = false };
            }
        }
        return null;
    }
    if (std.mem.endsWith(u8, requested_sym, "_avx2")) {
        if (tier == .avx2) {
            if (lookupExact(allocator, lib, requested_sym)) |ptr| {
                return .{ .ptr = ptr, .isa = .avx2, .used_fallback = false };
            }
        }
        const stem = requested_sym[0 .. requested_sym.len - 5];
        const fallback_tier: IsaTier = if (tier == .wasm_simd128) .wasm_simd128 else .x86_64_v2;
        if (lookupSuffixed(allocator, lib, stem, fallback_tier.symbolSuffix())) |ptr| {
            return .{ .ptr = ptr, .isa = fallback_tier, .used_fallback = true };
        }
        return null;
    }

    if (tier == .avx2) {
        if (lookupSuffixed(allocator, lib, requested_sym, "_avx2")) |ptr| {
            return .{ .ptr = ptr, .isa = .avx2, .used_fallback = false };
        }
        if (lookupSuffixed(allocator, lib, requested_sym, "_v2")) |ptr| {
            return .{ .ptr = ptr, .isa = .x86_64_v2, .used_fallback = true };
        }
    } else {
        if (lookupSuffixed(allocator, lib, requested_sym, tier.symbolSuffix())) |ptr| {
            return .{ .ptr = ptr, .isa = tier, .used_fallback = false };
        }
    }

    // Legacy single-ISA symbol fallback (e.g. `tsfg_chunk_integrate_f32_vec4`).
    const exact = lookupExact(allocator, lib, requested_sym) orelse return null;
    return .{ .ptr = exact, .isa = if (tier == .wasm_simd128) .wasm_simd128 else .x86_64_v2, .used_fallback = false };
}

/// Resolve a dual-ISA or legacy kernel symbol using the runtime active ISA (`activeIsa()`).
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

test "E3 ISA probe: real CPUID + XGETBV probe and TSFG_FORCE_ISA=x86-64-v2 runtime toggle" {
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

test "E3 DualIsaKernelPair dispatches v2 vs avx2 cleanly without executing unguarded AVX2" {
    const FnTy = *const fn (i32) i32;
    const S = struct {
        fn implV2(x: i32) i32 {
            return x + 2;
        }
        fn implAvx2(x: i32) i32 {
            return x + 200;
        }
    };
    const pair = DualIsaKernelPair(FnTy){
        .v2 = &S.implV2,
        .avx2 = &S.implAvx2,
    };
    try std.testing.expectEqual(@as(i32, 12), pair.selectForIsa(.x86_64_v2)(10));
    try std.testing.expectEqual(@as(i32, 210), pair.selectForIsa(.avx2)(10));

    const v2_only = DualIsaKernelPair(FnTy){ .v2 = &S.implV2, .avx2 = null };
    try std.testing.expectEqual(@as(i32, 12), v2_only.selectForIsa(.avx2)(10));
}
