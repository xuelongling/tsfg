// SPDX-License-Identifier: MIT
//! Phase 4 S7 Zig Unit & Determinism Tests:
//!   1. Custom `TsfgAllocatorDesc` alloc/realloc/free tracking & zero-leak engine teardown;
//!   2. `tsfg_engine_set_allocator` idle switching, busy rejection, and base restoration;
//!   3. Invalid `max_worker_slots` (`0`, `257`), null callbacks, bad `struct_size`, and OOB `worker_slot` rejection;
//!   4. TLS `worker_arena` / `worker_id` save/restore across single-worker (`query-engine.zig:947` fix),
//!      trap/error unwind, and nested cross-dispatcher host calls;
//!   5. 100,000-entity 60-frame bit-identical determinism across 1-thread internal pool,
//!      4-thread internal pool, and 4-thread scrambled `std.Thread` `TsfgJobDispatcherDesc`.

const std = @import("std");
const ecs = @import("../ecs-jobs.zig");
const values = @import("../core/values.zig");
const host_types = @import("../core/host-types.zig");
const host_alloc = @import("../core/host-allocator.zig");
const job_disp = @import("job-dispatcher.zig");
const pool_mod = @import("work-stealing-pool.zig");
const query_engine = @import("query-engine.zig");
const c_eng = @import("../c-abi/engine.zig");
const c_host = @import("../c-abi/host-delegation-abi.zig");
const c_ecs = @import("../c-abi/ecs-abi.zig");
const rt_facade = @import("../tsfg-runtime.zig");

const DynamicEcsWorld = ecs.DynamicEcsWorld;
const PersistentThreadPool = ecs.PersistentThreadPool;
const SystemDesc = ecs.SystemDesc;
const ChunkKernelCtx = ecs.ChunkKernelCtx;
const BatchExecOutcome = ecs.BatchExecOutcome;
const EcsError = ecs.EcsError;
const ComponentPayload = ecs.ComponentPayload;
const HostJobDispatcher = job_disp.HostJobDispatcher;
const TsfgAllocatorDesc = host_types.TsfgAllocatorDesc;
const TsfgJobDispatcherDesc = host_types.TsfgJobDispatcherDesc;
const TsfgParallelRangeFn = host_types.TsfgParallelRangeFn;

