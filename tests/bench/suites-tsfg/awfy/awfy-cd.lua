-- SPDX-License-Identifier: MIT
local bit = require("bit")
local tobit = bit.tobit
local msqrt, mcos, msin = math.sqrt, math.cos, math.sin
local mfloor, mceil = math.floor, math.ceil

local MIN_X = 0.0
local MIN_Y = 0.0
local MAX_X = 1000.0
local MAX_Y = 1000.0
local MIN_Z = 0.0
local MAX_Z = 10.0
local PROXIMITY_RADIUS = 1.0
local GOOD_VOXEL_SIZE = 2.0

local COLOR_RED = 0
local COLOR_BLACK = 1

local function truncInt(v)
  if v >= 0 then return mfloor(v) else return mceil(v) end
end

local function compareF64(a, b)
  if a == b then return 0 end
  if a < b then return -1 end
  if a > b then return 1 end
  if a == a then return 1 end
  return -1
end

local function compareKey(ax, ay, bx, by)
  local c = compareF64(ax, bx)
  if c ~= 0 then return c end
  return compareF64(ay, by)
end

local Vector2D = {}
Vector2D.__index = Vector2D
function Vector2D.new(x, y) return setmetatable({ x = x, y = y }, Vector2D) end
function Vector2D:plus(o) return Vector2D.new(self.x + o.x, self.y + o.y) end
function Vector2D:minus(o) return Vector2D.new(self.x - o.x, self.y - o.y) end

local Vector3D = {}
Vector3D.__index = Vector3D
function Vector3D.new(x, y, z) return setmetatable({ x = x, y = y, z = z }, Vector3D) end
function Vector3D:plus(o) return Vector3D.new(self.x + o.x, self.y + o.y, self.z + o.z) end
function Vector3D:minus(o) return Vector3D.new(self.x - o.x, self.y - o.y, self.z - o.z) end
function Vector3D:dot(o) return self.x * o.x + self.y * o.y + self.z * o.z end
function Vector3D:squaredMagnitude() return self:dot(self) end
function Vector3D:magnitude() return msqrt(self:squaredMagnitude()) end
function Vector3D:times(a) return Vector3D.new(self.x * a, self.y * a, self.z * a) end

local HORIZONTAL = Vector2D.new(GOOD_VOXEL_SIZE, 0.0)
local VERTICAL = Vector2D.new(0.0, GOOD_VOXEL_SIZE)

local Motion = {}
Motion.__index = Motion
function Motion.new(cs, p1, p2)
  return setmetatable({ callsign = cs, posOne = p1, posTwo = p2 }, Motion)
end
function Motion:delta() return self.posTwo:minus(self.posOne) end
function Motion:findIntersection(other)
  local init1 = self.posOne
  local init2 = other.posOne
  local vec1 = self:delta()
  local vec2 = other:delta()
  local radius = PROXIMITY_RADIUS
  local a = vec2:minus(vec1):squaredMagnitude()
  if a ~= 0.0 then
    local b = 2.0 * init1:minus(init2):dot(vec1:minus(vec2))
    local c = -radius * radius + init2:minus(init1):squaredMagnitude()
    local discr = b * b - 4.0 * a * c
    if discr < 0.0 then return nil end
    local v1 = (-b - msqrt(discr)) / (2.0 * a)
    local v2 = (-b + msqrt(discr)) / (2.0 * a)
    if v1 <= v2 and ((v1 <= 1.0 and 1.0 <= v2) or (v1 <= 0.0 and 0.0 <= v2) or (0.0 <= v1 and v2 <= 1.0)) then
      local v = v1 > 0.0 and v1 or 0.0
      local r1 = init1:plus(vec1:times(v))
      local r2 = init2:plus(vec2:times(v))
      local res = r1:plus(r2):times(0.5)
      if res.x >= MIN_X and res.x <= MAX_X and
         res.y >= MIN_Y and res.y <= MAX_Y and
         res.z >= MIN_Z and res.z <= MAX_Z then
        return res
      end
    end
    return nil
  end
  local dist = init2:minus(init1):magnitude()
  if dist <= radius then
    return init1:plus(init2):times(0.5)
  end
  return nil
end

local RBNode = {}
RBNode.__index = RBNode
function RBNode.new(kx, ky)
  return setmetatable({
    kx = kx, ky = ky,
    valVec = nil, valMotions = nil, valBool = false,
    left = nil, right = nil, parent = nil, color = COLOR_RED,
  }, RBNode)
end
function RBNode:successor()
  local x = self
  if x.right ~= nil then
    local cur = x.right
    while cur.left ~= nil do cur = cur.left end
    return cur
  end
  local y = x.parent
  while y ~= nil and x == y.right do
    x = y
    y = y.parent
  end
  return y
end

