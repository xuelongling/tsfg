-- SPDX-License-Identifier: MIT
local bit = require("bit")
local band, bxor, rshift, tobit = bit.band, bit.bxor, bit.rshift, bit.tobit

local IDLER = 0
local WORKER = 1
local HANDLER_A = 2
local HANDLER_B = 3
local DEVICE_A = 4
local DEVICE_B = 5
local NUM_TYPES = 6

local DEVICE_PACKET_KIND = 0
local WORK_PACKET_KIND = 1
local DATA_SIZE = 4

local function newPacket(link, identity, kind)
  return {
    link = link,
    identity = identity,
    kind = kind,
    datum = 0,
    data = { 0, 0, 0, 0 },
  }
end

local function appendPacket(packet, queueHead)
  packet.link = nil
  if queueHead == nil then return packet end
  local mouse = queueHead
  while mouse.link ~= nil do
    mouse = mouse.link
  end
  mouse.link = packet
  return queueHead
end

local IdleTaskFn = {}
IdleTaskFn.__index = IdleTaskFn

function IdleTaskFn.new(control, count)
  return setmetatable({ control = control, count = count }, IdleTaskFn)
end

function IdleTaskFn:run(work, scheduler)
  self.count = self.count - 1
  if self.count == 0 then
    return scheduler:holdSelf()
  end
  if band(self.control, 1) == 0 then
    self.control = rshift(self.control, 1)
    return scheduler:release(DEVICE_A)
  end
  self.control = bxor(rshift(self.control, 1), 53256)
  return scheduler:release(DEVICE_B)
end

local WorkerTaskFn = {}
WorkerTaskFn.__index = WorkerTaskFn

function WorkerTaskFn.new()
  return setmetatable({ destination = HANDLER_A, count = 0 }, WorkerTaskFn)
end

function WorkerTaskFn:run(work, scheduler)
  if work == nil then
    return scheduler:markWaiting()
  end
  if self.destination == HANDLER_A then
    self.destination = HANDLER_B
  else
    self.destination = HANDLER_A
  end
  work.identity = self.destination
  work.datum = 0
  for i = 1, DATA_SIZE do
    self.count = self.count + 1
    if self.count > 26 then
      self.count = 1
    end
    work.data[i] = 65 + self.count - 1
  end
  return scheduler:queuePacket(work)
end

local HandlerTaskFn = {}
HandlerTaskFn.__index = HandlerTaskFn

function HandlerTaskFn.new()
  return setmetatable({ workIn = nil, deviceIn = nil }, HandlerTaskFn)
end

function HandlerTaskFn:run(work, scheduler)
  if work ~= nil then
    if work.kind == WORK_PACKET_KIND then
      self.workIn = appendPacket(work, self.workIn)
    else
      self.deviceIn = appendPacket(work, self.deviceIn)
    end
  end
  if self.workIn ~= nil then
    local count = self.workIn.datum
    if count >= DATA_SIZE then
      local workPacket = self.workIn
      self.workIn = workPacket.link
      return scheduler:queuePacket(workPacket)
    end
    if self.deviceIn ~= nil then
      local devPacket = self.deviceIn
      self.deviceIn = devPacket.link
      devPacket.datum = self.workIn.data[count + 1]
      self.workIn.datum = count + 1
      return scheduler:queuePacket(devPacket)
    end
  end
  return scheduler:markWaiting()
end

local DeviceTaskFn = {}
DeviceTaskFn.__index = DeviceTaskFn

function DeviceTaskFn.new()
  return setmetatable({ pending = nil }, DeviceTaskFn)
end

function DeviceTaskFn:run(work, scheduler)
  local functionWork = work
  if functionWork == nil then
    if self.pending == nil then
      return scheduler:markWaiting()
    end
    functionWork = self.pending
    self.pending = nil
    return scheduler:queuePacket(functionWork)
  end
  self.pending = functionWork
  return scheduler:holdSelf()
end

local TaskControlBlock = {}
TaskControlBlock.__index = TaskControlBlock

function TaskControlBlock.new(link, identity, priority, initQ, pp, tw, th, fn)
  return setmetatable({
    link = link,
    identity = identity,
    priority = priority,
    input = initQ,
    fn = fn,
    packetPending = pp,
    taskWaiting = tw,
    taskHolding = th,
  }, TaskControlBlock)
end

function TaskControlBlock:isTaskHoldingOrWaiting()
  return self.taskHolding or ((not self.packetPending) and self.taskWaiting)
end

function TaskControlBlock:isWaitingWithPacket()
  return self.packetPending and self.taskWaiting and (not self.taskHolding)
end