// ============================================================================
// Tracking Host Allocator Helper (Thread-Safe)
// ============================================================================
const SpinMutex = struct {
    flag: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fn lock(self: *SpinMutex) void {
        while (self.flag.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    fn unlock(self: *SpinMutex) void {
        self.flag.store(0, .release);
    }
};

const TrackingAlloc = struct {
    backing: std.mem.Allocator,
    mu: SpinMutex = .{},
    alloc_calls: u64 = 0,
    realloc_calls: u64 = 0,
    free_calls: u64 = 0,
    live_bytes: i64 = 0,
    peak_bytes: i64 = 0,

    fn allocCb(ud: ?*anyopaque, size: usize, alignment: usize) callconv(.c) ?*anyopaque {
        const self: *TrackingAlloc = @ptrCast(@alignCast(ud.?));
        self.mu.lock();
        defer self.mu.unlock();
        const a = std.mem.Alignment.fromByteUnits(@max(alignment, 1));
        const ptr = self.backing.rawAlloc(size, a, 0) orelse return null;
        self.alloc_calls += 1;
        self.live_bytes += @intCast(size);
        if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
        return ptr;
    }

    fn reallocCb(ud: ?*anyopaque, ptr_raw: ?*anyopaque, old_size: usize, new_size: usize, alignment: usize) callconv(.c) ?*anyopaque {
        const self: *TrackingAlloc = @ptrCast(@alignCast(ud.?));
        self.mu.lock();
        defer self.mu.unlock();
        const a = std.mem.Alignment.fromByteUnits(@max(alignment, 1));
        const old_ptr: [*]u8 = @ptrCast(ptr_raw orelse {
            const p = self.backing.rawAlloc(new_size, a, 0) orelse return null;
            self.alloc_calls += 1;
            self.live_bytes += @intCast(new_size);
            if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
            return p;
        });
        const new_ptr = self.backing.rawAlloc(new_size, a, 0) orelse return null;
        @memcpy(new_ptr[0..@min(old_size, new_size)], old_ptr[0..@min(old_size, new_size)]);
        self.backing.rawFree(old_ptr[0..old_size], a, 0);
        self.realloc_calls += 1;
        self.live_bytes += @as(i64, @intCast(new_size)) - @as(i64, @intCast(old_size));
        if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
        return new_ptr;
    }

    fn freeCb(ud: ?*anyopaque, ptr_raw: ?*anyopaque, size: usize, alignment: usize) callconv(.c) void {
        const self: *TrackingAlloc = @ptrCast(@alignCast(ud.?));
        const ptr: [*]u8 = @ptrCast(ptr_raw orelse return);
        self.mu.lock();
        defer self.mu.unlock();
        const a = std.mem.Alignment.fromByteUnits(@max(alignment, 1));
        self.backing.rawFree(ptr[0..size], a, 0);
        self.free_calls += 1;
        self.live_bytes -= @intCast(size);
    }

    fn desc(self: *TrackingAlloc) TsfgAllocatorDesc {
        return .{
            .struct_size = @sizeOf(TsfgAllocatorDesc),
            .user_data = self,
            .alloc = allocCb,
            .realloc = reallocCb,
            .free = freeCb,
        };
    }
};

// ============================================================================
// Multi-Threaded Scrambled Host Worker Pool (`std.Thread`)
// ============================================================================
const ScrambledHostPool = struct {
    worker_slots: u32,
    dispatch_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    fn dispatchAndWait(
        host_ud: ?*anyopaque,
        batch_count: u32,
        range_fn: TsfgParallelRangeFn,
        task_ctx: ?*anyopaque,
    ) callconv(.c) void {
        const self: *ScrambledHostPool = @ptrCast(@alignCast(host_ud.?));
        _ = self.dispatch_count.fetchAdd(1, .acq_rel);
        if (batch_count == 0) return;

        var next_idx = std.atomic.Value(u32).init(0);
        const WorkerArg = struct {
            slot: u32,
            batch_count: u32,
            next_idx: *std.atomic.Value(u32),
            range_fn: TsfgParallelRangeFn,
            task_ctx: ?*anyopaque,

            fn run(a: @This()) void {
                while (true) {
                    const seq = a.next_idx.fetchAdd(1, .acq_rel);
                    if (seq >= a.batch_count) break;
                    // Reverse batch order to stress out-of-order host worker execution!
                    const batch = a.batch_count - 1 - seq;
                    a.range_fn(a.task_ctx, batch, a.slot);
                }
            }
        };

        const active_workers = @min(self.worker_slots, 8);
        var threads: [8]?std.Thread = [_]?std.Thread{null} ** 8;
        for (1..active_workers) |w| {
            threads[w] = std.Thread.spawn(.{}, WorkerArg.run, .{WorkerArg{
                .slot = @intCast(w),
                .batch_count = batch_count,
                .next_idx = &next_idx,
                .range_fn = range_fn,
                .task_ctx = task_ctx,
            }}) catch null;
        }
        // Calling thread participates as worker slot 0
        WorkerArg.run(.{
            .slot = 0,
            .batch_count = batch_count,
            .next_idx = &next_idx,
            .range_fn = range_fn,
            .task_ctx = task_ctx,
        });
        for (1..active_workers) |w| {
            if (threads[w]) |th| th.join();
        }
    }

    fn desc(self: *ScrambledHostPool) TsfgJobDispatcherDesc {
        return .{
            .struct_size = @sizeOf(TsfgJobDispatcherDesc),
            .max_worker_slots = self.worker_slots,
            .host_user_data = self,
            .dispatch_and_wait = dispatchAndWait,
        };
    }
};

fn syncDispatchCb(
    _: ?*anyopaque,
    batch_count: u32,
    range_fn: TsfgParallelRangeFn,
    task_ctx: ?*anyopaque,
) callconv(.c) void {
    var i: u32 = 0;
    while (i < batch_count) : (i += 1) {
        range_fn(task_ctx, i, 0);
    }
}

fn badSlotDispatchCb(
    ud: ?*anyopaque,
    batch_count: u32,
    range_fn: TsfgParallelRangeFn,
    task_ctx: ?*anyopaque,
) callconv(.c) void {
    const bad_slot: *const u32 = @ptrCast(@alignCast(ud.?));
    if (batch_count > 0) {
        range_fn(task_ctx, 0, bad_slot.*);
    }
}

// ============================================================================
// Test 1: Custom Allocator Tracking, Zero Leaks, & `tsfg_engine_set_allocator`
// ============================================================================
test "S7 Custom TsfgAllocatorDesc tracks alloc/realloc/free with zero leaks on engine destroy" {
    var tracker = TrackingAlloc{ .backing = std.testing.allocator };
    const adesc = tracker.desc();

    const eng_raw = c_host.tsfg_engine_create_with_allocator(2 * 1024 * 1024, 32 * 1024, 2, &adesc);
    try std.testing.expect(eng_raw != null);

    // Exercise ECS component registration, entity spawning (grows ArrayLists -> realloc!),
    // GC object allocation, and host job dispatcher install + restore.
    const pos_id = c_ecs.tsfg_ecs_register_component(eng_raw, "Pos", 8, 4);
    try std.testing.expect(pos_id >= 0);
    const mask: u64 = @as(u64, 1) << @intCast(pos_id);
    for (0..256) |i| {
        var h: c_ecs.TsfgResourceHandle = .{ .index = 0, .generation = 0 };
        try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_spawn(eng_raw, mask, &h));
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], @bitCast(@as(f32, @floatFromInt(i))), .little);
        std.mem.writeInt(u32, bytes[4..8], @bitCast(@as(f32, -@as(f32, @floatFromInt(i)))), .little);
        try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_set_component_bytes(eng_raw, h, @intCast(pos_id), &bytes, 8));
    }

    var pool = ScrambledHostPool{ .worker_slots = 4 };
    const jdesc = pool.desc();
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_job_dispatcher(eng_raw, &jdesc));
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_job_dispatcher(eng_raw, null));

    const arr = rt_facade.tsfg_rt_alloc_array(eng_raw, 4);
    try std.testing.expect(arr != null);

    // Switching allocator while engine holds live ECS entities/schemas MUST fail with -3 (busy)
    try std.testing.expectEqual(@as(i32, -3), c_host.tsfg_engine_set_allocator(eng_raw, null));

    rt_facade.tsfg_engine_destroy(eng_raw);

    try std.testing.expect(tracker.alloc_calls > 10);
    try std.testing.expect(tracker.peak_bytes > 32 * 1024);
    try std.testing.expectEqual(tracker.alloc_calls, tracker.free_calls);
    try std.testing.expectEqual(@as(i64, 0), tracker.live_bytes);

    // Null allocator_desc fallback creates a valid default engine
    const default_eng = c_host.tsfg_engine_create_with_allocator(1024 * 1024, 16 * 1024, 1, null);
    try std.testing.expect(default_eng != null);
    defer rt_facade.tsfg_engine_destroy(default_eng);

    // Idle `tsfg_engine_set_allocator` cleanly routes subsequent allocations through custom tracker
    var sub_tracker = TrackingAlloc{ .backing = std.testing.allocator };
    const sub_desc = sub_tracker.desc();
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_allocator(default_eng, &sub_desc));
    try std.testing.expect(sub_tracker.alloc_calls > 0);
    try std.testing.expect(sub_tracker.live_bytes > 0);
    // Revert back to base allocator cleanly -> zero live bytes remain in sub_tracker!
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_allocator(default_eng, null));
    try std.testing.expectEqual(@as(i64, 0), sub_tracker.live_bytes);
    try std.testing.expectEqual(sub_tracker.alloc_calls, sub_tracker.free_calls);
}

