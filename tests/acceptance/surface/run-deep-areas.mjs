#!/usr/bin/env node
// 第 10 轮深度未覆盖区域黑盒测试执行器：
//   --area ecs          ECS 工程模式（@component / @system / Query / .tmeta / 非法效果与借用）
//   --area gpu          GPU 计算（@gpu_kernel / Buffer / InvocationId / 非法效果 / Lavapipe）
//   --area modules      深模块（多跳 re-export、default+namespace、循环依赖、删源码后的 .tpkg 泛型消费）
//   --area span         Span / 借用安全（逃逸、借用期间变异、只读写入、嵌套借用）
//   --area gc           运行期 GC 压力测试（VM 与 AOT 下高频分配字符串/数组/对象/闭包/Map/Set）
//   --area tooling      tsfgc inspect / tsfg-lsp / tsfg-dap / tsfg-runtime.exe
//   --area cabi         tsfg_runtime.h vs tsfg_runtime.dll 导出表校验 + 静态/动态 C 宿主编译执行
//   --area stdlib-gaps  可实现标准 TS/JS 能力探测（Array/String/Number/Math/Map/Set/语法缺口）
//
// 结果写入 examples/results/deep-areas.json 与 deep-areas.md。

import { spawnSync, spawn } from 'node:child_process';
import { readFileSync, writeFileSync, mkdirSync, rmSync, existsSync, copyFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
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
} from '../resolve-target.mjs';
import { runJaiArea } from './area-jai.mjs';
import { runEvolutionArea } from './area-evolution.mjs';

const selfScript = fileURLToPath(import.meta.url);
const argv = process.argv.slice(2);
const onlyArea = argOf(argv, '--area');
const jobs = resolveJobs(argv, 8);
const target = resolveAcceptanceTarget(argv);
const resultsDir = resolveResultsDir(argv);
const work = createWorkDir('deep-areas', argv);
const tsfgc = target.tsfgc;
const runtimeExe = target.runtimeExe;
const nodeExe = process.execPath;
const workRoot = join(work.dir, 'deep-areas');

mkdirSync(workRoot, { recursive: true });

function makeWorkDir(name) {
  const dir = join(workRoot, name);
  const tmp = join(dir, '_tmp');
  mkdirSync(tmp, { recursive: true });
  return { dir, tmp };
}

function writeFiles(baseDir, files) {
  for (const [rel, content] of Object.entries(files)) {
    const full = join(baseDir, rel);
    mkdirSync(dirname(full), { recursive: true });
    writeFileSync(full, content, 'utf8');
  }
}

function parseJsonTail(stdout) {
  const trimmed = stdout.trim();
  if (!trimmed) return null;
  if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
    try { return JSON.parse(trimmed); } catch { /* fall through to line scan */ }
  }
  const lines = trimmed.split(/\r?\n/);
  for (let i = lines.length - 1; i >= 0; i--) {
    const s = lines[i].trim();
    if (s.startsWith('{') && s.endsWith('}')) {
      try { return JSON.parse(s); } catch { /* continue */ }
    }
  }
  return null;
}

function extractCodes(text) {
  return [...new Set([...text.matchAll(/(?:r\d\d-[a-z0-9-]+|TS\d{4})/g)].map((m) => m[0]))];
}

function runTsfgc(args, tmpDir, extraEnv = {}, cwd = workRoot, timeout = 90_000) {
  const r = spawnSync(target.cliExe, target.cliArgs(args), {
    cwd,
    encoding: 'utf8',
    timeout,
    windowsHide: true,
    env: target.childEnv(tmpDir, extraEnv),
  });
  const stdout = r.stdout ?? '';
  const stderr = r.stderr ?? '';
  return {
    exitCode: r.status,
    stdout,
    stderr: stderr.trim(),
    json: parseJsonTail(stdout),
    codes: extractCodes(stderr + '\n' + stdout),
    timedOut: r.error?.code === 'ETIMEDOUT',
  };
}

function runBin(exe, args, env = {}, cwd = workRoot, timeout = 60_000) {
  const baseEnv = target.isPackagedSdk
    ? { ...process.env, TSFG_SDK_ROOT: target.sdkRoot, ...env }
    : { ...process.env, ...env };
  const r = spawnSync(exe, args, {
    cwd,
    encoding: 'utf8',
    timeout,
    windowsHide: true,
    env: baseEnv,
  });
  return {
    exitCode: r.status,
    stdout: r.stdout ?? '',
    stderr: (r.stderr ?? '').trim(),
    json: parseJsonTail(r.stdout ?? ''),
    timedOut: r.error?.code === 'ETIMEDOUT',
  };
}

const results = [];
function record(area, id, title, verdict, detail, extra = {}) {
  results.push({ area, id, title, verdict, detail, ...extra });
}

function runTsProbe(area, id, title, code, opts = {}) {
  const { dir, tmp } = makeWorkDir(`${area}_${id}`);
  if (opts.files) writeFiles(dir, opts.files);
  const entryFile = join(dir, opts.entryFile ?? 'main.ts');
  writeFileSync(entryFile, code, 'utf8');
  const args = ['run', entryFile, '--entry', opts.entry ?? 'main'];
  if (opts.args?.length) args.push('--args', opts.args.join(','));
  if (opts.fuel !== undefined) args.push('--fuel', String(opts.fuel));
  const r = runTsfgc(args, tmp, opts.env ?? {});
  let aot = null;
  if (opts.checkAot && r.json) {
    const exePath = join(dir, `${id}.exe`);
    const aotArgs = ['aot', entryFile, '--entry', opts.entry ?? 'main', '--mode', 'exe', '--profile', 'release', '--out', exePath, '--run'];
    if (opts.args?.length) aotArgs.push('--args', opts.args.join(','));
    aot = runTsfgc(aotArgs, join(dir, '_tmp_aot'), opts.env ?? {});
  }
  const verdict = opts.check ? opts.check(r, aot) : (() => {
    if (r.timedOut || (r.exitCode !== 0 && r.exitCode !== 2)) return { verdict: 'BUG', detail: `exit=${r.exitCode} ${r.stderr}` };
    if (r.json?.status === 'ok') return { verdict: 'ACCEPTED', detail: `ok ${JSON.stringify(r.json)}` };
    if (r.json?.status) return { verdict: 'ACCEPTED', detail: `${r.json.status} ${r.json.code ?? ''}` };
    return { verdict: 'REJECTED', detail: `codes=[${r.codes.join(',')}] ${r.stderr.split(/\r?\n/)[0]}` };
  })();
  record(area, id, title, verdict.verdict, verdict.detail, {
    exitCode: r.exitCode,
    codes: r.codes,
    json: r.json,
    stderr: r.stderr.split(/\r?\n/).slice(0, 2).join(' | '),
    aotJson: aot?.json ?? undefined,
  });
}

