// SPDX-License-Identifier: MIT
// C++20 virtual-dispatch baseline for game-host-c-abi (1:1 mirror of game-host-c-abi.ts/.c).
#include <cstdint>
#include <vector>
#include "../../shims/harness-cpp.hpp"

namespace {

constexpr int32_t HALF_CALLS = 25000;
constexpr uint32_t CMD_COUNT = 512u;
constexpr uint32_t CMD_BUF_BYTES = CMD_COUNT * 16u;

struct IScriptHostBridge {
  virtual ~IScriptHostBridge() = default;
  virtual int32_t tick_step(int32_t entity_id, int32_t state) = 0;
  virtual int32_t host_accum(int32_t a, int32_t b) = 0;
  virtual int32_t fill_draw_cmd_buf(int32_t seed) = 0;
  virtual const uint8_t* get_draw_cmd_buf() const = 0;
};

static inline void write_u32_le(uint8_t* buf, uint32_t off, uint32_t v) {
  buf[off] = static_cast<uint8_t>(v & 0xFFu);
  buf[off + 1u] = static_cast<uint8_t>((v >> 8) & 0xFFu);
  buf[off + 2u] = static_cast<uint8_t>((v >> 16) & 0xFFu);
  buf[off + 3u] = static_cast<uint8_t>((v >> 24) & 0xFFu);
}

class NativeScriptBridge final : public IScriptHostBridge {
 public:
  NativeScriptBridge() : cmd_buf_(CMD_BUF_BYTES, 0u) {}

  int32_t tick_step(int32_t entity_id, int32_t state) override {
    const uint32_t a = static_cast<uint32_t>(entity_id + 1) * 1103515245u;
    const uint32_t h = (static_cast<uint32_t>(state) ^ a) * 16777619u;
    return static_cast<int32_t>(h ^ (h >> 13));
  }

  int32_t host_accum(int32_t a, int32_t b) override {
    return static_cast<int32_t>((static_cast<uint32_t>(a) + static_cast<uint32_t>(b) * 31u) ^ 0x5A3C9617u);
  }

  int32_t fill_draw_cmd_buf(int32_t seed) override {
    uint32_t s = static_cast<uint32_t>(seed);
    uint8_t* dst = cmd_buf_.data();
    for (uint32_t i = 0; i < CMD_COUNT; ++i) {
      const uint32_t base = i * 16u;
      const uint32_t opcode = (i & 7u) + 1u;
      const uint32_t xy = ((i * 13u + s) & 0xFFFFu) | (((i * 29u + 7u) & 0xFFFFu) << 16);
      const uint32_t wh = (32u + (i & 63u)) | ((16u + ((i * 3u) & 31u)) << 16);
      const uint32_t rgba = (s ^ i) * 16777619u;
      write_u32_le(dst, base, opcode);
      write_u32_le(dst, base + 4u, xy);
      write_u32_le(dst, base + 8u, wh);
      write_u32_le(dst, base + 12u, rgba);
      s += 1013904223u;
    }
    return static_cast<int32_t>(CMD_BUF_BYTES);
  }

  const uint8_t* get_draw_cmd_buf() const override {
    return cmd_buf_.data();
  }

 private:
  std::vector<uint8_t> cmd_buf_;
};

NativeScriptBridge g_bridge_impl;
IScriptHostBridge* volatile g_bridge = &g_bridge_impl;

static uint32_t fnv1a_bytes(const uint8_t* ptr, uint32_t len) {
  uint32_t h = 2166136261u;
  for (uint32_t i = 0; i < len; ++i) {
    h = (h ^ static_cast<uint32_t>(ptr[i])) * 16777619u;
  }
  return h;
}

static int32_t bench_main(int32_t inner) {
  IScriptHostBridge* bridge = g_bridge;
  const int32_t scale = inner > 0 ? inner : 1;
  const int32_t half = HALF_CALLS * scale;
  int32_t acc = 1337;
  for (int32_t i = 0; i < half; ++i) {
    acc = bridge->tick_step(i, acc);
  }
  for (int32_t i = 0; i < half; ++i) {
    acc = bridge->host_accum(acc, i);
  }
  const int32_t written = bridge->fill_draw_cmd_buf(acc);
  const uint32_t buf_hash = fnv1a_bytes(bridge->get_draw_cmd_buf(), CMD_BUF_BYTES);
  return static_cast<int32_t>(static_cast<uint32_t>(acc) ^ buf_hash ^ static_cast<uint32_t>(written));
}

}  // namespace

TSFG_BENCH_MAIN(bench_main)
