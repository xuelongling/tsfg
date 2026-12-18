// SPDX-License-Identifier: MIT
// @bench-id: clbg-fannkuch-redux
// @bench-suite: clbg
// @bench-default-inner: 9
// @bench-fuel: 100000000
// Idiomatic tsfg refactor: Zero-GC `withScratch` + `ScratchSpan<i32>` + `@no_alloc @no_gc @no_host_io`.

@no_alloc
@no_gc
@no_host_io
export function main(inner: i32): i32 {
  const n: i32 = inner > 0 ? inner : 1;
  const nU: u32 = toU32(n);
  return withScratch((arena) => {
    const perm: ScratchSpan<i32> = arena.allocSpan<i32>(nU);
    const perm1: ScratchSpan<i32> = arena.allocSpan<i32>(nU);
    const count: ScratchSpan<i32> = arena.allocSpan<i32>(nU);
    for (let i: i32 = 0; i < n; i = i + 1) {
      const iu: u32 = toU32(i);
      perm[iu] = 0;
      perm1[iu] = i;
      count[iu] = 0;
    }

    let maxFlipsCount: i32 = 0;
    let permCount: i32 = 0;
    let checksum: i32 = 0;
    let r: i32 = n;

    while (true) {
      while (r !== 1) {
        count[toU32(r - 1)] = r;
        r = r - 1;
      }

      for (let i: u32 = 0; i < nU; i = i + 1) {
        perm[i] = perm1[i];
      }

      let flipsCount: i32 = 0;
      let k: i32 = perm[0];
      while (k !== 0) {
        const k2: i32 = (k + 1) >> 1;
        for (let i: i32 = 0; i < k2; i = i + 1) {
          const iu: u32 = toU32(i);
          const ku: u32 = toU32(k - i);
          const temp: i32 = perm[iu];
          perm[iu] = perm[ku];
          perm[ku] = temp;
        }
        flipsCount = flipsCount + 1;
        k = perm[0];
      }

      if (flipsCount > maxFlipsCount) {
        maxFlipsCount = flipsCount;
      }
      if ((permCount & 1) === 0) {
        checksum = checksum + flipsCount;
      } else {
        checksum = checksum - flipsCount;
      }

      let done: bool = false;
      while (true) {
        if (r === n) {
          done = true;
          break;
        }
        const perm0: i32 = perm1[0];
        let i: i32 = 0;
        while (i < r) {
          const j: i32 = i + 1;
          perm1[toU32(i)] = perm1[toU32(j)];
          i = j;
        }
        const ru: u32 = toU32(r);
        perm1[ru] = perm0;
        count[ru] = count[ru] - 1;
        if (count[ru] > 0) {
          break;
        }
        r = r + 1;
      }
      if (done) {
        break;
      }
      permCount = permCount + 1;
    }

    return wrapI32(checksum * 1000 + maxFlipsCount);
  });
}
