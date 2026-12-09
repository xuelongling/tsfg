// SPDX-License-Identifier: MIT
// Unified Windows x64 & Linux x86_64 AOT Compiler Driver:
//   Real `.ts` (single-file or multi-file)
//   -> Go TypeScript Frontend (`tsfg-frontend.exe --tsfg-hir-v1`)
//   -> C++ MLIR Core IR (`tsfg-core-ir.exe --tsfg-unified-v1 --emit=obj --opt=O0|O2`)
//      (genuine MLIR canonicalize/CSE/inline -> `mlir::translateModuleToLLVMIR` -> `llvm::TargetMachine`
//       x86-64-v2, -mno-avx, strict IEEE float, NO FMA, `TsfgAotShadowFrame`, `tsfg_rt_call_hot`)
//   -> `lld-link` (`/DEBUG:FULL /PDB:... /PDBALTPATH:%_PDB%`) linking `tsfg_runtime.lib` (or `tsfg_common_engine.lib`)
//   -> Standalone Windows x64 `.exe` + `.pdb` OR native `.dll` + `.pdb` (with `TsfgHotNativeFn` exports!)
//   -> OR Linux x86_64 GNU ELF64 executable / `.so`!
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, statSync } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import {
  collectTsModuleGraphFromDisk,
  compileTsFilesToHir,
  compileTsSourceToR05Bytecode,
  parseStdoutWithJsonResult,
  runCoreIrUnified,
  validateAndNormalizeCliArgs,
} from './ts-driver.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveCommonEngineLib,
  resolveLldLinkExe,
  resolveRuntimeLib,
  resolveTempDir,
  resolveWindowsSdkPaths,
  resolveZigCacheEnv,
  resolveZigExe,
} from './tsfg-paths.mjs';

/**
 * Unified Milestone 2 `tsfg_runtime.lib` exports the frozen `tsfg_rt_*` C-ABI by default.
 */
export function detectRuntimeSupportsTsfgRtAbi() {
  if (process.env.TSFG_AOT_RUNTIME_ABI === 'common_engine') return false;
  return true;
}

/**
 * Ensure `tsfg_runtime.lib` exists and is fresher than `runtime/tsfg-runtime.zig`.
 */
export async function ensureTsfgRuntimeLib(overridePath = undefined, opts = {}) {
  const targetLib = resolveRuntimeLib(overridePath);
  const srcPath = path.join(REPO_ROOT, 'runtime', 'tsfg-runtime.zig');
  let needsBuild = Boolean(opts.forceRebuild) || !existsSync(targetLib);
  if (!needsBuild && existsSync(srcPath)) {
    try {
      if (statSync(srcPath).mtimeMs > statSync(targetLib).mtimeMs) needsBuild = true;
    } catch {
      needsBuild = true;
    }
  }
  if (!needsBuild) return targetLib;

  const zigExe = resolveZigExe(opts.zig);
  await mkdir(path.dirname(targetLib), { recursive: true });
  const res = spawnSync(
    zigExe,
    [
      'build-lib',
      'tsfg-runtime.zig',
      '-target', 'x86_64-windows-msvc',
      '-mcpu', 'x86_64_v2',
      '-O', 'ReleaseSafe',
      '-fno-lto',
      `-femit-bin=${targetLib}`,
    ],
    {
      cwd: path.join(REPO_ROOT, 'runtime'),
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: resolveZigCacheEnv(),
    },
  );
  if (res.status !== 0) {
    throw new Error(`tsfg-aot: failed to build tsfg_runtime.lib:\n${res.stderr.toString('utf8')}`);
  }
  return targetLib;
}

/**
 * Ensure `tsfg_common_engine.lib` exists and is fresher than `runtime/common-execution-engine.zig`.
 */
export async function ensureCommonEngineLib(overridePath = undefined, opts = {}) {
  const targetLib = resolveCommonEngineLib(overridePath);
  const srcPath = path.join(REPO_ROOT, 'runtime', 'common-execution-engine.zig');
  let needsBuild = Boolean(opts.forceRebuild) || !existsSync(targetLib);
  if (!needsBuild && existsSync(srcPath)) {
    try {
      if (statSync(srcPath).mtimeMs > statSync(targetLib).mtimeMs) needsBuild = true;
    } catch {
      needsBuild = true;
    }
  }
  if (!needsBuild) return targetLib;

  const zigExe = resolveZigExe(opts.zig);
  await mkdir(path.dirname(targetLib), { recursive: true });
  const res = spawnSync(
    zigExe,
    [
      'build-lib',
      'common-execution-engine.zig',
      '-target', 'x86_64-windows-msvc',
      '-mcpu', 'x86_64_v2',
      '-O', 'ReleaseSafe',
      '-fno-lto',
      `-femit-bin=${targetLib}`,
    ],
    {
      cwd: path.join(REPO_ROOT, 'runtime'),
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: resolveZigCacheEnv(),
    },
  );
  if (res.status !== 0) {
    throw new Error(`tsfg-aot: failed to build tsfg_common_engine.lib:\n${res.stderr.toString('utf8')}`);
  }
  return targetLib;
}

const TSFG_VAL_TAG = Object.freeze({
  void: 0,
  undefined: 0,
  null: 1,
  bool: 2,
  boolean: 2,
  i32: 3,
  f64: 4,
  number: 4,
  ref: 5,
  string: 9,
  i64: 10,
  u32: 11,
  u64: 12,
  f32: 13,
});

function cAbiTypeSpec(tsfgType) {
  switch (tsfgType) {
    case 'f64':
    case 'number':
      return { cType: 'double', tag: TSFG_VAL_TAG.f64, toPay: (v) => `tsfg_f64_to_bits(${v})`, fromPay: (p) => `tsfg_bits_to_f64(${p})` };
    case 'f32':
      return { cType: 'float', tag: TSFG_VAL_TAG.f32, toPay: (v) => `(uint64_t)tsfg_f32_to_bits(${v})`, fromPay: (p) => `tsfg_bits_to_f32((uint32_t)${p})` };
    case 'i8':
      return { cType: 'int8_t', tag: TSFG_VAL_TAG.i32, toPay: (v) => `(uint64_t)(uint32_t)(int32_t)${v}`, fromPay: (p) => `(int8_t)(int32_t)(uint32_t)${p}` };
    case 'u8':
      return { cType: 'uint8_t', tag: TSFG_VAL_TAG.u32, toPay: (v) => `(uint64_t)${v}`, fromPay: (p) => `(uint8_t)${p}` };
    case 'i16':
      return { cType: 'int16_t', tag: TSFG_VAL_TAG.i32, toPay: (v) => `(uint64_t)(uint32_t)(int32_t)${v}`, fromPay: (p) => `(int16_t)(int32_t)(uint32_t)${p}` };
    case 'u16':
      return { cType: 'uint16_t', tag: TSFG_VAL_TAG.u32, toPay: (v) => `(uint64_t)${v}`, fromPay: (p) => `(uint16_t)${p}` };
    case 'i32':
      return { cType: 'int32_t', tag: TSFG_VAL_TAG.i32, toPay: (v) => `(uint64_t)(uint32_t)${v}`, fromPay: (p) => `(int32_t)(uint32_t)${p}` };
    case 'u32':
      return { cType: 'uint32_t', tag: TSFG_VAL_TAG.u32, toPay: (v) => `(uint64_t)${v}`, fromPay: (p) => `(uint32_t)${p}` };
    case 'i64':
      return { cType: 'int64_t', tag: TSFG_VAL_TAG.i64, toPay: (v) => `(uint64_t)${v}`, fromPay: (p) => `(int64_t)${p}` };
    case 'u64':
      return { cType: 'uint64_t', tag: TSFG_VAL_TAG.u64, toPay: (v) => `${v}`, fromPay: (p) => `${p}` };
    case 'isize':
      return { cType: 'intptr_t', tag: TSFG_VAL_TAG.i64, toPay: (v) => `(uint64_t)(int64_t)${v}`, fromPay: (p) => `(intptr_t)(int64_t)${p}` };
    case 'usize':
      return { cType: 'uintptr_t', tag: TSFG_VAL_TAG.u64, toPay: (v) => `(uint64_t)${v}`, fromPay: (p) => `(uintptr_t)${p}` };
    case 'bool':
    case 'boolean':
      return { cType: 'uint8_t', tag: TSFG_VAL_TAG.bool, toPay: (v) => `(uint64_t)(${v} ? 1 : 0)`, fromPay: (p) => `(uint8_t)(${p} ? 1 : 0)` };
    case 'string':
      return { cType: 'TsfgStringHandle', tag: TSFG_VAL_TAG.string, toPay: (v) => `${v}`, fromPay: (p) => `${p}` };
    case 'void':
    case 'undefined':
      return { cType: 'void', tag: TSFG_VAL_TAG.void, toPay: () => '0', fromPay: () => '' };
    default:
      // Any nominal class/object/nullable/union crosses generic handle boundary as uint64_t
      return { cType: 'TsfgHandle', tag: TSFG_VAL_TAG.ref, toPay: (v) => `${v}`, fromPay: (p) => `${p}` };
  }
}

const C_TSFG_RT_EXTERNS = `#include <stdint.h>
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

typedef struct TsfgStringView {
  const uint8_t *ptr;
  size_t len;
} TsfgStringView;

extern void *tsfg_engine_create(size_t max_heap_bytes, size_t arena_bytes, uint32_t worker_threads);
extern void tsfg_engine_destroy(void *eng);
extern void tsfg_rt_reset_call(void *eng, uint64_t fuel, uint32_t max_depth);
extern uint64_t tsfg_rt_get_fuel(void *eng);
extern int32_t tsfg_rt_get_trap(void *eng);
extern int32_t tsfg_rt_has_exc(void *eng);
extern TsfgVal tsfg_rt_take_exc(void *eng);
extern void *tsfg_rt_alloc_string_u16(void *eng, const uint16_t *units, uint32_t len);
extern uint32_t tsfg_rt_string_len(void *str);
extern uint32_t tsfg_rt_string_char_code_at(void *eng, void *str, uint32_t idx);
extern int32_t tsfg_rt_string_to_strict_view(void *eng, void *str, TsfgStringView *out_view);
extern TsfgVal tsfg_rt_global_get(void *eng, uint32_t slot);
extern void tsfg_rt_global_set(void *eng, uint32_t slot, TsfgVal val);
extern int32_t tsfg_aot_bootstrap(void *eng);
`;

const C_COMMON_ENGINE_EXTERNS = `#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct TsfgVal {
  uint16_t tag;
  uint16_t flags;
  uint32_t aux;
  uint64_t payload;
} TsfgVal;

extern void *tsfg_eng_create(void);
extern void tsfg_eng_destroy(void *);
extern void tsfg_eng_reset(void *, uint64_t, uint32_t);
extern uint32_t tsfg_eng_trap(const void *);
extern uint64_t tsfg_eng_fuel_consumed(const void *);
extern int32_t tsfg_eng_has_exc(const void *);
extern uint16_t tsfg_eng_take_exc_tag(const void *);
extern uint64_t tsfg_eng_take_exc_payload(void *);
extern uint32_t tsfg_eng_str_len(void *, uint64_t);
extern uint16_t tsfg_eng_str_get_u16(const void *, uint64_t, uint32_t);
extern uint64_t tsfg_eng_str_from_u16(void *, const uint16_t *, uint32_t);
extern uint32_t tsfg_eng_global_count(const void *);
extern int32_t tsfg_eng_global_is_init(const void *, uint32_t);
extern uint16_t tsfg_eng_global_get_tag(void *, uint32_t);
extern uint64_t tsfg_eng_global_get_payload(void *, uint32_t);
extern void tsfg_eng_global_set(void *, uint32_t, uint16_t, uint64_t);
extern void tsfg_eng_clear_call_state(void *, uint64_t, uint32_t);
extern void aot_cmn_bootstrap(void *);
`;

