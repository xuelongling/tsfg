-- SPDX-License-Identifier: MIT
local bit = require("bit")
local tobit = bit.tobit

local SYM_ABSOLUTE_STRONGEST = 0
local SYM_REQUIRED = 1
local SYM_STRONG_PREFERRED = 2
local SYM_PREFERRED = 3
local SYM_STRONG_DEFAULT = 4
local SYM_DEFAULT = 5
local SYM_WEAK_DEFAULT = 6
local SYM_ABSOLUTE_WEAKEST = 7

local DIR_NONE = 0
local DIR_FORWARD = 1
local DIR_BACKWARD = 2

local function strengthValueOf(sym)
  if sym == SYM_ABSOLUTE_STRONGEST then return -10000 end
  if sym == SYM_REQUIRED then return 0 end
  if sym == SYM_STRONG_PREFERRED then return 1 end
  if sym == SYM_PREFERRED then return 2 end
  if sym == SYM_STRONG_DEFAULT then return 3 end
  if sym == SYM_DEFAULT then return 4 end
  if sym == SYM_WEAK_DEFAULT then return 5 end
  return 6
end

local function truncDiv(a, b)
  local q = a / b
  if q >= 0 then return math.floor(q) else return math.ceil(q) end
end

local Strength = {}
Strength.__index = Strength

function Strength.new(sym)
  return setmetatable({
    symbolicValue = sym,
    arithmeticValue = strengthValueOf(sym),
  }, Strength)
end

function Strength:sameAs(s)
  return self.arithmeticValue == s.arithmeticValue
end

function Strength:stronger(s)
  return self.arithmeticValue < s.arithmeticValue
end

function Strength:weaker(s)
  return self.arithmeticValue > s.arithmeticValue
end

function Strength:strongest(s)
  if s:stronger(self) then return s else return self end
end

function Strength:weakest(s)
  if s:weaker(self) then return s else return self end
end

local STRENGTH_ABSOLUTE_WEAKEST = Strength.new(SYM_ABSOLUTE_WEAKEST)

local Variable = {}
Variable.__index = Variable

function Variable.new(value)
  return setmetatable({
    value = value,
    constraints = {},
    determinedBy = nil,
    mark = 0,
    walkStrength = STRENGTH_ABSOLUTE_WEAKEST,
    stay = true,
  }, Variable)
end

