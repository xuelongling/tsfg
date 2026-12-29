// SPDX-License-Identifier: MIT
// Native C11 Host for `examples/flagship-swarm-sim`:
//   Links `include/tsfg_runtime.h` and `tsfg_runtime.lib` to drive 100,000+ entities across frames
//   with zero GenGc allocations, epoch-guarded ValueArena per-frame scratch buffers,
//   multi-threaded deterministic ECS CommandBuffer projectile spawn/despawn, compact binary
//   snapshot SHA-256 fingerprinting, and optional Vulkan/Lavapipe `--gpu` verification.
#pragma STDC FP_CONTRACT OFF

#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <pthread.h>
#include <time.h>
#endif

#include "tsfg_runtime.h"

#define SWARM_WORLD_SIZE   256.0f
#define SWARM_WORLD_HALF   128.0f
#define SWARM_GRID_DIM     16u
#define SWARM_GRID_BUCKETS 256u
#define SWARM_CHUNK_CAP    64u
#define SWARM_DT           0.015625f
#define SWARM_SNAP_MAGIC   0x5357524Du
#define SWARM_SNAP_SAMPLES 16u
#define SWARM_SNAP_BYTES   (32u + SWARM_SNAP_SAMPLES * 16u)
#define SWARM_MAX_THREADS  64u

typedef struct SwarmPos {
  float x;
  float y;
} SwarmPos;

typedef struct SwarmVel {
  float vx;
  float vy;
} SwarmVel;

typedef struct SwarmCell {
  uint32_t cell_x;
  uint32_t cell_y;
  uint32_t bucket;
} SwarmCell;

typedef struct SwarmAgentState {
  float energy;
  uint32_t cooldown;
  uint8_t faction;
  uint8_t alive;
  uint16_t pad;
} SwarmAgentState;

typedef struct SwarmProjectileTag {
  uint32_t ttl;
  uint32_t owner_bucket;
} SwarmProjectileTag;

typedef struct SwarmSimParams {
  float sep_w;
  float align_w;
  float coh_w;
  float grav_w;
  float max_speed;
  float dt;
} SwarmSimParams;

/* ========================================================================= */
/* Portable High-Resolution Monotonic Clock                                  */
/* ========================================================================= */
static uint64_t swarm_now_ns(void) {
#ifdef _WIN32
  LARGE_INTEGER cnt, freq;
  QueryPerformanceCounter(&cnt);
  QueryPerformanceFrequency(&freq);
  if (freq.QuadPart <= 0) return 0u;
  return (uint64_t)((cnt.QuadPart / freq.QuadPart) * 1000000000LL +
                    ((cnt.QuadPart % freq.QuadPart) * 1000000000LL) / freq.QuadPart);
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
#endif
}

/* ========================================================================= */
/* Compact RFC-6234 Streaming SHA-256 + CRC32 + FNV-1a                       */
/* ========================================================================= */
typedef struct Sha256Ctx {
  uint32_t state[8];
  uint64_t bit_len;
  uint8_t buf[64];
  uint32_t buf_len;
} Sha256Ctx;

static const uint32_t SHA256_K[64] = {
  0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
  0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
  0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
  0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
  0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
  0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
  0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
  0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u, 0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
};

static uint32_t rotr32(uint32_t x, uint32_t n) { return (x >> n) | (x << (32u - n)); }

static void sha256_transform(Sha256Ctx *ctx, const uint8_t block[64]) {
  uint32_t w[64];
  for (uint32_t i = 0; i < 16u; ++i) {
    w[i] = ((uint32_t)block[i * 4u] << 24) | ((uint32_t)block[i * 4u + 1u] << 16) |
           ((uint32_t)block[i * 4u + 2u] << 8) | (uint32_t)block[i * 4u + 3u];
  }
  for (uint32_t i = 16u; i < 64u; ++i) {
    uint32_t s0 = rotr32(w[i - 15u], 7u) ^ rotr32(w[i - 15u], 18u) ^ (w[i - 15u] >> 3);
    uint32_t s1 = rotr32(w[i - 2u], 17u) ^ rotr32(w[i - 2u], 19u) ^ (w[i - 2u] >> 10);
    w[i] = w[i - 16u] + s0 + w[i - 7u] + s1;
  }
  uint32_t a = ctx->state[0], b = ctx->state[1], c = ctx->state[2], d = ctx->state[3];
  uint32_t e = ctx->state[4], f = ctx->state[5], g = ctx->state[6], h = ctx->state[7];
  for (uint32_t i = 0; i < 64u; ++i) {
    uint32_t S1 = rotr32(e, 6u) ^ rotr32(e, 11u) ^ rotr32(e, 25u);
    uint32_t ch = (e & f) ^ ((~e) & g);
    uint32_t t1 = h + S1 + ch + SHA256_K[i] + w[i];
    uint32_t S0 = rotr32(a, 2u) ^ rotr32(a, 13u) ^ rotr32(a, 22u);
    uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
    uint32_t t2 = S0 + maj;
    h = g; g = f; f = e; e = d + t1;
    d = c; c = b; b = a; a = t1 + t2;
  }
  ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
  ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static void sha256_init(Sha256Ctx *ctx) {
  ctx->state[0] = 0x6a09e667u; ctx->state[1] = 0xbb67ae85u;
  ctx->state[2] = 0x3c6ef372u; ctx->state[3] = 0xa54ff53au;
  ctx->state[4] = 0x510e527fu; ctx->state[5] = 0x9b05688cu;
  ctx->state[6] = 0x1f83d9abu; ctx->state[7] = 0x5be0cd19u;
  ctx->bit_len = 0u;
  ctx->buf_len = 0u;
}

static void sha256_update(Sha256Ctx *ctx, const uint8_t *data, size_t len) {
  for (size_t i = 0; i < len; ++i) {
    ctx->buf[ctx->buf_len++] = data[i];
    if (ctx->buf_len == 64u) {
      sha256_transform(ctx, ctx->buf);
      ctx->bit_len += 512u;
      ctx->buf_len = 0u;
    }
  }
}

static void sha256_final(Sha256Ctx *ctx, uint8_t out[32]) {
  uint64_t total_bits = ctx->bit_len + (uint64_t)ctx->buf_len * 8u;
  ctx->buf[ctx->buf_len++] = 0x80u;
  if (ctx->buf_len > 56u) {
    while (ctx->buf_len < 64u) ctx->buf[ctx->buf_len++] = 0u;
    sha256_transform(ctx, ctx->buf);
    ctx->buf_len = 0u;
  }
  while (ctx->buf_len < 56u) ctx->buf[ctx->buf_len++] = 0u;
  for (int i = 7; i >= 0; --i) {
    ctx->buf[56u + (uint32_t)(7 - i)] = (uint8_t)((total_bits >> (i * 8)) & 0xFFu);
  }
  sha256_transform(ctx, ctx->buf);
  for (uint32_t i = 0; i < 8u; ++i) {
    out[i * 4u + 0u] = (uint8_t)((ctx->state[i] >> 24) & 0xFFu);
    out[i * 4u + 1u] = (uint8_t)((ctx->state[i] >> 16) & 0xFFu);
    out[i * 4u + 2u] = (uint8_t)((ctx->state[i] >> 8) & 0xFFu);
    out[i * 4u + 3u] = (uint8_t)(ctx->state[i] & 0xFFu);
  }
}

static void bytes_to_hex(const uint8_t *src, size_t len, char *dst) {
  static const char HEX[16] = "0123456789abcdef";
  for (size_t i = 0; i < len; ++i) {
    dst[i * 2u] = HEX[(src[i] >> 4) & 0xFu];
    dst[i * 2u + 1u] = HEX[src[i] & 0xFu];
  }
  dst[len * 2u] = '\0';
}

static uint32_t crc32_bytes(const uint8_t *buf, size_t len) {
  uint32_t crc = 0xFFFFFFFFu;
  for (size_t i = 0; i < len; ++i) {
    crc ^= (uint32_t)buf[i];
    for (int b = 0; b < 8; ++b) {
      uint32_t lsb = crc & 1u;
      crc >>= 1;
      if (lsb) crc ^= 0xEDB88320u;
    }
  }
  return crc ^ 0xFFFFFFFFu;
}

static uint32_t fnv1a_bytes(const uint8_t *buf, size_t len) {
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < len; ++i) {
    h = (h ^ (uint32_t)buf[i]) * 16777619u;
  }
  return h;
}