const ARG_PARSER_C = `
static const char *tsfg_trap_code_name(int32_t tr) {
  switch (tr) {
    case 0: return "";
    case 1: return "r01-t-fuel";
    case 2: return "r01-t-depth";
    case 3: return "r01-t-divide-zero";
    case 4: return "r01-t-bounds";
    case 5: return "r01-t-borrow-conflict";
    case 6: return "r01-t-span-expired";
    case 7: return "r01-t-span-readonly";
    case 8: return "r01-t-span-escape";
    case 9: return "r01-t-undefined-numeric-use";
    case 10: return "r01-t-tdz";
    case 11: return "r01-t-narrow";
    case 12: return "r05-execution-abort-oom";
    case 13: return "r01-t-invalid-handle";
    case 14: return "r01-t-remainder-zero";
    case 15: return "r01-t-shift-count";
    case 16: return "r01-t-invalid-utf8";
    default: return "r01-t-invalid-handle";
  }
}

static void parse_arg_token(const char *tok, uint16_t *out_tag, uint64_t *out_pay) {
  if (strcmp(tok, "undefined") == 0) { *out_tag = 0; *out_pay = 0; return; }
  if (strcmp(tok, "null") == 0) { *out_tag = 1; *out_pay = 0; return; }
  if (strcmp(tok, "true") == 0 || strcmp(tok, "bool:true") == 0) { *out_tag = 2; *out_pay = 1; return; }
  if (strcmp(tok, "false") == 0 || strcmp(tok, "bool:false") == 0) { *out_tag = 2; *out_pay = 0; return; }
  if (strncmp(tok, "f64:", 4) == 0) {
    double d = strtod(tok + 4, NULL);
    uint64_t bits = 0;
    memcpy(&bits, &d, sizeof(bits));
    *out_tag = 4; *out_pay = bits; return;
  }
  if (strncmp(tok, "f32:", 4) == 0 || strncmp(tok, "f16:", 4) == 0) {
    float f = (float)strtod(tok + 4, NULL);
    uint32_t bits = 0;
    memcpy(&bits, &f, sizeof(bits));
    *out_tag = 13; *out_pay = (uint64_t)bits; return;
  }
  if (strncmp(tok, "i64:", 4) == 0) {
    long long v = strtoll(tok + 4, NULL, 10);
    *out_tag = 10; *out_pay = (uint64_t)v; return;
  }
  if (strncmp(tok, "isize:", 6) == 0) {
    long long v = strtoll(tok + 6, NULL, 10);
    *out_tag = 10; *out_pay = (uint64_t)v; return;
  }
  if (strncmp(tok, "u64:", 4) == 0) {
    unsigned long long v = strtoull(tok + 4, NULL, 10);
    *out_tag = 12; *out_pay = (uint64_t)v; return;
  }
  if (strncmp(tok, "usize:", 6) == 0) {
    unsigned long long v = strtoull(tok + 6, NULL, 10);
    *out_tag = 12; *out_pay = (uint64_t)v; return;
  }
  if (strncmp(tok, "u32:", 4) == 0) {
    unsigned long v = strtoul(tok + 4, NULL, 10);
    *out_tag = 11; *out_pay = (uint64_t)(uint32_t)v; return;
  }
  if (strncmp(tok, "u16:", 4) == 0) {
    unsigned long v = strtoul(tok + 4, NULL, 10);
    *out_tag = 11; *out_pay = (uint64_t)(uint16_t)v; return;
  }
  if (strncmp(tok, "u8:", 3) == 0) {
    unsigned long v = strtoul(tok + 3, NULL, 10);
    *out_tag = 11; *out_pay = (uint64_t)(uint8_t)v; return;
  }
  if (strncmp(tok, "i32:", 4) == 0) {
    long long v = strtoll(tok + 4, NULL, 10);
    *out_tag = 3; *out_pay = (uint64_t)(uint32_t)(int32_t)v; return;
  }
  if (strncmp(tok, "i16:", 4) == 0) {
    long long v = strtoll(tok + 4, NULL, 10);
    *out_tag = 3; *out_pay = (uint64_t)(uint32_t)(int32_t)(int16_t)v; return;
  }
  if (strncmp(tok, "i8:", 3) == 0) {
    long long v = strtoll(tok + 3, NULL, 10);
    *out_tag = 3; *out_pay = (uint64_t)(uint32_t)(int32_t)(int8_t)v; return;
  }
  long long v = strtoll(tok, NULL, 10);
  *out_tag = 3;
  *out_pay = (uint64_t)(uint32_t)(int32_t)v;
}
`;

function generateTsfgRtExeHarnessC(aotMeta, defaultEntry) {
  const decls = [];
  const cases = [];
  for (const [name, info] of Object.entries(aotMeta.exports ?? {})) {
    decls.push(`extern int32_t ${info.hotSym}(void *eng, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);`);
    const safeName = name.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
    cases.push(`  if (strcmp(entry_name, "${safeName}") == 0) {
    matched = 1;
    ${info.hotSym}(e, NULL, call_args, (uint32_t)arg_count, &out_val);
  }`);
  }

  return `${C_TSFG_RT_EXTERNS}
${decls.join('\n')}
${ARG_PARSER_C}

int main(int argc, char **argv) {
  const char *entry_name = "${defaultEntry.replace(/\\/g, '\\\\').replace(/"/g, '\\"')}";
  const char *args_csv = NULL;
  uint64_t fuel = 100000;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--entry") == 0 && i + 1 < argc) entry_name = argv[++i];
    else if (strcmp(argv[i], "--args") == 0 && i + 1 < argc) args_csv = argv[++i];
    else if (strcmp(argv[i], "--fuel") == 0 && i + 1 < argc) fuel = strtoull(argv[++i], NULL, 10);
  }

  void *e = tsfg_engine_create(16 * 1024 * 1024, 65536, 1);
  if (!e) { fprintf(stderr, "tsfg-aot: failed to create runtime engine\\n"); return 11; }
  tsfg_rt_reset_call(e, fuel, 64);

  TsfgVal call_args[64];
  memset(call_args, 0, sizeof(call_args));
  int arg_count = 0;
  if (args_csv != NULL && args_csv[0] != '\\0') {
    char buf[4096];
    strncpy(buf, args_csv, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\\0';
    char *p = buf;
    while (p && *p && arg_count < 64) {
      char *comma = strchr(p, ',');
      if (comma) *comma = '\\0';
      if (strncmp(p, "string:", 7) == 0) {
        const char *s = p + 7;
        uint32_t slen = (uint32_t)strlen(s);
        uint16_t u16buf[1024];
        uint32_t n = slen < 1024 ? slen : 1024;
        for (uint32_t k = 0; k < n; k++) u16buf[k] = (uint16_t)(unsigned char)s[k];
        void *sobj = tsfg_rt_alloc_string_u16(e, u16buf, n);
        call_args[arg_count].tag = 9;
        call_args[arg_count].payload = (uint64_t)(uintptr_t)sobj;
      } else {
        parse_arg_token(p, &call_args[arg_count].tag, &call_args[arg_count].payload);
      }
      arg_count++;
      p = comma ? (comma + 1) : NULL;
    }
  }

  tsfg_aot_bootstrap(e);
  if (tsfg_rt_get_trap(e) != 0) {
    int32_t btr = tsfg_rt_get_trap(e);
    uint64_t rem = tsfg_rt_get_fuel(e);
    uint64_t consumed = fuel >= rem ? (fuel - rem) : 0;
    printf("{\\"status\\":\\"trap\\",\\"trap\\":%d,\\"code\\":\\"%s\\",\\"fuelConsumed\\":%llu}\\n", btr, tsfg_trap_code_name(btr), (unsigned long long)consumed);
    tsfg_engine_destroy(e);
    return 2;
  }
  if (tsfg_rt_has_exc(e) != 0) {
    TsfgVal ex = tsfg_rt_take_exc(e);
    uint64_t rem = tsfg_rt_get_fuel(e);
    uint64_t consumed = fuel >= rem ? (fuel - rem) : 0;
    printf("{\\"status\\":\\"managed_exception\\",\\"code\\":\\"r01-e-uncaught\\",\\"tag\\":%u,\\"i32\\":%d,\\"fuelConsumed\\":%llu}\\n", (unsigned)ex.tag, ex.tag == 9 ? 0 : (int32_t)(uint32_t)ex.payload, (unsigned long long)consumed);
    tsfg_engine_destroy(e);
    return 2;
  }

  TsfgVal out_val = {0, 0, 0, 0};
  int matched = 0;
${cases.join(' else ')}
  if (!matched) {
    fprintf(stderr, "tsfg-aot: exported function '%s' not found\\n", entry_name);
    tsfg_engine_destroy(e);
    return 2;
  }

  int exit_code = 0;
  int32_t tr = tsfg_rt_get_trap(e);
  uint64_t rem_fuel = tsfg_rt_get_fuel(e);
  uint64_t fuel_consumed = fuel >= rem_fuel ? (fuel - rem_fuel) : 0;
  if (tr != 0) {
    printf("{\\"status\\":\\"trap\\",\\"trap\\":%d,\\"code\\":\\"%s\\",\\"fuelConsumed\\":%llu}\\n", tr, tsfg_trap_code_name(tr), (unsigned long long)fuel_consumed);
    exit_code = 2;
  } else if (tsfg_rt_has_exc(e) != 0) {
    TsfgVal ex = tsfg_rt_take_exc(e);
    printf("{\\"status\\":\\"managed_exception\\",\\"code\\":\\"r01-e-uncaught\\",\\"tag\\":%u,\\"i32\\":%d,\\"fuelConsumed\\":%llu}\\n", (unsigned)ex.tag, ex.tag == 9 ? 0 : (int32_t)(uint32_t)ex.payload, (unsigned long long)fuel_consumed);
    exit_code = 2;
  } else {
    uint64_t spay = (out_val.tag == 9) ? 0ULL : out_val.payload;
    printf("{\\"status\\":\\"ok\\",\\"tag\\":%u,\\"i32\\":%d,\\"i64\\":%lld,\\"i64Str\\":\\"%lld\\",\\"u32\\":%u,\\"u64\\":%llu,\\"u64Str\\":\\"%llu\\",\\"f32Bits\\":\\"%08x\\",\\"f64Bits\\":\\"%016llx\\",\\"bool\\":%s,\\"fuelConsumed\\":%llu",
      (unsigned)out_val.tag,
      (int32_t)(uint32_t)spay,
      (long long)(int64_t)spay,
      (long long)(int64_t)spay,
      (unsigned)(uint32_t)spay,
      (unsigned long long)spay,
      (unsigned long long)spay,
      (unsigned)(uint32_t)spay,
      (unsigned long long)spay,
      spay != 0 ? "true" : "false",
      (unsigned long long)fuel_consumed);
    if (out_val.tag == 9) {
      void *sptr = (void *)(uintptr_t)out_val.payload;
      uint32_t slen = sptr ? tsfg_rt_string_len(sptr) : 0u;
      printf(",\\"str\\":\\"");
      for (uint32_t si = 0; si < slen; si++) {
        uint16_t cu = (uint16_t)tsfg_rt_string_char_code_at(e, sptr, si);
        if (cu == '"') fputs("\\\\\\"", stdout);
        else if (cu == '\\\\') fputs("\\\\\\\\", stdout);
        else if (cu == '\\b') fputs("\\\\b", stdout);
        else if (cu == '\\f') fputs("\\\\f", stdout);
        else if (cu == '\\n') fputs("\\\\n", stdout);
        else if (cu == '\\r') fputs("\\\\r", stdout);
        else if (cu == '\\t') fputs("\\\\t", stdout);
        else if (cu < 0x20u) printf("\\\\u%04x", (unsigned)cu);
        else if (cu < 0x80u) putchar((int)cu);
        else if (cu >= 0xD800u && cu <= 0xDBFFu && si + 1u < slen) {
          uint16_t lo = (uint16_t)tsfg_rt_string_char_code_at(e, sptr, si + 1u);
          if (lo >= 0xDC00u && lo <= 0xDFFFu) {
            uint32_t cp = 0x10000u + (((uint32_t)(cu - 0xD800u) << 10) | (uint32_t)(lo - 0xDC00u));
            putchar((int)(0xF0u | (cp >> 18)));
            putchar((int)(0x80u | ((cp >> 12) & 0x3Fu)));
            putchar((int)(0x80u | ((cp >> 6) & 0x3Fu)));
            putchar((int)(0x80u | (cp & 0x3Fu)));
            si++;
          } else {
            printf("\\\\u%04x", (unsigned)cu);
          }
        } else if (cu >= 0xD800u && cu <= 0xDFFFu) {
          printf("\\\\u%04x", (unsigned)cu);
        } else if (cu < 0x800u) {
          putchar((int)(0xC0u | (cu >> 6)));
          putchar((int)(0x80u | (cu & 0x3Fu)));
        } else {
          putchar((int)(0xE0u | (cu >> 12)));
          putchar((int)(0x80u | ((cu >> 6) & 0x3Fu)));
          putchar((int)(0x80u | (cu & 0x3Fu)));
        }
      }
      printf("\\",\\"stringLen\\":%u,\\"stringUnits\\":[", slen);
      for (uint32_t si = 0; si < slen; si++) {
        if (si > 0) printf(",");
        printf("%u", (unsigned)tsfg_rt_string_char_code_at(e, sptr, si));
      }
      printf("]");
    }
    printf("}\\n");
  }
  tsfg_engine_destroy(e);
  return exit_code;
}
`;
}

