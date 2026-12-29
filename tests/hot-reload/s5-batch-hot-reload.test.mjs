// SPDX-License-Identifier: MIT
// Phase 3 S5 E2E Integration Test Suite:
//   1. `include/tsfg_runtime.h` C11/C++20 syntax & S5 batch hot-reload symbol contract check
//   2. `tsfg-runtime --serve` atomic `patch_batch_stage` + `commit_pending_hot_reload` +
//      `discard_pending_hot_reload`:
//        - 12 functions patched from ONE `.tbc` -> `bcVerifies === 1` (single verification!)
//        - All 12 calls BEFORE `commit_pending_hot_reload` observe 100% v1 (zero mid-frame tear)
//        - `commit_pending_hot_reload` flips all 12 atomically in ONE epoch -> 100% v2
//        - 12th-function contract mismatch rejects ENTIRE batch all-or-nothing (0 live changes)
//   3. Multi-file directory-tree `tsfgc watch --debounce-ms 80` coalesces rapid edits across
//      imported modules into ONE atomic batch hot-reload event (`verifiedModules === 1`).
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { spawn } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { REPO_ROOT, resolveCoreIrExe, resolveFrontendExe, resolveRuntimeExe, resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { compileTsSourceToR05Bytecode } from '../../compiler/ts-driver.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const CORE_IR_LIB_NAME = IS_WIN ? 'tsfg_core_ir.dll' : 'libtsfg_core_ir.so';

function resolveExisting(candidates) {
  for (const c of candidates) {
    if (c && existsSync(c)) return c;
  }
  return null;
}

function resolveBinDir() {
  const candidates = [
    process.env.TSFG_TEST_BIN_DIR,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin') : null,
    process.env.TSFG_LINUX_BUILD_DIR,
    process.env.TSFG_BUILD_ROOT ? path.join(process.env.TSFG_BUILD_ROOT, IS_WIN ? 'runtime' : 'linux-x64') : null,
    !IS_WIN ? path.join(os.homedir(), '.local', 'tsfg-build', 'linux-x64') : null,
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin'),
    path.join(REPO_ROOT, 'runtime', 'zig-out', 'bin'),
    path.join(REPO_ROOT, 'dist', IS_WIN ? 'windows-sdk' : 'linux-sdk', 'bin'),
  ].filter(Boolean);
  for (const dir of candidates) {
    if (existsSync(path.join(dir, `tsfg-runtime${EXE_EXT}`))) return dir;
  }
  return null;
}

function resolveToolEnv() {
  const binDir = resolveBinDir();
  const runtimeExe = resolveExisting([
    process.env.TSFG_RUNTIME_EXE,
    binDir ? path.join(binDir, `tsfg-runtime${EXE_EXT}`) : null,
    (() => { try { return resolveRuntimeExe(); } catch { return null; } })(),
  ]);
  const tsfgcExe = resolveExisting([
    process.env.TSFGC_EXE,
    binDir ? path.join(binDir, `tsfgc${EXE_EXT}`) : null,
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin', `tsfgc${EXE_EXT}`),
  ]);
  const frontendExe = resolveExisting([
    process.env.TSFG_FRONTEND_EXE,
    binDir ? path.join(binDir, `tsfg-frontend${EXE_EXT}`) : null,
    (() => { try { return resolveFrontendExe(); } catch { return null; } })(),
  ]);
  const coreIrExe = resolveExisting([
    process.env.TSFG_CORE_IR_EXE,
    binDir ? path.join(binDir, `tsfg-core-ir${EXE_EXT}`) : null,
    (() => { try { return resolveCoreIrExe(); } catch { return null; } })(),
  ]);
  const coreIrLib = resolveExisting([
    process.env.TSFG_CORE_IR_LIB,
    process.env.TSFG_CORE_IR_DLL,
    binDir ? path.join(binDir, CORE_IR_LIB_NAME) : null,
  ]);
  const env = { ...process.env };
  if (runtimeExe) env.TSFG_RUNTIME_EXE = runtimeExe;
  if (frontendExe) env.TSFG_FRONTEND_EXE = frontendExe;
  if (coreIrExe) env.TSFG_CORE_IR_EXE = coreIrExe;
  if (coreIrLib) env.TSFG_CORE_IR_LIB = coreIrLib;
  return { binDir, runtimeExe, tsfgcExe, frontendExe, coreIrExe, coreIrLib, env };
}

function buildTwelveFnModule(offset) {
  const fns = [];
  for (let i = 0; i < 12; i++) {
    fns.push(`export function fn${i}(x: i32): i32 { return x + ${offset + i}; }`);
  }
  return `${fns.join('\n')}\n`;
}

function createServeClient(runtimeExe, args, env = process.env) {
  const child = spawn(runtimeExe, args, { stdio: ['pipe', 'pipe', 'pipe'], env });
  const pending = [];
  let buf = '';
  let stderrBuf = '';

  child.stdout.setEncoding('utf8');
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', (d) => {
    stderrBuf += d;
  });
  child.stdout.on('data', (chunk) => {
    buf += chunk;
    let nl = buf.indexOf('\n');
    while (nl !== -1) {
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (line.length > 0 && pending.length > 0) {
        const resolve = pending.shift();
        resolve(JSON.parse(line));
      }
      nl = buf.indexOf('\n');
    }
  });

  function nextLine(timeoutMs = 10000) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        reject(new Error(`Timed out waiting for runtime --serve response; stderr=${stderrBuf}`));
      }, timeoutMs);
      pending.push((obj) => {
        clearTimeout(timer);
        resolve(obj);
      });
    });
  }

  return {
    ready: nextLine(),
    async rpc(obj) {
      const p = nextLine();
      child.stdin.write(`${JSON.stringify(obj)}\n`);
      return p;
    },
    async stop() {
      try {
        await this.rpc({ op: 'shutdown' });
      } catch {}
      try {
        child.kill();
      } catch {}
    },
  };
}

