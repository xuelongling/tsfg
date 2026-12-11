// SPDX-License-Identifier: MIT
// Real TypeScript Function-Level Live Hot-Reload Regression Suite.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { R09CompilerService, compileHotValPatchDll } from '../../tooling/compiler-service/compiler-service.mjs';
import {
  TsLiveHotReloadSession,
  extractTsModuleContracts,
  mapCompiledModuleToHir,
} from '../../tooling/compiler-service/ts-live-hot-reload.mjs';

test('R09 Final R2 Regressions (Critical-1, Critical-2, High-1, High-2, Medium-1): Nested Native->VM->Native Trap, Dynamic Closure Rollback Safety, Cross-Tier instanceof/Virtual Override, Native->VM Fuel Accounting & Exact Trap Codes', async () => {
  // 1. Critical-1 + Medium-1: Native -> VM -> Native (trap) MUST NOT panic on cur_depth underflow,
  //    MUST preserve exact trap codes (r01-t-divide-zero, r01-t-remainder-zero, r01-t-shift-count),
  //    and keep the live runtime process healthy for subsequent calls!
  {
    const v1 = `
function vmMid(x: i32): i32 {
  return nativeLeaf(x);
}
function nativeLeaf(x: i32): i32 {
  if (x === 0) return 10 / x;
  if (x === 1) return 11 % (x - 1);
  if (x === 2) return 11 << -1;
  return x + 100;
}
export function nativeEntry(x: i32): i32 {
  return vmMid(x);
}
`;
    const v2 = v1
      .replace('return x + 100;', 'return x + 200;')
      .replace('return vmMid(x);', 'return vmMid(x) + 1;');

    const workDir = path.join(resolveTempDir('r09-r2-nested-trap'), `run_${Date.now()}`);
    const session = new TsLiveHotReloadSession({ workDir });
    try {
      await session.start(v1);
      const p = await session.applySourceUpdate(v2, { tier: 'native' });
      assert.equal(p.status, 'patched', JSON.stringify(p));
      assert.ok(p.applied.every((a) => a.tier === 'patch_native'), JSON.stringify(p.applied));

      // Happy path: Native(nativeEntry) -> VM(vmMid) -> Native(nativeLeaf)
      assert.equal((await session.call('nativeEntry', ['5'])).i32, 206);

      // Nested trap paths (MUST NOT crash process & MUST report exact R01 trap codes!)
      const tDiv = await session.call('nativeEntry', ['0']);
      assert.equal(tDiv.status, 'trap', JSON.stringify(tDiv));
      assert.equal(tDiv.code, 'r01-t-divide-zero', JSON.stringify(tDiv));

      const tRem = await session.call('nativeEntry', ['1']);
      assert.equal(tRem.status, 'trap', JSON.stringify(tRem));
      assert.equal(tRem.code, 'r01-t-remainder-zero', JSON.stringify(tRem));

      const tShift = await session.call('nativeEntry', ['2']);
      assert.equal(tShift.status, 'trap', JSON.stringify(tShift));
      assert.equal(tShift.code, 'r01-t-shift-count', JSON.stringify(tShift));

      // Runtime MUST remain completely healthy after nested traps!
      assert.equal((await session.call('nativeEntry', ['7'])).i32, 208);
    } finally {
      await session.stop();
      await rm(workDir, { recursive: true, force: true });
    }
  }

  // 2. Critical-2: Dynamic post-start closure allocated inside a patch_native DLL MUST pin its
  //    owning NativePatchHandle so rolling back the patched functions NEVER causes DLL-unload UAF!
  {
    const v1 = `
function makeAdder(k: i32): (x: i32) => i32 {
  return (x: i32): i32 => x + k;
}
let gStored: (x: i32) => i32 = makeAdder(10);
export function updateFactory(k: i32): i32 {
  gStored = makeAdder(k);
  return 1;
}
export function invokeStored(x: i32): i32 {
  return gStored(x);
}
`;
    const v2 = `
function makeAdder(k: i32): (x: i32) => i32 {
  return (x: i32): i32 => x + k;
}
let gStored: (x: i32) => i32 = makeAdder(10);
export function updateFactory(k: i32): i32 {
  gStored = (x: i32): i32 => x + k * 10;
  return 2;
}
export function invokeStored(x: i32): i32 {
  return gStored(x) + 0;
}
`;
    const workDir = path.join(resolveTempDir('r09-r2-dyn-closure-uaf'), `run_${Date.now()}`);
    const session = new TsLiveHotReloadSession({ workDir });
    try {
      await session.start(v1);
      assert.equal((await session.call('invokeStored', ['5'])).i32, 15);

      const p = await session.applySourceUpdate(v2, { tier: 'native' });
      assert.equal(p.status, 'patched', JSON.stringify(p));
      assert.equal((await session.call('updateFactory', ['3'])).i32, 2);
      assert.equal((await session.call('invokeStored', ['5'])).i32, 35);

      // Roll back BOTH patched functions (dropping regular DLL refs to 0!)
      const rb1 = await session.rollback('updateFactory');
      assert.equal(rb1.ok, true, JSON.stringify(rb1));
      const rb2 = await session.rollback('invokeStored');
      assert.equal(rb2.ok, true, JSON.stringify(rb2));

      // Live `gStored` allocated by the rolled-back DLL MUST STILL execute cleanly without UAF!
      const afterRb = await session.call('invokeStored', ['5']);
      assert.equal(afterRb.ok, true, JSON.stringify(afterRb));
      assert.equal(afterRb.i32, 35);
    } finally {
      await session.stop();
      await rm(workDir, { recursive: true, force: true });
    }
  }

  // 3. High-1: Cross-tier VM-allocated subclasses <-> Native instanceof & polymorphic virtual override dispatch!
  {
    const v1 = `
class Base {
  tag(): i32 { return 1; }
}
class SubA extends Base {
  a: i32;
  constructor(v: i32) { super(); this.a = v * 2; }
  tag(): i32 { return 100 + this.a; }
}
class SubB extends Base {
  b: i32;
  constructor(v: i32) { super(); this.b = v * 3; }
  tag(): i32 { return 200 + this.b; }
}
let gA: Base = new SubA(5);
let gB: Base = new SubB(5);
export function checkA(): i32 { return (gA instanceof SubA) ? 1 : 0; }
export function checkB(): i32 { return (gB instanceof SubB) ? 1 : 0; }
export function callTagA(): i32 { return gA.tag(); }
export function callTagB(): i32 { return gB.tag(); }
export function makeNativeSubA(v: i32): i32 {
  const x: Base = new SubA(v);
  return (x instanceof SubA) ? x.tag() : -1;
}
`;
    const v2 = v1
      .replace('return (gA instanceof SubA) ? 1 : 0;', 'return (gA instanceof SubA) ? 11 : 0;')
      .replace('return (gB instanceof SubB) ? 1 : 0;', 'return (gB instanceof SubB) ? 22 : 0;')
      .replace('return gA.tag();', 'return gA.tag() + 0;')
      .replace('return gB.tag();', 'return gB.tag() + 0;')
      .replace('return (x instanceof SubA) ? x.tag() : -1;', 'return (x instanceof SubA) ? x.tag() + 1 : -1;');

    const workDir = path.join(resolveTempDir('r09-r2-typeid-vtable'), `run_${Date.now()}`);
    const session = new TsLiveHotReloadSession({ workDir });
    try {
      await session.start(v1);
      assert.equal((await session.call('checkA', [])).i32, 1);
      assert.equal((await session.call('checkB', [])).i32, 1);
      assert.equal((await session.call('callTagA', [])).i32, 110);
      assert.equal((await session.call('callTagB', [])).i32, 215);

      const p = await session.applySourceUpdate(v2, { tier: 'native' });
      assert.equal(p.status, 'patched', JSON.stringify(p));
      assert.ok(p.applied.every((a) => a.tier === 'patch_native'), JSON.stringify(p.applied));

      // Native functions inspecting VM-allocated `gA`/`gB` MUST agree on `GcObject.type_id`!
      assert.equal((await session.call('checkA', [])).i32, 11);
      assert.equal((await session.call('checkB', [])).i32, 22);
      assert.equal((await session.call('callTagA', [])).i32, 110);
      assert.equal((await session.call('callTagB', [])).i32, 215);
      // Native-allocated `new SubA(7)` -> 100 + 14 + 1 = 115
      assert.equal((await session.call('makeNativeSubA', ['7'])).i32, 115);
    } finally {
      await session.stop();
      await rm(workDir, { recursive: true, force: true });
    }
  }

  // 4. High-2: Re-entrant Native -> VM fuel accounting MUST deduct inner VM fuel cleanly (zero bypass)!
  {
    const v1 = `
let gCalls: i32 = 0;
function vmSmall(inner: i32): i32 {
  let s: i32 = 0;
  for (let j: i32 = 0; j < inner; j = j + 1) {
    s = s + 1;
  }
  return s;
}
export function nativeLoop(outer: i32, inner: i32): i32 {
  gCalls = 0;
  let acc: i32 = 0;
  for (let i: i32 = 0; i < outer; i = i + 1) {
    gCalls = gCalls + 1;
    acc = acc + vmSmall(inner);
  }
  return acc;
}
export function readCalls(): i32 { return gCalls; }
`;
    const v2 = v1.replace('acc = acc + vmSmall(inner);', 'acc = acc + vmSmall(inner) + 0;');

    const workDir = path.join(resolveTempDir('r09-r2-fuel-bypass'), `run_${Date.now()}`);
    const session = new TsLiveHotReloadSession({ workDir });
    try {
      await session.start(v1);
      const p = await session.applySourceUpdate(v2, { tier: 'native' });
      assert.equal(p.status, 'patched', JSON.stringify(p));
      assert.equal(p.applied[0].tier, 'patch_native');

      // With default fuel 4097 and inner=500, each vmSmall(500) consumes ~501 fuel -> MUST trap within ~8 calls!
      const res = await session.call('nativeLoop', ['10000', '500']);
      assert.equal(res.status, 'trap', JSON.stringify(res));
      assert.equal(res.code, 'r01-t-fuel', JSON.stringify(res));
      const callsMade = (await session.call('readCalls', [])).i32;
      assert.ok(callsMade > 0 && callsMade <= 20, `expected <= 20 calls on 4097 fuel with inner=500, got gCalls=${callsMade}`);
    } finally {
      await session.stop();
      await rm(workDir, { recursive: true, force: true });
    }
  }
});

