// SPDX-License-Identifier: MIT
// @bench-id: game-packet-codec
// @bench-suite: game
// @bench-default-inner: 100
// @bench-fuel: 100000000
// Endian binary game network snapshot packet encode/decode using u8[] & Span<u8> with FNV-1a checksum.

const PACKET_BYTES: u32 = 2048;
const HEADER_BYTES: u32 = 16;
const ENTITY_COUNT: u32 = 120;
const USED_BYTES: u32 = HEADER_BYTES + ENTITY_COUNT * 16; // 1936 bytes
const PKT_MAGIC: u32 = 0x54534647;

function makeByteBuf(len: u32): u8[] {
  const out: u8[] = [];
  for (let i: u32 = 0; i < len; i = i + 1) {
    out.push(wrapU8(0));
  }
  return out;
}

const PKT_BUF: u8[] = makeByteBuf(PACKET_BYTES);

@no_alloc
@no_gc
@no_host_io
function writeU16LE(buf: Span<u8>, off: u32, v: u32): void {
  buf[off] = wrapU8(v & 255);
  buf[off + 1] = wrapU8((v >>> 8) & 255);
}

@no_alloc
@no_gc
@no_host_io
function writeU16BE(buf: Span<u8>, off: u32, v: u32): void {
  buf[off] = wrapU8((v >>> 8) & 255);
  buf[off + 1] = wrapU8(v & 255);
}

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
function writeU32BE(buf: Span<u8>, off: u32, v: u32): void {
  buf[off] = wrapU8((v >>> 24) & 255);
  buf[off + 1] = wrapU8((v >>> 16) & 255);
  buf[off + 2] = wrapU8((v >>> 8) & 255);
  buf[off + 3] = wrapU8(v & 255);
}

@no_alloc
@no_gc
@no_host_io
function readU16LE(buf: ReadSpan<u8>, off: u32): u32 {
  const b0: u32 = wrapU32(buf[off]);
  const b1: u32 = wrapU32(buf[off + 1]);
  return wrapU32(b0 | (b1 << 8));
}

@no_alloc
@no_gc
@no_host_io
function readU16BE(buf: ReadSpan<u8>, off: u32): u32 {
  const b0: u32 = wrapU32(buf[off]);
  const b1: u32 = wrapU32(buf[off + 1]);
  return wrapU32((b0 << 8) | b1);
}

@no_alloc
@no_gc
@no_host_io
function readU32LE(buf: ReadSpan<u8>, off: u32): u32 {
  const b0: u32 = wrapU32(buf[off]);
  const b1: u32 = wrapU32(buf[off + 1]);
  const b2: u32 = wrapU32(buf[off + 2]);
  const b3: u32 = wrapU32(buf[off + 3]);
  return wrapU32(b0 | (b1 << 8) | (b2 << 16) | (b3 << 24));
}

@no_alloc
@no_gc
@no_host_io
function readU32BE(buf: ReadSpan<u8>, off: u32): u32 {
  const b0: u32 = wrapU32(buf[off]);
  const b1: u32 = wrapU32(buf[off + 1]);
  const b2: u32 = wrapU32(buf[off + 2]);
  const b3: u32 = wrapU32(buf[off + 3]);
  return wrapU32((b0 << 24) | (b1 << 16) | (b2 << 8) | b3);
}

@no_alloc
@no_gc
@no_host_io
function encodeSnapshotPacket(buf: Span<u8>, round: u32): void {
  const seq: u32 = (round + 1) & 0xFFFF;
  const tick: u32 = wrapU32(round * 16 + 7);
  const hdrFlags: u32 = wrapU32(Math.imul(toI32(round + 3), 2654435) ^ 0x13572468);
  writeU32BE(buf, 0, PKT_MAGIC);
  writeU16BE(buf, 4, seq);
  writeU16LE(buf, 6, ENTITY_COUNT);
  writeU32LE(buf, 8, tick);
  writeU32BE(buf, 12, hdrFlags);

  const halfF: f32 = 0.5;
  const qtrF: f32 = 0.25;
  const rX: f32 = toF32(round & 31) * qtrF;
  const rY: f32 = toF32(round & 15) * halfF;

  for (let i: u32 = 0; i < ENTITY_COUNT; i = i + 1) {
    const base: u32 = HEADER_BYTES + i * 16;
    const eid: u32 = wrapU32(round * 256 + i + 1);
    const stFlags: u32 = wrapU32(Math.imul(toI32(eid), 37) ^ 0x5A3C) & 0xFFFF;
    const hp: u32 = (1000 - ((i * 7 + round * 3) & 511)) & 0xFFFF;
    const px: f32 = toF32(toF32(i) * halfF + rX);
    const py: f32 = toF32(toF32(ENTITY_COUNT - i) * qtrF - rY);
    writeU32LE(buf, base, eid);
    writeU16BE(buf, base + 4, stFlags);
    writeU16LE(buf, base + 6, hp);
    writeU32LE(buf, base + 8, f32ToU32Bits(px));
    writeU32BE(buf, base + 12, f32ToU32Bits(py));
  }
}

@no_alloc
@no_gc
@no_host_io
function decodeAndHashPacket(buf: ReadSpan<u8>): i32 {
  const magic: u32 = readU32BE(buf, 0);
  const seq: u32 = readU16BE(buf, 4);
  const count: u32 = readU16LE(buf, 6);
  const tick: u32 = readU32LE(buf, 8);
  const hdrFlags: u32 = readU32BE(buf, 12);

  let h: i32 = -2128831035;
  h = Math.imul(h ^ wrapI32(magic), 16777619);
  h = Math.imul(h ^ wrapI32((seq << 16) | count), 16777619);
  h = Math.imul(h ^ wrapI32(tick ^ hdrFlags), 16777619);

  for (let i: u32 = 0; i < count; i = i + 1) {
    const base: u32 = HEADER_BYTES + i * 16;
    const eid: u32 = readU32LE(buf, base);
    const stFlags: u32 = readU16BE(buf, base + 4);
    const hp: u32 = readU16LE(buf, base + 6);
    const px: f32 = u32BitsToF32(readU32LE(buf, base + 8));
    const py: f32 = u32BitsToF32(readU32BE(buf, base + 12));
    const sumBits: u32 = f32ToU32Bits(toF32(px + py));
    const word: i32 = wrapI32(eid ^ ((stFlags << 16) | hp) ^ sumBits);
    h = Math.imul(h ^ word, 16777619);
  }

  for (let b: u32 = 0; b < USED_BYTES; b = b + 1) {
    h = Math.imul(h ^ toI32(buf[b]), 16777619);
  }
  return h;
}

export function main(inner: i32): i32 {
  const rounds: i32 = inner > 0 ? inner : 1;
  let total: i32 = -2128831035;
  for (let r: i32 = 0; r < rounds; r = r + 1) {
    {
      const wr: Span<u8> = mutSpan(PKT_BUF, 0, PKT_BUF.length);
      encodeSnapshotPacket(wr, wrapU32(r));
    }
    const rd: ReadSpan<u8> = readSpan(PKT_BUF, 0, PKT_BUF.length);
    const rh: i32 = decodeAndHashPacket(rd);
    total = Math.imul(total ^ rh, 16777619);
  }
  return total;
}
