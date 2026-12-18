// SPDX-License-Identifier: MIT
// E1–E3 Seeded Real R01 TypeScript Differential Program Generators & Independent Oracles:
//   - `scratch_arena` (E1): `withScratch`, nested `ScratchSpan<T>` / `ReadScratchSpan<T>`,
//     exception unwind, bounded loops, and OOB read/write traps (`r01-t-bounds`)
//   - `vec_binary` (E2): strict IEEE-754 `Vec2f`/`Vec3f`/`Vec4f`/`Quatf`/`Mat4f` ops,
//     `ByteWriter`/`ByteReader` explicit LE/BE round-trips + `seek`/`offset`/`remaining`,
//     and writer/reader OOB traps (`r01-t-bounds`)
//   - `bounded_loops` (E3): generalized start-offset bounded loops across `ReadSpan`, `Span`,
//     and `ScratchSpan` (including FMA-sensitive `f32` loops & negative-start / OOB traps).

const CANON_F32_NAN_BITS = 0x7fc00000;
const CANON_F64_NAN_BITS = 0x7ff8000000000000n;
const scratchF32Buf = new ArrayBuffer(4);
const scratchF32View = new DataView(scratchF32Buf);
const scratchF64Buf = new ArrayBuffer(8);
const scratchF64View = new DataView(scratchF64Buf);

const wrapI8 = (x) => ((x << 24) >> 24);
const wrapU8 = (x) => (x & 0xff) >>> 0;
const wrapI16 = (x) => ((x << 16) >> 16);
const wrapU16 = (x) => (x & 0xffff) >>> 0;
const wrapI32 = (x) => (x | 0);
const wrapU32 = (x) => (x >>> 0);
const wrapI64 = (x) => BigInt.asIntN(64, BigInt(x));
const wrapU64 = (x) => BigInt.asUintN(64, BigInt(x));

function canonF32(v) {
  const f = Math.fround(v);
  return Number.isNaN(f) ? NaN : f;
}

function f32ToU32Bits(v) {
  const f = Math.fround(v);
  if (Number.isNaN(f)) return CANON_F32_NAN_BITS;
  scratchF32View.setFloat32(0, f, true);
  return scratchF32View.getUint32(0, true) >>> 0;
}

function f32ToHex(v) {
  return f32ToU32Bits(v).toString(16).padStart(8, '0');
}

function u32BitsToF32(bits) {
  scratchF32View.setUint32(0, bits >>> 0, true);
  return scratchF32View.getFloat32(0, true);
}

function f64ToU64Bits(v) {
  if (Number.isNaN(v)) return CANON_F64_NAN_BITS;
  scratchF64View.setFloat64(0, v, true);
  return scratchF64View.getBigUint64(0, true);
}

const f32Add = (a, b) => canonF32(Math.fround(a) + Math.fround(b));
const f32Sub = (a, b) => canonF32(Math.fround(a) - Math.fround(b));
const f32Mul = (a, b) => canonF32(Math.fround(a) * Math.fround(b));
function f32Clamp(x, lo, hi) {
  const fx = Math.fround(x);
  const fl = Math.fround(lo);
  const fh = Math.fround(hi);
  if (Number.isNaN(fx) || Number.isNaN(fl) || Number.isNaN(fh)) return NaN;
  if (fx < fl) return fl;
  if (fx > fh) return fh;
  return fx;
}

const vec2Add = (a, b) => ({ x: f32Add(a.x, b.x), y: f32Add(a.y, b.y) });
const vec2Sub = (a, b) => ({ x: f32Sub(a.x, b.x), y: f32Sub(a.y, b.y) });
const vec2Mul = (a, b) => ({ x: f32Mul(a.x, b.x), y: f32Mul(a.y, b.y) });
const vec2Scale = (v, s) => ({ x: f32Mul(v.x, s), y: f32Mul(v.y, s) });
const vec2Dot = (a, b) => f32Add(f32Mul(a.x, b.x), f32Mul(a.y, b.y));
const vec2Lerp = (a, b, t) => ({
  x: f32Add(a.x, f32Mul(f32Sub(b.x, a.x), t)),
  y: f32Add(a.y, f32Mul(f32Sub(b.y, a.y), t)),
});
const vec2Clamp = (v, lo, hi) => ({ x: f32Clamp(v.x, lo.x, hi.x), y: f32Clamp(v.y, lo.y, hi.y) });

const vec3Add = (a, b) => ({ x: f32Add(a.x, b.x), y: f32Add(a.y, b.y), z: f32Add(a.z, b.z) });
const vec3Sub = (a, b) => ({ x: f32Sub(a.x, b.x), y: f32Sub(a.y, b.y), z: f32Sub(a.z, b.z) });
const vec3Mul = (a, b) => ({ x: f32Mul(a.x, b.x), y: f32Mul(a.y, b.y), z: f32Mul(a.z, b.z) });
const vec3Scale = (v, s) => ({ x: f32Mul(v.x, s), y: f32Mul(v.y, s), z: f32Mul(v.z, s) });
const vec3Dot = (a, b) => f32Add(f32Add(f32Mul(a.x, b.x), f32Mul(a.y, b.y)), f32Mul(a.z, b.z));
const vec3Cross = (a, b) => ({
  x: f32Sub(f32Mul(a.y, b.z), f32Mul(a.z, b.y)),
  y: f32Sub(f32Mul(a.z, b.x), f32Mul(a.x, b.z)),
  z: f32Sub(f32Mul(a.x, b.y), f32Mul(a.y, b.x)),
});

