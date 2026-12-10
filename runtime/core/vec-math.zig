// SPDX-License-Identifier: MIT
// Value-plane SIMD game math primitives (Vec2f, Vec3f, Vec4f, Quatf, Mat4f).
// Single source of truth shared between Zig VM and LLVM AOT with strict IEEE-754
// left-to-right parenthesized reductions and zero implicit FMA.

const std = @import("std");
const values = @import("values.zig");

pub const TsfgVal = values.TsfgVal;
pub const RuntimeError = values.RuntimeError;

pub const VEC_KIND_VEC2F: u8 = 0;
pub const VEC_KIND_VEC3F: u8 = 1;
pub const VEC_KIND_VEC4F: u8 = 2;
pub const VEC_KIND_QUATF: u8 = 3;
pub const VEC_KIND_MAT4F: u8 = 4;

pub const VEC_OP_VEC2F: u8 = 0;
pub const VEC_OP_VEC3F: u8 = 1;
pub const VEC_OP_VEC4F: u8 = 2;
pub const VEC_OP_QUATF_IDENTITY: u8 = 3;
pub const VEC_OP_QUATF_FROM_AXIS_ANGLE: u8 = 4;
pub const VEC_OP_MAT4F_IDENTITY: u8 = 5;
pub const VEC_OP_MAT4F_PERSPECTIVE: u8 = 6;
pub const VEC_OP_MAT4F_TRS: u8 = 7;
pub const VEC_OP_ADD: u8 = 8;
pub const VEC_OP_SUB: u8 = 9;
pub const VEC_OP_MUL: u8 = 10;
pub const VEC_OP_SCALE: u8 = 11;
pub const VEC_OP_DOT: u8 = 12;
pub const VEC_OP_CROSS: u8 = 13;
pub const VEC_OP_LENGTH: u8 = 14;
pub const VEC_OP_LENGTH_SQ: u8 = 15;
pub const VEC_OP_NORMALIZE: u8 = 16;
pub const VEC_OP_LERP: u8 = 17;
pub const VEC_OP_CLAMP: u8 = 18;
pub const VEC_OP_QUAT_MUL: u8 = 19;
pub const VEC_OP_QUAT_SLERP: u8 = 20;
pub const VEC_OP_QUAT_ROTATE_VEC3: u8 = 21;
pub const VEC_OP_MAT4_MUL: u8 = 22;
pub const VEC_OP_MAT4_TRANSPOSE: u8 = 23;
pub const VEC_OP_MAT4_TRANSFORM_VEC4: u8 = 24;

pub const Vec2f = extern struct {
    x: f32,
    y: f32,
};

pub const Vec3f = extern struct {
    x: f32,
    y: f32,
    z: f32,
    _pad: f32 = 0.0,
};

pub const Vec4f = extern struct {
    x: f32 align(16),
    y: f32,
    z: f32,
    w: f32,
};

pub const Quatf = extern struct {
    x: f32 align(16),
    y: f32,
    z: f32,
    w: f32,
};

pub const Mat4f = extern struct {
    c0: Vec4f align(16),
    c1: Vec4f,
    c2: Vec4f,
    c3: Vec4f,
};

comptime {
    if (@sizeOf(Vec2f) != 8) @compileError("Vec2f size must be 8 bytes");
    if (@sizeOf(Vec3f) != 16) @compileError("Vec3f ABI padded size must be 16 bytes");
    if (@sizeOf(Vec4f) != 16 or @alignOf(Vec4f) != 16) @compileError("Vec4f must be 16B aligned to 16B");
    if (@sizeOf(Quatf) != 16 or @alignOf(Quatf) != 16) @compileError("Quatf must be 16B aligned to 16B");
    if (@sizeOf(Mat4f) != 64 or @alignOf(Mat4f) != 16) @compileError("Mat4f must be 64B aligned to 16B");
}

// ============================================================================
// Strict IEEE-754 f32 primitives (zero FMA contraction, canonical quiet NaN)
// ============================================================================
pub inline fn canonF32(v: f32) f32 {
    if (std.math.isNan(v)) return @bitCast(values.CANON_NAN_F32_BITS);
    return v;
}

pub inline fn canonF32Bits(v: f32) u32 {
    if (std.math.isNan(v)) return values.CANON_NAN_F32_BITS;
    return @bitCast(v);
}

inline fn f32Add(a: f32, b: f32) f32 {
    @setFloatMode(.strict);
    return canonF32(a + b);
}

inline fn f32Sub(a: f32, b: f32) f32 {
    @setFloatMode(.strict);
    return canonF32(a - b);
}

inline fn f32Mul(a: f32, b: f32) f32 {
    @setFloatMode(.strict);
    return canonF32(a * b);
}

inline fn f32Div(a: f32, b: f32) f32 {
    @setFloatMode(.strict);
    return canonF32(a / b);
}

inline fn f32Neg(a: f32) f32 {
    @setFloatMode(.strict);
    if (std.math.isNan(a)) return @bitCast(values.CANON_NAN_F32_BITS);
    return -a;
}

inline fn f32Sqrt(a: f32) f32 {
    @setFloatMode(.strict);
    return canonF32(@sqrt(a));
}

inline fn f32Sin(a: f32) f32 {
    @setFloatMode(.strict);
    if (std.math.isNan(a)) return @bitCast(values.CANON_NAN_F32_BITS);
    return canonF32(@floatCast(@sin(@as(f64, a))));
}

inline fn f32Cos(a: f32) f32 {
    @setFloatMode(.strict);
    if (std.math.isNan(a)) return @bitCast(values.CANON_NAN_F32_BITS);
    return canonF32(@floatCast(@cos(@as(f64, a))));
}

inline fn f32Tan(a: f32) f32 {
    @setFloatMode(.strict);
    if (std.math.isNan(a)) return @bitCast(values.CANON_NAN_F32_BITS);
    return canonF32(@floatCast(@tan(@as(f64, a))));
}

