// SPDX-License-Identifier: MIT
// @bench-id: awfy-cd
// @bench-suite: awfy
// @bench-default-inner: 2
// @bench-fuel: 500000000

const MIN_X: f64 = 0.0;
const MIN_Y: f64 = 0.0;
const MAX_X: f64 = 1000.0;
const MAX_Y: f64 = 1000.0;
const MIN_Z: f64 = 0.0;
const MAX_Z: f64 = 10.0;
const PROXIMITY_RADIUS: f64 = 1.0;
const GOOD_VOXEL_SIZE: f64 = 2.0;

const COLOR_RED: i32 = 0;
const COLOR_BLACK: i32 = 1;

function compareF64(a: f64, b: f64): i32 {
  if (a === b) { return 0; }
  if (a < b) { return -1; }
  if (a > b) { return 1; }
  if (a === a) { return 1; }
  return -1;
}

@value
class Vector2D {
  x: f64;
  y: f64;

  constructor(x: f64, y: f64) {
    this.x = x;
    this.y = y;
  }

  plus(other: Vector2D): Vector2D {
    return new Vector2D(this.x + other.x, this.y + other.y);
  }

  minus(other: Vector2D): Vector2D {
    return new Vector2D(this.x - other.x, this.y - other.y);
  }
}

@value
class Vector3D {
  x: f64;
  y: f64;
  z: f64;

  constructor(x: f64, y: f64, z: f64) {
    this.x = x;
    this.y = y;
    this.z = z;
  }

  plus(other: Vector3D): Vector3D {
    return new Vector3D(this.x + other.x, this.y + other.y, this.z + other.z);
  }

  minus(other: Vector3D): Vector3D {
    return new Vector3D(this.x - other.x, this.y - other.y, this.z - other.z);
  }

  dot(other: Vector3D): f64 {
    return this.x * other.x + this.y * other.y + this.z * other.z;
  }

  squaredMagnitude(): f64 {
    return this.dot(this);
  }

  magnitude(): f64 {
    return Math.sqrt(this.squaredMagnitude());
  }

  times(amount: f64): Vector3D {
    return new Vector3D(this.x * amount, this.y * amount, this.z * amount);
  }
}

const HORIZONTAL: Vector2D = new Vector2D(GOOD_VOXEL_SIZE, 0.0);
const VERTICAL: Vector2D = new Vector2D(0.0, GOOD_VOXEL_SIZE);

@value
class CallSign {
  value: i32;

  constructor(value: i32) {
    this.value = value;
  }
}

class Aircraft {
  callsign: CallSign;
  position: Vector3D;

  constructor(callsign: CallSign, position: Vector3D) {
    this.callsign = callsign;
    this.position = position;
  }
}

class Collision {
  aircraftA: CallSign;
  aircraftB: CallSign;
  position: Vector3D;

  constructor(a: CallSign, b: CallSign, pos: Vector3D) {
    this.aircraftA = a;
    this.aircraftB = b;
    this.position = pos;
  }
}

class Motion {
  callsign: CallSign;
  posOne: Vector3D;
  posTwo: Vector3D;

  constructor(callsign: CallSign, posOne: Vector3D, posTwo: Vector3D) {
    this.callsign = callsign;
    this.posOne = posOne;
    this.posTwo = posTwo;
  }

  delta(): Vector3D {
    return this.posTwo.minus(this.posOne);
  }

