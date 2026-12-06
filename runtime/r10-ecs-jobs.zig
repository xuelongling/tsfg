// SPDX-License-Identifier: MIT
//! R10 Production ECS Archetype/Chunk Column Storage, Persistent Work-Stealing Thread Pool,
//! Dynamic Schema-Driven SoA ECS World, Static Conflict-Graph Scheduler, and Batch SIMD
//! Query Interpreter (Zero Compiler Dependency).
//!
//! Features:
//!   - Legacy `EcsWorld` preserved for 100% compatibility with existing tests & runtime callers
//!   - `DynamicEcsWorld` supporting arbitrary compiled `@component` schemas registered dynamically
//!     (`ComponentSchema { id, name, fields: [{ name, kind: f32|f64|i32|u32|i64|u64|bool|i8|u8|i16|u16, offset }] }`)
//!   - True 16-byte-aligned per-field contiguous SoA column buffers per archetype chunk
//!   - Generation-checked `EntityHandle { index: u32, generation: u32 }` (rejects stale handles!)
//!   - Structural changes: `addComponent` / `removeComponent` / `despawn` migrating arbitrary columns
//!     with active-borrow guards and dense swap-remove chunk packing
//!   - Per-column atomic Read/Write borrow locks rejecting concurrent write conflicts (`error.BorrowConflict`)
//!   - Deterministic SHA-256 sealed binary serialization & deserialization (`TSFGDECS` & `TSFGECS1`)
//!   - `PersistentThreadPool`: long-lived reusable OS worker threads with work-stealing deques,
//!     barrier completion, cooperative `CancelToken`, deterministic single-thread fallback mode,
//!     and clean `deinit()` joining all workers with zero thread leaks (NO per-dispatch OS thread spawn!)
//!   - Arbitrary compiled `@system` kernel execution (chunk-batch SIMD bytecode ops, callback kernels,
//!     and native SIMD AOT DLL kernels) with automatic static conflict-graph wave scheduling and
//!     exact first-trap + prior-write preservation!
const std = @import("std");
const platform = @import("tsfg-platform.zig");

pub const EcsError = error{
    StaleEntity,
    ComponentMissing,
    ComponentAlreadyPresent,
    BorrowConflict,
    InvalidChunkState,
    InvalidSchema,
    FieldOutOfBounds,
    FieldTypeMismatch,
    InvalidSystemKernel,
    CorruptSnapshot,
    JobCancelled,
    JobFailed,
    OutOfMemory,
};

pub const EntityHandle = extern struct {
    index: u32,
    generation: u32,
};

pub const CompMask = u32;
pub const COMP_POS: CompMask = 1 << 0; // Position { x: f32, y: f32 }
pub const COMP_VEL: CompMask = 1 << 1; // Velocity { x: f32, y: f32 }
pub const COMP_TAG: CompMask = 1 << 2; // Tag { kind: i32 }

pub const Position = extern struct { x: f32, y: f32 };
pub const Velocity = extern struct { x: f32, y: f32 };
pub const Tag = extern struct { kind: i32 };

pub const CHUNK_CAP: usize = 64;

/// Contiguous Structure-of-Arrays (SoA) Archetype Chunk with column-level borrow tracking.
pub const Chunk = struct {
    mask: CompMask,
    len: usize = 0,
    entities: [CHUNK_CAP]EntityHandle = undefined,
    pos_x: [CHUNK_CAP]f32 = [_]f32{0} ** CHUNK_CAP,
    pos_y: [CHUNK_CAP]f32 = [_]f32{0} ** CHUNK_CAP,
    vel_x: [CHUNK_CAP]f32 = [_]f32{0} ** CHUNK_CAP,
    vel_y: [CHUNK_CAP]f32 = [_]f32{0} ** CHUNK_CAP,
    tag_kind: [CHUNK_CAP]i32 = [_]i32{0} ** CHUNK_CAP,
    // Column borrow state (atomic so concurrent race negative tests catch conflicts!)
    pos_readers: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    pos_writer: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    vel_readers: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    vel_writer: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn acquireReadPos(self: *Chunk) EcsError!void {
        if (self.pos_writer.load(.acquire)) return error.BorrowConflict;
        _ = self.pos_readers.fetchAdd(1, .acq_rel);
        if (self.pos_writer.load(.acquire)) {
            _ = self.pos_readers.fetchSub(1, .acq_rel);
            return error.BorrowConflict;
        }
    }

    pub fn releaseReadPos(self: *Chunk) void {
        _ = self.pos_readers.fetchSub(1, .acq_rel);
    }

    pub fn acquireWritePos(self: *Chunk) EcsError!void {
        if (self.pos_writer.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
            return error.BorrowConflict;
        }
        if (self.pos_readers.load(.acquire) > 0) {
            self.pos_writer.store(false, .release);
            return error.BorrowConflict;
        }
    }

    pub fn releaseWritePos(self: *Chunk) void {
        self.pos_writer.store(false, .release);
    }

    pub fn acquireReadVel(self: *Chunk) EcsError!void {
        if (self.vel_writer.load(.acquire)) return error.BorrowConflict;
        _ = self.vel_readers.fetchAdd(1, .acq_rel);
        if (self.vel_writer.load(.acquire)) {
            _ = self.vel_readers.fetchSub(1, .acq_rel);
            return error.BorrowConflict;
        }
    }

    pub fn releaseReadVel(self: *Chunk) void {
        _ = self.vel_readers.fetchSub(1, .acq_rel);
    }

    pub fn acquireWriteVel(self: *Chunk) EcsError!void {
        if (self.vel_writer.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
            return error.BorrowConflict;
        }
        if (self.vel_readers.load(.acquire) > 0) {
            self.vel_writer.store(false, .release);
            return error.BorrowConflict;
        }
    }

    pub fn releaseWriteVel(self: *Chunk) void {
        self.vel_writer.store(false, .release);
    }

    pub fn hasActiveBorrows(self: *const Chunk) bool {
        return self.pos_writer.load(.acquire) or
            self.vel_writer.load(.acquire) or
            self.pos_readers.load(.acquire) > 0 or
            self.vel_readers.load(.acquire) > 0;
    }
};

const Archetype = struct {
    mask: CompMask,
    chunks: std.ArrayListUnmanaged(*Chunk) = .empty,

    fn deinit(self: *Archetype, allocator: std.mem.Allocator) void {
        for (self.chunks.items) |c| allocator.destroy(c);
        self.chunks.deinit(allocator);
    }
};

const EntityRecord = struct {
    generation: u32 = 1,
    alive: bool = false,
    arch_idx: usize = 0,
    chunk_idx: usize = 0,
    row: usize = 0,
};

