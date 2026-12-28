// SPDX-License-Identifier: MIT
//! Wave P4-4 Deterministic Parallel `Accumulate<C>` Write Channel (`runtime/ecs/accumulate-channel.zig`).
//!
//! Workers append commutative/associative delta writes into exclusive 64-byte-aligned
//! per-worker segmented buffers (zero locks, zero atomics, zero CAS contention).
//! At the Wave barrier, deltas are sharded by target entity (zero cross-shard races)
//! and sorted by the deterministic 4-tuple key:
//!   `(system_idx, worker_chunk_order, local_seq, target_entity)`
//! before strict IEEE-754 (`@setFloatMode(.strict)`, zero FMA) application onto
//! `DynamicEcsWorld`, keeping packed AoS `col.data` synchronized and advancing
//! per-column `last_changed_tick` so downstream `Changed<T>` observers wake up cleanly.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");
const pool_mod = @import("work-stealing-pool.zig");
const values = @import("../core/values.zig");

const EcsError = legacy.EcsError;
const EntityHandle = legacy.EntityHandle;
const DynamicColumn = storage.DynamicColumn;
const DynamicEcsWorld = storage.DynamicEcsWorld;
const PersistentThreadPool = pool_mod.PersistentThreadPool;

pub const ACC_SEGMENT_CAP: usize = 256;
pub const MAX_ACC_WORKERS: usize = 256;
pub const DEFAULT_MERGE_SHARDS: usize = 16;

/// Matches `contracts/tmeta.schema.json` 1.6.0 `accumulateQueryLayout.opKinds` verbatim.
pub const AccumulateOp = enum(u8) {
    add = 0,
    sub = 1,
    mul = 2,
    min = 3,
    max = 4,
    and_op = 5,
    or_op = 6,
    xor_op = 7,

    pub fn fromName(op_name: []const u8) ?AccumulateOp {
        if (std.mem.eql(u8, op_name, "add")) return .add;
        if (std.mem.eql(u8, op_name, "sub")) return .sub;
        if (std.mem.eql(u8, op_name, "mul")) return .mul;
        if (std.mem.eql(u8, op_name, "min")) return .min;
        if (std.mem.eql(u8, op_name, "max")) return .max;
        if (std.mem.eql(u8, op_name, "and")) return .and_op;
        if (std.mem.eql(u8, op_name, "or")) return .or_op;
        if (std.mem.eql(u8, op_name, "xor")) return .xor_op;
        return null;
    }

    pub fn name(self: AccumulateOp) []const u8 {
        return switch (self) {
            .add => "add",
            .sub => "sub",
            .mul => "mul",
            .min => "min",
            .max => "max",
            .and_op => "and",
            .or_op => "or",
            .xor_op => "xor",
        };
    }
};

pub const AccumulateValueKind = enum(u8) {
    f32 = 0,
    f64 = 1,
    i32 = 2,
    u32 = 3,
    i64 = 4,
    u64 = 5,
    i8 = 6,
    u8 = 7,
    i16 = 8,
    u16 = 9,
};

/// Deterministic 4-tuple total ordering key independent of OS worker scheduling.
/// `worker_chunk_order` identifies the deterministic origin chunk/batch (NOT thread ID).
pub const AccumulateKey = struct {
    system_idx: u32,
    worker_chunk_order: u64,
    local_seq: u32,
    target_entity: EntityHandle,

    pub fn lessThan(a: AccumulateKey, b: AccumulateKey) bool {
        if (a.system_idx != b.system_idx) return a.system_idx < b.system_idx;
        if (a.worker_chunk_order != b.worker_chunk_order) return a.worker_chunk_order < b.worker_chunk_order;
        if (a.local_seq != b.local_seq) return a.local_seq < b.local_seq;
        if (a.target_entity.index != b.target_entity.index) return a.target_entity.index < b.target_entity.index;
        return a.target_entity.generation < b.target_entity.generation;
    }
};

pub const AccumulateEntry = struct {
    key: AccumulateKey,
    comp_id: u32,
    field_idx: u16,
    sub_comp: u8 = 0,
    op: AccumulateOp,
    val_kind: AccumulateValueKind,
    val_bits: u64,
};

const AccSegment = struct {
    items: [ACC_SEGMENT_CAP]AccumulateEntry = undefined,
    len: usize = 0,
};

pub const AccumulateMergeStats = struct {
    recorded: usize = 0,
    applied: usize = 0,
    rejected_stale: usize = 0,
    rejected_invalid: usize = 0,
    shards_used: usize = 0,
    merge_tick: u64 = 0,
};