const vec4Dot = (a, b) => f32Add(
  f32Add(f32Mul(a.x, b.x), f32Mul(a.y, b.y)),
  f32Add(f32Mul(a.z, b.z), f32Mul(a.w, b.w)),
);
const vec4Add = (a, b) => ({
  x: f32Add(a.x, b.x), y: f32Add(a.y, b.y), z: f32Add(a.z, b.z), w: f32Add(a.w, b.w),
});

function quatMulJs(a, b) {
  return {
    x: f32Add(f32Add(f32Mul(a.w, b.x), f32Mul(a.x, b.w)), f32Sub(f32Mul(a.y, b.z), f32Mul(a.z, b.y))),
    y: f32Add(f32Add(f32Mul(a.w, b.y), f32Mul(a.y, b.w)), f32Sub(f32Mul(a.z, b.x), f32Mul(a.x, b.z))),
    z: f32Add(f32Add(f32Mul(a.w, b.z), f32Mul(a.z, b.w)), f32Sub(f32Mul(a.x, b.y), f32Mul(a.y, b.x))),
    w: f32Sub(f32Sub(f32Mul(a.w, b.w), f32Mul(a.x, b.x)), f32Add(f32Mul(a.y, b.y), f32Mul(a.z, b.z))),
  };
}

function quatRotateVec3Js(q, v) {
  const qv = { x: q.x, y: q.y, z: q.z };
  const t = vec3Scale(vec3Cross(qv, v), 2.0);
  return vec3Add(vec3Add(v, vec3Scale(t, q.w)), vec3Cross(qv, t));
}

function mat4fTrsJs(t, q, s) {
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
  return {
    c0: { x: f32Mul(f32Sub(1.0, f32Add(yy, zz)), s.x), y: f32Mul(f32Add(xy, wz), s.x), z: f32Mul(f32Sub(xz, wy), s.x), w: 0.0 },
    c1: { x: f32Mul(f32Sub(xy, wz), s.y), y: f32Mul(f32Sub(1.0, f32Add(xx, zz)), s.y), z: f32Mul(f32Add(yz, wx), s.y), w: 0.0 },
    c2: { x: f32Mul(f32Add(xz, wy), s.z), y: f32Mul(f32Sub(yz, wx), s.z), z: f32Mul(f32Sub(1.0, f32Add(xx, yy)), s.z), w: 0.0 },
    c3: { x: canonF32(t.x), y: canonF32(t.y), z: canonF32(t.z), w: 1.0 },
  };
}

function mat4TransposeJs(m) {
  return {
    c0: { x: m.c0.x, y: m.c1.x, z: m.c2.x, w: m.c3.x },
    c1: { x: m.c0.y, y: m.c1.y, z: m.c2.y, w: m.c3.y },
    c2: { x: m.c0.z, y: m.c1.z, z: m.c2.z, w: m.c3.z },
    c3: { x: m.c0.w, y: m.c1.w, z: m.c2.w, w: m.c3.w },
  };
}

function mat4TransformVec4Js(m, v) {
  const r0 = { x: m.c0.x, y: m.c1.x, z: m.c2.x, w: m.c3.x };
  const r1 = { x: m.c0.y, y: m.c1.y, z: m.c2.y, w: m.c3.y };
  const r2 = { x: m.c0.z, y: m.c1.z, z: m.c2.z, w: m.c3.z };
  const r3 = { x: m.c0.w, y: m.c1.w, z: m.c2.w, w: m.c3.w };
  return { x: vec4Dot(r0, v), y: vec4Dot(r1, v), z: vec4Dot(r2, v), w: vec4Dot(r3, v) };
}

function mat4MulJs(a, b) {
  return {
    c0: mat4TransformVec4Js(a, b.c0),
    c1: mat4TransformVec4Js(a, b.c1),
    c2: mat4TransformVec4Js(a, b.c2),
    c3: mat4TransformVec4Js(a, b.c3),
  };
}

export const E1_E3_DIFFERENTIAL_CATEGORIES = Object.freeze([
  'scratch_arena',
  'vec_binary',
  'bounded_loops',
]);

/**
 * Generate a deterministic E1/E2/E3 R01 TypeScript program + exact reference oracle (where applicable).
 * @param {number} seed
 * @param {() => number} rng
 * @param {string} category
 * @param {{ variant?: string, args?: Array<number|string> }} [opts]
 */
