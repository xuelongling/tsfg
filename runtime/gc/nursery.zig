// SPDX-License-Identifier: MIT
//! Bump-pointer young-generation nursery arena, single-block contiguous `GcObject` allocation,
//! `resizePayload`, and moving To-Space Cheney minor GC evacuation for `GenGc`.
const std = @import("std");
const gc_mod = @import("../gen-gc.zig");
const stackmap_roots = @import("stackmap-roots.zig");
const major_mark = @import("major-mark.zig");

const GenGc = gc_mod.GenGc;
const GcObject = gc_mod.GcObject;
const GcError = gc_mod.GcError;
const ObjectKind = gc_mod.ObjectKind;
const AllocMode = gc_mod.AllocMode;
const RootFrame = gc_mod.RootFrame;
const RootSlot = gc_mod.RootSlot;
const DETACHED_SCALARS = gc_mod.DETACHED_SCALARS;
const DETACHED_EDGES = gc_mod.DETACHED_EDGES;
const DETACHED_BYTES = gc_mod.DETACHED_BYTES;

pub const NURSERY_MIN_CHUNK_BYTES: usize = 4 * 1024;
pub const NURSERY_INIT_CHUNK_BYTES: usize = 64 * 1024;
pub const NURSERY_MAX_CHUNK_BYTES: usize = 2 * 1024 * 1024;
pub const NURSERY_MAX_OBJ_BYTES: usize = 16 * 1024;
pub const MAX_SPARE_CHUNKS: usize = 2;

pub const BlockLayout = struct {
    scalars_off: usize,
    edges_off: usize,
    bytes_off: usize,
    total_bytes: usize,
};

pub inline fn computeBlockLayout(scalar_count: usize, edge_count: usize, byte_len: usize) GcError!BlockLayout {
    const hdr_size = comptime std.mem.alignForward(usize, @sizeOf(GcObject), 8);
    const scalars_bytes = std.math.mul(usize, scalar_count, @sizeOf(u64)) catch return error.OutOfMemory;
    const edges_off = std.math.add(usize, hdr_size, scalars_bytes) catch return error.OutOfMemory;
    const edges_bytes = std.math.mul(usize, edge_count, @sizeOf(?*GcObject)) catch return error.OutOfMemory;
    const bytes_off_raw = std.math.add(usize, edges_off, edges_bytes) catch return error.OutOfMemory;
    const bytes_pad: usize = (8 - (bytes_off_raw & 7)) & 7;
    const bytes_off = std.math.add(usize, bytes_off_raw, bytes_pad) catch return error.OutOfMemory;
    const end_raw = std.math.add(usize, bytes_off, byte_len) catch return error.OutOfMemory;
    const end_pad: usize = (8 - (end_raw & 7)) & 7;
    const total_bytes = std.math.add(usize, end_raw, end_pad) catch return error.OutOfMemory;
    return .{
        .scalars_off = hdr_size,
        .edges_off = edges_off,
        .bytes_off = bytes_off,
        .total_bytes = total_bytes,
    };
}

pub const NurseryChunk = struct {
    buf: []align(16) u8,
};