test('R09 Final R3 Regressions (High-1, High-2, Medium-1): Multi-Closure DLL Reclamation, Cross-Tier Native<->VM Closure Env Parity & Subclass instanceof Base Parity', async () => {
  // 1. High-1: Multi-closure (>= 2 dynamic post-start closures from ONE hot-patch DLL) MUST survive
  //    rollback of regular functions without UAF AND unload cleanly on reclaim() once GC sweeps both closures!
  {
    const v1 = `
function makeBase(k: i32): (x: i32) => i32 {
  return (x: i32): i32 => x + k;
}
let g1: (x: i32) => i32 = makeBase(1);
let g2: (x: i32) => i32 = makeBase(2);
export function updateBoth(k: i32): i32 {
  g1 = makeBase(k);
  g2 = makeBase(k + 1);
  return 1;
}
export function invokeBoth(x: i32): i32 {
  return g1(x) + g2(x);
}
export function clearAndGc(): i32 {
  g1 = makeBase(1);
  g2 = makeBase(2);
  let chunk: string = "abcdefgh";
  for (let k: i32 = 0; k < 13; k = k + 1) { chunk = chunk + chunk; }
  let acc: i32 = 0;
  for (let i: i32 = 0; i < 320; i = i + 1) {
    const tmp: string = chunk + "!";
    acc = acc + toI32(tmp.length);
  }
  return acc;
}
`;
    const v2 = v1
      .replace('g1 = makeBase(k);\n  g2 = makeBase(k + 1);\n  return 1;',
               'g1 = (x: i32): i32 => x + k * 10;\n  g2 = (x: i32): i32 => x + k * 100;\n  return 2;')
      .replace('return g1(x) + g2(x);', 'return g1(x) + g2(x) + 0;');

    const workDir = path.join(resolveTempDir('r09-r3-multi-dyn-reclaim'), `run_${Date.now()}`);
    const session = new TsLiveHotReloadSession({ workDir });
    try {
      await session.start(v1);
      const p = await session.applySourceUpdate(v2, { tier: 'native' });
      assert.equal(p.status, 'patched', JSON.stringify(p));
      assert.equal((await session.call('updateBoth', ['3'])).i32, 2);
      // g1(5) = 35, g2(5) = 305 -> 340
      assert.equal((await session.call('invokeBoth', ['5'])).i32, 340);

      // Roll back BOTH patched regular functions while g1 & g2 still point to the hot-patch DLL!
      assert.equal((await session.rollback('updateBoth')).ok, true);
      assert.equal((await session.rollback('invokeBoth')).ok, true);
      // Both closures MUST still run cleanly without UAF!
      assert.equal((await session.call('invokeBoth', ['5'])).i32, 340);

      // Clear references and trigger minor GC -> reclaim() MUST reclaim BOTH dead dynamic cells & unload the DLL!
      const gcRes = await session.call('clearAndGc', []);
      assert.equal(gcRes.ok, true, JSON.stringify(gcRes));
      assert.ok(gcRes.gcMinor >= 1, `expected minor GC to sweep dead closures, got ${JSON.stringify(gcRes)}`);
      const rec = await session.reclaim();
      assert.equal(rec.ok, true, JSON.stringify(rec));
      assert.ok(rec.reclaimedDescriptors >= 2, `expected >= 2 dead dynamic closure descriptors reclaimed, got ${JSON.stringify(rec)}`);
      assert.ok(rec.unloadedDlls >= 1, `expected owning multi-closure DLL unloaded, got ${JSON.stringify(rec)}`);
    } finally {
      await session.stop();
      await rm(workDir, { recursive: true, force: true });
    }
  }

  // 2. High-2: Cross-tier Native Parent -> Unchanged Bytecode Capturing Closure AND Bytecode Parent -> Native Closure
  {
    const v1 = `
export function makeAdder(base: i32): i32 {
  const z: i32 = 1;
  const add = (x: i32): i32 => x + base;
  return add(5) + z;
}
export function makeMul(factor: i32): i32 {
  const mul = (x: i32): i32 => x * factor;
  return mul(4);
}
`;
    // Edit 1: ONLY `makeAdder` changes (upgrades to patch_native while inner `add` remains base_bytecode!)
    const v2NativeParent = v1.replace('const z: i32 = 1;', 'const z: i32 = 2;');
    // Edit 2: ONLY inner `mul` closure changes (upgrades to patch_native while parent `makeMul` remains base_bytecode!)
    const v3NativeChild = v2NativeParent.replace('x * factor;', 'x * factor + 3;');

    const workDir = path.join(resolveTempDir('r09-r3-cross-env'), `run_${Date.now()}`);
    const session = new TsLiveHotReloadSession({ workDir });
    try {
      await session.start(v1);
      assert.equal((await session.call('makeAdder', ['10'])).i32, 16);
      assert.equal((await session.call('makeMul', ['6'])).i32, 24);

      const p2 = await session.applySourceUpdate(v2NativeParent, { tier: 'native' });
      assert.equal(p2.status, 'patched', JSON.stringify(p2));
      assert.deepEqual(p2.applied.map((a) => ({ fn: a.fn, tier: a.tier })), [{ fn: 'makeAdder', tier: 'patch_native' }]);
      // Native `makeAdder` allocates `.closure_env` -> unchanged bytecode `add` reads `base=10` cleanly!
      assert.equal((await session.call('makeAdder', ['10'])).i32, 17);

      const p3 = await session.applySourceUpdate(v3NativeChild, { tier: 'native' });
      assert.equal(p3.status, 'patched', JSON.stringify(p3));
      assert.equal(p3.applied.length, 1);
      assert.equal(p3.applied[0].tier, 'patch_native');
      assert.equal(p3.applied[0].kind, 'closure');
      // Bytecode `makeMul` allocates `.closure_env` -> native `mul` reads `factor=6` -> 24 + 3 = 27!
      assert.equal((await session.call('makeMul', ['6'])).i32, 27);
    } finally {
      await session.stop();
      await rm(workDir, { recursive: true, force: true });
    }
  }

  // 3. Medium-1: Cross-tier `instanceof Base` & multi-level `GrandChild instanceof GrandBase` parity (VM === Native)
  {
    const v1 = `
class GrandBase {
  g: i32 = 1;
}
class Base extends GrandBase {
  b: i32 = 2;
}
class SubA extends Base {
  a: i32 = 3;
}
let gSub: GrandBase = new SubA();
let gBase: GrandBase = new Base();

export function checkVm(): i32 {
  const s = new SubA();
  const c1: i32 = (s instanceof GrandBase) ? 1 : 0;
  const c2: i32 = (s instanceof Base) ? 2 : 0;
  const c3: i32 = (s instanceof SubA) ? 4 : 0;
  const c4: i32 = (gBase instanceof SubA) ? 8 : 0;
  const c5: i32 = (gSub instanceof Base) ? 16 : 0;
  return c1 + c2 + c3 + c4 + c5;
}
export function checkNative(): i32 {
  const s = new SubA();
  const c1: i32 = (s instanceof GrandBase) ? 1 : 0;
  const c2: i32 = (s instanceof Base) ? 2 : 0;
  const c3: i32 = (s instanceof SubA) ? 4 : 0;
  const c4: i32 = (gBase instanceof SubA) ? 8 : 0;
  const c5: i32 = (gSub instanceof Base) ? 16 : 0;
  return c1 + c2 + c3 + c4 + c5;
}
`;
    const v2Native = v1.replace(
      'export function checkNative(): i32 {\n  const s = new SubA();\n  const c1: i32 = (s instanceof GrandBase) ? 1 : 0;',
      'export function checkNative(): i32 {\n  const s = new SubA();\n  const c1: i32 = (s instanceof GrandBase) ? 10 : 0;',
    );

    const workDir = path.join(resolveTempDir('r09-r3-instanceof-base'), `run_${Date.now()}`);
    const session = new TsLiveHotReloadSession({ workDir });
    try {
      await session.start(v1);
      // 1 (GrandBase) + 2 (Base) + 4 (SubA) + 0 (Base !instanceof SubA) + 16 (gSub instanceof Base) = 23!
      assert.equal((await session.call('checkVm', [])).i32, 23);
      assert.equal((await session.call('checkNative', [])).i32, 23);

      const p = await session.applySourceUpdate(v2Native, { tier: 'native' });
      assert.equal(p.status, 'patched', JSON.stringify(p));
      assert.deepEqual(p.applied.map((a) => ({ fn: a.fn, tier: a.tier })), [{ fn: 'checkNative', tier: 'patch_native' }]);

      // VM stays 23, Native returns 10 + 2 + 4 + 0 + 16 = 32 (exact inheritance parity across VM & Native!)
      assert.equal((await session.call('checkVm', [])).i32, 23);
      assert.equal((await session.call('checkNative', [])).i32, 32);
    } finally {
      await session.stop();
      await rm(workDir, { recursive: true, force: true });
    }
  }

  // 4. R4 Medium-2: Single-call reclaim() MUST sweep old-gen dynamic closures & unload DLL even
  //    when retired regular descriptors coexist from history eviction without prior reclaim()!
  {
    const v1 = `
function makeBase(k: i32): (x: i32) => i32 {
  return (x: i32): i32 => x + k;
}
let g1: (x: i32) => i32 = makeBase(1);
let g2: (x: i32) => i32 = makeBase(2);
export function updateBoth(k: i32): i32 {
  g1 = makeBase(k);
  g2 = makeBase(k + 1);
  return 1;
}
export function invokeBoth(x: i32): i32 {
  return g1(x) + g2(x);
}
export function clearOnly(): i32 {
  g1 = makeBase(1);
  g2 = makeBase(2);
  return 0;
}
`;
    const v2Native = v1.replace(
      'g1 = makeBase(k);\n  g2 = makeBase(k + 1);\n  return 1;',
      'g1 = (x: i32): i32 => x + k * 10;\n  g2 = (x: i32): i32 => x + k * 100;\n  return 2;',
    );

    const workDir = path.join(resolveTempDir('r09-r4-single-reclaim-evict'), `run_${Date.now()}`);
    const session = new TsLiveHotReloadSession({ workDir });
    try {
      await session.start(v1);
      const p2 = await session.applySourceUpdate(v2Native, { tier: 'native' });
      assert.equal(p2.status, 'patched', JSON.stringify(p2));
      assert.equal((await session.call('updateBoth', ['3'])).i32, 2);
      // Two calls to invokeBoth promote g1 & g2 into old-gen via native closure safepoints
      assert.equal((await session.call('invokeBoth', ['5'])).i32, 340);
      assert.equal((await session.call('invokeBoth', ['5'])).i32, 340);

      // Push 10 bytecode updates to `updateBoth` (evicting v2 native descriptor into `self.retired` without calling reclaim!)
      for (let ver = 3; ver <= 12; ver++) {
        const vn = v1.replace('return 1;', `return ${ver};`);
        const pv = await session.applySourceUpdate(vn, { tier: 'bytecode' });
        assert.equal(pv.status, 'patched', JSON.stringify(pv));
      }
      // Live old-gen closures MUST still execute before clearing!
      assert.equal((await session.call('invokeBoth', ['5'])).i32, 340);

      // Clear references WITHOUT triggering minor GC, then call reclaim() ONCE!
      assert.equal((await session.call('clearOnly', [])).i32, 0);
      const rec = await session.reclaim();
      assert.equal(rec.ok, true, JSON.stringify(rec));
      assert.equal(rec.remainingRetired, 0, JSON.stringify(rec));
      // Single reclaim() MUST reclaim retired regular descriptor + BOTH old-gen dynamic closures + unload DLL!
      assert.ok(rec.unloadedDlls >= 1, `expected single reclaim() to unload evicted multi-closure DLL, got ${JSON.stringify(rec)}`);
    } finally {
      await session.stop();
      await rm(workDir, { recursive: true, force: true });
    }
  }
});

