// SPDX-License-Identifier: MIT
//! O(1) Random-Access Entity Component Lookup (`Lookup<Read<T>>` / `Lookup<Write<T>>`).
//!
//! Enforces generational handle validation (`error.StaleEntity` -> `TSFG_TRAP_INVALID_HANDLE = 13`)
//! and global column-level borrow exclusivity (`error.BorrowConflict` -> `TSFG_TRAP_BORROW_CONFLICT = 5`)
//! across all chunks containing the target component ID.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");

const EcsError = legacy.EcsError;
const EntityHandle = legacy.EntityHandle;
const DynamicColumn = storage.DynamicColumn;
const DynamicEcsWorld = storage.DynamicEcsWorld;
const FieldValue = storage.FieldValue;

pub const TRAP_BORROW_CONFLICT: u32 = 5;
pub const TRAP_INVALID_HANDLE: u32 = 13;

pub fn lookupTrapCode(err: EcsError) []const u8 {
    return switch (err) {
        error.StaleEntity, error.ComponentMissing => "r01-t-invalid-handle",
        error.BorrowConflict => "r01-t-borrow-conflict",
        else => @errorName(err),
    };
}

pub fn lookupTrapId(err: EcsError) ?u32 {
    return switch (err) {
        error.StaleEntity, error.ComponentMissing => TRAP_INVALID_HANDLE,
        error.BorrowConflict => TRAP_BORROW_CONFLICT,
        else => null,
    };
}

pub const LookupAccess = enum(u8) {
    read = 0,
    write = 1,

    /// True iff two lookups (or a query + lookup) on the same component conflict.
    pub inline fn conflictsWith(self: LookupAccess, other: LookupAccess) bool {
        return self == .write or other == .write;
    }

    /// `Lookup<Write<T>>` must execute on a single-threaded wave to prevent data races on arbitrary handles.
    pub inline fn requiresSingleThreadWave(self: LookupAccess) bool {
        return self == .write;
    }
};

/// Scoped immutable O(1) random-access lookup (`Lookup<Read<T>>`).
/// Acquires shared read locks on every live chunk carrying `comp_id` and releases them on `release()`.
pub const ReadLookup = struct {
    world: *const DynamicEcsWorld,
    comp_id: u32,
    locked_cols: std.ArrayListUnmanaged(*DynamicColumn) = .empty,
    released: bool = false,

    pub fn acquire(world: *DynamicEcsWorld, comp_id: u32) EcsError!ReadLookup {
        if (comp_id >= world.schemas.items.len) return error.UnknownComponent;
        var self = ReadLookup{
            .world = world,
            .comp_id = comp_id,
        };
        errdefer self.release(world.allocator);

        const bit = DynamicEcsWorld.maskFor(comp_id);
        for (world.archetypes.items) |*arch| {
            if ((arch.mask & bit) == 0) continue;
            for (arch.chunks.items) |chunk| {
                const col = chunk.findColumn(comp_id) orelse continue;
                try col.acquireRead();
                self.locked_cols.append(world.allocator, col) catch {
                    col.releaseRead();
                    return error.OutOfMemory;
                };
            }
        }
        return self;
    }

    pub fn release(self: *ReadLookup, allocator: std.mem.Allocator) void {
        if (self.released) return;
        var i = self.locked_cols.items.len;
        while (i > 0) {
            i -= 1;
            self.locked_cols.items[i].releaseRead();
        }
        self.locked_cols.deinit(allocator);
        self.released = true;
    }

    /// Non-trapping O(1) packed component lookup; returns `null` on stale handle or missing component.
    pub fn get(self: *const ReadLookup, e: EntityHandle) ?[]const u8 {
        const rec = self.world.validateEntity(e) catch return null;
        const arch = &self.world.archetypes.items[rec.arch_idx];
        if ((arch.mask & DynamicEcsWorld.maskFor(self.comp_id)) == 0) return null;
        const col = arch.chunks.items[rec.chunk_idx].findColumnConst(self.comp_id) orelse return null;
        const off = rec.row * col.stride;
        return col.data[off .. off + col.stride];
    }

    /// Trapping O(1) packed component lookup (`error.StaleEntity` / `error.ComponentMissing`).
    pub fn getOrTrap(self: *const ReadLookup, e: EntityHandle) EcsError![]const u8 {
        const rec = try self.world.validateEntity(e);
        const arch = &self.world.archetypes.items[rec.arch_idx];
        if ((arch.mask & DynamicEcsWorld.maskFor(self.comp_id)) == 0) return error.ComponentMissing;
        const col = arch.chunks.items[rec.chunk_idx].findColumnConst(self.comp_id) orelse return error.ComponentMissing;
        const off = rec.row * col.stride;
        return col.data[off .. off + col.stride];
    }

    /// Non-trapping O(1) typed field lookup from the SoA column buffer.
    pub fn getField(self: *const ReadLookup, e: EntityHandle, field_idx: usize) ?FieldValue {
        return self.world.getFieldValue(e, self.comp_id, field_idx) catch null;
    }

    /// Trapping O(1) typed field lookup from the SoA column buffer.
    pub fn getFieldOrTrap(self: *const ReadLookup, e: EntityHandle, field_idx: usize) EcsError!FieldValue {
        return self.world.getFieldValue(e, self.comp_id, field_idx);
    }

    /// Convenience typed pointer read for packed AoS component structs (`T` must match stride).
    pub fn getAs(self: *const ReadLookup, comptime T: type, e: EntityHandle) ?*const T {
        const bytes = self.get(e) orelse return null;
        if (bytes.len < @sizeOf(T)) return null;
        if ((@intFromPtr(bytes.ptr) % @alignOf(T)) != 0) return null;
        return @ptrCast(@alignCast(bytes.ptr));
    }
};

