// SPDX-License-Identifier: MIT
//! Batch SIMD Query Interpreter, Arbitrary `@system` Execution, and Static Conflict-Graph Wave Scheduler.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");
const pool_mod = @import("work-stealing-pool.zig");
const isa_dispatch = @import("isa-dispatch.zig");
const query_filters = @import("query-filters.zig");
const command_buffer = @import("command-buffer.zig");
const acc_channel = @import("accumulate-channel.zig");
const job_disp = @import("job-dispatcher.zig");

const EcsError = legacy.EcsError;
const Chunk = legacy.Chunk;
const DynamicColumn = storage.DynamicColumn;
const DynamicChunk = storage.DynamicChunk;
const DynamicEcsWorld = storage.DynamicEcsWorld;
const CancelToken = pool_mod.CancelToken;
const PersistentThreadPool = pool_mod.PersistentThreadPool;
const QueryFilter = query_filters.QueryFilter;
const WaveCommandQueue = command_buffer.WaveCommandQueue;
const ChunkCommandRecorder = command_buffer.ChunkCommandRecorder;
const WaveAccumulateQueue = acc_channel.WaveAccumulateQueue;
const ChunkAccumulateRecorder = acc_channel.ChunkAccumulateRecorder;
pub const JobBackend = job_disp.JobBackend;

// ============================================================================
// Batch SIMD Query Interpreter (4-wide @Vector + Exact First-Failure Preservation)
// ============================================================================
pub const BatchExecOutcome = struct {
    processed: usize,
    used_simd: bool,
    trapped: bool = false,
    first_trap_index: usize = 0,
};

pub fn runScalarIntegrateChunk(chunk: *Chunk, dt: f32) EcsError!void {
    try chunk.acquireWritePos();
    defer chunk.releaseWritePos();
    try chunk.acquireReadVel();
    defer chunk.releaseReadVel();
    for (0..chunk.len) |i| {
        chunk.pos_x[i] = chunk.pos_x[i] + chunk.vel_x[i] * dt;
        chunk.pos_y[i] = chunk.pos_y[i] + chunk.vel_y[i] * dt;
    }
}

pub fn runBatchSimdIntegrateChunk(chunk: *Chunk, dt: f32, prove_noalias: bool) EcsError!BatchExecOutcome {
    try chunk.acquireWritePos();
    defer chunk.releaseWritePos();
    try chunk.acquireReadVel();
    defer chunk.releaseReadVel();

    const n = chunk.len;
    if (!prove_noalias or n < 4) {
        for (0..n) |i| {
            chunk.pos_x[i] = chunk.pos_x[i] + chunk.vel_x[i] * dt;
            chunk.pos_y[i] = chunk.pos_y[i] + chunk.vel_y[i] * dt;
        }
        return .{ .processed = n, .used_simd = false };
    }

    const Vec4 = @Vector(4, f32);
    const dt_v: Vec4 = @splat(dt);
    var i: usize = 0;
    while (i + 4 <= n) : (i += 4) {
        const px: Vec4 = chunk.pos_x[i..][0..4].*;
        const py: Vec4 = chunk.pos_y[i..][0..4].*;
        const vx: Vec4 = chunk.vel_x[i..][0..4].*;
        const vy: Vec4 = chunk.vel_y[i..][0..4].*;
        chunk.pos_x[i..][0..4].* = px + (vx * dt_v);
        chunk.pos_y[i..][0..4].* = py + (vy * dt_v);
    }
    while (i < n) : (i += 1) {
        chunk.pos_x[i] = chunk.pos_x[i] + chunk.vel_x[i] * dt;
        chunk.pos_y[i] = chunk.pos_y[i] + chunk.vel_y[i] * dt;
    }
    return .{ .processed = n, .used_simd = true };
}

pub fn runBatchSimdCheckedDivI32(dst: []i32, num: []const i32, den: []const i32) BatchExecOutcome {
    const n = dst.len;
    const aliases = (@intFromPtr(dst.ptr) == @intFromPtr(num.ptr)) or (@intFromPtr(dst.ptr) == @intFromPtr(den.ptr));
    if (aliases or n < 4) {
        for (0..n) |i| {
            if (den[i] == 0 or (num[i] == std.math.minInt(i32) and den[i] == -1)) {
                return .{ .processed = i, .used_simd = false, .trapped = true, .first_trap_index = i };
            }
            dst[i] = @divTrunc(num[i], den[i]);
        }
        return .{ .processed = n, .used_simd = false };
    }

    const Vec4 = @Vector(4, i32);
    const zero_v: Vec4 = @splat(0);
    const min_v: Vec4 = @splat(std.math.minInt(i32));
    const neg1_v: Vec4 = @splat(-1);
    var i: usize = 0;
    while (i + 4 <= n) : (i += 4) {
        const nv: Vec4 = num[i..][0..4].*;
        const dv: Vec4 = den[i..][0..4].*;
        const bad_z = dv == zero_v;
        const bad_ov = (nv == min_v) & (dv == neg1_v);
        const bad_any = @reduce(.Or, bad_z | bad_ov);
        if (bad_any) {
            for (0..4) |lane| {
                const idx = i + lane;
                if (den[idx] == 0 or (num[idx] == std.math.minInt(i32) and den[idx] == -1)) {
                    return .{ .processed = idx, .used_simd = true, .trapped = true, .first_trap_index = idx };
                }
                dst[idx] = @divTrunc(num[idx], den[idx]);
            }
        }
        dst[i..][0..4].* = @divTrunc(nv, dv);
    }
    while (i < n) : (i += 1) {
        if (den[i] == 0 or (num[i] == std.math.minInt(i32) and den[i] == -1)) {
            return .{ .processed = i, .used_simd = true, .trapped = true, .first_trap_index = i };
        }
        dst[i] = @divTrunc(num[i], den[i]);
    }
    return .{ .processed = n, .used_simd = true };
}

// ============================================================================
// Arbitrary Compiled `@system` Execution & Automatic Static Conflict-Graph Scheduler
// ============================================================================
pub const AccessMode = query_filters.AccessMode;
pub const ColumnAccess = query_filters.ColumnAccess;

