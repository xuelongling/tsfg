#!/usr/bin/env node
// tsfg 一致性用例执行器（支持仓库原生模式与 --sdk <dir> 模式，默认按 CPU 核数并发执行）。
//
//   node tests/acceptance/run-cases.mjs                      # 跑全部
//   node tests/acceptance/run-cases.mjs --group numeric      # 只跑一组
//   node tests/acceptance/run-cases.mjs --id num-024         # 只跑一条
//   node tests/acceptance/run-cases.mjs --jobs 16            # 指定并发度
//   node tests/acceptance/run-cases.mjs --sdk <sdk-dir>      # 针对指定 SDK 包运行
//   node tests/acceptance/run-cases.mjs --results-dir <dir>  # 额外输出 results.json / SUMMARY.md

import { cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  argOf,
  cleanupWorkDir,
  createWorkDir,
  resolveAcceptanceTarget,
  resolveJobs,
  resolveResultsDir,
  runPool,
  spawnAsync,
} from './resolve-target.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const manifestPath = join(here, 'cases.json');
const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));

const argv = process.argv.slice(2);
const onlyGroup = argOf(argv, '--group');
const onlyId = argOf(argv, '--id');
const jobs = resolveJobs(argv, 12);
const target = resolveAcceptanceTarget(argv);
const resultsDir = resolveResultsDir(argv);
const work = createWorkDir('cases', argv);
const nodeExe = process.execPath;

const tmpRoot = join(work.dir, 'tmp');
mkdirSync(tmpRoot, { recursive: true });
cpSync(join(here, 'proj-demo'), join(work.dir, 'proj-demo'), { recursive: true });
cpSync(join(here, 'proj-consumer'), join(work.dir, 'proj-consumer'), { recursive: true });

function rewriteArg(a) {
  if (typeof a === 'string' && a.startsWith('cases/')) {
    return join(here, a);
  }
  return a;
}

async function runTsfgc(args, tag) {
  const itemTmp = join(tmpRoot, tag);
  mkdirSync(itemTmp, { recursive: true });
  const mappedArgs = args.map(rewriteArg);
  const r = await spawnAsync(target.cliExe, target.cliArgs(mappedArgs), {
    cwd: work.dir,
    timeout: 120_000,
    env: target.childEnv(itemTmp),
  });
  const stdout = r.stdout ?? '';
  const stderr = r.stderr ?? '';
  let json = null;
  for (const line of stdout.trim().split(/\r?\n/).reverse()) {
    const s = line.trim();
    if (s.startsWith('{') && s.endsWith('}')) {
      try { json = JSON.parse(s); break; } catch { /* keep scanning */ }
    }
  }
  return { status: r.status, stdout, stderr, json };
}

function matches(expected, actual) {
  if (actual === null || actual === undefined) return false;
  for (const [k, v] of Object.entries(expected)) {
    if (k === 'codes') {
      const text = actual.__stderr ?? '';
      if (!v.every((c) => text.includes(c))) return false;
    } else if (k === 'stderrIncludes') {
      if (!(actual.__stderr ?? '').includes(v)) return false;
    } else if (k === 'stdoutIncludes') {
      if (!(actual.__stdout ?? '').includes(v)) return false;
    } else if (typeof v === 'number' || typeof v === 'boolean' || typeof v === 'string') {
      if (actual[k] !== v) return false;
    }
  }
  return true;
}

function shape(actual) {
  const out = {};
  for (const k of ['status', 'tag', 'i32', 'i64', 'u32', 'f32Bits', 'f64Bits', 'bool', 'str', 'code', 'fuelConsumed', 'exitCode']) {
    if (actual && actual[k] !== undefined) out[k] = actual[k];
  }
  return out;
}

function judgeRow(kind, item, expected, actual, extra = {}) {
  const devHit = item.deviation ? matches(item.deviation.observed, actual) : false;
  const okHit = matches(expected, actual);
  let verdict;
  if (okHit) verdict = item.deviation ? 'XPASS' : 'PASS';
  else if (devHit) verdict = 'KNOWN';
  else verdict = 'FAIL';
  return {
    kind,
    id: item.id,
    title: item.title,
    verdict,
    expected,
    actual: shape(actual),
    note: item.deviation?.note ?? '',
    ...extra,
  };
}

