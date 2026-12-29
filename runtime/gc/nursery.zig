// SPDX-License-Identifier: MIT
//! Bump-pointer young-generation nursery arena, single-block contiguous `GcObject` allocation,
//! `resizePayload`, and moving To-Space Cheney minor GC evacuation for `GenGc`.
const std = @import("std");
const gc_mod = @import("../gen-gc.zig");
const stackmap_roots = @import("stackmap-roots.zig");
const major_mark = @import("major-mark.zig");

const GenGc = gc_mod.GenGc;
const GcObject = gc_mod.GcObject;
const CompactObj16 = gc_mod.CompactObj16;
const CompactObj8 = gc_mod.CompactObj8;
const COMPACT_OBJ_BIT = gc_mod.COMPACT_OBJ_BIT;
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
pub const NURSERY_MAX_CHUNK_BYTES: usize = 8 * 1024 * 1024;
pub const NURSERY_MAX_OBJ_BYTES: usize = 16 * 1024;
pub const MAX_SPARE_CHUNKS: usize = 2;

pub const CHUNK_PAGE_BYTES: usize = 64 * 1024;
pub const CHUNK_PAGE_MASK: usize = ~(CHUNK_PAGE_BYTES - 1);
pub const CHUNK_HEADER_BYTES: usize = 64;
pub const CHUNK_PAGE_MAGIC: u64 = 0x5453_4647_5041_4745; // "TSFGPAGE"

/// Mimalloc-style 64-byte page header placed at offset 0 of every 64 KiB-aligned Nursery/To-Space chunk.
/// Enables O(1) `ptr & ~0xFFFF` young-page metadata lookup without reading fat per-object headers.
pub const ChunkPageHeader = extern struct {
    magic: u64 = CHUNK_PAGE_MAGIC,
    chunk_bytes: usize = 0,
    generation: u8 = 0, // 0 = .young
    arena_kind: u8 = 1, // 1 = nursery semi-space
    flags: u16 = 0,
    reserved0: u32 = 0,
    reserved_pad: [40]u8 = @splat(0),

    comptime {
        if (@sizeOf(ChunkPageHeader) != CHUNK_HEADER_BYTES) {
            @compileError("ChunkPageHeader must be exactly 64 bytes");
        }
    }
};

/// O(1) Mimalloc-style 64 KiB page-header lookup from any interior object pointer inside an aligned chunk.
pub inline fn pageHeaderFromAlignedPtr(ptr: *const anyopaque) *const ChunkPageHeader {
    const page_addr: usize = @intFromPtr(ptr) & CHUNK_PAGE_MASK;
    return @ptrFromInt(page_addr);
}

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
    page_aligned_64k: bool = false,

    pub inline fn headerBytes(self: NurseryChunk) usize {
        return if (self.page_aligned_64k) CHUNK_HEADER_BYTES else 0;
    }

    pub inline fn free(self: NurseryChunk, allocator: std.mem.Allocator) void {
        if (self.page_aligned_64k) {
            const aligned_ptr: [*]align(65536) u8 = @alignCast(self.buf.ptr);
            allocator.free(aligned_ptr[0..self.buf.len]);
        } else {
            allocator.free(self.buf);
        }
    }
};

