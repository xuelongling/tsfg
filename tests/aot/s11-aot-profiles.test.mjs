// SPDX-License-Identifier: MIT
// Phase 6 S11 Test & Benchmark Suite:
//   1. Three-Tier AOT Profiles (`dev-hotreload`, `release-patchable`, `release-lto`) LLVM IR
//      and metadata audit (post-`SROA`/`Mem2Reg` LLVM module inlining, `noinline` dev hooks,
//      64B cache-aligned `PatchRedirectTable`, `release-lto` internalization + dead-fn DCE,
//      and strict IEEE-754 zero-FMA / zero-fast-math invariants).
//   2. Live C-ABI `PatchRedirectTable` shared-library test (`TsfgPatchRedirectEntry` 32B ABI,
//      64B alignment, atomic slot redirection via `tsfg_patch_redirect_set`, OOB rejection,
//      `tsfg_patch_redirect_reset_all` rollback, and zero redirect symbols in `release-lto`).
//   3. Workspace `tsfg.project.json` `"aotProfile"` parsing, invalid rejection, and distinct
//      `.tsfg-cache/` build-key separation across all three profiles.
//   4. Native executable bit-exact parity + steady-state interleaved benchmark proving
//      post-`SROA` helper inlining speedup over `dev-hotreload` and `release-patchable` vs
//      `release-lto` steady-state overhead <= 1.5%.
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { REPO_ROOT, resolveRuntimeLib, resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const SHARED_MODE = IS_WIN ? 'dll' : 'so';
const SHARED_EXT = IS_WIN ? 'dll' : 'so';
const HOT_MODE = IS_WIN ? 'hot-dll' : 'hot-so';
const TARGET_TRIPLE = IS_WIN ? 'x86_64-pc-windows-msvc' : 'x86_64-unknown-linux-gnu';
const CORE_IR_LIB_NAME = IS_WIN ? 'tsfg_core_ir.dll' : 'libtsfg_core_ir.so';

function resolveBinDir() {
  const candidates = [
    process.env.TSFG_TEST_BIN_DIR,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin') : null,
    process.env.TSFG_LINUX_BUILD_DIR,
    process.env.TSFG_BUILD_ROOT ? path.join(process.env.TSFG_BUILD_ROOT, IS_WIN ? 'runtime' : 'linux-x64') : null,
    path.join(os.homedir(), '.local', 'tsfg-build', 'linux-x64'),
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
  assert.ok(
    binDir,
    'tsfgc binary not found; set TSFG_TEST_BIN_DIR, TSFG_SDK_ROOT, or TSFG_LINUX_BUILD_DIR',
  );
  const tsfgc = path.join(binDir, `tsfgc${EXE_EXT}`);
  const env = { ...process.env };
  const frontend = path.join(binDir, `tsfg-frontend${EXE_EXT}`);
  if (!env.TSFG_FRONTEND_EXE && existsSync(frontend)) env.TSFG_FRONTEND_EXE = frontend;
  const coreLib = path.join(binDir, CORE_IR_LIB_NAME);
  if (!env.TSFG_CORE_IR_LIB && !env.TSFG_CORE_IR_DLL && existsSync(coreLib)) {
    env.TSFG_CORE_IR_LIB = coreLib;
  }
  const coreExe = path.join(binDir, `tsfg-core-ir${EXE_EXT}`);
  if (!env.TSFG_CORE_IR_EXE && existsSync(coreExe)) env.TSFG_CORE_IR_EXE = coreExe;
  const rtLibCandidate = path.join(binDir, IS_WIN ? 'tsfg_runtime.lib' : 'libtsfg_runtime.a');
  if (!env.TSFG_RUNTIME_LIB && existsSync(rtLibCandidate)) {
    env.TSFG_RUNTIME_LIB = rtLibCandidate;
  }
  return {
    binDir,
    tsfgc,
    frontendExe: env.TSFG_FRONTEND_EXE || frontend,
    coreIrExe: env.TSFG_CORE_IR_EXE || coreExe,
    env,
  };
}

function runCmd(bin, args, env, opts = {}) {
  return spawnSync(bin, args, {
    cwd: opts.cwd,
    env,
    input: opts.input,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 64 * 1024 * 1024,
  });
}

function parseLastJsonLine(stdout, label) {
  const lines = String(stdout ?? '')
    .split(/\r?\n/)
    .map(s => s.trim())
    .filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    if (lines[i].startsWith('{') && lines[i].endsWith('}')) {
      return JSON.parse(lines[i]);
    }
  }
  throw new Error(`${label}: no JSON line found in stdout:\n${stdout}`);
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

function hasLlvmFunctionDef(llText, fnSym) {
  const needle = `@${fnSym}(`;
  let pos = 0;
  while ((pos = llText.indexOf('define ', pos)) !== -1) {
    const lineEnd = llText.indexOf('\n', pos);
    if (llText.slice(pos, lineEnd).includes(needle)) return true;
    pos = lineEnd + 1;
  }
  return false;
}

function median(values) {
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 === 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid];
}

const HELPER_WORKLOAD_TS = [
  '@component',
  'class Pos { x: f32 = 0.0; y: f32 = 0.0; }',
  '@component',
  'class Vel { vx: f32 = 0.0; vy: f32 = 0.0; }',
  '',
  'function clampF32(v: f32, lo: f32, hi: f32): f32 {',
  '  if (v < lo) return lo;',
  '  if (v > hi) return hi;',
  '  return v;',
  '}',
  '',
  'function stepParticle(x: f32, v: f32, dt: f32): f32 {',
  '  const next: f32 = x + v * dt;',
  '  return clampF32(next, -1000.0, 1000.0);',
  '}',
  '',
  '@system',
  'export function integrate(q: Query<[Write<Pos>, Read<Vel>]>, dt: f32): void {',
  '  for (const [p, v] of q) {',
  '    p.x = p.x + v.vx * dt;',
  '    p.y = p.y + v.vy * dt;',
  '  }',
  '}',
  '',
  'export function scaleStep(x: f32, k: f32): f32 {',
  '  return clampF32(x * k + 1.5, -500.0, 500.0);',
  '}',
  '',
  'export function runSim(n: i32, dt: f32): f32 {',
  '  let acc: f32 = 0.25;',
  '  let vel: f32 = 1.125;',
  '  for (let i: i32 = 0; i < n; i++) {',
  '    vel = clampF32(vel + 0.001, -50.0, 50.0);',
  '    acc = stepParticle(acc, vel, dt);',
  '  }',
  '  return acc;',
  '}',
  '',
].join('\n');

test('S11.1 Three-Tier AOT Profiles LLVM IR & Metadata Audit (dev-hotreload vs release-patchable vs release-lto)', async () => {
  const { frontendExe, coreIrExe, env } = resolveToolEnv();
  assert.ok(existsSync(frontendExe), `tsfg-frontend missing at ${frontendExe}`);
  assert.ok(existsSync(coreIrExe), `tsfg-core-ir missing at ${coreIrExe}`);

  const dir = path.join(resolveTempDir('tsfg-s11-ir'), `run-${process.pid}-${Date.now()}`);
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });

  try {
    const srcPath = path.join(dir, 'workload.ts');
    await writeFile(srcPath, HELPER_WORKLOAD_TS, 'utf8');

    const feReq = JSON.stringify({
      rootFile: '/src/workload.ts',
      files: [{ path: '/src/workload.ts', content: HELPER_WORKLOAD_TS }],
      target: IS_WIN ? 'windows-x86_64-msvc' : 'linux-x86_64-gnu',
    });
    const feRes = runCmd(frontendExe, ['--tsfg-hir-v1'], env, { input: feReq });
    assert.equal(feRes.status, 0, `tsfg-frontend --tsfg-hir-v1 failed:\n${feRes.stderr}\n${feRes.stdout}`);
    const feParsed = JSON.parse(feRes.stdout.trim());
    assert.equal(feParsed.status, 'ok', `tsfg-frontend rejected workload: ${feRes.stdout}`);
    const hirJson = feRes.stdout;

    const emitForProfile = async (profile) => {
      const llPath = path.join(dir, `${profile}.ll`);
      const metaPath = path.join(dir, `${profile}.meta.json`);
      const res = runCmd(
        coreIrExe,
        [
          '--tsfg-unified-v1',
          '--emit=llvm-ir',
          `--profile=${profile}`,
          `--target=${TARGET_TRIPLE}`,
          '--runtime-abi=tsfg_rt',
          `--out=${llPath}`,
          `--out-meta=${metaPath}`,
        ],
        env,
        { input: hirJson },
      );
      assert.equal(res.status, 0, `tsfg-core-ir --profile=${profile} failed:\n${res.stderr}`);
      const ll = await readFile(llPath, 'utf8');
      const meta = JSON.parse(await readFile(metaPath, 'utf8'));
      return { ll, meta };
    };

    const dev = await emitForProfile('dev-hotreload');
    const patchable = await emitForProfile('release-patchable');
    const lto = await emitForProfile('release-lto');

    // Strict IEEE-754 clean across ALL 3 profiles (zero FMA, zero fast-math)
    for (const [label, cur] of [['dev-hotreload', dev], ['release-patchable', patchable], ['release-lto', lto]]) {
      assert.equal(cur.meta.e3OptReport?.strictFpClean, true, `${label}: strictFpClean must be true`);
      assert.doesNotMatch(cur.ll, /llvm\.fmuladd|llvm\.fma\./, `${label}: FMA forbidden`);
      assert.doesNotMatch(
        cur.ll,
        /\b(?:fadd|fsub|fmul|fdiv|fneg)\s+(?:fast|reassoc|nnan|ninf|nsz|arcp|contract|afn)\b/,
        `${label}: fast-math flags forbidden`,
      );
      assert.match(cur.ll, /"fp-contract"="off"/, `${label}: fp-contract=off required`);
      assert.match(cur.ll, /@tsfg_aot_profile_id\(/, `${label}: tsfg_aot_profile_id must be emitted`);
    }

    // 1. dev-hotreload: hot calls preserved, noinline hooks, zero PatchRedirectTable, zero post-SROA inlining
    assert.equal(dev.meta.aotProfile, 'dev-hotreload');
    assert.equal(dev.meta.aotProfileId, 0);
    assert.equal(dev.meta.patchRedirectTable?.enabled, false);
    assert.equal(dev.meta.e3OptReport?.postSroaInlinedCalls, 0);
    assert.match(dev.ll, /@tsfg_rt_call_hot/, 'dev-hotreload must route calls via tsfg_rt_call_hot');
    assert.doesNotMatch(dev.ll, /@tsfg_patch_redirect_table\b/, 'dev-hotreload must not emit PatchRedirectTable');

    // 2. release-patchable: 64B cache-aligned PatchRedirectTable + post-SROA inlining of internal helpers
    assert.equal(patchable.meta.aotProfile, 'release-patchable');
    assert.equal(patchable.meta.aotProfileId, 1);
    assert.equal(patchable.meta.patchRedirectTable?.enabled, true);
    assert.equal(patchable.meta.patchRedirectTable?.alignment, 64);
    assert.ok(patchable.meta.patchRedirectTable.len >= 3, 'PatchRedirectTable must cover integrate, scaleStep, runSim');
    const entryNames = patchable.meta.patchRedirectTable.entries.map(e => e.fnName);
    assert.ok(entryNames.includes('runSim'), 'PatchRedirectTable must include runSim');
    assert.ok(entryNames.includes('scaleStep'), 'PatchRedirectTable must include scaleStep');
    assert.ok(entryNames.includes('integrate'), 'PatchRedirectTable must include @system integrate');
    for (const ent of patchable.meta.patchRedirectTable.entries) {
      assert.match(ent.sigHashHex, /^[0-9a-f]{16}$/, `sigHashHex must be 16 hex chars for ${ent.fnName}`);
    }
    assert.ok(
      patchable.meta.e3OptReport.postSroaInlinedCalls >= 2,
      `release-patchable must inline internal helpers after SROA, got ${patchable.meta.e3OptReport.postSroaInlinedCalls}`,
    );
    assert.match(patchable.ll, /@tsfg_patch_redirect_table =.*align 64/, 'PatchRedirectTable must be 64B aligned');
    assert.match(patchable.ll, /@tsfg_patch_redirect_descriptors =.*align 64/, 'PatchRedirectDescriptors must be 64B aligned');
    assert.match(patchable.ll, /@tsfg_patch_redirect_table_ptr\(/);
    assert.match(patchable.ll, /@tsfg_patch_redirect_table_len\(/);
    assert.match(patchable.ll, /@tsfg_patch_redirect_descriptors_ptr\(/);
    assert.match(patchable.ll, /@tsfg_patch_redirect_set\(/);
    assert.match(patchable.ll, /@tsfg_patch_redirect_reset_all\(/);

    // Exported boundary stub `tsfg_hot_runSim` must load from `@tsfg_patch_redirect_table` and tail-call!
    const irStubRunSim = extractLlvmFunctionBody(patchable.ll, 'tsfg_hot_runSim');
    assert.match(irStubRunSim, /@tsfg_patch_redirect_table/);
    assert.match(irStubRunSim, /tail call i32 %/);

    // Inside `runSim` body, internal helpers must be inlined (ZERO `call i32 @tsfg_hot_fn_` or `@tsfg_rt_call_hot`!)
    const runSimSym = patchable.meta.exports.runSim.sym;
    const irRunSimPatchable = extractLlvmFunctionBody(patchable.ll, runSimSym);
    assert.doesNotMatch(irRunSimPatchable, /@tsfg_rt_call_hot/, 'release-patchable runSim must not call tsfg_rt_call_hot');
    assert.doesNotMatch(irRunSimPatchable, /call i32 @tsfg_hot_fn_\d+/, 'release-patchable runSim must inline internal helpers');

    // 3. release-lto: ZERO PatchRedirectTable, internalized + inlined + dead internal helpers eliminated
    assert.equal(lto.meta.aotProfile, 'release-lto');
    assert.equal(lto.meta.aotProfileId, 2);
    assert.equal(lto.meta.patchRedirectTable?.enabled, false);
    assert.equal(lto.meta.patchRedirectTable?.len, 0);
    assert.doesNotMatch(lto.ll, /@tsfg_patch_redirect_table/, 'release-lto must NOT emit PatchRedirectTable');
    assert.doesNotMatch(lto.ll, /@tsfg_patch_redirect_set/, 'release-lto must NOT emit PatchRedirectTable mutator');
    assert.ok(lto.meta.e3OptReport.postSroaInlinedCalls >= 2, 'release-lto must inline helpers');
    assert.ok(lto.meta.e3OptReport.internalizedFns >= 2, 'release-lto must internalize non-exported helpers');
    assert.ok(lto.meta.e3OptReport.eliminatedDeadFns >= 2, 'release-lto must eliminate dead internal helpers');

    const irRunSimLto = extractLlvmFunctionBody(lto.ll, lto.meta.exports.runSim.sym);
    assert.doesNotMatch(irRunSimLto, /call i32 @tsfg_hot_fn_\d+/, 'release-lto runSim must inline all internal helpers');

    // Confirm dead internal helpers are physically gone from release-lto IR
    const exportedSyms = new Set(Object.values(lto.meta.exports).map(e => e.sym));
    let remainingInternalHelperDefs = 0;
    for (let idx = 0; idx < lto.meta.totalFunctionCount; idx++) {
      const sym = `tsfg_hot_fn_${idx}`;
      if (!exportedSyms.has(sym) && hasLlvmFunctionDef(lto.ll, sym)) {
        // initOrder functions may remain external
        if (!(lto.meta.initFnSyms || []).includes(sym)) remainingInternalHelperDefs++;
      }
    }
    assert.equal(remainingInternalHelperDefs, 0, 'release-lto must eliminate all dead non-exported helper definitions');
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test('S11.2 Live C-ABI PatchRedirectTable Symbol, 64B Alignment, Slot Redirect & Rollback (release-patchable vs release-lto)', async t => {
  if (IS_WIN) {
    t.skip('POSIX dlopen/dlsym C host harness runs on Linux x64');
    return;
  }
  const { tsfgc, env } = resolveToolEnv();
  const dir = path.join(resolveTempDir('tsfg-s11-cabi'), `run-${process.pid}-${Date.now()}`);
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });

  try {
    const srcPath = path.join(dir, 'patchable_lib.ts');
    await writeFile(srcPath, HELPER_WORKLOAD_TS, 'utf8');

    const patchSo = path.join(dir, `libpatchable.${SHARED_EXT}`);
    const ltoSo = path.join(dir, `liblto.${SHARED_EXT}`);

    const bPatch = runCmd(
      tsfgc,
      ['aot', srcPath, '--mode', SHARED_MODE, '--profile', 'release-patchable', '--out', patchSo],
      env,
    );
    assert.equal(bPatch.status, 0, `release-patchable ${SHARED_MODE} build failed:\n${bPatch.stderr}\n${bPatch.stdout}`);
    const bPatchJson = parseLastJsonLine(bPatch.stdout, 'release-patchable build');
    assert.equal(bPatchJson.aotProfile, 'release-patchable');

    const bLto = runCmd(
      tsfgc,
      ['aot', srcPath, '--mode', SHARED_MODE, '--profile', 'release-lto', '--out', ltoSo],
      env,
    );
    assert.equal(bLto.status, 0, `release-lto ${SHARED_MODE} build failed:\n${bLto.stderr}\n${bLto.stdout}`);
    const bLtoJson = parseLastJsonLine(bLto.stdout, 'release-lto build');
    assert.equal(bLtoJson.aotProfile, 'release-lto');

    const hostC = path.join(dir, 'host_redirect_test.c');
    const hostBin = path.join(dir, 'host_redirect_test');
    const cSrc = `
#include <dlfcn.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "tsfg_core_ir.h"

typedef struct TsfgVal {
  uint16_t tag;
  uint16_t flags;
  uint32_t aux;
  uint64_t payload;
} TsfgVal;

typedef int32_t (*HotFn)(void*, void*, const TsfgVal*, uint32_t, TsfgVal*);
typedef void* (*CreateFn)(void);
typedef void (*DestroyFn)(void*);
typedef void** (*TablePtrFn)(void);
typedef uint32_t (*TableLenFn)(void);
typedef const TsfgPatchRedirectEntry* (*DescPtrFn)(void);
typedef int32_t (*SetSlotFn)(uint32_t, void*);
typedef void (*ResetAllFn)(void);
typedef int32_t (*ProfileIdFn)(void);

static int32_t g_patched_hits = 0;

static int32_t patched_scale_step(void *eng, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out) {
  (void)eng; (void)env; (void)args; (void)argc;
  g_patched_hits++;
  float sentinel = 777.5f;
  uint32_t bits = 0;
  memcpy(&bits, &sentinel, sizeof(bits));
  out->tag = 13u; /* TAG_F32 */
  out->flags = 0u;
  out->aux = 0u;
  out->payload = (uint64_t)bits;
  return 0;
}

static float val_to_f32(TsfgVal v) {
  uint32_t bits = (uint32_t)(v.payload & 0xFFFFFFFFu);
  float f = 0.0f;
  memcpy(&f, &bits, sizeof(f));
  return f;
}

static TsfgVal make_f32(float f) {
  uint32_t bits = 0;
  memcpy(&bits, &f, sizeof(bits));
  TsfgVal v = { 13u, 0u, 0u, (uint64_t)bits };
  return v;
}

int main(int argc, char **argv) {
  if (argc < 3) return 10;

  /* Verify exact 32-byte TsfgPatchRedirectEntry C-ABI layout */
  if (sizeof(TsfgPatchRedirectEntry) != 32u) return 11;
  if (offsetof(TsfgPatchRedirectEntry, fn_id) != 0u) return 12;
  if (offsetof(TsfgPatchRedirectEntry, param_count) != 4u) return 13;
  if (offsetof(TsfgPatchRedirectEntry, sig_hash) != 8u) return 14;
  if (offsetof(TsfgPatchRedirectEntry, fn_name) != 16u) return 15;
  if (offsetof(TsfgPatchRedirectEntry, original_fn_ptr) != 24u) return 16;

  void *hPatch = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  if (!hPatch) { fprintf(stderr, "dlopen patch failed: %s\\n", dlerror()); return 20; }

  ProfileIdFn pIdFn = (ProfileIdFn)dlsym(hPatch, "tsfg_aot_profile_id");
  TablePtrFn tblPtrFn = (TablePtrFn)dlsym(hPatch, "tsfg_patch_redirect_table_ptr");
  TableLenFn tblLenFn = (TableLenFn)dlsym(hPatch, "tsfg_patch_redirect_table_len");
  DescPtrFn descPtrFn = (DescPtrFn)dlsym(hPatch, "tsfg_patch_redirect_descriptors_ptr");
  SetSlotFn setFn = (SetSlotFn)dlsym(hPatch, "tsfg_patch_redirect_set");
  ResetAllFn resetFn = (ResetAllFn)dlsym(hPatch, "tsfg_patch_redirect_reset_all");
  CreateFn createFn = (CreateFn)dlsym(hPatch, "tsfg_aot_create");
  DestroyFn destroyFn = (DestroyFn)dlsym(hPatch, "tsfg_aot_destroy");
  HotFn scaleStepFn = (HotFn)dlsym(hPatch, "tsfg_hot_export_scaleStep");

  if (!pIdFn || !tblPtrFn || !tblLenFn || !descPtrFn || !setFn || !resetFn || !createFn || !destroyFn || !scaleStepFn) {
    fprintf(stderr, "missing required PatchRedirectTable symbols\\n");
    return 21;
  }
  if (pIdFn() != TSFG_AOT_PROFILE_RELEASE_PATCHABLE) return 22;

  void **table = tblPtrFn();
  uint32_t len = tblLenFn();
  const TsfgPatchRedirectEntry *descs = descPtrFn();
  if (!table || !descs || len < 3u) return 23;
  if (((uintptr_t)table & 63u) != 0u) {
    fprintf(stderr, "table not 64B aligned: %p\\n", (void*)table);
    return 24;
  }
  if (((uintptr_t)descs & 63u) != 0u) {
    fprintf(stderr, "descriptors not 64B aligned: %p\\n", (void*)descs);
    return 25;
  }

  uint32_t scaleSlot = UINT32_MAX;
  for (uint32_t i = 0; i < len; ++i) {
    if (!descs[i].fn_name || !descs[i].original_fn_ptr || descs[i].sig_hash == 0u) return 26;
    if (table[i] != descs[i].original_fn_ptr) return 27;
    if (strcmp(descs[i].fn_name, "scaleStep") == 0) {
      if (descs[i].param_count != 2u) return 28;
      scaleSlot = i;
    }
  }
  if (scaleSlot == UINT32_MAX) return 29;

  void *eng = createFn();
  if (!eng) return 30;
  TsfgVal args[2] = { make_f32(10.0f), make_f32(4.0f) };
  TsfgVal out1 = {0}, out2 = {0}, out3 = {0};

  /* 1. Original native execution: clamp(10 * 4 + 1.5, -500, 500) = 41.5 */
  if (scaleStepFn(eng, NULL, args, 2, &out1) != 0) return 31;
  if (val_to_f32(out1) != 41.5f) return 32;

  /* 2. Out-of-bounds slot must return -1 */
  if (setFn(len + 10u, (void*)&patched_scale_step) == 0) return 33;

  /* 3. Live atomic redirect to patched trampoline -> returns 777.5 */
  if (setFn(scaleSlot, (void*)&patched_scale_step) != 0) return 34;
  if (table[scaleSlot] != (void*)&patched_scale_step) return 35;
  if (scaleStepFn(eng, NULL, args, 2, &out2) != 0) return 36;
  if (val_to_f32(out2) != 777.5f || g_patched_hits != 1) return 37;

  /* 4. Rollback via tsfg_patch_redirect_reset_all() -> restores 41.5 */
  resetFn();
  if (table[scaleSlot] != descs[scaleSlot].original_fn_ptr) return 38;
  if (scaleStepFn(eng, NULL, args, 2, &out3) != 0) return 39;
  if (val_to_f32(out3) != 41.5f) return 40;

  destroyFn(eng);
  dlclose(hPatch);

  /* 5. Verify release-lto has profile_id == 2 and ZERO PatchRedirectTable symbols */
  void *hLto = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
  if (!hLto) { fprintf(stderr, "dlopen lto failed: %s\\n", dlerror()); return 50; }
  ProfileIdFn ltoIdFn = (ProfileIdFn)dlsym(hLto, "tsfg_aot_profile_id");
  if (!ltoIdFn || ltoIdFn() != TSFG_AOT_PROFILE_RELEASE_LTO) return 51;
  if (dlsym(hLto, "tsfg_patch_redirect_table_ptr") != NULL) return 52;
  if (dlsym(hLto, "tsfg_patch_redirect_table") != NULL) return 53;
  dlclose(hLto);

  printf("{\\"status\\":\\"ok\\",\\"tableLen\\":%u,\\"scaleSlot\\":%u,\\"orig\\":%.1f,\\"patched\\":%.1f,\\"rollback\\":%.1f,\\"patchedHits\\":%d}\\n",
         len, scaleSlot, val_to_f32(out1), val_to_f32(out2), val_to_f32(out3), g_patched_hits);
  return 0;
}
`;
    await writeFile(hostC, cSrc, 'utf8');

    const ccRes = runCmd(
      'cc',
      ['-O2', `-I${path.join(REPO_ROOT, 'include')}`, hostC, '-ldl', '-o', hostBin],
      env,
    );
    assert.equal(ccRes.status, 0, `cc host harness failed:\n${ccRes.stderr}`);

    const run = runCmd(hostBin, [patchSo, ltoSo], env);
    assert.equal(run.status, 0, `C host PatchRedirectTable test failed (rc=${run.status}):\n${run.stderr}\n${run.stdout}`);
    const res = parseLastJsonLine(run.stdout, 'C host redirect test');
    assert.equal(res.status, 'ok');
    assert.equal(res.orig, 41.5);
    assert.equal(res.patched, 777.5);
    assert.equal(res.rollback, 41.5);
    assert.equal(res.patchedHits, 1);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test('S11.3 Workspace tsfg.project.json aotProfile Parsing, Rejection & Distinct .tsfg-cache Build Keys', async () => {
  const { tsfgc, env } = resolveToolEnv();
  const dir = path.join(resolveTempDir('tsfg-s11-ws'), `run-${process.pid}-${Date.now()}`);
  await rm(dir, { recursive: true, force: true });
  await mkdir(path.join(dir, 'src'), { recursive: true });

  try {
    await writeFile(path.join(dir, 'src', 'main.ts'), HELPER_WORKLOAD_TS, 'utf8');

    const buildKeys = {};
    for (const prof of ['dev-hotreload', 'release-patchable', 'release-lto']) {
      await writeFile(
        path.join(dir, 'tsfg.project.json'),
        JSON.stringify({
          name: 's11_profile_app',
          version: '0.1.0',
          entryFile: 'src/main.ts',
          entryFunction: 'runSim',
          aotProfile: prof,
        }, null, 2),
        'utf8',
      );
      const b1 = runCmd(
        tsfgc,
        ['build', dir, '--emit', `tbc,${SHARED_MODE}`, '--out', path.join(dir, `dist-${prof}`)],
        env,
      );
      assert.equal(b1.status, 0, `tsfgc build aotProfile=${prof} failed:\n${b1.stderr}\n${b1.stdout}`);
      const j1 = parseLastJsonLine(b1.stdout, `build ${prof}`);
      assert.equal(j1.aotProfile, prof);
      assert.equal(j1.cacheHit, false);
      assert.ok(j1.paths?.aotPath && existsSync(j1.paths.aotPath));
      buildKeys[prof] = j1.buildKey;

      // Second build with identical profile hits cache!
      const b2 = runCmd(
        tsfgc,
        ['build', dir, '--emit', `tbc,${SHARED_MODE}`, '--out', path.join(dir, `dist-${prof}`)],
        env,
      );
      assert.equal(b2.status, 0, `cached build aotProfile=${prof} failed:\n${b2.stderr}`);
      const j2 = parseLastJsonLine(b2.stdout, `cached build ${prof}`);
      assert.equal(j2.aotProfile, prof);
      assert.equal(j2.buildKey, j1.buildKey);
      assert.equal(j2.cacheHit, true);
    }

    assert.notEqual(buildKeys['dev-hotreload'], buildKeys['release-patchable']);
    assert.notEqual(buildKeys['release-patchable'], buildKeys['release-lto']);
    assert.notEqual(buildKeys['dev-hotreload'], buildKeys['release-lto']);

    // Negative: invalid aotProfile in manifest MUST be rejected cleanly!
    await writeFile(
      path.join(dir, 'tsfg.project.json'),
      JSON.stringify({
        name: 's11_profile_app',
        entryFile: 'src/main.ts',
        aotProfile: 'invalid-tier',
      }),
      'utf8',
    );
    const bad = runCmd(tsfgc, ['build', dir, '--emit', `tbc,${SHARED_MODE}`], env);
    assert.notEqual(bad.status, 0, 'invalid aotProfile must fail build');
    assert.match(`${bad.stdout}\n${bad.stderr}`, /r12-aot-profile-invalid/);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test('S11.4 Three-Tier Native Executable Bit-Exact Parity & Steady-State Benchmark (release-patchable vs release-lto)', async () => {
  const { tsfgc, env } = resolveToolEnv();
  const dir = path.join(resolveTempDir('tsfg-s11-bench'), `run-${process.pid}-${Date.now()}`);
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });

  try {
    const srcPath = path.join(dir, 'bench_workload.ts');
    await writeFile(srcPath, HELPER_WORKLOAD_TS, 'utf8');

    const exes = {};
    for (const prof of ['dev-hotreload', 'release-patchable', 'release-lto']) {
      const outPath = path.join(dir, `sim_${prof.replace(/-/g, '_')}${EXE_EXT}`);
      const b = runCmd(
        tsfgc,
        ['aot', srcPath, '--mode', 'exe', '--entry', 'runSim', '--profile', prof, '--out', outPath],
        env,
      );
      assert.equal(b.status, 0, `tsfgc aot --profile ${prof} failed:\n${b.stderr}\n${b.stdout}`);
      const bj = parseLastJsonLine(b.stdout, `aot exe ${prof}`);
      assert.equal(bj.aotProfile, prof);
      exes[prof] = outPath;
    }

    // 1. Bit-exact parity across all 3 profiles (result f32Bits + fuelConsumed)
    const parityArgs = ['--entry', 'runSim', '--args', 'i32:5000,f32:0.016', '--fuel', '5000000'];
    const pDev = parseLastJsonLine(runCmd(exes['dev-hotreload'], parityArgs, env).stdout, 'dev parity');
    const pPatch = parseLastJsonLine(runCmd(exes['release-patchable'], parityArgs, env).stdout, 'patchable parity');
    const pLto = parseLastJsonLine(runCmd(exes['release-lto'], parityArgs, env).stdout, 'lto parity');

    assert.equal(pDev.status, 'ok');
    assert.equal(pPatch.status, 'ok');
    assert.equal(pLto.status, 'ok');
    assert.equal(pPatch.f32Bits, pDev.f32Bits, 'release-patchable f32Bits must match dev-hotreload bit-for-bit');
    assert.equal(pLto.f32Bits, pDev.f32Bits, 'release-lto f32Bits must match dev-hotreload bit-for-bit');
    assert.equal(pPatch.fuelConsumed, pDev.fuelConsumed, 'fuelConsumed must match across profiles');
    assert.equal(pLto.fuelConsumed, pDev.fuelConsumed, 'fuelConsumed must match across profiles');

    // 2. Interleaved steady-state benchmark inside ONE host process linked once against
    //    `libtsfg_runtime.a` (all 3 profiles share identical `tsfg_rt_*` machine addresses,
    //    measuring true `PatchRedirectTable` + codegen delta with zero static-linker shift noise).
    const rtLib = env.TSFG_RUNTIME_LIB || resolveRuntimeLib();
    if (!IS_WIN && rtLib && existsSync(rtLib)) {
      const hotLibs = {};
      for (const prof of ['dev-hotreload', 'release-patchable', 'release-lto']) {
        const soPath = path.join(dir, `libsim_${prof.replace(/-/g, '_')}.${SHARED_EXT}`);
        const b = runCmd(
          tsfgc,
          ['aot', srcPath, '--mode', HOT_MODE, '--entry', 'runSim', '--profile', prof, '--out', soPath],
          env,
        );
        assert.equal(b.status, 0, `tsfgc aot --mode ${HOT_MODE} --profile ${prof} failed:\n${b.stderr}\n${b.stdout}`);
        hotLibs[prof] = soPath;
      }

      const benchC = path.join(dir, 's11_bench_host.c');
      const benchBin = path.join(dir, 's11_bench_host');
      const benchCSrc = `
#define _POSIX_C_SOURCE 199309L
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include "tsfg_runtime.h"

static uint64_t now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static TsfgVal make_i32(int32_t v) {
  TsfgVal out = { TSFG_TAG_I32, 0u, 0u, (uint64_t)(uint32_t)v };
  return out;
}

static TsfgVal make_f32(float f) {
  uint32_t bits = 0u;
  memcpy(&bits, &f, sizeof(bits));
  TsfgVal out = { TSFG_TAG_F32, 0u, 0u, (uint64_t)bits };
  return out;
}

static int run_iters(TsfgEngineHandle eng, TsfgModuleHandle mod, const TsfgVal *args,
                     int iters, uint32_t *out_bits, uint64_t *out_ns) {
  TsfgVal res = {0};
  uint64_t t0 = now_ns();
  for (int i = 0; i < iters; ++i) {
    tsfg_rt_reset_call(eng, 5000000ULL, 64u);
    if (tsfg_module_call(mod, "runSim", args, 2u, &res) != 0) return -1;
  }
  uint64_t t1 = now_ns();
  *out_bits = (uint32_t)(res.payload & 0xFFFFFFFFu);
  *out_ns = (t1 - t0);
  return 0;
}

int main(int argc, char **argv) {
  if (argc < 4) return 10;
  TsfgEngineHandle eng = tsfg_engine_create(8u * 1024u * 1024u, 65536u, 1u);
  if (!eng) return 11;

  TsfgModuleHandle mDev = tsfg_engine_load_hot_library_ex(eng, argv[1], TSFG_LOAD_AUTO_INIT);
  TsfgModuleHandle mPatch = tsfg_engine_load_hot_library_ex(eng, argv[2], TSFG_LOAD_AUTO_INIT);
  TsfgModuleHandle mLto = tsfg_engine_load_hot_library_ex(eng, argv[3], TSFG_LOAD_AUTO_INIT);
  if (!mDev || !mPatch || !mLto) {
    fprintf(stderr, "load_hot_library_ex failed\\n");
    return 12;
  }

  TsfgVal args[2] = { make_i32(5000), make_f32(0.016f) };
  uint32_t bDev = 0, bPatch = 0, bLto = 0;
  uint64_t nsTmp = 0;

  /* Warmup */
  if (run_iters(eng, mDev, args, 10, &bDev, &nsTmp) != 0) return 20;
  if (run_iters(eng, mPatch, args, 50, &bPatch, &nsTmp) != 0) return 21;
  if (run_iters(eng, mLto, args, 50, &bLto, &nsTmp) != 0) return 22;
  if (bDev != bPatch || bDev != bLto) return 23;

  const int kTrials = 7;
  const int kDevIters = 40;
  const int kRelIters = 400;
  uint64_t devPerIter[7], patchPerIter[7], ltoPerIter[7];

  for (int t = 0; t < kTrials; ++t) {
    uint64_t nsDev = 0, nsPatch = 0, nsLto = 0;
    uint32_t curBits = 0;
    if ((t & 1) == 0) {
      if (run_iters(eng, mPatch, args, kRelIters, &curBits, &nsPatch) != 0 || curBits != bDev) return 30;
      if (run_iters(eng, mLto, args, kRelIters, &curBits, &nsLto) != 0 || curBits != bDev) return 31;
    } else {
      if (run_iters(eng, mLto, args, kRelIters, &curBits, &nsLto) != 0 || curBits != bDev) return 32;
      if (run_iters(eng, mPatch, args, kRelIters, &curBits, &nsPatch) != 0 || curBits != bDev) return 33;
    }
    if (run_iters(eng, mDev, args, kDevIters, &curBits, &nsDev) != 0 || curBits != bDev) return 34;
    devPerIter[t] = nsDev / (uint64_t)kDevIters;
    patchPerIter[t] = nsPatch / (uint64_t)kRelIters;
    ltoPerIter[t] = nsLto / (uint64_t)kRelIters;
  }

  printf("{\\"status\\":\\"ok\\",\\"f32Bits\\":\\"%08x\\",\\"dev\\":[", bDev);
  for (int t = 0; t < kTrials; ++t) printf("%s%llu", t ? "," : "", (unsigned long long)devPerIter[t]);
  printf("],\\"patch\\":[");
  for (int t = 0; t < kTrials; ++t) printf("%s%llu", t ? "," : "", (unsigned long long)patchPerIter[t]);
  printf("],\\"lto\\":[");
  for (int t = 0; t < kTrials; ++t) printf("%s%llu", t ? "," : "", (unsigned long long)ltoPerIter[t]);
  printf("]}\\n");

  tsfg_engine_unload_module(eng, mLto);
  tsfg_engine_unload_module(eng, mPatch);
  tsfg_engine_unload_module(eng, mDev);
  tsfg_engine_destroy(eng);
  return 0;
}
`;
      await writeFile(benchC, benchCSrc, 'utf8');
      const ccRes = runCmd(
        'cc',
        ['-std=c11', '-O2', `-I${path.join(REPO_ROOT, 'include')}`, benchC, rtLib, '-ldl', '-lpthread', '-lm', '-o', benchBin],
        env,
      );
      assert.equal(ccRes.status, 0, `cc s11_bench_host failed:\n${ccRes.stderr}`);

      const run = runCmd(benchBin, [hotLibs['dev-hotreload'], hotLibs['release-patchable'], hotLibs['release-lto']], env);
      assert.equal(run.status, 0, `s11_bench_host failed (rc=${run.status}):\n${run.stderr}\n${run.stdout}`);
      const bj = parseLastJsonLine(run.stdout, 's11_bench_host');
      assert.equal(bj.status, 'ok');
      assert.equal(bj.f32Bits, pDev.f32Bits, 'hot-so f32Bits must match standalone exe bit-for-bit');

      const medDev = median(bj.dev);
      const medPatch = median(bj.patch);
      const medLto = median(bj.lto);
      const deltaPct = ((medPatch - medLto) / medLto) * 100.0;
      const speedupVsDev = medDev / medPatch;

      console.log(
        JSON.stringify({
          benchmark: 's11-aot-profiles-hot-so',
          medianNsPerIter: {
            devHotreload: Math.round(medDev),
            releasePatchable: Math.round(medPatch),
            releaseLto: Math.round(medLto),
          },
          releasePatchableVsLtoDeltaPct: Number(deltaPct.toFixed(3)),
          releasePatchableSpeedupVsDev: Number(speedupVsDev.toFixed(2)),
        }),
      );

      assert.ok(
        speedupVsDev >= 1.5,
        `expected release-patchable to be >= 1.5x faster than dev-hotreload via post-SROA inlining, got ${speedupVsDev.toFixed(2)}x (dev=${medDev}ns/iter, patchable=${medPatch}ns/iter)`,
      );
      assert.ok(
        deltaPct <= 1.5,
        `expected release-patchable steady-state overhead <= 1.5% vs release-lto, got ${deltaPct.toFixed(3)}% (patchable=${medPatch}ns/iter, lto=${medLto}ns/iter)`,
      );
    } else {
      const benchArgs = [
        '--entry', 'runSim',
        '--args', 'i32:5000,f32:0.016',
        '--fuel', '5000000',
        '--bench-warmup', '50',
        '--bench-iters', '400',
      ];
      const samples = { 'dev-hotreload': [], 'release-patchable': [], 'release-lto': [] };
      for (let trial = 0; trial < 5; trial++) {
        for (const prof of ['release-patchable', 'release-lto', 'dev-hotreload']) {
          const r = runCmd(exes[prof], benchArgs, env);
          assert.equal(r.status, 0, `bench ${prof} failed:\n${r.stderr}`);
          const j = parseLastJsonLine(r.stdout, `bench ${prof}`);
          assert.equal(j.f32Bits, pDev.f32Bits);
          samples[prof].push(j.elapsedNs);
        }
      }
      const medDev = median(samples['dev-hotreload']);
      const medPatch = median(samples['release-patchable']);
      const medLto = median(samples['release-lto']);
      assert.ok(medDev / medPatch >= 1.5);
      console.log(JSON.stringify({ benchmark: 's11-aot-profiles-exe', medDev, medPatch, medLto }));
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
