#!/usr/bin/env node
// tsfg 一致性用例执行器（支持直接针对 tcfg 仓库运行，也支持 --sdk <dir> 针对打包 SDK 运行）。
//
//   node tests/acceptance/run-cases.mjs                      # 跑全部（默认 repo 模式，产物落临时目录）
//   node tests/acceptance/run-cases.mjs --group numeric      # 只跑一组
//   node tests/acceptance/run-cases.mjs --id num-024         # 只跑一条
//   node tests/acceptance/run-cases.mjs --sdk <sdk-dir>      # 针对指定 SDK 包运行
//   node tests/acceptance/run-cases.mjs --results-dir <dir>  # 额外输出 results.json / SUMMARY.md

import { spawnSync } from 'node:child_process';
import { cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  argOf,
  cleanupWorkDir,
  createWorkDir,
  resolveAcceptanceTarget,
  resolveResultsDir,
} from './resolve-target.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const manifestPath = join(here, 'cases.json');
const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));

const argv = process.argv.slice(2);
const onlyGroup = argOf(argv, '--group');
const onlyId = argOf(argv, '--id');
const target = resolveAcceptanceTarget(argv);
const resultsDir = resolveResultsDir(argv);
const work = createWorkDir('cases', argv);
const nodeExe = process.execPath;

const tmpDir = join(work.dir, 'tmp');
mkdirSync(tmpDir, { recursive: true });
cpSync(join(here, 'proj-demo'), join(work.dir, 'proj-demo'), { recursive: true });
cpSync(join(here, 'proj-consumer'), join(work.dir, 'proj-consumer'), { recursive: true });

function rewriteArg(a) {
  if (typeof a === 'string' && a.startsWith('cases/')) {
    return join(here, a);
  }
  return a;
}

function runTsfgc(args) {
  const mappedArgs = args.map(rewriteArg);
  const r = spawnSync(nodeExe, [target.tsfgc, ...mappedArgs], {
    cwd: work.dir,
    encoding: 'utf8',
    timeout: 120_000,
    windowsHide: true,
    env: target.childEnv(tmpDir),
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

const rows = [];
let pass = 0, known = 0, fail = 0, xpass = 0, skip = 0;

function record(kind, id, title, verdict, detail) {
  rows.push({ kind, id, title, verdict, ...detail });
  if (verdict === 'PASS') pass++;
  else if (verdict === 'KNOWN') known++;
  else if (verdict === 'FAIL') fail++;
  else if (verdict === 'XPASS') xpass++;
  else skip++;
}

function judge(item, expected, actual, extra = {}) {
  const devHit = item.deviation ? matches(item.deviation.observed, actual) : false;
  const okHit = matches(expected, actual);
  let verdict;
  if (okHit) verdict = item.deviation ? 'XPASS' : 'PASS';
  else if (devHit) verdict = 'KNOWN';
  else verdict = 'FAIL';
  record(item.kind ?? 'case', item.id, item.title, verdict, {
    expected, actual: shape(actual), note: item.deviation?.note ?? '', ...extra,
  });
}

try {
  // ---- 语言用例 ----
  for (const c of manifest.cases) {
    if (onlyGroup && c.group !== onlyGroup) continue;
    if (onlyId && c.id !== onlyId) continue;
    const args = ['run', c.file, '--entry', c.entry ?? 'main'];
    if (c.args?.length) args.push('--args', c.args.join(','));
    if (c.fuel !== undefined) args.push('--fuel', String(c.fuel));
    const r = runTsfgc(args);
    const actual = { ...(r.json ?? {}), exitCode: r.status, __stderr: r.stderr, __stdout: r.stdout };

    const expected = c.expect;
    if (expected.status === 'reject') {
      const ok = r.status === 2 && (expected.codes ?? []).every((code) => r.stderr.includes(code)) &&
        (!r.json || r.json.status !== 'ok');
      if (ok) {
        pass++;
        rows.push({ kind: 'case', id: c.id, title: c.title, verdict: 'PASS', expected, actual: { exitCode: r.status, stderr: firstLine(r.stderr) }, note: '' });
      } else {
        const devHit = c.deviation ? matches(c.deviation.observed, actual) : false;
        const v = devHit ? 'KNOWN' : 'FAIL';
        if (v === 'KNOWN') known++; else fail++;
        rows.push({ kind: 'case', id: c.id, title: c.title, verdict: v, expected, actual: { exitCode: r.status, stderr: firstLine(r.stderr) }, note: c.deviation?.note ?? '' });
      }
      continue;
    }
    judge({ ...c, kind: 'case' }, expected, actual);
  }

  // ---- CLI 检查 ----
  let demoBuilt = existsSync(join(work.dir, 'out-build', 'demo.tpkg'));
  for (const chk of manifest.cliChecks ?? []) {
    if (onlyGroup) continue;
    if (onlyId && chk.id !== onlyId) continue;
    if (chk.needs === 'proj-demo' && !demoBuilt) {
      const b = runTsfgc(['build', 'proj-demo', '--out', 'out-build']);
      if (b.status !== 0) {
        skip++;
        rows.push({ kind: 'cli', id: chk.id, title: chk.title, verdict: 'SKIP', expected: chk.expect, actual: { exitCode: b.status }, note: '需要先成功构建 proj-demo' });
        continue;
      }
      demoBuilt = true;
    }
    if (chk.id === 'cli-08' && !existsSync(join(work.dir, 'out', 'demo.tbc'))) {
      if (!demoBuilt) {
        const b = runTsfgc(['build', 'proj-demo', '--out', 'out-build']);
        if (b.status === 0) demoBuilt = true;
      }
      try {
        mkdirSync(join(work.dir, 'out'), { recursive: true });
        writeFileSync(join(work.dir, 'out', 'demo.tbc'), readFileSync(join(work.dir, 'out-build', 'demo.tbc')));
      } catch { /* ignore */ }
    }
    const r = runTsfgc(chk.run);
    const actual = { ...(r.json ?? {}), exitCode: r.status, __stderr: r.stderr, __stdout: r.stdout };
    const expected = { ...chk.expect };
    if (expected.fileCreated) {
      const rel = expected.fileCreated;
      actual.fileCreated = existsSync(join(work.dir, rel));
      expected.fileCreated = true;
    }
    judge({ ...chk, kind: 'cli' }, expected, actual);
  }

  // ---- 输出 ----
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
  lines.push(`  合计 ${rows.length}：PASS ${pass} / KNOWN ${known} / FAIL ${fail} / XPASS ${xpass} / SKIP ${skip}`);
  console.log(lines.join('\n'));

  if (resultsDir) {
    writeFileSync(join(resultsDir, 'results.json'), JSON.stringify({
      generatedAt: new Date().toISOString(),
      target: target.label,
      summary: { total: rows.length, pass, known, fail, xpass, skip },
      rows,
    }, null, 2));

    const md = [];
    md.push('# tsfg 一致性用例执行结果（自动生成）', '');
    md.push(`- 生成时间：${new Date().toISOString()}`, `- 目标：\`${target.label}\``, '');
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