function generateCommonExeHarnessC(aotMeta, defaultEntry) {
  const decls = [];
  const cases = [];

  for (const [name, info] of Object.entries(aotMeta.exports ?? {})) {
    const params = ['void *', 'uint16_t *', 'uint64_t *'];
    const callArgs = ['e', '&ot', '&op'];
    for (let i = 0; i < info.paramCount; i++) {
      params.push('uint16_t', 'uint64_t');
      callArgs.push(`arg_tags[${i}]`, `arg_pays[${i}]`);
    }
    decls.push(`extern void ${info.sym}(${params.join(', ')});`);
    const safeName = name.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
    cases.push(`  if (strcmp(entry_name, "${safeName}") == 0) {
    matched = 1;
    ${info.sym}(${callArgs.join(', ')});
  }`);
  }

  return `${C_COMMON_ENGINE_EXTERNS}
${decls.join('\n')}
${ARG_PARSER_C}

int main(int argc, char **argv) {
  const char *entry_name = "${defaultEntry.replace(/\\/g, '\\\\').replace(/"/g, '\\"')}";
  const char *args_csv = NULL;
  uint64_t fuel = 100000;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--entry") == 0 && i + 1 < argc) entry_name = argv[++i];
    else if (strcmp(argv[i], "--args") == 0 && i + 1 < argc) args_csv = argv[++i];
    else if (strcmp(argv[i], "--fuel") == 0 && i + 1 < argc) fuel = strtoull(argv[++i], NULL, 10);
  }

  void *e = tsfg_eng_create();
  if (!e) {
    fprintf(stderr, "tsfg-aot: failed to create runtime engine\\n");
    return 11;
  }
  tsfg_eng_reset(e, fuel, 64);

  uint16_t arg_tags[32];
  uint64_t arg_pays[32];
  for (int i = 0; i < 32; i++) { arg_tags[i] = 0; arg_pays[i] = 0; }
  if (args_csv != NULL && args_csv[0] != '\\0') {
    char buf[4096];
    strncpy(buf, args_csv, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\\0';
    int idx = 0;
    char *p = buf;
    while (p && *p && idx < 32) {
      char *comma = strchr(p, ',');
      if (comma) *comma = '\\0';
      if (strncmp(p, "string:", 7) == 0) {
        const char *s = p + 7;
        uint32_t slen = (uint32_t)strlen(s);
        uint16_t u16buf[1024];
        uint32_t n = slen < 1024 ? slen : 1024;
        for (uint32_t k = 0; k < n; k++) u16buf[k] = (uint16_t)(unsigned char)s[k];
        arg_tags[idx] = 9;
        arg_pays[idx] = tsfg_eng_str_from_u16(e, u16buf, n);
      } else {
        parse_arg_token(p, &arg_tags[idx], &arg_pays[idx]);
      }
      idx++;
      p = comma ? (comma + 1) : NULL;
    }
  }

  aot_cmn_bootstrap(e);
  if (tsfg_eng_trap(e) != 0) {
    uint32_t btr = tsfg_eng_trap(e);
    printf("{\\"status\\":\\"trap\\",\\"trap\\":%u,\\"code\\":\\"%s\\",\\"fuelConsumed\\":%llu}\\n", btr, tsfg_trap_code_name((int32_t)btr), (unsigned long long)tsfg_eng_fuel_consumed(e));
    tsfg_eng_destroy(e);
    return 2;
  }
  if (tsfg_eng_has_exc(e) != 0) {
    uint16_t et = tsfg_eng_take_exc_tag(e);
    uint64_t ep = tsfg_eng_take_exc_payload(e);
    printf("{\\"status\\":\\"managed_exception\\",\\"code\\":\\"r01-e-uncaught\\",\\"tag\\":%u,\\"i32\\":%d,\\"fuelConsumed\\":%llu}\\n", (unsigned)et, et == 9 ? 0 : (int32_t)(uint32_t)ep, (unsigned long long)tsfg_eng_fuel_consumed(e));
    tsfg_eng_destroy(e);
    return 2;
  }

  uint16_t ot = 0;
  uint64_t op = 0;
  int matched = 0;
${cases.join(' else ')}
  if (!matched) {
    fprintf(stderr, "tsfg-aot: exported function '%s' not found\\n", entry_name);
    tsfg_eng_destroy(e);
    return 2;
  }

  int exit_code = 0;
  uint32_t tr = tsfg_eng_trap(e);
  uint64_t fuel_consumed = tsfg_eng_fuel_consumed(e);
  if (tr != 0) {
    printf("{\\"status\\":\\"trap\\",\\"trap\\":%u,\\"code\\":\\"%s\\",\\"fuelConsumed\\":%llu}\\n", tr, tsfg_trap_code_name((int32_t)tr), (unsigned long long)fuel_consumed);
    exit_code = 2;
  } else if (tsfg_eng_has_exc(e) != 0) {
    uint16_t et = tsfg_eng_take_exc_tag(e);
    uint64_t ep = tsfg_eng_take_exc_payload(e);
    printf("{\\"status\\":\\"managed_exception\\",\\"code\\":\\"r01-e-uncaught\\",\\"tag\\":%u,\\"i32\\":%d,\\"fuelConsumed\\":%llu}\\n", (unsigned)et, et == 9 ? 0 : (int32_t)(uint32_t)ep, (unsigned long long)fuel_consumed);
    exit_code = 2;
  } else {
    uint64_t spay = (ot == 9) ? 0ULL : op;
    printf("{\\"status\\":\\"ok\\",\\"tag\\":%u,\\"i32\\":%d,\\"i64\\":%lld,\\"i64Str\\":\\"%lld\\",\\"u32\\":%u,\\"u64\\":%llu,\\"u64Str\\":\\"%llu\\",\\"f32Bits\\":\\"%08x\\",\\"f64Bits\\":\\"%016llx\\",\\"bool\\":%s,\\"fuelConsumed\\":%llu",
      (unsigned)ot,
      (int32_t)(uint32_t)spay,
      (long long)(int64_t)spay,
      (long long)(int64_t)spay,
      (unsigned)(uint32_t)spay,
      (unsigned long long)spay,
      (unsigned long long)spay,
      (unsigned)(uint32_t)spay,
      (unsigned long long)spay,
      spay != 0 ? "true" : "false",
      (unsigned long long)fuel_consumed);
    if (ot == 9) {
      uint32_t slen = tsfg_eng_str_len(e, op);
      printf(",\\"str\\":\\"");
      for (uint32_t si = 0; si < slen; si++) {
        uint16_t cu = tsfg_eng_str_get_u16(e, op, si);
        if (cu == '"') fputs("\\\\\\"", stdout);
        else if (cu == '\\\\') fputs("\\\\\\\\", stdout);
        else if (cu == '\\b') fputs("\\\\b", stdout);
        else if (cu == '\\f') fputs("\\\\f", stdout);
        else if (cu == '\\n') fputs("\\\\n", stdout);
        else if (cu == '\\r') fputs("\\\\r", stdout);
        else if (cu == '\\t') fputs("\\\\t", stdout);
        else if (cu < 0x20u) printf("\\\\u%04x", (unsigned)cu);
        else if (cu < 0x80u) putchar((int)cu);
        else if (cu >= 0xD800u && cu <= 0xDBFFu && si + 1u < slen) {
          uint16_t lo = tsfg_eng_str_get_u16(e, op, si + 1u);
          if (lo >= 0xDC00u && lo <= 0xDFFFu) {
            uint32_t cp = 0x10000u + (((uint32_t)(cu - 0xD800u) << 10) | (uint32_t)(lo - 0xDC00u));
            putchar((int)(0xF0u | (cp >> 18)));
            putchar((int)(0x80u | ((cp >> 12) & 0x3Fu)));
            putchar((int)(0x80u | ((cp >> 6) & 0x3Fu)));
            putchar((int)(0x80u | (cp & 0x3Fu)));
            si++;
          } else {
            printf("\\\\u%04x", (unsigned)cu);
          }
        } else if (cu >= 0xD800u && cu <= 0xDFFFu) {
          printf("\\\\u%04x", (unsigned)cu);
        } else if (cu < 0x800u) {
          putchar((int)(0xC0u | (cu >> 6)));
          putchar((int)(0x80u | (cu & 0x3Fu)));
        } else {
          putchar((int)(0xE0u | (cu >> 12)));
          putchar((int)(0x80u | ((cu >> 6) & 0x3Fu)));
          putchar((int)(0x80u | (cu & 0x3Fu)));
        }
      }
      printf("\\",\\"stringLen\\":%u,\\"stringUnits\\":[", slen);
      for (uint32_t si = 0; si < slen; si++) {
        if (si > 0) printf(",");
        printf("%u", (unsigned)tsfg_eng_str_get_u16(e, op, si));
      }
      printf("]");
    }
    printf("}\\n");
  }
  tsfg_eng_destroy(e);
  return exit_code;
}
`;
}

/**
 * Generate a lightweight shared-host C shim for `mode: 'hot-dll'` / `'hot-so'`.
 * Links ONLY `module.obj` + `shim.obj` (ZERO `tsfg_runtime.lib` duplication!) and
 * forwards every `tsfg_rt_*` call directly through the host's live `TsfgHostApi`
 * table on ONE shared `GenGc` heap, remapping module-local function indices via
 * `g_cell_map` while passing closure-sourced host cell IDs (bit 31 set) straight through.
 */
