-- SPDX-License-Identifier: MIT
-- Computer Language Benchmarks Game: spectral-norm (1:1 mirror of clbg-spectral-norm.ts)
local bit = require("bit")
local math_sqrt = math.sqrt
local math_floor = math.floor
local rshift = bit.rshift
local tobit = bit.tobit

local function eval_a(i, j)
  local ij = i + j
  return 1.0 / (rshift(ij * (ij + 1), 1) + i + 1)
end

local function multiply_av(n, v, av)
  for i = 1, n do
    local sum = 0.0
    local i0 = i - 1
    for j = 1, n do
      sum = sum + eval_a(i0, j - 1) * v[j]
    end
    av[i] = sum
  end
end

local function multiply_atv(n, v, atv)
  for i = 1, n do
    local sum = 0.0
    local i0 = i - 1
    for j = 1, n do
      sum = sum + eval_a(j - 1, i0) * v[j]
    end
    atv[i] = sum
  end
end

local function multiply_atav(n, v, tmp, atav)
  multiply_av(n, v, tmp)
  multiply_atv(n, tmp, atav)
end

local M = {}

function M.main(inner)
  local n = inner > 0 and inner or 1
  local u, v, tmp = {}, {}, {}
  for i = 1, n do
    u[i] = 1.0
    v[i] = 0.0
    tmp[i] = 0.0
  end
  for _ = 1, 10 do
    multiply_atav(n, u, tmp, v)
    multiply_atav(n, v, tmp, u)
  end
  local vBv, vv = 0.0, 0.0
  for i = 1, n do
    local vi = v[i]
    vBv = vBv + u[i] * vi
    vv = vv + vi * vi
  end
  local eigen = math_sqrt(vBv / vv)
  return tobit(math_floor(eigen * 100000000.0 + 0.5))
end

return M