pub const FieldRef = struct {
    access_idx: u16,
    field_idx: u16,
};

pub const ChunkBatchOpKind = enum(u8) {
    f32_scale_add = 0, // dst[i] = dst[i] + a[i] * params_f32[param_idx]
    f32_add = 1, // dst[i] = a[i] + b[i]
    f32_sub = 2, // dst[i] = a[i] - b[i]
    f32_mul = 3, // dst[i] = a[i] * b[i]
    f32_mul_scalar = 4, // dst[i] = a[i] * params_f32[param_idx]
    f32_add_scalar = 5, // dst[i] = a[i] + params_f32[param_idx]
    f32_copy = 6, // dst[i] = a[i]
    f64_scale_add = 7, // dst[i] = dst[i] + a[i] * f64(params_f32[param_idx])
    f64_add = 8, // dst[i] = a[i] + b[i]
    i32_add = 9, // dst[i] = a[i] +% b[i]
    i32_sub = 10, // dst[i] = a[i] -% b[i]
    i32_mul = 11, // dst[i] = a[i] *% b[i]
    i32_add_const = 12, // dst[i] = a[i] +% params_i32[param_idx]
    i32_checked_div = 13, // dst[i] = @divTrunc(a[i], b[i]) (traps on 0 or MIN/-1 with exact prior writes!)
    i32_checked_rem = 14, // dst[i] = @rem(a[i], b[i]) (traps on 0 or MIN/-1 with exact prior writes!)
    u32_add = 15, // dst[i] = a[i] +% b[i]
    i64_add = 16, // dst[i] = a[i] +% b[i]
    u64_add = 17, // dst[i] = a[i] +% b[i]
    bool_not = 18, // dst[i] = !a[i]
    bool_and = 19, // dst[i] = a[i] && b[i]

    pub fn canTrap(self: ChunkBatchOpKind) bool {
        return self == .i32_checked_div or self == .i32_checked_rem;
    }
};

pub const ChunkBatchOp = struct {
    kind: ChunkBatchOpKind,
    dst: FieldRef,
    a: FieldRef,
    b: FieldRef = .{ .access_idx = 0, .field_idx = 0 },
    param_idx: u16 = 0,
};

pub const ChunkKernelCtx = struct {
    chunk: *DynamicChunk,
    bound_columns: []const *DynamicColumn,
    params_f32: []const f32,
    params_i32: []const i32,
    row_count: usize,
    system_idx: u32 = 0,
    chunk_id: u64 = 0,
    cmds: ?*ChunkCommandRecorder = null,
    wave_cmd_queue: ?*WaveCommandQueue = null,
    accum: ?*ChunkAccumulateRecorder = null,
    wave_acc_queue: ?*WaveAccumulateQueue = null,
};

pub const ChunkCallbackFn = *const fn (*const ChunkKernelCtx, ?*anyopaque) EcsError!BatchExecOutcome;
pub const NativeScaleAdd1DFn = *const fn ([*]f32, [*]const f32, i32, f32) callconv(.c) i32;
pub const NativeIntegrate2DFn = *const fn ([*]f32, [*]f32, [*]const f32, [*]const f32, i32, f32) callconv(.c) i32;
pub const NativeGenericSoaFn = *const fn ([*]const [*]u8, u32, i32, [*]const f32, u32) callconv(.c) i32;

pub const SystemKernel = union(enum) {
    callback: struct {
        func: ChunkCallbackFn,
        user_data: ?*anyopaque = null,
    },
    bytecode_ops: []const ChunkBatchOp,
    native_aot_scale_add_1d: struct {
        func: NativeScaleAdd1DFn,
        func_avx2: ?NativeScaleAdd1DFn = null,
        func_neon: ?NativeScaleAdd1DFn = null,
        dst: FieldRef,
        src: FieldRef,
        param_idx: u16 = 0,
    },
    native_aot_integrate_2d: struct {
        func: NativeIntegrate2DFn,
        func_avx2: ?NativeIntegrate2DFn = null,
        func_neon: ?NativeIntegrate2DFn = null,
        pos_x: FieldRef,
        pos_y: FieldRef,
        vel_x: FieldRef,
        vel_y: FieldRef,
        param_idx: u16 = 0,
    },
    native_aot_generic: struct {
        func: NativeGenericSoaFn,
        func_avx2: ?NativeGenericSoaFn = null,
        func_neon: ?NativeGenericSoaFn = null,
        fields: []const FieldRef,
    },
};

pub const SystemDesc = struct {
    name: []const u8,
    accesses: []const ColumnAccess,
    kernel: SystemKernel,
    params_f32: []const f32 = &.{},
    params_i32: []const i32 = &.{},
    with_components: []const u32 = &.{},
    without_components: []const u32 = &.{},
    changed_components: []const u32 = &.{},
    accumulate_components: []const u32 = &.{},
    uses_command_buffer: bool = false,
    uses_accumulate: bool = false,
    initial_last_seen_tick: u64 = 0,
    explicit_system_idx: ?u32 = null,
};

pub const SystemConflictEdge = struct {
    left: usize,
    right: usize,
    comp_id: u32,
};

pub const SystemSchedule = struct {
    allocator: std.mem.Allocator,
    systems: []const SystemDesc,
    required_masks: []u64,
    filters: []QueryFilter,
    system_last_seen_ticks: []u64,
    waves: [][]usize,
    conflicts: []SystemConflictEdge,
    has_command_buffers: bool = false,
    has_accumulate: bool = false,

    pub fn deinit(self: *SystemSchedule) void {
        for (self.waves) |w| self.allocator.free(w);
        self.allocator.free(self.waves);
        self.allocator.free(self.required_masks);
        self.allocator.free(self.filters);
        self.allocator.free(self.system_last_seen_ticks);
        self.allocator.free(self.conflicts);
    }

    pub fn getSystemLastSeenTick(self: *const SystemSchedule, sys_idx: usize) u64 {
        return self.system_last_seen_ticks[sys_idx];
    }

    pub fn setSystemLastSeenTick(self: *const SystemSchedule, sys_idx: usize, tick: u64) void {
        self.system_last_seen_ticks[sys_idx] = tick;
    }

    pub fn resetChangeTicks(self: *const SystemSchedule) void {
        @memset(self.system_last_seen_ticks, 0);
    }
};

