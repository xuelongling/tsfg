// SPDX-License-Identifier: MIT
// E9 / R13 `.tbc` v3 Structural & Bit-Flip Verifier/Predecode/Superinstruction Mutation Fuzzer:
//   - Compiles TWO baseline seed modules:
//       1. Core R01 seed (globals, classes, loops, strings, try/catch/finally)
//       2. E1/E2 seed exercising ALL 12 opcodes `160..171` (`scratch_mark`, `scratch_rewind`,
//          `scratch_alloc_span`, `scratch_alloc_read_span`, `scratch_span_len`,
//          `scratch_span_get`, `scratch_span_set`, `vec_op`, `vec_field_get`,
//          `byte_view_new`, `byte_view_release`, `byte_op`) + loops + handlers
//   - Verifies both baselines cleanly pass `verifier.zig` + `predecode.zig` + `superinstructions.zig`
//     AND verifies `VM(unfused) === VM(fused)` on the E1/E2 seed
//   - Runs >= 240 seeded deterministic mutations across 9 categories (including dedicated
//     `e1_e2_opcodes` verifier checks & internal superinstruction `200..212` disk rejection),
//     asserting 100% clean structured rejection (`r05-verify-reject:*`, exit 4) with 0 crashes/hangs.
import { createHash } from 'node:crypto';
import { spawn, spawnSync } from 'node:child_process';
import {
  compileTsSourceToR05Bytecode,
  parseStdoutWithJsonResult,
} from '../../compiler/ts-driver.mjs';

const SEED_CORE_BYTECODE_TS = `
let gAcc: i32 = 7;

class Counter {
  val: i32;
  constructor(v: i32) { this.val = v; }
  add(d: i32): i32 {
    this.val = this.val + d;
    return this.val;
  }
}

function helperMix(x: i32, y: i32): i32 {
  const f: f64 = toF64(x) * 1.25 + 3.5;
  const tag: string = "mix:" + "v3";
  let sum: i32 = toI32(f) + tag.length + gAcc;
  let i: i32 = 0;
  while (i < y) {
    sum = sum + i;
    i = i + 1;
  }
  return sum;
}

export function entry(a: i32, b: i32): i32 {
  const c: Counter = new Counter(a);
  let out: i32 = 0;
  try {
    if (a < 0) {
      throw a + b;
    }
    out = c.add(helperMix(a, b));
  } catch (e) {
    if (typeof e === "number") {
      out = toI32(e) + 11;
    }
  } finally {
    gAcc = gAcc + 1;
  }
  return out;
}
`;

const SEED_E1_E2_BYTECODE_TS = `
@no_alloc
@no_gc
function scratchVecCodec(a: i32, b: i32): u32 {
  return withScratch((outer) => {
    const nums = outer.allocSpan<i32>(6);
    const bytes = outer.allocSpan<u8>(32);
    let acc: i32 = 0;
    for (let i: u32 = 0; i < nums.length; i++) {
      nums[i] = a + toI32(i) * 3 - b;
      acc = acc + nums[i];
    }
    const v2 = vecAdd(vec2f(toF32(a), 1.5), vec2f(toF32(b), -0.5));
    const v3 = vecCross(vec3f(v2.x, v2.y, 1.0), vec3f(0.5, -1.0, 2.0));
    const q = quatMul(quatfIdentity(), quatfIdentity());
    const trs = mat4fTRS(v3, q, vec3f(1.0, 1.0, 1.0));
    const m = mat4Mul(mat4fIdentity(), mat4Transpose(trs));
    const p4 = mat4TransformVec4(m, vec4f(v3.x, v3.y, v3.z, 1.0));
    const dotVal: f32 = vecDot(p4, vec4f(1.0, 2.0, -1.0, 0.5));

    const bw = byteWriter(bytes);
    bw.writeU32LE(wrapU32(acc));
    bw.writeF32BE(dotVal);
    bw.writeI32LE(nums[0] + nums[5]);
    const remW: u32 = bw.remaining;

    return withScratch((inner) => {
      const ro = inner.allocReadSpan<u8>(bytes);
      const br = byteReader(ro);
      const r0: u32 = br.readU32LE();
      const r1: u32 = f32ToU32Bits(br.readF32BE());
      const r2: u32 = wrapU32(br.readI32LE());
      br.seek(0);
      const r3: u32 = br.readU32LE() + br.offset + remW + ro.length;
      return (r0 ^ r1 ^ r2 ^ r3 ^ f32ToU32Bits(m.c0.x));
    });
  });
}

export function entry(a: i32, b: i32): u32 {
  let extra: u32 = 0;
  try {
    if (a < -1000) {
      throw a;
    }
    extra = scratchVecCodec(a, b);
  } catch (e) {
    extra = 77;
  }
  return extra;
}
`;

