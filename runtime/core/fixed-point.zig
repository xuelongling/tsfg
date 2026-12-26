// SPDX-License-Identifier: MIT
// Deterministic Q16.16 (`fx32`) and Q32.32 (`fx64`) fixed-point arithmetic & vectors.
// Pure integer implementation (zero floating-point operations) guaranteeing 100% bit-exact
// cross-platform parity across x86-64, ARM64, wasm32, VM, and LLVM AOT.

const std = @import("std");

pub const FixedPointError = error{
    DivideByZero,
};

pub const FX32_SHIFT: u5 = 16;
pub const FX32_ONE: i32 = 1 << 16;
pub const FX32_MIN: i32 = std.math.minInt(i32);
pub const FX32_MAX: i32 = std.math.maxInt(i32);

pub const FX64_SHIFT: u6 = 32;
pub const FX64_ONE: i64 = @as(i64, 1) << 32;
pub const FX64_MIN: i64 = std.math.minInt(i64);
pub const FX64_MAX: i64 = std.math.maxInt(i64);

// Q28 and Q24 constants for pure-integer trig reduction and minimax evaluation.
// `HALF_PI_Q28 = round((pi/2) * 2^28) = 421657428`, `QUARTER_PI_Q28 = 210828714`.
const HALF_PI_Q28: i64 = 421657428;
const QUARTER_PI_Q28: i64 = 210828714;
const ONE_Q24: i64 = 16777216;
const S3_Q24: i64 = 2796203; // round(2^24 / 6)
const S5_Q24: i64 = 139810; // round(2^24 / 120)
const S7_Q24: i64 = 3329; // round(2^24 / 5040)
const C2_Q24: i64 = 8388608; // 2^24 / 2
const C4_Q24: i64 = 699051; // round(2^24 / 24)
const C6_Q24: i64 = 23302; // round(2^24 / 720)
const C8_Q24: i64 = 416; // round(2^24 / 40320)

pub const Fx32 = extern struct {
    raw: i32,

    pub inline fn fromI32(v: i32) Fx32 {
        return .{ .raw = fx32FromI32(v) };
    }
    pub inline fn fromI32Sat(v: i32) Fx32 {
        return .{ .raw = fx32FromI32Sat(v) };
    }
    pub inline fn toI32(self: Fx32) i32 {
        return fx32ToI32(self.raw);
    }
    pub inline fn fromRaw(raw: i32) Fx32 {
        return .{ .raw = raw };
    }
    pub inline fn toRaw(self: Fx32) i32 {
        return self.raw;
    }
    pub inline fn mul(self: Fx32, rhs: Fx32) Fx32 {
        return .{ .raw = fx32Mul(self.raw, rhs.raw) };
    }
    pub inline fn div(self: Fx32, rhs: Fx32) FixedPointError!Fx32 {
        return .{ .raw = try fx32Div(self.raw, rhs.raw) };
    }
    pub inline fn divSat(self: Fx32, rhs: Fx32) Fx32 {
        return .{ .raw = fx32DivSat(self.raw, rhs.raw) };
    }
    pub inline fn sqrt(self: Fx32) Fx32 {
        return .{ .raw = fx32Sqrt(self.raw) };
    }
    pub inline fn sin(self: Fx32) Fx32 {
        return .{ .raw = fx32Sin(self.raw) };
    }
    pub inline fn cos(self: Fx32) Fx32 {
        return .{ .raw = fx32Cos(self.raw) };
    }
};

pub const Fx64 = extern struct {
    raw: i64,

    pub inline fn fromI64(v: i64) Fx64 {
        return .{ .raw = fx64FromI64(v) };
    }
    pub inline fn toI64(self: Fx64) i64 {
        return fx64ToI64(self.raw);
    }
    pub inline fn fromRaw(raw: i64) Fx64 {
        return .{ .raw = raw };
    }
    pub inline fn toRaw(self: Fx64) i64 {
        return self.raw;
    }
    pub inline fn mul(self: Fx64, rhs: Fx64) Fx64 {
        return .{ .raw = fx64Mul(self.raw, rhs.raw) };
    }
    pub inline fn div(self: Fx64, rhs: Fx64) FixedPointError!Fx64 {
        return .{ .raw = try fx64Div(self.raw, rhs.raw) };
    }
    pub inline fn divSat(self: Fx64, rhs: Fx64) Fx64 {
        return .{ .raw = fx64DivSat(self.raw, rhs.raw) };
    }
};

