// SPDX-License-Identifier: MIT
#pragma STDC FP_CONTRACT OFF
#include <cstdint>
#include <cstring>
#include <vector>
#include "../../shims/harness-cpp.hpp"

namespace {

constexpr uint32_t NUM_BOIDS = 10000u;
constexpr uint32_t GRID_BUCKETS = 256u;
constexpr float WORLD_SIZE = 256.0f;
constexpr float WORLD_HALF = 128.0f;
constexpr float WORLD_BOUNCE = 512.0f;
constexpr float INV_CELL = 0.0625f;
constexpr float DT = 0.015625f;
constexpr float MAX_SPEED = 16.0f;
constexpr float MIN_SPEED = -16.0f;
constexpr float COH_W = 0.0625f;
constexpr float ALI_W = 0.125f;
constexpr float SEP_W = 0.00390625f;
constexpr float GRAV_W = 0.0078125f;

static inline uint32_t f32_to_u32_bits(float v) {
  uint32_t bits = 0u;
  std::memcpy(&bits, &v, sizeof(bits));
  return bits;
}

static inline float clamp_f32(float v, float lo, float hi) {
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}

struct BoidsBuffers {
  std::vector<float> soa;
  std::vector<float> cell_sum;
  std::vector<int32_t> cell_cnt;

