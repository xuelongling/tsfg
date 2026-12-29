// SPDX-License-Identifier: MIT
// @bench-id: game-ecs-boids
// @bench-suite: game
// @bench-default-inner: 5
// @bench-fuel: 100000000
// Idiomatic tsfg refactor: Per-frame `withScratch` + `ScratchSpan<f32|i32>` spatial grid + `Vec2f` SIMD steering.

const NUM_BOIDS: u32 = 10000;
const GRID_BUCKETS: u32 = 256;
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

const POS_X: f32[] = makeFloatBuf(NUM_BOIDS);
const POS_Y: f32[] = makeFloatBuf(NUM_BOIDS);
const VEL_X: f32[] = makeFloatBuf(NUM_BOIDS);
const VEL_Y: f32[] = makeFloatBuf(NUM_BOIDS);

@no_alloc
@no_gc
@no_host_io
function initSwarm(px: f32[], py: f32[], vx: f32[], vy: f32[]): void {
  const scalePos: f32 = 0.00390625;
  const scaleVel: f32 = 0.25;
  for (let i: u32 = 0; i < NUM_BOIDS; i = i + 1) {
    const idx1: i32 = toI32(i) + 1;
    const hx: u32 = wrapU32(Math.imul(idx1, 1664525) ^ 0x5A3C9617) & 0xFFFF;
    const hy: u32 = wrapU32(Math.imul(idx1, 214013) ^ 0x3C6EF372) & 0xFFFF;
    const svx: i32 = toI32((wrapU32(Math.imul(idx1, 1103515245) + 12345) >>> 16) & 63) - 32;
    const svy: i32 = toI32((wrapU32(Math.imul(idx1, 69069) + 1) >>> 16) & 63) - 32;
    px[i] = toF32(toF32(hx) * scalePos);
    py[i] = toF32(toF32(hy) * scalePos);
    vx[i] = toF32(toF32(svx) * scaleVel);
    vy[i] = toF32(toF32(svy) * scaleVel);
  }
}

