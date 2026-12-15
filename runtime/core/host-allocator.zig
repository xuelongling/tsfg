// SPDX-License-Identifier: MIT
//! Zig `std.mem.Allocator` bridge wrapping C-ABI `TsfgAllocatorDesc` callbacks.
//! Preserves requested power-of-two alignments, supports optional host `realloc`,
//! and cleanly frees its own control block through the captured descriptor on destroy.

const std = @import("std");
const host_types = @import("host-types.zig");

pub const TsfgAllocatorDesc = host_types.TsfgAllocatorDesc;

pub const HostAllocatorError = error{
    InvalidAllocatorDesc,
    OutOfMemory,
};

pub fn validateDesc(desc: *const TsfgAllocatorDesc) HostAllocatorError!void {
    if (desc.struct_size != @sizeOf(TsfgAllocatorDesc)) return error.InvalidAllocatorDesc;
    if (desc.alloc == null or desc.free == null) return error.InvalidAllocatorDesc;
}

pub const HostAllocator = struct {
    desc: TsfgAllocatorDesc,

    pub fn init(desc: *const TsfgAllocatorDesc) HostAllocatorError!HostAllocator {
        try validateDesc(desc);
        return .{ .desc = desc.* };
    }

    /// Allocates the `HostAllocator` control block itself using the captured host `alloc`
    /// callback so 100% of engine allocations route through the host allocator with zero
    /// hidden fallback allocations.
    pub fn createSelf(desc: *const TsfgAllocatorDesc) HostAllocatorError!*HostAllocator {
        try validateDesc(desc);
        const captured = desc.*;
        const alloc_fn = captured.alloc.?;
        const free_fn = captured.free.?;
        const raw = alloc_fn(captured.user_data, @sizeOf(HostAllocator), @alignOf(HostAllocator)) orelse
            return error.OutOfMemory;
        if ((@intFromPtr(raw) & (@alignOf(HostAllocator) - 1)) != 0) {
            free_fn(captured.user_data, raw, @sizeOf(HostAllocator), @alignOf(HostAllocator));
            return error.InvalidAllocatorDesc;
        }
        const self: *HostAllocator = @ptrCast(@alignCast(raw));
        self.* = .{ .desc = captured };
        return self;
    }

    /// Copies the descriptor onto the stack before freeing `self` through `desc.free`,
    /// guaranteeing zero use-after-free during engine teardown.
    pub fn destroySelf(self: *HostAllocator) void {
        const captured = self.desc;
        if (captured.free) |free_fn| {
            free_fn(captured.user_data, self, @sizeOf(HostAllocator), @alignOf(HostAllocator));
        }
    }

    pub fn allocator(self: *HostAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = vtableAlloc,
        .resize = vtableResize,
        .remap = vtableRemap,
        .free = vtableFree,
    };

    fn vtableAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *HostAllocator = @ptrCast(@alignCast(ctx));
        const alloc_fn = self.desc.alloc orelse return null;
        const align_bytes = alignment.toByteUnits();
        const raw = alloc_fn(self.desc.user_data, len, align_bytes) orelse return null;
        if ((@intFromPtr(raw) & (align_bytes - 1)) != 0) {
            if (self.desc.free) |free_fn| {
                free_fn(self.desc.user_data, raw, len, align_bytes);
            }
            return null;
        }
        return @ptrCast(raw);
    }

    fn vtableResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ctx;
        _ = alignment;
        _ = ret_addr;
        // `resize` must never relocate; return false so callers fall through to `remap` or alloc+copy+free.
        return new_len == memory.len;
    }

    fn vtableRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        if (new_len == 0) return null;
        const self: *HostAllocator = @ptrCast(@alignCast(ctx));
        const realloc_fn = self.desc.realloc orelse return null;
        const align_bytes = alignment.toByteUnits();
        // Over-aligned allocations (> max_align_t) return null BEFORE calling host realloc so
        // `std.mem.Allocator` falls back safely to alloc+memcpy+free (preventing UAF/double-free).
        const max_c_align: usize = if (comptime @import("../tsfg-platform.zig").IS_WASM) 16 else @alignOf(std.c.max_align_t);
        if (align_bytes > max_c_align) return null;
        const raw = realloc_fn(self.desc.user_data, memory.ptr, memory.len, new_len, align_bytes) orelse return null;
        if ((@intFromPtr(raw) & (align_bytes - 1)) == 0) {
            return @ptrCast(raw);
        }
        // Host realloc consumed `memory.ptr` and returned a misaligned pointer: never return null
        // (which would tell std.mem.Allocator that `memory.ptr` is still live -> UAF/double-free).
        const alloc_fn = self.desc.alloc orelse @panic("HostAllocator: host realloc broke alignment with null alloc");
        const aligned_raw = alloc_fn(self.desc.user_data, new_len, align_bytes) orelse
            @panic("HostAllocator: OOM realigning buffer after host realloc consumed original pointer");
        if ((@intFromPtr(aligned_raw) & (align_bytes - 1)) != 0) {
            @panic("HostAllocator: host alloc returned misaligned pointer during realignment");
        }
        const dst: [*]u8 = @ptrCast(aligned_raw);
        const src: [*]const u8 = @ptrCast(raw);
        @memcpy(dst[0..@min(memory.len, new_len)], src[0..@min(memory.len, new_len)]);
        if (self.desc.free) |free_fn| free_fn(self.desc.user_data, raw, new_len, align_bytes);
        return dst;
    }

    fn vtableFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = ret_addr;
        const self: *HostAllocator = @ptrCast(@alignCast(ctx));
        const free_fn = self.desc.free orelse return;
        const align_bytes = alignment.toByteUnits();
        free_fn(self.desc.user_data, memory.ptr, memory.len, align_bytes);
    }
};

