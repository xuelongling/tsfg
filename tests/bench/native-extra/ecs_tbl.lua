
local ffi = require("ffi")
local N = 100000
local FRAMES = 60
local dt = 1.0 + 2^-23
local px, py, vx, vy = {}, {}, {}, {}
local function seed()
  for i = 1, N do
    px[i] = ((i % 512) - 256) * 0.25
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
    for i = 1, N do
      px[i] = px[i] + vx[i] * dt
      py[i] = py[i] + vy[i] * dt
    end
  end
  ffi.C.clock_gettime(1, ts1)
  local ms = tonumber(ts1.tv_sec - ts0.tv_sec) * 1000.0 + tonumber(ts1.tv_nsec - ts0.tv_nsec) / 1e6
  samples[r] = string.format("%.4f", ms)
end
print("[" .. table.concat(samples, ",") .. "]")
