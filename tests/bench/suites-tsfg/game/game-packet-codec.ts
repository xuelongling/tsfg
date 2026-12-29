// SPDX-License-Identifier: MIT
// @bench-id: game-packet-codec
// @bench-suite: game
// @bench-default-inner: 100
// @bench-fuel: 100000000
// Idiomatic tsfg refactor: Zero-GC ValueArena (`withScratch` + `ScratchSpan<u8>`) + built-in `ByteWriter` / `ByteReader`.

const PACKET_BYTES: u32 = 2048;
const HEADER_BYTES: u32 = 16;
const ENTITY_COUNT: u32 = 120;
const USED_BYTES: u32 = HEADER_BYTES + ENTITY_COUNT * 16; // 1936 bytes
const PKT_MAGIC: u32 = 0x54534647;

@no_alloc
@no_gc
@no_host_io
function encodeSnapshotPacket(raw: ScratchSpan<u8>, round: u32): void {
  const bw: ByteWriter = byteWriter(raw);
  const seq: u16 = wrapU16(round + 1);
  const countU16: u16 = toU16(ENTITY_COUNT);
  const tick: u32 = wrapU32(round * 16 + 7);
  const hdrFlags: u32 = wrapU32(Math.imul(toI32(round + 3), 2654435) ^ 0x13572468);

  bw.writeU32BE(PKT_MAGIC);
  bw.writeU16BE(seq);
  bw.writeU16LE(countU16);
  bw.writeU32LE(tick);
  bw.writeU32BE(hdrFlags);

  const halfF: f32 = 0.5;
  const qtrF: f32 = 0.25;
  const rX: f32 = toF32(round & 31) * qtrF;
  const rY: f32 = toF32(round & 15) * halfF;

  for (let i: u32 = 0; i < ENTITY_COUNT; i = i + 1) {
    const eid: u32 = wrapU32(round * 256 + i + 1);
    const stFlags: u16 = wrapU16(Math.imul(toI32(eid), 37) ^ 0x5A3C);
    const hp: u16 = wrapU16(1000 - ((i * 7 + round * 3) & 511));
    const px: f32 = toF32(toF32(i) * halfF + rX);
    const py: f32 = toF32(toF32(ENTITY_COUNT - i) * qtrF - rY);
    bw.writeU32LE(eid);
    bw.writeU16BE(stFlags);
    bw.writeU16LE(hp);
    bw.writeF32LE(px);
    bw.writeF32BE(py);
  }
}

@no_alloc
@no_gc
@no_host_io
function decodeAndHashPacket(raw: ReadScratchSpan<u8>): i32 {
  const br: ByteReader = byteReader(raw);
  const magic: u32 = br.readU32BE();
  const seq: u32 = toU32(br.readU16BE());
  const count: u32 = toU32(br.readU16LE());
  const tick: u32 = br.readU32LE();
  const hdrFlags: u32 = br.readU32BE();

  let h: i32 = -2128831035;
  h = Math.imul(h ^ wrapI32(magic), 16777619);
  h = Math.imul(h ^ wrapI32((seq << 16) | count), 16777619);
  h = Math.imul(h ^ wrapI32(tick ^ hdrFlags), 16777619);

  for (let i: u32 = 0; i < count; i = i + 1) {
    const eid: u32 = br.readU32LE();
    const stFlags: u32 = toU32(br.readU16BE());
    const hp: u32 = toU32(br.readU16LE());
    const px: f32 = br.readF32LE();
    const py: f32 = br.readF32BE();
    const sumBits: u32 = f32ToU32Bits(toF32(px + py));
    const word: i32 = wrapI32(eid ^ ((stFlags << 16) | hp) ^ sumBits);
    h = Math.imul(h ^ word, 16777619);
  }

  for (let b: u32 = 0; b < USED_BYTES; b = b + 1) {
    h = Math.imul(h ^ toI32(raw[b]), 16777619);
  }
  return h;
}

@no_alloc
@no_gc
@no_host_io
export function main(inner: i32): i32 {
  const rounds: i32 = inner > 0 ? inner : 1;
  return withScratch((arena) => {
    const raw: ScratchSpan<u8> = arena.allocSpan<u8>(PACKET_BYTES);
    let total: i32 = -2128831035;
    for (let r: i32 = 0; r < rounds; r = r + 1) {
      encodeSnapshotPacket(raw, wrapU32(r));
      const rh: i32 = decodeAndHashPacket(raw);
      total = Math.imul(total ^ rh, 16777619);
    }
    return total;
  });
}
