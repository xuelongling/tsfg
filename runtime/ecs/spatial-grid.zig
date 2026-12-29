// SPDX-License-Identifier: MIT
//! Wave P4-4 Native `@Vector` SIMD Copy-on-Write Spatial Grids (`SpatialGrid2D` / `SpatialGrid3D`).
//!
//! Features:
//!   - O(N + B) linear counting-sort rebuild (`< 1 ms` target for 100k entities in ReleaseFast).
//!   - Strict IEEE-754 `@Vector(4, f32)` SIMD radius distance checks (`@setFloatMode(.strict)`,
//!     zero FMA, zero unguarded AVX — lowers cleanly to SSE2/NEON/Wasm SIMD128).
//!   - O(1) refcounted CoW snapshot/restore integrated with `SnapshotRing`.
//!   - Deterministic sorted `EntityHandle` (`u64`: `index | (gen << 32)`) returned as
//!     `ReadScratchSpan<u64>` allocated inside caller `ValueArena` (`gcAllocCount == 0`).
const std = @import("std");
const legacy = @import("legacy-world.zig");
const values = @import("../core/values.zig");

const EntityHandle = legacy.EntityHandle;
const ValueArena = values.ValueArena;

pub const DEFAULT_CELL_SIZE: f32 = 4.0;
const MIN_BUCKETS: usize = 64;
const HASH_PRIME_X: u32 = 73856093;
const HASH_PRIME_Y: u32 = 19349663;
const HASH_PRIME_Z: u32 = 83492791;

pub inline fn packEntityHandle(h: EntityHandle) u64 {
    return (@as(u64, h.generation) << 32) | @as(u64, h.index);
}

pub inline fn unpackEntityHandle(packed_h: u64) EntityHandle {
    return .{
        .index = @truncate(packed_h),
        .generation = @truncate(packed_h >> 32),
    };
}

inline fn resolveCellSize(cell_size: f32, fallback: f32) f32 {
    @setFloatMode(.strict);
    if (std.math.isFinite(cell_size) and cell_size > 0.0) {
        const inv = 1.0 / cell_size;
        if (std.math.isFinite(inv) and inv > 0.0) return cell_size;
    }
    return fallback;
}

inline fn cellCoord(v: f32, inv_cell: f32) i32 {
    @setFloatMode(.strict);
    if (!std.math.isFinite(v) or !std.math.isFinite(inv_cell)) return 0;
    const prod = v * inv_cell;
    if (!std.math.isFinite(prod)) return if (v < 0.0) -1_000_000_000 else 1_000_000_000;
    const scaled = @floor(prod);
    if (!std.math.isFinite(scaled)) return 0;
    if (scaled < -1_000_000_000.0) return -1_000_000_000;
    if (scaled > 1_000_000_000.0) return 1_000_000_000;
    return @intFromFloat(scaled);
}

inline fn hash2D(cx: i32, cy: i32, mask: u32) usize {
    const ux: u32 = @bitCast(cx);
    const uy: u32 = @bitCast(cy);
    return @intCast(((ux *% HASH_PRIME_X) ^ (uy *% HASH_PRIME_Y)) & mask);
}

inline fn hash3D(cx: i32, cy: i32, cz: i32, mask: u32) usize {
    const ux: u32 = @bitCast(cx);
    const uy: u32 = @bitCast(cy);
    const uz: u32 = @bitCast(cz);
    return @intCast(((ux *% HASH_PRIME_X) ^ (uy *% HASH_PRIME_Y) ^ (uz *% HASH_PRIME_Z)) & mask);
}

fn nextPow2AtLeast(n: usize, min_v: usize) usize {
    var cap = min_v;
    while (cap < n) {
        if (cap > (std.math.maxInt(usize) >> 1)) return cap;
        cap <<= 1;
    }
    return cap;
}

/// Write sorted, deduplicated `u64` packed handles into `arena` as read-only `ReadScratchSpan<u64>`.
pub fn finishDeterministicScratchSpan(arena: *ValueArena, hits: []u64) values.RuntimeError!u64 {
    if (hits.len > 1) {
        std.mem.sort(u64, hits, {}, std.sort.asc(u64));
    }
    var unique_len: usize = 0;
    for (hits) |val| {
        if (unique_len == 0 or hits[unique_len - 1] != val) {
            hits[unique_len] = val;
            unique_len += 1;
        }
    }
    const handle = try arena.allocScratchHandle(values.SCRATCH_ELEM_U64, @intCast(unique_len), false);
    if (unique_len > 0) {
        const view = arena.resolveScratchFast(handle) orelse return error.SpanExpired;
        const dst_bytes = view.ptr[0 .. unique_len * @sizeOf(u64)];
        @memcpy(dst_bytes, std.mem.sliceAsBytes(hits[0..unique_len]));
    }
    return handle;
}

