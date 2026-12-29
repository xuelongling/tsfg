-- SPDX-License-Identifier: MIT
local bit = require("bit")
local M = {}

local function sieve(flags, size)
  local primeCount = 0
  for i = 2, size do
    if flags[i] then
      primeCount = primeCount + 1
      local k = i + i
      while k <= size do
        flags[k] = false
        k = k + i
      end
    end
  end
  return primeCount
end

local function sieveOnce()
  local size = 5000
  local flags = {}
  for i = 1, size do
    flags[i] = true
  end
  return sieve(flags, size)
end

function M.main(inner)
  local iters = (inner and inner > 0) and inner or 1
  local total = 0
  for _ = 1, iters do
    local count = sieveOnce()
    if count ~= 669 then
      return -1
    end
    total = bit.tobit(total + count)
  end
  return bit.tobit(total)
end

return M
