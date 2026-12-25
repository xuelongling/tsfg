// SPDX-License-Identifier: MIT
// E3 AOT Proven `noalias` Metadata, Generalized Start-Offset Bounds-Check Elision,
// Strict IEEE-754 `-O2` Loop/SIMD Vectorization, Dual-ISA (`x86-64-v2` + `avx2`) Codegen,
// and Runtime CPUID/XGETBV Dispatch + `TSFG_FORCE_ISA=x86-64-v2` Fallback Tests.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  compileTsFilesToHir,
  compileTsSourceToR05Bytecode,
  runCoreIrUnified,
  runTsOnR05ZigVm,
} from '../../compiler/ts-driver.mjs';
import { compileTsToWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import {
  resolveLlvmObjdumpExe,
  resolveLockedClosureDir,
  resolveRuntimeExe,
  resolveTempDir,
} from '../../compiler/tsfg-paths.mjs';

function findLlvmObjdump() {
  const resolved = resolveLlvmObjdumpExe();
  if (resolved && existsSync(resolved)) return resolved;
  const closure = resolveLockedClosureDir();
  if (!closure) return null;
  const exeName = process.platform === 'win32' ? 'llvm-objdump.exe' : 'llvm-objdump';
  const direct = path.join(closure, 'llvm', 'bin', exeName);
  if (existsSync(direct)) return direct;
  const stack = [closure];
  while (stack.length > 0) {
    const dir = stack.pop();
    for (const ent of readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, ent.name);
      if (ent.isDirectory()) stack.push(full);
      else if (ent.name.toLowerCase() === exeName) return full;
    }
  }
  return null;
}

function extractLlvmFunctionBody(llText, fnSym) {
  const needle = `@${fnSym}(`;
  let pos = 0;
  while ((pos = llText.indexOf('define ', pos)) !== -1) {
    const lineEnd = llText.indexOf('\n', pos);
    const header = llText.slice(pos, lineEnd);
    if (header.includes(needle)) {
      const closeIdx = llText.indexOf('\n}\n', lineEnd);
      return llText.slice(pos, closeIdx >= 0 ? closeIdx + 3 : llText.length);
    }
    pos = lineEnd + 1;
  }
  assert.fail(`LLVM function @${fnSym} not found in emitted IR`);
}

function extractDisasmSymbol(objdumpText, symName) {
  const re = new RegExp(`^[0-9a-fA-F]+\\s+<${symName}>:`, 'm');
  const m = re.exec(objdumpText);
  assert.ok(m, `disassembly missing symbol <${symName}>`);
  const start = m.index;
  const rest = objdumpText.slice(start + m[0].length);
  const next = /^[0-9a-fA-F]+\s+<[^>]+>:/m.exec(rest);
  return objdumpText.slice(start, next ? start + m[0].length + next.index : objdumpText.length);
}

function runAotExe(exePath, entry, args = [], fuel = undefined) {
  const cli = ['--entry', entry];
  if (args.length > 0) cli.push('--args', args.join(','));
  if (fuel !== undefined) cli.push('--fuel', String(fuel));
  const run = spawnSync(exePath, cli, {
    windowsHide: true,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
  });
  const lines = run.stdout.trim().split(/\r?\n/).filter(Boolean);
  assert.ok(lines.length > 0, `AOT exe produced empty stdout (exit ${run.status}): ${run.stderr}`);
  return JSON.parse(lines[lines.length - 1]);
}

function runRuntimeServeBatch(runtimeExe, bcPath, requests, extraEnv = {}) {
  const env = { ...process.env, ...extraEnv };
  if (!('TSFG_FORCE_ISA' in extraEnv)) {
    delete env.TSFG_FORCE_ISA;
  }
  const input = `${requests.map((r) => JSON.stringify(r)).join('\n')}\n`;
  const res = spawnSync(runtimeExe, ['--serve', bcPath], {
    input,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
    env,
  });
  assert.equal(res.status, 0, `tsfg-runtime --serve failed (${res.status}):\n${res.stderr}\n${res.stdout}`);
  const lines = res.stdout.trim().split(/\r?\n/).filter(Boolean);
  const responses = lines.map((line) => JSON.parse(line));
  // First line is the server hello/ready banner if present; match responses by `id`.
  const byId = new Map();
  for (const obj of responses) {
    if (obj.id !== undefined) byId.set(obj.id, obj);
  }
  return { responses, byId };
}

