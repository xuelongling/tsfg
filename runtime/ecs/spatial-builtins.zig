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
const string_ops = @import("../core/string-ops.zig");
const spatial_grid = @import("spatial-grid.zig");
const static_bvh = @import("static-bvh.zig");
const acc_chan = @import("accumulate-channel.zig");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");
const pool_mod = @import("work-stealing-pool.zig");
const platform = @import("../tsfg-platform.zig");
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

const StateSpinLock = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fn lock(self: *StateSpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *StateSpinLock) void {
        self.state.store(0, .release);
    }
};

const ActiveProfileZone = struct {
    tid: u32,
    token: u64,
    name: []const u8,
    category: [*:0]const u8,
    cat_slice: []const u8,
};

/// Lazily-created per-`R06Runtime` store backing built-in `SpatialGrid2D/3D`, `StaticBVH`,
/// interned script profiler zone labels, and `Accumulate<C>` (`WaveAccumulateQueue` +
/// `DynamicEcsWorld` bridge with standalone scalar accumulator map fallback).
pub const EcsP4BuiltinState = struct {
    allocator: std.mem.Allocator,
    lock: StateSpinLock = .{},
    grid2d: SpatialGrid2D,
    grid3d: SpatialGrid3D,
    bvh: StaticBVH,
    snapshots: std.ArrayList(SpatialSnapshot) = .empty,
    acc_deltas: std.ArrayList(ScriptAccDelta) = .empty,
    acc_values: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    acc_value_kinds: std.AutoHashMapUnmanaged(u64, u8) = .empty,
    bound_world: ?*storage.DynamicEcsWorld = null,
    acc_queue: ?acc_chan.WaveAccumulateQueue = null,
    interned_strings: std.StringHashMapUnmanaged(void) = .empty,
    active_zones: std.ArrayList(ActiveProfileZone) = .empty,

    const ScriptAccDelta = struct {
        system_idx: u32,
        chunk_order: u64,
        local_seq: u32,
        entity_id: u64,
        field_key: u64,
        op: acc_chan.AccumulateOp,
        kind: acc_chan.AccumulateValueKind,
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
        self.clearBoundWorldUnlocked();
        if (self.acc_queue) |*q| {
            q.deinit();
            self.acc_queue = null;
        }
        var sit = self.interned_strings.keyIterator();
        while (sit.next()) |kp| self.allocator.free(kp.*);
        self.interned_strings.deinit(self.allocator);
        self.active_zones.deinit(self.allocator);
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

    fn clearBoundWorldUnlocked(self: *EcsP4BuiltinState) void {
        if (self.bound_world) |w| {
            if (w.spatial_cow_hook) |h| {
                if (h.ctx == @as(*anyopaque, self)) {
                    w.spatial_cow_hook = null;
                }
            }
            self.bound_world = null;
        }
    }

    pub fn detachBoundWorld(self: *EcsP4BuiltinState, world: *storage.DynamicEcsWorld) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (world.spatial_cow_hook) |h| {
            if (h.ctx == @as(*anyopaque, self)) {
                world.spatial_cow_hook = null;
            }
        }
        if (self.bound_world == world) {
            self.bound_world = null;
        }
    }

    pub fn internString(self: *EcsP4BuiltinState, text: []const u8) ![]const u8 {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.interned_strings.getKey(text)) |existing| return existing;
        const dup = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(dup);
        try self.interned_strings.put(self.allocator, dup, {});
        return dup;
    }

    pub fn ensureAccQueue(self: *EcsP4BuiltinState) !*acc_chan.WaveAccumulateQueue {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.acc_queue) |*q| return q;
        self.acc_queue = try acc_chan.WaveAccumulateQueue.init(self.allocator, 16);
        return &self.acc_queue.?;
    }

    pub fn attachWorld(self: *EcsP4BuiltinState, world: *storage.DynamicEcsWorld) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.bound_world != world) {
            self.clearBoundWorldUnlocked();
            self.bound_world = world;
        }
        if (world.spatial_cow_hook == null) {
            self.bindWorldCowHook(world);
        }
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
        self.lock.lock();
        defer self.lock.unlock();
        var applied: u32 = 0;
        if (self.acc_queue) |*q| {
            if (q.totalDeltaCount() > 0) {
                if (self.bound_world) |world| {
                    if (q.mergeDeterministic(world, null, 0)) |stats| {
                        applied +|= @intCast(stats.applied);
                    } else |_| {}
                } else {
                    q.reset();
                }
            }
        }
        if (self.acc_deltas.items.len == 0) return applied;
        if (self.acc_deltas.items.len > 1) {
            std.mem.sort(ScriptAccDelta, self.acc_deltas.items, {}, ScriptAccDelta.lessThan);
        }
        for (self.acc_deltas.items) |d| {
            // Enforce consistent scalar kind per composite field key (no cross-kind bit confusion).
            if (self.acc_value_kinds.get(d.field_key)) |existing_kind| {
                if (existing_kind != @intFromEnum(d.kind)) continue;
            }
            const cur = self.acc_values.get(d.field_key) orelse 0;
            const next_bits: u64 = switch (d.kind) {
                .f32 => blk: {
                    const cf: f32 = @bitCast(@as(u32, @truncate(cur)));
                    const df: f32 = @bitCast(@as(u32, @truncate(d.bits)));
                    const rf: f32 = switch (d.op) {
                        .add => cf + df,
                        .sub => cf - df,
                        .mul => cf * df,
                        .min => if (std.math.isNan(cf) or std.math.isNan(df)) @bitCast(values.CANON_NAN_F32_BITS) else if (df < cf) df else cf,
                        .max => if (std.math.isNan(cf) or std.math.isNan(df)) @bitCast(values.CANON_NAN_F32_BITS) else if (df > cf) df else cf,
                        .and_op, .or_op, .xor_op => continue,
                    };
                    const out_f = if (std.math.isNan(rf)) @as(f32, @bitCast(values.CANON_NAN_F32_BITS)) else rf;
                    break :blk @as(u32, @bitCast(out_f));
                },
                .f64 => blk: {
                    const cf: f64 = @bitCast(cur);
                    const df: f64 = @bitCast(d.bits);
                    const rf: f64 = switch (d.op) {
                        .add => cf + df,
                        .sub => cf - df,
                        .mul => cf * df,
                        .min => if (std.math.isNan(cf) or std.math.isNan(df)) @bitCast(values.CANON_NAN_F64_BITS) else if (df < cf) df else cf,
                        .max => if (std.math.isNan(cf) or std.math.isNan(df)) @bitCast(values.CANON_NAN_F64_BITS) else if (df > cf) df else cf,
                        .and_op, .or_op, .xor_op => continue,
                    };
                    const out_f = if (std.math.isNan(rf)) @as(f64, @bitCast(values.CANON_NAN_F64_BITS)) else rf;
                    break :blk @bitCast(out_f);
                },
                .i8 => @as(u8, @bitCast(applySignedOp(i8, @bitCast(@as(u8, @truncate(cur))), @bitCast(@as(u8, @truncate(d.bits))), d.op))),
                .u8 => applyUnsignedOp(u8, @truncate(cur), @truncate(d.bits), d.op),
                .i16 => @as(u16, @bitCast(applySignedOp(i16, @bitCast(@as(u16, @truncate(cur))), @bitCast(@as(u16, @truncate(d.bits))), d.op))),
                .u16 => applyUnsignedOp(u16, @truncate(cur), @truncate(d.bits), d.op),
                .i32 => @as(u32, @bitCast(applySignedOp(i32, @bitCast(@as(u32, @truncate(cur))), @bitCast(@as(u32, @truncate(d.bits))), d.op))),
                .u32 => applyUnsignedOp(u32, @truncate(cur), @truncate(d.bits), d.op),
                .i64 => @bitCast(applySignedOp(i64, @bitCast(cur), @bitCast(d.bits), d.op)),
                .u64 => applyUnsignedOp(u64, cur, d.bits, d.op),
            };
            self.acc_values.ensureUnusedCapacity(self.allocator, 1) catch continue;
            self.acc_value_kinds.ensureUnusedCapacity(self.allocator, 1) catch continue;
            self.acc_values.putAssumeCapacity(d.field_key, next_bits);
            self.acc_value_kinds.putAssumeCapacity(d.field_key, @intFromEnum(d.kind));
            applied +|= 1;
        }
        self.acc_deltas.clearRetainingCapacity();
        return applied;
    }
};