/// Lock-free, zero-atomic per-worker segmented delta buffer retaining capacity across waves.
pub const WorkerAccumulateBuffer = struct {
    allocator: std.mem.Allocator,
    worker_idx: u16,
    segments: std.ArrayList(*AccSegment) = .empty,
    cur_seg: usize = 0,
    total_deltas: usize = 0,

    pub fn init(allocator: std.mem.Allocator, worker_idx: u16) EcsError!WorkerAccumulateBuffer {
        var self = WorkerAccumulateBuffer{
            .allocator = allocator,
            .worker_idx = worker_idx,
        };
        errdefer self.deinit();
        const seg = allocator.create(AccSegment) catch return error.OutOfMemory;
        seg.* = .{};
        self.segments.append(allocator, seg) catch {
            allocator.destroy(seg);
            return error.OutOfMemory;
        };
        return self;
    }

    pub fn deinit(self: *WorkerAccumulateBuffer) void {
        for (self.segments.items) |s| self.allocator.destroy(s);
        self.segments.deinit(self.allocator);
    }

    pub fn reset(self: *WorkerAccumulateBuffer) void {
        for (self.segments.items) |s| s.len = 0;
        self.cur_seg = 0;
        self.total_deltas = 0;
    }

    pub fn push(self: *WorkerAccumulateBuffer, entry: AccumulateEntry) EcsError!void {
        while (self.cur_seg < self.segments.items.len) {
            const seg = self.segments.items[self.cur_seg];
            if (seg.len < ACC_SEGMENT_CAP) {
                seg.items[seg.len] = entry;
                seg.len += 1;
                self.total_deltas += 1;
                return;
            }
            self.cur_seg += 1;
        }
        const seg = self.allocator.create(AccSegment) catch return error.OutOfMemory;
        seg.* = .{};
        seg.items[0] = entry;
        seg.len = 1;
        self.segments.append(self.allocator, seg) catch {
            self.allocator.destroy(seg);
            return error.OutOfMemory;
        };
        self.cur_seg = self.segments.items.len - 1;
        self.total_deltas += 1;
    }

    pub inline fn recordF32(
        self: *WorkerAccumulateBuffer,
        key: AccumulateKey,
        comp_id: u32,
        field_idx: u16,
        op: AccumulateOp,
        val: f32,
    ) EcsError!void {
        return self.push(.{
            .key = key,
            .comp_id = comp_id,
            .field_idx = field_idx,
            .op = op,
            .val_kind = .f32,
            .val_bits = @as(u32, @bitCast(val)),
        });
    }

    pub inline fn recordF64(
        self: *WorkerAccumulateBuffer,
        key: AccumulateKey,
        comp_id: u32,
        field_idx: u16,
        op: AccumulateOp,
        val: f64,
    ) EcsError!void {
        return self.push(.{
            .key = key,
            .comp_id = comp_id,
            .field_idx = field_idx,
            .op = op,
            .val_kind = .f64,
            .val_bits = @bitCast(val),
        });
    }

    pub inline fn recordI32(
        self: *WorkerAccumulateBuffer,
        key: AccumulateKey,
        comp_id: u32,
        field_idx: u16,
        op: AccumulateOp,
        val: i32,
    ) EcsError!void {
        return self.push(.{
            .key = key,
            .comp_id = comp_id,
            .field_idx = field_idx,
            .op = op,
            .val_kind = .i32,
            .val_bits = @as(u32, @bitCast(val)),
        });
    }

    pub inline fn recordU32(
        self: *WorkerAccumulateBuffer,
        key: AccumulateKey,
        comp_id: u32,
        field_idx: u16,
        op: AccumulateOp,
        val: u32,
    ) EcsError!void {
        return self.push(.{
            .key = key,
            .comp_id = comp_id,
            .field_idx = field_idx,
            .op = op,
            .val_kind = .u32,
            .val_bits = val,
        });
    }

    pub inline fn recordI64(
        self: *WorkerAccumulateBuffer,
        key: AccumulateKey,
        comp_id: u32,
        field_idx: u16,
        op: AccumulateOp,
        val: i64,
    ) EcsError!void {
        return self.push(.{
            .key = key,
            .comp_id = comp_id,
            .field_idx = field_idx,
            .op = op,
            .val_kind = .i64,
            .val_bits = @bitCast(val),
        });
    }

    pub inline fn recordU64(
        self: *WorkerAccumulateBuffer,
        key: AccumulateKey,
        comp_id: u32,
        field_idx: u16,
        op: AccumulateOp,
        val: u64,
    ) EcsError!void {
        return self.push(.{
            .key = key,
            .comp_id = comp_id,
            .field_idx = field_idx,
            .op = op,
            .val_kind = .u64,
            .val_bits = val,
        });
    }

    pub inline fn recordI8(self: *WorkerAccumulateBuffer, key: AccumulateKey, comp_id: u32, field_idx: u16, op: AccumulateOp, val: i8) EcsError!void {
        return self.push(.{ .key = key, .comp_id = comp_id, .field_idx = field_idx, .op = op, .val_kind = .i8, .val_bits = @as(u8, @bitCast(val)) });
    }

    pub inline fn recordU8(self: *WorkerAccumulateBuffer, key: AccumulateKey, comp_id: u32, field_idx: u16, op: AccumulateOp, val: u8) EcsError!void {
        return self.push(.{ .key = key, .comp_id = comp_id, .field_idx = field_idx, .op = op, .val_kind = .u8, .val_bits = val });
    }

    pub inline fn recordI16(self: *WorkerAccumulateBuffer, key: AccumulateKey, comp_id: u32, field_idx: u16, op: AccumulateOp, val: i16) EcsError!void {
        return self.push(.{ .key = key, .comp_id = comp_id, .field_idx = field_idx, .op = op, .val_kind = .i16, .val_bits = @as(u16, @bitCast(val)) });
    }

    pub inline fn recordU16(self: *WorkerAccumulateBuffer, key: AccumulateKey, comp_id: u32, field_idx: u16, op: AccumulateOp, val: u16) EcsError!void {
        return self.push(.{ .key = key, .comp_id = comp_id, .field_idx = field_idx, .op = op, .val_kind = .u16, .val_bits = val });
    }
};