  findIntersection(other: Motion): Vector3D | null {
    const init1: Vector3D = this.posOne;
    const init2: Vector3D = other.posOne;
    const vec1: Vector3D = this.delta();
    const vec2: Vector3D = other.delta();
    const radius: f64 = PROXIMITY_RADIUS;

    const a: f64 = vec2.minus(vec1).squaredMagnitude();
    if (a !== 0.0) {
      const b: f64 = 2.0 * init1.minus(init2).dot(vec1.minus(vec2));
      const c: f64 = -radius * radius + init2.minus(init1).squaredMagnitude();
      const discr: f64 = b * b - 4.0 * a * c;
      if (discr < 0.0) {
        return null;
      }
      const v1: f64 = (-b - Math.sqrt(discr)) / (2.0 * a);
      const v2: f64 = (-b + Math.sqrt(discr)) / (2.0 * a);
      if (
        v1 <= v2 &&
        ((v1 <= 1.0 && 1.0 <= v2) ||
          (v1 <= 0.0 && 0.0 <= v2) ||
          (0.0 <= v1 && v2 <= 1.0))
      ) {
        const v: f64 = v1 > 0.0 ? v1 : 0.0;
        const result1: Vector3D = init1.plus(vec1.times(v));
        const result2: Vector3D = init2.plus(vec2.times(v));
        const result: Vector3D = result1.plus(result2).times(0.5);
        if (
          result.x >= MIN_X && result.x <= MAX_X &&
          result.y >= MIN_Y && result.y <= MAX_Y &&
          result.z >= MIN_Z && result.z <= MAX_Z
        ) {
          return result;
        }
      }
      return null;
    }
    const dist: f64 = init2.minus(init1).magnitude();
    if (dist <= radius) {
      return init1.plus(init2).times(0.5);
    }
    return null;
  }
}

class RBNode {
  kx: f64;
  ky: f64;
  valVec: Vector3D | null;
  valMotions: Motion[] | null;
  valBool: bool;
  left: RBNode | null;
  right: RBNode | null;
  parent: RBNode | null;
  color: i32;

  constructor(kx: f64, ky: f64) {
    this.kx = kx;
    this.ky = ky;
    this.valVec = null;
    this.valMotions = null;
    this.valBool = false;
    this.left = null;
    this.right = null;
    this.parent = null;
    this.color = COLOR_RED;
  }

  successor(): RBNode | null {
    let x: RBNode = this;
    if (x.right !== null) {
      let cur: RBNode = x.right;
      while (cur.left !== null) {
        cur = cur.left;
      }
      return cur;
    }
    let y: RBNode | null = x.parent;
    while (y !== null && x === y.right) {
      x = y;
      y = y.parent;
    }
    return y;
  }
}

function compareKey(ax: f64, ay: f64, bx: f64, by: f64): i32 {
  const c: i32 = compareF64(ax, bx);
  if (c !== 0) {
    return c;
  }
  return compareF64(ay, by);
}

class RedBlackTree {
  root: RBNode | null;

  constructor() {
    this.root = null;
  }

  findNode(kx: f64, ky: f64): RBNode | null {
    let current: RBNode | null = this.root;
    while (current !== null) {
      const cmp: i32 = compareKey(kx, ky, current.kx, current.ky);
      if (cmp === 0) {
        return current;
      }
      if (cmp < 0) {
        current = current.left;
      } else {
        current = current.right;
      }
    }
    return null;
  }

  getVec(kx: f64, ky: f64): Vector3D | null {
    const n: RBNode | null = this.findNode(kx, ky);
    return n !== null ? n.valVec : null;
  }

  getMotions(kx: f64, ky: f64): Motion[] | null {
    const n: RBNode | null = this.findNode(kx, ky);
    return n !== null ? n.valMotions : null;
  }

  hasKey(kx: f64, ky: f64): bool {
    return this.findNode(kx, ky) !== null;
  }

  treeInsert(kx: f64, ky: f64): RBNode {
    let y: RBNode | null = null;
    let x: RBNode | null = this.root;
    while (x !== null) {
      y = x;
      const cmp: i32 = compareKey(kx, ky, x.kx, x.ky);
      if (cmp < 0) {
        x = x.left;
      } else if (cmp > 0) {
        x = x.right;
      } else {
        return x;
      }
    }
    const z: RBNode = new RBNode(kx, ky);
    z.parent = y;
    if (y === null) {
      this.root = z;
    } else if (compareKey(kx, ky, y.kx, y.ky) < 0) {
      y.left = z;
    } else {
      y.right = z;
    }
    this.fixInsert(z);
    return z;
  }

  putVec(kx: f64, ky: f64, val: Vector3D): Vector3D | null {
    const existing: RBNode | null = this.findNode(kx, ky);
    if (existing !== null) {
      const old: Vector3D | null = existing.valVec;
      existing.valVec = val;
      return old;
    }
    const node: RBNode = this.treeInsert(kx, ky);
    node.valVec = val;
    return null;
  }

  putBool(kx: f64, ky: f64, val: bool): bool {
    const existing: RBNode | null = this.findNode(kx, ky);
    if (existing !== null) {
      const old: bool = existing.valBool;
      existing.valBool = val;
      return old;
    }
    const node: RBNode = this.treeInsert(kx, ky);
    node.valBool = val;
    return false;
  }