test('S5 C-ABI header contract: all 4 batch hot-reload functions declared before TsfgHostApi', () => {
  const header = readFileSync(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), 'utf8');
  const beforeHostApi = header.split('typedef struct TsfgHostApi')[0];
  const required = [
    'tsfg_engine_has_pending_hot_reload',
    'tsfg_engine_stage_batch_reload',
    'tsfg_engine_commit_pending_hot_reload',
    'tsfg_engine_discard_pending_hot_reload',
  ];
  for (const sym of required) {
    assert.ok(beforeHostApi.includes(sym), `include/tsfg_runtime.h missing ${sym} before TsfgHostApi`);
  }
  for (const st of ['TsfgHotReloadFnEntry', 'TsfgHotReloadBatchDesc', 'TsfgHotReloadCommitStats']) {
    assert.ok(beforeHostApi.includes(`typedef struct ${st}`), `include/tsfg_runtime.h missing ${st}`);
  }
});

test('S5 E2E: tsfg-runtime --serve patch_batch_stage verifies ONCE, defers until commit_pending_hot_reload, and rejects 12th-fn conflict all-or-nothing', async (t) => {
  const tools = resolveToolEnv();
  if (!tools.runtimeExe || !tools.frontendExe || !tools.coreIrExe) {
    t.skip('tsfg-runtime / tsfg-frontend / tsfg-core-ir executables not built');
    return;
  }

  const workDir = path.join(resolveTempDir('tsfg-s5-batch-serve'), `run_${process.pid}_${Date.now()}`);
  await mkdir(workDir, { recursive: true });

  try {
    const compileOpts = { frontend: tools.frontendExe, core: tools.coreIrExe };
    const v1 = compileTsSourceToR05Bytecode(buildTwelveFnModule(100), compileOpts);
    const v2 = compileTsSourceToR05Bytecode(buildTwelveFnModule(2000), compileOpts);
    const v3 = compileTsSourceToR05Bytecode(buildTwelveFnModule(3000), compileOpts);

    const baseBcPath = path.join(workDir, 'base.tbc');
    const v2BcPath = path.join(workDir, 'v2.tbc');
    const v3BcPath = path.join(workDir, 'v3.tbc');
    const manifestPath = path.join(workDir, 'manifest.json');
    await writeFile(baseBcPath, v1.bytes);
    await writeFile(v2BcPath, v2.bytes);
    await writeFile(v3BcPath, v3.bytes);

    const manifest = v1.tmeta.functions.map((f, idx) => ({
      fnIdx: f.index ?? idx,
      hirId: f.id,
      name: f.name,
      kind: f.kind,
      exported: Boolean(f.exported),
      sigHash: f.signatureHash,
      effectHash: f.effectHash,
      captureLayoutHash: f.captureLayoutHash,
      staticSchemaHash: v1.tmeta.staticSchemaHash,
    }));
    await writeFile(manifestPath, JSON.stringify(manifest), 'utf8');

    const client = createServeClient(tools.runtimeExe, [
      '--serve',
      baseBcPath,
      '--static-schema',
      v1.tmeta.staticSchemaHash,
      '--functions-manifest',
      manifestPath,
    ], tools.env);

    try {
      const ready = await client.ready;
      assert.equal(ready.status, 'ready');
      const targetTriple = ready.target;

      const buildTargets = (snap, badLastSig = false) =>
        v1.tmeta.functions
          .filter((f) => f.exported && f.kind !== 'module_init')
          .map((baseFn, idx, arr) => {
            const pfn = snap.tmeta.functions.find((nf) => nf.name === baseFn.name);
            return {
              hirId: baseFn.id,
              fnIdx: baseFn.index,
              patchFnIdx: pfn.index,
              sigHash: badLastSig && idx === arr.length - 1
                ? 'sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff'
                : baseFn.signatureHash,
              effectHash: baseFn.effectHash,
              captureLayoutHash: baseFn.captureLayoutHash,
              staticSchemaHash: v1.tmeta.staticSchemaHash,
            };
          });

      // 1. 12th function signature mismatch -> ENTIRE batch rejected all-or-nothing!
      const badStage = await client.rpc({
        op: 'patch_batch_stage',
        txId: 1,
        bcPath: v2BcPath,
        abiHash: v1.tmeta.abiHash,
        staticSchemaHash: v1.tmeta.staticSchemaHash,
        targetTriple,
        codeVersion: 2,
        autoCommit: false,
        targets: buildTargets(v2, true),
      });
      assert.equal(badStage.ok, false);
      assert.equal(badStage.staged, false);
      assert.equal(badStage.appliedCount, 0);

      // Verify functions 0..11 are STILL untouched on v1!
      for (let i = 0; i < 12; i++) {
        const res = await client.rpc({ op: 'call', fn: `fn${i}`, args: ['5'] });
        assert.equal(res.ok, true);
        assert.equal(res.i32, 105 + i);
        assert.equal(res.codeVersion, 1);
      }

      // 2. Valid 12-function batch staged (autoCommit: false): MUST verify .tbc ONCE (`totalBcVerifies === 1`)!
      const goodStage = await client.rpc({
        op: 'patch_batch_stage',
        txId: 2,
        bcPath: v2BcPath,
        abiHash: v1.tmeta.abiHash,
        staticSchemaHash: v1.tmeta.staticSchemaHash,
        targetTriple,
        codeVersion: 2,
        autoCommit: false,
        targets: buildTargets(v2, false),
      });
      assert.equal(goodStage.ok, true, JSON.stringify(goodStage));
      assert.equal(goodStage.staged, true);
      assert.equal(goodStage.committed, false);
      assert.equal(goodStage.stagedCount, 12);
      assert.equal(goodStage.verifiedModules, 1);
      assert.equal(goodStage.totalBcVerifies, 1);

      // Mid-frame check BEFORE commit_pending_hot_reload: ALL 12 calls MUST still see v1!
      for (let i = 0; i < 12; i++) {
        const res = await client.rpc({ op: 'call', fn: `fn${i}`, args: ['5'] });
        assert.equal(res.i32, 105 + i);
        assert.equal(res.codeVersion, 1);
      }

      // 3. Frame-end quiescent commit flips ALL 12 functions simultaneously in ONE epoch!
      const commitRes = await client.rpc({ op: 'commit_pending_hot_reload' });
      assert.equal(commitRes.ok, true, JSON.stringify(commitRes));
      assert.equal(commitRes.committed, true);
      assert.equal(commitRes.appliedCount, 12);
      assert.equal(commitRes.epochAfter, commitRes.epochBefore + 1);

      for (let i = 0; i < 12; i++) {
        const res = await client.rpc({ op: 'call', fn: `fn${i}`, args: ['5'] });
        assert.equal(res.ok, true);
        assert.equal(res.i32, 2005 + i);
        assert.equal(res.codeVersion, 2);
      }

      // 4. Stage v3 then discard cleanly -> live runtime stays on v2!
      const stageV3 = await client.rpc({
        op: 'patch_batch_stage',
        txId: 3,
        bcPath: v3BcPath,
        abiHash: v1.tmeta.abiHash,
        staticSchemaHash: v1.tmeta.staticSchemaHash,
        targetTriple,
        codeVersion: 3,
        autoCommit: false,
        targets: buildTargets(v3, false),
      });
      assert.equal(stageV3.ok, true);
      const disc = await client.rpc({ op: 'discard_pending_hot_reload' });
      assert.equal(disc.ok, true);
      assert.equal(disc.discarded, true);

      const st = await client.rpc({ op: 'status' });
      assert.equal(st.hasPendingBatch, false);
      assert.equal(st.batchesCommitted, 1);
      const afterDisc = await client.rpc({ op: 'call', fn: 'fn0', args: ['5'] });
      assert.equal(afterDisc.i32, 2005);
    } finally {
      await client.stop();
    }
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test('S5 E2E: tsfgc watch debounces multi-file directory-tree edits into ONE atomic batch hot-reload', async (t) => {
  const tools = resolveToolEnv();
  if (!tools.tsfgcExe || !tools.runtimeExe || !tools.frontendExe || !tools.coreIrLib) {
    t.skip('tsfgc / tsfg-runtime / tsfg-frontend / libtsfg_core_ir not built');
    return;
  }

  const workDir = path.join(resolveTempDir('tsfg-s5-watch-debounce'), `run_${process.pid}_${Date.now()}`);
  const subDir = path.join(workDir, 'sub');
  await mkdir(subDir, { recursive: true });

  const mathPath = path.join(subDir, 'math.ts');
  const mainPath = path.join(workDir, 'main.ts');
  await writeFile(mathPath, 'export function addBias(x: i32): i32 {\n  return x + 10;\n}\n', 'utf8');
  await writeFile(
    mainPath,
    'import { addBias } from "./sub/math";\nexport function tick(x: i32): i32 {\n  return addBias(x) + 1;\n}\n',
    'utf8',
  );

  const child = spawn(tools.tsfgcExe, ['watch', mainPath, '--tier', 'bytecode', '--debounce-ms', '80'], {
    stdio: ['ignore', 'pipe', 'pipe'],
    env: tools.env,
  });
  const events = [];
  let outBuf = '';
  let errBuf = '';
  child.stdout.setEncoding('utf8');
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', (d) => { errBuf += d; });
  child.stdout.on('data', (d) => {
    outBuf += d;
    let nl = outBuf.indexOf('\n');
    while (nl !== -1) {
      const ln = outBuf.slice(0, nl).trim();
      outBuf = outBuf.slice(nl + 1);
      if (ln.startsWith('{')) {
        try { events.push(JSON.parse(ln)); } catch {}
      }
      nl = outBuf.indexOf('\n');
    }
  });

  async function waitFor(pred, label, timeoutMs = 15000) {
    const t0 = Date.now();
    while (Date.now() - t0 < timeoutMs) {
      if (pred()) return;
      await new Promise((r) => setTimeout(r, 30));
    }
    throw new Error(`Timed out waiting for ${label}; events=${JSON.stringify(events)} stderr=${errBuf}`);
  }

  try {
    await waitFor(() => events.some((e) => e.status === 'watching'), 'watching banner');
    const banner = events.find((e) => e.status === 'watching');
    assert.equal(banner.debounceMs, 80);
    assert.ok(banner.watchedFiles >= 2, `expected recursive tree discovery >= 2 files, got ${banner.watchedFiles}`);

    // Rapid burst: modify BOTH sub/math.ts AND main.ts within 15ms (< 80ms debounce window!)
    await writeFile(mathPath, 'export function addBias(x: i32): i32 {\n  return x + 50;\n}\n', 'utf8');
    await new Promise((r) => setTimeout(r, 15));
    await writeFile(
      mainPath,
      'import { addBias } from "./sub/math";\nexport function tick(x: i32): i32 {\n  return addBias(x) + 5;\n}\n',
      'utf8',
    );

    await waitFor(
      () => events.some((e) => e.event === 'hot-reload' && e.status === 'patched' && e.tier === 'patch_bytecode'),
      'coalesced batch hot-reload ack',
    );
    // Wait briefly to confirm only ONE coalesced batch fired (not 2 separate reloads!)
    await new Promise((r) => setTimeout(r, 250));
    const patchedEvs = events.filter((e) => e.event === 'hot-reload' && e.status === 'patched' && e.tier === 'patch_bytecode');
    assert.equal(patchedEvs.length, 1, `expected 1 coalesced batch reload, got ${JSON.stringify(patchedEvs)}`);
    assert.equal(patchedEvs[0].verifiedModules, 1);
    assert.ok(patchedEvs[0].appliedCount >= 1);
  } finally {
    try { child.kill(); } catch {}
    await rm(workDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});