/// Task-local recorder bound to the active worker's exclusive buffer and deterministic chunk origin.
pub const ChunkAccumulateRecorder = struct {
    buf: *WorkerAccumulateBuffer,
    system_idx: u32,
    worker_chunk_order: u64,
    local_seq: u32 = 0,

    fn nextKey(self: *ChunkAccumulateRecorder, target: EntityHandle) AccumulateKey {
        const seq = self.local_seq;
        self.local_seq +%= 1;
        return .{
            .system_idx = self.system_idx,
            .worker_chunk_order = self.worker_chunk_order,
            .local_seq = seq,
            .target_entity = target,
        };
    }

    pub fn emitF32(self: *ChunkAccumulateRecorder, target: EntityHandle, comp_id: u32, field_idx: u16, op: AccumulateOp, delta: f32) EcsError!void {
        return self.buf.recordF32(self.nextKey(target), comp_id, field_idx, op, delta);
    }

    pub fn emitF64(self: *ChunkAccumulateRecorder, target: EntityHandle, comp_id: u32, field_idx: u16, op: AccumulateOp, delta: f64) EcsError!void {
        return self.buf.recordF64(self.nextKey(target), comp_id, field_idx, op, delta);
    }

    pub fn emitI32(self: *ChunkAccumulateRecorder, target: EntityHandle, comp_id: u32, field_idx: u16, op: AccumulateOp, delta: i32) EcsError!void {
        return self.buf.recordI32(self.nextKey(target), comp_id, field_idx, op, delta);
    }

    pub fn emitU32(self: *ChunkAccumulateRecorder, target: EntityHandle, comp_id: u32, field_idx: u16, op: AccumulateOp, delta: u32) EcsError!void {
        return self.buf.recordU32(self.nextKey(target), comp_id, field_idx, op, delta);
    }

    pub fn emitI64(self: *ChunkAccumulateRecorder, target: EntityHandle, comp_id: u32, field_idx: u16, op: AccumulateOp, delta: i64) EcsError!void {
        return self.buf.recordI64(self.nextKey(target), comp_id, field_idx, op, delta);
    }

    pub fn emitU64(self: *ChunkAccumulateRecorder, target: EntityHandle, comp_id: u32, field_idx: u16, op: AccumulateOp, delta: u64) EcsError!void {
        return self.buf.recordU64(self.nextKey(target), comp_id, field_idx, op, delta);
    }

    pub fn emitI8(self: *ChunkAccumulateRecorder, target: EntityHandle, comp_id: u32, field_idx: u16, op: AccumulateOp, delta: i8) EcsError!void {
        return self.buf.recordI8(self.nextKey(target), comp_id, field_idx, op, delta);
    }

    pub fn emitU8(self: *ChunkAccumulateRecorder, target: EntityHandle, comp_id: u32, field_idx: u16, op: AccumulateOp, delta: u8) EcsError!void {
        return self.buf.recordU8(self.nextKey(target), comp_id, field_idx, op, delta);
    }

    pub fn emitI16(self: *ChunkAccumulateRecorder, target: EntityHandle, comp_id: u32, field_idx: u16, op: AccumulateOp, delta: i16) EcsError!void {
        return self.buf.recordI16(self.nextKey(target), comp_id, field_idx, op, delta);
    }

    pub fn emitU16(self: *ChunkAccumulateRecorder, target: EntityHandle, comp_id: u32, field_idx: u16, op: AccumulateOp, delta: u16) EcsError!void {
        return self.buf.recordU16(self.nextKey(target), comp_id, field_idx, op, delta);
    }
};

const PaddedAccWorker = struct {
    inner: WorkerAccumulateBuffer align(64),
};

inline fn canonF32(v: f32) f32 {
    @setFloatMode(.strict);
    if (std.math.isNan(v)) return @bitCast(values.CANON_NAN_F32_BITS);
    return v;
}

inline fn canonF64(v: f64) f64 {
    @setFloatMode(.strict);
    if (std.math.isNan(v)) return @bitCast(values.CANON_NAN_F64_BITS);
    return v;
}

fn applyF32Op(cur: f32, delta: f32, op: AccumulateOp) ?f32 {
    @setFloatMode(.strict);
    const out: f32 = switch (op) {
        .add => cur + delta,
        .sub => cur - delta,
        .mul => cur * delta,
        .min => if (std.math.isNan(cur) or std.math.isNan(delta)) @bitCast(values.CANON_NAN_F32_BITS) else if (delta < cur) delta else cur,
        .max => if (std.math.isNan(cur) or std.math.isNan(delta)) @bitCast(values.CANON_NAN_F32_BITS) else if (delta > cur) delta else cur,
        .and_op, .or_op, .xor_op => return null,
    };
    return canonF32(out);
}

fn applyF64Op(cur: f64, delta: f64, op: AccumulateOp) ?f64 {
    @setFloatMode(.strict);
    const out: f64 = switch (op) {
        .add => cur + delta,
        .sub => cur - delta,
        .mul => cur * delta,
        .min => if (std.math.isNan(cur) or std.math.isNan(delta)) @bitCast(values.CANON_NAN_F64_BITS) else if (delta < cur) delta else cur,
        .max => if (std.math.isNan(cur) or std.math.isNan(delta)) @bitCast(values.CANON_NAN_F64_BITS) else if (delta > cur) delta else cur,
        .and_op, .or_op, .xor_op => return null,
    };
    return canonF64(out);
}