  putMotions(kx: f64, ky: f64, val: Motion[]): void {
    const existing: RBNode | null = this.findNode(kx, ky);
    if (existing !== null) {
      existing.valMotions = val;
      return;
    }
    const node: RBNode = this.treeInsert(kx, ky);
    node.valMotions = val;
  }

  fixInsert(zIn: RBNode): void {
    let x: RBNode = zIn;
    while (x !== this.root) {
      const p: RBNode | null = x.parent;
      if (p === null || p.color !== COLOR_RED) {
        break;
      }
      const gp: RBNode | null = p.parent;
      if (gp === null) {
        break;
      }
      if (p === gp.left) {
        const y: RBNode | null = gp.right;
        if (y !== null && y.color === COLOR_RED) {
          p.color = COLOR_BLACK;
          y.color = COLOR_BLACK;
          gp.color = COLOR_RED;
          x = gp;
        } else {
          if (x === p.right) {
            x = p;
            this.leftRotate(x);
          }
          const xp: RBNode | null = x.parent;
          if (xp !== null) {
            xp.color = COLOR_BLACK;
            const xgp: RBNode | null = xp.parent;
            if (xgp !== null) {
              xgp.color = COLOR_RED;
              this.rightRotate(xgp);
            }
          }
        }
      } else {
        const y: RBNode | null = gp.left;
        if (y !== null && y.color === COLOR_RED) {
          p.color = COLOR_BLACK;
          y.color = COLOR_BLACK;
          gp.color = COLOR_RED;
          x = gp;
        } else {
          if (x === p.left) {
            x = p;
            this.rightRotate(x);
          }
          const xp: RBNode | null = x.parent;
          if (xp !== null) {
            xp.color = COLOR_BLACK;
            const xgp: RBNode | null = xp.parent;
            if (xgp !== null) {
              xgp.color = COLOR_RED;
              this.leftRotate(xgp);
            }
          }
        }
      }
    }
    const r: RBNode | null = this.root;
    if (r !== null) {
      r.color = COLOR_BLACK;
    }
  }

  remove(kx: f64, ky: f64): void {
    const z: RBNode | null = this.findNode(kx, ky);
    if (z === null) {
      return;
    }
    let y: RBNode = z;
    if (z.left !== null && z.right !== null) {
      const succ: RBNode | null = z.successor();
      if (succ !== null) {
        y = succ;
      }
    }
    const x: RBNode | null = y.left !== null ? y.left : y.right;
    const yp: RBNode | null = y.parent;
    if (x !== null) {
      x.parent = yp;
    }
    if (yp === null) {
      this.root = x;
    } else if (y === yp.left) {
      yp.left = x;
    } else {
      yp.right = x;
    }
    if (y !== z) {
      if (y.color === COLOR_BLACK) {
        this.removeFixup(x, yp);
      }
      const zp: RBNode | null = z.parent;
      const zl: RBNode | null = z.left;
      const zr: RBNode | null = z.right;
      y.parent = zp;
      y.color = z.color;
      y.left = zl;
      y.right = zr;
      if (zl !== null) { zl.parent = y; }
      if (zr !== null) { zr.parent = y; }
      if (zp === null) {
        this.root = y;
      } else if (z === zp.left) {
        zp.left = y;
      } else {
        zp.right = y;
      }
    } else if (y.color === COLOR_BLACK) {
      this.removeFixup(x, yp);
    }
  }

