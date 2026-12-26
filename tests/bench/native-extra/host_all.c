// SPDX-License-Identifier: MIT
// Native C11 Host-ABI Benchmark Driver:
//   Measures 50,000 Host <-> Script calls + 8 KiB zero-copy batch UI command buffer read across:
//     --mode tsfg-vm   (links libtsfg_runtime.a, loads .tbc bytecode module)
//     --mode tsfg-aot  (links libtsfg_runtime.a, loads AOT hot-so library)
//     --mode qjs       (optional, compiled with -DTSFG_BENCH_HAS_QJS, links QuickJS C-API)
//     --mode cpp-virt  (C function-pointer vtable dispatch baseline)
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#if defined(__unix__) || defined(__APPLE__)
#include <sys/resource.h>
#endif

#include "tsfg_runtime.h"

#ifdef TSFG_BENCH_HAS_QJS
#include "quickjs.h"
#endif

#define HALF_CALLS 25000
#define CMD_COUNT 512u
#define CMD_BUF_BYTES (CMD_COUNT * 16u)

static volatile int32_t g_sink = 0;

static double now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec * 1e9 + (double)ts.tv_nsec;
}

static long long peak_rss_kb(void) {
#if defined(__linux__)
  struct rusage ru;
  if (getrusage(RUSAGE_SELF, &ru) == 0) {
    return (long long)ru.ru_maxrss;
  }
#elif defined(__APPLE__)
  struct rusage ru;
  if (getrusage(RUSAGE_SELF, &ru) == 0) {
    return (long long)(ru.ru_maxrss / 1024);
  }
#endif
  return 0;
}

static inline TsfgVal make_val_i32(int32_t v) {
  TsfgVal out;
  out.tag = TSFG_TAG_I32;
  out.flags = 0u;
  out.aux = 0u;
  out.payload = (uint64_t)(uint32_t)v;
  return out;
}

static inline int32_t val_as_i32(TsfgVal v) {
  return (int32_t)(uint32_t)v.payload;
}

static uint32_t fnv1a_bytes(const uint8_t* ptr, uint32_t len) {
  uint32_t h = 2166136261u;
  for (uint32_t i = 0; i < len; ++i) {
    h = (h ^ (uint32_t)ptr[i]) * 16777619u;
  }
  return h;
}

static uint8_t* read_file_all(const char* path, size_t* out_len) {
  FILE* fp = fopen(path, "rb");
  if (!fp) return NULL;
  if (fseek(fp, 0, SEEK_END) != 0) {
    fclose(fp);
    return NULL;
  }
  long sz = ftell(fp);
  if (sz <= 0 || fseek(fp, 0, SEEK_SET) != 0) {
    fclose(fp);
    return NULL;
  }
  uint8_t* buf = (uint8_t*)malloc((size_t)sz + 1u);
  if (!buf) {
    fclose(fp);
    return NULL;
  }
  size_t n = fread(buf, 1u, (size_t)sz, fp);
  fclose(fp);
  if (n != (size_t)sz) {
    free(buf);
    return NULL;
  }
  buf[n] = 0;
  *out_len = n;
  return buf;
}

/* ========================================================================= */
/* tsfg C-ABI Host Callback (`host_accum`)                                   */
/* ========================================================================= */
static int32_t tsfg_host_accum_cb(
    TsfgEngineHandle eng,
    void* env_obj,
    const TsfgVal* args,
    uint32_t argc,
    TsfgVal* out_val) {
  (void)eng;
  (void)env_obj;
  if (argc < 2u) return -1;
  uint32_t a = (uint32_t)val_as_i32(args[0]);
  uint32_t b = (uint32_t)val_as_i32(args[1]);
  uint32_t res = (a + b * 31u) ^ 0x5A3C9617u;
  if (out_val) {
    *out_val = make_val_i32((int32_t)res);
  }
  return 0;
}

