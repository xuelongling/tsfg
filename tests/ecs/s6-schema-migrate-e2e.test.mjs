// SPDX-License-Identifier: MIT
// Phase 3 (S6) End-to-End Test Suite:
//   1. Real TypeScript `@component` + `@value` -> `tsfg-frontend --tsfg-hir-v1` ->
//      `tsfg-core-ir --tsfg-unified-v1 --emit=bytecode`: verifies `bc-encode-tbc.cpp` emits
//      complete deterministic field descriptors (`name`, `type`, `offset`, `size`, `align`,
//      `defaultVal`, `isComponent`, `componentId`, `stride`, `schemaHash`) in `.tmeta`.
//   2. Real `tsfgc build` on v1 & v2 `@component` projects: verifies `pkg-tmeta-policy.zig`
//      preserves non-empty `"types"` with full field layouts (no hardcoded `"types": []`),
//      passes strict RFC 8785 JCS `validateTmetaArtifact()` (`reflectionDigest`), and
//      captures exact add/remove/reorder/widening schema diffs between v1 and v2.
//   3. Breaking `@component` field-type mutation (v1 -> v3: `f32 -> i32`) detected cleanly as
//      non-migratable by schema diff validation.
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { validateTmetaArtifact } from '../../compiler/protocols.mjs';
import { REPO_ROOT, resolveCoreIrExe, resolveFrontendExe, resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const CORE_IR_LIB_NAME = IS_WIN ? 'tsfg_core_ir.dll' : 'libtsfg_core_ir.so';

function resolveBinDir() {
  const candidates = [
    process.env.TSFG_TEST_BIN_DIR,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin') : null,
    process.env.TSFG_LINUX_BUILD_DIR,
    process.env.TSFG_BUILD_ROOT ? path.join(process.env.TSFG_BUILD_ROOT, IS_WIN ? 'runtime' : 'linux-x64') : null,
    !IS_WIN ? path.join(os.homedir(), '.local', 'tsfg-build', 'linux-x64') : null,
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin'),
    path.join(REPO_ROOT, 'zig-out', 'bin'),
  ].filter(Boolean);
  for (const dir of candidates) {
    if (existsSync(path.join(dir, `tsfgc${EXE_EXT}`))) return dir;
  }
  return null;
}

function resolveToolEnv() {
  const binDir = resolveBinDir();
  assert.ok(binDir, 'tsfgc binary not found; set TSFG_TEST_BIN_DIR, TSFG_SDK_ROOT, or TSFG_LINUX_BUILD_DIR');
  const tsfgc = path.join(binDir, `tsfgc${EXE_EXT}`);
  const env = { ...process.env };
  const frontendCandidate = path.join(binDir, `tsfg-frontend${EXE_EXT}`);
  const frontendExe = env.TSFG_FRONTEND_EXE || (existsSync(frontendCandidate) ? frontendCandidate : resolveFrontendExe());
  if (frontendExe && existsSync(frontendExe)) env.TSFG_FRONTEND_EXE = frontendExe;
  const coreLib = path.join(binDir, CORE_IR_LIB_NAME);
  if (!env.TSFG_CORE_IR_LIB && !env.TSFG_CORE_IR_DLL && existsSync(coreLib)) {
    env.TSFG_CORE_IR_LIB = coreLib;
  }
  const coreCandidate = path.join(binDir, `tsfg-core-ir${EXE_EXT}`);
  const coreIrExe = env.TSFG_CORE_IR_EXE || (existsSync(coreCandidate) ? coreCandidate : resolveCoreIrExe());
  if (coreIrExe && existsSync(coreIrExe)) env.TSFG_CORE_IR_EXE = coreIrExe;
  return { binDir, tsfgc, frontendExe, coreIrExe, env };
}

function runCmd(bin, args, env, input = undefined, cwd = undefined) {
  return spawnSync(bin, args, {
    cwd,
    env,
    input,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
}

function parseLastJsonLine(stdout, label) {
  const lines = String(stdout ?? '')
    .split(/\r?\n/)
    .map((s) => s.trim())
    .filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    if (lines[i].startsWith('{') && lines[i].endsWith('}')) {
      return JSON.parse(lines[i]);
    }
  }
  throw new Error(`${label}: no JSON line found in stdout:\n${stdout}`);
}

const SAFE_WIDENING = new Map([
  ['i8', new Set(['i16', 'i32', 'i64', 'f32', 'f64'])],
  ['i16', new Set(['i32', 'i64', 'f32', 'f64'])],
  ['i32', new Set(['i64', 'f64'])],
  ['u8', new Set(['u16', 'u32', 'u64', 'i16', 'i32', 'i64', 'f32', 'f64'])],
  ['u16', new Set(['u32', 'u64', 'i32', 'i64', 'f32', 'f64'])],
  ['u32', new Set(['u64', 'i64', 'f64'])],
  ['f32', new Set(['f64'])],
]);

function normalizeScalar(t) {
  if (t === 'number') return 'f64';
  if (t === 'boolean') return 'bool';
  return t;
}

function diffComponentTypeDesc(oldType, newType) {
  const oldByName = new Map(oldType.fields.map((f, idx) => [f.name, { f, idx }]));
  const newNames = new Set(newType.fields.map((f) => f.name));
  const changes = [];
  let migratable = true;

  for (let idx = 0; idx < newType.fields.length; idx++) {
    const nf = newType.fields[idx];
    const prev = oldByName.get(nf.name);
    if (!prev) {
      changes.push({ name: nf.name, kind: 'added', newType: nf.type, defaultVal: nf.defaultVal });
      continue;
    }
    const ot = normalizeScalar(prev.f.type);
    const nt = normalizeScalar(nf.type);
    if (ot === nt) {
      const samePos = prev.idx === idx && prev.f.offset === nf.offset && prev.f.size === nf.size;
      changes.push({ name: nf.name, kind: samePos ? 'unchanged' : 'reordered', oldOffset: prev.f.offset, newOffset: nf.offset });
    } else if (SAFE_WIDENING.get(ot)?.has(nt)) {
      changes.push({ name: nf.name, kind: 'widened', oldType: ot, newType: nt, oldOffset: prev.f.offset, newOffset: nf.offset });
    } else {
      migratable = false;
      changes.push({ name: nf.name, kind: 'incompatible_type', oldType: ot, newType: nt });
    }
  }
  for (const ofield of oldType.fields) {
    if (!newNames.has(ofield.name)) {
      changes.push({ name: ofield.name, kind: 'removed', oldType: ofield.type, oldOffset: ofield.offset });
    }
  }
  return { migratable, changes };
}

const SRC_V1 = `
@component
export class Transform {
  x: f32 = 1.5;
  y: f32 = -2.25;
  dropMe: i32 = 7;
  hp: i32 = 100;
  flags: u8 = 3;
}

@component
export class Velocity {
  vx: f32 = 0.5;
  vy: f32 = 0.0;
}

@value
export class Bounds {
  min: f64 = 0.0;
  max: f64 = 100.0;
}

@system
export function integrate(q: Query<[Write<Transform>, Read<Velocity>]>, dt: f32): void {
  for (const [t, v] of q) {
    t.x = t.x + v.vx * dt;
    t.y = t.y + v.vy * dt;
  }
}

export function main(): i32 {
  return 1;
}
`;

const SRC_V2 = `
@component
export class Transform {
  y: f32 = -2.25;
  x: f64 = 1.5;
  flags: u8 = 3;
  z: f32 = -12.5;
  hp: i64 = 100;
  layer: u16 = 77;
}

@component
export class Velocity {
  vx: f32 = 0.5;
  vy: f32 = 0.0;
}

@value
export class Bounds {
  min: f64 = 0.0;
  max: f64 = 100.0;
}

@system
export function integrate(q: Query<[Write<Transform>, Read<Velocity>]>, dt: f32): void {
  for (const [t, v] of q) {
    t.x = t.x + toF64(v.vx * dt);
    t.y = t.y + v.vy * dt;
  }
}

export function main(): i32 {
  return 2;
}
`;

const SRC_V3_BREAKING = `
@component
export class Transform {
  x: i32 = 1;
  y: f32 = -2.25;
  hp: i32 = 100;
  flags: u8 = 3;
}

@component
export class Velocity {
  vx: f32 = 0.5;
  vy: f32 = 0.0;
}

export function main(): i32 {
  return 3;
}
`;

test('S6 E2E 1: tsfg-frontend -> tsfg-core-ir emits complete deterministic @component and @value field descriptors in unified .tmeta', async () => {
  const { frontendExe, coreIrExe, env } = resolveToolEnv();
  assert.ok(frontendExe && existsSync(frontendExe), 'tsfg-frontend executable required');
  assert.ok(coreIrExe && existsSync(coreIrExe), 'tsfg-core-ir executable required');

  const dir = path.join(resolveTempDir('tsfg-s6-e2e'), `core-ir-${process.pid}-${Date.now()}`);
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });

  try {
    const compileOnce = async (tag, src) => {
      const fe = runCmd(
        frontendExe,
        ['--tsfg-hir-v1'],
        env,
        JSON.stringify({ rootFile: '/src/main.ts', files: [{ path: '/src/main.ts', content: src }] }) + '\n',
      );
      assert.equal(fe.status, 0, `tsfg-frontend failed (${tag}): ${fe.stderr}`);
      const hirParsed = JSON.parse(fe.stdout);
      assert.equal(hirParsed.status, 'ok', `HIR diagnostics (${tag}): ${JSON.stringify(hirParsed.diagnostics)}`);

      const tbcPath = path.join(dir, `${tag}.tbc`);
      const metaPath = path.join(dir, `${tag}.tmeta.json`);
      const cir = runCmd(
        coreIrExe,
        ['--tsfg-unified-v1', '--emit=bytecode', `--out=${tbcPath}`, `--out-meta=${metaPath}`],
        env,
        fe.stdout,
      );
      assert.equal(cir.status, 0, `tsfg-core-ir failed (${tag}): ${cir.stderr}`);
      const rawText = await readFile(metaPath, 'utf8');
      return { rawText, json: JSON.parse(rawText) };
    };

    const runA = await compileOnce('v1a', SRC_V1);
    const runB = await compileOnce('v1b', SRC_V1);
    assert.equal(runA.rawText, runB.rawText, 'Unified .tmeta output must be byte-for-byte deterministic');

    const meta = runA.json;
    assert.ok(Array.isArray(meta.types) && meta.types.length >= 3, `Expected >= 3 types, got ${JSON.stringify(meta.types)}`);
    assert.ok(Array.isArray(meta.components) && meta.components.length === 2, 'Expected 2 @component entries');

    const tf = meta.types.find((t) => t.name === 'Transform');
    assert.ok(tf, 'Transform missing from unified .tmeta types');
    assert.equal(tf.isComponent, true);
    assert.equal(tf.kind, 'component');
    assert.ok(typeof tf.componentId === 'string' && tf.componentId.length > 0);
    assert.match(tf.schemaHash, /^sha256:[0-9a-f]{64}$/);
    assert.equal(tf.align, 4);
    assert.equal(tf.size, 20);
    assert.equal(tf.stride, 20);
    assert.equal(tf.fields.length, 5);

    assert.deepEqual(
      tf.fields.map((f) => ({ name: f.name, type: f.type, offset: f.offset, size: f.size, align: f.align, defaultVal: f.defaultVal })),
      [
        { name: 'x', type: 'f32', offset: 0, size: 4, align: 4, defaultVal: 1.5 },
        { name: 'y', type: 'f32', offset: 4, size: 4, align: 4, defaultVal: -2.25 },
        { name: 'dropMe', type: 'i32', offset: 8, size: 4, align: 4, defaultVal: 7 },
        { name: 'hp', type: 'i32', offset: 12, size: 4, align: 4, defaultVal: 100 },
        { name: 'flags', type: 'u8', offset: 16, size: 1, align: 1, defaultVal: 3 },
      ],
    );

    const bounds = meta.types.find((t) => t.name === 'Bounds');
    assert.ok(bounds, '@value Bounds struct missing from unified .tmeta types');
    assert.equal(bounds.isComponent, false);
    assert.equal(bounds.stride, 16);
    assert.equal(bounds.align, 8);
    assert.equal(bounds.fields.length, 2);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test('S6 E2E 2 & 3: tsfgc build emits canonical tsfg.tmeta with complete component types, passes RF-01 validation, and detects safe vs breaking schema diffs', async () => {
  const { tsfgc, env } = resolveToolEnv();
  const root = path.join(resolveTempDir('tsfg-s6-e2e'), `tsfgc-${process.pid}-${Date.now()}`);
  await rm(root, { recursive: true, force: true });

  const buildVariant = async (variantName, srcText) => {
    const projDir = path.join(root, variantName);
    await mkdir(path.join(projDir, 'src'), { recursive: true });
    await writeFile(
      path.join(projDir, 'tsfg.project.json'),
      JSON.stringify(
        {
          name: 's6-ecs-app',
          version: '1.0.0',
          entryFile: 'src/main.ts',
          entryFunction: 'main',
          outDir: 'dist',
        },
        null,
        2,
      ),
      'utf8',
    );
    await writeFile(path.join(projDir, 'src', 'main.ts'), srcText, 'utf8');

    const res = runCmd(tsfgc, ['build', projDir], env);
    assert.equal(res.status, 0, `tsfgc build (${variantName}) failed:\n${res.stderr}\n${res.stdout}`);
    const summary = parseLastJsonLine(res.stdout, `tsfgc build ${variantName}`);
    const tmetaPath = summary.paths?.tmetaPath ?? path.join(projDir, 'dist', 's6-ecs-app.tmeta');
    assert.ok(existsSync(tmetaPath), `Expected canonical .tmeta at ${tmetaPath}`);
    const bytes = await readFile(tmetaPath);
    // Strict RFC 8785 JCS reflectionDigest & envelope verification!
    const validated = validateTmetaArtifact(bytes);
    return { tmetaPath, bytes, payload: validated.payload };
  };

  try {
    const v1 = await buildVariant('v1', SRC_V1);
    const v2 = await buildVariant('v2', SRC_V2);
    const v3 = await buildVariant('v3-breaking', SRC_V3_BREAKING);

    // Canonical tsfg.tmeta MUST NOT hardcode `"types": []`!
    assert.ok(Array.isArray(v1.payload.types) && v1.payload.types.length >= 3, 'v1 .tmeta types must be non-empty');
    assert.ok(Array.isArray(v2.payload.types) && v2.payload.types.length >= 3, 'v2 .tmeta types must be non-empty');
    assert.notEqual(
      v1.payload.reflectionDigest,
      v2.payload.reflectionDigest,
      'Mutating @component field layout MUST change canonical RF-01 reflectionDigest',
    );

    const tf1 = v1.payload.types.find((t) => t.name === 'Transform');
    const tf2 = v2.payload.types.find((t) => t.name === 'Transform');
    const tf3 = v3.payload.types.find((t) => t.name === 'Transform');
    assert.ok(tf1 && tf2 && tf3, 'Transform must exist in v1, v2, and v3 canonical .tmeta types');
    assert.notEqual(tf1.schemaHash, tf2.schemaHash);

    // Verify exact v2 field layout offsets, sizes, alignment, stride, and defaults
    assert.equal(tf2.align, 8);
    assert.equal(tf2.stride, 40);
    assert.deepEqual(
      tf2.fields.map((f) => ({ name: f.name, type: f.type, offset: f.offset, size: f.size, align: f.align, defaultVal: f.defaultVal })),
      [
        { name: 'y', type: 'f32', offset: 0, size: 4, align: 4, defaultVal: -2.25 },
        { name: 'x', type: 'f64', offset: 8, size: 8, align: 8, defaultVal: 1.5 },
        { name: 'flags', type: 'u8', offset: 16, size: 1, align: 1, defaultVal: 3 },
        { name: 'z', type: 'f32', offset: 20, size: 4, align: 4, defaultVal: -12.5 },
        { name: 'hp', type: 'i64', offset: 24, size: 8, align: 8, defaultVal: 100 },
        { name: 'layer', type: 'u16', offset: 32, size: 2, align: 2, defaultVal: 77 },
      ],
    );

    // Safe evolution diff v1 -> v2
    const safeDiff = diffComponentTypeDesc(tf1, tf2);
    assert.equal(safeDiff.migratable, true, JSON.stringify(safeDiff));
    assert.equal(safeDiff.changes.find((c) => c.name === 'y')?.kind, 'reordered');
    assert.equal(safeDiff.changes.find((c) => c.name === 'x')?.kind, 'widened');
    assert.equal(safeDiff.changes.find((c) => c.name === 'hp')?.kind, 'widened');
    assert.equal(safeDiff.changes.find((c) => c.name === 'dropMe')?.kind, 'removed');
    assert.equal(safeDiff.changes.find((c) => c.name === 'z')?.kind, 'added');
    assert.equal(safeDiff.changes.find((c) => c.name === 'z')?.defaultVal, -12.5);
    assert.equal(safeDiff.changes.find((c) => c.name === 'layer')?.kind, 'added');
    assert.equal(safeDiff.changes.find((c) => c.name === 'layer')?.defaultVal, 77);

    // Breaking evolution diff v1 -> v3 (`x: f32 -> i32`) MUST be rejected!
    const badDiff = diffComponentTypeDesc(tf1, tf3);
    assert.equal(badDiff.migratable, false, 'f32 -> i32 must be classified as non-migratable');
    assert.equal(badDiff.changes.find((c) => c.name === 'x')?.kind, 'incompatible_type');
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
