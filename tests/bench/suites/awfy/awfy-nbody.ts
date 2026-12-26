// SPDX-License-Identifier: MIT
// @bench-id: awfy-nbody
// @bench-suite: awfy
// @bench-default-inner: 250000
// @bench-fuel: 100000000

const PI: f64 = 3.141592653589793;
const SOLAR_MASS: f64 = 4.0 * PI * PI;
const DAYS_PER_YEAR: f64 = 365.24;

class Body {
  x: f64;
  y: f64;
  z: f64;
  vx: f64;
  vy: f64;
  vz: f64;
  mass: f64;

  constructor(x: f64, y: f64, z: f64, vx: f64, vy: f64, vz: f64, mass: f64) {
    this.x = x;
    this.y = y;
    this.z = z;
    this.vx = vx * DAYS_PER_YEAR;
    this.vy = vy * DAYS_PER_YEAR;
    this.vz = vz * DAYS_PER_YEAR;
    this.mass = mass * SOLAR_MASS;
  }

  offsetMomentum(px: f64, py: f64, pz: f64): void {
    this.vx = 0.0 - (px / SOLAR_MASS);
    this.vy = 0.0 - (py / SOLAR_MASS);
    this.vz = 0.0 - (pz / SOLAR_MASS);
  }
}

function makeSun(): Body {
  return new Body(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0);
}

function makeJupiter(): Body {
  return new Body(
    4.84143144246472090e+00,
    -1.16032004402742839e+00,
    -1.03622044471123109e-01,
    1.66007664274403694e-03,
    7.69901118419740425e-03,
    -6.90460016972063023e-05,
    9.54791938424326609e-04,
  );
}

function makeSaturn(): Body {
  return new Body(
    8.34336671824457987e+00,
    4.12479856412430479e+00,
    -4.03523417114321381e-01,
    -2.76742510726862411e-03,
    4.99852801234917238e-03,
    2.30417297573763929e-05,
    2.85885980666130812e-04,
  );
}

function makeUranus(): Body {
  return new Body(
    1.28943695621391310e+01,
    -1.51111514016986312e+01,
    -2.23307578892655734e-01,
    2.96460137564761618e-03,
    2.37847173959480950e-03,
    -2.96589568540237556e-05,
    4.36624404335156298e-05,
  );
}

function makeNeptune(): Body {
  return new Body(
    1.53796971148509165e+01,
    -2.59193146099879641e+01,
    1.79258772950371181e-01,
    2.68067772490389322e-03,
    1.62824170038242295e-03,
    -9.51592254519715870e-05,
    5.15138902046611451e-05,
  );
}

class NBodySystem {
  bodies: Body[];

  constructor() {
    this.bodies = [
      makeSun(),
      makeJupiter(),
      makeSaturn(),
      makeUranus(),
      makeNeptune(),
    ];

    let px: f64 = 0.0;
    let py: f64 = 0.0;
    let pz: f64 = 0.0;

    for (let i: i32 = 0; i < 5; i++) {
      const b: Body = this.bodies[i];
      px = px + b.vx * b.mass;
      py = py + b.vy * b.mass;
      pz = pz + b.vz * b.mass;
    }
    this.bodies[0].offsetMomentum(px, py, pz);
  }

  advance(dt: f64): void {
    const n: i32 = 5;
    for (let i: i32 = 0; i < n; i++) {
      const iBody: Body = this.bodies[i];
      for (let j: i32 = i + 1; j < n; j++) {
        const jBody: Body = this.bodies[j];
        const dx: f64 = iBody.x - jBody.x;
        const dy: f64 = iBody.y - jBody.y;
        const dz: f64 = iBody.z - jBody.z;

        const dSquared: f64 = dx * dx + dy * dy + dz * dz;
        const distance: f64 = Math.sqrt(dSquared);
        const mag: f64 = dt / (dSquared * distance);

        iBody.vx = iBody.vx - (dx * jBody.mass * mag);
        iBody.vy = iBody.vy - (dy * jBody.mass * mag);
        iBody.vz = iBody.vz - (dz * jBody.mass * mag);

        jBody.vx = jBody.vx + (dx * iBody.mass * mag);
        jBody.vy = jBody.vy + (dy * iBody.mass * mag);
        jBody.vz = jBody.vz + (dz * iBody.mass * mag);
      }
    }

    for (let i: i32 = 0; i < n; i++) {
      const body: Body = this.bodies[i];
      body.x = body.x + dt * body.vx;
      body.y = body.y + dt * body.vy;
      body.z = body.z + dt * body.vz;
    }
  }

  energy(): f64 {
    let e: f64 = 0.0;
    const n: i32 = 5;
    for (let i: i32 = 0; i < n; i++) {
      const iBody: Body = this.bodies[i];
      e = e + (0.5 * iBody.mass * (iBody.vx * iBody.vx + iBody.vy * iBody.vy + iBody.vz * iBody.vz));
      for (let j: i32 = i + 1; j < n; j++) {
        const jBody: Body = this.bodies[j];
        const dx: f64 = iBody.x - jBody.x;
        const dy: f64 = iBody.y - jBody.y;
        const dz: f64 = iBody.z - jBody.z;
        const distance: f64 = Math.sqrt(dx * dx + dy * dy + dz * dz);
        e = e - ((iBody.mass * jBody.mass) / distance);
      }
    }
    return e;
  }
}

export function main(inner: i32): i32 {
  const steps: i32 = inner > 0 ? inner : 250000;
  const system: NBodySystem = new NBodySystem();
  for (let i: i32 = 0; i < steps; i++) {
    system.advance(0.01);
  }
  const e: f64 = system.energy();
  if (steps === 250000 && Math.abs(e - (-0.1690859889909308)) > 1e-12) {
    return -1;
  }
  if (steps === 1 && Math.abs(e - (-0.16907495402506745)) > 1e-12) {
    return -1;
  }
  return toI32(Math.floor(e * 1000000000.0 + 0.5));
}
