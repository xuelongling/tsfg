// SPDX-License-Identifier: MIT
//! E5 ECS Query Filters (`With<T>`, `Without<T>`, `Changed<T>`), Monotonic Change-Tick Filtering,
//! Conflict-Graph Filter Rules, and Persistent System Tick Tracking.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");

const EcsError = legacy.EcsError;
const DynamicChunk = storage.DynamicChunk;
const DynamicEcsWorld = storage.DynamicEcsWorld;

pub const AccessMode = enum(u8) {
    read = 0,
    write = 1,
};

pub const ColumnAccess = struct {
    comp_id: u32,
    access: AccessMode,
};

/// Archetype topology and chunk-level dirty-version filter derived from a `@system` query:
/// - `required_mask`: `Read | Write | With | Changed` (archetype MUST contain all bits)
/// - `excluded_mask`: `Without` (archetype MUST contain zero bits)
/// - `with_mask`: read-only existence filter bits (ignored by conflict graph)
/// - `changed_mask`: chunk-level `Changed<T>` bits checked in O(1) via `col.last_changed_tick`
pub const QueryFilter = struct {
    required_mask: u64 = 0,
    excluded_mask: u64 = 0,
    with_mask: u64 = 0,
    changed_mask: u64 = 0,

    pub const BuiltMasks = struct {
        filter: QueryFilter,
        read_mask: u64,
        write_mask: u64,
    };

    pub fn buildMask(comp_ids: []const u32) EcsError!u64 {
        var mask: u64 = 0;
        for (comp_ids) |cid| {
            if (cid >= 64) return error.InvalidSchema;
            mask |= DynamicEcsWorld.maskFor(cid);
        }
        return mask;
    }

    /// Build `QueryFilter`, `read_mask`, and `write_mask` from a system's data accesses and filter clauses.
    /// Rejects intra-system `Write+Write` and `Write+Read` aliasing with `error.BorrowConflict`,
    /// while permitting `With`/`Without`/`Changed` alongside `Read`/`Write` without spurious alias errors.
    pub fn fromSystemSpec(
        accesses: []const ColumnAccess,
        with_ids: []const u32,
        without_ids: []const u32,
        changed_ids: []const u32,
    ) EcsError!BuiltMasks {
        var rm: u64 = 0;
        var wm: u64 = 0;
        for (accesses) |acc| {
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
        const with_m = try buildMask(with_ids);
        const without_m = try buildMask(without_ids);
        const changed_m = try buildMask(changed_ids);
        return .{
            .filter = .{
                .required_mask = rm | wm | with_m | changed_m,
                .excluded_mask = without_m,
                .with_mask = with_m,
                .changed_mask = changed_m,
            },
            .read_mask = rm,
            .write_mask = wm,
        };
    }

    /// O(1) archetype bitmask match: all required bits present and zero excluded bits present.
    pub inline fn matchesArchetype(self: QueryFilter, arch_mask: u64) bool {
        if ((arch_mask & self.required_mask) != self.required_mask) return false;
        if ((arch_mask & self.excluded_mask) != 0) return false;
        return true;
    }

    /// O(1) per-column chunk change-tick check: returns false if ANY `Changed<T>` column
    /// has `col.last_changed_tick <= last_seen_tick`.
    pub fn matchesChunkChanged(self: QueryFilter, chunk: *const DynamicChunk, last_seen_tick: u64) bool {
        var pending = self.changed_mask;
        while (pending != 0) {
            const bit_idx: u32 = @intCast(@ctz(pending));
            pending &= pending - 1;
            const col = chunk.findColumnConst(bit_idx) orelse return false;
            if (col.last_changed_tick <= last_seen_tick) return false;
        }
        return true;
    }

    /// Compute the bitmask of components causing a scheduling conflict between two systems.
    /// Existence-only filters (`With<T>`, `Without<T>`) introduce ZERO conflict edges.
    /// `Changed<T>` observes `last_changed_tick` mutations of `T` and therefore orders after `Write<T>`
    /// without conflicting with `Read<T>` or another `Changed<T>`.
    pub inline fn conflictComponents(
        a_read: u64,
        a_write: u64,
        a_filter: QueryFilter,
        b_read: u64,
        b_write: u64,
        b_filter: QueryFilter,
    ) u64 {
        const eff_read_a = a_read | a_filter.changed_mask;
        const eff_read_b = b_read | b_filter.changed_mask;
        return (a_write & b_write) | (a_write & eff_read_b) | (eff_read_a & b_write);
    }
};

pub const FilteredQueryStats = struct {
    matched_chunks: usize = 0,
    skipped_unchanged_chunks: usize = 0,
    skipped_archetypes: usize = 0,
};

/// Collect all non-empty chunks matching `filter` (`required_mask`, `excluded_mask`) whose
/// `Changed<T>` columns all have `last_changed_tick > last_seen_tick`.
pub fn queryFilteredChunks(
    world: *DynamicEcsWorld,
    filter: QueryFilter,
    last_seen_tick: u64,
    out: *std.ArrayListUnmanaged(*DynamicChunk),
) EcsError!FilteredQueryStats {
    var stats = FilteredQueryStats{};
    for (world.archetypes.items) |*arch| {
        if (!filter.matchesArchetype(arch.mask)) {
            stats.skipped_archetypes += 1;
            continue;
        }
        for (arch.chunks.items) |chunk| {
            if (chunk.len == 0) continue;
            if (!filter.matchesChunkChanged(chunk, last_seen_tick)) {
                stats.skipped_unchanged_chunks += 1;
                continue;
            }
            out.append(world.allocator, chunk) catch return error.OutOfMemory;
            stats.matched_chunks += 1;
        }
    }
    return stats;
}

/// Persistent per-system-name `last_seen_tick` tracker used across RPC / manifest frames
/// when schedules are reconstructed between steps.
pub const SystemTickTracker = struct {
    entries: std.StringHashMapUnmanaged(u64) = .empty,

    pub fn deinit(self: *SystemTickTracker, allocator: std.mem.Allocator) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        self.entries.deinit(allocator);
    }

    pub fn get(self: *const SystemTickTracker, name: []const u8) u64 {
        return self.entries.get(name) orelse 0;
    }

    pub fn set(self: *SystemTickTracker, allocator: std.mem.Allocator, name: []const u8, tick: u64) EcsError!void {
        if (self.entries.getPtr(name)) |slot| {
            slot.* = tick;
            return;
        }
        const dup = allocator.dupe(u8, name) catch return error.OutOfMemory;
        self.entries.put(allocator, dup, tick) catch {
            allocator.free(dup);
            return error.OutOfMemory;
        };
    }

    pub fn reset(self: *SystemTickTracker, name: []const u8) void {
        if (self.entries.getPtr(name)) |slot| {
            slot.* = 0;
        }
    }

    pub fn clear(self: *SystemTickTracker, allocator: std.mem.Allocator) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        self.entries.clearRetainingCapacity();
    }
};

