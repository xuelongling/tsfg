-- SPDX-License-Identifier: MIT
-- 128x128 obstacle grid binary-heap A* pathfinding (1:1 mirror of game-grid-astar.ts)
local bit = require("bit")
local band = bit.band
local bor = bit.bor
local bxor = bit.bxor
local lshift = bit.lshift
local rshift = bit.rshift
local tobit = bit.tobit

local GRID_W = 128
local GRID_H = 128
local GRID_N = 16384
local INF_COST = 1000000000

local function imul32(a, b)
  local ah = rshift(a, 16)
  local al = band(a, 0xffff)
  local bh = rshift(b, 16)
  local bl = band(b, 0xffff)
  return tobit(al * bl + lshift(band(ah * bl + al * bh, 0xffff), 16))
end

local terrain = {}
local g_score = {}
local g_stamp = {}
local closed_stamp = {}
local heap_key = {}
local heap_node = {}
for i = 1, GRID_N do
  terrain[i] = 10
  g_score[i] = INF_COST
  g_stamp[i] = 0
  closed_stamp[i] = 0
  heap_key[i] = 0
  heap_node[i] = 0
end

local function build_obstacle_map()
  for y = 0, GRID_H - 1 do
    local row = lshift(y, 7)
    for x = 0, GRID_W - 1 do
      local idx = bor(row, x)
      local cost = 10
      local h = bxor(imul32(idx + 17, 1664525), imul32(y + 31, -2048144777))
      local r = band(rshift(h, 16), 31)
      if r < 6 then
        cost = 0
      elseif r < 12 then
        cost = 15
      elseif r < 16 then
        cost = 20
      end
      if (x == 32 or x == 64 or x == 96) and band(y, 15) ~= 7 and band(y, 15) ~= 8 then
        cost = 0
      end
      if (y == 40 or y == 88) and band(x, 15) ~= 5 and band(x, 15) ~= 6 then
        cost = 0
      end
      if x == 0 or y == 0 or x == GRID_W - 1 or y == GRID_H - 1 then
        cost = 10
      end
      terrain[idx + 1] = cost
    end
  end
end

local function astar_query(sx, sy, gx, gy, stamp)
  local start_idx = bor(lshift(sy, 7), sx)
  local goal_idx = bor(lshift(gy, 7), gx)
  if start_idx == goal_idx then
    return 0
  end

  local dx0 = sx - gx
  if dx0 < 0 then dx0 = -dx0 end
  local dy0 = sy - gy
  if dy0 < 0 then dy0 = -dy0 end
  local start_h = (dx0 + dy0) * 10

  g_stamp[start_idx + 1] = stamp
  g_score[start_idx + 1] = 0
  heap_key[1] = bor(lshift(start_h, 14), start_idx)
  heap_node[1] = start_idx
  local heap_size = 1

  local expanded = 0
  local found_cost = -1

  while heap_size > 0 do
    local cur = heap_node[1]
    heap_size = heap_size - 1
    if heap_size > 0 then
      local last_key = heap_key[heap_size + 1]
      local last_node = heap_node[heap_size + 1]
      local pos = 1
      while true do
        local left = pos * 2
        if left > heap_size then break end
        local smallest = left
        local right = left + 1
        if right <= heap_size and heap_key[right] < heap_key[left] then
          smallest = right
        end
        if heap_key[smallest] >= last_key then break end
        heap_key[pos] = heap_key[smallest]
        heap_node[pos] = heap_node[smallest]
        pos = smallest
      end
      heap_key[pos] = last_key
      heap_node[pos] = last_node
    end

    if closed_stamp[cur + 1] ~= stamp then
      closed_stamp[cur + 1] = stamp
      expanded = expanded + 1

      if cur == goal_idx then
        found_cost = g_score[cur + 1]
        break
      end

      local cur_g = g_score[cur + 1]
      local cx = band(cur, 127)
      local cy = rshift(cur, 7)

      for dir = 0, 3 do
        local nx, ny = cx, cy
        if dir == 0 then nx = cx + 1
        elseif dir == 1 then nx = cx - 1
        elseif dir == 2 then ny = cy + 1
        else ny = cy - 1 end

        if nx >= 0 and nx < GRID_W and ny >= 0 and ny < GRID_H then
          local n_idx = bor(lshift(ny, 7), nx)
          local step_cost = terrain[n_idx + 1]
          if step_cost ~= 0 and closed_stamp[n_idx + 1] ~= stamp then
            local ng = cur_g + step_cost
            local prev_g = g_stamp[n_idx + 1] == stamp and g_score[n_idx + 1] or INF_COST
            if ng < prev_g then
              g_stamp[n_idx + 1] = stamp
              g_score[n_idx + 1] = ng
              local dx = nx - gx
              if dx < 0 then dx = -dx end
              local dy = ny - gy
              if dy < 0 then dy = -dy end
              local h_cost = (dx + dy) * 10
              local f_key = bor(lshift(ng + h_cost, 14), n_idx)

              heap_size = heap_size + 1
              local pos = heap_size
              while pos > 1 do
                local parent = rshift(pos, 1)
                if heap_key[parent] <= f_key then break end
                heap_key[pos] = heap_key[parent]
                heap_node[pos] = heap_node[parent]
                pos = parent
              end
              heap_key[pos] = f_key
              heap_node[pos] = n_idx
            end
          end
        end
      end
    end
  end

  return tobit(bxor(imul32(found_cost, 131), expanded))
end

local M = {}

function M.main(inner)
  local queries = inner > 0 and inner or 1
  build_obstacle_map()
  for i = 1, GRID_N do
    g_stamp[i] = 0
    closed_stamp[i] = 0
  end

  local hash = -2128831035
  for q = 0, queries - 1 do
    local sx = 2 + band(q * 19, 63)
    local sy = 2 + band(q * 29, 63)
    local gx = 64 + band(q * 23 + 11, 61)
    local gy = 64 + band(q * 37 + 7, 61)
    local open_s = terrain[bor(lshift(sy, 7), sx) + 1] ~= 0 and sx or 0
    local open_g = terrain[bor(lshift(gy, 7), gx) + 1] ~= 0 and gx or 127
    local res = astar_query(open_s, sy, open_g, gy, q + 1)
    hash = imul32(bxor(hash, res), 16777619)
  end
  return tobit(hash)
end

return M
