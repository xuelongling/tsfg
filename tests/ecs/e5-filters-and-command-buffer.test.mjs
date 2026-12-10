// SPDX-License-Identifier: MIT
// E5 ECS v2 Comprehensive E2E Tests:
//   - `With<T>`, `Without<T>`, `Changed<T>` query filters & zero spurious conflict edges
//   - Per-column monotonic `last_changed_tick` & O(1) steady-frame chunk skipping
//   - S3 `.tmeta` `applyComponentTweaks` immediate `Changed<T>` wake-up & rollback non-dirtying
//   - Lock-free per-worker segmented `CommandBuffer` + 1-thread vs 8-thread 100-frame SHA-256 equivalence
//   - Full Frontend (`--tsfg-hir-v1`) -> Core IR (`--tsfg-unified-v1`) -> LSP -> Runtime pipeline
//   - Negative tests: `r10-cmdbuf-escape`, `r10-component-nonvalue`, stale `Handle` rejection
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { validateTmetaArtifact } from '../../compiler/protocols.mjs';
import {
  analyzeQueryConflictGraph,
  checkHirCommandBufferNonEscape,
  compileComponentSchemas,
  emitEcsTmeta,
  extractEcsFromHir,
  extractEcsFromTsSource,
  validateHirCommandBufferNonEscape,
} from '../../compiler/ecs-query-compiler.mjs';
import {
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveTempDir,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';
import { TsLiveHotReloadSession } from '../../tooling/compiler-service/ts-live-hot-reload.mjs';
import { TsfgLspServer } from '../../tooling/lsp/tsfg-lsp.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const ZIG = resolveZigExe();

const E5_HEADER = `
@component
export class Pos { x: f32 = 0.0; y: f32 = 0.0; }
@component
export class Vel { vx: f32 = 1.0; vy: f32 = 2.0; }
@component
export class Alive { ticks: i32 = 1; }
@component
export class Dead { reason: u8 = 0; }
@component
export class Config { speed: f32 = 1.0; }
`;

function runFrontendHir(source) {
  const frontendExe = resolveFrontendExe();
  const res = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
    input: JSON.stringify({ rootFile: '/src/e5.ts', files: [{ path: '/src/e5.ts', content: source }] }) + '\n',
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  assert.equal(res.status, 0, `tsfg-frontend --tsfg-hir-v1 failed (${res.status}): ${res.stderr}`);
  return { raw: res.stdout, parsed: JSON.parse(res.stdout) };
}

test('E5 Frontend HIR + ecs-query-compiler + Core IR: With/Without/Changed filters, zero spurious conflicts, RF-01 .tmeta & CommandBuffer lowering', async () => {
  const src = `${E5_HEADER}
@system
export function moveLiving(
  q: Query<[Write<Pos>, Read<Vel>, With<Alive>, Without<Dead>]>,
  dt: f32
): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx * dt;
    p.y = p.y + v.vy * dt;
  }
}

@system
export function tickAlive(q: Query<[Write<Alive>]>): void {
  for (const [a] of q) {
    a.ticks = a.ticks + 1;
  }
}

@system
export function updateConfig(q: Query<[Write<Config>]>): void {
  for (const [c] of q) {
    c.speed = c.speed + toF32(1.0);
  }
}

@system
export function reactAndSpawn(
  q: Query<[Write<Pos>, Read<Config>, With<Alive>, Without<Dead>, Changed<Config>]>,
  cmds: CommandBuffer
): void {
  for (const [p, c] of q) {
    p.x = p.x + c.speed;
    if (p.x > toF32(50.0)) {
      const e = cmds.spawn(new Pos());
      cmds.addComponent<Alive>(e, new Alive());
      cmds.removeComponent<Dead>(e);
      cmds.despawn(e);
    }
  }
}
`;
  const { raw, parsed } = runFrontendHir(src);
  assert.equal(parsed.status, 'ok', JSON.stringify(parsed.diagnostics));

  // 1. Canonical HIR extraction AND source extraction both capture E5 filters + commandParam
  const fromHir = extractEcsFromHir(parsed);
  assert.equal(fromHir.components.length, 5);
  assert.equal(fromHir.systems.length, 4);
  const reactSys = fromHir.systems.find((s) => s.name === 'reactAndSpawn');
  assert.equal(reactSys.commandParam, 'cmds');
  assert.deepEqual(reactSys.withComponents, ['Alive']);
  assert.deepEqual(reactSys.withoutComponents, ['Dead']);
  assert.deepEqual(reactSys.changedComponents, ['Config']);

  const fromSrc = extractEcsFromTsSource(src);
  assert.equal(fromSrc.systems.find((s) => s.name === 'reactAndSpawn').commandParam, 'cmds');
  assert.deepEqual(fromSrc.systems.find((s) => s.name === 'moveLiving').withComponents, ['Alive']);
  assert.deepEqual(fromSrc.systems.find((s) => s.name === 'moveLiving').withoutComponents, ['Dead']);

  // 2. Conflict graph:
  //    - moveLiving (`With<Alive>`) + tickAlive (`Write<Alive>`) -> ZERO conflict edges!
  //    - updateConfig (`Write<Config>`) + reactAndSpawn (`Changed<Config>`) -> conflict on Config!
  //    - moveLiving (`Write<Pos>`) + reactAndSpawn (`Write<Pos>`) -> conflict on Pos!
  const schemas = compileComponentSchemas(fromHir.components);
  const graph = analyzeQueryConflictGraph(fromHir.systems, schemas);
  assert.equal(
    graph.conflicts.some((c) => (c.left === 'moveLiving' && c.right === 'tickAlive') || (c.left === 'tickAlive' && c.right === 'moveLiving')),
    false,
    'With<Alive> must NOT introduce a spurious write conflict with Write<Alive>',
  );
  assert.ok(
    graph.waves[0].includes('moveLiving') && graph.waves[0].includes('tickAlive') && graph.waves[0].includes('updateConfig'),
    `moveLiving, tickAlive, and updateConfig should all execute concurrently in wave 0; got ${JSON.stringify(graph.waves)}`,
  );
  assert.ok(
    graph.waves[1].includes('reactAndSpawn'),
    `reactAndSpawn (Write<Pos>, Changed<Config>) must schedule in wave 1; got ${JSON.stringify(graph.waves)}`,
  );

  // 3. RF-01 .tmeta validation & sensitivity to With/Without/Changed filter changes
  const tmeta1 = emitEcsTmeta(schemas, graph);
  const v1 = validateTmetaArtifact(tmeta1.bytes);
  assert.equal(v1.payload.components.length, 5);
  assert.equal(v1.payload.queries.length, 4);

  const mutatedSystems = fromHir.systems.map((s) =>
    s.name === 'moveLiving' ? { ...s, withoutComponents: [] } : s,
  );
  const graph2 = analyzeQueryConflictGraph(mutatedSystems, schemas);
  const tmeta2 = emitEcsTmeta(schemas, graph2);
  assert.notEqual(
    v1.payload.reflectionDigest,
    validateTmetaArtifact(tmeta2.bytes).payload.reflectionDigest,
    'Mutating Without<T> filter MUST change RF-01 reflectionDigest',
  );

  // 4. Core IR (`--tsfg-unified-v1 --emit=bytecode`) verifies and lowers full E5 HIR including `ecs_cmd` + `new Pos()`
  const coreIrExe = resolveCoreIrExe();
  if (coreIrExe && existsSync(coreIrExe)) {
    const outDir = path.join(resolveTempDir('e5-core-ir'), `bc_${Date.now()}`);
    await mkdir(outDir, { recursive: true });
    try {
      const tbcPath = path.join(outDir, 'e5.tbc');
      const tmetaPath = path.join(outDir, 'e5.tmeta.json');
      const cir = spawnSync(
        coreIrExe,
        ['--tsfg-unified-v1', '--emit=bytecode', `--out=${tbcPath}`, `--out-meta=${tmetaPath}`],
        { input: raw, encoding: 'utf8', windowsHide: true, maxBuffer: 32 * 1024 * 1024 },
      );
      assert.equal(cir.status, 0, `tsfg-core-ir --emit=bytecode failed:\n${cir.stderr}`);
      assert.ok(existsSync(tbcPath));
      assert.ok(existsSync(tmetaPath));
      const { readFile } = await import('node:fs/promises');
      const utmeta = JSON.parse(await readFile(tmetaPath, 'utf8'));
      const sysMeta = utmeta.ecsSystems.find((s) => s.name === 'reactAndSpawn');
      assert.equal(sysMeta.commandParam, 'cmds');
      assert.equal(sysMeta.withComponents[0].component, 'Alive');
      assert.equal(sysMeta.withoutComponents[0].component, 'Dead');
      assert.equal(sysMeta.changedComponents[0].component, 'Config');
    } finally {
      await rm(outDir, { recursive: true, force: true });
    }
  }
});

test('E5 Live --serve RPC: With/Without filtering, Changed<T> 100% steady-frame skip & S3 .tmeta tweak wake-up', async () => {
  const workDir = path.join(resolveTempDir('e5-serve-changed'), `rpc_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  const session = new TsLiveHotReloadSession({ workDir: path.join(workDir, 'sess') });

  try {
    const ready = await session.start('export function noop(x: i32): i32 { return x; }\n');
    assert.equal(ready.status, 'ready');

    const reg = await session.registerEcsComponents([
      { name: 'Pos', fields: [{ name: 'x', type: 'f32' }] },
      { name: 'Alive', fields: [{ name: 'hp', type: 'i32' }] },
      { name: 'Dead', fields: [{ name: 'code', type: 'u8' }] },
      { name: 'Config', fields: [{ name: 'boost', type: 'f32' }, { name: 'flags', type: 'u8' }] },
    ]);
    assert.equal(reg.ok, true, JSON.stringify(reg));

    // Spawn 128 Pos|Alive|Config (2 full chunks of 64), 32 Pos|Alive|Dead|Config, 32 Pos|Config
    const entities = [];
    for (let i = 0; i < 128; i++) {
      entities.push({ components: { Pos: { x: 10.0 }, Alive: { hp: 100 }, Config: { boost: 2.0, flags: 1 } } });
    }
    for (let i = 0; i < 32; i++) {
      entities.push({ components: { Pos: { x: 10.0 }, Alive: { hp: 0 }, Dead: { code: 1 }, Config: { boost: 2.0, flags: 1 } } });
    }
    for (let i = 0; i < 32; i++) {
      entities.push({ components: { Pos: { x: 10.0 }, Config: { boost: 2.0, flags: 1 } } });
    }
    const sp = await session.spawnEcsEntities({ entities });
    assert.equal(sp.ok, true);
    assert.equal(sp.liveCount, 192);

    const filteredChangedSys = [
      {
        name: 'apply_boost_filtered',
        accesses: [
          { component: 'Pos', access: 'write' },
          { component: 'Config', access: 'read' },
        ],
        withComponents: ['Alive'],
        withoutComponents: ['Dead'],
        changedComponents: ['Config'],
        ops: [{ kind: 'f32_add', dst: [0, 0], a: [0, 0], b: [1, 0] }],
      },
    ];

    // Frame 1: processes ONLY the 2 Pos|Alive|Config chunks (128 entities)
    const step1 = await session.stepEcsSystems({ systems: filteredChangedSys, steps: 1, workers: 4 });
    assert.equal(step1.ok, true, JSON.stringify(step1));
    assert.equal(step1.chunksProcessed, 2);
    assert.equal(step1.chunksSkippedUnchanged, 0);

    const insp1 = await session.inspectEcsEntities({
      entities: [sp.entities[0], sp.entities[70], sp.entities[130], sp.entities[165]],
    });
    assert.equal(insp1.soaPackedBitExact, true);
    assert.equal(insp1.entities[0].components.Pos.fields.x, 12.0); // chunk 0 Alive & !Dead
    assert.equal(insp1.entities[1].components.Pos.fields.x, 12.0); // chunk 1 Alive & !Dead
    assert.equal(insp1.entities[2].components.Pos.fields.x, 10.0); // Dead -> excluded by Without<Dead>!
    assert.equal(insp1.entities[3].components.Pos.fields.x, 10.0); // No Alive -> excluded by With<Alive>!

    // Frame 2: steady frame -> 100% of unchanged chunks skipped!
    const step2 = await session.stepEcsSystems({ systems: filteredChangedSys, steps: 1, workers: 4 });
    assert.equal(step2.ok, true);
    assert.equal(step2.chunksProcessed, 0);
    assert.equal(step2.chunksSkippedUnchanged, 2);

    // Rolled-back S3 tweak MUST NOT trigger Changed<Config>
    const badTw = await session.applyTmetaTweak({
      tweaks: [
        { entity: sp.entities[0], component: 'Config', field: 'boost', value: 7.0 },
        { entity: sp.entities[0], component: 'Config', field: 'flags', value: 300 },
      ],
    });
    assert.equal(badTw.ok, false);
    assert.equal(badTw.code, 'r09-tweak-type-range');

    const step3 = await session.stepEcsSystems({ systems: filteredChangedSys, steps: 1, workers: 4 });
    assert.equal(step3.chunksProcessed, 0);
    assert.equal(step3.chunksSkippedUnchanged, 2);

    // Valid S3 tweak on entity 0 (in chunk 0 ONLY) -> next frame hits ONLY chunk 0 (skips chunk 1)!
    const goodTw = await session.applyTmetaTweak({
      tweaks: [{ entity: sp.entities[0], component: 'Config', field: 'boost', value: 7.0 }],
    });
    assert.equal(goodTw.ok, true, JSON.stringify(goodTw));

    const step4 = await session.stepEcsSystems({ systems: filteredChangedSys, steps: 1, workers: 4 });
    assert.equal(step4.ok, true);
    assert.equal(step4.chunksProcessed, 1);
    assert.equal(step4.chunksSkippedUnchanged, 1);

    const insp4 = await session.inspectEcsEntities({ entities: [sp.entities[0], sp.entities[70]] });
    assert.equal(insp4.soaPackedBitExact, true);
    assert.equal(insp4.entities[0].components.Pos.fields.x, 19.0); // 12 + 7
    assert.equal(insp4.entities[1].components.Pos.fields.x, 12.0); // chunk 1 untouched!
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('E5 Zig Unit Suite (1-thread vs 8-thread 100-frame CommandBuffer SHA-256 + Stale Handles) & Manifest CLI Determinism', async () => {
  const zigEnv = resolveZigCacheEnv();
  // 1. Run full Zig ECS test suite including `tests-e5.zig` (100-frame 1T vs 8T CommandBuffer + stale handle rejection)
  const zigTest = spawnSync(ZIG, ['test', path.join(REPO_ROOT, 'runtime', 'ecs-jobs.zig')], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    env: zigEnv,
    maxBuffer: 16 * 1024 * 1024,
  });
  assert.equal(zigTest.status, 0, `zig test runtime/ecs-jobs.zig failed:\n${zigTest.stdout}\n${zigTest.stderr}`);

  // 2. Build fresh ecs-cli into temp dir and verify Manifest CLI filtered query + 1T vs 8T SHA-256 digest
  const outDir = path.join(resolveTempDir('e5-ecs-cli'), `bin_${Date.now()}`);
  await mkdir(outDir, { recursive: true });
  try {
    const cliExe = path.join(outDir, 'tsfg-e5-ecs-cli.exe');
    const build = spawnSync(
      ZIG,
      ['build-exe', '-O', 'ReleaseSafe', path.join(REPO_ROOT, 'runtime', 'ecs-cli.zig'), `-femit-bin=${cliExe}`],
      { cwd: REPO_ROOT, encoding: 'utf8', env: zigEnv, maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(build.status, 0, `zig build-exe ecs-cli.zig failed:\n${build.stderr}`);

    const entities = [];
    for (let i = 0; i < 256; i++) {
      const comps = {
        Pos: { x: i * 1.0 },
        Vel: { vx: 2.0 },
        Config: { gain: 0.5 },
      };
      if ((i % 2) === 0) comps.Alive = { flag: 1 };
      if ((i % 4) === 0) comps.Dead = { code: 1 };
      entities.push({ components: comps });
    }
    const manifest = {
      steps: 4,
      verifySnapshot: true,
      components: [
        { name: 'Pos', fields: [{ name: 'x', kind: 'f32' }] },
        { name: 'Vel', fields: [{ name: 'vx', kind: 'f32' }] },
        { name: 'Alive', fields: [{ name: 'flag', kind: 'u8' }] },
        { name: 'Dead', fields: [{ name: 'code', kind: 'u8' }] },
        { name: 'Config', fields: [{ name: 'gain', kind: 'f32' }] },
      ],
      entities,
      systems: [
        {
          name: 'move_filtered',
          accesses: [{ component: 'Pos', access: 'write' }, { component: 'Vel', access: 'read' }],
          withComponents: ['Alive'],
          withoutComponents: ['Dead'],
          paramsF32: [0.5],
          ops: [{ kind: 'f32_scale_add', dst: [0, 0], a: [1, 0], param: 0 }],
        },
        {
          name: 'changed_once',
          accesses: [{ component: 'Pos', access: 'write' }, { component: 'Config', access: 'read' }],
          withComponents: ['Alive'],
          withoutComponents: ['Dead'],
          changedComponents: ['Config'],
          ops: [{ kind: 'f32_add', dst: [0, 0], a: [0, 0], b: [1, 0] }],
        },
      ],
    };

    const run1 = spawnSync(cliExe, ['--manifest-stdin'], {
      input: JSON.stringify({ ...manifest, workers: 1, deterministic: true }),
      encoding: 'utf8',
      env: zigEnv,
    });
    assert.equal(run1.status, 0, run1.stderr);
    const out1 = JSON.parse(run1.stdout.trim());

    const run8 = spawnSync(cliExe, ['--manifest-stdin'], {
      input: JSON.stringify({ ...manifest, workers: 8, deterministic: false }),
      encoding: 'utf8',
      env: zigEnv,
    });
    assert.equal(run8.status, 0, run8.stderr);
    const out8 = JSON.parse(run8.stdout.trim());

    assert.equal(out1.worldDigestSha256, out8.worldDigestSha256);
    assert.equal(out1.soaPackedMismatches, 0);
    assert.equal(out8.soaPackedMismatches, 0);
    assert.equal(out1.chunksSkippedUnchanged, 3); // 1 chunk of 64 Alive&!Dead entities skipped on steps 2, 3, 4!
    assert.equal(out8.chunksSkippedUnchanged, 3);
    // Entity 2 (Alive & !Dead): 2.0 + 4 * (2.0 * 0.5) + 1 * 0.5 = 6.5 (changed_once ran ONLY on step 1!)
    assert.equal(out1.entities[2].components.Pos.x, 6.5);
    // Entity 0 (Alive & Dead): excluded by Without<Dead> -> untouched (0.0)
    assert.equal(out1.entities[0].components.Pos.x, 0.0);
    // Entity 1 (no Alive): excluded by With<Alive> -> untouched (1.0)
    assert.equal(out1.entities[1].components.Pos.x, 1.0);
  } finally {
    await rm(outDir, { recursive: true, force: true });
  }
});

test('E5 Negative Tests: r10-cmdbuf-escape & r10-component-nonvalue rejected on tsfg-frontend, tsfg-lsp & ecs-query-compiler', () => {
  const escapeCases = [
    {
      name: 'return CommandBuffer',
      code: `${E5_HEADER}
@system
export function badReturn(q: Query<[Read<Pos>]>, cmds: CommandBuffer): unknown {
  for (const [p] of q) { void p.x; }
  return cmds;
}
`,
    },
    {
      name: 'outer variable assignment',
      code: `${E5_HEADER}
@system
export function badOuter(q: Query<[Read<Pos>]>, cmds: CommandBuffer): void {
  let leaked: unknown = null;
  for (const [p] of q) {
    leaked = cmds;
    void p.x;
  }
  void leaked;
}
`,
    },
    {
      name: 'closure capture',
      code: `${E5_HEADER}
@system
export function badClosure(q: Query<[Read<Pos>]>, cmds: CommandBuffer): void {
  for (const [p] of q) {
    const f = (): void => { const e = cmds.spawn(new Pos()); cmds.despawn(e); };
    f();
    void p.x;
  }
}
`,
    },
    {
      name: 'non-@system helper parameter',
      code: `${E5_HEADER}
export function helper(c: CommandBuffer): void {
  void c;
}
`,
    },
  ];

  const nonValueCases = [
    {
      name: 'With<NonComponent>',
      code: `${E5_HEADER}
export class ManagedTag { label: string = "bad"; }
@system
export function badWith(q: Query<[Read<Pos>, With<ManagedTag>]>): void {
  for (const [p] of q) { void p.x; }
}
`,
    },
    {
      name: 'Without<NonComponent>',
      code: `${E5_HEADER}
export class ManagedTag { label: string = "bad"; }
@system
export function badWithout(q: Query<[Read<Pos>, Without<ManagedTag>]>): void {
  for (const [p] of q) { void p.x; }
}
`,
    },
    {
      name: 'Changed<NonComponent>',
      code: `${E5_HEADER}
export class ManagedCfg { label: string = "bad"; }
@system
export function badChanged(q: Query<[Read<Pos>, Changed<ManagedCfg>]>): void {
  for (const [p] of q) { void p.x; }
}
`,
    },
  ];

  const lsp = new TsfgLspServer();
  try {
    lsp.handleMessage({ id: 1, jsonrpc: '2.0', method: 'initialize', params: {} });

    for (let i = 0; i < escapeCases.length; i++) {
      const tc = escapeCases[i];
      const { parsed } = runFrontendHir(tc.code);
      assert.equal(parsed.status, 'error', `[${tc.name}] expected tsfg-frontend error`);
      assert.ok(
        (parsed.diagnostics ?? []).some((d) => d.code === 'r10-cmdbuf-escape'),
        `[${tc.name}] expected r10-cmdbuf-escape from tsfg-frontend, got ${JSON.stringify(parsed.diagnostics)}`,
      );
      const open = lsp.handleMessage({
        jsonrpc: '2.0',
        method: 'textDocument/didOpen',
        params: { textDocument: { uri: `file:///ecs/cmd_esc_${i}.ts`, text: tc.code } },
      });
      assert.ok(
        (open.params?.diagnostics ?? []).some((d) => d.code === 'r10-cmdbuf-escape'),
        `[${tc.name}] expected r10-cmdbuf-escape from tsfg-lsp, got ${JSON.stringify(open.params?.diagnostics)}`,
      );
    }

    for (let i = 0; i < nonValueCases.length; i++) {
      const tc = nonValueCases[i];
      const { parsed } = runFrontendHir(tc.code);
      assert.equal(parsed.status, 'error', `[${tc.name}] expected tsfg-frontend error`);
      assert.ok(
        (parsed.diagnostics ?? []).some((d) => d.code === 'r10-component-nonvalue'),
        `[${tc.name}] expected r10-component-nonvalue from tsfg-frontend, got ${JSON.stringify(parsed.diagnostics)}`,
      );
      const open = lsp.handleMessage({
        jsonrpc: '2.0',
        method: 'textDocument/didOpen',
        params: { textDocument: { uri: `file:///ecs/nonval_${i}.ts`, text: tc.code } },
      });
      assert.ok(
        (open.params?.diagnostics ?? []).some((d) => d.code === 'r10-component-nonvalue'),
        `[${tc.name}] expected r10-component-nonvalue from tsfg-lsp, got ${JSON.stringify(open.params?.diagnostics)}`,
      );
    }
  } finally {
    lsp.close();
  }

  // Also verify HIR-level `validateHirCommandBufferNonEscape` directly in `ecs-query-compiler.mjs`
  const syntheticEscapeHir = {
    functions: [
      {
        id: 'fn:/src/e5.ts:bad',
        name: 'bad',
        kind: 'ecs_system',
        params: [{ name: 'cmds', type: 'CommandBuffer' }],
        ecsSystem: { name: 'bad', commandParam: 'cmds', accesses: [] },
        body: [{ kind: 'return', expr: { kind: 'local', name: 'cmds' } }],
      },
    ],
  };
  assert.equal(checkHirCommandBufferNonEscape(syntheticEscapeHir).length, 1);
  assert.throws(() => validateHirCommandBufferNonEscape(syntheticEscapeHir), /r10-cmdbuf-escape/);
});
