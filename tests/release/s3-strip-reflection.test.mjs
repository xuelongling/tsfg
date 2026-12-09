// SPDX-License-Identifier: MIT
// S3 Release Tests: `--strip-reflection` / `"reflection": "stripped"` `.tmeta` & `.tpkg`
// Stripping, RF-01 Dual-Directory Byte-Exact Reproducibility, Zero Leaked Private Field
// Source Names, Query Execution via `componentId` + `fieldIndex`, and `r09-tweak-stripped-metadata`.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  bindQueryColumnsByIndex,
  compileComponentSchemas,
  analyzeQueryConflictGraph,
} from '../../compiler/ecs-query-compiler.mjs';
import {
  emitTmetaArtifact,
  emitTmetaToDirectory,
  validateTmetaArtifact,
} from '../../compiler/protocols.mjs';
import { effectHash, functionId, sha256, signatureHash } from '../../compiler/tsfg-identity.mjs';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { parseTsfgcArgs } from '../../tooling/cli/args.mjs';
import { buildTsfgProject, loadLocalPackage } from '../../tooling/project-and-pkg.mjs';
import { TsLiveHotReloadSession } from '../../tooling/compiler-service/ts-live-hot-reload.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const TSFGC_CLI = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');

test('S3 emitTmetaArtifact reflectionMode full vs stripped: preserves @abi & exports, strips internal names, satisfies 9-key tsfg.tmeta v1 & RF-01', async () => {
  const abiSchema = JSON.parse(await readFile(path.join(REPO_ROOT, 'contracts', 'tmeta.schema.json'), 'utf8'));
  const expectedPayloadKeys = [...abiSchema.payload].sort();

  const abiHash = sha256('s3-abi-hash');
  const staticSchema = sha256('s3-static-schema');
  const captureHash = sha256('s3-capture-empty');
  const expFnId = functionId('/src/game.ts', 'exportTick', 'i32', ['i32']);
  const privFnId1 = functionId('/src/game.ts', 'secretCalcForce', 'f32', ['f32']);
  const privFnId2 = functionId('/src/game.ts', 'privateDamageHelper', 'i32', ['i32']);

  const schemas = compileComponentSchemas([
    { name: 'AbiTransform', abi: true, fields: [{ name: 'worldX', type: 'f32' }, { name: 'worldY', type: 'f32' }] },
    { name: 'Velocity', fields: [{ name: 'secretLinearVx', type: 'f32' }, { name: 'secretLinearVy', type: 'f32' }] },
    { name: 'AiState', fields: [{ name: 'privateCooldown', type: 'i32' }, { name: 'internalMood', type: 'u8' }] },
  ]);
  const graph = analyzeQueryConflictGraph(
    [
      {
        name: 'integrate',
        query: [
          { component: 'AbiTransform', access: 'write' },
          { component: 'Velocity', access: 'read' },
        ],
      },
    ],
    schemas,
  );

  const spec = {
    abiHash,
    inputIdentity: sha256('s3-input-v1'),
    components: schemas.map((c) => c.name),
    types: schemas.map((c) => ({
      id: c.id,
      name: c.name,
      ...(c.abi ? { abi: true } : {}),
      size: c.size,
      align: c.align,
      fields: c.fields,
    })),
    queries: graph.systems.map((s) => ({
      name: s.name,
      reads: s.reads,
      writes: s.writes,
      conflictsWith: s.conflictsWith,
      queryTmetaDigest: sha256(JSON.stringify(s)),
    })),
    functions: [
      {
        functionId: expFnId,
        name: 'exportTick',
        exported: true,
        signatureHash: signatureHash('i32', ['i32']),
        effectHash: effectHash({}),
        captureLayoutHash: captureHash,
        staticSchemaHash: staticSchema,
      },
      {
        functionId: privFnId1,
        name: 'secretCalcForce',
        exported: false,
        signatureHash: signatureHash('f32', ['f32']),
        effectHash: effectHash({}),
        captureLayoutHash: captureHash,
        staticSchemaHash: staticSchema,
      },
      {
        functionId: privFnId2,
        name: 'privateDamageHelper',
        exported: false,
        signatureHash: signatureHash('i32', ['i32']),
        effectHash: effectHash({}),
        captureLayoutHash: captureHash,
        staticSchemaHash: staticSchema,
      },
    ],
  };

  const fullArt = emitTmetaArtifact(spec, { reflectionMode: 'full' });
  const strippedArt = emitTmetaArtifact(spec, { reflectionMode: 'stripped' });
  const fullVal = validateTmetaArtifact(fullArt.bytes, { abiHash });
  const stripVal = validateTmetaArtifact(strippedArt.bytes, { abiHash });

  // Exact 9 fixed payload keys preserved (ECP: none)
  assert.deepEqual(Object.keys(stripVal.payload).sort(), expectedPayloadKeys);
  assert.notEqual(fullVal.payload.reflectionDigest, stripVal.payload.reflectionDigest);

  // @abi type keeps original field names and is NOT marked stripped
  const abiType = stripVal.payload.types.find((t) => t.name === 'AbiTransform');
  assert.equal(abiType.stripped, undefined);
  assert.deepEqual(abiType.fields.map((f) => f.name), ['worldX', 'worldY']);

  // Non-@abi component types have fields normalized to f0..fN, marked stripped: true, physical layout preserved
  const velType = stripVal.payload.types.find((t) => t.name === 'Velocity');
  assert.equal(velType.stripped, true);
  assert.equal(velType.size, 8);
  assert.equal(velType.align, 4);
  assert.deepEqual(velType.fields.map((f) => ({ name: f.name, fieldIndex: f.fieldIndex, offset: f.offset, size: f.size, type: f.type })), [
    { name: 'f0', fieldIndex: 0, offset: 0, size: 4, type: 'f32' },
    { name: 'f1', fieldIndex: 1, offset: 4, size: 4, type: 'f32' },
  ]);

  const aiType = stripVal.payload.types.find((t) => t.name === 'AiState');
  assert.equal(aiType.stripped, true);
  assert.deepEqual(aiType.fields.map((f) => f.name), ['f0', 'f1']);

  // Exported function preserved; non-exported functions normalized to fn_<ordinal> keeping exact functionId & hashes
  const expFn = stripVal.payload.functions.find((f) => f.functionId === expFnId);
  assert.equal(expFn.name, 'exportTick');
  const priv1 = stripVal.payload.functions.find((f) => f.functionId === privFnId1);
  const priv2 = stripVal.payload.functions.find((f) => f.functionId === privFnId2);
  assert.match(priv1.name, /^fn_\d+$/);
  assert.match(priv2.name, /^fn_\d+$/);
  assert.notEqual(priv1.name, priv2.name);

  // Queries preserved verbatim
  assert.deepEqual(stripVal.payload.queries, fullVal.payload.queries);

  // Zero private identifiers leaked in raw stripped `.tmeta` bytes!
  const rawStrippedText = strippedArt.bytes.toString('utf8');
  for (const forbidden of ['secretLinearVx', 'secretLinearVy', 'privateCooldown', 'internalMood', 'secretCalcForce', 'privateDamageHelper']) {
    assert.equal(rawStrippedText.includes(forbidden), false, `Stripped .tmeta leaked identifier '${forbidden}'`);
  }

  // Binding query columns strictly by componentId + fieldIndex works identically on stripped `.tmeta`!
  const bindings = bindQueryColumnsByIndex(stripVal.payload, stripVal.payload.queries[0]);
  assert.equal(bindings.length, 2);
  assert.equal(bindings[0].componentId, 0); // AbiTransform
  assert.equal(bindings[1].componentId, 2); // Velocity (alphabetical: AbiTransform=0, AiState=1, Velocity=2)
  assert.deepEqual(bindings[1].fields.map((f) => f.fieldIndex), [0, 1]);

  // RF-01 dual-directory byte-exact check in stripped mode
  const workDir = path.join(resolveTempDir('s3-rf01-stripped'), `rf01_${Date.now()}`);
  try {
    const outA = await emitTmetaToDirectory(path.join(workDir, 'dir-alpha'), spec, { reflectionMode: 'stripped' });
    const outB = await emitTmetaToDirectory(path.join(workDir, 'dir-beta'), spec, { reflectionMode: 'stripped' });
    assert.ok(outA.bytes.equals(outB.bytes), 'RF-01: stripped .tmeta bytes must be identical across independent dirs');
    assert.equal(outA.reflectionDigest, outB.reflectionDigest);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }

  // Invalid reflectionMode rejected
  assert.throws(() => emitTmetaArtifact(spec, { reflectionMode: 'partial' }), /r04-tmeta-reflection-mode/);
});

