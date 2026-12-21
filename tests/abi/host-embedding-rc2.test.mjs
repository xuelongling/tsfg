// SPDX-License-Identifier: MIT
// End-to-End Regression Suite for all 10 Host Embedding, FFI, Packaging & ABI Fixes (#1-#10).
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { isRuntimeArtifactStale } from '../../compiler/ts-driver.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveLldLinkExe,
  resolveLockedClosureDir,
  resolveRuntimeDll,
  resolveRuntimeLib,
  resolveTempDir,
  resolveWindowsSdkPaths,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';
import { loadLocalPackage } from '../../tooling/project/packager.mjs';

const ZIG_EXE = resolveZigExe();
const CLANG_CL = resolveClangClExe();
const LLD_LINK = resolveLldLinkExe();

function resolveCoreIrDllPath() {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const candidates = [
    process.env.TSFG_CORE_IR_DLL,
    process.env.TSFG_CORE_IR_LIB,
    path.join(buildRoot, 'mlir-sdk', 'bin', 'tsfg_core_ir.dll'),
    path.join(buildRoot, 'core-ir-unified', 'bin', 'tsfg_core_ir.dll'),
    path.join(REPO_ROOT, 'bin', 'tsfg_core_ir.dll'),
  ].filter(Boolean);
  return candidates.find((p) => existsSync(p)) ?? null;
}

function isTsfgcStale(exePath) {
  if (!existsSync(exePath)) return true;
  const binMtime = statSync(exePath).mtimeMs;
  const srcFiles = [
    'main.zig',
    'args.zig',
    'pkg-manager.zig',
    'pkg-deps.zig',
    'aot-linker.zig',
    'cmd-compile-run.zig',
    'frontend-client.zig',
  ];
  for (const name of srcFiles) {
    const p = path.join(REPO_ROOT, 'tooling', 'tsfgc', name);
    if (existsSync(p) && statSync(p).mtimeMs > binMtime) return true;
  }
  return isRuntimeArtifactStale(exePath);
}

function ensureFreshRuntimeArtifacts() {
  const rtLib = resolveRuntimeLib();
  const rtDll = resolveRuntimeDll();
  if (
    rtLib &&
    existsSync(rtLib) &&
    !isRuntimeArtifactStale(rtLib) &&
    rtDll &&
    existsSync(rtDll) &&
    !isRuntimeArtifactStale(rtDll)
  ) {
    return { runtimeLib: rtLib, runtimeDll: rtDll };
  }

  const outDir = path.join(resolveTempDir('tsfg-rc2-rt'), 'bin');
  const runtimeLib = path.join(outDir, 'tsfg_runtime.lib');
  const runtimeDll = path.join(outDir, 'tsfg_runtime.dll');
  if (
    existsSync(runtimeLib) &&
    !isRuntimeArtifactStale(runtimeLib) &&
    existsSync(runtimeDll) &&
    !isRuntimeArtifactStale(runtimeDll)
  ) {
    return { runtimeLib, runtimeDll };
  }

  const zigEnv = resolveZigCacheEnv();
  const res = spawnSync(
    ZIG_EXE,
    [
      'build',
      '-Dflat=true',
      '--release=safe',
      '--prefix',
      outDir,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ],
    {
      cwd: path.join(REPO_ROOT, 'runtime'),
      windowsHide: true,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
      env: zigEnv,
    },
  );
  assert.equal(res.status, 0, `zig build runtime failed:\n${res.stdout}\n${res.stderr}`);
  assert.ok(existsSync(runtimeLib), `missing built tsfg_runtime.lib at ${runtimeLib}`);
  assert.ok(existsSync(runtimeDll), `missing built tsfg_runtime.dll at ${runtimeDll}`);
  return { runtimeLib, runtimeDll };
}

function ensureFreshTsfgcExe() {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const candidates = [
    process.env.TSFGC_EXE,
    path.join(buildRoot, 'tsfgc', 'tsfgc.exe'),
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin', 'tsfgc.exe'),
  ].filter(Boolean);
  for (const c of candidates) {
    if (existsSync(c) && !isTsfgcStale(c)) return c;
  }

  const outDir = path.join(resolveTempDir('tsfg-rc2-cli'), 'bin');
  const cliExe = path.join(outDir, 'tsfgc.exe');
  if (existsSync(cliExe) && !isTsfgcStale(cliExe)) return cliExe;

  const zigEnv = resolveZigCacheEnv();
  const res = spawnSync(
    ZIG_EXE,
    [
      'build',
      '-Dflat=true',
      '--release=safe',
      '--prefix',
      outDir,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ],
    {
      cwd: path.join(REPO_ROOT, 'tooling', 'tsfgc'),
      windowsHide: true,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
      env: zigEnv,
    },
  );
  assert.equal(res.status, 0, `zig build tsfgc failed:\n${res.stdout}\n${res.stderr}`);
  assert.ok(existsSync(cliExe), `missing built tsfgc.exe at ${cliExe}`);
  return cliExe;
}

function buildTsfgcEnv(runtimeLib) {
  const feExe = resolveFrontendExe();
  const coreDll = resolveCoreIrDllPath();
  const coreExe = resolveCoreIrExe();
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const closureDir = resolveLockedClosureDir();
  const lldExe = resolveLldLinkExe();
  return {
    ...process.env,
    TSFG_BUILD_ROOT: buildRoot,
    TSFG_FRONTEND_EXE: feExe,
    TSFG_FRONTEND_NO_PIPE: '1',
    ...(coreDll ? { TSFG_CORE_IR_DLL: coreDll, TSFG_CORE_IR_LIB: coreDll } : {}),
    ...(coreExe && existsSync(coreExe) ? { TSFG_CORE_IR_EXE: coreExe } : {}),
    ...(runtimeLib ? { TSFG_RUNTIME_LIB: runtimeLib } : {}),
    ...(ZIG_EXE && existsSync(ZIG_EXE) ? { TSFG_LOCKED_ZIG: ZIG_EXE } : {}),
    ...(lldExe && existsSync(lldExe) ? { TSFG_LLD_LINK: lldExe, TSFG_LOCKED_LLVM: path.dirname(lldExe) } : {}),
    ...(closureDir ? { TSFG_CACHE_DIR: path.resolve(closureDir, '..', '..', '..') } : {}),
    TSFG_TEMP_DIR: resolveTempDir(),
  };
}

function runTsfgc(tsfgcExe, argv, env, cwd = REPO_ROOT) {
  return spawnSync(tsfgcExe, argv, {
    cwd,
    env,
    windowsHide: true,
    encoding: 'utf8',
    maxBuffer: 32 * 1024 * 1024,
  });
}

function parsePeExports(dllPath) {
  const buf = readFileSync(dllPath);
  const peOff = buf.readUInt32LE(0x3c);
  const numSections = buf.readUInt16LE(peOff + 6);
  const optSize = buf.readUInt16LE(peOff + 20);
  const optOff = peOff + 24;
  const magic = buf.readUInt16LE(optOff);
  const exportDirRva = buf.readUInt32LE(optOff + (magic === 0x20b ? 112 : 96));
  const sections = [];
  const secBase = optOff + optSize;
  for (let i = 0; i < numSections; i++) {
    const s = secBase + i * 40;
    sections.push({
      va: buf.readUInt32LE(s + 12),
      vsize: buf.readUInt32LE(s + 8),
      rawOff: buf.readUInt32LE(s + 20),
      rawSize: buf.readUInt32LE(s + 16),
    });
  }
  const rvaToOff = (rva) => {
    for (const s of sections) {
      if (rva >= s.va && rva < s.va + Math.max(s.vsize, s.rawSize)) {
        return s.rawOff + (rva - s.va);
      }
    }
    throw new Error(`RVA 0x${rva.toString(16)} outside PE sections`);
  };
  const expOff = rvaToOff(exportDirRva);
  const numNames = buf.readUInt32LE(expOff + 24);
  const namesRva = buf.readUInt32LE(expOff + 32);
  const namesOff = rvaToOff(namesRva);
  const names = [];
  for (let i = 0; i < numNames; i++) {
    const nameRva = buf.readUInt32LE(namesOff + i * 4);
    const off = rvaToOff(nameRva);
    let end = off;
    while (buf[end] !== 0) end++;
    names.push(buf.toString('ascii', off, end));
  }
  return names;
}

