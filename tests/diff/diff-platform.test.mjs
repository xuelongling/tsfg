// SPDX-License-Identifier: MIT
// R08 Differential Verification Platform Test Suite:
//   - Seeded Core IR generator across 5 targets (Oracle === VM unfused === VM fused === AOT /O0 === AOT /O2)
//   - Automatic minimal-reproducer delta reducer + record/replay artifact persistence
//   - Permanent checked-in miscompile regression corpus replay
//   - Separate relaxed domain comparators (fast-math / parallel-reduction / GPU)
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { mkdir, rm } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import {
  evalTsReferenceOracle,
  generateSeededProgram,
  generateSeededTsProgram,
} from '../../tooling/diff-platform/generator.mjs';
import {
  loadRegressionArtifact,
  loadTsRegressionArtifact,
  recordRegressionArtifact,
  recordTsRegressionArtifact,
  reduceFailingProgram,
  reduceFailingTsProgram,
} from '../../tooling/diff-platform/reducer.mjs';
import {
  compareDomainRelaxedOutcomes,
  compareStrictOutcomes,
  compareStrictTsOutcomes,
  runFiveWayDiff,
  runTsFiveWayDiff,
} from '../../tooling/diff-platform/diff-runner.mjs';
import { resolveLockedClosureDir } from '../../compiler/tsfg-paths.mjs';

const ZIG_EXE = process.env.TSFG_LOCKED_ZIG ?? path.join(resolveLockedClosureDir() ?? 'E:\\tsfg-cache\\win-cache\\closures\\sha256\\12ca761a82cbf5f35525e9720df6a352473c94527ca6d2e44af2255f51d85bc4\\windows-x86_64-msvc', 'zig', 'zig.exe');
const R05_VM_EXE = process.env.TSFG_VM_EXE ?? process.env.TSFG_R05_VM_EXE ?? 'E:\\tsfg-build\\runtime\\tsfg-vm.exe';
const R07_LOADER_EXE = process.env.TSFG_R07_LOADER_EXE ?? 'E:\\tsfg-build\\r07\\tsfg-r07-loader.exe';

async function ensureBinaries() {
  await mkdir(path.dirname(R05_VM_EXE), { recursive: true });
  await mkdir(path.dirname(R07_LOADER_EXE), { recursive: true });
  for (const [src, out] of [['tsfg-vm-cli.zig', R05_VM_EXE], ['aot-loader.zig', R07_LOADER_EXE]]) {
    if (existsSync(out)) continue;
    const res = spawnSync(ZIG_EXE, [
      'build-exe', src,
      '-target', 'x86_64-windows-msvc', '-mcpu', 'x86_64_v2', '-O', 'safe', '-fno-lto',
      `-femit-bin=${out}`,
    ], { cwd: path.resolve('runtime'), windowsHide: true, maxBuffer: 16 * 1024 * 1024 });
    assert.equal(res.status, 0, `zig build-exe ${src} failed:\n${res.stderr.toString('utf8')}`);
  }
}

