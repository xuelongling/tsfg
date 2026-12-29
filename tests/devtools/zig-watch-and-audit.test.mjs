// SPDX-License-Identifier: MIT
// Live End-to-End Verification for Zig Master CLI (`tsfgc`):
//   1. `tsfgc watch --tier three_phase --fast-link --timings` against real
//      `tsfg-frontend --serve-native`, `libtsfg_core_ir`, and `tsfg-runtime --serve`
//      (Phase-1/2 incremental `patch_bytecode`, Phase-3 background `patch_native` + `cellMap`,
//      whitespace-only `unchanged`, contract rejections `r09-signature-mismatch`,
//      `r09-export-removed`, `r09-static-schema-mismatch`, `r03-effect-no-gc`, and recovery).
//   2. `tsfgc watch --tier bytecode --tmeta <file.tmeta> --tweak-file <params.json>`
//      coexistence regression (initial tweak -> `.ts` hot-reload -> post-reload tweak).
//   3. `tsfgc watch --tier native` direct native hot-patch.
//   4. `tsfgc audit --sdk <clean-zero-node-sdk>` (without `--skip-isa`, verifying 0 Node,
//      0 `.mjs`, 0 missing native bins, PE32+ isolation, and streaming `x86-64-v2` ISA audit)
//      and poisoned SDK rejection.
//   5. `tsfgc audit --binaries` across Windows PE32+ and Linux ELF64 runtime binaries
//      (streaming `llvm-objdump -d` `x86-64-v2` audit + GLIBC ceiling) and missing-binary rejection.
//   6. `tsfgc audit --repo <repo> --out-sbom <sbom.json>` (SPDX 2.3 SBOM + runtime isolation).
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { copyFile, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { spawn, spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { compileComponentSchemas, analyzeQueryConflictGraph, emitEcsTmeta } from '../../compiler/ecs-query-compiler.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '../..');
const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const SHARED_EXT = IS_WIN ? '.dll' : '.so';
const SHARED_PREFIX = IS_WIN ? '' : 'lib';

function firstExisting(candidates) {
  for (const c of candidates) {
    if (c && existsSync(c)) return c;
  }
  return null;
}

function resolveBuildRoot() {
  if (process.env.TSFG_BUILD_ROOT && existsSync(process.env.TSFG_BUILD_ROOT)) {
    return process.env.TSFG_BUILD_ROOT;
  }
  for (const rel of [
    ['..', '..', '..', 'tsfg-build'],
    ['..', '..', 'tsfg-build'],
    ['..', 'tsfg-build'],
  ]) {
    const cand = path.resolve(REPO_ROOT, ...rel);
    if (existsSync(cand)) return cand;
  }
  return null;
}

const BUILD_ROOT = resolveBuildRoot();

const TSFGC_EXE = firstExisting([
  process.env.TSFG_TSFGC_EXE,
  BUILD_ROOT && path.join(BUILD_ROOT, 'tsfgc', `tsfgc${EXE_EXT}`),
  path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin', `tsfgc${EXE_EXT}`),
  BUILD_ROOT && path.join(BUILD_ROOT, 'n7-tsfgc-test', `tsfgc${EXE_EXT}`),
  BUILD_ROOT && path.join(BUILD_ROOT, 'n6-n7-zig-cli-out', `tsfgc${EXE_EXT}`),
]);

const FRONTEND_EXE = firstExisting([
  process.env.TSFG_FRONTEND_EXE,
  BUILD_ROOT && path.join(BUILD_ROOT, 'frontend', `tsfg-frontend${EXE_EXT}`),
]);

const CORE_IR_LIB = firstExisting([
  process.env.TSFG_CORE_IR_LIB,
  BUILD_ROOT && path.join(BUILD_ROOT, 'n4-n5-core-ir-test', 'bin', `${SHARED_PREFIX}tsfg_core_ir${SHARED_EXT}`),
  BUILD_ROOT && path.join(BUILD_ROOT, 'mlir-sdk', 'bin', `${SHARED_PREFIX}tsfg_core_ir${SHARED_EXT}`),
]);

const RUNTIME_EXE = firstExisting([
  process.env.TSFG_RUNTIME_EXE,
  BUILD_ROOT && path.join(BUILD_ROOT, 'runtime', `tsfg-runtime${EXE_EXT}`),
]);

const VM_EXE = firstExisting([
  process.env.TSFG_VM_EXE,
  BUILD_ROOT && path.join(BUILD_ROOT, 'runtime', `tsfg-vm${EXE_EXT}`),
]);

const RUNTIME_SHARED = firstExisting([
  BUILD_ROOT && path.join(BUILD_ROOT, 'runtime', `${SHARED_PREFIX}tsfg_runtime${SHARED_EXT}`),
]);

const RUNTIME_STATIC_LIB = firstExisting([
  process.env.TSFG_RUNTIME_LIB,
  BUILD_ROOT && path.join(BUILD_ROOT, 'runtime', IS_WIN ? 'tsfg_runtime.lib' : 'libtsfg_runtime.a'),
]);

const LINUX_BINS = BUILD_ROOT
  ? [
      path.join(BUILD_ROOT, 'linux-x64', 'tsfg-runtime'),
      path.join(BUILD_ROOT, 'linux-x64', 'tsfg-vm'),
      path.join(BUILD_ROOT, 'linux-x64', 'libtsfg_runtime.so'),
    ].filter((p) => existsSync(p))
  : [];

function resolveLockedClosureDir() {
  if (process.env.TSFG_LOCKED_LLVM && existsSync(process.env.TSFG_LOCKED_LLVM)) {
    return path.resolve(process.env.TSFG_LOCKED_LLVM, '..', '..');
  }
  const cacheCandidates = [
    process.env.TSFG_CACHE_DIR,
    process.env.TSFG_RUNTIME_CACHE,
    BUILD_ROOT && path.resolve(BUILD_ROOT, '..', 'tsfg-cache', 'win-cache'),
  ].filter(Boolean);
  for (const cacheDir of cacheCandidates) {
    const activeJson = path.join(cacheDir, 'active', 'windows-x86_64-msvc.json');
    if (existsSync(activeJson)) {
      try {
        const raw = JSON.parse(readFileSync(activeJson, 'utf8'));
        if (raw.closurePath && existsSync(raw.closurePath)) return raw.closurePath;
        if (raw.digest) {
          const hex = raw.digest.replace(/^sha256:/, '');
          const p = path.join(cacheDir, 'closures', 'sha256', hex, 'windows-x86_64-msvc');
          if (existsSync(p)) return p;
        }
      } catch {}
    }
    const closuresRoot = path.join(cacheDir, 'closures', 'sha256');
    if (existsSync(closuresRoot)) {
      for (const entry of readdirSync(closuresRoot)) {
        const cand = path.join(closuresRoot, entry, 'windows-x86_64-msvc');
        if (existsSync(path.join(cand, 'llvm', 'bin', `llvm-objdump${EXE_EXT}`))) {
          return cand;
        }
      }
    }
  }
  return null;
}

const CLOSURE_DIR = resolveLockedClosureDir();
const LOCKED_LLVM_BIN = process.env.TSFG_LOCKED_LLVM || (CLOSURE_DIR ? path.join(CLOSURE_DIR, 'llvm', 'bin') : undefined);
const LOCKED_ZIG_EXE = process.env.TSFG_LOCKED_ZIG || (CLOSURE_DIR ? path.join(CLOSURE_DIR, 'zig', `zig${EXE_EXT}`) : undefined);

function buildChildEnv() {
  const env = { ...process.env };
  if (FRONTEND_EXE) env.TSFG_FRONTEND_EXE = FRONTEND_EXE;
  if (CORE_IR_LIB) env.TSFG_CORE_IR_LIB = CORE_IR_LIB;
  if (RUNTIME_EXE) env.TSFG_RUNTIME_EXE = RUNTIME_EXE;
  if (RUNTIME_STATIC_LIB) env.TSFG_RUNTIME_LIB = RUNTIME_STATIC_LIB;
  if (BUILD_ROOT) env.TSFG_BUILD_ROOT = BUILD_ROOT;
  if (LOCKED_LLVM_BIN && existsSync(LOCKED_LLVM_BIN)) env.TSFG_LOCKED_LLVM = LOCKED_LLVM_BIN;
  if (LOCKED_ZIG_EXE && existsSync(LOCKED_ZIG_EXE)) env.TSFG_LOCKED_ZIG = LOCKED_ZIG_EXE;
  return env;
}

function spawnWatchSession(args, env) {
  const child = spawn(TSFGC_EXE, args, {
    cwd: REPO_ROOT,
    env,
    windowsHide: true,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  const events = [];
  const stderrLines = [];
  let outBuf = '';
  let errBuf = '';
  const waiters = [];

  const notify = () => {
    for (let i = waiters.length - 1; i >= 0; i--) {
      const w = waiters[i];
      if (w.pred()) {
        clearTimeout(w.timer);
        waiters.splice(i, 1);
        w.resolve();
      }
    }
  };

  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => {
    outBuf += chunk;
    let nl;
    while ((nl = outBuf.indexOf('\n')) !== -1) {
      const line = outBuf.slice(0, nl).trim();
      outBuf = outBuf.slice(nl + 1);
      if (!line) continue;
      try {
        events.push(JSON.parse(line));
      } catch {
        events.push({ _raw: line });
      }
      notify();
    }
  });

  child.stderr.setEncoding('utf8');
  child.stderr.on('data', (chunk) => {
    errBuf += chunk;
    let nl;
    while ((nl = errBuf.indexOf('\n')) !== -1) {
      const line = errBuf.slice(0, nl).trim();
      errBuf = errBuf.slice(nl + 1);
      if (line) stderrLines.push(line);
    }
  });

  const waitFor = (pred, label, timeoutMs = 20000) =>
    new Promise((resolve, reject) => {
      if (pred()) return resolve();
      const timer = setTimeout(() => {
        const idx = waiters.findIndex((w) => w.timer === timer);
        if (idx >= 0) waiters.splice(idx, 1);
        reject(
          new Error(
            `Timed out (${timeoutMs}ms) waiting for ${label}\nstdout events: ${JSON.stringify(events)}\nstderr: ${stderrLines.join('\n')}`,
          ),
        );
      }, timeoutMs);
      waiters.push({ pred, resolve, timer });
    });

  const stop = async () => {
    if (child.exitCode === null) {
      child.kill();
      await new Promise((r) => child.once('exit', r));
    }
  };

  return { child, events, stderrLines, waitFor, stop };
}

test('N7 live E2E: tsfgc watch --tier three_phase (patch_bytecode + bg patch_native + incremental diff + contract rejections)', async (t) => {
  if (!TSFGC_EXE || !FRONTEND_EXE || !CORE_IR_LIB || !RUNTIME_EXE) {
    t.skip('Required native binaries (tsfgc/frontend/core_ir/runtime) not present');
    return;
  }

  const workDir = await mkdtemp(path.join(os.tmpdir(), 'tsfg-n7-watch-3p-'));
  const tsPath = path.join(workDir, 'app.ts');
  const baseSrc = [
    'let counter: i32 = 10;',
    'export function helper(a: i32): i32 {',
    '  return a * 2;',
    '}',
    'export function tick(x: i32): i32 {',
    '  return helper(x) + counter;',
    '}',
    'export function keepConst(): i32 {',
    '  return 7;',
    '}',
    '',
  ].join('\n');
  await writeFile(tsPath, baseSrc, 'utf8');

  const sess = spawnWatchSession(
    ['watch', tsPath, '--tier', 'three_phase', '--fast-link', '--timings'],
    buildChildEnv(),
  );
  try {
    await sess.waitFor(
      () => sess.events.some((e) => e.status === 'watching' && e.tier === 'three_phase'),
      'initial watching banner',
    );
    const banner = sess.events.find((e) => e.status === 'watching');
    assert.equal(banner.fastLink, true);
    assert.equal(banner.runtime?.status, 'ready');
    assert.ok(banner.timingsMs && typeof banner.timingsMs.total === 'number');

    // Edit 1: modify ONLY `tick` body -> Phase 1/2 patch_bytecode + Phase 3 background patch_native
    const edit1Src = baseSrc.replace('return helper(x) + counter;', 'return helper(x) + counter + 5;');
    await writeFile(tsPath, edit1Src, 'utf8');

    await sess.waitFor(
      () => sess.events.some((e) => e.event === 'hot-reload' && e.tier === 'patch_bytecode' && e.status === 'patched'),
      'Phase 1/2 patch_bytecode ack',
    );
    const bcEv1 = sess.events.find((e) => e.event === 'hot-reload' && e.tier === 'patch_bytecode' && e.status === 'patched');
    assert.equal(bcEv1.appliedCount, 1);
    assert.deepEqual(bcEv1.changedFunctions, ['tick']);

    await sess.waitFor(
      () => sess.events.some((e) => e.event === 'hot-reload' && e.phase === 'native' && e.tier === 'patch_native' && e.status === 'patched'),
      'Phase 3 background patch_native ack',
      30000,
    );
    const natEv1 = sess.events.find((e) => e.event === 'hot-reload' && e.phase === 'native' && e.tier === 'patch_native');
    assert.equal(natEv1.appliedCount, 1);
    assert.deepEqual(natEv1.changedFunctions, ['tick']);
    assert.ok(natEv1.artifactPath && existsSync(natEv1.artifactPath), `Missing hot patch DLL: ${natEv1.artifactPath}`);

    // Edit 2: comment/whitespace-only edit -> must report status="unchanged" with 0 patches
    const edit2Src = `// benign comment edit\n${edit1Src}`;
    await writeFile(tsPath, edit2Src, 'utf8');
    await sess.waitFor(
      () => sess.events.some((e) => e.event === 'hot-reload' && e.status === 'unchanged'),
      'unchanged comment-only edit',
    );

    // Edit 3: signature mismatch on `tick` -> rejected with `r09-signature-mismatch`
    const edit3Src = edit1Src.replace('export function tick(x: i32): i32 {', 'export function tick(x: i32, y: i32): i32 {');
    await writeFile(tsPath, edit3Src, 'utf8');
    await sess.waitFor(
      () => sess.events.some((e) => e.event === 'hot-reload' && e.status === 'rejected' && e.rejected?.some((r) => r.code === 'r09-signature-mismatch')),
      'r09-signature-mismatch rejection',
    );

    // Edit 4: remove export `keepConst` -> rejected with `r09-export-removed`
    const edit4Src = edit1Src.replace('export function keepConst(): i32 {', 'function keepConst(): i32 {');
    await writeFile(tsPath, edit4Src, 'utf8');
    await sess.waitFor(
      () => sess.events.some((e) => e.event === 'hot-reload' && e.status === 'rejected' && e.rejected?.some((r) => r.code === 'r09-export-removed')),
      'r09-export-removed rejection',
    );

    // Edit 5: static schema change (add module global) -> rejected with `r09-static-schema-mismatch`
    const edit5Src = `let extraGlobal: i32 = 99;\n${edit1Src}`;
    await writeFile(tsPath, edit5Src, 'utf8');
    await sess.waitFor(
      () => sess.events.some((e) => e.event === 'hot-reload' && e.status === 'rejected' && e.rejected?.some((r) => r.code === 'r09-static-schema-mismatch')),
      'r09-static-schema-mismatch rejection',
    );

    // Edit 6: effect widening (pure `keepConst` suddenly performs heap allocation / host_io) -> rejected with `r03-effect-*` / `r09-effect-mismatch`
    const edit6Src = edit1Src.replace('return 7;', 'const arr: Array<i32> = [1, 2, 3]; return arr[0];');
    await writeFile(tsPath, edit6Src, 'utf8');
    await sess.waitFor(
      () =>
        sess.events.some(
          (e) =>
            e.event === 'hot-reload' &&
            e.status === 'rejected' &&
            e.rejected?.some((r) => r.code === 'r03-effect-no-alloc' || r.code === 'r03-effect-no-gc' || r.code === 'r03-effect-no-host-io' || r.code === 'r09-effect-mismatch'),
        ),
      'effect widening rejection',
    );

    // Edit 7: valid recovery edit touching ONLY `helper` -> both patch_bytecode and patch_native succeed
    const bcCountBefore = sess.events.filter((e) => e.event === 'hot-reload' && e.tier === 'patch_bytecode' && e.status === 'patched').length;
    const natCountBefore = sess.events.filter((e) => e.event === 'hot-reload' && e.tier === 'patch_native' && e.status === 'patched').length;
    const edit7Src = edit1Src.replace('return a * 2;', 'return a * 3;');
    await writeFile(tsPath, edit7Src, 'utf8');

    await sess.waitFor(
      () => sess.events.filter((e) => e.event === 'hot-reload' && e.tier === 'patch_bytecode' && e.status === 'patched').length > bcCountBefore,
      'recovery patch_bytecode ack for helper',
    );
    const bcEv2 = sess.events.filter((e) => e.event === 'hot-reload' && e.tier === 'patch_bytecode' && e.status === 'patched').at(-1);
    assert.deepEqual(bcEv2.changedFunctions, ['helper']);

    await sess.waitFor(
      () => sess.events.filter((e) => e.event === 'hot-reload' && e.tier === 'patch_native' && e.status === 'patched').length > natCountBefore,
      'recovery patch_native ack for helper',
      30000,
    );
    assert.equal(sess.stderrLines.length, 0, `Unexpected stderr errors: ${sess.stderrLines.join('\n')}`);
  } finally {
    await sess.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('N7 live E2E: tsfgc watch --tmeta + --tweak-file coexistence across .ts hot-reload', async (t) => {
  if (!TSFGC_EXE || !FRONTEND_EXE || !CORE_IR_LIB || !RUNTIME_EXE) {
    t.skip('Required native binaries not present');
    return;
  }

  const workDir = await mkdtemp(path.join(os.tmpdir(), 'tsfg-n7-watch-tweak-'));
  const tsPath = path.join(workDir, 'game.ts');
  const paramsPath = path.join(workDir, 'params.json');
  const tmetaPath = path.join(workDir, 'game.tmeta');
  await writeFile(tsPath, 'export function tick(x: i32): i32 {\n  return x + 1;\n}\n', 'utf8');
  await writeFile(paramsPath, JSON.stringify({ components: { Velocity: { vx: 5.0, vy: -2.0 } } }), 'utf8');

  const schemas = compileComponentSchemas([
    { name: 'Velocity', fields: [{ name: 'vx', type: 'f32' }, { name: 'vy', type: 'f32' }] },
  ]);
  const graph = analyzeQueryConflictGraph([], schemas);
  await writeFile(tmetaPath, emitEcsTmeta(schemas, graph).bytes);

  const sess = spawnWatchSession(
    ['watch', tsPath, '--tier', 'bytecode', '--tweak-file', paramsPath, '--tmeta', tmetaPath],
    buildChildEnv(),
  );
  try {
    await sess.waitFor(
      () =>
        sess.events.some((e) => e.status === 'watching' && e.tweakFile === paramsPath && e.tmetaFile === tmetaPath) &&
        sess.events.some((e) => e.event === 'tmeta-tweak' && e.ok === true),
      'initial watching + tmeta-tweak ack',
    );
    const tweaksBefore = sess.events.filter((e) => e.event === 'tmeta-tweak' && e.ok === true).length;

    await writeFile(tsPath, 'export function tick(x: i32): i32 {\n  return x + 25;\n}\n', 'utf8');
    await sess.waitFor(
      () => sess.events.some((e) => e.event === 'hot-reload' && e.status === 'patched'),
      'bytecode hot-reload after .ts save',
    );

    await writeFile(paramsPath, JSON.stringify({ components: { Velocity: { vx: 77.0, vy: -3.5 } } }), 'utf8');
    await sess.waitFor(
      () => sess.events.filter((e) => e.event === 'tmeta-tweak' && e.ok === true).length > tweaksBefore,
      'post-reload tmeta-tweak ack',
    );
    assert.equal(sess.stderrLines.length, 0, `Unexpected stderr: ${sess.stderrLines.join('\n')}`);
  } finally {
    await sess.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('N7 live E2E: tsfgc watch --tier native synchronous native hot-patch', async (t) => {
  if (!TSFGC_EXE || !FRONTEND_EXE || !CORE_IR_LIB || !RUNTIME_EXE) {
    t.skip('Required native binaries not present');
    return;
  }

  const workDir = await mkdtemp(path.join(os.tmpdir(), 'tsfg-n7-watch-native-'));
  const tsPath = path.join(workDir, 'app.ts');
  await writeFile(tsPath, 'export function score(x: i32): i32 {\n  return x + 1;\n}\n', 'utf8');

  const sess = spawnWatchSession(['watch', tsPath, '--tier', 'native', '--fast-link'], buildChildEnv());
  try {
    await sess.waitFor(() => sess.events.some((e) => e.status === 'watching'), 'native watch banner');
    await writeFile(tsPath, 'export function score(x: i32): i32 {\n  return x + 42;\n}\n', 'utf8');
    await sess.waitFor(
      () => sess.events.some((e) => e.event === 'hot-reload' && e.phase === 'native' && e.tier === 'patch_native' && e.status === 'patched'),
      'direct native patch ack',
      30000,
    );
    assert.equal(sess.stderrLines.length, 0, `Unexpected stderr: ${sess.stderrLines.join('\n')}`);
  } finally {
    await sess.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('N7 live E2E: tsfgc audit --sdk (clean zero-Node SDK with streaming ISA + poisoned SDK rejection)', async (t) => {
  if (!TSFGC_EXE || !FRONTEND_EXE || !CORE_IR_LIB || !RUNTIME_EXE || !VM_EXE || !RUNTIME_SHARED) {
    t.skip('Required native SDK binaries not present');
    return;
  }

  const workDir = await mkdtemp(path.join(os.tmpdir(), 'tsfg-n7-audit-sdk-'));
  try {
    const cleanSdk = path.join(workDir, 'clean-sdk');
    const cleanBin = path.join(cleanSdk, 'bin');
    const cleanInclude = path.join(cleanSdk, 'include');
    await mkdir(cleanBin, { recursive: true });
    await mkdir(cleanInclude, { recursive: true });
    await copyFile(TSFGC_EXE, path.join(cleanBin, `tsfgc${EXE_EXT}`));
    await copyFile(FRONTEND_EXE, path.join(cleanBin, `tsfg-frontend${EXE_EXT}`));
    await copyFile(CORE_IR_LIB, path.join(cleanBin, `${SHARED_PREFIX}tsfg_core_ir${SHARED_EXT}`));
    await copyFile(RUNTIME_EXE, path.join(cleanBin, `tsfg-runtime${EXE_EXT}`));
    await copyFile(VM_EXE, path.join(cleanBin, `tsfg-vm${EXE_EXT}`));
    await copyFile(RUNTIME_SHARED, path.join(cleanBin, `${SHARED_PREFIX}tsfg_runtime${SHARED_EXT}`));
    await copyFile(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), path.join(cleanInclude, 'tsfg_runtime.h'));
    await copyFile(path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h'), path.join(cleanInclude, 'tsfg_val_helpers.h'));

    // Clean zero-Node SDK audited WITH real streaming ISA disassembly (NO --skip-isa!)
    const rClean = spawnSync(TSFGC_EXE, ['audit', '--sdk', cleanSdk], {
      cwd: REPO_ROOT,
      env: buildChildEnv(),
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(rClean.status, 0, `Expected clean SDK audit exit 0, got ${rClean.status}: ${rClean.stdout} ${rClean.stderr}`);
    const jClean = JSON.parse(rClean.stdout.trim());
    assert.equal(jClean.ok, true);
    assert.equal(jClean.auditedBinaries, 3);
    assert.equal(jClean.isaChecked, 3);
    assert.equal(jClean.sdk.nodeBinaries, 0);
    assert.equal(jClean.sdk.mjsScripts, 0);
    assert.equal(jClean.sdk.missingNativeBins, 0);
    assert.equal(jClean.sdk.runtimeBinaryViolations, 0);
    assert.deepEqual(jClean.violations, []);

    // Poisoned SDK: Node binary + .mjs script + tsfgc.cmd + missing tsfg_core_ir
    const badSdk = path.join(workDir, 'bad-sdk');
    await mkdir(path.join(badSdk, 'bin'), { recursive: true });
    await mkdir(path.join(badSdk, 'toolchain', 'node'), { recursive: true });
    await writeFile(path.join(badSdk, 'toolchain', 'node', 'node.exe'), 'fake-node', 'utf8');
    await writeFile(path.join(badSdk, 'bin', 'tsfgc.cmd'), '@echo off\n', 'utf8');
    await writeFile(path.join(badSdk, 'bin', 'legacy.mjs'), 'export const x = 1;\n', 'utf8');

    const rBad = spawnSync(TSFGC_EXE, ['audit', '--sdk', badSdk, '--skip-isa'], {
      cwd: REPO_ROOT,
      env: buildChildEnv(),
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(rBad.status, 2);
    const jBad = JSON.parse(rBad.stdout.trim());
    assert.equal(jBad.ok, false);
    assert.ok(jBad.sdk.nodeBinaries >= 2);
    assert.equal(jBad.sdk.mjsScripts, 1);
    assert.equal(jBad.sdk.missingNativeBins, 6);
    assert.ok(jBad.violations.some((v) => v.includes('zero-node violation')));
    assert.ok(jBad.violations.some((v) => v.includes('missing required native binary')));
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('N7 live E2E: tsfgc audit --binaries (PE32+ & ELF64 + streaming x86-64-v2 ISA) and --repo --out-sbom', async (t) => {
  if (!TSFGC_EXE || !RUNTIME_EXE || !VM_EXE || !RUNTIME_SHARED) {
    t.skip('Required runtime binaries not present');
    return;
  }

  const allBins = [RUNTIME_EXE, VM_EXE, RUNTIME_SHARED, ...LINUX_BINS];
  const rBins = spawnSync(TSFGC_EXE, ['audit', '--binaries', allBins.join(',')], {
    cwd: REPO_ROOT,
    env: buildChildEnv(),
    encoding: 'utf8',
    windowsHide: true,
  });
  assert.equal(rBins.status, 0, `Binary+ISA audit failed: ${rBins.stdout} ${rBins.stderr}`);
  const jBins = JSON.parse(rBins.stdout.trim());
  assert.equal(jBins.ok, true);
  assert.equal(jBins.auditedBinaries, allBins.length);
  assert.equal(jBins.isaChecked, allBins.length);
  assert.deepEqual(jBins.violations, []);

  // Missing binary must fail closed with exit code 2
  const rMiss = spawnSync(TSFGC_EXE, ['audit', '--binaries', path.join(REPO_ROOT, 'does-not-exist-bin.exe')], {
    cwd: REPO_ROOT,
    env: buildChildEnv(),
    encoding: 'utf8',
    windowsHide: true,
  });
  assert.equal(rMiss.status, 2);
  const jMiss = JSON.parse(rMiss.stdout.trim());
  assert.equal(jMiss.ok, false);
  assert.ok(jMiss.violations.some((v) => v.includes('binary not found')));

  // Repo SPDX + runtime isolation + SPDX 2.3 SBOM emit
  const workDir = await mkdtemp(path.join(os.tmpdir(), 'tsfg-n7-audit-sbom-'));
  try {
    const sbomPath = path.join(workDir, 'out', 'spdx-sbom.json');
    const rRepo = spawnSync(TSFGC_EXE, ['audit', '--repo', REPO_ROOT, '--out-sbom', sbomPath], {
      cwd: REPO_ROOT,
      env: buildChildEnv(),
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(rRepo.status, 0, `Repo SPDX/SBOM audit failed: ${rRepo.stdout} ${rRepo.stderr}`);
    const jRepo = JSON.parse(rRepo.stdout.trim());
    assert.equal(jRepo.ok, true);
    assert.ok(jRepo.spdxChecked > 200);
    assert.equal(jRepo.spdxMissing, 0);

    const sbom = JSON.parse(await readFile(sbomPath, 'utf8'));
    assert.equal(sbom.spdxVersion, 'SPDX-2.3');
    assert.equal(sbom.dataLicense, 'CC0-1.0');
    assert.ok(typeof sbom.documentNamespace === 'string' && sbom.documentNamespace.startsWith('https://'));
    assert.ok(Array.isArray(sbom.packages) && sbom.packages.length >= 3);
    assert.equal(sbom.files.length, jRepo.spdxChecked);
    assert.ok(sbom.files.every((f) => f.checksums?.[0]?.algorithm === 'SHA256' && f.licenseConcluded !== 'NOASSERTION'));
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});
