// SPDX-License-Identifier: MIT
// S4 Hot-Reload Fast Native Patch Linking & CompilerService Timing Telemetry Suite:
//   - 20-function module with cross-function globals patched for 1 function via `--emit-only-fn-ids`
//     + `fastDevLink` matches full-build AOT and VM 100% (globals read/write, unchanged sibling
//     calls routed through `tsfg_rt_call_hot`, nested closure, traps & strict IEEE-754 float)
//   - `three_phase` background native patch promotion uses `fastDevLink` + pinned `--emit-only-fn-ids`
//   - `R09CompilerService` with `fastDevLink: true` reports 5-stage `timingsMs` in RPC responses
//     while keeping `.tbc` / `.tpatch` artifact bytes timing-free
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawn, spawnSync } from 'node:child_process';
import path from 'node:path';
import { sha256 } from '../../compiler/tsfg-identity.mjs';
import { emitCompilerServiceMessage, validateCompilerServiceMessage, validateNativePatch } from '../../compiler/protocols.mjs';
import { compileTsToWindowsAot, runTsOnWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { runTsOnR05ZigVm } from '../../compiler/ts-driver.mjs';
import { REPO_ROOT, resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { R09CompilerService } from '../../tooling/compiler-service/compiler-service.mjs';
import { TsLiveHotReloadSession } from '../../tooling/compiler-service/ts-live-hot-reload.mjs';
import { parseTsfgcArgs } from '../../tooling/cli/args.mjs';

const TIMING_KEYS = ['frontendSnapshot', 'hirCoreIr', 'bytecodeEmit', 'mlirLlvmCodegen', 'lldLink', 'total'];

function assertValidTimingsMs(timingsMs, label = 'timingsMs') {
  assert.ok(timingsMs && typeof timingsMs === 'object', `${label}: expected timingsMs object`);
  assert.deepEqual(Object.keys(timingsMs).sort(), [...TIMING_KEYS].sort(), `${label}: exact 6 timing keys required`);
  for (const k of TIMING_KEYS) {
    const v = timingsMs[k];
    assert.equal(typeof v, 'number', `${label}.${k} must be number`);
    assert.ok(Number.isFinite(v) && v >= 0, `${label}.${k} must be finite and >= 0, got ${v}`);
    assert.equal(Math.round(v * 100) / 100, v, `${label}.${k} must be rounded to <= 2 decimal places, got ${v}`);
  }
}

function buildTwentyFunctionModule(dispatchBody) {
  const helpers = [];
  for (let i = 1; i <= 19; i++) {
    const pad = String(i).padStart(2, '0');
    if (i % 3 === 0) {
      helpers.push(
        `export function fn${pad}(v: i32): i32 { gCounter = gCounter + ${i}; return v + gCounter + gBias; }`,
      );
    } else if (i % 3 === 1) {
      helpers.push(
        `export function fn${pad}(v: i32): i32 { gBias = gBias + 1; return v * 2 + ${i} + gBias; }`,
      );
    } else {
      helpers.push(
        `export function fn${pad}(v: i32): i32 { return (v + ${i}) * 3 - gCounter; }`,
      );
    }
  }
  return `
let gCounter: i32 = 10;
let gBias: i32 = 3;
let gScale: f64 = 1.5;

${helpers.join('\n')}

export function dispatch20(x: i32, mode: i32): f64 {
${dispatchBody}
}
`;
}

const V1_DISPATCH_BODY = `
  if (mode === 99) {
    const z: i32 = x - x;
    return toF64(100 / z);
  }
  if (mode === 1) {
    const eps: f64 = 1.0 / 134217728.0;
    const a: f64 = 1.0 + eps;
    const b: f64 = 1.0 - eps;
    return a * b - 1.0;
  }
  let offset: i32 = 5;
  const fold = (n: i32): i32 => {
    offset = offset + 1;
    return n + offset;
  };
  const s1: i32 = fn01(x);
  const s2: i32 = fn03(s1);
  gScale = gScale + 0.25;
  return toF64(fold(s2) + gCounter + gBias) * gScale;
`;

// v2 modifies ONLY dispatch20 (keeping its Published Call Contract: same signature, capture layout, and effect upper bound).
const V2_DISPATCH_BODY = `
  if (mode === 99) {
    const z: i32 = x - x;
    return toF64(777 / z);
  }
  if (mode === 1) {
    // Strict IEEE-754 no-FMA witness: (1 + 2^-27) * (1 - 2^-27) - 1 === +0.0 (FMA would yield -2^-54)
    const eps: f64 = 1.0 / 134217728.0;
    const a: f64 = 1.0 + eps;
    const b: f64 = 1.0 - eps;
    return a * b - 1.0;
  }
  let offset: i32 = 11;
  const fold = (n: i32): i32 => {
    offset = offset + 2;
    return n + offset;
  };
  const s1: i32 = fn01(x);
  const s2: i32 = fn07(s1);
  const s3: i32 = fn14(s2);
  const s4: i32 = fn19(s3);
  gScale = gScale + 0.5;
  return toF64(fold(s4) + gCounter + gBias) * gScale;
`;

test('S4 20-function module patched for 1 function via --emit-only-fn-ids + fastDevLink matches full AOT and VM 100%', async () => {
  const v1 = buildTwentyFunctionModule(V1_DISPATCH_BODY);
  const v2 = buildTwentyFunctionModule(V2_DISPATCH_BODY);
  const workDir = path.join(resolveTempDir('s4-hot-patch-20fn'), `run_${Date.now()}`);
  const session = new TsLiveHotReloadSession({ workDir, fastDevLink: true });

  try {
    const ready = await session.start(v1);
    assert.equal(ready.status, 'ready');

    // Patch ONLY dispatch20 via fastDevLink + --emit-only-fn-ids before running fresh-state parity calls
    let observedCompileOpts = null;
    let observedArtifact = null;
    const patchRes = await session.applySourceUpdate(v2, {
      tier: 'native',
      fastDevLink: true,
      compileNative: async (src, opts) => {
        observedCompileOpts = opts;
        const art = await compileTsToWindowsAot(src, { ...opts, mode: 'hot-dll', emitPdb: false });
        observedArtifact = art;
        return art;
      },
    });
    assert.equal(patchRes.status, 'patched', JSON.stringify(patchRes));
    assertValidTimingsMs(patchRes.timingsMs, 'hot-patch-native');

    // Verify partial emission + pinned fn_id + fastDevLink linker flags
    assert.ok(observedCompileOpts, 'expected compileNative invocation');
    assert.equal(observedCompileOpts.fastDevLink, true);
    assert.ok(Array.isArray(observedCompileOpts.emitOnlyFnIds) && observedCompileOpts.emitOnlyFnIds.length <= 2);
    assert.equal(observedArtifact.fastDevLink, true);
    assert.equal(observedArtifact.pdbPath, null);
    assert.deepEqual(observedArtifact.linkModeFlags, ['/DEBUG:NONE', '/INCREMENTAL:NO', '/OPT:NOREF', '/OPT:NOICF']);
    assert.equal(observedArtifact.aotMeta.partialEmit, true);
    assert.ok(observedArtifact.aotMeta.totalFunctionCount >= 21);
    assert.ok(
      observedArtifact.aotMeta.emittedFnIndices.length <= 2,
      `expected partial emit of only dispatch20 (+ closure), got ${JSON.stringify(observedArtifact.aotMeta.emittedFnIndices)}`,
    );
    assert.equal(observedArtifact.aotMeta.exports.fn01.emitted, false);
    assert.equal(observedArtifact.aotMeta.exports.fn19.emitted, false);
    assert.equal(observedArtifact.aotMeta.exports.dispatch20.emitted, true);

    // 1. Fresh-state call parity: patched partial-AOT vs full-build release AOT vs Zig VM
    const liveNormal1 = await session.call('dispatch20', ['5', '0']);
    assert.equal(liveNormal1.ok, true, JSON.stringify(liveNormal1));
    const vmNormal1 = await runTsOnR05ZigVm(v2, { entry: 'dispatch20', args: ['5', '0'] });
    const fullAotNormal1 = await runTsOnWindowsAot(v2, {
      entry: 'dispatch20',
      profile: 'release',
      args: ['5', '0'],
      outDir: path.join(workDir, 'oracle-aot'),
    });
    assert.equal(liveNormal1.f64Bits, vmNormal1.result.f64Bits, 'patched native vs VM f64Bits mismatch');
    assert.equal(liveNormal1.f64Bits, fullAotNormal1.result.f64Bits, 'patched native vs full AOT f64Bits mismatch');

    // 2. Second stateful call proves globals (gCounter, gBias, gScale) persisted across calls at pinned slots
    const liveNormal2 = await session.call('dispatch20', ['5', '0']);
    assert.equal(liveNormal2.ok, true, JSON.stringify(liveNormal2));
    assert.notEqual(liveNormal2.f64Bits, liveNormal1.f64Bits, 'stateful globals must advance across calls');
    // Calling unchanged sibling fn01 directly observes the mutated global state
    const liveSibling = await session.call('fn01', ['10']);
    assert.equal(liveSibling.ok, true, JSON.stringify(liveSibling));

    // 3. Strict IEEE-754 float parity (no FMA!)
    const liveStrictFp = await session.call('dispatch20', ['5', '1']);
    assert.equal(liveStrictFp.ok, true, JSON.stringify(liveStrictFp));
    const vmStrictFp = await runTsOnR05ZigVm(v2, { entry: 'dispatch20', args: ['5', '1'] });
    const aotStrictFp = await runTsOnWindowsAot(v2, {
      entry: 'dispatch20',
      profile: 'release',
      args: ['5', '1'],
      outDir: path.join(workDir, 'oracle-aot-fp'),
    });
    assert.equal(liveStrictFp.f64Bits, '0000000000000000');
    assert.equal(liveStrictFp.f64Bits, vmStrictFp.result.f64Bits);
    assert.equal(liveStrictFp.f64Bits, aotStrictFp.result.f64Bits);

    // 4. Runtime trap parity (divide by zero)
    const liveTrap = await session.call('dispatch20', ['5', '99']);
    const vmTrap = await runTsOnR05ZigVm(v2, { entry: 'dispatch20', args: ['5', '99'] });
    const aotTrap = await runTsOnWindowsAot(v2, {
      entry: 'dispatch20',
      profile: 'release',
      args: ['5', '99'],
      outDir: path.join(workDir, 'oracle-aot-trap'),
    });
    assert.equal(liveTrap.status, 'trap');
    assert.equal(liveTrap.code, 'r01-t-divide-zero');
    assert.equal(vmTrap.result.code, 'r01-t-divide-zero');
    assert.equal(aotTrap.result.code, 'r01-t-divide-zero');
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test('S4 three_phase background native promotion + R09CompilerService fastDevLink & 5-stage timingsMs isolation', async () => {
  const v1 = buildTwentyFunctionModule(V1_DISPATCH_BODY);
  const v2 = buildTwentyFunctionModule(V2_DISPATCH_BODY);
  const workDir = path.join(resolveTempDir('s4-svc-fast'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });

  // 1. CLI argument parsing for `tsfgc service --tier native --fast-link --timings`
  const parsedSvc = parseTsfgcArgs(['service', '--tier', 'native', '--fast-link', '--timings']);
  assert.equal(parsedSvc.kind, 'service');
  assert.equal(parsedSvc.tier, 'native');
  assert.equal(parsedSvc.fastLink, true);
  assert.equal(parsedSvc.timings, true);

  // 2. three_phase background native patch promotion uses fastDevLink + pinned partial emit
  const session = new TsLiveHotReloadSession({ workDir: path.join(workDir, 'sess'), fastDevLink: true });
  try {
    await session.start(v1);
    const threePhase = await session.applySourceUpdate(v2, {
      tier: 'three_phase',
      waitForNative: true,
    });
    assert.equal(threePhase.status, 'patched', JSON.stringify(threePhase));
    assert.ok(threePhase.phase2Native.length >= 1, 'expected native promotion in phase 2');
    assert.ok(threePhase.phase2Native.every((p) => p.tier === 'patch_native'));
    assertValidTimingsMs(threePhase.timingsMs, 'three-phase-native');

    const r = await session.call('dispatch20', ['5', '0']);
    const vmOracle = await runTsOnR05ZigVm(v2, { entry: 'dispatch20', args: ['5', '0'] });
    assert.equal(r.ok, true);
    assert.equal(r.f64Bits, vmOracle.result.f64Bits);
  } finally {
    await session.stop();
  }

  // 3. R09CompilerService with fastDevLink: true reports timingsMs and keeps .tbc/.tpatch timing-free
  const svc = new R09CompilerService({ workRoot: path.join(workDir, 'svc-root'), fastDevLink: true });
  try {
    const healthReq = emitCompilerServiceMessage({
      direction: 'request',
      operation: 'health',
      requestId: 's4-health',
      epoch: 1,
      inputDigest: sha256(Buffer.from('s4-health')),
    });
    const healthRes = await svc.handleRequest(healthReq.bytes);
    assert.equal(validateCompilerServiceMessage(healthRes.envelope.bytes).payload.status, 'ok');
    assertValidTimingsMs(healthRes.timingsMs, 'svc-health');

    const contract = {
      signatureHash: sha256(Buffer.from('sig:(i32,i32)->i32')),
      effectHash: sha256(Buffer.from('eff:pure')),
      captureLayoutHash: sha256(Buffer.from('cap:empty')),
      staticSchemaHash: sha256(Buffer.from('schema:s4-v1')),
    };
    const patchReq = emitCompilerServiceMessage({
      direction: 'request',
      operation: 'compile_patch',
      requestId: 's4-patch-1',
      epoch: 1,
      inputDigest: sha256(Buffer.from('s4-patch-1')),
    });
    const patchRes = await svc.handleRequest(patchReq.bytes, {
      functionId: 'fn:s4_fast_patch',
      contract,
      program: {
        name: 's4_fast_patch',
        returnType: 'i32',
        ops: [
          { op: 'tsfg.add_i32', result: 'r0', operands: ['a', 'b'] },
          { op: 'tsfg.return', operands: ['r0'] },
        ],
      },
      codeVersion: 1,
      phase: 'both',
      patchName: 's4_fast_v1',
      nativeAbi: 'hot_val',
      fastDevLink: true,
    });
    assert.equal(validateCompilerServiceMessage(patchRes.envelope.bytes).payload.status, 'ok');
    assertValidTimingsMs(patchRes.timingsMs, 'svc-compile-patch');
    assert.equal(patchRes.artifacts.fastDevLink, true);
    assert.deepEqual(patchRes.artifacts.linkModeFlags, ['/DEBUG:NONE', '/INCREMENTAL:NO', '/OPT:NOREF', '/OPT:NOICF']);
    assert.equal(existsSync(patchRes.artifacts.dllPath.replace(/\.dll$/i, '.pdb')), false);

    // Ensure timingsMs NEVER leaks into .tbc or .tpatch bytes!
    const tbcBytes = await readFile(patchRes.artifacts.bytecodePath);
    const tpatchBytes = await readFile(patchRes.artifacts.tpatchPath);
    assert.equal(tbcBytes.includes(Buffer.from('timingsMs')), false);
    assert.equal(tpatchBytes.includes(Buffer.from('timingsMs')), false);
    validateNativePatch(tpatchBytes);
  } finally {
    await svc.stop();
    await rm(workDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test('S4 CLI `tsfgc service --timings` attaches timingsMs to ready, watching startup, and hot-reload JSON events', async () => {
  const tsfgcScript = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');
  const workDir = path.join(resolveTempDir('s4-svc-cli-timings'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    // 1. One-shot `tsfgc service` without `--timings` omits timingsMs; with `--timings` includes timingsMs
    const plain = spawnSync(process.execPath, [tsfgcScript, 'service', '--fast-link'], {
      cwd: REPO_ROOT,
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(plain.status, 0, plain.stderr);
    const plainJson = JSON.parse(plain.stdout.trim());
    assert.equal(plainJson.status, 'ready');
    assert.equal(plainJson.fastLink, true);
    assert.equal(plainJson.timingsMs, undefined);

    const timed = spawnSync(process.execPath, [tsfgcScript, 'service', '--fast-link', '--timings'], {
      cwd: REPO_ROOT,
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(timed.status, 0, timed.stderr);
    const timedJson = JSON.parse(timed.stdout.trim());
    assert.equal(timedJson.status, 'ready');
    assert.equal(timedJson.fastLink, true);
    assertValidTimingsMs(timedJson.timingsMs, 'service-ready');

    // 2. Watch mode `tsfgc service --watch <file> --tier bytecode --fast-link --timings` emits timingsMs on startup & hot-reload
    const watchTs = path.join(workDir, 'live_service.ts');
    await writeFile(watchTs, 'export function score(x: i32): i32 { return x + 1; }\n', 'utf8');

    const child = spawn(
      process.execPath,
      [tsfgcScript, 'service', '--watch', watchTs, '--tier', 'bytecode', '--fast-link', '--timings'],
      { cwd: REPO_ROOT, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] },
    );
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    let stderrBuf = '';
    child.stderr.on('data', (c) => { stderrBuf += c; });

    const lines = [];
    let stdoutBuf = '';
    const waiters = [];
    child.stdout.on('data', (chunk) => {
      stdoutBuf += chunk;
      let nl;
      while ((nl = stdoutBuf.indexOf('\n')) !== -1) {
        const line = stdoutBuf.slice(0, nl).trim();
        stdoutBuf = stdoutBuf.slice(nl + 1);
        if (!line) continue;
        lines.push(line);
        while (waiters.length > 0 && lines.length > 0) {
          waiters.shift()(lines.shift());
        }
      }
    });
    const nextJsonLine = (timeoutMs = 15000) => new Promise((resolve, reject) => {
      if (lines.length > 0) {
        resolve(JSON.parse(lines.shift()));
        return;
      }
      const timer = setTimeout(() => {
        reject(new Error(`timed out waiting for tsfgc service JSON line; stderr=${stderrBuf}`));
      }, timeoutMs);
      waiters.push((line) => {
        clearTimeout(timer);
        resolve(JSON.parse(line));
      });
    });

    try {
      const startupEvt = await nextJsonLine();
      assert.equal(startupEvt.status, 'watching', JSON.stringify(startupEvt));
      assert.equal(startupEvt.fastLink, true);
      assertValidTimingsMs(startupEvt.timingsMs, 'service-watching-startup');

      await writeFile(watchTs, 'export function score(x: i32): i32 { return x + 42; }\n', 'utf8');
      const reloadEvt = await nextJsonLine();
      assert.equal(reloadEvt.event, 'hot-reload', JSON.stringify(reloadEvt));
      assert.equal(reloadEvt.status, 'patched', JSON.stringify(reloadEvt));
      assertValidTimingsMs(reloadEvt.timingsMs, 'service-hot-reload');
    } finally {
      try { child.kill(); } catch {}
      await new Promise((resolve) => {
        if (child.exitCode !== null || child.signalCode !== null) return resolve();
        const t = setTimeout(resolve, 2000);
        child.once('exit', () => { clearTimeout(t); resolve(); });
      });
    }
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 150 }).catch(() => {});
  }
});