inline fn applySignedOp(comptime T: type, cur: T, delta: T, op: acc_chan.AccumulateOp) T {
    return switch (op) {
        .add => cur +% delta,
        .sub => cur -% delta,
        .mul => cur *% delta,
        .min => if (delta < cur) delta else cur,
        .max => if (delta > cur) delta else cur,
        .and_op => cur & delta,
        .or_op => cur | delta,
        .xor_op => cur ^ delta,
    };
}

inline fn applyUnsignedOp(comptime T: type, cur: T, delta: T, op: acc_chan.AccumulateOp) T {
    return switch (op) {
        .add => cur +% delta,
        .sub => cur -% delta,
        .mul => cur *% delta,
        .min => if (delta < cur) delta else cur,
        .max => if (delta > cur) delta else cur,
        .and_op => cur & delta,
        .or_op => cur | delta,
        .xor_op => cur ^ delta,
    };
}

pub fn destroyOpaqueState(ptr: ?*anyopaque) void {
    const raw = ptr orelse return;
    const st: *EcsP4BuiltinState = @ptrCast(@alignCast(raw));
    st.destroy();
}

pub fn detachWorld(state_ptr: ?*anyopaque, world: *storage.DynamicEcsWorld) void {
    const raw = state_ptr orelse return;
    const st: *EcsP4BuiltinState = @ptrCast(@alignCast(raw));
    st.detachBoundWorld(world);
}

