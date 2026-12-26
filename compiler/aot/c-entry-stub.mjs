// SPDX-License-Identifier: MIT
// C Entry, Shared-Library, and Hot-Reload Host Shim Generators for AOT Linking.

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
#ifdef _WIN32
extern __declspec(dllimport) int __stdcall QueryPerformanceCounter(long long *lpPerformanceCount);
extern __declspec(dllimport) int __stdcall QueryPerformanceFrequency(long long *lpFrequency);
static uint64_t tsfg_bench_now_ns(void) {
  long long cnt = 0, freq = 1;
  QueryPerformanceCounter(&cnt);
  QueryPerformanceFrequency(&freq);
  if (freq <= 0) return 0;
  return (uint64_t)((cnt / freq) * 1000000000LL + ((cnt % freq) * 1000000000LL) / freq);
}
#else
#include <time.h>
static uint64_t tsfg_bench_now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}
#endif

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

typedef struct TsfgArenaMark {
  size_t   offset;
  uint32_t slot_count;
  uint32_t reserved;
  uint64_t mark_gen;
} TsfgArenaMark;

typedef struct TsfgScratchSpan {
  uint32_t slot_index;
  uint32_t len;
  uint64_t born_gen;
  uint16_t elem_tag;
  uint16_t is_mut;
  uint32_t reserved;
} TsfgScratchSpan;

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
extern uint64_t tsfg_rt_gc_alloc_count(void *eng);
extern size_t tsfg_rt_arena_used_bytes(void *eng);
extern size_t tsfg_rt_arena_peak_bytes(void *eng);
extern int32_t tsfg_aot_bootstrap(void *eng);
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

