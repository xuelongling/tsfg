-- SPDX-License-Identifier: MIT
-- Idiomatic LuaJIT FFI snapshot-cow-100k benchmark (600 frames, 100,000 entities x 16 B = 1.6 MB).
-- Reports us/frame & total ms for both full-copy naive ring (ffi.copy 1.6 MB) and 4,096-entity
-- page-CoW ring (64 KB dirty page copy, shared cdata pointers for remaining 24 pages).

local bit = require("bit")
local ffi = require("ffi")

ffi.cdef[[
  typedef struct { float px, py, vx, vy; } Entity16;
]]

local N = 100000
local FRAMES = 600
local PAGE_SIZE = 4096
local NUM_PAGES = math.floor((N + PAGE_SIZE - 1) / PAGE_SIZE) -- 25
local RING_CAP = 64
local FULL_BYTES = N * 16
local PAGE_BYTES = PAGE_SIZE * 16

local bits_u = ffi.new("union { float f; uint32_t u; }")
local function f32_bits(v) bits_u.f = v; return bit.tobit(bits_u.u) end

local function seed_flat(buf)
  for i = 0, N - 1 do
    buf[i].px = (bit.band(i, 1023) - 512) * 0.25
    buf[i].py = (bit.band(i * 3, 1023) - 512) * 0.125
    buf[i].vx = 0.25
    buf[i].vy = -0.125
  end
end

local function checksum_flat(buf)
  local chk = 0
  for i = 0, N - 1 do
    chk = bit.bxor(bit.bxor(bit.tobit(chk * 31), f32_bits(buf[i].px)), f32_bits(buf[i].py))
  end
  return bit.tobit(chk)
end

local function checksum_pages(pages)
  local chk = 0
  for i = 0, N - 1 do
    local p = pages[math.floor(i / PAGE_SIZE) + 1]
    local k = i % PAGE_SIZE
    chk = bit.bxor(bit.bxor(bit.tobit(chk * 31), f32_bits(p[k].px)), f32_bits(p[k].py))
  end
  return bit.tobit(chk)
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

local function run_cow(frames)
  local now_ns = make_now_ns()

  -- 1. Full-copy naive ring (ffi.copy 1.6 MB/frame)
  local live_full = ffi.new("Entity16[?]", N)
  seed_flat(live_full)
  local full_ring = {}
  for r = 1, RING_CAP do full_ring[r] = ffi.new("Entity16[?]", N) end

  local tf0 = now_ns()
  for f = 0, frames - 1 do
    ffi.copy(full_ring[(f % RING_CAP) + 1], live_full, FULL_BYTES)
    local page = f % NUM_PAGES
    local start_i = page * PAGE_SIZE
    local end_i = start_i + PAGE_SIZE
    if end_i > N then end_i = N end
    for i = start_i, end_i - 1 do
      live_full[i].px = live_full[i].px + live_full[i].vx
      live_full[i].py = live_full[i].py + live_full[i].vy
    end
  end
  local tf1 = now_ns()
  local full_ms = (tf1 - tf0) / 1e6
  local full_chk = checksum_flat(live_full)

  -- 2. 4,096-entity page-CoW ring (64 KB dirty page copy, shared refs for remaining 24 pages)
  seed_flat(live_full)
  local live_pages = {}
  for p = 0, NUM_PAGES - 1 do
    local pg = ffi.new("Entity16[?]", PAGE_SIZE)
    local start_i = p * PAGE_SIZE
    local count = N - start_i
    if count > PAGE_SIZE then count = PAGE_SIZE end
    ffi.copy(pg, live_full + start_i, count * 16)
    live_pages[p + 1] = pg
  end
  local cow_ring = {}
  for r = 1, RING_CAP do cow_ring[r] = {} end

  local tc0 = now_ns()
  for f = 0, frames - 1 do
    local slot = cow_ring[(f % RING_CAP) + 1]
    for p = 1, NUM_PAGES do slot[p] = live_pages[p] end
    local page = (f % NUM_PAGES) + 1
    local copy = ffi.new("Entity16[?]", PAGE_SIZE)
    ffi.copy(copy, live_pages[page], PAGE_BYTES)
    local count = N - (page - 1) * PAGE_SIZE
    if count > PAGE_SIZE then count = PAGE_SIZE end
    for k = 0, count - 1 do
      copy[k].px = copy[k].px + copy[k].vx
      copy[k].py = copy[k].py + copy[k].vy
    end
    live_pages[page] = copy
  end
  local tc1 = now_ns()
  local cow_ms = (tc1 - tc0) / 1e6
  local cow_chk = checksum_pages(live_pages)
  if full_chk ~= cow_chk then
    io.stderr:write(string.format("CHECKSUM_MISMATCH full=%d cow=%d\n", full_chk, cow_chk))
    os.exit(3)
  end

  io.stdout:write(string.format(
    '{"status":"ok","entities":%d,"frames":%d,"ringCap":%d,"checksum":%d,' ..
    '"fullCopyTotalMs":%.4f,"fullCopyUsPerFrame":%.3f,' ..
    '"cow4096PageTotalMs":%.4f,"cow4096PageUsPerFrame":%.3f}\n',
    N, frames, RING_CAP, cow_chk,
    full_ms, full_ms * 1000.0 / frames,
    cow_ms, cow_ms * 1000.0 / frames
  ))
end

if arg and arg[0] and arg[0]:find("snapshot%-cow%-ref%.lua$") then
  local frames = FRAMES
  local i = 1
  while i <= #arg do
    if arg[i] == "--frames" and i + 1 <= #arg then i = i + 1; frames = tonumber(arg[i]) or FRAMES
    elseif arg[i] == "--smoke" then frames = FRAMES end
    i = i + 1
  end
  run_cow(frames)
  return
end

return { main = function() run_cow(FRAMES); return 0 end }
