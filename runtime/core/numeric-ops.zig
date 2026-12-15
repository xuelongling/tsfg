// SPDX-License-Identifier: MIT
// Shared R01/ECMA-262 numeric, IEEE-754 strict float, binary16, and integer arithmetic primitives
// used identically by both the R05 Zig VM (`runtime/vm/`) and the AOT C-ABI (`runtime/tsfg-runtime.zig`).

const std = @import("std");
const values = @import("values.zig");

pub const CANON_NAN_F64_BITS = values.CANON_NAN_F64_BITS;
pub const CANON_NAN_F32_BITS = values.CANON_NAN_F32_BITS;

pub const IntDivError = error{
    DivideByZero,
    RemainderByZero,
};

pub fn canonF64(v: f64) u64 {
    if (std.math.isNan(v)) return CANON_NAN_F64_BITS;
    return @bitCast(v);
}

pub fn canonF32(v: f32) u32 {
    if (std.math.isNan(v)) return CANON_NAN_F32_BITS;
    return @bitCast(v);
}

pub fn strictAddF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(a + b);
}

pub fn strictSubF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(a - b);
}

pub fn strictMulF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(a * b);
}

pub fn strictDivF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(a / b);
}

/// Pure-software bit-exact IEEE-754 `fmod(a, b)` for `f64` with canonical quiet NaN
/// (`0x7ff8000000000000`) and zero `libm` (`fmod`) dependency.
pub fn detFmodF64(a: f64, b: f64) f64 {
    @setFloatMode(.strict);
    const raw_x: u64 = @bitCast(a);
    const raw_y: u64 = @bitCast(b);
    const sx: u64 = raw_x & 0x8000_0000_0000_0000;
    var ux: u64 = raw_x & 0x7fff_ffff_ffff_ffff;
    var uy: u64 = raw_y & 0x7fff_ffff_ffff_ffff;
    var ex: i32 = @intCast(ux >> 52);
    var ey: i32 = @intCast(uy >> 52);

    // NaN / Inf dividend, zero divisor, or NaN divisor -> canonical quiet NaN
    if (uy == 0 or ex == 0x7ff or (ey == 0x7ff and (uy & 0x000f_ffff_ffff_ffff) != 0)) {
        return @bitCast(@as(u64, CANON_NAN_F64_BITS));
    }
    if (ux <= uy) {
        if (ux == uy) return @bitCast(sx);
        return a;
    }

    // Normalize significands to 53-bit integers with bit 52 set
    if (ex == 0) {
        const shift: u6 = @intCast(@clz(ux) - 11);
        ux <<= shift;
        ex = 1 - @as(i32, shift);
    } else {
        ux = (ux & 0x000f_ffff_ffff_ffff) | 0x0010_0000_0000_0000;
    }
    if (ey == 0) {
        const shift: u6 = @intCast(@clz(uy) - 11);
        uy <<= shift;
        ey = 1 - @as(i32, shift);
    } else {
        uy = (uy & 0x000f_ffff_ffff_ffff) | 0x0010_0000_0000_0000;
    }

    // Exact binary long division in integer arithmetic
    while (ex > ey) : (ex -= 1) {
        if (ux >= uy) {
            ux -= uy;
            if (ux == 0) return @bitCast(sx);
        }
        ux <<= 1;
    }
    if (ux >= uy) {
        ux -= uy;
        if (ux == 0) return @bitCast(sx);
    }

    // Re-normalize remainder
    const lz: i32 = @intCast(@clz(ux));
    const lshift: i32 = lz - 11;
    if (lshift > 0) {
        ux <<= @intCast(lshift);
        ex -= lshift;
    }
    if (ex > 0) {
        return @bitCast(sx | (@as(u64, @intCast(ex)) << 52) | (ux & 0x000f_ffff_ffff_ffff));
    }
    const rshift: i32 = 1 - ex;
    if (rshift >= 53) return @bitCast(sx);
    return @bitCast(sx | (ux >> @intCast(rshift)));
}

/// Pure-software bit-exact IEEE-754 `fmodf(a, b)` for `f32` with canonical quiet NaN
/// (`0x7fc00000`) and zero `libm` (`fmodf`) dependency.
pub fn detFmodF32(a: f32, b: f32) f32 {
    @setFloatMode(.strict);
    const raw_x: u32 = @bitCast(a);
    const raw_y: u32 = @bitCast(b);
    const sx: u32 = raw_x & 0x8000_0000;
    var ux: u32 = raw_x & 0x7fff_ffff;
    var uy: u32 = raw_y & 0x7fff_ffff;
    var ex: i32 = @intCast(ux >> 23);
    var ey: i32 = @intCast(uy >> 23);

    if (uy == 0 or ex == 0xff or (ey == 0xff and (uy & 0x007f_ffff) != 0)) {
        return @bitCast(@as(u32, CANON_NAN_F32_BITS));
    }
    if (ux <= uy) {
        if (ux == uy) return @bitCast(sx);
        return a;
    }

    if (ex == 0) {
        const shift: u5 = @intCast(@clz(ux) - 8);
        ux <<= shift;
        ex = 1 - @as(i32, shift);
    } else {
        ux = (ux & 0x007f_ffff) | 0x0080_0000;
    }
    if (ey == 0) {
        const shift: u5 = @intCast(@clz(uy) - 8);
        uy <<= shift;
        ey = 1 - @as(i32, shift);
    } else {
        uy = (uy & 0x007f_ffff) | 0x0080_0000;
    }

    while (ex > ey) : (ex -= 1) {
        if (ux >= uy) {
            ux -= uy;
            if (ux == 0) return @bitCast(sx);
        }
        ux <<= 1;
    }
    if (ux >= uy) {
        ux -= uy;
        if (ux == 0) return @bitCast(sx);
    }

    const lz: i32 = @intCast(@clz(ux));
    const lshift: i32 = lz - 8;
    if (lshift > 0) {
        ux <<= @intCast(lshift);
        ex -= lshift;
    }
    if (ex > 0) {
        return @bitCast(sx | (@as(u32, @intCast(ex)) << 23) | (ux & 0x007f_ffff));
    }
    const rshift: i32 = 1 - ex;
    if (rshift >= 24) return @bitCast(sx);
    return @bitCast(sx | (ux >> @intCast(rshift)));
}

pub fn strictRemF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(detFmodF64(a, b));
}

pub fn strictNegF64(a: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(-a);
}

pub fn strictAddF32(a: f32, b: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(a + b);
}

pub fn strictSubF32(a: f32, b: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(a - b);
}

pub fn strictMulF32(a: f32, b: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(a * b);
}

pub fn strictDivF32(a: f32, b: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(a / b);
}

pub fn strictRemF32(a: f32, b: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(detFmodF32(a, b));
}

pub fn strictNegF32(a: f32) u32 {
    @setFloatMode(.strict);
    return canonF32(-a);
}

/// Exact ECMAScript / TypeScript `Math.round(x)` (ties toward +Infinity, preserves -0.0).
pub fn strictJsRoundF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x) or std.math.isInf(x) or x == 0.0) return x;
    if (x >= -0.5 and x < 0.0) return -0.0;
    if (x >= 0.0 and x < 0.5) return 0.0;
    if (@abs(x) >= 4503599627370496.0) return x;
    const f = @floor(x);
    if (x - f >= 0.5) return f + 1.0;
    return f;
}

/// Exact ECMAScript `Math.sign(x)` (preserves +0.0, -0.0, NaN).
pub fn mathSignF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x) or x == 0.0) return x;
    return if (x > 0.0) 1.0 else -1.0;
}

