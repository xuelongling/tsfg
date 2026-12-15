// SPDX-License-Identifier: MIT
//! Minimal Freestanding Web Host Contract (`tsfg_web_host_v1`) under Wasm import namespace `"tsfg_host"`.
//!
//! Zero WASI/POSIX/libc dependencies:
//!   - Core imports (single & shared): `monotonic_now_ns`, `fill_entropy`, `on_memory_grow`,
//!     `log_write`, `on_trap`.
//!   - Shared-only imports (`+atomics` builds only): `worker_dispatch_and_wait`, `worker_notify`,
//!     `worker_wait`.
//!   - Linear-memory allocator wrapper observing `@wasmMemorySize(0)` growth and notifying
//!     `tsfg_host.on_memory_grow(old_pages, new_pages)` immediately after every `memory.grow`.
//!   - Unforgeable write-once `HostCapabilities` latch (`dynamic_native_code`).
const std = @import("std");
const builtin = @import("builtin");

pub const IS_WASM: bool = (builtin.cpu.arch == .wasm32);
pub const IS_SHARED_WASM: bool = IS_WASM and std.Target.wasm.featureSetHas(builtin.cpu.features, .atomics);

pub const WEB_ABI_VERSION: u32 = 1;
pub const THREADING_MODE_SINGLE: u32 = 1;
pub const THREADING_MODE_SHARED: u32 = 2;
pub const THREADING_MODE: u32 = if (IS_SHARED_WASM) THREADING_MODE_SHARED else THREADING_MODE_SINGLE;

pub const CAPABILITY_DENIED: i32 = -100;
pub const CAPABILITY_ALREADY_LOCKED: i32 = -101;

// ============================================================================
// 1. `tsfg_web_host_v1` Wasm Imports (module "tsfg_host")
// ============================================================================
const CoreImports = if (IS_WASM) struct {
    extern "tsfg_host" fn monotonic_now_ns() callconv(.c) i64;
    extern "tsfg_host" fn fill_entropy(ptr: u32, len: u32) callconv(.c) i32;
    extern "tsfg_host" fn on_memory_grow(old_pages: u32, new_pages: u32) callconv(.c) void;
    extern "tsfg_host" fn log_write(level: i32, ptr: u32, len: u32) callconv(.c) void;
    extern "tsfg_host" fn on_trap(trap_code: i32, msg_ptr: u32, msg_len: u32) callconv(.c) void;
} else struct {};

const SharedImports = if (IS_SHARED_WASM) struct {
    extern "tsfg_host" fn worker_dispatch_and_wait(task_count: u32, cb_table_idx: u32, ctx_ptr: u32) callconv(.c) i32;
    extern "tsfg_host" fn worker_notify(addr: u32, count: u32) callconv(.c) i32;
    extern "tsfg_host" fn worker_wait(addr: u32, expected: i32, timeout_ns: i64) callconv(.c) i32;
} else struct {};

pub fn monotonicNowNs() i64 {
    if (comptime IS_WASM) {
        return CoreImports.monotonic_now_ns();
    }
    return 0;
}

pub fn fillEntropy(buf: []u8) bool {
    if (buf.len == 0) return true;
    if (comptime IS_WASM) {
        const ptr: u32 = @intCast(@intFromPtr(buf.ptr));
        const len: u32 = @intCast(buf.len);
        return CoreImports.fill_entropy(ptr, len) == 0;
    }
    @memset(buf, 0);
    return false;
}

var g_memory_grow_count = std.atomic.Value(u32).init(0);

pub fn notifyMemoryGrow(old_pages: u32, new_pages: u32) void {
    if (new_pages <= old_pages) return;
    _ = g_memory_grow_count.fetchAdd(1, .acq_rel);
    if (comptime IS_WASM) {
        CoreImports.on_memory_grow(old_pages, new_pages);
    }
}

pub fn memoryGrowNotificationCount() u32 {
    return g_memory_grow_count.load(.acquire);
}

pub fn logWrite(level: i32, bytes: []const u8) void {
    if (bytes.len == 0) return;
    if (comptime IS_WASM) {
        const ptr: u32 = @intCast(@intFromPtr(bytes.ptr));
        const len: u32 = @intCast(bytes.len);
        CoreImports.log_write(level, ptr, len);
    }
}

