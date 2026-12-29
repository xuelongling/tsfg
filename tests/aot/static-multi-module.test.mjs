// SPDX-License-Identifier: MIT
// End-to-end verification of Symbol-Isolated Multi-Module Static AOT (`--mode static-obj --static-module <slug>`)
// and `tsfg_engine_load_static_hot_module_ex` across BOTH native Linux ELF x64 AND single-`.wasm` `wasm32-web`:
//   1. Compiles 4 distinct TS modules (`mod_alpha` release-patchable + @interpreted + closure + globals,
//      `mod_beta` release-patchable + closure + globals, `mod_gamma_dev` dev-hotreload, `mod_delta_lto` release-lto)
//      with `--mode static-obj --static-module <slug>` into isolated `.o` files.
//   2. Links ALL 4 `.o` files + `libtsfg_runtime.a` + C host harness into ONE native ELF binary with ZERO
//      duplicate symbols, runs isolated globals, closures, `@interpreted` companion `.tbc`, and signed `.tpak`
//      mount + execution + rollback (confirming `mod_beta` stays native & unaffected!).
//   3. Links ALL 4 `wasm32-web` `.o` files + `wasm32` `libtsfg_runtime.a` + freestanding C harness into ONE
//      single `.wasm` binary via `wasm-ld` with ZERO duplicate symbols, and executes the full suite (including
//      `@interpreted` companion `.tbc`, closures, isolated globals, and signed `.tpak` patch + rollback) inside
//      Node 24 `WebAssembly.instantiate`!
//   4. Verifies `eng/sdk-descriptors.mjs` `zig/tsfg_sdk.zig` helper supports `wasm32-web-single` & `wasm32-web-shared`.
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { REPO_ROOT, resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { renderZigSdkHelper } from '../../eng/sdk-descriptors.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const TOOLS_CACHE = path.join(os.homedir(), '.cache', 'tsfg-tools');

function firstExisting(candidates) {
  for (const c of candidates) {
    if (c && existsSync(c)) return c;
  }
  return null;
}

function resolveToolchain() {
  const tsfgc = firstExisting([
    process.env.TSFG_TSFGC_EXE,
    process.env.TSFG_TEST_BIN_DIR ? path.join(process.env.TSFG_TEST_BIN_DIR, `tsfgc${EXE_EXT}`) : null,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin', `tsfgc${EXE_EXT}`) : null,
    '/tmp/tsfg-static-test-tsfgc/bin/tsfgc',
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin', `tsfgc${EXE_EXT}`),
  ]);
  const frontend = firstExisting([
    process.env.TSFG_FRONTEND_EXE,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin', `tsfg-frontend${EXE_EXT}`) : null,
    '/tmp/tsfg-rc5-stage/tsfg-frontend',
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin', `tsfg-frontend${EXE_EXT}`),
  ]);
  const coreIrLib = firstExisting([
    process.env.TSFG_CORE_IR_LIB,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin', 'libtsfg_core_ir.so') : null,
    '/tmp/tsfg-core-ir-build/lib/libtsfg_core_ir.so',
  ]);
  const coreIrExe = firstExisting([
    process.env.TSFG_CORE_IR_EXE,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin', `tsfg-core-ir${EXE_EXT}`) : null,
    '/tmp/tsfg-core-ir-build/bin/tsfg-core-ir',
  ]);
  const linuxRtLib = firstExisting([
    process.env.TSFG_RUNTIME_LIB,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'lib', 'libtsfg_runtime.a') : null,
    '/tmp/tsfg-static-test-linux/lib/libtsfg_runtime.a',
    path.join(REPO_ROOT, 'runtime', 'zig-out', 'lib', 'libtsfg_runtime.a'),
  ]);
  const wasmRtLib = firstExisting([
    process.env.TSFG_WASM_RUNTIME_LIB,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'runtime-targets', 'lib', 'wasm32-web-single', 'libtsfg_runtime.a') : null,
    '/tmp/tsfg-static-test-rt-a/lib/libtsfg_runtime.a',
  ]);
  const clang = firstExisting([
    process.env.TSFG_CLANG_EXE,
    path.join(TOOLS_CACHE, 'llvm', 'bin', `clang${EXE_EXT}`),
    '/usr/bin/clang',
  ]);
  const wasmLd = firstExisting([
    process.env.TSFG_WASM_LD_EXE,
    path.join(TOOLS_CACHE, 'llvm', 'bin', `wasm-ld${EXE_EXT}`),
    '/usr/bin/wasm-ld',
  ]);
  return { tsfgc, frontend, coreIrLib, coreIrExe, linuxRtLib, wasmRtLib, clang, wasmLd };
}

