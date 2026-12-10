// SPDX-License-Identifier: MIT
// E8 End-to-End Acceptance Suite for `examples/flagship-swarm-sim/`:
//   (a) 100,000 entities x 60 frames in native C11 host (`clang-cl` + `lld-link` against `tsfg_runtime.lib`):
//       main loop `GenGc` alloc delta === 0, `ValueArena` `used_bytes === 0` after every frame (no leak).
//   (b) Multi-thread determinism: 1-thread vs 4-thread (with per-frame `CommandBuffer` projectile
//       spawn/despawn) across 60 frames produces 100% identical snapshot SHA-256 & ECS world SHA-256.
//   (c) Dual-backend & Dual-ISA + GPU Compute v2 parity: 4,096 entities x 20 frames
//       `VM === AOT(x86-64-v2) === AOT(avx2)` bit-exact snapshot fingerprint; dual-ISA `@system` DLL parity;
//       Vulkan/Lavapipe multi-pass `kernels-gpu.ts` matches CPU Reference within declared float tolerance.
//   (d) Mid-simulation 3-stage `FunctionCell` behavior patch (`native -> bytecode -> native`) AND
//       `tweaks/live.tweak.json` dual-column `.tmeta` parameter tweak apply cleanly with zero crashes
//       and measurable updated simulation output.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { cp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { compileTsFilesToHir, runCoreIrUnified, runTsOnR05ZigVm } from '../../compiler/ts-driver.mjs';
import { compileTsToWindowsAot, ensureTsfgRuntimeLib } from '../../compiler/tsfg-aot-driver.mjs';
import { validateSpirvBinary } from '../../compiler/gpu-kernel-compiler.mjs';
import { validateTmetaArtifact } from '../../compiler/protocols.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveLavapipeDir,
  resolveLldLinkExe,
  resolveRuntimeExe,
  resolveTempDir,
  resolveVulkanConfig,
  resolveWindowsSdkPaths,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';
import { buildTsfgProject } from '../../tooling/project-and-pkg.mjs';
import { compareDomainRelaxedOutcomes } from '../../tooling/diff-platform/diff-runner.mjs';
import { TsLiveHotReloadSession } from '../../tooling/compiler-service/ts-live-hot-reload.mjs';

const EXAMPLE_DIR = path.join(REPO_ROOT, 'examples', 'flagship-swarm-sim');
const MAIN_TS = path.join(EXAMPLE_DIR, 'src', 'main.ts');
const GPU_KERNELS_TS = path.join(EXAMPLE_DIR, 'src', 'kernels-gpu.ts');
const HOST_MAIN_C = path.join(EXAMPLE_DIR, 'host', 'host-main.c');
const LIVE_TWEAK_JSON = path.join(EXAMPLE_DIR, 'tweaks', 'live.tweak.json');

const ZIG = resolveZigExe();
const VK_CFG = resolveVulkanConfig();
const LAVAPIPE_DIR = resolveLavapipeDir();
const VULKAN_LOADER = LAVAPIPE_DIR ? path.join(LAVAPIPE_DIR, 'vulkan-1.dll') : null;
const LAVAPIPE_ICD = VK_CFG.fallbackIcdPath ?? (LAVAPIPE_DIR ? path.join(LAVAPIPE_DIR, 'lvp_icd.x86_64.json') : null);

function zigGpuEnv() {
  return resolveZigCacheEnv(LAVAPIPE_ICD ? { VK_ICD_FILENAMES: LAVAPIPE_ICD } : {});
}

