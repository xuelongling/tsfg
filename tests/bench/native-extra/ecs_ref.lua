-- SPDX-License-Identifier: MIT
-- Portable LuaJIT FFI SoA ECS benchmark (100,000 entities x 60 frames = 6,000,000 updates).
-- Exact seed matching s10_harness.zig + deterministic f32 bit-XOR checksum.
-- Portable Windows QPC / Linux clock_gettime timer; works standalone or via harness-luajit.lua.

local bit = require("bit")
local ffi = require("ffi")

local N = 100000
local u = ffi.new("union { uint32_t u; float f; }")
local function bits_to_f32(b) u.u = b; return u.f end
local dt = bits_to_f32(0x3f800001)

local px = ffi.new("float[?]", N)
local py = ffi.new("float[?]", N)
local vx = ffi.new("float[?]", N)
local vy = ffi.new("float[?]", N)
local px_u32 = ffi.cast("uint32_t*", px)
local py_u32 = ffi.cast("uint32_t*", py)

local function seed()
  px[0] = bits_to_f32(0xbf800002); py[0] = bits_to_f32(0x80000000)
  vx[0] = bits_to_f32(0x3f800001); vy[0] = bits_to_f32(0x80000000)
  px[1] = bits_to_f32(0x00000001); py[1] = bits_to_f32(0x80000001)
  vx[1] = bits_to_f32(0x00000003); vy[1] = bits_to_f32(0x80000003)
  for i = 2, N - 1 do
    px[i] = ((i % 512) - 256) * 0.25 + 1.0e-5 * (i % 17)
    py[i] = (((i * 7) % 512) - 256) * 0.125
    vx[i] = ((i % 11) - 5) * 0.5 + 0.0009765625
    vy[i] = ((i % 9) - 4) * 0.375
  end
end

local function main(inner)
  local frames = (inner and inner > 0) and inner or 60
  seed()
  for _ = 1, frames do
    for i = 0, N - 1 do
      px[i] = px[i] + vx[i] * dt
      py[i] = py[i] + vy[i] * dt
    end
  end
  local chk = 0
  for i = 0, N - 1 do
    chk = bit.bxor(bit.bxor(bit.tobit(chk * 31), bit.tobit(px_u32[i])), bit.tobit(py_u32[i]))
  end
  return bit.tobit(chk)
end

if arg and arg[0] and arg[0]:find("ecs_ref%.lua$") then
  local now_ns
  if ffi.os == "Windows" then
    ffi.cdef[[
      int QueryPerformanceCounter(int64_t *lpPerformanceCount);
      int QueryPerformanceFrequency(int64_t *lpFrequency);
    ]]
    local qpc = ffi.new("int64_t[1]")
    local qpf = ffi.new("int64_t[1]")
    ffi.C.QueryPerformanceFrequency(qpf)
    local scale = 1e9 / tonumber(qpf[0])
    now_ns = function() ffi.C.QueryPerformanceCounter(qpc); return tonumber(qpc[0]) * scale end
  else
    ffi.cdef[[
      typedef long time_t;
      struct timespec { time_t tv_sec; long tv_nsec; };
      int clock_gettime(int clk_id, struct timespec *tp);
    ]]
    local ts = ffi.new("struct timespec")
    now_ns = function() ffi.C.clock_gettime(1, ts); return tonumber(ts.tv_sec) * 1e9 + tonumber(ts.tv_nsec) end
  end
  local t0 = now_ns()
  local chk = main(60)
  local t1 = now_ns()
  io.stdout:write(string.format('{"status":"ok","checksum":%d,"firstIterNs":%.2f,"samplesNs":[%.2f]}\n', chk, t1 - t0, t1 - t0))
  return
end

return { main = main }
