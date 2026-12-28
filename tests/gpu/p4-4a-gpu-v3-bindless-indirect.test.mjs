// SPDX-License-Identifier: MIT
// Wave P4-4A E2E Verification: Cross-Platform GPU Compute v3
// Single @gpu_kernel -> SPIR-V 1.5+, MSL 3.0, WGSL 1.0 (Mega-Buffer), HLSL SM 6.6+,
// automatic NonUniform / NonUniformResourceIndex injection, BDA & WebGPU rejection,
// .tmeta 1.6.0 gpuKernels schema validation, spirv-val, dxc, adapter syntax, PE imports.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { resolveCoreIrExe, resolveFrontendExe, resolveRuntimeDll, resolveTempDir, resolveZigExe } from '../../compiler/tsfg-paths.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '../..');
const frontendExe = process.env.TSFG_FRONTEND_EXE || resolveFrontendExe();
const coreIrExe = process.env.TSFG_CORE_IR_EXE || resolveCoreIrExe();
const runtimeDll = process.env.TSFG_RUNTIME_DLL || resolveRuntimeDll();
const vulkanSdkBin = process.env.VULKAN_SDK ? path.join(process.env.VULKAN_SDK, 'Bin') : 'E:/VulkanSDK/1.4.350.0/Bin';
const spirvValExe = path.join(vulkanSdkBin, 'spirv-val.exe');
const dxcExe = path.join(vulkanSdkBin, 'dxc.exe');
const llvmDir = 'E:/tsfg-cache/win-cache/closures/sha256/a39365994497d56ea791866f5d30580f4793a15f4ba2eb2c7fd861aa3fc1dc85/windows-x86_64-msvc/llvm/bin';
const clangClExe = path.join(llvmDir, 'clang-cl.exe');
const readobjExe = path.join(llvmDir, 'llvm-readobj.exe');

function runFrontend(src, target = 'windows-x86_64-msvc') {
  const req = JSON.stringify({
    schemaVersion: 'tsfg.hir-request.v1',
    rootFile: '/src/main.ts',
    target,
    files: [{ path: '/src/main.ts', content: src }],
  });
  const res = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
    input: req,
    encoding: 'utf8',
    maxBuffer: 32 * 1024 * 1024,
  });
  return { status: res.status, stdout: res.stdout, stderr: res.stderr };
}

function runCoreIr(hirJson, extraArgs) {
  const res = spawnSync(coreIrExe, ['--tsfg-unified-v1', ...extraArgs], {
    input: hirJson,
    encoding: 'utf8',
    maxBuffer: 32 * 1024 * 1024,
  });
  return { status: res.status, stdout: res.stdout, stderr: res.stderr };
}

function countNonUniformDecorations(words) {
  let count = 0;
  let pos = 5;
  while (pos < words.length) {
    const hdr = words[pos] >>> 0;
    const wc = hdr >>> 16;
    const op = hdr & 0xffff;
    if (wc === 0 || pos + wc > words.length) break;
    if (op === 71 && wc >= 3 && (words[pos + 2] >>> 0) === 5300) {
      count++;
    }
    pos += wc;
  }
  return count;
}

function hasSpirvCap(words, cap) {
  let pos = 5;
  while (pos < words.length) {
    const hdr = words[pos] >>> 0;
    const wc = hdr >>> 16;
    const op = hdr & 0xffff;
    if (wc === 0 || pos + wc > words.length) break;
    if (op === 17 && wc >= 2 && (words[pos + 1] >>> 0) === cap) return true;
    pos += wc;
  }
  return false;
}

