-- SPDX-License-Identifier: MIT
-- High-precision benchmark runner for LuaJIT (`luajit` and `luajit -joff`).
-- Usage: luajit [-joff] harness-luajit.lua <bench.lua> --warmup <W> --iters <N> --inner <K> [--min-ms <M>]

local bit = require("bit")
local ok_ffi, ffi = pcall(require, "ffi")

local now_ns
if ok_ffi then
  if ffi.os == "Windows" then
    ffi.cdef[[
      int QueryPerformanceCounter(int64_t *lpPerformanceCount);
      int QueryPerformanceFrequency(int64_t *lpFrequency);
    ]]
    local qpc = ffi.new("int64_t[1]")
    local qpf = ffi.new("int64_t[1]")
    ffi.C.QueryPerformanceFrequency(qpf)
    local scale = 1e9 / tonumber(qpf[0])
    now_ns = function()
      ffi.C.QueryPerformanceCounter(qpc)
      return tonumber(qpc[0]) * scale
    end
  else
    ffi.cdef[[
      typedef long time_t;
      struct timespec {
        time_t tv_sec;
        long tv_nsec;
      };
      int clock_gettime(int clk_id, struct timespec *tp);
    ]]
    local ts = ffi.new("struct timespec")
    local CLOCK_MONOTONIC = 1
    now_ns = function()
      ffi.C.clock_gettime(CLOCK_MONOTONIC, ts)
      return tonumber(ts.tv_sec) * 1e9 + tonumber(ts.tv_nsec)
    end
  end
else
  now_ns = function()
    return os.clock() * 1e9
  end
end

local function read_peak_rss_kb()
  local f = io.open("/proc/self/status", "r")
  if not f then return 0 end
  local rss = 0
  for line in f:lines() do
    local kb = line:match("^VmHWM:%s+(%d+)%s+kB")
    if kb then
      rss = tonumber(kb) or 0
      break
    end
  end
  f:close()
  return rss
end

local bench_path = nil
local warmup = 3
local iters = 15
local inner = 1
local min_ms = 0
local max_sample_ms = 0

local i = 1
while i <= #arg do
  local a = arg[i]
  if a == "--warmup" and i + 1 <= #arg then
    i = i + 1
    warmup = tonumber(arg[i]) or 3
  elseif a == "--iters" and i + 1 <= #arg then
    i = i + 1
    iters = tonumber(arg[i]) or 15
  elseif a == "--inner" and i + 1 <= #arg then
    i = i + 1
    inner = tonumber(arg[i]) or 1
  elseif a == "--min-ms" and i + 1 <= #arg then
    i = i + 1
    min_ms = tonumber(arg[i]) or 0
  elseif a == "--max-sample-ms" and i + 1 <= #arg then
    i = i + 1
    max_sample_ms = tonumber(arg[i]) or 0
  elseif a:sub(1, 2) ~= "--" and not bench_path then
    bench_path = a
  end
  i = i + 1
end

if not bench_path then
  io.stderr:write("harness-luajit: missing benchmark script path\n")
  os.exit(2)
end
if warmup < 0 then warmup = 0 end
if iters < 1 then iters = 1 end
if inner < 1 then inner = 1 end

local load_t0 = now_ns()
local mod = dofile(bench_path)
local load_t1 = now_ns()
local module_load_ns = math.max(0, load_t1 - load_t0)

local entry = nil
if type(mod) == "table" and type(mod.main) == "function" then
  entry = mod.main
elseif type(mod) == "function" then
  entry = mod
end
if not entry then
  io.stderr:write("harness-luajit: script does not return { main = function(inner) ... }\n")
  os.exit(2)
end

local blackhole = 0

-- Cold first iteration
local cold_t0 = now_ns()
local expected = bit.tobit(entry(inner))
local cold_t1 = now_ns()
blackhole = bit.bxor(blackhole, expected)
local first_iter_ns = math.max(0, cold_t1 - cold_t0)
local first_iter_ms = first_iter_ns / 1e6

-- Adaptive budget for multi-second workloads
local eff_warmup = warmup
local eff_iters = iters
local reuse_cold = false
if max_sample_ms > 0 and first_iter_ms * (warmup + iters) > max_sample_ms then
  if first_iter_ms >= max_sample_ms then
    reuse_cold = true
    eff_warmup = 0
    eff_iters = 1
  else
    if first_iter_ms >= 2000 then
      eff_warmup = math.min(warmup, 1)
    end
    eff_iters = math.max(1, math.min(iters, math.floor(max_sample_ms / first_iter_ms)))
  end
end

local batch = 1
local samples = {}
if reuse_cold then
  samples[1] = string.format("%.2f", first_iter_ns)
else
  local est_iter_ns = first_iter_ns
  for _ = 1, eff_warmup do
    local wt0 = now_ns()
    local c = bit.tobit(entry(inner))
    local wt1 = now_ns()
    blackhole = bit.bxor(blackhole, c)
    if c ~= expected then
      io.stderr:write(string.format("CHECKSUM_MISMATCH during warmup: expected=%d got=%d\n", expected, c))
      os.exit(3)
    end
    est_iter_ns = math.max(0, wt1 - wt0)
  end

  if min_ms > 0 then
    local target_ns = min_ms * 1e6
    local safe_iter = math.max(est_iter_ns, 50)
    if safe_iter * eff_iters < target_ns then
      batch = math.min(200000, math.max(1, math.ceil(target_ns / (safe_iter * eff_iters))))
    end
  end

  for idx = 1, eff_iters do
    local t0 = now_ns()
    for _ = 1, batch do
      local c = bit.tobit(entry(inner))
      blackhole = bit.bxor(blackhole, c)
      if c ~= expected then
        io.stderr:write(string.format("CHECKSUM_MISMATCH during iter %d: expected=%d got=%d\n", idx, expected, c))
        os.exit(3)
      end
    end
    local t1 = now_ns()
    samples[idx] = string.format("%.2f", math.max(0, t1 - t0) / batch)
  end
end

local peak_rss_kb = read_peak_rss_kb()
io.stdout:write(string.format(
  '{"status":"ok","checksum":%d,"moduleLoadNs":%.2f,"firstIterNs":%.2f,"batch":%d,"samplesNs":[%s],"peakRssKb":%d,"sink":%d}\n',
  expected,
  module_load_ns,
  first_iter_ns,
  batch,
  table.concat(samples, ","),
  peak_rss_kb,
  bit.band(blackhole, 0)
))
io.stdout:flush()
