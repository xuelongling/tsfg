// SPDX-License-Identifier: MIT
// Node.js V8 ping-pong for host-vec4-pingpong (100,000 calls).
// Uses real Node-API `.node` addon when VEC4_NAPI_ADDON is provided; otherwise falls back
// to an explicitly opaque JS callback boundary (node_api.h is absent in this environment).

import { createRequire } from "node:module";

const f = Math.fround;
const bufA = new Float32Array(4);
const bufB = new Float32Array(4);
const u32A = new Uint32Array(bufA.buffer);
const u32B = new Uint32Array(bufB.buffer);

let hostStepVec4;
const napiPath = process.env.VEC4_NAPI_ADDON;
if (napiPath) {
  const require = createRequire(import.meta.url);
  const addon = require(napiPath);
  hostStepVec4 = addon.hostStepVec4;
} else {
  // JS callback boundary fallback (matches exact C11 vec4-host-dll.c semantics)
  hostStepVec4 = (in4, out4, i) => {
    const bias = f(f((i & 7) - 3) * 0.03125);
    const x = in4[0];
    const y = in4[1];
    const z = in4[2];
    const w = in4[3];
    out4[0] = f(f(f(x * 0.5) - f(y * 0.25)) + f(f(z * 0.125) + bias));
    out4[1] = f(f(f(y * 0.5) + f(x * 0.25)) - f(f(w * 0.125) - f(bias * 0.5)));
    out4[2] = f(f(f(z * 0.5) - f(w * 0.25)) + f(f(x * 0.125) + f(bias * 0.25)));
    out4[3] = f(f(f(w * 0.5) + f(z * 0.25)) - f(f(y * 0.125) - f(bias * 0.125)));
  };
}

export function main(inner) {
  const calls = inner > 0 ? (inner | 0) : 100000;
  bufA[0] = 1.0; bufA[1] = -0.5; bufA[2] = 0.25; bufA[3] = 2.0;
  bufB[0] = 0.0; bufB[1] = 0.0; bufB[2] = 0.0; bufB[3] = 0.0;
  let cur = bufA;
  let nxt = bufB;
  let curIsA = true;
  for (let i = 0; i < calls; i++) {
    hostStepVec4(cur, nxt, i);
    const tmp = cur;
    cur = nxt;
    nxt = tmp;
    curIsA = !curIsA;
  }
  const bits = curIsA ? u32A : u32B;
  return (bits[0] ^ bits[1] ^ bits[2] ^ bits[3]) | 0;
}