function runChecked(exe, args, opts = {}) {
  const res = spawnSync(exe, args, {
    encoding: 'utf8',
    maxBuffer: 32 * 1024 * 1024,
    ...opts,
  });
  if (res.error) {
    throw new Error(`spawn ${exe} failed: ${res.error.message}`);
  }
  if (res.status !== 0) {
    throw new Error(
      `Command failed (exit ${res.status}): ${exe} ${args.join(' ')}\n--- stdout ---\n${res.stdout}\n--- stderr ---\n${res.stderr}`,
    );
  }
  return res;
}

const MOD_ALPHA_SRC = `// SPDX-License-Identifier: MIT
let gAlphaBase: i32 = 10;

function alphaHelper(v: i32): i32 {
  return v + 3;
}

export function aUpdate(x: i32): i32 {
  return x + gAlphaBase;
}

@interpreted
export function alphaInterp(x: i32): i32 {
  gAlphaBase = gAlphaBase + x;
  return gAlphaBase;
}

@interpreted
export function alphaInterpCallsAot(x: i32): i32 {
  return alphaStep(x) + 1;
}

export function alphaStep(x: i32): i32 {
  return alphaHelper(x) + gAlphaBase;
}

export function alphaClosure(seed: i32): i32 {
  const adder = (n: i32): i32 => n + seed + gAlphaBase;
  return adder(7);
}
`;

// Patched version of mod_alpha's aUpdate + alphaStep (for signed .tpak live-patch test; keeps global slot 0 `gAlphaBase`,
// AND exercises a patch-local helper + patch-local closure `call_indirect` even with a Block 0 decoy registered at cell 1!)
const MOD_ALPHA_PATCH_SRC = `// SPDX-License-Identifier: MIT
let gAlphaBase: i32 = 10;

function patchScaleHelper(v: i32): i32 {
  return v * 100;
}

export function aUpdate(x: i32): i32 {
  return x * 10 + gAlphaBase + 1000;
}

export function alphaStep(x: i32): i32 {
  const scaled = patchScaleHelper(x);
  const combine = (bias: i32): i32 => scaled + gAlphaBase + bias;
  return combine(2);
}
`;

const MOD_BETA_SRC = `// SPDX-License-Identifier: MIT
let gBetaBase: i32 = 100;

function betaHelper(v: i32): i32 {
  return v * 2;
}

export function aUpdate(x: i32): i32 {
  return x * 3 + gBetaBase;
}

export function betaStep(x: i32): i32 {
  return betaHelper(x) + gBetaBase;
}

export function betaBump(delta: i32): i32 {
  gBetaBase = gBetaBase + delta;
  return gBetaBase;
}

export function betaClosure(seed: i32): i32 {
  const mul = (n: i32): i32 => n * seed + gBetaBase;
  return mul(4);
}
`;

// Patched version of mod_beta's aUpdate (shares EXACT same export name `aUpdate`, slot_id=0, and signature as mod_alpha!)
const MOD_BETA_PATCH_SRC = `// SPDX-License-Identifier: MIT
let gBetaBase: i32 = 100;

export function aUpdate(x: i32): i32 {
  return x * 20 + gBetaBase + 2000;
}
`;

const MOD_GAMMA_DEV_SRC = `// SPDX-License-Identifier: MIT
let gGammaAcc: i32 = 50;

function gammaAdd(a: i32, b: i32): i32 {
  return a + b;
}

export function gammaRun(x: i32): i32 {
  gGammaAcc = gammaAdd(gGammaAcc, x);
  return gGammaAcc;
}
`;

const MOD_DELTA_LTO_SRC = `// SPDX-License-Identifier: MIT
let gDeltaBias: i32 = 7;

function deltaPrivateSquare(n: i32): i32 {
  return n * n;
}

export function deltaEval(x: i32): i32 {
  return deltaPrivateSquare(x) + gDeltaBias;
}
`;

