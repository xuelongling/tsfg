-- SPDX-License-Identifier: MIT
-- 2D Spatial-Grid Boids Swarm Update (1:1 strict IEEE-754 f32 mirror of game-ecs-boids.ts)
local bit = require("bit")
local ffi = require("ffi")

local band = bit.band
local bor = bit.bor
local bxor = bit.bxor
local lshift = bit.lshift
local rshift = bit.rshift
local tobit = bit.tobit
local math_floor = math.floor

local NUM_BOIDS = 10000
local GRID_BUCKETS = 256
local WORLD_SIZE = 256.0
local WORLD_HALF = 128.0
local WORLD_BOUNCE = 512.0
local INV_CELL = 0.0625
local DT = 0.015625
local MAX_SPEED = 16.0
local MIN_SPEED = -16.0
local COH_W = 0.0625
local ALI_W = 0.125
local SEP_W = 0.00390625
local GRAV_W = 0.0078125

local f32_u = ffi.new("union { float f; uint32_t u; }")
local soa_buf = ffi.new("float[?]", NUM_BOIDS * 4)
local cell_sum_buf = ffi.new("float[?]", GRID_BUCKETS * 4)
local cell_cnt_buf = ffi.new("int32_t[?]", GRID_BUCKETS)

local function to_f32(x)
  f32_u.f = x
  return f32_u.f
end

local function f32_bits(x)
  f32_u.f = x
  return tobit(f32_u.u)
end

local function imul32(a, b)
  local ah = rshift(a, 16)
  local al = band(a, 0xffff)
  local bh = rshift(b, 16)
  local bl = band(b, 0xffff)
  return tobit(al * bl + lshift(band(ah * bl + al * bh, 0xffff), 16))
end

