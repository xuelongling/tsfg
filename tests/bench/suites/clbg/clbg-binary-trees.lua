-- SPDX-License-Identifier: MIT
-- Computer Language Benchmarks Game: binary-trees (1:1 mirror of clbg-binary-trees.ts)
local bit = require("bit")
local lshift = bit.lshift
local tobit = bit.tobit

local function bottom_up_tree(depth)
  if depth > 0 then
    local next_d = depth - 1
    return { bottom_up_tree(next_d), bottom_up_tree(next_d) }
  end
  return { false, false }
end

local function item_check(node)
  local l = node[1]
  local r = node[2]
  if not l or not r then
    return 1
  end
  return 1 + item_check(l) + item_check(r)
end

local M = {}

function M.main(inner)
  local min_depth = 4
  local max_depth = inner < min_depth + 2 and (min_depth + 2) or inner
  local stretch_depth = max_depth + 1

  local total_check = item_check(bottom_up_tree(stretch_depth))
  local long_lived_tree = bottom_up_tree(max_depth)

  for depth = min_depth, max_depth, 2 do
    local iterations = lshift(1, max_depth - depth + min_depth)
    local check = 0
    for _ = 1, iterations do
      check = check + item_check(bottom_up_tree(depth))
    end
    total_check = tobit(total_check + check)
  end

  total_check = tobit(total_check + item_check(long_lived_tree))
  return total_check
end

return M
