// SPDX-License-Identifier: MIT
// @bench-id: awfy-nbody
// @bench-suite: awfy
// @bench-default-inner: 250000
// @bench-fuel: 100000000
// Idiomatic tsfg refactor: Zero-GC SoA `withScratch` + `ScratchSpan<f64>` + `@no_alloc @no_gc @no_host_io`.

const PI: f64 = 3.141592653589793;
const SOLAR_MASS: f64 = 4.0 * PI * PI;
const DAYS_PER_YEAR: f64 = 365.24;

@no_alloc
@no_gc
@no_host_io
export function main(inner: i32): i32 {
  const steps: i32 = inner > 0 ? inner : 250000;
  return withScratch((arena) => {
    const bx: ScratchSpan<f64> = arena.allocSpan<f64>(5);
    const by: ScratchSpan<f64> = arena.allocSpan<f64>(5);
    const bz: ScratchSpan<f64> = arena.allocSpan<f64>(5);
    const vx: ScratchSpan<f64> = arena.allocSpan<f64>(5);
    const vy: ScratchSpan<f64> = arena.allocSpan<f64>(5);
    const vz: ScratchSpan<f64> = arena.allocSpan<f64>(5);
    const mass: ScratchSpan<f64> = arena.allocSpan<f64>(5);

    // Sun
    bx[0] = 0.0; by[0] = 0.0; bz[0] = 0.0;
    vx[0] = 0.0; vy[0] = 0.0; vz[0] = 0.0;
    mass[0] = 1.0 * SOLAR_MASS;

    // Jupiter
    bx[1] = 4.84143144246472090e+00;
    by[1] = -1.16032004402742839e+00;
    bz[1] = -1.03622044471123109e-01;
    vx[1] = 1.66007664274403694e-03 * DAYS_PER_YEAR;
    vy[1] = 7.69901118419740425e-03 * DAYS_PER_YEAR;
    vz[1] = -6.90460016972063023e-05 * DAYS_PER_YEAR;
    mass[1] = 9.54791938424326609e-04 * SOLAR_MASS;

    // Saturn
    bx[2] = 8.34336671824457987e+00;
    by[2] = 4.12479856412430479e+00;
    bz[2] = -4.03523417114321381e-01;
    vx[2] = -2.76742510726862411e-03 * DAYS_PER_YEAR;
    vy[2] = 4.99852801234917238e-03 * DAYS_PER_YEAR;
    vz[2] = 2.30417297573763929e-05 * DAYS_PER_YEAR;
    mass[2] = 2.85885980666130812e-04 * SOLAR_MASS;

    // Uranus
    bx[3] = 1.28943695621391310e+01;
    by[3] = -1.51111514016986312e+01;
    bz[3] = -2.23307578892655734e-01;
    vx[3] = 2.96460137564761618e-03 * DAYS_PER_YEAR;
    vy[3] = 2.37847173959480950e-03 * DAYS_PER_YEAR;
    vz[3] = -2.96589568540237556e-05 * DAYS_PER_YEAR;
    mass[3] = 4.36624404335156298e-05 * SOLAR_MASS;

    // Neptune
    bx[4] = 1.53796971148509165e+01;
    by[4] = -2.59193146099879641e+01;
    bz[4] = 1.79258772950371181e-01;
    vx[4] = 2.68067772490389322e-03 * DAYS_PER_YEAR;
    vy[4] = 1.62824170038242295e-03 * DAYS_PER_YEAR;
    vz[4] = -9.51592254519715870e-05 * DAYS_PER_YEAR;
    mass[4] = 5.15138902046611451e-05 * SOLAR_MASS;

    let px: f64 = 0.0;
    let py: f64 = 0.0;
    let pz: f64 = 0.0;
    for (let i: u32 = 0; i < 5; i = i + 1) {
      const m: f64 = mass[i];
      px = px + vx[i] * m;
      py = py + vy[i] * m;
      pz = pz + vz[i] * m;
    }
    vx[0] = 0.0 - (px / SOLAR_MASS);
    vy[0] = 0.0 - (py / SOLAR_MASS);
    vz[0] = 0.0 - (pz / SOLAR_MASS);

    const dt: f64 = 0.01;
    for (let step: i32 = 0; step < steps; step = step + 1) {
      for (let i: u32 = 0; i < 5; i = i + 1) {
        const ix: f64 = bx[i];
        const iy: f64 = by[i];
        const iz: f64 = bz[i];
        const im: f64 = mass[i];
        let ivx: f64 = vx[i];
        let ivy: f64 = vy[i];
        let ivz: f64 = vz[i];

        for (let j: u32 = i + 1; j < 5; j = j + 1) {
          const dx: f64 = ix - bx[j];
          const dy: f64 = iy - by[j];
          const dz: f64 = iz - bz[j];
          const dSquared: f64 = dx * dx + dy * dy + dz * dz;
          const distance: f64 = Math.sqrt(dSquared);
          const mag: f64 = dt / (dSquared * distance);
          const jm: f64 = mass[j];

          ivx = ivx - (dx * jm * mag);
          ivy = ivy - (dy * jm * mag);
          ivz = ivz - (dz * jm * mag);

          vx[j] = vx[j] + (dx * im * mag);
          vy[j] = vy[j] + (dy * im * mag);
          vz[j] = vz[j] + (dz * im * mag);
        }
        vx[i] = ivx;
        vy[i] = ivy;
        vz[i] = ivz;
      }

      for (let i: u32 = 0; i < 5; i = i + 1) {
        bx[i] = bx[i] + dt * vx[i];
        by[i] = by[i] + dt * vy[i];
        bz[i] = bz[i] + dt * vz[i];
      }
    }

    let e: f64 = 0.0;
    for (let i: u32 = 0; i < 5; i = i + 1) {
      const im: f64 = mass[i];
      const ivx: f64 = vx[i];
      const ivy: f64 = vy[i];
      const ivz: f64 = vz[i];
      e = e + (0.5 * im * (ivx * ivx + ivy * ivy + ivz * ivz));
      for (let j: u32 = i + 1; j < 5; j = j + 1) {
        const dx: f64 = bx[i] - bx[j];
        const dy: f64 = by[i] - by[j];
        const dz: f64 = bz[i] - bz[j];
        const distance: f64 = Math.sqrt(dx * dx + dy * dy + dz * dz);
        e = e - ((im * mass[j]) / distance);
      }
    }

    if (steps === 250000 && Math.abs(e - (-0.1690859889909308)) > 1e-12) {
      return -1;
    }
    if (steps === 1 && Math.abs(e - (-0.16907495402506745)) > 1e-12) {
      return -1;
    }
    return toI32(Math.floor(e * 1000000000.0 + 0.5));
  });
}