// =========================================================================
// AREA 1: ECS 工程模式（@component / @system / Query / .tmeta）
// =========================================================================
function runEcsArea() {
  const area = 'ecs';

  // ecs-01: 合法 @component + @system(Query<[Read<Vel>, Write<Pos>]>) 工程构建与 .tmeta 检查
  {
    const { dir, tmp } = makeWorkDir('ecs_01');
    const dist = join(dir, 'dist');
    writeFiles(dir, {
      'tsfg.project.json': JSON.stringify({
        name: 'ecs_demo',
        version: '0.1.0',
        entries: ['src/world.ts'],
        entryFile: 'src/world.ts',
        entryFunction: 'main',
      }, null, 2),
      'src/world.ts': [
        '@component',
        'export class Position { x: f32 = 0; y: f32 = 0; }',
        '@component',
        'export class Velocity { dx: f32 = 1; dy: f32 = 2; }',
        '@system',
        'export function move(q: Query<[Read<Velocity>, Write<Position>]>): void {',
        '  for (const [vel, pos] of q) {',
        '    pos.x = pos.x + vel.dx;',
        '    pos.y = pos.y + vel.dy;',
        '  }',
        '}',
        'export function main(): i32 {',
        '  const p: Position = new Position();',
        '  const v: Velocity = new Velocity();',
        '  return toI32(p.x + v.dx + v.dy);',
        '}',
      ].join('\n'),
    });
    const b = runTsfgc(['build', dir, '--out', dist], tmp);
    if (b.exitCode !== 0) {
      record(area, 'ecs-01', 'ECS 合法工程 build 与 .tmeta 提取', 'GAP', `build exit=${b.exitCode} codes=[${b.codes}] ${b.stderr.split(/\r?\n/)[0]}`);
    } else {
      const tmetaPath = join(dist, 'ecs_demo.tmeta');
      const insp = runTsfgc(['inspect', tmetaPath], tmp);
      const tmetaRaw = existsSync(tmetaPath) ? JSON.parse(readFileSync(tmetaPath, 'utf8')) : null;
      const payload = tmetaRaw?.payload ? JSON.parse(tmetaRaw.payload) : null;
      const compCount = payload?.components?.length ?? 0;
      const queryCount = payload?.queries?.length ?? 0;
      const ok = compCount >= 2 && queryCount >= 1;
      record(area, 'ecs-01', 'ECS 合法工程 build 与 .tmeta 提取', ok ? 'PASS' : 'WRONG',
        `build=0 components=${compCount} queries=${queryCount} inspectExit=${insp.exitCode} payload=${JSON.stringify({ components: payload?.components, queries: payload?.queries })}`);
    }
  }

  // ecs-02: ECS 工程 --aot 构建
  {
    const { dir, tmp } = makeWorkDir('ecs_02');
    const dist = join(dir, 'dist');
    writeFiles(dir, {
      'tsfg.project.json': JSON.stringify({
        name: 'ecs_aot',
        version: '0.1.0',
        entries: ['src/world.ts'],
        entryFile: 'src/world.ts',
        entryFunction: 'main',
      }, null, 2),
      'src/world.ts': [
        '@component',
        'export class Hp { cur: i32 = 100; }',
        '@system',
        'export function regen(q: Query<[Write<Hp>]>): void {',
        '  for (const [hp] of q) { hp.cur = hp.cur + 1; }',
        '}',
        'export function main(): i32 { const h: Hp = new Hp(); return h.cur; }',
      ].join('\n'),
    });
    const b = runTsfgc(['build', dir, '--out', dist, '--aot', '--mode', 'exe'], tmp);
    const exePath = join(dist, 'ecs_aot.exe');
    if (b.exitCode !== 0 || !existsSync(exePath)) {
      record(area, 'ecs-02', 'ECS 工程 build --aot 生成并执行 exe', 'GAP', `exit=${b.exitCode} exeExists=${existsSync(exePath)} ${b.stderr.split(/\r?\n/)[0]}`);
    } else {
      const runRes = runBin(exePath, []);
      const ok = runRes.exitCode === 0 && runRes.json?.status === 'ok' && runRes.json?.i32 === 100;
      record(area, 'ecs-02', 'ECS 工程 build --aot 生成并执行 exe', ok ? 'PASS' : 'WRONG', `exe exit=${runRes.exitCode} json=${JSON.stringify(runRes.json)}`);
    }
  }

  // ecs-03: @system 内禁止 console.log (r10-kernel-illegal-effect)
  runTsProbe(area, 'ecs-03', '@system 内调用 console.log 应拒绝',
    '@component\nclass A { x: i32 = 1; }\n@system\nfunction s(q: Query<[Read<A>]>): void { console.log("hi"); }\nexport function main(): i32 { return 1; }',
    {
      check: (r) => r.exitCode === 2 && !r.json && r.codes.includes('r10-kernel-illegal-effect')
        ? { verdict: 'PASS', detail: `reject ${r.codes.join(',')}` }
        : { verdict: 'WRONG', detail: `exit=${r.exitCode} codes=[${r.codes}] json=${JSON.stringify(r.json)}` },
    }
  );

  // ecs-04: @system 中写入 Read<T>.x 应被拒绝 (r10-kernel-illegal-effect)
  runTsProbe(area, 'ecs-04', '@system 写入 Read<T>.x 只读字段应被拒绝',
    '@component\nclass A { x: i32 = 1; }\n@system\nfunction s(q: Query<[Read<A>]>): void { for (const [a] of q) { a.x = 9; } }\nexport function main(): i32 { return 1; }',
    {
      check: (r) => r.exitCode === 2 && !r.json && r.codes.includes('r10-kernel-illegal-effect')
        ? { verdict: 'PASS', detail: `reject [${r.codes.join(',')}]` }
        : { verdict: 'WRONG', detail: `expected r10-kernel-illegal-effect, got exit=${r.exitCode} codes=[${r.codes}] json=${JSON.stringify(r.json)}` },
    }
  );

  // ecs-05: 校验 stdlib/tsfg-prelude.d.ts 与编译器内建声明一致（Read/Write/Math/Number/console）
  {
    const prelude = readFileSync(target.preludePath, 'utf8');
    const missing = [];
    if (!/\bMath\b/.test(prelude) || !/\bclz32\b/.test(prelude) || !/\bimul\b/.test(prelude) || !/\bfround\b/.test(prelude) || !/\bsign\b/.test(prelude)) missing.push('Math(19 methods)');
    if (/\brandom\s*\(/.test(prelude)) missing.push('Math.random should NOT exist');
    if (!/\bNumber\b/.test(prelude) || !/\bisNaN\b/.test(prelude) || !/\bisFinite\b/.test(prelude) || !/\bisInteger\b/.test(prelude)) missing.push('Number');
    if (!/\bconsole\b/.test(prelude)) missing.push('console');
    for (const sym of [
      'no_alloc', 'no_gc', 'no_host_io', 'must_use', 'assertNever',
      'withScratch', 'ScratchSpan', 'Vec3f', 'Mat4f', 'ByteReader', 'ByteWriter',
      'With', 'Without', 'Changed', 'CommandBuffer', 'WorkgroupShared', 'gpuWorkgroupBarrier', 'gpuAtomicAdd',
    ]) {
      if (!new RegExp(`\\b${sym}\\b`).test(prelude)) missing.push(sym);
    }
    if (/interface\s+Read<T>\s*\{[^}]*\bvalue\b/.test(prelude) || /interface\s+Write<T>\s*\{[^}]*\bvalue\b/.test(prelude)) {
      missing.push('Read<T>/Write<T> uses stale .value wrapper instead of Readonly<T>/T');
    }
    record(area, 'ecs-05', 'stdlib/tsfg-prelude.d.ts 与编译器内建声明一致性 (Read/Write/Math/Number/console)',
      missing.length === 0 ? 'PASS' : 'WRONG',
      missing.length === 0 ? 'prelude synced OK' : `mismatches: ${missing.join('; ')}`);
  }

  // ecs-06: @system 同组件重复 Write<A> + Write<A> 别名冲突
  runTsProbe(area, 'ecs-06', '@system Query 同时 Write<A> 与 Write<A> 别名冲突',
    '@component\nclass A { x: i32 = 1; }\n@system\nfunction s(q: Query<[Write<A>, Write<A>]>): void { for (const [a1, a2] of q) { a1.x = a2.x + 1; } }\nexport function main(): i32 { return 1; }',
    {
      check: (r) => r.exitCode === 2 && !r.json && r.codes.includes('r10-query-alias-conflict')
        ? { verdict: 'PASS', detail: `reject [${r.codes.join(',')}]` }
        : { verdict: 'WRONG', detail: `expected r10-query-alias-conflict, got codes=[${r.codes}]` },
    }
  );

  // ecs-07: @system Query 同时 Read<A> 与 Write<A> 读写冲突
  runTsProbe(area, 'ecs-07', '@system Query 同时 Read<A> 与 Write<A> 读写冲突',
    '@component\nclass A { x: i32 = 1; }\n@system\nfunction s(q: Query<[Read<A>, Write<A>]>): void { for (const [a1, a2] of q) { a2.x = a1.x + 1; } }\nexport function main(): i32 { return 1; }',
    {
      check: (r) => r.exitCode === 2 && !r.json && r.codes.includes('r10-query-alias-conflict')
        ? { verdict: 'PASS', detail: `reject [${r.codes.join(',')}]` }
        : { verdict: 'WRONG', detail: `expected r10-query-alias-conflict, got codes=[${r.codes}]` },
    }
  );

  // ecs-08: @component 含非法受管引用字段（如 string）拒绝
  runTsProbe(area, 'ecs-08', '@component 含 string 字段应触发 r10-component-nonvalue',
    '@component\nclass BadComp { name: string = "a"; }\nexport function main(): i32 { const c: BadComp = new BadComp(); return c.name.length; }',
    {
      check: (r) => r.exitCode === 2 && !r.json && r.codes.includes('r10-component-nonvalue')
        ? { verdict: 'PASS', detail: `reject [${r.codes.join(',')}]` }
        : { verdict: 'WRONG', detail: `expected r10-component-nonvalue, got codes=[${r.codes}]` },
    }
  );
}

// =========================================================================
// AREA 2: GPU @gpu_kernel
// =========================================================================
function runGpuArea() {
  const area = 'gpu';
  const lavapipeDir = target.lavapipeDir;
  const lavapipeEnv = {
    TSFG_LAVAPIPE_DIR: lavapipeDir,
    TSFG_VK_LOADER: join(lavapipeDir, 'vulkan-1.dll'),
    TSFG_VK_ICD: join(lavapipeDir, 'lvp_icd.x86_64.json'),
  };

  // gpu-01: 基本 @gpu_kernel 编译（工程模式）
  {
    const { dir, tmp } = makeWorkDir('gpu_01');
    const dist = join(dir, 'dist');
    writeFiles(dir, {
      'tsfg.project.json': JSON.stringify({
        name: 'gpu_demo',
        version: '0.1.0',
        entries: ['src/kernel.ts'],
        entryFile: 'src/kernel.ts',
        entryFunction: 'main',
      }, null, 2),
      'src/kernel.ts': [
        '@value',
        'class Params { scale: f32 = 2.0; }',
        '@gpu_kernel({ workgroupSize: 64 })',
        'export function saxpy(input: StorageReadBuffer<f32>, output: StorageBuffer<f32>, u: UniformBuffer<Params>): void {',
        '  const idx: u32 = gpuGlobalInvocationIdX();',
        '  if (idx < output.length) {',
        '    output[idx] = input[idx] * u.value.scale;',
        '  }',
        '}',
        'export function main(): i32 { return 1; }',
      ].join('\n'),
    });
    const b = runTsfgc(['build', dir, '--out', dist], tmp, lavapipeEnv);
    record(area, 'gpu-01', '@gpu_kernel({ workgroupSize: 64 }) 工程模式构建',
      b.exitCode === 0 ? 'PASS' : 'GAP',
      `exit=${b.exitCode} codes=[${b.codes}] ${b.stderr.split(/\r?\n/)[0] || b.stdout.split(/\r?\n/)[0]}`);
  }

  // gpu-02: 无参 @gpu_kernel 单文件编译
  runTsProbe(area, 'gpu-02', '无参 @gpu_kernel 单文件（3D InvocationId）',
    '@gpu_kernel\nexport function fill(out: StorageBuffer<f32>): void {\n  const x: u32 = gpuGlobalInvocationIdX();\n  const y: u32 = gpuGlobalInvocationIdY();\n  const z: u32 = gpuGlobalInvocationIdZ();\n  if (x < out.length) { out[x] = toF32(x + y + z); }\n}\nexport function main(): i32 { return 1; }',
    { env: lavapipeEnv }
  );

  // gpu-03: @gpu_kernel 内禁止 console.log
  runTsProbe(area, 'gpu-03', '@gpu_kernel 内禁止 console.log',
    '@gpu_kernel\nexport function bad(out: StorageBuffer<f32>): void { console.log("nope"); }\nexport function main(): i32 { return 1; }',
    {
      env: lavapipeEnv,
      check: (r) => r.exitCode === 2 && !r.json
        ? { verdict: 'PASS', detail: `reject [${r.codes.join(',')}]` }
        : { verdict: 'WRONG', detail: `expected reject, got exit=${r.exitCode} json=${JSON.stringify(r.json)}` },
    }
  );

  // gpu-04: @gpu_kernel 写入 StorageReadBuffer 应拒绝
  runTsProbe(area, 'gpu-04', '@gpu_kernel 写入 StorageReadBuffer 应拒绝',
    '@gpu_kernel\nexport function bad(inp: StorageReadBuffer<f32>): void { const i: u32 = gpuGlobalInvocationIdX(); inp[i] = 1.0; }\nexport function main(): i32 { return 1; }',
    {
      env: lavapipeEnv,
      check: (r) => r.exitCode === 2 && !r.json
        ? { verdict: 'PASS', detail: `reject [${r.codes.join(',')}]` }
        : { verdict: 'WRONG', detail: `expected reject, got exit=${r.exitCode} json=${JSON.stringify(r.json)}` },
    }
  );

  // gpu-05: @gpu_kernel 内禁止 throw / 堆分配 string 探测
  runTsProbe(area, 'gpu-05', '@gpu_kernel 内 throw 异常应拒绝',
    '@gpu_kernel\nexport function bad(out: StorageBuffer<f32>): void { throw new Error("gpu"); }\nexport function main(): i32 { return 1; }',
    { env: lavapipeEnv }
  );

  // gpu-06: 检查 lavapipe 文件是否完整且 ICD 配置有效（打包 SDK 要求 ./vulkan_lvp.dll 相对路径）
  {
    const files = ['vulkan-1.dll', 'vulkan_lvp.dll', 'lvp_icd.x86_64.json'];
    const missing = files.filter((f) => !existsSync(join(lavapipeDir, f)));
    let icdOk = false;
    if (missing.length === 0) {
      const icd = JSON.parse(readFileSync(join(lavapipeDir, 'lvp_icd.x86_64.json'), 'utf8'));
      const libPath = icd?.ICD?.library_path ?? '';
      icdOk = target.hasPackagedLavapipe
        ? libPath === './vulkan_lvp.dll'
        : Boolean(libPath) && existsSync(resolve(lavapipeDir, libPath));
    }
    record(area, 'gpu-06', 'Lavapipe redist 完整性与 ICD 校验',
      missing.length === 0 && icdOk ? 'PASS' : 'WRONG',
      `missing=[${missing.join(',')}] icdOk=${icdOk}`);
  }
}

// =========================================================================
// AREA 3: 深模块与 .tpkg 脱源码消费
// =========================================================================
function runModulesArea() {
  const area = 'modules';

  // modx-01: 多跳 re-export 链 (export * from + export { a as b } from)
  runTsProbe(area, 'modx-01', '3 跳 re-export 链（export * + 重命名 re-export）',
    'import { renamed, K } from "./c";\nexport function main(): i32 { return renamed(K); }',
    {
      files: {
        'a.ts': 'export const K: i32 = 7;\nexport function orig(x: i32): i32 { return x * 3; }\n',
        'b.ts': 'export * from "./a";\n',
        'c.ts': 'export { orig as renamed, K } from "./b";\n',
      },
      checkAot: true,
      check: (r, aot) => {
        const vmOk = r.json?.status === 'ok' && r.json?.i32 === 21;
        const aotOk = aot?.json?.status === 'ok' && aot?.json?.i32 === 21;
        if (!vmOk) return { verdict: r.json ? 'WRONG' : 'GAP', detail: `VM exit=${r.exitCode} codes=[${r.codes}] json=${JSON.stringify(r.json)}` };
        if (!aotOk) return { verdict: 'WRONG', detail: `VM=21 but AOT=${JSON.stringify(aot?.json)} ${aot?.stderr}` };
        return { verdict: 'PASS', detail: 'VM=21 AOT=21' };
      },
    }
  );

  // modx-02: export * as ns from "./a" 命名空间再导出
  runTsProbe(area, 'modx-02', '命名空间再导出 export * as ns from',
    'import { ns } from "./b";\nexport function main(): i32 { return ns.add(3, 4); }',
    {
      files: {
        'a.ts': 'export function add(x: i32, y: i32): i32 { return x + y; }\n',
        'b.ts': 'export * as ns from "./a";\n',
      },
    }
  );

  // modx-03: default + named 同模块导出与再导出
  runTsProbe(area, 'modx-03', 'default + named 混合导出与再导出',
    'import def, { K } from "./a";\nimport { def2 } from "./b";\nexport function main(): i32 { return def(K) + def2(2); }',
    {
      files: {
        'a.ts': 'export const K: i32 = 5;\nexport default function mul(x: i32): i32 { return x * 2; }\n',
        'b.ts': 'export { default as def2 } from "./a";\n',
      },
    }
  );

  // modx-04: 2 节点循环依赖诊断 (a <-> b)
  runTsProbe(area, 'modx-04', '2 节点循环依赖 (a <-> b) 诊断',
    'import { fa } from "./a";\nexport function main(): i32 { return fa(3); }',
    {
      files: {
        'a.ts': 'import { fb } from "./b";\nexport function fa(n: i32): i32 { return n <= 0 ? 0 : fb(n - 1) + 1; }\n',
        'b.ts': 'import { fa } from "./a";\nexport function fb(n: i32): i32 { return n <= 0 ? 0 : fa(n - 1) + 10; }\n',
      },
    }
  );

  // modx-05: 3 节点循环依赖 (a -> b -> c -> a) VM 与 AOT 一致性（必须一致 trap r01-t-tdz 或编译期拒绝）
  runTsProbe(area, 'modx-05', '3 节点循环常量初始化 (a->b->c->a) VM 与 AOT 一致',
    'import { a } from "./a";\nexport function main(): i32 { return a; }',
    {
      files: {
        'a.ts': 'import { b } from "./b";\nexport const a: i32 = b + 1;\n',
        'b.ts': 'import { c } from "./c";\nexport const b: i32 = c + 1;\n',
        'c.ts': 'import { a } from "./a";\nexport const c: i32 = a + 1;\n',
      },
      checkAot: true,
      check: (r, aot) => {
        if (!r.json && r.exitCode === 2 && !aot?.json) return { verdict: 'PASS', detail: `compile reject [${r.codes.join(',')}]` };
        const vmTrap = r.json?.status === 'trap' && r.json?.code === 'r01-t-tdz';
        const aotTrap = aot?.json?.status === 'trap' && aot?.json?.code === 'r01-t-tdz';
        if (vmTrap && aotTrap) return { verdict: 'PASS', detail: 'VM+AOT trap r01-t-tdz' };
        return { verdict: 'WRONG', detail: `expected VM+AOT trap r01-t-tdz (or reject), VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` };
      },
    }
  );

  // modx-06: 纯类型循环 import type (a <-> b)
  runTsProbe(area, 'modx-06', '纯类型循环 import type (a <-> b)',
    'import type { NodeA } from "./a";\nexport function main(): i32 { const x: NodeA = { v: 9, b: null }; return x.v; }',
    {
      files: {
        'a.ts': 'import type { NodeB } from "./b";\nexport interface NodeA { v: i32; b: NodeB | null; }\n',
        'b.ts': 'import type { NodeA } from "./a";\nexport interface NodeB { v: i32; a: NodeA | null; }\n',
      },
    }
  );

  // modx-07: .tpkg 脱源码消费（含泛型函数 + 泛型类 + 普通函数，彻底删除上游源码后再构建并执行）
  {
    const { dir, tmp } = makeWorkDir('modx_07');
    const prodDir = join(dir, 'producer');
    const prodDist = join(prodDir, 'dist');
    const detachedPkg = join(dir, 'detached', 'mathlib.tpkg');
    const consDir = join(dir, 'consumer');
    const consDist = join(consDir, 'dist');
    mkdirSync(dirname(detachedPkg), { recursive: true });

    writeFiles(prodDir, {
      'tsfg.project.json': JSON.stringify({
        name: 'mathlib',
        version: '1.0.0',
        entries: ['src/lib.ts'],
        entryFile: 'src/lib.ts',
        entryFunction: 'addOne',
      }, null, 2),
      'src/lib.ts': [
        'export function addOne(x: i32): i32 { return x + 1; }',
        'export function pickFirst<T>(a: T, b: T): T { return a; }',
        'export class Holder<T> {',
        '  v: T;',
        '  constructor(v: T) { this.v = v; }',
        '  get(): T { return this.v; }',
        '}',
      ].join('\n'),
    });

    const b1 = runTsfgc(['build', prodDir, '--out', prodDist], tmp);
    const tpkgSrc = join(prodDist, 'mathlib.tpkg');
    if (b1.exitCode !== 0 || !existsSync(tpkgSrc)) {
      record(area, 'modx-07', '.tpkg 脱源码消费（具体函数 + 泛型函数 + 泛型类）', 'GAP',
        `producer build failed exit=${b1.exitCode} codes=[${b1.codes}] ${b1.stderr.split(/\r?\n/)[0]}`);
    } else {
      // 拷贝 .tpkg 并彻底删除 producer 源码目录！
      copyFileSync(tpkgSrc, detachedPkg);
      rmSync(prodDir, { recursive: true, force: true });

      writeFiles(consDir, {
        'tsfg.project.json': JSON.stringify({
          name: 'app',
          version: '1.0.0',
          entries: ['src/main.ts'],
          entryFile: 'src/main.ts',
          entryFunction: 'main',
          dependencies: [{ name: 'mathlib', path: '../detached/mathlib.tpkg' }],
        }, null, 2),
        'src/main.ts': [
          'import { addOne, pickFirst, Holder } from "mathlib";',
          'export function main(): i32 {',
          '  const a: i32 = addOne(10);',
          '  const b: i32 = pickFirst<i32>(20, 99);',
          '  const h: Holder<i32> = new Holder<i32>(12);',
          '  return a + b + h.get();',
          '}',
        ].join('\n'),
      });
      const b2 = runTsfgc(['build', consDir, '--out', consDist], tmp);
      if (b2.exitCode !== 0) {
        record(area, 'modx-07', '.tpkg 脱源码消费（具体函数 + 泛型函数 + 泛型类）', 'GAP',
          `detached consumer build failed exit=${b2.exitCode} codes=[${b2.codes}] ${b2.stderr.split(/\r?\n/)[0]}`);
      } else {
        const r = runTsfgc(['run', join(consDist, 'app.tbc'), '--entry', 'main'], tmp);
        const ok = r.exitCode === 0 && r.json?.status === 'ok' && r.json?.i32 === 43;
        record(area, 'modx-07', '.tpkg 脱源码消费（具体函数 + 泛型函数 + 泛型类）', ok ? 'PASS' : 'WRONG',
          `detached run exit=${r.exitCode} json=${JSON.stringify(r.json)}`);
      }
    }
  }
}

// =========================================================================
// AREA 4: Span / 借用安全矩阵
// =========================================================================
function runSpanArea() {
  const area = 'span';

  // span-01: ReadSpan 正常求和 (VM + AOT)
  runTsProbe(area, 'span-01', 'ReadSpan 正常读取与求和 (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [10, 20, 30, 40]; const v: ReadSpan<i32> = readSpan(xs, 1, 2); return v[0] + v[1] + toI32(v.length); }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 52 && aot?.json?.i32 === 52
        ? { verdict: 'PASS', detail: 'VM=52 AOT=52' }
        : { verdict: 'WRONG', detail: `VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );

  // span-02: Span 可变借用写入反映到底层数组 (VM + AOT)
  runTsProbe(area, 'span-02', 'mutSpan 写入反映到原数组 (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [1, 2, 3, 4]; const s: Span<i32> = mutSpan(xs, 1, 2); s[0] = 20; s[1] = 30; return xs[0] + xs[1] + xs[2] + xs[3]; }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 55 && aot?.json?.i32 === 55
        ? { verdict: 'PASS', detail: 'VM=55 AOT=55' }
        : { verdict: 'WRONG', detail: `VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );

  // span-03: 写入 ReadSpan 应被拒绝或 trap r01-t-span-readonly
  runTsProbe(area, 'span-03', '写入 ReadSpan 应拒绝或 r01-t-span-readonly',
    'export function main(): i32 { const xs: i32[] = [1, 2, 3]; const v: ReadSpan<i32> = readSpan(xs, 0, 2); v[0] = 9; return xs[0]; }',
    {
      check: (r) => {
        if (!r.json && r.exitCode === 2) return { verdict: 'PASS', detail: `compile reject [${r.codes.join(',')}]` };
        if (r.json?.status === 'trap' && r.json?.code === 'r01-t-span-readonly') return { verdict: 'PASS', detail: 'trap r01-t-span-readonly' };
        return { verdict: 'WRONG', detail: `expected reject or r01-t-span-readonly, got ${JSON.stringify(r.json)}` };
      },
    }
  );

  // span-04: Span 从函数返回逃逸应拒绝或 trap r01-t-span-escape
  runTsProbe(area, 'span-04', 'ReadSpan 从函数返回逃逸应被拒绝',
    'function leak(xs: i32[]): ReadSpan<i32> { return readSpan(xs, 0, 1); }\nexport function main(): i32 { const xs: i32[] = [1, 2]; const s = leak(xs); return s[0]; }',
    {
      check: (r) => {
        if (!r.json && r.exitCode === 2) return { verdict: 'PASS', detail: `compile reject [${r.codes.join(',')}]` };
        if (r.json?.status === 'trap' && r.json?.code === 'r01-t-span-escape') return { verdict: 'PASS', detail: 'trap r01-t-span-escape' };
        return { verdict: 'WRONG', detail: `SPAN ESCAPED! got exit=${r.exitCode} json=${JSON.stringify(r.json)}` };
      },
    }
  );

  // span-05: Span 通过闭包捕获逃逸
  runTsProbe(area, 'span-05', 'ReadSpan 被返回闭包捕获逃逸应被拒绝',
    'function makeReader(xs: i32[]): () => i32 { const s: ReadSpan<i32> = readSpan(xs, 0, 1); return (): i32 => s[0]; }\nexport function main(): i32 { const xs: i32[] = [7, 8]; const f = makeReader(xs); xs.push(9); return f(); }',
    {
      check: (r) => {
        if (!r.json && r.exitCode === 2) return { verdict: 'PASS', detail: `compile reject [${r.codes.join(',')}]` };
        if (r.json?.status === 'trap' && ['r01-t-span-escape', 'r01-t-span-expired', 'r01-t-borrow-conflict'].includes(r.json?.code)) {
          return { verdict: 'PASS', detail: `trap ${r.json.code}` };
        }
        return { verdict: 'WRONG', detail: `SPAN ESCAPED VIA CLOSURE! got exit=${r.exitCode} json=${JSON.stringify(r.json)}` };
      },
    }
  );

  // span-06: Span 存入类字段逃逸
  runTsProbe(area, 'span-06', 'ReadSpan 存入对象/类字段逃逸应被拒绝',
    'class Box { s: ReadSpan<i32>; constructor(s: ReadSpan<i32>) { this.s = s; } }\nexport function main(): i32 { const xs: i32[] = [3]; const b = new Box(readSpan(xs, 0, 1)); return b.s[0]; }',
    {
      check: (r) => {
        if (!r.json && r.exitCode === 2) return { verdict: 'PASS', detail: `compile reject [${r.codes.join(',')}]` };
        if (r.json?.status === 'trap' && r.json?.code === 'r01-t-span-escape') return { verdict: 'PASS', detail: 'trap r01-t-span-escape' };
        return { verdict: 'WRONG', detail: `SPAN STORED IN FIELD! got exit=${r.exitCode} json=${JSON.stringify(r.json)}` };
      },
    }
  );

  // span-07: 活跃 ReadSpan 借用期间对 owner push() 应拒绝或 trap r01-t-borrow-conflict
  runTsProbe(area, 'span-07', '活跃 ReadSpan 期间 owner.push() 应触发借用冲突 (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [1, 2, 3]; const v: ReadSpan<i32> = readSpan(xs, 0, 2); xs.push(4); return v[0]; }',
    {
      checkAot: true,
      check: (r, aot) => {
        if (!r.json && r.exitCode === 2) return { verdict: 'PASS', detail: `compile reject [${r.codes.join(',')}]` };
        if (r.json?.status === 'trap' && r.json?.code === 'r01-t-borrow-conflict') {
          const aotSame = aot?.json?.status === 'trap' && aot?.json?.code === 'r01-t-borrow-conflict';
          return aotSame
            ? { verdict: 'PASS', detail: 'VM+AOT trap r01-t-borrow-conflict' }
            : { verdict: 'WRONG', detail: `VM trap r01-t-borrow-conflict, AOT=${JSON.stringify(aot?.json)}` };
        }
        return { verdict: 'WRONG', detail: `BORROW CONFLICT MISSED! VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` };
      },
    }
  );

  // span-08: 活跃 Span 期间修改 owner.length 应触发借用冲突
  runTsProbe(area, 'span-08', '活跃 mutSpan 期间 owner.length = 0 应触发借用冲突 (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [1, 2, 3]; const s: Span<i32> = mutSpan(xs, 0, 2); xs.length = 0; return s[0]; }',
    {
      checkAot: true,
      check: (r, aot) => {
        if (!r.json && r.exitCode === 2) return { verdict: 'PASS', detail: `compile reject [${r.codes.join(',')}]` };
        if (r.json?.status === 'trap' && r.json?.code === 'r01-t-borrow-conflict') {
          const aotSame = aot?.json?.status === 'trap' && aot?.json?.code === 'r01-t-borrow-conflict';
          return aotSame
            ? { verdict: 'PASS', detail: 'VM+AOT trap r01-t-borrow-conflict' }
            : { verdict: 'WRONG', detail: `VM trap r01-t-borrow-conflict, AOT=${JSON.stringify(aot?.json)}` };
        }
        return { verdict: 'WRONG', detail: `BORROW CONFLICT MISSED! VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` };
      },
    }
  );

  // span-09: 创建越界 ReadSpan 应触发 r01-t-bounds (VM+AOT)
  runTsProbe(area, 'span-09', '创建越界 ReadSpan 应触发 r01-t-bounds (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [1, 2]; const v: ReadSpan<i32> = readSpan(xs, 1, 5); return v[0]; }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.code === 'r01-t-bounds' && aot?.json?.code === 'r01-t-bounds'
        ? { verdict: 'PASS', detail: 'VM+AOT trap r01-t-bounds' }
        : { verdict: 'WRONG', detail: `VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );

  // span-10: 活跃 mutSpan 期间再创建另一个 mutSpan（重叠可变借用）
  runTsProbe(area, 'span-10', '重叠双 mutSpan 借用冲突探测 (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [1, 2, 3]; const s1: Span<i32> = mutSpan(xs, 0, 2); const s2: Span<i32> = mutSpan(xs, 1, 2); s1[1] = 10; s2[0] = 20; return s1[1] + s2[0]; }',
    { checkAot: true }
  );

  // span-11: ReadSpan 传给非逃逸辅助函数参数
  runTsProbe(area, 'span-11', 'ReadSpan 作为只读形参传入辅助函数 (VM+AOT)',
    'function sumSpan(s: ReadSpan<i32>): i32 { let t: i32 = 0; for (let i: u32 = 0; i < s.length; i = i + 1) { t = t + s[i]; } return t; }\nexport function main(): i32 { const xs: i32[] = [2, 4, 6, 8]; const v: ReadSpan<i32> = readSpan(xs, 1, 2); return sumSpan(v); }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 10 && aot?.json?.i32 === 10
        ? { verdict: 'PASS', detail: 'VM=10 AOT=10' }
        : { verdict: 'WRONG', detail: `VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)} ${r.stderr}` },
    }
  );

  // span-12: 活跃 ReadSpan 借用期间对 owner splice() 应触发借用冲突
  runTsProbe(area, 'span-12', '活跃 ReadSpan 期间 owner.splice() 应触发借用冲突 (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [1, 2, 3]; const v: ReadSpan<i32> = readSpan(xs, 0, 2); xs.splice(0, 1); return v[0]; }',
    {
      checkAot: true,
      check: (r, aot) => {
        if (!r.json && r.exitCode === 2) return { verdict: 'PASS', detail: `compile reject [${r.codes.join(',')}]` };
        if (r.json?.status === 'trap' && r.json?.code === 'r01-t-borrow-conflict') {
          const aotSame = aot?.json?.status === 'trap' && aot?.json?.code === 'r01-t-borrow-conflict';
          return aotSame
            ? { verdict: 'PASS', detail: 'VM+AOT trap r01-t-borrow-conflict' }
            : { verdict: 'WRONG', detail: `VM trap r01-t-borrow-conflict, AOT=${JSON.stringify(aot?.json)}` };
        }
        return { verdict: 'WRONG', detail: `SPLICE BORROW CONFLICT MISSED! VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` };
      },
    }
  );

  // span-13: 活跃 ReadSpan 借用期间对 owner sort() 应触发借用冲突
  runTsProbe(area, 'span-13', '活跃 ReadSpan 期间 owner.sort() 应触发借用冲突 (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [3, 1, 2]; const v: ReadSpan<i32> = readSpan(xs, 0, 2); xs.sort(); return v[0]; }',
    {
      checkAot: true,
      check: (r, aot) => {
        if (!r.json && r.exitCode === 2) return { verdict: 'PASS', detail: `compile reject [${r.codes.join(',')}]` };
        if (r.json?.status === 'trap' && r.json?.code === 'r01-t-borrow-conflict') {
          const aotSame = aot?.json?.status === 'trap' && aot?.json?.code === 'r01-t-borrow-conflict';
          return aotSame
            ? { verdict: 'PASS', detail: 'VM+AOT trap r01-t-borrow-conflict' }
            : { verdict: 'WRONG', detail: `VM trap r01-t-borrow-conflict, AOT=${JSON.stringify(aot?.json)}` };
        }
        return { verdict: 'WRONG', detail: `SORT BORROW CONFLICT MISSED! VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` };
      },
    }
  );

  // span-14: 活跃 ReadSpan 借用期间对 owner fill() 应触发借用冲突
  runTsProbe(area, 'span-14', '活跃 ReadSpan 期间 owner.fill() 应触发借用冲突 (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [1, 2, 3]; const v: ReadSpan<i32> = readSpan(xs, 0, 2); xs.fill(9); return v[0]; }',
    {
      checkAot: true,
      check: (r, aot) => {
        if (!r.json && r.exitCode === 2 && (r.codes.includes('r01-span-borrow-conflict') || r.codes.includes('r03-span-mut-conflict'))) {
          return { verdict: 'PASS', detail: `compile reject [${r.codes.join(',')}]` };
        }
        if (r.json?.status === 'trap' && r.json?.code === 'r01-t-borrow-conflict') {
          const aotSame = aot?.json?.status === 'trap' && aot?.json?.code === 'r01-t-borrow-conflict';
          return aotSame
            ? { verdict: 'PASS', detail: 'VM+AOT trap r01-t-borrow-conflict' }
            : { verdict: 'WRONG', detail: `VM trap r01-t-borrow-conflict, AOT=${JSON.stringify(aot?.json)}` };
        }
        return { verdict: 'WRONG', detail: `FILL BORROW CONFLICT MISSED! codes=[${r.codes}] VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` };
      },
    }
  );
}

// =========================================================================
// AREA 5: GC 压力测试（VM + AOT 移动 GC 完整性）
// =========================================================================
function runGcArea() {
  const area = 'gc';

  // gc-01: 高频字符串拼接与切片 + 存活对象完整性
  runTsProbe(area, 'gc-01', 'GC 压力：高频字符串分配与存活引用校验 (VM+AOT)',
    [
      'export function main(): i32 {',
      '  const keep: string[] = ["anchor-0", "anchor-1", "anchor-2"];',
      '  let acc: i32 = 0;',
      '  for (let i: i32 = 0; i < 2000; i = i + 1) {',
      '    const s: string = "prefix-" + "mid-" + "suffix";',
      '    acc = acc + s.slice(0, 6).length;',
      '  }',
      '  return acc + keep[0].length + keep[2].charCodeAt(7);',
      '}',
    ].join('\n'),
    {
      checkAot: true,
      check: (r, aot) => {
        const expected = 2000 * 6 + 8 + 50; // '2' = 50
        const ok = r.json?.status === 'ok' && r.json?.i32 === expected && aot?.json?.status === 'ok' && aot?.json?.i32 === expected;
        return ok ? { verdict: 'PASS', detail: `VM=AOT=${expected}` } : { verdict: 'WRONG', detail: `expected=${expected} VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` };
      },
    }
  );

  // gc-02: 高频类对象、数组、闭包与 Map/Set 混合分配（触发分代晋升与移动 GC）
  runTsProbe(area, 'gc-02', 'GC 压力：类对象/数组/闭包/Map/Set 混合分配与存活检验 (VM+AOT)',
    [
      'class Node { id: i32; label: string; next: Node | null; constructor(id: i32, label: string, next: Node | null) { this.id = id; this.label = label; this.next = next; } }',
      'export function main(): i32 {',
      '  let head: Node | null = null;',
      '  const m: Map<string, i32> = new Map<string, i32>();',
      '  const st: Set<i32> = new Set<i32>();',
      '  const fns: (() => i32)[] = [];',
      '  for (let i: i32 = 0; i < 500; i = i + 1) {',
      '    const garbage: i32[] = [i, i + 1, i + 2, i + 3];',
      '    if (i < 50) {',
      '      head = new Node(i, "node", head);',
      '      m.set("k" + (i === 0 ? "0" : "x"), i);',
      '      st.add(i);',
      '      fns.push((): i32 => garbage[0]);',
      '    }',
      '  }',
      '  let sum: i32 = 0;',
      '  let cur: Node | null = head;',
      '  while (cur !== null) {',
      '    sum = sum + cur.id + cur.label.length;',
      '    cur = cur.next;',
      '  }',
      '  let fnSum: i32 = 0;',
      '  for (const f of fns) { fnSum = fnSum + f(); }',
      '  return sum + fnSum + toI32(st.size) + (m.get("k0") ?? -1000);',
      '}',
    ].join('\n'),
    {
      checkAot: true,
      check: (r, aot) => {
        // sum of 0..49 = 1225; + 50*4 = 1425; fnSum = 1225; st.size = 50; m.get("k0") = 0 => 2700
        const expected = 2700;
        const ok = r.json?.status === 'ok' && r.json?.i32 === expected && aot?.json?.status === 'ok' && aot?.json?.i32 === expected;
        return ok ? { verdict: 'PASS', detail: `VM=AOT=${expected}` } : { verdict: 'WRONG', detail: `expected=${expected} VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` };
      },
    }
  );
}

// =========================================================================
// AREA 6: Tooling（inspect / lsp / dap / tsfg-runtime.exe）
// =========================================================================
async function runToolingArea() {
  const area = 'tooling';

  // tool-01: tsfgc inspect 5 种产物 (.tbc / .tmeta / .tsfgabi / .tpkg / .d.ts)
  {
    const { dir, tmp } = makeWorkDir('tool_01');
    const dist = join(dir, 'dist');
    writeFiles(dir, {
      'tsfg.project.json': JSON.stringify({ name: 'insp_pkg', version: '0.1.0', entries: ['src/a.ts'], entryFile: 'src/a.ts', entryFunction: 'main' }),
      'src/a.ts': 'export function main(): i32 { return 7; }\n',
    });
    const b = runTsfgc(['build', dir, '--out', dist], tmp);
    const exts = ['.tbc', '.tmeta', '.tsfgabi', '.tpkg', '.d.ts'];
    const failed = [];
    for (const ext of exts) {
      const f = join(dist, `insp_pkg${ext}`);
      const r = runTsfgc(['inspect', f], tmp);
      if (r.exitCode !== 0 || !r.json) failed.push(`${ext}(exit=${r.exitCode})`);
    }
    record(area, 'tool-01', 'tsfgc inspect 全 5 种构建产物返回合法 JSON',
      b.exitCode === 0 && failed.length === 0 ? 'PASS' : 'WRONG',
      failed.length === 0 ? '5/5 artifacts inspected OK' : `failed: ${failed.join(', ')}`);
  }

  // tool-02: tsfg-runtime.exe --info / --version / --verify / --run (按名与序号)
  {
    const { dir, tmp } = makeWorkDir('tool_02');
    const dist = join(dir, 'dist');
    writeFiles(dir, {
      'tsfg.project.json': JSON.stringify({ name: 'rt_cli', version: '0.1.0', entries: ['src/a.ts'], entryFile: 'src/a.ts', entryFunction: 'add' }),
      'src/a.ts': 'export function add(a: i32, b: i32): i32 { return a + b; }\n',
    });
    const b = runTsfgc(['build', dir, '--out', dist], tmp);
    const tbc = join(dist, 'rt_cli.tbc');
    const info = runBin(runtimeExe, ['--info']);
    const ver = runBin(runtimeExe, ['--version']);
    const verify = runBin(runtimeExe, ['--verify', tbc]);
    const runName = runBin(runtimeExe, ['--run', tbc, 'add', '--args', '6,4']);
    const runIdx = runBin(runtimeExe, ['--run', tbc, '0', '--args', '6,4']);
    const ok = b.exitCode === 0 && info.exitCode === 0 && ver.exitCode === 0 && verify.exitCode === 0
      && runName.exitCode === 0 && runName.json?.i32 === 10
      && runIdx.exitCode === 0 && runIdx.json?.i32 === 10;
    record(area, 'tool-02', 'tsfg-runtime.exe --info/--version/--verify/--run(名与序号)',
      ok ? 'PASS' : 'WRONG',
      `info=${info.exitCode} ver=${ver.exitCode} verify=${verify.exitCode} runName=${runName.json?.i32} runIdx=${runIdx.json?.i32}`);
  }

  // tool-03: tsfgc lsp JSON-RPC initialize + didOpen + publishDiagnostics + completion + shutdown
  {
    const { dir, tmp } = makeWorkDir('tool_03');
    const lspRes = await new Promise((resolvePromise) => {
      const child = spawn(target.cliExe, target.cliArgs(['lsp']), {
        cwd: workRoot,
        windowsHide: true,
        env: target.childEnv(tmp),
      });
      let buf = Buffer.alloc(0);
      const msgs = [];
      let stderr = '';
      const send = (obj) => {
        const body = Buffer.from(JSON.stringify(obj), 'utf8');
        child.stdin.write(`Content-Length: ${body.length}\r\n\r\n`);
        child.stdin.write(body);
      };
      child.stderr.on('data', (d) => { stderr += d.toString('utf8'); });
      child.stdout.on('data', (chunk) => {
        buf = Buffer.concat([buf, chunk]);
        while (true) {
          const headerEnd = buf.indexOf('\r\n\r\n');
          if (headerEnd < 0) break;
          const header = buf.slice(0, headerEnd).toString('utf8');
          const m = /Content-Length:\s*(\d+)/i.exec(header);
          if (!m) break;
          const len = Number(m[1]);
          if (buf.length < headerEnd + 4 + len) break;
          const body = buf.slice(headerEnd + 4, headerEnd + 4 + len).toString('utf8');
          buf = buf.slice(headerEnd + 4 + len);
          try { msgs.push(JSON.parse(body)); } catch { /* ignore */ }
        }
      });
      const uriBad = 'file:///' + join(dir, 'bad.ts').replace(/\\/g, '/');
      const uriGood = 'file:///' + join(dir, 'good.ts').replace(/\\/g, '/');
      send({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { processId: null, rootUri: null, capabilities: {} } });
      send({ jsonrpc: '2.0', method: 'initialized', params: {} });
      send({ jsonrpc: '2.0', method: 'textDocument/didOpen', params: { textDocument: { uri: uriBad, languageId: 'typescript', version: 1, text: 'export function main(): i32 { const x: any = 1; return x; }\n' } } });
      send({ jsonrpc: '2.0', method: 'textDocument/didOpen', params: { textDocument: { uri: uriGood, languageId: 'typescript', version: 1, text: 'export function main(): f64 { return Math.sign(-3.0) + Math.PI; }\n' } } });
      send({ jsonrpc: '2.0', id: 2, method: 'textDocument/completion', params: { textDocument: { uri: uriGood }, position: { line: 0, character: 37 } } });
      setTimeout(() => {
        send({ jsonrpc: '2.0', id: 3, method: 'shutdown', params: null });
        send({ jsonrpc: '2.0', method: 'exit', params: null });
      }, 2500);
      const killTimer = setTimeout(() => { try { child.kill(); } catch {} }, 8000);
      child.on('close', (code) => {
        clearTimeout(killTimer);
        resolvePromise({ code, msgs, stderr });
      });
    });
    const initResp = lspRes.msgs.find((m) => m.id === 1);
    const diagBad = lspRes.msgs.find((m) => m.method === 'textDocument/publishDiagnostics' && m.params?.uri?.endsWith('bad.ts'));
    const diagGood = lspRes.msgs.find((m) => m.method === 'textDocument/publishDiagnostics' && m.params?.uri?.endsWith('good.ts'));
    const badHasR01 = (diagBad?.params?.diagnostics ?? []).some((d) => String(d.code ?? d.message ?? '').includes('r01-forbid-any'));
    const goodZeroErr = (diagGood?.params?.diagnostics ?? []).length === 0;
    const ok = !!initResp?.result?.capabilities && badHasR01 && goodZeroErr;
    record(area, 'tool-03', 'tsfgc lsp JSON-RPC 初始化/诊断(any 拒绝 + Math 合法)/关闭',
      ok ? 'PASS' : 'WRONG',
      `init=${!!initResp?.result} badDiag=${JSON.stringify(diagBad?.params?.diagnostics?.map((d) => d.code || d.message)?.slice(0, 2))} goodDiagCount=${diagGood?.params?.diagnostics?.length ?? 'none'} stderr=${lspRes.stderr.slice(0, 120)}`);
  }

  // tool-04: tsfgc dap JSON-RPC initialize + disconnect
  {
    const { tmp } = makeWorkDir('tool_04');
    const dapRes = await new Promise((resolvePromise) => {
      const child = spawn(target.cliExe, target.cliArgs(['dap']), {
        cwd: workRoot,
        windowsHide: true,
        env: target.childEnv(tmp),
      });
      let buf = Buffer.alloc(0);
      const msgs = [];
      let stderr = '';
      const send = (obj) => {
        const body = Buffer.from(JSON.stringify(obj), 'utf8');
        child.stdin.write(`Content-Length: ${body.length}\r\n\r\n`);
        child.stdin.write(body);
      };
      child.stderr.on('data', (d) => { stderr += d.toString('utf8'); });
      child.stdout.on('data', (chunk) => {
        buf = Buffer.concat([buf, chunk]);
        while (true) {
          const headerEnd = buf.indexOf('\r\n\r\n');
          if (headerEnd < 0) break;
          const header = buf.slice(0, headerEnd).toString('utf8');
          const m = /Content-Length:\s*(\d+)/i.exec(header);
          if (!m) break;
          const len = Number(m[1]);
          if (buf.length < headerEnd + 4 + len) break;
          const body = buf.slice(headerEnd + 4, headerEnd + 4 + len).toString('utf8');
          buf = buf.slice(headerEnd + 4 + len);
          try { msgs.push(JSON.parse(body)); } catch { /* ignore */ }
        }
      });
      send({ seq: 1, type: 'request', command: 'initialize', arguments: { adapterID: 'tsfg' } });
      setTimeout(() => {
        send({ seq: 2, type: 'request', command: 'disconnect', arguments: {} });
      }, 1000);
      const killTimer = setTimeout(() => { try { child.kill(); } catch {} }, 5000);
      child.on('close', (code) => {
        clearTimeout(killTimer);
        resolvePromise({ code, msgs, stderr });
      });
    });
    const initResp = dapRes.msgs.find((m) => m.type === 'response' && m.command === 'initialize' && m.success);
    record(area, 'tool-04', 'tsfgc dap JSON-RPC initialize 与 disconnect',
      initResp ? 'PASS' : 'WRONG',
      `initSuccess=${!!initResp} msgs=${dapRes.msgs.length} stderr=${dapRes.stderr.slice(0, 120)}`);
  }
}

// =========================================================================
// AREA 7: C ABI 头文件 vs tsfg_runtime.dll 导出表 + 静态/动态宿主编译运行
// =========================================================================
function parsePeExports(dllPath) {
  const buf = readFileSync(dllPath);
  const peOffset = buf.readUInt32LE(0x3c);
  if (buf.toString('ascii', peOffset, peOffset + 4) !== 'PE\0\0') throw new Error('Not a PE file');
  const numSections = buf.readUInt16LE(peOffset + 6);
  const optHeaderSize = buf.readUInt16LE(peOffset + 20);
  const optOffset = peOffset + 24;
  const magic = buf.readUInt16LE(optOffset);
  const isPe32Plus = magic === 0x20b;
  const exportRva = buf.readUInt32LE(optOffset + (isPe32Plus ? 112 : 96));
  const exportSize = buf.readUInt32LE(optOffset + (isPe32Plus ? 116 : 100));
  if (!exportRva || !exportSize) return [];
  const secOffset = optOffset + optHeaderSize;
  const sections = [];
  for (let i = 0; i < numSections; i++) {
    const o = secOffset + i * 40;
    sections.push({
      va: buf.readUInt32LE(o + 12),
      vsize: buf.readUInt32LE(o + 8),
      rawPtr: buf.readUInt32LE(o + 20),
      rawSize: buf.readUInt32LE(o + 16),
    });
  }
  const rvaToOff = (rva) => {
    for (const s of sections) {
      if (rva >= s.va && rva < s.va + Math.max(s.vsize, s.rawSize)) return s.rawPtr + (rva - s.va);
    }
    throw new Error(`RVA 0x${rva.toString(16)} out of range`);
  };
  const expOff = rvaToOff(exportRva);
  const numNames = buf.readUInt32LE(expOff + 24);
  const namesRva = buf.readUInt32LE(expOff + 32);
  const namesOff = rvaToOff(namesRva);
  const names = [];
  for (let i = 0; i < numNames; i++) {
    const nameRva = buf.readUInt32LE(namesOff + i * 4);
    const off = rvaToOff(nameRva);
    let end = off;
    while (buf[end] !== 0) end++;
    names.push(buf.toString('ascii', off, end));
  }
  return names;
}

function runCabiArea() {
  const area = 'cabi';

  // cabi-01: include/tsfg_runtime.h 所有声明函数 vs tsfg_runtime.dll PE 导出表
  {
    const header = readFileSync(target.headerPath, 'utf8');
    // 提取 C 函数原型（排除 TsfgHostApi 结构体内部函数指针）
    const beforeHostApi = header.split('typedef struct TsfgHostApi')[0];
    const declMatches = [...beforeHostApi.matchAll(/\b(tsfg_(?:runtime|engine|module|rt)_[a-z0-9_]+)\s*\(/g)];
    const headerFns = [...new Set(declMatches.map((m) => m[1]))].sort();
    const dllExports = new Set(parsePeExports(target.runtimeDll));
    const missingInDll = headerFns.filter((fn) => !dllExports.has(fn));
    const extraInDll = [...dllExports].filter((fn) => fn.startsWith('tsfg_') && !headerFns.includes(fn)).sort();
    record(area, 'cabi-01', 'tsfg_runtime.h 声明函数 vs tsfg_runtime.dll 导出表核对',
      missingInDll.length === 0 ? 'PASS' : 'WRONG',
      `header=${headerFns.length} dllExports=${dllExports.size} missingInDll=[${missingInDll.join(',')}] extraInDll=[${extraInDll.slice(0, 8).join(',')}${extraInDll.length > 8 ? `...+${extraInDll.length - 8}` : ''}]`);
  }

  // cabi-02: 使用内置 clang-cl + lld-link 编译并运行静态与动态 C 宿主（含真实 .tbc 字节码加载执行）
  {
    const { dir, tmp } = makeWorkDir('cabi_02');
    const clang = target.clangCl;
    const lld = target.lldLink;
    const winSdk = target.winSdkPaths;
    // 先构建一个 .tbc
    const projDir = join(dir, 'proj');
    const projDist = join(dir, 'proj_dist');
    writeFiles(projDir, {
      'tsfg.project.json': JSON.stringify({ name: 'cabi_mod', version: '0.1.0', entries: ['src/m.ts'], entryFile: 'src/m.ts', entryFunction: 'calc' }),
      'src/m.ts': 'export function calc(a: i32, b: i32): i32 { return a * 10 + b; }\n',
    });
    const b = runTsfgc(['build', projDir, '--out', projDist], tmp);
    const tbcPath = join(projDist, 'cabi_mod.tbc');

    const hostC = join(dir, 'host.c');
    writeFileSync(hostC, [
      '#include <stdio.h>',
      '#include <stdlib.h>',
      '#include "tsfg_runtime.h"',
      'int main(int argc, char** argv) {',
      '  if (argc < 2) return 10;',
      '  FILE* f = fopen(argv[1], "rb");',
      '  if (!f) return 11;',
      '  fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);',
      '  uint8_t* buf = (uint8_t*)malloc((size_t)sz);',
      '  fread(buf, 1, (size_t)sz, f); fclose(f);',
      '  uint32_t abi = tsfg_runtime_abi_version();',
      '  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 1024u * 1024u, 1u);',
      '  if (!eng) return 12;',
      '  int32_t out1 = 0, out2 = 0;',
      '  int32_t rc1 = tsfg_engine_eval_i32(eng, buf, (size_t)sz, 0u, 3, 7, &out1);',
      '  TsfgModuleHandle mod = tsfg_engine_load_module(eng, buf, (size_t)sz);',
      '  int32_t rc2 = mod ? tsfg_module_eval_i32(mod, 0u, 4, 2, &out2) : -99;',
      '  if (mod) tsfg_engine_unload_module(eng, mod);',
      '  tsfg_engine_destroy(eng); free(buf);',
      '  printf("{\\"abi\\":%u,\\"rc1\\":%d,\\"out1\\":%d,\\"rc2\\":%d,\\"out2\\":%d}\\n", abi, rc1, out1, rc2, out2);',
      '  return (abi == 1u && rc1 == 0 && out1 == 37 && rc2 == 0 && out2 == 42) ? 0 : 1;',
      '}',
    ].join('\n'), 'utf8');

    const obj = join(dir, 'host.obj');
    const cRes = winSdk ? runBin(clang, [
      '/c', '/O2', '/MT',
      `/I${target.includeDir}`,
      `/I${winSdk.msvcInc}`,
      `/I${winSdk.ucrtInc}`,
      `/I${winSdk.umInc}`,
      `/I${winSdk.sharedInc}`,
      hostC, `/Fo${obj}`,
    ]) : { exitCode: -1, stderr: 'winSdkPaths not found' };
    const commonLink = winSdk ? [
      '/MACHINE:X64', '/NODEFAULTLIB',
      `/LIBPATH:${winSdk.msvcLib}`,
      `/LIBPATH:${winSdk.ucrtLib}`,
      `/LIBPATH:${winSdk.umLib}`,
    ] : [];
    const sysLibs = [
      ...(winSdk?.builtinsLib ? [winSdk.builtinsLib] : []),
      'libcmt.lib', 'libvcruntime.lib', 'libucrt.lib', 'kernel32.lib', 'ntdll.lib',
    ];

    const staticExe = join(dir, 'host_static.exe');
    const dynDir = join(dir, 'dyn');
    mkdirSync(dynDir, { recursive: true });
    const dynExe = join(dynDir, 'host_dynamic.exe');

    const lStatic = cRes.exitCode === 0
      ? runBin(lld, [...commonLink, `/OUT:${staticExe}`, obj, target.runtimeLib, ...sysLibs])
      : { exitCode: -1, stderr: 'compile failed' };
    const lDyn = cRes.exitCode === 0
      ? runBin(lld, [...commonLink, `/OUT:${dynExe}`, obj, target.runtimeImpLib, ...sysLibs])
      : { exitCode: -1, stderr: 'compile failed' };

    let rStatic = { exitCode: -1, stdout: '' };
    let rDyn = { exitCode: -1, stdout: '' };
    if (lStatic.exitCode === 0) rStatic = runBin(staticExe, [tbcPath]);
    if (lDyn.exitCode === 0) {
      copyFileSync(target.runtimeDll, join(dynDir, 'tsfg_runtime.dll'));
      rDyn = runBin(dynExe, [tbcPath], {}, dynDir);
    }
    const ok = b.exitCode === 0 && cRes.exitCode === 0 && lStatic.exitCode === 0 && lDyn.exitCode === 0 && rStatic.exitCode === 0 && rDyn.exitCode === 0;
    record(area, 'cabi-02', 'C 宿主静态/动态链接 + 加载执行 .tbc（one-shot & persistent）',
      ok ? 'PASS' : 'WRONG',
      `cc=${cRes.exitCode} linkS=${lStatic.exitCode} runS=${rStatic.exitCode}(${rStatic.stdout.trim()}) linkD=${lDyn.exitCode} runD=${rDyn.exitCode}(${rDyn.stdout.trim()}) ${cRes.stderr.slice(0, 80)} ${lStatic.stderr.slice(0, 80)}`);
  }
}

// =========================================================================
// AREA 8: 真实可实现标准 TS/JS 能力边界与细微语义探测
// =========================================================================
function runStdlibGapsArea() {
  const area = 'stdlib-gaps';

  // Math 边界（min/max NaN, round(-0.5), 3 参数 min/max, hypot/clamp 等）
  runTsProbe(area, 'gap-01', 'Math.min/max 遇 NaN 应返回 NaN (VM+AOT)',
    'export function main(): i32 { const nan: f64 = 0.0 / 0.0; const a: f64 = Math.min(1.0, nan); const b: f64 = Math.max(nan, 1.0); return ((a !== a) ? 1 : 0) + ((b !== b) ? 10 : 0); }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 11 && aot?.json?.i32 === 11
        ? { verdict: 'PASS', detail: 'VM=11 AOT=11' }
        : { verdict: 'WRONG', detail: `expected 11 (ES spec: min/max with NaN => NaN), VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );

  runTsProbe(area, 'gap-02', 'Math.round(-0.5) 应为 -0.0、Math.round(-1.5) 应为 -1.0 (VM+AOT)',
    'export function main(): i32 { const a: f64 = Math.round(-0.5); const b: f64 = Math.round(-1.5); const c: f64 = Math.round(2.5); let ok: i32 = 0; if (a === 0.0) { ok = ok + 1; } if (b === -1.0) { ok = ok + 10; } if (c === 3.0) { ok = ok + 100; } return ok; }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 111 && aot?.json?.i32 === 111
        ? { verdict: 'PASS', detail: 'VM=111 AOT=111' }
        : { verdict: 'WRONG', detail: `expected 111 (ES Math.round rounds toward +Inf), VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );

  runTsProbe(area, 'gap-03', 'Math.min(-0.0, +0.0) 应保留 -0.0 符号位 (VM+AOT)',
    'export function main(): i32 { const m: f64 = Math.min(0.0, -0.0); const M: f64 = Math.max(-0.0, 0.0); return (f64ToU64Bits(m) === 0x8000000000000000 ? 1 : 0) + (f64ToU64Bits(M) === 0 ? 10 : 0); }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 11 && aot?.json?.i32 === 11
        ? { verdict: 'PASS', detail: 'VM=11 AOT=11' }
        : { verdict: 'WRONG', detail: `expected 11 (-0/+0 sign preservation), VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );

  // Number 静态方法/常量
  runTsProbe(area, 'gap-04', 'Number.isNaN / Number.isFinite / Number.isInteger (VM+AOT)',
    'export function main(): i32 { const nan: f64 = 0.0 / 0.0; const inf: f64 = 1.0 / 0.0; return (Number.isNaN(nan) ? 1 : 0) + (Number.isFinite(1.5) && !Number.isFinite(inf) ? 10 : 0) + (Number.isInteger(3.0) && !Number.isInteger(3.5) ? 100 : 0); }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 111 && aot?.json?.i32 === 111
        ? { verdict: 'PASS', detail: 'VM=111 AOT=111' }
        : { verdict: 'WRONG', detail: `expected 111, VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );

  // Array 常见可实现方法
  runTsProbe(area, 'gap-05', 'Array.prototype.reduce (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [1, 2, 3, 4]; return xs.reduce((acc: i32, x: i32): i32 => acc + x, 0); }',
    { checkAot: true }
  );
  runTsProbe(area, 'gap-06', 'Array.prototype.find / some / every (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [2, 4, 6]; const s: bool = xs.some((x: i32): bool => x > 5); const e: bool = xs.every((x: i32): bool => x % 2 === 0); return (s ? 1 : 0) + (e ? 10 : 0); }',
    { checkAot: true }
  );
  runTsProbe(area, 'gap-07', 'Array.prototype.pop 返回值（收窄后使用）',
    'export function main(): i32 { const xs: i32[] = [10, 20]; const v: i32 | undefined = xs.pop(); return (v ?? 0) + toI32(xs.length); }',
    { checkAot: true }
  );
  runTsProbe(area, 'gap-08', 'Array.prototype.shift / unshift',
    'export function main(): i32 { const xs: i32[] = [10, 20]; xs.unshift(5); const v: i32 | undefined = xs.shift(); return (v ?? 0) * 10 + toI32(xs.length); }',
    { checkAot: true }
  );
  runTsProbe(area, 'gap-09', 'Array.prototype.splice (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [10, 20, 30]; const removed: i32[] = xs.splice(1, 1); return removed[0] * 10 + toI32(xs.length); }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 202 && aot?.json?.i32 === 202
        ? { verdict: 'PASS', detail: 'VM=202 AOT=202' }
        : { verdict: 'WRONG', detail: `expected 202, VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );
  runTsProbe(area, 'gap-10', 'Array.prototype.sort 带 comparator (VM+AOT)',
    'export function main(): i32 { const xs: i32[] = [3, 1, 2]; xs.sort((a: i32, b: i32): i32 => a - b); return xs[0] * 100 + xs[1] * 10 + xs[2]; }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 123 && aot?.json?.i32 === 123
        ? { verdict: 'PASS', detail: 'VM=123 AOT=123' }
        : { verdict: 'WRONG', detail: `expected 123, VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );

  // String 常见可实现方法
  runTsProbe(area, 'gap-11', 'String.prototype.replace / replaceAll / padStart / charAt (VM+AOT)',
    'export function main(): string { return "a-b-a".replace("a", "x").replaceAll("a", "z").padStart(7, "_").charAt(0) + "|" + "a-b-a".replace("a", "x"); }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.str === '_|x-b-a' && aot?.json?.str === '_|x-b-a'
        ? { verdict: 'PASS', detail: 'VM=AOT="_|x-b-a"' }
        : { verdict: 'WRONG', detail: `expected "_|x-b-a", VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );

  // Map / Set 迭代辅助方法
  runTsProbe(area, 'gap-12', 'Map.keys() / Map.values() / Map.entries() / Set.values() (VM+AOT)',
    'export function main(): i32 { const m: Map<string, i32> = new Map<string, i32>(); m.set("a", 3); m.set("b", 4); let s: i32 = 0; for (const v of m.values()) { s = s + v; } return s; }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 7 && aot?.json?.i32 === 7
        ? { verdict: 'PASS', detail: 'VM=7 AOT=7' }
        : { verdict: 'WRONG', detail: `expected 7, VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );

  // 数组解构 + 函数参数直接解构 + for-of 元组解构
  runTsProbe(area, 'gap-13', '函数形参直接解构 function f({ x, y }: P)',
    'interface P { x: i32; y: i32; }\nfunction f({ x, y }: P): i32 { return x + y; }\nexport function main(): i32 { return f({ x: 3, y: 4 }); }',
    { checkAot: true }
  );
  runTsProbe(area, 'gap-14', 'for-of 解构元组数组',
    'export function main(): i32 { const ps: [i32, i32][] = [[1, 2], [3, 4]]; let s: i32 = 0; for (const [a, b] of ps) { s = s + a * b; } return s; }',
    { checkAot: true }
  );
  runTsProbe(area, 'gap-15', '对象展开 { ...a, b: 9 } (VM+AOT)',
    'interface O { a: i32; b: i32; }\nexport function main(): i32 { const x: O = { a: 1, b: 2 }; const y: O = { ...x, b: 9 }; return y.a * 10 + y.b; }',
    {
      checkAot: true,
      check: (r, aot) => r.json?.i32 === 19 && aot?.json?.i32 === 19
        ? { verdict: 'PASS', detail: 'VM=19 AOT=19' }
        : { verdict: 'WRONG', detail: `expected 19, VM=${JSON.stringify(r.json)} AOT=${JSON.stringify(aot?.json)}` },
    }
  );
}

const areaMap = {
  ecs: runEcsArea,
  gpu: runGpuArea,
  modules: runModulesArea,
  span: runSpanArea,
  gc: runGcArea,
  tooling: runToolingArea,
  cabi: runCabiArea,
  'stdlib-gaps': runStdlibGapsArea,
  'jai-s1-s5': () => runJaiArea({ target, makeWorkDir, writeFiles, runTsfgc, runBin, parsePeExports, record }),
  'evolution-e1-e7': () => runEvolutionArea({ target, makeWorkDir, writeFiles, runTsfgc, runBin, record }),
};

try {
  const areasToRun = onlyArea ? [onlyArea] : Object.keys(areaMap);
  for (const a of areasToRun) {
    if (!areaMap[a]) {
      console.error(`Unknown area: ${a}`);
      process.exit(1);
    }
  }

  const t0 = Date.now();
  if (!onlyArea && jobs > 1 && areasToRun.length > 1) {
    // 8 个深度区域彼此独立：多进程并发执行并按原顺序汇总结果
    const subResultsDir = join(work.dir, '_sub_results');
    mkdirSync(subResultsDir, { recursive: true });
    const childBatches = await runPool(areasToRun, Math.min(jobs, areasToRun.length), async (areaName) => {
      const areaWorkDir = join(workRoot, `_worker_${areaName}`);
      const childArgs = [
        selfScript,
        '--area', areaName,
        '--jobs', '1',
        '--work-dir', areaWorkDir,
        '--results-dir', subResultsDir,
      ];
      if (target.isPackagedSdk) childArgs.push('--sdk', target.sdkRoot);
      childArgs.push('--cli', target.cliMode);
      const r = await spawnAsync(nodeExe, childArgs, {
        cwd: workRoot,
        timeout: 300_000,
        env: process.env,
      });
      const jsonPath = join(subResultsDir, `deep-areas-${areaName}.json`);
      if (!existsSync(jsonPath)) {
        return [{
          area: areaName,
          id: `${areaName}-worker`,
          title: `${areaName} worker execution`,
          verdict: 'BUG',
          detail: `exit=${r.status} timedOut=${r.timedOut} ${r.stderr.split(/\r?\n/)[0] ?? ''}`,
        }];
      }
      const parsed = JSON.parse(readFileSync(jsonPath, 'utf8'));
      return parsed.results ?? [];
    });
    for (const batch of childBatches) {
      results.push(...batch);
    }
  } else {
    for (const a of areasToRun) {
      await areaMap[a]();
    }
  }
  const elapsedSec = ((Date.now() - t0) / 1000).toFixed(1);

  const pad = (s, n) => String(s ?? '').padEnd(n);
  const tally = (v) => results.filter((r) => r.verdict === v).length;
  console.log('');
  for (const a of areasToRun) {
    const rows = results.filter((r) => r.area === a);
    console.log(`  ── ${a} (${rows.length})`);
    for (const r of rows) {
      console.log('  ' + pad(r.id, 10) + pad(r.verdict, 10) + pad(r.title, 48) + r.detail);
    }
  }
  console.log('');
  console.log(`  深度区域合计 ${results.length}（耗时 ${elapsedSec}s, jobs=${jobs}）：PASS ${tally('PASS')} / GAP ${tally('GAP')} / WRONG ${tally('WRONG')} / BUG ${tally('BUG')} / ACCEPTED ${tally('ACCEPTED')} / REJECTED ${tally('REJECTED')}`);

  if (resultsDir) {
    const suffix = onlyArea ? `-${onlyArea}` : '';
    writeFileSync(join(resultsDir, `deep-areas${suffix}.json`), JSON.stringify({
      generatedAt: new Date().toISOString(),
      target: target.label,
      elapsedSec: Number(elapsedSec),
      summary: {
        total: results.length,
        pass: tally('PASS'),
        gap: tally('GAP'),
        wrong: tally('WRONG'),
        bug: tally('BUG'),
        accepted: tally('ACCEPTED'),
        rejected: tally('REJECTED'),
      },
      results,
    }, null, 2));

    const md = [
      '# 深度未覆盖区域测试结果（自动生成）',
      '',
      `- 生成时间：${new Date().toISOString()}`,
      `- 目标：\`${target.label}\`（耗时 ${elapsedSec}s）`,
      '',
      `**PASS ${tally('PASS')} / GAP ${tally('GAP')} / WRONG ${tally('WRONG')} / BUG ${tally('BUG')} / ACCEPTED ${tally('ACCEPTED')} / REJECTED ${tally('REJECTED')}**（共 ${results.length} 项）`,
      '',
      '| 区域 | ID | 判定 | 项目 | 详情 |',
      '| --- | --- | --- | --- | --- |',
    ];
    for (const r of results) {
      md.push(`| ${r.area} | ${r.id} | ${r.verdict} | ${r.title.replace(/\|/g, '\\|')} | \`${String(r.detail).replace(/\|/g, '\\|')}\` |`);
    }
    writeFileSync(join(resultsDir, `deep-areas${suffix}.md`), md.join('\n'));
  }

  if (tally('WRONG') + tally('BUG') + tally('GAP') > 0) process.exitCode = 1;
} finally {
  cleanupWorkDir(work);
}
