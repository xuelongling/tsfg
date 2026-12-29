// SPDX-License-Identifier: MIT
// @bench-id: game-grid-astar
// @bench-suite: game
// @bench-default-inner: 16
// @bench-fuel: 100000000
// Idiomatic tsfg refactor: Zero-GC `withScratch` + `ScratchSpan<i32>` priority heap + direct packed `i32[]` columns.

const GRID_W: i32 = 128;
const GRID_H: i32 = 128;
const GRID_N: u32 = 16384;
const HEAP_CAP: u32 = 4096;
const INF_COST: i32 = 1000000000;

function makeIntArr(n: u32): i32[] {
  const arr: i32[] = [];
  for (let i: u32 = 0; i < n; i = i + 1) {
    arr.push(0);
  }
  return arr;
}

const TERRAIN: i32[] = makeIntArr(GRID_N);
const GSCORE: i32[] = makeIntArr(GRID_N);
const GSTAMP: i32[] = makeIntArr(GRID_N);
const CLOSED: i32[] = makeIntArr(GRID_N);

@no_alloc
@no_gc
@no_host_io
function buildObstacleMap(terrain: i32[]): void {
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
      terrain[toU32(idx)] = cost;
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
export function main(inner: i32): i32 {
  const queries: i32 = inner > 0 ? inner : 1;
  buildObstacleMap(TERRAIN);

  for (let i: u32 = 0; i < GRID_N; i = i + 1) {
    GSTAMP[i] = 0;
    CLOSED[i] = 0;
  }

  return withScratch((arena) => {
    const hKey: ScratchSpan<i32> = arena.allocSpan<i32>(HEAP_CAP);
    const hNode: ScratchSpan<i32> = arena.allocSpan<i32>(HEAP_CAP);
    let hash: i32 = -2128831035;

    for (let q: i32 = 0; q < queries; q = q + 1) {
      const sx0: i32 = 2 + ((q * 19) & 63);
      const sy: i32 = 2 + ((q * 29) & 63);
      const gx0: i32 = 64 + ((q * 23 + 11) & 61);
      const gy: i32 = 64 + ((q * 37 + 7) & 61);
      const sx: i32 = TERRAIN[toU32((sy << 7) | sx0)] !== 0 ? sx0 : 0;
      const gx: i32 = TERRAIN[toU32((gy << 7) | gx0)] !== 0 ? gx0 : 127;
      const stamp: i32 = q + 1;

      const startIdx: i32 = (sy << 7) | sx;
      const goalIdx: i32 = (gy << 7) | gx;
      let res: i32 = 0;
      if (startIdx !== goalIdx) {
        const startU: u32 = toU32(startIdx);
        const startH: i32 = (absI32(sx - gx) + absI32(sy - gy)) * 10;
        GSTAMP[startU] = stamp;
        GSCORE[startU] = 0;
        hKey[0] = (startH << 14) | startIdx;
        hNode[0] = startIdx;
        let heapSize: i32 = 1;
        let expanded: i32 = 0;
        let foundCost: i32 = -1;

        while (heapSize > 0) {
          const cur: i32 = hNode[0];
          heapSize = heapSize - 1;
          if (heapSize > 0) {
            const hsU: u32 = toU32(heapSize);
            const lastKey: i32 = hKey[hsU];
            const lastNode: i32 = hNode[hsU];
            let pos: i32 = 0;
            while (true) {
              const left: i32 = (pos << 1) + 1;
              if (left >= heapSize) break;
              let smallest: i32 = left;
              const right: i32 = left + 1;
              if (right < heapSize && hKey[toU32(right)] < hKey[toU32(left)]) {
                smallest = right;
              }
              const smU: u32 = toU32(smallest);
              if (hKey[smU] >= lastKey) break;
              const posU: u32 = toU32(pos);
              hKey[posU] = hKey[smU];
              hNode[posU] = hNode[smU];
              pos = smallest;
            }
            const posU: u32 = toU32(pos);
            hKey[posU] = lastKey;
            hNode[posU] = lastNode;
          }

          const curU: u32 = toU32(cur);
          if (CLOSED[curU] === stamp) {
            continue;
          }
          CLOSED[curU] = stamp;
          expanded = expanded + 1;

          if (cur === goalIdx) {
            foundCost = GSCORE[curU];
            break;
          }

          const curG: i32 = GSCORE[curU];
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
            const stepCost: i32 = TERRAIN[nU];
            if (stepCost === 0 || CLOSED[nU] === stamp) {
              continue;
            }

            const ng: i32 = curG + stepCost;
            const prevG: i32 = GSTAMP[nU] === stamp ? GSCORE[nU] : INF_COST;
            if (ng < prevG) {
              GSTAMP[nU] = stamp;
              GSCORE[nU] = ng;
              const hCost: i32 = (absI32(nx - gx) + absI32(ny - gy)) * 10;
              const fKey: i32 = ((ng + hCost) << 14) | nIdx;

              let pos: i32 = heapSize;
              heapSize = heapSize + 1;
              while (pos > 0) {
                const parent: i32 = (pos - 1) >> 1;
                const parU: u32 = toU32(parent);
                if (hKey[parU] <= fKey) break;
                const posU: u32 = toU32(pos);
                hKey[posU] = hKey[parU];
                hNode[posU] = hNode[parU];
                pos = parent;
              }
              const posU: u32 = toU32(pos);
              hKey[posU] = fKey;
              hNode[posU] = nIdx;
            }
          }
        }
        res = wrapI32(Math.imul(foundCost, 131) ^ expanded);
      }
      hash = Math.imul(hash ^ res, 16777619);
    }
    return hash;
  });
}
