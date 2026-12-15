// SPDX-License-Identifier: MIT
//! Persistent Work-Stealing CPU Thread Pool (`PersistentThreadPool`, `WorkStealingJobSystem`, `CancelToken`).
const std = @import("std");
const platform = @import("../tsfg-platform.zig");
const web_host = @import("../web-host.zig");
const values = @import("../core/values.zig");

pub const ValueArena = values.ValueArena;
pub const DEFAULT_WORKER_SCRATCH_BYTES: usize = 64 * 1024;

const WorkerIdSlot = if (platform.IS_WASM and !platform.IS_SHARED_WASM) struct {
    var current: usize = 0;
} else struct {
    threadlocal var current: usize = 0;
};

pub fn currentWorkerId() usize {
    return WorkerIdSlot.current;
}

pub fn setCurrentWorkerId(worker_id: usize) usize {
    const prev = WorkerIdSlot.current;
    WorkerIdSlot.current = worker_id;
    return prev;
}

/// Deterministic fixed pairwise binary reduction tree (`docs/tsfg-web-platform.md` §6.2).
/// Guarantees bit-identical floating-point reduction across 1-thread `single` and N-worker `shared` runs
/// regardless of task completion order. Strict IEEE-754 with canonical NaN normalization.
pub fn reduceBinaryTreeF32(scratch: []f32) f32 {
    @setFloatMode(.strict);
    if (scratch.len == 0) return 0.0;
    if (scratch.len == 1) {
        const c: f32 = if (std.math.isNan(scratch[0])) @bitCast(values.CANON_NAN_F32_BITS) else scratch[0];
        scratch[0] = c;
        return c;
    }
    var stride: usize = 1;
    while (stride < scratch.len) : (stride *= 2) {
        var i: usize = 0;
        while (i + stride < scratch.len) : (i += stride * 2) {
            const sum = scratch[i] + scratch[i + stride];
            scratch[i] = if (std.math.isNan(sum)) @bitCast(values.CANON_NAN_F32_BITS) else sum;
        }
    }
    return if (std.math.isNan(scratch[0])) @bitCast(values.CANON_NAN_F32_BITS) else scratch[0];
}

pub fn reduceBinaryTreeF64(scratch: []f64) f64 {
    @setFloatMode(.strict);
    if (scratch.len == 0) return 0.0;
    if (scratch.len == 1) {
        const c: f64 = if (std.math.isNan(scratch[0])) @bitCast(values.CANON_NAN_F64_BITS) else scratch[0];
        scratch[0] = c;
        return c;
    }
    var stride: usize = 1;
    while (stride < scratch.len) : (stride *= 2) {
        var i: usize = 0;
        while (i + stride < scratch.len) : (i += stride * 2) {
            const sum = scratch[i] + scratch[i + stride];
            scratch[i] = if (std.math.isNan(sum)) @bitCast(values.CANON_NAN_F64_BITS) else sum;
        }
    }
    return if (std.math.isNan(scratch[0])) @bitCast(values.CANON_NAN_F64_BITS) else scratch[0];
}

pub fn reduceBinaryTreeU64(scratch: []u64) u64 {
    if (scratch.len == 0) return 0;
    var stride: usize = 1;
    while (stride < scratch.len) : (stride *= 2) {
        var i: usize = 0;
        while (i + stride < scratch.len) : (i += stride * 2) {
            scratch[i] = scratch[i] +% scratch[i + stride];
        }
    }
    return scratch[0];
}

/// Unconditional TLS bind/restore guard shared across internal worker slices,
/// single-worker deterministic execution, and external host job dispatchers.
pub const WorkerTlsGuard = struct {
    prev_arena: ?*ValueArena,
    prev_worker_id: usize,

    pub inline fn enter(worker_id: usize, arena: *ValueArena) WorkerTlsGuard {
        const prev_arena = values.setCurrentWorkerArena(arena);
        const prev_wid = setCurrentWorkerId(worker_id);
        return .{
            .prev_arena = prev_arena,
            .prev_worker_id = prev_wid,
        };
    }

    pub inline fn exit(self: WorkerTlsGuard) void {
        _ = values.setCurrentWorkerArena(self.prev_arena);
        _ = setCurrentWorkerId(self.prev_worker_id);
    }
};