// ============================================================================
// Test 2: Validation (`max_worker_slots` 0 / 257, null callbacks, bad struct_size, OOB slot)
// ============================================================================
test "S7 JobDispatcher validates max_worker_slots (1..256), callbacks, struct_size, and OOB worker_slot" {
    const eng = try c_eng.TsfgEngine.create(
        std.testing.allocator,
        1024 * 1024,
        16 * 1024,
        2,
        c_eng.DEFAULT_INITIAL_SCHEMA,
    );
    defer eng.destroy();
    const h: ?*anyopaque = eng;

    // Null engine handle -> -1
    const valid = TsfgJobDispatcherDesc{
        .struct_size = @sizeOf(TsfgJobDispatcherDesc),
        .max_worker_slots = 4,
        .dispatch_and_wait = syncDispatchCb,
    };
    try std.testing.expectEqual(@as(i32, -1), c_host.tsfg_engine_set_job_dispatcher(null, &valid));

    // max_worker_slots == 0 -> -2
    var bad_zero = valid;
    bad_zero.max_worker_slots = 0;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_engine_set_job_dispatcher(h, &bad_zero));

    // max_worker_slots == 257 -> -2
    var bad_high = valid;
    bad_high.max_worker_slots = 257;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_engine_set_job_dispatcher(h, &bad_high));

    // Null dispatch_and_wait -> -2
    var bad_cb = valid;
    bad_cb.dispatch_and_wait = null;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_engine_set_job_dispatcher(h, &bad_cb));

    // Truncated struct_size -> -2
    var bad_sz = valid;
    bad_sz.struct_size = 8;
    try std.testing.expectEqual(@as(i32, -2), c_host.tsfg_engine_set_job_dispatcher(h, &bad_sz));

    // Boundary valid values: 1 and 256
    var min_slots = valid;
    min_slots.max_worker_slots = 1;
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_job_dispatcher(h, &min_slots));

    var max_slots = valid;
    max_slots.max_worker_slots = 256;
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_job_dispatcher(h, &max_slots));
    try std.testing.expectEqual(@as(usize, 256), eng.host_job_dispatcher.?.worker_arenas.len);

    // Out-of-bounds worker_slot passed by host -> safely rejected without OOB memory corruption
    var oob_slot: u32 = 4;
    const oob_desc = TsfgJobDispatcherDesc{
        .struct_size = @sizeOf(TsfgJobDispatcherDesc),
        .max_worker_slots = 4,
        .host_user_data = &oob_slot,
        .dispatch_and_wait = badSlotDispatchCb,
    };
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_job_dispatcher(h, &oob_desc));
    const noopTask = struct {
        fn run(_: ?*anyopaque, _: u32, _: u32) callconv(.c) i32 {
            return 0;
        }
    }.run;
    try std.testing.expectEqual(@as(i32, -3), c_host.tsfg_engine_dispatch_parallel(h, 4, noopTask, null));
    try std.testing.expectEqual(@as(u64, 1), eng.host_job_dispatcher.?.invalid_slot_rejections.load(.acquire));

    // NULL restores internal WorkStealingJobSystem cleanly
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_job_dispatcher(h, null));
    try std.testing.expect(eng.host_job_dispatcher == null);
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_dispatch_parallel(h, 4, noopTask, null));
}

