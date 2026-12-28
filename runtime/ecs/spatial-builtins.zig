// SPDX-License-Identifier: MIT
//! Wave P4-4 Cold Builtin Host Dispatch for `SpatialGrid2D`, `SpatialGrid3D`, `StaticBVH`,
//! and Script-Level `Accumulate<C>` Channels (`runtime/ecs/spatial-builtins.zig`).
//!
//! Invoked strictly from cold `call_host` / `tsfg_rt_call_host_fn` paths across VM, Stencil,
//! and AOT so `DISPATCH_TABLE*.run` size stays frozen, `0` new bytecode opcodes (`0..195`) are
//! added, and `VM === Stencil === AOT` execute the exact same native Zig SIMD implementation.
const std = @import("std");
const core_rt = @import("../tsfg-core-runtime.zig");
const values = @import("../core/values.zig");
const spatial_grid = @import("spatial-grid.zig");
const static_bvh = @import("static-bvh.zig");
const acc_chan = @import("accumulate-channel.zig");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");
const world_cow = @import("world-snapshot-cow.zig");

const TsfgVal = values.TsfgVal;
const R06Runtime = core_rt.R06Runtime;
const SpatialGrid2D = spatial_grid.SpatialGrid2D;
const SpatialGrid3D = spatial_grid.SpatialGrid3D;
const StaticBVH = static_bvh.StaticBVH;

pub const BuiltinPrefix: []const u8 = "__tsfg_p4_";

const SpatialSnapshot = struct {
    tick: u64,
    g2: *spatial_grid.Grid2DDataCow,
    g3: *spatial_grid.Grid3DDataCow,
    bvh: *static_bvh.BvhDataCow,

    fn deinit(self: *SpatialSnapshot) void {
        self.g2.release();
        self.g3.release();
        self.bvh.release();
    }
};

