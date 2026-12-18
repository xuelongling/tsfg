-- SPDX-License-Identifier: MIT
local bit = require("bit")
local M = {}

local Element = {}
Element.__index = Element

function Element.new(v)
  return setmetatable({ val = v, next = nil }, Element)
end

function Element:length()
  if self.next == nil then
    return 1
  end
  return 1 + self.next:length()
end

local function makeList(length)
  if length == 0 then
    return nil
  end
  local e = Element.new(length)
  e.next = makeList(length - 1)
  return e
end

local function isShorterThan(x, y)
  local xTail = x
  local yTail = y
  while yTail ~= nil do
    if xTail == nil then
      return true
    end
    xTail = xTail.next
    yTail = yTail.next
  end
  return false
end

local function tail(x, y, z)
  if isShorterThan(y, x) then
    local xn = x ~= nil and x.next or nil
    local yn = y ~= nil and y.next or nil
    local zn = z ~= nil and z.next or nil
    return tail(
      tail(xn, y, z),
      tail(yn, z, x),
      tail(zn, x, y)
    )
  end
  return z
end

local function listOnce()
  local result = tail(
    makeList(15),
    makeList(10),
    makeList(6)
  )
  if result == nil then
    return -1
  end
  return result:length()
end

function M.main(inner)
  local iters = (inner and inner > 0) and inner or 1
  local total = 0
  for _ = 1, iters do
    local len = listOnce()
    if len ~= 10 then
      return -1
    end
    total = bit.tobit(total + len)
  end
  return bit.tobit(total)
end

return M
