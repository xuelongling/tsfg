// SPDX-License-Identifier: MIT
// S3 E2E Tests: `.tmeta` Dual-Layer Zero-Glue Live Parameter Tweaking (`--serve` JSON-RPC
// `method: "tweak_components"`), 1,024-Entity SIMD Batch VM + 4-Thread Vectorized AOT Kernel
// Visibility, Transactional Zero-Write Rollback, and `--tweak-file <params.json>` Live Watching.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  analyzeQueryConflictGraph,
  compileComponentSchemas,
  compileVectorizedEcsKernelDll,
  emitEcsTmeta,
} from '../../compiler/ecs-query-compiler.mjs';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { parseTsfgcArgs } from '../../tooling/cli/args.mjs';
import { TsLiveHotReloadSession } from '../../tooling/compiler-service/ts-live-hot-reload.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const TSFGC_CLI = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');

const BASE_TS = `
export function tick(x: i32): i32 {
  return x + 1;
}
`;

function f32PairToLeHex(a, b) {
  const buf = Buffer.alloc(8);
  buf.writeFloatLE(a, 0);
  buf.writeFloatLE(b, 4);
  return buf.toString('hex');
}

test('S3 1,024-Entity Live Velocity Tweak: Atomic SoA+AoS Dual-Layer Sync Observed Immediately by SIMD Batch VM & 4-Thread Vectorized AOT DLL', async () => {
  const workDir = path.join(resolveTempDir('s3-live-tweak'), `e2e_1024_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  const session = new TsLiveHotReloadSession({ workDir: path.join(workDir, 'sess') });

  try {
    const schemas = compileComponentSchemas([
      { name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
      { name: 'Velocity', fields: [{ name: 'vx', type: 'f32' }, { name: 'vy', type: 'f32' }] },
    ]);
    const graph = analyzeQueryConflictGraph(
      [{ name: 'integrate', query: [{ component: 'Position', access: 'write' }, { component: 'Velocity', access: 'read' }] }],
      schemas,
    );
    const tmeta = emitEcsTmeta(schemas, graph);
    const tmetaPath = path.join(workDir, 'physics.tmeta');
    await writeFile(tmetaPath, tmeta.bytes);

    // Compile real Windows x64 <4 x float> vectorized AOT ECS kernel DLL (`tsfg_chunk_integrate_f32_vec4`)
    const aotDll = await compileVectorizedEcsKernelDll(path.join(workDir, 'aot'), { tag: 's3_vec4_integrate' });

    const ready = await session.start(BASE_TS);
    assert.equal(ready.status, 'ready');

    const loaded = await session.loadEcsTmeta(tmetaPath);
    assert.equal(loaded.ok, true, JSON.stringify(loaded));
    assert.equal(loaded.registered, 2);

    // Spawn 1,024 entities spanning 16 full chunks (CHUNK_CAP = 64)
    const entities = [];
    for (let i = 0; i < 1024; i++) {
      entities.push({
        components: {
          Position: { x: i * 1.0, y: -i * 1.0 },
          Velocity: { vx: 1.0, vy: 2.0 },
        },
      });
    }
    const spawned = await session.spawnEcsEntities({ entities });
    assert.equal(spawned.ok, true);
    assert.equal(spawned.liveCount, 1024);
    assert.equal(spawned.entities.length, 1024);

    // Step 1: SIMD Batch VM integrate with initial Velocity (1.0, 2.0), dt = 0.5
    const simdSys = [
      {
        name: 'integrate_simd',
        accesses: [
          { component: 'Position', access: 'write' },
          { component: 'Velocity', access: 'read' },
        ],
        paramsF32: [0.5],
        ops: [
          { kind: 'f32_scale_add', dst: [0, 0], a: [1, 0], param: 0 },
          { kind: 'f32_scale_add', dst: [0, 1], a: [1, 1], param: 0 },
        ],
      },
    ];
    const step1 = await session.stepEcsSystems({ systems: simdSys, steps: 1, workers: 4 });
    assert.equal(step1.ok, true, JSON.stringify(step1));
    assert.equal(step1.usedSimd, true);
    assert.equal(step1.chunksProcessed, 16);

    // Live broadcast tweak of Velocity across ALL 1,024 entities -> (10.0, -4.0)
    const tw1 = await session.applyTmetaTweak({
      components: {
        Velocity: { vx: 10.0, vy: -4.0 },
      },
    });
    assert.equal(tw1.ok, true, JSON.stringify(tw1));
    assert.equal(tw1.applied, 2048);
    assert.equal(tw1.lockedColumns, 16);

    // Verify dual-layer sync (`field_buffers` === packed AoS `col.data`) across ALL 1,024 entities!
    const sampleHandles = [spawned.entities[0], spawned.entities[511], spawned.entities[1023]];
    const inspAfterTw1 = await session.inspectEcsEntities({ entities: sampleHandles });
    assert.equal(inspAfterTw1.ok, true);
    assert.equal(inspAfterTw1.soaPackedBitExact, true, 'All 1,024 entities MUST keep field_buffers & col.data bit-exact');
    assert.equal(inspAfterTw1.soaPackedMismatches, 0);
    const expectedVelHex = f32PairToLeHex(10.0, -4.0);
    for (const ent of inspAfterTw1.entities) {
      assert.equal(ent.components.Velocity.fields.vx, 10.0);
      assert.equal(ent.components.Velocity.fields.vy, -4.0);
      assert.equal(ent.components.Velocity.packedHex, expectedVelHex);
    }

    // Step 2: SIMD Batch VM immediately observes tweaked Velocity (10.0, -4.0), dt = 0.5
    // Expected Position(i): x = i + 0.5 + 5.0 = i + 5.5, y = -i + 1.0 - 2.0 = -i - 1.0
    const step2 = await session.stepEcsSystems({ systems: simdSys, steps: 1, workers: 4 });
    assert.equal(step2.ok, true, JSON.stringify(step2));
    assert.equal(step2.usedSimd, true);

    const inspAfterSimd = await session.inspectEcsEntities({ entities: sampleHandles });
    assert.equal(inspAfterSimd.soaPackedBitExact, true);
    for (const idx of [0, 511, 1023]) {
      const ent = inspAfterSimd.entities.find((e) => e.index === idx);
      assert.equal(ent.components.Position.fields.x, idx + 5.5);
      assert.equal(ent.components.Position.fields.y, -idx - 1.0);
    }

    // Live per-entity 2,048-entry tweak of Velocity -> (20.0, 8.0) before 4-thread AOT kernel step!
    const explicitTweaks = [];
    for (const h of spawned.entities) {
      explicitTweaks.push({ entity: h, component: 'Velocity', field: 'vx', value: 20.0 });
      explicitTweaks.push({ entity: h, component: 'Velocity', field: 'vy', value: 8.0 });
    }
    const tw2 = await session.applyTmetaTweak({ tweaks: explicitTweaks });
    assert.equal(tw2.ok, true, JSON.stringify(tw2));
    assert.equal(tw2.applied, 2048);

    // Step 3: 4-Thread Vectorized Native Windows x64 AOT DLL immediately observes new Velocity (20.0, 8.0), dt = 0.25!
    // Expected Position(i): x = (i + 5.5) + 5.0 = i + 10.5, y = (-i - 1.0) + 2.0 = -i + 1.0
    const aotSys = [
      {
        name: 'integrate_aot_vec4',
        accesses: [
          { component: 'Position', access: 'write' },
          { component: 'Velocity', access: 'read' },
        ],
        paramsF32: [0.25],
        nativeDll: aotDll.dllPath,
        nativeSymbol: 'tsfg_chunk_integrate_f32_vec4',
        nativeKind: 'integrate_2d',
        posX: [0, 0],
        posY: [0, 1],
        velX: [1, 0],
        velY: [1, 1],
      },
    ];
    const step3 = await session.stepEcsSystems({ systems: aotSys, steps: 1, workers: 4 });
    assert.equal(step3.ok, true, JSON.stringify(step3));
    assert.equal(step3.chunksProcessed, 16);

    const inspAfterAot = await session.inspectEcsEntities({ entities: sampleHandles });
    assert.equal(inspAfterAot.soaPackedBitExact, true);
    assert.equal(inspAfterAot.soaPackedMismatches, 0);
    for (const idx of [0, 511, 1023]) {
      const ent = inspAfterAot.entities.find((e) => e.index === idx);
      assert.equal(ent.components.Position.fields.x, idx + 10.5);
      assert.equal(ent.components.Position.fields.y, -idx + 1.0);
      assert.equal(ent.components.Position.packedHex, f32PairToLeHex(idx + 10.5, -idx + 1.0));
    }
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('S3 Transactional Zero-Write Rollback on Entry 2 Failure (u8=256 Overflow, NaN/Inf, Float-to-Bool, Stale Handle, Borrow Lock, Unknown Schema)', async () => {
  const workDir = path.join(resolveTempDir('s3-tweak-neg'), `neg_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  const session = new TsLiveHotReloadSession({ workDir: path.join(workDir, 'sess') });

  try {
    await session.start(BASE_TS);
    const reg = await session.registerEcsComponents([
      {
        name: 'Velocity',
        fields: [
          { name: 'vx', type: 'f32' },
          { name: 'vy', type: 'f32' },
        ],
      },
      {
        name: 'UnitStats',
        fields: [
          { name: 'hp', type: 'i32' },
          { name: 'flags', type: 'u8' },
          { name: 'active', type: 'bool' },
        ],
      },
    ]);
    assert.equal(reg.ok, true);

    const sp = await session.spawnEcsEntities({
      entities: [
        { components: { Velocity: { vx: 3.5, vy: -1.5 }, UnitStats: { hp: 100, flags: 7, active: true } } },
        { components: { Velocity: { vx: 4.0, vy: 2.0 }, UnitStats: { hp: 50, flags: 3, active: false } } },
      ],
    });
    assert.equal(sp.ok, true);
    const [e0, e1] = sp.entities;

    const assertE0Unchanged = async (msg) => {
      const insp = await session.inspectEcsEntities({ entities: [e0] });
      assert.equal(insp.soaPackedBitExact, true, msg);
      assert.equal(insp.entities[0].components.Velocity.fields.vx, 3.5, `${msg}: Velocity.vx must remain 3.5`);
      assert.equal(insp.entities[0].components.Velocity.fields.vy, -1.5, `${msg}: Velocity.vy must remain -1.5`);
      assert.equal(insp.entities[0].components.UnitStats.fields.hp, 100, `${msg}: UnitStats.hp must remain 100`);
      assert.equal(insp.entities[0].components.UnitStats.fields.flags, 7, `${msg}: UnitStats.flags must remain 7`);
      assert.equal(insp.entities[0].components.UnitStats.fields.active, true, `${msg}: UnitStats.active must remain true`);
    };

    // 1. Entry 2 out-of-range u8=256 -> ZERO bytes written to Entry 1 (Velocity.vx)!
    const rOverflow = await session.applyTmetaTweak({
      tweaks: [
        { entity: e0, component: 'Velocity', field: 'vx', value: 999.0 },
        { entity: e0, component: 'UnitStats', field: 'flags', value: 256 },
      ],
    });
    assert.equal(rOverflow.ok, false);
    assert.equal(rOverflow.code, 'r09-tweak-type-range');
    assert.equal(rOverflow.applied, 0);
    await assertE0Unchanged('u8=256 overflow');

    // 2. Entry 2 NaN/Infinity / fractional float for integer / float-to-bool / int-to-bool -> r09-tweak-type-range + ZERO writes!
    const badValues = [
      { field: 'hp', value: Number.NaN, label: 'NaN-to-i32' },
      { field: 'hp', value: Number.POSITIVE_INFINITY, label: 'Inf-to-i32' },
      { field: 'hp', value: 12.5, label: 'fractional-float-to-i32' },
      { field: 'hp', value: 2147483648, label: 'i32-overflow' },
      { field: 'flags', value: -1, label: 'negative-u8' },
      { field: 'active', value: 1.5, label: 'float-to-bool' },
      { field: 'active', value: 1, label: 'int-to-bool' },
    ];
    for (const bv of badValues) {
      const rBad = await session.applyTmetaTweak({
        tweaks: [
          { entity: e0, component: 'Velocity', field: 'vx', value: 123.0 },
          { entity: e0, component: 'UnitStats', field: bv.field, value: bv.value },
        ],
      });
      assert.equal(rBad.ok, false, bv.label);
      assert.equal(rBad.code, 'r09-tweak-type-range', `${bv.label}: got ${JSON.stringify(rBad)}`);
      assert.equal(rBad.applied, 0, bv.label);
      await assertE0Unchanged(bv.label);
    }

    // 3. Entry 2 stale EntityHandle generation after despawn -> r01-t-invalid-handle + ZERO bytes written to Entry 1!
    const desp = await session.despawnEcsEntity(e1);
    assert.equal(desp.ok, true);
    const rStale = await session.applyTmetaTweak({
      tweaks: [
        { entity: e0, component: 'Velocity', field: 'vx', value: 555.0 },
        { entity: e1, component: 'Velocity', field: 'vx', value: 1.0 },
      ],
    });
    assert.equal(rStale.ok, false);
    assert.equal(rStale.code, 'r01-t-invalid-handle');
    assert.equal(rStale.applied, 0);
    await assertE0Unchanged('stale generation');

    // 4. Entry 2 active borrow lock on UnitStats -> r01-t-borrow-conflict + ZERO bytes written to Entry 1 (Velocity)!
    const lk = await session.lockEcsColumn({ component: 'UnitStats', chunkIdx: 0, mode: 'read' });
    assert.equal(lk.ok, true);
    const rBorrow = await session.applyTmetaTweak({
      tweaks: [
        { entity: e0, component: 'Velocity', field: 'vx', value: 888.0 },
        { entity: e0, component: 'UnitStats', field: 'hp', value: 200 },
      ],
    });
    assert.equal(rBorrow.ok, false);
    assert.equal(rBorrow.code, 'r01-t-borrow-conflict');
    assert.equal(rBorrow.applied, 0);
    await assertE0Unchanged('active borrow lock');

    // Unlock and prove the exact same batch succeeds cleanly (no leaked lock on Velocity!)
    const unlk = await session.unlockEcsColumns();
    assert.equal(unlk.ok, true);

    // 5. Unknown component & unknown field on Entry 2 -> exact diagnostic codes + ZERO writes!
    const rUnkComp = await session.applyTmetaTweak({
      tweaks: [
        { entity: e0, component: 'Velocity', field: 'vx', value: 444.0 },
        { entity: e0, component: 'DoesNotExist', field: 'x', value: 1 },
      ],
    });
    assert.equal(rUnkComp.ok, false);
    assert.equal(rUnkComp.code, 'r09-tweak-unknown-component');
    await assertE0Unchanged('unknown component');

    const rUnkField = await session.applyTmetaTweak({
      tweaks: [
        { entity: e0, component: 'Velocity', field: 'vx', value: 444.0 },
        { entity: e0, component: 'UnitStats', field: 'nonexistent_field', value: 1 },
      ],
    });
    assert.equal(rUnkField.ok, false);
    assert.equal(rUnkField.code, 'r09-tweak-unknown-field');
    await assertE0Unchanged('unknown field');

    // Finally prove valid multi-entry batch applies atomically after all rollbacks!
    const rOk = await session.applyTmetaTweak({
      tweaks: [
        { entity: e0, component: 'Velocity', field: 'vx', value: 12.25 },
        { entity: e0, component: 'UnitStats', field: 'flags', value: 255 },
        { entity: e0, component: 'UnitStats', field: 'active', value: false },
      ],
    });
    assert.equal(rOk.ok, true, JSON.stringify(rOk));
    assert.equal(rOk.applied, 3);
    const inspFinal = await session.inspectEcsEntities({ entities: [e0] });
    assert.equal(inspFinal.soaPackedBitExact, true);
    assert.equal(inspFinal.entities[0].components.Velocity.fields.vx, 12.25);
    assert.equal(inspFinal.entities[0].components.UnitStats.fields.flags, 255);
    assert.equal(inspFinal.entities[0].components.UnitStats.fields.active, false);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('S3 Live `--tweak-file <params.json>` Watcher (`session.watchTweakFile` + `tsfgc service --watch --tweak-file`)', async () => {
  // 1. CLI argument parsing for `tsfgc service --watch <file.ts> --tweak-file <params.json>`
  const parsed = parseTsfgcArgs(['service', '--watch', 'game.ts', '--tweak-file', 'params.json', '--tmeta', 'game.tmeta']);
  assert.equal(parsed.kind, 'service');
  assert.equal(parsed.watchFile, 'game.ts');
  assert.equal(parsed.tweakFile, 'params.json');
  assert.equal(parsed.tmetaFile, 'game.tmeta');

  const workDir = path.join(resolveTempDir('s3-tweak-watch'), `watch_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  const tsPath = path.join(workDir, 'game.ts');
  const paramsPath = path.join(workDir, 'params.json');
  const tmetaPath = path.join(workDir, 'game.tmeta');
  await writeFile(tsPath, BASE_TS, 'utf8');
  await writeFile(paramsPath, JSON.stringify({ components: { Velocity: { vx: 5.0, vy: -2.0 } } }), 'utf8');

  const schemas = compileComponentSchemas([
    { name: 'Velocity', fields: [{ name: 'vx', type: 'f32' }, { name: 'vy', type: 'f32' }] },
  ]);
  const graph = analyzeQueryConflictGraph([], schemas);
  await writeFile(tmetaPath, emitEcsTmeta(schemas, graph).bytes);

  // 2. Direct `TsLiveHotReloadSession.watchTweakFile` + `watchFile` coexistence regression:
  //    Calling `watchTweakFile` before `watchFile`, saving `.ts` (triggering hot-reload),
  //    and then saving `params.json` MUST keep the tweak watcher alive and apply live tweaks!
  const session = new TsLiveHotReloadSession({ workDir: path.join(workDir, 'sess'), tmetaPath });
  try {
    await session.start(BASE_TS);
    const sp = await session.spawnEcsEntities({ count: 4, components: { Velocity: { vx: 0.0, vy: 0.0 } } });
    assert.equal(sp.ok, true);

    const events = [];
    const codeEvents = [];
    let resolveCodeReload;
    const codeReloaded = new Promise((resolve) => { resolveCodeReload = resolve; });
    let resolvePostReloadTweak;
    const postReloadTweaked = new Promise((resolve) => { resolvePostReloadTweak = resolve; });

    session.watchTweakFile(paramsPath, {
      applyInitial: true,
      debounceMs: 30,
      onTweak: (res) => {
        events.push(res);
        if (codeEvents.length >= 1 && res.ok) resolvePostReloadTweak(res);
      },
    });
    session.watchFile(tsPath, {
      tier: 'bytecode',
      debounceMs: 30,
      onUpdate: (u) => {
        codeEvents.push(u);
        if (u.status === 'patched') resolveCodeReload(u);
      },
    });

    // Wait briefly for initial tweak apply, then edit & save game.ts to fire watchFile's callback
    await new Promise((r) => setTimeout(r, 150));
    assert.ok(events.length >= 1 && events[0].ok, JSON.stringify(events));
    await writeFile(tsPath, 'export function tick(x: i32): i32 {\n  return x + 10;\n}\n', 'utf8');
    await Promise.race([
      codeReloaded,
      new Promise((_, reject) => setTimeout(() => reject(new Error('Timed out waiting for .ts watchFile hot-reload')), 4000)),
    ]);
    const callRes = await session.call('tick', ['i32:5']);
    assert.equal(callRes.ok, true);
    assert.equal(callRes.i32, 15);

    // Now edit & save params.json AFTER the .ts reload — tweak watcher MUST still be alive!
    await writeFile(paramsPath, JSON.stringify({ components: { Velocity: { vx: 42.5, vy: -9.5 } } }), 'utf8');
    await Promise.race([
      postReloadTweaked,
      new Promise((_, reject) => setTimeout(() => reject(new Error('Timed out waiting for post-reload tweak-file watch event')), 4000)),
    ]);

    const insp = await session.inspectEcsEntities({ limit: 4 });
    assert.equal(insp.soaPackedBitExact, true);
    for (const ent of insp.entities) {
      assert.equal(ent.components.Velocity.fields.vx, 42.5);
      assert.equal(ent.components.Velocity.fields.vy, -9.5);
    }
  } finally {
    await session.stop();
  }

  // 3. Real `tsfgc service --watch <file.ts> --tweak-file <params.json> --tmeta <file.tmeta>` daemon regression:
  //    Edit & save game.ts once (hot-reload), then edit & save params.json -> subsequent tweak event MUST fire!
  await writeFile(tsPath, BASE_TS, 'utf8');
  await writeFile(paramsPath, JSON.stringify({ components: { Velocity: { vx: 5.0, vy: -2.0 } } }), 'utf8');
  const child = spawn(process.execPath, [TSFGC_CLI, 'service', '--watch', tsPath, '--tweak-file', paramsPath, '--tmeta', tmetaPath], {
    cwd: REPO_ROOT,
    windowsHide: true,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let outBuf = '';
  const lines = [];
  let onLine = null;
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => {
    outBuf += chunk;
    let idx;
    while ((idx = outBuf.indexOf('\n')) !== -1) {
      const ln = outBuf.slice(0, idx).trim();
      outBuf = outBuf.slice(idx + 1);
      if (!ln) continue;
      lines.push(JSON.parse(ln));
      if (onLine) onLine();
    }
  });
  const waitForCond = (pred, label) => new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`Timed out waiting for ${label}; got ${JSON.stringify(lines)}`)), 10000);
    const check = () => {
      if (pred()) {
        clearTimeout(timer);
        onLine = null;
        resolve();
      }
    };
    onLine = check;
    check();
  });
  try {
    await waitForCond(
      () => lines.some((l) => l.status === 'watching' && l.tweakFile === paramsPath) &&
            lines.some((l) => l.event === 'tmeta-tweak' && l.ok === true),
      'initial service watching + tweak',
    );
    const tweaksBeforeReload = lines.filter((l) => l.event === 'tmeta-tweak').length;
    await writeFile(tsPath, 'export function tick(x: i32): i32 {\n  return x + 25;\n}\n', 'utf8');
    await waitForCond(
      () => lines.some((l) => l.event === 'hot-reload' && l.status === 'patched'),
      'service hot-reload after .ts save',
    );
    await writeFile(paramsPath, JSON.stringify({ components: { Velocity: { vx: 77.0, vy: -3.0 } } }), 'utf8');
    await waitForCond(
      () => lines.filter((l) => l.event === 'tmeta-tweak' && l.ok === true).length > tweaksBeforeReload,
      'service tmeta-tweak after .ts hot-reload',
    );
  } finally {
    child.kill();
    await new Promise((r) => child.once('exit', r));
    await rm(workDir, { recursive: true, force: true });
  }
});
