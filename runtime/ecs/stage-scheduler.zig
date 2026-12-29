// SPDX-License-Identifier: MIT
//! Global Typed Resource Store (`Res<T>` / `ResMut<T>`) & 5-Stage `@stage` Scheduler
//! (`PreUpdate -> FixedUpdate -> Update -> PostUpdate -> ExportRender`).
//!
//! Performs deterministic topological sorting honoring `before` / `after` ordering constraints
//! within and across stages, emitting exact diagnostic code `"r10-system-cycle"` on cycles.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");
const query_filters = @import("query-filters.zig");
const profiler = @import("../tsfg-profiler.zig");

const EcsError = legacy.EcsError;
const DynamicEcsWorld = storage.DynamicEcsWorld;
const ColumnAccess = query_filters.ColumnAccess;

pub const SYSTEM_CYCLE_DIAG_CODE: []const u8 = "r10-system-cycle";
pub const STAGE_COUNT: usize = 5;

pub const StageError = EcsError || error{
    SystemCycle,
    UnknownSystem,
    DuplicateSystemName,
    UnknownResource,
    ResourceTypeMismatch,
    TooManyComponents,
};

/// Fixed 5-stage ECS v3 execution pipeline (matches Wave 0 `StageEnum` verbatim).
pub const Stage = enum(u8) {
    PreUpdate = 0,
    FixedUpdate = 1,
    Update = 2,
    PostUpdate = 3,
    ExportRender = 4,

    pub fn fromName(name: []const u8) ?Stage {
        if (std.mem.eql(u8, name, "PreUpdate")) return .PreUpdate;
        if (std.mem.eql(u8, name, "FixedUpdate")) return .FixedUpdate;
        if (std.mem.eql(u8, name, "Update")) return .Update;
        if (std.mem.eql(u8, name, "PostUpdate")) return .PostUpdate;
        if (std.mem.eql(u8, name, "ExportRender")) return .ExportRender;
        return null;
    }
};

// ============================================================================
// Global Resource Store (`Res<T>` Shared Borrow / `ResMut<T>` Exclusive Borrow)
// ============================================================================
pub const ResourceSlot = struct {
    id: u32,
    name: []u8,
    size: usize,
    alignment: usize,
    bytes: []align(64) u8,
    readers: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    writer: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn acquireRead(self: *ResourceSlot) EcsError!void {
        if (self.writer.load(.seq_cst)) return error.BorrowConflict;
        _ = self.readers.fetchAdd(1, .seq_cst);
        if (self.writer.load(.seq_cst)) {
            _ = self.readers.fetchSub(1, .seq_cst);
            return error.BorrowConflict;
        }
    }

    pub fn releaseRead(self: *ResourceSlot) void {
        _ = self.readers.fetchSub(1, .seq_cst);
    }

    pub fn acquireWrite(self: *ResourceSlot) EcsError!void {
        if (self.writer.cmpxchgStrong(false, true, .seq_cst, .seq_cst) != null) return error.BorrowConflict;
        if (self.readers.load(.seq_cst) > 0) {
            self.writer.store(false, .seq_cst);
            return error.BorrowConflict;
        }
    }

    pub fn releaseWrite(self: *ResourceSlot) void {
        self.writer.store(false, .seq_cst);
    }
};

pub fn ResGuard(comptime T: type) type {
    return struct {
        const Self = @This();
        slot: *ResourceSlot,
        value: *const T,

        pub fn release(self: *Self) void {
            self.slot.releaseRead();
        }
    };
}

pub fn ResMutGuard(comptime T: type) type {
    return struct {
        const Self = @This();
        slot: *ResourceSlot,
        value: *T,

        pub fn release(self: *Self) void {
            self.slot.releaseWrite();
        }
    };
}