/// Lazily-created per-`R06Runtime` store backing built-in `SpatialGrid2D/3D`, `StaticBVH`,
/// and a deterministic scalar accumulator table for script-level `Accumulate<C>` execution.
pub const EcsP4BuiltinState = struct {
    allocator: std.mem.Allocator,
    grid2d: SpatialGrid2D,
    grid3d: SpatialGrid3D,
    bvh: StaticBVH,
    snapshots: std.ArrayList(SpatialSnapshot) = .empty,
    acc_deltas: std.ArrayList(ScriptAccDelta) = .empty,
    acc_values: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    acc_value_kinds: std.AutoHashMapUnmanaged(u64, u8) = .empty,

    const ScriptAccDelta = struct {
        system_idx: u32,
        chunk_order: u64,
        local_seq: u32,
        entity_id: u64,
        field_key: u64,
        op: acc_chan.AccumulateOp,
        kind: u8, // 0=f32, 1=f64, 2=i32, 3=u32, 4=i64, 5=u64
        bits: u64,

        fn lessThan(_: void, a: ScriptAccDelta, b: ScriptAccDelta) bool {
            if (a.system_idx != b.system_idx) return a.system_idx < b.system_idx;
            if (a.chunk_order != b.chunk_order) return a.chunk_order < b.chunk_order;
            if (a.local_seq != b.local_seq) return a.local_seq < b.local_seq;
            return a.entity_id < b.entity_id;
        }
    };

    pub fn create(allocator: std.mem.Allocator) !*EcsP4BuiltinState {
        const self = try allocator.create(EcsP4BuiltinState);
        errdefer allocator.destroy(self);
        var g2 = try SpatialGrid2D.init(allocator, spatial_grid.DEFAULT_CELL_SIZE);
        errdefer g2.deinit();
        var g3 = try SpatialGrid3D.init(allocator, spatial_grid.DEFAULT_CELL_SIZE);
        errdefer g3.deinit();
        var bvh = try StaticBVH.init(allocator);
        errdefer bvh.deinit();
        self.* = .{
            .allocator = allocator,
            .grid2d = g2,
            .grid3d = g3,
            .bvh = bvh,
        };
        return self;
    }

    pub fn destroy(self: *EcsP4BuiltinState) void {
        for (self.snapshots.items) |*s| s.deinit();
        self.snapshots.deinit(self.allocator);
        self.acc_deltas.deinit(self.allocator);
        self.acc_values.deinit(self.allocator);
        self.acc_value_kinds.deinit(self.allocator);
        self.bvh.deinit();
        self.grid3d.deinit();
        self.grid2d.deinit();
        self.allocator.destroy(self);
    }

    pub fn captureSnapshot(self: *EcsP4BuiltinState, tick: u64) !void {
        for (self.snapshots.items) |*s| {
            if (s.tick == tick) {
                s.deinit();
                s.* = .{
                    .tick = tick,
                    .g2 = self.grid2d.captureCow(),
                    .g3 = self.grid3d.captureCow(),
                    .bvh = self.bvh.captureCow(),
                };
                return;
            }
        }
        try self.snapshots.append(self.allocator, .{
            .tick = tick,
            .g2 = self.grid2d.captureCow(),
            .g3 = self.grid3d.captureCow(),
            .bvh = self.bvh.captureCow(),
        });
    }

    /// Bind this store to `world.spatial_cow_hook` so `SnapshotRing.snapshot()` / `restore()`
    /// automatically snapshot and roll back `SpatialGrid2D`, `SpatialGrid3D`, and `StaticBVH`.
    pub fn bindWorldCowHook(self: *EcsP4BuiltinState, world: *storage.DynamicEcsWorld) void {
        world.spatial_cow_hook = .{
            .ctx = self,
            .capture_fn = &cowCaptureCallback,
            .restore_fn = &cowRestoreCallback,
            .release_fn = &cowReleaseCallback,
        };
    }

    fn cowCaptureCallback(ctx: *anyopaque) legacy.EcsError!?*anyopaque {
        const self: *EcsP4BuiltinState = @ptrCast(@alignCast(ctx));
        const snap = self.allocator.create(SpatialSnapshot) catch return error.OutOfMemory;
        snap.* = .{
            .tick = 0,
            .g2 = self.grid2d.captureCow(),
            .g3 = self.grid3d.captureCow(),
            .bvh = self.bvh.captureCow(),
        };
        return snap;
    }

    fn cowRestoreCallback(ctx: *anyopaque, raw_snap: *anyopaque) void {
        const self: *EcsP4BuiltinState = @ptrCast(@alignCast(ctx));
        const snap: *SpatialSnapshot = @ptrCast(@alignCast(raw_snap));
        self.grid2d.restoreCow(snap.g2);
        self.grid3d.restoreCow(snap.g3);
        self.bvh.restoreCow(snap.bvh);
    }

    fn cowReleaseCallback(ctx: *anyopaque, raw_snap: *anyopaque) void {
        const self: *EcsP4BuiltinState = @ptrCast(@alignCast(ctx));
        const snap: *SpatialSnapshot = @ptrCast(@alignCast(raw_snap));
        snap.deinit();
        self.allocator.destroy(snap);
    }

    pub fn restoreSnapshot(self: *EcsP4BuiltinState, tick: u64) bool {
        for (self.snapshots.items) |s| {
            if (s.tick == tick) {
                self.grid2d.restoreCow(s.g2);
                self.grid3d.restoreCow(s.g3);
                self.bvh.restoreCow(s.bvh);
                return true;
            }
        }
        return false;
    }

    pub fn flushAccumulate(self: *EcsP4BuiltinState) u32 {
        @setFloatMode(.strict);
        if (self.acc_deltas.items.len == 0) return 0;
        if (self.acc_deltas.items.len > 1) {
            std.mem.sort(ScriptAccDelta, self.acc_deltas.items, {}, ScriptAccDelta.lessThan);
        }
        var applied: u32 = 0;
        for (self.acc_deltas.items) |d| {
            const cur = self.acc_values.get(d.field_key) orelse 0;
            const next_bits: u64 = switch (d.kind) {
                0 => blk: {
                    const cf: f32 = @bitCast(@as(u32, @truncate(cur)));
                    const df: f32 = @bitCast(@as(u32, @truncate(d.bits)));
                    const rf: f32 = switch (d.op) {
                        .add => cf + df,
                        .sub => cf - df,
                        .mul => cf * df,
                        .min => if (df < cf) df else cf,
                        .max => if (df > cf) df else cf,
                        else => cf,
                    };
                    const out_f = if (std.math.isNan(rf)) @as(f32, @bitCast(values.CANON_NAN_F32_BITS)) else rf;
                    break :blk @as(u32, @bitCast(out_f));
                },
                1 => blk: {
                    const cf: f64 = @bitCast(cur);
                    const df: f64 = @bitCast(d.bits);
                    const rf: f64 = switch (d.op) {
                        .add => cf + df,
                        .sub => cf - df,
                        .mul => cf * df,
                        .min => if (df < cf) df else cf,
                        .max => if (df > cf) df else cf,
                        else => cf,
                    };
                    const out_f = if (std.math.isNan(rf)) @as(f64, @bitCast(values.CANON_NAN_F64_BITS)) else rf;
                    break :blk @bitCast(out_f);
                },
                2 => blk: {
                    const ci: i32 = @bitCast(@as(u32, @truncate(cur)));
                    const di: i32 = @bitCast(@as(u32, @truncate(d.bits)));
                    const ri: i32 = switch (d.op) {
                        .add => ci +% di,
                        .sub => ci -% di,
                        .mul => ci *% di,
                        .min => if (di < ci) di else ci,
                        .max => if (di > ci) di else ci,
                        .and_op => ci & di,
                        .or_op => ci | di,
                        .xor_op => ci ^ di,
                    };
                    break :blk @as(u32, @bitCast(ri));
                },
                else => blk: {
                    const cu: u64 = cur;
                    const du: u64 = d.bits;
                    break :blk switch (d.op) {
                        .add => cu +% du,
                        .sub => cu -% du,
                        .mul => cu *% du,
                        .min => if (du < cu) du else cu,
                        .max => if (du > cu) du else cu,
                        .and_op => cu & du,
                        .or_op => cu | du,
                        .xor_op => cu ^ du,
                    };
                },
            };
            self.acc_values.put(self.allocator, d.field_key, next_bits) catch {};
            self.acc_value_kinds.put(self.allocator, d.field_key, d.kind) catch {};
            applied += 1;
        }
        self.acc_deltas.clearRetainingCapacity();
        return applied;
    }
};

