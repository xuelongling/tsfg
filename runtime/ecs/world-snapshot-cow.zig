// SPDX-License-Identifier: MIT
//! Paged CoW Entity Directory (4,096/page, 48 KB), Chunk-Granular `SnapshotRing`,
//! Canonical `stateHash(): u64`, and `TsfgCompartment` Rollback Tokens (Spec Ch.4.1).
//! Slab-backed `super_slabs` columns detach to owned 16B-aligned `field_buffers` (and owned
//! `data`) BEFORE mutation so snapshots never alias live writes or double-free slabs.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");

const EcsError = legacy.EcsError;
const EntityHandle = legacy.EntityHandle;
const EntityRecord = legacy.EntityRecord;
const CHUNK_CAP = legacy.CHUNK_CAP;
const ComponentFieldSpec = storage.ComponentFieldSpec;
const DynamicColumn = storage.DynamicColumn;
const DynamicChunk = storage.DynamicChunk;
const DynamicEcsWorld = storage.DynamicEcsWorld;

pub const DIR_PAGE_SIZE: usize = 4096;
pub const DIR_PAGE_SHIFT: u6 = 12;
pub const DIR_PAGE_MASK: usize = DIR_PAGE_SIZE - 1;
pub const DEFAULT_SNAPSHOT_RING_CAP: usize = 64;
const CANONICAL_QNAN_F32: u32 = 0x7FC0_0000;
const CANONICAL_QNAN_F64: u64 = 0x7FF8_0000_0000_0000;

pub const RollbackError = EcsError || error{
    InvalidCapacity, NonMonotonicTick, InvalidSnapshotTick, SnapshotNotFound, SnapshotOverflow,
    SchemaChangedSinceSnapshot, InvalidRollbackToken, NoActiveSnapshot, ActiveBorrow,
};

// ============================================================================
// 4,096-Entity / 48 KB CoW Entity Directory Page Table
// ============================================================================
/// Compact 12-byte entity directory record matching Spec Ch.4.1 (4,096 * 12 B = 48 KB/page).
pub const CompactEntityRecord = extern struct {
    generation: u32 = 1,
    arch_idx: u16 = 0,
    chunk_idx: u16 = 0,
    row: u16 = 0,
    flags: u16 = 0, // bit 0 = alive

    pub inline fn isAlive(self: CompactEntityRecord) bool {
        return (self.flags & 1) != 0;
    }

    pub fn fromEntityRecord(rec: EntityRecord) RollbackError!CompactEntityRecord {
        if (rec.arch_idx > std.math.maxInt(u16) or
            rec.chunk_idx > std.math.maxInt(u16) or
            rec.row > std.math.maxInt(u16))
        {
            return error.SnapshotOverflow;
        }
        return .{
            .generation = rec.generation,
            .arch_idx = @intCast(rec.arch_idx),
            .chunk_idx = @intCast(rec.chunk_idx),
            .row = @intCast(rec.row),
            .flags = if (rec.alive) 1 else 0,
        };
    }

    pub fn toEntityRecord(self: CompactEntityRecord) EntityRecord {
        return .{
            .generation = self.generation,
            .alive = self.isAlive(),
            .arch_idx = self.arch_idx,
            .chunk_idx = self.chunk_idx,
            .row = self.row,
        };
    }
};

comptime {
    if (@sizeOf(CompactEntityRecord) != 12) {
        @compileError("CompactEntityRecord must be exactly 12 bytes (48 KB per 4096-entity page)");
    }
}

/// Refcounted 4,096-entity directory page (48 KB entry table).
pub const DirPage = struct {
    refcount: u32 = 1,
    cow_epoch: u64 = 0,
    valid_count: u16 = 0,
    entries: [DIR_PAGE_SIZE]CompactEntityRecord = @splat(.{}),

    pub fn create(allocator: std.mem.Allocator, cow_epoch: u64) EcsError!*DirPage {
        const page = allocator.create(DirPage) catch return error.OutOfMemory;
        page.* = .{ .refcount = 1, .cow_epoch = cow_epoch, .valid_count = 0 };
        return page;
    }

    pub fn clonePage(allocator: std.mem.Allocator, src: *const DirPage, cow_epoch: u64) EcsError!*DirPage {
        const page = allocator.create(DirPage) catch return error.OutOfMemory;
        page.refcount = 1;
        page.cow_epoch = cow_epoch;
        page.valid_count = src.valid_count;
        @memcpy(&page.entries, &src.entries);
        return page;
    }

    pub fn retain(self: *DirPage) void {
        self.refcount += 1;
    }

    pub fn release(self: *DirPage, allocator: std.mem.Allocator) void {
        if (self.refcount <= 1) {
            allocator.destroy(self);
        } else {
            self.refcount -= 1;
        }
    }
};

/// Two-level page-table `EntityRecord` directory with per-page CoW reference counting.
/// Untouched 48 KB pages are shared zero-copy across cloned snapshots.
pub const PagedEntityDirectory = struct {
    allocator: std.mem.Allocator,
    pages: std.ArrayList(*DirPage) = .empty,
    entity_count: usize = 0,
    cow_split_count: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) PagedEntityDirectory {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PagedEntityDirectory) void {
        for (self.pages.items) |p| p.release(self.allocator);
        self.pages.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn pageCount(self: *const PagedEntityDirectory) usize {
        return self.pages.items.len;
    }

    pub fn pagePtr(self: *const PagedEntityDirectory, page_idx: usize) ?*const DirPage {
        if (page_idx >= self.pages.items.len) return null;
        return self.pages.items[page_idx];
    }

    pub fn pageRefCount(self: *const PagedEntityDirectory, page_idx: usize) ?u32 {
        if (page_idx >= self.pages.items.len) return null;
        return self.pages.items[page_idx].refcount;
    }

    /// Zero-copy CoW clone: retains every existing 48 KB page pointer (O(num_pages)).
    pub fn cloneCow(self: *const PagedEntityDirectory) EcsError!PagedEntityDirectory {
        var out = PagedEntityDirectory{
            .allocator = self.allocator,
            .entity_count = self.entity_count,
            .cow_split_count = 0,
        };
        out.pages.ensureTotalCapacity(self.allocator, self.pages.items.len) catch return error.OutOfMemory;
        for (self.pages.items) |p| {
            p.retain();
            out.pages.appendAssumeCapacity(p);
        }
        return out;
    }

    fn ensurePageWritable(self: *PagedEntityDirectory, page_idx: usize, epoch: u64) EcsError!*DirPage {
        while (self.pages.items.len <= page_idx) {
            const np = try DirPage.create(self.allocator, epoch);
            self.pages.append(self.allocator, np) catch {
                np.release(self.allocator);
                return error.OutOfMemory;
            };
        }
        const cur = self.pages.items[page_idx];
        if (cur.refcount > 1) {
            const copy = try DirPage.clonePage(self.allocator, cur, epoch);
            cur.release(self.allocator);
            self.pages.items[page_idx] = copy;
            self.cow_split_count += 1;
            return copy;
        }
        cur.cow_epoch = epoch;
        return cur;
    }

    pub fn get(self: *const PagedEntityDirectory, entity_idx: usize) ?CompactEntityRecord {
        if (entity_idx >= self.entity_count) return null;
        const page_idx = entity_idx >> DIR_PAGE_SHIFT;
        const slot = entity_idx & DIR_PAGE_MASK;
        return self.pages.items[page_idx].entries[slot];
    }

    pub fn set(self: *PagedEntityDirectory, entity_idx: usize, rec: CompactEntityRecord, epoch: u64) EcsError!void {
        const page_idx = entity_idx >> DIR_PAGE_SHIFT;
        const slot = entity_idx & DIR_PAGE_MASK;
        const page = try self.ensurePageWritable(page_idx, epoch);
        page.entries[slot] = rec;
        if (slot + 1 > page.valid_count) page.valid_count = @intCast(slot + 1);
        if (entity_idx + 1 > self.entity_count) self.entity_count = entity_idx + 1;
    }

    pub fn syncFromWorld(self: *PagedEntityDirectory, world: *const DynamicEcsWorld, epoch: u64) RollbackError!void {
        const n = world.records.items.len;
        const needed_pages = if (n == 0) 0 else ((n - 1) >> DIR_PAGE_SHIFT) + 1;
        while (self.pages.items.len > needed_pages) {
            const p = self.pages.pop().?;
            p.release(self.allocator);
        }
        var page_idx: usize = 0;
        while (page_idx < needed_pages) : (page_idx += 1) {
            const start = page_idx << DIR_PAGE_SHIFT;
            const end = @min(start + DIR_PAGE_SIZE, n);
            const page = try self.ensurePageWritable(page_idx, epoch);
            for (world.records.items[start..end], 0..) |rec, slot| {
                page.entries[slot] = try CompactEntityRecord.fromEntityRecord(rec);
            }
            page.valid_count = @intCast(end - start);
        }
        self.entity_count = n;
    }
};

