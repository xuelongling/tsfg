// SPDX-License-Identifier: MIT
// @bench-id: awfy-storage
// @bench-suite: awfy
// @bench-default-inner: 1
// @bench-fuel: 50000000

class Random {
  seed: i32;

  constructor() {
    this.seed = 74755;
  }

  next(): i32 {
    this.seed = ((this.seed * 1309) + 13849) & 65535;
    return this.seed;
  }
}

class StorageNode {
  children: (StorageNode | null)[];

  constructor(children: (StorageNode | null)[]) {
    this.children = children;
  }
}

class Storage {
  count: i32;

  constructor() {
    this.count = 0;
  }

  benchmark(): i32 {
    const random: Random = new Random();
    this.count = 0;
    const root: StorageNode = this.buildTreeDepth(7, random);
    if (toI32(root.children.length) !== 4) {
      return -1;
    }
    return this.count;
  }

  buildTreeDepth(depth: i32, random: Random): StorageNode {
    this.count = this.count + 1;
    if (depth === 1) {
      const len: i32 = (random.next() % 10) + 1;
      const arr: (StorageNode | null)[] = [];
      for (let i: i32 = 0; i < len; i++) {
        arr.push(null);
      }
      return new StorageNode(arr);
    }
    const arr: (StorageNode | null)[] = [];
    for (let i: i32 = 0; i < 4; i++) {
      arr.push(this.buildTreeDepth(depth - 1, random));
    }
    return new StorageNode(arr);
  }
}

export function main(inner: i32): i32 {
  const iters: i32 = inner > 0 ? inner : 1;
  const bench: Storage = new Storage();
  let total: i32 = 0;
  for (let i: i32 = 0; i < iters; i++) {
    const count: i32 = bench.benchmark();
    if (count !== 5461) {
      return -1;
    }
    total = wrapI32(total + count);
  }
  return total;
}
