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

pub fn strictRemF64(a: f64, b: f64) u64 {
    @setFloatMode(.strict);
    return canonF64(@rem(a, b));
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
    return canonF32(@rem(a, b));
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