test('P4-4A: single @gpu_kernel transpiles to SPIR-V 1.5, MSL 3.0, WGSL 1.0 Mega-Buffer, HLSL SM 6.6 + valid .tmeta 1.6.0', () => {
  const src = `
@value
class BoidParams {
  dt: f32 = 0.016 as f32;
  chunkCount: u32 = 256 as u32;
  pad0: u32 = 0 as u32;
  pad1: u32 = 0 as u32;
}

@gpu_kernel({ workgroupSize: [64, 1, 1], nonDeterministic: true, indirect: true })
export function updateBoidsV3(
  chunks: BindlessBuffers<Vec4f>,
  params: PushConstants<BoidParams>,
  argsOut: StorageBuffer<IndirectDispatchArgs>,
): void {
  const gid: u32 = gpuGlobalInvocationIdX();
  const chunkId: u32 = (gid % params.value.chunkCount) as u32;
  const p: Vec4f = chunks[chunkId][gid];
  const baseP: Vec4f = chunks[0 as u32][0 as u32];
  const unpacked: Vec2f = gpuUnpackHalf2x16(gid);
  const packed: u32 = gpuPackHalf2x16(unpacked);
  const sum: f32 = gpuSubgroupAdd(p.x + baseP.x);
  const leader: f32 = gpuSubgroupBroadcast(sum, 0 as u32);
  chunks[chunkId][gid] = vec4f(leader, unpacked.y, toF32(packed), params.value.dt);
  if (gid === (0 as u32)) {
    argsOut[0 as u32] = indirectDispatchArgs(params.value.chunkCount, 1 as u32, 1 as u32);
  }
}
`;
  const fe = runFrontend(src);
  assert.equal(fe.status, 0, `frontend failed: ${fe.stderr}\n${fe.stdout}`);

  // 1. Multi-target offline transpilation (--gpu-targets=spirv,msl,wgsl,hlsl --spirv-json)
  const spvRes = runCoreIr(fe.stdout, [
    '--emit=spirv',
    '--gpu-targets=spirv,msl,wgsl,hlsl',
    '--kernel=updateBoidsV3',
    '--spirv-json',
  ]);
  assert.equal(spvRes.status, 0, `core-ir spirv failed: ${spvRes.stderr}`);
  const bundle = JSON.parse(spvRes.stdout);
  const meta = bundle.metadata;
  assert.equal(meta.spirvVersion, '1.5');
  assert.deepEqual(meta.targets, ['spirv', 'msl', 'wgsl', 'hlsl']);
  assert.equal(meta.usesSubgroups, true);
  assert.equal(meta.indirectDispatch, true);
  assert.equal(meta.webgpuMegaBuffer, true);
  assert.ok(meta.pushConstantBytes > 0 && meta.pushConstantBytes <= 128);
  assert.ok(meta.nonUniformCount >= 1, 'divergent Bindless access must trigger NonUniform');
  assert.ok(meta.uniformBindlessCount >= 1, 'uniform chunks[0] must be tracked as uniform');

  // Binary SPIR-V 1.5 header & capability & NonUniform checks
  const words = bundle.words;
  assert.equal(words[0] >>> 0, 0x07230203);
  assert.ok((words[1] >>> 0) >= 0x00010500, `expected SPIR-V >= 1.5, got 0x${words[1].toString(16)}`);
  assert.ok(hasSpirvCap(words, 5301), 'missing ShaderNonUniform capability');
  assert.ok(hasSpirvCap(words, 5302), 'missing RuntimeDescriptorArray capability');
  assert.ok(hasSpirvCap(words, 5308), 'missing StorageBufferArrayNonUniformIndexing capability');
  const nuCount = countNonUniformDecorations(words);
  // chunks[chunkId] read + chunks[chunkId] write are divergent; chunks[0] is uniform (untagged!)
  assert.ok(nuCount >= 1, `expected >= 1 NonUniform decorations, got ${nuCount}`);

  // Run spirv-val if present
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tsfg-p44a-spv-'));
  try {
    const spvFile = path.join(tmpDir, 'boids.spv');
    const buf = Buffer.alloc(words.length * 4);
    for (let i = 0; i < words.length; i++) buf.writeUInt32LE(words[i] >>> 0, i * 4);
    fs.writeFileSync(spvFile, buf);
    if (fs.existsSync(spirvValExe)) {
      const val = spawnSync(spirvValExe, ['--target-env', 'vulkan1.2', spvFile], { encoding: 'utf8' });
      assert.equal(val.status, 0, `spirv-val failed:\n${val.stderr}\n${val.stdout}\n${bundle.spirvMlir}`);
    }

    // MSL 3.0 assertions
    assert.match(bundle.msl, /TsfgArgBuffer0/);
    assert.match(bundle.msl, /\[\[id\(0\)\]\]/);
    assert.match(bundle.msl, /simd_sum\(/);
    assert.match(bundle.msl, /simd_broadcast\(/);
    assert.match(bundle.msl, /unpack_half2x16_to_float\(/);

    // WGSL 1.0 Mega-Buffer assertions
    assert.match(bundle.wgsl, /tsfg_page_table/);
    assert.match(bundle.wgsl, /tsfg_mega_Vec4f/);
    assert.match(bundle.wgsl, /enable subgroups;/);
    assert.match(bundle.wgsl, /subgroupAdd\(/);
    assert.match(bundle.wgsl, /subgroupBroadcast\(/);
    assert.match(bundle.wgsl, /var<uniform> tsfg_pc:/);

    // HLSL SM 6.6 assertions: divergent gets NonUniformResourceIndex, uniform chunks[0] does NOT!
    assert.match(bundle.hlsl, /ResourceDescriptorHeap\[NonUniformResourceIndex\(/);
    assert.match(bundle.hlsl, /ResourceDescriptorHeap\[0u \+ \(\(uint\)\(0u\)\)\]/);
    assert.match(bundle.hlsl, /WaveActiveSum\(/);
    assert.match(bundle.hlsl, /WaveReadLaneAt\(/);
    assert.match(bundle.hlsl, /ConstantBuffer<BoidParams> tsfg_pc : register\(b0\);/);
    if (fs.existsSync(dxcExe)) {
      const hlslFile = path.join(tmpDir, 'boids.hlsl');
      fs.writeFileSync(hlslFile, bundle.hlsl, 'utf8');
      const dxc = spawnSync(dxcExe, ['-T', 'cs_6_6', '-E', 'updateBoidsV3', hlslFile], { encoding: 'utf8' });
      assert.equal(dxc.status, 0, `dxc failed:\n${dxc.stderr}\n${bundle.hlsl}`);
    }

    // 2. .tmeta 1.6.0 validation against contracts/tmeta.schema.json
    const tmetaPath = path.join(tmpDir, 'boids.tmeta');
    const tbcRes = runCoreIr(fe.stdout, ['--emit=bytecode', `--out-meta=${tmetaPath}`]);
    assert.equal(tbcRes.status, 0, `core-ir bytecode failed: ${tbcRes.stderr}`);
    const tmeta = JSON.parse(fs.readFileSync(tmetaPath, 'utf8'));
    const schema = JSON.parse(fs.readFileSync(path.join(repoRoot, 'contracts/tmeta.schema.json'), 'utf8'));
    assert.ok(tmeta.family === 'tsfg.unified-tmeta' || tmeta.family === schema.familyId);
    const gpuKernels = tmeta.payload ? tmeta.payload.gpuKernels : tmeta.gpuKernels;
    assert.ok(Array.isArray(gpuKernels) && gpuKernels.length === 1);
    const gk = gpuKernels[0];
    assert.deepEqual(Object.keys(gk).sort(), [...schema.gpuKernelLayout.entryProperties].sort());
    assert.deepEqual(gk.workgroupSize, [64, 1, 1]);
    assert.equal(gk.usesSubgroups, true);
    assert.equal(gk.indirectDispatch, true);
    assert.equal(gk.webgpuMegaBuffer, true);
    assert.ok(gk.pushConstantBytes <= schema.gpuKernelLayout.maxPushConstantBytes);
    for (let i = 0; i < gk.bindings.length; i++) {
      const b = gk.bindings[i];
      assert.deepEqual(Object.keys(b).sort(), [...schema.gpuKernelLayout.bindingProperties].sort());
      assert.ok(schema.gpuKernelLayout.bindingKinds.includes(b.kind));
      assert.ok(schema.gpuKernelLayout.bindingAccessModes.includes(b.access));
      if (i > 0) assert.ok(gk.bindings[i - 1].binding < b.binding);
    }
    const chunkBind = gk.bindings.find((b) => b.name === 'chunks');
    assert.equal(chunkBind.kind, 'bindless_buffer_array');
    assert.equal(chunkBind.isBindless, true);
    assert.equal(chunkBind.nonUniformIndex, true);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('P4-4A: rejects WebGPU multi-texture Bindless and raw 64-bit BDA pointers', () => {
  const texSrc = `
@gpu_kernel({ workgroupSize: 64, nonDeterministic: true })
export function sampleMany(textures: BindlessTextures2D<Vec4f>, outBuf: StorageBuffer<Vec4f>): void {
  const gid: u32 = gpuGlobalInvocationIdX();
  outBuf[gid] = gpuTextureLoad2D(textures[gid], 0 as u32, 0 as u32);
}
`;
  const feNative = runFrontend(texSrc, 'windows-x86_64-msvc');
  assert.equal(feNative.status, 0, feNative.stderr);
  const wgslReject = runCoreIr(feNative.stdout, ['--emit=spirv', '--gpu-targets=wgsl', '--kernel=sampleMany']);
  assert.notEqual(wgslReject.status, 0);
  assert.match(wgslReject.stderr, /r11-gpu-webgpu-no-bindless-textures/);

  // Same multi-texture Bindless kernel compiles cleanly for SPIR-V 1.5, MSL 3.0, and HLSL SM 6.6!
  const texOk = runCoreIr(feNative.stdout, ['--emit=spirv', '--gpu-targets=spirv,msl,hlsl', '--kernel=sampleMany', '--spirv-json']);
  assert.equal(texOk.status, 0, texOk.stderr);
  const texBundle = JSON.parse(texOk.stdout);
  assert.ok(hasSpirvCap(texBundle.words, 5307), 'missing SampledImageArrayNonUniformIndexing capability');
  assert.ok(countNonUniformDecorations(texBundle.words) >= 1, 'expected NonUniform decoration on BindlessTextures2D access');
  assert.match(texBundle.msl, /texture2d<float>/);
  assert.match(texBundle.hlsl, /NonUniformResourceIndex\(/);
  const texTmp = fs.mkdtempSync(path.join(os.tmpdir(), 'tsfg-p44a-tex-'));
  try {
    if (fs.existsSync(spirvValExe)) {
      const spvFile = path.join(texTmp, 'tex.spv');
      const buf = Buffer.alloc(texBundle.words.length * 4);
      for (let i = 0; i < texBundle.words.length; i++) buf.writeUInt32LE(texBundle.words[i] >>> 0, i * 4);
      fs.writeFileSync(spvFile, buf);
      const val = spawnSync(spirvValExe, ['--target-env', 'vulkan1.2', spvFile], { encoding: 'utf8' });
      assert.equal(val.status, 0, `tex spirv-val failed:\n${val.stderr}\n${val.stdout}\n${texBundle.spirvMlir}`);
    }
  } finally {
    fs.rmSync(texTmp, { recursive: true, force: true });
  }

  const feWeb = runFrontend(texSrc, 'wasm32-web');
  const webJson = JSON.parse(feWeb.stdout);
  assert.equal(webJson.status, 'error', `expected error on wasm32-web, got: ${feWeb.stdout}`);
  assert.ok(
    (webJson.diagnostics || []).some((d) => d.code === 'r11-gpu-webgpu-no-bindless-textures'),
    `expected r11-gpu-webgpu-no-bindless-textures, got: ${JSON.stringify(webJson.diagnostics)}`,
  );

  const bdaSrc = `
declare class GpuPointer<T> { addr: u64; }
@gpu_kernel({ workgroupSize: 64 })
export function badBda(p: GpuPointer<f32>): void {}
`;
  const feBda = runFrontend(bdaSrc, 'windows-x86_64-msvc');
  const bdaJson = JSON.parse(feBda.stdout);
  assert.equal(bdaJson.status, 'error', `expected error on BDA, got: ${feBda.stdout}`);
  assert.ok(
    (bdaJson.diagnostics || []).some((d) => d.code === 'r11-gpu-forbid-bda'),
    `expected r11-gpu-forbid-bda, got: ${JSON.stringify(bdaJson.diagnostics)}`,
  );
});

test('P4-4A: single-header host adapters pass /W4 /WX and tsfg_runtime.dll has zero graphics DLL imports', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tsfg-p44a-hdr-'));
  try {
    const cFile = path.join(tmpDir, 'adapters.c');
    fs.writeFileSync(
      cFile,
      [
        '#include "extras/tsfg_gpu_d3d12_adapter.h"',
        '#include "extras/tsfg_gpu_metal_adapter.h"',
        '#include "extras/tsfg_gpu_webgpu_adapter.h"',
        '#include "extras/tsfg_gpu_godot_rd_adapter.h"',
        'void check_all(void) {',
        '  TsfgComputeBackendDesc d;',
        '  TsfgD3D12AdapterCtx c1; memset(&c1, 0, sizeof(c1));',
        '  TsfgMetalAdapterCtx c2; memset(&c2, 0, sizeof(c2));',
        '  TsfgWebGpuAdapterCtx c3; memset(&c3, 0, sizeof(c3));',
        '  TsfgGodotRdAdapterCtx c4; memset(&c4, 0, sizeof(c4));',
        '  tsfg_gpu_d3d12_fill_desc(&d, &c1);',
        '  tsfg_gpu_metal_fill_desc(&d, &c2);',
        '  tsfg_gpu_webgpu_fill_desc(&d, &c3);',
        '  tsfg_gpu_godot_rd_fill_desc(&d, &c4);',
        '}',
      ].join('\n'),
      'utf8',
    );
    const inc = path.join(repoRoot, 'include');
    const cRes = spawnSync(clangClExe, ['/nologo', '/W4', '/WX', '/Zs', `/I${inc}`, '/TC', cFile], { encoding: 'utf8' });
    assert.equal(cRes.status, 0, cRes.stderr);
    const cppRes = spawnSync(clangClExe, ['/nologo', '/W4', '/WX', '/Zs', '/std:c++20', `/I${inc}`, '/TP', cFile], { encoding: 'utf8' });
    assert.equal(cppRes.status, 0, cppRes.stderr);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }

  if (fs.existsSync(runtimeDll) && fs.existsSync(readobjExe)) {
    const out = execFileSync(readobjExe, ['--coff-imports', runtimeDll], { encoding: 'utf8' });
    const dlls = [...out.matchAll(/^\s*Name:\s*(\S+)/gm)].map((m) => m[1].toLowerCase()).sort();
    for (const d of dlls) {
      assert.ok(
        d === 'kernel32.dll' || d === 'ntdll.dll',
        `unexpected DLL import in tsfg_runtime.dll: ${d} (all: ${dlls.join(', ')})`,
      );
    }
  }
});

test('P4-5A: read-only HLSL StructuredBuffer + WGSL aliased bindless validate via dxc and spirv-val', () => {
  const src = `
@gpu_kernel({ workgroupSize: 64, nonDeterministic: true })
export function readAliasedBindless(
  chunks: BindlessBuffers<Vec4f>,
  outBuf: StorageBuffer<Vec4f>,
): void {
  const gid: u32 = gpuGlobalInvocationIdX();
  const b = chunks[gid % (4 as u32)];
  const v: Vec4f = b[gid];
  outBuf[gid] = v;
}
`;
  const fe = runFrontend(src);
  assert.equal(fe.status, 0, `frontend failed: ${fe.stderr}\n${fe.stdout}`);
  const spvRes = runCoreIr(fe.stdout, [
    '--emit=spirv',
    '--gpu-targets=spirv,wgsl,hlsl',
    '--kernel=readAliasedBindless',
    '--spirv-json',
  ]);
  assert.equal(spvRes.status, 0, `core-ir failed: ${spvRes.stderr}`);
  const bundle = JSON.parse(spvRes.stdout);
  assert.match(bundle.hlsl, /\bStructuredBuffer<float4>/);
  assert.doesNotMatch(bundle.hlsl, /\bRWStructuredBuffer<float4>[^\n]*chunks/);
  assert.match(bundle.wgsl, /tsfg_page_table/);
  assert.match(bundle.wgsl, /tsfg_mega_Vec4f/);
  assert.doesNotMatch(bundle.wgsl, /\bchunks\[/);
  assert.doesNotMatch(bundle.wgsl, /\bb\[/);
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tsfg-p45a-alias-'));
  try {
    if (fs.existsSync(spirvValExe)) {
      const spvFile = path.join(tmpDir, 'alias.spv');
      const buf = Buffer.alloc(bundle.words.length * 4);
      for (let i = 0; i < bundle.words.length; i++) buf.writeUInt32LE(bundle.words[i] >>> 0, i * 4);
      fs.writeFileSync(spvFile, buf);
      const val = spawnSync(spirvValExe, ['--target-env', 'vulkan1.2', spvFile], { encoding: 'utf8' });
      assert.equal(val.status, 0, `spirv-val failed:\n${val.stderr}\n${val.stdout}`);
    }
    if (fs.existsSync(dxcExe)) {
      const hlslFile = path.join(tmpDir, 'alias.hlsl');
      fs.writeFileSync(hlslFile, bundle.hlsl, 'utf8');
      const dxc = spawnSync(dxcExe, ['-T', 'cs_6_6', '-E', 'readAliasedBindless', hlslFile], { encoding: 'utf8' });
      assert.equal(dxc.status, 0, `dxc failed:\n${dxc.stderr}\n${bundle.hlsl}`);
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('P4-5B: live Lavapipe VulkanBackendVtable + GpuMirrorTable 60f & >16 bindings', () => {
  const icd = process.env.VK_ICD_FILENAMES || 'E:/tsfg-cache/lavapipe/lvp_icd.x64.json';
  const icdAlt = 'E:/tsfg-cache/lavapipe/lvp_icd.x86_64.json';
  const resolvedIcd = fs.existsSync(icd) ? icd : (fs.existsSync(icdAlt) ? icdAlt : '');
  if (!resolvedIcd) return;
  const zigExe = resolveZigExe();
  const r = spawnSync(
    zigExe,
    [
      'test',
      path.join(repoRoot, 'runtime', 'vulkan-gpu.zig'),
      '--test-filter',
      'P4-5B live Lavapipe',
      '--cache-dir',
      process.env.ZIG_LOCAL_CACHE_DIR || path.join(resolveTempDir(), 'tsfg-zig-local'),
    ],
    {
      cwd: path.join(repoRoot, 'runtime'),
      env: { ...process.env, VK_ICD_FILENAMES: resolvedIcd },
      encoding: 'utf8',
      windowsHide: true,
    },
  );
  assert.equal(r.status, 0, `live Lavapipe vtable test failed:\n${r.stderr}\n${r.stdout}`);
});