inline fn f32Acos(a: f32) f32 {
    @setFloatMode(.strict);
    if (std.math.isNan(a)) return @bitCast(values.CANON_NAN_F32_BITS);
    return canonF32(@floatCast(std.math.acos(@as(f64, a))));
}

inline fn f32Clamp(x: f32, lo: f32, hi: f32) f32 {
    @setFloatMode(.strict);
    if (std.math.isNan(x) or std.math.isNan(lo) or std.math.isNan(hi)) {
        return @bitCast(values.CANON_NAN_F32_BITS);
    }
    if (x < lo) return lo;
    if (x > hi) return hi;
    return x;
}

// ============================================================================
// Pure Value-Plane Vector, Quaternion, and Column-Major Mat4f Operations
// ============================================================================
pub fn makeVec2f(x: f32, y: f32) Vec2f {
    return .{ .x = canonF32(x), .y = canonF32(y) };
}

pub fn makeVec3f(x: f32, y: f32, z: f32) Vec3f {
    return .{ .x = canonF32(x), .y = canonF32(y), .z = canonF32(z), ._pad = 0.0 };
}

pub fn makeVec4f(x: f32, y: f32, z: f32, w: f32) Vec4f {
    return .{ .x = canonF32(x), .y = canonF32(y), .z = canonF32(z), .w = canonF32(w) };
}

pub fn packVec2f(v: Vec2f) u64 {
    const lo: u64 = canonF32Bits(v.x);
    const hi: u64 = canonF32Bits(v.y);
    return lo | (hi << 32);
}

pub fn unpackVec2f(payload: u64) Vec2f {
    const lo: u32 = @truncate(payload);
    const hi: u32 = @truncate(payload >> 32);
    return .{ .x = @bitCast(lo), .y = @bitCast(hi) };
}

pub fn vec2Add(a: Vec2f, b: Vec2f) Vec2f {
    return .{ .x = f32Add(a.x, b.x), .y = f32Add(a.y, b.y) };
}
pub fn vec2Sub(a: Vec2f, b: Vec2f) Vec2f {
    return .{ .x = f32Sub(a.x, b.x), .y = f32Sub(a.y, b.y) };
}
pub fn vec2Mul(a: Vec2f, b: Vec2f) Vec2f {
    return .{ .x = f32Mul(a.x, b.x), .y = f32Mul(a.y, b.y) };
}
pub fn vec2Scale(v: Vec2f, s: f32) Vec2f {
    return .{ .x = f32Mul(v.x, s), .y = f32Mul(v.y, s) };
}
pub fn vec2Dot(a: Vec2f, b: Vec2f) f32 {
    @setFloatMode(.strict);
    const p0 = f32Mul(a.x, b.x);
    const p1 = f32Mul(a.y, b.y);
    return f32Add(p0, p1);
}
pub fn vec2LengthSq(v: Vec2f) f32 {
    return vec2Dot(v, v);
}
pub fn vec2Length(v: Vec2f) f32 {
    return f32Sqrt(vec2LengthSq(v));
}
pub fn vec2Normalize(v: Vec2f) Vec2f {
    const lsq = vec2LengthSq(v);
    if (std.math.isNan(lsq)) {
        const nan: f32 = @bitCast(values.CANON_NAN_F32_BITS);
        return .{ .x = nan, .y = nan };
    }
    if (lsq == 0.0) return .{ .x = 0.0, .y = 0.0 };
    const len = f32Sqrt(lsq);
    return .{ .x = f32Div(v.x, len), .y = f32Div(v.y, len) };
}
pub fn vec2Lerp(a: Vec2f, b: Vec2f, t: f32) Vec2f {
    return .{
        .x = f32Add(a.x, f32Mul(f32Sub(b.x, a.x), t)),
        .y = f32Add(a.y, f32Mul(f32Sub(b.y, a.y), t)),
    };
}
pub fn vec2Clamp(v: Vec2f, lo: Vec2f, hi: Vec2f) Vec2f {
    return .{ .x = f32Clamp(v.x, lo.x, hi.x), .y = f32Clamp(v.y, lo.y, hi.y) };
}

pub fn vec3Add(a: Vec3f, b: Vec3f) Vec3f {
    return .{ .x = f32Add(a.x, b.x), .y = f32Add(a.y, b.y), .z = f32Add(a.z, b.z) };
}
pub fn vec3Sub(a: Vec3f, b: Vec3f) Vec3f {
    return .{ .x = f32Sub(a.x, b.x), .y = f32Sub(a.y, b.y), .z = f32Sub(a.z, b.z) };
}
pub fn vec3Mul(a: Vec3f, b: Vec3f) Vec3f {
    return .{ .x = f32Mul(a.x, b.x), .y = f32Mul(a.y, b.y), .z = f32Mul(a.z, b.z) };
}
pub fn vec3Scale(v: Vec3f, s: f32) Vec3f {
    return .{ .x = f32Mul(v.x, s), .y = f32Mul(v.y, s), .z = f32Mul(v.z, s) };
}
pub fn vec3Dot(a: Vec3f, b: Vec3f) f32 {
    @setFloatMode(.strict);
    const p0 = f32Mul(a.x, b.x);
    const p1 = f32Mul(a.y, b.y);
    const p2 = f32Mul(a.z, b.z);
    return f32Add(f32Add(p0, p1), p2);
}
pub fn vec3Cross(a: Vec3f, b: Vec3f) Vec3f {
    @setFloatMode(.strict);
    return .{
        .x = f32Sub(f32Mul(a.y, b.z), f32Mul(a.z, b.y)),
        .y = f32Sub(f32Mul(a.z, b.x), f32Mul(a.x, b.z)),
        .z = f32Sub(f32Mul(a.x, b.y), f32Mul(a.y, b.x)),
    };
}
pub fn vec3LengthSq(v: Vec3f) f32 {
    return vec3Dot(v, v);
}
pub fn vec3Length(v: Vec3f) f32 {
    return f32Sqrt(vec3LengthSq(v));
}
pub fn vec3Normalize(v: Vec3f) Vec3f {
    const lsq = vec3LengthSq(v);
    if (std.math.isNan(lsq)) {
        const nan: f32 = @bitCast(values.CANON_NAN_F32_BITS);
        return .{ .x = nan, .y = nan, .z = nan };
    }
    if (lsq == 0.0) return .{ .x = 0.0, .y = 0.0, .z = 0.0 };
    const len = f32Sqrt(lsq);
    return .{ .x = f32Div(v.x, len), .y = f32Div(v.y, len), .z = f32Div(v.z, len) };
}
pub fn vec3Lerp(a: Vec3f, b: Vec3f, t: f32) Vec3f {
    return .{
        .x = f32Add(a.x, f32Mul(f32Sub(b.x, a.x), t)),
        .y = f32Add(a.y, f32Mul(f32Sub(b.y, a.y), t)),
        .z = f32Add(a.z, f32Mul(f32Sub(b.z, a.z), t)),
    };
}
pub fn vec3Clamp(v: Vec3f, lo: Vec3f, hi: Vec3f) Vec3f {
    return .{
        .x = f32Clamp(v.x, lo.x, hi.x),
        .y = f32Clamp(v.y, lo.y, hi.y),
        .z = f32Clamp(v.z, lo.z, hi.z),
    };
}