pub const CancelToken = struct {
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn cancel(self: *CancelToken) void {
        self.cancelled.store(true, .release);
    }

    pub fn reset(self: *CancelToken) void {
        self.cancelled.store(false, .release);
    }

    pub fn isCancelled(self: *const CancelToken) bool {
        return self.cancelled.load(.acquire);
    }
};

pub const JobStats = struct {
    tasks_completed: usize = 0,
    tasks_stolen: usize = 0,
    distinct_workers: usize = 0,
    cancelled: bool = false,
    failed: bool = false,
    deterministic: bool = false,
};

const SpinMutex = struct {
    flag: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fn lock(self: *SpinMutex) void {
        while (self.flag.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    fn unlock(self: *SpinMutex) void {
        self.flag.store(0, .release);
    }
};

pub const MAX_INTERNAL_POOL_WORKERS: usize = 32;

const WorkDeque = struct {
    mu: SpinMutex = .{},
    buf: []usize = &.{},
    head: usize = 0,
    tail: usize = 0,

    fn ensureCapacity(self: *WorkDeque, allocator: std.mem.Allocator, cap: usize) !void {
        if (self.buf.len >= cap) {
            self.head = 0;
            self.tail = 0;
            return;
        }
        const new_buf = try allocator.alloc(usize, cap);
        if (self.buf.len > 0) allocator.free(self.buf);
        self.buf = new_buf;
        self.head = 0;
        self.tail = 0;
    }

    fn push(self: *WorkDeque, allocator: std.mem.Allocator, task_idx: usize) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.tail >= self.buf.len) {
            const new_cap = if (self.buf.len == 0) 32 else self.buf.len * 2;
            const nb = try allocator.alloc(usize, new_cap);
            const count = self.tail - self.head;
            if (count > 0) @memcpy(nb[0..count], self.buf[self.head..self.tail]);
            if (self.buf.len > 0) allocator.free(self.buf);
            self.buf = nb;
            self.head = 0;
            self.tail = count;
        }
        self.buf[self.tail] = task_idx;
        self.tail += 1;
    }

    /// Owner pops LIFO from bottom in O(1) for cache locality.
    fn popLocal(self: *WorkDeque) ?usize {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.tail <= self.head) return null;
        self.tail -= 1;
        return self.buf[self.tail];
    }

    /// Thief steals FIFO from top in O(1).
    fn steal(self: *WorkDeque) ?usize {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.head >= self.tail) return null;
        const val = self.buf[self.head];
        self.head += 1;
        return val;
    }

    fn deinit(self: *WorkDeque, allocator: std.mem.Allocator) void {
        if (self.buf.len > 0) allocator.free(self.buf);
        self.buf = &.{};
        self.head = 0;
        self.tail = 0;
    }
};

const PoolThreadSlice = if (platform.IS_WASM) []void else []std.Thread;