function generateHotHostShimC(aotMeta, exportAttr, meta = {}) {
  const abiHashStr = typeof meta.abiHash === 'string' ? meta.abiHash : '';
  const staticSchemaHashStr = typeof meta.staticSchemaHash === 'string' ? meta.staticSchemaHash : '';
  const moduleGlobalCount = Number.isInteger(meta.globalCount) ? meta.globalCount : 0;

  const exportDecls = [];
  const exportWrappers = [];
  for (const [name, info] of Object.entries(aotMeta.exports ?? {})) {
    const safeSym = name.replace(/[^a-zA-Z0-9_]/g, '_');
    exportDecls.push(`extern int32_t ${info.hotSym}(void *eng, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);`);
    exportWrappers.push(`${exportAttr} int32_t tsfg_hot_export_${safeSym}(void *eng, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out_val) {
  return ${info.hotSym}(eng, env, args, argc, out_val);
}`);
  }

  return `#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

typedef struct TsfgVal {
  uint16_t tag;
  uint16_t flags;
  uint32_t aux;
  uint64_t payload;
} TsfgVal;

typedef struct TsfgStringView {
  const uint8_t *ptr;
  size_t len;
} TsfgStringView;

typedef struct TsfgAotShadowFrame {
  uint64_t code_id;
  uint32_t pc_offset;
  uint32_t reserved;
  uint8_t *frame_mem;
  size_t   frame_len;
  struct TsfgAotShadowFrame *prev;
} TsfgAotShadowFrame;

typedef int32_t (*TsfgHotNativeFn)(
  void *eng,
  void *env_obj,
  const TsfgVal *args,
  uint32_t argc,
  TsfgVal *out_val
);

typedef struct TsfgHostApi {
  uint32_t abi_version;
  uint32_t struct_size;
  void     (*reset_call)(void *eng, uint64_t fuel, uint32_t max_depth);
  uint64_t (*get_fuel)(void *eng);
  int32_t  (*fuel_step)(void *eng, uint32_t cost);
  void     (*set_trap)(void *eng, int32_t trap_code);
  int32_t  (*get_trap)(void *eng);
  void     (*throw_val)(void *eng, TsfgVal payload);
  int32_t  (*has_exc)(void *eng);
  TsfgVal  (*take_exc)(void *eng);
  void     (*push_shadow_frame)(void *eng, TsfgAotShadowFrame *frame);
  void     (*pop_shadow_frame)(void *eng, TsfgAotShadowFrame *frame);
  void     (*gc_safepoint)(void *eng);
  void*    (*alloc_obj)(void *eng, uint64_t type_id, uint32_t scalar_fields, uint32_t ref_fields);
  uint64_t (*obj_type_id)(void *obj);
  uint64_t (*obj_get_scalar)(void *obj, uint32_t idx);
  void     (*obj_set_scalar)(void *obj, uint32_t idx, uint64_t val);
  void*    (*obj_get_ref)(void *obj, uint32_t idx);
  void     (*obj_set_ref)(void *eng, void *obj, uint32_t idx, void *child);
  void*    (*alloc_array)(void *eng, uint32_t initial_len);
  uint32_t (*array_len)(void *arr);
  TsfgVal  (*array_get)(void *eng, void *arr, uint32_t idx);
  void     (*array_set)(void *eng, void *arr, uint32_t idx, TsfgVal val);
  uint32_t (*array_push)(void *eng, void *arr, TsfgVal val);
  TsfgVal  (*array_pop)(void *eng, void *arr);
  void     (*array_resize)(void *eng, void *arr, uint32_t new_len);
  void*    (*alloc_span)(void *eng, void *arr, uint32_t start, uint32_t len, uint32_t is_mut);
  void     (*span_release)(void *eng, void *span_obj);
  uint32_t (*span_len)(void *eng, void *span_obj);
  TsfgVal  (*span_get)(void *eng, void *span_obj, uint32_t idx);
  void     (*span_set)(void *eng, void *span_obj, uint32_t idx, TsfgVal val);
  void*    (*alloc_string_u16)(void *eng, const uint16_t *units, uint32_t len);
  uint32_t (*string_len)(void *str);
  uint32_t (*string_char_code_at)(void *eng, void *str, uint32_t idx);
  void*    (*string_concat)(void *eng, void *a, void *b);
  void*    (*string_slice)(void *eng, void *s, int32_t start, int32_t end);
  int32_t  (*string_to_strict_view)(void *eng, void *str, TsfgStringView *out_view);
  void*    (*val_to_string_parts)(void *eng, uint16_t tag, uint64_t payload);
  void*    (*alloc_env)(void *eng, uint32_t slot_count, void *parent_env);
  void*    (*alloc_closure)(void *eng, uint32_t fn_id, void *env_obj);
  void*    (*alloc_map)(void *eng);
  TsfgVal  (*map_get)(void *eng, void *map_obj, TsfgVal key);
  void     (*map_set)(void *eng, void *map_obj, TsfgVal key, TsfgVal val);
  int32_t  (*map_has)(void *eng, void *map_obj, TsfgVal key);
  int32_t  (*map_delete)(void *eng, void *map_obj, TsfgVal key);
  uint32_t (*map_size)(void *map_obj);
  void*    (*alloc_set)(void *eng);
  void     (*set_add)(void *eng, void *set_obj, TsfgVal val);
  int32_t  (*set_has)(void *eng, void *set_obj, TsfgVal val);
  int32_t  (*set_delete)(void *eng, void *set_obj, TsfgVal val);
  uint32_t (*set_size)(void *set_obj);
  TsfgVal  (*global_get)(void *eng, uint32_t slot);
  void     (*global_set)(void *eng, uint32_t slot, TsfgVal val);
  int32_t  (*div_i32)(void *eng, int32_t a, int32_t b);
  int32_t  (*rem_i32)(void *eng, int32_t a, int32_t b);
  int64_t  (*div_i64)(void *eng, int64_t a, int64_t b);
  int64_t  (*rem_i64)(void *eng, int64_t a, int64_t b);
  int32_t  (*shift_check)(void *eng, int64_t count, uint32_t bit_width);
  int32_t  (*register_hot_native)(void *eng, uint32_t fn_id, TsfgHotNativeFn fn_ptr);
  uint32_t (*register_dynamic_hot_fn)(void *eng, TsfgHotNativeFn fn_ptr);
  int32_t  (*call_hot)(void *eng, uint32_t fn_id, void *env_obj, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);
  void     (*map_clear)(void *eng, void *map_obj);
  void     (*set_clear)(void *eng, void *set_obj);
  uint32_t (*enter_nested_budget)(void *eng, uint64_t fuel, uint32_t rem_depth);
  void     (*leave_nested_budget)(void *eng, uint32_t prev_max_depth);
  int32_t  (*call_hot_local)(void *eng, TsfgHotNativeFn fn_ptr, void *env_obj, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);
  void*    (*string_to_case)(void *eng, void *s, int32_t to_upper);
  void     (*console_write)(void *eng, void *str, int32_t level);
  uint32_t (*string_view_byte_len)(void *eng, void *str);
  uint32_t (*string_view_byte_at)(void *eng, void *str, int32_t idx);
  void*    (*string_to_lossy_view)(void *eng, void *str);
  void*    (*map_entries)(void *eng, void *map_obj);
  void*    (*set_values)(void *eng, void *set_obj);
  float    (*round_f16)(double val);
  uint32_t (*f16_to_u16_bits)(float val);
  float    (*u16_bits_to_f16)(uint32_t bits);
} TsfgHostApi;

extern uint32_t tsfg_hot_module_fn_count(void);
extern void *tsfg_hot_module_get_fn(uint32_t local_idx);
${exportDecls.join('\n')}

static const TsfgHostApi *g_host_api = NULL;
static uint32_t g_cell_map_static[8192];
static uint32_t *g_cell_map_ptr = g_cell_map_static;
static uint32_t g_cell_map_len = 0u;

${exportAttr} const char *tsfg_aot_abi_hash(void) { return "${abiHashStr}"; }
${exportAttr} const char *tsfg_aot_static_schema_hash(void) { return "${staticSchemaHashStr}"; }
${exportAttr} uint32_t tsfg_aot_module_global_count(void) { return ${moduleGlobalCount}u; }

${exportAttr} int32_t tsfg_hot_bind_host_api(const TsfgHostApi *api) {
  if (!api || api->abi_version != 1u || api->struct_size != (uint32_t)sizeof(TsfgHostApi)) {
    return -1;
  }
  g_host_api = api;
  return 0;
}

static void tsfg_hot_free_cell_map(void) {
  if (g_cell_map_ptr != g_cell_map_static) {
    free(g_cell_map_ptr);
    g_cell_map_ptr = g_cell_map_static;
  }
  g_cell_map_len = 0u;
}

#if defined(_WIN32)
int __stdcall DllMain(void *hinst, unsigned long reason, void *reserved) {
  (void)hinst;
  (void)reserved;
  if (reason == 0ul) {
    tsfg_hot_free_cell_map();
  }
  return 1;
}
#else
__attribute__((destructor)) static void tsfg_hot_so_fini(void) {
  tsfg_hot_free_cell_map();
}
#endif

${exportAttr} void tsfg_hot_bind_cell_map(const uint32_t *map, uint32_t count) {
  if (!map || count == 0u) {
    tsfg_hot_free_cell_map();
    return;
  }
  if (count <= 8192u) {
    tsfg_hot_free_cell_map();
    memcpy(g_cell_map_static, map, (size_t)count * sizeof(uint32_t));
    g_cell_map_ptr = g_cell_map_static;
    g_cell_map_len = count;
  } else {
    uint32_t *buf = (uint32_t *)malloc((size_t)count * sizeof(uint32_t));
    if (!buf) {
      g_cell_map_len = 0u;
      return;
    }
    memcpy(buf, map, (size_t)count * sizeof(uint32_t));
    if (g_cell_map_ptr != g_cell_map_static) free(g_cell_map_ptr);
    g_cell_map_ptr = buf;
    g_cell_map_len = count;
  }
}

/* Forward every tsfg_rt_* symbol invoked by module.obj straight to the host's TsfgHostApi! */
void tsfg_rt_reset_call(void *eng, uint64_t fuel, uint32_t max_depth) { if (g_host_api) g_host_api->reset_call(eng, fuel, max_depth); }
uint32_t tsfg_rt_enter_nested_budget(void *eng, uint64_t fuel, uint32_t rem_depth) { return g_host_api ? g_host_api->enter_nested_budget(eng, fuel, rem_depth) : 64u; }
void tsfg_rt_leave_nested_budget(void *eng, uint32_t prev_max_depth) { if (g_host_api) g_host_api->leave_nested_budget(eng, prev_max_depth); }
int32_t tsfg_rt_fuel_step(void *eng, uint32_t cost) { return g_host_api ? g_host_api->fuel_step(eng, cost) : 13; }
void tsfg_rt_set_trap(void *eng, int32_t trap_code) { if (g_host_api) g_host_api->set_trap(eng, trap_code); }
int32_t tsfg_rt_get_trap(void *eng) { return g_host_api ? g_host_api->get_trap(eng) : 13; }
void tsfg_rt_throw(void *eng, TsfgVal payload) { if (g_host_api) g_host_api->throw_val(eng, payload); }
int32_t tsfg_rt_has_exc(void *eng) { return g_host_api ? g_host_api->has_exc(eng) : 0; }
TsfgVal tsfg_rt_take_exc(void *eng) { TsfgVal u = {0,0,0,0}; return g_host_api ? g_host_api->take_exc(eng) : u; }
void tsfg_rt_push_shadow_frame(void *eng, TsfgAotShadowFrame *frame) { if (g_host_api) g_host_api->push_shadow_frame(eng, frame); }
void tsfg_rt_pop_shadow_frame(void *eng, TsfgAotShadowFrame *frame) { if (g_host_api) g_host_api->pop_shadow_frame(eng, frame); }
void tsfg_rt_gc_safepoint(void *eng) { if (g_host_api) g_host_api->gc_safepoint(eng); }

void *tsfg_rt_alloc_obj(void *eng, uint64_t type_id, uint32_t scalar_fields, uint32_t ref_fields) {
  return g_host_api ? g_host_api->alloc_obj(eng, type_id, scalar_fields, ref_fields) : NULL;
}
uint64_t tsfg_rt_obj_type_id(void *obj) { return g_host_api ? g_host_api->obj_type_id(obj) : 0; }
uint64_t tsfg_rt_obj_get_scalar(void *obj, uint32_t idx) { return g_host_api ? g_host_api->obj_get_scalar(obj, idx) : 0; }
void tsfg_rt_obj_set_scalar(void *obj, uint32_t idx, uint64_t val) { if (g_host_api) g_host_api->obj_set_scalar(obj, idx, val); }
void *tsfg_rt_obj_get_ref(void *obj, uint32_t idx) { return g_host_api ? g_host_api->obj_get_ref(obj, idx) : NULL; }
void tsfg_rt_obj_set_ref(void *eng, void *obj, uint32_t idx, void *child) { if (g_host_api) g_host_api->obj_set_ref(eng, obj, idx, child); }

void *tsfg_rt_alloc_array(void *eng, uint32_t initial_len) { return g_host_api ? g_host_api->alloc_array(eng, initial_len) : NULL; }
uint32_t tsfg_rt_array_len(void *arr) { return g_host_api ? g_host_api->array_len(arr) : 0u; }
TsfgVal tsfg_rt_array_get(void *eng, void *arr, uint32_t idx) { TsfgVal u = {0,0,0,0}; return g_host_api ? g_host_api->array_get(eng, arr, idx) : u; }
void tsfg_rt_array_set(void *eng, void *arr, uint32_t idx, TsfgVal val) { if (g_host_api) g_host_api->array_set(eng, arr, idx, val); }
uint32_t tsfg_rt_array_push(void *eng, void *arr, TsfgVal val) { return g_host_api ? g_host_api->array_push(eng, arr, val) : 0u; }
TsfgVal tsfg_rt_array_pop(void *eng, void *arr) { TsfgVal u = {0,0,0,0}; return g_host_api ? g_host_api->array_pop(eng, arr) : u; }
void tsfg_rt_array_resize(void *eng, void *arr, uint32_t new_len) { if (g_host_api) g_host_api->array_resize(eng, arr, new_len); }

void *tsfg_rt_alloc_span(void *eng, void *arr, uint32_t start, uint32_t len, uint32_t is_mut) {
  return g_host_api ? g_host_api->alloc_span(eng, arr, start, len, is_mut) : NULL;
}
void tsfg_rt_span_release(void *eng, void *span_obj) { if (g_host_api) g_host_api->span_release(eng, span_obj); }
uint32_t tsfg_rt_span_len(void *eng, void *span_obj) { return g_host_api ? g_host_api->span_len(eng, span_obj) : 0u; }
TsfgVal tsfg_rt_span_get(void *eng, void *span_obj, uint32_t idx) { TsfgVal u = {0,0,0,0}; return g_host_api ? g_host_api->span_get(eng, span_obj, idx) : u; }
void tsfg_rt_span_set(void *eng, void *span_obj, uint32_t idx, TsfgVal val) { if (g_host_api) g_host_api->span_set(eng, span_obj, idx, val); }

void *tsfg_rt_alloc_string_u16(void *eng, const uint16_t *units, uint32_t len) { return g_host_api ? g_host_api->alloc_string_u16(eng, units, len) : NULL; }
uint32_t tsfg_rt_string_len(void *str) { return g_host_api ? g_host_api->string_len(str) : 0u; }
uint32_t tsfg_rt_string_char_code_at(void *eng, void *str, uint32_t idx) { return g_host_api ? g_host_api->string_char_code_at(eng, str, idx) : 0u; }
void *tsfg_rt_string_concat(void *eng, void *a, void *b) { return g_host_api ? g_host_api->string_concat(eng, a, b) : NULL; }
void *tsfg_rt_string_slice(void *eng, void *s, int32_t start, int32_t end) { return g_host_api ? g_host_api->string_slice(eng, s, start, end) : NULL; }
void *tsfg_rt_string_to_case(void *eng, void *s, int32_t to_upper) { return g_host_api ? g_host_api->string_to_case(eng, s, to_upper) : NULL; }
void tsfg_rt_console_write(void *eng, void *str, int32_t level) { if (g_host_api) g_host_api->console_write(eng, str, level); }
int32_t tsfg_rt_string_to_strict_view(void *eng, void *str, TsfgStringView *out_view) { return g_host_api ? g_host_api->string_to_strict_view(eng, str, out_view) : 13; }
uint32_t tsfg_rt_string_view_byte_len(void *eng, void *str) { return g_host_api ? g_host_api->string_view_byte_len(eng, str) : 0u; }
uint32_t tsfg_rt_string_view_byte_at(void *eng, void *str, int32_t idx) { return g_host_api ? g_host_api->string_view_byte_at(eng, str, idx) : 0u; }
void *tsfg_rt_string_to_lossy_view(void *eng, void *str) { return g_host_api ? g_host_api->string_to_lossy_view(eng, str) : NULL; }
void *tsfg_rt_map_entries(void *eng, void *map_obj) { return g_host_api ? g_host_api->map_entries(eng, map_obj) : NULL; }
void *tsfg_rt_set_values(void *eng, void *set_obj) { return g_host_api ? g_host_api->set_values(eng, set_obj) : NULL; }
float tsfg_rt_round_f16(double val) { return g_host_api ? g_host_api->round_f16(val) : (float)val; }
uint32_t tsfg_rt_f16_to_u16_bits(float val) { return g_host_api ? g_host_api->f16_to_u16_bits(val) : 0u; }
float tsfg_rt_u16_bits_to_f16(uint32_t bits) { return g_host_api ? g_host_api->u16_bits_to_f16(bits) : 0.0f; }
void *tsfg_rt_val_to_string_parts(void *eng, uint16_t tag, uint64_t payload) { return g_host_api ? g_host_api->val_to_string_parts(eng, tag, payload) : NULL; }
void *tsfg_rt_alloc_env(void *eng, uint32_t slot_count, void *parent_env) { return g_host_api ? g_host_api->alloc_env(eng, slot_count, parent_env) : NULL; }

void *tsfg_rt_alloc_closure(void *eng, uint32_t fn_id, void *env_obj) {
  if (!g_host_api) return NULL;
  uint32_t mapped = (fn_id < g_cell_map_len) ? g_cell_map_ptr[fn_id] : 0xFFFFFFFFu;
  if (mapped != 0xFFFFFFFFu) {
    return g_host_api->alloc_closure(eng, mapped, env_obj);
  }
  TsfgHotNativeFn local_fn = (TsfgHotNativeFn)tsfg_hot_module_get_fn(fn_id);
  if (!local_fn) return NULL;
  uint32_t dyn_id = g_host_api->register_dynamic_hot_fn(eng, local_fn);
  if (dyn_id == 0xFFFFFFFFu) return NULL;
  return g_host_api->alloc_closure(eng, dyn_id, env_obj);
}

void *tsfg_rt_alloc_map(void *eng) { return g_host_api ? g_host_api->alloc_map(eng) : NULL; }
TsfgVal tsfg_rt_map_get(void *eng, void *map_obj, TsfgVal key) { TsfgVal u = {0,0,0,0}; return g_host_api ? g_host_api->map_get(eng, map_obj, key) : u; }
void tsfg_rt_map_set(void *eng, void *map_obj, TsfgVal key, TsfgVal val) { if (g_host_api) g_host_api->map_set(eng, map_obj, key, val); }
int32_t tsfg_rt_map_has(void *eng, void *map_obj, TsfgVal key) { return g_host_api ? g_host_api->map_has(eng, map_obj, key) : 0; }
int32_t tsfg_rt_map_delete(void *eng, void *map_obj, TsfgVal key) { return g_host_api ? g_host_api->map_delete(eng, map_obj, key) : 0; }
uint32_t tsfg_rt_map_size(void *map_obj) { return g_host_api ? g_host_api->map_size(map_obj) : 0u; }
void tsfg_rt_map_clear(void *eng, void *map_obj) { if (g_host_api) g_host_api->map_clear(eng, map_obj); }

void *tsfg_rt_alloc_set(void *eng) { return g_host_api ? g_host_api->alloc_set(eng) : NULL; }
void tsfg_rt_set_add(void *eng, void *set_obj, TsfgVal val) { if (g_host_api) g_host_api->set_add(eng, set_obj, val); }
int32_t tsfg_rt_set_has(void *eng, void *set_obj, TsfgVal val) { return g_host_api ? g_host_api->set_has(eng, set_obj, val) : 0; }
int32_t tsfg_rt_set_delete(void *eng, void *set_obj, TsfgVal val) { return g_host_api ? g_host_api->set_delete(eng, set_obj, val) : 0; }
uint32_t tsfg_rt_set_size(void *set_obj) { return g_host_api ? g_host_api->set_size(set_obj) : 0u; }
void tsfg_rt_set_clear(void *eng, void *set_obj) { if (g_host_api) g_host_api->set_clear(eng, set_obj); }

TsfgVal tsfg_rt_global_get(void *eng, uint32_t slot) { TsfgVal u = {0,0,0,0}; return g_host_api ? g_host_api->global_get(eng, slot) : u; }
void tsfg_rt_global_set(void *eng, uint32_t slot, TsfgVal val) { if (g_host_api) g_host_api->global_set(eng, slot, val); }

int32_t tsfg_rt_div_i32(void *eng, int32_t a, int32_t b) { return g_host_api ? g_host_api->div_i32(eng, a, b) : 0; }
int32_t tsfg_rt_rem_i32(void *eng, int32_t a, int32_t b) { return g_host_api ? g_host_api->rem_i32(eng, a, b) : 0; }
int64_t tsfg_rt_div_i64(void *eng, int64_t a, int64_t b) { return g_host_api ? g_host_api->div_i64(eng, a, b) : 0; }
int64_t tsfg_rt_rem_i64(void *eng, int64_t a, int64_t b) { return g_host_api ? g_host_api->rem_i64(eng, a, b) : 0; }
int32_t tsfg_rt_shift_check(void *eng, int64_t count, uint32_t bit_width) { return g_host_api ? g_host_api->shift_check(eng, count, bit_width) : 0; }

int32_t tsfg_rt_register_hot_native(void *eng, uint32_t fn_id, TsfgHotNativeFn fn_ptr) {
  return g_host_api ? g_host_api->register_hot_native(eng, fn_id, fn_ptr) : -1;
}

int32_t tsfg_rt_call_hot(void *eng, uint32_t fn_id, void *env_obj, const TsfgVal *args, uint32_t argc, TsfgVal *out_val) {
  if (!g_host_api) return 13;
  if ((fn_id & 0x80000000u) != 0u) {
    return g_host_api->call_hot(eng, fn_id & 0x7FFFFFFFu, env_obj, args, argc, out_val);
  }
  uint32_t mapped = (fn_id < g_cell_map_len) ? g_cell_map_ptr[fn_id] : 0xFFFFFFFFu;
  if (mapped != 0xFFFFFFFFu) {
    return g_host_api->call_hot(eng, mapped, env_obj, args, argc, out_val);
  }
  TsfgHotNativeFn local_fn = (TsfgHotNativeFn)tsfg_hot_module_get_fn(fn_id);
  if (local_fn) {
    return g_host_api->call_hot_local(eng, local_fn, env_obj, args, argc, out_val);
  }
  g_host_api->set_trap(eng, 13);
  return 13;
}
${exportWrappers.join('\n')}
`;
}

