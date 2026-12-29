// SPDX-License-Identifier: MIT
// Idiomatic Float32Array snapshot-cow-100k benchmark (600 frames, 100,000 entities x 16 B = 1.6 MB).
// Measures full-copy naive ring (Float32Array.slice) and 4,096-entity page-CoW ring.
// Compatible with Node.js V8 (JIT / --jitless), Bun JSC, and QuickJS (standalone self-timed).

const N = 100000;
const FRAMES = 600;
const PAGE_SIZE = 4096;
const NUM_PAGES = Math.ceil(N / PAGE_SIZE); // 25
const RING_CAP = 64;
const FLOATS_PER_ENTITY = 4;

const f = Math.fround;
function nowMs() {
  if (typeof process !== "undefined" && process.hrtime && process.hrtime.bigint) {
    return Number(process.hrtime.bigint()) / 1e6;
  }
  if (typeof performance !== "undefined" && performance.now) {
    return performance.now();
  }
  return Date.now();
}

function seedFlat(buf) {
  for (let i = 0; i < N; i++) {
    const o = i * 4;
    buf[o] = f(((i & 1023) - 512) * 0.25);
    buf[o + 1] = f((((i * 3) & 1023) - 512) * 0.125);
    buf[o + 2] = 0.25;
    buf[o + 3] = -0.125;
  }
}

function checksumFlat(buf) {
  const u32 = new Uint32Array(buf.buffer, buf.byteOffset, buf.length);
  let chk = 0;
  for (let i = 0; i < N; i++) {
    const o = i * 4;
    chk = (Math.imul(chk, 31) ^ u32[o] ^ u32[o + 1]) | 0;
  }
  return chk | 0;
}

function checksumPages(pages) {
  const views = pages.map((p) => new Uint32Array(p.buffer, p.byteOffset, p.length));
  let chk = 0;
  for (let i = 0; i < N; i++) {
    const v = views[(i / PAGE_SIZE) | 0];
    const o = (i & (PAGE_SIZE - 1)) * 4;
    chk = (Math.imul(chk, 31) ^ v[o] ^ v[o + 1]) | 0;
  }
  return chk | 0;
}

export function runSnapshotCow(frames = FRAMES, nowMsFn = null) {
  const clockMs = nowMsFn || nowMs;
  // 1. Full-copy naive ring (Float32Array.slice -> 1.6 MB/frame)
  const liveFull = new Float32Array(N * FLOATS_PER_ENTITY);
  seedFlat(liveFull);
  const fullRing = new Array(RING_CAP);

  const tf0 = clockMs();
  for (let fr = 0; fr < frames; fr++) {
    fullRing[fr % RING_CAP] = liveFull.slice();
    const page = fr % NUM_PAGES;
    const start = page * PAGE_SIZE;
    const end = Math.min(start + PAGE_SIZE, N);
    for (let i = start; i < end; i++) {
      const o = i * 4;
      liveFull[o] = f(liveFull[o] + liveFull[o + 2]);
      liveFull[o + 1] = f(liveFull[o + 1] + liveFull[o + 3]);
    }
  }
  const tf1 = clockMs();
  const fullMs = Math.max(0, tf1 - tf0);
  const fullChk = checksumFlat(liveFull);

  // 2. 4,096-entity page-CoW ring (slice only the 1 dirty 64 KB page/frame)
  seedFlat(liveFull);
  const livePages = new Array(NUM_PAGES);
  for (let p = 0; p < NUM_PAGES; p++) {
    const s = p * PAGE_SIZE * 4;
    const e = Math.min(s + PAGE_SIZE * 4, N * 4);
    const pg = new Float32Array(PAGE_SIZE * 4);
    pg.set(liveFull.subarray(s, e));
    livePages[p] = pg;
  }
  const cowRing = new Array(RING_CAP);

  const tc0 = clockMs();
  for (let fr = 0; fr < frames; fr++) {
    cowRing[fr % RING_CAP] = livePages.slice();
    const page = fr % NUM_PAGES;
    const copy = livePages[page].slice();
    const count = Math.min(PAGE_SIZE, N - page * PAGE_SIZE);
    for (let k = 0; k < count; k++) {
      const o = k * 4;
      copy[o] = f(copy[o] + copy[o + 2]);
      copy[o + 1] = f(copy[o + 1] + copy[o + 3]);
    }
    livePages[page] = copy;
  }
  const tc1 = clockMs();
  const cowMs = Math.max(0, tc1 - tc0);
  const cowChk = checksumPages(livePages);
  if (fullChk !== cowChk) {
    throw new Error(`CHECKSUM_MISMATCH full=${fullChk} cow=${cowChk}`);
  }

  return {
    status: "ok",
    entities: N,
    frames,
    ringCap: RING_CAP,
    checksum: cowChk,
    fullCopyTotalMs: Number(fullMs.toFixed(4)),
    fullCopyUsPerFrame: Number(((fullMs * 1000) / frames).toFixed(3)),
    cow4096PageTotalMs: Number(cowMs.toFixed(4)),
    cow4096PageUsPerFrame: Number(((cowMs * 1000) / frames).toFixed(3)),
  };
}

export function main() {
  return runSnapshotCow(FRAMES).checksum;
}

if (typeof process !== "undefined" && Array.isArray(process.argv) && process.argv[1] && process.argv[1].endsWith("snapshot-cow-ref.mjs")) {
  let frames = FRAMES;
  for (let i = 2; i < process.argv.length; i++) {
    if (process.argv[i] === "--frames" && i + 1 < process.argv.length) frames = Number.parseInt(process.argv[++i], 10) || FRAMES;
  }
  process.stdout.write(`${JSON.stringify(runSnapshotCow(frames))}\n`);
}