/// IEEE-754 binary16 rounding & bit conversions (shared by VM & AOT).
pub fn roundF16(val: f64) f32 {
    @setFloatMode(.strict);
    const h: f16 = @floatCast(val);
    const f: f32 = @floatCast(h);
    if (std.math.isNan(f)) return @bitCast(@as(u32, CANON_NAN_F32_BITS));
    return f;
}

pub fn f16ToU16Bits(val: f32) u32 {
    @setFloatMode(.strict);
    const h: f16 = @floatCast(val);
    const bits: u16 = @bitCast(h);
    return @as(u32, bits);
}

pub fn u16BitsToF16(bits: u32) f32 {
    @setFloatMode(.strict);
    const h: f16 = @bitCast(@as(u16, @truncate(bits)));
    const f: f32 = @floatCast(h);
    if (std.math.isNan(f)) return @bitCast(@as(u32, CANON_NAN_F32_BITS));
    return f;
}

/// Exact R01 signed integer division and remainder (`MIN / -1 == MIN`, `MIN % -1 == 0`).
pub fn divI32(a: i32, b: i32) IntDivError!i32 {
    if (b == 0) return error.DivideByZero;
    if (a == std.math.minInt(i32) and b == -1) return std.math.minInt(i32);
    return @divTrunc(a, b);
}

pub fn remI32(a: i32, b: i32) IntDivError!i32 {
    if (b == 0) return error.RemainderByZero;
    if (a == std.math.minInt(i32) and b == -1) return 0;
    return @rem(a, b);
}

pub fn divI64(a: i64, b: i64) IntDivError!i64 {
    if (b == 0) return error.DivideByZero;
    if (a == std.math.minInt(i64) and b == -1) return std.math.minInt(i64);
    return @divTrunc(a, b);
}

pub fn remI64(a: i64, b: i64) IntDivError!i64 {
    if (b == 0) return error.RemainderByZero;
    if (a == std.math.minInt(i64) and b == -1) return 0;
    return @rem(a, b);
}

pub fn isShiftCountValid(count: i64, bit_width: u32) bool {
    return count >= 0 and count < @as(i64, bit_width);
}

/// Exact ECMA-262 7.1.12.1 Number::toString formatting for IEEE-754 f64 using Zig's
/// Dragonbox/Ryu shortest round-trip representation (zero `@intFromFloat` UB).
pub fn formatF64Ecma(buf: []u8, f_in: f64) []const u8 {
    if (std.math.isNan(f_in)) return "NaN";
    if (std.math.isPositiveInf(f_in)) return "Infinity";
    if (std.math.isNegativeInf(f_in)) return "-Infinity";
    if (f_in == 0.0) return "0";

    const neg = f_in < 0.0;
    const abs_f = @abs(f_in);

    var sci_buf: [64]u8 = undefined;
    const sci = std.fmt.bufPrint(&sci_buf, "{e}", .{abs_f}) catch return "0";

    const e_pos = std.mem.indexOfScalar(u8, sci, 'e') orelse std.mem.indexOfScalar(u8, sci, 'E') orelse return sci;
    const mantissa = sci[0..e_pos];
    const exp_str = sci[e_pos + 1 ..];
    const exp10: i32 = std.fmt.parseInt(i32, exp_str, 10) catch 0;

    var digits: [32]u8 = undefined;
    var k: usize = 0;
    for (mantissa) |ch| {
        if (ch >= '0' and ch <= '9' and k < digits.len) {
            digits[k] = ch;
            k += 1;
        }
    }
    while (k > 1 and digits[k - 1] == '0') : (k -= 1) {}
    if (k == 0) return "0";

    const n: i32 = exp10 + 1;
    var pos: usize = 0;
    if (neg) {
        buf[pos] = '-';
        pos += 1;
    }

    const k_i32: i32 = @intCast(k);
    if (k_i32 <= n and n <= 21) {
        @memcpy(buf[pos .. pos + k], digits[0..k]);
        pos += k;
        const zeros: usize = @intCast(n - k_i32);
        @memset(buf[pos .. pos + zeros], '0');
        pos += zeros;
    } else if (0 < n and n <= 21) {
        const nu: usize = @intCast(n);
        @memcpy(buf[pos .. pos + nu], digits[0..nu]);
        pos += nu;
        buf[pos] = '.';
        pos += 1;
        const frac_len = k - nu;
        @memcpy(buf[pos .. pos + frac_len], digits[nu..k]);
        pos += frac_len;
    } else if (-6 < n and n <= 0) {
        buf[pos] = '0';
        buf[pos + 1] = '.';
        pos += 2;
        const zeros: usize = @intCast(-n);
        @memset(buf[pos .. pos + zeros], '0');
        pos += zeros;
        @memcpy(buf[pos .. pos + k], digits[0..k]);
        pos += k;
    } else {
        buf[pos] = digits[0];
        pos += 1;
        if (k > 1) {
            buf[pos] = '.';
            pos += 1;
            @memcpy(buf[pos .. pos + (k - 1)], digits[1..k]);
            pos += k - 1;
        }
        buf[pos] = 'e';
        pos += 1;
        const e_val: i32 = n - 1;
        if (e_val >= 0) {
            buf[pos] = '+';
            pos += 1;
            const es = std.fmt.bufPrint(buf[pos..], "{d}", .{e_val}) catch return "0";
            pos += es.len;
        } else {
            const es = std.fmt.bufPrint(buf[pos..], "{d}", .{e_val}) catch return "0";
            pos += es.len;
        }
    }
    return buf[0..pos];
}

// ============================================================================
// Pure-Software Deterministic IEEE-754 Transcendental Math (Zero libm / FMA)
// ============================================================================
// Guarantees bit-for-bit identical `f64`/`f32` outputs across x86-64, ARM64,
// Windows/Linux/macOS/iOS/Android and between VM `.tpak` patches and AOT
// `release-lto`. Uses strictly rounded IEEE-754 `+`, `-`, `*`, `/` (`@setFloatMode(.strict)`),
// integer arithmetic, and Canonical Quiet NaN (`0x7ff8000000000000` / `0x7fc00000`).

const F64_SIGN_MASK: u64 = 0x8000_0000_0000_0000;
const F64_ABS_MASK: u64 = 0x7FFF_FFFF_FFFF_FFFF;
const F64_MANT_MASK: u64 = 0x000F_FFFF_FFFF_FFFF;
const F64_INF_POS_BITS: u64 = 0x7FF0_0000_0000_0000;
const F64_INF_NEG_BITS: u64 = 0xFFF0_0000_0000_0000;
const F64_POS_INF: f64 = @bitCast(F64_INF_POS_BITS);
const F64_NEG_INF: f64 = @bitCast(F64_INF_NEG_BITS);
const F64_CANON_NAN: f64 = @bitCast(@as(u64, CANON_NAN_F64_BITS));

const F32_SIGN_MASK: u32 = 0x8000_0000;
const F32_ABS_MASK: u32 = 0x7FFF_FFFF;
const F32_MANT_MASK: u32 = 0x007F_FFFF;
const F32_INF_POS_BITS: u32 = 0x7F80_0000;
const F32_CANON_NAN: f32 = @bitCast(@as(u32, CANON_NAN_F32_BITS));

