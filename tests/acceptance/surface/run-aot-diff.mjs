#!/usr/bin/env node
// AOT vs VM 语义差分测试执行器（支持直接针对 tcfg 仓库运行，也支持 --sdk <dir> 针对打包 SDK 运行）。
//
//   node tests/acceptance/surface/run-aot-diff.mjs                # 跑默认精选集（184 条覆盖全语言面）
//   node tests/acceptance/surface/run-aot-diff.mjs --all          # 跑全部非 reject 探针（303 条）
//   node tests/acceptance/surface/run-aot-diff.mjs --group stdlib3
//   node tests/acceptance/surface/run-aot-diff.mjs --id r11-18
//   node tests/acceptance/surface/run-aot-diff.mjs --jobs 6
//   node tests/acceptance/surface/run-aot-diff.mjs --sdk <sdk-dir> --results-dir <dir>

import { spawn } from 'node:child_process';
import { mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import {
  argOf,
  cleanupWorkDir,
  createWorkDir,
  resolveAcceptanceTarget,
  resolveJobs,
  resolveResultsDir,
} from '../resolve-target.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const argv = process.argv.slice(2);
const hasFlag = (n) => argv.includes(n);
const onlyGroup = argOf(argv, '--group');
const onlyId = argOf(argv, '--id');
const runAll = hasFlag('--all');
const jobs = resolveJobs(argv, 10);
const profile = argOf(argv, '--profile') ?? 'release';

const target = resolveAcceptanceTarget(argv);
const resultsDir = resolveResultsDir(argv);
const work = createWorkDir('aot-diff', argv);
const nodeExe = process.execPath;
const casesDir = join(work.dir, 'surface-cases');
const aotOutRoot = join(work.dir, 'aot-diff');

// 184 条精选探针：覆盖表达式、位运算/移位/回绕/范围检查/i8..u64、f16/f32/f64/NaN/-0/次正规、
// 字符串/StringView/UTF-16、数组/解构/rest/spread、Map/Set、闭包与捕获变异、类/继承/super/Error 子类、
// 泛型、try/catch/finally/trap、Math 全部 19 方法+5 常量、Number 静态成员、Round 11 标准库、控制流、多文件模块。
const CURATED_IDS = [
  'expr-01', 'expr-04', 'expr-05', 'expr-06', 'expr-08', 'expr-09', 'expr-12', 'expr-14', 'expr-15', 'expr-16', 'expr-25', 'expr-29', 'expr-37',
  'stmt-02', 'stmt-04', 'stmt-05', 'stmt-06', 'stmt-07', 'stmt-09', 'stmt-10', 'stmt-19', 'stmt-20', 'stmt-22', 'new-12',
  'num-01', 'num-02', 'num-04', 'num-05', 'num-06', 'num-07', 'num-10', 'num-11', 'num-12', 'num-15', 'num-18', 'num-19',
  'ned-02', 'ned-03', 'ned-05', 'ned-06', 'ned-13', 'ned-14', 'ned-15', 'shf-05', 'shf-06', 'shf-07', 'as-01',
  'flt-01', 'flt-02', 'flt-03', 'flt-04', 'flt-06', 'flt-09', 'flt-10', 'flt-11', 'flt-12',
  'ned-08', 'ned-09', 'ned-10', 'ned-11', 'new-07', 'new-08', 'f16-01', 'f16-02',
  'str-02', 'str-03', 'str-06', 'str-07', 'sed-02', 'sed-03', 'sed-06', 'sv-01', 'sv-02', 'sv-04',
  'arr-01', 'arr-03', 'arr-09', 'arr-10', 'arr-13', 'arr-15', 'aed-01', 'new-04', 'new-05', 'new-10b', 'new-10c', 'new-10d', 'rst-01',
  'new-01', 'new-02',
  'cl-01', 'cl-02', 'cl-04', 'cl-05', 'cl-06', 'cl-07', 'cl-08', 'cl-09', 'cl-10', 'cl-11',
  'class-07', 'class-08', 'class-12', 'class-13', 'ced-01', 'ced-02', 'ced-03', 'ced-08',
  'errx-01', 'errx-02', 'errx-04', 'errx-06', 'errx-08', 'errx-09', 'errx-10',
  'type-09', 'type-10', 'type-16', 'type-17', 'gen-01', 'gen-04',
  'err-01', 'err-03', 'exd-01', 'exd-02', 'exd-03', 'exd-04', 'exd-05', 'bud-01', 'bud-02', 'bud-03',
  'math-01', 'math-02', 'math-03', 'math-04', 'math-05', 'math-06', 'math-07', 'math-08', 'math-09', 'math-10', 'math-11', 'math-12', 'math-13', 'numx-01', 'numx-02',
  'r11-01', 'r11-02', 'r11-03', 'r11-04', 'r11-05', 'r11-06', 'r11-07', 'r11-08', 'r11-09',
  'r11-10', 'r11-11', 'r11-12', 'r11-13', 'r11-14', 'r11-15', 'r11-16', 'r11-17', 'r11-18',
  'r11-19', 'r11-20', 'r11-21', 'r11-22', 'r11-23', 'r11-24', 'r11-25', 'r11-26', 'r11-27', 'r11-28', 'r11-29', 'r11-30',
  'jai-01', 'jai-10', 'jai-11', 'jai-13', 'jai-16', 'jai-17', 'jai-18',
  'evo-01', 'evo-02', 'evo-03', 'evo-06', 'evo-07', 'evo-08', 'evo-09', 'evo-10', 'evo-11',
  'mod-01', 'mod-02', 'mod-03', 'mod-04', 'mod-08', 'mark-01', 'mark-02', 'new-13', 'unk-01',
];

const parts = await Promise.all([
  import(pathToFileURL(join(here, 'probes-expr.mjs')).href),
  import(pathToFileURL(join(here, 'probes-types.mjs')).href),
  import(pathToFileURL(join(here, 'probes-runtime.mjs')).href),
  import(pathToFileURL(join(here, 'probes-extra.mjs')).href),
  import(pathToFileURL(join(here, 'probes-jai.mjs')).href),
  import(pathToFileURL(join(here, 'probes-evolution.mjs')).href),
]);
const allProbes = parts.flatMap((m) => m.probes);
const curatedSet = new Set(CURATED_IDS);

let selected;
if (onlyId) {
  selected = allProbes.filter((p) => p.id === onlyId);
} else if (onlyGroup) {
  selected = allProbes.filter((p) => p.group === onlyGroup && p.expect?.status !== 'reject');
} else if (runAll) {
  selected = allProbes.filter((p) => p.expect?.status !== 'reject' && p.fuel === undefined);
} else {
  selected = allProbes.filter((p) => curatedSet.has(p.id));
}

mkdirSync(casesDir, { recursive: true });
mkdirSync(aotOutRoot, { recursive: true });

function execAsync(args, env, timeoutMs = 120_000) {
  return new Promise((resolvePromise) => {
    const child = spawn(target.cliExe, target.cliArgs(args), {
      cwd: work.dir,
      env,
      windowsHide: true,
    });
    let stdout = '';
    let stderr = '';
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      try { child.kill(); } catch { /* ignore */ }
    }, timeoutMs);
    child.stdout.on('data', (d) => { stdout += d.toString('utf8'); });
    child.stderr.on('data', (d) => { stderr += d.toString('utf8'); });
    child.on('close', (code) => {
      clearTimeout(timer);
      const lines = stdout.trim().length ? stdout.trim().split(/\r?\n/) : [];
      let json = null;
      let jsonIdx = -1;
      for (let i = lines.length - 1; i >= 0; i--) {
        const s = lines[i].trim();
        if (s.startsWith('{') && s.endsWith('}')) {
          try { json = JSON.parse(s); jsonIdx = i; break; } catch { /* keep scanning */ }
        }
      }
      const consoleOut = jsonIdx >= 0 ? lines.slice(0, jsonIdx).join('\n') : stdout.trim();
      const diagCodes = [...new Set([...stderr.matchAll(/r\d\d-[a-z0-9-]+/g)].map((m) => m[0]))];
      resolvePromise({ exitCode: code, stdout, stderr: stderr.trim(), json, consoleOut, diagCodes, timedOut });
    });
  });
}

