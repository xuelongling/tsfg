// SPDX-License-Identifier: MIT
// Idiomatic Float32Array/Int32Array spatial-grid-100k benchmark (100,000 points in 256x256,
// cellSize=4.0, counting-sort rebuild + 1,000 queryRadius(r=12.0) calls).
// Compatible with Node.js V8 (JIT / --jitless), Bun JSC, and QuickJS (harness-node/harness-qjs).

const N = 100000;
const QUERIES = 1000;
const BUCKETS = 131072;
const MASK = BUCKETS - 1;
const INV_CELL = 0.25;
const RADIUS = 12.0;
const R2 = 144.0;
const HASH_PRIME_X = 73856093;
const HASH_PRIME_Y = 19349663;

const f = Math.fround;
const xs = new Float32Array(N);
const ys = new Float32Array(N);
const qx = new Float32Array(QUERIES);
const qy = new Float32Array(QUERIES);
const offsets = new Int32Array(BUCKETS + 1);
const tmpBuckets = new Int32Array(N);
const sx = new Float32Array(N);
const sy = new Float32Array(N);
const sh = new Int32Array(N);
const hitsBuf = new Int32Array(N);

let rng = 0x12345678 >>> 0;
function nextU32() {
  let x = rng;
  x = (x ^ (x << 13)) >>> 0;
  x = (x ^ (x >>> 17)) >>> 0;
  x = (x ^ (x << 5)) >>> 0;
  rng = x;
  return x;
}

const scale = 1.0 / 256.0;
for (let i = 0; i < N; i++) {
  xs[i] = f((nextU32() & 0xFFFF) * scale);
  ys[i] = f((nextU32() & 0xFFFF) * scale);
}
for (let q = 0; q < QUERIES; q++) {
  qx[q] = f((nextU32() & 0xFFFF) * scale);
  qy[q] = f((nextU32() & 0xFFFF) * scale);
}

function rebuild() {
  offsets.fill(0);
  for (let i = 0; i < N; i++) {
    const cx = Math.floor(f(xs[i] * INV_CELL)) | 0;
    const cy = Math.floor(f(ys[i] * INV_CELL)) | 0;
    const b = (Math.imul(cx, HASH_PRIME_X) ^ Math.imul(cy, HASH_PRIME_Y)) & MASK;
    tmpBuckets[i] = b;
    offsets[b] = (offsets[b] + 1) | 0;
  }
  let running = 0;
  for (let b = 0; b < BUCKETS; b++) {
    running = (running + offsets[b]) | 0;
    offsets[b] = running;
  }
  offsets[BUCKETS] = running;
  for (let i = N - 1; i >= 0; i--) {
    const b = tmpBuckets[i];
    const dst = (offsets[b] - 1) | 0;
    offsets[b] = dst;
    sx[dst] = xs[i];
    sy[dst] = ys[i];
    sh[dst] = i;
  }
}

function queryRadius(cx, cy) {
  const minCx = Math.floor(f(f(cx - RADIUS) * INV_CELL)) | 0;
  const maxCx = Math.floor(f(f(cx + RADIUS) * INV_CELL)) | 0;
  const minCy = Math.floor(f(f(cy - RADIUS) * INV_CELL)) | 0;
  const maxCy = Math.floor(f(f(cy + RADIUS) * INV_CELL)) | 0;
  let hitCount = 0;
  for (let gy = minCy; gy <= maxCy; gy++) {
    const hy = Math.imul(gy, HASH_PRIME_Y);
    for (let gx = minCx; gx <= maxCx; gx++) {
      const b = (Math.imul(gx, HASH_PRIME_X) ^ hy) & MASK;
      const s = offsets[b];
      const e = offsets[b + 1];
      for (let i = s; i < e; i++) {
        const dx = f(sx[i] - cx);
        const dy = f(sy[i] - cy);
        const d2 = f(f(dx * dx) + f(dy * dy));
        if (d2 <= R2) hitsBuf[hitCount++] = sh[i];
      }
    }
  }
  if (hitCount > 1) {
    hitsBuf.subarray(0, hitCount).sort();
    let unique = 1;
    let prev = hitsBuf[0];
    for (let i = 1; i < hitCount; i++) {
      const v = hitsBuf[i];
      if (v !== prev) {
        hitsBuf[unique++] = v;
        prev = v;
      }
    }
    return unique;
  }
  return hitCount;
}

export function runSpatialGrid(warmup = 1, iters = 5, nowMsFn = null) {
  const nowMs = nowMsFn || (() => {
    if (typeof process !== "undefined" && process.hrtime && process.hrtime.bigint) {
      return Number(process.hrtime.bigint()) / 1e6;
    }
    if (typeof performance !== "undefined" && performance.now) return performance.now();
    return Date.now();
  });
  let totalHits = 0;
  for (let w = 0; w < warmup; w++) {
    rebuild();
    let h = 0;
    for (let q = 0; q < QUERIES; q++) h += queryRadius(qx[q], qy[q]);
    totalHits = h;
  }
  const rMs = [];
  const qMs = [];
  const samplesNs = [];
  for (let it = 0; it < iters; it++) {
    const t0 = nowMs();
    rebuild();
    const t1 = nowMs();
    let h = 0;
    for (let q = 0; q < QUERIES; q++) h += queryRadius(qx[q], qy[q]);
    const t2 = nowMs();
    totalHits = h;
    const rm = Math.max(0, t1 - t0);
    const qm = Math.max(0, t2 - t1);
    rMs.push(rm);
    qMs.push(qm);
    samplesNs.push(Number(((rm + qm) * 1e6).toFixed(2)));
  }
  rMs.sort((a, b) => a - b);
  qMs.sort((a, b) => a - b);
  const mr = rMs[Math.floor(iters / 2)];
  const mq = qMs[Math.floor(iters / 2)];
  return {
    status: "ok",
    checksum: totalHits | 0,
    totalHits,
    rebuildMs: Number(mr.toFixed(4)),
    queryMs: Number(mq.toFixed(4)),
    totalMs: Number((mr + mq).toFixed(4)),
    samplesNs,
  };
}

export function main() {
  rebuild();
  let totalHits = 0;
  for (let q = 0; q < QUERIES; q++) {
    totalHits += queryRadius(qx[q], qy[q]);
  }
  return totalHits | 0;
}

if (typeof process !== "undefined" && Array.isArray(process.argv) && process.argv[1] && process.argv[1].endsWith("spatial-grid-ref.mjs")) {
  let warmup = 1;
  let iters = 5;
  for (let i = 2; i < process.argv.length; i++) {
    if (process.argv[i] === "--warmup" && i + 1 < process.argv.length) warmup = Number.parseInt(process.argv[++i], 10) || 0;
    else if (process.argv[i] === "--iters" && i + 1 < process.argv.length) iters = Math.max(1, Number.parseInt(process.argv[++i], 10) || 1);
    else if (process.argv[i] === "--smoke") { warmup = 0; iters = 1; }
  }
  process.stdout.write(`${JSON.stringify(runSpatialGrid(warmup, iters))}\n`);
}
