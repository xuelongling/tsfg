// SPDX-License-Identifier: MIT
// GPU Compute v2 Swarm Kernels (`@gpu_kernel({ workgroupSize: [256, 1, 1] })`):
//   Pass 1: Two-level shared-memory spatial hash bucket histogram (`declareWorkgroupShared`,
//           `gpuWorkgroupBarrier()`, `gpuAtomicAdd`).
//   Pass 2: Swarm steering (separation, alignment, cohesion, gravity), velocity clamp,
//           position integration, and reflective boundary bounce.

/**
 * Pass 1: Workgroup-shared 256-bucket spatial hash counter.
 * Each workgroup accumulates local occupancy in `WorkgroupShared<u32>(256)` (1 KiB)
 * via `gpuAtomicAdd`, synchronizes with `gpuWorkgroupBarrier()`, then flushes non-zero
 * local counts into `globalBins` with `gpuAtomicAdd`.
 */
@gpu_kernel({ workgroupSize: [256, 1, 1] })
export function gpuSpatialBucketCount(
  posX: StorageReadBuffer<f32>,
  posY: StorageReadBuffer<f32>,
  outBuckets: StorageBuffer<u32>,
  globalBins: StorageBuffer<u32>,
): void {
  const localBins = declareWorkgroupShared<u32>(256);
  const li: u32 = gpuLocalInvocationIndex();
  const gid: u32 = gpuGlobalInvocationIdX();

  localBins[li] = 0 as u32;
  gpuWorkgroupBarrier();

  let px: f32 = posX[gid];
  let py: f32 = posY[gid];
  if (px < (0.0 as f32)) {
    px = 0.0 as f32;
  }
  if (px > (255.99609375 as f32)) {
    px = 255.99609375 as f32;
  }
  if (py < (0.0 as f32)) {
    py = 0.0 as f32;
  }
  if (py > (255.99609375 as f32)) {
    py = 255.99609375 as f32;
  }

  let cx: u32 = toU32(px * (0.0625 as f32));
  let cy: u32 = toU32(py * (0.0625 as f32));
  if (cx > (15 as u32)) {
    cx = 15 as u32;
  }
  if (cy > (15 as u32)) {
    cy = 15 as u32;
  }
  const bucket: u32 = cy * (16 as u32) + cx;
  outBuckets[gid] = bucket;
  gpuAtomicAdd(localBins, bucket, 1 as u32);
  gpuWorkgroupBarrier();

  const localCount: u32 = localBins[li];
  if (localCount > (0 as u32)) {
    gpuAtomicAdd(globalBins, li, localCount);
  }
}

/**
 * Pass 2: Swarm steering & velocity/position integration reading the spatial histogram
 * produced by Pass 1 (synchronized via `VkBufferMemoryBarrier`) and caching bucket counts
 * in `WorkgroupShared<u32>(256)` for low-latency workgroup reuse.
 * `simParams` layout (f32[8]): [sepW, alignW, cohW, gravW, maxSpeed, dt, 0, 0].
 */
@gpu_kernel({ workgroupSize: [256, 1, 1] })
export function gpuSwarmIntegrate(
  posX: StorageBuffer<f32>,
  posY: StorageBuffer<f32>,
  velX: StorageBuffer<f32>,
  velY: StorageBuffer<f32>,
  buckets: StorageReadBuffer<u32>,
  globalBins: StorageReadBuffer<u32>,
  simParams: StorageReadBuffer<f32>,
): void {
  const sharedBins = declareWorkgroupShared<u32>(256);
  const li: u32 = gpuLocalInvocationIndex();
  const gid: u32 = gpuGlobalInvocationIdX();

  sharedBins[li] = globalBins[li];
  gpuWorkgroupBarrier();

  const sepW: f32 = simParams[0];
  const alignW: f32 = simParams[1];
  const cohW: f32 = simParams[2];
  const gravW: f32 = simParams[3];
  const maxSpeed: f32 = simParams[4];
  const dt: f32 = simParams[5];

  let px: f32 = posX[gid];
  let py: f32 = posY[gid];
  let vx: f32 = velX[gid];
  let vy: f32 = velY[gid];

  const bucket: u32 = buckets[gid];
  const densityU: u32 = sharedBins[bucket];
  const density: f32 = toF32(densityU);

  const cx: u32 = bucket & (15 as u32);
  const cy: u32 = ((bucket >>> (4 as i32)) as u32) & (15 as u32);
  const cellCx: f32 = toF32(cx) * (16.0 as f32) + (8.0 as f32);
  const cellCy: f32 = toF32(cy) * (16.0 as f32) + (8.0 as f32);

  // Separation away from local cell centroid weighted by local cell occupancy
  const repelScale: f32 = density > (1.0 as f32) ? (sepW * (0.0078125 as f32) * (density - (1.0 as f32))) : (0.0 as f32);
  const sepX: f32 = (px - cellCx) * repelScale;
  const sepY: f32 = (py - cellCy) * repelScale;

  // Cohesion & radial gravity toward world center (128, 128)
  const toCx: f32 = (128.0 as f32) - px;
  const toCy: f32 = (128.0 as f32) - py;
  const cohX: f32 = toCx * (cohW * (0.015625 as f32));
  const cohY: f32 = toCy * (cohW * (0.015625 as f32));
  const gravX: f32 = toCx * (gravW * (0.00390625 as f32));
  const gravY: f32 = toCy * (gravW * (0.00390625 as f32));

  // Alignment toward tangential swarm swirl flow
  const flowX: f32 = (-toCy) * (0.0625 as f32);
  const flowY: f32 = toCx * (0.0625 as f32);
  const alignX: f32 = (flowX - vx) * (alignW * (0.125 as f32));
  const alignY: f32 = (flowY - vy) * (alignW * (0.125 as f32));

  const ax: f32 = (sepX + alignX) + (cohX + gravX);
  const ay: f32 = (sepY + alignY) + (cohY + gravY);

  vx = vx + ax * dt;
  vy = vy + ay * dt;

  const negMax: f32 = -maxSpeed;
  if (vx < negMax) {
    vx = negMax;
  }
  if (vx > maxSpeed) {
    vx = maxSpeed;
  }
  if (vy < negMax) {
    vy = negMax;
  }
  if (vy > maxSpeed) {
    vy = maxSpeed;
  }

  px = px + vx * dt;
  py = py + vy * dt;

  if (px < (0.0 as f32)) {
    px = -px;
    vx = -vx;
  } else if (px >= (256.0 as f32)) {
    px = (512.0 as f32) - px;
    vx = -vx;
  }
  if (py < (0.0 as f32)) {
    py = -py;
    vy = -vy;
  } else if (py >= (256.0 as f32)) {
    py = (512.0 as f32) - py;
    vy = -vy;
  }

  posX[gid] = px;
  posY[gid] = py;
  velX[gid] = vx;
  velY[gid] = vy;
}