function generateSharedLibHarnessC(aotMeta, exportAttr, callPrefix, runtimeAbi, meta = {}) {
  const decls = [];
  const wrappers = [];
  const abiHashStr = typeof meta.abiHash === 'string' ? meta.abiHash : '';
  const staticSchemaHashStr = typeof meta.staticSchemaHash === 'string' ? meta.staticSchemaHash : '';
  const moduleGlobalCount = Number.isInteger(meta.globalCount) ? meta.globalCount : 0;

  if (runtimeAbi === 'tsfg_rt') {
    for (const [name, info] of Object.entries(aotMeta.exports ?? {})) {
      const safeSym = name.replace(/[^a-zA-Z0-9_]/g, '_');
      const pTypes = info.paramTypes ?? Array.from({ length: info.paramCount }, () => 'i32');
      const rSpec = cAbiTypeSpec(info.returnType ?? 'i32');
      decls.push(`extern int32_t ${info.hotSym}(void *eng, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);`);

      const cParams = ['void *e'];
      const packLines = [];
      for (let i = 0; i < info.paramCount; i++) {
        const pSpec = cAbiTypeSpec(pTypes[i] ?? 'i32');
        cParams.push(`${pSpec.cType} a${i}`);
        packLines.push(`  argv_buf[${i}].tag = ${pSpec.tag}; argv_buf[${i}].payload = ${pSpec.toPay(`a${i}`)};`);
      }
      const retLine = rSpec.cType === 'void' ? '' : `\n  return ${rSpec.fromPay('out_val.payload')};`;
      wrappers.push(`${exportAttr} int32_t tsfg_hot_export_${safeSym}(void *e, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out_val) {
  return ${info.hotSym}(e, env, args, argc, out_val);
}
${exportAttr} ${rSpec.cType} ${callPrefix}${safeSym}(${cParams.join(', ')}) {
  TsfgVal argv_buf[${Math.max(info.paramCount, 1)}];
  memset(argv_buf, 0, sizeof(argv_buf));
${packLines.join('\n')}
  TsfgVal out_val = {0, 0, 0, 0};
  ${info.hotSym}(e, NULL, argv_buf, ${info.paramCount}u, &out_val);${retLine}
}
${exportAttr} void tsfg_val_${safeSym}(void *e, uint16_t *out_tag, uint64_t *out_pay, uint32_t argc, const uint16_t *arg_tags, const uint64_t *arg_pays) {
  TsfgVal argv_buf[64];
  memset(argv_buf, 0, sizeof(argv_buf));
  uint32_t n = argc < 64u ? argc : 64u;
  for (uint32_t i = 0; i < n; i++) { argv_buf[i].tag = arg_tags[i]; argv_buf[i].payload = arg_pays[i]; }
  TsfgVal out_val = {0, 0, 0, 0};
  ${info.hotSym}(e, NULL, argv_buf, n, &out_val);
  *out_tag = out_val.tag;
  *out_pay = out_val.payload;
}`);
    }
    return `${C_TSFG_RT_EXTERNS}
typedef uint64_t TsfgHandle;
typedef uint64_t TsfgStringHandle;
static uint64_t tsfg_f64_to_bits(double v) { uint64_t b = 0; memcpy(&b, &v, sizeof(b)); return b; }
static double tsfg_bits_to_f64(uint64_t b) { double v = 0; memcpy(&v, &b, sizeof(v)); return v; }
static uint32_t tsfg_f32_to_bits(float v) { uint32_t b = 0; memcpy(&b, &v, sizeof(b)); return b; }
static float tsfg_bits_to_f32(uint32_t b) { float v = 0; memcpy(&v, &b, sizeof(v)); return v; }
static TsfgVal g_tsfg_stashed_exc = {0, 0, 0, 0};
static int g_tsfg_has_stashed_exc = 0;
${decls.join('\n')}
${exportAttr} void *tsfg_aot_create(void) {
  g_tsfg_has_stashed_exc = 0;
  void *e = tsfg_engine_create(16 * 1024 * 1024, 65536, 1);
  if (e) { tsfg_rt_reset_call(e, 100000, 64); tsfg_aot_bootstrap(e); }
  return e;
}
${exportAttr} void tsfg_aot_destroy(void *e) { g_tsfg_has_stashed_exc = 0; tsfg_engine_destroy(e); }
${exportAttr} uint32_t tsfg_aot_trap(void *e) { return (uint32_t)tsfg_rt_get_trap(e); }
${exportAttr} int32_t tsfg_aot_has_exc(void *e) { return g_tsfg_has_stashed_exc ? 1 : tsfg_rt_has_exc(e); }
${exportAttr} uint16_t tsfg_aot_take_exc_tag(void *e) {
  if (!g_tsfg_has_stashed_exc && tsfg_rt_has_exc(e)) {
    g_tsfg_stashed_exc = tsfg_rt_take_exc(e);
    g_tsfg_has_stashed_exc = 1;
  }
  return g_tsfg_has_stashed_exc ? g_tsfg_stashed_exc.tag : 0;
}
${exportAttr} uint64_t tsfg_aot_take_exc_payload(void *e) {
  if (g_tsfg_has_stashed_exc) {
    uint64_t p = g_tsfg_stashed_exc.payload;
    g_tsfg_has_stashed_exc = 0;
    return p;
  }
  return tsfg_rt_take_exc(e).payload;
}
${exportAttr} void tsfg_aot_clear_call_state(void *e, uint64_t fuel, uint32_t depth) {
  g_tsfg_has_stashed_exc = 0;
  tsfg_rt_reset_call(e, fuel, depth);
}
${exportAttr} const char *tsfg_aot_abi_hash(void) { return "${abiHashStr}"; }
${exportAttr} const char *tsfg_aot_static_schema_hash(void) { return "${staticSchemaHashStr}"; }
${exportAttr} uint32_t tsfg_aot_module_global_count(void) { return ${moduleGlobalCount}u; }
${exportAttr} uint32_t tsfg_aot_global_count(const void *e) { (void)e; return ${moduleGlobalCount}u; }
${exportAttr} int32_t tsfg_aot_global_is_init(void *e, uint32_t idx) {
  if (!e || idx >= ${moduleGlobalCount}u) return 0;
  return tsfg_rt_global_get(e, idx).tag != 0 ? 1 : 0;
}
${exportAttr} uint16_t tsfg_aot_global_get_tag(void *e, uint32_t idx) { return tsfg_rt_global_get(e, idx).tag; }
${exportAttr} uint64_t tsfg_aot_global_get_payload(void *e, uint32_t idx) { return tsfg_rt_global_get(e, idx).payload; }
${exportAttr} void tsfg_aot_global_set(void *e, uint32_t idx, uint16_t tag, uint64_t payload) {
  TsfgVal v = { tag, 0, 0, payload };
  tsfg_rt_global_set(e, idx, v);
}
${exportAttr} uint32_t tsfg_aot_str_len(void *e, TsfgStringHandle h) {
  (void)e;
  return h ? tsfg_rt_string_len((void *)(uintptr_t)h) : 0u;
}
${exportAttr} uint16_t tsfg_aot_str_get_u16(void *e, TsfgStringHandle h, uint32_t idx) {
  return (e && h) ? (uint16_t)tsfg_rt_string_char_code_at(e, (void *)(uintptr_t)h, idx) : 0u;
}
${exportAttr} TsfgStringHandle tsfg_aot_str_from_u16(void *e, const uint16_t *units, uint32_t len) {
  if (!e) return 0;
  return (TsfgStringHandle)(uintptr_t)tsfg_rt_alloc_string_u16(e, units, len);
}
/* ADR-0019: Strict RFC-3629 UTF-8 -> UTF-16 decode; returns 0 on any invalid UTF-8 sequence without trapping. */
${exportAttr} TsfgStringHandle tsfg_aot_str_from_utf8(void *e, const char *s, uint32_t len) {
  if (!e || len > 0x3FFFFFFFu) return 0;
  if (len == 0) return (TsfgStringHandle)(uintptr_t)tsfg_rt_alloc_string_u16(e, NULL, 0);
  if (!s) return 0;
  uint16_t stack_buf[512];
  uint16_t *buf = len <= 512 ? stack_buf : (uint16_t *)malloc((size_t)len * sizeof(uint16_t));
  if (!buf) return 0;
  const uint8_t *p = (const uint8_t *)s;
  uint32_t i = 0, out_len = 0;
  while (i < len) {
    uint8_t b0 = p[i];
    uint32_t cp = 0;
    if (b0 < 0x80u) { cp = b0; i += 1; }
    else if ((b0 & 0xE0u) == 0xC0u) {
      if (len - i < 2u) { if (buf != stack_buf) free(buf); return 0; }
      uint8_t b1 = p[i + 1];
      if ((b1 & 0xC0u) != 0x80u) { if (buf != stack_buf) free(buf); return 0; }
      cp = ((uint32_t)(b0 & 0x1Fu) << 6) | (uint32_t)(b1 & 0x3Fu);
      if (cp < 0x80u) { if (buf != stack_buf) free(buf); return 0; }
      i += 2;
    } else if ((b0 & 0xF0u) == 0xE0u) {
      if (len - i < 3u) { if (buf != stack_buf) free(buf); return 0; }
      uint8_t b1 = p[i + 1], b2 = p[i + 2];
      if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u) { if (buf != stack_buf) free(buf); return 0; }
      cp = ((uint32_t)(b0 & 0x0Fu) << 12) | ((uint32_t)(b1 & 0x3Fu) << 6) | (uint32_t)(b2 & 0x3Fu);
      if (cp < 0x800u || (cp >= 0xD800u && cp <= 0xDFFFu)) { if (buf != stack_buf) free(buf); return 0; }
      i += 3;
    } else if ((b0 & 0xF8u) == 0xF0u) {
      if (len - i < 4u) { if (buf != stack_buf) free(buf); return 0; }
      uint8_t b1 = p[i + 1], b2 = p[i + 2], b3 = p[i + 3];
      if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u || (b3 & 0xC0u) != 0x80u) { if (buf != stack_buf) free(buf); return 0; }
      cp = ((uint32_t)(b0 & 0x07u) << 18) | ((uint32_t)(b1 & 0x3Fu) << 12) | ((uint32_t)(b2 & 0x3Fu) << 6) | (uint32_t)(b3 & 0x3Fu);
      if (cp < 0x10000u || cp > 0x10FFFFu) { if (buf != stack_buf) free(buf); return 0; }
      i += 4;
    } else {
      if (buf != stack_buf) free(buf);
      return 0;
    }
    if (cp <= 0xFFFFu) {
      buf[out_len++] = (uint16_t)cp;
    } else {
      uint32_t v = cp - 0x10000u;
      buf[out_len++] = (uint16_t)(0xD800u + (v >> 10));
      buf[out_len++] = (uint16_t)(0xDC00u + (v & 0x3FFu));
    }
  }
  TsfgStringHandle h = (TsfgStringHandle)(uintptr_t)tsfg_rt_alloc_string_u16(e, buf, out_len);
  if (buf != stack_buf) free(buf);
  return h;
}
static int32_t tsfg_rt_utf16_to_utf8_impl(void *e, TsfgStringHandle h, char *out_buf, uint32_t cap, int strict) {
  if (!e || h == 0) return -1;
  void *sptr = (void *)(uintptr_t)h;
  uint32_t u16_len = tsfg_rt_string_len(sptr);
  if (tsfg_rt_get_trap(e) != 0) return -1;
  uint64_t needed = 0;
  for (uint32_t i = 0; i < u16_len; i++) {
    uint16_t cu = (uint16_t)tsfg_rt_string_char_code_at(e, sptr, i);
    uint32_t cp = cu;
    if (cu >= 0xD800u && cu <= 0xDBFFu) {
      if (i + 1 < u16_len) {
        uint16_t lo = (uint16_t)tsfg_rt_string_char_code_at(e, sptr, i + 1);
        if (lo >= 0xDC00u && lo <= 0xDFFFu) {
          cp = 0x10000u + (((uint32_t)(cu - 0xD800u) << 10) | (uint32_t)(lo - 0xDC00u));
          i += 1;
        } else if (strict) { return -1; } else { cp = 0xFFFDu; }
      } else if (strict) { return -1; } else { cp = 0xFFFDu; }
    } else if (cu >= 0xDC00u && cu <= 0xDFFFu) {
      if (strict) return -1;
      cp = 0xFFFDu;
    }
    if (cp < 0x80u) needed += 1;
    else if (cp < 0x800u) needed += 2;
    else if (cp < 0x10000u) needed += 3;
    else needed += 4;
  }
  if (needed >= (uint64_t)0x7FFFFFFFu) return -1;
  if (!out_buf && cap == 0) return (int32_t)needed;
  if (!out_buf || cap == 0 || (needed + 1ull) > (uint64_t)cap) return -2;
  uint8_t *dst = (uint8_t *)out_buf;
  uint32_t pos = 0;
  for (uint32_t i = 0; i < u16_len; i++) {
    uint16_t cu = (uint16_t)tsfg_rt_string_char_code_at(e, sptr, i);
    uint32_t cp = cu;
    if (cu >= 0xD800u && cu <= 0xDBFFu) {
      if (i + 1 < u16_len) {
        uint16_t lo = (uint16_t)tsfg_rt_string_char_code_at(e, sptr, i + 1);
        if (lo >= 0xDC00u && lo <= 0xDFFFu) {
          cp = 0x10000u + (((uint32_t)(cu - 0xD800u) << 10) | (uint32_t)(lo - 0xDC00u));
          i += 1;
        } else { cp = 0xFFFDu; }
      } else { cp = 0xFFFDu; }
    } else if (cu >= 0xDC00u && cu <= 0xDFFFu) {
      cp = 0xFFFDu;
    }
    if (cp < 0x80u) dst[pos++] = (uint8_t)cp;
    else if (cp < 0x800u) {
      dst[pos++] = (uint8_t)(0xC0u | (cp >> 6));
      dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    } else if (cp < 0x10000u) {
      dst[pos++] = (uint8_t)(0xE0u | (cp >> 12));
      dst[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
      dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    } else {
      dst[pos++] = (uint8_t)(0xF0u | (cp >> 18));
      dst[pos++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
      dst[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
      dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    }
  }
  dst[pos] = 0;
  return (int32_t)pos;
}
${exportAttr} int32_t tsfg_aot_str_to_utf8(void *e, TsfgStringHandle h, char *out_buf, uint32_t cap) {
  return tsfg_rt_utf16_to_utf8_impl(e, h, out_buf, cap, 1);
}
${exportAttr} int32_t tsfg_aot_str_to_utf8_lossy(void *e, TsfgStringHandle h, char *out_buf, uint32_t cap) {
  return tsfg_rt_utf16_to_utf8_impl(e, h, out_buf, cap, 0);
}
${exportAttr} int32_t tsfg_aot_str_to_strict_view(void *e, TsfgStringHandle h, TsfgStringView *out_view) {
  if (!e || h == 0 || !out_view) return -1;
  return tsfg_rt_string_to_strict_view(e, (void *)(uintptr_t)h, out_view);
}
${wrappers.join('\n')}
`;
  }

  for (const [name, info] of Object.entries(aotMeta.exports ?? {})) {
    const safeSym = name.replace(/[^a-zA-Z0-9_]/g, '_');
    const pTypes = info.paramTypes ?? Array.from({ length: info.paramCount }, () => 'i32');
    const rSpec = cAbiTypeSpec(info.returnType ?? 'i32');

    const externParams = ['void *', 'uint16_t *', 'uint64_t *'];
    const cParams = ['void *e'];
    const typedCallArgs = ['e', '&ot', '&op'];
    const valCallArgs = ['e', 'out_tag', 'out_pay'];
    const hotCallArgs = ['e', '&ot', '&op'];
    for (let i = 0; i < info.paramCount; i++) {
      const pSpec = cAbiTypeSpec(pTypes[i] ?? 'i32');
      externParams.push('uint16_t', 'uint64_t');
      cParams.push(`${pSpec.cType} a${i}`);
      typedCallArgs.push(String(pSpec.tag), pSpec.toPay(`a${i}`));
      valCallArgs.push(`(argc > ${i}u ? arg_tags[${i}] : 0u)`, `(argc > ${i}u ? arg_pays[${i}] : 0ull)`);
      hotCallArgs.push(`(argc > ${i}u ? args[${i}].tag : 0u)`, `(argc > ${i}u ? args[${i}].payload : 0ull)`);
    }
    decls.push(`extern void ${info.sym}(${externParams.join(', ')});`);

    const retLine = rSpec.cType === 'void' ? '' : `\n  return ${rSpec.fromPay('op')};`;
    wrappers.push(`${exportAttr} ${rSpec.cType} ${callPrefix}${safeSym}(${cParams.join(', ')}) {
  uint16_t ot = 0;
  uint64_t op = 0;
  ${info.sym}(${typedCallArgs.join(', ')});${retLine}
}
${exportAttr} void tsfg_val_${safeSym}(void *e, uint16_t *out_tag, uint64_t *out_pay, uint32_t argc, const uint16_t *arg_tags, const uint64_t *arg_pays) {
  *out_tag = 0;
  *out_pay = 0;
  ${info.sym}(${valCallArgs.join(', ')});
}
${exportAttr} int32_t tsfg_hot_${safeSym}(void *e, void *env_obj, const TsfgVal *args, uint32_t argc, TsfgVal *out_val) {
  (void)env_obj;
  uint16_t ot = 0;
  uint64_t op = 0;
  ${info.sym}(${hotCallArgs.join(', ')});
  if (out_val) { out_val->tag = ot; out_val->flags = 0; out_val->aux = 0; out_val->payload = op; }
  return (int32_t)(tsfg_eng_trap(e) | (uint32_t)tsfg_eng_has_exc(e));
}`);
  }
  return `${C_COMMON_ENGINE_EXTERNS}
typedef uint64_t TsfgHandle;
typedef uint64_t TsfgStringHandle;
static uint64_t tsfg_f64_to_bits(double v) { uint64_t b = 0; memcpy(&b, &v, sizeof(b)); return b; }
static double tsfg_bits_to_f64(uint64_t b) { double v = 0; memcpy(&v, &b, sizeof(v)); return v; }
static uint32_t tsfg_f32_to_bits(float v) { uint32_t b = 0; memcpy(&b, &v, sizeof(b)); return b; }
static float tsfg_bits_to_f32(uint32_t b) { float v = 0; memcpy(&v, &b, sizeof(v)); return v; }

${decls.join('\n')}

${exportAttr} void *tsfg_aot_create(void) {
  void *e = tsfg_eng_create();
  if (e) {
    tsfg_eng_reset(e, 100000, 64);
    aot_cmn_bootstrap(e);
  }
  return e;
}
${exportAttr} void tsfg_aot_destroy(void *e) { tsfg_eng_destroy(e); }
${exportAttr} uint32_t tsfg_aot_trap(const void *e) { return tsfg_eng_trap(e); }
${exportAttr} int32_t tsfg_aot_has_exc(const void *e) { return tsfg_eng_has_exc(e); }
${exportAttr} uint16_t tsfg_aot_take_exc_tag(const void *e) { return tsfg_eng_take_exc_tag(e); }
${exportAttr} uint64_t tsfg_aot_take_exc_payload(void *e) { return tsfg_eng_take_exc_payload(e); }
${exportAttr} void tsfg_aot_clear_call_state(void *e, uint64_t fuel, uint32_t depth) { tsfg_eng_clear_call_state(e, fuel, depth); }
${exportAttr} const char *tsfg_aot_abi_hash(void) { return "${abiHashStr}"; }
${exportAttr} const char *tsfg_aot_static_schema_hash(void) { return "${staticSchemaHashStr}"; }
${exportAttr} uint32_t tsfg_aot_module_global_count(void) { return ${moduleGlobalCount}u; }
${exportAttr} uint32_t tsfg_aot_global_count(const void *e) { return tsfg_eng_global_count(e); }
${exportAttr} int32_t tsfg_aot_global_is_init(const void *e, uint32_t idx) { return tsfg_eng_global_is_init(e, idx); }
${exportAttr} uint16_t tsfg_aot_global_get_tag(void *e, uint32_t idx) { return tsfg_eng_global_get_tag(e, idx); }
${exportAttr} uint64_t tsfg_aot_global_get_payload(void *e, uint32_t idx) { return tsfg_eng_global_get_payload(e, idx); }
${exportAttr} void tsfg_aot_global_set(void *e, uint32_t idx, uint16_t tag, uint64_t payload) { tsfg_eng_global_set(e, idx, tag, payload); }
${exportAttr} uint32_t tsfg_aot_str_len(void *e, TsfgStringHandle h) { return tsfg_eng_str_len(e, h); }
${exportAttr} uint16_t tsfg_aot_str_get_u16(const void *e, TsfgStringHandle h, uint32_t idx) { return tsfg_eng_str_get_u16(e, h, idx); }
${exportAttr} TsfgStringHandle tsfg_aot_str_from_u16(void *e, const uint16_t *units, uint32_t len) { return tsfg_eng_str_from_u16(e, units, len); }
/* ADR-0019: Strict RFC-3629 UTF-8 -> UTF-16 decode; returns 0 on any invalid UTF-8 sequence or null/oversized input. */
${exportAttr} TsfgStringHandle tsfg_aot_str_from_utf8(void *e, const char *s, uint32_t len) {
  if (!e || len > 0x3FFFFFFFu) return 0;
  if (len == 0) return tsfg_eng_str_from_u16(e, NULL, 0);
  if (!s) return 0;
  uint16_t stack_buf[512];
  uint16_t *buf = len <= 512 ? stack_buf : (uint16_t *)malloc((size_t)len * sizeof(uint16_t));
  if (!buf) return 0;
  const uint8_t *p = (const uint8_t *)s;
  uint32_t i = 0, out_len = 0;
  while (i < len) {
    uint8_t b0 = p[i];
    uint32_t cp = 0;
    if (b0 < 0x80u) { cp = b0; i += 1; }
    else if ((b0 & 0xE0u) == 0xC0u) {
      if (len - i < 2u) { if (buf != stack_buf) free(buf); return 0; }
      uint8_t b1 = p[i + 1];
      if ((b1 & 0xC0u) != 0x80u) { if (buf != stack_buf) free(buf); return 0; }
      cp = ((uint32_t)(b0 & 0x1Fu) << 6) | (uint32_t)(b1 & 0x3Fu);
      if (cp < 0x80u) { if (buf != stack_buf) free(buf); return 0; }
      i += 2;
    } else if ((b0 & 0xF0u) == 0xE0u) {
      if (len - i < 3u) { if (buf != stack_buf) free(buf); return 0; }
      uint8_t b1 = p[i + 1], b2 = p[i + 2];
      if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u) { if (buf != stack_buf) free(buf); return 0; }
      cp = ((uint32_t)(b0 & 0x0Fu) << 12) | ((uint32_t)(b1 & 0x3Fu) << 6) | (uint32_t)(b2 & 0x3Fu);
      if (cp < 0x800u || (cp >= 0xD800u && cp <= 0xDFFFu)) { if (buf != stack_buf) free(buf); return 0; }
      i += 3;
    } else if ((b0 & 0xF8u) == 0xF0u) {
      if (len - i < 4u) { if (buf != stack_buf) free(buf); return 0; }
      uint8_t b1 = p[i + 1], b2 = p[i + 2], b3 = p[i + 3];
      if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u || (b3 & 0xC0u) != 0x80u) { if (buf != stack_buf) free(buf); return 0; }
      cp = ((uint32_t)(b0 & 0x07u) << 18) | ((uint32_t)(b1 & 0x3Fu) << 12) | ((uint32_t)(b2 & 0x3Fu) << 6) | (uint32_t)(b3 & 0x3Fu);
      if (cp < 0x10000u || cp > 0x10FFFFu) { if (buf != stack_buf) free(buf); return 0; }
      i += 4;
    } else {
      if (buf != stack_buf) free(buf);
      return 0;
    }
    if (cp <= 0xFFFFu) {
      buf[out_len++] = (uint16_t)cp;
    } else {
      uint32_t v = cp - 0x10000u;
      buf[out_len++] = (uint16_t)(0xD800u + (v >> 10));
      buf[out_len++] = (uint16_t)(0xDC00u + (v & 0x3FFu));
    }
  }
  TsfgStringHandle h = tsfg_eng_str_from_u16(e, buf, out_len);
  if (buf != stack_buf) free(buf);
  return h;
}
static int32_t tsfg_utf16_to_utf8_impl(void *e, TsfgStringHandle h, char *out_buf, uint32_t cap, int strict) {
  if (!e || h == 0) return -1;
  uint32_t u16_len = tsfg_eng_str_len(e, h);
  if (tsfg_eng_trap(e) != 0) return -1;
  uint64_t needed = 0;
  for (uint32_t i = 0; i < u16_len; i++) {
    uint16_t cu = tsfg_eng_str_get_u16(e, h, i);
    uint32_t cp = cu;
    if (cu >= 0xD800u && cu <= 0xDBFFu) {
      if (i + 1 < u16_len) {
        uint16_t lo = tsfg_eng_str_get_u16(e, h, i + 1);
        if (lo >= 0xDC00u && lo <= 0xDFFFu) {
          cp = 0x10000u + (((uint32_t)(cu - 0xD800u) << 10) | (uint32_t)(lo - 0xDC00u));
          i += 1;
        } else if (strict) { return -1; } else { cp = 0xFFFDu; }
      } else if (strict) { return -1; } else { cp = 0xFFFDu; }
    } else if (cu >= 0xDC00u && cu <= 0xDFFFu) {
      if (strict) return -1;
      cp = 0xFFFDu;
    }
    if (cp < 0x80u) needed += 1;
    else if (cp < 0x800u) needed += 2;
    else if (cp < 0x10000u) needed += 3;
    else needed += 4;
  }
  if (needed >= (uint64_t)0x7FFFFFFFu) return -1;
  if (!out_buf && cap == 0) return (int32_t)needed;
  if (!out_buf || cap == 0 || (needed + 1ull) > (uint64_t)cap) return -2;
  uint8_t *dst = (uint8_t *)out_buf;
  uint32_t pos = 0;
  for (uint32_t i = 0; i < u16_len; i++) {
    uint16_t cu = tsfg_eng_str_get_u16(e, h, i);
    uint32_t cp = cu;
    if (cu >= 0xD800u && cu <= 0xDBFFu) {
      if (i + 1 < u16_len) {
        uint16_t lo = tsfg_eng_str_get_u16(e, h, i + 1);
        if (lo >= 0xDC00u && lo <= 0xDFFFu) {
          cp = 0x10000u + (((uint32_t)(cu - 0xD800u) << 10) | (uint32_t)(lo - 0xDC00u));
          i += 1;
        } else { cp = 0xFFFDu; }
      } else { cp = 0xFFFDu; }
    } else if (cu >= 0xDC00u && cu <= 0xDFFFu) {
      cp = 0xFFFDu;
    }
    if (cp < 0x80u) dst[pos++] = (uint8_t)cp;
    else if (cp < 0x800u) {
      dst[pos++] = (uint8_t)(0xC0u | (cp >> 6));
      dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    } else if (cp < 0x10000u) {
      dst[pos++] = (uint8_t)(0xE0u | (cp >> 12));
      dst[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
      dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    } else {
      dst[pos++] = (uint8_t)(0xF0u | (cp >> 18));
      dst[pos++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
      dst[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
      dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    }
  }
  dst[pos] = 0;
  return (int32_t)pos;
}
${exportAttr} int32_t tsfg_aot_str_to_utf8(void *e, TsfgStringHandle h, char *out_buf, uint32_t cap) {
  return tsfg_utf16_to_utf8_impl(e, h, out_buf, cap, 1);
}
${exportAttr} int32_t tsfg_aot_str_to_utf8_lossy(void *e, TsfgStringHandle h, char *out_buf, uint32_t cap) {
  return tsfg_utf16_to_utf8_impl(e, h, out_buf, cap, 0);
}
${wrappers.join('\n')}
`;
}

