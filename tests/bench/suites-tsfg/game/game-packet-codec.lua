-- SPDX-License-Identifier: MIT
-- Endian binary game network snapshot packet encode/decode (1:1 mirror of game-packet-codec.ts)
local bit = require("bit")
local ffi = require("ffi")

local band = bit.band
local bor = bit.bor
local bxor = bit.bxor
local lshift = bit.lshift
local rshift = bit.rshift
local tobit = bit.tobit

local PACKET_BYTES = 2048
local HEADER_BYTES = 16
local ENTITY_COUNT = 120
local USED_BYTES = HEADER_BYTES + ENTITY_COUNT * 16
local PKT_MAGIC = 0x54534647

local f32_u = ffi.new("union { float f; uint32_t u; }")
local pkt_buf = ffi.new("uint8_t[?]", PACKET_BYTES)

local function f32_to_bits(v)
  f32_u.f = v
  return tobit(f32_u.u)
end

local function bits_to_f32(bits)
  f32_u.u = bits
  return f32_u.f
end

local function imul32(a, b)
  local ah = rshift(a, 16)
  local al = band(a, 0xffff)
  local bh = rshift(b, 16)
  local bl = band(b, 0xffff)
  return tobit(al * bl + lshift(band(ah * bl + al * bh, 0xffff), 16))
end

local function write_u16_le(buf, off, v)
  buf[off] = band(v, 255)
  buf[off + 1] = band(rshift(v, 8), 255)
end

local function write_u16_be(buf, off, v)
  buf[off] = band(rshift(v, 8), 255)
  buf[off + 1] = band(v, 255)
end

local function write_u32_le(buf, off, v)
  buf[off] = band(v, 255)
  buf[off + 1] = band(rshift(v, 8), 255)
  buf[off + 2] = band(rshift(v, 16), 255)
  buf[off + 3] = band(rshift(v, 24), 255)
end

local function write_u32_be(buf, off, v)
  buf[off] = band(rshift(v, 24), 255)
  buf[off + 1] = band(rshift(v, 16), 255)
  buf[off + 2] = band(rshift(v, 8), 255)
  buf[off + 3] = band(v, 255)
end

local function read_u16_le(buf, off)
  return bor(buf[off], lshift(buf[off + 1], 8))
end

local function read_u16_be(buf, off)
  return bor(lshift(buf[off], 8), buf[off + 1])
end

local function read_u32_le(buf, off)
  return bor(
    buf[off],
    lshift(buf[off + 1], 8),
    lshift(buf[off + 2], 16),
    lshift(buf[off + 3], 24)
  )
end

local function read_u32_be(buf, off)
  return bor(
    lshift(buf[off], 24),
    lshift(buf[off + 1], 16),
    lshift(buf[off + 2], 8),
    buf[off + 3]
  )
end

local function encode_snapshot_packet(buf, round)
  local seq = band(round + 1, 0xFFFF)
  local tick = tobit(round * 16 + 7)
  local hdr_flags = bxor(imul32(round + 3, 2654435), 0x13572468)
  write_u32_be(buf, 0, PKT_MAGIC)
  write_u16_be(buf, 4, seq)
  write_u16_le(buf, 6, ENTITY_COUNT)
  write_u32_le(buf, 8, tick)
  write_u32_be(buf, 12, hdr_flags)

  local rx = band(round, 31) * 0.25
  local ry = band(round, 15) * 0.5

  for i = 0, ENTITY_COUNT - 1 do
    local base = HEADER_BYTES + i * 16
    local eid = tobit(round * 256 + i + 1)
    local st_flags = band(bxor(imul32(eid, 37), 0x5A3C), 0xFFFF)
    local hp = band(1000 - band(i * 7 + round * 3, 511), 0xFFFF)
    local px = i * 0.5 + rx
    local py = (ENTITY_COUNT - i) * 0.25 - ry
    write_u32_le(buf, base, eid)
    write_u16_be(buf, base + 4, st_flags)
    write_u16_le(buf, base + 6, hp)
    write_u32_le(buf, base + 8, f32_to_bits(px))
    write_u32_be(buf, base + 12, f32_to_bits(py))
  end
end

local function decode_and_hash_packet(buf)
  local magic = read_u32_be(buf, 0)
  local seq = read_u16_be(buf, 4)
  local count = read_u16_le(buf, 6)
  local tick = read_u32_le(buf, 8)
  local hdr_flags = read_u32_be(buf, 12)

  local h = -2128831035
  h = imul32(bxor(h, magic), 16777619)
  h = imul32(bxor(h, bor(lshift(seq, 16), count)), 16777619)
  h = imul32(bxor(h, bxor(tick, hdr_flags)), 16777619)

  for i = 0, count - 1 do
    local base = HEADER_BYTES + i * 16
    local eid = read_u32_le(buf, base)
    local st_flags = read_u16_be(buf, base + 4)
    local hp = read_u16_le(buf, base + 6)
    local px = bits_to_f32(read_u32_le(buf, base + 8))
    local py = bits_to_f32(read_u32_be(buf, base + 12))
    local sum_bits = f32_to_bits(px + py)
    local word = bxor(bxor(eid, bor(lshift(st_flags, 16), hp)), sum_bits)
    h = imul32(bxor(h, word), 16777619)
  end

  for b = 0, USED_BYTES - 1 do
    h = imul32(bxor(h, buf[b]), 16777619)
  end
  return tobit(h)
end

local M = {}

function M.main(inner)
  local rounds = inner > 0 and inner or 1
  local total = -2128831035
  for r = 0, rounds - 1 do
    encode_snapshot_packet(pkt_buf, r)
    local rh = decode_and_hash_packet(pkt_buf)
    total = imul32(bxor(total, rh), 16777619)
  end
  return tobit(total)
end

return M