test('R09 Final R5 Regressions (High-1 & High-2): patch_native Calling Newly Added patch_bytecode Closures (Zero Trap, Zero Wrong-Cell Aliasing, Rollback & Reclaim) + hot-dll Map.clear/Set.clear', async () => {
  // 1. Newly added closure in `patch_bytecode` invoked by `patch_native` (zero r01-t-invalid-handle) + module global read
  {
    const v1 = `
let gCb: ((y: i32) => i32) | null = null;
let gBias: i32 = 3;
export function setCb(x: i32): i32 {
  if (x < 0) {
    gCb = null;
    return gBias;
  }
  const tmp: i32[] = [x + gBias];
  gCb = null;
  return tmp[0] - gBias;
}
export function callCb(y: i32): i32 {
  const cb = gCb;
  if (cb === null) return -1;
  return cb(y);
}
export function clearCb(): i32 {
  gCb = null;
  return 0;
}
export function clearTest(n: i32): i32 {
  const m = new Map<string, i32>();
  m.set("a", n);
  const s = new Set<i32>();
  s.add(n);
  return (m.get("a") ?? 0) + m.size + s.size;
}
`;
    const v2Bc = v1.replace(
      '  const tmp: i32[] = [x + gBias];\n  gCb = null;\n  return tmp[0] - gBias;',
      '  gCb = (y: i32): i32 => x * 100 + y + gBias;\n  return x;',
    );
    const v3Native = v2Bc
      .replace('return cb(y);', 'return cb(y) + 5;')
      .replace(
        'export function clearTest(n: i32): i32 {\n  const m = new Map<string, i32>();\n  m.set("a", n);\n  const s = new Set<i32>();\n  s.add(n);\n  return (m.get("a") ?? 0) + m.size + s.size;\n}',
        'export function clearTest(n: i32): i32 {\n  const m = new Map<string, i32>();\n  m.set("a", n);\n  m.clear();\n  const s = new Set<i32>();\n  s.add(n);\n  s.clear();\n  m.set("b", n + 10);\n  s.add(n + 20);\n  return (m.get("b") ?? 0) + m.size + s.size;\n}',
      );

    const workDir = path.join(resolveTempDir('r09-r5-bc-closure-to-native'), `run_${Date.now()}`);
    const session = new TsLiveHotReloadSession({ workDir });
    try {
      await session.start(v1);
      const p2 = await session.applySourceUpdate(v2Bc, { tier: 'bytecode' });
      assert.equal(p2.status, 'patched', JSON.stringify(p2));
      assert.equal((await session.call('setCb', ['4'])).i32, 4);
      // VM calls newly added patch_bytecode closure: 4*100 + 7 + 3 = 410
      const vmCall = await session.call('callCb', ['7']);
      assert.equal(vmCall.ok, true, JSON.stringify(vmCall));
      assert.equal(vmCall.i32, 410);

      // Upgrade callCb & clearTest to shared-host patch_native DLL
      const p3 = await session.applySourceUpdate(v3Native, { tier: 'native' });
      assert.equal(p3.status, 'patched', JSON.stringify(p3));
      // patch_native invokes newly added patch_bytecode closure: 410 + 5 = 415!
      const natCall = await session.call('callCb', ['7']);
      assert.equal(natCall.ok, true, `expected patch_native calling patch_bytecode closure to succeed, got ${JSON.stringify(natCall)}`);
      assert.equal(natCall.tier, 'patch_native');
      assert.equal(natCall.i32, 415);

      // Verify TsfgHostApi.map_clear & set_clear inside shared-host hot-dll: (5+10) + 1 + 1 = 17
      const ct = await session.call('clearTest', ['5']);
      assert.equal(ct.ok, true, JSON.stringify(ct));
      assert.equal(ct.tier, 'patch_native');
      assert.equal(ct.i32, 17);
    } finally {
      await session.stop();
      await rm(workDir, { recursive: true, force: true });
    }
  }

  // 2. Shifted local closure index in `patch_bytecode` MUST NEVER alias base `FunctionCell` in `patch_native`!
  //    Also verify rollback while closure is live (zero UAF) + clean single-call reclaim after clear.
  {
    const v1 = `
let gCb: ((y: i32) => i32) | null = null;
export function deadMaker(k: i32): i32 {
  const f = (y: i32): i32 => k + y;
  return f(1);
}
export function setCb(k: i32): i32 {
  gCb = (y: i32): i32 => k + y;
  return k;
}
export function callCb(y: i32): i32 {
  const cb = gCb;
  if (cb === null) return -1;
  return cb(y);
}
export function clearCb(): i32 {
  gCb = null;
  return 0;
}
`;
    // Drop deadMaker's closure and change setCb to allocate a brand-new 2nd closure whose
    // patch-local function index shifts onto v1's base cell range (while setCb itself runs on patch_bytecode)!
    const v2Bc = `
let gCb: ((y: i32) => i32) | null = null;
export function deadMaker(k: i32): i32 {
  return k + 1;
}
export function setCb(k: i32): i32 {
  const prev = (y: i32): i32 => k + y;
  if (k < 0) {
    gCb = prev;
    return k;
  }
  gCb = (y: i32): i32 => k * 100 + y;
  return k + 1;
}
export function callCb(y: i32): i32 {
  const cb = gCb;
  if (cb === null) return -1;
  return cb(y);
}
export function clearCb(): i32 {
  gCb = null;
  return 0;
}
`;
    const v3Native = v2Bc.replace('return cb(y);', 'return cb(y) + 1;');

    const workDir = path.join(resolveTempDir('r09-r5-shifted-bc-closure'), `run_${Date.now()}`);
    const session = new TsLiveHotReloadSession({ workDir });
    try {
      await session.start(v1);
      const p2 = await session.applySourceUpdate(v2Bc, { tier: 'bytecode' });
      assert.equal(p2.status, 'patched', JSON.stringify(p2));
      assert.ok(p2.applied.some((a) => a.fn === 'setCb' && a.tier === 'patch_bytecode'), JSON.stringify(p2));
      assert.equal((await session.call('setCb', ['4'])).i32, 5);
      // VM returns 407
      assert.equal((await session.call('callCb', ['7'])).i32, 407);

      // Upgrade callCb to patch_native -> MUST call v2Bc's closure (407 + 1 = 408), NEVER v1's cell (11 + 1 = 12)!
      const p3 = await session.applySourceUpdate(v3Native, { tier: 'native' });
      assert.equal(p3.status, 'patched', JSON.stringify(p3));
      const natCall = await session.call('callCb', ['7']);
      assert.equal(natCall.ok, true, JSON.stringify(natCall));
      assert.equal(natCall.tier, 'patch_native');
      assert.equal(natCall.i32, 408);

      // Rollback setCb while gCb is still live -> reclaim MUST keep owning OwnedBcModule alive (zero UAF)!
      const rb = await session.rollback('setCb');
      assert.equal(rb.ok, true, JSON.stringify(rb));
      await session.reclaim();
      const afterRb = await session.call('callCb', ['7']);
      assert.equal(afterRb.ok, true, JSON.stringify(afterRb));
      assert.equal(afterRb.i32, 408);

      // Clear gCb and reclaim ONCE -> retired descriptor & dynamic bytecode closure cell cleanly reclaimed!
      assert.equal((await session.call('clearCb', [])).i32, 0);
      const rec = await session.reclaim();
      assert.equal(rec.ok, true, JSON.stringify(rec));
      assert.equal(rec.remainingRetired, 0, JSON.stringify(rec));
    } finally {
      await session.stop();
      await rm(workDir, { recursive: true, force: true });
    }
  }
});

