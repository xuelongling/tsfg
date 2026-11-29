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
    return (popped + s[1] - 8) as i32;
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
    return (c[0] + c[1] + c[2] + c[3]) as i32;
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
    return (spread[0] + spread[1] + spread[2]) as i32;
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
    return (tripled[0] + tripled[1] + tripled[2] + 6) as i32;
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Stdlib Parity: Array reduce & find HOFs (VM === AOT)', async () => {
  const src = `
export function main(): i32 {
  const doubled: number[] = [6, 12, 18];
  const total = doubled.reduce((acc: number, x: number) => acc + x, 0);
  const hit = doubled.find((x: number) => x > 10) ?? 0;
  // total=36, hit=12 -> 36 + 12 - 6 = 42
  return (total + hit - 6) as i32;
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
  const v = m.get("k") ?? 0;
  const del = m.delete("k");
  if (del && !m.has("k") && m.size === 0) {
    return v as i32;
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
  const cfg: Config = { base: 30, extra: 1 };
  const merged = { ...cfg, extra: 12 };
  const maybe: number | null = null;
  const fallback = maybe ?? 10;
  const present: number | undefined = 32;
  const picked = present ?? 99;
  const opt: Config | null = merged;
  const readExtra = opt?.extra;
  if (rep === "ababab" && tNum === "number" && tStr === "string" && tBool === "boolean" && readExtra === 12) {
    return (fallback + picked) as i32;
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});
