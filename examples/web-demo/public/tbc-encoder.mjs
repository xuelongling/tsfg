// SPDX-License-Identifier: MIT
/**
 * Browser-side zero-dependency `TSFGR05B` v3 binary bytecode encoder.
 * Uses Web Crypto `crypto.subtle.digest("SHA-256", ...)` to produce verified,
 * SHA-256-sealed `.tbc` modules accepted bit-for-bit by `runtime/tsfg-bytecode.zig`.
 */

const textEncoder = new TextEncoder();

async function sha256Bytes(data) {
  const buf = data instanceof Uint8Array ? data : textEncoder.encode(String(data));
  const digest = await crypto.subtle.digest("SHA-256", buf);
  return new Uint8Array(digest);
}

function concatUint8Arrays(parts) {
  let total = 0;
  for (const p of parts) total += p.byteLength;
  const out = new Uint8Array(total);
  let offset = 0;
  for (const p of parts) {
    out.set(p, offset);
    offset += p.byteLength;
  }
  return out;
}

class ByteBuf {
  constructor() {
    /** @type {Uint8Array[]} */
    this.chunks = [];
  }
  u8(v) {
    this.chunks.push(new Uint8Array([v & 0xff]));
  }
  u16(v) {
    const b = new Uint8Array(2);
    new DataView(b.buffer).setUint16(0, v & 0xffff, true);
    this.chunks.push(b);
  }
  u32(v) {
    const b = new Uint8Array(4);
    new DataView(b.buffer).setUint32(0, v >>> 0, true);
    this.chunks.push(b);
  }
  i32(v) {
    const b = new Uint8Array(4);
    new DataView(b.buffer).setInt32(0, v | 0, true);
    this.chunks.push(b);
  }
  u64(v) {
    const b = new Uint8Array(8);
    new DataView(b.buffer).setBigUint64(0, BigInt(v), true);
    this.chunks.push(b);
  }
  raw(bytes) {
    this.chunks.push(bytes);
  }
  zeros(n) {
    this.chunks.push(new Uint8Array(n));
  }
  toBytes() {
    return concatUint8Arrays(this.chunks);
  }
}

async function sealSingleFnModule({ moduleLabel, codeVersion, fnName, paramCount, regCount, ops }) {
  const b = new ByteBuf();
  const nameBytes = textEncoder.encode(fnName);

  b.raw(await sha256Bytes(`tsfg.module:${moduleLabel}`)); // module_id (32)
  b.zeros(32); // abi_hash
  b.zeros(32); // static_schema_hash
  b.u64(codeVersion);
  b.u16(0); // global_count
  b.u16(0); // required_capabilities.len
  b.u16(0); // const_pool_f64.len
  b.u16(0); // const_pool_str.len
  b.u16(0); // type_table.len
  b.u16(1); // functions.len

  b.raw(await sha256Bytes(`tsfg.fn:${moduleLabel}:${fnName}`)); // function_id (32)
  b.u16(paramCount);
  b.u16(regCount);
  b.u64(0n); // ref_reg_mask (pure scalar)
  b.u8(1); // is_exported = true
  b.u16(nameBytes.byteLength);
  b.raw(nameBytes);
  b.raw(await sha256Bytes("sig:(i32,i32)->i32"));
  b.raw(await sha256Bytes("effect:pure"));
  b.zeros(32); // capture_layout_hash
  b.u16(0); // handlers.len

  b.u32(ops.length);
  for (const ins of ops) {
    b.u8(ins.op);
    b.u8(0);
    b.u16(ins.dst);
    b.u16(ins.a);
    b.u16(ins.b);
    b.i32(ins.imm32);
    b.u32(0); // span start
    b.u32(0); // span end
  }

  const payload = b.toBytes();
  const digest = await sha256Bytes(payload);
  const header = new Uint8Array(48);
  header.set(textEncoder.encode("TSFGR05B"), 0);
  const dv = new DataView(header.buffer);
  dv.setUint32(8, 3, true); // VERSION_V3
  dv.setUint32(12, 48 + payload.byteLength, true);
  header.set(digest, 16);

  return concatUint8Arrays([header, payload]);
}

/**
 * Encodes `fn(a0: i32, a1: i32) -> i32 { return a0 * mulImm + a1 + addImm; }`.
 */
export function encodeLinearExprTbc({
  mulImm = 3,
  addImm = 10,
  codeVersion = 1,
  fnName = "compute",
  moduleLabel = "web-demo-linear",
} = {}) {
  return sealSingleFnModule({
    moduleLabel,
    codeVersion,
    fnName,
    paramCount: 2,
    regCount: 7,
    ops: [
      { op: 1, dst: 0, a: 1, b: 0, imm32: 0 }, // fuel entry
      { op: 2, dst: 2, a: 0, b: 0, imm32: mulImm | 0 },
      { op: 12, dst: 3, a: 0, b: 2, imm32: 0 }, // mul_i32
      { op: 10, dst: 4, a: 3, b: 1, imm32: 0 }, // add_i32
      { op: 2, dst: 5, a: 0, b: 0, imm32: addImm | 0 },
      { op: 10, dst: 6, a: 4, b: 5, imm32: 0 }, // add_i32
      { op: 36, dst: 0, a: 6, b: 0, imm32: 0 }, // ret
    ],
  });
}

/**
 * Encodes `fn(a0: i32, a1: i32) -> i32 { return a0 / a1; }` (traps with `r01-t-divide-zero` when `a1 == 0`).
 */
export function encodeDivTrapTbc({ codeVersion = 1 } = {}) {
  return sealSingleFnModule({
    moduleLabel: "web-demo-div",
    codeVersion,
    fnName: "div_i32",
    paramCount: 2,
    regCount: 3,
    ops: [
      { op: 1, dst: 0, a: 1, b: 0, imm32: 0 },
      { op: 13, dst: 2, a: 0, b: 1, imm32: 0 }, // div_i32
      { op: 36, dst: 0, a: 2, b: 0, imm32: 0 },
    ],
  });
}

/**
 * Encodes a fuel-metered counting loop running `a0` iterations (traps with `r01-t-fuel` on budget exhaustion).
 */
export function encodeFuelLoopTbc({ codeVersion = 1 } = {}) {
  return sealSingleFnModule({
    moduleLabel: "web-demo-fuel-loop",
    codeVersion,
    fnName: "count_loop",
    paramCount: 2,
    regCount: 5,
    ops: [
      { op: 1, dst: 0, a: 1, b: 0, imm32: 0 },
      { op: 2, dst: 2, a: 0, b: 0, imm32: 0 },
      { op: 2, dst: 3, a: 0, b: 0, imm32: 1 },
      { op: 1, dst: 0, a: 2, b: 0, imm32: 0 }, // fuel loop header
      { op: 22, dst: 4, a: 2, b: 0, imm32: 0 }, // lt_i32
      { op: 35, dst: 0, a: 4, b: 0, imm32: 7 }, // cond_br
      { op: 36, dst: 0, a: 2, b: 0, imm32: 0 }, // ret r2
      { op: 10, dst: 2, a: 2, b: 3, imm32: 0 }, // r2 += 1
      { op: 34, dst: 0, a: 0, b: 0, imm32: 3 }, // br -> 3
    ],
  });
}
