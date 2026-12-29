// SPDX-License-Identifier: MIT
// Pure-software cross-platform IEEE-754 deterministic transcendental math library.
// Zero host libm calls, zero hardware FMA (`@mulAdd` forbidden), `@setFloatMode(.strict)`.
// Guarantees bit-exact identical outputs across x86-64, ARM64, and wasm32, and canonical
// quiet NaN (`0x7ff8000000000000` for f64, `0x7fc00000` for f32).

const std = @import("std");
const values = @import("values.zig");
const numeric_ops = @import("numeric-ops.zig");

pub const CANON_NAN_F64_BITS: u64 = values.CANON_NAN_F64_BITS;
pub const CANON_NAN_F32_BITS: u32 = values.CANON_NAN_F32_BITS;

const F64_CANON_NAN: f64 = @bitCast(CANON_NAN_F64_BITS);
const F64_POS_INF: f64 = @bitCast(@as(u64, 0x7FF0_0000_0000_0000));
const F64_NEG_INF: f64 = @bitCast(@as(u64, 0xFFF0_0000_0000_0000));
const F64_MANT_MASK: u64 = 0x000F_FFFF_FFFF_FFFF;
const TWO_54: f64 = @bitCast(@as(u64, 0x4350_0000_0000_0000)); // 2^54

// Exact high/low split of 1 / ln(2) for doubled-precision log2(x) (fdlibm e_log2).
const IVLN2_HI: f64 = @bitCast(@as(u64, 0x3FF7_1547_652B_82FE));
const IVLN2_LO: f64 = @bitCast(@as(u64, 0x3C77_77D0_FFDA_0D24));

/// Packed 8-byte pair matching `Vec2f` layout (`x = sin`, `y = cos`).
pub const SinCosF32 = extern struct {
    x: f32,
    y: f32,
};

comptime {
    if (@sizeOf(SinCosF32) != 8) @compileError("SinCosF32 must be 8 bytes");
}

pub inline fn canonF64(v: f64) f64 {
    return numeric_ops.canonF64Val(v);
}

pub inline fn canonF32(v: f32) f32 {
    return numeric_ops.canonF32Val(v);
}

pub fn detSinF64(x: f64) f64 {
    @setFloatMode(.strict);
    return numeric_ops.detSinF64(x);
}

pub fn detCosF64(x: f64) f64 {
    @setFloatMode(.strict);
    return numeric_ops.detCosF64(x);
}

pub fn detAtan2F64(y: f64, x: f64) f64 {
    @setFloatMode(.strict);
    return numeric_ops.detAtan2F64(y, x);
}

pub fn detAcosF64(x: f64) f64 {
    @setFloatMode(.strict);
    return numeric_ops.detAcosF64(x);
}

pub fn detExpF64(x: f64) f64 {
    @setFloatMode(.strict);
    return numeric_ops.detExpF64(x);
}

pub fn detSqrtF64(x: f64) f64 {
    @setFloatMode(.strict);
    return numeric_ops.detSqrtF64(x);
}

pub fn detSinF32(x: f32) f32 {
    @setFloatMode(.strict);
    return numeric_ops.detSinF32(x);
}

pub fn detCosF32(x: f32) f32 {
    @setFloatMode(.strict);
    return numeric_ops.detCosF32(x);
}

pub fn detSinCosF32(x: f32) SinCosF32 {
    @setFloatMode(.strict);
    return .{
        .x = numeric_ops.detSinF32(x),
        .y = numeric_ops.detCosF32(x),
    };
}

pub fn detAtan2F32(y: f32, x: f32) f32 {
    @setFloatMode(.strict);
    return numeric_ops.detAtan2F32(y, x);
}

pub fn detAcosF32(x: f32) f32 {
    @setFloatMode(.strict);
    return numeric_ops.detAcosF32(x);
}

pub fn detExpF32(x: f32) f32 {
    @setFloatMode(.strict);
    return numeric_ops.detExpF32(x);
}

