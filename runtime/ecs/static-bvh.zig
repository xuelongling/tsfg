// SPDX-License-Identifier: MIT
//! Wave P4-4 Native `@Vector` SIMD Copy-on-Write `StaticBVH` (`runtime/ecs/static-bvh.zig`).
//!
//! Features:
//!   - Iterative midpoint-split flat BVH builder over entity AABBs.
//!   - Strict IEEE-754 `@Vector(4, f32)` SIMD slab ray-AABB intersection (`@setFloatMode(.strict)`,
//!     zero FMA, zero unguarded AVX — lowers cleanly to SSE2/NEON/Wasm SIMD128).
//!   - O(1) refcounted CoW snapshot/restore integrated with `SnapshotRing`.
//!   - Deterministic `(t_enter, EntityHandle)` sorted `ReadScratchSpan<u64>` output via `ValueArena`.
const std = @import("std");
const spatial_grid = @import("spatial-grid.zig");
const values = @import("../core/values.zig");

const ValueArena = values.ValueArena;

pub const AabbEntry = struct {
    min_x: f32,
    min_y: f32,
    min_z: f32,
    max_x: f32,
    max_y: f32,
    max_z: f32,
    handle: u64,
};

pub const BvhNode = struct {
    min_x: f32,
    min_y: f32,
    min_z: f32,
    max_x: f32,
    max_y: f32,
    max_z: f32,
    /// When `count > 0`, leaf covering `leaves[first .. first + count]`.
    /// When `count == 0`, internal node with children `left = first`, `right = right_or_pad`.
    first: u32,
    right_child: u32,
    count: u32,
};

pub const BvhDataCow = struct {
    allocator: std.mem.Allocator,
    refcount: u32 = 1,
    version: u64 = 0,
    nodes: []BvhNode = &.{},
    leaves: []AabbEntry = &.{},

    fn create(allocator: std.mem.Allocator, node_cap: usize, leaf_count: usize, version: u64) !*BvhDataCow {
        const self = try allocator.create(BvhDataCow);
        errdefer allocator.destroy(self);
        const nodes: []BvhNode = if (node_cap > 0) try allocator.alloc(BvhNode, node_cap) else &.{};
        errdefer if (nodes.len > 0) allocator.free(nodes);
        const leaves: []AabbEntry = if (leaf_count > 0) try allocator.alloc(AabbEntry, leaf_count) else &.{};
        self.* = .{
            .allocator = allocator,
            .refcount = 1,
            .version = version,
            .nodes = nodes,
            .leaves = leaves,
        };
        return self;
    }

    pub fn retain(self: *BvhDataCow) void {
        self.refcount += 1;
    }

    pub fn release(self: *BvhDataCow) void {
        if (self.refcount <= 1) {
            const a = self.allocator;
            if (self.nodes.len > 0) a.free(self.nodes);
            if (self.leaves.len > 0) a.free(self.leaves);
            a.destroy(self);
        } else {
            self.refcount -= 1;
        }
    }
};

const RayHit = struct {
    t_enter: f32,
    handle: u64,

    fn lessThan(_: void, a: RayHit, b: RayHit) bool {
        @setFloatMode(.strict);
        if (a.t_enter < b.t_enter) return true;
        if (a.t_enter > b.t_enter) return false;
        return a.handle < b.handle;
    }
};

inline fn finiteInvDir(d: f32) ?f32 {
    @setFloatMode(.strict);
    if (!std.math.isFinite(d) or d == 0.0) return null;
    const inv = 1.0 / d;
    if (!std.math.isFinite(inv)) return null;
    return inv;
}

inline fn rayAabbSlabAxis(o: f32, d: f32, inv_opt: ?f32, bmin: f32, bmax: f32, t_min: *f32, t_max: *f32) bool {
    @setFloatMode(.strict);
    if (!std.math.isFinite(o) or !std.math.isFinite(d) or !std.math.isFinite(bmin) or !std.math.isFinite(bmax)) return false;
    if (bmin > bmax) return false;
    const inv_d = inv_opt orelse {
        return o >= bmin and o <= bmax;
    };
    const t1 = (bmin - o) * inv_d;
    const t2 = (bmax - o) * inv_d;
    if (std.math.isNan(t1) or std.math.isNan(t2)) return false;
    const lo = if (t1 < t2) t1 else t2;
    const hi = if (t1 > t2) t1 else t2;
    if (lo > t_min.*) t_min.* = lo;
    if (hi < t_max.*) t_max.* = hi;
    return t_max.* >= t_min.*;
}