export const E1_E2_REQUIRED_OPCODES = Object.freeze([
  160, 161, 162, 163, 164, 165, 166, 167, 168, 169, 170, 171,
]);

function resignTbc(buf) {
  const out = Buffer.from(buf);
  if (out.length >= 48) {
    out.writeUInt32LE(out.length >>> 0, 12);
    const sha = createHash('sha256').update(out.subarray(48)).digest();
    sha.copy(out, 16);
  }
  return out;
}

/**
 * Parse exact byte offsets of every section in a valid `TSFGR05B` v3 buffer so structural
 * mutations can accurately corrupt headers, pools, type tables, registers, jumps, handlers,
 * and E1/E2 opcodes `160..171`.
 * @param {Buffer} buf
 */
export function parseTbcSectionLayout(buf) {
  let off = 48;
  off += 96; // module_id (32) + abi_hash (32) + static_schema_hash (32)
  off += 8; // code_version
  const globalCountOff = off;
  const globalCount = buf.readUInt16LE(off);
  off += 2;
  const capCountOff = off;
  const capCount = buf.readUInt16LE(off);
  off += 2 + capCount * 4;

  const f64CountOff = off;
  const f64Count = buf.readUInt16LE(off);
  off += 2;
  const f64PoolOff = off;
  off += f64Count * 8;

  const strCountOff = off;
  const strCount = buf.readUInt16LE(off);
  off += 2;
  const strEntries = [];
  for (let i = 0; i < strCount; i++) {
    const lenOff = off;
    const len = buf.readUInt32LE(off);
    off += 4;
    strEntries.push({ lenOff, dataOff: off, len });
    off += len * 2;
  }

  const typeCountOff = off;
  const typeCount = buf.readUInt16LE(off);
  off += 2;
  const typeEntries = [];
  for (let i = 0; i < typeCount; i++) {
    const entryOff = off;
    const kindOff = off + 4;
    const vtableLenOff = off + 9;
    const vtableLen = buf.readUInt16LE(vtableLenOff);
    const vtableOff = off + 11;
    typeEntries.push({ entryOff, kindOff, vtableLenOff, vtableLen, vtableOff });
    off = vtableOff + vtableLen * 4;
  }

  const fnCountOff = off;
  const fnCount = buf.readUInt16LE(off);
  off += 2;
  const functions = [];
  for (let fi = 0; fi < fnCount; fi++) {
    const fnStartOff = off;
    const fnIdOff = off;
    off += 32;
    const paramCountOff = off;
    const paramCount = buf.readUInt16LE(off);
    off += 2;
    const regCountOff = off;
    const regCount = buf.readUInt16LE(off);
    off += 2;
    const refMaskOff = off;
    off += 8;
    const exportedOff = off;
    off += 1;
    const nameLenOff = off;
    const nameLen = buf.readUInt16LE(off);
    off += 2 + nameLen + 96; // name + sig(32) + eff(32) + cap(32)
    const handlerCountOff = off;
    const handlerCount = buf.readUInt16LE(off);
    off += 2;
    const handlers = [];
    for (let hi = 0; hi < handlerCount; hi++) {
      handlers.push({
        off,
        tryStart: buf.readUInt32LE(off),
        tryEnd: buf.readUInt32LE(off + 4),
        handlerPc: buf.readUInt32LE(off + 8),
        isFinally: buf[off + 12],
      });
      off += 13;
    }
    const opCountOff = off;
    const opCount = buf.readUInt32LE(off);
    off += 4;
    const ops = [];
    for (let pc = 0; pc < opCount; pc++) {
      ops.push({
        pc,
        off,
        op: buf[off],
        dst: buf.readUInt16LE(off + 2),
        a: buf.readUInt16LE(off + 4),
        b: buf.readUInt16LE(off + 6),
        imm32: buf.readInt32LE(off + 8),
      });
      off += 20;
    }
    functions.push({
      fi,
      fnStartOff,
      fnIdOff,
      paramCountOff,
      paramCount,
      regCountOff,
      regCount,
      refMaskOff,
      exportedOff,
      nameLenOff,
      handlerCountOff,
      handlerCount,
      handlers,
      opCountOff,
      opCount,
      ops,
    });
  }

  return {
    globalCountOff,
    globalCount,
    capCountOff,
    f64CountOff,
    f64Count,
    f64PoolOff,
    strCountOff,
    strCount,
    strEntries,
    typeCountOff,
    typeCount,
    typeEntries,
    fnCountOff,
    fnCount,
    functions,
  };
}

