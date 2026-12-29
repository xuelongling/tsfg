// SPDX-License-Identifier: MIT
// Zig VM opcode dispatch for E1 (`withScratch` / `ScratchSpan<T>` / `ReadScratchSpan<T>`)
// and E2 (value-plane SIMD math `Vec2f..Mat4f` & explicit-endian `ByteReader`/`ByteWriter`).
// Calls the exact same `runtime/core/{values,vec-math,binary-codec}.zig` implementation as AOT.

const rt_mod = @import("../tsfg-core-runtime.zig");
const predecode = @import("predecode.zig");
const reg_file_mod = @import("reg-file.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const helpers = dispatch_fast.helpersForSuper;
const types = @import("types.zig");
const VmInstance = @import("interpreter.zig").VmInstance;

const Op = types.Op;
const TypedVal = types.TypedVal;
const RegFrame = reg_file_mod.RegFrame;
const TrapCtx = dispatch_fast.TrapCtx;
const StepOutcome = dispatch_fast.StepOutcome;
const vec_math = rt_mod.vec_math;
const binary_codec = rt_mod.binary_codec;

inline fn readArgF32Inline(vals: [*]const u64, tags: [*]const types.ValTag, r: usize) ?f32 {
    return switch (tags[r]) {
        .f32 => vec_math.canonF32(@bitCast(@as(u32, @truncate(vals[r])))),
        .f64 => vec_math.canonF32(@floatCast(@as(f64, @bitCast(vals[r])))),
        .i32 => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(vals[r]))))),
        .u32 => @floatFromInt(@as(u32, @truncate(vals[r]))),
        .i64 => @floatFromInt(@as(i64, @bitCast(vals[r]))),
        .u64 => @floatFromInt(vals[r]),
        else => null,
    };
}

inline fn loadVec4Direct(
    vregs: [*]align(16) [4]f32,
    vregs_total_len: usize,
    all_vregs: [*]align(16) [4]f32,
    store: *vec_math.VecStore,
    vals: [*]const u64,
    tags: [*]const types.ValTag,
    r: usize,
    expected: types.ValTag,
) ?[4]f32 {
    if (tags[r] != expected) return null;
    const raw = vals[r];
    if (reg_file_mod.isInlineVregRaw(raw)) {
        const abs = reg_file_mod.inlineVregAbsIdx(raw);
        if (abs >= vregs_total_len) return null;
        return all_vregs[abs];
    }
    _ = vregs;
    const v4 = store.loadVec4(raw) catch return null;
    return .{ v4.x, v4.y, v4.z, v4.w };
}

inline fn loadMat4Direct(
    vregs_total_len: usize,
    all_vregs: [*]align(16) [4]f32,
    store: *vec_math.VecStore,
    vals: [*]const u64,
    tags: [*]const types.ValTag,
    r: usize,
) ?[4][4]f32 {
    if (tags[r] != .mat4f) return null;
    const raw = vals[r];
    if (reg_file_mod.isInlineVregRaw(raw)) {
        const abs = reg_file_mod.inlineVregAbsIdx(raw);
        if (abs + 4 > vregs_total_len) return null;
        return .{ all_vregs[abs + 0], all_vregs[abs + 1], all_vregs[abs + 2], all_vregs[abs + 3] };
    }
    const m = store.loadMat4(raw) catch return null;
    return .{
        .{ m.c0.x, m.c0.y, m.c0.z, m.c0.w },
        .{ m.c1.x, m.c1.y, m.c1.z, m.c1.w },
        .{ m.c2.x, m.c2.y, m.c2.z, m.c2.w },
        .{ m.c3.x, m.c3.y, m.c3.z, m.c3.w },
    };
}

