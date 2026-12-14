// SPDX-License-Identifier: MIT
//! Phase 6 S12 Unit & Integration Test Suite:
//!   1. Pure-software deterministic IEEE-754 transcendentals (`runtime/core/numeric-ops.zig`):
//!      `sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `atan2`, `exp`, `log`, `pow`, `sqrt`,
//!      `cbrt`, `hypot` (`f64` & `f32`), Canonical Quiet NaN (`0x7ff8000000000000` / `0x7fc00000`),
//!      exact 0-ULP integer `sqrt`, subnormals, huge angles, and special edge cases.
//!   2. Ed25519 `verifyStrict` fail-closed security:
//!      valid verify, wrong key, 1-byte tamper across every archive region, malleable/non-canonical
//!      signatures, identity/small-order keys, anti-downgrade, `base_build_hash` mismatch,
//!      W^X iOS/console native-section prohibition, and cold-mount ECS guard.
//!   3. 300-round deterministic adversarial `.tpak` mutation fuzzing (`>= 250` rounds):
//!      0 panics, 0 memory leaks (`std.testing.allocator`), 100% live-state preservation.
//!   4. Dual-slot `active_tpak`/`last_known_good_tpak` mount v1 -> execute -> mount v2 ->
//!      crash-sentinel trap -> rollback to v1 -> rollback to base -> rollback error,
//!      verifying `PatchRedirectTable` slot swap/restore and `FunctionCell` parity.
//!   5. 10,000-frame deterministic math & simulation bit-exact `.tpak` vs baseline parity
//!      (`0` ULP drift, identical SHA-256 across all 10,000 frames).
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const num_ops = rt_mod.numeric_ops;
const host_types = @import("../core/host-types.zig");
const c_eng = @import("../c-abi/engine.zig");
const hot_abi = @import("../c-abi/hot-reload-abi.zig");
const tpak = @import("tpak-loader.zig");
const types = @import("types.zig");
const manager = @import("manager.zig");

const Ed25519 = tpak.Ed25519;
const Sha256 = tpak.Sha256;
const TsfgVal = rt_mod.TsfgVal;
const HotReloadRuntime = manager.HotReloadRuntime;

const TEST_SEED: [32]u8 = .{
    0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0,
    0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
    0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10,
    0xa5, 0x5a, 0xc3, 0x3c, 0x0f, 0xf0, 0x99, 0x66,
};

const ALT_SEED: [32]u8 = .{
    0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x01, 0x02,
    0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a,
    0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80,
    0x90, 0xa0, 0xb0, 0xc0, 0xd0, 0xe0, 0xf0, 0x11,
};

const BASE_HASH: [32]u8 = [_]u8{0x42} ** 32;
const WRONG_BASE_HASH: [32]u8 = [_]u8{0x99} ** 32;

fn makeAddConstTbc(allocator: std.mem.Allocator, fn_name: []const u8, add_val: i32, sig_byte: u8) ![]u8 {
    var fid = [_]u8{0} ** 32;
    fid[0] = sig_byte;
    fid[1] = 0x7a;
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = add_val },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const fns = [_]bc.RawFnSpec{.{
        .function_id = fid,
        .param_count = 1,
        .reg_count = 3,
        .is_exported = true,
        .name = fn_name,
        .sig_hash = [_]u8{sig_byte} ** 32,
        .ops = &ops,
    }};
    return bc.encodeModule(allocator, .{
        .module_id = [_]u8{0x21} ** 32,
        .abi_hash = [_]u8{0x33} ** 32,
        .static_schema_hash = [_]u8{0} ** 32,
        .functions = &fns,
        .force_v3 = true,
    });
}

fn makeTrapDivZeroTbc(allocator: std.mem.Allocator, fn_name: []const u8, sig_byte: u8) ![]u8 {
    var fid = [_]u8{0} ** 32;
    fid[0] = sig_byte;
    fid[1] = 0xee;
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 },
        .{ .op = .div_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const fns = [_]bc.RawFnSpec{.{
        .function_id = fid,
        .param_count = 1,
        .reg_count = 3,
        .is_exported = true,
        .name = fn_name,
        .sig_hash = [_]u8{sig_byte} ** 32,
        .ops = &ops,
    }};
    return bc.encodeModule(allocator, .{
        .module_id = [_]u8{0x22} ** 32,
        .abi_hash = [_]u8{0x33} ** 32,
        .static_schema_hash = [_]u8{0} ** 32,
        .functions = &fns,
        .force_v3 = true,
    });
}

