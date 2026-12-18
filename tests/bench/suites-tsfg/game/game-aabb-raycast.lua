-- SPDX-License-Identifier: MIT
-- Batch 2D AABB overlap & slab raycast stepping (1:1 mirror of game-aabb-raycast.ts)
local bit = require("bit")
local band = bit.band
local bxor = bit.bxor
local lshift = bit.lshift
local rshift = bit.rshift
local tobit = bit.tobit
local math_floor = math.floor

local NUM_BOXES = 512
local NUM_RAYS = 128
local MAX_DIST = 256.0
local BIG_T = 1000000.0
local INV_DIRS = { -2.0, -1.0, -0.5, -0.25, 0.25, 0.5, 1.0, 2.0 }

local function imul32(a, b)
  local ah = rshift(a, 16)
  local al = band(a, 0xffff)
  local bh = rshift(b, 16)
  local bl = band(b, 0xffff)
  return tobit(al * bl + lshift(band(ah * bl + al * bh, 0xffff), 16))
end

local boxes_buf = {}
for i = 1, NUM_BOXES * 4 do
  boxes_buf[i] = 0.0
end

local function init_boxes(boxes, round_seed)
  for i = 0, NUM_BOXES - 1 do
    local k = i + imul32(round_seed, 31) + 1
    local hx = bxor(imul32(k, 1664525), 0x5A3C9617)
    local hy = bxor(imul32(k, 214013), 0x3C6EF372)
    local x0 = band(rshift(hx, 16), 511) * 0.25
    local y0 = band(rshift(hy, 16), 511) * 0.25
    local w = (band(rshift(hx, 8), 31) + 4) * 0.25
    local h = (band(rshift(hy, 8), 31) + 4) * 0.25
    local base = i * 4 + 1
    boxes[base] = x0
    boxes[base + 1] = y0
    boxes[base + 2] = x0 + w
    boxes[base + 3] = y0 + h
  end
end

local function trace_ray(boxes, ox, oy, inv_dx, inv_dy)
  local best_t = BIG_T
  local best_idx = -1

  for i = 0, NUM_BOXES - 1 do
    local base = i * 4 + 1
    local tx1 = (boxes[base] - ox) * inv_dx
    local tx2 = (boxes[base + 2] - ox) * inv_dx
    local tmin_x = tx1 < tx2 and tx1 or tx2
    local tmax_x = tx1 > tx2 and tx1 or tx2

    local ty1 = (boxes[base + 1] - oy) * inv_dy
    local ty2 = (boxes[base + 3] - oy) * inv_dy
    local tmin_y = ty1 < ty2 and ty1 or ty2
    local tmax_y = ty1 > ty2 and ty1 or ty2

    local tmin = tmin_x > tmin_y and tmin_x or tmin_y
    local tmax = tmax_x < tmax_y and tmax_x or tmax_y
    local enter_t = tmin > 0.0 and tmin or 0.0

    if tmax >= enter_t and enter_t <= MAX_DIST and enter_t < best_t then
      best_t = enter_t
      best_idx = i
    end
  end
  return best_idx, best_idx >= 0 and best_t or 0.0
end

local function count_window_overlaps(boxes)
  local overlaps = 0
  for i = 0, NUM_BOXES - 1 do
    local a = i * 4 + 1
    local a_min_x = boxes[a]
    local a_min_y = boxes[a + 1]
    local a_max_x = boxes[a + 2]
    local a_max_y = boxes[a + 3]
    local limit = i + 32 < NUM_BOXES and (i + 32) or NUM_BOXES
    for j = i + 1, limit - 1 do
      local b = j * 4 + 1
      if a_min_x <= boxes[b + 2]
        and a_max_x >= boxes[b]
        and a_min_y <= boxes[b + 3]
        and a_max_y >= boxes[b + 1]
      then
        overlaps = overlaps + 1
      end
    end
  end
  return overlaps
end

local function run_raycast_round(boxes, round_idx)
  local h = -2128831035
  for r = 0, NUM_RAYS - 1 do
    local k = r + imul32(round_idx, 131) + 7
    local rx = tobit(imul32(k, 1103515245) + 12345)
    local ry = tobit(imul32(k, 69069) + 1)
    local ox = band(rshift(rx, 16), 511) * 0.25
    local oy = band(rshift(ry, 16), 511) * 0.25
    local inv_dx = INV_DIRS[band(rshift(rx, 8), 7) + 1]
    local inv_dy = INV_DIRS[band(rshift(ry, 8), 7) + 1]
    local box_idx, t_near = trace_ray(boxes, ox, oy, inv_dx, inv_dy)
    local q_dist = math_floor(t_near * 16.0)
    h = imul32(bxor(h, box_idx), 16777619)
    h = imul32(bxor(h, q_dist), 16777619)
  end
  local overlaps = count_window_overlaps(boxes)
  return imul32(bxor(h, overlaps), 16777619)
end

local M = {}

function M.main(inner)
  local rounds = inner > 0 and inner or 1
  local total_hash = -2128831035
  for r = 0, rounds - 1 do
    init_boxes(boxes_buf, r)
    local rh = run_raycast_round(boxes_buf, r)
    total_hash = imul32(bxor(total_hash, rh), 16777619)
  end
  return tobit(total_hash)
end

return M
