// SPDX-License-Identifier: MIT
// Production CLI Handlers for `tsfgc init` (Project Scaffolder) and `tsfgc trace` (Perfetto / Chrome Tracing).
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, statSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  analyzeQueryConflictGraph,
  compileComponentSchemas,
  extractEcsFromTsSource,
} from '../../compiler/ecs-query-compiler.mjs';
import {
  buildTimingsMs,
  collectTsModuleGraphFromDisk,
  compileTsSourceToR05Bytecode,
  ensureR05VmBinary,
  parseStdoutWithJsonResult,
  runCoreIrUnified,
  validateAndNormalizeCliArgs,
} from '../../compiler/ts-driver.mjs';
import { compileTsToWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { REPO_ROOT, resolveSdkRoot, resolveTempDir } from '../../compiler/tsfg-paths.mjs';

export const INIT_TEMPLATES = Object.freeze(['minimal', 'ecs-game', 'c-host']);

function toPosixPath(p) {
  return String(p).replace(/\\/g, '/');
}

function sanitizeProjectName(dirPath) {
  const raw = path.basename(path.resolve(dirPath)).toLowerCase().replace(/[^a-z0-9_]+/g, '_').replace(/^_+|_+$/g, '');
  if (!raw) return 'tsfg_app';
  return /^[a-z]/.test(raw) ? raw : `app_${raw}`;
}

function resolvePreludeDtsPath() {
  const sdkRoot = resolveSdkRoot();
  const candidates = [
    path.join(sdkRoot, 'stdlib', 'tsfg-prelude.d.ts'),
    path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts'),
  ];
  for (const c of candidates) {
    if (existsSync(c)) return toPosixPath(path.resolve(c));
  }
  return toPosixPath(candidates[0]);
}

function resolveTsfgcLaunchPath() {
  const sdkRoot = resolveSdkRoot();
  const cmdPath = path.join(sdkRoot, 'bin', 'tsfgc.cmd');
  if (existsSync(cmdPath)) return toPosixPath(path.resolve(cmdPath));
  return 'tsfgc';
}

function buildTsconfigJson(preludePath) {
  return JSON.stringify(
    {
      compilerOptions: {
        target: 'ES2022',
        module: 'ESNext',
        moduleResolution: 'Bundler',
        strict: true,
        noEmit: true,
        skipLibCheck: true,
      },
      files: [preludePath],
      include: ['src/**/*.ts'],
    },
    null,
    2,
  ) + '\n';
}

function buildVsCodeLaunchJson(projectName) {
  return JSON.stringify(
    {
      version: '0.2.0',
      configurations: [
        {
          name: `tsfg: Debug ${projectName} (VM)`,
          type: 'tsfg',
          request: 'launch',
          program: '${workspaceFolder}/src/main.ts',
          entry: 'main',
          args: [],
          stopOnEntry: true,
        },
      ],
    },
    null,
    2,
  ) + '\n';
}

function buildVsCodeTasksJson(template, projectName) {
  const tsfgcCmd = resolveTsfgcLaunchPath();
  /** @type {any[]} */
  const tasks = [
    {
      label: 'tsfg: build',
      type: 'shell',
      command: tsfgcCmd,
      args: ['build', '.', '--timings'],
      group: { kind: 'build', isDefault: true },
      problemMatcher: [],
    },
    {
      label: 'tsfg: run',
      type: 'shell',
      command: tsfgcCmd,
      args: ['run', 'src/main.ts', '--entry', 'main'],
      problemMatcher: [],
    },
    {
      label: 'tsfg: aot',
      type: 'shell',
      command: tsfgcCmd,
      args: ['aot', 'src/main.ts', '--entry', 'main', '--mode', 'exe', '--profile', 'release', '--run'],
      problemMatcher: [],
    },
    {
      label: 'tsfg: trace',
      type: 'shell',
      command: tsfgcCmd,
      args: ['trace', 'src/main.ts', '--tier', 'vm', '--out', `dist/${projectName}.trace.json`],
      problemMatcher: [],
    },
  ];
  if (template === 'c-host') {
    tasks.push({
      label: 'tsfg: build c-host',
      type: 'shell',
      command: 'clang-cl',
      args: ['/O2', '/MT', 'host/main.c', `/Fe:dist/${projectName}_host.exe`],
      dependsOn: ['tsfg: build'],
      problemMatcher: [],
    });
  }
  return JSON.stringify({ version: '2.0.0', tasks }, null, 2) + '\n';
}

function buildTemplateFiles(template, projectName, preludePath) {
  /** @type {Record<string, string>} */
  const files = {
    'tsconfig.json': buildTsconfigJson(preludePath),
    '.vscode/launch.json': buildVsCodeLaunchJson(projectName),
    '.vscode/tasks.json': buildVsCodeTasksJson(template, projectName),
  };

  if (template === 'minimal') {
    files['tsfg.project.json'] = JSON.stringify(
      {
        name: projectName,
        version: '0.1.0',
        entries: ['src/main.ts'],
        entryFile: 'src/main.ts',
        entryFunction: 'main',
        reflection: 'full',
        effectPolicies: [
          { entry: 'compute', forbid: ['heap_alloc', 'gc_touch', 'host_io'] },
        ],
      },
      null,
      2,
    ) + '\n';
    files['src/main.ts'] = [
      '// SPDX-License-Identifier: MIT',
      '@no_alloc',
      '@no_gc',
      '@no_host_io',
      'export function compute(n: i32): i32 {',
      '  let acc: i32 = 0;',
      '  for (let i: i32 = 1; i <= n; i++) {',
      '    acc = acc + i;',
      '  }',
      '  return acc;',
      '}',
      '',
      'export function main(): i32 {',
      '  return compute(10);',
      '}',
      '',
    ].join('\n');
    return files;
  }

  if (template === 'ecs-game') {
    files['tsfg.project.json'] = JSON.stringify(
      {
        name: projectName,
        version: '0.1.0',
        entries: ['src/components.ts', 'src/main.ts'],
        entryFile: 'src/main.ts',
        entryFunction: 'main',
        reflection: 'full',
        effectPolicies: [
          { entry: 'integrateSoa', forbid: ['heap_alloc', 'gc_touch', 'host_io'] },
        ],
      },
      null,
      2,
    ) + '\n';
    files['src/components.ts'] = [
      '// SPDX-License-Identifier: MIT',
      '@component',
      'export class Position {',
      '  x: f32 = 0.0;',
      '  y: f32 = 0.0;',
      '}',
      '',
      '@component',
      'export class Velocity {',
      '  vx: f32 = 1.0;',
      '  vy: f32 = 0.5;',
      '}',
      '',
      '@no_alloc',
      '@no_gc',
      '@no_host_io',
      'export function integrateStep(px: f32, vx: f32, dt: f32): f32 {',
      '  return px + vx * dt;',
      '}',
      '',
    ].join('\n');
    files['src/main.ts'] = [
      '// SPDX-License-Identifier: MIT',
      "import { Position, Velocity, integrateStep } from './components';",
      '',
      '@system',
      'export function integrate(q: Query<[Write<Position>, Read<Velocity>]>, dt: f32): void {',
      '  for (const [pos, vel] of q) {',
      '    pos.x = integrateStep(pos.x, vel.vx, dt);',
      '    pos.y = integrateStep(pos.y, vel.vy, dt);',
      '  }',
      '}',
      '',
      'function makeSimBuffer(count: i32): f32[] {',
      '  const buf: f32[] = [];',
      '  for (let i: i32 = 0; i < count; i++) {',
      '    buf.push(toF32(i));',
      '  }',
      '  for (let i: i32 = 0; i < count; i++) {',
      '    buf.push(2.0);',
      '  }',
      '  return buf;',
      '}',
      '',
      'const SIM_SOA: f32[] = makeSimBuffer(32);',
      '',
      '@no_alloc',
      '@no_gc',
      '@no_host_io',
      'export function integrateSoa(soa: Span<f32>, count: u32, dt: f32): i32 {',
      '  let acc: f32 = 0.0;',
      '  for (let i: u32 = 0; i < count; i++) {',
      '    const nextX: f32 = integrateStep(soa[i], soa[count + i], dt);',
      '    soa[i] = nextX;',
      '    acc = acc + nextX;',
      '  }',
      '  return toI32(acc);',
      '}',
      '',
      'export function main(): i32 {',
      '  const view: Span<f32> = mutSpan(SIM_SOA, 0, 64);',
      '  return integrateSoa(view, 32, 0.5);',
      '}',
      '',
    ].join('\n');
    files['tweaks/live.tweak.json'] = JSON.stringify(
      {
        components: {
          Velocity: {
            vx: 2.0,
            vy: -0.5,
          },
        },
      },
      null,
      2,
    ) + '\n';
    return files;
  }

  // template === 'c-host'
  files['tsfg.project.json'] = JSON.stringify(
    {
      name: projectName,
      version: '0.1.0',
      entries: ['src/main.ts'],
      entryFile: 'src/main.ts',
      entryFunction: 'main',
      reflection: 'full',
      abiFunctions: [
        {
          name: 'step_frame',
          params: [
            { name: 'dt_ms', type: 'i32' },
            { name: 'flags', type: 'i32' },
          ],
          returnType: 'i32',
        },
      ],
    },
    null,
    2,
  ) + '\n';
  files['src/main.ts'] = [
    '// SPDX-License-Identifier: MIT',
    '@value',
    '@abi',
    'export class FrameConfig {',
    '  dtMs: i32 = 16;',
    '  flags: i32 = 10;',
    '}',
    '',
    '@no_alloc',
    '@no_gc',
    '@no_host_io',
    'export function step_frame(dt_ms: i32, flags: i32): i32 {',
    '  return dt_ms * 2 + flags;',
    '}',
    '',
    'export function main(): i32 {',
    '  return step_frame(16, 10);',
    '}',
    '',
  ].join('\n');
  files['host/main.c'] = [
    '/* SPDX-License-Identifier: MIT */',
    '#include <stdio.h>',
    '#include <stdlib.h>',
    '#include "tsfg_runtime.h"',
    '',
    'int main(int argc, char **argv) {',
    '  uint32_t abi = tsfg_runtime_abi_version();',
    '  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 1024u * 1024u, 1u);',
    '  if (!eng) {',
    '    fprintf(stderr, "tsfg_engine_create failed\\n");',
    '    return 1;',
    '  }',
    '  tsfg_rt_reset_call(eng, 100000u, 64u);',
    '  uint64_t fuel = tsfg_rt_get_fuel(eng);',
    '  int32_t eval_result = 0;',
    '  int has_eval = 0;',
    '  if (argc >= 2 && argv[1] && argv[1][0] != \'\\0\') {',
    '    FILE *fp = fopen(argv[1], "rb");',
    '    if (fp) {',
    '      fseek(fp, 0, SEEK_END);',
    '      long sz = ftell(fp);',
    '      fseek(fp, 0, SEEK_SET);',
    '      if (sz > 0) {',
    '        uint8_t *buf = (uint8_t *)malloc((size_t)sz);',
    '        if (buf) {',
    '          size_t n = fread(buf, 1, (size_t)sz, fp);',
    '          if (n == (size_t)sz) {',
    '            uint32_t fn_idx = (argc >= 3) ? (uint32_t)strtoul(argv[2], NULL, 10) : 0u;',
    '            int32_t rc = tsfg_engine_eval_i32(eng, buf, n, fn_idx, 16, 10, &eval_result);',
    '            if (rc == 0) has_eval = 1;',
    '          }',
    '          free(buf);',
    '        }',
    '      }',
    '      fclose(fp);',
    '    }',
    '  }',
    '  tsfg_engine_destroy(eng);',
    '  printf("{\\"status\\":\\"ok\\",\\"project\\":\\"' + projectName + '\\",\\"abiVersion\\":%u,\\"fuel\\":%llu,\\"evaluated\\":%s,\\"result\\":%d}\\n",',
    '    abi, (unsigned long long)fuel, has_eval ? "true" : "false", eval_result);',
    '  return 0;',
    '}',
    '',
  ].join('\n');
  return files;
}

/**
 * Scaffold a ready-to-build `tsfg` project directory (`minimal` | `ecs-game` | `c-host`).
 * Rejects non-empty directories unless `force === true` with a deterministic structured diagnostic.
 * @param {{ targetDir: string, template?: string, force?: boolean }} opts
 */
export async function runInitCommand(opts) {
  const template = opts.template ?? 'minimal';
  if (!INIT_TEMPLATES.includes(template)) {
    throw Object.assign(
      new TypeError(`r12-init-invalid-template: unsupported template '${template}' (expected ${INIT_TEMPLATES.join('|')})`),
      { status: 'reject', code: 'r12-init-invalid-template' },
    );
  }
  const absDir = path.resolve(opts.targetDir);
  if (existsSync(absDir)) {
    const st = statSync(absDir);
    if (!st.isDirectory()) {
      throw Object.assign(
        new TypeError(`r12-init-target-not-dir: target path '${opts.targetDir}' exists and is not a directory`),
        { status: 'reject', code: 'r12-init-target-not-dir' },
      );
    }
    const existing = readdirSync(absDir);
    if (existing.length > 0 && !opts.force) {
      throw Object.assign(
        new TypeError(`r12-init-dir-not-empty: target directory '${opts.targetDir}' is not empty (pass --force to overwrite)`),
        { status: 'reject', code: 'r12-init-dir-not-empty' },
      );
    }
  }

  const projectName = sanitizeProjectName(absDir);
  const preludePath = resolvePreludeDtsPath();
  const files = buildTemplateFiles(template, projectName, preludePath);

  await mkdir(absDir, { recursive: true });
  const written = [];
  for (const [relPath, content] of Object.entries(files)) {
    const fullPath = path.join(absDir, ...relPath.split('/'));
    await mkdir(path.dirname(fullPath), { recursive: true });
    await writeFile(fullPath, content, 'utf8');
    written.push(relPath);
  }
  written.sort();

  return {
    status: 'ok',
    template,
    projectName,
    targetDir: absDir,
    preludePath,
    files: written,
  };
}

function nsToUsInt(ns) {
  const n = Number(ns ?? 0n);
  if (!Number.isFinite(n) || n <= 0) return 0;
  return Math.max(0, Math.round(n / 1000));
}

function appendCompileStageEvents(traceEvents, stageTimingsNs, tier) {
  let cursorUs = 0;
  const stages = [
    ['compile.frontend_snapshot', stageTimingsNs?.frontendSnapshotNs ?? 0n],
    ['compile.hir_core_ir', stageTimingsNs?.hirCoreIrNs ?? 0n],
    ['compile.bytecode_emit', stageTimingsNs?.bytecodeEmitNs ?? 0n],
    ['compile.mlir_llvm_codegen', stageTimingsNs?.mlirLlvmCodegenNs ?? 0n],
    ['compile.lld_link', stageTimingsNs?.lldLinkNs ?? 0n],
  ];
  for (const [name, durNs] of stages) {
    const durUs = nsToUsInt(durNs);
    traceEvents.push({
      name,
      cat: 'compile',
      ph: 'X',
      ts: cursorUs,
      dur: durUs,
      pid: 1,
      tid: 1,
      args: { tier, stageMs: Math.round((Number(durNs) / 1e6) * 1000) / 1000 },
    });
    cursorUs += Math.max(durUs, 1);
  }
  return cursorUs;
}

function appendEcsAndGpuEvents(traceEvents, cursorUs, combinedSource, hirProgram, includeGpu) {
  let ts = cursorUs;
  const ecsStart = process.hrtime.bigint();
  const extracted = extractEcsFromTsSource(combinedSource);
  let componentCount = 0;
  let waveCount = 0;
  let conflictCount = 0;
  /** @type {string[][]} */
  let waves = [];
  if (extracted.components.length > 0) {
    try {
      const schemas = compileComponentSchemas(extracted.components);
      componentCount = schemas.length;
      const graph = analyzeQueryConflictGraph(extracted.systems, schemas);
      waves = graph.waves ?? [];
      waveCount = waves.length;
      conflictCount = (graph.conflicts ?? []).length;
    } catch {
      componentCount = extracted.components.length;
    }
  }
  const ecsDurUs = Math.max(1, nsToUsInt(process.hrtime.bigint() - ecsStart));
  traceEvents.push({
    name: 'ecs.schedule_analysis',
    cat: 'ecs',
    ph: 'X',
    ts,
    dur: ecsDurUs,
    pid: 1,
    tid: 2,
    args: {
      components: componentCount,
      systems: extracted.systems.length,
      waves: waveCount,
      conflicts: conflictCount,
    },
  });
  ts += ecsDurUs;

  for (let w = 0; w < waves.length; w++) {
    const waveSystems = waves[w];
    const waveStartTs = ts;
    let maxSysDur = 1;
    for (let si = 0; si < waveSystems.length; si++) {
      const sysName = waveSystems[si];
      const sysMeta = extracted.systems.find((s) => s.name === sysName);
      const durUs = Math.max(1, Math.round(ecsDurUs / Math.max(1, waveSystems.length)));
      if (durUs > maxSysDur) maxSysDur = durUs;
      traceEvents.push({
        name: `ecs.wave_${w}.${sysName}`,
        cat: 'ecs',
        ph: 'X',
        ts: waveStartTs,
        dur: durUs,
        pid: 2,
        tid: 100 + si,
        args: {
          wave: w,
          worker: si,
          system: sysName,
          queryCount: sysMeta?.query?.length ?? 0,
        },
      });
    }
    ts += maxSysDur;
  }

  const gpuKernels = (hirProgram?.functions ?? []).filter((f) => f && f.kind === 'gpu_kernel');
  if (gpuKernels.length > 0 || includeGpu) {
    const targets = gpuKernels.length > 0 ? gpuKernels : [{ name: 'default_kernel', workgroupSize: [64, 1, 1] }];
    for (let gi = 0; gi < targets.length; gi++) {
      const k = targets[gi];
      const gStart = process.hrtime.bigint();
      let spirvBytes = 0;
      if (gpuKernels.length > 0 && hirProgram) {
        try {
          const spirv = runCoreIrUnified(Buffer.from(JSON.stringify({ status: 'ok', program: hirProgram }), 'utf8'), [
            '--emit=spirv',
            `--kernel=${k.name}`,
          ]);
          spirvBytes = spirv.length;
        } catch {
          spirvBytes = 0;
        }
      }
      const gDurUs = Math.max(1, nsToUsInt(process.hrtime.bigint() - gStart));
      traceEvents.push({
        name: `gpu.kernel.${k.name}`,
        cat: 'gpu',
        ph: 'X',
        ts,
        dur: gDurUs,
        pid: 3,
        tid: 1 + gi,
        args: {
          kernel: k.name,
          spirvBytes,
          workgroupSize: k.workgroupSize ?? [64, 1, 1],
        },
      });
      ts += gDurUs;
    }
  }

  return ts;
}

/**
 * Execute `tsfgc trace <entry.ts> [--tier vm|aot] [--entry <fn>] [--args a,b] [--fuel N] --out <trace.json>`.
 * Combines 5-stage compiler timings, ECS/GPU spans, and `runtime/tsfg-profiler.zig` VM/AOT/GC spans
 * into Perfetto / Chrome Trace Event Format WITHOUT affecting compiled `.tbc` / `.tmeta` / `.tpkg` bytes.
 * @param {{ tsFile: string, tier?: string, entry?: string, args?: string[], fuel?: number, outPath: string, includeGpu?: boolean }} opts
 */
export async function runTraceCommand(opts) {
  const tier = opts.tier ?? 'vm';
  if (tier !== 'vm' && tier !== 'aot') {
    throw new TypeError(`tsfgc trace usage: invalid --tier '${tier}' (expected 'vm' or 'aot')`);
  }
  const absInput = path.resolve(opts.tsFile);
  if (!existsSync(absInput)) {
    throw new TypeError(`r01-d-input: file not found '${opts.tsFile}'`);
  }
  if (!opts.outPath) {
    throw new TypeError('tsfgc trace usage: --out <trace.json> is required');
  }

  const entry = opts.entry ?? 'main';
  const fuel = opts.fuel ?? 100_000;
  const rawArgs = opts.args ?? [];
  const sourceText = await readFile(absInput, 'utf8');

  let combinedSource = sourceText;
  try {
    const graph = collectTsModuleGraphFromDisk(absInput, path.dirname(absInput));
    if (graph.files.length > 0) {
      combinedSource = graph.files.map((f) => f.content).join('\n');
    }
  } catch {
    combinedSource = sourceText;
  }

  /** @type {any[]} */
  const traceEvents = [];
  let compiled = null;
  let execResult = null;
  let timingsMs = buildTimingsMs({});
  let stageTimingsNs = {};
  let aotWorkDir = null;

  try {
    if (tier === 'vm') {
      compiled = compileTsSourceToR05Bytecode(sourceText, {
        filePath: absInput,
        resolveImports: true,
        entries: [entry],
      });
      stageTimingsNs = compiled.stageTimingsNs ?? {};
      timingsMs = compiled.timingsMs ?? buildTimingsMs(stageTimingsNs);

      let cursorUs = appendCompileStageEvents(traceEvents, stageTimingsNs, tier);
      cursorUs = appendEcsAndGpuEvents(traceEvents, cursorUs, combinedSource, compiled.hir, Boolean(opts.includeGpu));

      const fnIdx = compiled.exportsByName.get(entry);
      if (fnIdx === undefined) {
        throw new TypeError(`r05-driver-entry: exported function '${entry}' not found`);
      }
      const exportMeta = compiled.tmeta?.exports?.[entry];
      const normalizedArgs = validateAndNormalizeCliArgs(rawArgs, exportMeta?.paramTypes, entry);

      const vmExe = await ensureR05VmBinary();
      const vmArgs = ['--run', String(fnIdx), '--profile-trace', '--fuel', String(fuel)];
      if (compiled.initFnIndices && compiled.initFnIndices.length > 0) {
        const filteredInits = compiled.initFnIndices.filter((i) => i !== fnIdx);
        if (filteredInits.length > 0) vmArgs.push('--init-fns', filteredInits.join(','));
      } else if (compiled.initFnIndex !== null && compiled.initFnIndex !== fnIdx) {
        vmArgs.push('--init-fn', String(compiled.initFnIndex));
      }
      if (normalizedArgs.length > 0) vmArgs.push('--args', normalizedArgs.join(','));

      const execStartNs = process.hrtime.bigint();
      const run = spawnSync(vmExe, vmArgs, {
        input: compiled.bytes,
        windowsHide: true,
        maxBuffer: 16 * 1024 * 1024,
      });
      const execWallUs = Math.max(1, nsToUsInt(process.hrtime.bigint() - execStartNs));
      if (run.status !== 0) {
        throw new Error(`r05-vm-exec-error (exit ${run.status}): ${run.stderr.toString('utf8').trim()}`);
      }
      const parsedVm = parseStdoutWithJsonResult(run.stdout.toString('utf8'));
      execResult = parsedVm.result;

      const rtEvents = Array.isArray(execResult?.trace?.traceEvents) ? execResult.trace.traceEvents : [];
      let sawGcEvent = false;
      let maxRtEndUs = cursorUs;
      for (const ev of rtEvents) {
        const rawCat = String(ev.cat ?? 'exec');
        const mappedCat = rawCat === 'vm' ? 'exec' : rawCat;
        if (mappedCat === 'gc') sawGcEvent = true;
        const evTs = cursorUs + Math.max(0, Math.round(Number(ev.ts ?? 0)));
        const evDur = Math.max(0, Math.round(Number(ev.dur ?? 0)));
        if (evTs + evDur > maxRtEndUs) maxRtEndUs = evTs + evDur;
        traceEvents.push({
          name: String(ev.name ?? 'runtime_span'),
          cat: mappedCat,
          ph: 'X',
          ts: evTs,
          dur: evDur,
          pid: Number.isInteger(ev.pid) && ev.pid > 0 ? ev.pid : 2,
          tid: Number.isInteger(ev.tid) && ev.tid > 0 ? ev.tid : 1,
          args: {
            ...(ev.args && typeof ev.args === 'object' ? ev.args : {}),
            tier: 'vm',
            runtimeCategory: rawCat,
          },
        });
      }

      traceEvents.push({
        name: `exec.vm.${entry}`,
        cat: 'exec',
        ph: 'X',
        ts: cursorUs,
        dur: execWallUs,
        pid: 2,
        tid: 1,
        args: {
          tier: 'vm',
          entry,
          status: execResult?.status ?? 'unknown',
          fuelConsumed: Number(execResult?.fuelConsumed ?? 0),
          instructions: Number(execResult?.instructions ?? 0),
          fusedSuperinstructions: Number(execResult?.fusedSuperinstructions ?? 0),
        },
      });
      cursorUs = Math.max(maxRtEndUs, cursorUs + execWallUs);

      if (!sawGcEvent) {
        traceEvents.push({
          name: 'gc.cycle_summary',
          cat: 'gc',
          ph: 'X',
          ts: cursorUs,
          dur: 1,
          pid: 2,
          tid: 2,
          args: {
            tier: 'vm',
            allocCount: Number(execResult?.gcAllocCount ?? 0),
            minorCollections: Number(execResult?.gcMinorCollections ?? 0),
            majorCollections: Number(execResult?.gcMajorCollections ?? 0),
            liveBytes: Number(execResult?.gcLiveBytes ?? 0),
          },
        });
      }
    } else {
      aotWorkDir = path.join(resolveTempDir('tsfg-trace-aot'), `run_${process.pid}_${Date.now()}`);
      await mkdir(aotWorkDir, { recursive: true });
      const aotArtifact = await compileTsToWindowsAot(absInput, {
        isFile: true,
        entry,
        entries: [entry],
        mode: 'exe',
        profile: 'release',
        emitPdb: false,
        outDir: aotWorkDir,
      });
      compiled = aotArtifact.compiled;
      stageTimingsNs = aotArtifact.stageTimingsNs ?? {};
      timingsMs = aotArtifact.timingsMs ?? buildTimingsMs(stageTimingsNs);

      let cursorUs = appendCompileStageEvents(traceEvents, stageTimingsNs, tier);
      cursorUs = appendEcsAndGpuEvents(traceEvents, cursorUs, combinedSource, compiled?.hir, Boolean(opts.includeGpu));

      const exportMeta = aotArtifact.aotMeta?.exports?.[entry] ?? compiled?.tmeta?.exports?.[entry];
      const normalizedArgs = validateAndNormalizeCliArgs(rawArgs, exportMeta?.paramTypes, entry);
      const aotArgs = ['--entry', entry, '--fuel', String(fuel), '--bench-iters', '1', '--bench-warmup', '0'];
      if (normalizedArgs.length > 0) aotArgs.push('--args', normalizedArgs.join(','));

      const execStartNs = process.hrtime.bigint();
      const run = spawnSync(aotArtifact.exePath, aotArgs, {
        windowsHide: true,
        maxBuffer: 16 * 1024 * 1024,
      });
      const wallNs = process.hrtime.bigint() - execStartNs;
      const parsedAot = parseStdoutWithJsonResult(run.stdout.toString('utf8'));
      execResult = parsedAot.result;
      const qpcUs = typeof execResult?.elapsedNs === 'number' && execResult.elapsedNs > 0
        ? Math.max(1, Math.round(execResult.elapsedNs / 1000))
        : Math.max(1, nsToUsInt(wallNs));

      traceEvents.push({
        name: `exec.aot.${entry}`,
        cat: 'exec',
        ph: 'X',
        ts: cursorUs,
        dur: qpcUs,
        pid: 2,
        tid: 1,
        args: {
          tier: 'aot',
          entry,
          status: execResult?.status ?? 'unknown',
          fuelConsumed: Number(execResult?.fuelConsumed ?? 0),
          qpcElapsedNs: Number(execResult?.elapsedNs ?? Number(wallNs)),
        },
      });
      cursorUs += qpcUs;

      traceEvents.push({
        name: 'gc.aot_heap_summary',
        cat: 'gc',
        ph: 'X',
        ts: cursorUs,
        dur: 1,
        pid: 2,
        tid: 2,
        args: {
          tier: 'aot',
          mode: 'generational_gc',
          safepoints: 'enabled',
        },
      });
    }

    const artifactSha256 = compiled?.bytes
      ? `sha256:${createHash('sha256').update(compiled.bytes).digest('hex')}`
      : null;
    const categories = [...new Set(traceEvents.map((e) => e.cat))].sort();
    const absOut = path.resolve(opts.outPath);
    await mkdir(path.dirname(absOut), { recursive: true });
    const traceDoc = {
      displayTimeUnit: 'ms',
      metadata: {
        producer: 'tsfgc trace',
        tier,
        entry,
        artifactSha256,
        timingsMs,
      },
      traceEvents,
    };
    await writeFile(absOut, JSON.stringify(traceDoc, null, 2) + '\n', 'utf8');

    const { trace: _omitTrace, ...cleanExec } = execResult ?? {};
    const ok = execResult?.status === 'ok';
    return {
      summary: {
        status: ok ? 'ok' : (execResult?.status ?? 'error'),
        tier,
        entry,
        outPath: absOut,
        artifactSha256,
        eventCount: traceEvents.length,
        categories,
        timingsMs,
        execResult: cleanExec,
      },
      exitCode: ok ? 0 : 2,
    };
  } finally {
    if (aotWorkDir) {
      await rm(aotWorkDir, { recursive: true, force: true }).catch(() => {});
    }
  }
}
