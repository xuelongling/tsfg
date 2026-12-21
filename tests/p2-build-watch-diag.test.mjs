// SPDX-License-Identifier: MIT
// Phase 1 (Priority 2) End-to-End Test Suite:
//   - 1.1: Workspace multi-target topological build, .tsfg-cache incremental skipping,
//          single-pass dual-artifact emit (`--emit tbc,hot-dll` / `--emit tbc,hot-so`),
//          and structured NDJSON watch mode (`tsfgc build --watch --json-events`).
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { spawn, spawnSync } from 'node:child_process';
import path from 'node:path';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveLldLinkExe,
  resolveLockedClosureDir,
  resolveRuntimeLib,
  resolveTempDir,
  resolveWindowsSdkPaths,
  resolveZigExe,
} from '../compiler/tsfg-paths.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const CORE_IR_LIB_NAME = IS_WIN ? 'tsfg_core_ir.dll' : 'libtsfg_core_ir.so';

function resolveBinDir() {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? (IS_WIN ? 'E:\\tsfg-build' : null);
  const candidates = [
    process.env.TSFG_TEST_BIN_DIR,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin') : null,
    process.env.TSFG_LINUX_BUILD_DIR,
    buildRoot ? path.join(buildRoot, IS_WIN ? 'tsfgc' : 'linux-x64') : null,
    buildRoot ? path.join(buildRoot, IS_WIN ? 'runtime' : 'linux-x64') : null,
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin'),
    path.join(REPO_ROOT, 'zig-out', 'bin'),
  ].filter(Boolean);
  for (const dir of candidates) {
    if (existsSync(path.join(dir, `tsfgc${EXE_EXT}`))) return dir;
  }
  return null;
}

function resolveToolEnv() {
  const binDir = resolveBinDir();
  assert.ok(
    binDir,
    'tsfgc binary not found; set TSFG_TEST_BIN_DIR, TSFG_SDK_ROOT, or TSFG_LINUX_BUILD_DIR',
  );
  const tsfgc = path.join(binDir, `tsfgc${EXE_EXT}`);
  const env = { ...process.env };
  const buildRoot = env.TSFG_BUILD_ROOT ?? (IS_WIN ? 'E:\\tsfg-build' : null);
  if (buildRoot && !env.TSFG_BUILD_ROOT) env.TSFG_BUILD_ROOT = buildRoot;
  const frontend = path.join(binDir, `tsfg-frontend${EXE_EXT}`);
  if (!env.TSFG_FRONTEND_EXE) {
    if (existsSync(frontend)) {
      env.TSFG_FRONTEND_EXE = frontend;
    } else if (IS_WIN) {
      const fe = resolveFrontendExe();
      if (fe && existsSync(fe)) env.TSFG_FRONTEND_EXE = fe;
    }
  }
  const rtExe = path.join(binDir, `tsfg-runtime${EXE_EXT}`);
  if (!env.TSFG_RUNTIME_EXE) {
    if (existsSync(rtExe)) {
      env.TSFG_RUNTIME_EXE = rtExe;
    } else if (IS_WIN && buildRoot) {
      const cand = path.join(buildRoot, 'runtime', 'tsfg-runtime.exe');
      if (existsSync(cand)) env.TSFG_RUNTIME_EXE = cand;
    }
  }
  const coreLib = path.join(binDir, CORE_IR_LIB_NAME);
  if (!env.TSFG_CORE_IR_LIB && !env.TSFG_CORE_IR_DLL) {
    if (existsSync(coreLib)) {
      env.TSFG_CORE_IR_LIB = coreLib;
      if (IS_WIN) env.TSFG_CORE_IR_DLL = coreLib;
    } else if (IS_WIN && buildRoot) {
      for (const cand of [
        path.join(buildRoot, 'mlir-sdk', 'bin', 'tsfg_core_ir.dll'),
        path.join(buildRoot, 'core-ir-unified', 'bin', 'tsfg_core_ir.dll'),
      ]) {
        if (existsSync(cand)) {
          env.TSFG_CORE_IR_LIB = cand;
          env.TSFG_CORE_IR_DLL = cand;
          break;
        }
      }
    }
  }
  if (IS_WIN) {
    const coreExe = resolveCoreIrExe();
    if (!env.TSFG_CORE_IR_EXE && coreExe && existsSync(coreExe)) env.TSFG_CORE_IR_EXE = coreExe;
    const rtLib = resolveRuntimeStaticLib(binDir);
    if (!env.TSFG_RUNTIME_LIB && rtLib && existsSync(rtLib)) env.TSFG_RUNTIME_LIB = rtLib;
    const zigExe = resolveZigExe();
    if (!env.TSFG_LOCKED_ZIG && zigExe && existsSync(zigExe)) env.TSFG_LOCKED_ZIG = zigExe;
    const lldExe = resolveLldLinkExe();
    if (lldExe && existsSync(lldExe)) {
      if (!env.TSFG_LLD_LINK) env.TSFG_LLD_LINK = lldExe;
      if (!env.TSFG_LOCKED_LLVM) env.TSFG_LOCKED_LLVM = path.dirname(lldExe);
    }
    const closureDir = resolveLockedClosureDir();
    if (!env.TSFG_CACHE_DIR && closureDir) {
      env.TSFG_CACHE_DIR = path.resolve(closureDir, '..', '..', '..');
    }
  }
  return { binDir, tsfgc, env };
}