local function clamp_f32(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function init_swarm(soa)
  local off_y = NUM_BOIDS
  local off_vx = NUM_BOIDS * 2
  local off_vy = NUM_BOIDS * 3
  for i = 0, NUM_BOIDS - 1 do
    local idx1 = i + 1
    local hx = band(bxor(imul32(idx1, 1664525), 0x5A3C9617), 0xFFFF)
    local hy = band(bxor(imul32(idx1, 214013), 0x3C6EF372), 0xFFFF)
    local svx = band(rshift(tobit(imul32(idx1, 1103515245) + 12345), 16), 63) - 32
    local svy = band(rshift(tobit(imul32(idx1, 69069) + 1), 16), 63) - 32
    soa[i] = hx * 0.00390625
    soa[off_y + i] = hy * 0.00390625
    soa[off_vx + i] = svx * 0.25
    soa[off_vy + i] = svy * 0.25
  end
end

local function step_boids_tick(soa, cell_sum, cell_cnt)
  local off_y = NUM_BOIDS
  local off_vx = NUM_BOIDS * 2
  local off_vy = NUM_BOIDS * 3
  local c_off_y = GRID_BUCKETS
  local c_off_vx = GRID_BUCKETS * 2
  local c_off_vy = GRID_BUCKETS * 3

  for b = 0, GRID_BUCKETS - 1 do
    cell_cnt[b] = 0
    cell_sum[b] = 0.0
    cell_sum[c_off_y + b] = 0.0
    cell_sum[c_off_vx + b] = 0.0
    cell_sum[c_off_vy + b] = 0.0
  end

  for i = 0, NUM_BOIDS - 1 do
    local px = soa[i]
    local py = soa[off_y + i]
    local cx = math_floor(to_f32(px * INV_CELL))
    local cy = math_floor(to_f32(py * INV_CELL))
    if cx < 0 then cx = 0 end
    if cx >= 16 then cx = 15 end
    if cy < 0 then cy = 0 end
    if cy >= 16 then cy = 15 end
    local b = bor(lshift(cy, 4), cx)
    cell_cnt[b] = cell_cnt[b] + 1
    cell_sum[b] = cell_sum[b] + px
    cell_sum[c_off_y + b] = cell_sum[c_off_y + b] + py
    cell_sum[c_off_vx + b] = cell_sum[c_off_vx + b] + soa[off_vx + i]
    cell_sum[c_off_vy + b] = cell_sum[c_off_vy + b] + soa[off_vy + i]
  end

  for b = 0, GRID_BUCKETS - 1 do
    local cnt = cell_cnt[b]
    if cnt > 0 then
      local inv = to_f32(1.0 / to_f32(cnt))
      cell_sum[b] = cell_sum[b] * inv
      cell_sum[c_off_y + b] = cell_sum[c_off_y + b] * inv
      cell_sum[c_off_vx + b] = cell_sum[c_off_vx + b] * inv
      cell_sum[c_off_vy + b] = cell_sum[c_off_vy + b] * inv
    end
  end

  for i = 0, NUM_BOIDS - 1 do
    local px0 = soa[i]
    local py0 = soa[off_y + i]
    local vx0 = soa[off_vx + i]
    local vy0 = soa[off_vy + i]
    local cx = math_floor(to_f32(px0 * INV_CELL))
    local cy = math_floor(to_f32(py0 * INV_CELL))
    if cx < 0 then cx = 0 end
    if cx >= 16 then cx = 15 end
    if cy < 0 then cy = 0 end
    if cy >= 16 then cy = 15 end
    local b = bor(lshift(cy, 4), cx)

    local avg_x = cell_sum[b]
    local avg_y = cell_sum[c_off_y + b]
    local avg_vx = cell_sum[c_off_vx + b]
    local avg_vy = cell_sum[c_off_vy + b]
    local cnt = cell_cnt[b]

    local coh_x = to_f32(to_f32(avg_x - px0) * COH_W)
    local coh_y = to_f32(to_f32(avg_y - py0) * COH_W)
    local ali_x = to_f32(to_f32(avg_vx - vx0) * ALI_W)
    local ali_y = to_f32(to_f32(avg_vy - vy0) * ALI_W)
    local sep_s = cnt > 1 and to_f32(to_f32(cnt - 1) * SEP_W) or 0.0
    local sep_x = to_f32(to_f32(px0 - avg_x) * sep_s)
    local sep_y = to_f32(to_f32(py0 - avg_y) * sep_s)
    local grav_x = to_f32(to_f32(WORLD_HALF - px0) * GRAV_W)
    local grav_y = to_f32(to_f32(WORLD_HALF - py0) * GRAV_W)

    local ax = to_f32(to_f32(coh_x + ali_x) + to_f32(sep_x + grav_x))
    local ay = to_f32(to_f32(coh_y + ali_y) + to_f32(sep_y + grav_y))

    local vx = clamp_f32(to_f32(vx0 + to_f32(ax * DT)), MIN_SPEED, MAX_SPEED)
    local vy = clamp_f32(to_f32(vy0 + to_f32(ay * DT)), MIN_SPEED, MAX_SPEED)
    local px = to_f32(px0 + to_f32(vx * DT))
    local py = to_f32(py0 + to_f32(vy * DT))

    if px < 0.0 then
      px = to_f32(-px)
      vx = to_f32(-vx)
    elseif px >= WORLD_SIZE then
      px = to_f32(WORLD_BOUNCE - px)
      vx = to_f32(-vx)
    end
    if py < 0.0 then
      py = to_f32(-py)
      vy = to_f32(-vy)
    elseif py >= WORLD_SIZE then
      py = to_f32(WORLD_BOUNCE - py)
      vy = to_f32(-vy)
    end

    soa[i] = px
    soa[off_y + i] = py
    soa[off_vx + i] = vx
    soa[off_vy + i] = vy
  end
end

local function hash_swarm(soa, cell_cnt)
  local off_y = NUM_BOIDS
  local h = -2128831035
  for b = 0, GRID_BUCKETS - 1 do
    h = imul32(bxor(h, cell_cnt[b]), 16777619)
  end
  for i = 0, NUM_BOIDS - 1 do
    h = imul32(bxor(h, f32_bits(soa[i])), 16777619)
    h = imul32(bxor(h, f32_bits(soa[off_y + i])), 16777619)
  end
  return tobit(h)
end

local M = {}

function M.main(inner)
  local ticks = inner > 0 and inner or 1
  init_swarm(soa_buf)
  for _ = 1, ticks do
    step_boids_tick(soa_buf, cell_sum_buf, cell_cnt_buf)
  end
  return hash_swarm(soa_buf, cell_cnt_buf)
end

return M