// ============================================================================
// Canonical 64-bit Deterministic World State Hash (`worldStateHash`)
// ============================================================================
pub const StateHasher64 = struct {
    // Deterministic 64-bit streaming mixer (Wyhash/FNV-1a inspired, endian-independent, zero lib deps).
    state: u64 = 0x9E37_79B9_7F4A_7C15,
    total_len: u64 = 0,

    pub inline fn mix64(x_in: u64) u64 {
        var x = x_in;
        x = (x ^ (x >> 30)) *% 0xBF58_476D_1CE4_E5B9;
        x = (x ^ (x >> 27)) *% 0x94D0_49BB_1331_11EB;
        return x ^ (x >> 31);
    }

    pub inline fn updateBytes(self: *StateHasher64, bytes: []const u8) void {
        self.total_len +%= bytes.len;
        var i: usize = 0;
        while (i + 8 <= bytes.len) : (i += 8) {
            const w = std.mem.readInt(u64, bytes[i..][0..8], .little);
            self.state = mix64(self.state ^ w);
        }
        if (i < bytes.len) {
            var tail: u64 = 0;
            var shift: u6 = 0;
            while (i < bytes.len) : (i += 1) {
                tail |= @as(u64, bytes[i]) << shift;
                shift +%= 8;
            }
            self.state = mix64(self.state ^ tail ^ (@as(u64, bytes.len) << 56));
        }
    }

    pub inline fn updateU32(self: *StateHasher64, v: u32) void {
        self.total_len +%= 4;
        self.state = mix64(self.state ^ (@as(u64, v) +% 0x517C_C1B7_2722_0A95));
    }

    pub inline fn updateU64(self: *StateHasher64, v: u64) void {
        self.total_len +%= 8;
        self.state = mix64(self.state ^ v);
    }

    pub inline fn finish(self: *const StateHasher64) u64 {
        return mix64(self.state ^ self.total_len);
    }
};

pub inline fn canonicalizeF32Bits(bits: u32) u32 {
    if ((bits & 0x7F80_0000) == 0x7F80_0000 and (bits & 0x007F_FFFF) != 0) return CANONICAL_QNAN_F32;
    return bits;
}

pub inline fn canonicalizeF64Bits(bits: u64) u64 {
    if ((bits & 0x7FF0_0000_0000_0000) == 0x7FF0_0000_0000_0000 and (bits & 0x000F_FFFF_FFFF_FFFF) != 0) {
        return CANONICAL_QNAN_F64;
    }
    return bits;
}

/// Canonical order-independent 64-bit world state hash (Spec Ch.4.1).
/// Iterates live entities in strictly ascending `entity_id` order and active components
/// in ascending `component_id` order, hashing only active field payloads (no alignment
/// padding, canonical IEEE-754 NaNs, exact `fixed_blob` byte widths).
pub fn worldStateHash(world: *const DynamicEcsWorld) u64 {
    var h = StateHasher64{};
    h.updateU64(@intCast(world.live_count));
    h.updateU64(@intCast(world.schemas.items.len));

    for (world.records.items, 0..) |rec, entity_idx| {
        if (!rec.alive) continue;
        h.updateU32(@intCast(entity_idx));
        h.updateU32(rec.generation);

        const arch = &world.archetypes.items[rec.arch_idx];
        const chunk = arch.chunks.items[rec.chunk_idx];
        h.updateU64(arch.mask);

        for (0..world.schemas.items.len) |ci| {
            const cid: u32 = @intCast(ci);
            if ((arch.mask & DynamicEcsWorld.maskFor(cid)) == 0) continue;
            const col = chunk.findColumnConst(cid) orelse continue;
            h.updateU32(cid);

            if (col.field_specs.len > 0) {
                for (col.field_specs, 0..) |f, fi| {
                    const fb = col.field_buffers[fi];
                    switch (f.kind) {
                        .f32 => {
                            const raw = std.mem.readInt(u32, fb[rec.row * 4 ..][0..4], .little);
                            h.updateU32(canonicalizeF32Bits(raw));
                        },
                        .f64 => {
                            const raw = std.mem.readInt(u64, fb[rec.row * 8 ..][0..8], .little);
                            h.updateU64(canonicalizeF64Bits(raw));
                        },
                        .fixed_blob => {
                            const foff = rec.row * f.fieldColStride();
                            h.updateBytes(fb[foff .. foff + f.byte_size]);
                        },
                        else => {
                            const fsz = f.kind.byteSize();
                            const foff = rec.row * fsz;
                            h.updateBytes(fb[foff .. foff + fsz]);
                        },
                    }
                }
            } else {
                const off = rec.row * col.stride;
                h.updateBytes(col.data[off .. off + col.stride]);
            }
        }
    }
    return h.finish();
}

// ============================================================================
// Chunk-Granular Epoch Undo-Log CoW `SnapshotRing`
// ============================================================================
pub const RollbackToken = struct {
    tick: u64,
    epoch: u64,
    timeline_gen: u64,
    valid: bool = true,
};

pub const SnapshotStats = struct {
    snapshots_taken: u64 = 0,
    restores_completed: u64 = 0,
    col_cow_detaches: u64 = 0,
    slab_cow_detaches: u64 = 0,
    chunk_undos_saved: u64 = 0,
    dir_page_cow_copies: u64 = 0,
    evictions: u64 = 0,
    active_slots: usize = 0,
};

