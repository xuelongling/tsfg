// SPDX-License-Identifier: MIT
// End-to-End Verification Suite for P1-6 `tsfgc bindgen` (C++ & C99 host header generator)
// and Binary SDK `include/tsfg_val_helpers.h` staging.
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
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
    'bindgen.zig',
    'cmd-release-audit.zig',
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

  const outDir = path.join(resolveTempDir('tsfg-rc3-bindgen-rt'), 'bin');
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
  assert.ok(existsSync(runtimeLib), `missing tsfg_runtime.lib at ${runtimeLib}`);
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

  const outDir = path.join(resolveTempDir('tsfg-rc3-bindgen-cli'), 'bin');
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
  assert.ok(existsSync(cliExe), `missing tsfgc.exe at ${cliExe}`);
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

// Realistic fixture modeled directly after `dong/packages/dong-ui/src/host.ts`
// (comments, decorators, hex/decimal/negative/float/bool constants, enum, all 20 dong_host_* fns, plus TS body code)
const DONG_HOST_FIXTURE_TS = `// SPDX-License-Identifier: MIT
/* Block comment containing fake declarations that MUST be ignored:
   export const FAKE_CONST: u32 = 999;
   declare function fake_comment_fn(x: i32): i32;
*/
export const CMD_DOM_SET_TEXT: u8 = 0x01;
export const CMD_DOM_SET_VALUE: u8 = 0x02;
export const CMD_DOM_REMOVE: u8 = 0x0A;
export const DONG_EV_MOD_TRUSTED: u32 = 32;
export const DONG_SENTINEL_NEG: i32 = -7;
export const DONG_DEFAULT_SCALE: f32 = 1.25;
export const DONG_FAST_PATH: bool = true;
export const DONG_BIT_FLAGS: u32 = 0b1010_0101;
export const DONG_OCT_MODE: u32 = 0o755;

export enum DongPropKind {
  TextContent = 0,
  Value,
  Attr = 0x02,
  ComputedStyle = 4,
}

// All 20 Dong host FFI functions
declare function dong_host_get_view(name: string): u32;
declare function dong_host_get_by_id(viewId: u32, id: string): u64;
declare function dong_host_query_selector(viewId: u32, rootId: u64, sel: string): u64;
declare function dong_host_query_selector_all(viewId: u32, rootId: u64, sel: string, outIds: u64[]): u32;
declare function dong_host_create_element(viewId: u32, tag: string): u64;
declare function dong_host_create_text(viewId: u32, text: string): u64;
declare function dong_host_clone_node(viewId: u32, nodeId: u64, deep: bool): u64;

declare function dong_host_get_str_prop(viewId: u32, nodeId: u64, propKind: u32, key: string): string;
declare function dong_host_get_bool_prop(viewId: u32, nodeId: u64, propKind: u32, key: string): bool;
declare function dong_host_get_metric(viewId: u32, nodeId: u64, metricId: u32): f64;
declare function dong_host_measure_text(viewId: u32, text: string, fontSize: f32, maxWidth: f32): Vec2f;
declare function dong_host_scene_add(viewId: u32, kind: u32, parentId: u32, name: string): u32;
declare function dong_host_fetch_start(viewId: u32, reqId: u32, url: string): void;

declare function dong_host_listen(viewId: u32, nodeId: u64, eventType: string, listenerId: u32): void;
declare function dong_host_unlisten(viewId: u32, nodeId: u64, eventType: string, listenerId: u32): void;
declare function dong_host_timer_set(viewId: u32, timerId: u32, delayMs: f64, repeat: bool): void;
declare function dong_host_timer_clear(viewId: u32, timerId: u32): void;
declare function dong_host_raf_request(viewId: u32, rafId: u32): void;

declare function dong_host_flush_cmds(viewId: u32, buf: u8[], byteLen: u32): u32;
declare function dong_host_flush_scratch(viewId: u32, buf: ReadScratchSpan<u8>, byteLen: u32): u32;

// Non-exported internal constants and body statements that bindgen MUST ignore cleanly
const INTERNAL_CAP: u32 = 1024;
let gCmdBuf: u8[] = [];

@no_alloc
@no_gc
@no_host_io
export function hostClearCmds(): void {
  const fake = "declare function fake_in_string(): void;";
  if (fake.length > 0) {
    return;
  }
}

export function runBindgenSuite(viewName: string, longText: string): i32 {
  const vid: u32 = dong_host_get_view(viewName);
  const root: u64 = dong_host_get_by_id(vid, "root");
  const item: u64 = dong_host_query_selector(vid, root, ".card");
  const created: u64 = dong_host_create_element(vid, "div");
  const txtNode: u64 = dong_host_create_text(vid, longText);
  const cloned: u64 = dong_host_clone_node(vid, created, true);

  const ids: u64[] = [];
  const cnt: u32 = dong_host_query_selector_all(vid, root, ".row", ids);
  let idSum: u64 = 0;
  for (let i: u32 = 0; i < toU32(ids.length); i = i + 1) {
    idSum = idSum + ids[i];
  }

  const propVal: string = dong_host_get_str_prop(vid, item, 0, "title");
  const isOk: bool = dong_host_get_bool_prop(vid, item, 1, "active");
  const metric: f64 = dong_host_get_metric(vid, item, 4);
  const sz: Vec2f = dong_host_measure_text(vid, "你好🚀", 16.0, 200.0);
  const sceneId: u32 = dong_host_scene_add(vid, 1, 0, "hud");
  dong_host_fetch_start(vid, 7, "https://example.invalid");
  dong_host_listen(vid, item, "click", 11);
  dong_host_unlisten(vid, item, "click", 11);
  dong_host_timer_set(vid, 3, 16.5, true);
  dong_host_timer_clear(vid, 3);
  dong_host_raf_request(vid, 9);

  const bytes: u8[] = [CMD_DOM_SET_TEXT, 10, 20, 30];
  const flushedCmds: u32 = dong_host_flush_cmds(vid, bytes, 4);

  let acc: i32 = toI32(vid) + toI32(root) + toI32(item) + toI32(created) + toI32(txtNode) + toI32(cloned);
  acc = acc + toI32(cnt) + toI32(idSum);
  acc = acc + toI32(stringView(propVal).byteLength);
  acc = acc + (isOk ? 100 : 0);
  acc = acc + toI32(metric);
  acc = acc + toI32(sz.x) + toI32(sz.y);
  acc = acc + toI32(sceneId) + toI32(flushedCmds);
  return acc;
}

@no_alloc
@no_gc
export function runZeroGcScratch(viewId: u32, a: u8, b: u8, c: u8): u32 {
  return withScratch((arena: ScratchArena): u32 => {
    const buf: ScratchSpan<u8> = arena.allocSpan<u8>(4);
    buf[0] = CMD_DOM_SET_TEXT;
    buf[1] = a;
    buf[2] = b;
    buf[3] = c;
    return dong_host_flush_scratch(viewId, buf, 4);
  });
}
`;

