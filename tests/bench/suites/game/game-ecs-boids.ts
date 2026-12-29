// SPDX-License-Identifier: MIT
// @bench-id: game-ecs-boids
// @bench-suite: game
// @bench-default-inner: 5
// @bench-fuel: 100000000
// 2D Spatial-Grid Boids Swarm Update (10,000 entities, packed SoA Span<f32>, strict IEEE-754 f32).

const NUM_BOIDS: u32 = 10000;
const GRID_BUCKETS: u32 = 256;
const CELL_SUM_BASE: u32 = NUM_BOIDS * 4;
const WORLD_SIZE: f32 = 256.0;
const WORLD_HALF: f32 = 128.0;
const WORLD_BOUNCE: f32 = 512.0;
const INV_CELL: f32 = 0.0625;
const DT: f32 = 0.015625;
const ZERO_F: f32 = 0.0;
const ONE_F: f32 = 1.0;
const MAX_SPEED: f32 = 16.0;
const MIN_SPEED: f32 = -16.0;
const COH_W: f32 = 0.0625;
const ALI_W: f32 = 0.125;
const SEP_W: f32 = 0.00390625;
const GRAV_W: f32 = 0.0078125;

function makeFloatBuf(n: u32): f32[] {
  const arr: f32[] = [];
  for (let i: u32 = 0; i < n; i = i + 1) {
    arr.push(ZERO_F);
  }
  return arr;
}

function makeIntBuf(n: u32): i32[] {
  const arr: i32[] = [];
  for (let i: u32 = 0; i < n; i = i + 1) {
    arr.push(0);
  }
  return arr;
}

const SOA_BUF: f32[] = makeFloatBuf(NUM_BOIDS * 4 + GRID_BUCKETS * 4);
const CELL_CNT_BUF: i32[] = makeIntBuf(GRID_BUCKETS);

@no_alloc
@no_gc
@no_host_io
function initSwarm(soa: Span<f32>): void {
  const offY: u32 = NUM_BOIDS;
  const offVx: u32 = NUM_BOIDS * 2;
  const offVy: u32 = NUM_BOIDS * 3;
  const scalePos: f32 = 0.00390625;
  const scaleVel: f32 = 0.25;
  for (let i: u32 = 0; i < NUM_BOIDS; i = i + 1) {
    const idx1: i32 = toI32(i) + 1;
    const hx: u32 = wrapU32(Math.imul(idx1, 1664525) ^ 0x5A3C9617) & 0xFFFF;
    const hy: u32 = wrapU32(Math.imul(idx1, 214013) ^ 0x3C6EF372) & 0xFFFF;
    const svx: i32 = toI32((wrapU32(Math.imul(idx1, 1103515245) + 12345) >>> 16) & 63) - 32;
    const svy: i32 = toI32((wrapU32(Math.imul(idx1, 69069) + 1) >>> 16) & 63) - 32;
    soa[i] = toF32(toF32(hx) * scalePos);
    soa[offY + i] = toF32(toF32(hy) * scalePos);
    soa[offVx + i] = toF32(toF32(svx) * scaleVel);
    soa[offVy + i] = toF32(toF32(svy) * scaleVel);
  }
}

@no_alloc
@no_gc
@no_host_io
function clampF32(v: f32, lo: f32, hi: f32): f32 {
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}

