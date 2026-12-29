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

local Ball = {}
Ball.__index = Ball

function Ball.new(random)
  local x = random:next() % 500
  local y = random:next() % 500
  local xVel = (random:next() % 300) - 150
  local yVel = (random:next() % 300) - 150
  return setmetatable({ x = x, y = y, xVel = xVel, yVel = yVel }, Ball)
end

function Ball:bounce()
  local xLimit = 500
  local yLimit = 500
  local bounced = false

  self.x = self.x + self.xVel
  self.y = self.y + self.yVel

  if self.x > xLimit then
    self.x = xLimit
    if self.xVel > 0 then self.xVel = -self.xVel end
    bounced = true
  end
  if self.x < 0 then
    self.x = 0
    if self.xVel < 0 then self.xVel = -self.xVel end
    bounced = true
  end
  if self.y > yLimit then
    self.y = yLimit
    if self.yVel > 0 then self.yVel = -self.yVel end
    bounced = true
  end
  if self.y < 0 then
    self.y = 0
    if self.yVel < 0 then self.yVel = -self.yVel end
    bounced = true
  end
  return bounced
end

local function bounceOnce()
  local random = Random.new()
  local ballCount = 100
  local bounces = 0
  local balls = {}

  for i = 1, ballCount do
    balls[i] = Ball.new(random)
  end

  for _ = 1, 50 do
    for j = 1, ballCount do
      if balls[j]:bounce() then
        bounces = bounces + 1
      end
    end
  end
  return bounces
end

function M.main(inner)
  local iters = (inner and inner > 0) and inner or 1
  local total = 0
  for _ = 1, iters do
    local bounces = bounceOnce()
    if bounces ~= 1331 then
      return -1
    end
    total = bit.tobit(total + bounces)
  end
  return bit.tobit(total)
end

return M