async function rmDirSafe(dir) {
  try {
    await rm(dir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
  } catch (err) {
    if (!err || (err.code !== 'EBUSY' && err.code !== 'EPERM' && err.code !== 'ENOTEMPTY')) throw err;
  }
}

function runTsfgc(tsfgc, args, env, cwd = undefined) {
  const res = spawnSync(tsfgc, args, {
    cwd,
    env,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  return res;
}

test('P2 1.1: Workspace topological build, .tpkg linking, incremental cache skip, and cycle rejection', async () => {
  const { tsfgc, env } = resolveToolEnv();
  const root = path.join(resolveTempDir('tsfg-p2-11'), `ws-${process.pid}-${Date.now()}`);
  await rmDirSafe(root);
  await mkdir(path.join(root, 'packages', 'math', 'src'), { recursive: true });
  await mkdir(path.join(root, 'packages', 'score', 'src'), { recursive: true });
  await mkdir(path.join(root, 'apps', 'game', 'src'), { recursive: true });

  try {
    // Declare projects intentionally in REVERSE dependency order to prove topological sorting
    await writeFile(
      path.join(root, 'tsfg.project.json'),
      JSON.stringify({
        name: 'demo_workspace',
        projects: ['apps/game', 'packages/score', 'packages/math'],
      }, null, 2) + '\n',
      'utf8',
    );

    await writeFile(
      path.join(root, 'packages', 'math', 'tsfg.project.json'),
      JSON.stringify({
        name: 'ws_math',
        version: '1.0.0',
        entryFile: 'src/index.ts',
        entries: ['src/index.ts'],
        entryFunction: 'addMul',
      }, null, 2) + '\n',
      'utf8',
    );
    await writeFile(
      path.join(root, 'packages', 'math', 'src', 'index.ts'),
      'export function addMul(a: i32, b: i32): i32 { return (a + b) * 2; }\n',
      'utf8',
    );

    await writeFile(
      path.join(root, 'packages', 'score', 'tsfg.project.json'),
      JSON.stringify({
        name: 'ws_score',
        version: '1.0.0',
        entryFile: 'src/index.ts',
        entries: ['src/index.ts'],
        entryFunction: 'scoreFrom',
        dependencies: { ws_math: 'workspace:*' },
      }, null, 2) + '\n',
      'utf8',
    );
    await writeFile(
      path.join(root, 'packages', 'score', 'src', 'index.ts'),
      'import { addMul } from "ws_math";\nexport function scoreFrom(x: i32): i32 { return addMul(x, 5) + 1; }\n',
      'utf8',
    );

    await writeFile(
      path.join(root, 'apps', 'game', 'tsfg.project.json'),
      JSON.stringify({
        name: 'ws_game',
        version: '1.0.0',
        entryFile: 'src/main.ts',
        entries: ['src/main.ts'],
        entryFunction: 'main',
        dependencies: [{ name: 'ws_score', path: '../../packages/score/dist/ws_score.tpkg' }],
      }, null, 2) + '\n',
      'utf8',
    );
    await writeFile(
      path.join(root, 'apps', 'game', 'src', 'main.ts'),
      'import { scoreFrom } from "ws_score";\nexport function main(v: i32): i32 { return scoreFrom(v) * 10; }\n',
      'utf8',
    );

    // 1. Cold workspace build
    const r1 = runTsfgc(tsfgc, ['build', '--project', path.join(root, 'tsfg.project.json'), '--timings'], env);
    assert.equal(r1.status, 0, `workspace cold build failed:\n${r1.stdout}\n${r1.stderr}`);
    const j1 = JSON.parse(r1.stdout.trim());
    assert.equal(j1.status, 'ok');
    assert.equal(j1.workspace, true);
    assert.deepEqual(j1.buildOrder, ['ws_math', 'ws_score', 'ws_game']);
    assert.equal(j1.targetCount, 3);
    assert.equal(j1.rebuiltCount, 3);
    assert.equal(j1.cacheHitCount, 0);

    const gameTbc = j1.targets.find((t) => t.name === 'ws_game').paths.bytecodePath;
    assert.ok(existsSync(gameTbc));

    // Verify linked bytecode executes cross-package math -> score -> game: ((4 + 5) * 2 + 1) * 10 = 190
    const run1 = runTsfgc(tsfgc, ['run', gameTbc, '--entry', 'main', '--args', '4'], env);
    assert.equal(run1.status, 0, `run game.tbc failed:\n${run1.stdout}\n${run1.stderr}`);
    const rj1 = JSON.parse(run1.stdout.trim());
    assert.equal(rj1.i32, 190);

    // 2. Warm workspace build -> all 3 targets skipped via .tsfg-cache/
    const r2 = runTsfgc(tsfgc, ['build', '--project', path.join(root, 'tsfg.project.json')], env);
    assert.equal(r2.status, 0, `workspace warm build failed:\n${r2.stdout}\n${r2.stderr}`);
    const j2 = JSON.parse(r2.stdout.trim());
    assert.equal(j2.rebuiltCount, 0);
    assert.equal(j2.cacheHitCount, 3);
    for (const t of j2.targets) {
      assert.equal(t.cacheHit, true);
      assert.equal(t.skipped, true);
    }

    // 3. Edit ONLY apps/game -> math & score stay cached, only game rebuilds
    await writeFile(
      path.join(root, 'apps', 'game', 'src', 'main.ts'),
      'import { scoreFrom } from "ws_score";\nexport function main(v: i32): i32 { return scoreFrom(v) * 100; }\n',
      'utf8',
    );
    const r3 = runTsfgc(tsfgc, ['build', '--project', path.join(root, 'tsfg.project.json')], env);
    assert.equal(r3.status, 0, `workspace partial rebuild failed:\n${r3.stdout}\n${r3.stderr}`);
    const j3 = JSON.parse(r3.stdout.trim());
    assert.equal(j3.rebuiltCount, 1);
    assert.equal(j3.cacheHitCount, 2);
    assert.equal(j3.targets.find((t) => t.name === 'ws_math').cacheHit, true);
    assert.equal(j3.targets.find((t) => t.name === 'ws_score').cacheHit, true);
    assert.equal(j3.targets.find((t) => t.name === 'ws_game').cacheHit, false);

    const run2 = runTsfgc(tsfgc, ['run', gameTbc, '--entry', 'main', '--args', '4'], env);
    assert.equal(run2.status, 0);
    assert.equal(JSON.parse(run2.stdout.trim()).i32, 1900);

    // 4. Cyclic workspace graph rejected cleanly with r12-workspace-cycle
    const cycRoot = path.join(root, 'cyclic');
    await mkdir(path.join(cycRoot, 'a'), { recursive: true });
    await mkdir(path.join(cycRoot, 'b'), { recursive: true });
    await writeFile(
      path.join(cycRoot, 'tsfg.project.json'),
      JSON.stringify({ projects: ['a', 'b'] }),
      'utf8',
    );
    await writeFile(
      path.join(cycRoot, 'a', 'tsfg.project.json'),
      JSON.stringify({ name: 'cyc_a', dependsOn: ['cyc_b'] }),
      'utf8',
    );
    await writeFile(
      path.join(cycRoot, 'b', 'tsfg.project.json'),
      JSON.stringify({ name: 'cyc_b', dependsOn: ['cyc_a'] }),
      'utf8',
    );
    const rCyc = runTsfgc(tsfgc, ['build', cycRoot], env);
    assert.equal(rCyc.status, 2);
    assert.match(rCyc.stderr, /r12-workspace-cycle/);
  } finally {
    await rmDirSafe(root);
  }
});

test('P2 1.1: Single-pass dual-artifact emit (--emit tbc,hot-dll / --emit tbc,hot-so) and AOT cache hit', async () => {
  const { tsfgc, env } = resolveToolEnv();
  const root = path.join(resolveTempDir('tsfg-p2-11'), `dual-${process.pid}-${Date.now()}`);
  await rmDirSafe(root);
  await mkdir(path.join(root, 'src'), { recursive: true });

  try {
    await writeFile(
      path.join(root, 'tsfg.project.json'),
      JSON.stringify({
        name: 'dual_demo',
        version: '1.0.0',
        entryFile: 'src/main.ts',
        entries: ['src/main.ts'],
        entryFunction: 'compute',
      }, null, 2) + '\n',
      'utf8',
    );
    await writeFile(
      path.join(root, 'src', 'main.ts'),
      'export function compute(a: i32, b: i32): i32 { return a * 7 + b; }\n',
      'utf8',
    );

    const emitArg = IS_WIN ? 'tbc,hot-dll' : 'tbc,hot-so';
    const r1 = runTsfgc(tsfgc, ['build', root, '--emit', emitArg, '--timings'], env);
    assert.equal(r1.status, 0, `dual emit build failed:\n${r1.stdout}\n${r1.stderr}`);
    const j1 = JSON.parse(r1.stdout.trim());
    assert.equal(j1.status, 'ok');
    assert.equal(j1.cacheHit, false);
    assert.equal(j1.singlePassDualEmit, true);
    assert.ok(j1.paths.bytecodePath && existsSync(j1.paths.bytecodePath));
    assert.ok(j1.paths.aotPath && existsSync(j1.paths.aotPath));

    const bcBytes = readFileSync(j1.paths.bytecodePath);
    assert.equal(bcBytes.subarray(0, 8).toString('ascii'), 'TSFGR05B');
    const aotBytes = readFileSync(j1.paths.aotPath);
    if (IS_WIN) {
      assert.equal(aotBytes.subarray(0, 2).toString('ascii'), 'MZ');
    } else {
      assert.equal(aotBytes[0], 0x7f);
      assert.equal(aotBytes.subarray(1, 4).toString('ascii'), 'ELF');
    }

    // Verify bytecode executes identically
    const runBc = runTsfgc(tsfgc, ['run', j1.paths.bytecodePath, '--entry', 'compute', '--args', '6,5'], env);
    assert.equal(runBc.status, 0);
    assert.equal(JSON.parse(runBc.stdout.trim()).i32, 47);

    // Second dual-emit build hits incremental cache for BOTH .tbc and AOT binary (even if dist is deleted)
    await rm(path.join(root, 'dist'), { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    const r2 = runTsfgc(tsfgc, ['build', root, '--emit', emitArg], env);
    assert.equal(r2.status, 0, `dual emit cached build failed:\n${r2.stdout}\n${r2.stderr}`);
    const j2 = JSON.parse(r2.stdout.trim());
    assert.equal(j2.cacheHit, true);
    assert.equal(j2.singlePassDualEmit, true);
    assert.ok(existsSync(j2.paths.bytecodePath));
    assert.ok(existsSync(j2.paths.aotPath));
    assert.deepEqual(readFileSync(j2.paths.aotPath), aotBytes);

    // Also test `tsfgc aot <file.ts> --emit tbc,hot-so|hot-dll` single-pass dual output
    const directOut = path.join(root, 'direct', IS_WIN ? 'direct.dll' : 'libdirect.so');
    const rDirect = runTsfgc(tsfgc, ['aot', path.join(root, 'src', 'main.ts'), '--emit', emitArg, '--entry', 'compute', '--out', directOut], env);
    assert.equal(rDirect.status, 0, `tsfgc aot --emit failed:\n${rDirect.stdout}\n${rDirect.stderr}`);
    const jd = JSON.parse(rDirect.stdout.trim());
    assert.equal(jd.singlePassDualEmit, true);
    assert.ok(existsSync(jd.outPath));
    assert.ok(jd.bytecodePath && existsSync(jd.bytecodePath));
  } finally {
    await rmDirSafe(root);
  }
});

test('P2 1.1: tsfgc build --watch --json-events emits structured NDJSON rebuild events on file edit', async () => {
  const { tsfgc, env } = resolveToolEnv();
  const root = path.join(resolveTempDir('tsfg-p2-11'), `watch-${process.pid}-${Date.now()}`);
  await rmDirSafe(root);
  await mkdir(path.join(root, 'src'), { recursive: true });

  try {
    await writeFile(
      path.join(root, 'tsfg.project.json'),
      JSON.stringify({
        name: 'watch_demo',
        version: '1.0.0',
        entryFile: 'src/main.ts',
        entries: ['src/main.ts'],
        entryFunction: 'answer',
      }, null, 2) + '\n',
      'utf8',
    );
    const mainTs = path.join(root, 'src', 'main.ts');
    await writeFile(mainTs, 'export function answer(): i32 { return 42; }\n', 'utf8');

    const child = spawn(
      tsfgc,
      ['build', root, '--watch', '--json-events', '--poll-ms', '30', '--max-events', '1'],
      { env, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] },
    );

    const events = [];
    let stderrBuf = '';
    let buf = '';
    let edited = false;

    const done = new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        child.kill();
        reject(new Error(`watch test timed out; events=${JSON.stringify(events)} stderr=${stderrBuf}`));
      }, 20_000);

      child.stderr.setEncoding('utf8');
      child.stderr.on('data', (chunk) => { stderrBuf += chunk; });

      child.stdout.setEncoding('utf8');
      child.stdout.on('data', async (chunk) => {
        buf += chunk;
        let nl;
        while ((nl = buf.indexOf('\n')) >= 0) {
          const line = buf.slice(0, nl).trim();
          buf = buf.slice(nl + 1);
          if (!line) continue;
          const ev = JSON.parse(line);
          events.push(ev);
          if (ev.event === 'watching' && !edited) {
            edited = true;
            await writeFile(mainTs, 'export function answer(): i32 { return 99; }\n', 'utf8');
          }
        }
      });

      child.on('exit', (code) => {
        clearTimeout(timer);
        resolve(code);
      });
      child.on('error', (err) => {
        clearTimeout(timer);
        reject(err);
      });
    });

    const exitCode = await done;
    assert.equal(exitCode, 0, `watch exited ${exitCode}\nevents=${JSON.stringify(events)}\nstderr=${stderrBuf}`);

    const initialEv = events.find((e) => e.event === 'rebuilt' && e.initial === true);
    const watchEv = events.find((e) => e.event === 'watching');
    const rebuiltEv = events.find((e) => e.event === 'rebuilt' && e.initial === false);
    assert.ok(initialEv, `missing initial rebuilt event: ${JSON.stringify(events)}`);
    assert.ok(watchEv, `missing watching event: ${JSON.stringify(events)}`);
    assert.ok(rebuiltEv, `missing incremental rebuilt event: ${JSON.stringify(events)}`);
    assert.equal(rebuiltEv.target, 'watch_demo');
    assert.equal(rebuiltEv.cacheHit, false);
    assert.ok(typeof rebuiltEv.ms === 'number' && rebuiltEv.ms >= 0);
    assert.ok(rebuiltEv.tbc && existsSync(rebuiltEv.tbc));
    assert.ok(Array.isArray(rebuiltEv.changedFiles) && rebuiltEv.changedFiles.length >= 1);

    // Run rebuilt bytecode and confirm updated return value (99)
    const runRes = runTsfgc(tsfgc, ['run', rebuiltEv.tbc, '--entry', 'answer'], env);
    assert.equal(runRes.status, 0, `run rebuilt .tbc failed:\n${runRes.stdout}\n${runRes.stderr}`);
    assert.equal(JSON.parse(runRes.stdout.trim()).i32, 99);
  } finally {
    await rmDirSafe(root);
  }
});

