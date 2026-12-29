// SPDX-License-Identifier: MIT
// Value-plane SIMD game math primitives (Vec2f, Vec3f, Vec4f, Quatf, Mat4f).
// Single source of truth shared between Zig VM and LLVM AOT with strict IEEE-754
// left-to-right parenthesized reductions and zero implicit FMA.

const std = @import("std");
const values = @import("values.zig");
const numeric_ops = @import("numeric-ops.zig");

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
pub const VEC_OP_DIV: u8 = 25;
pub const VEC_OP_MIN: u8 = 26;
pub const VEC_OP_MAX: u8 = 27;
pub const VEC_OP_QUAT_NORMALIZE: u8 = 28;
pub const VEC_OP_QUAT_LERP: u8 = 29;
pub const VEC_OP_MAT4_TRANSFORM_POINT3: u8 = 30;

pub inline fn isWideVecOp(base_op: u8, kind: u8) bool {
    return switch (base_op) {
        VEC_OP_VEC2F => false,
        VEC_OP_VEC3F,
        VEC_OP_VEC4F,
        VEC_OP_QUATF_IDENTITY,
        VEC_OP_QUATF_FROM_AXIS_ANGLE,
        VEC_OP_MAT4F_IDENTITY,
        VEC_OP_MAT4F_PERSPECTIVE,
        VEC_OP_MAT4F_TRS,
        VEC_OP_CROSS,
        VEC_OP_QUAT_MUL,
        VEC_OP_QUAT_SLERP,
        VEC_OP_QUAT_ROTATE_VEC3,
        VEC_OP_QUAT_NORMALIZE,
        VEC_OP_QUAT_LERP,
        VEC_OP_MAT4_MUL,
        VEC_OP_MAT4_TRANSPOSE,
        VEC_OP_MAT4_TRANSFORM_VEC4,
        VEC_OP_MAT4_TRANSFORM_POINT3,
        => true,
        VEC_OP_ADD,
        VEC_OP_SUB,
        VEC_OP_MUL,
        VEC_OP_DIV,
        VEC_OP_MIN,
        VEC_OP_MAX,
        VEC_OP_SCALE,
        VEC_OP_DOT,
        VEC_OP_LENGTH,
        VEC_OP_LENGTH_SQ,
        VEC_OP_NORMALIZE,
        VEC_OP_LERP,
        VEC_OP_CLAMP,
        => kind >= VEC_KIND_VEC3F and kind <= VEC_KIND_MAT4F,
        else => false,
    };
}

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
    return numeric_ops.detSqrtF32(a);
}

inline fn f32Sin(a: f32) f32 {
    @setFloatMode(.strict);
    return numeric_ops.detSinF32(a);
}

inline fn f32Cos(a: f32) f32 {
    @setFloatMode(.strict);
    return numeric_ops.detCosF32(a);
}

inline fn f32Tan(a: f32) f32 {
    @setFloatMode(.strict);
    return numeric_ops.detTanF32(a);
}