pub fn vec4Add(a: Vec4f, b: Vec4f) Vec4f {
    return .{ .x = f32Add(a.x, b.x), .y = f32Add(a.y, b.y), .z = f32Add(a.z, b.z), .w = f32Add(a.w, b.w) };
}
pub fn vec4Sub(a: Vec4f, b: Vec4f) Vec4f {
    return .{ .x = f32Sub(a.x, b.x), .y = f32Sub(a.y, b.y), .z = f32Sub(a.z, b.z), .w = f32Sub(a.w, b.w) };
}
pub fn vec4Mul(a: Vec4f, b: Vec4f) Vec4f {
    return .{ .x = f32Mul(a.x, b.x), .y = f32Mul(a.y, b.y), .z = f32Mul(a.z, b.z), .w = f32Mul(a.w, b.w) };
}
pub fn vec4Scale(v: Vec4f, s: f32) Vec4f {
    return .{ .x = f32Mul(v.x, s), .y = f32Mul(v.y, s), .z = f32Mul(v.z, s), .w = f32Mul(v.w, s) };
}
/// Strict parenthesized dot product: `((x0*y0) + (x1*y1)) + ((x2*y2) + (x3*y3))`.
pub fn vec4Dot(a: Vec4f, b: Vec4f) f32 {
    @setFloatMode(.strict);
    const p0 = f32Mul(a.x, b.x);
    const p1 = f32Mul(a.y, b.y);
    const p2 = f32Mul(a.z, b.z);
    const p3 = f32Mul(a.w, b.w);
    const lo = f32Add(p0, p1);
    const hi = f32Add(p2, p3);
    return f32Add(lo, hi);
}
pub fn vec4LengthSq(v: Vec4f) f32 {
    return vec4Dot(v, v);
}
pub fn vec4Length(v: Vec4f) f32 {
    return f32Sqrt(vec4LengthSq(v));
}
pub fn vec4Normalize(v: Vec4f) Vec4f {
    const lsq = vec4LengthSq(v);
    if (std.math.isNan(lsq)) {
        const nan: f32 = @bitCast(values.CANON_NAN_F32_BITS);
        return .{ .x = nan, .y = nan, .z = nan, .w = nan };
    }
    if (lsq == 0.0) return .{ .x = 0.0, .y = 0.0, .z = 0.0, .w = 0.0 };
    const len = f32Sqrt(lsq);
    return .{
        .x = f32Div(v.x, len),
        .y = f32Div(v.y, len),
        .z = f32Div(v.z, len),
        .w = f32Div(v.w, len),
    };
}
pub fn vec4Lerp(a: Vec4f, b: Vec4f, t: f32) Vec4f {
    return .{
        .x = f32Add(a.x, f32Mul(f32Sub(b.x, a.x), t)),
        .y = f32Add(a.y, f32Mul(f32Sub(b.y, a.y), t)),
        .z = f32Add(a.z, f32Mul(f32Sub(b.z, a.z), t)),
        .w = f32Add(a.w, f32Mul(f32Sub(b.w, a.w), t)),
    };
}
pub fn vec4Clamp(v: Vec4f, lo: Vec4f, hi: Vec4f) Vec4f {
    return .{
        .x = f32Clamp(v.x, lo.x, hi.x),
        .y = f32Clamp(v.y, lo.y, hi.y),
        .z = f32Clamp(v.z, lo.z, hi.z),
        .w = f32Clamp(v.w, lo.w, hi.w),
    };
}

pub fn quatfIdentity() Quatf {
    return .{ .x = 0.0, .y = 0.0, .z = 0.0, .w = 1.0 };
}

pub fn quatfFromAxisAngle(axis: Vec3f, angle_rad: f32) Quatf {
    @setFloatMode(.strict);
    const lsq = vec3LengthSq(axis);
    if (std.math.isNan(lsq) or std.math.isNan(angle_rad)) {
        const nan: f32 = @bitCast(values.CANON_NAN_F32_BITS);
        return .{ .x = nan, .y = nan, .z = nan, .w = nan };
    }
    if (lsq == 0.0) return quatfIdentity();
    const len = f32Sqrt(lsq);
    const nx = f32Div(axis.x, len);
    const ny = f32Div(axis.y, len);
    const nz = f32Div(axis.z, len);
    const half = f32Mul(angle_rad, 0.5);
    const s = f32Sin(half);
    const c = f32Cos(half);
    return .{
        .x = f32Mul(nx, s),
        .y = f32Mul(ny, s),
        .z = f32Mul(nz, s),
        .w = c,
    };
}