  removeFixup(xIn: RBNode | null, xParentIn: RBNode | null): void {
    let x: RBNode | null = xIn;
    let xParent: RBNode | null = xParentIn;
    while (x !== this.root && (x === null || x.color === COLOR_BLACK)) {
      const xp: RBNode | null = xParent;
      if (xp === null) {
        break;
      }
      if (x === xp.left) {
        let w: RBNode | null = xp.right;
        if (w !== null && w.color === COLOR_RED) {
          w.color = COLOR_BLACK;
          xp.color = COLOR_RED;
          this.leftRotate(xp);
          w = xp.right;
        }
        const wl: RBNode | null = w !== null ? w.left : null;
        const wr: RBNode | null = w !== null ? w.right : null;
        if (
          w === null ||
          ((wl === null || wl.color === COLOR_BLACK) &&
            (wr === null || wr.color === COLOR_BLACK))
        ) {
          if (w !== null) { w.color = COLOR_RED; }
          x = xp;
          xParent = xp.parent;
        } else {
          if (wr === null || wr.color === COLOR_BLACK) {
            if (wl !== null) { wl.color = COLOR_BLACK; }
            w.color = COLOR_RED;
            this.rightRotate(w);
            w = xp.right;
          }
          if (w !== null) {
            w.color = xp.color;
            const wr2: RBNode | null = w.right;
            if (wr2 !== null) { wr2.color = COLOR_BLACK; }
          }
          xp.color = COLOR_BLACK;
          this.leftRotate(xp);
          x = this.root;
          xParent = null;
        }
      } else {
        let w: RBNode | null = xp.left;
        if (w !== null && w.color === COLOR_RED) {
          w.color = COLOR_BLACK;
          xp.color = COLOR_RED;
          this.rightRotate(xp);
          w = xp.left;
        }
        const wl: RBNode | null = w !== null ? w.left : null;
        const wr: RBNode | null = w !== null ? w.right : null;
        if (
          w === null ||
          ((wr === null || wr.color === COLOR_BLACK) &&
            (wl === null || wl.color === COLOR_BLACK))
        ) {
          if (w !== null) { w.color = COLOR_RED; }
          x = xp;
          xParent = xp.parent;
        } else {
          if (wl === null || wl.color === COLOR_BLACK) {
            if (wr !== null) { wr.color = COLOR_BLACK; }
            w.color = COLOR_RED;
            this.leftRotate(w);
            w = xp.left;
          }
          if (w !== null) {
            w.color = xp.color;
            const wl2: RBNode | null = w.left;
            if (wl2 !== null) { wl2.color = COLOR_BLACK; }
          }
          xp.color = COLOR_BLACK;
          this.rightRotate(xp);
          x = this.root;
          xParent = null;
        }
      }
    }
    if (x !== null) {
      x.color = COLOR_BLACK;
    }
  }

  leftRotate(x: RBNode): void {
    const y: RBNode | null = x.right;
    if (y === null) { return; }
    const yl: RBNode | null = y.left;
    x.right = yl;
    if (yl !== null) {
      yl.parent = x;
    }
    const xp: RBNode | null = x.parent;
    y.parent = xp;
    if (xp === null) {
      this.root = y;
    } else if (x === xp.left) {
      xp.left = y;
    } else {
      xp.right = y;
    }
    y.left = x;
    x.parent = y;
  }

  rightRotate(y: RBNode): void {
    const x: RBNode | null = y.left;
    if (x === null) { return; }
    const xr: RBNode | null = x.right;
    y.left = xr;
    if (xr !== null) {
      xr.parent = y;
    }
    const yp: RBNode | null = y.parent;
    x.parent = yp;
    if (yp === null) {
      this.root = x;
    } else if (y === yp.left) {
      yp.left = x;
    } else {
      yp.right = x;
    }
    x.right = y;
    y.parent = x;
  }

  collectMissingKeys(seen: RedBlackTree, out: f64[]): void {
    let cur: RBNode | null = this.root;
    if (cur === null) { return; }
    while (cur.left !== null) {
      cur = cur.left;
    }
    while (cur !== null) {
      if (!seen.hasKey(cur.kx, cur.ky)) {
        out.push(cur.kx);
      }
      cur = cur.successor();
    }
  }

  collectMultiMotions(out: Motion[][]): void {
    let cur: RBNode | null = this.root;
    if (cur === null) { return; }
    while (cur.left !== null) {
      cur = cur.left;
    }
    while (cur !== null) {
      const ms: Motion[] | null = cur.valMotions;
      if (ms !== null && toI32(ms.length) > 1) {
        out.push(ms);
      }
      cur = cur.successor();
    }
  }
}