pub fn onTrap(trap_code: i32, msg: []const u8) void {
    if (comptime IS_WASM) {
        const ptr: u32 = if (msg.len > 0) @intCast(@intFromPtr(msg.ptr)) else 0;
        const len: u32 = @intCast(msg.len);
        CoreImports.on_trap(trap_code, ptr, len);
    }
}

pub fn workerDispatchAndWait(task_count: u32, cb_table_idx: u32, ctx_ptr: u32) i32 {
    if (comptime IS_SHARED_WASM) {
        return SharedImports.worker_dispatch_and_wait(task_count, cb_table_idx, ctx_ptr);
    }
    return -1;
}

pub fn workerNotify(addr: u32, count: u32) i32 {
    if (comptime IS_SHARED_WASM) {
        return SharedImports.worker_notify(addr, count);
    }
    return -1;
}

pub fn workerWait(addr: u32, expected: i32, timeout_ns: i64) i32 {
    if (comptime IS_SHARED_WASM) {
        return SharedImports.worker_wait(addr, expected, timeout_ns);
    }
    return -1;
}

// ============================================================================
// 2. Unforgeable Write-Once Host Capability Latch (`dynamic_native_code`)
// ============================================================================
var g_caps_initialized = std.atomic.Value(u8).init(0);
var g_dynamic_native_code = std.atomic.Value(u8).init(0);

/// Latches `host_capabilities.dynamic_native_code` exactly once at startup.
/// Any subsequent invocation fails closed (`CAPABILITY_ALREADY_LOCKED = -101`) without mutating state.
pub fn initHostCapabilities(dynamic_native_code: u32) i32 {
    if (g_caps_initialized.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) {
        return CAPABILITY_ALREADY_LOCKED;
    }
    g_dynamic_native_code.store(if (dynamic_native_code != 0) 1 else 0, .release);
    return 0;
}

pub fn isHostCapabilitiesInitialized() bool {
    return g_caps_initialized.load(.acquire) != 0;
}

/// Fail-closed capability query: returns `true` ONLY if initialized once with `dynamic_native_code != 0`.
pub fn canUseDynamicNativeCode() bool {
    return g_caps_initialized.load(.acquire) != 0 and g_dynamic_native_code.load(.acquire) != 0;
}

pub fn resetHostCapabilitiesForTest() void {
    if (comptime !builtin.is_test) {
        @compileError("resetHostCapabilitiesForTest is strictly forbidden outside Zig unit tests");
    }
    g_dynamic_native_code.store(0, .release);
    g_caps_initialized.store(0, .release);
}

// ============================================================================
// 3. Freestanding Wasm Linear-Memory Allocator with `on_memory_grow` Hook
// ============================================================================
const AllocSpinLock = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn lock(self: *AllocSpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *AllocSpinLock) void {
        self.state.store(0, .release);
    }
};

/// Single-threaded Wasm allocator wrapper around `std.heap.wasm_allocator` that detects
/// every linear memory page expansion via `@wasmMemorySize(0)` and notifies `tsfg_host.on_memory_grow`.
const SingleWasmGrowAllocator = struct {
    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const old_pages: u32 = @intCast(@wasmMemorySize(0));
        const res = std.heap.wasm_allocator.rawAlloc(len, alignment, ret_addr);
        const new_pages: u32 = @intCast(@wasmMemorySize(0));
        if (new_pages > old_pages) {
            notifyMemoryGrow(old_pages, new_pages);
        }
        return res;
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const old_pages: u32 = @intCast(@wasmMemorySize(0));
        const ok = std.heap.wasm_allocator.rawResize(memory, alignment, new_len, ret_addr);
        const new_pages: u32 = @intCast(@wasmMemorySize(0));
        if (new_pages > old_pages) {
            notifyMemoryGrow(old_pages, new_pages);
        }
        return ok;
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const old_pages: u32 = @intCast(@wasmMemorySize(0));
        const res = std.heap.wasm_allocator.rawRemap(memory, alignment, new_len, ret_addr);
        const new_pages: u32 = @intCast(@wasmMemorySize(0));
        if (new_pages > old_pages) {
            notifyMemoryGrow(old_pages, new_pages);
        }
        return res;
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        std.heap.wasm_allocator.rawFree(memory, alignment, ret_addr);
    }
};