try {
  const t0 = Date.now();

  // ---- 1. 语言用例（完全独立，并发执行） ----
  const selectedCases = manifest.cases.filter((c) => (!onlyGroup || c.group === onlyGroup) && (!onlyId || c.id === onlyId));
  const caseRows = await runPool(selectedCases, jobs, async (c) => {
    const args = ['run', c.file, '--entry', c.entry ?? 'main'];
    if (c.args?.length) args.push('--args', c.args.join(','));
    if (c.fuel !== undefined) args.push('--fuel', String(c.fuel));
    const r = await runTsfgc(args, `case-${c.id}`);
    const actual = { ...(r.json ?? {}), exitCode: r.status, __stderr: r.stderr, __stdout: r.stdout };
    const expected = c.expect;
    if (expected.status === 'reject') {
      const ok = r.status === 2 && (expected.codes ?? []).every((code) => r.stderr.includes(code)) &&
        (!r.json || r.json.status !== 'ok');
      if (ok) {
        return { kind: 'case', id: c.id, title: c.title, verdict: 'PASS', expected, actual: { exitCode: r.status, stderr: firstLine(r.stderr) }, note: '' };
      }
      const devHit = c.deviation ? matches(c.deviation.observed, actual) : false;
      return {
        kind: 'case',
        id: c.id,
        title: c.title,
        verdict: devHit ? 'KNOWN' : 'FAIL',
        expected,
        actual: { exitCode: r.status, stderr: firstLine(r.stderr) },
        note: c.deviation?.note ?? '',
      };
    }
    return judgeRow('case', c, expected, actual);
  });

  // ---- 2. CLI 检查（先统一构建一次 proj-demo 共享只读产物，再并发运行所有 CLI 检查） ----
  const selectedCli = onlyGroup
    ? []
    : (manifest.cliChecks ?? []).filter((chk) => !onlyId || chk.id === onlyId);

  let demoBuilt = false;
  let demoBuildStatus = 0;
  const needsDemo = selectedCli.some((chk) => chk.needs === 'proj-demo' || chk.id === 'cli-08');
  if (needsDemo) {
    const b = await runTsfgc(['build', 'proj-demo', '--out', 'out-build'], 'prep-proj-demo');
    demoBuildStatus = b.status;
    if (b.status === 0) {
      demoBuilt = true;
      try {
        mkdirSync(join(work.dir, 'out'), { recursive: true });
        writeFileSync(join(work.dir, 'out', 'demo.tbc'), readFileSync(join(work.dir, 'out-build', 'demo.tbc')));
      } catch { /* ignore */ }
    }
  }

  const cliRows = await runPool(selectedCli, jobs, async (chk) => {
    if (chk.needs === 'proj-demo' && !demoBuilt) {
      return { kind: 'cli', id: chk.id, title: chk.title, verdict: 'SKIP', expected: chk.expect, actual: { exitCode: demoBuildStatus }, note: '需要先成功构建 proj-demo' };
    }
    const r = await runTsfgc(chk.run, `cli-${chk.id}`);
    const actual = { ...(r.json ?? {}), exitCode: r.status, __stderr: r.stderr, __stdout: r.stdout };
    const expected = { ...chk.expect };
    if (expected.fileCreated) {
      const rel = expected.fileCreated;
      actual.fileCreated = existsSync(join(work.dir, rel));
      expected.fileCreated = true;
    }
    return judgeRow('cli', chk, expected, actual);
  });

  const rows = [...caseRows, ...cliRows];
  const elapsedSec = ((Date.now() - t0) / 1000).toFixed(1);

  let pass = 0, known = 0, fail = 0, xpass = 0, skip = 0;
  for (const r of rows) {
    if (r.verdict === 'PASS') pass++;
    else if (r.verdict === 'KNOWN') known++;
    else if (r.verdict === 'FAIL') fail++;
    else if (r.verdict === 'XPASS') xpass++;
    else skip++;
  }

  const pad = (s, n) => String(s ?? '').padEnd(n);
  const lines = [];
  lines.push('');
  lines.push('  ' + pad('ID', 10) + pad('RESULT', 8) + pad('CASE', 52) + 'EXPECTED');
  for (const r of rows) {
    const exp = r.expected.status === 'reject'
      ? 'reject ' + (r.expected.codes ?? []).join(',')
      : r.expected.exitCode !== undefined && r.expected.status === undefined
        ? 'exit=' + r.expected.exitCode
        : `${r.expected.status ?? 'ok'}=` + (r.expected.code ?? r.expected.i32 ?? r.expected.str ?? r.expected.tag ?? '');
    lines.push('  ' + pad(r.id, 10) + pad(r.verdict, 8) + pad(r.title, 52) + exp);
  }
  lines.push('');
  lines.push(`  合计 ${rows.length}（耗时 ${elapsedSec}s, jobs=${jobs}）：PASS ${pass} / KNOWN ${known} / FAIL ${fail} / XPASS ${xpass} / SKIP ${skip}`);
  console.log(lines.join('\n'));

  if (resultsDir) {
    writeFileSync(join(resultsDir, 'results.json'), JSON.stringify({
      generatedAt: new Date().toISOString(),
      target: target.label,
      elapsedSec: Number(elapsedSec),
      jobs,
      summary: { total: rows.length, pass, known, fail, xpass, skip },
      rows,
    }, null, 2));

    const md = [];
    md.push('# tsfg 一致性用例执行结果（自动生成）', '');
    md.push(`- 生成时间：${new Date().toISOString()}`, `- 目标：\`${target.label}\`（耗时 ${elapsedSec}s, jobs=${jobs}）`, '');
    md.push(`**PASS ${pass} / KNOWN ${known} / FAIL ${fail} / XPASS ${xpass} / SKIP ${skip}**`, '');
    md.push('| ID | 结果 | 用例 | 期望 | 实际 |', '| --- | --- | --- | --- | --- |');
    for (const r of rows) {
      const exp = r.expected.status === 'reject' ? 'reject ' + (r.expected.codes ?? []).join(',') : JSON.stringify(shape(r.expected));
      const act = JSON.stringify(r.actual);
      md.push(`| ${r.id} | ${r.verdict} | ${r.title} | \`${oneLine(exp)}\` | \`${oneLine(act)}\` |`);
    }
    writeFileSync(join(resultsDir, 'SUMMARY.md'), md.join('\n'));
  }

  if (fail > 0 || known > 0 || skip > 0) process.exitCode = 1;
} finally {
  cleanupWorkDir(work);
}

function firstLine(s) { return (s ?? '').split(/\r?\n/)[0]; }
function oneLine(s) { return String(s).replace(/\|/g, '\\|'); }