#include "tsfg_val_helpers.h"
#include "/home/spark/tsfg-bench/native-bench/host_bindgen.h"
typedef struct TsfgHostCtx {
  TsfgEngineHandle eng;
  TsfgModuleHandle mod;
  TsfgScriptExports exp;
} TsfgHostCtx;

static int32_t run_tsfg_iter(TsfgHostCtx* ctx, int32_t inner) {
  const int32_t half = HALF_CALLS * inner;
  tsfg_engine_set_call_budget(ctx->eng, 100000000ULL, 64u);

  int32_t acc = 1337;
  TsfgVal args[2];
  TsfgVal out = make_val_i32(0);

  /* 25,000 * inner Host -> Script calls */
  for (int32_t i = 0; i < half; ++i) {
    args[0] = make_val_i32(i);
    args[1] = make_val_i32(acc);
    if (tsfg_module_call(ctx->mod, "hostTickStep", args, 2u, &out) != 0) {
      fprintf(stderr, "hostTickStep failed at i=%d trap=%d\n", i, tsfg_rt_get_trap(ctx->eng));
      exit(4);
    }
    acc = val_as_i32(out);
  }

  /* 25,000 * inner Script -> Host calls */
  args[0] = make_val_i32(half);
  args[1] = make_val_i32(acc);
  if (tsfg_module_call(ctx->mod, "scriptCallHost", args, 2u, &out) != 0) {
    fprintf(stderr, "scriptCallHost failed trap=%d\n", tsfg_rt_get_trap(ctx->eng));
    exit(5);
  }
  acc = val_as_i32(out);

  /* Batch 8 KiB draw command buffer fill + zero-copy host read */
  args[0] = make_val_i32(acc);
  if (tsfg_module_call(ctx->mod, "fillDrawCmdBuf", args, 1u, &out) != 0) {
    fprintf(stderr, "fillDrawCmdBuf failed trap=%d\n", tsfg_rt_get_trap(ctx->eng));
    exit(6);
  }
  int32_t written = val_as_i32(out);

  TsfgVal buf_val = make_val_i32(0);
  if (tsfg_module_call(ctx->mod, "getDrawCmdBuf", NULL, 0u, &buf_val) != 0) {
    fprintf(stderr, "getDrawCmdBuf failed trap=%d\n", tsfg_rt_get_trap(ctx->eng));
    exit(7);
  }
  uint32_t raw_len = 0u;
  const uint8_t* raw_ptr = tsfg_rt_byte_array_data((void*)(uintptr_t)buf_val.payload, &raw_len);
  if (!raw_ptr || raw_len < CMD_BUF_BYTES) {
    fprintf(stderr, "tsfg_rt_byte_array_data failed ptr=%p len=%u\n", (const void*)raw_ptr, raw_len);
    exit(8);
  }
  uint32_t buf_hash = fnv1a_bytes(raw_ptr, CMD_BUF_BYTES);
  return (int32_t)((uint32_t)acc ^ buf_hash ^ (uint32_t)written);
}


static int32_t run_tsfg_bindgen_iter(TsfgHostCtx* ctx, int32_t inner) {
  const int32_t half = HALF_CALLS * inner;
  tsfg_engine_set_call_budget(ctx->eng, 100000000ULL, 64u);
  int32_t acc = 1337;
  for (int32_t i = 0; i < half; ++i) {
    if (tsfg_call_hostTickStep(&ctx->exp, i, acc, &acc) != 0) exit(4);
  }
  if (tsfg_call_scriptCallHost(&ctx->exp, half, acc, &acc) != 0) exit(5);
  int32_t written = 0;
  if (tsfg_call_fillDrawCmdBuf(&ctx->exp, acc, &written) != 0) exit(6);
  TsfgVal buf_val = make_val_i32(0);
  if (tsfg_module_call(ctx->mod, "getDrawCmdBuf", NULL, 0u, &buf_val) != 0) exit(7);
  uint32_t raw_len = 0u;
  const uint8_t* raw_ptr = tsfg_rt_byte_array_data((void*)(uintptr_t)buf_val.payload, &raw_len);
  if (!raw_ptr || raw_len < CMD_BUF_BYTES) exit(8);
  uint32_t buf_hash = fnv1a_bytes(raw_ptr, CMD_BUF_BYTES);
  return (int32_t)((uint32_t)acc ^ buf_hash ^ (uint32_t)written);
}

