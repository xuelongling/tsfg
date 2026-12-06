// SPDX-License-Identifier: MIT
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  compileTsGpuKernelToSpirv,
  emitSpirv13ComputeKernel,
  runCpuGpuReference,
  validateSpirvBinary,
  verifyGpuKernelSpec,
} from '../../compiler/r11-gpu-kernel-compiler.mjs';
import { compareDomainRelaxedOutcomes } from '../../tooling/diff-platform/r08-diff-runner.mjs';
import { resolveTempDir, resolveVulkanConfig, resolveZigCacheEnv, resolveZigExe } from '../../compiler/tsfg-paths.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const ZIG = resolveZigExe();
const VK_CFG = resolveVulkanConfig();
const VULKAN_LOADER = 'E:\\tsfg-cache\\lavapipe\\vulkan-1.dll';
const LAVAPIPE_ICD = VK_CFG.fallbackIcdPath ?? 'E:\\tsfg-cache\\lavapipe\\lvp_icd.x86_64.json';
const CLI_EXE = path.join('E:\\tsfg-build\\m5-worktree', 'tsfg-r11-gpu.exe');

function zigEnv() {
  return resolveZigCacheEnv({
    ZIG_LOCAL_CACHE_DIR: 'E:\\tsfg-build\\zig-local-cache',
    ZIG_GLOBAL_CACHE_DIR: 'E:\\tsfg-build\\zig-global-cache',
    VK_ICD_FILENAMES: LAVAPIPE_ICD,
  });
}