pub const ResourceStore = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(*ResourceSlot) = .empty,

    pub fn init(allocator: std.mem.Allocator) ResourceStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ResourceStore) void {
        for (self.slots.items) |slot| {
            self.allocator.free(slot.bytes);
            self.allocator.free(slot.name);
            self.allocator.destroy(slot);
        }
        self.slots.deinit(self.allocator);
    }

    pub fn findByName(self: *const ResourceStore, name: []const u8) ?u32 {
        for (self.slots.items) |slot| {
            if (std.mem.eql(u8, slot.name, name)) return slot.id;
        }
        return null;
    }

    pub fn registerRaw(self: *ResourceStore, name: []const u8, initial_bytes: []const u8, alignment: usize) StageError!u32 {
        if (name.len == 0 or initial_bytes.len == 0 or self.findByName(name) != null) return error.InvalidSchema;
        const eff_align = @max(alignment, 1);
        if ((eff_align & (eff_align - 1)) != 0 or eff_align > 64) return error.InvalidSchema;

        const id: u32 = @intCast(self.slots.items.len);
        const name_dup = self.allocator.dupe(u8, name) catch return error.OutOfMemory;
        errdefer self.allocator.free(name_dup);
        const mem = self.allocator.alignedAlloc(u8, .@"64", initial_bytes.len) catch return error.OutOfMemory;
        errdefer self.allocator.free(mem);
        @memcpy(mem, initial_bytes);

        const slot = self.allocator.create(ResourceSlot) catch return error.OutOfMemory;
        slot.* = .{
            .id = id,
            .name = name_dup,
            .size = initial_bytes.len,
            .alignment = eff_align,
            .bytes = mem,
        };
        self.slots.append(self.allocator, slot) catch {
            self.allocator.destroy(slot);
            return error.OutOfMemory;
        };
        return id;
    }

    pub fn register(self: *ResourceStore, comptime T: type, name: []const u8, initial: T) StageError!u32 {
        return self.registerRaw(name, std.mem.asBytes(&initial), @alignOf(T));
    }

    pub fn acquireRes(self: *ResourceStore, comptime T: type, res_id: u32) StageError!ResGuard(T) {
        if (res_id >= self.slots.items.len) return error.UnknownResource;
        const slot = self.slots.items[res_id];
        if (slot.size != @sizeOf(T)) return error.ResourceTypeMismatch;
        try slot.acquireRead();
        return .{ .slot = slot, .value = @ptrCast(@alignCast(slot.bytes.ptr)) };
    }

    pub fn acquireResMut(self: *ResourceStore, comptime T: type, res_id: u32) StageError!ResMutGuard(T) {
        if (res_id >= self.slots.items.len) return error.UnknownResource;
        const slot = self.slots.items[res_id];
        if (slot.size != @sizeOf(T)) return error.ResourceTypeMismatch;
        try slot.acquireWrite();
        return .{ .slot = slot, .value = @ptrCast(@alignCast(slot.bytes.ptr)) };
    }
};

// ============================================================================
// 5-Stage `@stage` Topological Scheduler & `r10-system-cycle` Diagnostic
// ============================================================================
pub const StageDiagnostic = struct {
    code: []const u8 = "",
    stage: ?Stage = null,
    msg_buf: [160]u8 = @splat(0),
    msg_len: usize = 0,

    pub fn message(self: *const StageDiagnostic) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    fn set(self: *StageDiagnostic, code: []const u8, stage: ?Stage, comptime fmt: []const u8, args: anytype) void {
        self.code = code;
        self.stage = stage;
        const written = std.fmt.bufPrint(&self.msg_buf, fmt, args) catch self.msg_buf[0..];
        self.msg_len = written.len;
    }
};

pub const StageSystemFn = *const fn (
    ctx: ?*anyopaque,
    world: *DynamicEcsWorld,
    resources: *ResourceStore,
) EcsError!void;

pub const StageSystemDesc = struct {
    name: []const u8,
    stage: Stage = .Update,
    before: []const []const u8 = &.{},
    after: []const []const u8 = &.{},
    accesses: []const ColumnAccess = &.{},
    accumulate_comps: []const u32 = &.{},
    lookup_reads: []const u32 = &.{},
    lookup_writes: []const u32 = &.{},
    res_reads: []const u32 = &.{},
    res_writes: []const u32 = &.{},
    run_fn: ?StageSystemFn = null,
    user_data: ?*anyopaque = null,
};

pub const StageSchedule = struct {
    allocator: std.mem.Allocator,
    systems: []const StageSystemDesc,
    ordered_per_stage: [STAGE_COUNT][]usize,
    requires_single_thread: []bool,

    pub fn deinit(self: *StageSchedule) void {
        for (&self.ordered_per_stage) |s| {
            if (s.len > 0) self.allocator.free(s);
        }
        self.allocator.free(self.requires_single_thread);
    }

    pub fn stageSystems(self: *const StageSchedule, stage: Stage) []const usize {
        return self.ordered_per_stage[@intFromEnum(stage)];
    }
};