/// Strict IEEE-754 `@Vector(4, f32)` slab ray-vs-AABB test (lane 0=X, 1=Y, 2=Z, 3=0).
/// Returns entry distance `t_enter >= 0` when `[t_enter, t_exit]` overlaps `[0, max_dist]`.
/// Rejects NaN/Inf slabs & origins cleanly and avoids `0 * Inf = NaN` for zero/subnormal directions.
inline fn rayAabbSlabSimd(
    ox: f32,
    oy: f32,
    oz: f32,
    dx: f32,
    dy: f32,
    dz: f32,
    inv_dx_opt: ?f32,
    inv_dy_opt: ?f32,
    inv_dz_opt: ?f32,
    min_x: f32,
    min_y: f32,
    min_z: f32,
    max_x: f32,
    max_y: f32,
    max_z: f32,
    max_dist: f32,
) ?f32 {
    @setFloatMode(.strict);
    if (!std.math.isFinite(min_x) or !std.math.isFinite(min_y) or !std.math.isFinite(min_z) or
        !std.math.isFinite(max_x) or !std.math.isFinite(max_y) or !std.math.isFinite(max_z) or
        min_x > max_x or min_y > max_y or min_z > max_z)
    {
        return null;
    }
    if (inv_dx_opt != null and inv_dy_opt != null and inv_dz_opt != null) {
        const Vec4 = @Vector(4, f32);
        const orig = Vec4{ ox, oy, oz, 0.0 };
        const inv_d = Vec4{ inv_dx_opt.?, inv_dy_opt.?, inv_dz_opt.?, 1.0 };
        const bmin = Vec4{ min_x, min_y, min_z, 0.0 };
        const bmax = Vec4{ max_x, max_y, max_z, max_dist };

        const t1 = (bmin - orig) * inv_d;
        const t2 = (bmax - orig) * inv_d;
        if (std.math.isNan(t1[0]) or std.math.isNan(t1[1]) or std.math.isNan(t1[2]) or
            std.math.isNan(t2[0]) or std.math.isNan(t2[1]) or std.math.isNan(t2[2]))
        {
            return null;
        }
        const tlo: Vec4 = @select(f32, t1 < t2, t1, t2);
        const thi: Vec4 = @select(f32, t1 > t2, t1, t2);

        var t_min: f32 = 0.0;
        if (tlo[0] > t_min) t_min = tlo[0];
        if (tlo[1] > t_min) t_min = tlo[1];
        if (tlo[2] > t_min) t_min = tlo[2];

        var t_max: f32 = max_dist;
        if (thi[0] < t_max) t_max = thi[0];
        if (thi[1] < t_max) t_max = thi[1];
        if (thi[2] < t_max) t_max = thi[2];

        if (t_max >= t_min) return t_min;
        return null;
    }
    var t_min: f32 = 0.0;
    var t_max: f32 = max_dist;
    if (!rayAabbSlabAxis(ox, dx, inv_dx_opt, min_x, max_x, &t_min, &t_max)) return null;
    if (!rayAabbSlabAxis(oy, dy, inv_dy_opt, min_y, max_y, &t_min, &t_max)) return null;
    if (!rayAabbSlabAxis(oz, dz, inv_dz_opt, min_z, max_z, &t_min, &t_max)) return null;
    return t_min;
}

fn computeBounds(items: []const AabbEntry) struct {
    min_x: f32,
    min_y: f32,
    min_z: f32,
    max_x: f32,
    max_y: f32,
    max_z: f32,
} {
    @setFloatMode(.strict);
    var mn_x = items[0].min_x;
    var mn_y = items[0].min_y;
    var mn_z = items[0].min_z;
    var mx_x = items[0].max_x;
    var mx_y = items[0].max_y;
    var mx_z = items[0].max_z;
    for (items[1..]) |e| {
        if (e.min_x < mn_x) mn_x = e.min_x;
        if (e.min_y < mn_y) mn_y = e.min_y;
        if (e.min_z < mn_z) mn_z = e.min_z;
        if (e.max_x > mx_x) mx_x = e.max_x;
        if (e.max_y > mx_y) mx_y = e.max_y;
        if (e.max_z > mx_z) mx_z = e.max_z;
    }
    return .{ .min_x = mn_x, .min_y = mn_y, .min_z = mn_z, .max_x = mx_x, .max_y = mx_y, .max_z = mx_z };
}