pub fn quatMul(a: Quatf, b: Quatf) Quatf {
    @setFloatMode(.strict);
    const x = f32Add(
        f32Add(f32Mul(a.w, b.x), f32Mul(a.x, b.w)),
        f32Sub(f32Mul(a.y, b.z), f32Mul(a.z, b.y)),
    );
    const y = f32Add(
        f32Add(f32Mul(a.w, b.y), f32Mul(a.y, b.w)),
        f32Sub(f32Mul(a.z, b.x), f32Mul(a.x, b.z)),
    );
    const z = f32Add(
        f32Add(f32Mul(a.w, b.z), f32Mul(a.z, b.w)),
        f32Sub(f32Mul(a.x, b.y), f32Mul(a.y, b.x)),
    );
    const w = f32Sub(
        f32Sub(f32Mul(a.w, b.w), f32Mul(a.x, b.x)),
        f32Add(f32Mul(a.y, b.y), f32Mul(a.z, b.z)),
    );
    return .{ .x = x, .y = y, .z = z, .w = w };
}

pub fn quatSlerp(a: Quatf, b_in: Quatf, t: f32) Quatf {
    @setFloatMode(.strict);
    var b = b_in;
    var dot = vec4Dot(
        .{ .x = a.x, .y = a.y, .z = a.z, .w = a.w },
        .{ .x = b.x, .y = b.y, .z = b.z, .w = b.w },
    );
    if (std.math.isNan(dot) or std.math.isNan(t)) {
        const nan: f32 = @bitCast(values.CANON_NAN_F32_BITS);
        return .{ .x = nan, .y = nan, .z = nan, .w = nan };
    }
    if (dot < 0.0) {
        dot = f32Neg(dot);
        b = .{ .x = f32Neg(b.x), .y = f32Neg(b.y), .z = f32Neg(b.z), .w = f32Neg(b.w) };
    }
    if (dot > 0.9995) {
        const v = vec4Normalize(vec4Lerp(
            .{ .x = a.x, .y = a.y, .z = a.z, .w = a.w },
            .{ .x = b.x, .y = b.y, .z = b.z, .w = b.w },
            t,
        ));
        return .{ .x = v.x, .y = v.y, .z = v.z, .w = v.w };
    }
    const clamped_dot = f32Clamp(dot, -1.0, 1.0);
    const theta0 = f32Acos(clamped_dot);
    const theta = f32Mul(theta0, t);
    const sin_theta = f32Sin(theta);
    const sin_theta0 = f32Sin(theta0);
    const s0 = f32Sub(f32Cos(theta), f32Div(f32Mul(clamped_dot, sin_theta), sin_theta0));
    const s1 = f32Div(sin_theta, sin_theta0);
    return .{
        .x = f32Add(f32Mul(a.x, s0), f32Mul(b.x, s1)),
        .y = f32Add(f32Mul(a.y, s0), f32Mul(b.y, s1)),
        .z = f32Add(f32Mul(a.z, s0), f32Mul(b.z, s1)),
        .w = f32Add(f32Mul(a.w, s0), f32Mul(b.w, s1)),
    };
}

pub fn quatRotateVec3(q: Quatf, v: Vec3f) Vec3f {
    @setFloatMode(.strict);
    const qv = Vec3f{ .x = q.x, .y = q.y, .z = q.z };
    const t = vec3Scale(vec3Cross(qv, v), 2.0);
    return vec3Add(vec3Add(v, vec3Scale(t, q.w)), vec3Cross(qv, t));
}

pub fn mat4fIdentity() Mat4f {
    return .{
        .c0 = .{ .x = 1.0, .y = 0.0, .z = 0.0, .w = 0.0 },
        .c1 = .{ .x = 0.0, .y = 1.0, .z = 0.0, .w = 0.0 },
        .c2 = .{ .x = 0.0, .y = 0.0, .z = 1.0, .w = 0.0 },
        .c3 = .{ .x = 0.0, .y = 0.0, .z = 0.0, .w = 1.0 },
    };
}

pub fn mat4fPerspective(fov_y_rad: f32, aspect: f32, near: f32, far: f32) Mat4f {
    @setFloatMode(.strict);
    const half = f32Mul(fov_y_rad, 0.5);
    const f = f32Div(1.0, f32Tan(half));
    const nf = f32Div(1.0, f32Sub(near, far));
    return .{
        .c0 = .{ .x = f32Div(f, aspect), .y = 0.0, .z = 0.0, .w = 0.0 },
        .c1 = .{ .x = 0.0, .y = f, .z = 0.0, .w = 0.0 },
        .c2 = .{ .x = 0.0, .y = 0.0, .z = f32Mul(f32Add(far, near), nf), .w = -1.0 },
        .c3 = .{ .x = 0.0, .y = 0.0, .z = f32Mul(f32Mul(2.0, f32Mul(far, near)), nf), .w = 0.0 },
    };
}

pub fn mat4fTRS(t: Vec3f, q: Quatf, s: Vec3f) Mat4f {
    @setFloatMode(.strict);
    const x2 = f32Add(q.x, q.x);
    const y2 = f32Add(q.y, q.y);
    const z2 = f32Add(q.z, q.z);
    const xx = f32Mul(q.x, x2);
    const xy = f32Mul(q.x, y2);
    const xz = f32Mul(q.x, z2);
    const yy = f32Mul(q.y, y2);
    const yz = f32Mul(q.y, z2);
    const zz = f32Mul(q.z, z2);
    const wx = f32Mul(q.w, x2);
    const wy = f32Mul(q.w, y2);
    const wz = f32Mul(q.w, z2);
    return .{
        .c0 = .{
            .x = f32Mul(f32Sub(1.0, f32Add(yy, zz)), s.x),
            .y = f32Mul(f32Add(xy, wz), s.x),
            .z = f32Mul(f32Sub(xz, wy), s.x),
            .w = 0.0,
        },
        .c1 = .{
            .x = f32Mul(f32Sub(xy, wz), s.y),
            .y = f32Mul(f32Sub(1.0, f32Add(xx, zz)), s.y),
            .z = f32Mul(f32Add(yz, wx), s.y),
            .w = 0.0,
        },
        .c2 = .{
            .x = f32Mul(f32Add(xz, wy), s.z),
            .y = f32Mul(f32Sub(yz, wx), s.z),
            .z = f32Mul(f32Sub(1.0, f32Add(xx, yy)), s.z),
            .w = 0.0,
        },
        .c3 = .{ .x = canonF32(t.x), .y = canonF32(t.y), .z = canonF32(t.z), .w = 1.0 },
    };
}

