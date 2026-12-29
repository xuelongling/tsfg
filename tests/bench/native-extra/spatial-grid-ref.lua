-- SPDX-License-Identifier: MIT
-- Idiomatic LuaJIT FFI flat-array spatial-grid-100k benchmark (100,000 points in 256x256,
-- cellSize=4.0, counting-sort rebuild + 1,000 queryRadius(r=12.0) calls).

local bit = require("bit")
local ffi = require("ffi")

local N = 100000
local QUERIES = 1000
local BUCKETS = 131072
local MASK = BUCKETS - 1
local INV_CELL = 0.25
local RADIUS = 12.0
local R2 = 144.0
local HASH_PRIME_X = 73856093
local HASH_PRIME_Y = 19349663

local xs = ffi.new("float[?]", N)
local ys = ffi.new("float[?]", N)
local qx = ffi.new("float[?]", QUERIES)
local qy = ffi.new("float[?]", QUERIES)
local offsets = ffi.new("uint32_t[?]", BUCKETS + 1)
local tmp_buckets = ffi.new("uint32_t[?]", N)
local sx = ffi.new("float[?]", N)
local sy = ffi.new("float[?]", N)
local sh = ffi.new("uint32_t[?]", N)
local seen_stamp = ffi.new("uint32_t[?]", N)
local query_epoch = 0

local rng = 0x12345678
local function next_u32()
  local x = rng
  x = bit.bxor(x, bit.lshift(x, 13))
  x = bit.bxor(x, bit.rshift(x, 17))
  x = bit.bxor(x, bit.lshift(x, 5))
  rng = x
  return bit.band(x, 0xFFFF)
end

local scale = 1.0 / 256.0
for i = 0, N - 1 do
  xs[i] = next_u32() * scale
  ys[i] = next_u32() * scale
end
for q = 0, QUERIES - 1 do
  qx[q] = next_u32() * scale
  qy[q] = next_u32() * scale
end

local function rebuild()
  ffi.fill(offsets, (BUCKETS + 1) * 4, 0)
  for i = 0, N - 1 do
    local cx = math.floor(xs[i] * INV_CELL)
    local cy = math.floor(ys[i] * INV_CELL)
    local b = bit.band(bit.bxor(bit.tobit(cx * HASH_PRIME_X), bit.tobit(cy * HASH_PRIME_Y)), MASK)
    tmp_buckets[i] = b
    offsets[b] = offsets[b] + 1
  end
  local running = 0
  for b = 0, BUCKETS - 1 do
    running = running + offsets[b]
    offsets[b] = running
  end
  offsets[BUCKETS] = running
  for i = N - 1, 0, -1 do
    local b = tmp_buckets[i]
    local dst = offsets[b] - 1
    offsets[b] = dst
    sx[dst] = xs[i]
    sy[dst] = ys[i]
    sh[dst] = i
  end
end

local function query_radius(cx, cy)
  query_epoch = query_epoch + 1
  local epoch = query_epoch
  local min_cx = math.floor((cx - RADIUS) * INV_CELL)
  local max_cx = math.floor((cx + RADIUS) * INV_CELL)
  local min_cy = math.floor((cy - RADIUS) * INV_CELL)
  local max_cy = math.floor((cy + RADIUS) * INV_CELL)
  local hits = 0
  for gy = min_cy, max_cy do
    local hy = bit.tobit(gy * HASH_PRIME_Y)
    for gx = min_cx, max_cx do
      local b = bit.band(bit.bxor(bit.tobit(gx * HASH_PRIME_X), hy), MASK)
      local s = offsets[b]
      local e = offsets[b + 1]
      for i = s, e - 1 do
        local dx = sx[i] - cx
        local dy = sy[i] - cy
        if (dx * dx + dy * dy) <= R2 then
          local id = sh[i]
          if seen_stamp[id] ~= epoch then
            seen_stamp[id] = epoch
            hits = hits + 1
          end
        end
      end
    end
  end
  return hits
end

local function make_now_ns()
  if ffi.os == "Windows" then
    ffi.cdef[[
      int QueryPerformanceCounter(int64_t *lpPerformanceCount);
      int QueryPerformanceFrequency(int64_t *lpFrequency);
    ]]
    local qpc = ffi.new("int64_t[1]")
    local qpf = ffi.new("int64_t[1]")
    ffi.C.QueryPerformanceFrequency(qpf)
    local sc = 1e9 / tonumber(qpf[0])
    return function() ffi.C.QueryPerformanceCounter(qpc); return tonumber(qpc[0]) * sc end
  else
    ffi.cdef[[
      typedef long time_t;
      struct timespec { time_t tv_sec; long tv_nsec; };
      int clock_gettime(int clk_id, struct timespec *tp);
    ]]
    local ts = ffi.new("struct timespec")
    return function() ffi.C.clock_gettime(1, ts); return tonumber(ts.tv_sec) * 1e9 + tonumber(ts.tv_nsec) end
  end
end

local function run_split(warmup, iters)
  local now_ns = make_now_ns()
  local total_hits = 0
  for _ = 1, warmup do
    rebuild()
    local h = 0
    for q = 0, QUERIES - 1 do h = h + query_radius(qx[q], qy[q]) end
    total_hits = h
  end
  local r_ms, q_ms, samples_ns = {}, {}, {}
  for it = 1, iters do
    local t0 = now_ns()
    rebuild()
    local t1 = now_ns()
    local h = 0
    for q = 0, QUERIES - 1 do h = h + query_radius(qx[q], qy[q]) end
    local t2 = now_ns()
    total_hits = h
    local rm = (t1 - t0) / 1e6
    local qm = (t2 - t1) / 1e6
    r_ms[it] = rm
    q_ms[it] = qm
    samples_ns[it] = string.format("%.2f", (rm + qm) * 1e6)
  end
  table.sort(r_ms)
  table.sort(q_ms)
  local mid = math.floor(iters / 2) + 1
  local mr, mq = r_ms[mid], q_ms[mid]
  io.stdout:write(string.format(
    '{"status":"ok","checksum":%d,"totalHits":%d,"rebuildMs":%.4f,"queryMs":%.4f,"totalMs":%.4f,"samplesNs":[%s]}\n',
    bit.tobit(total_hits), total_hits, mr, mq, mr + mq, table.concat(samples_ns, ",")
  ))
end

local function main()
  rebuild()
  local total_hits = 0
  for q = 0, QUERIES - 1 do
    total_hits = total_hits + query_radius(qx[q], qy[q])
  end
  return bit.tobit(total_hits)
end

if arg and arg[0] and arg[0]:find("spatial%-grid%-ref%.lua$") then
  local warmup, iters = 1, 5
  local i = 1
  while i <= #arg do
    if arg[i] == "--warmup" and i + 1 <= #arg then i = i + 1; warmup = tonumber(arg[i]) or 1
    elseif arg[i] == "--iters" and i + 1 <= #arg then i = i + 1; iters = tonumber(arg[i]) or 5
    elseif arg[i] == "--smoke" then warmup = 0; iters = 1 end
    i = i + 1
  end
  run_split(warmup, math.max(1, iters))
  return
end

return { main = main }