@no_alloc
@no_gc
@no_host_io
function stepBoidsTick(
  posX: f32[],
  posY: f32[],
  velX: f32[],
  velY: f32[],
  cellCnt: ScratchSpan<i32>,
  cellX: ScratchSpan<f32>,
  cellY: ScratchSpan<f32>,
  cellVx: ScratchSpan<f32>,
  cellVy: ScratchSpan<f32>,
): void {
  for (let b: u32 = 0; b < GRID_BUCKETS; b = b + 1) {
    cellCnt[b] = 0;
    cellX[b] = ZERO_F;
    cellY[b] = ZERO_F;
    cellVx[b] = ZERO_F;
    cellVy[b] = ZERO_F;
  }

  for (let i: u32 = 0; i < NUM_BOIDS; i = i + 1) {
    const px: f32 = posX[i];
    const py: f32 = posY[i];
    let cx: i32 = toI32(toF32(px * INV_CELL));
    let cy: i32 = toI32(toF32(py * INV_CELL));
    if (cx < 0) cx = 0;
    if (cx >= 16) cx = 15;
    if (cy < 0) cy = 0;
    if (cy >= 16) cy = 15;
    const b: u32 = toU32((cy << 4) | cx);
    cellCnt[b] = cellCnt[b] + 1;
    cellX[b] = toF32(cellX[b] + px);
    cellY[b] = toF32(cellY[b] + py);
    cellVx[b] = toF32(cellVx[b] + velX[i]);
    cellVy[b] = toF32(cellVy[b] + velY[i]);
  }

  for (let b: u32 = 0; b < GRID_BUCKETS; b = b + 1) {
    const cnt: i32 = cellCnt[b];
    if (cnt > 0) {
      const inv: f32 = toF32(ONE_F / toF32(cnt));
      cellX[b] = toF32(cellX[b] * inv);
      cellY[b] = toF32(cellY[b] * inv);
      cellVx[b] = toF32(cellVx[b] * inv);
      cellVy[b] = toF32(cellVy[b] * inv);
    }
  }

  const worldCenter: Vec2f = vec2f(WORLD_HALF, WORLD_HALF);
  const minVelVec: Vec2f = vec2f(MIN_SPEED, MIN_SPEED);
  const maxVelVec: Vec2f = vec2f(MAX_SPEED, MAX_SPEED);

  for (let i: u32 = 0; i < NUM_BOIDS; i = i + 1) {
    const pos0: Vec2f = vec2f(posX[i], posY[i]);
    const vel0: Vec2f = vec2f(velX[i], velY[i]);
    let cx: i32 = toI32(toF32(pos0.x * INV_CELL));
    let cy: i32 = toI32(toF32(pos0.y * INV_CELL));
    if (cx < 0) cx = 0;
    if (cx >= 16) cx = 15;
    if (cy < 0) cy = 0;
    if (cy >= 16) cy = 15;
    const b: u32 = toU32((cy << 4) | cx);

    const avgPos: Vec2f = vec2f(cellX[b], cellY[b]);
    const avgVel: Vec2f = vec2f(cellVx[b], cellVy[b]);
    const cnt: i32 = cellCnt[b];

    const coh: Vec2f = vecScale(vecSub(avgPos, pos0), COH_W);
    const ali: Vec2f = vecScale(vecSub(avgVel, vel0), ALI_W);
    const sepS: f32 = cnt > 1 ? toF32(toF32(cnt - 1) * SEP_W) : ZERO_F;
    const sep: Vec2f = vecScale(vecSub(pos0, avgPos), sepS);
    const grav: Vec2f = vecScale(vecSub(worldCenter, pos0), GRAV_W);

    const acc: Vec2f = vecAdd(vecAdd(coh, ali), vecAdd(sep, grav));
    const nextVel: Vec2f = vecClamp(vecAdd(vel0, vecScale(acc, DT)), minVelVec, maxVelVec);
    const nextPos: Vec2f = vecAdd(pos0, vecScale(nextVel, DT));

    let vx: f32 = nextVel.x;
    let vy: f32 = nextVel.y;
    let px: f32 = nextPos.x;
    let py: f32 = nextPos.y;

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

    posX[i] = px;
    posY[i] = py;
    velX[i] = vx;
    velY[i] = vy;
  }
}

@no_alloc
@no_gc
@no_host_io
function hashSwarm(posX: f32[], posY: f32[], cellCnt: ReadScratchSpan<i32>): i32 {
  let h: i32 = -2128831035;
  for (let b: u32 = 0; b < GRID_BUCKETS; b = b + 1) {
    h = Math.imul(h ^ cellCnt[b], 16777619);
  }
  for (let i: u32 = 0; i < NUM_BOIDS; i = i + 1) {
    const bx: i32 = wrapI32(f32ToU32Bits(posX[i]));
    const by: i32 = wrapI32(f32ToU32Bits(posY[i]));
    h = Math.imul(h ^ bx, 16777619);
    h = Math.imul(h ^ by, 16777619);
  }
  return h;
}

@no_alloc
@no_gc
@no_host_io
export function main(inner: i32): i32 {
  const ticks: i32 = inner > 0 ? inner : 1;
  initSwarm(POS_X, POS_Y, VEL_X, VEL_Y);
  return withScratch((arena) => {
    const cellCnt: ScratchSpan<i32> = arena.allocSpan<i32>(GRID_BUCKETS);
    const cellX: ScratchSpan<f32> = arena.allocSpan<f32>(GRID_BUCKETS);
    const cellY: ScratchSpan<f32> = arena.allocSpan<f32>(GRID_BUCKETS);
    const cellVx: ScratchSpan<f32> = arena.allocSpan<f32>(GRID_BUCKETS);
    const cellVy: ScratchSpan<f32> = arena.allocSpan<f32>(GRID_BUCKETS);
    for (let t: i32 = 0; t < ticks; t = t + 1) {
      stepBoidsTick(POS_X, POS_Y, VEL_X, VEL_Y, cellCnt, cellX, cellY, cellVx, cellVy);
    }
    return hashSwarm(POS_X, POS_Y, cellCnt);
  });
}
