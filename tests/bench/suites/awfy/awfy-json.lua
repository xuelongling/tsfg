-- SPDX-License-Identifier: MIT
local bit = require("bit")
local tobit = bit.tobit
local sbyte = string.byte
local ssub = string.sub

local function imul32(a, b)
  local ah = bit.rshift(a, 16)
  local al = bit.band(a, 0xffff)
  local bh = bit.rshift(b, 16)
  local bl = bit.band(b, 0xffff)
  return tobit(al * bl + bit.lshift(tobit(ah * bl + al * bh), 16))
end

local JV_NULL = 0
local JV_TRUE = 1
local JV_FALSE = 2
local JV_NUMBER = 3
local JV_STRING = 4
local JV_ARRAY = 5
local JV_OBJECT = 6

local JsonLiteral = {}
JsonLiteral.__index = JsonLiteral
function JsonLiteral.new(k) return setmetatable({ litKind = k }, JsonLiteral) end
function JsonLiteral:isObject() return false end
function JsonLiteral:isArray() return false end
function JsonLiteral:checksum()
  if self.litKind == JV_TRUE then return 3 end
  if self.litKind == JV_FALSE then return 5 end
  return 7
end

local JSON_NULL_VAL = JsonLiteral.new(JV_NULL)
local JSON_TRUE_VAL = JsonLiteral.new(JV_TRUE)
local JSON_FALSE_VAL = JsonLiteral.new(JV_FALSE)

local JsonNumber = {}
JsonNumber.__index = JsonNumber
function JsonNumber.new(raw) return setmetatable({ raw = raw }, JsonNumber) end
function JsonNumber:isObject() return false end
function JsonNumber:isArray() return false end
function JsonNumber:checksum()
  local s = self.raw
  local h = 11
  for i = 1, #s do
    h = tobit(imul32(h, 31) + sbyte(s, i))
  end
  return h
end

local JsonString = {}
JsonString.__index = JsonString
function JsonString.new(value) return setmetatable({ value = value }, JsonString) end
function JsonString:isObject() return false end
function JsonString:isArray() return false end
function JsonString:checksum()
  local s = self.value
  local h = 17
  for i = 1, #s do
    h = tobit(imul32(h, 31) + sbyte(s, i))
  end
  return h
end

