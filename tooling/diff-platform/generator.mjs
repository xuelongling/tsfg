// SPDX-License-Identifier: MIT
// R08 Seeded Core IR / tsfg Dialect + Real R01 TypeScript Program Generator,
// Independent Semantic Oracle, and R05 TSFGR05B Binary Bytecode Encoder
// for 5-way Cross-Backend Differential Testing.
import { createHash } from 'node:crypto';
import { functionId, sha256, WINDOWS_X64_TARGET } from '../../compiler/tsfg-identity.mjs';
import { E1_E3_DIFFERENTIAL_CATEGORIES, generateE1E3TsProgram } from './e1-e3-generators.mjs';

function makeRng(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0);
  };
}

const f64Buf = new ArrayBuffer(8);
const f64View = new DataView(f64Buf);
const f32Buf = new ArrayBuffer(4);
const f32View = new DataView(f32Buf);
const CANON_NAN_HEX = '7ff8000000000000';
const CANON_F32_NAN_HEX = '7fc00000';

export function f64HexToNum(hex) {
  f64View.setBigUint64(0, BigInt('0x' + hex), true);
  return f64View.getFloat64(0, true);
}

export function numToCanonF64Hex(n) {
  if (Number.isNaN(n)) return CANON_NAN_HEX;
  f64View.setFloat64(0, n, true);
  return f64View.getBigUint64(0, true).toString(16).padStart(16, '0');
}

export function numToCanonF32Hex(n) {
  const f = Math.fround(n);
  if (Number.isNaN(f)) return CANON_F32_NAN_HEX;
  f32View.setFloat32(0, f, true);
  return f32View.getUint32(0, true).toString(16).padStart(8, '0');
}

export function strToUtf16Units(s) {
  const out = [];
  for (let i = 0; i < s.length; i++) out.push(s.charCodeAt(i));
  return out;
}

const wrapI8 = (x) => ((x << 24) >> 24);
const wrapU8 = (x) => (x & 0xff) >>> 0;
const wrapI16 = (x) => ((x << 16) >> 16);
const wrapU16 = (x) => (x & 0xffff) >>> 0;
const wrapI32 = (x) => (x | 0);
const wrapU32 = (x) => (x >>> 0);
const wrapI64 = (x) => BigInt.asIntN(64, BigInt(x));
const wrapU64 = (x) => BigInt.asUintN(64, BigInt(x));

/**
 * Generate a deterministic `tsfg` dialect program (i32 or strict f64) from a numeric seed.
 */
export function generateSeededProgram(seed, opts = {}) {
  const kind = opts.kind ?? (seed % 3 === 0 ? 'f64' : 'i32');
  const rng = makeRng(seed);
  const length = opts.length ?? (4 + (rng() % 8));
  const fnName = `diff_fn_s${seed}_${kind}`;
  /** @type {Array<any>} */
  const ops = [{ op: 'tsfg.fuel', attrs: { event: 'entry' }, operands: [] }];

  if (kind === 'i32') {
    const live = ['a', 'b'];
    const i32Ops = ['tsfg.add_i32', 'tsfg.sub_i32', 'tsfg.mul_i32', 'tsfg.div_i32', 'tsfg.rem_i32'];
    for (let i = 0; i < length; i++) {
      const rName = `v${i}`;
      const choice = rng() % 6;
      if (choice === 0) {
        const vals = [0, 1, -1, 7, -13, 42, 2147483647, -2147483648];
        ops.push({ op: 'tsfg.const_i32', result: rName, type: 'i32', attrs: { value: vals[rng() % vals.length] }, operands: [] });
      } else {
        const opName = i32Ops[rng() % i32Ops.length];
        const l = live[rng() % live.length];
        const r = live[rng() % live.length];
        ops.push({ op: opName, result: rName, type: 'i32', attrs: {}, operands: [l, r] });
      }
      live.push(rName);
    }
    ops.push({ op: 'tsfg.return', operands: [live[live.length - 1]] });
  } else {
    const live = ['a', 'b'];
    const fOps = ['tsfg.add_f64', 'tsfg.sub_f64', 'tsfg.mul_f64', 'tsfg.div_f64'];
    const interestingHex = [
      '0000000000000000', // +0.0
      '8000000000000000', // -0.0
      '3ff0000000000000', // 1.0
      '3ff8000000000000', // 1.5
      '0000000000000001', // min subnormal
      '7ff0000000000000', // +Inf
    ];
    for (let i = 0; i < length; i++) {
      const rName = `f${i}`;
      if (rng() % 4 === 0) {
        ops.push({ op: 'tsfg.const_f64', result: rName, type: 'f64', attrs: { bits: interestingHex[rng() % interestingHex.length] }, operands: [] });
      } else {
        const opName = fOps[rng() % fOps.length];
        const l = live[rng() % live.length];
        const r = live[rng() % live.length];
        ops.push({ op: opName, result: rName, type: 'f64', attrs: {}, operands: [l, r] });
      }
      live.push(rName);
    }
    ops.push({ op: 'tsfg.return', operands: [live[live.length - 1]] });
  }

  return {
    abiHash: sha256(`r08-diff-abi-${seed}`),
    functions: [
      {
        functionId: functionId('/src/diff.ts', fnName, kind, [kind, kind]),
        name: fnName,
        ops,
        params: [
          { name: 'a', type: kind },
          { name: 'b', type: kind },
        ],
        returnType: kind,
      },
    ],
    kind,
    seed,
    target: WINDOWS_X64_TARGET.target,
  };
}

