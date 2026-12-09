// SPDX-License-Identifier: MIT
// Full SDK & compiler acceptance regression suite migrated into `tcfg/tests/acceptance`.
// Runs all 4 black-box acceptance runners against the repository build (default) or an
// unpacked Windows x64 SDK (`TSFG_SDK_ROOT=<dir>`), writing all scratch artifacts into a
// temporary directory that is always cleaned up afterwards.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, readFileSync, rmSync } from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));

function runSuiteScript(scriptRelPath, extraArgs = [], timeoutMs = 600_000) {
  const resultsDir = resolveTempDir(`tsfg-acceptance-results-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`);
  mkdirSync(resultsDir, { recursive: true });
  const scriptPath = path.join(HERE, scriptRelPath);
  const args = [scriptPath, ...extraArgs, '--results-dir', resultsDir];
  const res = spawnSync(process.execPath, args, {
    cwd: HERE,
    encoding: 'utf8',
    timeout: timeoutMs,
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  return {
    status: res.status,
    stdout: res.stdout ?? '',
    stderr: res.stderr ?? '',
    resultsDir,
    cleanup() {
      try {
        rmSync(resultsDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
      } catch {
        // ignore Windows cleanup race
      }
    },
  };
}

test('Acceptance Regression: language & CLI conformance corpus (108 cases)', () => {
  const run = runSuiteScript('run-cases.mjs', [], 300_000);
  try {
    assert.equal(run.status, 0, `run-cases.mjs exited ${run.status}\n${run.stdout}\n${run.stderr}`);
    const report = JSON.parse(readFileSync(path.join(run.resultsDir, 'results.json'), 'utf8'));
    assert.ok(report.summary.total >= 108, `expected >=108 cases, got ${report.summary.total}`);
    assert.equal(report.summary.fail, 0, `unexpected FAIL cases:\n${run.stdout}`);
    assert.equal(report.summary.known, 0, `unexpected KNOWN deviations:\n${run.stdout}`);
    assert.equal(report.summary.skip, 0, `unexpected SKIP cases:\n${run.stdout}`);
    assert.equal(report.summary.pass, report.summary.total);
  } finally {
    run.cleanup();
  }
});

test('Acceptance Regression: language surface probe matrix (353 probes)', () => {
  const run = runSuiteScript(path.join('surface', 'run-surface.mjs'), [], 480_000);
  try {
    assert.equal(run.status, 0, `run-surface.mjs exited ${run.status}\n${run.stdout}\n${run.stderr}`);
    const report = JSON.parse(readFileSync(path.join(run.resultsDir, 'surface.json'), 'utf8'));
    assert.ok(report.summary.total >= 353, `expected >=353 probes, got ${report.summary.total}`);
    assert.equal(report.summary.gap, 0, `unexpected GAP probes:\n${run.stdout}`);
    assert.equal(report.summary.wrong, 0, `unexpected WRONG probes:\n${run.stdout}`);
    assert.equal(report.summary.bug, 0, `unexpected BUG probes:\n${run.stdout}`);
  } finally {
    run.cleanup();
  }
});

test('Acceptance Regression: deep areas (ECS, GPU, modules/tpkg, Span, GC, tooling, C ABI, stdlib)', () => {
  const run = runSuiteScript(path.join('surface', 'run-deep-areas.mjs'), [], 360_000);
  try {
    assert.equal(run.status, 0, `run-deep-areas.mjs exited ${run.status}\n${run.stdout}\n${run.stderr}`);
    const report = JSON.parse(readFileSync(path.join(run.resultsDir, 'deep-areas.json'), 'utf8'));
    assert.ok(report.summary.total >= 58, `expected >=58 deep-area tests, got ${report.summary.total}`);
    assert.equal(report.summary.gap, 0, `unexpected GAP items:\n${run.stdout}`);
    assert.equal(report.summary.wrong, 0, `unexpected WRONG items:\n${run.stdout}`);
    assert.equal(report.summary.bug, 0, `unexpected BUG items:\n${run.stdout}`);
  } finally {
    run.cleanup();
  }
});

test('Acceptance Regression: AOT vs VM differential parity (184 curated; TSFG_ACCEPTANCE_AOT_ALL=1 for all 303)', () => {
  const runAll = process.env.TSFG_ACCEPTANCE_AOT_ALL === '1';
  const jobs = process.env.TSFG_ACCEPTANCE_JOBS ?? '6';
  const extraArgs = ['--jobs', jobs, ...(runAll ? ['--all'] : [])];
  const run = runSuiteScript(path.join('surface', 'run-aot-diff.mjs'), extraArgs, 900_000);
  try {
    assert.equal(run.status, 0, `run-aot-diff.mjs exited ${run.status}\n${run.stdout}\n${run.stderr}`);
    const fileName = runAll ? 'aot-diff-all.json' : 'aot-diff.json';
    const report = JSON.parse(readFileSync(path.join(run.resultsDir, fileName), 'utf8'));
    assert.equal(report.summary.diff, 0, `unexpected AOT-vs-VM diffs:\n${run.stdout}`);
    assert.equal(report.summary.aotErr, 0, `unexpected AOT errors:\n${run.stdout}`);
    assert.equal(report.summary.vmErr, 0, `unexpected VM errors:\n${run.stdout}`);
    assert.ok(
      report.summary.match >= (runAll ? 303 : 184),
      `expected >=${runAll ? 303 : 184} matched probes, got ${report.summary.match}`
    );
  } finally {
    run.cleanup();
  }
});