pub const ScheduleStats = struct {
    waves_executed: usize = 0,
    systems_executed: usize = 0,
    chunks_processed: usize = 0,
    chunks_skipped_unchanged: usize = 0,
    tasks_completed: usize = 0,
    tasks_stolen: usize = 0,
    distinct_workers: usize = 0,
    used_simd: bool = false,
    active_isa: isa_dispatch.IsaTier = isa_dispatch.DEFAULT_ISA_TIER,
    trapped: bool = false,
    first_trap_system: usize = 0,
    first_trap_row: usize = 0,
    cancelled: bool = false,
    commands_recorded: usize = 0,
    commands_replayed: usize = 0,
    commands_spawned: usize = 0,
    commands_despawned: usize = 0,
    commands_added_components: usize = 0,
    commands_updated_components: usize = 0,
    commands_removed_components: usize = 0,
    commands_rejected_stale: usize = 0,
    commands_rejected_invalid: usize = 0,
    change_tick_after: u64 = 0,
};

/// Build a deterministic conflict-free parallel wave schedule for arbitrary `@system` descriptors.
/// Rejects intra-system Read/Write or Write/Write aliasing with `error.BorrowConflict`,
/// applies `With`/`Without`/`Changed` query filters, and ignores existence-only `With`/`Without`
/// when computing inter-system conflict edges.
pub fn buildConflictGraphSchedule(allocator: std.mem.Allocator, systems: []const SystemDesc) EcsError!SystemSchedule {
    const n = systems.len;
    const req_masks = allocator.alloc(u64, n) catch return error.OutOfMemory;
    errdefer allocator.free(req_masks);
    const filters = allocator.alloc(QueryFilter, n) catch return error.OutOfMemory;
    errdefer allocator.free(filters);
    const last_seen_ticks = allocator.alloc(u64, n) catch return error.OutOfMemory;
    errdefer allocator.free(last_seen_ticks);
    const read_masks = allocator.alloc(u64, n) catch return error.OutOfMemory;
    defer allocator.free(read_masks);
    const write_masks = allocator.alloc(u64, n) catch return error.OutOfMemory;
    defer allocator.free(write_masks);
    const acc_masks = allocator.alloc(u64, n) catch return error.OutOfMemory;
    defer allocator.free(acc_masks);
    @memset(acc_masks, 0);

    var any_cmd_buf = false;
    var any_acc = false;
    for (systems, 0..) |sys, si| {
        const built = try QueryFilter.fromSystemSpec(
            sys.accesses,
            sys.with_components,
            sys.without_components,
            sys.changed_components,
        );
        const acc_m = try QueryFilter.buildMask(sys.accumulate_components);
        if ((acc_m & built.write_mask) != 0) return error.BorrowConflict;
        if (sys.accesses.len == 0 and built.filter.required_mask == 0 and built.filter.excluded_mask == 0 and acc_m == 0) {
            return error.InvalidSystemKernel;
        }
        read_masks[si] = built.read_mask;
        write_masks[si] = built.write_mask;
        acc_masks[si] = acc_m;
        filters[si] = built.filter;
        req_masks[si] = built.filter.required_mask;
        last_seen_ticks[si] = sys.initial_last_seen_tick;
        if (sys.uses_command_buffer) any_cmd_buf = true;
        if (sys.uses_accumulate or sys.accumulate_components.len > 0) any_acc = true;
    }

    var conflicts_list: std.ArrayList(SystemConflictEdge) = .empty;
    errdefer conflicts_list.deinit(allocator);

    const sys_wave = allocator.alloc(usize, n) catch return error.OutOfMemory;
    defer allocator.free(sys_wave);
    @memset(sys_wave, 0);

    var max_wave: usize = 0;
    for (0..n) |i| {
        for (i + 1..n) |j| {
            var shared = QueryFilter.conflictComponents(
                read_masks[i],
                write_masks[i],
                filters[i],
                read_masks[j],
                write_masks[j],
                filters[j],
            );
            // Accumulate<C> is conflict-free with another Accumulate<C> across parallel waves,
            // and only inserts a wave barrier against direct Read/Write/Changed on C.
            shared |= (acc_masks[i] & (read_masks[j] | write_masks[j] | filters[j].changed_mask)) |
                (acc_masks[j] & (read_masks[i] | write_masks[i] | filters[i].changed_mask));
            if (shared != 0) {
                var c: u32 = 0;
                while (c < 64) : (c += 1) {
                    if ((shared & (@as(u64, 1) << @intCast(c))) != 0) {
                        conflicts_list.append(allocator, .{ .left = i, .right = j, .comp_id = c }) catch return error.OutOfMemory;
                    }
                }
                if (sys_wave[j] <= sys_wave[i]) {
                    sys_wave[j] = sys_wave[i] + 1;
                    if (sys_wave[j] > max_wave) max_wave = sys_wave[j];
                }
            }
        }
    }

    const num_waves: usize = if (n == 0) 0 else max_wave + 1;
    const waves = allocator.alloc([]usize, num_waves) catch return error.OutOfMemory;
    var built_waves: usize = 0;
    errdefer {
        for (0..built_waves) |k| allocator.free(waves[k]);
        allocator.free(waves);
    }

    for (0..num_waves) |w| {
        var cnt: usize = 0;
        for (0..n) |si| {
            if (sys_wave[si] == w) cnt += 1;
        }
        const wave_arr = allocator.alloc(usize, cnt) catch return error.OutOfMemory;
        var pos: usize = 0;
        for (0..n) |si| {
            if (sys_wave[si] == w) {
                wave_arr[pos] = si;
                pos += 1;
            }
        }
        waves[w] = wave_arr;
        built_waves += 1;
    }

    const conflicts = conflicts_list.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return .{
        .allocator = allocator,
        .systems = systems,
        .required_masks = req_masks,
        .filters = filters,
        .system_last_seen_ticks = last_seen_ticks,
        .waves = waves,
        .conflicts = conflicts,
        .has_command_buffers = any_cmd_buf,
        .has_accumulate = any_acc,
    };
}

