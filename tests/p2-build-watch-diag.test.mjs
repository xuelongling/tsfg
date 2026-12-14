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
import { REPO_ROOT, resolveTempDir } from '../compiler/tsfg-paths.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const CORE_IR_LIB_NAME = IS_WIN ? 'tsfg_core_ir.dll' : 'libtsfg_core_ir.so';

function resolveBinDir() {
  const candidates = [
    process.env.TSFG_TEST_BIN_DIR,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin') : null,
    process.env.TSFG_LINUX_BUILD_DIR,
    process.env.TSFG_BUILD_ROOT ? path.join(process.env.TSFG_BUILD_ROOT, IS_WIN ? 'runtime' : 'linux-x64') : null,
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
  const frontend = path.join(binDir, `tsfg-frontend${EXE_EXT}`);
  if (!env.TSFG_FRONTEND_EXE && existsSync(frontend)) env.TSFG_FRONTEND_EXE = frontend;
  const rtExe = path.join(binDir, `tsfg-runtime${EXE_EXT}`);
  if (!env.TSFG_RUNTIME_EXE && existsSync(rtExe)) env.TSFG_RUNTIME_EXE = rtExe;
  const coreLib = path.join(binDir, CORE_IR_LIB_NAME);
  if (!env.TSFG_CORE_IR_LIB && !env.TSFG_CORE_IR_DLL && existsSync(coreLib)) {
    env.TSFG_CORE_IR_LIB = coreLib;
  }
  return { binDir, tsfgc, env };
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
  await rm(root, { recursive: true, force: true });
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
    await rm(root, { recursive: true, force: true });
  }
});

test('P2 1.1: Single-pass dual-artifact emit (--emit tbc,hot-dll / --emit tbc,hot-so) and AOT cache hit', async () => {
  const { tsfgc, env } = resolveToolEnv();
  const root = path.join(resolveTempDir('tsfg-p2-11'), `dual-${process.pid}-${Date.now()}`);
  await rm(root, { recursive: true, force: true });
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
    await rm(path.join(root, 'dist'), { recursive: true, force: true });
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
    await rm(root, { recursive: true, force: true });
  }
});

test('P2 1.1: tsfgc build --watch --json-events emits structured NDJSON rebuild events on file edit', async () => {
  const { tsfgc, env } = resolveToolEnv();
  const root = path.join(resolveTempDir('tsfg-p2-11'), `watch-${process.pid}-${Date.now()}`);
  await rm(root, { recursive: true, force: true });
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
    await rm(root, { recursive: true, force: true });
  }
});