pub fn destroyOpaqueState(ptr: ?*anyopaque) void {
    const raw = ptr orelse return;
    const st: *EcsP4BuiltinState = @ptrCast(@alignCast(raw));
    st.destroy();
}

pub fn ensureState(rt: *R06Runtime) !*EcsP4BuiltinState {
    if (rt.ecs_p4_state) |raw| {
        return @ptrCast(@alignCast(raw));
    }
    const st = try EcsP4BuiltinState.create(rt.allocator);
    rt.ecs_p4_state = st;
    return st;
}

inline fn argAsF32(v: TsfgVal) f32 {
    @setFloatMode(.strict);
    return switch (v.tag) {
        values.TAG_F32 => v.asF32(),
        values.TAG_F64 => @floatCast(v.asF64()),
        values.TAG_I32 => @floatFromInt(v.asI32()),
        values.TAG_U32 => @floatFromInt(v.asU32()),
        values.TAG_I64 => @floatFromInt(v.asI64()),
        values.TAG_U64 => @floatFromInt(v.payload),
        else => 0.0,
    };
}

inline fn argAsU64(v: TsfgVal) u64 {
    return switch (v.tag) {
        values.TAG_U64, values.TAG_U32 => v.payload,
        values.TAG_I64 => @bitCast(v.asI64()),
        values.TAG_I32 => @as(u32, @bitCast(v.asI32())),
        else => v.payload,
    };
}

