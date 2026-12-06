// SPDX-License-Identifier: MIT
// Stdlib & Modern TypeScript Syntax Parity Suite (VM === Windows x64 LLVM AOT):
// Verifies dynamic dense Array methods (push/pop/map/filter/reduce/find/slice/concat/reverse),
// Array & Object spread, Map<K,V>, Set<T>, String.repeat, typeof, nullish coalescing (??),
// and optional chaining (?.) across both Zig R05 VM and Windows x64 LLVM AOT.
import test from 'node:test';
import assert from 'node:assert/strict';
import { runTsOnR05ZigVm } from '../../compiler/r05-ts-driver.mjs';
import { runTsOnWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';

async function assertVmAndAotParity(source, entry, expectedI32) {
  const vm = await runTsOnR05ZigVm(source, { entry });
  assert.equal(vm.result.status, 'ok', `${entry} VM expected ok, got ${JSON.stringify(vm.result)}`);
  assert.equal(vm.result.i32, expectedI32, `${entry} VM i32 mismatch`);

  const aot = await runTsOnWindowsAot(source, { entry });
  assert.equal(aot.result.status, 'ok', `${entry} AOT expected ok, got ${JSON.stringify(aot.result)}`);
  assert.equal(aot.result.i32, expectedI32, `${entry} AOT i32 mismatch`);
}

test('Stdlib Parity: Dynamic Array push, pop & slice (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const a: number[] = [10, 20];
  const n1 = a.push(30);
  const popped = a.pop() ?? 0;
  const s = a.slice(0, 2);
  if (n1 === 3 && s.length === 2 && s[0] === 10) {
    return toI32(popped + s[1] - 8.0);
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: Dynamic Array concat & reverse (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const a: number[] = [10, 20];
  const c = a.concat([5, 7]);
  c.reverse();
  // c=[7,5,20,10] -> c[0](7) + c[1](5) + c[2](20) + c[3](10) = 42
  if (c.length === 4 && c[0] === 7) {
    return toI32(c[0] + c[1] + c[2] + c[3]);
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: Dynamic Array spread [...a, x] (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const a: number[] = [10, 20];
  const spread = [...a, 12];
  if (spread.length === 3) {
    return toI32(spread[0] + spread[1] + spread[2]);
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: Array filter & map HOFs (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const nums: number[] = [1, 2, 3, 4, 5, 6];
  const evens = nums.filter((x: number) => x % 2 === 0);
  const tripled = evens.map((x: number) => x * 3);
  // evens=[2,4,6], tripled=[6,12,18] -> 6 + 12 + 18 + 6 = 42
  if (tripled.length === 3) {
    return toI32(tripled[0] + tripled[1] + tripled[2] + 6.0);
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: Array reduce & find HOFs (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const doubled: number[] = [6, 12, 18];
  const total = doubled.reduce((acc: number, x: number) => acc + x, 0.0);
  const hit = doubled.find((x: number) => x > 10.0) ?? 0.0;
  // total=36, hit=12 -> 36 + 12 - 6 = 42
  return toI32(total + hit - 6.0);
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: Map<string, number> set, get, has, delete & size (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const m = new Map<string, number>();
  m.set("alpha", 17);
  m.set("beta", 25);
  const hasA = m.has("alpha");
  const removed = m.delete("missing");
  const sum = (m.get("alpha") ?? 0) + (m.get("beta") ?? 0);
  if (hasA && !removed && sum === 42) {
    return 42;
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: Map<string, number> key overwrite & delete removal (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const m = new Map<string, number>();
  m.set("k", 10);
  m.set("k", 42);
  const v = m.get("k") ?? 0.0;
  const del = m.delete("k");
  if (del && !m.has("k") && m.size === 0) {
    return toI32(v);
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: Set<number> collection (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const s = new Set<number>();
  s.add(10);
  s.add(20);
  s.add(20);
  const has20 = s.has(20);
  const del10 = s.delete(10);
  const has10After = s.has(10);
  if (has20 && del10 && !has10After && s.size === 1) {
    return 42;
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: String.repeat, typeof, nullish coalescing (??), optional chaining (?.) & object spread (VM === AOT)', async () => {
  const src = `
interface Config {
  base: number;
  extra: number;
}
export function main(): i32 {
  const rep = "ab".repeat(3);
  const tNum = typeof 42;
  const tStr = typeof rep;
  const tBool = typeof true;
  const cfg: Config = { base: 30.0, extra: 1.0 };
  const merged = { ...cfg, extra: 12.0 };
  const maybe: number | null = null;
  const tNull = typeof maybe;
  const fallback = maybe ?? 10.0;
  const present: number | undefined = 32.0;
  const picked = present ?? 99.0;
  const opt: Config | null = merged;
  const readExtra = opt?.extra;
  if (rep === "ababab" && tNum === "number" && tStr === "string" && tBool === "boolean" && tNull === "object" && readExtra === 12.0) {
    return toI32(fallback + picked);
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: typeof on Map.get boxed optionals (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const m = new Map<string, number>();
  m.set("alpha", 17);
  if (typeof m.get("alpha") !== "number") return 1;
  if (typeof m.get("missing") !== "undefined") return 2;
  const savedMiss = m.get("missing");
  if (typeof savedMiss !== "undefined") return 3;
  return 42;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: typeof on Array.pop & Array.find boxed optionals (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const arr: number[] = [5];
  if (typeof arr.pop() !== "number") return 1;
  if (typeof arr.pop() !== "undefined") return 2;
  if (typeof arr.find((x: number) => x > 10) !== "undefined") return 3;
  return 42;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: typeof on Box|null, T|undefined & function returning union (VM === AOT)', async () => {
  const src = `
function maybeInc(x: i32): i32 | undefined {
  if (x > 0) return x + 1;
  return undefined;
}
export function main(): i32 {
  const boxPresent: number | null = 7;
  const boxAbsent: number | null = null;
  const strPresent: string | null = "ok";
  const strAbsent: string | null = null;
  const undefAbsent: number | undefined = undefined;
  const undefPresent: number | undefined = 9;
  const fnRef: (x: i32) => i32 | undefined = maybeInc;
  if (typeof boxPresent !== "number") return 1;
  if (typeof boxAbsent !== "object") return 2;
  if (typeof strPresent !== "string") return 3;
  if (typeof strAbsent !== "object") return 4;
  if (typeof undefAbsent !== "undefined") return 5;
  if (typeof undefPresent !== "number") return 6;
  if (typeof fnRef !== "function") return 7;
  return 42;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: boxedOptExprs lexical scoping across blocks and arrows (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const m = new Map<string, number>();
  m.set("a", 10);
  const val = m.get("missing");
  if (typeof val !== "undefined") return 1;
  const checkNull = (val: number | null): string => typeof val;
  if (checkNull(null) !== "object") return 2;
  if (checkNull(7) !== "number") return 3;
  if (true) {
    const val: number | null = null;
    if (typeof val !== "object") return 4;
  }
  if (typeof val !== "undefined") return 5;
  return 42;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: boxedOptExprs let reassignment (parens/ternary) & Array HOF param shadowing (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const m = new Map<string, number>();
  m.set("a", 10);
  let val = m.get("missing");
  val = (7);
  if (typeof val !== "number") return 1;
  val = true ? 9 : 10;
  if (typeof val !== "number") return 2;
  val = undefined;
  if (typeof val !== "undefined") return 3;
  const nums: number[] = [1, 2, 3];
  const mapped = nums.map((val: number) => val + 1);
  if (mapped[0] !== 2) return 4;
  return 42;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: typeof on >2-member union with undefined & call side effect (VM === AOT)', async () => {
  const src = `
class Box {
  x: i32 = 1;
}
let sideCount: i32 = 0;
function bumpAndReturn(): i32 {
  sideCount = sideCount + 1;
  return 7;
}
function makeBox(): Box {
  sideCount = sideCount + 10;
  return new Box();
}
export function main(): i32 {
  const u1: Box | null | undefined = undefined;
  const u2: Box | null | undefined = null;
  const u3: Box | null | undefined = new Box();
  if (typeof u1 !== "undefined") return 1;
  if (typeof u2 !== "object") return 2;
  if (typeof u3 !== "object") return 3;
  if (typeof (bumpAndReturn()) !== "number") return 4;
  if (typeof (++sideCount) !== "number") return 5;
  if (typeof makeBox() !== "object") return 6;
  if (sideCount !== 12) return 7;
  return 42;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: narrowed unannotated Box|null, nested ternary in boxed-opt, & destructuring shadow (VM === AOT)', async () => {
  const src = `
function maybeNum(flag: bool): number | null {
  return flag ? 15 : null;
}
export function main(): i32 {
  const x = maybeNum(true);
  let out: number | null = null;
  if (x !== null) {
    out = x;
  }
  if ((out ?? 0) !== 15) return 1;

  const m = new Map<string, number>();
  m.set("a", 20);
  const res = false ? m.get("a") : (true ? 7 : 8);
  if (typeof res !== "number" || (res ?? 0) !== 7) return 2;

  const val = m.get("missing");
  if (true) {
    const p = { val: 5 };
    const { val } = p;
    if (typeof val !== "number" || val !== 5) return 3;
  }
  if (true) {
    const arr: number[] = [9];
    const [val] = arr;
    if (typeof val !== "number" || val !== 9) return 4;
  }
  if (typeof val !== "undefined") return 5;
  return 42;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity (R1 Critical-1 & High-1): ECMA-262 float-to-string (1e20, 0.1+0.2, -0, subnormals, NaN/Inf) + Array.unshift & 1-arg Array.reduce (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const s1e20 = (1e20).toString();
  const s1e21 = (1e21).toString();
  const sSum = (0.1 + 0.2).toString();
  const sNegZero = (-0.0).toString();
  const sSmall6 = (1e-6).toString();
  const sSmall7 = (1e-7).toString();
  const sNan = (0.0 / 0.0).toString();
  const sPosInf = (1.0 / 0.0).toString();
  const sNegInf = (-1.0 / 0.0).toString();
  const sNegFrac = (-1.5).toString();
  const sIntF = (42.0).toString();
  if (s1e20 !== "100000000000000000000") return 1;
  if (s1e21 !== "1e+21") return 2;
  if (sSum !== "0.30000000000000004") return 3;
  if (sNegZero !== "0") return 4;
  if (sSmall6 !== "0.000001") return 5;
  if (sSmall7 !== "1e-7") return 6;
  if (sNan !== "NaN") return 7;
  if (sPosInf !== "Infinity") return 8;
  if (sNegInf !== "-Infinity") return 9;
  if (sNegFrac !== "-1.5") return 10;
  if (sIntF !== "42") return 11;

  const arr: number[] = [10, 20];
  const newLen = arr.unshift(3, 5);
  if (newLen !== 4) return 12;
  if (arr[0] !== 3 || arr[1] !== 5 || arr[2] !== 10 || arr[3] !== 20) return 13;
  const reduced = arr.reduce((acc: number, v: number) => acc + v);
  if (reduced !== 38) return 14;
  return 42;
}`;
  await assertVmAndAotParity(src, 'main', 42);
  const cmn = await runTsOnWindowsAot(src, { entry: 'main', runtimeAbi: 'common_engine' });
  assert.equal(cmn.result.status, 'ok', `common_engine AOT expected ok, got ${JSON.stringify(cmn.result)}`);
  assert.equal(cmn.result.i32, 42, `common_engine AOT i32 mismatch`);
});

test('Stdlib Parity (R4 High-1 & Medium-1): Self-Recursive Capturing Named FunctionExpression (scalar, object, mutable) + instanceof Map / Set (VM === AOT)', async () => {
  const src = `
class Box {
  v: i32;
  constructor(v: i32) { this.v = v; }
}
export function main(): i32 {
  const offset: i32 = 100;
  const recScalar = function selfS(n: i32): i32 {
    if (n <= 0) return offset;
    return n + selfS(n - 1);
  };
  if (recScalar(4) !== 110) return 1;

  const box = new Box(50);
  const recObj = function selfO(n: i32): i32 {
    if (n <= 0) return box.v;
    return n + selfO(n - 1);
  };
  if (recObj(3) !== 56) return 2;

  let acc: i32 = 10;
  const recMut = function selfM(n: i32): i32 {
    if (n <= 0) return acc;
    acc = acc + n;
    return selfM(n - 1);
  };
  if (recMut(4) !== 20 || acc !== 20) return 3;

  // Multi-hop aunt direct capturing call across an intermediate needsEnv=true frame
  function auntDirect(k: i32): i32 {
    return offset + k;
  }
  function midDirect(y: i32): i32 {
    function gcDirect(): i32 {
      return y + auntDirect(7);
    }
    return gcDirect();
  }
  if (midDirect(5) !== 112) return 5;

  const m = new Map<string, i32>();
  m.set("a", 1);
  const s = new Set<i32>();
  s.add(2);
  const x: unknown = m;
  const y: unknown = s;
  const z: unknown = 42;
  const bn: unknown = null;
  const bo: unknown = box;
  const a: i32 = (m instanceof Map) ? 1 : 0;
  const b: i32 = (s instanceof Set) ? 2 : 0;
  const c: i32 = (x instanceof Map) ? 4 : 0;
  const d: i32 = (y instanceof Set) ? 8 : 0;
  const e: i32 = (z instanceof Map) ? 16 : 0;
  const f: i32 = (z instanceof Set) ? 32 : 0;
  const g: i32 = (bn instanceof Map) ? 64 : 0;
  const h: i32 = (bo instanceof Map) ? 128 : 0;
  if (a + b + c + d + e + f + g + h !== 15) return 4;
  return 42;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity (R5 High-2 & Medium-1): Map.clear() & Set.clear() (VM === AOT) + common_engine fail-closed', async () => {
  const src = `
class Item {
  v: i32;
  constructor(v: i32) { this.v = v; }
}
export function main(): i32 {
  const m = new Map<string, i32>();
  m.set("k1", 10);
  m.set("k2", 20);
  if (m.size !== 2 || !m.has("k1")) return 1;
  m.clear();
  if (m.size !== 0 || m.has("k1") || m.get("k2") !== undefined) return 2;
  // Re-populate after clear and clear again
  m.set("k3", 30);
  if (m.size !== 1 || m.get("k3") !== 30) return 3;

  const mo = new Map<string, Item>();
  mo.set("box", new Item(7));
  mo.clear();
  if (mo.size !== 0 || mo.has("box")) return 4;

  const s = new Set<i32>();
  s.add(5);
  s.add(9);
  if (s.size !== 2 || !s.has(9)) return 5;
  s.clear();
  if (s.size !== 0 || s.has(5) || s.has(9)) return 6;
  s.add(12);
  if (s.size !== 1 || !s.has(12)) return 7;
  return (m.get("k3") ?? 0) + (s.has(12) ? 12 : 0);
}`;
  await assertVmAndAotParity(src, 'main', 42);

  // common_engine ABI MUST reject Map/Set fail-closed instead of silently lowering to undef
  await assert.rejects(
    async () => {
      await runTsOnWindowsAot(src, { entry: 'main', runtimeAbi: 'common_engine' });
    },
    /common_engine|tsfg_rt|map_op|set_op/i,
    'expected common_engine ABI to reject Map/Set fail-closed',
  );
});

test('Stdlib Parity (R6 Medium-1): Optional Chaining (?.) on Map and Set with null short-circuit & arg side-effect skip (VM === AOT)', async () => {
  const src = `
let sideEffects: i32 = 0;
function bumpVal(): i32 {
  sideEffects = sideEffects + 1;
  return 99;
}
function bumpKey(): string {
  sideEffects = sideEffects + 10;
  return "never";
}
function maybeMap(live: boolean): Map<string, i32> | null {
  return live ? new Map<string, i32>() : null;
}
function maybeSet(live: boolean): Set<i32> | null {
  return live ? new Set<i32>() : null;
}
export function main(): i32 {
  const mNull = maybeMap(false);
  const sNull = maybeSet(false);
  mNull?.clear();
  sNull?.clear();
  const szM = mNull?.size;
  const szS = sNull?.size;
  const gM = mNull?.get(bumpKey());
  const hM = mNull?.has(bumpKey());
  const dM = mNull?.delete(bumpKey());
  const stM = mNull?.set(bumpKey(), bumpVal());
  const aS = sNull?.add(bumpVal());
  const hS = sNull?.has(bumpVal());
  const dS = sNull?.delete(bumpVal());
  if (sideEffects !== 0) return 1;
  if (szM !== undefined || szS !== undefined || gM !== undefined) return 2;
  if (hM !== undefined || dM !== undefined || stM !== undefined) return 3;
  if (aS !== undefined || hS !== undefined || dS !== undefined) return 4;

  const mLive = maybeMap(true);
  const sLive = maybeSet(true);
  mLive?.set("a", 20);
  mLive?.set("b", 10);
  sLive?.add(5);
  sLive?.add(7);
  if ((mLive?.size ?? -1) !== 2 || (mLive?.get("a") ?? -1) !== 20) return 5;
  if (mLive?.has("b") !== true || mLive?.delete("b") !== true) return 6;
  if ((sLive?.size ?? -1) !== 2 || sLive?.has(5) !== true || sLive?.delete(5) !== true) return 7;
  const sumBefore: i32 = (mLive?.get("a") ?? 0) + (sLive?.has(7) ? 22 : 0);
  mLive?.clear();
  sLive?.clear();
  if ((mLive?.size ?? -1) !== 0 || (sLive?.size ?? -1) !== 0) return 8;
  return sumBefore;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});