/// Bump-pointer semi-space arena for young objects (`<= NURSERY_MAX_OBJ_BYTES`).
/// Grows chunk sizes geometrically up to 2 MiB and recycles From-Space chunks into
/// `spare_chunks` after minor GC so steady-state allocations perform zero OS/libc mallocs.
pub const NurseryArena = struct {
    active_chunks: std.ArrayList(NurseryChunk) = .empty,
    spare_chunks: std.ArrayList(NurseryChunk) = .empty,
    cur_base: ?[*]align(16) u8 = null,
    cursor: usize = 0,
    cap: usize = 0,
    next_chunk_size: usize = NURSERY_INIT_CHUNK_BYTES,
    max_chunk_bytes: usize = 2 * 1024 * 1024,

    pub fn deinit(self: *NurseryArena, allocator: std.mem.Allocator) void {
        for (self.active_chunks.items) |ch| ch.free(allocator);
        for (self.spare_chunks.items) |ch| ch.free(allocator);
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
        // 1. Try to pop a recycled spare chunk large enough to hold `header + aligned_size`.
        var idx = self.spare_chunks.items.len;
        while (idx > 0) {
            idx -= 1;
            const cand = self.spare_chunks.items[idx];
            const hdr_sz = cand.headerBytes();
            if (cand.buf.len >= hdr_sz + aligned_size) {
                const ch = self.spare_chunks.swapRemove(idx);
                self.active_chunks.append(allocator, ch) catch {
                    self.spare_chunks.appendAssumeCapacity(ch);
                    return error.OutOfMemory;
                };
                // Page 0 header was stamped at chunk allocation and is never overwritten (`cursor >= CHUNK_HEADER_BYTES`).
                self.cur_base = ch.buf.ptr;
                self.cursor = hdr_sz + aligned_size;
                self.cap = ch.buf.len;
                return @alignCast(ch.buf.ptr + hdr_sz);
            }
        }

        // 2. Compute adaptive chunk size (4 KiB .. max_chunk_bytes, clamped gracefully for small test heaps).
        const heap_cap = @min(self.max_chunk_bytes, @max(NURSERY_MIN_CHUNK_BYTES, max_heap_bytes));
        const use_page_hdr = heap_cap >= CHUNK_PAGE_BYTES and @max(aligned_size + CHUNK_HEADER_BYTES, @min(self.next_chunk_size, heap_cap)) >= CHUNK_PAGE_BYTES;
        if (use_page_hdr) {
            const target_sz = @max(aligned_size + CHUNK_HEADER_BYTES, @min(self.next_chunk_size, heap_cap));
            const chunk_sz = std.mem.alignForward(usize, target_sz, CHUNK_PAGE_BYTES);
            const buf64k = allocator.alignedAlloc(u8, comptime std.mem.Alignment.fromByteUnits(CHUNK_PAGE_BYTES), chunk_sz) catch return error.OutOfMemory;
            const num_pages = chunk_sz / CHUNK_PAGE_BYTES;
            for (0..num_pages) |pi| {
                const ph: *ChunkPageHeader = @ptrCast(@alignCast(buf64k.ptr + pi * CHUNK_PAGE_BYTES));
                ph.* = .{ .magic = CHUNK_PAGE_MAGIC, .chunk_bytes = chunk_sz, .generation = 0, .arena_kind = 1 };
            }
            const ch = NurseryChunk{ .buf = buf64k, .page_aligned_64k = true };
            self.active_chunks.append(allocator, ch) catch {
                ch.free(allocator);
                return error.OutOfMemory;
            };
            if (self.next_chunk_size < NURSERY_MAX_CHUNK_BYTES) {
                self.next_chunk_size = @min(NURSERY_MAX_CHUNK_BYTES, self.next_chunk_size *| 4);
            }
            self.cur_base = buf64k.ptr;
            self.cursor = CHUNK_HEADER_BYTES + aligned_size;
            self.cap = buf64k.len;
            return @alignCast(buf64k.ptr + CHUNK_HEADER_BYTES);
        }

        const target_sz = @max(aligned_size, @min(self.next_chunk_size, heap_cap));
        const chunk_sz = std.mem.alignForward(usize, target_sz, 16);
        const buf = allocator.alignedAlloc(u8, .@"16", chunk_sz) catch return error.OutOfMemory;
        const ch = NurseryChunk{ .buf = buf, .page_aligned_64k = false };
        self.active_chunks.append(allocator, ch) catch {
            ch.free(allocator);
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

    pub fn takeActiveChunks(self: *NurseryArena) std.ArrayList(NurseryChunk) {
        const taken = self.active_chunks;
        self.active_chunks = .empty;
        self.cur_base = null;
        self.cursor = 0;
        self.cap = 0;
        return taken;
    }

    pub fn recycleChunks(self: *NurseryArena, allocator: std.mem.Allocator, from_chunks: *std.ArrayList(NurseryChunk)) void {
        for (from_chunks.items) |ch| {
            if (self.spare_chunks.items.len < MAX_SPARE_CHUNKS) {
                self.spare_chunks.append(allocator, ch) catch {
                    ch.free(allocator);
                };
            } else {
                // Keep the largest chunks in the spare pool so steady-state uses 2 MiB chunks.
                var min_idx: usize = 0;
                for (self.spare_chunks.items, 0..) |sp, i| {
                    if (sp.buf.len < self.spare_chunks.items[min_idx].buf.len) min_idx = i;
                }
                if (ch.buf.len > self.spare_chunks.items[min_idx].buf.len) {
                    self.spare_chunks.items[min_idx].free(allocator);
                    self.spare_chunks.items[min_idx] = ch;
                } else {
                    ch.free(allocator);
                }
            }
        }
        from_chunks.deinit(allocator);
    }

    pub fn reattachAfterOom(self: *NurseryArena, allocator: std.mem.Allocator, from_chunks: *std.ArrayList(NurseryChunk)) void {
        for (from_chunks.items) |ch| {
            self.active_chunks.append(allocator, ch) catch {
                ch.free(allocator);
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
    if (obj.isCompact8()) {
        const c8 = obj.asCompact8Const();
        if (c8.getAllocMode() == .single_block) {
            const raw: [*]align(8) u8 = @ptrCast(@alignCast(obj));
            allocator.free(raw[0..c8.totalBlockBytes()]);
        }
        return;
    }
    if (obj.isCompact16()) {
        const c = obj.asCompactConst();
        if (c.getAllocMode() == .single_block) {
            const raw: [*]align(8) u8 = @ptrCast(@alignCast(obj));
            allocator.free(raw[0..c.totalBlockBytes()]);
        }
        return;
    }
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

pub inline fn copyAlignedBytes8(dst: [*]align(8) u8, src: [*]align(8) const u8, byte_len: usize) void {
    @setRuntimeSafety(false);
    const words = byte_len >> 3;
    const d64: [*]u64 = @ptrCast(dst);
    const s64: [*]const u64 = @ptrCast(src);
    const Vec2 = @Vector(2, u64);
    var w: usize = 0;
    while (w + 4 <= words) : (w += 4) {
        const v0 = @as(*align(8) const Vec2, @ptrCast(s64 + w)).*;
        const v1 = @as(*align(8) const Vec2, @ptrCast(s64 + w + 2)).*;
        @as(*align(8) Vec2, @ptrCast(d64 + w)).* = v0;
        @as(*align(8) Vec2, @ptrCast(d64 + w + 2)).* = v1;
        asm volatile ("" ::: .{});
    }
    if (w + 2 <= words) {
        @as(*align(8) Vec2, @ptrCast(d64 + w)).* = @as(*align(8) const Vec2, @ptrCast(s64 + w)).*;
        w += 2;
    }
    if (w < words) {
        d64[w] = s64[w];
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

const CopiedPayload = struct { scalars: []u64, edges: []?*GcObject, bytes: []u8 };

inline fn slicePayloadCopied(
    base: [*]align(8) u8,
    layout: BlockLayout,
    src: *const GcObject,
) CopiedPayload {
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
    const pending: usize = self.nursery.cursor -| self.nursery_synced_cursor;
    return (self.young_bytes +| pending) >= self.young_gc_threshold or
        self.young.items.len >= self.young_gc_object_threshold;
}

pub fn ensureBudget(self: *GenGc, additional_bytes: usize) GcError!void {
    self.flushAotNurseryAccounting();
    defer self.refreshAotNurseryLimit();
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
    self.flushAotNurseryAccounting();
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
    self.syncAndRefreshAotNurseryLimit();
    return obj;
}

/// Single-pass zero-relocation bump-pointer nursery byte-object allocation (for `.string_obj` / `.byte_array`).
/// Guards `!shouldCollectMinor(self)` so GC thresholds stay exact, avoids double-zeroing `src_bytes`,
/// and guarantees zero moving GC relocation when returning non-null!
pub inline fn allocNurseryBytesFast(
    self: *GenGc,
    kind: ObjectKind,
    src_bytes: []const u8,
) ?*GcObject {
    @setRuntimeSafety(false);
    self.flushAotNurseryAccounting();
    if (shouldCollectMinor(self) or self.young.items.len >= self.young.capacity) return null;
    const byte_len = src_bytes.len;
    if (byte_len > NURSERY_MAX_OBJ_BYTES or self.nursery.cur_base == null) return null;
    const hdr_size = comptime std.mem.alignForward(usize, @sizeOf(GcObject), 8);
    const layout_total = (hdr_size + byte_len + 7) & ~@as(usize, 7);
    if (layout_total > NURSERY_MAX_OBJ_BYTES or self.nursery.cursor + layout_total > self.nursery.cap) return null;
    const approx_bytes = @sizeOf(GcObject) + byte_len;
    if (self.stats.live_bytes + approx_bytes > self.max_heap_bytes or layout_total > self.nursery.maxObjBytes(self.max_heap_bytes)) return null;

    const base: [*]align(8) u8 = @alignCast(self.nursery.cur_base.? + self.nursery.cursor);
    self.nursery.cursor += layout_total;
    const bytes: []u8 = if (byte_len > 0) blk: {
        @as(*align(8) u64, @ptrCast(@alignCast(base + layout_total - 8))).* = 0;
        const dst = (base + hdr_size)[0..byte_len];
        @memcpy(dst, src_bytes);
        break :blk dst;
    } else &.{};

    const obj: *GcObject = @ptrCast(base);
    obj.* = .{
        .id = self.next_id,
        .type_id = 0,
        .kind = kind,
        .generation = .young,
        .age = 0,
        .color = if (self.major_marking_active) .black else .white,
        .in_remembered_set = false,
        .alloc_mode = .nursery,
        .detached_mask = 0,
        .in_heap_backed_list = false,
        .scalars = &.{},
        .edges = &.{},
        .bytes = bytes,
        .approx_bytes = approx_bytes,
        .block_bytes = 0,
        .forward_ptr = null,
    };
    self.young.appendAssumeCapacity(obj);
    self.next_id += 1;
    self.young_bytes += approx_bytes;
    self.stats.live_bytes += approx_bytes;
    self.syncAndRefreshAotNurseryLimit();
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

pub inline fn allocNurseryCompactFast(
    self: *GenGc,
    type_id: u32,
    is_value_box: bool,
    scalar_count: u8,
    edge_count: u8,
) ?*GcObject {
    @setRuntimeSafety(false);
    self.flushAotNurseryAccounting();
    if (self.gc_stress_mode or self.young.items.len >= self.young.capacity) return null;
    const words = @max(@as(usize, 1), @as(usize, scalar_count) + @as(usize, edge_count));
    const total_bytes: usize = 16 + words * 8;
    if (total_bytes > NURSERY_MAX_OBJ_BYTES or self.nursery.cursor + total_bytes > self.nursery.cap) return null;
    if (self.stats.live_bytes + total_bytes > self.max_heap_bytes or total_bytes > self.nursery.maxObjBytes(self.max_heap_bytes)) return null;

    const base: [*]align(8) u8 = @alignCast(self.nursery.cur_base.? + self.nursery.cursor);
    self.nursery.cursor += total_bytes;
    zeroAlignedBytes8(@alignCast(base + 16), total_bytes - 16);

    const color: gc_mod.MarkColor = if (self.major_marking_active) .black else .white;
    const c: *CompactObj16 = @ptrCast(base);
    c.* = .{
        .id_and_flag = self.next_id | COMPACT_OBJ_BIT,
        .type_id = type_id,
        .num_scalars = scalar_count,
        .num_edges = edge_count,
        .flags = CompactObj16.packFlags(.young, color, false, .nursery, is_value_box, 0),
        .is_forwarded = 0,
    };
    const obj: *GcObject = @ptrCast(c);
    self.young.appendAssumeCapacity(obj);
    self.next_id += 1;
    self.young_bytes += total_bytes;
    self.stats.live_bytes += total_bytes;
    self.syncAndRefreshAotNurseryLimit();
    return obj;
}

pub fn allocCompact(
    self: *GenGc,
    type_id: u32,
    is_value_box: bool,
    scalar_count: u8,
    edge_count: u8,
) GcError!*GcObject {
    if (allocNurseryCompactFast(self, type_id, is_value_box, scalar_count, edge_count)) |fast_obj| return fast_obj;
    defer self.syncAndRefreshAotNurseryLimit();
    const words = @max(@as(usize, 1), @as(usize, scalar_count) + @as(usize, edge_count));
    const total_bytes: usize = 16 + words * 8;
    try ensureBudget(self, total_bytes);

    const use_nursery = total_bytes <= self.nursery.maxObjBytes(self.max_heap_bytes);
    self.young.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    if (!use_nursery) {
        self.young_heap_backed.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    }

    const base: [*]align(8) u8 = if (use_nursery)
        try self.nursery.alloc(self.allocator, self.max_heap_bytes, total_bytes)
    else blk: {
        const mem = self.allocator.alignedAlloc(u8, .@"8", total_bytes) catch return error.OutOfMemory;
        break :blk mem.ptr;
    };

    zeroAlignedBytes8(@alignCast(base + 16), total_bytes - 16);
    const color: gc_mod.MarkColor = if (self.major_marking_active) .black else .white;
    const mode: AllocMode = if (use_nursery) .nursery else .single_block;
    const c: *CompactObj16 = @ptrCast(base);
    c.* = .{
        .id_and_flag = self.next_id | COMPACT_OBJ_BIT,
        .type_id = type_id,
        .num_scalars = scalar_count,
        .num_edges = edge_count,
        .flags = CompactObj16.packFlags(.young, color, false, mode, is_value_box, 0),
        .is_forwarded = 0,
    };
    const obj: *GcObject = @ptrCast(c);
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

pub inline fn allocNurseryCompact8Fast(
    self: *GenGc,
    type_id: u16,
    is_value_box: bool,
    scalar_count: u8,
    edge_count: u8,
) ?*GcObject {
    @setRuntimeSafety(false);
    if (scalar_count > 15 or edge_count > 15) return null;
    self.flushAotNurseryAccounting();
    if (self.gc_stress_mode or self.young.items.len >= self.young.capacity) return null;
    const words = @max(@as(usize, 1), @as(usize, scalar_count) + @as(usize, edge_count));
    const total_bytes: usize = 8 + words * 8;
    if (total_bytes > NURSERY_MAX_OBJ_BYTES or self.nursery.cursor + total_bytes > self.nursery.cap) return null;
    if (self.stats.live_bytes + total_bytes > self.max_heap_bytes or total_bytes > self.nursery.maxObjBytes(self.max_heap_bytes)) return null;

    const base: [*]align(8) u8 = @alignCast(self.nursery.cur_base.? + self.nursery.cursor);
    self.nursery.cursor += total_bytes;
    zeroAlignedBytes8(@alignCast(base + 8), total_bytes - 8);

    const color: gc_mod.MarkColor = if (self.major_marking_active) .black else .white;
    const c8: *CompactObj8 = @ptrCast(base);
    c8.* = .{
        .type_id = type_id,
        .flags = CompactObj16.packFlags(.young, color, false, .nursery, is_value_box, 0),
        .shape = CompactObj8.packShape(scalar_count, edge_count),
        .hi32 = CompactObj8.HI32_TAG_BITS,
    };
    const obj: *GcObject = @ptrCast(c8);
    self.young.appendAssumeCapacity(obj);
    self.young_bytes += total_bytes;
    self.stats.live_bytes += total_bytes;
    self.syncAndRefreshAotNurseryLimit();
    return obj;
}

pub fn allocCompact8(
    self: *GenGc,
    type_id: u16,
    is_value_box: bool,
    scalar_count: u8,
    edge_count: u8,
) GcError!*GcObject {
    std.debug.assert(scalar_count <= 15 and edge_count <= 15);
    if (allocNurseryCompact8Fast(self, type_id, is_value_box, scalar_count, edge_count)) |fast_obj| return fast_obj;
    defer self.syncAndRefreshAotNurseryLimit();
    const words = @max(@as(usize, 1), @as(usize, scalar_count) + @as(usize, edge_count));
    const total_bytes: usize = 8 + words * 8;
    try ensureBudget(self, total_bytes);

    const use_nursery = total_bytes <= self.nursery.maxObjBytes(self.max_heap_bytes);
    self.young.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    if (!use_nursery) {
        self.young_heap_backed.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    }

    const base: [*]align(8) u8 = if (use_nursery)
        try self.nursery.alloc(self.allocator, self.max_heap_bytes, total_bytes)
    else blk: {
        const mem = self.allocator.alignedAlloc(u8, .@"8", total_bytes) catch return error.OutOfMemory;
        break :blk mem.ptr;
    };

    zeroAlignedBytes8(@alignCast(base + 8), total_bytes - 8);
    const color: gc_mod.MarkColor = if (self.major_marking_active) .black else .white;
    const mode: AllocMode = if (use_nursery) .nursery else .single_block;
    const c8: *CompactObj8 = @ptrCast(base);
    c8.* = .{
        .type_id = type_id,
        .flags = CompactObj16.packFlags(.young, color, false, mode, is_value_box, 0),
        .shape = CompactObj8.packShape(scalar_count, edge_count),
        .hi32 = CompactObj8.HI32_TAG_BITS,
    };
    const obj: *GcObject = @ptrCast(c8);
    self.young.appendAssumeCapacity(obj);
    if (!use_nursery) {
        self.young_heap_backed.appendAssumeCapacity(obj);
    }
    self.young_bytes += total_bytes;
    self.stats.live_bytes += total_bytes;
    self.stats.young_count = self.young.items.len;
    return obj;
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
    defer self.syncAndRefreshAotNurseryLimit();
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
    self.flushAotNurseryAccounting();
    defer self.syncAndRefreshAotNurseryLimit();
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
    const effective_approx = if (obj.generation == .old and self.region.contains(obj)) @max(new_approx, obj.block_bytes) else new_approx;
    obj.approx_bytes = effective_approx;
    if (effective_approx >= actual_old) {
        const diff = effective_approx - actual_old;
        self.stats.live_bytes += diff;
        if (obj.generation == .young) self.young_bytes += diff;
    } else {
        const diff = actual_old - effective_approx;
        self.stats.live_bytes -|= diff;
        if (obj.generation == .young) self.young_bytes -|= diff;
    }
    if (obj.generation == .old and obj.detached_mask != 0) {
        self.region.markDetachedIfContains(obj);
    }
    return obj;
}

inline fn copyWordsExact(dst: [*]align(8) u8, src: [*]align(8) const u8, total_bytes: usize) void {
    @setRuntimeSafety(false);
    const d64: [*]u64 = @ptrCast(dst);
    const s64: [*]const u64 = @ptrCast(src);
    switch (total_bytes) {
        16 => {
            d64[0] = s64[0];
            d64[1] = s64[1];
        },
        24 => {
            d64[0] = s64[0];
            d64[1] = s64[1];
            d64[2] = s64[2];
        },
        32 => {
            d64[0] = s64[0];
            d64[1] = s64[1];
            d64[2] = s64[2];
            d64[3] = s64[3];
        },
        40 => {
            d64[0] = s64[0];
            d64[1] = s64[1];
            d64[2] = s64[2];
            d64[3] = s64[3];
            d64[4] = s64[4];
        },
        else => copyAlignedBytes8(dst, src, total_bytes),
    }
}

inline fn allocNurseryEvac(self: *GenGc, total_bytes: usize) GcError![*]align(8) u8 {
    @setRuntimeSafety(false);
    if (self.nursery.cursor + total_bytes <= self.nursery.cap) {
        const ptr: [*]align(8) u8 = @alignCast(self.nursery.cur_base.? + self.nursery.cursor);
        self.nursery.cursor += total_bytes;
        return ptr;
    }
    return self.nursery.allocSlow(self.allocator, self.max_heap_bytes, total_bytes);
}

inline fn reserveScanSlot(self: *GenGc) GcError!void {
    if (self.scan_queue.items.len == self.scan_queue.capacity) {
        self.scan_queue.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    }
}

inline fn isYoungObj(cur: *const GcObject) bool {
    @setRuntimeSafety(false);
    const w0 = cur.id;
    const tag = w0 & gc_mod.COMPACT8_TAG_MASK;
    if (tag == gc_mod.COMPACT8_TAG_MASK) return (cur.asCompact8Const().flags & 0x01) == 0;
    if (tag == COMPACT_OBJ_BIT) return (cur.asCompactConst().flags & 0x01) == 0;
    return cur.generation == .young;
}

pub inline fn evacuateYoungPtr(self: *GenGc, slot: *?*GcObject) GcError!void {
    return evacuateYoungPtrCtx(self, slot, self.nursery.maxObjBytes(self.max_heap_bytes), self.major_marking_active);
}

inline fn evacuateYoungPtrCtx(self: *GenGc, slot: *?*GcObject, max_nursery_obj: usize, major_active: bool) GcError!void {
    @setRuntimeSafety(false);
    const cur = slot.* orelse return;
    const w0 = cur.id;
    const tag = w0 & gc_mod.COMPACT8_TAG_MASK;
    if (tag == gc_mod.COMPACT8_TAG_MASK) {
        const c8 = cur.asCompact8();
        if ((c8.flags & 0x01) != 0) return;
        if ((c8.hi32 & CompactObj8.HI32_FWD_BIT) != 0) {
            const raw: [*]align(8) const u8 = @ptrCast(@alignCast(c8));
            slot.* = @as(*const ?*GcObject, @ptrCast(@alignCast(raw + 8))).*;
            return;
        }
        return evacuateCompact8Slow(self, slot, c8, max_nursery_obj, major_active);
    }
    if (tag == COMPACT_OBJ_BIT) {
        const c = cur.asCompact();
        if ((c.flags & 0x01) != 0) return;
        if (c.is_forwarded != 0) {
            const raw: [*]align(8) const u8 = @ptrCast(@alignCast(c));
            slot.* = @as(*const ?*GcObject, @ptrCast(@alignCast(raw + 16))).*;
            return;
        }
        return evacuateCompact16Slow(self, slot, c, max_nursery_obj, major_active);
    }
    if (cur.generation == .old) return;
    if (cur.forward_ptr) |relocated| {
        slot.* = relocated;
        return;
    }
    return evacuateFullSlow(self, slot, cur, max_nursery_obj, major_active);
}

fn evacuateYoungPtrVis(self: *GenGc, slot: *?*GcObject) GcError!void {
    return evacuateYoungPtr(self, slot);
}

noinline fn evacuateCompact8Slow(self: *GenGc, slot: *?*GcObject, c8: *CompactObj8, max_nursery_obj: usize, major_active: bool) GcError!void {
    @setRuntimeSafety(false);
    const total_bytes = c8.totalBlockBytes();
    const next_age: u8 = @min(3, c8.getAge() +| 1);
    const promote = next_age >= self.promotion_age;
    const use_nursery = !promote and total_bytes <= max_nursery_obj;

    try reserveScanSlot(self);
    if (!promote and !use_nursery) {
        self.young_heap_backed_scratch.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    }

    const base: [*]align(8) u8 = if (use_nursery)
        try allocNurseryEvac(self, total_bytes)
    else blk: {
        const mem = self.allocator.alignedAlloc(u8, .@"8", total_bytes) catch return error.OutOfMemory;
        break :blk mem.ptr;
    };

    const src_bytes: [*]align(8) const u8 = @ptrCast(@alignCast(c8));
    copyWordsExact(base, src_bytes, total_bytes);
    const dst_c8: *CompactObj8 = @ptrCast(base);
    const dst_gen: gc_mod.Generation = if (promote) .old else .young;
    const dst_col: gc_mod.MarkColor = if (major_active) .black else .white;
    const dst_mode: AllocMode = if (use_nursery) .nursery else .single_block;
    dst_c8.flags = CompactObj16.packFlags(dst_gen, dst_col, false, dst_mode, c8.isValueBox(), next_age);
    dst_c8.setForwarded(false);

    const dst: *GcObject = @ptrCast(dst_c8);
    if (self.ext_c8_ids.count() > 0 and c8.getInlineId29() == CompactObj8.EXT_ID29_SENTINEL) {
        if (self.ext_c8_ids.get(@intFromPtr(c8))) |sid| {
            self.ext_c8_ids.put(self.allocator, @intFromPtr(dst_c8), sid) catch return error.OutOfMemory;
        }
    }
    if (!promote and !use_nursery) {
        self.young_heap_backed_scratch.appendAssumeCapacity(dst);
    }
    c8.setForwardPtr(dst);
    self.scan_queue.appendAssumeCapacity(dst);
    self.stats.objects_relocated += 1;
    if (promote) self.stats.objects_promoted += 1;
    slot.* = dst;
}

noinline fn evacuateCompact16Slow(self: *GenGc, slot: *?*GcObject, c: *CompactObj16, max_nursery_obj: usize, major_active: bool) GcError!void {
    @setRuntimeSafety(false);
    const total_bytes = c.totalBlockBytes();
    const next_age: u8 = @min(3, c.getAge() +| 1);
    const promote = next_age >= self.promotion_age;
    const use_nursery = !promote and total_bytes <= max_nursery_obj;

    try reserveScanSlot(self);
    if (!promote and !use_nursery) {
        self.young_heap_backed_scratch.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    }

    const base: [*]align(8) u8 = if (use_nursery)
        try allocNurseryEvac(self, total_bytes)
    else blk: {
        const mem = self.allocator.alignedAlloc(u8, .@"8", total_bytes) catch return error.OutOfMemory;
        break :blk mem.ptr;
    };

    const src_bytes: [*]align(8) const u8 = @ptrCast(@alignCast(c));
    copyWordsExact(base, src_bytes, total_bytes);
    const dst_c: *CompactObj16 = @ptrCast(base);
    const dst_gen: gc_mod.Generation = if (promote) .old else .young;
    const dst_col: gc_mod.MarkColor = if (major_active) .black else .white;
    const dst_mode: AllocMode = if (use_nursery) .nursery else .single_block;
    dst_c.flags = CompactObj16.packFlags(dst_gen, dst_col, false, dst_mode, c.isValueBox(), next_age);
    dst_c.is_forwarded = 0;

    const dst: *GcObject = @ptrCast(dst_c);
    if (!promote and !use_nursery) {
        self.young_heap_backed_scratch.appendAssumeCapacity(dst);
    }
    c.setForwardPtr(dst);
    self.scan_queue.appendAssumeCapacity(dst);
    self.stats.objects_relocated += 1;
    if (promote) self.stats.objects_promoted += 1;
    slot.* = dst;
}

noinline fn evacuateFullSlow(self: *GenGc, slot: *?*GcObject, cur: *GcObject, max_nursery_obj: usize, major_active: bool) GcError!void {
    @setRuntimeSafety(false);
    const hdr_size = comptime std.mem.alignForward(usize, @sizeOf(GcObject), 8);
    const is_str_view = (cur.kind == .string_obj and cur.edges.len == 1 and cur.edges[0] != null and cur.detached_mask == 0);
    const s_len = cur.scalars.len;
    const e_len = cur.edges.len;
    const b_len = cur.bytes.len;
    const edges_off = hdr_size + s_len * @sizeOf(u64);
    const bytes_off = edges_off + e_len * @sizeOf(?*GcObject);
    const src_base: [*]align(8) const u8 = @ptrCast(@alignCast(cur));
    const is_contig = cur.detached_mask == 0 and !is_str_view and
        (s_len == 0 or @intFromPtr(cur.scalars.ptr) == @intFromPtr(src_base + hdr_size)) and
        (e_len == 0 or @intFromPtr(cur.edges.ptr) == @intFromPtr(src_base + edges_off)) and
        (b_len == 0 or @intFromPtr(cur.bytes.ptr) == @intFromPtr(src_base + bytes_off));
    const total_bytes: usize = if (is_str_view)
        (bytes_off + 7) & ~@as(usize, 7)
    else
        (bytes_off + b_len + 7) & ~@as(usize, 7);
    const next_age = cur.age +| 1;
    const promote = next_age >= self.promotion_age;
    const use_nursery = !promote and total_bytes <= max_nursery_obj;

    try reserveScanSlot(self);
    if (!promote and !use_nursery) {
        self.young_heap_backed_scratch.ensureUnusedCapacity(self.allocator, 1) catch return error.OutOfMemory;
    }

    const base: [*]align(8) u8 = if (use_nursery)
        try allocNurseryEvac(self, total_bytes)
    else blk: {
        const mem = self.allocator.alignedAlloc(u8, .@"8", total_bytes) catch return error.OutOfMemory;
        break :blk mem.ptr;
    };

    const dst: *GcObject = @ptrCast(base);
    const slices: CopiedPayload = if (is_contig) blk: {
        if (total_bytes > hdr_size) {
            copyAlignedBytes8(@alignCast(base + hdr_size), @alignCast(src_base + hdr_size), total_bytes - hdr_size);
        }
        break :blk .{
            .scalars = if (s_len > 0) @as([*]u64, @ptrCast(@alignCast(base + hdr_size)))[0..s_len] else &.{},
            .edges = if (e_len > 0) @as([*]?*GcObject, @ptrCast(@alignCast(base + edges_off)))[0..e_len] else &.{},
            .bytes = if (b_len > 0) (base + bytes_off)[0..b_len] else &.{},
        };
    } else if (is_str_view) blk: {
        const s_out: []u64 = if (s_len > 0) sblk: {
            const s = @as([*]u64, @ptrCast(@alignCast(base + hdr_size)))[0..s_len];
            @memcpy(s, cur.scalars);
            break :sblk s;
        } else &.{};
        const e_out: []?*GcObject = if (e_len > 0) eblk: {
            const e = @as([*]?*GcObject, @ptrCast(@alignCast(base + edges_off)))[0..e_len];
            @memcpy(e, cur.edges);
            break :eblk e;
        } else &.{};
        break :blk .{ .scalars = s_out, .edges = e_out, .bytes = cur.bytes };
    } else slicePayloadCopied(base, .{
        .scalars_off = hdr_size,
        .edges_off = edges_off,
        .bytes_off = bytes_off,
        .total_bytes = total_bytes,
    }, cur);

    dst.* = .{
        .id = cur.id,
        .type_id = cur.type_id,
        .kind = cur.kind,
        .generation = if (promote) .old else .young,
        .age = next_age,
        .color = if (major_active) .black else .white,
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
        .block_bytes = if (use_nursery) 0 else total_bytes,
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

inline fn getEdgesFast(obj: *GcObject) struct { edges: []?*GcObject, is_old: bool } {
    @setRuntimeSafety(false);
    const w0 = obj.id;
    const tag = w0 & gc_mod.COMPACT8_TAG_MASK;
    if (tag == gc_mod.COMPACT8_TAG_MASK) {
        const c8 = obj.asCompact8();
        return .{ .edges = c8.getEdgesMut(), .is_old = (c8.flags & 0x01) != 0 };
    }
    if (tag == COMPACT_OBJ_BIT) {
        const c = obj.asCompact();
        return .{ .edges = c.getEdgesMut(), .is_old = (c.flags & 0x01) != 0 };
    }
    return .{ .edges = obj.edges, .is_old = obj.generation == .old };
}

/// Minor GC: evacuates all reachable young objects to fresh To-Space nursery chunks (or promotes
/// mature objects to single-block non-moving old gen), updates all roots/shadow frames/handles/
/// remembered-set edges, recycles From-Space nursery chunks in O(1), and rebuilds the remembered
/// set in a single pass.
pub fn collectMinor(self: *GenGc) GcError!void {
    self.flushAotNurseryAccounting();
    defer self.syncAndRefreshAotNurseryLimit();
    const t0 = if (self.trace_recorder) |tr| tr.beginScope("gc", "gc_minor") else 0;
    const reloc_before = self.stats.objects_relocated;
    defer if (self.trace_recorder) |tr| tr.endScope(t0, "gc", "gc_minor", @intCast(self.stats.objects_relocated - reloc_before));

    // Read-only pre-pass: validate ALL shadow frames & LinearShadowStack descriptors/alignment/cycles
    // BEFORE evacuating any young object so `error.InvalidStackMap` NEVER corrupts the heap!
    try stackmap_roots.validateAotShadowFrames(self);

    if (self.young.items.len == 0) {
        self.stats.minor_collections += 1;
        return;
    }

    const max_nursery_obj = self.nursery.maxObjBytes(self.max_heap_bytes);
    const major_active = self.major_marking_active;
    const promoted_before = self.stats.objects_promoted;
    const rem_len = self.remembered.items.len;

    self.scan_queue.clearRetainingCapacity();
    self.young_scratch.clearRetainingCapacity();
    self.young_heap_backed_scratch.clearRetainingCapacity();
    self.remembered_scratch.clearRetainingCapacity();
    if (rem_len > 0) {
        self.remembered_scratch.ensureTotalCapacity(self.allocator, rem_len) catch return error.OutOfMemory;
    }

    // Flip From-Space nursery chunks out of active_chunks so To-Space allocations are guaranteed
    // to land at strictly distinct memory addresses (`dst != cur`).
    var from_chunks = self.nursery.takeActiveChunks();
    var committed = false;
    errdefer if (!committed) {
        for (self.young.items) |y| {
            if (y.isCompact8()) {
                y.asCompact8().setForwarded(false);
            } else if (y.isCompact16()) {
                y.asCompact().is_forwarded = 0;
            } else {
                y.forward_ptr = null;
            }
        }
        self.nursery.reattachAfterOom(self.allocator, &from_chunks);
        self.has_uncommitted_minor = true;
    };

    // 1. Evacuate roots from linked interpreter / bridge frames
    var f = self.root_frame_top;
    while (f) |frame| {
        for (frame.slots) |*slot| {
            if (slot.isTraceable()) {
                try evacuateYoungPtrCtx(self, &slot.ptr, max_nursery_obj, major_active);
            }
        }
        f = frame.prev;
    }

    // 1b. Evacuate roots across ALL chained native AOT shadow frames (rewriting in place)
    try stackmap_roots.visitAotShadowFrames(self, evacuateYoungPtrVis, true);

    // 2. Evacuate external handle table & VM global/stack/exception/borrow roots
    for (self.handle_hooks.items) |hook| {
        try hook.visit_fn(hook.ctx, &evacuateYoungPtrVis, self);
    }

    // 3. Evacuate remembered set (old -> young edges) in a single pass:
    //    partition into `kept` [0..kept) and `cleared` [cleared_end..rem_len) inside `remembered_scratch`
    //    without mutating `self.remembered` or `in_remembered_set` before commit.
    var kept: usize = 0;
    var cleared_end: usize = rem_len;
    if (rem_len > 0) {
        const rem_buf = self.remembered_scratch.items.ptr;
        for (self.remembered.items) |old_parent| {
            const info = getEdgesFast(old_parent);
            var has_young = false;
            for (info.edges) |*edge| {
                const c0 = edge.* orelse continue;
                if (isYoungObj(c0)) {
                    try evacuateYoungPtrCtx(self, edge, max_nursery_obj, major_active);
                    if (edge.*) |c1| {
                        if (isYoungObj(c1)) has_young = true;
                    }
                }
            }
            if (has_young) {
                rem_buf[kept] = old_parent;
                kept += 1;
            } else {
                cleared_end -= 1;
                rem_buf[cleared_end] = old_parent;
            }
        }
    }

    // 3b. Evacuate young references held inside live Lexical Region Arena objects
    try self.region.visitRoots(self, &evacuateYoungPtrVis);

    // 4. Cheney-style transitive scan of newly evacuated objects
    var cursor: usize = 0;
    while (cursor < self.scan_queue.items.len) : (cursor += 1) {
        const obj = self.scan_queue.items[cursor];
        const info = getEdgesFast(obj);
        if (info.edges.len == 0) continue;
        if (info.is_old) {
            var has_young = false;
            for (info.edges) |*edge| {
                if (edge.* != null) {
                    try evacuateYoungPtrCtx(self, edge, max_nursery_obj, major_active);
                    if (major_active) try major_mark.shadeOldGray(self, edge);
                    if (edge.*) |c1| {
                        if (isYoungObj(c1)) has_young = true;
                    }
                }
            }
            if (has_young) obj.setInRememberedSet(true);
        } else {
            for (info.edges) |*edge| {
                if (edge.* != null) {
                    try evacuateYoungPtrCtx(self, edge, max_nursery_obj, major_active);
                }
            }
        }
    }

    // 5. Pre-reserve survivor lists so the commit section below is 100% infallible.
    const promoted_count: usize = @intCast(self.stats.objects_promoted - promoted_before);
    const young_survivor_count = self.scan_queue.items.len - promoted_count;
    self.old.ensureUnusedCapacity(self.allocator, promoted_count) catch return error.OutOfMemory;
    self.young_scratch.ensureUnusedCapacity(self.allocator, young_survivor_count) catch return error.OutOfMemory;
    if (rem_len > 0 or promoted_count > 0) {
        self.remembered_scratch.items.len = rem_len;
        self.remembered_scratch.ensureTotalCapacity(self.allocator, rem_len + promoted_count) catch return error.OutOfMemory;
    }

    // Commit point: no error paths remain!
    committed = true;

    if (cleared_end < rem_len) {
        for (self.remembered_scratch.items[cleared_end..rem_len]) |old_obj| {
            old_obj.setInRememberedSet(false);
        }
    }
    self.remembered_scratch.items.len = kept;

    var survived_bytes: usize = 0;
    var next_young_bytes: usize = 0;
    for (self.scan_queue.items) |survivor| {
        const ab = survivor.getApproxBytes();
        survived_bytes += ab;
        if (!isYoungObj(survivor)) {
            self.old.appendAssumeCapacity(survivor);
            if (survivor.isInRememberedSet()) {
                self.remembered_scratch.appendAssumeCapacity(survivor);
            }
        } else {
            next_young_bytes += ab;
            self.young_scratch.appendAssumeCapacity(survivor);
        }
    }

    const young_count_before = self.young.items.len;
    const survived_count = self.scan_queue.items.len;
    const swept_count: u64 = @intCast(young_count_before -| survived_count);
    const swept_bytes: usize = self.young_bytes -| survived_bytes;

    // Remove stale ext_c8_ids entries belonging to collected From-Space young objects.
    if (self.ext_c8_ids.count() > 0) {
        for (self.young.items) |y| {
            if (y.isCompact8() and y.asCompact8Const().getInlineId29() == CompactObj8.EXT_ID29_SENTINEL) {
                _ = self.ext_c8_ids.remove(@intFromPtr(y));
            }
        }
    }

    // Free ONLY heap-backed young objects (large single_block or resized nursery detached slices).
    for (self.young_heap_backed.items) |hb| {
        freeObjectRaw(self.allocator, hb);
    }
    std.mem.swap(std.ArrayList(*GcObject), &self.young_heap_backed, &self.young_heap_backed_scratch);
    self.young_heap_backed_scratch.clearRetainingCapacity();

    // O(1) recycle of all From-Space nursery chunks!
    self.nursery.recycleChunks(self.allocator, &from_chunks);

    std.mem.swap(std.ArrayList(*GcObject), &self.young, &self.young_scratch);
    self.young_scratch.clearRetainingCapacity();

    std.mem.swap(std.ArrayList(*GcObject), &self.remembered, &self.remembered_scratch);
    self.remembered_scratch.clearRetainingCapacity();
    self.scan_queue.clearRetainingCapacity();

    self.young_bytes = next_young_bytes;
    if (!self.gc_stress_mode) {
        // Keep the nursery L2-hot (2 MiB / 16k objs) when death rate is high and old live set is small.
        // Grow up to 8 MiB on high survival (>= 25%, holding >= 5%) or large old live set (>= 2 MiB).
        const old_live = self.stats.live_bytes -| self.young_bytes;
        const high_survival = young_count_before >= 1024 and (survived_count *| 4) >= young_count_before;
        const hold_grown = self.young_gc_threshold > gc_mod.DEFAULT_YOUNG_GC_THRESHOLD_BYTES and
            young_count_before >= 1024 and (survived_count *| 20) >= young_count_before;
        const half_max = @max(gc_mod.DEFAULT_YOUNG_GC_THRESHOLD_BYTES, self.max_heap_bytes / 2);
        const old_scaled = if (old_live >= 2 * 1024 * 1024 and self.max_heap_bytes >= 16 * 1024 * 1024)
            @min(gc_mod.MAX_ADAPTIVE_YOUNG_GC_THRESHOLD_BYTES, @max(4 * 1024 * 1024, old_live / 2))
        else
            gc_mod.DEFAULT_YOUNG_GC_THRESHOLD_BYTES;
        const surv_scaled = if ((high_survival or hold_grown) and self.max_heap_bytes >= 16 * 1024 * 1024)
            gc_mod.MAX_ADAPTIVE_YOUNG_GC_THRESHOLD_BYTES
        else
            gc_mod.DEFAULT_YOUNG_GC_THRESHOLD_BYTES;
        const base_thr = @max(old_scaled, surv_scaled);
        self.young_gc_threshold = @min(half_max, @max(base_thr, next_young_bytes *| 2 + (next_young_bytes >> 1)));
        const base_obj_thr = if (base_thr > gc_mod.DEFAULT_YOUNG_GC_THRESHOLD_BYTES)
            @max(gc_mod.DEFAULT_YOUNG_GC_OBJECT_THRESHOLD, base_thr / 32)
        else
            gc_mod.DEFAULT_YOUNG_GC_OBJECT_THRESHOLD;
        self.young_gc_object_threshold = @max(base_obj_thr, self.young.items.len *| 2 + (self.young.items.len >> 1));
        self.nursery.max_chunk_bytes = @min(NURSERY_MAX_CHUNK_BYTES, @max(2 * 1024 * 1024, std.mem.alignForward(usize, self.young_gc_threshold, CHUNK_PAGE_BYTES)));
    }
    self.stats.live_bytes -|= swept_bytes;
    self.stats.objects_swept += swept_count;
    self.stats.young_count = self.young.items.len;
    self.stats.old_count = self.old.items.len;
    self.stats.minor_collections += 1;
}

pub const REGION_MIN_CHUNK_BYTES: usize = 4 * 1024;
pub const REGION_INIT_CHUNK_BYTES: usize = 64 * 1024;
pub const REGION_MAX_CHUNK_BYTES: usize = 2 * 1024 * 1024;
pub const REGION_MAX_SPARE_CHUNKS: usize = 4;

pub const RegionChunk = struct {
    buf: []align(16) u8,
    used_bytes: usize = 0,
    has_edges: bool = true,
    has_detached: bool = false,
    detached_limit: usize = ~@as(usize, 0),
};

pub const RegionMark = struct {
    cur_ptr: ?[*]align(8) u8 = null,
    mark_ptr: ?[*]align(8) u8 = null,
};

/// Lexical bump-pointer Region Arena for non-escaping call-frame / loop-iteration allocations.
/// Region-allocated objects carry `(generation = .old, color = .black, in_remembered_set = true,
/// alloc_mode = .single_block)` so Moving-GC never relocates them, incremental major-mark never
/// pushes/sweeps them, write barriers skip remembered-set insertion, and `visitRoots` walks live
/// chunks sequentially to update any edges referencing GC-managed young/old objects.
pub const RegionArena = struct {
    active_chunks: std.ArrayList(RegionChunk) = .empty,
    spare_chunks: std.ArrayList(RegionChunk) = .empty,
    cur_ptr: ?[*]align(8) u8 = null,
    end_ptr: ?[*]u8 = null,
    mark_ptr: ?[*]align(8) u8 = null,
    prev_chunks_used: usize = 0,
    synced_bytes: usize = 0,
    next_chunk_size: usize = REGION_INIT_CHUNK_BYTES,

    pub fn deinit(self: *RegionArena, allocator: std.mem.Allocator) void {
        const count = self.active_chunks.items.len;
        for (self.active_chunks.items, 0..) |ch, ci| {
            if (ch.has_detached) {
                const base_addr = @intFromPtr(ch.buf.ptr);
                const end_off: usize = if (ci + 1 < count)
                    ch.used_bytes
                else blk: {
                    const cur_addr = if (self.cur_ptr) |p| @intFromPtr(p) else base_addr;
                    break :blk if (cur_addr >= base_addr) cur_addr - base_addr else 0;
                };
                _ = freeDetachedInRange(allocator, null, ch.buf, 0, end_off);
            }
            allocator.free(ch.buf);
        }
        for (self.spare_chunks.items) |ch| allocator.free(ch.buf);
        self.active_chunks.deinit(allocator);
        self.spare_chunks.deinit(allocator);
        self.cur_ptr = null;
        self.end_ptr = null;
        self.mark_ptr = null;
        self.prev_chunks_used = 0;
        self.synced_bytes = 0;
    }

    pub fn contains(self: *const RegionArena, obj: *const GcObject) bool {
        const addr = @intFromPtr(obj);
        for (self.active_chunks.items) |ch| {
            const base = @intFromPtr(ch.buf.ptr);
            if (addr >= base and addr < base + ch.buf.len) return true;
        }
        return false;
    }

    pub fn markDetachedIfContains(self: *RegionArena, obj: *const GcObject) void {
        const addr = @intFromPtr(obj);
        const count = self.active_chunks.items.len;
        for (self.active_chunks.items, 0..) |*ch, ci| {
            const base = @intFromPtr(ch.buf.ptr);
            if (addr >= base and addr < base + ch.buf.len) {
                const usable_end = if (ch.buf.len > 8) base + ch.buf.len - 8 else base;
                ch.has_detached = true;
                // Strictly step `detached_limit` down by 8B and encode the sentinel at `cand - 1`
                // (`% 8 == 7`, preventing inline bumps from consuming the reserved slot) or
                // `cur_addr + 1` (`% 8 == 1`) so nested scopes and mid-scope GCs always observe
                // `nowEnd != savedEnd` and take `rewindSlowFn` -> `freeDetachedInRange`.
                if (ci + 1 == count) {
                    if (self.cur_ptr) |cur| {
                        const cur_addr = @intFromPtr(cur);
                        const cur_raw = if (self.end_ptr) |ep|
                            @min(
                                if ((@intFromPtr(ep) & 7) == 7) (@intFromPtr(ep) + 1) else (@intFromPtr(ep) & ~@as(usize, 7)),
                                usable_end,
                            )
                        else
                            usable_end;
                        ch.detached_limit = @min(ch.detached_limit, cur_raw) -| 8;
                        const cand = ch.detached_limit & ~@as(usize, 7);
                        self.end_ptr = @ptrFromInt(if (cand >= cur_addr + 8) (cand - 1) else (cur_addr + 1));
                    }
                } else {
                    ch.detached_limit = @min(ch.detached_limit, usable_end) -| 8;
                }
                return;
            }
        }
    }

    fn freeDetachedInRange(
        allocator: std.mem.Allocator,
        live_bytes: ?*usize,
        buf: []align(16) u8,
        start_off: usize,
        end_off: usize,
    ) bool {
        var any_kept_detached = false;
        var off: usize = 0;
        while (off < end_off) {
            const obj: *GcObject = @ptrCast(@alignCast(buf.ptr + off));
            const step: usize = if (obj.isCompact8())
                obj.asCompact8Const().totalBlockBytes()
            else if (obj.isCompact16())
                obj.asCompactConst().totalBlockBytes()
            else
                obj.block_bytes;
            if (step == 0 or off + step > end_off) break;
            if (!obj.isCompact() and obj.detached_mask != 0) {
                if (off >= start_off) {
                    freeDetachedSlices(allocator, obj);
                    if (live_bytes) |lb| {
                        if (obj.approx_bytes > obj.block_bytes) {
                            lb.* -|= (obj.approx_bytes - obj.block_bytes);
                        }
                    }
                    obj.approx_bytes = obj.block_bytes;
                } else {
                    any_kept_detached = true;
                }
            }
            off += step;
        }
        return any_kept_detached;
    }

    pub inline fn currentLiveBytes(self: *const RegionArena) usize {
        if (self.active_chunks.items.len == 0) return 0;
        const last = self.active_chunks.items[self.active_chunks.items.len - 1];
        const cur_addr = if (self.cur_ptr) |p| @intFromPtr(p) else @intFromPtr(last.buf.ptr);
        const base_addr = @intFromPtr(last.buf.ptr);
        const tail = if (cur_addr >= base_addr) cur_addr - base_addr else 0;
        return self.prev_chunks_used +| tail;
    }

    pub inline fn flushAccounting(self: *RegionArena, gc: *GenGc) void {
        const cur_total = self.currentLiveBytes();
        if (cur_total >= self.synced_bytes) {
            gc.stats.live_bytes +|= cur_total - self.synced_bytes;
        } else {
            gc.stats.live_bytes -|= self.synced_bytes - cur_total;
        }
        self.synced_bytes = cur_total;
    }

    pub inline fn refreshLimit(self: *RegionArena, gc: *const GenGc) void {
        if (self.active_chunks.items.len == 0) {
            self.end_ptr = null;
            return;
        }
        const cur = self.cur_ptr orelse {
            self.end_ptr = null;
            return;
        };
        const last = self.active_chunks.items[self.active_chunks.items.len - 1];
        const cur_addr = @intFromPtr(cur);
        const raw_aligned: usize = if (gc.gc_stress_mode or gc.stats.live_bytes >= gc.max_heap_bytes or last.buf.len <= 8)
            cur_addr
        else blk: {
            const chunk_end = @intFromPtr(last.buf.ptr) + last.buf.len - 8;
            const rem_heap = gc.max_heap_bytes - gc.stats.live_bytes;
            const budget_end = cur_addr +| rem_heap;
            break :blk @min(chunk_end, budget_end) & ~@as(usize, 7);
        };
        if (!last.has_detached) {
            self.end_ptr = @ptrFromInt(raw_aligned);
            return;
        }
        const cand = @min(raw_aligned, last.detached_limit) & ~@as(usize, 7);
        self.end_ptr = @ptrFromInt(if (cand >= cur_addr + 8) (cand - 1) else (cur_addr + 1));
    }

    pub inline fn enter(self: *RegionArena) RegionMark {
        const prev_cur = self.cur_ptr;
        const prev_mark = self.mark_ptr;
        self.mark_ptr = prev_cur;
        return .{ .cur_ptr = prev_cur, .mark_ptr = prev_mark };
    }

    fn recycleChunk(self: *RegionArena, allocator: std.mem.Allocator, ch: RegionChunk) void {
        if (self.spare_chunks.items.len < REGION_MAX_SPARE_CHUNKS) {
            self.spare_chunks.append(allocator, ch) catch {
                allocator.free(ch.buf);
            };
            return;
        }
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

    fn pruneExtIdsInRange(gc: *GenGc, base: usize, end: usize) void {
        if (gc.ext_c8_ids.count() == 0 or end <= base) return;
        var to_remove: std.ArrayList(usize) = .empty;
        defer to_remove.deinit(gc.allocator);
        var it = gc.ext_c8_ids.keyIterator();
        while (it.next()) |kp| {
            if (kp.* >= base and kp.* < end) {
                to_remove.append(gc.allocator, kp.*) catch break;
            }
        }
        for (to_remove.items) |k| _ = gc.ext_c8_ids.remove(k);
    }

    pub fn allocSlow(self: *RegionArena, gc: *GenGc, aligned_size: usize) GcError![*]align(8) u8 {
        if (gc.gc_stress_mode) {
            try collectMinor(gc);
        }
        try ensureBudget(gc, aligned_size);

        // After GC freed memory, re-check if current chunk now has both space and budget.
        // Reserve the trailing 8 bytes so `cur_ptr` and `end_ptr` stay inside `[base, base + len)`.
        if (self.active_chunks.items.len > 0) {
            const last = self.active_chunks.items[self.active_chunks.items.len - 1];
            const cur = self.cur_ptr.?;
            const cur_addr = @intFromPtr(cur);
            const usable_end = if (last.buf.len > 8) @intFromPtr(last.buf.ptr) + last.buf.len - 8 else @intFromPtr(last.buf.ptr);
            const eff_end = @min(usable_end, last.detached_limit);
            if (cur_addr + aligned_size <= eff_end and gc.stats.live_bytes + aligned_size <= gc.max_heap_bytes) {
                self.cur_ptr = @ptrFromInt(cur_addr + aligned_size);
                self.flushAccounting(gc);
                self.refreshLimit(gc);
                return cur;
            }
        }

        // Reserve active_chunks slot before updating prev_chunks_used so OOM stays lossless.
        self.active_chunks.ensureUnusedCapacity(gc.allocator, 1) catch return error.OutOfMemory;

        const min_chunk_need = aligned_size + 8;
        var chosen: ?RegionChunk = null;
        var idx = self.spare_chunks.items.len;
        while (idx > 0) {
            idx -= 1;
            if (self.spare_chunks.items[idx].buf.len >= min_chunk_need) {
                chosen = self.spare_chunks.swapRemove(idx);
                break;
            }
        }
        const ch = chosen orelse blk: {
            const heap_cap = @min(REGION_MAX_CHUNK_BYTES, @max(REGION_MIN_CHUNK_BYTES, gc.max_heap_bytes));
            const target_sz = @max(min_chunk_need, @min(self.next_chunk_size, heap_cap));
            const chunk_sz = std.mem.alignForward(usize, target_sz, 16);
            const buf = gc.allocator.alignedAlloc(u8, .@"16", chunk_sz) catch return error.OutOfMemory;
            if (self.next_chunk_size < REGION_MAX_CHUNK_BYTES) {
                self.next_chunk_size = @min(REGION_MAX_CHUNK_BYTES, self.next_chunk_size *| 4);
            }
            break :blk RegionChunk{ .buf = buf, .used_bytes = 0, .has_edges = true };
        };

        if (self.active_chunks.items.len > 0) {
            const prev_last = &self.active_chunks.items[self.active_chunks.items.len - 1];
            const prev_cur_addr = @intFromPtr(self.cur_ptr.?);
            const prev_base = @intFromPtr(prev_last.buf.ptr);
            prev_last.used_bytes = prev_cur_addr - prev_base;
            self.prev_chunks_used +|= prev_last.used_bytes;
        }
        self.active_chunks.appendAssumeCapacity(.{ .buf = ch.buf, .used_bytes = 0, .has_edges = true });
        self.cur_ptr = @alignCast(ch.buf.ptr + aligned_size);
        self.flushAccounting(gc);
        self.refreshLimit(gc);
        return @alignCast(ch.buf.ptr);
    }

    pub fn rewind(self: *RegionArena, gc: *GenGc, saved_cur: ?[*]align(8) u8, saved_mark: ?[*]align(8) u8) GcError!void {
        gc.flushAotNurseryAccounting();
        if (saved_cur == null) {
            // Keep chunk 0 mounted when not in stress mode so repeated top-level loop iterations
            // reuse the same bump pointer with zero C-ABI slow-path reallocations.
            const orig_len = self.active_chunks.items.len;
            const keep_one = orig_len >= 1 and !gc.gc_stress_mode and gc.max_heap_bytes > 0;
            const keep_count: usize = if (keep_one) 1 else 0;
            while (self.active_chunks.items.len > keep_count) {
                const popped_idx = self.active_chunks.items.len - 1;
                var popped = self.active_chunks.pop().?;
                const base = @intFromPtr(popped.buf.ptr);
                if (popped.has_detached) {
                    const end_off: usize = if (popped_idx + 1 == orig_len) blk: {
                        const cur_addr = if (self.cur_ptr) |p| @intFromPtr(p) else base;
                        break :blk if (cur_addr >= base) cur_addr - base else 0;
                    } else popped.used_bytes;
                    _ = freeDetachedInRange(gc.allocator, &gc.stats.live_bytes, popped.buf, 0, end_off);
                    popped.has_detached = false;
                    popped.detached_limit = ~@as(usize, 0);
                }
                pruneExtIdsInRange(gc, base, base + popped.buf.len);
                self.recycleChunk(gc.allocator, popped);
            }
            if (keep_one) {
                const ch0 = &self.active_chunks.items[0];
                const base0 = @intFromPtr(ch0.buf.ptr);
                if (ch0.has_detached) {
                    const end_off0: usize = if (orig_len == 1) blk: {
                        const cur_addr = if (self.cur_ptr) |p| @intFromPtr(p) else base0;
                        break :blk if (cur_addr >= base0) cur_addr - base0 else 0;
                    } else ch0.used_bytes;
                    _ = freeDetachedInRange(gc.allocator, &gc.stats.live_bytes, ch0.buf, 0, end_off0);
                    ch0.has_detached = false;
                    ch0.detached_limit = ~@as(usize, 0);
                }
                pruneExtIdsInRange(gc, base0, base0 + ch0.buf.len);
                ch0.used_bytes = 0;
                self.cur_ptr = @alignCast(ch0.buf.ptr);
            } else {
                self.cur_ptr = null;
                self.end_ptr = null;
            }
            self.mark_ptr = saved_mark;
            self.prev_chunks_used = 0;
            self.flushAccounting(gc);
            gc.refreshAotNurseryLimit();
            return;
        }

        const orig_len = self.active_chunks.items.len;
        const target_addr = @intFromPtr(saved_cur.?);
        var found_idx: ?usize = null;
        var i = orig_len;
        while (i > 0) {
            i -= 1;
            const ch = self.active_chunks.items[i];
            const base = @intFromPtr(ch.buf.ptr);
            const end = base + ch.buf.len;
            if (target_addr >= base and target_addr < end) {
                found_idx = i;
                break;
            }
        }
        const keep_idx = found_idx orelse return error.InvalidObject;

        while (self.active_chunks.items.len > keep_idx + 1) {
            const popped_idx = self.active_chunks.items.len - 1;
            var popped = self.active_chunks.pop().?;
            const base = @intFromPtr(popped.buf.ptr);
            if (popped.has_detached) {
                const end_off: usize = if (popped_idx + 1 == orig_len) blk: {
                    const cur_addr = if (self.cur_ptr) |p| @intFromPtr(p) else base;
                    break :blk if (cur_addr >= base) cur_addr - base else 0;
                } else popped.used_bytes;
                _ = freeDetachedInRange(gc.allocator, &gc.stats.live_bytes, popped.buf, 0, end_off);
                popped.has_detached = false;
                popped.detached_limit = ~@as(usize, 0);
            }
            pruneExtIdsInRange(gc, base, base + popped.buf.len);
            self.recycleChunk(gc.allocator, popped);
        }
        const kept = &self.active_chunks.items[keep_idx];
        const kept_base = @intFromPtr(kept.buf.ptr);
        const kept_end = kept_base + kept.buf.len;
        if (kept.has_detached) {
            const end_off: usize = if (keep_idx + 1 == orig_len) blk: {
                const cur_addr = if (self.cur_ptr) |p| @intFromPtr(p) else kept_base;
                break :blk if (cur_addr >= kept_base) cur_addr - kept_base else 0;
            } else kept.used_bytes;
            kept.has_detached = freeDetachedInRange(gc.allocator, &gc.stats.live_bytes, kept.buf, target_addr - kept_base, end_off);
            if (!kept.has_detached) kept.detached_limit = ~@as(usize, 0);
        }
        pruneExtIdsInRange(gc, target_addr, kept_end);
        kept.used_bytes = 0;

        var prev_sum: usize = 0;
        for (self.active_chunks.items[0..keep_idx]) |ch| prev_sum +|= ch.used_bytes;
        self.prev_chunks_used = prev_sum;
        self.cur_ptr = saved_cur;
        self.mark_ptr = saved_mark;
        self.flushAccounting(gc);
        gc.refreshAotNurseryLimit();
    }

    pub fn visitRoots(
        self: *const RegionArena,
        gc: *GenGc,
        updater: *const fn (*GenGc, *?*GcObject) GcError!void,
    ) GcError!void {
        const count = self.active_chunks.items.len;
        for (self.active_chunks.items, 0..) |ch, ci| {
            if (!ch.has_edges) continue;
            const base_addr = @intFromPtr(ch.buf.ptr);
            const end_off: usize = if (ci + 1 < count)
                ch.used_bytes
            else blk: {
                const cur_addr = if (self.cur_ptr) |p| @intFromPtr(p) else base_addr;
                break :blk if (cur_addr >= base_addr) cur_addr - base_addr else 0;
            };
            var off: usize = 0;
            while (off < end_off) {
                const obj: *GcObject = @ptrCast(@alignCast(ch.buf.ptr + off));
                const step: usize = if (obj.isCompact8())
                    obj.asCompact8Const().totalBlockBytes()
                else if (obj.isCompact16())
                    obj.asCompactConst().totalBlockBytes()
                else
                    obj.block_bytes;
                if (step == 0 or off + step > end_off) break;
                for (obj.getEdges()) |*edge| {
                    try updater(gc, edge);
                }
                off += step;
            }
        }
    }
};

pub fn allocRegionCompact8(
    self: *GenGc,
    type_id: u16,
    is_value_box: bool,
    scalar_count: u8,
    edge_count: u8,
) GcError!*GcObject {
    std.debug.assert(scalar_count <= 15 and edge_count <= 15);
    const words = @max(@as(usize, 1), @as(usize, scalar_count) + @as(usize, edge_count));
    const total_bytes: usize = 8 + words * 8;
    const base: [*]align(8) u8 = blk: {
        if (!self.gc_stress_mode) {
            if (self.region.cur_ptr) |cur| {
                if (self.region.end_ptr) |end| {
                    const cur_addr = @intFromPtr(cur);
                    if (cur_addr + total_bytes <= @intFromPtr(end)) {
                        self.region.cur_ptr = @ptrFromInt(cur_addr + total_bytes);
                        self.region.flushAccounting(self);
                        self.region.refreshLimit(self);
                        break :blk cur;
                    }
                }
            }
        }
        break :blk try self.region.allocSlow(self, total_bytes);
    };
    zeroAlignedBytes8(@alignCast(base + 8), total_bytes - 8);
    const c8: *CompactObj8 = @ptrCast(base);
    c8.* = .{
        .type_id = type_id,
        .flags = CompactObj16.packFlags(.old, .black, true, .single_block, is_value_box, 0),
        .shape = CompactObj8.packShape(scalar_count, edge_count),
        .hi32 = CompactObj8.HI32_TAG_BITS,
    };
    return @ptrCast(c8);
}

pub fn allocRegionCompact(
    self: *GenGc,
    type_id: u32,
    is_value_box: bool,
    scalar_count: u8,
    edge_count: u8,
) GcError!*GcObject {
    const words = @max(@as(usize, 1), @as(usize, scalar_count) + @as(usize, edge_count));
    const total_bytes: usize = 16 + words * 8;
    const base: [*]align(8) u8 = blk: {
        if (!self.gc_stress_mode) {
            if (self.region.cur_ptr) |cur| {
                if (self.region.end_ptr) |end| {
                    const cur_addr = @intFromPtr(cur);
                    if (cur_addr + total_bytes <= @intFromPtr(end)) {
                        self.region.cur_ptr = @ptrFromInt(cur_addr + total_bytes);
                        self.region.flushAccounting(self);
                        self.region.refreshLimit(self);
                        break :blk cur;
                    }
                }
            }
        }
        break :blk try self.region.allocSlow(self, total_bytes);
    };
    zeroAlignedBytes8(@alignCast(base + 16), total_bytes - 16);
    const c: *CompactObj16 = @ptrCast(base);
    c.* = .{
        .id_and_flag = self.next_id | COMPACT_OBJ_BIT,
        .type_id = type_id,
        .num_scalars = scalar_count,
        .num_edges = edge_count,
        .flags = CompactObj16.packFlags(.old, .black, true, .single_block, is_value_box, 0),
        .is_forwarded = 0,
    };
    self.next_id += 1;
    return @ptrCast(c);
}

pub fn allocRegionFull(
    self: *GenGc,
    type_id: u64,
    kind: ObjectKind,
    scalar_count: usize,
    edge_count: usize,
    byte_len: usize,
) GcError!*GcObject {
    const layout = try computeBlockLayout(scalar_count, edge_count, byte_len);
    const total_bytes = GenGc.objectBytesFull(scalar_count, edge_count, byte_len);
    const base: [*]align(8) u8 = blk: {
        if (!self.gc_stress_mode) {
            if (self.region.cur_ptr) |cur| {
                if (self.region.end_ptr) |end| {
                    const cur_addr = @intFromPtr(cur);
                    if (cur_addr + layout.total_bytes <= @intFromPtr(end)) {
                        self.region.cur_ptr = @ptrFromInt(cur_addr + layout.total_bytes);
                        self.region.flushAccounting(self);
                        self.region.refreshLimit(self);
                        break :blk cur;
                    }
                }
            }
        }
        break :blk try self.region.allocSlow(self, layout.total_bytes);
    };
    const obj: *GcObject = @ptrCast(base);
    const slices = slicePayloadZeroed(base, layout, scalar_count, edge_count, byte_len);
    obj.* = .{
        .id = self.next_id,
        .type_id = type_id,
        .kind = kind,
        .generation = .old,
        .age = 0,
        .color = .black,
        .in_remembered_set = true,
        .alloc_mode = .single_block,
        .detached_mask = 0,
        .in_heap_backed_list = false,
        .scalars = slices.scalars,
        .edges = slices.edges,
        .bytes = slices.bytes,
        .approx_bytes = total_bytes,
        .block_bytes = layout.total_bytes,
        .forward_ptr = null,
    };
    self.next_id += 1;
    return obj;
}

/// Allocates a packed scalar (`1..11`, 64B inline buffer = 176B) or packed-ref (`12`, 10 inline
/// edges = 192B) array backing inside the lexical Region Arena (`.old, .black, in_remembered_set,
/// .single_block`). Growing past inline capacity detaches cleanly via `resizePayload` and is
/// reclaimed on `rewind` / `deinit`.
pub fn allocRegionPackedArray(self: *GenGc, elem_kind: u32) GcError!*GcObject {
    const is_ref = (elem_kind == 12);
    const obj = try allocRegionFull(self, 0, .array_backing, 0, if (is_ref) 10 else 0, if (is_ref) 0 else 64);
    obj.aux_u32 = 0;
    obj.aux_u32_2 = 0;
    obj.aux_u64 = elem_kind;
    return obj;
}

/// Allocates a generic boxed-value array backing (`cap = 10`, `sc = 20, ec = 10`, 352B) inside
/// the lexical Region Arena (`.old, .black, in_remembered_set, .single_block`).
pub fn allocRegionArray(self: *GenGc, initial_len: u32) GcError!*GcObject {
    const min_cap: usize = if (initial_len == 0) 10 else 4;
    const cap: usize = @max(@as(usize, initial_len), min_cap);
    const obj = try allocRegionFull(self, 0, .array_backing, cap * 2, cap, 0);
    obj.aux_u32 = initial_len;
    obj.aux_u32_2 = 0;
    obj.aux_u64 = 0;
    return obj;
}

/// Perceus immediate dead-slot reuse for uniquely-owned `CompactObj8` (16B/24B/...) slots.
/// Reuses the dead slot in place when size matches, `id29 == 0`, not forwarded, not under active
/// major marking or GC stress mode, and slot is either `.young` or a Region Arena slot
/// (`.old, .black, in_remembered_set, .single_block`). Always clears edge slots to avoid stale
/// GC references; clears scalar slots only when `zero_scalars` is true.
pub fn reuseCompact8InPlace(
    self: *GenGc,
    dead_obj: ?*GcObject,
    type_id: u16,
    is_value_box: bool,
    scalar_count: u8,
    edge_count: u8,
    zero_scalars: bool,
) GcError!*GcObject {
    if (dead_obj) |d| {
        if (!self.gc_stress_mode and !self.major_marking_active and
            scalar_count <= 15 and edge_count <= 15 and d.isCompact8())
        {
            const c8 = d.asCompact8();
            const words = @max(@as(usize, 1), @as(usize, scalar_count) + @as(usize, edge_count));
            const new_bytes: usize = 8 + words * 8;
            if (c8.totalBlockBytes() == new_bytes and c8.getInlineId29() == 0 and !c8.isForwarded()) {
                const is_young = c8.getGeneration() == .young;
                const is_region = c8.getGeneration() == .old and c8.isInRememberedSet() and
                    c8.getColor() == .black and c8.getAllocMode() == .single_block;
                if (is_young or is_region) {
                    const base: [*]align(8) u8 = @ptrCast(@alignCast(c8));
                    if (zero_scalars) {
                        zeroAlignedBytes8(@alignCast(base + 8), new_bytes - 8);
                    } else if (edge_count > 0) {
                        const edge_off: usize = 8 + @as(usize, scalar_count) * 8;
                        zeroAlignedBytes8(@alignCast(base + edge_off), @as(usize, edge_count) * 8);
                    }
                    c8.* = .{
                        .type_id = type_id,
                        .flags = if (is_young)
                            CompactObj16.packFlags(.young, .white, false, c8.getAllocMode(), is_value_box, c8.getAge())
                        else
                            CompactObj16.packFlags(.old, .black, true, .single_block, is_value_box, 0),
                        .shape = CompactObj8.packShape(scalar_count, edge_count),
                        .hi32 = CompactObj8.HI32_TAG_BITS,
                    };
                    return d;
                }
            }
        }
    }
    return allocCompact8(self, type_id, is_value_box, scalar_count, edge_count);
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


test "CompactObj16 16-byte header nursery bump allocation, relocation, promotion, write barrier, and major sweep" {
    var gc = GenGc.init(std.testing.allocator, 2 * 1024 * 1024);
    defer gc.deinit();

    const n1 = try gc.allocCompact(42, false, 1, 2);
    const n2 = try gc.allocCompact(42, false, 1, 2);
    try std.testing.expect(n1.isCompact());
    try std.testing.expect(n2.isCompact());
    try std.testing.expectEqual(@as(usize, 40), @intFromPtr(n2) - @intFromPtr(n1));
    try std.testing.expectEqual(@as(u64, 42), n1.getTypeId());

    n1.getScalars()[0] = 0x1234_5678;
    n2.getScalars()[0] = 0x9ABC_DEF0;
    try gc.writeEdge(n1, 0, n2);

    // Allocate 100 unrooted compact nodes
    for (0..100) |i| {
        const g = try gc.allocCompact(99, false, 1, 0);
        g.getScalars()[0] = i;
    }

    var roots = [_]RootSlot{.{ .kind = .live_ref, .ptr = n1 }};
    var rf = RootFrame{ .slots = &roots };
    gc.pushRootFrame(&rf);
    defer gc.popRootFrame(&rf);

    // Minor GC 1: relocate in young
    try gc.collectMinor();
    const r1 = roots[0].ptr.?;
    try std.testing.expect(r1 != n1 and r1.isCompact());
    try std.testing.expectEqual(gc_mod.Generation.young, r1.getGeneration());
    try std.testing.expectEqual(@as(u64, 0x1234_5678), r1.getScalars()[0]);
    const c1 = r1.getEdges()[0].?;
    try std.testing.expectEqual(@as(u64, 0x9ABC_DEF0), c1.getScalars()[0]);

    // Minor GC 2: promote to old
    try gc.collectMinor();
    const r2 = roots[0].ptr.?;
    try std.testing.expectEqual(gc_mod.Generation.old, r2.getGeneration());
    try std.testing.expectEqual(gc_mod.AllocMode.single_block, r2.getAllocMode());

    // Old CompactObj16 -> Young CompactObj16 write barrier + evacuation
    const young_leaf = try gc.allocCompact(77, true, 1, 0);
    young_leaf.getScalars()[0] = 777;
    try gc.writeEdge(r2, 1, young_leaf);
    try std.testing.expect(r2.isInRememberedSet());

    try gc.collectMinor();
    const leaf_after = r2.getEdges()[1].?;
    try std.testing.expect(leaf_after != young_leaf);
    try std.testing.expectEqual(gc_mod.ObjectKind.value_box, leaf_after.getKind());
    try std.testing.expectEqual(@as(u64, 777), leaf_after.getScalars()[0]);

    // Unroot and major sweep
    roots[0].ptr = null;
    try gc.collectMajorFull();
    try std.testing.expectEqual(@as(usize, 0), gc.old.items.len);
    try std.testing.expectEqual(@as(usize, 0), gc.stats.live_bytes);
}

test "ChunkPageHeader 64 KiB page-aligned young lookup and minor GC recycling" {
    const allocator = std.testing.allocator;
    var gc = GenGc.init(allocator, 4 * 1024 * 1024);
    defer gc.deinit();
    const obj = try gc.allocCompact(7, false, 2, 1);
    try std.testing.expect(gc.nursery.active_chunks.items.len >= 1);
    try std.testing.expect(gc.nursery.active_chunks.items[0].page_aligned_64k);
    const ph = pageHeaderFromAlignedPtr(obj);
    try std.testing.expectEqual(CHUNK_PAGE_MAGIC, ph.magic);
    try std.testing.expectEqual(@as(u8, 0), ph.generation);
    try std.testing.expect(ph.chunk_bytes >= CHUNK_PAGE_BYTES);
}

test "Unified-limit Nursery (eff_nursery_limit) and lazy AOT cursor accounting sync" {
    const allocator = std.testing.allocator;
    var gc = GenGc.init(allocator, 256 * 1024);
    defer gc.deinit();

    // Before first chunk exists, eff_nursery_limit MUST be 0 so AOT slow-paths into chunk init.
    gc.refreshAotNurseryLimit();
    try std.testing.expectEqual(@as(usize, 0), gc.eff_nursery_limit);

    // Seed initial Nursery chunk via standard allocCompact.
    const seed = try gc.allocCompact(1, false, 1, 0);
    try std.testing.expect(gc.nursery.cur_base != null);
    try std.testing.expectEqual(gc.nursery.cursor, gc.nursery_synced_cursor);
    try std.testing.expect(gc.eff_nursery_limit > gc.nursery.cursor);
    try std.testing.expect(gc.eff_nursery_limit <= gc.nursery.cap);

    // Simulate 16 inline AOT CompactObj16 allocations (32 bytes each) that ONLY bump `nursery.cursor`
    // and append to `gc.young` without touching `young_bytes`, `stats.live_bytes`, or `stats.young_count`.
    try gc.young.ensureUnusedCapacity(allocator, 16);
    const live_before = gc.stats.live_bytes;
    const base_ptr = gc.nursery.cur_base.?;
    var last_aot_obj: ?*GcObject = null;
    for (0..16) |k| {
        const total_bytes: usize = 32;
        try std.testing.expect(gc.nursery.cursor + total_bytes <= gc.eff_nursery_limit);
        const raw: [*]align(8) u8 = @alignCast(base_ptr + gc.nursery.cursor);
        gc.nursery.cursor += total_bytes;
        zeroAlignedBytes8(@alignCast(raw + 16), 16);
        const c: *CompactObj16 = @ptrCast(raw);
        c.* = .{
            .id_and_flag = gc.next_id | COMPACT_OBJ_BIT,
            .type_id = 42,
            .num_scalars = 2,
            .num_edges = 0,
            .flags = CompactObj16.packFlags(.young, .white, false, .nursery, false, 0),
            .is_forwarded = 0,
        };
        const obj: *GcObject = @ptrCast(c);
        obj.getScalars()[0] = 1000 + k;
        gc.young.appendAssumeCapacity(obj);
        gc.next_id += 1;
        last_aot_obj = obj;
    }
    _ = seed;

    // Unsynced delta = 16 * 32 = 512 bytes; shouldCollectMinor sees pending cursor pressure!
    try std.testing.expectEqual(@as(usize, 512), gc.nursery.cursor - gc.nursery_synced_cursor);
    const orig_thr = gc.young_gc_threshold;
    gc.young_gc_threshold = live_before + 256;
    try std.testing.expect(gc.shouldCollectMinor());
    gc.young_gc_threshold = orig_thr;

    // Root only the last AOT object; run minor GC + full major GC, then unroot and verify 0-byte drift!
    var roots = [_]RootSlot{.{ .kind = .live_ref, .ptr = last_aot_obj }};
    var frame = RootFrame{ .slots = &roots };
    gc.pushRootFrame(&frame);
    defer gc.popRootFrame(&frame);

    try gc.collectMinor();
    try std.testing.expectEqual(@as(usize, 32), gc.stats.live_bytes);
    try std.testing.expectEqual(@as(usize, 1015), roots[0].ptr.?.getScalars()[0]);

    // Stress mode forces eff_nursery_limit to 0 immediately on refresh.
    gc.gc_stress_mode = true;
    gc.refreshAotNurseryLimit();
    try std.testing.expectEqual(@as(usize, 0), gc.eff_nursery_limit);
    gc.gc_stress_mode = false;
    gc.refreshAotNurseryLimit();

    roots[0].ptr = null;
    try gc.collectMajorFull();
    try std.testing.expectEqual(@as(usize, 0), gc.stats.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), gc.stats.young_count);
    try std.testing.expectEqual(gc.nursery.cursor, gc.nursery_synced_cursor);
}

test "RegionArena bulk rewind, nested scopes, overflow chunks, Moving-GC edge updates, TRAP_OOM, and ext_c8_ids" {
    const allocator = std.testing.allocator;
    var gc = GenGc.init(allocator, 128 * 1024);
    defer gc.deinit();

    // 1. Nested scopes + rewind in same chunk + bulk reclamation of live_bytes.
    const outer_mark = gc.region.enter();
    const r0 = try gc.allocRegionCompact8(10, false, 1, 1);
    r0.getScalars()[0] = 0xAAAA_BBBB;
    const young_child = try gc.allocCompact8(11, false, 1, 0);
    young_child.getScalars()[0] = 4242;
    try gc.writeEdge(r0, 0, young_child);

    // Promote/survive Moving-GC while r0 holds young_child!
    try gc.collectMinor();
    const relocated = r0.getEdgesConst()[0].?;
    try std.testing.expect(relocated != young_child);
    try std.testing.expectEqual(@as(u64, 4242), relocated.getScalarsConst()[0]);
    try std.testing.expectEqual(gc_mod.Generation.old, r0.getGeneration());
    try std.testing.expect(r0.isInRememberedSet());

    // Inner scope allocates enough to overflow 64 KiB chunk 0 while staying < 128 KiB budget.
    const inner_mark = gc.region.enter();
    var last_inner: ?*GcObject = null;
    for (0..2800) |i| {
        const n = try gc.allocRegionCompact8(12, false, 1, 1);
        n.getScalars()[0] = i;
        if (i == 2799) last_inner = n;
    }
    try std.testing.expect(gc.region.active_chunks.items.len >= 2);
    // GC must safely walk both chunk 0 and overflow chunk 1!
    const y2 = try gc.allocCompact8(13, false, 1, 0);
    y2.getScalars()[0] = 9999;
    try gc.writeEdge(last_inner.?, 0, y2);
    try gc.collectMinor();
    try std.testing.expectEqual(@as(u64, 9999), last_inner.?.getEdgesConst()[0].?.getScalarsConst()[0]);
    try std.testing.expectEqual(gc_mod.Generation.old, r0.getEdgesConst()[0].?.getGeneration());

    // Rewind inner scope: overflow chunk recycled, r0 still intact!
    try gc.region.rewind(&gc, inner_mark.cur_ptr, inner_mark.mark_ptr);
    try std.testing.expectEqual(@as(usize, 1), gc.region.active_chunks.items.len);
    try std.testing.expectEqual(@as(u64, 0xAAAA_BBBB), r0.getScalarsConst()[0]);

    // Major GC retains old child reachable only through live r0!
    try gc.collectMajorFull();
    try std.testing.expectEqual(@as(u64, 4242), r0.getEdgesConst()[0].?.getScalarsConst()[0]);

    // Rewind outer scope: chunk 0 stays mounted at offset 0 for O(1) reuse, live_bytes drops to 0,
    // and the old child becomes unreachable and sweeps!
    try gc.region.rewind(&gc, outer_mark.cur_ptr, outer_mark.mark_ptr);
    try std.testing.expectEqual(@as(usize, 1), gc.region.active_chunks.items.len);
    try std.testing.expectEqual(@as(usize, 0), gc.region.currentLiveBytes());
    try std.testing.expectEqual(@as(usize, 0), gc.region.synced_bytes);
    try gc.collectMajorFull();
    try std.testing.expectEqual(@as(usize, 0), gc.stats.live_bytes);

    // 2. TRAP_OOM budget enforcement when region exceeds max_heap_bytes.
    const oom_mark = gc.region.enter();
    try std.testing.expectError(error.OutOfMemory, gc.allocRegionFull(1, .class_instance, 0, 0, 200 * 1024));
    try gc.region.rewind(&gc, oom_mark.cur_ptr, oom_mark.mark_ptr);
    try std.testing.expectEqual(@as(usize, 0), gc.stats.live_bytes);

    // 3. gc_stress_mode keeps region end_ptr == cur_ptr and survives Moving-GC on every alloc.
    gc.gc_stress_mode = true;
    const stress_mark = gc.region.enter();
    const rs = try gc.allocRegionCompact8(20, false, 1, 1);
    const ys = try gc.allocCompact8(21, false, 1, 0);
    ys.getScalars()[0] = 777;
    try gc.writeEdge(rs, 0, ys);
    const rs2 = try gc.allocRegionCompact8(20, false, 1, 1);
    _ = rs2;
    try std.testing.expectEqual(@as(u64, 777), rs.getEdgesConst()[0].?.getScalarsConst()[0]);
    try gc.region.rewind(&gc, stress_mark.cur_ptr, stress_mark.mark_ptr);
    gc.gc_stress_mode = false;
    try gc.collectMajorFull();

    // 4. Perceus immediate dead-slot reuse (young 24B + region 24B) preserves address, clears edges, zero bump!
    const y_dead = try gc.allocCompact8(30, false, 1, 1);
    const y_tmp = try gc.allocCompact8(31, false, 1, 0);
    try gc.writeEdge(y_dead, 0, y_tmp);
    y_dead.getScalars()[0] = 0xDEAD;
    const cur_before = gc.nursery.cursor;
    const y_reused = try gc.reuseCompact8InPlace(y_dead, 32, false, 1, 1, false);
    try std.testing.expectEqual(y_dead, y_reused);
    try std.testing.expectEqual(cur_before, gc.nursery.cursor);
    try std.testing.expectEqual(@as(u64, 32), y_reused.getTypeId());
    try std.testing.expect(y_reused.getEdgesConst()[0] == null);
    try std.testing.expectEqual(@as(u64, 0xDEAD), y_reused.getScalarsConst()[0]);

    const r_mark = gc.region.enter();
    const r_dead = try gc.allocRegionCompact8(40, false, 1, 1);
    const r_cur_before = gc.region.cur_ptr;
    const r_reused = try gc.reuseCompact8InPlace(r_dead, 41, false, 1, 1, true);
    try std.testing.expectEqual(r_dead, r_reused);
    try std.testing.expectEqual(r_cur_before, gc.region.cur_ptr);
    try std.testing.expectEqual(@as(u64, 41), r_reused.getTypeId());
    try std.testing.expectEqual(@as(u64, 0), r_reused.getScalarsConst()[0]);
    try gc.region.rewind(&gc, r_mark.cur_ptr, r_mark.mark_ptr);

    // 5. CompactObj8 id29 overflow uses ext_c8_ids without collisions and survives Moving-GC + sweep!
    gc.next_c8_id = CompactObj8.EXT_ID29_SENTINEL;
    const o1 = try gc.allocCompact8(50, false, 1, 0);
    const o2 = try gc.allocCompact8(50, false, 1, 0);
    const id1 = gc.getOrAssignStableId(o1);
    const id2 = gc.getOrAssignStableId(o2);
    try std.testing.expect(id1 != id2);
    try std.testing.expectEqual(id1, gc.getExistingStableId(o1));
    try std.testing.expectEqual(id2, gc.getExistingStableId(o2));
    var id_roots = [_]RootSlot{
        .{ .kind = .live_ref, .ptr = o1 },
        .{ .kind = .live_ref, .ptr = o2 },
    };
    var id_rf = RootFrame{ .slots = &id_roots };
    gc.pushRootFrame(&id_rf);
    defer gc.popRootFrame(&id_rf);
    try gc.collectMinor();
    try std.testing.expectEqual(id1, gc.getExistingStableId(id_roots[0].ptr.?));
    try std.testing.expectEqual(id2, gc.getExistingStableId(id_roots[1].ptr.?));
    id_roots[0].ptr = null;
    id_roots[1].ptr = null;
    try gc.collectMajorFull();
    try std.testing.expectEqual(@as(usize, 0), gc.ext_c8_ids.count());
}