// ============================================================================
// Test 3: TLS Save/Restore Across Single-Worker Path (`query-engine.zig:947` Fix),
//         Error/Trap Unwind, and Nested Host Dispatcher Calls
// ============================================================================
test "S7 TLS worker_arena and worker_id bind/restore on single-worker path, error unwind, and nested dispatch" {
    const allocator = std.testing.allocator;
    var outer_arena = try values.ValueArena.init(allocator, 4096);
    defer outer_arena.deinit();

    const saved_outer = values.setCurrentWorkerArena(&outer_arena);
    const saved_wid = pool_mod.setCurrentWorkerId(77);
    defer {
        _ = values.setCurrentWorkerArena(saved_outer);
        _ = pool_mod.setCurrentWorkerId(saved_wid);
    }

    // 1. Verify single-worker deterministic `executeSchedule` binds & restores TLS worker_arena (bug fix!)
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();
    const pos_id = try world.registerComponentSchema("Pos", &.{.{ .name = "x", .kind = .f32 }});
    _ = try world.spawn(DynamicEcsWorld.maskFor(pos_id));

    const det_pool = try PersistentThreadPool.createWithMode(allocator, 1, true);
    defer det_pool.deinit();

    const SingleCheckEnv = struct {
        expected_arena: *values.ValueArena,
        saw_expected: bool = false,
        saw_worker_zero: bool = false,
        saw_clean_reset: bool = false,
        force_fail: bool = false,
    };
    var check_env = SingleCheckEnv{ .expected_arena = det_pool.getWorkerArena(0).? };

    const checkCb = struct {
        fn run(ctx: *const ChunkKernelCtx, raw: ?*anyopaque) EcsError!BatchExecOutcome {
            const env: *SingleCheckEnv = @ptrCast(@alignCast(raw.?));
            const cur = values.currentWorkerArena();
            env.saw_expected = (cur == env.expected_arena);
            env.saw_worker_zero = (PersistentThreadPool.currentWorkerId() == 0);
            if (cur) |a| {
                env.saw_clean_reset = (a.usedBytes() == 0);
                // Dirty the arena intentionally to verify reset on exit!
                _ = a.allocScratchSpan(values.TAG_I32, 16, true) catch return error.OutOfMemory;
            }
            if (env.force_fail) return error.BorrowConflict;
            return .{ .processed = ctx.row_count, .used_simd = false };
        }
    }.run;

    const systems = [_]SystemDesc{.{
        .name = "tls_check",
        .accesses = &.{.{ .comp_id = pos_id, .access = .write }},
        .kernel = .{ .callback = .{ .func = checkCb, .user_data = &check_env } },
    }};
    var sched = try ecs.buildConflictGraphSchedule(allocator, &systems);
    defer sched.deinit();

    const st = try ecs.executeSchedule(&world, det_pool, &sched, null);
    try std.testing.expectEqual(@as(usize, 1), st.chunks_processed);
    try std.testing.expect(check_env.saw_expected);
    try std.testing.expect(check_env.saw_worker_zero);
    try std.testing.expect(check_env.saw_clean_reset);
    try std.testing.expectEqual(@as(?*values.ValueArena, &outer_arena), values.currentWorkerArena());
    try std.testing.expectEqual(@as(usize, 77), PersistentThreadPool.currentWorkerId());
    try std.testing.expectEqual(@as(usize, 0), det_pool.getWorkerArena(0).?.usedBytes());

    // Error unwind on single-worker path MUST still restore TLS and reset arena!
    check_env.force_fail = true;
    try std.testing.expectError(error.BorrowConflict, ecs.executeSchedule(&world, det_pool, &sched, null));
    try std.testing.expectEqual(@as(?*values.ValueArena, &outer_arena), values.currentWorkerArena());
    try std.testing.expectEqual(@as(usize, 77), PersistentThreadPool.currentWorkerId());
    try std.testing.expectEqual(@as(usize, 0), det_pool.getWorkerArena(0).?.usedBytes());

    // 2. Nested cross-dispatcher TLS save/restore (Outer dispatcher slot 2 -> Inner dispatcher slot 1)
    const SlotDispatch = struct {
        slot: u32,
        fn dispatch(ud: ?*anyopaque, batch_count: u32, range_fn: TsfgParallelRangeFn, task_ctx: ?*anyopaque) callconv(.c) void {
            const s: *const @This() = @ptrCast(@alignCast(ud.?));
            var i: u32 = 0;
            while (i < batch_count) : (i += 1) range_fn(task_ctx, i, s.slot);
        }
    };
    var sd_outer = SlotDispatch{ .slot = 2 };
    var sd_inner = SlotDispatch{ .slot = 1 };
    const desc_outer = TsfgJobDispatcherDesc{
        .struct_size = @sizeOf(TsfgJobDispatcherDesc),
        .max_worker_slots = 4,
        .host_user_data = &sd_outer,
        .dispatch_and_wait = SlotDispatch.dispatch,
    };
    const desc_inner = TsfgJobDispatcherDesc{
        .struct_size = @sizeOf(TsfgJobDispatcherDesc),
        .max_worker_slots = 4,
        .host_user_data = &sd_inner,
        .dispatch_and_wait = SlotDispatch.dispatch,
    };
    const disp_a = try HostJobDispatcher.create(allocator, &desc_outer, 8192);
    defer disp_a.destroy();
    const disp_b = try HostJobDispatcher.create(allocator, &desc_inner, 8192);
    defer disp_b.destroy();

    const NestedCtx = struct {
        disp_a: *HostJobDispatcher,
        disp_b: *HostJobDispatcher,
        outer_ok: bool = false,
        inner_ok: bool = false,
        restored_after_inner_ok: bool = false,

        fn runInner(c: *@This(), _: usize, arena: *values.ValueArena) !void {
            c.inner_ok = (arena == c.disp_b.getWorkerArena(1).? and
                values.currentWorkerArena() == arena and
                PersistentThreadPool.currentWorkerId() == 1);
            _ = try arena.allocScratchSpan(values.TAG_I32, 8, true);
            // Force error return to prove inner TLS restores even on failure!
            return error.JobFailed;
        }

        fn runOuter(c: *@This(), _: usize, arena: *values.ValueArena) !void {
            c.outer_ok = (arena == c.disp_a.getWorkerArena(2).? and
                values.currentWorkerArena() == arena and
                PersistentThreadPool.currentWorkerId() == 2);
            _ = c.disp_b.parallelForWithScratch(1, null, c, runInner) catch {};
            c.restored_after_inner_ok = (values.currentWorkerArena() == arena and
                PersistentThreadPool.currentWorkerId() == 2);
        }
    };
    var nctx = NestedCtx{ .disp_a = disp_a, .disp_b = disp_b };
    _ = try disp_a.parallelForWithScratch(1, null, &nctx, NestedCtx.runOuter);

    try std.testing.expect(nctx.outer_ok);
    try std.testing.expect(nctx.inner_ok);
    try std.testing.expect(nctx.restored_after_inner_ok);
    try std.testing.expectEqual(@as(?*values.ValueArena, &outer_arena), values.currentWorkerArena());
    try std.testing.expectEqual(@as(usize, 77), PersistentThreadPool.currentWorkerId());
    try std.testing.expectEqual(@as(usize, 0), disp_a.getWorkerArena(2).?.usedBytes());
    try std.testing.expectEqual(@as(usize, 0), disp_b.getWorkerArena(1).?.usedBytes());
}