fn applyIntOp(comptime T: type, cur: T, delta: T, op: AccumulateOp) T {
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

const ApplyEntryOutcome = enum { applied, stale, invalid };

fn applyEntryToColumn(world: *DynamicEcsWorld, entry: *const AccumulateEntry, merge_tick: u64) EcsError!ApplyEntryOutcome {
    const h = entry.key.target_entity;
    if (h.index >= world.records.items.len) return .stale;
    const rec = world.records.items[h.index];
    if (!rec.alive or rec.generation != h.generation) return .stale;
    if (rec.arch_idx >= world.archetypes.items.len) return .invalid;
    const arch = &world.archetypes.items[rec.arch_idx];
    if (rec.chunk_idx >= arch.chunks.items.len) return .invalid;
    const chunk = arch.chunks.items[rec.chunk_idx];
    const col_idx = chunk.findColumnIndex(entry.comp_id) orelse return .invalid;
    const col: *DynamicColumn = &chunk.columns[col_idx];
    if (entry.field_idx >= col.field_specs.len) return .invalid;
    const spec = col.field_specs[entry.field_idx];
    const row: usize = rec.row;

    // Validate field kind, sub-component lane, and operator BEFORE detaching CoW or mutating column.
    switch (spec.kind) {
        .f32 => {
            if (entry.sub_comp != 0 or entry.val_kind != .f32) return .invalid;
            if (entry.op == .and_op or entry.op == .or_op or entry.op == .xor_op) return .invalid;
        },
        .f64 => {
            if (entry.sub_comp != 0 or entry.val_kind != .f64) return .invalid;
            if (entry.op == .and_op or entry.op == .or_op or entry.op == .xor_op) return .invalid;
        },
        .i32 => if (entry.sub_comp != 0 or entry.val_kind != .i32) return .invalid,
        .u32 => if (entry.sub_comp != 0 or entry.val_kind != .u32) return .invalid,
        .i64 => if (entry.sub_comp != 0 or entry.val_kind != .i64) return .invalid,
        .u64 => if (entry.sub_comp != 0 or entry.val_kind != .u64) return .invalid,
        .i8 => if (entry.sub_comp != 0 or entry.val_kind != .i8) return .invalid,
        .u8 => if (entry.sub_comp != 0 or entry.val_kind != .u8) return .invalid,
        .i16 => if (entry.sub_comp != 0 or entry.val_kind != .i16) return .invalid,
        .u16 => if (entry.sub_comp != 0 or entry.val_kind != .u16) return .invalid,
        .fixed_blob => {
            if (entry.val_kind != .f32) return .invalid;
            if (spec.byte_size < 8 or spec.byte_size > 16 or (spec.byte_size % 4) != 0) return .invalid;
            if (entry.sub_comp >= spec.byte_size / 4) return .invalid;
            if (entry.op == .and_op or entry.op == .or_op or entry.op == .xor_op) return .invalid;
        },
        else => return .invalid,
    }

    // Detach any active SnapshotRing CoW snapshot before mutating SoA field_buffers, AoS col.data, or tick.
    try world.notifyColWrite(chunk, col_idx);
    const fb = col.field_buffers[entry.field_idx];

    switch (spec.kind) {
        .f32 => {
            const cur = std.mem.readInt(u32, fb[row * 4 ..][0..4], .little);
            const cur_f: f32 = @bitCast(cur);
            const delta_f: f32 = @bitCast(@as(u32, @truncate(entry.val_bits)));
            const res = applyF32Op(cur_f, delta_f, entry.op) orelse return .invalid;
            std.mem.writeInt(u32, fb[row * 4 ..][0..4], @bitCast(res), .little);
        },
        .f64 => {
            const cur = std.mem.readInt(u64, fb[row * 8 ..][0..8], .little);
            const cur_f: f64 = @bitCast(cur);
            const delta_f: f64 = @bitCast(entry.val_bits);
            const res = applyF64Op(cur_f, delta_f, entry.op) orelse return .invalid;
            std.mem.writeInt(u64, fb[row * 8 ..][0..8], @bitCast(res), .little);
        },
        .i32 => {
            const cur = std.mem.readInt(i32, fb[row * 4 ..][0..4], .little);
            const delta: i32 = @bitCast(@as(u32, @truncate(entry.val_bits)));
            std.mem.writeInt(i32, fb[row * 4 ..][0..4], applyIntOp(i32, cur, delta, entry.op), .little);
        },
        .u32 => {
            const cur = std.mem.readInt(u32, fb[row * 4 ..][0..4], .little);
            const delta: u32 = @truncate(entry.val_bits);
            std.mem.writeInt(u32, fb[row * 4 ..][0..4], applyIntOp(u32, cur, delta, entry.op), .little);
        },
        .i64 => {
            const cur = std.mem.readInt(i64, fb[row * 8 ..][0..8], .little);
            const delta: i64 = @bitCast(entry.val_bits);
            std.mem.writeInt(i64, fb[row * 8 ..][0..8], applyIntOp(i64, cur, delta, entry.op), .little);
        },
        .u64 => {
            const cur = std.mem.readInt(u64, fb[row * 8 ..][0..8], .little);
            std.mem.writeInt(u64, fb[row * 8 ..][0..8], applyIntOp(u64, cur, entry.val_bits, entry.op), .little);
        },
        .i8 => {
            const cur: i8 = @bitCast(fb[row]);
            const delta: i8 = @bitCast(@as(u8, @truncate(entry.val_bits)));
            fb[row] = @bitCast(applyIntOp(i8, cur, delta, entry.op));
        },
        .u8 => {
            const cur: u8 = fb[row];
            const delta: u8 = @truncate(entry.val_bits);
            fb[row] = applyIntOp(u8, cur, delta, entry.op);
        },
        .i16 => {
            const cur = std.mem.readInt(i16, fb[row * 2 ..][0..2], .little);
            const delta: i16 = @bitCast(@as(u16, @truncate(entry.val_bits)));
            std.mem.writeInt(i16, fb[row * 2 ..][0..2], applyIntOp(i16, cur, delta, entry.op), .little);
        },
        .u16 => {
            const cur = std.mem.readInt(u16, fb[row * 2 ..][0..2], .little);
            const delta: u16 = @truncate(entry.val_bits);
            std.mem.writeInt(u16, fb[row * 2 ..][0..2], applyIntOp(u16, cur, delta, entry.op), .little);
        },
        .fixed_blob => {
            const lane_off = row * spec.fieldColStride() + @as(usize, entry.sub_comp) * 4;
            const cur = std.mem.readInt(u32, fb[lane_off..][0..4], .little);
            const cur_f: f32 = @bitCast(cur);
            const delta_f: f32 = @bitCast(@as(u32, @truncate(entry.val_bits)));
            const res = applyF32Op(cur_f, delta_f, entry.op) orelse return .invalid;
            std.mem.writeInt(u32, fb[lane_off..][0..4], @bitCast(res), .little);
        },
        else => return .invalid,
    }
    col.syncRowToPacked(row);
    col.markChanged(merge_tick);
    return .applied;
}

fn lessThanEntryPtr(_: void, a: *const AccumulateEntry, b: *const AccumulateEntry) bool {
    return AccumulateKey.lessThan(a.key, b.key);
}

const AccSpinLock = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fn lock(self: *AccSpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *AccSpinLock) void {
        self.state.store(0, .release);
    }
};

