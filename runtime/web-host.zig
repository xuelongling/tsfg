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
const CAPS_UNINIT: u32 = 0;
const CAPS_DENIED: u32 = 1;
const CAPS_ALLOWED: u32 = 2;

var g_host_caps_state = std.atomic.Value(u32).init(CAPS_UNINIT);

/// Latches `host_capabilities.dynamic_native_code` exactly once at startup via a single
/// atomic tri-state (`0 = uninit`, `1 = denied`, `2 = allowed`).
/// Any subsequent invocation fails closed (`CAPABILITY_ALREADY_LOCKED = -101`) without mutating state.
pub fn initHostCapabilities(dynamic_native_code: u32) i32 {
    const desired: u32 = if (dynamic_native_code != 0) CAPS_ALLOWED else CAPS_DENIED;
    if (g_host_caps_state.cmpxchgStrong(CAPS_UNINIT, desired, .acq_rel, .acquire) != null) {
        return CAPABILITY_ALREADY_LOCKED;
    }
    return 0;
}

pub fn isHostCapabilitiesInitialized() bool {
    return g_host_caps_state.load(.acquire) != CAPS_UNINIT;
}

/// Fail-closed capability query: returns `true` ONLY if initialized once with `dynamic_native_code != 0`.
pub fn canUseDynamicNativeCode() bool {
    return g_host_caps_state.load(.acquire) == CAPS_ALLOWED;
}