fn entryCenter(e: AabbEntry, axis: u2) f32 {
    @setFloatMode(.strict);
    return switch (axis) {
        0 => (e.min_x + e.max_x) * 0.5,
        1 => (e.min_y + e.max_y) * 0.5,
        else => (e.min_z + e.max_z) * 0.5,
    };
}

pub const StaticBVH = struct {
    allocator: std.mem.Allocator,
    data: *BvhDataCow,
    next_version: u64 = 1,
    cow_detaches: u64 = 0,
    hits_tmp: std.ArrayList(RayHit) = .empty,
    handles_tmp: std.ArrayList(u64) = .empty,
    stage_entries: std.ArrayList(AabbEntry) = .empty,

    const LEAF_TARGET: usize = 4;

    pub fn init(allocator: std.mem.Allocator) !StaticBVH {
        const empty = try BvhDataCow.create(allocator, 0, 0, 0);
        return .{
            .allocator = allocator,
            .data = empty,
        };
    }

    pub fn deinit(self: *StaticBVH) void {
        self.data.release();
        self.hits_tmp.deinit(self.allocator);
        self.handles_tmp.deinit(self.allocator);
        self.stage_entries.deinit(self.allocator);
    }

    pub fn count(self: *const StaticBVH) usize {
        return self.data.leaves.len;
    }

    pub fn captureCow(self: *StaticBVH) *BvhDataCow {
        self.data.retain();
        return self.data;
    }

    pub fn restoreCow(self: *StaticBVH, snap: *BvhDataCow) void {
        snap.retain();
        self.data.release();
        self.data = snap;
    }

    pub fn clearStaging(self: *StaticBVH) void {
        self.stage_entries.clearRetainingCapacity();
    }

    pub fn insertStaging(
        self: *StaticBVH,
        handle: u64,
        min_x: f32,
        min_y: f32,
        min_z: f32,
        max_x: f32,
        max_y: f32,
        max_z: f32,
    ) !void {
        try self.stage_entries.append(self.allocator, .{
            .min_x = min_x,
            .min_y = min_y,
            .min_z = min_z,
            .max_x = max_x,
            .max_y = max_y,
            .max_z = max_z,
            .handle = handle,
        });
    }

    pub fn buildFromStaging(self: *StaticBVH) !usize {
        try self.rebuild(self.stage_entries.items);
        return self.data.leaves.len;
    }

    /// Build a flat immutable BVH (detaching cleanly if a CoW snapshot retains the prior tree).
    pub fn rebuild(self: *StaticBVH, entries: []const AabbEntry) !void {
        @setFloatMode(.strict);
        const ver = self.next_version;
        self.next_version +%= 1;
        if (self.data.refcount > 1) self.cow_detaches += 1;

        if (entries.len == 0) {
            const empty = try BvhDataCow.create(self.allocator, 0, 0, ver);
            self.data.release();
            self.data = empty;
            return;
        }

        const fresh = try BvhDataCow.create(self.allocator, entries.len * 2, entries.len, ver);
        errdefer fresh.release();
        @memcpy(fresh.leaves, entries);

        const BuildTask = struct { node_idx: u32, first: u32, count: u32 };
        var stack: std.ArrayList(BuildTask) = .empty;
        defer stack.deinit(self.allocator);
        var node_count: u32 = 1;
        try stack.append(self.allocator, .{ .node_idx = 0, .first = 0, .count = @intCast(entries.len) });

        while (stack.pop()) |task| {
            const slice = fresh.leaves[task.first .. task.first + task.count];
            const b = computeBounds(slice);
            if (task.count <= LEAF_TARGET) {
                fresh.nodes[task.node_idx] = .{
                    .min_x = b.min_x,
                    .min_y = b.min_y,
                    .min_z = b.min_z,
                    .max_x = b.max_x,
                    .max_y = b.max_y,
                    .max_z = b.max_z,
                    .first = task.first,
                    .right_child = 0,
                    .count = task.count,
                };
                continue;
            }

            const ex = b.max_x - b.min_x;
            const ey = b.max_y - b.min_y;
            const ez = b.max_z - b.min_z;
            const axis: u2 = if (ex >= ey and ex >= ez) 0 else if (ey >= ez) 1 else 2;
            const mid_c: f32 = switch (axis) {
                0 => (b.min_x + b.max_x) * 0.5,
                1 => (b.min_y + b.max_y) * 0.5,
                else => (b.min_z + b.max_z) * 0.5,
            };

            // Deterministic in-place midpoint partition.
            var split: usize = 0;
            for (0..slice.len) |i| {
                if (entryCenter(slice[i], axis) < mid_c) {
                    const tmp = slice[split];
                    slice[split] = slice[i];
                    slice[i] = tmp;
                    split += 1;
                }
            }
            if (split == 0 or split == slice.len) {
                split = slice.len / 2;
            }

            const left_idx = node_count;
            const right_idx = node_count + 1;
            node_count += 2;
            fresh.nodes[task.node_idx] = .{
                .min_x = b.min_x,
                .min_y = b.min_y,
                .min_z = b.min_z,
                .max_x = b.max_x,
                .max_y = b.max_y,
                .max_z = b.max_z,
                .first = left_idx,
                .right_child = right_idx,
                .count = 0,
            };
            try stack.append(self.allocator, .{ .node_idx = right_idx, .first = task.first + @as(u32, @intCast(split)), .count = task.count - @as(u32, @intCast(split)) });
            try stack.append(self.allocator, .{ .node_idx = left_idx, .first = task.first, .count = @as(u32, @intCast(split)) });
        }

        // Trim unused node tail when leaf target > 1.
        if (node_count < fresh.nodes.len) {
            const trimmed = try self.allocator.alloc(BvhNode, node_count);
            @memcpy(trimmed, fresh.nodes[0..node_count]);
            self.allocator.free(fresh.nodes);
            fresh.nodes = trimmed;
        }
        self.data.release();
        self.data = fresh;
    }

    /// Iterative `@Vector(4, f32)` SIMD slab raycast returning hits sorted by `(t_enter, handle)`
    /// inside caller `ValueArena` (`ReadScratchSpan<u64>`, zero GC allocations).
    pub fn raycast(
        self: *StaticBVH,
        origin: [3]f32,
        dir: [3]f32,
        max_dist: f32,
        arena: *ValueArena,
    ) !u64 {
        @setFloatMode(.strict);
        self.hits_tmp.clearRetainingCapacity();
        self.handles_tmp.clearRetainingCapacity();
        if (self.data.nodes.len == 0 or
            !std.math.isFinite(origin[0]) or !std.math.isFinite(origin[1]) or !std.math.isFinite(origin[2]) or
            !std.math.isFinite(dir[0]) or !std.math.isFinite(dir[1]) or !std.math.isFinite(dir[2]) or
            !std.math.isFinite(max_dist) or max_dist < 0.0)
        {
            return arena.allocScratchHandle(values.SCRATCH_ELEM_U64, 0, false);
        }

        const inv_dx_opt = finiteInvDir(dir[0]);
        const inv_dy_opt = finiteInvDir(dir[1]);
        const inv_dz_opt = finiteInvDir(dir[2]);

        var inline_stack: [128]u32 = undefined;
        var heap_stack: std.ArrayList(u32) = .empty;
        defer heap_stack.deinit(self.allocator);
        var using_heap = false;
        var sp: usize = 1;
        inline_stack[0] = 0;

        while (true) {
            const node_idx: u32 = if (using_heap)
                (heap_stack.pop() orelse break)
            else blk: {
                if (sp == 0) break;
                sp -= 1;
                break :blk inline_stack[sp];
            };
            const node = self.data.nodes[node_idx];
            if (rayAabbSlabSimd(
                origin[0], origin[1], origin[2],
                dir[0], dir[1], dir[2],
                inv_dx_opt, inv_dy_opt, inv_dz_opt,
                node.min_x, node.min_y, node.min_z,
                node.max_x, node.max_y, node.max_z,
                max_dist,
            ) == null) continue;

            if (node.count > 0) {
                const slice = self.data.leaves[node.first .. node.first + node.count];
                for (slice) |leaf| {
                    if (rayAabbSlabSimd(
                        origin[0], origin[1], origin[2],
                        dir[0], dir[1], dir[2],
                        inv_dx_opt, inv_dy_opt, inv_dz_opt,
                        leaf.min_x, leaf.min_y, leaf.min_z,
                        leaf.max_x, leaf.max_y, leaf.max_z,
                        max_dist,
                    )) |t_enter| {
                        try self.hits_tmp.append(self.allocator, .{ .t_enter = t_enter, .handle = leaf.handle });
                    }
                }
            } else if (!using_heap and sp + 2 <= inline_stack.len) {
                inline_stack[sp] = node.right_child;
                inline_stack[sp + 1] = node.first;
                sp += 2;
            } else {
                if (!using_heap) {
                    try heap_stack.ensureTotalCapacity(self.allocator, sp + 2);
                    heap_stack.appendSliceAssumeCapacity(inline_stack[0..sp]);
                    using_heap = true;
                }
                try heap_stack.append(self.allocator, node.right_child);
                try heap_stack.append(self.allocator, node.first);
            }
        }

        if (self.hits_tmp.items.len > 1) {
            std.mem.sort(RayHit, self.hits_tmp.items, {}, RayHit.lessThan);
        }
        try self.handles_tmp.ensureTotalCapacity(self.allocator, self.hits_tmp.items.len);
        for (self.hits_tmp.items) |h| {
            self.handles_tmp.appendAssumeCapacity(h.handle);
        }
        const handle = try arena.allocScratchHandle(values.SCRATCH_ELEM_U64, @intCast(self.handles_tmp.items.len), false);
        if (self.handles_tmp.items.len > 0) {
            const view = arena.resolveScratchFast(handle) orelse return error.SpanExpired;
            @memcpy(view.ptr[0 .. self.handles_tmp.items.len * @sizeOf(u64)], std.mem.sliceAsBytes(self.handles_tmp.items));
        }
        return handle;
    }
};

