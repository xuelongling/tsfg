// SPDX-License-Identifier: MIT
// Flagship Swarm & Projectile Simulation — Project Entrypoint & Deterministic Verification Harness.
import { DEFAULT_DT, GRID_BUCKETS } from './components';
import { encodeWorldSnapshotHash, encodeWorldSnapshotHashScratch } from './codec-snapshot';
import { buildSpatialHistogram, buildSpatialHistogramScratch } from './spatial-grid';
import { computeSwarmSteeringForce, stepSwarmBatch, stepSwarmBatchScratch } from './systems-cpu';

export {
  AgentState,
  DEFAULT_DT,
  GRID_BUCKETS,
  GRID_DIM,
  Position,
  ProjectileTag,
  SimParams,
  SleepingTag,
  SpatialCell,
  Velocity,
  WORLD_SIZE,
  WorldBounds,
} from './components';
export { buildSpatialHistogram, worldPosToBucket } from './spatial-grid';
export {
  applyGravityBoost,
  computeSwarmSteeringForce,
  integrateSwarmPositions,
  steerSwarmAndProjectiles,
  stepSwarmBatch,
} from './systems-cpu';
export { encodeWorldSnapshotHash } from './codec-snapshot';

/**
 * Deterministic initial position/velocity seed for entity `i` (matches C11 host & GPU reference).
 */
@no_alloc
@no_gc
@no_host_io
export function initEntityPosX(i: u32): f32 {
  const h: u32 = ((i * 2654435761) ^ 0x9E3779B9) & 0xFFFF;
  return toF32(h) * 0.00390625;
}

@no_alloc
@no_gc
@no_host_io
export function initEntityPosY(i: u32): f32 {
  const h: u32 = (((i + 1) * 2246822519) ^ 0x85EBCA6B) & 0xFFFF;
  return toF32(h) * 0.00390625;
}

@no_alloc
@no_gc
@no_host_io
export function initEntityVelX(i: u32): f32 {
  const s: i32 = toI32(((i * 1103515245 + 12345) >>> 16) & 63) - 32;
  return toF32(s) * 0.25;
}

@no_alloc
@no_gc
@no_host_io
export function initEntityVelY(i: u32): f32 {
  const s: i32 = toI32(((i * 214013 + 2531011) >>> 16) & 63) - 32;
  return toF32(s) * 0.25;
}

/**
 * Single zero-GC simulation frame tick locked by `tsfg.project.json` `effectPolicies`
 * (`@no_alloc @no_gc @no_host_io`):
 *   1. Spatial hash bucket histogram + prefix-sum (`withScratch` + `ScratchSpan<u32>`)
 *   2. Boid separation/alignment/cohesion/gravity steering + boundary bounce (`Vec2f`)
 *   3. Compact little-endian binary snapshot encoding & FNV-1a/CRC32 fingerprint (`ByteWriter`/`ByteReader`)
 */
@no_alloc
@no_gc
@no_host_io
export function stepSwarmFrameTick(
  soaState: Span<f32>,
  count: u32,
  frameIdx: u32,
  sepW: f32,
  alignW: f32,
  cohW: f32,
  gravW: f32,
  maxSpeed: f32,
  dt: f32,
): u32 {
  return withScratch((frameArena) => {
    const gridData = frameArena.allocSpan<u32>(count + GRID_BUCKETS);
    const gridHash: u32 = buildSpatialHistogram(soaState, count, gridData);
    const projEvents: u32 = stepSwarmBatch(
      soaState,
      gridData,
      count,
      frameIdx,
      sepW,
      alignW,
      cohW,
      gravW,
      maxSpeed,
      dt,
    );
    return encodeWorldSnapshotHash(soaState, count, frameIdx, projEvents, gridHash);
  });
}

/**
 * End-to-end 100% zero-GC tile simulation running completely inside the epoch-guarded
 * `ValueArena` (`gcAllocDelta === 0`, `arenaUsedBytes === 0`).
 * Fits cleanly in the default 64 KiB VM scratch arena up to 1,024 entities per tile.
 */