function collectPresentOpcodes(layout) {
  const seen = new Set();
  for (const fn of layout.functions) {
    for (const op of fn.ops) seen.add(op.op);
  }
  return seen;
}

function mutateE1E2OpcodeCase(baseBuf, layout, rng, seedTag) {
  const b = Buffer.from(baseBuf);
  const candidates = [];
  for (const fn of layout.functions) {
    for (const ins of fn.ops) {
      if (ins.op >= 160 && ins.op <= 171) {
        candidates.push({ fn, ins });
      }
    }
  }
  if (candidates.length === 0) {
    const fn = rng.pick(layout.functions);
    const ins = rng.pick(fn.ops);
    b[ins.off] = rng.pick([172, 200, 207, 212]);
    return { category: 'e1_e2_opcodes', seedTag, detail: 'fallback_super_op', bytes: resignTbc(b) };
  }

  const { fn, ins } = rng.pick(candidates);
  const badReg = Math.min(0xfffe, fn.regCount + rng.nextInt(0, 32));

  switch (ins.op) {
    case 160: // scratch_mark: dst >= reg_count
      b.writeUInt16LE(badReg, ins.off + 2);
      return { category: 'e1_e2_opcodes', seedTag, detail: 'op160_dst_oob', bytes: resignTbc(b) };
    case 161: // scratch_rewind: a >= reg_count
      b.writeUInt16LE(badReg, ins.off + 4);
      return { category: 'e1_e2_opcodes', seedTag, detail: 'op161_a_oob', bytes: resignTbc(b) };
    case 162: { // scratch_alloc_span: b > 13, imm32 not in {0,1}, or dst/a oob
      const m = rng.nextInt(0, 3);
      if (m === 0) {
        b.writeUInt16LE(14 + rng.nextInt(0, 30), ins.off + 6);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op162_bad_elem_kind', bytes: resignTbc(b) };
      }
      if (m === 1) {
        b.writeInt32LE(rng.pick([-1, 2, 7, 99]), ins.off + 8);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op162_bad_mut_flag', bytes: resignTbc(b) };
      }
      b.writeUInt16LE(badReg, ins.off + 2);
      return { category: 'e1_e2_opcodes', seedTag, detail: 'op162_dst_oob', bytes: resignTbc(b) };
    }
    case 163: { // scratch_alloc_read_span: b > 13 or a/dst oob
      if (rng.nextBool()) {
        b.writeUInt16LE(14 + rng.nextInt(0, 30), ins.off + 6);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op163_bad_elem_kind', bytes: resignTbc(b) };
      }
      b.writeUInt16LE(badReg, ins.off + 4);
      return { category: 'e1_e2_opcodes', seedTag, detail: 'op163_a_oob', bytes: resignTbc(b) };
    }
    case 164: // scratch_span_len
      b.writeUInt16LE(badReg, ins.off + 4);
      return { category: 'e1_e2_opcodes', seedTag, detail: 'op164_a_oob', bytes: resignTbc(b) };
    case 165: // scratch_span_get
    case 166: // scratch_span_set
      b.writeUInt16LE(badReg, ins.off + 6);
      return { category: 'e1_e2_opcodes', seedTag, detail: `op${ins.op}_b_oob`, bytes: resignTbc(b) };
    case 167: { // vec_op: base_op > 24, vec_kind > 4, argc > 8, or a+b > reg_count
      const m = rng.nextInt(0, 4);
      if (m === 0) {
        b.writeInt32LE((0 << 8) | (25 + rng.nextInt(0, 40)), ins.off + 8);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op167_bad_base_op', bytes: resignTbc(b) };
      }
      if (m === 1) {
        b.writeInt32LE(((5 + rng.nextInt(0, 20)) << 8) | 0, ins.off + 8);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op167_bad_vec_kind', bytes: resignTbc(b) };
      }
      if (m === 2) {
        b.writeUInt16LE(9 + rng.nextInt(0, 8), ins.off + 6);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op167_argc_gt8', bytes: resignTbc(b) };
      }
      b.writeUInt16LE(fn.regCount, ins.off + 4);
      b.writeUInt16LE(1, ins.off + 6);
      return { category: 'e1_e2_opcodes', seedTag, detail: 'op167_arg_window_oob', bytes: resignTbc(b) };
    }
    case 168: { // vec_field_get: b > 3, imm32 < 0 || > 4, or reg oob
      const m = rng.nextInt(0, 3);
      if (m === 0) {
        b.writeUInt16LE(4 + rng.nextInt(0, 12), ins.off + 6);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op168_bad_field_idx', bytes: resignTbc(b) };
      }
      if (m === 1) {
        b.writeInt32LE(rng.pick([-1, 5, 16]), ins.off + 8);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op168_bad_vec_kind', bytes: resignTbc(b) };
      }
      b.writeUInt16LE(badReg, ins.off + 4);
      return { category: 'e1_e2_opcodes', seedTag, detail: 'op168_a_oob', bytes: resignTbc(b) };
    }
    case 169: { // byte_view_new: b > 1 or dst oob
      if (rng.nextBool()) {
        b.writeUInt16LE(2 + rng.nextInt(0, 10), ins.off + 6);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op169_bad_writer_flag', bytes: resignTbc(b) };
      }
      b.writeUInt16LE(badReg, ins.off + 2);
      return { category: 'e1_e2_opcodes', seedTag, detail: 'op169_dst_oob', bytes: resignTbc(b) };
    }
    case 170: // byte_view_release: a >= reg_count
      b.writeUInt16LE(badReg, ins.off + 4);
      return { category: 'e1_e2_opcodes', seedTag, detail: 'op170_a_oob', bytes: resignTbc(b) };
    default: { // 171 byte_op: imm32 < 0 || > 38, or a/dst/b oob
      const m = rng.nextInt(0, 3);
      if (m === 0) {
        b.writeInt32LE(rng.pick([-1, 39, 40, 128]), ins.off + 8);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op171_bad_byte_op', bytes: resignTbc(b) };
      }
      if (m === 1) {
        b.writeUInt16LE(badReg, ins.off + 4);
        return { category: 'e1_e2_opcodes', seedTag, detail: 'op171_a_oob', bytes: resignTbc(b) };
      }
      b.writeUInt16LE(badReg, ins.off + 2);
      return { category: 'e1_e2_opcodes', seedTag, detail: 'op171_dst_oob', bytes: resignTbc(b) };
    }
  }
}