pub const Vec2fx = extern struct {
    x: i32,
    y: i32,

    pub inline fn make(x: i32, y: i32) Vec2fx {
        return .{ .x = x, .y = y };
    }
    pub inline fn add(a: Vec2fx, b: Vec2fx) Vec2fx {
        return .{ .x = a.x +% b.x, .y = a.y +% b.y };
    }
    pub inline fn sub(a: Vec2fx, b: Vec2fx) Vec2fx {
        return .{ .x = a.x -% b.x, .y = a.y -% b.y };
    }
    pub inline fn scale(v: Vec2fx, s: i32) Vec2fx {
        return .{ .x = fx32Mul(v.x, s), .y = fx32Mul(v.y, s) };
    }
    pub inline fn dot(a: Vec2fx, b: Vec2fx) i32 {
        return fx32Mul(a.x, b.x) +% fx32Mul(a.y, b.y);
    }
    pub inline fn lengthSq(v: Vec2fx) i32 {
        return dot(v, v);
    }
    pub inline fn length(v: Vec2fx) i32 {
        const dx: i128 = v.x;
        const dy: i128 = v.y;
        const sum: u128 = @intCast(dx * dx + dy * dy);
        const root = isqrtU128(sum);
        if (root > @as(u128, @intCast(FX32_MAX))) return FX32_MAX;
        return @intCast(root);
    }
};

pub const Vec3fx = extern struct {
    x: i32,
    y: i32,
    z: i32,

    pub inline fn make(x: i32, y: i32, z: i32) Vec3fx {
        return .{ .x = x, .y = y, .z = z };
    }
    pub inline fn add(a: Vec3fx, b: Vec3fx) Vec3fx {
        return .{ .x = a.x +% b.x, .y = a.y +% b.y, .z = a.z +% b.z };
    }
    pub inline fn sub(a: Vec3fx, b: Vec3fx) Vec3fx {
        return .{ .x = a.x -% b.x, .y = a.y -% b.y, .z = a.z -% b.z };
    }
    pub inline fn scale(v: Vec3fx, s: i32) Vec3fx {
        return .{ .x = fx32Mul(v.x, s), .y = fx32Mul(v.y, s), .z = fx32Mul(v.z, s) };
    }
    pub inline fn dot(a: Vec3fx, b: Vec3fx) i32 {
        return (fx32Mul(a.x, b.x) +% fx32Mul(a.y, b.y)) +% fx32Mul(a.z, b.z);
    }
    pub inline fn cross(a: Vec3fx, b: Vec3fx) Vec3fx {
        return .{
            .x = fx32Mul(a.y, b.z) -% fx32Mul(a.z, b.y),
            .y = fx32Mul(a.z, b.x) -% fx32Mul(a.x, b.z),
            .z = fx32Mul(a.x, b.y) -% fx32Mul(a.y, b.x),
        };
    }
    pub inline fn lengthSq(v: Vec3fx) i32 {
        return dot(v, v);
    }
    pub inline fn length(v: Vec3fx) i32 {
        const dx: i128 = v.x;
        const dy: i128 = v.y;
        const dz: i128 = v.z;
        const sum: u128 = @intCast(dx * dx + dy * dy + dz * dz);
        const root = isqrtU128(sum);
        if (root > @as(u128, @intCast(FX32_MAX))) return FX32_MAX;
        return @intCast(root);
    }
};

comptime {
    if (@sizeOf(Fx32) != 4) @compileError("Fx32 must be 4 bytes");
    if (@sizeOf(Fx64) != 8) @compileError("Fx64 must be 8 bytes");
    if (@sizeOf(Vec2fx) != 8) @compileError("Vec2fx must be 8 bytes");
    if (@sizeOf(Vec3fx) != 12) @compileError("Vec3fx must be 12 bytes");
}

// ============================================================================
// Free Q16.16 (`fx32`) and Q32.32 (`fx64`) primitives
// ============================================================================