/// Parse a JSON array of filter component references from `obj.get(key)`.
/// Accepts either component name strings (`["Alive", "Config"]`), numeric component IDs (`[0, 2]`),
/// or canonical `tsfg.hir.v1` filter objects (`[{"component": "Alive", "componentId": "..."}]`).
pub fn parseFilterComponentIdsJson(
    allocator: std.mem.Allocator,
    world: *const DynamicEcsWorld,
    obj: std.json.ObjectMap,
    key: []const u8,
) EcsError![]u32 {
    const val = obj.get(key) orelse return &.{};
    if (val != .array) return error.InvalidSchema;
    const items = val.array.items;
    if (items.len == 0) return &.{};

    const ids = allocator.alloc(u32, items.len) catch return error.OutOfMemory;
    errdefer allocator.free(ids);

    for (items, 0..) |item, i| {
        ids[i] = switch (item) {
            .string => |s| world.findComponentByName(s) orelse return error.UnknownComponent,
            .integer => |n| blk: {
                if (n < 0 or @as(usize, @intCast(n)) >= world.schemas.items.len) return error.UnknownComponent;
                break :blk @intCast(n);
            },
            .object => |io| blk: {
                if (io.get("component")) |cv| {
                    if (cv != .string) return error.UnknownComponent;
                    break :blk world.findComponentByName(cv.string) orelse return error.UnknownComponent;
                }
                if (io.get("compId") orelse io.get("id")) |iv| {
                    if (iv != .integer or iv.integer < 0) return error.UnknownComponent;
                    const u: usize = @intCast(iv.integer);
                    if (u >= world.schemas.items.len) return error.UnknownComponent;
                    break :blk @intCast(u);
                }
                return error.UnknownComponent;
            },
            else => return error.UnknownComponent,
        };
    }
    return ids;
}