function writeProbeFiles(p) {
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
  return file;
}

const TAG_VALUE_FIELD = {
  2: 'bool',
  3: 'i32',
  4: 'f64Bits',
  9: 'str',
  10: 'i64Str',
  11: 'u32',
  12: 'u64Str',
  13: 'f32Bits',
};

function compareVmAot(vm, aot) {
  if (vm.timedOut) return { verdict: 'VM_ERR', diffs: ['VM timed out'] };
  if (aot.timedOut) return { verdict: 'AOT_ERR', diffs: ['AOT timed out'] };
  if (vm.exitCode !== 0 && vm.exitCode !== 2) return { verdict: 'VM_ERR', diffs: [`VM exit=${vm.exitCode}`] };
  if (aot.exitCode !== 0 && aot.exitCode !== 2) return { verdict: 'AOT_ERR', diffs: [`AOT exit=${aot.exitCode} ${aot.stderr.split(/\r?\n/)[0] ?? ''}`] };

  if (!vm.json && !aot.json) {
    if (vm.exitCode === aot.exitCode && vm.diagCodes.join(',') === aot.diagCodes.join(',')) {
      return { verdict: 'SKIP_REJECT', diffs: [] };
    }
    return { verdict: 'DIFF', diffs: [`reject diag vm=[${vm.diagCodes}] aot=[${aot.diagCodes}]`] };
  }
  if (!vm.json && aot.json) {
    return { verdict: 'DIFF', diffs: [`VM rejected ([${vm.diagCodes}]) but AOT ran (${aot.json.status})`] };
  }
  if (vm.json && !aot.json) {
    return { verdict: 'AOT_ERR', diffs: [`VM ran (${vm.json.status}) but AOT failed (exit=${aot.exitCode}): ${aot.stderr.split(/\r?\n/)[0] ?? '(empty)'}`] };
  }

  const diffs = [];
  if (vm.exitCode !== aot.exitCode) diffs.push(`exitCode: vm=${vm.exitCode} aot=${aot.exitCode}`);
  if (vm.consoleOut !== aot.consoleOut) diffs.push(`stdout: vm=${JSON.stringify(vm.consoleOut)} aot=${JSON.stringify(aot.consoleOut)}`);
  if (vm.json.status !== aot.json.status) diffs.push(`status: vm=${JSON.stringify(vm.json.status)} aot=${JSON.stringify(aot.json.status)}`);

  if (vm.json.status === 'trap' || vm.json.status === 'managed_exception' || vm.json.status === 'reject' || vm.json.status === 'invalid_request') {
    if ((vm.json.code ?? '') !== (aot.json.code ?? '')) {
      diffs.push(`code: vm=${JSON.stringify(vm.json.code)} aot=${JSON.stringify(aot.json.code)}`);
    }
  } else if (vm.json.status === 'ok') {
    if (vm.json.tag !== aot.json.tag) {
      diffs.push(`tag: vm=${JSON.stringify(vm.json.tag)} aot=${JSON.stringify(aot.json.tag)}`);
    }
    const field = TAG_VALUE_FIELD[vm.json.tag];
    if (field) {
      const v = vm.json[field];
      const a = aot.json[field];
      if (v === undefined || a === undefined || String(v) !== String(a)) {
        diffs.push(`${field}: vm=${JSON.stringify(v)} aot=${JSON.stringify(a)}`);
      }
    }
  }

  if (String(vm.json.fuelConsumed) !== String(aot.json.fuelConsumed)) {
    diffs.push(`fuelConsumed: vm=${JSON.stringify(vm.json.fuelConsumed)} aot=${JSON.stringify(aot.json.fuelConsumed)}`);
  }

  return diffs.length === 0 ? { verdict: 'MATCH', diffs: [] } : { verdict: 'DIFF', diffs };
}