/// Builds a 2-arg `f64` physics/math tick function exercising `sin`, `cos`, `atan2`,
/// `pow`, `exp`, `log`, `sqrt` + strict `add_f64`/`sub_f64`/`mul_f64`/`div_f64`.
fn makeMathSimTickTbc(allocator: std.mem.Allocator) ![]u8 {
    const consts = [_]u64{
        @bitCast(@as(f64, 0.015625)), // c0 = dt (1/64)
        @bitCast(@as(f64, 1.0)), // c1 = 1.0
        @bitCast(@as(f64, 0.25)), // c2 = 0.25
        @bitCast(@as(f64, 1.5)), // c3 = exponent 1.5
        @bitCast(@as(f64, 0.001)), // c4 = damping
    };
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_f64, .dst = 2, .imm32 = 0 }, // r2 = dt
        .{ .op = .const_f64, .dst = 3, .imm32 = 1 }, // r3 = 1.0
        .{ .op = .const_f64, .dst = 4, .imm32 = 2 }, // r4 = 0.25
        .{ .op = .const_f64, .dst = 5, .imm32 = 3 }, // r5 = 1.5
        .{ .op = .const_f64, .dst = 6, .imm32 = 4 }, // r6 = 0.001
        // r7 = sin(r0), r8 = cos(r1), r9 = atan2(r7, r8)
        .{ .op = .math_unary, .dst = 7, .a = 0, .imm32 = @intFromEnum(bc.MathUnaryOp.sin) },
        .{ .op = .math_unary, .dst = 8, .a = 1, .imm32 = @intFromEnum(bc.MathUnaryOp.cos) },
        .{ .op = .math_binary, .dst = 9, .a = 7, .b = 8, .imm32 = @intFromEnum(bc.MathBinaryOp.atan2) },
        // r10 = sqrt(r0*r0 + r1*r1 + 1.0)
        .{ .op = .mul_f64, .dst = 10, .a = 0, .b = 0 },
        .{ .op = .mul_f64, .dst = 11, .a = 1, .b = 1 },
        .{ .op = .add_f64, .dst = 10, .a = 10, .b = 11 },
        .{ .op = .add_f64, .dst = 10, .a = 10, .b = 3 },
        .{ .op = .math_unary, .dst = 10, .a = 10, .imm32 = @intFromEnum(bc.MathUnaryOp.sqrt) },
        // r11 = log(r10 + 1.0), r12 = exp(-0.001 * r11), r13 = pow(r10, 1.5)
        .{ .op = .add_f64, .dst = 11, .a = 10, .b = 3 },
        .{ .op = .math_unary, .dst = 11, .a = 11, .imm32 = @intFromEnum(bc.MathUnaryOp.log) },
        .{ .op = .mul_f64, .dst = 12, .a = 11, .b = 6 },
        .{ .op = .neg_f64, .dst = 12, .a = 12 },
        .{ .op = .math_unary, .dst = 12, .a = 12, .imm32 = @intFromEnum(bc.MathUnaryOp.exp) },
        .{ .op = .math_binary, .dst = 13, .a = 10, .b = 5, .imm32 = @intFromEnum(bc.MathBinaryOp.pow) },
        // out = (r0 + dt * (r7 + r8 + 0.25 * r9)) * r12 + (r11 / r13) * dt
        .{ .op = .mul_f64, .dst = 14, .a = 4, .b = 9 },
        .{ .op = .add_f64, .dst = 15, .a = 7, .b = 8 },
        .{ .op = .add_f64, .dst = 15, .a = 15, .b = 14 },
        .{ .op = .mul_f64, .dst = 15, .a = 15, .b = 2 },
        .{ .op = .add_f64, .dst = 15, .a = 0, .b = 15 },
        .{ .op = .mul_f64, .dst = 15, .a = 15, .b = 12 },
        .{ .op = .div_f64, .dst = 14, .a = 11, .b = 13 },
        .{ .op = .mul_f64, .dst = 14, .a = 14, .b = 2 },
        .{ .op = .add_f64, .dst = 15, .a = 15, .b = 14 },
        .{ .op = .ret, .a = 15 },
    };
    const fns = [_]bc.RawFnSpec{.{
        .function_id = [_]u8{0x55} ** 32,
        .param_count = 2,
        .reg_count = 16,
        .is_exported = true,
        .name = "simStep",
        .sig_hash = [_]u8{0x77} ** 32,
        .ops = &ops,
    }};
    return bc.encodeModule(allocator, .{
        .module_id = [_]u8{0x55} ** 32,
        .abi_hash = [_]u8{0x33} ** 32,
        .static_schema_hash = [_]u8{0} ** 32,
        .const_pool_f64 = &consts,
        .functions = &fns,
        .force_v3 = true,
    });
}

fn baseNativeAdd10(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: ?*TsfgVal) callconv(.c) i32 {
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    if (out_val) |ov| ov.* = TsfgVal.fromI32(x + 10);
    return 0;
}

fn baseNativeMul2(_: ?*anyopaque, _: ?*anyopaque, args: ?[*]const TsfgVal, argc: u32, out_val: ?*TsfgVal) callconv(.c) i32 {
    const x: i32 = if (argc > 0 and args != null) args.?[0].asI32() else 0;
    if (out_val) |ov| ov.* = TsfgVal.fromI32(x * 2);
    return 0;
}

fn callRedirectTableSlot(
    slot_ptr: ?*anyopaque,
    eng: ?*anyopaque,
    args: []const TsfgVal,
    out_val: *TsfgVal,
) i32 {
    const fp: host_types.TsfgHotNativeFn = @ptrFromInt(@intFromPtr(slot_ptr.?));
    return fp(eng, null, if (args.len > 0) args.ptr else null, @intCast(args.len), out_val);
}