// ============================================================================
// Test 4: 100,000 Entities x 60 Frames Determinism (1-Thread vs 4-Thread Pool vs 4-Thread Host Dispatcher)
// ============================================================================
const Sim100kEnv = struct {
    pos_id: u32,
    vel_id: u32,
    life_id: u32,
    frame: u32,
    tls_violations: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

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

fn sim100kChunkCb(ctx: *const ChunkKernelCtx, raw: ?*anyopaque) EcsError!BatchExecOutcome {
    const env: *Sim100kEnv = @ptrCast(@alignCast(raw.?));
    const cmds = ctx.cmds orelse return error.InvalidSystemKernel;

    // Verify per-worker TLS ValueArena is bound and cleanly reset on EVERY chunk!
    const arena = values.currentWorkerArena() orelse {
        _ = env.tls_violations.fetchAdd(1, .acq_rel);
        return error.InvalidChunkState;
    };
    if (arena.usedBytes() != 0) {
        _ = env.tls_violations.fetchAdd(1, .acq_rel);
        return error.InvalidChunkState;
    }
    const mark = arena.mark() catch return error.OutOfMemory;
    const tmp_span = arena.allocScratchSpan(values.TAG_F32, @intCast(ctx.row_count), true) catch return error.OutOfMemory;

    const px = try ctx.bound_columns[0].fieldSliceF32(0, ctx.row_count);
    const py = try ctx.bound_columns[0].fieldSliceF32(1, ctx.row_count);
    const vx = try ctx.bound_columns[1].fieldSliceF32(0, ctx.row_count);
    const vy = try ctx.bound_columns[1].fieldSliceF32(1, ctx.row_count);
    const ttl = try ctx.bound_columns[2].fieldSliceI32(0, ctx.row_count);

    for (0..ctx.row_count) |r| {
        const nx = px[r] + vx[r] * 0.125;
        const ny = py[r] + vy[r] * 0.125;
        arena.scratchSpanSet(tmp_span, @intCast(r), values.TsfgVal.fromF32Bits(@bitCast(nx))) catch return error.InvalidChunkState;
        px[r] = (arena.scratchSpanGet(tmp_span, @intCast(r)) catch return error.InvalidChunkState).asF32();
        py[r] = ny;
        ttl[r] -= 1;

        if (ttl[r] <= 0) {
            const row_u32: u32 = @intCast(r);
            const e = ctx.chunk.entities[r];
            try cmds.despawn(row_u32, e);
            const new_pos = packF32Pair(nx * 0.5, ny * 0.5);
            const new_vel = packF32Pair(-vx[r], vy[r] + 0.25);
            const new_life = packI32(@intCast(40 + ((e.index +% env.frame) % 60)));
            _ = try cmds.spawn(row_u32, &[_]ComponentPayload{
                .{ .comp_id = env.pos_id, .bytes = &new_pos },
                .{ .comp_id = env.vel_id, .bytes = &new_vel },
                .{ .comp_id = env.life_id, .bytes = &new_life },
            });
            // Exercise deterministic stale rejection on duplicate despawn
            if ((e.index & 15) == 0) {
                try cmds.despawn(row_u32, e);
            }
        }
    }

    arena.rewindToMark(mark) catch return error.InvalidChunkState;
    return .{ .processed = ctx.row_count, .used_simd = false };
}

fn run100k60FrameSim(allocator: std.mem.Allocator, backend: query_engine.JobBackend) !struct {
    digest: [32]u8,
    live_count: usize,
    replayed_cmds: usize,
    stale_rejected: usize,
    tls_violations: u32,
    soa_mismatches: usize,
} {
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_id = try world.registerComponentSchema("Vel", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const life_id = try world.registerComponentSchema("Life", &.{
        .{ .name = "ttl", .kind = .i32 },
    });

    const mask = DynamicEcsWorld.maskFor(pos_id) | DynamicEcsWorld.maskFor(vel_id) | DynamicEcsWorld.maskFor(life_id);
    const ENTITY_COUNT: usize = 100_000;
    for (0..ENTITY_COUNT) |i| {
        const e = try world.spawn(mask);
        const fi: f32 = @floatFromInt(i % 1024);
        try world.setFieldF32(e, pos_id, 0, fi * 0.25);
        try world.setFieldF32(e, pos_id, 1, -fi * 0.125);
        try world.setFieldF32(e, vel_id, 0, @floatFromInt(@as(i32, @intCast(i % 7)) - 3));
        try world.setFieldF32(e, vel_id, 1, @floatFromInt(@as(i32, @intCast(i % 5)) - 2));
        // Deterministic stagger so ~1,000 entities recycle per frame across 60 frames
        try world.setFieldI32(e, life_id, 0, @intCast(10 + (i % 120)));
    }

    var env = Sim100kEnv{
        .pos_id = pos_id,
        .vel_id = vel_id,
        .life_id = life_id,
        .frame = 0,
    };

    const systems = [_]SystemDesc{.{
        .name = "sim_100k",
        .accesses = &.{
            .{ .comp_id = pos_id, .access = .write },
            .{ .comp_id = vel_id, .access = .read },
            .{ .comp_id = life_id, .access = .write },
        },
        .uses_command_buffer = true,
        .kernel = .{ .callback = .{ .func = sim100kChunkCb, .user_data = &env } },
    }};

    var sched = try ecs.buildConflictGraphSchedule(allocator, &systems);
    defer sched.deinit();

    var replayed_cmds: usize = 0;
    var stale_rejected: usize = 0;
    for (0..60) |f| {
        env.frame = @intCast(f);
        const st = try query_engine.executeScheduleWithBackend(&world, backend, &sched, null);
        try std.testing.expect(!st.trapped);
        replayed_cmds += st.commands_replayed;
        stale_rejected += st.commands_rejected_stale;
    }

    return .{
        .digest = ecs.computeWorldStateDigest(&world),
        .live_count = world.live_count,
        .replayed_cmds = replayed_cmds,
        .stale_rejected = stale_rejected,
        .tls_violations = env.tls_violations.load(.acquire),
        .soa_mismatches = ecs.countSoaPackedMismatches(&world),
    };
}

test "S7 100k entities x 60 frames: 4-thread host TsfgJobDispatcherDesc matches 1-thread & 4-thread internal pool bit-for-bit" {
    const allocator = std.testing.allocator;

    const pool_1 = try PersistentThreadPool.createWithMode(allocator, 1, true);
    defer pool_1.deinit();
    const run_1 = try run100k60FrameSim(allocator, .{ .internal_pool = pool_1 });

    const pool_4 = try PersistentThreadPool.create(allocator, 4);
    defer pool_4.deinit();
    const run_4 = try run100k60FrameSim(allocator, .{ .internal_pool = pool_4 });

    var host_pool = ScrambledHostPool{ .worker_slots = 4 };
    const hdesc = host_pool.desc();
    const host_disp = try HostJobDispatcher.create(allocator, &hdesc, 64 * 1024);
    defer host_disp.destroy();
    const run_host = try run100k60FrameSim(allocator, .{ .host_dispatcher = host_disp });

    try std.testing.expectEqual(@as(u32, 0), run_1.tls_violations);
    try std.testing.expectEqual(@as(u32, 0), run_4.tls_violations);
    try std.testing.expectEqual(@as(u32, 0), run_host.tls_violations);
    try std.testing.expectEqual(@as(usize, 0), run_1.soa_mismatches);
    try std.testing.expectEqual(@as(usize, 0), run_4.soa_mismatches);
    try std.testing.expectEqual(@as(usize, 0), run_host.soa_mismatches);
    try std.testing.expectEqual(@as(u64, 60), host_pool.dispatch_count.load(.acquire));
    try std.testing.expect(run_1.replayed_cmds > 50_000);
    try std.testing.expect(run_1.stale_rejected > 1_000);

    // 100% bit-identical SHA-256 world state digest across all 3 schedulers!
    try std.testing.expectEqual(run_1.live_count, run_4.live_count);
    try std.testing.expectEqual(run_1.live_count, run_host.live_count);
    try std.testing.expectEqual(run_1.replayed_cmds, run_4.replayed_cmds);
    try std.testing.expectEqual(run_1.replayed_cmds, run_host.replayed_cmds);
    try std.testing.expectEqual(run_1.stale_rejected, run_host.stale_rejected);
    try std.testing.expectEqualSlices(u8, &run_1.digest, &run_4.digest);
    try std.testing.expectEqualSlices(u8, &run_1.digest, &run_host.digest);

    // All per-slot host worker arenas cleanly reset to 0 used bytes after wave boundary
    for (0..4) |s| {
        try std.testing.expectEqual(@as(usize, 0), host_disp.getWorkerArena(s).?.usedBytes());
    }
}

test "S7 C-ABI tsfg_ecs_dispatch_chunk_wave matches internal pool bit-for-bit with zero internal threads and zero allocator leaks" {
    const CWaveEnv = struct {
        pos_id: u32,
        vel_id: u32,
        life_id: u32,
        frame: u32 = 0,

        fn kernel(eng_raw: ?*anyopaque, view: *const host_types.TsfgEcsChunkView, ud: ?*anyopaque) callconv(.c) i32 {
            const env: *const @This() = @ptrCast(@alignCast(ud.?));
            const mark = rt_facade.tsfg_rt_arena_mark(eng_raw);
            const span = rt_facade.tsfg_rt_arena_alloc_span(eng_raw, values.TAG_F32, view.row_count, 1);
            if (span.born_gen == 0) return -1;

            const pos_bytes = view.comp_data.?[0];
            const vel_bytes = view.comp_data.?[1];
            const life_bytes = view.comp_data.?[2];
            const ents = view.entities.?;
            var local_seq: u32 = 0;

            for (0..view.row_count) |r| {
                const poff = r * 8;
                const loff = r * 4;
                const px: f32 = @bitCast(std.mem.readInt(u32, pos_bytes[poff..][0..4], .little));
                const py: f32 = @bitCast(std.mem.readInt(u32, pos_bytes[poff + 4 ..][0..4], .little));
                const vx: f32 = @bitCast(std.mem.readInt(u32, vel_bytes[poff..][0..4], .little));
                const vy: f32 = @bitCast(std.mem.readInt(u32, vel_bytes[poff + 4 ..][0..4], .little));
                const ttl = std.mem.readInt(i32, life_bytes[loff..][0..4], .little) - 1;

                const nx = px + vx * 0.25;
                const ny = py + vy * 0.25;
                rt_facade.tsfg_rt_arena_span_set(eng_raw, span, @intCast(r), values.TsfgVal.fromF32Bits(@bitCast(nx)));
                const checked_x = rt_facade.tsfg_rt_arena_span_get(eng_raw, span, @intCast(r)).asF32();

                std.mem.writeInt(u32, pos_bytes[poff..][0..4], @bitCast(checked_x), .little);
                std.mem.writeInt(u32, pos_bytes[poff + 4 ..][0..4], @bitCast(ny), .little);
                std.mem.writeInt(i32, life_bytes[loff..][0..4], ttl, .little);

                if (ttl <= 0) {
                    const eh = c_ecs.TsfgResourceHandle{ .index = ents[r].index, .generation = ents[r].generation };
                    if (c_ecs.tsfg_ecs_cmd_despawn(view.cmd_queue, view.worker_slot, 0, view.chunk_id, @intCast(r), local_seq, eh) != 0) return -2;
                    local_seq += 1;
                    const np = packF32Pair(checked_x * 0.5, ny * 0.5);
                    const nv = packF32Pair(-vx, vy + 0.5);
                    const nl = packI32(@intCast(5 + ((eh.index +% env.frame) % 9)));
                    const cids = [3]u32{ env.pos_id, env.vel_id, env.life_id };
                    const ptrs = [3]?[*]const u8{ &np, &nv, &nl };
                    const lens = [3]usize{ 8, 8, 4 };
                    var ph: c_ecs.TsfgResourceHandle = .{ .index = 0, .generation = 0 };
                    if (c_ecs.tsfg_ecs_cmd_spawn(view.cmd_queue, view.worker_slot, 0, view.chunk_id, @intCast(r), local_seq, &cids, &ptrs, &lens, 3, &ph) != 0) return -3;
                    local_seq += 1;
                }
            }
            if (rt_facade.tsfg_rt_arena_rewind(eng_raw, mark) != 0) return -4;
            return 0;
        }
    };

    const runCAbi = struct {
        fn exec(use_host_pool: bool, alloc_tracker: ?*TrackingAlloc) ![32]u8 {
            var adesc_storage: TsfgAllocatorDesc = undefined;
            const adesc_ptr: ?*const TsfgAllocatorDesc = if (alloc_tracker) |t| blk: {
                adesc_storage = t.desc();
                break :blk &adesc_storage;
            } else null;

            const eng_raw = c_host.tsfg_engine_create_with_allocator(4 * 1024 * 1024, 32 * 1024, if (use_host_pool) 1 else 4, adesc_ptr) orelse return error.OutOfMemory;
            defer rt_facade.tsfg_engine_destroy(eng_raw);

            var host_pool = ScrambledHostPool{ .worker_slots = 4 };
            if (use_host_pool) {
                const jdesc = host_pool.desc();
                try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_job_dispatcher(eng_raw, &jdesc));
            }

            const pid: u32 = @intCast(c_ecs.tsfg_ecs_register_component(eng_raw, "Pos", 8, 4));
            const vid: u32 = @intCast(c_ecs.tsfg_ecs_register_component(eng_raw, "Vel", 8, 4));
            const lid: u32 = @intCast(c_ecs.tsfg_ecs_register_component(eng_raw, "Life", 4, 4));
            const mask = (@as(u64, 1) << @intCast(pid)) | (@as(u64, 1) << @intCast(vid)) | (@as(u64, 1) << @intCast(lid));

            for (0..512) |i| {
                var h: c_ecs.TsfgResourceHandle = .{ .index = 0, .generation = 0 };
                try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_spawn(eng_raw, mask, &h));
                const fi: f32 = @floatFromInt(i);
                const p = packF32Pair(fi * 0.5, -fi * 0.25);
                const v = packF32Pair(@floatFromInt(@as(i32, @intCast(i % 7)) - 3), @floatFromInt(@as(i32, @intCast(i % 5)) - 2));
                const l = packI32(@intCast(3 + (i % 8)));
                try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_set_component_bytes(eng_raw, h, pid, &p, 8));
                try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_set_component_bytes(eng_raw, h, vid, &v, 8));
                try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_set_component_bytes(eng_raw, h, lid, &l, 4));
            }

            var env = CWaveEnv{ .pos_id = pid, .vel_id = vid, .life_id = lid };
            const cids = [3]u32{ pid, vid, lid };
            const writes = [3]u8{ 1, 0, 1 };
            var total_replayed: u64 = 0;
            for (0..20) |f| {
                env.frame = @intCast(f);
                var rstats: c_ecs.TsfgEcsCmdReplayStats = std.mem.zeroes(c_ecs.TsfgEcsCmdReplayStats);
                try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_ecs_dispatch_chunk_wave(
                    eng_raw,
                    0,
                    &cids,
                    &writes,
                    3,
                    CWaveEnv.kernel,
                    &env,
                    &rstats,
                ));
                total_replayed += rstats.replayed;
            }
            try std.testing.expect(total_replayed > 1000);
            if (use_host_pool) {
                const eng_typed = c_eng.unwrapEngine(eng_raw).?;
                // ZERO internal PersistentThreadPool threads spawned when host dispatcher is active!
                try std.testing.expect(eng_typed.pool == null);
                try std.testing.expectEqual(@as(u64, 20), host_pool.dispatch_count.load(.acquire));
            }

            var digest: [32]u8 = undefined;
            try std.testing.expectEqual(@as(i32, 0), c_ecs.tsfg_ecs_world_digest(eng_raw, &digest));
            return digest;
        }
    }.exec;

    const d_internal = try runCAbi(false, null);
    var tracker = TrackingAlloc{ .backing = std.testing.allocator };
    const d_host = try runCAbi(true, &tracker);
    try std.testing.expectEqualSlices(u8, &d_internal, &d_host);
    try std.testing.expect(tracker.alloc_calls > 20);
    try std.testing.expectEqual(tracker.alloc_calls, tracker.free_calls);
    try std.testing.expectEqual(@as(i64, 0), tracker.live_bytes);
}

