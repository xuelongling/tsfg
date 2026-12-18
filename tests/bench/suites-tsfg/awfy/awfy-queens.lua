-- SPDX-License-Identifier: MIT
local bit = require("bit")
local M = {}

local Queens = {}
Queens.__index = Queens

function Queens.new()
  return setmetatable({
    freeMaxs = nil,
    freeRows = nil,
    freeMins = nil,
    queenRows = nil,
  }, Queens)
end

function Queens:getRowColumn(r, c)
  return self.freeRows[r + 1] and self.freeMaxs[c + r + 1] and self.freeMins[c - r + 8]
end

function Queens:setRowColumn(r, c, v)
  self.freeRows[r + 1] = v
  self.freeMaxs[c + r + 1] = v
  self.freeMins[c - r + 8] = v
end

function Queens:placeQueen(c)
  for r = 0, 7 do
    if self:getRowColumn(r, c) then
      self.queenRows[r + 1] = c
      self:setRowColumn(r, c, false)

      if c == 7 then
        return true
      end
      if self:placeQueen(c + 1) then
        return true
      end
      self:setRowColumn(r, c, true)
    end
  end
  return false
end

function Queens:queens()
  local freeRows = {}
  for i = 1, 8 do freeRows[i] = true end
  local freeMaxs = {}
  for i = 1, 16 do freeMaxs[i] = true end
  local freeMins = {}
  for i = 1, 16 do freeMins[i] = true end
  local queenRows = {}
  for i = 1, 8 do queenRows[i] = -1 end

  self.freeRows = freeRows
  self.freeMaxs = freeMaxs
  self.freeMins = freeMins
  self.queenRows = queenRows
  return self:placeQueen(0)
end

function Queens:benchmark()
  local result = true
  for _ = 1, 10 do
    result = result and self:queens()
  end
  return result
end

function M.main(inner)
  local iters = (inner and inner > 0) and inner or 1
  local bench = Queens.new()
  local total = 0
  for _ = 1, iters do
    if not bench:benchmark() then
      return -1
    end
    total = bit.tobit(total + 1)
  end
  return bit.tobit(total)
end

return M