fn validateBatchOpWritePerm(accesses: []const ColumnAccess, ref: FieldRef) EcsError!void {
    if (ref.access_idx >= accesses.len) return error.FieldOutOfBounds;
    if (accesses[ref.access_idx].access != .write) return error.BorrowConflict;
}

fn validateBatchOpReadPerm(accesses: []const ColumnAccess, ref: FieldRef) EcsError!void {
    if (ref.access_idx >= accesses.len) return error.FieldOutOfBounds;
}

fn evalBatchOpRow(ctx: *const ChunkKernelCtx, op: ChunkBatchOp, row: usize) EcsError!bool {
    const n = ctx.row_count;
    const dst_col = ctx.bound_columns[op.dst.access_idx];
    const a_col = ctx.bound_columns[op.a.access_idx];
    switch (op.kind) {
        .f32_scale_add => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const src = try a_col.fieldSliceF32(op.a.field_idx, n);
            const s = if (op.param_idx < ctx.params_f32.len) ctx.params_f32[op.param_idx] else 1.0;
            dst[row] = dst[row] + src[row] * s;
        },
        .f32_add => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceF32(op.b.field_idx, n);
            dst[row] = a[row] + b[row];
        },
        .f32_sub => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceF32(op.b.field_idx, n);
            dst[row] = a[row] - b[row];
        },
        .f32_mul => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceF32(op.b.field_idx, n);
            dst[row] = a[row] * b[row];
        },
        .f32_mul_scalar => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            const s = if (op.param_idx < ctx.params_f32.len) ctx.params_f32[op.param_idx] else 1.0;
            dst[row] = a[row] * s;
        },
        .f32_add_scalar => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            const s = if (op.param_idx < ctx.params_f32.len) ctx.params_f32[op.param_idx] else 0.0;
            dst[row] = a[row] + s;
        },
        .f32_copy => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            dst[row] = a[row];
        },
        .f64_scale_add => {
            const dst = try dst_col.fieldSliceF64(op.dst.field_idx, n);
            const src = try a_col.fieldSliceF64(op.a.field_idx, n);
            const s: f64 = if (op.param_idx < ctx.params_f32.len) @floatCast(ctx.params_f32[op.param_idx]) else 1.0;
            dst[row] = dst[row] + src[row] * s;
        },
        .f64_add => {
            const dst = try dst_col.fieldSliceF64(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF64(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceF64(op.b.field_idx, n);
            dst[row] = a[row] + b[row];
        },
        .i32_add => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
            dst[row] = a[row] +% b[row];
        },
        .i32_sub => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
            dst[row] = a[row] -% b[row];
        },
        .i32_mul => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
            dst[row] = a[row] *% b[row];
        },
        .i32_add_const => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const c = if (op.param_idx < ctx.params_i32.len) ctx.params_i32[op.param_idx] else 0;
            dst[row] = a[row] +% c;
        },
        .i32_checked_div => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
            if (b[row] == 0 or (a[row] == std.math.minInt(i32) and b[row] == -1)) return true; // TRAPPED!
            dst[row] = @divTrunc(a[row], b[row]);
        },
        .i32_checked_rem => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
            if (b[row] == 0) return true; // TRAPPED!
            if (a[row] == std.math.minInt(i32) and b[row] == -1) {
                dst[row] = 0; // R01 semantics: MIN_I32 % -1 == 0 (never traps)
            } else {
                dst[row] = @rem(a[row], b[row]);
            }
        },
        .u32_add => {
            const dst = try dst_col.fieldSliceU32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceU32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceU32(op.b.field_idx, n);
            dst[row] = a[row] +% b[row];
        },
        .i64_add => {
            const dst = try dst_col.fieldSliceI64(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI64(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI64(op.b.field_idx, n);
            dst[row] = a[row] +% b[row];
        },
        .u64_add => {
            const dst = try dst_col.fieldSliceU64(op.dst.field_idx, n);
            const a = try a_col.fieldSliceU64(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceU64(op.b.field_idx, n);
            dst[row] = a[row] +% b[row];
        },
        .bool_not => {
            const dst = try dst_col.fieldSliceBool(op.dst.field_idx, n);
            const a = try a_col.fieldSliceBool(op.a.field_idx, n);
            dst[row] = if (a[row] == 0) 1 else 0;
        },
        .bool_and => {
            const dst = try dst_col.fieldSliceBool(op.dst.field_idx, n);
            const a = try a_col.fieldSliceBool(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceBool(op.b.field_idx, n);
            dst[row] = if (a[row] != 0 and b[row] != 0) 1 else 0;
        },
    }
    return false;
}

fn evalBatchOpSimd4(ctx: *const ChunkKernelCtx, op: ChunkBatchOp, start: usize) EcsError!bool {
    const n = ctx.row_count;
    const dst_col = ctx.bound_columns[op.dst.access_idx];
    const a_col = ctx.bound_columns[op.a.access_idx];
    const Vec4f = @Vector(4, f32);
    const Vec4i = @Vector(4, i32);

    switch (op.kind) {
        .f32_scale_add => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const src = try a_col.fieldSliceF32(op.a.field_idx, n);
            const s: Vec4f = @splat(if (op.param_idx < ctx.params_f32.len) ctx.params_f32[op.param_idx] else 1.0);
            const dv: Vec4f = dst[start..][0..4].*;
            const sv: Vec4f = src[start..][0..4].*;
            dst[start..][0..4].* = dv + (sv * s);
            return true;
        },
        .f32_add => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceF32(op.b.field_idx, n);
            dst[start..][0..4].* = @as(Vec4f, a[start..][0..4].*) + @as(Vec4f, b[start..][0..4].*);
            return true;
        },
        .f32_sub => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceF32(op.b.field_idx, n);
            dst[start..][0..4].* = @as(Vec4f, a[start..][0..4].*) - @as(Vec4f, b[start..][0..4].*);
            return true;
        },
        .f32_mul => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceF32(op.b.field_idx, n);
            dst[start..][0..4].* = @as(Vec4f, a[start..][0..4].*) * @as(Vec4f, b[start..][0..4].*);
            return true;
        },
        .f32_mul_scalar => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            const s: Vec4f = @splat(if (op.param_idx < ctx.params_f32.len) ctx.params_f32[op.param_idx] else 1.0);
            dst[start..][0..4].* = @as(Vec4f, a[start..][0..4].*) * s;
            return true;
        },
        .f32_add_scalar => {
            const dst = try dst_col.fieldSliceF32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceF32(op.a.field_idx, n);
            const s: Vec4f = @splat(if (op.param_idx < ctx.params_f32.len) ctx.params_f32[op.param_idx] else 0.0);
            dst[start..][0..4].* = @as(Vec4f, a[start..][0..4].*) + s;
            return true;
        },
        .i32_add => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
            dst[start..][0..4].* = @as(Vec4i, a[start..][0..4].*) +% @as(Vec4i, b[start..][0..4].*);
            return true;
        },
        .i32_sub => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
            dst[start..][0..4].* = @as(Vec4i, a[start..][0..4].*) -% @as(Vec4i, b[start..][0..4].*);
            return true;
        },
        .i32_mul => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
            dst[start..][0..4].* = @as(Vec4i, a[start..][0..4].*) *% @as(Vec4i, b[start..][0..4].*);
            return true;
        },
        .i32_add_const => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const cv: Vec4i = @splat(if (op.param_idx < ctx.params_i32.len) ctx.params_i32[op.param_idx] else 0);
            dst[start..][0..4].* = @as(Vec4i, a[start..][0..4].*) +% cv;
            return true;
        },
        .i32_checked_div => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
            dst[start..][0..4].* = @divTrunc(@as(Vec4i, a[start..][0..4].*), @as(Vec4i, b[start..][0..4].*));
            return true;
        },
        .i32_checked_rem => {
            const dst = try dst_col.fieldSliceI32(op.dst.field_idx, n);
            const a = try a_col.fieldSliceI32(op.a.field_idx, n);
            const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
            dst[start..][0..4].* = @rem(@as(Vec4i, a[start..][0..4].*), @as(Vec4i, b[start..][0..4].*));
            return true;
        },
        else => {
            for (0..4) |lane| _ = try evalBatchOpRow(ctx, op, start + lane);
            return false;
        },
    }
}

