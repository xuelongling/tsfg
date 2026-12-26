// SPDX-License-Identifier: MIT
// Milestone 3 Comprehensive Verification Suite:
//   1. End-to-End 6-Mode Unified MLIR Pipeline (`tsfg-frontend.exe --tsfg-hir-v1` -> `tsfg-core-ir.exe --tsfg-unified-v1`):
//      - `--emit=bytecode` (`TSFGR05B` v3 binary header/SHA-256 + `.tmeta` sidecar)
//      - `--emit=mlir` (genuine `tsfg.*`, `func`, `arith`, `cf`, `llvm` dialects)
//      - `--emit=llvm-ir` (strict IEEE float, no FMA, `x86-64-v2`, `-avx`, Win64 `sret(%TsfgVal)`)
//      - `--emit=obj` (`-O0` & `-O2` COFF `.obj`, zero AVX/FMA instructions, LIVE native execution against frozen `tsfg_rt_*` C-ABI harness verifying `TsfgAotShadowFrame` push/pop, safepoints, and `tsfg_rt_call_hot`!)
//      - `--emit=abi` (LLVM `DataLayout` exact struct layouts for Win64 MSVC & Linux SysV + `abi.mjs`/`bindgen.mjs` integration)
//      - `--emit=spirv` (valid SPIR-V 1.3 binary words from MLIR `spirv` dialect)
//   2. Adversarial / Negative Verification:
//      - Reject span escape, structural array mutation during active span, `@gpu_kernel` forbidden effects,
//        non-ABI-safe `@abi` types, and `@system` conflicting Read/Write accesses.
//   3. Zero Legacy Lowering Verification on `ts-driver.mjs` & `tsfg-aot-driver.mjs`.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  compileTsFilesToHir,
  compileTsSourceToR05Bytecode,
  ensureR05VmBinary,
  runCoreIrUnified,
  runTsOnR05ZigVm,
} from '../../compiler/ts-driver.mjs';
import { ensureTsfgRuntimeLib, runTsOnWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { queryTsSourceAbiLayouts } from '../../compiler/abi.mjs';
import { generateBindingsFromTsSource } from '../../compiler/bindgen.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveCoreIrExe,
  resolveLldLinkExe,
  resolveTempDir,
  resolveWindowsSdkPaths,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';

const KITCHEN_SINK_TS = `
@value
@abi
export class TransformAbi {
  px: f32 = 0.0;
  py: f32 = 0.0;
  pz: f32 = 0.0;
  flags: u8 = 0;
  id: u64 = 0;
}

@value
export class Vec2 {
  x: i32 = 3;
  y: i32 = 4;
}

@component
export class Position {
  x: f32 = 0.0;
  y: f32 = 0.0;
}

@component
export class Velocity {
  vx: f32 = 1.0;
  vy: f32 = 2.0;
}

class Counter {
  n: i32 = 10;
  step(delta: i32): i32 {
    this.n += delta;
    return this.n;
  }
}

class DoubleCounter extends Counter {
  override step(delta: i32): i32 {
    this.n += delta * 2;
    return this.n;
  }
}

function identity<T>(x: T): T {
  return x;
}

function makeAdder(seed: i32): (k: i32) => i32 {
  let cur: i32 = seed;
  function add(k: i32): i32 {
    cur += k;
    return cur;
  }
  return add;
}

function sumSpan(arr: i32[]): i32 {
  const sp: ReadSpan<i32> = readSpan(arr, 1, 2);
  return sp[0] + sp[1];
}

export function testAll(extra: i32): i32 {
  const v: Vec2 = new Vec2();
  const copy: Vec2 = v;
  copy.x = 50; // @value isolation: v.x remains 3

  const c: Counter = new DoubleCounter();
  const s1: i32 = c.step(identity<i32>(v.x + v.y)); // 10 + 7*2 = 24
  const add: (k: i32) => i32 = makeAdder(s1);
  const s2: i32 = add(6) + add(10); // 30 + 40 = 70

  const arr: i32[] = [10, 100, 200];
  const spSum: i32 = sumSpan(arr); // 300
  arr[0] = 15;

  const s: string = "hi" + "!";
  let strBonus: i32 = 0;
  if (s === "hi!") {
    strBonus = s.length * 10; // 30
  }

  let caught: i32 = 0;
  try {
    throw 40;
  } catch (e) {
    if (typeof e === "number") {
      caught = toI32(e) + 2; // 42
    }
  } finally {
    caught = caught + 1; // 43
  }

  const w8: i8 = wrapI8(extra + 125);
  const u8v: u8 = toU8(255);
  const f32v: f32 = toF32(1.5) + toF32(2.5);
  let fpBonus: i32 = 0;
  if (f32v > toF32(3.5)) {
    fpBonus = 5;
  }
  return v.x + copy.x + s2 + spSum + arr[0] + strBonus + caught + toI32(w8) + toI32(u8v) + fpBonus;
}

@system
export function integrate(dt: f32): void {
  const x: f32 = dt * toF32(2.0);
  if (x > toF32(0.0)) {
    return;
  }
}

@gpu_kernel({ workgroupSize: 64 })
export function saxpy(
  a: StorageReadBuffer<f32>,
  b: StorageReadBuffer<f32>,
  out: StorageBuffer<f32>,
  alpha: UniformBuffer<f32>,
): void {
  const idx: u32 = gpuGlobalInvocationIdX();
  let acc: f32 = a[idx] * alpha.value + b[idx];
  if (acc < toF32(0.0)) {
    acc = toF32(0.0);
  }
  out[idx] = acc;
}
`;

test('M3 Unified MLIR Pipeline (--tsfg-unified-v1): Live v3 VM Verification/Execution, MLIR, LLVM IR, Real tsfg_runtime.lib COFF .obj Execution, LLVM DataLayout ABI, and SPIR-V 1.3', async () => {
  const workDir = path.join(resolveTempDir('m3-unified-e2e'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const { hir, hirJson } = compileTsFilesToHir([{ path: '/src/main.ts', content: KITCHEN_SINK_TS }], {
      rootFile: '/src/main.ts',
    });
    assert.ok(hir.functions.length >= 10, 'expected compiled HIR functions');

    // 1. `--emit=bytecode`: Canonical TSFGR05B v3 + .tmeta sidecar + LIVE verification & execution on real `tsfg-vm.exe`!
    const tbcPath = path.join(workDir, 'out.tbc');
    const tmetaPath = path.join(workDir, 'out.tmeta.json');
    runCoreIrUnified(hirJson, ['--emit=bytecode', '--bytecode-version=3', `--out=${tbcPath}`, `--out-meta=${tmetaPath}`]);
    const tbc = await readFile(tbcPath);
    assert.equal(tbc.subarray(0, 8).toString('ascii'), 'TSFGR05B');
    assert.equal(tbc.readUInt32LE(8), 3, 'bytecode version must be v3');
    assert.equal(tbc.readUInt32LE(12), tbc.length, 'total_len must equal file byte size');
    const expectedSha = createHash('sha256').update(tbc.subarray(48)).digest();
    assert.ok(tbc.subarray(16, 48).equals(expectedSha), 'TSFGR05B v3 SHA-256 digest must match payload');
    const tmeta = JSON.parse(await readFile(tmetaPath, 'utf8'));
    assert.equal(tmeta.bytecodeVersion, 3);
    assert.ok(tmeta.exports.testAll !== undefined, 'tmeta must export testAll');
    assert.ok(Array.isArray(tmeta.gpuKernels) && tmeta.gpuKernels.some((k) => k.name === 'saxpy'), 'tmeta must record saxpy @gpu_kernel');
    assert.ok(Array.isArray(tmeta.ecsSystems) && tmeta.ecsSystems.some((s) => s.name === 'integrate'), 'tmeta must record integrate @system');

    const vmExe = await ensureR05VmBinary();
    const vmVerify = spawnSync(vmExe, ['--verify-only'], { input: tbc, windowsHide: true, encoding: 'utf8' });
    assert.equal(vmVerify.status, 0, `tsfg-vm --verify-only rejected v3 bytecode:\n${vmVerify.stderr}`);
    const verifyJson = JSON.parse(vmVerify.stdout.trim());
    assert.equal(verifyJson.status, 'verified');
    assert.equal(verifyJson.version, 3);

    const vmRun = spawnSync(vmExe, ['--run', String(tmeta.exports.testAll.fnIdx), '--args', '10'], {
      input: tbc, windowsHide: true, encoding: 'utf8',
    });
    assert.equal(vmRun.status, 0, `tsfg-vm --run failed:\n${vmRun.stderr}`);
    const vmData = JSON.parse(vmRun.stdout.trim());
    assert.equal(vmData.status, 'ok', `VM v3 run failed: ${JSON.stringify(vmData)}`);
    assert.equal(vmData.i32, 650, `VM v3 result mismatch: ${JSON.stringify(vmData)}`);

    // 2. `--emit=mlir`: Genuine MLIR with `tsfg.*` domain ops + `func`/`arith`/`cf`/`llvm`
    const mlirPath = path.join(workDir, 'out.mlir');
    runCoreIrUnified(hirJson, ['--emit=mlir', '--opt=O2', `--out=${mlirPath}`]);
    const mlirText = await readFile(mlirPath, 'utf8');
    assert.match(mlirText, /func\.func @tsfg_hot_testAll/);
    assert.match(mlirText, /"tsfg\.fuel"/);
    assert.match(mlirText, /"tsfg\.safepoint"/);
    assert.match(mlirText, /"tsfg\.call_hot"/);
    assert.match(mlirText, /"tsfg\.fn_addr"/);
    assert.match(mlirText, /"tsfg\.borrow_begin"/);
    assert.match(mlirText, /"tsfg\.borrow_end"/);
    assert.match(mlirText, /arith\./);
    assert.match(mlirText, /cf\./);

    // 3. `--emit=llvm-ir`: Strict IEEE FP (NO FMA, NO fast-math), x86-64-v2 -avx, Win64 sret(%TsfgVal)
    const llPath = path.join(workDir, 'out.ll');
    runCoreIrUnified(hirJson, ['--emit=llvm-ir', '--opt=O2', '--target=x86_64-pc-windows-msvc', `--out=${llPath}`]);
    const llText = await readFile(llPath, 'utf8');
    assert.match(llText, /target triple = "x86_64-pc-windows-msvc"/);
    assert.match(llText, /"target-cpu"="x86-64-v2"/);
    assert.match(llText, /"target-features"="-avx,-avx2,-avx512f,-fma,-fma4"/);
    assert.match(llText, /"fp-contract"="off"/);
    assert.doesNotMatch(llText, /\bfast\s+(fadd|fsub|fmul|fdiv)/, 'fast-math forbidden in strict IEEE LLVM IR');
    assert.match(llText, /sret\(/, 'Win64 16B TsfgVal returns must carry sret attribute');
    assert.match(llText, /@tsfg_rt_push_shadow_frame/);
    assert.match(llText, /@tsfg_rt_pop_shadow_frame/);
    assert.match(llText, /@tsfg_rt_gc_safepoint/);
    assert.match(llText, /@tsfg_rt_call_hot/);
    assert.match(llText, /@tsfg_rt_register_hot_native/);

    // 4. `--emit=obj` (`-O0` & `-O2`) + Disassembly AVX/FMA Audit + LIVE Windows x64 Execution linked DIRECTLY against REAL `tsfg_runtime.lib` (ZERO mocks!)
    const objO0Path = path.join(workDir, 'out_o0.obj');
    const objO2Path = path.join(workDir, 'out_o2.obj');
    const aotMetaPath = path.join(workDir, 'out_o2.meta.json');
    runCoreIrUnified(hirJson, ['--emit=obj', '--opt=O0', '--runtime-abi=tsfg_rt', `--out=${objO0Path}`]);
    runCoreIrUnified(hirJson, ['--emit=obj', '--opt=O2', '--runtime-abi=tsfg_rt', `--out=${objO2Path}`, `--out-meta=${aotMetaPath}`]);
    const objBytes = await readFile(objO2Path);
    assert.equal(objBytes.readUInt16LE(0), 0x8664, 'COFF .obj must have AMD64 machine header 0x8664');

    const llvmBinDir = path.dirname(resolveClangClExe());
    const objdump = path.join(llvmBinDir, 'llvm-objdump.exe');
    const dis = spawnSync(objdump, ['-d', objO2Path], { windowsHide: true, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
    assert.equal(dis.status, 0, dis.stderr);
    assert.doesNotMatch(dis.stdout, /\b(vadd|vsub|vmul|vdiv|vfmadd|vfmsub|vfnmadd|ymm\d|zmm\d)\b/, 'x86-64-v2 -mno-avx COFF .obj must contain ZERO AVX/FMA instructions');

    const runtimeLibPath = await ensureTsfgRuntimeLib();
    const realHarnessC = `
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>

typedef struct TsfgVal {
  uint16_t tag;
  uint16_t flags;
  uint32_t aux;
  uint64_t payload;
} TsfgVal;

extern void *tsfg_engine_create(size_t max_heap_bytes, size_t arena_bytes, uint32_t worker_threads);
extern void tsfg_engine_destroy(void *eng);
extern void tsfg_rt_reset_call(void *eng, uint64_t fuel, uint32_t max_depth);
extern int32_t tsfg_rt_get_trap(void *eng);
extern int32_t tsfg_rt_has_exc(void *eng);
extern int32_t tsfg_aot_bootstrap(void *eng);
extern int32_t tsfg_hot_testAll(void *eng, void *env_obj, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);

int main(void) {
  void *eng = tsfg_engine_create(16 * 1024 * 1024, 65536, 1);
  if (!eng) return 11;
  tsfg_rt_reset_call(eng, 100000, 64);
  int32_t boot_rc = tsfg_aot_bootstrap(eng);
  TsfgVal arg0 = { 3, 0, 0, 10 }; // extra = 10 -> wrapI8(135) = -121
  TsfgVal out = { 0, 0, 0, 0 };
  int32_t rc = tsfg_hot_testAll(eng, NULL, &arg0, 1, &out);
  int32_t trap = tsfg_rt_get_trap(eng);
  int32_t has_exc = tsfg_rt_has_exc(eng);
  printf("{\\"bootRc\\":%d,\\"rc\\":%d,\\"trap\\":%d,\\"hasExc\\":%d,\\"tag\\":%u,\\"i32\\":%d}\\n",
    boot_rc, rc, trap, has_exc, (unsigned)out.tag, (int32_t)(uint32_t)out.payload);
  tsfg_engine_destroy(eng);
  return 0;
}
`;
    const harnessCPath = path.join(workDir, 'rt_harness.c');
    const harnessObjPath = path.join(workDir, 'rt_harness.obj');
    const harnessExePath = path.join(workDir, 'rt_harness.exe');
    await writeFile(harnessCPath, realHarnessC, 'utf8');

    const winSdk = resolveWindowsSdkPaths();
    const cc = spawnSync(
      resolveClangClExe(),
      [
        '/c', '/O2', '/MT',
        `/I${winSdk.msvcInc}`, `/I${winSdk.ucrtInc}`, `/I${winSdk.umInc}`, `/I${winSdk.sharedInc}`,
        harnessCPath, `/Fo${harnessObjPath}`,
      ],
      { windowsHide: true, encoding: 'utf8' },
    );
    assert.equal(cc.status, 0, `clang-cl rt_harness failed:\n${cc.stderr}`);

    const ld = spawnSync(
      resolveLldLinkExe(),
      [
        '/MACHINE:X64', '/NODEFAULTLIB', `/OUT:${harnessExePath}`,
        `/LIBPATH:${winSdk.msvcLib}`, `/LIBPATH:${winSdk.ucrtLib}`, `/LIBPATH:${winSdk.umLib}`,
        harnessObjPath, objO2Path, runtimeLibPath,
        ...(winSdk.builtinsLib ? [winSdk.builtinsLib] : []),
        'libcmt.lib', 'libvcruntime.lib', 'libucrt.lib', 'kernel32.lib', 'ntdll.lib',
      ],
      { windowsHide: true, encoding: 'utf8' },
    );
    assert.equal(ld.status, 0, `lld-link rt_harness against REAL tsfg_runtime.lib failed:\n${ld.stderr}`);

    const exec = spawnSync(harnessExePath, [], { windowsHide: true, encoding: 'utf8' });
    assert.equal(exec.status, 0, `rt_harness execution failed:\n${exec.stderr}`);
    const runData = JSON.parse(exec.stdout.trim());
    // Oracle: v.x(3) + copy.x(50) + s2(70) + spSum(300) + arr[0](15) + strBonus(30) + caught(43) + w8(-121) + u8v(255) + fpBonus(5) = 650!
    assert.equal(runData.bootRc, 0);
    assert.equal(runData.rc, 0);
    assert.equal(runData.trap, 0);
    assert.equal(runData.hasExc, 0);
    assert.equal(runData.tag, 3);
    assert.equal(runData.i32, 650, `real tsfg_runtime.lib native COFF .obj result mismatch: ${JSON.stringify(runData)}`);
    assert.equal(runData.i32, vmData.i32, 'Real tsfg_runtime.lib AOT must match real v3 VM bit-for-bit');

    // 5. `--emit=abi`: Genuine LLVM `DataLayout` exact struct layouts for Win64 MSVC & Linux SysV
    const abiPath = path.join(workDir, 'out.abi.json');
    runCoreIrUnified(hirJson, ['--emit=abi', `--out=${abiPath}`]);
    const abiJson = JSON.parse(await readFile(abiPath, 'utf8'));
    assert.equal(abiJson.family, 'tsfg.unified-abi-layout');
    for (const triple of ['x86_64-pc-windows-msvc', 'x86_64-unknown-linux-gnu']) {
      const tEntry = abiJson.targets[triple];
      assert.ok(tEntry && typeof tEntry.llvmDataLayout === 'string', `missing LLVM DataLayout for ${triple}`);
      const tf = tEntry.types.find((t) => t.name === 'TransformAbi');
      assert.ok(tf, `missing TransformAbi layout for ${triple}`);
      // px(0..4), py(4..8), pz(8..12), flags(12..13), pad(13..16), id:u64(16..24) => size=24, align=8!
      assert.equal(tf.byteSize, 24);
      assert.equal(tf.align, 8);
      assert.equal(tf.fields[0].offset, 0);
      assert.equal(tf.fields[3].offset, 12);
      assert.equal(tf.fields[4].offset, 16);
    }

    // Verify `abi.mjs` & `bindgen.mjs` single-source-of-truth TypeScript `@abi` integration
    const tsAbi = queryTsSourceAbiLayouts(KITCHEN_SINK_TS);
    assert.equal(tsAbi.abiReport.targets['x86_64-pc-windows-msvc'].types.find((t) => t.name === 'TransformAbi').byteSize, 24);
    const bindings = generateBindingsFromTsSource(KITCHEN_SINK_TS);
    assert.match(bindings.zig, /pub const TransformAbi = extern struct/);
    assert.match(bindings.cHeader, /_Static_assert\(sizeof\(TransformAbi\) == 24/);
    assert.match(bindings.tsDeclarations, /TSFG_ABI_LAYOUT_ASSERTIONS/);

    // 6. `--emit=spirv`: Genuine MLIR `spirv` dialect -> valid SPIR-V 1.3 binary words
    const spvPath = path.join(workDir, 'saxpy.spv');
    const spvMetaPath = path.join(workDir, 'saxpy.spv.json');
    runCoreIrUnified(hirJson, ['--emit=spirv', `--out=${spvPath}`, `--out-meta=${spvMetaPath}`]);
    const spv = await readFile(spvPath);
    assert.ok(spv.length >= 20 && (spv.length % 4) === 0, 'SPIR-V binary must be 32-bit word aligned');
    assert.equal(spv.readUInt32LE(0), 0x07230203, 'SPIR-V magic must be 0x07230203');
    assert.equal(spv.readUInt32LE(4), 0x00010300, 'SPIR-V version must be 1.3 (0x00010300)');
    const spvMeta = JSON.parse(await readFile(spvMetaPath, 'utf8'));
    assert.equal(spvMeta.family, 'tsfg.unified-spirv');
    assert.equal(spvMeta.spirvVersion, '1.3');
    assert.equal(spvMeta.magic, '0x07230203');
    assert.equal(spvMeta.kernel, 'saxpy');
    assert.deepEqual(spvMeta.workgroupSize, [64, 1, 1]);
    assert.equal(spvMeta.bindings.length, 4);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('M3 Adversarial Verifier Rejects Span Escapes, Span Mutation Conflicts, GPU Illegal Effects, Non-ABI Types, and ECS Conflicts', () => {
  const coreExe = resolveCoreIrExe();

  const runUnifiedRaw = (hirObj, emitMode = 'bytecode') => {
    const res = spawnSync(coreExe, ['--tsfg-unified-v1', `--emit=${emitMode}`], {
      input: JSON.stringify(hirObj),
      encoding: 'utf8',
      windowsHide: true,
    });
    return { status: res.status, stderr: res.stderr, stdout: res.stdout };
  };

  // 1. Span escape (returning ReadSpan from function -> r03-span-escape!)
  {
    const src = `
export function leakSpan(arr: i32[]): ReadSpan<i32> {
  const sp: ReadSpan<i32> = readSpan(arr, 0, 1);
  return sp;
}
`;
    let rejectedByFrontend = false;
    let hirJson = null;
    try {
      hirJson = compileTsFilesToHir([{ path: '/src/leak.ts', content: src }], { rootFile: '/src/leak.ts' }).hirJson;
    } catch (e) {
      rejectedByFrontend = true;
      assert.match(String(e), /span|escape/i);
    }
    if (!rejectedByFrontend) {
      const r = spawnSync(coreExe, ['--tsfg-unified-v1', '--emit=bytecode'], {
        input: hirJson, encoding: 'utf8', windowsHide: true,
      });
      assert.notEqual(r.status, 0, 'Core IR verifier must reject escaping ReadSpan');
      assert.match(r.stderr, /r03-span-escape/);
    }
  }

  // 2. Structural mutation (`arr.push`) while `ReadSpan` is live -> rejected by frontend AND independently by Core IR (`r03-span-mut-conflict`)!
  {
    const src = `
export function mutateUnderSpan(arr: i32[]): i32 {
  const sp: ReadSpan<i32> = readSpan(arr, 0, 2);
  arr.push(99);
  return sp[0] + sp[1];
}
`;
    assert.throws(
      () => compileTsFilesToHir([{ path: '/src/mut.ts', content: src }], { rootFile: '/src/mut.ts' }),
      /span-borrow-conflict|r03-span-mut-conflict/i,
    );

    // Direct HIR adversarial probe proving C++ Core IR verifier independently enforces r03-span-escape & r03-span-mut-conflict!
    const badSpanMutHir = {
      schemaVersion: 'tsfg.hir.v1',
      target: 'x86_64-pc-windows-msvc',
      abiHash: 'sha256:00',
      staticSchemaHash: 'sha256:00',
      modules: ['/src/bad_span.ts'],
      initOrder: [],
      types: [],
      globals: [],
      exports: { mutSpan: 'fn:mutSpan' },
      functions: [
        {
          id: 'fn:mutSpan',
          name: 'mutSpan',
          kind: 'function',
          modulePath: '/src/bad_span.ts',
          exported: true,
          params: [{ name: 'arr', type: 'i32[]' }],
          returnType: 'i32',
          captures: [],
          needsEnv: false,
          ownEnvSlots: [],
          effects: { reads: [], writes: [], mayThrow: false, mayAlloc: false, capabilities: [] },
          directCalls: [],
          body: [
            {
              kind: 'var',
              name: 'sp',
              type: 'ReadSpan<i32>',
              expr: {
                kind: 'read_span',
                type: 'ReadSpan<i32>',
                receiver: { kind: 'local', name: 'arr', type: 'i32[]' },
                args: [
                  { kind: 'int_lit', type: 'i32', intVal: '0' },
                  { kind: 'int_lit', type: 'i32', intVal: '2' },
                ],
              },
            },
            {
              kind: 'expr',
              expr: {
                kind: 'arr_op',
                op: 'push',
                type: 'u32',
                receiver: { kind: 'local', name: 'arr', type: 'i32[]' },
                args: [{ kind: 'int_lit', type: 'i32', intVal: '99' }],
              },
            },
            {
              kind: 'return',
              expr: {
                kind: 'elem_get',
                type: 'i32',
                receiver: { kind: 'local', name: 'sp', type: 'ReadSpan<i32>' },
                args: [{ kind: 'int_lit', type: 'i32', intVal: '0' }],
              },
            },
          ],
        },
      ],
    };
    const rm = runUnifiedRaw(badSpanMutHir, 'bytecode');
    assert.notEqual(rm.status, 0, 'Core IR verifier must reject structural mutation while span is live');
    assert.match(rm.stderr, /r03-span-mut-conflict/);

    /** @type {any} */
    const badSpanEscHir = structuredClone(badSpanMutHir);
    badSpanEscHir.functions[0].returnType = 'ReadSpan<i32>';
    badSpanEscHir.functions[0].body = [
      badSpanMutHir.functions[0].body[0],
      { kind: 'return', expr: { kind: 'local', name: 'sp', type: 'ReadSpan<i32>' } },
    ];
    const re = runUnifiedRaw(badSpanEscHir, 'bytecode');
    assert.notEqual(re.status, 0, 'Core IR verifier must reject returning ReadSpan');
    assert.match(re.stderr, /r03-span-escape/);
  }

  // 3. Direct HIR adversarial probe: `@gpu_kernel` with heap allocation (`new`) or `throw` -> `r11-gpu-illegal-effect`!
  {
    const badGpuHir = {
      schemaVersion: 'tsfg.hir.v1',
      target: 'x86_64-pc-windows-msvc',
      abiHash: 'sha256:00',
      staticSchemaHash: 'sha256:00',
      modules: ['/src/bad_gpu.ts'],
      initOrder: [],
      types: [],
      globals: [],
      exports: { badKernel: 'fn:badKernel' },
      functions: [
        {
          id: 'fn:badKernel',
          name: 'badKernel',
          kind: 'gpu_kernel',
          modulePath: '/src/bad_gpu.ts',
          exported: true,
          params: [],
          returnType: 'void',
          captures: [],
          needsEnv: false,
          ownEnvSlots: [],
          effects: { reads: [], writes: [], mayThrow: true, mayAlloc: true, capabilities: [] },
          directCalls: [],
          gpuKernel: { workgroupSize: [64, 1, 1], bindings: [] },
          body: [{ kind: 'throw', expr: { kind: 'int_lit', type: 'i32', intVal: '1' } }],
        },
      ],
    };
    const r = runUnifiedRaw(badGpuHir, 'spirv');
    assert.notEqual(r.status, 0, 'Core IR verifier must reject @gpu_kernel with forbidden effects');
    assert.match(r.stderr, /r11-gpu-illegal-effect/);
  }

  // 4. Direct HIR adversarial probe: non-ABI-safe `@abi` type containing `string` -> `r04-abi-forbidden-type`!
  {
    const badAbiHir = {
      schemaVersion: 'tsfg.hir.v1',
      target: 'x86_64-pc-windows-msvc',
      abiHash: 'sha256:00',
      staticSchemaHash: 'sha256:00',
      modules: ['/src/bad_abi.ts'],
      initOrder: [],
      types: [
        {
          id: 'type:BadAbi',
          name: 'BadAbi',
          kind: 'class',
          numericTypeId: 100,
          isAbi: true,
          fields: [{ name: 'label', type: 'string', index: 0, mutable: true }],
          methods: [],
        },
      ],
      globals: [],
      exports: {},
      functions: [],
    };
    const r = runUnifiedRaw(badAbiHir, 'abi');
    assert.notEqual(r.status, 0, 'Core IR verifier must reject non-ABI-safe @abi struct');
    assert.match(r.stderr, /r04-abi-forbidden-type/);
  }

  // 5. Direct HIR adversarial probe: `@system` declaring overlapping read & write -> `r10-ecs-access-conflict`!
  {
    const badEcsHir = {
      schemaVersion: 'tsfg.hir.v1',
      target: 'x86_64-pc-windows-msvc',
      abiHash: 'sha256:00',
      staticSchemaHash: 'sha256:00',
      modules: ['/src/bad_ecs.ts'],
      initOrder: [],
      types: [],
      globals: [],
      exports: { badSys: 'fn:badSys' },
      functions: [
        {
          id: 'fn:badSys',
          name: 'badSys',
          kind: 'ecs_system',
          modulePath: '/src/bad_ecs.ts',
          exported: true,
          params: [],
          returnType: 'void',
          captures: [],
          needsEnv: false,
          ownEnvSlots: [],
          effects: { reads: ['Position'], writes: ['Position'], mayThrow: false, mayAlloc: false, capabilities: [] },
          directCalls: [],
          ecsSystem: {
            accesses: [
              { component: 'Position', componentId: 'type:Position', access: 'read' },
              { component: 'Position', componentId: 'type:Position', access: 'write' },
            ],
          },
          body: [],
        },
      ],
    };
    const r = runUnifiedRaw(badEcsHir, 'bytecode');
    assert.notEqual(r.status, 0, 'Core IR verifier must reject @system with conflicting Read & Write');
    assert.match(r.stderr, /r10-ecs-access-conflict/);
  }
});

test('M3 Live Parity: arr.pop, Map/Set has/delete, Checked Conversions, Math.min(NaN), Moving-GC Closures, SPIR-V Loop Break/Continue, Alias Borrow Conflict, and ABI Robustness', async () => {
  const workDir = path.join(resolveTempDir('m3-r1-fixes'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    // 1. Live VM v3 vs Real `tsfg_runtime.lib` AOT: arr.pop() length shrink + Map/Set has/delete + Moving-GC closure stress + shift valid!
    const liveSrc = `
function makeAcc(seed: i32): (x: i32) => i32 {
  let sum: i32 = seed;
  function step(x: i32): i32 {
    sum = sum + x;
    return sum;
  }
  return step;
}

export function runAll(n: i32): i32 {
  const arr: i32[] = [10, 20, 30];
  const popped: i32 = arr.pop() ?? 0;
  let total: i32 = popped * 100 + toI32(arr.length); // 3002!

  const m: Map<i32, i32> = new Map<i32, i32>();
  m.set(1, 40);
  m.set(2, 50);
  if (m.has(1)) { total = total + (m.get(1) ?? 0); } // +40 = 3042
  if (m.delete(2)) { total = total + 10; }           // +10 = 3052
  if (!m.has(2)) { total = total + m.size * 5; }     // +5  = 3057

  const s: Set<i32> = new Set<i32>();
  s.add(7);
  s.add(9);
  if (s.has(7)) { total = total + 3; }               // +3  = 3060
  if (s.delete(7)) { total = total + 4; }            // +4  = 3064
  if (!s.has(7)) { total = total + s.size; }         // +1  = 3065

  // Moving-GC closure stress across repeated safepoints & hot calls!
  const acc: (x: i32) => i32 = makeAcc(n);
  let i: i32 = 0;
  let clRes: i32 = 0;
  while (i < 16) {
    const tmp: string = "gc-" + "stress";
    clRes = acc(tmp.length); // +9 per iteration
    i = i + 1;
  }
  const shifted: i32 = 1 << 4; // 16 (valid shift count!)
  return total + clRes + shifted;
}

export function testMathNan(): f64 {
  const z: f64 = 0.0 / 0.0;
  const a: f64 = Math.min(z, 1.0);
  const b: f64 = Math.max(1.0, z);
  return a + b;
}

export function testCheckedI8(): i32 {
  const x: i8 = toI8(1000);
  return toI32(x);
}

export function testCheckedFloat(): i32 {
  const f: f64 = 1e20;
  return toI32(f);
}

export function testShiftTrap(a: i32): i32 {
  const s: i32 = 32;
  return a << s;
}
`;
    // Expected for runAll(5): 3065 + (5 + 16*9 = 149) + 16 = 3230!
    const vmRunAll = await runTsOnR05ZigVm(liveSrc, { entry: 'runAll', args: ['5'] });
    const aotRunAll = await runTsOnWindowsAot(liveSrc, { entry: 'runAll', args: ['i32:5'], outDir: path.join(workDir, 'aot1'), emitPdb: false });
    assert.equal(vmRunAll.compiled.bytecodeVersion, 3);
    assert.equal(aotRunAll.artifact.runtimeAbi, 'tsfg_rt');
    assert.equal(vmRunAll.result.status, 'ok');
    assert.equal(aotRunAll.result.status, 'ok');
    assert.equal(vmRunAll.result.i32, 3230);
    assert.equal(aotRunAll.result.i32, 3230);

    // Math.min(NaN, 1.0) & Math.max(1.0, NaN) -> canonical qNaN 7ff8000000000000!
    const vmNan = await runTsOnR05ZigVm(liveSrc, { entry: 'testMathNan' });
    const aotNan = await runTsOnWindowsAot(liveSrc, { entry: 'testMathNan', outDir: path.join(workDir, 'aot_nan'), emitPdb: false });
    assert.equal(vmNan.result.f64Bits, '7ff8000000000000');
    assert.equal(aotNan.result.f64Bits, '7ff8000000000000');

    // Checked scalar conversions: toI8(1000) & toI32(1e20) -> TRAP_NARROW (11) / r01-t-narrow!
    const vmNarrow1 = await runTsOnR05ZigVm(liveSrc, { entry: 'testCheckedI8' });
    const aotNarrow1 = await runTsOnWindowsAot(liveSrc, { entry: 'testCheckedI8', outDir: path.join(workDir, 'aot_n1'), emitPdb: false });
    assert.equal(vmNarrow1.result.status, 'trap');
    assert.equal(vmNarrow1.result.code, 'r01-t-narrow');
    assert.equal(aotNarrow1.result.status, 'trap');
    assert.equal(aotNarrow1.result.trap, 11);

    const vmNarrow2 = await runTsOnR05ZigVm(liveSrc, { entry: 'testCheckedFloat' });
    const aotNarrow2 = await runTsOnWindowsAot(liveSrc, { entry: 'testCheckedFloat', outDir: path.join(workDir, 'aot_n2'), emitPdb: false });
    assert.equal(vmNarrow2.result.status, 'trap');
    assert.equal(vmNarrow2.result.code, 'r01-t-narrow');
    assert.equal(aotNarrow2.result.status, 'trap');
    assert.equal(aotNarrow2.result.trap, 11);

    // Invalid shift count -> TRAP_SHIFT_COUNT (15) / r01-t-shift-count!
    const vmShift = await runTsOnR05ZigVm(liveSrc, { entry: 'testShiftTrap', args: ['7'] });
    const aotShift = await runTsOnWindowsAot(liveSrc, { entry: 'testShiftTrap', args: ['i32:7'], outDir: path.join(workDir, 'aot_sh'), emitPdb: false });
    assert.equal(vmShift.result.status, 'trap');
    assert.equal(vmShift.result.code, 'r01-t-shift-count');
    assert.equal(aotShift.result.status, 'trap');
    assert.equal(aotShift.result.trap, 15);

    // 2. SPIR-V `continue` AND `break` inside `if` inside `while` loop!
    const spvLoopSrc = `
@gpu_kernel({ workgroupSize: 32 })
export function loopControl(data: StorageBuffer<f32>): void {
  const idx: u32 = gpuGlobalInvocationIdX();
  let acc: f32 = toF32(0.0);
  let i: i32 = 0;
  while (i < 16) {
    i = i + 1;
    if (i === 3) {
      continue;
    }
    if (i === 10) {
      break;
    }
    acc = acc + toF32(1.0);
  }
  data[idx] = acc;
}
`;
    const { hirJson: spvHir } = compileTsFilesToHir([{ path: '/src/spv_loop.ts', content: spvLoopSrc }], { rootFile: '/src/spv_loop.ts' });
    const spvLoopPath = path.join(workDir, 'loop.spv');
    runCoreIrUnified(spvHir, ['--emit=spirv', `--out=${spvLoopPath}`]);
    const spvLoopBytes = await readFile(spvLoopPath);
    assert.ok(spvLoopBytes.length >= 20 && (spvLoopBytes.length % 4) === 0);
    assert.equal(spvLoopBytes.readUInt32LE(0), 0x07230203);
    assert.equal(spvLoopBytes.readUInt32LE(4), 0x00010300);

    // 3. Borrow verifier local array alias conflict (`let alias = arr; alias.push(9);`) -> r03-span-mut-conflict!
    const coreExe = resolveCoreIrExe();
    const aliasConflictHir = {
      schemaVersion: 'tsfg.hir.v1',
      target: 'x86_64-pc-windows-msvc',
      abiHash: 'sha256:00',
      staticSchemaHash: 'sha256:00',
      modules: ['/src/alias.ts'],
      initOrder: [],
      types: [],
      globals: [],
      exports: { badAlias: 'fn:badAlias' },
      functions: [
        {
          id: 'fn:badAlias',
          name: 'badAlias',
          kind: 'function',
          modulePath: '/src/alias.ts',
          exported: true,
          params: [{ name: 'arr', type: 'i32[]' }],
          returnType: 'i32',
          captures: [],
          needsEnv: false,
          ownEnvSlots: [],
          effects: [],
          directCalls: [],
          body: [
            {
              kind: 'var', name: 'sp', type: 'ReadSpan<i32>',
              expr: {
                kind: 'read_span', type: 'ReadSpan<i32>',
                receiver: { kind: 'local', name: 'arr', type: 'i32[]' },
                args: [{ kind: 'int_lit', type: 'i32', intVal: '0' }, { kind: 'int_lit', type: 'i32', intVal: '2' }],
              },
            },
            { kind: 'var', name: 'alias', type: 'i32[]', expr: { kind: 'local', name: 'arr', type: 'i32[]' } },
            {
              kind: 'expr',
              expr: {
                kind: 'arr_op', op: 'push', type: 'u32',
                receiver: { kind: 'local', name: 'alias', type: 'i32[]' },
                args: [{ kind: 'int_lit', type: 'i32', intVal: '9' }],
              },
            },
            {
              kind: 'return',
              expr: {
                kind: 'elem_get', type: 'i32',
                receiver: { kind: 'local', name: 'sp', type: 'ReadSpan<i32>' },
                args: [{ kind: 'int_lit', type: 'i32', intVal: '0' }],
              },
            },
          ],
        },
      ],
    };
    const aliasRes = spawnSync(coreExe, ['--tsfg-unified-v1', '--emit=bytecode'], {
      input: JSON.stringify(aliasConflictHir), encoding: 'utf8', windowsHide: true,
    });
    assert.notEqual(aliasRes.status, 0, 'Borrow verifier must reject mutating a local alias while ReadSpan is live');
    assert.match(aliasRes.stderr, /r03-span-mut-conflict/);

    // 4. `--emit=abi` empty/missing type id robustness (name fallback + structured rejection when both empty)!
    const missingIdHir = {
      schemaVersion: 'tsfg.hir.v1',
      target: 'x86_64-pc-windows-msvc',
      abiHash: 'sha256:00',
      staticSchemaHash: 'sha256:00',
      modules: ['/src/abi_noid.ts'],
      initOrder: [],
      types: [
        { name: 'Vec2', kind: 'value', isAbi: true, fields: [{ name: 'x', type: 'f32', index: 0 }, { name: 'y', type: 'f32', index: 1 }] },
      ],
      globals: [],
      exports: {},
      functions: [],
    };
    const noIdRes = spawnSync(coreExe, ['--tsfg-unified-v1', '--emit=abi'], {
      input: JSON.stringify(missingIdHir), encoding: 'utf8', windowsHide: true,
    });
    assert.equal(noIdRes.status, 0, `expected --emit=abi to succeed with missing id/valid name: ${noIdRes.stderr}`);
    const noIdJson = JSON.parse(noIdRes.stdout);
    assert.equal(noIdJson.types.find((t) => t.name === 'Vec2').byteSize, 8);

    const emptyBothHir = structuredClone(missingIdHir);
    emptyBothHir.types = [{ id: '', name: '', kind: 'value', isAbi: true, fields: [{ name: 'x', type: 'i32', index: 0 }] }];
    const emptyBothRes = spawnSync(coreExe, ['--tsfg-unified-v1', '--emit=abi'], {
      input: JSON.stringify(emptyBothHir), encoding: 'utf8', windowsHide: true,
    });
    assert.notEqual(emptyBothRes.status, 0, 'empty id+name @abi type must return structured error');
    assert.match(emptyBothRes.stderr, /r04-abi-invalid-type/);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('M3 Production Drivers Have Zero Legacy JS Scraping or Legacy Lowering Dependencies', async () => {
  const r05Driver = await readFile(path.join(REPO_ROOT, 'compiler', 'ts-driver.mjs'), 'utf8');
  const aotDriverFacade = await readFile(path.join(REPO_ROOT, 'compiler', 'tsfg-aot-driver.mjs'), 'utf8');
  const aotDriverImpl = await readFile(path.join(REPO_ROOT, 'compiler', 'aot', 'driver.mjs'), 'utf8');
  const aotDriver = `${aotDriverFacade}\n${aotDriverImpl}`;
  assert.doesNotMatch(r05Driver, /import[^;]*ts-canonical-lower\.mjs/, 'r05-ts-driver must not import ts-canonical-lower.mjs');
  assert.doesNotMatch(aotDriver, /import[^;]*common-aot-llvm\.mjs/, 'tsfg-aot-driver must not import common-aot-llvm.mjs');
  assert.match(r05Driver, /--tsfg-hir-v1/);
  assert.match(r05Driver, /--tsfg-unified-v1/);
  assert.match(aotDriver, /--emit=obj|emit\('obj'/);
});

test('M3 R2 Regressions (H1-H7): tmeta Virtual Path & Globals, Compound elem_set, 18-Arg Calls, 3-Level Closures, Real Span Borrows & Block Release, arr.length Resize & Setters, Optional Chaining & s[i]', async () => {
  // H1: Virtual filePath preservation & tmeta.globals accuracy
  {
    const counterSrc = `
let count: i32 = 10;
let scale: f64 = 2.5;
export function inc(d: i32): i32 {
  count = count + d;
  return count;
}
`;
    const compiled = compileTsSourceToR05Bytecode(counterSrc, { filePath: '/src/counter.ts', bytecodeVersion: 3 });
    assert.equal(compiled.rootFile, '/src/counter.ts');
    assert.ok(compiled.tmeta.functions.some((f) => f.id === 'fn:/src/counter.ts:inc'), `expected /src/counter.ts fn id, got ${JSON.stringify(compiled.tmeta.functions)}`);
    assert.ok(Array.isArray(compiled.tmeta.globals) && compiled.tmeta.globals.length === 2, `expected 2 globals in tmeta, got ${JSON.stringify(compiled.tmeta.globals)}`);
    assert.deepEqual(
      compiled.tmeta.globals.map((g) => ({ name: g.name, slot: g.slot })),
      [{ name: 'count', slot: 0 }, { name: 'scale', slot: 1 }],
    );
  }

  // H2-H7 Positive Parity Suite (v3 VM === Real tsfg_runtime.lib AOT -O0 & -O2)
  const paritySrc = `
class Box {
  _v: i32 = 10;
  get val(): i32 { return this._v; }
  set val(x: i32) { this._v = x; }
  add(k: i32): i32 { return this._v + k; }
}

function sum18(
  a0: i32, a1: i32, a2: i32, a3: i32, a4: i32, a5: i32,
  a6: i32, a7: i32, a8: i32, a9: i32, a10: i32, a11: i32,
  a12: i32, a13: i32, a14: i32, a15: i32, a16: i32, a17: i32,
): i32 {
  return a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8 + a9 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17;
}

export function testCompoundElemSet(): i32 {
  const arr: i32[] = [10, 20];
  arr[0] += 5;
  {
    const sp: Span<i32> = mutSpan(arr, 0, 2);
    sp[0] += 7;
    sp[1] *= 3;
  }
  return arr[0] * 100 + arr[1]; // 22 * 100 + 60 = 2260
}

export function test18Args(): i32 {
  const direct: i32 = sum18(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18); // 171
  const fnRef = sum18;
  const indirect: i32 = fnRef(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18); // 171
  return direct * 1000 + indirect; // 171171
}

export function testNestedClosures3Level(): i32 {
  let outer: i32 = 100;
  // Middle closure has needsEnv=true AND captures=[]!
  const f1 = (): i32 => {
    let mid: i32 = 20;
    const f2 = (): i32 => {
      outer += 3;
      return outer + mid;
    };
    return f2();
  };
  // Middle closure has needsEnv=false AND captures=[]!
  const f1b = (): i32 => {
    const f2b = (): i32 => outer + 5;
    return f2b();
  };
  return f1() + f1b(); // (103 + 20) + (103 + 5) = 231
}

export function testLexicalSpanRelease(): i32 {
  const arr: i32[] = [10, 20, 30];
  let acc: i32 = 0;
  for (let i: i32 = 0; i < 2; i++) {
    const sp: ReadSpan<i32> = readSpan(arr, 0, 2);
    acc += sp[0] + sp[1]; // +30 each iter -> 60
  }
  arr.push(40); // MUST succeed because loop-body span was released on block exit!
  for (let i: i32 = 0; i < 3; i++) {
    const sp2: ReadSpan<i32> = readSpan(arr, 2, 2);
    acc += sp2[1]; // +40
    if (i === 0) break; // MUST release sp2 on break!
  }
  arr.push(50);
  try {
    const sp3: ReadSpan<i32> = readSpan(arr, 0, 1);
    acc += sp3[0]; // +10
    throw 1;
  } catch (e) {
    arr.push(60); // MUST succeed because try-body span was released on throw!
  }
  return acc + toI32(arr.length); // 60 + 40 + 10 + 6 = 116
}

export function testArrayResizeAndSetter(): i32 {
  const arr: i32[] = [10, 20, 30, 40];
  arr.length = 2;
  const b: Box = new Box();
  b.val = 42;
  return b.val + toI32(arr.length) * 100 + arr[0] + arr[1]; // 42 + 200 + 30 = 272
}

let optSideEffect: i32 = 0;
function bumpOpt(v: i32): i32 {
  optSideEffect += 1;
  return v;
}

function evalOptCase(
  a: i32[] | null,
  s: string | null,
  b: Box | null,
  fn: ((x: i32) => i32) | null,
): i32 {
  const n1: i32 = a?.[bumpOpt(1)] ?? 1;
  const n2: i32 = toI32(a?.length ?? 2);
  const n3: i32 = s?.length ?? 3;
  const n4: i32 = b?.add(bumpOpt(7)) ?? 4;
  const n5: i32 = b?.val ?? 5;
  const n6: i32 = fn?.(bumpOpt(8)) ?? 6;
  return n1 + n2 + n3 + n4 + n5 + n6;
}

export function testOptionalChainingAndStrIndex(): i32 {
  optSideEffect = 0;
  // Nullish paths MUST return undefined and MUST NOT evaluate arguments (optSideEffect stays 0)!
  const nullSum: i32 = evalOptCase(null, null, null, null); // 1+2+3+4+5+6 = 21, optSideEffect = 0
  const afterNullEffects: i32 = optSideEffect;

  // Non-null paths (optSideEffect increments 3 times: bumpOpt(1), bumpOpt(7), bumpOpt(8))
  const liveArr: i32[] = [11, 22, 33];
  const liveBox: Box = new Box();
  const liveFn: (x: i32) => i32 = (x: i32): i32 => x * 3;
  const liveSum: i32 = evalOptCase(liveArr, "abcd", liveBox, liveFn); // 22+3+4+17+10+24 = 80, optSideEffect = 3

  // String index s[2] -> "c" (charCode 99)
  const s: string = "abcd";
  const ch: string = s[2];
  const chOk: i32 = (ch === "c") ? ch.charCodeAt(0) : -1; // 99

  return nullSum + liveSum + chOk + afterNullEffects * 10000 + optSideEffect * 1000;
  // 21 + 80 + 99 + 0 + 3000 = 3200!
}

export function testActiveBorrowConflictTrap(): i32 {
  const arr: i32[] = [1, 2, 3];
  const sp: ReadSpan<i32> = readSpan(arr, 0, 2);
  const v: i32 = sp[0]; // last static use of sp; sp stays in lexical scope until function exit!
  arr.push(40);         // runtime borrow count is still 1 -> MUST trap TRAP_BORROW_CONFLICT (5) / r01-t-borrow-conflict!
  return v;
}

export function testArrayGrowTrap(): i32 {
  const arr: i32[] = [1, 2];
  arr.length = 10; // MUST trap TRAP_BOUNDS (4) / r01-t-bounds!
  return toI32(arr.length);
}

export function testStringIndexOobTrap(): i32 {
  const s: string = "abc";
  const ch: string = s[99]; // MUST trap TRAP_BOUNDS (4) / r01-t-bounds!
  return ch.length;
}

export function testSwitchContinueInLoop(): i32 {
  let sum: i32 = 0;
  for (let i: i32 = 0; i < 5; i++) {
    switch (i) {
      case 2:
        continue; // MUST continue the enclosing for-loop, NOT fall through or stall!
      default:
        sum += i;
        break;
    }
  }
  return sum; // 0 + 1 + 3 + 4 = 8!
}

export function testSwitchContinueWithSpan(): i32 {
  const arr: i32[] = [10, 20, 30];
  let sum: i32 = 0;
  for (let i: i32 = 0; i < 4; i++) {
    const sp: ReadSpan<i32> = readSpan(arr, 0, 2);
    switch (i) {
      case 2:
        continue; // MUST release sp AND continue loop!
      default:
        sum += sp[0] + i; // i=0: +10, i=1: +11, i=3: +13 => 34
        break;
    }
  }
  arr.push(99); // MUST succeed because every iteration released sp (including on continue)!
  return sum + toI32(arr.length) * 3; // 34 + 4*3 = 46!
}

export function testCompoundArrayLengthShrink(): i32 {
  const arr: i32[] = [10, 20, 30, 40];
  arr.length -= toU32(1);
  return toI32(arr.length); // 3
}

export function testCompoundArrayLengthGrowTrap(): i32 {
  const arr: i32[] = [10, 20];
  arr.length += toU32(1); // MUST trap TRAP_BOUNDS (4) / r01-t-bounds!
  return toI32(arr.length);
}

export function testLabeledBlockBreakWithSpan(): i32 {
  const arr: i32[] = [10, 20];
  let x: i32 = 0;
  blk: {
    const sp: ReadSpan<i32> = readSpan(arr, toU32(0), toU32(1));
    x = sp[0];
    if (x === 10) break blk; // MUST release sp AND exit blk cleanly!
    x = 99;
  }
  arr.push(30); // MUST succeed because break blk released sp!
  return x + toI32(arr.length); // 10 + 3 = 13!
}

export function testChainedLoopLabelsContinue(): i32 {
  let sum: i32 = 0;
  outer: inner: for (let i: i32 = 0; i < 4; i++) {
    switch (i) {
      case 1:
        continue outer; // MUST resolve chained outer label to the for loop!
      default:
        break;
    }
    sum += 100;
  }
  return sum; // i=0,2,3 -> 300!
}
`;

  const positiveCases = [
    ['testCompoundElemSet', 2260],
    ['test18Args', 171171],
    ['testNestedClosures3Level', 231],
    ['testLexicalSpanRelease', 116],
    ['testArrayResizeAndSetter', 272],
    ['testOptionalChainingAndStrIndex', 3200],
    ['testSwitchContinueInLoop', 8],
    ['testSwitchContinueWithSpan', 46],
    ['testCompoundArrayLengthShrink', 3],
    ['testLabeledBlockBreakWithSpan', 13],
    ['testChainedLoopLabelsContinue', 300],
  ];

  for (const [entry, expected] of positiveCases) {
    const vm = await runTsOnR05ZigVm(paritySrc, { entry, bytecodeVersion: 3 });
    assert.equal(vm.result.status, 'ok', `VM v3 ${entry} failed: ${JSON.stringify(vm.result)}`);
    assert.equal(vm.result.i32, expected, `VM v3 ${entry} mismatch`);

    for (const optLevel of [0, 2]) {
      const aot = await runTsOnWindowsAot(paritySrc, { entry, optLevel, runtimeAbi: 'tsfg_rt', emitPdb: false });
      assert.equal(aot.result.status, 'ok', `AOT -O${optLevel} ${entry} failed: ${JSON.stringify(aot.result)}`);
      assert.equal(aot.result.i32, expected, `AOT -O${optLevel} ${entry} mismatch vs expected ${expected}`);
    }
  }

  // Negative runtime trap parity (VM v3 === Real tsfg_runtime.lib AOT -O2)
  const trapCases = [
    ['testActiveBorrowConflictTrap', 'r01-t-borrow-conflict', 5],
    ['testArrayGrowTrap', 'r01-t-bounds', 4],
    ['testStringIndexOobTrap', 'r01-t-bounds', 4],
    ['testCompoundArrayLengthGrowTrap', 'r01-t-bounds', 4],
  ];
  for (const [entry, vmCode, aotTrap] of trapCases) {
    const vm = await runTsOnR05ZigVm(paritySrc, { entry, bytecodeVersion: 3 });
    assert.equal(vm.result.status, 'trap', `VM v3 ${entry} must trap: ${JSON.stringify(vm.result)}`);
    assert.equal(vm.result.code, vmCode, `VM v3 ${entry} trap code mismatch`);

    const aot = await runTsOnWindowsAot(paritySrc, { entry, optLevel: 2, runtimeAbi: 'tsfg_rt', emitPdb: false });
    assert.equal(aot.result.status, 'trap', `AOT ${entry} must trap: ${JSON.stringify(aot.result)}`);
    assert.equal(aot.result.trap, aotTrap, `AOT ${entry} trap code mismatch: ${JSON.stringify(aot.result)}`);
  }

  // Follow-up: BorrowVerifier rejects ReadSpan escape into tuple_lit / array push
  {
    const coreExe = resolveCoreIrExe();
    const tupleEscapeHir = {
      schemaVersion: 'tsfg.hir.v1',
      target: 'x86_64-pc-windows-msvc',
      abiHash: 'sha256:00',
      staticSchemaHash: 'sha256:00',
      modules: ['/src/tup_esc.ts'],
      initOrder: [],
      types: [],
      globals: [],
      exports: { esc: 'fn:esc' },
      functions: [
        {
          id: 'fn:esc',
          name: 'esc',
          kind: 'function',
          modulePath: '/src/tup_esc.ts',
          exported: true,
          params: [{ name: 'arr', type: 'i32[]' }],
          returnType: 'void',
          captures: [],
          needsEnv: false,
          ownEnvSlots: [],
          effects: [],
          directCalls: [],
          body: [
            {
              kind: 'var', name: 'sp', type: 'ReadSpan<i32>',
              expr: {
                kind: 'read_span', type: 'ReadSpan<i32>',
                receiver: { kind: 'local', name: 'arr', type: 'i32[]' },
                args: [{ kind: 'int_lit', type: 'i32', intVal: '0' }, { kind: 'int_lit', type: 'i32', intVal: '1' }],
              },
            },
            {
              kind: 'var', name: 't', type: 'tuple',
              expr: {
                kind: 'tuple_lit', type: 'tuple',
                args: [{ kind: 'local', name: 'sp', type: 'ReadSpan<i32>' }],
              },
            },
          ],
        },
      ],
    };
    const r = spawnSync(coreExe, ['--tsfg-unified-v1', '--emit=bytecode'], {
      input: JSON.stringify(tupleEscapeHir), encoding: 'utf8', windowsHide: true,
    });
    assert.notEqual(r.status, 0, 'BorrowVerifier must reject ReadSpan stored inside tuple_lit');
    assert.match(r.stderr, /r03-span-escape/);

    /** @type {any} */
    const objEscapeHir = structuredClone(tupleEscapeHir);
    objEscapeHir.functions[0].body[1] = {
      kind: 'var', name: 'o', type: 'obj',
      expr: {
        kind: 'obj_lit', type: 'obj',
        props: [{ key: 's', value: { kind: 'local', name: 'sp', type: 'ReadSpan<i32>' } }],
      },
    };
    const rObj = spawnSync(coreExe, ['--tsfg-unified-v1', '--emit=bytecode'], {
      input: JSON.stringify(objEscapeHir), encoding: 'utf8', windowsHide: true,
    });
    assert.notEqual(rObj.status, 0, 'BorrowVerifier must reject ReadSpan stored inside obj_lit');
    assert.match(rObj.stderr, /r03-span-escape/);
  }
});

test('M3 MLIR --emit=spirv Live Vulkan 1.3 Lavapipe GPU Execution of Real TypeScript @gpu_kernel (saxpy)', async () => {
  const loaderPath = 'E:\\tsfg-cache\\lavapipe\\vulkan-1.dll';
  const icdPath = 'E:\\tsfg-cache\\lavapipe\\lvp_icd.x86_64.json';
  const r11CliSrc = path.join(REPO_ROOT, 'runtime', 'gpu-cli.zig');
  if (!existsSync(loaderPath) || !existsSync(icdPath) || !existsSync(r11CliSrc)) {
    return;
  }

  const gpuCliDir = resolveTempDir('tsfg-r11-gpu-bin');
  await mkdir(gpuCliDir, { recursive: true });
  const gpuCliExe = path.join(gpuCliDir, 'tsfg-r11-gpu.exe');
  if (!existsSync(gpuCliExe)) {
    const build = spawnSync(
      resolveZigExe(),
      ['build-exe', '-O', 'ReleaseSafe', r11CliSrc, `-femit-bin=${gpuCliExe}`],
      {
        cwd: REPO_ROOT,
        encoding: 'utf8',
        windowsHide: true,
        env: resolveZigCacheEnv({ VK_ICD_FILENAMES: icdPath }),
      },
    );
    assert.equal(build.status, 0, `zig build-exe gpu-cli.zig failed:\n${build.stderr}`);
  }

  const workDir = path.join(resolveTempDir('m3-spirv-lavapipe'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const { hirJson } = compileTsFilesToHir([{ path: '/src/main.ts', content: KITCHEN_SINK_TS }], {
      rootFile: '/src/main.ts',
    });
    const spvPath = path.join(workDir, 'saxpy.spv');
    const outPath = path.join(workDir, 'saxpy_out.bin');
    runCoreIrUnified(hirJson, ['--emit=spirv', `--out=${spvPath}`]);

    const count = 128;
    const hostA = Array.from({ length: count }, (_, i) => Math.fround(i * 0.5 - 10.0));
    const hostB = Array.from({ length: count }, (_, i) => Math.fround((i % 7) - 3.0));
    const alpha = 2.0;

    const spec = {
      loaderPath,
      icdPath,
      memoryBudgetBytes: 4 * 1024 * 1024,
      spirvPath: spvPath,
      groups: [count / 64, 1, 1],
      bindings: [
        { binding: 0, addressSpace: 'storage_readonly', f32Data: hostA },
        { binding: 1, addressSpace: 'storage_readonly', f32Data: hostB },
        { binding: 2, addressSpace: 'storage_readwrite', byteSize: count * 4, outputPath: outPath },
        { binding: 3, addressSpace: 'uniform', f32Data: [alpha, 0.0, 0.0, 0.0] },
      ],
    };

    const run = spawnSync(gpuCliExe, ['--dispatch-spec-stdin'], {
      input: JSON.stringify(spec),
      encoding: 'utf8',
      windowsHide: true,
      env: resolveZigCacheEnv({ VK_ICD_FILENAMES: icdPath }),
    });
    assert.equal(run.status, 0, `Lavapipe dispatch of MLIR --emit=spirv saxpy failed:\n${run.stdout}\n${run.stderr}`);
    const rep = JSON.parse(run.stdout.trim());
    assert.equal(rep.status, 'ok');
    assert.match(rep.deviceName, /llvmpipe/i);
    assert.equal(rep.entryPoint, 'saxpy');
    assert.deepEqual(rep.workgroupSize, [64, 1, 1]);

    const rawOut = await readFile(outPath);
    const gpuOut = new Float32Array(rawOut.buffer, rawOut.byteOffset, count);
    for (let i = 0; i < count; i++) {
      const expected = Math.max(0.0, Math.fround(Math.fround(hostA[i] * alpha) + hostB[i]));
      assert.ok(Math.abs(gpuOut[i] - expected) <= 1e-4, `saxpy[${i}] mismatch: gpu=${gpuOut[i]} expected=${expected}`);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});