/// Multi-worker lock-free `Accumulate<C>` queue merged deterministically at wave barriers
/// using entity-sharded sorting on `(system_idx, worker_chunk_order, local_seq, target_entity)`.
/// Dynamically allocates a dedicated cacheline-padded slot per unique worker ID up to `MAX_ACC_WORKERS`
/// (zero silent modulo aliasing across workers).
pub const WaveAccumulateQueue = struct {
    allocator: std.mem.Allocator,
    slots: [MAX_ACC_WORKERS]std.atomic.Value(?*PaddedAccWorker),
    slot_worker_ids: [MAX_ACC_WORKERS]usize,
    slot_count: std.atomic.Value(usize),
    slot_lock: AccSpinLock = .{},

    pub fn init(allocator: std.mem.Allocator, worker_count: usize) EcsError!WaveAccumulateQueue {
        const wc = @max(worker_count, 1);
        if (wc > MAX_ACC_WORKERS) return error.InvalidSchema;
        var self = WaveAccumulateQueue{
            .allocator = allocator,
            .slots = undefined,
            .slot_worker_ids = @splat(0),
            .slot_count = std.atomic.Value(usize).init(0),
        };
        for (&self.slots) |*s| s.* = std.atomic.Value(?*PaddedAccWorker).init(null);
        errdefer self.deinit();
        for (0..wc) |i| {
            const w = allocator.create(PaddedAccWorker) catch return error.OutOfMemory;
            w.inner = WorkerAccumulateBuffer.init(allocator, @intCast(i)) catch |err| {
                allocator.destroy(w);
                return err;
            };
            self.slot_worker_ids[i] = i;
            self.slots[i].store(w, .release);
            self.slot_count.store(i + 1, .release);
        }
        return self;
    }

    pub fn deinit(self: *WaveAccumulateQueue) void {
        const n = self.slot_count.load(.acquire);
        for (0..n) |i| {
            if (self.slots[i].load(.acquire)) |w| {
                w.inner.deinit();
                self.allocator.destroy(w);
                self.slots[i].store(null, .release);
            }
        }
        self.slot_count.store(0, .release);
    }

    pub fn reset(self: *WaveAccumulateQueue) void {
        const n = self.slot_count.load(.acquire);
        for (0..n) |i| {
            if (self.slots[i].load(.acquire)) |w| w.inner.reset();
        }
    }

    pub fn totalDeltaCount(self: *const WaveAccumulateQueue) usize {
        var total: usize = 0;
        const n = self.slot_count.load(.acquire);
        for (0..n) |i| {
            if (self.slots[i].load(.acquire)) |w| total += w.inner.total_deltas;
        }
        return total;
    }

    pub fn tryWorkerBuffer(self: *WaveAccumulateQueue, worker_idx: usize) EcsError!*WorkerAccumulateBuffer {
        // Fast path: preallocated direct slot when ID matches slot index.
        const n_fast = self.slot_count.load(.acquire);
        if (worker_idx < n_fast and self.slot_worker_ids[worker_idx] == worker_idx) {
            if (self.slots[worker_idx].load(.acquire)) |w| return &w.inner;
        }
        // Slow path: lookup or dynamically allocate a dedicated slot under spinlock (zero aliasing).
        self.slot_lock.lock();
        defer self.slot_lock.unlock();
        const cur = self.slot_count.load(.monotonic);
        for (0..cur) |i| {
            if (self.slot_worker_ids[i] == worker_idx) {
                return &self.slots[i].load(.monotonic).?.inner;
            }
        }
        if (cur >= MAX_ACC_WORKERS) return error.InvalidSchema;
        const w = self.allocator.create(PaddedAccWorker) catch return error.OutOfMemory;
        w.inner = WorkerAccumulateBuffer.init(self.allocator, @intCast(cur)) catch |err| {
            self.allocator.destroy(w);
            return err;
        };
        self.slot_worker_ids[cur] = worker_idx;
        self.slots[cur].store(w, .release);
        self.slot_count.store(cur + 1, .release);
        return &w.inner;
    }

    pub fn workerBuffer(self: *WaveAccumulateQueue, worker_idx: usize) *WorkerAccumulateBuffer {
        return self.tryWorkerBuffer(worker_idx) catch @panic("WaveAccumulateQueue exceeded MAX_ACC_WORKERS or OOM");
    }

    pub fn recorderForCurrentWorker(
        self: *WaveAccumulateQueue,
        system_idx: u32,
        worker_chunk_order: u64,
    ) ChunkAccumulateRecorder {
        return .{
            .buf = self.workerBuffer(pool_mod.currentWorkerId()),
            .system_idx = system_idx,
            .worker_chunk_order = worker_chunk_order,
            .local_seq = 0,
        };
    }

    /// Deterministically shard deltas by target entity index, sort each shard by
    /// `(system_idx, worker_chunk_order, local_seq, target_entity)`, apply strictly,
    /// advance `last_changed_tick`, and reset worker buffers retaining capacity.
    pub fn mergeDeterministic(
        self: *WaveAccumulateQueue,
        world: *DynamicEcsWorld,
        merge_tick_opt: ?u64,
        shard_count_opt: usize,
    ) EcsError!AccumulateMergeStats {
        defer self.reset();
        const total = self.totalDeltaCount();
        if (total == 0) return .{ .merge_tick = world.currentTick() };

        const num_shards = @max(@min(if (shard_count_opt == 0) DEFAULT_MERGE_SHARDS else shard_count_opt, total), 1);
        const shards = self.allocator.alloc(std.ArrayList(*const AccumulateEntry), num_shards) catch return error.OutOfMemory;
        for (shards) |*s| s.* = .empty;
        defer {
            for (shards) |*s| s.deinit(self.allocator);
            self.allocator.free(shards);
        }

        const slot_n = self.slot_count.load(.acquire);
        for (0..slot_n) |si| {
            const w = self.slots[si].load(.acquire) orelse continue;
            for (w.inner.segments.items) |seg| {
                for (seg.items[0..seg.len]) |*entry| {
                    const shard_idx: usize = @as(usize, entry.key.target_entity.index) % num_shards;
                    shards[shard_idx].append(self.allocator, entry) catch return error.OutOfMemory;
                }
            }
        }

        const merge_tick = merge_tick_opt orelse world.nextTick();
        var stats = AccumulateMergeStats{
            .recorded = total,
            .shards_used = num_shards,
            .merge_tick = merge_tick,
        };

        for (shards) |*shard| {
            if (shard.items.len == 0) continue;
            if (shard.items.len > 1) {
                std.mem.sort(*const AccumulateEntry, shard.items, {}, lessThanEntryPtr);
            }
            for (shard.items) |entry| {
                switch (try applyEntryToColumn(world, entry, merge_tick)) {
                    .applied => stats.applied += 1,
                    .stale => stats.rejected_stale += 1,
                    .invalid => stats.rejected_invalid += 1,
                }
            }
        }
        return stats;
    }
};