test('S3 Dual-Directory `tsfgc build --strip-reflection` & `"reflection": "stripped"`: Byte-Identical .tmeta & .tpkg, Zero Leaked Names, Clean ECS Query Execution & `r09-tweak-stripped-metadata` Rejection', async () => {
  const parsedCli = parseTsfgcArgs(['build', '.', '--clean', '--strip-reflection']);
  assert.equal(parsedCli.kind, 'build');
  assert.equal(parsedCli.opts.stripReflection, true);
  assert.equal(parsedCli.opts.reflectionMode, 'stripped');

  const workDir = path.join(resolveTempDir('s3-build-stripped'), `proj_${Date.now()}`);
  const projDir = path.join(workDir, 'game_proj');
  const outA = path.join(workDir, 'dist-alpha');
  const outB = path.join(workDir, 'dist-beta');
  const outManifest = path.join(workDir, 'dist-manifest');
  await mkdir(projDir, { recursive: true });

  const gameTs = [
    '@abi',
    '@component',
    'export class PublicNetState {',
    '  netTick: u32 = 0;',
    '  netScore: i32 = 0;',
    '}',
    '@component',
    'export class SecretPhysics {',
    '  privateDragCoeff: f32 = 0;',
    '  internalImpulseY: f32 = 0;',
    '}',
    '@component',
    'export class SecretMotion {',
    '  hiddenAccelX: f32 = 0;',
    '  hiddenAccelY: f32 = 0;',
    '}',
    'function privatePhysicsFormula(a: i32): i32 {',
    '  return a * 7;',
    '}',
    'export function step_frame(a: i32, b: i32): i32 {',
    '  return privatePhysicsFormula(a) + b;',
    '}',
  ].join('\n') + '\n';

  const baseManifest = {
    name: 's3_stripped_game',
    version: '1.0.0',
    entries: ['game.ts'],
    components: [
      { name: 'PublicNetState', abi: true, fields: [{ name: 'netTick', type: 'u32' }, { name: 'netScore', type: 'i32' }] },
      { name: 'SecretPhysics', fields: [{ name: 'privateDragCoeff', type: 'f32' }, { name: 'internalImpulseY', type: 'f32' }] },
      { name: 'SecretMotion', fields: [{ name: 'hiddenAccelX', type: 'f32' }, { name: 'hiddenAccelY', type: 'f32' }] },
    ],
    systems: [
      {
        name: 'apply_secret_motion',
        query: [
          { component: 'SecretPhysics', access: 'write' },
          { component: 'SecretMotion', access: 'read' },
        ],
      },
    ],
  };

  await writeFile(path.join(projDir, 'game.ts'), gameTs, 'utf8');
  await writeFile(path.join(projDir, 'tsfg.project.json'), JSON.stringify(baseManifest, null, 2) + '\n', 'utf8');

  const session = new TsLiveHotReloadSession({ workDir: path.join(workDir, 'live-sess') });
  try {
    // 1. Run `tsfgc build --strip-reflection` into TWO independent output directories
    const runA = spawnSync(
      process.execPath,
      [TSFGC_CLI, 'build', projDir, '--out', outA, '--cache', path.join(workDir, 'cache-a'), '--clean', '--strip-reflection'],
      { cwd: REPO_ROOT, encoding: 'utf8', windowsHide: true },
    );
    assert.equal(runA.status, 0, `tsfgc build A failed:\n${runA.stdout}\n${runA.stderr}`);
    const infoA = JSON.parse(runA.stdout.trim());
    assert.equal(infoA.reflectionMode, 'stripped');

    const runB = spawnSync(
      process.execPath,
      [TSFGC_CLI, 'build', projDir, '--out', outB, '--cache', path.join(workDir, 'cache-b'), '--clean', '--strip-reflection'],
      { cwd: REPO_ROOT, encoding: 'utf8', windowsHide: true },
    );
    assert.equal(runB.status, 0, `tsfgc build B failed:\n${runB.stdout}\n${runB.stderr}`);
    const infoB = JSON.parse(runB.stdout.trim());
    assert.equal(infoB.reflectionMode, 'stripped');

    const tmetaA = await readFile(infoA.paths.tmetaPath);
    const tmetaB = await readFile(infoB.paths.tmetaPath);
    const tpkgA = await readFile(infoA.paths.tpkgPath);
    const tpkgB = await readFile(infoB.paths.tpkgPath);

    // Dual-directory byte-exact determinism (RF-01 + reproducible .tpkg)
    assert.ok(tmetaA.equals(tmetaB), 'Dual-directory stripped .tmeta MUST be byte-identical');
    assert.ok(tpkgA.equals(tpkgB), 'Dual-directory stripped .tpkg MUST be byte-identical');
    assert.equal(infoA.outputDigest, infoB.outputDigest);

    // Validate `.tmeta` and `.tpkg` contents
    const validatedMeta = validateTmetaArtifact(tmetaA);
    const loadedPkg = loadLocalPackage(tpkgA);
    assert.equal(loadedPkg.reflectionStripped, true);

    // Zero stripped private field source names anywhere in `.tmeta` OR `.tpkg`!
    const tmetaText = tmetaA.toString('utf8');
    const tpkgText = tpkgA.toString('utf8');
    const tpkgDecodedAll = [
      tpkgText,
      loadedPkg.tmetaBytes.toString('utf8'),
      loadedPkg.abiBytes.toString('utf8'),
      loadedPkg.dtsDeclarations,
      loadedPkg.zigBindings,
    ].join('\n');
    for (const secretField of ['privateDragCoeff', 'internalImpulseY', 'hiddenAccelX', 'hiddenAccelY']) {
      assert.equal(tmetaText.includes(secretField), false, `.tmeta leaked private field '${secretField}'`);
      assert.equal(tpkgDecodedAll.includes(secretField), false, `.tpkg leaked private field '${secretField}'`);
    }
    assert.equal(tmetaText.includes('privatePhysicsFormula'), false, '.tmeta leaked non-exported function name');
    assert.equal(tmetaText.includes('step_frame'), true, '.tmeta must preserve exported function name');
    assert.equal(tmetaText.includes('netTick'), true, '.tmeta must preserve @abi field netTick');
    assert.equal(tmetaText.includes('netScore'), true, '.tmeta must preserve @abi field netScore');

    // 2. Verify `tsfg.project.json` `"reflection": "stripped"` matches CLI `--strip-reflection` byte-for-byte!
    await writeFile(
      path.join(projDir, 'tsfg.project.json'),
      JSON.stringify({ ...baseManifest, reflection: 'stripped' }, null, 2) + '\n',
      'utf8',
    );
    const manifestBuilt = await buildTsfgProject(projDir, {
      outDir: outManifest,
      cacheDir: path.join(workDir, 'cache-manifest'),
      clean: true,
    });
    assert.equal(manifestBuilt.outputs.reflectionMode, 'stripped');
    assert.ok(manifestBuilt.outputs.tmetaBytes.equals(tmetaA), 'manifest reflection=stripped must match CLI --strip-reflection .tmeta byte-for-byte');
    assert.ok(manifestBuilt.outputs.tpkgBytes.equals(tpkgA), 'manifest reflection=stripped must match CLI --strip-reflection .tpkg byte-for-byte');

    // Invalid manifest `"reflection"` rejected cleanly
    await writeFile(
      path.join(projDir, 'tsfg.project.json'),
      JSON.stringify({ ...baseManifest, reflection: 'unknown_mode' }, null, 2) + '\n',
      'utf8',
    );
    await assert.rejects(() => buildTsfgProject(projDir, { clean: true }), /r12-manifest-reflection/);

    // 3. Load stripped `.tmeta` into live `TsLiveHotReloadSession`:
    //    - Execute ECS query strictly by componentId + fieldIndex (0..N-1) cleanly!
    //    - Reject source-name live tweak on stripped component with `r09-tweak-stripped-metadata`!
    //    - Allow live tweak on preserved `@abi` component `PublicNetState.netScore`!
    await session.start('export function step_frame(a: i32, b: i32): i32 { return a + b; }\n');
    const loadRes = await session.loadEcsTmeta(infoA.paths.tmetaPath);
    assert.equal(loadRes.ok, true, JSON.stringify(loadRes));
    assert.equal(loadRes.stripped, 2); // SecretPhysics & SecretMotion are stripped; PublicNetState (@abi) is NOT!

    const sp = await session.spawnEcsEntities({
      entities: [
        {
          components: {
            PublicNetState: { netTick: 1, netScore: 10 },
            SecretPhysics: [2.0, 4.0],
            SecretMotion: [6.0, -2.0],
          },
        },
        {
          components: {
            PublicNetState: { netTick: 2, netScore: 20 },
            SecretPhysics: [3.0, 5.0],
            SecretMotion: [4.0, 8.0],
          },
        },
      ],
    });
    assert.equal(sp.ok, true, JSON.stringify(sp));
    const [e0, e1] = sp.entities;

    // Bind query columns strictly by numeric componentId + fieldIndex from stripped `.tmeta`!
    const qBindings = bindQueryColumnsByIndex(validatedMeta.payload, validatedMeta.payload.queries[0]);
    const stepRes = await session.stepEcsSystems({
      systems: [
        {
          name: 'apply_secret_motion',
          accesses: qBindings.map((b) => ({ componentId: b.componentId, access: b.access })),
          paramsF32: [0.5],
          ops: [
            { kind: 'f32_scale_add', dst: [0, 0], a: [1, 0], param: 0 },
            { kind: 'f32_scale_add', dst: [0, 1], a: [1, 1], param: 0 },
          ],
        },
      ],
      steps: 1,
      workers: 2,
    });
    assert.equal(stepRes.ok, true, JSON.stringify(stepRes));

    const inspAfterQuery = await session.inspectEcsEntities({ entities: [e0, e1] });
    assert.equal(inspAfterQuery.soaPackedBitExact, true);
    assert.deepEqual(inspAfterQuery.entities[0].components.SecretPhysics.valuesByIndex, [5.0, 3.0]);
    assert.deepEqual(inspAfterQuery.entities[1].components.SecretPhysics.valuesByIndex, [5.0, 9.0]);

    // Source-name live tweak on stripped component MUST reject with `r09-tweak-stripped-metadata` & ZERO writes!
    const strippedReject = await session.applyTmetaTweak({
      tweaks: [
        { entity: e0, component: 'PublicNetState', field: 'netScore', value: 999 },
        { entity: e0, component: 'SecretPhysics', field: 'privateDragCoeff', value: 99.0 },
      ],
    });
    assert.equal(strippedReject.ok, false);
    assert.equal(strippedReject.code, 'r09-tweak-stripped-metadata');
    assert.equal(strippedReject.applied, 0);

    // Verify ZERO bytes were written to Entry 1 (`PublicNetState.netScore` stayed 10!)
    const inspAfterReject = await session.inspectEcsEntities({ entities: [e0] });
    assert.equal(inspAfterReject.entities[0].components.PublicNetState.fields.netScore, 10);

    // Tweaking preserved `@abi` component field by source name succeeds cleanly!
    const abiTweakOk = await session.applyTmetaTweak({
      tweaks: [{ entity: e0, component: 'PublicNetState', field: 'netScore', value: 777 }],
    });
    assert.equal(abiTweakOk.ok, true, JSON.stringify(abiTweakOk));
    const inspAfterAbiTweak = await session.inspectEcsEntities({ entities: [e0] });
    assert.equal(inspAfterAbiTweak.entities[0].components.PublicNetState.fields.netScore, 777);

    // 4. Multi-file project regression: identically-named unexported helpers in two separate modules
    //    MUST preserve distinct `functionId`s via `fn.modulePath` (no collision / drop) and strip cleanly!
    const multiDir = path.join(workDir, 'multi_mod');
    await mkdir(multiDir, { recursive: true });
    await writeFile(
      path.join(multiDir, 'helper.ts'),
      'function privateCalc(x: i32): i32 { return x * 3; }\nexport function helperEntry(x: i32): i32 { return privateCalc(x); }\n',
      'utf8',
    );
    await writeFile(
      path.join(multiDir, 'main.ts'),
      'import { helperEntry } from "./helper";\nfunction privateCalc(x: i32): i32 { return x * 5; }\nexport function mainEntry(x: i32): i32 { return privateCalc(x) + helperEntry(x); }\n',
      'utf8',
    );
    await writeFile(
      path.join(multiDir, 'tsfg.project.json'),
      JSON.stringify({
        name: 'multi_mod_strip',
        version: '1.0.0',
        entryFile: 'main.ts',
        entries: ['main.ts', 'helper.ts'],
        reflection: 'stripped',
        components: [{ name: 'TagComp', fields: [{ name: 'secretTag', type: 'i32' }] }],
        systems: [],
      }),
      'utf8',
    );
    const multiBuilt = await buildTsfgProject(multiDir, {
      outDir: path.join(workDir, 'multi-out'),
      cacheDir: path.join(workDir, 'multi-cache'),
      clean: true,
    });
    const multiMeta = validateTmetaArtifact(multiBuilt.outputs.tmetaBytes).payload;
    assert.equal(multiMeta.functions.length, 4, `Expected 4 distinct functions (2 exported + 2 unexported privateCalc), got ${JSON.stringify(multiMeta.functions)}`);
    const strippedHelperFns = multiMeta.functions.filter((f) => /^fn_\d+$/.test(f.name));
    assert.equal(strippedHelperFns.length, 2, 'Both unexported privateCalc helpers across main.ts & helper.ts must remain distinct');
    assert.notEqual(strippedHelperFns[0].functionId, strippedHelperFns[1].functionId);
    assert.equal(multiBuilt.outputs.tmetaBytes.toString('utf8').includes('privateCalc'), false);
    assert.equal(multiBuilt.outputs.tmetaBytes.toString('utf8').includes('secretTag'), false);
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});
