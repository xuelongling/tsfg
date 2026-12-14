// SPDX-License-Identifier: MIT
// Phase 5 S9 Bytecode PGO E2E Verification Suite:
//   1. Real TS -> `.tbc` -> `tsfgc run --collect-profile` -> `.tprof` (deterministic SHA-256)
//      -> `tsfgc optimize-tbc` -> execute optimized `.tbc` (fused, unfused, and `--pgo-profile`)
//   2. Exact result parity across helpers, i32/f64 strict non-FMA math, class fields, arrays
//   3. `try/catch` exception parity and `TSFGDBG1` trap line/column preservation after rewriting
//   4. Fail-closed rejection on stale/mismatched `.tprof` hash (`r05-pgo-hash-mismatch`) and
//      tampered `.tprof` integrity (`r05-pgo-invalid-profile`)
//   5. Guarded monomorphic union specialization + live guard-miss deopt correctness on unexpected types
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { REPO_ROOT, resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const CORE_IR_LIB_NAME = IS_WIN ? 'tsfg_core_ir.dll' : 'libtsfg_core_ir.so';
const WORK_DIR = resolveTempDir('s9-pgo-e2e');

function resolveBinDir() {
  const candidates = [
    process.env.TSFG_TEST_BIN_DIR,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin') : null,
    process.env.TSFG_LINUX_BUILD_DIR,
    process.env.TSFG_BUILD_ROOT ? path.join(process.env.TSFG_BUILD_ROOT, IS_WIN ? 'runtime' : 'linux-x64') : null,
    path.join(os.homedir(), '.local', 'tsfg-build', 'linux-x64'),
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
  if (!IS_WIN) {
    env.LD_LIBRARY_PATH = env.LD_LIBRARY_PATH ? `${binDir}:${env.LD_LIBRARY_PATH}` : binDir;
  }
  return { tsfgc, env };
}

function runTsfgc(args) {
  const { tsfgc, env } = resolveToolEnv();
  return spawnSync(tsfgc, args, {
    cwd: REPO_ROOT,
    env,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
}

function parseJsonStdout(run, label) {
  const trimmed = (run.stdout ?? '').trim();
  const lines = trimmed.split(/\r?\n/).filter((l) => l.trim().startsWith('{'));
  assert.ok(lines.length > 0, `${label}: expected JSON stdout, got:\nSTDOUT:\n${run.stdout}\nSTDERR:\n${run.stderr}`);
  return JSON.parse(lines[lines.length - 1]);
}

test('S9 PGO E2E: real TS -> .tbc -> --collect-profile -> .tprof -> optimize-tbc -> bit-exact parity, handlers, and TSFGDBG1 line numbers', async () => {
  await rm(WORK_DIR, { recursive: true, force: true });
  await mkdir(WORK_DIR, { recursive: true });

  const tsPath = path.join(WORK_DIR, 'workload.ts');
  const tbcPath = path.join(WORK_DIR, 'workload.tbc');
  const profPath1 = path.join(WORK_DIR, 'workload1.tprof');
  const profPath2 = path.join(WORK_DIR, 'workload2.tprof');
  const optTbcPath = path.join(WORK_DIR, 'workload.opt.tbc');

  const src = `
class Counter {
  v: i32;
  bias: i32;
  constructor(v: i32, bias: i32) {
    this.v = v;
    this.bias = bias;
  }
  score(k: i32): i32 {
    return this.v * k + this.bias;
  }
}

function mixStep(acc: i32, i: i32): i32 {
  return acc + (i * 3 + 7);
}

export function workload(n: i32): i32 {
  let acc: i32 = 0;
  for (let i: i32 = 0; i < n; i++) {
    acc = mixStep(acc, i);
  }
  const c: Counter = new Counter(5, 11);
  let fieldSum: i32 = 0;
  for (let j: i32 = 0; j < 8; j++) {
    fieldSum = fieldSum + c.score(j);
  }
  const arr: i32[] = [2, 4, 6, 8, 10, 12];
  let arrSum: i32 = 0;
  for (let k: i32 = 0; k < 6; k++) {
    arrSum = arrSum + arr[k] * 3;
  }
  let caught: i32 = 0;
  try {
    if (n < 0) {
      throw 777;
    }
    caught = 10;
  } catch (e) {
    caught = 777;
  }
  return acc + fieldSum + arrSum + caught;
}

export function strictNoFma(): f64 {
  const a: f64 = 1.0000000074505806;
  const c: f64 = -1.0000000149011612;
  let sum: f64 = 0.0;
  for (let i: i32 = 0; i < 16; i++) {
    sum = sum + (a * a + c);
  }
  return sum;
}

export function trapAtLine(x: i32, d: i32): i32 {
  let acc: i32 = 0;
  for (let i: i32 = 0; i < 6; i++) {
    acc = acc + (i * 3 + x);
  }
  return (acc / d) | 0;
}
`;
  await writeFile(tsPath, src, 'utf8');

  // 1. Emit `.tbc`
  const emitRun = runTsfgc(['--ts', tsPath, '--emit', 'r05-bytecode', '--out', tbcPath]);
  assert.equal(emitRun.status, 0, `emit r05-bytecode failed:\n${emitRun.stderr}`);

  // 2. Collect `.tprof` twice -> verify deterministic bit-for-bit identical `.tprof`
  const cap1 = runTsfgc(['run', tbcPath, '--entry', 'workload', '--args', '40', '--collect-profile', profPath1]);
  assert.equal(cap1.status, 0, `profile run 1 failed:\n${cap1.stderr}`);
  const cap1Json = parseJsonStdout(cap1, 'cap1');
  assert.equal(cap1Json.status, 'ok');
  assert.ok(cap1Json.pgoProfileSamples > 0, 'expected positive pgoProfileSamples');

  const cap2 = runTsfgc(['run', tbcPath, '--entry', 'workload', '--args', '40', '--collect-profile', profPath2]);
  assert.equal(cap2.status, 0, `profile run 2 failed:\n${cap2.stderr}`);
  const pBytes1 = await readFile(profPath1);
  const pBytes2 = await readFile(profPath2);
  assert.equal(pBytes1.subarray(0, 8).toString('ascii'), 'TSFGTPRF', '.tprof magic must be TSFGTPRF');
  assert.deepEqual(pBytes1, pBytes2, 'identical profiling runs must produce bit-identical .tprof');

  // 3. Optimize `.tbc` via `tsfgc optimize-tbc`
  const optRun = runTsfgc([
    'optimize-tbc', tbcPath,
    '--profile', profPath1,
    '-o', optTbcPath,
    '--min-hot-count', '4',
    '--json',
  ]);
  assert.equal(optRun.status, 0, `optimize-tbc failed:\n${optRun.stderr}\n${optRun.stdout}`);
  const optJson = parseJsonStdout(optRun, 'optimize-tbc');
  assert.equal(optJson.status, 'ok');
  assert.ok(optJson.functionsOptimized >= 1, `expected >= 1 optimized function, got ${JSON.stringify(optJson)}`);
  assert.ok(
    optJson.macrosEmitted >= 1 || optJson.callsInlined >= 1,
    `expected macros or inlining on hot workload, got ${JSON.stringify(optJson)}`,
  );

  // 4. Verify baseline vs optimized `.tbc` (fused, unfused, and `--pgo-profile`)
  const baseRes = parseJsonStdout(runTsfgc(['run', tbcPath, '--entry', 'workload', '--args', '40']), 'base');
  const optFused = parseJsonStdout(runTsfgc(['run', optTbcPath, '--entry', 'workload', '--args', '40']), 'opt-fused');
  const optUnfused = parseJsonStdout(runTsfgc(['run', optTbcPath, '--entry', 'workload', '--args', '40', '--unfused']), 'opt-unfused');
  const inlinePgo = parseJsonStdout(runTsfgc(['run', tbcPath, '--entry', 'workload', '--args', '40', '--pgo-profile', profPath1]), 'inline-pgo');

  assert.equal(optFused.status, 'ok');
  assert.equal(optFused.i32, baseRes.i32, 'PGO optimized i32 must equal baseline');
  assert.equal(optFused.i32, optUnfused.i32, 'PGO fused must equal PGO unfused');
  assert.equal(optFused.i32, inlinePgo.i32, 'run --pgo-profile must match optimize-tbc output');
  assert.equal(optFused.instructions, optUnfused.instructions, 'PGO fused and unfused instruction counts must match');
  assert.equal(optFused.fuelConsumed, baseRes.fuelConsumed, 'PGO must preserve exact Semantic Fuel');

  // 5. Verify `try/catch` exception path parity (`n = -5` triggers `throw 777`)
  const baseExc = parseJsonStdout(runTsfgc(['run', tbcPath, '--entry', 'workload', '--args', '-5']), 'base-exc');
  const optExc = parseJsonStdout(runTsfgc(['run', optTbcPath, '--entry', 'workload', '--args', '-5']), 'opt-exc');
  assert.equal(optExc.status, 'ok');
  assert.equal(optExc.i32, baseExc.i32, 'try/catch result must match after ExceptionHandler remapping');

  // 6. Verify strict non-FMA f64 parity (profile & optimize `strictNoFma`)
  const fmaProf = path.join(WORK_DIR, 'fma.tprof');
  const fmaOptTbc = path.join(WORK_DIR, 'fma.opt.tbc');
  assert.equal(runTsfgc(['run', tbcPath, '--entry', 'strictNoFma', '--collect-profile', fmaProf]).status, 0);
  assert.equal(runTsfgc(['optimize-tbc', tbcPath, '--profile', fmaProf, '-o', fmaOptTbc, '--json']).status, 0);
  const fmaBase = parseJsonStdout(runTsfgc(['run', tbcPath, '--entry', 'strictNoFma']), 'fma-base');
  const fmaOpt = parseJsonStdout(runTsfgc(['run', fmaOptTbc, '--entry', 'strictNoFma']), 'fma-opt');
  assert.equal(fmaOpt.f64Bits, fmaBase.f64Bits, 'strict non-FMA f64 bits must match exactly');
  assert.equal(fmaOpt.f64Bits, '0000000000000000', 'no FMA contraction allowed');

  // 7. Verify `TSFGDBG1` trap line/column preservation on divide-by-zero inside optimized function
  const trapProf = path.join(WORK_DIR, 'trap.tprof');
  const trapOptTbc = path.join(WORK_DIR, 'trap.opt.tbc');
  assert.equal(runTsfgc(['run', tbcPath, '--entry', 'trapAtLine', '--args', '5,2', '--collect-profile', trapProf]).status, 0);
  assert.equal(runTsfgc(['optimize-tbc', tbcPath, '--profile', trapProf, '-o', trapOptTbc, '--json']).status, 0);

  const trapBaseRun = runTsfgc(['run', tbcPath, '--entry', 'trapAtLine', '--args', '5,0']);
  const trapOptRun = runTsfgc(['run', trapOptTbc, '--entry', 'trapAtLine', '--args', '5,0']);
  assert.equal(trapBaseRun.status, 2);
  assert.equal(trapOptRun.status, 2);
  const trapBase = parseJsonStdout(trapBaseRun, 'trap-base');
  const trapOpt = parseJsonStdout(trapOptRun, 'trap-opt');
  assert.equal(trapOpt.status, 'trap');
  assert.equal(trapOpt.code, 'r01-t-divide-zero');
  assert.equal(trapOpt.sourceStart, trapBase.sourceStart, 'trap sourceStart must match');
  assert.equal(trapOpt.sourceEnd, trapBase.sourceEnd, 'trap sourceEnd must match');
  if (trapBase.trapLine !== undefined) {
    assert.equal(trapOpt.trapLine, trapBase.trapLine, 'TSFGDBG1 trapLine must match after optimization');
    assert.equal(trapOpt.trapColumn, trapBase.trapColumn, 'TSFGDBG1 trapColumn must match after optimization');
  }
});

test('S9 PGO E2E: stale/mismatched .tprof fails closed & tampered .tprof rejected; closure guard miss deopts cleanly on unexpected target', async () => {
  await mkdir(WORK_DIR, { recursive: true });

  const polyTs = path.join(WORK_DIR, 'poly_closure.ts');
  const polyTbc = path.join(WORK_DIR, 'poly_closure.tbc');
  const otherTs = path.join(WORK_DIR, 'other.ts');
  const otherTbc = path.join(WORK_DIR, 'other.tbc');
  const polyProf = path.join(WORK_DIR, 'poly_closure.tprof');
  const badProf = path.join(WORK_DIR, 'bad.tprof');
  const polyOptTbc = path.join(WORK_DIR, 'poly_closure.opt.tbc');

  await writeFile(polyTs, `
function addTwo(x: i32): i32 {
  return x + 2;
}
function mulThree(x: i32): i32 {
  return x * 3;
}
export function applyLoop(mode: i32, n: i32): i32 {
  const fn: (x: i32) => i32 = mode === 0 ? addTwo : mulThree;
  let acc: i32 = 0;
  for (let i: i32 = 0; i < n; i++) {
    acc = acc + fn(i);
  }
  return acc;
}
`, 'utf8');
  await writeFile(otherTs, `export function applyLoop(mode: i32, n: i32): i32 { return mode + n + 99; }\n`, 'utf8');

  assert.equal(runTsfgc(['--ts', polyTs, '--emit', 'r05-bytecode', '--out', polyTbc]).status, 0);
  assert.equal(runTsfgc(['--ts', otherTs, '--emit', 'r05-bytecode', '--out', otherTbc]).status, 0);
  // Train exclusively on mode=0 (monomorphic addTwo)
  assert.equal(runTsfgc(['run', polyTbc, '--entry', 'applyLoop', '--args', '0,20', '--collect-profile', polyProf]).status, 0);

  // 1. Stale/mismatched `.tbc` + `.tprof` MUST fail closed with `r05-pgo-hash-mismatch`
  const staleRun = runTsfgc(['optimize-tbc', otherTbc, '--profile', polyProf, '-o', polyOptTbc, '--json']);
  assert.equal(staleRun.status, 2, 'stale profile must fail closed');
  const staleJson = parseJsonStdout(staleRun, 'stale-profile');
  assert.equal(staleJson.status, 'reject');
  assert.equal(staleJson.code, 'r05-pgo-hash-mismatch');

  // 2. Tampered `.tprof` byte MUST fail closed with `r05-pgo-invalid-profile`
  const origProf = await readFile(polyProf);
  const corrupt = Buffer.from(origProf);
  corrupt[corrupt.length - 1] ^= 0x55;
  await writeFile(badProf, corrupt);
  const corruptRun = runTsfgc(['optimize-tbc', polyTbc, '--profile', badProf, '-o', polyOptTbc, '--json']);
  assert.equal(corruptRun.status, 2, 'corrupted profile must fail closed');
  const corruptJson = parseJsonStdout(corruptRun, 'corrupt-profile');
  assert.equal(corruptJson.status, 'reject');
  assert.equal(corruptJson.code, 'r05-pgo-invalid-profile');

  // 3. Matching profile succeeds and inserts a monomorphic guard (`guard_fn_id`) + inlines `addTwo`
  const okOptRun = runTsfgc(['optimize-tbc', polyTbc, '--profile', polyProf, '-o', polyOptTbc, '--min-hot-count', '4', '--json']);
  assert.equal(okOptRun.status, 0, `optimize-tbc failed:\n${okOptRun.stderr}`);
  const okOpt = parseJsonStdout(okOptRun, 'poly-opt');
  assert.equal(okOpt.status, 'ok');
  assert.ok(okOpt.guardsInserted >= 1, `expected >= 1 guard_fn_id inserted, got ${JSON.stringify(okOpt)}`);

  // 4. Guard PASS path (mode=0 -> addTwo): exact parity with baseline
  const basePass = parseJsonStdout(runTsfgc(['run', polyTbc, '--entry', 'applyLoop', '--args', '0,20']), 'pass-base');
  const optPass = parseJsonStdout(runTsfgc(['run', polyOptTbc, '--entry', 'applyLoop', '--args', '0,20']), 'pass-opt');
  assert.equal(optPass.status, 'ok');
  assert.equal(optPass.i32, basePass.i32);
  assert.equal(optPass.fuelConsumed, basePass.fuelConsumed);

  // 5. Guard MISS path (mode=1 -> mulThree): deopts cleanly to unfused fallback with bit-exact parity!
  const baseMiss = parseJsonStdout(runTsfgc(['run', polyTbc, '--entry', 'applyLoop', '--args', '1,20']), 'miss-base');
  const optMissFused = parseJsonStdout(runTsfgc(['run', polyOptTbc, '--entry', 'applyLoop', '--args', '1,20']), 'miss-opt-fused');
  const optMissUnfused = parseJsonStdout(runTsfgc(['run', polyOptTbc, '--entry', 'applyLoop', '--args', '1,20', '--unfused']), 'miss-opt-unfused');
  assert.equal(optMissFused.status, 'ok');
  assert.equal(optMissFused.i32, baseMiss.i32, 'guard-miss deopt result must equal baseline');
  assert.equal(optMissFused.i32, optMissUnfused.i32, 'guard-miss fused must equal unfused');
  assert.equal(optMissFused.instructions, optMissUnfused.instructions, 'guard-miss fused and unfused instructions must match');
  assert.equal(optMissFused.fuelConsumed, baseMiss.fuelConsumed, 'guard-miss deopt must preserve exact Semantic Fuel');
});
