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

/// Strict IEEE-754 `@Vector(4, f32)` slab ray-vs-AABB test (lane 0=X, 1=Y, 2=Z, 3=0).
/// Returns entry distance `t_enter >= 0` when `[t_enter, t_exit]` overlaps `[0, max_dist]`.
inline fn rayAabbSlabSimd(
    ox: f32,
    oy: f32,
    oz: f32,
    inv_dx: f32,
    inv_dy: f32,
    inv_dz: f32,
    min_x: f32,
    min_y: f32,
    min_z: f32,
    max_x: f32,
    max_y: f32,
    max_z: f32,
    max_dist: f32,
) ?f32 {
    @setFloatMode(.strict);
    const Vec4 = @Vector(4, f32);
    const orig = Vec4{ ox, oy, oz, 0.0 };
    const inv_d = Vec4{ inv_dx, inv_dy, inv_dz, 1.0 };
    const bmin = Vec4{ min_x, min_y, min_z, 0.0 };
    const bmax = Vec4{ max_x, max_y, max_z, max_dist };

    const t1 = (bmin - orig) * inv_d;
    const t2 = (bmax - orig) * inv_d;
    // Strict IEEE-754 elementwise min/max avoiding any platform-dependent NaN behavior.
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

inline fn safeInvDir(d: f32) f32 {
    @setFloatMode(.strict);
    if (d == 0.0) return 1.0e30;
    return 1.0 / d;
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
        if (self.data.nodes.len == 0 or !std.math.isFinite(max_dist) or max_dist < 0.0) {
            return arena.allocScratchHandle(values.SCRATCH_ELEM_U64, 0, false);
        }

        const inv_dx = safeInvDir(dir[0]);
        const inv_dy = safeInvDir(dir[1]);
        const inv_dz = safeInvDir(dir[2]);

        var stack: [128]u32 = undefined;
        var sp: usize = 1;
        stack[0] = 0;

        while (sp > 0) {
            sp -= 1;
            const node = self.data.nodes[stack[sp]];
            if (rayAabbSlabSimd(
                origin[0], origin[1], origin[2],
                inv_dx, inv_dy, inv_dz,
                node.min_x, node.min_y, node.min_z,
                node.max_x, node.max_y, node.max_z,
                max_dist,
            ) == null) continue;

            if (node.count > 0) {
                const slice = self.data.leaves[node.first .. node.first + node.count];
                for (slice) |leaf| {
                    if (rayAabbSlabSimd(
                        origin[0], origin[1], origin[2],
                        inv_dx, inv_dy, inv_dz,
                        leaf.min_x, leaf.min_y, leaf.min_z,
                        leaf.max_x, leaf.max_y, leaf.max_z,
                        max_dist,
                    )) |t_enter| {
                        try self.hits_tmp.append(self.allocator, .{ .t_enter = t_enter, .handle = leaf.handle });
                    }
                }
            } else if (sp + 2 <= stack.len) {
                stack[sp] = node.right_child;
                stack[sp + 1] = node.first;
                sp += 2;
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