local JsonArray = {}
JsonArray.__index = JsonArray
function JsonArray.new() return setmetatable({ values = {} }, JsonArray) end
function JsonArray:isObject() return false end
function JsonArray:isArray() return true end
function JsonArray:add(v)
  local vs = self.values
  vs[#vs + 1] = v
end
function JsonArray:size() return #self.values end
function JsonArray:checksum()
  local vs = self.values
  local n = #vs
  local h = tobit(23 + n * 13)
  for i = 1, n do
    h = tobit(imul32(h, 31) + vs[i]:checksum())
  end
  return h
end

local JsonObject = {}
JsonObject.__index = JsonObject
function JsonObject.new()
  return setmetatable({ names = {}, values = {}, indexMap = {} }, JsonObject)
end
function JsonObject:isObject() return true end
function JsonObject:isArray() return false end
function JsonObject:add(name, v)
  local idx = #self.names + 1
  self.indexMap[name] = idx
  self.names[idx] = name
  self.values[idx] = v
end
function JsonObject:size() return #self.names end
function JsonObject:get(name)
  local idx = self.indexMap[name]
  if idx == nil then return nil end
  return self.values[idx]
end
function JsonObject:checksum()
  local names = self.names
  local values = self.values
  local n = #names
  local h = tobit(29 + n * 19)
  for i = 1, n do
    local k = names[i]
    for j = 1, #k do
      h = tobit(imul32(h, 31) + sbyte(k, j))
    end
    h = tobit(imul32(h, 31) + values[i]:checksum())
  end
  return h
end

local Parser = {}
Parser.__index = Parser

function Parser.new(input)
  return setmetatable({
    input = input,
    inputLen = #input,
    index = 0,
    current = -1,
    captureBuffer = "",
    captureStart = -1,
    hasError = false,
  }, Parser)
end

function Parser:read()
  self.index = self.index + 1
  if self.index <= self.inputLen then
    self.current = sbyte(self.input, self.index)
  else
    self.current = -1
  end
end

function Parser:readChar(ch)
  if self.current ~= ch then return false end
  self:read()
  return true
end

function Parser:readDigit()
  local c = self.current
  if c < 48 or c > 57 then return false end
  self:read()
  return true
end

function Parser:skipWhiteSpace()
  while self.current == 32 or self.current == 9 or self.current == 10 or self.current == 13 do
    self:read()
  end
end

function Parser:startCapture()
  self.captureStart = self.index
end

function Parser:pauseCapture()
  local endIdx = self.index
  if self.captureStart >= 1 and endIdx > self.captureStart then
    self.captureBuffer = self.captureBuffer .. ssub(self.input, self.captureStart, endIdx - 1)
  end
  self.captureStart = -1
end

function Parser:endCapture()
  local endIdx = self.index
  local captured = ""
  if #self.captureBuffer > 0 then
    if self.captureStart >= 1 and endIdx > self.captureStart then
      captured = self.captureBuffer .. ssub(self.input, self.captureStart, endIdx - 1)
    else
      captured = self.captureBuffer
    end
    self.captureBuffer = ""
  elseif self.captureStart >= 1 and endIdx > self.captureStart then
    captured = ssub(self.input, self.captureStart, endIdx - 1)
  end
  self.captureStart = -1
  return captured
end

function Parser:readEscape()
  self:read()
  local c = self.current
  if c == 34 then self.captureBuffer = self.captureBuffer .. '"'
  elseif c == 47 then self.captureBuffer = self.captureBuffer .. "/"
  elseif c == 92 then self.captureBuffer = self.captureBuffer .. "\\"
  elseif c == 98 then self.captureBuffer = self.captureBuffer .. "\b"
  elseif c == 102 then self.captureBuffer = self.captureBuffer .. "\f"
  elseif c == 110 then self.captureBuffer = self.captureBuffer .. "\n"
  elseif c == 114 then self.captureBuffer = self.captureBuffer .. "\r"
  elseif c == 116 then self.captureBuffer = self.captureBuffer .. "\t"
  else
    self.hasError = true
    return
  end
  self:read()
end

function Parser:readStringInternal()
  self:read()
  self:startCapture()
  while self.current ~= 34 do
    if self.current == 92 then
      self:pauseCapture()
      self:readEscape()
      self:startCapture()
    elseif self.current < 32 then
      self.hasError = true
      return ""
    else
      self:read()
    end
  end
  local s = self:endCapture()
  self:read()
  return s
end

function Parser:readString()
  return JsonString.new(self:readStringInternal())
end

function Parser:readName()
  if self.current ~= 34 then
    self.hasError = true
    return ""
  end
  return self:readStringInternal()
end

function Parser:readNull()
  self:read()
  if not self:readChar(117) or not self:readChar(108) or not self:readChar(108) then
    self.hasError = true
    return nil
  end
  return JSON_NULL_VAL
end

function Parser:readTrue()
  self:read()
  if not self:readChar(114) or not self:readChar(117) or not self:readChar(101) then
    self.hasError = true
    return nil
  end
  return JSON_TRUE_VAL
end

function Parser:readFalse()
  self:read()
  if not self:readChar(97) or not self:readChar(108) or not self:readChar(115) or not self:readChar(101) then
    self.hasError = true
    return nil
  end
  return JSON_FALSE_VAL
end

function Parser:readFraction()
  if not self:readChar(46) then return false end
  if not self:readDigit() then
    self.hasError = true
    return false
  end
  while self:readDigit() do end
  return true
end

function Parser:readExponent()
  if not self:readChar(101) and not self:readChar(69) then return false end
  if not self:readChar(43) then self:readChar(45) end
  if not self:readDigit() then
    self.hasError = true
    return false
  end
  while self:readDigit() do end
  return true
end

function Parser:readNumber()
  self:startCapture()
  self:readChar(45)
  local firstDigit = self.current
  if not self:readDigit() then
    self.hasError = true
    return nil
  end
  if firstDigit ~= 48 then
    while self:readDigit() do end
  end
  self:readFraction()
  self:readExponent()
  return JsonNumber.new(self:endCapture())
end

function Parser:readArray()
  self:read()
  local arr = JsonArray.new()
  self:skipWhiteSpace()
  if self:readChar(93) then return arr end
  while true do
    self:skipWhiteSpace()
    local v = self:readValue()
    if v == nil then return nil end
    arr:add(v)
    self:skipWhiteSpace()
    if not self:readChar(44) then break end
  end
  if not self:readChar(93) then
    self.hasError = true
    return nil
  end
  return arr
end

function Parser:readObject()
  self:read()
  local obj = JsonObject.new()
  self:skipWhiteSpace()
  if self:readChar(125) then return obj end
  while true do
    self:skipWhiteSpace()
    local name = self:readName()
    if self.hasError then return nil end
    self:skipWhiteSpace()
    if not self:readChar(58) then
      self.hasError = true
      return nil
    end
    self:skipWhiteSpace()
    local v = self:readValue()
    if v == nil then return nil end
    obj:add(name, v)
    self:skipWhiteSpace()
    if not self:readChar(44) then break end
  end
  if not self:readChar(125) then
    self.hasError = true
    return nil
  end
  return obj
end

function Parser:readValue()
  local c = self.current
  if c == 110 then return self:readNull() end
  if c == 116 then return self:readTrue() end
  if c == 102 then return self:readFalse() end
  if c == 34 then return self:readString() end
  if c == 91 then return self:readArray() end
  if c == 123 then return self:readObject() end
  if c == 45 or (c >= 48 and c <= 57) then return self:readNumber() end
  self.hasError = true
  return nil
end

function Parser:parse()
  self:read()
  self:skipWhiteSpace()
  local result = self:readValue()
  self:skipWhiteSpace()
  if self.current ~= -1 or self.hasError then return nil end
  return result
end

local function buildPayload()
  local recA =
    '{"type":"Feature","id":101,"active":true,"retired":false,"meta":null,' ..
    '"name":"sector\\talpha\\n\\"core\\"","geometry":{"type":"Polygon",' ..
    '"coordinates":[[[-122.4194,37.7749,1.25e2],[-122.4089,37.7812,-0.5e1],[-122.3991,37.7695,0]]]},' ..
    '"properties":{"score":98.625,"rank":1,"tags":["fast","pure","awfy/json"]}}'
  local recB =
    '{"type":"Feature","id":202,"active":false,"retired":true,"meta":{"nested":[1,2,3,true,false,null]},' ..
    '"name":"sector\\\\beta\\/edge","geometry":{"type":"LineString",' ..
    '"coordinates":[[13.4050,52.5200,3.14159e0],[2.3522,48.8566,-42.125]]},' ..
    '"properties":{"score":-17.5,"rank":2,"tags":["parser","descent","deterministic"]}}'
  local parts = { '{"type":"FeatureCollection","version":1,"features":[' }
  for i = 0, 31 do
    if i > 0 then parts[#parts + 1] = "," end
    parts[#parts + 1] = recA
    parts[#parts + 1] = ","
    parts[#parts + 1] = recB
  end
  parts[#parts + 1] = "]}"
  return table.concat(parts)
end

local PAYLOAD = buildPayload()

local M = {}

function M.main(inner)
  local iters = inner < 1 and 1 or inner
  local checksum = 0
  for i = 1, iters do
    local parser = Parser.new(PAYLOAD)
    local root = parser:parse()
    if root == nil or not root:isObject() then return -1 end
    if root:size() ~= 3 then return -1 end
    local feats = root:get("features")
    if feats == nil or not feats:isArray() then return -1 end
    if feats:size() ~= 64 then return -1 end
    checksum = tobit(imul32(checksum, 31) + root:checksum())
  end
  return checksum
end

return M