const PI_HI: f64 = @bitCast(@as(u64, 0x400921fb54442d18));
const PI_LO: f64 = @bitCast(@as(u64, 0x3ca1a62633145c07));
const PIO2_HI: f64 = @bitCast(@as(u64, 0x3ff921fb54442d18));
const PIO2_LO: f64 = @bitCast(@as(u64, 0x3c91a62633145c07));
const PIO4_HI: f64 = @bitCast(@as(u64, 0x3fe921fb54442d18));
const INV_PIO2: f64 = @bitCast(@as(u64, 0x3fe45f306dc9c883));
const PIO2_1: f64 = @bitCast(@as(u64, 0x3ff921fb54400000));
const PIO2_1T: f64 = @bitCast(@as(u64, 0x3dd0b4611a626331));
const PIO2_2: f64 = @bitCast(@as(u64, 0x3dd0b4611a600000));
const PIO2_2T: f64 = @bitCast(@as(u64, 0x3ba3198a2e037073));
const PIO2_3: f64 = @bitCast(@as(u64, 0x3ba3198a2e000000));
const PIO2_3T: f64 = @bitCast(@as(u64, 0x397b839a252049c1));

const LN2_HI: f64 = @bitCast(@as(u64, 0x3fe62e42fee00000));
const LN2_LO: f64 = @bitCast(@as(u64, 0x3dea39ef35793c76));
const INV_LN2: f64 = @bitCast(@as(u64, 0x3ff71547652b82fe));
const TWO_54: f64 = @bitCast(@as(u64, 0x4350000000000000)); // 2^54

/// Exact 1280-bit binary expansion of `2 / pi` for Payne-Hanek reduction across full `f64` range.
const TWO_OVER_PI_U32 = [40]u32{
    0xa2f9836e, 0x4e441529, 0xfc2757d1, 0xf534ddc0, 0xdb629599, 0x3c439041, 0xfe5163ab, 0xdebbc561,
    0xb7246e3a, 0x424dd2e0, 0x06492eea, 0x09d1921c, 0xfe1deb1c, 0xb129a73e, 0xe88235f5, 0x2ebb4484,
    0xe99c7026, 0xb45f7e41, 0x3991d639, 0x835339f4, 0x9c845f8b, 0xbdf9283b, 0x1ff897ff, 0xde05980f,
    0xef2f118b, 0x5a0a6d1f, 0x6d367ecf, 0x27cb09b7, 0x4f463f66, 0x9e5fea2d, 0x7527bac7, 0xebe5f17b,
    0x3d0739f7, 0x8a5292ea, 0x6bfb5fb1, 0x1f8d5d08, 0x56033046, 0xfc7b6bab, 0xf0cfbc20, 0x9af4361d,
};

pub inline fn canonF64Val(v: f64) f64 {
    if (std.math.isNan(v)) return F64_CANON_NAN;
    return v;
}

pub inline fn canonF32Val(v: f32) f32 {
    if (std.math.isNan(v)) return F32_CANON_NAN;
    return v;
}

inline fn copySignF64(mag: f64, sign_src: f64) f64 {
    const mb: u64 = @bitCast(mag);
    const sb: u64 = @bitCast(sign_src);
    return @bitCast((mb & F64_ABS_MASK) | (sb & F64_SIGN_MASK));
}

inline fn isNegSignF64(x: f64) bool {
    const bits: u64 = @bitCast(x);
    return (bits & F64_SIGN_MASK) != 0;
}

/// Pure-software IEEE-754 `x * 2^n` scaling with exact single-rounded subnormals, overflow, and underflow.
pub fn ldexpF64(x_in: f64, n_in: i32) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x_in)) return F64_CANON_NAN;
    if (x_in == 0.0 or std.math.isInf(x_in) or n_in == 0) return x_in;
    var x = x_in;
    var n: i64 = n_in;
    var bits: u64 = @bitCast(x);
    if (((bits >> 52) & 0x7FF) == 0) {
        x = x * TWO_54;
        n -= 54;
        bits = @bitCast(x);
    }
    const raw_exp: i64 = @intCast((bits >> 52) & 0x7FF);
    const e_new: i64 = (raw_exp - 1023) + n;
    if (e_new > 1023) return copySignF64(F64_POS_INF, x);
    if (e_new < -1075) return copySignF64(0.0, x);
    if (e_new >= -1022) {
        const biased: u64 = @intCast(e_new + 1023);
        return @bitCast((bits & (F64_SIGN_MASK | F64_MANT_MASK)) | (biased << 52));
    }
    const x_min_norm: f64 = @bitCast((bits & (F64_SIGN_MASK | F64_MANT_MASK)) | (@as(u64, 1) << 52));
    const scale_biased: u64 = @intCast((e_new + 1022) + 1023);
    const scale: f64 = @bitCast(scale_biased << 52);
    return x_min_norm * scale;
}

/// Exact 0-ULP IEEE-754 binary64 `sqrt` via pure integer restoring `u128` square root.
/// Zero reliance on `@sqrt` or host `libm`; guarantees bit-exact IEEE-754 rounding.
pub fn detSqrtF64(x: f64) f64 {
    if (std.math.isNan(x)) return F64_CANON_NAN;
    const bits: u64 = @bitCast(x);
    if ((bits & F64_ABS_MASK) == 0) return x;
    if ((bits & F64_SIGN_MASK) != 0) return F64_CANON_NAN;
    if (bits == F64_INF_POS_BITS) return x;

    const raw_exp: u32 = @intCast((bits >> 52) & 0x7FF);
    const frac: u64 = bits & F64_MANT_MASK;
    var m: u64 = undefined;
    var e: i32 = undefined;
    if (raw_exp == 0) {
        const shift: u6 = @intCast(@clz(frac) - 11);
        m = frac << shift;
        e = -1022 - @as(i32, shift);
    } else {
        m = (@as(u64, 1) << 52) | frac;
        e = @as(i32, @intCast(raw_exp)) - 1023;
    }
    if ((e & 1) != 0) {
        m <<= 1;
        e -= 1;
    }
    const e_out: i32 = @divExact(e, 2);
    const scaled: u128 = @as(u128, m) << 54;
    const q: u64 = std.math.sqrt(scaled);
    const sig: u64 = (q + 1) >> 1;
    const biased: u64 = @intCast(e_out + 1023);
    return @bitCast((biased << 52) | (sig & F64_MANT_MASK));
}

/// Exact 0-ULP IEEE-754 binary32 `sqrt` via pure integer restoring `u64` square root.
pub fn detSqrtF32(x: f32) f32 {
    if (std.math.isNan(x)) return F32_CANON_NAN;
    const bits: u32 = @bitCast(x);
    if ((bits & F32_ABS_MASK) == 0) return x;
    if ((bits & F32_SIGN_MASK) != 0) return F32_CANON_NAN;
    if (bits == F32_INF_POS_BITS) return x;

    const raw_exp: u32 = (bits >> 23) & 0xFF;
    const frac: u32 = bits & F32_MANT_MASK;
    var m: u64 = undefined;
    var e: i32 = undefined;
    if (raw_exp == 0) {
        const shift: u5 = @intCast(@clz(frac) - 8);
        m = @as(u64, frac) << shift;
        e = -126 - @as(i32, shift);
    } else {
        m = (@as(u64, 1) << 23) | @as(u64, frac);
        e = @as(i32, @intCast(raw_exp)) - 127;
    }
    if ((e & 1) != 0) {
        m <<= 1;
        e -= 1;
    }
    const e_out: i32 = @divExact(e, 2);
    const scaled: u64 = m << 25;
    const q: u32 = std.math.sqrt(scaled);
    const sig: u32 = (q + 1) >> 1;
    const biased: u32 = @intCast(e_out + 127);
    return @bitCast((biased << 23) | (sig & F32_MANT_MASK));
}

const Pio2Reduction = struct {
    quad: u2,
    y0: f64,
    y1: f64,
};