const SavedColumnUndo = struct {
    buf_allocator: std.mem.Allocator,
    chunk: *DynamicChunk,
    col_idx: usize,
    comp_id: u32,
    stride: usize,
    field_specs_ptr: [*]const ComponentFieldSpec,
    field_specs_len: usize,
    data: []u8,
    field_buffers: [][]align(16) u8,
    owns_data: bool,
    owns_field_buffers: bool,
    owns_field_buffer_headers: bool,
    prev_last_changed_tick: u64,
    prev_cow_epoch: u64,

    fn deinit(self: *SavedColumnUndo) void {
        const a = self.buf_allocator;
        if (self.owns_field_buffers) for (self.field_buffers) |fb| a.free(fb);
        if (self.owns_field_buffer_headers and self.field_buffers.len > 0) a.free(self.field_buffers);
        if (self.owns_data and self.data.len > 0) a.free(self.data);
    }
};

const SavedChunkUndo = struct {
    chunk: *DynamicChunk, prev_len: usize, prev_chunk_id: u64, prev_cow_epoch: u64, entities: [CHUNK_CAP]EntityHandle,
};
const SavedDirPageUndo = struct { page_idx: usize, page: *DirPage };
const SavedArchCountUndo = struct { arch_idx: usize, prev_chunk_count: usize };

const SnapshotSlot = struct {
    valid: bool = false,
    tick: u64 = 0,
    epoch: u64 = 0,
    token_epoch: u64 = 0,
    live_count: usize = 0,
    records_len: usize = 0,
    change_tick: u64 = 0,
    next_chunk_id: u64 = 1,
    structure_epoch: u64 = 0,
    schema_epoch: u64 = 0,
    prev_arch_count: usize = 0,
    free_indices_saved: bool = false,
    free_indices_snap: ?[]u32 = null,
    spatial_snap: ?*anyopaque = null,
    spatial_hook_ctx: ?*anyopaque = null,
    spatial_release_fn: ?*const fn (*anyopaque, *anyopaque) void = null,
    col_undos: std.ArrayList(SavedColumnUndo) = .empty,
    chunk_undos: std.ArrayList(SavedChunkUndo) = .empty,
    dir_page_undos: std.ArrayList(SavedDirPageUndo) = .empty,
    arch_count_undos: std.ArrayList(SavedArchCountUndo) = .empty,

    fn releaseSpatialSnap(self: *SnapshotSlot) void {
        if (self.spatial_snap) |s| {
            if (self.spatial_release_fn) |rel| {
                if (self.spatial_hook_ctx) |ctx| rel(ctx, s);
            }
            self.spatial_snap = null;
            self.spatial_hook_ctx = null;
            self.spatial_release_fn = null;
        }
    }

    fn clearUndos(self: *SnapshotSlot, allocator: std.mem.Allocator) void {
        self.releaseSpatialSnap();
        for (self.col_undos.items) |*u| u.deinit();
        self.col_undos.clearRetainingCapacity();
        self.chunk_undos.clearRetainingCapacity();
        for (self.dir_page_undos.items) |u| u.page.release(allocator);
        self.dir_page_undos.clearRetainingCapacity();
        self.arch_count_undos.clearRetainingCapacity();
        if (self.free_indices_snap) |fs| {
            allocator.free(fs);
            self.free_indices_snap = null;
        }
        self.free_indices_saved = false;
    }

    fn deinit(self: *SnapshotSlot, allocator: std.mem.Allocator) void {
        self.clearUndos(allocator);
        self.col_undos.deinit(allocator);
        self.chunk_undos.deinit(allocator);
        self.dir_page_undos.deinit(allocator);
        self.arch_count_undos.deinit(allocator);
        self.valid = false;
    }
};

fn cloneColumnBuffersOwned(allocator: std.mem.Allocator, col: *const DynamicColumn) EcsError!struct {
    data: []u8,
    field_buffers: [][]align(16) u8,
} {
    const new_data: []u8 = if (col.data.len > 0) blk: {
        const mem = allocator.alloc(u8, col.data.len) catch return error.OutOfMemory;
        @memcpy(mem, col.data);
        break :blk mem;
    } else &.{};
    errdefer if (new_data.len > 0) allocator.free(new_data);

    var new_fbufs: [][]align(16) u8 = &.{};
    var built: usize = 0;
    errdefer {
        for (0..built) |k| allocator.free(new_fbufs[k]);
        if (new_fbufs.len > 0) allocator.free(new_fbufs);
    }

    if (col.field_buffers.len > 0) {
        new_fbufs = allocator.alloc([]align(16) u8, col.field_buffers.len) catch return error.OutOfMemory;
        for (col.field_buffers, 0..) |src_fb, fi| {
            const dst_fb = allocator.alignedAlloc(u8, .@"16", src_fb.len) catch return error.OutOfMemory;
            @memcpy(dst_fb, src_fb);
            new_fbufs[fi] = dst_fb;
            built += 1;
        }
    }
    return .{ .data = new_data, .field_buffers = new_fbufs };
}

fn freeOwnedBuffers(allocator: std.mem.Allocator, data: []u8, field_buffers: [][]align(16) u8, owns_data: bool, owns_fbufs: bool) void {
    if (owns_fbufs) {
        for (field_buffers) |fb| allocator.free(fb);
    }
    if (field_buffers.len > 0) allocator.free(field_buffers);
    if (owns_data and data.len > 0) allocator.free(data);
}