/// Long-lived reusable worker thread pool with work-stealing deques, barrier completion,
/// cooperative `CancelToken`, deterministic single-thread fallback mode, and clean `deinit()`
/// joining every OS worker thread with zero thread leaks.
/// On `wasm32-web`: `single` runs deterministically in ascending order; `shared` delegates
/// parallel waves through `tsfg_host.worker_dispatch_and_wait` without spawning OS threads.
pub const PersistentThreadPool = struct {
    allocator: std.mem.Allocator,
    worker_count: usize,
    worker_scratch_bytes: usize = DEFAULT_WORKER_SCRATCH_BYTES,
    deterministic: bool = false,
    threads_spawned: usize = 0,
    threads: PoolThreadSlice,
    deques: []WorkDeque,
    worker_arenas: []ValueArena,
    // Job dispatch coordination
    shutdown: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    in_flight: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    epoch: platform.AtomicU64 = platform.AtomicU64.init(0),
    active_workers: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    total_dispatches: platform.AtomicU64 = platform.AtomicU64.init(0),
    current_n_workers: usize = 0,
    current_cancel: ?*CancelToken = null,
    current_ctx: ?*anyopaque = null,
    current_fn: ?*const fn (?*anyopaque, usize, *ValueArena) anyerror!void = null,
    completed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    stolen: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    borrow_conflict: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker_active: [MAX_INTERNAL_POOL_WORKERS]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** MAX_INTERNAL_POOL_WORKERS,
    worker_thread_ids: [MAX_INTERNAL_POOL_WORKERS]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** MAX_INTERNAL_POOL_WORKERS,
    slot_in_use: [MAX_INTERNAL_POOL_WORKERS]std.atomic.Value(u8) = [_]std.atomic.Value(u8){std.atomic.Value(u8).init(0)} ** MAX_INTERNAL_POOL_WORKERS,

    pub fn create(allocator: std.mem.Allocator, worker_count: usize) !*PersistentThreadPool {
        return createWithConfig(allocator, worker_count, false, DEFAULT_WORKER_SCRATCH_BYTES);
    }

    pub fn createWithMode(allocator: std.mem.Allocator, worker_count: usize, deterministic: bool) !*PersistentThreadPool {
        return createWithConfig(allocator, worker_count, deterministic, DEFAULT_WORKER_SCRATCH_BYTES);
    }

    pub fn createWithConfig(
        allocator: std.mem.Allocator,
        worker_count: usize,
        deterministic: bool,
        worker_scratch_bytes: usize,
    ) !*PersistentThreadPool {
        const eff_det = if (comptime platform.IS_WASM and !web_host.IS_SHARED_WASM) true else deterministic;
        const wc = if (eff_det) 1 else @min(@max(worker_count, 1), MAX_INTERNAL_POOL_WORKERS);
        const scratch_bytes = if (worker_scratch_bytes == 0) DEFAULT_WORKER_SCRATCH_BYTES else worker_scratch_bytes;
        const self = try allocator.create(PersistentThreadPool);
        errdefer allocator.destroy(self);
        const deques = try allocator.alloc(WorkDeque, wc);
        errdefer allocator.free(deques);
        for (deques) |*d| d.* = .{};
        const worker_arenas = try allocator.alloc(ValueArena, wc);
        errdefer allocator.free(worker_arenas);
        var arenas_initialized: usize = 0;
        errdefer {
            for (worker_arenas[0..arenas_initialized]) |*a| a.deinit();
        }
        for (0..wc) |w| {
            worker_arenas[w] = try ValueArena.init(allocator, scratch_bytes);
            arenas_initialized += 1;
        }

        if (comptime platform.IS_WASM) {
            self.* = .{
                .allocator = allocator,
                .worker_count = wc,
                .worker_scratch_bytes = scratch_bytes,
                .deterministic = eff_det,
                .threads_spawned = 0,
                .threads = &.{},
                .deques = deques,
                .worker_arenas = worker_arenas,
            };
            self.worker_thread_ids[0].store(platform.currentThreadId(), .release);
            return self;
        }

        const bg_threads = if (wc > 1) wc - 1 else 0;
        const threads = try allocator.alloc(std.Thread, bg_threads);
        errdefer allocator.free(threads);

        self.* = .{
            .allocator = allocator,
            .worker_count = wc,
            .worker_scratch_bytes = scratch_bytes,
            .deterministic = eff_det,
            .threads_spawned = 0,
            .threads = threads,
            .deques = deques,
            .worker_arenas = worker_arenas,
        };
        self.worker_thread_ids[0].store(platform.currentThreadId(), .release);

        var spawned: usize = 0;
        errdefer {
            self.shutdown.store(true, .release);
            _ = self.epoch.fetchAdd(1, .acq_rel);
            for (self.threads[0..spawned]) |th| th.join();
            for (self.deques) |*d| d.deinit(allocator);
        }
        for (1..wc) |w| {
            self.threads[w - 1] = try std.Thread.spawn(.{}, workerLoop, .{ self, w });
            spawned += 1;
        }
        self.threads_spawned = spawned;
        return self;
    }

    /// Cleanly signals shutdown, wakes all persistent workers, joins every OS thread, and frees all memory.
    pub fn deinit(self: *PersistentThreadPool) void {
        self.shutdown.store(true, .release);
        _ = self.epoch.fetchAdd(1, .acq_rel);
        if (comptime !platform.IS_WASM) {
            for (self.threads) |th| th.join();
            self.allocator.free(self.threads);
        }
        for (self.worker_arenas) |*a| a.deinit();
        self.allocator.free(self.worker_arenas);
        for (self.deques) |*d| d.deinit(self.allocator);
        self.allocator.free(self.deques);
        self.allocator.destroy(self);
    }

    pub fn destroy(self: *PersistentThreadPool) void {
        self.deinit();
    }

    pub fn isBusy(self: *const PersistentThreadPool) bool {
        return self.in_flight.load(.acquire) != 0 or self.active_workers.load(.acquire) != 0;
    }

    pub fn getTotalDispatches(self: *const PersistentThreadPool) u64 {
        return self.total_dispatches.load(.acquire);
    }

    pub fn getSpawnedThreadCount(self: *const PersistentThreadPool) usize {
        return self.threads_spawned;
    }

    pub fn getWorkerScratchBytes(self: *const PersistentThreadPool) usize {
        return self.worker_scratch_bytes;
    }

    pub fn getWorkerArena(self: *PersistentThreadPool, worker_idx: usize) ?*ValueArena {
        if (worker_idx >= self.worker_arenas.len) return null;
        return &self.worker_arenas[worker_idx];
    }

    pub fn resetAllArenas(self: *PersistentThreadPool) void {
        for (self.worker_arenas) |*a| a.reset();
    }

    pub fn currentWorkerArena() ?*ValueArena {
        return values.currentWorkerArena();
    }

    pub fn currentWorkerId() usize {
        return WorkerIdSlot.current;
    }

    pub fn getWorkerThreadId(self: *const PersistentThreadPool, worker_idx: usize) u32 {
        if (worker_idx >= 32) return 0;
        return self.worker_thread_ids[worker_idx].load(.acquire);
    }

    fn executeWorkerSlice(self: *PersistentThreadPool, id: usize) void {
        const func = self.current_fn orelse return;
        const n_active = self.current_n_workers;
        if (id >= n_active) return;
        const arena = &self.worker_arenas[id];
        const tls_guard = WorkerTlsGuard.enter(id, arena);
        defer {
            arena.reset();
            tls_guard.exit();
        }
        while (true) {
            if (self.failed.load(.acquire)) return;
            if (self.current_cancel) |ct| {
                if (ct.isCancelled()) {
                    self.cancelled.store(true, .release);
                    return;
                }
            }
            var task = self.deques[id].popLocal();
            var was_stolen = false;
            if (task == null) {
                var offset: usize = 1;
                while (offset < n_active) : (offset += 1) {
                    const victim = (id + offset) % n_active;
                    if (self.deques[victim].steal()) |stolen_task| {
                        task = stolen_task;
                        was_stolen = true;
                        break;
                    }
                }
            }
            const t_idx = task orelse return;
            if (id < 32) _ = self.worker_active[id].fetchAdd(1, .monotonic);
            if (was_stolen) _ = self.stolen.fetchAdd(1, .monotonic);
            arena.reset();
            func(self.current_ctx, t_idx, arena) catch |err| {
                if (err == error.BorrowConflict) self.borrow_conflict.store(true, .release);
                self.failed.store(true, .release);
                return;
            };
            _ = self.completed.fetchAdd(1, .acq_rel);
        }
    }

    fn workerLoop(self: *PersistentThreadPool, id: usize) void {
        if (comptime platform.IS_WASM) return;
        if (id < 32) self.worker_thread_ids[id].store(platform.currentThreadId(), .release);
        var seen_epoch: u64 = 0;
        while (true) {
            var spin: u32 = 0;
            while (true) {
                const cur = self.epoch.load(.acquire);
                if (cur != seen_epoch) {
                    seen_epoch = cur;
                    break;
                }
                if (self.shutdown.load(.acquire)) return;
                spin += 1;
                if (spin < 512) {
                    std.atomic.spinLoopHint();
                } else {
                    std.Thread.yield() catch {};
                }
            }
            if (self.shutdown.load(.acquire)) return;
            self.executeWorkerSlice(id);
            _ = self.active_workers.fetchSub(1, .acq_rel);
        }
    }

    pub fn parallelFor(
        self: *PersistentThreadPool,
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

    fn wasmSharedTaskTrampoline(task_idx: u32, ctx_ptr: u32, worker_slot: u32) callconv(.c) i32 {
        if (ctx_ptr == 0) return -1;
        const self: *PersistentThreadPool = @ptrFromInt(@as(usize, ctx_ptr));
        const func = self.current_fn orelse return -1;
        if (self.failed.load(.acquire)) return -1;
        if (self.current_cancel) |ct| {
            if (ct.isCancelled()) {
                self.cancelled.store(true, .release);
                return 0;
            }
        }
        const slot: usize = @intCast(worker_slot);
        if (slot >= self.worker_arenas.len or slot >= MAX_INTERNAL_POOL_WORKERS) {
            self.failed.store(true, .release);
            return -1;
        }
        if (self.slot_in_use[slot].cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) {
            self.failed.store(true, .release);
            return -1;
        }
        defer self.slot_in_use[slot].store(0, .release);

        const arena = &self.worker_arenas[slot];
        const tls_guard = WorkerTlsGuard.enter(slot, arena);
        defer {
            arena.reset();
            tls_guard.exit();
        }
        arena.reset();
        _ = self.worker_active[slot].fetchAdd(1, .monotonic);
        func(self.current_ctx, @intCast(task_idx), arena) catch |err| {
            if (err == error.BorrowConflict) self.borrow_conflict.store(true, .release);
            self.failed.store(true, .release);
            return -1;
        };
        _ = self.completed.fetchAdd(1, .acq_rel);
        return 0;
    }

    pub fn parallelForWithScratch(
        self: *PersistentThreadPool,
        task_count: usize,
        cancel_token: ?*CancelToken,
        ctx: anytype,
        comptime worker_fn: fn (@TypeOf(ctx), usize, *ValueArena) anyerror!void,
    ) !JobStats {
        if (task_count == 0) return .{ .deterministic = self.deterministic };
        if (self.in_flight.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) {
            return error.JobFailed;
        }
        defer self.in_flight.store(0, .release);
        _ = self.total_dispatches.fetchAdd(1, .acq_rel);

        // Deterministic single-thread fallback mode (exact 0..task_count ascending execution)
        if (self.deterministic or self.worker_count == 1 or (comptime platform.IS_WASM and !web_host.IS_SHARED_WASM)) {
            var stats = JobStats{ .distinct_workers = 1, .deterministic = true };
            const arena = &self.worker_arenas[0];
            const tls_guard = WorkerTlsGuard.enter(0, arena);
            defer {
                arena.reset();
                tls_guard.exit();
            }
            for (0..task_count) |i| {
                if (cancel_token) |ct| {
                    if (ct.isCancelled()) {
                        stats.cancelled = true;
                        return stats;
                    }
                }
                arena.reset();
                worker_fn(ctx, i, arena) catch |err| {
                    stats.failed = true;
                    if (err == error.BorrowConflict) return error.BorrowConflict;
                    return error.JobFailed;
                };
                stats.tasks_completed += 1;
            }
            return stats;
        }

        const CtxT = @TypeOf(ctx);
        var local_ctx = ctx;
        const n_workers = @min(self.worker_count, task_count);

        self.completed.store(0, .release);
        self.stolen.store(0, .release);
        self.failed.store(false, .release);
        self.borrow_conflict.store(false, .release);
        self.cancelled.store(false, .release);
        for (0..@min(self.worker_count, MAX_INTERNAL_POOL_WORKERS)) |w| {
            self.worker_active[w].store(0, .release);
            self.slot_in_use[w].store(0, .release);
        }
        self.current_n_workers = n_workers;
        self.current_cancel = cancel_token;
        self.current_ctx = @ptrCast(&local_ctx);
        self.current_fn = struct {
            fn thunk(raw: ?*anyopaque, idx: usize, arena: *ValueArena) anyerror!void {
                const typed: *CtxT = @ptrCast(@alignCast(raw.?));
                return worker_fn(typed.*, idx, arena);
            }
        }.thunk;

        // Shared Wasm mode: delegate wave execution to JS Job Workers via `tsfg_host.worker_dispatch_and_wait`
        if (comptime platform.IS_WASM and web_host.IS_SHARED_WASM) {
            if (task_count > std.math.maxInt(u32)) return error.JobFailed;
            const cb_idx: u32 = @intCast(@intFromPtr(&wasmSharedTaskTrampoline));
            const ctx_addr: u32 = @intCast(@intFromPtr(self));
            const rc = web_host.workerDispatchAndWait(@intCast(task_count), cb_idx, ctx_addr);
            var distinct: usize = 0;
            for (0..@min(self.worker_count, 32)) |w| {
                if (self.worker_active[w].load(.acquire) > 0) distinct += 1;
            }
            if (self.borrow_conflict.load(.acquire)) return error.BorrowConflict;
            if (rc != 0 or self.failed.load(.acquire)) return error.JobFailed;
            return .{
                .tasks_completed = self.completed.load(.acquire),
                .tasks_stolen = 0,
                .distinct_workers = distinct,
                .cancelled = self.cancelled.load(.acquire),
                .deterministic = false,
            };
        }

        for (0..n_workers) |w| {
            try self.deques[w].ensureCapacity(self.allocator, task_count);
        }
        // Skew distribution onto worker 0 so work-stealing balances load across persistent workers
        for (0..task_count) |t| {
            const owner: usize = if (t < (task_count * 2) / 3) 0 else (t % n_workers);
            try self.deques[owner].push(self.allocator, t);
        }

        // Wake all persistent worker threads (ZERO OS thread spawns!)
        const bg_count = self.threads.len;
        self.active_workers.store(bg_count, .release);
        _ = self.epoch.fetchAdd(1, .acq_rel);

        // Main thread participates as worker 0
        self.executeWorkerSlice(0);
        // Barrier completion: wait until every background worker finishes its slice
        while (self.active_workers.load(.acquire) > 0) {
            std.atomic.spinLoopHint();
        }

        var distinct: usize = 0;
        for (0..@min(n_workers, 32)) |w| {
            if (self.worker_active[w].load(.acquire) > 0) distinct += 1;
        }
        if (self.borrow_conflict.load(.acquire)) return error.BorrowConflict;
        if (self.failed.load(.acquire)) return error.JobFailed;
        return .{
            .tasks_completed = self.completed.load(.acquire),
            .tasks_stolen = self.stolen.load(.acquire),
            .distinct_workers = distinct,
            .cancelled = self.cancelled.load(.acquire),
            .deterministic = false,
        };
    }
};

/// Backward-compatible value-type WorkStealingJobSystem (preserves zero-leak value semantics for callers
/// such as `tsfg-runtime.zig` that do not call `deinit()`, while `PersistentThreadPool` is used directly
/// for zero-spawn multi-frame execution).
pub const WorkStealingJobSystem = struct {
    allocator: std.mem.Allocator,
    worker_count: usize,
    deterministic: bool,
    worker_scratch_bytes: usize = DEFAULT_WORKER_SCRATCH_BYTES,
    attached_pool: ?*PersistentThreadPool = null,

    pub fn init(allocator: std.mem.Allocator, worker_count: usize, deterministic: bool) WorkStealingJobSystem {
        return .{
            .allocator = allocator,
            .worker_count = if (worker_count == 0) 1 else worker_count,
            .deterministic = deterministic,
            .worker_scratch_bytes = DEFAULT_WORKER_SCRATCH_BYTES,
            .attached_pool = null,
        };
    }

    pub fn attachPool(self: *WorkStealingJobSystem, pool: *PersistentThreadPool) void {
        self.attached_pool = pool;
    }

    pub fn parallelFor(
        self: *WorkStealingJobSystem,
        task_count: usize,
        cancel_token: ?*CancelToken,
        ctx: anytype,
        comptime worker_fn: fn (@TypeOf(ctx), usize) anyerror!void,
    ) !JobStats {
        if (self.attached_pool) |pool| {
            return pool.parallelFor(task_count, cancel_token, ctx, worker_fn);
        }
        const pool = try PersistentThreadPool.createWithConfig(self.allocator, self.worker_count, self.deterministic, self.worker_scratch_bytes);
        defer pool.deinit();
        return pool.parallelFor(task_count, cancel_token, ctx, worker_fn);
    }

    pub fn parallelForWithScratch(
        self: *WorkStealingJobSystem,
        task_count: usize,
        cancel_token: ?*CancelToken,
        ctx: anytype,
        comptime worker_fn: fn (@TypeOf(ctx), usize, *ValueArena) anyerror!void,
    ) !JobStats {
        if (self.attached_pool) |pool| {
            return pool.parallelForWithScratch(task_count, cancel_token, ctx, worker_fn);
        }
        const pool = try PersistentThreadPool.createWithConfig(self.allocator, self.worker_count, self.deterministic, self.worker_scratch_bytes);
        defer pool.deinit();
        return pool.parallelForWithScratch(task_count, cancel_token, ctx, worker_fn);
    }
};
