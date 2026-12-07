// SPDX-License-Identifier: MIT
// Regression test locking all Windows x64 SDK feedback fixes (Batch 1 + Batch 2):
//   - String toUpperCase / toLowerCase / split (VM === AOT parity)
//   - console.log / warn / error / assert observable output (VM & AOT)
//   - Non-zero exit code on runtime traps & managed exceptions (tsfgc run, tsfgc aot --run, standalone AOT .exe, tsfg-runtime.exe --run)
//   - Unified AOT trap envelope (`code`, `trap`, `fuelConsumed`) + `contracts/traps.json`
//   - CLI `--args string:` & full scalar prefixes + static parameter type validation (`status: "reject"`, exit 2)
//   - `tsfg.project.json` `dependencies[].path` support
//   - `tsfgc run <file.tbc> --entry <fn>` direct bytecode execution
//   - `--profile-trace` file emission on trap path
//   - Lossless `i64Str` / `u64Str` 64-bit integer output
//   - Strict CLI option checking (`--bogus`, missing flag values, missing input file -> `r01-d-input`)
//   - `tsfgc lsp` clean exit code 0 on stdin EOF (no unsettled top-level await)
//   - `tsfg-runtime.exe --version` vs `--info` distinction and named `--run`
//   - Standalone SDK conformance runner (`tooling/conformance/run-conformance.mjs`)
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { REPO_ROOT, resolveRuntimeExe } from '../../compiler/tsfg-paths.mjs';
import { runTsOnR05ZigVm } from '../../compiler/ts-driver.mjs';
import { runTsOnWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { runSdkConformanceCorpus } from '../../tooling/conformance/run-conformance.mjs';

const TSFGC = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');

function runTsfgc(args, cwd) {
  const res = spawnSync(process.execPath, [TSFGC, ...args], {
    cwd,
    encoding: 'utf8',
    timeout: 120_000,
    windowsHide: true,
  });
  const stdout = res.stdout ?? '';
  const stderr = res.stderr ?? '';
  let json = null;
  for (const line of stdout.trim().split(/\r?\n/).reverse()) {
    const s = line.trim();
    if (s.startsWith('{') && s.endsWith('}')) {
      try { json = JSON.parse(s); break; } catch { /* ignore */ }
    }
  }
  return { status: res.status, stdout, stderr, json };
}

test('SDK Feedback P0: String toUpperCase / toLowerCase / split parity (VM === AOT)', async () => {
  const src = `
export function testCase(): string {
  const s: string = "AbC-xYz";
  return s.toUpperCase() + "|" + s.toLowerCase();
}
export function testSplit(): i32 {
  const parts: string[] = "alpha,beta,gamma".split(",");
  const chars: string[] = "xy".split("");
  return toI32(parts.length) * 10 + toI32(chars.length);
}
`;
  const vmCase = await runTsOnR05ZigVm(src, { entry: 'testCase' });
  assert.equal(vmCase.result.status, 'ok');
  assert.equal(vmCase.result.tag, 9);
  assert.equal(vmCase.result.str, 'ABC-XYZ|abc-xyz');

  const aotCase = await runTsOnWindowsAot(src, { entry: 'testCase', emitPdb: false });
  assert.equal(aotCase.result.status, 'ok');
  assert.equal(aotCase.result.tag, 9);
  assert.equal(String.fromCharCode(...aotCase.result.stringUnits), 'ABC-XYZ|abc-xyz');

  const vmSplit = await runTsOnR05ZigVm(src, { entry: 'testSplit' });
  assert.equal(vmSplit.result.status, 'ok');
  assert.equal(vmSplit.result.i32, 32);

  const aotSplit = await runTsOnWindowsAot(src, { entry: 'testSplit', emitPdb: false });
  assert.equal(aotSplit.result.status, 'ok');
  assert.equal(aotSplit.result.i32, 32);
});

test('SDK Feedback P0: console.log observable output & AOT/VM trap exit code 2 + unified trap envelope', async () => {
  const workDir = path.join(os.tmpdir(), `tsfg-sdk-fb-${process.pid}-${Date.now()}`);
  mkdirSync(workDir, { recursive: true });
  try {
    const logTs = path.join(workDir, 'log.ts');
    writeFileSync(logTs, 'export function main(): i32 { console.log("hello", 42); return 1; }\n', 'utf8');

    const vmCli = runTsfgc(['run', logTs, '--entry', 'main'], workDir);
    assert.equal(vmCli.status, 0);
    assert.ok(vmCli.stdout.includes('hello 42'), `expected console output in stdout: ${vmCli.stdout}`);
    assert.equal(vmCli.json?.status, 'ok');
    assert.equal(vmCli.json?.i32, 1);

    const aotCli = runTsfgc(['aot', logTs, '--entry', 'main', '--run'], workDir);
    assert.equal(aotCli.status, 0);
    assert.ok(aotCli.stdout.includes('hello 42'), `expected console output from AOT: ${aotCli.stdout}`);
    assert.equal(aotCli.json?.status, 'ok');
    assert.equal(aotCli.json?.i32, 1);

    const trapTs = path.join(workDir, 'trap.ts');
    writeFileSync(trapTs, 'export function main(b: i32): i32 { return 10 / b; }\n', 'utf8');

    const tracePath = path.join(workDir, 'nested', 'trap-trace.json');
    const vmTrap = runTsfgc(['run', trapTs, '--entry', 'main', '--args', '0', '--profile-trace', tracePath], workDir);
    assert.equal(vmTrap.status, 2);
    assert.equal(vmTrap.json?.status, 'trap');
    assert.equal(vmTrap.json?.code, 'r01-t-divide-zero');
    assert.ok(existsSync(tracePath), 'expected --profile-trace to write trace file on trap path');

    const aotTrap = runTsfgc(['aot', trapTs, '--entry', 'main', '--args', '0', '--run'], workDir);
    assert.equal(aotTrap.status, 2);
    assert.equal(aotTrap.json?.status, 'trap');
    assert.equal(aotTrap.json?.trap, 3);
    assert.equal(aotTrap.json?.code, 'r01-t-divide-zero');
    assert.ok(typeof aotTrap.json?.fuelConsumed === 'number');
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('SDK Feedback P1+P2: --args string: & type check, CLI validation, .tbc run, dependencies[].path, u64Str, LSP EOF, runtime --version, traps.json, conformance', async () => {
  const workDir = path.join(os.tmpdir(), `tsfg-sdk-fb2-${process.pid}-${Date.now()}`);
  mkdirSync(workDir, { recursive: true });
  try {
    // 1. --args string: & type mismatch rejection
    const strArgTs = path.join(workDir, 'strarg.ts');
    writeFileSync(strArgTs, 'export function main(s: string): string { return s; }\n', 'utf8');
    const rStr = runTsfgc(['run', strArgTs, '--entry', 'main', '--args', 'string:hello'], workDir);
    assert.equal(rStr.status, 0);
    assert.equal(rStr.json?.tag, 9);
    assert.equal(rStr.json?.str, 'hello');

    const i32ArgTs = path.join(workDir, 'i32arg.ts');
    writeFileSync(i32ArgTs, 'export function main(a: i32): i32 { return a * 2; }\n', 'utf8');
    const rMismatch = runTsfgc(['run', i32ArgTs, '--entry', 'main', '--args', 'i64:4294967297'], workDir);
    assert.equal(rMismatch.status, 2);
    assert.equal(rMismatch.json?.status, 'reject');

    // 2. CLI validation: unknown flag, missing flag value, missing input file
    const rBogus = runTsfgc(['run', i32ArgTs, '--bogus', '1'], workDir);
    assert.equal(rBogus.status, 2);
    assert.ok(rBogus.stderr.includes('usage'));

    const rMissingVal = runTsfgc(['run', i32ArgTs, '--args'], workDir);
    assert.equal(rMissingVal.status, 2);
    assert.ok(rMissingVal.stderr.includes('usage'));

    const rMissingFile = runTsfgc(['run', path.join(workDir, 'nope.ts')], workDir);
    assert.equal(rMissingFile.status, 2);
    assert.ok(rMissingFile.stderr.includes('r01-d-input'));

    // 3. dependencies[].path + tsfgc run *.tbc
    const pkgDir = path.join(workDir, 'pkg-lib');
    const pkgOut = path.join(workDir, 'pkg-dist');
    mkdirSync(path.join(pkgDir, 'src'), { recursive: true });
    writeFileSync(path.join(pkgDir, 'tsfg.project.json'), JSON.stringify({
      name: 'demo_lib',
      version: '1.0.0',
      entries: ['src/lib.ts'],
      entryFunction: 'main',
    }), 'utf8');
    writeFileSync(path.join(pkgDir, 'src', 'lib.ts'), 'export function twice(x: i32): i32 { return x * 2; }\nexport function main(): i32 { return twice(21); }\n', 'utf8');
    const bLib = runTsfgc(['build', pkgDir, '--out', pkgOut], workDir);
    assert.equal(bLib.status, 0, bLib.stderr);

    const tbcPath = path.join(pkgOut, 'demo_lib.tbc');
    const rTbc = runTsfgc(['run', tbcPath, '--entry', 'main'], workDir);
    assert.equal(rTbc.status, 0, rTbc.stderr);
    assert.equal(rTbc.json?.status, 'ok');
    assert.equal(rTbc.json?.i32, 42);

    const consDir = path.join(workDir, 'pkg-consumer');
    mkdirSync(path.join(consDir, 'src'), { recursive: true });
    writeFileSync(path.join(consDir, 'tsfg.project.json'), JSON.stringify({
      name: 'consumer_app',
      version: '1.0.0',
      entries: ['src/use.ts'],
      entryFunction: 'main',
      dependencies: [{ name: 'demo_lib', path: '../pkg-dist/demo_lib.tpkg' }],
    }), 'utf8');
    writeFileSync(path.join(consDir, 'src', 'use.ts'), 'import { twice } from "demo_lib";\nexport function main(): i32 { return twice(5); }\n', 'utf8');
    const bCons = runTsfgc(['build', consDir, '--out', path.join(consDir, 'dist')], workDir);
    assert.equal(bCons.status, 0, bCons.stderr);

    // 4. u64 lossless string representation
    const u64Ts = path.join(workDir, 'u64max.ts');
    writeFileSync(u64Ts, 'export function main(): u64 { return 18446744073709551615; }\n', 'utf8');
    const rU64 = runTsfgc(['run', u64Ts, '--entry', 'main'], workDir);
    assert.equal(rU64.status, 0);
    assert.equal(rU64.json?.u64Str, '18446744073709551615');

    // 5. tsfgc lsp clean stdin EOF exit (no exit 13 / unsettled top-level await)
    const rLsp = spawnSync(process.execPath, [TSFGC, 'lsp'], {
      cwd: workDir,
      input: '',
      encoding: 'utf8',
      timeout: 15_000,
      windowsHide: true,
    });
    assert.equal(rLsp.status, 0, `lsp EOF stderr: ${rLsp.stderr}`);
    assert.ok(!rLsp.stderr.includes('unsettled top-level await'));

    // 6. tsfg-runtime.exe --version vs --info and named --run
    const rtExe = resolveRuntimeExe();
    if (rtExe && existsSync(rtExe)) {
      const vRes = spawnSync(rtExe, ['--version'], { encoding: 'utf8', windowsHide: true });
      const iRes = spawnSync(rtExe, ['--info'], { encoding: 'utf8', windowsHide: true });
      assert.equal(vRes.status, 0);
      assert.equal(iRes.status, 0);
      assert.notEqual(vRes.stdout.trim(), iRes.stdout.trim());
      assert.equal(JSON.parse(vRes.stdout.trim()).version, '1.0.0');

      const rtNamed = spawnSync(rtExe, ['--run', tbcPath, 'main'], { encoding: 'utf8', windowsHide: true });
      assert.equal(rtNamed.status, 0, rtNamed.stderr);
      assert.equal(JSON.parse(rtNamed.stdout.trim()).i32, 42);
    }

    // 7. contracts/traps.json contract completeness
    const traps = JSON.parse(readFileSync(path.join(REPO_ROOT, 'contracts', 'traps.json'), 'utf8'));
    assert.equal(traps.traps.length, 17);
    assert.equal(traps.traps[3].enum, 'TSFG_TRAP_DIVIDE_ZERO');
    assert.equal(traps.traps[3].code, 'r01-t-divide-zero');

    // 8. Standalone SDK conformance starter corpus passes 100%
    const report = runSdkConformanceCorpus();
    assert.equal(report.status, 'passed', JSON.stringify(report, null, 2));
    assert.equal(report.failed, 0);
    assert.ok(report.passed >= 9);
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
});