pub const SnapshotRing = struct {
    allocator: std.mem.Allocator,
    slots: []SnapshotSlot,
    capacity: usize,
    head_idx: usize = 0,
    valid_count: usize = 0,
    latest_tick: u64 = 0,
    has_latest_tick: bool = false,
    active_epoch: u64 = 0,
    timeline_gen: u64 = 1,
    dir_page_epochs: std.ArrayList(u64) = .empty,
    arch_saved_epochs: std.ArrayList(u64) = .empty,
    free_list_saved_epoch: u64 = 0,
    stats: SnapshotStats = .{},

    pub fn init(allocator: std.mem.Allocator, capacity: usize) RollbackError!SnapshotRing {
        if (capacity == 0) return error.InvalidCapacity;
        const slots = allocator.alloc(SnapshotSlot, capacity) catch return error.OutOfMemory;
        for (slots) |*s| s.* = .{};
        return .{
            .allocator = allocator,
            .slots = slots,
            .capacity = capacity,
        };
    }

    pub fn deinit(self: *SnapshotRing) void {
        for (self.slots) |*s| s.deinit(self.allocator);
        self.allocator.free(self.slots);
        self.dir_page_epochs.deinit(self.allocator);
        self.arch_saved_epochs.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn deinitWithWorld(self: *SnapshotRing, world: *DynamicEcsWorld) void {
        self.detach(world);
        self.deinit();
    }

    pub fn attach(self: *SnapshotRing, world: *DynamicEcsWorld) void {
        world.cow_hook = .{
            .ctx = self,
            .on_col_write = onColWriteHook,
            .on_chunk_write = onChunkWriteHook,
            .on_dir_write = onDirWriteHook,
            .on_structure_write = onStructureWriteHook,
        };
        world.cow_epoch = self.active_epoch;
    }

    pub fn detach(self: *SnapshotRing, world: *DynamicEcsWorld) void {
        if (world.cow_hook) |h| {
            if (h.ctx == @as(*anyopaque, self)) {
                world.cow_hook = null;
                world.cow_epoch = 0;
            }
        }
    }

    fn currentSlot(self: *SnapshotRing) ?*SnapshotSlot {
        if (self.valid_count == 0) return null;
        return &self.slots[self.head_idx];
    }

    fn findOffsetFromHead(self: *const SnapshotRing, tick: u64) ?usize {
        var off: usize = 0;
        while (off < self.valid_count) : (off += 1) {
            const idx = (self.head_idx + self.capacity - off) % self.capacity;
            const slot = &self.slots[idx];
            if (slot.valid and slot.tick == tick) return off;
        }
        return null;
    }

    pub fn hasSnapshot(self: *const SnapshotRing, tick: u64) bool {
        return self.findOffsetFromHead(tick) != null;
    }

    pub fn activeSnapshotCount(self: *const SnapshotRing) usize {
        return self.valid_count;
    }

    pub fn snapshotStats(self: *const SnapshotRing) SnapshotStats {
        var s = self.stats;
        s.active_slots = self.valid_count;
        return s;
    }

    /// Record a chunk-granular CoW snapshot of `world` at strictly-increasing `tick`.
    /// Runs in O(1) without scanning live chunks or copying untouched 48 KB directory pages.
    pub fn snapshot(self: *SnapshotRing, world: *DynamicEcsWorld, tick: u64) RollbackError!void {
        if (self.has_latest_tick and tick <= self.latest_tick) return error.NonMonotonicTick;

        const next_idx: usize = if (self.valid_count == 0) 0 else (self.head_idx + 1) % self.capacity;
        const slot = &self.slots[next_idx];
        if (slot.valid) {
            slot.clearUndos(self.allocator);
            self.stats.evictions += 1;
        } else if (self.valid_count < self.capacity) {
            self.valid_count += 1;
        }

        self.active_epoch +%= 1;
        if (self.active_epoch == 0) self.active_epoch = 1;

        slot.valid = true;
        slot.tick = tick;
        slot.epoch = self.active_epoch;
        slot.token_epoch = self.active_epoch;
        slot.live_count = world.live_count;
        slot.records_len = world.records.items.len;
        slot.change_tick = world.change_tick;
        slot.next_chunk_id = world.next_chunk_id;
        slot.structure_epoch = world.structure_epoch;
        slot.schema_epoch = world.schema_epoch;
        slot.prev_arch_count = world.archetypes.items.len;
        slot.free_indices_saved = false;
        slot.releaseSpatialSnap();
        if (world.spatial_cow_hook) |sh| {
            if (try sh.capture_fn(sh.ctx)) |sp| {
                slot.spatial_snap = sp;
                slot.spatial_hook_ctx = sh.ctx;
                slot.spatial_release_fn = sh.release_fn;
            }
        }

        self.head_idx = next_idx;
        self.latest_tick = tick;
        self.has_latest_tick = true;
        self.stats.snapshots_taken += 1;
        self.attach(world);
    }

    /// Capture an opaque rollback token for `TsfgCompartment` / undo integration.
    pub fn captureRollbackToken(self: *SnapshotRing, world: *DynamicEcsWorld) RollbackError!RollbackToken {
        const next_tick: u64 = if (self.has_latest_tick)
            std.math.add(u64, self.latest_tick, 1) catch return error.InvalidSnapshotTick
        else
            1;
        try self.snapshot(world, next_tick);
        return .{
            .tick = next_tick,
            .epoch = self.active_epoch,
            .timeline_gen = self.timeline_gen,
            .valid = true,
        };
    }

    /// Roll back `world` to a previously captured `RollbackToken`.
    pub fn rollbackToToken(self: *SnapshotRing, world: *DynamicEcsWorld, token: RollbackToken) RollbackError!void {
        if (!token.valid) return error.InvalidRollbackToken;
        if (token.timeline_gen > self.timeline_gen) return error.InvalidRollbackToken;
        const off = self.findOffsetFromHead(token.tick) orelse return error.SnapshotNotFound;
        const idx = (self.head_idx + self.capacity - off) % self.capacity;
        const slot = &self.slots[idx];
        if (slot.token_epoch != token.epoch) {
            return error.InvalidRollbackToken;
        }
        try self.restore(world, token.tick);
    }

    /// Explicitly detach a column before direct mutable slice access (e.g. `fieldSliceF32`).
    pub fn prepareColumnWrite(self: *SnapshotRing, world: *DynamicEcsWorld, chunk: *DynamicChunk, col_idx: usize) RollbackError!void {
        if (self.valid_count == 0) return;
        self.attach(world);
        try onColWriteHook(self, world, chunk, col_idx);
    }

    /// Restore `world` bit-identically to the captured state at `tick`, discarding all newer snapshots.
    pub fn restore(self: *SnapshotRing, world: *DynamicEcsWorld, tick: u64) RollbackError!void {
        if (self.valid_count == 0) return error.NoActiveSnapshot;
        const target_off = self.findOffsetFromHead(tick) orelse return error.SnapshotNotFound;
        const target_idx = (self.head_idx + self.capacity - target_off) % self.capacity;
        if (self.slots[target_idx].schema_epoch != world.schema_epoch) return error.SchemaChangedSinceSnapshot;

        // Pre-validate borrows and schema compatibility ONLY on affected dirty chunks/columns (O(dirty)).
        var check_off: usize = 0;
        while (check_off <= target_off) : (check_off += 1) {
            const idx = (self.head_idx + self.capacity - check_off) % self.capacity;
            const slot = &self.slots[idx];
            for (slot.col_undos.items) |u| {
                const col = &u.chunk.columns[u.col_idx];
                if (col.isBorrowed()) return error.ActiveBorrow;
                if (col.comp_id != u.comp_id or
                    col.stride != u.stride or
                    col.field_specs.ptr != u.field_specs_ptr or
                    col.field_specs.len != u.field_specs_len)
                {
                    return error.SchemaChangedSinceSnapshot;
                }
            }
            for (slot.chunk_undos.items) |cu| {
                if (cu.chunk.hasActiveBorrows()) return error.ActiveBorrow;
            }
            for (slot.arch_count_undos.items) |au| {
                if (au.arch_idx < world.archetypes.items.len) {
                    const arch = &world.archetypes.items[au.arch_idx];
                    if (au.prev_chunk_count < arch.chunks.items.len) {
                        for (arch.chunks.items[au.prev_chunk_count..]) |c| {
                            if (c.hasActiveBorrows()) return error.ActiveBorrow;
                        }
                    }
                }
            }
            if (slot.prev_arch_count < world.archetypes.items.len) {
                for (world.archetypes.items[slot.prev_arch_count..]) |*arch| {
                    for (arch.chunks.items) |c| {
                        if (c.hasActiveBorrows()) return error.ActiveBorrow;
                    }
                }
            }
        }

        // Unwind from newest slot down to target slot inclusive.
        var off: usize = 0;
        while (off <= target_off) : (off += 1) {
            const idx = (self.head_idx + self.capacity - off) % self.capacity;
            const slot = &self.slots[idx];
            unwindSlot(world, slot);
            if (off < target_off) {
                slot.clearUndos(self.allocator);
                slot.valid = false;
            }
        }

        const target_slot = &self.slots[target_idx];

        // Restore CoW spatial index snapshot (SpatialGrid2D/3D + StaticBVH) if captured at target_slot.
        if (target_slot.spatial_snap) |sp| {
            if (world.spatial_cow_hook) |sh| sh.restore_fn(sh.ctx, sp);
        }

        // Restore global world counters from target snapshot.
        world.live_count = target_slot.live_count;
        world.records.items.len = target_slot.records_len;
        world.change_tick = target_slot.change_tick;
        world.next_chunk_id = target_slot.next_chunk_id;
        world.structure_epoch = target_slot.structure_epoch;
        if (target_slot.free_indices_snap) |fs| {
            world.free_indices.clearRetainingCapacity();
            world.free_indices.appendSlice(world.allocator, fs) catch return error.OutOfMemory;
        }
        const saved_sp = target_slot.spatial_snap;
        const saved_sp_ctx = target_slot.spatial_hook_ctx;
        const saved_sp_rel = target_slot.spatial_release_fn;
        target_slot.spatial_snap = null;
        target_slot.spatial_hook_ctx = null;
        target_slot.spatial_release_fn = null;
        target_slot.clearUndos(self.allocator);
        target_slot.spatial_snap = saved_sp;
        target_slot.spatial_hook_ctx = saved_sp_ctx;
        target_slot.spatial_release_fn = saved_sp_rel;

        // Advance active_epoch & timeline_gen so subsequent writes re-log cleanly into target_slot (O(1)!).
        self.active_epoch +%= 1;
        if (self.active_epoch == 0) self.active_epoch = 1;
        self.timeline_gen +%= 1;
        target_slot.epoch = self.active_epoch;
        self.head_idx = target_idx;
        self.valid_count -= target_off;
        self.latest_tick = tick;
        self.has_latest_tick = true;
        self.stats.restores_completed += 1;
        self.attach(world);
    }

    fn unwindSlot(world: *DynamicEcsWorld, slot: *SnapshotSlot) void {
        // 1. Restore columns in reverse order.
        var ci = slot.col_undos.items.len;
        while (ci > 0) {
            ci -= 1;
            const u = &slot.col_undos.items[ci];
            const col = &u.chunk.columns[u.col_idx];
            if (u.owns_data and u.owns_field_buffers) {
                // Fast O(1) pointer swap for owned CoW buffers.
                const old_data = col.data;
                const old_fbufs = col.field_buffers;
                const old_owns_d = col.owns_data;
                const old_owns_f = col.owns_field_buffers;
                col.data = u.data;
                col.field_buffers = u.field_buffers;
                col.owns_data = true;
                col.owns_field_buffers = true;
                u.owns_data = false;
                u.owns_field_buffers = false;
                u.owns_field_buffer_headers = false;
                freeOwnedBuffers(u.buf_allocator, old_data, old_fbufs, old_owns_d, old_owns_f);
            } else {
                // Slab-backed snapshot: copy saved slab bytes back into live owned buffer (never re-aliases slab!).
                if (col.data.len > 0) @memcpy(col.data, u.data);
                for (u.field_buffers, 0..) |src_fb, fi| {
                    @memcpy(col.field_buffers[fi], src_fb);
                }
            }
            col.last_changed_tick = u.prev_last_changed_tick;
            col.cow_epoch = 0;
        }

        // 2. Restore chunk headers (`len`, `chunk_id`, `entities`).
        var chi = slot.chunk_undos.items.len;
        while (chi > 0) {
            chi -= 1;
            const cu = &slot.chunk_undos.items[chi];
            cu.chunk.len = cu.prev_len;
            cu.chunk.chunk_id = cu.prev_chunk_id;
            cu.chunk.cow_epoch = 0;
            if (cu.prev_len > 0) {
                @memcpy(cu.chunk.entities[0..cu.prev_len], cu.entities[0..cu.prev_len]);
            }
        }

        // 3. Restore archetype chunk counts (returning added chunks cleanly to `pooled_chunks`).
        var ai = slot.arch_count_undos.items.len;
        while (ai > 0) {
            ai -= 1;
            const au = &slot.arch_count_undos.items[ai];
            if (au.arch_idx < world.archetypes.items.len) {
                const arch = &world.archetypes.items[au.arch_idx];
                while (arch.chunks.items.len > au.prev_chunk_count) {
                    const extra = arch.chunks.pop().?;
                    extra.len = 0;
                    extra.cow_epoch = 0;
                    for (extra.columns) |*c| c.cow_epoch = 0;
                    arch.pooled_chunks.append(world.allocator, extra) catch {
                        // Fail-safe fallback: keep chunk in `chunks` with len == 0.
                        arch.chunks.appendAssumeCapacity(extra);
                        break;
                    };
                }
            }
        }

        // Zero any newly created archetypes beyond `slot.prev_arch_count`.
        if (slot.prev_arch_count < world.archetypes.items.len) {
            for (world.archetypes.items[slot.prev_arch_count..]) |*arch| {
                for (arch.chunks.items) |c| {
                    c.len = 0;
                    c.cow_epoch = 0;
                    for (c.columns) |*col| col.cow_epoch = 0;
                }
            }
        }

        // 4. Restore 4,096-entity directory pages.
        var di = slot.dir_page_undos.items.len;
        while (di > 0) {
            di -= 1;
            const du = &slot.dir_page_undos.items[di];
            const start = du.page_idx << DIR_PAGE_SHIFT;
            if (start < slot.records_len) {
                const end = @min(start + du.page.valid_count, slot.records_len);
                const count = end - start;
                for (0..count) |slot_i| {
                    world.records.items[start + slot_i] = du.page.entries[slot_i].toEntityRecord();
                }
            }
        }

        // 5. Restore free_indices if mutated in this slot.
        if (slot.free_indices_snap) |fs| {
            world.free_indices.clearRetainingCapacity();
            world.free_indices.appendSlice(world.allocator, fs) catch {};
        }
    }

    fn onColWriteHook(ctx: *anyopaque, world: *DynamicEcsWorld, chunk: *DynamicChunk, col_idx: usize) EcsError!void {
        const self: *SnapshotRing = @ptrCast(@alignCast(ctx));
        const slot = self.currentSlot() orelse return;
        const col = &chunk.columns[col_idx];
        if (col.cow_epoch == slot.epoch) return;
        if (col.isBorrowed()) return error.BorrowConflict;

        // Allocate owned 16B-aligned buffers using `world.allocator` so pooled/live ownership never mixes allocators.
        const cloned = try cloneColumnBuffersOwned(world.allocator, col);
        const was_slab = !col.owns_data or !col.owns_field_buffers;

        // Swap live column to owned 16B-aligned buffers (ZERO slab aliasing on subsequent writes!).
        const prev = col.swapBuffersAtomic(
            col.stride,
            cloned.data,
            col.field_specs,
            cloned.field_buffers,
            col.last_changed_tick,
        );
        col.cow_epoch = slot.epoch;

        slot.col_undos.append(self.allocator, .{
            .buf_allocator = world.allocator,
            .chunk = chunk,
            .col_idx = col_idx,
            .comp_id = col.comp_id,
            .stride = col.stride,
            .field_specs_ptr = col.field_specs.ptr,
            .field_specs_len = col.field_specs.len,
            .data = prev.data,
            .field_buffers = prev.field_buffers,
            .owns_data = prev.owns_data,
            .owns_field_buffers = prev.owns_field_buffers,
            .owns_field_buffer_headers = prev.field_buffers.len > 0,
            .prev_last_changed_tick = col.last_changed_tick,
            .prev_cow_epoch = 0,
        }) catch {
            // Undo buffer swap on OOM so caller never sees partial state.
            const rolled = col.swapBuffersAtomic(
                col.stride,
                prev.data,
                col.field_specs,
                prev.field_buffers,
                col.last_changed_tick,
            );
            col.owns_data = prev.owns_data;
            col.owns_field_buffers = prev.owns_field_buffers;
            col.cow_epoch = 0;
            freeOwnedBuffers(world.allocator, rolled.data, rolled.field_buffers, true, true);
            return error.OutOfMemory;
        };

        self.stats.col_cow_detaches += 1;
        if (was_slab) self.stats.slab_cow_detaches += 1;
    }

    fn onChunkWriteHook(ctx: *anyopaque, world: *DynamicEcsWorld, chunk: *DynamicChunk) EcsError!void {
        const self: *SnapshotRing = @ptrCast(@alignCast(ctx));
        const slot = self.currentSlot() orelse return;
        if (chunk.cow_epoch == slot.epoch) return;

        var saved = SavedChunkUndo{
            .chunk = chunk,
            .prev_len = chunk.len,
            .prev_chunk_id = chunk.chunk_id,
            .prev_cow_epoch = chunk.cow_epoch,
            .entities = undefined,
        };
        if (chunk.len > 0) @memcpy(saved.entities[0..chunk.len], chunk.entities[0..chunk.len]);
        slot.chunk_undos.append(self.allocator, saved) catch return error.OutOfMemory;
        chunk.cow_epoch = slot.epoch;
        self.stats.chunk_undos_saved += 1;
        _ = world;
    }

    fn onDirWriteHook(ctx: *anyopaque, world: *DynamicEcsWorld, entity_idx: u32) EcsError!void {
        const self: *SnapshotRing = @ptrCast(@alignCast(ctx));
        const slot = self.currentSlot() orelse return;
        const idx: usize = entity_idx;
        if (idx >= slot.records_len) return;

        const page_idx = idx >> DIR_PAGE_SHIFT;
        while (self.dir_page_epochs.items.len <= page_idx) {
            self.dir_page_epochs.append(self.allocator, 0) catch return error.OutOfMemory;
        }
        if (self.dir_page_epochs.items[page_idx] == slot.epoch) return;

        const start = page_idx << DIR_PAGE_SHIFT;
        const end = @min(start + DIR_PAGE_SIZE, slot.records_len);
        const page = try DirPage.create(self.allocator, slot.epoch);
        errdefer page.release(self.allocator);
        for (world.records.items[start..end], 0..) |rec, slot_i| {
            page.entries[slot_i] = CompactEntityRecord.fromEntityRecord(rec) catch return error.InvalidChunkState;
        }
        page.valid_count = @intCast(end - start);

        slot.dir_page_undos.append(self.allocator, .{
            .page_idx = page_idx,
            .page = page,
        }) catch return error.OutOfMemory;
        self.dir_page_epochs.items[page_idx] = slot.epoch;
        self.stats.dir_page_cow_copies += 1;
    }

    fn onStructureWriteHook(ctx: *anyopaque, world: *DynamicEcsWorld, arch_idx: usize, touch_free_list: bool) EcsError!void {
        const self: *SnapshotRing = @ptrCast(@alignCast(ctx));
        const slot = self.currentSlot() orelse return;

        if (touch_free_list and !slot.free_indices_saved) {
            const copy = self.allocator.dupe(u32, world.free_indices.items) catch return error.OutOfMemory;
            slot.free_indices_snap = copy;
            slot.free_indices_saved = true;
            self.free_list_saved_epoch = slot.epoch;
        }

        if (arch_idx < slot.prev_arch_count) {
            while (self.arch_saved_epochs.items.len <= arch_idx) {
                self.arch_saved_epochs.append(self.allocator, 0) catch return error.OutOfMemory;
            }
            if (self.arch_saved_epochs.items[arch_idx] != slot.epoch) {
                slot.arch_count_undos.append(self.allocator, .{
                    .arch_idx = arch_idx,
                    .prev_chunk_count = world.archetypes.items[arch_idx].chunks.items.len,
                }) catch return error.OutOfMemory;
                self.arch_saved_epochs.items[arch_idx] = slot.epoch;
            }
        }
    }
};

// ============================================================================
// Unit Tests & Microbenchmark
// ============================================================================
test "PagedEntityDirectory 4096-entity boundary crossing and CoW page isolation" {
    const allocator = std.testing.allocator;
    var dir = PagedEntityDirectory.init(allocator);
    defer dir.deinit();

    const indices = [_]usize{ 0, 4095, 4096, 8191, 8192 };
    for (indices, 0..) |idx, k| {
        try dir.set(idx, .{
            .generation = @intCast(k + 1),
            .arch_idx = @intCast(k),
            .chunk_idx = @intCast(k * 2),
            .row = @intCast(k % 64),
            .flags = 1,
        }, 1);
    }
    try std.testing.expectEqual(@as(usize, 3), dir.pageCount());

    var cloned = try dir.cloneCow();
    defer cloned.deinit();
    try std.testing.expectEqual(@as(u32, 2), dir.pageRefCount(0).?);
    try std.testing.expectEqual(@as(u32, 2), dir.pageRefCount(1).?);
    try std.testing.expectEqual(@as(u32, 2), dir.pageRefCount(2).?);
    try std.testing.expectEqual(dir.pagePtr(0).?, cloned.pagePtr(0).?);
    try std.testing.expectEqual(dir.pagePtr(1).?, cloned.pagePtr(1).?);
    try std.testing.expectEqual(dir.pagePtr(2).?, cloned.pagePtr(2).?);

    // Mutate only entity 4096 (page 1): page 0 and page 2 stay zero-copy shared!
    try cloned.set(4096, .{ .generation = 99, .arch_idx = 7, .chunk_idx = 3, .row = 5, .flags = 1 }, 2);
    try std.testing.expectEqual(@as(u64, 1), cloned.cow_split_count);
    try std.testing.expectEqual(@as(u32, 2), dir.pageRefCount(0).?);
    try std.testing.expectEqual(@as(u32, 1), dir.pageRefCount(1).?);
    try std.testing.expectEqual(@as(u32, 2), dir.pageRefCount(2).?);
    try std.testing.expectEqual(dir.pagePtr(0).?, cloned.pagePtr(0).?);
    try std.testing.expect(dir.pagePtr(1).? != cloned.pagePtr(1).?);
    try std.testing.expectEqual(dir.pagePtr(2).?, cloned.pagePtr(2).?);
    try std.testing.expectEqual(@as(u32, 3), dir.get(4096).?.generation);
    try std.testing.expectEqual(@as(u32, 99), cloned.get(4096).?.generation);
}

test "SnapshotRing super_slabs detachment, no aliasing, no double-free, and fixed_blob round-trip" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const pos_cid = try world.registerComponentSchema("Pos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const blob_cid = try world.registerComponentSchema("Payload", &.{
        .{ .name = "tag", .kind = .u32 },
        .{ .name = "data", .kind = .fixed_blob, .byte_size = 24, .align_bytes = 16 },
    });
    const mask = DynamicEcsWorld.maskFor(pos_cid) | DynamicEcsWorld.maskFor(blob_cid);

    var entities: [16]EntityHandle = undefined;
    for (0..entities.len) |i| {
        entities[i] = try world.spawn(mask);
        try world.setFieldF32(entities[i], pos_cid, 0, @floatFromInt(i * 10));
        try world.setFieldF32(entities[i], pos_cid, 1, @floatFromInt(i * 20));
        var payload: [24]u8 = @splat(0);
        for (0..24) |b| payload[b] = @intCast((i * 7 + b) & 0xFF);
        try world.setFieldU32(entities[i], blob_cid, 0, @intCast(i));
        try world.setFieldValue(entities[i], blob_cid, 1, .{ .fixed_blob = &payload });
    }

    // Confirm chunk columns start slab-backed (`owns_data == false`, `owns_field_buffers == false`).
    const chunk0 = world.archetypes.items[0].chunks.items[0];
    try std.testing.expect(!chunk0.columns[0].owns_data);
    try std.testing.expect(!chunk0.columns[0].owns_field_buffers);
    const slab_ptr_before = chunk0.columns[0].data.ptr;

    var ring = try SnapshotRing.init(allocator, DEFAULT_SNAPSHOT_RING_CAP);
    defer ring.deinitWithWorld(&world);

    const h0 = worldStateHash(&world);
    try ring.snapshot(&world, 1);

    // Mutate field -> MUST detach slab-backed column to owned 16B-aligned buffer!
    try world.setFieldF32(entities[0], pos_cid, 0, 9999.5);
    var mutated_blob: [24]u8 = @splat(0xEE);
    try world.setFieldValue(entities[0], blob_cid, 1, .{ .fixed_blob = &mutated_blob });
    try std.testing.expect(chunk0.columns[0].owns_data);
    try std.testing.expect(chunk0.columns[0].owns_field_buffers);
    try std.testing.expect(chunk0.columns[0].data.ptr != slab_ptr_before);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(chunk0.columns[0].field_buffers[0].ptr) % 16);
    try std.testing.expect(ring.snapshotStats().slab_cow_detaches >= 2);
    const h1 = worldStateHash(&world);
    try std.testing.expect(h0 != h1);

    try ring.snapshot(&world, 2);
    try world.setFieldF32(entities[0], pos_cid, 0, -42.0);
    const h2 = worldStateHash(&world);
    try std.testing.expect(h2 != h1);

    // Restore tick 2, then tick 1, verify exact bit-for-bit stateHash and owned columns intact.
    try ring.restore(&world, 2);
    try std.testing.expectEqual(h1, worldStateHash(&world));
    try std.testing.expectEqual(@as(f32, 9999.5), try world.getFieldF32(entities[0], pos_cid, 0));

    try ring.restore(&world, 1);
    try std.testing.expectEqual(h0, worldStateHash(&world));
    try std.testing.expectEqual(@as(f32, 0.0), try world.getFieldF32(entities[0], pos_cid, 0));
    try std.testing.expect(chunk0.columns[0].owns_data);
    try std.testing.expect(!ring.hasSnapshot(2));
}