function summarizeJson(j) {
  if (!j) return 'no-json';
  const keys = ['status', 'code', 'tag', 'i32', 'u32', 'i64Str', 'u64Str', 'str', 'bool', 'f64Bits', 'f32Bits', 'fuelConsumed'];
  return keys.filter((k) => j[k] !== undefined && j[k] !== '').map((k) => `${k}=${j[k]}`).join(' ');
}

async function runProbeDiff(p) {
  const file = writeProbeFiles(p);
  const workDir = join(aotOutRoot, p.id);
  const tmpVm = join(workDir, 'tmp-vm');
  const tmpAot = join(workDir, 'tmp-aot');
  const exePath = join(workDir, `${p.id}.exe`);
  mkdirSync(tmpVm, { recursive: true });
  mkdirSync(tmpAot, { recursive: true });

  const entry = p.entry ?? 'main';
  const vmArgs = ['run', file, '--entry', entry];
  const aotArgs = ['aot', file, '--entry', entry, '--mode', 'exe', '--profile', profile, '--out', exePath, '--run'];
  if (p.args?.length) {
    vmArgs.push('--args', p.args.join(','));
    aotArgs.push('--args', p.args.join(','));
  }
  if (p.fuel !== undefined) {
    vmArgs.push('--fuel', String(p.fuel));
  }

  const [vm, aot] = await Promise.all([
    execAsync(vmArgs, target.childEnv(tmpVm)),
    execAsync(aotArgs, target.childEnv(tmpAot)),
  ]);

  const cmp = compareVmAot(vm, aot);

  try { rmSync(workDir, { recursive: true, force: true }); } catch { /* ignore */ }

  return {
    id: p.id,
    group: p.group,
    note: p.note,
    verdict: cmp.verdict,
    diffs: cmp.diffs,
    vmSummary: summarizeJson(vm.json),
    aotSummary: summarizeJson(aot.json),
    vmExit: vm.exitCode,
    aotExit: aot.exitCode,
    vmStderr: vm.stderr.split(/\r?\n/).slice(0, 3).join(' | '),
    aotStderr: aot.stderr.split(/\r?\n/).slice(0, 3).join(' | '),
  };
}