test('RC2 [#7/#8] C-ABI DLL Exports, CLI Help (--mode hot-dll/hot-so), and SDK Docs Parity', () => {
  const { runtimeLib, runtimeDll } = ensureFreshRuntimeArtifacts();
  const tsfgcExe = ensureFreshTsfgcExe();
  const env = buildTsfgcEnv(runtimeLib);

  // Verify all 7 new C-ABI exports exist in both tsfg_runtime.h and tsfg_runtime.dll
  const header = readFileSync(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), 'utf8');
  const dllExports = new Set(parsePeExports(runtimeDll));
  const newAbiExports = [
    'tsfg_module_find_export',
    'tsfg_module_call',
    'tsfg_rt_register_host_fn',
    'tsfg_rt_call_host_fn',
    'tsfg_engine_export_profile_json',
    'tsfg_engine_free_buffer',
    'tsfg_rt_string_copy_utf8_lossy',
  ];
  for (const sym of newAbiExports) {
    assert.ok(header.includes(sym), `include/tsfg_runtime.h missing ${sym}`);
    assert.ok(dllExports.has(sym), `tsfg_runtime.dll missing PE export ${sym}`);
  }

  // Verify #8: tsfgc help, tsfgc aot --help, tsfgc build --help, and docs/sdk/cli-and-project.md
  const helpRes = runTsfgc(tsfgcExe, ['help'], env);
  assert.equal(helpRes.status, 0, helpRes.stderr);
  assert.match(helpRes.stdout, /hot-dll/);
  assert.match(helpRes.stdout, /hot-so/);
  assert.match(helpRes.stdout, /tsfg_hot_bind_host_api/);

  const aotHelpRes = runTsfgc(tsfgcExe, ['aot', '--help'], env);
  assert.equal(aotHelpRes.status, 0, aotHelpRes.stderr);
  assert.match(aotHelpRes.stdout, /hot-dll/);
  assert.match(aotHelpRes.stdout, /hot-so/);
  assert.match(aotHelpRes.stdout, /tsfg_hot_bind_host_api/);

  const buildHelpRes = runTsfgc(tsfgcExe, ['build', '--help'], env);
  assert.equal(buildHelpRes.status, 0, buildHelpRes.stderr);
  assert.match(buildHelpRes.stdout, /hot-dll/);

  const cliDoc = readFileSync(path.join(REPO_ROOT, 'docs', 'sdk', 'cli-and-project.md'), 'utf8');
  assert.match(cliDoc, /hot-dll/);
  assert.match(cliDoc, /hot-so/);
  assert.match(cliDoc, /tsfg_hot_bind_host_api/);
});