function renderSharedHarnessBody() {
  return `
#include <stddef.h>
#include <stdint.h>
#include "tsfg_runtime.h"

#if !defined(TSFG_HAS_STATIC_HOT_MODULE_EX) || !defined(TSFG_STATIC_HOT_MODULE_BIND_V2)
#error "Expected TSFG_HAS_STATIC_HOT_MODULE_EX and TSFG_STATIC_HOT_MODULE_BIND_V2 macros"
#endif

#define DECLARE_STATIC_MODULE(slug)                                                          \\
  extern const TsfgHotModuleDesc tsfg_static_module_##slug##_desc;                           \\
  extern const TsfgHotModuleDesc* tsfg_static_module_##slug##_desc_ptr(void);                \\
  extern int32_t tsfg_static_module_##slug##_fn_count(void);                                 \\
  extern void* tsfg_static_module_##slug##_get_fn(uint32_t fn_idx);                          \\
  extern void** tsfg_static_module_##slug##_redirect_table_ptr(void);                        \\
  extern uint32_t tsfg_static_module_##slug##_redirect_table_len(void);                      \\
  extern const TsfgPatchRedirectEntry* tsfg_static_module_##slug##_redirect_descriptors_ptr(void); \\
  extern const uint8_t* tsfg_static_module_##slug##_companion_tbc_ptr(void);                 \\
  extern size_t tsfg_static_module_##slug##_companion_tbc_len(void)

DECLARE_STATIC_MODULE(mod_alpha);
DECLARE_STATIC_MODULE(mod_beta);
DECLARE_STATIC_MODULE(mod_gamma_dev);
DECLARE_STATIC_MODULE(mod_delta_lto);

static TsfgVal mk_i32(int32_t v) {
  TsfgVal out = {0};
  out.tag = TSFG_TAG_I32;
  out.payload = (uint64_t)(uint32_t)v;
  return out;
}

static int32_t as_i32(TsfgVal v) {
  return (int32_t)(uint32_t)v.payload;
}

static int32_t block0_decoy_fn(
    TsfgEngineHandle eng,
    void* env_obj,
    const TsfgVal* args,
    uint32_t argc,
    TsfgVal* out_val
) {
  (void)eng; (void)env_obj; (void)args; (void)argc;
  if (out_val) *out_val = mk_i32(777777);
  return 0;
}

static int32_t call_i32_1(TsfgModuleHandle mod, const char* name, int32_t arg0, int32_t* out_res) {
  TsfgVal a = mk_i32(arg0);
  TsfgVal rv = {0};
  rv.tag = TSFG_TAG_UNDEFINED;
  int32_t st = tsfg_module_call(mod, name, &a, 1, &rv);
  if (st != 0) return st;
  if (out_res) *out_res = as_i32(rv);
  return 0;
}

static int32_t run_all_checks(
    const uint8_t* pubkey32,
    const uint8_t* base_hash32,
    const uint8_t* tpak_ptr,
    size_t tpak_len
) {
  if (tsfg_static_module_mod_alpha_desc_ptr() != &tsfg_static_module_mod_alpha_desc) return 101;
  if (tsfg_static_module_mod_beta_desc_ptr() != &tsfg_static_module_mod_beta_desc) return 102;
  if (tsfg_static_module_mod_alpha_redirect_table_len() == 0) return 103;
  if (tsfg_static_module_mod_beta_redirect_table_len() == 0) return 104;
  if (tsfg_static_module_mod_gamma_dev_redirect_table_len() != 0) return 105;
  if (tsfg_static_module_mod_delta_lto_redirect_table_len() != 0) return 106;
  if (tsfg_static_module_mod_alpha_companion_tbc_len() == 0) return 107;
  if (tsfg_static_module_mod_beta_companion_tbc_len() != 0) return 108;

  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 256u * 1024u, 1u);
  if (!eng) return 110;

  // Register a Block 0 decoy at cell IDs 0..3 so any patch VM cell_base collision (P0 #3) would trigger 777777!
  if (tsfg_rt_register_hot_native(eng, 0, block0_decoy_fn) != 0) { tsfg_engine_destroy(eng); return 109; }
  if (tsfg_rt_register_hot_native(eng, 1, block0_decoy_fn) != 0) { tsfg_engine_destroy(eng); return 109; }
  if (tsfg_rt_register_hot_native(eng, 2, block0_decoy_fn) != 0) { tsfg_engine_destroy(eng); return 109; }

  TsfgStaticHotModuleBind ba = {0};
  ba.struct_size = (uint32_t)sizeof(ba);
  ba.desc = &tsfg_static_module_mod_alpha_desc;
  ba.patch_redirect_table = tsfg_static_module_mod_alpha_redirect_table_ptr();
  ba.patch_redirect_descs = tsfg_static_module_mod_alpha_redirect_descriptors_ptr();
  ba.patch_redirect_count = tsfg_static_module_mod_alpha_redirect_table_len();
  ba.companion_tbc_ptr = tsfg_static_module_mod_alpha_companion_tbc_ptr();
  ba.companion_tbc_len = tsfg_static_module_mod_alpha_companion_tbc_len();
  ba.module_name = "mod_alpha";
  ba.aot_fn_count = (uint32_t)tsfg_static_module_mod_alpha_fn_count();
  ba.aot_get_fn = tsfg_static_module_mod_alpha_get_fn;

  TsfgStaticHotModuleBind bb = {0};
  bb.struct_size = (uint32_t)sizeof(bb);
  bb.desc = &tsfg_static_module_mod_beta_desc;
  bb.patch_redirect_table = tsfg_static_module_mod_beta_redirect_table_ptr();
  bb.patch_redirect_descs = tsfg_static_module_mod_beta_redirect_descriptors_ptr();
  bb.patch_redirect_count = tsfg_static_module_mod_beta_redirect_table_len();
  bb.companion_tbc_ptr = tsfg_static_module_mod_beta_companion_tbc_ptr();
  bb.companion_tbc_len = tsfg_static_module_mod_beta_companion_tbc_len();
  bb.module_name = "mod_beta";
  bb.aot_fn_count = (uint32_t)tsfg_static_module_mod_beta_fn_count();
  bb.aot_get_fn = tsfg_static_module_mod_beta_get_fn;

  TsfgStaticHotModuleBind bg = {0};
  bg.struct_size = (uint32_t)sizeof(bg);
  bg.desc = &tsfg_static_module_mod_gamma_dev_desc;
  bg.patch_redirect_table = tsfg_static_module_mod_gamma_dev_redirect_table_ptr();
  bg.patch_redirect_descs = tsfg_static_module_mod_gamma_dev_redirect_descriptors_ptr();
  bg.patch_redirect_count = tsfg_static_module_mod_gamma_dev_redirect_table_len();
  bg.module_name = "mod_gamma_dev";
  bg.aot_fn_count = (uint32_t)tsfg_static_module_mod_gamma_dev_fn_count();
  bg.aot_get_fn = tsfg_static_module_mod_gamma_dev_get_fn;

  TsfgStaticHotModuleBind bd = {0};
  bd.struct_size = (uint32_t)sizeof(bd);
  bd.desc = &tsfg_static_module_mod_delta_lto_desc;
  bd.patch_redirect_table = tsfg_static_module_mod_delta_lto_redirect_table_ptr();
  bd.patch_redirect_descs = tsfg_static_module_mod_delta_lto_redirect_descriptors_ptr();
  bd.patch_redirect_count = tsfg_static_module_mod_delta_lto_redirect_table_len();
  bd.module_name = "mod_delta_lto";
  bd.aot_fn_count = (uint32_t)tsfg_static_module_mod_delta_lto_fn_count();
  bd.aot_get_fn = tsfg_static_module_mod_delta_lto_get_fn;

  TsfgModuleHandle ma = tsfg_engine_load_static_hot_module_ex(eng, &ba, TSFG_LOAD_AUTO_INIT);
  TsfgModuleHandle mb = tsfg_engine_load_static_hot_module_ex(eng, &bb, TSFG_LOAD_AUTO_INIT);
  TsfgModuleHandle mg = tsfg_engine_load_static_hot_module_ex(eng, &bg, TSFG_LOAD_AUTO_INIT);
  TsfgModuleHandle md = tsfg_engine_load_static_hot_module_ex(eng, &bd, TSFG_LOAD_AUTO_INIT);
  if (!ma || !mb || !mg || !md) { tsfg_engine_destroy(eng); return 111; }

  int32_t r = 0;
  // 1. Isolated globals across all 4 modules
  // alphaStep(5) = (5 + 3) + 10 = 18
  if (call_i32_1(ma, "alphaStep", 5, &r) != 0 || r != 18) { tsfg_engine_destroy(eng); return 201; }
  // betaStep(5) = (5 * 2) + 100 = 110
  if (call_i32_1(mb, "betaStep", 5, &r) != 0 || r != 110) { tsfg_engine_destroy(eng); return 202; }
  // gammaRun(12) = 50 + 12 = 62 (dev-hotreload intra-module helper call!)
  if (call_i32_1(mg, "gammaRun", 12, &r) != 0 || r != 62) { tsfg_engine_destroy(eng); return 203; }
  // deltaEval(6) = 36 + 7 = 43 (release-lto internalized helper!)
  if (call_i32_1(md, "deltaEval", 6, &r) != 0 || r != 43) { tsfg_engine_destroy(eng); return 204; }

  // 2. Mutate mod_alpha via @interpreted companion .tbc -> gAlphaBase becomes 10 + 5 = 15, mod_beta stays 100!
  if (call_i32_1(ma, "alphaInterp", 5, &r) != 0 || r != 15) { tsfg_engine_destroy(eng); return 205; }
  if (call_i32_1(ma, "alphaStep", 5, &r) != 0 || r != 23) { tsfg_engine_destroy(eng); return 206; }
  if (call_i32_1(mb, "betaStep", 5, &r) != 0 || r != 110) { tsfg_engine_destroy(eng); return 207; }
  // @interpreted -> AOT native path before .tpak: alphaInterpCallsAot(5) = alphaStep(5) + 1 = 23 + 1 = 24
  if (call_i32_1(ma, "alphaInterpCallsAot", 5, &r) != 0 || r != 24) { tsfg_engine_destroy(eng); return 211; }

  // 3. Closures & same-name aUpdate in both mod_alpha & mod_beta (isolated cell_base + isolated globals!)
  // alphaClosure(2) = 7 + 2 + 15 = 24
  if (call_i32_1(ma, "alphaClosure", 2, &r) != 0 || r != 24) { tsfg_engine_destroy(eng); return 208; }
  // betaBump(5) = 105; betaClosure(3) = 4 * 3 + 105 = 117
  if (call_i32_1(mb, "betaBump", 5, &r) != 0 || r != 105) { tsfg_engine_destroy(eng); return 209; }
  if (call_i32_1(mb, "betaClosure", 3, &r) != 0 || r != 117) { tsfg_engine_destroy(eng); return 210; }
  // Pre-patch aUpdate: mod_alpha.aUpdate(5) = 5 + 15 = 20; mod_beta.aUpdate(5) = 15 + 105 = 120
  if (call_i32_1(ma, "aUpdate", 5, &r) != 0 || r != 20) { tsfg_engine_destroy(eng); return 212; }
  if (call_i32_1(mb, "aUpdate", 5, &r) != 0 || r != 120) { tsfg_engine_destroy(eng); return 213; }

  // 4. Signed multi-module .tpak overriding mod_alpha.alphaStep, mod_alpha.aUpdate (slot 0), AND mod_beta.aUpdate (slot 0)!
  if (pubkey32 && tpak_ptr && tpak_len > 0) {
    if (tsfg_engine_set_tpak_public_key(eng, pubkey32) != 0) { tsfg_engine_destroy(eng); return 301; }
    if (base_hash32) {
      if (tsfg_engine_set_tpak_base_hash(eng, base_hash32) != 0) { tsfg_engine_destroy(eng); return 302; }
    }
    TsfgTpakStatus st = {0};
    st.struct_size = (uint32_t)sizeof(st);
    int32_t mrc = tsfg_engine_mount_tpak(eng, tpak_ptr, tpak_len, &st);
    if (mrc != 0 || st.has_active_tpak != 1) { tsfg_engine_destroy(eng); return 303; }

    // Patched alphaStep(5) = patchScaleHelper(5) + gAlphaBase (15) + combine(2) = 517 (NOT Block 0 decoy 777777!)
    if (call_i32_1(ma, "alphaStep", 5, &r) != 0 || r != 517) { tsfg_engine_destroy(eng); return 304; }
    // P0 #1: @interpreted alphaInterpCallsAot(5) MUST invoke .tpak-patched alphaStep(5) + 1 = 518!
    if (call_i32_1(ma, "alphaInterpCallsAot", 5, &r) != 0 || r != 518) { tsfg_engine_destroy(eng); return 309; }
    // P0 #2: BOTH mod_alpha.aUpdate (slot 0) AND mod_beta.aUpdate (slot 0) disambiguated by module_name!
    // mod_alpha.aUpdate(5) = 5 * 10 + 15 + 1000 = 1065
    if (call_i32_1(ma, "aUpdate", 5, &r) != 0 || r != 1065) { tsfg_engine_destroy(eng); return 310; }
    // mod_beta.aUpdate(5) = 5 * 20 + 105 + 2000 = 2205
    if (call_i32_1(mb, "aUpdate", 5, &r) != 0 || r != 2205) { tsfg_engine_destroy(eng); return 311; }
    // Unpatched betaStep(5) stays native: (5 * 2) + 105 = 115!
    if (call_i32_1(mb, "betaStep", 5, &r) != 0 || r != 115) { tsfg_engine_destroy(eng); return 305; }

    // 5. Rollback .tpak -> everything returns to native!
    if (tsfg_engine_rollback_tpak(eng, &st) != 0 || st.has_active_tpak != 0) { tsfg_engine_destroy(eng); return 306; }
    if (call_i32_1(ma, "alphaStep", 5, &r) != 0 || r != 23) { tsfg_engine_destroy(eng); return 307; }
    if (call_i32_1(ma, "alphaInterpCallsAot", 5, &r) != 0 || r != 24) { tsfg_engine_destroy(eng); return 312; }
    if (call_i32_1(ma, "aUpdate", 5, &r) != 0 || r != 20) { tsfg_engine_destroy(eng); return 313; }
    if (call_i32_1(mb, "aUpdate", 5, &r) != 0 || r != 120) { tsfg_engine_destroy(eng); return 314; }
    if (call_i32_1(mb, "betaStep", 5, &r) != 0 || r != 115) { tsfg_engine_destroy(eng); return 308; }
  }

  tsfg_engine_unload_module(eng, ma);
  tsfg_engine_unload_module(eng, mb);
  tsfg_engine_unload_module(eng, mg);
  tsfg_engine_unload_module(eng, md);
  tsfg_engine_destroy(eng);
  return 0;
}
`;
}

