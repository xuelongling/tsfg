-- SPDX-License-Identifier: MIT
local bit = require("bit")
local tobit = bit.tobit

local UNVISITED = 2147483647
local MAXNONBACKPREDS = 32768

local BB_TOP = 0
local BB_NONHEADER = 1
local BB_REDUCIBLE = 2
local BB_SELF = 3
local BB_IRREDUCIBLE = 4
local BB_DEAD = 5

local BasicBlock = {}
BasicBlock.__index = BasicBlock

function BasicBlock.new(name)
  return setmetatable({ name = name, inEdges = {}, outEdges = {} }, BasicBlock)
end

function BasicBlock:getNumPred() return #self.inEdges end
function BasicBlock:addOutEdge(to) self.outEdges[#self.outEdges + 1] = to end
function BasicBlock:addInEdge(from) self.inEdges[#self.inEdges + 1] = from end

local ControlFlowGraph = {}
ControlFlowGraph.__index = ControlFlowGraph

function ControlFlowGraph.new()
  return setmetatable({
    basicBlockMap = {},
    blocks = {},
    edgeList = {},
    startNode = nil,
  }, ControlFlowGraph)
end

function ControlFlowGraph:createNode(name)
  local existing = self.basicBlockMap[name]
  if existing ~= nil then return existing end
  local node = BasicBlock.new(name)
  self.basicBlockMap[name] = node
  self.blocks[#self.blocks + 1] = node
  if #self.blocks == 1 then self.startNode = node end
  return node
end

function ControlFlowGraph:addEdge(fromName, toName)
  local from = self:createNode(fromName)
  local to = self:createNode(toName)
  from:addOutEdge(to)
  to:addInEdge(from)
  self.edgeList[#self.edgeList + 1] = { from = from, to = to }
end

function ControlFlowGraph:getNumNodes() return #self.blocks end

local SimpleLoop = {}
SimpleLoop.__index = SimpleLoop

function SimpleLoop.new(counter, bb, isReducible)
  local bbs = {}
  if bb ~= nil then bbs[bb.name] = true end
  return setmetatable({
    counter = counter,
    basicBlocks = bbs,
    children = {},
    childIds = {},
    parent = nil,
    header = bb,
    isRoot = false,
    isReducible = isReducible,
    nestingLevel = 0,
    depthLevel = 0,
  }, SimpleLoop)
end

function SimpleLoop:addNode(bb) self.basicBlocks[bb.name] = true end

function SimpleLoop:addChildLoop(loop)
  if not self.childIds[loop.counter] then
    self.childIds[loop.counter] = true
    self.children[#self.children + 1] = loop
  end
end

function SimpleLoop:setParent(parent)
  self.parent = parent
  parent:addChildLoop(self)
end

function SimpleLoop:setNestingLevel(level)
  self.nestingLevel = level
  if level == 0 then self.isRoot = true end
end

local LoopStructureGraph = {}
LoopStructureGraph.__index = LoopStructureGraph

function LoopStructureGraph.new()
  local self = setmetatable({ loops = {}, loopCounter = 0, root = nil }, LoopStructureGraph)
  self.root = self:createNewLoop(nil, true)
  self.root:setNestingLevel(0)
  return self
end

function LoopStructureGraph:createNewLoop(bb, isReducible)
  local loop = SimpleLoop.new(self.loopCounter, bb, isReducible)
  self.loopCounter = self.loopCounter + 1
  self.loops[#self.loops + 1] = loop
  return loop
end

function LoopStructureGraph:calculateNestingLevelRec(loop, depth)
  loop.depthLevel = depth
  local ch = loop.children
  for i = 1, #ch do
    local liter = ch[i]
    self:calculateNestingLevelRec(liter, depth + 1)
    local nextLevel = 1 + liter.nestingLevel
    if nextLevel > loop.nestingLevel then
      loop:setNestingLevel(nextLevel)
    end
  end
end

function LoopStructureGraph:calculateNestingLevel()
  local ls = self.loops
  for i = 1, #ls do
    local liter = ls[i]
    if not liter.isRoot and liter.parent == nil then
      liter:setParent(self.root)
    end
  end
  self:calculateNestingLevelRec(self.root, 0)
end

function LoopStructureGraph:getNumLoops() return #self.loops end

local UnionFindNode = {}
UnionFindNode.__index = UnionFindNode

function UnionFindNode.new()
  return setmetatable({ parent = nil, bb = nil, loop = nil, dfsNumber = 0 }, UnionFindNode)
end

function UnionFindNode:initNode(bb, dfsNumber)
  self.parent = self
  self.bb = bb
  self.dfsNumber = dfsNumber
  self.loop = nil
end

function UnionFindNode:unionNode(b) self.parent = b end

function UnionFindNode:findSet()
  local nodeList = {}
  local nl = 0
  local node = self
  while node.parent ~= nil and node ~= node.parent do
    local p = node.parent
    if p.parent ~= nil and p ~= p.parent then
      nl = nl + 1
      nodeList[nl] = node
    end
    node = p
  end
  for i = 1, nl do
    nodeList[i]:unionNode(node)
  end
  return node
end

local function poolContains(pool, target)
  for i = 1, #pool do
    if pool[i] == target then return true end
  end
  return false
end

local HavlakLoopFinder = {}
HavlakLoopFinder.__index = HavlakLoopFinder

function HavlakLoopFinder.new(cfg, lsg)
  return setmetatable({
    cfg = cfg,
    lsg = lsg,
    nonBackPreds = {},
    nonBackPredCounts = {},
    backPreds = {},
    number = {},
    header = {},
    btype = {},
    last = {},
    nodes = {},
  }, HavlakLoopFinder)
end

function HavlakLoopFinder:isAncestor(w, v)
  return w <= v and v <= self.last[w]
end

function HavlakLoopFinder:addNonBackPred(w, v)
  local s = self.nonBackPreds[w]
  if not s[v] then
    s[v] = true
    self.nonBackPredCounts[w] = self.nonBackPredCounts[w] + 1
  end
end

function HavlakLoopFinder:doDFSIterative(startNode)
  local lastId = 0
  self.nodes[0]:initNode(startNode, 0)
  self.number[startNode.name] = 0
  local stackNode = { startNode }
  local stackCur = { 0 }
  local stackIdx = { 1 }
  local sp = 1
  while sp > 0 do
    local curNode = stackNode[sp]
    local edgeIdx = stackIdx[sp]
    local edges = curNode.outEdges
    if edgeIdx <= #edges then
      stackIdx[sp] = edgeIdx + 1
      local target = edges[edgeIdx]
      local num = self.number[target.name]
      if num == nil or num == UNVISITED then
        lastId = lastId + 1
        self.nodes[lastId]:initNode(target, lastId)
        self.number[target.name] = lastId
        sp = sp + 1
        stackNode[sp] = target
        stackCur[sp] = lastId
        stackIdx[sp] = 1
      end
    else
      local curDfs = stackCur[sp]
      self.last[curDfs] = lastId
      sp = sp - 1
    end
  end
end

function HavlakLoopFinder:initAllNodes()
  local blocks = self.cfg.blocks
  for i = 1, #blocks do
    self.number[blocks[i].name] = UNVISITED
  end
  if self.cfg.startNode ~= nil then
    self:doDFSIterative(self.cfg.startNode)
  end
end

function HavlakLoopFinder:processEdges(nodeW, w)
  local inEdges = nodeW.inEdges
  for i = 1, #inEdges do
    local v = self.number[inEdges[i].name]
    if v ~= nil and v ~= UNVISITED then
      if self:isAncestor(w, v) then
        local bp = self.backPreds[w]
        bp[#bp + 1] = v
      else
        self:addNonBackPred(w, v)
      end
    end
  end
end

function HavlakLoopFinder:identifyEdges(size)
  for w = 0, size - 1 do
    self.header[w] = 0
    self.btype[w] = BB_NONHEADER
    local nodeW = self.nodes[w].bb
    if nodeW == nil then
      self.btype[w] = BB_DEAD
    else
      self:processEdges(nodeW, w)
    end
  end
end

function HavlakLoopFinder:stepD(w, nodePool)
  local bps = self.backPreds[w]
  for i = 1, #bps do
    local v = bps[i]
    if v ~= w then
      nodePool[#nodePool + 1] = self.nodes[v]:findSet()
    else
      self.btype[w] = BB_SELF
    end
  end
end

function HavlakLoopFinder:stepEProcessNonBackPreds(w, nodePool, workList, x)
  local preds = self.nonBackPreds[x.dfsNumber]
  for iter in pairs(preds) do
    local y = self.nodes[iter]
    local ydash = y:findSet()
    if not self:isAncestor(w, ydash.dfsNumber) then
      self.btype[w] = BB_IRREDUCIBLE
      self:addNonBackPred(w, ydash.dfsNumber)
    elseif ydash.dfsNumber ~= w then
      if not poolContains(nodePool, ydash) then
        workList[#workList + 1] = ydash
        nodePool[#nodePool + 1] = ydash
      end
    end
  end
end

function HavlakLoopFinder:setLoopAttributes(w, nodePool, loop)
  self.nodes[w].loop = loop
  for i = 1, #nodePool do
    local node = nodePool[i]
    self.header[node.dfsNumber] = w
    node:unionNode(self.nodes[w])
    if node.loop ~= nil then
      node.loop:setParent(loop)
    elseif node.bb ~= nil then
      loop:addNode(node.bb)
    end
  end
end

function HavlakLoopFinder:findLoops()
  if self.cfg.startNode == nil then return end
  local size = self.cfg:getNumNodes()
  self.nonBackPreds = {}
  self.nonBackPredCounts = {}
  self.backPreds = {}
  self.number = {}
  self.header = {}
  self.btype = {}
  self.last = {}
  self.nodes = {}
  for i = 0, size - 1 do
    self.nonBackPreds[i] = {}
    self.nonBackPredCounts[i] = 0
    self.backPreds[i] = {}
    self.header[i] = 0
    self.btype[i] = BB_TOP
    self.last[i] = 0
    self.nodes[i] = UnionFindNode.new()
  end

  self:initAllNodes()
  self:identifyEdges(size)
  self.header[0] = 0

  for w = size - 1, 0, -1 do
    local nodePool = {}
    local nodeW = self.nodes[w].bb
    if nodeW ~= nil then
      self:stepD(w, nodePool)
      local workList = {}
      for i = 1, #nodePool do workList[i] = nodePool[i] end
      if #nodePool ~= 0 then self.btype[w] = BB_REDUCIBLE end
      local wlHead = 1
      while wlHead <= #workList do
        local x = workList[wlHead]
        wlHead = wlHead + 1
        if self.nonBackPredCounts[x.dfsNumber] > MAXNONBACKPREDS then return end
        self:stepEProcessNonBackPreds(w, nodePool, workList, x)
      end
      if #nodePool > 0 or self.btype[w] == BB_SELF then
        local loop = self.lsg:createNewLoop(nodeW, self.btype[w] ~= BB_IRREDUCIBLE)
        self:setLoopAttributes(w, nodePool, loop)
      end
    end
  end
end

local LoopTesterApp = {}
LoopTesterApp.__index = LoopTesterApp

function LoopTesterApp.new()
  local self = setmetatable({
    cfg = ControlFlowGraph.new(),
    lsg = LoopStructureGraph.new(),
  }, LoopTesterApp)
  self.cfg:createNode(0)
  return self
end

function LoopTesterApp:buildDiamond(start)
  local bb0 = start
  self.cfg:addEdge(bb0, bb0 + 1)
  self.cfg:addEdge(bb0, bb0 + 2)
  self.cfg:addEdge(bb0 + 1, bb0 + 3)
  self.cfg:addEdge(bb0 + 2, bb0 + 3)
  return bb0 + 3
end

function LoopTesterApp:buildConnect(start, finish)
  self.cfg:addEdge(start, finish)
end

function LoopTesterApp:buildStraight(start, n)
  for i = 0, n - 1 do
    self:buildConnect(start + i, start + i + 1)
  end
  return start + n
end

function LoopTesterApp:buildBaseLoop(from)
  local header = self:buildStraight(from, 1)
  local diamond1 = self:buildDiamond(header)
  local d11 = self:buildStraight(diamond1, 1)
  local diamond2 = self:buildDiamond(d11)
  local footer = self:buildStraight(diamond2, 1)
  self:buildConnect(diamond2, d11)
  self:buildConnect(diamond1, header)
  self:buildConnect(footer, from)
  footer = self:buildStraight(footer, 1)
  return footer
end

function LoopTesterApp:constructSimpleCFG()
  self.cfg:createNode(0)
  self:buildBaseLoop(0)
  self.cfg:createNode(1)
  self.cfg:addEdge(0, 2)
end

function LoopTesterApp:findLoops(loopStructure)
  local finder = HavlakLoopFinder.new(self.cfg, loopStructure)
  finder:findLoops()
end

function LoopTesterApp:addDummyLoops(numDummyLoops)
  for i = 1, numDummyLoops do
    self:findLoops(self.lsg)
  end
end

function LoopTesterApp:constructCFG(parLoops, pparLoops, ppparLoops)
  local n = 2
  for p = 1, parLoops do
    self.cfg:createNode(n + 1)
    self:buildConnect(2, n + 1)
    n = n + 1
    for i = 1, pparLoops do
      local top = n
      n = self:buildStraight(n, 1)
      for j = 1, ppparLoops do
        n = self:buildBaseLoop(n)
      end
      local bottom = self:buildStraight(n, 1)
      self:buildConnect(n, top)
      n = bottom
    end
    self:buildConnect(n, 1)
  end
end

function LoopTesterApp:run(numDummyLoops, findLoopIterations, parLoops, pparLoops, ppparLoops)
  self:constructSimpleCFG()
  self:addDummyLoops(numDummyLoops)
  self:constructCFG(parLoops, pparLoops, ppparLoops)
  self:findLoops(self.lsg)
  for i = 1, findLoopIterations do
    self:findLoops(LoopStructureGraph.new())
  end
  self.lsg:calculateNestingLevel()
  return self.lsg:getNumLoops(), self.cfg:getNumNodes()
end

local function verifyHavlak(foundLoops, numNodes, inner)
  if numNodes ~= 5213 then return false end
  if inner == 15000 then return foundLoops == 46602 end
  if inner == 1500 then return foundLoops == 6102 end
  if inner == 150 then return foundLoops == 2052 end
  if inner == 15 then return foundLoops == 1647 end
  if inner == 1 then return foundLoops == 1605 end
  return foundLoops == 1602 + 3 * inner
end

local M = {}

function M.main(inner)
  local n = inner < 1 and 1 or inner
  local app = LoopTesterApp.new()
  local foundLoops, numNodes = app:run(n, 50, 10, 10, 5)
  if not verifyHavlak(foundLoops, numNodes, n) then return -1 end
  return tobit(foundLoops * 10000 + numNodes)
end

return M
