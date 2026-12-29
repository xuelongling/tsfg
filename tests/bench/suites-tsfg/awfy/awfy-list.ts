// SPDX-License-Identifier: MIT
// @bench-id: awfy-list
// @bench-suite: awfy
// @bench-default-inner: 10
// @bench-fuel: 50000000

class Element {
  val: i32;
  next: Element | null;

  constructor(v: i32) {
    this.val = v;
    this.next = null;
  }

  length(): i32 {
    const n: Element | null = this.next;
    if (n === null) {
      return 1;
    }
    return 1 + n.length();
  }
}

function makeList(length: i32): Element | null {
  if (length === 0) {
    return null;
  }
  const e: Element = new Element(length);
  e.next = makeList(length - 1);
  return e;
}

@no_alloc
@no_gc
function isShorterThan(x: Element | null, y: Element | null): bool {
  let xTail: Element | null = x;
  let yTail: Element | null = y;

  while (yTail !== null) {
    if (xTail === null) {
      return true;
    }
    xTail = xTail.next;
    yTail = yTail.next;
  }
  return false;
}

function tail(x: Element | null, y: Element | null, z: Element | null): Element | null {
  if (isShorterThan(y, x)) {
    const xn: Element | null = x !== null ? x.next : null;
    const yn: Element | null = y !== null ? y.next : null;
    const zn: Element | null = z !== null ? z.next : null;
    return tail(
      tail(xn, y, z),
      tail(yn, z, x),
      tail(zn, x, y),
    );
  }
  return z;
}

function listOnce(): i32 {
  const result: Element | null = tail(
    makeList(15),
    makeList(10),
    makeList(6),
  );
  if (result === null) {
    return -1;
  }
  return result.length();
}

export function main(inner: i32): i32 {
  const iters: i32 = inner > 0 ? inner : 1;
  let total: i32 = 0;
  for (let i: i32 = 0; i < iters; i++) {
    const len: i32 = listOnce();
    if (len !== 10) {
      return -1;
    }
    total = wrapI32(total + len);
  }
  return total;
}