inline fn argAsU32(v: TsfgVal) u32 {
    return @truncate(argAsU64(v));
}

pub const DispatchResult = union(enum) {
    not_matched,
    ok: TsfgVal,
    err: i32,
};

fn fieldCompositeKey(entity_id: u64, field_id: u32) u64 {
    return values.hashU64(entity_id ^ (@as(u64, field_id) *% 0x9E37_79B9_7F4A_7C15));
}

/// Dispatch built-in `__tsfg_p4_*` spatial/accumulate host calls across VM, Stencil, and AOT.
pub fn tryCallBuiltin(rt: *R06Runtime, name_utf8: []const u8, args: []const TsfgVal) DispatchResult {
    if (!std.mem.startsWith(u8, name_utf8, BuiltinPrefix)) return .not_matched;
    const op = name_utf8[BuiltinPrefix.len..];
    const st = ensureState(rt) catch return .{ .err = 12 }; // TRAP_OOM

    // --- SpatialGrid2D ---
    if (std.mem.eql(u8, op, "g2_clear")) {
        const cs: f32 = if (args.len >= 1) argAsF32(args[0]) else spatial_grid.DEFAULT_CELL_SIZE;
        st.grid2d.clearStaging(cs);
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "g2_insert") and args.len >= 3) {
        st.grid2d.insertStaging(argAsU64(args[0]), argAsF32(args[1]), argAsF32(args[2])) catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "g2_build")) {
        const n = st.grid2d.buildFromStaging() catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.fromU32(@intCast(n)) };
    }
    if (std.mem.eql(u8, op, "g2_count")) {
        return .{ .ok = TsfgVal.fromU32(@intCast(st.grid2d.count())) };
    }
    if (std.mem.eql(u8, op, "g2_query_radius") and args.len >= 3) {
        const handle = st.grid2d.queryRadius(argAsF32(args[0]), argAsF32(args[1]), argAsF32(args[2]), rt.activeArena()) catch return .{ .err = 12 };
        return .{ .ok = .{ .tag = values.TAG_SCRATCH_SPAN, .payload = handle } };
    }

    // --- SpatialGrid3D ---
    if (std.mem.eql(u8, op, "g3_clear")) {
        const cs: f32 = if (args.len >= 1) argAsF32(args[0]) else spatial_grid.DEFAULT_CELL_SIZE;
        st.grid3d.clearStaging(cs);
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "g3_insert") and args.len >= 4) {
        st.grid3d.insertStaging(argAsU64(args[0]), argAsF32(args[1]), argAsF32(args[2]), argAsF32(args[3])) catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "g3_build")) {
        const n = st.grid3d.buildFromStaging() catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.fromU32(@intCast(n)) };
    }
    if (std.mem.eql(u8, op, "g3_count")) {
        return .{ .ok = TsfgVal.fromU32(@intCast(st.grid3d.count())) };
    }
    if (std.mem.eql(u8, op, "g3_query_radius") and args.len >= 4) {
        const handle = st.grid3d.queryRadius(argAsF32(args[0]), argAsF32(args[1]), argAsF32(args[2]), argAsF32(args[3]), rt.activeArena()) catch return .{ .err = 12 };
        return .{ .ok = .{ .tag = values.TAG_SCRATCH_SPAN, .payload = handle } };
    }

    // --- StaticBVH ---
    if (std.mem.eql(u8, op, "bvh_clear")) {
        st.bvh.clearStaging();
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "bvh_insert_aabb") and args.len >= 7) {
        st.bvh.insertStaging(
            argAsU64(args[0]),
            argAsF32(args[1]), argAsF32(args[2]), argAsF32(args[3]),
            argAsF32(args[4]), argAsF32(args[5]), argAsF32(args[6]),
        ) catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "bvh_build")) {
        const n = st.bvh.buildFromStaging() catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.fromU32(@intCast(n)) };
    }
    if (std.mem.eql(u8, op, "bvh_count")) {
        return .{ .ok = TsfgVal.fromU32(@intCast(st.bvh.count())) };
    }
    if (std.mem.eql(u8, op, "bvh_raycast") and args.len >= 7) {
        const handle = st.bvh.raycast(
            .{ argAsF32(args[0]), argAsF32(args[1]), argAsF32(args[2]) },
            .{ argAsF32(args[3]), argAsF32(args[4]), argAsF32(args[5]) },
            argAsF32(args[6]),
            rt.activeArena(),
        ) catch return .{ .err = 12 };
        return .{ .ok = .{ .tag = values.TAG_SCRATCH_SPAN, .payload = handle } };
    }

    // --- CoW Spatial Snapshot / Restore ---
    if (std.mem.eql(u8, op, "spatial_snapshot") and args.len >= 1) {
        st.captureSnapshot(argAsU64(args[0])) catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.fromBool(true) };
    }
    if (std.mem.eql(u8, op, "spatial_restore") and args.len >= 1) {
        return .{ .ok = TsfgVal.fromBool(st.restoreSnapshot(argAsU64(args[0]))) };
    }

    // --- Deterministic Script-Level Accumulate<C> Helpers ---
    if (std.mem.eql(u8, op, "acc_reset")) {
        st.acc_deltas.clearRetainingCapacity();
        st.acc_values.clearRetainingCapacity();
        st.acc_value_kinds.clearRetainingCapacity();
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "acc_set_f32") and args.len >= 3) {
        const fk = fieldCompositeKey(argAsU64(args[0]), argAsU32(args[1]));
        const bits: u32 = @bitCast(argAsF32(args[2]));
        st.acc_values.put(st.allocator, fk, bits) catch return .{ .err = 12 };
        st.acc_value_kinds.put(st.allocator, fk, 0) catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "acc_get_f32") and args.len >= 2) {
        const fk = fieldCompositeKey(argAsU64(args[0]), argAsU32(args[1]));
        const bits: u32 = @truncate(st.acc_values.get(fk) orelse 0);
        return .{ .ok = TsfgVal.fromF32Bits(bits) };
    }
    if (std.mem.eql(u8, op, "acc_set_i32") and args.len >= 3) {
        const fk = fieldCompositeKey(argAsU64(args[0]), argAsU32(args[1]));
        const bits: u32 = @truncate(argAsU64(args[2]));
        st.acc_values.put(st.allocator, fk, bits) catch return .{ .err = 12 };
        st.acc_value_kinds.put(st.allocator, fk, 2) catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "acc_get_i32") and args.len >= 2) {
        const fk = fieldCompositeKey(argAsU64(args[0]), argAsU32(args[1]));
        const val: i32 = @bitCast(@as(u32, @truncate(st.acc_values.get(fk) orelse 0)));
        return .{ .ok = TsfgVal.fromI32(val) };
    }
    if (std.mem.eql(u8, op, "acc_emit_f32") and args.len >= 7) {
        const op_enum = std.enums.fromInt(acc_chan.AccumulateOp, @as(u8, @truncate(argAsU32(args[5])))) orelse return .{ .err = 13 };
        const ent_id = argAsU64(args[3]);
        st.acc_deltas.append(st.allocator, .{
            .system_idx = argAsU32(args[0]),
            .chunk_order = argAsU64(args[1]),
            .local_seq = argAsU32(args[2]),
            .entity_id = ent_id,
            .field_key = fieldCompositeKey(ent_id, argAsU32(args[4])),
            .op = op_enum,
            .kind = 0,
            .bits = @as(u32, @bitCast(argAsF32(args[6]))),
        }) catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "acc_emit_i32") and args.len >= 7) {
        const op_enum = std.enums.fromInt(acc_chan.AccumulateOp, @as(u8, @truncate(argAsU32(args[5])))) orelse return .{ .err = 13 };
        const ent_id = argAsU64(args[3]);
        st.acc_deltas.append(st.allocator, .{
            .system_idx = argAsU32(args[0]),
            .chunk_order = argAsU64(args[1]),
            .local_seq = argAsU32(args[2]),
            .entity_id = ent_id,
            .field_key = fieldCompositeKey(ent_id, argAsU32(args[4])),
            .op = op_enum,
            .kind = 2,
            .bits = argAsU32(args[6]),
        }) catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "acc_flush")) {
        return .{ .ok = TsfgVal.fromU32(st.flushAccumulate()) };
    }

    return .{ .err = 13 }; // TRAP_INVALID_HANDLE
}