pub fn mat4Transpose(m: Mat4f) Mat4f {
    return .{
        .c0 = .{ .x = m.c0.x, .y = m.c1.x, .z = m.c2.x, .w = m.c3.x },
        .c1 = .{ .x = m.c0.y, .y = m.c1.y, .z = m.c2.y, .w = m.c3.y },
        .c2 = .{ .x = m.c0.z, .y = m.c1.z, .z = m.c2.z, .w = m.c3.z },
        .c3 = .{ .x = m.c0.w, .y = m.c1.w, .z = m.c2.w, .w = m.c3.w },
    };
}

pub fn mat4TransformVec4(m: Mat4f, v: Vec4f) Vec4f {
    @setFloatMode(.strict);
    const r0 = Vec4f{ .x = m.c0.x, .y = m.c1.x, .z = m.c2.x, .w = m.c3.x };
    const r1 = Vec4f{ .x = m.c0.y, .y = m.c1.y, .z = m.c2.y, .w = m.c3.y };
    const r2 = Vec4f{ .x = m.c0.z, .y = m.c1.z, .z = m.c2.z, .w = m.c3.z };
    const r3 = Vec4f{ .x = m.c0.w, .y = m.c1.w, .z = m.c2.w, .w = m.c3.w };
    return .{
        .x = vec4Dot(r0, v),
        .y = vec4Dot(r1, v),
        .z = vec4Dot(r2, v),
        .w = vec4Dot(r3, v),
    };
}

pub fn mat4Mul(a: Mat4f, b: Mat4f) Mat4f {
    return .{
        .c0 = mat4TransformVec4(a, b.c0),
        .c1 = mat4TransformVec4(a, b.c1),
        .c2 = mat4TransformVec4(a, b.c2),
        .c3 = mat4TransformVec4(a, b.c3),
    };
}

// ============================================================================
// Non-GC Immutable Value-Plane Storage for Vec3f/Vec4f/Quatf/Mat4f
// ============================================================================
const SpinMutex = struct {
    flag: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fn lock(self: *SpinMutex) void {
        while (self.flag.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    fn unlock(self: *SpinMutex) void {
        self.flag.store(0, .release);
    }
};

const VEC4_SLAB_LEN: usize = 1024;
const MAT4_SLAB_LEN: usize = 256;
const Vec4Slab = [VEC4_SLAB_LEN]Vec4f;
const Mat4Slab = [MAT4_SLAB_LEN]Mat4f;

pub const VecStore = struct {
    allocator: std.mem.Allocator,
    mu: SpinMutex = .{},
    vec4_slabs: std.ArrayListUnmanaged(*Vec4Slab) = .empty,
    vec4_len: usize = 0,
    mat4_slabs: std.ArrayListUnmanaged(*Mat4Slab) = .empty,
    mat4_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator) VecStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *VecStore) void {
        for (self.vec4_slabs.items) |slab| self.allocator.destroy(slab);
        self.vec4_slabs.deinit(self.allocator);
        for (self.mat4_slabs.items) |slab| self.allocator.destroy(slab);
        self.mat4_slabs.deinit(self.allocator);
    }

    pub fn storeVec4(self: *VecStore, v: Vec4f) RuntimeError!u64 {
        self.mu.lock();
        defer self.mu.unlock();
        const id = self.vec4_len;
        const slab_idx = id / VEC4_SLAB_LEN;
        const slot_idx = id % VEC4_SLAB_LEN;
        if (slab_idx >= self.vec4_slabs.items.len) {
            const slab = self.allocator.create(Vec4Slab) catch return error.OutOfMemory;
            errdefer self.allocator.destroy(slab);
            self.vec4_slabs.append(self.allocator, slab) catch return error.OutOfMemory;
        }
        self.vec4_slabs.items[slab_idx][slot_idx] = v;
        self.vec4_len = id + 1;
        return @intCast(id);
    }

    pub fn loadVec4(self: *VecStore, id: u64) RuntimeError!Vec4f {
        self.mu.lock();
        defer self.mu.unlock();
        if (id >= self.vec4_len) return error.InvalidHandle;
        const idx: usize = @intCast(id);
        return self.vec4_slabs.items[idx / VEC4_SLAB_LEN][idx % VEC4_SLAB_LEN];
    }

    pub fn storeVec3(self: *VecStore, v: Vec3f) RuntimeError!u64 {
        return self.storeVec4(.{ .x = v.x, .y = v.y, .z = v.z, .w = 0.0 });
    }

    pub fn loadVec3(self: *VecStore, id: u64) RuntimeError!Vec3f {
        const v4 = try self.loadVec4(id);
        return .{ .x = v4.x, .y = v4.y, .z = v4.z, ._pad = 0.0 };
    }

    pub fn storeQuat(self: *VecStore, q: Quatf) RuntimeError!u64 {
        return self.storeVec4(.{ .x = q.x, .y = q.y, .z = q.z, .w = q.w });
    }

    pub fn loadQuat(self: *VecStore, id: u64) RuntimeError!Quatf {
        const v4 = try self.loadVec4(id);
        return .{ .x = v4.x, .y = v4.y, .z = v4.z, .w = v4.w };
    }

    pub fn storeMat4(self: *VecStore, m: Mat4f) RuntimeError!u64 {
        self.mu.lock();
        defer self.mu.unlock();
        const id = self.mat4_len;
        const slab_idx = id / MAT4_SLAB_LEN;
        const slot_idx = id % MAT4_SLAB_LEN;
        if (slab_idx >= self.mat4_slabs.items.len) {
            const slab = self.allocator.create(Mat4Slab) catch return error.OutOfMemory;
            errdefer self.allocator.destroy(slab);
            self.mat4_slabs.append(self.allocator, slab) catch return error.OutOfMemory;
        }
        self.mat4_slabs.items[slab_idx][slot_idx] = m;
        self.mat4_len = id + 1;
        return @intCast(id);
    }

    pub fn loadMat4(self: *VecStore, id: u64) RuntimeError!Mat4f {
        self.mu.lock();
        defer self.mu.unlock();
        if (id >= self.mat4_len) return error.InvalidHandle;
        const idx: usize = @intCast(id);
        return self.mat4_slabs.items[idx / MAT4_SLAB_LEN][idx % MAT4_SLAB_LEN];
    }
};