// ============================================================================
// SpatialGrid2D (Counting-Sort Linear Rebuild + CoW + 4-Lane SIMD Query)
// ============================================================================
pub const Grid2DDataCow = struct {
    allocator: std.mem.Allocator,
    refcount: u32 = 1,
    cell_size: f32 = DEFAULT_CELL_SIZE,
    inv_cell: f32 = 1.0 / DEFAULT_CELL_SIZE,
    bucket_count: usize = 0,
    entity_count: usize = 0,
    version: u64 = 0,
    offsets: []u32 = &.{}, // len == bucket_count + 1
    sorted_x: []align(16) f32 = &.{},
    sorted_y: []align(16) f32 = &.{},
    sorted_h: []u64 = &.{},

    fn create(allocator: std.mem.Allocator, cell_size: f32, count: usize, version: u64) !*Grid2DDataCow {
        @setFloatMode(.strict);
        const eff_cs = resolveCellSize(cell_size, DEFAULT_CELL_SIZE);
        const buckets = if (count == 0) 0 else nextPow2AtLeast(count, MIN_BUCKETS);
        const self = try allocator.create(Grid2DDataCow);
        errdefer allocator.destroy(self);
        const offsets: []u32 = if (buckets > 0) try allocator.alloc(u32, buckets + 1) else &.{};
        errdefer if (offsets.len > 0) allocator.free(offsets);
        const sx: []align(16) f32 = if (count > 0) try allocator.alignedAlloc(f32, .@"16", count) else &.{};
        errdefer if (sx.len > 0) allocator.free(sx);
        const sy: []align(16) f32 = if (count > 0) try allocator.alignedAlloc(f32, .@"16", count) else &.{};
        errdefer if (sy.len > 0) allocator.free(sy);
        const sh: []u64 = if (count > 0) try allocator.alloc(u64, count) else &.{};
        self.* = .{
            .allocator = allocator,
            .refcount = 1,
            .cell_size = eff_cs,
            .inv_cell = 1.0 / eff_cs,
            .bucket_count = buckets,
            .entity_count = count,
            .version = version,
            .offsets = offsets,
            .sorted_x = sx,
            .sorted_y = sy,
            .sorted_h = sh,
        };
        return self;
    }

    pub fn retain(self: *Grid2DDataCow) void {
        self.refcount += 1;
    }

    pub fn release(self: *Grid2DDataCow) void {
        if (self.refcount <= 1) {
            const a = self.allocator;
            if (self.offsets.len > 0) a.free(self.offsets);
            if (self.sorted_x.len > 0) a.free(self.sorted_x);
            if (self.sorted_y.len > 0) a.free(self.sorted_y);
            if (self.sorted_h.len > 0) a.free(self.sorted_h);
            a.destroy(self);
        } else {
            self.refcount -= 1;
        }
    }
};