pub fn ensureState(rt: *R06Runtime) !*EcsP4BuiltinState {
    if (rt.ecs_p4_state) |raw| {
        const st: *EcsP4BuiltinState = @ptrCast(@alignCast(raw));
        const cur_world: ?*storage.DynamicEcsWorld = if (rt.ecs_p4_world) |wraw| @ptrCast(@alignCast(wraw)) else null;
        if (st.bound_world != cur_world) {
            if (cur_world) |cw| {
                st.attachWorld(cw);
            } else {
                st.lock.lock();
                st.clearBoundWorldUnlocked();
                st.lock.unlock();
            }
        }
        return st;
    }
    const st = try EcsP4BuiltinState.create(rt.allocator);
    if (rt.ecs_p4_world) |wraw| st.attachWorld(@ptrCast(@alignCast(wraw)));
    rt.ecs_p4_state = st;
    return st;
}

inline fn argAsF64(v: TsfgVal) f64 {
    @setFloatMode(.strict);
    return switch (v.tag) {
        values.TAG_F64 => v.asF64(),
        values.TAG_F32 => @floatCast(v.asF32()),
        values.TAG_I32 => @floatFromInt(v.asI32()),
        values.TAG_U32 => @floatFromInt(v.asU32()),
        values.TAG_I64 => @floatFromInt(v.asI64()),
        values.TAG_U64 => @floatFromInt(v.payload),
        else => 0.0,
    };
}

fn decodeTextArg(rt: *R06Runtime, v: TsfgVal, stack_buf: *[128]u8, allow_int_id: bool) ?[]const u8 {
    if (v.tag == values.TAG_SCRATCH_SPAN) {
        return rt.activeArena().scratchHandleRawBytes(v.payload) catch null;
    }
    if (v.tag == values.TAG_STRING) {
        const obj = v.asGcPtr() orelse return "";
        const n = string_ops.stringCopyUtf8Lossy(obj, stack_buf.ptr, stack_buf.len);
        return stack_buf[0..n];
    }
    if (allow_int_id) {
        const id = argAsU64(v);
        return std.fmt.bufPrint(stack_buf, "zone_{d}", .{id}) catch null;
    }
    return null;
}

fn parseAccKind(op: []const u8) ?acc_chan.AccumulateValueKind {
    if (!std.mem.startsWith(u8, op, "acc_emit_")) return null;
    const suffix = op["acc_emit_".len..];
    if (std.mem.eql(u8, suffix, "i8")) return .i8;
    if (std.mem.eql(u8, suffix, "i16")) return .i16;
    if (std.mem.eql(u8, suffix, "i32")) return .i32;
    if (std.mem.eql(u8, suffix, "i64")) return .i64;
    if (std.mem.eql(u8, suffix, "u8")) return .u8;
    if (std.mem.eql(u8, suffix, "u16")) return .u16;
    if (std.mem.eql(u8, suffix, "u32")) return .u32;
    if (std.mem.eql(u8, suffix, "u64")) return .u64;
    if (std.mem.eql(u8, suffix, "f32")) return .f32;
    if (std.mem.eql(u8, suffix, "f64")) return .f64;
    return null;
}

fn deltaBitsForKind(kind: acc_chan.AccumulateValueKind, v: TsfgVal) u64 {
    return switch (kind) {
        .f32 => @as(u32, @bitCast(argAsF32(v))),
        .f64 => @bitCast(argAsF64(v)),
        .i8 => @as(u8, @bitCast(@as(i8, @truncate(@as(i64, @bitCast(argAsU64(v))))))),
        .u8 => @as(u8, @truncate(argAsU64(v))),
        .i16 => @as(u16, @bitCast(@as(i16, @truncate(@as(i64, @bitCast(argAsU64(v))))))),
        .u16 => @as(u16, @truncate(argAsU64(v))),
        .i32 => @as(u32, @bitCast(@as(i32, @truncate(@as(i64, @bitCast(argAsU64(v))))))),
        .u32 => argAsU32(v),
        .i64 => @bitCast(@as(i64, @bitCast(argAsU64(v)))),
        .u64 => argAsU64(v),
    };
}

fn categoryZFor(cat: []const u8) [*:0]const u8 {
    if (std.mem.eql(u8, cat, "ecs")) return "ecs";
    if (std.mem.eql(u8, cat, "gc")) return "gc";
    if (std.mem.eql(u8, cat, "gpu")) return "gpu";
    if (std.mem.eql(u8, cat, "vm")) return "vm";
    if (std.mem.eql(u8, cat, "compile")) return "compile";
    return "exec";
}