function Variable:addConstraint(c)
  local cs = self.constraints
  cs[#cs + 1] = c
end

function Variable:removeConstraint(c)
  local cs = self.constraints
  local out = {}
  local k = 0
  for i = 1, #cs do
    local cur = cs[i]
    if cur ~= c then
      k = k + 1
      out[k] = cur
    end
  end
  self.constraints = out
  if self.determinedBy == c then
    self.determinedBy = nil
  end
end

local Constraint = {}
Constraint.__index = Constraint

function Constraint:isSatisfied() return false end
function Constraint:isInput() return false end
function Constraint:addToGraph() end
function Constraint:removeFromGraph() end
function Constraint:chooseMethod(mark) return DIR_NONE end
function Constraint:execute() end
function Constraint:markUnsatisfied() end
function Constraint:getOutput() return nil end
function Constraint:recalculate() end
function Constraint:inputsKnown(mark) return true end
function Constraint:markInputs(mark) end

function Constraint:addConstraint(planner)
  self:addToGraph()
  planner:incrementalAdd(self)
end

function Constraint:destroyConstraint(planner)
  if self:isSatisfied() then
    planner:incrementalRemove(self)
  end
  self:removeFromGraph()
end

function Constraint:satisfy(mark, planner)
  self:chooseMethod(mark)
  if self:isSatisfied() then
    self:markInputs(mark)
    local out = self:getOutput()
    if out == nil then return nil end
    local overridden = out.determinedBy
    if overridden ~= nil then
      overridden:markUnsatisfied()
    end
    out.determinedBy = self
    if not planner:addPropagate(self, mark) then
      return nil
    end
    out.mark = mark
    return overridden
  end
  return nil
end

local UnaryConstraint = setmetatable({}, { __index = Constraint })
UnaryConstraint.__index = UnaryConstraint

function UnaryConstraint:isSatisfied() return self.satisfied end
function UnaryConstraint:addToGraph()
  self.outputVar:addConstraint(self)
  self.satisfied = false
end
function UnaryConstraint:removeFromGraph()
  self.outputVar:removeConstraint(self)
  self.satisfied = false
end
function UnaryConstraint:chooseMethod(mark)
  self.satisfied = (self.outputVar.mark ~= mark) and self.strength:stronger(self.outputVar.walkStrength)
  return DIR_NONE
end
function UnaryConstraint:markUnsatisfied() self.satisfied = false end
function UnaryConstraint:getOutput() return self.outputVar end
function UnaryConstraint:recalculate()
  self.outputVar.walkStrength = self.strength
  self.outputVar.stay = not self:isInput()
  if self.outputVar.stay then self:execute() end
end

local StayConstraint = setmetatable({}, { __index = UnaryConstraint })
StayConstraint.__index = StayConstraint

function StayConstraint.new(v, sym, planner)
  local o = setmetatable({
    strength = Strength.new(sym),
    outputVar = v,
    satisfied = false,
  }, StayConstraint)
  o:addConstraint(planner)
  return o
end

local EditConstraint = setmetatable({}, { __index = UnaryConstraint })
EditConstraint.__index = EditConstraint

function EditConstraint.new(v, sym, planner)
  local o = setmetatable({
    strength = Strength.new(sym),
    outputVar = v,
    satisfied = false,
  }, EditConstraint)
  o:addConstraint(planner)
  return o
end

function EditConstraint:isInput() return true end

local BinaryConstraint = setmetatable({}, { __index = Constraint })
BinaryConstraint.__index = BinaryConstraint

function BinaryConstraint:isSatisfied() return self.direction ~= DIR_NONE end
function BinaryConstraint:addToGraph()
  self.v1:addConstraint(self)
  self.v2:addConstraint(self)
  self.direction = DIR_NONE
end
function BinaryConstraint:removeFromGraph()
  self.v1:removeConstraint(self)
  self.v2:removeConstraint(self)
  self.direction = DIR_NONE
end
function BinaryConstraint:chooseMethod(mark)
  if self.v1.mark == mark then
    if self.v2.mark ~= mark and self.strength:stronger(self.v2.walkStrength) then
      self.direction = DIR_FORWARD
    else
      self.direction = DIR_NONE
    end
    return self.direction
  end
  if self.v2.mark == mark then
    if self.v1.mark ~= mark and self.strength:stronger(self.v1.walkStrength) then
      self.direction = DIR_BACKWARD
    else
      self.direction = DIR_NONE
    end
    return self.direction
  end
  if self.v1.walkStrength:weaker(self.v2.walkStrength) then
    if self.strength:stronger(self.v1.walkStrength) then
      self.direction = DIR_BACKWARD
    else
      self.direction = DIR_NONE
    end
    return self.direction
  end
  if self.strength:stronger(self.v2.walkStrength) then
    self.direction = DIR_FORWARD
  else
    self.direction = DIR_NONE
  end
  return self.direction
end
function BinaryConstraint:markUnsatisfied() self.direction = DIR_NONE end
function BinaryConstraint:getOutput()
  if self.direction == DIR_FORWARD then return self.v2 else return self.v1 end
end
function BinaryConstraint:getInput()
  if self.direction == DIR_FORWARD then return self.v1 else return self.v2 end
end
function BinaryConstraint:markInputs(mark)
  self:getInput().mark = mark
end
function BinaryConstraint:inputsKnown(mark)
  local inp = self:getInput()
  return inp.mark == mark or inp.stay or inp.determinedBy == nil
end
function BinaryConstraint:recalculate()
  local ihn = self:getInput()
  local out = self:getOutput()
  out.walkStrength = self.strength:weakest(ihn.walkStrength)
  out.stay = ihn.stay
  if out.stay then self:execute() end
end

local EqualityConstraint = setmetatable({}, { __index = BinaryConstraint })
EqualityConstraint.__index = EqualityConstraint

function EqualityConstraint.new(v1, v2, sym, planner)
  local o = setmetatable({
    strength = Strength.new(sym),
    v1 = v1,
    v2 = v2,
    direction = DIR_NONE,
  }, EqualityConstraint)
  o:addConstraint(planner)
  return o
end

function EqualityConstraint:execute()
  if self.direction == DIR_FORWARD then
    self.v2.value = self.v1.value
  else
    self.v1.value = self.v2.value
  end
end

local ScaleConstraint = setmetatable({}, { __index = BinaryConstraint })
ScaleConstraint.__index = ScaleConstraint

function ScaleConstraint.new(src, scale, offset, dst, sym, planner)
  local o = setmetatable({
    strength = Strength.new(sym),
    v1 = src,
    v2 = dst,
    scale = scale,
    offset = offset,
    direction = DIR_NONE,
  }, ScaleConstraint)
  o:addConstraint(planner)
  return o
end

function ScaleConstraint:addToGraph()
  self.v1:addConstraint(self)
  self.v2:addConstraint(self)
  self.scale:addConstraint(self)
  self.offset:addConstraint(self)
  self.direction = DIR_NONE
end

function ScaleConstraint:removeFromGraph()
  self.v1:removeConstraint(self)
  self.v2:removeConstraint(self)
  self.scale:removeConstraint(self)
  self.offset:removeConstraint(self)
  self.direction = DIR_NONE
end

function ScaleConstraint:execute()
  if self.direction == DIR_FORWARD then
    self.v2.value = self.v1.value * self.scale.value + self.offset.value
  else
    self.v1.value = truncDiv(self.v2.value - self.offset.value, self.scale.value)
  end
end

function ScaleConstraint:markInputs(mark)
  self:getInput().mark = mark
  self.scale.mark = mark
  self.offset.mark = mark
end

function ScaleConstraint:inputsKnown(mark)
  local inp = self:getInput()
  local okIn = inp.mark == mark or inp.stay or inp.determinedBy == nil
  local okSc = self.scale.mark == mark or self.scale.stay or self.scale.determinedBy == nil
  local okOf = self.offset.mark == mark or self.offset.stay or self.offset.determinedBy == nil
  return okIn and okSc and okOf
end

function ScaleConstraint:recalculate()
  local inp = self:getInput()
  local out = self:getOutput()
  out.walkStrength = self.strength:weakest(inp.walkStrength)
  out.stay = inp.stay and self.scale.stay and self.offset.stay
  if out.stay then self:execute() end
end

local Plan = {}
Plan.__index = Plan

function Plan.new()
  return setmetatable({ list = {} }, Plan)
end

function Plan:addConstraint(c)
  local l = self.list
  l[#l + 1] = c
end

function Plan:execute()
  local l = self.list
  for i = 1, #l do
    l[i]:execute()
  end
end

local Planner = {}
Planner.__index = Planner

function Planner.new()
  return setmetatable({ currentMark = 1 }, Planner)
end

function Planner:newMark()
  self.currentMark = self.currentMark + 1
  return self.currentMark
end

function Planner:incrementalAdd(c)
  local mark = self:newMark()
  local overridden = c:satisfy(mark, self)
  while overridden ~= nil do
    overridden = overridden:satisfy(mark, self)
  end
end

function Planner:incrementalRemove(c)
  local out = c:getOutput()
  c:markUnsatisfied()
  c:removeFromGraph()
  if out == nil then return end
  local unsatisfied = self:removePropagateFrom(out)
  for i = 1, #unsatisfied do
    self:incrementalAdd(unsatisfied[i])
  end
end

function Planner:extractPlanFromConstraints(constraints)
  local sources = {}
  local k = 0
  for i = 1, #constraints do
    local c = constraints[i]
    if c:isInput() and c:isSatisfied() then
      k = k + 1
      sources[k] = c
    end
  end
  return self:makePlan(sources)
end

function Planner:makePlan(sources)
  local mark = self:newMark()
  local plan = Plan.new()
  local todo = {}
  for i = 1, #sources do
    todo[i] = sources[i]
  end
  while #todo > 0 do
    local c = todo[#todo]
    todo[#todo] = nil
    local out = c:getOutput()
    if out ~= nil and out.mark ~= mark and c:inputsKnown(mark) then
      plan:addConstraint(c)
      out.mark = mark
      self:addConstraintsConsumingTo(out, todo)
    end
  end
  return plan
end

function Planner:addPropagate(c, mark)
  local todo = { c }
  while #todo > 0 do
    local d = todo[#todo]
    todo[#todo] = nil
    local out = d:getOutput()
    if out ~= nil and out.mark == mark then
      self:incrementalRemove(c)
      return false
    end
    d:recalculate()
    if out ~= nil then
      self:addConstraintsConsumingTo(out, todo)
    end
  end
  return true
end

function Planner:addConstraintsConsumingTo(v, coll)
  local determiningC = v.determinedBy
  local cs = v.constraints
  for i = 1, #cs do
    local c = cs[i]
    if c ~= determiningC and c:isSatisfied() then
      coll[#coll + 1] = c
    end
  end
end

function Planner:removePropagateFrom(out)
  local unsatisfied = {}
  out.determinedBy = nil
  out.walkStrength = STRENGTH_ABSOLUTE_WEAKEST
  out.stay = true
  local todo = { out }
  local head = 1
  while head <= #todo do
    local v = todo[head]
    head = head + 1
    local cs = v.constraints
    for i = 1, #cs do
      local c = cs[i]
      if not c:isSatisfied() then
        unsatisfied[#unsatisfied + 1] = c
      end
    end
    local determiningC = v.determinedBy
    for i = 1, #cs do
      local nextC = cs[i]
      if nextC ~= determiningC and nextC:isSatisfied() then
        nextC:recalculate()
        local nextOut = nextC:getOutput()
        if nextOut ~= nil then
          todo[#todo + 1] = nextOut
        end
      end
    end
  end
  for i = 2, #unsatisfied do
    local key = unsatisfied[i]
    local j = i - 1
    while j >= 1 and key.strength:stronger(unsatisfied[j].strength) do
      unsatisfied[j + 1] = unsatisfied[j]
      j = j - 1
    end
    unsatisfied[j + 1] = key
  end
  return unsatisfied
end

function Planner:change(v, newValue)
  local editC = EditConstraint.new(v, SYM_PREFERRED, self)
  local plan = self:extractPlanFromConstraints({ editC })
  for i = 1, 10 do
    v.value = newValue
    plan:execute()
  end
  editC:destroyConstraint(self)
end

local function chainTest(n)
  local planner = Planner.new()
  local prev = nil
  local first = nil
  local last = nil
  for i = 0, n do
    local v = Variable.new(0)
    if prev ~= nil then
      EqualityConstraint.new(prev, v, SYM_REQUIRED, planner)
    end
    if i == 0 then first = v end
    if i == n then last = v end
    prev = v
  end
  StayConstraint.new(last, SYM_STRONG_DEFAULT, planner)
  local editC = EditConstraint.new(first, SYM_PREFERRED, planner)
  local plan = planner:extractPlanFromConstraints({ editC })
  for i = 0, 99 do
    first.value = i
    plan:execute()
    if last.value ~= i then return -1 end
  end
  editC:destroyConstraint(planner)
  return last.value
end

local function projectionTest(n)
  local planner = Planner.new()
  local dests = {}
  local scale = Variable.new(10)
  local offset = Variable.new(1000)
  local src = nil
  local dst = nil
  for i = 0, n - 1 do
    src = Variable.new(i)
    dst = Variable.new(i)
    dests[i + 1] = dst
    StayConstraint.new(src, SYM_DEFAULT, planner)
    ScaleConstraint.new(src, scale, offset, dst, SYM_REQUIRED, planner)
  end
  planner:change(src, 17)
  if dst.value ~= 1170 then return -1 end
  planner:change(dst, 1050)
  if src.value ~= 5 then return -1 end
  planner:change(scale, 5)
  for i = 0, n - 2 do
    if dests[i + 1].value ~= i * 5 + 1000 then return -1 end
  end
  planner:change(offset, 2000)
  local sum = 0
  for i = 0, n - 2 do
    local val = dests[i + 1].value
    if val ~= i * 5 + 2000 then return -1 end
    sum = tobit(sum + val)
  end
  sum = tobit(sum + dests[n].value)
  return sum
end

local M = {}

function M.main(inner)
  local n = inner < 2 and 2 or inner
  local c = chainTest(n)
  if c ~= 99 then return -1 end
  local p = projectionTest(n)
  if p == -1 then return -1 end
  return tobit(c * 31 + p + n)
end

return M