inline fn f32Acos(a: f32) f32 {
    @setFloatMode(.strict);
    return numeric_ops.detAcosF32(a);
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

inline fn f32Min(a: f32, b: f32) f32 {
    @setFloatMode(.strict);
    if (std.math.isNan(a) or std.math.isNan(b)) return @bitCast(values.CANON_NAN_F32_BITS);
    return if (a < b) a else b;
}

inline fn f32Max(a: f32, b: f32) f32 {
    @setFloatMode(.strict);
    if (std.math.isNan(a) or std.math.isNan(b)) return @bitCast(values.CANON_NAN_F32_BITS);
    return if (a > b) a else b;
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
pub fn vec2Div(a: Vec2f, b: Vec2f) Vec2f {
    return .{ .x = f32Div(a.x, b.x), .y = f32Div(a.y, b.y) };
}
pub fn vec2Min(a: Vec2f, b: Vec2f) Vec2f {
    return .{ .x = f32Min(a.x, b.x), .y = f32Min(a.y, b.y) };
}
pub fn vec2Max(a: Vec2f, b: Vec2f) Vec2f {
    return .{ .x = f32Max(a.x, b.x), .y = f32Max(a.y, b.y) };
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
pub fn vec3Div(a: Vec3f, b: Vec3f) Vec3f {
    return .{ .x = f32Div(a.x, b.x), .y = f32Div(a.y, b.y), .z = f32Div(a.z, b.z) };
}
pub fn vec3Min(a: Vec3f, b: Vec3f) Vec3f {
    return .{ .x = f32Min(a.x, b.x), .y = f32Min(a.y, b.y), .z = f32Min(a.z, b.z) };
}
pub fn vec3Max(a: Vec3f, b: Vec3f) Vec3f {
    return .{ .x = f32Max(a.x, b.x), .y = f32Max(a.y, b.y), .z = f32Max(a.z, b.z) };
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
pub fn vec4Div(a: Vec4f, b: Vec4f) Vec4f {
    return .{ .x = f32Div(a.x, b.x), .y = f32Div(a.y, b.y), .z = f32Div(a.z, b.z), .w = f32Div(a.w, b.w) };
}
pub fn vec4Min(a: Vec4f, b: Vec4f) Vec4f {
    return .{ .x = f32Min(a.x, b.x), .y = f32Min(a.y, b.y), .z = f32Min(a.z, b.z), .w = f32Min(a.w, b.w) };
}
pub fn vec4Max(a: Vec4f, b: Vec4f) Vec4f {
    return .{ .x = f32Max(a.x, b.x), .y = f32Max(a.y, b.y), .z = f32Max(a.z, b.z), .w = f32Max(a.w, b.w) };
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

pub fn quatNormalize(q: Quatf) Quatf {
    @setFloatMode(.strict);
    const lsq = vec4Dot(.{ .x = q.x, .y = q.y, .z = q.z, .w = q.w }, .{ .x = q.x, .y = q.y, .z = q.z, .w = q.w });
    if (std.math.isNan(lsq)) {
        const nan: f32 = @bitCast(values.CANON_NAN_F32_BITS);
        return .{ .x = nan, .y = nan, .z = nan, .w = nan };
    }
    if (lsq == 0.0) return quatfIdentity();
    const len = f32Sqrt(lsq);
    return .{ .x = f32Div(q.x, len), .y = f32Div(q.y, len), .z = f32Div(q.z, len), .w = f32Div(q.w, len) };
}

pub fn quatLerp(a: Quatf, b_in: Quatf, t: f32) Quatf {
    @setFloatMode(.strict);
    const dot = vec4Dot(.{ .x = a.x, .y = a.y, .z = a.z, .w = a.w }, .{ .x = b_in.x, .y = b_in.y, .z = b_in.z, .w = b_in.w });
    if (std.math.isNan(dot) or std.math.isNan(t)) {
        const nan: f32 = @bitCast(values.CANON_NAN_F32_BITS);
        return .{ .x = nan, .y = nan, .z = nan, .w = nan };
    }
    const b = if (dot < 0.0)
        Vec4f{ .x = f32Neg(b_in.x), .y = f32Neg(b_in.y), .z = f32Neg(b_in.z), .w = f32Neg(b_in.w) }
    else
        Vec4f{ .x = b_in.x, .y = b_in.y, .z = b_in.z, .w = b_in.w };
    const v = vec4Lerp(.{ .x = a.x, .y = a.y, .z = a.z, .w = a.w }, b, t);
    return quatNormalize(.{ .x = v.x, .y = v.y, .z = v.z, .w = v.w });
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

pub fn mat4TransformPoint3(m: Mat4f, p: Vec3f) Vec3f {
    const r = mat4TransformVec4(m, .{ .x = p.x, .y = p.y, .z = p.z, .w = 1.0 });
    return .{ .x = r.x, .y = r.y, .z = r.z, ._pad = 0.0 };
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
const VEC4_MARK_WORDS: usize = VEC4_SLAB_LEN / 64;
const MAT4_MARK_WORDS: usize = MAT4_SLAB_LEN / 64;
const Vec4Slab = [VEC4_SLAB_LEN]Vec4f;
const Mat4Slab = [MAT4_SLAB_LEN]Mat4f;
const Vec4BitSlab = [VEC4_MARK_WORDS]u64;
const Mat4BitSlab = [MAT4_MARK_WORDS]u64;

pub const VecStoreWatermark = struct {
    vec4_len: usize = 0,
    mat4_len: usize = 0,
};

pub const VecStore = struct {
    allocator: std.mem.Allocator,
    mu: SpinMutex = .{},
    vec4_slabs: std.ArrayList(*Vec4Slab) = .empty,
    vec4_marks: std.ArrayList(*Vec4BitSlab) = .empty,
    vec4_free_bits: std.ArrayList(*Vec4BitSlab) = .empty,
    vec4_pinned_bits: std.ArrayList(*Vec4BitSlab) = .empty,
    free_vec4_ids: std.ArrayList(u32) = .empty,
    vec4_len: usize = 0,
    pinned_vec4_len: usize = 0,
    mat4_slabs: std.ArrayList(*Mat4Slab) = .empty,
    mat4_marks: std.ArrayList(*Mat4BitSlab) = .empty,
    mat4_free_bits: std.ArrayList(*Mat4BitSlab) = .empty,
    mat4_pinned_bits: std.ArrayList(*Mat4BitSlab) = .empty,
    free_mat4_ids: std.ArrayList(u32) = .empty,
    mat4_len: usize = 0,
    pinned_mat4_len: usize = 0,
    gc_marking: bool = false,
    alloc_count: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) VecStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *VecStore) void {
        for (self.vec4_slabs.items) |slab| self.allocator.destroy(slab);
        self.vec4_slabs.deinit(self.allocator);
        for (self.vec4_marks.items) |slab| self.allocator.destroy(slab);
        self.vec4_marks.deinit(self.allocator);
        for (self.vec4_free_bits.items) |slab| self.allocator.destroy(slab);
        self.vec4_free_bits.deinit(self.allocator);
        for (self.vec4_pinned_bits.items) |slab| self.allocator.destroy(slab);
        self.vec4_pinned_bits.deinit(self.allocator);
        self.free_vec4_ids.deinit(self.allocator);
        for (self.mat4_slabs.items) |slab| self.allocator.destroy(slab);
        self.mat4_slabs.deinit(self.allocator);
        for (self.mat4_marks.items) |slab| self.allocator.destroy(slab);
        self.mat4_marks.deinit(self.allocator);
        for (self.mat4_free_bits.items) |slab| self.allocator.destroy(slab);
        self.mat4_free_bits.deinit(self.allocator);
        for (self.mat4_pinned_bits.items) |slab| self.allocator.destroy(slab);
        self.mat4_pinned_bits.deinit(self.allocator);
        self.free_mat4_ids.deinit(self.allocator);
    }

    inline fn slabsForLen(len: usize, comptime slab_len: usize) usize {
        return if (len == 0) 0 else ((len - 1) / slab_len) + 1;
    }

    fn ensureBitSlabs(
        allocator: std.mem.Allocator,
        comptime BitSlab: type,
        list: *std.ArrayList(*BitSlab),
        needed: usize,
    ) bool {
        while (list.items.len < needed) {
            const slab = allocator.create(BitSlab) catch return false;
            slab.* = @splat(0);
            list.append(allocator, slab) catch {
                allocator.destroy(slab);
                return false;
            };
        }
        return true;
    }

    fn trimTailSlabs(
        allocator: std.mem.Allocator,
        comptime Slab: type,
        list: *std.ArrayList(*Slab),
        keep: usize,
    ) void {
        while (list.items.len > keep) {
            if (list.pop()) |slab| allocator.destroy(slab);
        }
    }

    fn clearBitsFrom(
        comptime BitSlab: type,
        comptime slab_len: usize,
        list: *std.ArrayList(*BitSlab),
        start_id: usize,
    ) void {
        if (list.items.len == 0) return;
        const slab_idx = start_id / slab_len;
        if (slab_idx >= list.items.len) return;
        const slot_in_slab = start_id % slab_len;
        const word_idx = slot_in_slab / 64;
        const bit_idx: u6 = @intCast(slot_in_slab % 64);
        if (bit_idx != 0) {
            const keep_mask: u64 = (@as(u64, 1) << bit_idx) - 1;
            list.items[slab_idx][word_idx] &= keep_mask;
            for (word_idx + 1..list.items[slab_idx].len) |wi| list.items[slab_idx][wi] = 0;
        } else {
            for (word_idx..list.items[slab_idx].len) |wi| list.items[slab_idx][wi] = 0;
        }
        for (slab_idx + 1..list.items.len) |si| list.items[si].* = @splat(0);
    }

    fn filterFreeIdsBelow(list: *std.ArrayList(u32), limit: usize) void {
        if (limit == 0) {
            list.clearRetainingCapacity();
            return;
        }
        var w: usize = 0;
        for (list.items) |id| {
            if (id < limit) {
                list.items[w] = id;
                w += 1;
            }
        }
        list.shrinkRetainingCapacity(w);
    }

    pub fn mark(self: *VecStore) VecStoreWatermark {
        self.mu.lock();
        defer self.mu.unlock();
        return .{ .vec4_len = self.vec4_len, .mat4_len = self.mat4_len };
    }

    pub fn rewind(self: *VecStore, wm: VecStoreWatermark) void {
        self.mu.lock();
        defer self.mu.unlock();
        const floor_v4 = @max(wm.vec4_len, self.pinned_vec4_len);
        const floor_m4 = @max(wm.mat4_len, self.pinned_mat4_len);
        if (floor_v4 <= self.vec4_len) self.vec4_len = floor_v4;
        if (floor_m4 <= self.mat4_len) self.mat4_len = floor_m4;
    }

    pub fn pinnedWatermarks(self: *VecStore) VecStoreWatermark {
        self.mu.lock();
        defer self.mu.unlock();
        return .{ .vec4_len = self.pinned_vec4_len, .mat4_len = self.pinned_mat4_len };
    }

    /// Reclaims pinned high-water marks down to the live slot bounds proven by GC/frame scan,
    /// shrinks active lengths to match, and frees completely unused trailing slabs.
    pub fn reclaimPinned(self: *VecStore, max_live_vec4_len: usize, max_live_mat4_len: usize) void {
        self.mu.lock();
        defer self.mu.unlock();
        const new_v4 = @min(max_live_vec4_len, self.vec4_len);
        self.pinned_vec4_len = @min(self.pinned_vec4_len, new_v4);
        self.vec4_len = new_v4;
        filterFreeIdsBelow(&self.free_vec4_ids, self.pinned_vec4_len);
        clearBitsFrom(Vec4BitSlab, VEC4_SLAB_LEN, &self.vec4_free_bits, self.pinned_vec4_len);
        clearBitsFrom(Vec4BitSlab, VEC4_SLAB_LEN, &self.vec4_pinned_bits, self.pinned_vec4_len);
        const keep_v4_slabs = slabsForLen(new_v4, VEC4_SLAB_LEN);
        trimTailSlabs(self.allocator, Vec4Slab, &self.vec4_slabs, keep_v4_slabs);
        trimTailSlabs(self.allocator, Vec4BitSlab, &self.vec4_marks, keep_v4_slabs);
        trimTailSlabs(self.allocator, Vec4BitSlab, &self.vec4_free_bits, keep_v4_slabs);
        trimTailSlabs(self.allocator, Vec4BitSlab, &self.vec4_pinned_bits, keep_v4_slabs);

        const new_m4 = @min(max_live_mat4_len, self.mat4_len);
        self.pinned_mat4_len = @min(self.pinned_mat4_len, new_m4);
        self.mat4_len = new_m4;
        filterFreeIdsBelow(&self.free_mat4_ids, self.pinned_mat4_len);
        clearBitsFrom(Mat4BitSlab, MAT4_SLAB_LEN, &self.mat4_free_bits, self.pinned_mat4_len);
        clearBitsFrom(Mat4BitSlab, MAT4_SLAB_LEN, &self.mat4_pinned_bits, self.pinned_mat4_len);
        const keep_m4_slabs = slabsForLen(new_m4, MAT4_SLAB_LEN);
        trimTailSlabs(self.allocator, Mat4Slab, &self.mat4_slabs, keep_m4_slabs);
        trimTailSlabs(self.allocator, Mat4BitSlab, &self.mat4_marks, keep_m4_slabs);
        trimTailSlabs(self.allocator, Mat4BitSlab, &self.mat4_free_bits, keep_m4_slabs);
        trimTailSlabs(self.allocator, Mat4BitSlab, &self.mat4_pinned_bits, keep_m4_slabs);
    }

    /// Starts a Major-GC mark cycle for pinned/escaped `VecStore` slots.
    /// Zero-cost no-op returning `false` when no pinned slots exist.
    pub fn beginGcMark(self: *VecStore) bool {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.pinned_vec4_len == 0 and self.pinned_mat4_len == 0) {
            self.gc_marking = false;
            return false;
        }
        const need_v4_slabs = slabsForLen(self.pinned_vec4_len, VEC4_SLAB_LEN);
        const need_m4_slabs = slabsForLen(self.pinned_mat4_len, MAT4_SLAB_LEN);
        if (!ensureBitSlabs(self.allocator, Vec4BitSlab, &self.vec4_marks, need_v4_slabs) or
            !ensureBitSlabs(self.allocator, Mat4BitSlab, &self.mat4_marks, need_m4_slabs) or
            !ensureBitSlabs(self.allocator, Vec4BitSlab, &self.vec4_free_bits, need_v4_slabs) or
            !ensureBitSlabs(self.allocator, Mat4BitSlab, &self.mat4_free_bits, need_m4_slabs) or
            !ensureBitSlabs(self.allocator, Vec4BitSlab, &self.vec4_pinned_bits, need_v4_slabs) or
            !ensureBitSlabs(self.allocator, Mat4BitSlab, &self.mat4_pinned_bits, need_m4_slabs))
        {
            self.gc_marking = false;
            return false;
        }
        for (self.vec4_marks.items[0..need_v4_slabs]) |m| m.* = @splat(0);
        for (self.mat4_marks.items[0..need_m4_slabs]) |m| m.* = @splat(0);
        self.gc_marking = true;
        return true;
    }

    pub fn markVec4(self: *VecStore, id: u64) void {
        if ((id & (@as(u64, 1) << 63)) != 0) return;
        self.mu.lock();
        defer self.mu.unlock();
        if (!self.gc_marking or id >= self.pinned_vec4_len) return;
        const idx: usize = @intCast(id);
        const slab_idx = idx / VEC4_SLAB_LEN;
        if (slab_idx >= self.vec4_marks.items.len) return;
        const slot = idx % VEC4_SLAB_LEN;
        self.vec4_marks.items[slab_idx][slot / 64] |= (@as(u64, 1) << @intCast(slot % 64));
    }

    pub fn markMat4(self: *VecStore, id: u64) void {
        if ((id & (@as(u64, 1) << 63)) != 0) return;
        self.mu.lock();
        defer self.mu.unlock();
        if (!self.gc_marking or id >= self.pinned_mat4_len) return;
        const idx: usize = @intCast(id);
        const slab_idx = idx / MAT4_SLAB_LEN;
        if (slab_idx >= self.mat4_marks.items.len) return;
        const slot = idx % MAT4_SLAB_LEN;
        self.mat4_marks.items[slab_idx][slot / 64] |= (@as(u64, 1) << @intCast(slot % 64));
    }

    pub fn markVal(self: *VecStore, tag: u16, payload: u64) void {
        if ((payload & (@as(u64, 1) << 63)) != 0) return;
        switch (tag) {
            values.TAG_VEC3F, values.TAG_VEC4F, values.TAG_QUATF => self.markVec4(payload),
            values.TAG_MAT4F => self.markMat4(payload),
            else => {},
        }
    }

    fn sweepPool(
        self: *VecStore,
        comptime Slab: type,
        comptime BitSlab: type,
        comptime slab_len: usize,
        slabs: *std.ArrayList(*Slab),
        marks: *std.ArrayList(*BitSlab),
        free_bits: *std.ArrayList(*BitSlab),
        pinned_bits: *std.ArrayList(*BitSlab),
        free_ids: *std.ArrayList(u32),
        len: *usize,
        pinned_len: *usize,
    ) void {
        const old_pinned = pinned_len.*;
        if (old_pinned == 0) return;
        const need_slabs = slabsForLen(old_pinned, slab_len);
        if (marks.items.len < need_slabs or free_bits.items.len < need_slabs or pinned_bits.items.len < need_slabs) return;

        var new_pinned = old_pinned;
        while (new_pinned > 0) {
            const idx = new_pinned - 1;
            const slot = idx % slab_len;
            const word_idx = slot / 64;
            const mask = @as(u64, 1) << @intCast(slot % 64);
            const si = idx / slab_len;
            const is_marked = (marks.items[si][word_idx] & mask) != 0;
            const is_pinned = (pinned_bits.items[si][word_idx] & mask) != 0;
            const is_free = (free_bits.items[si][word_idx] & mask) != 0;
            if (is_marked or (!is_pinned and !is_free)) break;
            new_pinned = idx;
        }

        const can_shrink_tail = (len.* == old_pinned);
        const sweep_limit = if (can_shrink_tail) new_pinned else old_pinned;
        if (can_shrink_tail) {
            pinned_len.* = new_pinned;
            len.* = new_pinned;
            filterFreeIdsBelow(free_ids, new_pinned);
            clearBitsFrom(BitSlab, slab_len, free_bits, new_pinned);
            clearBitsFrom(BitSlab, slab_len, pinned_bits, new_pinned);
            const keep_slabs = slabsForLen(new_pinned, slab_len);
            trimTailSlabs(self.allocator, Slab, slabs, keep_slabs);
            trimTailSlabs(self.allocator, BitSlab, marks, keep_slabs);
            trimTailSlabs(self.allocator, BitSlab, free_bits, keep_slabs);
            trimTailSlabs(self.allocator, BitSlab, pinned_bits, keep_slabs);
        }

        var id: usize = 0;
        while (id < sweep_limit) {
            const slab_idx = id / slab_len;
            const slot = id % slab_len;
            const word_idx = slot / 64;
            const rem_in_word = @min(@as(usize, 64), sweep_limit - id);
            const word_mask: u64 = if (rem_in_word == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(rem_in_word)) - 1;
            var dead_bits = pinned_bits.items[slab_idx][word_idx] & (~marks.items[slab_idx][word_idx]) & (~free_bits.items[slab_idx][word_idx]) & word_mask;
            while (dead_bits != 0) {
                const bit: usize = @ctz(dead_bits);
                dead_bits &= dead_bits - 1;
                const dead_id = id + bit;
                if (dead_id > std.math.maxInt(u32)) return;
                free_ids.append(self.allocator, @intCast(dead_id)) catch return;
                const bit_mask = @as(u64, 1) << @intCast(bit);
                free_bits.items[slab_idx][word_idx] |= bit_mask;
                pinned_bits.items[slab_idx][word_idx] &= ~bit_mask;
            }
            id += rem_in_word;
        }
    }

    /// Reclaims all unmarked pinned/escaped slots (`< pinned_*_len`), pushes reusable IDs
    /// onto `free_*_ids`, trims trailing free slots when no transient unpinned slots sit above
    /// `pinned_*_len`, and releases completely unused trailing slabs.
    pub fn sweepUnmarkedPinned(self: *VecStore) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (!self.gc_marking) return;
        self.gc_marking = false;
        if (self.pinned_vec4_len == 0 and self.pinned_mat4_len == 0) return;

        self.sweepPool(
            Vec4Slab,
            Vec4BitSlab,
            VEC4_SLAB_LEN,
            &self.vec4_slabs,
            &self.vec4_marks,
            &self.vec4_free_bits,
            &self.vec4_pinned_bits,
            &self.free_vec4_ids,
            &self.vec4_len,
            &self.pinned_vec4_len,
        );
        self.sweepPool(
            Mat4Slab,
            Mat4BitSlab,
            MAT4_SLAB_LEN,
            &self.mat4_slabs,
            &self.mat4_marks,
            &self.mat4_free_bits,
            &self.mat4_pinned_bits,
            &self.free_mat4_ids,
            &self.mat4_len,
            &self.pinned_mat4_len,
        );
    }

    /// Copies 1 slot (`Vec3f`/`Vec4f`/`Quatf`) or 4 column slots (`Mat4f`) out of `VecStore`
    /// with canonical quiet NaN (`0x7FC0_0000`).
    pub fn loadSlots(self: *VecStore, id: u64, dst: [][4]f32) RuntimeError!void {
        switch (dst.len) {
            1 => {
                const v = try self.loadVec4(id);
                dst[0] = .{ canonF32(v.x), canonF32(v.y), canonF32(v.z), canonF32(v.w) };
            },
            4 => {
                const m = try self.loadMat4(id);
                dst[0] = .{ canonF32(m.c0.x), canonF32(m.c0.y), canonF32(m.c0.z), canonF32(m.c0.w) };
                dst[1] = .{ canonF32(m.c1.x), canonF32(m.c1.y), canonF32(m.c1.z), canonF32(m.c1.w) };
                dst[2] = .{ canonF32(m.c2.x), canonF32(m.c2.y), canonF32(m.c2.z), canonF32(m.c2.w) };
                dst[3] = .{ canonF32(m.c3.x), canonF32(m.c3.y), canonF32(m.c3.z), canonF32(m.c3.w) };
            },
            else => return error.InvalidHandle,
        }
    }

    /// Stores 1 slot (`Vec3f`/`Vec4f`/`Quatf`) or 4 column slots (`Mat4f`) into `VecStore`
    /// with canonical quiet NaN (`0x7FC0_0000`).
    pub fn storeSlots(self: *VecStore, src: []const [4]f32, pin: bool) RuntimeError!u64 {
        return switch (src.len) {
            1 => self.storeVec4Inner(.{ .x = canonF32(src[0][0]), .y = canonF32(src[0][1]), .z = canonF32(src[0][2]), .w = canonF32(src[0][3]) }, pin),
            4 => self.storeMat4Inner(.{
                .c0 = .{ .x = canonF32(src[0][0]), .y = canonF32(src[0][1]), .z = canonF32(src[0][2]), .w = canonF32(src[0][3]) },
                .c1 = .{ .x = canonF32(src[1][0]), .y = canonF32(src[1][1]), .z = canonF32(src[1][2]), .w = canonF32(src[1][3]) },
                .c2 = .{ .x = canonF32(src[2][0]), .y = canonF32(src[2][1]), .z = canonF32(src[2][2]), .w = canonF32(src[2][3]) },
                .c3 = .{ .x = canonF32(src[3][0]), .y = canonF32(src[3][1]), .z = canonF32(src[3][2]), .w = canonF32(src[3][3]) },
            }, pin),
            else => error.InvalidHandle,
        };
    }

    pub fn resetAllocCount(self: *VecStore) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.alloc_count = 0;
    }

    pub fn getAllocCount(self: *VecStore) u64 {
        self.mu.lock();
        defer self.mu.unlock();
        return self.alloc_count;
    }

    pub fn storeVec4(self: *VecStore, v: Vec4f) RuntimeError!u64 {
        return self.storeVec4Inner(v, false);
    }

    pub fn storeVec4Pinned(self: *VecStore, v: Vec4f) RuntimeError!u64 {
        return self.storeVec4Inner(v, true);
    }

    fn storeVec4Inner(self: *VecStore, v: Vec4f, pin: bool) RuntimeError!u64 {
        self.mu.lock();
        defer self.mu.unlock();
        if (pin) {
            while (self.free_vec4_ids.pop()) |fid| {
                if (fid >= self.pinned_vec4_len) continue;
                const slab_idx = fid / VEC4_SLAB_LEN;
                const slot_idx = fid % VEC4_SLAB_LEN;
                if (!ensureBitSlabs(self.allocator, Vec4BitSlab, &self.vec4_pinned_bits, slab_idx + 1)) {
                    self.free_vec4_ids.append(self.allocator, fid) catch {};
                    return error.OutOfMemory;
                }
                const bit_mask = @as(u64, 1) << @intCast(slot_idx % 64);
                if (slab_idx < self.vec4_free_bits.items.len) {
                    self.vec4_free_bits.items[slab_idx][slot_idx / 64] &= ~bit_mask;
                }
                self.vec4_pinned_bits.items[slab_idx][slot_idx / 64] |= bit_mask;
                self.vec4_slabs.items[slab_idx][slot_idx] = v;
                self.alloc_count +%= 1;
                return fid;
            }
        }
        const id = self.vec4_len;
        const slab_idx = id / VEC4_SLAB_LEN;
        const slot_idx = id % VEC4_SLAB_LEN;
        if (pin) {
            if (!ensureBitSlabs(self.allocator, Vec4BitSlab, &self.vec4_pinned_bits, slab_idx + 1)) {
                return error.OutOfMemory;
            }
        }
        if (slab_idx >= self.vec4_slabs.items.len) {
            const slab = self.allocator.create(Vec4Slab) catch return error.OutOfMemory;
            errdefer self.allocator.destroy(slab);
            self.vec4_slabs.append(self.allocator, slab) catch return error.OutOfMemory;
        }
        self.vec4_slabs.items[slab_idx][slot_idx] = v;
        if (slab_idx < self.vec4_pinned_bits.items.len) {
            const bit_mask = @as(u64, 1) << @intCast(slot_idx % 64);
            if (pin) {
                self.vec4_pinned_bits.items[slab_idx][slot_idx / 64] |= bit_mask;
            } else {
                self.vec4_pinned_bits.items[slab_idx][slot_idx / 64] &= ~bit_mask;
            }
        }
        self.vec4_len = id + 1;
        if (pin and self.vec4_len > self.pinned_vec4_len) self.pinned_vec4_len = self.vec4_len;
        self.alloc_count +%= 1;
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
        return self.storeMat4Inner(m, false);
    }

    pub fn storeMat4Pinned(self: *VecStore, m: Mat4f) RuntimeError!u64 {
        return self.storeMat4Inner(m, true);
    }

    fn storeMat4Inner(self: *VecStore, m: Mat4f, pin: bool) RuntimeError!u64 {
        self.mu.lock();
        defer self.mu.unlock();
        if (pin) {
            while (self.free_mat4_ids.pop()) |fid| {
                if (fid >= self.pinned_mat4_len) continue;
                const slab_idx = fid / MAT4_SLAB_LEN;
                const slot_idx = fid % MAT4_SLAB_LEN;
                if (!ensureBitSlabs(self.allocator, Mat4BitSlab, &self.mat4_pinned_bits, slab_idx + 1)) {
                    self.free_mat4_ids.append(self.allocator, fid) catch {};
                    return error.OutOfMemory;
                }
                const bit_mask = @as(u64, 1) << @intCast(slot_idx % 64);
                if (slab_idx < self.mat4_free_bits.items.len) {
                    self.mat4_free_bits.items[slab_idx][slot_idx / 64] &= ~bit_mask;
                }
                self.mat4_pinned_bits.items[slab_idx][slot_idx / 64] |= bit_mask;
                self.mat4_slabs.items[slab_idx][slot_idx] = m;
                self.alloc_count +%= 1;
                return fid;
            }
        }
        const id = self.mat4_len;
        const slab_idx = id / MAT4_SLAB_LEN;
        const slot_idx = id % MAT4_SLAB_LEN;
        if (pin) {
            if (!ensureBitSlabs(self.allocator, Mat4BitSlab, &self.mat4_pinned_bits, slab_idx + 1)) {
                return error.OutOfMemory;
            }
        }
        if (slab_idx >= self.mat4_slabs.items.len) {
            const slab = self.allocator.create(Mat4Slab) catch return error.OutOfMemory;
            errdefer self.allocator.destroy(slab);
            self.mat4_slabs.append(self.allocator, slab) catch return error.OutOfMemory;
        }
        self.mat4_slabs.items[slab_idx][slot_idx] = m;
        if (slab_idx < self.mat4_pinned_bits.items.len) {
            const bit_mask = @as(u64, 1) << @intCast(slot_idx % 64);
            if (pin) {
                self.mat4_pinned_bits.items[slab_idx][slot_idx / 64] |= bit_mask;
            } else {
                self.mat4_pinned_bits.items[slab_idx][slot_idx / 64] &= ~bit_mask;
            }
        }
        self.mat4_len = id + 1;
        if (pin and self.mat4_len > self.pinned_mat4_len) self.pinned_mat4_len = self.mat4_len;
        self.alloc_count +%= 1;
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
        VEC_OP_ADD, VEC_OP_SUB, VEC_OP_MUL, VEC_OP_DIV, VEC_OP_MIN, VEC_OP_MAX => {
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
                        VEC_OP_MUL => vec2Mul(va, vb),
                        VEC_OP_DIV => vec2Div(va, vb),
                        VEC_OP_MIN => vec2Min(va, vb),
                        else => vec2Max(va, vb),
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
                        VEC_OP_MUL => vec3Mul(va, vb),
                        VEC_OP_DIV => vec3Div(va, vb),
                        VEC_OP_MIN => vec3Min(va, vb),
                        else => vec3Max(va, vb),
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
                        VEC_OP_MUL => vec4Mul(va, vb),
                        VEC_OP_DIV => vec4Div(va, vb),
                        VEC_OP_MIN => vec4Min(va, vb),
                        else => vec4Max(va, vb),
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
        VEC_OP_MAT4_TRANSFORM_POINT3 => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            if (a0.tag != values.TAG_MAT4F or a1.tag != values.TAG_VEC3F) return error.InvalidHandle;
            return .{ .tag = values.TAG_VEC3F, .payload = try store.storeVec3(mat4TransformPoint3(try store.loadMat4(a0.payload), try store.loadVec3(a1.payload))) };
        },
        VEC_OP_QUAT_NORMALIZE => {
            const a0 = try requireArg(args, 0);
            if (a0.tag != values.TAG_QUATF) return error.InvalidHandle;
            return .{ .tag = values.TAG_QUATF, .payload = try store.storeQuat(quatNormalize(try store.loadQuat(a0.payload))) };
        },
        VEC_OP_QUAT_LERP => {
            const a0 = try requireArg(args, 0);
            const a1 = try requireArg(args, 1);
            const t = try valToF32(try requireArg(args, 2));
            if (a0.tag != values.TAG_QUATF or a1.tag != values.TAG_QUATF) return error.InvalidHandle;
            return .{ .tag = values.TAG_QUATF, .payload = try store.storeQuat(quatLerp(try store.loadQuat(a0.payload), try store.loadQuat(a1.payload), t)) };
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

// ============================================================================
// Direct 16B `@Vector(4, f32)` Primitives for VM `vregs[]` Plane (Zero FMA)
// ============================================================================
pub const V4f = @Vector(4, f32);
const CANON_NAN_V4: V4f = @splat(@as(f32, @bitCast(values.CANON_NAN_F32_BITS)));

pub inline fn canonF32V4(v: V4f) V4f {
    @setFloatMode(.strict);
    return @select(f32, v != v, CANON_NAN_V4, v);
}

pub inline fn zeroLane3(v: [4]f32) [4]f32 {
    return .{ v[0], v[1], v[2], 0.0 };
}

pub inline fn v4AddArr(a: [4]f32, b: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const va: V4f = a;
    const vb: V4f = b;
    return canonF32V4(va + vb);
}

pub inline fn v4SubArr(a: [4]f32, b: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const va: V4f = a;
    const vb: V4f = b;
    return canonF32V4(va - vb);
}

pub inline fn v4MulArr(a: [4]f32, b: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const va: V4f = a;
    const vb: V4f = b;
    return canonF32V4(va * vb);
}

pub inline fn v4DivArr(a: [4]f32, b: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const va: V4f = a;
    const vb: V4f = b;
    return canonF32V4(va / vb);
}

pub inline fn v4MinArr(a: [4]f32, b: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const va: V4f = a;
    const vb: V4f = b;
    const any_nan = (va != va) | (vb != vb);
    return @select(f32, any_nan, CANON_NAN_V4, @select(f32, va < vb, va, vb));
}

pub inline fn v4MaxArr(a: [4]f32, b: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const va: V4f = a;
    const vb: V4f = b;
    const any_nan = (va != va) | (vb != vb);
    return @select(f32, any_nan, CANON_NAN_V4, @select(f32, va > vb, va, vb));
}

pub inline fn v4ScaleArr(a: [4]f32, s: f32) [4]f32 {
    @setFloatMode(.strict);
    const va: V4f = a;
    const vs: V4f = @splat(s);
    return canonF32V4(va * vs);
}

pub inline fn v4NegArr(a: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const va: V4f = a;
    return canonF32V4(-va);
}

pub inline fn v3AddArr(a: [4]f32, b: [4]f32) [4]f32 {
    return zeroLane3(v4AddArr(a, b));
}

pub inline fn v3SubArr(a: [4]f32, b: [4]f32) [4]f32 {
    return zeroLane3(v4SubArr(a, b));
}

pub inline fn v3MulArr(a: [4]f32, b: [4]f32) [4]f32 {
    return zeroLane3(v4MulArr(a, b));
}

pub inline fn v3DivArr(a: [4]f32, b: [4]f32) [4]f32 {
    return zeroLane3(v4DivArr(a, b));
}

pub inline fn v3MinArr(a: [4]f32, b: [4]f32) [4]f32 {
    return zeroLane3(v4MinArr(a, b));
}

pub inline fn v3MaxArr(a: [4]f32, b: [4]f32) [4]f32 {
    return zeroLane3(v4MaxArr(a, b));
}

pub inline fn v3ScaleArr(a: [4]f32, s: f32) [4]f32 {
    return zeroLane3(v4ScaleArr(a, s));
}

pub inline fn v3DotArr(a: [4]f32, b: [4]f32) f32 {
    @setFloatMode(.strict);
    const p = canonF32V4(@as(V4f, a) * @as(V4f, b));
    return f32Add(f32Add(p[0], p[1]), p[2]);
}

pub inline fn v4DotArr(a: [4]f32, b: [4]f32) f32 {
    @setFloatMode(.strict);
    const p = canonF32V4(@as(V4f, a) * @as(V4f, b));
    return f32Add(f32Add(p[0], p[1]), f32Add(p[2], p[3]));
}

pub inline fn v3CrossArr(a: [4]f32, b: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const a_yzx: V4f = .{ a[1], a[2], a[0], 0.0 };
    const b_zxy: V4f = .{ b[2], b[0], b[1], 0.0 };
    const a_zxy: V4f = .{ a[2], a[0], a[1], 0.0 };
    const b_yzx: V4f = .{ b[1], b[2], b[0], 0.0 };
    const p0 = canonF32V4(a_yzx * b_zxy);
    const p1 = canonF32V4(a_zxy * b_yzx);
    return zeroLane3(canonF32V4(p0 - p1));
}

pub inline fn v4LerpArr(a: [4]f32, b: [4]f32, t: f32) [4]f32 {
    @setFloatMode(.strict);
    const va: V4f = a;
    const vb: V4f = b;
    const vt: V4f = @splat(t);
    return canonF32V4(va + canonF32V4(canonF32V4(vb - va) * vt));
}

pub inline fn v3LerpArr(a: [4]f32, b: [4]f32, t: f32) [4]f32 {
    return zeroLane3(v4LerpArr(a, b, t));
}

pub inline fn v4ClampArr(v: [4]f32, lo: [4]f32, hi: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const vv: V4f = v;
    const vlo: V4f = lo;
    const vhi: V4f = hi;
    const any_nan = (vv != vv) | (vlo != vlo) | (vhi != vhi);
    var r = @select(f32, vv < vlo, vlo, vv);
    r = @select(f32, r > vhi, vhi, r);
    return @select(f32, any_nan, CANON_NAN_V4, r);
}

pub inline fn v3ClampArr(v: [4]f32, lo: [4]f32, hi: [4]f32) [4]f32 {
    return zeroLane3(v4ClampArr(v, lo, hi));
}

pub inline fn v4NormalizeArr(v: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const lsq = v4DotArr(v, v);
    if (lsq != lsq) return CANON_NAN_V4;
    if (lsq == 0.0) return .{ 0.0, 0.0, 0.0, 0.0 };
    const len_v: V4f = @splat(f32Sqrt(lsq));
    return canonF32V4(@as(V4f, v) / len_v);
}

pub inline fn v3NormalizeArr(v: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const lsq = v3DotArr(v, v);
    if (lsq != lsq) return .{ @bitCast(values.CANON_NAN_F32_BITS), @bitCast(values.CANON_NAN_F32_BITS), @bitCast(values.CANON_NAN_F32_BITS), 0.0 };
    if (lsq == 0.0) return .{ 0.0, 0.0, 0.0, 0.0 };
    const len_v: V4f = @splat(f32Sqrt(lsq));
    return zeroLane3(canonF32V4(@as(V4f, v) / len_v));
}

pub inline fn quatMulArr(a: [4]f32, b: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const p0: V4f = @as(V4f, @splat(a[3])) * @as(V4f, b);
    const p1: V4f = V4f{ a[0], a[1], a[2], a[0] } * V4f{ b[3], b[3], b[3], b[0] };
    const p2: V4f = V4f{ a[1], a[2], a[0], a[1] } * V4f{ b[2], b[0], b[1], b[1] };
    const p3: V4f = V4f{ a[2], a[0], a[1], a[2] } * V4f{ b[1], b[2], b[0], b[2] };
    const w_lane: @Vector(4, bool) = .{ false, false, false, true };
    const s01: V4f = @select(f32, w_lane, p0 - p1, p0 + p1);
    const d23: V4f = @select(f32, w_lane, p2 + p3, p2 - p3);
    return canonF32V4(@select(f32, w_lane, s01 - d23, s01 + d23));
}

pub inline fn quatRotateVec3Arr(q: [4]f32, v: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const qv: V4f = .{ q[0], q[1], q[2], 0.0 };
    const vv: V4f = .{ v[0], v[1], v[2], 0.0 };
    const qv_yzx: V4f = .{ qv[1], qv[2], qv[0], 0.0 };
    const qv_zxy: V4f = .{ qv[2], qv[0], qv[1], 0.0 };
    const v_zxy: V4f = .{ vv[2], vv[0], vv[1], 0.0 };
    const v_yzx: V4f = .{ vv[1], vv[2], vv[0], 0.0 };
    const t: V4f = (qv_yzx * v_zxy - qv_zxy * v_yzx) * @as(V4f, @splat(2.0));
    const t_zxy: V4f = .{ t[2], t[0], t[1], 0.0 };
    const t_yzx: V4f = .{ t[1], t[2], t[0], 0.0 };
    const qxt: V4f = qv_yzx * t_zxy - qv_zxy * t_yzx;
    const r: V4f = (vv + t * @as(V4f, @splat(q[3]))) + qxt;
    return zeroLane3(canonF32V4(r));
}

pub inline fn quatSlerpArr(a: [4]f32, b: [4]f32, t: f32) [4]f32 {
    @setFloatMode(.strict);
    const q = quatSlerp(
        .{ .x = a[0], .y = a[1], .z = a[2], .w = a[3] },
        .{ .x = b[0], .y = b[1], .z = b[2], .w = b[3] },
        t,
    );
    return .{ q.x, q.y, q.z, q.w };
}

pub inline fn quatNormalizeArr(q: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const r = quatNormalize(.{ .x = q[0], .y = q[1], .z = q[2], .w = q[3] });
    return .{ r.x, r.y, r.z, r.w };
}

pub inline fn quatLerpArr(a: [4]f32, b: [4]f32, t: f32) [4]f32 {
    @setFloatMode(.strict);
    const r = quatLerp(
        .{ .x = a[0], .y = a[1], .z = a[2], .w = a[3] },
        .{ .x = b[0], .y = b[1], .z = b[2], .w = b[3] },
        t,
    );
    return .{ r.x, r.y, r.z, r.w };
}

pub inline fn mat4TransformPoint3Arr(m: *const [4][4]f32, p: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    return zeroLane3(mat4TransformVec4Arr(m, .{ p[0], p[1], p[2], 1.0 }));
}

pub inline fn mat4IdentityArr(dst: *[4][4]f32) void {
    dst[0] = .{ 1.0, 0.0, 0.0, 0.0 };
    dst[1] = .{ 0.0, 1.0, 0.0, 0.0 };
    dst[2] = .{ 0.0, 0.0, 1.0, 0.0 };
    dst[3] = .{ 0.0, 0.0, 0.0, 1.0 };
}

pub inline fn mat4TrsArr(t: [4]f32, q: [4]f32, s: [4]f32, dst: *[4][4]f32) void {
    @setFloatMode(.strict);
    const qv: V4f = q;
    const q2: V4f = qv + qv;
    const xx = qv[0] * q2[0];
    const xy = qv[0] * q2[1];
    const xz = qv[0] * q2[2];
    const yy = qv[1] * q2[1];
    const yz = qv[1] * q2[2];
    const zz = qv[2] * q2[2];
    const wx = qv[3] * q2[0];
    const wy = qv[3] * q2[1];
    const wz = qv[3] * q2[2];
    const one: f32 = 1.0;
    const c0: V4f = .{ one - (yy + zz), xy + wz, xz - wy, 0.0 };
    const c1: V4f = .{ xy - wz, one - (xx + zz), yz + wx, 0.0 };
    const c2: V4f = .{ xz + wy, yz - wx, one - (xx + yy), 0.0 };
    const c3: V4f = .{ t[0], t[1], t[2], 1.0 };
    dst[0] = canonF32V4(c0 * @as(V4f, @splat(s[0])));
    dst[0][3] = 0.0;
    dst[1] = canonF32V4(c1 * @as(V4f, @splat(s[1])));
    dst[1][3] = 0.0;
    dst[2] = canonF32V4(c2 * @as(V4f, @splat(s[2])));
    dst[2][3] = 0.0;
    dst[3] = canonF32V4(c3);
}

pub inline fn mat4TransformVec4Arr(m: *const [4][4]f32, v: [4]f32) [4]f32 {
    @setFloatMode(.strict);
    const c0: V4f = m[0];
    const c1: V4f = m[1];
    const c2: V4f = m[2];
    const c3: V4f = m[3];
    const p0: V4f = c0 * @as(V4f, @splat(v[0]));
    const p1: V4f = c1 * @as(V4f, @splat(v[1]));
    const p2: V4f = c2 * @as(V4f, @splat(v[2]));
    const p3: V4f = c3 * @as(V4f, @splat(v[3]));
    return canonF32V4((p0 + p1) + (p2 + p3));
}

pub inline fn mat4MulArr(a: *const [4][4]f32, b: *const [4][4]f32, dst: *[4][4]f32) void {
    @setFloatMode(.strict);
    const a0: V4f = a[0];
    const a1: V4f = a[1];
    const a2: V4f = a[2];
    const a3: V4f = a[3];
    var out: [4][4]f32 = undefined;
    inline for (0..4) |col| {
        const bc = b[col];
        out[col] = canonF32V4(
            (a0 * @as(V4f, @splat(bc[0])) + a1 * @as(V4f, @splat(bc[1]))) +
                (a2 * @as(V4f, @splat(bc[2])) + a3 * @as(V4f, @splat(bc[3]))),
        );
    }
    dst.* = out;
}

pub inline fn mat4TransposeArr(m: *const [4][4]f32, dst: *[4][4]f32) void {
    const out = [4][4]f32{
        .{ m[0][0], m[1][0], m[2][0], m[3][0] },
        .{ m[0][1], m[1][1], m[2][1], m[3][1] },
        .{ m[0][2], m[1][2], m[2][2], m[3][2] },
        .{ m[0][3], m[1][3], m[2][3], m[3][3] },
    };
    dst.* = out;
}