pub inline fn fx32FromI32(v: i32) i32 {
    return @bitCast(@as(u32, @bitCast(v)) << FX32_SHIFT);
}

pub inline fn fx32FromI32Sat(v: i32) i32 {
    if (v > 32767) return FX32_MAX;
    if (v < -32768) return FX32_MIN;
    return v << FX32_SHIFT;
}

pub inline fn fx32ToI32(v: i32) i32 {
    return v >> FX32_SHIFT;
}

pub inline fn fx32FromRaw(raw: i32) i32 {
    return raw;
}

pub inline fn fx32ToRaw(v: i32) i32 {
    return v;
}

pub inline fn fx64FromI64(v: i64) i64 {
    return @bitCast(@as(u64, @bitCast(v)) << FX64_SHIFT);
}

pub inline fn fx64ToI64(v: i64) i64 {
    return v >> FX64_SHIFT;
}

pub inline fn fx64FromRaw(raw: i64) i64 {
    return raw;
}

pub inline fn fx64ToRaw(v: i64) i64 {
    return v;
}

pub inline fn fx32AddSat(a: i32, b: i32) i32 {
    return std.math.add(i32, a, b) catch if (b >= 0) FX32_MAX else FX32_MIN;
}

pub inline fn fx32SubSat(a: i32, b: i32) i32 {
    return std.math.sub(i32, a, b) catch if (b < 0) FX32_MAX else FX32_MIN;
}

pub inline fn fx32Mul(a: i32, b: i32) i32 {
    const prod: i64 = @as(i64, a) *% @as(i64, b);
    return @truncate(prod >> FX32_SHIFT);
}

pub inline fn fx32MulSat(a: i32, b: i32) i32 {
    const prod: i64 = (@as(i64, a) * @as(i64, b)) >> FX32_SHIFT;
    if (prod > FX32_MAX) return FX32_MAX;
    if (prod < FX32_MIN) return FX32_MIN;
    return @intCast(prod);
}

pub fn fx32Div(a: i32, b: i32) FixedPointError!i32 {
    if (b == 0) return error.DivideByZero;
    const num: i64 = @as(i64, a) << FX32_SHIFT;
    const q: i64 = @divTrunc(num, @as(i64, b));
    return @truncate(q);
}

pub fn fx32DivSat(a: i32, b: i32) i32 {
    if (b == 0) return if (a >= 0) FX32_MAX else FX32_MIN;
    const num: i64 = @as(i64, a) << FX32_SHIFT;
    const q: i64 = @divTrunc(num, @as(i64, b));
    if (q > FX32_MAX) return FX32_MAX;
    if (q < FX32_MIN) return FX32_MIN;
    return @intCast(q);
}

pub inline fn fx64AddSat(a: i64, b: i64) i64 {
    return std.math.add(i64, a, b) catch if (b >= 0) FX64_MAX else FX64_MIN;
}

pub inline fn fx64SubSat(a: i64, b: i64) i64 {
    return std.math.sub(i64, a, b) catch if (b < 0) FX64_MAX else FX64_MIN;
}

pub inline fn fx64Mul(a: i64, b: i64) i64 {
    const prod: i128 = @as(i128, a) *% @as(i128, b);
    return @truncate(prod >> FX64_SHIFT);
}

pub inline fn fx64MulSat(a: i64, b: i64) i64 {
    const prod: i128 = (@as(i128, a) * @as(i128, b)) >> FX64_SHIFT;
    if (prod > FX64_MAX) return FX64_MAX;
    if (prod < FX64_MIN) return FX64_MIN;
    return @intCast(prod);
}

pub fn fx64Div(a: i64, b: i64) FixedPointError!i64 {
    if (b == 0) return error.DivideByZero;
    const num: i128 = @as(i128, a) << FX64_SHIFT;
    const q: i128 = @divTrunc(num, @as(i128, b));
    return @truncate(q);
}

pub fn fx64DivSat(a: i64, b: i64) i64 {
    if (b == 0) return if (a >= 0) FX64_MAX else FX64_MIN;
    const num: i128 = @as(i128, a) << FX64_SHIFT;
    const q: i128 = @divTrunc(num, @as(i128, b));
    if (q > FX64_MAX) return FX64_MAX;
    if (q < FX64_MIN) return FX64_MIN;
    return @intCast(q);
}