static int32_t run_tsfg_eval_i32_iter(TsfgHostCtx* ctx, int32_t inner) {
  const int32_t half = HALF_CALLS * inner;
  tsfg_engine_set_call_budget(ctx->eng, 100000000ULL, 64u);
  int32_t acc = 1337;
  for (int32_t i = 0; i < half; ++i) {
    if (tsfg_module_eval_i32(ctx->mod, ctx->exp.fn_hostTickStep, i, acc, &acc) != 0) exit(4);
  }
  if (tsfg_module_eval_i32(ctx->mod, ctx->exp.fn_scriptCallHost, half, acc, &acc) != 0) exit(5);
  int32_t written = 0;
  if (tsfg_module_eval_i32(ctx->mod, ctx->exp.fn_fillDrawCmdBuf, acc, 0, &written) != 0) exit(6);
  TsfgVal buf_val = make_val_i32(0);
  if (tsfg_module_call(ctx->mod, "getDrawCmdBuf", NULL, 0u, &buf_val) != 0) exit(7);
  uint32_t raw_len = 0u;
  const uint8_t* raw_ptr = tsfg_rt_byte_array_data((void*)(uintptr_t)buf_val.payload, &raw_len);
  if (!raw_ptr || raw_len < CMD_BUF_BYTES) exit(8);
  uint32_t buf_hash = fnv1a_bytes(raw_ptr, CMD_BUF_BYTES);
  return (int32_t)((uint32_t)acc ^ buf_hash ^ (uint32_t)written);
}

/* ========================================================================= */
/* Native C Virtual-Table Dispatch Baseline (`--mode cpp-virt`)              */
/* ========================================================================= */
typedef struct VirtScriptVtable {
  int32_t (*tick_step)(void* self, int32_t entity_id, int32_t state);
  int32_t (*host_accum)(void* self, int32_t a, int32_t b);
  int32_t (*fill_cmds)(void* self, int32_t seed);
  const uint8_t* (*get_cmds)(void* self, uint32_t* out_len);
} VirtScriptVtable;

typedef struct VirtScriptImpl {
  const VirtScriptVtable* vtbl;
  uint8_t cmd_buf[CMD_BUF_BYTES];
} VirtScriptImpl;

static int32_t virt_tick_step(void* self, int32_t entity_id, int32_t state) {
  (void)self;
  uint32_t a = (uint32_t)(entity_id + 1) * 1103515245u;
  uint32_t h = ((uint32_t)state ^ a) * 16777619u;
  return (int32_t)(h ^ (h >> 13));
}

static int32_t virt_host_accum(void* self, int32_t a, int32_t b) {
  (void)self;
  return (int32_t)(((uint32_t)a + (uint32_t)b * 31u) ^ 0x5A3C9617u);
}

static inline void c_write_u32_le(uint8_t* buf, uint32_t off, uint32_t v) {
  buf[off] = (uint8_t)(v & 0xFFu);
  buf[off + 1u] = (uint8_t)((v >> 8) & 0xFFu);
  buf[off + 2u] = (uint8_t)((v >> 16) & 0xFFu);
  buf[off + 3u] = (uint8_t)((v >> 24) & 0xFFu);
}

