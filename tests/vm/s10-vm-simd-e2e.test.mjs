// SPDX-License-Identifier: MIT
// Phase 5 S10 End-to-End Verification & 100k-Entity Benchmark Suite:
//   1. Real TS `@component` + `@system` -> `tsfgc --emit r05-bytecode` -> `.tbc` opcode audit:
//      - `integrate` (`p.x = p.x + v.vx * dt; p.y = p.y + v.vy * dt`) lowers to `184` (`ecs_chunk_len`)
//        + 2x `190` (`vcol_scale_add_f32`) with `defer_fuel=1,0` and `refRegMask === 0n`
//      - `mulAdd` -> `184` + `189` (`vcol_mul_add_f32`)
//      - `addF32Cols` -> `184` + `185` (`vcol_add_f32`)
//      - `checkedDiv` -> `184` + `194` (`vcol_div_i32`)
//      - `addF64Cols` -> `184` + `195` (`vcol_add_f64`)
//      - `branchingClamp` (branching `if` body) falls back cleanly to scalar loop with `184` + `152`/`153`
//        (ZERO `OP_ARRAY_LEN` on `chunkCtx`)
//   2. 100,000-entity x 60-frame bit-exact parity (`0` ULP drift, identical SHA-256) across:
//      - VM `vcol_*` (auto / AVX2 8-wide)
//      - VM `vcol_*` (`TSFG_FORCE_ISA=x86-64-v2`, SSE2 4-wide)
//      - Native AOT `tsfg_sys_integrate_v2` (x86-64-v2)
//      - Native AOT `tsfg_sys_integrate_avx2` (AVX2 zero-FMA)
//      plus `checkedDiv` exact first-trap lane parity vs `tsfg_sys_checkedDiv_v2`,
//      `branchingClamp` scalar `OP_ECS_CHUNK_LEN` execution parity, and throughput telemetry.
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { REPO_ROOT, resolveTempDir, resolveZigCacheEnv, resolveZigExe } from '../../compiler/tsfg-paths.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const SHARED_MODE = IS_WIN ? 'dll' : 'so';
const SHARED_EXT = IS_WIN ? 'dll' : 'so';
const CORE_IR_LIB_NAME = IS_WIN ? 'tsfg_core_ir.dll' : 'libtsfg_core_ir.so';
const WORK_DIR = resolveTempDir('s10-vm-simd-e2e');

function resolveBinDir() {
  const candidates = [
    process.env.TSFG_TEST_BIN_DIR,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin') : null,
    process.env.TSFG_LINUX_BUILD_DIR,
    process.env.TSFG_BUILD_ROOT ? path.join(process.env.TSFG_BUILD_ROOT, IS_WIN ? 'runtime' : 'linux-x64') : null,
    path.join(os.homedir(), '.local', 'tsfg-build', 'linux-x64'),
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin'),
    path.join(REPO_ROOT, 'zig-out', 'bin'),
  ].filter(Boolean);
  for (const dir of candidates) {
    if (existsSync(path.join(dir, `tsfgc${EXE_EXT}`))) return dir;
  }
  return null;
}

function resolveToolEnv() {
  const binDir = resolveBinDir();
  assert.ok(
    binDir,
    'tsfgc binary not found; set TSFG_TEST_BIN_DIR, TSFG_SDK_ROOT, or TSFG_LINUX_BUILD_DIR',
  );
  const tsfgc = path.join(binDir, `tsfgc${EXE_EXT}`);
  const tsfgVm = path.join(binDir, `tsfg-vm${EXE_EXT}`);
  const env = { ...process.env };
  const frontend = path.join(binDir, `tsfg-frontend${EXE_EXT}`);
  if (!env.TSFG_FRONTEND_EXE && existsSync(frontend)) env.TSFG_FRONTEND_EXE = frontend;
  const coreLib = path.join(binDir, CORE_IR_LIB_NAME);
  if (!env.TSFG_CORE_IR_LIB && !env.TSFG_CORE_IR_DLL && existsSync(coreLib)) {
    env.TSFG_CORE_IR_LIB = coreLib;
  }
  const coreExe = path.join(binDir, `tsfg-core-ir${EXE_EXT}`);
  if (!env.TSFG_CORE_IR_EXE && existsSync(coreExe)) env.TSFG_CORE_IR_EXE = coreExe;
  const rtLib = path.join(binDir, IS_WIN ? 'tsfg_runtime.lib' : 'libtsfg_runtime.a');
  if (!env.TSFG_RUNTIME_LIB && existsSync(rtLib)) env.TSFG_RUNTIME_LIB = rtLib;
  if (!IS_WIN) {
    env.LD_LIBRARY_PATH = env.LD_LIBRARY_PATH ? `${binDir}:${env.LD_LIBRARY_PATH}` : binDir;
  }
  return { binDir, tsfgc, tsfgVm, env };
}