export function generateTsfgRtExeHarnessC(aotMeta, defaultEntry) {
  const decls = [];
  const cases = [];
  for (const [name, info] of Object.entries(aotMeta.exports ?? {})) {
    if (info?.emitted === false) continue;
    decls.push(`extern int32_t ${info.hotSym}(void *eng, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);`);
    const safeName = name.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
    cases.push(`  if (strcmp(entry_name, "${safeName}") == 0) {
    matched = 1;
    entry_fn = ${info.hotSym};
  }`);
  }

  return `${C_TSFG_RT_EXTERNS}
${decls.join('\n')}
${ARG_PARSER_C}
typedef int32_t (*TsfgHotEntryFn)(void *eng, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);

int main(int argc, char **argv) {
  const char *entry_name = "${defaultEntry.replace(/\\/g, '\\\\').replace(/"/g, '\\"')}";
  const char *args_csv = NULL;
  uint64_t fuel = 100000;
  uint32_t bench_iters = 0;
  uint32_t bench_warmup = 0;
  int32_t gc_stress = 0;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--entry") == 0 && i + 1 < argc) entry_name = argv[++i];
    else if (strcmp(argv[i], "--args") == 0 && i + 1 < argc) args_csv = argv[++i];
    else if (strcmp(argv[i], "--fuel") == 0 && i + 1 < argc) fuel = strtoull(argv[++i], NULL, 10);
    else if (strcmp(argv[i], "--bench-iters") == 0 && i + 1 < argc) bench_iters = (uint32_t)strtoul(argv[++i], NULL, 10);
    else if (strcmp(argv[i], "--bench-warmup") == 0 && i + 1 < argc) bench_warmup = (uint32_t)strtoul(argv[++i], NULL, 10);
    else if (strcmp(argv[i], "--gc-stress") == 0) gc_stress = 1;
  }

  void *e = tsfg_engine_create(16 * 1024 * 1024, 65536, 1);
  if (!e) { fprintf(stderr, "tsfg-aot: failed to create runtime engine\\n"); return 11; }
  extern void tsfg_rt_set_gc_stress(void *eng, int32_t enabled);
  if (gc_stress) tsfg_rt_set_gc_stress(e, 1);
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

  uint64_t gc_before = tsfg_rt_gc_alloc_count(e);
  TsfgVal out_val = {0, 0, 0, 0};
  int matched = 0;
  TsfgHotEntryFn entry_fn = NULL;
${cases.join(' else ')}
  if (!matched || entry_fn == NULL) {
    fprintf(stderr, "tsfg-aot: exported function '%s' not found\\n", entry_name);
    tsfg_engine_destroy(e);
    return 2;
  }
  entry_fn(e, NULL, call_args, (uint32_t)arg_count, &out_val);
  uint64_t gc_after = tsfg_rt_gc_alloc_count(e);
  uint64_t gc_alloc_delta = gc_after >= gc_before ? (gc_after - gc_before) : 0ULL;
  size_t arena_used = tsfg_rt_arena_used_bytes(e);
  size_t arena_peak = tsfg_rt_arena_peak_bytes(e);

  int exit_code = 0;
  int32_t tr = tsfg_rt_get_trap(e);
  uint64_t rem_fuel = tsfg_rt_get_fuel(e);
  uint64_t fuel_consumed = fuel >= rem_fuel ? (fuel - rem_fuel) : 0;
  uint64_t bench_elapsed_ns = 0;
  if (tr == 0 && tsfg_rt_has_exc(e) == 0 && bench_iters > 0) {
    TsfgVal bench_out = {0, 0, 0, 0};
    for (uint32_t w = 0; w < bench_warmup; w++) {
      tsfg_rt_reset_call(e, fuel, 64);
      entry_fn(e, NULL, call_args, (uint32_t)arg_count, &bench_out);
    }
    uint64_t t0 = tsfg_bench_now_ns();
    for (uint32_t it = 0; it < bench_iters; it++) {
      tsfg_rt_reset_call(e, fuel, 64);
      entry_fn(e, NULL, call_args, (uint32_t)arg_count, &bench_out);
    }
    uint64_t t1 = tsfg_bench_now_ns();
    bench_elapsed_ns = (t1 >= t0) ? (t1 - t0) : 0;
  }
  if (tr != 0) {
    printf("{\\"status\\":\\"trap\\",\\"trap\\":%d,\\"code\\":\\"%s\\",\\"fuelConsumed\\":%llu,\\"gcAllocDelta\\":%llu,\\"arenaUsedBytes\\":%llu,\\"arenaPeakBytes\\":%llu}\\n", tr, tsfg_trap_code_name(tr), (unsigned long long)fuel_consumed, (unsigned long long)gc_alloc_delta, (unsigned long long)arena_used, (unsigned long long)arena_peak);
    exit_code = 2;
  } else if (tsfg_rt_has_exc(e) != 0) {
    TsfgVal ex = tsfg_rt_take_exc(e);
    printf("{\\"status\\":\\"managed_exception\\",\\"code\\":\\"r01-e-uncaught\\",\\"tag\\":%u,\\"i32\\":%d,\\"fuelConsumed\\":%llu,\\"gcAllocDelta\\":%llu,\\"arenaUsedBytes\\":%llu,\\"arenaPeakBytes\\":%llu}\\n", (unsigned)ex.tag, ex.tag == 9 ? 0 : (int32_t)(uint32_t)ex.payload, (unsigned long long)fuel_consumed, (unsigned long long)gc_alloc_delta, (unsigned long long)arena_used, (unsigned long long)arena_peak);
    exit_code = 2;
  } else {
    uint64_t spay = (out_val.tag == 9) ? 0ULL : out_val.payload;
    printf("{\\"status\\":\\"ok\\",\\"tag\\":%u,\\"i32\\":%d,\\"i64\\":%lld,\\"i64Str\\":\\"%lld\\",\\"u32\\":%u,\\"u64\\":%llu,\\"u64Str\\":\\"%llu\\",\\"f32Bits\\":\\"%08x\\",\\"f64Bits\\":\\"%016llx\\",\\"bool\\":%s,\\"fuelConsumed\\":%llu,\\"gcAllocDelta\\":%llu,\\"arenaUsedBytes\\":%llu,\\"arenaPeakBytes\\":%llu",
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
      (unsigned long long)fuel_consumed,
      (unsigned long long)gc_alloc_delta,
      (unsigned long long)arena_used,
      (unsigned long long)arena_peak);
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
    if (bench_iters > 0) {
      printf(",\\"benchIters\\":%u,\\"elapsedNs\\":%llu", (unsigned)bench_iters, (unsigned long long)bench_elapsed_ns);
    }
    printf("}\\n");
  }
  tsfg_engine_destroy(e);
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
export function generateHotHostShimC(aotMeta, exportAttr, meta = {}) {
  const abiHashStr = typeof meta.abiHash === 'string' ? meta.abiHash : '';
  const staticSchemaHashStr = typeof meta.staticSchemaHash === 'string' ? meta.staticSchemaHash : '';
  const moduleGlobalCount = Number.isInteger(meta.globalCount) ? meta.globalCount : 0;

  const exportDecls = [];
  const exportWrappers = [];
  const descExportEntries = [];
  for (const [name, info] of Object.entries(aotMeta.exports ?? {})) {
    if (info?.emitted === false) continue;
    const safeSym = name.replace(/[^a-zA-Z0-9_]/g, '_');
    const cName = name.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
    exportDecls.push(`extern int32_t ${info.hotSym}(void *eng, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);`);
    exportWrappers.push(`${exportAttr} int32_t tsfg_hot_export_${safeSym}(void *eng, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out_val) {
  return ${info.hotSym}(eng, env, args, argc, out_val);
}`);
    descExportEntries.push(`  { "${cName}", tsfg_hot_export_${safeSym} }`);
  }
  const initSyms = Array.isArray(aotMeta.initFnSyms) ? aotMeta.initFnSyms : [];
  const initDecls = initSyms.map((sym) => `extern int32_t ${sym}(void *eng, void *env, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);`);
  const descExportsDecl = descExportEntries.length > 0
    ? `static const TsfgHotExportEntry g_tsfg_hot_exports[${descExportEntries.length}] = {\n${descExportEntries.join(',\n')}\n};`
    : '';
  const descInitsDecl = initSyms.length > 0
    ? `static const TsfgHotNativeFn g_tsfg_hot_inits[${initSyms.length}] = {\n  ${initSyms.join(',\n  ')}\n};`
    : '';
  const descDef = `typedef struct TsfgHotExportEntry {
  const char *name;
  TsfgHotNativeFn fn_ptr;
} TsfgHotExportEntry;

typedef struct TsfgHotModuleDesc {
  uint32_t magic;
  uint32_t version;
  uint32_t export_count;
  uint32_t init_count;
  const TsfgHotExportEntry *exports;
  const TsfgHotNativeFn *init_fns;
} TsfgHotModuleDesc;

${descExportsDecl}
${descInitsDecl}
${exportAttr} const TsfgHotModuleDesc tsfg_hot_module_desc = {
  0x54534647u,
  1u,
  ${descExportEntries.length}u,
  ${initSyms.length}u,
  ${descExportEntries.length > 0 ? 'g_tsfg_hot_exports' : 'NULL'},
  ${initSyms.length > 0 ? 'g_tsfg_hot_inits' : 'NULL'}
};`;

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

typedef struct TsfgArenaMark {
  size_t   offset;
  uint32_t slot_count;
  uint32_t reserved;
  uint64_t mark_gen;
} TsfgArenaMark;

typedef struct TsfgScratchSpan {
  uint32_t slot_index;
  uint32_t len;
  uint64_t born_gen;
  uint16_t elem_tag;
  uint16_t is_mut;
  uint32_t reserved;
} TsfgScratchSpan;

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
  TsfgArenaMark   (*arena_mark)(void *eng);
  int32_t         (*arena_rewind)(void *eng, TsfgArenaMark mark);
  void            (*arena_reset)(void *eng);
  size_t          (*arena_used_bytes)(void *eng);
  size_t          (*arena_peak_bytes)(void *eng);
  TsfgScratchSpan (*arena_alloc_span)(void *eng, uint16_t elem_tag, uint32_t len, uint32_t is_mut);
  TsfgVal         (*arena_span_get)(void *eng, TsfgScratchSpan span, uint32_t idx);
  void            (*arena_span_set)(void *eng, TsfgScratchSpan span, uint32_t idx, TsfgVal val);
  int32_t         (*span_is_mutable)(void *eng, void *span_obj);
  TsfgVal         (*span_get_unchecked)(void *eng, void *span_obj, uint32_t idx);
  void            (*span_set_unchecked)(void *eng, void *span_obj, uint32_t idx, TsfgVal val);
  uint64_t        (*scratch_mark_gen)(void *eng);
  int32_t         (*scratch_rewind_gen)(void *eng, uint64_t mark_gen);
  uint64_t        (*scratch_alloc_span_h)(void *eng, uint32_t elem_kind, uint32_t len, uint32_t is_mut);
  uint64_t        (*scratch_alloc_read_span_h)(void *eng, uint32_t elem_kind, const TsfgVal *src);
  uint32_t        (*scratch_span_len_h)(void *eng, uint64_t span_h);
  void            (*scratch_span_get_h)(void *eng, uint64_t span_h, uint32_t idx, TsfgVal *out_val);
  void            (*scratch_span_set_h)(void *eng, uint64_t span_h, uint32_t idx, const TsfgVal *val);
  void            (*vec_op)(void *eng, uint32_t op_code, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);
  void            (*vec_field_get)(void *eng, uint32_t vec_kind, uint32_t field_idx, const TsfgVal *vec_val, TsfgVal *out_val);
  void            (*byte_view_new)(void *eng, const TsfgVal *view, uint32_t is_writer, TsfgVal *out_val);
  void            (*byte_view_release)(void *eng, const TsfgVal *cursor);
  void            (*byte_op)(void *eng, uint32_t op_code, const TsfgVal *cursor, const TsfgVal *arg, TsfgVal *out_val);
  int32_t         (*call_host_fn)(void *eng, const uint8_t *name_ptr, size_t name_len, const TsfgVal *args, uint32_t argc, TsfgVal *out_val);
  uint32_t        (*scratch_write_op)(void *eng, uint32_t op_code, uint64_t span_h, uint32_t offset, const TsfgVal *val);
  void            (*record_aot_frame)(void *eng, const char *file, uint32_t line, uint32_t column, const char *function_name);
  void*           (*alloc_byte_array)(void *eng, uint32_t initial_len);
  void*           (*alloc_packed_array)(void *eng, uint32_t elem_kind, uint32_t initial_len);
} TsfgHostApi;

extern uint32_t tsfg_hot_module_fn_count(void);
extern void *tsfg_hot_module_get_fn(uint32_t local_idx);
${exportDecls.join('\n')}
${initDecls.join('\n')}

static const TsfgHostApi *g_host_api = NULL;
static uint32_t g_cell_map_static[8192];
static uint32_t *g_cell_map_ptr = g_cell_map_static;
static uint32_t g_cell_map_len = 0u;

${exportAttr} const char *tsfg_aot_abi_hash(void) { return "${abiHashStr}"; }
${exportAttr} const char *tsfg_aot_static_schema_hash(void) { return "${staticSchemaHashStr}"; }
${exportAttr} uint32_t tsfg_aot_module_global_count(void) { return ${moduleGlobalCount}u; }

${exportAttr} int32_t tsfg_hot_bind_host_api(const TsfgHostApi *api) {
  if (!api || api->abi_version != 1u || api->struct_size < (uint32_t)sizeof(TsfgHostApi)) {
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
uint64_t tsfg_rt_get_fuel(void *eng) { return g_host_api ? g_host_api->get_fuel(eng) : 0ULL; }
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
int32_t tsfg_rt_span_is_mutable(void *eng, void *span_obj) { return g_host_api ? g_host_api->span_is_mutable(eng, span_obj) : 0; }
TsfgVal tsfg_rt_span_get_unchecked(void *eng, void *span_obj, uint32_t idx) { TsfgVal u = {0,0,0,0}; return g_host_api ? g_host_api->span_get_unchecked(eng, span_obj, idx) : u; }
void tsfg_rt_span_set_unchecked(void *eng, void *span_obj, uint32_t idx, TsfgVal val) { if (g_host_api) g_host_api->span_set_unchecked(eng, span_obj, idx, val); }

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

TsfgArenaMark tsfg_rt_arena_mark(void *eng) { TsfgArenaMark m = {0,0,0,0}; return g_host_api ? g_host_api->arena_mark(eng) : m; }
int32_t tsfg_rt_arena_rewind(void *eng, TsfgArenaMark mark) { return g_host_api ? g_host_api->arena_rewind(eng, mark) : 13; }
void tsfg_rt_arena_reset(void *eng) { if (g_host_api) g_host_api->arena_reset(eng); }
size_t tsfg_rt_arena_used_bytes(void *eng) { return g_host_api ? g_host_api->arena_used_bytes(eng) : 0u; }
size_t tsfg_rt_arena_peak_bytes(void *eng) { return g_host_api ? g_host_api->arena_peak_bytes(eng) : 0u; }
TsfgScratchSpan tsfg_rt_arena_alloc_span(void *eng, uint16_t elem_tag, uint32_t len, uint32_t is_mut) { TsfgScratchSpan s = {0,0,0,0,0,0}; return g_host_api ? g_host_api->arena_alloc_span(eng, elem_tag, len, is_mut) : s; }
TsfgVal tsfg_rt_arena_span_get(void *eng, TsfgScratchSpan span, uint32_t idx) { TsfgVal u = {0,0,0,0}; return g_host_api ? g_host_api->arena_span_get(eng, span, idx) : u; }
void tsfg_rt_arena_span_set(void *eng, TsfgScratchSpan span, uint32_t idx, TsfgVal val) { if (g_host_api) g_host_api->arena_span_set(eng, span, idx, val); }
uint64_t tsfg_rt_scratch_mark_gen(void *eng) { return g_host_api ? g_host_api->scratch_mark_gen(eng) : 0ULL; }
int32_t tsfg_rt_scratch_rewind_gen(void *eng, uint64_t mark_gen) { return g_host_api ? g_host_api->scratch_rewind_gen(eng, mark_gen) : 13; }
uint64_t tsfg_rt_scratch_alloc_span_h(void *eng, uint32_t elem_kind, uint32_t len, uint32_t is_mut) { return g_host_api ? g_host_api->scratch_alloc_span_h(eng, elem_kind, len, is_mut) : 0ULL; }
uint64_t tsfg_rt_scratch_alloc_read_span_h(void *eng, uint32_t elem_kind, const TsfgVal *src) { return g_host_api ? g_host_api->scratch_alloc_read_span_h(eng, elem_kind, src) : 0ULL; }
uint32_t tsfg_rt_scratch_span_len_h(void *eng, uint64_t span_h) { return g_host_api ? g_host_api->scratch_span_len_h(eng, span_h) : 0u; }
void tsfg_rt_scratch_span_get_h(void *eng, uint64_t span_h, uint32_t idx, TsfgVal *out_val) { if (g_host_api) g_host_api->scratch_span_get_h(eng, span_h, idx, out_val); else if (out_val) { TsfgVal u = {0,0,0,0}; *out_val = u; } }
void tsfg_rt_scratch_span_set_h(void *eng, uint64_t span_h, uint32_t idx, const TsfgVal *val) { if (g_host_api) g_host_api->scratch_span_set_h(eng, span_h, idx, val); }
void tsfg_rt_vec_op(void *eng, uint32_t op_code, const TsfgVal *args, uint32_t argc, TsfgVal *out_val) { if (g_host_api) g_host_api->vec_op(eng, op_code, args, argc, out_val); else if (out_val) { TsfgVal u = {0,0,0,0}; *out_val = u; } }
void tsfg_rt_vec_field_get(void *eng, uint32_t vec_kind, uint32_t field_idx, const TsfgVal *vec_val, TsfgVal *out_val) { if (g_host_api) g_host_api->vec_field_get(eng, vec_kind, field_idx, vec_val, out_val); else if (out_val) { TsfgVal u = {0,0,0,0}; *out_val = u; } }
void tsfg_rt_byte_view_new(void *eng, const TsfgVal *view, uint32_t is_writer, TsfgVal *out_val) { if (g_host_api) g_host_api->byte_view_new(eng, view, is_writer, out_val); else if (out_val) { TsfgVal u = {0,0,0,0}; *out_val = u; } }
void tsfg_rt_byte_view_release(void *eng, const TsfgVal *cursor) { if (g_host_api) g_host_api->byte_view_release(eng, cursor); }
void tsfg_rt_byte_op(void *eng, uint32_t op_code, const TsfgVal *cursor, const TsfgVal *arg, TsfgVal *out_val) { if (g_host_api) g_host_api->byte_op(eng, op_code, cursor, arg, out_val); else if (out_val) { TsfgVal u = {0,0,0,0}; *out_val = u; } }
int32_t tsfg_rt_call_host_fn(void *eng, const uint8_t *name_ptr, size_t name_len, const TsfgVal *args, uint32_t argc, TsfgVal *out_val) { return g_host_api ? g_host_api->call_host_fn(eng, name_ptr, name_len, args, argc, out_val) : 13; }
uint32_t tsfg_rt_scratch_write_op(void *eng, uint32_t op_code, uint64_t span_h, uint32_t offset, const TsfgVal *val) { return g_host_api ? g_host_api->scratch_write_op(eng, op_code, span_h, offset, val) : 0u; }
void tsfg_rt_record_aot_frame(void *eng, const char *file, uint32_t line, uint32_t column, const char *function_name) { if (g_host_api && g_host_api->record_aot_frame) g_host_api->record_aot_frame(eng, file, line, column, function_name); }
void *tsfg_rt_alloc_byte_array(void *eng, uint32_t initial_len) { return (g_host_api && g_host_api->alloc_byte_array) ? g_host_api->alloc_byte_array(eng, initial_len) : NULL; }
void *tsfg_rt_alloc_packed_array(void *eng, uint32_t elem_kind, uint32_t initial_len) { return (g_host_api && g_host_api->alloc_packed_array) ? g_host_api->alloc_packed_array(eng, elem_kind, initial_len) : NULL; }
${exportWrappers.join('\n')}
${descDef}
`;
}

export function generateSharedLibHarnessC(aotMeta, exportAttr, callPrefix, meta = {}) {
  const decls = [];
  const wrappers = [];
  const abiHashStr = typeof meta.abiHash === 'string' ? meta.abiHash : '';
  const staticSchemaHashStr = typeof meta.staticSchemaHash === 'string' ? meta.staticSchemaHash : '';
  const moduleGlobalCount = Number.isInteger(meta.globalCount) ? meta.globalCount : 0;

  for (const [name, info] of Object.entries(aotMeta.exports ?? {})) {
    if (info?.emitted === false) continue;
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
