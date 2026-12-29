// SPDX-License-Identifier: MIT
// 2D Spatial-Grid Boids Swarm Update (JS Float32Array/Int32Array SoA counterpart for game-ecs-boids.ts).

const NUM_BOIDS = 10000;
const GRID_BUCKETS = 256;
const WORLD_SIZE = 256.0;
const WORLD_HALF = 128.0;
const WORLD_BOUNCE = 512.0;
const INV_CELL = 0.0625;
const DT = 0.015625;
const MAX_SPEED = 16.0;
const MIN_SPEED = -16.0;
const COH_W = 0.0625;
const ALI_W = 0.125;
const SEP_W = 0.00390625;
const GRAV_W = 0.0078125;

const SOA_BUF = new Float32Array(NUM_BOIDS * 4);
const SOA_U32 = new Uint32Array(SOA_BUF.buffer);
const CELL_SUM_BUF = new Float32Array(GRID_BUCKETS * 4);
const CELL_CNT_BUF = new Int32Array(GRID_BUCKETS);

const f32 = Math.fround;

function initSwarm(soa) {
  const offY = NUM_BOIDS;
  const offVx = NUM_BOIDS * 2;
  const offVy = NUM_BOIDS * 3;
  for (let i = 0; i < NUM_BOIDS; i = i + 1) {
    const idx1 = i + 1;
    const hx = ((Math.imul(idx1, 1664525) ^ 0x5A3C9617) >>> 0) & 0xFFFF;
    const hy = ((Math.imul(idx1, 214013) ^ 0x3C6EF372) >>> 0) & 0xFFFF;
    const svx = ((((Math.imul(idx1, 1103515245) + 12345) >>> 0) >>> 16) & 63) - 32;
    const svy = ((((Math.imul(idx1, 69069) + 1) >>> 0) >>> 16) & 63) - 32;
    soa[i] = f32(f32(hx) * 0.00390625);
    soa[offY + i] = f32(f32(hy) * 0.00390625);
    soa[offVx + i] = f32(f32(svx) * 0.25);
    soa[offVy + i] = f32(f32(svy) * 0.25);
  }
}

function clampF32(v, lo, hi) {
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}

function stepBoidsTick(soa, cellSum, cellCnt) {
  const offY = NUM_BOIDS;
  const offVx = NUM_BOIDS * 2;
  const offVy = NUM_BOIDS * 3;
  const cOffY = GRID_BUCKETS;
  const cOffVx = GRID_BUCKETS * 2;
  const cOffVy = GRID_BUCKETS * 3;

  cellCnt.fill(0);
  cellSum.fill(0);

  for (let i = 0; i < NUM_BOIDS; i = i + 1) {
    const px = soa[i];
    const py = soa[offY + i];
    let cx = Math.trunc(f32(px * INV_CELL)) | 0;
    let cy = Math.trunc(f32(py * INV_CELL)) | 0;
    if (cx < 0) cx = 0;
    if (cx >= 16) cx = 15;
    if (cy < 0) cy = 0;
    if (cy >= 16) cy = 15;
    const b = (cy << 4) | cx;
    cellCnt[b] = cellCnt[b] + 1;
    cellSum[b] = cellSum[b] + px;
    cellSum[cOffY + b] = cellSum[cOffY + b] + py;
    cellSum[cOffVx + b] = cellSum[cOffVx + b] + soa[offVx + i];
    cellSum[cOffVy + b] = cellSum[cOffVy + b] + soa[offVy + i];
  }

  for (let b = 0; b < GRID_BUCKETS; b = b + 1) {
    const cnt = cellCnt[b];
    if (cnt > 0) {
      const inv = f32(1.0 / f32(cnt));
      cellSum[b] = cellSum[b] * inv;
      cellSum[cOffY + b] = cellSum[cOffY + b] * inv;
      cellSum[cOffVx + b] = cellSum[cOffVx + b] * inv;
      cellSum[cOffVy + b] = cellSum[cOffVy + b] * inv;
    }
  }

  for (let i = 0; i < NUM_BOIDS; i = i + 1) {
    const px0 = soa[i];
    const py0 = soa[offY + i];
    const vx0 = soa[offVx + i];
    const vy0 = soa[offVy + i];
    let cx = Math.trunc(f32(px0 * INV_CELL)) | 0;
    let cy = Math.trunc(f32(py0 * INV_CELL)) | 0;
    if (cx < 0) cx = 0;
    if (cx >= 16) cx = 15;
    if (cy < 0) cy = 0;
    if (cy >= 16) cy = 15;
    const b = (cy << 4) | cx;

    const avgX = cellSum[b];
    const avgY = cellSum[cOffY + b];
    const avgVx = cellSum[cOffVx + b];
    const avgVy = cellSum[cOffVy + b];
    const cnt = cellCnt[b];

    const cohX = f32(f32(avgX - px0) * COH_W);
    const cohY = f32(f32(avgY - py0) * COH_W);
    const aliX = f32(f32(avgVx - vx0) * ALI_W);
    const aliY = f32(f32(avgVy - vy0) * ALI_W);
    const sepS = cnt > 1 ? f32(f32(cnt - 1) * SEP_W) : 0.0;
    const sepX = f32(f32(px0 - avgX) * sepS);
    const sepY = f32(f32(py0 - avgY) * sepS);
    const gravX = f32(f32(WORLD_HALF - px0) * GRAV_W);
    const gravY = f32(f32(WORLD_HALF - py0) * GRAV_W);

    const ax = f32(f32(cohX + aliX) + f32(sepX + gravX));
    const ay = f32(f32(cohY + aliY) + f32(sepY + gravY));

    let vx = clampF32(f32(vx0 + f32(ax * DT)), MIN_SPEED, MAX_SPEED);
    let vy = clampF32(f32(vy0 + f32(ay * DT)), MIN_SPEED, MAX_SPEED);
    let px = f32(px0 + f32(vx * DT));
    let py = f32(py0 + f32(vy * DT));

    if (px < 0.0) {
      px = f32(-px);
      vx = f32(-vx);
    } else if (px >= WORLD_SIZE) {
      px = f32(WORLD_BOUNCE - px);
      vx = f32(-vx);
    }
    if (py < 0.0) {
      py = f32(-py);
      vy = f32(-vy);
    } else if (py >= WORLD_SIZE) {
      py = f32(WORLD_BOUNCE - py);
      vy = f32(-vy);
    }

    soa[i] = px;
    soa[offY + i] = py;
    soa[offVx + i] = vx;
    soa[offVy + i] = vy;
  }
}

export function main(inner) {
  const ticks = inner > 0 ? inner : 1;
  initSwarm(SOA_BUF);
  for (let t = 0; t < ticks; t = t + 1) {
    stepBoidsTick(SOA_BUF, CELL_SUM_BUF, CELL_CNT_BUF);
  }
  const offY = NUM_BOIDS;
  let h = -2128831035;
  for (let b = 0; b < GRID_BUCKETS; b = b + 1) {
    h = Math.imul(h ^ CELL_CNT_BUF[b], 16777619);
  }
  for (let i = 0; i < NUM_BOIDS; i = i + 1) {
    h = Math.imul(h ^ (SOA_U32[i] | 0), 16777619);
    h = Math.imul(h ^ (SOA_U32[offY + i] | 0), 16777619);
  }
  return h | 0;
}