function buildBytecodeMutationCase(baseBuf, layout, category, rng, seedTag) {
  if (category === 'e1_e2_opcodes') {
    return mutateE1E2OpcodeCase(baseBuf, layout, rng, seedTag);
  }

  const b = Buffer.from(baseBuf);
  const fnsWithHandlers = layout.functions.filter((f) => f.handlers.length > 0);
  const fnsWithLoopFuel = layout.functions.filter((f) => f.ops.some((o) => o.op === 1 && o.a === 2));
  const fnsWithBranches = layout.functions.filter((f) => f.ops.some((o) => o.op === 34 || o.op === 35));
  const fnsWithPoolOps = layout.functions.filter((f) => f.ops.some((o) => o.op === 6 || o.op === 70 || o.op === 40 || o.op === 41));

  if (category === 'magic') {
    const pos = rng.nextInt(0, 8);
    b[pos] ^= 1 << rng.nextInt(0, 8);
    return { category, seedTag, detail: `magic_flip@${pos}`, bytes: b };
  }

  if (category === 'header') {
    const mode = rng.nextInt(0, 6);
    if (mode === 0) {
      b.writeUInt32LE(rng.pick([0, 4, 99, 0xffffffff]), 8);
      return { category, seedTag, detail: 'bad_version', bytes: b };
    }
    if (mode === 1) {
      b.writeUInt32LE((b.length + rng.pick([-1, 1, 16, 4096])) >>> 0, 12);
      return { category, seedTag, detail: 'bad_total_len', bytes: b };
    }
    if (mode === 2) {
      b.writeUInt16LE(129 + rng.nextInt(0, 50), layout.capCountOff);
      return { category, seedTag, detail: 'cap_count_overflow', bytes: resignTbc(b) };
    }
    if (mode === 3) {
      b.writeUInt16LE(0, layout.fnCountOff);
      return { category, seedTag, detail: 'fn_count_zero', bytes: resignTbc(b) };
    }
    if (mode === 4 && layout.functions.length >= 2) {
      b.copy(b, layout.functions[1].fnIdOff, layout.functions[0].fnIdOff, layout.functions[0].fnIdOff + 32);
      return { category, seedTag, detail: 'duplicate_fn_id', bytes: resignTbc(b) };
    }
    const extra = Buffer.concat([b, Buffer.from([0xde, 0xad, 0xbe, 0xef])]);
    return { category, seedTag, detail: 'trailing_bytes', bytes: resignTbc(extra) };
  }

  if (category === 'section_offsets') {
    const mode = rng.nextInt(0, 5);
    if (mode === 0) {
      const cut = rng.pick([
        12,
        47,
        layout.f64PoolOff + 3,
        layout.strCountOff + 1,
        layout.typeCountOff + 1,
        layout.functions[0].opCountOff + 2,
        b.length - rng.nextInt(1, 19),
      ]);
      const trunc = b.subarray(0, Math.max(4, Math.min(b.length - 1, cut)));
      return { category, seedTag, detail: `truncated@${trunc.length}`, bytes: trunc.length >= 48 ? resignTbc(trunc) : trunc };
    }
    if (mode === 1 && layout.typeEntries.length > 0) {
      const te = rng.pick(layout.typeEntries);
      b[te.kindOff] = 5 + rng.nextInt(0, 20);
      return { category, seedTag, detail: 'invalid_type_kind', bytes: resignTbc(b) };
    }
    if (mode === 2) {
      b.writeUInt16LE(4097 + rng.nextInt(0, 100), layout.typeCountOff);
      return { category, seedTag, detail: 'type_count_overflow', bytes: resignTbc(b) };
    }
    if (mode === 3 && layout.typeEntries.some((t) => t.vtableLen > 0)) {
      const te = layout.typeEntries.find((t) => t.vtableLen > 0);
      b.writeUInt32LE(layout.fnCount + rng.nextInt(1, 50), te.vtableOff);
      return { category, seedTag, detail: 'vtable_target_oob', bytes: resignTbc(b) };
    }
    const fn = rng.pick(layout.functions);
    b.writeUInt32LE(rng.pick([0, 16385, 99999]), fn.opCountOff);
    return { category, seedTag, detail: 'op_count_invalid', bytes: resignTbc(b) };
  }

  if (category === 'register_indices') {
    const fn = rng.pick(layout.functions);
    const mode = rng.nextInt(0, 5);
    if (mode === 0) {
      b.writeUInt16LE(0, fn.regCountOff);
      return { category, seedTag, detail: 'reg_count_zero', bytes: resignTbc(b) };
    }
    if (mode === 1) {
      b.writeUInt16LE(fn.regCount + 1 + rng.nextInt(0, 8), fn.paramCountOff);
      return { category, seedTag, detail: 'param_gt_reg', bytes: resignTbc(b) };
    }
    if (mode === 2 && fn.regCount < 64) {
      b.writeBigUInt64LE(1n << BigInt(fn.regCount), fn.refMaskOff);
      return { category, seedTag, detail: 'ref_mask_high_bit', bytes: resignTbc(b) };
    }
    const regOps = fn.ops.filter((o) => o.op !== 0 && o.op !== 1 && o.op !== 34 && o.op !== 56 && o.op !== 69);
    const ins = regOps.length > 0 ? rng.pick(regOps) : fn.ops[fn.ops.length - 1];
    const badReg = Math.min(0xfffe, fn.regCount + rng.nextInt(0, 40));
    if (mode === 3) {
      b.writeUInt16LE(badReg, ins.off + 2); // dst
      b.writeUInt16LE(badReg, ins.off + 4); // a
      return { category, seedTag, detail: `reg_oob_op${ins.op}`, bytes: resignTbc(b) };
    }
    b.writeUInt16LE(513 + rng.nextInt(0, 200), fn.regCountOff);
    return { category, seedTag, detail: 'reg_count_max_overflow', bytes: resignTbc(b) };
  }

  if (category === 'jump_targets') {
    const mode = rng.nextInt(0, 7);
    if (mode === 0 && fnsWithBranches.length > 0) {
      const fn = rng.pick(fnsWithBranches);
      const br = rng.pick(fn.ops.filter((o) => o.op === 34 || o.op === 35));
      b.writeInt32LE(rng.pick([-1, -42, fn.opCount, fn.opCount + 100]), br.off + 8);
      return { category, seedTag, detail: 'jump_target_oob', bytes: resignTbc(b) };
    }
    if (mode === 1 && fnsWithLoopFuel.length > 0) {
      const fn = rng.pick(fnsWithLoopFuel);
      const lf = rng.pick(fn.ops.filter((o) => o.op === 1 && o.a === 2));
      b[lf.off] = 0; // replace loop fuel with nop -> unmetered CFG cycle
      return { category, seedTag, detail: 'unmetered_loop', bytes: resignTbc(b) };
    }
    if (mode === 2) {
      const fn = rng.pick(layout.functions);
      b[fn.ops[0].off] = 0; // replace entry fuel with nop
      return { category, seedTag, detail: 'missing_entry_fuel', bytes: resignTbc(b) };
    }
    if (mode === 3) {
      const fn = rng.pick(layout.functions);
      const last = fn.ops[fn.ops.length - 1];
      b[last.off] = 0; // non-terminating last op
      return { category, seedTag, detail: 'unterminated_fn', bytes: resignTbc(b) };
    }
    if (mode === 4) {
      const fn = rng.pick(layout.functions);
      const ins = rng.pick(fn.ops);
      // Strictly invalid disk opcodes (gap 8..9, post-E2 gap 172..199, internal superinstructions 200..212, 255)
      b[ins.off] = rng.pick([8, 9, 172, 199, 200, 205, 207, 210, 212, 255]);
      return { category, seedTag, detail: 'invalid_or_super_opcode', bytes: resignTbc(b) };
    }
    if (mode === 5) {
      const fn = rng.pick(layout.functions);
      const ins = rng.pick(fn.ops);
      b[ins.off + 1] = 1 + rng.nextInt(0, 7); // non-zero flags
      return { category, seedTag, detail: 'nonzero_flags', bytes: resignTbc(b) };
    }
    const fn = rng.pick(layout.functions);
    const ins = rng.pick(fn.ops);
    b.writeUInt32LE(500, ins.off + 12); // span.start > span.end
    b.writeUInt32LE(100, ins.off + 16);
    return { category, seedTag, detail: 'inverted_source_span', bytes: resignTbc(b) };
  }

  if (category === 'exception_spans') {
    if (fnsWithHandlers.length > 0) {
      const fn = rng.pick(fnsWithHandlers);
      const h = rng.pick(fn.handlers);
      const mode = rng.nextInt(0, 5);
      if (mode === 0) {
        b.writeUInt32LE(h.tryEnd, h.off); // try_start >= try_end
        return { category, seedTag, detail: 'handler_start_ge_end', bytes: resignTbc(b) };
      }
      if (mode === 1) {
        b.writeUInt32LE(fn.opCount + 1 + rng.nextInt(0, 10), h.off + 4); // try_end > op_count
        return { category, seedTag, detail: 'handler_end_oob', bytes: resignTbc(b) };
      }
      if (mode === 2) {
        b.writeUInt32LE(fn.opCount + rng.nextInt(0, 20), h.off + 8); // handler_pc >= op_count
        return { category, seedTag, detail: 'handler_pc_oob', bytes: resignTbc(b) };
      }
      if (mode === 3) {
        b[h.off + 12] = 2 + rng.nextInt(0, 10); // invalid is_finally bool
        return { category, seedTag, detail: 'handler_bad_finally_flag', bytes: resignTbc(b) };
      }
      b.writeUInt16LE(257 + rng.nextInt(0, 50), fn.handlerCountOff);
      return { category, seedTag, detail: 'handler_count_overflow', bytes: resignTbc(b) };
    }
    const fn = rng.pick(layout.functions);
    b.writeUInt16LE(300, fn.handlerCountOff);
    return { category, seedTag, detail: 'handler_count_overflow', bytes: resignTbc(b) };
  }

  if (category === 'constant_pool') {
    const mode = rng.nextInt(0, 5);
    if (mode === 0) {
      b.writeUInt16LE(4097 + rng.nextInt(0, 100), layout.f64CountOff);
      return { category, seedTag, detail: 'f64_count_overflow', bytes: resignTbc(b) };
    }
    if (mode === 1) {
      b.writeUInt16LE(4097 + rng.nextInt(0, 100), layout.strCountOff);
      return { category, seedTag, detail: 'str_count_overflow', bytes: resignTbc(b) };
    }
    if (mode === 2 && layout.strEntries.length > 0) {
      const se = rng.pick(layout.strEntries);
      b.writeUInt32LE(65537 + rng.nextInt(0, 1000), se.lenOff);
      return { category, seedTag, detail: 'str_len_overflow', bytes: resignTbc(b) };
    }
    if (mode === 3 && fnsWithPoolOps.length > 0) {
      const fn = rng.pick(fnsWithPoolOps);
      const ins = rng.pick(fn.ops.filter((o) => o.op === 6 || o.op === 70 || o.op === 40 || o.op === 41));
      b.writeInt32LE(rng.pick([-1, 4099, 10000]), ins.off + 8);
      return { category, seedTag, detail: `pool_idx_oob_op${ins.op}`, bytes: resignTbc(b) };
    }
    b.writeUInt16LE(0, layout.globalCountOff);
    const fn = layout.functions.find((f) => f.ops.some((o) => o.op === 40 || o.op === 41));
    if (fn) return { category, seedTag, detail: 'global_count_shrunk', bytes: resignTbc(b) };
    b.writeUInt16LE(4097, layout.f64CountOff);
    return { category, seedTag, detail: 'f64_count_overflow_fallback', bytes: resignTbc(b) };
  }

  // raw_bitflip: flip 1..4 random bits without re-signing -> verifies integrity / header rejection
  const flips = 1 + rng.nextInt(0, 4);
  for (let k = 0; k < flips; k++) {
    const pos = rng.nextInt(0, b.length);
    b[pos] ^= 1 << rng.nextInt(0, 8);
  }
  return { category: 'raw_bitflip', seedTag, detail: `raw_${flips}bit`, bytes: b };
}

