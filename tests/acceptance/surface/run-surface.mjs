#!/usr/bin/env node
// 语言特性全量探测执行器（支持仓库原生模式与 --sdk <dir> 模式，默认按 CPU 核数并发执行）。
//
//   node tests/acceptance/surface/run-surface.mjs                      # 全部
//   node tests/acceptance/surface/run-surface.mjs --group expressions  # 单组
//   node tests/acceptance/surface/run-surface.mjs --id expr-07         # 单条
//   node tests/acceptance/surface/run-surface.mjs --jobs 16            # 指定并发度
//   node tests/acceptance/surface/run-surface.mjs --sdk <sdk-dir>      # 针对指定 SDK 包运行
//   node tests/acceptance/surface/run-surface.mjs --results-dir <dir>  # 额外输出 surface.json / surface.md

import { mkdirSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import {
  argOf,
  cleanupWorkDir,
  createWorkDir,
  resolveAcceptanceTarget,
  resolveJobs,
  resolveResultsDir,
  runPool,
  spawnAsync,
} from '../resolve-target.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const argv = process.argv.slice(2);
const onlyGroup = argOf(argv, '--group');
const onlyId = argOf(argv, '--id');
const jobs = resolveJobs(argv, 12);
const target = resolveAcceptanceTarget(argv);
const resultsDir = resolveResultsDir(argv);
const work = createWorkDir('surface', argv);
const nodeExe = process.execPath;

const casesDir = join(work.dir, 'surface-cases');
const tempRoot = join(work.dir, 'tmp');
mkdirSync(casesDir, { recursive: true });
mkdirSync(tempRoot, { recursive: true });

const parts = await Promise.all([
  import(pathToFileURL(join(here, 'probes-expr.mjs')).href),
  import(pathToFileURL(join(here, 'probes-types.mjs')).href),
  import(pathToFileURL(join(here, 'probes-runtime.mjs')).href),
  import(pathToFileURL(join(here, 'probes-extra.mjs')).href),
  import(pathToFileURL(join(here, 'probes-jai.mjs')).href),
  import(pathToFileURL(join(here, 'probes-evolution.mjs')).href),
]);
const probes = parts.flatMap((m) => m.probes);

async function runOne(p) {
  const dir = join(casesDir, p.id);
  mkdirSync(dir, { recursive: true });
  if (p.files) {
    for (const [rel, content] of Object.entries(p.files)) {
      const full = join(dir, rel);
      mkdirSync(dirname(full), { recursive: true });
      writeFileSync(full, content);
    }
  }
  const file = join(dir, p.files ? 'main.ts' : `${p.id}.ts`);
  writeFileSync(file, `// ${p.note}\n${p.code}\n`);
  const itemTmp = join(tempRoot, p.id);
  mkdirSync(itemTmp, { recursive: true });

  const args = ['run', file, '--entry', p.entry ?? 'main'];
  if (p.args?.length) args.push('--args', p.args.join(','));
  if (p.fuel !== undefined) args.push('--fuel', String(p.fuel));
  const r = await spawnAsync(target.cliExe, target.cliArgs(args), {
    cwd: work.dir,
    timeout: 90_000,
    env: target.childEnv(itemTmp),
  });
  const stdout = r.stdout ?? '';
  const stderr = r.stderr ?? '';
  let json = null;
  for (const line of stdout.trim().split(/\r?\n/).reverse()) {
    const s = line.trim();
    if (s.startsWith('{') && s.endsWith('}')) { try { json = JSON.parse(s); break; } catch { /* keep */ } }
  }
  const codes = [...stderr.matchAll(/(?:r\d\d-[a-z0-9-]+|TS\d{4})/g)].map((m) => m[0]);
  const uniq = [...new Set(codes)];
  return { p, file, status: r.status, json, stderr: stderr.trim(), codes: uniq, timedOut: r.timedOut };
}

function classify(r) {
  const { p, json, status, stderr, codes, timedOut } = r;
  const raw = { exitCode: status, stderr: stderr.split(/\r?\n/)[0] ?? '' };
  if (timedOut || (status !== 0 && status !== 2)) return { verdict: 'BUG', detail: `exit=${status} ${raw.stderr}` };

  const expect = p.expect;
  if (!expect || expect === 'explore') {
    if (json?.status === 'ok') return { verdict: 'ACCEPTED', detail: `ok ${pick(json)}` };
    if (json?.status === 'trap') return { verdict: 'ACCEPTED', detail: `trap ${json.code ?? ''}` };
    if (json?.status) return { verdict: 'ACCEPTED', detail: `${json.status} ${json.code ?? ''}` };
    if (status === 2 && codes.length) return { verdict: 'REJECTED', detail: `reject ${codes.slice(0, 3).join(' ')}` };
    return { verdict: 'BUG', detail: `unstructured: ${raw.stderr || '(empty)'}` };
  }

  if (expect.status === 'reject') {
    if (json?.status === 'ok' || json?.status === 'trap') return { verdict: 'WRONG', detail: `expected reject, got ${json.status}` };
    const ok = (!expect.codes || expect.codes.every((c) => stderr.includes(c)));
    return ok ? { verdict: 'PASS', detail: `reject ${expect.codes?.join(',') ?? ''}` } : { verdict: 'WRONG', detail: `reject codes [${codes.join(',')}] != [${expect.codes.join(',')}]` };
  }

  if (!json) {
    if (status === 2 && codes.length) return { verdict: 'GAP', detail: `rejected ${codes.slice(0, 3).join(' ')}` };
    return { verdict: 'BUG', detail: `no json: ${raw.stderr || '(empty)'}` };
  }
  if (json.status !== expect.status) return { verdict: 'WRONG', detail: `expected ${expect.status}, got ${json.status}${json.code ? ' ' + json.code : ''}` };
  if (expect.status === 'trap') return json.code === expect.code ? { verdict: 'PASS', detail: `trap ${json.code}` } : { verdict: 'WRONG', detail: `trap ${json.code} != ${expect.code}` };
  const keys = Object.keys(expect).filter((k) => k !== 'status');
  const bad = keys.filter((k) => String(json[k]) !== String(expect[k]));
  return bad.length === 0 ? { verdict: 'PASS', detail: `ok ${pick(json)}` } : { verdict: 'WRONG', detail: bad.map((k) => `${k}=${json[k]}!=${expect[k]}`).join(' ') };
}

function pick(j) {
  const k = ['i32', 'i64Str', 'u64Str', 'str', 'bool', 'f64Bits', 'f32Bits', 'fuelConsumed', 'tag'];
  return k.filter((x) => j[x] !== undefined && j[x] !== '' && j[x] !== 0).map((x) => `${x}=${j[x]}`).join(' ') || `tag=${j.tag}`;
}

try {
  const t0 = Date.now();
  const selected = probes.filter((p) => (!onlyGroup || p.group === onlyGroup) && (!onlyId || p.id === onlyId));
  const results = await runPool(selected, jobs, async (p) => {
    const r = await runOne(p);
    const c = classify(r);
    return { id: p.id, group: p.group, note: p.note, expect: p.expect ?? 'explore', ...c, raw: r.json ? { status: r.json.status, code: r.json.code } : null, stderr: r.stderr.split(/\r?\n/)[0] ?? '' };
  });
  const elapsedSec = ((Date.now() - t0) / 1000).toFixed(1);

  const pad = (s, n) => String(s ?? '').padEnd(n);
  const groups = [...new Set(results.map((r) => r.group))];
  console.log('');
  for (const g of groups) {
    const rows = results.filter((r) => r.group === g);
    console.log(`  ── ${g} (${rows.length})`);
    for (const r of rows) console.log('  ' + pad(r.id, 12) + pad(r.verdict, 10) + pad(r.note, 44) + r.detail);
  }
  const tally = (v) => results.filter((r) => r.verdict === v).length;
  console.log('');
  console.log(`  合计 ${results.length}（耗时 ${elapsedSec}s, jobs=${jobs}）：PASS ${tally('PASS')} / GAP ${tally('GAP')} / WRONG ${tally('WRONG')} / BUG ${tally('BUG')} / ACCEPTED ${tally('ACCEPTED')} / REJECTED ${tally('REJECTED')}`);

  if (resultsDir) {
    const suffix = onlyGroup || onlyId ? `-${onlyId ?? onlyGroup}` : '';
    const byGroup = groups.map((g) => {
      const rows = results.filter((r) => r.group === g);
      const t = (v) => rows.filter((r) => r.verdict === v).length;
      return { group: g, total: rows.length, pass: t('PASS'), gap: t('GAP'), wrong: t('WRONG'), bug: t('BUG'), accepted: t('ACCEPTED'), rejected: t('REJECTED') };
    });
    writeFileSync(join(resultsDir, `surface${suffix}.json`), JSON.stringify({
      generatedAt: new Date().toISOString(),
      target: target.label,
      elapsedSec: Number(elapsedSec),
      jobs,
      summary: { total: results.length, pass: tally('PASS'), gap: tally('GAP'), wrong: tally('WRONG'), bug: tally('BUG'), accepted: tCount('ACCEPTED'), rejected: tCount('REJECTED') },
      byGroup, results,
    }, null, 2));

    const md = ['# 语言特性全量探测结果（自动生成）', '', `- 生成时间：${new Date().toISOString()}`, `- 目标：\`${target.label}\`（耗时 ${elapsedSec}s, jobs=${jobs}）`, '',
      `**PASS ${tally('PASS')} / GAP ${tally('GAP')} / WRONG ${tally('WRONG')} / BUG ${tally('BUG')} / ACCEPTED ${tally('ACCEPTED')} / REJECTED ${tally('REJECTED')}**`, '',
      '| 组 | 总数 | PASS | GAP | WRONG | BUG | 能用(explore) | 被拒(explore) |', '| --- | --- | --- | --- | --- | --- | --- | --- |'];
    for (const g of byGroup) md.push(`| ${g.group} | ${g.total} | ${g.pass} | ${g.gap} | ${g.wrong} | ${g.bug} | ${g.accepted} | ${g.rejected} |`);
    md.push('', '| ID | 判定 | 说明 | 实际 |', '| --- | --- | --- | --- |');
    for (const r of results) md.push(`| ${r.id} | ${r.verdict} | ${r.note.replace(/\|/g, '\\|')} | \`${r.detail.replace(/\|/g, '\\|')}\` |`);
    writeFileSync(join(resultsDir, `surface${suffix}.md`), md.join('\n'));
  }

  if (tally('GAP') + tally('WRONG') + tally('BUG') > 0) process.exitCode = 1;

  function tCount(v) { return results.filter((r) => r.verdict === v).length; }
} finally {
  cleanupWorkDir(work);
}