/// Exact Payne-Hanek reduction of `|x| >= 2^19 * pi/2` modulo `pi/2` using `TWO_OVER_PI_U32`.
fn remPio2Large(abs_x: f64) Pio2Reduction {
    @setFloatMode(.strict);
    const bits: u64 = @bitCast(abs_x);
    const e: i32 = @as(i32, @intCast((bits >> 52) & 0x7FF)) - 1023;
    const m: u64 = (@as(u64, 1) << 52) | (bits & F64_MANT_MASK);
    const p: i32 = e - 52; // x = m * 2^p

    // Accumulate 9 consecutive 32-bit words into 192-bit fixed-point `[2 int bits | 190 frac bits]`.
    // Binary point sits at bit 190 (bit 62 of `acc_hi`), so `acc_hi >> 62` is `quad (mod 4)`.
    var acc_hi: u64 = 0;
    var acc_mid: u64 = 0;
    var acc_lo: u64 = 0;

    const k_start: usize = if (p > 2) @intCast(@divTrunc(p - 2, 32)) else 0;
    const k_end: usize = @min(TWO_OVER_PI_U32.len, k_start + 9);
    var k: usize = k_start;
    while (k < k_end) : (k += 1) {
        const prod: u128 = @as(u128, m) * @as(u128, TWO_OVER_PI_U32[k]);
        const s: i32 = 190 + p - @as(i32, @intCast(32 * (k + 1)));
        if (s >= 192 or s <= -128) continue;

        var c_hi: u64 = 0;
        var c_mid: u64 = 0;
        var c_lo: u64 = 0;
        if (s >= 128) {
            const sh: u6 = @intCast(s - 128);
            c_hi = @as(u64, @truncate(prod)) << sh;
        } else if (s >= 64) {
            const sh: u7 = @intCast(s - 64);
            const v_mid_hi = prod << sh;
            c_mid = @truncate(v_mid_hi);
            c_hi = @truncate(v_mid_hi >> 64);
        } else if (s >= 0) {
            const sh: u7 = @intCast(s);
            const low128 = prod << sh;
            c_lo = @truncate(low128);
            c_mid = @truncate(low128 >> 64);
            if (sh > 0) {
                const inv_sh: u7 = @intCast(@as(u8, 128) - @as(u8, sh));
                c_hi = @truncate(prod >> inv_sh);
            }
        } else {
            const rsh: u7 = @intCast(-s);
            const shifted = prod >> rsh;
            c_lo = @truncate(shifted);
            c_mid = @truncate(shifted >> 64);
        }

        const r0 = @addWithOverflow(acc_lo, c_lo);
        acc_lo = r0[0];
        const r1a = @addWithOverflow(acc_mid, c_mid);
        const r1b = @addWithOverflow(r1a[0], @as(u64, r0[1]));
        acc_mid = r1b[0];
        acc_hi = acc_hi +% c_hi +% @as(u64, r1a[1]) +% @as(u64, r1b[1]);
    }

    // Round to nearest integer quadrant: add 0.5 (= bit 61 of `acc_hi`).
    const rounded_hi = acc_hi +% (@as(u64, 1) << 61);
    const quad: u2 = @truncate(rounded_hi >> 62);

    // Extract signed fraction in `[-0.5, 0.5)` from `acc_hi[61:0] : acc_mid[63:0]`.
    const frac_u128: u128 = (@as(u128, acc_hi & ((@as(u64, 1) << 62) - 1)) << 64) | @as(u128, acc_mid);
    const neg_frac = (acc_hi & (@as(u64, 1) << 61)) != 0;
    const mag_u128: u128 = if (neg_frac)
        ((@as(u128, 1) << 126) - frac_u128)
    else
        frac_u128;

    if (mag_u128 == 0) return .{ .quad = quad, .y0 = 0.0, .y1 = 0.0 };

    // Split `mag_u128 * 2^-126` into three <= 52-bit chunks (100% exact `f64` conversion!)
    const top52: u64 = @truncate(mag_u128 >> 74);
    const mid52: u64 = @truncate((mag_u128 >> 22) & ((@as(u128, 1) << 52) - 1));
    const bot22: u64 = @truncate(mag_u128 & ((@as(u128, 1) << 22) - 1));
    const scale_top: f64 = @bitCast(@as(u64, 1023 - 52) << 52); // 2^-52
    const scale_mid: f64 = @bitCast(@as(u64, 1023 - 104) << 52); // 2^-104
    const scale_bot: f64 = @bitCast(@as(u64, 1023 - 126) << 52); // 2^-126
    const r_hi: f64 = @as(f64, @floatFromInt(top52)) * scale_top;
    const r_mid: f64 = @as(f64, @floatFromInt(mid52)) * scale_mid;
    const r_lo: f64 = @as(f64, @floatFromInt(bot22)) * scale_bot;
    const sub_lo = r_mid + r_lo;
    const f_sum = r_hi + sub_lo;
    const f_err = (r_hi - f_sum) + sub_lo;
    const s_hi = if (neg_frac) -f_sum else f_sum;
    const s_lo = if (neg_frac) -f_err else f_err;

    const p0 = s_hi * PIO2_HI;
    const p1 = s_hi * PIO2_LO + s_lo * PIO2_HI;
    const y0 = p0 + p1;
    const y1 = (p0 - y0) + p1;
    return .{ .quad = quad, .y0 = y0, .y1 = y1 };
}

/// Cody-Waite + Payne-Hanek range reduction of finite `x` into `x = n*(pi/2) + (y0 + y1)` with `|y0| <= pi/4`.
fn remPio2(x: f64) Pio2Reduction {
    @setFloatMode(.strict);
    const neg = isNegSignF64(x);
    const ax = @abs(x);
    if (ax <= PIO4_HI) {
        return .{ .quad = 0, .y0 = x, .y1 = 0.0 };
    }
    var red: Pio2Reduction = undefined;
    if (ax <= 823549.664) {
        const fn_val = @floor(ax * INV_PIO2 + 0.5);
        const n: i32 = @intFromFloat(fn_val);
        var r = ax - fn_val * PIO2_1;
        var w = fn_val * PIO2_1T;
        var y0 = r - w;
        var y1 = (r - y0) - w;
        // Second stage if large cancellation occurred
        if (@abs(y0) < 0.0625) {
            const t = r;
            w = fn_val * PIO2_2;
            r = t - w;
            w = fn_val * PIO2_2T - ((t - r) - w);
            y0 = r - w;
            y1 = (r - y0) - w;
            if (@abs(y0) < 1.0e-9) {
                const t2 = r;
                w = fn_val * PIO2_3;
                r = t2 - w;
                w = fn_val * PIO2_3T - ((t2 - r) - w);
                y0 = r - w;
                y1 = (r - y0) - w;
            }
        }
        red = .{ .quad = @truncate(@as(u32, @bitCast(n))), .y0 = y0, .y1 = y1 };
    } else {
        red = remPio2Large(ax);
    }
    if (neg) {
        const q_neg: u2 = @truncate((4 - @as(u3, red.quad)) & 3);
        return .{ .quad = q_neg, .y0 = -red.y0, .y1 = -red.y1 };
    }
    return red;
}

/// fdlibm degree-13 minimax kernel `sin(x + y)` on `|x| <= pi/4`.
fn kernelSin(x: f64, y: f64) f64 {
    @setFloatMode(.strict);
    const S1: f64 = @bitCast(@as(u64, 0xbfc5555555555549));
    const S2: f64 = @bitCast(@as(u64, 0x3f8111111110f8a6));
    const S3: f64 = @bitCast(@as(u64, 0xbf2a01a019c161d5));
    const S4: f64 = @bitCast(@as(u64, 0x3ec71de357b1fe7d));
    const S5: f64 = @bitCast(@as(u64, 0xbe5ae5e68a2b9ceb));
    const S6: f64 = @bitCast(@as(u64, 0x3de5d93a5acfd57c));
    const z = x * x;
    const v = z * x;
    const r = S2 + z * (S3 + z * (S4 + z * (S5 + z * S6)));
    return x - ((z * (0.5 * y - v * r) - y) - v * S1);
}

