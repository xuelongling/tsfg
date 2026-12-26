// SPDX-License-Identifier: MIT
#pragma STDC FP_CONTRACT OFF
#include <cstdint>
#include <vector>
#include "../../shims/harness-cpp.hpp"

namespace {

constexpr uint32_t NUM_BOXES = 512u;
constexpr uint32_t NUM_RAYS = 128u;
constexpr float MAX_DIST = 256.0f;
constexpr float BIG_T = 1000000.0f;

struct Ray2D {
  float ox;
  float oy;
  float inv_dx;
  float inv_dy;
};

struct RayHit {
  int32_t box_idx;
  float t_near;
};

const float INV_DIRS[8] = {-2.0f, -1.0f, -0.5f, -0.25f, 0.25f, 0.5f, 1.0f, 2.0f};
std::vector<float> g_boxes(NUM_BOXES * 4u, 0.0f);

static void init_boxes(float* boxes, int32_t round_seed) {
  for (uint32_t i = 0; i < NUM_BOXES; ++i) {
    const uint32_t k = i + static_cast<uint32_t>(round_seed) * 31u + 1u;
    const uint32_t hx = (k * 1664525u) ^ 0x5A3C9617u;
    const uint32_t hy = (k * 214013u) ^ 0x3C6EF372u;
    const float x0 = static_cast<float>((hx >> 16) & 511u) * 0.25f;
    const float y0 = static_cast<float>((hy >> 16) & 511u) * 0.25f;
    const float w = static_cast<float>(((hx >> 8) & 31u) + 4u) * 0.25f;
    const float h = static_cast<float>(((hy >> 8) & 31u) + 4u) * 0.25f;
    const uint32_t base = i * 4u;
    boxes[base] = x0;
    boxes[base + 1u] = y0;
    boxes[base + 2u] = x0 + w;
    boxes[base + 3u] = y0 + h;
  }
}

static RayHit trace_ray(const float* boxes, Ray2D ray) {
  float best_t = BIG_T;
  int32_t best_idx = -1;
  const float ox = ray.ox;
  const float oy = ray.oy;
  const float inv_dx = ray.inv_dx;
  const float inv_dy = ray.inv_dy;

  for (uint32_t i = 0; i < NUM_BOXES; ++i) {
    const uint32_t base = i * 4u;
    const float tx1 = (boxes[base] - ox) * inv_dx;
    const float tx2 = (boxes[base + 2u] - ox) * inv_dx;
    const float tmin_x = tx1 < tx2 ? tx1 : tx2;
    const float tmax_x = tx1 > tx2 ? tx1 : tx2;

    const float ty1 = (boxes[base + 1u] - oy) * inv_dy;
    const float ty2 = (boxes[base + 3u] - oy) * inv_dy;
    const float tmin_y = ty1 < ty2 ? ty1 : ty2;
    const float tmax_y = ty1 > ty2 ? ty1 : ty2;

    const float tmin = tmin_x > tmin_y ? tmin_x : tmin_y;
    const float tmax = tmax_x < tmax_y ? tmax_x : tmax_y;
    const float enter_t = tmin > 0.0f ? tmin : 0.0f;

    if (tmax >= enter_t && enter_t <= MAX_DIST && enter_t < best_t) {
      best_t = enter_t;
      best_idx = static_cast<int32_t>(i);
    }
  }
  return RayHit{best_idx, best_idx >= 0 ? best_t : 0.0f};
}

static int32_t count_window_overlaps(const float* boxes) {
  int32_t overlaps = 0;
  for (uint32_t i = 0; i < NUM_BOXES; ++i) {
    const uint32_t a = i * 4u;
    const float a_min_x = boxes[a];
    const float a_min_y = boxes[a + 1u];
    const float a_max_x = boxes[a + 2u];
    const float a_max_y = boxes[a + 3u];
    const uint32_t limit = (i + 32u < NUM_BOXES) ? (i + 32u) : NUM_BOXES;
    for (uint32_t j = i + 1u; j < limit; ++j) {
      const uint32_t b = j * 4u;
      if (a_min_x <= boxes[b + 2u] &&
          a_max_x >= boxes[b] &&
          a_min_y <= boxes[b + 3u] &&
          a_max_y >= boxes[b + 1u]) {
        overlaps += 1;
      }
    }
  }
  return overlaps;
}

static int32_t run_raycast_round(const float* boxes, int32_t round_idx) {
  uint32_t h = 2166136261u;
  for (uint32_t r = 0; r < NUM_RAYS; ++r) {
    const uint32_t k = r + static_cast<uint32_t>(round_idx) * 131u + 7u;
    const uint32_t rx = k * 1103515245u + 12345u;
    const uint32_t ry = k * 69069u + 1u;
    const float ox = static_cast<float>((rx >> 16) & 511u) * 0.25f;
    const float oy = static_cast<float>((ry >> 16) & 511u) * 0.25f;
    const float inv_dx = INV_DIRS[(rx >> 8) & 7u];
    const float inv_dy = INV_DIRS[(ry >> 8) & 7u];
    const RayHit hit = trace_ray(boxes, Ray2D{ox, oy, inv_dx, inv_dy});
    const int32_t q_dist = static_cast<int32_t>(hit.t_near * 16.0f);
    h = (h ^ static_cast<uint32_t>(hit.box_idx)) * 16777619u;
    h = (h ^ static_cast<uint32_t>(q_dist)) * 16777619u;
  }
  const int32_t overlaps = count_window_overlaps(boxes);
  return static_cast<int32_t>((h ^ static_cast<uint32_t>(overlaps)) * 16777619u);
}

static int32_t bench_main(int32_t inner) {
  const int32_t rounds = inner > 0 ? inner : 1;
  uint32_t total_hash = 2166136261u;
  for (int32_t r = 0; r < rounds; ++r) {
    init_boxes(g_boxes.data(), r);
    const int32_t rh = run_raycast_round(g_boxes.data(), r);
    total_hash = (total_hash ^ static_cast<uint32_t>(rh)) * 16777619u;
  }
  return static_cast<int32_t>(total_hash);
}

}  // namespace

TSFG_BENCH_MAIN(bench_main)
