
const N = 100000, FRAMES = 60;
const u32 = new Uint32Array(1);
const f32 = new Float32Array(u32.buffer);
function bitsToF32(u) { u32[0] = u >>> 0; return f32[0]; }
const dt = bitsToF32(0x3f800001);
const px = new Float32Array(N), py = new Float32Array(N), vx = new Float32Array(N), vy = new Float32Array(N);
function seed() {
  for (let i = 0; i < N; i++) {
    if (i === 0) {
      px[0] = bitsToF32(0xbf800002); py[0] = bitsToF32(0x80000000);
      vx[0] = bitsToF32(0x3f800001); vy[0] = bitsToF32(0x80000000);
    } else if (i === 1) {
      px[1] = bitsToF32(0x00000001); py[1] = bitsToF32(0x80000001);
      vx[1] = bitsToF32(0x00000003); vy[1] = bitsToF32(0x80000003);
    } else {
      px[i] = Math.fround(((i % 512) - 256) * 0.25 + 1.0e-5 * (i % 17));
      py[i] = Math.fround((((i * 7) % 512) - 256) * 0.125);
      vx[i] = Math.fround(((i % 11) - 5) * 0.5 + 0.0009765625);
      vy[i] = Math.fround(((i % 9) - 4) * 0.375);
    }
  }
}
function integrate(px, py, vx, vy, n, dt) {
  for (let i = 0; i < n; i++) {
    px[i] = Math.fround(px[i] + Math.fround(vx[i] * dt));
    py[i] = Math.fround(py[i] + Math.fround(vy[i] * dt));
  }
}
const now = (typeof performance !== 'undefined' && performance.now) ? () => performance.now() : () => Date.now();
const samples = [];
for (let r = 0; r < 5; r++) {
  seed();
  const t0 = now();
  for (let f = 0; f < FRAMES; f++) integrate(px, py, vx, vy, N, dt);
  const t1 = now();
  samples.push(t1 - t0);
}
const out = JSON.stringify(samples);
if (typeof console !== 'undefined' && console.log) console.log(out); else print(out);