/// fdlibm degree-14 minimax kernel `cos(x + y)` on `|x| <= pi/4`.
fn kernelCos(x: f64, y: f64) f64 {
    @setFloatMode(.strict);
    const C1: f64 = @bitCast(@as(u64, 0x3fa555555555554c));
    const C2: f64 = @bitCast(@as(u64, 0xbf56c16c16c15177));
    const C3: f64 = @bitCast(@as(u64, 0x3efa01a019cb1590));
    const C4: f64 = @bitCast(@as(u64, 0xbe927e4f809c52ad));
    const C5: f64 = @bitCast(@as(u64, 0x3e21ee9ebdb4b1c4));
    const C6: f64 = @bitCast(@as(u64, 0xbda8fae9be8838d4));
    const z = x * x;
    const r = z * (C1 + z * (C2 + z * (C3 + z * (C4 + z * (C5 + z * C6)))));
    const hz = 0.5 * z;
    const w = 1.0 - hz;
    return w + (((1.0 - w) - hz) + (z * r - x * y));
}

pub fn detSinF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x) or std.math.isInf(x)) return @bitCast(@as(u64, CANON_NAN_F64_BITS));
    if (x == 0.0) return x;
    const r = remPio2(x);
    return switch (r.quad) {
        0 => kernelSin(r.y0, r.y1),
        1 => kernelCos(r.y0, r.y1),
        2 => -kernelSin(r.y0, r.y1),
        3 => -kernelCos(r.y0, r.y1),
    };
}

pub fn detCosF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x) or std.math.isInf(x)) return @bitCast(@as(u64, CANON_NAN_F64_BITS));
    if (x == 0.0) return 1.0;
    const r = remPio2(x);
    return switch (r.quad) {
        0 => kernelCos(r.y0, r.y1),
        1 => -kernelSin(r.y0, r.y1),
        2 => -kernelCos(r.y0, r.y1),
        3 => kernelSin(r.y0, r.y1),
    };
}

pub fn detTanF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x) or std.math.isInf(x)) return @bitCast(@as(u64, CANON_NAN_F64_BITS));
    if (x == 0.0) return x;
    const r = remPio2(x);
    const s = kernelSin(r.y0, r.y1);
    const c = kernelCos(r.y0, r.y1);
    return if ((r.quad & 1) == 0) canonF64Val(s / c) else canonF64Val(-c / s);
}

/// fdlibm 5-interval minimax `atan(x)` accurate to `< 0.7 ULP` across all finite `f64`.
pub fn detAtanF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x)) return @bitCast(@as(u64, CANON_NAN_F64_BITS));
    if (x == 0.0) return x;
    const neg = isNegSignF64(x);
    const ax = @abs(x);
    if (std.math.isInf(ax) or ax >= 1.8014398509481984e16) {
        return if (neg) -(PIO2_HI + PIO2_LO) else (PIO2_HI + PIO2_LO);
    }

    const ATAN_HI = [4]f64{
        @bitCast(@as(u64, 0x3fddac670561bb4f)), // atan(0.5) hi
        @bitCast(@as(u64, 0x3fe921fb54442d18)), // atan(1.0) hi
        @bitCast(@as(u64, 0x3fef730bd281f69b)), // atan(1.5) hi
        @bitCast(@as(u64, 0x3ff921fb54442d18)), // atan(inf) hi = pi/2
    };
    const ATAN_LO = [4]f64{
        @bitCast(@as(u64, 0x3c7a2b7f222f65e2)),
        @bitCast(@as(u64, 0x3c81a62633145c07)),
        @bitCast(@as(u64, 0x3c7007887af0cbbd)),
        @bitCast(@as(u64, 0x3c91a62633145c07)),
    };

    const AT0: f64 = @bitCast(@as(u64, 0x3fd555555555550d));
    const AT1: f64 = @bitCast(@as(u64, 0xbfc999999998ebc4));
    const AT2: f64 = @bitCast(@as(u64, 0x3fc24924920083ff));
    const AT3: f64 = @bitCast(@as(u64, 0xbfbc71c6fe231671));
    const AT4: f64 = @bitCast(@as(u64, 0x3fb745cdc54c206e));
    const AT5: f64 = @bitCast(@as(u64, 0xbfb3b0f2af749a6d));
    const AT6: f64 = @bitCast(@as(u64, 0x3fb10d66a0d03d51));
    const AT7: f64 = @bitCast(@as(u64, 0xbfadde2d52defd9a));
    const AT8: f64 = @bitCast(@as(u64, 0x3fa97b4b24760deb));
    const AT9: f64 = @bitCast(@as(u64, 0xbfa2b4442c6a6c2f));
    const AT10: f64 = @bitCast(@as(u64, 0x3f90ad3ae322da11));

    var id: i32 = -1;
    var t: f64 = ax;
    if (ax < 0.4375) {
        if (ax < 3.725290298461914e-9) return x;
        id = -1;
    } else if (ax < 0.6875) {
        id = 0;
        t = (2.0 * ax - 1.0) / (2.0 + ax);
    } else if (ax < 1.1875) {
        id = 1;
        t = (ax - 1.0) / (ax + 1.0);
    } else if (ax < 2.4375) {
        id = 2;
        t = (ax - 1.5) / (1.0 + 1.5 * ax);
    } else {
        id = 3;
        t = -1.0 / ax;
    }

    const z = t * t;
    const w = z * z;
    const s1 = z * (AT0 + w * (AT2 + w * (AT4 + w * (AT6 + w * (AT8 + w * AT10)))));
    const s2 = w * (AT1 + w * (AT3 + w * (AT5 + w * (AT7 + w * AT9))));
    const res = if (id < 0)
        t - t * (s1 + s2)
    else blk: {
        const uid: usize = @intCast(id);
        break :blk ATAN_HI[uid] - ((t * (s1 + s2) - ATAN_LO[uid]) - t);
    };
    return if (neg) -res else res;
}

/// Exact ECMA-262 / IEEE-754 `atan2(y, x)` built over pure-software `detAtanF64`.
pub fn detAtan2F64(y: f64, x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(y) or std.math.isNan(x)) return @bitCast(@as(u64, CANON_NAN_F64_BITS));
    const y_neg = isNegSignF64(y);
    const x_neg = isNegSignF64(x);
    const y_inf = std.math.isInf(y);
    const x_inf = std.math.isInf(x);

    if (x == 1.0) return detAtanF64(y);
    if (y == 0.0) {
        if (!x_neg) return y;
        return if (y_neg) -(PI_HI + PI_LO) else (PI_HI + PI_LO);
    }
    if (x == 0.0) {
        return if (y_neg) -(PIO2_HI + PIO2_LO) else (PIO2_HI + PIO2_LO);
    }
    if (x_inf) {
        if (y_inf) {
            const p34 = 3.0 * PIO4_HI;
            const p14 = PIO4_HI;
            if (x_neg) return if (y_neg) -p34 else p34;
            return if (y_neg) -p14 else p14;
        }
        if (x_neg) return if (y_neg) -(PI_HI + PI_LO) else (PI_HI + PI_LO);
        return if (y_neg) -0.0 else 0.0;
    }
    if (y_inf) {
        return if (y_neg) -(PIO2_HI + PIO2_LO) else (PIO2_HI + PIO2_LO);
    }

    const q = @abs(y / x);
    const z = if (std.math.isInf(q)) (PIO2_HI + PIO2_LO) else detAtanF64(q);
    if (!x_neg) {
        return if (y_neg) -z else z;
    }
    const pi_sub = PI_HI - (z - PI_LO);
    return if (y_neg) -pi_sub else pi_sub;
}

