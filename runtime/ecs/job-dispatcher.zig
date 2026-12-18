// SPDX-License-Identifier: MIT
//! Dual-Backend ECS Job Dispatcher (`HostJobDispatcher` + `JobBackend`).
//! Delegates parallel ECS waves to an embedding host's job scheduler via `TsfgJobDispatcherDesc`,
//! pre-allocates `max_worker_slots` (`1..256`) 16B-aligned per-slot `ValueArena`s, and enforces
//! unconditional TLS `worker_arena` / `worker_id` bind-and-restore on every host worker callback.

const std = @import("std");
const host_types = @import("../core/host-types.zig");
const values = @import("../core/values.zig");
const pool_mod = @import("work-stealing-pool.zig");
const command_buffer = @import("command-buffer.zig");

pub const ValueArena = values.ValueArena;
pub const CancelToken = pool_mod.CancelToken;
pub const JobStats = pool_mod.JobStats;
pub const PersistentThreadPool = pool_mod.PersistentThreadPool;
pub const WorkerTlsGuard = pool_mod.WorkerTlsGuard;
pub const TsfgJobDispatcherDesc = host_types.TsfgJobDispatcherDesc;
pub const TsfgParallelRangeFn = host_types.TsfgParallelRangeFn;

pub const MAX_WORKER_SLOTS: u32 = host_types.TSFG_MAX_JOB_WORKER_SLOTS;

comptime {
    if (MAX_WORKER_SLOTS != command_buffer.MAX_PENDING_WORKERS) {
        @compileError("MAX_WORKER_SLOTS must equal WaveCommandQueue.MAX_PENDING_WORKERS (256)");
    }
}

pub const DispatcherError = error{
    InvalidDispatcherDesc,
    InvalidWorkerSlots,
    DispatcherBusy,
    OutOfMemory,
};

pub fn validateDesc(desc: *const TsfgJobDispatcherDesc) DispatcherError!void {
    if (desc.struct_size != @sizeOf(TsfgJobDispatcherDesc)) return error.InvalidDispatcherDesc;
    if (desc.dispatch_and_wait == null) return error.InvalidDispatcherDesc;
    if (desc.max_worker_slots == 0 or desc.max_worker_slots > MAX_WORKER_SLOTS) {
        return error.InvalidWorkerSlots;
    }
}