fn sliceContainsU32(slice: []const u32, needle: u32) bool {
    for (slice) |v| if (v == needle) return true;
    return false;
}

fn componentBit(cid: u32) error{TooManyComponents}!u64 {
    if (cid >= 64) return error.TooManyComponents;
    return DynamicEcsWorld.maskFor(cid);
}

/// True iff two systems have any component, `Lookup`, or `Res`/`ResMut` read/write conflict.
/// Wave P4-4 `Accumulate<C>` write channels are conflict-free with other `Accumulate<C>` writers
/// on the same component `C`, and only order against direct `Read<C>`/`Write<C>`/`Lookup<C>`.
pub fn systemsConflict(a: *const StageSystemDesc, b: *const StageSystemDesc) error{TooManyComponents}!bool {
    var a_r: u64 = 0;
    var a_w: u64 = 0;
    var a_acc: u64 = 0;
    for (a.accesses) |acc| {
        const bit = try componentBit(acc.comp_id);
        if (acc.access == .write) a_w |= bit else a_r |= bit;
    }
    for (a.accumulate_comps) |cid| a_acc |= try componentBit(cid);
    for (a.lookup_reads) |cid| a_r |= try componentBit(cid);
    for (a.lookup_writes) |cid| a_w |= try componentBit(cid);

    var b_r: u64 = 0;
    var b_w: u64 = 0;
    var b_acc: u64 = 0;
    for (b.accesses) |acc| {
        const bit = try componentBit(acc.comp_id);
        if (acc.access == .write) b_w |= bit else b_r |= bit;
    }
    for (b.accumulate_comps) |cid| b_acc |= try componentBit(cid);
    for (b.lookup_reads) |cid| b_r |= try componentBit(cid);
    for (b.lookup_writes) |cid| b_w |= try componentBit(cid);

    if (((a_w & b_w) | (a_w & b_r) | (a_r & b_w)) != 0) return true;
    // Accumulate<C> conflicts with direct Read<C>/Write<C> across systems, NOT with another Accumulate<C>!
    if (((a_acc & (b_r | b_w)) | (b_acc & (a_r | a_w))) != 0) return true;

    for (a.res_writes) |rw| {
        if (sliceContainsU32(b.res_writes, rw) or sliceContainsU32(b.res_reads, rw)) return true;
    }
    for (b.res_writes) |rw| {
        if (sliceContainsU32(a.res_reads, rw)) return true;
    }
    return false;
}