/// Execute a compiled chunk-batch bytecode program across a `DynamicChunk` using 4-wide SIMD
/// with strict aliasing fallback and exact first-trap + prior-write preservation across ALL ops!
pub fn executeChunkBatchOps(
    ctx: *const ChunkKernelCtx,
    accesses: []const ColumnAccess,
    ops: []const ChunkBatchOp,
) EcsError!BatchExecOutcome {
    const n = ctx.row_count;
    if (n == 0 or ops.len == 0) return .{ .processed = n, .used_simd = false };

    var any_can_trap = false;
    for (ops) |op| {
        try validateBatchOpWritePerm(accesses, op.dst);
        try validateBatchOpReadPerm(accesses, op.a);
        switch (op.kind) {
            .f32_add, .f32_sub, .f32_mul, .f64_add, .i32_add, .i32_sub, .i32_mul, .i32_checked_div, .i32_checked_rem, .u32_add, .i64_add, .u64_add, .bool_and => {
                try validateBatchOpReadPerm(accesses, op.b);
            },
            else => {},
        }
        if (op.kind.canTrap()) any_can_trap = true;
    }

    if (n < 4) {
        for (0..n) |row| {
            for (ops) |op| {
                if (try evalBatchOpRow(ctx, op, row)) {
                    return .{ .processed = row, .used_simd = false, .trapped = true, .first_trap_index = row };
                }
            }
        }
        return .{ .processed = n, .used_simd = false };
    }

    var used_simd = false;
    var i: usize = 0;
    while (i + 4 <= n) : (i += 4) {
        if (any_can_trap) {
            // Pre-check EVERY trapping op across the 4-lane stripe BEFORE mutating ANY column!
            // If an earlier op writes a column read by the trapping op, fall back to exact row-by-row order.
            var stripe_has_trap = false;
            var stripe_needs_scalar = false;
            var depends_on_prior_write = false;
            for (ops, 0..) |op, oi| {
                if (!op.kind.canTrap()) continue;
                for (0..oi) |prev_i| {
                    const prev = ops[prev_i];
                    if ((prev.dst.access_idx == op.a.access_idx and prev.dst.field_idx == op.a.field_idx) or
                        (prev.dst.access_idx == op.b.access_idx and prev.dst.field_idx == op.b.field_idx))
                    {
                        depends_on_prior_write = true;
                    }
                }
                if (!depends_on_prior_write) {
                    const a = try ctx.bound_columns[op.a.access_idx].fieldSliceI32(op.a.field_idx, n);
                    const b = try ctx.bound_columns[op.b.access_idx].fieldSliceI32(op.b.field_idx, n);
                    const Vec4i = @Vector(4, i32);
                    const av: Vec4i = a[i..][0..4].*;
                    const bv: Vec4i = b[i..][0..4].*;
                    const bad_z = bv == @as(Vec4i, @splat(0));
                    const bad_ov = (av == @as(Vec4i, @splat(std.math.minInt(i32)))) & (bv == @as(Vec4i, @splat(-1)));
                    if (op.kind == .i32_checked_rem) {
                        // MIN_I32 % -1 evaluates to 0 (no trap), so route through scalar row evaluator
                        // to avoid x86 idiv overflow while only trapping when b == 0.
                        if (@reduce(.Or, bad_z)) stripe_has_trap = true;
                        if (@reduce(.Or, bad_z | bad_ov)) stripe_needs_scalar = true;
                    } else {
                        if (@reduce(.Or, bad_z | bad_ov)) {
                            stripe_has_trap = true;
                            stripe_needs_scalar = true;
                        }
                    }
                }
            }
            if (depends_on_prior_write or stripe_needs_scalar) {
                for (0..4) |lane| {
                    const row = i + lane;
                    for (ops) |op| {
                        if (try evalBatchOpRow(ctx, op, row)) {
                            return .{
                                .processed = row,
                                .used_simd = used_simd or stripe_has_trap,
                                .trapped = true,
                                .first_trap_index = row,
                            };
                        }
                    }
                }
                continue;
            }
        }
        // Safe to execute all ops across the 4-lane stripe with SIMD!
        for (ops) |op| {
            if (try evalBatchOpSimd4(ctx, op, i)) used_simd = true;
        }
    }
    // Scalar tail [i..n)
    while (i < n) : (i += 1) {
        for (ops) |op| {
            if (try evalBatchOpRow(ctx, op, i)) {
                return .{ .processed = i, .used_simd = used_simd, .trapped = true, .first_trap_index = i };
            }
        }
    }
    return .{ .processed = n, .used_simd = used_simd };
}

