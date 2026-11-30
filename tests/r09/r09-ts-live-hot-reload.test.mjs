// SPDX-License-Identifier: MIT
// Real TypeScript Function-Level Live Hot-Reload E2E Suite:
//   - Persistent `tsfg-runtime --serve` process with stateful module globals
//   - Single-function AST diff on real `.ts` source
//   - Live Bytecode Tier patch (v1 -> v2) with f64 & string signatures
//   - Live Native Windows x64 AOT DLL Tier patch (v2 -> v3) with generic TypedVal + string ABI
//   - Fail-closed signature mismatch rejection without interrupting live execution
//   - Zero-restart live rollback (v3 native -> v2 bytecode) preserving globals
//   - Real `fs.watch` disk-save automatic hot reload
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { TsLiveHotReloadSession, extractTsModuleContracts } from '../../tooling/compiler-service/ts-live-hot-reload.mjs';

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

    // 4a. Fixed-width tsfg scalar types MUST remain distinct in canonical contracts (i32 !== f64 !== i64)!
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

    const r5 = await session.call('step', ['f64:10']);
    assert.equal(r5.ok, true);
    assert.equal(f64FromHex(r5.f64Bits), 40); // v2 (35) + persistent tickCount (5)

    // 6. Native DLL patch of stateful `step` itself synchronizes persistent VM globals (`tickCount`: 5 -> 6)!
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
    assert.ok(rbStep.reclaimed >= 1, `expected epoch reclamation of retired native DLL, got ${JSON.stringify(rbStep)}`);

    const r7 = await session.call('step', ['f64:10']);
    assert.equal(r7.ok, true, JSON.stringify(r7));
    assert.equal(f64FromHex(r7.f64Bits), 51); // v2 compute (35) + persisted tickCount (15 + 1 = 16) = 51!

    const st = await session.status();
    assert.equal(st.ok, true);
    assert.equal(st.patches, 5);
    assert.ok(st.rejections >= 2);
    assert.equal(st.rollbacks, 2);
    assert.ok(st.reclaimed >= 1);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Live TS Hot Reload: fs.watch disk edit triggers automatic live function patch on running runtime', async () => {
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
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R09 Live TS Hot Reload: patched helper + nested closure execute v2 bodies & transitive effect widening is rejected fail-closed', async () => {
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
  assert.equal(objPropContract.functions.get('makeObj').effectKey, 'pure');
  assert.ok(objPropContract.functions.get('shadowThenMutate').effectKey.includes('writes-global:tickCount'));
  assert.ok(objPropContract.functions.get('viaCallback').directCalls.includes('cbHelper'));
  assert.ok(objPropContract.functions.get('viaCallback').effectKey.includes('writes-global:tickCount'));
  assert.ok(objPropContract.functions.get('viaShorthand').effectKey.includes('reads-global:tickCount'));
  assert.ok(objPropContract.functions.get('viaShorthand').directCalls.includes('cbHelper'));
  assert.ok(objPropContract.functions.get('viaShorthand').effectKey.includes('writes-global:tickCount'));

  // Default parameter initializers MUST participate in bodyHash & effect/directCall propagation!
  const defV1 = extractTsModuleContracts('let g: i32 = 0;\nfunction inc(): i32 { g = g + 1; return g; }\nexport function f(x: i32 = 1): i32 { return x; }\n');
  const defV2 = extractTsModuleContracts('let g: i32 = 0;\nfunction inc(): i32 { g = g + 1; return g; }\nexport function f(x: i32 = 2): i32 { return x; }\n');
  const defEff = extractTsModuleContracts('let g: i32 = 0;\nfunction inc(): i32 { g = g + 1; return g; }\nexport function f(x: i32 = inc()): i32 { return x; }\n');
  assert.notEqual(defV1.functions.get('f').bodyHash, defV2.functions.get('f').bodyHash);
  assert.equal(defV1.functions.get('f').effectKey, 'pure');
  assert.ok(defEff.functions.get('f').directCalls.includes('inc'));
  assert.ok(defEff.functions.get('f').effectKey.includes('writes-global:g'));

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

  const v2HelperAndClosure = `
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
  const scale: i32 = 2;
  const addOff = (v: i32): i32 => v * scale + offset;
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
  const scale: i32 = 2;
  const addOff = (v: i32): i32 => v * scale + offset;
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

    // v2: patched bytecode calls updated v2 helper (4*3=12) AND updated v2 2-capture closure (12*2+20=44)
    const p2 = await session.applySourceUpdate(v2HelperAndClosure, { tier: 'bytecode' });
    assert.equal(p2.status, 'patched', JSON.stringify(p2));
    const r2 = await session.call('compute', ['4']);
    assert.equal(r2.ok, true, JSON.stringify(r2));
    assert.equal(r2.i32, 44);

    // v3: ONLY unexported helper changed -> exported caller `compute` is automatically patched and sees v3 helper (4+5=9 -> 9*2+20=38)
    const p3 = await session.applySourceUpdate(v3HelperOnly, { tier: 'bytecode' });
    assert.equal(p3.status, 'patched', JSON.stringify(p3));
    const r3 = await session.call('compute', ['4']);
    assert.equal(r3.ok, true, JSON.stringify(r3));
    assert.equal(r3.i32, 38);

    // v4: helper mutates tickCount -> transitive effect widening on pure `compute` rejected fail-closed!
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
