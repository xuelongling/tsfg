// SPDX-License-Identifier: MIT
// Portable C++20 reference for ecs-100k-soa (100,000 entities x 60 frames = 6,000,000 updates).
// Exact seed & deterministic f32 bit-XOR checksum matching s10_harness.zig.
#include "../shims/harness-cpp.hpp"

#include <cstdint>
#include <cstring>
#include <vector>

static inline float bits_to_f32(uint32_t u) {
  float f;
  std::memcpy(&f, &u, 4);
  return f;
}

static inline uint32_t f32_to_bits(float f) {
  uint32_t u;
  std::memcpy(&u, &f, 4);
  return u;
}

__attribute__((noinline))
static void integrate_soa(float* __restrict px, float* __restrict py,
                          const float* __restrict vx, const float* __restrict vy,
                          int32_t n, float dt) {
  for (int32_t i = 0; i < n; ++i) {
    px[i] = px[i] + vx[i] * dt;
    py[i] = py[i] + vy[i] * dt;
  }
}

static void seed_cols(std::vector<float>& px, std::vector<float>& py,
                      std::vector<float>& vx, std::vector<float>& vy, size_t count) {
  px.resize(count);
  py.resize(count);
  vx.resize(count);
  vy.resize(count);
  for (size_t i = 0; i < count; ++i) {
    if (i == 0) {
      px[i] = bits_to_f32(0xbf800002u);
      py[i] = bits_to_f32(0x80000000u);
      vx[i] = bits_to_f32(0x3f800001u);
      vy[i] = bits_to_f32(0x80000000u);
    } else if (i == 1) {
      px[i] = bits_to_f32(0x00000001u);
      py[i] = bits_to_f32(0x80000001u);
      vx[i] = bits_to_f32(0x00000003u);
      vy[i] = bits_to_f32(0x80000003u);
    } else {
      px[i] = static_cast<float>(static_cast<int32_t>(i % 512) - 256) * 0.25f +
              1.0e-5f * static_cast<float>(i % 17);
      py[i] = static_cast<float>(static_cast<int32_t>((i * 7) % 512) - 256) * 0.125f;
      vx[i] = static_cast<float>(static_cast<int32_t>(i % 11) - 5) * 0.5f + 0.0009765625f;
      vy[i] = static_cast<float>(static_cast<int32_t>(i % 9) - 4) * 0.375f;
    }
  }
}

static int32_t run_bench(int32_t inner) {
  static constexpr size_t N = 100000;
  const int32_t frames = inner > 0 ? inner : 60;
  const float dt = bits_to_f32(0x3f800001u);
  static std::vector<float> px, py, vx, vy;
  seed_cols(px, py, vx, vy, N);
  for (int32_t f = 0; f < frames; ++f) {
    for (size_t off = 0; off < N; off += 4096) {
      const int32_t len = (off + 4096 <= N) ? 4096 : static_cast<int32_t>(N - off);
      integrate_soa(px.data() + off, py.data() + off, vx.data() + off, vy.data() + off, len, dt);
    }
  }
  uint32_t chk = 0;
  for (size_t i = 0; i < N; ++i) {
    chk = (chk * 31u) ^ f32_to_bits(px[i]) ^ f32_to_bits(py[i]);
  }
  return static_cast<int32_t>(chk);
}

TSFG_BENCH_MAIN(run_bench)