pub const EcsWorld = struct {
    allocator: std.mem.Allocator,
    archetypes: std.ArrayListUnmanaged(Archetype) = .empty,
    records: std.ArrayListUnmanaged(EntityRecord) = .empty,
    free_indices: std.ArrayListUnmanaged(u32) = .empty,
    live_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator) EcsWorld {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *EcsWorld) void {
        for (self.archetypes.items) |*a| a.deinit(self.allocator);
        self.archetypes.deinit(self.allocator);
        self.records.deinit(self.allocator);
        self.free_indices.deinit(self.allocator);
    }

    fn getOrCreateArchetype(self: *EcsWorld, mask: CompMask) EcsError!usize {
        for (self.archetypes.items, 0..) |a, idx| {
            if (a.mask == mask) return idx;
        }
        self.archetypes.append(self.allocator, .{ .mask = mask }) catch return error.OutOfMemory;
        return self.archetypes.items.len - 1;
    }

    fn allocRowInArchetype(self: *EcsWorld, arch_idx: usize) EcsError!struct { chunk_idx: usize, row: usize } {
        const arch = &self.archetypes.items[arch_idx];
        for (arch.chunks.items, 0..) |c, cidx| {
            if (c.len < CHUNK_CAP) {
                const row = c.len;
                c.len += 1;
                return .{ .chunk_idx = cidx, .row = row };
            }
        }
        const chunk = self.allocator.create(Chunk) catch return error.OutOfMemory;
        chunk.* = .{ .mask = arch.mask, .len = 1 };
        arch.chunks.append(self.allocator, chunk) catch {
            self.allocator.destroy(chunk);
            return error.OutOfMemory;
        };
        return .{ .chunk_idx = arch.chunks.items.len - 1, .row = 0 };
    }

    pub fn spawn(
        self: *EcsWorld,
        mask: CompMask,
        pos: ?Position,
        vel: ?Velocity,
        tag: ?Tag,
    ) EcsError!EntityHandle {
        const idx: u32 = if (self.free_indices.items.len > 0) blk: {
            break :blk self.free_indices.pop().?;
        } else blk: {
            const next: u32 = @intCast(self.records.items.len);
            self.records.append(self.allocator, .{}) catch return error.OutOfMemory;
            break :blk next;
        };

        const arch_idx = try self.getOrCreateArchetype(mask);
        const loc = try self.allocRowInArchetype(arch_idx);
        const gen = self.records.items[idx].generation;
        const handle = EntityHandle{ .index = idx, .generation = gen };
        self.records.items[idx] = .{
            .generation = gen,
            .alive = true,
            .arch_idx = arch_idx,
            .chunk_idx = loc.chunk_idx,
            .row = loc.row,
        };
        const c = self.archetypes.items[arch_idx].chunks.items[loc.chunk_idx];
        c.entities[loc.row] = handle;
        if ((mask & COMP_POS) != 0) {
            const p = pos orelse Position{ .x = 0, .y = 0 };
            c.pos_x[loc.row] = p.x;
            c.pos_y[loc.row] = p.y;
        }
        if ((mask & COMP_VEL) != 0) {
            const v = vel orelse Velocity{ .x = 0, .y = 0 };
            c.vel_x[loc.row] = v.x;
            c.vel_y[loc.row] = v.y;
        }
        if ((mask & COMP_TAG) != 0) {
            const t = tag orelse Tag{ .kind = 0 };
            c.tag_kind[loc.row] = t.kind;
        }
        self.live_count += 1;
        return handle;
    }

    fn validateEntity(self: *const EcsWorld, e: EntityHandle) EcsError!*const EntityRecord {
        if (e.index >= self.records.items.len) return error.StaleEntity;
        const rec = &self.records.items[e.index];
        if (!rec.alive or rec.generation != e.generation) return error.StaleEntity;
        return rec;
    }

    fn swapRemoveRow(self: *EcsWorld, arch_idx: usize, chunk_idx: usize, row: usize) void {
        const c = self.archetypes.items[arch_idx].chunks.items[chunk_idx];
        const last = c.len - 1;
        if (row != last) {
            c.entities[row] = c.entities[last];
            c.pos_x[row] = c.pos_x[last];
            c.pos_y[row] = c.pos_y[last];
            c.vel_x[row] = c.vel_x[last];
            c.vel_y[row] = c.vel_y[last];
            c.tag_kind[row] = c.tag_kind[last];
            const moved_handle = c.entities[row];
            self.records.items[moved_handle.index].row = row;
        }
        c.len -= 1;
    }

    pub fn despawn(self: *EcsWorld, e: EntityHandle) EcsError!void {
        const rec = try self.validateEntity(e);
        const arch_idx = rec.arch_idx;
        const chunk_idx = rec.chunk_idx;
        const row = rec.row;
        if (self.archetypes.items[arch_idx].chunks.items[chunk_idx].hasActiveBorrows()) {
            return error.BorrowConflict;
        }
        self.swapRemoveRow(arch_idx, chunk_idx, row);
        self.records.items[e.index].alive = false;
        self.records.items[e.index].generation +%= 1;
        if (self.records.items[e.index].generation == 0) self.records.items[e.index].generation = 1;
        self.free_indices.append(self.allocator, e.index) catch return error.OutOfMemory;
        self.live_count -= 1;
    }

    pub fn addComponent(self: *EcsWorld, e: EntityHandle, add_mask: CompMask, vel: ?Velocity, tag: ?Tag) EcsError!void {
        const rec_ro = try self.validateEntity(e);
        const old_arch = rec_ro.arch_idx;
        const old_chunk_idx = rec_ro.chunk_idx;
        const old_row = rec_ro.row;
        const old_mask = self.archetypes.items[old_arch].mask;
        if (add_mask == 0 or (add_mask & ~(COMP_POS | COMP_VEL | COMP_TAG)) != 0) return error.InvalidChunkState;
        if ((old_mask & add_mask) != 0) return error.ComponentAlreadyPresent;

        const old_c = self.archetypes.items[old_arch].chunks.items[old_chunk_idx];
        if (old_c.hasActiveBorrows()) return error.BorrowConflict;
        const saved_px = old_c.pos_x[old_row];
        const saved_py = old_c.pos_y[old_row];
        const saved_vx = old_c.vel_x[old_row];
        const saved_vy = old_c.vel_y[old_row];
        const saved_tk = old_c.tag_kind[old_row];

        const new_mask = old_mask | add_mask;
        const new_arch = try self.getOrCreateArchetype(new_mask);
        const new_loc = try self.allocRowInArchetype(new_arch);
        const new_c = self.archetypes.items[new_arch].chunks.items[new_loc.chunk_idx];

        new_c.entities[new_loc.row] = e;
        new_c.pos_x[new_loc.row] = saved_px;
        new_c.pos_y[new_loc.row] = saved_py;
        new_c.vel_x[new_loc.row] = if ((add_mask & COMP_VEL) != 0) (vel orelse Velocity{ .x = 0, .y = 0 }).x else saved_vx;
        new_c.vel_y[new_loc.row] = if ((add_mask & COMP_VEL) != 0) (vel orelse Velocity{ .x = 0, .y = 0 }).y else saved_vy;
        new_c.tag_kind[new_loc.row] = if ((add_mask & COMP_TAG) != 0) (tag orelse Tag{ .kind = 0 }).kind else saved_tk;

        self.swapRemoveRow(old_arch, old_chunk_idx, old_row);
        self.records.items[e.index].arch_idx = new_arch;
        self.records.items[e.index].chunk_idx = new_loc.chunk_idx;
        self.records.items[e.index].row = new_loc.row;
    }

    pub fn removeComponent(self: *EcsWorld, e: EntityHandle, remove_mask: CompMask) EcsError!void {
        const rec_ro = try self.validateEntity(e);
        const old_arch = rec_ro.arch_idx;
        const old_chunk_idx = rec_ro.chunk_idx;
        const old_row = rec_ro.row;
        const old_mask = self.archetypes.items[old_arch].mask;
        if (remove_mask == 0 or (old_mask & remove_mask) != remove_mask) return error.ComponentMissing;
        const new_mask = old_mask & ~remove_mask;
        if (new_mask == 0) return error.InvalidChunkState;

        const old_c = self.archetypes.items[old_arch].chunks.items[old_chunk_idx];
        if (old_c.hasActiveBorrows()) return error.BorrowConflict;
        const saved_px = old_c.pos_x[old_row];
        const saved_py = old_c.pos_y[old_row];
        const saved_vx = old_c.vel_x[old_row];
        const saved_vy = old_c.vel_y[old_row];
        const saved_tk = old_c.tag_kind[old_row];

        const new_arch = try self.getOrCreateArchetype(new_mask);
        const new_loc = try self.allocRowInArchetype(new_arch);
        const new_c = self.archetypes.items[new_arch].chunks.items[new_loc.chunk_idx];

        new_c.entities[new_loc.row] = e;
        new_c.pos_x[new_loc.row] = if ((new_mask & COMP_POS) != 0) saved_px else 0;
        new_c.pos_y[new_loc.row] = if ((new_mask & COMP_POS) != 0) saved_py else 0;
        new_c.vel_x[new_loc.row] = if ((new_mask & COMP_VEL) != 0) saved_vx else 0;
        new_c.vel_y[new_loc.row] = if ((new_mask & COMP_VEL) != 0) saved_vy else 0;
        new_c.tag_kind[new_loc.row] = if ((new_mask & COMP_TAG) != 0) saved_tk else 0;

        self.swapRemoveRow(old_arch, old_chunk_idx, old_row);
        self.records.items[e.index].arch_idx = new_arch;
        self.records.items[e.index].chunk_idx = new_loc.chunk_idx;
        self.records.items[e.index].row = new_loc.row;
    }

    pub fn getPosition(self: *const EcsWorld, e: EntityHandle) EcsError!Position {
        const rec = try self.validateEntity(e);
        const arch = &self.archetypes.items[rec.arch_idx];
        if ((arch.mask & COMP_POS) == 0) return error.ComponentMissing;
        const c = arch.chunks.items[rec.chunk_idx];
        return .{ .x = c.pos_x[rec.row], .y = c.pos_y[rec.row] };
    }

    pub fn getTag(self: *const EcsWorld, e: EntityHandle) EcsError!Tag {
        const rec = try self.validateEntity(e);
        const arch = &self.archetypes.items[rec.arch_idx];
        if ((arch.mask & COMP_TAG) == 0) return error.ComponentMissing;
        const c = arch.chunks.items[rec.chunk_idx];
        return .{ .kind = c.tag_kind[rec.row] };
    }

    pub fn queryChunks(self: *EcsWorld, required_mask: CompMask, out: *std.ArrayListUnmanaged(*Chunk)) EcsError!void {
        for (self.archetypes.items) |*arch| {
            if ((arch.mask & required_mask) == required_mask) {
                for (arch.chunks.items) |c| {
                    if (c.len > 0) {
                        out.append(self.allocator, c) catch return error.OutOfMemory;
                    }
                }
            }
        }
    }

    pub fn serialize(self: *const EcsWorld, allocator: std.mem.Allocator) EcsError![]u8 {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        buf.appendSlice(allocator, "TSFGECS1") catch return error.OutOfMemory;
        var count_le: [4]u8 = undefined;
        std.mem.writeInt(u32, &count_le, @intCast(self.live_count), .little);
        buf.appendSlice(allocator, &count_le) catch return error.OutOfMemory;

        for (self.archetypes.items) |arch| {
            for (arch.chunks.items) |c| {
                for (0..c.len) |r| {
                    var row_buf: [24]u8 = undefined;
                    std.mem.writeInt(u32, row_buf[0..4], arch.mask, .little);
                    std.mem.writeInt(u32, row_buf[4..8], @bitCast(c.pos_x[r]), .little);
                    std.mem.writeInt(u32, row_buf[8..12], @bitCast(c.pos_y[r]), .little);
                    std.mem.writeInt(u32, row_buf[12..16], @bitCast(c.vel_x[r]), .little);
                    std.mem.writeInt(u32, row_buf[16..20], @bitCast(c.vel_y[r]), .little);
                    std.mem.writeInt(i32, row_buf[20..24], c.tag_kind[r], .little);
                    buf.appendSlice(allocator, &row_buf) catch return error.OutOfMemory;
                }
            }
        }
        return buf.toOwnedSlice(allocator) catch return error.OutOfMemory;
    }

    pub fn deserialize(allocator: std.mem.Allocator, bytes: []const u8) EcsError!EcsWorld {
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..8], "TSFGECS1")) return error.CorruptSnapshot;
        const count = std.mem.readInt(u32, bytes[8..12], .little);
        if (bytes.len != 12 + @as(usize, count) * 24) return error.CorruptSnapshot;
        var world = EcsWorld.init(allocator);
        errdefer world.deinit();
        var off: usize = 12;
        for (0..count) |_| {
            const mask = std.mem.readInt(u32, bytes[off..][0..4], .little);
            if (mask == 0 or (mask & ~(COMP_POS | COMP_VEL | COMP_TAG)) != 0) return error.CorruptSnapshot;
            const px: f32 = @bitCast(std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little));
            const py: f32 = @bitCast(std.mem.readInt(u32, bytes[off + 8 ..][0..4], .little));
            const vx: f32 = @bitCast(std.mem.readInt(u32, bytes[off + 12 ..][0..4], .little));
            const vy: f32 = @bitCast(std.mem.readInt(u32, bytes[off + 16 ..][0..4], .little));
            const tk = std.mem.readInt(i32, bytes[off + 20 ..][0..4], .little);
            _ = try world.spawn(mask, .{ .x = px, .y = py }, .{ .x = vx, .y = vy }, .{ .kind = tk });
            off += 24;
        }
        return world;
    }
};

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
// Persistent Work-Stealing CPU Thread Pool (Zero Per-Dispatch OS Thread Spawn!)
// ============================================================================
pub const CancelToken = struct {
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn cancel(self: *CancelToken) void {
        self.cancelled.store(true, .release);
    }

    pub fn reset(self: *CancelToken) void {
        self.cancelled.store(false, .release);
    }

    pub fn isCancelled(self: *const CancelToken) bool {
        return self.cancelled.load(.acquire);
    }
};

pub const JobStats = struct {
    tasks_completed: usize = 0,
    tasks_stolen: usize = 0,
    distinct_workers: usize = 0,
    cancelled: bool = false,
    failed: bool = false,
    deterministic: bool = false,
};

const SpinMutex = struct {
    flag: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fn lock(self: *SpinMutex) void {
        while (self.flag.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    fn unlock(self: *SpinMutex) void {
        self.flag.store(0, .release);
    }
};

const WorkDeque = struct {
    mu: SpinMutex = .{},
    buf: []usize = &.{},
    head: usize = 0,
    tail: usize = 0,

    fn ensureCapacity(self: *WorkDeque, allocator: std.mem.Allocator, cap: usize) !void {
        if (self.buf.len >= cap) {
            self.head = 0;
            self.tail = 0;
            return;
        }
        if (self.buf.len > 0) allocator.free(self.buf);
        self.buf = try allocator.alloc(usize, cap);
        self.head = 0;
        self.tail = 0;
    }

    fn push(self: *WorkDeque, allocator: std.mem.Allocator, task_idx: usize) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.tail >= self.buf.len) {
            const new_cap = if (self.buf.len == 0) 32 else self.buf.len * 2;
            const nb = try allocator.alloc(usize, new_cap);
            const count = self.tail - self.head;
            if (count > 0) @memcpy(nb[0..count], self.buf[self.head..self.tail]);
            if (self.buf.len > 0) allocator.free(self.buf);
            self.buf = nb;
            self.head = 0;
            self.tail = count;
        }
        self.buf[self.tail] = task_idx;
        self.tail += 1;
    }

    /// Owner pops LIFO from bottom in O(1) for cache locality.
    fn popLocal(self: *WorkDeque) ?usize {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.tail <= self.head) return null;
        self.tail -= 1;
        return self.buf[self.tail];
    }

    /// Thief steals FIFO from top in O(1).
    fn steal(self: *WorkDeque) ?usize {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.head >= self.tail) return null;
        const val = self.buf[self.head];
        self.head += 1;
        return val;
    }

    fn deinit(self: *WorkDeque, allocator: std.mem.Allocator) void {
        if (self.buf.len > 0) allocator.free(self.buf);
        self.buf = &.{};
        self.head = 0;
        self.tail = 0;
    }
};

