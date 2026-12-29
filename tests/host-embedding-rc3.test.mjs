// SPDX-License-Identifier: MIT
// End-to-End Regression Suite for tsfg v1.0.0-rc.3 P0 + P1 Runtime C APIs (VM .tbc + AOT hot-dll + C++20 tsfg_val_helpers.h).
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { isRuntimeArtifactStale } from '../compiler/ts-driver.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveLldLinkExe,
  resolveLockedClosureDir,
  resolveRuntimeDll,
  resolveRuntimeLib,
  resolveTempDir,
  resolveWindowsSdkPaths,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../compiler/tsfg-paths.mjs';

const ZIG_EXE = resolveZigExe();
const CLANG_CL = resolveClangClExe();
const LLD_LINK = resolveLldLinkExe();

function resolveCoreIrDllPath() {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const candidates = [
    process.env.TSFG_CORE_IR_DLL,
    process.env.TSFG_CORE_IR_LIB,
    path.join(buildRoot, 'mlir-sdk', 'bin', 'tsfg_core_ir.dll'),
    path.join(buildRoot, 'core-ir-unified', 'bin', 'tsfg_core_ir.dll'),
    path.join(REPO_ROOT, 'bin', 'tsfg_core_ir.dll'),
  ].filter(Boolean);
  return candidates.find((p) => existsSync(p)) ?? null;
}

function isTsfgcStale(exePath) {
  if (!existsSync(exePath)) return true;
  const binMtime = statSync(exePath).mtimeMs;
  const srcFiles = [
    'main.zig',
    'args.zig',
    'pkg-manager.zig',
    'pkg-deps.zig',
    'aot-linker.zig',
    'cmd-compile-run.zig',
    'frontend-client.zig',
  ];
  for (const name of srcFiles) {
    const p = path.join(REPO_ROOT, 'tooling', 'tsfgc', name);
    if (existsSync(p) && statSync(p).mtimeMs > binMtime) return true;
  }
  return isRuntimeArtifactStale(exePath);
}

function ensureFreshRuntimeArtifacts() {
  const rtLib = resolveRuntimeLib();
  const rtDll = resolveRuntimeDll();
  if (
    rtLib &&
    existsSync(rtLib) &&
    !isRuntimeArtifactStale(rtLib) &&
    rtDll &&
    existsSync(rtDll) &&
    !isRuntimeArtifactStale(rtDll)
  ) {
    return { runtimeLib: rtLib, runtimeDll: rtDll };
  }

  const outDir = path.join(resolveTempDir('tsfg-rc3-rt'), 'bin');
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
  const res = spawnSync(
    ZIG_EXE,
    [
      'build',
      '-Dflat=true',
      '--release=safe',
      '--prefix',
      outDir,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ],
    {
      cwd: path.join(REPO_ROOT, 'runtime'),
      windowsHide: true,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
      env: zigEnv,
    },
  );
  assert.equal(res.status, 0, `zig build runtime failed:\n${res.stdout}\n${res.stderr}`);
  assert.ok(existsSync(runtimeLib), `missing built tsfg_runtime.lib at ${runtimeLib}`);
  assert.ok(existsSync(runtimeDll), `missing built tsfg_runtime.dll at ${runtimeDll}`);
  return { runtimeLib, runtimeDll };
}

function ensureFreshTsfgcExe() {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const candidates = [
    process.env.TSFGC_EXE,
    path.join(buildRoot, 'tsfgc', 'tsfgc.exe'),
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin', 'tsfgc.exe'),
  ].filter(Boolean);
  for (const c of candidates) {
    if (existsSync(c) && !isTsfgcStale(c)) return c;
  }

  const outDir = path.join(resolveTempDir('tsfg-rc3-cli'), 'bin');
  const cliExe = path.join(outDir, 'tsfgc.exe');
  if (existsSync(cliExe) && !isTsfgcStale(cliExe)) return cliExe;

  const zigEnv = resolveZigCacheEnv();
  const res = spawnSync(
    ZIG_EXE,
    [
      'build',
      '-Dflat=true',
      '--release=safe',
      '--prefix',
      outDir,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ],
    {
      cwd: path.join(REPO_ROOT, 'tooling', 'tsfgc'),
      windowsHide: true,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
      env: zigEnv,
    },
  );
  assert.equal(res.status, 0, `zig build tsfgc failed:\n${res.stdout}\n${res.stderr}`);
  assert.ok(existsSync(cliExe), `missing built tsfgc.exe at ${cliExe}`);
  return cliExe;
}