/// Bump-pointer semi-space arena for young objects (`<= NURSERY_MAX_OBJ_BYTES`).
/// Grows chunk sizes geometrically up to 2 MiB and recycles From-Space chunks into
/// `spare_chunks` after minor GC so steady-state allocations perform zero OS/libc mallocs.
pub const NurseryArena = struct {
    active_chunks: std.ArrayListUnmanaged(NurseryChunk) = .empty,
    spare_chunks: std.ArrayListUnmanaged(NurseryChunk) = .empty,
    cur_base: ?[*]align(16) u8 = null,
    cursor: usize = 0,
    cap: usize = 0,
    next_chunk_size: usize = NURSERY_INIT_CHUNK_BYTES,

    pub fn deinit(self: *NurseryArena, allocator: std.mem.Allocator) void {
        for (self.active_chunks.items) |ch| allocator.free(ch.buf);
        for (self.spare_chunks.items) |ch| allocator.free(ch.buf);
        self.active_chunks.deinit(allocator);
        self.spare_chunks.deinit(allocator);
        self.cur_base = null;
        self.cursor = 0;
        self.cap = 0;
    }

    pub inline fn maxObjBytes(self: *const NurseryArena, max_heap_bytes: usize) usize {
        _ = self;
        return @min(NURSERY_MAX_OBJ_BYTES, @max(NURSERY_MIN_CHUNK_BYTES / 2, max_heap_bytes / 2));
    }

    pub inline fn alloc(self: *NurseryArena, allocator: std.mem.Allocator, max_heap_bytes: usize, aligned_size: usize) GcError![*]align(8) u8 {
        if (self.cursor + aligned_size <= self.cap) {
            const base = self.cur_base.?;
            const ptr: [*]align(8) u8 = @alignCast(base + self.cursor);
            self.cursor += aligned_size;
            return ptr;
        }
        return self.allocSlow(allocator, max_heap_bytes, aligned_size);
    }

    fn allocSlow(self: *NurseryArena, allocator: std.mem.Allocator, max_heap_bytes: usize, aligned_size: usize) GcError![*]align(8) u8 {
        // 1. Try to pop a recycled spare chunk large enough to hold `aligned_size`.
        var idx = self.spare_chunks.items.len;
        while (idx > 0) {
            idx -= 1;
            if (self.spare_chunks.items[idx].buf.len >= aligned_size) {
                const ch = self.spare_chunks.swapRemove(idx);
                self.active_chunks.append(allocator, ch) catch {
                    self.spare_chunks.appendAssumeCapacity(ch);
                    return error.OutOfMemory;
                };
                self.cur_base = ch.buf.ptr;
                self.cursor = aligned_size;
                self.cap = ch.buf.len;
                return @alignCast(ch.buf.ptr);
            }
        }

        // 2. Compute adaptive chunk size (4 KiB .. 2 MiB, clamped gracefully for small test heaps).
        const heap_cap = @min(NURSERY_MAX_CHUNK_BYTES, @max(NURSERY_MIN_CHUNK_BYTES, max_heap_bytes));
        const target_sz = @max(aligned_size, @min(self.next_chunk_size, heap_cap));
        const chunk_sz = std.mem.alignForward(usize, target_sz, 16);

        const buf = allocator.alignedAlloc(u8, .@"16", chunk_sz) catch return error.OutOfMemory;
        self.active_chunks.append(allocator, .{ .buf = buf }) catch {
            allocator.free(buf);
            return error.OutOfMemory;
        };
        if (self.next_chunk_size < NURSERY_MAX_CHUNK_BYTES) {
            self.next_chunk_size = @min(NURSERY_MAX_CHUNK_BYTES, self.next_chunk_size *| 4);
        }
        self.cur_base = buf.ptr;
        self.cursor = aligned_size;
        self.cap = buf.len;
        return @alignCast(buf.ptr);
    }

    pub fn takeActiveChunks(self: *NurseryArena) std.ArrayListUnmanaged(NurseryChunk) {
        const taken = self.active_chunks;
        self.active_chunks = .empty;
        self.cur_base = null;
        self.cursor = 0;
        self.cap = 0;
        return taken;
    }

    pub fn recycleChunks(self: *NurseryArena, allocator: std.mem.Allocator, from_chunks: *std.ArrayListUnmanaged(NurseryChunk)) void {
        for (from_chunks.items) |ch| {
            if (self.spare_chunks.items.len < MAX_SPARE_CHUNKS) {
                self.spare_chunks.append(allocator, ch) catch {
                    allocator.free(ch.buf);
                };
            } else {
                // Keep the largest chunks in the spare pool so steady-state uses 2 MiB chunks.
                var min_idx: usize = 0;
                for (self.spare_chunks.items, 0..) |sp, i| {
                    if (sp.buf.len < self.spare_chunks.items[min_idx].buf.len) min_idx = i;
                }
                if (ch.buf.len > self.spare_chunks.items[min_idx].buf.len) {
                    allocator.free(self.spare_chunks.items[min_idx].buf);
                    self.spare_chunks.items[min_idx] = ch;
                } else {
                    allocator.free(ch.buf);
                }
            }
        }
        from_chunks.deinit(allocator);
    }

    pub fn reattachAfterOom(self: *NurseryArena, allocator: std.mem.Allocator, from_chunks: *std.ArrayListUnmanaged(NurseryChunk)) void {
        for (from_chunks.items) |ch| {
            self.active_chunks.append(allocator, ch) catch {
                allocator.free(ch.buf);
            };
        }
        from_chunks.deinit(allocator);
    }
};

pub fn freeDetachedSlices(allocator: std.mem.Allocator, obj: *GcObject) void {
    if ((obj.detached_mask & DETACHED_SCALARS) != 0 and obj.scalars.len > 0) {
        allocator.free(obj.scalars);
    }
    if ((obj.detached_mask & DETACHED_EDGES) != 0 and obj.edges.len > 0) {
        allocator.free(obj.edges);
    }
    if ((obj.detached_mask & DETACHED_BYTES) != 0 and obj.bytes.len > 0) {
        allocator.free(obj.bytes);
    }
    obj.detached_mask = 0;
}

pub fn freeObjectRaw(allocator: std.mem.Allocator, obj: *GcObject) void {
    freeDetachedSlices(allocator, obj);
    if (obj.alloc_mode == .single_block) {
        const raw: [*]align(8) u8 = @ptrCast(@alignCast(obj));
        allocator.free(raw[0..obj.block_bytes]);
    }
}


/// Fast 8-byte-aligned memory zeroing using 16-byte SIMD vector stores + 64-bit tail,
/// preventing LLVM LoopIdiomRecognize from lowering to Zig's 1-byte-at-a-time `compiler_rt.memset`.
pub inline fn zeroAlignedBytes8(base: [*]align(8) u8, byte_len: usize) void {
    @setRuntimeSafety(false);
    const words = byte_len >> 3;
    const p64: [*]u64 = @ptrCast(base);
    const Vec2 = @Vector(2, u64);
    const z2: Vec2 = .{ 0, 0 };
    var w: usize = 0;
    while (w + 4 <= words) : (w += 4) {
        @as(*align(8) Vec2, @ptrCast(p64 + w)).* = z2;
        @as(*align(8) Vec2, @ptrCast(p64 + w + 2)).* = z2;
        asm volatile ("" ::: .{});
    }
    if (w + 2 <= words) {
        @as(*align(8) Vec2, @ptrCast(p64 + w)).* = z2;
        w += 2;
    }
    if (w < words) {
        p64[w] = 0;
    }
}

inline fn slicePayloadZeroed(
    base: [*]align(8) u8,
    layout: BlockLayout,
    scalar_count: usize,
    edge_count: usize,
    byte_len: usize,
) struct { scalars: []u64, edges: []?*GcObject, bytes: []u8 } {
    if (layout.total_bytes > layout.scalars_off) {
        zeroAlignedBytes8(@alignCast(base + layout.scalars_off), layout.total_bytes - layout.scalars_off);
    }
    const scalars: []u64 = if (scalar_count > 0)
        @as([*]u64, @ptrCast(@alignCast(base + layout.scalars_off)))[0..scalar_count]
    else
        &.{};
    const edges: []?*GcObject = if (edge_count > 0)
        @as([*]?*GcObject, @ptrCast(@alignCast(base + layout.edges_off)))[0..edge_count]
    else
        &.{};
    const bytes: []u8 = if (byte_len > 0)
        (base + layout.bytes_off)[0..byte_len]
    else
        &.{};
    return .{ .scalars = scalars, .edges = edges, .bytes = bytes };
}