export function generateE1E3TsProgram(seed, rng, category, opts = {}) {
  const entry = 'entry';

  if (category === 'scratch_arena') {
    const variants = ['nested_spans', 'scratch_multi_scalar', 'scratch_unwind_catch', 'scratch_oob_read', 'scratch_oob_write'];
    const variant = opts.variant ?? variants[rng() % variants.length];
    const aIn = wrapI32(opts.args?.[0] ?? ((rng() % 40) - 20));
    const bIn = wrapI32(opts.args?.[1] ?? ((rng() % 20) + 2));

    if (variant === 'nested_spans') {
      const len = 6 + (rng() % 10);
      const mulK = 2 + (rng() % 5);
      const source = `@no_alloc
@no_gc
export function entry(a: i32, b: i32): i32 {
  return withScratch((outer) => {
    const buf = outer.allocSpan<i32>(${len});
    for (let i: u32 = 0; i < buf.length; i++) {
      buf[i] = a + toI32(i) * ${mulK} - b;
    }
    const innerSum: i32 = withScratch((inner) => {
      const ro = inner.allocReadSpan<i32>(buf);
      const tmp = inner.allocSpan<u16>(ro.length);
      let s: i32 = 0;
      for (let j: u32 = 0; j < ro.length; j++) {
        tmp[j] = wrapU16(ro[j] + toI32(j));
        s = s + ro[j] + toI32(tmp[j]);
      }
      return s + toI32(ro.length);
    });
    buf[0] += innerSum;
    return buf[0] ^ buf[${len - 1}];
  });
}
`;
      const buf = new Array(len);
      for (let i = 0; i < len; i++) {
        buf[i] = wrapI32(wrapI32(aIn + Math.imul(i, mulK)) - bIn);
      }
      let s = 0;
      for (let j = 0; j < len; j++) {
        const t = wrapU16(wrapI32(buf[j] + j));
        s = wrapI32(wrapI32(s + buf[j]) + t);
      }
      const innerSum = wrapI32(s + len);
      buf[0] = wrapI32(buf[0] + innerSum);
      const ans = wrapI32(buf[0] ^ buf[len - 1]);
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'ok', returnKind: 'i32', i32: ans },
      };
    }

    if (variant === 'scratch_multi_scalar') {
      const len = 4 + (rng() % 6);
      const source = `@no_alloc
@no_gc
export function entry(a: i32, b: i32): i32 {
  return withScratch((arena) => {
    const s8 = arena.allocSpan<u8>(${len});
    const s16 = arena.allocSpan<i16>(${len});
    const s32 = arena.allocSpan<u32>(${len});
    const s64 = arena.allocSpan<f64>(${len});
    for (let i: u32 = 0; i < ${len}; i++) {
      s8[i] = wrapU8(a + toI32(i) * 17);
      s16[i] = wrapI16(b * 300 - toI32(i) * 13);
      s32[i] = wrapU32(a * 7 + b + toI32(i));
      s64[i] = toF64(a + toI32(i)) * 0.5 + 1.25;
    }
    let acc: i32 = 0;
    for (let i: u32 = 0; i < ${len}; i++) {
      s32[i] += toU32(s8[i]);
      acc = acc + toI32(s8[i]) + toI32(s16[i]) + wrapI32(s32[i]) + toI32(s64[i]);
    }
    return acc;
  });
}
`;
      let acc = 0;
      for (let i = 0; i < len; i++) {
        const v8 = wrapU8(wrapI32(aIn + Math.imul(i, 17)));
        const v16 = wrapI16(wrapI32(Math.imul(bIn, 300) - Math.imul(i, 13)));
        const v32 = wrapU32(wrapU32(wrapI32(Math.imul(aIn, 7) + bIn + i)) + v8);
        const v64 = Math.trunc((aIn + i) * 0.5 + 1.25) | 0;
        acc = wrapI32(wrapI32(wrapI32(wrapI32(acc + v8) + v16) + wrapI32(v32)) + v64);
      }
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'ok', returnKind: 'i32', i32: acc },
      };
    }

    if (variant === 'scratch_unwind_catch') {
      const k = 5 + (rng() % 20);
      const source = `export function entry(a: i32, b: i32): i32 {
  let caught: i32 = 0;
  try {
    withScratch((outer) => {
      const b1 = outer.allocSpan<u8>(512);
      b1[0] = wrapU8(a);
      withScratch((inner) => {
        const b2 = inner.allocSpan<i32>(64);
        b2[0] = a + b + ${k};
        if (b > 0) {
          throw b2[0];
        }
      });
    });
  } catch (e) {
    if (typeof e === "number") {
      caught = toI32(e);
    }
  }
  return withScratch((after) => {
    const r = after.allocSpan<i32>(4);
    r[0] = caught + ${k};
    r[1] = a - b;
    return r[0] + r[1];
  });
}
`;
      const caught = bIn > 0 ? wrapI32(wrapI32(aIn + bIn) + k) : 0;
      const ans = wrapI32(wrapI32(caught + k) + wrapI32(aIn - bIn));
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'ok', returnKind: 'i32', i32: ans },
      };
    }

    if (variant === 'scratch_oob_read') {
      const len = 3 + (rng() % 5);
      const source = `@no_alloc
@no_gc
export function entry(a: i32, b: i32): i32 {
  return withScratch((arena) => {
    const s = arena.allocSpan<i32>(${len});
    let acc: i32 = a;
    for (let i: u32 = 0; i <= ${len}; i++) {
      acc = acc + s[i];
    }
    return acc + b;
  });
}
`;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'trap', returnKind: 'i32', trapKind: 'bounds' },
      };
    }

    // scratch_oob_write
    const len = 3 + (rng() % 5);
    const over = 1 + (rng() % 4);
    const source = `@no_alloc
@no_gc
export function entry(a: i32, b: i32): i32 {
  return withScratch((arena) => {
    const s = arena.allocSpan<u32>(${len});
    s[${len + over}] = wrapU32(a + b);
    return wrapI32(s[0]);
  });
}
`;
    return {
      seed, category, variant: 'scratch_oob_write', entry, source, args: [aIn, bIn], returnKind: 'i32',
      oracle: { status: 'trap', returnKind: 'i32', trapKind: 'bounds' },
    };
  }

  if (category === 'vec_binary') {
    const variants = [
      'vec_strict_math',
      'quat_mat4_algebraic',
      'quat_mat4_full',
      'byte_codec_roundtrip',
      'byte_writer_oob',
      'byte_reader_oob',
    ];
    const variant = opts.variant ?? variants[rng() % variants.length];
    const aIn = wrapI32(opts.args?.[0] ?? ((rng() % 60) - 30));
    const bIn = wrapI32(opts.args?.[1] ?? ((rng() % 40) - 20));

    if (variant === 'vec_strict_math') {
      const useFmaEdge = (rng() % 2) === 0;
      const scaleK = (1 + (rng() % 5)) * 0.25;
      const tVal = (1 + (rng() % 3)) * 0.25;
      const source = `@no_alloc
@no_gc
export function entry(a: i32, b: i32): u32 {
  const fx: f32 = ${useFmaEdge ? 'u32BitsToF32(0x3F800001)' : 'toF32(a) * toF32(0.25) + toF32(0.5)'};
  const fy: f32 = ${useFmaEdge ? 'u32BitsToF32(0x3F7FFFFF)' : 'toF32(b) * toF32(0.25) - toF32(0.5)'};
  const nz: f32 = u32BitsToF32(0x80000000);
  const v2a = vec2f(fx, 1.0);
  const v2b = vec2f(fy, -1.0);
  const d2: f32 = vecDot(v2a, v2b);
  const v2c = vecClamp(vecLerp(vecScale(vecAdd(v2a, v2b), ${scaleK.toFixed(2)}), vec2f(2.0, -2.0), ${tVal.toFixed(2)}), vec2f(-4.0, -4.0), vec2f(4.0, 4.0));
  const v3a = vec3f(fx, fy, 0.5);
  const v3b = vec3f(0.25, -0.75, nz);
  const v3c = vecCross(vecSub(v3a, v3b), vecMul(v3a, vec3f(1.5, -1.0, 2.0)));
  const d3: f32 = vecDot(v3c, v3a);
  const v4 = vecAdd(vec4f(v2c.x, v2c.y, v3c.x, d2), vec4f(v3c.y, v3c.z, d3, nz));
  const d4: f32 = vecDot(v4, vec4f(1.0, -0.5, 0.25, 2.0));
  return f32ToU32Bits(d2) ^ f32ToU32Bits(d3) ^ f32ToU32Bits(d4) ^ f32ToU32Bits(v4.w);
}
`;
      const fx = useFmaEdge ? u32BitsToF32(0x3f800001) : f32Add(f32Mul(Math.fround(aIn), 0.25), 0.5);
      const fy = useFmaEdge ? u32BitsToF32(0x3f7fffff) : f32Sub(f32Mul(Math.fround(bIn), 0.25), 0.5);
      const nz = u32BitsToF32(0x80000000);
      const v2a = { x: fx, y: Math.fround(1.0) };
      const v2b = { x: fy, y: Math.fround(-1.0) };
      const d2 = vec2Dot(v2a, v2b);
      const v2c = vec2Clamp(
        vec2Lerp(vec2Scale(vec2Add(v2a, v2b), Math.fround(scaleK)), { x: 2.0, y: -2.0 }, Math.fround(tVal)),
        { x: -4.0, y: -4.0 },
        { x: 4.0, y: 4.0 },
      );
      const v3a = { x: fx, y: fy, z: Math.fround(0.5) };
      const v3b = { x: Math.fround(0.25), y: Math.fround(-0.75), z: nz };
      const v3c = vec3Cross(vec3Sub(v3a, v3b), vec3Mul(v3a, { x: 1.5, y: -1.0, z: 2.0 }));
      const d3 = vec3Dot(v3c, v3a);
      const v4 = vec4Add(
        { x: v2c.x, y: v2c.y, z: v3c.x, w: d2 },
        { x: v3c.y, y: v3c.z, z: d3, w: nz },
      );
      const d4 = vec4Dot(v4, { x: 1.0, y: -0.5, z: 0.25, w: 2.0 });
      const ans = (f32ToU32Bits(d2) ^ f32ToU32Bits(d3) ^ f32ToU32Bits(d4) ^ f32ToU32Bits(v4.w)) >>> 0;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'u32',
        oracle: { status: 'ok', returnKind: 'u32', u32: ans },
      };
    }

    if (variant === 'quat_mat4_algebraic') {
      const sx = (1 + (rng() % 4)) * 0.5;
      const sy = (1 + (rng() % 4)) * 0.5;
      const source = `@no_alloc
@no_gc
export function entry(a: i32, b: i32): u32 {
  const q0 = quatfIdentity();
  const q1 = quatMul(q0, q0);
  const rv = quatRotateVec3(q1, vec3f(toF32(a) * toF32(0.25), toF32(b) * toF32(0.5), 1.25));
  const trs = mat4fTRS(vec3f(toF32(a) * toF32(0.5), -1.5, toF32(b) * toF32(0.25)), q1, vec3f(${sx.toFixed(2)}, ${sy.toFixed(2)}, 1.0));
  const m = mat4Mul(mat4fIdentity(), mat4Transpose(trs));
  const p = mat4TransformVec4(m, vec4f(rv.x, rv.y, rv.z, 1.0));
  return f32ToU32Bits(p.x) ^ f32ToU32Bits(p.y) ^ f32ToU32Bits(p.z) ^ f32ToU32Bits(p.w);
}
`;
      const q0 = { x: 0.0, y: 0.0, z: 0.0, w: 1.0 };
      const q1 = quatMulJs(q0, q0);
      const rv = quatRotateVec3Js(q1, { x: f32Mul(Math.fround(aIn), 0.25), y: f32Mul(Math.fround(bIn), 0.5), z: Math.fround(1.25) });
      const trs = mat4fTrsJs(
        { x: f32Mul(Math.fround(aIn), 0.5), y: Math.fround(-1.5), z: f32Mul(Math.fround(bIn), 0.25) },
        q1,
        { x: Math.fround(sx), y: Math.fround(sy), z: Math.fround(1.0) },
      );
      const id = {
        c0: { x: 1, y: 0, z: 0, w: 0 },
        c1: { x: 0, y: 1, z: 0, w: 0 },
        c2: { x: 0, y: 0, z: 1, w: 0 },
        c3: { x: 0, y: 0, z: 0, w: 1 },
      };
      const m = mat4MulJs(id, mat4TransposeJs(trs));
      const p = mat4TransformVec4Js(m, { x: rv.x, y: rv.y, z: rv.z, w: 1.0 });
      const ans = (f32ToU32Bits(p.x) ^ f32ToU32Bits(p.y) ^ f32ToU32Bits(p.z) ^ f32ToU32Bits(p.w)) >>> 0;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'u32',
        oracle: { status: 'ok', returnKind: 'u32', u32: ans },
      };
    }

    if (variant === 'quat_mat4_full') {
      const fov = 1.0 + (rng() % 5) * 0.125;
      const tSlerp = (1 + (rng() % 3)) * 0.25;
      const source = `@no_alloc
@no_gc
export function entry(a: i32, b: i32): u32 {
  const angle: f32 = toF32((a & 31) + 1) * 0.05;
  const axis = vecNormalize(vec3f(0.5, 1.0, toF32((b & 7) - 3) * 0.25));
  const q = quatfFromAxisAngle(axis, angle);
  const qs = quatSlerp(quatfIdentity(), quatMul(q, quatfIdentity()), ${tSlerp.toFixed(2)});
  const trs = mat4fTRS(vec3f(toF32(a) * 0.25, 1.5, toF32(b) * -0.25), qs, vec3f(1.25, 0.75, 1.5));
  const persp = mat4fPerspective(${fov.toFixed(3)}, 1.5, 0.25, 64.0);
  const m = mat4Mul(persp, mat4Transpose(trs));
  const rv = quatRotateVec3(qs, vec3f(1.0, 2.0, -0.5));
  const p = mat4TransformVec4(m, vec4f(rv.x, rv.y, rv.z, 1.0));
  const len: f32 = vecLength(vec3f(p.x, p.y, p.z));
  return f32ToU32Bits(p.x) ^ f32ToU32Bits(p.y) ^ f32ToU32Bits(p.z) ^ f32ToU32Bits(len);
}
`;
      // Transcendental libm calls (`sin`/`cos`/`tan`/`acos`): verified bit-identically across all 4 tiers (oracle: null).
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'u32',
        oracle: null,
      };
    }

    if (variant === 'byte_codec_roundtrip') {
      const salt = 100 + (rng() % 5000);
      const source = `@no_alloc
@no_gc
export function entry(a: i32, b: i32): u32 {
  return withScratch((outer) => {
    const buf = outer.allocSpan<u8>(72);
    const bw = byteWriter(buf);
    bw.writeU8(wrapU8(a + 19));
    bw.writeI8(wrapI8(b - 7));
    bw.writeU16LE(wrapU16(a * 13 + ${salt}));
    bw.writeU16BE(wrapU16(b * 29 + ${salt}));
    bw.writeI16LE(wrapI16(a * 17 - b));
    bw.writeI16BE(wrapI16(b * 19 + a));
    bw.writeI32LE(a * 1001 + ${salt});
    bw.writeI32BE(b * 2003 - ${salt});
    bw.writeU32LE(wrapU32((a << 3) ^ ${salt}));
    bw.writeU32BE(wrapU32((b << 2) ^ (${salt} * 3)));
    bw.writeI64LE(toI64(a) * toI64(100000) + toI64(${salt}));
    bw.writeU64BE(toU64(wrapU32(b + 500)) + toU64(9000000));
    bw.writeF32LE(toF32(a) * toF32(0.5) + toF32(0.25));
    bw.writeF32BE(toF32(b) * toF32(-0.25) + toF32(1.5));
    bw.writeF64LE(toF64(a + b) * 0.125 - 2.5);
    bw.writeF64BE(toF64(a - b) * 0.25 + 3.5);
    const remW: u32 = bw.remaining;

    return withScratch((inner) => {
      const ro = inner.allocReadSpan<u8>(buf);
      const br = byteReader(ro);
      const r0: u32 = toU32(br.readU8());
      const r1: u32 = wrapU32(toI32(br.readI8()));
      const r2: u32 = toU32(br.readU16LE());
      const r3: u32 = toU32(br.readU16BE());
      const r4: u32 = wrapU32(toI32(br.readI16LE()));
      const r5: u32 = wrapU32(toI32(br.readI16BE()));
      const r6: u32 = wrapU32(br.readI32LE());
      const r7: u32 = wrapU32(br.readI32BE());
      const r8: u32 = br.readU32LE();
      const r9: u32 = br.readU32BE();
      const r10: u32 = wrapU32(br.readI64LE());
      const r11: u32 = wrapU32(br.readU64BE());
      const r12: u32 = f32ToU32Bits(br.readF32LE());
      const r13: u32 = f32ToU32Bits(br.readF32BE());
      const r14: u32 = wrapU32(f64ToU64Bits(br.readF64LE()));
      const r15: u32 = wrapU32(f64ToU64Bits(br.readF64BE()));
      br.seek(2);
      const rSeek: u32 = toU32(br.readU16LE()) + br.offset + br.remaining + remW;
      return (((r0 ^ r1 ^ r2 ^ r3 ^ r4 ^ r5) + (r6 ^ r7 ^ r8 ^ r9)) ^ (r10 ^ r11 ^ r12 ^ r13 ^ r14 ^ r15 ^ rSeek));
    });
  });
}
`;
      const raw = new ArrayBuffer(72);
      const dv = new DataView(raw);
      let off = 0;
      dv.setUint8(off, wrapU8(wrapI32(aIn + 19))); off += 1;
      dv.setInt8(off, wrapI8(wrapI32(bIn - 7))); off += 1;
      dv.setUint16(off, wrapU16(wrapI32(Math.imul(aIn, 13) + salt)), true); off += 2;
      dv.setUint16(off, wrapU16(wrapI32(Math.imul(bIn, 29) + salt)), false); off += 2;
      dv.setInt16(off, wrapI16(wrapI32(Math.imul(aIn, 17) - bIn)), true); off += 2;
      dv.setInt16(off, wrapI16(wrapI32(Math.imul(bIn, 19) + aIn)), false); off += 2;
      dv.setInt32(off, wrapI32(Math.imul(aIn, 1001) + salt), true); off += 4;
      dv.setInt32(off, wrapI32(Math.imul(bIn, 2003) - salt), false); off += 4;
      dv.setUint32(off, wrapU32(wrapI32((aIn << 3) ^ salt)), true); off += 4;
      dv.setUint32(off, wrapU32(wrapI32((bIn << 2) ^ Math.imul(salt, 3))), false); off += 4;
      dv.setBigInt64(off, wrapI64(BigInt(aIn) * 100000n + BigInt(salt)), true); off += 8;
      dv.setBigUint64(off, wrapU64(BigInt(wrapU32(wrapI32(bIn + 500))) + 9000000n), false); off += 8;
      dv.setFloat32(off, f32Add(f32Mul(Math.fround(aIn), 0.5), 0.25), true); off += 4;
      dv.setFloat32(off, f32Add(f32Mul(Math.fround(bIn), -0.25), 1.5), false); off += 4;
      dv.setFloat64(off, wrapI32(aIn + bIn) * 0.125 - 2.5, true); off += 8;
      dv.setFloat64(off, wrapI32(aIn - bIn) * 0.25 + 3.5, false); off += 8;
      const remW = (72 - off) >>> 0;

      let roff = 0;
      const r0 = dv.getUint8(roff) >>> 0; roff += 1;
      const r1 = wrapU32(dv.getInt8(roff)); roff += 1;
      const r2 = dv.getUint16(roff, true) >>> 0; roff += 2;
      const r3 = dv.getUint16(roff, false) >>> 0; roff += 2;
      const r4 = wrapU32(dv.getInt16(roff, true)); roff += 2;
      const r5 = wrapU32(dv.getInt16(roff, false)); roff += 2;
      const r6 = wrapU32(dv.getInt32(roff, true)); roff += 4;
      const r7 = wrapU32(dv.getInt32(roff, false)); roff += 4;
      const r8 = dv.getUint32(roff, true) >>> 0; roff += 4;
      const r9 = dv.getUint32(roff, false) >>> 0; roff += 4;
      const r10 = Number(BigInt.asUintN(32, dv.getBigInt64(roff, true))) >>> 0; roff += 8;
      const r11 = Number(BigInt.asUintN(32, dv.getBigUint64(roff, false))) >>> 0; roff += 8;
      const r12 = f32ToU32Bits(dv.getFloat32(roff, true)); roff += 4;
      const r13 = f32ToU32Bits(dv.getFloat32(roff, false)); roff += 4;
      const r14 = Number(BigInt.asUintN(32, f64ToU64Bits(dv.getFloat64(roff, true)))) >>> 0; roff += 8;
      const r15 = Number(BigInt.asUintN(32, f64ToU64Bits(dv.getFloat64(roff, false)))) >>> 0; roff += 8;
      const seekVal = dv.getUint16(2, true) >>> 0;
      const rSeek = (seekVal + 4 + 68 + remW) >>> 0;
      const lhs = (((r0 ^ r1 ^ r2 ^ r3 ^ r4 ^ r5) >>> 0) + ((r6 ^ r7 ^ r8 ^ r9) >>> 0)) >>> 0;
      const rhs = (r10 ^ r11 ^ r12 ^ r13 ^ r14 ^ r15 ^ rSeek) >>> 0;
      const ans = (lhs ^ rhs) >>> 0;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'u32',
        oracle: { status: 'ok', returnKind: 'u32', u32: ans },
      };
    }

    if (variant === 'byte_writer_oob') {
      const cap = 5 + (rng() % 3); // 5..7 bytes -> 4B write fits, second 4B write traps r01-t-bounds
      const source = `@no_alloc
@no_gc
export function entry(a: i32, b: i32): i32 {
  return withScratch((arena) => {
    const buf = arena.allocSpan<u8>(${cap});
    const bw = byteWriter(buf);
    bw.writeU32LE(wrapU32(a));
    bw.writeU32BE(wrapU32(b));
    return 0;
  });
}
`;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'trap', returnKind: 'i32', trapKind: 'bounds' },
      };
    }

    // byte_reader_oob (alternates read OOB and seek OOB)
    const seekOob = (rng() % 2) === 0;
    const cap = 4 + (rng() % 3);
    const source = seekOob
      ? `@no_alloc
@no_gc
export function entry(a: i32, b: i32): u32 {
  return withScratch((arena) => {
    const buf = arena.allocSpan<u8>(${cap});
    buf[0] = wrapU8(a + b);
    const br = byteReader(buf);
    br.seek(${cap + 2});
    return br.offset;
  });
}
`
      : `@no_alloc
@no_gc
export function entry(a: i32, b: i32): u32 {
  return withScratch((arena) => {
    const buf = arena.allocSpan<u8>(${cap});
    const bw = byteWriter(buf);
    bw.writeU32LE(wrapU32(a ^ b));
    const ro = arena.allocReadSpan<u8>(buf);
    const br = byteReader(ro);
    const first: u32 = toU32(br.readU16LE());
    return first + wrapU32(br.readU64BE());
  });
}
`;
    return {
      seed, category, variant: 'byte_reader_oob', entry, source, args: [aIn, bIn], returnKind: 'u32',
      oracle: { status: 'trap', returnKind: 'u32', trapKind: 'bounds' },
    };
  }

  // category === 'bounded_loops' (E3 generalized start-offset bounded loops + bounds-elision + OOB traps)
  const variants = ['start_offset_span', 'start_offset_f32_simd', 'start_offset_scratch', 'start_offset_oob_trap'];
  const variant = opts.variant ?? variants[rng() % variants.length];
  const aIn = wrapI32(opts.args?.[0] ?? (12 + (rng() % 12)));
  const bIn = wrapI32(opts.args?.[1] ?? (1 + (rng() % 6)));

  if (variant === 'start_offset_span') {
    const len = 14 + (rng() % 10);
    const startOff = 1 + (rng() % 6);
    const endOff = Math.min(len, startOff + 3 + (rng() % 8));
    const source = `function sumTail(s: ReadSpan<u32>, start: u32): u32 {
  let acc: u32 = 0;
  for (let i: u32 = start; i < s.length; i++) {
    acc = acc + s[i];
  }
  return acc;
}

function scaleRange(dst: Span<u32>, src: ReadSpan<u32>, start: u32, end: u32, bias: u32): u32 {
  let acc: u32 = 0;
  for (let i: u32 = start; i < end; i++) {
    const v: u32 = dst[i] + src[i] + bias;
    dst[i] = v;
    acc = acc + v;
  }
  return acc;
}

export function entry(a: i32, b: i32): u32 {
  const dst: u32[] = [];
  const src: u32[] = [];
  for (let k: i32 = 0; k < ${len}; k++) {
    dst.push(wrapU32(k * 3 + a));
    src.push(wrapU32(k * 5 + b));
  }
  const s1: u32 = scaleRange(mutSpan(dst, 0, dst.length), readSpan(src, 0, src.length), ${startOff}, ${endOff}, wrapU32(b));
  const s2: u32 = sumTail(readSpan(dst, 0, dst.length), ${startOff});
  return s1 ^ s2;
}
`;
    const dst = [];
    const src = [];
    for (let k = 0; k < len; k++) {
      dst.push(wrapU32(wrapI32(Math.imul(k, 3) + aIn)));
      src.push(wrapU32(wrapI32(Math.imul(k, 5) + bIn)));
    }
    const bias = wrapU32(bIn);
    let s1 = 0;
    for (let i = startOff; i < endOff; i++) {
      const v = wrapU32(wrapU32(dst[i] + src[i]) + bias);
      dst[i] = v;
      s1 = wrapU32(s1 + v);
    }
    let s2 = 0;
    for (let i = startOff; i < len; i++) {
      s2 = wrapU32(s2 + dst[i]);
    }
    const ans = (s1 ^ s2) >>> 0;
    return {
      seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'u32',
      oracle: { status: 'ok', returnKind: 'u32', u32: ans },
    };
  }

  if (variant === 'start_offset_f32_simd') {
    const len = 18 + (rng() % 10);
    const startOff = 1 + (rng() % 5);
    const endOff = Math.min(len, startOff + 9 + (rng() % 8));
    const source = `function integrateSubrange(dst: Span<f32>, src: ReadSpan<f32>, start: u32, end: u32, dt: f32): f32 {
  let acc: f32 = 0.0;
  for (let i: u32 = start; i < end; i++) {
    const v: f32 = dst[i] + src[i] * dt;
    dst[i] = v;
    acc = acc + v;
  }
  return acc;
}

export function entry(a: i32, b: i32): f32 {
  const dst: f32[] = [];
  const src: f32[] = [];
  const dt: f32 = u32BitsToF32(0x3F800001);
  for (let k: i32 = 0; k < ${len}; k++) {
    if (k === ${startOff}) {
      dst.push(u32BitsToF32(0xBF800002));
      src.push(u32BitsToF32(0x3F800001));
    } else {
      dst.push(toF32(k + a) * toF32(0.25));
      src.push(toF32(k - b) * toF32(0.125));
    }
  }
  return integrateSubrange(mutSpan(dst, 0, dst.length), readSpan(src, 0, src.length), ${startOff}, ${endOff}, dt);
}
`;
    const dst = [];
    const src = [];
    const dt = u32BitsToF32(0x3f800001);
    for (let k = 0; k < len; k++) {
      if (k === startOff) {
        dst.push(u32BitsToF32(0xbf800002));
        src.push(u32BitsToF32(0x3f800001));
      } else {
        dst.push(f32Mul(Math.fround(wrapI32(k + aIn)), 0.25));
        src.push(f32Mul(Math.fround(wrapI32(k - bIn)), 0.125));
      }
    }
    let acc = Math.fround(0.0);
    for (let i = startOff; i < endOff; i++) {
      const v = f32Add(dst[i], f32Mul(src[i], dt));
      dst[i] = v;
      acc = f32Add(acc, v);
    }
    return {
      seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'f32',
      oracle: { status: 'ok', returnKind: 'f32', f32Bits: f32ToHex(acc) },
    };
  }

  if (variant === 'start_offset_scratch') {
    const len = 12 + (rng() % 10);
    const startOff = 2 + (rng() % 5);
    const endOff = Math.min(len, startOff + 4 + (rng() % 6));
    const source = `@no_alloc
@no_gc
export function entry(a: i32, b: i32): i32 {
  return withScratch((arena) => {
    const xs = arena.allocSpan<i32>(${len});
    for (let k: u32 = 0; k < xs.length; k++) {
      xs[k] = a + toI32(k) * 7 - b;
    }
    const ro = arena.allocReadSpan<i32>(xs);
    let sum: i32 = 0;
    for (let i: u32 = ${startOff}; i < ${endOff}; i++) {
      sum = sum + ro[i];
    }
    for (let j: u32 = ${startOff}; j < xs.length; j++) {
      xs[j] = xs[j] + 1;
      sum = sum + xs[j];
    }
    return sum;
  });
}
`;
    const xs = new Array(len);
    for (let k = 0; k < len; k++) {
      xs[k] = wrapI32(wrapI32(aIn + Math.imul(k, 7)) - bIn);
    }
    let sum = 0;
    for (let i = startOff; i < endOff; i++) sum = wrapI32(sum + xs[i]);
    for (let j = startOff; j < len; j++) {
      xs[j] = wrapI32(xs[j] + 1);
      sum = wrapI32(sum + xs[j]);
    }
    return {
      seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
      oracle: { status: 'ok', returnKind: 'i32', i32: sum },
    };
  }

  // start_offset_oob_trap: alternates negative signed start (`i32`) vs `end > s.length` (`u32`)
  const negStart = (rng() % 2) === 0;
  const len = 6 + (rng() % 6);
  const source = negStart
    ? `function sumRangeI32(s: ReadSpan<i32>, start: i32, end: i32): i32 {
  let acc: i32 = 0;
  for (let i: i32 = start; i < end; i++) {
    acc = acc + s[i];
  }
  return acc;
}
export function entry(a: i32, b: i32): i32 {
  const arr: i32[] = [];
  for (let k: i32 = 0; k < ${len}; k++) arr.push(k + a + b);
  return sumRangeI32(readSpan(arr, 0, arr.length), -1, ${len - 1});
}
`
    : `function sumRangeU32(s: ReadSpan<u32>, start: u32, end: u32): u32 {
  let acc: u32 = 0;
  for (let i: u32 = start; i < end; i++) {
    acc = acc + s[i];
  }
  return acc;
}
export function entry(a: i32, b: i32): i32 {
  const arr: u32[] = [];
  for (let k: i32 = 0; k < ${len}; k++) arr.push(wrapU32(k + a + b));
  return wrapI32(sumRangeU32(readSpan(arr, 0, arr.length), 2, ${len + 3}));
}
`;
  return {
    seed, category, variant: 'start_offset_oob_trap', entry, source, args: [aIn, bIn], returnKind: 'i32',
    oracle: { status: 'trap', returnKind: 'i32', trapKind: 'bounds' },
  };
}
