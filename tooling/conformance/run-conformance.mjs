#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Self-contained SDK Conformance Corpus Runner.
// Executes `sdk-corpus.json` directly against the local SDK `tooling/tsfgc.mjs`
// and prints a structured `{ status, total, passed, failed, notExecuted, rows }` JSON report.

import { spawnSync } from 'node:child_process';
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SDK_ROOT = path.resolve(HERE, '..', '..');
const TSFGC = path.join(SDK_ROOT, 'tooling', 'tsfgc.mjs');
const DEFAULT_CORPUS = path.join(HERE, 'sdk-corpus.json');

export function runSdkConformanceCorpus(corpusPath = DEFAULT_CORPUS) {
  const corpus = JSON.parse(readFileSync(corpusPath, 'utf8'));
  const tempBase = process.env.TSFG_TEMP_DIR || process.env.TEMP || process.env.TMP || os.tmpdir();
  const workDir = path.join(tempBase, `tsfg-sdk-conformance-${process.pid}-${Date.now()}`);
  mkdirSync(workDir, { recursive: true });

  const rows = [];
  let passed = 0;
  let failed = 0;
  let notExecuted = 0;

  try {
    for (const c of corpus.cases ?? []) {
      const tsFile = path.join(workDir, `${c.id}.ts`);
      writeFileSync(tsFile, c.source, 'utf8');
      const args = [TSFGC, 'run', tsFile, '--entry', c.entry ?? 'main'];
      if (Array.isArray(c.args) && c.args.length > 0) {
        args.push('--args', c.args.join(','));
      }
      if (c.fuel !== undefined) {
        args.push('--fuel', String(c.fuel));
      }
      const res = spawnSync(process.execPath, args, {
        cwd: workDir,
        encoding: 'utf8',
        timeout: 60_000,
        env: { ...process.env, TSFG_SDK_ROOT: SDK_ROOT },
      });
      if (res.error) {
        notExecuted++;
        rows.push({ id: c.id, status: 'not-executed', error: String(res.error.message ?? res.error) });
        continue;
      }

      const stdout = res.stdout ?? '';
      const stderr = res.stderr ?? '';
      let json = null;
      for (const line of stdout.trim().split(/\r?\n/).reverse()) {
        const s = line.trim();
        if (s.startsWith('{') && s.endsWith('}')) {
          try { json = JSON.parse(s); break; } catch { /* continue */ }
        }
      }

      const actual = { ...(json ?? {}), exitCode: res.status };
      let ok = true;
      for (const [k, v] of Object.entries(c.expect ?? {})) {
        if (k === 'stdoutIncludes') {
          if (!stdout.includes(v)) ok = false;
        } else if (k === 'stderrIncludes') {
          if (!stderr.includes(v)) ok = false;
        } else if (actual[k] !== v) {
          ok = false;
        }
      }
      if (ok) passed++;
      else failed++;
      rows.push({ id: c.id, title: c.title, status: ok ? 'passed' : 'failed', expect: c.expect, actual });
    }
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }

  return {
    schema: 'tsfg-sdk-conformance-report/1',
    status: failed === 0 && notExecuted === 0 ? 'passed' : 'failed',
    total: rows.length,
    passed,
    failed,
    notExecuted,
    rows,
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const idx = process.argv.indexOf('--corpus');
  const corpusPath = idx >= 0 && process.argv[idx + 1] ? path.resolve(process.argv[idx + 1]) : DEFAULT_CORPUS;
  const report = runSdkConformanceCorpus(corpusPath);
  process.stdout.write(JSON.stringify(report, null, 2) + '\n');
  process.exit(report.status === 'passed' ? 0 : 1);
}