function bytesToCArray(name, buf) {
  const parts = [];
  for (let i = 0; i < buf.length; i++) {
    parts.push(String(buf[i]));
  }
  return `static const uint8_t ${name}[${buf.length}] = { ${parts.join(',')} };\n`;
}

test('zig/tsfg_sdk.zig helper supports wasm32-web-single and wasm32-web-shared without link_libc', () => {
  const zigHelper = renderZigSdkHelper({ platform: 'linux', arch: 'x64', version: '1.0.0-rc.5' });
  assert.match(zigHelper, /if \(target\.cpu\.arch == \.wasm32\)/);
  assert.match(zigHelper, /std\.Target\.wasm\.featureSetHas\(target\.cpu\.features, \.atomics\)/);
  assert.match(zigHelper, /"wasm32-web-shared"/);
  assert.match(zigHelper, /"wasm32-web-single"/);
  assert.match(zigHelper, /if \(opts\.link_system_libs and target\.cpu\.arch != \.wasm32\)/);
});

test('static-obj multi-module AOT: 4 modules link cleanly into ONE native ELF and ONE wasm32 binary with isolated globals, closures, @interpreted->AOT, and multi-module .tpak patch+rollback', async (t) => {
  if (IS_WIN) {
    t.skip('Linux ELF + wasm32-web multi-module link test runs on Linux host');
    return;
  }
  const tc = resolveToolchain();
  if (!tc.tsfgc || !tc.frontend || (!tc.coreIrLib && !tc.coreIrExe) || !tc.linuxRtLib || !tc.clang) {
    t.skip(`Missing required toolchain artifacts: ${JSON.stringify(tc)}`);
    return;
  }

  const workDir = await mkdtemp(path.join(resolveTempDir(), 'tsfg-static-multi-'));
  try {
    const env = {
      ...process.env,
      TSFG_FRONTEND_EXE: tc.frontend,
      ...(tc.coreIrLib ? { TSFG_CORE_IR_LIB: tc.coreIrLib } : {}),
      ...(tc.coreIrExe ? { TSFG_CORE_IR_EXE: tc.coreIrExe } : {}),
      TSFG_RUNTIME_LIB: tc.linuxRtLib,
    };

    const alphaTs = path.join(workDir, 'mod_alpha.ts');
    const alphaPatchTs = path.join(workDir, 'mod_alpha_patch.ts');
    const betaTs = path.join(workDir, 'mod_beta.ts');
    const betaPatchTs = path.join(workDir, 'mod_beta_patch.ts');
    const gammaTs = path.join(workDir, 'mod_gamma_dev.ts');
    const deltaTs = path.join(workDir, 'mod_delta_lto.ts');
    await Promise.all([
      writeFile(alphaTs, MOD_ALPHA_SRC, 'utf8'),
      writeFile(alphaPatchTs, MOD_ALPHA_PATCH_SRC, 'utf8'),
      writeFile(betaTs, MOD_BETA_SRC, 'utf8'),
      writeFile(betaPatchTs, MOD_BETA_PATCH_SRC, 'utf8'),
      writeFile(gammaTs, MOD_GAMMA_DEV_SRC, 'utf8'),
      writeFile(deltaTs, MOD_DELTA_LTO_SRC, 'utf8'),
    ]);

    // --- Build ONE signed multi-module .tpak overriding mod_alpha.{aUpdate,alphaStep} AND mod_beta.aUpdate ---
    const keyDir = path.join(workDir, 'keys');
    await mkdir(keyDir, { recursive: true });
    const privKeyPath = path.join(keyDir, 'ed25519.key');
    const pubKeyPath = path.join(keyDir, 'ed25519.pub');
    runChecked(tc.tsfgc, ['keygen', '--out-priv', privKeyPath, '--out-pub', pubKeyPath], { env });
    const pubKeyRaw = await readFile(pubKeyPath);
    const pubKeyBytes = pubKeyRaw.length === 32
      ? pubKeyRaw
      : Buffer.from(pubKeyRaw.toString('utf8').trim(), 'hex');
    assert.equal(pubKeyBytes.length, 32, 'Ed25519 public key must be 32 bytes');

    // Emit patched mod_alpha_patch.tbc and mod_beta_patch.tbc via `tsfgc aot --emit tbc,static-obj`
    const alphaPatchObjPath = path.join(workDir, 'mod_alpha_patch.o');
    const alphaPatchRes = runChecked(tc.tsfgc, [
      'aot', alphaPatchTs,
      '--target', 'linux-x86_64-gnu',
      '--mode', 'static-obj',
      '--static-module', 'mod_alpha_patch',
      '--emit', 'tbc,static-obj',
      '--profile', 'release-patchable',
      '--out', alphaPatchObjPath,
    ], { env });
    const alphaPatchJson = JSON.parse(alphaPatchRes.stdout.trim());
    assert.equal(alphaPatchJson.status, 'ok');
    assert.ok(alphaPatchJson.bytecodePath && existsSync(alphaPatchJson.bytecodePath), 'Expected .tbc from --emit tbc,static-obj');

    const betaPatchObjPath = path.join(workDir, 'mod_beta_patch.o');
    const betaPatchRes = runChecked(tc.tsfgc, [
      'aot', betaPatchTs,
      '--target', 'linux-x86_64-gnu',
      '--mode', 'static-obj',
      '--static-module', 'mod_beta_patch',
      '--emit', 'tbc,static-obj',
      '--profile', 'release-patchable',
      '--out', betaPatchObjPath,
    ], { env });
    const betaPatchJson = JSON.parse(betaPatchRes.stdout.trim());
    assert.equal(betaPatchJson.status, 'ok');
    assert.ok(betaPatchJson.bytecodePath && existsSync(betaPatchJson.bytecodePath), 'Expected beta .tbc from --emit tbc,static-obj');

    const baseHashHex = '11'.repeat(32);
    const baseHashBytes = Buffer.from(baseHashHex, 'hex');
    const tpakPath = path.join(workDir, 'multi_mod_patch.tpak');

    // Compile all 4 static AOT modules for Linux ELF x64
    const linuxObjs = {
      alpha: path.join(workDir, 'linux_mod_alpha.o'),
      beta: path.join(workDir, 'linux_mod_beta.o'),
      gamma: path.join(workDir, 'linux_mod_gamma_dev.o'),
      delta: path.join(workDir, 'linux_mod_delta_lto.o'),
    };
    const alphaCompile = runChecked(tc.tsfgc, [
      'aot', alphaTs,
      '--target', 'linux-x86_64-gnu',
      '--mode', 'static-obj',
      '--static-module', 'mod_alpha',
      '--profile', 'release-patchable',
      '--out', linuxObjs.alpha,
    ], { env });
    assert.equal(JSON.parse(alphaCompile.stdout.trim()).staticModule, 'mod_alpha');

    runChecked(tc.tsfgc, [
      'aot', betaTs,
      '--target', 'linux-x86_64-gnu',
      '--mode', 'static-obj',
      '--static-module', 'mod_beta',
      '--profile', 'release-patchable',
      '--out', linuxObjs.beta,
    ], { env });
    runChecked(tc.tsfgc, [
      'aot', gammaTs,
      '--target', 'linux-x86_64-gnu',
      '--mode', 'static-obj',
      '--static-module', 'mod_gamma_dev',
      '--profile', 'dev-hotreload',
      '--out', linuxObjs.gamma,
    ], { env });
    runChecked(tc.tsfgc, [
      'aot', deltaTs,
      '--target', 'linux-x86_64-gnu',
      '--mode', 'static-obj',
      '--static-module', 'mod_delta_lto',
      '--profile', 'release-lto',
      '--out', linuxObjs.delta,
    ], { env });

    // Exports in mod_alpha (sorted in PatchRedirectTable): aUpdate=0, alphaClosure=1, alphaInterp=2, alphaInterpCallsAot=3, alphaStep=4
    // Exports in mod_beta  (sorted in PatchRedirectTable): aUpdate=0, betaBump=1, betaClosure=2, betaStep=3
    runChecked(tc.tsfgc, [
      'pack-patch',
      '--tbc', `mod_alpha=${alphaPatchJson.bytecodePath}`,
      '--tbc', `mod_beta=${betaPatchJson.bytecodePath}`,
      '--signing-key', privKeyPath,
      '--epoch', '1',
      '--base-hash', baseHashHex,
      '--slot-map', 'mod_alpha::aUpdate:0,mod_alpha::alphaStep:4,mod_beta::aUpdate:0',
      '-o', tpakPath,
    ], { env });
    const tpakBytes = await readFile(tpakPath);
    assert.ok(tpakBytes.length > 64, 'Signed multi-module .tpak must be non-empty');

    // === 1. Native Linux ELF x64 4-module link & execution ===
    const nativeHarnessC = path.join(workDir, 'native_harness.c');
    const nativeExe = path.join(workDir, 'native_static_multi_test');
    const nativeSrc = `
#include <stdio.h>
${renderSharedHarnessBody()}
${bytesToCArray('g_pubkey', pubKeyBytes)}
${bytesToCArray('g_base_hash', baseHashBytes)}
${bytesToCArray('g_tpak', tpakBytes)}
int main(void) {
  int32_t rc = run_all_checks(g_pubkey, g_base_hash, g_tpak, sizeof(g_tpak));
  if (rc != 0) {
    fprintf(stderr, "native static multi-module check failed with code %d\\n", rc);
    return (int)rc;
  }
  printf("NATIVE_STATIC_MULTI_OK\\n");
  return 0;
}
`;
    await writeFile(nativeHarnessC, nativeSrc, 'utf8');
    runChecked(tc.clang, [
      '-O2',
      `-I${path.join(REPO_ROOT, 'include')}`,
      nativeHarnessC,
      linuxObjs.alpha,
      linuxObjs.beta,
      linuxObjs.gamma,
      linuxObjs.delta,
      tc.linuxRtLib,
      '-lm', '-ldl', '-lpthread',
      '-o', nativeExe,
    ]);
    const nativeRun = runChecked(nativeExe, []);
    assert.match(nativeRun.stdout, /NATIVE_STATIC_MULTI_OK/);

    // === 2. wasm32-web Single-.wasm 4-module link & Node 24 WebAssembly.instantiate ===
    if (tc.wasmRtLib && tc.wasmLd) {
      const wasmObjs = {
        alpha: path.join(workDir, 'wasm_mod_alpha.o'),
        beta: path.join(workDir, 'wasm_mod_beta.o'),
        gamma: path.join(workDir, 'wasm_mod_gamma_dev.o'),
        delta: path.join(workDir, 'wasm_mod_delta_lto.o'),
      };
      runChecked(tc.tsfgc, [
        'aot', alphaTs,
        '--target', 'wasm32-web', '--web-threading', 'single',
        '--mode', 'static-obj', '--static-module', 'mod_alpha',
        '--profile', 'release-patchable',
        '--out', wasmObjs.alpha,
      ], { env });
      runChecked(tc.tsfgc, [
        'aot', betaTs,
        '--target', 'wasm32-web', '--web-threading', 'single',
        '--mode', 'static-obj', '--static-module', 'mod_beta',
        '--profile', 'release-patchable',
        '--out', wasmObjs.beta,
      ], { env });
      runChecked(tc.tsfgc, [
        'aot', gammaTs,
        '--target', 'wasm32-web', '--web-threading', 'single',
        '--mode', 'static-obj', '--static-module', 'mod_gamma_dev',
        '--profile', 'dev-hotreload',
        '--out', wasmObjs.gamma,
      ], { env });
      runChecked(tc.tsfgc, [
        'aot', deltaTs,
        '--target', 'wasm32-web', '--web-threading', 'single',
        '--mode', 'static-obj', '--static-module', 'mod_delta_lto',
        '--profile', 'release-lto',
        '--out', wasmObjs.delta,
      ], { env });

      const wasmHarnessC = path.join(workDir, 'wasm_harness.c');
      const wasmHarnessO = path.join(workDir, 'wasm_harness.o');
      const wasmOut = path.join(workDir, 'static_multi_4mod.wasm');
      const wasmSrc = `
${renderSharedHarnessBody()}
${bytesToCArray('g_pubkey', pubKeyBytes)}
${bytesToCArray('g_base_hash', baseHashBytes)}
${bytesToCArray('g_tpak', tpakBytes)}
__attribute__((export_name("run_static_multi_module_test")))
int32_t run_static_multi_module_test(void) {
  return run_all_checks(g_pubkey, g_base_hash, g_tpak, sizeof(g_tpak));
}
`;
      await writeFile(wasmHarnessC, wasmSrc, 'utf8');
      runChecked(tc.clang, [
        '--target=wasm32-unknown-unknown',
        '-O2',
        '-msimd128', '-mbulk-memory', '-msign-ext', '-mnontrapping-fptoint', '-mmutable-globals',
        '-ffreestanding', '-fno-builtin',
        `-I${path.join(REPO_ROOT, 'include')}`,
        '-c', wasmHarnessC,
        '-o', wasmHarnessO,
      ]);
      runChecked(tc.wasmLd, [
        '--no-entry',
        '--gc-sections',
        '--export-dynamic',
        '--export-table',
        '--growable-table',
        '--initial-memory=16777216',
        wasmHarnessO,
        wasmObjs.alpha,
        wasmObjs.beta,
        wasmObjs.gamma,
        wasmObjs.delta,
        tc.wasmRtLib,
        '-o', wasmOut,
      ]);

      const wasmBytes = await readFile(wasmOut);
      let mem = null;
      let rngState = 0x123456789abcdef0n;
      const imports = {
        tsfg_host: {
          monotonic_now_ns: () => BigInt(Math.floor(performance.now() * 1e6)),
          fill_entropy: (ptr, len) => {
            const view = new Uint8Array(mem.buffer, ptr, len);
            for (let i = 0; i < len; i++) {
              rngState = (rngState * 6364136223846793005n + 1442695040888963407n) & 0xffffffffffffffffn;
              view[i] = Number((rngState >> 32n) & 0xffn);
            }
            return 0;
          },
          on_memory_grow: () => {},
          log_write: () => {},
          on_trap: () => {},
        },
      };
      const { instance } = await WebAssembly.instantiate(wasmBytes, imports);
      mem = instance.exports.memory;
      const rc = instance.exports.run_static_multi_module_test();
      assert.equal(rc, 0, `wasm32 static multi-module test returned error code ${rc}`);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});