pub const SpatialGrid2D = struct {
    allocator: std.mem.Allocator,
    data: *Grid2DDataCow,
    cell_size: f32 = DEFAULT_CELL_SIZE,
    next_version: u64 = 1,
    cow_detaches: u64 = 0,
    // Reusable scratch buffers (zero heap churn during steady-state rebuild/query)
    tmp_buckets: std.ArrayList(u32) = .empty,
    query_hits: std.ArrayList(u64) = .empty,
    // Staging arrays for incremental `insert()`/`build()` script API
    stage_x: std.ArrayList(f32) = .empty,
    stage_y: std.ArrayList(f32) = .empty,
    stage_h: std.ArrayList(u64) = .empty,

    pub fn init(allocator: std.mem.Allocator, cell_size: f32) !SpatialGrid2D {
        const eff_cs = resolveCellSize(cell_size, DEFAULT_CELL_SIZE);
        const empty = try Grid2DDataCow.create(allocator, eff_cs, 0, 0);
        return .{
            .allocator = allocator,
            .data = empty,
            .cell_size = eff_cs,
        };
    }

    pub fn deinit(self: *SpatialGrid2D) void {
        self.data.release();
        self.tmp_buckets.deinit(self.allocator);
        self.query_hits.deinit(self.allocator);
        self.stage_x.deinit(self.allocator);
        self.stage_y.deinit(self.allocator);
        self.stage_h.deinit(self.allocator);
    }

    pub fn count(self: *const SpatialGrid2D) usize {
        return self.data.entity_count;
    }

    pub fn captureCow(self: *SpatialGrid2D) *Grid2DDataCow {
        self.data.retain();
        return self.data;
    }

    pub fn restoreCow(self: *SpatialGrid2D, snap: *Grid2DDataCow) void {
        snap.retain();
        self.data.release();
        self.data = snap;
        self.cell_size = snap.cell_size;
    }

    pub fn clearStaging(self: *SpatialGrid2D, cell_size: f32) void {
        self.cell_size = resolveCellSize(cell_size, self.cell_size);
        self.stage_x.clearRetainingCapacity();
        self.stage_y.clearRetainingCapacity();
        self.stage_h.clearRetainingCapacity();
    }

    pub fn insertStaging(self: *SpatialGrid2D, packed_handle: u64, x: f32, y: f32) !void {
        try self.stage_x.ensureUnusedCapacity(self.allocator, 1);
        try self.stage_y.ensureUnusedCapacity(self.allocator, 1);
        try self.stage_h.ensureUnusedCapacity(self.allocator, 1);
        self.stage_x.appendAssumeCapacity(x);
        self.stage_y.appendAssumeCapacity(y);
        self.stage_h.appendAssumeCapacity(packed_handle);
    }

    pub fn buildFromStaging(self: *SpatialGrid2D) !usize {
        try self.rebuild(self.cell_size, self.stage_x.items, self.stage_y.items, self.stage_h.items);
        return self.data.entity_count;
    }

    /// O(N + B) counting-sort linear rebuild. Detaches automatically if a CoW snapshot retains `self.data`.
    pub fn rebuild(
        self: *SpatialGrid2D,
        cell_size: f32,
        xs: []const f32,
        ys: []const f32,
        handles: []const u64,
    ) !void {
        @setFloatMode(.strict);
        const n = @min(xs.len, @min(ys.len, handles.len));
        const eff_cs = resolveCellSize(cell_size, self.cell_size);
        const ver = self.next_version;

        if (n == 0) {
            if (self.data.refcount > 1) {
                const next = try Grid2DDataCow.create(self.allocator, eff_cs, 0, ver);
                self.cow_detaches += 1;
                self.data.release();
                self.data = next;
            } else {
                self.data.cell_size = eff_cs;
                self.data.inv_cell = 1.0 / eff_cs;
                self.data.entity_count = 0;
                self.data.version = ver;
            }
            self.cell_size = eff_cs;
            self.next_version +%= 1;
            return;
        }

        const buckets = nextPow2AtLeast(n, MIN_BUCKETS);
        const mask: u32 = @intCast(buckets - 1);
        // Allocate scratch & fresh CoW buffer completely BEFORE mutating/releasing `self.data` so OOM leaves old data intact.
        try self.tmp_buckets.resize(self.allocator, n);
        const need_fresh = self.data.refcount > 1 or self.data.bucket_count != buckets or self.data.sorted_x.len < n;
        var fresh_opt: ?*Grid2DDataCow = null;
        if (need_fresh) {
            fresh_opt = try Grid2DDataCow.create(self.allocator, eff_cs, n, ver);
        }
        const dst: *Grid2DDataCow = fresh_opt orelse self.data;
        if (fresh_opt == null) {
            dst.cell_size = eff_cs;
            dst.inv_cell = 1.0 / eff_cs;
            dst.entity_count = n;
            dst.version = ver;
        }

        const inv_cell = dst.inv_cell;
        const tb = self.tmp_buckets.items[0..n];
        const offsets = dst.offsets;
        @memset(offsets[0 .. buckets + 1], 0);

        // Pass 1: hash & histogram counts into offsets[0..buckets].
        for (0..n) |i| {
            const b = hash2D(cellCoord(xs[i], inv_cell), cellCoord(ys[i], inv_cell), mask);
            tb[i] = @intCast(b);
            offsets[b] += 1;
        }
        // Pass 2: inclusive prefix sum -> bucket end indices (eliminates tmp_cursors buffer).
        var running: u32 = 0;
        for (0..buckets) |b| {
            running += offsets[b];
            offsets[b] = running;
        }
        offsets[buckets] = running;

        // Pass 3: stable reverse scatter leaves offsets[b] == exact start of bucket b.
        const dsx = dst.sorted_x;
        const dsy = dst.sorted_y;
        const dsh = dst.sorted_h;
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            const b = tb[i];
            const dst_i = offsets[b] - 1;
            offsets[b] = dst_i;
            dsx[dst_i] = xs[i];
            dsy[dst_i] = ys[i];
            dsh[dst_i] = handles[i];
        }
        if (fresh_opt) |fresh| {
            if (self.data.refcount > 1) self.cow_detaches += 1;
            self.data.release();
            self.data = fresh;
        }
        self.cell_size = eff_cs;
        self.next_version +%= 1;
    }

    fn scanRangeSimd(self: *SpatialGrid2D, start: usize, end: usize, cx: f32, cy: f32, r2: f32) !void {
        @setFloatMode(.strict);
        const Vec4 = @Vector(4, f32);
        const qx: Vec4 = @splat(cx);
        const qy: Vec4 = @splat(cy);
        const r2v: Vec4 = @splat(r2);
        const sx = self.data.sorted_x;
        const sy = self.data.sorted_y;
        const sh = self.data.sorted_h;

        var i = start;
        while (i + 4 <= end) : (i += 4) {
            const dx = @as(Vec4, sx[i..][0..4].*) - qx;
            const dy = @as(Vec4, sy[i..][0..4].*) - qy;
            const d2 = (dx * dx) + (dy * dy);
            const mask: @Vector(4, bool) = d2 <= r2v;
            if (@reduce(.Or, mask)) {
                const bits: u4 = @bitCast(mask);
                inline for (0..4) |lane| {
                    if ((bits & (@as(u4, 1) << lane)) != 0) {
                        try self.query_hits.append(self.allocator, sh[i + lane]);
                    }
                }
            }
        }
        while (i < end) : (i += 1) {
            const dx = sx[i] - cx;
            const dy = sy[i] - cy;
            const d2 = (dx * dx) + (dy * dy);
            if (d2 <= r2) {
                try self.query_hits.append(self.allocator, sh[i]);
            }
        }
    }

    /// Deterministic `@Vector(4, f32)` radius query returning sorted, deduplicated `ReadScratchSpan<u64>`.
    pub fn queryRadius(
        self: *SpatialGrid2D,
        cx: f32,
        cy: f32,
        radius: f32,
        arena: *ValueArena,
    ) !u64 {
        @setFloatMode(.strict);
        self.query_hits.clearRetainingCapacity();
        if (self.data.entity_count == 0 or !std.math.isFinite(cx) or !std.math.isFinite(cy) or
            !std.math.isFinite(radius) or radius < 0.0)
        {
            return arena.allocScratchHandle(values.SCRATCH_ELEM_U64, 0, false);
        }
        const r2 = radius * radius;
        const inv_cell = self.data.inv_cell;
        const min_cx = cellCoord(cx - radius, inv_cell);
        const max_cx = cellCoord(cx + radius, inv_cell);
        const min_cy = cellCoord(cy - radius, inv_cell);
        const max_cy = cellCoord(cy + radius, inv_cell);
        const span_x: u64 = @intCast(@as(i64, max_cx) - @as(i64, min_cx) + 1);
        const span_y: u64 = @intCast(@as(i64, max_cy) - @as(i64, min_cy) + 1);

        if (span_x *| span_y >= self.data.bucket_count) {
            try self.scanRangeSimd(0, self.data.entity_count, cx, cy, r2);
        } else {
            const mask: u32 = @intCast(self.data.bucket_count - 1);
            var gy: i32 = min_cy;
            while (gy <= max_cy) : (gy += 1) {
                var gx: i32 = min_cx;
                while (gx <= max_cx) : (gx += 1) {
                    const b = hash2D(gx, gy, mask);
                    const s = self.data.offsets[b];
                    const e = self.data.offsets[b + 1];
                    if (s < e) try self.scanRangeSimd(s, e, cx, cy, r2);
                }
            }
        }
        return finishDeterministicScratchSpan(arena, self.query_hits.items);
    }
};