function TaskControlBlock:setRunning()
  self.packetPending = false
  self.taskWaiting = false
  self.taskHolding = false
end

function TaskControlBlock:setPacketPending()
  self.packetPending = true
  self.taskWaiting = false
  self.taskHolding = false
end

function TaskControlBlock:addInputAndCheckPriority(packet, oldTask)
  if self.input == nil then
    self.input = packet
    self.packetPending = true
    if self.priority > oldTask.priority then
      return self
    end
  else
    self.input = appendPacket(packet, self.input)
  end
  return oldTask
end

function TaskControlBlock:runTask(scheduler)
  local message = nil
  if self:isWaitingWithPacket() then
    message = self.input
    if message ~= nil then
      self.input = message.link
      if self.input == nil then
        self:setRunning()
      else
        self:setPacketPending()
      end
    end
  end
  return self.fn:run(message, scheduler)
end

local Scheduler = {}
Scheduler.__index = Scheduler

function Scheduler.new()
  return setmetatable({
    taskList = nil,
    currentTask = nil,
    currentTaskIdentity = 0,
    taskTable = {},
    queuePacketCount = 0,
    holdCount = 0,
  }, Scheduler)
end

function Scheduler:createTask(identity, priority, work, pp, tw, th, fn)
  local t = TaskControlBlock.new(self.taskList, identity, priority, work, pp, tw, th, fn)
  self.taskList = t
  self.taskTable[identity + 1] = t
end

function Scheduler:findTask(identity)
  if identity < 0 or identity >= NUM_TYPES then return nil end
  return self.taskTable[identity + 1]
end

function Scheduler:holdSelf()
  self.holdCount = self.holdCount + 1
  local cur = self.currentTask
  if cur == nil then return nil end
  cur.taskHolding = true
  return cur.link
end

function Scheduler:markWaiting()
  local cur = self.currentTask
  if cur == nil then return nil end
  cur.taskWaiting = true
  return cur
end

function Scheduler:queuePacket(packet)
  local t = self:findTask(packet.identity)
  local cur = self.currentTask
  if t == nil or cur == nil then return nil end
  self.queuePacketCount = self.queuePacketCount + 1
  packet.link = nil
  packet.identity = self.currentTaskIdentity
  return t:addInputAndCheckPriority(packet, cur)
end

function Scheduler:release(identity)
  local t = self:findTask(identity)
  local cur = self.currentTask
  if t == nil or cur == nil then return nil end
  t.taskHolding = false
  if t.priority > cur.priority then return t end
  return cur
end

function Scheduler:schedule()
  self.currentTask = self.taskList
  while self.currentTask ~= nil do
    if self.currentTask:isTaskHoldingOrWaiting() then
      self.currentTask = self.currentTask.link
    else
      self.currentTaskIdentity = self.currentTask.identity
      self.currentTask = self.currentTask:runTask(self)
    end
  end
end

function Scheduler:start()
  self:createTask(IDLER, 0, nil, false, false, false, IdleTaskFn.new(1, 10000))

  local workQ = newPacket(nil, WORKER, WORK_PACKET_KIND)
  workQ = newPacket(workQ, WORKER, WORK_PACKET_KIND)
  self:createTask(WORKER, 1000, workQ, true, true, false, WorkerTaskFn.new())

  workQ = newPacket(nil, DEVICE_A, DEVICE_PACKET_KIND)
  workQ = newPacket(workQ, DEVICE_A, DEVICE_PACKET_KIND)
  workQ = newPacket(workQ, DEVICE_A, DEVICE_PACKET_KIND)
  self:createTask(HANDLER_A, 2000, workQ, true, true, false, HandlerTaskFn.new())

  workQ = newPacket(nil, DEVICE_B, DEVICE_PACKET_KIND)
  workQ = newPacket(workQ, DEVICE_B, DEVICE_PACKET_KIND)
  workQ = newPacket(workQ, DEVICE_B, DEVICE_PACKET_KIND)
  self:createTask(HANDLER_B, 3000, workQ, true, true, false, HandlerTaskFn.new())

  self:createTask(DEVICE_A, 4000, nil, false, true, false, DeviceTaskFn.new())
  self:createTask(DEVICE_B, 5000, nil, false, true, false, DeviceTaskFn.new())

  self:schedule()
  return self.queuePacketCount == 23246 and self.holdCount == 9297
end

local M = {}

function M.main(inner)
  local iters = inner < 1 and 1 or inner
  local checksum = 0
  for i = 1, iters do
    local sched = Scheduler.new()
    if not sched:start() then return -1 end
    checksum = tobit(checksum + sched.queuePacketCount * 31 + sched.holdCount)
  end
  return checksum
end

return M