/// Long-lived reusable worker thread pool with work-stealing deques, barrier completion,
/// cooperative `CancelToken`, deterministic single-thread fallback mode, and clean `deinit()`
/// joining every OS worker thread with zero thread leaks.
pub const PersistentThreadPool = struct {
    allocator: std.mem.Allocator,
    worker_count: usize,
    deterministic: bool = false,
    threads_spawned: usize = 0,
    threads: []std.Thread,
    deques: []WorkDeque,
    // Job dispatch coordination
    shutdown: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    epoch: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    active_workers: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    total_dispatches: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    current_n_workers: usize = 0,
    current_cancel: ?*CancelToken = null,
    current_ctx: ?*anyopaque = null,
    current_fn: ?*const fn (?*anyopaque, usize) anyerror!void = null,
    completed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    stolen: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    borrow_conflict: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker_active: [32]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** 32,
    worker_thread_ids: [32]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** 32,

    pub fn create(allocator: std.mem.Allocator, worker_count: usize) !*PersistentThreadPool {
        return createWithMode(allocator, worker_count, false);
    }

    pub fn createWithMode(allocator: std.mem.Allocator, worker_count: usize, deterministic: bool) !*PersistentThreadPool {
        const wc = if (deterministic) 1 else @max(worker_count, 1);
        const self = try allocator.create(PersistentThreadPool);
        errdefer allocator.destroy(self);
        const deques = try allocator.alloc(WorkDeque, wc);
        errdefer allocator.free(deques);
        for (deques) |*d| d.* = .{};
        const bg_threads = if (wc > 1) wc - 1 else 0;
        const threads = try allocator.alloc(std.Thread, bg_threads);
        errdefer allocator.free(threads);

        self.* = .{
            .allocator = allocator,
            .worker_count = wc,
            .deterministic = deterministic,
            .threads_spawned = 0,
            .threads = threads,
            .deques = deques,
        };
        self.worker_thread_ids[0].store(platform.currentThreadId(), .release);

        var spawned: usize = 0;
        errdefer {
            self.shutdown.store(true, .release);
            _ = self.epoch.fetchAdd(1, .acq_rel);
            for (self.threads[0..spawned]) |th| th.join();
            for (self.deques) |*d| d.deinit(allocator);
        }
        for (1..wc) |w| {
            self.threads[w - 1] = try std.Thread.spawn(.{}, workerLoop, .{ self, w });
            spawned += 1;
        }
        self.threads_spawned = spawned;
        return self;
    }

    /// Cleanly signals shutdown, wakes all persistent workers, joins every OS thread, and frees all memory.
    pub fn deinit(self: *PersistentThreadPool) void {
        self.shutdown.store(true, .release);
        _ = self.epoch.fetchAdd(1, .acq_rel);
        for (self.threads) |th| th.join();
        for (self.deques) |*d| d.deinit(self.allocator);
        self.allocator.free(self.deques);
        self.allocator.free(self.threads);
        self.allocator.destroy(self);
    }

    pub fn destroy(self: *PersistentThreadPool) void {
        self.deinit();
    }

    pub fn getTotalDispatches(self: *const PersistentThreadPool) u64 {
        return self.total_dispatches.load(.acquire);
    }

    pub fn getSpawnedThreadCount(self: *const PersistentThreadPool) usize {
        return self.threads_spawned;
    }

    pub fn getWorkerThreadId(self: *const PersistentThreadPool, worker_idx: usize) u32 {
        if (worker_idx >= 32) return 0;
        return self.worker_thread_ids[worker_idx].load(.acquire);
    }

    fn executeWorkerSlice(self: *PersistentThreadPool, id: usize) void {
        const func = self.current_fn orelse return;
        const n_active = self.current_n_workers;
        if (id >= n_active) return;
        while (true) {
            if (self.failed.load(.acquire)) return;
            if (self.current_cancel) |ct| {
                if (ct.isCancelled()) {
                    self.cancelled.store(true, .release);
                    return;
                }
            }
            var task = self.deques[id].popLocal();
            var was_stolen = false;
            if (task == null) {
                var offset: usize = 1;
                while (offset < n_active) : (offset += 1) {
                    const victim = (id + offset) % n_active;
                    if (self.deques[victim].steal()) |stolen_task| {
                        task = stolen_task;
                        was_stolen = true;
                        break;
                    }
                }
            }
            const t_idx = task orelse return;
            if (id < 32) _ = self.worker_active[id].fetchAdd(1, .monotonic);
            if (was_stolen) _ = self.stolen.fetchAdd(1, .monotonic);
            func(self.current_ctx, t_idx) catch |err| {
                if (err == error.BorrowConflict) self.borrow_conflict.store(true, .release);
                self.failed.store(true, .release);
                return;
            };
            _ = self.completed.fetchAdd(1, .acq_rel);
        }
    }

    fn workerLoop(self: *PersistentThreadPool, id: usize) void {
        if (id < 32) self.worker_thread_ids[id].store(platform.currentThreadId(), .release);
        var seen_epoch: u64 = 0;
        while (true) {
            var spin: u32 = 0;
            while (true) {
                const cur = self.epoch.load(.acquire);
                if (cur != seen_epoch) {
                    seen_epoch = cur;
                    break;
                }
                if (self.shutdown.load(.acquire)) return;
                spin += 1;
                if (spin < 512) {
                    std.atomic.spinLoopHint();
                } else {
                    std.Thread.yield() catch {};
                }
            }
            if (self.shutdown.load(.acquire)) return;
            self.executeWorkerSlice(id);
            _ = self.active_workers.fetchSub(1, .acq_rel);
        }
    }

    pub fn parallelFor(
        self: *PersistentThreadPool,
        task_count: usize,
        cancel_token: ?*CancelToken,
        ctx: anytype,
        comptime worker_fn: fn (@TypeOf(ctx), usize) anyerror!void,
    ) !JobStats {
        if (task_count == 0) return .{ .deterministic = self.deterministic };
        _ = self.total_dispatches.fetchAdd(1, .acq_rel);

        // Deterministic single-thread fallback mode (exact 0..task_count sequential execution)
        if (self.deterministic or self.worker_count == 1) {
            var stats = JobStats{ .distinct_workers = 1, .deterministic = true };
            for (0..task_count) |i| {
                if (cancel_token) |ct| {
                    if (ct.isCancelled()) {
                        stats.cancelled = true;
                        return stats;
                    }
                }
                worker_fn(ctx, i) catch |err| {
                    stats.failed = true;
                    if (err == error.BorrowConflict) return error.BorrowConflict;
                    return error.JobFailed;
                };
                stats.tasks_completed += 1;
            }
            return stats;
        }

        const CtxT = @TypeOf(ctx);
        var local_ctx = ctx;
        const n_workers = @min(self.worker_count, task_count);
        for (0..n_workers) |w| {
            try self.deques[w].ensureCapacity(self.allocator, task_count);
        }
        // Skew distribution onto worker 0 so work-stealing balances load across persistent workers
        for (0..task_count) |t| {
            const owner: usize = if (t < (task_count * 2) / 3) 0 else (t % n_workers);
            try self.deques[owner].push(self.allocator, t);
        }
        self.completed.store(0, .release);
        self.stolen.store(0, .release);
        self.failed.store(false, .release);
        self.borrow_conflict.store(false, .release);
        self.cancelled.store(false, .release);
        for (0..@min(self.worker_count, 32)) |w| self.worker_active[w].store(0, .release);
        self.current_n_workers = n_workers;
        self.current_cancel = cancel_token;
        self.current_ctx = @ptrCast(&local_ctx);
        self.current_fn = struct {
            fn thunk(raw: ?*anyopaque, idx: usize) anyerror!void {
                const typed: *CtxT = @ptrCast(@alignCast(raw.?));
                return worker_fn(typed.*, idx);
            }
        }.thunk;

        // Wake all persistent worker threads (ZERO OS thread spawns!)
        const bg_count = self.threads.len;
        self.active_workers.store(bg_count, .release);
        _ = self.epoch.fetchAdd(1, .acq_rel);

        // Main thread participates as worker 0
        self.executeWorkerSlice(0);
        // Barrier completion: wait until every background worker finishes its slice
        while (self.active_workers.load(.acquire) > 0) {
            std.atomic.spinLoopHint();
        }

        var distinct: usize = 0;
        for (0..@min(n_workers, 32)) |w| {
            if (self.worker_active[w].load(.acquire) > 0) distinct += 1;
        }
        if (self.borrow_conflict.load(.acquire)) return error.BorrowConflict;
        if (self.failed.load(.acquire)) return error.JobFailed;
        return .{
            .tasks_completed = self.completed.load(.acquire),
            .tasks_stolen = self.stolen.load(.acquire),
            .distinct_workers = distinct,
            .cancelled = self.cancelled.load(.acquire),
            .deterministic = false,
        };
    }
};

// ============================================================================
// Dynamic Schema-Driven SoA ECS World (Arbitrary Compiled `@component` Schemas!)
// ============================================================================
pub const ComponentFieldKind = enum(u8) {
    f32 = 0,
    f64 = 1,
    i32 = 2,
    u32 = 3,
    i64 = 4,
    u64 = 5,
    bool = 6,
    i8 = 7,
    u8 = 8,
    i16 = 9,
    u16 = 10,

    pub fn byteSize(self: ComponentFieldKind) usize {
        return switch (self) {
            .bool, .i8, .u8 => 1,
            .i16, .u16 => 2,
            .f32, .i32, .u32 => 4,
            .f64, .i64, .u64 => 8,
        };
    }

    pub fn alignment(self: ComponentFieldKind) usize {
        return self.byteSize();
    }

    pub fn fromName(name: []const u8) ?ComponentFieldKind {
        if (std.mem.eql(u8, name, "f32")) return .f32;
        if (std.mem.eql(u8, name, "f64") or std.mem.eql(u8, name, "number")) return .f64;
        if (std.mem.eql(u8, name, "i32")) return .i32;
        if (std.mem.eql(u8, name, "u32")) return .u32;
        if (std.mem.eql(u8, name, "i64")) return .i64;
        if (std.mem.eql(u8, name, "u64")) return .u64;
        if (std.mem.eql(u8, name, "bool") or std.mem.eql(u8, name, "boolean")) return .bool;
        if (std.mem.eql(u8, name, "i8")) return .i8;
        if (std.mem.eql(u8, name, "u8")) return .u8;
        if (std.mem.eql(u8, name, "i16")) return .i16;
        if (std.mem.eql(u8, name, "u16")) return .u16;
        return null;
    }

    pub fn typeName(self: ComponentFieldKind) []const u8 {
        return @tagName(self);
    }
};

pub const FieldValue = union(ComponentFieldKind) {
    f32: f32,
    f64: f64,
    i32: i32,
    u32: u32,
    i64: i64,
    u64: u64,
    bool: bool,
    i8: i8,
    u8: u8,
    i16: i16,
    u16: u16,
};

pub const ComponentFieldInit = struct {
    name: []const u8,
    kind: ComponentFieldKind,
    offset: ?usize = null,
};

pub const ComponentFieldSpec = struct {
    name: []const u8,
    kind: ComponentFieldKind,
    offset: usize,
};

pub const ComponentSchema = struct {
    id: u32,
    name: []const u8,
    stride: usize,
    alignment: usize,
    fields: []ComponentFieldSpec,

    pub fn findField(self: *const ComponentSchema, field_name: []const u8) ?usize {
        for (self.fields, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, field_name)) return i;
        }
        return null;
    }
};

/// Backward-compatible alias for legacy callers.
pub const DynamicComponentDesc = ComponentSchema;

pub const DynamicColumn = struct {
    comp_id: u32,
    stride: usize,
    data: []u8, // CHUNK_CAP * stride packed view for AoS byte interop
    field_specs: []const ComponentFieldSpec = &.{},
    field_buffers: [][]align(16) u8 = &.{}, // True contiguous 16-byte-aligned SoA array per field!
    readers: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    writer: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn acquireRead(self: *DynamicColumn) EcsError!void {
        if (self.writer.load(.acquire)) return error.BorrowConflict;
        _ = self.readers.fetchAdd(1, .acq_rel);
        if (self.writer.load(.acquire)) {
            _ = self.readers.fetchSub(1, .acq_rel);
            return error.BorrowConflict;
        }
    }

    pub fn releaseRead(self: *DynamicColumn) void {
        _ = self.readers.fetchSub(1, .acq_rel);
    }

    pub fn acquireWrite(self: *DynamicColumn) EcsError!void {
        if (self.writer.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return error.BorrowConflict;
        if (self.readers.load(.acquire) > 0) {
            self.writer.store(false, .release);
            return error.BorrowConflict;
        }
    }

    pub fn releaseWrite(self: *DynamicColumn) void {
        self.writer.store(false, .release);
    }

    pub fn isBorrowed(self: *const DynamicColumn) bool {
        return self.writer.load(.acquire) or self.readers.load(.acquire) > 0;
    }

    pub fn fieldSliceF32(self: *DynamicColumn, field_idx: usize, len: usize) EcsError![]f32 {
        if (field_idx >= self.field_specs.len) return error.FieldOutOfBounds;
        if (self.field_specs[field_idx].kind != .f32) return error.FieldTypeMismatch;
        const raw = self.field_buffers[field_idx];
        const ptr: [*]f32 = @ptrCast(@alignCast(raw.ptr));
        return ptr[0..@min(len, CHUNK_CAP)];
    }

    pub fn fieldSliceF64(self: *DynamicColumn, field_idx: usize, len: usize) EcsError![]f64 {
        if (field_idx >= self.field_specs.len) return error.FieldOutOfBounds;
        if (self.field_specs[field_idx].kind != .f64) return error.FieldTypeMismatch;
        const raw = self.field_buffers[field_idx];
        const ptr: [*]f64 = @ptrCast(@alignCast(raw.ptr));
        return ptr[0..@min(len, CHUNK_CAP)];
    }

    pub fn fieldSliceI32(self: *DynamicColumn, field_idx: usize, len: usize) EcsError![]i32 {
        if (field_idx >= self.field_specs.len) return error.FieldOutOfBounds;
        if (self.field_specs[field_idx].kind != .i32) return error.FieldTypeMismatch;
        const raw = self.field_buffers[field_idx];
        const ptr: [*]i32 = @ptrCast(@alignCast(raw.ptr));
        return ptr[0..@min(len, CHUNK_CAP)];
    }

    pub fn fieldSliceU32(self: *DynamicColumn, field_idx: usize, len: usize) EcsError![]u32 {
        if (field_idx >= self.field_specs.len) return error.FieldOutOfBounds;
        if (self.field_specs[field_idx].kind != .u32) return error.FieldTypeMismatch;
        const raw = self.field_buffers[field_idx];
        const ptr: [*]u32 = @ptrCast(@alignCast(raw.ptr));
        return ptr[0..@min(len, CHUNK_CAP)];
    }

    pub fn fieldSliceI64(self: *DynamicColumn, field_idx: usize, len: usize) EcsError![]i64 {
        if (field_idx >= self.field_specs.len) return error.FieldOutOfBounds;
        if (self.field_specs[field_idx].kind != .i64) return error.FieldTypeMismatch;
        const raw = self.field_buffers[field_idx];
        const ptr: [*]i64 = @ptrCast(@alignCast(raw.ptr));
        return ptr[0..@min(len, CHUNK_CAP)];
    }

    pub fn fieldSliceU64(self: *DynamicColumn, field_idx: usize, len: usize) EcsError![]u64 {
        if (field_idx >= self.field_specs.len) return error.FieldOutOfBounds;
        if (self.field_specs[field_idx].kind != .u64) return error.FieldTypeMismatch;
        const raw = self.field_buffers[field_idx];
        const ptr: [*]u64 = @ptrCast(@alignCast(raw.ptr));
        return ptr[0..@min(len, CHUNK_CAP)];
    }

    pub fn fieldSliceBool(self: *DynamicColumn, field_idx: usize, len: usize) EcsError![]u8 {
        if (field_idx >= self.field_specs.len) return error.FieldOutOfBounds;
        if (self.field_specs[field_idx].kind != .bool) return error.FieldTypeMismatch;
        const raw = self.field_buffers[field_idx];
        return raw[0..@min(len, CHUNK_CAP)];
    }

    pub fn fieldRawBytes(self: *DynamicColumn, field_idx: usize) EcsError![]align(16) u8 {
        if (field_idx >= self.field_buffers.len) return error.FieldOutOfBounds;
        return self.field_buffers[field_idx];
    }

    pub fn syncRowToPacked(self: *DynamicColumn, row: usize) void {
        if (self.field_specs.len == 0) return;
        const base = row * self.stride;
        @memset(self.data[base .. base + self.stride], 0);
        for (self.field_specs, 0..) |f, fi| {
            const fsz = f.kind.byteSize();
            const src_off = row * fsz;
            @memcpy(self.data[base + f.offset .. base + f.offset + fsz], self.field_buffers[fi][src_off .. src_off + fsz]);
        }
    }

    pub fn syncAllToPacked(self: *DynamicColumn, len: usize) void {
        if (self.field_specs.len == 0) return;
        for (0..len) |r| self.syncRowToPacked(r);
    }

    pub fn scatterRowFromPacked(self: *DynamicColumn, row: usize) void {
        if (self.field_specs.len == 0) return;
        const base = row * self.stride;
        for (self.field_specs, 0..) |f, fi| {
            const fsz = f.kind.byteSize();
            const dst_off = row * fsz;
            @memcpy(self.field_buffers[fi][dst_off .. dst_off + fsz], self.data[base + f.offset .. base + f.offset + fsz]);
        }
    }

    fn copyRowFrom(dst: *DynamicColumn, dst_row: usize, src: *const DynamicColumn, src_row: usize) void {
        const dst_off = dst_row * dst.stride;
        const src_off = src_row * src.stride;
        @memcpy(dst.data[dst_off .. dst_off + dst.stride], src.data[src_off .. src_off + src.stride]);
        for (dst.field_specs, 0..) |f, fi| {
            const fsz = f.kind.byteSize();
            @memcpy(
                dst.field_buffers[fi][dst_row * fsz .. (dst_row + 1) * fsz],
                src.field_buffers[fi][src_row * fsz .. (src_row + 1) * fsz],
            );
        }
    }

    fn zeroRow(self: *DynamicColumn, row: usize) void {
        const off = row * self.stride;
        @memset(self.data[off .. off + self.stride], 0);
        for (self.field_specs, 0..) |f, fi| {
            const fsz = f.kind.byteSize();
            @memset(self.field_buffers[fi][row * fsz .. (row + 1) * fsz], 0);
        }
    }
};

pub const DynamicChunk = struct {
    mask: u64,
    len: usize = 0,
    entities: [CHUNK_CAP]EntityHandle = undefined,
    columns: []DynamicColumn,

    pub fn findColumn(self: *DynamicChunk, comp_id: u32) ?*DynamicColumn {
        for (self.columns) |*col| {
            if (col.comp_id == comp_id) return col;
        }
        return null;
    }

    pub fn findColumnConst(self: *const DynamicChunk, comp_id: u32) ?*const DynamicColumn {
        for (self.columns) |*col| {
            if (col.comp_id == comp_id) return col;
        }
        return null;
    }

    pub fn hasActiveBorrows(self: *const DynamicChunk) bool {
        for (self.columns) |*col| {
            if (col.isBorrowed()) return true;
        }
        return false;
    }
};

const DynamicArchetype = struct {
    mask: u64,
    chunks: std.ArrayListUnmanaged(*DynamicChunk) = .empty,

    fn deinit(self: *DynamicArchetype, allocator: std.mem.Allocator) void {
        for (self.chunks.items) |c| {
            for (c.columns) |col| {
                for (col.field_buffers) |fb| allocator.free(fb);
                if (col.field_buffers.len > 0) allocator.free(col.field_buffers);
                allocator.free(col.data);
            }
            allocator.free(c.columns);
            allocator.destroy(c);
        }
        self.chunks.deinit(allocator);
    }
};

fn alignUp(val: usize, align_val: usize) usize {
    return (val + align_val - 1) & ~(align_val - 1);
}

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), comptime T: type, v: T) EcsError!void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    out.appendSlice(allocator, &buf) catch return error.OutOfMemory;
}

const SnapCursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *SnapCursor, n: usize) EcsError![]const u8 {
        if (n > self.bytes.len - self.pos) return error.CorruptSnapshot;
        const s = self.bytes[self.pos..][0..n];
        self.pos += n;
        return s;
    }

    fn readInt(self: *SnapCursor, comptime T: type) EcsError!T {
        const s = try self.take(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }
};

pub const DynamicEcsWorld = struct {
    allocator: std.mem.Allocator,
    schemas: std.ArrayListUnmanaged(ComponentSchema) = .empty,
    archetypes: std.ArrayListUnmanaged(DynamicArchetype) = .empty,
    records: std.ArrayListUnmanaged(EntityRecord) = .empty,
    free_indices: std.ArrayListUnmanaged(u32) = .empty,
    live_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator) DynamicEcsWorld {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DynamicEcsWorld) void {
        for (self.archetypes.items) |*a| a.deinit(self.allocator);
        self.archetypes.deinit(self.allocator);
        for (self.schemas.items) |s| {
            for (s.fields) |f| self.allocator.free(f.name);
            if (s.fields.len > 0) self.allocator.free(s.fields);
            self.allocator.free(s.name);
        }
        self.schemas.deinit(self.allocator);
        self.records.deinit(self.allocator);
        self.free_indices.deinit(self.allocator);
    }

    /// Register a raw-byte component schema dynamically (backward compatible).
    pub fn registerComponent(self: *DynamicEcsWorld, name: []const u8, stride: usize, alignment: usize) EcsError!u32 {
        if (self.schemas.items.len >= 64 or stride == 0 or name.len == 0) return error.InvalidSchema;
        if (self.findComponentByName(name) != null) return error.InvalidSchema;
        const id: u32 = @intCast(self.schemas.items.len);
        const dup = self.allocator.dupe(u8, name) catch return error.OutOfMemory;
        self.schemas.append(self.allocator, .{
            .id = id,
            .name = dup,
            .stride = stride,
            .alignment = @max(alignment, 1),
            .fields = &.{},
        }) catch {
            self.allocator.free(dup);
            return error.OutOfMemory;
        };
        return id;
    }

    /// Register an arbitrary compiled `@component` schema with typed SoA fields (`f32|f64|i32|u32|i64|u64|bool|...`).
    /// Computes exact Win64 DataLayout offsets, alignment, and stride when field offsets are omitted.
    pub fn registerComponentSchema(
        self: *DynamicEcsWorld,
        name: []const u8,
        fields_in: []const ComponentFieldInit,
    ) EcsError!u32 {
        if (self.schemas.items.len >= 64 or name.len == 0 or fields_in.len == 0) return error.InvalidSchema;
        if (self.findComponentByName(name) != null) return error.InvalidSchema;

        const id: u32 = @intCast(self.schemas.items.len);
        const name_dup = self.allocator.dupe(u8, name) catch return error.OutOfMemory;
        errdefer self.allocator.free(name_dup);

        const specs = self.allocator.alloc(ComponentFieldSpec, fields_in.len) catch return error.OutOfMemory;
        var built: usize = 0;
        errdefer {
            for (0..built) |k| self.allocator.free(specs[k].name);
            self.allocator.free(specs);
        }

        var cursor: usize = 0;
        var max_align: usize = 1;
        for (fields_in, 0..) |fi, idx| {
            if (fi.name.len == 0) return error.InvalidSchema;
            for (0..built) |prev| {
                if (std.mem.eql(u8, specs[prev].name, fi.name)) return error.InvalidSchema;
            }
            const f_align = fi.kind.alignment();
            const f_size = fi.kind.byteSize();
            const off = if (fi.offset) |explicit| blk: {
                if ((explicit % f_align) != 0) return error.InvalidSchema;
                if (explicit < cursor) return error.InvalidSchema;
                break :blk explicit;
            } else alignUp(cursor, f_align);
            if (f_align > max_align) max_align = f_align;
            cursor = off + f_size;

            const fname_dup = self.allocator.dupe(u8, fi.name) catch return error.OutOfMemory;
            specs[idx] = .{ .name = fname_dup, .kind = fi.kind, .offset = off };
            built += 1;
        }

        const stride = alignUp(cursor, max_align);
        self.schemas.append(self.allocator, .{
            .id = id,
            .name = name_dup,
            .stride = stride,
            .alignment = max_align,
            .fields = specs,
        }) catch return error.OutOfMemory;
        return id;
    }

    pub fn findComponentByName(self: *const DynamicEcsWorld, name: []const u8) ?u32 {
        for (self.schemas.items) |s| {
            if (std.mem.eql(u8, s.name, name)) return s.id;
        }
        return null;
    }

    pub fn getSchema(self: *const DynamicEcsWorld, comp_id: u32) ?*const ComponentSchema {
        if (comp_id >= self.schemas.items.len) return null;
        return &self.schemas.items[comp_id];
    }

    pub fn maskFor(comp_id: u32) u64 {
        return @as(u64, 1) << @intCast(comp_id);
    }

    fn validateMask(self: *const DynamicEcsWorld, mask: u64) EcsError!void {
        if (mask == 0) return error.InvalidChunkState;
        if (self.schemas.items.len < 64) {
            const valid_bits = (@as(u64, 1) << @intCast(self.schemas.items.len)) - 1;
            if ((mask & ~valid_bits) != 0) return error.InvalidChunkState;
        }
    }

    fn validateEntity(self: *const DynamicEcsWorld, e: EntityHandle) EcsError!*const EntityRecord {
        if (e.index >= self.records.items.len) return error.StaleEntity;
        const rec = &self.records.items[e.index];
        if (!rec.alive or rec.generation != e.generation) return error.StaleEntity;
        return rec;
    }

    fn getOrCreateArchetype(self: *DynamicEcsWorld, mask: u64) EcsError!usize {
        for (self.archetypes.items, 0..) |a, idx| {
            if (a.mask == mask) return idx;
        }
        self.archetypes.append(self.allocator, .{ .mask = mask }) catch return error.OutOfMemory;
        return self.archetypes.items.len - 1;
    }

    fn freeBuiltColumn(self: *DynamicEcsWorld, col: DynamicColumn) void {
        for (col.field_buffers) |fb| self.allocator.free(fb);
        if (col.field_buffers.len > 0) self.allocator.free(col.field_buffers);
        self.allocator.free(col.data);
    }

    fn allocRow(self: *DynamicEcsWorld, arch_idx: usize) EcsError!struct { chunk_idx: usize, row: usize } {
        const arch = &self.archetypes.items[arch_idx];
        for (arch.chunks.items, 0..) |c, ci| {
            if (c.len < CHUNK_CAP) {
                if (c.hasActiveBorrows()) return error.BorrowConflict;
                const row = c.len;
                c.len += 1;
                for (c.columns) |*col| col.zeroRow(row);
                return .{ .chunk_idx = ci, .row = row };
            }
        }
        var col_count: usize = 0;
        for (0..self.schemas.items.len) |ci| {
            if ((arch.mask & (@as(u64, 1) << @intCast(ci))) != 0) col_count += 1;
        }
        const cols = self.allocator.alloc(DynamicColumn, col_count) catch return error.OutOfMemory;
        var built: usize = 0;
        errdefer {
            for (0..built) |k| self.freeBuiltColumn(cols[k]);
            self.allocator.free(cols);
        }
        for (self.schemas.items, 0..) |*sc, ci| {
            if ((arch.mask & (@as(u64, 1) << @intCast(ci))) != 0) {
                const bytes = self.allocator.alloc(u8, CHUNK_CAP * sc.stride) catch return error.OutOfMemory;
                errdefer self.allocator.free(bytes);
                @memset(bytes, 0);

                var fbufs: [][]align(16) u8 = &.{};
                if (sc.fields.len > 0) {
                    fbufs = self.allocator.alloc([]align(16) u8, sc.fields.len) catch return error.OutOfMemory;
                    var f_built: usize = 0;
                    errdefer {
                        for (0..f_built) |fk| self.allocator.free(fbufs[fk]);
                        self.allocator.free(fbufs);
                    }
                    for (sc.fields, 0..) |f, fi| {
                        const fsz = f.kind.byteSize();
                        const fmem = self.allocator.alignedAlloc(u8, .@"16", CHUNK_CAP * fsz) catch return error.OutOfMemory;
                        @memset(fmem, 0);
                        fbufs[fi] = fmem;
                        f_built += 1;
                    }
                }
                cols[built] = .{
                    .comp_id = sc.id,
                    .stride = sc.stride,
                    .data = bytes,
                    .field_specs = sc.fields,
                    .field_buffers = fbufs,
                };
                built += 1;
            }
        }
        const chunk = self.allocator.create(DynamicChunk) catch return error.OutOfMemory;
        chunk.* = .{ .mask = arch.mask, .len = 1, .columns = cols };
        arch.chunks.append(self.allocator, chunk) catch {
            self.allocator.destroy(chunk);
            return error.OutOfMemory;
        };
        return .{ .chunk_idx = arch.chunks.items.len - 1, .row = 0 };
    }

    fn swapRemoveRow(self: *DynamicEcsWorld, arch_idx: usize, chunk_idx: usize, row: usize) void {
        const chunk = self.archetypes.items[arch_idx].chunks.items[chunk_idx];
        const last = chunk.len - 1;
        if (row != last) {
            chunk.entities[row] = chunk.entities[last];
            for (chunk.columns) |*col| {
                DynamicColumn.copyRowFrom(col, row, col, last);
            }
            self.records.items[chunk.entities[row].index].row = row;
        }
        chunk.len -= 1;
    }

    pub fn spawn(self: *DynamicEcsWorld, mask: u64) EcsError!EntityHandle {
        try self.validateMask(mask);
        const arch_idx = try self.getOrCreateArchetype(mask);
        const loc = try self.allocRow(arch_idx);
        const idx: u32 = if (self.free_indices.items.len > 0) self.free_indices.pop().? else blk: {
            const next: u32 = @intCast(self.records.items.len);
            self.records.append(self.allocator, .{}) catch {
                self.archetypes.items[arch_idx].chunks.items[loc.chunk_idx].len -= 1;
                return error.OutOfMemory;
            };
            break :blk next;
        };
        const gen = self.records.items[idx].generation;
        const handle = EntityHandle{ .index = idx, .generation = gen };
        self.records.items[idx] = .{
            .generation = gen,
            .alive = true,
            .arch_idx = arch_idx,
            .chunk_idx = loc.chunk_idx,
            .row = loc.row,
        };
        self.archetypes.items[arch_idx].chunks.items[loc.chunk_idx].entities[loc.row] = handle;
        self.live_count += 1;
        return handle;
    }

    /// Structural migration: add arbitrary component `comp_id` to entity `e`, preserving all existing SoA columns!
    pub fn addComponent(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, init_bytes: ?[]const u8) EcsError!void {
        const rec_ro = try self.validateEntity(e);
        if (comp_id >= self.schemas.items.len) return error.InvalidSchema;
        const old_arch = rec_ro.arch_idx;
        const old_chunk_idx = rec_ro.chunk_idx;
        const old_row = rec_ro.row;
        const old_mask = self.archetypes.items[old_arch].mask;
        const add_bit = maskFor(comp_id);
        if ((old_mask & add_bit) != 0) return error.ComponentAlreadyPresent;
        if (init_bytes) |ib| {
            if (ib.len != self.schemas.items[comp_id].stride) return error.InvalidChunkState;
        }

        const old_chunk = self.archetypes.items[old_arch].chunks.items[old_chunk_idx];
        if (old_chunk.hasActiveBorrows()) return error.BorrowConflict;

        const new_mask = old_mask | add_bit;
        const new_arch = try self.getOrCreateArchetype(new_mask);
        const new_loc = try self.allocRow(new_arch);
        const new_chunk = self.archetypes.items[new_arch].chunks.items[new_loc.chunk_idx];

        new_chunk.entities[new_loc.row] = e;
        // Migrate every existing column verbatim (SoA field_buffers + packed bytes)
        for (old_chunk.columns) |*src_col| {
            if (new_chunk.findColumn(src_col.comp_id)) |dst_col| {
                DynamicColumn.copyRowFrom(dst_col, new_loc.row, src_col, old_row);
            }
        }
        // Initialize newly added component column
        if (new_chunk.findColumn(comp_id)) |added_col| {
            if (init_bytes) |ib| {
                const off = new_loc.row * added_col.stride;
                @memcpy(added_col.data[off .. off + added_col.stride], ib);
                added_col.scatterRowFromPacked(new_loc.row);
            } else {
                added_col.zeroRow(new_loc.row);
            }
        }

        self.swapRemoveRow(old_arch, old_chunk_idx, old_row);
        self.records.items[e.index].arch_idx = new_arch;
        self.records.items[e.index].chunk_idx = new_loc.chunk_idx;
        self.records.items[e.index].row = new_loc.row;
    }

    /// Structural migration: remove arbitrary component `comp_id` from entity `e`, preserving all remaining SoA columns!
    pub fn removeComponent(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32) EcsError!void {
        const rec_ro = try self.validateEntity(e);
        if (comp_id >= self.schemas.items.len) return error.InvalidSchema;
        const old_arch = rec_ro.arch_idx;
        const old_chunk_idx = rec_ro.chunk_idx;
        const old_row = rec_ro.row;
        const old_mask = self.archetypes.items[old_arch].mask;
        const rem_bit = maskFor(comp_id);
        if ((old_mask & rem_bit) == 0) return error.ComponentMissing;
        const new_mask = old_mask & ~rem_bit;
        if (new_mask == 0) return error.InvalidChunkState;

        const old_chunk = self.archetypes.items[old_arch].chunks.items[old_chunk_idx];
        if (old_chunk.hasActiveBorrows()) return error.BorrowConflict;

        const new_arch = try self.getOrCreateArchetype(new_mask);
        const new_loc = try self.allocRow(new_arch);
        const new_chunk = self.archetypes.items[new_arch].chunks.items[new_loc.chunk_idx];

        new_chunk.entities[new_loc.row] = e;
        for (new_chunk.columns) |*dst_col| {
            if (old_chunk.findColumn(dst_col.comp_id)) |src_col| {
                DynamicColumn.copyRowFrom(dst_col, new_loc.row, src_col, old_row);
            }
        }

        self.swapRemoveRow(old_arch, old_chunk_idx, old_row);
        self.records.items[e.index].arch_idx = new_arch;
        self.records.items[e.index].chunk_idx = new_loc.chunk_idx;
        self.records.items[e.index].row = new_loc.row;
    }

    pub fn hasComponent(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32) EcsError!bool {
        const rec = try self.validateEntity(e);
        if (comp_id >= self.schemas.items.len) return false;
        return (self.archetypes.items[rec.arch_idx].mask & maskFor(comp_id)) != 0;
    }

    pub fn setComponentBytes(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, bytes: []const u8) EcsError!void {
        const rec = try self.validateEntity(e);
        const chunk = self.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
        const col = chunk.findColumn(comp_id) orelse return error.ComponentMissing;
        if (bytes.len != col.stride) return error.InvalidChunkState;
        const off = rec.row * col.stride;
        @memcpy(col.data[off .. off + col.stride], bytes);
        col.scatterRowFromPacked(rec.row);
    }

    pub fn getComponentBytes(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32) EcsError![]const u8 {
        const rec = try self.validateEntity(e);
        const chunk = self.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
        const col = chunk.findColumnConst(comp_id) orelse return error.ComponentMissing;
        const off = rec.row * col.stride;
        return col.data[off .. off + col.stride];
    }

    pub fn setFieldValue(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize, val: FieldValue) EcsError!void {
        const rec = try self.validateEntity(e);
        const chunk = self.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
        const col = chunk.findColumn(comp_id) orelse return error.ComponentMissing;
        if (field_idx >= col.field_specs.len) return error.FieldOutOfBounds;
        const spec = col.field_specs[field_idx];
        if (std.meta.activeTag(val) != spec.kind) return error.FieldTypeMismatch;

        const fb = col.field_buffers[field_idx];
        const fsz = spec.kind.byteSize();
        const foff = rec.row * fsz;
        const poff = rec.row * col.stride + spec.offset;
        var tmp: [8]u8 = undefined;
        switch (val) {
            .f32 => |v| std.mem.writeInt(u32, tmp[0..4], @bitCast(v), .little),
            .f64 => |v| std.mem.writeInt(u64, tmp[0..8], @bitCast(v), .little),
            .i32 => |v| std.mem.writeInt(i32, tmp[0..4], v, .little),
            .u32 => |v| std.mem.writeInt(u32, tmp[0..4], v, .little),
            .i64 => |v| std.mem.writeInt(i64, tmp[0..8], v, .little),
            .u64 => |v| std.mem.writeInt(u64, tmp[0..8], v, .little),
            .bool => |v| tmp[0] = if (v) 1 else 0,
            .i8 => |v| tmp[0] = @bitCast(v),
            .u8 => |v| tmp[0] = v,
            .i16 => |v| std.mem.writeInt(i16, tmp[0..2], v, .little),
            .u16 => |v| std.mem.writeInt(u16, tmp[0..2], v, .little),
        }
        @memcpy(fb[foff .. foff + fsz], tmp[0..fsz]);
        @memcpy(col.data[poff .. poff + fsz], tmp[0..fsz]);
    }

    pub fn getFieldValue(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize) EcsError!FieldValue {
        const rec = try self.validateEntity(e);
        const chunk = self.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
        const col = chunk.findColumnConst(comp_id) orelse return error.ComponentMissing;
        if (field_idx >= col.field_specs.len) return error.FieldOutOfBounds;
        const spec = col.field_specs[field_idx];
        const fb = col.field_buffers[field_idx];
        const fsz = spec.kind.byteSize();
        const foff = rec.row * fsz;
        const slice = fb[foff .. foff + fsz];
        return switch (spec.kind) {
            .f32 => .{ .f32 = @bitCast(std.mem.readInt(u32, slice[0..4], .little)) },
            .f64 => .{ .f64 = @bitCast(std.mem.readInt(u64, slice[0..8], .little)) },
            .i32 => .{ .i32 = std.mem.readInt(i32, slice[0..4], .little) },
            .u32 => .{ .u32 = std.mem.readInt(u32, slice[0..4], .little) },
            .i64 => .{ .i64 = std.mem.readInt(i64, slice[0..8], .little) },
            .u64 => .{ .u64 = std.mem.readInt(u64, slice[0..8], .little) },
            .bool => .{ .bool = slice[0] != 0 },
            .i8 => .{ .i8 = @bitCast(slice[0]) },
            .u8 => .{ .u8 = slice[0] },
            .i16 => .{ .i16 = std.mem.readInt(i16, slice[0..2], .little) },
            .u16 => .{ .u16 = std.mem.readInt(u16, slice[0..2], .little) },
        };
    }

    pub fn setFieldF32(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize, v: f32) EcsError!void {
        return self.setFieldValue(e, comp_id, field_idx, .{ .f32 = v });
    }
    pub fn getFieldF32(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize) EcsError!f32 {
        const fv = try self.getFieldValue(e, comp_id, field_idx);
        return if (fv == .f32) fv.f32 else error.FieldTypeMismatch;
    }
    pub fn setFieldF64(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize, v: f64) EcsError!void {
        return self.setFieldValue(e, comp_id, field_idx, .{ .f64 = v });
    }
    pub fn getFieldF64(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize) EcsError!f64 {
        const fv = try self.getFieldValue(e, comp_id, field_idx);
        return if (fv == .f64) fv.f64 else error.FieldTypeMismatch;
    }
    pub fn setFieldI32(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize, v: i32) EcsError!void {
        return self.setFieldValue(e, comp_id, field_idx, .{ .i32 = v });
    }
    pub fn getFieldI32(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize) EcsError!i32 {
        const fv = try self.getFieldValue(e, comp_id, field_idx);
        return if (fv == .i32) fv.i32 else error.FieldTypeMismatch;
    }
    pub fn setFieldU32(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize, v: u32) EcsError!void {
        return self.setFieldValue(e, comp_id, field_idx, .{ .u32 = v });
    }
    pub fn getFieldU32(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize) EcsError!u32 {
        const fv = try self.getFieldValue(e, comp_id, field_idx);
        return if (fv == .u32) fv.u32 else error.FieldTypeMismatch;
    }
    pub fn setFieldI64(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize, v: i64) EcsError!void {
        return self.setFieldValue(e, comp_id, field_idx, .{ .i64 = v });
    }
    pub fn getFieldI64(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize) EcsError!i64 {
        const fv = try self.getFieldValue(e, comp_id, field_idx);
        return if (fv == .i64) fv.i64 else error.FieldTypeMismatch;
    }
    pub fn setFieldU64(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize, v: u64) EcsError!void {
        return self.setFieldValue(e, comp_id, field_idx, .{ .u64 = v });
    }
    pub fn getFieldU64(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize) EcsError!u64 {
        const fv = try self.getFieldValue(e, comp_id, field_idx);
        return if (fv == .u64) fv.u64 else error.FieldTypeMismatch;
    }
    pub fn setFieldBool(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize, v: bool) EcsError!void {
        return self.setFieldValue(e, comp_id, field_idx, .{ .bool = v });
    }
    pub fn getFieldBool(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize) EcsError!bool {
        const fv = try self.getFieldValue(e, comp_id, field_idx);
        return if (fv == .bool) fv.bool else error.FieldTypeMismatch;
    }

    pub fn despawn(self: *DynamicEcsWorld, e: EntityHandle) EcsError!void {
        const rec_ro = try self.validateEntity(e);
        const rec = rec_ro.*;
        const chunk = self.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
        if (chunk.hasActiveBorrows()) return error.BorrowConflict;
        self.swapRemoveRow(rec.arch_idx, rec.chunk_idx, rec.row);
        self.records.items[e.index].alive = false;
        self.records.items[e.index].generation +%= 1;
        if (self.records.items[e.index].generation == 0) self.records.items[e.index].generation = 1;
        self.free_indices.append(self.allocator, e.index) catch return error.OutOfMemory;
        self.live_count -= 1;
    }

    pub fn queryChunks(self: *DynamicEcsWorld, required_mask: u64, out: *std.ArrayListUnmanaged(*DynamicChunk)) EcsError!void {
        for (self.archetypes.items) |*arch| {
            if ((arch.mask & required_mask) == required_mask) {
                for (arch.chunks.items) |c| {
                    if (c.len > 0) out.append(self.allocator, c) catch return error.OutOfMemory;
                }
            }
        }
    }

    /// Deterministic SHA-256 sealed binary snapshot (`TSFGDECS` v1) preserving all schemas and live entities.
    pub fn serialize(self: *const DynamicEcsWorld, allocator: std.mem.Allocator) EcsError![]u8 {
        var payload: std.ArrayListUnmanaged(u8) = .empty;
        defer payload.deinit(allocator);

        // 1. Schemas
        try appendInt(allocator, &payload, u32, @intCast(self.schemas.items.len));
        for (self.schemas.items) |sc| {
            try appendInt(allocator, &payload, u32, sc.id);
            try appendInt(allocator, &payload, u32, @intCast(sc.name.len));
            payload.appendSlice(allocator, sc.name) catch return error.OutOfMemory;
            try appendInt(allocator, &payload, u32, @intCast(sc.stride));
            try appendInt(allocator, &payload, u32, @intCast(sc.alignment));
            try appendInt(allocator, &payload, u32, @intCast(sc.fields.len));
            for (sc.fields) |f| {
                try appendInt(allocator, &payload, u32, @intCast(f.name.len));
                payload.appendSlice(allocator, f.name) catch return error.OutOfMemory;
                try appendInt(allocator, &payload, u8, @intFromEnum(f.kind));
                try appendInt(allocator, &payload, u32, @intCast(f.offset));
            }
        }

        // 2. Live entities in deterministic index order
        try appendInt(allocator, &payload, u32, @intCast(self.live_count));
        for (self.records.items) |rec| {
            if (!rec.alive) continue;
            const arch = &self.archetypes.items[rec.arch_idx];
            const chunk = arch.chunks.items[rec.chunk_idx];
            try appendInt(allocator, &payload, u64, arch.mask);
            for (0..self.schemas.items.len) |ci| {
                const cid: u32 = @intCast(ci);
                if ((arch.mask & maskFor(cid)) == 0) continue;
                const col = chunk.findColumnConst(cid) orelse return error.InvalidChunkState;
                if (col.field_specs.len > 0) {
                    for (col.field_specs, 0..) |f, fi| {
                        const fsz = f.kind.byteSize();
                        const foff = rec.row * fsz;
                        payload.appendSlice(allocator, col.field_buffers[fi][foff .. foff + fsz]) catch return error.OutOfMemory;
                    }
                } else {
                    const off = rec.row * col.stride;
                    payload.appendSlice(allocator, col.data[off .. off + col.stride]) catch return error.OutOfMemory;
                }
            }
        }

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(payload.items, &digest, .{});

        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        out.appendSlice(allocator, "TSFGDECS") catch return error.OutOfMemory; // 8
        try appendInt(allocator, &out, u32, 1); // 4
        try appendInt(allocator, &out, u32, @intCast(payload.items.len)); // 4
        out.appendSlice(allocator, &digest) catch return error.OutOfMemory; // 32 (48B header)
        out.appendSlice(allocator, payload.items) catch return error.OutOfMemory;
        return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
    }

    pub fn deserialize(allocator: std.mem.Allocator, bytes: []const u8) EcsError!DynamicEcsWorld {
        if (bytes.len < 48 or !std.mem.eql(u8, bytes[0..8], "TSFGDECS")) return error.CorruptSnapshot;
        const ver = std.mem.readInt(u32, bytes[8..12], .little);
        if (ver != 1) return error.CorruptSnapshot;
        const payload_len = std.mem.readInt(u32, bytes[12..16], .little);
        if (bytes.len != 48 + @as(usize, payload_len)) return error.CorruptSnapshot;
        var actual_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes[48..], &actual_digest, .{});
        if (!std.mem.eql(u8, &actual_digest, bytes[16..48])) return error.CorruptSnapshot;

        var cur = SnapCursor{ .bytes = bytes[48..] };
        var world = DynamicEcsWorld.init(allocator);
        errdefer world.deinit();

        const schema_count = try cur.readInt(u32);
        if (schema_count > 64) return error.CorruptSnapshot;
        for (0..schema_count) |si| {
            const id = try cur.readInt(u32);
            if (id != si) return error.CorruptSnapshot;
            const nlen = try cur.readInt(u32);
            if (nlen == 0 or nlen > 256) return error.CorruptSnapshot;
            const sname = try cur.take(nlen);
            const stride = try cur.readInt(u32);
            const alignment = try cur.readInt(u32);
            const fcount = try cur.readInt(u32);
            if (fcount > 128) return error.CorruptSnapshot;
            if (fcount == 0) {
                _ = world.registerComponent(sname, stride, alignment) catch return error.CorruptSnapshot;
            } else {
                const finits = allocator.alloc(ComponentFieldInit, fcount) catch return error.OutOfMemory;
                defer allocator.free(finits);
                for (0..fcount) |fi| {
                    const fnlen = try cur.readInt(u32);
                    if (fnlen == 0 or fnlen > 256) return error.CorruptSnapshot;
                    const fname = try cur.take(fnlen);
                    const raw_kind = try cur.readInt(u8);
                    if (raw_kind > @intFromEnum(ComponentFieldKind.u16)) return error.CorruptSnapshot;
                    const foff = try cur.readInt(u32);
                    finits[fi] = .{ .name = fname, .kind = @enumFromInt(raw_kind), .offset = foff };
                }
                const reg_id = world.registerComponentSchema(sname, finits) catch return error.CorruptSnapshot;
                if (world.schemas.items[reg_id].stride != stride or world.schemas.items[reg_id].alignment != alignment) {
                    return error.CorruptSnapshot;
                }
            }
        }

        const entity_count = try cur.readInt(u32);
        for (0..entity_count) |_| {
            const mask = try cur.readInt(u64);
            world.validateMask(mask) catch return error.CorruptSnapshot;
            const e = try world.spawn(mask);
            const rec = world.records.items[e.index];
            const chunk = world.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
            for (0..world.schemas.items.len) |ci| {
                const cid: u32 = @intCast(ci);
                if ((mask & maskFor(cid)) == 0) continue;
                const col = chunk.findColumn(cid) orelse return error.CorruptSnapshot;
                if (col.field_specs.len > 0) {
                    for (col.field_specs, 0..) |f, fi| {
                        const fsz = f.kind.byteSize();
                        const raw = try cur.take(fsz);
                        const foff = rec.row * fsz;
                        @memcpy(col.field_buffers[fi][foff .. foff + fsz], raw);
                    }
                    col.syncRowToPacked(rec.row);
                } else {
                    const raw = try cur.take(col.stride);
                    const off = rec.row * col.stride;
                    @memcpy(col.data[off .. off + col.stride], raw);
                }
            }
        }
        if (cur.pos != cur.bytes.len) return error.CorruptSnapshot;
        return world;
    }
};

