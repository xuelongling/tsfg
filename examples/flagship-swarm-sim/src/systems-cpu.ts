// SPDX-License-Identifier: MIT
// CPU ECS Systems & Value-Plane Swarm Steering:
//   - `@system` queries using `Read<T>`, `Write<T>`, `With<T>`, `Without<T>`, `Changed<T>`, and `CommandBuffer`
//   - Pure SoA `@system` (`integrateSwarmPositions`) compiled to dual-ISA `x86-64-v2` + `avx2` (zero-FMA)
//   - Zero-GC `Vec2f` boid separation / alignment / cohesion / gravity steering + boundary bounce + projectile accounting
import {
  AgentState,
  DEFAULT_DT,
  Position,
  ProjectileTag,
  SimParams,
  SleepingTag,
  Velocity,
  WORLD_HALF,
  WORLD_SIZE,
} from './components';
import { bucketCenterVec2f } from './spatial-grid';

/**
 * Pure value-plane `Vec2f` boid steering force calculation.
 * Separation repels from local spatial cell centroid proportional to cell occupancy;
 * alignment steers toward tangential orbital flow; cohesion and gravity attract toward world center.
 */
@no_alloc
@no_gc
@no_host_io
export function computeSwarmSteeringForce(
  pos: Vec2f,
  vel: Vec2f,
  bucket: u32,
  cellDensity: u32,
  sepW: f32,
  alignW: f32,
  cohW: f32,
  gravW: f32,
): Vec2f {
  const cellCenter = bucketCenterVec2f(bucket);
  const density: f32 = toF32(cellDensity);
  const repelScale: f32 = density > 1.0 ? (sepW * 0.0078125 * (density - 1.0)) : 0.0;
  const sepForce = vecScale(vecSub(pos, cellCenter), repelScale);

  const worldCenter = vec2f(WORLD_HALF, WORLD_HALF);
  const toCenter = vecSub(worldCenter, pos);
  const cohForce = vecScale(toCenter, cohW * 0.015625);
  const gravForce = vecScale(toCenter, gravW * 0.00390625);

  const flow = vec2f(-toCenter.y * 0.0625, toCenter.x * 0.0625);
  const alignForce = vecScale(vecSub(flow, vel), alignW * 0.125);

  return vecAdd(vecAdd(sepForce, alignForce), vecAdd(cohForce, gravForce));
}

/**
 * Dual-ISA auto-vectorized SoA position integration `@system` (`tsfg_sys_integrateSwarmPositions_v2`
 * and `tsfg_sys_integrateSwarmPositions_avx2`, strict IEEE-754 zero-FMA).
 */
@no_alloc
@no_gc
@no_host_io
@system
export function integrateSwarmPositions(
  q: Query<[Write<Position>, Read<Velocity>, With<AgentState>, Without<SleepingTag>]>,
  dt: f32,
): void {
  for (const [pos, vel] of q) {
    pos.x = pos.x + vel.vx * dt;
    pos.y = pos.y + vel.vy * dt;
  }
}

/**
 * ECS v2 filtered steering & deterministic `CommandBuffer` projectile lifecycle `@system`.
 * Reacts on `Changed<SimParams>` chunks while filtering `With<AgentState>` & `Without<SleepingTag>`,
 * spawning/despawning deterministic projectiles via the wave-barrier `CommandBuffer`.
 */
@no_alloc
@no_gc
@no_host_io
@system
export function steerSwarmAndProjectiles(
  q: Query<[Read<Position>, Write<Velocity>, With<AgentState>, Without<SleepingTag>, Changed<SimParams>]>,
  cmds: CommandBuffer,
): void {
  for (const [pos, vel] of q) {
    const p = vec2f(pos.x, pos.y);
    const v = vec2f(vel.vx, vel.vy);
    const accel = computeSwarmSteeringForce(p, v, 0, 4, 1.25, 0.75, 0.5, 1.0);
    const nextVel = vecClamp(
      vecAdd(v, vecScale(accel, DEFAULT_DT)),
      vec2f(-16.0, -16.0),
      vec2f(16.0, 16.0),
    );
    vel.vx = nextVel.x;
    vel.vy = nextVel.y;

    const speedSq: f32 = vecLengthSq(nextVel);
    if (speedSq > 64.0) {
      const proj = cmds.spawn(new Position(), new Velocity(), new ProjectileTag());
      cmds.addComponent<AgentState>(proj, new AgentState());
      cmds.removeComponent<SleepingTag>(proj);
      cmds.despawn(proj);
    }
  }
}

/**
 * Secondary filtered `@system` reacting to live `.tweak.json` `SimParams` edits on changed chunks.
 */
@no_alloc
@no_gc
@no_host_io
@system
export function applyGravityBoost(
  q: Query<[Write<Velocity>, Read<SimParams>, With<AgentState>, Without<SleepingTag>, Changed<SimParams>]>,
): void {
  for (const [vel, params] of q) {
    vel.vx = vel.vx + params.gravityWeight * params.dt;
    vel.vy = vel.vy - params.cohesionWeight * params.dt;
  }
}