static int32_t virt_fill_cmds(void* self, int32_t seed) {
  VirtScriptImpl* impl = (VirtScriptImpl*)self;
  uint32_t s = (uint32_t)seed;
  for (uint32_t i = 0; i < CMD_COUNT; ++i) {
    uint32_t base = i * 16u;
    uint32_t opcode = (i & 7u) + 1u;
    uint32_t xy = ((i * 13u + s) & 0xFFFFu) | (((i * 29u + 7u) & 0xFFFFu) << 16);
    uint32_t wh = (32u + (i & 63u)) | ((16u + ((i * 3u) & 31u)) << 16);
    uint32_t rgba = (s ^ i) * 16777619u;
    c_write_u32_le(impl->cmd_buf, base, opcode);
    c_write_u32_le(impl->cmd_buf, base + 4u, xy);
    c_write_u32_le(impl->cmd_buf, base + 8u, wh);
    c_write_u32_le(impl->cmd_buf, base + 12u, rgba);
    s += 1013904223u;
  }
  return (int32_t)CMD_BUF_BYTES;
}

static const uint8_t* virt_get_cmds(void* self, uint32_t* out_len) {
  VirtScriptImpl* impl = (VirtScriptImpl*)self;
  *out_len = CMD_BUF_BYTES;
  return impl->cmd_buf;
}

static const VirtScriptVtable g_virt_vtbl = {
    virt_tick_step,
    virt_host_accum,
    virt_fill_cmds,
    virt_get_cmds,
};

static VirtScriptImpl* volatile g_virt_ptr = NULL;

static int32_t run_virt_iter(int32_t inner) {
  VirtScriptImpl* impl = g_virt_ptr;
  const int32_t half = HALF_CALLS * inner;
  int32_t acc = 1337;
  for (int32_t i = 0; i < half; ++i) {
    acc = impl->vtbl->tick_step(impl, i, acc);
  }
  for (int32_t i = 0; i < half; ++i) {
    acc = impl->vtbl->host_accum(impl, acc, i);
  }
  int32_t written = impl->vtbl->fill_cmds(impl, acc);
  uint32_t raw_len = 0u;
  const uint8_t* raw_ptr = impl->vtbl->get_cmds(impl, &raw_len);
  uint32_t buf_hash = fnv1a_bytes(raw_ptr, raw_len);
  return (int32_t)((uint32_t)acc ^ buf_hash ^ (uint32_t)written);
}

#ifdef TSFG_BENCH_HAS_QJS
/* ========================================================================= */
/* QuickJS C-API Host-ABI Driver (`--mode qjs`)                              */
/* ========================================================================= */
static JSValue qjs_host_accum(JSContext* ctx, JSValueConst this_val, int argc, JSValueConst* argv) {
  (void)this_val;
  if (argc < 2) return JS_EXCEPTION;
  int32_t a = 0, b = 0;
  JS_ToInt32(ctx, &a, argv[0]);
  JS_ToInt32(ctx, &b, argv[1]);
  uint32_t res = ((uint32_t)a + (uint32_t)b * 31u) ^ 0x5A3C9617u;
  return JS_NewInt32(ctx, (int32_t)res);
}

typedef struct QjsHostCtx {
  JSRuntime* rt;
  JSContext* ctx;
  JSValue fn_tick;
  JSValue fn_call_host;
  JSValue fn_fill;
  JSValue fn_get_buf;
} QjsHostCtx;

