// SPDX-License-Identifier: MIT
// Milestone 3 Comprehensive Verification Suite:
//   1. End-to-End 6-Mode Unified MLIR Pipeline (`tsfg-frontend.exe --tsfg-hir-v1` -> `tsfg-core-ir.exe --tsfg-unified-v1`):
//      - `--emit=bytecode` (`TSFGR05B` v3 binary header/SHA-256 + `.tmeta` sidecar)
//      - `--emit=mlir` (genuine `tsfg.*`, `func`, `arith`, `cf`, `llvm` dialects)
//      - `--emit=llvm-ir` (strict IEEE float, no FMA, `x86-64-v2`, `-avx`, Win64 `sret(%TsfgVal)`)
//      - `--emit=obj` (`-O0` & `-O2` COFF `.obj`, zero AVX/FMA instructions, LIVE native execution against frozen `tsfg_rt_*` C-ABI harness verifying `TsfgAotShadowFrame` push/pop, safepoints, and `tsfg_rt_call_hot`!)
//      - `--emit=abi` (LLVM `DataLayout` exact struct layouts for Win64 MSVC & Linux SysV + `r04-abi.mjs`/`r04-bindgen.mjs` integration)
//      - `--emit=spirv` (valid SPIR-V 1.3 binary words from MLIR `spirv` dialect)
//   2. Adversarial / Negative Verification:
//      - Reject span escape, structural array mutation during active span, `@gpu_kernel` forbidden effects,
//        non-ABI-safe `@abi` types, and `@system` conflicting Read/Write accesses.
//   3. Zero Legacy Lowering Verification on `r05-ts-driver.mjs` & `tsfg-aot-driver.mjs`.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  compileTsFilesToHir,
  runCoreIrUnified,
} from '../../compiler/r05-ts-driver.mjs';
import { queryTsSourceAbiLayouts } from '../../compiler/r04-abi.mjs';
import { generateBindingsFromTsSource } from '../../compiler/r04-bindgen.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveCoreIrExe,
  resolveLldLinkExe,
  resolveTempDir,
  resolveWindowsSdkPaths,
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

  const w8: i8 = toI8(extra + 125);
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