// ============================================================================
// SpatialGrid3D (Counting-Sort Linear Rebuild + CoW + 4-Lane SIMD Query)
// ============================================================================
pub const Grid3DDataCow = struct {
    allocator: std.mem.Allocator,
    refcount: u32 = 1,
    cell_size: f32 = DEFAULT_CELL_SIZE,
    inv_cell: f32 = 1.0 / DEFAULT_CELL_SIZE,
    bucket_count: usize = 0,
    entity_count: usize = 0,
    version: u64 = 0,
    offsets: []u32 = &.{},
    sorted_x: []align(16) f32 = &.{},
    sorted_y: []align(16) f32 = &.{},
    sorted_z: []align(16) f32 = &.{},
    sorted_h: []u64 = &.{},

    fn create(allocator: std.mem.Allocator, cell_size: f32, count: usize, version: u64) !*Grid3DDataCow {
        @setFloatMode(.strict);
        const eff_cs = resolveCellSize(cell_size, DEFAULT_CELL_SIZE);
        const buckets = if (count == 0) 0 else nextPow2AtLeast(count, MIN_BUCKETS);
        const self = try allocator.create(Grid3DDataCow);
        errdefer allocator.destroy(self);
        const offsets: []u32 = if (buckets > 0) try allocator.alloc(u32, buckets + 1) else &.{};
        errdefer if (offsets.len > 0) allocator.free(offsets);
        const sx: []align(16) f32 = if (count > 0) try allocator.alignedAlloc(f32, .@"16", count) else &.{};
        errdefer if (sx.len > 0) allocator.free(sx);
        const sy: []align(16) f32 = if (count > 0) try allocator.alignedAlloc(f32, .@"16", count) else &.{};
        errdefer if (sy.len > 0) allocator.free(sy);
        const sz: []align(16) f32 = if (count > 0) try allocator.alignedAlloc(f32, .@"16", count) else &.{};
        errdefer if (sz.len > 0) allocator.free(sz);
        const sh: []u64 = if (count > 0) try allocator.alloc(u64, count) else &.{};
        self.* = .{
            .allocator = allocator,
            .refcount = 1,
            .cell_size = eff_cs,
            .inv_cell = 1.0 / eff_cs,
            .bucket_count = buckets,
            .entity_count = count,
            .version = version,
            .offsets = offsets,
            .sorted_x = sx,
            .sorted_y = sy,
            .sorted_z = sz,
            .sorted_h = sh,
        };
        return self;
    }

    pub fn retain(self: *Grid3DDataCow) void {
        self.refcount += 1;
    }

    pub fn release(self: *Grid3DDataCow) void {
        if (self.refcount <= 1) {
            const a = self.allocator;
            if (self.offsets.len > 0) a.free(self.offsets);
            if (self.sorted_x.len > 0) a.free(self.sorted_x);
            if (self.sorted_y.len > 0) a.free(self.sorted_y);
            if (self.sorted_z.len > 0) a.free(self.sorted_z);
            if (self.sorted_h.len > 0) a.free(self.sorted_h);
            a.destroy(self);
        } else {
            self.refcount -= 1;
        }
    }
};