function runCmd(bin, args, env, opts = {}) {
  return spawnSync(bin, args, {
    cwd: opts.cwd ?? REPO_ROOT,
    env,
    input: opts.input,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
}

/**
 * Minimal canonical `TSFGR05B` v3 binary parser extracting function names, `refRegMask`, and opcodes.
 */
function parseTbcFunctions(buf) {
  assert.equal(buf.subarray(0, 8).toString('ascii'), 'TSFGR05B', 'bad .tbc magic');
  const ver = buf.readUInt32LE(8);
  assert.equal(ver, 3, 'expected TSFGR05B v3');
  let off = 48; // header = 48 bytes
  off += 32 * 3; // module_id, abi_hash, static_schema_hash
  off += 8; // code_version
  off += 2; // total_globals
  const capCount = buf.readUInt16LE(off); off += 2 + capCount * 4;
  const f64Count = buf.readUInt16LE(off); off += 2 + f64Count * 8;
  const strCount = buf.readUInt16LE(off); off += 2;
  for (let i = 0; i < strCount; i++) {
    const slen = buf.readUInt32LE(off); off += 4 + slen * 2;
  }
  const typeCount = buf.readUInt16LE(off); off += 2;
  for (let i = 0; i < typeCount; i++) {
    off += 4 + 1 + 2 + 2;
    const vtLen = buf.readUInt16LE(off); off += 2 + vtLen * 4;
  }
  const fnCount = buf.readUInt16LE(off); off += 2;
  const fns = [];
  for (let i = 0; i < fnCount; i++) {
    off += 32; // functionId
    const paramCount = buf.readUInt16LE(off); off += 2;
    const regCount = buf.readUInt16LE(off); off += 2;
    const refRegMask = buf.readBigUInt64LE(off); off += 8;
    const isExported = buf.readUInt8(off) !== 0; off += 1;
    const nameLen = buf.readUInt16LE(off); off += 2;
    const name = buf.subarray(off, off + nameLen).toString('utf8'); off += nameLen;
    off += 32 * 3; // sigHash, effectHash, captureLayoutHash
    const handlerCount = buf.readUInt16LE(off); off += 2 + handlerCount * 13;
    const opCount = buf.readUInt32LE(off); off += 4;
    const ops = [];
    for (let k = 0; k < opCount; k++) {
      ops.push({
        op: buf.readUInt8(off),
        flags: buf.readUInt8(off + 1),
        dst: buf.readUInt16LE(off + 2),
        a: buf.readUInt16LE(off + 4),
        b: buf.readUInt16LE(off + 6),
        imm32: buf.readInt32LE(off + 8),
      });
      off += 20;
    }
    fns.push({ index: i, name, isExported, paramCount, regCount, refRegMask, ops });
  }
  return fns;
}

const SYSTEM_TS_SRC = `
@component
class Pos { x: f32 = 0.0; y: f32 = 0.0; }

@component
class Vel { vx: f32 = 0.0; vy: f32 = 0.0; }

@component
class Acc { ax: f32 = 0.0; ay: f32 = 0.0; }

@component
class OutI32 { q: i32 = 0; }

@component
class InI32 { a: i32 = 0; b: i32 = 1; }

@component
class Pos64 { x: f64 = 0.0; }

@component
class Vel64 { vx: f64 = 0.0; }

@system
export function integrate(q: Query<[Write<Pos>, Read<Vel>]>, dt: f32): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx * dt;
    p.y = p.y + v.vy * dt;
  }
}

@system
export function mulAdd(q: Query<[Write<Pos>, Read<Vel>, Read<Acc>]>): void {
  for (const [p, v, a] of q) {
    p.x = p.x + v.vx * a.ax;
  }
}

@system
export function addF32Cols(q: Query<[Write<Pos>, Read<Vel>]>): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx;
  }
}

@system
export function checkedDiv(q: Query<[Write<OutI32>, Read<InI32>]>): void {
  for (const [o, inp] of q) {
    o.q = inp.a / inp.b;
  }
}

@system
export function addF64Cols(q: Query<[Write<Pos64>, Read<Vel64>]>): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx;
  }
}

@system
export function branchingClamp(q: Query<[Write<Pos>, Read<Vel>]>, dt: f32): void {
  for (const [p, v] of q) {
    const nx: f32 = p.x + v.vx * dt;
    if (nx > 100.0) {
      p.x = 100.0;
    } else {
      p.x = nx;
    }
  }
}

export function main(): i32 {
  return 0;
}
`;

const HARNESS_ZIG_SRC = `// SPDX-License-Identifier: MIT
const std = @import("std");
const rt = @import("rt");

const bc = rt.bytecode;
const vm = rt.vm;
const core_rt = rt.core_rt;
const platform = rt.platform;
const ecs = rt.ecs;
const dispatch_simd = vm.interpreter.dispatch_simd;

const NativeIntegrate2DFn = *const fn ([*]f32, [*]f32, [*]const f32, [*]const f32, i32, f32) callconv(.c) i32;
const NativeCheckedDivFn = *const fn ([*]i32, [*]const i32, [*]const i32, i32) callconv(.c) i32;

fn seedWorld(alloc: std.mem.Allocator, count: usize) !struct { world: ecs.DynamicEcsWorld, pos_id: u32, vel_id: u32 } {
    var world = ecs.DynamicEcsWorld.init(alloc);
    errdefer world.deinit();
    const pos_id = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_id = try world.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const mask = ecs.DynamicEcsWorld.maskFor(pos_id) | ecs.DynamicEcsWorld.maskFor(vel_id);
    for (0..count) |i| {
        const e = try world.spawn(mask);
        if (i == 0) {
            // FMA-sensitive triplet: -(1 + 2^-22) + (1 + 2^-23) * (1 + 2^-23) = 0.0 strict, 2^-46 with FMA
            try world.setFieldF32(e, pos_id, 0, @bitCast(@as(u32, 0xbf800002)));
            try world.setFieldF32(e, pos_id, 1, @bitCast(@as(u32, 0x80000000))); // -0.0
            try world.setFieldF32(e, vel_id, 0, @bitCast(@as(u32, 0x3f800001)));
            try world.setFieldF32(e, vel_id, 1, @bitCast(@as(u32, 0x80000000))); // -0.0
        } else if (i == 1) {
            // Subnormals
            try world.setFieldF32(e, pos_id, 0, @bitCast(@as(u32, 0x00000001)));
            try world.setFieldF32(e, pos_id, 1, @bitCast(@as(u32, 0x80000001)));
            try world.setFieldF32(e, vel_id, 0, @bitCast(@as(u32, 0x00000003)));
            try world.setFieldF32(e, vel_id, 1, @bitCast(@as(u32, 0x80000003)));
        } else {
            const px: f32 = @as(f32, @floatFromInt(@as(i32, @intCast(i % 512)) - 256)) * 0.25 + 1.0e-5 * @as(f32, @floatFromInt(i % 17));
            const py: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i * 7) % 512)) - 256)) * 0.125;
            const vx: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i % 11))) - 5)) * 0.5 + 0.0009765625;
            const vy: f32 = @as(f32, @floatFromInt(@as(i32, @intCast((i % 9))) - 4)) * 0.375;
            try world.setFieldF32(e, pos_id, 0, px);
            try world.setFieldF32(e, pos_id, 1, py);
            try world.setFieldF32(e, vel_id, 0, vx);
            try world.setFieldF32(e, vel_id, 1, vy);
        }
    }
    return .{ .world = world, .pos_id = pos_id, .vel_id = vel_id };
}

fn hashPosColumns(world: *const ecs.DynamicEcsWorld, pos_id: u32) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (world.archetypes.items[0].chunks.items) |ch| {
        const col = ch.findColumnConst(pos_id).?;
        h.update(col.field_buffers[0][0 .. ch.len * 4]);
        h.update(col.field_buffers[1][0 .. ch.len * 4]);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn ticksToMs(ticks: i64, freq: i64) f64 {
    return @as(f64, @floatFromInt(@max(@as(i64, 1), ticks))) * 1000.0 / @as(f64, @floatFromInt(@max(@as(i64, 1), freq)));
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.InvalidArgs;
    const tbc_path = args[1];
    const lib_path = args[2];
    const entity_count: usize = if (args.len >= 4) try std.fmt.parseInt(usize, args[3], 10) else 100_000;
    const frames: usize = if (args.len >= 5) try std.fmt.parseInt(usize, args[4], 10) else 60;

    const tbc_bytes = try std.Io.Dir.cwd().readFileAlloc(io, tbc_path, alloc, .limited(16 * 1024 * 1024));
    defer alloc.free(tbc_bytes);
    var mod = try bc.verifyAndPredecode(alloc, tbc_bytes, null);
    defer mod.deinit();

    const int_idx = mod.findFunctionByName("integrate") orelse return error.MissingIntegrate;
    const div_idx = mod.findFunctionByName("checkedDiv") orelse return error.MissingCheckedDiv;
    const br_idx = mod.findFunctionByName("branchingClamp") orelse return error.MissingBranchingClamp;
    const int_fid = mod.functions[int_idx].function_id;
    const div_fid = mod.functions[div_idx].function_id;
    const br_fid = mod.functions[br_idx].function_id;

    const lib = platform.openLibrary(alloc, lib_path) orelse return error.OpenLibraryFailed;
    defer platform.closeLibrary(lib);
    const aot_v2: NativeIntegrate2DFn = @ptrCast(@alignCast(platform.lookupSymbol(lib, "tsfg_sys_integrate_v2") orelse return error.MissingSymV2));
    const aot_avx2: NativeIntegrate2DFn = @ptrCast(@alignCast(platform.lookupSymbol(lib, "tsfg_sys_integrate_avx2") orelse return error.MissingSymAvx2));
    const aot_div_v2: NativeCheckedDivFn = @ptrCast(@alignCast(platform.lookupSymbol(lib, "tsfg_sys_checkedDiv_v2") orelse return error.MissingSymDivV2));

    const r06 = try core_rt.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer r06.destroy();
    const inst = try vm.VmInstance.create(r06, &mod, &r06.capabilities, .{});
    defer inst.destroy();

    const dt_f32: f32 = @bitCast(@as(u32, 0x3f800001)); // 1 + 2^-23 (FMA-sensitive!)
    const dt_val = vm.TypedVal.fromF32Bits(@bitCast(dt_f32));
    const lim = vm.RequestLimits{ .semantic_fuel = 1000, .physical_instructions = 100_000, .use_superinstructions = true };
    const freq = platform.ticksPerSecond();

    // 1. Seed three identical 100,000-entity DynamicEcsWorlds
    var s_vm = try seedWorld(alloc, entity_count);
    defer s_vm.world.deinit();
    var s_v2 = try seedWorld(alloc, entity_count);
    defer s_v2.world.deinit();
    var s_av = try seedWorld(alloc, entity_count);
    defer s_av.world.deinit();

    const chunks_vm = s_vm.world.archetypes.items[0].chunks.items;
    const chunks_v2 = s_v2.world.archetypes.items[0].chunks.items;
    const chunks_av = s_av.world.archetypes.items[0].chunks.items;

    const binds = try alloc.alloc(dispatch_simd.DynamicChunkBinding, chunks_vm.len);
    defer alloc.free(binds);
    const cids = try alloc.alloc(u32, chunks_vm.len);
    defer alloc.free(cids);
    for (chunks_vm, 0..) |ch, ci| {
        binds[ci] = .{};
        const ctx = try binds[ci].bind(ch, &.{
            .{ .comp_id = s_vm.pos_id, .writable = true },
            .{ .comp_id = s_vm.vel_id, .writable = false },
        }, false);
        cids[ci] = try inst.registerEcsChunk(ctx);
    }

    // 2. Execute 60 frames on VM vcol_*, AOT x86-64-v2, and AOT AVX2 (zero-FMA)
    const t0 = platform.monotonicTicks();
    for (0..frames) |_| {
        for (cids) |cid| {
            const res = inst.callFunction(int_fid, &.{ vm.TypedVal.fromI32(@intCast(cid)), dt_val }, lim, null);
            if (res.status != .ok) return error.VmIntegrateFailed;
        }
    }
    const t1 = platform.monotonicTicks();

    for (0..frames) |_| {
        for (chunks_v2) |ch| {
            const pc = ch.findColumn(s_v2.pos_id).?;
            const vc = ch.findColumn(s_v2.vel_id).?;
            const px: [*]f32 = @ptrCast(@alignCast(pc.field_buffers[0].ptr));
            const py: [*]f32 = @ptrCast(@alignCast(pc.field_buffers[1].ptr));
            const vx: [*]const f32 = @ptrCast(@alignCast(vc.field_buffers[0].ptr));
            const vy: [*]const f32 = @ptrCast(@alignCast(vc.field_buffers[1].ptr));
            _ = aot_v2(px, py, vx, vy, @intCast(ch.len), dt_f32);
        }
    }
    const t2 = platform.monotonicTicks();

    const host_has_avx2 = ecs.isa_dispatch.probeHostIsa().hw_avx2_usable;
    var t3 = t2;
    if (host_has_avx2) {
        for (0..frames) |_| {
            for (chunks_av) |ch| {
                const pc = ch.findColumn(s_av.pos_id).?;
                const vc = ch.findColumn(s_av.vel_id).?;
                const px: [*]f32 = @ptrCast(@alignCast(pc.field_buffers[0].ptr));
                const py: [*]f32 = @ptrCast(@alignCast(pc.field_buffers[1].ptr));
                const vx: [*]const f32 = @ptrCast(@alignCast(vc.field_buffers[0].ptr));
                const vy: [*]const f32 = @ptrCast(@alignCast(vc.field_buffers[1].ptr));
                _ = aot_avx2(px, py, vx, vy, @intCast(ch.len), dt_f32);
            }
        }
        t3 = platform.monotonicTicks();
    }

    const sha_vm = hashPosColumns(&s_vm.world, s_vm.pos_id);
    const sha_v2 = hashPosColumns(&s_v2.world, s_v2.pos_id);
    const sha_av = if (host_has_avx2) hashPosColumns(&s_av.world, s_av.pos_id) else sha_v2;

    // 3. Verify checkedDiv exact first-trap lane parity (div-by-0 traps at lane 5) and R01 INT32_MIN/-1 wrap parity (lane 7 == INT32_MIN, no trap)
    var checked_div_ok = true;
    const SENTINEL: i32 = 0x5A5A5A5A;
    for ([_]struct { lane: usize, min_ov: bool }{ .{ .lane = 5, .min_ov = false }, .{ .lane = 7, .min_ov = true } }) |tc| {
        var num: [19]i32 align(16) = undefined;
        var den: [19]i32 align(16) = undefined;
        for (0..19) |i| {
            num[i] = @intCast((i + 1) * 40);
            den[i] = 4;
        }
        if (tc.min_ov) {
            num[tc.lane] = std.math.minInt(i32);
            den[tc.lane] = -1;
        } else {
            den[tc.lane] = 0;
        }
        var out_vm: [19]i32 align(16) = [_]i32{SENTINEL} ** 19;
        var out_aot: [19]i32 align(16) = [_]i32{SENTINEL} ** 19;
        const rc = aot_div_v2(&out_aot, &num, &den, 19);
        const aot_trap_row: usize = if (rc < 0) @intCast(-rc - 1) else 999;

        const out_fbs = [_][]align(16) u8{std.mem.sliceAsBytes(&out_vm)};
        const in_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&num), std.mem.sliceAsBytes(&den) };
        const div_cols = [_]vm.EcsColSlice{
            .{ .ptr = out_fbs[0].ptr, .stride = 4, .row_count = 19, .writable = true, .field_kinds = &.{.i32}, .soa_field_buffers = &out_fbs },
            .{ .ptr = in_fbs[0].ptr, .stride = 8, .row_count = 19, .writable = false, .field_kinds = &.{ .i32, .i32 }, .soa_field_buffers = &in_fbs },
        };
        const div_ctx = vm.EcsChunkContext{ .cols = &div_cols, .row_count = 19 };
        inst.clearEcsChunks();
        const dcid = try inst.registerEcsChunk(&div_ctx);
        const dres = inst.callFunction(div_fid, &.{vm.TypedVal.fromI32(@intCast(dcid))}, lim, null);
        if (tc.min_ov) {
            if (dres.status != .ok or rc != 19 or out_vm[tc.lane] != std.math.minInt(i32) or out_aot[tc.lane] != std.math.minInt(i32)) {
                checked_div_ok = false;
            }
        } else {
            if (dres.status != .trap or !std.mem.eql(u8, dres.code, "r01-t-divide-zero") or aot_trap_row != tc.lane) {
                checked_div_ok = false;
            }
        }
        if (!std.mem.eql(i32, &out_vm, &out_aot)) checked_div_ok = false;
    }

    // 4. Verify branchingClamp (scalar fallback using OP_ECS_CHUNK_LEN 184) executes accurately
    var branching_ok = true;
    var bx: [12]f32 align(16) = .{ 90, 99, 100, 50, -20, 98, 101, 0, 80, 95, 110, 40 };
    var by: [12]f32 align(16) = [_]f32{0.0} ** 12;
    var bvx: [12]f32 align(16) = .{ 20, 4, 2, 10, 5, 10, 5, 200, 60, 20, -40, 120 };
    var bvy: [12]f32 align(16) = [_]f32{0.0} ** 12;
    var bx_exp = bx;
    for (0..12) |i| {
        const nx: f32 = bx_exp[i] + bvx[i] * 0.5;
        bx_exp[i] = if (nx > 100.0) 100.0 else nx;
    }
    const bp_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&bx), std.mem.sliceAsBytes(&by) };
    const bv_fbs = [_][]align(16) u8{ std.mem.sliceAsBytes(&bvx), std.mem.sliceAsBytes(&bvy) };
    const bcols = [_]vm.EcsColSlice{
        .{ .ptr = bp_fbs[0].ptr, .stride = 8, .row_count = 12, .writable = true, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &bp_fbs },
        .{ .ptr = bv_fbs[0].ptr, .stride = 8, .row_count = 12, .writable = false, .field_kinds = &.{ .f32, .f32 }, .soa_field_buffers = &bv_fbs },
    };
    const bctx = vm.EcsChunkContext{ .cols = &bcols, .row_count = 12 };
    inst.clearEcsChunks();
    const bcid = try inst.registerEcsChunk(&bctx);
    const bres = inst.callFunction(br_fid, &.{ vm.TypedVal.fromI32(@intCast(bcid)), vm.TypedVal.fromF32Bits(@bitCast(@as(f32, 0.5))) }, lim, null);
    if (bres.status != .ok or !std.mem.eql(u8, std.mem.sliceAsBytes(&bx), std.mem.sliceAsBytes(&bx_exp))) {
        branching_ok = false;
    }

    const vm_ms = ticksToMs(t1 - t0, freq);
    const aot_v2_ms = ticksToMs(t2 - t1, freq);
    const aot_avx2_ms = if (host_has_avx2) ticksToMs(t3 - t2, freq) else aot_v2_ms;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    try out.print(
        alloc,
        "{{\\"status\\":\\"ok\\",\\"activeIsa\\":\\"{s}\\",\\"hostAvx2\\":{s},\\"entities\\":{d},\\"frames\\":{d},\\"sha256VmVcol\\":\\"{s}\\",\\"sha256AotV2\\":\\"{s}\\",\\"sha256AotAvx2\\":\\"{s}\\",\\"vmVcolMs\\":{d:.3},\\"aotV2Ms\\":{d:.3},\\"aotAvx2Ms\\":{d:.3},\\"vmToAotV2Ratio\\":{d:.3},\\"vmToAotAvx2Ratio\\":{d:.3},\\"checkedDivOk\\":{s},\\"branchingFallbackOk\\":{s}}}\\n",
        .{
            ecs.isa_dispatch.activeIsa().name(),
            if (host_has_avx2) "true" else "false",
            entity_count,
            frames,
            sha_vm,
            sha_v2,
            sha_av,
            vm_ms,
            aot_v2_ms,
            aot_avx2_ms,
            vm_ms / @max(0.001, aot_v2_ms),
            vm_ms / @max(0.001, aot_avx2_ms),
            if (checked_div_ok) "true" else "false",
            if (branching_ok) "true" else "false",
        },
    );
    const stdout_file = std.Io.File.stdout();
    var wbuf: [4096]u8 = undefined;
    var writer = stdout_file.writer(io, &wbuf);
    try writer.interface.writeAll(out.items);
    try writer.interface.flush();
}
`;

test('S10 E2E: real TS @system lowers to OP_ECS_CHUNK_LEN (184) + vcol_* (185..195), passes verifier, and achieves 100k-entity x 60-frame bit-exact parity with dual-ISA AOT', async () => {
  await rm(WORK_DIR, { recursive: true, force: true });
  await mkdir(WORK_DIR, { recursive: true });

  const { tsfgc, tsfgVm, env } = resolveToolEnv();
  const tsPath = path.join(WORK_DIR, 'systems.ts');
  const tbcPath = path.join(WORK_DIR, 'systems.tbc');
  const libPath = path.join(WORK_DIR, `systems.${SHARED_EXT}`);
  const harnessZigPath = path.join(WORK_DIR, 's10_harness.zig');
  const harnessExePath = path.join(WORK_DIR, `s10_harness${EXE_EXT}`);

  await writeFile(tsPath, SYSTEM_TS_SRC, 'utf8');
  await writeFile(harnessZigPath, HARNESS_ZIG_SRC, 'utf8');

  // 1. Emit `.tbc` from real TypeScript `@system` definitions
  const emitRun = runCmd(tsfgc, ['--ts', tsPath, '--emit', 'r05-bytecode', '--out', tbcPath], env);
  assert.equal(emitRun.status, 0, `emit r05-bytecode failed:\n${emitRun.stderr}\n${emitRun.stdout}`);
  const tbcBytes = await readFile(tbcPath);

  // 2. Verify with standalone `tsfg-vm --verify-only`
  if (existsSync(tsfgVm)) {
    const verRun = runCmd(tsfgVm, ['--verify-only'], env, { input: tbcBytes });
    assert.equal(verRun.status, 0, `tsfg-vm --verify-only failed:\n${verRun.stderr}\n${verRun.stdout}`);
    const verJson = JSON.parse(verRun.stdout.trim());
    assert.equal(verJson.status, 'verified');
    assert.equal(verJson.version, 3);
  }

  // 3. Audit exact lowered opcodes in `.tbc`
  const fns = parseTbcFunctions(tbcBytes);
  const byName = new Map(fns.map((f) => [f.name, f]));

  const fnIntegrate = byName.get('integrate');
  assert.ok(fnIntegrate, 'integrate @system missing in .tbc');
  assert.equal(fnIntegrate.refRegMask, 0n, 'pure-scalar @system integrate must have refRegMask === 0');
  assert.ok(fnIntegrate.ops.some((o) => o.op === 184), 'integrate must emit OP_ECS_CHUNK_LEN (184)');
  const scaleAddOps = fnIntegrate.ops.filter((o) => o.op === 190);
  assert.equal(scaleAddOps.length, 2, 'integrate must emit 2x vcol_scale_add_f32 (190) for pos.x and pos.y');
  assert.equal((scaleAddOps[0].dst >> 12) & 1, 1, 'first vcol_scale_add_f32 must set defer_fuel=1');
  assert.equal((scaleAddOps[1].dst >> 12) & 1, 0, 'final vcol_scale_add_f32 must set defer_fuel=0');
  assert.equal(fnIntegrate.ops.filter((o) => o.op === 152 || o.op === 153).length, 0, 'vectorized integrate must not emit scalar ecs_col_get/set');

  assert.ok(byName.get('mulAdd')?.ops.some((o) => o.op === 189), 'mulAdd must emit vcol_mul_add_f32 (189)');
  assert.ok(byName.get('addF32Cols')?.ops.some((o) => o.op === 185), 'addF32Cols must emit vcol_add_f32 (185)');
  assert.ok(byName.get('checkedDiv')?.ops.some((o) => o.op === 194), 'checkedDiv must emit vcol_div_i32 (194)');
  assert.ok(byName.get('addF64Cols')?.ops.some((o) => o.op === 195), 'addF64Cols must emit vcol_add_f64 (195)');

  const fnBranch = byName.get('branchingClamp');
  assert.ok(fnBranch, 'branchingClamp @system missing in .tbc');
  assert.ok(fnBranch.ops.some((o) => o.op === 184), 'branchingClamp scalar fallback must emit OP_ECS_CHUNK_LEN (184)');
  assert.ok(fnBranch.ops.some((o) => o.op === 152), 'branchingClamp scalar fallback must emit ecs_col_get (152)');
  assert.ok(fnBranch.ops.some((o) => o.op === 153), 'branchingClamp scalar fallback must emit ecs_col_set (153)');
  assert.equal(fnBranch.ops.filter((o) => o.op === 48).length, 0, 'branchingClamp must NOT emit OP_ARRAY_LEN (48) on chunkCtx');

  // 4. Compile dual-ISA AOT shared library (`tsfg_sys_integrate_v2`, `_avx2`, `tsfg_sys_checkedDiv_v2`)
  const aotRun = runCmd(
    tsfgc,
    ['aot', tsPath, '--entry', 'main', '--mode', SHARED_MODE, '--profile', 'release-lto', '--out', libPath],
    env,
  );
  assert.equal(aotRun.status, 0, `tsfgc aot failed:\n${aotRun.stderr}\n${aotRun.stdout}`);
  assert.ok(existsSync(libPath), `expected AOT library at ${libPath}`);

  // 5. Build ReleaseFast 100k-entity x 60-frame parity & throughput harness
  const zigExe = resolveZigExe();
  const zigEnv = resolveZigCacheEnv(env);
  const buildArgs = [
    'build-exe',
    '-fllvm',
    '-OReleaseFast',
    ...(IS_WIN ? [] : ['-lc']),
    `-femit-bin=${harnessExePath}`,
    '--dep', 'rt',
    `-Mroot=${harnessZigPath}`,
    `-Mrt=${path.join(REPO_ROOT, 'runtime', 'tsfg-runtime.zig')}`,
  ];
  const buildRun = runCmd(zigExe, buildArgs, zigEnv);
  assert.equal(buildRun.status, 0, `zig build-exe harness failed:\n${buildRun.stderr}\n${buildRun.stdout}`);

  // 6. Execute 100,000 entities x 60 frames under auto ISA (AVX2 on AVX2 hosts) AND forced x86-64-v2 (SSE2)
  const autoRun = runCmd(harnessExePath, [tbcPath, libPath, '100000', '60'], env);
  assert.equal(autoRun.status, 0, `s10 harness (auto) failed:\n${autoRun.stderr}\n${autoRun.stdout}`);
  const autoJson = JSON.parse(autoRun.stdout.trim());

  const v2Run = runCmd(harnessExePath, [tbcPath, libPath, '100000', '60'], {
    ...env,
    TSFG_FORCE_ISA: 'x86-64-v2',
  });
  assert.equal(v2Run.status, 0, `s10 harness (x86-64-v2) failed:\n${v2Run.stderr}\n${v2Run.stdout}`);
  const v2Json = JSON.parse(v2Run.stdout.trim());

  assert.equal(autoJson.status, 'ok');
  assert.equal(v2Json.status, 'ok');
  assert.equal(v2Json.activeIsa, 'x86-64-v2');
  assert.equal(autoJson.checkedDivOk, true, 'checkedDiv first-trap lane parity failed');
  assert.equal(v2Json.checkedDivOk, true, 'checkedDiv (v2) first-trap lane parity failed');
  assert.equal(autoJson.branchingFallbackOk, true, 'branchingClamp scalar OP_ECS_CHUNK_LEN fallback failed');
  assert.equal(v2Json.branchingFallbackOk, true, 'branchingClamp (v2) scalar fallback failed');

  // 0 ULP drift: 100% bit-identical SHA-256 across ALL 4 tiers (VM AVX2 === VM SSE2 === AOT v2 === AOT AVX2)
  assert.equal(autoJson.sha256VmVcol, autoJson.sha256AotV2, 'VM vcol_* (auto) SHA-256 must match AOT x86-64-v2');
  assert.equal(autoJson.sha256VmVcol, autoJson.sha256AotAvx2, 'VM vcol_* (auto) SHA-256 must match AOT AVX2');
  assert.equal(v2Json.sha256VmVcol, autoJson.sha256AotV2, 'VM vcol_* (TSFG_FORCE_ISA=x86-64-v2) SHA-256 must match AOT x86-64-v2');

  // Report measured 100k-entity x 60-frame VM vcol_* vs AOT throughput telemetry
  console.log('[S10-100k-60f-bench]', JSON.stringify({
    autoIsa: autoJson.activeIsa,
    vmVcolMs: autoJson.vmVcolMs,
    vmVcolV2Ms: v2Json.vmVcolMs,
    aotV2Ms: autoJson.aotV2Ms,
    aotAvx2Ms: autoJson.aotAvx2Ms,
    vmToAotV2Ratio: autoJson.vmToAotV2Ratio,
    vmToAotAvx2Ratio: autoJson.vmToAotAvx2Ratio,
    sha256: autoJson.sha256VmVcol,
  }));
});
