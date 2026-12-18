// SPDX-License-Identifier: MIT
// @bench-id: clbg-spectral-norm
// @bench-suite: clbg
// @bench-default-inner: 150
// @bench-fuel: 50000000
// Idiomatic tsfg refactor: Zero-GC `withScratch` + `ScratchSpan<f64>` + `@no_alloc @no_gc @no_host_io`.

@no_alloc
@no_gc
@no_host_io
function evalA(i: i32, j: i32): f64 {
  const ij: i32 = i + j;
  const denom: i32 = ((ij * (ij + 1)) >> 1) + i + 1;
  return 1.0 / toF64(denom);
}

@no_alloc
@no_gc
@no_host_io
function multiplyAv(n: i32, v: ReadScratchSpan<f64>, av: ScratchSpan<f64>): void {
  for (let i: i32 = 0; i < n; i = i + 1) {
    let sum: f64 = 0.0;
    for (let j: i32 = 0; j < n; j = j + 1) {
      sum = sum + evalA(i, j) * v[toU32(j)];
    }
    av[toU32(i)] = sum;
  }
}

@no_alloc
@no_gc
@no_host_io
function multiplyAtv(n: i32, v: ReadScratchSpan<f64>, atv: ScratchSpan<f64>): void {
  for (let i: i32 = 0; i < n; i = i + 1) {
    let sum: f64 = 0.0;
    for (let j: i32 = 0; j < n; j = j + 1) {
      sum = sum + evalA(j, i) * v[toU32(j)];
    }
    atv[toU32(i)] = sum;
  }
}

@no_alloc
@no_gc
@no_host_io
function multiplyAtAv(n: i32, v: ReadScratchSpan<f64>, tmp: ScratchSpan<f64>, atav: ScratchSpan<f64>): void {
  multiplyAv(n, v, tmp);
  multiplyAtv(n, tmp, atav);
}

@no_alloc
@no_gc
@no_host_io
export function main(inner: i32): i32 {
  const n: i32 = inner > 0 ? inner : 1;
  const nU: u32 = toU32(n);
  return withScratch((arena) => {
    const u: ScratchSpan<f64> = arena.allocSpan<f64>(nU);
    const v: ScratchSpan<f64> = arena.allocSpan<f64>(nU);
    const tmp: ScratchSpan<f64> = arena.allocSpan<f64>(nU);
    for (let i: u32 = 0; i < nU; i = i + 1) {
      u[i] = 1.0;
      v[i] = 0.0;
      tmp[i] = 0.0;
    }
    for (let i: i32 = 0; i < 10; i = i + 1) {
      multiplyAtAv(n, u, tmp, v);
      multiplyAtAv(n, v, tmp, u);
    }
    let vBv: f64 = 0.0;
    let vv: f64 = 0.0;
    for (let i: u32 = 0; i < nU; i = i + 1) {
      const vi: f64 = v[i];
      vBv = vBv + u[i] * vi;
      vv = vv + vi * vi;
    }
    const eigen: f64 = Math.sqrt(vBv / vv);
    return toI32(Math.round(eigen * 100000000.0));
  });
}
