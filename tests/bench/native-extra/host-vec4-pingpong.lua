-- SPDX-License-Identifier: MIT
-- LuaJIT FFI ping-pong against vec4_host.dll (100,000 calls passing ffi.new("float[4]")).

local bit = require("bit")
local ffi = require("ffi")

ffi.cdef[[
  void host_step_vec4(const float *in4, float *out4, int32_t i);
]]

local dll_path = os.getenv("VEC4_HOST_DLL")
if not dll_path or dll_path == "" then
  dll_path = (ffi.os == "Windows") and "vec4_host.dll" or "./libvec4_host.so"
end
local lib = ffi.load(dll_path)

local buf_a = ffi.new("float[4]")
local buf_b = ffi.new("float[4]")
local bits_u = ffi.new("union { float f; uint32_t u; }")

local function f32_bits(v)
  bits_u.f = v
  return bit.tobit(bits_u.u)
end

local function main(inner)
  local calls = (inner and inner > 0) and inner or 100000
  buf_a[0], buf_a[1], buf_a[2], buf_a[3] = 1.0, -0.5, 0.25, 2.0
  buf_b[0], buf_b[1], buf_b[2], buf_b[3] = 0.0, 0.0, 0.0, 0.0
  local cur, nxt = buf_a, buf_b
  for i = 0, calls - 1 do
    lib.host_step_vec4(cur, nxt, i)
    cur, nxt = nxt, cur
  end
  return bit.bxor(bit.bxor(f32_bits(cur[0]), f32_bits(cur[1])), bit.bxor(f32_bits(cur[2]), f32_bits(cur[3])))
end

if arg and arg[0] and arg[0]:find("host%-vec4%-pingpong%.lua$") then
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
  local chk = main(100000)
  local t1 = now_ns()
  io.stdout:write(string.format('{"status":"ok","checksum":%d,"firstIterNs":%.2f,"samplesNs":[%.2f]}\n', chk, t1 - t0, t1 - t0))
  return
end

return { main = main }