inline fn slicePayloadCopied(
    base: [*]align(8) u8,
    layout: BlockLayout,
    src: *const GcObject,
) struct { scalars: []u64, edges: []?*GcObject, bytes: []u8 } {
    const scalars: []u64 = if (src.scalars.len > 0) blk: {
        const s = @as([*]u64, @ptrCast(@alignCast(base + layout.scalars_off)))[0..src.scalars.len];
        @memcpy(s, src.scalars);
        break :blk s;
    } else &.{};
    const edges: []?*GcObject = if (src.edges.len > 0) blk: {
        const e = @as([*]?*GcObject, @ptrCast(@alignCast(base + layout.edges_off)))[0..src.edges.len];
        @memcpy(e, src.edges);
        break :blk e;
    } else &.{};
    const bytes: []u8 = if (src.bytes.len > 0) blk: {
        const b = (base + layout.bytes_off)[0..src.bytes.len];
        @memcpy(b, src.bytes);
        break :blk b;
    } else &.{};
    return .{ .scalars = scalars, .edges = edges, .bytes = bytes };
}

pub inline fn shouldCollectMinor(self: *const GenGc) bool {
    if (self.gc_stress_mode) return true;
    return self.young_bytes >= self.young_gc_threshold or
        self.young.items.len >= self.young_gc_object_threshold;
}

pub fn ensureBudget(self: *GenGc, additional_bytes: usize) GcError!void {
    if (additional_bytes > self.max_heap_bytes) return error.OutOfMemory;
    if (self.stats.live_bytes + additional_bytes > self.max_heap_bytes) {
        try collectMinor(self);
        if (self.stats.live_bytes + additional_bytes > self.max_heap_bytes) {
            try major_mark.collectMajorFull(self);
        }
        if (self.stats.live_bytes + additional_bytes > self.max_heap_bytes) {
            return error.OutOfMemory;
        }
    }
}

/// Ultra-fast inline bump-pointer nursery allocation when the active `NurseryChunk`, `self.young`,
/// and `max_heap_bytes` have immediate headroom (zero calls, zero checked-math branches, zero GC relocation!).
pub inline fn allocNurseryFullFast(
    self: *GenGc,
    type_id: u64,
    kind: ObjectKind,
    scalar_count: usize,
    edge_count: usize,
    byte_len: usize,
) ?*GcObject {
    @setRuntimeSafety(false);
    if (self.gc_stress_mode or self.young.items.len >= self.young.capacity) return null;
    if (scalar_count > 2048 or edge_count > 2048 or byte_len > NURSERY_MAX_OBJ_BYTES) return null;
    const hdr_size = comptime std.mem.alignForward(usize, @sizeOf(GcObject), 8);
    const scalars_bytes = scalar_count * @sizeOf(u64);
    const edges_off = hdr_size + scalars_bytes;
    const edges_bytes = edge_count * @sizeOf(?*GcObject);
    const bytes_off = edges_off + edges_bytes;
    const end_raw = bytes_off + byte_len;
    const layout_total = (end_raw + 7) & ~@as(usize, 7);
    if (layout_total > NURSERY_MAX_OBJ_BYTES or self.nursery.cursor + layout_total > self.nursery.cap) return null;
    const approx_bytes = @sizeOf(GcObject) + scalars_bytes + edges_bytes + byte_len;
    if (self.stats.live_bytes + approx_bytes > self.max_heap_bytes or layout_total > self.nursery.maxObjBytes(self.max_heap_bytes)) return null;

    const base: [*]align(8) u8 = @alignCast(self.nursery.cur_base.? + self.nursery.cursor);
    self.nursery.cursor += layout_total;
    if (layout_total > hdr_size) {
        zeroAlignedBytes8(@alignCast(base + hdr_size), layout_total - hdr_size);
    }

    const scalars: []u64 = if (scalar_count > 0)
        @as([*]u64, @ptrCast(@alignCast(base + hdr_size)))[0..scalar_count]
    else
        &.{};
    const edges: []?*GcObject = if (edge_count > 0)
        @as([*]?*GcObject, @ptrCast(@alignCast(base + edges_off)))[0..edge_count]
    else
        &.{};
    const bytes: []u8 = if (byte_len > 0)
        (base + bytes_off)[0..byte_len]
    else
        &.{};

    const obj: *GcObject = @ptrCast(base);
    obj.* = .{
        .id = self.next_id,
        .type_id = type_id,
        .kind = kind,
        .generation = .young,
        .age = 0,
        .color = if (self.major_marking_active) .black else .white,
        .in_remembered_set = false,
        .alloc_mode = .nursery,
        .detached_mask = 0,
        .in_heap_backed_list = false,
        .scalars = scalars,
        .edges = edges,
        .bytes = bytes,
        .approx_bytes = approx_bytes,
        .block_bytes = 0,
        .forward_ptr = null,
    };
    self.young.appendAssumeCapacity(obj);
    self.next_id += 1;
    self.young_bytes += approx_bytes;
    self.stats.live_bytes += approx_bytes;
    self.stats.young_count = self.young.items.len;
    return obj;
}

pub inline fn allocNurseryObjectFast(
    self: *GenGc,
    type_id: u64,
    kind: ObjectKind,
    scalar_count: usize,
    edge_count: usize,
) ?*GcObject {
    return allocNurseryFullFast(self, type_id, kind, scalar_count, edge_count, 0);
}

