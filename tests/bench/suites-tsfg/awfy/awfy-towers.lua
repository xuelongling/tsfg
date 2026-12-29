-- SPDX-License-Identifier: MIT
local bit = require("bit")
local M = {}

local TowersDisk = {}
TowersDisk.__index = TowersDisk

function TowersDisk.new(size)
  return setmetatable({ size = size, next = nil }, TowersDisk)
end

local Towers = {}
Towers.__index = Towers

function Towers.new()
  return setmetatable({ piles = nil, movesDone = 0 }, Towers)
end

function Towers:pushDisk(disk, pile)
  local top = self.piles[pile]
  if top ~= nil and disk.size >= top.size then
    self.movesDone = -1
    return
  end
  disk.next = top
  self.piles[pile] = disk
end

function Towers:popDiskFrom(pile)
  local top = self.piles[pile]
  if top == nil then
    self.movesDone = -1
    return nil
  end
  self.piles[pile] = top.next
  top.next = nil
  return top
end

function Towers:moveTopDisk(fromPile, toPile)
  local d = self:popDiskFrom(fromPile)
  if d ~= nil then
    self:pushDisk(d, toPile)
  end
  self.movesDone = self.movesDone + 1
end

function Towers:buildTowerAt(pile, disks)
  for i = disks, 0, -1 do
    self:pushDisk(TowersDisk.new(i), pile)
  end
end

function Towers:moveDisks(disks, fromPile, toPile)
  if disks == 1 then
    self:moveTopDisk(fromPile, toPile)
  else
    local otherPile = (6 - fromPile) - toPile
    self:moveDisks(disks - 1, fromPile, otherPile)
    self:moveTopDisk(fromPile, toPile)
    self:moveDisks(disks - 1, otherPile, toPile)
  end
end

function Towers:benchmark()
  self.piles = { nil, nil, nil }
  self:buildTowerAt(1, 13)
  self.movesDone = 0
  self:moveDisks(13, 1, 2)
  return self.movesDone
end

function M.main(inner)
  local iters = (inner and inner > 0) and inner or 1
  local bench = Towers.new()
  local total = 0
  for _ = 1, iters do
    local moves = bench:benchmark()
    if moves ~= 8191 then
      return -1
    end
    total = bit.tobit(total + moves)
  end
  return bit.tobit(total)
end

return M
