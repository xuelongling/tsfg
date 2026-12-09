// SPDX-License-Identifier: MIT
// S1 Epoch-Guarded Value-Plane Scratch Arena C-ABI & PE Export Verification Test.
// Compiles a real Windows x64 C11 host program against `include/tsfg_runtime.h` and the
// worktree's freshly built `tsfg_runtime.lib`, verifying ABI layout static assertions,
// 10,000-frame zero-GC cycles, nested mark/rewind semantics, all trap codes, and DLL exports.
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { isRuntimeArtifactStale } from '../../compiler/ts-driver.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveLldLinkExe,
  resolveTempDir,
  resolveWindowsSdkPaths,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';

const ZIG_EXE = resolveZigExe();
const CLANG_CL = resolveClangClExe();
const LLD_LINK = resolveLldLinkExe();

function ensureWorktreeRuntimeArtifacts() {
  const envLib = process.env.TSFG_RUNTIME_LIB;
  const envDll = process.env.TSFG_RUNTIME_DLL;
  if (
    envLib &&
    existsSync(envLib) &&
    !isRuntimeArtifactStale(envLib) &&
    envDll &&
    existsSync(envDll) &&
    !isRuntimeArtifactStale(envDll)
  ) {
    return { runtimeLib: envLib, runtimeDll: envDll };
  }

  const outDir = path.join(resolveTempDir('tsfg-s1-arena-rt'), 'bin');
  const runtimeLib = path.join(outDir, 'tsfg_runtime.lib');
  const runtimeDll = path.join(outDir, 'tsfg_runtime.dll');
  if (
    existsSync(runtimeLib) &&
    !isRuntimeArtifactStale(runtimeLib) &&
    existsSync(runtimeDll) &&
    !isRuntimeArtifactStale(runtimeDll)
  ) {
    return { runtimeLib, runtimeDll };
  }

  const zigEnv = resolveZigCacheEnv();
  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  const zigArgs = [
    'build',
    '-Dflat=true',
    '--release=safe',
    '--prefix',
    outDir,
    ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
  ];
  const res = spawnSync(ZIG_EXE, zigArgs, {
    cwd: runtimeDir,
    windowsHide: true,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
    env: zigEnv,
  });
  assert.equal(res.status, 0, `zig build runtime failed:\n${res.stdout}\n${res.stderr}`);
  assert.ok(existsSync(runtimeLib), `missing built tsfg_runtime.lib at ${runtimeLib}`);
  assert.ok(existsSync(runtimeDll), `missing built tsfg_runtime.dll at ${runtimeDll}`);
  return { runtimeLib, runtimeDll };
}

function parsePeExports(dllPath) {
  const buf = readFileSync(dllPath);
  const peOff = buf.readUInt32LE(0x3c);
  const numSections = buf.readUInt16LE(peOff + 6);
  const optSize = buf.readUInt16LE(peOff + 20);
  const optOff = peOff + 24;
  const magic = buf.readUInt16LE(optOff);
  const exportDirRva = buf.readUInt32LE(optOff + (magic === 0x20b ? 112 : 96));
  const sections = [];
  const secBase = optOff + optSize;
  for (let i = 0; i < numSections; i++) {
    const s = secBase + i * 40;
    sections.push({
      va: buf.readUInt32LE(s + 12),
      vsize: buf.readUInt32LE(s + 8),
      rawOff: buf.readUInt32LE(s + 20),
      rawSize: buf.readUInt32LE(s + 16),
    });
  }
  const rvaToOff = (rva) => {
    for (const s of sections) {
      if (rva >= s.va && rva < s.va + Math.max(s.vsize, s.rawSize)) {
        return s.rawOff + (rva - s.va);
      }
    }
    throw new Error(`RVA 0x${rva.toString(16)} outside PE sections`);
  };
  const expOff = rvaToOff(exportDirRva);
  const numNames = buf.readUInt32LE(expOff + 24);
  const namesRva = buf.readUInt32LE(expOff + 32);
  const namesOff = rvaToOff(namesRva);
  const names = [];
  for (let i = 0; i < numNames; i++) {
    const nameRva = buf.readUInt32LE(namesOff + i * 4);
    const off = rvaToOff(nameRva);
    let end = off;
    while (buf[end] !== 0) end++;
    names.push(buf.toString('ascii', off, end));
  }
  return names;
}