/// Allocate a new object in the moving young generation using bump-pointer nursery (small/medium)
/// or single-block contiguous allocation (large), strictly enforcing `max_heap_bytes`.
pub fn allocFull(
    self: *GenGc,
    type_id: u64,
    kind: ObjectKind,
    scalar_count: usize,
    edge_count: usize,
    byte_len: usize,
) GcError!*GcObject {
    if (allocNurseryFullFast(self, type_id, kind, scalar_count, edge_count, byte_len)) |fast_obj| return fast_obj;
    const layout = try computeBlockLayout(scalar_count, edge_count, byte_len);
    const total_bytes = GenGc.objectBytesFull(scalar_count, edge_count, byte_len);
    try ensureBudget(self, total_bytes);

    const use_nursery = layout.total_bytes <= self.nursery.maxObjBytes(self.max_heap_bytes);
    self.young.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    if (!use_nursery) {
        self.young_heap_backed.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    }

    const base: [*]align(8) u8 = if (use_nursery)
        try self.nursery.alloc(self.allocator, self.max_heap_bytes, layout.total_bytes)
    else blk: {
        const mem = self.allocator.alignedAlloc(u8, .@"8", layout.total_bytes) catch return error.OutOfMemory;
        break :blk mem.ptr;
    };

    const obj: *GcObject = @ptrCast(base);
    const slices = slicePayloadZeroed(base, layout, scalar_count, edge_count, byte_len);
    obj.* = .{
        .id = self.next_id,
        .type_id = type_id,
        .kind = kind,
        .generation = .young,
        .age = 0,
        .color = if (self.major_marking_active) .black else .white,
        .in_remembered_set = false,
        .alloc_mode = if (use_nursery) .nursery else .single_block,
        .detached_mask = 0,
        .in_heap_backed_list = !use_nursery,
        .scalars = slices.scalars,
        .edges = slices.edges,
        .bytes = slices.bytes,
        .approx_bytes = total_bytes,
        .block_bytes = if (use_nursery) 0 else layout.total_bytes,
        .forward_ptr = null,
    };
    self.young.appendAssumeCapacity(obj);
    if (!use_nursery) {
        self.young_heap_backed.appendAssumeCapacity(obj);
    }
    self.next_id += 1;
    self.young_bytes += total_bytes;
    self.stats.live_bytes += total_bytes;
    self.stats.young_count = self.young.items.len;
    return obj;
}