// ============================================================================
// Unit Tests: 1-Thread vs 16-Thread 60-Frame Bit-Exact `Accumulate<Health>`
// ============================================================================
fn runHealthAccumulationSim(
    allocator: std.mem.Allocator,
    worker_count: usize,
    deterministic: bool,
    entity_count: usize,
    frames: usize,
) !struct { hash: u64, tick: u64, changed_seen: usize } {
    @setFloatMode(.strict);
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const health_cid = try world.registerComponentSchema("Health", &.{
        .{ .name = "hp", .kind = .f32 },
        .{ .name = "shield", .kind = .i32 },
    });
    const m_health = DynamicEcsWorld.maskFor(health_cid);

    const entities = try allocator.alloc(EntityHandle, entity_count);
    defer allocator.free(entities);
    for (0..entity_count) |i| {
        entities[i] = try world.spawn(m_health);
        try world.setFieldF32(entities[i], health_cid, 0, 100.0 + @as(f32, @floatFromInt(i % 17)) * 0.25);
        try world.setFieldI32(entities[i], health_cid, 1, @intCast(50 + (i % 11)));
    }

    const pool = try PersistentThreadPool.createWithMode(allocator, worker_count, deterministic);
    defer pool.deinit();
    var queue = try WaveAccumulateQueue.init(allocator, worker_count);
    defer queue.deinit();

    var chunks: std.ArrayList(*storage.DynamicChunk) = .empty;
    defer chunks.deinit(allocator);
    try world.queryChunks(m_health, &chunks);

    // Track last_seen_tick to verify Changed<Health> observes barrier merges.
    var last_seen_tick: u64 = 0;
    var changed_seen: usize = 0;

    for (0..frames) |frame| {
        const TaskCtx = struct {
            chunks: []const *storage.DynamicChunk,
            entities: []const EntityHandle,
            queue: *WaveAccumulateQueue,
            health_cid: u32,
            frame: usize,
            fn run(c: @This(), task_idx: usize) !void {
                @setFloatMode(.strict);
                // Two parallel systems (sys 0 = damage, sys 1 = regen) over every chunk.
                const sys_idx: u32 = @intCast(task_idx / c.chunks.len);
                const chunk_pos: usize = task_idx % c.chunks.len;
                const ch = c.chunks[chunk_pos];
                var rec = c.queue.recorderForCurrentWorker(sys_idx, ch.chunk_id);
                for (0..ch.len) |row| {
                    const src_e = ch.entities[row];
                    // Emit cross-entity overlapping deltas so merge order matters for IEEE-754 f32!
                    const target_idx = (src_e.index + @as(u32, @intCast((c.frame * 7 + sys_idx * 13 + 3) % c.entities.len))) % @as(u32, @intCast(c.entities.len));
                    const target_e = c.entities[target_idx];
                    if (sys_idx == 0) {
                        const dmg: f32 = -(@as(f32, @floatFromInt((row % 9) + 1)) * 0.125 + @as(f32, @floatFromInt(c.frame % 5)) * 0.0625);
                        try rec.emitF32(target_e, c.health_cid, 0, .add, dmg);
                        try rec.emitI32(target_e, c.health_cid, 1, .sub, @intCast((row % 3) + 1));
                    } else {
                        const heal: f32 = @as(f32, @floatFromInt((row % 7) + 1)) * 0.10000000149;
                        try rec.emitF32(target_e, c.health_cid, 0, .add, heal);
                        try rec.emitI32(target_e, c.health_cid, 1, .add, @intCast((row % 5) + 1));
                    }
                    // Also self-target delta every 3rd row to amplify non-associative float interaction.
                    if (row % 3 == 0) {
                        const mul_f: f32 = if (sys_idx == 0) 0.99900001287 else 1.00100004673;
                        try rec.emitF32(src_e, c.health_cid, 0, .mul, mul_f);
                    }
                }
            }
        };
        const total_tasks = chunks.items.len * 2;
        _ = try pool.parallelFor(total_tasks, null, TaskCtx{
            .chunks = chunks.items,
            .entities = entities,
            .queue = &queue,
            .health_cid = health_cid,
            .frame = frame,
        }, TaskCtx.run);

        const stats = try queue.mergeDeterministic(&world, null, 16);
        try std.testing.expect(stats.applied > 0);
        try std.testing.expectEqual(@as(usize, 0), stats.rejected_stale);
        try std.testing.expectEqual(@as(usize, 0), stats.rejected_invalid);

        for (chunks.items) |ch| {
            const col = ch.findColumnConst(health_cid).?;
            if (col.last_changed_tick > last_seen_tick) changed_seen += 1;
        }
        last_seen_tick = world.currentTick();
    }

    return .{
        .hash = world.stateHash(),
        .tick = world.currentTick(),
        .changed_seen = changed_seen,
    };
}