/// Convenience helper for VM/Stencil cold `call_host` paths using UTF-16 name slices.
pub fn tryCallBuiltinU16(rt: *R06Runtime, name_u16: []const u16, args: []const TsfgVal) DispatchResult {
    if (name_u16.len < BuiltinPrefix.len or name_u16.len > 64) return .not_matched;
    var buf: [64]u8 = undefined;
    for (name_u16, 0..) |cu, i| {
        if (cu >= 0x80) return .not_matched;
        buf[i] = @intCast(cu);
    }
    return tryCallBuiltin(rt, buf[0..name_u16.len], args);
}

test "Wave P4-4 SnapshotRing CoW integration rolls back SpatialGrid2D/3D and StaticBVH together" {
    const allocator = std.testing.allocator;
    var world = storage.DynamicEcsWorld.init(allocator);
    defer world.deinit();

    var state = try EcsP4BuiltinState.create(allocator);
    defer {
        world.spatial_cow_hook = null;
        state.destroy();
    }
    state.bindWorldCowHook(&world);

    var ring = try world_cow.SnapshotRing.init(allocator, 8);
    defer ring.deinitWithWorld(&world);

    var arena = try values.ValueArena.init(allocator, 65536);
    defer arena.deinit();

    state.grid2d.clearStaging(2.0);
    try state.grid2d.insertStaging(spatial_grid.packEntityHandle(.{ .index = 1, .generation = 1 }), 0.0, 0.0);
    try state.grid2d.insertStaging(spatial_grid.packEntityHandle(.{ .index = 2, .generation = 1 }), 1.0, 0.0);
    _ = try state.grid2d.buildFromStaging();

    state.grid3d.clearStaging(2.0);
    try state.grid3d.insertStaging(spatial_grid.packEntityHandle(.{ .index = 3, .generation = 1 }), 0.0, 0.0, 0.0);
    _ = try state.grid3d.buildFromStaging();

    state.bvh.clearStaging();
    try state.bvh.insertStaging(spatial_grid.packEntityHandle(.{ .index = 4, .generation = 1 }), 2.0, -1.0, -1.0, 4.0, 1.0, 1.0);
    _ = try state.bvh.buildFromStaging();

    try ring.snapshot(&world, 1);

    // Mutate all 3 spatial structures after snapshot tick 1.
    state.grid2d.clearStaging(2.0);
    _ = try state.grid2d.buildFromStaging();
    state.grid3d.clearStaging(2.0);
    _ = try state.grid3d.buildFromStaging();
    state.bvh.clearStaging();
    _ = try state.bvh.buildFromStaging();
    try std.testing.expectEqual(@as(usize, 0), state.grid2d.count());
    try std.testing.expectEqual(@as(usize, 0), state.grid3d.count());
    try std.testing.expectEqual(@as(usize, 0), state.bvh.count());

    // Restore tick 1 -> all 3 spatial indexes roll back deterministically!
    try ring.restore(&world, 1);
    try std.testing.expectEqual(@as(usize, 2), state.grid2d.count());
    try std.testing.expectEqual(@as(usize, 1), state.grid3d.count());
    try std.testing.expectEqual(@as(usize, 1), state.bvh.count());
    const h2 = try state.grid2d.queryRadius(0.0, 0.0, 1.5, &arena);
    try std.testing.expectEqual(@as(u32, 2), try arena.scratchHandleLen(h2));
}