/// Resize an existing GC object's `scalars`, `edges`, and/or `bytes` slices while strictly
/// accounting for heap delta against `max_heap_bytes`, preserving nursery/single-block interior
/// ownership via `detached_mask`, and keeping `obj_slot.*` rooted across any triggered GC.
pub fn resizePayload(
    self: *GenGc,
    obj_slot: *?*GcObject,
    new_scalar_count: usize,
    new_edge_count: usize,
    new_byte_len: usize,
) GcError!*GcObject {
    const cur0 = obj_slot.* orelse return error.InvalidObject;
    _ = try computeBlockLayout(new_scalar_count, new_edge_count, new_byte_len);
    const old_approx = cur0.approx_bytes;
    const new_approx = GenGc.objectBytesFull(new_scalar_count, new_edge_count, new_byte_len);
    const delta: usize = if (new_approx > old_approx) new_approx - old_approx else 0;

    if (delta > 0 and self.stats.live_bytes + delta > self.max_heap_bytes) {
        var pin_slots = [_]RootSlot{.{ .kind = .live_ref, .ptr = cur0 }};
        var pin_frame = RootFrame{ .slots = &pin_slots };
        self.pushRootFrame(&pin_frame);
        defer self.popRootFrame(&pin_frame);

        try ensureBudget(self, delta);
        obj_slot.* = pin_slots[0].ptr;
    }

    const obj = obj_slot.* orelse return error.InvalidObject;

    const scalars_changed = new_scalar_count != obj.scalars.len;
    const edges_changed = new_edge_count != obj.edges.len;
    const bytes_changed = new_byte_len != obj.bytes.len;
    const nursery_limit = self.nursery.maxObjBytes(self.max_heap_bytes);
    const is_young = obj.generation == .young;

    const scalars_bytes = new_scalar_count * @sizeOf(u64);
    const edges_bytes = new_edge_count * @sizeOf(?*GcObject);
    const scalars_in_nursery = is_young and scalars_changed and new_scalar_count > 0 and scalars_bytes <= nursery_limit;
    const edges_in_nursery = is_young and edges_changed and new_edge_count > 0 and edges_bytes <= nursery_limit;
    const bytes_in_nursery = is_young and bytes_changed and new_byte_len > 0 and new_byte_len <= nursery_limit;

    const will_detach = (scalars_changed and new_scalar_count > 0 and !scalars_in_nursery) or
        (edges_changed and new_edge_count > 0 and !edges_in_nursery) or
        (bytes_changed and new_byte_len > 0 and !bytes_in_nursery);
    const need_track = is_young and !obj.in_heap_backed_list and will_detach;
    if (need_track) {
        self.young_heap_backed.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    }

    const new_scalars: []u64 = if (!scalars_changed)
        obj.scalars
    else if (new_scalar_count > 0) blk: {
        const s: []u64 = if (scalars_in_nursery) s_blk: {
            const aligned_sz = std.mem.alignForward(usize, scalars_bytes, 8);
            const ptr = try self.nursery.alloc(self.allocator, self.max_heap_bytes, aligned_sz);
            break :s_blk @as([*]u64, @ptrCast(ptr))[0..new_scalar_count];
        } else self.allocator.alloc(u64, new_scalar_count) catch return error.OutOfMemory;
        const copy_n = @min(obj.scalars.len, new_scalar_count);
        if (copy_n > 0) @memcpy(s[0..copy_n], obj.scalars[0..copy_n]);
        if (new_scalar_count > copy_n) zeroAlignedBytes8(@ptrCast(@alignCast(s.ptr + copy_n)), (new_scalar_count - copy_n) * @sizeOf(u64));
        break :blk s;
    } else &.{};
    errdefer if (scalars_changed and !scalars_in_nursery and new_scalars.len > 0) self.allocator.free(new_scalars);

    const new_edges: []?*GcObject = if (!edges_changed)
        obj.edges
    else if (new_edge_count > 0) blk: {
        const e: []?*GcObject = if (edges_in_nursery) e_blk: {
            const aligned_sz = std.mem.alignForward(usize, edges_bytes, 8);
            const ptr = try self.nursery.alloc(self.allocator, self.max_heap_bytes, aligned_sz);
            break :e_blk @as([*]?*GcObject, @ptrCast(ptr))[0..new_edge_count];
        } else self.allocator.alloc(?*GcObject, new_edge_count) catch return error.OutOfMemory;
        const copy_n = @min(obj.edges.len, new_edge_count);
        if (copy_n > 0) @memcpy(e[0..copy_n], obj.edges[0..copy_n]);
        if (new_edge_count > copy_n) zeroAlignedBytes8(@ptrCast(@alignCast(e.ptr + copy_n)), (new_edge_count - copy_n) * @sizeOf(?*GcObject));
        break :blk e;
    } else &.{};
    errdefer if (edges_changed and !edges_in_nursery and new_edges.len > 0) self.allocator.free(new_edges);

    const new_bytes: []u8 = if (!bytes_changed)
        obj.bytes
    else if (new_byte_len > 0) blk: {
        const b: []u8 = if (bytes_in_nursery) b_blk: {
            const aligned_sz = std.mem.alignForward(usize, new_byte_len, 8);
            const ptr = try self.nursery.alloc(self.allocator, self.max_heap_bytes, aligned_sz);
            break :b_blk ptr[0..new_byte_len];
        } else self.allocator.alloc(u8, new_byte_len) catch return error.OutOfMemory;
        const copy_n = @min(obj.bytes.len, new_byte_len);
        if (copy_n > 0) @memcpy(b[0..copy_n], obj.bytes[0..copy_n]);
        if (new_byte_len > copy_n) @memset(b[copy_n..], 0);
        break :blk b;
    } else &.{};

    // Commit point: zero error paths remain. Only free previously detached heap slices!
    if (scalars_changed) {
        if ((obj.detached_mask & DETACHED_SCALARS) != 0 and obj.scalars.len > 0) {
            self.allocator.free(obj.scalars);
        }
        obj.scalars = new_scalars;
        if (new_scalars.len > 0 and !scalars_in_nursery) obj.detached_mask |= DETACHED_SCALARS else obj.detached_mask &= ~DETACHED_SCALARS;
    }
    if (edges_changed) {
        if ((obj.detached_mask & DETACHED_EDGES) != 0 and obj.edges.len > 0) {
            self.allocator.free(obj.edges);
        }
        obj.edges = new_edges;
        if (new_edges.len > 0 and !edges_in_nursery) obj.detached_mask |= DETACHED_EDGES else obj.detached_mask &= ~DETACHED_EDGES;
    }
    if (bytes_changed) {
        if ((obj.detached_mask & DETACHED_BYTES) != 0 and obj.bytes.len > 0) {
            self.allocator.free(obj.bytes);
        }
        obj.bytes = new_bytes;
        if (new_bytes.len > 0 and !bytes_in_nursery) obj.detached_mask |= DETACHED_BYTES else obj.detached_mask &= ~DETACHED_BYTES;
    }
    if (need_track) {
        self.young_heap_backed.appendAssumeCapacity(obj);
        obj.in_heap_backed_list = true;
    }

    const actual_old = obj.approx_bytes;
    obj.approx_bytes = new_approx;
    if (new_approx >= actual_old) {
        const diff = new_approx - actual_old;
        self.stats.live_bytes += diff;
        if (obj.generation == .young) self.young_bytes += diff;
    } else {
        const diff = actual_old - new_approx;
        self.stats.live_bytes -|= diff;
        if (obj.generation == .young) self.young_bytes -|= diff;
    }
    return obj;
}

pub fn evacuateYoungPtr(self: *GenGc, slot: *?*GcObject) GcError!void {
    const cur = slot.* orelse return;
    if (cur.generation == .old) return;

    if (cur.forward_ptr) |relocated| {
        slot.* = relocated;
        return;
    }

    const layout = try computeBlockLayout(cur.scalars.len, cur.edges.len, cur.bytes.len);
    const next_age = cur.age +| 1;
    const promote = next_age >= self.promotion_age;
    const use_nursery = !promote and layout.total_bytes <= self.nursery.maxObjBytes(self.max_heap_bytes);

    self.scan_queue.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    if (!promote and !use_nursery) {
        self.young_heap_backed_scratch.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    }

    const base: [*]align(8) u8 = if (use_nursery)
        try self.nursery.alloc(self.allocator, self.max_heap_bytes, layout.total_bytes)
    else blk: {
        const mem = self.allocator.alignedAlloc(u8, .@"8", layout.total_bytes) catch return error.OutOfMemory;
        break :blk mem.ptr;
    };

    const dst: *GcObject = @ptrCast(base);
    const slices = slicePayloadCopied(base, layout, cur);
    dst.* = .{
        .id = cur.id,
        .type_id = cur.type_id,
        .kind = cur.kind,
        .generation = if (promote) .old else .young,
        .age = next_age,
        .color = if (self.major_marking_active) .black else .white,
        .in_remembered_set = false,
        .alloc_mode = if (use_nursery) .nursery else .single_block,
        .detached_mask = 0,
        .in_heap_backed_list = (!promote and !use_nursery),
        .scalars = slices.scalars,
        .edges = slices.edges,
        .bytes = slices.bytes,
        .aux_u32 = cur.aux_u32,
        .aux_u32_2 = cur.aux_u32_2,
        .aux_u64 = cur.aux_u64,
        .approx_bytes = cur.approx_bytes,
        .block_bytes = if (use_nursery) 0 else layout.total_bytes,
        .forward_ptr = null,
    };

    if (!promote and !use_nursery) {
        self.young_heap_backed_scratch.appendAssumeCapacity(dst);
    }
    cur.forward_ptr = dst;
    self.scan_queue.appendAssumeCapacity(dst);
    self.stats.objects_relocated += 1;
    if (promote) self.stats.objects_promoted += 1;
    slot.* = dst;
}

