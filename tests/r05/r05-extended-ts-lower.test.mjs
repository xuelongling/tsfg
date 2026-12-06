// SPDX-License-Identifier: MIT
// Extended TypeScript Canonical Lowering E2E Suite:
// Verifies type inference, generic monomorphization, numeric/string enums,
// interfaces & structural object literals, destructuring, namespaces, getters/setters,
// static members, Array HOFs, Math helpers, and full control flow / syntax sugar
// across the shared HIR -> Core MLIR -> (Zig R05 VM === Windows x64 LLVM AOT) pipeline.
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

test('Extended TS Lowering: Type inference & default parameter filling (VM === AOT)', async () => {
  const src = `
function scale(x = 21, factor = 2) {
  return x * factor;
}
export function main(): i32 {
  const a = scale();
  const b = scale(10);
  const c = scale(3, 4);
  if (b === 20 && c === 12) { return a as i32; }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Extended TS Lowering: Generic function & generic class monomorphization (VM === AOT)', async () => {
  const src = `
function identity<T>(x: T): T { return x; }
class Box<T> {
  value: T;
  constructor(v: T) { this.value = v; }
  get(): T { return this.value; }
}
export function main(): i32 {
  const b = new Box<number>(32);
  const a = identity<number>(10);
  const s = identity("ok");
  if (s === "ok") { return toI32(b.get() + a); }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Extended TS Lowering: Numeric & string enum / const enum constant folding (VM === AOT)', async () => {
  const src = `
enum Dir { Up = 10, Down, Left = 20, Right }
const enum Tag { Ok = "ok", Err = "err" }
export function main(): i32 {
  const d = Dir.Down;
  const r = Dir.Right;
  const t = Tag.Ok;
  if (t === "ok") { return (d + r + 10) as i32; }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Extended TS Lowering: Interfaces, structural object literals, destructuring & ternary (VM === AOT)', async () => {
  const src = `
interface Point { x: number; y: number; }
function sumPoint(p: Point): number {
  const { x, y } = p;
  return x + y;
}
export function main(): i32 {
  const p: Point = { x: 15, y: 27 };
  const s = sumPoint(p);
  const ok = s === 42 ? 42 : 0;
  return ok as i32;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Extended TS Lowering: for/do..while/switch/break/continue, arrow, template literals, static members & empty class semicolons (VM === AOT)', async () => {
  const src = `
class Counter {
  static base: number = 10.0;
  static addBase(n: number) { return Counter.base + n; }
  ;
}
export function main(): i32 {
  let sum = 0;
  for (let i = 0; i < 10; i++) {
    if (i === 2) continue;
    if (i === 5) break;
    sum += i;
  }
  let d = 0;
  do { d++; } while (d < 3);
  let sw = 0;
  switch (d) {
    case 1: sw = 1; break;
    case 3: sw = 20; break;
    default: sw = 99;
  }
  const fn = (x: number) => x + 1.0;
  const msg = \`v=\${fn(1.0)}\`;
  const bonus = msg === "v=2" ? toI32(Counter.addBase(1.0)) : 0;
  return sum + sw + bonus + 3;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Extended TS Lowering: Namespaces, class getters/setters, Math.* & exponentiation (VM === AOT)', async () => {
  const src = `
namespace MathUtil {
  export const offset: number = 2.0;
  export function bump(v: number): number { return v + MathUtil.offset; }
  export class Holder {
    private _val: number = 0.0;
    get val(): number { return this._val; }
    set val(v: number) { this._val = v; }
  }
}
export function main(): i32 {
  const h = new MathUtil.Holder();
  h.val = Math.max(Math.abs(-5.0), 3.0) + (2.0 ** 3.0) + 27.0; // 5 + 8 + 27 = 40
  return toI32(MathUtil.bump(h.val)); // 40 + 2 = 42
}`;
  await assertVmAndAotParity(src, 'main', 42);
});

test('Extended TS Lowering: for..of and pure Array HOFs (includes, every) (VM === AOT)', async () => {
  const src = `
function sumAll(items: i32[]): i32 {
  let acc: i32 = 0;
  for (const it of items) { acc += it; }
  return acc;
}
function hasVal(items: i32[], target: i32): boolean {
  return items.includes(target);
}
function allPositive(items: i32[]): boolean {
  return items.every((x: i32) => x > 0);
}
export function main(): i32 {
  const items: i32[] = [10, 15, 17];
  if (hasVal(items, 15) && allPositive(items)) {
    return sumAll(items);
  }
  return 0;
}`;
  await assertVmAndAotParity(src, 'main', 42);
});