/// Rational minimax approximation `R(z) = P(z)/Q(z)` for `asin`/`acos` on `z in [0, 0.25]`.
fn asinRational(z: f64) f64 {
    @setFloatMode(.strict);
    const PS0: f64 = @bitCast(@as(u64, 0x3fc5555555555555));
    const PS1: f64 = @bitCast(@as(u64, 0xbfd4d61203eb6f7d));
    const PS2: f64 = @bitCast(@as(u64, 0x3fc9c1550e884455));
    const PS3: f64 = @bitCast(@as(u64, 0xbfa48228b5688f3b));
    const PS4: f64 = @bitCast(@as(u64, 0x3f49efe07501b288));
    const PS5: f64 = @bitCast(@as(u64, 0x3f023de10dfdf709));
    const QS1: f64 = @bitCast(@as(u64, 0xc0033a271c8a2d4b));
    const QS2: f64 = @bitCast(@as(u64, 0x40002ae59c598ac8));
    const QS3: f64 = @bitCast(@as(u64, 0xbfe6066c1b8d0159));
    const QS4: f64 = @bitCast(@as(u64, 0x3fb3b8c5b12e9282));
    const p = z * (PS0 + z * (PS1 + z * (PS2 + z * (PS3 + z * (PS4 + z * PS5)))));
    const q = 1.0 + z * (QS1 + z * (QS2 + z * (QS3 + z * QS4)));
    return p / q;
}

pub fn detAsinF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x)) return @bitCast(@as(u64, CANON_NAN_F64_BITS));
    const ax = @abs(x);
    if (ax > 1.0) return @bitCast(@as(u64, CANON_NAN_F64_BITS));
    if (ax == 0.0) return x;
    if (ax == 1.0) return if (isNegSignF64(x)) -(PIO2_HI + PIO2_LO) else (PIO2_HI + PIO2_LO);
    if (ax < 0.5) {
        if (ax < 7.450580596923828e-9) return x;
        const z = ax * ax;
        const w = asinRational(z);
        return x + x * w;
    }
    const w = 1.0 - ax;
    const t = w * 0.5;
    const s = detSqrtF64(t);
    const r = asinRational(t);
    const res = PIO2_HI - (2.0 * (s + s * r) - PIO2_LO);
    return if (isNegSignF64(x)) -res else res;
}

pub fn detAcosF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x)) return @bitCast(@as(u64, CANON_NAN_F64_BITS));
    const ax = @abs(x);
    if (ax > 1.0) return @bitCast(@as(u64, CANON_NAN_F64_BITS));
    if (x == 1.0) return 0.0;
    if (x == -1.0) return PI_HI + PI_LO;
    if (ax < 0.5) {
        if (ax < 7.450580596923828e-9) return PIO2_HI - (x - PIO2_LO);
        const z = x * x;
        const r = asinRational(z);
        return PIO2_HI - (x - (PIO2_LO - x * r));
    }
    if (x < 0.0) {
        const z = (1.0 + x) * 0.5;
        const s = detSqrtF64(z);
        const r = asinRational(z);
        return PI_HI - 2.0 * (s + (s * r - 0.5 * PI_LO));
    }
    const z = (1.0 - x) * 0.5;
    const s = detSqrtF64(z);
    const df: f64 = @bitCast(@as(u64, @bitCast(s)) & 0xFFFF_FFFF_0000_0000);
    const c = (z - df * df) / (s + df);
    const r = asinRational(z);
    return 2.0 * (df + (s * r + c));
}

/// Shared fdlibm degree-5 Pade rational `exp(r_hi - r_lo) * 2^k` kernel.
fn expKernel(r_hi: f64, r_lo: f64, k: i32) f64 {
    @setFloatMode(.strict);
    const P1: f64 = @bitCast(@as(u64, 0x3fc555555555553e));
    const P2: f64 = @bitCast(@as(u64, 0xbf66c16c16bebd93));
    const P3: f64 = @bitCast(@as(u64, 0x3f11566aaf25de2c));
    const P4: f64 = @bitCast(@as(u64, 0xbebbbd41c5d26bf1));
    const P5: f64 = @bitCast(@as(u64, 0x3e66376972bea4d0));
    const r = r_hi - r_lo;
    const t = r * r;
    const c = r - t * (P1 + t * (P2 + t * (P3 + t * (P4 + t * P5))));
    const y = 1.0 - ((r_lo - (r * c) / (2.0 - c)) - r_hi);
    return ldexpF64(y, k);
}

/// fdlibm degree-5 Pade rational `exp(x)` accurate to `< 0.7 ULP` across all `f64`.
pub fn detExpF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x)) return F64_CANON_NAN;
    if (std.math.isPositiveInf(x)) return x;
    if (std.math.isNegativeInf(x)) return 0.0;
    if (x == 0.0) return 1.0;
    if (x > 709.78271289338397) return F64_POS_INF;
    if (x < -745.13321910194122) return 0.0;
    const k_f = @floor(x * INV_LN2 + 0.5);
    const k: i32 = @intFromFloat(k_f);
    return expKernel(x - k_f * LN2_HI, k_f * LN2_LO, k);
}

/// Doubled-precision `(hi, lo)` natural logarithm of finite `x > 0` for `detLogF64` and `detPowF64`.
fn logHiLo(x_in: f64) struct { hi: f64, lo: f64 } {
    @setFloatMode(.strict);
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
    var frac_bits: u64 = (bits & F64_MANT_MASK) | (@as(u64, 1023) << 52);
    if ((frac_bits & F64_MANT_MASK) > 0x0006a09e667f3bcd) {
        k += 1;
        frac_bits = (bits & F64_MANT_MASK) | (@as(u64, 1022) << 52);
    }
    const m: f64 = @bitCast(frac_bits);
    const f = m - 1.0;

    const LG1: f64 = @bitCast(@as(u64, 0x3fe5555555555593));
    const LG2: f64 = @bitCast(@as(u64, 0x3fd999999997fa04));
    const LG3: f64 = @bitCast(@as(u64, 0x3fd2492494229359));
    const LG4: f64 = @bitCast(@as(u64, 0x3fcc71c51d8e78af));
    const LG5: f64 = @bitCast(@as(u64, 0x3fc7466496cb03de));
    const LG6: f64 = @bitCast(@as(u64, 0x3fc39a09d078c69f));
    const LG7: f64 = @bitCast(@as(u64, 0x3fc2f112df3e5244));

    const s = f / (2.0 + f);
    const z = s * s;
    const w = z * z;
    const r = z * (LG1 + w * (LG3 + w * (LG5 + w * LG7))) + w * (LG2 + w * (LG4 + w * LG6));
    const hfsq = 0.5 * f * f;
    const dk: f64 = @floatFromInt(k);
    const a = dk * LN2_HI;
    const b_hi = f - hfsq;
    const b_lo = (f - b_hi) - hfsq + s * (hfsq + r) + dk * LN2_LO;
    const sum_hi = a + b_hi;
    const err = if (@abs(a) >= @abs(b_hi)) (a - sum_hi) + b_hi else (b_hi - sum_hi) + a;
    const lo = err + b_lo;
    const hi = sum_hi + lo;
    return .{ .hi = hi, .lo = (sum_hi - hi) + lo };
}

