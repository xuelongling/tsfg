// SPDX-License-Identifier: MIT
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, rm } from 'node:fs/promises';
import path from 'node:path';
import { validateTmetaArtifact } from '../../compiler/r04-protocols.mjs';
import {
  analyzeQueryConflictGraph,
  compileComponentSchemas,
  compileDynamicEcsKernelDll,
  compileVectorizedEcsKernelDll,
  emitEcsTmeta,
  extractEcsFromTsSource,
} from '../../compiler/r10-ecs-query-compiler.mjs';
import { resolveFrontendExe, resolveTempDir, resolveZigCacheEnv, resolveZigExe } from '../../compiler/tsfg-paths.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const ZIG = resolveZigExe();
const CLI_EXE = path.join('E:\\tsfg-build\\m5-worktree', 'tsfg-r10-ecs.exe');

function zigEnv() {
  return resolveZigCacheEnv({
    ZIG_LOCAL_CACHE_DIR: process.env.ZIG_LOCAL_CACHE_DIR ?? 'E:\\tsfg-build\\m5-worktree\\zig-local-cache',
    ZIG_GLOBAL_CACHE_DIR: process.env.ZIG_GLOBAL_CACHE_DIR ?? 'E:\\tsfg-build\\zig-global-cache',
  });
}

function ensureR10CliBuilt() {
  if (existsSync(CLI_EXE)) return;
  const build = spawnSync(ZIG, ['build-exe', '-O', 'ReleaseSafe', path.join(REPO_ROOT, 'runtime', 'r10-ecs-cli.zig'), `-femit-bin=${CLI_EXE}`], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(build.status, 0, `zig build-exe r10-ecs-cli.zig failed:\n${build.stderr}`);
}

test('R10 @component DataLayout Reflection, .tmeta RF-01 Digest, Read/Write Conflict Graph, Wave Scheduler & Illegal Kernel Rejection', () => {
  const schemas = compileComponentSchemas([
    { name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
    { name: 'Velocity', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
    { name: 'Health', fields: [{ name: 'hp', type: 'i32' }, { name: 'shield', type: 'i16' }] },
  ]);
  const pos = schemas.find((c) => c.name === 'Position');
  assert.equal(pos.size, 8);
  assert.equal(pos.align, 4);

  assert.throws(
    () => compileComponentSchemas([{ name: 'Bad', fields: [{ name: 'label', type: 'string' }] }]),
    /r10-component-nonvalue/,
  );

  const graph = analyzeQueryConflictGraph(
    [
      { name: 'integrate', query: [{ component: 'Position', access: 'write' }, { component: 'Velocity', access: 'read' }], fusable: true },
      { name: 'regen', query: [{ component: 'Health', access: 'write' }, { component: 'Velocity', access: 'read' }], fusable: false },
      { name: 'render', query: [{ component: 'Position', access: 'read' }], fusable: false },
    ],
    schemas,
  );
  assert.equal(graph.conflicts.length, 1);
  assert.deepEqual(graph.conflicts[0], { left: 'integrate', right: 'render', components: ['Position'] });
  assert.deepEqual(graph.waves, [['integrate', 'regen'], ['render']]);

  assert.throws(
    () => analyzeQueryConflictGraph([{ name: 'badAlias', query: [{ component: 'Position', access: 'write' }, { component: 'Position', access: 'read' }] }], schemas),
    /r10-query-alias-conflict/,
  );
  assert.throws(
    () => analyzeQueryConflictGraph([{ name: 'badEffect', query: [{ component: 'Position', access: 'read' }], effects: ['managed_alloc'] }], schemas),
    /r10-kernel-illegal-effect/,
  );

  const tmeta = emitEcsTmeta(schemas, graph);
  const validated = validateTmetaArtifact(tmeta.bytes);
  assert.equal(validated.payload.components.length, 3);
  assert.equal(validated.payload.queries.length, 3);
});

test('R10 Zig ECS Archetype/Chunk, DynamicEcsWorld, PersistentThreadPool, BorrowConflict & Batch SIMD First-Failure Tests', () => {
  const res = spawnSync(ZIG, ['test', path.join(REPO_ROOT, 'runtime', 'r10-ecs-jobs.zig')], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(res.status, 0, `zig test r10-ecs-jobs.zig failed:\n${res.stdout}\n${res.stderr}`);
});

test('R10 16,384-Entity 3-Way Bit-Exact Equivalence (Scalar Oracle === Batch SIMD VM === PersistentThreadPool AOT <4 x float> DLL)', async () => {
  const workDir = path.join('E:\\tsfg-temp', 'r10-e2e');
  await mkdir(path.dirname(CLI_EXE), { recursive: true });
  await mkdir(workDir, { recursive: true });

  const dll = await compileVectorizedEcsKernelDll(workDir, { tag: 'r10_integrate_vec4' });
  ensureR10CliBuilt();

  const run = spawnSync(CLI_EXE, [dll.dllPath, '16384'], { cwd: REPO_ROOT, encoding: 'utf8', env: zigEnv() });
  assert.equal(run.status, 0, `r10-ecs-cli failed:\n${run.stdout}\n${run.stderr}`);
  const metrics = JSON.parse(run.stdout.trim());

  assert.equal(metrics.entities, 16384);
  assert.equal(metrics.chunks, 256);
  assert.equal(metrics.bitExactMismatches, 0, 'Scalar Oracle, Batch SIMD VM, and AOT <4 x float> DLL MUST match bit-for-bit!');
  assert.ok(metrics.batchStolen > 0, 'Batch SIMD work-stealing must execute across worker threads');
  assert.ok(metrics.aotStolen > 0, 'AOT vectorized work-stealing must execute across worker threads');
  assert.equal(metrics.threadsSpawned, 3, 'PersistentThreadPool MUST spawn exactly 3 background threads ONCE (not per step!)');
  assert.equal(metrics.poolDispatches, 16, 'Same PersistentThreadPool MUST serve all 16 dispatches (8 batch + 8 AOT)');
  await rm(workDir, { recursive: true, force: true });
});

test('R10 Source-Driven @component/@system Extraction & Query-Driven Dynamic Vectorized DLL + PDB', async () => {
  const tsSrc = `
@component
export class Transform {
  x: f32 = 0;
  y: f32 = 0;
}
@component
export class Impulse {
  dx: f32 = 0;
  dy: f32 = 0;
}
@system
export function applyImpulse(t: Write<Transform>, imp: Read<Impulse>): void {}
`;
  const extracted = extractEcsFromTsSource(tsSrc);
  assert.equal(extracted.components.length, 2);
  assert.equal(extracted.systems.length, 1);
  const schemas = compileComponentSchemas(extracted.components);
  const graph = analyzeQueryConflictGraph(extracted.systems, schemas);
  assert.deepEqual(graph.waves, [['applyImpulse']]);

  const dynDir = path.join('E:\\tsfg-temp', 'r10-dyn-dll');
  const dynDll = await compileDynamicEcsKernelDll(
    { symbolName: 'tsfg_apply_impulse_vec4', op: 'scale_add_1d' },
    dynDir,
    { emitPdb: true },
  );
  assert.ok(existsSync(dynDll.dllPath));
  assert.ok(dynDll.pdbPath && existsSync(dynDll.pdbPath));
  await rm(dynDir, { recursive: true, force: true });
});

test('R10 DynamicEcsWorld Manifest CLI: Arbitrary HIR @component Schemas, Parallel Waves, Native AOT DLL, Structural Migration & Deterministic Equivalence', async () => {
  ensureR10CliBuilt();
  const workDir = path.join('E:\\tsfg-temp', 'r10-manifest-e2e');
  await mkdir(workDir, { recursive: true });

  // 1. Compile custom @component schemas through real Go `tsfg-frontend.exe --tsfg-hir-v1`
  const frontendExe = resolveFrontendExe();
  const compTs = `
@component
export class Transform {
  x: f32 = 0;
  y: f32 = 0;
  precise_z: f64 = 0;
}
@component
export class Impulse {
  dx: f32 = 0;
  dy: f32 = 0;
}
@component
export class CombatStats {
  hp: i32 = 100;
  regen: i32 = 5;
  shield: u32 = 20;
  xp: i64 = 0;
  flags: u64 = 0;
  alive: bool = true;
}
@component
export class Buff {
  mult: f32 = 1;
}
export function keep(): i32 { return 1; }
`;
  const hirRun = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
    input: JSON.stringify({ rootFile: '/src/ecs.ts', files: [{ path: '/src/ecs.ts', content: compTs }] }) + '\n',
    encoding: 'utf8',
    windowsHide: true,
  });
  assert.equal(hirRun.status, 0);
  const hirJson = JSON.parse(hirRun.stdout.trim());
  assert.equal(hirJson.status, 'ok');
  const compTypes = hirJson.program.types.filter((t) => t.kind === 'component');
  assert.equal(compTypes.length, 4);

  // 2. Compile a real vectorized native AOT DLL to execute on DynamicEcsWorld's SoA Transform.x / Impulse.dx columns!
  const dynDll = await compileDynamicEcsKernelDll(
    { symbolName: 'tsfg_apply_impulse_vec4', op: 'scale_add_1d' },
    workDir,
    { emitPdb: false },
  );

  const entities = [];
  for (let i = 0; i < 128; i++) {
    entities.push({
      components: {
        Transform: { x: i * 1.0, y: i * 2.0, precise_z: i * 0.5 },
        Impulse: { dx: 4.0, dy: -2.0 },
        CombatStats: { hp: 50 + i, regen: 3, shield: 10, xp: 1000000000 + i, flags: 7, alive: true },
      },
    });
  }

  const baseManifest = {
    steps: 2,
    verifySnapshot: true,
    types: compTypes, // Direct `tsfg.hir.v1` component schema ingestion!
    entities,
    structuralOps: [
      { op: 'addComponent', entityIndex: 0, component: 'Buff', values: { mult: 2.0 } },
      { op: 'removeComponent', entityIndex: 0, component: 'Buff' },
      { op: 'despawn', entityIndex: 127 },
    ],
    systems: [
      {
        name: 'apply_impulse_x_aot',
        accesses: [{ component: 'Transform', access: 'write' }, { component: 'Impulse', access: 'read' }],
        paramsF32: [0.5],
        nativeDll: dynDll.dllPath,
        nativeSymbol: 'tsfg_apply_impulse_vec4',
        nativeKind: 'scale_add_1d',
        dst: [0, 0],
        src: [1, 0],
      },
      {
        name: 'regen_hp_simd',
        accesses: [{ component: 'CombatStats', access: 'write' }, { component: 'Impulse', access: 'read' }],
        ops: [
          { kind: 'i32_add', dst: [0, 0], a: [0, 0], b: [0, 1] },
          { kind: 'bool_not', dst: [0, 5], a: [0, 5] },
        ],
      },
      {
        name: 'apply_impulse_y_simd',
        accesses: [{ component: 'Transform', access: 'write' }, { component: 'Impulse', access: 'read' }],
        paramsF32: [0.5],
        ops: [
          { kind: 'f32_scale_add', dst: [0, 1], a: [1, 1], param: 0 },
        ],
      },
    ],
  };

  // Run in parallel 4-worker PersistentThreadPool mode
  const parRun = spawnSync(CLI_EXE, ['--manifest-stdin'], {
    input: JSON.stringify({ ...baseManifest, workers: 4, deterministic: false }),
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(parRun.status, 0, `parallel manifest failed:\n${parRun.stderr}`);
  const par = JSON.parse(parRun.stdout.trim());

  // Run in deterministic single-thread fallback mode
  const detRun = spawnSync(CLI_EXE, ['--manifest-stdin'], {
    input: JSON.stringify({ ...baseManifest, workers: 4, deterministic: true }),
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(detRun.status, 0, `deterministic manifest failed:\n${detRun.stderr}`);
  const det = JSON.parse(detRun.stdout.trim());

  assert.equal(par.status, 'ok');
  assert.equal(par.liveCount, 127); // 128 - 1 despawned
  assert.deepEqual(par.waves, [['apply_impulse_x_aot', 'regen_hp_simd'], ['apply_impulse_y_simd']]);
  assert.equal(par.threadsSpawned, 3);
  assert.equal(det.threadsSpawned, 0);
  assert.equal(det.deterministic, true);
  assert.equal(par.usedSimd, true);
  assert.equal(par.snapshotRoundtripOk, true);
  // Parallel execution MUST match deterministic single-thread output 100% identically!
  assert.deepEqual(par.entities, det.entities);
  // Entity 10 after 2 steps: x = 10 + 2*(4*0.5) = 14, y = 20 + 2*(-2*0.5) = 18, hp = 60 + 2*3 = 66, alive flipped twice = true
  const e10 = par.entities[10];
  assert.equal(e10.components.Transform.x, 14);
  assert.equal(e10.components.Transform.y, 18);
  assert.equal(e10.components.CombatStats.hp, 66);
  assert.equal(e10.components.CombatStats.alive, true);

  await rm(workDir, { recursive: true, force: true });
});

test('R10 Adversarial: Manifest CLI Exact First-Trap + Prior-Write Preservation & Alias Conflict Rejection', () => {
  ensureR10CliBuilt();

  // 1. Multi-chunk (80 entities > CHUNK_CAP=64) deterministic trap on row 6 preserves 0..5 and leaves
  //    rows 6..63 in chunk 0 AND rows 64..79 (including row 65 in chunk 1!) completely untouched (-1)!
  const trapManifest = {
    workers: 1,
    deterministic: true,
    steps: 1,
    components: [
      { name: 'Ratio', fields: [{ name: 'num', kind: 'i32' }, { name: 'den', kind: 'i32' }, { name: 'out', kind: 'i32' }] },
    ],
    entities: Array.from({ length: 80 }, (_, i) => ({
      components: { Ratio: { num: (i + 1) * 100, den: i === 6 ? 0 : (i + 1) * 2, out: -1 } },
    })),
    systems: [
      {
        name: 'checked_div',
        accesses: [{ component: 'Ratio', access: 'write' }],
        ops: [{ kind: 'i32_checked_div', dst: [0, 2], a: [0, 0], b: [0, 1] }],
      },
    ],
  };
  const trapRun = spawnSync(CLI_EXE, ['--manifest-stdin'], {
    input: JSON.stringify(trapManifest),
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(trapRun.status, 0, trapRun.stderr);
  const trapOut = JSON.parse(trapRun.stdout.trim());
  assert.equal(trapOut.trapped, true);
  assert.equal(trapOut.firstTrapRow, 6);
  for (let i = 0; i < 6; i++) assert.equal(trapOut.entities[i].components.Ratio.out, 50);
  for (let i = 6; i < 80; i++) assert.equal(trapOut.entities[i].components.Ratio.out, -1);
  assert.equal(trapOut.entities[65].components.Ratio.out, -1, 'Row 65 in chunk 1 MUST NOT be mutated after row 6 trapped!');

  // 1b. `i32_checked_rem` on `MIN_I32 % -1` evaluates to `0` (R01 semantics, NO trap!), while `% 0` still traps!
  const remManifest = {
    workers: 1,
    deterministic: true,
    steps: 1,
    components: [
      { name: 'Rem', fields: [{ name: 'num', kind: 'i32' }, { name: 'den', kind: 'i32' }, { name: 'out', kind: 'i32' }] },
    ],
    entities: [
      { components: { Rem: { num: 17, den: 5, out: -99 } } },
      { components: { Rem: { num: -2147483648, den: -1, out: -99 } } },
      { components: { Rem: { num: -25, den: 4, out: -99 } } },
      { components: { Rem: { num: 100, den: 7, out: -99 } } },
      { components: { Rem: { num: -2147483648, den: -1, out: -99 } } },
      { components: { Rem: { num: 42, den: 0, out: -99 } } },
      { components: { Rem: { num: 10, den: 3, out: -99 } } },
    ],
    systems: [
      {
        name: 'checked_rem',
        accesses: [{ component: 'Rem', access: 'write' }],
        ops: [{ kind: 'i32_checked_rem', dst: [0, 2], a: [0, 0], b: [0, 1] }],
      },
    ],
  };
  const remRun = spawnSync(CLI_EXE, ['--manifest-stdin'], {
    input: JSON.stringify(remManifest),
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(remRun.status, 0, remRun.stderr);
  const remOut = JSON.parse(remRun.stdout.trim());
  assert.equal(remOut.trapped, true);
  assert.equal(remOut.firstTrapRow, 5);
  assert.equal(remOut.entities[0].components.Rem.out, 2);
  assert.equal(remOut.entities[1].components.Rem.out, 0);
  assert.equal(remOut.entities[2].components.Rem.out, -1);
  assert.equal(remOut.entities[3].components.Rem.out, 2);
  assert.equal(remOut.entities[4].components.Rem.out, 0);
  assert.equal(remOut.entities[5].components.Rem.out, -99);
  assert.equal(remOut.entities[6].components.Rem.out, -99);

  // 2. Intra-system Read+Write alias conflict MUST fail closed!
  const aliasManifest = {
    components: [{ name: 'Pos', fields: [{ name: 'x', kind: 'f32' }] }],
    entities: [{ components: { Pos: { x: 1 } } }],
    systems: [
      {
        name: 'bad_alias',
        accesses: [{ component: 'Pos', access: 'write' }, { component: 'Pos', access: 'read' }],
        ops: [{ kind: 'f32_copy', dst: [0, 0], a: [1, 0] }],
      },
    ],
  };
  const aliasRun = spawnSync(CLI_EXE, ['--manifest-stdin'], {
    input: JSON.stringify(aliasManifest),
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.notEqual(aliasRun.status, 0, 'Conflicting intra-system Read/Write alias MUST be rejected');
});
