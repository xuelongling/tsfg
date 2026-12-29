// SPDX-License-Identifier: MIT
// Idiomatic C++20 reference for spatial-grid-100k (100,000 points in 256x256, cellSize=4.0,
// counting-sort rebuild + 1,000 queryRadius(r=12.0) calls). Exact hit-count parity with
// runtime/ecs/spatial-grid.zig.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

static constexpr size_t N = 100000;
static constexpr size_t QUERIES = 1000;
static constexpr size_t BUCKETS = 131072; // nextPow2AtLeast(100000, 64)
static constexpr uint32_t MASK = static_cast<uint32_t>(BUCKETS - 1);
static constexpr float CELL_SIZE = 4.0f;
static constexpr float INV_CELL = 0.25f;
static constexpr float RADIUS = 12.0f;
static constexpr uint32_t HASH_PRIME_X = 73856093u;
static constexpr uint32_t HASH_PRIME_Y = 19349663u;

static inline uint32_t next_u32(uint32_t* s) {
  uint32_t x = *s;
  x ^= x << 13;
  x ^= x >> 17;
  x ^= x << 5;
  *s = x;
  return x;
}

static inline int32_t cell_coord(float v) {
  return static_cast<int32_t>(std::floor(v * INV_CELL));
}

static inline uint32_t hash_2d(int32_t cx, int32_t cy) {
  return ((static_cast<uint32_t>(cx) * HASH_PRIME_X) ^ (static_cast<uint32_t>(cy) * HASH_PRIME_Y)) & MASK;
}

struct SpatialGridRef {
  std::vector<uint32_t> offsets = std::vector<uint32_t>(BUCKETS + 1);
  std::vector<uint32_t> tmp_buckets = std::vector<uint32_t>(N);
  std::vector<float> sx = std::vector<float>(N);
  std::vector<float> sy = std::vector<float>(N);
  std::vector<uint32_t> sh = std::vector<uint32_t>(N);
  std::vector<uint32_t> hits_buf;

  SpatialGridRef() { hits_buf.reserve(4096); }

  __attribute__((noinline))
  void rebuild(const float* xs, const float* ys) {
    std::fill(offsets.begin(), offsets.end(), 0u);
    for (size_t i = 0; i < N; ++i) {
      const uint32_t b = hash_2d(cell_coord(xs[i]), cell_coord(ys[i]));
      tmp_buckets[i] = b;
      offsets[b] += 1;
    }
    uint32_t running = 0;
    for (size_t b = 0; b < BUCKETS; ++b) {
      running += offsets[b];
      offsets[b] = running;
    }
    offsets[BUCKETS] = running;
    for (size_t i = N; i > 0; ) {
      --i;
      const uint32_t b = tmp_buckets[i];
      const uint32_t dst = offsets[b] - 1;
      offsets[b] = dst;
      sx[dst] = xs[i];
      sy[dst] = ys[i];
      sh[dst] = static_cast<uint32_t>(i);
    }
  }

  __attribute__((noinline))
  uint64_t query_radius(float cx, float cy, float r2) {
    const int32_t min_cx = cell_coord(cx - RADIUS);
    const int32_t max_cx = cell_coord(cx + RADIUS);
    const int32_t min_cy = cell_coord(cy - RADIUS);
    const int32_t max_cy = cell_coord(cy + RADIUS);
    hits_buf.clear();
    for (int32_t gy = min_cy; gy <= max_cy; ++gy) {
      for (int32_t gx = min_cx; gx <= max_cx; ++gx) {
        const uint32_t b = hash_2d(gx, gy);
        const uint32_t s = offsets[b];
        const uint32_t e = offsets[b + 1];
        for (uint32_t i = s; i < e; ++i) {
          const float dx = sx[i] - cx;
          const float dy = sy[i] - cy;
          if ((dx * dx + dy * dy) <= r2) hits_buf.push_back(sh[i]);
        }
      }
    }
    if (hits_buf.size() > 1) {
      std::sort(hits_buf.begin(), hits_buf.end());
      hits_buf.erase(std::unique(hits_buf.begin(), hits_buf.end()), hits_buf.end());
    }
    return static_cast<uint64_t>(hits_buf.size());
  }
};

int main(int argc, char** argv) {
  int warmup = 1;
  int iters = 5;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--warmup") == 0 && i + 1 < argc) warmup = std::atoi(argv[++i]);
    else if (std::strcmp(argv[i], "--iters") == 0 && i + 1 < argc) iters = std::atoi(argv[++i]);
    else if (std::strcmp(argv[i], "--smoke") == 0) { warmup = 0; iters = 1; }
  }
  if (iters < 1) iters = 1;

  std::vector<float> xs(N), ys(N), qx(QUERIES), qy(QUERIES);
  uint32_t rng = 0x12345678u;
  constexpr float scale = 1.0f / 256.0f;
  for (size_t i = 0; i < N; ++i) {
    xs[i] = static_cast<float>(next_u32(&rng) & 0xFFFFu) * scale;
    ys[i] = static_cast<float>(next_u32(&rng) & 0xFFFFu) * scale;
  }
  for (size_t q = 0; q < QUERIES; ++q) {
    qx[q] = static_cast<float>(next_u32(&rng) & 0xFFFFu) * scale;
    qy[q] = static_cast<float>(next_u32(&rng) & 0xFFFFu) * scale;
  }

  SpatialGridRef grid;
  const float r2 = RADIUS * RADIUS;
  using Clock = std::chrono::steady_clock;
  uint64_t total_hits = 0;

  for (int w = 0; w < warmup; ++w) {
    grid.rebuild(xs.data(), ys.data());
    uint64_t h = 0;
    for (size_t q = 0; q < QUERIES; ++q) h += grid.query_radius(qx[q], qy[q], r2);
    total_hits = h;
  }

  std::vector<double> r_ms(iters), q_ms(iters), total_ns(iters);
  for (int it = 0; it < iters; ++it) {
    const auto t0 = Clock::now();
    grid.rebuild(xs.data(), ys.data());
    const auto t1 = Clock::now();
    uint64_t h = 0;
    for (size_t q = 0; q < QUERIES; ++q) h += grid.query_radius(qx[q], qy[q], r2);
    const auto t2 = Clock::now();
    total_hits = h;
    r_ms[it] = std::chrono::duration<double, std::milli>(t1 - t0).count();
    q_ms[it] = std::chrono::duration<double, std::milli>(t2 - t1).count();
    total_ns[it] = (r_ms[it] + q_ms[it]) * 1e6;
  }
  std::vector<double> r_s = r_ms, q_s = q_ms;
  std::sort(r_s.begin(), r_s.end());
  std::sort(q_s.begin(), q_s.end());
  std::printf("{\"status\":\"ok\",\"checksum\":%d,\"totalHits\":%llu,\"rebuildMs\":%.4f,\"queryMs\":%.4f,\"totalMs\":%.4f,\"samplesNs\":[",
              static_cast<int32_t>(static_cast<uint32_t>(total_hits)),
              static_cast<unsigned long long>(total_hits),
              r_s[iters / 2],
              q_s[iters / 2],
              r_s[iters / 2] + q_s[iters / 2]);
  for (int it = 0; it < iters; ++it) {
    if (it > 0) std::putchar(',');
    std::printf("%.2f", total_ns[it]);
  }
  std::printf("]}\n");
  return 0;
}