/// Scoped exclusive O(1) random-access lookup (`Lookup<Write<T>>`).
/// Acquires exclusive write locks on every live chunk carrying `comp_id` and releases them on `release()`.
pub const WriteLookup = struct {
    world: *DynamicEcsWorld,
    comp_id: u32,
    tick: u64,
    locked_cols: std.ArrayListUnmanaged(*DynamicColumn) = .empty,
    released: bool = false,

    pub fn acquire(world: *DynamicEcsWorld, comp_id: u32) EcsError!WriteLookup {
        if (comp_id >= world.schemas.items.len) return error.UnknownComponent;
        var self = WriteLookup{
            .world = world,
            .comp_id = comp_id,
            .tick = world.nextTick(),
        };
        errdefer self.release();

        const bit = DynamicEcsWorld.maskFor(comp_id);
        for (world.archetypes.items) |*arch| {
            if ((arch.mask & bit) == 0) continue;
            for (arch.chunks.items) |chunk| {
                const col_idx = chunk.findColumnIndex(comp_id) orelse continue;
                const col = &chunk.columns[col_idx];
                if (col.isBorrowed()) return error.BorrowConflict;
                try world.notifyColWrite(chunk, col_idx);
                try col.acquireWrite();
                self.locked_cols.append(world.allocator, col) catch {
                    col.releaseWrite();
                    return error.OutOfMemory;
                };
            }
        }
        return self;
    }

    pub fn release(self: *WriteLookup) void {
        if (self.released) return;
        var i = self.locked_cols.items.len;
        while (i > 0) {
            i -= 1;
            self.locked_cols.items[i].releaseWrite();
        }
        self.locked_cols.deinit(self.world.allocator);
        self.released = true;
    }

    /// Non-trapping mutable component slice lookup. Caller mutating packed bytes should call `syncRow()`
    /// (or use `setBytes` / `setField` which maintain SoA + AoS consistency automatically).
    pub fn get(self: *WriteLookup, e: EntityHandle) ?[]u8 {
        const rec = self.world.validateEntity(e) catch return null;
        const arch = &self.world.archetypes.items[rec.arch_idx];
        if ((arch.mask & DynamicEcsWorld.maskFor(self.comp_id)) == 0) return null;
        const col = arch.chunks.items[rec.chunk_idx].findColumn(self.comp_id) orelse return null;
        col.markChanged(self.tick);
        const off = rec.row * col.stride;
        return col.data[off .. off + col.stride];
    }

    /// Trapping mutable component slice lookup (`error.StaleEntity` / `error.ComponentMissing`).
    pub fn getOrTrap(self: *WriteLookup, e: EntityHandle) EcsError![]u8 {
        const rec = try self.world.validateEntity(e);
        const arch = &self.world.archetypes.items[rec.arch_idx];
        if ((arch.mask & DynamicEcsWorld.maskFor(self.comp_id)) == 0) return error.ComponentMissing;
        const col = arch.chunks.items[rec.chunk_idx].findColumn(self.comp_id) orelse return error.ComponentMissing;
        col.markChanged(self.tick);
        const off = rec.row * col.stride;
        return col.data[off .. off + col.stride];
    }

    /// Scatter packed AoS bytes modified via `get`/`getOrTrap` back into the SoA field buffers.
    pub fn syncRow(self: *WriteLookup, e: EntityHandle) EcsError!void {
        const rec = try self.world.validateEntity(e);
        const col = self.world.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx].findColumn(self.comp_id) orelse
            return error.ComponentMissing;
        col.scatterRowFromPacked(rec.row);
        col.markChanged(self.tick);
    }

    /// Write packed component bytes and keep SoA + AoS layers bit-identical.
    pub fn setBytes(self: *WriteLookup, e: EntityHandle, bytes: []const u8) EcsError!void {
        const dst = try self.getOrTrap(e);
        if (bytes.len != dst.len) return error.InvalidChunkState;
        @memcpy(dst, bytes);
        try self.syncRow(e);
    }

    /// Write a single typed field keeping both SoA and AoS layers bit-identical.
    pub fn setField(self: *WriteLookup, e: EntityHandle, field_idx: usize, val: FieldValue) EcsError!void {
        try self.world.setFieldValue(e, self.comp_id, field_idx, val);
    }

    /// Read a single typed field inside the exclusive write borrow.
    pub fn getFieldOrTrap(self: *const WriteLookup, e: EntityHandle, field_idx: usize) EcsError!FieldValue {
        return self.world.getFieldValue(e, self.comp_id, field_idx);
    }
};

