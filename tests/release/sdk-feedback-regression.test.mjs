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
import { TsfgLspServer } from '../../tooling/lsp/tsfg-lsp.mjs';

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

test('SDK Feedback Round 3: budget fuel=100k, StringView members, Map/Set for-of, stderr console, unknown cmd, AOT fuel parity, null optional chain, f16 binary16, narrow shift, TSFG_TEMP_DIR', async () => {
  const workDir = path.join(os.tmpdir(), `tsfg-sdk-fb3-${process.pid}-${Date.now()}`);
  mkdirSync(workDir, { recursive: true });
  try {
    // 1. bud-095: default fuel=100000 loop hits r01-t-fuel (not execution_abort)
    const budTs = path.join(workDir, 'bud095.ts');
    writeFileSync(budTs, 'export function main(): i32 { let i: i32 = 0; while (i < 99998) { i = i + 1; } return i; }\n', 'utf8');
    const rBudOk = runTsfgc(['run', budTs, '--entry', 'main'], workDir);
    assert.equal(rBudOk.status, 0, rBudOk.stderr);
    assert.equal(rBudOk.json?.status, 'ok');
    assert.equal(rBudOk.json?.i32, 99998);

    const budTrapTs = path.join(workDir, 'bud095_trap.ts');
    writeFileSync(budTrapTs, 'export function main(): i32 { let i: i32 = 0; while (true) { i = i + 1; } return i; }\n', 'utf8');
    const rBudTrap = runTsfgc(['run', budTrapTs, '--entry', 'main'], workDir);
    assert.equal(rBudTrap.status, 2);
    assert.equal(rBudTrap.json?.status, 'trap');
    assert.equal(rBudTrap.json?.code, 'r01-t-fuel');

    // 2. txt-097: StringView byteLength / byteAt / bounds trap (VM === AOT)
    const svSrc = `
export function testSv(): i32 {
  const v: StringView = stringView("abc");
  const n: u32 = v.byteLength;
  const b0: u8 = v.byteAt(0);
  const b2: u8 = v.byteAt(2);
  return toI32(n) + toI32(b0) - 97 + toI32(b2) - 99;
}
export function testSvOob(): u8 {
  const v: StringView = stringView("ab");
  return v.byteAt(5);
}
`;
    const vmSv = await runTsOnR05ZigVm(svSrc, { entry: 'testSv' });
    assert.equal(vmSv.result.status, 'ok');
    assert.equal(vmSv.result.i32, 3);
    const aotSv = await runTsOnWindowsAot(svSrc, { entry: 'testSv', emitPdb: false });
    assert.equal(aotSv.result.status, 'ok');
    assert.equal(aotSv.result.i32, 3);

    const vmSvOob = await runTsOnR05ZigVm(svSrc, { entry: 'testSvOob' });
    assert.equal(vmSvOob.result.status, 'trap');
    assert.equal(vmSvOob.result.code, 'r01-t-bounds');
    const aotSvOob = await runTsOnWindowsAot(svSrc, { entry: 'testSvOob', emitPdb: false });
    assert.equal(aotSvOob.result.status, 'trap');
    assert.equal(aotSvOob.result.code, 'r01-t-bounds');

    // 3. arr-17: Map & Set for-of iteration (VM === AOT)
    const collSrc = `
export function sumMap(): i32 {
  const m: Map<string, i32> = new Map<string, i32>();
  m.set("a", 1);
  m.set("b", 2);
  m.set("c", 10);
  m.delete("b");
  let s: i32 = 0;
  for (const [k, v] of m) {
    s = s + v + toI32(k.length);
  }
  return s;
}
export function sumSet(): i32 {
  const st: Set<i32> = new Set<i32>();
  st.add(4);
  st.add(9);
  st.add(4);
  let s: i32 = 0;
  for (const v of st) {
    s = s + v;
  }
  return s;
}
`;
    const vmMap = await runTsOnR05ZigVm(collSrc, { entry: 'sumMap' });
    assert.equal(vmMap.result.status, 'ok');
    assert.equal(vmMap.result.i32, 13);
    const aotMap = await runTsOnWindowsAot(collSrc, { entry: 'sumMap', emitPdb: false });
    assert.equal(aotMap.result.status, 'ok');
    assert.equal(aotMap.result.i32, 13);

    const vmSet = await runTsOnR05ZigVm(collSrc, { entry: 'sumSet' });
    assert.equal(vmSet.result.status, 'ok');
    assert.equal(vmSet.result.i32, 13);
    const aotSet = await runTsOnWindowsAot(collSrc, { entry: 'sumSet', emitPdb: false });
    assert.equal(aotSet.result.status, 'ok');
    assert.equal(aotSet.result.i32, 13);

    // 4. cli-14: console.warn / error / assert(false) -> stderr (VM & AOT CLI)
    const warnTs = path.join(workDir, 'warn.ts');
    writeFileSync(warnTs, 'export function main(): i32 { console.warn("w1"); console.error("e1"); console.assert(false, "a1"); return 1; }\n', 'utf8');
    const rWarnVm = runTsfgc(['run', warnTs, '--entry', 'main'], workDir);
    assert.equal(rWarnVm.status, 0);
    assert.ok(rWarnVm.stderr.includes('w1'), `VM stderr missing w1: ${rWarnVm.stderr}`);
    assert.ok(rWarnVm.stderr.includes('e1'), `VM stderr missing e1: ${rWarnVm.stderr}`);
    assert.ok(rWarnVm.stderr.includes('a1'), `VM stderr missing a1: ${rWarnVm.stderr}`);

    const rWarnAot = runTsfgc(['aot', warnTs, '--entry', 'main', '--run'], workDir);
    assert.equal(rWarnAot.status, 0);
    assert.ok(rWarnAot.stderr.includes('w1'), `AOT stderr missing w1: ${rWarnAot.stderr}`);
    assert.ok(rWarnAot.stderr.includes('e1'), `AOT stderr missing e1: ${rWarnAot.stderr}`);

    // 5. cli-16: unknown subcommand
    const rUnknown = runTsfgc(['frobnicate'], workDir);
    assert.equal(rUnknown.status, 2);
    assert.ok(rUnknown.stderr.includes('unknown command'), `expected 'unknown command', got: ${rUnknown.stderr}`);

    // 6. cli-17: AOT fuelConsumed matches VM fuelConsumed
    const fuelTs = path.join(workDir, 'fuel_eq.ts');
    writeFileSync(fuelTs, 'export function main(a: i32, b: i32): i32 { return a * b; }\n', 'utf8');
    const rFuelVm = runTsfgc(['run', fuelTs, '--entry', 'main', '--args', '6,7'], workDir);
    const rFuelAot = runTsfgc(['aot', fuelTs, '--entry', 'main', '--args', '6,7', '--run'], workDir);
    assert.equal(rFuelVm.status, 0);
    assert.equal(rFuelAot.status, 0);
    assert.equal(rFuelAot.json?.fuelConsumed, rFuelVm.json?.fuelConsumed);

    // 7. expr-09: optional chaining on narrowed null (VM === AOT)
    const optSrc = `
class C { x: i32 = 5; }
export function main(): i32 {
  const c: C | null = null;
  return c?.x ?? 9;
}
`;
    const vmOpt = await runTsOnR05ZigVm(optSrc, { entry: 'main' });
    assert.equal(vmOpt.result.status, 'ok');
    assert.equal(vmOpt.result.i32, 9);
    const aotOpt = await runTsOnWindowsAot(optSrc, { entry: 'main', emitPdb: false });
    assert.equal(aotOpt.result.status, 'ok');
    assert.equal(aotOpt.result.i32, 9);

    // 8. flt-09: IEEE-754 binary16 rounding + bit reinterpret + overflow trap (VM === AOT)
    const f16Src = `
export function checkRound(): bool {
  const x: f16 = toF16(1.1);
  const a: f16 = 1.5;
  const b: f16 = 0.1;
  const prod: f16 = a * b;
  const fromF64: f16 = toF16(1.5 * 0.1);
  const bits: u16 = f16ToU16Bits(x);
  const rt: f16 = u16BitsToF16(bits);
  return x === 1.099609375 && prod === 0.14990234375 && fromF64 === 0.1500244140625 && rt === x;
}
export function checkOverflow(): f16 {
  return toF16(100000.0);
}
`;
    const vmF16 = await runTsOnR05ZigVm(f16Src, { entry: 'checkRound' });
    assert.equal(vmF16.result.status, 'ok');
    assert.equal(vmF16.result.bool, true);
    const aotF16 = await runTsOnWindowsAot(f16Src, { entry: 'checkRound', emitPdb: false });
    assert.equal(aotF16.result.status, 'ok');
    assert.equal(aotF16.result.bool, true);

    const vmF16Ov = await runTsOnR05ZigVm(f16Src, { entry: 'checkOverflow' });
    assert.equal(vmF16Ov.result.status, 'trap');
    assert.equal(vmF16Ov.result.code, 'r01-t-narrow');
    const aotF16Ov = await runTsOnWindowsAot(f16Src, { entry: 'checkOverflow', emitPdb: false });
    assert.equal(aotF16Ov.result.status, 'trap');
    assert.equal(aotF16Ov.result.code, 'r01-t-narrow');

    // 9. num-15: 8/16-bit narrow shift count bounds (VM === AOT)
    const shiftSrc = `
export function shU8(n: i32): u8 { const a: u8 = 1; return a << n; }
export function shI16(n: i32): i16 { const a: i16 = 1; return a << n; }
`;
    const vmShOk = await runTsOnR05ZigVm(shiftSrc, { entry: 'shU8', args: ['7'] });
    assert.equal(vmShOk.result.status, 'ok');
    assert.equal(vmShOk.result.u32, 128);
    const vmShTrap = await runTsOnR05ZigVm(shiftSrc, { entry: 'shU8', args: ['8'] });
    assert.equal(vmShTrap.result.status, 'trap');
    assert.equal(vmShTrap.result.code, 'r01-t-shift-count');
    const aotShTrap = await runTsOnWindowsAot(shiftSrc, { entry: 'shU8', args: ['8'], emitPdb: false });
    assert.equal(aotShTrap.result.status, 'trap');
    assert.equal(aotShTrap.result.code, 'r01-t-shift-count');

    const vmSh16Trap = await runTsOnR05ZigVm(shiftSrc, { entry: 'shI16', args: ['16'] });
    assert.equal(vmSh16Trap.result.status, 'trap');
    assert.equal(vmSh16Trap.result.code, 'r01-t-shift-count');
    const aotSh16Trap = await runTsOnWindowsAot(shiftSrc, { entry: 'shI16', args: ['16'], emitPdb: false });
    assert.equal(aotSh16Trap.result.status, 'trap');
    assert.equal(aotSh16Trap.result.code, 'r01-t-shift-count');

    // 10. TSFG_TEMP_DIR honored by run-conformance.mjs
    const customTmp = path.join(workDir, 'custom-tmp');
    mkdirSync(customTmp, { recursive: true });
    const prevTmp = process.env.TSFG_TEMP_DIR;
    process.env.TSFG_TEMP_DIR = customTmp;
    try {
      const conf = runSdkConformanceCorpus();
      assert.equal(conf.status, 'passed');
    } finally {
      if (prevTmp === undefined) delete process.env.TSFG_TEMP_DIR;
      else process.env.TSFG_TEMP_DIR = prevTmp;
    }

    // 11. Round-4: optional property missing-slot reads, reversed-order interface literals, object & array destructuring defaults (VM === AOT)
    const r4DestrSrc = `
interface O { a: i32; b?: i32; }
interface Rev { b?: i32; a: i32; }
class Impl implements O { a: i32 = 4; }
export function optRead(): i32 {
  const o: O = { a: 1 };
  return o.b ?? 9;
}
export function optDestr(): i32 {
  const o: O = { a: 1 };
  const { a, b = 9 } = o;
  return a + b;
}
export function revOrder(): i32 {
  const r: Rev = { a: 7 };
  return r.a * 10 + (r.b ?? 3);
}
export function implMissingOpt(): i32 {
  const o: O = new Impl();
  return o.a * 10 + (o.b ?? 5);
}
export function arrDestrDef(): i32 {
  const [p, q = 2] = [1];
  const [r, s = 8] = [10, 20];
  let x: i32 = 0;
  let y: i32 = 0;
  [x, y = 6] = [4];
  return p + q + r + s + x + y;
}
export function explicitOobStillTraps(): i32 {
  const xs: i32[] = [1];
  return xs[1];
}
`;
    for (const [entry, expected] of [
      ['optRead', 9],
      ['optDestr', 10],
      ['revOrder', 73],
      ['implMissingOpt', 45],
      ['arrDestrDef', 43],
    ]) {
      const vmRes = await runTsOnR05ZigVm(r4DestrSrc, { entry });
      assert.equal(vmRes.result.status, 'ok', `VM ${entry}: ${JSON.stringify(vmRes.result)}`);
      assert.equal(vmRes.result.i32, expected, `VM ${entry}`);
      const aotRes = await runTsOnWindowsAot(r4DestrSrc, { entry, emitPdb: false });
      assert.equal(aotRes.result.status, 'ok', `AOT ${entry}: ${JSON.stringify(aotRes.result)}`);
      assert.equal(aotRes.result.i32, expected, `AOT ${entry}`);
    }
    const vmOob = await runTsOnR05ZigVm(r4DestrSrc, { entry: 'explicitOobStillTraps' });
    assert.equal(vmOob.result.status, 'trap');
    assert.equal(vmOob.result.code, 'r01-t-bounds');
    const aotOob = await runTsOnWindowsAot(r4DestrSrc, { entry: 'explicitOobStillTraps', emitPdb: false });
    assert.equal(aotOob.result.status, 'trap');
    assert.equal(aotOob.result.code, 'r01-t-bounds');

    // 12. Round-4: optional call f?.() on null-narrowed and non-null receivers (VM === AOT)
    const r4OptCallSrc = `
export function optCallNull(): i32 {
  const f: (() => i32) | null = null;
  return f?.() ?? 8;
}
export function optCallNonNull(): i32 {
  const f: (() => i32) | null = (): i32 => 5;
  return f?.() ?? 8;
}
`;
    for (const [entry, expected] of [['optCallNull', 8], ['optCallNonNull', 5]]) {
      const vmRes = await runTsOnR05ZigVm(r4OptCallSrc, { entry });
      assert.equal(vmRes.result.status, 'ok', `VM ${entry}`);
      assert.equal(vmRes.result.i32, expected, `VM ${entry}`);
      const aotRes = await runTsOnWindowsAot(r4OptCallSrc, { entry, emitPdb: false });
      assert.equal(aotRes.result.status, 'ok', `AOT ${entry}`);
      assert.equal(aotRes.result.i32, expected, `AOT ${entry}`);
    }

    // 13. Round-4: deterministic r01-forbid-* / r01-unsupported-* diagnostics without TS noise
    const diagCases = [
      ['with_stmt', 'export function main(): i32 { const o = { a: 1 }; with (o) { return 1; } }', 'r01-forbid-with'],
      ['reflect', 'export function main(): i32 { const o = { a: 1 }; return Reflect.has(o, "a") ? 1 : 0; }', 'r01-forbid-reflect'],
      ['dyn_import', 'export function main(): i32 { const p = import("./x"); return 1; }', 'r01-forbid-dynamic-import'],
      ['json', 'export function main(): string { return JSON.stringify(1); }', 'r01-unsupported-stdlib'],
      ['date', 'export function main(): i32 { return toI32(Date.now()); }', 'r01-unsupported-stdlib'],
      ['obj_keys', 'export function main(): i32 { const o = { a: 1, b: 2 }; return toI32(Object.keys(o).length); }', 'r01-unsupported-stdlib'],
      ['arr_isarr', 'export function main(): bool { const xs: i32[] = [1]; return Array.isArray(xs); }', 'r01-unsupported-stdlib'],
      ['bigint', 'export function main(): i32 { const x = BigInt(1); return 1; }', 'r01-unsupported-stdlib'],
      ['symbol', 'export function main(): i32 { const s = Symbol("a"); return 1; }', 'r01-unsupported-stdlib'],
      ['promise', 'export function main(): i32 { const p = Promise.resolve(1); return 1; }', 'r01-unsupported-async'],
    ];
    for (const [name, src, expectCode] of diagCases) {
      const f = path.join(workDir, `diag_${name}.ts`);
      writeFileSync(f, src, 'utf8');
      const r = spawnSync(process.execPath, [TSFGC, 'run', f, '--entry', 'main'], { encoding: 'utf8' });
      assert.equal(r.status, 2, `${name}: expected check exit 2, got ${r.status} stderr=${r.stderr}`);
      assert.ok(r.stderr.includes(expectCode), `${name}: expected ${expectCode} in stderr=${r.stderr}`);
      assert.ok(!r.stderr.includes('r01-d-scalar-type'), `${name}: unexpected cascading r01-d-scalar-type in stderr=${r.stderr}`);
    }

    // 14. Round-5: stringViewToString alias, narrow integer literal `as u8`/`as u16`/`as i8`/`as i16`, array rest destructuring, and built-in Error (VM === AOT)
    const r5Src = `
export function svAlias(): string {
  const v: StringView = stringView("abc");
  return stringViewToString(v);
}
export function litAsU16(): u16 { return 5 as u16; }
export function litAsU8(): u8 { return 255 as u8; }
export function litAsI16(): i16 { return -42 as i16; }
export function litAsI8(): i8 { return -7 as i8; }
export function unionNarrowU16(x: u16 | null): u16 {
  if (x === null) return 0 as u16;
  return x as u16;
}
export function arrRestDestr(): i32 {
  const [first, ...rest] = [1, 2, 3];
  let a: i32 = 0;
  let tail: i32[] = [];
  [a, ...tail] = [10, 20, 30, 40];
  return first + toI32(rest.length) + rest[1] + a + toI32(tail.length) + tail[2];
}
export function throwBuiltinError(): string {
  try {
    throw new Error("boom");
  } catch (e) {
    if (e instanceof Error) {
      return e.name + ":" + e.message;
    }
    return "miss";
  }
}
`;
    const vmSvAlias = await runTsOnR05ZigVm(r5Src, { entry: 'svAlias' });
    assert.equal(vmSvAlias.result.status, 'ok');
    assert.equal(vmSvAlias.result.str, 'abc');
    const aotSvAlias = await runTsOnWindowsAot(r5Src, { entry: 'svAlias', emitPdb: false });
    assert.equal(aotSvAlias.result.status, 'ok');
    assert.equal(String.fromCharCode(...aotSvAlias.result.stringUnits), 'abc');

    for (const [entry, field, expected, expectedTag] of [
      ['litAsU16', 'u32', 5, 11],
      ['litAsU8', 'u32', 255, 11],
      ['litAsI16', 'i32', -42, 3],
      ['litAsI8', 'i32', -7, 3],
      ['arrRestDestr', 'i32', 59, 3],
    ]) {
      const vmRes = await runTsOnR05ZigVm(r5Src, { entry });
      assert.equal(vmRes.result.status, 'ok', `VM ${entry}: ${JSON.stringify(vmRes.result)}`);
      assert.equal(vmRes.result[field], expected, `VM ${entry}`);
      assert.equal(vmRes.result.tag, expectedTag, `VM ${entry} tag`);
      const aotRes = await runTsOnWindowsAot(r5Src, { entry, emitPdb: false });
      assert.equal(aotRes.result.status, 'ok', `AOT ${entry}: ${JSON.stringify(aotRes.result)}`);
      assert.equal(aotRes.result[field], expected, `AOT ${entry}`);
      assert.equal(aotRes.result.tag, expectedTag, `AOT ${entry} tag`);
    }

    const vmErr = await runTsOnR05ZigVm(r5Src, { entry: 'throwBuiltinError' });
    assert.equal(vmErr.result.status, 'ok');
    assert.equal(vmErr.result.str, 'Error:boom');
    const aotErr = await runTsOnWindowsAot(r5Src, { entry: 'throwBuiltinError', emitPdb: false });
    assert.equal(aotErr.result.status, 'ok');
    assert.equal(String.fromCharCode(...aotErr.result.stringUnits), 'Error:boom');

    // 15. Round-6: Error subclass inheritance (implicit & explicit super), instanceof Error/Sub, and unnarrowed catch diagnostics (VM === AOT)
    const r6ErrSubSrc = `
class ImplicitSub extends Error { code: i32 = 7; }
class ExplicitSub extends Error {
  code: i32;
  constructor(m: string, c: i32) { super(m); this.code = c; }
}
export function implicitSubTest(): string {
  try { throw new ImplicitSub("hello"); }
  catch (e) {
    if (e instanceof ImplicitSub && e instanceof Error) {
      return e.name + ":" + e.message + ":" + e.code.toString();
    }
    return "miss";
  }
}
export function explicitSubAsBase(): string {
  try { throw new ExplicitSub("yo", 9); }
  catch (e) {
    if (e instanceof Error) {
      return e.name + ":" + e.message;
    }
    return "miss";
  }
}
`;
    for (const [entry, expected] of [
      ['implicitSubTest', 'Error:hello:7'],
      ['explicitSubAsBase', 'Error:yo'],
    ]) {
      const vmRes = await runTsOnR05ZigVm(r6ErrSubSrc, { entry });
      assert.equal(vmRes.result.status, 'ok', `VM ${entry}: ${JSON.stringify(vmRes.result)}`);
      assert.equal(vmRes.result.str, expected, `VM ${entry}`);
      const aotRes = await runTsOnWindowsAot(r6ErrSubSrc, { entry, emitPdb: false });
      assert.equal(aotRes.result.status, 'ok', `AOT ${entry}: ${JSON.stringify(aotRes.result)}`);
      assert.equal(String.fromCharCode(...aotRes.result.stringUnits), expected, `AOT ${entry}`);
    }
    const catchUnnarrowedFile = path.join(workDir, 'catch_unnarrowed.ts');
    writeFileSync(catchUnnarrowedFile, 'export function main(): string { try { throw new Error("bad"); } catch (e) { return e.message; } }\n', 'utf8');
    const rCatchUnnarrowed = spawnSync(process.execPath, [TSFGC, 'run', catchUnnarrowedFile, '--entry', 'main'], { encoding: 'utf8' });
    assert.equal(rCatchUnnarrowed.status, 2);
    assert.ok(rCatchUnnarrowed.stderr.includes('r01-unknown-narrowing'), rCatchUnnarrowed.stderr);
    assert.ok(!rCatchUnnarrowed.stderr.includes('r01-d-scalar-type'), rCatchUnnarrowed.stderr);

    const catchAsFile = path.join(workDir, 'catch_as_err.ts');
    writeFileSync(catchAsFile, 'export function main(): string { try { throw new Error("bad"); } catch (e) { const err: Error = e as Error; return err.message; } }\n', 'utf8');
    const rCatchAs = spawnSync(process.execPath, [TSFGC, 'run', catchAsFile, '--entry', 'main'], { encoding: 'utf8' });
    assert.equal(rCatchAs.status, 2);
    assert.ok(rCatchAs.stderr.includes("instanceof Error"), rCatchAs.stderr);
    assert.ok(!rCatchAs.stderr.includes("class:tsfg:Error"), rCatchAs.stderr);

    // 16. Round-7: Math.sign bit-exact ECMA-262 parity (-3 -> -1, 3 -> 1, +0 -> +0, -0 -> -0, NaN -> canonical NaN) (VM === AOT)
    const r7MathSignSrc = `
export function signNeg(): f64 { return Math.sign(-3.0); }
export function signPos(): f64 { return Math.sign(3.0); }
export function signPosZero(): f64 { return Math.sign(0.0); }
export function signNegZero(): f64 { const z: f64 = 0.0; return Math.sign(z * -1.0); }
export function signNan(): f64 { const z: f64 = 0.0; return Math.sign(z / z); }
`;
    for (const [entry, expectedBits] of [
      ['signNeg', 'bff0000000000000'],
      ['signPos', '3ff0000000000000'],
      ['signPosZero', '0000000000000000'],
      ['signNegZero', '8000000000000000'],
      ['signNan', '7ff8000000000000'],
    ]) {
      const vmRes = await runTsOnR05ZigVm(r7MathSignSrc, { entry });
      assert.equal(vmRes.result.status, 'ok', `VM ${entry}`);
      assert.equal(vmRes.result.f64Bits, expectedBits, `VM ${entry}`);
      const aotRes = await runTsOnWindowsAot(r7MathSignSrc, { entry, emitPdb: false });
      assert.equal(aotRes.result.status, 'ok', `AOT ${entry}`);
      assert.equal(aotRes.result.f64Bits, expectedBits, `AOT ${entry}`);
    }

    // 17. Round-9: tsfg-prelude.d.ts strong-typed Math/Number/console/Error parity & tsfg-lsp verification
    const preludeText = readFileSync(path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts'), 'utf8');
    const mathBlockMatch = preludeText.match(/interface Math \{([\s\S]*?)\n\}/);
    assert.ok(mathBlockMatch, 'tsfg-prelude.d.ts must declare interface Math');
    const mathBlock = mathBlockMatch[1];
    for (const c of ['PI', 'E', 'SQRT2', 'LN2', 'LN10']) {
      assert.match(mathBlock, new RegExp(`readonly\\s+${c}:\\s*f64;`), `Math missing constant ${c}`);
    }
    const expectedMathMethods = [
      'abs', 'min', 'max', 'floor', 'ceil', 'round', 'trunc', 'sqrt', 'pow',
      'sin', 'cos', 'tan', 'atan2', 'log', 'exp', 'imul', 'clz32', 'fround', 'sign',
    ];
    for (const m of expectedMathMethods) {
      assert.match(mathBlock, new RegExp(`\\b${m}\\(`), `Math missing method ${m}`);
    }
    const declaredMathMethods = [...mathBlock.matchAll(/^\s*([a-zA-Z0-9_]+)\(/gm)].map((x) => x[1]);
    assert.equal(declaredMathMethods.length, 19, `expected exact 19 Math methods, got ${declaredMathMethods.length}: ${declaredMathMethods.join(',')}`);
    assert.ok(!/\brandom\s*\(/.test(mathBlock), 'Math must NOT declare non-deterministic random()');
    assert.match(preludeText, /declare var Math: Math;/);

    const numBlockMatch = preludeText.match(/interface NumberConstructor \{([\s\S]*?)\n\}/);
    assert.ok(numBlockMatch, 'tsfg-prelude.d.ts must declare interface NumberConstructor');
    for (const k of ['NaN', 'POSITIVE_INFINITY', 'NEGATIVE_INFINITY', 'MAX_SAFE_INTEGER', 'MIN_SAFE_INTEGER', 'isNaN', 'isFinite', 'isInteger']) {
      assert.ok(numBlockMatch[1].includes(k), `NumberConstructor missing ${k}`);
    }
    assert.match(preludeText, /declare var Number: NumberConstructor;/);

    const consoleBlockMatch = preludeText.match(/interface Console \{([\s\S]*?)\n\}/);
    assert.ok(consoleBlockMatch, 'tsfg-prelude.d.ts must declare interface Console');
    for (const k of ['log(', 'warn(', 'error(', 'assert(']) {
      assert.ok(consoleBlockMatch[1].includes(k), `Console missing ${k}`);
    }
    assert.match(preludeText, /declare var console: Console;/);
    // Ensure declaration-merging compatibility with standard TS lib.d.ts (no conflicting `declare const` or `declare class Error`)
    assert.ok(!/declare\s+const\s+(Math|Number|console)\b/.test(preludeText));
    assert.ok(!/declare\s+class\s+Error\b/.test(preludeText));
    assert.match(preludeText, /interface ErrorConstructor \{/);
    assert.match(preludeText, /declare var Error: ErrorConstructor;/);
    // Round-10 P1-6: Read<T>/Write<T>/Query<T> unwrap directly to component fields (no .value wrapper)
    assert.match(preludeText, /type UnwrapAccess<A>/);
    assert.match(preludeText, /type QueryRow<T extends readonly unknown\[\]>/);
    assert.match(preludeText, /interface Query<T extends readonly unknown\[\]> \{\s*\[Symbol\.iterator\]\(\): Iterator<QueryRow<T>>;/);
    assert.ok(!/interface Read<T> \{[^}]*?\bvalue:/.test(preludeText), 'Read<T> must not wrap component in .value');
    assert.ok(!/interface Write<T> \{[^}]*?\bvalue:/.test(preludeText), 'Write<T> must not wrap component in .value');

    const lsp = new TsfgLspServer();
    try {
      lsp.handleMessage({ id: 1, jsonrpc: '2.0', method: 'initialize', params: {} });
      const lspGood = lsp.handleMessage({
        jsonrpc: '2.0',
        method: 'textDocument/didOpen',
        params: {
          textDocument: {
            uri: 'file:///prelude-check/ok.ts',
            text: [
              'export function ok(x: f64): f64 {',
              '  const a: i32 = Math.imul(3, 4);',
              '  const b: i32 = Math.clz32(16);',
              '  const c: f32 = Math.fround(1.5);',
              '  const d: f64 = Math.sign(x) + Math.PI + Math.E + Math.SQRT2 + Math.LN2 + Math.LN10;',
              '  if (Number.isInteger(a) && Number.isFinite(Number.MAX_SAFE_INTEGER)) {',
              '    console.log(a, b, c, d);',
              '    console.warn("w");',
              '    console.error("e");',
              '    console.assert(true, "a");',
              '  }',
              '  return d;',
              '}',
            ].join('\n'),
          },
        },
      });
      assert.equal(lspGood.params.diagnostics.length, 0, JSON.stringify(lspGood.params.diagnostics));

      const lspBad = lsp.handleMessage({
        jsonrpc: '2.0',
        method: 'textDocument/didOpen',
        params: {
          textDocument: {
            uri: 'file:///prelude-check/bad.ts',
            text: 'export function bad(): f64 { return Math.random(); }\n',
          },
        },
      });
      assert.ok(lspBad.params.diagnostics.length > 0, 'tsfg-lsp must reject Math.random()');
    } finally {
      lsp.close();
    }

    // 18. Round-9 AOT-vs-VM parity: AOT string "str" output, AOT managed_exception "r01-e-uncaught", AOT do-while fuel parity, VM u64/u32 tag preservation
    const r9StrTs = path.join(workDir, 'r9_str.ts');
    writeFileSync(r9StrTs, 'export function main(): string { return "boom\\n\\"ok\\""; }\n', 'utf8');
    const r9StrVm = runTsfgc(['run', r9StrTs, '--entry', 'main'], workDir);
    const r9StrAot = runTsfgc(['aot', r9StrTs, '--entry', 'main', '--run'], workDir);
    assert.equal(r9StrVm.status, 0);
    assert.equal(r9StrAot.status, 0);
    assert.equal(r9StrAot.json?.tag, 9);
    assert.equal(r9StrAot.json?.str, 'boom\n"ok"');
    assert.equal(r9StrAot.json?.str, r9StrVm.json?.str);
    assert.equal(r9StrAot.json?.i32, 0);

    const r9ExcTs = path.join(workDir, 'r9_exc.ts');
    writeFileSync(r9ExcTs, 'export function main(): i32 { throw new Error("unhandled"); }\n', 'utf8');
    const r9ExcVm = runTsfgc(['run', r9ExcTs, '--entry', 'main'], workDir);
    const r9ExcAot = runTsfgc(['aot', r9ExcTs, '--entry', 'main', '--run'], workDir);
    assert.equal(r9ExcVm.status, 2);
    assert.equal(r9ExcAot.status, 2);
    assert.equal(r9ExcAot.json?.status, 'managed_exception');
    assert.equal(r9ExcAot.json?.code, 'r01-e-uncaught');
    assert.equal(r9ExcAot.json?.code, r9ExcVm.json?.code);

    const r9DoWhileTs = path.join(workDir, 'r9_dowhile.ts');
    writeFileSync(r9DoWhileTs, 'export function main(): i32 { let i: i32 = 0; do { i = i + 1; } while (i < 3); return i; }\n', 'utf8');
    const r9DwVm = runTsfgc(['run', r9DoWhileTs, '--entry', 'main'], workDir);
    const r9DwAot = runTsfgc(['aot', r9DoWhileTs, '--entry', 'main', '--run'], workDir);
    assert.equal(r9DwVm.status, 0);
    assert.equal(r9DwAot.status, 0);
    assert.equal(r9DwVm.json?.i32, 3);
    assert.equal(r9DwAot.json?.i32, 3);
    assert.equal(r9DwVm.json?.fuelConsumed, 4);
    assert.equal(r9DwAot.json?.fuelConsumed, 4);

    const r9U64Src = `
export function u64WrapAdd(): u64 { const a: u64 = 18446744073709551615; return a + 1; }
export function u64Sub(): u64 { const a: u64 = 0; return a - 1; }
export function u64BitAnd(): u64 { const a: u64 = 4294967297; const b: u64 = 4294967296; return a & b; }
export function u64Shl(): u64 { const a: u64 = 1; return a << 40; }
export function u32BitOr(): u32 { const a: u32 = 1; const b: u32 = 2; return a | b; }
`;
    for (const [entry, expectedTag, expectedU64] of [
      ['u64WrapAdd', 12, '0'],
      ['u64Sub', 12, '18446744073709551615'],
      ['u64BitAnd', 12, '4294967296'],
      ['u64Shl', 12, '1099511627776'],
      ['u32BitOr', 11, '3'],
    ]) {
      const vmRes = await runTsOnR05ZigVm(r9U64Src, { entry });
      const aotRes = await runTsOnWindowsAot(r9U64Src, { entry, emitPdb: false });
      assert.equal(vmRes.result.status, 'ok', `VM ${entry}`);
      assert.equal(aotRes.result.status, 'ok', `AOT ${entry}`);
      assert.equal(vmRes.result.tag, expectedTag, `VM ${entry} tag`);
      assert.equal(aotRes.result.tag, expectedTag, `AOT ${entry} tag`);
      assert.equal(vmRes.result.u64Str, expectedU64, `VM ${entry} val`);
      assert.equal(aotRes.result.u64Str, expectedU64, `AOT ${entry} val`);
    }

    // 19. Round-10: Loop closure capture (for/while/do-while/for-of + continue), Number.isNaN/isFinite/isInteger, logical assignment short-circuit, and cyclic module TDZ (VM === AOT)
    const r10Src = `
export function loopForOfVar(): i32 {
  const fns: (() => i32)[] = [];
  for (const v of [1, 2, 3]) { fns.push((): i32 => v); }
  return fns[0]() * 100 + fns[1]() * 10 + fns[2]();
}
export function loopForBodyConst(): i32 {
  const fns: (() => i32)[] = [];
  for (let i: i32 = 0; i < 3; i = i + 1) { const x: i32 = i * 10; fns.push((): i32 => x); }
  return fns[0]() * 100 + fns[1]() * 10 + fns[2]();
}
export function loopForContinue(): i32 {
  const fns: (() => i32)[] = [];
  for (let i: i32 = 0; i < 3; i = i + 1) { if (i === 1) continue; fns.push((): i32 => i); }
  return fns[0]() * 100 + fns[1]() * 10;
}
export function loopWhileConst(): i32 {
  const fns: (() => i32)[] = [];
  let i: i32 = 0;
  while (i < 3) { const x: i32 = i * 10; fns.push((): i32 => x); i = i + 1; }
  return fns[0]() * 100 + fns[1]() * 10 + fns[2]();
}
export function loopDoWhileConst(): i32 {
  const fns: (() => i32)[] = [];
  let i: i32 = 0;
  do { const x: i32 = i * 10; fns.push((): i32 => x); i = i + 1; } while (i < 3);
  return fns[0]() * 100 + fns[1]() * 10 + fns[2]();
}
export function loopForOfBodyConst(): i32 {
  const fns: (() => i32)[] = [];
  for (const v of [1, 2, 3]) { const x: i32 = v * 10; fns.push((): i32 => x); }
  return fns[0]() * 100 + fns[1]() * 10 + fns[2]();
}
export function numberPredicates(): i32 {
  const nan: f64 = 0.0 / 0.0;
  const inf: f64 = 1.0 / 0.0;
  let r: i32 = 0;
  if (Number.isNaN(nan)) r += 1;
  if (Number.isFinite(1.5)) r += 10;
  if (!Number.isFinite(inf)) r += 100;
  if (Number.isInteger(3.0)) r += 1000;
  if (!Number.isInteger(3.5)) r += 10000;
  if (!Number.isNaN("abc")) r += 100000;
  if (Number.isInteger(42 as i32)) r += 1000000;
  return r;
}
let laCalls: i32 = 0;
function laBump(v: i32): i32 { laCalls = laCalls + 1; return v; }
export function logicalAssignShortCircuit(): i32 {
  laCalls = 0;
  let a: i32 = 1;
  a ||= laBump(5);
  let b: i32 = 0;
  b &&= laBump(7);
  let c: i32 | null = 9;
  c ??= laBump(3);
  let d: i32 | null = null;
  d ??= laBump(100);
  const arr: (i32 | null)[] = [7, null];
  arr[0] ??= laBump(50);
  arr[1] ??= laBump(20);
  return d + (arr[1] ?? 0) + laCalls;
}
`;
    for (const [entry, expected] of [
      ['loopForOfVar', 123],
      ['loopForBodyConst', 120],
      ['loopForContinue', 20],
      ['loopWhileConst', 120],
      ['loopDoWhileConst', 120],
      ['loopForOfBodyConst', 1230],
      ['numberPredicates', 1111111],
      ['logicalAssignShortCircuit', 122],
    ]) {
      const vmRes = await runTsOnR05ZigVm(r10Src, { entry });
      const aotRes = await runTsOnWindowsAot(r10Src, { entry, emitPdb: false });
      assert.equal(vmRes.result.status, 'ok', `VM ${entry}: ${JSON.stringify(vmRes.result)}`);
      assert.equal(aotRes.result.status, 'ok', `AOT ${entry}: ${JSON.stringify(aotRes.result)}`);
      assert.equal(vmRes.result.i32, expected, `VM ${entry}`);
      assert.equal(aotRes.result.i32, expected, `AOT ${entry}`);
    }

    // Cyclic module const init -> BOTH VM and AOT trap r01-t-tdz
    const cycDir = path.join(workDir, 'cyclic-tdz');
    mkdirSync(cycDir, { recursive: true });
    writeFileSync(path.join(cycDir, 'a.ts'), 'import { b } from "./b"; export const a: i32 = b + 1;\n', 'utf8');
    writeFileSync(path.join(cycDir, 'b.ts'), 'import { c } from "./c"; export const b: i32 = c + 1;\n', 'utf8');
    writeFileSync(path.join(cycDir, 'c.ts'), 'import { a } from "./a"; export const c: i32 = a + 1;\n', 'utf8');
    writeFileSync(path.join(cycDir, 'main.ts'), 'import { a } from "./a"; export function main(): i32 { return a; }\n', 'utf8');
    const rCycVm = runTsfgc(['run', path.join(cycDir, 'main.ts'), '--entry', 'main'], cycDir);
    const rCycAot = runTsfgc(['aot', path.join(cycDir, 'main.ts'), '--entry', 'main', '--run'], cycDir);
    assert.equal(rCycVm.status, 2);
    assert.equal(rCycAot.status, 2);
    assert.equal(rCycVm.json?.status, 'trap');
    assert.equal(rCycAot.json?.status, 'trap');
    assert.equal(rCycVm.json?.code, 'r01-t-tdz');
    assert.equal(rCycAot.json?.code, 'r01-t-tdz');

    // 20. Round-10 P0-3: AOT finally executes with clean exception state and restores pending exception on normal completion (or overrides on return/throw)
    const finExcSrc = `
let seq: i32 = 0;
function step(n: i32): i32 { seq = seq * 10 + n; return seq; }
export function nestedFinally(): i32 {
  seq = 0;
  try {
    try { step(1); throw 0; } finally { step(2); }
  } catch (e) { step(3); } finally { step(4); }
  return seq;
}
export function catchThrowFinally(): i32 {
  seq = 0;
  try {
    try { step(1); throw 10; } catch (e) { step(2); throw 20; } finally { step(3); }
  } catch (e2) { step(4); }
  return seq;
}
export function finallyOverridesThrow(): i32 {
  seq = 0;
  try { step(1); throw 99; } finally { step(2); return seq; }
}
`;
    for (const [entry, expected] of [
      ['nestedFinally', 1234],
      ['catchThrowFinally', 1234],
      ['finallyOverridesThrow', 12],
    ]) {
      const vmRes = await runTsOnR05ZigVm(finExcSrc, { entry });
      const aotRes = await runTsOnWindowsAot(finExcSrc, { entry, emitPdb: false });
      assert.equal(vmRes.result.status, 'ok', `VM ${entry}: ${JSON.stringify(vmRes.result)}`);
      assert.equal(aotRes.result.status, 'ok', `AOT ${entry}: ${JSON.stringify(aotRes.result)}`);
      assert.equal(vmRes.result.i32, expected, `VM ${entry}`);
      assert.equal(aotRes.result.i32, expected, `AOT ${entry}`);
    }

  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('SDK Feedback Round 11: String (charAt, padStart, padEnd, replace, replaceAll), Array (splice, stable sort), Map/Set (keys, values, entries) parity (VM === AOT)', async () => {
  const r11StdlibSrc = `
class Tagged {
  key: i32;
  id: i32;
  constructor(key: i32, id: i32) {
    this.key = key;
    this.id = id;
  }
}

export function testStringCharAt(): string {
  const s = "a\uD83D\uDE00z";
  return [
    "abc".charAt(),
    "abc".charAt(1),
    "abc".charAt(-1),
    "abc".charAt(9),
    "".charAt(0),
    s.charAt(0),
    s.charAt(1) + s.charAt(2),
    s.charAt(3),
  ].join("|");
}

export function testStringPad(): string {
  return [
    "5".padStart(3),
    "5".padStart(3, "0"),
    "5".padStart(5, "ab"),
    "abc".padStart(2, "0"),
    "abc".padStart(-5, "0"),
    "abc".padStart(6, ""),
    "5".padEnd(3),
    "5".padEnd(3, "0"),
    "5".padEnd(6, "xy"),
    "abc".padEnd(2, "0"),
    "abc".padEnd(-3, "0"),
    "abc".padEnd(6, ""),
  ].join("|");
}

export function testStringReplace(): string {
  return [
    "a-b-a-b".replace("a", "X"),
    "a-b-a-b".replace("z", "X"),
    "abc".replace("", "!"),
    "".replace("", "hi"),
    "a-b-a-b".replaceAll("a", "XX"),
    "aaaa".replaceAll("aa", "b"),
    "abc".replaceAll("z", "Q"),
    "ab".replaceAll("", "-"),
    "".replaceAll("", "!"),
  ].join("|");
}

export function testArraySplice(): string {
  const a: i32[] = [10, 20, 30, 40, 50];
  const d1 = a.splice(1, 2, 99, 100, 101);
  const d2 = a.splice(-2, 1);
  const d3 = a.splice(2);
  const b: string[] = ["x", "y", "z"];
  const extra: string[] = ["p", "q"];
  const d4 = b.splice(1, 0, ...extra);
  const d5 = b.splice(10, 5, "end");
  const d6 = b.splice(-100, -5, "start");
  return [
    a.join(","),
    d1.join(","),
    d2.join(","),
    d3.join(","),
    b.join(","),
    d4.join(","),
    d5.join(","),
    d6.join(","),
  ].join("|");
}

export function testArraySort(): string {
  const nums: i32[] = [10, 2, 1, 20, 3];
  const ref = nums.sort();
  const sameRef = ref === nums ? "same" : "diff";
  const defOrder = nums.join(",");

  const desc: i32[] = [5, 1, 9, 2, 7];
  desc.sort((a: i32, b: i32): i32 => (b - a) as i32);

  const floats: f64[] = [1.8, 1.2, 1.5, 1.1, 1.9];
  floats.sort((a: f64, b: f64): f64 => a - b);

  const items: Tagged[] = [
    new Tagged(2, 1),
    new Tagged(1, 2),
    new Tagged(2, 3),
    new Tagged(1, 4),
    new Tagged(2, 5),
    new Tagged(0, 6),
    new Tagged(1, 7),
  ];
  let bias: i32 = 0;
  items.sort((x: Tagged, y: Tagged): i32 => ((x.key + bias) - (y.key + bias)) as i32);
  const stableIds: string[] = [];
  for (let i: u32 = 0; i < items.length; i = (i + 1) as u32) {
    stableIds.push(items[i].key.toString() + ":" + items[i].id.toString());
  }

  const empty: i32[] = [];
  empty.sort((a: i32, b: i32): i32 => (a - b) as i32);
  const single: i32[] = [42];
  single.sort((a: i32, b: i32): i32 => (a - b) as i32);

  let caught = "none";
  try {
    const boom: i32[] = [3, 1, 2];
    boom.sort((a: i32, b: i32): i32 => {
      if (a === 1 || b === 1) throw new Error("cmp-boom");
      return (a - b) as i32;
    });
  } catch (e) {
    if (e instanceof Error) caught = e.message;
  }

  return [
    sameRef,
    defOrder,
    desc.join(","),
    floats.join(","),
    stableIds.join(","),
    empty.length.toString(),
    single.join(","),
    caught,
  ].join("|");
}

export function testMapSetIterators(): string {
  const m = new Map<string, i32>();
  m.set("a", 1);
  m.set("b", 2);
  m.set("c", 3);
  m.delete("b");
  m.set("b", 20);
  const mk: string[] = [];
  for (const k of m.keys()) mk.push(k);
  const mv: i32[] = [];
  for (const v of m.values()) mv.push(v);
  const me: string[] = [];
  for (const [k, v] of m.entries()) me.push(k + "=" + v.toString());

  const s = new Set<string>();
  s.add("x");
  s.add("y");
  s.add("z");
  s.delete("y");
  s.add("y");
  const sk: string[] = [];
  for (const k of s.keys()) sk.push(k);
  const sv: string[] = [];
  for (const v of s.values()) sv.push(v);
  const se: string[] = [];
  for (const [a, b] of s.entries()) se.push(a + ":" + b);

  m.clear();
  s.clear();
  let emptyCount: i32 = 0;
  for (const _k of m.keys()) emptyCount = (emptyCount + 1) as i32;
  for (const _v of s.values()) emptyCount = (emptyCount + 1) as i32;

  return [
    mk.join(","),
    mv.join(","),
    me.join(","),
    sk.join(","),
    sv.join(","),
    se.join(","),
    emptyCount.toString(),
  ].join("|");
}

export function testArrayLastIndexOfFindIndexFill(): string {
  const xs: i32[] = [5, 6, 5, 6, 5];
  const l1 = xs.lastIndexOf(6);
  const l2 = xs.lastIndexOf(6, 2);
  const l3 = xs.lastIndexOf(5, -2);
  const l4 = xs.lastIndexOf(9);
  const l5 = xs.lastIndexOf(5, -99);
  const l6 = xs.lastIndexOf(5, 99);

  const ys: i32[] = [10, 20, 42, 50];
  const f1 = ys.findIndex((x: i32): bool => x > 30);
  const f2 = ys.findIndex((x: i32): bool => x > 100);
  const f3 = ys.findIndex((x: i32, idx: i32): bool => idx === 1 && x === 20);

  const a: i32[] = [1, 2, 3, 4];
  const ref = a.fill(9, 1, 3);
  const sameRef = ref === a ? "same" : "diff";
  const a1 = a.join(",");
  a.fill(7, -2);
  const a2 = a.join(",");
  const strs: string[] = ["a", "b", "c"];
  strs.fill("z");
  return [
    l1.toString(),
    l2.toString(),
    l3.toString(),
    l4.toString(),
    l5.toString(),
    l6.toString(),
    f1.toString(),
    f2.toString(),
    f3.toString(),
    sameRef,
    a1,
    a2,
    strs.join(","),
  ].join("|");
}
`;
  const r11Expected = [
    ['testStringCharAt', 'a|b||||a|\uD83D\uDE00|z'],
    ['testStringPad', '  5|005|abab5|abc|abc|abc|5  |500|5xyxyx|abc|abc|abc'],
    ['testStringReplace', 'X-b-a-b|a-b-a-b|!abc|hi|XX-b-XX-b|bb|abc|-a-b-|!'],
    ['testArraySplice', '10,99|20,30|40|100,101,50|start,x,p,q,y,z,end|||'],
    ['testArraySort', 'same|1,10,2,20,3|9,7,5,2,1|1.1,1.2,1.5,1.8,1.9|0:6,1:2,1:4,1:7,2:1,2:3,2:5|0|42|cmp-boom'],
    ['testMapSetIterators', 'a,c,b|1,3,20|a=1,c=3,b=20|x,z,y|x,z,y|x:x,z:z,y:y|0'],
    ['testArrayLastIndexOfFindIndexFill', '3|1|2|-1|-1|4|2|-1|1|same|1,9,9,4|1,9,7,7|z,z,z'],
  ];
  for (const [entry, expected] of r11Expected) {
    const vmRes = await runTsOnR05ZigVm(r11StdlibSrc, { entry });
    const aotRes = await runTsOnWindowsAot(r11StdlibSrc, { entry, emitPdb: false });
    assert.equal(vmRes.result.status, 'ok', `VM ${entry}: ${JSON.stringify(vmRes.result)}`);
    assert.equal(aotRes.result.status, 'ok', `AOT ${entry}: ${JSON.stringify(aotRes.result)}`);
    assert.equal(vmRes.result.str, expected, `VM ${entry} str mismatch`);
    assert.equal(aotRes.result.str, expected, `AOT ${entry} str mismatch`);
  }

  // P1-9: sort() and fill() must be rejected under an active ReadSpan/Span borrow
  for (const [label, src] of [
    ['sort under ReadSpan', 'export function main(): i32 { const xs: i32[] = [3, 1, 2]; const v: ReadSpan<i32> = readSpan(xs, 0, 2); xs.sort(); return v[0]; }'],
    ['fill under ReadSpan', 'export function main(): i32 { const xs: i32[] = [3, 1, 2]; const v: ReadSpan<i32> = readSpan(xs, 0, 2); xs.fill(9); return v[0]; }'],
  ]) {
    let rejected = false;
    let errMsg = '';
    try {
      await runTsOnR05ZigVm(src, { entry: 'main' });
    } catch (err) {
      rejected = true;
      errMsg = String(err?.message || err);
    }
    assert.equal(rejected, true, `${label} must be rejected`);
    assert.match(errMsg, /r01-span-borrow-conflict|r03-span-mut-conflict/, `${label} error: ${errMsg}`);
  }
});