// ============================================================================
// Arbitrary Compiled `@system` Execution & Automatic Static Conflict-Graph Scheduler
// ============================================================================
pub const AccessMode = enum(u8) {
    read = 0,
    write = 1,
};

pub const ColumnAccess = struct {
    comp_id: u32,
    access: AccessMode,
};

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
        dst: FieldRef,
        src: FieldRef,
        param_idx: u16 = 0,
    },
    native_aot_integrate_2d: struct {
        func: NativeIntegrate2DFn,
        pos_x: FieldRef,
        pos_y: FieldRef,
        vel_x: FieldRef,
        vel_y: FieldRef,
        param_idx: u16 = 0,
    },
    native_aot_generic: struct {
        func: NativeGenericSoaFn,
        fields: []const FieldRef,
    },
};

pub const SystemDesc = struct {
    name: []const u8,
    accesses: []const ColumnAccess,
    kernel: SystemKernel,
    params_f32: []const f32 = &.{},
    params_i32: []const i32 = &.{},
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
    waves: [][]usize,
    conflicts: []SystemConflictEdge,

    pub fn deinit(self: *SystemSchedule) void {
        for (self.waves) |w| self.allocator.free(w);
        self.allocator.free(self.waves);
        self.allocator.free(self.required_masks);
        self.allocator.free(self.conflicts);
    }
};

