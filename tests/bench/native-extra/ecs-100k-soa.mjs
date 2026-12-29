// SPDX-License-Identifier: MIT
// Idiomatic Float32Array SoA ECS benchmark (100,000 entities x 60 frames = 6,000,000 updates).
// Exact seed & deterministic f32 bit-XOR checksum matching s10_harness.zig.
// Compatible with Node.js V8 (JIT / --jitless), Bun JSC, and QuickJS (harness-node/harness-qjs).

const N = 100000;
const bitU32 = new Uint32Array(1);
const bitF32 = new Float32Array(bitU32.buffer);

function bitsToF32(u) {
  bitU32[0] = u >>> 0;
  return bitF32[0];
}

const f = Math.fround;
const dt = bitsToF32(0x3f800001);
const px = new Float32Array(N);
const py = new Float32Array(N);
const vx = new Float32Array(N);
const vy = new Float32Array(N);
const pxBits = new Uint32Array(px.buffer);
const pyBits = new Uint32Array(py.buffer);

function seed() {
  px[0] = bitsToF32(0xbf800002);
  py[0] = bitsToF32(0x80000000);
  vx[0] = bitsToF32(0x3f800001);
  vy[0] = bitsToF32(0x80000000);
  px[1] = bitsToF32(0x00000001);
  py[1] = bitsToF32(0x80000001);
  vx[1] = bitsToF32(0x00000003);
  vy[1] = bitsToF32(0x80000003);
  const c1e5 = f(1.0e-5);
  for (let i = 2; i < N; i++) {
    px[i] = f(f(f((i % 512) - 256) * 0.25) + f(c1e5 * f(i % 17)));
    py[i] = f(f(((i * 7) % 512) - 256) * 0.125);
    vx[i] = f(f(f((i % 11) - 5) * 0.5) + 0.0009765625);
    vy[i] = f(f((i % 9) - 4) * 0.375);
  }
}

function integrate(n, stepDt) {
  for (let i = 0; i < n; i++) {
    px[i] = f(px[i] + f(vx[i] * stepDt));
    py[i] = f(py[i] + f(vy[i] * stepDt));
  }
}

export function main(inner) {
  const frames = inner > 0 ? (inner | 0) : 60;
  seed();
  for (let fr = 0; fr < frames; fr++) {
    integrate(N, dt);
  }
  let chk = 0;
  for (let i = 0; i < N; i++) {
    chk = (Math.imul(chk, 31) ^ pxBits[i] ^ pyBits[i]) | 0;
  }
  return chk | 0;
}
