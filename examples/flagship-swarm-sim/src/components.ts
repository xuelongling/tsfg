// SPDX-License-Identifier: MIT
// Flagship 100k-Entity Swarm & Projectile Simulation — ECS Component & Value-Plane Schemas.

export const WORLD_SIZE: f32 = 256.0;
export const WORLD_HALF: f32 = 128.0;
export const GRID_DIM: u32 = 16;
export const GRID_BUCKETS: u32 = 256;
export const CELL_SIZE: f32 = 16.0;
export const INV_CELL_SIZE: f32 = 0.0625;
export const DEFAULT_DT: f32 = 0.015625;

@value
export class WorldBounds {
  minX: f32 = 0.0;
  minY: f32 = 0.0;
  maxX: f32 = 256.0;
  maxY: f32 = 256.0;
}

@component
@abi
export class Position {
  x: f32 = 0.0;
  y: f32 = 0.0;
}

@component
@abi
export class Velocity {
  vx: f32 = 0.0;
  vy: f32 = 0.0;
}

@component
export class SpatialCell {
  cellX: u32 = 0;
  cellY: u32 = 0;
  bucket: u32 = 0;
}

@component
export class AgentState {
  energy: f32 = 100.0;
  cooldown: u32 = 0;
  faction: u8 = 0;
  alive: bool = true;
}

@component
export class ProjectileTag {
  ttl: u32 = 8;
  ownerBucket: u32 = 0;
}

@component
export class SleepingTag {
  reason: u8 = 0;
}

@component
@abi
export class SimParams {
  separationWeight: f32 = 1.25;
  alignmentWeight: f32 = 0.75;
  cohesionWeight: f32 = 0.5;
  gravityWeight: f32 = 1.0;
  maxSpeed: f32 = 16.0;
  dt: f32 = 0.015625;
}