fn executeSystemOnChunk(
    sys_idx: usize,
    sys: *const SystemDesc,
    chunk: *DynamicChunk,
    wave_tick: u64,
    cmd_queue: ?*WaveCommandQueue,
    acc_queue: ?*WaveAccumulateQueue,
) EcsError!BatchExecOutcome {
    // Acquire atomic Read/Write column locks in canonical ascending comp_id order to eliminate deadlock!
    const acc_len = sys.accesses.len;
    if (acc_len > 16) return error.InvalidSystemKernel;

    var lock_order: [16]usize = undefined;
    for (0..acc_len) |i| lock_order[i] = i;
    // Insertion sort indices by comp_id
    if (acc_len > 1) {
        for (1..acc_len) |i| {
            const key = lock_order[i];
            const key_cid = sys.accesses[key].comp_id;
            var j = i;
            while (j > 0 and sys.accesses[lock_order[j - 1]].comp_id > key_cid) : (j -= 1) {
                lock_order[j] = lock_order[j - 1];
            }
            lock_order[j] = key;
        }
    }

    var bound_cols: [16]*DynamicColumn = undefined;
    for (sys.accesses, 0..) |acc, i| {
        bound_cols[i] = chunk.findColumn(acc.comp_id) orelse return error.ComponentMissing;
    }

    var locked_count: usize = 0;
    defer {
        var k = locked_count;
        while (k > 0) {
            k -= 1;
            const ai = lock_order[k];
            if (sys.accesses[ai].access == .write) {
                bound_cols[ai].releaseWrite();
            } else {
                bound_cols[ai].releaseRead();
            }
        }
    }

    for (0..acc_len) |li| {
        const ai = lock_order[li];
        if (sys.accesses[ai].access == .write) {
            try bound_cols[ai].acquireWrite();
        } else {
            try bound_cols[ai].acquireRead();
        }
        locked_count += 1;
    }

    const effective_sys_idx: u32 = sys.explicit_system_idx orelse @intCast(sys_idx);
    var recorder: ChunkCommandRecorder = undefined;
    const cmds_ptr: ?*ChunkCommandRecorder = if (cmd_queue) |cq| blk: {
        if (sys.uses_command_buffer) {
            recorder = cq.recorderForCurrentWorker(effective_sys_idx, chunk.chunk_id);
            break :blk &recorder;
        }
        break :blk null;
    } else null;

    var acc_recorder: ChunkAccumulateRecorder = undefined;
    const acc_ptr: ?*ChunkAccumulateRecorder = if (acc_queue) |aq| blk: {
        if (sys.uses_accumulate or sys.accumulate_components.len > 0) {
            acc_recorder = aq.recorderForCurrentWorker(effective_sys_idx, chunk.chunk_id);
            break :blk &acc_recorder;
        }
        break :blk null;
    } else null;

    const ctx = ChunkKernelCtx{
        .chunk = chunk,
        .bound_columns = bound_cols[0..acc_len],
        .params_f32 = sys.params_f32,
        .params_i32 = sys.params_i32,
        .row_count = chunk.len,
        .system_idx = effective_sys_idx,
        .chunk_id = chunk.chunk_id,
        .cmds = cmds_ptr,
        .wave_cmd_queue = if (sys.uses_command_buffer) cmd_queue else null,
        .accum = acc_ptr,
        .wave_acc_queue = if (sys.uses_accumulate or sys.accumulate_components.len > 0) acc_queue else null,
    };

    const outcome: BatchExecOutcome = switch (sys.kernel) {
        .callback => |cb| try cb.func(&ctx, cb.user_data),
        .bytecode_ops => |ops| try executeChunkBatchOps(&ctx, sys.accesses, ops),
        .native_aot_scale_add_1d => |nat| blk: {
            try validateBatchOpWritePerm(sys.accesses, nat.dst);
            try validateBatchOpReadPerm(sys.accesses, nat.src);
            const dst = try bound_cols[nat.dst.access_idx].fieldSliceF32(nat.dst.field_idx, chunk.len);
            const src = try bound_cols[nat.src.access_idx].fieldSliceF32(nat.src.field_idx, chunk.len);
            const scale = if (nat.param_idx < sys.params_f32.len) sys.params_f32[nat.param_idx] else 1.0;
            const pair = isa_dispatch.DualIsaKernelPair(NativeScaleAdd1DFn){ .v2 = nat.func, .avx2 = nat.func_avx2, .neon = nat.func_neon };
            const rc = pair.select()(dst.ptr, src.ptr, @intCast(chunk.len), scale);
            if (rc < 0) {
                const trap_idx: usize = @intCast(-rc - 1);
                break :blk .{ .processed = trap_idx, .used_simd = true, .trapped = true, .first_trap_index = trap_idx };
            }
            break :blk .{ .processed = @intCast(rc), .used_simd = true };
        },
        .native_aot_integrate_2d => |nat| blk: {
            try validateBatchOpWritePerm(sys.accesses, nat.pos_x);
            try validateBatchOpWritePerm(sys.accesses, nat.pos_y);
            try validateBatchOpReadPerm(sys.accesses, nat.vel_x);
            try validateBatchOpReadPerm(sys.accesses, nat.vel_y);
            const px = try bound_cols[nat.pos_x.access_idx].fieldSliceF32(nat.pos_x.field_idx, chunk.len);
            const py = try bound_cols[nat.pos_y.access_idx].fieldSliceF32(nat.pos_y.field_idx, chunk.len);
            const vx = try bound_cols[nat.vel_x.access_idx].fieldSliceF32(nat.vel_x.field_idx, chunk.len);
            const vy = try bound_cols[nat.vel_y.access_idx].fieldSliceF32(nat.vel_y.field_idx, chunk.len);
            const dt = if (nat.param_idx < sys.params_f32.len) sys.params_f32[nat.param_idx] else 1.0;
            const pair = isa_dispatch.DualIsaKernelPair(NativeIntegrate2DFn){ .v2 = nat.func, .avx2 = nat.func_avx2, .neon = nat.func_neon };
            const rc = pair.select()(px.ptr, py.ptr, vx.ptr, vy.ptr, @intCast(chunk.len), dt);
            if (rc < 0) {
                const trap_idx: usize = @intCast(-rc - 1);
                break :blk .{ .processed = trap_idx, .used_simd = true, .trapped = true, .first_trap_index = trap_idx };
            }
            break :blk .{ .processed = @intCast(rc), .used_simd = true };
        },
        .native_aot_generic => |nat| blk: {
            if (nat.fields.len > 16) return error.InvalidSystemKernel;
            var ptrs: [16][*]u8 = undefined;
            for (nat.fields, 0..) |fr, fi| {
                try validateBatchOpReadPerm(sys.accesses, fr);
                const raw = try bound_cols[fr.access_idx].fieldRawBytes(fr.field_idx);
                ptrs[fi] = raw.ptr;
            }
            const fptr: [*]const f32 = if (sys.params_f32.len > 0) sys.params_f32.ptr else @as([*]const f32, @ptrCast(&[_]f32{0}));
            const pair = isa_dispatch.DualIsaKernelPair(NativeGenericSoaFn){ .v2 = nat.func, .avx2 = nat.func_avx2, .neon = nat.func_neon };
            const rc = pair.select()(&ptrs, @intCast(nat.fields.len), @intCast(chunk.len), fptr, @intCast(sys.params_f32.len));
            if (rc < 0) {
                const trap_idx: usize = @intCast(-rc - 1);
                break :blk .{ .processed = trap_idx, .used_simd = true, .trapped = true, .first_trap_index = trap_idx };
            }
            break :blk .{ .processed = @intCast(rc), .used_simd = true };
        },
    };

    // Keep packed AoS `col.data` synchronized and advance per-column `last_changed_tick` for every written column.
    for (sys.accesses, 0..) |acc, i| {
        if (acc.access == .write) {
            bound_cols[i].syncAllToPacked(chunk.len);
            if (!outcome.trapped or outcome.processed > 0) {
                bound_cols[i].markChanged(wave_tick);
            }
        }
    }
    return outcome;
}