/// Pure-software doubled-precision `log2(x)` (zero libm, zero FMA).
/// Exact 0 ULP on every power of 2 (normal and subnormal); `< 1 ULP` elsewhere.
pub fn detLog2F64(x_in: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x_in) or x_in < 0.0) return F64_CANON_NAN;
    if (x_in == 0.0) return F64_NEG_INF;
    if (std.math.isPositiveInf(x_in)) return F64_POS_INF;
    if (x_in == 1.0) return 0.0;

    var x = x_in;
    var k: i32 = 0;
    var bits: u64 = @bitCast(x);
    if ((bits >> 52) == 0) {
        x = x * TWO_54;
        k = -54;
        bits = @bitCast(x);
    }
    const raw_exp: i32 = @intCast((bits >> 52) & 0x7FF);
    k += raw_exp - 1023;
    const mant: u64 = bits & F64_MANT_MASK;
    if (mant == 0) {
        return @as(f64, @floatFromInt(k));
    }

    var frac_bits: u64 = mant | (@as(u64, 1023) << 52);
    if (mant > 0x0006_A09E_667F_3BCD) {
        k += 1;
        frac_bits = mant | (@as(u64, 1022) << 52);
    }
    const m: f64 = @bitCast(frac_bits);
    const f = m - 1.0;

    // fdlibm minimax coefficients for ln(1 + f) = f - 0.5*f^2 + s*(0.5*f^2 + R(z))
    const LG1: f64 = @bitCast(@as(u64, 0x3FE5_5555_5555_5593));
    const LG2: f64 = @bitCast(@as(u64, 0x3FD9_9999_9997_FA04));
    const LG3: f64 = @bitCast(@as(u64, 0x3FD2_4924_9422_9359));
    const LG4: f64 = @bitCast(@as(u64, 0x3FCC_71C5_1D8E_78AF));
    const LG5: f64 = @bitCast(@as(u64, 0x3FC7_4664_96CB_03DE));
    const LG6: f64 = @bitCast(@as(u64, 0x3FC3_9A09_D078_C69F));
    const LG7: f64 = @bitCast(@as(u64, 0x3FC2_F112_DF3E_5244));

    const s = f / (2.0 + f);
    const z = s * s;
    const w = z * z;
    const r = z * (LG1 + w * (LG3 + w * (LG5 + w * LG7))) +
        w * (LG2 + w * (LG4 + w * LG6));
    const hfsq = 0.5 * f * f;

    // Doubled-precision ln(m) = hi + lo with exact TwoSum cancellation tracking
    const b_hi = f - hfsq;
    const b_lo = ((f - b_hi) - hfsq) + s * (hfsq + r);
    const ln_hi: f64 = @bitCast(@as(u64, @bitCast(b_hi + b_lo)) & 0xFFFF_FFFF_F800_0000);
    const ln_lo = (b_hi - ln_hi) + b_lo;

    // Multiply (ln_hi + ln_lo) * (IVLN2_HI + IVLN2_LO) without FMA
    const p_hi = ln_hi * IVLN2_HI;
    const p_lo = ln_hi * IVLN2_LO + ln_lo * IVLN2_HI + ln_lo * IVLN2_LO;

    const dk: f64 = @floatFromInt(k);
    const sum_hi = dk + p_hi;
    const err = if (@abs(dk) >= @abs(p_hi))
        (dk - sum_hi) + p_hi
    else
        (p_hi - sum_hi) + dk;
    return canonF64(sum_hi + (err + p_lo));
}

pub fn detLog2F32(x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32(@floatCast(detLog2F64(@as(f64, x))));
}

// ============================================================================
// Pure-software C-ABI exports (bit-exact across host / AOT / wasm32)
// ============================================================================
pub export fn tsfg_det_sin_f32(x: f32) callconv(.c) f32 {
    return detSinF32(x);
}
pub export fn tsfg_det_sin_f64(x: f64) callconv(.c) f64 {
    return detSinF64(x);
}
pub export fn tsfg_det_cos_f32(x: f32) callconv(.c) f32 {
    return detCosF32(x);
}
pub export fn tsfg_det_cos_f64(x: f64) callconv(.c) f64 {
    return detCosF64(x);
}
pub export fn tsfg_det_sincos_f32(x: f32) callconv(.c) u64 {
    const sc = detSinCosF32(x);
    const lo: u64 = @as(u32, @bitCast(sc.x));
    const hi: u64 = @as(u32, @bitCast(sc.y));
    return lo | (hi << 32);
}
pub export fn tsfg_det_atan2_f32(y: f32, x: f32) callconv(.c) f32 {
    return detAtan2F32(y, x);
}
pub export fn tsfg_det_atan2_f64(y: f64, x: f64) callconv(.c) f64 {
    return detAtan2F64(y, x);
}
pub export fn tsfg_det_acos_f32(x: f32) callconv(.c) f32 {
    return detAcosF32(x);
}
pub export fn tsfg_det_exp_f32(x: f32) callconv(.c) f32 {
    return detExpF32(x);
}
pub export fn tsfg_det_log2_f32(x: f32) callconv(.c) f32 {
    return detLog2F32(x);
}
pub export fn tsfg_det_log2_f64(x: f64) callconv(.c) f64 {
    return detLog2F64(x);
}

// ============================================================================
// Unit tests: special values, exact powers, Payne-Hanek range, ULP accuracy
// ============================================================================
fn ulpDiffF32(a: f32, b: f32) u32 {
    if (std.math.isNan(a) and std.math.isNan(b)) return 0;
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.maxInt(u32);
    const ia: i32 = @bitCast(a);
    const ib: i32 = @bitCast(b);
    const oa: i32 = if (ia < 0) (@as(i32, std.math.minInt(i32)) -% ia) else ia;
    const ob: i32 = if (ib < 0) (@as(i32, std.math.minInt(i32)) -% ib) else ib;
    const diff: i64 = @as(i64, oa) - @as(i64, ob);
    return @intCast(if (diff < 0) -diff else diff);
}