pub const SpatialGrid3D = struct {
    allocator: std.mem.Allocator,
    data: *Grid3DDataCow,
    cell_size: f32 = DEFAULT_CELL_SIZE,
    next_version: u64 = 1,
    cow_detaches: u64 = 0,
    tmp_buckets: std.ArrayList(u32) = .empty,
    query_hits: std.ArrayList(u64) = .empty,
    stage_x: std.ArrayList(f32) = .empty,
    stage_y: std.ArrayList(f32) = .empty,
    stage_z: std.ArrayList(f32) = .empty,
    stage_h: std.ArrayList(u64) = .empty,

    pub fn init(allocator: std.mem.Allocator, cell_size: f32) !SpatialGrid3D {
        const eff_cs = resolveCellSize(cell_size, DEFAULT_CELL_SIZE);
        const empty = try Grid3DDataCow.create(allocator, eff_cs, 0, 0);
        return .{
            .allocator = allocator,
            .data = empty,
            .cell_size = eff_cs,
        };
    }

    pub fn deinit(self: *SpatialGrid3D) void {
        self.data.release();
        self.tmp_buckets.deinit(self.allocator);
        self.query_hits.deinit(self.allocator);
        self.stage_x.deinit(self.allocator);
        self.stage_y.deinit(self.allocator);
        self.stage_z.deinit(self.allocator);
        self.stage_h.deinit(self.allocator);
    }

    pub fn count(self: *const SpatialGrid3D) usize {
        return self.data.entity_count;
    }

    pub fn captureCow(self: *SpatialGrid3D) *Grid3DDataCow {
        self.data.retain();
        return self.data;
    }

    pub fn restoreCow(self: *SpatialGrid3D, snap: *Grid3DDataCow) void {
        snap.retain();
        self.data.release();
        self.data = snap;
        self.cell_size = snap.cell_size;
    }

    pub fn clearStaging(self: *SpatialGrid3D, cell_size: f32) void {
        self.cell_size = resolveCellSize(cell_size, self.cell_size);
        self.stage_x.clearRetainingCapacity();
        self.stage_y.clearRetainingCapacity();
        self.stage_z.clearRetainingCapacity();
        self.stage_h.clearRetainingCapacity();
    }

    pub fn insertStaging(self: *SpatialGrid3D, packed_handle: u64, x: f32, y: f32, z: f32) !void {
        try self.stage_x.ensureUnusedCapacity(self.allocator, 1);
        try self.stage_y.ensureUnusedCapacity(self.allocator, 1);
        try self.stage_z.ensureUnusedCapacity(self.allocator, 1);
        try self.stage_h.ensureUnusedCapacity(self.allocator, 1);
        self.stage_x.appendAssumeCapacity(x);
        self.stage_y.appendAssumeCapacity(y);
        self.stage_z.appendAssumeCapacity(z);
        self.stage_h.appendAssumeCapacity(packed_handle);
    }

    pub fn buildFromStaging(self: *SpatialGrid3D) !usize {
        try self.rebuild(self.cell_size, self.stage_x.items, self.stage_y.items, self.stage_z.items, self.stage_h.items);
        return self.data.entity_count;
    }

    pub fn rebuild(
        self: *SpatialGrid3D,
        cell_size: f32,
        xs: []const f32,
        ys: []const f32,
        zs: []const f32,
        handles: []const u64,
    ) !void {
        @setFloatMode(.strict);
        const n = @min(xs.len, @min(ys.len, @min(zs.len, handles.len)));
        const eff_cs = resolveCellSize(cell_size, self.cell_size);
        const ver = self.next_version;

        if (n == 0) {
            if (self.data.refcount > 1) {
                const next = try Grid3DDataCow.create(self.allocator, eff_cs, 0, ver);
                self.cow_detaches += 1;
                self.data.release();
                self.data = next;
            } else {
                self.data.cell_size = eff_cs;
                self.data.inv_cell = 1.0 / eff_cs;
                self.data.entity_count = 0;
                self.data.version = ver;
            }
            self.cell_size = eff_cs;
            self.next_version +%= 1;
            return;
        }

        const buckets = nextPow2AtLeast(n, MIN_BUCKETS);
        const mask: u32 = @intCast(buckets - 1);
        try self.tmp_buckets.resize(self.allocator, n);
        const need_fresh = self.data.refcount > 1 or self.data.bucket_count != buckets or self.data.sorted_x.len < n;
        var fresh_opt: ?*Grid3DDataCow = null;
        if (need_fresh) {
            fresh_opt = try Grid3DDataCow.create(self.allocator, eff_cs, n, ver);
        }
        const dst: *Grid3DDataCow = fresh_opt orelse self.data;
        if (fresh_opt == null) {
            dst.cell_size = eff_cs;
            dst.inv_cell = 1.0 / eff_cs;
            dst.entity_count = n;
            dst.version = ver;
        }

        const inv_cell = dst.inv_cell;
        const tb = self.tmp_buckets.items[0..n];
        const offsets = dst.offsets;
        @memset(offsets[0 .. buckets + 1], 0);

        for (0..n) |i| {
            const b = hash3D(cellCoord(xs[i], inv_cell), cellCoord(ys[i], inv_cell), cellCoord(zs[i], inv_cell), mask);
            tb[i] = @intCast(b);
            offsets[b] += 1;
        }
        var running: u32 = 0;
        for (0..buckets) |b| {
            running += offsets[b];
            offsets[b] = running;
        }
        offsets[buckets] = running;

        const dsx = dst.sorted_x;
        const dsy = dst.sorted_y;
        const dsz = dst.sorted_z;
        const dsh = dst.sorted_h;
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            const b = tb[i];
            const dst_i = offsets[b] - 1;
            offsets[b] = dst_i;
            dsx[dst_i] = xs[i];
            dsy[dst_i] = ys[i];
            dsz[dst_i] = zs[i];
            dsh[dst_i] = handles[i];
        }
        if (fresh_opt) |fresh| {
            if (self.data.refcount > 1) self.cow_detaches += 1;
            self.data.release();
            self.data = fresh;
        }
        self.cell_size = eff_cs;
        self.next_version +%= 1;
    }

    fn scanRangeSimd(self: *SpatialGrid3D, start: usize, end: usize, cx: f32, cy: f32, cz: f32, r2: f32) !void {
        @setFloatMode(.strict);
        const Vec4 = @Vector(4, f32);
        const qx: Vec4 = @splat(cx);
        const qy: Vec4 = @splat(cy);
        const qz: Vec4 = @splat(cz);
        const r2v: Vec4 = @splat(r2);
        const sx = self.data.sorted_x;
        const sy = self.data.sorted_y;
        const sz = self.data.sorted_z;
        const sh = self.data.sorted_h;

        var i = start;
        while (i + 4 <= end) : (i += 4) {
            const dx = @as(Vec4, sx[i..][0..4].*) - qx;
            const dy = @as(Vec4, sy[i..][0..4].*) - qy;
            const dz = @as(Vec4, sz[i..][0..4].*) - qz;
            const d2 = ((dx * dx) + (dy * dy)) + (dz * dz);
            const mask: @Vector(4, bool) = d2 <= r2v;
            if (@reduce(.Or, mask)) {
                const bits: u4 = @bitCast(mask);
                inline for (0..4) |lane| {
                    if ((bits & (@as(u4, 1) << lane)) != 0) {
                        try self.query_hits.append(self.allocator, sh[i + lane]);
                    }
                }
            }
        }
        while (i < end) : (i += 1) {
            const dx = sx[i] - cx;
            const dy = sy[i] - cy;
            const dz = sz[i] - cz;
            const d2 = ((dx * dx) + (dy * dy)) + (dz * dz);
            if (d2 <= r2) {
                try self.query_hits.append(self.allocator, sh[i]);
            }
        }
    }

    pub fn queryRadius(
        self: *SpatialGrid3D,
        cx: f32,
        cy: f32,
        cz: f32,
        radius: f32,
        arena: *ValueArena,
    ) !u64 {
        @setFloatMode(.strict);
        self.query_hits.clearRetainingCapacity();
        if (self.data.entity_count == 0 or !std.math.isFinite(cx) or !std.math.isFinite(cy) or
            !std.math.isFinite(cz) or !std.math.isFinite(radius) or radius < 0.0)
        {
            return arena.allocScratchHandle(values.SCRATCH_ELEM_U64, 0, false);
        }
        const r2 = radius * radius;
        const inv_cell = self.data.inv_cell;
        const min_cx = cellCoord(cx - radius, inv_cell);
        const max_cx = cellCoord(cx + radius, inv_cell);
        const min_cy = cellCoord(cy - radius, inv_cell);
        const max_cy = cellCoord(cy + radius, inv_cell);
        const min_cz = cellCoord(cz - radius, inv_cell);
        const max_cz = cellCoord(cz + radius, inv_cell);
        const span_x: u64 = @intCast(@as(i64, max_cx) - @as(i64, min_cx) + 1);
        const span_y: u64 = @intCast(@as(i64, max_cy) - @as(i64, min_cy) + 1);
        const span_z: u64 = @intCast(@as(i64, max_cz) - @as(i64, min_cz) + 1);

        if ((span_x *| span_y) *| span_z >= self.data.bucket_count) {
            try self.scanRangeSimd(0, self.data.entity_count, cx, cy, cz, r2);
        } else {
            const mask: u32 = @intCast(self.data.bucket_count - 1);
            var gz: i32 = min_cz;
            while (gz <= max_cz) : (gz += 1) {
                var gy: i32 = min_cy;
                while (gy <= max_cy) : (gy += 1) {
                    var gx: i32 = min_cx;
                    while (gx <= max_cx) : (gx += 1) {
                        const b = hash3D(gx, gy, gz, mask);
                        const s = self.data.offsets[b];
                        const e = self.data.offsets[b + 1];
                        if (s < e) try self.scanRangeSimd(s, e, cx, cy, cz, r2);
                    }
                }
            }
        }
        return finishDeterministicScratchSpan(arena, self.query_hits.items);
    }
};