pub const ScheduleStats = struct {
    waves_executed: usize = 0,
    systems_executed: usize = 0,
    chunks_processed: usize = 0,
    tasks_completed: usize = 0,
    tasks_stolen: usize = 0,
    distinct_workers: usize = 0,
    used_simd: bool = false,
    trapped: bool = false,
    first_trap_system: usize = 0,
    first_trap_row: usize = 0,
    cancelled: bool = false,
};

/// Build a deterministic conflict-free parallel wave schedule for arbitrary `@system` descriptors.
/// Rejects intra-system Read/Write or Write/Write aliasing with `error.BorrowConflict`.
pub fn buildConflictGraphSchedule(allocator: std.mem.Allocator, systems: []const SystemDesc) EcsError!SystemSchedule {
    const n = systems.len;
    const req_masks = allocator.alloc(u64, n) catch return error.OutOfMemory;
    errdefer allocator.free(req_masks);
    const read_masks = allocator.alloc(u64, n) catch return error.OutOfMemory;
    defer allocator.free(read_masks);
    const write_masks = allocator.alloc(u64, n) catch return error.OutOfMemory;
    defer allocator.free(write_masks);

    for (systems, 0..) |sys, si| {
        if (sys.accesses.len == 0) return error.InvalidSystemKernel;
        var rm: u64 = 0;
        var wm: u64 = 0;
        for (sys.accesses) |acc| {
            if (acc.comp_id >= 64) return error.InvalidSchema;
            const bit = DynamicEcsWorld.maskFor(acc.comp_id);
            if (acc.access == .write) {
                if ((wm & bit) != 0 or (rm & bit) != 0) return error.BorrowConflict;
                wm |= bit;
            } else {
                if ((wm & bit) != 0) return error.BorrowConflict;
                rm |= bit;
            }
        }
        read_masks[si] = rm;
        write_masks[si] = wm;
        req_masks[si] = rm | wm;
    }

    var conflicts_list: std.ArrayListUnmanaged(SystemConflictEdge) = .empty;
    errdefer conflicts_list.deinit(allocator);

    const sys_wave = allocator.alloc(usize, n) catch return error.OutOfMemory;
    defer allocator.free(sys_wave);
    @memset(sys_wave, 0);

    var max_wave: usize = 0;
    for (0..n) |i| {
        for (i + 1..n) |j| {
            const ww = write_masks[i] & write_masks[j];
            const wr = write_masks[i] & read_masks[j];
            const rw = read_masks[i] & write_masks[j];
            const shared = ww | wr | rw;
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
        .waves = waves,
        .conflicts = conflicts,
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

fn executeSystemOnChunk(sys: *const SystemDesc, chunk: *DynamicChunk) EcsError!BatchExecOutcome {
    // Acquire atomic Read/Write column locks in canonical ascending comp_id order to eliminate deadlock!
    const acc_len = sys.accesses.len;
    if (acc_len > 16) return error.InvalidSystemKernel;

    var lock_order: [16]usize = undefined;
    for (0..acc_len) |i| lock_order[i] = i;
    // Insertion sort indices by comp_id
    for (1..acc_len) |i| {
        const key = lock_order[i];
        const key_cid = sys.accesses[key].comp_id;
        var j = i;
        while (j > 0 and sys.accesses[lock_order[j - 1]].comp_id > key_cid) : (j -= 1) {
            lock_order[j] = lock_order[j - 1];
        }
        lock_order[j] = key;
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

    const ctx = ChunkKernelCtx{
        .chunk = chunk,
        .bound_columns = bound_cols[0..acc_len],
        .params_f32 = sys.params_f32,
        .params_i32 = sys.params_i32,
        .row_count = chunk.len,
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
            const rc = nat.func(dst.ptr, src.ptr, @intCast(chunk.len), scale);
            break :blk .{ .processed = @intCast(@max(rc, 0)), .used_simd = true };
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
            const rc = nat.func(px.ptr, py.ptr, vx.ptr, vy.ptr, @intCast(chunk.len), dt);
            break :blk .{ .processed = @intCast(@max(rc, 0)), .used_simd = true };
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
            const rc = nat.func(&ptrs, @intCast(nat.fields.len), @intCast(chunk.len), fptr, @intCast(sys.params_f32.len));
            break :blk .{ .processed = @intCast(@max(rc, 0)), .used_simd = true };
        },
    };

    // Keep packed AoS `col.data` synchronized for every written column
    for (sys.accesses, 0..) |acc, i| {
        if (acc.access == .write) {
            bound_cols[i].syncAllToPacked(chunk.len);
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
    var total_stats = ScheduleStats{};
    const TaskItem = struct {
        sys_idx: usize,
        chunk: *DynamicChunk,
        row_base: usize,
    };

    for (schedule.waves) |wave| {
        var tasks: std.ArrayListUnmanaged(TaskItem) = .empty;
        defer tasks.deinit(world.allocator);

        for (wave) |sys_idx| {
            var chunks: std.ArrayListUnmanaged(*DynamicChunk) = .empty;
            defer chunks.deinit(world.allocator);
            try world.queryChunks(schedule.required_masks[sys_idx], &chunks);
            var row_base: usize = 0;
            for (chunks.items) |ch| {
                tasks.append(world.allocator, .{ .sys_idx = sys_idx, .chunk = ch, .row_base = row_base }) catch return error.OutOfMemory;
                row_base += ch.len;
            }
            total_stats.systems_executed += 1;
        }
        total_stats.waves_executed += 1;
        if (tasks.items.len == 0) continue;

        const outcomes = world.allocator.alloc(BatchExecOutcome, tasks.items.len) catch return error.OutOfMemory;
        defer world.allocator.free(outcomes);
        @memset(outcomes, .{ .processed = 0, .used_simd = false });

        if (pool.deterministic or pool.worker_count == 1) {
            // Deterministic mode: execute tasks in strict ascending (sys_idx, row_base) order
            // and stop IMMEDIATELY on the first trapped chunk so subsequent chunks are NEVER mutated!
            _ = pool.total_dispatches.fetchAdd(1, .acq_rel);
            if (total_stats.distinct_workers == 0) total_stats.distinct_workers = 1;
            for (tasks.items, 0..) |it, ti| {
                if (cancel_token) |ct| {
                    if (ct.isCancelled()) {
                        total_stats.cancelled = true;
                        break;
                    }
                }
                const outcome = try executeSystemOnChunk(&schedule.systems[it.sys_idx], it.chunk);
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
            // Parallel mode: coordinate an atomic wave_aborted flag so post-trap chunks abort cleanly
            // without mutating downstream entities once any chunk traps.
            var wave_aborted = std.atomic.Value(bool).init(false);
            var executed_chunks = std.atomic.Value(usize).init(0);
            const WaveCtx = struct {
                systems: []const SystemDesc,
                items: []const TaskItem,
                outcomes: []BatchExecOutcome,
                wave_aborted: *std.atomic.Value(bool),
                executed_chunks: *std.atomic.Value(usize),
                fn run(c: @This(), idx: usize) !void {
                    if (c.wave_aborted.load(.acquire)) return;
                    const it = c.items[idx];
                    const outcome = try executeSystemOnChunk(&c.systems[it.sys_idx], it.chunk);
                    c.outcomes[idx] = outcome;
                    _ = c.executed_chunks.fetchAdd(1, .acq_rel);
                    if (outcome.trapped) {
                        c.wave_aborted.store(true, .release);
                    }
                }
            };

            const st = pool.parallelFor(
                tasks.items.len,
                cancel_token,
                WaveCtx{
                    .systems = schedule.systems,
                    .items = tasks.items,
                    .outcomes = outcomes,
                    .wave_aborted = &wave_aborted,
                    .executed_chunks = &executed_chunks,
                },
                WaveCtx.run,
            ) catch |err| {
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
        if (total_stats.trapped or total_stats.cancelled) break;
    }

    return total_stats;
}

/// Backward-compatible value-type WorkStealingJobSystem (preserves zero-leak value semantics for callers
/// such as `tsfg-runtime.zig` that do not call `deinit()`, while `PersistentThreadPool` is used directly
/// for zero-spawn multi-frame execution).
pub const WorkStealingJobSystem = struct {
    allocator: std.mem.Allocator,
    worker_count: usize,
    deterministic: bool,
    attached_pool: ?*PersistentThreadPool = null,

    pub fn init(allocator: std.mem.Allocator, worker_count: usize, deterministic: bool) WorkStealingJobSystem {
        return .{
            .allocator = allocator,
            .worker_count = if (worker_count == 0) 1 else worker_count,
            .deterministic = deterministic,
            .attached_pool = null,
        };
    }

    pub fn attachPool(self: *WorkStealingJobSystem, pool: *PersistentThreadPool) void {
        self.attached_pool = pool;
    }

    pub fn parallelFor(
        self: *WorkStealingJobSystem,
        task_count: usize,
        cancel_token: ?*CancelToken,
        ctx: anytype,
        comptime worker_fn: fn (@TypeOf(ctx), usize) anyerror!void,
    ) !JobStats {
        if (self.attached_pool) |pool| {
            return pool.parallelFor(task_count, cancel_token, ctx, worker_fn);
        }
        const pool = try PersistentThreadPool.createWithMode(self.allocator, self.worker_count, self.deterministic);
        defer pool.deinit();
        return pool.parallelFor(task_count, cancel_token, ctx, worker_fn);
    }
};

// ============================================================================
// Embedded R10 Unit, Borrow-Conflict, Dynamic SoA, Conflict-Graph & Pool Tests
// ============================================================================
test "R10 ECS archetype storage, generation handles, structural migration, serialization, and BorrowConflict rejection" {
    const allocator = std.testing.allocator;
    var world = EcsWorld.init(allocator);
    defer world.deinit();

    const e1 = try world.spawn(COMP_POS, .{ .x = 1.5, .y = 2.5 }, null, null);
    const e2 = try world.spawn(COMP_POS | COMP_VEL, .{ .x = 10, .y = 20 }, .{ .x = 3, .y = -4 }, null);

    try world.addComponent(e1, COMP_TAG, null, .{ .kind = 42 });
    const p1 = try world.getPosition(e1);
    const t1 = try world.getTag(e1);
    try std.testing.expectEqual(@as(f32, 1.5), p1.x);
    try std.testing.expectEqual(@as(i32, 42), t1.kind);

    try world.removeComponent(e1, COMP_TAG);
    try std.testing.expectError(error.ComponentMissing, world.getTag(e1));
    try std.testing.expectEqual(@as(f32, 1.5), (try world.getPosition(e1)).x);

    try world.despawn(e1);
    try std.testing.expectError(error.StaleEntity, world.getPosition(e1));

    const e3 = try world.spawn(COMP_POS | COMP_VEL, .{ .x = 5, .y = 6 }, .{ .x = 1, .y = 2 }, null);
    try std.testing.expectEqual(e1.index, e3.index);
    try std.testing.expect(e3.generation != e1.generation);
    try std.testing.expectError(error.StaleEntity, world.getPosition(e1));

    const snap = try world.serialize(allocator);
    defer allocator.free(snap);
    var restored = try EcsWorld.deserialize(allocator, snap);
    defer restored.deinit();
    try std.testing.expectEqual(world.live_count, restored.live_count);

    const bad_snap = try allocator.dupe(u8, snap);
    defer allocator.free(bad_snap);
    std.mem.writeInt(u32, bad_snap[12..16], 0x8000, .little);
    try std.testing.expectError(error.CorruptSnapshot, EcsWorld.deserialize(allocator, bad_snap));

    var chunks: std.ArrayListUnmanaged(*Chunk) = .empty;
    defer chunks.deinit(allocator);
    try world.queryChunks(COMP_POS | COMP_VEL, &chunks);
    try std.testing.expect(chunks.items.len == 1);
    const c = chunks.items[0];
    try c.acquireWritePos();
    try std.testing.expectError(error.BorrowConflict, c.acquireReadPos());
    try std.testing.expectError(error.BorrowConflict, c.acquireWritePos());
    c.releaseWritePos();
    try c.acquireReadPos();
    try c.acquireReadPos();
    try std.testing.expectError(error.BorrowConflict, c.acquireWritePos());
    c.releaseReadPos();
    c.releaseReadPos();
    _ = e2;
}

test "R10 Batch SIMD Interpreter preserves exact first-failure index and prior writes (no post-trap pollution)" {
    var dst = [_]i32{ -1, -1, -1, -1, -1, -1, -1, -1, -1, -1 };
    const num = [_]i32{ 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000 };
    const den = [_]i32{ 2, 4, 5, 8, 10, 20, 0, 40, 50, 100 };

    const out = runBatchSimdCheckedDivI32(&dst, &num, &den);
    try std.testing.expect(out.used_simd);
    try std.testing.expect(out.trapped);
    try std.testing.expectEqual(@as(usize, 6), out.first_trap_index);
    try std.testing.expectEqual(@as(i32, 50), dst[0]);
    try std.testing.expectEqual(@as(i32, 50), dst[1]);
    try std.testing.expectEqual(@as(i32, 60), dst[2]);
    try std.testing.expectEqual(@as(i32, 50), dst[3]);
    try std.testing.expectEqual(@as(i32, 50), dst[4]);
    try std.testing.expectEqual(@as(i32, 30), dst[5]);
    for (6..10) |k| try std.testing.expectEqual(@as(i32, -1), dst[k]);

    var aliased = [_]i32{ 100, 200, 300, 400, 500, 600, 700, 800 };
    const alias_out = runBatchSimdCheckedDivI32(&aliased, &aliased, den[0..8]);
    try std.testing.expect(!alias_out.used_simd);
    try std.testing.expect(alias_out.trapped);
    try std.testing.expectEqual(@as(usize, 6), alias_out.first_trap_index);
}

test "R10 PersistentThreadPool reuse (zero per-dispatch OS thread spawn), deterministic fallback, cancellation & error propagation" {
    const allocator = std.testing.allocator;
    const pool = try PersistentThreadPool.create(allocator, 4);
    defer pool.deinit();

    try std.testing.expectEqual(@as(usize, 3), pool.getSpawnedThreadCount());
    var sums = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** 64;
    const PoolCtx = struct {
        out: *[64]std.atomic.Value(u32),
        fn run(c: @This(), idx: usize) !void {
            _ = c.out[idx].fetchAdd(1, .acq_rel);
        }
    };

    // Execute 6 consecutive batches on the SAME live OS worker threads!
    var first_tids: [4]u32 = .{ 0, 0, 0, 0 };
    var total_stolen: usize = 0;
    for (0..6) |iter| {
        const st = try pool.parallelFor(64, null, PoolCtx{ .out = &sums }, PoolCtx.run);
        try std.testing.expectEqual(@as(usize, 64), st.tasks_completed);
        total_stolen += st.tasks_stolen;
        if (iter == 0) {
            for (0..4) |w| first_tids[w] = pool.getWorkerThreadId(w);
        } else {
            for (0..4) |w| {
                try std.testing.expectEqual(first_tids[w], pool.getWorkerThreadId(w));
            }
        }
    }
    try std.testing.expectEqual(@as(u64, 6), pool.getTotalDispatches());
    try std.testing.expectEqual(@as(usize, 3), pool.getSpawnedThreadCount());
    try std.testing.expect(total_stolen > 0);
    for (&sums) |*s| try std.testing.expectEqual(@as(u32, 6), s.load(.acquire));

    // Cooperative cancellation
    var ct = CancelToken{};
    ct.cancel();
    const cstats = try pool.parallelFor(64, &ct, PoolCtx{ .out = &sums }, PoolCtx.run);
    try std.testing.expect(cstats.cancelled);
    try std.testing.expectEqual(@as(usize, 0), cstats.tasks_completed);

    // Worker error propagation
    const FailCtx = struct {
        fn exec(_: @This(), idx: usize) !void {
            if (idx == 5) return error.SimulatedWorkerFault;
        }
    };
    try std.testing.expectError(error.JobFailed, pool.parallelFor(16, null, FailCtx{}, FailCtx.exec));

    // Deterministic single-thread fallback mode (0 OS background threads, exact 0..N order!)
    const det_pool = try PersistentThreadPool.createWithMode(allocator, 4, true);
    defer det_pool.deinit();
    try std.testing.expectEqual(@as(usize, 0), det_pool.getSpawnedThreadCount());
    var order: [16]usize = undefined;
    var pos: usize = 0;
    const OrderCtx = struct {
        order: *[16]usize,
        pos: *usize,
        fn run(c: @This(), idx: usize) !void {
            c.order[c.pos.*] = idx;
            c.pos.* += 1;
        }
    };
    const det_st = try det_pool.parallelFor(16, null, OrderCtx{ .order = &order, .pos = &pos }, OrderCtx.run);
    try std.testing.expect(det_st.deterministic);
    try std.testing.expectEqual(@as(usize, 1), det_st.distinct_workers);
    for (0..16) |k| try std.testing.expectEqual(k, order[k]);
}

test "R10 DynamicEcsWorld arbitrary ComponentSchema, SoA storage, structural add/remove migration, borrow conflicts & snapshot roundtrip" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    // Register arbitrary compiled @component schemas covering f32, f64, i32, u32, i64, u64, bool!
    const transform_id = try world.registerComponentSchema("Transform", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
        .{ .name = "precise_z", .kind = .f64 },
    });
    const stats_id = try world.registerComponentSchema("CombatStats", &.{
        .{ .name = "hp", .kind = .i32 },
        .{ .name = "shield", .kind = .u32 },
        .{ .name = "xp", .kind = .i64 },
        .{ .name = "flags", .kind = .u64 },
        .{ .name = "alive", .kind = .bool },
    });
    const buff_id = try world.registerComponentSchema("Buff", &.{
        .{ .name = "mult", .kind = .f32 },
    });

    // Verify DataLayout-computed field offsets & stride
    const t_schema = world.getSchema(transform_id).?;
    try std.testing.expectEqual(@as(usize, 0), t_schema.fields[0].offset);
    try std.testing.expectEqual(@as(usize, 4), t_schema.fields[1].offset);
    try std.testing.expectEqual(@as(usize, 8), t_schema.fields[2].offset);
    try std.testing.expectEqual(@as(usize, 16), t_schema.stride);
    try std.testing.expectEqual(@as(usize, 8), t_schema.alignment);

    const e0 = try world.spawn(DynamicEcsWorld.maskFor(transform_id) | DynamicEcsWorld.maskFor(stats_id));
    const e1 = try world.spawn(DynamicEcsWorld.maskFor(transform_id) | DynamicEcsWorld.maskFor(stats_id));
    try world.setFieldF32(e0, transform_id, 0, 12.5);
    try world.setFieldF32(e0, transform_id, 1, -3.25);
    try world.setFieldF64(e0, transform_id, 2, 1024.125);
    try world.setFieldI32(e0, stats_id, 0, 100);
    try world.setFieldU32(e0, stats_id, 1, 50);
    try world.setFieldI64(e0, stats_id, 2, -9000000000);
    try world.setFieldU64(e0, stats_id, 3, 0xCAFEBABE12345678);
    try world.setFieldBool(e0, stats_id, 4, true);

    try world.setFieldF32(e1, transform_id, 0, 7.0);
    try world.setFieldI32(e1, stats_id, 0, 80);

    // Structural addComponent migrating arbitrary columns (preserves ALL Transform & CombatStats fields!)
    try world.addComponent(e0, buff_id, null);
    try world.setFieldF32(e0, buff_id, 0, 2.5);
    try std.testing.expect(try world.hasComponent(e0, buff_id));
    try std.testing.expectEqual(@as(f32, 12.5), try world.getFieldF32(e0, transform_id, 0));
    try std.testing.expectEqual(@as(f64, 1024.125), try world.getFieldF64(e0, transform_id, 2));
    try std.testing.expectEqual(@as(i64, -9000000000), try world.getFieldI64(e0, stats_id, 2));
    try std.testing.expectEqual(@as(u64, 0xCAFEBABE12345678), try world.getFieldU64(e0, stats_id, 3));
    try std.testing.expectEqual(true, try world.getFieldBool(e0, stats_id, 4));
    try std.testing.expectEqual(@as(f32, 2.5), try world.getFieldF32(e0, buff_id, 0));
    // Duplicate addComponent rejected!
    try std.testing.expectError(error.ComponentAlreadyPresent, world.addComponent(e0, buff_id, null));

    // Structural removeComponent migrating back while preserving Transform & CombatStats!
    try world.removeComponent(e0, buff_id);
    try std.testing.expect(!(try world.hasComponent(e0, buff_id)));
    try std.testing.expectEqual(@as(f32, 12.5), try world.getFieldF32(e0, transform_id, 0));
    try std.testing.expectEqual(@as(u32, 50), try world.getFieldU32(e0, stats_id, 1));
    // Removing missing component rejected!
    try std.testing.expectError(error.ComponentMissing, world.removeComponent(e0, buff_id));

    // Borrow conflict guard on structural operations & concurrent column locks
    var chunks: std.ArrayListUnmanaged(*DynamicChunk) = .empty;
    defer chunks.deinit(allocator);
    try world.queryChunks(DynamicEcsWorld.maskFor(transform_id), &chunks);
    const tcol = chunks.items[0].findColumn(transform_id).?;
    try tcol.acquireWrite();
    try std.testing.expectError(error.BorrowConflict, tcol.acquireRead());
    try std.testing.expectError(error.BorrowConflict, tcol.acquireWrite());
    try std.testing.expectError(error.BorrowConflict, world.addComponent(e0, buff_id, null));
    try std.testing.expectError(error.BorrowConflict, world.despawn(e0));
    tcol.releaseWrite();

    // Deterministic snapshot serialization + deserialization + tamper rejection!
    const snap = try world.serialize(allocator);
    defer allocator.free(snap);
    var restored = try DynamicEcsWorld.deserialize(allocator, snap);
    defer restored.deinit();
    try std.testing.expectEqual(world.live_count, restored.live_count);
    try std.testing.expectEqual(world.schemas.items.len, restored.schemas.items.len);
    const re_snap = try restored.serialize(allocator);
    defer allocator.free(re_snap);
    try std.testing.expectEqualSlices(u8, snap, re_snap);

    const tampered = try allocator.dupe(u8, snap);
    defer allocator.free(tampered);
    tampered[tampered.len - 1] ^= 0xFF;
    try std.testing.expectError(error.CorruptSnapshot, DynamicEcsWorld.deserialize(allocator, tampered));

    // Stale entity generation check after despawn
    try world.despawn(e1);
    try std.testing.expectError(error.StaleEntity, world.getFieldF32(e1, transform_id, 0));
}

test "R10 Arbitrary @system conflict-graph wave scheduling, SIMD batch execution, and exact first-trap preservation" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_id = try world.registerComponentSchema("Position", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const vel_id = try world.registerComponentSchema("Velocity", &.{
        .{ .name = "vx", .kind = .f32 },
        .{ .name = "vy", .kind = .f32 },
    });
    const hp_id = try world.registerComponentSchema("Health", &.{
        .{ .name = "hp", .kind = .i32 },
        .{ .name = "regen", .kind = .i32 },
    });
    const ratio_id = try world.registerComponentSchema("Ratio", &.{
        .{ .name = "num", .kind = .i32 },
        .{ .name = "den", .kind = .i32 },
        .{ .name = "out", .kind = .i32 },
    });

    const all_mask = DynamicEcsWorld.maskFor(pos_id) | DynamicEcsWorld.maskFor(vel_id) | DynamicEcsWorld.maskFor(hp_id);
    var handles: [256]EntityHandle = undefined;
    for (0..256) |i| {
        const e = try world.spawn(all_mask);
        handles[i] = e;
        const fi: f32 = @floatFromInt(i);
        try world.setFieldF32(e, pos_id, 0, fi);
        try world.setFieldF32(e, pos_id, 1, fi * 2.0);
        try world.setFieldF32(e, vel_id, 0, 2.0);
        try world.setFieldF32(e, vel_id, 1, -1.0);
        try world.setFieldI32(e, hp_id, 0, 50);
        try world.setFieldI32(e, hp_id, 1, 5);
    }

    // 3 systems:
    //   sys0 (integrate): Write<Position>, Read<Velocity>
    //   sys1 (regen):     Write<Health>,   Read<Velocity>  -> NO conflict with sys0 (shared Read<Velocity>!) -> SAME Wave 0!
    //   sys2 (dampen):    Write<Position>                  -> Conflicts with sys0 -> Wave 1!
    const sys0_ops = [_]ChunkBatchOp{
        .{ .kind = .f32_scale_add, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 1, .field_idx = 0 }, .param_idx = 0 },
        .{ .kind = .f32_scale_add, .dst = .{ .access_idx = 0, .field_idx = 1 }, .a = .{ .access_idx = 1, .field_idx = 1 }, .param_idx = 0 },
    };
    const sys1_ops = [_]ChunkBatchOp{
        .{ .kind = .i32_add, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .b = .{ .access_idx = 0, .field_idx = 1 } },
    };
    const sys2_ops = [_]ChunkBatchOp{
        .{ .kind = .f32_mul_scalar, .dst = .{ .access_idx = 0, .field_idx = 0 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .param_idx = 0 },
    };

    const systems = [_]SystemDesc{
        .{
            .name = "integrate",
            .accesses = &.{ .{ .comp_id = pos_id, .access = .write }, .{ .comp_id = vel_id, .access = .read } },
            .kernel = .{ .bytecode_ops = &sys0_ops },
            .params_f32 = &.{0.5},
        },
        .{
            .name = "regen",
            .accesses = &.{ .{ .comp_id = hp_id, .access = .write }, .{ .comp_id = vel_id, .access = .read } },
            .kernel = .{ .bytecode_ops = &sys1_ops },
        },
        .{
            .name = "dampen",
            .accesses = &.{.{ .comp_id = pos_id, .access = .write }},
            .kernel = .{ .bytecode_ops = &sys2_ops },
            .params_f32 = &.{2.0},
        },
    };

    var sched = try buildConflictGraphSchedule(allocator, &systems);
    defer sched.deinit();
    try std.testing.expectEqual(@as(usize, 2), sched.waves.len);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, sched.waves[0]);
    try std.testing.expectEqualSlices(usize, &.{2}, sched.waves[1]);
    try std.testing.expectEqual(@as(usize, 1), sched.conflicts.len);

    // Reject intra-system Read/Write alias conflict statically!
    const bad_systems = [_]SystemDesc{
        .{
            .name = "bad_alias",
            .accesses = &.{ .{ .comp_id = pos_id, .access = .write }, .{ .comp_id = pos_id, .access = .read } },
            .kernel = .{ .bytecode_ops = &sys0_ops },
        },
    };
    try std.testing.expectError(error.BorrowConflict, buildConflictGraphSchedule(allocator, &bad_systems));

    const pool = try PersistentThreadPool.create(allocator, 4);
    defer pool.deinit();
    const stats = try executeSchedule(&world, pool, &sched, null);
    try std.testing.expectEqual(@as(usize, 2), stats.waves_executed);
    try std.testing.expectEqual(@as(usize, 3), stats.systems_executed);
    try std.testing.expect(stats.used_simd);
    try std.testing.expect(!stats.trapped);

    // Entity 10: pos.x = (10 + 2*0.5) * 2 = 22, pos.y = 20 + (-1)*0.5 = 19.5, hp = 55
    try std.testing.expectEqual(@as(f32, 22.0), try world.getFieldF32(handles[10], pos_id, 0));
    try std.testing.expectEqual(@as(f32, 19.5), try world.getFieldF32(handles[10], pos_id, 1));
    try std.testing.expectEqual(@as(i32, 55), try world.getFieldI32(handles[10], hp_id, 0));

    // Exact first-trap + prior-write preservation across multi-op system!
    var trap_handles: [10]EntityHandle = undefined;
    for (0..10) |i| {
        const e = try world.spawn(DynamicEcsWorld.maskFor(ratio_id));
        trap_handles[i] = e;
        try world.setFieldI32(e, ratio_id, 0, @intCast((i + 1) * 100));
        try world.setFieldI32(e, ratio_id, 1, if (i == 6) 0 else @intCast((i + 1) * 2));
        try world.setFieldI32(e, ratio_id, 2, -1);
    }
    const trap_ops = [_]ChunkBatchOp{
        .{ .kind = .i32_checked_div, .dst = .{ .access_idx = 0, .field_idx = 2 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .b = .{ .access_idx = 0, .field_idx = 1 } },
    };
    const trap_sys = [_]SystemDesc{
        .{
            .name = "checked_div",
            .accesses = &.{.{ .comp_id = ratio_id, .access = .write }},
            .kernel = .{ .bytecode_ops = &trap_ops },
        },
    };
    var trap_sched = try buildConflictGraphSchedule(allocator, &trap_sys);
    defer trap_sched.deinit();
    const det_pool = try PersistentThreadPool.createWithMode(allocator, 1, true);
    defer det_pool.deinit();
    const trap_st = try executeSchedule(&world, det_pool, &trap_sched, null);
    try std.testing.expect(trap_st.trapped);
    try std.testing.expectEqual(@as(usize, 6), trap_st.first_trap_row);
    for (0..6) |k| try std.testing.expectEqual(@as(i32, 50), try world.getFieldI32(trap_handles[k], ratio_id, 2));
    for (6..10) |k| try std.testing.expectEqual(@as(i32, -1), try world.getFieldI32(trap_handles[k], ratio_id, 2));
}

test "R10 Multi-chunk deterministic post-trap isolation (70+ entities) & i32_checked_rem MIN_I32 % -1 == 0" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const ratio_id = try world.registerComponentSchema("RatioMultiChunk", &.{
        .{ .name = "num", .kind = .i32 },
        .{ .name = "den", .kind = .i32 },
        .{ .name = "out", .kind = .i32 },
    });
    const rem_id = try world.registerComponentSchema("RemEdge", &.{
        .{ .name = "num", .kind = .i32 },
        .{ .name = "den", .kind = .i32 },
        .{ .name = "out", .kind = .i32 },
    });

    // Spawn 80 entities (> CHUNK_CAP = 64 -> spans 2 chunks: [0..63] and [64..79]).
    // Row 6 in chunk 0 traps on / 0. Every entity at row >= 6 INCLUDING row 65 in chunk 1 MUST remain -1!
    var handles: [80]EntityHandle = undefined;
    for (0..80) |i| {
        const e = try world.spawn(DynamicEcsWorld.maskFor(ratio_id));
        handles[i] = e;
        try world.setFieldI32(e, ratio_id, 0, @intCast((i + 1) * 100));
        try world.setFieldI32(e, ratio_id, 1, if (i == 6) 0 else @intCast((i + 1) * 2));
        try world.setFieldI32(e, ratio_id, 2, -1);
    }

    const div_ops = [_]ChunkBatchOp{
        .{ .kind = .i32_checked_div, .dst = .{ .access_idx = 0, .field_idx = 2 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .b = .{ .access_idx = 0, .field_idx = 1 } },
    };
    const div_sys = [_]SystemDesc{
        .{
            .name = "checked_div_multichunk",
            .accesses = &.{.{ .comp_id = ratio_id, .access = .write }},
            .kernel = .{ .bytecode_ops = &div_ops },
        },
    };
    var div_sched = try buildConflictGraphSchedule(allocator, &div_sys);
    defer div_sched.deinit();
    const det_pool = try PersistentThreadPool.createWithMode(allocator, 1, true);
    defer det_pool.deinit();

    const div_st = try executeSchedule(&world, det_pool, &div_sched, null);
    try std.testing.expect(div_st.trapped);
    try std.testing.expectEqual(@as(usize, 6), div_st.first_trap_row);
    try std.testing.expectEqual(@as(usize, 1), div_st.chunks_processed);
    for (0..6) |k| try std.testing.expectEqual(@as(i32, 50), try world.getFieldI32(handles[k], ratio_id, 2));
    for (6..80) |k| try std.testing.expectEqual(@as(i32, -1), try world.getFieldI32(handles[k], ratio_id, 2));
    // Specifically verify row 65 in chunk 1 was NOT overwritten!
    try std.testing.expectEqual(@as(i32, -1), try world.getFieldI32(handles[65], ratio_id, 2));

    // Verify i32_checked_rem: MIN_I32 % -1 == 0 (no trap!), while % 0 still traps with prior writes preserved!
    var rem_handles: [10]EntityHandle = undefined;
    const nums = [_]i32{ 17, std.math.minInt(i32), -25, 100, 7, std.math.minInt(i32), 42, 99, 12, 8 };
    const dens = [_]i32{ 5, -1, 4, 7, 3, -1, 0, 10, 5, 2 };
    for (0..10) |i| {
        const e = try world.spawn(DynamicEcsWorld.maskFor(rem_id));
        rem_handles[i] = e;
        try world.setFieldI32(e, rem_id, 0, nums[i]);
        try world.setFieldI32(e, rem_id, 1, dens[i]);
        try world.setFieldI32(e, rem_id, 2, -999);
    }
    const rem_ops = [_]ChunkBatchOp{
        .{ .kind = .i32_checked_rem, .dst = .{ .access_idx = 0, .field_idx = 2 }, .a = .{ .access_idx = 0, .field_idx = 0 }, .b = .{ .access_idx = 0, .field_idx = 1 } },
    };
    const rem_sys = [_]SystemDesc{
        .{
            .name = "checked_rem_r01",
            .accesses = &.{.{ .comp_id = rem_id, .access = .write }},
            .kernel = .{ .bytecode_ops = &rem_ops },
        },
    };
    var rem_sched = try buildConflictGraphSchedule(allocator, &rem_sys);
    defer rem_sched.deinit();

    const rem_st = try executeSchedule(&world, det_pool, &rem_sched, null);
    try std.testing.expect(rem_st.trapped);
    try std.testing.expectEqual(@as(usize, 6), rem_st.first_trap_row);
    try std.testing.expectEqual(@as(i32, 2), try world.getFieldI32(rem_handles[0], rem_id, 2));
    try std.testing.expectEqual(@as(i32, 0), try world.getFieldI32(rem_handles[1], rem_id, 2)); // MIN_I32 % -1 == 0!
    try std.testing.expectEqual(@as(i32, -1), try world.getFieldI32(rem_handles[2], rem_id, 2));
    try std.testing.expectEqual(@as(i32, 2), try world.getFieldI32(rem_handles[3], rem_id, 2));
    try std.testing.expectEqual(@as(i32, 1), try world.getFieldI32(rem_handles[4], rem_id, 2));
    try std.testing.expectEqual(@as(i32, 0), try world.getFieldI32(rem_handles[5], rem_id, 2)); // MIN_I32 % -1 == 0 in second stripe!
    for (6..10) |k| try std.testing.expectEqual(@as(i32, -999), try world.getFieldI32(rem_handles[k], rem_id, 2));
}
