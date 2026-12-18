-- SPDX-License-Identifier: MIT
local bit = require("bit")
local M = {}

local function mandelbrot(size)
  local sum = 0
  local byteAcc = 0
  local bitNum = 0

  local y = 0
  while y < size do
    local ci = (2.0 * y / size) - 1.0
    local x = 0

    while x < size do
      local zrzr = 0.0
      local zi = 0.0
      local zizi = 0.0
      local cr = (2.0 * x / size) - 1.5

      local z = 0
      local notDone = true
      local escape = 0

      while notDone and z < 50 do
        local zr = zrzr - zizi + cr
        zi = 2.0 * zr * zi + ci

        zrzr = zr * zr
        zizi = zi * zi

        if zrzr + zizi > 4.0 then
          notDone = false
          escape = 1
        end
        z = z + 1
      end

      byteAcc = bit.lshift(byteAcc, 1) + escape
      bitNum = bitNum + 1

      if bitNum == 8 then
        sum = bit.bxor(sum, byteAcc)
        byteAcc = 0
        bitNum = 0
      elseif x == size - 1 then
        byteAcc = bit.lshift(byteAcc, 8 - bitNum)
        sum = bit.bxor(sum, byteAcc)
        byteAcc = 0
        bitNum = 0
      end
      x = x + 1
    end
    y = y + 1
  end
  return sum
end

function M.main(inner)
  local size = (inner and inner > 0) and inner or 500
  local res = mandelbrot(size)
  if size == 500 and res ~= 191 then
    return -1
  end
  if size == 750 and res ~= 50 then
    return -1
  end
  if size == 1 and res ~= 128 then
    return -1
  end
  return bit.tobit(res)
end

return M
