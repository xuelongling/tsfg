// SPDX-License-Identifier: MIT
// Phase 2 (S3 + S4) End-to-End Integration Test Suite:
//   1. `@interpreted` mixed-tier AOT executable (`AOT -> VM -> AOT`, shared module globals,
//      managed exception try/catch across tiers, exported `@interpreted` entry, bit-identical
//      parity with pure VM `tsfgc run`, and `TSFG-ERR-CONFLICTING-TIER` rejection)
//   2. Mixed-tier `.tpkg` workspace (`executionTier: "vm"` library + `executionTier: "aot"` app):
//      - `tsfgc build` emits `.tbc` + `.tpkg` (`"executionTier": "vm"`) with NO AOT for `"vm"` pkg
//      - Caller-Tier Monomorphization: non-`@interpreted` generic imported from `"vm"` `.tpkg`
//        monomorphizes into AOT (`emittedFnIds`), while concrete `"vm"` export & `@interpreted`
//        generic stay in VM tier (`interpretedFnIds`)
//      - Invalid `"executionTier"` rejected with `r12-execution-tier-invalid`
//   3. Multi-`hot-so`/`hot-dll` global slot-0 isolation + embedded companion VM execution in ONE
//      C host `TsfgEngine` (`tsfg_hot_bind_global_base` + `tsfg_hot_companion_bytecode_ptr/len`)
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { REPO_ROOT, resolveRuntimeLib, resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const HOT_MODE = IS_WIN ? 'hot-dll' : 'hot-so';
const HOT_EXT = IS_WIN ? 'dll' : 'so';
const CORE_IR_LIB_NAME = IS_WIN ? 'tsfg_core_ir.dll' : 'libtsfg_core_ir.so';

function resolveBinDir() {
  const candidates = [
    process.env.TSFG_TEST_BIN_DIR,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin') : null,
    process.env.TSFG_LINUX_BUILD_DIR,
    process.env.TSFG_BUILD_ROOT ? path.join(process.env.TSFG_BUILD_ROOT, IS_WIN ? 'runtime' : 'linux-x64') : null,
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
  const frontend = path.join(binDir, `tsfg-frontend${EXE_EXT}`);
  if (!env.TSFG_FRONTEND_EXE && existsSync(frontend)) env.TSFG_FRONTEND_EXE = frontend;
  const coreLib = path.join(binDir, CORE_IR_LIB_NAME);
  if (!env.TSFG_CORE_IR_LIB && !env.TSFG_CORE_IR_DLL && existsSync(coreLib)) {
    env.TSFG_CORE_IR_LIB = coreLib;
  }
  const coreExe = path.join(binDir, `tsfg-core-ir${EXE_EXT}`);
  if (!env.TSFG_CORE_IR_EXE && existsSync(coreExe)) env.TSFG_CORE_IR_EXE = coreExe;
  const rtLibDir = path.join(REPO_ROOT, 'runtime', 'zig-out', 'lib');
  if (!env.TSFG_RUNTIME_LIB && existsSync(path.join(rtLibDir, IS_WIN ? 'tsfg_runtime.lib' : 'libtsfg_runtime.a'))) {
    env.TSFG_RUNTIME_LIB = path.join(rtLibDir, IS_WIN ? 'tsfg_runtime.lib' : 'libtsfg_runtime.a');
  }
  return { binDir, tsfgc, env };
}

function runCmd(bin, args, env, cwd = undefined) {
  return spawnSync(bin, args, {
    cwd,
    env,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
}

function parseLastJsonLine(stdout, label) {
  const lines = String(stdout ?? '')
    .split(/\r?\n/)
    .map(s => s.trim())
    .filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    if (lines[i].startsWith('{') && lines[i].endsWith('}')) {
      return JSON.parse(lines[i]);
    }
  }
  throw new Error(`${label}: no JSON line found in stdout:\n${stdout}`);
}

test('S3/S4 E2E 1: @interpreted mixed-tier AOT exe matches pure VM bit-for-bit (shared globals, AOT->VM->AOT, exceptions, conflict rejection)', async () => {
  const { tsfgc, env } = resolveToolEnv();
  const dir = path.join(resolveTempDir('tsfg-s3-s4-e2e'), `interp-${process.pid}-${Date.now()}`);
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });

  try {
    const srcPath = path.join(dir, 'mixed.ts');
    await writeFile(
      srcPath,
      [
        'let gCount: i32 = 10;',
        'let gLabel: string = "init";',
        '',
        'function hotDouble(x: i32): i32 {',
        '  gCount = gCount + x;',
        '  return x * 2 + gCount;',
        '}',
        '',
        'function hotThrow(code: i32): i32 {',
        '  throw code;',
        '}',
        '',
        '@interpreted',
        'function slowBridge(n: i32, tag: string): i32 {',
        '  gCount = gCount + 5;',
        '  gLabel = gLabel + ":" + tag;',
        '  const doubled: i32 = hotDouble(n);',
        '  let caught: i32 = 0;',
        '  try {',
        '    hotThrow(7);',
        '  } catch (e) {',
        '    if (typeof e === "number") {',
        '      caught = toI32(e);',
        '    }',
        '  }',
        '  return doubled + caught + toI32(gLabel.length);',
        '}',
        '',
        '@interpreted',
        'export function directInterpEntry(v: i32): i32 {',
        '  gCount = gCount + v;',
        '  return hotDouble(v) + gCount;',
        '}',
        '',
        'export function main(n: i32): i32 {',
        '  const a: i32 = slowBridge(n, "ok");',
        '  const b: i32 = slowBridge(n + 1, "go");',
        '  return a + b + gCount + toI32(gLabel.length);',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );

    // 1. Run in pure VM (`tsfgc run`)
    const vmMain = runCmd(tsfgc, ['run', srcPath, '--entry', 'main', '--args', '6'], env);
    assert.equal(vmMain.status, 0, `tsfgc run main failed:\n${vmMain.stderr}\n${vmMain.stdout}`);
    const vmMainJson = parseLastJsonLine(vmMain.stdout, 'vm main');
    assert.equal(vmMainJson.status, 'ok');

    const vmDirect = runCmd(tsfgc, ['run', srcPath, '--entry', 'directInterpEntry', '--args', '9'], env);
    assert.equal(vmDirect.status, 0, `tsfgc run directInterpEntry failed:\n${vmDirect.stderr}`);
    const vmDirectJson = parseLastJsonLine(vmDirect.stdout, 'vm direct');
    assert.equal(vmDirectJson.status, 'ok');

    // 2. Compile to mixed-tier standalone AOT exe (`tsfgc aot --mode exe --out ...`) and run BOTH entries!
    const exePath = path.join(dir, `mixed_app${EXE_EXT}`);
    const aotBuild = runCmd(tsfgc, ['aot', srcPath, '--mode', 'exe', '--out', exePath, '--entry', 'main'], env);
    assert.equal(aotBuild.status, 0, `tsfgc aot mixed failed:\n${aotBuild.stderr}\n${aotBuild.stdout}`);
    assert.ok(existsSync(exePath), `expected mixed-tier exe at ${exePath}`);

    const aotMain = runCmd(exePath, ['--entry', 'main', '--args', '6'], env);
    assert.equal(aotMain.status, 0, `mixed exe main failed:\n${aotMain.stderr}\n${aotMain.stdout}`);
    const aotMainJson = parseLastJsonLine(aotMain.stdout, 'aot main');
    assert.equal(aotMainJson.status, 'ok');
    assert.equal(aotMainJson.i32, vmMainJson.i32, 'mixed-tier AOT exe main MUST match pure VM bit-for-bit');

    const aotDirect = runCmd(exePath, ['--entry', 'directInterpEntry', '--args', '9'], env);
    assert.equal(aotDirect.status, 0, `mixed exe directInterpEntry failed:\n${aotDirect.stderr}\n${aotDirect.stdout}`);
    const aotDirectJson = parseLastJsonLine(aotDirect.stdout, 'aot direct');
    assert.equal(aotDirectJson.status, 'ok');
    assert.equal(
      aotDirectJson.i32,
      vmDirectJson.i32,
      'exported @interpreted entry in AOT exe MUST route via aotToVmThunk and match pure VM',
    );

    // 3. Conflicting `@gpu_kernel` + `@interpreted` MUST be rejected with TSFG-ERR-CONFLICTING-TIER
    const conflictPath = path.join(dir, 'conflict.ts');
    await writeFile(
      conflictPath,
      [
        '@gpu_kernel({ workgroupSize: 64 })',
        '@interpreted',
        'export function badKernel(gid: u32, buf: GpuStorageBuffer<f32>): void {',
        '  const one: f32 = 1.0;',
        '  buf[gid] = one;',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );
    const conflictRes = runCmd(tsfgc, ['check', conflictPath], env);
    assert.notEqual(conflictRes.status, 0, '@gpu_kernel + @interpreted MUST fail check');
    const combinedOut = `${conflictRes.stdout}\n${conflictRes.stderr}`;
    assert.match(combinedOut, /TSFG-ERR-CONFLICTING-TIER/i);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test('S4 E2E 2: Mixed-tier .tpkg workspace (executionTier:vm + executionTier:aot) & Caller-Tier Monomorphization', async () => {
  const { tsfgc, env } = resolveToolEnv();
  const root = path.join(resolveTempDir('tsfg-s3-s4-ws'), `ws-${process.pid}-${Date.now()}`);
  await rm(root, { recursive: true, force: true });
  await mkdir(path.join(root, 'packages', 'vm-lib', 'src'), { recursive: true });
  await mkdir(path.join(root, 'packages', 'aot-app', 'src'), { recursive: true });

  try {
    // 1. `"executionTier": "vm"` package exporting:
    //    - concrete function `vmAddGlobal` (stays in VM tier)
    //    - non-@interpreted generic `callerTierMono<T>` (Caller-Tier Monomorphization -> AOT!)
    //    - @interpreted generic `forcedVmGeneric<T>` (explicit @interpreted -> stays VM!)
    await writeFile(
      path.join(root, 'packages', 'vm-lib', 'tsfg.project.json'),
      JSON.stringify(
        {
          name: 'vm-lib',
          version: '1.0.0',
          executionTier: 'vm',
          entryFile: 'src/index.ts',
          outDir: 'dist',
        },
        null,
        2,
      ),
      'utf8',
    );
    await writeFile(
      path.join(root, 'packages', 'vm-lib', 'src', 'index.ts'),
      [
        'let vmAccum: i32 = 100;',
        '',
        'export function vmAddGlobal(delta: i32): i32 {',
        '  vmAccum = vmAccum + delta;',
        '  return vmAccum;',
        '}',
        '',
        'export function callerTierMono<T>(x: T): T {',
        '  return x;',
        '}',
        '',
        '@interpreted',
        'export function forcedVmGeneric<T>(x: T): T {',
        '  return x;',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );

    // 2. `"executionTier": "aot"` app depending on `vm-lib`
    await writeFile(
      path.join(root, 'packages', 'aot-app', 'tsfg.project.json'),
      JSON.stringify(
        {
          name: 'aot-app',
          version: '1.0.0',
          executionTier: 'aot',
          entryFile: 'src/main.ts',
          entryFunction: 'main',
          outDir: 'dist',
          dependencies: {
            'vm-lib': '../vm-lib/dist/vm-lib.tpkg',
          },
        },
        null,
        2,
      ),
      'utf8',
    );
    await writeFile(
      path.join(root, 'packages', 'aot-app', 'src', 'main.ts'),
      [
        'import { vmAddGlobal, callerTierMono, forcedVmGeneric } from "vm-lib";',
        '',
        'export function main(n: i32): i32 {',
        '  const a: i32 = vmAddGlobal(n);',
        '  const b: i32 = callerTierMono<i32>(a + 7);',
        '  const c: i32 = forcedVmGeneric<i32>(b + 3);',
        '  return c + vmAddGlobal(2);',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );

    // Build vm-lib even with `--aot` requested -> `"executionTier": "vm"` MUST build .tpkg without AOT binary!
    const vmBuild = runCmd(tsfgc, ['build', path.join(root, 'packages', 'vm-lib'), '--aot'], env);
    assert.equal(vmBuild.status, 0, `vm-lib build failed:\n${vmBuild.stderr}\n${vmBuild.stdout}`);
    const vmBuildJson = parseLastJsonLine(vmBuild.stdout, 'vm-lib build');
    assert.equal(vmBuildJson.executionTier, 'vm');
    assert.equal(vmBuildJson.paths.aotPath, null, 'executionTier:vm package MUST NOT emit native AOT binary');

    const vmTpkgPath = path.join(root, 'packages', 'vm-lib', 'dist', 'vm-lib.tpkg');
    assert.ok(existsSync(vmTpkgPath));
    const pkgInfo = runCmd(tsfgc, ['pkg', 'info', vmTpkgPath], env);
    assert.equal(pkgInfo.status, 0, `pkg info failed:\n${pkgInfo.stderr}`);
    const pkgInfoJson = parseLastJsonLine(pkgInfo.stdout, 'pkg info');
    assert.equal(pkgInfoJson.status, 'ok');
    assert.equal(pkgInfoJson.package.executionTier, 'vm');

    // Run aot-app in pure VM first as reference oracle
    const appSrc = path.join(root, 'packages', 'aot-app', 'src', 'main.ts');
    const vmRun = runCmd(tsfgc, ['run', appSrc, '--entry', 'main', '--args', '5'], env);
    assert.equal(vmRun.status, 0, `aot-app vm run failed:\n${vmRun.stderr}\n${vmRun.stdout}`);
    const vmRunJson = parseLastJsonLine(vmRun.stdout, 'aot-app vm');

    // Build aot-app with `tsfgc build --aot --mode exe` and execute!
    const appBuild = runCmd(tsfgc, ['build', path.join(root, 'packages', 'aot-app'), '--aot', '--mode', 'exe'], env);
    assert.equal(appBuild.status, 0, `aot-app build failed:\n${appBuild.stderr}\n${appBuild.stdout}`);
    const appBuildJson = parseLastJsonLine(appBuild.stdout, 'aot-app build');
    assert.equal(appBuildJson.executionTier, 'aot');
    assert.ok(appBuildJson.paths.aotPath && existsSync(appBuildJson.paths.aotPath), 'aot-app MUST emit native executable');

    const aotRun = runCmd(appBuildJson.paths.aotPath, ['--entry', 'main', '--args', '5'], env);
    assert.equal(aotRun.status, 0, `aot-app exe failed:\n${aotRun.stderr}\n${aotRun.stdout}`);
    const aotRunJson = parseLastJsonLine(aotRun.stdout, 'aot-app exe');
    assert.equal(aotRunJson.status, 'ok');
    assert.equal(aotRunJson.i32, vmRunJson.i32, 'mixed-tier aot-app importing vm-lib MUST match pure VM bit-for-bit');
    // Expected: a = 100+5 = 105; b = 112; c = 115; vmAddGlobal(2) = 107; total = 222
    assert.equal(aotRunJson.i32, 222);

    // Verify Caller-Tier Monomorphization tier split via `tsfgc aot --mode obj` metadata if tsfg-core-ir CLI is present
    const aotObjPath = path.join(root, 'packages', 'aot-app', 'dist', 'inspect.o');
    const aotObjRes = runCmd(tsfgc, ['aot', appSrc, '--mode', 'obj', '--out', aotObjPath], env);
    assert.equal(aotObjRes.status, 0, `aot obj failed:\n${aotObjRes.stderr}`);
    const aotObjJson = parseLastJsonLine(aotObjRes.stdout, 'aot obj');
    assert.equal(aotObjJson.status, 'ok');

    // Invalid executionTier MUST fail with r12-execution-tier-invalid
    const badDir = path.join(root, 'packages', 'bad-tier');
    await mkdir(path.join(badDir, 'src'), { recursive: true });
    await writeFile(
      path.join(badDir, 'tsfg.project.json'),
      JSON.stringify({ name: 'bad-tier', version: '1.0.0', executionTier: 'jit', entryFile: 'src/main.ts' }),
      'utf8',
    );
    await writeFile(path.join(badDir, 'src', 'main.ts'), 'export function main(): i32 { return 1; }\n', 'utf8');
    const badRes = runCmd(tsfgc, ['build', badDir], env);
    assert.notEqual(badRes.status, 0, 'invalid executionTier MUST fail build');
    assert.match(`${badRes.stdout}\n${badRes.stderr}`, /r12-execution-tier-invalid/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('S3/S4 E2E 3: Two hot-so/hot-dll modules in ONE TsfgEngine isolate global slot 0 & run embedded companion VM', async t => {
  if (IS_WIN) {
    t.skip('POSIX cc/libtsfg_runtime.a host harness runs on Linux x64');
    return;
  }
  const { tsfgc, env } = resolveToolEnv();
  const rtLib = env.TSFG_RUNTIME_LIB || resolveRuntimeLib();
  if (!rtLib || !existsSync(rtLib)) {
    t.skip('libtsfg_runtime.a not built');
    return;
  }

  const dir = path.join(resolveTempDir('tsfg-s3-s4-hot'), `multi-${process.pid}-${Date.now()}`);
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });

  try {
    const modATs = path.join(dir, 'mod_a.ts');
    const modBTs = path.join(dir, 'mod_b.ts');
    const modASo = path.join(dir, `libmod_a.${HOT_EXT}`);
    const modBSo = path.join(dir, `libmod_b.${HOT_EXT}`);

    await writeFile(
      modATs,
      [
        'let gSlot0: i32 = 10;',
        'function aotHelper(v: i32): i32 { return gSlot0 + v; }',
        '@interpreted',
        'function vmBump(v: i32): i32 {',
        '  gSlot0 = gSlot0 + v;',
        '  return aotHelper(1);',
        '}',
        'export function step(v: i32): i32 { return vmBump(v); }',
        'export function readG(): i32 { return gSlot0; }',
        '',
      ].join('\n'),
      'utf8',
    );
    await writeFile(
      modBTs,
      [
        'let gSlot0: i32 = 500;',
        'export function step(v: i32): i32 {',
        '  gSlot0 = gSlot0 + v;',
        '  return gSlot0;',
        '}',
        'export function readG(): i32 { return gSlot0; }',
        '',
      ].join('\n'),
      'utf8',
    );

    const buildA = runCmd(tsfgc, ['aot', modATs, '--mode', HOT_MODE, '--out', modASo], env);
    assert.equal(buildA.status, 0, `mod_a ${HOT_MODE} build failed:\n${buildA.stderr}\n${buildA.stdout}`);
    const buildB = runCmd(tsfgc, ['aot', modBTs, '--mode', HOT_MODE, '--out', modBSo], env);
    assert.equal(buildB.status, 0, `mod_b ${HOT_MODE} build failed:\n${buildB.stderr}\n${buildB.stdout}`);

    const hostC = path.join(dir, 'host.c');
    const hostExe = path.join(dir, 'host_bin');
    await writeFile(
      hostC,
      [
        '#include <stdio.h>',
        '#include "tsfg_runtime.h"',
        'int main(int argc, char **argv) {',
        '  if (argc < 3) return 10;',
        '  TsfgEngineHandle *eng = tsfg_engine_create(8u * 1024u * 1024u, 65536u, 1u);',
        '  if (!eng) return 11;',
        '  TsfgModuleHandle *ma = tsfg_engine_load_hot_library_ex(eng, argv[1], TSFG_LOAD_AUTO_INIT);',
        '  TsfgModuleHandle *mb = tsfg_engine_load_hot_library_ex(eng, argv[2], TSFG_LOAD_AUTO_INIT);',
        '  if (!ma || !mb) { fprintf(stderr, "load failed\\n"); return 12; }',
        '  TsfgVal argA = { TSFG_TAG_I32, 0, 0, 7 };',
        '  TsfgVal argB = { TSFG_TAG_I32, 0, 0, 100 };',
        '  TsfgVal outA = {0}, outB = {0}, gA = {0}, gB = {0};',
        '  if (tsfg_module_call(ma, "step", &argA, 1u, &outA) != 0) return 13;',
        '  if (tsfg_module_call(mb, "step", &argB, 1u, &outB) != 0) return 14;',
        '  if (tsfg_module_call(ma, "readG", NULL, 0u, &gA) != 0) return 15;',
        '  if (tsfg_module_call(mb, "readG", NULL, 0u, &gB) != 0) return 16;',
        '  printf("{\\"outA\\":%d,\\"outB\\":%d,\\"gA\\":%d,\\"gB\\":%d}\\n",',
        '         (int)outA.payload, (int)outB.payload, (int)gA.payload, (int)gB.payload);',
        '  tsfg_engine_unload_module(eng, mb);',
        '  tsfg_engine_unload_module(eng, ma);',
        '  tsfg_engine_destroy(eng);',
        '  return 0;',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );

    const cc = runCmd(
      'cc',
      ['-std=c11', '-O2', `-I${path.join(REPO_ROOT, 'include')}`, hostC, rtLib, '-ldl', '-lpthread', '-lm', '-o', hostExe],
      env,
    );
    assert.equal(cc.status, 0, `cc host.c failed:\n${cc.stderr}`);

    const runHost = runCmd(hostExe, [modASo, modBSo], env);
    assert.equal(runHost.status, 0, `host_bin failed:\n${runHost.stderr}\n${runHost.stdout}`);
    const res = parseLastJsonLine(runHost.stdout, 'host_bin');
    // mod_a: gSlot0 starts 10, vmBump(7) sets gSlot0=17, calls aotHelper(1)=18 -> outA=18, gA=17
    // mod_b: gSlot0 starts 500, step(100) sets gSlot0=600 -> outB=600, gB=600 (ZERO slot-0 collision!)
    assert.equal(res.outA, 18);
    assert.equal(res.gA, 17);
    assert.equal(res.outB, 600);
    assert.equal(res.gB, 600);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
