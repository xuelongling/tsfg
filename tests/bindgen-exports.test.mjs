// SPDX-License-Identifier: MIT
// End-to-End Verification Suite for P3 2.1: Bidirectional `tsfgc bindgen --exports`
// (C++20 `ScriptExports` + C99 `<Prefix>ScriptExports` + flat value struct views across VM & AOT).
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  resolveClangClExe,
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveLldLinkExe,
  resolveLockedClosureDir,
  resolveRuntimeLib,
  resolveTempDir,
  resolveWindowsSdkPaths,
  resolveZigExe,
} from '../compiler/tsfg-paths.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..');

function resolveLinuxBinDir() {
  const candidates = [
    process.env.TSFG_LINUX_BUILD_DIR,
    path.join(os.homedir(), '.local', 'tsfg-build', 'linux-x64'),
    path.join(REPO_ROOT, 'bin'),
  ].filter(Boolean);
  for (const dir of candidates) {
    if (existsSync(path.join(dir, 'tsfgc')) && existsSync(path.join(dir, 'libtsfg_runtime.a'))) {
      return dir;
    }
  }
  return null;
}

function resolveWindowsBinaries() {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const tsfgc = [
    process.env.TSFGC_EXE,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin', 'tsfgc.exe') : null,
    path.join(buildRoot, 'tsfgc', 'tsfgc.exe'),
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin', 'tsfgc.exe'),
  ].filter(Boolean).find((p) => existsSync(p));
  assert.ok(tsfgc, 'Windows tsfgc.exe not found (set TSFGC_EXE or build tooling/tsfgc)');

  const runtimeLib = [
    process.env.TSFG_RUNTIME_LIB,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'lib', 'tsfg_runtime.lib') : null,
    resolveRuntimeLib(),
    path.join(buildRoot, 'runtime', 'tsfg_runtime.lib'),
  ].filter(Boolean).find((p) => existsSync(p));
  assert.ok(runtimeLib, 'Windows tsfg_runtime.lib not found (set TSFG_RUNTIME_LIB or build runtime)');

  const coreDll = [
    process.env.TSFG_CORE_IR_DLL,
    process.env.TSFG_CORE_IR_LIB,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin', 'tsfg_core_ir.dll') : null,
    path.join(buildRoot, 'mlir-sdk', 'bin', 'tsfg_core_ir.dll'),
    path.join(buildRoot, 'core-ir-unified', 'bin', 'tsfg_core_ir.dll'),
  ].filter(Boolean).find((p) => existsSync(p));
  const feExe = resolveFrontendExe();
  const coreExe = resolveCoreIrExe();
  const zigExe = resolveZigExe();
  const clangCl = resolveClangClExe();
  const lldLink = resolveLldLinkExe();
  const winSdk = resolveWindowsSdkPaths();
  const closureDir = resolveLockedClosureDir();
  assert.ok(clangCl && existsSync(clangCl), 'clang-cl.exe not found');
  assert.ok(lldLink && existsSync(lldLink), 'lld-link.exe not found');
  assert.ok(winSdk, 'Windows SDK / MSVC paths not found');

  return {
    isWindows: true,
    tsfgc,
    runtimeLib,
    hotExt: '.dll',
    hotMode: 'hot-dll',
    clangCl,
    lldLink,
    winSdk,
    env: {
      ...process.env,
      TSFG_BUILD_ROOT: buildRoot,
      ...(feExe && existsSync(feExe) ? { TSFG_FRONTEND_EXE: feExe } : {}),
      ...(coreDll ? { TSFG_CORE_IR_DLL: coreDll, TSFG_CORE_IR_LIB: coreDll } : {}),
      ...(coreExe && existsSync(coreExe) ? { TSFG_CORE_IR_EXE: coreExe } : {}),
      TSFG_RUNTIME_LIB: runtimeLib,
      ...(zigExe && existsSync(zigExe) ? { TSFG_LOCKED_ZIG: zigExe } : {}),
      TSFG_LLD_LINK: lldLink,
      TSFG_LOCKED_LLVM: path.dirname(lldLink),
      ...(closureDir ? { TSFG_CACHE_DIR: path.resolve(closureDir, '..', '..', '..') } : {}),
      TSFG_TEMP_DIR: resolveTempDir(),
    },
  };
}