test "SnapshotRing 64-frame wrap-around, structural spawn/despawn rollback, and compartment tokens" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const cid = try world.registerComponentSchema("State", &.{
        .{ .name = "v", .kind = .i32 },
        .{ .name = "f", .kind = .f32 },
    });
    const mask = DynamicEcsWorld.maskFor(cid);

    const e0 = try world.spawn(mask);
    try world.setFieldI32(e0, cid, 0, 100);

    var ring = try SnapshotRing.init(allocator, 64);
    defer ring.deinitWithWorld(&world);

    var hashes: [80]u64 = undefined;
    var tick: u64 = 1;
    while (tick <= 80) : (tick += 1) {
        try ring.snapshot(&world, tick);
        hashes[tick - 1] = worldStateHash(&world);
        if (tick < 45) {
            try world.setFieldI32(e0, cid, 0, @intCast(100 + tick));
            try world.setFieldF32(e0, cid, 1, @floatFromInt(tick));
        }
        if (tick % 10 == 0) {
            const tmp = try world.spawn(mask);
            try world.setFieldI32(tmp, cid, 0, @intCast(tick * 7));
        }
        if (tick == 45) {
            try world.despawn(e0);
        }
    }

    // Oldest ticks 1..16 were evicted on 64-frame wrap-around!
    try std.testing.expectEqual(@as(usize, 64), ring.activeSnapshotCount());
    try std.testing.expect(!ring.hasSnapshot(1));
    try std.testing.expect(!ring.hasSnapshot(16));
    try std.testing.expect(ring.hasSnapshot(17));
    try std.testing.expectError(error.SnapshotNotFound, ring.restore(&world, 16));

    // Restore across despawn back to tick 40!
    try ring.restore(&world, 40);
    try std.testing.expectEqual(hashes[39], worldStateHash(&world));
    try std.testing.expectEqual(@as(i32, 139), try world.getFieldI32(e0, cid, 0));

    // Restore to oldest retained tick 17!
    try ring.restore(&world, 17);
    try std.testing.expectEqual(hashes[16], worldStateHash(&world));
    try std.testing.expectEqual(@as(i32, 116), try world.getFieldI32(e0, cid, 0));

    // Verify NaN canonicalization in stateHash
    const nan_a: f32 = @bitCast(@as(u32, 0x7FC0_0001));
    const nan_b: f32 = @bitCast(@as(u32, 0x7FC0_0099));
    try world.setFieldF32(e0, cid, 1, nan_a);
    const ha = worldStateHash(&world);
    try world.setFieldF32(e0, cid, 1, nan_b);
    const hb = worldStateHash(&world);
    try std.testing.expectEqual(ha, hb);

    // Rollback token API for TsfgCompartment
    const tok_base = worldStateHash(&world);
    const tok = try ring.captureRollbackToken(&world);
    const bad_e = try world.spawn(mask);
    try world.setFieldI32(bad_e, cid, 0, -999);
    try std.testing.expect(worldStateHash(&world) != tok_base);
    try ring.rollbackToToken(&world, tok);
    try std.testing.expectEqual(tok_base, worldStateHash(&world));
    try std.testing.expectError(error.StaleEntity, world.getFieldI32(bad_e, cid, 0));

    // Verify non-monotonic tick rejected
    try std.testing.expectError(error.NonMonotonicTick, ring.snapshot(&world, tok.tick));
    // Verify repeated rollback to the same token works, and stale overwritten token is rejected
    const tok_next = try ring.captureRollbackToken(&world);
    try ring.rollbackToToken(&world, tok);
    try std.testing.expectEqual(tok_base, worldStateHash(&world));
    const tok_alt = try ring.captureRollbackToken(&world);
    try std.testing.expectError(error.InvalidRollbackToken, ring.rollbackToToken(&world, tok_next));
    try std.testing.expectEqual(tok_alt.tick, tok_next.tick);
    try std.testing.expectEqual(tok_base, world.stateHash());
}

