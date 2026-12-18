// SPDX-License-Identifier: MIT
// @bench-id: awfy-queens
// @bench-suite: awfy
// @bench-default-inner: 10
// @bench-fuel: 50000000

function makeBoolArray(len: i32, val: bool): bool[] {
  const arr: bool[] = [];
  for (let i: i32 = 0; i < len; i++) {
    arr.push(val);
  }
  return arr;
}

function makeI32Array(len: i32, val: i32): i32[] {
  const arr: i32[] = [];
  for (let i: i32 = 0; i < len; i++) {
    arr.push(val);
  }
  return arr;
}

class Queens {
  freeMaxs: bool[];
  freeRows: bool[];
  freeMins: bool[];
  queenRows: i32[];

  constructor() {
    this.freeMaxs = [];
    this.freeRows = [];
    this.freeMins = [];
    this.queenRows = [];
  }

  benchmark(): bool {
    let result: bool = true;
    for (let i: i32 = 0; i < 10; i++) {
      result = result && this.queens();
    }
    return result;
  }

  queens(): bool {
    this.freeRows = makeBoolArray(8, true);
    this.freeMaxs = makeBoolArray(16, true);
    this.freeMins = makeBoolArray(16, true);
    this.queenRows = makeI32Array(8, -1);
    return this.placeQueen(0);
  }

  placeQueen(c: i32): bool {
    for (let r: i32 = 0; r < 8; r++) {
      if (this.getRowColumn(r, c)) {
        this.queenRows[r] = c;
        this.setRowColumn(r, c, false);

        if (c === 7) {
          return true;
        }
        if (this.placeQueen(c + 1)) {
          return true;
        }
        this.setRowColumn(r, c, true);
      }
    }
    return false;
  }

  getRowColumn(r: i32, c: i32): bool {
    return this.freeRows[r] && this.freeMaxs[c + r] && this.freeMins[c - r + 7];
  }

  setRowColumn(r: i32, c: i32, v: bool): void {
    this.freeRows[r] = v;
    this.freeMaxs[c + r] = v;
    this.freeMins[c - r + 7] = v;
  }
}

export function main(inner: i32): i32 {
  const iters: i32 = inner > 0 ? inner : 1;
  const bench: Queens = new Queens();
  let total: i32 = 0;
  for (let i: i32 = 0; i < iters; i++) {
    if (!bench.benchmark()) {
      return -1;
    }
    total = wrapI32(total + 1);
  }
  return total;
}
