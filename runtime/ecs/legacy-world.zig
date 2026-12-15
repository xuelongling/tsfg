// SPDX-License-Identifier: MIT
//! Legacy fixed-schema ECS archetype storage (`EcsWorld`, `Chunk`) and shared ECS core types.
const std = @import("std");

pub const EcsError = error{
    StaleEntity,
    ComponentMissing,
    ComponentAlreadyPresent,
    BorrowConflict,
    InvalidChunkState,
    InvalidSchema,
    FieldOutOfBounds,
    FieldTypeMismatch,
    UnknownComponent,
    StrippedMetadata,
    UnknownField,
    TweakTypeRange,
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

pub const EntityRecord = struct {
    generation: u32 = 1,
    alive: bool = false,
    arch_idx: usize = 0,
    chunk_idx: usize = 0,
    row: usize = 0,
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
        if (self.pos_writer.load(.seq_cst)) return error.BorrowConflict;
        _ = self.pos_readers.fetchAdd(1, .seq_cst);
        if (self.pos_writer.load(.seq_cst)) {
            _ = self.pos_readers.fetchSub(1, .seq_cst);
            return error.BorrowConflict;
        }
    }

    pub fn releaseReadPos(self: *Chunk) void {
        _ = self.pos_readers.fetchSub(1, .seq_cst);
    }

    pub fn acquireWritePos(self: *Chunk) EcsError!void {
        if (self.pos_writer.cmpxchgStrong(false, true, .seq_cst, .seq_cst) != null) {
            return error.BorrowConflict;
        }
        if (self.pos_readers.load(.seq_cst) > 0) {
            self.pos_writer.store(false, .seq_cst);
            return error.BorrowConflict;
        }
    }

    pub fn releaseWritePos(self: *Chunk) void {
        self.pos_writer.store(false, .seq_cst);
    }

    pub fn acquireReadVel(self: *Chunk) EcsError!void {
        if (self.vel_writer.load(.seq_cst)) return error.BorrowConflict;
        _ = self.vel_readers.fetchAdd(1, .seq_cst);
        if (self.vel_writer.load(.seq_cst)) {
            _ = self.vel_readers.fetchSub(1, .seq_cst);
            return error.BorrowConflict;
        }
    }

    pub fn releaseReadVel(self: *Chunk) void {
        _ = self.vel_readers.fetchSub(1, .seq_cst);
    }

    pub fn acquireWriteVel(self: *Chunk) EcsError!void {
        if (self.vel_writer.cmpxchgStrong(false, true, .seq_cst, .seq_cst) != null) {
            return error.BorrowConflict;
        }
        if (self.vel_readers.load(.seq_cst) > 0) {
            self.vel_writer.store(false, .seq_cst);
            return error.BorrowConflict;
        }
    }

    pub fn releaseWriteVel(self: *Chunk) void {
        self.vel_writer.store(false, .seq_cst);
    }

    pub fn hasActiveBorrows(self: *const Chunk) bool {
        return self.pos_writer.load(.seq_cst) or
            self.vel_writer.load(.seq_cst) or
            self.pos_readers.load(.seq_cst) > 0 or
            self.vel_readers.load(.seq_cst) > 0;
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

    pub fn hasAnyActiveBorrows(self: *const EcsWorld) bool {
        for (self.archetypes.items) |*a| {
            for (a.chunks.items) |c| {
                if (c.hasActiveBorrows()) return true;
            }
        }
        return false;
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