/**
 * Independent Semantic Oracle directly evaluating the language specification
 * (wrapping i32, INT32_MIN/-1 trap, INT32_MIN%-1==0, strict IEEE f64 + canonical quiet NaN).
 */
export function evalIndependentOracle(mod, arg0, arg1) {
  const fn = mod.functions[0];
  const env = new Map([['a', arg0], ['b', arg1]]);

  for (const op of fn.ops) {
    if (op.op === 'tsfg.fuel') continue;
    if (op.op === 'tsfg.const_i32') {
      env.set(op.result, op.attrs.value | 0);
    } else if (op.op === 'tsfg.const_f64') {
      env.set(op.result, op.attrs.bits);
    } else if (op.op === 'tsfg.add_i32') {
      env.set(op.result, (env.get(op.operands[0]) + env.get(op.operands[1])) | 0);
    } else if (op.op === 'tsfg.sub_i32') {
      env.set(op.result, (env.get(op.operands[0]) - env.get(op.operands[1])) | 0);
    } else if (op.op === 'tsfg.mul_i32') {
      env.set(op.result, Math.imul(env.get(op.operands[0]), env.get(op.operands[1])));
    } else if (op.op === 'tsfg.div_i32') {
      const l = env.get(op.operands[0]);
      const r = env.get(op.operands[1]);
      if (r === 0) return { kind: 'i32', trap: 3, value: 0 };
      env.set(op.result, (l === -2147483648 && r === -1) ? -2147483648 : (Math.trunc(l / r) | 0));
    } else if (op.op === 'tsfg.rem_i32') {
      const l = env.get(op.operands[0]);
      const r = env.get(op.operands[1]);
      if (r === 0) return { kind: 'i32', trap: 14, value: 0 };
      env.set(op.result, l === -2147483648 && r === -1 ? 0 : (l % r) | 0);
    } else if (op.op === 'tsfg.add_f64' || op.op === 'tsfg.sub_f64' || op.op === 'tsfg.mul_f64' || op.op === 'tsfg.div_f64') {
      const l = f64HexToNum(env.get(op.operands[0]));
      const r = f64HexToNum(env.get(op.operands[1]));
      const out = op.op === 'tsfg.add_f64' ? l + r : op.op === 'tsfg.sub_f64' ? l - r : op.op === 'tsfg.mul_f64' ? l * r : l / r;
      env.set(op.result, numToCanonF64Hex(out));
    } else if (op.op === 'tsfg.return') {
      const v = env.get(op.operands[0]);
      return fn.returnType === 'f64' ? { bits: v, kind: 'f64', trap: 0 } : { kind: 'i32', trap: 0, value: v | 0 };
    }
  }
  throw new Error('oracle: function fell off end without tsfg.return');
}

/**
 * Compile a generated R08 `tsfg` dialect program directly to R05 `TSFGR05B` binary bytecode
 * so the exact same program executes on BOTH R05 Zig VM (unfused/fused) AND R07 AOT DLL (`/O0`/`/O2`).
 */
