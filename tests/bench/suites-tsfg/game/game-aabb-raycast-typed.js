// SPDX-License-Identifier: MIT
// Batch 2D AABB overlap & slab raycast stepping (JS Float32Array SoA counterpart for game-aabb-raycast.ts).

const NUM_BOXES = 512;
const NUM_RAYS = 128;
const ZERO_F = 0.0;
const MAX_DIST = 256.0;
const BIG_T = 1000000.0;

const f32 = Math.fround;
const INV_DIRS = new Float32Array([-2.0, -1.0, -0.5, -0.25, 0.25, 0.5, 1.0, 2.0]);
const BOXES = new Float32Array(NUM_BOXES * 4);
let lastHitT = 0.0;

function initBoxes(boxes, roundSeed) {
  const qStep = 0.25;
  for (let i = 0; i < NUM_BOXES; i = i + 1) {
    const k = (i + Math.imul(roundSeed, 31) + 1) | 0;
    const hx = (Math.imul(k, 1664525) ^ 0x5A3C9617) >>> 0;
    const hy = (Math.imul(k, 214013) ^ 0x3C6EF372) >>> 0;
    const x0 = f32(f32((hx >>> 16) & 511) * qStep);
    const y0 = f32(f32((hy >>> 16) & 511) * qStep);
    const w = f32(f32(((hx >>> 8) & 31) + 4) * qStep);
    const h = f32(f32(((hy >>> 8) & 31) + 4) * qStep);
    const base = i * 4;
    boxes[base] = x0;
    boxes[base + 1] = y0;
    boxes[base + 2] = f32(x0 + w);
    boxes[base + 3] = f32(y0 + h);
  }
}

function traceRay(boxes, ox, oy, invDx, invDy) {
  let bestT = BIG_T;
  let bestIdx = -1;

  for (let i = 0; i < NUM_BOXES; i = i + 1) {
    const base = i * 4;
    const tx1 = f32(f32(boxes[base] - ox) * invDx);
    const tx2 = f32(f32(boxes[base + 2] - ox) * invDx);
    const ty1 = f32(f32(boxes[base + 1] - oy) * invDy);
    const ty2 = f32(f32(boxes[base + 3] - oy) * invDy);

    const tminX = tx1 < tx2 ? tx1 : tx2;
    const tmaxX = tx1 > tx2 ? tx1 : tx2;
    const tminY = ty1 < ty2 ? ty1 : ty2;
    const tmaxY = ty1 > ty2 ? ty1 : ty2;

    const tmin = tminX > tminY ? tminX : tminY;
    const tmax = tmaxX < tmaxY ? tmaxX : tmaxY;
    const enterT = tmin > ZERO_F ? tmin : ZERO_F;

    if (tmax >= enterT && enterT <= MAX_DIST && enterT < bestT) {
      bestT = enterT;
      bestIdx = i;
    }
  }
  lastHitT = bestIdx >= 0 ? bestT : ZERO_F;
  return bestIdx;
}

function countWindowOverlaps(boxes) {
  let overlaps = 0;
  for (let i = 0; i < NUM_BOXES; i = i + 1) {
    const a = i * 4;
    const aMinX = boxes[a];
    const aMinY = boxes[a + 1];
    const aMaxX = boxes[a + 2];
    const aMaxY = boxes[a + 3];
    const limit = i + 32 < NUM_BOXES ? i + 32 : NUM_BOXES;
    for (let j = i + 1; j < limit; j = j + 1) {
      const b = j * 4;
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
  return overlaps | 0;
}

function runRaycastRound(boxes, dirs, roundIdx) {
  const qStep = 0.25;
  const quantScale = 16.0;
  let h = -2128831035;
  for (let r = 0; r < NUM_RAYS; r = r + 1) {
    const k = (r + Math.imul(roundIdx, 131) + 7) | 0;
    const rx = (Math.imul(k, 1103515245) + 12345) >>> 0;
    const ry = (Math.imul(k, 69069) + 1) >>> 0;
    const ox = f32(f32((rx >>> 16) & 511) * qStep);
    const oy = f32(f32((ry >>> 16) & 511) * qStep);
    const invDx = dirs[(rx >>> 8) & 7];
    const invDy = dirs[(ry >>> 8) & 7];
    const hitIdx = traceRay(boxes, ox, oy, invDx, invDy);
    const qDist = Math.trunc(f32(lastHitT * quantScale)) | 0;
    h = Math.imul(h ^ hitIdx, 16777619);
    h = Math.imul(h ^ qDist, 16777619);
  }
  const overlaps = countWindowOverlaps(boxes);
  return Math.imul(h ^ overlaps, 16777619);
}

export function main(inner) {
  const rounds = inner > 0 ? (inner | 0) : 1;
  let totalHash = -2128831035;
  for (let r = 0; r < rounds; r = r + 1) {
    initBoxes(BOXES, r);
    const roundHash = runRaycastRound(BOXES, INV_DIRS, r);
    totalHash = Math.imul(totalHash ^ roundHash, 16777619);
  }
  return totalHash | 0;
}
