// SPDX-License-Identifier: MIT
// Idiomatic C++20 reference for snapshot-cow-100k (600 frames, 100,000 entities x 16 B = 1.6 MB).
// Reports us/frame & total ms for both full-copy naive ring (memcpy 1.6 MB) and 4,096-entity
// page-CoW ring (64 KB dirty page copy, shared refs for remaining 24 pages).
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <vector>

static constexpr size_t N = 100000;
static constexpr size_t FRAMES = 600;
static constexpr size_t PAGE_SIZE = 4096;
static constexpr size_t NUM_PAGES = (N + PAGE_SIZE - 1) / PAGE_SIZE; // 25
static constexpr size_t RING_CAP = 64;

struct Entity16 {
  float px, py, vx, vy;
};

static inline uint32_t f32_bits(float v) {
  uint32_t u;
  std::memcpy(&u, &v, 4);
  return u;
}

static void seed_flat(std::vector<Entity16>& buf) {
  buf.resize(N);
  for (size_t i = 0; i < N; ++i) {
    buf[i].px = static_cast<float>(static_cast<int32_t>(i & 1023) - 512) * 0.25f;
    buf[i].py = static_cast<float>(static_cast<int32_t>((i * 3) & 1023) - 512) * 0.125f;
    buf[i].vx = 0.25f;
    buf[i].vy = -0.125f;
  }
}

static int32_t checksum_flat(const std::vector<Entity16>& buf) {
  uint32_t chk = 0;
  for (size_t i = 0; i < N; ++i) {
    chk = (chk * 31u) ^ f32_bits(buf[i].px) ^ f32_bits(buf[i].py);
  }
  return static_cast<int32_t>(chk);
}

struct CowPage {
  Entity16 data[PAGE_SIZE];
};

static int32_t checksum_pages(const std::vector<std::shared_ptr<CowPage>>& pages) {
  uint32_t chk = 0;
  for (size_t i = 0; i < N; ++i) {
    const auto& e = pages[i / PAGE_SIZE]->data[i % PAGE_SIZE];
    chk = (chk * 31u) ^ f32_bits(e.px) ^ f32_bits(e.py);
  }
  return static_cast<int32_t>(chk);
}

int main(int argc, char** argv) {
  size_t frames = FRAMES;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--frames") == 0 && i + 1 < argc) frames = static_cast<size_t>(std::atoi(argv[++i]));
    else if (std::strcmp(argv[i], "--smoke") == 0) frames = FRAMES;
  }
  if (frames < 1) frames = 1;
  using Clock = std::chrono::steady_clock;

  // 1. Full-copy naive ring (memcpy 1.6 MB/frame)
  std::vector<Entity16> live_full;
  seed_flat(live_full);
  std::vector<std::vector<Entity16>> full_ring(RING_CAP);
  for (auto& s : full_ring) s.resize(N);

  const auto tf0 = Clock::now();
  for (size_t f = 0; f < frames; ++f) {
    std::memcpy(full_ring[f % RING_CAP].data(), live_full.data(), N * sizeof(Entity16));
    const size_t page = f % NUM_PAGES;
    const size_t start = page * PAGE_SIZE;
    const size_t end = std::min(start + PAGE_SIZE, N);
    for (size_t i = start; i < end; ++i) {
      live_full[i].px += live_full[i].vx;
      live_full[i].py += live_full[i].vy;
    }
  }
  const auto tf1 = Clock::now();
  const double full_ms = std::chrono::duration<double, std::milli>(tf1 - tf0).count();
  const int32_t full_chk = checksum_flat(live_full);

  // 2. 4,096-entity page-CoW ring (copy only 1 dirty 64 KB page/frame)
  seed_flat(live_full);
  std::vector<std::shared_ptr<CowPage>> live_pages(NUM_PAGES);
  for (size_t p = 0; p < NUM_PAGES; ++p) {
    live_pages[p] = std::make_shared<CowPage>();
    const size_t start = p * PAGE_SIZE;
    const size_t count = std::min(PAGE_SIZE, N - start);
    std::memcpy(live_pages[p]->data, live_full.data() + start, count * sizeof(Entity16));
  }
  std::vector<std::vector<std::shared_ptr<CowPage>>> cow_ring(RING_CAP, std::vector<std::shared_ptr<CowPage>>(NUM_PAGES));

  const auto tc0 = Clock::now();
  for (size_t f = 0; f < frames; ++f) {
    cow_ring[f % RING_CAP] = live_pages;
    const size_t page = f % NUM_PAGES;
    if (live_pages[page].use_count() > 1) {
      auto copy = std::make_shared<CowPage>(*live_pages[page]);
      live_pages[page] = std::move(copy);
    }
    const size_t start = page * PAGE_SIZE;
    const size_t count = std::min(PAGE_SIZE, N - start);
    Entity16* ptr = live_pages[page]->data;
    for (size_t k = 0; k < count; ++k) {
      ptr[k].px += ptr[k].vx;
      ptr[k].py += ptr[k].vy;
    }
  }
  const auto tc1 = Clock::now();
  const double cow_ms = std::chrono::duration<double, std::milli>(tc1 - tc0).count();
  const int32_t cow_chk = checksum_pages(live_pages);
  if (full_chk != cow_chk) {
    std::fprintf(stderr, "CHECKSUM_MISMATCH full=%d cow=%d\n", full_chk, cow_chk);
    return 3;
  }

  const double f_frames = static_cast<double>(frames);
  std::printf("{\"status\":\"ok\",\"entities\":%zu,\"frames\":%zu,\"ringCap\":%zu,\"checksum\":%d,"
              "\"fullCopyTotalMs\":%.4f,\"fullCopyUsPerFrame\":%.3f,"
              "\"cow4096PageTotalMs\":%.4f,\"cow4096PageUsPerFrame\":%.3f}\n",
              N, frames, RING_CAP, cow_chk,
              full_ms, full_ms * 1000.0 / f_frames,
              cow_ms, cow_ms * 1000.0 / f_frames);
  return 0;
}
