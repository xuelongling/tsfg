// SPDX-License-Identifier: MIT
// Real TypeScript Function-Level Live Hot-Reload E2E Suite:
//   - Persistent `tsfg-runtime --serve` process routing ALL functions through `eng.hot.cells`
//   - Official Go Frontend `tsfg-frontend.exe --tsfg-hir-v1` contract & diff extraction
//   - Live Bytecode Tier patch (v1 -> v2) with f64 & string signatures
//   - Live Native Windows x64 AOT DLL Tier patch (v2 -> v3) with generic TypedVal + string ABI
//   - True 3-Phase Hot Reload (`Old Native -> Immediate Bytecode -> Background Native DLL`)
//   - Non-exported internal helper, Class instance method, and Live Escaped Closure hot-reload
//     preserving live `GenGc` heap objects & `env_obj` + rejecting `captureLayoutHash` mismatch
//   - End-to-end Transactional `.ts` Static-State Schema Migration (`ModuleReloadTx`:
//     `begin` -> `stage` -> `validate` -> `commit` | `rollback`)
//   - Fail-closed signature/effect/capture/static-schema mismatch rejection without disturbing live state
//   - Zero-restart live rollback preserving globals & unloading retired DLLs
//   - Real `fs.watch` disk-save automatic hot reload + leak-free `stop()` teardown
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { R09CompilerService, compileHotValPatchDll } from '../../tooling/compiler-service/r09-compiler-service.mjs';
import {
  TsLiveHotReloadSession,
  extractTsModuleContracts,
  mapCompiledModuleToHir,
} from '../../tooling/compiler-service/ts-live-hot-reload.mjs';

function f64FromHex(hex) {
  const buf = Buffer.from(hex, 'hex');
  return buf.readDoubleBE(0);
}