@no_alloc
@no_gc
@no_host_io
export function runZeroGcTileSimulation(tileEntities: i32, frames: i32): u32 {
  const count: u32 = tileEntities > 0 ? toU32(tileEntities) : 0;
  const totalFrames: u32 = frames > 0 ? toU32(frames) : 0;
  return withScratch((arena) => {
    const soaState = arena.allocSpan<f32>(count * 4);
    const offY: u32 = count;
    const offVx: u32 = count * 2;
    const offVy: u32 = count * 3;

    for (let i: u32 = 0; i < count; i = i + 1) {
      soaState[i] = initEntityPosX(i);
      soaState[offY + i] = initEntityPosY(i);
      soaState[offVx + i] = initEntityVelX(i);
      soaState[offVy + i] = initEntityVelY(i);
    }

    let accHash: u32 = 2166136261;
    for (let f: u32 = 0; f < totalFrames; f = f + 1) {
      const snapHash: u32 = withScratch((frameArena) => {
        const gridData = frameArena.allocSpan<u32>(count + GRID_BUCKETS);
        const gridHash: u32 = buildSpatialHistogramScratch(soaState, count, gridData);
        const projEvents: u32 = stepSwarmBatchScratch(
          soaState,
          gridData,
          count,
          f,
          1.25,
          0.75,
          0.5,
          1.0,
          16.0,
          DEFAULT_DT,
        );
        return encodeWorldSnapshotHashScratch(soaState, count, f, projEvents, gridHash);
      });
      accHash = (accHash ^ snapHash) * 16777619;
    }
    return accHash;
  });
}

/**
 * Full-world deterministic simulation driver for VM === AOT(x86-64-v2) === AOT(avx2) parity
 * verification (e.g. 4,096 entities x 20 frames). Backing SoA array is allocated once during setup;
 * every simulation frame executes inside the `@no_alloc @no_gc @no_host_io` `stepSwarmFrameTick`.
 */
export function runSwarmSimulation(entityCount: i32, frames: i32): u32 {
  const count: u32 = entityCount > 0 ? toU32(entityCount) : 0;
  const totalFrames: u32 = frames > 0 ? toU32(frames) : 0;

  const soaArr: f32[] = [];
  for (let i: u32 = 0; i < count; i = i + 1) soaArr.push(initEntityPosX(i));
  for (let i: u32 = 0; i < count; i = i + 1) soaArr.push(initEntityPosY(i));
  for (let i: u32 = 0; i < count; i = i + 1) soaArr.push(initEntityVelX(i));
  for (let i: u32 = 0; i < count; i = i + 1) soaArr.push(initEntityVelY(i));

  const soaView = mutSpan(soaArr, 0, count * 4);
  let accHash: u32 = 2166136261;
  for (let f: u32 = 0; f < totalFrames; f = f + 1) {
    const snapHash: u32 = stepSwarmFrameTick(
      soaView,
      count,
      f,
      1.25,
      0.75,
      0.5,
      1.0,
      16.0,
      DEFAULT_DT,
    );
    accHash = (accHash ^ snapHash) * 16777619;
  }
  return accHash;
}

/**
 * Pure behavior probe exercising `computeSwarmSteeringForce` for live FunctionCell hot-reload
 * verification (`native -> bytecode -> native`).
 */
@no_alloc
@no_gc
@no_host_io
export function evaluateSwarmSteeringSample(
  px: f32,
  py: f32,
  vx: f32,
  vy: f32,
  density: u32,
  gravW: f32,
): f32 {
  const force = computeSwarmSteeringForce(
    vec2f(px, py),
    vec2f(vx, vy),
    136,
    density,
    1.25,
    0.75,
    0.5,
    gravW,
  );
  return force.x + force.y;
}

export function main(): u32 {
  return runZeroGcTileSimulation(256, 4);
}
