// SPDX-License-Identifier: MIT
//! Dynamic Schema-Driven SoA ECS Archetype Storage (`DynamicEcsWorld`, `DynamicChunk`, `DynamicColumn`).
const std = @import("std");
const legacy = @import("legacy-world.zig");
const tweak_tx = @import("tweak-tx.zig");

const EcsError = legacy.EcsError;
const EntityHandle = legacy.EntityHandle;
const EntityRecord = legacy.EntityRecord;
pub const CHUNK_CAP = legacy.CHUNK_CAP;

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
    fixed_blob = 11,

    pub fn byteSize(self: ComponentFieldKind) usize {
        return switch (self) {
            .bool, .i8, .u8 => 1,
            .i16, .u16 => 2,
            .f32, .i32, .u32 => 4,
            .f64, .i64, .u64 => 8,
            .fixed_blob => 0,
        };
    }

    pub fn alignment(self: ComponentFieldKind) usize {
        return switch (self) {
            .fixed_blob => 16,
            else => self.byteSize(),
        };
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
        if (std.mem.eql(u8, name, "fixed_blob")) return .fixed_blob;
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
    fixed_blob: []const u8,
};

pub const ComponentFieldInit = struct {
    name: []const u8,
    kind: ComponentFieldKind,
    offset: ?usize = null,
    byte_size: u32 = 0,
    align_bytes: u16 = 0,
};

pub const ComponentFieldSpec = struct {
    name: []const u8,
    kind: ComponentFieldKind,
    offset: usize,
    byte_size: u32 = 0,
    align_bytes: u16 = 0,

    pub inline fn fieldByteSize(self: ComponentFieldSpec) usize {
        return if (self.kind == .fixed_blob) self.byte_size else self.kind.byteSize();
    }

    pub inline fn fieldAlignment(self: ComponentFieldSpec) usize {
        return if (self.kind == .fixed_blob) (if (self.align_bytes == 0) 16 else self.align_bytes) else self.kind.alignment();
    }

    pub inline fn fieldColStride(self: ComponentFieldSpec) usize {
        if (self.kind != .fixed_blob) return self.kind.byteSize();
        const a = @min(self.fieldAlignment(), @as(usize, 16));
        return alignUp(self.byte_size, a);
    }
};

pub const ComponentSchema = struct {
    id: u32,
    name: []const u8,
    stride: usize,
    alignment: usize,
    fields: []ComponentFieldSpec,
    metadata_stripped: bool = false,
    schema_version: u64 = 1,
    schema_hash: [32]u8 = @splat(0),

    pub fn findField(self: *const ComponentSchema, field_name: []const u8) ?usize {
        for (self.fields, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, field_name)) return i;
        }
        return null;
    }

    pub fn computeSchemaHash(
        name: []const u8,
        stride: usize,
        alignment: usize,
        fields: []const ComponentFieldSpec,
    ) [32]u8 {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        var buf8: [8]u8 = undefined;
        h.update("tsfg.ecs.schema.v1\x00");
        std.mem.writeInt(u64, &buf8, @intCast(name.len), .little);
        h.update(&buf8);
        h.update(name);
        std.mem.writeInt(u64, &buf8, @intCast(stride), .little);
        h.update(&buf8);
        std.mem.writeInt(u64, &buf8, @intCast(alignment), .little);
        h.update(&buf8);
        std.mem.writeInt(u64, &buf8, @intCast(fields.len), .little);
        h.update(&buf8);
        for (fields) |f| {
            std.mem.writeInt(u64, &buf8, @intCast(f.name.len), .little);
            h.update(&buf8);
            h.update(f.name);
            const kbyte = [1]u8{@intFromEnum(f.kind)};
            h.update(&kbyte);
            std.mem.writeInt(u64, &buf8, @intCast(f.offset), .little);
            h.update(&buf8);
            if (f.kind == .fixed_blob) {
                var b4: [4]u8 = undefined;
                var b2: [2]u8 = undefined;
                std.mem.writeInt(u32, &b4, f.byte_size, .little);
                std.mem.writeInt(u16, &b2, f.align_bytes, .little);
                h.update(&b4);
                h.update(&b2);
            }
        }
        var out: [32]u8 = undefined;
        h.final(&out);
        return out;
    }
};