test "S12: Pure-software deterministic IEEE-754 transcendentals accuracy, edge cases, and Canonical Quiet NaN" {
    // 1. Exact 0-ULP integer binary64 & binary32 sqrt
    try std.testing.expectEqual(@as(u64, 0x3ff6a09e667f3bcd), @as(u64, @bitCast(num_ops.detSqrtF64(2.0))));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 3.0))), @as(u64, @bitCast(num_ops.detSqrtF64(9.0))));
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(num_ops.detSqrtF64(-0.0))));
    try std.testing.expectEqual(num_ops.CANON_NAN_F64_BITS, @as(u64, @bitCast(num_ops.detSqrtF64(-1.0))));
    try std.testing.expectEqual(@as(u32, 0x3fb504f3), @as(u32, @bitCast(num_ops.detSqrtF32(2.0))));
    try std.testing.expectEqual(num_ops.CANON_NAN_F32_BITS, @as(u32, @bitCast(num_ops.detSqrtF32(-4.0))));
    // Subnormal sqrt: sqrt(4 * 2^-1074) == 2^-536 == 0x1e70000000000000 (0 ULP exact)
    const sub_sq = num_ops.detSqrtF64(@bitCast(@as(u64, 4)));
    try std.testing.expectEqual(@as(u64, 0x1e70000000000000), @as(u64, @bitCast(sub_sq)));

    // 2. Trig identities across small, medium, and Payne-Hanek large angles
    const angles = [_]f64{ -1e9, -123456.789, -3.141592653589793, -0.75, -0.0, 0.0, 0.5, 1.2345, 7.5, 1e6, 1e12 };
    for (angles) |a| {
        const s = num_ops.detSinF64(a);
        const c = num_ops.detCosF64(a);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), s * s + c * c, 1e-14);
        if (@abs(c) > 1e-3) {
            try std.testing.expectApproxEqAbs(s / c, num_ops.detTanF64(a), 1e-12);
        }
    }
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(num_ops.detSinF64(-0.0))));
    try std.testing.expectEqual(@as(f64, 1.0), num_ops.detCosF64(-0.0));
    try std.testing.expectEqual(num_ops.CANON_NAN_F64_BITS, @as(u64, @bitCast(num_ops.detSinF64(std.math.inf(f64)))));
    try std.testing.expectEqual(num_ops.CANON_NAN_F64_BITS, @as(u64, @bitCast(num_ops.detCosF64(-std.math.inf(f64)))));
    try std.testing.expectEqual(num_ops.CANON_NAN_F64_BITS, @as(u64, @bitCast(num_ops.detTanF64(std.math.inf(f64)))));

    // 3. Inverse trig (`asin`, `acos`, `atan`, `atan2`)
    const unit_vals = [_]f64{ -1.0, -0.85, -0.5, -0.1, 0.0, 0.25, 0.5, 0.9, 1.0 };
    for (unit_vals) |u| {
        try std.testing.expectApproxEqAbs(std.math.pi * 0.5, num_ops.detAsinF64(u) + num_ops.detAcosF64(u), 1e-14);
        try std.testing.expectApproxEqAbs(u, num_ops.detSinF64(num_ops.detAsinF64(u)), 1e-14);
        try std.testing.expectApproxEqAbs(u, num_ops.detCosF64(num_ops.detAcosF64(u)), 1e-14);
    }
    try std.testing.expectEqual(num_ops.CANON_NAN_F64_BITS, @as(u64, @bitCast(num_ops.detAsinF64(1.5))));
    try std.testing.expectEqual(num_ops.CANON_NAN_F64_BITS, @as(u64, @bitCast(num_ops.detAcosF64(-1.5))));
    try std.testing.expectApproxEqAbs(std.math.pi * 0.25, num_ops.detAtanF64(1.0), 1e-15);
    try std.testing.expectApproxEqAbs(std.math.pi * 0.25, num_ops.detAtan2F64(1.0, 1.0), 1e-15);
    try std.testing.expectApproxEqAbs(-std.math.pi * 0.75, num_ops.detAtan2F64(-1.0, -1.0), 1e-15);
    try std.testing.expectApproxEqAbs(std.math.pi, num_ops.detAtan2F64(0.0, -0.0), 1e-15);

    // 4. `exp`, `log`, `pow`, `cbrt`, `hypot`
    const pos_vals = [_]f64{ 1e-12, 0.125, 0.5, 1.0, 2.718281828459045, 10.0, 12345.6789 };
    for (pos_vals) |v| {
        try std.testing.expectApproxEqRel(v, num_ops.detExpF64(num_ops.detLogF64(v)), 1e-13);
        try std.testing.expectApproxEqRel(v, num_ops.detPowF64(num_ops.detCbrtF64(v), 3.0), 1e-13);
    }
    try std.testing.expectEqual(@as(f64, 1024.0), num_ops.detPowF64(2.0, 10.0));
    try std.testing.expectEqual(@as(f64, -8.0), num_ops.detPowF64(-2.0, 3.0));
    try std.testing.expectEqual(@as(f64, 1.0), num_ops.detPowF64(std.math.nan(f64), 0.0));
    try std.testing.expectEqual(num_ops.CANON_NAN_F64_BITS, @as(u64, @bitCast(num_ops.detPowF64(1.0, std.math.inf(f64)))));
    try std.testing.expectEqual(num_ops.CANON_NAN_F64_BITS, @as(u64, @bitCast(num_ops.detLogF64(-0.5))));
    try std.testing.expectEqual(@as(f64, -3.0), num_ops.detCbrtF64(-27.0));
    try std.testing.expectEqual(@as(f64, 5.0), num_ops.detHypotF64(3.0, 4.0));
    try std.testing.expect(std.math.isFinite(num_ops.detHypotF64(1e200, 1e200)));
    try std.testing.expect(num_ops.detHypotF64(1e-200, 1e-200) > 0.0);
    try std.testing.expect(std.math.isPositiveInf(num_ops.detHypotF64(std.math.inf(f64), std.math.nan(f64))));

    // 5. `f32` wrappers + Canonical Quiet NaN check
    try std.testing.expectEqual(num_ops.CANON_NAN_F32_BITS, @as(u32, @bitCast(num_ops.detSinF32(std.math.inf(f32)))));
    try std.testing.expectEqual(num_ops.CANON_NAN_F32_BITS, @as(u32, @bitCast(num_ops.detLogF32(-1.0))));
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), num_ops.detHypotF32(3.0, 4.0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), num_ops.detExpF32(0.0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), num_ops.detCbrtF32(8.0), 1e-6);
}