export function encodeDialectToR05Bytecode(mod) {
  const fn = mod.functions[0];
  const regMap = new Map([['a', 0], ['b', 1]]);
  let nextReg = 2;
  const f64Pool = [];
  const f64Map = new Map();
  const internF64 = (hex) => {
    if (f64Map.has(hex)) return f64Map.get(hex);
    const idx = f64Pool.length;
    f64Pool.push(BigInt('0x' + hex));
    f64Map.set(hex, idx);
    return idx;
  };
  const getR = (name) => {
    if (!regMap.has(name)) regMap.set(name, nextReg++);
    return regMap.get(name);
  };

  const OP = {
    fuel: 1, const_i32: 2, const_f64: 6, add_i32: 10, sub_i32: 11, mul_i32: 12,
    div_i32: 13, rem_i32: 14, add_f64: 26, sub_f64: 27, mul_f64: 28, div_f64: 29, ret: 36,
  };

  const ops = [];
  let spanPos = 1;
  for (const op of fn.ops) {
    const start = spanPos;
    const end = spanPos + 4;
    spanPos += 5;
    if (op.op === 'tsfg.fuel') {
      ops.push({ a: 1, b: 0, dst: 0, end, imm32: 0, op: OP.fuel, start });
    } else if (op.op === 'tsfg.const_i32') {
      ops.push({ a: 0, b: 0, dst: getR(op.result), end, imm32: op.attrs.value | 0, op: OP.const_i32, start });
    } else if (op.op === 'tsfg.const_f64') {
      ops.push({ a: 0, b: 0, dst: getR(op.result), end, imm32: internF64(op.attrs.bits), op: OP.const_f64, start });
    } else if (op.op === 'tsfg.return') {
      ops.push({ a: getR(op.operands[0]), b: 0, dst: 0, end, imm32: 0, op: OP.ret, start });
    } else {
      const code = OP[op.op.slice(5)];
      ops.push({ a: getR(op.operands[0]), b: getR(op.operands[1]), dst: getR(op.result), end, imm32: 0, op: code, start });
    }
  }

  const shaRaw = (s) => createHash('sha256').update(s).digest();
  const chunks = [shaRaw('r08-mod'), shaRaw(mod.abiHash), shaRaw('r08-schema')];
  const u16 = (v) => { const b = Buffer.alloc(2); b.writeUInt16LE(v, 0); chunks.push(b); };
  const u32 = (v) => { const b = Buffer.alloc(4); b.writeUInt32LE(v >>> 0, 0); chunks.push(b); };
  const i32 = (v) => { const b = Buffer.alloc(4); b.writeInt32LE(v | 0, 0); chunks.push(b); };
  const u64 = (v) => { const b = Buffer.alloc(8); b.writeBigUInt64LE(BigInt.asUintN(64, BigInt(v)), 0); chunks.push(b); };

  u64(1n); // code_version
  u16(0); // global_count
  u16(0); // caps
  u16(f64Pool.length);
  for (const bits of f64Pool) u64(bits);
  u16(1); // fn_count
  chunks.push(shaRaw(fn.functionId));
  u16(2); // param_count
  u16(nextReg); // reg_count
  u64(0n); // ref_reg_mask
  u16(0); // handlers
  u32(ops.length);
  for (const o of ops) {
    chunks.push(Buffer.from([o.op, 0]));
    u16(o.dst); u16(o.a); u16(o.b); i32(o.imm32); u32(o.start); u32(o.end);
  }

  const payload = Buffer.concat(chunks);
  const digest = shaRaw(payload);
  const hdr = Buffer.alloc(16);
  hdr.write('TSFGR05B', 0, 'ascii');
  hdr.writeUInt32LE(1, 8);
  hdr.writeUInt32LE(48 + payload.length, 12);
  return Buffer.concat([hdr, digest, payload]);
}

// ============================================================================
// Real R01 TypeScript 5-Way Differential Program Generator & Reference Oracle
// Covers: scalars (i8..i64, u8..u64, f32, f64), classes/methods/@value,
// closures, arrays/ReadSpan/for..of, strings, exceptions vs traps, control flow,
// plus E1 `scratch_arena`, E2 `vec_binary`, and E3 `bounded_loops`.
// ============================================================================
export const TS_DIFFERENTIAL_CATEGORIES = Object.freeze([
  'scalars',
  'classes',
  'closures',
  'arrays',
  'strings',
  'exceptions_traps',
  'control_flow',
  ...E1_E3_DIFFERENTIAL_CATEGORIES,
]);

/**
 * Generate a deterministic real R01 TypeScript program + exact independent R01 reference oracle.
 * @param {number} seed
 * @param {{ category?: string, variant?: string, args?: Array<number|string> }} [opts]
 */