/**
 * Compile TypeScript directly to unified MLIR/LLVM/COFF-obj/Bytecode-v3/ABI/SPIR-V artifacts
 * via `tsfg-frontend.exe --tsfg-hir-v1` -> `tsfg-core-ir.exe --tsfg-unified-v1`.
 */
export function compileTsToUnifiedArtifacts(sourceText, opts = {}) {
  const files = opts.files ?? [{ path: opts.filePath ?? '/src/main.ts', content: sourceText }];
  const { hir, hirJson } = compileTsFilesToHir(files, opts);
  const target = opts.target ?? 'x86_64-pc-windows-msvc';
  const optFlag = (opts.optLevel === 'O0' || opts.profile === 'debug') ? '--opt=O0' : '--opt=O2';
  const runtimeAbi = opts.runtimeAbi ?? 'tsfg_rt';

  const emit = (mode, extra = []) => runCoreIrUnified(hirJson, [`--emit=${mode}`, `--target=${target}`, optFlag, `--runtime-abi=${runtimeAbi}`, ...extra], opts);

  const result = { hir, hirJson };
  if (opts.emitBytecode !== false) result.bytecode = emit('bytecode', [`--bytecode-version=${opts.bytecodeVersion ?? 3}`]);
  if (opts.emitMlir) result.mlir = emit('mlir').toString('utf8');
  if (opts.emitLlvmIr) result.llvmIr = emit('llvm-ir').toString('utf8');
  if (opts.emitObj) result.objBytes = emit('obj');
  if (opts.emitAbi) result.abi = JSON.parse(emit('abi').toString('utf8'));
  if (opts.emitSpirv) result.spirv = emit('spirv', opts.kernel ? [`--kernel=${opts.kernel}`] : []);
  return result;
}