fn ulpDiffF64(a: f64, b: f64) u64 {
    if (std.math.isNan(a) and std.math.isNan(b)) return 0;
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.maxInt(u64);
    const ia: i64 = @bitCast(a);
    const ib: i64 = @bitCast(b);
    const oa: i128 = if (ia < 0) (@as(i128, std.math.minInt(i64)) - @as(i128, ia)) else ia;
    const ob: i128 = if (ib < 0) (@as(i128, std.math.minInt(i64)) - @as(i128, ib)) else ib;
    const diff: i128 = oa - ob;
    return @intCast(if (diff < 0) -diff else diff);
}

test "det-math: special cases, canonical NaN, and exact sin/cos pairing" {
    const payload_nan32: f32 = @bitCast(@as(u32, 0xFFC0_1234));
    const payload_nan64: f64 = @bitCast(@as(u64, 0xFFF8_1234_5678_9ABC));
    const inf32 = std.math.inf(f32);
    const inf64 = std.math.inf(f64);

    // Canonical quiet NaN on NaN / Inf / domain errors
    try std.testing.expectEqual(CANON_NAN_F32_BITS, @as(u32, @bitCast(detSinF32(payload_nan32))));
    try std.testing.expectEqual(CANON_NAN_F32_BITS, @as(u32, @bitCast(detSinF32(inf32))));
    try std.testing.expectEqual(CANON_NAN_F32_BITS, @as(u32, @bitCast(detCosF32(-inf32))));
    try std.testing.expectEqual(CANON_NAN_F32_BITS, @as(u32, @bitCast(detAcosF32(1.0001))));
    try std.testing.expectEqual(CANON_NAN_F32_BITS, @as(u32, @bitCast(detAcosF32(-1.0001))));
    try std.testing.expectEqual(CANON_NAN_F32_BITS, @as(u32, @bitCast(detLog2F32(-1.0))));
    try std.testing.expectEqual(CANON_NAN_F64_BITS, @as(u64, @bitCast(detSinF64(payload_nan64))));
    try std.testing.expectEqual(CANON_NAN_F64_BITS, @as(u64, @bitCast(detSinF64(inf64))));
    try std.testing.expectEqual(CANON_NAN_F64_BITS, @as(u64, @bitCast(detLog2F64(-0.5))));
    try std.testing.expectEqual(inf64, detLog2F64(inf64));
    try std.testing.expectEqual(-inf64, detLog2F64(0.0));
    try std.testing.expectEqual(inf64, detExpF64(inf64));
    try std.testing.expectEqual(CANON_NAN_F64_BITS, @as(u64, @bitCast(detAtan2F64(payload_nan64, 1.0))));

    // Signed zero and infinities
    try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(detSinF32(-0.0))));
    try std.testing.expectEqual(@as(u32, 0x0000_0000), @as(u32, @bitCast(detSinF32(0.0))));
    try std.testing.expectEqual(@as(f32, 1.0), detCosF32(-0.0));
    try std.testing.expectEqual(@as(f32, 1.0), detExpF32(-0.0));
    try std.testing.expectEqual(@as(f32, 0.0), detExpF32(-inf32));
    try std.testing.expectEqual(inf32, detExpF32(inf32));
    try std.testing.expectEqual(inf32, detExpF32(100.0));
    try std.testing.expectEqual(-inf32, detLog2F32(0.0));
    try std.testing.expectEqual(-inf32, detLog2F32(-0.0));
    try std.testing.expectEqual(inf32, detLog2F32(inf32));
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(detLog2F32(1.0))));
    try std.testing.expectEqual(@as(f32, 0.0), detAcosF32(1.0));

    // Exact C-ABI parity & detSinCosF32 consistency
    const angles = [_]f32{ -1000.0, -3.1415927, -1.0, -0.0, 0.0, 0.5, 1.234567, 1.0e8 };
    for (angles) |a| {
        const sc = detSinCosF32(a);
        try std.testing.expectEqual(@as(u32, @bitCast(detSinF32(a))), @as(u32, @bitCast(sc.x)));
        try std.testing.expectEqual(@as(u32, @bitCast(detCosF32(a))), @as(u32, @bitCast(sc.y)));
        const packed_sc = tsfg_det_sincos_f32(a);
        try std.testing.expectEqual(@as(u32, @bitCast(sc.x)), @as(u32, @truncate(packed_sc)));
        try std.testing.expectEqual(@as(u32, @bitCast(sc.y)), @as(u32, @truncate(packed_sc >> 32)));
    }
}