try {
  const results = new Array(selected.length);
  let cursor = 0;
  async function worker() {
    while (true) {
      const idx = cursor++;
      if (idx >= selected.length) break;
      results[idx] = await runProbeDiff(selected[idx]);
    }
  }

  const t0 = Date.now();
  await Promise.all(Array.from({ length: Math.min(jobs, selected.length || 1) }, () => worker()));
  const elapsedSec = ((Date.now() - t0) / 1000).toFixed(1);

  const pad = (s, n) => String(s ?? '').padEnd(n);
  const tally = (v) => results.filter((r) => r.verdict === v).length;
  const groups = [...new Set(results.map((r) => r.group))];

  console.log('');
  for (const g of groups) {
    const rows = results.filter((r) => r.group === g);
    console.log(`  ── ${g} (${rows.length})`);
    for (const r of rows) {
      const detail = r.verdict === 'MATCH' ? r.vmSummary : (r.diffs.join('; ') || r.aotStderr);
      console.log('  ' + pad(r.id, 12) + pad(r.verdict, 12) + pad(r.note, 40) + detail);
    }
  }
  console.log('');
  console.log(`  AOT vs VM 合计 ${results.length}（耗时 ${elapsedSec}s, profile=${profile}, jobs=${jobs}）：MATCH ${tally('MATCH')} / DIFF ${tally('DIFF')} / AOT_ERR ${tally('AOT_ERR')} / VM_ERR ${tally('VM_ERR')} / SKIP_REJECT ${tally('SKIP_REJECT')}`);

  const summary = {
    total: results.length,
    match: tally('MATCH'),
    diff: tally('DIFF'),
    aotErr: tally('AOT_ERR'),
    vmErr: tally('VM_ERR'),
    skipReject: tally('SKIP_REJECT'),
    elapsedSec: Number(elapsedSec),
    profile,
  };

  if (resultsDir) {
    const suffix = onlyId ? `-${onlyId}` : (onlyGroup ? `-${onlyGroup}` : (runAll ? '-all' : ''));
    writeFileSync(join(resultsDir, `aot-diff${suffix}.json`), JSON.stringify({
      generatedAt: new Date().toISOString(),
      target: target.label,
      summary,
      results,
    }, null, 2));

    const md = [
      '# AOT vs VM 语义差分测试结果（自动生成）',
      '',
      `- 生成时间：${new Date().toISOString()}`,
      `- 目标：\`${target.label}\``,
      `- Profile：\`${profile}\`，耗时 ${elapsedSec}s`,
      '',
      `**MATCH ${summary.match} / DIFF ${summary.diff} / AOT_ERR ${summary.aotErr} / VM_ERR ${summary.vmErr} / SKIP_REJECT ${summary.skipReject}**（共 ${summary.total} 条）`,
      '',
      '| ID | 组 | 判定 | 说明 | 详情 |',
      '| --- | --- | --- | --- | --- |',
    ];
    for (const r of results) {
      const detail = r.verdict === 'MATCH' ? r.vmSummary : (r.diffs.join('; ') || r.aotStderr);
      md.push(`| ${r.id} | ${r.group} | ${r.verdict} | ${r.note.replace(/\|/g, '\\|')} | \`${detail.replace(/\|/g, '\\|')}\` |`);
    }
    writeFileSync(join(resultsDir, `aot-diff${suffix}.md`), md.join('\n'));
  }

  if (summary.diff + summary.aotErr + summary.vmErr > 0) process.exitCode = 1;
} finally {
  cleanupWorkDir(work);
}