function buildTsfgcEnv(runtimeLib) {
  const feExe = resolveFrontendExe();
  const coreDll = resolveCoreIrDllPath();
  const coreExe = resolveCoreIrExe();
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const closureDir = resolveLockedClosureDir();
  const lldExe = resolveLldLinkExe();
  return {
    ...process.env,
    TSFG_BUILD_ROOT: buildRoot,
    TSFG_FRONTEND_EXE: feExe,
    TSFG_FRONTEND_NO_PIPE: '1',
    ...(coreDll ? { TSFG_CORE_IR_DLL: coreDll, TSFG_CORE_IR_LIB: coreDll } : {}),
    ...(coreExe && existsSync(coreExe) ? { TSFG_CORE_IR_EXE: coreExe } : {}),
    ...(runtimeLib ? { TSFG_RUNTIME_LIB: runtimeLib } : {}),
    ...(ZIG_EXE && existsSync(ZIG_EXE) ? { TSFG_LOCKED_ZIG: ZIG_EXE } : {}),
    ...(lldExe && existsSync(lldExe) ? { TSFG_LLD_LINK: lldExe, TSFG_LOCKED_LLVM: path.dirname(lldExe) } : {}),
    ...(closureDir ? { TSFG_CACHE_DIR: path.resolve(closureDir, '..', '..', '..') } : {}),
    TSFG_TEMP_DIR: resolveTempDir(),
  };
}

