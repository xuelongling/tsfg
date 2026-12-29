// SPDX-License-Identifier: MIT
// Bun JavaScriptCore FFI ping-pong against vec4_host.dll (100,000 calls passing Float32Array(4) ptr()).
import { dlopen, FFIType, ptr } from "bun:ffi";

const defaultLib = process.platform === "win32" ? "vec4_host.dll" : "./libvec4_host.so";
const dllPath = process.env.VEC4_HOST_DLL || defaultLib;

const lib = dlopen(dllPath, {
  host_step_vec4: {
    args: [FFIType.ptr, FFIType.ptr, FFIType.i32],
    returns: FFIType.void,
  },
});
const hostStepVec4 = lib.symbols.host_step_vec4;

const abA = new ArrayBuffer(16);
const abB = new ArrayBuffer(16);
const bufA = new Float32Array(abA);
const bufB = new Float32Array(abB);
const u32A = new Uint32Array(abA);
const u32B = new Uint32Array(abB);
const ptrA = ptr(bufA);
const ptrB = ptr(bufB);

export function main(inner) {
  const calls = inner > 0 ? (inner | 0) : 100000;
  bufA[0] = 1.0; bufA[1] = -0.5; bufA[2] = 0.25; bufA[3] = 2.0;
  bufB[0] = 0.0; bufB[1] = 0.0; bufB[2] = 0.0; bufB[3] = 0.0;
  let curP = ptrA;
  let nxtP = ptrB;
  let curIsA = true;
  for (let i = 0; i < calls; i++) {
    hostStepVec4(curP, nxtP, i);
    const tmp = curP;
    curP = nxtP;
    nxtP = tmp;
    curIsA = !curIsA;
  }
  const bits = curIsA ? u32A : u32B;
  return (bits[0] ^ bits[1] ^ bits[2] ^ bits[3]) | 0;
}