// ============================================================================
// Unit Tests
// ============================================================================
test "Lookup O(1) read/write, stale generation trap, and borrow conflict enforcement" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const hp_id = try world.registerComponentSchema("Health", &.{
        .{ .name = "hp", .kind = .i32 },
        .{ .name = "max_hp", .kind = .i32 },
    });
    const tag_id = try world.registerComponentSchema("OnlyTag", &.{
        .{ .name = "id", .kind = .u32 },
    });

    const e0 = try world.spawn(DynamicEcsWorld.maskFor(hp_id));
    const e1 = try world.spawn(DynamicEcsWorld.maskFor(tag_id));
    try world.setFieldI32(e0, hp_id, 0, 75);
    try world.setFieldI32(e0, hp_id, 1, 100);

    // Concurrent ReadLookups succeed; WriteLookup conflicts with active ReadLookup!
    {
        var r1 = try ReadLookup.acquire(&world, hp_id);
        defer r1.release(allocator);
        var r2 = try ReadLookup.acquire(&world, hp_id);
        defer r2.release(allocator);

        try std.testing.expectEqual(@as(i32, 75), r1.getField(e0, 0).?.i32);
        try std.testing.expect(r1.get(e1) == null);
        try std.testing.expectError(error.ComponentMissing, r1.getOrTrap(e1));
        try std.testing.expectError(error.BorrowConflict, WriteLookup.acquire(&world, hp_id));
        try std.testing.expectEqual(@as(u32, TRAP_BORROW_CONFLICT), lookupTrapId(error.BorrowConflict).?);
    }

    // Exclusive WriteLookup updates dual SoA/AoS layers & blocks concurrent readers/writers
    {
        var w = try WriteLookup.acquire(&world, hp_id);
        defer w.release();
        try std.testing.expectError(error.BorrowConflict, ReadLookup.acquire(&world, hp_id));
        try std.testing.expectError(error.BorrowConflict, WriteLookup.acquire(&world, hp_id));
        try w.setField(e0, 0, .{ .i32 = 40 });
        try std.testing.expectEqual(@as(i32, 40), (try w.getFieldOrTrap(e0, 0)).i32);
        const mismatches = @import("command-buffer.zig").countSoaPackedMismatches(&world);
        try std.testing.expectEqual(@as(usize, 0), mismatches);
    }

    // Recycled handle generation invalidation -> StaleEntity (trap 13)
    const stale = e0;
    try world.despawn(e0);
    const e2 = try world.spawn(DynamicEcsWorld.maskFor(hp_id));
    try std.testing.expectEqual(stale.index, e2.index);
    try std.testing.expect(stale.generation != e2.generation);

    {
        var r = try ReadLookup.acquire(&world, hp_id);
        defer r.release(allocator);
        try std.testing.expect(r.get(stale) == null);
        try std.testing.expectError(error.StaleEntity, r.getOrTrap(stale));
        try std.testing.expectEqualStrings("r01-t-invalid-handle", lookupTrapCode(error.StaleEntity));
        try std.testing.expectEqual(@as(u32, TRAP_INVALID_HANDLE), lookupTrapId(error.StaleEntity).?);
        try std.testing.expectEqual(@as(i32, 0), (try r.getFieldOrTrap(e2, 0)).i32);
    }
}

test "WriteLookup.acquire notifies CoW hook before taking write lock" {
    const allocator = std.testing.allocator;
    const cow = @import("world-snapshot-cow.zig");

    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const hp_id = try world.registerComponentSchema("Health", &.{
        .{ .name = "hp", .kind = .i32 },
    });
    const e0 = try world.spawn(DynamicEcsWorld.maskFor(hp_id));
    try world.setFieldI32(e0, hp_id, 0, 100);

    var ring = try cow.SnapshotRing.init(allocator, 4);
    defer ring.deinitWithWorld(&world);

    const h0 = cow.worldStateHash(&world);
    try ring.snapshot(&world, 1);

    {
        var w = try WriteLookup.acquire(&world, hp_id);
        defer w.release();
        try w.setField(e0, 0, .{ .i32 = 25 });
        try std.testing.expectEqual(@as(i32, 25), (try w.getFieldOrTrap(e0, 0)).i32);
    }

    try ring.restore(&world, 1);
    try std.testing.expectEqual(h0, cow.worldStateHash(&world));
    try std.testing.expectEqual(@as(i32, 100), try world.getFieldI32(e0, hp_id, 0));
}