test('S1 C-ABI Header Declarations Match tsfg_runtime.dll PE Export Table', () => {
  const { runtimeDll } = ensureWorktreeRuntimeArtifacts();
  const header = readFileSync(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), 'utf8');
  const beforeHostApi = header.split('typedef struct TsfgHostApi')[0];
  const declMatches = [...beforeHostApi.matchAll(/\b(tsfg_(?:runtime|engine|module|rt)_[a-z0-9_]+)\s*\(/g)];
  const headerFns = [...new Set(declMatches.map((m) => m[1]))].sort();
  const dllExports = new Set(parsePeExports(runtimeDll));

  const requiredArenaExports = [
    'tsfg_rt_arena_mark',
    'tsfg_rt_arena_rewind',
    'tsfg_rt_arena_reset',
    'tsfg_rt_arena_used_bytes',
    'tsfg_rt_arena_peak_bytes',
    'tsfg_rt_arena_alloc_span',
    'tsfg_rt_arena_span_get',
    'tsfg_rt_arena_span_set',
  ];
  for (const fn of requiredArenaExports) {
    assert.ok(headerFns.includes(fn), `missing ${fn} declaration before TsfgHostApi in tsfg_runtime.h`);
    assert.ok(dllExports.has(fn), `missing ${fn} PE export in tsfg_runtime.dll`);
  }
  const missingInDll = headerFns.filter((fn) => !dllExports.has(fn));
  assert.deepEqual(missingInDll, [], `header functions missing from tsfg_runtime.dll: ${missingInDll.join(', ')}`);
});