static int32_t run_qjs_iter(QjsHostCtx* q, int32_t inner) {
  const int32_t half = HALF_CALLS * inner;
  int32_t acc = 1337;
  JSValue args[2];

  for (int32_t i = 0; i < half; ++i) {
    args[0] = JS_NewInt32(q->ctx, i);
    args[1] = JS_NewInt32(q->ctx, acc);
    JSValue rv = JS_Call(q->ctx, q->fn_tick, JS_UNDEFINED, 2, args);
    JS_ToInt32(q->ctx, &acc, rv);
    JS_FreeValue(q->ctx, rv);
  }

  args[0] = JS_NewInt32(q->ctx, half);
  args[1] = JS_NewInt32(q->ctx, acc);
  JSValue r2 = JS_Call(q->ctx, q->fn_call_host, JS_UNDEFINED, 2, args);
  JS_ToInt32(q->ctx, &acc, r2);
  JS_FreeValue(q->ctx, r2);

  args[0] = JS_NewInt32(q->ctx, acc);
  JSValue r3 = JS_Call(q->ctx, q->fn_fill, JS_UNDEFINED, 1, args);
  int32_t written = 0;
  JS_ToInt32(q->ctx, &written, r3);
  JS_FreeValue(q->ctx, r3);

  JSValue buf_val = JS_Call(q->ctx, q->fn_get_buf, JS_UNDEFINED, 0, NULL);
  uint32_t buf_hash = 2166136261u;
  size_t ab_size = 0;
  uint8_t* ab_ptr = JS_GetArrayBuffer(q->ctx, &ab_size, buf_val);
  if (ab_ptr && ab_size >= CMD_BUF_BYTES) {
    buf_hash = fnv1a_bytes(ab_ptr, CMD_BUF_BYTES);
  } else {
    for (uint32_t i = 0; i < CMD_BUF_BYTES; ++i) {
      JSValue el = JS_GetPropertyUint32(q->ctx, buf_val, i);
      int32_t bv = 0;
      JS_ToInt32(q->ctx, &bv, el);
      JS_FreeValue(q->ctx, el);
      buf_hash = (buf_hash ^ (uint32_t)(bv & 0xFF)) * 16777619u;
    }
  }
  JS_FreeValue(q->ctx, buf_val);
  return (int32_t)((uint32_t)acc ^ buf_hash ^ (uint32_t)written);
}
#endif

