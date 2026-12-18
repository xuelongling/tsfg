
local ffi = require("ffi")
local N = 100000
local FRAMES = 60
local u = ffi.new("union { uint32_t u; float f; }")
local function bitsToF32(b) u.u = b; return u.f end
local dt = bitsToF32(0x3f800001)
local px = ffi.new("float[?]", N)
local py = ffi.new("float[?]", N)
local vx = ffi.new("float[?]", N)
local vy = ffi.new("float[?]", N)
local function seed()
  px[0] = bitsToF32(0xbf800002); py[0] = bitsToF32(0x80000000)
  vx[0] = bitsToF32(0x3f800001); vy[0] = bitsToF32(0x80000000)
  px[1] = bitsToF32(0x00000001); py[1] = bitsToF32(0x80000001)
  vx[1] = bitsToF32(0x00000003); vy[1] = bitsToF32(0x80000003)
  for i = 2, N - 1 do
    px[i] = ((i % 512) - 256) * 0.25 + 1.0e-5 * (i % 17)
    py[i] = (((i * 7) % 512) - 256) * 0.125
    vx[i] = ((i % 11) - 5) * 0.5 + 0.0009765625
    vy[i] = ((i % 9) - 4) * 0.375
  end
end
ffi.cdef[[
  typedef long time_t;
  struct timespec { time_t tv_sec; long tv_nsec; };
  int clock_gettime(int clk_id, struct timespec *tp);
]]
local ts0 = ffi.new("struct timespec")
local ts1 = ffi.new("struct timespec")
local samples = {}
for r = 1, 5 do
  seed()
  ffi.C.clock_gettime(1, ts0)
  for f = 1, FRAMES do
    for i = 0, N - 1 do
      px[i] = px[i] + vx[i] * dt
      py[i] = py[i] + vy[i] * dt
    end
  end
  ffi.C.clock_gettime(1, ts1)
  local ms = tonumber(ts1.tv_sec - ts0.tv_sec) * 1000.0 + tonumber(ts1.tv_nsec - ts0.tv_nsec) / 1e6
  samples[r] = string.format("%.4f", ms)
end
print("[" .. table.concat(samples, ",") .. "]")