test('S1 Real Windows x64 C11 Host Probe: Zero-GC 10,000 Frames, Nested Marks, and All Scratch Arena Traps', async () => {
  const { runtimeLib } = ensureWorktreeRuntimeArtifacts();
  const winSdk = resolveWindowsSdkPaths();
  assert.ok(winSdk, 'MSVC/Windows SDK toolchain paths must resolve');

  const workDir = path.join(resolveTempDir('tsfg-s1-arena-probe'), `run-${process.pid}-${Date.now()}`);
  await mkdir(workDir, { recursive: true });

  const cSource = `/* SPDX-License-Identifier: MIT */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "tsfg_runtime.h"

_Static_assert(TSFG_RUNTIME_ABI_VERSION == 1u, "ABI version must stay 1");
_Static_assert(sizeof(TsfgArenaMark) == 24, "TsfgArenaMark must be 24 bytes");
_Static_assert(offsetof(TsfgArenaMark, offset) == 0, "TsfgArenaMark.offset");
_Static_assert(offsetof(TsfgArenaMark, slot_count) == 8, "TsfgArenaMark.slot_count");
_Static_assert(offsetof(TsfgArenaMark, reserved) == 12, "TsfgArenaMark.reserved");
_Static_assert(offsetof(TsfgArenaMark, mark_gen) == 16, "TsfgArenaMark.mark_gen");

_Static_assert(sizeof(TsfgScratchSpan) == 24, "TsfgScratchSpan must be 24 bytes");
_Static_assert(offsetof(TsfgScratchSpan, slot_index) == 0, "TsfgScratchSpan.slot_index");
_Static_assert(offsetof(TsfgScratchSpan, len) == 4, "TsfgScratchSpan.len");
_Static_assert(offsetof(TsfgScratchSpan, born_gen) == 8, "TsfgScratchSpan.born_gen");
_Static_assert(offsetof(TsfgScratchSpan, elem_tag) == 16, "TsfgScratchSpan.elem_tag");
_Static_assert(offsetof(TsfgScratchSpan, is_mut) == 18, "TsfgScratchSpan.is_mut");
_Static_assert(offsetof(TsfgScratchSpan, reserved) == 20, "TsfgScratchSpan.reserved");

_Static_assert(offsetof(TsfgHostApi, arena_mark) > offsetof(TsfgHostApi, u16_bits_to_f16), "arena pointers appended at tail");
_Static_assert(offsetof(TsfgHostApi, arena_span_set) > offsetof(TsfgHostApi, arena_mark), "arena pointer order");

static TsfgVal val_i32(int32_t v) {
  TsfgVal x = { TSFG_TAG_I32, 0, 0, (uint64_t)(uint32_t)v };
  return x;
}
static TsfgVal val_f64(double v) {
  uint64_t bits = 0;
  memcpy(&bits, &v, sizeof(bits));
  TsfgVal x = { TSFG_TAG_F64, 0, 0, bits };
  return x;
}
static double as_f64(TsfgVal v) {
  double d = 0.0;
  memcpy(&d, &v.payload, sizeof(d));
  return d;
}

int main(void) {
  uint32_t abi = tsfg_runtime_abi_version();
  if (abi != 1u) return 10;

  /* 1. 10,000 frames on a tiny 32-byte GC heap: ANY GenGc alloc would fail OOM! */
  TsfgEngineHandle zero_gc_eng = tsfg_engine_create(32u, 65536u, 1u);
  if (!zero_gc_eng) return 11;

  for (uint32_t frame = 0; frame < 10000u; frame++) {
    tsfg_rt_reset_call(zero_gc_eng, 1000u, 32u);
    TsfgScratchSpan s_i32 = tsfg_rt_arena_alloc_span(zero_gc_eng, TSFG_TAG_I32, 4u, 1u);
    TsfgScratchSpan s_f64 = tsfg_rt_arena_alloc_span(zero_gc_eng, TSFG_TAG_F64, 2u, 1u);
    tsfg_rt_arena_span_set(zero_gc_eng, s_i32, 2u, val_i32((int32_t)(frame + 7u)));
    tsfg_rt_arena_span_set(zero_gc_eng, s_f64, 1u, val_f64((double)frame + 0.5));
    TsfgVal gi = tsfg_rt_arena_span_get(zero_gc_eng, s_i32, 2u);
    TsfgVal gf = tsfg_rt_arena_span_get(zero_gc_eng, s_f64, 1u);
    if (tsfg_rt_get_trap(zero_gc_eng) != TSFG_TRAP_NONE) return 12;
    if ((int32_t)(uint32_t)gi.payload != (int32_t)(frame + 7u)) return 13;
    if (as_f64(gf) != (double)frame + 0.5) return 14;
    if (tsfg_rt_arena_used_bytes(zero_gc_eng) == 0u) return 15;
    tsfg_rt_arena_reset(zero_gc_eng);
    if (tsfg_rt_arena_used_bytes(zero_gc_eng) != 0u) return 16;
  }
  size_t peak_after_10k = tsfg_rt_arena_peak_bytes(zero_gc_eng);
  if (peak_after_10k == 0u) return 17;

  /* Prove the 32-byte GC budget is genuinely active: alloc_obj MUST trap TSFG_TRAP_OOM */
  tsfg_rt_reset_call(zero_gc_eng, 1000u, 32u);
  void *oom_obj = tsfg_rt_alloc_obj(zero_gc_eng, 1u, 1u, 0u);
  int32_t gc_oom_trap = tsfg_rt_get_trap(zero_gc_eng);
  tsfg_engine_destroy(zero_gc_eng);
  if (oom_obj != NULL || gc_oom_trap != TSFG_TRAP_OOM) return 18;

  /* 2. Nested m1 -> s1 -> m2 -> s2 -> rewind(m2) -> s3 + all negative traps */
  TsfgEngineHandle eng = tsfg_engine_create(2u * 1024u * 1024u, 128u, 1u);
  if (!eng) return 20;

  tsfg_rt_reset_call(eng, 1000u, 32u);
  TsfgArenaMark m1 = tsfg_rt_arena_mark(eng);
  TsfgScratchSpan s1 = tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 4u, 1u);
  tsfg_rt_arena_span_set(eng, s1, 0u, val_i32(111));
  tsfg_rt_arena_span_set(eng, s1, 3u, val_i32(444));

  TsfgArenaMark m2 = tsfg_rt_arena_mark(eng);
  TsfgScratchSpan s2 = tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 2u, 1u);
  tsfg_rt_arena_span_set(eng, s2, 0u, val_i32(222));

  int32_t rw_m2 = tsfg_rt_arena_rewind(eng, m2);
  if (rw_m2 != TSFG_TRAP_NONE) return 21;

  /* Parent s1 still valid; child s3 reuses slot_index with newer born_gen */
  TsfgScratchSpan s3 = tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 2u, 1u);
  tsfg_rt_arena_span_set(eng, s3, 0u, val_i32(333));
  int32_t s1_v0 = (int32_t)(uint32_t)tsfg_rt_arena_span_get(eng, s1, 0u).payload;
  int32_t s3_v0 = (int32_t)(uint32_t)tsfg_rt_arena_span_get(eng, s3, 0u).payload;
  if (tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE || s1_v0 != 111 || s3_v0 != 333) return 22;

  /* Child s2 MUST trap TSFG_TRAP_SPAN_EXPIRED */
  (void)tsfg_rt_arena_span_get(eng, s2, 0u);
  int32_t trap_s2_expired = tsfg_rt_get_trap(eng);

  /* Rewind to m1 then allocate again -> stale m2 MUST trap TSFG_TRAP_SPAN_EXPIRED */
  tsfg_rt_reset_call(eng, 1000u, 32u);
  if (tsfg_rt_arena_rewind(eng, m1) != TSFG_TRAP_NONE) return 23;
  (void)tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 4u, 1u);
  (void)tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 2u, 1u);
  int32_t trap_stale_m2 = tsfg_rt_arena_rewind(eng, m2);

  /* Reset invalidates mark m1 -> TSFG_TRAP_SPAN_EXPIRED */
  tsfg_rt_reset_call(eng, 1000u, 32u);
  tsfg_rt_arena_reset(eng);
  int32_t trap_reset_m1 = tsfg_rt_arena_rewind(eng, m1);

  /* Managed elem_tag -> TSFG_TRAP_INVALID_HANDLE */
  tsfg_rt_reset_call(eng, 1000u, 32u);
  (void)tsfg_rt_arena_alloc_span(eng, TSFG_TAG_REF, 2u, 1u);
  int32_t trap_managed_tag = tsfg_rt_get_trap(eng);

  /* Managed TsfgVal write -> TSFG_TRAP_INVALID_HANDLE */
  tsfg_rt_reset_call(eng, 1000u, 32u);
  tsfg_rt_arena_reset(eng);
  void *gc_obj = tsfg_rt_alloc_obj(eng, 42u, 1u, 0u);
  TsfgScratchSpan sm = tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 2u, 1u);
  TsfgVal managed_v = { TSFG_TAG_REF, 0, 0, (uint64_t)(uintptr_t)gc_obj };
  tsfg_rt_arena_span_set(eng, sm, 0u, managed_v);
  int32_t trap_managed_val = tsfg_rt_get_trap(eng);

  /* Read-only write -> TSFG_TRAP_SPAN_READONLY */
  tsfg_rt_reset_call(eng, 1000u, 32u);
  TsfgScratchSpan ro = tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 2u, 0u);
  tsfg_rt_arena_span_set(eng, ro, 0u, val_i32(9));
  int32_t trap_readonly = tsfg_rt_get_trap(eng);

  /* Out-of-bounds -> TSFG_TRAP_BOUNDS */
  tsfg_rt_reset_call(eng, 1000u, 32u);
  (void)tsfg_rt_arena_span_get(eng, sm, 2u);
  int32_t trap_bounds = tsfg_rt_get_trap(eng);

  /* Byte overflow -> TSFG_TRAP_OOM */
  tsfg_rt_reset_call(eng, 1000u, 32u);
  tsfg_rt_arena_reset(eng);
  (void)tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 64u, 1u);
  int32_t trap_oom_bytes = tsfg_rt_get_trap(eng);

  /* Slot overflow -> TSFG_TRAP_OOM (128B arena has 64 slots) */
  tsfg_rt_reset_call(eng, 1000u, 32u);
  tsfg_rt_arena_reset(eng);
  for (uint32_t k = 0; k < 64u; k++) {
    (void)tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 0u, 1u);
  }
  if (tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE) return 24;
  (void)tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 0u, 1u);
  int32_t trap_oom_slots = tsfg_rt_get_trap(eng);

  tsfg_engine_destroy(eng);

  printf(
    "{\\"abi\\":%u,\\"peakAfter10k\\":%zu,\\"s1V0\\":%d,\\"s3V0\\":%d,"
    "\\"trapS2Expired\\":%d,\\"trapStaleM2\\":%d,\\"trapResetM1\\":%d,"
    "\\"trapManagedTag\\":%d,\\"trapManagedVal\\":%d,\\"trapReadOnly\\":%d,"
    "\\"trapBounds\\":%d,\\"trapOomBytes\\":%d,\\"trapOomSlots\\":%d}\\n",
    abi, peak_after_10k, s1_v0, s3_v0,
    trap_s2_expired, trap_stale_m2, trap_reset_m1,
    trap_managed_tag, trap_managed_val, trap_readonly,
    trap_bounds, trap_oom_bytes, trap_oom_slots
  );
  return 0;
}
`;

  const cPath = path.join(workDir, 'scratch_arena_probe.c');
  const objPath = path.join(workDir, 'scratch_arena_probe.obj');
  const exePath = path.join(workDir, 'scratch_arena_probe.exe');
  try {
    await writeFile(cPath, cSource, 'utf8');
    const cc = spawnSync(
      CLANG_CL,
      [
        '/c',
        '/O2',
        '/MT',
        '/std:c11',
        `/I${path.join(REPO_ROOT, 'include')}`,
        `/I${winSdk.msvcInc}`,
        `/I${winSdk.ucrtInc}`,
        `/I${winSdk.umInc}`,
        `/I${winSdk.sharedInc}`,
        cPath,
        `/Fo${objPath}`,
      ],
      { windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(cc.status, 0, `clang-cl failed:\n${cc.stdout}\n${cc.stderr}`);

    const ld = spawnSync(
      LLD_LINK,
      [
        `/OUT:${exePath}`,
        '/MACHINE:X64',
        '/NODEFAULTLIB',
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
      { windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(ld.status, 0, `lld-link failed:\n${ld.stdout}\n${ld.stderr}`);

    const run = spawnSync(exePath, [], { windowsHide: true, encoding: 'utf8' });
    assert.equal(run.status, 0, `scratch_arena_probe.exe exited ${run.status}:\n${run.stdout}\n${run.stderr}`);
    const out = JSON.parse(run.stdout.trim());

    assert.equal(out.abi, 1);
    assert.ok(out.peakAfter10k >= 32, `expected peakAfter10k >= 32, got ${out.peakAfter10k}`);
    assert.equal(out.s1V0, 111);
    assert.equal(out.s3V0, 333);
    assert.equal(out.trapS2Expired, 6); // TSFG_TRAP_SPAN_EXPIRED
    assert.equal(out.trapStaleM2, 6); // TSFG_TRAP_SPAN_EXPIRED
    assert.equal(out.trapResetM1, 6); // TSFG_TRAP_SPAN_EXPIRED
    assert.equal(out.trapManagedTag, 13); // TSFG_TRAP_INVALID_HANDLE
    assert.equal(out.trapManagedVal, 13); // TSFG_TRAP_INVALID_HANDLE
    assert.equal(out.trapReadOnly, 7); // TSFG_TRAP_SPAN_READONLY
    assert.equal(out.trapBounds, 4); // TSFG_TRAP_BOUNDS
    assert.equal(out.trapOomBytes, 12); // TSFG_TRAP_OOM
    assert.equal(out.trapOomSlots, 12); // TSFG_TRAP_OOM
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});