function ensureR11CliBuilt() {
  if (existsSync(CLI_EXE)) return;
  const build = spawnSync(ZIG, ['build-exe', '-O', 'ReleaseSafe', path.join(REPO_ROOT, 'runtime', 'r11-gpu-cli.zig'), `-femit-bin=${CLI_EXE}`], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(build.status, 0, `zig build-exe r11-gpu-cli.zig failed:\n${build.stderr}`);
}

/**
 * Emit a spec-compliant SPIR-V 1.3 compute shader with UniformBuffer (binding 0),
 * readonly StorageBuffer (binding 1), readwrite StorageBuffer (binding 2),
 * PushConstant (`{ bias: f32 }`), custom entry point `"tsfg_scale_bias"`, and `LocalSize(wgX, 1, 1)`.
 */
function emitSpirv13UboPushConstKernel(elementCount, wgX, subtractBias) {
  const words = [];
  const ins = (op, ...ops) => {
    words.push((((1 + ops.length) & 0xffff) << 16) | (op & 0xffff));
    for (const o of ops) words.push(o >>> 0);
  };
  const ID_FN = 1, ID_VOID = 2, ID_FN_TY = 3, ID_U32 = 4, ID_I32 = 5, ID_F32 = 6, ID_BOOL = 7;
  const ID_V3U32 = 8, ID_PTR_IN_V3U32 = 9, ID_PTR_IN_U32 = 10, ID_ARR_F32 = 11, ID_SB_STRUCT = 12;
  const ID_PTR_SB_STRUCT = 13, ID_PTR_SB_F32 = 14, ID_UBO_STRUCT = 15, ID_PTR_UBO_STRUCT = 16;
  const ID_PTR_UBO_F32 = 17, ID_PC_STRUCT = 18, ID_PTR_PC_STRUCT = 19, ID_PTR_PC_F32 = 20;
  const ID_C0_U32 = 21, ID_C0_I32 = 22, ID_C_COUNT = 23, ID_GL_GID = 24;
  const ID_VAR_UBO = 25, ID_VAR_IN = 26, ID_VAR_OUT = 27, ID_VAR_PC = 28;
  const ID_ENTRY = 29, ID_GID_PTR = 30, ID_GID = 31, ID_IN_BOUNDS = 32, ID_BODY = 33, ID_MERGE = 34;
  const ID_P_IN = 35, ID_P_UBO = 36, ID_P_PC = 37, ID_P_OUT = 38;
  const ID_V_IN = 39, ID_V_SCALE = 40, ID_V_BIAS = 41, ID_PROD = 42, ID_RES = 43, BOUND = 44;

  words.push(0x07230203, 0x00010300, 0, BOUND, 0);
  ins(17, 1);
  ins(14, 0, 1);
  ins(15, 5, ID_FN, 0x67667374, 0x6163735f, 0x625f656c, 0x00736169, ID_GL_GID);
  ins(16, ID_FN, 17, wgX, 1, 1);

  ins(71, ID_GL_GID, 11, 28);
  ins(71, ID_ARR_F32, 6, 4);
  ins(71, ID_SB_STRUCT, 2);
  ins(72, ID_SB_STRUCT, 0, 35, 0);
  ins(71, ID_UBO_STRUCT, 2);
  ins(72, ID_UBO_STRUCT, 0, 35, 0);
  ins(71, ID_PC_STRUCT, 2);
  ins(72, ID_PC_STRUCT, 0, 35, 0);
  ins(71, ID_VAR_UBO, 34, 0);
  ins(71, ID_VAR_UBO, 33, 0);
  ins(71, ID_VAR_IN, 34, 0);
  ins(71, ID_VAR_IN, 33, 1);
  ins(71, ID_VAR_IN, 24);
  ins(71, ID_VAR_OUT, 34, 0);
  ins(71, ID_VAR_OUT, 33, 2);

  ins(19, ID_VOID);
  ins(33, ID_FN_TY, ID_VOID);
  ins(21, ID_U32, 32, 0);
  ins(21, ID_I32, 32, 1);
  ins(22, ID_F32, 32);
  ins(20, ID_BOOL);
  ins(23, ID_V3U32, ID_U32, 3);
  ins(32, ID_PTR_IN_V3U32, 1, ID_V3U32);
  ins(32, ID_PTR_IN_U32, 1, ID_U32);
  ins(29, ID_ARR_F32, ID_F32);
  ins(30, ID_SB_STRUCT, ID_ARR_F32);
  ins(32, ID_PTR_SB_STRUCT, 12, ID_SB_STRUCT);
  ins(32, ID_PTR_SB_F32, 12, ID_F32);
  ins(30, ID_UBO_STRUCT, ID_F32);
  ins(32, ID_PTR_UBO_STRUCT, 2, ID_UBO_STRUCT);
  ins(32, ID_PTR_UBO_F32, 2, ID_F32);
  ins(30, ID_PC_STRUCT, ID_F32);
  ins(32, ID_PTR_PC_STRUCT, 9, ID_PC_STRUCT);
  ins(32, ID_PTR_PC_F32, 9, ID_F32);
  ins(43, ID_U32, ID_C0_U32, 0);
  ins(43, ID_I32, ID_C0_I32, 0);
  ins(43, ID_U32, ID_C_COUNT, elementCount >>> 0);

  ins(59, ID_PTR_IN_V3U32, ID_GL_GID, 1);
  ins(59, ID_PTR_UBO_STRUCT, ID_VAR_UBO, 2);
  ins(59, ID_PTR_SB_STRUCT, ID_VAR_IN, 12);
  ins(59, ID_PTR_SB_STRUCT, ID_VAR_OUT, 12);
  ins(59, ID_PTR_PC_STRUCT, ID_VAR_PC, 9);

  ins(54, ID_VOID, ID_FN, 0, ID_FN_TY);
  ins(248, ID_ENTRY);
  ins(65, ID_PTR_IN_U32, ID_GID_PTR, ID_GL_GID, ID_C0_U32);
  ins(61, ID_U32, ID_GID, ID_GID_PTR);
  ins(176, ID_BOOL, ID_IN_BOUNDS, ID_GID, ID_C_COUNT);
  ins(247, ID_MERGE, 0);
  ins(250, ID_IN_BOUNDS, ID_BODY, ID_MERGE);

  ins(248, ID_BODY);
  ins(65, ID_PTR_SB_F32, ID_P_IN, ID_VAR_IN, ID_C0_I32, ID_GID);
  ins(65, ID_PTR_UBO_F32, ID_P_UBO, ID_VAR_UBO, ID_C0_I32);
  ins(65, ID_PTR_PC_F32, ID_P_PC, ID_VAR_PC, ID_C0_I32);
  ins(65, ID_PTR_SB_F32, ID_P_OUT, ID_VAR_OUT, ID_C0_I32, ID_GID);
  ins(61, ID_F32, ID_V_IN, ID_P_IN);
  ins(61, ID_F32, ID_V_SCALE, ID_P_UBO);
  ins(61, ID_F32, ID_V_BIAS, ID_P_PC);
  ins(133, ID_F32, ID_PROD, ID_V_IN, ID_V_SCALE);
  ins(subtractBias ? 131 : 129, ID_F32, ID_RES, ID_PROD, ID_V_BIAS);
  ins(62, ID_P_OUT, ID_RES);
  ins(249, ID_MERGE);

  ins(248, ID_MERGE);
  ins(253);
  ins(56);

  const bytes = Buffer.alloc(words.length * 4);
  for (let i = 0; i < words.length; i++) bytes.writeUInt32LE(words[i], i * 4);
  return bytes;
}

test('R11 GPU Kernel Legality Verifier & SPIR-V 1.3 Structural Validator (Illegal Refs/Exceptions/Alias/Feature Rejection)', () => {
  const validSpec = {
    name: 'vec_add_f32',
    workgroupSize: 64,
    explicitTransfers: true,
    effects: [],
    bindings: [
      { binding: 0, bufferName: 'a', addressSpace: 'storage_readonly', elementType: 'f32' },
      { binding: 1, bufferName: 'b', addressSpace: 'storage_readonly', elementType: 'f32' },
      { binding: 2, bufferName: 'out', addressSpace: 'storage_readwrite', elementType: 'f32' },
    ],
  };
  const verified = verifyGpuKernelSpec(validSpec);
  assert.equal(verified.ok, true);

  assert.throws(() => verifyGpuKernelSpec({ ...validSpec, effects: ['gc_ref'] }), /r11-gpu-illegal-effect/);
  assert.throws(() => verifyGpuKernelSpec({ ...validSpec, effects: ['throw'] }), /r11-gpu-illegal-effect/);
  assert.throws(() => verifyGpuKernelSpec({ ...validSpec, explicitTransfers: false }), /r11-gpu-implicit-copy/);
  assert.throws(
    () =>
      verifyGpuKernelSpec({
        ...validSpec,
        bindings: [
          { binding: 0, bufferName: 'shared', addressSpace: 'storage_readonly', elementType: 'f32' },
          { binding: 1, bufferName: 'shared', addressSpace: 'storage_readwrite', elementType: 'f32' },
        ],
      }),
    /r11-gpu-write-alias/,
  );
  assert.throws(
    () =>
      verifyGpuKernelSpec(
        { ...validSpec, bindings: [{ binding: 0, bufferName: 'd', addressSpace: 'storage_readwrite', elementType: 'f64' }] },
        { shaderFloat64: false, maxWorkgroupSize: 1024 },
      ),
    /r11-gpu-feature-missing/,
  );

  const spv = emitSpirv13ComputeKernel('f32_add', 1024, 64);
  const v = validateSpirvBinary(spv.bytes);
  assert.equal(v.valid, true);
  assert.equal(v.version, 0x00010300);

  const badSpv = Buffer.from(spv.bytes);
  badSpv.writeUInt32LE(0xdeadbeef, 0);
  assert.throws(() => validateSpirvBinary(badSpv), /r11-spirv-magic/);
});

test('R11 Zig Embedded Lavapipe Vulkan 1.3 Tests (UniformBuffer + StorageBuffer + PushConstants + GpuKernelCell Hot-Reload + Cache Rebuild + OOM + DeviceLost)', () => {
  const res = spawnSync(ZIG, ['test', path.join(REPO_ROOT, 'runtime', 'r11-vulkan-gpu.zig')], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(res.status, 0, `zig test r11-vulkan-gpu.zig failed:\n${res.stdout}\n${res.stderr}`);
});

test('R11 REAL Vulkan 1.3 Lavapipe Compute Execution, In-Flight Hot-Reload Reclamation, Cache/OOM/DeviceLost Faults & CPU Reference Comparison', async () => {
  const workDir = path.join('E:\\tsfg-temp', 'r11-e2e');
  await mkdir(path.dirname(CLI_EXE), { recursive: true });
  await mkdir(workDir, { recursive: true });
  ensureR11CliBuilt();

  const count = 1024;
  const spvV1 = emitSpirv13ComputeKernel('f32_add', count, 64);
  const spvV2 = emitSpirv13ComputeKernel('f32_mad', count, 64);
  validateSpirvBinary(spvV1.bytes);
  validateSpirvBinary(spvV2.bytes);

  const spv1Path = path.join(workDir, 'v1_add.spv');
  const spv2Path = path.join(workDir, 'v2_mad.spv');
  const out1Path = path.join(workDir, 'out_v1.bin');
  const out2Path = path.join(workDir, 'out_v2.bin');
  await writeFile(spv1Path, spvV1.bytes);
  await writeFile(spv2Path, spvV2.bytes);

  const run = spawnSync(CLI_EXE, [VULKAN_LOADER, LAVAPIPE_ICD, spv1Path, spv2Path, out1Path, out2Path], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(run.status, 0, `r11-gpu-cli failed:\n${run.stdout}\n${run.stderr}`);
  const report = JSON.parse(run.stdout.trim());

  assert.match(report.deviceName, /llvmpipe/i, `expected real Lavapipe GPU device, got ${report.deviceName}`);
  assert.equal(report.unsupportedFeatureRejected, true);
  assert.equal(report.oomRejected, true);
  assert.equal(report.deferredWhileInFlight, 1, 'old GPU pipeline MUST stay alive while VkFence is in-flight!');
  assert.equal(report.reclaimedAfterFence, 1, 'old GPU pipeline MUST be destroyed cleanly after vkWaitForFences!');
  assert.equal(report.corruptCacheRejected, true);
  assert.equal(report.deviceLostRejected, true);
  assert.equal(report.remainingRetired, 0);

  const hostA = new Float32Array(count);
  const hostB = new Float32Array(count);
  for (let i = 0; i < count; i++) {
    hostA[i] = Math.fround(i * 0.5 + 1.25);
    hostB[i] = Math.fround((i % 17) * 0.25 - 2.0);
  }
  const refV1 = runCpuGpuReference('f32_add', hostA, hostB);
  const refV2 = runCpuGpuReference('f32_mad', hostA, hostB);

  const rawV1 = await readFile(out1Path);
  const rawV2 = await readFile(out2Path);
  const gpuV1 = new Float32Array(rawV1.buffer, rawV1.byteOffset, count);
  const gpuV2 = new Float32Array(rawV2.buffer, rawV2.byteOffset, count);

  for (let i = 0; i < count; i++) {
    const cmp1 = compareDomainRelaxedOutcomes(refV1[i], gpuV1[i], { domain: 'gpu', absTolerance: 1e-5, relTolerance: 1e-5 });
    assert.equal(cmp1.ok, true, `v1 GPU mismatch at [${i}]: gpu=${gpuV1[i]} ref=${refV1[i]} (${cmp1.reason})`);
    const cmp2 = compareDomainRelaxedOutcomes(refV2[i], gpuV2[i], { domain: 'gpu', absTolerance: 1e-4, relTolerance: 1e-4 });
    assert.equal(cmp2.ok, true, `v2 GPU mismatch at [${i}]: gpu=${gpuV2[i]} ref=${refV2[i]} (${cmp2.reason})`);
  }
  await rm(workDir, { recursive: true, force: true });
});

test('R11 Arbitrary Multi-Binding SPIR-V 1.3 Dispatch (--dispatch-spec): UniformBuffer + StorageBuffer + PushConstants + Custom EntryPoint + Fence-Guarded Hot-Reload + Corrupt SPIR-V Rejection', async () => {
  ensureR11CliBuilt();
  const workDir = path.join('E:\\tsfg-temp', 'r11-multibinding');
  await rm(workDir, { recursive: true, force: true });
  await mkdir(workDir, { recursive: true });

  const count = 256;
  const spv1 = emitSpirv13UboPushConstKernel(count, 32, false);
  const spv2 = emitSpirv13UboPushConstKernel(count, 32, true);
  validateSpirvBinary(spv1);
  validateSpirvBinary(spv2);

  const spv1Path = path.join(workDir, 'scale_add.spv');
  const spv2Path = path.join(workDir, 'scale_sub.spv');
  const out1Path = path.join(workDir, 'out_v1.bin');
  const out2Path = path.join(workDir, 'out_v2.bin');
  await writeFile(spv1Path, spv1);
  await writeFile(spv2Path, spv2);

  const hostIn = Array.from({ length: count }, (_, i) => Math.fround(i * 0.5 + 1.0));
  const spec = {
    loaderPath: VULKAN_LOADER,
    icdPath: LAVAPIPE_ICD,
    memoryBudgetBytes: 4 * 1024 * 1024,
    spirvPath: spv1Path,
    hotReloadSpirvPath: spv2Path,
    groups: [count / 32, 1, 1],
    pushConstantsF32: [10.0],
    bindings: [
      { binding: 0, addressSpace: 'uniform', f32Data: [3.0, 0.0, 0.0, 0.0] },
      { binding: 1, addressSpace: 'storage_readonly', f32Data: hostIn },
      { binding: 2, addressSpace: 'storage_readwrite', byteSize: count * 4, outputPath: out1Path, hotReloadOutputPath: out2Path },
    ],
  };

  const run = spawnSync(CLI_EXE, ['--dispatch-spec-stdin'], {
    input: JSON.stringify(spec),
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(run.status, 0, `r11-gpu-cli --dispatch-spec failed:\n${run.stdout}\n${run.stderr}`);
  const rep = JSON.parse(run.stdout.trim());
  assert.equal(rep.status, 'ok');
  assert.match(rep.deviceName, /llvmpipe/i);
  assert.equal(rep.entryPoint, 'tsfg_scale_bias');
  assert.deepEqual(rep.workgroupSize, [32, 1, 1]);
  assert.equal(rep.bindingCount, 3);
  assert.equal(rep.pushConstantBytes, 4);
  assert.equal(rep.deferredWhileInFlight, 1);
  assert.equal(rep.reclaimedAfterFence, 1);
  assert.equal(rep.remainingRetired, 0);

  const raw1 = await readFile(out1Path);
  const raw2 = await readFile(out2Path);
  const res1 = new Float32Array(raw1.buffer, raw1.byteOffset, count);
  const res2 = new Float32Array(raw2.buffer, raw2.byteOffset, count);
  for (let i = 0; i < count; i++) {
    const exp1 = Math.fround(Math.fround(hostIn[i] * 3.0) + 10.0);
    const exp2 = Math.fround(Math.fround(hostIn[i] * 3.0) - 10.0);
    assert.equal(compareDomainRelaxedOutcomes(exp1, res1[i], { domain: 'gpu', absTolerance: 1e-4, relTolerance: 1e-4 }).ok, true);
    assert.equal(compareDomainRelaxedOutcomes(exp2, res2[i], { domain: 'gpu', absTolerance: 1e-4, relTolerance: 1e-4 }).ok, true);
  }

  // Negative test: corrupted SPIR-V magic MUST be rejected cleanly!
  const badSpvPath = path.join(workDir, 'corrupt.spv');
  const badBuf = Buffer.from(spv1);
  badBuf.writeUInt32LE(0xbadc0de, 0);
  await writeFile(badSpvPath, badBuf);
  const badRun = spawnSync(CLI_EXE, ['--dispatch-spec-stdin'], {
    input: JSON.stringify({ ...spec, spirvPath: badSpvPath, hotReloadSpirvPath: '' }),
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.notEqual(badRun.status, 0, 'Corrupted SPIR-V magic MUST fail closed');

  await rm(workDir, { recursive: true, force: true });
});

test('R11 Real TypeScript `@gpu_kernel` -> SPIR-V 1.3 Compiler Execution on Live Vulkan 1.3 Device', async () => {
  ensureR11CliBuilt();
  const count = 1024;
  const tsKernelV1 = `
@gpu_kernel
export function saxpy_add(a: ReadSpan<f32>, b: ReadSpan<f32>, out: Span<f32>): void {
  const s: f32 = a[i] + b[i];
  out[i] = s;
}
`;
  const tsKernelV2 = `
@gpu_kernel
export function saxpy_mad(a: ReadSpan<f32>, b: ReadSpan<f32>, out: Span<f32>): void {
  const prod: f32 = a[i] * b[i];
  out[i] = prod + a[i];
}
`;
  const compiled1 = compileTsGpuKernelToSpirv(tsKernelV1, { elementCount: count, workgroupSize: 64 });
  const compiled2 = compileTsGpuKernelToSpirv(tsKernelV2, { elementCount: count, workgroupSize: 64 });
  assert.equal(compiled1.validation.valid, true);
  assert.equal(compiled2.validation.valid, true);

  assert.throws(
    () => compileTsGpuKernelToSpirv('@gpu_kernel function bad(a: ReadSpan<f32>, out: Span<f32>) { throw 1; out[i] = a[i]; }'),
    /r11-gpu-illegal-effect/,
  );

  const workDir = path.join('E:\\tsfg-temp', 'r11-ts-spirv');
  await mkdir(workDir, { recursive: true });
  const spv1Path = path.join(workDir, 'ts_v1.spv');
  const spv2Path = path.join(workDir, 'ts_v2.spv');
  const out1Path = path.join(workDir, 'ts_out1.bin');
  const out2Path = path.join(workDir, 'ts_out2.bin');
  await writeFile(spv1Path, compiled1.bytes);
  await writeFile(spv2Path, compiled2.bytes);

  const run = spawnSync(CLI_EXE, [VULKAN_LOADER, LAVAPIPE_ICD, spv1Path, spv2Path, out1Path, out2Path], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(run.status, 0, `r11-gpu-cli failed on TS-compiled SPIR-V:\n${run.stdout}\n${run.stderr}`);

  const hostA = new Float32Array(count);
  const hostB = new Float32Array(count);
  for (let i = 0; i < count; i++) {
    hostA[i] = Math.fround(i * 0.5 + 1.25);
    hostB[i] = Math.fround((i % 17) * 0.25 - 2.0);
  }
  const ref1 = runCpuGpuReference('f32_add', hostA, hostB);
  const ref2 = runCpuGpuReference('f32_mad', hostA, hostB);
  const raw1 = await readFile(out1Path);
  const raw2 = await readFile(out2Path);
  const gpu1 = new Float32Array(raw1.buffer, raw1.byteOffset, count);
  const gpu2 = new Float32Array(raw2.buffer, raw2.byteOffset, count);
  for (let i = 0; i < count; i++) {
    assert.equal(compareDomainRelaxedOutcomes(ref1[i], gpu1[i], { domain: 'gpu', absTolerance: 1e-5, relTolerance: 1e-5 }).ok, true);
    assert.equal(compareDomainRelaxedOutcomes(ref2[i], gpu2[i], { domain: 'gpu', absTolerance: 1e-4, relTolerance: 1e-4 }).ok, true);
  }
  await rm(workDir, { recursive: true, force: true });
});
