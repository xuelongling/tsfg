// SPDX-License-Identifier: MIT
// E4 `tsfgc bench` Standardized Benchmark Suite CLI & Equivalence Verification Tests.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { parseTsfgcArgs } from '../../tooling/cli/args.mjs';
import { STANDARD_BENCH_WORKLOADS } from '../../tooling/cli/cmd-bench.mjs';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const TSFGC_CLI = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');
const WORK_DIR = resolveTempDir('e4-tsfgc-bench-test');

function runTsfgcBench(args) {
  return spawnSync(process.execPath, [TSFGC_CLI, ...args], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
}

test('E4 tsfgc bench CLI argument parser handles filters, flags, help, and validation errors', () => {
  const def = parseTsfgcArgs(['bench']);
  assert.equal(def.kind, 'bench');
  assert.equal(def.benchOpts.filter, null);
  assert.equal(def.benchOpts.json, false);
  assert.equal(def.benchOpts.reportPath, undefined);
  assert.equal(def.benchOpts.iters, undefined);
  assert.equal(def.benchOpts.warmup, undefined);

  const full = parseTsfgcArgs(['bench', 'ecs-soa', '--json', '--report', 'bench-out.json', '--iters', '3', '--warmup', '1']);
  assert.equal(full.kind, 'bench');
  assert.equal(full.benchOpts.filter, 'ecs-soa');
  assert.equal(full.benchOpts.json, true);
  assert.equal(full.benchOpts.reportPath, path.resolve('bench-out.json'));
  assert.equal(full.benchOpts.iters, 3);
  assert.equal(full.benchOpts.warmup, 1);

  const help = parseTsfgcArgs(['bench', '--help']);
  assert.equal(help.kind, 'help');
  assert.equal(help.exitCode, 0);

  assert.throws(() => parseTsfgcArgs(['bench', '--iters', '0']), /positive integer/);
  assert.throws(() => parseTsfgcArgs(['bench', '--warmup', '-1']), /non-negative integer/);
  assert.throws(() => parseTsfgcArgs(['bench', '--report']), /requires a value/);
  assert.throws(() => parseTsfgcArgs(['bench', '--unknown-flag']), /unknown option/);
});

test('E4 tsfgc bench --json executes all 5 standardized workloads with VM === AOT equivalence, predecode memory, GC, and 5-stage timings', async () => {
  await rm(WORK_DIR, { recursive: true, force: true });
  await mkdir(WORK_DIR, { recursive: true });
  const reportPath = path.join(WORK_DIR, 'e4-bench-report.json');

  const res = runTsfgcBench(['bench', '--json', '--iters', '2', '--warmup', '1', '--report', reportPath]);
  assert.equal(res.status, 0, `tsfgc bench failed (${res.status}):\nSTDERR:\n${res.stderr}\nSTDOUT:\n${res.stdout}`);

  const report = JSON.parse(res.stdout);
  assert.equal(report.status, 'ok');
  assert.equal(report.schemaVersion, '1');
  assert.equal(report.allEquivalent, true, `expected allEquivalent=true: ${JSON.stringify(report.workloads.map((w) => ({ id: w.id, eq: w.equivalence })))}`);
  assert.equal(report.workloadCount, 5);
  assert.equal(report.workloads.length, STANDARD_BENCH_WORKLOADS.length);

  // Written `--report` file matches stdout JSON
  assert.ok(existsSync(reportPath), '--report output file must be written');
  const fileReport = JSON.parse(await readFile(reportPath, 'utf8'));
  assert.deepEqual(fileReport, report);

  const expectedIds = ['scalar-loop', 'poly-dispatch', 'zero-gc-span', 'ecs-soa-integrate', 'binary-codec'];
  assert.deepEqual(report.workloads.map((w) => w.id), expectedIds);

  const expectedTimingKeys = [
    'frontendSnapshot',
    'hirCoreIr',
    'bytecodeEmit',
    'mlirLlvmCodegen',
    'lldLink',
    'total',
  ];

  for (const w of report.workloads) {
    assert.equal(w.equivalence.ok, true, `${w.id}: equivalence.ok must be true`);
    assert.equal(w.equivalence.vmFusedVsUnfused, true, `${w.id}: VM fused vs unfused must match`);
    assert.equal(w.equivalence.vmVsAot, true, `${w.id}: VM vs AOT must match`);

    assert.equal(w.vmFused.iters, 2);
    assert.ok(w.vmFused.elapsedMs > 0 && w.vmFused.opsPerSec > 0, `${w.id}: vmFused throughput must be positive`);
    assert.ok(w.vmUnfused.elapsedMs > 0 && w.vmUnfused.opsPerSec > 0, `${w.id}: vmUnfused throughput must be positive`);
    assert.ok(w.aot.elapsedMs > 0 && w.aot.opsPerSec > 0, `${w.id}: aot throughput must be positive`);
    assert.equal(w.vmFused.instructions, w.vmUnfused.instructions, `${w.id}: fused/unfused logical instructions must match`);

    assert.ok(w.predecode.rawTbcBytes > 0, `${w.id}: rawTbcBytes > 0`);
    assert.equal(
      w.predecode.totalPredecodeBytes,
      w.predecode.hotUnfusedBytes + w.predecode.hotFusedBytes + w.predecode.coldSideTableBytes,
      `${w.id}: totalPredecodeBytes accounting`,
    );
    assert.ok(w.predecode.fusedSuperinstructions > 0, `${w.id}: must fuse >= 1 superinstruction`);
    assert.ok(Number.isFinite(w.gc.allocCount) && w.gc.allocCount >= 0, `${w.id}: gc.allocCount must be non-negative`);

    for (const k of expectedTimingKeys) {
      assert.equal(typeof w.compileTimingsMs[k], 'number', `${w.id}: compileTimingsMs.${k} must be number`);
      assert.ok(w.compileTimingsMs[k] >= 0, `${w.id}: compileTimingsMs.${k} must be >= 0`);
    }
  }

  const ecs = report.workloads.find((w) => w.id === 'ecs-soa-integrate');
  assert.equal(ecs.rowsProcessed, 100000);
  assert.equal(ecs.equivalence.vmFusedResult.f32Bits, ecs.equivalence.aotResult.f32Bits);

  assert.ok(report.summary.totalFusedSuperinstructions >= 20);
  assert.ok(report.summary.totalPredecodeBytes > 0);
  assert.equal(report.summary.allEquivalent, true);
});

test('E4 tsfgc bench supports human table filter, custom .ts benchmark file, and unknown filter error', async () => {
  await mkdir(WORK_DIR, { recursive: true });

  // 1. Human-readable filtered run
  const humanRes = runTsfgcBench(['bench', 'scalar-loop', '--iters', '1', '--warmup', '0']);
  assert.equal(humanRes.status, 0, `human bench failed: ${humanRes.stderr}`);
  assert.match(humanRes.stdout, /PASS \(VM === AOT\)/);
  assert.match(humanRes.stdout, /scalar-loop/);

  // 2. Custom single `.ts` file benchmark
  const customFile = path.join(WORK_DIR, 'custom-sum.ts');
  await writeFile(
    customFile,
    [
      '// SPDX-License-Identifier: MIT',
      'export function main(): i32 {',
      '  let total: i32 = 0;',
      '  for (let i: i32 = 0; i < 500; i++) {',
      '    total = total + (i * 2 + 1);',
      '  }',
      '  return total;',
      '}',
      '',
    ].join('\n'),
    'utf8',
  );
  const customRes = runTsfgcBench(['bench', customFile, '--json', '--iters', '2', '--warmup', '1']);
  assert.equal(customRes.status, 0, `custom file bench failed: ${customRes.stderr}`);
  const customReport = JSON.parse(customRes.stdout);
  assert.equal(customReport.allEquivalent, true);
  assert.equal(customReport.workloadCount, 1);
  assert.equal(customReport.workloads[0].id, 'custom-sum');
  assert.equal(customReport.workloads[0].equivalence.vmFusedResult.i32, 250000); // sum_{i=0..499} (2i+1) = 500^2

  // 3. Unknown filter exits cleanly with code 2
  const badRes = runTsfgcBench(['bench', 'does-not-exist-xyz']);
  assert.equal(badRes.status, 2);
  assert.match(badRes.stderr, /no benchmark matched filter/);
});