// ============================================================================
// Test 5: set_allocator Cross-Tier Rebuild & GC Root Survival + Busy Rejection
// ============================================================================
test "S7 set_allocator rebuilds CrossTierRegistry with live GC root hook and rejects busy cross_tier cells" {
    const eng_raw = c_host.tsfg_engine_create_with_allocator(2 * 1024 * 1024, 16 * 1024, 512, null);
    try std.testing.expect(eng_raw != null);
    defer rt_facade.tsfg_engine_destroy(eng_raw);

    // Oversized worker_threads (512) MUST be clamped to MAX_INTERNAL_POOL_WORKERS (32)
    const eng = c_eng.unwrapEngine(eng_raw).?;
    try std.testing.expect(eng.worker_threads <= pool_mod.MAX_INTERNAL_POOL_WORKERS);

    // Switch idle engine onto custom TrackingAlloc
    var tracker = TrackingAlloc{ .backing = std.testing.allocator };
    const adesc = tracker.desc();
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_allocator(eng_raw, &adesc));
    try std.testing.expect(eng.cross_tier.globals.gc_hook_attached);

    // Allocate a young-gen string into Block 0 via ModuleGlobalTable, run moving minor GC,
    // and verify CrossTierRegistry's re-attached GC root hook relocates it without UAF!
    const s_u16 = [_]u16{ 'a', 'l', 'l', 'o', 'c' };
    const str_raw = rt_facade.tsfg_rt_alloc_string_u16(eng_raw, &s_u16, s_u16.len).?;
    const orig_id = @as(*@import("../gen-gc.zig").GcObject, @ptrCast(@alignCast(str_raw))).id;
    rt_facade.tsfg_rt_global_set(eng_raw, 0, values.TsfgVal.fromManaged(values.TAG_STRING, @ptrCast(@alignCast(str_raw))));
    try eng.rt.gc.collectMinor();
    const after_v = rt_facade.tsfg_rt_global_get(eng_raw, 0);
    try std.testing.expectEqual(values.TAG_STRING, after_v.tag);
    try std.testing.expectEqual(orig_id, after_v.asGcPtr().?.id);

    // Registering a cross-tier native cell MUST block set_allocator with -3 (EngineBusy)!
    const dummyFn = struct {
        fn run(_: ?*anyopaque, _: ?*anyopaque, _: ?[*]const values.TsfgVal, _: u32, _: ?*values.TsfgVal) callconv(.c) i32 {
            return 0;
        }
    }.run;
    try std.testing.expectEqual(@as(i32, 0), rt_facade.tsfg_rt_register_hot_native(eng_raw, 9, dummyFn));
    try std.testing.expectEqual(@as(i32, -3), c_host.tsfg_engine_set_allocator(eng_raw, null));
    try std.testing.expectEqual(@as(i32, 0), rt_facade.tsfg_rt_register_hot_native(eng_raw, 9, null));

    // Revert back to base allocator -> zero live bytes and balanced alloc/free in tracker!
    try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_set_allocator(eng_raw, null));
    try std.testing.expectEqual(@as(i64, 0), tracker.live_bytes);
    try std.testing.expectEqual(tracker.alloc_calls, tracker.free_calls);
}

