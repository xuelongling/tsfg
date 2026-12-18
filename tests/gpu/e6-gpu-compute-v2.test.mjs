// SPDX-License-Identifier: MIT
// E6 GPU Compute v2 End-to-End Verification Suite:
//   1. 2D/3D workgroup shared-memory tiled stencil, 3D parallel tree reduction, and `@value` + `Vec2f`
//      `WorkgroupShared<T>` compiled through real `tsfg-frontend.exe` -> `tsfg-core-ir.exe` (MLIR SPIR-V
//      Verifier + Serializer) -> live Vulkan 1.3 Lavapipe execution vs CPU Reference Oracle.
//   2. 65,536-element parallel histogram / spatial hash bucket counting + all 9 32-bit integer
//      `gpuAtomic*` ops (signed `i32` vs unsigned `u32` min/max distinction, `StorageBuffer` &
//      `WorkgroupShared`) vs CPU Reference Oracle.
//   3. Multi-pass Vulkan Compute Pipeline (`VkBufferMemoryBarrier`) + Zig `DynamicEcsWorld`
//      SoA <-> Vulkan multi-pass Pos/Vel bridge dual-layer sync & OOM/DeviceLost rollback.
//   4. Negative tests: `r11-gpu-shared-limit` (> 16 KiB), `r11-gpu-workgroup-size` (> 1024),
//      `r11-gpu-atomic-type` (float/bool/readonly) across frontend, Core-IR verifier, and JS spec verifier.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, statSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { compileTsFilesToHir, runCoreIrUnified } from '../../compiler/ts-driver.mjs';
import { validateSpirvBinary, verifyGpuKernelSpec } from '../../compiler/gpu-kernel-compiler.mjs';
import { compareDomainRelaxedOutcomes } from '../../tooling/diff-platform/diff-runner.mjs';
import {
  REPO_ROOT,
  resolveLavapipeDir,
  resolveTempDir,
  resolveVulkanConfig,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';

const ZIG = resolveZigExe();
const VK_CFG = resolveVulkanConfig();
const LAVAPIPE_DIR = resolveLavapipeDir() ?? 'E:\\tsfg-cache\\lavapipe';
const VULKAN_LOADER = path.join(LAVAPIPE_DIR, 'vulkan-1.dll');
const LAVAPIPE_ICD = VK_CFG.fallbackIcdPath ?? path.join(LAVAPIPE_DIR, 'lvp_icd.x86_64.json');
const CLI_DIR = path.join(resolveTempDir('e6-gpu-v2-cli'));
const CLI_EXE = path.join(CLI_DIR, 'tsfg-r11-gpu-e6.exe');

function zigEnv() {
  return resolveZigCacheEnv({
    VK_ICD_FILENAMES: LAVAPIPE_ICD,
  });
}

function isCliStale() {
  if (!existsSync(CLI_EXE)) return true;
  const exeMtime = statSync(CLI_EXE).mtimeMs;
  const deps = [
    'runtime/gpu-cli.zig',
    'runtime/vulkan-gpu.zig',
    'runtime/gpu/types.zig',
    'runtime/gpu/pipeline.zig',
    'runtime/gpu/compute-dispatch.zig',
    'runtime/gpu/shared-atomics.zig',
    'runtime/gpu/ecs-gpu-bridge.zig',
  ];
  for (const rel of deps) {
    const p = path.join(REPO_ROOT, rel);
    if (existsSync(p) && statSync(p).mtimeMs > exeMtime) return true;
  }
  return false;
}

async function ensureGpuCliBuilt() {
  if (!isCliStale()) return;
  await mkdir(CLI_DIR, { recursive: true });
  const build = spawnSync(
    ZIG,
    ['build-exe', '-O', 'ReleaseSafe', path.join(REPO_ROOT, 'runtime', 'gpu-cli.zig'), `-femit-bin=${CLI_EXE}`],
    {
      cwd: REPO_ROOT,
      encoding: 'utf8',
      env: zigEnv(),
      maxBuffer: 16 * 1024 * 1024,
    },
  );
  assert.equal(build.status, 0, `zig build-exe gpu-cli.zig failed:\n${build.stdout}\n${build.stderr}`);
}

async function compileTsKernelToSpirv(sourceText, kernelName, workDir) {
  const { hirJson } = compileTsFilesToHir([{ path: '/src/kernel.ts', content: sourceText }], {
    rootFile: '/src/kernel.ts',
  });
  const spvPath = path.join(workDir, `${kernelName}.spv`);
  const metaPath = path.join(workDir, `${kernelName}.meta.json`);
  runCoreIrUnified(hirJson, [
    '--emit=spirv',
    `--kernel=${kernelName}`,
    `--out=${spvPath}`,
    `--out-meta=${metaPath}`,
  ]);
  const spvBytes = await readFile(spvPath);
  const validation = validateSpirvBinary(spvBytes);
  const meta = JSON.parse(await readFile(metaPath, 'utf8'));
  return { spvPath, spvBytes, meta, validation };
}

function runDispatchSpec(spec) {
  const run = spawnSync(CLI_EXE, ['--dispatch-spec-stdin'], {
    input: JSON.stringify(spec),
    encoding: 'utf8',
    env: zigEnv(),
    maxBuffer: 32 * 1024 * 1024,
  });
  assert.equal(run.status, 0, `gpu-cli --dispatch-spec failed:\n${run.stdout}\n${run.stderr}`);
  return JSON.parse(run.stdout.trim());
}

function runMultiPassSpec(spec) {
  const run = spawnSync(CLI_EXE, ['--multi-pass-spec-stdin'], {
    input: JSON.stringify(spec),
    encoding: 'utf8',
    env: zigEnv(),
    maxBuffer: 32 * 1024 * 1024,
  });
  assert.equal(run.status, 0, `gpu-cli --multi-pass-spec failed:\n${run.stdout}\n${run.stderr}`);
  return JSON.parse(run.stdout.trim());
}

test('E6 (a) 2D Shared-Memory Tiled Stencil, 3D Tree Reduction, and @value/Vec2f WorkgroupShared vs CPU Reference Oracle', async () => {
  await ensureGpuCliBuilt();
  const workDir = path.join(resolveTempDir('e6-shared-3d'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    // 1. 2D 8x8 tiled 5-point stencil over a 16x16 grid (2x2 workgroups)
    const stencilTs = `
@gpu_kernel({ workgroupSize: [8, 8, 1] })
export function stencil2d(
  inp: StorageReadBuffer<f32>,
  out: StorageBuffer<f32>,
): void {
  const tile = declareWorkgroupShared<f32>(64);
  const lx: u32 = gpuLocalInvocationIdX();
  const ly: u32 = gpuLocalInvocationIdY();
  const wx: u32 = gpuWorkgroupIdX();
  const wy: u32 = gpuWorkgroupIdY();
  const li: u32 = gpuLocalInvocationIndex();

  const gx: u32 = wx * (8 as u32) + lx;
  const gy: u32 = wy * (8 as u32) + ly;
  const gIdx: u32 = gy * (16 as u32) + gx;

  tile[li] = inp[gIdx];
  gpuWorkgroupBarrier();

  const lxL: u32 = lx > (0 as u32) ? (lx - (1 as u32)) : (0 as u32);
  const lxR: u32 = lx < (7 as u32) ? (lx + (1 as u32)) : (7 as u32);
  const lyU: u32 = ly > (0 as u32) ? (ly - (1 as u32)) : (0 as u32);
  const lyD: u32 = ly < (7 as u32) ? (ly + (1 as u32)) : (7 as u32);

  const center: f32 = tile[ly * (8 as u32) + lx];
  const left: f32 = tile[ly * (8 as u32) + lxL];
  const right: f32 = tile[ly * (8 as u32) + lxR];
  const up: f32 = tile[lyU * (8 as u32) + lx];
  const down: f32 = tile[lyD * (8 as u32) + lx];
  const tileLen: f32 = toF32(tile.length);

  out[gIdx] = center * (4.0 as f32) + left + right + up + down + tileLen;
}
`;
    const st = await compileTsKernelToSpirv(stencilTs, 'stencil2d', workDir);
    assert.deepEqual(st.meta.workgroupDims, [8, 8, 1]);
    assert.equal(st.meta.totalSharedBytes, 256);
    assert.equal(st.validation.hasWorkgroupShared, true);
    assert.equal(st.validation.hasBarrier, true);
    assert.deepEqual(st.validation.workgroupSize, [8, 8, 1]);

    const gridW = 16;
    const gridH = 16;
    const input2d = new Float32Array(gridW * gridH);
    for (let y = 0; y < gridH; y++) {
      for (let x = 0; x < gridW; x++) {
        input2d[y * gridW + x] = Math.fround((y * 3 + x) * 0.25 + 1.0);
      }
    }
    const out2dPath = path.join(workDir, 'stencil2d_out.bin');
    const rep2d = runDispatchSpec({
      loaderPath: VULKAN_LOADER,
      icdPath: LAVAPIPE_ICD,
      memoryBudgetBytes: 4 * 1024 * 1024,
      spirvPath: st.spvPath,
      groups: [2, 2, 1],
      bindings: [
        { binding: 0, addressSpace: 'storage_readonly', f32Data: Array.from(input2d) },
        { binding: 1, addressSpace: 'storage_readwrite', byteSize: input2d.byteLength, outputPath: out2dPath },
      ],
    });
    assert.equal(rep2d.status, 'ok');
    assert.deepEqual(rep2d.workgroupSize, [8, 8, 1]);

    const raw2d = await readFile(out2dPath);
    const gpu2d = new Float32Array(raw2d.buffer, raw2d.byteOffset, gridW * gridH);
    for (let wy = 0; wy < 2; wy++) {
      for (let wx = 0; wx < 2; wx++) {
        for (let ly = 0; ly < 8; ly++) {
          for (let lx = 0; lx < 8; lx++) {
            const gx = wx * 8 + lx;
            const gy = wy * 8 + ly;
            const c = input2d[gy * gridW + gx];
            const l = input2d[gy * gridW + (wx * 8 + Math.max(0, lx - 1))];
            const r = input2d[gy * gridW + (wx * 8 + Math.min(7, lx + 1))];
            const u = input2d[(wy * 8 + Math.max(0, ly - 1)) * gridW + gx];
            const d = input2d[(wy * 8 + Math.min(7, ly + 1)) * gridW + gx];
            const expected = Math.fround(c * 4.0 + l + r + u + d + 64.0);
            const cmp = compareDomainRelaxedOutcomes(expected, gpu2d[gy * gridW + gx], {
              domain: 'gpu',
              absTolerance: 1e-4,
              relTolerance: 1e-4,
            });
            assert.equal(cmp.ok, true, `stencil2d mismatch at (${gx},${gy}): got ${gpu2d[gy * gridW + gx]} expected ${expected}`);
          }
        }
      }
    }

    // 2. 3D workgroup [4, 4, 2] tree reduction over 2x2x2 = 8 workgroups (256 elements)
    const reduce3dTs = `
@gpu_kernel({ workgroupSize: [4, 4, 2] })
export function reduce3d(
  inp: StorageReadBuffer<f32>,
  wgSums: StorageBuffer<f32>,
): void {
  const scratch = declareWorkgroupShared<f32>(32);
  const wx: u32 = gpuWorkgroupIdX();
  const wy: u32 = gpuWorkgroupIdY();
  const wz: u32 = gpuWorkgroupIdZ();
  const lx: u32 = gpuLocalInvocationIdX();
  const ly: u32 = gpuLocalInvocationIdY();
  const lz: u32 = gpuLocalInvocationIdZ();
  const li: u32 = gpuLocalInvocationIndex();

  const wgIdx: u32 = (wz * (2 as u32) + wy) * (2 as u32) + wx;
  const flatLocal: u32 = (lz * (4 as u32) + ly) * (4 as u32) + lx;
  scratch[li] = inp[wgIdx * (32 as u32) + flatLocal];
  gpuWorkgroupBarrier();

  let stride: u32 = 16 as u32;
  while (stride > (0 as u32)) {
    if (li < stride) {
      scratch[li] = scratch[li] + scratch[li + stride];
    }
    gpuWorkgroupBarrier();
    stride = (stride >>> (1 as i32)) as u32;
  }
  if (li === (0 as u32)) {
    wgSums[wgIdx] = scratch[0];
  }
}
`;
    const r3 = await compileTsKernelToSpirv(reduce3dTs, 'reduce3d', workDir);
    assert.deepEqual(r3.meta.workgroupDims, [4, 4, 2]);
    assert.equal(r3.meta.totalSharedBytes, 128);
    assert.equal(r3.validation.hasWorkgroupShared, true);
    assert.equal(r3.validation.hasBarrier, true);

    const input3d = new Float32Array(256);
    for (let i = 0; i < 256; i++) input3d[i] = Math.fround((i % 13) * 0.5 + 1.0);
    const out3dPath = path.join(workDir, 'reduce3d_out.bin');
    const rep3d = runDispatchSpec({
      loaderPath: VULKAN_LOADER,
      icdPath: LAVAPIPE_ICD,
      memoryBudgetBytes: 4 * 1024 * 1024,
      spirvPath: r3.spvPath,
      groups: [2, 2, 2],
      bindings: [
        { binding: 0, addressSpace: 'storage_readonly', f32Data: Array.from(input3d) },
        { binding: 1, addressSpace: 'storage_readwrite', byteSize: 8 * 4, outputPath: out3dPath },
      ],
    });
    assert.equal(rep3d.status, 'ok');
    const raw3d = await readFile(out3dPath);
    const gpuSums = new Float32Array(raw3d.buffer, raw3d.byteOffset, 8);
    for (let wg = 0; wg < 8; wg++) {
      let refSum = 0;
      for (let k = 0; k < 32; k++) refSum += input3d[wg * 32 + k];
      const cmp = compareDomainRelaxedOutcomes(Math.fround(refSum), gpuSums[wg], {
        domain: 'gpu',
        absTolerance: 1e-3,
        relTolerance: 1e-4,
      });
      assert.equal(cmp.ok, true, `reduce3d mismatch at wg=${wg}: got ${gpuSums[wg]} expected ${refSum}`);
    }

    // 3. @value struct with Vec2f stored in WorkgroupShared<TileCell>
    const structSharedTs = `
@value
class TileCell {
  pos: Vec2f;
  weight: f32;
  constructor(pos: Vec2f, weight: f32) {
    this.pos = pos;
    this.weight = weight;
  }
}

@gpu_kernel({ workgroupSize: [8, 2, 1] })
export function sharedStructKernel(
  inp: StorageReadBuffer<f32>,
  out: StorageBuffer<f32>,
): void {
  const cells = declareWorkgroupShared<TileCell>(16);
  const li: u32 = gpuLocalInvocationIndex();
  const v: f32 = inp[li];
  cells[li] = new TileCell(vec2f(v, v * (2.0 as f32)), 0.5 as f32);
  gpuWorkgroupBarrier();
  const partner: u32 = (15 as u32) - li;
  out[li] = cells[partner].pos.x + cells[partner].pos.y + cells[partner].weight;
}
`;
    const ss = await compileTsKernelToSpirv(structSharedTs, 'sharedStructKernel', workDir);
    assert.equal(ss.meta.totalSharedBytes, 256);
    const ssIn = Array.from({ length: 16 }, (_, i) => Math.fround(i + 1.0));
    const ssOutPath = path.join(workDir, 'struct_shared_out.bin');
    runDispatchSpec({
      loaderPath: VULKAN_LOADER,
      icdPath: LAVAPIPE_ICD,
      memoryBudgetBytes: 4 * 1024 * 1024,
      spirvPath: ss.spvPath,
      groups: [1, 1, 1],
      bindings: [
        { binding: 0, addressSpace: 'storage_readonly', f32Data: ssIn },
        { binding: 1, addressSpace: 'storage_readwrite', byteSize: 16 * 4, outputPath: ssOutPath },
      ],
    });
    const rawSs = await readFile(ssOutPath);
    const gpuSs = new Float32Array(rawSs.buffer, rawSs.byteOffset, 16);
    for (let i = 0; i < 16; i++) {
      const p = 15 - i;
      const expected = Math.fround(ssIn[p] + ssIn[p] * 2.0 + 0.5);
      assert.equal(compareDomainRelaxedOutcomes(expected, gpuSs[i], { domain: 'gpu', absTolerance: 1e-4, relTolerance: 1e-4 }).ok, true);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('E6 (b) 65,536-Element Parallel Histogram / Spatial Hash & All 9 32-bit Integer Atomics (Signed & Unsigned) vs CPU Oracle', async () => {
  await ensureGpuCliBuilt();
  const workDir = path.join(resolveTempDir('e6-atomics'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    // 1. 65,536-element two-level spatial hash histogram (WorkgroupShared atomicAdd -> global atomicAdd/Max/CAS)
    const histTs = `
@gpu_kernel({ workgroupSize: 256 })
export function spatialHistogram64k(
  keys: StorageReadBuffer<u32>,
  globalBins: StorageBuffer<u32>,
  stats: StorageBuffer<u32>,
): void {
  const localBins = declareWorkgroupShared<u32>(64);
  const li: u32 = gpuLocalInvocationIndex();
  const gid: u32 = gpuGlobalInvocationIdX();
  const wg: u32 = gpuWorkgroupIdX();

  if (li < (64 as u32)) {
    localBins[li] = 0 as u32;
  }
  gpuWorkgroupBarrier();

  const k: u32 = keys[gid];
  const hashed: u32 = ((((k * (2654435761 as u32)) as u32) >>> (26 as i32)) & (63 as u32)) as u32;
  gpuAtomicAdd(localBins, hashed, 1 as u32);
  gpuWorkgroupBarrier();

  if (li < (64 as u32)) {
    const c: u32 = localBins[li];
    if (c > (0 as u32)) {
      gpuAtomicAdd(globalBins, li, c);
      gpuAtomicMax(stats, 0 as u32, c);
      gpuAtomicCompareExchange(stats, 1 as u32, 0 as u32, wg + (1 as u32));
    }
  }
}
`;
    const hs = await compileTsKernelToSpirv(histTs, 'spatialHistogram64k', workDir);
    assert.equal(hs.validation.hasWorkgroupShared, true);
    assert.equal(hs.validation.hasBarrier, true);
    assert.ok(hs.validation.atomicOpCount >= 4, `expected >= 4 OpAtomic* ops, got ${hs.validation.atomicOpCount}`);

    const N = 65536;
    const keysU32 = new Uint32Array(N);
    const refBins = new Uint32Array(64);
    let refMaxLocalBin = 0;
    for (let wg = 0; wg < 256; wg++) {
      const localRef = new Uint32Array(64);
      for (let li = 0; li < 256; li++) {
        const idx = wg * 256 + li;
        const key = ((idx * 1103515245 + 12345) >>> 0);
        keysU32[idx] = key;
        const h = (Math.imul(key, 2654435761) >>> 26) & 63;
        localRef[h] += 1;
        refBins[h] += 1;
      }
      for (let b = 0; b < 64; b++) {
        if (localRef[b] > refMaxLocalBin) refMaxLocalBin = localRef[b];
      }
    }

    const keysPath = path.join(workDir, 'keys64k.bin');
    const binsOutPath = path.join(workDir, 'bins_out.bin');
    const statsOutPath = path.join(workDir, 'stats_out.bin');
    await writeFile(keysPath, Buffer.from(keysU32.buffer, keysU32.byteOffset, keysU32.byteLength));

    const repHist = runDispatchSpec({
      loaderPath: VULKAN_LOADER,
      icdPath: LAVAPIPE_ICD,
      memoryBudgetBytes: 8 * 1024 * 1024,
      spirvPath: hs.spvPath,
      groups: [256, 1, 1],
      bindings: [
        { binding: 0, addressSpace: 'storage_readonly', inputPath: keysPath, byteSize: keysU32.byteLength },
        { binding: 1, addressSpace: 'storage_readwrite', u32Data: new Array(64).fill(0), outputPath: binsOutPath },
        { binding: 2, addressSpace: 'storage_readwrite', u32Data: [0, 0, 0, 0], outputPath: statsOutPath },
      ],
    });
    assert.equal(repHist.status, 'ok');

    const rawBins = await readFile(binsOutPath);
    const gpuBins = new Uint32Array(rawBins.buffer, rawBins.byteOffset, 64);
    let totalCounted = 0;
    for (let b = 0; b < 64; b++) {
      assert.equal(gpuBins[b], refBins[b], `histogram bin[${b}] mismatch: gpu=${gpuBins[b]} ref=${refBins[b]}`);
      totalCounted += gpuBins[b];
    }
    assert.equal(totalCounted, N);

    const rawStats = await readFile(statsOutPath);
    const gpuStats = new Uint32Array(rawStats.buffer, rawStats.byteOffset, 4);
    assert.equal(gpuStats[0], refMaxLocalBin, `gpuAtomicMax peak local bin mismatch: gpu=${gpuStats[0]} ref=${refMaxLocalBin}`);
    assert.ok(gpuStats[1] >= 1 && gpuStats[1] <= 256, `gpuAtomicCompareExchange winner out of range: ${gpuStats[1]}`);

    // 2. All 9 32-bit integer atomics (verifying signed i32 vs unsigned u32 min/max & CAS operand order!)
    const all9Ts = `
@gpu_kernel({ workgroupSize: 64 })
export function allNineAtomics(
  uBuf: StorageBuffer<u32>,
  iBuf: StorageBuffer<i32>,
  casOut: StorageBuffer<u32>,
): void {
  const li: u32 = gpuLocalInvocationIndex();
  // uBuf[0]: Add (0 + sum 1..64 = 2080)
  gpuAtomicAdd(uBuf, 0 as u32, li + (1 as u32));
  // uBuf[1]: Sub (10000 - 64*5 = 9680)
  gpuAtomicSub(uBuf, 1 as u32, 5 as u32);
  // uBuf[2]: UMin (init 0xFFFFFFFF; candidates 100 + li -> min = 100)
  gpuAtomicMin(uBuf, 2 as u32, (100 as u32) + li);
  // uBuf[3]: UMax (init 0; candidates 0x80000000 + li -> max = 0x8000003F, proves unsigned!)
  gpuAtomicMax(uBuf, 3 as u32, (2147483648 as u32) + li);
  // uBuf[4]: And (init 0xFFFFFFFF; thread li clears bit li when li < 8 -> clears bits 0..7 -> 0xFFFFFF00)
  if (li < (8 as u32)) {
    const bitMask: u32 = ((1 as u32) << toI32(li)) as u32;
    gpuAtomicAnd(uBuf, 4 as u32, (~bitMask) as u32);
  }
  // uBuf[5]: Or (init 0; threads 0..15 set bits 0..15 -> 0x0000FFFF)
  if (li < (16 as u32)) {
    const bitMask2: u32 = ((1 as u32) << toI32(li)) as u32;
    gpuAtomicOr(uBuf, 5 as u32, bitMask2);
  }
  // uBuf[6]: Xor (init 0; threads 0..63 XOR (li + 1))
  gpuAtomicXor(uBuf, 6 as u32, li + (1 as u32));
  // uBuf[7]: Exchange (single thread 0 swaps 42 -> 999 and stores old value in casOut[0])
  if (li === (0 as u32)) {
    casOut[0] = gpuAtomicExchange(uBuf, 7 as u32, 999 as u32);
    // CAS miss: expected 111 != actual 999 -> must NOT overwrite, returns 999
    casOut[1] = gpuAtomicCompareExchange(uBuf, 7 as u32, 111 as u32, 777 as u32);
    // CAS hit: expected 999 === actual 999 -> overwrites with 1234, returns 999
    casOut[2] = gpuAtomicCompareExchange(uBuf, 7 as u32, 999 as u32, 1234 as u32);
    casOut[3] = uBuf[7];
  }
  // Signed i32 Min/Max distinction (negative numbers < positive numbers!):
  // iBuf[0]: SMin (init 1000; candidates (li as i32) - 50 -> min = -50)
  const sVal: i32 = toI32(li) - (50 as i32);
  gpuAtomicMin(iBuf, 0 as u32, sVal);
  // iBuf[1]: SMax (init -1000; candidates -100 + (li as i32) -> max = -37; unsigned would pick wrong sign!)
  const sNeg: i32 = (-100 as i32) + toI32(li);
  gpuAtomicMax(iBuf, 1 as u32, sNeg);
}
`;
    const a9 = await compileTsKernelToSpirv(all9Ts, 'allNineAtomics', workDir);
    assert.ok(a9.validation.atomicOpCount >= 12, `expected >= 12 atomic ops, got ${a9.validation.atomicOpCount}`);

    const uOutPath = path.join(workDir, 'all9_u.bin');
    const iOutPath = path.join(workDir, 'all9_i.bin');
    const cOutPath = path.join(workDir, 'all9_c.bin');
    runDispatchSpec({
      loaderPath: VULKAN_LOADER,
      icdPath: LAVAPIPE_ICD,
      memoryBudgetBytes: 4 * 1024 * 1024,
      spirvPath: a9.spvPath,
      groups: [1, 1, 1],
      bindings: [
        { binding: 0, addressSpace: 'storage_readwrite', u32Data: [0, 10000, 0xffffffff, 0, 0xffffffff, 0, 0, 42], outputPath: uOutPath },
        { binding: 1, addressSpace: 'storage_readwrite', i32Data: [1000, -1000, 0, 0], outputPath: iOutPath },
        { binding: 2, addressSpace: 'storage_readwrite', u32Data: [0, 0, 0, 0], outputPath: cOutPath },
      ],
    });

    const uRaw = await readFile(uOutPath);
    const iRaw = await readFile(iOutPath);
    const cRaw = await readFile(cOutPath);
    const uRes = new Uint32Array(uRaw.buffer, uRaw.byteOffset, 8);
    const iRes = new Int32Array(iRaw.buffer, iRaw.byteOffset, 4);
    const cRes = new Uint32Array(cRaw.buffer, cRaw.byteOffset, 4);

    let refXor = 0;
    for (let i = 1; i <= 64; i++) refXor ^= i;
    assert.equal(uRes[0], 2080, 'gpuAtomicAdd u32 mismatch');
    assert.equal(uRes[1], 9680, 'gpuAtomicSub u32 mismatch');
    assert.equal(uRes[2], 100, 'gpuAtomicMin u32 mismatch');
    assert.equal(uRes[3], 0x8000003f, 'gpuAtomicMax u32 unsigned mismatch');
    assert.equal(uRes[4], 0xffffff00, 'gpuAtomicAnd u32 mismatch');
    assert.equal(uRes[5], 0x0000ffff, 'gpuAtomicOr u32 mismatch');
    assert.equal(uRes[6], refXor >>> 0, 'gpuAtomicXor u32 mismatch');
    assert.equal(uRes[7], 1234, 'gpuAtomicCompareExchange final value mismatch');
    assert.equal(cRes[0], 42, 'gpuAtomicExchange old value mismatch');
    assert.equal(cRes[1], 999, 'gpuAtomicCompareExchange miss return mismatch');
    assert.equal(cRes[2], 999, 'gpuAtomicCompareExchange hit return mismatch');
    assert.equal(cRes[3], 1234, 'gpuAtomicCompareExchange post-hit value mismatch');
    assert.equal(iRes[0], -50, 'gpuAtomicMin signed i32 mismatch (must use OpAtomicSMin)');
    assert.equal(iRes[1], -37, 'gpuAtomicMax signed i32 mismatch (must use OpAtomicSMax)');
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('E6 (c) Multi-Pass Pos/Vel Compute Pipeline (VkBufferMemoryBarrier) & DynamicEcsWorld SoA<->Vulkan Bridge Tests', async () => {
  await ensureGpuCliBuilt();
  const workDir = path.join(resolveTempDir('e6-multipass'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const multiPassTs = `
@gpu_kernel({ workgroupSize: 64 })
export function pass1Accel(
  vel: StorageBuffer<f32>,
  accel: StorageReadBuffer<f32>,
  dt: UniformBuffer<f32>,
): void {
  const i: u32 = gpuGlobalInvocationIdX();
  vel[i] = vel[i] + accel[i] * dt.value;
}

@gpu_kernel({ workgroupSize: 64 })
export function pass2Integrate(
  pos: StorageBuffer<f32>,
  vel: StorageReadBuffer<f32>,
  dt: UniformBuffer<f32>,
): void {
  const i: u32 = gpuGlobalInvocationIdX();
  pos[i] = pos[i] + vel[i] * dt.value;
}
`;
    const p1 = await compileTsKernelToSpirv(multiPassTs, 'pass1Accel', workDir);
    const p2 = await compileTsKernelToSpirv(multiPassTs, 'pass2Integrate', workDir);

    const N = 1024;
    const dt = 0.25;
    const posInit = Array.from({ length: N }, (_, i) => Math.fround(i * 0.5));
    const velInit = Array.from({ length: N }, (_, i) => Math.fround((i % 19) - 9.0));
    const accelIn = Array.from({ length: N }, (_, i) => Math.fround(((i % 7) - 3) * 0.5));

    const posOutPath = path.join(workDir, 'pos_out.bin');
    const velOutPath = path.join(workDir, 'vel_out.bin');

    const rep = runMultiPassSpec({
      loaderPath: VULKAN_LOADER,
      icdPath: LAVAPIPE_ICD,
      memoryBudgetBytes: 8 * 1024 * 1024,
      buffers: [
        { name: 'pos', kind: 'storage', f32Data: posInit, outputPath: posOutPath },
        { name: 'vel', kind: 'storage', f32Data: velInit, outputPath: velOutPath },
        { name: 'accel', kind: 'storage', f32Data: accelIn },
        { name: 'dt', kind: 'uniform', f32Data: [dt, 0, 0, 0] },
      ],
      passes: [
        {
          spirvPath: p1.spvPath,
          groups: [N / 64, 1, 1],
          bindings: [
            { binding: 0, addressSpace: 'storage_readwrite', buffer: 'vel' },
            { binding: 1, addressSpace: 'storage_readonly', buffer: 'accel' },
            { binding: 2, addressSpace: 'uniform', buffer: 'dt' },
          ],
        },
        {
          spirvPath: p2.spvPath,
          groups: [N / 64, 1, 1],
          bindings: [
            { binding: 0, addressSpace: 'storage_readwrite', buffer: 'pos' },
            { binding: 1, addressSpace: 'storage_readonly', buffer: 'vel' },
            { binding: 2, addressSpace: 'uniform', buffer: 'dt' },
          ],
        },
      ],
    });
    assert.equal(rep.status, 'ok');
    assert.equal(rep.passesExecuted, 2);
    assert.ok(rep.barriersEmitted >= 1, 'expected explicit VkBufferMemoryBarrier between Pass 1 and Pass 2');

    const rawVel = await readFile(velOutPath);
    const rawPos = await readFile(posOutPath);
    const gpuVel = new Float32Array(rawVel.buffer, rawVel.byteOffset, N);
    const gpuPos = new Float32Array(rawPos.buffer, rawPos.byteOffset, N);
    for (let i = 0; i < N; i++) {
      const expVel = Math.fround(velInit[i] + Math.fround(accelIn[i] * dt));
      const expPos = Math.fround(posInit[i] + Math.fround(expVel * dt));
      assert.equal(compareDomainRelaxedOutcomes(expVel, gpuVel[i], { domain: 'gpu', absTolerance: 1e-4, relTolerance: 1e-4 }).ok, true);
      assert.equal(compareDomainRelaxedOutcomes(expPos, gpuPos[i], { domain: 'gpu', absTolerance: 1e-4, relTolerance: 1e-4 }).ok, true);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }

  // Run embedded Zig tests covering DynamicEcsWorld 200-entity 4-chunk SoA<->Vulkan multi-pass sync
  // (SoA + AoS dual-layer mirror) and OOM / DeviceLost / BorrowConflict zero-partial-write rollback!
  const zigRes = spawnSync(ZIG, ['test', path.join(REPO_ROOT, 'runtime', 'vulkan-gpu.zig')], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    env: zigEnv(),
    maxBuffer: 16 * 1024 * 1024,
  });
  assert.equal(zigRes.status, 0, `zig test runtime/vulkan-gpu.zig failed:\n${zigRes.stdout}\n${zigRes.stderr}`);
});

test('E6 (d) Negative Diagnostics: r11-gpu-shared-limit, r11-gpu-workgroup-size, r11-gpu-atomic-type (Frontend, Core-IR & Spec Verifier)', () => {
  // 1. Real tsfg-frontend.exe diagnostics
  const frontendNegCases = [
    {
      name: 'shared > 16 KiB single',
      code: 'r11-gpu-shared-limit',
      src: `@gpu_kernel({ workgroupSize: 64 })
export function k(b: StorageBuffer<u32>): void {
  const s = declareWorkgroupShared<u32>(4097);
  b[0] = s[0];
}`,
    },
    {
      name: 'shared > 16 KiB summed',
      code: 'r11-gpu-shared-limit',
      src: `@gpu_kernel({ workgroupSize: 64 })
export function k(b: StorageBuffer<f32>): void {
  const a = declareWorkgroupShared<f32>(2048);
  const c = declareWorkgroupShared<f32>(2049);
  b[0] = a[0] + c[0];
}`,
    },
    {
      name: '3D workgroupSize product > 1024',
      code: 'r11-gpu-workgroup-size',
      src: `@gpu_kernel({ workgroupSize: [32, 32, 2] })
export function k(b: StorageBuffer<u32>): void { b[0] = 1 as u32; }`,
    },
    {
      name: 'scalar workgroupSize > 1024',
      code: 'r11-gpu-workgroup-size',
      src: `@gpu_kernel({ workgroupSize: 2048 })
export function k(b: StorageBuffer<u32>): void { b[0] = 1 as u32; }`,
    },
    {
      name: 'atomic on f32 StorageBuffer',
      code: 'r11-gpu-atomic-type',
      src: `@gpu_kernel({ workgroupSize: 64 })
export function k(b: StorageBuffer<f32>): void {
  const i: u32 = gpuGlobalInvocationIdX();
  gpuAtomicAdd(b, i, 1.0 as f32);
}`,
    },
    {
      name: 'atomic on bool StorageBuffer',
      code: 'r11-gpu-atomic-type',
      src: `@gpu_kernel({ workgroupSize: 64 })
export function k(b: StorageBuffer<bool>): void {
  const i: u32 = gpuGlobalInvocationIdX();
  gpuAtomicExchange(b, i, true);
}`,
    },
    {
      name: 'atomic on readonly StorageReadBuffer',
      code: 'r11-gpu-atomic-type',
      src: `@gpu_kernel({ workgroupSize: 64 })
export function k(b: StorageReadBuffer<u32>): void {
  const i: u32 = gpuGlobalInvocationIdX();
  gpuAtomicAdd(b, i, 1 as u32);
}`,
    },
  ];

  for (const tc of frontendNegCases) {
    assert.throws(
      () => compileTsFilesToHir([{ path: '/src/neg.ts', content: tc.src }], { rootFile: '/src/neg.ts' }),
      new RegExp(tc.code),
      `frontend must reject '${tc.name}' with ${tc.code}`,
    );
  }

  // 2. Direct Core-IR HIR verifier negative tests (independent defense-in-depth inside tsfg-core-ir.exe!)
  const makeSyntheticHir = (gpuKernel, body = []) =>
    JSON.stringify({
      schemaVersion: 'tsfg.hir.v1',
      target: 'windows-x86_64-msvc',
      rootFile: '/src/synth.ts',
      modules: [{ path: '/src/synth.ts', imports: [], exports: {}, initFnId: '', globalIds: [] }],
      initOrder: [],
      types: [],
      globals: [],
      functions: [
        {
          id: 'fn:/src/synth.ts:k',
          name: 'k',
          kind: 'gpu_kernel',
          modulePath: '/src/synth.ts',
          params: [],
          returnType: 'void',
          effects: [],
          gpuKernel,
          body,
        },
      ],
      exports: {},
    });

  assert.throws(
    () =>
      runCoreIrUnified(
        makeSyntheticHir({
          name: 'k',
          workgroupSize: 64,
          workgroupDims: [64, 1, 1],
          bindings: [{ paramIndex: 0, name: 'b', binding: 0, addressSpace: 'storage_readwrite', elementType: 'u32' }],
          sharedBuffers: [{ name: 'shared_0', elementType: 'u32', count: 4097, byteSize: 16388 }],
          totalSharedBytes: 16388,
        }),
        ['--emit=spirv', '--kernel=k'],
      ),
    /r11-gpu-shared-limit/,
  );

  assert.throws(
    () =>
      runCoreIrUnified(
        makeSyntheticHir({
          name: 'k',
          workgroupSize: 2048,
          workgroupDims: [16, 16, 8],
          bindings: [{ paramIndex: 0, name: 'b', binding: 0, addressSpace: 'storage_readwrite', elementType: 'u32' }],
        }),
        ['--emit=spirv', '--kernel=k'],
      ),
    /r11-gpu-workgroup-size/,
  );

  assert.throws(
    () =>
      runCoreIrUnified(
        makeSyntheticHir(
          {
            name: 'k',
            workgroupSize: 64,
            workgroupDims: [64, 1, 1],
            bindings: [{ paramIndex: 0, name: 'b', binding: 0, addressSpace: 'storage_readwrite', elementType: 'f32' }],
          },
          [
            {
              kind: 'expr',
              expr: {
                kind: 'gpu_atomic',
                op: 'gpuAtomicAdd',
                type: 'f32',
                ownerType: 'f32',
                receiver: { kind: 'local', name: 'b', type: 'StorageBuffer<f32>' },
                args: [
                  { kind: 'int_lit', type: 'u32', intVal: '0' },
                  { kind: 'float_lit', type: 'f32', floatVal: '1.0' },
                ],
              },
            },
          ],
        ),
        ['--emit=spirv', '--kernel=k'],
      ),
    /r11-gpu-atomic-type/,
  );

  // 3. JS verifyGpuKernelSpec negative tests
  const baseSpec = {
    name: 'v2_spec',
    workgroupDims: [8, 8, 2],
    explicitTransfers: true,
    effects: [],
    bindings: [{ binding: 0, bufferName: 'out', addressSpace: 'storage_readwrite', elementType: 'u32' }],
  };
  assert.equal(verifyGpuKernelSpec(baseSpec).workgroupSize, 128);
  assert.throws(() => verifyGpuKernelSpec({ ...baseSpec, workgroupDims: [32, 32, 2] }), /r11-gpu-workgroup-size/);
  assert.throws(
    () => verifyGpuKernelSpec({ ...baseSpec, sharedBuffers: [{ name: 's', elementType: 'u32', count: 4097 }] }),
    /r11-gpu-shared-limit/,
  );
  assert.throws(
    () => verifyGpuKernelSpec({ ...baseSpec, atomics: [{ op: 'gpuAtomicAdd', target: 'out', elementType: 'f32' }] }),
    /r11-gpu-atomic-type/,
  );
});
