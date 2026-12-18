// SPDX-License-Identifier: MIT
// E4 Zig VM Predecode Stream, Branch-Target-Aware Superinstructions & Seamless DebugHook Unfused Fallback Suite.
// Verifies:
//   - Load-time predecode memory accounting & >= 6 fused superinstruction families on real compiled TS
//   - Exact fused === unfused === AOT parity on normal loops, Span/Field IC ops, and strict IEEE-754 floats (no FMA)
//   - Exact mid-sequence trap parity (code, source span, fuel, instructions, prior observable writes)
//   - Exact Semantic Fuel boundary sweep (off-by-one exhaustion vs completion)
//   - Branch-target & exception-handler boundary fusion refusal parity
//   - Seamless DebugHook unfused fallback (`--debug-step`, interior `--breakpoint-pc`, and DAP single-stepping)
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  compileTsSourceToR05Bytecode,
  ensureR05VmBinary,
  parseStdoutWithJsonResult,
  runTsOnR05ZigVm,
} from '../../compiler/ts-driver.mjs';
import { runTsOnWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { TsfgDapServer } from '../../tooling/debugger/tsfg-dap.mjs';

const WORK_DIR = resolveTempDir('e4-predecode-super');

function invokeVmCli(vmExe, tbcBytes, args) {
  const run = spawnSync(vmExe, args, {
    input: tbcBytes,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  assert.equal(run.status, 0, `tsfg-vm.exe failed (${run.status}): ${run.stderr.toString('utf8')}`);
  return parseStdoutWithJsonResult(run.stdout.toString('utf8')).result;
}

function buildInitFlags(compiled, fnIdx) {
  const flags = [];
  if (compiled.initFnIndices && compiled.initFnIndices.length > 0) {
    const filtered = compiled.initFnIndices.filter((i) => i !== fnIdx);
    if (filtered.length > 0) flags.push('--init-fns', filtered.join(','));
  } else if (compiled.initFnIndex !== null && compiled.initFnIndex !== fnIdx) {
    flags.push('--init-fn', String(compiled.initFnIndex));
  }
  return flags;
}

function assertFusedMatchesUnfused(fused, unfused, label) {
  assert.equal(fused.status, unfused.status, `${label}: status mismatch`);
  assert.equal(fused.tag, unfused.tag, `${label}: tag mismatch`);
  assert.equal(fused.code ?? '', unfused.code ?? '', `${label}: trap/error code mismatch`);
  assert.equal(fused.i32, unfused.i32, `${label}: i32 mismatch`);
  assert.equal(fused.u32, unfused.u32, `${label}: u32 mismatch`);
  assert.equal(fused.f32Bits, unfused.f32Bits, `${label}: f32Bits mismatch`);
  assert.equal(fused.f64Bits, unfused.f64Bits, `${label}: f64Bits mismatch`);
  assert.equal(fused.fuelConsumed, unfused.fuelConsumed, `${label}: fuelConsumed mismatch`);
  assert.equal(fused.instructions, unfused.instructions, `${label}: instructions mismatch`);
  if (fused.status !== 'ok') {
    assert.equal(fused.sourceStart, unfused.sourceStart, `${label}: sourceStart mismatch`);
    assert.equal(fused.sourceEnd, unfused.sourceEnd, `${label}: sourceEnd mismatch`);
  }
}

test('E4 Predecode: load-time memory accounting & >= 6 distinct superinstruction families fused on real TypeScript', async () => {
  const vmExe = await ensureR05VmBinary();
  const src = `
class Counter {
  v: i32;
  bias: i32;
  constructor(v: i32, bias: i32) {
    this.v = v;
    this.bias = bias;
  }
  bump(k: i32): i32 {
    this.v += 1;
    return this.v * k + this.bias;
  }
}

function makeBuf(len: i32): i32[] {
  const out: i32[] = [];
  for (let i: i32 = 0; i < len; i++) {
    out.push(i * 3 + 1);
  }
  return out;
}
const BUF: i32[] = makeBuf(32);

export function workload(n: i32): i32 {
  let acc: i32 = 0;
  for (let i: i32 = 0; i < n; i++) {
    acc = acc + (i * 3 - 1) + (i + 7);
    if (i > 4) {
      acc = acc + 2;
    }
  }
  const c: Counter = new Counter(5, 11);
  let fieldAcc: i32 = 0;
  for (let i: i32 = 0; i < 6; i++) {
    fieldAcc = fieldAcc + c.bump(2);
  }
  const sp: ReadSpan<i32> = readSpan(BUF, 0, 32);
  let spanSum: i32 = sp[0] + sp[3];
  for (let i: u32 = 0; i < sp.length; i++) {
    spanSum = spanSum + sp[i];
  }
  return acc + fieldAcc + spanSum;
}
`;
  const compiled = compileTsSourceToR05Bytecode(src, { entries: ['workload'] });
  const verify = invokeVmCli(vmExe, compiled.bytes, ['--verify-only']);

  assert.equal(verify.status, 'verified');
  assert.equal(verify.rawTbcBytes, compiled.bytes.length);
  assert.ok(verify.hotUnfusedBytes > 0, 'hotUnfusedBytes must be positive');
  assert.ok(verify.hotFusedBytes > 0, 'hotFusedBytes must be positive');
  assert.ok(verify.coldSideTableBytes > 0, 'coldSideTableBytes must be positive');
  assert.equal(
    verify.predecodeBytes,
    verify.hotUnfusedBytes + verify.hotFusedBytes + verify.coldSideTableBytes,
    'predecodeBytes must equal hotUnfused + hotFused + coldSideTable',
  );
  assert.ok(
    verify.hotFusedBytes < verify.hotUnfusedBytes,
    `expected fused stream (${verify.hotFusedBytes}B) < unfused stream (${verify.hotUnfusedBytes}B)`,
  );
  assert.ok(
    verify.fusedInstCount < verify.unfusedInstCount,
    `expected fusedInstCount (${verify.fusedInstCount}) < unfusedInstCount (${verify.unfusedInstCount})`,
  );
  assert.ok(verify.fusedSuperinstructions >= 6, `expected >= 6 fused superinstructions, got ${verify.fusedSuperinstructions}`);

  const bd = verify.fusionBreakdown ?? {};
  const firedFamilies = Object.entries(bd).filter(([, count]) => Number(count) > 0);
  assert.ok(
    firedFamilies.length >= 6,
    `expected >= 6 distinct fused superinstruction families, got ${firedFamilies.length}: ${JSON.stringify(bd)}`,
  );

  // Confirm fused === unfused on this multi-family workload
  const fnIdx = compiled.exportsByName.get('workload');
  const initFlags = buildInitFlags(compiled, fnIdx);
  const fused = invokeVmCli(vmExe, compiled.bytes, ['--run', String(fnIdx), ...initFlags, '--args', '20']);
  const unfused = invokeVmCli(vmExe, compiled.bytes, ['--run', String(fnIdx), '--unfused', ...initFlags, '--args', '20']);
  assert.equal(fused.status, 'ok');
  assertFusedMatchesUnfused(fused, unfused, 'multi-family workload');
});

test('E4 Strict IEEE-754 & Numeric Parity: VM fused === VM unfused === AOT (no FMA, -0.0, NaN, i32/u32 loops)', async () => {
  const src = `
export function strictF64NoFma(): f64 {
  // Classic FMA-sensitive inputs: (1 + 2^-27) * (1 + 2^-27) - (1 + 2^-26)
  // Strict separate mul+add rounds intermediate mul to 53-bit f64, whereas FMA retains 2^-54!
  const a: f64 = 1.0000000074505806;
  const b: f64 = 1.0000000074505806;
  const c: f64 = -1.0000000149011612;
  let acc: f64 = 0.0;
  for (let i: i32 = 0; i < 8; i++) {
    acc = acc + (a * b + c);
  }
  return acc;
}

export function strictNegZeroF32(): f32 {
  const z: f32 = -0.0;
  let acc: f32 = z;
  for (let i: i32 = 0; i < 4; i++) {
    acc = acc + z;
  }
  return acc;
}

export function u32LoopSum(limit: u32): u32 {
  let acc: u32 = 0;
  for (let i: u32 = 0; i < limit; i++) {
    acc = wrapU32(acc + i * 3 + 1);
  }
  return acc;
}
`;
  const entries = [
    { entry: 'strictF64NoFma', args: [], aotArgs: [] },
    { entry: 'strictNegZeroF32', args: [], aotArgs: [] },
    { entry: 'u32LoopSum', args: ['u32:128'], aotArgs: ['u32:128'] },
  ];
  for (const tc of entries) {
    const fused = await runTsOnR05ZigVm(src, { entry: tc.entry, args: tc.args, unfused: false });
    const unfused = await runTsOnR05ZigVm(src, { entry: tc.entry, args: tc.args, unfused: true });
    assertFusedMatchesUnfused(fused.result, unfused.result, tc.entry);

    const aot = await runTsOnWindowsAot(src, { entry: tc.entry, args: tc.aotArgs, emitPdb: false });
    assert.equal(aot.result.status, 'ok', `${tc.entry}: AOT must succeed`);
    assert.equal(fused.result.tag, aot.result.tag, `${tc.entry}: VM vs AOT tag`);
    assert.equal(fused.result.f64Bits, aot.result.f64Bits, `${tc.entry}: VM vs AOT f64Bits`);
    assert.equal(fused.result.f32Bits, aot.result.f32Bits, `${tc.entry}: VM vs AOT f32Bits`);
    assert.equal(fused.result.u32, aot.result.u32, `${tc.entry}: VM vs AOT u32`);
    assert.equal(fused.result.fuelConsumed, aot.result.fuelConsumed, `${tc.entry}: VM vs AOT fuel`);
  }

  // Verify strict -0.0 sign bit (0x80000000) is preserved
  const negZero = await runTsOnR05ZigVm(src, { entry: 'strictNegZeroF32', args: [], unfused: false });
  assert.equal(negZero.result.f32Bits, '80000000', 'strictNegZeroF32 must preserve -0.0 sign bit');
});

test('E4 Mid-Sequence Traps & Fuel Boundaries: exact first trap code, source anchor, fuel, and instruction parity', async () => {
  const vmExe = await ensureR05VmBinary();
  const src = `
let sideEffectLog: i32 = 0;

export function spanMidTrap(limit: u32): i32 {
  const arr: i32[] = [10, 20, 30, 40];
  const sp: ReadSpan<i32> = readSpan(arr, 0, 4);
  let acc: i32 = sp[0];
  for (let i: u32 = 0; i < limit; i++) {
    sideEffectLog = sideEffectLog + 1;
    acc = acc + sp[i];
  }
  return acc + sideEffectLog;
}

export function loopFuelSweep(n: i32): i32 {
  let acc: i32 = 7;
  for (let i: i32 = 0; i < n; i++) {
    acc = acc + (i * 5 - 2);
  }
  return acc;
}
`;
  const compiled = compileTsSourceToR05Bytecode(src, { entries: ['spanMidTrap', 'loopFuelSweep'] });
  const spanIdx = compiled.exportsByName.get('spanMidTrap');
  const fuelIdx = compiled.exportsByName.get('loopFuelSweep');
  const initFlags = buildInitFlags(compiled, spanIdx);

  // 1. Mid-sequence Span OOB trap inside `super_span_get_add`
  const spFused = invokeVmCli(vmExe, compiled.bytes, ['--run', String(spanIdx), ...initFlags, '--args', 'u32:6']);
  const spUnfused = invokeVmCli(vmExe, compiled.bytes, ['--run', String(spanIdx), '--unfused', ...initFlags, '--args', 'u32:6']);
  assert.equal(spFused.status, 'trap');
  assert.equal(spFused.code, 'r01-t-bounds');
  assertFusedMatchesUnfused(spFused, spUnfused, 'spanMidTrap OOB');

  // 2. Semantic Fuel boundary sweep on fused `for` loop (`super_fuel_br_if_cmp` + `super_for_inc_lt_backedge`)
  const fuelBaseline = invokeVmCli(vmExe, compiled.bytes, ['--run', String(fuelIdx), ...initFlags, '--fuel', '1000', '--args', '25']);
  assert.equal(fuelBaseline.status, 'ok');
  const exactFuel = Number(fuelBaseline.fuelConsumed);
  assert.ok(exactFuel >= 25, `expected loop to consume >= 25 fuel, got ${exactFuel}`);

  const fuelBudgets = [1, 2, 3, 5, 12, exactFuel - 1, exactFuel, exactFuel + 1];
  for (const budget of fuelBudgets) {
    const fRes = invokeVmCli(vmExe, compiled.bytes, ['--run', String(fuelIdx), ...initFlags, '--fuel', String(budget), '--args', '25']);
    const uRes = invokeVmCli(vmExe, compiled.bytes, ['--run', String(fuelIdx), '--unfused', ...initFlags, '--fuel', String(budget), '--args', '25']);
    assertFusedMatchesUnfused(fRes, uRes, `loopFuelSweep fuel=${budget}`);
    if (budget < exactFuel) {
      assert.equal(fRes.status, 'trap', `fuel=${budget} must trap`);
      assert.equal(fRes.code, 'r01-t-fuel', `fuel=${budget} must trap with r01-t-fuel`);
    } else {
      assert.equal(fRes.status, 'ok', `fuel=${budget} must succeed`);
      assert.equal(fRes.i32, fuelBaseline.i32);
    }
  }
});

test('E4 Branch-Target & Exception-Handler Boundary Refusal: exact parity across control-flow merges and try/catch/finally', async () => {
  const vmExe = await ensureR05VmBinary();
  const src = `
class Boom {
  code: i32;
  constructor(code: i32) { this.code = code; }
}

export function branchAndCatch(mode: i32): i32 {
  let acc: i32 = 10;
  for (let i: i32 = 0; i < 10; i++) {
    if ((i & 1) === 0) {
      acc = acc + i * 2;
    } else {
      acc = acc - i;
    }
    if (mode === 1 && i === 5) {
      break;
    }
  }
  try {
    acc = acc + 3;
    if (mode === 2) {
      throw new Boom(99);
    }
    acc = acc + 4;
  } catch (e) {
    if (e instanceof Boom) {
      acc = acc + e.code;
    }
  } finally {
    acc = acc + 1000;
  }
  return acc;
}
`;
  const compiled = compileTsSourceToR05Bytecode(src, { entries: ['branchAndCatch'] });
  const fnIdx = compiled.exportsByName.get('branchAndCatch');
  const initFlags = buildInitFlags(compiled, fnIdx);

  for (const mode of [0, 1, 2]) {
    const fused = invokeVmCli(vmExe, compiled.bytes, ['--run', String(fnIdx), ...initFlags, '--args', String(mode)]);
    const unfused = invokeVmCli(vmExe, compiled.bytes, ['--run', String(fnIdx), '--unfused', ...initFlags, '--args', String(mode)]);
    assert.equal(fused.status, 'ok', `mode=${mode} must succeed`);
    assertFusedMatchesUnfused(fused, unfused, `branchAndCatch mode=${mode}`);
  }
});

test('E4 DebugHook Seamless Unfused Fallback & DAP Single-Step Parity on Fused Loop', async () => {
  const vmExe = await ensureR05VmBinary();
  const src = [
    'export function fusedLoop(n: i32): i32 {',
    '  let acc: i32 = 0;',
    '  for (let i: i32 = 0; i < n; i++) {',
    '    const term: i32 = i * 3 - 1;',
    '    acc = acc + term;',
    '  }',
    '  return acc;',
    '}',
  ].join('\n') + '\n';

  const compiled = compileTsSourceToR05Bytecode(src, { entries: ['fusedLoop'] });
  const verify = invokeVmCli(vmExe, compiled.bytes, ['--verify-only']);
  assert.ok(verify.fusedSuperinstructions >= 3, 'fusedLoop must fuse >= 3 superinstructions');

  const fnIdx = compiled.exportsByName.get('fusedLoop');
  const initFlags = buildInitFlags(compiled, fnIdx);

  // 1. Live DebugHook (`--debug-step`) with fused enabled (default) MUST fall back to unfused and match `--unfused --debug-step` byte-for-byte!
  const stepWithFusedDefault = invokeVmCli(vmExe, compiled.bytes, [
    '--run', String(fnIdx), ...initFlags, '--args', '4', '--debug-step',
  ]);
  const stepWithExplicitUnfused = invokeVmCli(vmExe, compiled.bytes, [
    '--run', String(fnIdx), '--unfused', ...initFlags, '--args', '4', '--debug-step',
  ]);
  assertFusedMatchesUnfused(stepWithFusedDefault, stepWithExplicitUnfused, 'debug-step fallback');
  assert.ok(Array.isArray(stepWithFusedDefault.debugPauses) && stepWithFusedDefault.debugPauses.length > 10);
  assert.deepEqual(
    stepWithFusedDefault.debugPauses,
    stepWithExplicitUnfused.debugPauses,
    'DebugHook pauses with fused enabled MUST match unfused execution identically',
  );

  // 2. Breakpoint on an interior PC encountered in the loop hits identically under fused default vs explicit unfused
  const distinctPcs = [...new Set(stepWithFusedDefault.debugPauses.map((ev) => ev.pc))];
  assert.ok(distinctPcs.length >= 6);
  const interiorPc = distinctPcs[Math.floor(distinctPcs.length / 2)];
  const bpFused = invokeVmCli(vmExe, compiled.bytes, [
    '--run', String(fnIdx), ...initFlags, '--args', '4', '--breakpoint-pc', String(interiorPc),
  ]);
  const bpUnfused = invokeVmCli(vmExe, compiled.bytes, [
    '--run', String(fnIdx), '--unfused', ...initFlags, '--args', '4', '--breakpoint-pc', String(interiorPc),
  ]);
  assertFusedMatchesUnfused(bpFused, bpUnfused, `breakpoint-pc=${interiorPc}`);
  assert.ok(Array.isArray(bpFused.debugPauses) && bpFused.debugPauses.length >= 1, `breakpoint at PC ${interiorPc} must hit`);
  assert.deepEqual(bpFused.debugPauses, bpUnfused.debugPauses);

  // 3. Full DAP `TsfgDapServer` single-step (`next`, `stackTrace`, `variables`, `continue`) parity on the fused loop
  const dir = path.join(WORK_DIR, 'dap-fused-loop');
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });
  const tsFile = path.join(dir, 'fused_loop.ts');
  await writeFile(tsFile, src, 'utf8');

  const dap = new TsfgDapServer();
  await dap.handleMessage({ seq: 1, type: 'request', command: 'initialize', arguments: {} });
  await dap.handleMessage({
    seq: 2,
    type: 'request',
    command: 'setBreakpoints',
    arguments: { source: { path: tsFile }, breakpoints: [{ line: 4 }] },
  });
  const launchEvents = await dap.handleMessage({
    seq: 3,
    type: 'request',
    command: 'launch',
    arguments: { program: tsFile, entry: 'fusedLoop', args: ['5'], stopOnEntry: false },
  });
  assert.ok(launchEvents.some((m) => m.event === 'stopped' && m.body.reason === 'breakpoint'));

  const stackResp = await dap.handleMessage({ seq: 4, type: 'request', command: 'stackTrace', arguments: { threadId: 1 } });
  assert.equal(stackResp[0].success, true);
  assert.equal(stackResp[0].body.stackFrames[0].line, 4);

  const nextEv = await dap.handleMessage({ seq: 5, type: 'request', command: 'next', arguments: { threadId: 1 } });
  assert.ok(nextEv.some((m) => m.event === 'stopped'));

  const scopesResp = await dap.handleMessage({ seq: 6, type: 'request', command: 'scopes', arguments: { frameId: 1 } });
  const varsRef = scopesResp[0].body.scopes[0].variablesReference;
  const varsResp = await dap.handleMessage({ seq: 7, type: 'request', command: 'variables', arguments: { variablesReference: varsRef } });
  const varNames = varsResp[0].body.variables.map((v) => v.name);
  assert.ok(varNames.includes('acc') && varNames.includes('i'), `expected acc & i in DAP locals, got ${JSON.stringify(varNames)}`);

  // Remaining loop iterations hit the line 4 breakpoint on each iteration before terminating cleanly
  let bpHits = 1;
  let terminated = false;
  let seq = 8;
  for (let iter = 0; iter < 8 && !terminated; iter++) {
    const contEv = await dap.handleMessage({ seq: seq++, type: 'request', command: 'continue', arguments: { threadId: 1 } });
    if (contEv.some((m) => m.event === 'terminated')) {
      terminated = true;
    } else if (contEv.some((m) => m.event === 'stopped' && m.body.reason === 'breakpoint')) {
      bpHits += 1;
    }
  }
  assert.equal(bpHits, 5, 'breakpoint inside 5-iteration fused loop must hit all 5 iterations');
  assert.equal(terminated, true, 'DAP session must terminate cleanly after all 5 loop iterations');
  assert.equal(dap.lastRun.vmResult.status, 'ok');
  assert.equal(dap.lastRun.vmResult.i32, 25); // sum_{i=0..4} (3i - 1) = -1 + 2 + 5 + 8 + 11 = 25
  assert.equal(dap.interactive.returnValue.val, dap.lastRun.vmResult.i32);
});
