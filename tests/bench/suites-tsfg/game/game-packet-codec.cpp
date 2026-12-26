// SPDX-License-Identifier: MIT
#pragma STDC FP_CONTRACT OFF
#include <cstdint>
#include <cstring>
#include <vector>
#include "../../shims/harness-cpp.hpp"

namespace {

constexpr uint32_t PACKET_BYTES = 2048u;
constexpr uint32_t HEADER_BYTES = 16u;
constexpr uint32_t ENTITY_COUNT = 120u;
constexpr uint32_t USED_BYTES = HEADER_BYTES + ENTITY_COUNT * 16u;
constexpr uint32_t PKT_MAGIC = 0x54534647u;

std::vector<uint8_t> g_pkt_buf(PACKET_BYTES, 0u);

static inline uint32_t f32_to_u32_bits(float v) {
  uint32_t bits = 0u;
  std::memcpy(&bits, &v, sizeof(bits));
  return bits;
}

static inline float u32_bits_to_f32(uint32_t bits) {
  float v = 0.0f;
  std::memcpy(&v, &bits, sizeof(v));
  return v;
}

static inline void write_u16_le(uint8_t* buf, uint32_t off, uint32_t v) {
  buf[off] = static_cast<uint8_t>(v & 0xFFu);
  buf[off + 1u] = static_cast<uint8_t>((v >> 8) & 0xFFu);
}

static inline void write_u16_be(uint8_t* buf, uint32_t off, uint32_t v) {
  buf[off] = static_cast<uint8_t>((v >> 8) & 0xFFu);
  buf[off + 1u] = static_cast<uint8_t>(v & 0xFFu);
}

static inline void write_u32_le(uint8_t* buf, uint32_t off, uint32_t v) {
  buf[off] = static_cast<uint8_t>(v & 0xFFu);
  buf[off + 1u] = static_cast<uint8_t>((v >> 8) & 0xFFu);
  buf[off + 2u] = static_cast<uint8_t>((v >> 16) & 0xFFu);
  buf[off + 3u] = static_cast<uint8_t>((v >> 24) & 0xFFu);
}

static inline void write_u32_be(uint8_t* buf, uint32_t off, uint32_t v) {
  buf[off] = static_cast<uint8_t>((v >> 24) & 0xFFu);
  buf[off + 1u] = static_cast<uint8_t>((v >> 16) & 0xFFu);
  buf[off + 2u] = static_cast<uint8_t>((v >> 8) & 0xFFu);
  buf[off + 3u] = static_cast<uint8_t>(v & 0xFFu);
}

static inline uint32_t read_u16_le(const uint8_t* buf, uint32_t off) {
  return static_cast<uint32_t>(buf[off]) | (static_cast<uint32_t>(buf[off + 1u]) << 8);
}

static inline uint32_t read_u16_be(const uint8_t* buf, uint32_t off) {
  return (static_cast<uint32_t>(buf[off]) << 8) | static_cast<uint32_t>(buf[off + 1u]);
}

static inline uint32_t read_u32_le(const uint8_t* buf, uint32_t off) {
  return static_cast<uint32_t>(buf[off]) |
         (static_cast<uint32_t>(buf[off + 1u]) << 8) |
         (static_cast<uint32_t>(buf[off + 2u]) << 16) |
         (static_cast<uint32_t>(buf[off + 3u]) << 24);
}

static inline uint32_t read_u32_be(const uint8_t* buf, uint32_t off) {
  return (static_cast<uint32_t>(buf[off]) << 24) |
         (static_cast<uint32_t>(buf[off + 1u]) << 16) |
         (static_cast<uint32_t>(buf[off + 2u]) << 8) |
         static_cast<uint32_t>(buf[off + 3u]);
}

static void encode_snapshot_packet(uint8_t* buf, uint32_t round) {
  const uint32_t seq = (round + 1u) & 0xFFFFu;
  const uint32_t tick = round * 16u + 7u;
  const uint32_t hdr_flags = ((round + 3u) * 2654435u) ^ 0x13572468u;
  write_u32_be(buf, 0u, PKT_MAGIC);
  write_u16_be(buf, 4u, seq);
  write_u16_le(buf, 6u, ENTITY_COUNT);
  write_u32_le(buf, 8u, tick);
  write_u32_be(buf, 12u, hdr_flags);

  const float rx = static_cast<float>(round & 31u) * 0.25f;
  const float ry = static_cast<float>(round & 15u) * 0.5f;

  for (uint32_t i = 0; i < ENTITY_COUNT; ++i) {
    const uint32_t base = HEADER_BYTES + i * 16u;
    const uint32_t eid = round * 256u + i + 1u;
    const uint32_t st_flags = ((eid * 37u) ^ 0x5A3Cu) & 0xFFFFu;
    const uint32_t hp = (1000u - ((i * 7u + round * 3u) & 511u)) & 0xFFFFu;
    const float px = static_cast<float>(i) * 0.5f + rx;
    const float py = static_cast<float>(ENTITY_COUNT - i) * 0.25f - ry;
    write_u32_le(buf, base, eid);
    write_u16_be(buf, base + 4u, st_flags);
    write_u16_le(buf, base + 6u, hp);
    write_u32_le(buf, base + 8u, f32_to_u32_bits(px));
    write_u32_be(buf, base + 12u, f32_to_u32_bits(py));
  }
}

static int32_t decode_and_hash_packet(const uint8_t* buf) {
  const uint32_t magic = read_u32_be(buf, 0u);
  const uint32_t seq = read_u16_be(buf, 4u);
  const uint32_t count = read_u16_le(buf, 6u);
  const uint32_t tick = read_u32_le(buf, 8u);
  const uint32_t hdr_flags = read_u32_be(buf, 12u);

  uint32_t h = 2166136261u;
  h = (h ^ magic) * 16777619u;
  h = (h ^ ((seq << 16) | count)) * 16777619u;
  h = (h ^ (tick ^ hdr_flags)) * 16777619u;

  for (uint32_t i = 0; i < count; ++i) {
    const uint32_t base = HEADER_BYTES + i * 16u;
    const uint32_t eid = read_u32_le(buf, base);
    const uint32_t st_flags = read_u16_be(buf, base + 4u);
    const uint32_t hp = read_u16_le(buf, base + 6u);
    const float px = u32_bits_to_f32(read_u32_le(buf, base + 8u));
    const float py = u32_bits_to_f32(read_u32_be(buf, base + 12u));
    const uint32_t sum_bits = f32_to_u32_bits(px + py);
    const uint32_t word = eid ^ ((st_flags << 16) | hp) ^ sum_bits;
    h = (h ^ word) * 16777619u;
  }

  for (uint32_t b = 0; b < USED_BYTES; ++b) {
    h = (h ^ static_cast<uint32_t>(buf[b])) * 16777619u;
  }
  return static_cast<int32_t>(h);
}

static int32_t bench_main(int32_t inner) {
  const int32_t rounds = inner > 0 ? inner : 1;
  uint32_t total = 2166136261u;
  for (int32_t r = 0; r < rounds; ++r) {
    encode_snapshot_packet(g_pkt_buf.data(), static_cast<uint32_t>(r));
    const int32_t rh = decode_and_hash_packet(g_pkt_buf.data());
    total = (total ^ static_cast<uint32_t>(rh)) * 16777619u;
  }
  return static_cast<int32_t>(total);
}

}  // namespace

TSFG_BENCH_MAIN(bench_main)
