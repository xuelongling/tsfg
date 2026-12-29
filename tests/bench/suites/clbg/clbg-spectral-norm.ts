// SPDX-License-Identifier: MIT
// @bench-id: clbg-spectral-norm
// @bench-suite: clbg
// @bench-default-inner: 150
// @bench-fuel: 50000000
// Computer Language Benchmarks Game: spectral-norm (eigenvalue of infinite matrix A).

function evalA(i: i32, j: i32): f64 {
  const ij: i32 = i + j;
  const denom: i32 = ((ij * (ij + 1)) >> 1) + i + 1;
  return 1.0 / toF64(denom);
}

function multiplyAv(n: i32, v: f64[], av: f64[]): void {
  for (let i: i32 = 0; i < n; i = i + 1) {
    let sum: f64 = 0.0;
    for (let j: i32 = 0; j < n; j = j + 1) {
      sum = sum + evalA(i, j) * v[j];
    }
    av[i] = sum;
  }
}

function multiplyAtv(n: i32, v: f64[], atv: f64[]): void {
  for (let i: i32 = 0; i < n; i = i + 1) {
    let sum: f64 = 0.0;
    for (let j: i32 = 0; j < n; j = j + 1) {
      sum = sum + evalA(j, i) * v[j];
    }
    atv[i] = sum;
  }
}

function multiplyAtAv(n: i32, v: f64[], tmp: f64[], atav: f64[]): void {
  multiplyAv(n, v, tmp);
  multiplyAtv(n, tmp, atav);
}

export function main(inner: i32): i32 {
  const n: i32 = inner > 0 ? inner : 1;
  const u: f64[] = [];
  const v: f64[] = [];
  const tmp: f64[] = [];
  for (let i: i32 = 0; i < n; i = i + 1) {
    u.push(1.0);
    v.push(0.0);
    tmp.push(0.0);
  }
  for (let i: i32 = 0; i < 10; i = i + 1) {
    multiplyAtAv(n, u, tmp, v);
    multiplyAtAv(n, v, tmp, u);
  }
  let vBv: f64 = 0.0;
  let vv: f64 = 0.0;
  for (let i: i32 = 0; i < n; i = i + 1) {
    const vi: f64 = v[i];
    vBv = vBv + u[i] * vi;
    vv = vv + vi * vi;
  }
  const eigen: f64 = Math.sqrt(vBv / vv);
  return toI32(Math.round(eigen * 100000000.0));
}