/// Direct 16B `vregs[]` evaluator for ALL wide vector ops (`Vec3f`/`Vec4f`/`Quatf`/`Mat4f`).
/// Returns `true` when executed with ZERO `rt.vec_store` allocations; returns `false` to fall back
/// cleanly on invalid tags/arity or unmapped destination registers.
pub fn evalWideVecOpDirect(
    reg_file: *reg_file_mod.VmRegFile,
    store: *vec_math.VecStore,
    vreg_base: usize,
    vreg_map: []const u16,
    vals: [*]u64,
    tags: [*]types.ValTag,
    op_code: u32,
    dst: u16,
    a: u16,
    b: u16,
) bool {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const base_op: u8 = @truncate(op_code & 0xFF);
    const kind: u8 = @truncate((op_code >> 8) & 0xFF);
    if (!vec_math.isWideVecOp(base_op, kind)) return false;
    if (reg_file.vregs.len == 0) return false;
    const all_vregs = reg_file.vregs.ptr;
    const vlen = reg_file.vregs.len;
    const frame_vregs = all_vregs + vreg_base;

    const writeVec1 = struct {
        inline fn go(
            av: [*]align(16) [4]f32,
            vl: usize,
            vb: usize,
            vm: []const u16,
            vs: [*]u64,
            ts: [*]types.ValTag,
            d: u16,
            tg: types.ValTag,
            val: [4]f32,
        ) bool {
            if (d >= vm.len or vm[d] == reg_file_mod.NO_VREG) return false;
            const abs = vb + vm[d];
            if (abs >= vl) return false;
            av[abs] = val;
            vs[d] = reg_file_mod.packInlineVregRaw(abs);
            ts[d] = tg;
            return true;
        }
    }.go;

    const writeMat4 = struct {
        inline fn go(
            av: [*]align(16) [4]f32,
            vl: usize,
            vb: usize,
            vm: []const u16,
            vs: [*]u64,
            ts: [*]types.ValTag,
            d: u16,
            mat: *const [4][4]f32,
        ) bool {
            if (d >= vm.len or vm[d] == reg_file_mod.NO_VREG) return false;
            const abs = vb + vm[d];
            if (abs + 4 > vl) return false;
            av[abs + 0] = mat[0];
            av[abs + 1] = mat[1];
            av[abs + 2] = mat[2];
            av[abs + 3] = mat[3];
            vs[d] = reg_file_mod.packInlineVregRaw(abs);
            ts[d] = .mat4f;
            return true;
        }
    }.go;

    switch (base_op) {
        vec_math.VEC_OP_VEC3F => {
            if (b < 3) return false;
            const x = readArgF32Inline(vals, tags, a) orelse return false;
            const y = readArgF32Inline(vals, tags, a + 1) orelse return false;
            const z = readArgF32Inline(vals, tags, a + 2) orelse return false;
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .vec3f, .{ x, y, z, 0.0 });
        },
        vec_math.VEC_OP_VEC4F => {
            if (b < 4) return false;
            const x = readArgF32Inline(vals, tags, a) orelse return false;
            const y = readArgF32Inline(vals, tags, a + 1) orelse return false;
            const z = readArgF32Inline(vals, tags, a + 2) orelse return false;
            const w = readArgF32Inline(vals, tags, a + 3) orelse return false;
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .vec4f, .{ x, y, z, w });
        },
        vec_math.VEC_OP_QUATF_IDENTITY => {
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .quatf, .{ 0.0, 0.0, 0.0, 1.0 });
        },
        vec_math.VEC_OP_QUATF_FROM_AXIS_ANGLE => {
            if (b < 2) return false;
            const axis = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, .vec3f) orelse return false;
            const ang = readArgF32Inline(vals, tags, a + 1) orelse return false;
            const q = vec_math.quatfFromAxisAngle(.{ .x = axis[0], .y = axis[1], .z = axis[2], ._pad = 0.0 }, ang);
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .quatf, .{ q.x, q.y, q.z, q.w });
        },
        vec_math.VEC_OP_MAT4F_IDENTITY => {
            var m: [4][4]f32 = undefined;
            vec_math.mat4IdentityArr(&m);
            return writeMat4(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, &m);
        },
        vec_math.VEC_OP_MAT4F_PERSPECTIVE => {
            if (b < 4) return false;
            const fov = readArgF32Inline(vals, tags, a) orelse return false;
            const asp = readArgF32Inline(vals, tags, a + 1) orelse return false;
            const near = readArgF32Inline(vals, tags, a + 2) orelse return false;
            const far = readArgF32Inline(vals, tags, a + 3) orelse return false;
            const mp = vec_math.mat4fPerspective(fov, asp, near, far);
            const m = [4][4]f32{
                .{ mp.c0.x, mp.c0.y, mp.c0.z, mp.c0.w },
                .{ mp.c1.x, mp.c1.y, mp.c1.z, mp.c1.w },
                .{ mp.c2.x, mp.c2.y, mp.c2.z, mp.c2.w },
                .{ mp.c3.x, mp.c3.y, mp.c3.z, mp.c3.w },
            };
            return writeMat4(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, &m);
        },
        vec_math.VEC_OP_MAT4F_TRS => {
            if (b < 3) return false;
            const t = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, .vec3f) orelse return false;
            const q = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, .quatf) orelse return false;
            const s = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 2, .vec3f) orelse return false;
            if (dst >= vreg_map.len or vreg_map[dst] == reg_file_mod.NO_VREG) return false;
            const abs = vreg_base + vreg_map[dst];
            if (abs + 4 > vlen) return false;
            var out_m: [4][4]f32 = undefined;
            vec_math.mat4TrsArr(t, q, s, &out_m);
            all_vregs[abs + 0] = out_m[0];
            all_vregs[abs + 1] = out_m[1];
            all_vregs[abs + 2] = out_m[2];
            all_vregs[abs + 3] = out_m[3];
            vals[dst] = reg_file_mod.packInlineVregRaw(abs);
            tags[dst] = .mat4f;
            return true;
        },
        vec_math.VEC_OP_ADD, vec_math.VEC_OP_SUB, vec_math.VEC_OP_MUL, vec_math.VEC_OP_DIV, vec_math.VEC_OP_MIN, vec_math.VEC_OP_MAX => {
            if (b < 2) return false;
            const exp_t: types.ValTag = if (kind == vec_math.VEC_KIND_VEC3F) .vec3f else if (kind == vec_math.VEC_KIND_VEC4F) .vec4f else return false;
            const va = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, exp_t) orelse return false;
            const vb = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, exp_t) orelse return false;
            const vr = switch (base_op) {
                vec_math.VEC_OP_ADD => if (exp_t == .vec3f) vec_math.v3AddArr(va, vb) else vec_math.v4AddArr(va, vb),
                vec_math.VEC_OP_SUB => if (exp_t == .vec3f) vec_math.v3SubArr(va, vb) else vec_math.v4SubArr(va, vb),
                vec_math.VEC_OP_MUL => if (exp_t == .vec3f) vec_math.v3MulArr(va, vb) else vec_math.v4MulArr(va, vb),
                vec_math.VEC_OP_DIV => if (exp_t == .vec3f) vec_math.v3DivArr(va, vb) else vec_math.v4DivArr(va, vb),
                vec_math.VEC_OP_MIN => if (exp_t == .vec3f) vec_math.v3MinArr(va, vb) else vec_math.v4MinArr(va, vb),
                else => if (exp_t == .vec3f) vec_math.v3MaxArr(va, vb) else vec_math.v4MaxArr(va, vb),
            };
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, exp_t, vr);
        },
        vec_math.VEC_OP_SCALE => {
            if (b < 2) return false;
            const exp_t: types.ValTag = if (kind == vec_math.VEC_KIND_VEC3F) .vec3f else if (kind == vec_math.VEC_KIND_VEC4F) .vec4f else return false;
            const va = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, exp_t) orelse return false;
            const s = readArgF32Inline(vals, tags, a + 1) orelse return false;
            const vr = if (exp_t == .vec3f) vec_math.v3ScaleArr(va, s) else vec_math.v4ScaleArr(va, s);
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, exp_t, vr);
        },
        vec_math.VEC_OP_DOT => {
            if (b < 2) return false;
            const exp_t: types.ValTag = if (kind == vec_math.VEC_KIND_VEC3F) .vec3f else if (kind == vec_math.VEC_KIND_VEC4F) .vec4f else return false;
            const va = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, exp_t) orelse return false;
            const vb = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, exp_t) orelse return false;
            const r = if (exp_t == .vec3f) vec_math.v3DotArr(va, vb) else vec_math.v4DotArr(va, vb);
            vals[dst] = vec_math.canonF32Bits(r);
            tags[dst] = .f32;
            return true;
        },
        vec_math.VEC_OP_CROSS => {
            if (b < 2) return false;
            const va = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, .vec3f) orelse return false;
            const vb = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, .vec3f) orelse return false;
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .vec3f, vec_math.v3CrossArr(va, vb));
        },
        vec_math.VEC_OP_LENGTH, vec_math.VEC_OP_LENGTH_SQ => {
            if (b < 1) return false;
            const exp_t: types.ValTag = if (kind == vec_math.VEC_KIND_VEC3F) .vec3f else if (kind == vec_math.VEC_KIND_VEC4F) .vec4f else return false;
            const va = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, exp_t) orelse return false;
            const lsq = if (exp_t == .vec3f) vec_math.v3DotArr(va, va) else vec_math.v4DotArr(va, va);
            const r = if (base_op == vec_math.VEC_OP_LENGTH_SQ) lsq else rt_mod.numeric_ops.detSqrtF32(lsq);
            vals[dst] = vec_math.canonF32Bits(r);
            tags[dst] = .f32;
            return true;
        },
        vec_math.VEC_OP_NORMALIZE => {
            if (b < 1) return false;
            const exp_t: types.ValTag = if (kind == vec_math.VEC_KIND_VEC3F) .vec3f else if (kind == vec_math.VEC_KIND_VEC4F) .vec4f else return false;
            const va = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, exp_t) orelse return false;
            const vr = if (exp_t == .vec3f) vec_math.v3NormalizeArr(va) else vec_math.v4NormalizeArr(va);
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, exp_t, vr);
        },
        vec_math.VEC_OP_LERP => {
            if (b < 3) return false;
            const exp_t: types.ValTag = if (kind == vec_math.VEC_KIND_VEC3F) .vec3f else if (kind == vec_math.VEC_KIND_VEC4F) .vec4f else return false;
            const va = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, exp_t) orelse return false;
            const vb = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, exp_t) orelse return false;
            const t = readArgF32Inline(vals, tags, a + 2) orelse return false;
            const vr = if (exp_t == .vec3f) vec_math.v3LerpArr(va, vb, t) else vec_math.v4LerpArr(va, vb, t);
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, exp_t, vr);
        },
        vec_math.VEC_OP_CLAMP => {
            if (b < 3) return false;
            const exp_t: types.ValTag = if (kind == vec_math.VEC_KIND_VEC3F) .vec3f else if (kind == vec_math.VEC_KIND_VEC4F) .vec4f else return false;
            const va = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, exp_t) orelse return false;
            const vlo = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, exp_t) orelse return false;
            const vhi = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 2, exp_t) orelse return false;
            const vr = if (exp_t == .vec3f) vec_math.v3ClampArr(va, vlo, vhi) else vec_math.v4ClampArr(va, vlo, vhi);
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, exp_t, vr);
        },
        vec_math.VEC_OP_QUAT_MUL => {
            if (b < 2) return false;
            const qa = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, .quatf) orelse return false;
            const qb = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, .quatf) orelse return false;
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .quatf, vec_math.quatMulArr(qa, qb));
        },
        vec_math.VEC_OP_QUAT_SLERP => {
            if (b < 3) return false;
            const qa = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, .quatf) orelse return false;
            const qb = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, .quatf) orelse return false;
            const t = readArgF32Inline(vals, tags, a + 2) orelse return false;
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .quatf, vec_math.quatSlerpArr(qa, qb, t));
        },
        vec_math.VEC_OP_QUAT_ROTATE_VEC3 => {
            if (b < 2) return false;
            const q = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, .quatf) orelse return false;
            const v = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, .vec3f) orelse return false;
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .vec3f, vec_math.quatRotateVec3Arr(q, v));
        },
        vec_math.VEC_OP_MAT4_MUL => {
            if (b < 2) return false;
            const ma = loadMat4Direct(vlen, all_vregs, store, vals, tags, a) orelse return false;
            const mb = loadMat4Direct(vlen, all_vregs, store, vals, tags, a + 1) orelse return false;
            var out_m: [4][4]f32 = undefined;
            vec_math.mat4MulArr(&ma, &mb, &out_m);
            return writeMat4(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, &out_m);
        },
        vec_math.VEC_OP_MAT4_TRANSPOSE => {
            if (b < 1) return false;
            const m = loadMat4Direct(vlen, all_vregs, store, vals, tags, a) orelse return false;
            var out_m: [4][4]f32 = undefined;
            vec_math.mat4TransposeArr(&m, &out_m);
            return writeMat4(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, &out_m);
        },
        vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => {
            if (b < 2) return false;
            const m = loadMat4Direct(vlen, all_vregs, store, vals, tags, a) orelse return false;
            const v = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, .vec4f) orelse return false;
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .vec4f, vec_math.mat4TransformVec4Arr(&m, v));
        },
        vec_math.VEC_OP_MAT4_TRANSFORM_POINT3 => {
            if (b < 2) return false;
            const m = loadMat4Direct(vlen, all_vregs, store, vals, tags, a) orelse return false;
            const p = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, .vec3f) orelse return false;
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .vec3f, vec_math.mat4TransformPoint3Arr(&m, p));
        },
        vec_math.VEC_OP_QUAT_NORMALIZE => {
            if (b < 1) return false;
            const q = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, .quatf) orelse return false;
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .quatf, vec_math.quatNormalizeArr(q));
        },
        vec_math.VEC_OP_QUAT_LERP => {
            if (b < 3) return false;
            const qa = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a, .quatf) orelse return false;
            const qb = loadVec4Direct(frame_vregs, vlen, all_vregs, store, vals, tags, a + 1, .quatf) orelse return false;
            const t = readArgF32Inline(vals, tags, a + 2) orelse return false;
            return writeVec1(all_vregs, vlen, vreg_base, vreg_map, vals, tags, dst, .quatf, vec_math.quatLerpArr(qa, qb, t));
        },
        else => return false,
    }
}