test('E3.1 LLVM IR & Disassembly Audit: Proven noalias, Dual-ISA Vectorization (_v2 SSE vs _avx2 YMM), Strict IEEE-754 (Zero FMA/Fast-Math), and Trapping Kernel Guard', async () => {
  const workDir = path.join(resolveTempDir('e3-ir-audit'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = `
@component
class Pos { x: f32 = 0.0; y: f32 = 0.0; }

@component
class Vel { vx: f32 = 0.0; vy: f32 = 0.0; }

@component
class Pos64 { x: f64 = 0.0; }

@component
class Vel64 { vx: f64 = 0.0; }

@component
class OutI32 { q: i32 = 0; }

@component
class InI32 { a: i32 = 0; b: i32 = 1; }

@system
export function integrate(q: Query<[Write<Pos>, Read<Vel>]>, dt: f32): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx * dt;
    p.y = p.y + v.vy * dt;
  }
}

@system
export function scaleF64(q: Query<[Write<Pos64>, Read<Vel64>]>, dt: f64): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx * dt;
  }
}

@system
export function checkedDiv(q: Query<[Write<OutI32>, Read<InI32>]>): void {
  for (const [o, inp] of q) {
    o.q = inp.a / inp.b;
  }
}

export function pureScalarAdd(a: f32, b: f32): f32 {
  return a + b * 2.0;
}

export function scaleSpan(dst: Span<f32>, src: ReadSpan<f32>, k: f32): f32 {
  let acc: f32 = 0.0;
  for (let i: u32 = 0; i < dst.length; i++) {
    const v: f32 = dst[i] + src[i] * k;
    dst[i] = v;
    acc = acc + v;
  }
  return acc;
}
`;
    const { hirJson } = compileTsFilesToHir([{ path: '/src/e3_audit.ts', content: src }]);
    const metaPath = path.join(workDir, 'audit.meta.json');
    const llBuf = runCoreIrUnified(hirJson, [
      '--emit=llvm-ir',
      '--opt=O2',
      '--profile=release-lto',
      '--target=x86_64-pc-windows-msvc',
      '--runtime-abi=tsfg_rt',
      `--out-meta=${metaPath}`,
    ]);
    const llText = llBuf.toString('utf8');
    const meta = JSON.parse(await readFile(metaPath, 'utf8'));

    assert.equal(meta.e3OptReport?.strictFpClean, true);
    assert.ok(meta.e3OptReport.noaliasAnnotatedFns >= 5, `expected >= 5 noalias-annotated fns, got ${meta.e3OptReport.noaliasAnnotatedFns}`);
    assert.ok(meta.e3OptReport.vectorizedLoops >= 4, `expected >= 4 vectorized loops (f32+f64 x v2+avx2), got ${meta.e3OptReport.vectorizedLoops}`);

    const kIntegrate = meta.ecsKernels.find((k) => k.systemName === 'integrate');
    const kScaleF64 = meta.ecsKernels.find((k) => k.systemName === 'scaleF64');
    const kDiv = meta.ecsKernels.find((k) => k.systemName === 'checkedDiv');
    assert.ok(kIntegrate && kScaleF64 && kDiv, 'expected all 3 @system kernels in aotMeta.ecsKernels');
    assert.equal(kIntegrate.canTrap, false);
    assert.equal(kIntegrate.vectorizedV2, true);
    assert.equal(kIntegrate.vectorizedAvx2, true);
    assert.equal(kScaleF64.canTrap, false);
    assert.equal(kScaleF64.vectorizedV2, true);
    assert.equal(kScaleF64.vectorizedAvx2, true);
    // Negative case: trapping i32 div kernel MUST NOT be auto-vectorized.
    assert.equal(kDiv.canTrap, true);
    assert.equal(kDiv.vectorizedV2, false);
    assert.equal(kDiv.vectorizedAvx2, false);

    // Inspect LLVM IR for `noalias`, `readonly`, `!alias.scope`, `!noalias`, vector widths, and strict FP.
    const irIntV2 = extractLlvmFunctionBody(llText, 'tsfg_sys_integrate_v2');
    const irIntAvx2 = extractLlvmFunctionBody(llText, 'tsfg_sys_integrate_avx2');
    const irF64V2 = extractLlvmFunctionBody(llText, 'tsfg_sys_scaleF64_v2');
    const irF64Avx2 = extractLlvmFunctionBody(llText, 'tsfg_sys_scaleF64_avx2');
    const irDivV2 = extractLlvmFunctionBody(llText, 'tsfg_sys_checkedDiv_v2');

    assert.match(irIntV2, /ptr noalias(?:\s+align\s+\d+)? %col_Pos_x/);
    assert.match(irIntV2, /ptr noalias readonly(?:\s+align\s+\d+)? %col_Vel_vx/);
    assert.match(irIntV2, /!alias\.scope !/);
    assert.match(irIntV2, /!noalias !/);
    assert.match(irIntV2, /<4 x float>/);
    assert.doesNotMatch(irIntV2, /<8 x float>/);

    assert.match(irIntAvx2, /<8 x float>/);
    assert.match(irF64V2, /<2 x double>/);
    assert.doesNotMatch(irF64V2, /<4 x double>/);
    assert.match(irF64Avx2, /<4 x double>/);
    assert.doesNotMatch(irDivV2, /<\d+ x i32>/);
    assert.match(irDivV2, /sdiv i32/);

    // Pure-scalar no-GC function receives sound proven `noalias` on (eng, out_val) + scoped metadata.
    const irPureScalar = extractLlvmFunctionBody(llText, meta.exports.pureScalarAdd.sym);
    assert.match(irPureScalar, /define i32 @tsfg_hot_fn_\d+\(ptr noalias %\w+, ptr %\w+, ptr %\w+, i32 %\w+, ptr noalias %\w+\)/);
    assert.match(irPureScalar, /!alias\.scope !/);
    assert.match(irPureScalar, /!noalias !/);

    // Shadow-frame / runtime-calling function MUST NOT receive unsound `noalias` on (eng, out_val).
    const irScaleSpan = extractLlvmFunctionBody(llText, meta.exports.scaleSpan.sym);
    const scaleSpanHeader = irScaleSpan.split('\n')[0];
    assert.match(scaleSpanHeader, /^define i32 @tsfg_hot_fn_\d+\(ptr %\w+, ptr %\w+, ptr %\w+, i32 %\w+, ptr %\w+\)/);
    assert.doesNotMatch(scaleSpanHeader, /\bnoalias\b/);

    // Strict IEEE-754 module invariants: ZERO FMA intrinsics, ZERO fast-math flags, fp-contract=off, target-features exact.
    assert.doesNotMatch(llText, /llvm\.fmuladd|llvm\.fma\./);
    assert.doesNotMatch(llText, /\b(?:fadd|fsub|fmul|fdiv|fneg)\s+(?:fast|reassoc|nnan|ninf|nsz|arcp|contract|afn)\b/);
    assert.match(llText, /"fp-contract"="off"/);
    assert.match(llText, /-avx,-avx2,-avx512f,-fma,-fma4/);
    assert.match(llText, /\+avx2,-fma,-fma4,-avx512f/);

    // Emit native x86-64 COFF object and disassemble both ISA variants.
    const objPath = path.join(workDir, 'audit.obj');
    runCoreIrUnified(hirJson, [
      '--emit=obj',
      '--opt=O2',
      '--target=x86_64-pc-windows-msvc',
      '--runtime-abi=tsfg_rt',
      `--out=${objPath}`,
    ]);
    const objdump = findLlvmObjdump();
    assert.ok(objdump, 'llvm-objdump.exe must exist in locked LLVM closure');
    const dis = spawnSync(
      objdump,
      [
        '-d',
        '--disassemble-symbols=tsfg_sys_integrate_v2,tsfg_sys_integrate_avx2,tsfg_sys_scaleF64_v2,tsfg_sys_scaleF64_avx2',
        objPath,
      ],
      { encoding: 'utf8', windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(dis.status, 0, `llvm-objdump failed: ${dis.stderr}`);

    const asmIntV2 = extractDisasmSymbol(dis.stdout, 'tsfg_sys_integrate_v2');
    const asmIntAvx2 = extractDisasmSymbol(dis.stdout, 'tsfg_sys_integrate_avx2');
    const asmF64V2 = extractDisasmSymbol(dis.stdout, 'tsfg_sys_scaleF64_v2');
    const asmF64Avx2 = extractDisasmSymbol(dis.stdout, 'tsfg_sys_scaleF64_avx2');

    // `_v2` MUST use SSE (`mulps`/`addps`, `mulpd`/`addpd`) and ZERO AVX/YMM/FMA/ZMM instructions.
    assert.match(asmIntV2, /\bmulps\b/);
    assert.match(asmIntV2, /\baddps\b/);
    assert.doesNotMatch(asmIntV2, /\b(?:ymm\d+|zmm\d+|vmulps|vaddps|vfmadd|vfnmadd|vfmsub|vfnmsub)/i);
    assert.match(asmF64V2, /\bmulpd\b/);
    assert.match(asmF64V2, /\baddpd\b/);
    assert.doesNotMatch(asmF64V2, /\b(?:ymm\d+|zmm\d+|vmulpd|vaddpd|vfmadd|vfnmadd|vfmsub|vfnmsub)/i);

    // `_avx2` MUST use 256-bit AVX2 YMM instructions and ZERO FMA/AVX-512 instructions.
    assert.match(asmIntAvx2, /\bvmulps\b.*%ymm/);
    assert.match(asmIntAvx2, /\bvaddps\b.*%ymm/);
    assert.match(asmIntAvx2, /\bvzeroupper\b/);
    assert.doesNotMatch(asmIntAvx2, /\b(?:zmm\d+|vfmadd|vfnmadd|vfmsub|vfnmsub)/i);
    assert.match(asmF64Avx2, /\bvmulpd\b.*%ymm/);
    assert.match(asmF64Avx2, /\bvaddpd\b.*%ymm/);
    assert.doesNotMatch(asmF64Avx2, /\b(?:zmm\d+|vfmadd|vfnmadd|vfmsub|vfnmsub)/i);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('E3.2 End-to-End @system SoA DLL Bitwise Equivalence (VM === AOT(x86-64-v2) === AOT(avx2)) & TSFG_FORCE_ISA=x86-64-v2 Dispatch Fallback', async () => {
  const workDir = path.join(resolveTempDir('e3-ecs-isa-dispatch'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const sysSrc = `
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
    const dllArt = await compileTsToWindowsAot(sysSrc, {
      entry: 'main',
      mode: 'dll',
      outDir: workDir,
      tag: 'e3_ecs_sys',
      emitPdb: false,
    });
    assert.ok(dllArt.dllPath && existsSync(dllArt.dllPath), 'DLL must be linked');
    assert.ok(
      dllArt.aotMeta.ecsKernels?.some((k) => k.symV2 === 'tsfg_sys_integrate_v2' && k.symAvx2 === 'tsfg_sys_integrate_avx2'),
      'aotMeta.ecsKernels must report dual-ISA integrate symbols',
    );

    const bcPath = path.join(workDir, 'host.tbc');
    await writeFile(bcPath, dllArt.compiled.bytes);
    const runtimeExe = resolveRuntimeExe();
    assert.ok(existsSync(runtimeExe), `tsfg-runtime.exe not found at ${runtimeExe}`);

    // 19 entities (2 full AVX2 vectors of 8 + 3 scalar tail rows; 4 SSE vectors of 4 + 3 tail rows)
    // covering FMA-sensitive triplets, -0.0, +0.0, subnormals, overflow -> +/-Inf -> NaN.
    const entities = [
      // Row 0: FMA-sensitive: (1 + 2^-23) * (1 + 2^-23) + (-(1 + 2^-22)) = 0.0 strict, 2^-46 with FMA
      { Pos: { x: -1.0000002384185791, y: -0.0 }, Vel: { vx: 1.0000001192092896, vy: 0.0 } },
      // Row 1: -0.0 preserved when adding -0.0 * (+dt)
      { Pos: { x: -0.0, y: 0.0 }, Vel: { vx: -0.0, vy: -0.0 } },
      // Row 2: subnormal f32 inputs
      { Pos: { x: 1.401298464324817e-45, y: -1.401298464324817e-45 }, Vel: { vx: 1.0e-40, vy: -1.0e-40 } },
      // Row 3: large magnitudes that overflow to +Inf / -Inf on step 1, then +Inf + (-Inf) -> NaN? Here +Inf + (+Inf) -> +Inf
      { Pos: { x: 3.4e38, y: -3.4e38 }, Vel: { vx: 1.0e38, vy: -1.0e38 } },
      // Row 4: subnormal cancellation & negative values
      { Pos: { x: 1.1754942106924411e-38, y: -1.1754942106924411e-38 }, Vel: { vx: -5.877471754111438e-39, vy: 5.877471754111438e-39 } },
    ];
    for (let i = entities.length; i < 19; i++) {
      entities.push({
        Pos: { x: (i - 9) * 0.375 + 1.0e-6 * i, y: (19 - i) * -0.125 },
        Vel: { vx: (i % 5 - 2) * 1.125 + 0.0009765625, vy: (i % 3 - 1) * 0.625 },
      });
    }

    const dt = 1.0000001192092896; // 1 + 2^-23 (triggers FMA divergence on row 0!)
    const baseSetup = [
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

    const runScenario = (stepSystem, extraEnv = {}) => {
      const reqs = [
        ...baseSetup,
        {
          id: 3,
          method: 'ecs_step',
          params: { steps: 2, deterministic: true, workers: 1, systems: [stepSystem] },
        },
        { id: 4, method: 'ecs_inspect', params: { limit: 64 } },
      ];
      const { byId } = runRuntimeServeBatch(runtimeExe, bcPath, reqs, extraEnv);
      assert.equal(byId.get(1)?.ok, true);
      assert.equal(byId.get(2)?.ok, true);
      assert.equal(byId.get(3)?.ok, true, `ecs_step failed: ${JSON.stringify(byId.get(3))}`);
      assert.equal(byId.get(4)?.ok, true);
      return { step: byId.get(3), inspect: byId.get(4) };
    };

    // 1. Zig ECS VM bytecode-op reference
    const vmRes = runScenario({
      name: 'integrate',
      accesses: [{ component: 'Pos', access: 'write' }, { component: 'Vel', access: 'read' }],
      paramsF32: [dt],
      ops: [
        { kind: 'f32_scale_add', dst: [0, 0], a: [1, 0], param: 0 },
        { kind: 'f32_scale_add', dst: [0, 1], a: [1, 1], param: 0 },
      ],
    });

    // 2. Native AOT DLL forced to x86-64-v2 via TSFG_FORCE_ISA=x86-64-v2 (base symbol)
    const v2Res = runScenario(
      {
        name: 'integrate',
        accesses: [{ component: 'Pos', access: 'write' }, { component: 'Vel', access: 'read' }],
        paramsF32: [dt],
        nativeDll: dllArt.dllPath,
        nativeSymbol: 'tsfg_sys_integrate',
        nativeKind: 'integrate_2d',
      },
      { TSFG_FORCE_ISA: 'x86-64-v2' },
    );
    assert.equal(v2Res.step.activeIsa, 'x86-64-v2');
    assert.equal(v2Res.step.resolvedIsa, 'x86-64-v2');

    // 3. Negative fallback: requesting explicit `_avx2` suffix while TSFG_FORCE_ISA=x86-64-v2 MUST resolve `_v2`
    const forcedFallbackRes = runScenario(
      {
        name: 'integrate',
        accesses: [{ component: 'Pos', access: 'write' }, { component: 'Vel', access: 'read' }],
        paramsF32: [dt],
        nativeDll: dllArt.dllPath,
        nativeSymbol: 'tsfg_sys_integrate_avx2',
        nativeKind: 'integrate_2d',
      },
      { TSFG_FORCE_ISA: 'x86-64-v2' },
    );
    assert.equal(forcedFallbackRes.step.activeIsa, 'x86-64-v2');
    assert.equal(forcedFallbackRes.step.resolvedIsa, 'x86-64-v2');

    // 4. Native AOT DLL auto-dispatch (AVX2 on AVX2-capable host, or v2 on non-AVX2 host)
    const autoRes = runScenario({
      name: 'integrate',
      accesses: [{ component: 'Pos', access: 'write' }, { component: 'Vel', access: 'read' }],
      paramsF32: [dt],
      nativeDll: dllArt.dllPath,
      nativeSymbol: 'tsfg_sys_integrate',
      nativeKind: 'integrate_2d',
    });
    assert.ok(autoRes.step.activeIsa === 'avx2' || autoRes.step.activeIsa === 'x86-64-v2');
    assert.equal(autoRes.step.resolvedIsa, autoRes.step.activeIsa);

    // Verify 100% bit-exact raw IEEE-754 `packedHex` across ALL 19 entities:
    // VM === AOT(x86-64-v2) === AOT(forced-fallback) === AOT(auto/avx2)
    assert.equal(vmRes.inspect.soaPackedBitExact, true);
    assert.equal(v2Res.inspect.soaPackedBitExact, true);
    assert.equal(autoRes.inspect.soaPackedBitExact, true);
    assert.equal(vmRes.inspect.entities.length, 19);

    const extractHex = (insp) => insp.entities.map((e) => e.components.Pos.packedHex);
    const vmHex = extractHex(vmRes.inspect);
    const v2Hex = extractHex(v2Res.inspect);
    const fbHex = extractHex(forcedFallbackRes.inspect);
    const autoHex = extractHex(autoRes.inspect);

    assert.deepEqual(v2Hex, vmHex, 'AOT(x86-64-v2) Pos packedHex MUST be bit-identical to VM');
    assert.deepEqual(fbHex, vmHex, 'AOT(forced-fallback) Pos packedHex MUST be bit-identical to VM');
    assert.deepEqual(autoHex, vmHex, `AOT(${autoRes.step.activeIsa}) Pos packedHex MUST be bit-identical to VM`);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('E3.3 General TS Bitwise Equivalence (VM === AOT(x86-64-v2) === AOT(avx2)): FMA-Sensitive IEEE-754, NaN/-0.0/Subnormals, Fuel & First Trap Parity', async () => {
  const workDir = path.join(resolveTempDir('e3-general-isa-parity'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = `
export function fmaSensitiveF32(n: i32): f32 {
  const a: f32 = 1.0000001192092896;
  const b: f32 = 1.0000001192092896;
  const c: f32 = -1.0000002384185791;
  let acc: f32 = 0.0;
  for (let i: i32 = 0; i < n; i++) {
    acc = acc + (a * b + c);
  }
  return acc;
}

export function fmaSensitiveF64(n: i32): f64 {
  const a: f64 = 1.0000000000000002;
  const b: f64 = 1.0000000000000002;
  const c: f64 = -1.0000000000000004;
  let acc: f64 = 0.0;
  for (let i: i32 = 0; i < n; i++) {
    acc = acc + (a * b + c);
  }
  return acc;
}

export function specialF32(mode: i32): f32 {
  if (mode === 0) return -0.0;
  if (mode === 1) {
    const z: f32 = 0.0;
    return z / z; // NaN
  }
  if (mode === 2) {
    const s: f32 = 1.401298464324817e-45; // smallest positive f32 subnormal
    return s + s + s;
  }
  if (mode === 3) {
    const big: f32 = 3.4e38;
    return -(big * big); // -Infinity
  }
  const negZ: f32 = -0.0;
  return negZ + negZ;
}

export function trappingDivLoop(n: i32, zeroAt: i32): i32 {
  let acc: i32 = 0;
  for (let i: i32 = 0; i < n; i++) {
    const den: i32 = i === zeroAt ? 0 : (i + 1);
    acc = acc + (1000 / den);
  }
  return acc;
}

export function burnFuel(n: i32): i32 {
  let s: i32 = 0;
  for (let i: i32 = 0; i < n; i++) {
    s = s + i;
  }
  return s;
}
`;
    const entries = ['fmaSensitiveF32', 'fmaSensitiveF64', 'specialF32', 'trappingDivLoop', 'burnFuel'];
    const aotV2 = await compileTsToWindowsAot(src, {
      entries,
      entry: 'fmaSensitiveF32',
      mode: 'exe',
      isa: 'x86-64-v2',
      outDir: path.join(workDir, 'v2'),
      tag: 'e3_gen_v2',
      emitPdb: false,
    });
    const aotAvx2 = await compileTsToWindowsAot(src, {
      entries,
      entry: 'fmaSensitiveF32',
      mode: 'exe',
      isa: 'avx2',
      outDir: path.join(workDir, 'avx2'),
      tag: 'e3_gen_avx2',
      emitPdb: false,
    });

    const cases = [
      { entry: 'fmaSensitiveF32', args: ['16'] },
      { entry: 'fmaSensitiveF64', args: ['16'] },
      { entry: 'specialF32', args: ['0'] }, // -0.0
      { entry: 'specialF32', args: ['1'] }, // NaN
      { entry: 'specialF32', args: ['2'] }, // subnormal
      { entry: 'specialF32', args: ['3'] }, // -Infinity
      { entry: 'specialF32', args: ['4'] }, // -0.0 + -0.0
      { entry: 'trappingDivLoop', args: ['20', '7'] }, // traps at exact row 7
      { entry: 'trappingDivLoop', args: ['10', '99'] }, // non-trapping
      { entry: 'burnFuel', args: ['500'], fuel: 80 }, // exact fuel exhaustion trap
    ];

    for (const c of cases) {
      const vm = (await runTsOnR05ZigVm(src, { entry: c.entry, entries, args: c.args, fuel: c.fuel })).result;
      const v2 = runAotExe(aotV2.exePath, c.entry, c.args, c.fuel);
      const avx2 = runAotExe(aotAvx2.exePath, c.entry, c.args, c.fuel);

      assert.equal(v2.status, vm.status, `${c.entry}(${c.args}): v2 status mismatch`);
      assert.equal(avx2.status, vm.status, `${c.entry}(${c.args}): avx2 status mismatch`);
      assert.equal(v2.fuelConsumed, vm.fuelConsumed, `${c.entry}(${c.args}): v2 fuel mismatch`);
      assert.equal(avx2.fuelConsumed, vm.fuelConsumed, `${c.entry}(${c.args}): avx2 fuel mismatch`);

      if (vm.status === 'ok') {
        assert.equal(v2.kind, vm.kind, `${c.entry}(${c.args}): v2 kind mismatch`);
        assert.equal(avx2.kind, vm.kind, `${c.entry}(${c.args}): avx2 kind mismatch`);
        if (vm.f32Bits !== undefined) {
          assert.equal(v2.f32Bits, vm.f32Bits, `${c.entry}(${c.args}): v2 f32Bits mismatch`);
          assert.equal(avx2.f32Bits, vm.f32Bits, `${c.entry}(${c.args}): avx2 f32Bits mismatch`);
        } else if (vm.f64Bits !== undefined) {
          assert.equal(v2.f64Bits, vm.f64Bits, `${c.entry}(${c.args}): v2 f64Bits mismatch`);
          assert.equal(avx2.f64Bits, vm.f64Bits, `${c.entry}(${c.args}): avx2 f64Bits mismatch`);
        } else {
          assert.equal(v2.value, vm.value, `${c.entry}(${c.args}): v2 value mismatch`);
          assert.equal(avx2.value, vm.value, `${c.entry}(${c.args}): avx2 value mismatch`);
        }
      } else {
        assert.equal(v2.code, vm.code, `${c.entry}(${c.args}): v2 trap code mismatch`);
        assert.equal(avx2.code, vm.code, `${c.entry}(${c.args}): avx2 trap code mismatch`);
      }
    }

    // Explicitly verify strict IEEE-754 result for FMA-sensitive tests (must be exact +0.0, bits 00000000).
    const fma32V2 = runAotExe(aotV2.exePath, 'fmaSensitiveF32', ['16']);
    const fma32Avx2 = runAotExe(aotAvx2.exePath, 'fmaSensitiveF32', ['16']);
    assert.equal(fma32V2.f32Bits, '00000000');
    assert.equal(fma32Avx2.f32Bits, '00000000');
    // Explicitly verify -0.0 sign bit preserved (`80000000`).
    const negZeroV2 = runAotExe(aotV2.exePath, 'specialF32', ['0']);
    const negZeroAvx2 = runAotExe(aotAvx2.exePath, 'specialF32', ['0']);
    assert.equal(negZeroV2.f32Bits, '80000000');
    assert.equal(negZeroAvx2.f32Bits, '80000000');
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('E3.4 Generalized Bounded Loop Start-Offset Bounds-Check Elision: Positive IR Elision + Negative OOB/Negative-Start Exact Trap & Fuel Parity', async () => {
  const workDir = path.join(resolveTempDir('e3-bounds-elision'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = `
function sumFromStartU32(s: ReadSpan<u32>, start: u32): u32 {
  let acc: u32 = 0;
  for (let i: u32 = start; i < s.length; i++) {
    acc = acc + s[i];
  }
  return acc;
}

function sumRangeU32(s: ReadSpan<u32>, start: u32, end: u32): u32 {
  let acc: u32 = 0;
  for (let i: u32 = start; i < end; i++) {
    acc = acc + s[i];
  }
  return acc;
}

function sumRangeI32(s: ReadSpan<i32>, start: i32, end: i32): i32 {
  let acc: i32 = 0;
  for (let i: i32 = start; i < end; i++) {
    acc = acc + s[i];
  }
  return acc;
}

function addRangesMultiSpan(dst: Span<f32>, src: ReadSpan<f32>, start: u32, end: u32): f32 {
  let acc: f32 = 0.0;
  for (let i: u32 = start; i < end; i++) {
    const v: f32 = dst[i] + src[i];
    dst[i] = v;
    acc = acc + v;
  }
  return acc;
}

function sumFromStartConstBound(s: ReadSpan<u32>, start: u32): u32 {
  let acc: u32 = 0;
  for (let i: u32 = start; i < 8; i++) {
    acc = acc + s[i];
  }
  return acc;
}

export function runStartU32(len: i32, start: u32): u32 {
  const arr: u32[] = [];
  for (let k: i32 = 0; k < len; k++) arr.push(toU32(k + 1));
  return sumFromStartU32(readSpan(arr, 0, arr.length), start);
}

export function runRangeU32(len: i32, start: u32, end: u32): u32 {
  const arr: u32[] = [];
  for (let k: i32 = 0; k < len; k++) arr.push(toU32(k + 1));
  return sumRangeU32(readSpan(arr, 0, arr.length), start, end);
}

export function runRangeI32(len: i32, start: i32, end: i32): i32 {
  const arr: i32[] = [];
  for (let k: i32 = 0; k < len; k++) arr.push(k + 10);
  return sumRangeI32(readSpan(arr, 0, arr.length), start, end);
}

export function runMultiSpan(dstLen: i32, srcLen: i32, start: u32, end: u32): f32 {
  const dst: f32[] = [];
  const src: f32[] = [];
  for (let k: i32 = 0; k < dstLen; k++) dst.push(toF32(k) * 0.5);
  for (let k: i32 = 0; k < srcLen; k++) src.push(toF32(k + 1) * 0.25);
  return addRangesMultiSpan(mutSpan(dst, 0, dst.length), readSpan(src, 0, src.length), start, end);
}

export function runStartConst(len: i32, start: u32): u32 {
  const arr: u32[] = [];
  for (let k: i32 = 0; k < len; k++) arr.push(toU32(k + 2));
  return sumFromStartConstBound(readSpan(arr, 0, arr.length), start);
}
`;
    const entries = ['runStartU32', 'runRangeU32', 'runRangeI32', 'runMultiSpan', 'runStartConst'];
    const { hirJson } = compileTsFilesToHir([{ path: '/src/e3_bounds.ts', content: src }]);
    const metaPath = path.join(workDir, 'bounds.meta.json');
    const llText = runCoreIrUnified(hirJson, [
      '--emit=llvm-ir',
      '--opt=O2',
      '--target=x86_64-pc-windows-msvc',
      '--runtime-abi=tsfg_rt',
      `--out-meta=${metaPath}`,
    ]).toString('utf8');
    const compiled = compileTsSourceToR05Bytecode(src, { entries });
    const fnIndexByName = new Map(compiled.tmeta.functions.map((f, idx) => [f.name, Number.isInteger(f.index) ? f.index : idx]));

    // Positive IR assertions: all 5 generalized start-offset loops emit unchecked fast-path span ops!
    for (const fnName of ['sumFromStartU32', 'sumRangeU32', 'sumRangeI32', 'sumFromStartConstBound']) {
      const sym = `tsfg_hot_fn_${fnIndexByName.get(fnName)}`;
      const ir = extractLlvmFunctionBody(llText, sym);
      assert.match(ir, /@tsfg_rt_span_get_unchecked\b/, `${fnName} must emit unchecked fast-path span get`);
    }
    {
      const sym = `tsfg_hot_fn_${fnIndexByName.get('addRangesMultiSpan')}`;
      const ir = extractLlvmFunctionBody(llText, sym);
      assert.match(ir, /@tsfg_rt_span_get_unchecked\b/, 'addRangesMultiSpan must emit unchecked fast-path span get');
      assert.match(ir, /@tsfg_rt_span_set_unchecked\b/, 'addRangesMultiSpan must emit unchecked fast-path span set');
    }

    // Compile both AOT(x86-64-v2) and AOT(avx2) executables and verify parity against Zig VM.
    const aotV2 = await compileTsToWindowsAot(src, {
      entries,
      entry: 'runStartU32',
      mode: 'exe',
      isa: 'x86-64-v2',
      outDir: path.join(workDir, 'v2'),
      tag: 'e3_bounds_v2',
      emitPdb: false,
    });
    const aotAvx2 = await compileTsToWindowsAot(src, {
      entries,
      entry: 'runStartU32',
      mode: 'exe',
      isa: 'avx2',
      outDir: path.join(workDir, 'avx2'),
      tag: 'e3_bounds_avx2',
      emitPdb: false,
    });

    const cases = [
      // Positive subranges (including 0-trip, single element, non-zero start, mid-slice)
      { entry: 'runStartU32', args: ['16', '0'], expectStatus: 'ok' },
      { entry: 'runStartU32', args: ['16', '5'], expectStatus: 'ok' },
      { entry: 'runStartU32', args: ['16', '16'], expectStatus: 'ok' },
      { entry: 'runStartU32', args: ['16', '25'], expectStatus: 'ok' }, // 0 trips
      { entry: 'runRangeU32', args: ['16', '3', '11'], expectStatus: 'ok' },
      { entry: 'runRangeU32', args: ['16', '12', '4'], expectStatus: 'ok' }, // 0 trips
      { entry: 'runRangeI32', args: ['16', '4', '14'], expectStatus: 'ok' },
      { entry: 'runMultiSpan', args: ['16', '16', '3', '13'], expectStatus: 'ok' },
      { entry: 'runStartConst', args: ['10', '2'], expectStatus: 'ok' },
      // Negative cases: MUST fall back to checked slow path and trap r01-t-bounds at exact index & fuel!
      { entry: 'runRangeI32', args: ['10', '-1', '5'], expectStatus: 'trap', expectCode: 'r01-t-bounds' },
      { entry: 'runRangeU32', args: ['8', '2', '12'], expectStatus: 'trap', expectCode: 'r01-t-bounds' },
      { entry: 'runMultiSpan', args: ['12', '6', '2', '10'], expectStatus: 'trap', expectCode: 'r01-t-bounds' },
      { entry: 'runStartConst', args: ['5', '2'], expectStatus: 'trap', expectCode: 'r01-t-bounds' },
    ];

    for (const c of cases) {
      const vm = (await runTsOnR05ZigVm(src, { entry: c.entry, entries, args: c.args })).result;
      const v2 = runAotExe(aotV2.exePath, c.entry, c.args);
      const avx2 = runAotExe(aotAvx2.exePath, c.entry, c.args);

      assert.equal(vm.status, c.expectStatus, `${c.entry}(${c.args}): unexpected VM status`);
      assert.equal(v2.status, vm.status, `${c.entry}(${c.args}): v2 status mismatch`);
      assert.equal(avx2.status, vm.status, `${c.entry}(${c.args}): avx2 status mismatch`);
      assert.equal(v2.fuelConsumed, vm.fuelConsumed, `${c.entry}(${c.args}): v2 fuel mismatch`);
      assert.equal(avx2.fuelConsumed, vm.fuelConsumed, `${c.entry}(${c.args}): avx2 fuel mismatch`);

      if (vm.status === 'ok') {
        if (vm.f32Bits !== undefined) {
          assert.equal(v2.f32Bits, vm.f32Bits);
          assert.equal(avx2.f32Bits, vm.f32Bits);
        } else {
          assert.equal(v2.value, vm.value);
          assert.equal(avx2.value, vm.value);
        }
      } else {
        assert.equal(vm.code, c.expectCode);
        assert.equal(v2.code, vm.code);
        assert.equal(avx2.code, vm.code);
      }
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('E3.5 Verifier Soundness Regressions: ECS Kernel Bailout (Pre-Loop Guard & Checked Narrowing), Reinterpret Bitcast, Falsy NaN / Float Ternary, and Strict Vectorizer Guards', async () => {
  const workDir = path.join(resolveTempDir('e3-soundness-reg'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = `
@component
class FloatCell { v: f32 = 0.0; }

@component
class BitsCell { bits: u32 = 0; }

@component
class I16Cell { s: i16 = 0; }

@component
class I32Cell { n: i32 = 0; }

@component
class OutFloatCell { v: f32 = 0.0; }

@component
class FlagCell { f: bool = false; }

// 1. Pre-loop guard MUST NOT be discarded by dual-ISA SoA lowering (bails out cleanly).
@system
export function guardedIntegrate(q: Query<[Write<FloatCell>]>, dt: f32): void {
  if (dt <= 0.0) {
    return;
  }
  for (const [c] of q) {
    c.v = c.v + dt;
  }
}

// 2. Checked narrowing (f32 -> i32 / i32 -> i16) MUST bail out cleanly so r01-t-narrow traps are preserved.
@system
export function checkedNarrowSys(q: Query<[Write<I16Cell>, Read<I32Cell>]>): void {
  for (const [o, inp] of q) {
    o.s = toI16(inp.n);
  }
}

@system
export function checkedFloatToIntSys(q: Query<[Write<I32Cell>, Read<FloatCell>]>): void {
  for (const [o, inp] of q) {
    o.n = toI32(inp.v);
  }
}

// 3. Reinterpret conversion MUST emit bitcast (NOT fptoui/uitofp) and remain strict-FP clean.
@system
export function reinterpretFlipSign(q: Query<[Write<BitsCell>, Read<FloatCell>]>): void {
  for (const [b, f] of q) {
    b.bits = f32ToU32Bits(f.v) ^ toU32(0x80000000);
  }
}

// 4. Unary !float (falsy NaN => ueq 0.0) and float ternary condition (one 0.0) MUST emit valid strict IR.
@system
export function floatTruthiness(q: Query<[Write<OutFloatCell>, Write<FlagCell>, Read<FloatCell>]>): void {
  for (const [dst, fl, src] of q) {
    fl.f = !src.v;
    dst.v = src.v ? src.v : 1.0;
  }
}

// 5. General TS loops exercising WAR aliasing with a[0] and induction arithmetic (sext/zext of iv) under -O2.
export function warAliasWithZero(n: i32): f32 {
  const arr: f32[] = [];
  for (let k: i32 = 0; k < n; k++) arr.push(toF32(k + 1));
  const sp: Span<f32> = mutSpan(arr, 0, arr.length);
  for (let i: i32 = 0; i < toI32(sp.length); i++) {
    sp[i] = sp[i] + sp[0] + toF32(i);
  }
  let sum: f32 = 0.0;
  for (let i: u32 = 0; i < sp.length; i++) sum = sum + sp[i];
  return sum;
}
`;
    const { hirJson } = compileTsFilesToHir([{ path: '/src/e3_soundness.ts', content: src }]);
    const metaPath = path.join(workDir, 'soundness.meta.json');
    const llText = runCoreIrUnified(hirJson, [
      '--emit=llvm-ir',
      '--opt=O2',
      '--target=x86_64-pc-windows-msvc',
      '--runtime-abi=tsfg_rt',
      `--out-meta=${metaPath}`,
    ]).toString('utf8');
    const meta = JSON.parse(await readFile(metaPath, 'utf8'));

    assert.equal(meta.e3OptReport?.strictFpClean, true);

    const emittedNames = new Set((meta.ecsKernels ?? []).map((k) => k.systemName));
    // Negative bailouts: guardedIntegrate, checkedNarrowSys, checkedFloatToIntSys MUST NOT emit dual-ISA shortcuts.
    assert.equal(emittedNames.has('guardedIntegrate'), false, 'pre-loop guard system must bail out of SoA shortcut');
    assert.equal(emittedNames.has('checkedNarrowSys'), false, 'checked i32->i16 system must bail out to preserve r01-t-narrow');
    assert.equal(emittedNames.has('checkedFloatToIntSys'), false, 'checked f32->i32 system must bail out to preserve r01-t-narrow');

    // Positive: reinterpretFlipSign emits bitcast at -O0 (folded to raw i32 load + xor at -O2; zero fptoui/fptosi)!
    assert.equal(emittedNames.has('reinterpretFlipSign'), true);
    const llO0 = runCoreIrUnified(hirJson, [
      '--emit=llvm-ir',
      '--opt=O0',
      '--target=x86_64-pc-windows-msvc',
      '--runtime-abi=tsfg_rt',
    ]).toString('utf8');
    const irReinterpO0 = extractLlvmFunctionBody(llO0, 'tsfg_sys_reinterpretFlipSign_v2');
    assert.match(irReinterpO0, /bitcast float .* to i32/);
    const irReinterpV2 = extractLlvmFunctionBody(llText, 'tsfg_sys_reinterpretFlipSign_v2');
    assert.match(irReinterpV2, /(xor i32 .*, -2147483648|fneg\b[\s\S]*bitcast float .* to i32)/);
    assert.doesNotMatch(irReinterpV2, /\bfptoui\b|\bfptosi\b/);

    // Positive: floatTruthiness emits fcmp ueq (falsy NaN) and fcmp one (float ternary) and compiles cleanly to obj!
    assert.equal(emittedNames.has('floatTruthiness'), true);
    const irTruthV2 = extractLlvmFunctionBody(llText, 'tsfg_sys_floatTruthiness_v2');
    assert.match(irTruthV2, /fcmp ueq/);
    assert.match(irTruthV2, /fcmp one/);

    // Emit native x86-64 COFF object to prove LLVM IR verifier + SelectionDAG + X86 backend accept every function cleanly.
    const objPath = path.join(workDir, 'soundness.obj');
    runCoreIrUnified(hirJson, [
      '--emit=obj',
      '--opt=O2',
      '--target=x86_64-pc-windows-msvc',
      '--runtime-abi=tsfg_rt',
      `--out=${objPath}`,
    ]);
    assert.ok(existsSync(objPath), 'COFF object must emit cleanly with zero LLVM errors');

    // Verify WAR aliasing + induction arithmetic loop matches bit-exact VM === AOT(v2) === AOT(avx2).
    const entries = ['warAliasWithZero'];
    const aotV2 = await compileTsToWindowsAot(src, {
      entries,
      entry: 'warAliasWithZero',
      mode: 'exe',
      isa: 'x86-64-v2',
      outDir: path.join(workDir, 'v2'),
      tag: 'e3_war_v2',
      emitPdb: false,
    });
    const aotAvx2 = await compileTsToWindowsAot(src, {
      entries,
      entry: 'warAliasWithZero',
      mode: 'exe',
      isa: 'avx2',
      outDir: path.join(workDir, 'avx2'),
      tag: 'e3_war_avx2',
      emitPdb: false,
    });
    for (const n of ['1', '8', '19']) {
      const vm = (await runTsOnR05ZigVm(src, { entry: 'warAliasWithZero', entries, args: [n] })).result;
      const v2 = runAotExe(aotV2.exePath, 'warAliasWithZero', [n]);
      const avx2 = runAotExe(aotAvx2.exePath, 'warAliasWithZero', [n]);
      assert.equal(vm.status, 'ok');
      assert.equal(v2.status, 'ok');
      assert.equal(avx2.status, 'ok');
      assert.equal(v2.f32Bits, vm.f32Bits, `warAliasWithZero(${n}) v2 mismatch`);
      assert.equal(avx2.f32Bits, vm.f32Bits, `warAliasWithZero(${n}) avx2 mismatch`);
      assert.equal(v2.fuelConsumed, vm.fuelConsumed);
      assert.equal(avx2.fuelConsumed, vm.fuelConsumed);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});