test "det-math: accuracy < 2 ULP for f32, < 4 ULP for f64, exact powers of 2 in log2" {
    // Exact powers of 2 for f32 (subnormals through normal max)
    var k32: i32 = -149;
    while (k32 <= 127) : (k32 += 1) {
        const x: f32 = std.math.ldexp(@as(f32, 1.0), k32);
        try std.testing.expectEqual(@as(f32, @floatFromInt(k32)), detLog2F32(x));
    }
    // Exact powers of 2 for f64 (subnormals through normal max)
    var k64: i32 = -1074;
    while (k64 <= 1023) : (k64 += 1) {
        const x: f64 = std.math.ldexp(@as(f64, 1.0), k64);
        try std.testing.expectEqual(@as(f64, @floatFromInt(k64)), detLog2F64(x));
    }

    // f32 transcendental accuracy (< 2 ULP vs f64 std.math reference)
    const test_angles = [_]f32{
        -1.0e20, -1.0e8, -823550.0, -1000.0, -12.345, -3.1415927, -1.5707964,
        -0.7853982, -0.1, -1.0e-5, 1.0e-5, 0.1, 0.7853982, 1.5707964, 3.1415927,
        12.345, 1000.0, 823550.0, 1.0e8, 1.0e20,
    };
    for (test_angles) |x| {
        const xd: f64 = x;
        const ref_s: f32 = @floatCast(@sin(xd));
        const ref_c: f32 = @floatCast(@cos(xd));
        try std.testing.expect(ulpDiffF32(detSinF32(x), ref_s) < 2);
        try std.testing.expect(ulpDiffF32(detCosF32(x), ref_c) < 2);
        try std.testing.expect(ulpDiffF64(detSinF64(xd), @sin(xd)) < 4);
        try std.testing.expect(ulpDiffF64(detCosF64(xd), @cos(xd)) < 4);
    }

    // atan2 f32/f64 accuracy
    const vals = [_]f32{ -100.0, -3.5, -1.0, -0.25, -0.0, 0.0, 0.25, 1.0, 3.5, 100.0 };
    for (vals) |y| {
        for (vals) |x| {
            const ref32: f32 = @floatCast(std.math.atan2(@as(f64, y), @as(f64, x)));
            try std.testing.expect(ulpDiffF32(detAtan2F32(y, x), ref32) < 2);
            try std.testing.expect(ulpDiffF64(detAtan2F64(y, x), std.math.atan2(@as(f64, y), @as(f64, x))) < 4);
        }
    }

    // acos f32 + Core IR lowering identity cross-check
    const unit_vals = [_]f32{ -1.0, -0.99999, -0.9, -0.5, -0.1, 0.0, 0.1, 0.5, 0.9, 0.99999, 1.0 };
    for (unit_vals) |x| {
        const xd: f64 = x;
        const ref32: f32 = @floatCast(std.math.acos(xd));
        try std.testing.expect(ulpDiffF32(detAcosF32(x), ref32) < 2);
        const ir_equiv: f32 = @floatCast(detAtan2F64(detSqrtF64((1.0 - xd) * (1.0 + xd)), xd));
        try std.testing.expect(ulpDiffF32(detAcosF32(x), ir_equiv) < 2);
    }

    // exp f32 accuracy
    const exp_vals = [_]f32{ -88.0, -20.0, -5.5, -1.0, -0.001, 0.0, 0.001, 1.0, 5.5, 20.0, 88.0 };
    for (exp_vals) |x| {
        const ref32: f32 = @floatCast(@exp(@as(f64, x)));
        try std.testing.expect(ulpDiffF32(detExpF32(x), ref32) < 2);
    }

    // log2 f32/f64 accuracy
    const log_vals = [_]f32{ 1.0e-38, 0.001, 0.25, 0.75, 0.9999, 1.0001, 1.5, 3.0, 10.0, 12345.678, 1.0e20 };
    for (log_vals) |x| {
        const xd: f64 = x;
        const ref32: f32 = @floatCast(@log2(xd));
        try std.testing.expect(ulpDiffF32(detLog2F32(x), ref32) < 2);
        try std.testing.expect(ulpDiffF64(detLog2F64(xd), @log2(xd)) < 4);
    }

    // Exact bit-vector check on deterministic representative inputs
    try std.testing.expectEqual(@as(u32, 0x3F00_0000), @as(u32, @bitCast(detCosF32(0.0) * 0.5)));
    try std.testing.expectEqual(@as(u32, 0x3F57_6AA4), @as(u32, @bitCast(detSinF32(1.0))));
    try std.testing.expectEqual(@as(u64, 0x3FEA_ED54_8F09_0CEE), @as(u64, @bitCast(detSinF64(1.0))));
}