// ============================================================================
// Unit Tests: 100k Counting-Sort Rebuild, SIMD Accuracy, CoW Rollback, 0 GC
// ============================================================================
test "Wave P4-4 SpatialGrid2D/3D: deterministic sorted queryRadius, CoW rollback, zero duplicates" {
    const allocator = std.testing.allocator;
    var arena = try ValueArena.init(allocator, 65536);
    defer arena.deinit();

    var g2 = try SpatialGrid2D.init(allocator, 2.0);
    defer g2.deinit();
    const xs = [_]f32{ 0.0, 1.0, 3.0, -0.5, 10.0, 0.25 };
    const ys = [_]f32{ 0.0, 0.0, 0.0, 0.5, 10.0, -0.25 };
    const hs = [_]u64{
        packEntityHandle(.{ .index = 4, .generation = 1 }),
        packEntityHandle(.{ .index = 1, .generation = 2 }),
        packEntityHandle(.{ .index = 9, .generation = 1 }),
        packEntityHandle(.{ .index = 2, .generation = 1 }),
        packEntityHandle(.{ .index = 7, .generation = 3 }),
        packEntityHandle(.{ .index = 0, .generation = 1 }),
    };
    try g2.rebuild(2.0, &xs, &ys, &hs);

    const snap = g2.captureCow();
    defer snap.release();

    const sh = try g2.queryRadius(0.0, 0.0, 1.1, &arena);
    const len = try arena.scratchHandleLen(sh);
    try std.testing.expectEqual(@as(u32, 4), len);
    // Strict ascending packed EntityHandle order: (gen << 32) | index.
    // (0,1)=0x1_0000_0000, (2,1)=0x1_0000_0002, (4,1)=0x1_0000_0004, (1,2)=0x2_0000_0001.
    try std.testing.expectEqual(hs[5], (try arena.scratchHandleGet(sh, 0)).payload);
    try std.testing.expectEqual(hs[3], (try arena.scratchHandleGet(sh, 1)).payload);
    try std.testing.expectEqual(hs[0], (try arena.scratchHandleGet(sh, 2)).payload);
    try std.testing.expectEqual(hs[1], (try arena.scratchHandleGet(sh, 3)).payload);

    // Mutate grid after snapshot -> CoW detaches without corrupting snapshot!
    const xs2 = [_]f32{50.0};
    const ys2 = [_]f32{50.0};
    const hs2 = [_]u64{packEntityHandle(.{ .index = 99, .generation = 5 })};
    try g2.rebuild(2.0, &xs2, &ys2, &hs2);
    try std.testing.expectEqual(@as(u64, 1), g2.cow_detaches);
    try std.testing.expectEqual(@as(usize, 1), g2.count());

    // Restore snapshot -> deterministic rollback!
    g2.restoreCow(snap);
    try std.testing.expectEqual(@as(usize, 6), g2.count());
    const sh2 = try g2.queryRadius(0.0, 0.0, 1.1, &arena);
    try std.testing.expectEqual(@as(u32, 4), try arena.scratchHandleLen(sh2));

    // SpatialGrid3D check
    var g3 = try SpatialGrid3D.init(allocator, 2.0);
    defer g3.deinit();
    const zs = [_]f32{ 0.0, 0.0, 0.0, 0.5, 10.0, -0.25 };
    try g3.rebuild(2.0, &xs, &ys, &zs, &hs);
    const sh3 = try g3.queryRadius(0.0, 0.0, 0.0, 1.1, &arena);
    try std.testing.expectEqual(@as(u32, 4), try arena.scratchHandleLen(sh3));
}