function resolveRuntimeStaticLib(binDir) {
  const libName = IS_WIN ? 'tsfg_runtime.lib' : 'libtsfg_runtime.a';
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? (IS_WIN ? 'E:\\tsfg-build' : null);
  const candidates = [
    process.env.TSFG_RUNTIME_LIB,
    path.join(binDir, libName),
    path.join(path.dirname(binDir), 'lib', libName),
    buildRoot ? path.join(buildRoot, 'runtime', libName) : null,
    IS_WIN ? resolveRuntimeLib() : null,
    path.join(REPO_ROOT, 'runtime', 'zig-out', 'lib', libName),
  ].filter(Boolean);
  for (const p of candidates) {
    if (existsSync(p)) return p;
  }
  return null;
}

function resolveCCompiler() {
  if (IS_WIN) {
    const clangCl = resolveClangClExe();
    if (clangCl && existsSync(clangCl)) return clangCl;
  }
  const candidates = IS_WIN
    ? ['clang-cl', 'clang', 'zig']
    : ['clang', 'gcc', 'cc', 'zig'];
  for (const cc of candidates) {
    const res = spawnSync(cc, ['--version'], { encoding: 'utf8', windowsHide: true });
    if (res.status === 0) return cc;
  }
  return null;
}

test('P2 1.3: VM & AOT source file/line/column traps, multi-frame backtrace, log callback, and engine stats', async () => {
  const { binDir, tsfgc, env } = resolveToolEnv();
  const rtLib = resolveRuntimeStaticLib(binDir);
  const cc = resolveCCompiler();
  assert.ok(rtLib, `static runtime library not found near ${binDir}`);
  assert.ok(cc, 'C compiler not found in PATH');

  const root = path.join(resolveTempDir('tsfg-p2-13'), `diag-${process.pid}-${Date.now()}`);
  await rmDirSafe(root);
  await mkdir(path.join(root, 'src'), { recursive: true });

  try {
    const srcTs = path.join(root, 'src', 'diag_sample.ts');
    // Exact 1-based line numbers:
    // 1: function inner(a: i32, b: i32): i32 {
    // 2:   console.warn("diag-warn-msg");
    // 3:   return a / b;
    // 4: }
    // 5: export function outer(x: i32): i32 {
    // 6:   console.log("diag-log-msg");
    // 7:   return inner(x, 0);
    // 8: }
    // 9: export function makeWork(n: i32): i32 {
    // 10:   const arr: i32[] = [1, 2, 3, n];
    // 11:   return arr[0] + arr[3];
    // 12: }
    await writeFile(
      srcTs,
      [
        'function inner(a: i32, b: i32): i32 {',
        '  console.warn("diag-warn-msg");',
        '  return a / b;',
        '}',
        'export function outer(x: i32): i32 {',
        '  console.log("diag-log-msg");',
        '  return inner(x, 0);',
        '}',
        'export function makeWork(n: i32): i32 {',
        '  const arr: i32[] = [1, 2, 3, n];',
        '  return arr[0] + arr[3];',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );

    const emitArg = IS_WIN ? 'tbc,hot-dll' : 'tbc,hot-so';
    const aotOut = path.join(root, IS_WIN ? 'diag_sample.dll' : 'libdiag_sample.so');
    const buildRes = runTsfgc(tsfgc, ['aot', srcTs, '--emit', emitArg, '--out', aotOut], env);
    assert.equal(buildRes.status, 0, `tsfgc aot dual emit failed:\n${buildRes.stdout}\n${buildRes.stderr}`);
    const buildJson = JSON.parse(buildRes.stdout.trim());
    assert.ok(existsSync(buildJson.bytecodePath), 'missing .tbc');
    assert.ok(existsSync(buildJson.outPath), 'missing AOT hot library');

    const hostC = path.join(root, 'diag_host.c');
    await writeFile(
      hostC,
      `#include "tsfg_runtime.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct LogCap {
    int count;
    int levels[8];
    char msgs[8][128];
} LogCap;

static void on_log(TsfgEngineHandle eng, int32_t level, const uint8_t* msg, uint32_t len, void* ud) {
    (void)eng;
    LogCap* c = (LogCap*)ud;
    if (c->count < 8) {
        c->levels[c->count] = (int)level;
        uint32_t n = len < 127u ? len : 127u;
        if (n > 0) memcpy(c->msgs[c->count], msg, n);
        c->msgs[c->count][n] = '\\0';
    }
    c->count++;
}

static int check_mode(const char* label, TsfgEngineHandle eng, TsfgModuleHandle mod, LogCap* cap) {
    cap->count = 0;
    TsfgVal arg = { TSFG_TAG_I32, 0, 0, 42 };
    TsfgVal out = { 0, 0, 0, 0 };

    /* 1. Normal call verifying fuel & GC allocation stats */
    int32_t rc_ok = tsfg_module_call(mod, "makeWork", &arg, 1, &out);
    if (rc_ok != 0 || (int32_t)out.payload != 43) {
        fprintf(stderr, "[%s] makeWork failed rc=%d val=%lld\\n", label, rc_ok, (long long)out.payload);
        return 1;
    }

    /* 2. Trap call verifying log callback + real line/col + 2-frame backtrace */
    int32_t rc_trap = tsfg_module_call(mod, "outer", &arg, 1, &out);
    if (rc_trap != 2) {
        fprintf(stderr, "[%s] expected trap status 2, got %d\\n", label, rc_trap);
        return 2;
    }
    if (cap->count != 2 || cap->levels[0] != 0 || strcmp(cap->msgs[0], "diag-log-msg") != 0 ||
        cap->levels[1] != 1 || strcmp(cap->msgs[1], "diag-warn-msg") != 0) {
        fprintf(stderr, "[%s] log capture mismatch count=%d [0]=(%d,'%s') [1]=(%d,'%s')\\n",
                label, cap->count, cap->levels[0], cap->msgs[0], cap->levels[1], cap->msgs[1]);
        return 3;
    }

    TsfgTrapInfo info;
    memset(&info, 0, sizeof(info));
    if (!tsfg_engine_get_last_trap_info(eng, &info)) {
        fprintf(stderr, "[%s] get_last_trap_info returned false\\n", label);
        return 4;
    }
    if (info.trap_code != TSFG_TRAP_DIVIDE_ZERO) {
        fprintf(stderr, "[%s] unexpected trap_code=%d\\n", label, info.trap_code);
        return 5;
    }
    if (info.line != 3u || info.column == 0u) {
        fprintf(stderr, "[%s] bad trap loc line=%u col=%u file='%s' fn='%s'\\n",
                label, info.line, info.column, info.file ? info.file : "", info.function_name ? info.function_name : "");
        return 6;
    }
    if (!info.file || strstr(info.file, "diag_sample.ts") == NULL) {
        fprintf(stderr, "[%s] missing diag_sample.ts in file='%s'\\n", label, info.file ? info.file : "");
        return 7;
    }
    if (!info.function_name || strcmp(info.function_name, "inner") != 0) {
        fprintf(stderr, "[%s] expected top fn 'inner', got '%s'\\n", label, info.function_name ? info.function_name : "");
        return 8;
    }
    if (info.frame_count < 2u ||
        !info.frames[0].function_name || strcmp(info.frames[0].function_name, "inner") != 0 ||
        info.frames[0].line != 3u || info.frames[0].column == 0u ||
        !info.frames[1].function_name || strcmp(info.frames[1].function_name, "outer") != 0 ||
        info.frames[1].line != 7u || info.frames[1].column == 0u) {
        fprintf(stderr, "[%s] bad frames count=%u f0=(%s:%u:%u) f1=(%s:%u:%u)\\n",
                label, info.frame_count,
                info.frames[0].function_name ? info.frames[0].function_name : "", info.frames[0].line, info.frames[0].column,
                info.frames[1].function_name ? info.frames[1].function_name : "", info.frames[1].line, info.frames[1].column);
        return 9;
    }
    return 0;
}

int main(int argc, char** argv) {
    if (argc < 3) return 99;
    FILE* f = fopen(argv[1], "rb");
    if (!f) return 98;
    fseek(f, 0, SEEK_END);
    long fsz = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t* bc = (uint8_t*)malloc((size_t)fsz);
    if (!bc || fread(bc, 1, (size_t)fsz, f) != (size_t)fsz) return 97;
    fclose(f);

    TsfgEngineHandle eng = tsfg_engine_create(8u * 1024u * 1024u, 65536u, 1u);
    if (!eng) return 96;
    LogCap cap;
    memset(&cap, 0, sizeof(cap));
    tsfg_engine_set_log_callback(eng, on_log, &cap);

    TsfgModuleHandle vm_mod = tsfg_engine_load_module_ex(eng, bc, (size_t)fsz, TSFG_LOAD_AUTO_INIT);
    TsfgModuleHandle aot_mod = tsfg_engine_load_hot_library_ex(eng, argv[2], TSFG_LOAD_AUTO_INIT);
    if (!vm_mod || !aot_mod) return 95;

    TsfgEngineStats st0;
    if (!tsfg_engine_get_stats(eng, &st0) || st0.loaded_module_count != 2u) {
        fprintf(stderr, "expected loaded_module_count=2, got %u\\n", st0.loaded_module_count);
        return 94;
    }

    int r_vm = check_mode("VM", eng, vm_mod, &cap);
    if (r_vm != 0) return 100 + r_vm;
    int r_aot = check_mode("AOT", eng, aot_mod, &cap);
    if (r_aot != 0) return 200 + r_aot;

    TsfgEngineStats st1;
    if (!tsfg_engine_get_stats(eng, &st1) || st1.gc_alloc_count == 0u || st1.gc_heap_bytes == 0u || st1.total_fuel_consumed < 6u) {
        fprintf(stderr, "bad stats alloc=%llu heap=%llu fuel=%llu\\n",
                (unsigned long long)st1.gc_alloc_count,
                (unsigned long long)st1.gc_heap_bytes,
                (unsigned long long)st1.total_fuel_consumed);
        return 93;
    }

    tsfg_engine_unload_module(eng, aot_mod);
    tsfg_engine_unload_module(eng, vm_mod);
    TsfgEngineStats st2;
    if (!tsfg_engine_get_stats(eng, &st2) || st2.loaded_module_count != 0u) return 92;

    tsfg_engine_destroy(eng);
    free(bc);
    printf("P2_1_3_OK\\n");
    return 0;
}
`,
      'utf8',
    );

    const hostBin = path.join(root, `diag_host${EXE_EXT}`);
    const incDir = path.join(REPO_ROOT, 'include');
    if (IS_WIN && path.basename(cc).toLowerCase().startsWith('clang-cl')) {
      const winSdk = resolveWindowsSdkPaths();
      assert.ok(winSdk, 'MSVC/Windows SDK toolchain paths must resolve for clang-cl');
      const lldLink = resolveLldLinkExe();
      assert.ok(lldLink, 'lld-link must resolve for clang-cl');
      const objPath = path.join(root, 'diag_host.obj');
      const comp = spawnSync(
        cc,
        [
          '/nologo',
          '/c',
          '/std:c11',
          '/D_CRT_SECURE_NO_WARNINGS',
          '/MD',
          '/O2',
          `/I${incDir}`,
          `/I${winSdk.msvcInclude}`,
          `/I${winSdk.ucrtInclude}`,
          `/I${winSdk.umInclude}`,
          `/I${winSdk.sharedInclude}`,
          `/Fo${objPath}`,
          hostC,
        ],
        { encoding: 'utf8', windowsHide: true },
      );
      assert.equal(comp.status, 0, `compile diag_host.c failed:\n${comp.stdout}\n${comp.stderr}`);
      const link = spawnSync(
        lldLink,
        [
          '/nologo',
          `/OUT:${hostBin}`,
          `/LIBPATH:${winSdk.msvcLib}`,
          `/LIBPATH:${winSdk.ucrtLib}`,
          `/LIBPATH:${winSdk.umLib}`,
          objPath,
          rtLib,
          'msvcrt.lib',
          'ucrt.lib',
          'vcruntime.lib',
          'legacy_stdio_definitions.lib',
          'kernel32.lib',
          'advapi32.lib',
          'ntdll.lib',
        ],
        { encoding: 'utf8', windowsHide: true },
      );
      assert.equal(link.status, 0, `link diag_host.exe failed:\n${link.stdout}\n${link.stderr}`);
    } else {
      const compileArgs = cc === 'zig'
        ? ['cc', '-std=c11', '-O2', `-I${incDir}`, hostC, rtLib, '-o', hostBin, ...(IS_WIN ? [] : ['-lpthread', '-ldl', '-lm'])]
        : ['-std=c11', '-O2', `-I${incDir}`, hostC, rtLib, '-o', hostBin, ...(IS_WIN ? [] : ['-lpthread', '-ldl', '-lm'])];
      const comp = spawnSync(cc, compileArgs, { encoding: 'utf8', windowsHide: true });
      assert.equal(comp.status, 0, `compile diag_host.c failed:\n${comp.stdout}\n${comp.stderr}`);
    }

    const exec = spawnSync(hostBin, [buildJson.bytecodePath, buildJson.outPath], {
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(exec.status, 0, `diag_host exited ${exec.status}:\nstdout=${exec.stdout}\nstderr=${exec.stderr}`);
    assert.match(exec.stdout, /P2_1_3_OK/);
  } finally {
    await rmDirSafe(root);
  }
});

