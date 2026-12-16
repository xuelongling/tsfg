// SPDX-License-Identifier: MIT
// @bench-id: game-grid-astar
// @bench-suite: game
// @bench-default-inner: 16
// @bench-fuel: 100000000
// 128x128 obstacle grid binary-heap A* pathfinding across deterministic start/goal pairs.

const GRID_W: i32 = 128;
const GRID_H: i32 = 128;
const GRID_N: u32 = 16384;
const INF_COST: i32 = 1000000000;

const OFF_TERRAIN: u32 = 0;
const OFF_GSCORE: u32 = GRID_N;
const OFF_GSTAMP: u32 = GRID_N * 2;
const OFF_CLOSED: u32 = GRID_N * 3;
const OFF_HKEY: u32 = GRID_N * 4;
const OFF_HNODE: u32 = GRID_N * 5;

function makeIntArr(n: u32): i32[] {
  const arr: i32[] = [];
  for (let i: u32 = 0; i < n; i = i + 1) {
    arr.push(0);
  }
  return arr;
}

const ASTAR_BUF: i32[] = makeIntArr(GRID_N * 6);

@no_alloc
@no_gc
@no_host_io
function buildObstacleMap(buf: Span<i32>): void {
  for (let y: i32 = 0; y < GRID_H; y = y + 1) {
    for (let x: i32 = 0; x < GRID_W; x = x + 1) {
      const idx: i32 = (y << 7) | x;
      let cost: i32 = 10;
      const h: u32 = wrapU32(Math.imul(idx + 17, 1664525) ^ Math.imul(y + 31, -2048144777));
      const r: u32 = (h >>> 16) & 31;
      if (r < 6) {
        cost = 0;
      } else if (r < 12) {
        cost = 15;
      } else if (r < 16) {
        cost = 20;
      }
      if ((x === 32 || x === 64 || x === 96) && (y & 15) !== 7 && (y & 15) !== 8) {
        cost = 0;
      }
      if ((y === 40 || y === 88) && (x & 15) !== 5 && (x & 15) !== 6) {
        cost = 0;
      }
      if (x === 0 || y === 0 || x === GRID_W - 1 || y === GRID_H - 1) {
        cost = 10;
      }
      buf[OFF_TERRAIN + toU32(idx)] = cost;
    }
  }
}

@no_alloc
@no_gc
@no_host_io
function absI32(v: i32): i32 {
  return v < 0 ? -v : v;
}