export function generateSeededTsProgram(seed, opts = {}) {
  const rng = makeRng(seed);
  const category = opts.category ?? TS_DIFFERENTIAL_CATEGORIES[rng() % TS_DIFFERENTIAL_CATEGORIES.length];
  const entry = 'entry';

  if (E1_E3_DIFFERENTIAL_CATEGORIES.includes(category)) {
    return generateE1E3TsProgram(seed, rng, category, opts);
  }

  if (category === 'scalars') {
    const variant = opts.variant ?? ['mixed_int_float', 'strict_f64', 'strict_f32', 'wide_i64'][rng() % 4];
    const aIn = wrapI32(opts.args?.[0] ?? ((rng() % 200) - 100));
    const bIn = wrapI32(opts.args?.[1] ?? (((rng() % 30) + 1) * (rng() % 2 === 0 ? 1 : -1)));

    if (variant === 'strict_f64') {
      const k1 = ((rng() % 7) - 3) * 0.25;
      const k2 = ((rng() % 5) + 1) * 0.5;
      const makeNan = (rng() % 3) === 0;
      const source = makeNan
        ? `export function entry(a: i32, b: i32): f64 {
  const x: f64 = toF64(a) * ${k1.toFixed(2)};
  const z: f64 = x - x;
  const nanv: f64 = z / z;
  const y: f64 = toF64(b) + ${k2.toFixed(2)};
  return nanv + y;
}
`
        : `export function entry(a: i32, b: i32): f64 {
  const fa: f64 = toF64(a) + ${k1.toFixed(2)};
  const fb: f64 = toF64(b) + ${k2.toFixed(2)};
  const prod: f64 = fa * fb;
  const sum: f64 = prod + 0.125;
  return sum / 2.0;
}
`;
      const oracle = (() => {
        if (makeNan) {
          return { status: 'ok', returnKind: 'f64', f64Bits: CANON_NAN_HEX };
        }
        const fa = aIn + k1;
        const fb = bIn + k2;
        const prod = fa * fb;
        const sum = prod + 0.125;
        return { status: 'ok', returnKind: 'f64', f64Bits: numToCanonF64Hex(sum / 2.0) };
      })();
      return { seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'f64', oracle };
    }

    if (variant === 'strict_f32') {
      const c1 = ((rng() % 9) - 4) * 0.5;
      const c2 = ((rng() % 5) + 1) * 0.25;
      const source = `export function entry(a: i32, b: i32): f32 {
  const x: f32 = toF32(a) + toF32(${c1.toFixed(2)});
  const y: f32 = toF32(b) + toF32(${c2.toFixed(2)});
  const p: f32 = x * y;
  return p - toF32(0.75);
}
`;
      const x = Math.fround(Math.fround(aIn) + Math.fround(c1));
      const y = Math.fround(Math.fround(bIn) + Math.fround(c2));
      const p = Math.fround(x * y);
      const r = Math.fround(p - Math.fround(0.75));
      const oracle = { status: 'ok', returnKind: 'f32', f32Bits: numToCanonF32Hex(r) };
      return { seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'f32', oracle };
    }

    if (variant === 'wide_i64') {
      const mulK = 100000 + (rng() % 9000);
      const addK = 5000000000 + (rng() % 100000);
      const source = `export function entry(a: i32, b: i32): i64 {
  const x: i64 = toI64(a) * toI64(${mulK});
  const y: i64 = toI64(b) + toI64(${addK});
  const d: i64 = toI64(${(rng() % 7) + 2});
  const q: i64 = (x + y) / d;
  const r: i64 = (x - y) % d;
  return q + r;
}
`;
      const dMatch = source.match(/const d: i64 = toI64\((\d+)\)/);
      const dv = BigInt(dMatch[1]);
      const x = wrapI64(BigInt(aIn) * BigInt(mulK));
      const y = wrapI64(BigInt(bIn) + BigInt(addK));
      const q = wrapI64(wrapI64(x + y) / dv);
      const r = wrapI64(wrapI64(x - y) % dv);
      const ans = wrapI64(q + r);
      const oracle = { status: 'ok', returnKind: 'i64', i64: ans.toString() };
      return { seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i64', oracle };
    }

    if (variant === 'math_nan') {
      const source = `export function entry(a: i32, b: i32): f64 {
  const zero: f64 = toF64(a - a);
  const nanv: f64 = zero / zero;
  const x: f64 = Math.min(nanv, toF64(b));
  const y: f64 = Math.max(toF64(b), nanv);
  return x + y;
}
`;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'f64',
        oracle: { status: 'ok', returnKind: 'f64', f64Bits: CANON_NAN_HEX },
      };
    }

    // Default `mixed_int_float`: exercises ALL scalar widths i8, u8, i16, u16, i32, u32, i64, u64, f32, f64!
    const sh = 1 + (rng() % 5);
    const uDiv = 2 + (rng() % 7);
    const source = `export function entry(a: i32, b: i32): i32 {
  const s8: i8 = wrapI8(a + 120);
  const z8: u8 = wrapU8(b + 250);
  const s16: i16 = wrapI16(a * 400 + b);
  const z16: u16 = wrapU16(b * 900 + 65000);
  const u32v: u32 = wrapU32(a) + 4000000000;
  const uq: u32 = u32v / ${uDiv};
  const ur: u32 = u32v % ${uDiv};
  const w64: i64 = toI64(a) * toI64(100000) + toI64(b);
  const u64v: u64 = toU64(uq) + toU64(5000000000);
  const f32v: f32 = toF32(a) * toF32(1.5) + toF32(0.5);
  const f64v: f64 = toF64(b) * 2.25 - 0.5;
  let acc: i32 = toI32(s8) + toI32(z8) + toI32(s16) + toI32(z16);
  acc = acc + wrapI32(uq) + wrapI32(ur);
  acc = acc + ((a << ${sh}) ^ (b >> 1));
  if (w64 > toI64(0)) { acc = acc + 11; }
  if (u64v > toU64(5000000000)) { acc = acc + 17; }
  if (f32v > toF32(0.0)) { acc = acc + 23; }
  if (f64v > 0.0) { acc = acc + 29; }
  return acc;
}
`;
    const s8 = wrapI8(wrapI32(aIn + 120));
    const z8 = wrapU8(wrapI32(bIn + 250));
    const s16 = wrapI16(wrapI32(Math.imul(aIn, 400) + bIn));
    const z16 = wrapU16(wrapI32(Math.imul(bIn, 900) + 65000));
    const u32v = wrapU32(wrapU32(aIn) + 4000000000);
    const uq = wrapU32(Math.floor(u32v / uDiv));
    const ur = wrapU32(u32v % uDiv);
    const w64 = wrapI64(BigInt(aIn) * 100000n + BigInt(bIn));
    const u64v = wrapU64(BigInt(uq) + 5000000000n);
    const f32v = Math.fround(Math.fround(Math.fround(aIn) * Math.fround(1.5)) + Math.fround(0.5));
    const f64v = (bIn * 2.25) - 0.5;
    let acc = wrapI32(wrapI32(wrapI32(s8 + z8) + s16) + z16);
    acc = wrapI32(wrapI32(acc + wrapI32(uq)) + wrapI32(ur));
    acc = wrapI32(acc + wrapI32((aIn << sh) ^ (bIn >> 1)));
    if (w64 > 0n) acc = wrapI32(acc + 11);
    if (u64v > 5000000000n) acc = wrapI32(acc + 17);
    if (f32v > Math.fround(0.0)) acc = wrapI32(acc + 23);
    if (f64v > 0.0) acc = wrapI32(acc + 29);
    const oracle = { status: 'ok', returnKind: 'i32', i32: acc };
    return { seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32', oracle };
  }

  if (category === 'classes') {
    const aIn = wrapI32(opts.args?.[0] ?? ((rng() % 50) + 1));
    const bIn = wrapI32(opts.args?.[1] ?? ((rng() % 20) + 2));
    const mult = 2 + (rng() % 4);
    const initN = 5 + (rng() % 25);
    const source = `@value
class Point2 {
  x: i32 = 3;
  y: i32 = 7;
}

class Entity {
  val: i32 = ${initN};
  step(d: i32): i32 {
    this.val += d;
    return this.val;
  }
}

class BoostedEntity extends Entity {
  override step(d: i32): i32 {
    this.val += d * ${mult};
    return this.val;
  }
}

export function entry(a: i32, b: i32): i32 {
  const p: Point2 = new Point2();
  const q: Point2 = p;
  q.x = a;
  q.y = b;
  const e1: Entity = new Entity();
  const e2: Entity = new BoostedEntity();
  const r1: i32 = e1.step(p.x + q.y);
  const r2: i32 = e2.step(q.x + p.y);
  return r1 + r2 + p.x + q.x;
}
`;
    const r1 = wrapI32(initN + wrapI32(3 + bIn));
    const r2 = wrapI32(initN + Math.imul(wrapI32(aIn + 7), mult));
    const ans = wrapI32(wrapI32(wrapI32(r1 + r2) + 3) + aIn);
    return {
      seed, category, variant: 'vtable_and_value', entry, source, args: [aIn, bIn], returnKind: 'i32',
      oracle: { status: 'ok', returnKind: 'i32', i32: ans },
    };
  }

  if (category === 'closures') {
    const aIn = wrapI32(opts.args?.[0] ?? ((rng() % 40) - 20));
    const bIn = wrapI32(opts.args?.[1] ?? ((rng() % 15) + 1));
    const k1 = 3 + (rng() % 9);
    const k2 = 2 + (rng() % 7);
    const source = `function makeCounter(start: i32, step: i32): (delta: i32) => i32 {
  let total: i32 = start;
  let calls: i32 = 0;
  function bump(delta: i32): i32 {
    calls = calls + 1;
    total = total + delta * step + calls;
    return total;
  }
  return bump;
}

export function entry(a: i32, b: i32): i32 {
  const f1: (d: i32) => i32 = makeCounter(a, b);
  const f2: (d: i32) => i32 = makeCounter(b, ${k1});
  const x1: i32 = f1(${k2});
  const x2: i32 = f1(${k1});
  const y1: i32 = f2(a);
  return x1 + x2 + y1;
}
`;
    let t1 = aIn;
    t1 = wrapI32(t1 + Math.imul(k2, bIn) + 1);
    const x1 = t1;
    t1 = wrapI32(t1 + Math.imul(k1, bIn) + 2);
    const x2 = t1;
    const y1 = wrapI32(bIn + Math.imul(aIn, k1) + 1);
    const ans = wrapI32(wrapI32(x1 + x2) + y1);
    return {
      seed, category, variant: 'lifted_env', entry, source, args: [aIn, bIn], returnKind: 'i32',
      oracle: { status: 'ok', returnKind: 'i32', i32: ans },
    };
  }

  if (category === 'arrays') {
    const aIn = wrapI32(opts.args?.[0] ?? ((rng() % 60) - 30));
    const bIn = wrapI32(opts.args?.[1] ?? ((rng() % 30) + 1));
    if (opts.variant === 'collections') {
      const source = `export function entry(a: i32, b: i32): i32 {
  const arr: i32[] = [10, 20, 30];
  const popped: i32 = arr.pop() ?? 0;
  let acc: i32 = popped * 100 + toI32(arr.length);
  const m: Map<i32, i32> = new Map<i32, i32>();
  m.set(1, a);
  m.set(2, b);
  if (m.has(1)) { acc = acc + (m.get(1) ?? 0); }
  if (m.delete(2)) { acc = acc + 10; }
  if (!m.has(2)) { acc = acc + m.size * 5; }
  const s: Set<i32> = new Set<i32>();
  s.add(a);
  s.add(b);
  if (s.has(a)) { acc = acc + 3; }
  if (s.delete(a)) { acc = acc + 7; }
  if (!s.has(a)) { acc = acc + s.size * 2; }
  return acc;
}
`;
      const popped = 30;
      const arrLenAfterPop = 2;
      const mSet = new Map([[1, aIn], [2, bIn]]);
      let acc = wrapI32(popped * 100 + arrLenAfterPop);
      if (mSet.has(1)) acc = wrapI32(acc + (mSet.get(1) ?? 0));
      if (mSet.delete(2)) acc = wrapI32(acc + 10);
      if (!mSet.has(2)) acc = wrapI32(acc + mSet.size * 5);
      const sSet = new Set([aIn, bIn]);
      if (sSet.has(aIn)) acc = wrapI32(acc + 3);
      if (sSet.delete(aIn)) acc = wrapI32(acc + 7);
      if (!sSet.has(aIn)) acc = wrapI32(acc + sSet.size * 2);
      return {
        seed, category, variant: 'collections', entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'ok', returnKind: 'i32', i32: acc },
      };
    }
    const c0 = 10 + (rng() % 40);
    const c1 = 20 + (rng() % 40);
    const source = `function sumWindow(xs: i32[], start: u32, len: u32): i32 {
  const sp: ReadSpan<i32> = readSpan(xs, start, len);
  let s: i32 = 0;
  let i: u32 = 0;
  while (i < len) {
    s = s + sp[i];
    i = i + 1;
  }
  return s;
}

export function entry(a: i32, b: i32): i32 {
  const arr: i32[] = [${c0}, ${c1}, a, b];
  arr.push(a + b);
  const win: i32 = sumWindow(arr, 1, 3);
  arr[0] = arr[0] + win;
  let total: i32 = 0;
  for (const v of arr) {
    total = total + v;
  }
  return total + toI32(arr.length);
}
`;
    const arr = [c0, c1, aIn, bIn, wrapI32(aIn + bIn)];
    const win = wrapI32(wrapI32(arr[1] + arr[2]) + arr[3]);
    arr[0] = wrapI32(arr[0] + win);
    let total = 0;
    for (const v of arr) total = wrapI32(total + v);
    const ans = wrapI32(total + arr.length);
    return {
      seed, category, variant: 'array_span_forof', entry, source, args: [aIn, bIn], returnKind: 'i32',
      oracle: { status: 'ok', returnKind: 'i32', i32: ans },
    };
  }

  if (category === 'strings') {
    const variant = opts.variant ?? ((rng() % 2 === 0) ? 'string_return' : 'string_metrics');
    const aIn = wrapI32(opts.args?.[0] ?? ((rng() % 3) + 1));
    const bIn = wrapI32(opts.args?.[1] ?? ((rng() % 3) + 2));
    const words = ['tsfg', 'game', 'mlir', 'aot'];
    const w1 = words[rng() % words.length];
    const w2 = words[rng() % words.length];

    if (variant === 'string_return') {
      const source = `export function entry(a: i32, b: i32): string {
  const s1: string = "${w1}-" + "${w2}";
  const sub: string = s1.slice(a, a + b);
  return sub + ":ok";
}
`;
      const s1 = `${w1}-${w2}`;
      const sub = s1.slice(aIn, aIn + bIn);
      const out = `${sub}:ok`;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'string',
        oracle: { status: 'ok', returnKind: 'string', string: out, stringUnits: strToUtf16Units(out) },
      };
    }

    const source = `export function entry(a: i32, b: i32): i32 {
  const s1: string = "${w1}" + "${w2}";
  const s2: string = s1.slice(1, 5);
  let acc: i32 = s1.length * 10 + s2.charCodeAt(0) + s1.charCodeAt(a);
  if (s1 === "${w1}${w2}") { acc = acc + 100; }
  if (s2 !== "zzzz") { acc = acc + b; }
  return acc;
}
`;
    const s1 = w1 + w2;
    const s2 = s1.slice(1, 5);
    let acc = wrapI32(wrapI32(Math.imul(s1.length, 10) + s2.charCodeAt(0)) + s1.charCodeAt(aIn));
    if (s1 === w1 + w2) acc = wrapI32(acc + 100);
    if (s2 !== 'zzzz') acc = wrapI32(acc + bIn);
    return {
      seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
      oracle: { status: 'ok', returnKind: 'i32', i32: acc },
    };
  }

  if (category === 'exceptions_traps') {
    const variants = ['caught', 'uncaught', 'trap_div0', 'trap_min_div', 'trap_shift', 'trap_nonnull'];
    const variant = opts.variant ?? variants[rng() % variants.length];
    const aIn = wrapI32(opts.args?.[0] ?? (variant === 'trap_min_div' ? -2147483648 : ((rng() % 50) + 5)));
    const bIn = wrapI32(opts.args?.[1] ?? (variant === 'trap_min_div' ? -1 : ((rng() % 10) + 1)));

    if (variant === 'caught') {
      const source = `export function entry(a: i32, b: i32): i32 {
  let fin: i32 = 0;
  let caught: i32 = 0;
  try {
    if (a > 0) {
      throw a + b;
    }
    caught = 1;
  } catch (e) {
    if (typeof e === "number") {
      caught = toI32(e) * 2;
    }
  } finally {
    fin = 7;
  }
  return caught + fin;
}
`;
      const caught = aIn > 0 ? Math.imul(wrapI32(aIn + bIn), 2) : 1;
      const ans = wrapI32(caught + 7);
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'ok', returnKind: 'i32', i32: ans },
      };
    }

    if (variant === 'uncaught') {
      const excVal = wrapI32(aIn + bIn);
      const source = `let finHit: i32 = 0;
export function entry(a: i32, b: i32): i32 {
  try {
    throw a + b;
  } finally {
    finHit = 1;
  }
}
`;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'managed_exception', returnKind: 'i32', excI32: excVal },
      };
    }

    if (variant === 'trap_div0') {
      const source = `export function entry(a: i32, b: i32): i32 {
  try {
    const z: i32 = b - b;
    return a / z;
  } catch (e) {
    return 999;
  } finally {
    const x: i32 = 1;
  }
}
`;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'trap', returnKind: 'i32', trapKind: 'divide_zero' },
      };
    }

    if (variant === 'trap_rem0') {
      const source = `export function entry(a: i32, b: i32): i32 {
  const z: i32 = b - b;
  return a % z;
}
`;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'trap', returnKind: 'i32', trapKind: 'remainder_zero' },
      };
    }

    if (variant === 'trap_min_div' || variant === 'min_div_wrap') {
      const source = `export function entry(a: i32, b: i32): i32 {
  try {
    return a / b;
  } catch (e) {
    return 777;
  }
}
`;
      // M2 R01 spec: INT32_MIN / -1 wraps to INT32_MIN across VM and AOT!
      return {
        seed, category, variant, entry, source, args: [-2147483648, -1], returnKind: 'i32',
        oracle: { status: 'ok', returnKind: 'i32', i32: -2147483648 },
      };
    }

    if (variant === 'trap_shift') {
      const source = `export function entry(a: i32, b: i32): i32 {
  const s: i32 = 32;
  return a << s;
}
`;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'trap', returnKind: 'i32', trapKind: 'shift_count' },
      };
    }

    if (variant === 'trap_checked_narrow') {
      const source = `export function entry(a: i32, b: i32): i32 {
  const x: i8 = toI8(1000 + a - a);
  return toI32(x) + b;
}
`;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'trap', returnKind: 'i32', trapKind: 'narrow' },
      };
    }

    if (variant === 'trap_checked_float') {
      const source = `export function entry(a: i32, b: i32): i32 {
  const big: f64 = 1e20 + toF64(a);
  return toI32(big) + b;
}
`;
      return {
        seed, category, variant, entry, source, args: [aIn, bIn], returnKind: 'i32',
        oracle: { status: 'trap', returnKind: 'i32', trapKind: 'narrow' },
      };
    }

    // trap_nonnull
    const source = `export function entry(a: i32, b: i32): i32 {
  const maybe: i32 | undefined = a > 1000000 ? b : undefined;
  return maybe!;
}
`;
    return {
      seed, category, variant: 'trap_nonnull', entry, source, args: [1, bIn], returnKind: 'i32',
      oracle: { status: 'trap', returnKind: 'i32', trapKind: 'narrow' },
    };
  }

  // category === 'control_flow'
  const aIn = wrapI32(opts.args?.[0] ?? ((rng() % 12) + 2));
  const bIn = wrapI32(opts.args?.[1] ?? ((rng() % 5)));
  const source = `export function entry(a: i32, b: i32): i32 {
  let acc: i32 = 0;
  outer: for (let i: i32 = 0; i < a; i = i + 1) {
    if ((i & 1) === 0) {
      acc = acc + i;
      continue;
    }
    switch (i % 3) {
      case 0:
        acc = acc + 10;
        break;
      case 1:
        acc = acc + 20;
        break;
      default:
        acc = acc + 3;
        break;
    }
    if (i > 7 && b > 0) {
      break outer;
    }
  }
  const maybe: i32 | undefined = b === 0 ? undefined : b * 5;
  const coal: i32 = maybe ?? 42;
  const tern: i32 = (a > 5 || b > 2) ? (coal + 1) : (coal - 1);
  return acc + tern;
}
`;
  let acc = 0;
  outer: for (let i = 0; i < aIn; i++) {
    if ((i & 1) === 0) {
      acc = wrapI32(acc + i);
      continue;
    }
    switch (i % 3) {
      case 0: acc = wrapI32(acc + 10); break;
      case 1: acc = wrapI32(acc + 20); break;
      default: acc = wrapI32(acc + 3); break;
    }
    if (i > 7 && bIn > 0) break outer;
  }
  const maybe = bIn === 0 ? undefined : Math.imul(bIn, 5);
  const coal = maybe ?? 42;
  const tern = (aIn > 5 || bIn > 2) ? wrapI32(coal + 1) : wrapI32(coal - 1);
  const ans = wrapI32(acc + tern);
  return {
    seed, category: 'control_flow', variant: 'loops_switch_shortcircuit', entry, source, args: [aIn, bIn], returnKind: 'i32',
    oracle: { status: 'ok', returnKind: 'i32', i32: ans },
  };
}

/**
 * Evaluate the reference semantics oracle for a generated R01 TypeScript differential program.
 */
export function evalTsReferenceOracle(tsProgram, argsOverride = null) {
  if (argsOverride && tsProgram.seed !== undefined && tsProgram.category) {
    const regenerated = generateSeededTsProgram(tsProgram.seed, {
      category: tsProgram.category,
      variant: tsProgram.variant,
      args: argsOverride,
    });
    return regenerated.oracle;
  }
  if (tsProgram && 'oracle' in tsProgram) {
    return tsProgram.oracle === null ? null : structuredClone(tsProgram.oracle);
  }
  throw new TypeError('r08-ts-oracle: program must carry a reference oracle or (seed, category)');
}
