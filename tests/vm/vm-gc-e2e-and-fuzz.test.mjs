// SPDX-License-Identifier: MIT
// R05 & R06 End-to-End Parity, Bytecode Fuzzing, Language Edge Cases, and Superinstruction Measurement:
//   Real TypeScript Source -> tsfg-frontend (--tsfg-hir-v1) -> tsfg-core-ir (--tsfg-unified-v1)
//     -> Pre-Load Verifier + Zig Predecoded Register Interpreter (tsfg-vm.exe, unfused AND fused)
//     === Native Windows x64 AOT (`tsfg_runtime.lib`) === Independent Semantic Oracle
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import {
  compileTsSourceToR05Bytecode,
  ensureR05VmBinary,
} from '../../compiler/ts-driver.mjs';
import { runTsOnWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';

function runZigVm(vmExe, tbcBytes, args) {
  const res = spawnSync(vmExe, args, { input: tbcBytes, windowsHide: true, maxBuffer: 8 * 1024 * 1024 });
  if (res.error) throw res.error;
  return { status: res.status, stderr: res.stderr.toString('utf8').trim(), stdout: res.stdout.toString('utf8').trim() };
}

test('R05 E2E: Unified TypeScript -> TSFGR05B -> Zig Predecoded VM (unfused === fused === AOT === Oracle) + Fuzz', async () => {
  const vmExe = await ensureR05VmBinary();
  const rawTs = `
export function arraySpanCalc(idx: u32): i32 {
  const arr: i32[] = [10, 20, 30, 40];
  const sp: ReadSpan<i32> = readSpan(arr, 1, 2);
  let total: i32 = 0;
  let i: u32 = 0;
  while (i < sp.length) {
    total = total + sp[i];
    i = i + 1;
  }
  return total + sp[idx];
}

export function divSafe(a: i32, b: i32): i32 {
  return a / b;
}

export function sumLoop(n: i32): i32 {
  let acc: i32 = 0;
  let i: i32 = 0;
  while (i < n) {
    acc = acc + i;
    i = i + 1;
  }
  return acc;
}
`;

  const lowered = compileTsSourceToR05Bytecode(rawTs, { entry: 'sumLoop' });

  // 1. Standalone Zig pre-load verifier accepts unified bytecode
  const ver = runZigVm(vmExe, lowered.bytes, ['--verify-only']);
  assert.equal(ver.status, 0, `R05 verifier rejected bytecode: ${ver.stderr}`);
  const verJson = JSON.parse(ver.stdout);
  assert.equal(verJson.status, 'verified');

  // 2. Compare unfused Zig VM === fused Zig VM === Native AOT === Independent Oracle
  const sumIdx = lowered.exportsByName.get('sumLoop');
  const arrIdx = lowered.exportsByName.get('arraySpanCalc');
  const divIdx = lowered.exportsByName.get('divSafe');
  assert.notEqual(sumIdx, undefined);
  assert.notEqual(arrIdx, undefined);
  assert.notEqual(divIdx, undefined);

  const uSum = JSON.parse(runZigVm(vmExe, lowered.bytes, ['--run', String(sumIdx), '--unfused', '--args', '50']).stdout);
  const fSum = JSON.parse(runZigVm(vmExe, lowered.bytes, ['--run', String(sumIdx), '--args', '50']).stdout);
  const aotSum = await runTsOnWindowsAot(rawTs, { entry: 'sumLoop', args: ['50'], emitPdb: false });
  assert.equal(uSum.status, 'ok');
  assert.equal(uSum.i32, 1225);
  assert.equal(fSum.i32, uSum.i32);
  assert.equal(fSum.fuelConsumed, uSum.fuelConsumed);
  assert.equal(aotSum.result.status, 'ok');
  assert.equal(aotSum.result.i32, 1225);

  // Array + ReadSpan positive & OOB trap parity
  const arrOk = JSON.parse(runZigVm(vmExe, lowered.bytes, ['--run', String(arrIdx), '--args', '1']).stdout);
  assert.equal(arrOk.status, 'ok');
  assert.equal(arrOk.i32, 80); // (20 + 30) + 30 = 80
  const aotArr = await runTsOnWindowsAot(rawTs, { entry: 'arraySpanCalc', args: ['1'], emitPdb: false });
  assert.equal(aotArr.result.status, 'ok');
  assert.equal(aotArr.result.i32, 80);

  const arrTrap = JSON.parse(runZigVm(vmExe, lowered.bytes, ['--run', String(arrIdx), '--args', '5']).stdout);
  assert.equal(arrTrap.status, 'trap');
  assert.equal(arrTrap.code, 'r01-t-bounds');
  const aotArrTrap = await runTsOnWindowsAot(rawTs, { entry: 'arraySpanCalc', args: ['5'], emitPdb: false });
  assert.equal(aotArrTrap.result.status, 'trap');
  assert.equal(aotArrTrap.result.code, 'r01-t-bounds');

  // Div-zero trap + Fuel exhaustion trap parity
  const divTrap = JSON.parse(runZigVm(vmExe, lowered.bytes, ['--run', String(divIdx), '--args', '10,0']).stdout);
  assert.equal(divTrap.status, 'trap');
  assert.equal(divTrap.code, 'r01-t-divide-zero');
  const aotDivTrap = await runTsOnWindowsAot(rawTs, { entry: 'divSafe', args: ['10', '0'], emitPdb: false });
  assert.equal(aotDivTrap.result.status, 'trap');
  assert.equal(aotDivTrap.result.code, 'r01-t-divide-zero');

  const fuelTrapU = JSON.parse(runZigVm(vmExe, lowered.bytes, ['--run', String(sumIdx), '--unfused', '--fuel', '10', '--args', '50']).stdout);
  const fuelTrapF = JSON.parse(runZigVm(vmExe, lowered.bytes, ['--run', String(sumIdx), '--fuel', '10', '--args', '50']).stdout);
  assert.equal(fuelTrapU.status, 'trap');
  assert.equal(fuelTrapF.code, 'r01-t-fuel');
  assert.equal(fuelTrapF.sourceStart, fuelTrapU.sourceStart);
  assert.equal(fuelTrapF.sourceEnd, fuelTrapU.sourceEnd);

  // 3. Measure unfused vs superinstruction-fused hot loop execution & expanded memory
  const benchU = JSON.parse(runZigVm(vmExe, lowered.bytes, ['--bench', String(sumIdx), '200', '--unfused', '--args', '200']).stdout);
  const benchF = JSON.parse(runZigVm(vmExe, lowered.bytes, ['--bench', String(sumIdx), '200', '--args', '200']).stdout);
  assert.equal(benchU.value, 19900);
  assert.equal(benchF.value, 19900);
  assert.ok(benchF.expandedBytes > 0);

  // 4. 50-case CLI bytecode fuzz campaign (zero crashes, structured exit code 4 on corruption)
  let state = 0x12345678;
  const nextU32 = () => {
    state = (Math.imul(state ^ (state >>> 15), 0x85ebca6b) + 0xc2b2ae35) >>> 0;
    return state;
  };
  for (let i = 0; i < 50; i++) {
    const mutated = Buffer.from(lowered.bytes);
    const pos = nextU32() % mutated.length;
    mutated[pos] ^= 1 << (nextU32() % 8);
    const fuzzRes = runZigVm(vmExe, mutated, ['--verify-only']);
    assert.equal(fuzzRes.status, 4, `corrupted bytecode fuzz #${i} must reject with exit 4, got ${fuzzRes.status}`);
  }
});

test('R03-preserved language edge cases: short-circuit trap suppression, shadowing, closures, IEEE-754 floats, try/catch/finally (VM === AOT)', async () => {
  const vmExe = await ensureR05VmBinary();
  const edgeTs = `
export function shortCircuitNoTrap(flag: bool, denom: i32): i32 {
  const safe: bool = flag && ((100 / denom) > 1);
  return safe ? 1 : 0;
}

export function blockShadowAndClosure(seed: i32): i32 {
  let acc: i32 = seed;
  {
    const seed: i32 = 7;
    const add = (x: i32): i32 => {
      acc = acc + x + seed;
      return acc;
    };
    add(3);
  }
  return acc + seed;
}

export function floatAndExceptionEdge(trigger: bool): i32 {
  const negZero: f64 = -0.0;
  const isZero: bool = (negZero === 0.0) && (1.0 / negZero < 0.0);
  let score: i32 = isZero ? 10 : 0;
  try {
    if (trigger) {
      throw 30;
    }
    score = score + 5;
  } catch (e) {
    if (e === 30) {
      score = score + 30;
    }
  } finally {
    score = score + 2;
  }
  return score;
}
`;

  const lowered = compileTsSourceToR05Bytecode(edgeTs, { entry: 'shortCircuitNoTrap' });
  const cases = [
    { fn: 'shortCircuitNoTrap', args: ['false', '0'], expected: 0 },
    { fn: 'blockShadowAndClosure', args: ['5'], expected: 20 },
    { fn: 'floatAndExceptionEdge', args: ['true'], expected: 42 },
    { fn: 'floatAndExceptionEdge', args: ['false'], expected: 17 },
  ];

  for (const c of cases) {
    const fnIdx = lowered.exportsByName.get(c.fn);
    assert.notEqual(fnIdx, undefined, `missing export ${c.fn}`);
    const vmOut = JSON.parse(runZigVm(vmExe, lowered.bytes, ['--run', String(fnIdx), '--args', c.args.join(',')]).stdout);
    const aotOut = await runTsOnWindowsAot(edgeTs, { entry: c.fn, args: c.args, emitPdb: false });
    assert.equal(vmOut.status, 'ok', `VM ${c.fn} failed: ${JSON.stringify(vmOut)}`);
    assert.equal(aotOut.result.status, 'ok', `AOT ${c.fn} failed: ${JSON.stringify(aotOut.result)}`);
    assert.equal(vmOut.i32, c.expected, `VM ${c.fn} mismatch`);
    assert.equal(aotOut.result.i32, c.expected, `AOT ${c.fn} mismatch`);
  }
});