test "Wave P4-4 Accumulate<Health>: 1-thread vs 16-thread bit-exact world.stateHash() after 60 frames + Changed<T>" {
    const allocator = std.testing.allocator;
    const r1 = try runHealthAccumulationSim(allocator, 1, true, 512, 60);
    const r16 = try runHealthAccumulationSim(allocator, 16, false, 512, 60);
    try std.testing.expectEqual(r1.hash, r16.hash);
    try std.testing.expectEqual(r1.tick, r16.tick);
    try std.testing.expect(r1.changed_seen > 0);
    try std.testing.expectEqual(r1.changed_seen, r16.changed_seen);
}

test "Wave P4-4 Accumulate<C>: ops (add/sub/mul/min/max/and/or/xor), stale entity skip, and canonical NaN" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const cid = try world.registerComponentSchema("Stats", &.{
        .{ .name = "val_f", .kind = .f32 },
        .{ .name = "bits_u", .kind = .u32 },
    });
    const m = DynamicEcsWorld.maskFor(cid);
    const e0 = try world.spawn(m);
    const e1 = try world.spawn(m);
    try world.setFieldF32(e0, cid, 0, 10.0);
    try world.setFieldU32(e0, cid, 1, 0b1010);
    try world.despawn(e1);

    var queue = try WaveAccumulateQueue.init(allocator, 4);
    defer queue.deinit();
    var r0 = queue.workerBuffer(0);
    var r3 = queue.workerBuffer(3);

    // Emit out-of-order across worker buffers: system 1 queued on worker 0, system 0 queued on worker 3!
    try r0.recordF32(.{ .system_idx = 1, .worker_chunk_order = 1, .local_seq = 0, .target_entity = e0 }, cid, 0, .max, 18.0);
    try r3.recordF32(.{ .system_idx = 0, .worker_chunk_order = 0, .local_seq = 0, .target_entity = e0 }, cid, 0, .add, 5.0);
    try r3.recordF32(.{ .system_idx = 0, .worker_chunk_order = 0, .local_seq = 1, .target_entity = e0 }, cid, 0, .min, 12.0);
    try r0.recordU32(.{ .system_idx = 0, .worker_chunk_order = 2, .local_seq = 0, .target_entity = e0 }, cid, 1, .or_op, 0b0101);
    try r0.recordU32(.{ .system_idx = 0, .worker_chunk_order = 2, .local_seq = 1, .target_entity = e0 }, cid, 1, .and_op, 0b1100);
    try r0.recordU32(.{ .system_idx = 0, .worker_chunk_order = 2, .local_seq = 2, .target_entity = e0 }, cid, 1, .xor_op, 0b0110);
    try r0.recordF32(.{ .system_idx = 2, .worker_chunk_order = 0, .local_seq = 0, .target_entity = e1 }, cid, 0, .add, 99.0);

    const st = try queue.mergeDeterministic(&world, null, 4);
    try std.testing.expectEqual(@as(usize, 6), st.applied);
    try std.testing.expectEqual(@as(usize, 1), st.rejected_stale);
    try std.testing.expectEqual(@as(f32, 18.0), try world.getFieldF32(e0, cid, 0));
    try std.testing.expectEqual(@as(u32, 0b1010), try world.getFieldU32(e0, cid, 1));
    try std.testing.expectEqual(world.currentTick(), st.merge_tick);
}