fn isqrtU128(val: u128) u128 {
    var n = val;
    var root: u128 = 0;
    var bit: u128 = @as(u128, 1) << 126;
    while (bit > n) : (bit >>= 2) {}
    while (bit != 0) : (bit >>= 2) {
        const trial = root + bit;
        if (n >= trial) {
            n -= trial;
            root = (root >> 1) + bit;
        } else {
            root >>= 1;
        }
    }
    return root;
}

/// Bit-exact integer floor square root for Q16.16 (`isqrt(u64(v) << 16)`).
/// Returns 0 for non-positive inputs (zero UB, zero floating point).
pub fn fx32Sqrt(v: i32) i32 {
    if (v <= 0) return 0;
    var n: u64 = @as(u64, @intCast(v)) << FX32_SHIFT;
    var root: u64 = 0;
    var bit: u64 = @as(u64, 1) << 46;
    while (bit > n) : (bit >>= 2) {}
    while (bit != 0) : (bit >>= 2) {
        const trial = root + bit;
        if (n >= trial) {
            n -= trial;
            root = (root >> 1) + bit;
        } else {
            root >>= 1;
        }
    }
    return @intCast(root);
}

fn evalSinQ24(t_q24: i64) i64 {
    const t2: i64 = (t_q24 *% t_q24) >> 24;
    var p: i64 = S5_Q24 -% ((t2 *% S7_Q24) >> 24);
    p = S3_Q24 -% ((t2 *% p) >> 24);
    p = ONE_Q24 -% ((t2 *% p) >> 24);
    return (t_q24 *% p) >> 24;
}

fn evalCosQ24(t_q24: i64) i64 {
    const t2: i64 = (t_q24 *% t_q24) >> 24;
    var q: i64 = C6_Q24 -% ((t2 *% C8_Q24) >> 24);
    q = C4_Q24 -% ((t2 *% q) >> 24);
    q = C2_Q24 -% ((t2 *% q) >> 24);
    return ONE_Q24 -% ((t2 *% q) >> 24);
}

fn fx32TrigReduced(v: i32, want_cos: bool) i32 {
    const x_q28: i64 = @as(i64, v) << 12;
    const neg: bool = x_q28 < 0;
    const ax_q28: i64 = if (neg) -x_q28 else x_q28;
    const k: i64 = @divTrunc(ax_q28 + QUARTER_PI_Q28, HALF_PI_Q28);
    const t_q28: i64 = ax_q28 - (k * HALF_PI_Q28);
    const t_q24: i64 = t_q28 >> 4;
    const quad_raw: i64 = k & 3;
    const quad: i64 = if (want_cos) (quad_raw + 1) & 3 else quad_raw;

    const mag_q24: i64 = switch (quad) {
        0 => evalSinQ24(t_q24),
        1 => evalCosQ24(t_q24),
        2 => -evalSinQ24(t_q24),
        else => -evalCosQ24(t_q24),
    };
    const signed_q24: i64 = if (!want_cos and neg) -mag_q24 else mag_q24;
    if (signed_q24 >= 0) {
        return @truncate((signed_q24 + 128) >> 8);
    }
    return @truncate(-((-signed_q24 + 128) >> 8));
}

pub fn fx32Sin(v: i32) i32 {
    return fx32TrigReduced(v, false);
}

pub fn fx32Cos(v: i32) i32 {
    return fx32TrigReduced(v, true);
}