test "S12: Ed25519 verifyStrict, tamper rejection, small-order key, anti-downgrade, base hash, W^X & cold-mount guard" {
    const alloc = std.testing.allocator;
    const kp = try Ed25519.KeyPair.generateDeterministic(TEST_SEED);
    const alt_kp = try Ed25519.KeyPair.generateDeterministic(ALT_SEED);
    const pk_bytes = kp.public_key.toBytes();
    const alt_pk_bytes = alt_kp.public_key.toBytes();

    const tbc1 = try makeAddConstTbc(alloc, "calc", 100, 0x11);
    defer alloc.free(tbc1);
    const tmeta = "{\"schema\":\"tsfg.tmeta\",\"components\":[]}";

    const entries = [_]tpak.TpakBuildEntry{.{
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = tpak.sigHash64FromDigest([_]u8{0x11} ** 32),
        .sig_sha256 = [_]u8{0x11} ** 32,
        .module_name = "game/combat",
        .fn_name = "calc",
        .bytecode_bytes = tbc1,
    }};

    const valid_tpak = try tpak.encodeTpakAlloc(alloc, .{
        .patch_epoch = 5,
        .flags = host_types.TSFG_TPAK_PLATFORM_IOS,
        .base_build_hash = BASE_HASH,
        .entries = &entries,
        .tmeta_json = tmeta,
    }, kp);
    defer alloc.free(valid_tpak);

    // 1. Valid archive passes `verifyStrict`
    var parsed = try tpak.verifyAndParseTpak(alloc, valid_tpak, pk_bytes, BASE_HASH, 4);
    defer parsed.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 5), parsed.header.patch_epoch);
    try std.testing.expectEqual(@as(usize, 1), parsed.entries.len);
    try std.testing.expectEqualStrings("game/combat", parsed.entries[0].module_name);
    try std.testing.expectEqualStrings("calc", parsed.entries[0].fn_name);
    try std.testing.expectEqualStrings(tmeta, parsed.metadata_section);

    // 2. Wrong public key rejected
    try std.testing.expectError(error.InvalidSignature, tpak.verifyAndParseTpak(alloc, valid_tpak, alt_pk_bytes, BASE_HASH, 0));

    // 3. Identity & small-order public keys rejected
    var identity_pk: [32]u8 = [_]u8{0} ** 32;
    identity_pk[0] = 1;
    try std.testing.expectError(error.InvalidSignature, tpak.verifyAndParseTpak(alloc, valid_tpak, identity_pk, BASE_HASH, 0));
    const zero_pk: [32]u8 = [_]u8{0} ** 32;
    if (tpak.verifyAndParseTpak(alloc, valid_tpak, zero_pk, BASE_HASH, 0)) |ok_v| {
        var tmp = ok_v;
        tmp.deinit(alloc);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expect(err == error.InvalidSignature or err == error.InvalidPublicKey);
    }
    var order2_pk: [32]u8 = [_]u8{0xff} ** 32;
    order2_pk[0] = 0xec;
    order2_pk[31] = 0x7f;
    if (tpak.verifyAndParseTpak(alloc, valid_tpak, order2_pk, BASE_HASH, 0)) |ok_v| {
        var tmp = ok_v;
        tmp.deinit(alloc);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expect(err == error.InvalidSignature or err == error.InvalidPublicKey);
    }

    // 4. Non-canonical malleable `s` in signature rejected by `verifyStrict`
    const mall_buf = try alloc.dupe(u8, valid_tpak);
    defer alloc.free(mall_buf);
    @memset(mall_buf[96..128], 0xff);
    try std.testing.expectError(error.InvalidSignature, tpak.verifyAndParseTpak(alloc, mall_buf, pk_bytes, BASE_HASH, 0));

    // 5. 1-byte tamper in header, signature, manifest, bytecode, and metadata
    const probe_offsets = [_]usize{ 8, 64, 100, 128, 160, valid_tpak.len - tmeta.len - 4, valid_tpak.len - 2 };
    for (probe_offsets) |off| {
        const mut = try alloc.dupe(u8, valid_tpak);
        defer alloc.free(mut);
        mut[off] ^= 0x01;
        if (tpak.verifyAndParseTpak(alloc, mut, pk_bytes, BASE_HASH, 0)) |ok_v| {
            var tmp = ok_v;
            tmp.deinit(alloc);
            return error.TestExpectedError;
        } else |_| {}
    }

    // 6. Anti-downgrade & wrong `base_build_hash`
    try std.testing.expectError(error.DowngradeRejected, tpak.verifyAndParseTpak(alloc, valid_tpak, pk_bytes, BASE_HASH, 5));
    try std.testing.expectError(error.DowngradeRejected, tpak.verifyAndParseTpak(alloc, valid_tpak, pk_bytes, BASE_HASH, 9));
    try std.testing.expectError(error.BaseBuildHashMismatch, tpak.verifyAndParseTpak(alloc, valid_tpak, pk_bytes, WRONG_BASE_HASH, 0));

    // 7. W^X prohibition: iOS / Console MUST reject `SignedNativeSection`
    const fake_native = "ELF_NATIVE_PAYLOAD";
    try std.testing.expectError(error.NativeSectionForbidden, tpak.encodeTpakAlloc(alloc, .{
        .patch_epoch = 6,
        .flags = host_types.TSFG_TPAK_PLATFORM_IOS,
        .base_build_hash = BASE_HASH,
        .entries = &entries,
        .native_payload = fake_native,
    }, kp));
    try std.testing.expectError(error.NativeSectionForbidden, tpak.encodeTpakAlloc(alloc, .{
        .patch_epoch = 6,
        .flags = host_types.TSFG_TPAK_PLATFORM_CONSOLE,
        .base_build_hash = BASE_HASH,
        .entries = &entries,
        .native_payload = fake_native,
    }, kp));

    // 8. Engine C-ABI fail-closed without public key AND cold-mount ECS live entity guard
    const eng = try c_eng.TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, c_eng.DEFAULT_INITIAL_SCHEMA);
    defer eng.destroy();

    try std.testing.expectEqual(
        host_types.TSFG_TPAK_ERR_NO_PUBLIC_KEY,
        hot_abi.tsfg_engine_mount_tpak(eng, valid_tpak.ptr, valid_tpak.len, null),
    );
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_set_tpak_public_key(eng, &pk_bytes));
    const cid = try eng.dynamic_world.registerComponent("Pos", 8, 4);
    _ = try eng.dynamic_world.spawn(@as(u64, 1) << @intCast(cid));
    try std.testing.expectEqual(
        host_types.TSFG_TPAK_ERR_NOT_COLD_MOUNT,
        hot_abi.tsfg_engine_mount_tpak(eng, valid_tpak.ptr, valid_tpak.len, null),
    );
}

