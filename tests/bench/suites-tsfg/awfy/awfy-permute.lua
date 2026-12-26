-- SPDX-License-Identifier: MIT
local bit = require("bit")
local M = {}

local Permute = {}
Permute.__index = Permute

function Permute.new()
  return setmetatable({ count = 0, v = nil }, Permute)
end

function Permute:swap(i, j)
  local v = self.v
  local tmp = v[i]
  v[i] = v[j]
  v[j] = tmp
end

function Permute:permute(n)
  self.count = self.count + 1
  if n ~= 0 then
    local n1 = n - 1
    self:permute(n1)
    for i = n1, 0, -1 do
      self:swap(n1 + 1, i + 1)
      self:permute(n1)
      self:swap(n1 + 1, i + 1)
    end
  end
end

function Permute:benchmark()
  self.count = 0
  self.v = { 0, 0, 0, 0, 0, 0 }
  self:permute(6)
  return self.count
end

function M.main(inner)
  local iters = (inner and inner > 0) and inner or 1
  local bench = Permute.new()
  local total = 0
  for _ = 1, iters do
    local count = bench:benchmark()
    if count ~= 8660 then
      return -1
    end
    total = bit.tobit(total + count)
  end
  return bit.tobit(total)
end

return M