function resolveBinaries() {
  if (process.platform === 'linux') {
    const dir = resolveLinuxBinDir();
    assert.ok(dir, 'Linux build dir with tsfgc and libtsfg_runtime.a not found (set TSFG_LINUX_BUILD_DIR)');
    return {
      isWindows: false,
      isLinux: true,
      binDir: dir,
      tsfgc: path.join(dir, 'tsfgc'),
      runtimeLib: path.join(dir, 'libtsfg_runtime.a'),
      hotExt: '.so',
      hotMode: 'hot-so',
      env: {
        ...process.env,
        TSFG_FRONTEND_EXE: path.join(dir, 'tsfg-frontend'),
        TSFG_CORE_IR_LIB: path.join(dir, 'libtsfg_core_ir.so'),
        TSFG_CORE_IR_EXE: path.join(dir, 'tsfg-core-ir'),
        TSFG_RUNTIME_LIB: path.join(dir, 'libtsfg_runtime.a'),
        LD_LIBRARY_PATH: `${dir}:${process.env.LD_LIBRARY_PATH ?? ''}`,
      },
    };
  }
  if (process.platform === 'win32') {
    return resolveWindowsBinaries();
  }
  throw new Error(`Unsupported platform for bindgen-exports.test.mjs: ${process.platform}`);
}

