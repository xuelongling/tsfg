// SPDX-License-Identifier: MIT
// Zero-GC Compact Little-Endian Binary World Snapshot Codec & Deterministic FNV-1a / CRC32 Fingerprint.

const SNAPSHOT_MAGIC: u32 = 0x5357524D; // "SWMR"
const SNAPSHOT_VERSION: u16 = 1;
const SNAPSHOT_HEADER_BYTES: u32 = 32;
const SNAPSHOT_SAMPLE_COUNT: u32 = 16;
const SNAPSHOT_SAMPLE_STRIDE_BYTES: u32 = 16; // 4 x f32LE (px, py, vx, vy)
const SNAPSHOT_TOTAL_BYTES: u32 = SNAPSHOT_HEADER_BYTES + SNAPSHOT_SAMPLE_COUNT * SNAPSHOT_SAMPLE_STRIDE_BYTES;

@no_alloc
@no_gc
@no_host_io
function crc32Step(crc: u32, byteVal: u8): u32 {
  let c: u32 = crc ^ toU32(byteVal);
  for (let bit: u32 = 0; bit < 8; bit = bit + 1) {
    const lsb: u32 = c & 1;
    c = c >>> 1;
    if (lsb !== 0) {
      c = c ^ 0xEDB88320;
    }
  }
  return c;
}

@no_alloc
@no_gc
@no_host_io
function hashEncodedSnapshot(buf: ReadScratchSpan<u8>): u32 {
  const br = byteReader(buf);
  const magic: u32 = br.readU32LE();
  const ver: u16 = br.readU16LE();
  const flags: u16 = br.readU16LE();
  const frameIdx: u32 = br.readU32LE();
  const entityCount: u32 = br.readU32LE();
  const projCount: u32 = br.readU32LE();
  const gridHash: u32 = br.readU32LE();
  const meanXBits: u32 = f32ToU32Bits(br.readF32LE());
  const meanYBits: u32 = f32ToU32Bits(br.readF32LE());

  let fnv: u32 = 2166136261;
  fnv = (fnv ^ magic) * 16777619;
  fnv = (fnv ^ (toU32(ver) | (toU32(flags) << 16))) * 16777619;
  fnv = (fnv ^ frameIdx) * 16777619;
  fnv = (fnv ^ entityCount) * 16777619;
  fnv = (fnv ^ projCount) * 16777619;
  fnv = (fnv ^ gridHash) * 16777619;
  fnv = (fnv ^ meanXBits) * 16777619;
  fnv = (fnv ^ meanYBits) * 16777619;

  for (let s: u32 = 0; s < SNAPSHOT_SAMPLE_COUNT; s = s + 1) {
    const sx: u32 = f32ToU32Bits(br.readF32LE());
    const sy: u32 = f32ToU32Bits(br.readF32LE());
    const svx: u32 = f32ToU32Bits(br.readF32LE());
    const svy: u32 = f32ToU32Bits(br.readF32LE());
    fnv = (fnv ^ sx) * 16777619;
    fnv = (fnv ^ sy) * 16777619;
    fnv = (fnv ^ svx) * 16777619;
    fnv = (fnv ^ svy) * 16777619;
  }

  br.seek(0);
  let crc: u32 = 0xFFFFFFFF;
  const totalBytes: u32 = br.remaining;
  for (let i: u32 = 0; i < totalBytes; i = i + 1) {
    crc = crc32Step(crc, br.readU8());
  }
  crc = crc ^ 0xFFFFFFFF;
  return (fnv ^ crc) * 16777619;
}

/**
 * Encode a compact 288-byte little-endian binary world summary into a ValueArena `ScratchSpan<u8>`
 * via `ByteWriter`, then decode & verify it via `ByteReader` to produce a deterministic
 * FNV-1a ^ CRC32 frame fingerprint with 0 GenGc allocations.
 * `soaState` packs `[posX(0..count), posY(count..2*count), velX(2*count..3*count), velY(3*count..4*count)]`.
 */