  BoidsBuffers()
      : soa(NUM_BOIDS * 4u, 0.0f),
        cell_sum(GRID_BUCKETS * 4u, 0.0f),
        cell_cnt(GRID_BUCKETS, 0) {}
};

BoidsBuffers g_bufs;

static void init_swarm(float* soa) {
  const uint32_t off_y = NUM_BOIDS;
  const uint32_t off_vx = NUM_BOIDS * 2u;
  const uint32_t off_vy = NUM_BOIDS * 3u;
  for (uint32_t i = 0; i < NUM_BOIDS; ++i) {
    const uint32_t idx1 = i + 1u;
    const uint32_t hx = ((idx1 * 1664525u) ^ 0x5A3C9617u) & 0xFFFFu;
    const uint32_t hy = ((idx1 * 214013u) ^ 0x3C6EF372u) & 0xFFFFu;
    const int32_t svx = static_cast<int32_t>(((idx1 * 1103515245u + 12345u) >> 16) & 63u) - 32;
    const int32_t svy = static_cast<int32_t>(((idx1 * 69069u + 1u) >> 16) & 63u) - 32;
    soa[i] = static_cast<float>(hx) * 0.00390625f;
    soa[off_y + i] = static_cast<float>(hy) * 0.00390625f;
    soa[off_vx + i] = static_cast<float>(svx) * 0.25f;
    soa[off_vy + i] = static_cast<float>(svy) * 0.25f;
  }
}

static void step_boids_tick(float* soa, float* cell_sum, int32_t* cell_cnt) {
  const uint32_t off_y = NUM_BOIDS;
  const uint32_t off_vx = NUM_BOIDS * 2u;
  const uint32_t off_vy = NUM_BOIDS * 3u;
  const uint32_t c_off_y = GRID_BUCKETS;
  const uint32_t c_off_vx = GRID_BUCKETS * 2u;
  const uint32_t c_off_vy = GRID_BUCKETS * 3u;

  for (uint32_t b = 0; b < GRID_BUCKETS; ++b) {
    cell_cnt[b] = 0;
    cell_sum[b] = 0.0f;
    cell_sum[c_off_y + b] = 0.0f;
    cell_sum[c_off_vx + b] = 0.0f;
    cell_sum[c_off_vy + b] = 0.0f;
  }

  for (uint32_t i = 0; i < NUM_BOIDS; ++i) {
    const float px = soa[i];
    const float py = soa[off_y + i];
    int32_t cx = static_cast<int32_t>(px * INV_CELL);
    int32_t cy = static_cast<int32_t>(py * INV_CELL);
    if (cx < 0) cx = 0;
    if (cx >= 16) cx = 15;
    if (cy < 0) cy = 0;
    if (cy >= 16) cy = 15;
    const uint32_t b = static_cast<uint32_t>((cy << 4) | cx);
    cell_cnt[b] += 1;
    cell_sum[b] = cell_sum[b] + px;
    cell_sum[c_off_y + b] = cell_sum[c_off_y + b] + py;
    cell_sum[c_off_vx + b] = cell_sum[c_off_vx + b] + soa[off_vx + i];
    cell_sum[c_off_vy + b] = cell_sum[c_off_vy + b] + soa[off_vy + i];
  }

  for (uint32_t b = 0; b < GRID_BUCKETS; ++b) {
    const int32_t cnt = cell_cnt[b];
    if (cnt > 0) {
      const float inv = 1.0f / static_cast<float>(cnt);
      cell_sum[b] = cell_sum[b] * inv;
      cell_sum[c_off_y + b] = cell_sum[c_off_y + b] * inv;
      cell_sum[c_off_vx + b] = cell_sum[c_off_vx + b] * inv;
      cell_sum[c_off_vy + b] = cell_sum[c_off_vy + b] * inv;
    }
  }

  for (uint32_t i = 0; i < NUM_BOIDS; ++i) {
    const float px0 = soa[i];
    const float py0 = soa[off_y + i];
    const float vx0 = soa[off_vx + i];
    const float vy0 = soa[off_vy + i];
    int32_t cx = static_cast<int32_t>(px0 * INV_CELL);
    int32_t cy = static_cast<int32_t>(py0 * INV_CELL);
    if (cx < 0) cx = 0;
    if (cx >= 16) cx = 15;
    if (cy < 0) cy = 0;
    if (cy >= 16) cy = 15;
    const uint32_t b = static_cast<uint32_t>((cy << 4) | cx);

    const float avg_x = cell_sum[b];
    const float avg_y = cell_sum[c_off_y + b];
    const float avg_vx = cell_sum[c_off_vx + b];
    const float avg_vy = cell_sum[c_off_vy + b];
    const int32_t cnt = cell_cnt[b];

    const float coh_x = (avg_x - px0) * COH_W;
    const float coh_y = (avg_y - py0) * COH_W;
    const float ali_x = (avg_vx - vx0) * ALI_W;
    const float ali_y = (avg_vy - vy0) * ALI_W;
    const float sep_s = cnt > 1 ? (static_cast<float>(cnt - 1) * SEP_W) : 0.0f;
    const float sep_x = (px0 - avg_x) * sep_s;
    const float sep_y = (py0 - avg_y) * sep_s;
    const float grav_x = (WORLD_HALF - px0) * GRAV_W;
    const float grav_y = (WORLD_HALF - py0) * GRAV_W;

    const float ax = (coh_x + ali_x) + (sep_x + grav_x);
    const float ay = (coh_y + ali_y) + (sep_y + grav_y);

    float vx = clamp_f32(vx0 + (ax * DT), MIN_SPEED, MAX_SPEED);
    float vy = clamp_f32(vy0 + (ay * DT), MIN_SPEED, MAX_SPEED);
    float px = px0 + (vx * DT);
    float py = py0 + (vy * DT);

    if (px < 0.0f) {
      px = -px;
      vx = -vx;
    } else if (px >= WORLD_SIZE) {
      px = WORLD_BOUNCE - px;
      vx = -vx;
    }
    if (py < 0.0f) {
      py = -py;
      vy = -vy;
    } else if (py >= WORLD_SIZE) {
      py = WORLD_BOUNCE - py;
      vy = -vy;
    }

    soa[i] = px;
    soa[off_y + i] = py;
    soa[off_vx + i] = vx;
    soa[off_vy + i] = vy;
  }
}

static int32_t hash_swarm(const float* soa, const int32_t* cell_cnt) {
  const uint32_t off_y = NUM_BOIDS;
  uint32_t h = 2166136261u;
  for (uint32_t b = 0; b < GRID_BUCKETS; ++b) {
    h = (h ^ static_cast<uint32_t>(cell_cnt[b])) * 16777619u;
  }
  for (uint32_t i = 0; i < NUM_BOIDS; ++i) {
    h = (h ^ f32_to_u32_bits(soa[i])) * 16777619u;
    h = (h ^ f32_to_u32_bits(soa[off_y + i])) * 16777619u;
  }
  return static_cast<int32_t>(h);
}

static int32_t bench_main(int32_t inner) {
  const int32_t ticks = inner > 0 ? inner : 1;
  init_swarm(g_bufs.soa.data());
  for (int32_t t = 0; t < ticks; ++t) {
    step_boids_tick(g_bufs.soa.data(), g_bufs.cell_sum.data(), g_bufs.cell_cnt.data());
  }
  return hash_swarm(g_bufs.soa.data(), g_bufs.cell_cnt.data());
}

}  // namespace

TSFG_BENCH_MAIN(bench_main)
