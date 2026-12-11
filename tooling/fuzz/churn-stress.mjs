// SPDX-License-Identifier: MIT
// E9 / R13 High-Churn Concurrency Stress Submodule:
//   Layer A: Persistent `tsfg-runtime --serve` session interleaving live `FunctionCell` hot-reload
//            patches (bytecode, native DLL, rollback, and fail-closed invalid rejections), `.tmeta`
//            live tweaks (broadcast, transactional rollback, stale entity handles), E5 `With`/`Without`
//            + `Changed<T>` steady-frame skips & S3 `.tmeta` wake-ups, and 4-worker ECS steps.
//   Layer B: Multi-threaded native Zig runtime stress probe directly linking `runtime/tsfg-runtime.zig`:
//            - Moving young-gen GC stress (`gc_stress_interval = 16`) with live survivor + old->young
//              write barriers + `HandleTable` relocation & stale generation rejection
//            - 3 concurrent `FunctionCell` reader threads vs rapid valid/invalid hot-reload publishes
//              checking version/body coherence and 100% epoch reclamation (`retired == 0`)
//            - 4-worker `PersistentThreadPool` with 256-byte per-worker `ValueArena` OOM (`ArenaOverflow`)
//              and expired-span (`SpanExpired`) traps + cooperative mid-flight `CancelToken` cancellation
//            - E5 `CommandBuffer` concurrent `spawn`/`despawn`/`addComponent`/`removeComponent` under
//              mid-wave `CancelToken` cancellation (verifying clean abort/discard), `Changed<T>` steady
//              skips + S3 `.tmeta` live tweak wake-ups & rollback non-dirtying, 1T vs 4T SHA-256
//              determinism, and `DebugAllocator` zero-leak verification.
import { existsSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import {
  analyzeQueryConflictGraph,
  compileComponentSchemas,
  emitEcsTmeta,
} from '../../compiler/ecs-query-compiler.mjs';
import {
  REPO_ROOT,
  resolveZigCacheEnv,
} from '../../compiler/tsfg-paths.mjs';
import { TsLiveHotReloadSession } from '../compiler-service/ts-live-hot-reload.mjs';

function buildNativeStressProbeZigSource(seed, rounds) {
  return `// SPDX-License-Identifier: MIT
const std = @import("std");
const engine = @import("tsfg_rt");
const bc = engine.bytecode;
const vm = engine.vm;
const rt_mod = engine.core_rt;
const hr_mod = engine.hot_reload;
const ecs = engine.ecs;

fn makeAllocLoopBytecode(allocator: std.mem.Allocator, fid: [32]u8, iter_count: i32) ![]u8 {
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 1, .end = 2 },
        .{ .op = .new_obj, .dst = 8, .a = 2, .b = 1, .imm32 = 78, .start = 3, .end = 4 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 5, .end = 6 },
        .{ .op = .const_i32, .dst = 2, .imm32 = iter_count, .start = 7, .end = 8 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1, .start = 9, .end = 10 },
        .{ .op = .const_i32, .dst = 4, .imm32 = 0, .start = 11, .end = 12 },
        .{ .op = .fuel, .a = 2, .start = 13, .end = 14 },
        .{ .op = .lt_i32, .dst = 5, .a = 1, .b = 2, .start = 15, .end = 16 },
        .{ .op = .cond_br, .a = 5, .imm32 = 10, .start = 17, .end = 18 },
        .{ .op = .br, .imm32 = 17, .start = 19, .end = 20 },
        .{ .op = .new_obj, .dst = 6, .a = 2, .b = 1, .imm32 = 77, .start = 21, .end = 22 },
        .{ .op = .field_set, .dst = 1, .a = 6, .b = 0, .imm32 = 0, .start = 23, .end = 24 },
        .{ .op = .field_set, .dst = 6, .a = 8, .b = 1, .imm32 = 1, .start = 25, .end = 26 },
        .{ .op = .field_get, .dst = 7, .a = 6, .b = 0, .imm32 = 0, .start = 27, .end = 28 },
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 7, .start = 29, .end = 30 },
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 3, .start = 31, .end = 32 },
        .{ .op = .br, .imm32 = 6, .start = 33, .end = 34 },
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 0, .start = 35, .end = 36 },
        .{ .op = .ret, .a = 4, .start = 37, .end = 38 },
    };
    return bc.encodeModule(allocator, .{
        .module_id = [_]u8{0xE9} ** 32,
        .abi_hash = [_]u8{0xAA} ** 32,
        .static_schema_hash = [_]u8{0xBB} ** 32,
        .code_version = 1,
        .global_count = 0,
        .functions = &.{.{
            .function_id = fid,
            .param_count = 1,
            .reg_count = 9,
            .ref_reg_mask = 0,
            .ops = &ops,
        }},
    });
}

fn hotFnV1(_: *anyopaque, _: *const hr_mod.R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 { return a +% b +% 1; }
fn hotFnV2(_: *anyopaque, _: *const hr_mod.R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 { return a +% b +% 2; }
fn hotFnV3(_: *anyopaque, _: *const hr_mod.R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 { return a +% b +% 3; }
fn hotFnV4(_: *anyopaque, _: *const hr_mod.R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 { return a +% b +% 4; }

const ReaderCtx = struct {
    hr: *hr_mod.HotReloadRuntime,
    stop_flag: *std.atomic.Value(bool),
    started: *std.atomic.Value(u32),
    calls_done: *std.atomic.Value(u64),
    bad_results: *std.atomic.Value(u64),
    tid_seed: u32,
};

fn readerWorker(ctx: ReaderCtx) void {
    _ = ctx.started.fetchAdd(1, .acq_rel);
    var iter: u32 = 0;
    while (!ctx.stop_flag.load(.acquire) or iter < 64) : (iter += 1) {
        const a: i32 = @intCast((iter +% ctx.tid_seed) & 0xFF);
        const b: i32 = 10;
        const out = ctx.hr.invokeI32(1, a, b) catch {
            _ = ctx.bad_results.fetchAdd(1, .acq_rel);
            continue;
        };
        const expected_delta: i32 = @intCast(((out.code_version - 1) % 4) + 1);
        const expected: i32 = a +% b +% expected_delta;
        if (out.status != .ok or out.value != expected) {
            _ = ctx.bad_results.fetchAdd(1, .acq_rel);
        }
        _ = ctx.calls_done.fetchAdd(1, .acq_rel);
        if (iter > 20000) break;
    }
}

fn packF32Pair(a: f32, b: f32) [8]u8 {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], @bitCast(a), .little);
    std.mem.writeInt(u32, buf[4..8], @bitCast(b), .little);
    return buf;
}

fn packI32(v: i32) [4]u8 {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(i32, &buf, v, .little);
    return buf;
}

fn packCfg(gain: f32, mode: u8) [5]u8 {
    var buf: [5]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], @bitCast(gain), .little);
    buf[4] = mode;
    return buf;
}

const E5CmdEnv = struct {
    pos_id: u32,
    vel_id: u32,
    life_id: u32,
    buff_id: u32,
    cfg_id: u32,
    frame: u32,
    cancel_tok: ?*ecs.CancelToken = null,
    cancel_fired: *std.atomic.Value(bool),
};

fn e5CmdChurnCb(ctx: *const ecs.ChunkKernelCtx, raw: ?*anyopaque) ecs.EcsError!ecs.BatchExecOutcome {
    const env: *const E5CmdEnv = @ptrCast(@alignCast(raw.?));
    const cmds = ctx.cmds orelse return error.InvalidSystemKernel;
    const px = try ctx.bound_columns[0].fieldSliceF32(0, ctx.row_count);
    const py = try ctx.bound_columns[0].fieldSliceF32(1, ctx.row_count);
    const vx = try ctx.bound_columns[1].fieldSliceF32(0, ctx.row_count);
    const vy = try ctx.bound_columns[1].fieldSliceF32(1, ctx.row_count);
    const ttl = try ctx.bound_columns[2].fieldSliceI32(0, ctx.row_count);
    const gain = try ctx.bound_columns[3].fieldSliceF32(0, ctx.row_count);
    const has_buff = (ctx.chunk.mask & ecs.DynamicEcsWorld.maskFor(env.buff_id)) != 0;

    for (0..ctx.row_count) |r| {
        const row_u32: u32 = @intCast(r);
        const e = ctx.chunk.entities[r];
        px[r] = px[r] + vx[r] * gain[r];
        py[r] = py[r] + vy[r] * gain[r];
        ttl[r] -= 1;

        if (ttl[r] <= 0) {
            try cmds.despawn(row_u32, e);
            const np = packF32Pair(px[r] * 0.5, py[r] * 0.5);
            const nv = packF32Pair(-vx[r], vy[r] + 0.25);
            const nl = packI32(@intCast(3 + ((e.index +% env.frame) % 5)));
            const nc = packCfg(gain[r], 1);
            const child = try cmds.spawn(row_u32, &[_]ecs.ComponentPayload{
                .{ .comp_id = env.pos_id, .bytes = &np },
                .{ .comp_id = env.vel_id, .bytes = &nv },
                .{ .comp_id = env.life_id, .bytes = &nl },
                .{ .comp_id = env.cfg_id, .bytes = &nc },
            });
            const bb = packI32(@intCast(2 + (e.index & 3)));
            try cmds.addComponent(row_u32, child, env.buff_id, &bb);
            // Intentional duplicate despawn to exercise deterministic stale-handle rejection
            if ((e.index & 7) == 0) {
                try cmds.despawn(row_u32, e);
            }
        } else {
            if (!has_buff and ((e.index +% env.frame) % 5) == 0) {
                const bb = packI32(3);
                try cmds.addComponent(row_u32, e, env.buff_id, &bb);
            } else if (has_buff and ((e.index +% env.frame) % 4) == 0) {
                try cmds.removeComponent(row_u32, e, env.buff_id);
            }
        }
    }
    if (env.cancel_tok) |ct| {
        ct.cancel();
        env.cancel_fired.store(true, .release);
    }
    return .{ .processed = ctx.row_count, .used_simd = false };
}

fn runDeterministicCmdSim(allocator: std.mem.Allocator, workers: usize, det: bool, frames: usize) ![32]u8 {
    var w = ecs.DynamicEcsWorld.init(allocator);
    defer w.deinit();
    const pos_id = try w.registerComponentSchema("Pos", &.{ .{ .name = "x", .kind = .f32 }, .{ .name = "y", .kind = .f32 } });
    const vel_id = try w.registerComponentSchema("Vel", &.{ .{ .name = "vx", .kind = .f32 }, .{ .name = "vy", .kind = .f32 } });
    const life_id = try w.registerComponentSchema("Life", &.{.{ .name = "ttl", .kind = .i32 }});
    const buff_id = try w.registerComponentSchema("Buff", &.{.{ .name = "power", .kind = .i32 }});
    const cfg_id = try w.registerComponentSchema("Config", &.{ .{ .name = "gain", .kind = .f32 }, .{ .name = "mode", .kind = .u8 } });
    const base_mask = ecs.DynamicEcsWorld.maskFor(pos_id) | ecs.DynamicEcsWorld.maskFor(vel_id) | ecs.DynamicEcsWorld.maskFor(life_id) | ecs.DynamicEcsWorld.maskFor(cfg_id);
    for (0..256) |i| {
        const extra = if ((i % 3) == 0) ecs.DynamicEcsWorld.maskFor(buff_id) else 0;
        const e = try w.spawn(base_mask | extra);
        const fi: f32 = @floatFromInt(i);
        try w.setFieldF32(e, pos_id, 0, fi * 0.25);
        try w.setFieldF32(e, pos_id, 1, -fi * 0.125);
        try w.setFieldF32(e, vel_id, 0, 1.5);
        try w.setFieldF32(e, vel_id, 1, -0.5);
        try w.setFieldI32(e, life_id, 0, @intCast(2 + (i % 5)));
        try w.setFieldF32(e, cfg_id, 0, 0.5);
        try w.setFieldValue(e, cfg_id, 1, .{ .u8 = 1 });
        if (extra != 0) try w.setFieldI32(e, buff_id, 0, 3);
    }
    var dummy_flag = std.atomic.Value(bool).init(false);
    var env = E5CmdEnv{ .pos_id = pos_id, .vel_id = vel_id, .life_id = life_id, .buff_id = buff_id, .cfg_id = cfg_id, .frame = 0, .cancel_fired = &dummy_flag };
    const sys = [_]ecs.SystemDesc{.{
        .name = "e5_cmd_churn",
        .accesses = &.{
            .{ .comp_id = pos_id, .access = .write },
            .{ .comp_id = vel_id, .access = .read },
            .{ .comp_id = life_id, .access = .write },
            .{ .comp_id = cfg_id, .access = .read },
        },
        .uses_command_buffer = true,
        .kernel = .{ .callback = .{ .func = e5CmdChurnCb, .user_data = &env } },
    }};
    var sched = try ecs.buildConflictGraphSchedule(allocator, &sys);
    defer sched.deinit();
    const p = try ecs.PersistentThreadPool.createWithMode(allocator, workers, det);
    defer p.deinit();
    for (0..frames) |f| {
        env.frame = @intCast(f);
        const st = try ecs.executeSchedule(&w, p, &sched, null);
        if (st.trapped or st.cancelled) return error.DetSimFailed;
    }
    if (ecs.countSoaPackedMismatches(&w) != 0) return error.DetSoaMismatch;
    return ecs.computeWorldStateDigest(&w);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var gpa = std.heap.DebugAllocator(.{}){};
    const allocator = gpa.allocator();

    var gc_minor: u64 = 0;
    var gc_relocated: u64 = 0;
    var gc_write_barriers: u64 = 0;
    var stale_handle_rejects: u32 = 0;
    var reader_calls: u64 = 0;
    var bad_reader_results: u64 = 0;
    var hr_patches: u64 = 0;
    var hr_rejections: u64 = 0;
    var hr_reclaimed: u64 = 0;
    var hr_remaining_retired: usize = 999;
    var ecs_cancel_observed: bool = false;
    var ecs_post_cancel_completed: usize = 0;
    var arena_oom_traps: u32 = 0;
    var arena_expired_traps: u32 = 0;
    var ecs_stale_entity_rejects: u32 = 0;
    var ecs_soa_mismatches: usize = 0;
    var e5_cmd_cancel_aborted: bool = false;
    var e5_cmd_replayed: usize = 0;
    var e5_cmd_rejected_stale: usize = 0;
    var e5_changed_steady_skips: usize = 0;
    var e5_changed_tweak_wakeups: usize = 0;
    var e5_changed_rollback_clean: bool = false;
    var e5_cmd_det_match: bool = false;

    {
        // 1. Moving young-gen GC stress (gc_stress_interval = 16) + HandleTable relocation & stale rejection
        const rt = try rt_mod.R06Runtime.create(allocator, 8 * 1024 * 1024, 4096);
        defer rt.destroy();

        const live_h = try rt.allocManagedHandle(501, .class_instance, 2, 1);
        const dead_h = try rt.allocManagedHandle(502, .class_instance, 1, 0);
        const live_ptr_before = try rt.handles.resolve(live_h, 501);
        live_ptr_before.scalars[0] = 0xCAFE_BABE;
        live_ptr_before.scalars[1] = ${seed};
        try rt.handles.release(dead_h);
        const reused_h = try rt.allocManagedHandle(502, .class_instance, 1, 0);
        if (reused_h.index != dead_h.index or reused_h.generation == dead_h.generation) return error.HandleReuseBug;

        const fid = [_]u8{0x42} ** 32;
        const bc_bytes = try makeAllocLoopBytecode(allocator, fid, 160);
        defer allocator.free(bc_bytes);
        var verified = try bc.verifyAndPredecode(allocator, bc_bytes, null);
        defer verified.deinit();

        const vm_inst = try vm.VmInstance.create(rt, &verified, &rt.capabilities, .{
            .semantic_fuel = 500_000,
            .gc_stress_interval = 16,
        });
        defer vm_inst.destroy();

        for (0..4) |r| {
            const arg = vm.TypedVal.fromI32(@intCast(r + 5));
            const out = vm_inst.callFunction(fid, &.{arg}, .{
                .semantic_fuel = 500_000,
                .gc_stress_interval = 16,
            }, null);
            const expected: i32 = 12720 + @as(i32, @intCast(r + 5));
            if (out.status != .ok or out.value.asI32() != expected) return error.GcStressWrongValue;
        }
        const live_ptr_after = try rt.handles.resolve(live_h, 501);
        if (live_ptr_after.scalars[0] != 0xCAFE_BABE or live_ptr_after.scalars[1] != ${seed}) return error.GcRelocationCorrupted;
        const young_child = try rt.gc.alloc(503, .class_instance, 1, 0);
        young_child.scalars[0] = 0x1234_5678;
        const young_addr_before = @intFromPtr(young_child);
        try rt.gc.writeEdge(live_ptr_after, 0, young_child);
        try rt.gc.collectMinor();
        const live_ptr_wb = try rt.handles.resolve(live_h, 501);
        const child_after = live_ptr_wb.edges[0] orelse return error.RememberedChildLost;
        if (@intFromPtr(child_after) == young_addr_before or child_after.scalars[0] != 0x1234_5678) {
            return error.RememberedChildCorrupted;
        }
        if (rt.handles.resolve(dead_h, 502)) |_| {
            return error.StaleHandleAccepted;
        } else |err| {
            if (err != error.StaleHandle) return err;
            stale_handle_rejects += 1;
        }
        gc_minor = rt.gc.stats.minor_collections;
        gc_relocated = rt.gc.stats.objects_relocated;
        gc_write_barriers = rt.gc.stats.write_barriers_fired;

        // 2. Concurrent multi-threaded FunctionCell hot-reload + invalid rejections + epoch reclamation
        const sig = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
        const eff = "sha256:2222222222222222222222222222222222222222222222222222222222222222";
        const cap = "sha256:3333333333333333333333333333333333333333333333333333333333333333";
        const sch = "sha256:4444444444444444444444444444444444444444444444444444444444444444";
        const bad_sig = "sha256:9999999999999999999999999999999999999999999999999999999999999999";
        const good_c = hr_mod.FunctionContract{ .signature_hash = sig, .effect_hash = eff, .capture_layout_hash = cap, .static_schema_hash = sch };
        const bad_c = hr_mod.FunctionContract{ .signature_hash = bad_sig, .effect_hash = eff, .capture_layout_hash = cap, .static_schema_hash = sch };

        var hr = try hr_mod.HotReloadRuntime.init(allocator, rt, sch, &.{ 1, 2 });
        defer hr.deinit();
        try hr.registerInProcessNative(1, 1, good_c, &hotFnV1);

        var stop_readers = std.atomic.Value(bool).init(false);
        var started_readers = std.atomic.Value(u32).init(0);
        var calls_counter = std.atomic.Value(u64).init(0);
        var bad_counter = std.atomic.Value(u64).init(0);
        const fns = [_]hr_mod.NativeI32Fn{ &hotFnV1, &hotFnV2, &hotFnV3, &hotFnV4 };

        var threads: [3]std.Thread = undefined;
        for (0..3) |ti| {
            threads[ti] = try std.Thread.spawn(.{}, readerWorker, .{ReaderCtx{
                .hr = &hr,
                .stop_flag = &stop_readers,
                .started = &started_readers,
                .calls_done = &calls_counter,
                .bad_results = &bad_counter,
                .tid_seed = @intCast((${seed} +% ti * 31) & 0xFFFF),
            }});
        }
        while (started_readers.load(.acquire) < 3) {
            std.atomic.spinLoopHint();
        }

        const total_publishes: usize = ${rounds * 2};
        for (0..total_publishes) |p| {
            const ver: u64 = @intCast(p + 2);
            const target_fn = fns[(ver - 1) % fns.len];
            try hr.publishInProcessNative(1, ver, good_c, target_fn);
            if (hr.publishInProcessNative(1, ver + 1000, bad_c, &hotFnV1)) |_| {
                return error.InvalidPatchAccepted;
            } else |_| {}
            _ = hr.reclaimRetired();
            if ((p & 3) == 0) std.Thread.yield() catch {};
        }

        stop_readers.store(true, .release);
        for (threads) |th| th.join();
        _ = hr.reclaimRetired();
        hr.stop();

        reader_calls = calls_counter.load(.acquire);
        bad_reader_results = bad_counter.load(.acquire);
        hr_patches = hr.total_patches;
        hr_rejections = hr.total_rejections;
        hr_reclaimed = hr.total_reclaimed;
        hr_remaining_retired = hr.retired.items.len;

        // 3. ECS 4-worker PersistentThreadPool + CancelToken + tiny ValueArena OOM/epoch + stale tweak rollback
        const pool = try ecs.PersistentThreadPool.createWithConfig(allocator, 4, false, 256);
        defer pool.deinit();

        var oom_cnt = std.atomic.Value(u32).init(0);
        var exp_cnt = std.atomic.Value(u32).init(0);
        var cancel_tok = ecs.CancelToken{};

        const ArenaCancelCtx = struct {
            ct: *ecs.CancelToken,
            ooms: *std.atomic.Value(u32),
            exps: *std.atomic.Value(u32),
            trigger_cancel: bool,
            fn run(c: @This(), idx: usize, arena: *rt_mod.ValueArena) anyerror!void {
                const m1 = try arena.mark();
                const s1 = try arena.allocScratchSpan(rt_mod.TAG_I32, 8, true);
                try arena.scratchSpanSet(s1, 0, rt_mod.TsfgVal.fromI32(@intCast(idx)));
                const got = try arena.scratchSpanGet(s1, 0);
                if (got.asI32() != @as(i32, @intCast(idx))) return error.ArenaValueCorrupted;

                const m2 = try arena.mark();
                const s2 = try arena.allocScratchSpan(rt_mod.TAG_I32, 4, true);
                try arena.rewindToMark(m2);
                if (arena.scratchSpanGet(s2, 0)) |_| {
                    return error.ExpiredSpanAllowed;
                } else |err| {
                    if (err == error.SpanExpired) _ = c.exps.fetchAdd(1, .acq_rel) else return err;
                }

                if (arena.allocScratchSpan(rt_mod.TAG_I32, 128, true)) |_| {
                    return error.ArenaOomNotTriggered;
                } else |err| {
                    if (err == error.ArenaOverflow) _ = c.ooms.fetchAdd(1, .acq_rel) else return err;
                }
                try arena.rewindToMark(m1);

                if (c.trigger_cancel and idx >= 4) {
                    c.ct.cancel();
                }
            }
        };

        const cancel_st = try pool.parallelForWithScratch(128, &cancel_tok, ArenaCancelCtx{
            .ct = &cancel_tok,
            .ooms = &oom_cnt,
            .exps = &exp_cnt,
            .trigger_cancel = true,
        }, ArenaCancelCtx.run);
        ecs_cancel_observed = cancel_st.cancelled;

        cancel_tok.reset();
        const post_st = try pool.parallelForWithScratch(64, &cancel_tok, ArenaCancelCtx{
            .ct = &cancel_tok,
            .ooms = &oom_cnt,
            .exps = &exp_cnt,
            .trigger_cancel = false,
        }, ArenaCancelCtx.run);
        ecs_post_cancel_completed = post_st.tasks_completed;
        arena_oom_traps = oom_cnt.load(.acquire);
        arena_expired_traps = exp_cnt.load(.acquire);

        // 4. E5 CommandBuffer concurrent spawn/despawn/addComponent/removeComponent under CancelToken +
        //    Changed<T> steady skips & S3 .tmeta live tweak wake-up/rollback + 1T vs 4T SHA-256 determinism
        var world = ecs.DynamicEcsWorld.init(allocator);
        defer world.deinit();
        const pos_id = try world.registerComponentSchema("Position", &.{
            .{ .name = "x", .kind = .f32 },
            .{ .name = "y", .kind = .f32 },
        });
        const vel_id = try world.registerComponentSchema("Velocity", &.{
            .{ .name = "vx", .kind = .f32 },
            .{ .name = "vy", .kind = .f32 },
        });
        const life_id = try world.registerComponentSchema("Life", &.{.{ .name = "ttl", .kind = .i32 }});
        const buff_id = try world.registerComponentSchema("Buff", &.{.{ .name = "power", .kind = .i32 }});
        const cfg_id = try world.registerComponentSchema("Config", &.{
            .{ .name = "gain", .kind = .f32 },
            .{ .name = "mode", .kind = .u8 },
        });
        const base_mask = ecs.DynamicEcsWorld.maskFor(pos_id) | ecs.DynamicEcsWorld.maskFor(vel_id) | ecs.DynamicEcsWorld.maskFor(life_id) | ecs.DynamicEcsWorld.maskFor(cfg_id);

        // 4a. Spawn 1024 entities (= 16 full chunks) so 4 workers race concurrently on CommandBuffer + CancelToken
        var first_entities: [4]ecs.EntityHandle = undefined;
        for (0..1024) |i| {
            const extra = if ((i % 3) == 0) ecs.DynamicEcsWorld.maskFor(buff_id) else 0;
            const eh = try world.spawn(base_mask | extra);
            if (i < 4) first_entities[i] = eh;
            const fi: f32 = @floatFromInt(i);
            try world.setFieldF32(eh, pos_id, 0, fi * 0.5);
            try world.setFieldF32(eh, pos_id, 1, -fi * 0.25);
            try world.setFieldF32(eh, vel_id, 0, 1.0);
            try world.setFieldF32(eh, vel_id, 1, -0.5);
            try world.setFieldI32(eh, life_id, 0, @intCast(1 + (i % 4)));
            try world.setFieldF32(eh, cfg_id, 0, 0.5);
            try world.setFieldValue(eh, cfg_id, 1, .{ .u8 = 1 });
            if (extra != 0) try world.setFieldI32(eh, buff_id, 0, 2);
        }

        // Stale entity tweak rollback check
        try world.despawn(first_entities[1]);
        const reused_ent = try world.spawn(base_mask);
        if (reused_ent.index != first_entities[1].index or reused_ent.generation == first_entities[1].generation) return error.EcsGenReuseBug;
        try world.setFieldF32(first_entities[0], pos_id, 0, 1.5);
        const stale_tw = [_]ecs.ComponentFieldTweak{
            .{ .entity = first_entities[0], .component_name = "Position", .field_name = "x", .value = .{ .float = 99.0 } },
            .{ .entity = first_entities[1], .component_name = "Position", .field_name = "x", .value = .{ .float = 42.0 } },
        };
        if (world.applyComponentTweaks(&stale_tw)) |_| {
            return error.StaleEntityTweakAccepted;
        } else |err| {
            if (err != error.StaleEntity) return err;
            ecs_stale_entity_rejects += 1;
        }
        if (try world.getFieldF32(first_entities[0], pos_id, 0) != 1.5) return error.TweakRollbackCorrupted;

        // 4b. Changed<Config> steady-frame skip, invalid tweak non-dirtying & valid S3 tweak wake-up
        const chg_ops = [_]ecs.ChunkBatchOp{
            .{ .kind = .f32_add, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .b = .{ .access_idx = 1, .field_idx = 0 } },
        };
        const chg_sys = [_]ecs.SystemDesc{.{
            .name = "e5_changed_cfg",
            .accesses = &.{
                .{ .comp_id = pos_id, .access = .write },
                .{ .comp_id = cfg_id, .access = .read },
            },
            .changed_components = &.{cfg_id},
            .kernel = .{ .bytecode_ops = &chg_ops },
        }};
        var chg_sched = try ecs.buildConflictGraphSchedule(allocator, &chg_sys);
        defer chg_sched.deinit();

        const chg_init = try ecs.executeSchedule(&world, pool, &chg_sched, null);
        if (chg_init.chunks_processed == 0) return error.ChangedInitMissed;
        const chg_steady = try ecs.executeSchedule(&world, pool, &chg_sched, null);
        if (chg_steady.chunks_processed != 0 or chg_steady.chunks_skipped_unchanged == 0) return error.ChangedSteadyDidNotSkip;
        e5_changed_steady_skips += chg_steady.chunks_skipped_unchanged;

        const tick_before_bad = world.currentTick();
        const bad_cfg_tw = [_]ecs.ComponentFieldTweak{
            .{ .entity = first_entities[0], .component_name = "Config", .field_name = "gain", .value = .{ .float = 4.0 } },
            .{ .entity = first_entities[0], .component_name = "Config", .field_name = "mode", .value = .{ .int = 300 } },
        };
        if (world.applyComponentTweaks(&bad_cfg_tw)) |_| {
            return error.BadCfgTweakAccepted;
        } else |err| {
            if (err != error.TweakTypeRange) return err;
        }
        const chg_after_bad = try ecs.executeSchedule(&world, pool, &chg_sched, null);
        e5_changed_rollback_clean = (world.currentTick() == tick_before_bad) and (chg_after_bad.chunks_processed == 0) and (chg_after_bad.chunks_skipped_unchanged > 0);
        e5_changed_steady_skips += chg_after_bad.chunks_skipped_unchanged;

        const good_cfg_tw = [_]ecs.ComponentFieldTweak{
            .{ .entity = first_entities[0], .component_name = "Config", .field_name = "gain", .value = .{ .float = 2.0 } },
        };
        const tx_ok = try world.applyComponentTweaksWithStats(&good_cfg_tw);
        if (tx_ok.change_tick <= tick_before_bad) return error.TweakDidNotAdvanceTick;
        const chg_wake = try ecs.executeSchedule(&world, pool, &chg_sched, null);
        if (chg_wake.chunks_processed == 0) return error.ChangedTweakDidNotWake;
        e5_changed_tweak_wakeups += chg_wake.chunks_processed;

        // 4c. Concurrent 4-worker CommandBuffer (spawn/despawn/addComponent/removeComponent) under CancelToken
        var cmd_cancel_tok = ecs.CancelToken{};
        var cmd_cancel_fired = std.atomic.Value(bool).init(false);
        var cmd_env = E5CmdEnv{
            .pos_id = pos_id,
            .vel_id = vel_id,
            .life_id = life_id,
            .buff_id = buff_id,
            .cfg_id = cfg_id,
            .frame = 0,
            .cancel_tok = &cmd_cancel_tok,
            .cancel_fired = &cmd_cancel_fired,
        };
        const cmd_sys = [_]ecs.SystemDesc{.{
            .name = "e5_cmd_churn_stress",
            .accesses = &.{
                .{ .comp_id = pos_id, .access = .write },
                .{ .comp_id = vel_id, .access = .read },
                .{ .comp_id = life_id, .access = .write },
                .{ .comp_id = cfg_id, .access = .read },
            },
            .uses_command_buffer = true,
            .kernel = .{ .callback = .{ .func = e5CmdChurnCb, .user_data = &cmd_env } },
        }};
        var cmd_sched = try ecs.buildConflictGraphSchedule(allocator, &cmd_sys);
        defer cmd_sched.deinit();

        const live_before_cancel = world.live_count;
        const st_cmd_cancel = try ecs.executeSchedule(&world, pool, &cmd_sched, &cmd_cancel_tok);
        e5_cmd_cancel_aborted = st_cmd_cancel.cancelled and (st_cmd_cancel.commands_replayed == 0) and (world.live_count == live_before_cancel);

        // Reset CancelToken and execute multi-frame concurrent CommandBuffer waves
        cmd_cancel_tok.reset();
        cmd_env.cancel_tok = null;
        for (0..${rounds}) |f| {
            cmd_env.frame = @intCast(f);
            const st_f = try ecs.executeSchedule(&world, pool, &cmd_sched, &cmd_cancel_tok);
            if (st_f.trapped or st_f.cancelled) return error.CmdPostCancelFailed;
            e5_cmd_replayed += st_f.commands_replayed;
            e5_cmd_rejected_stale += st_f.commands_rejected_stale;
        }

        ecs_soa_mismatches = ecs.countSoaPackedMismatches(&world);

        // 4d. Verify 1-thread vs 4-thread CommandBuffer SHA-256 bit-exact world determinism
        const d1 = try runDeterministicCmdSim(allocator, 1, true, 12);
        const d4 = try runDeterministicCmdSim(allocator, 4, false, 12);
        e5_cmd_det_match = std.mem.eql(u8, &d1, &d4);
    }

    const leak_status = gpa.deinit();
    const zero_leaks = (leak_status == .ok);
    const all_ok =
        zero_leaks and
        bad_reader_results == 0 and
        hr_remaining_retired == 0 and
        ecs_soa_mismatches == 0 and
        e5_cmd_cancel_aborted and
        e5_cmd_replayed > 0 and
        e5_cmd_rejected_stale > 0 and
        e5_changed_steady_skips > 0 and
        e5_changed_tweak_wakeups > 0 and
        e5_changed_rollback_clean and
        e5_cmd_det_match;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.heap.page_allocator);
    try out.print(
        std.heap.page_allocator,
        "{{\\"ok\\":{s},\\"zeroLeaks\\":{s},\\"gcMinor\\":{d},\\"gcRelocated\\":{d},\\"gcWriteBarriers\\":{d},\\"staleHandleRejects\\":{d},\\"readerCalls\\":{d},\\"badReaderResults\\":{d},\\"hrPatches\\":{d},\\"hrRejections\\":{d},\\"hrReclaimed\\":{d},\\"hrRemainingRetired\\":{d},\\"ecsCancelObserved\\":{s},\\"ecsPostCancelCompleted\\":{d},\\"arenaOomTraps\\":{d},\\"arenaExpiredTraps\\":{d},\\"ecsStaleEntityRejects\\":{d},\\"ecsSoaMismatches\\":{d},\\"e5CmdCancelAborted\\":{s},\\"e5CmdReplayed\\":{d},\\"e5CmdRejectedStale\\":{d},\\"e5ChangedSteadySkips\\":{d},\\"e5ChangedTweakWakeups\\":{d},\\"e5ChangedRollbackClean\\":{s},\\"e5CmdDeterminismMatch\\":{s}}}\\n",
        .{
            if (all_ok) "true" else "false",
            if (zero_leaks) "true" else "false",
            gc_minor,
            gc_relocated,
            gc_write_barriers,
            stale_handle_rejects,
            reader_calls,
            bad_reader_results,
            hr_patches,
            hr_rejections,
            hr_reclaimed,
            hr_remaining_retired,
            if (ecs_cancel_observed) "true" else "false",
            ecs_post_cancel_completed,
            arena_oom_traps,
            arena_expired_traps,
            ecs_stale_entity_rejects,
            ecs_soa_mismatches,
            if (e5_cmd_cancel_aborted) "true" else "false",
            e5_cmd_replayed,
            e5_cmd_rejected_stale,
            e5_changed_steady_skips,
            e5_changed_tweak_wakeups,
            if (e5_changed_rollback_clean) "true" else "false",
            if (e5_cmd_det_match) "true" else "false",
        },
    );
    const stdout_file = std.Io.File.stdout();
    var wbuf: [4096]u8 = undefined;
    var writer = stdout_file.writer(io, &wbuf);
    try writer.interface.writeAll(out.items);
    try writer.interface.flush();
}
`;
}

async function runNativeConcurrencyProbe(bins, seed, rounds, workDir) {
  const probeDir = path.join(workDir, 'native-probe');
  await mkdir(probeDir, { recursive: true });
  const zigSrcPath = path.join(probeDir, 'e9_stress_probe.zig');
  const exePath = path.join(probeDir, 'e9_stress_probe.exe');
  await writeFile(zigSrcPath, buildNativeStressProbeZigSource(seed, rounds), 'utf8');

  const zigEnv = resolveZigCacheEnv();
  const rtEntry = path.join(REPO_ROOT, 'runtime', 'tsfg-runtime.zig');
  const buildArgs = [
    'build-exe',
    '-target', 'x86_64-windows-msvc',
    '-mcpu', 'x86_64_v2',
    '-O', 'ReleaseSafe',
    '-fno-lto',
    '--dep', 'tsfg_rt',
    `-Mroot=${zigSrcPath}`,
    '-target', 'x86_64-windows-msvc',
    '-mcpu', 'x86_64_v2',
    '-O', 'ReleaseSafe',
    `-Mtsfg_rt=${rtEntry}`,
    `-femit-bin=${exePath}`,
  ];
  const build = spawnSync(bins.zigExe, buildArgs, {
    cwd: probeDir,
    windowsHide: true,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
    env: zigEnv,
  });
  if (build.status !== 0) {
    throw new Error(`e9-stress: zig build-exe stress probe failed:\n${build.stderr}`);
  }

  const run = spawnSync(exePath, [], {
    cwd: probeDir,
    windowsHide: true,
    encoding: 'utf8',
    maxBuffer: 8 * 1024 * 1024,
    timeout: 30000,
  });
  if (run.status !== 0) {
    throw new Error(`e9-stress: native probe failed (exit ${run.status}):\n${run.stderr}`);
  }
  return JSON.parse(run.stdout.trim());
}

function makeLiveChurnSource(mulHelper, addMethod, closureScale, mode = 'valid') {
  const extraGlobal = mode === 'bad_schema' ? '\nlet rogueGlobal: i32 = 99;' : '';
  const badSig = mode === 'bad_sig' ? ', extra: i32' : '';
  const widenEffect = mode === 'bad_effect' ? '\n  tickCount = tickCount + 1;' : '';
  const extraCapture = mode === 'bad_capture' ? '\n  const extraCap: i32 = 3;' : '';
  const captureExpr = mode === 'bad_capture' ? `x + off * ${closureScale} + extraCap` : `x + off * ${closureScale}`;

  return `
let tickCount: i32 = 0;${extraGlobal}

class StateBox {
  val: i32;
  constructor(v: i32) { this.val = v; }
  bump(d: i32): i32 {
    this.val = this.val + d + ${addMethod};
    return this.val;
  }
}

function scaleHelper(x: i32${badSig}): i32 {${widenEffect}
  return x * ${mulHelper};
}

function makeAdjuster(off: i32): (x: i32) => i32 {${extraCapture}
  return (x: i32): i32 => ${captureExpr};
}

let box: StateBox = new StateBox(10);
let adj: (x: i32) => i32 = makeAdjuster(4);

export function step(x: i32): i32 {
  tickCount = tickCount + 1;
  const s: i32 = scaleHelper(x${mode === 'bad_sig' ? ', 1' : ''});
  const b: i32 = box.bump(s);
  return adj(b) + tickCount;
}
`;
}

/**
 * Execute the combined live hot-reload + `.tmeta` + E5 `Changed<T>` + ECS + native multi-threaded
 * GC/hot-reload/arena/`CommandBuffer`/`CancelToken` churn stress campaign.
 * @param {{
 *   cfg: { seed: number, stressRounds: number },
 *   rng: { nextU32: () => number },
 *   bins: { frontendExe: string, coreIrExe: string, runtimeExe: string, runtimeLib: string, zigExe: string },
 *   workDir: string,
 * }} deps
 */
export async function runConcurrentChurnStressWithDeps({ cfg, rng, bins, workDir }) {
  await mkdir(workDir, { recursive: true });

  const nativeMetrics = await runNativeConcurrencyProbe(bins, cfg.seed, cfg.stressRounds, workDir);

  const rtDir = path.dirname(bins.runtimeLib);
  const rtDll = path.join(rtDir, 'tsfg_runtime.dll');
  const rtImpLib = path.join(rtDir, 'tsfg_runtime.dll.lib');
  const envOverrides = {
    TSFG_FRONTEND_EXE: bins.frontendExe,
    TSFG_CORE_IR_EXE: bins.coreIrExe,
    TSFG_RUNTIME_EXE: bins.runtimeExe,
    TSFG_RUNTIME_LIB: bins.runtimeLib,
    ...(existsSync(rtDll) ? { TSFG_RUNTIME_DLL: rtDll } : {}),
    ...(existsSync(rtImpLib) ? { TSFG_RUNTIME_IMPLIB: rtImpLib } : {}),
  };
  const savedEnv = Object.fromEntries(Object.keys(envOverrides).map((k) => [k, process.env[k]]));
  Object.assign(process.env, envOverrides);

  const session = new TsLiveHotReloadSession({
    workDir: path.join(workDir, 'live-sess'),
    runtimeExe: bins.runtimeExe,
    frontendExe: bins.frontendExe,
  });

  let validPatches = 0;
  let invalidRejections = 0;
  let validTweaks = 0;
  let rejectedTweaks = 0;
  let ecsSteps = 0;
  let rollbacks = 0;
  let changedWakeups = 0;
  let changedSteadySkips = 0;
  let changedRollbackCleanChecks = 0;
  let finalStatus = null;
  let finalInspect = null;

  try {
    const schemas = compileComponentSchemas([
      { name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
      { name: 'Velocity', fields: [{ name: 'vx', type: 'f32' }, { name: 'vy', type: 'f32' }] },
      { name: 'UnitStats', fields: [{ name: 'hp', type: 'i32' }, { name: 'flags', type: 'u8' }] },
      { name: 'Alive', fields: [{ name: 'ticks', type: 'i32' }] },
      { name: 'Dead', fields: [{ name: 'reason', type: 'u8' }] },
      { name: 'Config', fields: [{ name: 'gain', type: 'f32' }, { name: 'mode', type: 'u8' }] },
    ]);
    const graph = analyzeQueryConflictGraph(
      [
        { name: 'integrate', query: [{ component: 'Position', access: 'write' }, { component: 'Velocity', access: 'read' }] },
        {
          name: 'apply_cfg',
          query: [{ component: 'Position', access: 'write' }, { component: 'Config', access: 'read' }],
          withComponents: ['Alive'],
          withoutComponents: ['Dead'],
          changedComponents: ['Config'],
        },
      ],
      schemas,
    );
    const tmetaPath = path.join(workDir, 'stress.tmeta');
    await writeFile(tmetaPath, emitEcsTmeta(schemas, graph).bytes);

    let mul = 2;
    let addM = 1;
    let clScale = 2;
    let expectedBox = 10;
    let expectedTick = 0;

    const ready = await session.start(makeLiveChurnSource(mul, addM, clScale, 'valid'));
    if (ready.status !== 'ready') throw new Error(`e9-stress: runtime not ready: ${JSON.stringify(ready)}`);

    const loaded = await session.loadEcsTmeta(tmetaPath);
    if (!loaded.ok) throw new Error(`e9-stress: loadEcsTmeta failed: ${JSON.stringify(loaded)}`);

    const initEntities = [];
    for (let i = 0; i < 256; i++) {
      const comps = {
        Position: { x: i * 1.0, y: -i * 0.5 },
        Velocity: { vx: 1.0, vy: 2.0 },
        UnitStats: { hp: 100 + i, flags: i & 0xff },
        Config: { gain: 1.5, mode: 1 },
      };
      if (i < 192) comps.Alive = { ticks: 1 };
      if (i >= 128 && i < 192) comps.Dead = { reason: 1 };
      initEntities.push({ components: comps });
    }
    const spawned = await session.spawnEcsEntities({ entities: initEntities });
    if (!spawned.ok || spawned.liveCount !== 256) throw new Error('e9-stress: spawn failed');
    const liveHandles = [...spawned.entities];
    const staleHandles = [];

    const simdSys = [
      {
        name: 'integrate_simd',
        accesses: [
          { component: 'Position', access: 'write' },
          { component: 'Velocity', access: 'read' },
        ],
        paramsF32: [0.25],
        ops: [
          { kind: 'f32_scale_add', dst: [0, 0], a: [1, 0], param: 0 },
          { kind: 'f32_scale_add', dst: [0, 1], a: [1, 1], param: 0 },
        ],
      },
    ];
    const changedCfgSys = [
      {
        name: 'apply_cfg_changed',
        accesses: [
          { component: 'Position', access: 'write' },
          { component: 'Config', access: 'read' },
        ],
        withComponents: ['Alive'],
        withoutComponents: ['Dead'],
        changedComponents: ['Config'],
        ops: [{ kind: 'f32_add', dst: [0, 0], a: [0, 0], b: [1, 0] }],
      },
    ];

    // Initial Changed<Config> pass processes the 2 Alive & !Dead chunks (128 entities)
    const chgInit = await session.stepEcsSystems({ systems: changedCfgSys, steps: 1, workers: 4 });
    if (!chgInit.ok || chgInit.chunksProcessed < 2) {
      throw new Error(`e9-stress: initial Changed<Config> step failed: ${JSON.stringify(chgInit)}`);
    }
    changedWakeups++;

    const invalidModes = ['bad_sig', 'bad_schema', 'bad_effect', 'bad_capture'];
    for (let r = 0; r < cfg.stressRounds; r++) {
      const prevMul = mul;
      /** @type {'bytecode' | 'native'} */
      let tier = 'bytecode';
      if (r === 3) {
        mul += 1;
        tier = 'native';
      } else if (r % 3 === 0) {
        mul += 1;
      } else if (r % 3 === 1) {
        addM += 1;
      } else {
        clScale += 1;
      }
      const patchRes = await session.applySourceUpdate(makeLiveChurnSource(mul, addM, clScale, 'valid'), { tier });
      if (patchRes.status !== 'patched') {
        throw new Error(`e9-stress: round ${r} valid ${tier} patch failed: ${JSON.stringify(patchRes)}`);
      }
      validPatches++;

      const argX = 1 + (rng.nextU32() % 9);
      expectedTick += 1;
      expectedBox += argX * mul + addM;
      const expectedRet = (expectedBox + 4 * clScale) + expectedTick;
      const callRes = await session.call('step', [String(argX)]);
      if (!callRes.ok || callRes.i32 !== expectedRet) {
        throw new Error(`e9-stress: round ${r} call mismatch expected=${expectedRet} got=${JSON.stringify(callRes)}`);
      }

      const invMode = invalidModes[r % invalidModes.length];
      const invRes = await session.applySourceUpdate(makeLiveChurnSource(mul, addM, clScale, invMode), { tier: 'bytecode' });
      if (invRes.status !== 'rejected') {
        throw new Error(`e9-stress: round ${r} invalid patch (${invMode}) was NOT rejected: ${JSON.stringify(invRes)}`);
      }
      invalidRejections++;

      if (r < 6 && liveHandles.length > 8) {
        const victim = liveHandles.pop();
        const dp = await session.despawnEcsEntity(victim);
        if (!dp.ok) throw new Error(`e9-stress: despawn failed: ${JSON.stringify(dp)}`);
        staleHandles.push(victim);
        const re = await session.spawnEcsEntities({
          entities: [{
            components: {
              Position: { x: 0, y: 0 },
              Velocity: { vx: 2.0, vy: -1.0 },
              UnitStats: { hp: 50, flags: 1 },
              Config: { gain: 1.5, mode: 1 },
            },
          }],
        });
        if (!re.ok) throw new Error(`e9-stress: respawn failed: ${JSON.stringify(re)}`);
        liveHandles.push(re.entities[0]);
      }

      const vx = 1.0 + (r % 5) * 0.5;
      const vy = -2.0 + (r % 3) * 0.5;
      const twOk = await session.applyTmetaTweak({ components: { Velocity: { vx, vy } } });
      if (!twOk.ok || twOk.applied === 0) throw new Error(`e9-stress: valid tweak failed: ${JSON.stringify(twOk)}`);
      validTweaks++;

      if (r % 2 === 0 && staleHandles.length > 0) {
        const twStale = await session.applyTmetaTweak({
          tweaks: [
            { entity: liveHandles[0], component: 'Velocity', field: 'vx', value: 777.0 },
            { entity: staleHandles[0], component: 'Velocity', field: 'vx', value: 1.0 },
          ],
        });
        if (twStale.ok || twStale.code !== 'r01-t-invalid-handle' || twStale.applied !== 0) {
          throw new Error(`e9-stress: stale tweak must reject cleanly: ${JSON.stringify(twStale)}`);
        }
        rejectedTweaks++;
      } else {
        const twOv = await session.applyTmetaTweak({
          tweaks: [
            { entity: liveHandles[0], component: 'Config', field: 'gain', value: 99.0 },
            { entity: liveHandles[0], component: 'Config', field: 'mode', value: 256 },
          ],
        });
        if (twOv.ok || twOv.code !== 'r09-tweak-type-range' || twOv.applied !== 0) {
          throw new Error(`e9-stress: overflow tweak must reject cleanly: ${JSON.stringify(twOv)}`);
        }
        rejectedTweaks++;
        // Verify rolled-back Config tweak did NOT dirty Changed<Config>!
        const chgNoDirty = await session.stepEcsSystems({ systems: changedCfgSys, steps: 1, workers: 4 });
        if (!chgNoDirty.ok || chgNoDirty.chunksProcessed !== 0 || chgNoDirty.chunksSkippedUnchanged < 2) {
          throw new Error(`e9-stress: rolled-back Config tweak dirtied Changed<Config>: ${JSON.stringify(chgNoDirty)}`);
        }
        changedRollbackCleanChecks++;
      }

      // Exercise steady skip + valid S3 .tmeta tweak wake-up on Changed<Config>
      if (r % 4 === 0) {
        const steady = await session.stepEcsSystems({ systems: changedCfgSys, steps: 1, workers: 4 });
        if (!steady.ok || steady.chunksProcessed !== 0 || steady.chunksSkippedUnchanged < 2) {
          throw new Error(`e9-stress: Changed<Config> steady frame must skip: ${JSON.stringify(steady)}`);
        }
        changedSteadySkips++;

        const cfgTw = await session.applyTmetaTweak({
          tweaks: [{ entity: liveHandles[0], component: 'Config', field: 'gain', value: 2.0 + (r % 3) * 0.5 }],
        });
        if (!cfgTw.ok || cfgTw.applied !== 1) throw new Error(`e9-stress: Config live tweak failed: ${JSON.stringify(cfgTw)}`);
        validTweaks++;

        const woke = await session.stepEcsSystems({ systems: changedCfgSys, steps: 1, workers: 4 });
        if (!woke.ok || woke.chunksProcessed !== 1 || woke.chunksSkippedUnchanged < 1) {
          throw new Error(`e9-stress: Changed<Config> did not wake only tweaked chunk: ${JSON.stringify(woke)}`);
        }
        changedWakeups++;
      }

      const stepRes = await session.stepEcsSystems({ systems: simdSys, steps: 1, workers: 4 });
      if (!stepRes.ok || !stepRes.usedSimd) {
        throw new Error(`e9-stress: ecs step failed: ${JSON.stringify(stepRes)}`);
      }
      ecsSteps++;

      if (r === 3) {
        const rb = await session.rollback('scaleHelper');
        if (!rb.ok || rb.unloadedDlls < 1) {
          throw new Error(`e9-stress: native rollback failed: ${JSON.stringify(rb)}`);
        }
        mul = prevMul;
        rollbacks++;
        expectedTick += 1;
        expectedBox += 2 * mul + addM;
        const postRbCall = await session.call('step', ['2']);
        const postRbExpected = (expectedBox + 4 * clScale) + expectedTick;
        if (!postRbCall.ok || postRbCall.i32 !== postRbExpected) {
          throw new Error(`e9-stress: post-rollback call mismatch expected=${postRbExpected} got=${JSON.stringify(postRbCall)}`);
        }
      }
    }

    const rec = await session.reclaim();
    if (!rec.ok) throw new Error(`e9-stress: final reclaim failed: ${JSON.stringify(rec)}`);
    finalStatus = await session.status();
    finalInspect = await session.inspectEcsEntities({ entities: [liveHandles[0], liveHandles[liveHandles.length - 1]] });
  } finally {
    await session.stop();
    for (const [k, v] of Object.entries(savedEnv)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
    await rm(workDir, { recursive: true, force: true });
  }

  const liveOk =
    Boolean(finalStatus?.ok) &&
    finalStatus.retiredCount === 0 &&
    finalStatus.reclaimedDescriptors > 0 &&
    finalStatus.rejections >= invalidRejections &&
    changedWakeups >= 2 &&
    changedSteadySkips >= 1 &&
    changedRollbackCleanChecks >= 1 &&
    Boolean(finalInspect?.ok) &&
    finalInspect.soaPackedBitExact === true &&
    finalInspect.soaPackedMismatches === 0;

  const nativeOk =
    nativeMetrics.ok === true &&
    nativeMetrics.zeroLeaks === true &&
    nativeMetrics.gcMinor >= 10 &&
    nativeMetrics.gcRelocated >= 50 &&
    nativeMetrics.gcWriteBarriers >= 1 &&
    nativeMetrics.staleHandleRejects >= 1 &&
    nativeMetrics.badReaderResults === 0 &&
    nativeMetrics.readerCalls >= 96 &&
    nativeMetrics.hrRemainingRetired === 0 &&
    nativeMetrics.hrReclaimed >= cfg.stressRounds * 2 &&
    nativeMetrics.ecsCancelObserved === true &&
    nativeMetrics.ecsPostCancelCompleted === 64 &&
    nativeMetrics.arenaOomTraps >= 64 &&
    nativeMetrics.arenaExpiredTraps >= 64 &&
    nativeMetrics.ecsStaleEntityRejects >= 1 &&
    nativeMetrics.ecsSoaMismatches === 0 &&
    nativeMetrics.e5CmdCancelAborted === true &&
    nativeMetrics.e5CmdReplayed > 100 &&
    nativeMetrics.e5CmdRejectedStale > 0 &&
    nativeMetrics.e5ChangedSteadySkips > 0 &&
    nativeMetrics.e5ChangedTweakWakeups > 0 &&
    nativeMetrics.e5ChangedRollbackClean === true &&
    nativeMetrics.e5CmdDeterminismMatch === true;

  return {
    ok: liveOk && nativeOk,
    seed: cfg.seed,
    stressRounds: cfg.stressRounds,
    liveSession: {
      ok: liveOk,
      validPatches,
      invalidRejections,
      validTweaks,
      rejectedTweaks,
      ecsSteps,
      rollbacks,
      changedWakeups,
      changedSteadySkips,
      changedRollbackCleanChecks,
      retiredCount: finalStatus?.retiredCount ?? -1,
      reclaimedDescriptors: finalStatus?.reclaimedDescriptors ?? 0,
      unloadedDlls: finalStatus?.unloadedDlls ?? 0,
      soaPackedBitExact: finalInspect?.soaPackedBitExact ?? false,
      soaPackedMismatches: finalInspect?.soaPackedMismatches ?? -1,
    },
    nativeProbe: nativeMetrics,
  };
}