@no_alloc
@no_gc
@no_host_io
function astarQuery(
  buf: Span<i32>,
  sx: i32,
  sy: i32,
  gx: i32,
  gy: i32,
  stamp: i32,
): i32 {
  const startIdx: i32 = (sy << 7) | sx;
  const goalIdx: i32 = (gy << 7) | gx;
  if (startIdx === goalIdx) {
    return 0;
  }

  const startU: u32 = toU32(startIdx);
  const startH: i32 = (absI32(sx - gx) + absI32(sy - gy)) * 10;
  buf[OFF_GSTAMP + startU] = stamp;
  buf[OFF_GSCORE + startU] = 0;
  buf[OFF_HKEY] = (startH << 14) | startIdx;
  buf[OFF_HNODE] = startIdx;
  let heapSize: i32 = 1;

  let expanded: i32 = 0;
  let foundCost: i32 = -1;

  while (heapSize > 0) {
    const cur: i32 = buf[OFF_HNODE];
    heapSize = heapSize - 1;
    if (heapSize > 0) {
      const hsU: u32 = toU32(heapSize);
      const lastKey: i32 = buf[OFF_HKEY + hsU];
      const lastNode: i32 = buf[OFF_HNODE + hsU];
      let pos: i32 = 0;
      while (true) {
        const left: i32 = (pos << 1) + 1;
        if (left >= heapSize) break;
        let smallest: i32 = left;
        const right: i32 = left + 1;
        if (right < heapSize && buf[OFF_HKEY + toU32(right)] < buf[OFF_HKEY + toU32(left)]) {
          smallest = right;
        }
        const smU: u32 = toU32(smallest);
        if (buf[OFF_HKEY + smU] >= lastKey) break;
        const posU: u32 = toU32(pos);
        buf[OFF_HKEY + posU] = buf[OFF_HKEY + smU];
        buf[OFF_HNODE + posU] = buf[OFF_HNODE + smU];
        pos = smallest;
      }
      const posU: u32 = toU32(pos);
      buf[OFF_HKEY + posU] = lastKey;
      buf[OFF_HNODE + posU] = lastNode;
    }

    const curU: u32 = toU32(cur);
    if (buf[OFF_CLOSED + curU] === stamp) {
      continue;
    }
    buf[OFF_CLOSED + curU] = stamp;
    expanded = expanded + 1;

    if (cur === goalIdx) {
      foundCost = buf[OFF_GSCORE + curU];
      break;
    }

    const curG: i32 = buf[OFF_GSCORE + curU];
    const cx: i32 = cur & 127;
    const cy: i32 = cur >> 7;

    for (let dir: i32 = 0; dir < 4; dir = dir + 1) {
      let nx: i32 = cx;
      let ny: i32 = cy;
      if (dir === 0) nx = cx + 1;
      else if (dir === 1) nx = cx - 1;
      else if (dir === 2) ny = cy + 1;
      else ny = cy - 1;

      if (nx < 0 || nx >= GRID_W || ny < 0 || ny >= GRID_H) {
        continue;
      }
      const nIdx: i32 = (ny << 7) | nx;
      const nU: u32 = toU32(nIdx);
      const stepCost: i32 = buf[OFF_TERRAIN + nU];
      if (stepCost === 0 || buf[OFF_CLOSED + nU] === stamp) {
        continue;
      }

      const ng: i32 = curG + stepCost;
      const prevG: i32 = buf[OFF_GSTAMP + nU] === stamp ? buf[OFF_GSCORE + nU] : INF_COST;
      if (ng < prevG) {
        buf[OFF_GSTAMP + nU] = stamp;
        buf[OFF_GSCORE + nU] = ng;
        const hCost: i32 = (absI32(nx - gx) + absI32(ny - gy)) * 10;
        const fKey: i32 = ((ng + hCost) << 14) | nIdx;

        let pos: i32 = heapSize;
        heapSize = heapSize + 1;
        while (pos > 0) {
          const parent: i32 = (pos - 1) >> 1;
          const parU: u32 = toU32(parent);
          if (buf[OFF_HKEY + parU] <= fKey) break;
          const posU: u32 = toU32(pos);
          buf[OFF_HKEY + posU] = buf[OFF_HKEY + parU];
          buf[OFF_HNODE + posU] = buf[OFF_HNODE + parU];
          pos = parent;
        }
        const posU: u32 = toU32(pos);
        buf[OFF_HKEY + posU] = fKey;
        buf[OFF_HNODE + posU] = nIdx;
      }
    }
  }

  return wrapI32(Math.imul(foundCost, 131) ^ expanded);
}

export function main(inner: i32): i32 {
  const queries: i32 = inner > 0 ? inner : 1;
  const buf: Span<i32> = mutSpan(ASTAR_BUF, 0, ASTAR_BUF.length);
  buildObstacleMap(buf);

  for (let i: u32 = 0; i < GRID_N; i = i + 1) {
    buf[OFF_GSTAMP + i] = 0;
    buf[OFF_CLOSED + i] = 0;
  }

  let hash: i32 = -2128831035;
  for (let q: i32 = 0; q < queries; q = q + 1) {
    const sx: i32 = 2 + ((q * 19) & 63);
    const sy: i32 = 2 + ((q * 29) & 63);
    const gx: i32 = 64 + ((q * 23 + 11) & 61);
    const gy: i32 = 64 + ((q * 37 + 7) & 61);
    const openS: i32 = buf[OFF_TERRAIN + toU32((sy << 7) | sx)] !== 0 ? sx : 0;
    const openG: i32 = buf[OFF_TERRAIN + toU32((gy << 7) | gx)] !== 0 ? gx : 127;
    const res: i32 = astarQuery(buf, openS, sy, openG, gy, q + 1);
    hash = Math.imul(hash ^ res, 16777619);
  }
  return hash;
}