static void write_u16_le(uint8_t *p, uint16_t v) {
  p[0] = (uint8_t)(v & 0xFFu);
  p[1] = (uint8_t)((v >> 8) & 0xFFu);
}

static void write_u32_le(uint8_t *p, uint32_t v) {
  p[0] = (uint8_t)(v & 0xFFu);
  p[1] = (uint8_t)((v >> 8) & 0xFFu);
  p[2] = (uint8_t)((v >> 16) & 0xFFu);
  p[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static void write_f32_le(uint8_t *p, float f) {
  uint32_t bits = 0u;
  memcpy(&bits, &f, sizeof(bits));
  write_u32_le(p, bits);
}

/* ========================================================================= */
/* Deterministic Initial Seeding (matches src/main.ts bit-for-bit)           */
/* ========================================================================= */
static float seed_pos_x(uint32_t i) {
  uint32_t h = ((i * 2654435761u) ^ 0x9E3779B9u) & 0xFFFFu;
  return (float)h * 0.00390625f;
}

static float seed_pos_y(uint32_t i) {
  uint32_t h = (((i + 1u) * 2246822519u) ^ 0x85EBCA6Bu) & 0xFFFFu;
  return (float)h * 0.00390625f;
}

static float seed_vel_x(uint32_t i) {
  int32_t s = (int32_t)(((i * 1103515245u + 12345u) >> 16) & 63u) - 32;
  return (float)s * 0.25f;
}

static float seed_vel_y(uint32_t i) {
  int32_t s = (int32_t)(((i * 214013u + 2531011u) >> 16) & 63u) - 32;
  return (float)s * 0.25f;
}

static uint32_t pos_to_bucket(float px, float py) {
  if (px < 0.0f) px = 0.0f;
  if (px > 255.99609375f) px = 255.99609375f;
  if (py < 0.0f) py = 0.0f;
  if (py > 255.99609375f) py = 255.99609375f;
  uint32_t cx = (uint32_t)(px * 0.0625f);
  uint32_t cy = (uint32_t)(py * 0.0625f);
  if (cx >= SWARM_GRID_DIM) cx = SWARM_GRID_DIM - 1u;
  if (cy >= SWARM_GRID_DIM) cy = SWARM_GRID_DIM - 1u;
  return cy * SWARM_GRID_DIM + cx;
}

/* ========================================================================= */
/* Parallel Worker Contexts                                                  */
/* ========================================================================= */
typedef struct HistWorkerArg {
  const float *pos_x;
  const float *pos_y;
  uint32_t *buckets;
  uint32_t start;
  uint32_t end;
  uint32_t local_bins[SWARM_GRID_BUCKETS];
} HistWorkerArg;

typedef struct StepWorkerArg {
  float *pos_x;
  float *pos_y;
  float *vel_x;
  float *vel_y;
  const uint32_t *buckets;
  const uint32_t *global_bins;
  const TsfgResourceHandle *pool_handles;
  uint32_t pool_count;
  TsfgEcsCmdQueueHandle cmd_queue;
  uint32_t comp_pos;
  uint32_t comp_vel;
  uint32_t comp_proj;
  uint32_t comp_state;
  uint32_t worker_idx;
  uint32_t thread_count;
  uint32_t start;
  uint32_t end;
  uint32_t frame_idx;
  SwarmSimParams params;
  uint32_t spawned_cmds;
  uint32_t despawned_cmds;
} StepWorkerArg;

static void hist_worker_exec(HistWorkerArg *a) {
  memset(a->local_bins, 0, sizeof(a->local_bins));
  for (uint32_t i = a->start; i < a->end; ++i) {
    uint32_t b = pos_to_bucket(a->pos_x[i], a->pos_y[i]);
    a->buckets[i] = b;
    a->local_bins[b] += 1u;
  }
}

static void step_worker_exec(StepWorkerArg *a) {
  const float sep_w = a->params.sep_w;
  const float align_w = a->params.align_w;
  const float coh_w = a->params.coh_w;
  const float grav_w = a->params.grav_w;
  const float max_speed = a->params.max_speed;
  const float neg_max = -max_speed;
  const float dt = a->params.dt;
  uint32_t spawned = 0u;
  uint32_t despawned = 0u;

  for (uint32_t i = a->start; i < a->end; ++i) {
    float px = a->pos_x[i];
    float py = a->pos_y[i];
    float vx = a->vel_x[i];
    float vy = a->vel_y[i];

    uint32_t bucket = a->buckets[i];
    float density = (float)a->global_bins[bucket];
    uint32_t cx = bucket & 15u;
    uint32_t cy = (bucket >> 4) & 15u;
    float cell_cx = (float)cx * 16.0f + 8.0f;
    float cell_cy = (float)cy * 16.0f + 8.0f;

    float repel_scale = (density > 1.0f) ? (sep_w * 0.0078125f * (density - 1.0f)) : 0.0f;
    float sep_x = (px - cell_cx) * repel_scale;
    float sep_y = (py - cell_cy) * repel_scale;

    float to_cx = SWARM_WORLD_HALF - px;
    float to_cy = SWARM_WORLD_HALF - py;
    float coh_x = to_cx * (coh_w * 0.015625f);
    float coh_y = to_cy * (coh_w * 0.015625f);
    float grav_x = to_cx * (grav_w * 0.00390625f);
    float grav_y = to_cy * (grav_w * 0.00390625f);

    float flow_x = (-to_cy) * 0.0625f;
    float flow_y = to_cx * 0.0625f;
    float align_x = (flow_x - vx) * (align_w * 0.125f);
    float align_y = (flow_y - vy) * (align_w * 0.125f);

    float ax = (sep_x + align_x) + (coh_x + grav_x);
    float ay = (sep_y + align_y) + (coh_y + grav_y);

    vx = vx + ax * dt;
    vy = vy + ay * dt;
    if (vx < neg_max) vx = neg_max;
    if (vx > max_speed) vx = max_speed;
    if (vy < neg_max) vy = neg_max;
    if (vy > max_speed) vy = max_speed;

    px = px + vx * dt;
    py = py + vy * dt;

    if (px < 0.0f) {
      px = -px;
      vx = -vx;
    } else if (px >= SWARM_WORLD_SIZE) {
      px = 512.0f - px;
      vx = -vx;
    }
    if (py < 0.0f) {
      py = -py;
      vy = -vy;
    } else if (py >= SWARM_WORLD_SIZE) {
      py = 512.0f - py;
      vy = -vy;
    }

    a->pos_x[i] = px;
    a->pos_y[i] = py;
    a->vel_x[i] = vx;
    a->vel_y[i] = vy;

    /* Deterministic per-frame projectile spawn & transient despawn via lock-free CommandBuffer */
    if (((i + a->frame_idx * 17u) & 4095u) == 0u) {
      uint64_t chunk_id = (uint64_t)(i / SWARM_CHUNK_CAP);
      uint32_t row_idx = i % SWARM_CHUNK_CAP;
      SwarmPos p_pay = { px, py };
      SwarmVel v_pay = { vx * 1.5f, vy * 1.5f };
      SwarmProjectileTag t_pay = { 4u, bucket };
      uint32_t cids[3] = { a->comp_pos, a->comp_vel, a->comp_proj };
      const uint8_t *ptrs[3] = {
        (const uint8_t *)&p_pay,
        (const uint8_t *)&v_pay,
        (const uint8_t *)&t_pay
      };
      size_t lens[3] = { sizeof(p_pay), sizeof(v_pay), sizeof(t_pay) };
      TsfgResourceHandle provisional = { 0u, 0u };
      if (tsfg_ecs_cmd_spawn(a->cmd_queue, a->worker_idx, 0u, chunk_id, row_idx, 0u,
                             cids, ptrs, lens, 3u, &provisional) == 0) {
        spawned += 1u;
        SwarmAgentState st_pay = { 25.0f, 0u, 1u, 1u, 0u };
        tsfg_ecs_cmd_add_component(a->cmd_queue, a->worker_idx, 0u, chunk_id, row_idx, 1u,
                                   provisional, a->comp_state, (const uint8_t *)&st_pay, sizeof(st_pay));
        if ((a->frame_idx & 1u) == 1u) {
          if (tsfg_ecs_cmd_despawn(a->cmd_queue, a->worker_idx, 0u, chunk_id, row_idx, 2u, provisional) == 0) {
            despawned += 1u;
          }
        }
      }
    }
  }

  /* Deterministic despawn of one pre-seeded pool projectile per frame across worker partition */
  if (a->pool_count > 0u && a->frame_idx < a->pool_count) {
    uint32_t target = a->frame_idx;
    if ((target % a->thread_count) == a->worker_idx) {
      uint64_t chunk_id = (uint64_t)(target / SWARM_CHUNK_CAP);
      uint32_t row_idx = target % SWARM_CHUNK_CAP;
      if (tsfg_ecs_cmd_despawn(a->cmd_queue, a->worker_idx, 1u, chunk_id, row_idx, 0u,
                               a->pool_handles[target]) == 0) {
        despawned += 1u;
      }
    }
  }

  a->spawned_cmds = spawned;
  a->despawned_cmds = despawned;
}

#ifdef _WIN32
static DWORD WINAPI hist_thread_trampoline(LPVOID p) { hist_worker_exec((HistWorkerArg *)p); return 0; }
static DWORD WINAPI step_thread_trampoline(LPVOID p) { step_worker_exec((StepWorkerArg *)p); return 0; }
#else
static void *hist_thread_trampoline(void *p) { hist_worker_exec((HistWorkerArg *)p); return NULL; }
static void *step_thread_trampoline(void *p) { step_worker_exec((StepWorkerArg *)p); return NULL; }
#endif

static void run_hist_parallel(HistWorkerArg *args, uint32_t threads) {
  if (threads <= 1u) {
    hist_worker_exec(&args[0]);
    return;
  }
#ifdef _WIN32
  HANDLE hs[SWARM_MAX_THREADS];
  for (uint32_t t = 1u; t < threads; ++t) {
    hs[t] = CreateThread(NULL, 0, hist_thread_trampoline, &args[t], 0, NULL);
  }
  hist_worker_exec(&args[0]);
  WaitForMultipleObjects(threads - 1u, &hs[1], TRUE, INFINITE);
  for (uint32_t t = 1u; t < threads; ++t) CloseHandle(hs[t]);
#else
  pthread_t hs[SWARM_MAX_THREADS];
  for (uint32_t t = 1u; t < threads; ++t) {
    pthread_create(&hs[t], NULL, hist_thread_trampoline, &args[t]);
  }
  hist_worker_exec(&args[0]);
  for (uint32_t t = 1u; t < threads; ++t) pthread_join(hs[t], NULL);
#endif
}

static void run_step_parallel(StepWorkerArg *args, uint32_t threads) {
  if (threads <= 1u) {
    step_worker_exec(&args[0]);
    return;
  }
#ifdef _WIN32
  HANDLE hs[SWARM_MAX_THREADS];
  for (uint32_t t = 1u; t < threads; ++t) {
    hs[t] = CreateThread(NULL, 0, step_thread_trampoline, &args[t], 0, NULL);
  }
  step_worker_exec(&args[0]);
  WaitForMultipleObjects(threads - 1u, &hs[1], TRUE, INFINITE);
  for (uint32_t t = 1u; t < threads; ++t) CloseHandle(hs[t]);
#else
  pthread_t hs[SWARM_MAX_THREADS];
  for (uint32_t t = 1u; t < threads; ++t) {
    pthread_create(&hs[t], NULL, step_thread_trampoline, &args[t]);
  }
  step_worker_exec(&args[0]);
  for (uint32_t t = 1u; t < threads; ++t) pthread_join(hs[t], NULL);
#endif
}

/* ========================================================================= */
/* Optional Vulkan / Lavapipe GPU Compute Verification Hook (`--gpu`)        */
/* ========================================================================= */
static void write_json_escaped(FILE *fp, const char *s) {
  fputc('"', fp);
  for (const char *p = s; *p; ++p) {
    if (*p == '\\' || *p == '"') fputc('\\', fp);
    fputc(*p, fp);
  }
  fputc('"', fp);
}

static int write_raw_file(const char *path, const void *data, size_t bytes) {
  FILE *fp = fopen(path, "wb");
  if (!fp) return -1;
  size_t nw = fwrite(data, 1, bytes, fp);
  fclose(fp);
  return (nw == bytes) ? 0 : -1;
}

static int read_raw_file(const char *path, void *dst, size_t bytes) {
  FILE *fp = fopen(path, "rb");
  if (!fp) return -1;
  size_t nr = fread(dst, 1, bytes, fp);
  fclose(fp);
  return (nr == bytes) ? 0 : -1;
}

typedef struct GpuVerifyResult {
  int attempted;
  int verified;
  int hist_exact;
  double max_abs_err;
} GpuVerifyResult;

static int run_gpu_vulkan_verify(
  const char *gpu_cli,
  const char *spirv_hist,
  const char *spirv_step,
  const char *vk_loader,
  const char *vk_icd,
  const char *tmp_dir,
  uint32_t entities,
  const float *init_px,
  const float *init_py,
  const float *init_vx,
  const float *init_vy,
  const uint32_t *cpu_bins,
  const float *cpu_px1,
  const float *cpu_py1,
  const float *cpu_vx1,
  const float *cpu_vy1,
  SwarmSimParams params,
  GpuVerifyResult *out
) {
  out->attempted = 1;
  out->verified = 0;
  out->hist_exact = 0;
  out->max_abs_err = 999.0;

  if ((entities % 256u) != 0u || entities == 0u) return -1;
  char px_in[512], py_in[512], vx_in[512], vy_in[512];
  char px_out[512], py_out[512], vx_out[512], vy_out[512];
  char bkt_out[512], bins_out[512], spec_path[512];
  snprintf(px_in, sizeof(px_in), "%s/px_in.bin", tmp_dir);
  snprintf(py_in, sizeof(py_in), "%s/py_in.bin", tmp_dir);
  snprintf(vx_in, sizeof(vx_in), "%s/vx_in.bin", tmp_dir);
  snprintf(vy_in, sizeof(vy_in), "%s/vy_in.bin", tmp_dir);
  snprintf(px_out, sizeof(px_out), "%s/px_out.bin", tmp_dir);
  snprintf(py_out, sizeof(py_out), "%s/py_out.bin", tmp_dir);
  snprintf(vx_out, sizeof(vx_out), "%s/vx_out.bin", tmp_dir);
  snprintf(vy_out, sizeof(vy_out), "%s/vy_out.bin", tmp_dir);
  snprintf(bkt_out, sizeof(bkt_out), "%s/bkt_out.bin", tmp_dir);
  snprintf(bins_out, sizeof(bins_out), "%s/bins_out.bin", tmp_dir);
  snprintf(spec_path, sizeof(spec_path), "%s/swarm_gpu_spec.json", tmp_dir);

  size_t fbytes = (size_t)entities * sizeof(float);
  size_t ubytes = (size_t)entities * sizeof(uint32_t);
  uint32_t zero_bins[SWARM_GRID_BUCKETS];
  memset(zero_bins, 0, sizeof(zero_bins));
  char bins_in[512];
  snprintf(bins_in, sizeof(bins_in), "%s/bins_in.bin", tmp_dir);

  if (write_raw_file(px_in, init_px, fbytes) != 0 ||
      write_raw_file(py_in, init_py, fbytes) != 0 ||
      write_raw_file(vx_in, init_vx, fbytes) != 0 ||
      write_raw_file(vy_in, init_vy, fbytes) != 0 ||
      write_raw_file(bins_in, zero_bins, sizeof(zero_bins)) != 0) {
    return -2;
  }

  FILE *sf = fopen(spec_path, "wb");
  if (!sf) return -3;
  uint32_t groups = entities / 256u;
  fprintf(sf, "{\n  \"loaderPath\": "); write_json_escaped(sf, vk_loader);
  fprintf(sf, ",\n  \"icdPath\": "); write_json_escaped(sf, vk_icd);
  fprintf(sf, ",\n  \"memoryBudgetBytes\": %u,\n  \"buffers\": [\n", (unsigned)(fbytes * 8u + 4u * 1024u * 1024u));
  fprintf(sf, "    {\"name\":\"posX\",\"kind\":\"storage\",\"inputPath\":"); write_json_escaped(sf, px_in);
  fprintf(sf, ",\"byteSize\":%u,\"outputPath\":", (unsigned)fbytes); write_json_escaped(sf, px_out); fprintf(sf, "},\n");
  fprintf(sf, "    {\"name\":\"posY\",\"kind\":\"storage\",\"inputPath\":"); write_json_escaped(sf, py_in);
  fprintf(sf, ",\"byteSize\":%u,\"outputPath\":", (unsigned)fbytes); write_json_escaped(sf, py_out); fprintf(sf, "},\n");
  fprintf(sf, "    {\"name\":\"velX\",\"kind\":\"storage\",\"inputPath\":"); write_json_escaped(sf, vx_in);
  fprintf(sf, ",\"byteSize\":%u,\"outputPath\":", (unsigned)fbytes); write_json_escaped(sf, vx_out); fprintf(sf, "},\n");
  fprintf(sf, "    {\"name\":\"velY\",\"kind\":\"storage\",\"inputPath\":"); write_json_escaped(sf, vy_in);
  fprintf(sf, ",\"byteSize\":%u,\"outputPath\":", (unsigned)fbytes); write_json_escaped(sf, vy_out); fprintf(sf, "},\n");
  fprintf(sf, "    {\"name\":\"buckets\",\"kind\":\"storage\",\"byteSize\":%u,\"outputPath\":", (unsigned)ubytes);
  write_json_escaped(sf, bkt_out); fprintf(sf, "},\n");
  fprintf(sf, "    {\"name\":\"bins\",\"kind\":\"storage\",\"inputPath\":"); write_json_escaped(sf, bins_in);
  fprintf(sf, ",\"byteSize\":%u,\"outputPath\":", (unsigned)sizeof(zero_bins)); write_json_escaped(sf, bins_out); fprintf(sf, "},\n");
  fprintf(sf, "    {\"name\":\"params\",\"kind\":\"storage\",\"f32Data\":[%.9g,%.9g,%.9g,%.9g,%.9g,%.9g,0,0]}\n",
          params.sep_w, params.align_w, params.coh_w, params.grav_w, params.max_speed, params.dt);
  fprintf(sf, "  ],\n  \"passes\": [\n");
  fprintf(sf, "    {\"spirvPath\":"); write_json_escaped(sf, spirv_hist);
  fprintf(sf, ",\"groups\":[%u,1,1],\"bindings\":[\n", groups);
  fprintf(sf, "      {\"binding\":0,\"addressSpace\":\"storage_readonly\",\"buffer\":\"posX\"},\n");
  fprintf(sf, "      {\"binding\":1,\"addressSpace\":\"storage_readonly\",\"buffer\":\"posY\"},\n");
  fprintf(sf, "      {\"binding\":2,\"addressSpace\":\"storage_readwrite\",\"buffer\":\"buckets\"},\n");
  fprintf(sf, "      {\"binding\":3,\"addressSpace\":\"storage_readwrite\",\"buffer\":\"bins\"}\n    ]},\n");
  fprintf(sf, "    {\"spirvPath\":"); write_json_escaped(sf, spirv_step);
  fprintf(sf, ",\"groups\":[%u,1,1],\"bindings\":[\n", groups);
  fprintf(sf, "      {\"binding\":0,\"addressSpace\":\"storage_readwrite\",\"buffer\":\"posX\"},\n");
  fprintf(sf, "      {\"binding\":1,\"addressSpace\":\"storage_readwrite\",\"buffer\":\"posY\"},\n");
  fprintf(sf, "      {\"binding\":2,\"addressSpace\":\"storage_readwrite\",\"buffer\":\"velX\"},\n");
  fprintf(sf, "      {\"binding\":3,\"addressSpace\":\"storage_readwrite\",\"buffer\":\"velY\"},\n");
  fprintf(sf, "      {\"binding\":4,\"addressSpace\":\"storage_readonly\",\"buffer\":\"buckets\"},\n");
  fprintf(sf, "      {\"binding\":5,\"addressSpace\":\"storage_readonly\",\"buffer\":\"bins\"},\n");
  fprintf(sf, "      {\"binding\":6,\"addressSpace\":\"storage_readonly\",\"buffer\":\"params\"}\n    ]}\n  ]\n}\n");
  fclose(sf);

  int rc = -1;
#ifdef _WIN32
  SetEnvironmentVariableA("VK_ICD_FILENAMES", vk_icd);
  char cmdline[1536];
  snprintf(cmdline, sizeof(cmdline), "\"%s\" --multi-pass-spec \"%s\"", gpu_cli, spec_path);
  STARTUPINFOA si;
  PROCESS_INFORMATION pi;
  memset(&si, 0, sizeof(si));
  memset(&pi, 0, sizeof(pi));
  si.cb = sizeof(si);
  SECURITY_ATTRIBUTES sa;
  sa.nLength = sizeof(sa);
  sa.lpSecurityDescriptor = NULL;
  sa.bInheritHandle = TRUE;
  HANDLE nul = CreateFileA("NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, NULL);
  if (nul != INVALID_HANDLE_VALUE) {
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdOutput = nul;
    si.hStdError = nul;
    si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
  }
  if (CreateProcessA(NULL, cmdline, NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi)) {
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD exit_code = 1;
    GetExitCodeProcess(pi.hProcess, &exit_code);
    rc = (int)exit_code;
    CloseHandle(pi.hProcess);
    CloseHandle(pi.hThread);
  }
  if (nul != INVALID_HANDLE_VALUE) CloseHandle(nul);
#else
  char cmdline[1536];
  snprintf(cmdline, sizeof(cmdline), "VK_ICD_FILENAMES=\"%s\" \"%s\" --multi-pass-spec \"%s\" >/dev/null 2>&1", vk_icd, gpu_cli, spec_path);
  rc = system(cmdline);
#endif
  if (rc != 0) return -4;

  uint32_t gpu_bins[SWARM_GRID_BUCKETS];
  float *gpu_px = (float *)malloc(fbytes);
  float *gpu_py = (float *)malloc(fbytes);
  float *gpu_vx = (float *)malloc(fbytes);
  float *gpu_vy = (float *)malloc(fbytes);
  if (!gpu_px || !gpu_py || !gpu_vx || !gpu_vy) {
    free(gpu_px); free(gpu_py); free(gpu_vx); free(gpu_vy);
    return -5;
  }

  int read_ok =
    read_raw_file(bins_out, gpu_bins, sizeof(gpu_bins)) == 0 &&
    read_raw_file(px_out, gpu_px, fbytes) == 0 &&
    read_raw_file(py_out, gpu_py, fbytes) == 0 &&
    read_raw_file(vx_out, gpu_vx, fbytes) == 0 &&
    read_raw_file(vy_out, gpu_vy, fbytes) == 0;
  if (!read_ok) {
    free(gpu_px); free(gpu_py); free(gpu_vx); free(gpu_vy);
    return -6;
  }

  int exact = 1;
  for (uint32_t b = 0; b < SWARM_GRID_BUCKETS; ++b) {
    if (gpu_bins[b] != cpu_bins[b]) { exact = 0; break; }
  }
  double max_err = 0.0;
  for (uint32_t i = 0; i < entities; ++i) {
    double e0 = fabs((double)gpu_px[i] - (double)cpu_px1[i]);
    double e1 = fabs((double)gpu_py[i] - (double)cpu_py1[i]);
    double e2 = fabs((double)gpu_vx[i] - (double)cpu_vx1[i]);
    double e3 = fabs((double)gpu_vy[i] - (double)cpu_vy1[i]);
    if (e0 > max_err) max_err = e0;
    if (e1 > max_err) max_err = e1;
    if (e2 > max_err) max_err = e2;
    if (e3 > max_err) max_err = e3;
  }

  free(gpu_px); free(gpu_py); free(gpu_vx); free(gpu_vy);
  out->hist_exact = exact;
  out->max_abs_err = max_err;
  out->verified = (exact && max_err <= 1e-4) ? 1 : 0;
  return out->verified ? 0 : -7;
}

/* ========================================================================= */
/* Main Host Driver                                                          */
/* ========================================================================= */
int main(int argc, char **argv) {
  uint32_t entities = 100000u;
  uint32_t frames = 60u;
  uint32_t threads = 4u;
  int verify_determinism = 0;
  int gpu_mode = 0;
  const char *gpu_cli = NULL;
  const char *spirv_hist = NULL;
  const char *spirv_step = NULL;
  const char *vk_loader = NULL;
  const char *vk_icd = NULL;
  const char *gpu_tmp = NULL;

  for (int i = 1; i < argc; ++i) {
    if (strcmp(argv[i], "--entities") == 0 && i + 1 < argc) {
      entities = (uint32_t)strtoul(argv[++i], NULL, 10);
    } else if (strcmp(argv[i], "--frames") == 0 && i + 1 < argc) {
      frames = (uint32_t)strtoul(argv[++i], NULL, 10);
    } else if (strcmp(argv[i], "--threads") == 0 && i + 1 < argc) {
      threads = (uint32_t)strtoul(argv[++i], NULL, 10);
    } else if (strcmp(argv[i], "--verify-determinism") == 0) {
      verify_determinism = 1;
    } else if (strcmp(argv[i], "--gpu") == 0) {
      gpu_mode = 1;
    } else if (strcmp(argv[i], "--gpu-cli") == 0 && i + 1 < argc) {
      gpu_cli = argv[++i];
    } else if (strcmp(argv[i], "--spirv-hist") == 0 && i + 1 < argc) {
      spirv_hist = argv[++i];
    } else if (strcmp(argv[i], "--spirv-step") == 0 && i + 1 < argc) {
      spirv_step = argv[++i];
    } else if (strcmp(argv[i], "--vk-loader") == 0 && i + 1 < argc) {
      vk_loader = argv[++i];
    } else if (strcmp(argv[i], "--vk-icd") == 0 && i + 1 < argc) {
      vk_icd = argv[++i];
    } else if (strcmp(argv[i], "--gpu-tmp") == 0 && i + 1 < argc) {
      gpu_tmp = argv[++i];
    } else if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
      printf("flagship-swarm-sim host usage:\n"
             "  --entities <N> --frames <F> --threads <T> [--verify-determinism] [--gpu ...]\n");
      return 0;
    }
  }
  if (entities == 0u) entities = 1u;
  if (frames == 0u) frames = 1u;
  if (threads == 0u) threads = 1u;
  if (threads > SWARM_MAX_THREADS) threads = SWARM_MAX_THREADS;

  uint32_t abi_ver = tsfg_runtime_abi_version();
  TsfgEngineHandle eng = tsfg_engine_create(64u * 1024u * 1024u, 8u * 1024u * 1024u, threads);
  if (!eng) {
    fprintf(stderr, "flagship-host: tsfg_engine_create failed\n");
    return 1;
  }

  /* Register ECS components matching `src/components.ts` */
  int32_t c_pos = tsfg_ecs_register_component(eng, "Position", sizeof(SwarmPos), 4u);
  int32_t c_vel = tsfg_ecs_register_component(eng, "Velocity", sizeof(SwarmVel), 4u);
  int32_t c_cell = tsfg_ecs_register_component(eng, "SpatialCell", sizeof(SwarmCell), 4u);
  int32_t c_state = tsfg_ecs_register_component(eng, "AgentState", sizeof(SwarmAgentState), 4u);
  int32_t c_proj = tsfg_ecs_register_component(eng, "ProjectileTag", sizeof(SwarmProjectileTag), 4u);
  int32_t c_sleep = tsfg_ecs_register_component(eng, "SleepingTag", 1u, 1u);
  int32_t c_params = tsfg_ecs_register_component(eng, "SimParams", sizeof(SwarmSimParams), 4u);
  if (c_pos < 0 || c_vel < 0 || c_cell < 0 || c_state < 0 || c_proj < 0 || c_sleep < 0 || c_params < 0) {
    fprintf(stderr, "flagship-host: tsfg_ecs_register_component failed\n");
    tsfg_engine_destroy(eng);
    return 2;
  }

  float *pos_x = (float *)malloc((size_t)entities * sizeof(float));
  float *pos_y = (float *)malloc((size_t)entities * sizeof(float));
  float *vel_x = (float *)malloc((size_t)entities * sizeof(float));
  float *vel_y = (float *)malloc((size_t)entities * sizeof(float));
  uint32_t *buckets = (uint32_t *)malloc((size_t)entities * sizeof(uint32_t));
  TsfgResourceHandle *agent_handles = (TsfgResourceHandle *)malloc((size_t)entities * sizeof(TsfgResourceHandle));

  uint32_t pool_count = (frames < 128u) ? frames : 128u;
  TsfgResourceHandle *pool_handles = (TsfgResourceHandle *)malloc((size_t)pool_count * sizeof(TsfgResourceHandle));

  float *init_px = NULL, *init_py = NULL, *init_vx = NULL, *init_vy = NULL;
  float *cpu_px1 = NULL, *cpu_py1 = NULL, *cpu_vx1 = NULL, *cpu_vy1 = NULL;
  uint32_t cpu_bins0[SWARM_GRID_BUCKETS];
  memset(cpu_bins0, 0, sizeof(cpu_bins0));

  if (!pos_x || !pos_y || !vel_x || !vel_y || !buckets || !agent_handles || !pool_handles) {
    fprintf(stderr, "flagship-host: out of host memory\n");
    tsfg_engine_destroy(eng);
    return 3;
  }

  /* Spawn all swarm entities into DynamicEcsWorld + initialize contiguous SoA buffers */
  uint64_t agent_mask = (1ULL << (uint32_t)c_pos) | (1ULL << (uint32_t)c_vel) |
                        (1ULL << (uint32_t)c_cell) | (1ULL << (uint32_t)c_state);
  uint64_t proj_mask = (1ULL << (uint32_t)c_pos) | (1ULL << (uint32_t)c_vel) |
                       (1ULL << (uint32_t)c_proj);

  for (uint32_t i = 0; i < entities; ++i) {
    pos_x[i] = seed_pos_x(i);
    pos_y[i] = seed_pos_y(i);
    vel_x[i] = seed_vel_x(i);
    vel_y[i] = seed_vel_y(i);
    buckets[i] = 0u;
    if (tsfg_ecs_spawn(eng, agent_mask, &agent_handles[i]) != 0) {
      fprintf(stderr, "flagship-host: tsfg_ecs_spawn failed at %u\n", i);
      tsfg_engine_destroy(eng);
      return 4;
    }
  }
  for (uint32_t p = 0; p < pool_count; ++p) {
    if (tsfg_ecs_spawn(eng, proj_mask, &pool_handles[p]) != 0) {
      fprintf(stderr, "flagship-host: projectile pool spawn failed at %u\n", p);
      tsfg_engine_destroy(eng);
      return 4;
    }
    SwarmProjectileTag tag = { p + 1u, p & 255u };
    tsfg_ecs_set_component_bytes(eng, pool_handles[p], (uint32_t)c_proj, (const uint8_t *)&tag, sizeof(tag));
  }

  int want_gpu_vulkan = gpu_mode && gpu_cli && spirv_hist && spirv_step && vk_loader && vk_icd && gpu_tmp;
  if (want_gpu_vulkan) {
    size_t fb = (size_t)entities * sizeof(float);
    init_px = (float *)malloc(fb); init_py = (float *)malloc(fb);
    init_vx = (float *)malloc(fb); init_vy = (float *)malloc(fb);
    cpu_px1 = (float *)malloc(fb); cpu_py1 = (float *)malloc(fb);
    cpu_vx1 = (float *)malloc(fb); cpu_vy1 = (float *)malloc(fb);
    memcpy(init_px, pos_x, fb); memcpy(init_py, pos_y, fb);
    memcpy(init_vx, vel_x, fb); memcpy(init_vy, vel_y, fb);
  }

  TsfgEcsCmdQueueHandle cmd_queue = tsfg_ecs_cmd_queue_create(eng, threads);
  if (!cmd_queue) {
    fprintf(stderr, "flagship-host: tsfg_ecs_cmd_queue_create failed\n");
    tsfg_engine_destroy(eng);
    return 5;
  }

  SwarmSimParams sim_params = { 1.25f, 0.75f, 0.5f, 1.0f, 16.0f, SWARM_DT };
  HistWorkerArg hist_args[SWARM_MAX_THREADS];
  StepWorkerArg step_args[SWARM_MAX_THREADS];

  /* Partition work into deterministic contiguous chunk slices */
  uint32_t total_chunks = (entities + SWARM_CHUNK_CAP - 1u) / SWARM_CHUNK_CAP;
  uint32_t chunks_per_worker = (total_chunks + threads - 1u) / threads;

  Sha256Ctx sha_ctx;
  sha256_init(&sha_ctx);
  uint32_t last_crc32 = 0u;
  uint32_t last_fnv1a = 0u;
  uint64_t total_proj_spawned = 0u;
  uint64_t total_proj_despawned = 0u;
  uint32_t arena_leaked_frames = 0u;
  size_t max_arena_used_after_frame = 0u;

  /* Snapshot GenGc counter strictly before entering the 60-frame simulation hot loop */
  uint64_t gc_allocs_before = tsfg_rt_gc_alloc_count(eng);
  uint64_t t_start_ns = swarm_now_ns();

  for (uint32_t f = 0; f < frames; ++f) {
    (void)tsfg_ecs_advance_tick(eng);

    /* Epoch-guarded ValueArena per-frame scratch allocation (zero GenGc allocation!) */
    TsfgArenaMark frame_mark = tsfg_rt_arena_mark(eng);
    TsfgScratchSpan sp_counts = tsfg_rt_arena_alloc_span(eng, TSFG_TAG_U32, SWARM_GRID_BUCKETS, 1u);
    TsfgScratchSpan sp_prefix = tsfg_rt_arena_alloc_span(eng, TSFG_TAG_U32, SWARM_GRID_BUCKETS, 1u);
    if (sp_counts.len != SWARM_GRID_BUCKETS || sp_prefix.len != SWARM_GRID_BUCKETS) {
      fprintf(stderr, "flagship-host: ValueArena alloc failed on frame %u\n", f);
      tsfg_ecs_cmd_queue_destroy(eng, cmd_queue);
      tsfg_engine_destroy(eng);
      return 6;
    }

    /* Pass 1: Parallel spatial hash bucket counting */
    for (uint32_t t = 0; t < threads; ++t) {
      uint32_t c_lo = t * chunks_per_worker;
      uint32_t c_hi = c_lo + chunks_per_worker;
      uint32_t s = c_lo * SWARM_CHUNK_CAP;
      uint32_t e = c_hi * SWARM_CHUNK_CAP;
      if (s > entities) s = entities;
      if (e > entities) e = entities;
      hist_args[t].pos_x = pos_x;
      hist_args[t].pos_y = pos_y;
      hist_args[t].buckets = buckets;
      hist_args[t].start = s;
      hist_args[t].end = e;
    }
    run_hist_parallel(hist_args, threads);

    /* Deterministic merge + exclusive prefix sum stored in ValueArena ScratchSpan<u32> */
    uint32_t global_bins[SWARM_GRID_BUCKETS];
    uint32_t running = 0u;
    uint32_t grid_hash = 2166136261u;
    for (uint32_t b = 0; b < SWARM_GRID_BUCKETS; ++b) {
      uint32_t sum = 0u;
      for (uint32_t t = 0; t < threads; ++t) sum += hist_args[t].local_bins[b];
      global_bins[b] = sum;
      TsfgVal cv = { TSFG_TAG_U32, 0u, 0u, (uint64_t)sum };
      TsfgVal pv = { TSFG_TAG_U32, 0u, 0u, (uint64_t)running };
      tsfg_rt_arena_span_set(eng, sp_counts, b, cv);
      tsfg_rt_arena_span_set(eng, sp_prefix, b, pv);
      TsfgVal c_read = tsfg_rt_arena_span_get(eng, sp_counts, b);
      TsfgVal p_read = tsfg_rt_arena_span_get(eng, sp_prefix, b);
      grid_hash = (grid_hash ^ (uint32_t)c_read.payload) * 16777619u;
      grid_hash = (grid_hash ^ (uint32_t)p_read.payload) * 16777619u;
      running += sum;
    }
    if (f == 0u && want_gpu_vulkan) {
      memcpy(cpu_bins0, global_bins, sizeof(cpu_bins0));
    }

    /* Pass 2: Parallel boid steering + boundary bounce + lock-free CommandBuffer recording */
    for (uint32_t t = 0; t < threads; ++t) {
      step_args[t].pos_x = pos_x;
      step_args[t].pos_y = pos_y;
      step_args[t].vel_x = vel_x;
      step_args[t].vel_y = vel_y;
      step_args[t].buckets = buckets;
      step_args[t].global_bins = global_bins;
      step_args[t].pool_handles = pool_handles;
      step_args[t].pool_count = pool_count;
      step_args[t].cmd_queue = cmd_queue;
      step_args[t].comp_pos = (uint32_t)c_pos;
      step_args[t].comp_vel = (uint32_t)c_vel;
      step_args[t].comp_proj = (uint32_t)c_proj;
      step_args[t].comp_state = (uint32_t)c_state;
      step_args[t].worker_idx = t;
      step_args[t].thread_count = threads;
      step_args[t].start = hist_args[t].start;
      step_args[t].end = hist_args[t].end;
      step_args[t].frame_idx = f;
      step_args[t].params = sim_params;
      step_args[t].spawned_cmds = 0u;
      step_args[t].despawned_cmds = 0u;
    }
    run_step_parallel(step_args, threads);

    if (f == 0u && want_gpu_vulkan) {
      size_t fb = (size_t)entities * sizeof(float);
      memcpy(cpu_px1, pos_x, fb); memcpy(cpu_py1, pos_y, fb);
      memcpy(cpu_vx1, vel_x, fb); memcpy(cpu_vy1, vel_y, fb);
    }

    /* Wave barrier: deterministic sorted replay of all worker CommandBuffers */
    TsfgEcsCmdReplayStats rstats;
    memset(&rstats, 0, sizeof(rstats));
    if (tsfg_ecs_cmd_replay(eng, cmd_queue, &rstats) != 0) {
      fprintf(stderr, "flagship-host: tsfg_ecs_cmd_replay failed on frame %u\n", f);
      tsfg_ecs_cmd_queue_destroy(eng, cmd_queue);
      tsfg_engine_destroy(eng);
      return 7;
    }
    total_proj_spawned += rstats.spawned;
    total_proj_despawned += rstats.despawned;

    /* Pass 3: Compact 288-byte little-endian binary frame snapshot & streaming SHA-256 */
    float sum_x = 0.0f, sum_y = 0.0f;
    for (uint32_t i = 0; i < entities; ++i) {
      sum_x += pos_x[i];
      sum_y += pos_y[i];
    }
    float inv_n = 1.0f / (float)entities;
    uint8_t snap[SWARM_SNAP_BYTES];
    write_u32_le(&snap[0], SWARM_SNAP_MAGIC);
    write_u16_le(&snap[4], 1u);
    write_u16_le(&snap[6], 0u);
    write_u32_le(&snap[8], f);
    write_u32_le(&snap[12], entities);
    write_u32_le(&snap[16], (uint32_t)rstats.spawned);
    write_u32_le(&snap[20], grid_hash);
    write_f32_le(&snap[24], sum_x * inv_n);
    write_f32_le(&snap[28], sum_y * inv_n);

    uint32_t stride = (entities >= SWARM_SNAP_SAMPLES) ? (entities / SWARM_SNAP_SAMPLES) : 1u;
    for (uint32_t s = 0; s < SWARM_SNAP_SAMPLES; ++s) {
      uint32_t idx = (s * stride) % entities;
      uint32_t off = 32u + s * 16u;
      write_f32_le(&snap[off + 0u], pos_x[idx]);
      write_f32_le(&snap[off + 4u], pos_y[idx]);
      write_f32_le(&snap[off + 8u], vel_x[idx]);
      write_f32_le(&snap[off + 12u], vel_y[idx]);
    }
    last_crc32 = crc32_bytes(snap, sizeof(snap));
    last_fnv1a = fnv1a_bytes(snap, sizeof(snap));
    sha256_update(&sha_ctx, snap, sizeof(snap));

    /* Rewind ValueArena & strictly verify zero byte leak after every frame */
    tsfg_rt_arena_rewind(eng, frame_mark);
    size_t used_after = tsfg_rt_arena_used_bytes(eng);
    if (used_after != 0u) {
      arena_leaked_frames += 1u;
      if (used_after > max_arena_used_after_frame) max_arena_used_after_frame = used_after;
    }
  }

  uint64_t t_end_ns = swarm_now_ns();
  uint64_t gc_allocs_after = tsfg_rt_gc_alloc_count(eng);
  uint64_t gc_alloc_delta = gc_allocs_after - gc_allocs_before;
  size_t arena_used_final = tsfg_rt_arena_used_bytes(eng);
  size_t arena_peak = tsfg_rt_arena_peak_bytes(eng);

  /* Write final agent positions & velocities into DynamicEcsWorld for full-world SHA-256 digest */
  for (uint32_t i = 0; i < entities; ++i) {
    SwarmPos fp = { pos_x[i], pos_y[i] };
    SwarmVel fv = { vel_x[i], vel_y[i] };
    tsfg_ecs_set_component_bytes(eng, agent_handles[i], (uint32_t)c_pos, (const uint8_t *)&fp, sizeof(fp));
    tsfg_ecs_set_component_bytes(eng, agent_handles[i], (uint32_t)c_vel, (const uint8_t *)&fv, sizeof(fv));
  }

  uint8_t snap_sha[32];
  sha256_final(&sha_ctx, snap_sha);
  char snap_sha_hex[65];
  bytes_to_hex(snap_sha, 32u, snap_sha_hex);

  uint8_t world_sha[32];
  memset(world_sha, 0, sizeof(world_sha));
  (void)tsfg_ecs_world_digest(eng, world_sha);
  char world_sha_hex[65];
  bytes_to_hex(world_sha, 32u, world_sha_hex);

  GpuVerifyResult gpu_res = { 0, 0, 0, 0.0 };
  int gpu_rc = 0;
  if (want_gpu_vulkan) {
    gpu_rc = run_gpu_vulkan_verify(
      gpu_cli, spirv_hist, spirv_step, vk_loader, vk_icd, gpu_tmp,
      entities, init_px, init_py, init_vx, init_vy,
      cpu_bins0, cpu_px1, cpu_py1, cpu_vx1, cpu_vy1, sim_params, &gpu_res
    );
  }

  double elapsed_ms = (double)(t_end_ns - t_start_ns) / 1e6;
  double fps = (elapsed_ms > 0.0) ? ((double)frames * 1000.0 / elapsed_ms) : 0.0;
  size_t live_entities = tsfg_ecs_live_count(eng);

  tsfg_ecs_cmd_queue_destroy(eng, cmd_queue);
  tsfg_engine_destroy(eng);

  free(pos_x); free(pos_y); free(vel_x); free(vel_y);
  free(buckets); free(agent_handles); free(pool_handles);
  free(init_px); free(init_py); free(init_vx); free(init_vy);
  free(cpu_px1); free(cpu_py1); free(cpu_vx1); free(cpu_vy1);

  int ok = (gc_alloc_delta == 0u) && (arena_leaked_frames == 0u) && (arena_used_final == 0u) &&
           (!want_gpu_vulkan || (gpu_rc == 0 && gpu_res.verified));

  printf("{\"status\":\"%s\",\"abiVersion\":%u,\"entities\":%u,\"frames\":%u,\"threads\":%u,"
         "\"verifyDeterminism\":%s,\"elapsedMs\":%.3f,\"fps\":%.2f,"
         "\"gcAllocDelta\":%llu,\"arenaUsedBytes\":%llu,\"arenaPeakBytes\":%llu,"
         "\"arenaLeakedFrames\":%u,\"liveEntities\":%llu,"
         "\"projectilesSpawned\":%llu,\"projectilesDespawned\":%llu,"
         "\"snapshotCrc32\":%u,\"snapshotFnv1a\":%u,"
         "\"snapshotSha256\":\"%s\",\"worldDigestSha256\":\"%s\","
         "\"gpuMode\":%s,\"gpuVerified\":%s,\"gpuHistogramExact\":%s,\"gpuMaxAbsErr\":%.8f}\n",
         ok ? "ok" : "error",
         abi_ver, entities, frames, threads,
         verify_determinism ? "true" : "false",
         elapsed_ms, fps,
         (unsigned long long)gc_alloc_delta,
         (unsigned long long)arena_used_final,
         (unsigned long long)arena_peak,
         arena_leaked_frames,
         (unsigned long long)live_entities,
         (unsigned long long)total_proj_spawned,
         (unsigned long long)total_proj_despawned,
         last_crc32, last_fnv1a,
         snap_sha_hex, world_sha_hex,
         gpu_mode ? "true" : "false",
         gpu_res.verified ? "true" : "false",
         gpu_res.hist_exact ? "true" : "false",
         gpu_res.max_abs_err);
  return ok ? 0 : 8;
}