/// Topologically sort systems across the fixed 5-stage pipeline (`PreUpdate -> ... -> ExportRender`).
/// Emits exact `"r10-system-cycle"` in `diag` whenever `before`/`after` constraints form a cycle
/// or contradict stage ordering.
pub fn buildStageSchedule(
    allocator: std.mem.Allocator,
    systems: []const StageSystemDesc,
    diag: ?*StageDiagnostic,
) StageError!StageSchedule {
    const n = systems.len;
    var name_to_idx: std.StringHashMapUnmanaged(usize) = .empty;
    defer name_to_idx.deinit(allocator);

    for (systems, 0..) |sys, i| {
        if (sys.name.len == 0) return error.InvalidSchema;
        if (name_to_idx.contains(sys.name)) return error.DuplicateSystemName;
        name_to_idx.put(allocator, sys.name, i) catch return error.OutOfMemory;
    }

    var single_thread = allocator.alloc(bool, n) catch return error.OutOfMemory;
    errdefer allocator.free(single_thread);
    for (systems, 0..) |sys, i| {
        single_thread[i] = (sys.lookup_writes.len > 0 or sys.res_writes.len > 0);
    }

    var adj = allocator.alloc(std.ArrayList(usize), n) catch return error.OutOfMemory;
    for (adj) |*l| l.* = .empty;
    defer {
        for (adj) |*l| l.deinit(allocator);
        allocator.free(adj);
    }
    const indegree = allocator.alloc(usize, n) catch return error.OutOfMemory;
    defer allocator.free(indegree);
    @memset(indegree, 0);

    for (systems, 0..) |sys, i| {
        const s_i = @intFromEnum(sys.stage);
        for (sys.before) |target_name| {
            const j = name_to_idx.get(target_name) orelse return error.UnknownSystem;
            const s_j = @intFromEnum(systems[j].stage);
            if (s_j < s_i) {
                if (diag) |d| d.set(SYSTEM_CYCLE_DIAG_CODE, sys.stage, "r10-system-cycle: '{s}' before '{s}' contradicts stage order", .{ sys.name, target_name });
                return error.SystemCycle;
            }
            if (s_j == s_i) {
                adj[i].append(allocator, j) catch return error.OutOfMemory;
                indegree[j] += 1;
            }
        }
        for (sys.after) |target_name| {
            const j = name_to_idx.get(target_name) orelse return error.UnknownSystem;
            const s_j = @intFromEnum(systems[j].stage);
            if (s_j > s_i) {
                if (diag) |d| d.set(SYSTEM_CYCLE_DIAG_CODE, sys.stage, "r10-system-cycle: '{s}' after '{s}' contradicts stage order", .{ sys.name, target_name });
                return error.SystemCycle;
            }
            if (s_j == s_i) {
                adj[j].append(allocator, i) catch return error.OutOfMemory;
                indegree[i] += 1;
            }
        }
    }

    var ordered_per_stage: [STAGE_COUNT][]usize = .{ &.{}, &.{}, &.{}, &.{}, &.{} };
    var built_stages: usize = 0;
    errdefer {
        for (0..built_stages) |k| {
            if (ordered_per_stage[k].len > 0) allocator.free(ordered_per_stage[k]);
        }
    }

    for (0..STAGE_COUNT) |si| {
        const stage_enum: Stage = @enumFromInt(si);
        var stage_nodes: std.ArrayList(usize) = .empty;
        defer stage_nodes.deinit(allocator);
        for (systems, 0..) |sys, i| {
            if (@intFromEnum(sys.stage) == si) {
                stage_nodes.append(allocator, i) catch return error.OutOfMemory;
            }
        }
        if (stage_nodes.items.len == 0) {
            built_stages += 1;
            continue;
        }

        const picked = allocator.alloc(bool, n) catch return error.OutOfMemory;
        defer allocator.free(picked);
        @memset(picked, false);

        var out_order: std.ArrayList(usize) = .empty;
        errdefer out_order.deinit(allocator);

        // Deterministic Kahn sort selecting the smallest declaration index among ready nodes.
        while (out_order.items.len < stage_nodes.items.len) {
            var next_node: ?usize = null;
            for (stage_nodes.items) |idx| {
                if (!picked[idx] and indegree[idx] == 0) {
                    if (next_node == null or idx < next_node.?) next_node = idx;
                }
            }
            const cur = next_node orelse {
                if (diag) |d| d.set(SYSTEM_CYCLE_DIAG_CODE, stage_enum, "r10-system-cycle: dependency cycle in stage {s}", .{@tagName(stage_enum)});
                return error.SystemCycle;
            };
            picked[cur] = true;
            out_order.append(allocator, cur) catch return error.OutOfMemory;
            for (adj[cur].items) |nxt| {
                indegree[nxt] -= 1;
            }
        }

        ordered_per_stage[si] = out_order.toOwnedSlice(allocator) catch return error.OutOfMemory;
        built_stages += 1;
    }

    return .{
        .allocator = allocator,
        .systems = systems,
        .ordered_per_stage = ordered_per_stage,
        .requires_single_thread = single_thread,
    };
}

fn stageZoneName(stage: Stage) []const u8 {
    return switch (stage) {
        .PreUpdate => "ecs.stage.PreUpdate",
        .FixedUpdate => "ecs.stage.FixedUpdate",
        .Update => "ecs.stage.Update",
        .PostUpdate => "ecs.stage.PostUpdate",
        .ExportRender => "ecs.stage.ExportRender",
    };
}

fn systemMatchingRowCount(world: *const DynamicEcsWorld, sys: *const StageSystemDesc) u64 {
    if (sys.accesses.len == 0) return @intCast(world.live_count);
    var req_mask: u64 = 0;
    for (sys.accesses) |acc| {
        if (acc.comp_id < 64) req_mask |= DynamicEcsWorld.maskFor(acc.comp_id);
    }
    var rows: u64 = 0;
    for (world.archetypes.items) |*arch| {
        if ((arch.mask & req_mask) != req_mask) continue;
        for (arch.chunks.items) |chunk| rows += @intCast(chunk.len);
    }
    return rows;
}