function runVmVerifyAsync(vmExe, inputBytes, timeoutMs = 5000) {
  return new Promise((resolve) => {
    const child = spawn(vmExe, ['--verify-only'], {
      windowsHide: true,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    const outChunks = [];
    const errChunks = [];
    let settled = false;
    let timedOut = false;

    const timer = setTimeout(() => {
      if (settled) return;
      timedOut = true;
      try { child.kill(); } catch { /* ignore */ }
    }, timeoutMs);

    child.stdout.on('data', (c) => outChunks.push(c));
    child.stderr.on('data', (c) => errChunks.push(c));
    child.on('error', (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({ status: null, signal: null, timedOut, error: err.message, stdout: '', stderr: '' });
    });
    child.on('close', (code, signal) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({
        status: code,
        signal,
        timedOut,
        stdout: Buffer.concat(outChunks).toString('utf8').trim(),
        stderr: Buffer.concat(errChunks).toString('utf8').trim(),
      });
    });
    child.stdin.on('error', () => { /* child may exit early on bad header */ });
    child.stdin.end(inputBytes);
  });
}

function verifySeedFusedVsUnfusedParity(vmExe, compiled, entryName, rawArgs) {
  const fnIdx = compiled.exportsByName.get(entryName);
  if (fnIdx === undefined) throw new Error(`e9-bytecode-fuzz: missing seed export '${entryName}'`);
  const runTier = (unfused) => {
    const cli = ['--run', String(fnIdx), '--fuel', '100000', '--args', rawArgs.join(',')];
    if (unfused) cli.push('--unfused');
    const r = spawnSync(vmExe, cli, {
      input: compiled.bytes,
      windowsHide: true,
      maxBuffer: 8 * 1024 * 1024,
    });
    if (r.status !== 0) {
      throw new Error(`e9-bytecode-fuzz: seed VM (${unfused ? 'unfused' : 'fused'}) failed: ${r.stderr.toString('utf8')}`);
    }
    return parseStdoutWithJsonResult(r.stdout.toString('utf8')).result;
  };
  const unfused = runTier(true);
  const fused = runTier(false);
  if (unfused.status !== 'ok' || fused.status !== 'ok' || unfused.u32 !== fused.u32) {
    throw new Error(
      `e9-bytecode-fuzz: E1/E2 seed unfused vs fused mismatch: unfused=${JSON.stringify(unfused)} fused=${JSON.stringify(fused)}`,
    );
  }
  return { unfusedU32: unfused.u32, fusedU32: fused.u32 };
}

/**
 * Execute >= 240 deterministic structural & bit-flip `.tbc` verifier + predecode + superinstruction
 * fuzz cases across both core R01 and E1/E2 (`160..171`) seed modules.
 * @param {{
 *   cfg: { seed: number, bytecodeIters: number },
 *   rng: { nextInt: (min: number, maxExcl: number) => number, pick: <T>(arr: readonly T[]) => T, nextBool: (n?: number, d?: number) => boolean },
 *   bins: { frontendExe: string, coreIrExe: string, vmExe: string },
 *   concurrency?: number,
 *   timeoutMs?: number,
 * }} deps
 */
export async function runBytecodeMutationFuzzWithDeps({ cfg, rng, bins, concurrency = 8, timeoutMs = 5000 }) {
  const coreCompiled = compileTsSourceToR05Bytecode(SEED_CORE_BYTECODE_TS, {
    filePath: '/src/fuzz_seed.ts',
    entries: ['entry'],
    frontend: bins.frontendExe,
    core: bins.coreIrExe,
  });
  const e1e2Compiled = compileTsSourceToR05Bytecode(SEED_E1_E2_BYTECODE_TS, {
    filePath: '/src/fuzz_seed_e1_e2.ts',
    entries: ['entry'],
    frontend: bins.frontendExe,
    core: bins.coreIrExe,
  });

  // Sanity: both unmutated seeds MUST pass verifier.zig + predecode.zig + superinstructions.zig
  const coreBase = await runVmVerifyAsync(bins.vmExe, coreCompiled.bytes, timeoutMs);
  if (coreBase.status !== 0) {
    throw new Error(`e9-bytecode-fuzz: core baseline seed failed verification: ${coreBase.stderr}`);
  }
  const e1e2Base = await runVmVerifyAsync(bins.vmExe, e1e2Compiled.bytes, timeoutMs);
  if (e1e2Base.status !== 0) {
    throw new Error(`e9-bytecode-fuzz: E1/E2 baseline seed failed verification: ${e1e2Base.stderr}`);
  }
  const e1e2Parity = verifySeedFusedVsUnfusedParity(bins.vmExe, e1e2Compiled, 'entry', ['7', '3']);

  const coreLayout = parseTbcSectionLayout(coreCompiled.bytes);
  const e1e2Layout = parseTbcSectionLayout(e1e2Compiled.bytes);
  const e1e2Present = collectPresentOpcodes(e1e2Layout);
  const e1e2OpcodesCovered = E1_E2_REQUIRED_OPCODES.filter((op) => e1e2Present.has(op));
  if (e1e2OpcodesCovered.length !== E1_E2_REQUIRED_OPCODES.length) {
    const missing = E1_E2_REQUIRED_OPCODES.filter((op) => !e1e2Present.has(op));
    throw new Error(`e9-bytecode-fuzz: E1/E2 seed missing opcodes [${missing.join(', ')}]`);
  }

  const categories = [
    'magic',
    'header',
    'section_offsets',
    'register_indices',
    'jump_targets',
    'exception_spans',
    'constant_pool',
    'e1_e2_opcodes',
    'raw_bitflip',
  ];

  const cases = [];
  for (let i = 0; i < cfg.bytecodeIters; i++) {
    const category = categories[i % categories.length];
    const useE1E2 = category === 'e1_e2_opcodes' || (i % 2 === 1);
    const seedBytes = useE1E2 ? e1e2Compiled.bytes : coreCompiled.bytes;
    const seedLayout = useE1E2 ? e1e2Layout : coreLayout;
    const seedTag = useE1E2 ? 'e1_e2' : 'core';
    const mutated = buildBytecodeMutationCase(seedBytes, seedLayout, category, rng, seedTag);
    cases.push({ index: i, ...mutated });
  }

  const errorCodeHistogram = Object.create(null);
  const categoryCounts = Object.create(null);
  const seedCounts = Object.create(null);
  const failures = [];
  let rejectedCount = 0;
  let crashCount = 0;
  let hangCount = 0;

  const workers = Math.min(8, Math.max(1, concurrency));
  let cursor = 0;
  const worker = async () => {
    while (cursor < cases.length) {
      const c = cases[cursor++];
      const res = await runVmVerifyAsync(bins.vmExe, c.bytes, timeoutMs);
      categoryCounts[c.category] = (categoryCounts[c.category] ?? 0) + 1;
      seedCounts[c.seedTag] = (seedCounts[c.seedTag] ?? 0) + 1;
      if (res.timedOut) {
        hangCount++;
        failures.push({ index: c.index, seedTag: c.seedTag, category: c.category, detail: c.detail, reason: 'timeout' });
        continue;
      }
      if (res.signal || res.status === null) {
        crashCount++;
        failures.push({ index: c.index, seedTag: c.seedTag, category: c.category, detail: c.detail, reason: `crash:${res.signal ?? res.error}` });
        continue;
      }
      const match = res.stderr.match(/r05-verify-reject:([A-Za-z0-9_]+)/);
      if (res.status !== 4 || !match) {
        failures.push({
          index: c.index,
          seedTag: c.seedTag,
          category: c.category,
          detail: c.detail,
          reason: `unexpected status=${res.status} stderr=${res.stderr} stdout=${res.stdout}`,
        });
        continue;
      }
      rejectedCount++;
      const code = match[1];
      errorCodeHistogram[code] = (errorCodeHistogram[code] ?? 0) + 1;
    }
  };
  await Promise.all(Array.from({ length: workers }, () => worker()));

  return {
    ok: failures.length === 0 && crashCount === 0 && hangCount === 0 && rejectedCount === cases.length,
    seed: cfg.seed,
    totalCases: cases.length,
    rejectedCount,
    crashCount,
    hangCount,
    categoriesCovered: Object.keys(categoryCounts).sort(),
    categoryCounts,
    seedCounts,
    e1e2OpcodesCovered,
    e1e2BaselineParity: e1e2Parity,
    distinctVerifyErrors: Object.keys(errorCodeHistogram).sort(),
    errorCodeHistogram,
    failures,
  };
}