@no_alloc
@no_gc
@no_host_io
export function encodeWorldSnapshotHash(
  soaState: ReadSpan<f32>,
  count: u32,
  frameIdx: u32,
  projectilesActive: u32,
  gridHash: u32,
): u32 {
  return withScratch((arena) => {
    const raw = arena.allocSpan<u8>(SNAPSHOT_TOTAL_BYTES);
    let sumX: f32 = 0.0;
    let sumY: f32 = 0.0;
    for (let i: u32 = 0; i < count; i = i + 1) {
      sumX = sumX + soaState[i];
      sumY = sumY + soaState[count + i];
    }
    const invCount: f32 = count > 0 ? (1.0 / toF32(count)) : 0.0;
    const meanX: f32 = sumX * invCount;
    const meanY: f32 = sumY * invCount;

    const bw = byteWriter(raw);
    bw.writeU32LE(SNAPSHOT_MAGIC);
    bw.writeU16LE(SNAPSHOT_VERSION);
    bw.writeU16LE(toU16(0));
    bw.writeU32LE(frameIdx);
    bw.writeU32LE(count);
    bw.writeU32LE(projectilesActive);
    bw.writeU32LE(gridHash);
    bw.writeF32LE(meanX);
    bw.writeF32LE(meanY);

    const stride: u32 = count >= SNAPSHOT_SAMPLE_COUNT ? (count / SNAPSHOT_SAMPLE_COUNT) : 1;
    const offY: u32 = count;
    const offVx: u32 = count * 2;
    const offVy: u32 = count * 3;
    for (let s: u32 = 0; s < SNAPSHOT_SAMPLE_COUNT; s = s + 1) {
      const idx: u32 = count > 0 ? ((s * stride) % count) : 0;
      bw.writeF32LE(count > 0 ? soaState[idx] : 0.0);
      bw.writeF32LE(count > 0 ? soaState[offY + idx] : 0.0);
      bw.writeF32LE(count > 0 ? soaState[offVx + idx] : 0.0);
      bw.writeF32LE(count > 0 ? soaState[offVy + idx] : 0.0);
    }

    return withScratch((inner) => {
      const roSnap = inner.allocReadSpan<u8>(raw);
      return hashEncodedSnapshot(roSnap);
    });
  });
}

/**
 * Pure ScratchSpan overload for zero-GC tile simulations.
 */
@no_alloc
@no_gc
@no_host_io
export function encodeWorldSnapshotHashScratch(
  soaState: ReadScratchSpan<f32>,
  count: u32,
  frameIdx: u32,
  projectilesActive: u32,
  gridHash: u32,
): u32 {
  return withScratch((arena) => {
    const raw = arena.allocSpan<u8>(SNAPSHOT_TOTAL_BYTES);
    let sumX: f32 = 0.0;
    let sumY: f32 = 0.0;
    for (let i: u32 = 0; i < count; i = i + 1) {
      sumX = sumX + soaState[i];
      sumY = sumY + soaState[count + i];
    }
    const invCount: f32 = count > 0 ? (1.0 / toF32(count)) : 0.0;
    const meanX: f32 = sumX * invCount;
    const meanY: f32 = sumY * invCount;

    const bw = byteWriter(raw);
    bw.writeU32LE(SNAPSHOT_MAGIC);
    bw.writeU16LE(SNAPSHOT_VERSION);
    bw.writeU16LE(toU16(1));
    bw.writeU32LE(frameIdx);
    bw.writeU32LE(count);
    bw.writeU32LE(projectilesActive);
    bw.writeU32LE(gridHash);
    bw.writeF32LE(meanX);
    bw.writeF32LE(meanY);

    const stride: u32 = count >= SNAPSHOT_SAMPLE_COUNT ? (count / SNAPSHOT_SAMPLE_COUNT) : 1;
    const offY: u32 = count;
    const offVx: u32 = count * 2;
    const offVy: u32 = count * 3;
    for (let s: u32 = 0; s < SNAPSHOT_SAMPLE_COUNT; s = s + 1) {
      const idx: u32 = count > 0 ? ((s * stride) % count) : 0;
      bw.writeF32LE(count > 0 ? soaState[idx] : 0.0);
      bw.writeF32LE(count > 0 ? soaState[offY + idx] : 0.0);
      bw.writeF32LE(count > 0 ? soaState[offVx + idx] : 0.0);
      bw.writeF32LE(count > 0 ? soaState[offVy + idx] : 0.0);
    }

    return withScratch((inner) => {
      const roSnap = inner.allocReadSpan<u8>(raw);
      return hashEncodedSnapshot(roSnap);
    });
  });
}