test('R08 5-Way Seeded Differential Campaign (Oracle === VM unfused === VM fused === AOT /O0 === AOT /O2)', async () => {
  await ensureBinaries();
  const workDir = 'E:\\tsfg-temp\\r08-diff-work';
  try {
    // 10 diverse deterministic seeds: 7 i32 (incl. INT32_MIN/-1 & div-zero traps!) + 3 strict f64 (incl. NaN/Inf/subnormal)
    const cases = [
      { arg0: 17, arg1: -5, kind: 'i32', seed: 101 },
      { arg0: -2147483648, arg1: -1, kind: 'i32', seed: 102 },
      { arg0: 2147483647, arg1: 0, kind: 'i32', seed: 103 },
      { arg0: -999999, arg1: 12345, kind: 'i32', seed: 104 },
      { arg0: 42, arg1: 42, kind: 'i32', seed: 105 },
      { arg0: 0, arg1: -1, kind: 'i32', seed: 106 },
      { arg0: 1337, arg1: -7, kind: 'i32', seed: 107 },
      { arg0: '3ff8000000000000', arg1: '0000000000000000', kind: 'f64', seed: 201 }, // 1.5, +0.0
      { arg0: '0000000000000000', arg1: '8000000000000000', kind: 'f64', seed: 202 }, // +0.0, -0.0 -> canonical NaN!
      { arg0: '0000000000000001', arg1: '3ff0000000000000', kind: 'f64', seed: 203 }, // min subnormal, 1.0
    ];

    for (const c of cases) {
      const prog = generateSeededProgram(c.seed, { kind: c.kind, length: 6 });
      const res = await runFiveWayDiff(prog, c.arg0, c.arg1, {
        r05VmExe: R05_VM_EXE,
        r07LoaderExe: R07_LOADER_EXE,
        workDir,
      });
      assert.equal(
        res.verdict.ok,
        true,
        `Seed ${c.seed} (${c.kind}) failed 5-way differential check: ${res.verdict.mismatches.join('; ')}`,
      );
      // Confirm ALL 4 backends (including BOTH VM tiers for f64!) ran and matched Oracle!
      for (const tier of ['vm_unfused', 'vm_fused', 'aot_o0', 'aot_o2']) {
        assert.ok(res.backends[tier], `Seed ${c.seed} (${c.kind}) missing tier ${tier}`);
      }
    }

    // Replay permanent checked-in regression artifact across all 5 targets!
    const regPath = path.resolve('tests/fixtures/r08/regressions/min-int-rem-and-div-regression.json');
    const reg = await loadRegressionArtifact(regPath);
    const replay = await runFiveWayDiff(reg.program, reg.arg0, reg.arg1, {
      r05VmExe: R05_VM_EXE,
      r07LoaderExe: R07_LOADER_EXE,
      workDir,
    });
    assert.equal(replay.verdict.ok, true, `Permanent regression replay failed: ${replay.verdict.mismatches.join('; ')}`);
    assert.deepEqual(replay.oracle, reg.expectedOracle);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R08 Automatic Delta Reducer minimizes a 16-op failing program and persists verified record/replay artifact', async () => {
  const big = generateSeededProgram(777, { kind: 'i32', length: 14 });
  // Inject a targeted operation deep inside the program and simulate a backend bug predicate on `tsfg.rem_i32`
  big.functions[0].ops.splice(8, 0, { op: 'tsfg.rem_i32', result: 'buggy_rem', type: 'i32', attrs: {}, operands: ['a', 'b'] });
  const syntheticBugPredicate = async (cand) => cand.functions[0].ops.some((o) => o.op === 'tsfg.rem_i32');

  const red = await reduceFailingProgram(big, syntheticBugPredicate);
  assert.ok(red.originalOpCount >= 16);
  assert.ok(red.reducedOpCount <= 4, `expected delta reducer to shrink to <= 4 ops, got ${red.reducedOpCount}`);
  assert.ok(red.reduced.functions[0].ops.some((o) => o.op === 'tsfg.rem_i32'));

  // Persist & reload record/replay artifact
  const tmpFile = 'E:\\tsfg-temp\\r08-reduced-repro.json';
  try {
    const rec = await recordRegressionArtifact(tmpFile, {
      arg0: -2147483648,
      arg1: -1,
      category: 'synthetic-reducer-test',
      description: 'Minimized rem_i32 reproducer',
      expectedOracle: { kind: 'i32', trap: 0, value: 0 },
      program: red.reduced,
      seed: 777,
    });
    const loaded = await loadRegressionArtifact(tmpFile);
    assert.equal(loaded.recordHash, rec.recordHash);
    assert.equal(loaded.program.functions[0].ops.length, red.reducedOpCount);
  } finally {
    await rm(tmpFile, { force: true });
  }
});

test('R08 Strict vs Relaxed Domain Comparators remain strictly separated', () => {
  // 1. Strict comparator MUST fail if both backends agree on a WRONG answer vs Oracle!
  const oracleWrongBoth = compareStrictOutcomes(
    { kind: 'i32', trap: 0, value: 42 },
    { aot_o2: { trap: 0, value: 99 }, vm_fused: { trap: 0, value: 99 } },
  );
  assert.equal(oracleWrongBoth.ok, false);
  assert.equal(oracleWrongBoth.mismatches.length, 2);

  // 2. Fast-math / parallel-reduction / GPU domain comparators enforce explicit tolerances
  const fmOk = compareDomainRelaxedOutcomes(1.0000001, 1.0000002, { absTolerance: 1e-6, domain: 'fast-math' });
  assert.equal(fmOk.ok, true);
  const fmBad = compareDomainRelaxedOutcomes(1.0, 1.01, { absTolerance: 1e-6, domain: 'fast-math' });
  assert.equal(fmBad.ok, false);

  const parOk = compareDomainRelaxedOutcomes(1000.0, 1000.0001, { domain: 'parallel-reduction', relTolerance: 1e-6 });
  assert.equal(parOk.ok, true);

  const gpuNanBad = compareDomainRelaxedOutcomes(1.0, NaN, { allowNanBoth: true, absTolerance: 1e-5, domain: 'gpu' });
  assert.equal(gpuNanBad.ok, false);
});

test('R08 Real R01 TypeScript 5-Way Differential Campaign (VM unfused === VM fused === AOT -O0 === AOT -O2 === Reference Oracle)', async () => {
  await ensureBinaries();
  const workDir = `E:\\tsfg-temp\\r08-ts-5way-${Date.now()}`;
  try {
    // Full matrix covering ALL required R01 domains:
    //   scalars (i8..i64, u8..u64, f32, f64 + canonical qNaN), classes/methods/@value,
    //   closures, arrays/ReadSpan/for..of, strings, exceptions vs traps, and control flow!
    const matrix = [
      { category: 'scalars', variant: 'mixed_int_float', seed: 301 },
      { category: 'scalars', variant: 'strict_f64', seed: 302 },
      { category: 'scalars', variant: 'strict_f64', seed: 303 }, // includes canonical qNaN seed
      { category: 'scalars', variant: 'strict_f32', seed: 304 },
      { category: 'scalars', variant: 'wide_i64', seed: 305 },
      { category: 'scalars', variant: 'math_nan', seed: 306 },
      { category: 'classes', seed: 401 },
      { category: 'closures', seed: 501 },
      { category: 'arrays', seed: 601 },
      { category: 'arrays', variant: 'collections', seed: 602 },
      { category: 'strings', variant: 'string_return', seed: 701 },
      { category: 'strings', variant: 'string_metrics', seed: 702 },
      { category: 'exceptions_traps', variant: 'caught', seed: 801 },
      { category: 'exceptions_traps', variant: 'uncaught', seed: 802 },
      { category: 'exceptions_traps', variant: 'trap_div0', seed: 803 },
      { category: 'exceptions_traps', variant: 'trap_rem0', seed: 804 },
      { category: 'exceptions_traps', variant: 'min_div_wrap', seed: 805 },
      { category: 'exceptions_traps', variant: 'trap_shift', seed: 806 },
      { category: 'exceptions_traps', variant: 'trap_nonnull', seed: 807 },
      { category: 'exceptions_traps', variant: 'trap_checked_narrow', seed: 808 },
      { category: 'exceptions_traps', variant: 'trap_checked_float', seed: 809 },
      { category: 'control_flow', seed: 901 },
      { category: 'scratch_arena', variant: 'nested_spans', seed: 1001 },
      { category: 'scratch_arena', variant: 'scratch_oob_read', seed: 1002 },
      { category: 'vec_binary', variant: 'vec_strict_math', seed: 1101 },
      { category: 'vec_binary', variant: 'byte_codec_roundtrip', seed: 1102 },
      { category: 'vec_binary', variant: 'byte_writer_oob', seed: 1103 },
      { category: 'bounded_loops', variant: 'start_offset_f32_simd', seed: 1201 },
      { category: 'bounded_loops', variant: 'start_offset_oob_trap', seed: 1202 },
    ];

    for (const spec of matrix) {
      const prog = generateSeededTsProgram(spec.seed, {
        category: spec.category,
        variant: spec.variant,
      });
      assert.deepEqual(evalTsReferenceOracle(prog), prog.oracle);

      const res = await runTsFiveWayDiff(prog, {
        vm: R05_VM_EXE,
        workDir: path.join(workDir, `${spec.category}_${spec.seed}`),
        tag: `ts_${spec.category}_${spec.seed}`,
      });
      assert.equal(
        res.verdict.ok,
        true,
        `TS 5-way mismatch on ${spec.category}/${spec.variant ?? 'default'} (seed=${spec.seed}):\n  mismatches=${res.verdict.mismatches.join('; ')}\n  backends=${JSON.stringify(res.backends)}`,
      );
      // Confirm all 5 tiers were actually executed and compared!
      for (const tier of ['vm_unfused', 'vm_fused', 'aot_debug_o0', 'aot_release_o2', 'reference_oracle']) {
        assert.ok(res.backends[tier], `missing tier ${tier}`);
      }
    }

    // Negative check on strict TS comparator: trap MUST NEVER match managed_exception OR a different trapKind!
    const trapVsExc = compareStrictTsOutcomes(
      { status: 'trap', returnKind: 'i32', trapKind: 'divide_zero' },
      { vm_fused: { status: 'managed_exception', returnKind: 'i32', excI32: 1 } },
    );
    assert.equal(trapVsExc.ok, false);
    const trapKindMismatch = compareStrictTsOutcomes(
      { status: 'trap', returnKind: 'i32', trapKind: 'divide_zero' },
      { aot_release_o2: { status: 'trap', returnKind: 'i32', trapKind: 'shift_count' } },
    );
    assert.equal(trapKindMismatch.ok, false);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R08 Real R01 TypeScript Automatic Delta Reducer & Record/Replay Regression Artifact', async () => {
  const bigTs = `function unusedHelper(x: i32): i32 {
  return x + 100;
}
export function entry(a: i32, b: i32): i32 {
  let acc: i32 = 12345;
  acc = acc + a;
  acc = acc + 9999;
  const trigger: i32 = b * 777;
  acc = acc + trigger;
  return acc;
}
`;
  const predicate = async (src) => src.includes('const trigger: i32') && src.includes('return acc;');
  const red = await reduceFailingTsProgram(bigTs, predicate);
  assert.ok(red.reducedLineCount < red.originalLineCount, `expected reduction from ${red.originalLineCount}, got ${red.reducedLineCount}`);
  assert.ok(red.reducedSource.includes('const trigger: i32'));
  assert.ok(!red.reducedSource.includes('unusedHelper'));

  const tmpArtifact = `E:\\tsfg-temp\\r08-ts-reg-${Date.now()}.json`;
  try {
    const rec = await recordTsRegressionArtifact(tmpArtifact, {
      args: [4, 5],
      category: 'ts-reducer-test',
      description: 'Minimized real R01 TS reproducer',
      entry: 'entry',
      expectedOracle: { status: 'ok', returnKind: 'i32', i32: 4 },
      returnKind: 'i32',
      seed: 999,
      source: red.reducedSource,
    });
    const loaded = await loadTsRegressionArtifact(tmpArtifact);
    assert.equal(loaded.recordHash, rec.recordHash);
    assert.equal(loaded.source, red.reducedSource);
  } finally {
    await rm(tmpArtifact, { force: true });
  }
});