inline fn hasYoungEdge(obj: *const GcObject) bool {
    for (obj.edges) |e| {
        if (e) |child| {
            if (child.generation == .young) return true;
        }
    }
    return false;
}

/// Minor GC: evacuates all reachable young objects to fresh To-Space nursery chunks (or promotes
/// mature objects to single-block non-moving old gen), updates all roots/shadow frames/handles/
/// remembered-set edges, recycles From-Space nursery chunks in O(1), and rebuilds the remembered
/// set in O(remembered + newly_promoted).
pub fn collectMinor(self: *GenGc) GcError!void {
    const t0 = if (self.trace_recorder) |tr| tr.beginScope() else 0;
    const reloc_before = self.stats.objects_relocated;
    defer if (self.trace_recorder) |tr| tr.endScope(t0, "gc", "gc_minor", @intCast(self.stats.objects_relocated - reloc_before));

    // Read-only pre-pass: validate ALL shadow frames & LinearShadowStack descriptors/alignment/cycles
    // BEFORE evacuating any young object so `error.InvalidStackMap` NEVER corrupts the heap!
    try stackmap_roots.validateAotShadowFrames(self);

    if (self.young.items.len == 0) {
        self.stats.minor_collections += 1;
        return;
    }

    self.scan_queue.clearRetainingCapacity();
    self.young_scratch.clearRetainingCapacity();
    self.young_heap_backed_scratch.clearRetainingCapacity();
    self.remembered_scratch.clearRetainingCapacity();

    // Flip From-Space nursery chunks out of active_chunks so To-Space allocations are guaranteed
    // to land at strictly distinct memory addresses (`dst != cur`).
    var from_chunks = self.nursery.takeActiveChunks();
    var committed = false;
    errdefer if (!committed) {
        for (self.young.items) |y| y.forward_ptr = null;
        self.nursery.reattachAfterOom(self.allocator, &from_chunks);
        self.has_uncommitted_minor = true;
    };

    // 1. Evacuate roots from linked interpreter / bridge frames
    var f = self.root_frame_top;
    while (f) |frame| {
        for (frame.slots) |*slot| {
            if (slot.isTraceable()) {
                try evacuateYoungPtr(self, &slot.ptr);
            }
        }
        f = frame.prev;
    }

    // 1b. Evacuate roots across ALL chained native AOT shadow frames (rewriting in place)
    try stackmap_roots.visitAotShadowFrames(self, evacuateYoungPtr, true);

    // 2. Evacuate external handle table & VM global/stack/exception/borrow roots
    for (self.handle_hooks.items) |hook| {
        try hook.visit_fn(hook.ctx, &evacuateYoungPtr, self);
    }

    // 3. Evacuate remembered set (old -> young edges)
    for (self.remembered.items) |old_parent| {
        for (old_parent.edges) |*edge| {
            try evacuateYoungPtr(self, edge);
        }
    }

    // 4. Cheney-style transitive scan of newly evacuated objects
    var cursor: usize = 0;
    while (cursor < self.scan_queue.items.len) : (cursor += 1) {
        const obj = self.scan_queue.items[cursor];
        for (obj.edges) |*edge| {
            try evacuateYoungPtr(self, edge);
            // Preserve tri-color invariant if a young object promoted to old during active major mark
            if (self.major_marking_active and obj.generation == .old) {
                try major_mark.shadeOldGray(self, edge);
            }
        }
    }

    // 5. Pre-reserve survivor lists so the commit section below is 100% infallible.
    var promoted_count: usize = 0;
    var young_survivor_count: usize = 0;
    for (self.scan_queue.items) |survivor| {
        if (survivor.generation == .old) promoted_count += 1 else young_survivor_count += 1;
    }
    self.old.ensureUnusedCapacity(self.allocator, promoted_count) catch return error.OutOfMemory;
    self.young_scratch.ensureUnusedCapacity(self.allocator, young_survivor_count) catch return error.OutOfMemory;
    self.remembered_scratch.ensureUnusedCapacity(self.allocator, self.remembered.items.len + promoted_count) catch return error.OutOfMemory;

    // Commit point: no error paths remain!
    committed = true;

    var survived_bytes: usize = 0;
    var next_young_bytes: usize = 0;
    for (self.scan_queue.items) |survivor| {
        survived_bytes += survivor.approx_bytes;
        if (survivor.generation == .old) {
            self.old.appendAssumeCapacity(survivor);
            if (hasYoungEdge(survivor)) {
                survivor.in_remembered_set = true;
                self.remembered_scratch.appendAssumeCapacity(survivor);
            }
        } else {
            next_young_bytes += survivor.approx_bytes;
            self.young_scratch.appendAssumeCapacity(survivor);
        }
    }

    for (self.remembered.items) |old_obj| {
        if (hasYoungEdge(old_obj)) {
            old_obj.in_remembered_set = true;
            self.remembered_scratch.appendAssumeCapacity(old_obj);
        } else {
            old_obj.in_remembered_set = false;
        }
    }

    const young_count_before = self.young.items.len;
    const survived_count = self.scan_queue.items.len;
    const swept_count: u64 = @intCast(young_count_before -| survived_count);
    const swept_bytes: usize = self.young_bytes -| survived_bytes;

    // Free ONLY heap-backed young objects (large single_block or resized nursery detached slices).
    for (self.young_heap_backed.items) |hb| {
        freeObjectRaw(self.allocator, hb);
    }
    std.mem.swap(std.ArrayListUnmanaged(*GcObject), &self.young_heap_backed, &self.young_heap_backed_scratch);
    self.young_heap_backed_scratch.clearRetainingCapacity();

    // O(1) recycle of all From-Space nursery chunks!
    self.nursery.recycleChunks(self.allocator, &from_chunks);

    std.mem.swap(std.ArrayListUnmanaged(*GcObject), &self.young, &self.young_scratch);
    self.young_scratch.clearRetainingCapacity();

    std.mem.swap(std.ArrayListUnmanaged(*GcObject), &self.remembered, &self.remembered_scratch);
    self.remembered_scratch.clearRetainingCapacity();
    self.scan_queue.clearRetainingCapacity();

    self.young_bytes = next_young_bytes;
    if (!self.gc_stress_mode) {
        const half_max = @max(gc_mod.DEFAULT_YOUNG_GC_THRESHOLD_BYTES, self.max_heap_bytes / 2);
        self.young_gc_threshold = @min(half_max, @max(gc_mod.DEFAULT_YOUNG_GC_THRESHOLD_BYTES, next_young_bytes *| 2 + (next_young_bytes >> 1)));
        self.young_gc_object_threshold = @max(gc_mod.DEFAULT_YOUNG_GC_OBJECT_THRESHOLD, self.young.items.len *| 2 + (self.young.items.len >> 1));
    }
    self.stats.live_bytes -|= swept_bytes;
    self.stats.objects_swept += swept_count;
    self.stats.young_count = self.young.items.len;
    self.stats.old_count = self.old.items.len;
    self.stats.minor_collections += 1;
}