/// Thread-safe power-of-two slab allocator for `wasm32` `+atomics` (`shared`) builds
/// (Zig 0.16's `std.heap.WasmAllocator` is single-threaded only).
/// Protected by an atomic spinlock and emits `tsfg_host.on_memory_grow` after unlocking.
const SharedWasmSlabAllocator = struct {
    const page_size: comptime_int = 65536;
    const max_usize = std.math.maxInt(usize);
    const bigpage_count = max_usize / page_size;
    const min_class = std.math.log2(std.math.ceilPowerOfTwoAssert(usize, 1 + @sizeOf(usize)));
    const size_class_count = std.math.log2(page_size) - min_class;
    const big_size_class_count = std.math.log2(bigpage_count);

    mu: AllocSpinLock = .{},
    next_addrs: [size_class_count]usize = [_]usize{0} ** size_class_count,
    frees: [size_class_count]usize = [_]usize{0} ** size_class_count,
    big_frees: [big_size_class_count]usize = [_]usize{0} ** big_size_class_count,

    var global: SharedWasmSlabAllocator = .{};

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    const GrowNotice = struct {
        old_pages: u32 = 0,
        new_pages: u32 = 0,
    };

    inline fn bigPagesNeeded(byte_count: usize) usize {
        return (byte_count + (page_size + (@sizeOf(usize) - 1))) / page_size;
    }

    fn allocBigPagesLocked(n: usize, grow: *GrowNotice) usize {
        const pow2_pages = std.math.ceilPowerOfTwoAssert(usize, n);
        const slot_size_bytes = pow2_pages * page_size;
        const class = std.math.log2(pow2_pages);
        if (class >= big_size_class_count) return 0;

        const top_free_ptr = global.big_frees[class];
        if (top_free_ptr != 0) {
            const node: *usize = @ptrFromInt(top_free_ptr + (slot_size_bytes - @sizeOf(usize)));
            global.big_frees[class] = node.*;
            return top_free_ptr;
        }

        const old_pages: u32 = @intCast(@wasmMemorySize(0));
        const prev_page = @wasmMemoryGrow(0, pow2_pages);
        if (prev_page == -1) return 0;
        const new_pages: u32 = @intCast(@wasmMemorySize(0));
        if (new_pages > old_pages) {
            grow.old_pages = old_pages;
            grow.new_pages = new_pages;
        }
        return @as(usize, @intCast(prev_page)) * page_size;
    }

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const actual_len = @max(len +| @sizeOf(usize), alignment.toByteUnits());
        const slot_size = std.math.ceilPowerOfTwo(usize, actual_len) catch return null;
        const class = std.math.log2(slot_size) - min_class;

        var grow = GrowNotice{};
        var addr: usize = 0;

        global.mu.lock();
        if (class < size_class_count) {
            const top_free_ptr = global.frees[class];
            if (top_free_ptr != 0) {
                const node: *usize = @ptrFromInt(top_free_ptr + (slot_size - @sizeOf(usize)));
                global.frees[class] = node.*;
                addr = top_free_ptr;
            } else {
                const next_addr = global.next_addrs[class];
                if (next_addr % page_size == 0) {
                    const fresh = allocBigPagesLocked(1, &grow);
                    if (fresh != 0) {
                        global.next_addrs[class] = fresh + slot_size;
                        addr = fresh;
                    }
                } else {
                    global.next_addrs[class] = next_addr + slot_size;
                    addr = next_addr;
                }
            }
        } else {
            const bigpages_needed = bigPagesNeeded(actual_len);
            addr = allocBigPagesLocked(bigpages_needed, &grow);
        }
        global.mu.unlock();

        if (grow.new_pages > grow.old_pages) {
            notifyMemoryGrow(grow.old_pages, grow.new_pages);
        }
        return if (addr == 0) null else @ptrFromInt(addr);
    }

    fn resize(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) bool {
        const buf_align = alignment.toByteUnits();
        const old_actual_len = @max(buf.len + @sizeOf(usize), buf_align);
        const new_actual_len = @max(new_len +| @sizeOf(usize), buf_align);
        const old_small_slot = std.math.ceilPowerOfTwoAssert(usize, old_actual_len);
        const old_class = std.math.log2(old_small_slot) - min_class;
        if (old_class < size_class_count) {
            const new_small_slot = std.math.ceilPowerOfTwo(usize, new_actual_len) catch return false;
            return old_small_slot == new_small_slot;
        } else {
            const old_bp = bigPagesNeeded(old_actual_len);
            const old_pow2 = std.math.ceilPowerOfTwoAssert(usize, old_bp);
            const new_bp = bigPagesNeeded(new_actual_len);
            const new_pow2 = std.math.ceilPowerOfTwo(usize, new_bp) catch return false;
            return old_pow2 == new_pow2;
        }
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, _: usize) void {
        const buf_align = alignment.toByteUnits();
        const actual_len = @max(buf.len + @sizeOf(usize), buf_align);
        const slot_size = std.math.ceilPowerOfTwoAssert(usize, actual_len);
        const class = std.math.log2(slot_size) - min_class;
        const addr = @intFromPtr(buf.ptr);

        global.mu.lock();
        if (class < size_class_count) {
            const node: *usize = @ptrFromInt(addr + (slot_size - @sizeOf(usize)));
            node.* = global.frees[class];
            global.frees[class] = addr;
        } else {
            const bigpages_needed = bigPagesNeeded(actual_len);
            const pow2_pages = std.math.ceilPowerOfTwoAssert(usize, bigpages_needed);
            const big_slot_bytes = pow2_pages * page_size;
            const node: *usize = @ptrFromInt(addr + (big_slot_bytes - @sizeOf(usize)));
            const big_class = std.math.log2(pow2_pages);
            if (big_class < big_size_class_count) {
                node.* = global.big_frees[big_class];
                global.big_frees[big_class] = addr;
            }
        }
        global.mu.unlock();
    }
};

