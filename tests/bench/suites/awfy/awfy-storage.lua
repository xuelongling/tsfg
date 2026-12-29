-- SPDX-License-Identifier: MIT
local bit = require("bit")
local M = {}

local Random = {}
Random.__index = Random

function Random.new()
  return setmetatable({ seed = 74755 }, Random)
end

function Random:next()
  self.seed = bit.band(self.seed * 1309 + 13849, 65535)
  return self.seed
end

local Storage = {}
Storage.__index = Storage

function Storage.new()
  return setmetatable({ count = 0 }, Storage)
end

function Storage:buildTreeDepth(depth, random)
  self.count = self.count + 1
  if depth == 1 then
    local len = (random:next() % 10) + 1
    local arr = {}
    for i = 1, len do
      arr[i] = false
    end
    return arr
  end
  local arr = {}
  for i = 1, 4 do
    arr[i] = self:buildTreeDepth(depth - 1, random)
  end
  return arr
end

function Storage:benchmark()
  local random = Random.new()
  self.count = 0
  local root = self:buildTreeDepth(7, random)
  if #root ~= 4 then
    return -1
  end
  return self.count
end

function M.main(inner)
  local iters = (inner and inner > 0) and inner or 1
  local bench = Storage.new()
  local total = 0
  for _ = 1, iters do
    local count = bench:benchmark()
    if count ~= 5461 then
      return -1
    end
    total = bit.tobit(total + count)
  end
  return bit.tobit(total)
end

return M