// ============================================================================
// Unit Tests: Raycast Ordering, CoW Rollback, Zero-Axis Safety
// ============================================================================
test "Wave P4-4 StaticBVH: SIMD slab raycast deterministic order, zero-dir axes, and CoW rollback" {
    const allocator = std.testing.allocator;
    var arena = try ValueArena.init(allocator, 65536);
    defer arena.deinit();

    var bvh = try StaticBVH.init(allocator);
    defer bvh.deinit();

    const entries = [_]AabbEntry{
        .{ .min_x = 10.0, .min_y = -1.0, .min_z = -1.0, .max_x = 12.0, .max_y = 1.0, .max_z = 1.0, .handle = spatial_grid.packEntityHandle(.{ .index = 3, .generation = 1 }) },
        .{ .min_x = 2.0, .min_y = -1.0, .min_z = -1.0, .max_x = 4.0, .max_y = 1.0, .max_z = 1.0, .handle = spatial_grid.packEntityHandle(.{ .index = 1, .generation = 1 }) },
        .{ .min_x = 2.0, .min_y = 5.0, .min_z = -1.0, .max_x = 4.0, .max_y = 7.0, .max_z = 1.0, .handle = spatial_grid.packEntityHandle(.{ .index = 2, .generation = 1 }) },
        .{ .min_x = 6.0, .min_y = -0.5, .min_z = -0.5, .max_x = 8.0, .max_y = 0.5, .max_z = 0.5, .handle = spatial_grid.packEntityHandle(.{ .index = 5, .generation = 2 }) },
        .{ .min_x = 20.0, .min_y = -1.0, .min_z = -1.0, .max_x = 22.0, .max_y = 1.0, .max_z = 1.0, .handle = spatial_grid.packEntityHandle(.{ .index = 9, .generation = 1 }) },
    };
    try bvh.rebuild(&entries);
    const snap = bvh.captureCow();
    defer snap.release();

    // Ray along +X (dir.y == 0, dir.z == 0 exercises safeInvDir!) with maxDist=15 hits index 1, 5, 3 in distance order.
    const sh = try bvh.raycast(.{ 0.0, 0.0, 0.0 }, .{ 1.0, 0.0, 0.0 }, 15.0, &arena);
    try std.testing.expectEqual(@as(u32, 3), try arena.scratchHandleLen(sh));
    try std.testing.expectEqual(entries[1].handle, (try arena.scratchHandleGet(sh, 0)).payload);
    try std.testing.expectEqual(entries[3].handle, (try arena.scratchHandleGet(sh, 1)).payload);
    try std.testing.expectEqual(entries[0].handle, (try arena.scratchHandleGet(sh, 2)).payload);

    // Mutate after snapshot -> CoW detaches cleanly.
    try bvh.rebuild(entries[0..1]);
    try std.testing.expectEqual(@as(u64, 1), bvh.cow_detaches);
    try std.testing.expectEqual(@as(usize, 1), bvh.count());

    bvh.restoreCow(snap);
    try std.testing.expectEqual(@as(usize, 5), bvh.count());
    const sh2 = try bvh.raycast(.{ 0.0, 0.0, 0.0 }, .{ 1.0, 0.0, 0.0 }, 15.0, &arena);
    try std.testing.expectEqual(@as(u32, 3), try arena.scratchHandleLen(sh2));
}