// ============================================================================
// Unit Tests
// ============================================================================
const TestTracker = struct {
    backing: std.mem.Allocator,
    alloc_calls: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    realloc_calls: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    free_calls: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    live_bytes: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    peak_bytes: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    fn updatePeak(self: *TestTracker, cur: i64) void {
        var prev = self.peak_bytes.load(.monotonic);
        while (cur > prev) {
            if (self.peak_bytes.cmpxchgWeak(prev, cur, .acq_rel, .monotonic)) |actual| {
                prev = actual;
            } else break;
        }
    }

    fn allocCb(ud: ?*anyopaque, size: usize, alignment: usize) callconv(.c) ?*anyopaque {
        const self: *TestTracker = @ptrCast(@alignCast(ud.?));
        const align_enum = std.mem.Alignment.fromByteUnits(@max(alignment, 1));
        const ptr = self.backing.rawAlloc(size, align_enum, 0) orelse return null;
        _ = self.alloc_calls.fetchAdd(1, .acq_rel);
        const now = self.live_bytes.fetchAdd(@intCast(size), .acq_rel) + @as(i64, @intCast(size));
        self.updatePeak(now);
        return ptr;
    }

    fn reallocCb(ud: ?*anyopaque, ptr_raw: ?*anyopaque, old_size: usize, new_size: usize, alignment: usize) callconv(.c) ?*anyopaque {
        const self: *TestTracker = @ptrCast(@alignCast(ud.?));
        const align_enum = std.mem.Alignment.fromByteUnits(@max(alignment, 1));
        const old_ptr: [*]u8 = @ptrCast(ptr_raw orelse return allocCb(ud, new_size, alignment));
        const new_ptr = self.backing.rawAlloc(new_size, align_enum, 0) orelse return null;
        @memcpy(new_ptr[0..@min(old_size, new_size)], old_ptr[0..@min(old_size, new_size)]);
        self.backing.rawFree(old_ptr[0..old_size], align_enum, 0);
        _ = self.realloc_calls.fetchAdd(1, .acq_rel);
        const delta: i64 = @as(i64, @intCast(new_size)) - @as(i64, @intCast(old_size));
        const now = self.live_bytes.fetchAdd(delta, .acq_rel) + delta;
        self.updatePeak(now);
        return new_ptr;
    }

    fn freeCb(ud: ?*anyopaque, ptr_raw: ?*anyopaque, size: usize, alignment: usize) callconv(.c) void {
        const self: *TestTracker = @ptrCast(@alignCast(ud.?));
        const ptr: [*]u8 = @ptrCast(ptr_raw orelse return);
        const align_enum = std.mem.Alignment.fromByteUnits(@max(alignment, 1));
        self.backing.rawFree(ptr[0..size], align_enum, 0);
        _ = self.free_calls.fetchAdd(1, .acq_rel);
        _ = self.live_bytes.fetchSub(@intCast(size), .acq_rel);
    }
};