fn resolveWorldCompField(
    rt: *R06Runtime,
    world: *const storage.DynamicEcsWorld,
    field_id: u32,
    comp_arg_opt: ?TsfgVal,
) ?struct { comp_id: u32, field_idx: u16, sub_comp: u8 } {
    if (comp_arg_opt) |ca| {
        const cid: u32 = if (ca.tag == values.TAG_SCRATCH_SPAN or ca.tag == values.TAG_STRING) blk: {
            var cname_buf: [128]u8 = undefined;
            const cname = decodeTextArg(rt, ca, &cname_buf, false) orelse return null;
            break :blk world.findComponentByName(cname) orelse return null;
        } else argAsU32(ca);
        // Packed layout agreed with compiler: field_idx = fieldId & 0xFFFF, sub_comp = (fieldId >> 16) & 0xF.
        if ((field_id >> 20) != 0) return null;
        const field_idx: u16 = @truncate(field_id & 0xFFFF);
        const sub_comp: u8 = @intCast((field_id >> 16) & 0xF);
        if (sub_comp >= 4) return null;
        const schema = world.getSchema(cid) orelse return null;
        if (field_idx >= schema.fields.len) return null;
        const fspec = schema.fields[field_idx];
        if (fspec.kind == .fixed_blob) {
            if (fspec.byte_size < 8 or fspec.byte_size > 16 or (fspec.byte_size % 4) != 0) return null;
            if (sub_comp >= fspec.byte_size / 4) return null;
        } else if (sub_comp != 0) {
            return null;
        }
        return .{ .comp_id = cid, .field_idx = field_idx, .sub_comp = sub_comp };
    }
    if (field_id >= 65536) {
        const cid = field_id >> 16;
        const fidx: u16 = @truncate(field_id);
        if (world.getSchema(cid) != null) return .{ .comp_id = cid, .field_idx = fidx, .sub_comp = 0 };
    }
    return null;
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

    // --- Deterministic Script-Level Profiler Zone Guards (`using _ = profilerZone(...)`) ---
    if (std.mem.eql(u8, op, "profile_zone_begin")) {
        if (!rt.trace.isActive()) return .{ .ok = TsfgVal.fromU64(0) };
        var name_buf: [128]u8 = undefined;
        var cat_buf: [128]u8 = undefined;
        const raw_name = if (args.len >= 1) (decodeTextArg(rt, args[0], &name_buf, true) orelse "zone") else "zone";
        const raw_cat = if (args.len >= 2) (decodeTextArg(rt, args[1], &cat_buf, false) orelse "exec") else "exec";
        const interned_name = st.internString(if (raw_name.len > 0) raw_name else "zone") catch return .{ .err = 12 };
        const cat_z = categoryZFor(raw_cat);
        const cat_slice = std.mem.span(cat_z);
        const start_ticks = rt.trace.beginZone(cat_z, interned_name, 0);
        const token: u64 = @bitCast(start_ticks);
        const tid = platform.currentThreadId();
        st.lock.lock();
        st.active_zones.append(st.allocator, .{
            .tid = tid,
            .token = token,
            .name = interned_name,
            .category = cat_z,
            .cat_slice = cat_slice,
        }) catch {};
        st.lock.unlock();
        return .{ .ok = TsfgVal.fromU64(token) };
    }
    if (std.mem.eql(u8, op, "profile_zone_end") and args.len >= 1) {
        const token = argAsU64(args[0]);
        if (token == 0) return .{ .ok = TsfgVal.undef() };
        const tid = platform.currentThreadId();
        var saved: ?ActiveProfileZone = null;
        st.lock.lock();
        var idx = st.active_zones.items.len;
        while (idx > 0) {
            idx -= 1;
            const z = st.active_zones.items[idx];
            if (z.tid == tid and z.token == token) {
                saved = st.active_zones.orderedRemove(idx);
                break;
            }
        }
        st.lock.unlock();
        var name_buf: [128]u8 = undefined;
        var cat_buf: [128]u8 = undefined;
        const provided_name = if (args.len >= 2) (decodeTextArg(rt, args[1], &name_buf, true) orelse "") else "";
        const final_name: []const u8 = if (provided_name.len > 0)
            (st.internString(provided_name) catch return .{ .err = 12 })
        else if (saved) |sz|
            sz.name
        else
            "zone";
        const final_cat: []const u8 = if (args.len >= 3) blk: {
            const rc = decodeTextArg(rt, args[2], &cat_buf, false) orelse "exec";
            break :blk std.mem.span(categoryZFor(rc));
        } else if (saved) |sz|
            sz.cat_slice
        else
            "exec";
        rt.trace.endZone(@bitCast(token), final_cat, final_name, 0);
        return .{ .ok = TsfgVal.undef() };
    }

    // --- Deterministic Script-Level Accumulate<C> Helpers (all 10 numeric scalar kinds + Vec*f lanes) ---
    if (std.mem.eql(u8, op, "acc_reset")) {
        st.lock.lock();
        if (st.acc_queue) |*q| q.reset();
        st.acc_deltas.clearRetainingCapacity();
        st.acc_values.clearRetainingCapacity();
        st.acc_value_kinds.clearRetainingCapacity();
        st.lock.unlock();
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "acc_set_f32") and args.len >= 3) {
        const fk = fieldCompositeKey(argAsU64(args[0]), argAsU32(args[1]));
        const bits: u32 = @bitCast(argAsF32(args[2]));
        st.lock.lock();
        defer st.lock.unlock();
        st.acc_values.put(st.allocator, fk, bits) catch return .{ .err = 12 };
        st.acc_value_kinds.put(st.allocator, fk, @intFromEnum(acc_chan.AccumulateValueKind.f32)) catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "acc_get_f32") and args.len >= 2) {
        const fk = fieldCompositeKey(argAsU64(args[0]), argAsU32(args[1]));
        st.lock.lock();
        defer st.lock.unlock();
        if (st.acc_value_kinds.get(fk)) |k| {
            if (k != @intFromEnum(acc_chan.AccumulateValueKind.f32)) return .{ .ok = TsfgVal.fromF32Bits(0) };
        }
        const bits: u32 = @truncate(st.acc_values.get(fk) orelse 0);
        return .{ .ok = TsfgVal.fromF32Bits(bits) };
    }
    if (std.mem.eql(u8, op, "acc_set_i32") and args.len >= 3) {
        const fk = fieldCompositeKey(argAsU64(args[0]), argAsU32(args[1]));
        const bits: u32 = @truncate(argAsU64(args[2]));
        st.lock.lock();
        defer st.lock.unlock();
        st.acc_values.put(st.allocator, fk, bits) catch return .{ .err = 12 };
        st.acc_value_kinds.put(st.allocator, fk, @intFromEnum(acc_chan.AccumulateValueKind.i32)) catch return .{ .err = 12 };
        return .{ .ok = TsfgVal.undef() };
    }
    if (std.mem.eql(u8, op, "acc_get_i32") and args.len >= 2) {
        const fk = fieldCompositeKey(argAsU64(args[0]), argAsU32(args[1]));
        st.lock.lock();
        defer st.lock.unlock();
        if (st.acc_value_kinds.get(fk)) |k| {
            if (k != @intFromEnum(acc_chan.AccumulateValueKind.i32)) return .{ .ok = TsfgVal.fromI32(0) };
        }
        const val: i32 = @bitCast(@as(u32, @truncate(st.acc_values.get(fk) orelse 0)));
        return .{ .ok = TsfgVal.fromI32(val) };
    }
    if (parseAccKind(op)) |kind| {
        if (args.len < 7) return .{ .err = 13 };
        const op_enum = std.enums.fromInt(acc_chan.AccumulateOp, @as(u8, @truncate(argAsU32(args[5])))) orelse return .{ .err = 13 };
        const sys_idx = argAsU32(args[0]);
        const chunk_order = argAsU64(args[1]);
        const local_seq = argAsU32(args[2]);
        const ent_id = argAsU64(args[3]);
        const field_id = argAsU32(args[4]);
        const bits = deltaBitsForKind(kind, args[6]);

        // Bridge directly into WaveAccumulateQueue -> DynamicEcsWorld when a world & schema match!
        if (st.bound_world) |world| {
            const comp_arg: ?TsfgVal = if (args.len >= 8) args[7] else null;
            if (resolveWorldCompField(rt, world, field_id, comp_arg)) |resolved| {
                const queue = st.ensureAccQueue() catch return .{ .err = 12 };
                const raw_gen: u32 = @truncate(ent_id >> 32);
                // Reject raw_gen == 0 as stale (do NOT coerce to generation 1).
                if (raw_gen == 0) {
                    const stale_handle = legacy.EntityHandle{ .index = @truncate(ent_id), .generation = 0 };
                    const wbuf = queue.tryWorkerBuffer(pool_mod.currentWorkerId()) catch return .{ .err = 12 };
                    st.lock.lock();
                    defer st.lock.unlock();
                    wbuf.push(.{
                        .key = .{ .system_idx = sys_idx, .worker_chunk_order = chunk_order, .local_seq = local_seq, .target_entity = stale_handle },
                        .comp_id = resolved.comp_id,
                        .field_idx = resolved.field_idx,
                        .sub_comp = resolved.sub_comp,
                        .op = op_enum,
                        .val_kind = kind,
                        .val_bits = bits,
                    }) catch return .{ .err = 12 };
                    return .{ .ok = TsfgVal.undef() };
                }
                const handle = legacy.EntityHandle{
                    .index = @truncate(ent_id),
                    .generation = raw_gen,
                };
                const wbuf = queue.tryWorkerBuffer(pool_mod.currentWorkerId()) catch return .{ .err = 12 };
                st.lock.lock();
                defer st.lock.unlock();
                wbuf.push(.{
                    .key = .{
                        .system_idx = sys_idx,
                        .worker_chunk_order = chunk_order,
                        .local_seq = local_seq,
                        .target_entity = handle,
                    },
                    .comp_id = resolved.comp_id,
                    .field_idx = resolved.field_idx,
                    .sub_comp = resolved.sub_comp,
                    .op = op_enum,
                    .val_kind = kind,
                    .val_bits = bits,
                }) catch return .{ .err = 12 };
                return .{ .ok = TsfgVal.undef() };
            }
        }

        st.lock.lock();
        defer st.lock.unlock();
        st.acc_deltas.append(st.allocator, .{
            .system_idx = sys_idx,
            .chunk_order = chunk_order,
            .local_seq = local_seq,
            .entity_id = ent_id,
            .field_key = fieldCompositeKey(ent_id, field_id),
            .op = op_enum,
            .kind = kind,
            .bits = bits,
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

fn pushScratchUtf8(arena: *values.ValueArena, text: []const u8) !TsfgVal {
    const h = try arena.allocScratchHandle(1, @intCast(text.len), true);
    const dst = try arena.scratchHandleRawBytesMut(h);
    @memcpy(dst, text);
    return .{ .tag = values.TAG_SCRATCH_SPAN, .payload = h };
}

test "P4-5B profile_zone_begin/end (ScratchSpan zero-GC + empty fallback) and all 10 Accumulate scalar kinds -> DynamicEcsWorld" {
    const alloc = std.testing.allocator;
    const rt = try R06Runtime.create(alloc, 4 * 1024 * 1024, 65536);
    defer {
        rt.ecs_p4_world = null;
        rt.destroy();
    }
    rt.ecs_p4_destroy_fn = &destroyOpaqueState;

    var world = storage.DynamicEcsWorld.init(alloc);
    defer world.deinit();
    rt.ecs_p4_world = &world;

    // 1. Profile zone guard with ScratchSpan (0 GC allocations!) and empty end-name fallback.
    rt.trace.setEnabled(true);
    const gc_before = rt.gc.next_id;
    const zname = try pushScratchUtf8(rt.activeArena(), "script.physics_step");
    const begin_res = tryCallBuiltin(rt, "__tsfg_p4_profile_zone_begin", &.{zname});
    const token = switch (begin_res) {
        .ok => |v| v.payload,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(token != 0);
    const empty_name = try pushScratchUtf8(rt.activeArena(), "");
    const end_res = tryCallBuiltin(rt, "__tsfg_p4_profile_zone_end", &.{ TsfgVal.fromU64(token), empty_name });
    try std.testing.expect(end_res == .ok);
    try std.testing.expectEqual(gc_before, rt.gc.next_id);
    try std.testing.expectEqual(@as(usize, 1), rt.trace.events.items.len);
    try std.testing.expectEqualStrings("script.physics_step", rt.trace.events.items[0].name);

    // 2. All 10 numeric scalar kinds routed via WaveAccumulateQueue onto real DynamicEcsWorld!
    const cid = try world.registerComponentSchema("AllNums", &.{
        .{ .name = "v_i8", .kind = .i8 },
        .{ .name = "v_u8", .kind = .u8 },
        .{ .name = "v_i16", .kind = .i16 },
        .{ .name = "v_u16", .kind = .u16 },
        .{ .name = "v_i32", .kind = .i32 },
        .{ .name = "v_u32", .kind = .u32 },
        .{ .name = "v_i64", .kind = .i64 },
        .{ .name = "v_u64", .kind = .u64 },
        .{ .name = "v_f32", .kind = .f32 },
        .{ .name = "v_f64", .kind = .f64 },
    });
    const e0 = try world.spawn(storage.DynamicEcsWorld.maskFor(cid));
    const ent_packed: u64 = (@as(u64, e0.generation) << 32) | e0.index;
    const comp_span = try pushScratchUtf8(rt.activeArena(), "AllNums");
    const tick_before = world.currentTick();

    const cases = [_]struct { sym: []const u8, fid: u32, delta: TsfgVal }{
        .{ .sym = "__tsfg_p4_acc_emit_i8", .fid = 0, .delta = TsfgVal.fromI32(-5) },
        .{ .sym = "__tsfg_p4_acc_emit_u8", .fid = 1, .delta = TsfgVal.fromU32(9) },
        .{ .sym = "__tsfg_p4_acc_emit_i16", .fid = 2, .delta = TsfgVal.fromI32(-120) },
        .{ .sym = "__tsfg_p4_acc_emit_u16", .fid = 3, .delta = TsfgVal.fromU32(300) },
        .{ .sym = "__tsfg_p4_acc_emit_i32", .fid = 4, .delta = TsfgVal.fromI32(-42) },
        .{ .sym = "__tsfg_p4_acc_emit_u32", .fid = 5, .delta = TsfgVal.fromU32(77) },
        .{ .sym = "__tsfg_p4_acc_emit_i64", .fid = 6, .delta = TsfgVal.fromI64(-1000) },
        .{ .sym = "__tsfg_p4_acc_emit_u64", .fid = 7, .delta = TsfgVal.fromU64(2000) },
        .{ .sym = "__tsfg_p4_acc_emit_f32", .fid = 8, .delta = TsfgVal.fromF32Bits(@bitCast(@as(f32, 3.25))) },
        .{ .sym = "__tsfg_p4_acc_emit_f64", .fid = 9, .delta = TsfgVal.fromF64Bits(@bitCast(@as(f64, 6.5))) },
    };
    for (cases, 0..) |c, seq| {
        const res = tryCallBuiltin(rt, c.sym, &.{
            TsfgVal.fromU32(0),
            TsfgVal.fromU64(0),
            TsfgVal.fromU32(@intCast(seq)),
            TsfgVal.fromU64(ent_packed),
            TsfgVal.fromU32(c.fid),
            TsfgVal.fromU32(0), // .add
            c.delta,
            comp_span,
        });
        try std.testing.expect(res == .ok);
    }
    const flush_res = tryCallBuiltin(rt, "__tsfg_p4_acc_flush", &.{});
    const applied = switch (flush_res) {
        .ok => |v| v.asU32(),
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(u32, 10), applied);
    try std.testing.expectEqual(@as(i8, -5), (try world.getFieldValue(e0, cid, 0)).i8);
    try std.testing.expectEqual(@as(u8, 9), (try world.getFieldValue(e0, cid, 1)).u8);
    try std.testing.expectEqual(@as(i16, -120), (try world.getFieldValue(e0, cid, 2)).i16);
    try std.testing.expectEqual(@as(u16, 300), (try world.getFieldValue(e0, cid, 3)).u16);
    try std.testing.expectEqual(@as(i32, -42), try world.getFieldI32(e0, cid, 4));
    try std.testing.expectEqual(@as(u32, 77), try world.getFieldU32(e0, cid, 5));
    try std.testing.expectEqual(@as(i64, -1000), try world.getFieldI64(e0, cid, 6));
    try std.testing.expectEqual(@as(u64, 2000), try world.getFieldU64(e0, cid, 7));
    try std.testing.expectEqual(@as(f32, 3.25), try world.getFieldF32(e0, cid, 8));
    try std.testing.expectEqual(@as(f64, 6.5), try world.getFieldF64(e0, cid, 9));
    // Verify packed AoS column mirror & last_changed_tick updated!
    const col = world.archetypes.items[0].chunks.items[0].findColumnConst(cid).?;
    try std.testing.expect(col.last_changed_tick > tick_before);
    const aos = try world.getComponentBytes(e0, cid);
    try std.testing.expectEqual(@as(i8, -5), @as(i8, @bitCast(aos[col.field_specs[0].offset])));
    try std.testing.expectEqual(@as(f32, 3.25), @as(f32, @bitCast(std.mem.readInt(u32, aos[col.field_specs[8].offset..][0..4], .little))));
}

test "RF-P4 spatial-builtins: world rebind clears hook, LIFO zones, Vec3f packed fieldId, NaN/kind/zero-gen" {
    const alloc = std.testing.allocator;
    const rt = try R06Runtime.create(alloc, 4 * 1024 * 1024, 65536);
    defer rt.destroy();
    rt.ecs_p4_destroy_fn = &destroyOpaqueState;

    var w1 = storage.DynamicEcsWorld.init(alloc);
    defer w1.deinit();
    var w2 = storage.DynamicEcsWorld.init(alloc);
    defer w2.deinit();

    // 1. World rebind clears stale spatial_cow_hook on old world.
    rt.ecs_p4_world = &w1;
    const st = try ensureState(rt);
    try std.testing.expect(w1.spatial_cow_hook != null);
    rt.ecs_p4_world = &w2;
    _ = try ensureState(rt);
    try std.testing.expect(w1.spatial_cow_hook == null);
    try std.testing.expect(w2.spatial_cow_hook != null);
    try std.testing.expectEqual(&w2, st.bound_world.?);

    // 2. Same-tick nested LIFO zones keyed by (tid, token).
    rt.trace.setEnabled(true);
    const z_outer = try pushScratchUtf8(rt.activeArena(), "outer");
    const z_inner = try pushScratchUtf8(rt.activeArena(), "inner");
    const t_outer = (tryCallBuiltin(rt, "__tsfg_p4_profile_zone_begin", &.{z_outer})).ok.payload;
    const t_inner = (tryCallBuiltin(rt, "__tsfg_p4_profile_zone_begin", &.{z_inner})).ok.payload;
    try std.testing.expect(t_outer != 0 and t_inner != 0);
    const empty = try pushScratchUtf8(rt.activeArena(), "");
    _ = tryCallBuiltin(rt, "__tsfg_p4_profile_zone_end", &.{ TsfgVal.fromU64(t_inner), empty });
    _ = tryCallBuiltin(rt, "__tsfg_p4_profile_zone_end", &.{ TsfgVal.fromU64(t_outer), empty });
    try std.testing.expectEqual(@as(usize, 0), st.active_zones.items.len);
    try std.testing.expectEqualStrings("inner", rt.trace.events.items[0].name);
    try std.testing.expectEqualStrings("outer", rt.trace.events.items[1].name);

    // 3. Vec3f packed fieldId = field_idx | (sub_comp << 16) + zero-gen rejected as stale!
    const cid = try w2.registerComponentSchema("VecComp", &.{
        .{ .name = "vel", .kind = .fixed_blob, .byte_size = 12, .align_bytes = 4 },
    });
    const e0 = try w2.spawn(storage.DynamicEcsWorld.maskFor(cid));
    var init_vec: [12]u8 = @splat(0);
    std.mem.writeInt(u32, init_vec[4..8], @bitCast(@as(f32, 1.5)), .little);
    try w2.setFieldValue(e0, cid, 0, .{ .fixed_blob = &init_vec });
    const ent_packed: u64 = (@as(u64, e0.generation) << 32) | e0.index;
    const comp_span = try pushScratchUtf8(rt.activeArena(), "VecComp");
    const fid_y: u32 = 0 | (1 << 16); // field 0, sub_comp 1 (.y)
    _ = tryCallBuiltin(rt, "__tsfg_p4_acc_emit_f32", &.{
        TsfgVal.fromU32(0), TsfgVal.fromU64(0), TsfgVal.fromU32(0),
        TsfgVal.fromU64(ent_packed), TsfgVal.fromU32(fid_y), TsfgVal.fromU32(0),
        TsfgVal.fromF32Bits(@bitCast(@as(f32, 2.5))), comp_span,
    });
    // Zero-generation handle targeting index e0.index MUST be rejected as stale (not coerced to 1!).
    const zero_gen_ent: u64 = e0.index;
    _ = tryCallBuiltin(rt, "__tsfg_p4_acc_emit_f32", &.{
        TsfgVal.fromU32(0), TsfgVal.fromU64(0), TsfgVal.fromU32(1),
        TsfgVal.fromU64(zero_gen_ent), TsfgVal.fromU32(fid_y), TsfgVal.fromU32(0),
        TsfgVal.fromF32Bits(@bitCast(@as(f32, 99.0))), comp_span,
    });
    const applied = (tryCallBuiltin(rt, "__tsfg_p4_acc_flush", &.{})).ok.asU32();
    try std.testing.expectEqual(@as(u32, 1), applied);
    const vel_out = (try w2.getFieldValue(e0, cid, 0)).fixed_blob;
    try std.testing.expectEqual(@as(f32, 4.0), @as(f32, @bitCast(std.mem.readInt(u32, vel_out[4..8], .little))));

    // 4. Standalone accumulator: NaN propagation in min/max and kind consistency enforcement.
    _ = tryCallBuiltin(rt, "__tsfg_p4_acc_reset", &.{});
    const standalone_e: u64 = 0x9999_0000_0001;
    _ = tryCallBuiltin(rt, "__tsfg_p4_acc_set_f32", &.{ TsfgVal.fromU64(standalone_e), TsfgVal.fromU32(7), TsfgVal.fromF32Bits(@bitCast(@as(f32, 5.0))) });
    // Attempt cross-kind i32 emit onto f32 key -> must be ignored without corrupting f32 bits!
    _ = tryCallBuiltin(rt, "__tsfg_p4_acc_emit_i32", &.{
        TsfgVal.fromU32(0), TsfgVal.fromU64(0), TsfgVal.fromU32(0),
        TsfgVal.fromU64(standalone_e), TsfgVal.fromU32(7), TsfgVal.fromU32(0),
        TsfgVal.fromI32(12345),
    });
    try std.testing.expectEqual(@as(u32, 0), (tryCallBuiltin(rt, "__tsfg_p4_acc_flush", &.{})).ok.asU32());
    const after_mismatch = (tryCallBuiltin(rt, "__tsfg_p4_acc_get_f32", &.{ TsfgVal.fromU64(standalone_e), TsfgVal.fromU32(7) })).ok.asF32();
    try std.testing.expectEqual(@as(f32, 5.0), after_mismatch);
    // NaN in min -> canonical NaN (matches accumulate-channel.zig).
    _ = tryCallBuiltin(rt, "__tsfg_p4_acc_emit_f32", &.{
        TsfgVal.fromU32(0), TsfgVal.fromU64(0), TsfgVal.fromU32(0),
        TsfgVal.fromU64(standalone_e), TsfgVal.fromU32(7), TsfgVal.fromU32(@intFromEnum(acc_chan.AccumulateOp.min)),
        TsfgVal.fromF32Bits(0x7FC0_0042),
    });
    try std.testing.expectEqual(@as(u32, 1), (tryCallBuiltin(rt, "__tsfg_p4_acc_flush", &.{})).ok.asU32());
    const nan_out = (tryCallBuiltin(rt, "__tsfg_p4_acc_get_f32", &.{ TsfgVal.fromU64(standalone_e), TsfgVal.fromU32(7) })).ok;
    try std.testing.expectEqual(values.CANON_NAN_F32_BITS, @as(u32, @truncate(nan_out.payload)));

    // Explicitly verify destroy() clears w2.spatial_cow_hook!
    rt.ecs_p4_state = null;
    st.destroy();
    try std.testing.expect(w2.spatial_cow_hook == null);
}