function runTsfgc(tsfgcExe, argv, env, cwd = REPO_ROOT) {
  return spawnSync(tsfgcExe, argv, {
    cwd,
    env,
    windowsHide: true,
    encoding: 'utf8',
    maxBuffer: 32 * 1024 * 1024,
  });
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

test('RC3 [P0+P1] Header Declarations, PE DLL Exports & tsfg_val_helpers.h Policy', () => {
  const { runtimeDll } = ensureFreshRuntimeArtifacts();
  const headerPath = path.join(REPO_ROOT, 'include', 'tsfg_runtime.h');
  const helpersPath = path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h');
  const header = readFileSync(headerPath, 'utf8');
  const helpers = readFileSync(helpersPath, 'utf8');
  const dllExports = new Set(parsePeExports(runtimeDll));

  const rc3Exports = [
    'tsfg_runtime_get_host_api',
    'tsfg_engine_load_module_ex',
    'tsfg_engine_load_hot_library',
    'tsfg_engine_load_hot_library_ex',
    'tsfg_module_run_init',
    'tsfg_engine_set_user_data',
    'tsfg_engine_get_user_data',
    'tsfg_engine_set_call_budget',
    'tsfg_engine_get_last_trap_info',
    'tsfg_rt_alloc_string_utf8',
    'tsfg_trap_code_name',
    'tsfg_rt_format_exception_utf8',
    'tsfg_rt_scratch_span_bytes',
    'tsfg_rt_byte_array_data',
    'tsfg_rt_array_copy_u8',
    'tsfg_rt_scratch_write_op',
  ];
  for (const sym of rc3Exports) {
    assert.ok(header.includes(sym), `include/tsfg_runtime.h missing ${sym}`);
    assert.ok(dllExports.has(sym), `tsfg_runtime.dll missing PE export ${sym}`);
  }

  assert.ok(header.includes('TSFG_LOAD_AUTO_INIT'), 'missing TSFG_LOAD_AUTO_INIT');
  assert.ok(header.includes('TsfgHotModuleDesc'), 'missing TsfgHotModuleDesc');
  assert.ok(header.includes('TsfgTrapInfo'), 'missing TsfgTrapInfo');
  assert.ok(helpers.includes('ScopedShadowFrame'), 'tsfg_val_helpers.h missing ScopedShadowFrame');
  assert.ok(!helpers.includes('\r\n'), 'tsfg_val_helpers.h must use LF line endings');
  assert.ok(helpers.startsWith('/* SPDX-License-Identifier: MIT */'), 'tsfg_val_helpers.h must have SPDX header');
});

test('RC3 [P0+P1] End-to-End C++20 Host Harness Across VM (.tbc) & AOT (hot-dll)', async () => {
  const { runtimeLib } = ensureFreshRuntimeArtifacts();
  const tsfgcExe = ensureFreshTsfgcExe();
  const env = buildTsfgcEnv(runtimeLib);
  const winSdk = resolveWindowsSdkPaths();
  assert.ok(winSdk, 'MSVC/Windows SDK toolchain paths must resolve');

  const workDir = path.join(resolveTempDir('tsfg-rc3-e2e'), `run-${process.pid}-${Date.now()}`);
  const suiteDir = path.join(workDir, 'suite');
  const hostDir = path.join(workDir, 'cpp_host');
  await mkdir(suiteDir, { recursive: true });
  await mkdir(hostDir, { recursive: true });

  try {
    const suiteTs = path.join(suiteDir, 'rc3_suite.ts');
    await writeFile(
      suiteTs,
      [
        'declare function rc3_host_echo(s: string, bytes: u8[]): string;',
        'declare function rc3_host_read_scratch(buf: ReadScratchSpan<u8>, len: u32): u32;',
        'declare function rc3_host_reenter(v: i32): i32;',
        '',
        'let gCounter: i32 = 41;',
        '',
        'export function getGlobal(): i32 {',
        '  return gCounter;',
        '}',
        '',
        'export function incGlobal(delta: i32): i32 {',
        '  gCounter = gCounter + delta;',
        '  return gCounter;',
        '}',
        '',
        'export function testHostRoundtrip(msg: string): string {',
        '  const arr: u8[] = [10, 20, 30, 40];',
        '  return rc3_host_echo(msg, arr);',
        '}',
        '',
        'export function testScratchZeroCopy(seed: u8): u32 {',
        '  return withScratch((arena: ScratchArena): u32 => {',
        '    const span: ScratchSpan<u8> = arena.allocSpan<u8>(4);',
        '    span[0] = seed;',
        '    span[1] = (seed + 1) as u8;',
        '    span[2] = (seed + 2) as u8;',
        '    span[3] = (seed + 3) as u8;',
        '    return rc3_host_read_scratch(span, span.length);',
        '  });',
        '}',
        '',
        'export function testReentrantInner(v: i32): i32 {',
        '  let acc: i32 = v;',
        '  for (let i: i32 = 0; i < 5; i++) {',
        '    acc = acc + 2;',
        '  }',
        '  return acc;',
        '}',
        '',
        'export function testReentrantOuter(x: i32): i32 {',
        '  const mid: i32 = rc3_host_reenter(x + 1);',
        '  return mid * 3;',
        '}',
        '',
        'export function testTrapBounds(idx: i32): i32 {',
        '  const arr: i32[] = [11, 22];',
        '  return arr[idx];',
        '}',
        '',
        'export function testTrapFuel(iters: i32): i32 {',
        '  let acc: i32 = 0;',
        '  for (let i: i32 = 0; i < iters; i++) {',
        '    acc = acc + 1;',
        '  }',
        '  return acc;',
        '}',
        '',
        'export function testThrowString(): i32 {',
        '  throw "rc3-exc-你好";',
        '}',
        '',
        'export function testThrowError(): i32 {',
        '  throw new Error("rc3-boom");',
        '}',
      ].join('\n') + '\n',
      'utf8',
    );

    const suiteTbc = path.join(suiteDir, 'rc3_suite.tbc');
    const suiteHotDll = path.join(suiteDir, 'rc3_suite_hot.dll');

    const emitTbc = runTsfgc(tsfgcExe, ['--ts', suiteTs, '--emit', 'r05-bytecode', '--out', suiteTbc], env);
    assert.equal(emitTbc.status, 0, `emit rc3_suite.tbc failed:\n${emitTbc.stdout}\n${emitTbc.stderr}`);
    assert.ok(existsSync(suiteTbc), `missing ${suiteTbc}`);

    const emitHot = runTsfgc(tsfgcExe, ['aot', suiteTs, '--entry', 'getGlobal', '--mode', 'hot-dll', '--out', suiteHotDll], env);
    assert.equal(emitHot.status, 0, `emit rc3_suite_hot.dll failed:\n${emitHot.stdout}\n${emitHot.stderr}`);
    assert.ok(existsSync(suiteHotDll), `missing ${suiteHotDll}`);

    const hotDllExports = new Set(parsePeExports(suiteHotDll));
    const hasHotDesc = hotDllExports.has('tsfg_hot_module_desc');
    assert.ok(hasHotDesc, 'AOT hot-dll MUST export tsfg_hot_module_desc');

    const cppSource = `/* SPDX-License-Identifier: MIT */
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "tsfg_runtime.h"
#include "tsfg_val_helpers.h"

static_assert(TSFG_RUNTIME_ABI_VERSION == 1u, "runtime ABI must be 1");
static_assert(TSFG_HOST_API_ABI_VERSION == 1u, "host API ABI must be 1");
static_assert(offsetof(TsfgHostApi, call_host_fn) == 784u, "call_host_fn offset");
static_assert(offsetof(TsfgHostApi, scratch_write_op) == 792u, "scratch_write_op offset");
static_assert(sizeof(TsfgHostApi) == 824u, "TsfgHostApi must be 824 bytes (102 slots)");
static_assert(sizeof(TsfgHotExportEntry) == 16u, "TsfgHotExportEntry size");
static_assert(sizeof(TsfgHotModuleDesc) == 32u, "TsfgHotModuleDesc size");
static_assert(sizeof(TsfgTrapInfo) == 560u, "TsfgTrapInfo size");

struct HostCtx {
  uint32_t magic = 0x52433300u;
  TsfgModuleHandle active_mod = nullptr;
  uint32_t echo_calls = 0;
  uint32_t reenter_calls = 0;
  uint64_t reenter_fuel_before = 0;
  uint64_t reenter_fuel_after = 0;
  uint32_t array_sum = 0;
  uint32_t scratch_sum = 0;
  bool scratch_zero_copy_ok = false;
};

static std::vector<uint8_t> read_file(const char* p) {
  FILE* f = std::fopen(p, "rb");
  if (!f) return {};
  std::fseek(f, 0, SEEK_END);
  long sz = std::ftell(f);
  std::fseek(f, 0, SEEK_SET);
  if (sz <= 0) { std::fclose(f); return {}; }
  std::vector<uint8_t> buf(static_cast<size_t>(sz));
  if (std::fread(buf.data(), 1, buf.size(), f) != buf.size()) {
    std::fclose(f);
    return {};
  }
  std::fclose(f);
  return buf;
}

static int32_t host_echo_cb(TsfgEngineHandle eng, void* /*env*/, const TsfgVal* args, uint32_t argc, TsfgVal* out_val) {
  auto* ctx = static_cast<HostCtx*>(tsfg_engine_get_user_data(eng));
  if (!ctx || ctx->magic != 0x52433300u || argc < 2) {
    tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);
    return TSFG_TRAP_INVALID_HANDLE;
  }
  ctx->echo_calls += 1;

  void* str_obj = tsfg_val_as_ptr(args[0]);
  size_t need = tsfg_rt_string_copy_utf8_lossy(str_obj, nullptr, 0);
  std::string s(need, '\\0');
  if (need > 0) {
    tsfg_rt_string_copy_utf8_lossy(str_obj, reinterpret_cast<uint8_t*>(s.data()), need);
  }

  void* arr_obj = tsfg_val_as_ptr(args[1]);
  uint32_t raw_len = 999u;
  const uint8_t* raw_data = tsfg_rt_byte_array_data(arr_obj, &raw_len);
  if (raw_data == nullptr || raw_len != 4u ||
      raw_data[0] != 10u || raw_data[1] != 20u || raw_data[2] != 30u || raw_data[3] != 40u) {
    tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);
    return TSFG_TRAP_INVALID_HANDLE;
  }
  size_t n = tsfg_rt_array_copy_u8(arr_obj, nullptr, 0);
  std::vector<uint8_t> bytes(n, 0);
  if (n > 0) tsfg_rt_array_copy_u8(arr_obj, bytes.data(), bytes.size());
  uint32_t sum = 0;
  for (uint8_t b : bytes) sum += b;
  ctx->array_sum = sum;

  std::string reply = "echo:" + s;
  void* out_str = tsfg_rt_alloc_string_utf8(eng, reinterpret_cast<const uint8_t*>(reply.data()), static_cast<uint32_t>(reply.size()));
  *out_val = tsfg_val_string(out_str);
  return 0;
}

static int32_t host_read_scratch_cb(TsfgEngineHandle eng, void* /*env*/, const TsfgVal* args, uint32_t argc, TsfgVal* out_val) {
  auto* ctx = static_cast<HostCtx*>(tsfg_engine_get_user_data(eng));
  if (!ctx || argc < 2 || args[0].tag != TSFG_TAG_SCRATCH_SPAN) {
    tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);
    return TSFG_TRAP_INVALID_HANDLE;
  }
  uint32_t len = 0;
  const uint8_t* ptr = tsfg_rt_scratch_span_bytes(eng, args[0].payload, &len);
  if (!ptr || len != tsfg_val_as_u32(args[1])) {
    tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);
    return TSFG_TRAP_INVALID_HANDLE;
  }
  uint32_t sum = 0;
  for (uint32_t i = 0; i < len; ++i) sum += ptr[i];
  ctx->scratch_sum = sum;
  ctx->scratch_zero_copy_ok = true;
  *out_val = tsfg_val_u32(sum);
  return 0;
}

static int32_t host_reenter_cb(TsfgEngineHandle eng, void* /*env*/, const TsfgVal* args, uint32_t argc, TsfgVal* out_val) {
  auto* ctx = static_cast<HostCtx*>(tsfg_engine_get_user_data(eng));
  if (!ctx || !ctx->active_mod || argc < 1) {
    tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);
    return TSFG_TRAP_INVALID_HANDLE;
  }
  ctx->reenter_calls += 1;
  ctx->reenter_fuel_before = tsfg_rt_get_fuel(eng);
  TsfgVal inner_arg = args[0];
  TsfgVal inner_out = tsfg_val_undef();
  int32_t st = tsfg_module_call(ctx->active_mod, "testReentrantInner", &inner_arg, 1, &inner_out);
  ctx->reenter_fuel_after = tsfg_rt_get_fuel(eng);
  if (st != 0) return st;
  *out_val = inner_out;
  return 0;
}

static int run_tier_suite(const char* tier, TsfgEngineHandle eng, TsfgModuleHandle mod, HostCtx* ctx, bool check_init_global) {
  ctx->active_mod = mod;
  ctx->echo_calls = 0;
  ctx->reenter_calls = 0;
  ctx->array_sum = 0;
  ctx->scratch_sum = 0;
  ctx->scratch_zero_copy_ok = false;

  // 1. Auto-init & idempotent tsfg_module_run_init
  uint32_t fn_idx = 0;
  if (tsfg_module_find_export(mod, "getGlobal", &fn_idx) != 0) {
    std::fprintf(stderr, "[%s] find_export getGlobal failed\\n", tier);
    return 10;
  }
  if (tsfg_module_find_export(mod, "noSuchExport", &fn_idx) == 0) {
    std::fprintf(stderr, "[%s] find_export unexpectedly succeeded for missing symbol\\n", tier);
    return 11;
  }
  TsfgVal out = tsfg_val_undef();
  if (check_init_global) {
    int32_t st = tsfg_module_call(mod, "getGlobal", nullptr, 0, &out);
    if (st != 0 || tsfg_val_as_i32(out) != 41) {
      std::fprintf(stderr, "[%s] getGlobal after AUTO_INIT got st=%d val=%d (want 41)\\n", tier, st, tsfg_val_as_i32(out));
      return 12;
    }
    TsfgVal delta = tsfg_val_i32(9);
    st = tsfg_module_call(mod, "incGlobal", &delta, 1, &out);
    if (st != 0 || tsfg_val_as_i32(out) != 50) {
      std::fprintf(stderr, "[%s] incGlobal got st=%d val=%d (want 50)\\n", tier, st, tsfg_val_as_i32(out));
      return 13;
    }
    // Idempotent run_init must NOT re-run $moduleInit and reset gCounter to 41!
    if (tsfg_module_run_init(eng, mod) != 0) {
      std::fprintf(stderr, "[%s] idempotent tsfg_module_run_init failed\\n", tier);
      return 14;
    }
    st = tsfg_module_call(mod, "getGlobal", nullptr, 0, &out);
    if (st != 0 || tsfg_val_as_i32(out) != 50) {
      std::fprintf(stderr, "[%s] getGlobal after idempotent run_init got st=%d val=%d (want 50)\\n", tier, st, tsfg_val_as_i32(out));
      return 15;
    }
  }

  // 2. UTF-8 roundtrip + user_data + array_copy_u8 + ScopedShadowFrame
  {
    const char* kUtf8 = "\\xe4\\xbd\\xa0\\xe5\\xa5\\xbd\\xf0\\x9f\\x9a\\x80RC3";
    void* s_obj = tsfg_rt_alloc_string_utf8(eng, reinterpret_cast<const uint8_t*>(kUtf8), static_cast<uint32_t>(std::strlen(kUtf8)));
    alignas(8) TsfgVal rooted[2] = { tsfg_val_string(s_obj), tsfg_val_undef() };
    tsfg::ScopedShadowFrame sf(eng, rooted, 2);
    tsfg_rt_gc_safepoint(eng); // Force moving young-gen GC while rooted!

    int32_t st = tsfg_module_call(mod, "testHostRoundtrip", &rooted[0], 1, &rooted[1]);
    if (st != 0 || rooted[1].tag != TSFG_TAG_STRING) {
      std::fprintf(stderr, "[%s] testHostRoundtrip failed st=%d tag=%u\\n", tier, st, rooted[1].tag);
      return 20;
    }
    void* r_obj = tsfg_val_as_ptr(rooted[1]);
    size_t rlen = tsfg_rt_string_copy_utf8_lossy(r_obj, nullptr, 0);
    std::string got(rlen, '\\0');
    tsfg_rt_string_copy_utf8_lossy(r_obj, reinterpret_cast<uint8_t*>(got.data()), rlen);
    std::string want = std::string("echo:") + kUtf8;
    if (got != want || ctx->array_sum != 100u || ctx->echo_calls != 1u) {
      std::fprintf(stderr, "[%s] roundtrip mismatch got='%s' array_sum=%u\\n", tier, got.c_str(), ctx->array_sum);
      return 21;
    }
  }

  // 3. Zero-copy ScratchSpan<u8> bytes (0 GC alloc delta!)
  {
    uint64_t gc0 = tsfg_rt_gc_alloc_count(eng);
    TsfgVal seed = tsfg_val_u32(10);
    int32_t st = tsfg_module_call(mod, "testScratchZeroCopy", &seed, 1, &out);
    uint64_t gc1 = tsfg_rt_gc_alloc_count(eng);
    // 10 + 11 + 12 + 13 = 46
    if (st != 0 || tsfg_val_as_u32(out) != 46u || !ctx->scratch_zero_copy_ok || gc1 != gc0) {
      std::fprintf(stderr, "[%s] scratch zero-copy failed st=%d val=%u gcDelta=%llu\\n",
                   tier, st, tsfg_val_as_u32(out), static_cast<unsigned long long>(gc1 - gc0));
      return 30;
    }
  }

  // 4. Reentrant tsfg_module_call preserves budget cleanly without manual reset/nested calls
  {
    TsfgVal arg = tsfg_val_i32(4);
    int32_t st = tsfg_module_call(mod, "testReentrantOuter", &arg, 1, &out);
    // inner(5) = 5 + 5*2 = 15; outer = 15 * 3 = 45
    if (st != 0 || tsfg_val_as_i32(out) != 45 || ctx->reenter_calls != 1u) {
      std::fprintf(stderr, "[%s] reentrant failed st=%d val=%d calls=%u\\n",
                   tier, st, tsfg_val_as_i32(out), ctx->reenter_calls);
      return 40;
    }
    if (ctx->reenter_fuel_after >= ctx->reenter_fuel_before) {
      std::fprintf(stderr, "[%s] reentrant fuel not decremented before=%llu after=%llu\\n",
                   tier,
                   static_cast<unsigned long long>(ctx->reenter_fuel_before),
                   static_cast<unsigned long long>(ctx->reenter_fuel_after));
      return 41;
    }
  }

  // 5. Bounds trap + TsfgTrapInfo + auto-reset recovery on next call
  {
    TsfgVal bad_idx = tsfg_val_i32(99);
    int32_t st = tsfg_module_call(mod, "testTrapBounds", &bad_idx, 1, &out);
    if (st != 2 || tsfg_rt_get_trap(eng) != TSFG_TRAP_BOUNDS) {
      std::fprintf(stderr, "[%s] expected bounds trap st=%d trap=%d\\n", tier, st, tsfg_rt_get_trap(eng));
      return 50;
    }
    TsfgTrapInfo info{};
    if (!tsfg_engine_get_last_trap_info(eng, &info) ||
        info.trap_code != TSFG_TRAP_BOUNDS ||
        std::strcmp(info.trap_name, "r01-t-bounds") != 0 ||
        std::strcmp(info.function_name, "testTrapBounds") != 0 ||
        std::strstr(info.message, "r01-t-bounds") == nullptr) {
      std::fprintf(stderr, "[%s] bad TsfgTrapInfo code=%d name='%s' fn='%s' msg='%s'\\n",
                   tier, info.trap_code,
                   info.trap_name ? info.trap_name : "(null)",
                   info.function_name ? info.function_name : "(null)",
                   info.message);
      return 51;
    }
    // Auto-reset on next top-level call without calling tsfg_rt_reset_call!
    TsfgVal ok_idx = tsfg_val_i32(1);
    st = tsfg_module_call(mod, "testTrapBounds", &ok_idx, 1, &out);
    if (st != 0 || tsfg_val_as_i32(out) != 22 || tsfg_engine_get_last_trap_info(eng, &info)) {
      std::fprintf(stderr, "[%s] auto-reset recovery failed st=%d val=%d\\n", tier, st, tsfg_val_as_i32(out));
      return 52;
    }
  }

  // 6. Explicit tsfg_rt_reset_call fuel budget compatibility (explicit_call_budget_armed)
  {
    tsfg_rt_reset_call(eng, 12u, 64u);
    TsfgVal big_iters = tsfg_val_i32(500);
    int32_t st = tsfg_module_call(mod, "testTrapFuel", &big_iters, 1, &out);
    if (st != 2 || tsfg_rt_get_trap(eng) != TSFG_TRAP_FUEL) {
      std::fprintf(stderr, "[%s] explicit fuel trap failed st=%d trap=%d\\n", tier, st, tsfg_rt_get_trap(eng));
      return 60;
    }
  }

  // 7. Exception formatting (string & Error object)
  {
    int32_t st = tsfg_module_call(mod, "testThrowString", nullptr, 0, &out);
    if (st != 1 || !tsfg_rt_has_exc(eng)) {
      std::fprintf(stderr, "[%s] testThrowString failed st=%d\\n", tier, st);
      return 70;
    }
    TsfgVal exc = tsfg_rt_take_exc(eng);
    size_t need = tsfg_rt_format_exception_utf8(eng, exc, nullptr, 0);
    std::string msg(need, '\\0');
    tsfg_rt_format_exception_utf8(eng, exc, reinterpret_cast<uint8_t*>(msg.data()), need);
    if (msg != "rc3-exc-\\xe4\\xbd\\xa0\\xe5\\xa5\\xbd") {
      std::fprintf(stderr, "[%s] string exc mismatch got='%s'\\n", tier, msg.c_str());
      return 71;
    }

    st = tsfg_module_call(mod, "testThrowError", nullptr, 0, &out);
    if (st != 1 || !tsfg_rt_has_exc(eng)) {
      std::fprintf(stderr, "[%s] testThrowError failed st=%d\\n", tier, st);
      return 72;
    }
    exc = tsfg_rt_take_exc(eng);
    char buf[128] = {0};
    size_t elen = tsfg_rt_format_exception_utf8(eng, exc, reinterpret_cast<uint8_t*>(buf), sizeof(buf));
    if (elen == 0 || std::strstr(buf, "rc3-boom") == nullptr) {
      std::fprintf(stderr, "[%s] Error exc mismatch got='%s'\\n", tier, buf);
      return 73;
    }
  }

  return 0;
}

int main(int argc, char** argv) {
  if (argc < 4) return 2;
  const char* tbc_path = argv[1];
  const char* dll_path = argv[2];
  const bool has_hot_desc = (std::atoi(argv[3]) != 0);

  // A. tsfg_runtime_get_host_api & tsfg_trap_code_name
  const TsfgHostApi* host_api = tsfg_runtime_get_host_api();
  if (!host_api || host_api->abi_version != TSFG_HOST_API_ABI_VERSION || host_api->struct_size != sizeof(TsfgHostApi)) {
    std::fprintf(stderr, "tsfg_runtime_get_host_api invalid\\n");
    return 1;
  }
  if (std::strcmp(tsfg_trap_code_name(TSFG_TRAP_NONE), "none") != 0 ||
      std::strcmp(tsfg_trap_code_name(TSFG_TRAP_BOUNDS), "r01-t-bounds") != 0 ||
      std::strcmp(tsfg_trap_code_name(TSFG_TRAP_FUEL), "r01-t-fuel") != 0) {
    std::fprintf(stderr, "tsfg_trap_code_name mismatch\\n");
    return 2;
  }

  // B. tsfg_val_helpers.h value boxing/unboxing & canonical NaN
  {
    TsfgVal vf32 = tsfg_val_f32(std::nanf("1"));
    TsfgVal vf64 = tsfg_val_f64(std::nan("1"));
    if (vf32.payload != TSFG_CANON_NAN_F32_BITS || vf64.payload != TSFG_CANON_NAN_F64_BITS) {
      std::fprintf(stderr, "canonical NaN mismatch\\n");
      return 3;
    }
    TsfgVal v2 = tsfg_val_vec2f(3.5f, -7.25f);
    TsfgVec2f u2 = tsfg_val_as_vec2f(v2);
    if (u2.x != 3.5f || u2.y != -7.25f) {
      std::fprintf(stderr, "Vec2f pack/unpack mismatch\\n");
      return 4;
    }
    if (tsfg_val_as_i32(tsfg_val_i32(-123)) != -123 ||
        tsfg_val_as_u64(tsfg_val_u64(0x1122334455667788ULL)) != 0x1122334455667788ULL ||
        !tsfg_val_as_bool(tsfg_val_bool(true)) ||
        tsfg_val_as_bool(tsfg_val_undef())) {
      std::fprintf(stderr, "scalar helpers mismatch\\n");
      return 5;
    }
  }

  // C. VM .tbc full suite
  {
    TsfgEngineHandle eng = tsfg_engine_create(8u * 1024u * 1024u, 64u * 1024u, 1u);
    if (!eng) return 6;
    HostCtx ctx{};
    tsfg_engine_set_user_data(eng, &ctx);
    tsfg_engine_set_call_budget(eng, 200000u, 64u);
    tsfg_rt_register_host_fn(eng, "rc3_host_echo", &host_echo_cb);
    tsfg_rt_register_host_fn(eng, "rc3_host_read_scratch", &host_read_scratch_cb);
    tsfg_rt_register_host_fn(eng, "rc3_host_reenter", &host_reenter_cb);

    std::vector<uint8_t> tbc = read_file(tbc_path);
    TsfgModuleHandle mod = tsfg_engine_load_module_ex(eng, tbc.data(), tbc.size(), TSFG_LOAD_AUTO_INIT);
    if (!mod) { std::fprintf(stderr, "load_module_ex failed\\n"); return 7; }
    int rc = run_tier_suite("VM", eng, mod, &ctx, true);
    tsfg_engine_unload_module(eng, mod);
    tsfg_engine_destroy(eng);
    if (rc != 0) return rc;
  }

  // D. AOT hot-dll full suite + dual-engine refcount survival test
  {
    TsfgEngineHandle eng1 = tsfg_engine_create(8u * 1024u * 1024u, 64u * 1024u, 1u);
    TsfgEngineHandle eng2 = tsfg_engine_create(8u * 1024u * 1024u, 64u * 1024u, 1u);
    if (!eng1 || !eng2) return 8;
    HostCtx ctx1{};
    HostCtx ctx2{};
    tsfg_engine_set_user_data(eng1, &ctx1);
    tsfg_engine_set_user_data(eng2, &ctx2);
    tsfg_engine_set_call_budget(eng1, 200000u, 64u);
    tsfg_engine_set_call_budget(eng2, 200000u, 64u);
    tsfg_rt_register_host_fn(eng1, "rc3_host_echo", &host_echo_cb);
    tsfg_rt_register_host_fn(eng1, "rc3_host_read_scratch", &host_read_scratch_cb);
    tsfg_rt_register_host_fn(eng1, "rc3_host_reenter", &host_reenter_cb);
    tsfg_rt_register_host_fn(eng2, "rc3_host_echo", &host_echo_cb);
    tsfg_rt_register_host_fn(eng2, "rc3_host_read_scratch", &host_read_scratch_cb);
    tsfg_rt_register_host_fn(eng2, "rc3_host_reenter", &host_reenter_cb);

    TsfgModuleHandle mod1 = tsfg_engine_load_hot_library_ex(eng1, dll_path, TSFG_LOAD_AUTO_INIT);
    TsfgModuleHandle mod2 = tsfg_engine_load_hot_library_ex(eng2, dll_path, TSFG_LOAD_AUTO_INIT);
    if (!mod1 || !mod2) { std::fprintf(stderr, "load_hot_library_ex failed\\n"); return 9; }

    int rc1 = run_tier_suite("AOT-1", eng1, mod1, &ctx1, has_hot_desc);
    // Unload eng1 while eng2 is STILL live (verifies process-wide refcount mutex!)
    tsfg_engine_unload_module(eng1, mod1);
    tsfg_engine_destroy(eng1);
    if (rc1 != 0) {
      tsfg_engine_unload_module(eng2, mod2);
      tsfg_engine_destroy(eng2);
      return rc1;
    }

    int rc2 = run_tier_suite("AOT-2", eng2, mod2, &ctx2, has_hot_desc);
    tsfg_engine_unload_module(eng2, mod2);
    tsfg_engine_destroy(eng2);
    if (rc2 != 0) return rc2;
  }

  std::printf("{\\"status\\":\\"ok\\",\\"hasHotDesc\\":%s}\\n", has_hot_desc ? "true" : "false");
  return 0;
}
`;

    const cppPath = path.join(hostDir, 'rc3_host.cpp');
    const objPath = path.join(hostDir, 'rc3_host.obj');
    const exePath = path.join(hostDir, 'rc3_host.exe');
    await writeFile(cppPath, cppSource, 'utf8');

    const cc = spawnSync(
      CLANG_CL,
      [
        '/nologo',
        '/c',
        '/std:c++20',
        '/D_CRT_SECURE_NO_WARNINGS',
        '/EHsc',
        '/MD',
        '/O2',
        `/I${path.join(REPO_ROOT, 'include')}`,
        `/I${winSdk.msvcInclude}`,
        `/I${winSdk.ucrtInclude}`,
        `/I${winSdk.umInclude}`,
        `/I${winSdk.sharedInclude}`,
        `/Fo${objPath}`,
        cppPath,
      ],
      { cwd: hostDir, windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(cc.status, 0, `clang-cl rc3_host.cpp failed:\n${cc.stdout}\n${cc.stderr}`);

    const ld = spawnSync(
      LLD_LINK,
      [
        '/nologo',
        `/OUT:${exePath}`,
        `/LIBPATH:${winSdk.msvcLib}`,
        `/LIBPATH:${winSdk.ucrtLib}`,
        `/LIBPATH:${winSdk.umLib}`,
        objPath,
        runtimeLib,
        'msvcrt.lib',
        'ucrt.lib',
        'vcruntime.lib',
        'legacy_stdio_definitions.lib',
        'kernel32.lib',
        'advapi32.lib',
        'ntdll.lib',
      ],
      { cwd: hostDir, windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(ld.status, 0, `lld-link rc3_host.exe failed:\n${ld.stdout}\n${ld.stderr}`);

    const runRes = spawnSync(exePath, [suiteTbc, suiteHotDll, hasHotDesc ? '1' : '0'], {
      cwd: hostDir,
      windowsHide: true,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
    });
    assert.equal(runRes.status, 0, `rc3_host.exe failed (exit ${runRes.status}):\n${runRes.stdout}\n${runRes.stderr}`);
    const parsed = JSON.parse(runRes.stdout.trim());
    assert.equal(parsed.status, 'ok');
  } finally {
    try {
      await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    } catch (err) {
      if (!err || (err.code !== 'EBUSY' && err.code !== 'EPERM' && err.code !== 'ENOTEMPTY')) throw err;
    }
  }
});