test "SnapshotRing 8192-entity page-boundary spawn/despawn rollback" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const cid = try world.registerComponentSchema("Unit", &.{.{ .name = "hp", .kind = .i32 }});
    const mask = DynamicEcsWorld.maskFor(cid);

    var handles: [4100]EntityHandle = undefined;
    for (0..handles.len) |i| {
        handles[i] = try world.spawn(mask);
        try world.setFieldI32(handles[i], cid, 0, @intCast(i));
    }

    var ring = try SnapshotRing.init(allocator, 8);
    defer ring.deinitWithWorld(&world);

    const h_before = worldStateHash(&world);
    try ring.snapshot(&world, 1);

    // Touch boundary entities 0, 4095 (page 0) and 4096 (page 1), plus spawn beyond 4100.
    try world.setFieldI32(handles[0], cid, 0, 77777);
    try world.setFieldI32(handles[4096], cid, 0, 88888);
    try world.despawn(handles[4095]);
    try world.despawn(handles[4096]);
    const extra1 = try world.spawn(mask);
    const extra2 = try world.spawn(mask);
    const extra3 = try world.spawn(mask);
    try world.setFieldI32(extra1, cid, 0, 55555);
    try world.setFieldI32(extra2, cid, 0, 66666);
    try world.setFieldI32(extra3, cid, 0, 77778);
    try std.testing.expectEqual(@as(u64, 2), ring.snapshotStats().dir_page_cow_copies);

    try ring.restore(&world, 1);
    try std.testing.expectEqual(h_before, worldStateHash(&world));
    try std.testing.expectEqual(@as(i32, 0), try world.getFieldI32(handles[0], cid, 0));
    try std.testing.expectEqual(@as(i32, 4095), try world.getFieldI32(handles[4095], cid, 0));
    try std.testing.expectEqual(@as(i32, 4096), try world.getFieldI32(handles[4096], cid, 0));
    try std.testing.expectEqual(@as(i32, 4099), try world.getFieldI32(handles[4099], cid, 0));
    try std.testing.expectEqual(@as(usize, 4100), world.live_count);
}