// ============================================================================
// Shared TsfgVal Dispatcher (called identically by Zig VM and C-ABI / AOT)
// ============================================================================
fn valToF32(v: TsfgVal) RuntimeError!f32 {
    return switch (v.tag) {
        values.TAG_F32 => canonF32(v.asF32()),
        values.TAG_F64 => canonF32(@floatCast(v.asF64())),
        values.TAG_I32 => @floatFromInt(v.asI32()),
        values.TAG_U32 => @floatFromInt(v.asU32()),
        values.TAG_I64 => @floatFromInt(v.asI64()),
        values.TAG_U64 => @floatFromInt(v.payload),
        else => error.InvalidHandle,
    };
}

fn requireArg(args: []const TsfgVal, idx: usize) RuntimeError!TsfgVal {
    if (idx >= args.len) return error.InvalidHandle;
    return args[idx];
}

pub fn evalVecOp(store: *VecStore, op_code: u32, args: []const TsfgVal) RuntimeError!TsfgVal {
    const base_op: u8 = @truncate(op_code & 0xFF);
    const kind: u8 = @truncate((op_code >> 8) & 0xFF);
    switch (base_op) {
        VEC_OP_VEC2F => {
            const v = makeVec2f(try valToF32(try requireArg(args, 0)), try valToF32(try requireArg(args, 1)));
            return .{ .tag = values.TAG_VEC2F, .payload = packVec2f(v) };
        },
        VEC_OP_VEC3F => {
            const v = makeVec3f(
                try valToF32(try requireArg(args, 0)),
                try valToF32(try requireArg(args, 1)),
                try valToF32(try requireArg(args, 2)),
            );
            return .{ .tag = values.TAG_VEC3F, .payload = try store.storeVec3(v) };
        },
        VEC_OP_VEC4F => {
            const v = makeVec4f(
                try valToF32(try requireArg(args, 0)),
                try valToF32(try requireArg(args, 1)),
                try valToF32(try requireArg(args, 2)),
                try valToF32(try requireArg(args, 3)),
            );
            return .{ .tag = values.TAG_VEC4F, .payload = try store.storeVec4(v) };
        },
        VEC_OP_QUATF_IDENTITY => {
            return .{ .tag = values.TAG_QUATF, .payload = try store.storeQuat(quatfIdentity()) };
        },
        VEC_OP_QUATF_FROM_AXIS_ANGLE => {
            const a0 = try requireArg(args, 0);
            if (a0.tag != values.TAG_VEC3F) return error.InvalidHandle;
            const q = quatfFromAxisAngle(try store.loadVec3(a0.payload), try valToF32(try requireArg(args, 1)));
            return .{ .tag = values.TAG_QUATF, .payload = try store.storeQuat(q) };
        },
        VEC_OP_MAT4F_IDENTITY => {
            return .{ .tag = values.TAG_MAT4F, .payload = try store.storeMat4(mat4fIdentity()) };
        },
        VEC_OP_MAT4F_PERSPECTIVE => {
            const m = mat4fPerspective(
                try valToF32(try requireArg(args, 0)),
                try valToF32(try requireArg(args, 1)),
                try valToF32(try requireArg(args, 2)),
                try valToF32(try requireArg(args, 3)),
            );
            return .{ .tag = values.TAG_MAT4F, .payload = try store.storeMat4(m) };
        },
        VEC_OP_MAT4F_TRS => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            const a2 = try requireArg(args, 2);
            if (a0.tag != values.TAG_VEC3F or a1.tag != values.TAG_QUATF or a2.tag != values.TAG_VEC3F) {
                return error.InvalidHandle;
            }
            const m = mat4fTRS(try store.loadVec3(a0.payload), try store.loadQuat(a1.payload), try store.loadVec3(a2.payload));
            return .{ .tag = values.TAG_MAT4F, .payload = try store.storeMat4(m) };
        },
        VEC_OP_ADD, VEC_OP_SUB, VEC_OP_MUL => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            return switch (kind) {
                VEC_KIND_VEC2F => blk: {
                    if (a0.tag != values.TAG_VEC2F or a1.tag != values.TAG_VEC2F) return error.InvalidHandle;
                    const va = unpackVec2f(a0.payload);
                    const vb = unpackVec2f(a1.payload);
                    const vr = switch (base_op) {
                        VEC_OP_ADD => vec2Add(va, vb),
                        VEC_OP_SUB => vec2Sub(va, vb),
                        else => vec2Mul(va, vb),
                    };
                    break :blk .{ .tag = values.TAG_VEC2F, .payload = packVec2f(vr) };
                },
                VEC_KIND_VEC3F => blk: {
                    if (a0.tag != values.TAG_VEC3F or a1.tag != values.TAG_VEC3F) return error.InvalidHandle;
                    const va = try store.loadVec3(a0.payload);
                    const vb = try store.loadVec3(a1.payload);
                    const vr = switch (base_op) {
                        VEC_OP_ADD => vec3Add(va, vb),
                        VEC_OP_SUB => vec3Sub(va, vb),
                        else => vec3Mul(va, vb),
                    };
                    break :blk .{ .tag = values.TAG_VEC3F, .payload = try store.storeVec3(vr) };
                },
                VEC_KIND_VEC4F => blk: {
                    if (a0.tag != values.TAG_VEC4F or a1.tag != values.TAG_VEC4F) return error.InvalidHandle;
                    const va = try store.loadVec4(a0.payload);
                    const vb = try store.loadVec4(a1.payload);
                    const vr = switch (base_op) {
                        VEC_OP_ADD => vec4Add(va, vb),
                        VEC_OP_SUB => vec4Sub(va, vb),
                        else => vec4Mul(va, vb),
                    };
                    break :blk .{ .tag = values.TAG_VEC4F, .payload = try store.storeVec4(vr) };
                },
                else => error.InvalidHandle,
            };
        },
        VEC_OP_SCALE => {
            const a0 = try requireArg(args, 0);
            const s = try valToF32(try requireArg(args, 1));
            return switch (kind) {
                VEC_KIND_VEC2F => blk: {
                    if (a0.tag != values.TAG_VEC2F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC2F, .payload = packVec2f(vec2Scale(unpackVec2f(a0.payload), s)) };
                },
                VEC_KIND_VEC3F => blk: {
                    if (a0.tag != values.TAG_VEC3F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC3F, .payload = try store.storeVec3(vec3Scale(try store.loadVec3(a0.payload), s)) };
                },
                VEC_KIND_VEC4F => blk: {
                    if (a0.tag != values.TAG_VEC4F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC4F, .payload = try store.storeVec4(vec4Scale(try store.loadVec4(a0.payload), s)) };
                },
                else => error.InvalidHandle,
            };
        },
        VEC_OP_DOT => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            const r: f32 = switch (kind) {
                VEC_KIND_VEC2F => blk: {
                    if (a0.tag != values.TAG_VEC2F or a1.tag != values.TAG_VEC2F) return error.InvalidHandle;
                    break :blk vec2Dot(unpackVec2f(a0.payload), unpackVec2f(a1.payload));
                },
                VEC_KIND_VEC3F => blk: {
                    if (a0.tag != values.TAG_VEC3F or a1.tag != values.TAG_VEC3F) return error.InvalidHandle;
                    break :blk vec3Dot(try store.loadVec3(a0.payload), try store.loadVec3(a1.payload));
                },
                VEC_KIND_VEC4F => blk: {
                    if (a0.tag != values.TAG_VEC4F or a1.tag != values.TAG_VEC4F) return error.InvalidHandle;
                    break :blk vec4Dot(try store.loadVec4(a0.payload), try store.loadVec4(a1.payload));
                },
                else => return error.InvalidHandle,
            };
            return TsfgVal.fromF32Bits(canonF32Bits(r));
        },
        VEC_OP_CROSS => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            if (a0.tag != values.TAG_VEC3F or a1.tag != values.TAG_VEC3F) return error.InvalidHandle;
            return .{ .tag = values.TAG_VEC3F, .payload = try store.storeVec3(vec3Cross(try store.loadVec3(a0.payload), try store.loadVec3(a1.payload))) };
        },
        VEC_OP_LENGTH, VEC_OP_LENGTH_SQ => {
            const a0 = try requireArg(args, 0);
            const is_sq = (base_op == VEC_OP_LENGTH_SQ);
            const r: f32 = switch (kind) {
                VEC_KIND_VEC2F => blk: {
                    if (a0.tag != values.TAG_VEC2F) return error.InvalidHandle;
                    const v = unpackVec2f(a0.payload);
                    break :blk if (is_sq) vec2LengthSq(v) else vec2Length(v);
                },
                VEC_KIND_VEC3F => blk: {
                    if (a0.tag != values.TAG_VEC3F) return error.InvalidHandle;
                    const v = try store.loadVec3(a0.payload);
                    break :blk if (is_sq) vec3LengthSq(v) else vec3Length(v);
                },
                VEC_KIND_VEC4F => blk: {
                    if (a0.tag != values.TAG_VEC4F) return error.InvalidHandle;
                    const v = try store.loadVec4(a0.payload);
                    break :blk if (is_sq) vec4LengthSq(v) else vec4Length(v);
                },
                else => return error.InvalidHandle,
            };
            return TsfgVal.fromF32Bits(canonF32Bits(r));
        },
        VEC_OP_NORMALIZE => {
            const a0 = try requireArg(args, 0);
            return switch (kind) {
                VEC_KIND_VEC2F => blk: {
                    if (a0.tag != values.TAG_VEC2F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC2F, .payload = packVec2f(vec2Normalize(unpackVec2f(a0.payload))) };
                },
                VEC_KIND_VEC3F => blk: {
                    if (a0.tag != values.TAG_VEC3F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC3F, .payload = try store.storeVec3(vec3Normalize(try store.loadVec3(a0.payload))) };
                },
                VEC_KIND_VEC4F => blk: {
                    if (a0.tag != values.TAG_VEC4F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC4F, .payload = try store.storeVec4(vec4Normalize(try store.loadVec4(a0.payload))) };
                },
                else => error.InvalidHandle,
            };
        },
        VEC_OP_LERP => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            const t = try valToF32(try requireArg(args, 2));
            return switch (kind) {
                VEC_KIND_VEC2F => blk: {
                    if (a0.tag != values.TAG_VEC2F or a1.tag != values.TAG_VEC2F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC2F, .payload = packVec2f(vec2Lerp(unpackVec2f(a0.payload), unpackVec2f(a1.payload), t)) };
                },
                VEC_KIND_VEC3F => blk: {
                    if (a0.tag != values.TAG_VEC3F or a1.tag != values.TAG_VEC3F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC3F, .payload = try store.storeVec3(vec3Lerp(try store.loadVec3(a0.payload), try store.loadVec3(a1.payload), t)) };
                },
                VEC_KIND_VEC4F => blk: {
                    if (a0.tag != values.TAG_VEC4F or a1.tag != values.TAG_VEC4F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC4F, .payload = try store.storeVec4(vec4Lerp(try store.loadVec4(a0.payload), try store.loadVec4(a1.payload), t)) };
                },
                else => error.InvalidHandle,
            };
        },
        VEC_OP_CLAMP => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            const a2 = try requireArg(args, 2);
            return switch (kind) {
                VEC_KIND_VEC2F => blk: {
                    if (a0.tag != values.TAG_VEC2F or a1.tag != values.TAG_VEC2F or a2.tag != values.TAG_VEC2F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC2F, .payload = packVec2f(vec2Clamp(unpackVec2f(a0.payload), unpackVec2f(a1.payload), unpackVec2f(a2.payload))) };
                },
                VEC_KIND_VEC3F => blk: {
                    if (a0.tag != values.TAG_VEC3F or a1.tag != values.TAG_VEC3F or a2.tag != values.TAG_VEC3F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC3F, .payload = try store.storeVec3(vec3Clamp(try store.loadVec3(a0.payload), try store.loadVec3(a1.payload), try store.loadVec3(a2.payload))) };
                },
                VEC_KIND_VEC4F => blk: {
                    if (a0.tag != values.TAG_VEC4F or a1.tag != values.TAG_VEC4F or a2.tag != values.TAG_VEC4F) return error.InvalidHandle;
                    break :blk .{ .tag = values.TAG_VEC4F, .payload = try store.storeVec4(vec4Clamp(try store.loadVec4(a0.payload), try store.loadVec4(a1.payload), try store.loadVec4(a2.payload))) };
                },
                else => error.InvalidHandle,
            };
        },
        VEC_OP_QUAT_MUL => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            if (a0.tag != values.TAG_QUATF or a1.tag != values.TAG_QUATF) return error.InvalidHandle;
            return .{ .tag = values.TAG_QUATF, .payload = try store.storeQuat(quatMul(try store.loadQuat(a0.payload), try store.loadQuat(a1.payload))) };
        },
        VEC_OP_QUAT_SLERP => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            const t = try valToF32(try requireArg(args, 2));
            if (a0.tag != values.TAG_QUATF or a1.tag != values.TAG_QUATF) return error.InvalidHandle;
            return .{ .tag = values.TAG_QUATF, .payload = try store.storeQuat(quatSlerp(try store.loadQuat(a0.payload), try store.loadQuat(a1.payload), t)) };
        },
        VEC_OP_QUAT_ROTATE_VEC3 => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            if (a0.tag != values.TAG_QUATF or a1.tag != values.TAG_VEC3F) return error.InvalidHandle;
            return .{ .tag = values.TAG_VEC3F, .payload = try store.storeVec3(quatRotateVec3(try store.loadQuat(a0.payload), try store.loadVec3(a1.payload))) };
        },
        VEC_OP_MAT4_MUL => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            if (a0.tag != values.TAG_MAT4F or a1.tag != values.TAG_MAT4F) return error.InvalidHandle;
            return .{ .tag = values.TAG_MAT4F, .payload = try store.storeMat4(mat4Mul(try store.loadMat4(a0.payload), try store.loadMat4(a1.payload))) };
        },
        VEC_OP_MAT4_TRANSPOSE => {
            const a0 = try requireArg(args, 0);
            if (a0.tag != values.TAG_MAT4F) return error.InvalidHandle;
            return .{ .tag = values.TAG_MAT4F, .payload = try store.storeMat4(mat4Transpose(try store.loadMat4(a0.payload))) };
        },
        VEC_OP_MAT4_TRANSFORM_VEC4 => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            if (a0.tag != values.TAG_MAT4F or a1.tag != values.TAG_VEC4F) return error.InvalidHandle;
            return .{ .tag = values.TAG_VEC4F, .payload = try store.storeVec4(mat4TransformVec4(try store.loadMat4(a0.payload), try store.loadVec4(a1.payload))) };
        },
        else => return error.InvalidHandle,
    }
}