/// Backward-compatible alias for legacy callers.
pub const DynamicComponentDesc = ComponentSchema;

pub const DynamicColumn = struct {
    comp_id: u32,
    stride: usize,
    data: []u8, // CHUNK_CAP * stride packed view for AoS byte interop
    field_specs: []const ComponentFieldSpec = &.{},
    field_buffers: [][]align(16) u8 = &.{}, // True contiguous 16/64-byte-aligned SoA array per field!
    owns_data: bool = true,
    owns_field_buffers: bool = true,
    last_changed_tick: u64 = 0,
    cow_epoch: u64 = 0,
    readers: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    writer: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn markChanged(self: *DynamicColumn, tick: u64) void {
        if (tick > self.last_changed_tick) self.last_changed_tick = tick;
    }

    pub fn lastChangedTick(self: *const DynamicColumn) u64 {
        return self.last_changed_tick;
    }

    pub fn acquireRead(self: *DynamicColumn) EcsError!void {
        if (self.writer.load(.seq_cst)) return error.BorrowConflict;
        _ = self.readers.fetchAdd(1, .seq_cst);
        if (self.writer.load(.seq_cst)) {
            _ = self.readers.fetchSub(1, .seq_cst);
            return error.BorrowConflict;
        }
    }

    pub fn releaseRead(self: *DynamicColumn) void {
        _ = self.readers.fetchSub(1, .seq_cst);
    }

    pub fn acquireWrite(self: *DynamicColumn) EcsError!void {
        if (self.writer.cmpxchgStrong(false, true, .seq_cst, .seq_cst) != null) return error.BorrowConflict;
        if (self.readers.load(.seq_cst) > 0) {
            self.writer.store(false, .seq_cst);
            return error.BorrowConflict;
        }
    }

    pub fn releaseWrite(self: *DynamicColumn) void {
        self.writer.store(false, .seq_cst);
    }

    pub fn isBorrowed(self: *const DynamicColumn) bool {
        return self.writer.load(.seq_cst) or self.readers.load(.seq_cst) > 0;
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
            const fsz = f.fieldByteSize();
            const src_off = row * f.fieldColStride();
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
            const fsz = f.fieldByteSize();
            const dst_off = row * f.fieldColStride();
            @memcpy(self.field_buffers[fi][dst_off .. dst_off + fsz], self.data[base + f.offset .. base + f.offset + fsz]);
        }
    }

    fn copyRowFrom(dst: *DynamicColumn, dst_row: usize, src: *const DynamicColumn, src_row: usize) void {
        const dst_off = dst_row * dst.stride;
        const src_off = src_row * src.stride;
        @memcpy(dst.data[dst_off .. dst_off + dst.stride], src.data[src_off .. src_off + src.stride]);
        for (dst.field_specs, 0..) |f, fi| {
            const fsz = f.fieldByteSize();
            const cstride = f.fieldColStride();
            @memcpy(
                dst.field_buffers[fi][dst_row * cstride .. dst_row * cstride + fsz],
                src.field_buffers[fi][src_row * cstride .. src_row * cstride + fsz],
            );
        }
    }

    pub const DetachedColumnBuffers = struct {
        data: []u8,
        field_buffers: [][]align(16) u8,
        owns_data: bool = true,
        owns_field_buffers: bool = true,
    };

    /// Infallible Phase-2 commit swap of both AoS `data` and 16B-aligned SoA `field_buffers`.
    pub fn swapBuffersAtomic(
        self: *DynamicColumn,
        new_stride: usize,
        new_data: []u8,
        new_field_specs: []const ComponentFieldSpec,
        new_field_buffers: [][]align(16) u8,
        tick: u64,
    ) DetachedColumnBuffers {
        const old = DetachedColumnBuffers{
            .data = self.data,
            .field_buffers = self.field_buffers,
            .owns_data = self.owns_data,
            .owns_field_buffers = self.owns_field_buffers,
        };
        self.stride = new_stride;
        self.data = new_data;
        self.field_specs = new_field_specs;
        self.field_buffers = new_field_buffers;
        self.owns_data = true;
        self.owns_field_buffers = true;
        self.markChanged(tick);
        return old;
    }

    fn zeroRow(self: *DynamicColumn, row: usize) void {
        const off = row * self.stride;
        @memset(self.data[off .. off + self.stride], 0);
        for (self.field_specs, 0..) |f, fi| {
            const fsz = f.fieldByteSize();
            const cstride = f.fieldColStride();
            @memset(self.field_buffers[fi][row * cstride .. row * cstride + fsz], 0);
        }
    }
};