// ============================================================================
// Test 6: Concurrent Duplicate worker_slot Rejection, Pool Re-entrancy, & sys_idx
// ============================================================================
test "S7 HostJobDispatcher rejects concurrent duplicate worker_slot, oversized struct_size, and pool re-entrancy" {
    const allocator = std.testing.allocator;

    // 1. Oversized TsfgJobDispatcherDesc.struct_size MUST be rejected
    const oversized_desc = TsfgJobDispatcherDesc{
        .struct_size = @sizeOf(TsfgJobDispatcherDesc) + 8,
        .max_worker_slots = 4,
        .dispatch_and_wait = syncDispatchCb,
    };
    try std.testing.expectError(error.InvalidDispatcherDesc, HostJobDispatcher.create(allocator, &oversized_desc, 4096));

    // 2. Concurrent duplicate worker_slot = 0 from 2 threads MUST be rejected safely
    const DupSlotHost = struct {
        entered: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn dispatchDup(ud: ?*anyopaque, batch_count: u32, range_fn: TsfgParallelRangeFn, task_ctx: ?*anyopaque) callconv(.c) void {
            _ = ud;
            if (batch_count < 2) return;
            const Arg = struct {
                range_fn: TsfgParallelRangeFn,
                task_ctx: ?*anyopaque,
                batch: u32,
                fn run(a: @This()) void {
                    a.range_fn(a.task_ctx, a.batch, 0);
                }
            };
            const t1 = std.Thread.spawn(.{}, Arg.run, .{Arg{ .range_fn = range_fn, .task_ctx = task_ctx, .batch = 0 }}) catch return;
            const t2 = std.Thread.spawn(.{}, Arg.run, .{Arg{ .range_fn = range_fn, .task_ctx = task_ctx, .batch = 1 }}) catch {
                t1.join();
                return;
            };
            t1.join();
            t2.join();
        }
    };
    var dup_host = DupSlotHost{};
    const dup_desc = TsfgJobDispatcherDesc{
        .struct_size = @sizeOf(TsfgJobDispatcherDesc),
        .max_worker_slots = 4,
        .host_user_data = &dup_host,
        .dispatch_and_wait = DupSlotHost.dispatchDup,
    };
    const disp = try HostJobDispatcher.create(allocator, &dup_desc, 4096);
    defer disp.destroy();

    const HoldCtx = struct {
        host: *DupSlotHost,
        fn run(c: @This(), _: usize, arena: *values.ValueArena) !void {
            _ = try arena.allocScratchSpan(values.TAG_I32, 4, true);
            _ = c.host.entered.fetchAdd(1, .acq_rel);
            // Hold worker_slot 0 briefly so the colliding second thread overlaps inside rangeTrampoline!
            var spins: usize = 0;
            while (spins < 200_000 and c.host.entered.load(.acquire) < 2) : (spins += 1) {
                std.atomic.spinLoopHint();
            }
            std.Thread.yield() catch {};
        }
    };
    // Retry up to 4 times in case OS scheduling serialized the two threads on the first try
    var saw_reject = false;
    for (0..4) |_| {
        dup_host.entered.store(0, .release);
        const res = disp.parallelForWithScratch(2, null, HoldCtx{ .host = &dup_host }, HoldCtx.run);
        if (res) |_| {} else |_| {
            saw_reject = true;
            break;
        }
    }
    try std.testing.expect(saw_reject);
    try std.testing.expect(disp.invalid_slot_rejections.load(.acquire) >= 1);

    // 3. Re-entrant PersistentThreadPool.parallelFor MUST return error.JobFailed cleanly
    const pool = try PersistentThreadPool.create(allocator, 2);
    defer pool.deinit();
    const ReenterCtx = struct {
        pool: *PersistentThreadPool,
        reenter_failed: *std.atomic.Value(bool),
        fn inner(_: u32, _: usize) !void {}
        fn outer(c: @This(), idx: usize) !void {
            if (idx == 0) {
                if (c.pool.parallelFor(2, null, @as(u32, 0), inner)) |_| {} else |err| {
                    if (err == error.JobFailed) c.reenter_failed.store(true, .release);
                }
            }
        }
    };
    var reenter_failed = std.atomic.Value(bool).init(false);
    _ = try pool.parallelFor(2, null, ReenterCtx{ .pool = pool, .reenter_failed = &reenter_failed }, ReenterCtx.outer);
    try std.testing.expect(reenter_failed.load(.acquire));

    // 4. explicit_system_idx propagates caller sys_idx into ChunkKernelCtx
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();
    const cid = try world.registerComponentSchema("Tag", &.{.{ .name = "v", .kind = .i32 }});
    _ = try world.spawn(DynamicEcsWorld.maskFor(cid));
    var seen_sys_idx: u32 = 0;
    const sys_cb = struct {
        fn run(ctx: *const ChunkKernelCtx, raw: ?*anyopaque) EcsError!BatchExecOutcome {
            const dst: *u32 = @ptrCast(@alignCast(raw.?));
            dst.* = ctx.system_idx;
            return .{ .processed = ctx.row_count, .used_simd = false };
        }
    }.run;
    const systems = [_]SystemDesc{.{
        .name = "explicit_sys",
        .accesses = &.{.{ .comp_id = cid, .access = .read }},
        .explicit_system_idx = 42,
        .kernel = .{ .callback = .{ .func = sys_cb, .user_data = &seen_sys_idx } },
    }};
    var sched = try ecs.buildConflictGraphSchedule(allocator, &systems);
    defer sched.deinit();
    _ = try ecs.executeSchedule(&world, pool, &sched, null);
    try std.testing.expectEqual(@as(u32, 42), seen_sys_idx);
}

test {
    _ = host_alloc;
    _ = job_disp;
    _ = c_host;
}
