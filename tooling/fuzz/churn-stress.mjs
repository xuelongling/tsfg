// SPDX-License-Identifier: MIT
// E9 / R13 High-Churn Concurrency Stress Submodule:
//   Layer A: Persistent `tsfg-runtime --serve` session interleaving live `FunctionCell` hot-reload
//            patches (bytecode, native DLL, rollback, and fail-closed invalid rejections), `.tmeta`
//            live tweaks (broadcast, transactional rollback, stale entity handles), and 4-worker ECS
//            steps with bit-exact SoA/packed inspection.
//   Layer B: Multi-threaded native Zig runtime stress probe directly linking `runtime/tsfg-runtime.zig`:
//            - Moving young-gen GC stress (`gc_stress_interval = 16`) with live survivor + old->young
//              write barriers + `HandleTable` relocation & stale generation rejection
//            - 3 concurrent `FunctionCell` reader threads vs rapid valid/invalid hot-reload publishes
//              checking version/body coherence and 100% epoch reclamation (`retired == 0`)
//            - 4-worker `PersistentThreadPool` with 256-byte per-worker `ValueArena` OOM (`ArenaOverflow`)
//              and expired-span (`SpanExpired`) traps + cooperative mid-flight `CancelToken` cancellation
//            - `DynamicEcsWorld` despawn/respawn stale-handle transactional rollback + `DebugAllocator` zero leaks.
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
        .{ .op = .fuel, .a = 1, .start = 1, .end = 2 }, // pc=0
        .{ .op = .new_obj, .dst = 8, .a = 2, .b = 1, .imm32 = 78, .start = 3, .end = 4 }, // pc=1 long-lived survivor
        .{ .op = .const_i32, .dst = 1, .imm32 = 0, .start = 5, .end = 6 }, // pc=2 i = 0
        .{ .op = .const_i32, .dst = 2, .imm32 = iter_count, .start = 7, .end = 8 }, // pc=3 limit
        .{ .op = .const_i32, .dst = 3, .imm32 = 1, .start = 9, .end = 10 }, // pc=4 step = 1
        .{ .op = .const_i32, .dst = 4, .imm32 = 0, .start = 11, .end = 12 }, // pc=5 acc = 0
        .{ .op = .fuel, .a = 2, .start = 13, .end = 14 }, // pc=6 loop header
        .{ .op = .lt_i32, .dst = 5, .a = 1, .b = 2, .start = 15, .end = 16 }, // pc=7
        .{ .op = .cond_br, .a = 5, .imm32 = 10, .start = 17, .end = 18 }, // pc=8 -> body
        .{ .op = .br, .imm32 = 17, .start = 19, .end = 20 }, // pc=9 -> exit
        .{ .op = .new_obj, .dst = 6, .a = 2, .b = 1, .imm32 = 77, .start = 21, .end = 22 }, // pc=10 young alloc
        .{ .op = .field_set, .dst = 1, .a = 6, .b = 0, .imm32 = 0, .start = 23, .end = 24 }, // pc=11 young.f0 = i
        .{ .op = .field_set, .dst = 6, .a = 8, .b = 1, .imm32 = 1, .start = 25, .end = 26 }, // pc=12 survivor.f1 = young (old->young WB)
        .{ .op = .field_get, .dst = 7, .a = 6, .b = 0, .imm32 = 0, .start = 27, .end = 28 }, // pc=13 read back
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 7, .start = 29, .end = 30 }, // pc=14 acc += i
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 3, .start = 31, .end = 32 }, // pc=15 i += 1
        .{ .op = .br, .imm32 = 6, .start = 33, .end = 34 }, // pc=16 backedge
        .{ .op = .add_i32, .dst = 4, .a = 4, .b = 0, .start = 35, .end = 36 }, // pc=17 acc += arg0
        .{ .op = .ret, .a = 4, .start = 37, .end = 38 }, // pc=18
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

