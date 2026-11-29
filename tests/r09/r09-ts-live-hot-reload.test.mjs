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
import { TsLiveHotReloadSession } from '../../tooling/compiler-service/ts-live-hot-reload.mjs';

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

    const r4 = await session.call('step', ['f64:10']);
    assert.equal(r4.ok, true);
    assert.equal(f64FromHex(r4.f64Bits), 104); // v3 (100) + persistent tickCount (4)

    // 5. Instant zero-restart rollback of `compute` from v3 native -> v2 bytecode!
    const rb = await session.rollback('compute');
    assert.equal(rb.ok, true);
    assert.equal(rb.codeVersion, 2);
    assert.equal(rb.tier, 'patch_bytecode');

    const r5 = await session.call('step', ['f64:10']);
    assert.equal(r5.ok, true);
    assert.equal(f64FromHex(r5.f64Bits), 40); // v2 (35) + persistent tickCount (5)

    const st = await session.status();
    assert.equal(st.ok, true);
    assert.equal(st.patches, 4);
    assert.ok(st.rejections >= 1);
    assert.equal(st.rollbacks, 1);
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
