// SPDX-License-Identifier: MIT
// @bench-id: awfy-towers
// @bench-suite: awfy
// @bench-default-inner: 10
// @bench-fuel: 50000000

class TowersDisk {
  size: i32;
  next: TowersDisk | null;

  constructor(size: i32) {
    this.size = size;
    this.next = null;
  }
}

class Towers {
  piles: (TowersDisk | null)[];
  movesDone: i32;

  constructor() {
    this.piles = [null, null, null];
    this.movesDone = 0;
  }

  pushDisk(disk: TowersDisk, pile: i32): void {
    const top: TowersDisk | null = this.piles[pile];
    if (top !== null && disk.size >= top.size) {
      this.movesDone = -1;
      return;
    }
    disk.next = top;
    this.piles[pile] = disk;
  }

  popDiskFrom(pile: i32): TowersDisk {
    const top: TowersDisk | null = this.piles[pile];
    if (top === null) {
      this.movesDone = -1;
      return new TowersDisk(-1);
    }
    this.piles[pile] = top.next;
    top.next = null;
    return top;
  }

  moveTopDisk(fromPile: i32, toPile: i32): void {
    this.pushDisk(this.popDiskFrom(fromPile), toPile);
    this.movesDone = this.movesDone + 1;
  }

  buildTowerAt(pile: i32, disks: i32): void {
    for (let i: i32 = disks; i >= 0; i--) {
      this.pushDisk(new TowersDisk(i), pile);
    }
  }

  moveDisks(disks: i32, fromPile: i32, toPile: i32): void {
    if (disks === 1) {
      this.moveTopDisk(fromPile, toPile);
    } else {
      const otherPile: i32 = (3 - fromPile) - toPile;
      this.moveDisks(disks - 1, fromPile, otherPile);
      this.moveTopDisk(fromPile, toPile);
      this.moveDisks(disks - 1, otherPile, toPile);
    }
  }

  benchmark(): i32 {
    this.piles = [null, null, null];
    this.buildTowerAt(0, 13);
    this.movesDone = 0;
    this.moveDisks(13, 0, 1);
    return this.movesDone;
  }
}

export function main(inner: i32): i32 {
  const iters: i32 = inner > 0 ? inner : 1;
  const bench: Towers = new Towers();
  let total: i32 = 0;
  for (let i: i32 = 0; i < iters; i++) {
    const moves: i32 = bench.benchmark();
    if (moves !== 8191) {
      return -1;
    }
    total = wrapI32(total + moves);
  }
  return total;
}
