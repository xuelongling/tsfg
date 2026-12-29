// SPDX-License-Identifier: MIT
// @bench-id: game-host-c-abi
// @bench-suite: game
// @bench-default-inner: 1
// @bench-fuel: 100000000
// 50,000 Host <-> Script calls + 8 KiB batch UI draw command buffer throughput benchmark.

declare function host_accum(a: i32, b: i32): i32;

const HALF_CALLS: i32 = 25000;
const CMD_COUNT: u32 = 512;
const CMD_BUF_BYTES: u32 = CMD_COUNT * 16; // 8,192 bytes

function makeCmdBuf(len: u32): u8[] {
  const out: u8[] = [];
  for (let i: u32 = 0; i < len; i = i + 1) {
    out.push(wrapU8(0));
  }
  return out;
}

const CMD_BUF: u8[] = makeCmdBuf(CMD_BUF_BYTES);

@no_alloc
@no_gc
@no_host_io
function writeU32LE(buf: Span<u8>, off: u32, v: u32): void {
  buf[off] = wrapU8(v & 255);
  buf[off + 1] = wrapU8((v >>> 8) & 255);
  buf[off + 2] = wrapU8((v >>> 16) & 255);
  buf[off + 3] = wrapU8((v >>> 24) & 255);
}

@no_alloc
@no_gc
@no_host_io
export function hostTickStep(entityId: i32, state: i32): i32 {
  const mixed: i32 = Math.imul(state ^ Math.imul(entityId + 1, 1103515245), 16777619);
  const hi: i32 = wrapI32(wrapU32(mixed) >>> 13);
  return wrapI32(mixed ^ hi);
}

export function scriptCallHost(count: i32, seed: i32): i32 {
  let acc: i32 = seed;
  for (let i: i32 = 0; i < count; i = i + 1) {
    acc = host_accum(acc, i);
  }
  return acc;
}

@no_alloc
@no_gc
@no_host_io
export function fillDrawCmdBuf(seed: i32): i32 {
  const sp: Span<u8> = mutSpan(CMD_BUF, 0, CMD_BUF.length);
  let s: u32 = wrapU32(seed);
  for (let i: u32 = 0; i < CMD_COUNT; i = i + 1) {
    const base: u32 = i * 16;
    const opcode: u32 = (i & 7) + 1;
    const xy: u32 = wrapU32(((i * 13 + s) & 0xFFFF) | (((i * 29 + 7) & 0xFFFF) << 16));
    const wh: u32 = wrapU32((32 + (i & 63)) | ((16 + ((i * 3) & 31)) << 16));
    const rgba: u32 = wrapU32(Math.imul(wrapI32(s ^ i), 16777619));
    writeU32LE(sp, base, opcode);
    writeU32LE(sp, base + 4, xy);
    writeU32LE(sp, base + 8, wh);
    writeU32LE(sp, base + 12, rgba);
    s = wrapU32(s + 1013904223);
  }
  return toI32(CMD_BUF_BYTES);
}

export function getDrawCmdBuf(): u8[] {
  return CMD_BUF;
}

@no_alloc
@no_gc
@no_host_io
function localAccum(a: i32, b: i32): i32 {
  return wrapI32(wrapI32(a + Math.imul(b, 31)) ^ 0x5A3C9617);
}

@no_alloc
@no_gc
@no_host_io
function hashCmdBuf(rd: ReadSpan<u8>): i32 {
  let h: i32 = -2128831035;
  for (let i: u32 = 0; i < CMD_BUF_BYTES; i = i + 1) {
    h = Math.imul(h ^ toI32(rd[i]), 16777619);
  }
  return h;
}

export function main(inner: i32): i32 {
  const scale: i32 = inner > 0 ? inner : 1;
  const half: i32 = HALF_CALLS * scale;
  let acc: i32 = 1337;
  for (let i: i32 = 0; i < half; i = i + 1) {
    acc = hostTickStep(i, acc);
  }
  for (let i: i32 = 0; i < half; i = i + 1) {
    acc = localAccum(acc, i);
  }
  const written: i32 = fillDrawCmdBuf(acc);
  const rd: ReadSpan<u8> = readSpan(CMD_BUF, 0, CMD_BUF.length);
  const bufHash: i32 = hashCmdBuf(rd);
  return wrapI32(acc ^ bufHash ^ written);
}