test "S12: 300-round adversarial .tpak byte-mutation fuzzing (0 crashes, 0 leaks, 100% live-state preservation)" {
    const alloc = std.testing.allocator;
    const kp = try Ed25519.KeyPair.generateDeterministic(TEST_SEED);
    const pk_bytes = kp.public_key.toBytes();

    const tbc_v1 = try makeAddConstTbc(alloc, "score", 100, 0x21);
    defer alloc.free(tbc_v1);
    const tbc_v2 = try makeAddConstTbc(alloc, "score", 200, 0x21);
    defer alloc.free(tbc_v2);

    const sig64 = tpak.sigHash64FromDigest([_]u8{0x21} ** 32);
    const e1 = [_]tpak.TpakBuildEntry{.{
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = sig64,
        .sig_sha256 = [_]u8{0x21} ** 32,
        .module_name = "game/score",
        .fn_name = "score",
        .bytecode_bytes = tbc_v1,
    }};
    const e2 = [_]tpak.TpakBuildEntry{.{
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = sig64,
        .sig_sha256 = [_]u8{0x21} ** 32,
        .module_name = "game/score",
        .fn_name = "score",
        .bytecode_bytes = tbc_v2,
    }};

    const tpak_v1 = try tpak.encodeTpakAlloc(alloc, .{ .patch_epoch = 1, .base_build_hash = BASE_HASH, .entries = &e1 }, kp);
    defer alloc.free(tpak_v1);
    const tpak_v2 = try tpak.encodeTpakAlloc(alloc, .{ .patch_epoch = 2, .base_build_hash = BASE_HASH, .entries = &e2 }, kp);
    defer alloc.free(tpak_v2);

    const eng = try c_eng.TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, c_eng.DEFAULT_INITIAL_SCHEMA);
    defer eng.destroy();

    var table = [_]?*anyopaque{@ptrFromInt(@intFromPtr(&baseNativeAdd10))};
    const descs = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 1,
        .sig_hash = sig64,
        .fn_name = "score",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&baseNativeAdd10)),
    }};

    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_set_tpak_public_key(eng, &pk_bytes));
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_set_tpak_base_hash(eng, &BASE_HASH));
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_bind_patch_redirect_table(eng, &table, &descs, 1));
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_mount_tpak(eng, tpak_v1.ptr, tpak_v1.len, null));

    var prng = std.Random.DefaultPrng.init(0x5120_7FA1_C0DE_BEEF);
    const rand = prng.random();

    const FUZZ_ROUNDS: usize = 300;
    for (0..FUZZ_ROUNDS) |round| {
        const mode = round % 6;
        var mutated: []u8 = undefined;
        switch (mode) {
            0 => {
                mutated = try alloc.dupe(u8, tpak_v2);
                const off = rand.uintLessThan(usize, mutated.len);
                const bit: u3 = rand.int(u3);
                mutated[off] ^= (@as(u8, 1) << bit);
            },
            1 => {
                const new_len = rand.uintLessThan(usize, tpak_v2.len);
                mutated = try alloc.dupe(u8, tpak_v2[0..new_len]);
            },
            2 => {
                const extra = 1 + rand.uintLessThan(usize, 64);
                mutated = try alloc.alloc(u8, tpak_v2.len + extra);
                @memcpy(mutated[0..tpak_v2.len], tpak_v2);
                rand.bytes(mutated[tpak_v2.len..]);
            },
            3 => {
                mutated = try alloc.dupe(u8, tpak_v2);
                const field_off: usize = 16 + (round % 12) * 4;
                std.mem.writeInt(u32, mutated[field_off .. field_off + 4][0..4], 0xFFFF_FFFE, .little);
            },
            4 => {
                mutated = try alloc.dupe(u8, tpak_v2);
                for (0..4) |_| {
                    const off = rand.uintLessThan(usize, mutated.len);
                    mutated[off] ^= 0x5A;
                }
            },
            else => {
                const len = 1 + rand.uintLessThan(usize, 512);
                mutated = try alloc.alloc(u8, len);
                rand.bytes(mutated);
                if (len >= 4 and (round & 1) == 0) @memcpy(mutated[0..4], &tpak.TPAK_MAGIC);
            },
        }
        defer alloc.free(mutated);

        const rc = hot_abi.tsfg_engine_mount_tpak(eng, mutated.ptr, mutated.len, null);
        try std.testing.expect(rc != host_types.TSFG_TPAK_OK);
    }

    // Live v1 `.tpak` MUST be 100% preserved after 300 hostile fuzz attempts!
    var st = host_types.TsfgTpakStatus{};
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_get_tpak_status(eng, &st));
    try std.testing.expectEqual(@as(u32, 1), st.has_active_tpak);
    try std.testing.expectEqual(@as(u64, 1), st.active_epoch);
    try std.testing.expectEqual(@as(u32, @intCast(FUZZ_ROUNDS)), st.reject_count);

    var out = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), callRedirectTableSlot(table[0], eng, &.{TsfgVal.fromI32(7)}, &out));
    try std.testing.expectEqual(@as(i32, 107), out.asI32());
}

