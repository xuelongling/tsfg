// SPDX-License-Identifier: MIT
// @bench-id: game-aabb-raycast
// @bench-suite: game
// @bench-default-inner: 4
// @bench-fuel: 100000000
// Idiomatic tsfg PackedArray SoA (`f32[]` P6 unboxed fast-path + zero-GC packed u64 return, 0 allocs vs 3080).

const NUM_BOXES: u32 = 512;
const NUM_RAYS: u32 = 128;
const ZERO_F: f32 = 0.0;
const MAX_DIST: f32 = 256.0;
const BIG_T: f32 = 1000000.0;

function makeBoxBuf(n: u32): f32[] {
  const arr: f32[] = [];
  for (let i: u32 = 0; i < n; i = i + 1) {
    arr.push(ZERO_F);
  }
  return arr;
}

const BOXES_BUF: f32[] = makeBoxBuf(NUM_BOXES * 4);
const INV_DIRS: f32[] = [-2.0, -1.0, -0.5, -0.25, 0.25, 0.5, 1.0, 2.0];

@no_alloc
@no_gc
@no_host_io
function initBoxes(boxes: f32[], roundSeed: i32): void {
  const qStep: f32 = 0.25;
  for (let i: u32 = 0; i < NUM_BOXES; i = i + 1) {
    const k: i32 = toI32(i) + Math.imul(roundSeed, 31) + 1;
    const hx: u32 = wrapU32(Math.imul(k, 1664525) ^ 0x5A3C9617);
    const hy: u32 = wrapU32(Math.imul(k, 214013) ^ 0x3C6EF372);
    const x0: f32 = toF32(toI32((hx >>> 16) & 511)) * qStep;
    const y0: f32 = toF32(toI32((hy >>> 16) & 511)) * qStep;
    const w: f32 = toF32(toI32(((hx >>> 8) & 31) + 4)) * qStep;
    const h: f32 = toF32(toI32(((hy >>> 8) & 31) + 4)) * qStep;
    const base: u32 = i * 4;
    boxes[base] = x0;
    boxes[base + 1] = y0;
    boxes[base + 2] = toF32(x0 + w);
    boxes[base + 3] = toF32(y0 + h);
  }
}

@no_alloc
@no_gc
@no_host_io
function traceRayPacked(boxes: f32[], ox: f32, oy: f32, invDx: f32, invDy: f32): u64 {
  let bestT: f32 = BIG_T;
  let bestIdx: i32 = -1;
  for (let i: u32 = 0; i < NUM_BOXES; i = i + 1) {
    const base: u32 = i * 4;
    const tx1: f32 = toF32(toF32(boxes[base] - ox) * invDx);
    const tx2: f32 = toF32(toF32(boxes[base + 2] - ox) * invDx);
    const tminX: f32 = tx1 < tx2 ? tx1 : tx2;
    const tmaxX: f32 = tx1 > tx2 ? tx1 : tx2;

    const ty1: f32 = toF32(toF32(boxes[base + 1] - oy) * invDy);
    const ty2: f32 = toF32(toF32(boxes[base + 3] - oy) * invDy);
    const tminY: f32 = ty1 < ty2 ? ty1 : ty2;
    const tmaxY: f32 = ty1 > ty2 ? ty1 : ty2;

    const tmin: f32 = tminX > tminY ? tminX : tminY;
    const tmax: f32 = tmaxX < tmaxY ? tmaxX : tmaxY;
    const enterT: f32 = tmin > ZERO_F ? tmin : ZERO_F;

    if (tmax >= enterT && enterT <= MAX_DIST && enterT < bestT) {
      bestT = enterT;
      bestIdx = toI32(i);
    }
  }
  const tBits: u32 = f32ToU32Bits(bestIdx >= 0 ? bestT : ZERO_F);
  return (toU64(wrapU32(bestIdx)) << 32) | toU64(tBits);
}

@no_alloc
@no_gc
@no_host_io
function countWindowOverlaps(boxes: f32[]): i32 {
  let overlaps: i32 = 0;
  for (let i: u32 = 0; i < NUM_BOXES; i = i + 1) {
    const a: u32 = i * 4;
    const aMinX: f32 = boxes[a];
    const aMinY: f32 = boxes[a + 1];
    const aMaxX: f32 = boxes[a + 2];
    const aMaxY: f32 = boxes[a + 3];
    const limit: u32 = i + 32 < NUM_BOXES ? i + 32 : NUM_BOXES;
    for (let j: u32 = i + 1; j < limit; j = j + 1) {
      const b: u32 = j * 4;
      if (
        aMinX <= boxes[b + 2] &&
        aMaxX >= boxes[b] &&
        aMinY <= boxes[b + 3] &&
        aMaxY >= boxes[b + 1]
      ) {
        overlaps = overlaps + 1;
      }
    }
  }
  return overlaps;
}

@no_alloc
@no_gc
@no_host_io
export function main(inner: i32): i32 {
  const rounds: i32 = inner > 0 ? inner : 1;
  const qStep: f32 = 0.25;
  const quantScale: f32 = 16.0;
  let totalHash: i32 = -2128831035;
  for (let r: i32 = 0; r < rounds; r = r + 1) {
    initBoxes(BOXES_BUF, r);
    let h: i32 = -2128831035;
    for (let rayIdx: u32 = 0; rayIdx < NUM_RAYS; rayIdx = rayIdx + 1) {
      const k: i32 = toI32(rayIdx) + Math.imul(r, 131) + 7;
      const rx: u32 = wrapU32(Math.imul(k, 1103515245) + 12345);
      const ry: u32 = wrapU32(Math.imul(k, 69069) + 1);
      const ox: f32 = toF32(toI32((rx >>> 16) & 511)) * qStep;
      const oy: f32 = toF32(toI32((ry >>> 16) & 511)) * qStep;
      const invDx: f32 = INV_DIRS[(rx >>> 8) & 7];
      const invDy: f32 = INV_DIRS[(ry >>> 8) & 7];
      const packedHit: u64 = traceRayPacked(BOXES_BUF, ox, oy, invDx, invDy);
      const hitIdx: i32 = wrapI32(toU32(packedHit >>> 32));
      const hitT: f32 = u32BitsToF32(toU32(packedHit & 0xFFFFFFFF));
      const qDist: i32 = toI32(toF32(hitT * quantScale));
      h = Math.imul(h ^ hitIdx, 16777619);
      h = Math.imul(h ^ qDist, 16777619);
    }
    const overlaps: i32 = countWindowOverlaps(BOXES_BUF);
    const roundHash: i32 = Math.imul(h ^ overlaps, 16777619);
    totalHash = Math.imul(totalHash ^ roundHash, 16777619);
  }
  return totalHash;
}