// ============================================================================
// Unit tests
// ============================================================================
test "fixed-point: fx32/fx64 exact conversions, mul, div, div-by-zero, and sqrt" {
    try std.testing.expectEqual(@as(i32, 3 << 16), fx32FromI32(3));
    try std.testing.expectEqual(@as(i32, 3), fx32ToI32(fx32FromI32(3)));
    try std.testing.expectEqual(@as(i32, -2), fx32ToI32(fx32FromI32(-2)));
    try std.testing.expectEqual(FX32_MAX, fx32FromI32Sat(40000));
    try std.testing.expectEqual(FX32_MIN, fx32FromI32Sat(-40000));

    const one_half: i32 = 32768; // 0.5
    const three: i32 = fx32FromI32(3);
    try std.testing.expectEqual(@as(i32, 98304), fx32Mul(three, one_half)); // 1.5
    try std.testing.expectEqual(@as(i32, -98304), fx32Mul(-three, one_half)); // -1.5
    try std.testing.expectEqual(@as(i32, 6 << 16), try fx32Div(three, one_half)); // 6.0
    try std.testing.expectError(error.DivideByZero, fx32Div(three, 0));
    try std.testing.expectEqual(FX32_MAX, fx32DivSat(three, 0));
    try std.testing.expectEqual(FX32_MIN, fx32DivSat(-three, 0));

    // fx64 Q32.32
    const g2 = fx64FromI64(2);
    const g5 = fx64FromI64(5);
    try std.testing.expectEqual(@as(i64, 10), fx64ToI64(fx64Mul(g2, g5)));
    try std.testing.expectEqual(@as(i64, 2 << 32), try fx64Div(fx64FromI64(10), g5));
    try std.testing.expectError(error.DivideByZero, fx64Div(g5, 0));

    // Exact integer isqrt
    try std.testing.expectEqual(@as(i32, 0), fx32Sqrt(0));
    try std.testing.expectEqual(@as(i32, 0), fx32Sqrt(-100));
    try std.testing.expectEqual(@as(i32, 2 << 16), fx32Sqrt(4 << 16));
    try std.testing.expectEqual(@as(i32, 92681), fx32Sqrt(2 << 16)); // floor(sqrt(2) * 65536)
    try std.testing.expectEqual(@as(i32, 1 << 16), fx32Sqrt(1 << 16));
}

test "fixed-point: fx32 sin/cos accuracy within 3 LSB across [-20, 20] rad + Vec2fx/Vec3fx" {
    var i: i32 = -200;
    while (i <= 200) : (i += 1) {
        const rad: f64 = @as(f64, @floatFromInt(i)) * 0.1;
        const x: i32 = @intFromFloat(@round(rad * 65536.0));
        const q_rad: f64 = @as(f64, @floatFromInt(x)) / 65536.0;
        const ref_s: i32 = @intFromFloat(@round(@sin(q_rad) * 65536.0));
        const ref_c: i32 = @intFromFloat(@round(@cos(q_rad) * 65536.0));
        const ds: i32 = @intCast(@abs(fx32Sin(x) - ref_s));
        const dc: i32 = @intCast(@abs(fx32Cos(x) - ref_c));
        try std.testing.expect(ds <= 3);
        try std.testing.expect(dc <= 3);
    }

    // Extreme boundary: INT32_MIN must not overflow
    _ = fx32Sin(FX32_MIN);
    _ = fx32Cos(FX32_MIN);

    // Vec2fx / Vec3fx geometry
    const v2 = Vec2fx.make(fx32FromI32(3), fx32FromI32(4));
    try std.testing.expectEqual(@as(i32, 5 << 16), v2.length());
    // Large vectors exceeding i32 dot-product range must compute exact Q16.16 length without overflow
    try std.testing.expectEqual(@as(i32, 0), fx32FromI32(std.math.minInt(i32)));
    try std.testing.expectEqual(@as(i64, 0), fx64FromI64(std.math.minInt(i64)));
    try std.testing.expectEqual(@as(i32, 200 << 16), Vec2fx.make(fx32FromI32(200), 0).length());
    try std.testing.expectEqual(@as(i32, 200 << 16), Vec3fx.make(0, fx32FromI32(-200), 0).length());
    try std.testing.expectEqual(FX32_MAX, Vec2fx.make(FX32_MAX, FX32_MAX).length());
    const a = Vec3fx.make(fx32FromI32(1), 0, 0);
    const b = Vec3fx.make(0, fx32FromI32(1), 0);
    const c = a.cross(b);
    try std.testing.expectEqual(@as(i32, 0), c.x);
    try std.testing.expectEqual(@as(i32, 0), c.y);
    try std.testing.expectEqual(@as(i32, 1 << 16), c.z);
}