@no_alloc
@no_gc
@no_host_io
function stepBoidsTick(soa: Span<f32>, cellCnt: i32[]): void {
  const offY: u32 = NUM_BOIDS;
  const offVx: u32 = NUM_BOIDS * 2;
  const offVy: u32 = NUM_BOIDS * 3;
  const cOffX: u32 = CELL_SUM_BASE;
  const cOffY: u32 = CELL_SUM_BASE + GRID_BUCKETS;
  const cOffVx: u32 = CELL_SUM_BASE + GRID_BUCKETS * 2;
  const cOffVy: u32 = CELL_SUM_BASE + GRID_BUCKETS * 3;

  for (let b: u32 = 0; b < GRID_BUCKETS; b = b + 1) {
    cellCnt[b] = 0;
    soa[cOffX + b] = ZERO_F;
    soa[cOffY + b] = ZERO_F;
    soa[cOffVx + b] = ZERO_F;
    soa[cOffVy + b] = ZERO_F;
  }

  for (let i: u32 = 0; i < NUM_BOIDS; i = i + 1) {
    const px: f32 = soa[i];
    const py: f32 = soa[offY + i];
    let cx: i32 = toI32(toF32(px * INV_CELL));
    let cy: i32 = toI32(toF32(py * INV_CELL));
    if (cx < 0) cx = 0;
    if (cx >= 16) cx = 15;
    if (cy < 0) cy = 0;
    if (cy >= 16) cy = 15;
    const b: u32 = toU32((cy << 4) | cx);
    cellCnt[b] = cellCnt[b] + 1;
    soa[cOffX + b] = toF32(soa[cOffX + b] + px);
    soa[cOffY + b] = toF32(soa[cOffY + b] + py);
    soa[cOffVx + b] = toF32(soa[cOffVx + b] + soa[offVx + i]);
    soa[cOffVy + b] = toF32(soa[cOffVy + b] + soa[offVy + i]);
  }

  for (let b: u32 = 0; b < GRID_BUCKETS; b = b + 1) {
    const cnt: i32 = cellCnt[b];
    if (cnt > 0) {
      const inv: f32 = toF32(ONE_F / toF32(cnt));
      soa[cOffX + b] = toF32(soa[cOffX + b] * inv);
      soa[cOffY + b] = toF32(soa[cOffY + b] * inv);
      soa[cOffVx + b] = toF32(soa[cOffVx + b] * inv);
      soa[cOffVy + b] = toF32(soa[cOffVy + b] * inv);
    }
  }

  for (let i: u32 = 0; i < NUM_BOIDS; i = i + 1) {
    const px0: f32 = soa[i];
    const py0: f32 = soa[offY + i];
    const vx0: f32 = soa[offVx + i];
    const vy0: f32 = soa[offVy + i];
    let cx: i32 = toI32(toF32(px0 * INV_CELL));
    let cy: i32 = toI32(toF32(py0 * INV_CELL));
    if (cx < 0) cx = 0;
    if (cx >= 16) cx = 15;
    if (cy < 0) cy = 0;
    if (cy >= 16) cy = 15;
    const b: u32 = toU32((cy << 4) | cx);

    const avgX: f32 = soa[cOffX + b];
    const avgY: f32 = soa[cOffY + b];
    const avgVx: f32 = soa[cOffVx + b];
    const avgVy: f32 = soa[cOffVy + b];
    const cnt: i32 = cellCnt[b];

    const cohX: f32 = toF32(toF32(avgX - px0) * COH_W);
    const cohY: f32 = toF32(toF32(avgY - py0) * COH_W);
    const aliX: f32 = toF32(toF32(avgVx - vx0) * ALI_W);
    const aliY: f32 = toF32(toF32(avgVy - vy0) * ALI_W);
    const sepS: f32 = cnt > 1 ? toF32(toF32(cnt - 1) * SEP_W) : ZERO_F;
    const sepX: f32 = toF32(toF32(px0 - avgX) * sepS);
    const sepY: f32 = toF32(toF32(py0 - avgY) * sepS);
    const gravX: f32 = toF32(toF32(WORLD_HALF - px0) * GRAV_W);
    const gravY: f32 = toF32(toF32(WORLD_HALF - py0) * GRAV_W);

    const ax: f32 = toF32(toF32(cohX + aliX) + toF32(sepX + gravX));
    const ay: f32 = toF32(toF32(cohY + aliY) + toF32(sepY + gravY));

    let vx: f32 = clampF32(toF32(vx0 + toF32(ax * DT)), MIN_SPEED, MAX_SPEED);
    let vy: f32 = clampF32(toF32(vy0 + toF32(ay * DT)), MIN_SPEED, MAX_SPEED);
    let px: f32 = toF32(px0 + toF32(vx * DT));
    let py: f32 = toF32(py0 + toF32(vy * DT));

    if (px < ZERO_F) {
      px = toF32(-px);
      vx = toF32(-vx);
    } else if (px >= WORLD_SIZE) {
      px = toF32(WORLD_BOUNCE - px);
      vx = toF32(-vx);
    }
    if (py < ZERO_F) {
      py = toF32(-py);
      vy = toF32(-vy);
    } else if (py >= WORLD_SIZE) {
      py = toF32(WORLD_BOUNCE - py);
      vy = toF32(-vy);
    }

    soa[i] = px;
    soa[offY + i] = py;
    soa[offVx + i] = vx;
    soa[offVy + i] = vy;
  }
}

@no_alloc
@no_gc
@no_host_io
function hashSwarm(soa: ReadSpan<f32>, cellCnt: i32[]): i32 {
  const offY: u32 = NUM_BOIDS;
  let h: i32 = -2128831035;
  for (let b: u32 = 0; b < GRID_BUCKETS; b = b + 1) {
    h = Math.imul(h ^ cellCnt[b], 16777619);
  }
  for (let i: u32 = 0; i < NUM_BOIDS; i = i + 1) {
    const bx: i32 = wrapI32(f32ToU32Bits(soa[i]));
    const by: i32 = wrapI32(f32ToU32Bits(soa[offY + i]));
    h = Math.imul(h ^ bx, 16777619);
    h = Math.imul(h ^ by, 16777619);
  }
  return h;
}

export function main(inner: i32): i32 {
  const ticks: i32 = inner > 0 ? inner : 1;
  {
    const soa: Span<f32> = mutSpan(SOA_BUF, 0, SOA_BUF.length);
    initSwarm(soa);
    for (let t: i32 = 0; t < ticks; t = t + 1) {
      stepBoidsTick(soa, CELL_CNT_BUF);
    }
  }
  const soaRd: ReadSpan<f32> = readSpan(SOA_BUF, 0, SOA_BUF.length);
  return hashSwarm(soaRd, CELL_CNT_BUF);
}