// Minimal compliant C implementation of the frozen `include/tsfg_runtime.h` C-ABI
// proving LIVE native execution of the default `--runtime-abi=tsfg_rt` COFF `.obj`!
const FROZEN_TSFG_RT_HARNESS_C = `
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct TsfgVal {
  uint16_t tag;
  uint16_t flags;
  uint32_t aux;
  uint64_t payload;
} TsfgVal;

typedef struct TsfgAotShadowFrame {
  uint64_t code_id;
  uint32_t pc_offset;
  uint32_t reserved;
  uint8_t *frame_mem;
  size_t   frame_len;
  struct TsfgAotShadowFrame *prev;
} TsfgAotShadowFrame;

typedef int32_t (*TsfgHotNativeFn)(void *eng, void *env_obj, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);

typedef struct MockObj {
  uint64_t type_id;
  uint32_t scalar_count;
  uint32_t ref_count;
  uint64_t *scalars;
  void **refs;
} MockObj;

typedef struct MockArr {
  uint32_t len;
  uint32_t cap;
  TsfgVal *items;
} MockArr;

typedef struct MockStr {
  uint32_t len;
  uint16_t *units;
} MockStr;

typedef struct MockEngine {
  uint64_t fuel;
  int32_t trap;
  int32_t has_exc;
  TsfgVal exc_val;
  TsfgAotShadowFrame *top_frame;
  uint32_t push_count;
  uint32_t pop_count;
  uint32_t safepoint_count;
  uint32_t hot_call_count;
  uint32_t fuel_step_count;
  TsfgVal globals[64];
  TsfgHotNativeFn hot_table[64];
  uint32_t hot_table_len;
} MockEngine;

int32_t tsfg_rt_fuel_step(void *e, uint32_t cost) {
  MockEngine *m = (MockEngine *)e;
  m->fuel_step_count++;
  if (m->fuel < cost) { m->trap = 1; return 1; }
  m->fuel -= cost;
  return 0;
}
void tsfg_rt_set_trap(void *e, int32_t code) { ((MockEngine *)e)->trap = code; }
int32_t tsfg_rt_get_trap(void *e) { return ((MockEngine *)e)->trap; }
void tsfg_rt_throw(void *e, TsfgVal payload) {
  MockEngine *m = (MockEngine *)e;
  m->has_exc = 1;
  m->exc_val = payload;
}
int32_t tsfg_rt_has_exc(void *e) { return ((MockEngine *)e)->has_exc; }
TsfgVal tsfg_rt_take_exc(void *e) {
  MockEngine *m = (MockEngine *)e;
  m->has_exc = 0;
  TsfgVal v = m->exc_val;
  memset(&m->exc_val, 0, sizeof(v));
  return v;
}
void tsfg_rt_push_shadow_frame(void *e, TsfgAotShadowFrame *f) {
  MockEngine *m = (MockEngine *)e;
  f->prev = m->top_frame;
  m->top_frame = f;
  m->push_count++;
}
void tsfg_rt_pop_shadow_frame(void *e, TsfgAotShadowFrame *f) {
  MockEngine *m = (MockEngine *)e;
  if (m->top_frame == f) m->top_frame = f->prev;
  m->pop_count++;
}
void tsfg_rt_gc_safepoint(void *e) {
  ((MockEngine *)e)->safepoint_count++;
}
void *tsfg_rt_alloc_obj(void *e, uint64_t type_id, uint32_t scalars, uint32_t refs) {
  (void)e;
  MockObj *o = (MockObj *)calloc(1, sizeof(MockObj));
  o->type_id = type_id;
  o->scalar_count = scalars ? scalars : 1;
  o->ref_count = refs ? refs : 1;
  o->scalars = (uint64_t *)calloc(o->scalar_count, sizeof(uint64_t));
  o->refs = (void **)calloc(o->ref_count, sizeof(void *));
  return o;
}
uint64_t tsfg_rt_obj_get_scalar(void *obj, uint32_t idx) {
  MockObj *o = (MockObj *)obj;
  return (o && idx < o->scalar_count) ? o->scalars[idx] : 0;
}
void tsfg_rt_obj_set_scalar(void *obj, uint32_t idx, uint64_t val) {
  MockObj *o = (MockObj *)obj;
  if (o && idx < o->scalar_count) o->scalars[idx] = val;
}
void *tsfg_rt_obj_get_ref(void *obj, uint32_t idx) {
  MockObj *o = (MockObj *)obj;
  return (o && idx < o->ref_count) ? o->refs[idx] : NULL;
}
void tsfg_rt_obj_set_ref(void *e, void *obj, uint32_t idx, void *child) {
  (void)e;
  MockObj *o = (MockObj *)obj;
  if (o && idx < o->ref_count) o->refs[idx] = child;
}
void *tsfg_rt_alloc_array(void *e, uint32_t initial_len) {
  (void)e;
  MockArr *a = (MockArr *)calloc(1, sizeof(MockArr));
  a->cap = initial_len > 8 ? initial_len : 8;
  a->len = initial_len;
  a->items = (TsfgVal *)calloc(a->cap, sizeof(TsfgVal));
  return a;
}
uint32_t tsfg_rt_array_len(void *arr) { return arr ? ((MockArr *)arr)->len : 0; }
TsfgVal tsfg_rt_array_get(void *e, void *arr, uint32_t idx) {
  MockArr *a = (MockArr *)arr;
  TsfgVal z = {0, 0, 0, 0};
  if (!a || idx >= a->len) { tsfg_rt_set_trap(e, 5); return z; }
  return a->items[idx];
}
void tsfg_rt_array_set(void *e, void *arr, uint32_t idx, TsfgVal val) {
  MockArr *a = (MockArr *)arr;
  if (!a || idx >= a->len) { tsfg_rt_set_trap(e, 5); return; }
  a->items[idx] = val;
}
uint32_t tsfg_rt_array_push(void *e, void *arr, TsfgVal val) {
  (void)e;
  MockArr *a = (MockArr *)arr;
  if (a->len >= a->cap) {
    a->cap *= 2;
    a->items = (TsfgVal *)realloc(a->items, a->cap * sizeof(TsfgVal));
  }
  a->items[a->len++] = val;
  return a->len;
}
void *tsfg_rt_alloc_string_u16(void *e, const uint16_t *units, uint32_t len) {
  (void)e;
  MockStr *s = (MockStr *)calloc(1, sizeof(MockStr));
  s->len = len;
  s->units = (uint16_t *)calloc(len ? len : 1, sizeof(uint16_t));
  if (units && len) memcpy(s->units, units, len * sizeof(uint16_t));
  return s;
}
uint32_t tsfg_rt_string_len(void *str) { return str ? ((MockStr *)str)->len : 0; }
uint32_t tsfg_rt_string_char_code_at(void *e, void *str, uint32_t idx) {
  MockStr *s = (MockStr *)str;
  if (!s || idx >= s->len) { tsfg_rt_set_trap(e, 5); return 0; }
  return s->units[idx];
}
void *tsfg_rt_string_concat(void *e, void *a, void *b) {
  MockStr *sa = (MockStr *)a;
  MockStr *sb = (MockStr *)b;
  uint32_t la = sa ? sa->len : 0;
  uint32_t lb = sb ? sb->len : 0;
  uint16_t *buf = (uint16_t *)calloc(la + lb + 1, sizeof(uint16_t));
  if (la) memcpy(buf, sa->units, la * sizeof(uint16_t));
  if (lb) memcpy(buf + la, sb->units, lb * sizeof(uint16_t));
  void *res = tsfg_rt_alloc_string_u16(e, buf, la + lb);
  free(buf);
  return res;
}
void *tsfg_rt_string_slice(void *e, void *s, int32_t start, int32_t end) {
  MockStr *ms = (MockStr *)s;
  int32_t len = ms ? (int32_t)ms->len : 0;
  if (start < 0) start = 0;
  if (end > len) end = len;
  if (end < start) end = start;
  return tsfg_rt_alloc_string_u16(e, ms->units + start, (uint32_t)(end - start));
}
void *tsfg_rt_alloc_closure(void *e, uint32_t fn_id, void *env_obj) {
  void *o = tsfg_rt_alloc_obj(e, 9997, 1, 1);
  tsfg_rt_obj_set_scalar(o, 0, (uint64_t)fn_id);
  tsfg_rt_obj_set_ref(e, o, 0, env_obj);
  return o;
}
TsfgVal tsfg_rt_global_get(void *e, uint32_t slot) { return ((MockEngine *)e)->globals[slot & 63]; }
void tsfg_rt_global_set(void *e, uint32_t slot, TsfgVal val) { ((MockEngine *)e)->globals[slot & 63] = val; }
int32_t tsfg_rt_div_i32(void *e, int32_t a, int32_t b) {
  if (b == 0) { tsfg_rt_set_trap(e, 3); return 0; }
  if (a == (-2147483647 - 1) && b == -1) return a;
  return a / b;
}
int32_t tsfg_rt_rem_i32(void *e, int32_t a, int32_t b) {
  if (b == 0) { tsfg_rt_set_trap(e, 3); return 0; }
  if (a == (-2147483647 - 1) && b == -1) return 0;
  return a % b;
}
int64_t tsfg_rt_div_i64(void *e, int64_t a, int64_t b) {
  if (b == 0) { tsfg_rt_set_trap(e, 3); return 0; }
  if (a == (-9223372036854775807LL - 1) && b == -1) return a;
  return a / b;
}
int64_t tsfg_rt_rem_i64(void *e, int64_t a, int64_t b) {
  if (b == 0) { tsfg_rt_set_trap(e, 3); return 0; }
  if (a == (-9223372036854775807LL - 1) && b == -1) return 0;
  return a % b;
}
int32_t tsfg_rt_shift_check(void *e, int32_t amt, uint32_t width) {
  if (amt < 0 || (uint32_t)amt >= width) { tsfg_rt_set_trap(e, 4); return 1; }
  return 0;
}
int32_t tsfg_rt_call_hot(void *e, uint32_t fn_id, void *env_obj, const TsfgVal *args, uint32_t argc, TsfgVal *out_val) {
  MockEngine *m = (MockEngine *)e;
  m->hot_call_count++;
  if (fn_id >= m->hot_table_len || !m->hot_table[fn_id]) { tsfg_rt_set_trap(e, 13); return 13; }
  return m->hot_table[fn_id](e, env_obj, args, argc, out_val);
}
`;

