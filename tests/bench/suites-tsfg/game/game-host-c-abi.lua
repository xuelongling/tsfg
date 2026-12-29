-- SPDX-License-Identifier: MIT
-- Host-style tick/accumulate loop + 8,192B binary draw command buffer encode & FNV-1a hash (1:1 mirror of game-host-c-abi.ts)
local bit = require("bit")
local ffi = require("ffi")

local band = bit.band
local bor = bit.bor
local bxor = bit.bxor
local lshift = bit.lshift
local rshift = bit.rshift
local tobit = bit.tobit

local HALF_CALLS = 25000
local CMD_COUNT = 512
local CMD_BUF_BYTES = CMD_COUNT * 16 -- 8,192 bytes
local IS_LE = ffi.abi("le")

local cmd_buf = ffi.new("uint8_t[8192]")
local cmd_i32 = ffi.cast("int32_t*", cmd_buf)

local function imul32(a, b)
  local ah = rshift(a, 16)
  local al = band(a, 0xffff)
  local bh = rshift(b, 16)
  local bl = band(b, 0xffff)
  return tobit(al * bl + lshift(band(ah * bl + al * bh, 0xffff), 16))
end

local function write_u32_le(buf, off, v)
  buf[off] = band(v, 255)
  buf[off + 1] = band(rshift(v, 8), 255)
  buf[off + 2] = band(rshift(v, 16), 255)
  buf[off + 3] = band(rshift(v, 24), 255)
end

local function host_tick_step(entity_id, state)
  local mixed = imul32(bxor(state, imul32(entity_id + 1, 1103515245)), 16777619)
  local hi = rshift(mixed, 13)
  return tobit(bxor(mixed, hi))
end

local function local_accum(a, b)
  return tobit(bxor(tobit(a + imul32(b, 31)), 0x5A3C9617))
end

local function encode_draw_commands(buf, seed)
  local s = tobit(seed)
  if IS_LE then
    for i = 0, CMD_COUNT - 1 do
      local opcode = band(i, 7) + 1
      local xy = bor(band(i * 13 + s, 0xFFFF), lshift(band(i * 29 + 7, 0xFFFF), 16))
      local wh = bor(32 + band(i, 63), lshift(16 + band(i * 3, 31), 16))
      local rgba = imul32(bxor(s, i), 16777619)
      local base = i * 4
      cmd_i32[base] = opcode
      cmd_i32[base + 1] = xy
      cmd_i32[base + 2] = wh
      cmd_i32[base + 3] = rgba
      s = tobit(s + 1013904223)
    end
  else
    for i = 0, CMD_COUNT - 1 do
      local opcode = band(i, 7) + 1
      local xy = bor(band(i * 13 + s, 0xFFFF), lshift(band(i * 29 + 7, 0xFFFF), 16))
      local wh = bor(32 + band(i, 63), lshift(16 + band(i * 3, 31), 16))
      local rgba = imul32(bxor(s, i), 16777619)
      local off = i * 16
      write_u32_le(buf, off, opcode)
      write_u32_le(buf, off + 4, xy)
      write_u32_le(buf, off + 8, wh)
      write_u32_le(buf, off + 12, rgba)
      s = tobit(s + 1013904223)
    end
  end
  return CMD_BUF_BYTES
end

local function hash_cmd_buf(buf)
  local h = -2128831035
  for i = 0, CMD_BUF_BYTES - 1 do
    h = imul32(bxor(h, buf[i]), 16777619)
  end
  return tobit(h)
end

local M = {}

function M.main(inner)
  local scale = inner > 0 and inner or 1
  local half = HALF_CALLS * scale
  local acc = 1337
  for i = 0, half - 1 do
    acc = host_tick_step(i, acc)
  end
  for i = 0, half - 1 do
    acc = local_accum(acc, i)
  end
  local written = encode_draw_commands(cmd_buf, acc)
  local buf_hash = hash_cmd_buf(cmd_buf)
  return tobit(bxor(acc, buf_hash, written))
end

return M
