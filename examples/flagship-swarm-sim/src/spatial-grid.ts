// SPDX-License-Identifier: MIT
// Zero-GC Per-Frame Spatial Hash Grid: Vec2f Cell Mapping, Bucket Counting, and Exclusive Prefix-Sum Indexing.
import { GRID_BUCKETS, GRID_DIM, INV_CELL_SIZE, WORLD_SIZE } from './components';

@no_alloc
@no_gc
@no_host_io
export function worldPosToBucket(pos: Vec2f): u32 {
  const clamped = vecClamp(pos, vec2f(0.0, 0.0), vec2f(WORLD_SIZE - 0.00390625, WORLD_SIZE - 0.00390625));
  const scaled = vecScale(clamped, INV_CELL_SIZE);
  const cx: u32 = toU32(Math.trunc(toF64(scaled.x)));
  const cy: u32 = toU32(Math.trunc(toF64(scaled.y)));
  const clampedX: u32 = cx < GRID_DIM ? cx : (GRID_DIM - 1);
  const clampedY: u32 = cy < GRID_DIM ? cy : (GRID_DIM - 1);
  return clampedY * GRID_DIM + clampedX;
}

@no_alloc
@no_gc
@no_host_io
export function bucketCenterVec2f(bucket: u32): Vec2f {
  const cx: u32 = bucket & 15;
  const cy: u32 = (bucket >>> 4) & 15;
  return vec2f(toF32(cx) * 16.0 + 8.0, toF32(cy) * 16.0 + 8.0);
}

/**
 * Build per-frame spatial hash bucket counts and exclusive prefix sums completely inside
 * the epoch-guarded ValueArena (`withScratch` + `ScratchSpan<u32>`).
 * `soaState` packs `[posX(0..count), posY(count..2*count), velX(2*count..3*count), velY(3*count..4*count)]`.
 * `outGrid` packs `[entityBuckets(0..count), bucketCounts(count..count+256)]`.
 * Returns a deterministic FNV-1a digest over `(counts[b], prefix[b])` with 0 GenGc allocations.
 */
@no_alloc
@no_gc
@no_host_io
export function buildSpatialHistogram(
  soaState: ReadSpan<f32>,
  count: u32,
  outGrid: ScratchSpan<u32>,
): u32 {
  return withScratch((arena) => {
    const counts = arena.allocSpan<u32>(GRID_BUCKETS);
    const prefix = arena.allocSpan<u32>(GRID_BUCKETS);

    for (let b: u32 = 0; b < GRID_BUCKETS; b = b + 1) {
      counts[b] = 0;
    }

    for (let i: u32 = 0; i < count; i = i + 1) {
      const p = vec2f(soaState[i], soaState[count + i]);
      const bucket: u32 = worldPosToBucket(p);
      outGrid[i] = bucket;
      counts[bucket] = counts[bucket] + 1;
    }

    let running: u32 = 0;
    let hash: u32 = 2166136261;
    for (let b: u32 = 0; b < GRID_BUCKETS; b = b + 1) {
      const c: u32 = counts[b];
      prefix[b] = running;
      outGrid[count + b] = c;
      running = running + c;
      hash = (hash ^ c) * 16777619;
      hash = (hash ^ prefix[b]) * 16777619;
    }

    const prefixTotal: u32 = withScratch((inner) => {
      const roPrefix = inner.allocReadSpan<u32>(prefix);
      return roPrefix[GRID_BUCKETS - 1] + counts[GRID_BUCKETS - 1];
    });

    return (hash ^ prefixTotal) * 16777619;
  });
}

/**
 * Pure ScratchSpan overload for zero-GC tile simulations where `soaState` lives inside `withScratch`.
 */
@no_alloc
@no_gc
@no_host_io
export function buildSpatialHistogramScratch(
  soaState: ReadScratchSpan<f32>,
  count: u32,
  outGrid: ScratchSpan<u32>,
): u32 {
  return withScratch((arena) => {
    const counts = arena.allocSpan<u32>(GRID_BUCKETS);
    const prefix = arena.allocSpan<u32>(GRID_BUCKETS);

    for (let b: u32 = 0; b < GRID_BUCKETS; b = b + 1) {
      counts[b] = 0;
    }

    for (let i: u32 = 0; i < count; i = i + 1) {
      const bucket: u32 = worldPosToBucket(vec2f(soaState[i], soaState[count + i]));
      outGrid[i] = bucket;
      counts[bucket] = counts[bucket] + 1;
    }

    let running: u32 = 0;
    let hash: u32 = 2166136261;
    for (let b: u32 = 0; b < GRID_BUCKETS; b = b + 1) {
      const c: u32 = counts[b];
      prefix[b] = running;
      outGrid[count + b] = c;
      running = running + c;
      hash = (hash ^ c) * 16777619;
      hash = (hash ^ prefix[b]) * 16777619;
    }

    return (hash ^ running) * 16777619;
  });
}
