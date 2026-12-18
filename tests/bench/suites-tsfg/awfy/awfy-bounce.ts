// SPDX-License-Identifier: MIT
// @bench-id: awfy-bounce
// @bench-suite: awfy
// @bench-default-inner: 10
// @bench-fuel: 50000000
// Idiomatic tsfg refactor: Zero-GC SoA `withScratch` + `ScratchSpan<i32>` + `@no_alloc @no_gc @no_host_io` (0 allocs vs 1020).

@no_alloc
@no_gc
@no_host_io
function bounceOnce(): i32 {
  return withScratch((arena) => {
    const ballCount: u32 = 100;
    const xs: ScratchSpan<i32> = arena.allocSpan<i32>(ballCount);
    const ys: ScratchSpan<i32> = arena.allocSpan<i32>(ballCount);
    const xVels: ScratchSpan<i32> = arena.allocSpan<i32>(ballCount);
    const yVels: ScratchSpan<i32> = arena.allocSpan<i32>(ballCount);

    let seed: i32 = 74755;
    for (let i: u32 = 0; i < ballCount; i = i + 1) {
      seed = ((seed * 1309) + 13849) & 65535;
      xs[i] = seed % 500;
      seed = ((seed * 1309) + 13849) & 65535;
      ys[i] = seed % 500;
      seed = ((seed * 1309) + 13849) & 65535;
      xVels[i] = (seed % 300) - 150;
      seed = ((seed * 1309) + 13849) & 65535;
      yVels[i] = (seed % 300) - 150;
    }

    let bounces: i32 = 0;
    const limit: i32 = 500;
    for (let step: i32 = 0; step < 50; step = step + 1) {
      for (let j: u32 = 0; j < ballCount; j = j + 1) {
        let xv: i32 = xVels[j];
        let yv: i32 = yVels[j];
        let x: i32 = xs[j] + xv;
        let y: i32 = ys[j] + yv;
        let bounced: bool = false;

        if (x > limit) {
          x = limit;
          if (xv > 0) xv = -xv;
          bounced = true;
        }
        if (x < 0) {
          x = 0;
          if (xv < 0) xv = -xv;
          bounced = true;
        }
        if (y > limit) {
          y = limit;
          if (yv > 0) yv = -yv;
          bounced = true;
        }
        if (y < 0) {
          y = 0;
          if (yv < 0) yv = -yv;
          bounced = true;
        }

        xs[j] = x;
        ys[j] = y;
        xVels[j] = xv;
        yVels[j] = yv;
        if (bounced) {
          bounces = bounces + 1;
        }
      }
    }
    return bounces;
  });
}

@no_alloc
@no_gc
@no_host_io
export function main(inner: i32): i32 {
  const iters: i32 = inner > 0 ? inner : 1;
  let total: i32 = 0;
  for (let i: i32 = 0; i < iters; i = i + 1) {
    const bounces: i32 = bounceOnce();
    if (bounces !== 1331) {
      return -1;
    }
    total = wrapI32(total + bounces);
  }
  return total;
}