/// Execute all scheduled systems strictly in `PreUpdate -> FixedUpdate -> Update -> PostUpdate -> ExportRender` order.
pub fn executeStagePipeline(
    world: *DynamicEcsWorld,
    resources: *ResourceStore,
    schedule: *const StageSchedule,
) EcsError!usize {
    return executeStagePipelineProfiled(world, resources, schedule, null);
}

/// Profiled variant of `executeStagePipeline` emitting `"ecs"` stage and `@system` zones
/// (passing matching entity row count in `extra_u64`). Zero overhead when `recorder == null` or inactive.
pub fn executeStagePipelineProfiled(
    world: *DynamicEcsWorld,
    resources: *ResourceStore,
    schedule: *const StageSchedule,
    recorder: ?*profiler.TraceRecorder,
) EcsError!usize {
    const active_rec: ?*profiler.TraceRecorder = if (recorder) |r| (if (r.isActive()) r else null) else null;
    var executed: usize = 0;
    for (0..STAGE_COUNT) |si| {
        const order = schedule.ordered_per_stage[si];
        if (order.len == 0) continue;
        const stage_enum: Stage = @enumFromInt(si);
        const stage_name = stageZoneName(stage_enum);
        const stage_t0 = if (active_rec) |r| r.beginZone("ecs", stage_name, @intCast(order.len)) else 0;
        defer if (active_rec) |r| r.endZone(stage_t0, "ecs", stage_name, @intCast(order.len));
        for (order) |sys_idx| {
            const sys = &schedule.systems[sys_idx];
            if (sys.run_fn) |rf| {
                const rows = if (active_rec != null) systemMatchingRowCount(world, sys) else 0;
                const sys_t0 = if (active_rec) |r| r.beginZone("ecs", sys.name, rows) else 0;
                defer if (active_rec) |r| r.endZone(sys_t0, "ecs", sys.name, rows);
                try rf(sys.user_data, world, resources);
                executed += 1;
            }
        }
    }
    return executed;
}