test "S12: Dual-slot mount v1 -> v2 -> trap sentinel -> rollback v1 -> rollback base + PatchRedirectTable zero-leak" {
    const alloc = std.testing.allocator;
    const kp = try Ed25519.KeyPair.generateDeterministic(TEST_SEED);
    const pk_bytes = kp.public_key.toBytes();

    const tbc_v1 = try makeAddConstTbc(alloc, "calc", 100, 0x31);
    defer alloc.free(tbc_v1);
    const tbc_v2_ok = try makeAddConstTbc(alloc, "calc", 200, 0x31);
    defer alloc.free(tbc_v2_ok);
    const tbc_v2_trap = try makeTrapDivZeroTbc(alloc, "scale", 0x32);
    defer alloc.free(tbc_v2_trap);

    const sig0 = tpak.sigHash64FromDigest([_]u8{0x31} ** 32);
    const sig1 = tpak.sigHash64FromDigest([_]u8{0x32} ** 32);

    const v1_entries = [_]tpak.TpakBuildEntry{.{
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = sig0,
        .sig_sha256 = [_]u8{0x31} ** 32,
        .module_name = "m/core",
        .fn_name = "calc",
        .bytecode_bytes = tbc_v1,
    }};
    const v2_entries = [_]tpak.TpakBuildEntry{
        .{
            .slot_id = 0,
            .function_id = 0,
            .patch_fn_idx = 0,
            .param_count = 1,
            .sig_hash = sig0,
            .sig_sha256 = [_]u8{0x31} ** 32,
            .module_name = "m/core",
            .fn_name = "calc",
            .bytecode_bytes = tbc_v2_ok,
        },
        .{
            .slot_id = 1,
            .function_id = 1,
            .patch_fn_idx = 0,
            .param_count = 1,
            .sig_hash = sig1,
            .sig_sha256 = [_]u8{0x32} ** 32,
            .module_name = "m/scale",
            .fn_name = "scale",
            .bytecode_bytes = tbc_v2_trap,
        },
    };

    const tpak_v1 = try tpak.encodeTpakAlloc(alloc, .{ .patch_epoch = 1, .base_build_hash = BASE_HASH, .entries = &v1_entries }, kp);
    defer alloc.free(tpak_v1);
    const tpak_v2 = try tpak.encodeTpakAlloc(alloc, .{ .patch_epoch = 2, .base_build_hash = BASE_HASH, .entries = &v2_entries }, kp);
    defer alloc.free(tpak_v2);

    const eng = try c_eng.TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, c_eng.DEFAULT_INITIAL_SCHEMA);
    defer eng.destroy();

    const base0_ptr: ?*anyopaque = @ptrFromInt(@intFromPtr(&baseNativeAdd10));
    const base1_ptr: ?*anyopaque = @ptrFromInt(@intFromPtr(&baseNativeMul2));
    var table = [2]?*anyopaque{ base0_ptr, base1_ptr };
    const descs = [2]host_types.TsfgPatchRedirectEntry{
        .{ .fn_id = 0, .param_count = 1, .sig_hash = sig0, .fn_name = "calc", .original_fn_ptr = base0_ptr },
        .{ .fn_id = 1, .param_count = 1, .sig_hash = sig1, .fn_name = "scale", .original_fn_ptr = base1_ptr },
    };

    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_set_tpak_public_key(eng, &pk_bytes));
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_set_tpak_base_hash(eng, &BASE_HASH));
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_bind_patch_redirect_table(eng, &table, &descs, 2));

    // Step 0: Unpatched base native execution
    var out = TsfgVal.undef();
    try std.testing.expectEqual(@as(i32, 0), callRedirectTableSlot(table[0], eng, &.{TsfgVal.fromI32(5)}, &out));
    try std.testing.expectEqual(@as(i32, 15), out.asI32());
    try std.testing.expectEqual(@as(i32, 0), callRedirectTableSlot(table[1], eng, &.{TsfgVal.fromI32(5)}, &out));
    try std.testing.expectEqual(@as(i32, 10), out.asI32());

    // Step 1: Mount v1 (via spec convenience `tsfg_engine_mount_patch_package`)
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_mount_patch_package(eng, tpak_v1.ptr, tpak_v1.len, &pk_bytes));
    try std.testing.expect(table[0] != base0_ptr);
    try std.testing.expectEqual(base1_ptr, table[1]);
    try std.testing.expectEqual(@as(i32, 0), callRedirectTableSlot(table[0], eng, &.{TsfgVal.fromI32(5)}, &out));
    try std.testing.expectEqual(@as(i32, 105), out.asI32());
    try std.testing.expectEqual(@as(i32, 0), callRedirectTableSlot(table[1], eng, &.{TsfgVal.fromI32(5)}, &out));
    try std.testing.expectEqual(@as(i32, 10), out.asI32());

    // Step 2: Mount v2 (epoch 2 -> v1 saved in `last_known_good_tpak`)
    var st = host_types.TsfgTpakStatus{};
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_mount_tpak(eng, tpak_v2.ptr, tpak_v2.len, &st));
    try std.testing.expectEqual(@as(u64, 2), st.active_epoch);
    try std.testing.expectEqual(@as(u32, 1), st.has_last_known_good);
    try std.testing.expectEqual(@as(u64, 1), st.last_known_good_epoch);
    try std.testing.expectEqual(@as(u32, 2), st.active_redirect_slots);

    try std.testing.expectEqual(@as(i32, 0), callRedirectTableSlot(table[0], eng, &.{TsfgVal.fromI32(5)}, &out));
    try std.testing.expectEqual(@as(i32, 205), out.asI32());

    // Step 3: Trigger divide-by-zero trap in v2 slot 1 -> crash sentinel increments!
    const trap_rc = callRedirectTableSlot(table[1], eng, &.{TsfgVal.fromI32(5)}, &out);
    try std.testing.expectEqual(c_eng.TRAP_DIVIDE_ZERO, trap_rc);
    c_eng.clearTrapIfIdle(eng);
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_get_tpak_status(eng, &st));
    try std.testing.expectEqual(@as(u32, 1), st.crash_sentinel_traps);

    // Step 4: Rollback #1 -> atomically restores v1 (slot 0 = v1, slot 1 = base1_ptr!)
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_rollback_tpak(eng, &st));
    try std.testing.expectEqual(@as(u32, 1), st.has_active_tpak);
    try std.testing.expectEqual(@as(u64, 1), st.active_epoch);
    try std.testing.expectEqual(@as(u32, 0), st.has_last_known_good);
    try std.testing.expectEqual(@as(u32, 0), st.crash_sentinel_traps);
    try std.testing.expectEqual(base1_ptr, table[1]);
    try std.testing.expectEqual(@as(i32, 0), callRedirectTableSlot(table[0], eng, &.{TsfgVal.fromI32(5)}, &out));
    try std.testing.expectEqual(@as(i32, 105), out.asI32());
    try std.testing.expectEqual(@as(i32, 0), callRedirectTableSlot(table[1], eng, &.{TsfgVal.fromI32(5)}, &out));
    try std.testing.expectEqual(@as(i32, 10), out.asI32());

    // Step 5: Rollback #2 (via spec convenience `tsfg_engine_rollback_patch_package`) -> restores unpatched base!
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_rollback_patch_package(eng));
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_get_tpak_status(eng, &st));
    try std.testing.expectEqual(@as(u32, 0), st.has_active_tpak);
    try std.testing.expectEqual(@as(u64, 0), st.active_epoch);
    try std.testing.expectEqual(@as(u32, 2), st.rollback_count);
    try std.testing.expectEqual(base0_ptr, table[0]);
    try std.testing.expectEqual(base1_ptr, table[1]);
    try std.testing.expectEqual(@as(i32, 0), callRedirectTableSlot(table[0], eng, &.{TsfgVal.fromI32(5)}, &out));
    try std.testing.expectEqual(@as(i32, 15), out.asI32());

    // Step 6: Rollback #3 with nothing mounted fails cleanly
    try std.testing.expectEqual(host_types.TSFG_TPAK_ERR_NO_ROLLBACK, hot_abi.tsfg_engine_rollback_tpak(eng, null));
}