pub fn evalVecFieldGet(store: *VecStore, vec_kind: u32, field_idx: u32, val: TsfgVal) RuntimeError!TsfgVal {
    return switch (vec_kind) {
        VEC_KIND_VEC2F => blk: {
            if (val.tag != values.TAG_VEC2F) return error.InvalidHandle;
            const v = unpackVec2f(val.payload);
            const f: f32 = switch (field_idx) {
                0 => v.x,
                1 => v.y,
                else => return error.InvalidSlot,
            };
            break :blk TsfgVal.fromF32Bits(canonF32Bits(f));
        },
        VEC_KIND_VEC3F => blk: {
            if (val.tag != values.TAG_VEC3F) return error.InvalidHandle;
            const v = try store.loadVec3(val.payload);
            const f: f32 = switch (field_idx) {
                0 => v.x,
                1 => v.y,
                2 => v.z,
                else => return error.InvalidSlot,
            };
            break :blk TsfgVal.fromF32Bits(canonF32Bits(f));
        },
        VEC_KIND_VEC4F => blk: {
            if (val.tag != values.TAG_VEC4F) return error.InvalidHandle;
            const v = try store.loadVec4(val.payload);
            const f: f32 = switch (field_idx) {
                0 => v.x,
                1 => v.y,
                2 => v.z,
                3 => v.w,
                else => return error.InvalidSlot,
            };
            break :blk TsfgVal.fromF32Bits(canonF32Bits(f));
        },
        VEC_KIND_QUATF => blk: {
            if (val.tag != values.TAG_QUATF) return error.InvalidHandle;
            const q = try store.loadQuat(val.payload);
            const f: f32 = switch (field_idx) {
                0 => q.x,
                1 => q.y,
                2 => q.z,
                3 => q.w,
                else => return error.InvalidSlot,
            };
            break :blk TsfgVal.fromF32Bits(canonF32Bits(f));
        },
        VEC_KIND_MAT4F => blk: {
            if (val.tag != values.TAG_MAT4F) return error.InvalidHandle;
            const m = try store.loadMat4(val.payload);
            const col: Vec4f = switch (field_idx) {
                0 => m.c0,
                1 => m.c1,
                2 => m.c2,
                3 => m.c3,
                else => return error.InvalidSlot,
            };
            break :blk .{ .tag = values.TAG_VEC4F, .payload = try store.storeVec4(col) };
        },
        else => error.InvalidHandle,
    };
}