/**
 * Compile TypeScript source (single or multi-file) all the way to a native Windows x64
 * `.exe` + `.pdb` OR `.dll` + `.pdb` through the unified frontend + C++ MLIR Core IR
 * (`--tsfg-unified-v1 --emit=obj`) + `lld-link` pipeline!
 */
export async function compileTsToWindowsAot(input, opts = {}) {
  const isFile = Boolean(opts.isFile);
  const filePath = isFile ? input : (opts.filePath ?? '/src/main.ts');
  const sourceText = isFile ? await readFile(input, 'utf8') : input;
  const entry = opts.entry ?? 'main';
  const entries = opts.entries ?? [entry];
  const mode = opts.mode ?? 'exe'; // 'exe' | 'dll'
  const profile = opts.profile ?? (opts.optLevel === 'O0' ? 'debug' : 'release');
  const emitPdb = opts.emitPdb !== false;
  const runtimeAbi = opts.runtimeAbi ?? (process.env.TSFG_AOT_RUNTIME_ABI === 'common_engine' ? 'common_engine' : 'tsfg_rt');

  const compiled = compileTsSourceToR05Bytecode(sourceText, {
    ...opts,
    filePath,
    resolveImports: isFile ? (opts.resolveImports ?? true) : false,
    entries,
    bytecodeVersion: opts.bytecodeVersion ?? 3,
  });

  const isHotDll = mode === 'hot-dll';
  const libPath = isHotDll
    ? null
    : (runtimeAbi === 'tsfg_rt'
        ? await ensureTsfgRuntimeLib(opts.runtimeLib, opts)
        : await ensureCommonEngineLib(opts.engineLib, opts));

  const winSdk = resolveWindowsSdkPaths();
  if (!winSdk) {
    throw new Error('tsfg-aot: could not locate MSVC/Windows SDK headers and libs in active toolchain closure');
  }

  const optArg = profile === 'debug' ? '--opt=O0' : '--opt=O2';
  const effectiveAbi = isHotDll ? 'tsfg_rt' : runtimeAbi;
  const hashTag = createHash('sha256')
    .update(`${mode}:${profile}:${effectiveAbi}:${entries.join(',')}:${compiled.hirJson.toString('utf8')}`)
    .digest('hex')
    .slice(0, 12);
  const workDir = opts.outDir ?? path.join(resolveTempDir('tsfg-aot'), `${opts.tag ?? 'app'}_${hashTag}`);
  await mkdir(workDir, { recursive: true });

  const baseName = opts.tag ?? path.basename(filePath, path.extname(filePath)).replace(/[^a-zA-Z0-9_-]/g, '_');
  const irObjPath = path.join(workDir, `${baseName}_ir.obj`);
  const aotMetaPath = path.join(workDir, `${baseName}_aot_meta.json`);
  const drvCPath = path.join(workDir, `${baseName}_entry.c`);
  const drvObjPath = path.join(workDir, `${baseName}_entry.obj`);
  const fileExt = isHotDll ? 'dll' : mode;
  const outPath = opts.outPath ?? path.join(workDir, `${baseName}.${fileExt}`);
  const pdbPath = opts.pdbPath ?? outPath.replace(/\.(exe|dll)$/i, '.pdb');
  await mkdir(path.dirname(outPath), { recursive: true });

  // 1. Emit genuine Windows x64 COFF `.obj` directly from C++ MLIR (`mlir::translateModuleToLLVMIR` + `llvm::TargetMachine`)!
  runCoreIrUnified(
    compiled.hirJson,
    [
      '--emit=obj',
      '--target=x86_64-pc-windows-msvc',
      optArg,
      `--runtime-abi=${effectiveAbi}`,
      `--out=${irObjPath}`,
      `--out-meta=${aotMetaPath}`,
    ],
    opts,
  );
  const aotMeta = JSON.parse(await readFile(aotMetaPath, 'utf8'));

  // 2. Compile thin C entry/DLL/shared-host shim harness
  const dllMeta = {
    abiHash: compiled.abiHashHex || (compiled.abiHash ? `sha256:${Buffer.from(compiled.abiHash).toString('hex')}` : ''),
    staticSchemaHash: compiled.staticSchemaHashHex || (compiled.staticSchemaHash ? `sha256:${Buffer.from(compiled.staticSchemaHash).toString('hex')}` : ''),
    globalCount: aotMeta.globalCount ?? compiled.globalCount ?? 0,
  };
  const harnessC = isHotDll
    ? generateHotHostShimC(aotMeta, '__declspec(dllexport)', dllMeta)
    : (mode === 'dll'
        ? generateSharedLibHarnessC(aotMeta, '__declspec(dllexport)', 'tsfg_aot_call_', effectiveAbi, dllMeta)
        : (effectiveAbi === 'tsfg_rt'
            ? generateTsfgRtExeHarnessC(aotMeta, entry)
            : generateCommonExeHarnessC(aotMeta, entry)));
  await writeFile(drvCPath, harnessC, 'utf8');

  const clangCl = resolveClangClExe(opts.clangCl);
  const lldLink = resolveLldLinkExe(opts.lldLink);
  const optFlag = profile === 'debug' ? '/Od' : '/O2';
  const strictArchFlags = [
    '/clang:-march=x86-64-v2',
    '/clang:-mtune=generic',
    '/clang:-mno-avx',
    '/clang:-fno-lto',
    '/clang:-fno-fast-math',
  ];
  const cDebugFlags = emitPdb ? ['/Z7'] : [];

  const ccDrv = spawnSync(
    clangCl,
    [
      '/c', optFlag, '/MT', ...strictArchFlags, ...cDebugFlags,
      `/I${winSdk.msvcInc}`, `/I${winSdk.ucrtInc}`, `/I${winSdk.umInc}`, `/I${winSdk.sharedInc}`,
      drvCPath, `/Fo${drvObjPath}`,
    ],
    { windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  if (ccDrv.status !== 0) {
    throw new Error(`tsfg-aot clang-cl entry failed:\n${ccDrv.stderr.toString('utf8')}`);
  }

  // 3. Link native Windows x64 `.exe` + `.pdb` or `.dll` + `.pdb` via `lld-link`!
  let hotExportFlags = [];
  if (isHotDll) {
    const cpuFnIndices = (compiled.tmeta?.functions ?? [])
      .map((f, idx) => ({ idx: Number.isInteger(f.index) ? f.index : idx, kind: f.kind }))
      .filter((f) => f.kind !== 'gpu_kernel')
      .map((f) => f.idx);
    hotExportFlags = [
      ...cpuFnIndices.map((idx) => `/EXPORT:tsfg_hot_fn_${idx}`),
      '/EXPORT:tsfg_hot_module_fn_count',
      '/EXPORT:tsfg_hot_module_get_fn',
    ];
  } else if (mode === 'dll' && effectiveAbi === 'tsfg_rt') {
    hotExportFlags = Object.values(aotMeta.exports ?? {}).map((info) => `/EXPORT:${info.hotSym}`);
  }
  const linkArgs = [
    ...((mode === 'dll' || isHotDll) ? ['/DLL'] : []),
    ...hotExportFlags,
    '/MACHINE:X64',
    '/NODEFAULTLIB',
    `/OUT:${outPath}`,
    ...(emitPdb ? ['/DEBUG:FULL', `/PDB:${pdbPath}`, '/PDBALTPATH:%_PDB%'] : []),
    `/LIBPATH:${winSdk.msvcLib}`,
    `/LIBPATH:${winSdk.ucrtLib}`,
    `/LIBPATH:${winSdk.umLib}`,
    drvObjPath,
    irObjPath,
    ...(libPath ? [libPath] : []),
    ...(winSdk.builtinsLib ? [winSdk.builtinsLib] : []),
    'libcmt.lib',
    'libvcruntime.lib',
    'libucrt.lib',
    'kernel32.lib',
    'ntdll.lib',
  ];
  const ld = spawnSync(lldLink, linkArgs, { windowsHide: true, maxBuffer: 16 * 1024 * 1024 });
  if (ld.status !== 0) {
    throw new Error(`tsfg-aot lld-link failed:\n${ld.stderr.toString('utf8')}`);
  }

  return {
    mode,
    profile,
    runtimeAbi: effectiveAbi,
    outPath,
    exePath: mode === 'exe' ? outPath : null,
    dllPath: (mode === 'dll' || isHotDll) ? outPath : null,
    pdbPath: emitPdb && existsSync(pdbPath) ? pdbPath : null,
    objPath: irObjPath,
    aotMeta,
    exports: aotMeta.exports,
    compiled,
  };
}

/**
 * Compile TypeScript to a standalone Windows x64 `.exe` + `.pdb` and execute it directly.
 */
export async function runTsOnWindowsAot(input, opts = {}) {
  const entry = opts.entry ?? 'main';
  const artifact = await compileTsToWindowsAot(input, { ...opts, mode: 'exe', entry });
  const exportMeta = artifact.aotMeta?.exports?.[entry] ?? artifact.compiled?.tmeta?.exports?.[entry];
  const normalizedArgs = validateAndNormalizeCliArgs(opts.args ?? [], exportMeta?.paramTypes, entry);
  const runArgs = ['--entry', entry];
  if (normalizedArgs.length > 0) runArgs.push('--args', normalizedArgs.join(','));
  if (opts.fuel !== undefined) runArgs.push('--fuel', String(opts.fuel));

  const run = spawnSync(artifact.exePath, runArgs, {
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  const rawOut = run.stdout.toString('utf8');
  const consoleStderr = run.stderr ? run.stderr.toString('utf8') : '';
  let parsed = null;
  try {
    parsed = parseStdoutWithJsonResult(rawOut);
  } catch {
    parsed = null;
  }
  if (run.status !== 0) {
    if (run.status === 2 && parsed && (parsed.result.status === 'trap' || parsed.result.status === 'managed_exception')) {
      return { artifact, result: parsed.result, consoleOutput: parsed.consoleOutput, consoleStderr };
    }
    throw new Error(`tsfg-aot exe failed (exit ${run.status}): ${consoleStderr.trim()}`);
  }
  if (!parsed) {
    throw new Error(`tsfg-aot exe produced invalid JSON output: ${rawOut.trim()}`);
  }
  return { artifact, result: parsed.result, consoleOutput: parsed.consoleOutput, consoleStderr };
}

/**
 * Ensure Linux x86_64 GNU `libtsfg_common_engine.a` exists and is up to date.
 */
export async function ensureLinuxCommonEngineLib(overridePath = undefined, opts = {}) {
  const defaultOut = path.join(resolveTempDir('linux-x64'), 'libtsfg_common_engine.a');
  const targetLib = overridePath ? path.resolve(overridePath) : defaultOut;
  const srcPath = path.join(REPO_ROOT, 'runtime', 'common-execution-engine.zig');
  let needsBuild = Boolean(opts.forceRebuild) || !existsSync(targetLib);
  if (!needsBuild && existsSync(srcPath)) {
    try {
      if (statSync(srcPath).mtimeMs > statSync(targetLib).mtimeMs) needsBuild = true;
    } catch {
      needsBuild = true;
    }
  }
  if (!needsBuild) return targetLib;

  const zigExe = resolveZigExe(opts.zig);
  await mkdir(path.dirname(targetLib), { recursive: true });
  const res = spawnSync(
    zigExe,
    [
      'build-lib',
      'common-execution-engine.zig',
      '-target', 'x86_64-linux-gnu',
      '-mcpu', 'x86_64_v2',
      '-O', 'ReleaseSafe',
      '-fPIC',
      '-fno-lto',
      `-femit-bin=${targetLib}`,
    ],
    {
      cwd: path.join(REPO_ROOT, 'runtime'),
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: resolveZigCacheEnv(),
    },
  );
  if (res.status !== 0) {
    throw new Error(`tsfg-aot-linux: failed to build libtsfg_common_engine.a:\n${res.stderr.toString('utf8')}`);
  }
  return targetLib;
}

/**
 * Compile a `tsfg.hir.v1` JSON payload directly to a standalone Windows x64 `.exe`
 * via `tsfg-core-ir.exe --tsfg-unified-v1 --emit=obj --runtime-abi=tsfg_rt` + `tsfg_runtime.lib`.
 */
export async function compileHirJsonToWindowsAotExe(hirJsonInput, opts = {}) {
  const hirBuf = Buffer.isBuffer(hirJsonInput)
    ? hirJsonInput
    : Buffer.from(typeof hirJsonInput === 'string' ? hirJsonInput : JSON.stringify(hirJsonInput), 'utf8');
  const entry = opts.entry ?? 'main';
  const profile = opts.profile ?? (opts.optLevel === 'O0' ? 'debug' : 'release');
  const runtimeAbi = opts.runtimeAbi ?? 'tsfg_rt';
  const libPath = runtimeAbi === 'tsfg_rt'
    ? await ensureTsfgRuntimeLib(opts.runtimeLib, opts)
    : await ensureCommonEngineLib(opts.engineLib, opts);
  const winSdk = resolveWindowsSdkPaths();
  if (!winSdk) throw new Error('tsfg-aot: could not locate MSVC/Windows SDK headers and libs');

  const workDir = opts.outDir ?? path.join(resolveTempDir('tsfg-aot-hir'), `${opts.tag ?? 'hir'}_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  const baseName = opts.tag ?? 'hir_app';
  const irObjPath = path.join(workDir, `${baseName}_ir.obj`);
  const aotMetaPath = path.join(workDir, `${baseName}_aot_meta.json`);
  const drvCPath = path.join(workDir, `${baseName}_entry.c`);
  const drvObjPath = path.join(workDir, `${baseName}_entry.obj`);
  const exePath = opts.outPath ?? path.join(workDir, `${baseName}.exe`);

  runCoreIrUnified(
    hirBuf,
    [
      '--emit=obj',
      '--target=x86_64-pc-windows-msvc',
      profile === 'debug' ? '--opt=O0' : '--opt=O2',
      `--runtime-abi=${runtimeAbi}`,
      `--out=${irObjPath}`,
      `--out-meta=${aotMetaPath}`,
    ],
    opts,
  );
  const aotMeta = JSON.parse(await readFile(aotMetaPath, 'utf8'));
  const harnessC = runtimeAbi === 'tsfg_rt'
    ? generateTsfgRtExeHarnessC(aotMeta, entry)
    : generateCommonExeHarnessC(aotMeta, entry);
  await writeFile(drvCPath, harnessC, 'utf8');

  const cc = spawnSync(
    resolveClangClExe(opts.clangCl),
    [
      '/c', profile === 'debug' ? '/Od' : '/O2', '/MT',
      '/clang:-march=x86-64-v2', '/clang:-mtune=generic', '/clang:-mno-avx', '/clang:-fno-lto', '/clang:-fno-fast-math',
      `/I${winSdk.msvcInc}`, `/I${winSdk.ucrtInc}`, `/I${winSdk.umInc}`, `/I${winSdk.sharedInc}`,
      drvCPath, `/Fo${drvObjPath}`,
    ],
    { windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  if (cc.status !== 0) throw new Error(`tsfg-aot-hir clang-cl failed:\n${cc.stderr.toString('utf8')}`);

  const ld = spawnSync(
    resolveLldLinkExe(opts.lldLink),
    [
      '/MACHINE:X64', '/NODEFAULTLIB', `/OUT:${exePath}`,
      `/LIBPATH:${winSdk.msvcLib}`, `/LIBPATH:${winSdk.ucrtLib}`, `/LIBPATH:${winSdk.umLib}`,
      drvObjPath, irObjPath, libPath,
      ...(winSdk.builtinsLib ? [winSdk.builtinsLib] : []),
      'libcmt.lib', 'libvcruntime.lib', 'libucrt.lib', 'kernel32.lib', 'ntdll.lib',
    ],
    { windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  if (ld.status !== 0) throw new Error(`tsfg-aot-hir lld-link failed:\n${ld.stderr.toString('utf8')}`);
  return { exePath, objPath: irObjPath, aotMeta };
}

/**
 * Ensure Linux x86_64 GNU `libtsfg_runtime.a` exists and is up to date.
 */
export async function ensureLinuxTsfgRuntimeLib(overridePath = undefined, opts = {}) {
  const defaultOut = path.join(resolveTempDir('linux-x64'), 'libtsfg_runtime.a');
  const targetLib = overridePath ? path.resolve(overridePath) : defaultOut;
  const srcPath = path.join(REPO_ROOT, 'runtime', 'tsfg-runtime.zig');
  let needsBuild = Boolean(opts.forceRebuild) || !existsSync(targetLib);
  if (!needsBuild && existsSync(srcPath)) {
    try {
      if (statSync(srcPath).mtimeMs > statSync(targetLib).mtimeMs) needsBuild = true;
    } catch {
      needsBuild = true;
    }
  }
  if (!needsBuild) return targetLib;

  const zigExe = resolveZigExe(opts.zig);
  await mkdir(path.dirname(targetLib), { recursive: true });
  const res = spawnSync(
    zigExe,
    [
      'build-lib',
      'tsfg-runtime.zig',
      '-target', 'x86_64-linux-gnu',
      '-mcpu', 'x86_64_v2',
      '-O', 'ReleaseSafe',
      '-fPIC',
      '-lc',
      '-fno-lto',
      `-femit-bin=${targetLib}`,
    ],
    {
      cwd: path.join(REPO_ROOT, 'runtime'),
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: resolveZigCacheEnv(),
    },
  );
  if (res.status !== 0) {
    throw new Error(`tsfg-aot-linux: failed to build libtsfg_runtime.a:\n${res.stderr.toString('utf8')}`);
  }
  return targetLib;
}

/**
 * Cross-compile TypeScript directly into a native Linux x86_64 GNU ELF64 executable
 * or shared library (`.so`) using C++ MLIR Core IR (`--tsfg-unified-v1 --emit=obj --target=linux-x86_64-gnu`)
 * + Zig's cross-target C/ELF linker (`zig cc -target x86_64-linux-gnu`).
 */
export async function compileTsToLinuxAot(input, opts = {}) {
  const isFile = Boolean(opts.isFile);
  const filePath = isFile ? input : (opts.filePath ?? '/src/main.ts');
  const sourceText = isFile ? await readFile(input, 'utf8') : input;
  const entry = opts.entry ?? 'main';
  const entries = opts.entries ?? [entry];
  const mode = opts.mode ?? 'exe'; // 'exe' | 'so'
  const profile = opts.profile ?? (opts.optLevel === 'O0' ? 'debug' : 'release');
  const runtimeAbi = opts.runtimeAbi ?? (process.env.TSFG_AOT_RUNTIME_ABI === 'common_engine' ? 'common_engine' : 'tsfg_rt');

  const compiled = compileTsSourceToR05Bytecode(sourceText, {
    ...opts,
    filePath,
    resolveImports: isFile ? (opts.resolveImports ?? true) : false,
    entries,
    bytecodeVersion: opts.bytecodeVersion ?? 3,
  });

  const isHotSo = mode === 'hot-so';
  const effectiveAbi = isHotSo ? 'tsfg_rt' : runtimeAbi;
  const libPath = isHotSo
    ? null
    : (effectiveAbi === 'tsfg_rt'
        ? await ensureLinuxTsfgRuntimeLib(opts.runtimeLib, opts)
        : await ensureLinuxCommonEngineLib(opts.engineLib, opts));

  const hashTag = createHash('sha256')
    .update(`linux:${mode}:${profile}:${effectiveAbi}:${entries.join(',')}:${compiled.hirJson.toString('utf8')}`)
    .digest('hex')
    .slice(0, 12);
  const workDir = opts.outDir ?? path.join(resolveTempDir('tsfg-aot-linux'), `${opts.tag ?? 'app'}_${hashTag}`);
  await mkdir(workDir, { recursive: true });

  const baseName = opts.tag ?? path.basename(filePath, path.extname(filePath)).replace(/[^a-zA-Z0-9_-]/g, '_');
  const irObjPath = path.join(workDir, `${baseName}_ir.o`);
  const aotMetaPath = path.join(workDir, `${baseName}_aot_meta.json`);
  const drvCPath = path.join(workDir, `${baseName}_entry.c`);
  const outPath = opts.outPath ?? path.join(workDir, (mode === 'so' || isHotSo) ? `lib${baseName}.so` : baseName);
  await mkdir(path.dirname(outPath), { recursive: true });

  const optArg = profile === 'debug' ? '--opt=O0' : '--opt=O2';
  runCoreIrUnified(
    compiled.hirJson,
    [
      '--emit=obj',
      '--target=x86_64-unknown-linux-gnu',
      optArg,
      `--runtime-abi=${effectiveAbi}`,
      `--out=${irObjPath}`,
      `--out-meta=${aotMetaPath}`,
    ],
    opts,
  );
  const aotMeta = JSON.parse(await readFile(aotMetaPath, 'utf8'));

  const soMeta = {
    abiHash: compiled.abiHashHex || (compiled.abiHash ? `sha256:${Buffer.from(compiled.abiHash).toString('hex')}` : ''),
    staticSchemaHash: compiled.staticSchemaHashHex || (compiled.staticSchemaHash ? `sha256:${Buffer.from(compiled.staticSchemaHash).toString('hex')}` : ''),
    globalCount: aotMeta.globalCount ?? compiled.globalCount ?? 0,
  };
  const harnessC = isHotSo
    ? generateHotHostShimC(aotMeta, '__attribute__((visibility("default")))', soMeta)
    : (mode === 'so'
        ? generateSharedLibHarnessC(aotMeta, '__attribute__((visibility("default")))', 'tsfg_aot_call_', effectiveAbi, soMeta)
        : (effectiveAbi === 'tsfg_rt'
            ? generateTsfgRtExeHarnessC(aotMeta, entry)
            : generateCommonExeHarnessC(aotMeta, entry)));
  await writeFile(drvCPath, harnessC, 'utf8');

  const zigExe = resolveZigExe(opts.zig);
  const optFlag = profile === 'debug' ? '-O0' : '-O2';

  const linkArgs = [
    'cc',
    '-target', 'x86_64-linux-gnu',
    '-mcpu=x86_64_v2',
    '-fno-lto',
    '-fno-fast-math',
    optFlag,
    ...((mode === 'so' || isHotSo) ? ['-shared', '-fPIC'] : []),
    drvCPath,
    irObjPath,
    ...(libPath ? [libPath] : []),
    '-lm',
    '-lpthread',
    '-ldl',
    '-o', outPath,
  ];
  const linkRes = spawnSync(zigExe, linkArgs, {
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
    env: resolveZigCacheEnv(),
  });
  if (linkRes.status !== 0) {
    throw new Error(`tsfg-aot-linux link failed:\n${linkRes.stderr.toString('utf8')}`);
  }

  return {
    target: 'linux-x86_64-gnu',
    triple: 'x86_64-unknown-linux-gnu',
    mode,
    profile,
    outPath,
    exePath: mode === 'exe' ? outPath : null,
    soPath: (mode === 'so' || isHotSo) ? outPath : null,
    objPath: irObjPath,
    aotMeta,
    exports: aotMeta.exports,
    compiled,
  };
}
