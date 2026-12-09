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

test('R09 H3 Regression: Live TS Hot Reload of Class Getter, Setter, Static Method & Closure-in-Method HIR Mapping', async () => {
  const v1 = `
class Vault {
  _v: i32;
  constructor(init: i32) {
    this._v = init;
  }
  get current(): i32 {
    return this._v;
  }
  set current(x: i32) {
    this._v = x;
  }
  static baseBonus(): i32 {
    return 5;
  }
}
let vault: Vault = new Vault(10);
export function writeVal(x: i32): i32 {
  vault.current = x;
  return vault.current;
}
export function readTotal(): i32 {
  return vault.current + Vault.baseBonus();
}
`;
  const v2Getter = v1.replace('return this._v;', 'return this._v * 2;');
  const v3Setter = v2Getter.replace('this._v = x;', 'this._v = x + 3;');
  const v4Static = v3Setter.replace('return 5;', 'return 50;');

  const workDir = path.join(resolveTempDir('r09-live-h3-accessors'), `h3_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    assert.equal((await session.call('writeVal', ['20'])).i32, 20);
    // v1: 20 + 5 = 25
    assert.equal((await session.call('readTotal', [])).i32, 25);

    // 1. Hot-patch ONLY getter `Vault#current`: 20 * 2 + 5 = 45 (preserving live vault._v === 20!)
    const pGet = await session.applySourceUpdate(v2Getter, { tier: 'bytecode' });
    assert.equal(pGet.status, 'patched', JSON.stringify(pGet));
    assert.equal(pGet.applied.length, 1);
    assert.equal(pGet.applied[0].kind, 'getter');
    assert.equal((await session.call('readTotal', [])).i32, 45);

    // 2. Hot-patch ONLY setter `Vault#current`: writeVal(10) sets _v = 13 -> getter returns 26 -> total 31!
    const pSet = await session.applySourceUpdate(v3Setter, { tier: 'bytecode' });
    assert.equal(pSet.status, 'patched', JSON.stringify(pSet));
    assert.equal(pSet.applied.length, 1);
    assert.equal(pSet.applied[0].kind, 'setter');
    assert.equal((await session.call('writeVal', ['10'])).i32, 26);
    assert.equal((await session.call('readTotal', [])).i32, 31);

    // 3. Hot-patch ONLY static method `Vault#baseBonus`: 26 + 50 = 76!
    const pStatic = await session.applySourceUpdate(v4Static, { tier: 'bytecode' });
    assert.equal(pStatic.status, 'patched', JSON.stringify(pStatic));
    assert.equal(pStatic.applied.length, 1);
    assert.equal(pStatic.applied[0].kind, 'static_method');
    assert.equal((await session.call('readTotal', [])).i32, 76);

    // Confirm getter, setter, and static_method all live in unified `eng.hot.cells`
    const st = await session.status();
    const kinds = new Set(st.slots.map((s) => s.kind));
    assert.ok(kinds.has('getter'), `missing getter in ${JSON.stringify(st.slots)}`);
    assert.ok(kinds.has('setter'), `missing setter in ${JSON.stringify(st.slots)}`);
    assert.ok(kinds.has('static_method'), `missing static_method in ${JSON.stringify(st.slots)}`);

    // 4. Verify `mapCompiledModuleToHir` maps unified `tmeta.functions` closures inside class methods directly by `hirId`!
    const clAHir = { id: 'closure:/src/main.ts:Alpha#run:0', name: 'clA', friendlyKey: 'closure:/src/main.ts:Alpha#run:0', kind: 'closure', parentFnId: 'method:/src/main.ts:Alpha#run', exported: false, signatureHash: 'sha256:' + 'a'.repeat(64), effectHash: 'sha256:' + 'b'.repeat(64), captureLayoutHash: 'sha256:' + 'c'.repeat(64) };
    const clBHir = { id: 'closure:/src/main.ts:Beta#run:0', name: 'clB', friendlyKey: 'closure:/src/main.ts:Beta#run:0', kind: 'closure', parentFnId: 'method:/src/main.ts:Beta#run', exported: false, signatureHash: 'sha256:' + 'a'.repeat(64), effectHash: 'sha256:' + 'b'.repeat(64), captureLayoutHash: 'sha256:' + 'c'.repeat(64) };
    const mAHir = { id: 'method:/src/main.ts:Alpha#run', name: 'Alpha#run', friendlyKey: 'Alpha#run', kind: 'method', ownerClass: 'type:/src/main.ts:Alpha', exported: false, signatureHash: 'sha256:' + 'a'.repeat(64), effectHash: 'sha256:' + 'b'.repeat(64), captureLayoutHash: 'sha256:' + 'c'.repeat(64) };
    const mBHir = { id: 'method:/src/main.ts:Beta#run', name: 'Beta#run', friendlyKey: 'Beta#run', kind: 'method', ownerClass: 'type:/src/main.ts:Beta', exported: false, signatureHash: 'sha256:' + 'a'.repeat(64), effectHash: 'sha256:' + 'b'.repeat(64), captureLayoutHash: 'sha256:' + 'c'.repeat(64) };
    const syntheticCompiled = {
      tmeta: {
        functions: [
          { index: 0, id: mAHir.id, name: mAHir.name, kind: 'method', exported: false, signatureHash: mAHir.signatureHash, effectHash: mAHir.effectHash, captureLayoutHash: mAHir.captureLayoutHash },
          { index: 1, id: mBHir.id, name: mBHir.name, kind: 'method', exported: false, signatureHash: mBHir.signatureHash, effectHash: mBHir.effectHash, captureLayoutHash: mBHir.captureLayoutHash },
          { index: 2, id: clBHir.id, name: clBHir.name, kind: 'closure', exported: false, signatureHash: clBHir.signatureHash, effectHash: clBHir.effectHash, captureLayoutHash: clBHir.captureLayoutHash },
          { index: 3, id: clAHir.id, name: clAHir.name, kind: 'closure', exported: false, signatureHash: clAHir.signatureHash, effectHash: clAHir.effectHash, captureLayoutHash: clAHir.captureLayoutHash },
        ],
        globals: [],
      },
      hir: { globals: [] },
    };
    const syntheticHirMod = {
      staticSchemaHash: 'sha256:' + '0'.repeat(64),
      program: { functions: [mAHir, mBHir, clAHir, clBHir] },
      functionsById: new Map([
        [mAHir.id, mAHir],
        [mBHir.id, mBHir],
        [clAHir.id, clAHir],
        [clBHir.id, clBHir],
      ]),
    };
    const mapped = mapCompiledModuleToHir(syntheticCompiled, syntheticHirMod);
    // Even when clB appears BEFORE clA in compiled tmeta, direct hirId mapping places fnIdx 2 -> clBHir and fnIdx 3 -> clAHir!
    assert.equal(mapped.fnIdxByHirId.get(clBHir.id), 2);
    assert.equal(mapped.fnIdxByHirId.get(clAHir.id), 3);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 H4 Regression: Post-start() helper add -> modify updates live behavior & failed native compile atomically rolls back helper bytecode patch', async () => {
  const v1 = `
function h1(x: i32): i32 {
  return x * 2;
}
export function compute(x: i32): i32 {
  return h1(x) + 1;
}
`;
  const v2AddH2 = `
function h1(x: i32): i32 {
  return x * 2;
}
function h2(x: i32): i32 {
  return x + 10;
}
export function compute(x: i32): i32 {
  return h1(x) + h2(x);
}
`;
  const v3ModifyH2Only = `
function h1(x: i32): i32 {
  return x * 2;
}
function h2(x: i32): i32 {
  return x + 100;
}
export function compute(x: i32): i32 {
  return h1(x) + h2(x);
}
`;
  const v4BothHelperAndExport = `
function h1(x: i32): i32 {
  return x * 50;
}
function h2(x: i32): i32 {
  return x + 100;
}
export function compute(x: i32): i32 {
  return h1(x) + h2(x) + 999;
}
`;

  const workDir = path.join(resolveTempDir('r09-live-h4-helper'), `h4_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    // v1: 5*2 + 1 = 11
    assert.equal((await session.call('compute', ['5'])).i32, 11);

    // v2: add new helper h2 post-start(): 5*2 + (5+10) = 25
    const p2 = await session.applySourceUpdate(v2AddH2, { tier: 'bytecode' });
    assert.equal(p2.status, 'patched', JSON.stringify(p2));
    assert.equal((await session.call('compute', ['5'])).i32, 25);

    // v3: modify ONLY newly added helper h2 (NOT in base fnIdxByHirId!) -> live caller `compute` MUST re-patch -> 5*2 + (5+100) = 115!
    const p3 = await session.applySourceUpdate(v3ModifyH2Only, { tier: 'bytecode' });
    assert.equal(p3.status, 'patched', JSON.stringify(p3));
    assert.equal((await session.call('compute', ['5'])).i32, 115);

    // v4: BOTH non-exported helper `h1` AND exported `compute` change on tier='native',
    //     where native AOT compile throws AFTER `h1` bytecode was applied -> MUST atomically roll back `h1`!
    const pFail = await session.applySourceUpdate(v4BothHelperAndExport, {
      tier: 'native',
      compileNative: async () => {
        throw new Error('simulated-aot-compile-failure');
      },
    });
    assert.equal(pFail.status, 'rejected', JSON.stringify(pFail));
    assert.deepEqual(pFail.applied, []);
    assert.equal(pFail.rejected[0].code, 'r09-native-compile-failed');
    // Live behavior MUST STILL be v3 (115), NOT partial v4 helper (5*50 + 105 = 355)!
    assert.equal((await session.call('compute', ['5'])).i32, 115);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 M1 Regression: patch_native tpatchPath verifies attached_abi_hash fail-closed, mirrors cleanly on match, & unknown fnIdx returns clean JSON', async () => {
  const v1 = `
function leaf(x: i32): i32 { return x + 1; }
export function calc(x: i32): i32 { return leaf(x) + 10; }
`;
  const workDir = path.join(resolveTempDir('r09-live-m1-abi'), `m1_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    assert.equal((await session.call('calc', ['5'])).i32, 16);

    const leafId = session._hirIdFor('leaf');
    const leafIdx = session.fnIdxByHirId.get(leafId);
    const pub = session.publishedContracts.get(leafId);

    // 1. Compile a real unified_val DLL + .tpatch with a deliberately MISMATCHED abiHash!
    const wrongAbi = 'sha256:' + 'f'.repeat(64);
    const badCompiled = await compileHotValPatchDll(
      {
        name: 'tsfg_hot_leaf',
        codeVersion: 2,
        abiHash: wrongAbi,
        staticSchemaHash: session.currentStaticSchemaHash,
        signatureHash: pub.sigHash,
        effectHash: pub.effectHash,
        captureLayoutHash: pub.captureLayoutHash,
        bodyC: 'out_val->tag = 3; out_val->flags = 0; out_val->aux = 0; out_val->payload = 777; return 0;',
      },
      path.join(workDir, 'dll_bad_abi'),
      { tag: 'm1_wrong_abi' },
    );

    const badAbiRes = await session._send({
      op: 'patch_native',
      fnIdx: leafIdx,
      dllPath: badCompiled.dllPath,
      tpatchPath: badCompiled.tpatchPath,
      symbol: 'tsfg_hot_leaf',
      sigHash: pub.sigHash,
      effectHash: pub.effectHash,
      captureLayoutHash: pub.captureLayoutHash,
      staticSchemaHash: session.currentStaticSchemaHash,
    });
    assert.equal(badAbiRes.ok, false, JSON.stringify(badAbiRes));
    assert.equal(badAbiRes.error, 'AbiHashMismatch');
    assert.equal(badAbiRes.reason, 'AbiHandshakeMismatch');

    // 2. Compile a real unified_val DLL + .tpatch with MATCHING session.abiHash -> mirrors to attached_vm with zero split-brain!
    const goodCompiled = await compileHotValPatchDll(
      {
        name: 'tsfg_hot_leaf',
        codeVersion: 2,
        abiHash: session.abiHash,
        staticSchemaHash: session.currentStaticSchemaHash,
        signatureHash: pub.sigHash,
        effectHash: pub.effectHash,
        captureLayoutHash: pub.captureLayoutHash,
        bodyC: `
          int32_t x = (argc > 0 && args) ? (int32_t)(uint32_t)args[0].payload : 0;
          out_val->tag = 3; out_val->flags = 0; out_val->aux = 0;
          out_val->payload = (uint64_t)(uint32_t)(x * 10);
          return 0;`,
      },
      path.join(workDir, 'dll_good_abi'),
      { tag: 'm1_good_abi' },
    );
    const goodRes = await session._send({
      op: 'patch_native',
      fnIdx: leafIdx,
      dllPath: goodCompiled.dllPath,
      tpatchPath: goodCompiled.tpatchPath,
      symbol: 'tsfg_hot_leaf',
      sigHash: pub.sigHash,
      effectHash: pub.effectHash,
      captureLayoutHash: pub.captureLayoutHash,
      staticSchemaHash: session.currentStaticSchemaHash,
    });
    assert.equal(goodRes.ok, true, JSON.stringify(goodRes));
    assert.equal(goodRes.tier, 'patch_native');
    // Both direct call on `leaf` AND intra-VM call_direct from `calc` execute the unified_val DLL!
    assert.equal((await session.call('leaf', ['5'])).i32, 50);
    assert.equal((await session.call('calc', ['5'])).i32, 60);

    // 3. Out-of-range fnIdx MUST return clean JSON error without crashing!
    const badFnRes = await session._send({
      op: 'patch_bytecode',
      fnIdx: 9999,
      bcPath: path.join(workDir, 'base.tbc'),
    });
    assert.equal(badFnRes.ok, false);
    assert.equal(badFnRes.error, 'unknown-function');
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 M2 Regression: rollback() and applyModuleReloadTx() abort in-flight three_phase background workers & watchFile() closes prior watcher', async () => {
  const v1 = `
let acc: i32 = 10;
export function calc(x: i32): i32 {
  acc = acc + x;
  return acc;
}
`;
  const v2 = `
let acc: i32 = 10;
export function calc(x: i32): i32 {
  acc = acc + x * 10;
  return acc;
}
`;
  const v2b = `
let acc: i32 = 10;
export function calc(x: i32): i32 {
  acc = acc + x * 20;
  return acc;
}
`;
  const v3Migrated = `
let acc: i32 = 10;
let bonus: i32 = 5;
export function calc(x: i32): i32 {
  acc = acc + x + bonus;
  return acc;
}
`;

  const workDir = path.join(resolveTempDir('r09-live-m2-abort'), `m2_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    // acc: 10 + 2 = 12
    assert.equal((await session.call('calc', ['2'])).i32, 12);

    // 1. Start three_phase background native compile, immediately rollback() -> stale worker MUST abort!
    const p3a = await session.applySourceUpdate(v2, { tier: 'three_phase', waitForNative: false });
    assert.equal(p3a.status, 'patched');
    const rb = await session.rollback('calc');
    assert.equal(rb.ok, true, JSON.stringify(rb));
    const bgA = await p3a.backgroundNativePromise;
    assert.ok(bgA.status === 'aborted' || bgA.status === 'superseded', `unexpected bgA: ${JSON.stringify(bgA)}`);
    // Live cell MUST remain rolled-back v1 (`base_bytecode`): 12 + 3 = 15 (NOT 12 + 30)!
    const rAfterRb = await session.call('calc', ['3']);
    assert.equal(rAfterRb.i32, 15);
    assert.equal(rAfterRb.tier, 'base_bytecode');

    // 2. Start another three_phase background native compile, immediately run applyModuleReloadTx() -> stale worker MUST abort!
    const p3b = await session.applySourceUpdate(v2b, { tier: 'three_phase', waitForNative: false });
    assert.equal(p3b.status, 'patched');
    const tx = await session.applyModuleReloadTx(v3Migrated);
    assert.equal(tx.status, 'committed', JSON.stringify(tx));
    assert.equal(tx.staticEpoch, 2);
    const bgB = await p3b.backgroundNativePromise;
    assert.ok(bgB.status === 'aborted' || bgB.status === 'superseded', `unexpected bgB: ${JSON.stringify(bgB)}`);
    // Live cell runs epoch 2 (`acc=15`, `bonus=5`): 15 + 4 + 5 = 24!
    const rAfterTx = await session.call('calc', ['4']);
    assert.equal(rAfterTx.i32, 24);
    assert.equal(rAfterTx.staticEpoch, 2);

    // 3. Re-invoking watchFile() closes prior watcher cleanly without leaking handles!
    const watchPath = path.join(workDir, 'watched.ts');
    await writeFile(watchPath, v3Migrated, 'utf8');
    const w1 = session.watchFile(watchPath, { debounceMs: 50 });
    const w2 = session.watchFile(watchPath, { debounceMs: 50 });
    assert.notEqual(w1, w2);
    assert.equal(session.watcher, w2);
  } finally {
    await session.stop();
    // watchFile() on a stopped session MUST return null without creating a leaked watcher
    assert.equal(session.watchFile(path.join(workDir, 'watched.ts')), null);
    assert.equal(session.watcher, null);
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 R2 Regression: Exact Closure Mapping for Sibling Closures, Nested Closures (Depth 2+), and Named Function Expression Closures', async () => {
  // (a) Sibling closures `f1` & `f2` in one function (MLIR emits __tsfg_fn_1 before __tsfg_fn_0!)
  const siblingV1 = `
export function compute(x: i32): i32 {
  const a: i32 = 1;
  const f1 = (v: i32): i32 => v + a;
  const f2 = (b: i32): i32 => b * 10;
  return f1(x) + f2(x);
}
`;
  const siblingV2 = siblingV1.replace('b * 10', 'b * 100');
  const siblingV3 = siblingV2.replace('v + a', 'v + a * 7');

  const workDirA = path.join(resolveTempDir('r09-r2-sibling-closures'), `sib_${Date.now()}`);
  const sessA = new TsLiveHotReloadSession({ workDir: workDirA });
  try {
    await sessA.start(siblingV1);
    assert.equal((await sessA.call('compute', ['5'])).i32, 56); // (5+1) + (5*10)

    const p2 = await sessA.applySourceUpdate(siblingV2, { tier: 'bytecode' });
    assert.equal(p2.status, 'patched', JSON.stringify(p2));
    assert.equal(p2.applied.length, 1);
    assert.equal(p2.applied[0].kind, 'closure');
    assert.equal((await sessA.call('compute', ['5'])).i32, 506); // (5+1) + (5*100)

    const p3 = await sessA.applySourceUpdate(siblingV3, { tier: 'bytecode' });
    assert.equal(p3.status, 'patched', JSON.stringify(p3));
    assert.equal(p3.applied.length, 1);
    assert.equal(p3.applied[0].kind, 'closure');
    assert.equal((await sessA.call('compute', ['5'])).i32, 512); // (5+7) + (5*100)
  } finally {
    await sessA.stop();
    await rm(workDirA, { recursive: true, force: true });
  }

  // (b) Nested closures (`makeG -> f -> g`, live escaped `savedG`)
  const nestedV1 = `
function makeG(off: i32): () => i32 {
  const f = (k: i32): () => i32 => {
    const g = (): i32 => off + k;
    return g;
  };
  return f(12);
}
let savedG: () => i32 = makeG(10);
export function callSavedG(): i32 {
  return savedG();
}
`;
  const nestedV2 = nestedV1.replace('off + k;', 'off + k + 1000;');

  const workDirB = path.join(resolveTempDir('r09-r2-nested-closures'), `nest_${Date.now()}`);
  const sessB = new TsLiveHotReloadSession({ workDir: workDirB });
  try {
    await sessB.start(nestedV1);
    assert.equal((await sessB.call('callSavedG', [])).i32, 22); // 10 + 12

    const pNested = await sessB.applySourceUpdate(nestedV2, { tier: 'bytecode' });
    assert.equal(pNested.status, 'patched', JSON.stringify(pNested));
    assert.equal(pNested.applied.length, 1);
    assert.equal(pNested.applied[0].kind, 'closure');
    // Existing live `savedG` keeps captured (off=10, k=12) and runs patched inner `g` -> 1022!
    assert.equal((await sessB.call('callSavedG', [])).i32, 1022);
  } finally {
    await sessB.stop();
    await rm(workDirB, { recursive: true, force: true });
  }

  // (c) Named function expression closure (`const f = function myCl(x: i32): i32 { ... }`)
  const namedV1 = `
export function run(x: i32): i32 {
  const off: i32 = 5;
  const f = function myCl(v: i32): i32 {
    return v + off;
  };
  return f(x);
}
`;
  const namedV2 = namedV1.replace('return v + off;', 'return v * 3 + off;');

  const workDirC = path.join(resolveTempDir('r09-r2-named-closure'), `named_${Date.now()}`);
  const sessC = new TsLiveHotReloadSession({ workDir: workDirC });
  try {
    await sessC.start(namedV1);
    assert.equal((await sessC.call('run', ['7'])).i32, 12); // 7 + 5

    const pNamed = await sessC.applySourceUpdate(namedV2, { tier: 'bytecode' });
    assert.equal(pNamed.status, 'patched', JSON.stringify(pNamed));
    assert.equal(pNamed.applied.length, 1);
    assert.equal(pNamed.applied[0].kind, 'closure');
    assert.ok(pNamed.applied[0].hirId.endsWith('#myCl'), `expected #myCl in ${JSON.stringify(pNamed.applied[0])}`);
    assert.equal((await sessC.call('run', ['7'])).i32, 26); // 7*3 + 5
  } finally {
    await sessC.stop();
    await rm(workDirC, { recursive: true, force: true });
  }

  // (d) Pre-aborted AbortSignal in compileTsNativeBackground rejects immediately without spawning a child
  const svc = new R09CompilerService();
  try {
    const ac = new AbortController();
    ac.abort();
    await assert.rejects(
      () => svc.compileTsNativeBackground({ signal: ac.signal }),
      /aborted/,
    );
    assert.equal(svc.activeChildren.size, 0);
  } finally {
    await svc.stop();
  }
});

test('R09 Final R1 Regression (Critical-2, Critical-3, High-2): Shared-Host Native Hot-Patch DLL for Non-Exported Helpers, Class Methods/Getters/Setters/Statics, Closures & Live Managed Globals + Re-entrant VM->Native->VM', async () => {
  const v1 = `
class Counter {
  n: i32;
  constructor(init: i32) { this.n = init; }
  add(delta: i32): i32 {
    this.n = this.n + delta;
    return this.n;
  }
  get total(): i32 { return this.n; }
  set total(v: i32) { this.n = v; }
  static bonus(x: i32): i32 { return x + 1; }
}

function bytecodeCallback(v: i32): i32 {
  return v + 100;
}

function scaleHelper(c: Counter, arr: i32[], x: i32): i32 {
  arr.push(x);
  return bytecodeCallback(c.add(x));
}

function makeAdder(offset: i32): (x: i32) => i32 {
  return (x: i32): i32 => x + offset;
}

let gCounter: Counter = new Counter(10);
let gArr: i32[] = [1, 2];
let gClosure: (x: i32) => i32 = makeAdder(7);

export function runAll(x: i32): i32 {
  const s: i32 = scaleHelper(gCounter, gArr, x);
  const b: i32 = Counter.bonus(x);
  const c: i32 = gClosure(x);
  return s + b + c + gCounter.total + toI32(gArr.length);
}

export function setTotalExport(v: i32): i32 {
  gCounter.total = v;
  return gCounter.total;
}

export function readArrLast(): i32 {
  return gArr[gArr.length - 1];
}
`;

  // Edit 1 (tier: 'native'): Patch non-exported helper (takes class+array refs & calls bytecodeCallback!),
  // class method, getter, setter, static method, AND live escaped closure DIRECTLY to shared-host native DLL!
  const v2AllNative = v1
    .replace('return bytecodeCallback(c.add(x));', 'return bytecodeCallback(c.add(x * 2));')
    .replace('this.n = this.n + delta;', 'this.n = this.n + delta + 1;')
    .replace('get total(): i32 { return this.n; }', 'get total(): i32 { return this.n + 5; }')
    .replace('set total(v: i32) { this.n = v; }', 'set total(v: i32) { this.n = v * 2; }')
    .replace('static bonus(x: i32): i32 { return x + 1; }', 'static bonus(x: i32): i32 { return x + 10; }')
    .replace('return (x: i32): i32 => x + offset;', 'return (x: i32): i32 => x + offset * 3;');

  // Edit 2 (tier: 'three_phase'): Patch ONLY non-exported helper & class method via true 3-phase!
  const v3ThreePhase = v2AllNative
    .replace('return bytecodeCallback(c.add(x * 2));', 'return bytecodeCallback(c.add(x * 3));')
    .replace('this.n = this.n + delta + 1;', 'this.n = this.n + delta + 2;');

  const workDir = path.join(resolveTempDir('r09-r1-shared-host-native'), `run_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    // Initial bytecode call:
    //   gCounter.n = 10 -> c.add(3) => 13; gArr=[1,2,3] (len=3); s = 13 + 100 = 113
    //   b = 3 + 1 = 4; c = 3 + 7 = 10; total = 13; len = 3 => 113 + 4 + 10 + 13 + 3 = 143
    assert.equal((await session.call('runAll', ['3'])).i32, 143);
    assert.equal((await session.call('readArrLast', [])).i32, 3);

    // Patch ALL 6 non-exported units (helper, method, getter, setter, static, closure) directly to patch_native!
    const pNat = await session.applySourceUpdate(v2AllNative, { tier: 'native' });
    assert.equal(pNat.status, 'patched', JSON.stringify(pNat));
    assert.equal(pNat.applied.length, 6, JSON.stringify(pNat.applied));
    for (const a of pNat.applied) {
      assert.equal(a.tier, 'patch_native', `expected patch_native for ${a.fn} (${a.kind}), got ${a.tier}`);
    }

    // Call runAll(4) — `runAll` (bytecode) -> `scaleHelper` (NATIVE, receives live gCounter & gArr!)
    //   -> `Counter.add` (NATIVE, mutates SAME live gCounter.n: 13 -> 13 + 8 + 1 = 22!)
    //   -> `bytecodeCallback` (re-entrant BYTECODE! 22 + 100 = 122!)
    //   gArr is now [1, 2, 3, 4] (len=4) on ONE shared GenGc heap!
    //   b = Counter.bonus(4) [NATIVE] = 14
    //   c = gClosure(4) [NATIVE with live GenGc env_obj offset=7!] = 4 + 7*3 = 25
    //   gCounter.total [NATIVE getter] = 22 + 5 = 27
    //   Total = 122 + 14 + 25 + 27 + 4 = 192!
    assert.equal((await session.call('runAll', ['4'])).i32, 192);
    // Bytecode `readArrLast` MUST see element `4` pushed by native `scaleHelper` into the SAME gArr!
    assert.equal((await session.call('readArrLast', [])).i32, 4);
    // Native setter doubles input: setTotalExport(50) -> gCounter.n = 100 -> getter returns 105!
    assert.equal((await session.call('setTotalExport', ['50'])).i32, 105);

    // True 3-phase hot reload on non-exported helper + class method (no exported functions changed!)
    const p3p = await session.applySourceUpdate(v3ThreePhase, { tier: 'three_phase', waitForNative: true });
    assert.equal(p3p.status, 'patched', JSON.stringify(p3p));
    assert.equal(p3p.phase1Bytecode.length, 2, JSON.stringify(p3p.phase1Bytecode));
    assert.equal(p3p.phase2Native.length, 2, JSON.stringify(p3p.phase2Native));
    assert.ok(p3p.phase2Native.every((a) => a.tier === 'patch_native'), JSON.stringify(p3p.phase2Native));

    // gCounter.n = 100 -> add(2*3) = 100 + 6 + 2 = 108; s = 208; gArr len = 5;
    // b = 2 + 10 = 12; c = 2 + 21 = 23; total = 108 + 5 = 113 => 208 + 12 + 23 + 113 + 5 = 361!
    assert.equal((await session.call('runAll', ['2'])).i32, 361);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Final R1 Regression (Critical-4): ModuleReloadTx roots preserved Array, string, Map & closure globals across heavy $moduleInit minor GC', async () => {
  const v1 = `
function makeTagFn(base: i32): (x: i32) => i32 {
  return (x: i32): i32 => x + base;
}
let gArr: number[] = [10, 20];
let gStr: string = "hello";
let gMap: Map<string, number> = new Map<string, number>();
let gFn: (x: i32) => i32 = makeTagFn(50);

export function seed(): i32 {
  gArr.push(30);
  gStr = gStr + "_live";
  gMap.set("k", 777);
  return toI32(gArr.length);
}

export function verify(): i32 {
  const arrOk = gArr.length === 3 && gArr[0] === 10 && gArr[2] === 30;
  const strOk = gStr === "hello_live";
  const mapOk = gMap.get("k") === 777;
  const fnOk = gFn(5) === 55;
  if (!arrOk) return 1;
  if (!strOk) return 2;
  if (!mapOk) return 3;
  if (!fnOk) return 4;
  return 42;
}
`;

  // V2 adds a new global whose initializer allocates 6000 young objects/strings to force multiple minor GCs during $moduleInit!
  const v2SchemaAddWithGcStorm = `
function makeTagFn(base: i32): (x: i32) => i32 {
  return (x: i32): i32 => x + base;
}
function triggerMinorGcStorm(): i32 {
  let chunk: string = "abcdefgh";
  for (let k: i32 = 0; k < 13; k = k + 1) {
    chunk = chunk + chunk;
  }
  let acc: i32 = 0;
  for (let i: i32 = 0; i < 320; i = i + 1) {
    const tmp: string = chunk + "!";
    acc = acc + toI32(tmp.length);
  }
  return acc;
}
let gArr: number[] = [10, 20];
let gStr: string = "hello";
let gMap: Map<string, number> = new Map<string, number>();
let gFn: (x: i32) => i32 = makeTagFn(50);
let gStormResult: i32 = triggerMinorGcStorm();

export function seed(): i32 {
  gArr.push(30);
  gStr = gStr + "_live";
  gMap.set("k", 777);
  return toI32(gArr.length);
}

export function verify(): i32 {
  const arrOk = gArr.length === 3 && gArr[0] === 10 && gArr[2] === 30;
  const strOk = gStr === "hello_live";
  const mapOk = gMap.get("k") === 777;
  const fnOk = gFn(5) === 55;
  const stormOk = gStormResult === 320 * 65537;
  if (!arrOk) return 1;
  if (!strOk) return 2;
  if (!mapOk) return 3;
  if (!fnOk) return 4;
  if (!stormOk) return 5;
  return 42;
}
`;

  const workDir = path.join(resolveTempDir('r09-r1-tx-gc-root'), `run_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    assert.equal((await session.call('seed', [])).i32, 3);
    assert.equal((await session.call('verify', [])).i32, 42);

    const tx = await session.applyModuleReloadTx(v2SchemaAddWithGcStorm);
    assert.equal(tx.status, 'committed', JSON.stringify(tx));
    assert.equal(tx.staticEpoch, 2);

    // Every preserved managed global (Array, string, Map, closure) MUST survive $moduleInit minor GCs intact!
    const res = await session.call('verify', []);
    assert.equal(res.ok, true, JSON.stringify(res));
    assert.equal(res.i32, 42, `expected 42, got ${JSON.stringify(res)}`);
    assert.ok(res.gcMinor >= 1, `expected minor GCs during $moduleInit storm, got gcMinor=${res.gcMinor}`);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});