/**
 * Zero-GC batch swarm update operating on a single non-aliasing packed SoA `Span<f32>`
 * (`[posX, posY, velX, velY]`) and read-only `ReadScratchSpan<u32>` spatial grid
 * (`[entityBuckets, bucketCounts]`).
 */
@no_alloc
@no_gc
@no_host_io
export function stepSwarmBatch(
  soaState: Span<f32>,
  gridData: ReadScratchSpan<u32>,
  count: u32,
  frameIdx: u32,
  sepW: f32,
  alignW: f32,
  cohW: f32,
  gravW: f32,
  maxSpeed: f32,
  dt: f32,
): u32 {
  const minVel = vec2f(-maxSpeed, -maxSpeed);
  const maxVel = vec2f(maxSpeed, maxSpeed);
  const offY: u32 = count;
  const offVx: u32 = count * 2;
  const offVy: u32 = count * 3;
  let projEvents: u32 = 0;

  for (let i: u32 = 0; i < count; i = i + 1) {
    const px0: f32 = soaState[i];
    const py0: f32 = soaState[offY + i];
    const vx0: f32 = soaState[offVx + i];
    const vy0: f32 = soaState[offVy + i];
    const bucket: u32 = gridData[i];
    const density: u32 = gridData[count + bucket];

    const accel = computeSwarmSteeringForce(
      vec2f(px0, py0),
      vec2f(vx0, vy0),
      bucket,
      density,
      sepW,
      alignW,
      cohW,
      gravW,
    );
    const vClamped = vecClamp(vecAdd(vec2f(vx0, vy0), vecScale(accel, dt)), minVel, maxVel);
    let vx: f32 = vClamped.x;
    let vy: f32 = vClamped.y;
    let px: f32 = px0 + vx * dt;
    let py: f32 = py0 + vy * dt;

    if (px < 0.0) {
      px = -px;
      vx = -vx;
    } else if (px >= WORLD_SIZE) {
      px = 512.0 - px;
      vx = -vx;
    }
    if (py < 0.0) {
      py = -py;
      vy = -vy;
    } else if (py >= WORLD_SIZE) {
      py = 512.0 - py;
      vy = -vy;
    }

    soaState[i] = px;
    soaState[offY + i] = py;
    soaState[offVx + i] = vx;
    soaState[offVy + i] = vy;

    if (((i + frameIdx * 17) & 4095) === 0 && vecDot(vec2f(vx, vy), vec2f(vx, vy)) > 1.0) {
      projEvents = projEvents + 1;
    }
  }
  return projEvents;
}

/**
 * Pure ScratchSpan overload for zero-GC tile simulations.
 */
@no_alloc
@no_gc
@no_host_io
export function stepSwarmBatchScratch(
  soaState: ScratchSpan<f32>,
  gridData: ReadScratchSpan<u32>,
  count: u32,
  frameIdx: u32,
  sepW: f32,
  alignW: f32,
  cohW: f32,
  gravW: f32,
  maxSpeed: f32,
  dt: f32,
): u32 {
  const minVel = vec2f(-maxSpeed, -maxSpeed);
  const maxVel = vec2f(maxSpeed, maxSpeed);
  const offY: u32 = count;
  const offVx: u32 = count * 2;
  const offVy: u32 = count * 3;
  let projEvents: u32 = 0;

  for (let i: u32 = 0; i < count; i = i + 1) {
    const px0: f32 = soaState[i];
    const py0: f32 = soaState[offY + i];
    const vx0: f32 = soaState[offVx + i];
    const vy0: f32 = soaState[offVy + i];
    const bucket: u32 = gridData[i];
    const density: u32 = gridData[count + bucket];

    const accel = computeSwarmSteeringForce(
      vec2f(px0, py0),
      vec2f(vx0, vy0),
      bucket,
      density,
      sepW,
      alignW,
      cohW,
      gravW,
    );
    const vClamped = vecClamp(vecAdd(vec2f(vx0, vy0), vecScale(accel, dt)), minVel, maxVel);
    let vx: f32 = vClamped.x;
    let vy: f32 = vClamped.y;
    let px: f32 = px0 + vx * dt;
    let py: f32 = py0 + vy * dt;

    if (px < 0.0) {
      px = -px;
      vx = -vx;
    } else if (px >= WORLD_SIZE) {
      px = 512.0 - px;
      vx = -vx;
    }
    if (py < 0.0) {
      py = -py;
      vy = -vy;
    } else if (py >= WORLD_SIZE) {
      py = 512.0 - py;
      vy = -vy;
    }

    soaState[i] = px;
    soaState[offY + i] = py;
    soaState[offVx + i] = vx;
    soaState[offVy + i] = vy;

    if (((i + frameIdx * 17) & 4095) === 0 && vecDot(vec2f(vx, vy), vec2f(vx, vy)) > 1.0) {
      projEvents = projEvents + 1;
    }
  }
  return projEvents;
}