test('Bindgen CLI help, usage rejection, SDK packaging check, and deterministic C++/C codegen on 20-fn Dong host.ts', async () => {
  const tsfgcExe = ensureFreshTsfgcExe();
  const env = buildTsfgcEnv(null);

  // 1. CLI help documents bindgen
  const mainHelp = runTsfgc(tsfgcExe, ['help'], env);
  assert.equal(mainHelp.status, 0, mainHelp.stderr);
  assert.match(mainHelp.stdout, /bindgen --lang <c\|cpp\|zig\|rust>/);

  const bgHelp = runTsfgc(tsfgcExe, ['bindgen', '--help'], env);
  assert.equal(bgHelp.status, 0, bgHelp.stderr);
  assert.match(bgHelp.stdout, /--namespace/);
  assert.match(bgHelp.stdout, /--prefix/);
  assert.match(bgHelp.stdout, /--class/);

  // Invalid lang rejected with exit code 2
  const badLang = runTsfgc(tsfgcExe, ['bindgen', '--lang', 'python', '--input', 'a.ts', '--output', 'a.h'], env);
  assert.equal(badLang.status, 2);
  assert.match(badLang.stderr, /invalid --lang/);

  // 2. SDK packagers stage `include/tsfg_val_helpers.h`
  const winSdkPackager = readFileSync(path.join(REPO_ROOT, 'eng', 'build-windows-sdk.mjs'), 'utf8');
  const linSdkPackager = readFileSync(path.join(REPO_ROOT, 'eng', 'build-linux-sdk.mjs'), 'utf8');
  assert.ok(winSdkPackager.includes("'tsfg_val_helpers.h'"), 'build-windows-sdk.mjs must copy include/tsfg_val_helpers.h');
  assert.ok(linSdkPackager.includes("'tsfg_val_helpers.h'"), 'build-linux-sdk.mjs must copy include/tsfg_val_helpers.h');

  // 3. Parse realistic 20-function Dong host.ts and generate both C++ and C headers
  const workDir = path.join(resolveTempDir('tsfg-bindgen-gen'), `run-${process.pid}-${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const inTs = path.join(workDir, 'host.ts');
    const outCpp1 = path.join(workDir, 'dong_host_1.hpp');
    const outCpp2 = path.join(workDir, 'dong_host_2.hpp');
    const outC = path.join(workDir, 'dong_host.h');
    await writeFile(inTs, DONG_HOST_FIXTURE_TS, 'utf8');

    const rCpp1 = runTsfgc(
      tsfgcExe,
      [
        'bindgen',
        '--lang', 'cpp',
        '--input', inTs,
        '--output', outCpp1,
        '--namespace', 'dong::script',
        '--class', 'DongHostBindings',
      ],
      env,
    );
    assert.equal(rCpp1.status, 0, `bindgen cpp failed:\n${rCpp1.stdout}\n${rCpp1.stderr}`);
    const jCpp1 = JSON.parse(rCpp1.stdout.trim());
    assert.equal(jCpp1.status, 'ok');
    assert.equal(jCpp1.lang, 'cpp');
    assert.equal(jCpp1.constants, 9);
    assert.equal(jCpp1.enums, 1);
    assert.equal(jCpp1.functions, 20);

    const rCpp2 = runTsfgc(
      tsfgcExe,
      [
        'bindgen',
        '--lang', 'cpp',
        '--input', inTs,
        '--output', outCpp2,
        '--namespace', 'dong::script',
        '--class', 'DongHostBindings',
      ],
      env,
    );
    assert.equal(rCpp2.status, 0, rCpp2.stderr);

    const cppText1 = await readFile(outCpp1, 'utf8');
    const cppText2 = await readFile(outCpp2, 'utf8');
    assert.equal(cppText1, cppText2, 'bindgen C++ output must be byte-deterministic');
    assert.ok(!cppText1.includes('\r\n'), 'generated C++ header must use LF line endings');
    assert.ok(cppText1.startsWith('// SPDX-License-Identifier: MIT\n'));
    assert.ok(cppText1.includes('#include "tsfg_runtime.h"'));
    assert.ok(cppText1.includes('#include "tsfg_val_helpers.h"'));
    assert.ok(cppText1.includes('constexpr uint8_t CMD_DOM_SET_TEXT = 0x01u;'));
    assert.ok(cppText1.includes('constexpr int32_t DONG_SENTINEL_NEG = -7;'));
    assert.ok(cppText1.includes('constexpr float DONG_DEFAULT_SCALE = 1.25f;'));
    assert.ok(cppText1.includes('constexpr bool DONG_FAST_PATH = true;'));
    assert.ok(cppText1.includes('constexpr uint32_t DONG_BIT_FLAGS = 0xa5u;'));
    assert.ok(cppText1.includes('constexpr uint32_t DONG_OCT_MODE = 493u;'));
    assert.ok(!cppText1.includes('0b1010'), 'generated C++ header must not emit raw 0b literals');
    assert.ok(!cppText1.includes('0o755'), 'generated C++ header must not emit raw 0o literals');
    assert.ok(cppText1.includes('args != nullptr && argc >'));
    assert.ok(cppText1.includes('constexpr int32_t ComputedStyle = 4;'));
    assert.ok(cppText1.includes('static constexpr uint32_t kFunctionCount = 20u;'));
    assert.ok(cppText1.includes('tsfg_engine_get_user_data(eng)'));
    assert.ok(cppText1.includes('tsfg_rt_alloc_string_utf8'));
    assert.ok(cppText1.includes('tsfg_rt_string_copy_utf8_lossy'));
    assert.ok(cppText1.includes('tsfg_rt_scratch_span_bytes'));
    assert.ok(cppText1.includes('tsfg_rt_byte_array_data'));
    assert.ok(cppText1.includes('tsfg_rt_array_copy_u8'));
    assert.ok(!cppText1.includes('FAKE_CONST'));
    assert.ok(!cppText1.includes('fake_comment_fn'));
    assert.ok(!cppText1.includes('fake_in_string'));
    assert.ok(!cppText1.includes('INTERNAL_CAP'));

    const rC = runTsfgc(
      tsfgcExe,
      [
        'bindgen',
        '--lang', 'c',
        '--input', inTs,
        '--output', outC,
        '--prefix', 'dong',
      ],
      env,
    );
    assert.equal(rC.status, 0, `bindgen c failed:\n${rC.stdout}\n${rC.stderr}`);
    const jC = JSON.parse(rC.stdout.trim());
    assert.equal(jC.status, 'ok');
    assert.equal(jC.lang, 'c');
    assert.equal(jC.functions, 20);

    const cText = await readFile(outC, 'utf8');
    assert.ok(!cText.includes('\r\n'), 'generated C header must use LF line endings');
    assert.ok(cText.startsWith('/* SPDX-License-Identifier: MIT */\n'));
    assert.ok(cText.includes('typedef struct DongHostVtable'));
    assert.ok(cText.includes('typedef struct DongHostContext'));
    assert.ok(!cText.includes('_g_host_vtable'), 'generated C header must not emit global mutable vtable state');
    assert.ok(cText.includes('dong_register_host_vtable(TsfgEngineHandle eng, DongHostContext* ctx)'));
    assert.ok(cText.includes('args != NULL && argc >'));
    assert.ok(cText.includes('TSFG_TRAP_OOM'));
    assert.ok(!cText.includes('0b1010'), 'generated C header must not emit raw 0b literals');
    assert.ok(!cText.includes('0o755'), 'generated C header must not emit raw 0o literals');
    assert.ok(cText.includes('#define DONG_HOST_FN_COUNT 20u'));
    assert.ok(cText.includes('DongPropKind_ComputedStyle = 4'));
  } finally {
    try {
      await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    } catch {
      // Ignore transient Windows DLL handle release race on temp cleanup.
    }
  }
});

test('Bindgen E2E: Real C++20 & C99 Host Harnesses Compiled Against Generated Headers + tsfg_runtime.lib (VM .tbc AND AOT hot-dll)', async () => {
  const { runtimeLib } = ensureFreshRuntimeArtifacts();
  const tsfgcExe = ensureFreshTsfgcExe();
  const env = buildTsfgcEnv(runtimeLib);
  const winSdk = resolveWindowsSdkPaths();
  assert.ok(winSdk, 'Windows SDK / MSVC paths required for C/C++ harness compilation');
  assert.ok(existsSync(path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h')), 'include/tsfg_val_helpers.h must exist');

  const workDir = path.join(resolveTempDir('tsfg-bindgen-e2e'), `run-${process.pid}-${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const tsPath = path.join(workDir, 'host_bridge.ts');
    const tbcPath = path.join(workDir, 'host_bridge.tbc');
    const hotDllPath = path.join(workDir, 'host_bridge.dll');
    const cppHdrPath = path.join(workDir, 'dong_host_bindings.hpp');
    const cHdrPath = path.join(workDir, 'dong_host_bindings.h');
    await writeFile(tsPath, DONG_HOST_FIXTURE_TS, 'utf8');

    // 1. Generate both C++ and C99 headers directly from the real `.ts` module
    const genCpp = runTsfgc(
      tsfgcExe,
      [
        'bindgen',
        '--lang', 'cpp',
        '--input', tsPath,
        '--output', cppHdrPath,
        '--namespace', 'dong::script',
        '--class', 'DongHostBindings',
      ],
      env,
    );
    assert.equal(genCpp.status, 0, `bindgen cpp failed:\n${genCpp.stdout}\n${genCpp.stderr}`);

    const genC = runTsfgc(
      tsfgcExe,
      ['bindgen', '--lang', 'c', '--input', tsPath, '--output', cHdrPath, '--prefix', 'dong'],
      env,
    );
    assert.equal(genC.status, 0, `bindgen c failed:\n${genC.stdout}\n${genC.stderr}`);

    // 2. Compile TS module to BOTH VM `.tbc` and AOT `hot-dll`
    const emitTbc = runTsfgc(tsfgcExe, ['--ts', tsPath, '--emit', 'r05-bytecode', '--out', tbcPath], env);
    assert.equal(emitTbc.status, 0, `emit .tbc failed:\n${emitTbc.stdout}\n${emitTbc.stderr}`);
    assert.ok(existsSync(tbcPath));

    const emitAot = runTsfgc(
      tsfgcExe,
      [
        'aot',
        tsPath,
        '--mode', 'hot-dll',
        '--profile', 'release',
        '--entries', 'runBindgenSuite,runZeroGcScratch',
        '--out', hotDllPath,
      ],
      env,
    );
    assert.equal(emitAot.status, 0, `aot hot-dll failed:\n${emitAot.stdout}\n${emitAot.stderr}`);
    assert.ok(existsSync(hotDllPath));

    // 3. Compile & link real C++20 host executable using generated `dong_host_bindings.hpp`
    const cppSource = `// SPDX-License-Identifier: MIT
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <string_view>
#include <vector>

#include "dong_host_bindings.hpp"

using namespace dong::script;

struct MockDongHost {
    TsfgEngineHandle eng = nullptr;
    uint32_t void_calls = 0;
    uint32_t last_long_text_len = 0;
    std::string last_view_name;

    uint32_t dong_host_get_view(std::string_view name) {
        last_view_name.assign(name.data(), name.size());
        return static_cast<uint32_t>(name.size()); // UTF-8 byte length
    }
    uint64_t dong_host_get_by_id(uint32_t viewId, std::string_view id) {
        return static_cast<uint64_t>(viewId) + static_cast<uint64_t>(id.size());
    }
    uint64_t dong_host_query_selector(uint32_t viewId, uint64_t rootId, std::string_view sel) {
        return rootId + static_cast<uint64_t>(sel.size()) + viewId;
    }
    uint32_t dong_host_query_selector_all(uint32_t viewId, uint64_t rootId, std::string_view sel, void* outIds) {
        (void)viewId; (void)rootId; (void)sel;
        if (outIds) {
            tsfg_rt_array_push(eng, outIds, tsfg_val_u64(100u));
            tsfg_rt_array_push(eng, outIds, tsfg_val_u64(250u));
        }
        return 2u;
    }
    uint64_t dong_host_create_element(uint32_t viewId, std::string_view tag) {
        return 10u + viewId + tag.size();
    }
    uint64_t dong_host_create_text(uint32_t viewId, std::string_view text) {
        (void)viewId;
        last_long_text_len = static_cast<uint32_t>(text.size());
        return text.size();
    }
    uint64_t dong_host_clone_node(uint32_t viewId, uint64_t nodeId, bool deep) {
        (void)viewId;
        return nodeId + (deep ? 5u : 1u);
    }
    std::string dong_host_get_str_prop(uint32_t viewId, uint64_t nodeId, uint32_t propKind, std::string_view key) {
        (void)viewId; (void)nodeId; (void)propKind;
        std::string res = "prop:";
        res.append(key.data(), key.size());
        res.append("🚀");
        return res;
    }
    bool dong_host_get_bool_prop(uint32_t viewId, uint64_t nodeId, uint32_t propKind, std::string_view key) {
        (void)viewId; (void)nodeId;
        return propKind == 1u && key == "active";
    }
    double dong_host_get_metric(uint32_t viewId, uint64_t nodeId, uint32_t metricId) {
        (void)viewId; (void)nodeId;
        return static_cast<double>(metricId) * 10.5;
    }
    Vec2f dong_host_measure_text(uint32_t viewId, std::string_view text, float fontSize, float maxWidth) {
        (void)viewId; (void)maxWidth;
        return Vec2f{ static_cast<float>(text.size()) * 2.0f, fontSize };
    }
    uint32_t dong_host_scene_add(uint32_t viewId, uint32_t kind, uint32_t parentId, std::string_view name) {
        return viewId + kind + parentId + static_cast<uint32_t>(name.size());
    }
    void dong_host_fetch_start(uint32_t viewId, uint32_t reqId, std::string_view url) {
        (void)viewId; (void)reqId; (void)url;
        void_calls++;
    }
    void dong_host_listen(uint32_t viewId, uint64_t nodeId, std::string_view eventType, uint32_t listenerId) {
        (void)viewId; (void)nodeId; (void)eventType; (void)listenerId;
        void_calls++;
    }
    void dong_host_unlisten(uint32_t viewId, uint64_t nodeId, std::string_view eventType, uint32_t listenerId) {
        (void)viewId; (void)nodeId; (void)eventType; (void)listenerId;
        void_calls++;
    }
    void dong_host_timer_set(uint32_t viewId, uint32_t timerId, double delayMs, bool repeat) {
        (void)viewId; (void)timerId;
        if (delayMs > 16.0 && repeat) void_calls++;
    }
    void dong_host_timer_clear(uint32_t viewId, uint32_t timerId) {
        (void)viewId; (void)timerId;
        void_calls++;
    }
    void dong_host_raf_request(uint32_t viewId, uint32_t rafId) {
        (void)viewId; (void)rafId;
        void_calls++;
    }
    uint32_t dong_host_flush_cmds(uint32_t viewId, ByteSlice buf, uint32_t byteLen) {
        (void)viewId;
        uint32_t n = byteLen < buf.len ? byteLen : buf.len;
        uint32_t sum = 0;
        for (uint32_t i = 0; i < n; i++) sum += buf.data[i];
        return sum;
    }
    uint32_t dong_host_flush_scratch(uint32_t viewId, ByteSlice buf, uint32_t byteLen) {
        (void)viewId;
        uint32_t n = byteLen < buf.len ? byteLen : buf.len;
        uint32_t sum = 0;
        for (uint32_t i = 0; i < n; i++) sum += buf.data[i];
        return sum;
    }
};

static std::vector<uint8_t> readAll(const char* p) {
    FILE* f = std::fopen(p, "rb");
    if (!f) return {};
    std::fseek(f, 0, SEEK_END);
    long sz = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    std::vector<uint8_t> out(static_cast<size_t>(sz));
    if (sz > 0) std::fread(out.data(), 1, out.size(), f);
    std::fclose(f);
    return out;
}

int main(int argc, char** argv) {
    if (argc < 3) return 1;
    static_assert(CMD_DOM_SET_TEXT == 0x01u, "const mismatch");
    static_assert(DONG_SENTINEL_NEG == -7, "neg const mismatch");
    static_assert(DongPropKind::ComputedStyle == 4, "enum mismatch");
    static_assert(DongHostBindings<MockDongHost>::kFunctionCount == 20u, "fn count mismatch");

    TsfgEngineHandle eng = tsfg_engine_create(16u * 1024u * 1024u, 1024u * 1024u, 1u);
    if (!eng) return 10;

    MockDongHost host;
    host.eng = eng;
    tsfg_engine_set_user_data(eng, &host);
    if (!DongHostBindings<MockDongHost>::registerAll(eng)) return 11;

    auto tbc = readAll(argv[1]);
    if (tbc.empty()) return 12;
    TsfgModuleHandle vmMod = tsfg_engine_load_module_ex(eng, tbc.data(), tbc.size(), TSFG_LOAD_AUTO_INIT);
    if (!vmMod) return 13;

    TsfgModuleHandle aotMod = tsfg_engine_load_hot_library_ex(eng, argv[2], TSFG_LOAD_AUTO_INIT);
    if (!aotMod) return 14;

    const std::string viewName = "主视图🚀"; // 13 UTF-8 bytes
    const std::string longText(320, 'X');     // > 256B stack buffer -> tests heap fallback!
    TsfgVal args[2] = {
        tsfg_val_string(tsfg_rt_alloc_string_utf8(eng, reinterpret_cast<const uint8_t*>(viewName.data()), static_cast<uint32_t>(viewName.size()))),
        tsfg_val_string(tsfg_rt_alloc_string_utf8(eng, reinterpret_cast<const uint8_t*>(longText.data()), static_cast<uint32_t>(longText.size()))),
    };

    host.void_calls = 0;
    TsfgVal vmOut = tsfg_val_undef();
    int32_t vmRc = tsfg_module_call(vmMod, "runBindgenSuite", args, 2u, &vmOut);
    uint32_t vmVoidCalls = host.void_calls;
    uint32_t vmLongLen = host.last_long_text_len;
    int32_t vmViewMatch = (host.last_view_name == viewName) ? 1 : 0;

    host.void_calls = 0;
    host.last_view_name.clear();
    host.last_long_text_len = 0;
    TsfgVal aotOut = tsfg_val_undef();
    int32_t aotRc = tsfg_module_call(aotMod, "runBindgenSuite", args, 2u, &aotOut);
    uint32_t aotVoidCalls = host.void_calls;
    uint32_t aotLongLen = host.last_long_text_len;
    int32_t aotViewMatch = (host.last_view_name == viewName) ? 1 : 0;

    // Zero-GC ReadScratchSpan<u8> test in BOTH VM and AOT
    TsfgVal sArgs[4] = { tsfg_val_u32(1u), tsfg_val_u32(10u), tsfg_val_u32(20u), tsfg_val_u32(30u) };
    TsfgVal vmScratchOut = tsfg_val_undef();
    uint64_t gcBeforeVm = tsfg_rt_gc_alloc_count(eng);
    int32_t vmScratchRc = tsfg_module_call(vmMod, "runZeroGcScratch", sArgs, 4u, &vmScratchOut);
    uint64_t gcDeltaVm = tsfg_rt_gc_alloc_count(eng) - gcBeforeVm;

    TsfgVal aotScratchOut = tsfg_val_undef();
    uint64_t gcBeforeAot = tsfg_rt_gc_alloc_count(eng);
    int32_t aotScratchRc = tsfg_module_call(aotMod, "runZeroGcScratch", sArgs, 4u, &aotScratchOut);
    uint64_t gcDeltaAot = tsfg_rt_gc_alloc_count(eng) - gcBeforeAot;

    std::printf(
        "{\\"vmRc\\":%d,\\"vmVal\\":%d,\\"vmVoid\\":%u,\\"vmLong\\":%u,\\"vmViewOk\\":%d,"
        "\\"aotRc\\":%d,\\"aotVal\\":%d,\\"aotVoid\\":%u,\\"aotLong\\":%u,\\"aotViewOk\\":%d,"
        "\\"vmScratchRc\\":%d,\\"vmScratchVal\\":%u,\\"vmScratchGc\\":%llu,"
        "\\"aotScratchRc\\":%d,\\"aotScratchVal\\":%u,\\"aotScratchGc\\":%llu}\\n",
        vmRc, tsfg_val_as_i32(vmOut), vmVoidCalls, vmLongLen, vmViewMatch,
        aotRc, tsfg_val_as_i32(aotOut), aotVoidCalls, aotLongLen, aotViewMatch,
        vmScratchRc, tsfg_val_as_u32(vmScratchOut), static_cast<unsigned long long>(gcDeltaVm),
        aotScratchRc, tsfg_val_as_u32(aotScratchOut), static_cast<unsigned long long>(gcDeltaAot)
    );
    tsfg_engine_unload_module(eng, aotMod);
    tsfg_engine_unload_module(eng, vmMod);
    tsfg_engine_destroy(eng);
    return 0;
}
`;
    const cppPath = path.join(workDir, 'bindgen_cpp_harness.cpp');
    const cppObj = path.join(workDir, 'bindgen_cpp_harness.obj');
    const cppExe = path.join(workDir, 'bindgen_cpp_harness.exe');
    await writeFile(cppPath, cppSource, 'utf8');

    const ccCpp = spawnSync(
      CLANG_CL,
      [
        '/c',
        '/O2',
        '/MT',
        '/EHsc',
        '/std:c++20',
        `/I${workDir}`,
        `/I${path.join(REPO_ROOT, 'include')}`,
        `/I${winSdk.msvcInc}`,
        `/I${winSdk.ucrtInc}`,
        `/I${winSdk.umInc}`,
        `/I${winSdk.sharedInc}`,
        cppPath,
        `/Fo${cppObj}`,
      ],
      { windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(ccCpp.status, 0, `clang-cl C++ harness failed:\n${ccCpp.stdout}\n${ccCpp.stderr}`);

    const ldCpp = spawnSync(
      LLD_LINK,
      [
        `/OUT:${cppExe}`,
        '/MACHINE:X64',
        '/NODEFAULTLIB',
        `/LIBPATH:${winSdk.msvcLib}`,
        `/LIBPATH:${winSdk.ucrtLib}`,
        `/LIBPATH:${winSdk.umLib}`,
        cppObj,
        runtimeLib,
        'libcmt.lib',
        'libcpmt.lib',
        'libvcruntime.lib',
        'libucrt.lib',
        'kernel32.lib',
        'ntdll.lib',
      ],
      { windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(ldCpp.status, 0, `lld-link C++ harness failed:\n${ldCpp.stdout}\n${ldCpp.stderr}`);

    const runCpp = spawnSync(cppExe, [tbcPath, hotDllPath], {
      windowsHide: true,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
    });
    assert.equal(runCpp.status, 0, `bindgen_cpp_harness.exe exited ${runCpp.status}:\n${runCpp.stdout}\n${runCpp.stderr}`);
    const out = JSON.parse(runCpp.stdout.trim());
    const dump = JSON.stringify(out);
    assert.equal(out.vmRc, 0, dump);
    assert.equal(out.aotRc, 0, dump);
    assert.equal(out.vmVal, out.aotVal, `VM and AOT results must match identically: ${dump}`);
    assert.ok(out.vmVal > 900, `expected full suite checksum > 900: ${dump}`);
    assert.equal(out.vmVoid, 6, dump);
    assert.equal(out.aotVoid, 6, dump);
    assert.equal(out.vmLong, 320, dump);
    assert.equal(out.aotLong, 320, dump);
    assert.equal(out.vmViewOk, 1, dump);
    assert.equal(out.aotViewOk, 1, dump);
    assert.equal(out.vmScratchRc, 0, dump);
    assert.equal(out.aotScratchRc, 0, dump);
    assert.equal(out.vmScratchVal, 61, dump); // 0x01 + 10 + 20 + 30
    assert.equal(out.aotScratchVal, 61, dump);
    assert.equal(out.vmScratchGc, 0, `VM ReadScratchSpan<u8> must perform 0 GenGc allocs: ${dump}`);
    assert.equal(out.aotScratchGc, 0, `AOT ReadScratchSpan<u8> must perform 0 GenGc allocs: ${dump}`);

    // 4. Compile & run strict C99/C11 host binary against generated `dong_host_bindings.h`
    const cSource = `/* SPDX-License-Identifier: MIT */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "dong_host_bindings.h"

typedef struct CHostState {
    uint32_t scratch_calls;
} CHostState;

static uint32_t c_flush_scratch(void* user_data, uint32_t viewId, DongByteSlice buf, uint32_t byteLen) {
    CHostState* st = (CHostState*)user_data;
    if (st) st->scratch_calls++;
    uint32_t n = byteLen < buf.len ? byteLen : buf.len;
    uint32_t sum = viewId;
    for (uint32_t i = 0; i < n; i++) sum += buf.data[i];
    return sum;
}

static uint8_t* read_file_bytes(const char* p, size_t* out_len) {
    FILE* f = fopen(p, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t* buf = (uint8_t*)malloc((size_t)sz);
    if (buf && sz > 0) fread(buf, 1, (size_t)sz, f);
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

int main(int argc, char** argv) {
    if (argc < 2) return 1;
    if (CMD_DOM_SET_TEXT != 0x01u || DONG_BIT_FLAGS != 0xa5u || DONG_OCT_MODE != 493u || DONG_HOST_FN_COUNT != 20u || DongPropKind_ComputedStyle != 4) return 2;

    TsfgEngineHandle eng = tsfg_engine_create(8u * 1024u * 1024u, 512u * 1024u, 1u);
    if (!eng) return 10;

    CHostState st = { 0u };
    DongHostVtable vt;
    memset(&vt, 0, sizeof(vt));
    vt.dong_host_flush_scratch = c_flush_scratch;
    DongHostContext ctx = { &vt, &st };
    if (dong_register_host_vtable(eng, &ctx) != 0) return 11;

    size_t len = 0;
    uint8_t* bytes = read_file_bytes(argv[1], &len);
    if (!bytes) return 12;
    TsfgModuleHandle mod = tsfg_engine_load_module_ex(eng, bytes, len, TSFG_LOAD_AUTO_INIT);
    free(bytes);
    if (!mod) return 13;

    TsfgVal args[4] = { tsfg_val_u32(7u), tsfg_val_u32(2u), tsfg_val_u32(3u), tsfg_val_u32(4u) };
    TsfgVal out = tsfg_val_undef();
    uint64_t gc0 = tsfg_rt_gc_alloc_count(eng);
    int32_t rc = tsfg_module_call(mod, "runZeroGcScratch", args, 4u, &out);
    uint64_t gcDelta = tsfg_rt_gc_alloc_count(eng) - gc0;

    printf("{\\"rc\\":%d,\\"val\\":%u,\\"calls\\":%u,\\"gc\\":%llu}\\n",
        rc, tsfg_val_as_u32(out), st.scratch_calls, (unsigned long long)gcDelta);
    tsfg_engine_unload_module(eng, mod);
    tsfg_engine_destroy(eng);
    return 0;
}
`;
    const cPath = path.join(workDir, 'bindgen_c_harness.c');
    const cObj = path.join(workDir, 'bindgen_c_harness.obj');
    const cExe = path.join(workDir, 'bindgen_c_harness.exe');
    await writeFile(cPath, cSource, 'utf8');

    const ccC = spawnSync(
      CLANG_CL,
      [
        '/c',
        '/O2',
        '/MT',
        '/std:c11',
        `/I${workDir}`,
        `/I${path.join(REPO_ROOT, 'include')}`,
        `/I${winSdk.msvcInc}`,
        `/I${winSdk.ucrtInc}`,
        `/I${winSdk.umInc}`,
        `/I${winSdk.sharedInc}`,
        cPath,
        `/Fo${cObj}`,
      ],
      { windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(ccC.status, 0, `clang-cl C99/C11 harness failed:\n${ccC.stdout}\n${ccC.stderr}`);

    const ldC = spawnSync(
      LLD_LINK,
      [
        `/OUT:${cExe}`,
        '/MACHINE:X64',
        '/NODEFAULTLIB',
        `/LIBPATH:${winSdk.msvcLib}`,
        `/LIBPATH:${winSdk.ucrtLib}`,
        `/LIBPATH:${winSdk.umLib}`,
        cObj,
        runtimeLib,
        'libcmt.lib',
        'libvcruntime.lib',
        'libucrt.lib',
        'kernel32.lib',
        'ntdll.lib',
      ],
      { windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(ldC.status, 0, `lld-link C99/C11 harness failed:\n${ldC.stdout}\n${ldC.stderr}`);

    const runC = spawnSync(cExe, [tbcPath], {
      windowsHide: true,
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
    });
    assert.equal(runC.status, 0, `bindgen_c_harness.exe exited ${runC.status}:\n${runC.stdout}\n${runC.stderr}`);
    const cOut = JSON.parse(runC.stdout.trim());
    assert.equal(cOut.rc, 0, JSON.stringify(cOut));
    assert.equal(cOut.val, 17, JSON.stringify(cOut)); // viewId(7) + CMD_DOM_SET_TEXT(1) + 2 + 3 + 4
    assert.equal(cOut.calls, 1, JSON.stringify(cOut));
    assert.equal(cOut.gc, 0, JSON.stringify(cOut));
  } finally {
    try {
      await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    } catch {
      // Ignore transient Windows DLL handle release race on temp cleanup.
    }
  }
});