/// Direct 16B `vregs[]` evaluator for `Op.vec_field_get` on `Vec3f`/`Vec4f`/`Quatf`/`Mat4f`.
pub fn evalWideVecFieldGetDirect(
    reg_file: *reg_file_mod.VmRegFile,
    store: *vec_math.VecStore,
    vreg_base: usize,
    vreg_map: []const u16,
    vals: [*]u64,
    tags: [*]types.ValTag,
    vec_kind: u32,
    field_idx: u16,
    dst: u16,
    a: u16,
) bool {
    @setRuntimeSafety(false);
    if (vec_kind == vec_math.VEC_KIND_VEC2F or field_idx > 3) return false;
    if (reg_file.vregs.len == 0) return false;
    const all_vregs = reg_file.vregs.ptr;
    const vlen = reg_file.vregs.len;
    if (vec_kind == vec_math.VEC_KIND_MAT4F) {
        const m = loadMat4Direct(vlen, all_vregs, store, vals, tags, a) orelse return false;
        if (dst >= vreg_map.len or vreg_map[dst] == reg_file_mod.NO_VREG) return false;
        const abs = vreg_base + vreg_map[dst];
        if (abs >= vlen) return false;
        all_vregs[abs] = m[field_idx];
        vals[dst] = reg_file_mod.packInlineVregRaw(abs);
        tags[dst] = .vec4f;
        return true;
    }
    const exp_t: types.ValTag = switch (vec_kind) {
        vec_math.VEC_KIND_VEC3F => .vec3f,
        vec_math.VEC_KIND_VEC4F => .vec4f,
        vec_math.VEC_KIND_QUATF => .quatf,
        else => return false,
    };
    if (vec_kind == vec_math.VEC_KIND_VEC3F and field_idx > 2) return false;
    const v = loadVec4Direct(all_vregs + vreg_base, vlen, all_vregs, store, vals, tags, a, exp_t) orelse return false;
    vals[dst] = vec_math.canonF32Bits(v[field_idx]);
    tags[dst] = .f32;
    return true;
}