int main(int argc, char** argv) {
  int warmup = 3;
  int iters = 15;
  int32_t inner = 1;
  const char* mode = "cpp-virt";
  const char* module_path = NULL;

  for (int i = 1; i < argc; ++i) {
    if (strcmp(argv[i], "--warmup") == 0 && i + 1 < argc) {
      warmup = atoi(argv[++i]);
    } else if (strcmp(argv[i], "--iters") == 0 && i + 1 < argc) {
      iters = atoi(argv[++i]);
    } else if (strcmp(argv[i], "--inner") == 0 && i + 1 < argc) {
      inner = (int32_t)strtol(argv[++i], NULL, 10);
    } else if (strcmp(argv[i], "--mode") == 0 && i + 1 < argc) {
      mode = argv[++i];
    } else if ((strcmp(argv[i], "--module") == 0 || strcmp(argv[i], "--script") == 0) && i + 1 < argc) {
      module_path = argv[++i];
    }
  }
  if (warmup < 0) warmup = 0;
  if (iters < 1) iters = 1;
  if (inner < 1) inner = 1;

  int is_bindgen_vm = strcmp(mode, "tsfg-vm-bindgen") == 0;
  int is_bindgen_aot = strcmp(mode, "tsfg-aot-bindgen") == 0;
  int is_eval_vm = strcmp(mode, "tsfg-vm-eval-i32") == 0;
  int is_eval_aot = strcmp(mode, "tsfg-aot-eval-i32") == 0;
  int is_tsfg_vm = strcmp(mode, "tsfg-vm") == 0 || is_bindgen_vm || is_eval_vm;
  int is_tsfg_aot = strcmp(mode, "tsfg-aot") == 0 || is_bindgen_aot || is_eval_aot;
  int is_qjs = strcmp(mode, "qjs") == 0;
  int is_virt = strcmp(mode, "cpp-virt") == 0;

  if (!is_tsfg_vm && !is_tsfg_aot && !is_qjs && !is_virt) {
    fprintf(stderr, "unsupported --mode %s\n", mode);
    return 2;
  }

  TsfgHostCtx tsfg_ctx;
  memset(&tsfg_ctx, 0, sizeof(tsfg_ctx));
  VirtScriptImpl virt_impl;
  memset(&virt_impl, 0, sizeof(virt_impl));
  virt_impl.vtbl = &g_virt_vtbl;
  g_virt_ptr = &virt_impl;

#ifdef TSFG_BENCH_HAS_QJS
  QjsHostCtx qjs_ctx;
  memset(&qjs_ctx, 0, sizeof(qjs_ctx));
#endif

  if (is_tsfg_vm || is_tsfg_aot) {
    if (!module_path) {
      fprintf(stderr, "--module <path> required for --mode %s\n", mode);
      return 2;
    }
    tsfg_ctx.eng = tsfg_engine_create(32u * 1024u * 1024u, 256u * 1024u, 1u);
    if (!tsfg_ctx.eng) {
      fprintf(stderr, "tsfg_engine_create failed\n");
      return 1;
    }
    if (tsfg_rt_register_host_fn(tsfg_ctx.eng, "host_accum", &tsfg_host_accum_cb) != 0) {
      fprintf(stderr, "tsfg_rt_register_host_fn failed\n");
      return 1;
    }
    if (is_tsfg_aot) {
      tsfg_ctx.mod = tsfg_engine_load_hot_library_ex(tsfg_ctx.eng, module_path, TSFG_LOAD_AUTO_INIT);
    } else {
      size_t bc_len = 0;
      uint8_t* bc = read_file_all(module_path, &bc_len);
      if (!bc) {
        fprintf(stderr, "failed to read module %s\n", module_path);
        return 1;
      }
      tsfg_ctx.mod = tsfg_engine_load_module_ex(tsfg_ctx.eng, bc, bc_len, TSFG_LOAD_AUTO_INIT);
      free(bc);
    }
    if (!tsfg_ctx.mod) {
      fprintf(stderr, "failed to load tsfg module %s\n", module_path);
      return 1;
    }
    if (tsfg_bind_exports(tsfg_ctx.eng, tsfg_ctx.mod, &tsfg_ctx.exp) != 0) {
      fprintf(stderr, "tsfg_bind_exports failed\n");
      return 1;
    }
  } else if (is_qjs) {
#ifdef TSFG_BENCH_HAS_QJS
    if (!module_path) {
      fprintf(stderr, "--script <path.js> required for --mode qjs\n");
      return 2;
    }
    size_t src_len = 0;
    uint8_t* src = read_file_all(module_path, &src_len);
    if (!src) {
      fprintf(stderr, "failed to read script %s\n", module_path);
      return 1;
    }
    qjs_ctx.rt = JS_NewRuntime();
    qjs_ctx.ctx = JS_NewContext(qjs_ctx.rt);
    JSValue global = JS_GetGlobalObject(qjs_ctx.ctx);
    JS_SetPropertyStr(qjs_ctx.ctx, global, "host_accum",
                      JS_NewCFunction(qjs_ctx.ctx, qjs_host_accum, "host_accum", 2));
    JSValue ev = JS_Eval(qjs_ctx.ctx, (const char*)src, src_len, module_path, JS_EVAL_TYPE_GLOBAL);
    free(src);
    if (JS_IsException(ev)) {
      fprintf(stderr, "QuickJS eval exception\n");
      return 1;
    }
    JS_FreeValue(qjs_ctx.ctx, ev);
    qjs_ctx.fn_tick = JS_GetPropertyStr(qjs_ctx.ctx, global, "hostTickStep");
    qjs_ctx.fn_call_host = JS_GetPropertyStr(qjs_ctx.ctx, global, "scriptCallHost");
    qjs_ctx.fn_fill = JS_GetPropertyStr(qjs_ctx.ctx, global, "fillDrawCmdBuf");
    qjs_ctx.fn_get_buf = JS_GetPropertyStr(qjs_ctx.ctx, global, "getDrawCmdBuf");
    JS_FreeValue(qjs_ctx.ctx, global);
#else
    fprintf(stderr, "QuickJS C-API support not compiled in (define TSFG_BENCH_HAS_QJS)\n");
    return 2;
#endif
  }

  double t0 = now_ns();
  int32_t expected = 0;
  if (is_tsfg_vm || is_tsfg_aot) expected = run_tsfg_iter(&tsfg_ctx, inner);
  else if (is_virt) expected = run_virt_iter(inner);
#ifdef TSFG_BENCH_HAS_QJS
  else if (is_qjs) expected = run_qjs_iter(&qjs_ctx, inner);
#endif
  double first_iter_ns = now_ns() - t0;
  g_sink = expected;

  for (int w = 0; w < warmup; ++w) {
    int32_t c = 0;
    if (is_eval_vm || is_eval_aot) c = run_tsfg_eval_i32_iter(&tsfg_ctx, inner); else if (is_bindgen_vm || is_bindgen_aot) c = run_tsfg_bindgen_iter(&tsfg_ctx, inner); else if (is_tsfg_vm || is_tsfg_aot) c = run_tsfg_iter(&tsfg_ctx, inner);
    else if (is_virt) c = run_virt_iter(inner);
#ifdef TSFG_BENCH_HAS_QJS
    else if (is_qjs) c = run_qjs_iter(&qjs_ctx, inner);
#endif
    g_sink = c;
    if (c != expected) {
      fprintf(stderr, "CHECKSUM_MISMATCH warmup expected=%d got=%d\n", expected, c);
      return 3;
    }
  }

  double* samples = (double*)malloc((size_t)iters * sizeof(double));
  if (!samples) return 1;
  for (int i = 0; i < iters; ++i) {
    double s0 = now_ns();
    int32_t c = 0;
    if (is_eval_vm || is_eval_aot) c = run_tsfg_eval_i32_iter(&tsfg_ctx, inner); else if (is_bindgen_vm || is_bindgen_aot) c = run_tsfg_bindgen_iter(&tsfg_ctx, inner); else if (is_tsfg_vm || is_tsfg_aot) c = run_tsfg_iter(&tsfg_ctx, inner);
    else if (is_virt) c = run_virt_iter(inner);
#ifdef TSFG_BENCH_HAS_QJS
    else if (is_qjs) c = run_qjs_iter(&qjs_ctx, inner);
#endif
    double s1 = now_ns();
    g_sink = c;
    if (c != expected) {
      fprintf(stderr, "CHECKSUM_MISMATCH iter=%d expected=%d got=%d\n", i, expected, c);
      free(samples);
      return 3;
    }
    samples[i] = s1 - s0;
  }

  long long rss_kb = peak_rss_kb();
  printf("{\"status\":\"ok\",\"mode\":\"%s\",\"checksum\":%d,\"firstIterNs\":%.2f,\"samplesNs\":[",
         mode, expected, first_iter_ns);
  for (int i = 0; i < iters; ++i) {
    if (i > 0) putchar(',');
    printf("%.2f", samples[i]);
  }
  printf("],\"peakRssKb\":%lld}\n", rss_kb);
  fflush(stdout);
  free(samples);

  if (is_tsfg_vm || is_tsfg_aot) {
    tsfg_engine_unload_module(tsfg_ctx.eng, tsfg_ctx.mod);
    tsfg_engine_destroy(tsfg_ctx.eng);
  }
#ifdef TSFG_BENCH_HAS_QJS
  if (is_qjs) {
    JS_FreeValue(qjs_ctx.ctx, qjs_ctx.fn_tick);
    JS_FreeValue(qjs_ctx.ctx, qjs_ctx.fn_call_host);
    JS_FreeValue(qjs_ctx.ctx, qjs_ctx.fn_fill);
    JS_FreeValue(qjs_ctx.ctx, qjs_ctx.fn_get_buf);
    JS_FreeContext(qjs_ctx.ctx);
    JS_FreeRuntime(qjs_ctx.rt);
  }
#endif
  return 0;
}