test('R09 Live TS Hot Reload: real .ts stateful module -> Bytecode patch -> Native x64 DLL patch -> Signature reject -> Rollback (zero restart)', async () => {
  const v1 = `
let tickCount: f64 = 0;
export function compute(x: f64): f64 {
  return x * 2 + 1;
}
export function greet(name: string): string {
  return "hello " + name;
}
export function step(x: f64): f64 {
  tickCount = tickCount + 1;
  return compute(x) + tickCount;
}
`;

  const v2 = `
let tickCount: f64 = 0;
export function compute(x: f64): f64 {
  return x * 3 + 5;
}
export function greet(name: string): string {
  return "hi " + name + "!";
}
export function step(x: f64): f64 {
  tickCount = tickCount + 1;
  return compute(x) + tickCount;
}
`;

  const v3 = `
let tickCount: f64 = 0;
export function compute(x: f64): f64 {
  return x * 10;
}
export function greet(name: string): string {
  return "native:" + name;
}
export function step(x: f64): f64 {
  tickCount = tickCount + 1;
  return compute(x) + tickCount;
}
`;

  const vBadSig = `
let tickCount: f64 = 0;
export function compute(x: f64, extra: f64): f64 {
  return x * 10 + extra;
}
export function greet(name: string): string {
  return "native:" + name;
}
export function step(x: f64): f64 {
  tickCount = tickCount + 1;
  return compute(x, 1) + tickCount;
}
`;

  const workDir = path.join(resolveTempDir('r09-live-e2e'), `run_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    const ready = await session.start(v1);
    assert.equal(ready.status, 'ready');
    assert.equal(ready.staticEpoch, 1);

    // 1. Base v1 execution (tickCount becomes 1; compute(10) = 21; step = 22)
    const r1 = await session.call('step', ['f64:10']);
    assert.equal(r1.ok, true, JSON.stringify(r1));
    assert.equal(f64FromHex(r1.f64Bits), 22);
    const g1 = await session.call('greet', ['string:tsfg']);
    assert.equal(g1.ok, true);
    assert.equal(g1.str, 'hello tsfg');

    // 2. Live Bytecode Tier hot-patch of ONLY `compute` and `greet` (`step` stays v1!)
    const p2 = await session.applySourceUpdate(v2, { tier: 'bytecode' });
    assert.equal(p2.status, 'patched', JSON.stringify(p2));
    assert.deepEqual(p2.applied.map((a) => a.fn).sort(), ['compute', 'greet']);
    assert.ok(p2.applied.every((a) => a.tier === 'patch_bytecode' && a.codeVersion === 2));

    // `step` (base v1) calls `compute` via live FunctionCell -> v2 (35) + persistent tickCount (2) = 37!
    const r2 = await session.call('step', ['f64:10']);
    assert.equal(r2.ok, true, JSON.stringify(r2));
    assert.equal(f64FromHex(r2.f64Bits), 37);
    const g2 = await session.call('greet', ['string:tsfg']);
    assert.equal(g2.ok, true);
    assert.equal(g2.str, 'hi tsfg!');

    // 3. Live Native Windows x64 AOT DLL Tier hot-patch of `compute` (f64) and `greet` (string)!
    const p3 = await session.applySourceUpdate(v3, { tier: 'native' });
    assert.equal(p3.status, 'patched', JSON.stringify(p3));
    assert.deepEqual(p3.applied.map((a) => a.fn).sort(), ['compute', 'greet']);
    assert.ok(p3.applied.every((a) => a.tier === 'patch_native' && a.codeVersion === 3));

    // `step` (Zig VM) invokes REAL Native x64 DLL `tsfg_val_compute(10)` = 100 + persistent tickCount (3) = 103!
    const r3 = await session.call('step', ['f64:10']);
    assert.equal(r3.ok, true, JSON.stringify(r3));
    assert.equal(f64FromHex(r3.f64Bits), 103);
    const g3 = await session.call('greet', ['string:tsfg']);
    assert.equal(g3.ok, true, JSON.stringify(g3));
    assert.equal(g3.str, 'native:tsfg');

    // 4. Breaking signature change MUST be rejected fail-closed without disturbing v3 or tickCount!
    const pBad = await session.applySourceUpdate(vBadSig, { tier: 'bytecode' });
    assert.equal(pBad.status, 'rejected');
    assert.equal(pBad.rejected[0].code, 'r09-signature-mismatch');
    assert.equal(pBad.rejected[0].runtimeResponse.ok, false);
    assert.equal(pBad.rejected[0].runtimeResponse.error, 'SignatureMismatch');

    // 4a. Fixed-width tsfg scalar types MUST remain distinct in canonical HIR contracts (i32 !== f64 !== i64)!
    const cI32 = extractTsModuleContracts('let g: i32 = 0;\nexport function f(x: i32): i32 { return x + g; }\n');
    const cF64 = extractTsModuleContracts('let g: f64 = 0;\nexport function f(x: f64): f64 { return x + g; }\n');
    const cAlias = extractTsModuleContracts('type Score = i32;\nlet g: Score = 0;\nexport function f(x: Score): Score { return x + g; }\n');
    assert.notEqual(cI32.staticSchemaHash, cF64.staticSchemaHash);
    assert.notEqual(cI32.functions.get('f').sigHash, cF64.functions.get('f').sigHash);
    assert.equal(cI32.staticSchemaHash, cAlias.staticSchemaHash);
    assert.equal(cI32.functions.get('f').sigHash, cAlias.functions.get('f').sigHash);

    // 4b. Module global schema mutation MUST be rejected fail-closed (`forbidDataMigration: true`)!
    const vBadSchema = `${v3}\nlet extraGlobal: f64 = 99;\n`;
    const pSchema = await session.applySourceUpdate(vBadSchema, { tier: 'bytecode' });
    assert.equal(pSchema.status, 'rejected');
    assert.equal(pSchema.rejected[0].code, 'r09-static-schema-mismatch');
    assert.equal(pSchema.rejected[0].runtimeResponse.ok, false);
    assert.equal(pSchema.rejected[0].runtimeResponse.error, 'StaticSchemaMismatch');
    assert.equal(pSchema.rejected[0].runtimeResponse.reason, 'DataMigrationForbidden');

    // 4b2. Effect widening (pure `compute` mutating module global) MUST be rejected fail-closed (ADR-0018)!
    const vWideEffect = `
let tickCount: f64 = 0;
export function compute(x: f64): f64 {
  tickCount = tickCount + 1;
  return x * 10;
}
export function greet(name: string): string {
  return "native:" + name;
}
export function step(x: f64): f64 {
  tickCount = tickCount + 1;
  return compute(x) + tickCount;
}
`;
    const pEff = await session.applySourceUpdate(vWideEffect, { tier: 'bytecode' });
    assert.equal(pEff.status, 'rejected');
    assert.equal(pEff.rejected[0].code, 'r09-effect-mismatch');
    assert.equal(pEff.rejected[0].runtimeResponse.ok, false);
    assert.equal(pEff.rejected[0].runtimeResponse.error, 'ContractMismatch');
    assert.equal(pEff.rejected[0].runtimeResponse.reason, 'EffectContractMismatch');

    // 4c. Bad RPC arg, unknown op & OOB fnIdx MUST emit clean single error responses with zero crash/framing desync!
    const badArgRes = await session.call('step', ['not-a-valid-int']);
    assert.equal(badArgRes.ok, false);
    assert.equal(badArgRes.error, 'invalid-arg');
    const unkOpRes = await session._send({ op: 'does_not_exist', fn: 'step' });
    assert.equal(unkOpRes.ok, false);
    assert.equal(unkOpRes.error, 'unknown-op');
    const oobRes = await session._send({ op: 'call', fnIdx: 9999 });
    assert.equal(oobRes.ok, false);
    assert.equal(oobRes.error, 'unknown-function');

    // 4d. Removing or de-exporting an exported function MUST reject cleanly without crashing or mutating state!
    const vRemovedExport = `
let tickCount: f64 = 0;
export function compute(x: f64): f64 { return x * 10; }
export function step(x: f64): f64 { tickCount = tickCount + 1; return compute(x) + tickCount; }
`;
    const pRemoved = await session.applySourceUpdate(vRemovedExport, { tier: 'bytecode' });
    assert.equal(pRemoved.status, 'rejected');
    assert.equal(pRemoved.rejected[0].code, 'r09-export-removed');
    assert.equal(pRemoved.rejected[0].fn, 'greet');

    const vDeExported = `
let tickCount: f64 = 0;
export function compute(x: f64): f64 { return x * 10; }
function greet(name: string): string { return "native:" + name; }
export function step(x: f64): f64 { tickCount = tickCount + 1; return compute(x) + tickCount; }
`;
    const pDeExp = await session.applySourceUpdate(vDeExported, { tier: 'bytecode' });
    assert.equal(pDeExp.status, 'rejected');
    assert.equal(pDeExp.rejected[0].code, 'r09-export-removed');
    assert.equal(pDeExp.rejected[0].fn, 'greet');

    const r4 = await session.call('step', ['f64:10']);
    assert.equal(r4.ok, true);
    assert.equal(f64FromHex(r4.f64Bits), 104); // v3 (100) + persistent tickCount (4)

    // 5. Instant zero-restart rollback of `compute` from v3 native -> v2 bytecode with strictly monotonic codeVersion (4) & epoch reclamation!
    const rb = await session.rollback('compute');
    assert.equal(rb.ok, true);
    assert.equal(rb.codeVersion, 4);
    assert.equal(rb.tier, 'patch_bytecode');
    assert.ok(rb.unloadedDlls >= 1, `expected v3 DLL unload on rollback, got ${JSON.stringify(rb)}`);

    const r5 = await session.call('step', ['f64:10']);
    assert.equal(r5.ok, true);
    assert.equal(f64FromHex(r5.f64Bits), 40); // v2 (35) + persistent tickCount (5)

    // 6. Native DLL patch of stateful `step` itself synchronizes persistent VM globals (`tickCount`: 5 -> 15)!
    const v4StatefulNative = `
let tickCount: f64 = 0;

export function compute(x: f64): f64 {
  return x * 10;
}

export function greet(name: string): string {
  return "native:" + name;
}

export function step(x: f64): f64 {
  tickCount = tickCount + 10;
  return x + tickCount;
}
`;
    const p4 = await session.applySourceUpdate(v4StatefulNative, { tier: 'native' });
    assert.equal(p4.status, 'patched', JSON.stringify(p4));
    assert.deepEqual(p4.applied.map((a) => a.fn), ['step']);
    const r6 = await session.call('step', ['f64:10']);
    assert.equal(r6.ok, true, JSON.stringify(r6));
    assert.equal(f64FromHex(r6.f64Bits), 25); // synced tickCount (5 + 10 = 15) + 10 = 25!

    // Roll back `step` to base bytecode and confirm native mutation (tickCount === 15) persisted back into VM!
    const rbStep = await session.rollback('step');
    assert.equal(rbStep.ok, true);
    assert.equal(rbStep.codeVersion, 3);
    assert.equal(rbStep.tier, 'base_bytecode');
    assert.ok(rbStep.reclaimedDescriptors >= 1, `expected epoch reclamation of retired native DLL, got ${JSON.stringify(rbStep)}`);
    assert.ok(rbStep.unloadedDlls >= 1, `expected DLL unload, got ${JSON.stringify(rbStep)}`);

    const r7 = await session.call('step', ['f64:10']);
    assert.equal(r7.ok, true, JSON.stringify(r7));
    assert.equal(f64FromHex(r7.f64Bits), 51); // v2 compute (35) + persisted tickCount (15 + 1 = 16) = 51!

    const st = await session.status();
    assert.equal(st.ok, true);
    assert.equal(st.patches, 5);
    assert.ok(st.rejections >= 2);
    assert.equal(st.rollbacks, 2);
    assert.ok(st.reclaimedDescriptors >= 2);
    assert.ok(st.unloadedDlls >= 2);
    assert.equal(st.staticEpoch, 1);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Live TS Hot Reload: fs.watch disk edit triggers automatic live function patch & clean stop() clears pending timers', async () => {
  const workDir = path.join(resolveTempDir('r09-live-watch'), `watch_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  const tsFile = path.join(workDir, 'live_app.ts');

  const initial = `
let calls: i32 = 0;
export function score(n: i32): i32 { return n + 1; }
export function run(n: i32): i32 { calls = calls + 1; return score(n) + calls; }
`;
  const updated = `
let calls: i32 = 0;
export function score(n: i32): i32 { return n * 10; }
export function run(n: i32): i32 { calls = calls + 1; return score(n) + calls; }
`;

  await writeFile(tsFile, initial, 'utf8');
  const session = new TsLiveHotReloadSession({ workDir, filePath: tsFile });
  try {
    await session.start(initial);
    const before = await session.call('run', ['4']);
    assert.equal(before.ok, true);
    assert.equal(before.i32, 6); // (4 + 1) + 1

    const patchedPromise = new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('watchFile hot-reload timed out')), 15000);
      session.watchFile(tsFile, {
        tier: 'bytecode',
        debounceMs: 40,
        onUpdate: (u) => {
          if (u.status === 'patched') {
            clearTimeout(timer);
            resolve(u);
          }
        },
        onError: (e) => {
          clearTimeout(timer);
          reject(e);
        },
      });
    });

    // Save edited `.ts` to disk
    await writeFile(tsFile, updated, 'utf8');
    const patchEvt = await patchedPromise;
    assert.equal(patchEvt.status, 'patched');
    assert.equal(patchEvt.applied[0].fn, 'score');

    // Persistent `calls` is now 2, and `score(4)` is 40 -> 42!
    const after = await session.call('run', ['4']);
    assert.equal(after.ok, true);
    assert.equal(after.i32, 42);
  } finally {
    await session.stop();
    assert.equal(session._watchTimer, null);
    assert.equal(session._activeTimers.size, 0);
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Live TS Hot Reload: tsfg.hir.v1 contract accuracy + patched helper + nested closure + transitive effect widening & ADR-0018 narrowing', async () => {
  const objPropContract = extractTsModuleContracts(`
let tickCount: i32 = 0;
export function makeObj(x: i32): i32 {
  const o = { tickCount: x };
  return o.tickCount;
}
export function shadowThenMutate(flag: bool): i32 {
  if (flag) {
    const tickCount: i32 = 10;
    return tickCount;
  }
  tickCount = tickCount + 1;
  return tickCount;
}
function cbHelper(x: i32): i32 {
  tickCount = tickCount + 1;
  return x + 1;
}
export function viaCallback(x: i32): i32 {
  const fn = cbHelper;
  return fn(x);
}
export function viaShorthand(): i32 {
  const o = { tickCount };
  const f = { cbHelper };
  return o.tickCount + f.cbHelper(1);
}
`);
  // Object property key `{ tickCount: x }` does NOT read/write module global `tickCount`!
  assert.ok(!objPropContract.functions.get('makeObj').effects.some((e) => e.includes('tickCount')));
  assert.ok(objPropContract.functions.get('shadowThenMutate').effects.includes('write:tickCount'));
  assert.ok(objPropContract.functions.get('viaCallback').directCallNames.includes('cbHelper'));
  assert.ok(objPropContract.functions.get('viaCallback').effects.includes('write:tickCount'));
  assert.ok(objPropContract.functions.get('viaShorthand').effects.includes('read:tickCount'));
  assert.ok(objPropContract.functions.get('viaShorthand').directCallNames.includes('cbHelper'));
  assert.ok(objPropContract.functions.get('viaShorthand').effects.includes('write:tickCount'));

  // Default parameter initializers MUST participate in bodyHash & effect/directCall propagation!
  const defV1 = extractTsModuleContracts('let g: i32 = 0;\nfunction inc(): i32 { g = g + 1; return g; }\nexport function f(x: i32 = 1): i32 { return x; }\n');
  const defV2 = extractTsModuleContracts('let g: i32 = 0;\nfunction inc(): i32 { g = g + 1; return g; }\nexport function f(x: i32 = 2): i32 { return x; }\n');
  const defEff = extractTsModuleContracts('let g: i32 = 0;\nfunction inc(): i32 { g = g + 1; return g; }\nexport function f(x: i32 = inc()): i32 { return x; }\n');
  assert.notEqual(defV1.functions.get('f').bodyHash, defV2.functions.get('f').bodyHash);
  assert.equal(defV1.functions.get('f').effectKey, 'pure');
  assert.ok(defEff.functions.get('f').directCallNames.includes('inc'));
  assert.ok(defEff.functions.get('f').effects.includes('write:g'));

  const v1 = `
let tickCount: i32 = 0;
function helper(x: i32): i32 {
  return x + 1;
}
export function compute(x: i32): i32 {
  const offset: i32 = 10;
  const addOff = (v: i32): i32 => v + offset;
  return addOff(helper(x));
}
export function bump(): i32 {
  tickCount = tickCount + 1;
  return tickCount;
}
`;

  // Same capture layout (`offset` captured), updated helper + updated closure body!
  const v2HelperAndClosure = `
let tickCount: i32 = 0;
function helper(x: i32): i32 {
  return x * 3;
}
export function compute(x: i32): i32 {
  const offset: i32 = 20;
  const addOff = (v: i32): i32 => v * 2 + offset;
  return addOff(helper(x));
}
export function bump(): i32 {
  tickCount = tickCount + 1;
  return tickCount;
}
`;

  // Capture layout expansion (`scale` newly captured) MUST reject with CaptureLayoutMismatch!
  const vBadCaptureLayout = `
let tickCount: i32 = 0;
function helper(x: i32): i32 {
  return x * 3;
}
export function compute(x: i32): i32 {
  const offset: i32 = 20;
  const scale: i32 = 2;
  const addOff = (v: i32): i32 => v * scale + offset;
  return addOff(helper(x));
}
export function bump(): i32 {
  tickCount = tickCount + 1;
  return tickCount;
}
`;

  const v3HelperOnly = `
let tickCount: i32 = 0;
function helper(x: i32): i32 {
  return x + 5;
}
export function compute(x: i32): i32 {
  const offset: i32 = 20;
  const addOff = (v: i32): i32 => v * 2 + offset;
  return addOff(helper(x));
}
export function bump(): i32 {
  tickCount = tickCount + 1;
  return tickCount;
}
`;

  const v4TransitiveEffectWiden = `
let tickCount: i32 = 0;
function helper(x: i32): i32 {
  tickCount = tickCount + 1;
  return x + 5;
}
export function compute(x: i32): i32 {
  const offset: i32 = 20;
  const addOff = (v: i32): i32 => v * 2 + offset;
  return addOff(helper(x));
}
export function bump(): i32 {
  tickCount = tickCount + 1;
  return tickCount;
}
`;

  const workDir = path.join(resolveTempDir('r09-live-helper-closure'), `run_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    const b1 = await session.call('bump', []);
    assert.equal(b1.i32, 1);

    // v1: helper(4) = 5 -> addOff(5) = 15
    const r1 = await session.call('compute', ['4']);
    assert.equal(r1.ok, true, JSON.stringify(r1));
    assert.equal(r1.i32, 15);

    // v2: patches helper, compute, AND nested closure with preserved captureLayoutHash -> (4*3)*2 + 20 = 44!
    const p2 = await session.applySourceUpdate(v2HelperAndClosure, { tier: 'bytecode' });
    assert.equal(p2.status, 'patched', JSON.stringify(p2));
    const r2 = await session.call('compute', ['4']);
    assert.equal(r2.ok, true, JSON.stringify(r2));
    assert.equal(r2.i32, 44);

    // Capture layout change on closure MUST be rejected fail-closed!
    const pCapBad = await session.applySourceUpdate(vBadCaptureLayout, { tier: 'bytecode' });
    assert.equal(pCapBad.status, 'rejected', JSON.stringify(pCapBad));
    assert.ok(pCapBad.rejected.some((r) => r.code === 'r09-capture-layout-mismatch'), JSON.stringify(pCapBad));

    // v3: ONLY unexported helper changed -> ONLY helper's FunctionCell is patched, compute immediately sees v3 helper (4+5=9 -> 9*2+20=38)!
    const p3 = await session.applySourceUpdate(v3HelperOnly, { tier: 'bytecode' });
    assert.equal(p3.status, 'patched', JSON.stringify(p3));
    assert.deepEqual(p3.applied.map((a) => a.fn), ['helper']);
    const r3 = await session.call('compute', ['4']);
    assert.equal(r3.ok, true, JSON.stringify(r3));
    assert.equal(r3.i32, 38);

    // v4: helper mutates tickCount -> transitive effect widening on pure `compute` & `helper` rejected fail-closed!
    const p4 = await session.applySourceUpdate(v4TransitiveEffectWiden, { tier: 'bytecode' });
    assert.equal(p4.status, 'rejected', JSON.stringify(p4));
    assert.ok(p4.rejected.some((r) => r.fn === 'compute' && r.code === 'r09-effect-mismatch'), JSON.stringify(p4));
    const computeRej = p4.rejected.find((r) => r.fn === 'compute');
    assert.equal(computeRej.runtimeResponse?.ok, false);
    assert.equal(computeRej.runtimeResponse?.error, 'ContractMismatch');

    // Persistent global untouched after rejection
    const b2 = await session.call('bump', []);
    assert.equal(b2.i32, 2);

    // ADR-0018: narrowing effects on `bump` (writes-global -> pure) MUST succeed while preserving
    // the pinned Published Call Contract, and restoring writes-global within the bound MUST succeed!
    const v5NarrowBump = v3HelperOnly.replace(
      'export function bump(): i32 {\n  tickCount = tickCount + 1;\n  return tickCount;\n}',
      'export function bump(): i32 {\n  return 99;\n}',
    );
    const p5 = await session.applySourceUpdate(v5NarrowBump, { tier: 'bytecode' });
    assert.equal(p5.status, 'patched', JSON.stringify(p5));
    assert.equal((await session.call('bump', [])).i32, 99);

    const p6 = await session.applySourceUpdate(v3HelperOnly, { tier: 'bytecode' });
    assert.equal(p6.status, 'patched', JSON.stringify(p6));
    assert.equal((await session.call('bump', [])).i32, 3);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Live TS Hot Reload: patch_native caller stays synchronized when exported callee is patched or rolled back', async () => {
  const v1 = `
export function leaf(x: i32): i32 { return x + 1; }
export function caller(x: i32): i32 { return leaf(x) * 2; }
`;
  const v2NativeCaller = `
export function leaf(x: i32): i32 { return x + 1; }
export function caller(x: i32): i32 { return leaf(x) * 3; }
`;
  const v3LeafChanged = `
export function leaf(x: i32): i32 { return x + 10; }
export function caller(x: i32): i32 { return leaf(x) * 3; }
`;
  const v4BothNative = `
export function leaf(x: i32): i32 { return x + 100; }
export function caller(x: i32): i32 { return leaf(x) * 4; }
`;

  const workDir = path.join(resolveTempDir('r09-live-native-caller'), `run_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    assert.equal((await session.call('caller', ['5'])).i32, 12); // (5+1)*2

    // Patch `caller` to native tier (statically links leaf v1 inside DLL)
    const p2 = await session.applySourceUpdate(v2NativeCaller, { tier: 'native' });
    assert.equal(p2.status, 'patched', JSON.stringify(p2));
    assert.equal((await session.call('caller', ['5'])).i32, 18); // (5+1)*3

    // Patch ONLY `leaf` to bytecode tier -> `patch_native` `caller` must re-sync and see leaf v3!
    const p3 = await session.applySourceUpdate(v3LeafChanged, { tier: 'bytecode' });
    assert.equal(p3.status, 'patched', JSON.stringify(p3));
    assert.equal((await session.call('caller', ['5'])).i32, 45); // (5+10)*3

    // Patch both `leaf` and `caller` to native tier
    const p4 = await session.applySourceUpdate(v4BothNative, { tier: 'native' });
    assert.equal(p4.status, 'patched', JSON.stringify(p4));
    assert.equal((await session.call('caller', ['5'])).i32, 420); // (5+100)*4

    // Roll back ONLY `leaf` (to v3: x+10) -> `patch_native` `caller` (v4: *4) demotes to bytecode & observes rolled-back leaf!
    const rb = await session.rollback('leaf');
    assert.equal(rb.ok, true, JSON.stringify(rb));
    assert.equal((await session.call('caller', ['5'])).i32, 60); // (5+10)*4
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Live TS Hot Reload: Non-Exported Helper, Class Instance Method, and Live Escaped Closure Hot-Reload Preserving Live GenGc Heap Objects', async () => {
  const v1 = `
class Box {
  val: i32;
  constructor(v: i32) { this.val = v; }
  compute(x: i32): i32 { return this.val + x; }
}
function scaleHelper(x: i32): i32 {
  return x * 2;
}
function makeAdder(off: i32): (x: i32) => i32 {
  return (x: i32): i32 => x + off;
}
let savedBox: Box = new Box(10);
let savedClosure: (x: i32) => i32 = makeAdder(5);
export function bumpBox(d: i32): i32 {
  savedBox.val = savedBox.val + d;
  return savedBox.val;
}
export function evalAll(x: i32): i32 {
  const r: i32 = savedClosure(scaleHelper(savedBox.compute(x)));
  return r;
}
`;

  // Edit 1: ONLY non-exported helper `scaleHelper` changes (`x * 2` -> `x * 3`)
  const v2HelperOnly = v1.replace('return x * 2;', 'return x * 3;');

  // Edit 2: ONLY class instance method `Box#compute` changes (`this.val + x` -> `this.val + x * 2`)
  const v3MethodOnly = v2HelperOnly.replace('return this.val + x;', 'return this.val + x * 2;');

  // Edit 3: ONLY live closure body changes (`x + off` -> `x + off * 10`, SAME captureLayoutHash!)
  const v4ClosureOnly = v3MethodOnly.replace('return (x: i32): i32 => x + off;', 'return (x: i32): i32 => x + off * 10;');

  // Edit 4 (negative): Change live closure capture layout (add extra captured variable!)
  const v5BadCapture = v4ClosureOnly.replace(
    'function makeAdder(off: i32): (x: i32) => i32 {\n  return (x: i32): i32 => x + off * 10;\n}',
    'function makeAdder(off: i32): (x: i32) => i32 {\n  const extra: i32 = 7;\n  return (x: i32): i32 => x + off * 10 + extra;\n}',
  );

  const workDir = path.join(resolveTempDir('r09-live-full-units'), `units_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    const ready = await session.start(v1);
    assert.equal(ready.status, 'ready');

    // Mutate live `savedBox` on GenGc heap: 10 -> 15
    assert.equal((await session.call('bumpBox', ['5'])).i32, 15);
    // v1: ((15 + 3) * 2) + 5 = 41
    assert.equal((await session.call('evalAll', ['3'])).i32, 41);

    // 1. Hot-patch ONLY non-exported `scaleHelper`!
    const pHelper = await session.applySourceUpdate(v2HelperOnly, { tier: 'bytecode' });
    assert.equal(pHelper.status, 'patched', JSON.stringify(pHelper));
    assert.deepEqual(pHelper.applied.map((a) => a.fn), ['scaleHelper']);
    // ((15 + 3) * 3) + 5 = 59 (savedBox.val === 15 preserved!)
    assert.equal((await session.call('evalAll', ['3'])).i32, 59);

    // 2. Hot-patch ONLY class instance method `Box#compute`!
    const pMethod = await session.applySourceUpdate(v3MethodOnly, { tier: 'bytecode' });
    assert.equal(pMethod.status, 'patched', JSON.stringify(pMethod));
    assert.deepEqual(pMethod.applied.map((a) => a.fn), ['Box#compute']);
    assert.equal(pMethod.applied[0].kind, 'method');
    // Existing live `savedBox` immediately dispatches to patched `Box#compute`: ((15 + 6) * 3) + 5 = 68!
    assert.equal((await session.call('evalAll', ['3'])).i32, 68);

    // 3. Hot-patch ONLY live escaped closure body (NEVER recreating `savedClosure`!)
    const pClosure = await session.applySourceUpdate(v4ClosureOnly, { tier: 'bytecode' });
    assert.equal(pClosure.status, 'patched', JSON.stringify(pClosure));
    assert.equal(pClosure.applied.length, 1);
    assert.equal(pClosure.applied[0].kind, 'closure');
    // Existing live `savedClosure` preserves `env_obj` (off === 5) and runs new body: ((15 + 6) * 3) + 50 = 113!
    assert.equal((await session.call('evalAll', ['3'])).i32, 113);

    // 4. Reject capture layout mismatch on live closure fail-closed!
    const pBadCap = await session.applySourceUpdate(v5BadCapture, { tier: 'bytecode' });
    assert.equal(pBadCap.status, 'rejected', JSON.stringify(pBadCap));
    assert.ok(pBadCap.rejected.some((r) => r.code === 'r09-capture-layout-mismatch'), JSON.stringify(pBadCap));
    // Live state untouched!
    assert.equal((await session.call('evalAll', ['3'])).i32, 113);

    // 5. Rollback closure AND class method individually!
    const closureHirId = pClosure.applied[0].hirId;
    const rbCl = await session.rollback(closureHirId);
    assert.equal(rbCl.ok, true, JSON.stringify(rbCl));
    assert.equal((await session.call('evalAll', ['3'])).i32, 68);

    const rbMeth = await session.rollback('Box#compute');
    assert.equal(rbMeth.ok, true, JSON.stringify(rbMeth));
    assert.equal((await session.call('evalAll', ['3'])).i32, 59);

    // Verify ALL function cells (exported, internal_helper, method, closure) are reported in `eng.hot.cells` status!
    const st = await session.status();
    assert.equal(st.ok, true);
    const kinds = new Set(st.slots.map((s) => s.kind));
    assert.ok(kinds.has('function'), `missing function in ${JSON.stringify(st.slots)}`);
    assert.ok(kinds.has('internal_helper'), `missing internal_helper in ${JSON.stringify(st.slots)}`);
    assert.ok(kinds.has('method'), `missing method in ${JSON.stringify(st.slots)}`);
    assert.ok(kinds.has('closure'), `missing closure in ${JSON.stringify(st.slots)}`);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Live TS True 3-Phase Hot Reload (Old Native -> Immediate Verified Bytecode -> Background Native DLL) + Interactive Debug Hook', async () => {
  const v1 = `
let tickCount: f64 = 0;
export function compute(x: f64): f64 { return x + 1; }
export function step(x: f64): f64 {
  tickCount = tickCount + 1;
  return compute(x) + tickCount;
}
`;
  const v2Native = `
let tickCount: f64 = 0;
export function compute(x: f64): f64 { return x * 5; }
export function step(x: f64): f64 {
  tickCount = tickCount + 1;
  return compute(x) + tickCount;
}
`;
  const v3ThreePhase = `
let tickCount: f64 = 0;
export function compute(x: f64): f64 { return x * 20; }
export function step(x: f64): f64 {
  tickCount = tickCount + 1;
  return compute(x) + tickCount;
}
`;

  const workDir = path.join(resolveTempDir('r09-live-3phase'), `tp_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);

    // Step 1: Upgrade `compute` to Old Native DLL (v2)
    const pOldNative = await session.applySourceUpdate(v2Native, { tier: 'native' });
    assert.equal(pOldNative.status, 'patched', JSON.stringify(pOldNative));
    assert.equal(pOldNative.applied[0].tier, 'patch_native');
    // tickCount -> 1; compute(10) = 50 -> step = 51
    const rOldNative = await session.call('step', ['f64:10']);
    assert.equal(f64FromHex(rOldNative.f64Bits), 51);

    // Step 2: True 3-phase hot reload (`Old Native -> Immediate Verified Bytecode -> Background New Native DLL`)!
    let sawBytecodePhase = false;
    let bytecodePhaseVal = null;
    const p3p = await session.applySourceUpdate(v3ThreePhase, {
      tier: 'three_phase',
      waitForNative: true,
      onBytecodePhase: async (evt) => {
        sawBytecodePhase = true;
        assert.equal(evt.applied[0].tier, 'patch_bytecode');
        assert.equal(evt.applied[0].codeVersion, 3);
        // Execute a live frame ON Phase 1 Verified Bytecode while Phase 2 Native DLL compiles in background!
        // tickCount -> 2; compute(10) = 200 -> step = 202
        const midRes = await session.call('step', ['f64:10']);
        assert.equal(midRes.ok, true);
        bytecodePhaseVal = f64FromHex(midRes.f64Bits);
      },
    });
    assert.equal(p3p.status, 'patched', JSON.stringify(p3p));
    assert.equal(sawBytecodePhase, true);
    assert.equal(bytecodePhaseVal, 202);
    assert.equal(p3p.phase1Bytecode[0].tier, 'patch_bytecode');
    assert.equal(p3p.phase2Native[0].tier, 'patch_native');
    assert.equal(p3p.phase2Native[0].codeVersion, 4);

    // Execute live frame ON Phase 2 New Native DLL: tickCount -> 3; compute(10) = 200 -> step = 203!
    const rNewNative = await session.call('step', ['f64:10']);
    assert.equal(rNewNative.ok, true);
    assert.equal(f64FromHex(rNewNative.f64Bits), 203);

    // Verify interactive debug hook on `--serve` `call` captures live VM step events cleanly!
    const dbgRes = await session.call('step', ['f64:10'], { debugStep: true });
    assert.equal(dbgRes.ok, true, JSON.stringify(dbgRes));
    assert.equal(f64FromHex(dbgRes.f64Bits), 204);
    assert.ok(Array.isArray(dbgRes.debugEvents) && dbgRes.debugEvents.length > 0, `expected debugEvents in ${JSON.stringify(dbgRes)}`);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Live TS End-to-End Transactional Static-State Schema Migration (ModuleReloadTx: begin -> stage -> validate -> commit | rollback)', async () => {
  const v1 = `
let score: i32 = 10;
export function addScore(d: i32): i32 {
  score = score + d;
  return score;
}
`;
  const v2AddedGlobal = `
let score: i32 = 10;
let multiplier: i32 = 3;
export function addScore(d: i32): i32 {
  score = score + d * multiplier;
  return score;
}
`;
  const v3Epoch2BodyEdit = `
let score: i32 = 10;
let multiplier: i32 = 3;
export function addScore(d: i32): i32 {
  score = score + d * multiplier + 1;
  return score;
}
`;

  const workDir = path.join(resolveTempDir('r09-live-migrate-tx'), `tx_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    const ready = await session.start(v1);
    assert.equal(ready.status, 'ready');
    assert.equal(ready.staticEpoch, 1);

    // Build up live pre-tx state: 10 + 5 + 7 = 22
    assert.equal((await session.call('addScore', ['5'])).i32, 15);
    assert.equal((await session.call('addScore', ['7'])).i32, 22);

    // 1. Function-level patch MUST reject adding global `multiplier` with DataMigrationForbidden!
    const fnRej = await session.applySourceUpdate(v2AddedGlobal, { tier: 'bytecode' });
    assert.equal(fnRej.status, 'rejected');
    assert.equal(fnRej.rejected[0].code, 'r09-static-schema-mismatch');
    assert.equal(fnRej.rejected[0].runtimeResponse.reason, 'DataMigrationForbidden');

    // 2. Invalid migration (`failTransform: true`) MUST auto-rollback cleanly preserving epoch=1 & score=22!
    const failTx = await session.applyModuleReloadTx(v2AddedGlobal, { failTransform: true });
    assert.equal(failTx.status, 'rolled_back', JSON.stringify(failTx));
    assert.equal(failTx.staticEpoch, 1);
    assert.equal((await session.call('addScore', ['3'])).i32, 25);

    // 3. Invalid slot mapping (`fromSlot: 99`) MUST auto-rollback cleanly preserving epoch=1 & score=25!
    const badSlotTx = await session.applyModuleReloadTx(v2AddedGlobal, {
      preserveSlots: [{ fromSlot: 99, toSlot: 0 }],
    });
    assert.equal(badSlotTx.status, 'rolled_back', JSON.stringify(badSlotTx));
    assert.equal(badSlotTx.staticEpoch, 1);

    // 4. Valid stage followed by explicit rollback (`migrate_rollback`) preserves epoch=1 & score=25!
    const rbTx = await session.applyModuleReloadTx(v2AddedGlobal, { forceRollbackAfterStage: true });
    assert.equal(rbTx.status, 'rolled_back', JSON.stringify(rbTx));
    assert.equal(rbTx.phase, 'rollback');
    assert.equal(rbTx.staticEpoch, 1);
    assert.equal((await session.call('addScore', ['5'])).i32, 30);

    // 5. Valid `ModuleReloadTx` commit migrates epoch 1 -> 2, preserving live `score === 30` and initializing `multiplier === 3`!
    const commitTx = await session.applyModuleReloadTx(v2AddedGlobal, {
      validate: (plan) => {
        assert.equal(plan.fromEpoch, 1);
        assert.equal(plan.toEpoch, 2);
        assert.deepEqual(plan.globalsDiff.preserved.map((g) => g.name), ['score']);
        assert.deepEqual(plan.globalsDiff.added.map((g) => g.name), ['multiplier']);
        return true;
      },
    });
    assert.equal(commitTx.status, 'committed', JSON.stringify(commitTx));
    assert.equal(commitTx.staticEpoch, 2);
    assert.ok(commitTx.reloadEnvelope?.bytes?.length > 0);

    // Post-commit execution: preserved `score` (30) + 4 * `multiplier` (3) = 42!
    const rAfterCommit = await session.call('addScore', ['4']);
    assert.equal(rAfterCommit.ok, true, JSON.stringify(rAfterCommit));
    assert.equal(rAfterCommit.i32, 42);
    assert.equal(rAfterCommit.staticEpoch, 2);

    // 6. Subsequent function-level hot-reload on epoch 2 validates against NEW staticSchemaHash and preserves live state!
    const pEpoch2 = await session.applySourceUpdate(v3Epoch2BodyEdit, { tier: 'bytecode' });
    assert.equal(pEpoch2.status, 'patched', JSON.stringify(pEpoch2));
    // 42 + 2 * 3 + 1 = 49!
    assert.equal((await session.call('addScore', ['2'])).i32, 49);

    const st = await session.status();
    assert.equal(st.staticEpoch, 2);
    assert.equal(st.txActive, false);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Live TS Hot Reload: stop() mid-background native compile tears down worker process, watcher & timers with zero hanging handles', async () => {
  const v1 = `
export function calc(x: f64): f64 { return x + 1; }
`;
  const v2 = `
export function calc(x: f64): f64 { return x * 7; }
`;
  const workDir = path.join(resolveTempDir('r09-live-stop-mid'), `stop_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir });
  try {
    await session.start(v1);
    const r = await session.applySourceUpdate(v2, { tier: 'three_phase', waitForNative: false });
    assert.equal(r.status, 'patched');
    assert.equal(r.phase1Bytecode[0].tier, 'patch_bytecode');
    // Immediately stop while background native compile is in flight!
    await session.stop();
    assert.equal(session.proc, null);
    assert.equal(session.compilerService.activeChildren.size, 0);
    assert.equal(session._activeTimers.size, 0);
    assert.equal(session._bgAbortControllers.size, 0);
    // Verify background promise resolves cleanly with status 'aborted' (zero unhandled rejections!)
    const bgOutcome = await r.backgroundNativePromise;
    assert.equal(bgOutcome.status, 'aborted');
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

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