test "S12: 10,000-frame deterministic math & simulation bit-exact .tpak vs baseline parity (0 ULP drift)" {
    const alloc = std.testing.allocator;
    const kp = try Ed25519.KeyPair.generateDeterministic(TEST_SEED);
    const pk_bytes = kp.public_key.toBytes();

    const sim_tbc = try makeMathSimTickTbc(alloc);
    defer alloc.free(sim_tbc);

    const sig64 = tpak.sigHash64FromDigest([_]u8{0x77} ** 32);
    const entries = [_]tpak.TpakBuildEntry{.{
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 2,
        .sig_hash = sig64,
        .sig_sha256 = [_]u8{0x77} ** 32,
        .module_name = "sim/orbital",
        .fn_name = "simStep",
        .bytecode_bytes = sim_tbc,
    }};
    const sim_tpak = try tpak.encodeTpakAlloc(alloc, .{
        .patch_epoch = 1,
        .base_build_hash = BASE_HASH,
        .entries = &entries,
    }, kp);
    defer alloc.free(sim_tpak);

    // Path A: Unpatched baseline VM execution across 10,000 ticks
    const base_rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 65536);
    defer base_rt.destroy();
    var base_mod = try bc.verifyAndPredecode(alloc, sim_tbc, null);
    defer base_mod.deinit();
    const base_vm = try vm.VmInstance.create(base_rt, &base_mod, &base_rt.capabilities, .{});
    defer base_vm.destroy();

    var hash_base = Sha256.init(.{});
    var x_base: f64 = 0.75;
    var y_base: f64 = -0.375;
    for (0..10_000) |_| {
        const res = base_vm.callFunctionInModuleReentrant(&base_mod, 0, &.{
            vm.TypedVal.fromF64Bits(@bitCast(x_base)),
            vm.TypedVal.fromF64Bits(@bitCast(y_base)),
        }, .{ .semantic_fuel = 100_000, .physical_instructions = 1_000_000, .call_depth = 32 }, null);
        try std.testing.expect(res.status == .ok);
        const next_x = res.value.asF64();
        const xb: u64 = @bitCast(next_x);
        var b8: [8]u8 = undefined;
        std.mem.writeInt(u64, &b8, xb, .little);
        hash_base.update(&b8);
        y_base = x_base;
        x_base = next_x;
    }
    var digest_base: [32]u8 = undefined;
    hash_base.final(&digest_base);

    // Path B: `.tpak`-patched VM execution routed through `PatchRedirectTable` trampoline across 10,000 ticks
    const eng = try c_eng.TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 1, c_eng.DEFAULT_INITIAL_SCHEMA);
    defer eng.destroy();
    var table = [_]?*anyopaque{@ptrFromInt(@intFromPtr(&baseNativeAdd10))};
    const descs = [_]host_types.TsfgPatchRedirectEntry{.{
        .fn_id = 0,
        .param_count = 2,
        .sig_hash = sig64,
        .fn_name = "simStep",
        .original_fn_ptr = @ptrFromInt(@intFromPtr(&baseNativeAdd10)),
    }};
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_set_tpak_public_key(eng, &pk_bytes));
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_set_tpak_base_hash(eng, &BASE_HASH));
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_bind_patch_redirect_table(eng, &table, &descs, 1));
    try std.testing.expectEqual(host_types.TSFG_TPAK_OK, hot_abi.tsfg_engine_mount_tpak(eng, sim_tpak.ptr, sim_tpak.len, null));

    var hash_tpak = Sha256.init(.{});
    var x_tpak: f64 = 0.75;
    var y_tpak: f64 = -0.375;
    for (0..10_000) |_| {
        eng.aot.fuel = 100_000;
        var out = TsfgVal.undef();
        const rc = callRedirectTableSlot(table[0], eng, &.{
            TsfgVal.fromF64Bits(@bitCast(x_tpak)),
            TsfgVal.fromF64Bits(@bitCast(y_tpak)),
        }, &out);
        try std.testing.expectEqual(@as(i32, 0), rc);
        const next_x = out.asF64();
        const xb: u64 = @bitCast(next_x);
        var b8: [8]u8 = undefined;
        std.mem.writeInt(u64, &b8, xb, .little);
        hash_tpak.update(&b8);
        y_tpak = x_tpak;
        x_tpak = next_x;
    }
    var digest_tpak: [32]u8 = undefined;
    hash_tpak.final(&digest_tpak);

    // 100% bit-for-bit identical SHA-256 and final IEEE-754 bits (0 ULP drift!)
    try std.testing.expectEqualSlices(u8, &digest_base, &digest_tpak);
    try std.testing.expectEqual(@as(u64, @bitCast(x_base)), @as(u64, @bitCast(x_tpak)));
    try std.testing.expect(std.math.isFinite(x_tpak));

    // Path C: 10,000-frame pure-software `numeric-ops.zig` deterministic math run (zero libm)
    var h_sw1 = Sha256.init(.{});
    var h_sw2 = Sha256.init(.{});
    inline for (.{ &h_sw1, &h_sw2 }) |hasher| {
        @setFloatMode(.strict);
        var px: f64 = 0.75;
        var py: f64 = -0.375;
        for (0..10_000) |_| {
            const s = num_ops.detSinF64(px);
            const c = num_ops.detCosF64(py);
            const ang = num_ops.detAtan2F64(s, c);
            const r = num_ops.detSqrtF64(px * px + py * py + 1.0);
            const lg = num_ops.detLogF64(r + 1.0);
            const damp = num_ops.detExpF64(-0.001 * lg);
            const pw = num_ops.detPowF64(r, 1.5);
            const nxt = (px + 0.015625 * (s + c + 0.25 * ang)) * damp + (lg / pw) * 0.015625;
            var b8: [8]u8 = undefined;
            std.mem.writeInt(u64, &b8, @bitCast(nxt), .little);
            hasher.update(&b8);
            py = px;
            px = nxt;
        }
    }
    var d_sw1: [32]u8 = undefined;
    var d_sw2: [32]u8 = undefined;
    h_sw1.final(&d_sw1);
    h_sw2.final(&d_sw2);
    try std.testing.expectEqualSlices(u8, &d_sw1, &d_sw2);
}