/// Execute an automatic conflict-graph wave schedule across matching archetype chunks using `PersistentThreadPool`.
pub fn executeSchedule(
    world: *DynamicEcsWorld,
    pool: *PersistentThreadPool,
    schedule: *const SystemSchedule,
    cancel_token: ?*CancelToken,
) EcsError!ScheduleStats {
    return executeScheduleWithBackend(world, .{ .internal_pool = pool }, schedule, cancel_token);
}

/// Execute an automatic conflict-graph wave schedule across matching archetype chunks using either
/// the built-in `PersistentThreadPool` or an externally injected `HostJobDispatcher`, binding per-slot
/// TLS `ValueArena`s on every execution path and deterministically replaying `CommandBuffer`s at wave barriers.
pub fn executeScheduleWithBackend(
    world: *DynamicEcsWorld,
    backend: JobBackend,
    schedule: *const SystemSchedule,
    cancel_token: ?*CancelToken,
) EcsError!ScheduleStats {
    var total_stats = ScheduleStats{ .active_isa = isa_dispatch.activeIsa() };
    const TaskItem = struct {
        sys_idx: usize,
        chunk: *DynamicChunk,
        row_base: usize,
    };

    var owned_cmd_queue: ?WaveCommandQueue = if (schedule.has_command_buffers)
        try WaveCommandQueue.init(world.allocator, backend.workerSlots())
    else
        null;
    defer if (owned_cmd_queue) |*cq| cq.deinit();
    const cmd_queue_ptr: ?*WaveCommandQueue = if (owned_cmd_queue) |*cq| cq else null;

    var owned_acc_queue: ?WaveAccumulateQueue = if (schedule.has_accumulate)
        try WaveAccumulateQueue.init(world.allocator, backend.workerSlots())
    else
        null;
    defer if (owned_acc_queue) |*aq| aq.deinit();
    const acc_queue_ptr: ?*WaveAccumulateQueue = if (owned_acc_queue) |*aq| aq else null;

    for (schedule.waves) |wave| {
        var tasks: std.ArrayList(TaskItem) = .empty;
        defer tasks.deinit(world.allocator);

        var wave_has_writes = false;
        for (wave) |sys_idx| {
            var chunks: std.ArrayList(*DynamicChunk) = .empty;
            defer chunks.deinit(world.allocator);
            const fq = try query_filters.queryFilteredChunks(
                world,
                schedule.filters[sys_idx],
                schedule.system_last_seen_ticks[sys_idx],
                &chunks,
            );
            total_stats.chunks_skipped_unchanged += fq.skipped_unchanged_chunks;
            if (chunks.items.len > 0) {
                for (schedule.systems[sys_idx].accesses) |acc| {
                    if (acc.access == .write) {
                        wave_has_writes = true;
                        break;
                    }
                }
            }
            var row_base: usize = 0;
            for (chunks.items) |ch| {
                tasks.append(world.allocator, .{ .sys_idx = sys_idx, .chunk = ch, .row_base = row_base }) catch return error.OutOfMemory;
                row_base += ch.len;
            }
            total_stats.systems_executed += 1;
        }
        total_stats.waves_executed += 1;

        if (tasks.items.len == 0) {
            const seen_tick = world.currentTick();
            for (wave) |sys_idx| schedule.system_last_seen_ticks[sys_idx] = seen_tick;
            continue;
        }

        const wave_tick = if (wave_has_writes) world.nextTick() else world.currentTick();
        const outcomes = world.allocator.alloc(BatchExecOutcome, tasks.items.len) catch return error.OutOfMemory;
        defer world.allocator.free(outcomes);
        @memset(outcomes, .{ .processed = 0, .used_simd = false });

        if (backend.isDeterministicSingleWorker()) {
            // Deterministic single-worker mode: bind slot 0 TLS worker_arena + worker_id unconditionally,
            // execute tasks in strict ascending (sys_idx, row_base) order, and stop on first trap.
            const pool = backend.internal_pool;
            _ = pool.total_dispatches.fetchAdd(1, .acq_rel);
            if (total_stats.distinct_workers == 0) total_stats.distinct_workers = 1;
            const arena = &pool.worker_arenas[0];
            const tls_guard = pool_mod.WorkerTlsGuard.enter(0, arena);
            defer {
                arena.reset();
                tls_guard.exit();
            }
            for (tasks.items, 0..) |it, ti| {
                if (cancel_token) |ct| {
                    if (ct.isCancelled()) {
                        total_stats.cancelled = true;
                        break;
                    }
                }
                arena.reset();
                const outcome = try executeSystemOnChunk(it.sys_idx, &schedule.systems[it.sys_idx], it.chunk, wave_tick, cmd_queue_ptr, acc_queue_ptr);
                outcomes[ti] = outcome;
                total_stats.chunks_processed += 1;
                total_stats.tasks_completed += 1;
                if (outcome.used_simd) total_stats.used_simd = true;
                if (outcome.trapped) {
                    total_stats.trapped = true;
                    total_stats.first_trap_system = it.sys_idx;
                    total_stats.first_trap_row = it.row_base + outcome.first_trap_index;
                    break;
                }
            }
        } else {
            // Parallel mode (internal work-stealing pool OR host job dispatcher): coordinate an atomic
            // wave_aborted flag so post-trap chunks abort cleanly without mutating downstream entities.
            var wave_aborted = std.atomic.Value(bool).init(false);
            var executed_chunks = std.atomic.Value(usize).init(0);
            const WaveCtx = struct {
                systems: []const SystemDesc,
                items: []const TaskItem,
                outcomes: []BatchExecOutcome,
                wave_tick: u64,
                cmd_queue: ?*WaveCommandQueue,
                acc_queue: ?*WaveAccumulateQueue,
                wave_aborted: *std.atomic.Value(bool),
                executed_chunks: *std.atomic.Value(usize),
                fn run(c: @This(), idx: usize) !void {
                    if (c.wave_aborted.load(.acquire)) return;
                    const it = c.items[idx];
                    const outcome = try executeSystemOnChunk(it.sys_idx, &c.systems[it.sys_idx], it.chunk, c.wave_tick, c.cmd_queue, c.acc_queue);
                    c.outcomes[idx] = outcome;
                    _ = c.executed_chunks.fetchAdd(1, .acq_rel);
                    if (outcome.trapped) {
                        c.wave_aborted.store(true, .release);
                    }
                }
            };

            const st = backend.parallelFor(
                tasks.items.len,
                cancel_token,
                WaveCtx{
                    .systems = schedule.systems,
                    .items = tasks.items,
                    .outcomes = outcomes,
                    .wave_tick = wave_tick,
                    .cmd_queue = cmd_queue_ptr,
                    .acc_queue = acc_queue_ptr,
                    .wave_aborted = &wave_aborted,
                    .executed_chunks = &executed_chunks,
                },
                WaveCtx.run,
            ) catch |err| {
                backend.resetAllArenas();
                if (cmd_queue_ptr) |cq| cq.reset();
                if (err == error.BorrowConflict) return error.BorrowConflict;
                return error.JobFailed;
            };

            total_stats.chunks_processed += executed_chunks.load(.acquire);
            total_stats.tasks_completed += st.tasks_completed;
            total_stats.tasks_stolen += st.tasks_stolen;
            if (st.distinct_workers > total_stats.distinct_workers) total_stats.distinct_workers = st.distinct_workers;
            if (st.cancelled) total_stats.cancelled = true;

            for (outcomes, 0..) |o, ti| {
                if (o.used_simd) total_stats.used_simd = true;
                if (o.trapped and !total_stats.trapped) {
                    total_stats.trapped = true;
                    total_stats.first_trap_system = tasks.items[ti].sys_idx;
                    total_stats.first_trap_row = tasks.items[ti].row_base + o.first_trap_index;
                }
            }
        }
        backend.resetAllArenas();
        if (total_stats.trapped or total_stats.cancelled) {
            if (cmd_queue_ptr) |cq| cq.reset();
            if (acc_queue_ptr) |aq| aq.reset();
            break;
        }
        // Merge deterministic Accumulate<C> delta queues at the Wave barrier before advancing ticks / CommandBuffers.
        if (acc_queue_ptr) |aq| {
            _ = try aq.mergeDeterministic(world, if (wave_has_writes) wave_tick else null, 0);
        }
        // Advance each completed wave system's last-seen tick BEFORE wave-barrier CommandBuffer replay
        // so structural mutations from this wave become visible to downstream waves / next frame.
        for (wave) |sys_idx| {
            schedule.system_last_seen_ticks[sys_idx] = wave_tick;
        }
        if (cmd_queue_ptr) |cq| {
            const rstats = try cq.replayDeterministic(world);
            total_stats.commands_recorded += rstats.recorded;
            total_stats.commands_replayed += rstats.replayed;
            total_stats.commands_spawned += rstats.spawned;
            total_stats.commands_despawned += rstats.despawned;
            total_stats.commands_added_components += rstats.added_components;
            total_stats.commands_updated_components += rstats.updated_components;
            total_stats.commands_removed_components += rstats.removed_components;
            total_stats.commands_rejected_stale += rstats.rejected_stale;
            total_stats.commands_rejected_invalid += rstats.rejected_invalid;
        }
    }

    total_stats.change_tick_after = world.currentTick();
    return total_stats;
}
