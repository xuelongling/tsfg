// SPDX-License-Identifier: MIT
// E9 / R13 Deterministic Adversarial Fuzz & High-Churn Concurrency Stress Runner:
//   1. Seeded PRNG (`TSFG_FUZZ_SEED`, `TSFG_FUZZ_ITERS`) for 100% reproducible campaigns
//   2. >= 240 `.tbc` v3 structural (re-signed) & raw bit-flip mutations across core & E1/E2
//      (`160..171`) seeds verifying `verifier.zig` + `predecode.zig` + `superinstructions.zig`
//   3. >= 100 randomized differential R01 + E1–E3 TypeScript programs across 4-way equivalence:
//      `VM(unfused) === VM(fused) === AOT(x86-64-v2 via TSFG_FORCE_ISA=x86-64-v2) === AOT(avx2)`
//      (plus independent oracle where applicable + dual-ISA `@system` SoA DLL check),
//      automatically invoking `reducer.mjs` on any mismatch + synthetic reducer self-test
//   4. High-churn concurrent `FunctionCell` hot-reload, moving GC (`gc_stress_interval = 16`),
//      E5 `CommandBuffer` + `CancelToken` + `Changed<T>`, S3 `.tmeta` live tweaks, and zero leaks.
import { existsSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import {
  compileTsSourceToR05Bytecode,
  ensureR05VmBinary,
  isRuntimeArtifactStale,
  parseStdoutWithJsonResult,
  validateAndNormalizeCliArgs,
} from '../../compiler/ts-driver.mjs';
import {
  compileHirJsonToWindowsAotExe,
  compileTsToWindowsAot,
  ensureTsfgRuntimeLib,
} from '../../compiler/tsfg-aot-driver.mjs';
import {
  REPO_ROOT,
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveRuntimeExe,
  resolveRuntimeLib,
  resolveTempDir,
  resolveVmExe,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';
import {
  compareStrictTsOutcomes,
  normalizeTsTierOutcome,
} from '../diff-platform/diff-runner.mjs';
import {
  evalTsReferenceOracle,
  generateSeededProgram,
  generateSeededTsProgram,
} from '../diff-platform/generator.mjs';
import {
  reduceFailingProgram,
  reduceFailingTsProgram,
} from '../diff-platform/reducer.mjs';
import {
  parseTbcSectionLayout,
  runBytecodeMutationFuzzWithDeps,
} from './bytecode-mutation.mjs';
import { runConcurrentChurnStressWithDeps } from './churn-stress.mjs';

export { parseTbcSectionLayout };

export const DEFAULT_FUZZ_SEED = 0x54534647; // 'TSFG'
export const DEFAULT_BYTECODE_ITERS = 270; // 9 categories x 30 rounds (>= 240)
export const DEFAULT_DIFF_ITERS = 100;
export const DEFAULT_STRESS_ROUNDS = 16;

function parseEnvInt(raw) {
  if (raw === undefined || raw === null || String(raw).trim() === '') return undefined;
  const s = String(raw).trim();
  const n = s.startsWith('0x') || s.startsWith('0X') ? Number.parseInt(s.slice(2), 16) : Number.parseInt(s, 10);
  return Number.isFinite(n) ? n : undefined;
}

/**
 * Resolve deterministic fuzz parameters from explicit overrides and `TSFG_FUZZ_*` env vars.
 * @param {{ seed?: number, bytecodeIters?: number, diffIters?: number, stressRounds?: number }} [overrides]
 */
export function resolveFuzzConfig(overrides = {}) {
  const envSeed = parseEnvInt(process.env.TSFG_FUZZ_SEED);
  const envIters = parseEnvInt(process.env.TSFG_FUZZ_ITERS);
  const envDiffIters = parseEnvInt(process.env.TSFG_FUZZ_DIFF_ITERS);
  const envStress = parseEnvInt(process.env.TSFG_FUZZ_STRESS_ROUNDS);
  const seed = ((overrides.seed ?? envSeed ?? DEFAULT_FUZZ_SEED) >>> 0);
  const bytecodeIters = Math.max(1, overrides.bytecodeIters ?? envIters ?? DEFAULT_BYTECODE_ITERS);
  const diffIters = Math.max(1, overrides.diffIters ?? envDiffIters ?? envIters ?? DEFAULT_DIFF_ITERS);
  const stressRounds = Math.max(4, overrides.stressRounds ?? envStress ?? DEFAULT_STRESS_ROUNDS);
  return { seed, bytecodeIters, diffIters, stressRounds };
}

/**
 * Deterministic Mulberry32 PRNG for reproducible fuzzing across machines and CI runs.
 * @param {number} seed
 */
export function createSeededRng(seed) {
  let state = seed >>> 0;
  const nextU32 = () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return (t ^ (t >>> 14)) >>> 0;
  };
  return {
    seed: seed >>> 0,
    nextU32,
    nextInt(min, maxExclusive) {
      if (maxExclusive <= min) return min;
      return min + (nextU32() % (maxExclusive - min));
    },
    pick(items) {
      return items[nextU32() % items.length];
    },
    nextBool(numerator = 1, denominator = 2) {
      return (nextU32() % denominator) < numerator;
    },
  };
}

function resolveCompilerToolWithFallback(resolver, overridePath, subPath) {
  if (overridePath && existsSync(overridePath)) return overridePath;
  const direct = resolver(overridePath);
  if (direct && existsSync(direct)) {
    const buildRoot = process.env.TSFG_BUILD_ROOT;
    if (!buildRoot || !subPath) return direct;
    const inBuild = path.join(buildRoot, ...subPath);
    if (existsSync(inBuild) || direct === inBuild) return direct;
    const saved = process.env.TSFG_BUILD_ROOT;
    delete process.env.TSFG_BUILD_ROOT;
    try {
      const canonical = resolver(undefined);
      if (canonical && existsSync(canonical)) return canonical;
    } finally {
      process.env.TSFG_BUILD_ROOT = saved;
    }
    return direct;
  }
  if (!overridePath && process.env.TSFG_BUILD_ROOT) {
    const saved = process.env.TSFG_BUILD_ROOT;
    delete process.env.TSFG_BUILD_ROOT;
    try {
      const canonical = resolver(undefined);
      if (canonical && existsSync(canonical)) return canonical;
    } finally {
      process.env.TSFG_BUILD_ROOT = saved;
    }
  }
  return direct;
}

/**
 * Prepare isolated runtime binaries (`tsfg-vm.exe`, `tsfg-runtime.exe`, `tsfg_runtime.lib`)
 * under `TSFG_BUILD_ROOT/runtime` when `TSFG_BUILD_ROOT` is set, preventing writes to shared caches.
 */
export async function ensureFuzzBinaries(opts = {}) {
  const frontendExe = resolveCompilerToolWithFallback(resolveFrontendExe, opts.frontendExe, ['frontend', 'tsfg-frontend.exe']);
  const coreIrExe = resolveCompilerToolWithFallback(resolveCoreIrExe, opts.coreIrExe, ['mlir-sdk', 'bin', 'tsfg-core-ir.exe']);
  const zigExe = resolveZigExe(opts.zig);
  const buildRoot = process.env.TSFG_BUILD_ROOT;

  if (buildRoot && !opts.vmExe && !opts.runtimeExe && !opts.runtimeLib) {
    const rtOut = path.join(buildRoot, 'runtime');
    const vmExe = path.join(rtOut, 'tsfg-vm.exe');
    const runtimeExe = path.join(rtOut, 'tsfg-runtime.exe');
    const runtimeLib = path.join(rtOut, 'tsfg_runtime.lib');
    const stale = isRuntimeArtifactStale(vmExe) || isRuntimeArtifactStale(runtimeExe) || isRuntimeArtifactStale(runtimeLib);
    if (stale) {
      await mkdir(rtOut, { recursive: true });
      const zigEnv = resolveZigCacheEnv();
      const zigArgs = [
        'build',
        '-Dflat=true',
        '--release=safe',
        '--prefix', rtOut,
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ];
      const res = spawnSync(zigExe, zigArgs, {
        cwd: path.join(REPO_ROOT, 'runtime'),
        windowsHide: true,
        maxBuffer: 16 * 1024 * 1024,
        env: zigEnv,
      });
      if (res.status !== 0) {
        throw new Error(`e9-fuzz: zig build runtime failed:\n${res.stderr.toString('utf8')}`);
      }
    }
    return { frontendExe, coreIrExe, vmExe, runtimeExe, runtimeLib, zigExe };
  }

  const vmExe = await ensureR05VmBinary(opts.vmExe ?? resolveVmExe(undefined), opts);
  const runtimeLib = await ensureTsfgRuntimeLib(opts.runtimeLib ?? resolveRuntimeLib(undefined), opts);
  const runtimeExe = opts.runtimeExe ?? resolveRuntimeExe(undefined);
  if (isRuntimeArtifactStale(runtimeExe)) {
    const rtOut = path.dirname(runtimeExe);
    await mkdir(rtOut, { recursive: true });
    const zigEnv = resolveZigCacheEnv();
    const res = spawnSync(zigExe, [
      'build', '-Dflat=true', '--release=safe', '--prefix', rtOut,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ], {
      cwd: path.join(REPO_ROOT, 'runtime'),
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: zigEnv,
    });
    if (res.status !== 0) {
      throw new Error(`e9-fuzz: zig build tsfg-runtime failed:\n${res.stderr.toString('utf8')}`);
    }
  }
  return { frontendExe, coreIrExe, vmExe, runtimeExe, runtimeLib, zigExe };
}

// ============================================================================
// Campaign 1: `.tbc` Structural & Bit-Flip Verifier Fuzz (>= 240 mutations)
// ============================================================================
/**
 * Execute >= 240 deterministic structural & bit-flip `.tbc` verifier/predecode/superinstruction
 * fuzz cases across both core and E1/E2 (`160..171`) seed modules.
 */
export async function runBytecodeMutationFuzz(opts = {}) {
  const cfg = resolveFuzzConfig(opts);
  const rng = createSeededRng(cfg.seed ^ 0x1a2b3c4d);
  const bins = opts.bins ?? await ensureFuzzBinaries(opts);
  return runBytecodeMutationFuzzWithDeps({
    cfg,
    rng,
    bins,
    concurrency: opts.concurrency,
    timeoutMs: opts.timeoutMs,
  });
}

// ============================================================================
// Campaign 2: >= 100 Randomized 4-Way Differential Programs + Dual-ISA DLL + Reducer
// ============================================================================
const DIFF_SCHEDULE = Object.freeze([
  { category: 'scalars', variant: 'mixed_int_float' },
  { category: 'scalars', variant: 'strict_f64' },
  { category: 'scalars', variant: 'strict_f32' },
  { category: 'scalars', variant: 'wide_i64' },
  { category: 'scalars', variant: 'math_nan' },
  { category: 'classes', variant: undefined },
  { category: 'closures', variant: undefined },
  { category: 'arrays', variant: undefined },
  { category: 'arrays', variant: 'collections' },
  { category: 'strings', variant: 'string_return' },
  { category: 'strings', variant: 'string_metrics' },
  { category: 'exceptions_traps', variant: 'caught' },
  { category: 'exceptions_traps', variant: 'uncaught' },
  { category: 'exceptions_traps', variant: 'trap_div0' },
  { category: 'exceptions_traps', variant: 'trap_rem0' },
  { category: 'exceptions_traps', variant: 'min_div_wrap' },
  { category: 'exceptions_traps', variant: 'trap_shift' },
  { category: 'exceptions_traps', variant: 'trap_nonnull' },
  { category: 'exceptions_traps', variant: 'trap_checked_narrow' },
  { category: 'exceptions_traps', variant: 'trap_checked_float' },
  { category: 'control_flow', variant: undefined },
  // E1: withScratch + nested ScratchSpan / ReadScratchSpan + unwind + OOB traps
  { category: 'scratch_arena', variant: 'nested_spans' },
  { category: 'scratch_arena', variant: 'scratch_multi_scalar' },
  { category: 'scratch_arena', variant: 'scratch_unwind_catch' },
  { category: 'scratch_arena', variant: 'scratch_oob_read' },
  { category: 'scratch_arena', variant: 'scratch_oob_write' },
  // E2: Vec2f..Mat4f strict math + ByteWriter/ByteReader LE/BE round-trip + OOB traps
  { category: 'vec_binary', variant: 'vec_strict_math' },
  { category: 'vec_binary', variant: 'quat_mat4_algebraic' },
  { category: 'vec_binary', variant: 'quat_mat4_full' },
  { category: 'vec_binary', variant: 'byte_codec_roundtrip' },
  { category: 'vec_binary', variant: 'byte_writer_oob' },
  { category: 'vec_binary', variant: 'byte_reader_oob' },
  // E3: generalized start-offset bounded loops + strict f32 SIMD + scratch + OOB fallback
  { category: 'bounded_loops', variant: 'start_offset_span' },
  { category: 'bounded_loops', variant: 'start_offset_f32_simd' },
  { category: 'bounded_loops', variant: 'start_offset_scratch' },
  { category: 'bounded_loops', variant: 'start_offset_oob_trap' },
]);

function runVmCaseFromCompiled(vmExe, compiled, entryName, rawArgs, unfused, fuel = 100000) {
  const fnIdx = compiled.exportsByName.get(entryName);
  if (fnIdx === undefined) throw new Error(`e9-diff: missing VM export '${entryName}'`);
  const exportMeta = compiled.tmeta?.exports?.[entryName];
  const normalizedArgs = validateAndNormalizeCliArgs(rawArgs, exportMeta?.paramTypes, entryName);
  const vmArgs = ['--run', String(fnIdx)];
  if (compiled.initFnIndices && compiled.initFnIndices.length > 0) {
    const inits = compiled.initFnIndices.filter((i) => i !== fnIdx);
    if (inits.length > 0) vmArgs.push('--init-fns', inits.join(','));
  }
  if (unfused) vmArgs.push('--unfused');
  vmArgs.push('--fuel', String(fuel));
  if (normalizedArgs.length > 0) vmArgs.push('--args', normalizedArgs.join(','));

  const run = spawnSync(vmExe, vmArgs, {
    input: compiled.bytes,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (run.status !== 0) {
    throw new Error(`e9-diff: tsfg-vm failed (exit ${run.status}): ${run.stderr.toString('utf8').trim()}`);
  }
  return parseStdoutWithJsonResult(run.stdout.toString('utf8')).result;
}

function runAotCaseFromArtifact(artifact, entryName, rawArgs, opts = {}) {
  const fuel = opts.fuel ?? 100000;
  const exportMeta = artifact.aotMeta?.exports?.[entryName] ?? opts.compiled?.tmeta?.exports?.[entryName];
  const normalizedArgs = validateAndNormalizeCliArgs(rawArgs, exportMeta?.paramTypes, entryName);
  const runArgs = ['--entry', entryName, '--fuel', String(fuel)];
  if (normalizedArgs.length > 0) runArgs.push('--args', normalizedArgs.join(','));

  const env = { ...process.env };
  if (opts.forceIsa) {
    env.TSFG_FORCE_ISA = opts.forceIsa;
  } else {
    delete env.TSFG_FORCE_ISA;
  }

  const run = spawnSync(artifact.exePath, runArgs, {
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
    env,
  });
  const rawOut = run.stdout.toString('utf8');
  const parsed = parseStdoutWithJsonResult(rawOut);
  if (run.status !== 0 && !(run.status === 2 && (parsed.result.status === 'trap' || parsed.result.status === 'managed_exception'))) {
    throw new Error(`e9-diff: AOT exe failed (exit ${run.status}): ${run.stderr.toString('utf8').trim()}`);
  }
  return parsed.result;
}

function runServeBatch(runtimeExe, bcPath, requests, extraEnv = {}) {
  /** @type {NodeJS.ProcessEnv} */
  const env = { ...process.env, ...extraEnv };
  if (!('TSFG_FORCE_ISA' in extraEnv)) delete env.TSFG_FORCE_ISA;
  const input = `${requests.map((r) => JSON.stringify(r)).join('\n')}\n`;
  const res = spawnSync(runtimeExe, ['--serve', bcPath], {
    input,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
    env,
  });
  if (res.status !== 0) {
    throw new Error(`e9-diff: tsfg-runtime --serve failed (${res.status}): ${res.stderr}`);
  }
  const byId = new Map();
  for (const line of res.stdout.trim().split(/\r?\n/).filter(Boolean)) {
    const obj = JSON.parse(line);
    if (obj.id !== undefined) byId.set(obj.id, obj);
  }
  return byId;
}

/**
 * Compile a dual-ISA `@system` SoA DLL (`_v2` + `_avx2`) and verify bit-exact 3-way parity:
 *   `VM === AOT(TSFG_FORCE_ISA=x86-64-v2) === AOT(auto/avx2)`
 * Also returns real hardware `hostSupportsAvx2` probed via CPUID + OS XGETBV.
 */
async function runDualIsaSystemDllDiff(bins, rng, workDir) {
  const sysDir = path.join(workDir, 'dual_isa_sys');
  await mkdir(sysDir, { recursive: true });
  const src = `
@component
class Pos { x: f32 = 0.0; y: f32 = 0.0; }
@component
class Vel { vx: f32 = 0.0; vy: f32 = 0.0; }
@system
export function integrate(q: Query<[Write<Pos>, Read<Vel>]>, dt: f32): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx * dt;
    p.y = p.y + v.vy * dt;
  }
}
export function main(): i32 { return 0; }
`;
  const dllArt = await compileTsToWindowsAot(src, {
    entry: 'main',
    mode: 'dll',
    outDir: sysDir,
    tag: 'e9_dual_isa_sys',
    emitPdb: false,
    frontend: bins.frontendExe,
    core: bins.coreIrExe,
    runtimeLib: bins.runtimeLib,
  });
  const bcPath = path.join(sysDir, 'host.tbc');
  await writeFile(bcPath, dllArt.compiled.bytes);

  const entities = [
    { Pos: { x: -1.0000002384185791, y: -0.0 }, Vel: { vx: 1.0000001192092896, vy: -0.0 } },
    { Pos: { x: 1.401298464324817e-45, y: -1.401298464324817e-45 }, Vel: { vx: 1.0e-40, vy: -1.0e-40 } },
  ];
  for (let i = entities.length; i < 21; i++) {
    const rx = ((rng.nextU32() % 40) - 20) * 0.25;
    const ry = ((rng.nextU32() % 40) - 20) * 0.125;
    const rvx = ((rng.nextU32() % 20) - 10) * 0.5 + 0.0009765625;
    const rvy = ((rng.nextU32() % 20) - 10) * 0.25;
    entities.push({ Pos: { x: rx, y: ry }, Vel: { vx: rvx, vy: rvy } });
  }
  const dt = 1.0000001192092896;
  const setup = [
    {
      id: 1,
      method: 'ecs_register_components',
      params: {
        components: [
          { name: 'Pos', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
          { name: 'Vel', fields: [{ name: 'vx', type: 'f32' }, { name: 'vy', type: 'f32' }] },
        ],
      },
    },
    { id: 2, method: 'ecs_spawn', params: { entities } },
  ];
  const runCase = (sys, env) => {
    const byId = runServeBatch(bins.runtimeExe, bcPath, [
      ...setup,
      { id: 3, method: 'ecs_step', params: { steps: 2, deterministic: true, workers: 1, systems: [sys] } },
      { id: 4, method: 'ecs_inspect', params: { limit: 64 } },
    ], env);
    return { step: byId.get(3), inspect: byId.get(4) };
  };

  const vmOut = runCase({
    name: 'integrate',
    accesses: [{ component: 'Pos', access: 'write' }, { component: 'Vel', access: 'read' }],
    paramsF32: [dt],
    ops: [
      { kind: 'f32_scale_add', dst: [0, 0], a: [1, 0], param: 0 },
      { kind: 'f32_scale_add', dst: [0, 1], a: [1, 1], param: 0 },
    ],
  }, {});
  const v2Out = runCase({
    name: 'integrate',
    accesses: [{ component: 'Pos', access: 'write' }, { component: 'Vel', access: 'read' }],
    paramsF32: [dt],
    nativeDll: dllArt.dllPath,
    nativeSymbol: 'tsfg_sys_integrate',
    nativeKind: 'integrate_2d',
  }, { TSFG_FORCE_ISA: 'x86-64-v2' });
  const autoOut = runCase({
    name: 'integrate',
    accesses: [{ component: 'Pos', access: 'write' }, { component: 'Vel', access: 'read' }],
    paramsF32: [dt],
    nativeDll: dllArt.dllPath,
    nativeSymbol: 'tsfg_sys_integrate',
    nativeKind: 'integrate_2d',
  }, {});

  const vmHex = JSON.stringify((vmOut.inspect?.entities ?? []).map((e) => e.components.Pos.packedHex));
  const v2Hex = JSON.stringify((v2Out.inspect?.entities ?? []).map((e) => e.components.Pos.packedHex));
  const autoHex = JSON.stringify((autoOut.inspect?.entities ?? []).map((e) => e.components.Pos.packedHex));
  const hostSupportsAvx2 = autoOut.step?.activeIsa === 'avx2';
  const ok =
    Boolean(vmOut.step?.ok) &&
    Boolean(v2Out.step?.ok) &&
    Boolean(autoOut.step?.ok) &&
    v2Out.step?.resolvedIsa === 'x86-64-v2' &&
    autoOut.step?.resolvedIsa === autoOut.step?.activeIsa &&
    vmHex === v2Hex &&
    vmHex === autoHex;

  return {
    ok,
    hostSupportsAvx2,
    v2ResolvedIsa: v2Out.step?.resolvedIsa ?? 'unknown',
    autoResolvedIsa: autoOut.step?.resolvedIsa ?? 'unknown',
    entityCount: entities.length,
  };
}

async function runSingleIsolatedMismatchCheck(source, prog, bins, workDir, useAvx2) {
  try {
    const compiled = compileTsSourceToR05Bytecode(source, {
      filePath: '/src/reduce_cand.ts',
      entries: [prog.entry],
      frontend: bins.frontendExe,
      core: bins.coreIrExe,
    });
    const vmUnfused = normalizeTsTierOutcome(
      runVmCaseFromCompiled(bins.vmExe, compiled, prog.entry, prog.args, true),
      prog.returnKind,
    );
    const vmFused = normalizeTsTierOutcome(
      runVmCaseFromCompiled(bins.vmExe, compiled, prog.entry, prog.args, false),
      prog.returnKind,
    );
    const aotV2Art = await compileTsToWindowsAot(source, {
      entry: prog.entry,
      entries: [prog.entry],
      profile: 'release',
      isa: 'x86-64-v2',
      emitPdb: false,
      outDir: path.join(workDir, `red_v2_${Date.now()}`),
      tag: 'reduce_v2',
      frontend: bins.frontendExe,
      core: bins.coreIrExe,
      runtimeLib: bins.runtimeLib,
    });
    const aotV2 = normalizeTsTierOutcome(
      runAotCaseFromArtifact(aotV2Art, prog.entry, prog.args, { forceIsa: 'x86-64-v2', compiled: aotV2Art.compiled }),
      prog.returnKind,
    );
    const aotFastArt = useAvx2
      ? await compileHirJsonToWindowsAotExe(aotV2Art.compiled.hirJson, {
          entry: prog.entry,
          profile: 'release',
          isa: 'avx2',
          outDir: path.join(workDir, `red_avx2_${Date.now()}`),
          tag: 'reduce_avx2',
          core: bins.coreIrExe,
          runtimeLib: bins.runtimeLib,
        })
      : aotV2Art;
    const aotAvx2 = normalizeTsTierOutcome(
      runAotCaseFromArtifact(aotFastArt, prog.entry, prog.args, { compiled: aotV2Art.compiled }),
      prog.returnKind,
    );
    return !compareStrictTsOutcomes(vmUnfused, {
      vm_fused: vmFused,
      aot_x86_64_v2: aotV2,
      aot_avx2: aotAvx2,
    }).ok;
  } catch {
    return false;
  }
}

/**
 * Execute >= 100 randomized differential R01 + E1–E3 TypeScript programs across 4-way equivalence:
 *   `VM(unfused) === VM(fused) === AOT(x86-64-v2 via TSFG_FORCE_ISA=x86-64-v2) === AOT(avx2)`
 * (plus independent oracle where applicable + dual-ISA `@system` SoA DLL check),
 * automatically invoking `reducer.mjs` on any mismatch.
 */
export async function runDifferentialFuzz(opts = {}) {
  const cfg = resolveFuzzConfig(opts);
  const rng = createSeededRng(cfg.seed ^ 0x55aa33cc);
  const bins = opts.bins ?? await ensureFuzzBinaries(opts);
  const batchSize = Math.max(1, Math.min(20, opts.batchSize ?? 10));
  const workDir = opts.workDir ?? path.join(resolveTempDir('e9-diff-fuzz'), `s${cfg.seed}_${process.pid}`);
  await mkdir(workDir, { recursive: true });

  const programs = [];
  for (let i = 0; i < cfg.diffIters; i++) {
    const spec = i < DIFF_SCHEDULE.length ? DIFF_SCHEDULE[i] : rng.pick(DIFF_SCHEDULE);
    const progSeed = (cfg.seed + Math.imul(i + 1, 2654435761)) >>> 0;
    const prog = generateSeededTsProgram(progSeed, {
      category: spec.category,
      variant: spec.variant,
    });
    programs.push({ index: i, ...prog });
  }

  const categoryCounts = Object.create(null);
  const failures = [];
  let passedCount = 0;
  let oracleCheckedCount = 0;
  let dualIsaSystem = null;

  try {
    dualIsaSystem = await runDualIsaSystemDllDiff(bins, rng, workDir);
    const useAvx2Exe = dualIsaSystem.hostSupportsAvx2;

    for (let start = 0; start < programs.length; start += batchSize) {
      const batch = programs.slice(start, start + batchSize);
      const batchId = Math.floor(start / batchSize);
      const additionalFiles = [];
      const wrapperLines = [];
      const entries = [];

      for (let j = 0; j < batch.length; j++) {
        const p = batch[j];
        const caseName = `case_${p.index}`;
        const modPath = `/src/${caseName}.ts`;
        additionalFiles.push({ path: modPath, content: p.source });
        const retType = p.returnKind === 'string' ? 'string' : p.returnKind;
        wrapperLines.push(`import { ${p.entry} as _f_${j} } from './${caseName}';`);
        wrapperLines.push(`export function ${caseName}(a: i32, b: i32): ${retType} { return _f_${j}(a, b); }`);
        entries.push(caseName);
      }

      const batchSource = `${wrapperLines.join('\n')}\n`;
      const batchDir = path.join(workDir, `batch_${batchId}`);
      const artifactV2 = await compileTsToWindowsAot(batchSource, {
        filePath: '/src/batch.ts',
        additionalFiles,
        entry: entries[0],
        entries,
        mode: 'exe',
        profile: 'release',
        isa: 'x86-64-v2',
        emitPdb: false,
        outDir: path.join(batchDir, 'v2'),
        tag: `diff_v2_b${batchId}`,
        frontend: bins.frontendExe,
        core: bins.coreIrExe,
        runtimeLib: bins.runtimeLib,
      });

      const artifactAvx2 = useAvx2Exe
        ? await compileHirJsonToWindowsAotExe(artifactV2.compiled.hirJson, {
            entry: entries[0],
            profile: 'release',
            isa: 'avx2',
            outDir: path.join(batchDir, 'avx2'),
            tag: `diff_avx2_b${batchId}`,
            core: bins.coreIrExe,
            runtimeLib: bins.runtimeLib,
          })
        : artifactV2;

      for (let j = 0; j < batch.length; j++) {
        const p = batch[j];
        const caseName = entries[j];
        const oracle = evalTsReferenceOracle(p);
        if (oracle !== null) oracleCheckedCount++;
        const vmUnfusedRaw = runVmCaseFromCompiled(bins.vmExe, artifactV2.compiled, caseName, p.args, true);
        const vmFusedRaw = runVmCaseFromCompiled(bins.vmExe, artifactV2.compiled, caseName, p.args, false);
        const aotV2Raw = runAotCaseFromArtifact(artifactV2, caseName, p.args, {
          forceIsa: 'x86-64-v2',
          compiled: artifactV2.compiled,
        });
        const aotAvx2Raw = runAotCaseFromArtifact(artifactAvx2, caseName, p.args, {
          compiled: artifactV2.compiled,
        });

        const backends = {
          vm_unfused: normalizeTsTierOutcome(vmUnfusedRaw, p.returnKind),
          vm_fused: normalizeTsTierOutcome(vmFusedRaw, p.returnKind),
          aot_x86_64_v2: normalizeTsTierOutcome(aotV2Raw, p.returnKind),
          aot_avx2: normalizeTsTierOutcome(aotAvx2Raw, p.returnKind),
        };
        const verdict = compareStrictTsOutcomes(oracle, backends);
        categoryCounts[p.category] = (categoryCounts[p.category] ?? 0) + 1;

        if (verdict.ok) {
          passedCount++;
        } else {
          let reduced = null;
          try {
            reduced = await reduceFailingTsProgram(
              p.source,
              (cand) => runSingleIsolatedMismatchCheck(cand, p, bins, path.join(workDir, `reduce_${p.index}`), useAvx2Exe),
              { frontendExe: bins.frontendExe },
            );
          } catch {
            reduced = null;
          }
          failures.push({
            index: p.index,
            seed: p.seed,
            category: p.category,
            variant: p.variant,
            args: p.args,
            mismatches: verdict.mismatches,
            backends,
            oracle,
            reduced,
          });
        }
      }
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }

  return {
    ok: failures.length === 0 && passedCount === programs.length && Boolean(dualIsaSystem?.ok),
    seed: cfg.seed,
    totalCases: programs.length,
    passedCount,
    oracleCheckedCount,
    tiersVerified: ['vm_unfused', 'vm_fused', 'aot_x86_64_v2', 'aot_avx2'],
    dualIsaSystem,
    categoriesCovered: Object.keys(categoryCounts).sort(),
    categoryCounts,
    failures,
  };
}

/**
 * Explicit self-test proving both `reduceFailingTsProgram` and `reduceFailingProgram`
 * automatically shrink synthetic failing programs while keeping valid syntax/SSA.
 */
export async function runSyntheticReducerSelfTest(opts = {}) {
  const bins = opts.bins ?? await ensureFuzzBinaries(opts);
  const cfg = resolveFuzzConfig(opts);

  const syntheticTs = `function deadOne(x: i32): i32 {
  const y: i32 = x * 13 + 777;
  return y;
}
function deadTwo(a: i32, b: i32): i32 {
  return a - b + 555;
}
export function entry(a: i32, b: i32): i32 {
  let acc: i32 = 424242;
  acc = acc + a;
  acc = acc + 9876;
  const faultTrigger: i32 = b * 31337;
  acc = acc + faultTrigger;
  return acc;
}
`;
  const tsReduced = await reduceFailingTsProgram(
    syntheticTs,
    async (src) =>
      src.includes('export function entry(') &&
      src.includes('const faultTrigger: i32') &&
      src.includes('return acc;'),
    { frontendExe: bins.frontendExe },
  );

  const dialectProg = generateSeededProgram(cfg.seed ^ 0x9999, { kind: 'i32', length: 14 });
  dialectProg.functions[0].ops.splice(7, 0, {
    op: 'tsfg.rem_i32',
    result: 'synthetic_bug_rem',
    type: 'i32',
    attrs: {},
    operands: ['a', 'b'],
  });
  const dialectReduced = await reduceFailingProgram(
    dialectProg,
    async (cand) => cand.functions[0].ops.some((o) => o.op === 'tsfg.rem_i32'),
  );

  const ok =
    tsReduced.reducedLineCount < tsReduced.originalLineCount &&
    tsReduced.reducedSource.includes('export function entry(') &&
    tsReduced.reducedSource.includes('faultTrigger') &&
    !tsReduced.reducedSource.includes('deadOne') &&
    !tsReduced.reducedSource.includes('9876') &&
    dialectReduced.reducedOpCount <= 4 &&
    dialectReduced.reduced.functions[0].ops.some((o) => o.op === 'tsfg.rem_i32');

  return { ok, tsReduced, dialectReduced };
}

// ============================================================================
// Campaign 3: Concurrent Hot-Reload + Moving GC + E5 CommandBuffer + Changed<T> + .tmeta
// ============================================================================
export async function runConcurrentChurnStress(opts = {}) {
  const cfg = resolveFuzzConfig(opts);
  const rng = createSeededRng(cfg.seed ^ 0x77cc55aa);
  const bins = opts.bins ?? await ensureFuzzBinaries(opts);
  const workDir = opts.workDir ?? path.join(resolveTempDir('e9-churn-stress'), `s${cfg.seed}_${process.pid}`);
  return runConcurrentChurnStressWithDeps({ cfg, rng, bins, workDir });
}

/**
 * Run all 3 adversarial E9 fuzz & stress campaigns under a single shared seed.
 */
export async function runAllAdversarialCampaigns(opts = {}) {
  const cfg = resolveFuzzConfig(opts);
  const bins = await ensureFuzzBinaries(opts);
  const bytecode = await runBytecodeMutationFuzz({ ...cfg, ...opts, bins });
  const differential = await runDifferentialFuzz({ ...cfg, ...opts, bins });
  const reducerSelfTest = await runSyntheticReducerSelfTest({ ...cfg, ...opts, bins });
  const stress = await runConcurrentChurnStress({ ...cfg, ...opts, bins });
  return {
    ok: bytecode.ok && differential.ok && reducerSelfTest.ok && stress.ok,
    config: cfg,
    bytecode,
    differential,
    reducerSelfTest,
    stress,
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const argVal = (flag) => {
    const idx = process.argv.indexOf(flag);
    return idx >= 0 && idx + 1 < process.argv.length ? process.argv[idx + 1] : undefined;
  };
  const overrides = {};
  const s = parseEnvInt(argVal('--seed'));
  if (s !== undefined) overrides.seed = s;
  const bi = parseEnvInt(argVal('--iters'));
  if (bi !== undefined) overrides.bytecodeIters = bi;
  const di = parseEnvInt(argVal('--diff-iters'));
  if (di !== undefined) overrides.diffIters = di;
  const sr = parseEnvInt(argVal('--stress-rounds'));
  if (sr !== undefined) overrides.stressRounds = sr;

  const summary = await runAllAdversarialCampaigns(overrides);
  process.stdout.write(`${JSON.stringify(summary, null, 2)}\n`);
  if (!summary.ok) process.exit(1);
}
