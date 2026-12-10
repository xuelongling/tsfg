// SPDX-License-Identifier: MIT
// Deep-area acceptance checks for E1-E7 (Full Product Evolution):
//   - E4: `tsfgc bench --json --filter loop_sum` VM/AOT equivalence
//   - E5: Project build with With/Without/Changed filters & CommandBuffer -> .tmeta inspection
//   - E6: Project build with 3D @gpu_kernel + WorkgroupShared + gpuAtomicAdd
//   - E7: `tsfgc init --template minimal` + build/run + `tsfgc trace` Perfetto JSON output
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

export function runEvolutionArea({ target, makeWorkDir, writeFiles, runTsfgc, runBin, record }) {
  const area = 'evolution-e1-e7';

  // evo-e4: tsfgc bench scalar-loop --json
  {
    const { tmp } = makeWorkDir('evo_e4');
    const r = runTsfgc(['bench', 'scalar-loop', '--json', '--warmup', '1', '--iters', '2'], tmp, {}, undefined, 120_000);
    const ok = r.exitCode === 0 && r.json?.allEquivalent === true && Array.isArray(r.json?.workloads) && r.json.workloads.length === 1;
    record(area, 'evo-e4', 'E4 tsfgc bench scalar-loop --json 等价性校验',
      ok ? 'PASS' : 'WRONG',
      `exit=${r.exitCode} allEq=${r.json?.allEquivalent} workloads=${r.json?.workloads?.length ?? 0} ${r.stderr.slice(0, 80)}`);
  }

  // evo-e5: ECS v2 With/Without/Changed + CommandBuffer 工程构建与 .tmeta 检查
  {
    const { dir, tmp } = makeWorkDir('evo_e5');
    const dist = join(dir, 'dist');
    writeFiles(dir, {
      'tsfg.project.json': JSON.stringify({
        name: 'evo_ecs_v2',
        version: '0.1.0',
        entries: ['src/sys.ts'],
        entryFile: 'src/sys.ts',
        entryFunction: 'main',
      }, null, 2),
      'src/sys.ts': [
        '@component class Pos { x: f32 = 0.0; }',
        '@component class Vel { vx: f32 = 1.0; }',
        '@component class Active { ok: u8 = 1; }',
        '@component class Frozen { ok: u8 = 1; }',
        '@system',
        'export function integrate(q: Query<[Write<Pos>, Read<Vel>, With<Active>, Without<Frozen>, Changed<Vel>]>, cmd: CommandBuffer): void {',
        '  for (const [p, v] of q) {',
        '    p.x = p.x + v.vx;',
        '    if (p.x > 100.0) { cmd.spawn(new Pos()); }',
        '  }',
        '}',
        'export function main(): i32 { return 1; }',
      ].join('\n'),
    });
    const b = runTsfgc(['build', dir, '--out', dist], tmp);
    const tmeta = join(dist, 'evo_ecs_v2.tmeta');
    const insp = b.exitCode === 0 ? runTsfgc(['inspect', tmeta], tmp) : { exitCode: -1, json: null };
    const tmetaRaw = existsSync(tmeta) ? JSON.parse(readFileSync(tmeta, 'utf8')) : null;
    const payload = typeof tmetaRaw?.payload === 'string' ? JSON.parse(tmetaRaw.payload) : tmetaRaw?.payload;
    const q0 = payload?.queries?.[0] ?? null;
    const ok = b.exitCode === 0 && insp.exitCode === 0 && q0?.name === 'integrate'
      && Array.isArray(q0?.reads) && q0.reads.includes('Vel')
      && Array.isArray(q0?.writes) && q0.writes.includes('Pos')
      && !q0.reads.includes('Active') && !q0.reads.includes('Frozen')
      && !q0.writes.includes('Active') && !q0.writes.includes('Frozen');
    record(area, 'evo-e5', 'E5 ECS v2 With/Without/Changed + CommandBuffer 工程构建与 .tmeta',
      ok ? 'PASS' : 'WRONG',
      `build=${b.exitCode} inspect=${insp.exitCode} query=${JSON.stringify(q0)}`);
  }

  // evo-e6: GPU Compute v2 3D workgroup + WorkgroupShared + gpuAtomicAdd 工程构建
  {
    const { dir, tmp } = makeWorkDir('evo_e6');
    const dist = join(dir, 'dist');
    writeFiles(dir, {
      'tsfg.project.json': JSON.stringify({
        name: 'evo_gpu_v2',
        version: '0.1.0',
        entries: ['src/k.ts'],
        entryFile: 'src/k.ts',
        entryFunction: 'main',
      }, null, 2),
      'src/k.ts': [
        '@gpu_kernel({ workgroupSize: [8, 8, 1] })',
        'export function reduce2d(inp: StorageReadBuffer<u32>, out: StorageBuffer<u32>): void {',
        '  const sh: WorkgroupShared<u32> = declareWorkgroupShared<u32>(64);',
        '  const lid: u32 = gpuLocalInvocationIndex();',
        '  const gx: u32 = gpuGlobalInvocationIdX();',
        '  sh[lid] = gx < inp.length ? inp[gx] : 0;',
        '  gpuWorkgroupBarrier();',
        '  if (lid === 0 && out.length > 0) { void gpuAtomicAdd(out, 0, sh[0]); }',
        '}',
        'export function main(): i32 { return 1; }',
      ].join('\n'),
    });
    const b = runTsfgc(['build', dir, '--out', dist], tmp);
    const ok = b.exitCode === 0 && existsSync(join(dist, 'evo_gpu_v2.tbc'));
    record(area, 'evo-e6', 'E6 GPU Compute v2 3D + WorkgroupShared + Atomics 工程构建',
      ok ? 'PASS' : 'WRONG',
      `build=${b.exitCode} tbc=${existsSync(join(dist, 'evo_gpu_v2.tbc'))} ${b.stderr.slice(0, 80)}`);
  }

  // evo-e7: tsfgc init --template minimal + build/run + tsfgc trace Perfetto 输出
  {
    const { dir, tmp } = makeWorkDir('evo_e7');
    const projDir = join(dir, 'my_app');
    const distDir = join(dir, 'my_app_dist');
    const traceOut = join(dir, 'trace.json');
    const initRes = runTsfgc(['init', projDir, '--template', 'minimal'], tmp);
    const buildRes = initRes.exitCode === 0 ? runTsfgc(['build', projDir, '--out', distDir], tmp) : { exitCode: -1 };
    const entryFile = join(projDir, 'src', 'main.ts');
    const traceRes = buildRes.exitCode === 0
      ? runTsfgc(['trace', entryFile, '--entry', 'main', '--out', traceOut], tmp)
      : { exitCode: -1 };
    let traceEvents = 0;
    if (existsSync(traceOut)) {
      try {
        const parsed = JSON.parse(readFileSync(traceOut, 'utf8'));
        traceEvents = Array.isArray(parsed?.traceEvents) ? parsed.traceEvents.length : 0;
      } catch { /* ignore */ }
    }
    const ok = initRes.exitCode === 0 && buildRes.exitCode === 0 && traceRes.exitCode === 0 && traceEvents > 0;
    record(area, 'evo-e7', 'E7 tsfgc init minimal 模板构建与 tsfgc trace Perfetto 轨迹输出',
      ok ? 'PASS' : 'WRONG',
      `init=${initRes.exitCode} build=${buildRes.exitCode} trace=${traceRes.exitCode} events=${traceEvents}`);
  }

  // evo-n6: 原生 Zig tsfgc.exe（N6/N8）version / check / run / aot --run / audit --binaries
  {
    const { dir, tmp } = makeWorkDir('evo_n6');
    const nativeExe = target.nativeTsfgcExe;
    if (!nativeExe || !existsSync(nativeExe)) {
      record(area, 'evo-n6', 'N6-N8 原生 Zig tsfgc.exe 端到端冒烟 (version/check/run/aot/audit)',
        'GAP', 'native tsfgc.exe not found');
    } else {
      const env = target.childEnv(tmp);
      const srcPath = join(dir, 'hello.ts');
      writeFiles(dir, {
        'hello.ts': 'export function main(a: i32): string { return `v=${a * 6}`; }\n',
      });
      const ver = runBin(nativeExe, ['version'], env, dir);
      const chk = runBin(nativeExe, ['check', srcPath, '--entry', 'main', '--json'], env, dir);
      const runRes = runBin(nativeExe, ['run', srcPath, '--entry', 'main', '--args', '7', '--json'], env, dir);
      const aotOut = join(dir, 'hello.exe');
      const aotRes = runBin(nativeExe, ['aot', srcPath, '--entry', 'main', '--args', '7', '--out', aotOut, '--run'], env, dir);
      const bins = [target.runtimeExe, target.vmExe, target.runtimeDll].filter((p) => p && existsSync(p));
      const aud = runBin(nativeExe, ['audit', '--binaries', bins.join(',')], env, dir);
      const ok = ver.exitCode === 0 && Boolean(ver.json?.contractSetId)
        && chk.exitCode === 0
        && runRes.exitCode === 0 && runRes.json?.str === 'v=42'
        && aotRes.exitCode === 0 && aotRes.json?.str === 'v=42'
        && aud.exitCode === 0 && aud.json?.ok === true && aud.json?.isaChecked === bins.length;
      record(area, 'evo-n6', 'N6-N8 原生 Zig tsfgc.exe 端到端冒烟 (version/check/run/aot/audit)',
        ok ? 'PASS' : 'WRONG',
        `ver=${ver.exitCode} chk=${chk.exitCode} run=${runRes.json?.str ?? runRes.exitCode} aot=${aotRes.json?.str ?? aotRes.exitCode} audit=${aud.json?.ok}(isa=${aud.json?.isaChecked})`);
    }
  }
}
