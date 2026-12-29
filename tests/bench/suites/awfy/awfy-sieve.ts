// SPDX-License-Identifier: MIT
// @bench-id: awfy-sieve
// @bench-suite: awfy
// @bench-default-inner: 10
// @bench-fuel: 50000000

function sieve(flags: bool[], size: i32): i32 {
  let primeCount: i32 = 0;

  for (let i: i32 = 2; i <= size; i++) {
    if (flags[i - 1]) {
      primeCount = primeCount + 1;
      let k: i32 = i + i;
      while (k <= size) {
        flags[k - 1] = false;
        k = k + i;
      }
    }
  }
  return primeCount;
}

function sieveOnce(): i32 {
  const size: i32 = 5000;
  const flags: bool[] = [];
  for (let i: i32 = 0; i < size; i++) {
    flags.push(true);
  }
  return sieve(flags, size);
}

export function main(inner: i32): i32 {
  const iters: i32 = inner > 0 ? inner : 1;
  let total: i32 = 0;
  for (let i: i32 = 0; i < iters; i++) {
    const count: i32 = sieveOnce();
    if (count !== 669) {
      return -1;
    }
    total = wrapI32(total + count);
  }
  return total;
}