test "Nursery bump-pointer contiguous allocation and To-Space address relocation" {
    var gc = GenGc.init(std.testing.allocator, 2 * 1024 * 1024);
    defer gc.deinit();

    // Small young objects MUST land in the same nursery chunk with contiguous interior payloads.
    const a = try gc.allocFull(10, .class_instance, 4, 2, 16);
    const b = try gc.allocFull(11, .class_instance, 4, 2, 16);
    try std.testing.expectEqual(AllocMode.nursery, a.alloc_mode);
    try std.testing.expectEqual(AllocMode.nursery, b.alloc_mode);
    try std.testing.expectEqual(@as(usize, 1), gc.nursery.active_chunks.items.len);
    const chunk_start = @intFromPtr(gc.nursery.active_chunks.items[0].buf.ptr);
    const chunk_end = chunk_start + gc.nursery.active_chunks.items[0].buf.len;
    try std.testing.expect(@intFromPtr(a) >= chunk_start and @intFromPtr(a) < chunk_end);
    try std.testing.expect(@intFromPtr(b) > @intFromPtr(a) and @intFromPtr(b) < chunk_end);
    try std.testing.expect(@intFromPtr(a.scalars.ptr) > @intFromPtr(a) and @intFromPtr(a.scalars.ptr) < @intFromPtr(b));
    try std.testing.expect(@intFromPtr(a.edges.ptr) > @intFromPtr(a.scalars.ptr) and @intFromPtr(a.edges.ptr) < @intFromPtr(b));
    try std.testing.expect(@intFromPtr(a.bytes.ptr) > @intFromPtr(a.edges.ptr) and @intFromPtr(a.bytes.ptr) < @intFromPtr(b));

    a.scalars[0] = 0xCAFE_BABE;
    a.bytes[0] = 0x5A;
    try gc.writeEdge(a, 0, b);
    b.scalars[3] = 0xDEAD_1234;

    // Allocate 200 unrooted garbage nursery objects; they MUST be swept in O(1) without per-object frees.
    for (0..200) |i| {
        const g = try gc.allocFull(99, .string_obj, 1, 0, 32);
        g.scalars[0] = i;
    }

    var roots = [_]RootSlot{.{ .kind = .live_ref, .ptr = a }};
    var rf = RootFrame{ .slots = &roots };
    gc.pushRootFrame(&rf);
    defer gc.popRootFrame(&rf);

    const a_addr0 = @intFromPtr(a);
    const b_addr0 = @intFromPtr(b);

    // Minor GC #1: evacuate to brand-new To-Space chunk (strictly distinct addresses!)
    try gc.collectMinor();
    const a1 = roots[0].ptr.?;
    const b1 = a1.edges[0].?;
    try std.testing.expect(@intFromPtr(a1) != a_addr0);
    try std.testing.expect(@intFromPtr(b1) != b_addr0);
    try std.testing.expectEqual(gc_mod.Generation.young, a1.generation);
    try std.testing.expectEqual(AllocMode.nursery, a1.alloc_mode);
    try std.testing.expectEqual(@as(u64, 0xCAFE_BABE), a1.scalars[0]);
    try std.testing.expectEqual(@as(u8, 0x5A), a1.bytes[0]);
    try std.testing.expectEqual(@as(u64, 0xDEAD_1234), b1.scalars[3]);
    try std.testing.expectEqual(@as(usize, 2), gc.stats.young_count);
    try std.testing.expectEqual(@as(u64, 200), gc.stats.objects_swept);
    // From-Space chunk recycled into spare pool!
    try std.testing.expect(gc.nursery.spare_chunks.items.len >= 1);

    // Minor GC #2: promotes a1 & b1 to non-moving single-block old generation!
    try gc.collectMinor();
    const a2 = roots[0].ptr.?;
    const b2 = a2.edges[0].?;
    try std.testing.expectEqual(gc_mod.Generation.old, a2.generation);
    try std.testing.expectEqual(AllocMode.single_block, a2.alloc_mode);
    try std.testing.expectEqual(gc_mod.Generation.old, b2.generation);
    try std.testing.expectEqual(AllocMode.single_block, b2.alloc_mode);
    try std.testing.expectEqual(@as(u64, 0xCAFE_BABE), a2.scalars[0]);
    try std.testing.expectEqual(@as(u64, 0xDEAD_1234), b2.scalars[3]);
}