test('RC2 [#9 Negative] Genuine ScratchSpan Escape Still Fails Statically with r03-scratch-escape', async () => {
  const { runtimeLib } = ensureFreshRuntimeArtifacts();
  const tsfgcExe = ensureFreshTsfgcExe();
  const env = buildTsfgcEnv(runtimeLib);

  const workDir = path.join(resolveTempDir('tsfg-rc2-neg9'), `run-${process.pid}-${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const badTs = path.join(workDir, 'escape_bad.ts');
    await writeFile(
      badTs,
      [
        'export function badEscape(): ScratchSpan<u8> {',
        '  return withScratch((arena: ScratchArena): ScratchSpan<u8> => {',
        '    return arena.allocSpan<u8>(4);',
        '  });',
        '}',
      ].join('\n') + '\n',
      'utf8',
    );
    const chk = runTsfgc(tsfgcExe, ['check', badTs], env);
    assert.notEqual(chk.status, 0, 'returning ScratchSpan from withScratch MUST fail');
    assert.match(`${chk.stdout}\n${chk.stderr}`, /r03-scratch-escape/);
  } finally {
    try {
      await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    } catch (err) {
      if (!err || (err.code !== 'EBUSY' && err.code !== 'EPERM' && err.code !== 'ENOTEMPTY')) throw err;
    }
  }
});

test('RC2 [#1-#10] Complete End-to-End VM + AOT hot-dll + Detached .tpkg + Self-Contained Static C Host Probe', async () => {
  const { runtimeLib } = ensureFreshRuntimeArtifacts();
  const tsfgcExe = ensureFreshTsfgcExe();
  const env = buildTsfgcEnv(runtimeLib);
  const winSdk = resolveWindowsSdkPaths();
  assert.ok(winSdk, 'MSVC/Windows SDK toolchain paths must resolve');

  const workDir = path.join(resolveTempDir('tsfg-rc2-e2e'), `run-${process.pid}-${Date.now()}`);
  const libDir = path.join(workDir, 'math_lib');
  const pkgOut1 = path.join(workDir, 'pkg_out_1');
  const pkgOut2 = path.join(workDir, 'pkg_out_2');
  const appDir = path.join(workDir, 'app_consumer');
  const appOut = path.join(workDir, 'app_out');
  const suiteDir = path.join(workDir, 'suite_dir');
  const hostDir = path.join(workDir, 'c_host');

  await mkdir(path.join(libDir, 'src', 'internal'), { recursive: true });
  await mkdir(path.join(appDir, 'src'), { recursive: true });
  await mkdir(suiteDir, { recursive: true });
  await mkdir(hostDir, { recursive: true });

  try {
    // -------------------------------------------------------------------------
    // #5: Build multi-file library .tpkg, check RF-01 determinism & pkg verify,
    //     delete library sources, then build & run consumer (VM .tbc + AOT hot-dll)
    // -------------------------------------------------------------------------
    await writeFile(
      path.join(libDir, 'src', 'internal', 'scale.ts'),
      'export function scalePair(a: i32, b: i32): i32 { return (a + b) * 3; }\n',
      'utf8',
    );
    await writeFile(
      path.join(libDir, 'src', 'index.ts'),
      [
        'import { scalePair } from "./internal/scale";',
        'export function computeScaled(a: i32, b: i32): i32 {',
        '  return scalePair(a, b) + 2;',
        '}',
        'export class Accumulator {',
        '  total: i32;',
        '  constructor(seed: i32) {',
        '    this.total = seed;',
        '  }',
        '  add(delta: i32): i32 {',
        '    this.total = this.total + delta;',
        '    return this.total;',
        '  }',
        '  value(): i32 {',
        '    return this.total;',
        '  }',
        '}',
      ].join('\n') + '\n',
      'utf8',
    );
    await writeFile(
      path.join(libDir, 'tsfg.project.json'),
      JSON.stringify({
        name: 'math_lib',
        version: '1.0.0',
        entries: ['src/index.ts'],
        entryFile: 'src/index.ts',
        entryFunction: 'computeScaled',
      }, null, 2) + '\n',
      'utf8',
    );

    const bLib1 = runTsfgc(tsfgcExe, ['build', libDir, '--out', pkgOut1, '--clean'], env);
    assert.equal(bLib1.status, 0, `build math_lib #1 failed:\n${bLib1.stdout}\n${bLib1.stderr}`);
    const bLib2 = runTsfgc(tsfgcExe, ['build', libDir, '--out', pkgOut2, '--clean'], env);
    assert.equal(bLib2.status, 0, `build math_lib #2 failed:\n${bLib2.stdout}\n${bLib2.stderr}`);

    const tpkgPath = path.join(pkgOut1, 'math_lib.tpkg');
    const tpkgBytes1 = await readFile(tpkgPath);
    const tpkgBytes2 = await readFile(path.join(pkgOut2, 'math_lib.tpkg'));
    assert.equal(Buffer.compare(tpkgBytes1, tpkgBytes2), 0, '#5 RF-01: .tpkg MUST be byte-identical across clean builds');

    const pkgVerify = runTsfgc(tsfgcExe, ['pkg', 'verify', tpkgPath], env);
    assert.equal(pkgVerify.status, 0, `tsfgc pkg verify failed:\n${pkgVerify.stdout}\n${pkgVerify.stderr}`);
    const verifyJson = JSON.parse(pkgVerify.stdout.trim());
    assert.equal(verifyJson.status, 'ok');
    assert.equal(verifyJson.package.sourceModuleCount, 2);

    // JS packager parity verification
    const jsLoaded = loadLocalPackage(tpkgBytes1);
    assert.equal(jsLoaded.name, 'math_lib');
    assert.equal(jsLoaded.entryModule, 'src/index.ts');
    assert.equal(jsLoaded.sourceModules.length, 2);

    // Delete original library sources completely to prove detached consumption
    await rm(libDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    assert.equal(existsSync(libDir), false);

    // Build consumer project importing function & class from detached math_lib.tpkg
    const appMainTs = path.join(appDir, 'src', 'main.ts');
    await writeFile(
      appMainTs,
      [
        'import { computeScaled, Accumulator } from "math_lib";',
        'export function runConsumer(x: i32): i32 {',
        '  const scaled: i32 = computeScaled(x, 3);',
        '  const acc: Accumulator = new Accumulator(scaled);',
        '  acc.add(5);',
        '  acc.add(x);',
        '  return acc.value();',
        '}',
      ].join('\n') + '\n',
      'utf8',
    );
    await writeFile(
      path.join(appDir, 'tsfg.project.json'),
      JSON.stringify({
        name: 'app_consumer',
        version: '1.0.0',
        entries: ['src/main.ts'],
        entryFile: 'src/main.ts',
        entryFunction: 'runConsumer',
        dependencies: [
          { name: 'math_lib', path: tpkgPath },
        ],
      }, null, 2) + '\n',
      'utf8',
    );

    const bApp = runTsfgc(tsfgcExe, ['build', appDir, '--out', appOut, '--aot', '--mode', 'hot-dll', '--clean'], env);
    assert.equal(bApp.status, 0, `#5 build app_consumer failed:\n${bApp.stdout}\n${bApp.stderr}`);
    const appTbc = path.join(appOut, 'app_consumer.tbc');
    const appHotDll = path.join(appOut, 'app_consumer.dll');
    assert.ok(existsSync(appTbc), `missing consumer .tbc at ${appTbc}`);
    assert.ok(existsSync(appHotDll), `missing consumer hot-dll at ${appHotDll}`);

    // Direct `tsfgc run` on consumer entry auto-discovers tsfg.project.json and links .tpkg!
    // For x = 7: computeScaled(7, 3) = (7 + 3) * 3 + 2 = 32; acc = 32 + 5 + 7 = 44.
    const runAppCli = runTsfgc(tsfgcExe, ['run', appMainTs, '--entry', 'runConsumer', '--args', '7'], env);
    assert.equal(runAppCli.status, 0, `#5 tsfgc run app_consumer failed:\n${runAppCli.stdout}\n${runAppCli.stderr}`);
    assert.equal(JSON.parse(runAppCli.stdout.trim()).i32, 44);

    // Direct `tsfgc aot --mode hot-dll` also auto-discovers tsfg.project.json and exports tsfg_hot_bind_host_api!
    const standaloneHotDll = path.join(appOut, 'standalone_consumer_hot.dll');
    const aotAppCli = runTsfgc(tsfgcExe, ['aot', appMainTs, '--entry', 'runConsumer', '--mode', 'hot-dll', '--out', standaloneHotDll], env);
    assert.equal(aotAppCli.status, 0, `#5/#8 tsfgc aot --mode hot-dll failed:\n${aotAppCli.stdout}\n${aotAppCli.stderr}`);
    const hotExports = new Set(parsePeExports(standaloneHotDll));
    assert.ok(hotExports.has('tsfg_hot_bind_host_api'), '#8 hot-dll MUST export tsfg_hot_bind_host_api');
    assert.ok(hotExports.has('tsfg_hot_export_runConsumer'), '#5 hot-dll MUST export tsfg_hot_export_runConsumer');

    // -------------------------------------------------------------------------
    // Build host_suite.ts covering #1, #2, #3, #4, #6, #9 to BOTH .tbc & hot-dll
    // -------------------------------------------------------------------------
    const suiteTs = path.join(suiteDir, 'host_suite.ts');
    await writeFile(
      suiteTs,
      [
        'declare function hostAdd(a: i32, b: i32): i32;',
        'declare function hostStrLenPlus(s: string, bonus: i32): i32;',
        'declare function hostSumArray(arr: i32[]): i32;',
        'declare function hostUnregistered(x: i32): i32;',
        'declare function hostReadScratch(buf: ReadScratchSpan<u8>, len: u32): u32;',
        '',
        'export function runCallbacks(cb: (x: i32) => i32, count: i32): i32 {',
        '  let acc: i32 = 0;',
        '  for (let i: i32 = 0; i < count; i++) {',
        '    acc = acc + cb(i);',
        '  }',
        '  return acc;',
        '}',
        '',
        'export function runFfi(a: i32, b: i32, label: string): i32 {',
        '  const nums: i32[] = [a, b, 10];',
        '  return hostAdd(a, b) + hostStrLenPlus(label, 5) + hostSumArray(nums);',
        '}',
        '',
        'export function callMissing(x: i32): i32 {',
        '  return hostUnregistered(x);',
        '}',
        '',
        'export function burnFuel(iters: i32, seed: i32): i32 {',
        '  let acc: i32 = seed;',
        '  for (let i: i32 = 0; i < iters; i++) {',
        '    acc = acc + 1;',
        '  }',
        '  return acc;',
        '}',
        '',
        'export function divBy(a: i32, b: i32): i32 {',
        '  return a / b;',
        '}',
        '',
        'export function oob(idx: i32, _unused: i32): i32 {',
        '  const arr: i32[] = [11, 22];',
        '  return arr[idx];',
        '}',
        '',
        'export function throwVal(code: i32, _unused: i32): i32 {',
        '  throw code;',
        '}',
        '',
        'export function multiArgs(n: i32, f: f64, s: string, flag: bool, cb: (v: i32) => i32): i32 {',
        '  const bonus: i32 = flag ? 100 : 0;',
        '  const base: i32 = n + toI32(f) + toI32(s.length) + bonus;',
        '  return cb(base);',
        '}',
        '',
        'export function runScratchFfi(seed: u8): u32 {',
        '  return withScratch((arena: ScratchArena): u32 => {',
        '    const span: ScratchSpan<u8> = arena.allocSpan<u8>(4);',
        '    span[0] = seed;',
        '    span[1] = (seed + 1) as u8;',
        '    span[2] = (seed + 2) as u8;',
        '    span[3] = (seed + 3) as u8;',
        '    return hostReadScratch(span, span.length);',
        '  });',
        '}',
      ].join('\n') + '\n',
      'utf8',
    );

    const suiteTbc = path.join(suiteDir, 'host_suite.tbc');
    const suiteHotDll = path.join(suiteDir, 'host_suite_hot.dll');

    const emitTbc = runTsfgc(tsfgcExe, ['--ts', suiteTs, '--emit', 'r05-bytecode', '--out', suiteTbc], env);
    assert.equal(emitTbc.status, 0, `emit host_suite.tbc failed:\n${emitTbc.stdout}\n${emitTbc.stderr}`);
    assert.ok(existsSync(suiteTbc), `missing ${suiteTbc}`);

    const emitHot = runTsfgc(tsfgcExe, ['aot', suiteTs, '--entry', 'runCallbacks', '--mode', 'hot-dll', '--out', suiteHotDll], env);
    assert.equal(emitHot.status, 0, `emit host_suite_hot.dll failed:\n${emitHot.stdout}\n${emitHot.stderr}`);
    assert.ok(existsSync(suiteHotDll), `missing ${suiteHotDll}`);

    // -------------------------------------------------------------------------
    // Compile & link REAL Windows x64 C11 Host WITHOUT clang_rt.builtins (#7)!
    // -------------------------------------------------------------------------
    const cSource = `/* SPDX-License-Identifier: MIT */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "tsfg_runtime.h"

_Static_assert(TSFG_RUNTIME_ABI_VERSION == 1u, "ABI version must be 1");
_Static_assert(TSFG_HOST_API_ABI_VERSION == 1u, "HostApi ABI version must be 1");
_Static_assert(offsetof(TsfgHostApi, call_host_fn) == 784u, "call_host_fn must sit at offset 784");
_Static_assert(sizeof(TsfgHostApi) >= 792u, "TsfgHostApi must be >= 792 bytes (ABI v1 backward-compatible tail)");

typedef int32_t (*BindHostApiFn)(const TsfgHostApi* api);
typedef void (*BindCellMapFn)(const uint32_t* map, uint32_t count);
typedef uint32_t (*ModFnCountFn)(void);
typedef TsfgHotNativeFn (*ModGetFnFn)(uint32_t idx);

static TsfgVal mk_i32(int32_t v) {
  TsfgVal x = { TSFG_TAG_I32, 0, 0, (uint64_t)(uint32_t)v };
  return x;
}
static TsfgVal mk_u32(uint32_t v) {
  TsfgVal x = { TSFG_TAG_U32, 0, 0, (uint64_t)v };
  return x;
}
static TsfgVal mk_f64(double d) {
  uint64_t bits = 0;
  memcpy(&bits, &d, sizeof(bits));
  TsfgVal x = { TSFG_TAG_F64, 0, 0, bits };
  return x;
}
static TsfgVal mk_bool(int b) {
  TsfgVal x = { TSFG_TAG_BOOL, 0, 0, b ? 1ULL : 0ULL };
  return x;
}
static TsfgVal mk_str(TsfgEngineHandle eng, const char* ascii) {
  size_t n = strlen(ascii);
  uint16_t buf[64];
  for (size_t i = 0; i < n && i < 64; i++) buf[i] = (uint16_t)(unsigned char)ascii[i];
  void* s = tsfg_rt_alloc_string_u16(eng, buf, (uint32_t)n);
  TsfgVal x = { TSFG_TAG_STRING, 0, 0, (uint64_t)(uintptr_t)s };
  return x;
}

static uint8_t* read_file_all(const char* p, size_t* out_len) {
  FILE* f = fopen(p, "rb");
  if (!f) return NULL;
  fseek(f, 0, SEEK_END);
  long sz = ftell(f);
  fseek(f, 0, SEEK_SET);
  if (sz <= 0) { fclose(f); return NULL; }
  uint8_t* buf = (uint8_t*)malloc((size_t)sz);
  if (!buf) { fclose(f); return NULL; }
  size_t got = fread(buf, 1, (size_t)sz, f);
  fclose(f);
  if (got != (size_t)sz) { free(buf); return NULL; }
  *out_len = (size_t)sz;
  return buf;
}

static TsfgHostApi build_host_api(void) {
  TsfgHostApi api = {
    TSFG_HOST_API_ABI_VERSION,
    (uint32_t)sizeof(TsfgHostApi),
    tsfg_rt_reset_call,
    tsfg_rt_get_fuel,
    tsfg_rt_fuel_step,
    tsfg_rt_set_trap,
    tsfg_rt_get_trap,
    tsfg_rt_throw,
    tsfg_rt_has_exc,
    tsfg_rt_take_exc,
    tsfg_rt_push_shadow_frame,
    tsfg_rt_pop_shadow_frame,
    tsfg_rt_gc_safepoint,
    tsfg_rt_alloc_obj,
    tsfg_rt_obj_type_id,
    tsfg_rt_obj_get_scalar,
    tsfg_rt_obj_set_scalar,
    tsfg_rt_obj_get_ref,
    tsfg_rt_obj_set_ref,
    tsfg_rt_alloc_array,
    tsfg_rt_array_len,
    tsfg_rt_array_get,
    tsfg_rt_array_set,
    tsfg_rt_array_push,
    tsfg_rt_array_pop,
    tsfg_rt_array_resize,
    tsfg_rt_alloc_span,
    tsfg_rt_span_release,
    tsfg_rt_span_len,
    tsfg_rt_span_get,
    tsfg_rt_span_set,
    tsfg_rt_alloc_string_u16,
    tsfg_rt_string_len,
    tsfg_rt_string_char_code_at,
    tsfg_rt_string_concat,
    tsfg_rt_string_slice,
    tsfg_rt_string_to_strict_view,
    tsfg_rt_val_to_string_parts,
    tsfg_rt_alloc_env,
    tsfg_rt_alloc_closure,
    tsfg_rt_alloc_map,
    tsfg_rt_map_get,
    tsfg_rt_map_set,
    tsfg_rt_map_has,
    tsfg_rt_map_delete,
    tsfg_rt_map_size,
    tsfg_rt_alloc_set,
    tsfg_rt_set_add,
    tsfg_rt_set_has,
    tsfg_rt_set_delete,
    tsfg_rt_set_size,
    tsfg_rt_global_get,
    tsfg_rt_global_set,
    tsfg_rt_div_i32,
    tsfg_rt_rem_i32,
    tsfg_rt_div_i64,
    tsfg_rt_rem_i64,
    tsfg_rt_shift_check,
    tsfg_rt_register_hot_native,
    tsfg_rt_register_dynamic_hot_fn,
    tsfg_rt_call_hot,
    tsfg_rt_map_clear,
    tsfg_rt_set_clear,
    tsfg_rt_enter_nested_budget,
    tsfg_rt_leave_nested_budget,
    tsfg_rt_call_hot_local,
    tsfg_rt_string_to_case,
    tsfg_rt_console_write,
    tsfg_rt_string_view_byte_len,
    tsfg_rt_string_view_byte_at,
    tsfg_rt_string_to_lossy_view,
    tsfg_rt_map_entries,
    tsfg_rt_set_values,
    tsfg_rt_round_f16,
    tsfg_rt_f16_to_u16_bits,
    tsfg_rt_u16_bits_to_f16,
    tsfg_rt_arena_mark,
    tsfg_rt_arena_rewind,
    tsfg_rt_arena_reset,
    tsfg_rt_arena_used_bytes,
    tsfg_rt_arena_peak_bytes,
    tsfg_rt_arena_alloc_span,
    tsfg_rt_arena_span_get,
    tsfg_rt_arena_span_set,
    tsfg_rt_span_is_mutable,
    tsfg_rt_span_get_unchecked,
    tsfg_rt_span_set_unchecked,
    tsfg_rt_scratch_mark_gen,
    tsfg_rt_scratch_rewind_gen,
    tsfg_rt_scratch_alloc_span_h,
    tsfg_rt_scratch_alloc_read_span_h,
    tsfg_rt_scratch_span_len_h,
    tsfg_rt_scratch_span_get_h,
    tsfg_rt_scratch_span_set_h,
    tsfg_rt_vec_op,
    tsfg_rt_vec_field_get,
    tsfg_rt_byte_view_new,
    tsfg_rt_byte_view_release,
    tsfg_rt_byte_op,
    tsfg_rt_call_host_fn,
    tsfg_rt_scratch_write_op,
    tsfg_rt_record_aot_frame,
    tsfg_rt_alloc_byte_array,
    tsfg_rt_alloc_packed_array
  };
  return api;
}

static HMODULE load_and_bind_hot_dll(TsfgEngineHandle eng, const TsfgHostApi* api, const char* path) {
  HMODULE h = LoadLibraryA(path);
  if (!h) return NULL;
  BindHostApiFn bind_api = (BindHostApiFn)GetProcAddress(h, "tsfg_hot_bind_host_api");
  if (!bind_api || bind_api(api) != 0) { FreeLibrary(h); return NULL; }
  ModFnCountFn fn_cnt = (ModFnCountFn)GetProcAddress(h, "tsfg_hot_module_fn_count");
  ModGetFnFn get_fn = (ModGetFnFn)GetProcAddress(h, "tsfg_hot_module_get_fn");
  BindCellMapFn bind_map = (BindCellMapFn)GetProcAddress(h, "tsfg_hot_bind_cell_map");
  if (fn_cnt && get_fn && bind_map) {
    uint32_t cnt = fn_cnt();
    if (cnt > 0 && cnt <= 2048u) {
      uint32_t map[2048];
      for (uint32_t i = 0; i < cnt; i++) {
        TsfgHotNativeFn fp = get_fn(i);
        map[i] = fp ? tsfg_rt_register_dynamic_hot_fn(eng, fp) : 0u;
      }
      bind_map(map, cnt);
    }
  }
  return h;
}

/* Host callbacks */
static int32_t cb_inc_by_one(TsfgEngineHandle eng, void* env, const TsfgVal* args, uint32_t argc, TsfgVal* out) {
  (void)eng; (void)env;
  int32_t x = (argc >= 1) ? (int32_t)(uint32_t)args[0].payload : 0;
  *out = mk_i32(x + 1);
  return 0;
}

static int32_t cb_double(TsfgEngineHandle eng, void* env, const TsfgVal* args, uint32_t argc, TsfgVal* out) {
  (void)eng; (void)env;
  int32_t x = (argc >= 1) ? (int32_t)(uint32_t)args[0].payload : 0;
  *out = mk_i32(x * 2);
  return 0;
}

static int32_t host_add_fn(TsfgEngineHandle eng, void* env, const TsfgVal* args, uint32_t argc, TsfgVal* out) {
  (void)eng; (void)env;
  int32_t a = (argc >= 1) ? (int32_t)(uint32_t)args[0].payload : 0;
  int32_t b = (argc >= 2) ? (int32_t)(uint32_t)args[1].payload : 0;
  *out = mk_i32(a + b);
  return 0;
}

static int32_t host_str_len_plus_fn(TsfgEngineHandle eng, void* env, const TsfgVal* args, uint32_t argc, TsfgVal* out) {
  (void)eng; (void)env;
  void* s = (argc >= 1 && args[0].tag == TSFG_TAG_STRING) ? (void*)(uintptr_t)args[0].payload : NULL;
  int32_t bonus = (argc >= 2) ? (int32_t)(uint32_t)args[1].payload : 0;
  uint32_t slen = s ? tsfg_rt_string_len(s) : 0u;
  *out = mk_i32((int32_t)slen + bonus);
  return 0;
}

static int32_t host_sum_array_fn(TsfgEngineHandle eng, void* env, const TsfgVal* args, uint32_t argc, TsfgVal* out) {
  (void)env;
  void* arr = (argc >= 1 && args[0].tag == TSFG_TAG_ARRAY) ? (void*)(uintptr_t)args[0].payload : NULL;
  uint32_t n = arr ? tsfg_rt_array_len(arr) : 0u;
  int32_t sum = 0;
  for (uint32_t i = 0; i < n; i++) {
    TsfgVal el = tsfg_rt_array_get(eng, arr, i);
    sum += (int32_t)(uint32_t)el.payload;
  }
  *out = mk_i32(sum);
  return 0;
}

static int32_t host_read_scratch_fn(TsfgEngineHandle eng, void* env, const TsfgVal* args, uint32_t argc, TsfgVal* out) {
  (void)env;
  if (argc < 2 || args[0].tag != TSFG_TAG_SCRATCH_SPAN) {
    tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);
    return TSFG_TRAP_INVALID_HANDLE;
  }
  uint64_t span_h = args[0].payload;
  uint32_t len = (uint32_t)args[1].payload;
  uint32_t actual_len = tsfg_rt_scratch_span_len_h(eng, span_h);
  if (actual_len < len) len = actual_len;
  uint32_t sum = 0;
  for (uint32_t i = 0; i < len; i++) {
    TsfgVal el = { 0, 0, 0, 0 };
    tsfg_rt_scratch_span_get_h(eng, span_h, i, &el);
    sum += (uint32_t)(el.payload & 0xFFu);
  }
  *out = mk_u32(sum);
  return 0;
}

int main(int argc, char** argv) {
  if (argc < 5) {
    fprintf(stderr, "usage: host_rc2_probe <suite.tbc> <suite_hot.dll> <app.tbc> <app_hot.dll>\\n");
    return 1;
  }
  const char* suite_tbc_path = argv[1];
  const char* suite_dll_path = argv[2];
  const char* app_tbc_path = argv[3];
  const char* app_dll_path = argv[4];

  TsfgEngineHandle eng = tsfg_engine_create(16u * 1024u * 1024u, 1024u * 1024u, 1u);
  if (!eng) return 10;

  /* #7: Exercise compiler-rt builtins directly inside self-contained tsfg_runtime.lib */
  float f16_val = tsfg_rt_round_f16(1.5);
  uint32_t f16_bits = tsfg_rt_f16_to_u16_bits(f16_val);
  float f16_back = tsfg_rt_u16_bits_to_f16(f16_bits);
  tsfg_rt_reset_call(eng, 100000u, 64u);
  int64_t div64_ok = tsfg_rt_div_i64(eng, 84, 2);
  if (f16_back != 1.5f || div64_ok != 42) return 11;

  /* Register #2 and #9 host FFI functions */
  if (tsfg_rt_register_host_fn(eng, "hostAdd", host_add_fn) != 0) return 12;
  if (tsfg_rt_register_host_fn(eng, "hostStrLenPlus", host_str_len_plus_fn) != 0) return 13;
  if (tsfg_rt_register_host_fn(eng, "hostSumArray", host_sum_array_fn) != 0) return 14;
  if (tsfg_rt_register_host_fn(eng, "hostReadScratch", host_read_scratch_fn) != 0) return 15;

  size_t suite_tbc_len = 0, app_tbc_len = 0;
  uint8_t* suite_tbc_bytes = read_file_all(suite_tbc_path, &suite_tbc_len);
  uint8_t* app_tbc_bytes = read_file_all(app_tbc_path, &app_tbc_len);
  if (!suite_tbc_bytes || !app_tbc_bytes) return 16;

  TsfgModuleHandle suite_mod = tsfg_engine_load_module(eng, suite_tbc_bytes, suite_tbc_len);
  TsfgModuleHandle app_mod = tsfg_engine_load_module(eng, app_tbc_bytes, app_tbc_len);
  if (!suite_mod || !app_mod) return 17;

  TsfgHostApi host_api = build_host_api();
  HMODULE suite_dll = load_and_bind_hot_dll(eng, &host_api, suite_dll_path);
  HMODULE app_dll = load_and_bind_hot_dll(eng, &host_api, app_dll_path);
  if (!suite_dll || !app_dll) return 18;

  TsfgHotNativeFn aot_run_callbacks = (TsfgHotNativeFn)GetProcAddress(suite_dll, "tsfg_hot_export_runCallbacks");
  TsfgHotNativeFn aot_run_ffi = (TsfgHotNativeFn)GetProcAddress(suite_dll, "tsfg_hot_export_runFfi");
  TsfgHotNativeFn aot_call_missing = (TsfgHotNativeFn)GetProcAddress(suite_dll, "tsfg_hot_export_callMissing");
  TsfgHotNativeFn aot_run_scratch = (TsfgHotNativeFn)GetProcAddress(suite_dll, "tsfg_hot_export_runScratchFfi");
  TsfgHotNativeFn aot_run_consumer = (TsfgHotNativeFn)GetProcAddress(app_dll, "tsfg_hot_export_runConsumer");
  if (!aot_run_callbacks || !aot_run_ffi || !aot_call_missing || !aot_run_scratch || !aot_run_consumer) return 19;

  /* --- #1: 100x dynamic native hot callback inside active AOT call (0 r01-t-depth) --- */
  uint32_t dyn_inc_id = tsfg_rt_register_dynamic_hot_fn(eng, cb_inc_by_one);
  void* dyn_cl1 = tsfg_rt_alloc_closure(eng, dyn_inc_id, NULL);
  TsfgVal cb_arg1 = { TSFG_TAG_CLOSURE, 0, dyn_inc_id, (uint64_t)(uintptr_t)dyn_cl1 };
  TsfgVal f1_args1[2] = { cb_arg1, mk_i32(100) };
  TsfgVal f1_out1 = { 0, 0, 0, 0 };
  TsfgVal f1_out2 = { 0, 0, 0, 0 };
  tsfg_rt_reset_call(eng, 100000u, 64u);
  int32_t f1_rc1 = aot_run_callbacks(eng, NULL, f1_args1, 2u, &f1_out1);
  int32_t f1_trap1 = tsfg_rt_get_trap(eng);
  /* Second call WITHOUT resetting max_depth proves max_depth was not permanently shrunk */
  void* dyn_cl2 = tsfg_rt_alloc_closure(eng, dyn_inc_id, NULL);
  TsfgVal cb_arg2 = { TSFG_TAG_CLOSURE, 0, dyn_inc_id, (uint64_t)(uintptr_t)dyn_cl2 };
  TsfgVal f1_args2[2] = { cb_arg2, mk_i32(100) };
  int32_t f1_rc2 = aot_run_callbacks(eng, NULL, f1_args2, 2u, &f1_out2);
  int32_t f1_trap2 = tsfg_rt_get_trap(eng);
  /* sum_{i=0..99} (i+1) = 5050 */
  int32_t f1_val1 = (int32_t)(uint32_t)f1_out1.payload;
  int32_t f1_val2 = (int32_t)(uint32_t)f1_out2.payload;

  /* --- #2: declare function host FFI in BOTH VM (.tbc) and AOT (hot-dll) + unregistered trap --- */
  TsfgVal ffi_args_vm[3] = { mk_i32(10), mk_i32(20), mk_str(eng, "hello") };
  TsfgVal f2_vm_out = { 0, 0, 0, 0 };
  tsfg_rt_reset_call(eng, 100000u, 64u);
  int32_t f2_vm_rc = tsfg_module_call(suite_mod, "runFfi", ffi_args_vm, 3u, &f2_vm_out);
  int32_t f2_vm_trap = tsfg_rt_get_trap(eng);

  TsfgVal ffi_args_aot[3] = { mk_i32(10), mk_i32(20), mk_str(eng, "hello") };
  TsfgVal f2_aot_out = { 0, 0, 0, 0 };
  tsfg_rt_reset_call(eng, 100000u, 64u);
  int32_t f2_aot_rc = aot_run_ffi(eng, NULL, ffi_args_aot, 3u, &f2_aot_out);
  int32_t f2_aot_trap = tsfg_rt_get_trap(eng);

  TsfgVal miss_arg[1] = { mk_i32(7) };
  TsfgVal miss_out = { 0, 0, 0, 0 };
  tsfg_rt_reset_call(eng, 100000u, 64u);
  int32_t f2_vm_miss_rc = tsfg_module_call(suite_mod, "callMissing", miss_arg, 1u, &miss_out);
  int32_t f2_vm_miss_trap = tsfg_rt_get_trap(eng);

  tsfg_rt_reset_call(eng, 100000u, 64u);
  int32_t f2_aot_miss_rc = aot_call_missing(eng, NULL, miss_arg, 1u, &miss_out);
  int32_t f2_aot_miss_trap = tsfg_rt_get_trap(eng);

  /* --- #3: tsfg_rt_reset_call fuel (>4097) + exact traps & exceptions from tsfg_module_eval_i32 --- */
  uint32_t fn_burn = 0, fn_div = 0, fn_oob = 0, fn_throw = 0;
  if (tsfg_module_find_export(suite_mod, "burnFuel", &fn_burn) != 0) return 30;
  if (tsfg_module_find_export(suite_mod, "divBy", &fn_div) != 0) return 31;
  if (tsfg_module_find_export(suite_mod, "oob", &fn_oob) != 0) return 32;
  if (tsfg_module_find_export(suite_mod, "throwVal", &fn_throw) != 0) return 33;

  int32_t f3_big_out = 0;
  tsfg_rt_reset_call(eng, 50000u, 64u);
  int32_t f3_big_rc = tsfg_module_eval_i32(suite_mod, fn_burn, 8000, 7, &f3_big_out);
  int32_t f3_big_trap = tsfg_rt_get_trap(eng);

  int32_t f3_low_out = 0;
  tsfg_rt_reset_call(eng, 100u, 64u);
  int32_t f3_low_rc = tsfg_module_eval_i32(suite_mod, fn_burn, 8000, 0, &f3_low_out);
  int32_t f3_fuel_trap = tsfg_rt_get_trap(eng);

  int32_t tmp_i32 = 0;
  tsfg_rt_reset_call(eng, 10000u, 64u);
  (void)tsfg_module_eval_i32(suite_mod, fn_div, 10, 0, &tmp_i32);
  int32_t f3_div_trap = tsfg_rt_get_trap(eng);

  tsfg_rt_reset_call(eng, 10000u, 64u);
  (void)tsfg_module_eval_i32(suite_mod, fn_oob, 9, 0, &tmp_i32);
  int32_t f3_bounds_trap = tsfg_rt_get_trap(eng);

  tsfg_rt_reset_call(eng, 10000u, 64u);
  (void)tsfg_module_eval_i32(suite_mod, fn_throw, 777, 0, &tmp_i32);
  int32_t f3_has_exc = tsfg_rt_has_exc(eng);
  TsfgVal f3_exc_val = tsfg_rt_take_exc(eng);

  /* --- #4: tsfg_module_find_export + tsfg_module_call multi-type args + VM hot_dispatch_hook --- */
  uint32_t dummy_idx = 0;
  int32_t f4_missing_rc = tsfg_module_find_export(suite_mod, "noSuchExport", &dummy_idx);
  if (tsfg_rt_register_hot_native(eng, 9001u, cb_double) != 0) return 40;
  void* hot_cl = tsfg_rt_alloc_closure(eng, 9001u, NULL);
  TsfgVal f4_args[5] = {
    mk_i32(7),
    mk_f64(3.5),
    mk_str(eng, "abc"),
    mk_bool(1),
    { TSFG_TAG_CLOSURE, 0, 9001u, (uint64_t)(uintptr_t)hot_cl }
  };
  TsfgVal f4_out = { 0, 0, 0, 0 };
  tsfg_rt_reset_call(eng, 100000u, 64u);
  int32_t f4_rc = tsfg_module_call(suite_mod, "multiArgs", f4_args, 5u, &f4_out);
  int32_t f4_trap = tsfg_rt_get_trap(eng);

  /* --- #5: Detached .tpkg consumer executed in BOTH VM (.tbc) & AOT (hot-dll) --- */
  TsfgVal f5_args[1] = { mk_i32(7) };
  TsfgVal f5_vm_out = { 0, 0, 0, 0 };
  TsfgVal f5_aot_out = { 0, 0, 0, 0 };
  tsfg_rt_reset_call(eng, 100000u, 64u);
  int32_t f5_vm_rc = tsfg_module_call(app_mod, "runConsumer", f5_args, 1u, &f5_vm_out);
  tsfg_rt_reset_call(eng, 100000u, 64u);
  int32_t f5_aot_rc = aot_run_consumer(eng, NULL, f5_args, 1u, &f5_aot_out);

  /* --- #6: Profiler Chrome Trace JSON export + free_buffer --- */
  tsfg_engine_enable_profiling(eng, 1u);
  TsfgVal prof_args[2] = { mk_i32(20), mk_i32(1) };
  TsfgVal prof_out = { 0, 0, 0, 0 };
  tsfg_rt_reset_call(eng, 100000u, 64u);
  (void)tsfg_module_call(suite_mod, "burnFuel", prof_args, 2u, &prof_out);
  char* prof_json = NULL;
  size_t prof_len = 0;
  int32_t f6_rc = tsfg_engine_export_profile_json(eng, &prof_json, &prof_len);
  int32_t f6_has_events = 0;
  int32_t f6_nul_ok = 0;
  if (f6_rc == 0 && prof_json && prof_len > 0) {
    f6_nul_ok = (prof_json[prof_len] == '\\0') ? 1 : 0;
    if (strstr(prof_json, "\\"traceEvents\\"") != NULL && strstr(prof_json, "\\"ph\\"") != NULL) {
      f6_has_events = 1;
    }
    tsfg_engine_free_buffer(eng, prof_json, prof_len);
  }
  tsfg_engine_enable_profiling(eng, 0u);

  /* --- #9: withScratch ReadScratchSpan<u8> -> declare function with gcAllocDelta == 0 in VM & AOT --- */
  TsfgVal f9_args[1] = { mk_u32(10u) };
  TsfgVal f9_vm_out = { 0, 0, 0, 0 };
  TsfgVal f9_aot_out = { 0, 0, 0, 0 };
  tsfg_rt_reset_call(eng, 100000u, 64u);
  uint64_t gc0_vm = tsfg_rt_gc_alloc_count(eng);
  int32_t f9_vm_rc = tsfg_module_call(suite_mod, "runScratchFfi", f9_args, 1u, &f9_vm_out);
  uint64_t gc_delta_vm = tsfg_rt_gc_alloc_count(eng) - gc0_vm;
  int32_t f9_vm_trap = tsfg_rt_get_trap(eng);

  tsfg_rt_reset_call(eng, 100000u, 64u);
  uint64_t gc0_aot = tsfg_rt_gc_alloc_count(eng);
  int32_t f9_aot_rc = aot_run_scratch(eng, NULL, f9_args, 1u, &f9_aot_out);
  uint64_t gc_delta_aot = tsfg_rt_gc_alloc_count(eng) - gc0_aot;
  int32_t f9_aot_trap = tsfg_rt_get_trap(eng);

  /* --- #10: tsfg_rt_string_copy_utf8_lossy on lone UTF-16 surrogate -> U+FFFD, 0 trap, 0 GC --- */
  const uint16_t lone_units[3] = { (uint16_t)'A', 0xD800u, (uint16_t)'B' };
  void* lone_str = tsfg_rt_alloc_string_u16(eng, lone_units, 3u);
  tsfg_rt_reset_call(eng, 100000u, 64u);
  uint64_t gc0_lossy = tsfg_rt_gc_alloc_count(eng);
  size_t lossy_need = tsfg_rt_string_copy_utf8_lossy(lone_str, NULL, 0u);
  uint8_t lossy_buf[16];
  memset(lossy_buf, 0xCC, sizeof(lossy_buf));
  size_t lossy_got = tsfg_rt_string_copy_utf8_lossy(lone_str, lossy_buf, sizeof(lossy_buf));
  uint64_t gc_delta_lossy = tsfg_rt_gc_alloc_count(eng) - gc0_lossy;
  int32_t f10_trap = tsfg_rt_get_trap(eng);
  int32_t f10_bytes_ok = (lossy_need == 5u && lossy_got == 5u &&
    lossy_buf[0] == 'A' && lossy_buf[1] == 0xEFu && lossy_buf[2] == 0xBFu &&
    lossy_buf[3] == 0xBDu && lossy_buf[4] == 'B' && lossy_buf[5] == 0u) ? 1 : 0;

  FreeLibrary(suite_dll);
  FreeLibrary(app_dll);
  tsfg_engine_unload_module(eng, suite_mod);
  tsfg_engine_unload_module(eng, app_mod);
  free(suite_tbc_bytes);
  free(app_tbc_bytes);
  tsfg_engine_destroy(eng);

  printf(
    "{\\"f1Rc1\\":%d,\\"f1Trap1\\":%d,\\"f1Val1\\":%d,\\"f1Rc2\\":%d,\\"f1Trap2\\":%d,\\"f1Val2\\":%d,"
    "\\"f2VmRc\\":%d,\\"f2VmTrap\\":%d,\\"f2VmVal\\":%d,\\"f2AotRc\\":%d,\\"f2AotTrap\\":%d,\\"f2AotVal\\":%d,"
    "\\"f2VmMissRc\\":%d,\\"f2VmMissTrap\\":%d,\\"f2AotMissRc\\":%d,\\"f2AotMissTrap\\":%d,"
    "\\"f3BigRc\\":%d,\\"f3BigTrap\\":%d,\\"f3BigVal\\":%d,\\"f3LowRc\\":%d,\\"f3FuelTrap\\":%d,"
    "\\"f3DivTrap\\":%d,\\"f3BoundsTrap\\":%d,\\"f3HasExc\\":%d,\\"f3ExcVal\\":%d,"
    "\\"f4MissingRc\\":%d,\\"f4Rc\\":%d,\\"f4Trap\\":%d,\\"f4Val\\":%d,"
    "\\"f5VmRc\\":%d,\\"f5VmVal\\":%d,\\"f5AotRc\\":%d,\\"f5AotVal\\":%d,"
    "\\"f6Rc\\":%d,\\"f6Len\\":%zu,\\"f6NulOk\\":%d,\\"f6HasEvents\\":%d,"
    "\\"f9VmRc\\":%d,\\"f9VmTrap\\":%d,\\"f9VmVal\\":%u,\\"f9VmGc\\":%llu,"
    "\\"f9AotRc\\":%d,\\"f9AotTrap\\":%d,\\"f9AotVal\\":%u,\\"f9AotGc\\":%llu,"
    "\\"f10BytesOk\\":%d,\\"f10Trap\\":%d,\\"f10Gc\\":%llu}\\n",
    f1_rc1, f1_trap1, f1_val1, f1_rc2, f1_trap2, f1_val2,
    f2_vm_rc, f2_vm_trap, (int32_t)(uint32_t)f2_vm_out.payload,
    f2_aot_rc, f2_aot_trap, (int32_t)(uint32_t)f2_aot_out.payload,
    f2_vm_miss_rc, f2_vm_miss_trap, f2_aot_miss_rc, f2_aot_miss_trap,
    f3_big_rc, f3_big_trap, f3_big_out, f3_low_rc, f3_fuel_trap,
    f3_div_trap, f3_bounds_trap, f3_has_exc, (int32_t)(uint32_t)f3_exc_val.payload,
    f4_missing_rc, f4_rc, f4_trap, (int32_t)(uint32_t)f4_out.payload,
    f5_vm_rc, (int32_t)(uint32_t)f5_vm_out.payload,
    f5_aot_rc, (int32_t)(uint32_t)f5_aot_out.payload,
    f6_rc, prof_len, f6_nul_ok, f6_has_events,
    f9_vm_rc, f9_vm_trap, (uint32_t)f9_vm_out.payload, (unsigned long long)gc_delta_vm,
    f9_aot_rc, f9_aot_trap, (uint32_t)f9_aot_out.payload, (unsigned long long)gc_delta_aot,
    f10_bytes_ok, f10_trap, (unsigned long long)gc_delta_lossy
  );
  return 0;
}
`;

    const cPath = path.join(hostDir, 'host_rc2_probe.c');
    const objPath = path.join(hostDir, 'host_rc2_probe.obj');
    const exePath = path.join(hostDir, 'host_rc2_probe.exe');
    await writeFile(cPath, cSource, 'utf8');

    const cc = spawnSync(
      CLANG_CL,
      [
        '/c',
        '/O2',
        '/MT',
        '/std:c11',
        `/I${path.join(REPO_ROOT, 'include')}`,
        `/I${winSdk.msvcInc}`,
        `/I${winSdk.ucrtInc}`,
        `/I${winSdk.umInc}`,
        `/I${winSdk.sharedInc}`,
        cPath,
        `/Fo${objPath}`,
      ],
      { windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(cc.status, 0, `clang-cl host_rc2_probe.c failed:\n${cc.stdout}\n${cc.stderr}`);

    // #7 CRITICAL: link WITHOUT clang_rt.builtins-x86_64.lib!
    const ld = spawnSync(
      LLD_LINK,
      [
        `/OUT:${exePath}`,
        '/MACHINE:X64',
        '/NODEFAULTLIB',
        `/LIBPATH:${winSdk.msvcLib}`,
        `/LIBPATH:${winSdk.ucrtLib}`,
        `/LIBPATH:${winSdk.umLib}`,
        objPath,
        runtimeLib,
        'libcmt.lib',
        'libvcruntime.lib',
        'libucrt.lib',
        'kernel32.lib',
        'ntdll.lib',
      ],
      { windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(ld.status, 0, `#7 self-contained tsfg_runtime.lib link (without clang_rt.builtins) failed:\n${ld.stdout}\n${ld.stderr}`);

    const run = spawnSync(exePath, [suiteTbc, suiteHotDll, appTbc, appHotDll], {
      windowsHide: true,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
    });
    assert.equal(run.status, 0, `host_rc2_probe.exe exited ${run.status}:\n${run.stdout}\n${run.stderr}`);
    const out = JSON.parse(run.stdout.trim());
    const dump = JSON.stringify(out);

    // #1 assertions
    assert.equal(out.f1Rc1, 0, dump);
    assert.equal(out.f1Trap1, 0, dump);
    assert.equal(out.f1Val1, 5050, dump);
    assert.equal(out.f1Rc2, 0, dump);
    assert.equal(out.f1Trap2, 0, dump);
    assert.equal(out.f1Val2, 5050, dump);

    // #2 assertions (VM === AOT === 80; unregistered -> TSFG_TRAP_INVALID_HANDLE = 13)
    assert.equal(out.f2VmRc, 0, dump);
    assert.equal(out.f2VmTrap, 0, dump);
    assert.equal(out.f2VmVal, 80, dump);
    assert.equal(out.f2AotRc, 0, dump);
    assert.equal(out.f2AotTrap, 0, dump);
    assert.equal(out.f2AotVal, 80, dump);
    assert.notEqual(out.f2VmMissRc, 0, dump);
    assert.equal(out.f2VmMissTrap, 13, dump);
    assert.notEqual(out.f2AotMissRc, 0, dump);
    assert.equal(out.f2AotMissTrap, 13, dump);

    // #3 assertions (custom fuel > 4097 + exact traps & managed exceptions)
    assert.equal(out.f3BigRc, 0, dump);
    assert.equal(out.f3BigTrap, 0, dump);
    assert.equal(out.f3BigVal, 8007, dump);
    assert.notEqual(out.f3LowRc, 0, dump);
    assert.equal(out.f3FuelTrap, 1, dump);   // TSFG_TRAP_FUEL
    assert.equal(out.f3DivTrap, 3, dump);    // TSFG_TRAP_DIVIDE_ZERO
    assert.equal(out.f3BoundsTrap, 4, dump); // TSFG_TRAP_BOUNDS
    assert.equal(out.f3HasExc, 1, dump);
    assert.equal(out.f3ExcVal, 777, dump);

    // #4 assertions (find_export + multi-type module_call + VM hot_dispatch_hook)
    assert.equal(out.f4MissingRc, -2, dump);
    assert.equal(out.f4Rc, 0, dump);
    assert.equal(out.f4Trap, 0, dump);
    assert.equal(out.f4Val, 226, dump);

    // #5 assertions (detached .tpkg linked in BOTH VM .tbc & AOT hot-dll)
    assert.equal(out.f5VmRc, 0, dump);
    assert.equal(out.f5VmVal, 44, dump);
    assert.equal(out.f5AotRc, 0, dump);
    assert.equal(out.f5AotVal, 44, dump);

    // #6 assertions (Chrome Trace JSON export & free)
    assert.equal(out.f6Rc, 0, dump);
    assert.ok(out.f6Len > 16, `expected non-empty profile JSON: ${dump}`);
    assert.equal(out.f6NulOk, 1, dump);
    assert.equal(out.f6HasEvents, 1, dump);

    // #9 assertions (withScratch ReadScratchSpan<u8> -> declare function, 0 GC in VM & AOT)
    assert.equal(out.f9VmRc, 0, dump);
    assert.equal(out.f9VmTrap, 0, dump);
    assert.equal(out.f9VmVal, 46, dump);
    assert.equal(out.f9VmGc, 0, dump);
    assert.equal(out.f9AotRc, 0, dump);
    assert.equal(out.f9AotTrap, 0, dump);
    assert.equal(out.f9AotVal, 46, dump);
    assert.equal(out.f9AotGc, 0, dump);

    // #10 assertions (lossy UTF-8 surrogate -> U+FFFD, 0 trap, 0 GC)
    assert.equal(out.f10BytesOk, 1, dump);
    assert.equal(out.f10Trap, 0, dump);
    assert.equal(out.f10Gc, 0, dump);
  } finally {
    try {
      await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    } catch (err) {
      if (!err || (err.code !== 'EBUSY' && err.code !== 'EPERM' && err.code !== 'ENOTEMPTY')) throw err;
    }
  }
});