fn hotFnV1(_: *anyopaque, _: *const hr_mod.R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 {
    return a +% b +% 1;
}
fn hotFnV2(_: *anyopaque, _: *const hr_mod.R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 {
    return a +% b +% 2;
}
fn hotFnV3(_: *anyopaque, _: *const hr_mod.R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 {
    return a +% b +% 3;
}
fn hotFnV4(_: *anyopaque, _: *const hr_mod.R09RtCallbacks, a: i32, b: i32) callconv(.c) i32 {
    return a +% b +% 4;
}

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
        // Exercise Old->Young write barrier + remembered-set relocation on promoted survivor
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

        // 3. ECS 4-worker PersistentThreadPool + CancelToken + tiny ValueArena OOM/epoch + .tmeta tweaks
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

                // Force byte OOM on 256-byte worker ValueArena (128 * 4B = 512B > 256B)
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

        var world = ecs.DynamicEcsWorld.init(allocator);
        defer world.deinit();
        const pos_id = try world.registerComponentSchema("Position", &.{
            .{ .name = "x", .kind = .f32 },
            .{ .name = "y", .kind = .f32 },
        });
        const mask = ecs.DynamicEcsWorld.maskFor(pos_id);
        const e0 = try world.spawn(mask);
        const e1 = try world.spawn(mask);
        try world.setFieldF32(e0, pos_id, 0, 1.5);
        try world.setFieldF32(e1, pos_id, 0, 2.5);
        try world.despawn(e1);
        const e1_reused = try world.spawn(mask);
        if (e1_reused.index != e1.index or e1_reused.generation == e1.generation) return error.EcsGenReuseBug;

        const stale_tw = [_]ecs.ComponentFieldTweak{
            .{ .entity = e0, .component_name = "Position", .field_name = "x", .value = .{ .float = 99.0 } },
            .{ .entity = e1, .component_name = "Position", .field_name = "x", .value = .{ .float = 42.0 } },
        };
        if (world.applyComponentTweaks(&stale_tw)) |_| {
            return error.StaleEntityTweakAccepted;
        } else |err| {
            if (err != error.StaleEntity) return err;
            ecs_stale_entity_rejects += 1;
        }
        if (try world.getFieldF32(e0, pos_id, 0) != 1.5) return error.TweakRollbackCorrupted;

        for (world.archetypes.items) |arch| {
            for (arch.chunks.items) |ch| {
                for (ch.columns) |col| {
                    for (0..ch.len) |row| {
                        const base = row * col.stride;
                        for (col.field_specs, 0..) |f, fi| {
                            const fsz = f.kind.byteSize();
                            if (!std.mem.eql(u8, col.field_buffers[fi][row * fsz .. (row + 1) * fsz], col.data[base + f.offset .. base + f.offset + fsz])) {
                                ecs_soa_mismatches += 1;
                            }
                        }
                    }
                }
            }
        }
    }

    const leak_status = gpa.deinit();
    const zero_leaks = (leak_status == .ok);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.heap.page_allocator);
    try out.print(
        std.heap.page_allocator,
        "{{\\"ok\\":{s},\\"zeroLeaks\\":{s},\\"gcMinor\\":{d},\\"gcRelocated\\":{d},\\"gcWriteBarriers\\":{d},\\"staleHandleRejects\\":{d},\\"readerCalls\\":{d},\\"badReaderResults\\":{d},\\"hrPatches\\":{d},\\"hrRejections\\":{d},\\"hrReclaimed\\":{d},\\"hrRemainingRetired\\":{d},\\"ecsCancelObserved\\":{s},\\"ecsPostCancelCompleted\\":{d},\\"arenaOomTraps\\":{d},\\"arenaExpiredTraps\\":{d},\\"ecsStaleEntityRejects\\":{d},\\"ecsSoaMismatches\\":{d}}}\\n",
        .{
            if (zero_leaks and bad_reader_results == 0 and hr_remaining_retired == 0 and ecs_soa_mismatches == 0) "true" else "false",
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
 * Execute the combined live hot-reload + `.tmeta` + ECS + native multi-threaded GC/hot-reload/arena
 * churn stress campaign using resolved dependencies supplied by `adversarial-runner.mjs`.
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
  let finalStatus = null;
  let finalInspect = null;

  try {
    const schemas = compileComponentSchemas([
      { name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
      { name: 'Velocity', fields: [{ name: 'vx', type: 'f32' }, { name: 'vy', type: 'f32' }] },
      { name: 'UnitStats', fields: [{ name: 'hp', type: 'i32' }, { name: 'flags', type: 'u8' }] },
    ]);
    const graph = analyzeQueryConflictGraph(
      [{ name: 'integrate', query: [{ component: 'Position', access: 'write' }, { component: 'Velocity', access: 'read' }] }],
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
      initEntities.push({
        components: {
          Position: { x: i * 1.0, y: -i * 0.5 },
          Velocity: { vx: 1.0, vy: 2.0 },
          UnitStats: { hp: 100 + i, flags: i & 0xff },
        },
      });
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
          entities: [{ components: { Position: { x: 0, y: 0 }, Velocity: { vx: 2.0, vy: -1.0 }, UnitStats: { hp: 50, flags: 1 } } }],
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
            { entity: liveHandles[0], component: 'Velocity', field: 'vx', value: 777.0 },
            { entity: liveHandles[0], component: 'UnitStats', field: 'flags', value: 256 },
          ],
        });
        if (twOv.ok || twOv.code !== 'r09-tweak-type-range' || twOv.applied !== 0) {
          throw new Error(`e9-stress: overflow tweak must reject cleanly: ${JSON.stringify(twOv)}`);
        }
        rejectedTweaks++;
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
    nativeMetrics.ecsSoaMismatches === 0;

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
      retiredCount: finalStatus?.retiredCount ?? -1,
      reclaimedDescriptors: finalStatus?.reclaimedDescriptors ?? 0,
      unloadedDlls: finalStatus?.unloadedDlls ?? 0,
      soaPackedBitExact: finalInspect?.soaPackedBitExact ?? false,
      soaPackedMismatches: finalInspect?.soaPackedMismatches ?? -1,
    },
    nativeProbe: nativeMetrics,
  };
}