function isInVoxel(voxel: Vector2D, motion: Motion): bool {
  if (
    voxel.x > MAX_X || voxel.x + GOOD_VOXEL_SIZE <= MIN_X ||
    voxel.y > MAX_Y || voxel.y + GOOD_VOXEL_SIZE <= MIN_Y
  ) {
    return false;
  }
  const init: Vector3D = motion.posOne;
  const fin: Vector3D = motion.posTwo;
  const vS: f64 = GOOD_VOXEL_SIZE;
  const r: f64 = PROXIMITY_RADIUS / 2.0;
  const vX: f64 = voxel.x;
  const x0: f64 = init.x;
  const xv: f64 = fin.x - init.x;
  const vY: f64 = voxel.y;
  const y0: f64 = init.y;
  const yv: f64 = fin.y - init.y;

  let lowX: f64 = (vX - r - x0) / xv;
  let highX: f64 = (vX + vS + r - x0) / xv;
  if (xv < 0.0) {
    const tmp: f64 = lowX;
    lowX = highX;
    highX = tmp;
  }

  let lowY: f64 = (vY - r - y0) / yv;
  let highY: f64 = (vY + vS + r - y0) / yv;
  if (yv < 0.0) {
    const tmp: f64 = lowY;
    lowY = highY;
    highY = tmp;
  }

  const okX: bool =
    (xv === 0.0 && vX <= x0 + r && x0 - r <= vX + vS) ||
    (lowX <= 1.0 && 1.0 <= highX) ||
    (lowX <= 0.0 && 0.0 <= highX) ||
    (0.0 <= lowX && highX <= 1.0);
  const okY: bool =
    (yv === 0.0 && vY <= y0 + r && y0 - r <= vY + vS) ||
    (lowY <= 1.0 && 1.0 <= highY) ||
    (lowY <= 0.0 && 0.0 <= highY) ||
    (0.0 <= lowY && highY <= 1.0);
  const okXY: bool =
    xv === 0.0 || yv === 0.0 ||
    (lowY <= highX && highX <= highY) ||
    (lowY <= lowX && lowX <= highY) ||
    (lowX <= lowY && highY <= highX);
  return okX && okY && okXY;
}

function putIntoVoxelMap(voxelMap: RedBlackTree, voxel: Vector2D, motion: Motion): void {
  let arr: Motion[] | null = voxelMap.getMotions(voxel.x, voxel.y);
  if (arr === null) {
    arr = [];
    voxelMap.putMotions(voxel.x, voxel.y, arr);
  }
  arr.push(motion);
}