pub const DynamicChunk = struct {
    chunk_id: u64 = 0,
    mask: u64,
    len: usize = 0,
    entities: [CHUNK_CAP]EntityHandle = undefined,
    columns: []DynamicColumn,
    slab_backing: ?[]align(64) u8 = null,
    cow_epoch: u64 = 0,

    pub fn markAllColumnsChanged(self: *DynamicChunk, tick: u64) void {
        for (self.columns) |*col| col.markChanged(tick);
    }

    pub fn findColumnIndex(self: *const DynamicChunk, comp_id: u32) ?usize {
        for (self.columns, 0..) |col, i| {
            if (col.comp_id == comp_id) return i;
        }
        return null;
    }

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

pub const DynamicArchetype = struct {
    mask: u64,
    chunks: std.ArrayList(*DynamicChunk) = .empty,
    pooled_chunks: std.ArrayList(*DynamicChunk) = .empty,
    super_slabs: std.ArrayList([]align(64) u8) = .empty,
    next_batch_chunks: usize = 1,

    fn deinit(self: *DynamicArchetype, allocator: std.mem.Allocator) void {
        for (self.chunks.items) |c| {
            for (c.columns) |col| {
                if (col.owns_field_buffers) {
                    for (col.field_buffers) |fb| allocator.free(fb);
                }
                if (col.field_buffers.len > 0) allocator.free(col.field_buffers);
                if (col.owns_data) allocator.free(col.data);
            }
            if (c.slab_backing) |sb| allocator.free(sb);
            allocator.free(c.columns);
            allocator.destroy(c);
        }
        self.chunks.deinit(allocator);
        for (self.pooled_chunks.items) |c| {
            for (c.columns) |col| {
                if (col.owns_field_buffers) {
                    for (col.field_buffers) |fb| allocator.free(fb);
                }
                if (col.field_buffers.len > 0) allocator.free(col.field_buffers);
                if (col.owns_data) allocator.free(col.data);
            }
            allocator.free(c.columns);
            allocator.destroy(c);
        }
        self.pooled_chunks.deinit(allocator);
        for (self.super_slabs.items) |sb| allocator.free(sb);
        self.super_slabs.deinit(allocator);
    }
};

fn alignUp(val: usize, align_val: usize) usize {
    return (val + align_val - 1) & ~(align_val - 1);
}

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) EcsError!void {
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

pub const CowDetachHook = struct {
    ctx: *anyopaque,
    on_col_write: *const fn (ctx: *anyopaque, world: *DynamicEcsWorld, chunk: *DynamicChunk, col_idx: usize) EcsError!void,
    on_chunk_write: *const fn (ctx: *anyopaque, world: *DynamicEcsWorld, chunk: *DynamicChunk) EcsError!void,
    on_dir_write: *const fn (ctx: *anyopaque, world: *DynamicEcsWorld, entity_idx: u32) EcsError!void,
    on_structure_write: *const fn (ctx: *anyopaque, world: *DynamicEcsWorld, arch_idx: usize, touch_free_list: bool) EcsError!void,
};

pub const SpatialCowHook = struct {
    ctx: *anyopaque,
    capture_fn: *const fn (ctx: *anyopaque) EcsError!?*anyopaque,
    restore_fn: *const fn (ctx: *anyopaque, snap: *anyopaque) void,
    release_fn: *const fn (ctx: *anyopaque, snap: *anyopaque) void,
};

pub const DynamicEcsWorld = struct {
    allocator: std.mem.Allocator,
    schemas: std.ArrayList(ComponentSchema) = .empty,
    archetypes: std.ArrayList(DynamicArchetype) = .empty,
    records: std.ArrayList(EntityRecord) = .empty,
    free_indices: std.ArrayList(u32) = .empty,
    live_count: usize = 0,
    change_tick: u64 = 0,
    next_chunk_id: u64 = 1,
    structure_epoch: u64 = 0,
    schema_epoch: u64 = 0,
    cow_epoch: u64 = 0,
    cow_hook: ?CowDetachHook = null,
    spatial_cow_hook: ?SpatialCowHook = null,

    pub inline fn notifyColWrite(self: *DynamicEcsWorld, chunk: *DynamicChunk, col_idx: usize) EcsError!void {
        if (self.cow_epoch == 0 or chunk.columns[col_idx].cow_epoch == self.cow_epoch) return;
        if (self.cow_hook) |hook| try hook.on_col_write(hook.ctx, self, chunk, col_idx);
    }

    pub inline fn notifyChunkWrite(self: *DynamicEcsWorld, chunk: *DynamicChunk) EcsError!void {
        if (self.cow_epoch == 0 or chunk.cow_epoch == self.cow_epoch) return;
        if (self.cow_hook) |hook| try hook.on_chunk_write(hook.ctx, self, chunk);
    }

    pub inline fn notifyDirWrite(self: *DynamicEcsWorld, entity_idx: u32) EcsError!void {
        if (self.cow_epoch == 0) return;
        if (self.cow_hook) |hook| try hook.on_dir_write(hook.ctx, self, entity_idx);
    }

    pub inline fn notifyStructureWrite(self: *DynamicEcsWorld, arch_idx: usize, touch_free_list: bool) EcsError!void {
        if (self.cow_epoch == 0) return;
        if (self.cow_hook) |hook| try hook.on_structure_write(hook.ctx, self, arch_idx, touch_free_list);
    }

    pub fn init(allocator: std.mem.Allocator) DynamicEcsWorld {
        return .{ .allocator = allocator };
    }

    pub fn currentTick(self: *const DynamicEcsWorld) u64 {
        return self.change_tick;
    }

    pub fn stateHash(self: *const DynamicEcsWorld) u64 {
        return @import("world-snapshot-cow.zig").worldStateHash(self);
    }

    pub fn nextTick(self: *DynamicEcsWorld) u64 {
        self.change_tick +|= 1;
        return self.change_tick;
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
        self.schema_epoch +%= 1;
        return id;
    }

    /// Register an arbitrary compiled `@component` schema with typed SoA fields (`f32|f64|i32|u32|i64|u64|bool|...`).
    /// Computes exact Win64 DataLayout offsets, alignment, and stride when field offsets are omitted.
    pub fn registerComponentSchema(
        self: *DynamicEcsWorld,
        name: []const u8,
        fields_in: []const ComponentFieldInit,
    ) EcsError!u32 {
        return self.registerComponentSchemaWithOptions(name, fields_in, false);
    }

    pub fn registerComponentSchemaWithOptions(
        self: *DynamicEcsWorld,
        name: []const u8,
        fields_in: []const ComponentFieldInit,
        metadata_stripped: bool,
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
            var eff_byte_size: u32 = 0;
            var eff_align_bytes: u16 = 0;
            const f_align: usize = if (fi.kind == .fixed_blob) blk: {
                if (fi.byte_size == 0 or fi.byte_size > 65536) return error.InvalidSchema;
                const ab: u16 = if (fi.align_bytes == 0) 16 else fi.align_bytes;
                if ((ab & (ab - 1)) != 0 or ab > 16) return error.InvalidSchema;
                eff_byte_size = fi.byte_size;
                eff_align_bytes = ab;
                break :blk ab;
            } else fi.kind.alignment();
            const f_size: usize = if (fi.kind == .fixed_blob) eff_byte_size else fi.kind.byteSize();
            const off = if (fi.offset) |explicit| blk: {
                if ((explicit % f_align) != 0) return error.InvalidSchema;
                if (explicit < cursor) return error.InvalidSchema;
                break :blk explicit;
            } else alignUp(cursor, f_align);
            if (f_align > max_align) max_align = f_align;
            cursor = off + f_size;

            const fname_dup = self.allocator.dupe(u8, fi.name) catch return error.OutOfMemory;
            specs[idx] = .{
                .name = fname_dup,
                .kind = fi.kind,
                .offset = off,
                .byte_size = eff_byte_size,
                .align_bytes = eff_align_bytes,
            };
            built += 1;
        }

        const stride = alignUp(cursor, max_align);
        self.schemas.append(self.allocator, .{
            .id = id,
            .name = name_dup,
            .stride = stride,
            .alignment = max_align,
            .fields = specs,
            .metadata_stripped = metadata_stripped,
            .schema_version = 1,
            .schema_hash = ComponentSchema.computeSchemaHash(name_dup, stride, max_align, specs),
        }) catch return error.OutOfMemory;
        self.schema_epoch +%= 1;
        return id;
    }

    pub fn setComponentMetadataStripped(self: *DynamicEcsWorld, comp_id: u32, stripped: bool) EcsError!void {
        if (comp_id >= self.schemas.items.len) return error.UnknownComponent;
        self.schemas.items[comp_id].metadata_stripped = stripped;
        self.schema_epoch +%= 1;
    }

    /// Transactional two-phase live component field tweak (all-or-nothing across dual SoA + AoS layers).
    pub fn applyComponentTweaks(self: *DynamicEcsWorld, tweaks: []const tweak_tx.ComponentFieldTweak) EcsError!void {
        return tweak_tx.applyComponentTweaks(self, tweaks);
    }

    pub fn applyComponentTweaksWithStats(self: *DynamicEcsWorld, tweaks: []const tweak_tx.ComponentFieldTweak) EcsError!tweak_tx.TweakTxStats {
        return tweak_tx.applyComponentTweaksWithStats(self, tweaks);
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

    pub fn hasActiveBorrowsForComponent(self: *const DynamicEcsWorld, comp_id: u32) bool {
        if (comp_id >= self.schemas.items.len) return false;
        const bit = maskFor(comp_id);
        for (self.archetypes.items) |*arch| {
            if ((arch.mask & bit) == 0) continue;
            for (arch.chunks.items) |chunk| {
                if (chunk.hasActiveBorrows()) return true;
            }
        }
        return false;
    }

    pub fn hasAnyActiveBorrows(self: *const DynamicEcsWorld) bool {
        for (self.archetypes.items) |*arch| {
            for (arch.chunks.items) |chunk| {
                if (chunk.hasActiveBorrows()) return true;
            }
        }
        return false;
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

    pub fn validateEntity(self: *const DynamicEcsWorld, e: EntityHandle) EcsError!*const EntityRecord {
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
        if (col.owns_field_buffers) {
            for (col.field_buffers) |fb| self.allocator.free(fb);
        }
        if (col.field_buffers.len > 0) self.allocator.free(col.field_buffers);
        if (col.owns_data) self.allocator.free(col.data);
    }

    fn allocRow(self: *DynamicEcsWorld, arch_idx: usize) EcsError!struct { chunk_idx: usize, row: usize } {
        const arch = &self.archetypes.items[arch_idx];
        for (arch.chunks.items, 0..) |c, ci| {
            if (c.len < CHUNK_CAP) {
                if (c.hasActiveBorrows()) return error.BorrowConflict;
                try self.notifyChunkWrite(c);
                for (0..c.columns.len) |col_idx| try self.notifyColWrite(c, col_idx);
                const row = c.len;
                c.len += 1;
                for (c.columns) |*col| col.zeroRow(row);
                return .{ .chunk_idx = ci, .row = row };
            }
        }
        if (arch.pooled_chunks.items.len > 0) {
            try self.notifyStructureWrite(arch_idx, false);
            try arch.chunks.ensureUnusedCapacity(self.allocator, 1);
            const chunk = arch.pooled_chunks.pop().?;
            chunk.chunk_id = self.next_chunk_id;
            chunk.len = 1;
            chunk.cow_epoch = 0;
            for (chunk.columns) |*col| {
                col.cow_epoch = 0;
                col.zeroRow(0);
            }
            arch.chunks.appendAssumeCapacity(chunk);
            self.next_chunk_id += 1;
            return .{ .chunk_idx = arch.chunks.items.len - 1, .row = 0 };
        }

        const batch_n = arch.next_batch_chunks;
        var col_count: usize = 0;
        var soa_bytes_per_chunk: usize = 0;
        var aos_bytes_per_chunk: usize = 0;
        for (self.schemas.items, 0..) |*sc, ci| {
            if ((arch.mask & (@as(u64, 1) << @intCast(ci))) != 0) {
                col_count += 1;
                for (sc.fields) |f| {
                    soa_bytes_per_chunk = alignUp(soa_bytes_per_chunk, 64) + CHUNK_CAP * f.fieldColStride();
                }
                aos_bytes_per_chunk = alignUp(aos_bytes_per_chunk, 64) + CHUNK_CAP * sc.stride;
            }
        }
        const soa_region_total = alignUp(soa_bytes_per_chunk, 64) * batch_n;
        const aos_region_total = alignUp(aos_bytes_per_chunk, 64) * batch_n;
        const total_slab_bytes = soa_region_total + aos_region_total;

        try arch.chunks.ensureUnusedCapacity(self.allocator, 1);
        if (batch_n > 1) {
            arch.pooled_chunks.ensureUnusedCapacity(self.allocator, batch_n - 1) catch return error.OutOfMemory;
        }
        if (total_slab_bytes > 0) {
            arch.super_slabs.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
        }

        const slab: ?[]align(64) u8 = if (total_slab_bytes > 0) blk: {
            const mem = self.allocator.alignedAlloc(u8, .@"64", total_slab_bytes) catch return error.OutOfMemory;
            @memset(mem, 0);
            break :blk mem;
        } else null;
        var slab_handed_off = false;
        errdefer if (!slab_handed_off) {
            if (slab) |sb| self.allocator.free(sb);
        };

        var batch_chunks_buf: [64]*DynamicChunk = undefined;
        var built_chunks: usize = 0;
        errdefer if (!slab_handed_off) {
            for (0..built_chunks) |bi| {
                const bc = batch_chunks_buf[bi];
                for (bc.columns) |col| {
                    if (col.field_buffers.len > 0) self.allocator.free(col.field_buffers);
                }
                self.allocator.free(bc.columns);
                self.allocator.destroy(bc);
            }
        };

        const soa_stride_64 = alignUp(soa_bytes_per_chunk, 64);
        const aos_stride_64 = alignUp(aos_bytes_per_chunk, 64);

        for (0..batch_n) |b_idx| {
            const cols = self.allocator.alloc(DynamicColumn, col_count) catch return error.OutOfMemory;
            var built_cols: usize = 0;
            errdefer if (!slab_handed_off) {
                for (0..built_cols) |k| {
                    if (cols[k].field_buffers.len > 0) self.allocator.free(cols[k].field_buffers);
                }
                self.allocator.free(cols);
            };

            var soa_off: usize = b_idx * soa_stride_64;
            var aos_off: usize = soa_region_total + b_idx * aos_stride_64;
            for (self.schemas.items, 0..) |*sc, ci| {
                if ((arch.mask & (@as(u64, 1) << @intCast(ci))) != 0) {
                    var fbufs: [][]align(16) u8 = &.{};
                    if (sc.fields.len > 0) {
                        fbufs = self.allocator.alloc([]align(16) u8, sc.fields.len) catch return error.OutOfMemory;
                        for (sc.fields, 0..) |f, fi| {
                            const fsz = CHUNK_CAP * f.fieldColStride();
                            soa_off = alignUp(soa_off, 64);
                            const raw_slice = slab.?[soa_off .. soa_off + fsz];
                            fbufs[fi] = @alignCast(raw_slice);
                            soa_off += fsz;
                        }
                    }
                    const dsz = CHUNK_CAP * sc.stride;
                    aos_off = alignUp(aos_off, 64);
                    const bytes: []u8 = if (dsz > 0) slab.?[aos_off .. aos_off + dsz] else &.{};
                    aos_off += dsz;

                    cols[built_cols] = .{
                        .comp_id = sc.id,
                        .stride = sc.stride,
                        .data = bytes,
                        .field_specs = sc.fields,
                        .field_buffers = fbufs,
                        .owns_data = false,
                        .owns_field_buffers = false,
                    };
                    built_cols += 1;
                }
            }
            const chunk = self.allocator.create(DynamicChunk) catch return error.OutOfMemory;
            chunk.* = .{ .chunk_id = 0, .mask = arch.mask, .len = 0, .columns = cols, .slab_backing = null };
            batch_chunks_buf[built_chunks] = chunk;
            built_chunks += 1;
        }

        // Commit point: zero error paths remain!
        try self.notifyStructureWrite(arch_idx, false);
        slab_handed_off = true;
        if (slab) |sb| arch.super_slabs.appendAssumeCapacity(sb);
        if (arch.next_batch_chunks < 64) {
            arch.next_batch_chunks = @min(@as(usize, 64), arch.next_batch_chunks * 4);
        }

        // Push chunks [batch_n - 1 .. 1] in reverse onto `pooled_chunks` so pops preserve sequential memory order!
        var rev: usize = batch_n;
        while (rev > 1) {
            rev -= 1;
            arch.pooled_chunks.appendAssumeCapacity(batch_chunks_buf[rev]);
        }
        const first_chunk = batch_chunks_buf[0];
        first_chunk.chunk_id = self.next_chunk_id;
        first_chunk.len = 1;
        arch.chunks.appendAssumeCapacity(first_chunk);
        self.next_chunk_id += 1;
        return .{ .chunk_idx = arch.chunks.items.len - 1, .row = 0 };
    }

    fn swapRemoveRow(self: *DynamicEcsWorld, arch_idx: usize, chunk_idx: usize, row: usize) EcsError!void {
        const chunk = self.archetypes.items[arch_idx].chunks.items[chunk_idx];
        const last = chunk.len - 1;
        try self.notifyChunkWrite(chunk);
        if (row != last) {
            for (0..chunk.columns.len) |ci| try self.notifyColWrite(chunk, ci);
            try self.notifyDirWrite(chunk.entities[last].index);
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
        try self.notifyStructureWrite(arch_idx, true);
        const reusing_free = self.free_indices.items.len > 0;
        const idx: u32 = if (reusing_free) self.free_indices.items[self.free_indices.items.len - 1] else @intCast(self.records.items.len);
        if (reusing_free) try self.notifyDirWrite(idx);
        const loc = try self.allocRow(arch_idx);
        if (reusing_free) {
            _ = self.free_indices.pop();
        } else {
            self.records.append(self.allocator, .{}) catch {
                self.archetypes.items[arch_idx].chunks.items[loc.chunk_idx].len -= 1;
                return error.OutOfMemory;
            };
        }
        const gen = self.records.items[idx].generation;
        const handle = EntityHandle{ .index = idx, .generation = gen };
        self.records.items[idx] = .{
            .generation = gen,
            .alive = true,
            .arch_idx = arch_idx,
            .chunk_idx = loc.chunk_idx,
            .row = loc.row,
        };
        const spawned_chunk = self.archetypes.items[arch_idx].chunks.items[loc.chunk_idx];
        spawned_chunk.entities[loc.row] = handle;
        const tick = self.nextTick();
        spawned_chunk.markAllColumnsChanged(tick);
        self.live_count += 1;
        self.structure_epoch +%= 1;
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

        try self.notifyDirWrite(e.index);
        try self.swapRemoveRow(old_arch, old_chunk_idx, old_row);
        self.records.items[e.index].arch_idx = new_arch;
        self.records.items[e.index].chunk_idx = new_loc.chunk_idx;
        self.records.items[e.index].row = new_loc.row;
        const tick = self.nextTick();
        new_chunk.markAllColumnsChanged(tick);
        self.structure_epoch +%= 1;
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

        try self.notifyDirWrite(e.index);
        try self.swapRemoveRow(old_arch, old_chunk_idx, old_row);
        self.records.items[e.index].arch_idx = new_arch;
        self.records.items[e.index].chunk_idx = new_loc.chunk_idx;
        self.records.items[e.index].row = new_loc.row;
        const tick = self.nextTick();
        new_chunk.markAllColumnsChanged(tick);
        self.structure_epoch +%= 1;
    }

    pub fn hasComponent(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32) EcsError!bool {
        const rec = try self.validateEntity(e);
        if (comp_id >= self.schemas.items.len) return false;
        return (self.archetypes.items[rec.arch_idx].mask & maskFor(comp_id)) != 0;
    }

    pub fn setComponentBytes(self: *DynamicEcsWorld, e: EntityHandle, comp_id: u32, bytes: []const u8) EcsError!void {
        const rec = try self.validateEntity(e);
        const chunk = self.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
        const col_idx = chunk.findColumnIndex(comp_id) orelse return error.ComponentMissing;
        const col = &chunk.columns[col_idx];
        if (bytes.len != col.stride) return error.InvalidChunkState;
        try self.notifyColWrite(chunk, col_idx);
        const off = rec.row * col.stride;
        @memcpy(col.data[off .. off + col.stride], bytes);
        col.scatterRowFromPacked(rec.row);
        const tick = self.nextTick();
        col.markChanged(tick);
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
        const col_idx = chunk.findColumnIndex(comp_id) orelse return error.ComponentMissing;
        const col = &chunk.columns[col_idx];
        if (field_idx >= col.field_specs.len) return error.FieldOutOfBounds;
        const spec = col.field_specs[field_idx];
        if (std.meta.activeTag(val) != spec.kind) return error.FieldTypeMismatch;
        if (spec.kind == .fixed_blob and val.fixed_blob.len != spec.byte_size) return error.FieldTypeMismatch;
        try self.notifyColWrite(chunk, col_idx);

        const fb = col.field_buffers[field_idx];
        if (spec.kind == .fixed_blob) {
            const payload = val.fixed_blob;
            const foff = rec.row * spec.fieldColStride();
            const poff = rec.row * col.stride + spec.offset;
            @memcpy(fb[foff .. foff + payload.len], payload);
            @memcpy(col.data[poff .. poff + payload.len], payload);
            col.markChanged(self.nextTick());
            return;
        }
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
            .fixed_blob => unreachable,
        }
        @memcpy(fb[foff .. foff + fsz], tmp[0..fsz]);
        @memcpy(col.data[poff .. poff + fsz], tmp[0..fsz]);
        const tick = self.nextTick();
        col.markChanged(tick);
    }

    pub fn getFieldValue(self: *const DynamicEcsWorld, e: EntityHandle, comp_id: u32, field_idx: usize) EcsError!FieldValue {
        const rec = try self.validateEntity(e);
        const chunk = self.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
        const col = chunk.findColumnConst(comp_id) orelse return error.ComponentMissing;
        if (field_idx >= col.field_specs.len) return error.FieldOutOfBounds;
        const spec = col.field_specs[field_idx];
        const fb = col.field_buffers[field_idx];
        if (spec.kind == .fixed_blob) {
            const foff = rec.row * spec.fieldColStride();
            return .{ .fixed_blob = fb[foff .. foff + spec.byte_size] };
        }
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
            .fixed_blob => unreachable,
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
        try self.notifyStructureWrite(rec.arch_idx, true);
        try self.notifyDirWrite(e.index);
        try self.swapRemoveRow(rec.arch_idx, rec.chunk_idx, rec.row);
        self.records.items[e.index].alive = false;
        self.records.items[e.index].generation +%= 1;
        if (self.records.items[e.index].generation == 0) self.records.items[e.index].generation = 1;
        self.free_indices.append(self.allocator, e.index) catch return error.OutOfMemory;
        self.live_count -= 1;
        self.structure_epoch +%= 1;
    }

    pub fn queryChunks(self: *DynamicEcsWorld, required_mask: u64, out: *std.ArrayList(*DynamicChunk)) EcsError!void {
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
        var payload: std.ArrayList(u8) = .empty;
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
                if (f.kind == .fixed_blob) {
                    try appendInt(allocator, &payload, u32, f.byte_size);
                    try appendInt(allocator, &payload, u16, f.align_bytes);
                }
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
                        const fsz = f.fieldByteSize();
                        const foff = rec.row * f.fieldColStride();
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

        var out: std.ArrayList(u8) = .empty;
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
            if (stride == 0 or stride > 65536) return error.CorruptSnapshot;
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
                    if (raw_kind > @intFromEnum(ComponentFieldKind.fixed_blob)) return error.CorruptSnapshot;
                    const fkind: ComponentFieldKind = @enumFromInt(raw_kind);
                    const foff = try cur.readInt(u32);
                    var bsz: u32 = 0;
                    var ab: u16 = 0;
                    if (fkind == .fixed_blob) {
                        bsz = try cur.readInt(u32);
                        ab = try cur.readInt(u16);
                    }
                    finits[fi] = .{ .name = fname, .kind = fkind, .offset = foff, .byte_size = bsz, .align_bytes = ab };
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
                        const fsz = f.fieldByteSize();
                        const raw = try cur.take(fsz);
                        const foff = rec.row * f.fieldColStride();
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
