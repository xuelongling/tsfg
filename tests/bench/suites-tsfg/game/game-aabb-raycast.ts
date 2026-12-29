// SPDX-License-Identifier: MIT
// @bench-id: game-aabb-raycast
// @bench-suite: game
// @bench-default-inner: 4
// @bench-fuel: 100000000
// Idiomatic tsfg refactor: Zero-GC `withScratch` + `ScratchSpan<f32>` + `Vec2f` SIMD slab math (0 GenGc allocs vs 3080).

const NUM_BOXES: u32 = 512;
const NUM_RAYS: u32 = 128;
const ZERO_F: f32 = 0.0;
const MAX_DIST: f32 = 256.0;
const BIG_T: f32 = 1000000.0;

const INV_DIRS: f32[] = [-2.0, -1.0, -0.5, -0.25, 0.25, 0.5, 1.0, 2.0];

@no_alloc
@no_gc
@no_host_io
function initBoxes(boxes: ScratchSpan<f32>, roundSeed: i32): void {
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
function traceRayVec(boxes: ReadScratchSpan<f32>, origin: Vec2f, invDir: Vec2f): Vec2f {
  let bestT: f32 = BIG_T;
  let bestIdx: i32 = -1;

  for (let i: u32 = 0; i < NUM_BOXES; i = i + 1) {
    const base: u32 = i * 4;
    const bMin: Vec2f = vec2f(boxes[base], boxes[base + 1]);
    const bMax: Vec2f = vec2f(boxes[base + 2], boxes[base + 3]);
    const t1: Vec2f = vecMul(vecSub(bMin, origin), invDir);
    const t2: Vec2f = vecMul(vecSub(bMax, origin), invDir);

    const tminX: f32 = t1.x < t2.x ? t1.x : t2.x;
    const tmaxX: f32 = t1.x > t2.x ? t1.x : t2.x;
    const tminY: f32 = t1.y < t2.y ? t1.y : t2.y;
    const tmaxY: f32 = t1.y > t2.y ? t1.y : t2.y;

    const tmin: f32 = tminX > tminY ? tminX : tminY;
    const tmax: f32 = tmaxX < tmaxY ? tmaxX : tmaxY;
    const enterT: f32 = tmin > ZERO_F ? tmin : ZERO_F;

    if (tmax >= enterT && enterT <= MAX_DIST && enterT < bestT) {
      bestT = enterT;
      bestIdx = toI32(i);
    }
  }
  return vec2f(toF32(bestIdx), bestIdx >= 0 ? bestT : ZERO_F);
}

@no_alloc
@no_gc
@no_host_io
function countWindowOverlaps(boxes: ReadScratchSpan<f32>): i32 {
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
function runRaycastRound(boxes: ReadScratchSpan<f32>, dirs: f32[], roundIdx: i32): i32 {
  const qStep: f32 = 0.25;
  const quantScale: f32 = 16.0;
  let h: i32 = -2128831035;
  for (let r: u32 = 0; r < NUM_RAYS; r = r + 1) {
    const k: i32 = toI32(r) + Math.imul(roundIdx, 131) + 7;
    const rx: u32 = wrapU32(Math.imul(k, 1103515245) + 12345);
    const ry: u32 = wrapU32(Math.imul(k, 69069) + 1);
    const ox: f32 = toF32(toI32((rx >>> 16) & 511)) * qStep;
    const oy: f32 = toF32(toI32((ry >>> 16) & 511)) * qStep;
    const invDx: f32 = dirs[(rx >>> 8) & 7];
    const invDy: f32 = dirs[(ry >>> 8) & 7];
    const hit: Vec2f = traceRayVec(boxes, vec2f(ox, oy), vec2f(invDx, invDy));
    const hitIdx: i32 = toI32(hit.x);
    const qDist: i32 = toI32(toF32(hit.y * quantScale));
    h = Math.imul(h ^ hitIdx, 16777619);
    h = Math.imul(h ^ qDist, 16777619);
  }
  const overlaps: i32 = countWindowOverlaps(boxes);
  return Math.imul(h ^ overlaps, 16777619);
}

@no_alloc
@no_gc
@no_host_io
export function main(inner: i32): i32 {
  const rounds: i32 = inner > 0 ? inner : 1;
  return withScratch((arena) => {
    const boxes: ScratchSpan<f32> = arena.allocSpan<f32>(NUM_BOXES * 4);
    let totalHash: i32 = -2128831035;
    for (let r: i32 = 0; r < rounds; r = r + 1) {
      initBoxes(boxes, r);
      const roundHash: i32 = runRaycastRound(boxes, INV_DIRS, r);
      totalHash = Math.imul(totalHash ^ roundHash, 16777619);
    }
    return totalHash;
  });
}