fn trapFromRuntimeErr(self: *VmInstance, err: anyerror, rule: []const u8, tctx: TrapCtx) StepOutcome {
    switch (err) {
        error.ArenaOverflow, error.OutOfMemory => self.trapAt(tctx, 0, 1, "r05-execution-abort-oom", "r05-memory"),
        error.IndexOutOfBounds => self.trapAt(tctx, 0, 1, "r01-t-bounds", rule),
        error.SpanExpired => self.trapAt(tctx, 0, 1, "r01-t-span-expired", rule),
        error.SpanReadOnly => self.trapAt(tctx, 0, 1, "r01-t-span-readonly", rule),
        error.InvalidUtf8 => self.trapAt(tctx, 0, 1, "r01-t-invalid-utf8", rule),
        else => self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", rule),
    }
    return .{ .ret = TypedVal.undef() };
}

pub fn execScratchVecOp(
    self: *VmInstance,
    frame: RegFrame,
    ins: predecode.PredecodedInst,
    op_e: Op,
    tctx: TrapCtx,
) StepOutcome {
    switch (op_e) {
        .scratch_mark => {
            const gen = self.rt.activeArena().markGen() catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            frame.writeU64(ins.dst, gen);
        },
        .scratch_rewind => {
            const gen = frame.readU64(ins.a);
            self.rt.activeArena().rewindToMarkGen(gen) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
        },
        .scratch_alloc_span => {
            const len_i = frame.readI64(ins.a);
            if (len_i < 0 or len_i > 0xFFFF_FFFF) {
                self.trapAt(tctx, 0, 1, "r05-execution-abort-oom", "r05-memory");
                return .{ .ret = TypedVal.undef() };
            }
            const elem_kind: u8 = @truncate(ins.b);
            const is_mut = ins.imm32 != 0;
            const arena = self.rt.activeArena();
            const handle = arena.allocScratchHandle(elem_kind, @intCast(len_i), is_mut) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            _ = helpers.resolveScratchFastEpoch(self, arena, arena.rewind_epoch ^ @intFromPtr(arena), handle);
            frame.writeScalar(ins.dst, .scratch_span, handle);
        },
        .scratch_alloc_read_span => {
            const elem_kind: u8 = @truncate(ins.b);
            const src_val = frame.toTsfgVal(ins.a);
            const arena = self.rt.activeArena();
            const handle = binary_codec.allocReadScratchSpanFromVal(self.rt, elem_kind, src_val) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            _ = helpers.resolveScratchFastEpoch(self, arena, arena.rewind_epoch ^ @intFromPtr(arena), handle);
            frame.writeScalar(ins.dst, .scratch_span, handle);
        },
        .scratch_span_len => {
            if (frame.readTag(ins.a) != .scratch_span) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const len = self.rt.activeArena().scratchHandleLen(frame.readRaw(ins.a)) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            frame.writeU32(ins.dst, len);
        },
        .scratch_span_get => {
            if (frame.readTag(ins.a) != .scratch_span) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const idx_i = frame.readI64(ins.b);
            if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const arena = self.rt.activeArena();
            const handle = frame.readRaw(ins.a);
            const val = arena.scratchHandleGet(handle, @intCast(idx_i)) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            _ = helpers.resolveScratchFastEpoch(self, arena, arena.rewind_epoch ^ @intFromPtr(arena), handle);
            frame.fromTsfgVal(ins.dst, val);
        },
        .scratch_span_set => {
            if (frame.readTag(ins.a) != .scratch_span) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const idx_i = frame.readI64(ins.b);
            if (idx_i < 0 or idx_i > 0xFFFF_FFFF) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const arena = self.rt.activeArena();
            const handle = frame.readRaw(ins.a);
            arena.scratchHandleSet(handle, @intCast(idx_i), frame.toTsfgVal(ins.dst)) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            _ = helpers.resolveScratchFastEpoch(self, arena, arena.rewind_epoch ^ @intFromPtr(arena), handle);
        },
        .vec_op => {
            if (frame.vreg_file) |vf| {
                if (evalWideVecOpDirect(vf, &self.rt.vec_store, frame.vreg_base, frame.vreg_map, frame.scalars, frame.tags, @bitCast(ins.imm32), ins.dst, ins.a, ins.b)) {
                    return .next;
                }
            }
            var arg_buf: [8]rt_mod.TsfgVal = undefined;
            const argc: usize = @min(ins.b, 8);
            for (0..argc) |k| {
                arg_buf[k] = frame.toTsfgVal(ins.a + @as(u16, @intCast(k)));
            }
            const res = vec_math.evalVecOp(&self.rt.vec_store, @bitCast(ins.imm32), arg_buf[0..argc]) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-vec", tctx);
            };
            frame.fromTsfgVal(ins.dst, res);
        },
        .vec_field_get => {
            if (frame.vreg_file) |vf| {
                if (evalWideVecFieldGetDirect(vf, &self.rt.vec_store, frame.vreg_base, frame.vreg_map, frame.scalars, frame.tags, @bitCast(ins.imm32), ins.b, ins.dst, ins.a)) {
                    return .next;
                }
            }
            const res = vec_math.evalVecFieldGet(
                &self.rt.vec_store,
                @bitCast(ins.imm32),
                ins.b,
                frame.toTsfgVal(ins.a),
            ) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-vec", tctx);
            };
            frame.fromTsfgVal(ins.dst, res);
        },
        .byte_view_new => {
            const is_writer = ins.b != 0;
            const res = binary_codec.byteViewNew(self.rt, frame.toTsfgVal(ins.a), is_writer) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-binary", tctx);
            };
            self.active_byte_views.append(self.rt.allocator, res) catch {
                binary_codec.byteViewRelease(self.rt, res);
                self.abortAt(tctx, 0, 1, "r05-execution-abort-oom");
                return .{ .ret = TypedVal.undef() };
            };
            frame.fromTsfgVal(ins.dst, res);
        },
        .byte_view_release => {
            const tag = frame.readTag(ins.a);
            if (tag == .byte_reader or tag == .byte_writer) {
                const cv = frame.toTsfgVal(ins.a);
                binary_codec.byteViewRelease(self.rt, cv);
                var i = self.active_byte_views.items.len;
                while (i > 0) {
                    i -= 1;
                    if (self.active_byte_views.items[i].payload == cv.payload) {
                        _ = self.active_byte_views.swapRemove(i);
                        break;
                    }
                }
            }
        },
        .byte_op => {
            const arg_val = if (ins.b == 0xFFFF) rt_mod.TsfgVal.undef() else frame.toTsfgVal(ins.b);
            const res = binary_codec.evalByteOp(
                self.rt,
                @bitCast(ins.imm32),
                frame.toTsfgVal(ins.a),
                arg_val,
            ) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-binary", tctx);
            };
            if (ins.dst != 0xFFFF) {
                frame.fromTsfgVal(ins.dst, res);
            }
        },
        .scratch_write => {
            if (frame.readTag(ins.a) != .scratch_span) {
                self.trapAt(tctx, 0, 1, "r01-t-invalid-handle", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const off_i = frame.readI64(ins.a + 1);
            if (off_i < 0 or off_i > 0xFFFF_FFFF) {
                self.trapAt(tctx, 0, 1, "r01-t-bounds", "r01-scratch");
                return .{ .ret = TypedVal.undef() };
            }
            const ret_u32 = binary_codec.evalScratchWriteOp(
                self.rt,
                @bitCast(ins.imm32),
                frame.readRaw(ins.a),
                @intCast(off_i),
                frame.toTsfgVal(ins.a + 2),
            ) catch |err| {
                return trapFromRuntimeErr(self, err, "r01-scratch", tctx);
            };
            frame.writeU32(ins.dst, ret_u32);
        },
        else => unreachable,
    }
    return .next;
}
