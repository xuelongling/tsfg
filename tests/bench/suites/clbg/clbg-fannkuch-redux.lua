-- SPDX-License-Identifier: MIT
-- Computer Language Benchmarks Game: fannkuch-redux (1:1 mirror of clbg-fannkuch-redux.ts)
local bit = require("bit")
local band = bit.band
local rshift = bit.rshift
local tobit = bit.tobit

local M = {}

function M.main(inner)
  local n = inner > 0 and inner or 1
  local perm, perm1, count = {}, {}, {}
  for i = 1, n do
    perm[i] = 0
    perm1[i] = i
    count[i] = 0
  end

  local max_flips = 0
  local perm_count = 0
  local checksum = 0
  local r = n

  while true do
    while r ~= 1 do
      count[r] = r
      r = r - 1
    end

    for i = 1, n do
      perm[i] = perm1[i]
    end

    local flips = 0
    local k = perm[1]
    while k ~= 1 do
      local k2 = rshift(k, 1)
      local k1 = k + 1
      for i = 1, k2 do
        local j = k1 - i
        local tmp = perm[i]
        perm[i] = perm[j]
        perm[j] = tmp
      end
      flips = flips + 1
      k = perm[1]
    end

    if flips > max_flips then
      max_flips = flips
    end
    if band(perm_count, 1) == 0 then
      checksum = checksum + flips
    else
      checksum = checksum - flips
    end

    local done = false
    while true do
      if r == n then
        done = true
        break
      end
      local perm0 = perm1[1]
      for i = 1, r do
        perm1[i] = perm1[i + 1]
      end
      perm1[r + 1] = perm0
      local c = count[r + 1] - 1
      count[r + 1] = c
      if c > 0 then
        break
      end
      r = r + 1
    end
    if done then
      break
    end
    perm_count = perm_count + 1
  end

  return tobit(checksum * 1000 + max_flips)
end

return M