test "Wave P4-4 SpatialGrid2D 100k counting-sort linear rebuild completes cleanly" {
    const allocator = std.testing.allocator;
    const n: usize = 100_000;
    const xs = try allocator.alloc(f32, n);
    defer allocator.free(xs);
    const ys = try allocator.alloc(f32, n);
    defer allocator.free(ys);
    const hs = try allocator.alloc(u64, n);
    defer allocator.free(hs);

    var seed: u64 = 0x1234_5678_9ABC_DEF0;
    for (0..n) |i| {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        const rx: f32 = @floatFromInt((seed >> 32) & 0xFFFF);
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        const ry: f32 = @floatFromInt((seed >> 32) & 0xFFFF);
        xs[i] = rx * 0.01;
        ys[i] = ry * 0.01;
        hs[i] = packEntityHandle(.{ .index = @intCast(i), .generation = 1 });
    }

    var g = try SpatialGrid2D.init(allocator, 8.0);
    defer g.deinit();
    try g.rebuild(8.0, xs, ys, hs);
    try std.testing.expectEqual(n, g.count());

    var arena = try ValueArena.init(allocator, 65536);
    defer arena.deinit();
    const sh = try g.queryRadius(300.0, 300.0, 12.0, &arena);
    const hit_count = try arena.scratchHandleLen(sh);
    try std.testing.expect(hit_count > 0);
}