// ============================================================================
// Unit Tests
// ============================================================================
test "Res/ResMut borrow conflict, 5-stage topological order, and r10-system-cycle rejection" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();
    var res = ResourceStore.init(allocator);
    defer res.deinit();

    const SimCfg = extern struct { dt: f32, steps: u32 };
    const cfg_id = try res.register(SimCfg, "SimConfig", .{ .dt = 0.016, .steps = 0 });

    // Shared immutable Res<T> succeeds concurrently; ResMut<T> conflicts!
    {
        var g1 = try res.acquireRes(SimCfg, cfg_id);
        defer g1.release();
        var g2 = try res.acquireRes(SimCfg, cfg_id);
        defer g2.release();
        try std.testing.expectEqual(@as(f32, 0.016), g1.value.dt);
        try std.testing.expectError(error.BorrowConflict, res.acquireResMut(SimCfg, cfg_id));
    }
    {
        var gm = try res.acquireResMut(SimCfg, cfg_id);
        defer gm.release();
        try std.testing.expectError(error.BorrowConflict, res.acquireRes(SimCfg, cfg_id));
        gm.value.steps = 1;
    }

    const Trace = struct {
        buf: [8]u32 = undefined,
        len: usize = 0,
        fn record(ctx: ?*anyopaque, id: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.buf[self.len] = id;
            self.len += 1;
        }
        fn s0(ctx: ?*anyopaque, _: *DynamicEcsWorld, _: *ResourceStore) EcsError!void {
            record(ctx, 0);
        }
        fn s1(ctx: ?*anyopaque, _: *DynamicEcsWorld, _: *ResourceStore) EcsError!void {
            record(ctx, 1);
        }
        fn s2(ctx: ?*anyopaque, _: *DynamicEcsWorld, _: *ResourceStore) EcsError!void {
            record(ctx, 2);
        }
        fn s3(ctx: ?*anyopaque, _: *DynamicEcsWorld, _: *ResourceStore) EcsError!void {
            record(ctx, 3);
        }
        fn s4(ctx: ?*anyopaque, _: *DynamicEcsWorld, _: *ResourceStore) EcsError!void {
            record(ctx, 4);
        }
        fn s5(ctx: ?*anyopaque, _: *DynamicEcsWorld, _: *ResourceStore) EcsError!void {
            record(ctx, 5);
        }
    };
    var trace = Trace{};

    const systems = [_]StageSystemDesc{
        .{ .name = "render", .stage = .ExportRender, .run_fn = Trace.s5, .user_data = &trace },
        .{ .name = "post", .stage = .PostUpdate, .run_fn = Trace.s4, .user_data = &trace },
        .{ .name = "resolve", .stage = .FixedUpdate, .after = &.{"integrate"}, .run_fn = Trace.s2, .user_data = &trace },
        .{ .name = "integrate", .stage = .FixedUpdate, .before = &.{"resolve"}, .run_fn = Trace.s1, .user_data = &trace },
        .{ .name = "update", .stage = .Update, .res_writes = &.{cfg_id}, .run_fn = Trace.s3, .user_data = &trace },
        .{ .name = "input", .stage = .PreUpdate, .run_fn = Trace.s0, .user_data = &trace },
    };

    var diag = StageDiagnostic{};
    var sched = try buildStageSchedule(allocator, &systems, &diag);
    defer sched.deinit();
    try std.testing.expect(sched.requires_single_thread[4]); // `update` holds ResMut

    const ran = try executeStagePipeline(&world, &res, &sched);
    try std.testing.expectEqual(@as(usize, 6), ran);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5 }, trace.buf[0..trace.len]);

    // Cycle detection -> exact `r10-system-cycle` diagnostic
    const cycle_systems = [_]StageSystemDesc{
        .{ .name = "a", .stage = .Update, .after = &.{"c"} },
        .{ .name = "b", .stage = .Update, .after = &.{"a"} },
        .{ .name = "c", .stage = .Update, .after = &.{"b"} },
    };
    var cdiag = StageDiagnostic{};
    try std.testing.expectError(error.SystemCycle, buildStageSchedule(allocator, &cycle_systems, &cdiag));
    try std.testing.expectEqualStrings("r10-system-cycle", cdiag.code);

    // Cross-stage contradiction -> exact `r10-system-cycle` diagnostic
    const cross_systems = [_]StageSystemDesc{
        .{ .name = "early", .stage = .PreUpdate },
        .{ .name = "late", .stage = .PostUpdate, .before = &.{"early"} },
    };
    var xdiag = StageDiagnostic{};
    try std.testing.expectError(error.SystemCycle, buildStageSchedule(allocator, &cross_systems, &xdiag));
    try std.testing.expectEqualStrings("r10-system-cycle", xdiag.code);

    // systemsConflict guards comp_id >= 64 cleanly and detects normal conflicts.
    const sys_a = StageSystemDesc{ .name = "sa", .lookup_writes = &.{3} };
    const sys_b = StageSystemDesc{ .name = "sb", .lookup_reads = &.{3} };
    const sys_c = StageSystemDesc{ .name = "sc", .lookup_reads = &.{4} };
    const sys_acc1 = StageSystemDesc{ .name = "acc1", .accumulate_comps = &.{5} };
    const sys_acc2 = StageSystemDesc{ .name = "acc2", .accumulate_comps = &.{5} };
    const sys_rd5 = StageSystemDesc{ .name = "rd5", .lookup_reads = &.{5} };
    const sys_oob = StageSystemDesc{ .name = "soob", .accesses = &.{.{ .comp_id = 64, .access = .read }} };
    try std.testing.expect(try systemsConflict(&sys_a, &sys_b));
    try std.testing.expect(!(try systemsConflict(&sys_a, &sys_c)));
    try std.testing.expect(!(try systemsConflict(&sys_acc1, &sys_acc2)));
    try std.testing.expect(try systemsConflict(&sys_acc1, &sys_rd5));
    try std.testing.expectError(error.TooManyComponents, systemsConflict(&sys_oob, &sys_a));
    // Accumulate<C> systems remain parallel-eligible (not forced single-threaded).
    const acc_only = [_]StageSystemDesc{ sys_acc1, sys_acc2 };
    var acc_sched = try buildStageSchedule(allocator, &acc_only, null);
    defer acc_sched.deinit();
    try std.testing.expect(!acc_sched.requires_single_thread[0]);
    try std.testing.expect(!acc_sched.requires_single_thread[1]);
}