function recurseVoxel(voxelMap: RedBlackTree, seen: RedBlackTree, nextVoxel: Vector2D, motion: Motion): void {
  if (!isInVoxel(nextVoxel, motion)) {
    return;
  }
  if (seen.putBool(nextVoxel.x, nextVoxel.y, true)) {
    return;
  }
  putIntoVoxelMap(voxelMap, nextVoxel, motion);
  recurseVoxel(voxelMap, seen, nextVoxel.minus(HORIZONTAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.plus(HORIZONTAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.minus(VERTICAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.plus(VERTICAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.minus(HORIZONTAL).minus(VERTICAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.minus(HORIZONTAL).plus(VERTICAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.plus(HORIZONTAL).minus(VERTICAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.plus(HORIZONTAL).plus(VERTICAL), motion);
}

function voxelHash(position: Vector3D): Vector2D {
  const xDiv: i32 = toI32(position.x / GOOD_VOXEL_SIZE);
  let x: f64 = GOOD_VOXEL_SIZE * toF64(xDiv);
  if (position.x < 0.0) {
    x = x - GOOD_VOXEL_SIZE;
  }
  const yDiv: i32 = toI32(position.y / GOOD_VOXEL_SIZE);
  let y: f64 = GOOD_VOXEL_SIZE * toF64(yDiv);
  if (position.y < 0.0) {
    y = y - GOOD_VOXEL_SIZE;
  }
  return new Vector2D(x, y);
}

function drawMotionOnVoxelMap(voxelMap: RedBlackTree, motion: Motion): void {
  const seen: RedBlackTree = new RedBlackTree();
  recurseVoxel(voxelMap, seen, voxelHash(motion.posOne), motion);
}

function reduceCollisionSet(motions: Motion[]): Motion[][] {
  const voxelMap: RedBlackTree = new RedBlackTree();
  const n: i32 = toI32(motions.length);
  for (let i: i32 = 0; i < n; i = i + 1) {
    drawMotionOnVoxelMap(voxelMap, motions[i]);
  }
  const result: Motion[][] = [];
  voxelMap.collectMultiMotions(result);
  return result;
}

class CollisionDetector {
  state: RedBlackTree;

  constructor() {
    this.state = new RedBlackTree();
  }

  handleNewFrame(frame: Aircraft[]): Collision[] {
    const motions: Motion[] = [];
    const seen: RedBlackTree = new RedBlackTree();
    const fn: i32 = toI32(frame.length);
    for (let i: i32 = 0; i < fn; i = i + 1) {
      const aircraft: Aircraft = frame[i];
      const key: f64 = toF64(aircraft.callsign.value);
      let oldPosition: Vector3D | null = this.state.putVec(key, 0.0, aircraft.position);
      const newPosition: Vector3D = aircraft.position;
      seen.putBool(key, 0.0, true);
      if (oldPosition === null) {
        oldPosition = newPosition;
      }
      motions.push(new Motion(aircraft.callsign, oldPosition, newPosition));
    }
    const toRemove: f64[] = [];
    this.state.collectMissingKeys(seen, toRemove);
    const rn: i32 = toI32(toRemove.length);
    for (let i: i32 = 0; i < rn; i = i + 1) {
      this.state.remove(toRemove[i], 0.0);
    }
    const allReduced: Motion[][] = reduceCollisionSet(motions);
    const collisions: Collision[] = [];
    const arn: i32 = toI32(allReduced.length);
    for (let k: i32 = 0; k < arn; k = k + 1) {
      const reduced: Motion[] = allReduced[k];
      const mLen: i32 = toI32(reduced.length);
      for (let i: i32 = 0; i < mLen; i = i + 1) {
        const motion1: Motion = reduced[i];
        for (let j: i32 = i + 1; j < mLen; j = j + 1) {
          const motion2: Motion = reduced[j];
          const collision: Vector3D | null = motion1.findIntersection(motion2);
          if (collision !== null) {
            collisions.push(new Collision(motion1.callsign, motion2.callsign, collision));
          }
        }
      }
    }
    return collisions;
  }
}

class Simulator {
  aircraft: CallSign[];

  constructor(numAircraft: i32) {
    this.aircraft = [];
    for (let i: i32 = 0; i < numAircraft; i = i + 1) {
      this.aircraft.push(new CallSign(i));
    }
  }

  simulate(time: f64): Aircraft[] {
    const frame: Aircraft[] = [];
    const n: i32 = toI32(this.aircraft.length);
    for (let i: i32 = 0; i < n; i = i + 2) {
      const fi: f64 = toF64(i) * 3.0;
      frame.push(new Aircraft(this.aircraft[i], new Vector3D(time, Math.cos(time) * 2.0 + fi, 10.0)));
      frame.push(new Aircraft(this.aircraft[i + 1], new Vector3D(time, Math.sin(time) * 2.0 + fi, 10.0)));
    }
    return frame;
  }
}

function verifyCollisions(actualCollisions: i32, numAircrafts: i32): bool {
  if (numAircrafts === 1000) { return actualCollisions === 14484; }
  if (numAircrafts === 500) { return actualCollisions === 14484; }
  if (numAircrafts === 250) { return actualCollisions === 10830; }
  if (numAircrafts === 200) { return actualCollisions === 8655; }
  if (numAircrafts === 100) { return actualCollisions === 4305; }
  if (numAircrafts === 10) { return actualCollisions === 390; }
  if (numAircrafts === 2) { return actualCollisions === 42; }
  return actualCollisions >= 0;
}

export function main(inner: i32): i32 {
  let numAircrafts: i32 = inner < 2 ? 2 : inner;
  if ((numAircrafts & 1) !== 0) {
    numAircrafts = numAircrafts + 1;
  }
  const simulator: Simulator = new Simulator(numAircrafts);
  const detector: CollisionDetector = new CollisionDetector();
  let actualCollisions: i32 = 0;
  for (let i: i32 = 0; i < 200; i = i + 1) {
    const time: f64 = toF64(i) / 10.0;
    const collisions: Collision[] = detector.handleNewFrame(simulator.simulate(time));
    actualCollisions = actualCollisions + toI32(collisions.length);
  }
  if (!verifyCollisions(actualCollisions, numAircrafts)) {
    return -1;
  }
  return actualCollisions;
}