/// fdlibm minimax `log(x)` accurate to `< 0.7 ULP` across all positive normal & subnormal `f64`.
pub fn detLogF64(x_in: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x_in)) return F64_CANON_NAN;
    if (x_in == 0.0) return F64_NEG_INF;
    if (x_in < 0.0) return F64_CANON_NAN;
    if (std.math.isPositiveInf(x_in)) return x_in;
    if (x_in == 1.0) return 0.0;
    return logHiLo(x_in).hi;
}

fn isOddIntegerF64(y: f64) bool {
    @setFloatMode(.strict);
    const ay = @abs(y);
    if (!std.math.isFinite(ay) or @trunc(ay) != ay) return false;
    if (ay >= 9007199254740992.0) return false;
    const yi: u64 = @intFromFloat(ay);
    return (yi & 1) == 1;
}

/// Pure-software ECMA-262 / IEEE-754 `pow(x, y)` with exact special cases and hi+lo exponentiation.
pub fn detPowF64(x: f64, y: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(y)) return F64_CANON_NAN;
    if (y == 0.0) return 1.0;
    if (std.math.isNan(x)) return F64_CANON_NAN;
    if (y == 1.0) return x;
    if (y == 2.0) return canonF64Val(x * x);
    if (y == 0.5) {
        if (x == 0.0) return 0.0;
        if (std.math.isNegativeInf(x)) return F64_POS_INF;
        return detSqrtF64(x);
    }

    const ax = @abs(x);
    const y_odd = isOddIntegerF64(y);
    const y_int = std.math.isFinite(y) and @trunc(y) == y;

    if (std.math.isInf(y)) {
        if (ax == 1.0) return F64_CANON_NAN;
        if (y > 0.0) return if (ax > 1.0) F64_POS_INF else 0.0;
        return if (ax > 1.0) 0.0 else F64_POS_INF;
    }
    if (x == 0.0) {
        const neg_res = isNegSignF64(x) and y_odd;
        if (y > 0.0) return if (neg_res) -0.0 else 0.0;
        return if (neg_res) F64_NEG_INF else F64_POS_INF;
    }
    if (std.math.isInf(x)) {
        const neg_res = (x < 0.0) and y_odd;
        if (y > 0.0) return if (neg_res) F64_NEG_INF else F64_POS_INF;
        return if (neg_res) -0.0 else 0.0;
    }
    if (x == 1.0) return 1.0;
    if (x == -1.0) {
        if (!y_int) return F64_CANON_NAN;
        return if (y_odd) -1.0 else 1.0;
    }
    if (x < 0.0 and !y_int) return F64_CANON_NAN;

    if (y_int and @abs(y) <= 16.0) {
        if (y == -1.0) return canonF64Val(1.0 / x);
        const neg_exp = y < 0.0;
        var n: u32 = @intFromFloat(@abs(y));
        var base = x;
        var acc: f64 = 1.0;
        var normal_ok = true;
        while (n > 0) : (n >>= 1) {
            if ((n & 1) != 0) {
                acc = acc * base;
                const ae: u32 = @intCast((@as(u64, @bitCast(acc)) >> 52) & 0x7FF);
                if (ae == 0 or ae == 0x7FF) {
                    normal_ok = false;
                    break;
                }
            }
            if (n > 1) {
                base = base * base;
                const be: u32 = @intCast((@as(u64, @bitCast(base)) >> 52) & 0x7FF);
                if (be == 0 or be == 0x7FF) {
                    normal_ok = false;
                    break;
                }
            }
        }
        if (normal_ok) {
            if (!neg_exp) return canonF64Val(acc);
            const ae: u32 = @intCast((@as(u64, @bitCast(acc)) >> 52) & 0x7FF);
            if (ae <= 2044) return canonF64Val(1.0 / acc);
        }
    }

    const sign_neg = (x < 0.0) and y_odd;
    const lg = logHiLo(ax);
    const y_hi: f64 = @bitCast(@as(u64, @bitCast(y)) & 0xFFFF_FFFF_F800_0000);
    const y_lo = y - y_hi;
    const lh_hi: f64 = @bitCast(@as(u64, @bitCast(lg.hi)) & 0xFFFF_FFFF_F800_0000);
    const lh_lo = lg.hi - lh_hi;
    const p_hi = y_hi * lh_hi;
    const p_lo = y_hi * lh_lo + y_lo * lg.hi + y * lg.lo;
    const total = p_hi + p_lo;

    var mag: f64 = undefined;
    if (total > 709.78271289338397) {
        mag = F64_POS_INF;
    } else if (total < -745.13321910194122) {
        mag = 0.0;
    } else {
        const k_f = @floor(total * INV_LN2 + 0.5);
        const k: i32 = @intFromFloat(k_f);
        mag = expKernel((p_hi - k_f * LN2_HI) + p_lo, k_f * LN2_LO, k);
    }
    return if (sign_neg) -mag else mag;
}

/// Pure-software deterministic IEEE-754 `cbrt(x)` via exponent/bit seed + 3 Halley steps (`< 0.7 ULP`).
pub fn detCbrtF64(x: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(x)) return F64_CANON_NAN;
    if (x == 0.0 or std.math.isInf(x)) return x;

    const neg = isNegSignF64(x);
    var ax = @abs(x);
    var scale_out: i32 = 0;
    const raw_exp: u32 = @intCast((@as(u64, @bitCast(ax)) >> 52) & 0x7FF);
    if (raw_exp == 0) {
        ax = ax * TWO_54;
        scale_out = -18;
    } else if (raw_exp > 1900) {
        ax = ldexpF64(ax, -54);
        scale_out = 18;
    }

    const hx: u32 = @intCast((@as(u64, @bitCast(ax)) >> 32) & 0x7FFF_FFFF);
    const seed_hx: u32 = hx / 3 + 0x2a9f7893;
    var t: f64 = @bitCast(@as(u64, seed_hx) << 32);

    var iter: usize = 0;
    while (iter < 3) : (iter += 1) {
        const t3 = t * t * t;
        t = t * ((t3 + 2.0 * ax) / (2.0 * t3 + ax));
    }
    // Final residual Newton step eliminates ratio-rounding bias (exact on perfect cubes).
    t = t - (t * t * t - ax) / (3.0 * t * t);
    const res = if (scale_out != 0) ldexpF64(t, scale_out) else t;
    return if (neg) -res else res;
}

/// Pure-software overflow/underflow-safe IEEE-754 `hypot(x, y)` over exact `detSqrtF64`.
pub fn detHypotF64(x: f64, y: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isInf(x) or std.math.isInf(y)) return F64_POS_INF;
    if (std.math.isNan(x) or std.math.isNan(y)) return F64_CANON_NAN;
    var a = @abs(x);
    var b = @abs(y);
    if (a < b) {
        const tmp = a;
        a = b;
        b = tmp;
    }
    if (a == 0.0) return 0.0;
    const exp_a: i32 = @as(i32, @intCast((@as(u64, @bitCast(a)) >> 52) & 0x7FF)) - 1023;
    var scale: i32 = 0;
    if (exp_a > 500) {
        scale = 600;
        a = ldexpF64(a, -600);
        b = ldexpF64(b, -600);
    } else if (exp_a < -500) {
        scale = -600;
        a = ldexpF64(a, 600);
        b = ldexpF64(b, 600);
    }
    const w = detSqrtF64(a * a + b * b);
    return if (scale != 0) ldexpF64(w, scale) else w;
}