test "RF-P4 StaticBVH: subnormal dir, NaN slab/origin rejected, and deep tree (>128 stack) zero drops" {
    const allocator = std.testing.allocator;
    var arena = try ValueArena.init(allocator, 65536);
    defer arena.deinit();

    var bvh = try StaticBVH.init(allocator);
    defer bvh.deinit();

    const nan = std.math.nan(f32);
    const subnormal: f32 = @bitCast(@as(u32, 1));
    const entries = [_]AabbEntry{
        .{ .min_x = 1.0, .min_y = -1.0, .min_z = -1.0, .max_x = 3.0, .max_y = 1.0, .max_z = 1.0, .handle = 1 },
        .{ .min_x = nan, .min_y = -1.0, .min_z = -1.0, .max_x = 3.0, .max_y = 1.0, .max_z = 1.0, .handle = 2 },
    };
    try bvh.rebuild(&entries);

    // Subnormal dir.y/dir.z (1.0/subnormal == +Inf) must hit box 1 cleanly and NEVER hit NaN box 2!
    const sh_sub = try bvh.raycast(.{ 0.0, 0.0, 0.0 }, .{ 1.0, subnormal, -subnormal }, 10.0, &arena);
    try std.testing.expectEqual(@as(u32, 1), try arena.scratchHandleLen(sh_sub));
    try std.testing.expectEqual(@as(u64, 1), (try arena.scratchHandleGet(sh_sub, 0)).payload);

    // NaN origin must return 0 hits (never silent hit).
    const sh_nan = try bvh.raycast(.{ nan, 0.0, 0.0 }, .{ 1.0, 0.0, 0.0 }, 10.0, &arena);
    try std.testing.expectEqual(@as(u32, 0), try arena.scratchHandleLen(sh_nan));

    // Directly test a synthetic >140-level deep tree exceeding inline_stack[128] to verify heap fallback!
    // Node `depth + 1` is a miss sentinel pushed as right_child so stack grows past 128 linearly in O(depth).
    const depth: usize = 160;
    const miss_idx: u32 = @intCast(depth + 1);
    const deep_nodes = try allocator.alloc(BvhNode, depth + 2);
    const deep_leaves = try allocator.alloc(AabbEntry, 1);
    deep_leaves[0] = .{ .min_x = 1.0, .min_y = -1.0, .min_z = -1.0, .max_x = 2.0, .max_y = 1.0, .max_z = 1.0, .handle = 777 };
    for (0..depth) |i| {
        deep_nodes[i] = .{
            .min_x = 0.0, .min_y = -2.0, .min_z = -2.0,
            .max_x = 5.0, .max_y = 2.0, .max_z = 2.0,
            .first = @intCast(i + 1),
            .right_child = miss_idx,
            .count = 0,
        };
    }
    deep_nodes[depth] = .{
        .min_x = 1.0, .min_y = -1.0, .min_z = -1.0,
        .max_x = 2.0, .max_y = 1.0, .max_z = 1.0,
        .first = 0, .right_child = 0, .count = 1,
    };
    deep_nodes[miss_idx] = .{
        .min_x = 50.0, .min_y = 50.0, .min_z = 50.0,
        .max_x = 60.0, .max_y = 60.0, .max_z = 60.0,
        .first = 0, .right_child = 0, .count = 0,
    };
    const deep_cow = try allocator.create(BvhDataCow);
    deep_cow.* = .{ .allocator = allocator, .refcount = 1, .version = 99, .nodes = deep_nodes, .leaves = deep_leaves };
    defer deep_cow.release();
    bvh.restoreCow(deep_cow);
    const sh_deep = try bvh.raycast(.{ 0.0, 0.0, 0.0 }, .{ 1.0, 0.0, 0.0 }, 10.0, &arena);
    try std.testing.expectEqual(@as(u32, 1), try arena.scratchHandleLen(sh_deep));
    try std.testing.expectEqual(@as(u64, 777), (try arena.scratchHandleGet(sh_deep, 0)).payload);
}