test "S12: HotReloadRuntime FunctionCell dual-slot .tpak mount -> v2 -> rollback v1 -> rollback base zero-leak" {
    const alloc = std.testing.allocator;
    const kp = try Ed25519.KeyPair.generateDeterministic(TEST_SEED);
    const pk_bytes = kp.public_key.toBytes();

    const base_tbc = try makeAddConstTbc(alloc, "calc", 10, 0x41);
    defer alloc.free(base_tbc);
    const v1_tbc = try makeAddConstTbc(alloc, "calc", 110, 0x41);
    defer alloc.free(v1_tbc);
    const v2_tbc = try makeAddConstTbc(alloc, "calc", 210, 0x41);
    defer alloc.free(v2_tbc);

    const sig64 = tpak.sigHash64FromDigest([_]u8{0x41} ** 32);
    const e1 = [_]tpak.TpakBuildEntry{.{
        .slot_id = tpak.TPAK_NO_SLOT,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = sig64,
        .sig_sha256 = [_]u8{0x41} ** 32,
        .module_name = "m/cell",
        .fn_name = "calc",
        .bytecode_bytes = v1_tbc,
    }};
    const e2 = [_]tpak.TpakBuildEntry{.{
        .slot_id = tpak.TPAK_NO_SLOT,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = sig64,
        .sig_sha256 = [_]u8{0x41} ** 32,
        .module_name = "m/cell",
        .fn_name = "calc",
        .bytecode_bytes = v2_tbc,
    }};

    const tpak_v1 = try tpak.encodeTpakAlloc(alloc, .{ .patch_epoch = 1, .base_build_hash = BASE_HASH, .entries = &e1 }, kp);
    defer alloc.free(tpak_v1);
    const tpak_v2 = try tpak.encodeTpakAlloc(alloc, .{ .patch_epoch = 2, .base_build_hash = BASE_HASH, .entries = &e2 }, kp);
    defer alloc.free(tpak_v2);

    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 65536);
    defer rt.destroy();
    var base_mod = try bc.verifyAndPredecode(alloc, base_tbc, null);
    defer base_mod.deinit();
    const vm_inst = try vm.VmInstance.create(rt, &base_mod, &rt.capabilities, .{});
    defer vm_inst.destroy();

    var hr = try HotReloadRuntime.init(alloc, rt, c_eng.DEFAULT_INITIAL_SCHEMA, &.{});
    defer hr.deinit();
    try hr.attachVmInstance(vm_inst, null);
    try hr.registerVmBaseFunction(0, .function, true, "calc", .{
        .signature_hash = &types.ZERO_DIGEST,
        .effect_hash = &types.ZERO_DIGEST,
        .capture_layout_hash = &types.ZERO_DIGEST,
        .static_schema_hash = c_eng.DEFAULT_INITIAL_SCHEMA,
    });

    try hr.tpak.setPublicKey(&hr, pk_bytes);
    hr.tpak.setBaseBuildHash(&hr, BASE_HASH);

    // Base cell -> 5 + 10 = 15
    try std.testing.expectEqual(@as(i32, 15), (try hr.invokeVal(0, null, &.{types.TsfgVal.fromI32(5)})).value.asI32());

    // Mount v1 -> 5 + 110 = 115
    try hr.tpak.mountTpak(&hr, tpak_v1, null, true);
    try std.testing.expectEqual(@as(i32, 115), (try hr.invokeVal(0, null, &.{types.TsfgVal.fromI32(5)})).value.asI32());

    // Mount v2 -> 5 + 210 = 215
    try hr.tpak.mountTpak(&hr, tpak_v2, null, true);
    try std.testing.expectEqual(@as(i32, 215), (try hr.invokeVal(0, null, &.{types.TsfgVal.fromI32(5)})).value.asI32());

    // Rollback to v1 -> 115
    try hr.tpak.rollbackTpak(&hr, true);
    try std.testing.expectEqual(@as(i32, 115), (try hr.invokeVal(0, null, &.{types.TsfgVal.fromI32(5)})).value.asI32());

    // Rollback to base -> 15
    try hr.tpak.rollbackTpak(&hr, true);
    try std.testing.expectEqual(@as(i32, 15), (try hr.invokeVal(0, null, &.{types.TsfgVal.fromI32(5)})).value.asI32());
}

