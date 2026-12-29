// SPDX-License-Identifier: MIT
// @bench-id: awfy-queens
// @bench-suite: awfy
// @bench-default-inner: 10
// @bench-fuel: 50000000
// Idiomatic tsfg refactor: Zero-GC `withScratch` + `ScratchSpan<u8|i32>` + `@no_alloc @no_gc @no_host_io` (0 allocs vs 405).

@no_alloc
@no_gc
@no_host_io
function placeQueen(
  c: i32,
  freeRows: ScratchSpan<u8>,
  freeMaxs: ScratchSpan<u8>,
  freeMins: ScratchSpan<u8>,
  queenRows: ScratchSpan<i32>,
): bool {
  for (let r: i32 = 0; r < 8; r = r + 1) {
    const ru: u32 = toU32(r);
    const mxU: u32 = toU32(c + r);
    const mnU: u32 = toU32(c - r + 7);
    if (freeRows[ru] !== 0 && freeMaxs[mxU] !== 0 && freeMins[mnU] !== 0) {
      queenRows[ru] = c;
      freeRows[ru] = 0;
      freeMaxs[mxU] = 0;
      freeMins[mnU] = 0;
      if (c === 7) {
        return true;
      }
      if (placeQueen(c + 1, freeRows, freeMaxs, freeMins, queenRows)) {
        return true;
      }
      freeRows[ru] = 1;
      freeMaxs[mxU] = 1;
      freeMins[mnU] = 1;
    }
  }
  return false;
}

@no_alloc
@no_gc
@no_host_io
function runQueensOnce(
  freeRows: ScratchSpan<u8>,
  freeMaxs: ScratchSpan<u8>,
  freeMins: ScratchSpan<u8>,
  queenRows: ScratchSpan<i32>,
): bool {
  for (let i: u32 = 0; i < 8; i = i + 1) {
    freeRows[i] = 1;
    queenRows[i] = -1;
  }
  for (let i: u32 = 0; i < 16; i = i + 1) {
    freeMaxs[i] = 1;
    freeMins[i] = 1;
  }
  return placeQueen(0, freeRows, freeMaxs, freeMins, queenRows);
}

@no_alloc
@no_gc
@no_host_io
export function main(inner: i32): i32 {
  const iters: i32 = inner > 0 ? inner : 1;
  return withScratch((arena) => {
    const freeRows: ScratchSpan<u8> = arena.allocSpan<u8>(8);
    const freeMaxs: ScratchSpan<u8> = arena.allocSpan<u8>(16);
    const freeMins: ScratchSpan<u8> = arena.allocSpan<u8>(16);
    const queenRows: ScratchSpan<i32> = arena.allocSpan<i32>(8);
    let total: i32 = 0;
    for (let i: i32 = 0; i < iters; i = i + 1) {
      let ok: bool = true;
      for (let k: i32 = 0; k < 10; k = k + 1) {
        ok = ok && runQueensOnce(freeRows, freeMaxs, freeMins, queenRows);
      }
      if (!ok) {
        return -1;
      }
      total = wrapI32(total + 1);
    }
    return total;
  });
}