test "RF-P4 SpatialGrid: subnormal cell_size, NaN/Inf coords, atomic insertStaging and rebuild OOM safety" {
    const alloc = std.testing.allocator;
    var arena = try ValueArena.init(alloc, 65536);
    defer arena.deinit();

    // Subnormal cell_size where 1.0 / cell_size overflows to +Inf falls back cleanly!
    const subnormal: f32 = @bitCast(@as(u32, 1));
    var g = try SpatialGrid2D.init(alloc, subnormal);
    defer g.deinit();
    try std.testing.expect(std.math.isFinite(g.cell_size));
    try std.testing.expect(std.math.isFinite(g.data.inv_cell));

    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const xs = [_]f32{ 0.0, nan, inf, -inf, 1e38 };
    const ys = [_]f32{ 0.0, 0.0, 0.0, 0.0, -1e38 };
    const hs = [_]u64{ 1, 2, 3, 4, 5 };
    try g.rebuild(subnormal, &xs, &ys, &hs);
    try std.testing.expectEqual(@as(usize, 5), g.count());
    const q_nan = try g.queryRadius(nan, 0.0, 1.0, &arena);
    try std.testing.expectEqual(@as(u32, 0), try arena.scratchHandleLen(q_nan));

    // OOM inside rebuild leaves existing self.data completely intact!
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = std.math.maxInt(usize) });
    var goom = try SpatialGrid2D.init(failing.allocator(), 2.0);
    defer goom.deinit();
    const ox = [_]f32{ 1.0, 2.0 };
    const oy = [_]f32{ 1.0, 2.0 };
    const oh = [_]u64{ 10, 20 };
    try goom.rebuild(2.0, &ox, &oy, &oh);
    try std.testing.expectEqual(@as(usize, 2), goom.count());
    failing.fail_index = failing.alloc_index; // Fail next allocation!
    const bx = try alloc.alloc(f32, 128);
    defer alloc.free(bx);
    const by = try alloc.alloc(f32, 128);
    defer alloc.free(by);
    const bh = try alloc.alloc(u64, 128);
    defer alloc.free(bh);
    @memset(bx, 0.0);
    @memset(by, 0.0);
    for (bh, 0..) |*h, i| h.* = i + 1;
    try std.testing.expectError(error.OutOfMemory, goom.rebuild(2.0, bx, by, bh));
    try std.testing.expectEqual(@as(usize, 2), goom.count());

    // Atomic insertStaging OOM keeps stage_x/y/h lengths equal!
    failing.fail_index = std.math.maxInt(usize);
    try goom.insertStaging(99, 0.0, 0.0);
    failing.fail_index = failing.alloc_index + 1; // Let stage_x grow, fail stage_y or stage_h
    _ = goom.insertStaging(100, 1.0, 1.0) catch {};
    try std.testing.expectEqual(goom.stage_x.items.len, goom.stage_y.items.len);
    try std.testing.expectEqual(goom.stage_x.items.len, goom.stage_h.items.len);
}
