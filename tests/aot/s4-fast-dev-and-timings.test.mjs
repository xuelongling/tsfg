// SPDX-License-Identifier: MIT
// S4 Verification Suite:
//   - Core IR `--emit-only-fn-ids` pinned fn_id & global slotIndex table + nested closure expansion
//     + `tsfg_rt_call_hot` sibling routing + `--opt=O0` strict IEEE-754 (no FMA) / fuel / shadow frame / traps
//   - Windows AOT `--fast-dev` (`/DEBUG:NONE /INCREMENTAL:NO /OPT:NOREF /OPT:NOICF`, no `.pdb`)
//     while preserving standard `--profile debug` & `--profile release` (`/DEBUG:FULL` + `.pdb`)
//   - 5-stage monotonic timing telemetry (`--timings` + `--report <path>`) with byte-identical
//     `.tbc`/`.tmeta`/`.tsfgabi`/`.tpkg` SHA-256 and zero timing contamination in artifact bytes
//   - Deterministic rejection of `--fast-dev` in release SDK packaging, `repro-check`, and `tsfgc build`
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { compileTsFilesToHir, runCoreIrUnified, runTsOnR05ZigVm } from '../../compiler/ts-driver.mjs';
import {
  compileTsToLinuxAot,
  compileTsToUnifiedArtifacts,
  compileTsToWindowsAot,
  runTsOnWindowsAot,
} from '../../compiler/tsfg-aot-driver.mjs';
import { REPO_ROOT, resolveClangClExe, resolveCoreIrExe, resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { buildWindowsX64ProductSdk } from '../../eng/build-windows-sdk.mjs';
import { buildLinuxX64ProductSdk } from '../../eng/build-linux-sdk.mjs';
import { parseTsfgcArgs } from '../../tooling/cli/args.mjs';
import { buildTsfgProject } from '../../tooling/project-and-pkg.mjs';

const TSFGC_SCRIPT = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');
const TSFG_BUILD_SCRIPT = path.join(REPO_ROOT, 'eng', 'tsfg-build.mjs');
const WIN_SDK_SCRIPT = path.join(REPO_ROOT, 'eng', 'build-windows-sdk.mjs');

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

function sha256FileBytes(buf) {
  return `sha256:${createHash('sha256').update(buf).digest('hex')}`;
}

function buildTwentyFunctionSource() {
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
  if (mode === 99) {
    const z: i32 = x - x;
    return toF64(100 / z);
  }
  if (mode === 1) {
    // Strict IEEE-754 no-FMA witness: (1 + 2^-27) * (1 - 2^-27) - 1 === 0.0 (FMA would yield -2^-54)
    const eps: f64 = 1.0 / 134217728.0;
    const a: f64 = 1.0 + eps;
    const b: f64 = 1.0 - eps;
    return a * b - 1.0;
  }
  let capturedOffset: i32 = 7;
  const addCaptured = (n: i32): i32 => {
    capturedOffset = capturedOffset + 1;
    return n + capturedOffset;
  };
  const s1: i32 = fn01(x);
  const s2: i32 = fn10(s1);
  const s3: i32 = fn19(s2);
  gScale = gScale + 0.5;
  return toF64(addCaptured(s3) + gCounter) * gScale;
}
`;
}

test('S4 Core IR --emit-only-fn-ids pins fn_id/global slots, expands nested closures, routes siblings via tsfg_rt_call_hot, and preserves strict O0 FP/fuel/shadow-frame', async () => {
  const workDir = path.join(resolveTempDir('s4-core-ir'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = buildTwentyFunctionSource();
    const { hirJson } = compileTsFilesToHir([{ path: '/src/twenty.ts', content: src }]);

    const fullLlPath = path.join(workDir, 'full_o0.ll');
    const fullMetaPath = path.join(workDir, 'full_o0.meta.json');
    const partLlPath = path.join(workDir, 'part_o0.ll');
    const partMetaPath = path.join(workDir, 'part_o0.meta.json');
    const partObjPath = path.join(workDir, 'part_o0.obj');

    runCoreIrUnified(hirJson, [
      '--emit=llvm-ir', '--opt=O0', '--target=x86_64-pc-windows-msvc', '--runtime-abi=tsfg_rt',
      `--out=${fullLlPath}`, `--out-meta=${fullMetaPath}`,
    ]);
    runCoreIrUnified(hirJson, [
      '--emit=llvm-ir', '--opt=O0', '--target=x86_64-pc-windows-msvc', '--runtime-abi=tsfg_rt',
      '--emit-only-fn-ids=dispatch20',
      `--out=${partLlPath}`, `--out-meta=${partMetaPath}`,
    ]);
    runCoreIrUnified(hirJson, [
      '--emit=obj', '--opt=O0', '--target=x86_64-pc-windows-msvc', '--runtime-abi=tsfg_rt',
      '--emit-only-fn-ids=dispatch20',
      `--out=${partObjPath}`,
    ]);

    const fullMeta = JSON.parse(await readFile(fullMetaPath, 'utf8'));
    const partMeta = JSON.parse(await readFile(partMetaPath, 'utf8'));
    const partLl = await readFile(partLlPath, 'utf8');

    // 1. Frozen module fn_id table & global slot table (zero renumbering!)
    assert.equal(fullMeta.partialEmit, false);
    assert.equal(partMeta.partialEmit, true);
    assert.equal(partMeta.totalFunctionCount, fullMeta.totalFunctionCount);
    assert.ok(partMeta.totalFunctionCount >= 21, `expected >= 21 functions, got ${partMeta.totalFunctionCount}`);
    assert.equal(partMeta.globalCount, fullMeta.globalCount);
    assert.equal(partMeta.exports.dispatch20.fnIdx, fullMeta.exports.dispatch20.fnIdx);
    assert.equal(partMeta.exports.dispatch20.emitted, true);
    assert.equal(partMeta.exports.fn01.fnIdx, fullMeta.exports.fn01.fnIdx);
    assert.equal(partMeta.exports.fn01.emitted, false);
    assert.equal(partMeta.exports.fn19.fnIdx, fullMeta.exports.fn19.fnIdx);
    assert.equal(partMeta.exports.fn19.emitted, false);

    // 2. Emits ONLY dispatch20 and its nested closure (not the 19 unchanged sibling functions)
    assert.equal(partMeta.emittedFnIndices.length, 2, `expected dispatch20 + 1 nested closure, got ${JSON.stringify(partMeta.emittedFnIndices)}`);
    assert.ok(partMeta.emittedFnIndices.includes(fullMeta.exports.dispatch20.fnIdx));
    const dispatchSym = `tsfg_hot_fn_${fullMeta.exports.dispatch20.fnIdx}`;
    const fn01Sym = `tsfg_hot_fn_${fullMeta.exports.fn01.fnIdx}`;
    const fn10Sym = `tsfg_hot_fn_${fullMeta.exports.fn10.fnIdx}`;
    const fn19Sym = `tsfg_hot_fn_${fullMeta.exports.fn19.fnIdx}`;

    assert.match(partLl, new RegExp(`define [^\\n]*@${dispatchSym}\\(`));
    assert.doesNotMatch(partLl, new RegExp(`define [^\\n]*@${fn01Sym}\\(`));
    assert.doesNotMatch(partLl, new RegExp(`define [^\\n]*@${fn10Sym}\\(`));
    assert.doesNotMatch(partLl, new RegExp(`define [^\\n]*@${fn19Sym}\\(`));

    // 3. Calls to non-emitted siblings route through tsfg_rt_call_hot with exact pinned fn_id
    assert.match(partLl, new RegExp(`call i32 @tsfg_rt_call_hot\\([^\\n]*i32 ${fullMeta.exports.fn01.fnIdx},`));
    assert.match(partLl, new RegExp(`call i32 @tsfg_rt_call_hot\\([^\\n]*i32 ${fullMeta.exports.fn10.fnIdx},`));
    assert.match(partLl, new RegExp(`call i32 @tsfg_rt_call_hot\\([^\\n]*i32 ${fullMeta.exports.fn19.fnIdx},`));

    // 4. Even with --direct-calls, non-emitted siblings MUST STILL route via tsfg_rt_call_hot!
    const partDirectLlPath = path.join(workDir, 'part_direct_o0.ll');
    runCoreIrUnified(hirJson, [
      '--emit=llvm-ir', '--opt=O0', '--direct-calls', '--target=x86_64-pc-windows-msvc',
      '--emit-only-fn-ids=dispatch20', `--out=${partDirectLlPath}`,
    ]);
    const partDirectLl = await readFile(partDirectLlPath, 'utf8');
    assert.match(partDirectLl, new RegExp(`call i32 @tsfg_rt_call_hot\\([^\\n]*i32 ${fullMeta.exports.fn01.fnIdx},`));

    // 5. O0 preserves strict IEEE-754 (no FMA), fuel, shadow frame, and div trap
    assert.match(partLl, /"target-cpu"="x86-64-v2"/);
    assert.match(partLl, /"target-features"="-avx,-avx2,-avx512f,-fma,-fma4"/);
    assert.match(partLl, /"fp-contract"="off"/);
    assert.doesNotMatch(partLl, /\bfast\s+(fadd|fsub|fmul|fdiv)/);
    assert.match(partLl, /@tsfg_rt_fuel_step/);
    assert.match(partLl, /@tsfg_rt_push_shadow_frame/);
    assert.match(partLl, /@tsfg_rt_pop_shadow_frame/);
    assert.match(partLl, /@tsfg_rt_div_i32/);

    // 6. COFF .obj disassembly under --opt=O0 has zero AVX/FMA instructions
    const objBytes = await readFile(partObjPath);
    assert.equal(objBytes.readUInt16LE(0), 0x8664);
    const objdump = path.join(path.dirname(resolveClangClExe()), 'llvm-objdump.exe');
    const dis = spawnSync(objdump, ['-d', partObjPath], { windowsHide: true, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
    assert.equal(dis.status, 0, dis.stderr);
    assert.doesNotMatch(dis.stdout, /\b(vadd|vsub|vmul|vdiv|vfmadd|vfmsub|vfnmadd|ymm\d|zmm\d)\b/);

    // 7. Negative filter tests: unknown target & empty list rejected cleanly
    const coreExe = resolveCoreIrExe();
    const badTarget = spawnSync(coreExe, ['--tsfg-unified-v1', '--emit=obj', '--emit-only-fn-ids=does_not_exist'], {
      input: hirJson,
      windowsHide: true,
      encoding: 'utf8',
    });
    assert.equal(badTarget.status, 3);
    assert.match(badTarget.stderr, /unified-mlir-filter/);

    const emptyFilter = spawnSync(coreExe, ['--tsfg-unified-v1', '--emit=obj', '--emit-only-fn-ids='], {
      input: hirJson,
      windowsHide: true,
      encoding: 'utf8',
    });
    assert.equal(emptyFilter.status, 2);
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test('S4 Fast-Dev Link (--fast-dev) vs standard debug/release (/DEBUG:FULL + .pdb) and strict VM===AOT parity', async () => {
  const workDir = path.join(resolveTempDir('s4-fast-dev-exe'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = buildTwentyFunctionSource();
    const tsFile = path.join(workDir, 'twenty.ts');
    await writeFile(tsFile, src, 'utf8');

    // 1. Standard debug and release profiles remain untouched (/DEBUG:FULL + detached .pdb)
    const dbgArt = await compileTsToWindowsAot(tsFile, {
      isFile: true,
      entry: 'dispatch20',
      mode: 'exe',
      profile: 'debug',
      outDir: path.join(workDir, 'std-debug'),
      tag: 'twenty_dbg',
    });
    assert.equal(dbgArt.fastDevLink, false);
    assert.ok(dbgArt.linkModeFlags.includes('/DEBUG:FULL'));
    assert.ok(dbgArt.pdbPath && existsSync(dbgArt.pdbPath), 'standard debug build must emit detached .pdb');
    assertValidTimingsMs(dbgArt.timingsMs, 'std-debug');

    const relArt = await compileTsToWindowsAot(tsFile, {
      isFile: true,
      entry: 'dispatch20',
      mode: 'exe',
      profile: 'release',
      outDir: path.join(workDir, 'std-release'),
      tag: 'twenty_rel',
    });
    assert.equal(relArt.fastDevLink, false);
    assert.ok(relArt.linkModeFlags.includes('/DEBUG:FULL'));
    assert.ok(relArt.pdbPath && existsSync(relArt.pdbPath), 'standard release build must emit detached .pdb');
    assertValidTimingsMs(relArt.timingsMs, 'std-release');

    // 2. Explicit fast-dev mode passes /DEBUG:NONE /INCREMENTAL:NO /OPT:NOREF /OPT:NOICF and emits NO .pdb
    const fastArt = await compileTsToWindowsAot(tsFile, {
      isFile: true,
      entry: 'dispatch20',
      mode: 'exe',
      fastDevLink: true,
      outDir: path.join(workDir, 'fast-dev'),
      tag: 'twenty_fast',
    });
    assert.equal(fastArt.fastDevLink, true);
    assert.equal(fastArt.pdbPath, null);
    assert.deepEqual(fastArt.linkModeFlags, ['/DEBUG:NONE', '/INCREMENTAL:NO', '/OPT:NOREF', '/OPT:NOICF']);
    assert.equal(existsSync(fastArt.outPath.replace(/\.exe$/i, '.pdb')), false);
    assertValidTimingsMs(fastArt.timingsMs, 'fast-dev');

    // 3. CLI `tsfgc aot --fast-dev --timings --report --run` matches VM & release AOT 100% (normal, strict FP, trap)
    for (const [args, expectStatus] of [
      [['5', '0'], 'ok'],
      [['5', '1'], 'ok'],
      [['5', '99'], 'trap'],
    ]) {
      const vmRes = await runTsOnR05ZigVm(tsFile, { isFile: true, entry: 'dispatch20', args });
      const relRes = await runTsOnWindowsAot(tsFile, {
        isFile: true,
        entry: 'dispatch20',
        profile: 'release',
        args,
        outDir: path.join(workDir, 'rel-run'),
      });
      const reportPath = path.join(workDir, `aot_report_${args.join('_')}.json`);
      const cli = spawnSync(
        process.execPath,
        [
          TSFGC_SCRIPT, 'aot', tsFile,
          '--entry', 'dispatch20',
          '--fast-dev',
          '--timings',
          '--report', reportPath,
          '--out', path.join(workDir, `cli_fast_${args.join('_')}.exe`),
          '--run',
          '--args', args.join(','),
        ],
        { cwd: REPO_ROOT, encoding: 'utf8', windowsHide: true, env: process.env },
      );
      assert.equal(cli.status, expectStatus === 'ok' ? 0 : 2, `stderr=${cli.stderr}\nstdout=${cli.stdout}`);
      const parsed = JSON.parse(cli.stdout.trim());
      assert.equal(parsed.status, expectStatus);
      assert.equal(parsed.fastDevLink, true);
      assert.equal(parsed.pdbPath, null);
      assertValidTimingsMs(parsed.timingsMs, `cli-aot-${args.join(',')}`);
      assert.ok(existsSync(reportPath), 'sidecar --report JSON must be written');
      const sidecar = JSON.parse(await readFile(reportPath, 'utf8'));
      assertValidTimingsMs(sidecar.timingsMs, `sidecar-aot-${args.join(',')}`);

      assert.equal(parsed.status, vmRes.result.status);
      assert.equal(parsed.status, relRes.result.status);
      if (expectStatus === 'ok') {
        assert.equal(parsed.f64Bits, vmRes.result.f64Bits, `VM vs fast-dev AOT mismatch for args ${args}`);
        assert.equal(parsed.f64Bits, relRes.result.f64Bits, `Release AOT vs fast-dev AOT mismatch for args ${args}`);
        assert.equal(parsed.fuelConsumed, vmRes.result.fuelConsumed, `Fuel mismatch for args ${args}`);
        if (args[1] === '1') {
          assert.equal(parsed.f64Bits, '0000000000000000', 'strict IEEE-754 no-FMA witness must produce exact +0.0');
        }
      } else {
        assert.equal(parsed.code, 'r01-t-divide-zero');
        assert.equal(parsed.code, vmRes.result.code);
        assert.equal(parsed.code, relRes.result.code);
      }
    }
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test('S4 --timings telemetry isolation: tsfgc build produces all 6 timing fields AND byte-identical .tbc/.tmeta/.tsfgabi/.tpkg SHA-256', async () => {
  const workDir = path.join(resolveTempDir('s4-timings-iso'), `run_${Date.now()}`);
  const projDir = path.join(workDir, 'proj');
  const outNoTimings = path.join(workDir, 'out-plain');
  const cacheNoTimings = path.join(workDir, 'cache-plain');
  const outWithTimings = path.join(workDir, 'out-timed');
  const cacheWithTimings = path.join(workDir, 'cache-timed');
  const reportPath = path.join(workDir, 'sidecar', 'build-report.json');
  await mkdir(projDir, { recursive: true });
  try {
    await writeFile(
      path.join(projDir, 'game.ts'),
      `// SPDX-License-Identifier: MIT
@component
export class Position {
  x: f32 = 0;
  y: f32 = 0;
}
export function step_frame(a: i32, b: i32): i32 {
  return a * 3 + b;
}
`,
      'utf8',
    );
    await writeFile(
      path.join(projDir, 'tsfg.project.json'),
      JSON.stringify({
        name: 's4_timings_demo',
        version: '1.0.0',
        entries: ['game.ts'],
        components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
        systems: [{ name: 'move', query: [{ component: 'Position', access: 'write' }] }],
      }),
      'utf8',
    );

    const plainRun = spawnSync(
      process.execPath,
      [TSFGC_SCRIPT, 'build', projDir, '--out', outNoTimings, '--cache', cacheNoTimings, '--clean'],
      { cwd: REPO_ROOT, encoding: 'utf8', windowsHide: true, env: process.env },
    );
    assert.equal(plainRun.status, 0, plainRun.stderr);
    const plainJson = JSON.parse(plainRun.stdout.trim());
    assert.equal(plainJson.status, 'ok');
    assert.equal(plainJson.timingsMs, undefined, 'stdout must omit timingsMs when --timings is not passed');

    const timedRun = spawnSync(
      process.execPath,
      [
        TSFGC_SCRIPT, 'build', projDir,
        '--out', outWithTimings, '--cache', cacheWithTimings,
        '--clean', '--timings', '--report', reportPath,
      ],
      { cwd: REPO_ROOT, encoding: 'utf8', windowsHide: true, env: process.env },
    );
    assert.equal(timedRun.status, 0, timedRun.stderr);
    const timedJson = JSON.parse(timedRun.stdout.trim());
    assert.equal(timedJson.status, 'ok');
    assertValidTimingsMs(timedJson.timingsMs, 'tsfgc-build-stdout');
    assert.equal(timedJson.outputDigest, plainJson.outputDigest);

    const sidecar = JSON.parse(await readFile(reportPath, 'utf8'));
    assertValidTimingsMs(sidecar.timingsMs, 'tsfgc-build-sidecar');

    // Byte-for-byte SHA-256 identity across .tbc, .tmeta, .tsfgabi, .tpkg + zero timingsMs leak!
    const artifactExts = ['.tbc', '.tmeta', '.tsfgabi', '.tpkg'];
    for (const ext of artifactExts) {
      const aBytes = await readFile(path.join(outNoTimings, `s4_timings_demo${ext}`));
      const bBytes = await readFile(path.join(outWithTimings, `s4_timings_demo${ext}`));
      assert.equal(sha256FileBytes(aBytes), sha256FileBytes(bBytes), `SHA-256 mismatch on ${ext}`);
      assert.equal(bBytes.includes(Buffer.from('timingsMs')), false, `${ext} must never contain timingsMs`);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test('S4 Release / Repro / Packaging guards deterministically reject --fast-dev', async () => {
  const workDir = path.join(resolveTempDir('s4-release-guards'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    // 1. Windows & Linux SDK packagers reject fastDev / --fast-dev
    await assert.rejects(
      () => buildWindowsX64ProductSdk(path.join(workDir, 'win-sdk'), { fastDev: true }),
      /--fast-dev is forbidden/i,
    );
    await assert.rejects(
      () => buildLinuxX64ProductSdk(path.join(workDir, 'lin-sdk'), { fastDevLink: true }),
      /--fast-dev is forbidden/i,
    );
    const sdkCli = spawnSync(
      process.execPath,
      [WIN_SDK_SCRIPT, '--out', path.join(workDir, 'win-sdk-cli'), '--fast-dev'],
      { cwd: REPO_ROOT, encoding: 'utf8', windowsHide: true },
    );
    assert.notEqual(sdkCli.status, 0);
    assert.match(sdkCli.stderr, /--fast-dev is forbidden/i);

    // 2. eng/tsfg-build.mjs repro-check, package, and build reject --fast-dev
    for (const args of [
      ['repro-check', '--target', 'windows-x86_64-msvc', '--profile', 'release', '--producer-a', 'a', '--producer-b', 'b', '--fast-dev'],
      ['package', '--target', 'windows-x86_64-msvc', '--profile', 'release', '--input', 'in', '--out', 'out', '--fast-dev'],
      ['build', '--target', 'windows-x86_64-msvc', '--profile', 'release', '--out', 'out', '--fast-dev'],
    ]) {
      const res = spawnSync(process.execPath, [TSFG_BUILD_SCRIPT, ...args], {
        cwd: REPO_ROOT,
        encoding: 'utf8',
        windowsHide: true,
      });
      assert.equal(res.status, 2, `expected exit 2 for tsfg-build ${args[0]} --fast-dev, got ${res.status}`);
      assert.match(res.stdout + res.stderr, /forbidden-fast-dev|--fast-dev is forbidden/i);
    }

    // 3. tsfgc build --fast-dev / --fast-link & tsfgc aot --profile release --fast-dev rejected deterministically
    assert.throws(
      () => parseTsfgcArgs(['build', '.', '--fast-dev']),
      /--fast-dev is forbidden/i,
    );
    assert.throws(
      () => parseTsfgcArgs(['build', '.', '--fast-link']),
      /--fast-link is forbidden/i,
    );
    assert.throws(
      () => parseTsfgcArgs(['aot', 'app.ts', '--profile', 'release', '--fast-dev']),
      /--fast-dev cannot be combined with --profile release/i,
    );
    await assert.rejects(
      () => buildTsfgProject(workDir, { fastLink: true }),
      /r13-fast-dev-forbidden/i,
    );
    assert.throws(
      () => compileTsToUnifiedArtifacts('export function main(): i32 { return 1; }\n', {
        profile: 'release',
        fastLink: true,
      }),
      /fastDevLink is forbidden/i,
    );
    await assert.rejects(
      () => compileTsToWindowsAot('export function main(): i32 { return 1; }\n', {
        profile: 'release',
        fastDevLink: true,
      }),
      /fastDevLink is forbidden/i,
    );
    await assert.rejects(
      () => compileTsToWindowsAot('export function main(): i32 { return 1; }\n', {
        profile: 'release',
        fastLink: true,
      }),
      /fastDevLink is forbidden/i,
    );
    await assert.rejects(
      () => compileTsToLinuxAot('export function main(): i32 { return 1; }\n', {
        profile: 'release',
        fastLink: true,
      }),
      /fastDevLink is forbidden/i,
    );
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});