test "HostAllocator rejects invalid struct_size (smaller or larger) and null callbacks" {
    var bad_small = TsfgAllocatorDesc{
        .struct_size = 4,
        .alloc = TestTracker.allocCb,
        .free = TestTracker.freeCb,
    };
    try std.testing.expectError(error.InvalidAllocatorDesc, HostAllocator.createSelf(&bad_small));

    var bad_large = TsfgAllocatorDesc{
        .struct_size = @sizeOf(TsfgAllocatorDesc) + 8,
        .alloc = TestTracker.allocCb,
        .free = TestTracker.freeCb,
    };
    try std.testing.expectError(error.InvalidAllocatorDesc, HostAllocator.createSelf(&bad_large));

    var no_alloc = TsfgAllocatorDesc{
        .struct_size = @sizeOf(TsfgAllocatorDesc),
        .alloc = null,
        .free = TestTracker.freeCb,
    };
    try std.testing.expectError(error.InvalidAllocatorDesc, HostAllocator.createSelf(&no_alloc));

    var no_free = TsfgAllocatorDesc{
        .struct_size = @sizeOf(TsfgAllocatorDesc),
        .alloc = TestTracker.allocCb,
        .free = null,
    };
    try std.testing.expectError(error.InvalidAllocatorDesc, HostAllocator.createSelf(&no_free));
}

test "HostAllocator tracks aligned alloc/realloc/free, over-aligned remap fallback, new_len==0 guard, and zero leaks" {
    var tracker = TestTracker{ .backing = std.testing.allocator };
    const desc = TsfgAllocatorDesc{
        .struct_size = @sizeOf(TsfgAllocatorDesc),
        .user_data = &tracker,
        .alloc = TestTracker.allocCb,
        .realloc = TestTracker.reallocCb,
        .free = TestTracker.freeCb,
    };

    const ha = try HostAllocator.createSelf(&desc);
    const alloc = ha.allocator();

    // 64-byte over-aligned buffer (> max_align_t): remap safely returns null BEFORE calling realloc_fn
    const buf64 = try alloc.alignedAlloc(u8, .@"64", 256);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(buf64.ptr) & 63);
    @memset(buf64, 0xAB);

    const grown64 = try alloc.realloc(buf64, 512);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(grown64.ptr) & 63);
    for (grown64[0..256]) |b| try std.testing.expectEqual(@as(u8, 0xAB), b);
    try std.testing.expectEqual(@as(u64, 0), tracker.realloc_calls.load(.acquire));
    alloc.free(grown64);

    // Normal-aligned buffer (<= max_align_t): remap routes through host realloc_fn
    const buf8 = try alloc.alloc(u64, 16);
    for (buf8, 0..) |*slot, i| slot.* = @as(u64, i) * 7;
    // Direct remap with new_len == 0 MUST return null without invoking host realloc_fn
    try std.testing.expectEqual(@as(?[*]u8, null), alloc.rawRemap(std.mem.sliceAsBytes(buf8), .@"8", 0, 0));
    try std.testing.expectEqual(@as(u64, 0), tracker.realloc_calls.load(.acquire));

    const grown8 = try alloc.realloc(buf8, 64);
    for (grown8[0..16], 0..) |v, i| try std.testing.expectEqual(@as(u64, i) * 7, v);
    try std.testing.expect(tracker.realloc_calls.load(.acquire) >= 1);
    alloc.free(grown8);

    ha.destroySelf();
    try std.testing.expectEqual(@as(i64, 0), tracker.live_bytes.load(.acquire));
    try std.testing.expect(tracker.alloc_calls.load(.acquire) >= 3);
    try std.testing.expectEqual(tracker.alloc_calls.load(.acquire), tracker.free_calls.load(.acquire));

    // Also test realloc == null fallback path
    var tracker2 = TestTracker{ .backing = std.testing.allocator };
    const desc_no_realloc = TsfgAllocatorDesc{
        .struct_size = @sizeOf(TsfgAllocatorDesc),
        .user_data = &tracker2,
        .alloc = TestTracker.allocCb,
        .realloc = null,
        .free = TestTracker.freeCb,
    };
    const ha2 = try HostAllocator.createSelf(&desc_no_realloc);
    const alloc2 = ha2.allocator();
    var list: std.ArrayListUnmanaged(u64) = .empty;
    for (0..64) |i| try list.append(alloc2, i * 3);
    for (0..64) |i| try std.testing.expectEqual(@as(u64, i * 3), list.items[i]);
    list.deinit(alloc2);
    ha2.destroySelf();
    try std.testing.expectEqual(@as(u64, 0), tracker2.realloc_calls.load(.acquire));
    try std.testing.expectEqual(@as(i64, 0), tracker2.live_bytes.load(.acquire));
    try std.testing.expectEqual(tracker2.alloc_calls.load(.acquire), tracker2.free_calls.load(.acquire));
}