/// Returns the freestanding Wasm linear-memory allocator that notifies `tsfg_host.on_memory_grow`
/// whenever linear memory expands. On host platforms, falls back to `std.heap.page_allocator`.
pub fn wasmHostAllocator() std.mem.Allocator {
    if (comptime IS_WASM) {
        if (comptime builtin.single_threaded) {
            return .{
                .ptr = undefined,
                .vtable = &SingleWasmGrowAllocator.vtable,
            };
        } else {
            return .{
                .ptr = undefined,
                .vtable = &SharedWasmSlabAllocator.vtable,
            };
        }
    }
    return std.heap.page_allocator;
}

/// Drop-in replacement for `std.heap.DebugAllocator` (`c_gpa`) on `wasm32-freestanding`.
pub const WasmCAllocator = struct {
    pub fn allocator(self: *WasmCAllocator) std.mem.Allocator {
        _ = self;
        return wasmHostAllocator();
    }
};

test "web-host capability latch is write-once and fails closed" {
    resetHostCapabilitiesForTest();
    defer resetHostCapabilitiesForTest();

    // Uninitialized -> fail closed
    try std.testing.expect(!isHostCapabilitiesInitialized());
    try std.testing.expect(!canUseDynamicNativeCode());

    // Latch to false (minigame container)
    try std.testing.expectEqual(@as(i32, 0), initHostCapabilities(0));
    try std.testing.expect(isHostCapabilitiesInitialized());
    try std.testing.expect(!canUseDynamicNativeCode());

    // Forged second call attempting to escalate to dynamic_native_code=1 MUST fail closed
    try std.testing.expectEqual(CAPABILITY_ALREADY_LOCKED, initHostCapabilities(1));
    try std.testing.expect(!canUseDynamicNativeCode());

    // Reset in test, latch to true (browser container), confirm immutable
    resetHostCapabilitiesForTest();
    try std.testing.expectEqual(@as(i32, 0), initHostCapabilities(1));
    try std.testing.expect(canUseDynamicNativeCode());
    try std.testing.expectEqual(CAPABILITY_ALREADY_LOCKED, initHostCapabilities(0));
    try std.testing.expect(canUseDynamicNativeCode());
}