test "RF-P4 Accumulate: CoW SnapshotRing preservation, >16 workers zero aliasing, and Vec3f sub_comp" {
    const allocator = std.testing.allocator;
    const cow = @import("world-snapshot-cow.zig");
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const cid = try world.registerComponentSchema("Body", &.{
        .{ .name = "vel", .kind = .fixed_blob, .byte_size = 12, .align_bytes = 4 },
        .{ .name = "hp", .kind = .f32 },
    });
    const m = DynamicEcsWorld.maskFor(cid);
    const e0 = try world.spawn(m);
    var v0: [12]u8 = @splat(0);
    std.mem.writeInt(u32, v0[0..4], @bitCast(@as(f32, 1.0)), .little);
    std.mem.writeInt(u32, v0[4..8], @bitCast(@as(f32, 2.0)), .little);
    std.mem.writeInt(u32, v0[8..12], @bitCast(@as(f32, 3.0)), .little);
    try world.setFieldValue(e0, cid, 0, .{ .fixed_blob = &v0 });
    try world.setFieldF32(e0, cid, 1, 50.0);

    var ring = try cow.SnapshotRing.init(allocator, 8);
    defer ring.deinitWithWorld(&world);
    const hash_before = cow.worldStateHash(&world);
    try ring.snapshot(&world, 1);

    // Worker pool init with 16 slots, but emit from worker IDs 0, 16, 17, 32, 200 -> zero aliasing!
    var queue = try WaveAccumulateQueue.init(allocator, 16);
    defer queue.deinit();
    const b0 = try queue.tryWorkerBuffer(0);
    const b16 = try queue.tryWorkerBuffer(16);
    const b17 = try queue.tryWorkerBuffer(17);
    const b32 = try queue.tryWorkerBuffer(32);
    const b200 = try queue.tryWorkerBuffer(200);
    try std.testing.expect(b0 != b16 and b16 != b17 and b16 != b32 and b32 != b200);

    try b0.recordF32(.{ .system_idx = 0, .worker_chunk_order = 0, .local_seq = 0, .target_entity = e0 }, cid, 1, .add, 10.0);
    try b16.recordF32(.{ .system_idx = 0, .worker_chunk_order = 1, .local_seq = 0, .target_entity = e0 }, cid, 1, .add, 20.0);
    try b17.push(.{
        .key = .{ .system_idx = 0, .worker_chunk_order = 2, .local_seq = 0, .target_entity = e0 },
        .comp_id = cid,
        .field_idx = 0,
        .sub_comp = 2, // vel.z
        .op = .add,
        .val_kind = .f32,
        .val_bits = @as(u32, @bitCast(@as(f32, 4.5))),
    });
    try b32.push(.{
        .key = .{ .system_idx = 0, .worker_chunk_order = 3, .local_seq = 0, .target_entity = e0 },
        .comp_id = cid,
        .field_idx = 0,
        .sub_comp = 3, // out-of-range lane for 12B Vec3f -> rejected invalid
        .op = .add,
        .val_kind = .f32,
        .val_bits = @as(u32, @bitCast(@as(f32, 9.0))),
    });

    const st = try queue.mergeDeterministic(&world, null, 4);
    try std.testing.expectEqual(@as(usize, 3), st.applied);
    try std.testing.expectEqual(@as(usize, 1), st.rejected_invalid);
    try std.testing.expectEqual(@as(f32, 80.0), try world.getFieldF32(e0, cid, 1));
    const v_after = (try world.getFieldValue(e0, cid, 0)).fixed_blob;
    try std.testing.expectEqual(@as(f32, 1.0), @as(f32, @bitCast(std.mem.readInt(u32, v_after[0..4], .little))));
    try std.testing.expectEqual(@as(f32, 7.5), @as(f32, @bitCast(std.mem.readInt(u32, v_after[8..12], .little))));

    // Restoring SnapshotRing tick 1 MUST recover bit-exact pre-merge state!
    try ring.restore(&world, 1);
    try std.testing.expectEqual(hash_before, cow.worldStateHash(&world));
    try std.testing.expectEqual(@as(f32, 50.0), try world.getFieldF32(e0, cid, 1));
    const v_restored = (try world.getFieldValue(e0, cid, 0)).fixed_blob;
    try std.testing.expectEqualSlices(u8, &v0, v_restored);
}