test "resizePayload safely detaches/re-compacts nursery and old single-block objects with zero leaks" {
    var gc = GenGc.init(std.testing.allocator, 1024 * 1024);
    defer gc.deinit();

    const arr = try gc.allocFull(1, .array_backing, 4, 2, 8);
    try std.testing.expectEqual(AllocMode.nursery, arr.alloc_mode);
    arr.scalars[0] = 111;
    arr.bytes[0] = 0xAA;

    var roots = [_]RootSlot{.{ .kind = .live_ref, .ptr = arr }};
    var rf = RootFrame{ .slots = &roots };
    gc.pushRootFrame(&rf);
    defer gc.popRootFrame(&rf);

    // 1. Small resize while young -> bump-allocated inside nursery (zero mallocs, detached_mask == 0)!
    _ = try gc.resizePayload(&roots[0].ptr, 16, 8, 64);
    const r1 = roots[0].ptr.?;
    try std.testing.expectEqual(@as(u8, 0), r1.detached_mask);
    try std.testing.expectEqual(@as(usize, 0), gc.young_heap_backed.items.len);
    try std.testing.expectEqual(@as(u64, 111), r1.scalars[0]);
    try std.testing.expectEqual(@as(u8, 0xAA), r1.bytes[0]);

    // 2. Large resize (> NURSERY_MAX_OBJ_BYTES) -> detaches cleanly; second large resize does not duplicate tracking!
    _ = try gc.resizePayload(&roots[0].ptr, 32, 16, 20 * 1024);
    const r2a = roots[0].ptr.?;
    try std.testing.expectEqual(@as(u8, DETACHED_BYTES), r2a.detached_mask);
    try std.testing.expect(r2a.in_heap_backed_list);
    try std.testing.expectEqual(@as(usize, 1), gc.young_heap_backed.items.len);

    _ = try gc.resizePayload(&roots[0].ptr, 32, 16, 24 * 1024);
    const r2 = roots[0].ptr.?;
    try std.testing.expectEqual(@as(usize, 1), gc.young_heap_backed.items.len);
    r2.scalars[31] = 222;
    r2.bytes[24 * 1024 - 1] = 0xBB;

    // 3. Shrink back small & survive minor GC #1 -> re-compacted back into contiguous To-Space nursery (`detached_mask == 0`)!
    _ = try gc.resizePayload(&roots[0].ptr, 32, 16, 128);
    roots[0].ptr.?.bytes[127] = 0xBB;
    try gc.collectMinor();
    const r3 = roots[0].ptr.?;
    try std.testing.expectEqual(AllocMode.nursery, r3.alloc_mode);
    try std.testing.expectEqual(@as(u8, 0), r3.detached_mask);
    try std.testing.expectEqual(@as(u64, 111), r3.scalars[0]);
    try std.testing.expectEqual(@as(u64, 222), r3.scalars[31]);
    try std.testing.expectEqual(@as(u8, 0xBB), r3.bytes[127]);

    // 4. Promote to old single-block on minor GC #2, then resize old object twice and sweep on major GC!
    try gc.collectMinor();
    const r_old = roots[0].ptr.?;
    try std.testing.expectEqual(gc_mod.Generation.old, r_old.generation);
    try std.testing.expectEqual(AllocMode.single_block, r_old.alloc_mode);
    _ = try gc.resizePayload(&roots[0].ptr, 64, 0, 256);
    try std.testing.expectEqual(@as(u8, DETACHED_SCALARS | DETACHED_BYTES), r_old.detached_mask);
    _ = try gc.resizePayload(&roots[0].ptr, 0, 4, 0);
    try std.testing.expectEqual(@as(u8, DETACHED_EDGES), r_old.detached_mask);

    // Unroot and major sweep -> live_bytes drops to exact 0, testing.allocator verifies zero leaks!
    roots[0].ptr = null;
    try gc.collectMajorFull();
    try std.testing.expectEqual(@as(usize, 0), gc.stats.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), gc.stats.old_count);
}

test "Strict max_heap_bytes OOM budget enforcement on nursery, large single-block, and resizePayload" {
    var gc = GenGc.init(std.testing.allocator, 4096);
    defer gc.deinit();

    // Large object exceeding max_heap_bytes fails cleanly with OutOfMemory.
    try std.testing.expectError(error.OutOfMemory, gc.allocFull(1, .string_obj, 0, 0, 8192));
    try std.testing.expectEqual(@as(usize, 0), gc.stats.live_bytes);

    // Fill near budget with rooted object, then verify resizePayload triggers OOM without corrupting state.
    const obj = try gc.allocFull(2, .array_backing, 0, 0, 2048);
    obj.bytes[0] = 0x77;
    var roots = [_]RootSlot{.{ .kind = .live_ref, .ptr = obj }};
    var rf = RootFrame{ .slots = &roots };
    gc.pushRootFrame(&rf);
    defer gc.popRootFrame(&rf);

    try std.testing.expectError(error.OutOfMemory, gc.resizePayload(&roots[0].ptr, 0, 0, 6000));
    try std.testing.expectEqual(@as(u8, 0x77), roots[0].ptr.?.bytes[0]);
    try std.testing.expectEqual(@as(usize, 2048), roots[0].ptr.?.bytes.len);

    // Unrooted garbage is automatically collected to make room within budget!
    for (0..32) |_| {
        _ = try gc.allocFull(3, .string_obj, 0, 0, 512);
    }
    try std.testing.expect(gc.stats.minor_collections >= 1);
    try std.testing.expect(gc.stats.live_bytes <= 4096);
    try std.testing.expectEqual(@as(u8, 0x77), roots[0].ptr.?.bytes[0]);
}
