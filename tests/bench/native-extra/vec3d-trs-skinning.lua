-- SPDX-License-Identifier: MIT
-- Idiomatic LuaJIT FFI implementation of vec3d-trs-skinning (64 steps x 1,024 joints).
-- Preallocated float[16] matrices (zero steady-state allocations). Works via harness-luajit.lua
-- or standalone with portable Windows QPC / Linux clock_gettime timing.

local bit = require("bit")
local ffi = require("ffi")

local parent_trs = ffi.new("float[16]")
local local_mat = ffi.new("float[16]")
local world_mat = ffi.new("float[16]")

local function write_mat4_trs(out, tx, ty, tz, qx, qy, qz, qw)
  local x2, y2, z2 = qx + qx, qy + qy, qz + qz
  local xx, xy, xz = qx * x2, qx * y2, qx * z2
  local yy, yz, zz = qy * y2, qy * z2, qz * z2
  local wx, wy, wz = qw * x2, qw * y2, qw * z2
  out[0] = 1.0 - (yy + zz)
  out[1] = xy + wz
  out[2] = xz - wy
  out[3] = 0.0
  out[4] = xy - wz
  out[5] = 1.0 - (xx + zz)
  out[6] = yz + wx
  out[7] = 0.0
  out[8] = xz + wy
  out[9] = yz - wx
  out[10] = 1.0 - (xx + yy)
  out[11] = 0.0
  out[12] = tx
  out[13] = ty
  out[14] = tz
  out[15] = 1.0
end

local function mul_mat4(out, a, b)
  for col = 0, 3 do
    local off = col * 4
    local bx, by, bz, bw = b[off], b[off + 1], b[off + 2], b[off + 3]
    for row = 0, 3 do
      out[off + row] =
        (a[row] * bx + a[4 + row] * by) +
        (a[8 + row] * bz + a[12 + row] * bw)
    end
  end
end

local function trunc_i32(x)
  if x >= 0 then
    return bit.tobit(math.floor(x))
  end
  return bit.tobit(math.ceil(x))
end

local function step_hierarchy(joints, step_idx)
  local angle_base = step_idx * 0.03125
  local half = angle_base * 0.5
  local qx, qy, qz, qw = 0.0, math.sin(half), 0.0, math.cos(half)
  write_mat4_trs(parent_trs, 1.25, -0.5, 2.0, qx, qy, qz, qw)

  local acc_x, acc_y, acc_z = 0.0, 0.0, 0.0
  for i = 0, joints - 1 do
    local fi = i * 0.00390625
    local lx, ly, lz = fi, fi * 0.5, 1.0 - fi
    local tx = 2.0 * (qy * lz - qz * ly)
    local ty = 2.0 * (qz * lx - qx * lz)
    local tz = 2.0 * (qx * ly - qy * lx)
    local rx = lx + qw * tx + (qy * tz - qz * ty)
    local ry = ly + qw * ty + (qz * tx - qx * tz)
    local rz = lz + qw * tz + (qx * ty - qy * tx)

    write_mat4_trs(local_mat, rx, ry, rz, qx, qy, qz, qw)
    mul_mat4(world_mat, parent_trs, local_mat)

    local px = (world_mat[0] * lx + world_mat[4] * ly) + (world_mat[8] * lz + world_mat[12])
    local py = (world_mat[1] * lx + world_mat[5] * ly) + (world_mat[9] * lz + world_mat[13])
    local pz = (world_mat[2] * lx + world_mat[6] * ly) + (world_mat[10] * lz + world_mat[14])
    acc_x = acc_x + px
    acc_y = acc_y + py
    acc_z = acc_z + pz
  end
  local ix = trunc_i32(acc_x * 16.0)
  local iy = trunc_i32(acc_y * 16.0)
  local iz = trunc_i32(acc_z * 16.0)
  return bit.bxor(bit.bxor(ix, iy), iz)
end

local function main(inner)
  local steps = (inner and inner > 0) and inner or 64
  local chk = 0
  for s = 0, steps - 1 do
    chk = bit.bxor(bit.tobit(chk * 31), step_hierarchy(1024, s))
  end
  return bit.tobit(chk)
end

if arg and arg[0] and arg[0]:find("vec3d%-trs%-skinning%.lua$") then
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
  local chk = main(64)
  local t1 = now_ns()
  io.stdout:write(string.format('{"status":"ok","checksum":%d,"firstIterNs":%.2f,"samplesNs":[%.2f]}\n', chk, t1 - t0, t1 - t0))
  return
end

return { main = main }
