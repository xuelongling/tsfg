// SPDX-License-Identifier: MIT
// @bench-id: awfy-permute
// @bench-suite: awfy
// @bench-default-inner: 10
// @bench-fuel: 50000000

class Permute {
  count: i32;
  v: i32[];

  constructor() {
    this.count = 0;
    this.v = [];
  }

  benchmark(): i32 {
    this.count = 0;
    this.v = [0, 0, 0, 0, 0, 0];
    this.permute(6);
    return this.count;
  }

  permute(n: i32): void {
    this.count = this.count + 1;
    if (n !== 0) {
      const n1: i32 = n - 1;
      this.permute(n1);
      for (let i: i32 = n1; i >= 0; i--) {
        this.swap(n1, i);
        this.permute(n1);
        this.swap(n1, i);
      }
    }
  }

  swap(i: i32, j: i32): void {
    const tmp: i32 = this.v[i];
    this.v[i] = this.v[j];
    this.v[j] = tmp;
  }
}

export function main(inner: i32): i32 {
  const iters: i32 = inner > 0 ? inner : 1;
  const bench: Permute = new Permute();
  let total: i32 = 0;
  for (let i: i32 = 0; i < iters; i++) {
    const count: i32 = bench.benchmark();
    if (count !== 8660) {
      return -1;
    }
    total = wrapI32(total + count);
  }
  return total;
}
