// SPDX-License-Identifier: MIT
// @bench-id: awfy-sieve
// @bench-suite: awfy
// @bench-default-inner: 10
// @bench-fuel: 50000000
// Idiomatic tsfg refactor: Zero-GC `withScratch` + `ScratchSpan<u8>` + `@no_alloc @no_gc @no_host_io`.

@no_alloc
@no_gc
@no_host_io
function sieveOnce(flags: ScratchSpan<u8>, size: u32): i32 {
  for (let i: u32 = 0; i < size; i = i + 1) {
    flags[i] = 1;
  }
  let primeCount: i32 = 0;
  for (let i: u32 = 2; i <= size; i = i + 1) {
    if (flags[i - 1] !== 0) {
      primeCount = primeCount + 1;
      let k: u32 = i + i;
      while (k <= size) {
        flags[k - 1] = 0;
        k = k + i;
      }
    }
  }
  return primeCount;
}

@no_alloc
@no_gc
@no_host_io
export function main(inner: i32): i32 {
  const iters: i32 = inner > 0 ? inner : 1;
  return withScratch((arena) => {
    const size: u32 = 5000;
    const flags: ScratchSpan<u8> = arena.allocSpan<u8>(size);
    let total: i32 = 0;
    for (let i: i32 = 0; i < iters; i = i + 1) {
      const count: i32 = sieveOnce(flags, size);
      if (count !== 669) {
        return -1;
      }
      total = wrapI32(total + count);
    }
    return total;
  });
}