test('R09 Final R6 Regressions (High-1): Nested Native->VM->Native Shared Semantic Fuel (Zero Recharge) & Combined Cross-Tier Call-Depth Limits', async () => {
  const v1 = `
let gCb: ((n: i32) => i32) | null = null;
let gDone: i32 = 0;

export function nativeLeaf(n: i32): i32 {
  let s: i32 = 0;
  for (let i: i32 = 0; i < n; i = i + 1) {
    s = s + 1;
  }
  return s;
}

export function nativeTick(x: i32): i32 {
  return x + 1;
}

export function vmMid(a: i32, b: i32): i32 {
  let s: i32 = 0;
  for (let i: i32 = 0; i < a; i = i + 1) {
    s = s + 1;
  }
  return s + nativeLeaf(b);
}

export function vmLoop(iters: i32): i32 {
  gDone = 0;
  let total: i32 = 0;
  for (let i: i32 = 0; i < iters; i = i + 1) {
    let inner: i32 = 0;
    for (let j: i32 = 0; j < 20; j = j + 1) {
      inner = inner + 1;
    }
    total = total + nativeTick(inner);
    gDone = gDone + 1;
  }
  return total;
}

export function setClosure(a: i32): i32 {
  if (a < 0) {
    gCb = null;
    return 0;
  }
  const tmp: i32[] = [a];
  gCb = null;
  return tmp[0];
}

export function nativeRec(n: i32): i32 {
  if (n <= 0) return 1;
  return 1 + nativeRec(n - 1);
}

export function vmRec(vmDepth: i32, natDepth: i32): i32 {
  if (vmDepth <= 1) return nativeRec(natDepth);
  return 1 + vmRec(vmDepth - 1, natDepth);
}

export function entryFuelMid(a: i32, b: i32): i32 {
  return vmMid(a, b);
}

export function entryFuelClosure(b: i32): i32 {
  const cb = gCb;
  if (cb === null) return -1;
  return cb(b);
}

export function entryFuelLoop(iters: i32): i32 {
  return vmLoop(iters);
}

export function entryDepth(vmDepth: i32, natDepth: i32): i32 {
  return vmRec(vmDepth, natDepth);
}

export function readDone(): i32 {
  return gDone;
}
`;

  // Patch setClosure on patch_bytecode so it creates a newly added capturing patch_bytecode closure calling nativeLeaf
  const v2Bc = v1.replace(
    '  const tmp: i32[] = [a];\n  gCb = null;\n  return tmp[0];',
    '  gCb = (b: i32): i32 => {\n    let s: i32 = 0;\n    for (let i: i32 = 0; i < a; i = i + 1) { s = s + 1; }\n    return s + nativeLeaf(b);\n  };\n  return a;',
  );

  // Patch all outer entries & inner native leaves/recursion to patch_native (leaving vmMid, vmLoop, vmRec & closure on bytecode!)
  const v3Native = v2Bc
    .replace('export function nativeLeaf(n: i32): i32 {\n  let s: i32 = 0;', 'export function nativeLeaf(n: i32): i32 {\n  let s: i32 = 0;\n  if (n < 0) return 0;')
    .replace('return x + 1;', 'return x + 2;')
    .replace('if (n <= 0) return 1;', 'if (n <= 0) return 2;')
    .replace('return vmMid(a, b);', 'return vmMid(a, b) + 0;')
    .replace('return cb(b);', 'return cb(b) + 0;')
    .replace('return vmLoop(iters);', 'return vmLoop(iters) + 0;')
    .replace('return vmRec(vmDepth, natDepth);', 'return vmRec(vmDepth, natDepth) + 0;');

  const workDir = path.join(resolveTempDir('r09-r6-nested-budget'), `run_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    const p2 = await session.applySourceUpdate(v2Bc, { tier: 'bytecode' });
    assert.equal(p2.status, 'patched', JSON.stringify(p2));
    assert.equal((await session.call('setClosure', ['40'])).i32, 40);

    const p3 = await session.applySourceUpdate(v3Native, { tier: 'native' });
    assert.equal(p3.status, 'patched', JSON.stringify(p3));

    // 1. Native -> base_bytecode (40 iters) -> Native (30 iters) with fuel=50 MUST trap r01-t-fuel!
    const fMidLow = await session.call('entryFuelMid', ['40', '30'], { fuel: 50 });
    assert.equal(fMidLow.ok, false, JSON.stringify(fMidLow));
    assert.equal(fMidLow.status, 'trap', JSON.stringify(fMidLow));
    assert.equal(fMidLow.code, 'r01-t-fuel', JSON.stringify(fMidLow));
    const fMidOk = await session.call('entryFuelMid', ['40', '30'], { fuel: 500 });
    assert.equal(fMidOk.ok, true, JSON.stringify(fMidOk));
    assert.equal(fMidOk.i32, 70);

    // 2. Native -> patch_bytecode closure (40 iters) -> Native (30 iters) with fuel=50 MUST trap r01-t-fuel!
    const fClLow = await session.call('entryFuelClosure', ['30'], { fuel: 50 });
    assert.equal(fClLow.ok, false, JSON.stringify(fClLow));
    assert.equal(fClLow.status, 'trap', JSON.stringify(fClLow));
    assert.equal(fClLow.code, 'r01-t-fuel', JSON.stringify(fClLow));
    const fClOk = await session.call('entryFuelClosure', ['30'], { fuel: 500 });
    assert.equal(fClOk.ok, true, JSON.stringify(fClOk));
    assert.equal(fClOk.i32, 70);

    // 3. Loop recharge prevention: Native -> vmLoop (10 iters * 20 ops calling nativeTick) with fuel=100 MUST trap r01-t-fuel!
    const fLoopLow = await session.call('entryFuelLoop', ['10'], { fuel: 100 });
    assert.equal(fLoopLow.ok, false, JSON.stringify(fLoopLow));
    assert.equal(fLoopLow.status, 'trap', JSON.stringify(fLoopLow));
    assert.equal(fLoopLow.code, 'r01-t-fuel', JSON.stringify(fLoopLow));
    const doneCount = (await session.call('readDone', [])).i32;
    assert.ok(doneCount < 10, `expected loop to trap before 10 iterations, got gDone=${doneCount}`);

    // 4. Combined cross-tier call depth: Native (1) -> vmRec (40) -> nativeRec (30) = 72 > 64 MUST trap r01-t-depth!
    const dTrap = await session.call('entryDepth', ['40', '30']);
    assert.equal(dTrap.ok, false, JSON.stringify(dTrap));
    assert.equal(dTrap.status, 'trap', JSON.stringify(dTrap));
    assert.equal(dTrap.code, 'r01-t-depth', JSON.stringify(dTrap));

    // 5. Clean recovery after nested fuel/depth traps (within budget: 1 + 20 + 21 = 42 <= 64)
    const dOk = await session.call('entryDepth', ['20', '20']);
    assert.equal(dOk.ok, true, JSON.stringify(dOk));
    // 19 vmRec frames + 20 nativeRec frames + base 2 = 41
    assert.equal(dOk.i32, 41);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Final R7 Regression (High-1): Post-start Unmapped patch_native Helpers & Recursive Named FunctionExpressions Enforce Shared cur_depth/max_depth (Zero Crash, Cross-Tier Depth Enforced)', async () => {
  const v1 = `
export function vmTail(n: i32): i32 {
  if (n <= 0) return 0;
  return 1 + vmTail(n - 1);
}
export function vmBridge(vmDepth: i32, addedDepth: i32): i32 {
  if (vmDepth <= 1) return entryAddedRec(addedDepth);
  return 1 + vmBridge(vmDepth - 1, addedDepth);
}
export function entryAddedRec(n: i32): i32 {
  return n;
}
export function entryAddedNamedRec(n: i32): i32 {
  const f = (k: i32): i32 => k;
  return f(n);
}
export function entryAddedBounce(addedDepth: i32, vmDepth: i32): i32 {
  return vmTail(vmDepth) + addedDepth;
}
export function outerBridge(vmDepth: i32, addedDepth: i32): i32 {
  return vmBridge(vmDepth, addedDepth);
}
`;

  const v2Native = `
function addedNativeRec(n: i32): i32 {
  if (n <= 0) return 1;
  return 1 + addedNativeRec(n - 1);
}
function addedBounce(addedDepth: i32, vmDepth: i32): i32 {
  if (addedDepth <= 1) return vmTail(vmDepth);
  return 1 + addedBounce(addedDepth - 1, vmDepth);
}
export function vmTail(n: i32): i32 {
  if (n <= 0) return 0;
  return 1 + vmTail(n - 1);
}
export function vmBridge(vmDepth: i32, addedDepth: i32): i32 {
  if (vmDepth <= 1) return entryAddedRec(addedDepth);
  return 1 + vmBridge(vmDepth - 1, addedDepth);
}
export function entryAddedRec(n: i32): i32 {
  return addedNativeRec(n);
}
export function entryAddedNamedRec(n: i32): i32 {
  const f = function selfRec(k: i32): i32 {
    if (k <= 0) return 1;
    return 1 + selfRec(k - 1);
  };
  return f(n);
}
export function entryAddedBounce(addedDepth: i32, vmDepth: i32): i32 {
  return addedBounce(addedDepth, vmDepth);
}
export function outerBridge(vmDepth: i32, addedDepth: i32): i32 {
  return vmBridge(vmDepth, addedDepth) + 0;
}
`;

  const workDir = path.join(resolveTempDir('r09-r7-local-fn-depth'), `run_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    const p2 = await session.applySourceUpdate(v2Native, { tier: 'native' });
    assert.equal(p2.status, 'patched', JSON.stringify(p2));

    // 1. Newly added unmapped helper within depth (10) succeeds
    const ok10 = await session.call('entryAddedRec', ['10']);
    assert.equal(ok10.ok, true, JSON.stringify(ok10));
    assert.equal(ok10.tier, 'patch_native');
    assert.equal(ok10.i32, 11);

    // 2. Newly added unmapped helper exceeding depth (80 & 50000 with high fuel) MUST trap r01-t-depth (zero stack overflow crash!)
    const trap80 = await session.call('entryAddedRec', ['80']);
    assert.equal(trap80.ok, false, JSON.stringify(trap80));
    assert.equal(trap80.status, 'trap', JSON.stringify(trap80));
    assert.equal(trap80.code, 'r01-t-depth', JSON.stringify(trap80));

    const trap50k = await session.call('entryAddedRec', ['50000'], { fuel: 5000000 });
    assert.equal(trap50k.ok, false, JSON.stringify(trap50k));
    assert.equal(trap50k.status, 'trap', JSON.stringify(trap50k));
    assert.equal(trap50k.code, 'r01-t-depth', JSON.stringify(trap50k));

    // 3. Newly added recursive named FunctionExpression exceeding depth (80) MUST trap r01-t-depth
    const trapNamed = await session.call('entryAddedNamedRec', ['80']);
    assert.equal(trapNamed.ok, false, JSON.stringify(trapNamed));
    assert.equal(trapNamed.status, 'trap', JSON.stringify(trapNamed));
    assert.equal(trapNamed.code, 'r01-t-depth', JSON.stringify(trapNamed));

    // 4. Cross-tier Native -> VM(40) -> Native -> addedNativeRec(35) (77 > 64) MUST trap r01-t-depth
    const trapVmToAdded = await session.call('outerBridge', ['40', '35']);
    assert.equal(trapVmToAdded.ok, false, JSON.stringify(trapVmToAdded));
    assert.equal(trapVmToAdded.status, 'trap', JSON.stringify(trapVmToAdded));
    assert.equal(trapVmToAdded.code, 'r01-t-depth', JSON.stringify(trapVmToAdded));

    // 5. Cross-tier Native -> addedBounce(40) -> VM(30) (72 > 64) MUST trap r01-t-depth
    const trapAddedToVm = await session.call('entryAddedBounce', ['40', '30']);
    assert.equal(trapAddedToVm.ok, false, JSON.stringify(trapAddedToVm));
    assert.equal(trapAddedToVm.status, 'trap', JSON.stringify(trapAddedToVm));
    assert.equal(trapAddedToVm.code, 'r01-t-depth', JSON.stringify(trapAddedToVm));

    // 6. Clean recovery after all depth traps (within budget: 15 + 15 = 30 <= 64)
    const okBounce = await session.call('entryAddedBounce', ['15', '15']);
    assert.equal(okBounce.ok, true, JSON.stringify(okBounce));
    assert.equal(okBounce.i32, 29);
    const okBridge = await session.call('outerBridge', ['15', '15']);
    assert.equal(okBridge.ok, true, JSON.stringify(okBridge));
    assert.equal(okBridge.i32, 30);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});