test('M3 Unified MLIR Pipeline (--tsfg-unified-v1): Bytecode v3, MLIR, LLVM IR, Native Win64 tsfg_rt COFF .obj Execution, LLVM DataLayout ABI, and SPIR-V 1.3', async () => {
  const workDir = path.join(resolveTempDir('m3-unified-e2e'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const { hir, hirJson } = compileTsFilesToHir([{ path: '/src/main.ts', content: KITCHEN_SINK_TS }], {
      rootFile: '/src/main.ts',
    });
    assert.ok(hir.functions.length >= 10, 'expected compiled HIR functions');

    // 1. `--emit=bytecode`: Canonical TSFGR05B v3 + .tmeta sidecar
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

    // 2. `--emit=mlir`: Genuine MLIR with `tsfg.*` domain ops + `func`/`arith`/`cf`/`llvm`
    const mlirPath = path.join(workDir, 'out.mlir');
    runCoreIrUnified(hirJson, ['--emit=mlir', '--opt=O2', `--out=${mlirPath}`]);
    const mlirText = await readFile(mlirPath, 'utf8');
    assert.match(mlirText, /func\.func @tsfg_hot_testAll/);
    assert.match(mlirText, /"tsfg\.fuel"/);
    assert.match(mlirText, /"tsfg\.safepoint"/);
    assert.match(mlirText, /"tsfg\.call_hot"/);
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

    // 4. `--emit=obj` (`-O0` & `-O2`) + Disassembly AVX/FMA Audit + LIVE Windows x64 Execution against frozen `tsfg_rt_*` C-ABI!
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

    // Discover every internal `tsfg_fn_*` symbol in `out_o2.obj` so our frozen C-ABI harness registers the exact FunctionCell hot table!
    const llvmNm = path.join(llvmBinDir, 'llvm-nm.exe');
    const nmOut = spawnSync(llvmNm, [objO2Path], { windowsHide: true, encoding: 'utf8' });
    assert.equal(nmOut.status, 0, nmOut.stderr);
    const fnByIdx = new Map();
    for (const line of nmOut.stdout.split(/\r?\n/)) {
      const m = line.match(/\bT\s+(tsfg_fn_(\d+)_[A-Za-z0-9_]+)/);
      if (m) fnByIdx.set(Number(m[2]), m[1]);
    }
    const maxIdx = Math.max(...fnByIdx.keys());
    const externDecls = [];
    const tableInits = [];
    for (const [idx, sym] of fnByIdx.entries()) {
      externDecls.push(`extern int32_t ${sym}(void*, void*, const TsfgVal*, uint32_t, TsfgVal*);`);
      tableInits.push(`  eng.hot_table[${idx}] = ${sym};`);
    }

    const harnessC = `${FROZEN_TSFG_RT_HARNESS_C}
extern int32_t tsfg_aot_bootstrap(void *eng);
extern int32_t tsfg_hot_testAll(void *eng, void *env_obj, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);
${externDecls.join('\n')}

int main(void) {
  MockEngine eng;
  memset(&eng, 0, sizeof(eng));
  eng.fuel = 100000;
  eng.hot_table_len = ${maxIdx + 1};
${tableInits.join('\n')}
  int32_t boot_rc = tsfg_aot_bootstrap(&eng);
  TsfgVal arg0 = { 3, 0, 0, 10 }; // extra = 10 -> w8 = toI8(135) = -121!
  TsfgVal out = { 0, 0, 0, 0 };
  int32_t rc = tsfg_hot_testAll(&eng, NULL, &arg0, 1, &out);
  printf("{\\"bootRc\\":%d,\\"rc\\":%d,\\"tag\\":%u,\\"i32\\":%d,\\"push\\":%u,\\"pop\\":%u,\\"topNull\\":%d,\\"safepoints\\":%u,\\"hotCalls\\":%u,\\"fuelSteps\\":%u}\\n",
    boot_rc, rc, (unsigned)out.tag, (int32_t)(uint32_t)out.payload,
    eng.push_count, eng.pop_count, eng.top_frame == NULL ? 1 : 0,
    eng.safepoint_count, eng.hot_call_count, eng.fuel_step_count);
  return 0;
}
`;
    const harnessCPath = path.join(workDir, 'rt_harness.c');
    const harnessObjPath = path.join(workDir, 'rt_harness.obj');
    const harnessExePath = path.join(workDir, 'rt_harness.exe');
    await writeFile(harnessCPath, harnessC, 'utf8');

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
        harnessObjPath, objO2Path,
        ...(winSdk.builtinsLib ? [winSdk.builtinsLib] : []),
        'libcmt.lib', 'libvcruntime.lib', 'libucrt.lib', 'kernel32.lib',
      ],
      { windowsHide: true, encoding: 'utf8' },
    );
    assert.equal(ld.status, 0, `lld-link rt_harness failed:\n${ld.stderr}`);

    const exec = spawnSync(harnessExePath, [], { windowsHide: true, encoding: 'utf8' });
    assert.equal(exec.status, 0, `rt_harness execution failed:\n${exec.stderr}`);
    const runData = JSON.parse(exec.stdout.trim());
    // Oracle: v.x(3) + copy.x(50) + s2(70) + spSum(300) + arr[0](15) + strBonus(30) + caught(43) + w8(-121) + u8v(255) + fpBonus(5) = 650!
    assert.equal(runData.bootRc, 0);
    assert.equal(runData.rc, 0);
    assert.equal(runData.tag, 3);
    assert.equal(runData.i32, 650, `tsfg_rt native COFF .obj result mismatch: ${JSON.stringify(runData)}`);
    assert.ok(runData.push > 0 && runData.push === runData.pop, 'TsfgAotShadowFrame push/pop must balance');
    assert.equal(runData.topNull, 1, 'shadow frame stack must be empty after return');
    assert.ok(runData.safepoints > 0, 'must hit tsfg_rt_gc_safepoint');
    assert.ok(runData.hotCalls > 0, 'must dispatch through tsfg_rt_call_hot');
    assert.ok(runData.fuelSteps > 0, 'must step deterministic fuel');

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

    // Verify `r04-abi.mjs` & `r04-bindgen.mjs` single-source-of-truth TypeScript `@abi` integration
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

test('M3 Production Drivers Have Zero Legacy JS Scraping or Legacy Lowering Dependencies', async () => {
  const r05Driver = await readFile(path.join(REPO_ROOT, 'compiler', 'r05-ts-driver.mjs'), 'utf8');
  const aotDriver = await readFile(path.join(REPO_ROOT, 'compiler', 'tsfg-aot-driver.mjs'), 'utf8');
  assert.doesNotMatch(r05Driver, /import[^;]*ts-canonical-lower\.mjs/, 'r05-ts-driver must not import ts-canonical-lower.mjs');
  assert.doesNotMatch(aotDriver, /import[^;]*common-aot-llvm\.mjs/, 'tsfg-aot-driver must not import common-aot-llvm.mjs');
  assert.match(r05Driver, /--tsfg-hir-v1/);
  assert.match(r05Driver, /--tsfg-unified-v1/);
  assert.match(aotDriver, /--emit=obj/);
});