test "SnapshotRing separate allocators, schema_epoch invalidation, tick overflow, tweak-tx CoW, and pooled zeroRow" {
    var world_gpa = std.heap.SafeAllocator.init(std.heap.page_allocator, .{ .canary = 0x574f524c });
    defer std.debug.assert(world_gpa.deinit() == 0);
    var ring_gpa = std.heap.SafeAllocator.init(std.heap.page_allocator, .{ .canary = 0x52494e47 });
    defer std.debug.assert(ring_gpa.deinit() == 0);

    var world = DynamicEcsWorld.init(world_gpa.allocator());
    defer world.deinit();

    // align_bytes > 16 rejected in registerComponentSchema.
    try std.testing.expectError(error.InvalidSchema, world.registerComponentSchema("TooAligned", &.{
        .{ .name = "blob", .kind = .fixed_blob, .byte_size = 32, .align_bytes = 32 },
    }));

    const cid = try world.registerComponentSchema("Stats", &.{
        .{ .name = "hp", .kind = .i32 },
        .{ .name = "speed", .kind = .f32 },
    });
    const mask = DynamicEcsWorld.maskFor(cid);
    const e0 = try world.spawn(mask);
    try world.setFieldI32(e0, cid, 0, 100);
    try world.setFieldF32(e0, cid, 1, 5.0);

    var ring = try SnapshotRing.init(ring_gpa.allocator(), 8);
    defer ring.deinitWithWorld(&world);

    const h0 = worldStateHash(&world);
    try ring.snapshot(&world, 1);

    // tweak-tx detaches CoW cleanly without self-conflict and restores exact snapshot state.
    try world.applyComponentTweaks(&.{
        .{ .entity = e0, .comp_id = cid, .field_index = 0, .value = .{ .int = 42 } },
        .{ .entity = e0, .comp_id = cid, .field_index = 1, .value = .{ .float = 9.5 } },
    });
    try std.testing.expectEqual(@as(i32, 42), try world.getFieldI32(e0, cid, 0));
    try ring.restore(&world, 1);
    try std.testing.expectEqual(h0, worldStateHash(&world));
    try std.testing.expectEqual(@as(i32, 100), try world.getFieldI32(e0, cid, 0));

    // Recycled pooled chunk zeroes row 0 (erasing stale 777) and resets col.cow_epoch.
    var fillers: [CHUNK_CAP]EntityHandle = undefined;
    for (0..fillers.len) |i| {
        fillers[i] = try world.spawn(mask);
        try world.setFieldI32(fillers[i], cid, 0, 777);
        try world.setFieldF32(fillers[i], cid, 1, 99.0);
    }
    try ring.restore(&world, 1);
    const arch = &world.archetypes.items[0];
    try std.testing.expect(arch.pooled_chunks.items.len > 0);
    // Refill chunk 0 (rows 1..CHUNK_CAP-1) so the next spawn actually pops the recycled pooled chunk.
    for (0..CHUNK_CAP - 1) |_| _ = try world.spawn(mask);
    const recycled = try world.spawn(mask);
    try std.testing.expectEqual(@as(usize, 2), arch.chunks.items.len);
    try std.testing.expectEqual(@as(i32, 0), try world.getFieldI32(recycled, cid, 0));
    try std.testing.expectEqual(@as(f32, 0.0), try world.getFieldF32(recycled, cid, 1));
    const rec_chunk = arch.chunks.items[world.records.items[recycled.index].chunk_idx];
    for (rec_chunk.columns) |col| try std.testing.expectEqual(@as(u64, 0), col.cow_epoch);

    // Schema registration and metadata strip bump schema_epoch -> restore fails closed.
    try ring.snapshot(&world, 2);
    _ = try world.registerComponent("ExtraTag", 4, 4);
    try std.testing.expectError(error.SchemaChangedSinceSnapshot, ring.restore(&world, 2));

    try ring.snapshot(&world, 3);
    try world.setComponentMetadataStripped(cid, true);
    try std.testing.expectError(error.SchemaChangedSinceSnapshot, ring.restore(&world, 3));

    // captureRollbackToken rejects u64 tick overflow instead of wrapping/panicking.
    try ring.snapshot(&world, std.math.maxInt(u64));
    try std.testing.expectError(error.InvalidSnapshotTick, ring.captureRollbackToken(&world));
}