// ============================================================================
// Pure-Software Deterministic `f32` Wrappers (Canonical Quiet NaN guaranteed)
// ============================================================================
pub fn detSinF32(x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detSinF64(@as(f64, x))));
}
pub fn detCosF32(x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detCosF64(@as(f64, x))));
}
pub fn detTanF32(x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detTanF64(@as(f64, x))));
}
pub fn detAsinF32(x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detAsinF64(@as(f64, x))));
}
pub fn detAcosF32(x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detAcosF64(@as(f64, x))));
}
pub fn detAtanF32(x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detAtanF64(@as(f64, x))));
}
pub fn detAtan2F32(y: f32, x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detAtan2F64(@as(f64, y), @as(f64, x))));
}
pub fn detExpF32(x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detExpF64(@as(f64, x))));
}
pub fn detLogF32(x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detLogF64(@as(f64, x))));
}
pub fn detPowF32(x: f32, y: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detPowF64(@as(f64, x), @as(f64, y))));
}
pub fn detCbrtF32(x: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detCbrtF64(@as(f64, x))));
}
pub fn detHypotF32(x: f32, y: f32) f32 {
    @setFloatMode(.strict);
    return canonF32Val(@floatCast(detHypotF64(@as(f64, x), @as(f64, y))));
}

// ============================================================================
// Pure-Software Deterministic C-ABI Transcendental Exports (AOT & Host ABI)
// ============================================================================
pub export fn tsfg_rt_det_sqrt_f64(x: f64) callconv(.c) f64 { return detSqrtF64(x); }
pub export fn tsfg_rt_det_sin_f64(x: f64) callconv(.c) f64 { return detSinF64(x); }
pub export fn tsfg_rt_det_cos_f64(x: f64) callconv(.c) f64 { return detCosF64(x); }
pub export fn tsfg_rt_det_tan_f64(x: f64) callconv(.c) f64 { return detTanF64(x); }
pub export fn tsfg_rt_det_asin_f64(x: f64) callconv(.c) f64 { return detAsinF64(x); }
pub export fn tsfg_rt_det_acos_f64(x: f64) callconv(.c) f64 { return detAcosF64(x); }
pub export fn tsfg_rt_det_atan_f64(x: f64) callconv(.c) f64 { return detAtanF64(x); }
pub export fn tsfg_rt_det_atan2_f64(y: f64, x: f64) callconv(.c) f64 { return detAtan2F64(y, x); }
pub export fn tsfg_rt_det_exp_f64(x: f64) callconv(.c) f64 { return detExpF64(x); }
pub export fn tsfg_rt_det_log_f64(x: f64) callconv(.c) f64 { return detLogF64(x); }
pub export fn tsfg_rt_det_pow_f64(x: f64, y: f64) callconv(.c) f64 { return detPowF64(x, y); }
pub export fn tsfg_rt_det_cbrt_f64(x: f64) callconv(.c) f64 { return detCbrtF64(x); }
pub export fn tsfg_rt_det_hypot_f64(x: f64, y: f64) callconv(.c) f64 { return detHypotF64(x, y); }
pub export fn tsfg_rt_det_fmod_f64(a: f64, b: f64) callconv(.c) f64 { return detFmodF64(a, b); }
pub export fn tsfg_rt_det_fmod_f32(a: f32, b: f32) callconv(.c) f32 { return detFmodF32(a, b); }

test "tsfg_rt_det_fmod_f64 and tsfg_rt_det_fmod_f32 match IEEE-754 bit-for-bit with canonical NaN" {
    const f64_cases = [_][2]f64{
        .{ 5.5, 2.0 },
        .{ -5.5, 2.0 },
        .{ 5.5, -2.0 },
        .{ -5.5, -2.0 },
        .{ 4.0, 2.0 },
        .{ -4.0, 2.0 },
        .{ 0.0, 2.0 },
        .{ -0.0, 2.0 },
        .{ 1.25, 10.0 },
        .{ -1.25, 10.0 },
        .{ 1e300, 3.0 },
        .{ -1e300, 7.25 },
        .{ 1.0, std.math.inf(f64) },
        .{ -1.0, -std.math.inf(f64) },
        .{ @bitCast(@as(u64, 5)), @bitCast(@as(u64, 2)) }, // subnormal % subnormal
        .{ @bitCast(@as(u64, 0x0010_0000_0000_0001)), @bitCast(@as(u64, 3)) }, // normal % subnormal
        .{ @bitCast(@as(u64, 0x7fef_ffff_ffff_ffff)), @bitCast(@as(u64, 1)) }, // max_f64 % min_subnormal
    };
    for (f64_cases) |tc| {
        const got = tsfg_rt_det_fmod_f64(tc[0], tc[1]);
        const ref = @rem(tc[0], tc[1]);
        try std.testing.expectEqual(@as(u64, @bitCast(ref)), @as(u64, @bitCast(got)));
    }
    // Canonical NaN on invalid operands (div by +/-0, +/-Inf dividend, payload NaN)
    const bad_nan64: f64 = @bitCast(@as(u64, 0xfff8_1234_5678_9abc));
    try std.testing.expectEqual(CANON_NAN_F64_BITS, @as(u64, @bitCast(tsfg_rt_det_fmod_f64(1.0, 0.0))));
    try std.testing.expectEqual(CANON_NAN_F64_BITS, @as(u64, @bitCast(tsfg_rt_det_fmod_f64(1.0, -0.0))));
    try std.testing.expectEqual(CANON_NAN_F64_BITS, @as(u64, @bitCast(tsfg_rt_det_fmod_f64(std.math.inf(f64), 2.0))));
    try std.testing.expectEqual(CANON_NAN_F64_BITS, @as(u64, @bitCast(tsfg_rt_det_fmod_f64(-std.math.inf(f64), 2.0))));
    try std.testing.expectEqual(CANON_NAN_F64_BITS, @as(u64, @bitCast(tsfg_rt_det_fmod_f64(bad_nan64, 2.0))));
    try std.testing.expectEqual(CANON_NAN_F64_BITS, @as(u64, @bitCast(tsfg_rt_det_fmod_f64(2.0, bad_nan64))));

    const f32_cases = [_][2]f32{
        .{ 5.5, 2.0 },
        .{ -5.5, 2.0 },
        .{ 5.5, -2.0 },
        .{ -4.0, 2.0 },
        .{ -0.0, 1.5 },
        .{ 1e35, 3.0 },
        .{ -1e35, 7.25 },
        .{ 1.0, std.math.inf(f32) },
        .{ @bitCast(@as(u32, 7)), @bitCast(@as(u32, 3)) }, // subnormal % subnormal
        .{ @bitCast(@as(u32, 0x0080_0001)), @bitCast(@as(u32, 5)) }, // normal % subnormal
        .{ @bitCast(@as(u32, 0x7f7f_ffff)), @bitCast(@as(u32, 1)) }, // max_f32 % min_subnormal
    };
    for (f32_cases) |tc| {
        const got = tsfg_rt_det_fmod_f32(tc[0], tc[1]);
        const ref = @rem(tc[0], tc[1]);
        try std.testing.expectEqual(@as(u32, @bitCast(ref)), @as(u32, @bitCast(got)));
    }
    const bad_nan32: f32 = @bitCast(@as(u32, 0xffc0_1234));
    try std.testing.expectEqual(CANON_NAN_F32_BITS, @as(u32, @bitCast(tsfg_rt_det_fmod_f32(1.0, 0.0))));
    try std.testing.expectEqual(CANON_NAN_F32_BITS, @as(u32, @bitCast(tsfg_rt_det_fmod_f32(std.math.inf(f32), 2.0))));
    try std.testing.expectEqual(CANON_NAN_F32_BITS, @as(u32, @bitCast(tsfg_rt_det_fmod_f32(bad_nan32, 2.0))));
    try std.testing.expectEqual(CANON_NAN_F32_BITS, @as(u32, @bitCast(tsfg_rt_det_fmod_f32(2.0, bad_nan32))));
}