async function compileNativeHostExe(workDir) {
  const runtimeLib = await ensureTsfgRuntimeLib();
  const winSdk = resolveWindowsSdkPaths();
  assert.ok(winSdk, 'Windows SDK / MSVC headers & libs must be available in toolchain closure');
  const clangCl = resolveClangClExe();
  const lldLink = resolveLldLinkExe();
  assert.ok(clangCl && existsSync(clangCl), 'clang-cl.exe not found');
  assert.ok(lldLink && existsSync(lldLink), 'lld-link.exe not found');

  const objPath = path.join(workDir, 'host-main.obj');
  const exePath = path.join(workDir, 'flagship-swarm-host.exe');
  const cc = spawnSync(
    clangCl,
    [
      '/c', '/O2', '/MT',
      '/clang:-march=x86-64-v2',
      '/clang:-mtune=generic',
      '/clang:-mno-avx',
      '/clang:-fno-lto',
      '/clang:-fno-fast-math',
      `/I${path.join(REPO_ROOT, 'include')}`,
      `/I${winSdk.msvcInc}`,
      `/I${winSdk.ucrtInc}`,
      `/I${winSdk.umInc}`,
      `/I${winSdk.sharedInc}`,
      HOST_MAIN_C,
      `/Fo${objPath}`,
    ],
    { encoding: 'utf8', windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  assert.equal(cc.status, 0, `clang-cl host-main.c failed:\n${cc.stdout}\n${cc.stderr}`);

  const ld = spawnSync(
    lldLink,
    [
      '/MACHINE:X64',
      '/NODEFAULTLIB',
      `/OUT:${exePath}`,
      `/LIBPATH:${winSdk.msvcLib}`,
      `/LIBPATH:${winSdk.ucrtLib}`,
      `/LIBPATH:${winSdk.umLib}`,
      objPath,
      runtimeLib,
      ...(winSdk.builtinsLib ? [winSdk.builtinsLib] : []),
      'libcmt.lib',
      'libvcruntime.lib',
      'libucrt.lib',
      'kernel32.lib',
      'ntdll.lib',
    ],
    { encoding: 'utf8', windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  assert.equal(ld.status, 0, `lld-link flagship-swarm-host.exe failed:\n${ld.stdout}\n${ld.stderr}`);
  return exePath;
}

function runJsonExe(exePath, args) {
  const res = spawnSync(exePath, args, {
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  assert.equal(res.status, 0, `${path.basename(exePath)} ${args.join(' ')} exited ${res.status}:\n${res.stdout}\n${res.stderr}`);
  const lines = res.stdout.trim().split(/\r?\n/).filter(Boolean);
  assert.ok(lines.length > 0, `${path.basename(exePath)} produced empty stdout`);
  return JSON.parse(lines[lines.length - 1]);
}

function runRuntimeServeBatch(runtimeExe, bcPath, requests, extraEnv = {}) {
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
  assert.equal(res.status, 0, `tsfg-runtime --serve failed (${res.status}):\n${res.stderr}\n${res.stdout}`);
  const byId = new Map();
  for (const line of res.stdout.trim().split(/\r?\n/).filter(Boolean)) {
    const obj = JSON.parse(line);
    if (obj.id !== undefined) byId.set(obj.id, obj);
  }
  return byId;
}

function buildGpuCliExe(workDir) {
  const cliExe = path.join(workDir, 'tsfg-flagship-gpu-cli.exe');
  const build = spawnSync(
    ZIG,
    ['build-exe', '-O', 'ReleaseSafe', path.join(REPO_ROOT, 'runtime', 'gpu-cli.zig'), `-femit-bin=${cliExe}`],
    { cwd: REPO_ROOT, encoding: 'utf8', env: zigGpuEnv(), maxBuffer: 16 * 1024 * 1024 },
  );
  assert.equal(build.status, 0, `zig build-exe gpu-cli.zig failed:\n${build.stdout}\n${build.stderr}`);
  return cliExe;
}

function seedSwarmCpuArrays(n) {
  const posX = new Float32Array(n);
  const posY = new Float32Array(n);
  const velX = new Float32Array(n);
  const velY = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    const hx = ((Math.imul(i, 2654435761) ^ 0x9e3779b9) >>> 0) & 0xffff;
    const hy = ((Math.imul(i + 1, 2246822519) ^ 0x85ebca6b) >>> 0) & 0xffff;
    const svx = ((((Math.imul(i, 1103515245) + 12345) >>> 16) & 63) - 32) | 0;
    const svy = ((((Math.imul(i, 214013) + 2531011) >>> 16) & 63) - 32) | 0;
    posX[i] = Math.fround(hx * 0.00390625);
    posY[i] = Math.fround(hy * 0.00390625);
    velX[i] = Math.fround(svx * 0.25);
    velY[i] = Math.fround(svy * 0.25);
  }
  return { posX, posY, velX, velY };
}

function stepSwarmCpuReference(state, params) {
  const { posX, posY, velX, velY } = state;
  const n = posX.length;
  const bins = new Uint32Array(256);
  const buckets = new Uint32Array(n);
  for (let i = 0; i < n; i++) {
    let px = posX[i];
    let py = posY[i];
    if (px < 0.0) px = 0.0;
    if (px > 255.99609375) px = 255.99609375;
    if (py < 0.0) py = 0.0;
    if (py > 255.99609375) py = 255.99609375;
    let cx = Math.trunc(Math.fround(px * 0.0625)) >>> 0;
    let cy = Math.trunc(Math.fround(py * 0.0625)) >>> 0;
    if (cx > 15) cx = 15;
    if (cy > 15) cy = 15;
    const b = (cy * 16 + cx) >>> 0;
    buckets[i] = b;
    bins[b] += 1;
  }

  const [sepW, alignW, cohW, gravW, maxSpeed, dt] = params.map((v) => Math.fround(v));
  const negMax = Math.fround(-maxSpeed);
  for (let i = 0; i < n; i++) {
    let px = posX[i];
    let py = posY[i];
    let vx = velX[i];
    let vy = velY[i];
    const b = buckets[i];
    const density = Math.fround(bins[b]);
    const cx = b & 15;
    const cy = (b >>> 4) & 15;
    const cellCx = Math.fround(Math.fround(cx * 16.0) + 8.0);
    const cellCy = Math.fround(Math.fround(cy * 16.0) + 8.0);

    const repelScale = density > 1.0
      ? Math.fround(Math.fround(sepW * 0.0078125) * Math.fround(density - 1.0))
      : 0.0;
    const sepX = Math.fround(Math.fround(px - cellCx) * repelScale);
    const sepY = Math.fround(Math.fround(py - cellCy) * repelScale);

    const toCx = Math.fround(128.0 - px);
    const toCy = Math.fround(128.0 - py);
    const cohX = Math.fround(toCx * Math.fround(cohW * 0.015625));
    const cohY = Math.fround(toCy * Math.fround(cohW * 0.015625));
    const gravX = Math.fround(toCx * Math.fround(gravW * 0.00390625));
    const gravY = Math.fround(toCy * Math.fround(gravW * 0.00390625));

    const flowX = Math.fround(Math.fround(-toCy) * 0.0625);
    const flowY = Math.fround(toCx * 0.0625);
    const alignX = Math.fround(Math.fround(flowX - vx) * Math.fround(alignW * 0.125));
    const alignY = Math.fround(Math.fround(flowY - vy) * Math.fround(alignW * 0.125));

    const ax = Math.fround(Math.fround(sepX + alignX) + Math.fround(cohX + gravX));
    const ay = Math.fround(Math.fround(sepY + alignY) + Math.fround(cohY + gravY));

    vx = Math.fround(vx + Math.fround(ax * dt));
    vy = Math.fround(vy + Math.fround(ay * dt));
    if (vx < negMax) vx = negMax;
    if (vx > maxSpeed) vx = maxSpeed;
    if (vy < negMax) vy = negMax;
    if (vy > maxSpeed) vy = maxSpeed;

    px = Math.fround(px + Math.fround(vx * dt));
    py = Math.fround(py + Math.fround(vy * dt));
    if (px < 0.0) { px = Math.fround(-px); vx = Math.fround(-vx); }
    else if (px >= 256.0) { px = Math.fround(512.0 - px); vx = Math.fround(-vx); }
    if (py < 0.0) { py = Math.fround(-py); vy = Math.fround(-vy); }
    else if (py >= 256.0) { py = Math.fround(512.0 - py); vy = Math.fround(-vy); }

    posX[i] = px;
    posY[i] = py;
    velX[i] = vx;
    velY[i] = vy;
  }
  return bins;
}

function f32FromServeCall(res) {
  const hex = String(res.f32Bits ?? res.f64Bits ?? '');
  assert.ok(hex.length >= 8, `expected float bits hex in ${JSON.stringify(res)}`);
  const low8 = hex.length === 16 ? hex.slice(8) : hex.slice(0, 8);
  return Buffer.from(low8, 'hex').readFloatBE(0);
}

test('E8.0 Project Build, Strict effectPolicies Enforcement, ECS .tmeta Reflection & Zero-GC Tile Verification', async () => {
  const workDir = path.join(resolveTempDir('e8-proj-build'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const outDir = path.join(workDir, 'dist');
    const cacheDir = path.join(workDir, 'cache');

    // 1. Clean build + incremental cache hit (byte-identical digest)
    const built1 = await buildTsfgProject(EXAMPLE_DIR, { outDir, cacheDir, clean: true });
    assert.equal(built1.outputs.usedRealTsPipeline, true);
    assert.equal(built1.cacheHit, false);

    const built2 = await buildTsfgProject(EXAMPLE_DIR, { outDir, cacheDir, clean: false });
    assert.equal(built2.cacheHit, true);
    assert.equal(built2.outputDigest, built1.outputDigest);

    // 2. Verify `.tmeta` captures all 7 ECS components and E5 filtered `@system` queries
    const tmeta = validateTmetaArtifact(built1.outputs.tmetaBytes);
    const compNames = [...tmeta.payload.components].sort();
    assert.deepEqual(compNames, [
      'AgentState',
      'Position',
      'ProjectileTag',
      'SimParams',
      'SleepingTag',
      'SpatialCell',
      'Velocity',
    ]);
    const tmetaQuery = tmeta.payload.queries.find((q) => q.name === 'steerSwarmAndProjectiles');
    assert.ok(tmetaQuery, 'steerSwarmAndProjectiles query missing from .tmeta');
    const steerQuery = built1.outputs.conflictGraph.systems.find((s) => s.name === 'steerSwarmAndProjectiles');
    assert.ok(steerQuery, 'steerSwarmAndProjectiles missing from conflictGraph');
    assert.equal(steerQuery.commandParam, 'cmds');
    assert.deepEqual(steerQuery.withComponents, ['AgentState']);
    assert.deepEqual(steerQuery.withoutComponents, ['SleepingTag']);
    assert.deepEqual(steerQuery.changedComponents, ['SimParams']);

    // 3. Negative effectPolicies check: injecting console.log into locked `stepSwarmFrameTick` MUST fail
    const badProjDir = path.join(workDir, 'bad-policy-proj');
    await cp(EXAMPLE_DIR, badProjDir, { recursive: true });
    const badMainPath = path.join(badProjDir, 'src', 'main.ts');
    const mainSrc = await readFile(badMainPath, 'utf8');
    await writeFile(
      badMainPath,
      mainSrc.replace(
        'const gridHash: u32 = buildSpatialHistogram(',
        'console.log("illegal host io");\n    const gridHash: u32 = buildSpatialHistogram(',
      ),
      'utf8',
    );
    await assert.rejects(
      () => buildTsfgProject(badProjDir, {
        outDir: path.join(workDir, 'bad-dist'),
        cacheDir: path.join(workDir, 'bad-cache'),
        clean: true,
      }),
      /r03-effect-no-host-io/,
    );

    // 4. Zero-GC ValueArena tile run on Zig VM
    const vmTile = (await runTsOnR05ZigVm(MAIN_TS, {
      isFile: true,
      entry: 'runZeroGcTileSimulation',
      args: ['256', '10'],
      fuel: 50_000_000,
    })).result;
    assert.equal(vmTile.status, 'ok', JSON.stringify(vmTile));
    assert.equal(vmTile.gcAllocDelta, 0, 'zero-GC tile simulation must have 0 GenGc allocations');
    assert.equal(vmTile.arenaUsedBytes, 0, 'ValueArena must rewind to 0 bytes');
    assert.ok(vmTile.arenaPeakBytes > 0, 'ValueArena must be exercised');
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});

test('E8 (a) & (b): Native C11 Host 100,000 Entities x 60 Frames (0 GenGc, 0 Arena Leak) & 1-Thread vs 4-Thread Determinism', async () => {
  const workDir = path.join(resolveTempDir('e8-c-host-100k'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const hostExe = await compileNativeHostExe(workDir);

    const run1 = runJsonExe(hostExe, ['--entities', '100000', '--frames', '60', '--threads', '1', '--verify-determinism']);
    const run4 = runJsonExe(hostExe, ['--entities', '100000', '--frames', '60', '--threads', '4', '--verify-determinism']);

    for (const [label, r] of [['1-thread', run1], ['4-thread', run4]]) {
      assert.equal(r.status, 'ok', `${label}: ${JSON.stringify(r)}`);
      assert.equal(r.abiVersion, 1, `${label}: abiVersion`);
      assert.equal(r.entities, 100000, `${label}: entities`);
      assert.equal(r.frames, 60, `${label}: frames`);
      assert.equal(r.verifyDeterminism, true, `${label}: verifyDeterminism`);
      assert.equal(r.gcAllocDelta, 0, `${label}: main loop GenGc alloc delta MUST be 0 (got ${r.gcAllocDelta})`);
      assert.equal(r.arenaUsedBytes, 0, `${label}: final ValueArena used_bytes MUST be 0 (got ${r.arenaUsedBytes})`);
      assert.equal(r.arenaLeakedFrames, 0, `${label}: ValueArena leaked on ${r.arenaLeakedFrames} frames`);
      assert.ok(r.arenaPeakBytes > 0, `${label}: ValueArena peak bytes must be > 0`);
      assert.ok(r.fps > 0 && r.elapsedMs > 0, `${label}: throughput metrics must be positive`);
      assert.ok(r.projectilesSpawned > 0, `${label}: CommandBuffer must spawn dynamic projectiles`);
      assert.ok(r.projectilesDespawned > 0, `${label}: CommandBuffer must despawn projectiles`);
      assert.match(r.snapshotSha256, /^[0-9a-f]{64}$/, `${label}: valid snapshotSha256`);
      assert.match(r.worldDigestSha256, /^[0-9a-f]{64}$/, `${label}: valid worldDigestSha256`);
    }

    // DoD (b): 1-thread vs 4-thread bit-exact determinism across 60 frames with per-frame CommandBuffer spawn/despawn
    assert.equal(run4.snapshotSha256, run1.snapshotSha256, '1-thread vs 4-thread binary snapshot SHA-256 MUST match 100%');
    assert.equal(run4.worldDigestSha256, run1.worldDigestSha256, '1-thread vs 4-thread ECS world SHA-256 MUST match 100%');
    assert.equal(run4.snapshotCrc32, run1.snapshotCrc32, '1-thread vs 4-thread snapshot CRC32 mismatch');
    assert.equal(run4.snapshotFnv1a, run1.snapshotFnv1a, '1-thread vs 4-thread snapshot FNV-1a mismatch');
    assert.equal(run4.liveEntities, run1.liveEntities, '1-thread vs 4-thread live entity count mismatch');
    assert.equal(run4.projectilesSpawned, run1.projectilesSpawned, '1-thread vs 4-thread projectile spawn count mismatch');
    assert.equal(run4.projectilesDespawned, run1.projectilesDespawned, '1-thread vs 4-thread projectile despawn count mismatch');
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});

test('E8 (c): Dual-Backend & Dual-ISA (4,096 x 20 VM === AOT(x86-64-v2) === AOT(avx2)) + Vulkan/Lavapipe GPU Compute v2 Parity', async () => {
  const workDir = path.join(resolveTempDir('e8-parity-gpu'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    // Part 1: 4,096 entities x 20 frames VM === AOT(x86-64-v2) === AOT(avx2) bit-exact parity
    const entries = ['runSwarmSimulation', 'runZeroGcTileSimulation'];
    const aotV2 = await compileTsToWindowsAot(MAIN_TS, {
      isFile: true,
      entries,
      entry: 'runSwarmSimulation',
      mode: 'exe',
      isa: 'x86-64-v2',
      outDir: path.join(workDir, 'aot-v2'),
      tag: 'flagship_v2',
      emitPdb: false,
    });
    const aotAvx2 = await compileTsToWindowsAot(MAIN_TS, {
      isFile: true,
      entries,
      entry: 'runSwarmSimulation',
      mode: 'exe',
      isa: 'avx2',
      outDir: path.join(workDir, 'aot-avx2'),
      tag: 'flagship_avx2',
      emitPdb: false,
    });

    const fuel = 500_000_000;
    const vm4k = (await runTsOnR05ZigVm(MAIN_TS, {
      isFile: true,
      entries,
      entry: 'runSwarmSimulation',
      args: ['4096', '20'],
      fuel,
    })).result;
    const v2_4k = runJsonExe(aotV2.exePath, ['--entry', 'runSwarmSimulation', '--args', '4096,20', '--fuel', String(fuel)]);
    const avx2_4k = runJsonExe(aotAvx2.exePath, ['--entry', 'runSwarmSimulation', '--args', '4096,20', '--fuel', String(fuel)]);

    assert.equal(vm4k.status, 'ok', JSON.stringify(vm4k));
    assert.equal(v2_4k.status, 'ok', JSON.stringify(v2_4k));
    assert.equal(avx2_4k.status, 'ok', JSON.stringify(avx2_4k));
    assert.equal(v2_4k.u32, vm4k.u32, `4096x20 AOT(x86-64-v2) (${v2_4k.u32}) !== VM (${vm4k.u32})`);
    assert.equal(avx2_4k.u32, vm4k.u32, `4096x20 AOT(avx2) (${avx2_4k.u32}) !== VM (${vm4k.u32})`);
    assert.equal(vm4k.arenaUsedBytes, 0);
    assert.equal(v2_4k.arenaUsedBytes, 0);
    assert.equal(avx2_4k.arenaUsedBytes, 0);

    // Zero-GC tile check across all 3 CPU execution targets
    const vmZero = (await runTsOnR05ZigVm(MAIN_TS, {
      isFile: true,
      entries,
      entry: 'runZeroGcTileSimulation',
      args: ['512', '8'],
      fuel,
    })).result;
    const v2Zero = runJsonExe(aotV2.exePath, ['--entry', 'runZeroGcTileSimulation', '--args', '512,8', '--fuel', String(fuel)]);
    const avx2Zero = runJsonExe(aotAvx2.exePath, ['--entry', 'runZeroGcTileSimulation', '--args', '512,8', '--fuel', String(fuel)]);
    assert.equal(v2Zero.u32, vmZero.u32);
    assert.equal(avx2Zero.u32, vmZero.u32);
    assert.equal(vmZero.gcAllocDelta, 0);
    assert.equal(v2Zero.gcAllocDelta, 0);
    assert.equal(avx2Zero.gcAllocDelta, 0);

    // Part 2: Dual-ISA `@system` SoA DLL (`tsfg_sys_integrateSwarmPositions_v2` & `_avx2`) bit-exact parity
    const dllArt = await compileTsToWindowsAot(MAIN_TS, {
      isFile: true,
      entry: 'main',
      mode: 'dll',
      outDir: path.join(workDir, 'aot-dll'),
      tag: 'flagship_sys',
      emitPdb: false,
    });
    assert.ok(
      dllArt.aotMeta.ecsKernels?.some(
        (k) => k.symV2 === 'tsfg_sys_integrateSwarmPositions_v2' && k.symAvx2 === 'tsfg_sys_integrateSwarmPositions_avx2',
      ),
      'flagship AOT DLL must emit dual-ISA integrateSwarmPositions kernels',
    );
    const bcPath = path.join(workDir, 'flagship_sys.tbc');
    await writeFile(bcPath, dllArt.compiled.bytes);
    const runtimeExe = resolveRuntimeExe();
    const ecsEntities = Array.from({ length: 64 }, (_, i) => ({
      Position: { x: i * 1.25 + 0.5, y: 255.0 - i * 0.75 },
      Velocity: { vx: ((i % 9) - 4) * 0.5, vy: ((i % 7) - 3) * 0.25 },
      AgentState: { energy: 100.0, cooldown: 0, faction: 0, alive: true },
    }));
    const runEcsMode = (sysSpec, extraEnv = {}) => {
      const byId = runRuntimeServeBatch(runtimeExe, bcPath, [
        {
          id: 1,
          method: 'ecs_register_components',
          params: {
            components: [
              { name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
              { name: 'Velocity', fields: [{ name: 'vx', type: 'f32' }, { name: 'vy', type: 'f32' }] },
              {
                name: 'AgentState',
                fields: [
                  { name: 'energy', type: 'f32' },
                  { name: 'cooldown', type: 'u32' },
                  { name: 'faction', type: 'u8' },
                  { name: 'alive', type: 'bool' },
                ],
              },
              { name: 'SleepingTag', fields: [{ name: 'reason', type: 'u8' }] },
            ],
          },
        },
        { id: 2, method: 'ecs_spawn', params: { entities: ecsEntities } },
        { id: 3, method: 'ecs_step', params: { steps: 4, deterministic: true, workers: 1, systems: [sysSpec] } },
        { id: 4, method: 'ecs_inspect', params: { limit: 64 } },
      ], extraEnv);
      assert.equal(byId.get(3)?.ok, true, JSON.stringify(byId.get(3)));
      return byId.get(4).entities.map((e) => e.components.Position.packedHex);
    };
    const dtSys = 0.015625;
    const vmEcsHex = runEcsMode({
      name: 'integrateSwarmPositions',
      accesses: [{ component: 'Position', access: 'write' }, { component: 'Velocity', access: 'read' }],
      withComponents: ['AgentState'],
      withoutComponents: ['SleepingTag'],
      paramsF32: [dtSys],
      ops: [
        { kind: 'f32_scale_add', dst: [0, 0], a: [1, 0], param: 0 },
        { kind: 'f32_scale_add', dst: [0, 1], a: [1, 1], param: 0 },
      ],
    });
    const v2EcsHex = runEcsMode({
      name: 'integrateSwarmPositions',
      accesses: [{ component: 'Position', access: 'write' }, { component: 'Velocity', access: 'read' }],
      withComponents: ['AgentState'],
      withoutComponents: ['SleepingTag'],
      paramsF32: [dtSys],
      nativeDll: dllArt.dllPath,
      nativeSymbol: 'tsfg_sys_integrateSwarmPositions',
      nativeKind: 'integrate_2d',
    }, { TSFG_FORCE_ISA: 'x86-64-v2' });
    const autoEcsHex = runEcsMode({
      name: 'integrateSwarmPositions',
      accesses: [{ component: 'Position', access: 'write' }, { component: 'Velocity', access: 'read' }],
      withComponents: ['AgentState'],
      withoutComponents: ['SleepingTag'],
      paramsF32: [dtSys],
      nativeDll: dllArt.dllPath,
      nativeSymbol: 'tsfg_sys_integrateSwarmPositions',
      nativeKind: 'integrate_2d',
    });
    assert.deepEqual(v2EcsHex, vmEcsHex, 'ECS SoA AOT(x86-64-v2) must be bit-identical to VM');
    assert.deepEqual(autoEcsHex, vmEcsHex, 'ECS SoA AOT(auto/avx2) must be bit-identical to VM');

    // Part 3: GPU Compute v2 (`src/kernels-gpu.ts` via Vulkan 1.3 / Lavapipe) vs CPU Reference
    assert.ok(VULKAN_LOADER && existsSync(VULKAN_LOADER), `Lavapipe vulkan-1.dll not found (${VULKAN_LOADER})`);
    assert.ok(LAVAPIPE_ICD && existsSync(LAVAPIPE_ICD), `Lavapipe ICD json not found (${LAVAPIPE_ICD})`);

    const gpuSrc = await readFile(GPU_KERNELS_TS, 'utf8');
    const { hirJson } = compileTsFilesToHir([{ path: '/src/kernels-gpu.ts', content: gpuSrc }], {
      rootFile: '/src/kernels-gpu.ts',
    });
    const histSpvPath = path.join(workDir, 'gpuSpatialBucketCount.spv');
    const stepSpvPath = path.join(workDir, 'gpuSwarmIntegrate.spv');
    runCoreIrUnified(hirJson, ['--emit=spirv', '--kernel=gpuSpatialBucketCount', `--out=${histSpvPath}`]);
    runCoreIrUnified(hirJson, ['--emit=spirv', '--kernel=gpuSwarmIntegrate', `--out=${stepSpvPath}`]);

    const histVal = validateSpirvBinary(await readFile(histSpvPath));
    const stepVal = validateSpirvBinary(await readFile(stepSpvPath));
    assert.deepEqual(histVal.workgroupSize, [256, 1, 1]);
    assert.equal(histVal.hasWorkgroupShared, true);
    assert.equal(histVal.hasBarrier, true);
    assert.ok(histVal.atomicOpCount >= 2, `expected >= 2 atomic ops, got ${histVal.atomicOpCount}`);
    assert.deepEqual(stepVal.workgroupSize, [256, 1, 1]);
    assert.equal(stepVal.hasWorkgroupShared, true);
    assert.equal(stepVal.hasBarrier, true);

    const gpuCliExe = buildGpuCliExe(workDir);
    const N = 4096;
    const gpuFrames = 20;
    const simParams = [1.25, 0.75, 0.5, 1.0, 16.0, 0.015625, 0.0, 0.0];
    const cpuRef = seedSwarmCpuArrays(N);

    const gpuDir = path.join(workDir, 'gpu-io');
    await mkdir(gpuDir, { recursive: true });
    const pxPath = path.join(gpuDir, 'px.bin');
    const pyPath = path.join(gpuDir, 'py.bin');
    const vxPath = path.join(gpuDir, 'vx.bin');
    const vyPath = path.join(gpuDir, 'vy.bin');
    const bktPath = path.join(gpuDir, 'buckets.bin');
    const binsInPath = path.join(gpuDir, 'bins_zero.bin');
    const binsOutPath = path.join(gpuDir, 'bins_out.bin');
    const zeroBins = new Uint32Array(256);

    await Promise.all([
      writeFile(pxPath, Buffer.from(cpuRef.posX.buffer)),
      writeFile(pyPath, Buffer.from(cpuRef.posY.buffer)),
      writeFile(vxPath, Buffer.from(cpuRef.velX.buffer)),
      writeFile(vyPath, Buffer.from(cpuRef.velY.buffer)),
      writeFile(binsInPath, Buffer.from(zeroBins.buffer)),
    ]);

    const fbytes = N * 4;
    let lastCpuBins = null;
    for (let f = 0; f < gpuFrames; f++) {
      lastCpuBins = stepSwarmCpuReference(cpuRef, simParams);
      const spec = {
        loaderPath: VULKAN_LOADER,
        icdPath: LAVAPIPE_ICD,
        memoryBudgetBytes: 16 * 1024 * 1024,
        buffers: [
          { name: 'posX', kind: 'storage', inputPath: pxPath, byteSize: fbytes, outputPath: pxPath },
          { name: 'posY', kind: 'storage', inputPath: pyPath, byteSize: fbytes, outputPath: pyPath },
          { name: 'velX', kind: 'storage', inputPath: vxPath, byteSize: fbytes, outputPath: vxPath },
          { name: 'velY', kind: 'storage', inputPath: vyPath, byteSize: fbytes, outputPath: vyPath },
          { name: 'buckets', kind: 'storage', byteSize: fbytes, outputPath: bktPath },
          { name: 'bins', kind: 'storage', inputPath: binsInPath, byteSize: 256 * 4, outputPath: binsOutPath },
          { name: 'params', kind: 'storage', f32Data: simParams },
        ],
        passes: [
          {
            spirvPath: histSpvPath,
            groups: [N / 256, 1, 1],
            bindings: [
              { binding: 0, addressSpace: 'storage_readonly', buffer: 'posX' },
              { binding: 1, addressSpace: 'storage_readonly', buffer: 'posY' },
              { binding: 2, addressSpace: 'storage_readwrite', buffer: 'buckets' },
              { binding: 3, addressSpace: 'storage_readwrite', buffer: 'bins' },
            ],
          },
          {
            spirvPath: stepSpvPath,
            groups: [N / 256, 1, 1],
            bindings: [
              { binding: 0, addressSpace: 'storage_readwrite', buffer: 'posX' },
              { binding: 1, addressSpace: 'storage_readwrite', buffer: 'posY' },
              { binding: 2, addressSpace: 'storage_readwrite', buffer: 'velX' },
              { binding: 3, addressSpace: 'storage_readwrite', buffer: 'velY' },
              { binding: 4, addressSpace: 'storage_readonly', buffer: 'buckets' },
              { binding: 5, addressSpace: 'storage_readonly', buffer: 'bins' },
              { binding: 6, addressSpace: 'storage_readonly', buffer: 'params' },
            ],
          },
        ],
      };
      const disp = spawnSync(gpuCliExe, ['--multi-pass-spec-stdin'], {
        input: JSON.stringify(spec),
        encoding: 'utf8',
        env: zigGpuEnv(),
        maxBuffer: 16 * 1024 * 1024,
      });
      assert.equal(disp.status, 0, `GPU multi-pass frame ${f} failed:\n${disp.stdout}\n${disp.stderr}`);
      const dispRep = JSON.parse(disp.stdout.trim());
      assert.equal(dispRep.status, 'ok');
      assert.equal(dispRep.passesExecuted, 2);
      assert.ok(dispRep.barriersEmitted >= 1);
    }

    const [rawBins, rawPx, rawPy, rawVx, rawVy] = await Promise.all([
      readFile(binsOutPath),
      readFile(pxPath),
      readFile(pyPath),
      readFile(vxPath),
      readFile(vyPath),
    ]);
    const gpuBins = new Uint32Array(rawBins.buffer, rawBins.byteOffset, 256);
    const gpuPx = new Float32Array(rawPx.buffer, rawPx.byteOffset, N);
    const gpuPy = new Float32Array(rawPy.buffer, rawPy.byteOffset, N);
    const gpuVx = new Float32Array(rawVx.buffer, rawVx.byteOffset, N);
    const gpuVy = new Float32Array(rawVy.buffer, rawVy.byteOffset, N);

    let binSum = 0;
    for (let b = 0; b < 256; b++) {
      assert.equal(gpuBins[b], lastCpuBins[b], `GPU spatial bin[${b}] mismatch: gpu=${gpuBins[b]} cpu=${lastCpuBins[b]}`);
      binSum += gpuBins[b];
    }
    assert.equal(binSum, N);

    for (let i = 0; i < N; i++) {
      for (const [field, exp, got] of [
        ['posX', cpuRef.posX[i], gpuPx[i]],
        ['posY', cpuRef.posY[i], gpuPy[i]],
        ['velX', cpuRef.velX[i], gpuVx[i]],
        ['velY', cpuRef.velY[i], gpuVy[i]],
      ]) {
        const cmp = compareDomainRelaxedOutcomes(exp, got, {
          domain: 'gpu',
          absTolerance: 1e-3,
          relTolerance: 1e-4,
        });
        assert.equal(cmp.ok, true, `GPU 4096x20 ${field}[${i}] mismatch: gpu=${got} cpu=${exp}`);
      }
    }

    // Part 4: Native C11 host `--gpu` Vulkan/Lavapipe verification flag
    const hostExe = await compileNativeHostExe(workDir);
    const hostGpuTmp = path.join(workDir, 'host-gpu-tmp');
    await mkdir(hostGpuTmp, { recursive: true });
    const hostGpu = runJsonExe(hostExe, [
      '--entities', '4096',
      '--frames', '20',
      '--threads', '2',
      '--gpu',
      '--gpu-cli', gpuCliExe,
      '--spirv-hist', histSpvPath,
      '--spirv-step', stepSpvPath,
      '--vk-loader', VULKAN_LOADER,
      '--vk-icd', LAVAPIPE_ICD,
      '--gpu-tmp', hostGpuTmp,
      '--verify-determinism',
    ]);
    assert.equal(hostGpu.status, 'ok', JSON.stringify(hostGpu));
    assert.equal(hostGpu.gpuMode, true);
    assert.equal(hostGpu.gpuVerified, true);
    assert.equal(hostGpu.gpuHistogramExact, true);
    assert.ok(hostGpu.gpuMaxAbsErr <= 1e-4, `host --gpu maxAbsErr too large: ${hostGpu.gpuMaxAbsErr}`);
    assert.equal(hostGpu.gcAllocDelta, 0);
    assert.equal(hostGpu.arenaUsedBytes, 0);
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});

test('E8 (d): Mid-Simulation 3-Stage FunctionCell Hot-Reload (native -> bytecode -> native) & Live tweaks/live.tweak.json Parameter Tweak', async () => {
  const workDir = path.join(resolveTempDir('e8-hot-reload-tweak'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  const session = new TsLiveHotReloadSession({ workDir: path.join(workDir, 'sess') });

  const makeLiveModule = (gravMultExpr) => `
let liveFrameCount: i32 = 0;

@no_alloc
@no_gc
@no_host_io
export function computeSwarmBehaviorForce(
  px: f32,
  py: f32,
  vx: f32,
  vy: f32,
  cellDensity: u32,
  gravW: f32,
): f32 {
  const pos = vec2f(px, py);
  const vel = vec2f(vx, vy);
  const toCenter = vecSub(vec2f(128.0, 128.0), pos);
  const density: f32 = toF32(cellDensity);
  const sep = vecScale(vecSub(pos, vec2f(136.0, 136.0)), density > 1.0 ? (0.0078125 * (density - 1.0)) : 0.0);
  const coh = vecScale(toCenter, 0.0078125);
  const grav = vecScale(toCenter, ${gravMultExpr});
  const align = vecScale(vecSub(vec2f(-toCenter.y * 0.0625, toCenter.x * 0.0625), vel), 0.09375);
  const accel = vecAdd(vecAdd(sep, align), vecAdd(coh, grav));
  return accel.x + accel.y;
}

export function stepLiveBehaviorFrame(px: f32, py: f32, vx: f32, vy: f32, density: u32, gravW: f32): f32 {
  liveFrameCount = liveFrameCount + 1;
  return computeSwarmBehaviorForce(px, py, vx, vy, density, gravW) + toF32(liveFrameCount);
}

export function getLiveFrameCount(): i32 {
  return liveFrameCount;
}
`;

  const v1Base = makeLiveModule('gravW * 0.00390625');
  const v2Native = makeLiveModule('gravW * 0.015625');
  const v3ThreePhase = makeLiveModule('gravW * 0.0625');

  try {
    // 1. Build flagship `.tmeta` and load it into the live `--serve` engine session
    const built = await buildTsfgProject(EXAMPLE_DIR, {
      outDir: path.join(workDir, 'proj-dist'),
      cacheDir: path.join(workDir, 'proj-cache'),
      clean: true,
    });
    const tmetaPath = path.join(workDir, 'flagship.tmeta');
    await writeFile(tmetaPath, built.outputs.tmetaBytes);

    const ready = await session.start(v1Base);
    assert.equal(ready.status, 'ready');

    const loaded = await session.loadEcsTmeta(tmetaPath);
    assert.equal(loaded.ok, true, JSON.stringify(loaded));
    assert.equal(loaded.registered, 7);

    // 2. Spawn 128 active entities (2 full chunks) and 64 sleeping entities (1 full chunk)
    const entities = [];
    for (let i = 0; i < 128; i++) {
      entities.push({
        components: {
          Position: { x: 64.0 + i * 0.25, y: 96.0 },
          Velocity: { vx: 2.0, vy: 1.0 },
          AgentState: { energy: 100.0, cooldown: 0, faction: 0, alive: true },
          SimParams: {
            separationWeight: 1.25,
            alignmentWeight: 0.75,
            cohesionWeight: 0.5,
            gravityWeight: 1.0,
            maxSpeed: 16.0,
            dt: 0.015625,
          },
        },
      });
    }
    for (let i = 0; i < 64; i++) {
      entities.push({
        components: {
          Position: { x: 10.0, y: 10.0 },
          Velocity: { vx: 2.0, vy: 1.0 },
          AgentState: { energy: 50.0, cooldown: 0, faction: 1, alive: true },
          SleepingTag: { reason: 1 },
          SimParams: {
            separationWeight: 1.25,
            alignmentWeight: 0.75,
            cohesionWeight: 0.5,
            gravityWeight: 1.0,
            maxSpeed: 16.0,
            dt: 0.015625,
          },
        },
      });
    }
    const spawned = await session.spawnEcsEntities({ entities });
    assert.equal(spawned.ok, true);
    assert.equal(spawned.liveCount, 192);

    const changedGravitySys = [
      {
        name: 'applyGravityBoost',
        accesses: [
          { component: 'Velocity', access: 'write' },
          { component: 'SimParams', access: 'read' },
        ],
        withComponents: ['AgentState'],
        withoutComponents: ['SleepingTag'],
        changedComponents: ['SimParams'],
        paramsF32: [0.015625],
        ops: [{ kind: 'f32_scale_add', dst: [0, 0], a: [1, 3], param: 0 }],
      },
    ];

    // Frame 1: runs on the 2 active chunks (skips sleeping chunk); vx = 2.0 + 1.0 * 0.015625 = 2.015625
    const step1 = await session.stepEcsSystems({ systems: changedGravitySys, steps: 1, workers: 4 });
    assert.equal(step1.ok, true, JSON.stringify(step1));
    assert.equal(step1.chunksProcessed, 2);
    assert.equal(step1.chunksSkippedUnchanged, 0);

    // Frame 2: steady-state frame -> 100% of active chunks skipped by Changed<SimParams>!
    const step2 = await session.stepEcsSystems({ systems: changedGravitySys, steps: 1, workers: 4 });
    assert.equal(step2.ok, true);
    assert.equal(step2.chunksProcessed, 0);
    assert.equal(step2.chunksSkippedUnchanged, 2);

    // 3. Apply live `examples/flagship-swarm-sim/tweaks/live.tweak.json` mid-simulation!
    const tweakPacket = JSON.parse(await readFile(LIVE_TWEAK_JSON, 'utf8'));
    assert.equal(tweakPacket.components.SimParams.gravityWeight, 2.4);
    const twRes = await session.applyTmetaTweak(tweakPacket);
    assert.equal(twRes.ok, true, JSON.stringify(twRes));
    assert.ok(twRes.applied > 0);

    // Next frame MUST immediately wake up Changed<SimParams> on the 2 active chunks with gravityWeight=2.4!
    const step3 = await session.stepEcsSystems({ systems: changedGravitySys, steps: 1, workers: 4 });
    assert.equal(step3.ok, true, JSON.stringify(step3));
    assert.equal(step3.chunksProcessed, 2);
    assert.equal(step3.chunksSkippedUnchanged, 0);

    const insp = await session.inspectEcsEntities({
      entities: [spawned.entities[0], spawned.entities[100], spawned.entities[140]],
    });
    assert.equal(insp.ok, true);
    assert.equal(insp.soaPackedBitExact, true, 'dual-column SoA + AoS must remain bit-exact after live tweak');
    assert.equal(insp.soaPackedMismatches, 0);
    const expectedActiveVx = Math.fround(Math.fround(2.0 + Math.fround(1.0 * 0.015625)) + Math.fround(2.4 * 0.015625));
    assert.equal(insp.entities[0].components.SimParams.fields.gravityWeight, Math.fround(2.4));
    assert.equal(insp.entities[0].components.Velocity.fields.vx, expectedActiveVx);
    assert.equal(insp.entities[1].components.Velocity.fields.vx, expectedActiveVx);
    assert.equal(insp.entities[2].components.Velocity.fields.vx, 2.0, 'sleeping entity must stay untouched');

    // 4. Mid-simulation 3-stage FunctionCell behavior patch (`native -> bytecode -> native`)!
    const callSample = async () => {
      const r = await session.call('stepLiveBehaviorFrame', [
        'f32:64.0', 'f32:96.0', 'f32:2.0', 'f32:1.0', 'u32:8', 'f32:2.4',
      ]);
      assert.equal(r.ok, true, JSON.stringify(r));
      return f32FromServeCall(r);
    };

    // Promote `computeSwarmBehaviorForce` to initial Native DLL tier (v2)
    const pInitNative = await session.applySourceUpdate(v2Native, { tier: 'native' });
    assert.equal(pInitNative.status, 'patched', JSON.stringify(pInitNative));
    assert.equal(pInitNative.applied[0].fn, 'computeSwarmBehaviorForce');
    assert.equal(pInitNative.applied[0].tier, 'patch_native');

    const valOldNative = await callSample(); // frame 1 on Old Native DLL
    assert.equal((await session.call('getLiveFrameCount', [])).i32, 1);

    // Apply 3-phase hot reload (`Old Native -> Immediate Verified Bytecode -> Background New Native DLL`)
    let sawBytecodePhase = false;
    let valBytecodePhase = 0;
    const p3p = await session.applySourceUpdate(v3ThreePhase, {
      tier: 'three_phase',
      waitForNative: true,
      onBytecodePhase: async (evt) => {
        sawBytecodePhase = true;
        assert.equal(evt.applied[0].fn, 'computeSwarmBehaviorForce');
        assert.equal(evt.applied[0].tier, 'patch_bytecode');
        valBytecodePhase = await callSample(); // frame 2 live on Verified Bytecode!
      },
    });
    assert.equal(p3p.status, 'patched', JSON.stringify(p3p));
    assert.equal(sawBytecodePhase, true);
    assert.equal(p3p.phase1Bytecode[0].tier, 'patch_bytecode');
    assert.equal(p3p.phase2Native[0].tier, 'patch_native');
    assert.equal(p3p.phase2Native[0].codeVersion > p3p.phase1Bytecode[0].codeVersion, true);

    const valNewNative = await callSample(); // frame 3 live on New Native DLL!
    assert.equal((await session.call('getLiveFrameCount', [])).i32, 3);

    // Extract pure force component (subtracting persistent frame counter 1, 2, 3) and assert measurable change + parity
    const forceOldNative = Math.fround(valOldNative - 1.0);
    const forceBytecode = Math.fround(valBytecodePhase - 2.0);
    const forceNewNative = Math.fround(valNewNative - 3.0);
    assert.ok(
      Math.abs(forceBytecode - forceOldNative) > 1.0,
      `patched behavior force must change measurably (old=${forceOldNative}, patched=${forceBytecode})`,
    );
    assert.equal(forceNewNative, forceBytecode, 'Phase 1 Bytecode and Phase 2 New Native DLL MUST produce identical force');
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});