pub fn resetHostCapabilitiesForTest() void {
    if (comptime !builtin.is_test) {
        @compileError("resetHostCapabilitiesForTest is strictly forbidden outside Zig unit tests");
    }
    g_host_caps_state.store(CAPS_UNINIT, .release);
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
pub const SharedWasmSlabAllocator = struct {
    pub const page_size: comptime_int = 65536;
    const max_usize = std.math.maxInt(usize);
    const bigpage_count = max_usize / page_size;
    const min_class = std.math.log2(std.math.ceilPowerOfTwoAssert(usize, 1 + @sizeOf(usize)));
    const min_slot_size: usize = @as(usize, 1) << min_class;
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

    const BigPageInfo = struct {
        pow2_pages: usize,
        class: usize,
        slot_size_bytes: usize,
    };

    const SlotLayout = struct {
        actual_len: usize,
        slot_size: usize,
        class: usize,
    };

    fn computeSlotLayout(len: usize, buf_align: usize) ?SlotLayout {
        if (buf_align > page_size) return null;
        const len_plus_hdr = std.math.add(usize, len, @sizeOf(usize)) catch return null;
        const actual_len = @max(@max(len_plus_hdr, buf_align), min_slot_size);
        const slot_size = std.math.ceilPowerOfTwo(usize, actual_len) catch return null;
        const log2_slot = std.math.log2(slot_size);
        if (log2_slot < min_class) return null;
        return .{
            .actual_len = actual_len,
            .slot_size = slot_size,
            .class = log2_slot - min_class,
        };
    }

    inline fn bigPagesNeeded(byte_count: usize) ?usize {
        const padded = std.math.add(usize, byte_count, page_size + (@sizeOf(usize) - 1)) catch return null;
        return padded / page_size;
    }

    fn computeBigPageInfo(n: usize) ?BigPageInfo {
        if (n == 0 or n > bigpage_count / 2) return null;
        const pow2_pages = std.math.ceilPowerOfTwo(usize, n) catch return null;
        const class = std.math.log2(pow2_pages);
        if (class >= big_size_class_count) return null;
        const slot_size_bytes = std.math.mul(usize, pow2_pages, page_size) catch return null;
        return .{
            .pow2_pages = pow2_pages,
            .class = class,
            .slot_size_bytes = slot_size_bytes,
        };
    }

    fn allocBigPagesLocked(info: BigPageInfo, grow: *GrowNotice) usize {
        const top_free_ptr = global.big_frees[info.class];
        if (top_free_ptr != 0) {
            const node: *usize = @ptrFromInt(top_free_ptr + (info.slot_size_bytes - @sizeOf(usize)));
            global.big_frees[info.class] = node.*;
            return top_free_ptr;
        }

        if (comptime !IS_WASM) return 0;
        const prev_page = @wasmMemoryGrow(0, info.pow2_pages);
        if (prev_page == -1) return 0;
        const old_pages: u32 = @intCast(prev_page);
        const added_pages: u32 = @intCast(info.pow2_pages);
        grow.old_pages = old_pages;
        grow.new_pages = old_pages +| added_pages;
        return @as(usize, old_pages) * page_size;
    }

    pub fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const buf_align = alignment.toByteUnits();
        if (buf_align > page_size) return null;
        if (len == 0) return @ptrFromInt(buf_align);

        const layout = computeSlotLayout(len, buf_align) orelse return null;
        const big_info: ?BigPageInfo = if (layout.class >= size_class_count) blk: {
            const bp = bigPagesNeeded(layout.actual_len) orelse return null;
            break :blk computeBigPageInfo(bp) orelse return null;
        } else null;
        const one_page_info = computeBigPageInfo(1) orelse return null;

        var grow = GrowNotice{};
        var addr: usize = 0;

        global.mu.lock();
        if (layout.class < size_class_count) {
            const top_free_ptr = global.frees[layout.class];
            if (top_free_ptr != 0) {
                const node: *usize = @ptrFromInt(top_free_ptr + (layout.slot_size - @sizeOf(usize)));
                global.frees[layout.class] = node.*;
                addr = top_free_ptr;
            } else {
                const next_addr = global.next_addrs[layout.class];
                if (next_addr % page_size == 0) {
                    const fresh = allocBigPagesLocked(one_page_info, &grow);
                    if (fresh != 0) {
                        global.next_addrs[layout.class] = fresh + layout.slot_size;
                        addr = fresh;
                    }
                } else {
                    global.next_addrs[layout.class] = next_addr + layout.slot_size;
                    addr = next_addr;
                }
            }
        } else {
            addr = allocBigPagesLocked(big_info.?, &grow);
        }
        global.mu.unlock();

        if (grow.new_pages > grow.old_pages) {
            notifyMemoryGrow(grow.old_pages, grow.new_pages);
        }
        return if (addr == 0) null else @ptrFromInt(addr);
    }

    pub fn resize(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) bool {
        const buf_align = alignment.toByteUnits();
        if (buf_align > page_size) return false;
        if (buf.len == 0) return new_len == 0;
        if (new_len == 0) return false;

        const old_layout = computeSlotLayout(buf.len, buf_align) orelse return false;
        const new_layout = computeSlotLayout(new_len, buf_align) orelse return false;

        if (old_layout.class < size_class_count) {
            if (new_layout.class >= size_class_count) return false;
            return old_layout.slot_size == new_layout.slot_size;
        } else {
            // Prevent big-to-small regime transition that would later free a 64KiB+ page into a small slab.
            if (new_layout.class < size_class_count) return false;
            const old_bp = bigPagesNeeded(old_layout.actual_len) orelse return false;
            const old_info = computeBigPageInfo(old_bp) orelse return false;
            const new_bp = bigPagesNeeded(new_layout.actual_len) orelse return false;
            const new_info = computeBigPageInfo(new_bp) orelse return false;
            return old_info.pow2_pages == new_info.pow2_pages;
        }
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    pub fn free(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, _: usize) void {
        if (buf.len == 0) return;
        const buf_align = alignment.toByteUnits();
        const layout = computeSlotLayout(buf.len, buf_align) orelse return;
        const addr = @intFromPtr(buf.ptr);

        if (layout.class < size_class_count) {
            global.mu.lock();
            const node: *usize = @ptrFromInt(addr + (layout.slot_size - @sizeOf(usize)));
            node.* = global.frees[layout.class];
            global.frees[layout.class] = addr;
            global.mu.unlock();
        } else {
            const bp = bigPagesNeeded(layout.actual_len) orelse return;
            const info = computeBigPageInfo(bp) orelse return;
            global.mu.lock();
            const node: *usize = @ptrFromInt(addr + (info.slot_size_bytes - @sizeOf(usize)));
            node.* = global.big_frees[info.class];
            global.big_frees[info.class] = addr;
            global.mu.unlock();
        }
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

test "web-host capability latch uses single atomic tri-state and fails closed" {
    resetHostCapabilitiesForTest();
    defer resetHostCapabilitiesForTest();

    // Uninitialized (0) -> fail closed
    try std.testing.expectEqual(CAPS_UNINIT, g_host_caps_state.load(.acquire));
    try std.testing.expect(!isHostCapabilitiesInitialized());
    try std.testing.expect(!canUseDynamicNativeCode());

    // Latch to denied (1) (minigame container)
    try std.testing.expectEqual(@as(i32, 0), initHostCapabilities(0));
    try std.testing.expectEqual(CAPS_DENIED, g_host_caps_state.load(.acquire));
    try std.testing.expect(isHostCapabilitiesInitialized());
    try std.testing.expect(!canUseDynamicNativeCode());

    // Forged second call attempting to escalate to dynamic_native_code=1 MUST fail closed
    try std.testing.expectEqual(CAPABILITY_ALREADY_LOCKED, initHostCapabilities(1));
    try std.testing.expectEqual(CAPS_DENIED, g_host_caps_state.load(.acquire));
    try std.testing.expect(!canUseDynamicNativeCode());

    // Reset in test, latch to allowed (2) (browser container), confirm immutable
    resetHostCapabilitiesForTest();
    try std.testing.expectEqual(@as(i32, 0), initHostCapabilities(1));
    try std.testing.expectEqual(CAPS_ALLOWED, g_host_caps_state.load(.acquire));
    try std.testing.expect(isHostCapabilitiesInitialized());
    try std.testing.expect(canUseDynamicNativeCode());
    try std.testing.expectEqual(CAPABILITY_ALREADY_LOCKED, initHostCapabilities(0));
    try std.testing.expectEqual(CAPS_ALLOWED, g_host_caps_state.load(.acquire));
    try std.testing.expect(canUseDynamicNativeCode());
}

test "SharedWasmSlabAllocator rejects overflow, excessive alignment, zero-len underflow, and big-to-small resize" {
    var dummy_ctx: u8 = 0;
    const align8 = std.mem.Alignment.fromByteUnits(8);
    const align1 = std.mem.Alignment.fromByteUnits(1);
    const align64k = std.mem.Alignment.fromByteUnits(65536);
    const align128k = std.mem.Alignment.fromByteUnits(131072);

    // 1. Excessive alignment (> page_size = 65536) rejected cleanly
    try std.testing.expectEqual(@as(?[*]u8, null), SharedWasmSlabAllocator.alloc(&dummy_ctx, 64, align128k, 0));

    // 2. Huge / overflowing lengths rejected BEFORE locking or multiplying (no panic / spinlock deadlock)
    try std.testing.expectEqual(@as(?[*]u8, null), SharedWasmSlabAllocator.alloc(&dummy_ctx, std.math.maxInt(usize), align8, 0));
    try std.testing.expectEqual(@as(?[*]u8, null), SharedWasmSlabAllocator.alloc(&dummy_ctx, std.math.maxInt(usize) - 16, align8, 0));
    try std.testing.expectEqual(@as(?SharedWasmSlabAllocator.BigPageInfo, null), SharedWasmSlabAllocator.computeBigPageInfo(0));
    try std.testing.expectEqual(@as(?SharedWasmSlabAllocator.BigPageInfo, null), SharedWasmSlabAllocator.computeBigPageInfo(SharedWasmSlabAllocator.bigpage_count / 2 + 1));
    try std.testing.expectEqual(@as(?usize, null), SharedWasmSlabAllocator.bigPagesNeeded(std.math.maxInt(usize) - 4));

    // 3. Zero-length alloc/resize/free guarded against log2 underflow
    const zero_ptr = SharedWasmSlabAllocator.alloc(&dummy_ctx, 0, align1, 0);
    try std.testing.expect(zero_ptr != null);
    const zero_slice: []u8 = zero_ptr.?[0..0];
    try std.testing.expect(SharedWasmSlabAllocator.resize(&dummy_ctx, zero_slice, align1, 0, 0));
    try std.testing.expect(!SharedWasmSlabAllocator.resize(&dummy_ctx, zero_slice, align1, 16, 0));
    SharedWasmSlabAllocator.free(&dummy_ctx, zero_slice, align1, 0);

    // 4. Big-to-small resize MUST return false so 64KiB+ pages are never freed into small slabs
    var backing: [128]u8 align(16) = undefined;
    const fake_big_1p: []u8 = backing[0..1].ptr[0..50000];
    try std.testing.expect(!SharedWasmSlabAllocator.resize(&dummy_ctx, fake_big_1p, align8, 16, 0));
    try std.testing.expect(!SharedWasmSlabAllocator.resize(&dummy_ctx, fake_big_1p, align8, 0, 0));
    // Staying within the exact same big-page power-of-two class succeeds
    try std.testing.expect(SharedWasmSlabAllocator.resize(&dummy_ctx, fake_big_1p, align8, 60000, 0));
    // Growing into a larger big-page class returns false
    try std.testing.expect(!SharedWasmSlabAllocator.resize(&dummy_ctx, fake_big_1p, align8, 131072, 0));
    // Valid 64KiB alignment stays in big-page regime
    const fake_aligned_big: []u8 = backing[0..1].ptr[0..65536];
    try std.testing.expect(SharedWasmSlabAllocator.resize(&dummy_ctx, fake_aligned_big, align64k, 65536, 0));
    try std.testing.expect(!SharedWasmSlabAllocator.resize(&dummy_ctx, fake_aligned_big, align128k, 65536, 0));
    // Small-to-small same class succeeds; small-to-big returns false
    const fake_small: []u8 = backing[0..20];
    try std.testing.expect(SharedWasmSlabAllocator.resize(&dummy_ctx, fake_small, align8, 24, 0));
    try std.testing.expect(!SharedWasmSlabAllocator.resize(&dummy_ctx, fake_small, align8, 65536, 0));
    // Spinlock must remain unlocked after all error paths
    try std.testing.expectEqual(@as(u32, 0), SharedWasmSlabAllocator.global.mu.state.load(.acquire));
}