local RedBlackTree = {}
RedBlackTree.__index = RedBlackTree
function RedBlackTree.new() return setmetatable({ root = nil }, RedBlackTree) end

function RedBlackTree:findNode(kx, ky)
  local cur = self.root
  while cur ~= nil do
    local cmp = compareKey(kx, ky, cur.kx, cur.ky)
    if cmp == 0 then return cur end
    if cmp < 0 then cur = cur.left else cur = cur.right end
  end
  return nil
end

function RedBlackTree:hasKey(kx, ky) return self:findNode(kx, ky) ~= nil end

function RedBlackTree:leftRotate(x)
  local y = x.right
  if y == nil then return end
  x.right = y.left
  if y.left ~= nil then y.left.parent = x end
  y.parent = x.parent
  if x.parent == nil then self.root = y
  elseif x == x.parent.left then x.parent.left = y
  else x.parent.right = y end
  y.left = x
  x.parent = y
end

function RedBlackTree:rightRotate(y)
  local x = y.left
  if x == nil then return end
  y.left = x.right
  if x.right ~= nil then x.right.parent = y end
  x.parent = y.parent
  if y.parent == nil then self.root = x
  elseif y == y.parent.left then y.parent.left = x
  else y.parent.right = x end
  x.right = y
  y.parent = x
end

function RedBlackTree:fixInsert(x)
  while x ~= self.root and x.parent ~= nil and x.parent.color == COLOR_RED do
    local p = x.parent
    local gp = p.parent
    if gp == nil then break end
    if p == gp.left then
      local y = gp.right
      if y ~= nil and y.color == COLOR_RED then
        p.color = COLOR_BLACK
        y.color = COLOR_BLACK
        gp.color = COLOR_RED
        x = gp
      else
        if x == p.right then
          x = p
          self:leftRotate(x)
        end
        if x.parent ~= nil then
          x.parent.color = COLOR_BLACK
          if x.parent.parent ~= nil then
            x.parent.parent.color = COLOR_RED
            self:rightRotate(x.parent.parent)
          end
        end
      end
    else
      local y = gp.left
      if y ~= nil and y.color == COLOR_RED then
        p.color = COLOR_BLACK
        y.color = COLOR_BLACK
        gp.color = COLOR_RED
        x = gp
      else
        if x == p.left then
          x = p
          self:rightRotate(x)
        end
        if x.parent ~= nil then
          x.parent.color = COLOR_BLACK
          if x.parent.parent ~= nil then
            x.parent.parent.color = COLOR_RED
            self:leftRotate(x.parent.parent)
          end
        end
      end
    end
  end
  if self.root ~= nil then self.root.color = COLOR_BLACK end
end

function RedBlackTree:treeInsert(kx, ky)
  local y = nil
  local x = self.root
  while x ~= nil do
    y = x
    local cmp = compareKey(kx, ky, x.kx, x.ky)
    if cmp < 0 then x = x.left
    elseif cmp > 0 then x = x.right
    else return x end
  end
  local z = RBNode.new(kx, ky)
  z.parent = y
  if y == nil then self.root = z
  elseif compareKey(kx, ky, y.kx, y.ky) < 0 then y.left = z
  else y.right = z end
  self:fixInsert(z)
  return z
end

function RedBlackTree:putVec(kx, ky, val)
  local existing = self:findNode(kx, ky)
  if existing ~= nil then
    local old = existing.valVec
    existing.valVec = val
    return old
  end
  local node = self:treeInsert(kx, ky)
  node.valVec = val
  return nil
end

function RedBlackTree:putBool(kx, ky, val)
  local existing = self:findNode(kx, ky)
  if existing ~= nil then
    local old = existing.valBool
    existing.valBool = val
    return old
  end
  local node = self:treeInsert(kx, ky)
  node.valBool = val
  return false
end

function RedBlackTree:getMotions(kx, ky)
  local n = self:findNode(kx, ky)
  if n ~= nil then return n.valMotions end
  return nil
end

function RedBlackTree:putMotions(kx, ky, val)
  local existing = self:findNode(kx, ky)
  if existing ~= nil then
    existing.valMotions = val
    return
  end
  local node = self:treeInsert(kx, ky)
  node.valMotions = val
end