function compileAndLinkHost(bins, workDir, { isCpp, srcPath, outExe, syntaxOnly = false }) {
  const incDir = path.join(REPO_ROOT, 'include');
  if (!bins.isWindows) {
    const compiler = isCpp ? 'g++' : 'gcc';
    const args = [
      isCpp ? '-std=c++20' : '-std=c11',
      '-O2',
      '-Wall',
      '-Wextra',
      '-Werror',
      ...(syntaxOnly ? ['-pedantic', '-fsyntax-only'] : []),
      `-I${incDir}`,
      `-I${workDir}`,
      srcPath,
      ...(syntaxOnly ? [] : [bins.runtimeLib, '-lpthread', '-ldl', '-lm', '-o', outExe]),
    ];
    return spawnSync(compiler, args, { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
  }

  const objPath = `${outExe}.obj`;
  const { winSdk } = bins;
  const ccArgs = [
    ...(syntaxOnly ? ['/Zs', '-Wpedantic'] : ['/c', `/Fo${objPath}`]),
    '/O2',
    '/MT',
    ...(isCpp ? ['/EHsc', '/std:c++20'] : ['/std:c11']),
    '/D_CRT_SECURE_NO_WARNINGS',
    '-Wall',
    '-Wextra',
    '-Wno-unused-function',
    '-Wno-unused-parameter',
    '-Wno-c++98-compat',
    '-Wno-c++98-compat-pedantic',
    '-Wno-padded',
    '-Wno-old-style-cast',
    '-Wno-unsafe-buffer-usage',
    '-Wno-declaration-after-statement',
    '-Wno-reserved-identifier',
    '-Wno-switch-enum',
    '-Wno-missing-prototypes',
    '-Wno-float-conversion',
    '-Wno-double-promotion',
    '-Wno-sign-conversion',
    '-Wno-implicit-int-conversion',
    '-Wno-extra-semi-stmt',
    '-Wno-covered-switch-default',
    '-Wno-cast-align',
    '-Wno-cast-qual',
    '-Wno-zero-as-null-pointer-constant',
    '-Wno-missing-field-initializers',
    `-I${workDir}`,
    `-I${incDir}`,
    `/imsvc${winSdk.msvcInc}`,
    `/imsvc${winSdk.ucrtInc}`,
    `/imsvc${winSdk.umInc}`,
    `/imsvc${winSdk.sharedInc}`,
    srcPath,
  ];
  const cc = spawnSync(bins.clangCl, ccArgs, {
    windowsHide: true,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
  });
  if (syntaxOnly || cc.status !== 0) return cc;

  const ldArgs = [
    `/OUT:${outExe}`,
    '/MACHINE:X64',
    '/NODEFAULTLIB',
    `/LIBPATH:${winSdk.msvcLib}`,
    `/LIBPATH:${winSdk.ucrtLib}`,
    `/LIBPATH:${winSdk.umLib}`,
    objPath,
    bins.runtimeLib,
    'libcmt.lib',
    ...(isCpp ? ['libcpmt.lib'] : []),
    'libvcruntime.lib',
    'libucrt.lib',
    'kernel32.lib',
    'ntdll.lib',
    'advapi32.lib',
    'bcrypt.lib',
    'ws2_32.lib',
  ];
  return spawnSync(bins.lldLink, ldArgs, {
    windowsHide: true,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
  });
}

const CONTRACT_AND_SCRIPT_TS = `// Bidirectional host/script contract with flat value structs
export interface InputEvent {
  targetId: u64;
  x: i32;
  y: i32;
  scale: f32;
  kind: string;
}

export type Point2D = {
  px: f32;
  py: f32;
};

export type NonAlphaAlias = {
  z: f32;
  a: i32;
  m: string;
};

export type NonAlphaOut = {
  z: f32;
  a: i32;
};

declare function host_record_event(ev: InputEvent, mult: i32): i32;
declare function host_format_tag(prefix: string, id: u32): string;

let gAcc: i32 = 0;

export function __demo_init(seed: i32): i32 {
  gAcc = seed;
  return gAcc;
}

export function __demo_on_input(ev: InputEvent, mult: i32): string {
  const score: i32 = host_record_event(ev, mult);
  gAcc = gAcc + score + ev.x + ev.y;
  const tag: string = host_format_tag(ev.kind, toU32(gAcc));
  return tag;
}

export function __demo_step(dt: f32): Point2D {
  const base: f32 = toF32(gAcc);
  return { px: base + dt, py: base * 2.0 + dt };
}

export function __demo_get_acc(): i32 {
  return gAcc;
}

export function __demo_non_alpha(obj: NonAlphaAlias, mod: i32, exp: i32): NonAlphaOut {
  const tag: string = host_format_tag(obj.m, toU32(obj.a));
  const nextA: i32 = obj.a + mod + exp + toI32(tag.length);
  return { z: obj.z + 1.5, a: nextA };
}

export function __demo_div(a: i32, b: i32): i32 {
  return a / b;
}
`;

const CPP_HOST_SRC = `#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <string_view>
#include <vector>

#include "bidi_cpp.hpp"

struct MyHost {
    int32_t event_calls = 0;
    uint64_t last_target_id = 0;
    std::string last_kind;
    float last_scale = 0.0f;

    int32_t host_record_event(const demo::ui::InputEvent& ev, int32_t mult) {
        event_calls += 1;
        last_target_id = ev.targetId;
        last_kind.assign(ev.kind.data(), ev.kind.size());
        last_scale = ev.scale;
        return static_cast<int32_t>((ev.x - ev.y) * mult + static_cast<int32_t>(ev.kind.size()));
    }

    std::string host_format_tag(std::string_view prefix, uint32_t id) {
        std::string out(prefix.data(), prefix.size());
        out += "#";
        out += std::to_string(id);
        return out;
    }
};

static std::vector<uint8_t> readAll(const char* path) {
    FILE* f = std::fopen(path, "rb");
    if (!f) return {};
    std::fseek(f, 0, SEEK_END);
    long sz = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    std::vector<uint8_t> buf(static_cast<size_t>(sz > 0 ? sz : 0));
    if (sz > 0 && std::fread(buf.data(), 1, buf.size(), f) != buf.size()) buf.clear();
    std::fclose(f);
    return buf;
}

static bool runTier(const char* tier_name, bool is_aot, const char* path) {
    TsfgEngineHandle eng = tsfg_engine_create(4 * 1024 * 1024, 64 * 1024, 1);
    if (!eng) return false;

    MyHost host{};
    tsfg_engine_set_user_data(eng, &host);
    if (!demo::ui::DemoHostBindings<MyHost>::registerAll(eng)) {
        std::fprintf(stderr, "[%s] registerAll failed\\n", tier_name);
        tsfg_engine_destroy(eng);
        return false;
    }

    TsfgModuleHandle mod = nullptr;
    if (is_aot) {
        mod = tsfg_engine_load_hot_library_ex(eng, path, TSFG_LOAD_AUTO_INIT);
    } else {
        auto bytes = readAll(path);
        if (bytes.empty()) {
            std::fprintf(stderr, "[%s] read .tbc failed\\n", tier_name);
            tsfg_engine_destroy(eng);
            return false;
        }
        mod = tsfg_engine_load_module_ex(eng, bytes.data(), bytes.size(), TSFG_LOAD_AUTO_INIT);
    }
    if (!mod) {
        std::fprintf(stderr, "[%s] module load failed\\n", tier_name);
        tsfg_engine_destroy(eng);
        return false;
    }

    demo::ui::DemoScriptExports exp{};
    if (!exp.bindAll(eng, mod)) {
        std::fprintf(stderr, "[%s] bindAll failed (bound=%u/%u)\\n", tier_name, exp.bound_count, exp.kExportCount);
        tsfg_engine_destroy(eng);
        return false;
    }

    int32_t init_res = exp.__demo_init(100);
    if (exp.last_status != 0 || init_res != 100) {
        std::fprintf(stderr, "[%s] __demo_init failed: status=%d res=%d\\n", tier_name, exp.last_status, init_res);
        tsfg_engine_destroy(eng);
        return false;
    }

    demo::ui::InputEvent ev{};
    ev.targetId = 9876543210ULL;
    ev.x = 30;
    ev.y = 10;
    ev.scale = 2.5f;
    ev.kind = "pointerdown";

    // score = (30 - 10) * 3 + 11 = 71; gAcc = 100 + 71 + 30 + 10 = 211
    std::string tag = exp.__demo_on_input(ev, 3);
    if (exp.last_status != 0 || tag != "pointerdown#211") {
        std::fprintf(stderr, "[%s] __demo_on_input mismatch: status=%d tag='%s'\\n", tier_name, exp.last_status, tag.c_str());
        tsfg_engine_destroy(eng);
        return false;
    }
    if (host.event_calls != 1 || host.last_target_id != 9876543210ULL ||
        host.last_kind != "pointerdown" || std::fabs(host.last_scale - 2.5f) > 1e-5f) {
        std::fprintf(stderr, "[%s] host struct fields mismatch\\n", tier_name);
        tsfg_engine_destroy(eng);
        return false;
    }

    demo::ui::Point2D pt = exp.__demo_step(4.5f);
    if (exp.last_status != 0 || std::fabs(pt.px - 215.5f) > 1e-4f || std::fabs(pt.py - 426.5f) > 1e-4f) {
        std::fprintf(stderr, "[%s] __demo_step mismatch: status=%d px=%f py=%f\\n", tier_name, exp.last_status, pt.px, pt.py);
        tsfg_engine_destroy(eng);
        return false;
    }

    // Non-alphabetical export type struct round-trip (verifies lexicographical slot order!)
    // host_format_tag("slot", 40) == "slot#40" (len 7) => nextA = 40 + 1 + 2 + 7 = 50
    demo::ui::NonAlphaAlias na_in{};
    na_in.z = 10.25f;
    na_in.a = 40;
    na_in.m = "slot";
    demo::ui::NonAlphaOut na_out = exp.__demo_non_alpha(na_in, 1, 2);
    if (exp.last_status != 0 || na_out.a != 50 || std::fabs(na_out.z - 11.75f) > 1e-4f) {
        std::fprintf(stderr, "[%s] __demo_non_alpha mismatch: status=%d a=%d z=%f\\n",
            tier_name, exp.last_status, na_out.a, na_out.z);
        tsfg_engine_destroy(eng);
        return false;
    }

    // Trap-then-recover: div by zero sets last_status==2; subsequent valid call MUST succeed with last_status==0!
    (void)exp.__demo_div(10, 0);
    if (exp.last_status != 2) {
        std::fprintf(stderr, "[%s] __demo_div(10,0) expected status=2, got %d\\n", tier_name, exp.last_status);
        tsfg_engine_destroy(eng);
        return false;
    }
    int32_t ok_div = exp.__demo_div(20, 4);
    if (exp.last_status != 0 || ok_div != 5) {
        std::fprintf(stderr, "[%s] recovery __demo_div(20,4) failed: status=%d res=%d\\n", tier_name, exp.last_status, ok_div);
        tsfg_engine_destroy(eng);
        return false;
    }

    // Stress loop across 64 calls with long strings to exercise GC rooting in ScopedShadowFrame
    std::string long_kind(320, 'k');
    for (int i = 0; i < 64; ++i) {
        demo::ui::InputEvent sev{};
        sev.targetId = static_cast<uint64_t>(i);
        sev.x = 2;
        sev.y = 1;
        sev.scale = 1.0f;
        sev.kind = long_kind;
        std::string r = exp.__demo_on_input(sev, 1);
        if (exp.last_status != 0 || r.size() < 322u || r.substr(0, 320) != long_kind) {
            std::fprintf(stderr, "[%s] stress iter %d failed\\n", tier_name, i);
            tsfg_engine_destroy(eng);
            return false;
        }
    }

    int32_t final_acc = exp.__demo_get_acc();
    // Each iter adds score=(2-1)*1+320=321 plus x+y=3 => 324 per iter * 64 = 20736; 211 + 20736 = 20947
    if (exp.last_status != 0 || final_acc != 20947) {
        std::fprintf(stderr, "[%s] final_acc mismatch: got=%d expected=20947\\n", tier_name, final_acc);
        tsfg_engine_destroy(eng);
        return false;
    }

    tsfg_engine_unload_module(eng, mod);
    tsfg_engine_destroy(eng);
    return true;
}

int main(int argc, char** argv) {
    if (argc < 3) return 2;
    if (!runTier("cpp-vm", false, argv[1])) return 1;
    if (!runTier("cpp-aot", true, argv[2])) return 1;
    std::printf("CPP_BIDI_OK\\n");
    return 0;
}
`;

const C_HOST_SRC = `#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bidi_c.h"

typedef struct CHostState {
    int32_t tag_bias;
    int32_t calls;
    uint64_t last_target;
    char tmp_tag[512];
} CHostState;

static int32_t cb_record_event(void* ud, const InputEvent* ev, int32_t mult) {
    CHostState* st = (CHostState*)ud;
    st->calls += 1;
    st->last_target = ev->targetId;
    return (ev->x - ev->y) * mult + (int32_t)ev->kind.len + st->tag_bias;
}

static DemoStrView cb_format_tag(void* ud, DemoStrView prefix, uint32_t id) {
    CHostState* st = (CHostState*)ud;
    int n = snprintf(st->tmp_tag, sizeof(st->tmp_tag), "%.*s#%u", (int)prefix.len, prefix.data ? prefix.data : "", id);
    DemoStrView out;
    out.data = st->tmp_tag;
    out.len = n > 0 ? (uint32_t)n : 0u;
    return out;
}

static uint8_t* read_all_file(const char* path, size_t* out_len) {
    FILE* f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0) { fclose(f); return NULL; }
    uint8_t* buf = (uint8_t*)malloc((size_t)sz);
    if (!buf) { fclose(f); return NULL; }
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) { free(buf); fclose(f); return NULL; }
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

static int run_tier_pair(const char* label, int is_aot, const char* path) {
    static const DemoHostVtable kVtable = {
        cb_record_event,
        cb_format_tag,
    };

    /* Verify multi-engine isolation: 2 independent engines live simultaneously */
    TsfgEngineHandle eng1 = tsfg_engine_create(4 * 1024 * 1024, 64 * 1024, 1);
    TsfgEngineHandle eng2 = tsfg_engine_create(4 * 1024 * 1024, 64 * 1024, 1);
    if (!eng1 || !eng2) return 0;

    CHostState st1; memset(&st1, 0, sizeof(st1)); st1.tag_bias = 0;
    CHostState st2; memset(&st2, 0, sizeof(st2)); st2.tag_bias = 10;
    DemoHostContext ctx1 = { &kVtable, &st1 };
    DemoHostContext ctx2 = { &kVtable, &st2 };

    if (demo_register_host_vtable(eng1, &ctx1) != 0 || demo_register_host_vtable(eng2, &ctx2) != 0) {
        fprintf(stderr, "[%s] register_host_vtable failed\\n", label);
        return 0;
    }

    TsfgModuleHandle mod1 = NULL;
    TsfgModuleHandle mod2 = NULL;
    if (is_aot) {
        mod1 = tsfg_engine_load_hot_library_ex(eng1, path, TSFG_LOAD_AUTO_INIT);
        mod2 = tsfg_engine_load_hot_library_ex(eng2, path, TSFG_LOAD_AUTO_INIT);
    } else {
        size_t len = 0;
        uint8_t* bytes = read_all_file(path, &len);
        if (!bytes) return 0;
        mod1 = tsfg_engine_load_module_ex(eng1, bytes, len, TSFG_LOAD_AUTO_INIT);
        mod2 = tsfg_engine_load_module_ex(eng2, bytes, len, TSFG_LOAD_AUTO_INIT);
        free(bytes);
    }
    if (!mod1 || !mod2) {
        fprintf(stderr, "[%s] load module failed\\n", label);
        return 0;
    }

    DemoScriptExports exp1;
    DemoScriptExports exp2;
    if (demo_bind_exports(eng1, mod1, &exp1) != 0 || exp1.bound_count != DEMO_EXPORT_FN_COUNT ||
        demo_bind_exports(eng2, mod2, &exp2) != 0 || exp2.bound_count != DEMO_EXPORT_FN_COUNT) {
        fprintf(stderr, "[%s] bind_exports failed\\n", label);
        return 0;
    }

    int32_t r1 = 0, r2 = 0;
    if (demo_call___demo_init(&exp1, 100, &r1) != 0 || r1 != 100) return 0;
    if (demo_call___demo_init(&exp2, 200, &r2) != 0 || r2 != 200) return 0;

    InputEvent ev;
    ev.targetId = 4242ULL;
    ev.x = 30;
    ev.y = 10;
    ev.scale = 1.25f;
    ev.kind.data = "click";
    ev.kind.len = 5u;

    char buf1[64]; size_t len1 = 0;
    char buf2[64]; size_t len2 = 0;
    /* eng1: score=(30-10)*2+5+0=45, acc=100+45+40=185 -> click#185 */
    /* eng2: score=(30-10)*2+5+10=55, acc=200+55+40=295 -> click#295 */
    if (demo_call___demo_on_input(&exp1, &ev, 2, buf1, sizeof(buf1), &len1) != 0) return 0;
    if (demo_call___demo_on_input(&exp2, &ev, 2, buf2, sizeof(buf2), &len2) != 0) return 0;
    if (strcmp(buf1, "click#185") != 0 || len1 != 9u) {
        fprintf(stderr, "[%s] eng1 mismatch: '%s'\\n", label, buf1);
        return 0;
    }
    if (strcmp(buf2, "click#295") != 0 || len2 != 9u) {
        fprintf(stderr, "[%s] eng2 mismatch: '%s'\\n", label, buf2);
        return 0;
    }

    Point2D p1;
    if (demo_call___demo_step(&exp1, 5.0f, &p1) != 0 || fabsf(p1.px - 190.0f) > 1e-4f || fabsf(p1.py - 375.0f) > 1e-4f) {
        fprintf(stderr, "[%s] step mismatch: px=%f py=%f\\n", label, p1.px, p1.py);
        return 0;
    }

    /* Non-alphabetical export type struct round-trip in C11 */
    /* host_format_tag("cslot", 10) == "cslot#10" (len 8) => nextA = 10 + 2 + 3 + 8 = 23 */
    NonAlphaAlias na_in;
    na_in.z = 4.5f;
    na_in.a = 10;
    na_in.m.data = "cslot";
    na_in.m.len = 5u;
    NonAlphaOut na_out;
    if (demo_call___demo_non_alpha(&exp1, &na_in, 2, 3, &na_out) != 0 ||
        na_out.a != 23 || fabsf(na_out.z - 6.0f) > 1e-4f) {
        fprintf(stderr, "[%s] non_alpha mismatch: a=%d z=%f\\n",
            label, na_out.a, na_out.z);
        return 0;
    }

    /* Trap-then-recover in C11: div by 0 returns 2, next valid call returns 0 */
    int32_t div_res = 0;
    if (demo_call___demo_div(&exp1, 10, 0, &div_res) != 2) {
        fprintf(stderr, "[%s] expected div-by-0 trap status 2\\n", label);
        return 0;
    }
    if (demo_call___demo_div(&exp1, 21, 7, &div_res) != 0 || div_res != 3) {
        fprintf(stderr, "[%s] expected recovery div(21,7)=3\\n", label);
        return 0;
    }

    tsfg_engine_unload_module(eng1, mod1);
    tsfg_engine_unload_module(eng2, mod2);
    tsfg_engine_destroy(eng1);
    tsfg_engine_destroy(eng2);
    return 1;
}

int main(int argc, char** argv) {
    if (argc < 3) return 2;
    if (!run_tier_pair("c-vm", 0, argv[1])) return 1;
    if (!run_tier_pair("c-aot", 1, argv[2])) return 1;
    printf("C_BIDI_OK\\n");
    return 0;
}
`;

test('P3 2.1: Bidirectional bindgen --exports C++20 & C11 hosts with flat value structs across VM (.tbc) & AOT (hot-so)', async () => {
  const bins = resolveBinaries();
  const workDir = await mkdtemp(path.join(os.tmpdir(), 'tsfg-p3-bidi-'));
  try {
    const tsPath = path.join(workDir, 'demo_contract.ts');
    const cppHdr = path.join(workDir, 'bidi_cpp.hpp');
    const cHdr = path.join(workDir, 'bidi_c.h');
    const outHot = path.join(workDir, `demo_contract${bins.hotExt}`);
    const outTbc = path.join(workDir, 'demo_contract.tbc');
    await writeFile(tsPath, CONTRACT_AND_SCRIPT_TS, 'utf8');

    // 1. Generate C++20 header with --exports
    const genCpp = spawnSync(
      bins.tsfgc,
      [
        'bindgen',
        '--lang', 'cpp',
        '--input', tsPath,
        '--output', cppHdr,
        '--namespace', 'demo::ui',
        '--class', 'DemoHostBindings',
        '--exports',
        '--exports-class', 'DemoScriptExports',
        '--exports-prefix', '__demo_',
      ],
      { env: bins.env, encoding: 'utf8' },
    );
    assert.equal(genCpp.status, 0, `bindgen cpp failed:\n${genCpp.stdout}\n${genCpp.stderr}`);
    const cppSummary = JSON.parse(genCpp.stdout.trim());
    assert.equal(cppSummary.status, 'ok');
    assert.equal(cppSummary.structs, 4);
    assert.equal(cppSummary.functions, 2);
    assert.equal(cppSummary.exports, 6);

    // 2. Generate C99 header with --exports
    const genC = spawnSync(
      bins.tsfgc,
      [
        'bindgen',
        '--lang', 'c',
        '--input', tsPath,
        '--output', cHdr,
        '--prefix', 'demo',
        '--exports',
        '--exports-prefix', '__demo_',
      ],
      { env: bins.env, encoding: 'utf8' },
    );
    assert.equal(genC.status, 0, `bindgen c failed:\n${genC.stdout}\n${genC.stderr}`);
    const cSummary = JSON.parse(genC.stdout.trim());
    assert.equal(cSummary.status, 'ok');
    assert.equal(cSummary.structs, 4);
    assert.equal(cSummary.exports, 6);

    // 3. Compile script in single pass to BOTH .tbc (VM) and hot-so (AOT)
    const comp = spawnSync(
      bins.tsfgc,
      ['aot', tsPath, '--emit', `tbc,${bins.hotMode}`, '--out', outHot],
      { env: bins.env, encoding: 'utf8' },
    );
    assert.equal(comp.status, 0, `tsfgc aot dual emit failed:\n${comp.stdout}\n${comp.stderr}`);
    assert.ok(existsSync(outTbc), 'missing .tbc artifact');
    assert.ok(existsSync(outHot), 'missing hot-so artifact');

    // 4. Compile and run C++20 host
    const cppMain = path.join(workDir, 'host_cpp.cpp');
    const cppExe = path.join(workDir, bins.isWindows ? 'host_cpp.exe' : 'host_cpp');
    await writeFile(cppMain, CPP_HOST_SRC, 'utf8');
    const ccCpp = compileAndLinkHost(bins, workDir, { isCpp: true, srcPath: cppMain, outExe: cppExe });
    assert.equal(ccCpp.status, 0, `C++20 host build failed:\n${ccCpp.stdout}\n${ccCpp.stderr}`);

    const runCpp = spawnSync(cppExe, [outTbc, outHot], { encoding: 'utf8', windowsHide: true });
    assert.equal(runCpp.status, 0, `cpp host failed:\n${runCpp.stdout}\n${runCpp.stderr}`);
    assert.match(runCpp.stdout, /CPP_BIDI_OK/);

    // 5. Compile and run C11 host (strict warnings, multi-engine isolation)
    const cMain = path.join(workDir, 'host_c.c');
    const cExe = path.join(workDir, bins.isWindows ? 'host_c.exe' : 'host_c');
    await writeFile(cMain, C_HOST_SRC, 'utf8');
    const ccC = compileAndLinkHost(bins, workDir, { isCpp: false, srcPath: cMain, outExe: cExe });
    assert.equal(ccC.status, 0, `C11 host build failed:\n${ccC.stdout}\n${ccC.stderr}`);

    const runC = spawnSync(cExe, [outTbc, outHot], { encoding: 'utf8', windowsHide: true });
    assert.equal(runC.status, 0, `c host failed:\n${runC.stdout}\n${runC.stderr}`);
    assert.match(runC.stdout, /C_BIDI_OK/);

    // 6. Verify C99 header compiles cleanly when included from strict ISO C++20 (-pedantic)
    const cInCpp = path.join(workDir, 'c_hdr_in_cpp.cpp');
    await writeFile(cInCpp, '#include "bidi_c.h"\nint main() { return DEMO_EXPORT_FN_COUNT == 6u ? 0 : 1; }\n', 'utf8');
    const ccCInCpp = compileAndLinkHost(bins, workDir, {
      isCpp: true,
      srcPath: cInCpp,
      outExe: path.join(workDir, 'c_hdr_in_cpp'),
      syntaxOnly: true,
    });
    assert.equal(ccCInCpp.status, 0, `C++20 -pedantic check failed on bidi_c.h:\n${ccCInCpp.stdout}\n${ccCInCpp.stderr}`);

    // Verify generated C header has zero global mutable state
    const cHdrText = await readFile(cHdr, 'utf8');
    assert.ok(!cHdrText.includes('static DemoHostVtable'));
  } finally {
    try {
      await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    } catch {
      // Ignore transient Windows DLL handle release race on temp cleanup.
    }
  }
});