/// Host-delegated job dispatcher owning `max_worker_slots` pre-allocated per-slot `ValueArena`s
/// bound to the engine's allocator and zero internal OS threads.
pub const HostJobDispatcher = struct {
    allocator: std.mem.Allocator,
    desc: TsfgJobDispatcherDesc,
    max_worker_slots: usize,
    worker_scratch_bytes: usize,
    worker_arenas: []ValueArena,
    total_dispatches: @import("../tsfg-platform.zig").AtomicU64 = @import("../tsfg-platform.zig").AtomicU64.init(0),
    in_flight: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    invalid_slot_rejections: @import("../tsfg-platform.zig").AtomicU64 = @import("../tsfg-platform.zig").AtomicU64.init(0),
    worker_active: [MAX_WORKER_SLOTS]std.atomic.Value(u32) =
        [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** MAX_WORKER_SLOTS,

    pub fn create(
        allocator: std.mem.Allocator,
        desc: *const TsfgJobDispatcherDesc,
        worker_scratch_bytes: usize,
    ) DispatcherError!*HostJobDispatcher {
        try validateDesc(desc);
        const slots: usize = @intCast(desc.max_worker_slots);
        const scratch_bytes = if (worker_scratch_bytes == 0)
            pool_mod.DEFAULT_WORKER_SCRATCH_BYTES
        else
            worker_scratch_bytes;

        const self = allocator.create(HostJobDispatcher) catch return error.OutOfMemory;
        errdefer allocator.destroy(self);

        const arenas = allocator.alloc(ValueArena, slots) catch return error.OutOfMemory;
        errdefer allocator.free(arenas);

        var initialized: usize = 0;
        errdefer {
            for (arenas[0..initialized]) |*a| a.deinit();
        }
        for (0..slots) |i| {
            arenas[i] = ValueArena.init(allocator, scratch_bytes) catch return error.OutOfMemory;
            initialized += 1;
        }

        self.* = .{
            .allocator = allocator,
            .desc = desc.*,
            .max_worker_slots = slots,
            .worker_scratch_bytes = scratch_bytes,
            .worker_arenas = arenas,
        };
        return self;
    }

    pub fn destroy(self: *HostJobDispatcher) void {
        const alloc = self.allocator;
        for (self.worker_arenas) |*a| a.deinit();
        alloc.free(self.worker_arenas);
        alloc.destroy(self);
    }

    pub fn isBusy(self: *const HostJobDispatcher) bool {
        return self.in_flight.load(.acquire) != 0;
    }

    pub fn getTotalDispatches(self: *const HostJobDispatcher) u64 {
        return self.total_dispatches.load(.acquire);
    }

    pub fn getWorkerArena(self: *HostJobDispatcher, slot: usize) ?*ValueArena {
        if (slot >= self.worker_arenas.len) return null;
        return &self.worker_arenas[slot];
    }

    /// Deterministically resets all per-slot scratch arenas at frame/wave boundaries
    /// (preserves `peakBytes()` telemetry while reclaiming offset/marks).
    pub fn resetAllArenas(self: *HostJobDispatcher) void {
        for (self.worker_arenas) |*a| a.reset();
    }

    const DispatchState = struct {
        dispatcher: *HostJobDispatcher,
        batch_count: u32,
        cancel: ?*CancelToken,
        user_ctx: *anyopaque,
        worker_fn: *const fn (*anyopaque, usize, *ValueArena) anyerror!void,
        completed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        borrow_conflict: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        invalid_slot: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        invalid_batch: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        slot_in_use: [MAX_WORKER_SLOTS]std.atomic.Value(u8) =
            [_]std.atomic.Value(u8){std.atomic.Value(u8).init(0)} ** MAX_WORKER_SLOTS,
    };

    fn rangeTrampoline(raw_ctx: ?*anyopaque, batch_index: u32, worker_slot: u32) callconv(.c) void {
        const state: *DispatchState = @ptrCast(@alignCast(raw_ctx orelse return));
        if (batch_index >= state.batch_count) {
            state.invalid_batch.store(true, .release);
            state.failed.store(true, .release);
            return;
        }
        if (worker_slot >= state.dispatcher.worker_arenas.len) {
            _ = state.dispatcher.invalid_slot_rejections.fetchAdd(1, .acq_rel);
            state.invalid_slot.store(true, .release);
            state.failed.store(true, .release);
            return;
        }
        if (state.failed.load(.acquire)) return;
        if (state.cancel) |ct| {
            if (ct.isCancelled()) {
                state.cancelled.store(true, .release);
                return;
            }
        }

        const slot: usize = @intCast(worker_slot);
        if (state.slot_in_use[slot].cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) {
            _ = state.dispatcher.invalid_slot_rejections.fetchAdd(1, .acq_rel);
            state.invalid_slot.store(true, .release);
            state.failed.store(true, .release);
            return;
        }
        defer state.slot_in_use[slot].store(0, .release);

        const arena = &state.dispatcher.worker_arenas[slot];
        const tls_guard = WorkerTlsGuard.enter(slot, arena);
        defer {
            arena.reset();
            tls_guard.exit();
        }
        arena.reset();
        _ = state.dispatcher.worker_active[slot].fetchAdd(1, .monotonic);

        state.worker_fn(state.user_ctx, @intCast(batch_index), arena) catch |err| {
            if (err == error.BorrowConflict) state.borrow_conflict.store(true, .release);
            state.failed.store(true, .release);
            return;
        };
        _ = state.completed.fetchAdd(1, .acq_rel);
    }

    pub fn parallelFor(
        self: *HostJobDispatcher,
        task_count: usize,
        cancel_token: ?*CancelToken,
        ctx: anytype,
        comptime worker_fn: fn (@TypeOf(ctx), usize) anyerror!void,
    ) !JobStats {
        const CtxT = @TypeOf(ctx);
        const Adapter = struct {
            fn run(inner: CtxT, idx: usize, _: *ValueArena) anyerror!void {
                return worker_fn(inner, idx);
            }
        };
        return self.parallelForWithScratch(task_count, cancel_token, ctx, Adapter.run);
    }

    pub fn parallelForWithScratch(
        self: *HostJobDispatcher,
        task_count: usize,
        cancel_token: ?*CancelToken,
        ctx: anytype,
        comptime worker_fn: fn (@TypeOf(ctx), usize, *ValueArena) anyerror!void,
    ) !JobStats {
        if (task_count == 0) return .{ .deterministic = false };
        if (task_count > std.math.maxInt(u32)) return error.JobFailed;
        if (self.in_flight.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) {
            return error.JobFailed;
        }
        defer {
            self.resetAllArenas();
            self.in_flight.store(0, .release);
        }

        _ = self.total_dispatches.fetchAdd(1, .acq_rel);
        for (0..self.max_worker_slots) |w| {
            self.worker_active[w].store(0, .release);
        }

        const CtxT = @TypeOf(ctx);
        var local_ctx = ctx;
        const Thunk = struct {
            fn run(raw: *anyopaque, idx: usize, arena: *ValueArena) anyerror!void {
                const typed: *CtxT = @ptrCast(@alignCast(raw));
                return worker_fn(typed.*, idx, arena);
            }
        };

        var state = DispatchState{
            .dispatcher = self,
            .batch_count = @intCast(task_count),
            .cancel = cancel_token,
            .user_ctx = @ptrCast(&local_ctx),
            .worker_fn = &Thunk.run,
        };

        const dispatch_fn = self.desc.dispatch_and_wait.?;
        dispatch_fn(
            self.desc.host_user_data,
            @intCast(task_count),
            &rangeTrampoline,
            @ptrCast(&state),
        );

        var distinct: usize = 0;
        for (0..self.max_worker_slots) |w| {
            if (self.worker_active[w].load(.acquire) > 0) distinct += 1;
        }
        if (state.borrow_conflict.load(.acquire)) return error.BorrowConflict;
        if (state.invalid_slot.load(.acquire) or state.invalid_batch.load(.acquire) or state.failed.load(.acquire)) {
            return error.JobFailed;
        }
        return .{
            .tasks_completed = state.completed.load(.acquire),
            .tasks_stolen = 0,
            .distinct_workers = distinct,
            .cancelled = state.cancelled.load(.acquire),
            .deterministic = false,
        };
    }
};

/// Unified execution backend selecting either the built-in `PersistentThreadPool`
/// or an externally injected `HostJobDispatcher`.
pub const JobBackend = union(enum) {
    internal_pool: *PersistentThreadPool,
    host_dispatcher: *HostJobDispatcher,

    pub fn workerSlots(self: JobBackend) usize {
        return switch (self) {
            .internal_pool => |p| p.worker_count,
            .host_dispatcher => |d| d.max_worker_slots,
        };
    }

    pub fn isDeterministicSingleWorker(self: JobBackend) bool {
        return switch (self) {
            .internal_pool => |p| p.deterministic or p.worker_count == 1,
            .host_dispatcher => false,
        };
    }

    pub fn getWorkerArena(self: JobBackend, slot: usize) ?*ValueArena {
        return switch (self) {
            .internal_pool => |p| p.getWorkerArena(slot),
            .host_dispatcher => |d| d.getWorkerArena(slot),
        };
    }

    pub fn resetAllArenas(self: JobBackend) void {
        switch (self) {
            .internal_pool => |p| p.resetAllArenas(),
            .host_dispatcher => |d| d.resetAllArenas(),
        }
    }

    pub fn parallelFor(
        self: JobBackend,
        task_count: usize,
        cancel_token: ?*CancelToken,
        ctx: anytype,
        comptime worker_fn: fn (@TypeOf(ctx), usize) anyerror!void,
    ) !JobStats {
        return switch (self) {
            .internal_pool => |p| p.parallelFor(task_count, cancel_token, ctx, worker_fn),
            .host_dispatcher => |d| d.parallelFor(task_count, cancel_token, ctx, worker_fn),
        };
    }

    pub fn parallelForWithScratch(
        self: JobBackend,
        task_count: usize,
        cancel_token: ?*CancelToken,
        ctx: anytype,
        comptime worker_fn: fn (@TypeOf(ctx), usize, *ValueArena) anyerror!void,
    ) !JobStats {
        return switch (self) {
            .internal_pool => |p| p.parallelForWithScratch(task_count, cancel_token, ctx, worker_fn),
            .host_dispatcher => |d| d.parallelForWithScratch(task_count, cancel_token, ctx, worker_fn),
        };
    }
};