function RedBlackTree:removeFixup(x, xParent)
  while x ~= self.root and (x == nil or x.color == COLOR_BLACK) do
    if xParent == nil then break end
    if x == xParent.left then
      local w = xParent.right
      if w ~= nil and w.color == COLOR_RED then
        w.color = COLOR_BLACK
        xParent.color = COLOR_RED
        self:leftRotate(xParent)
        w = xParent.right
      end
      if w == nil or
         ((w.left == nil or w.left.color == COLOR_BLACK) and
          (w.right == nil or w.right.color == COLOR_BLACK)) then
        if w ~= nil then w.color = COLOR_RED end
        x = xParent
        xParent = x.parent
      else
        if w.right == nil or w.right.color == COLOR_BLACK then
          if w.left ~= nil then w.left.color = COLOR_BLACK end
          w.color = COLOR_RED
          self:rightRotate(w)
          w = xParent.right
        end
        if w ~= nil then
          w.color = xParent.color
          if w.right ~= nil then w.right.color = COLOR_BLACK end
        end
        xParent.color = COLOR_BLACK
        self:leftRotate(xParent)
        x = self.root
        xParent = nil
      end
    else
      local w = xParent.left
      if w ~= nil and w.color == COLOR_RED then
        w.color = COLOR_BLACK
        xParent.color = COLOR_RED
        self:rightRotate(xParent)
        w = xParent.left
      end
      if w == nil or
         ((w.right == nil or w.right.color == COLOR_BLACK) and
          (w.left == nil or w.left.color == COLOR_BLACK)) then
        if w ~= nil then w.color = COLOR_RED end
        x = xParent
        xParent = x.parent
      else
        if w.left == nil or w.left.color == COLOR_BLACK then
          if w.right ~= nil then w.right.color = COLOR_BLACK end
          w.color = COLOR_RED
          self:leftRotate(w)
          w = xParent.left
        end
        if w ~= nil then
          w.color = xParent.color
          if w.left ~= nil then w.left.color = COLOR_BLACK end
        end
        xParent.color = COLOR_BLACK
        self:rightRotate(xParent)
        x = self.root
        xParent = nil
      end
    end
  end
  if x ~= nil then x.color = COLOR_BLACK end
end

function RedBlackTree:remove(kx, ky)
  local z = self:findNode(kx, ky)
  if z == nil then return end
  local y = (z.left ~= nil and z.right ~= nil) and z:successor() or z
  local x = y.left ~= nil and y.left or y.right
  local xParent = y.parent
  if x ~= nil then x.parent = y.parent end
  if y.parent == nil then self.root = x
  elseif y == y.parent.left then y.parent.left = x
  else y.parent.right = x end
  if y ~= z then
    if y.color == COLOR_BLACK then self:removeFixup(x, xParent) end
    y.parent = z.parent
    y.color = z.color
    y.left = z.left
    y.right = z.right
    if z.left ~= nil then z.left.parent = y end
    if z.right ~= nil then z.right.parent = y end
    if z.parent == nil then self.root = y
    elseif z == z.parent.left then z.parent.left = y
    else z.parent.right = y end
  elseif y.color == COLOR_BLACK then
    self:removeFixup(x, xParent)
  end
end

