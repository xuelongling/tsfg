@component
class Pos { x: f32 = 0.0; y: f32 = 0.0; }

@component
class Vel { vx: f32 = 0.0; vy: f32 = 0.0; }

@component
class Acc { ax: f32 = 0.0; ay: f32 = 0.0; }

@component
class OutI32 { q: i32 = 0; }

@component
class InI32 { a: i32 = 0; b: i32 = 1; }

@component
class Pos64 { x: f64 = 0.0; }

@component
class Vel64 { vx: f64 = 0.0; }

@system
export function integrate(q: Query<[Write<Pos>, Read<Vel>]>, dt: f32): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx * dt;
    p.y = p.y + v.vy * dt;
  }
}

@system
export function mulAdd(q: Query<[Write<Pos>, Read<Vel>, Read<Acc>]>): void {
  for (const [p, v, a] of q) {
    p.x = p.x + v.vx * a.ax;
  }
}

@system
export function addF32Cols(q: Query<[Write<Pos>, Read<Vel>]>): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx;
  }
}

@system
export function checkedDiv(q: Query<[Write<OutI32>, Read<InI32>]>): void {
  for (const [o, inp] of q) {
    o.q = inp.a / inp.b;
  }
}

@system
export function addF64Cols(q: Query<[Write<Pos64>, Read<Vel64>]>): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx;
  }
}

@system
export function branchingClamp(q: Query<[Write<Pos>, Read<Vel>]>, dt: f32): void {
  for (const [p, v] of q) {
    const nx: f32 = p.x + v.vx * dt;
    if (nx > 100.0) {
      p.x = 100.0;
    } else {
      p.x = nx;
    }
  }
}

export function main(): i32 {
  return 0;
}