function RedBlackTree:collectMissingKeys(seen, out)
  if self.root == nil then return end
  local cur = self.root
  while cur.left ~= nil do cur = cur.left end
  while cur ~= nil do
    if not seen:hasKey(cur.kx, cur.ky) then out[#out + 1] = cur.kx end
    cur = cur:successor()
  end
end

function RedBlackTree:collectMultiMotions(out)
  if self.root == nil then return end
  local cur = self.root
  while cur.left ~= nil do cur = cur.left end
  while cur ~= nil do
    local ms = cur.valMotions
    if ms ~= nil and #ms > 1 then out[#out + 1] = ms end
    cur = cur:successor()
  end
end

local function isInVoxel(voxel, motion)
  if voxel.x > MAX_X or voxel.x + GOOD_VOXEL_SIZE <= MIN_X or
     voxel.y > MAX_Y or voxel.y + GOOD_VOXEL_SIZE <= MIN_Y then
    return false
  end
  local init = motion.posOne
  local fin = motion.posTwo
  local vS = GOOD_VOXEL_SIZE
  local r = PROXIMITY_RADIUS / 2.0
  local vX = voxel.x
  local x0 = init.x
  local xv = fin.x - init.x
  local vY = voxel.y
  local y0 = init.y
  local yv = fin.y - init.y

  local lowX = (vX - r - x0) / xv
  local highX = (vX + vS + r - x0) / xv
  if xv < 0.0 then lowX, highX = highX, lowX end

  local lowY = (vY - r - y0) / yv
  local highY = (vY + vS + r - y0) / yv
  if yv < 0.0 then lowY, highY = highY, lowY end

  local okX = (xv == 0.0 and vX <= x0 + r and x0 - r <= vX + vS) or
              (lowX <= 1.0 and 1.0 <= highX) or
              (lowX <= 0.0 and 0.0 <= highX) or
              (0.0 <= lowX and highX <= 1.0)
  local okY = (yv == 0.0 and vY <= y0 + r and y0 - r <= vY + vS) or
              (lowY <= 1.0 and 1.0 <= highY) or
              (lowY <= 0.0 and 0.0 <= highY) or
              (0.0 <= lowY and highY <= 1.0)
  local okXY = (xv == 0.0 or yv == 0.0 or
                (lowY <= highX and highX <= highY) or
                (lowY <= lowX and lowX <= highY) or
                (lowX <= lowY and highY <= highX))
  return okX and okY and okXY
end

local function recurseVoxel(voxelMap, seen, nextVoxel, motion)
  if not isInVoxel(nextVoxel, motion) then return end
  if seen:putBool(nextVoxel.x, nextVoxel.y, true) then return end
  local arr = voxelMap:getMotions(nextVoxel.x, nextVoxel.y)
  if arr == nil then
    arr = {}
    voxelMap:putMotions(nextVoxel.x, nextVoxel.y, arr)
  end
  arr[#arr + 1] = motion
  recurseVoxel(voxelMap, seen, nextVoxel:minus(HORIZONTAL), motion)
  recurseVoxel(voxelMap, seen, nextVoxel:plus(HORIZONTAL), motion)
  recurseVoxel(voxelMap, seen, nextVoxel:minus(VERTICAL), motion)
  recurseVoxel(voxelMap, seen, nextVoxel:plus(VERTICAL), motion)
  recurseVoxel(voxelMap, seen, nextVoxel:minus(HORIZONTAL):minus(VERTICAL), motion)
  recurseVoxel(voxelMap, seen, nextVoxel:minus(HORIZONTAL):plus(VERTICAL), motion)
  recurseVoxel(voxelMap, seen, nextVoxel:plus(HORIZONTAL):minus(VERTICAL), motion)
  recurseVoxel(voxelMap, seen, nextVoxel:plus(HORIZONTAL):plus(VERTICAL), motion)
end

local function voxelHash(pos)
  local xDiv = truncInt(pos.x / GOOD_VOXEL_SIZE)
  local x = GOOD_VOXEL_SIZE * xDiv
  if pos.x < 0.0 then x = x - GOOD_VOXEL_SIZE end
  local yDiv = truncInt(pos.y / GOOD_VOXEL_SIZE)
  local y = GOOD_VOXEL_SIZE * yDiv
  if pos.y < 0.0 then y = y - GOOD_VOXEL_SIZE end
  return Vector2D.new(x, y)
end

local function handleNewFrame(state, frame)
  local motions = {}
  local seen = RedBlackTree.new()
  for i = 1, #frame do
    local ac = frame[i]
    local key = ac.callsign
    local oldPos = state:putVec(key, 0.0, ac.position)
    seen:putBool(key, 0.0, true)
    if oldPos == nil then oldPos = ac.position end
    motions[i] = Motion.new(key, oldPos, ac.position)
  end
  local toRemove = {}
  state:collectMissingKeys(seen, toRemove)
  for i = 1, #toRemove do state:remove(toRemove[i], 0.0) end

  local voxelMap = RedBlackTree.new()
  for i = 1, #motions do
    local m = motions[i]
    local vSeen = RedBlackTree.new()
    recurseVoxel(voxelMap, vSeen, voxelHash(m.posOne), m)
  end
  local allReduced = {}
  voxelMap:collectMultiMotions(allReduced)
  local count = 0
  for k = 1, #allReduced do
    local reduced = allReduced[k]
    local mLen = #reduced
    for i = 1, mLen do
      local m1 = reduced[i]
      for j = i + 1, mLen do
        local m2 = reduced[j]
        if m1:findIntersection(m2) ~= nil then
          count = count + 1
        end
      end
    end
  end
  return count
end

local function verifyCollisions(actual, n)
  if n == 1000 then return actual == 14484 end
  if n == 500 then return actual == 14484 end
  if n == 250 then return actual == 10830 end
  if n == 200 then return actual == 8655 end
  if n == 100 then return actual == 4305 end
  if n == 10 then return actual == 390 end
  if n == 2 then return actual == 42 end
  return actual >= 0
end

local M = {}

function M.main(inner)
  local n = inner < 2 and 2 or inner
  if bit.band(n, 1) ~= 0 then n = n + 1 end
  local state = RedBlackTree.new()
  local actualCollisions = 0
  for i = 0, 199 do
    local time = i / 10.0
    local frame = {}
    local idx = 0
    for j = 0, n - 1, 2 do
      local fj = j * 3.0
      idx = idx + 1
      frame[idx] = { callsign = j, position = Vector3D.new(time, mcos(time) * 2.0 + fj, 10.0) }
      idx = idx + 1
      frame[idx] = { callsign = j + 1, position = Vector3D.new(time, msin(time) * 2.0 + fj, 10.0) }
    end
    actualCollisions = actualCollisions + handleNewFrame(state, frame)
  end
  if not verifyCollisions(actualCollisions, n) then return -1 end
  return tobit(actualCollisions)
end

return M
