// SPDX-License-Identifier: MIT
//! Hierarchical ECS Replay Digests, Fixed-Capacity CoW `ReplayRing` (600-1,200 frames),
//! Compact Binary `.treplay` (`"TSFGREP1"`) Flight Recorder Codec, and Perfetto JSON Export.
//!
//! When `ReplayDigestMode == .none` (default production), recording performs zero digest
//! computation and zero steady-state allocations while delegating CoW snapshots to `SnapshotRing`.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");
const cow = @import("world-snapshot-cow.zig");
const profiler = @import("../tsfg-profiler.zig");

const EcsError = legacy.EcsError;
const DynamicEcsWorld = storage.DynamicEcsWorld;
const DynamicColumn = storage.DynamicColumn;
const StateHasher64 = cow.StateHasher64;

pub const TREPLAY_MAGIC: *const [8]u8 = "TSFGREP1";
pub const TREPLAY_VERSION: u32 = 1;
pub const TREPLAY_HEADER_SIZE: usize = 48;

pub const TREPLAY_FLAG_HAS_BASE_SNAPSHOT: u32 = 0x01;
pub const TREPLAY_FLAG_HAS_EVENTS: u32 = 0x02;
pub const TREPLAY_FLAG_HAS_DIGESTS: u32 = 0x04;
pub const TREPLAY_FLAG_HAS_FULL_HIERARCHY: u32 = 0x08;

pub const DEFAULT_REPLAY_RING_CAP: usize = 600;
pub const MAX_REPLAY_RING_CAP: usize = 1200;

const MAX_REPLAY_SECTION_BYTES: usize = 256 * 1024 * 1024;
const MAX_REPLAY_ITEMS: u32 = 16 * 1024 * 1024;
const MAX_NAME_LEN: u32 = 4096;

pub const writePerfettoJson = profiler.writePerfettoJson;

pub const ReplayDigestMode = enum(u8) {
    none = 0,
    frame_hash = 1,
    full_hierarchy = 2,

    pub fn fromU32(v: u32) ?ReplayDigestMode {
        return switch (v) {
            0 => .none,
            1 => .frame_hash,
            2 => .full_hierarchy,
            else => null,
        };
    }
};

pub const ReplayEventKind = enum(u16) {
    custom = 0,
    input = 1,
    host_call = 2,
    rng_seed = 3,
    spawn = 4,
    despawn = 5,

    pub fn fromU16(v: u16) ?ReplayEventKind {
        return switch (v) {
            0 => .custom,
            1 => .input,
            2 => .host_call,
            3 => .rng_seed,
            4 => .spawn,
            5 => .despawn,
            else => null,
        };
    }
};

pub const ReplayError = cow.RollbackError || error{
    InvalidMagic,
    UnsupportedVersion,
    CorruptReplay,
    Overflow,
    NonMonotonicFrame,
    FrameNotFound,
};

pub const TReplayHeader = extern struct {
    magic: [8]u8 = TREPLAY_MAGIC.*,
    version: u32 = TREPLAY_VERSION,
    flags: u32 = 0,
    start_frame: u32 = 0,
    frame_count: u32 = 0,
    world_seed: u64 = 0,
    base_snapshot_len: u32 = 0,
    events_len: u32 = 0,
    digests_len: u32 = 0,
    reserved: u32 = 0,
};

comptime {
    if (@sizeOf(TReplayHeader) != TREPLAY_HEADER_SIZE) {
        @compileError("TReplayHeader must be exactly 48 bytes");
    }
}

pub const ReplayEventInput = struct {
    event_kind: ReplayEventKind = .input,
    key_or_id: u64 = 0,
    raw_bytes: []const u8 = &.{},
};

pub const ReplayEvent = struct {
    frame_idx: u32,
    event_kind: ReplayEventKind = .input,
    key_or_id: u64 = 0,
    raw_bytes: []u8 = &.{},

    fn deinit(self: *ReplayEvent, alloc: std.mem.Allocator) void {
        if (self.raw_bytes.len > 0) alloc.free(self.raw_bytes);
        self.raw_bytes = &.{};
    }
};

fn deinitSlice(comptime T: type, alloc: std.mem.Allocator, items: []T) void {
    for (items) |*item| item.deinit(alloc);
    if (items.len > 0) alloc.free(items);
}

fn cloneSlice(comptime T: type, alloc: std.mem.Allocator, src: []const T) ReplayError![]T {
    if (src.len == 0) return &.{};
    const dst = alloc.alloc(T, src.len) catch return error.OutOfMemory;
    var built: usize = 0;
    errdefer {
        for (0..built) |i| dst[i].deinit(alloc);
        alloc.free(dst);
    }
    for (src, 0..) |*item, i| {
        dst[i] = try item.clone(alloc);
        built += 1;
    }
    return dst;
}

pub const EntityFieldDigest = struct {
    entity_index: u32,
    entity_generation: u32,
    field_name: []u8,
    field_offset: u32,
    field_size: u32,
    raw_bytes: []u8,

    fn deinit(self: *EntityFieldDigest, alloc: std.mem.Allocator) void {
        if (self.field_name.len > 0) alloc.free(self.field_name);
        if (self.raw_bytes.len > 0) alloc.free(self.raw_bytes);
    }

    fn clone(self: *const EntityFieldDigest, alloc: std.mem.Allocator) ReplayError!EntityFieldDigest {
        const name = alloc.dupe(u8, self.field_name) catch return error.OutOfMemory;
        errdefer if (name.len > 0) alloc.free(name);
        const bytes = alloc.dupe(u8, self.raw_bytes) catch return error.OutOfMemory;
        return .{
            .entity_index = self.entity_index,
            .entity_generation = self.entity_generation,
            .field_name = name,
            .field_offset = self.field_offset,
            .field_size = self.field_size,
            .raw_bytes = bytes,
        };
    }
};

pub const ColumnDigest = struct {
    archetype_id: u32,
    comp_id: u32,
    comp_name: []u8,
    column_hash: u64,
    entity_fields: []EntityFieldDigest = &.{},

    fn deinit(self: *ColumnDigest, alloc: std.mem.Allocator) void {
        deinitSlice(EntityFieldDigest, alloc, self.entity_fields);
        if (self.comp_name.len > 0) alloc.free(self.comp_name);
    }

    fn clone(self: *const ColumnDigest, alloc: std.mem.Allocator) ReplayError!ColumnDigest {
        const cname = alloc.dupe(u8, self.comp_name) catch return error.OutOfMemory;
        errdefer if (cname.len > 0) alloc.free(cname);
        const efs = try cloneSlice(EntityFieldDigest, alloc, self.entity_fields);
        return .{ .archetype_id = self.archetype_id, .comp_id = self.comp_id, .comp_name = cname, .column_hash = self.column_hash, .entity_fields = efs };
    }
};

pub const SystemDigest = struct {
    name: []u8,
    system_hash: u64,
    columns: []ColumnDigest = &.{},

    fn deinit(self: *SystemDigest, alloc: std.mem.Allocator) void {
        deinitSlice(ColumnDigest, alloc, self.columns);
        if (self.name.len > 0) alloc.free(self.name);
    }

    fn clone(self: *const SystemDigest, alloc: std.mem.Allocator) ReplayError!SystemDigest {
        const name = alloc.dupe(u8, self.name) catch return error.OutOfMemory;
        errdefer if (name.len > 0) alloc.free(name);
        return .{ .name = name, .system_hash = self.system_hash, .columns = try cloneSlice(ColumnDigest, alloc, self.columns) };
    }
};

pub const StageDigest = struct {
    name: []u8,
    stage_hash: u64,
    systems: []SystemDigest = &.{},

    fn deinit(self: *StageDigest, alloc: std.mem.Allocator) void {
        deinitSlice(SystemDigest, alloc, self.systems);
        if (self.name.len > 0) alloc.free(self.name);
    }

    fn clone(self: *const StageDigest, alloc: std.mem.Allocator) ReplayError!StageDigest {
        const name = alloc.dupe(u8, self.name) catch return error.OutOfMemory;
        errdefer if (name.len > 0) alloc.free(name);
        return .{ .name = name, .stage_hash = self.stage_hash, .systems = try cloneSlice(SystemDigest, alloc, self.systems) };
    }
};

pub const FrameDigest = struct {
    frame_idx: u32,
    frame_hash: u64,
    stages: []StageDigest = &.{},

    pub fn deinit(self: *FrameDigest, alloc: std.mem.Allocator) void {
        deinitSlice(StageDigest, alloc, self.stages);
        self.stages = &.{};
    }

    pub fn clone(self: *const FrameDigest, alloc: std.mem.Allocator) ReplayError!FrameDigest {
        return .{ .frame_idx = self.frame_idx, .frame_hash = self.frame_hash, .stages = try cloneSlice(StageDigest, alloc, self.stages) };
    }
};

pub const SystemCaptureSpec = struct {
    name: []const u8,
    comp_ids: []const u32,
};

pub const StageCaptureSpec = struct {
    name: []const u8,
    systems: []const SystemCaptureSpec,
};

pub const DigestDivergence = struct {
    frame_idx: u32,
    frame_hash_a: u64,
    frame_hash_b: u64,
    stage_name: []const u8 = "",
    system_name: []const u8 = "",
    archetype_id: u32 = 0,
    comp_id: u32 = 0,
    comp_name: []const u8 = "",
    entity_index: u32 = 0,
    entity_generation: u32 = 0,
    field_name: []const u8 = "",
    field_offset: u32 = 0,
    field_size: u32 = 0,
    value_a: []const u8 = &.{},
    value_b: []const u8 = &.{},
    first_diff_bit: ?u32 = null,
};

pub const ReplayTrace = struct {
    allocator: std.mem.Allocator,
    flags: u32 = 0,
    start_frame: u32 = 0,
    frame_count: u32 = 0,
    world_seed: u64 = 0,
    digest_mode: ReplayDigestMode = .none,
    base_snapshot: []u8 = &.{},
    events: []ReplayEvent = &.{},
    digests: []FrameDigest = &.{},

    pub fn deinit(self: *ReplayTrace) void {
        if (self.base_snapshot.len > 0) self.allocator.free(self.base_snapshot);
        deinitSlice(ReplayEvent, self.allocator, self.events);
        deinitSlice(FrameDigest, self.allocator, self.digests);
        self.* = undefined;
    }

    /// Reconstruct a fresh `DynamicEcsWorld` from the embedded `"TSFGDECS"` base snapshot.
    pub fn restoreBaseSnapshot(self: *const ReplayTrace, alloc: std.mem.Allocator) EcsError!DynamicEcsWorld {
        return DynamicEcsWorld.deserialize(alloc, self.base_snapshot);
    }
};

// ============================================================================
// Hierarchical Digest Capture
// ============================================================================
fn hashFieldRawBytes(h: *StateHasher64, kind: storage.ComponentFieldKind, raw: []const u8) void {
    switch (kind) {
        .f32 => {
            const bits = std.mem.readInt(u32, raw[0..4], .little);
            h.updateU32(cow.canonicalizeF32Bits(bits));
        },
        .f64 => {
            const bits = std.mem.readInt(u64, raw[0..8], .little);
            h.updateU64(cow.canonicalizeF64Bits(bits));
        },
        else => h.updateBytes(raw),
    }
}

fn findColumnInChunk(col_list: []const DynamicColumn, comp_id: u32) ?*const DynamicColumn {
    for (col_list) |*c| {
        if (c.comp_id == comp_id) return c;
    }
    return null;
}

/// Capture a deterministic column hash and optional per-entity/per-field snapshots
/// for a single `(archetype_id, comp_id)` column in ascending entity order.
pub fn captureColumnDigest(
    alloc: std.mem.Allocator,
    world: *const DynamicEcsWorld,
    arch_idx: usize,
    comp_id: u32,
    include_entity_fields: bool,
) ReplayError!ColumnDigest {
    if (arch_idx >= world.archetypes.items.len or comp_id >= world.schemas.items.len) {
        return error.InvalidSchema;
    }
    const schema = &world.schemas.items[comp_id];
    const arch = &world.archetypes.items[arch_idx];
    const arch_mask = arch.mask;
    const comp_mask = DynamicEcsWorld.maskFor(comp_id);
    if ((arch_mask & comp_mask) == 0) return error.InvalidSchema;

    const cname = alloc.dupe(u8, schema.name) catch return error.OutOfMemory;
    errdefer alloc.free(cname);

    var h = StateHasher64{};
    h.updateU32(@intCast(arch_idx));
    h.updateU32(comp_id);

    var fields_out: std.ArrayList(EntityFieldDigest) = .empty;
    errdefer {
        for (fields_out.items) |*ef| ef.deinit(alloc);
        fields_out.deinit(alloc);
    }

    for (world.records.items, 0..) |rec, entity_idx| {
        if (!rec.alive or rec.arch_idx != arch_idx) continue;
        const chunk = arch.chunks.items[rec.chunk_idx];
        const col = findColumnInChunk(chunk.columns, comp_id) orelse continue;
        h.updateU32(@intCast(entity_idx));
        h.updateU32(rec.generation);

        if (col.field_specs.len > 0) {
            for (col.field_specs, 0..) |f, fi| {
                const fsz = f.fieldByteSize();
                const foff = rec.row * f.fieldColStride();
                const raw = col.field_buffers[fi][foff .. foff + fsz];
                hashFieldRawBytes(&h, f.kind, raw);
                if (include_entity_fields) {
                    const fn_dup = alloc.dupe(u8, f.name) catch return error.OutOfMemory;
                    errdefer alloc.free(fn_dup);
                    const raw_dup = alloc.dupe(u8, raw) catch return error.OutOfMemory;
                    errdefer alloc.free(raw_dup);
                    fields_out.append(alloc, .{
                        .entity_index = @intCast(entity_idx),
                        .entity_generation = rec.generation,
                        .field_name = fn_dup,
                        .field_offset = @intCast(f.offset),
                        .field_size = @intCast(fsz),
                        .raw_bytes = raw_dup,
                    }) catch return error.OutOfMemory;
                }
            }
        } else {
            const off = rec.row * col.stride;
            const raw = col.data[off .. off + col.stride];
            h.updateBytes(raw);
            if (include_entity_fields) {
                const fn_dup = alloc.dupe(u8, "<raw>") catch return error.OutOfMemory;
                errdefer alloc.free(fn_dup);
                const raw_dup = alloc.dupe(u8, raw) catch return error.OutOfMemory;
                errdefer alloc.free(raw_dup);
                fields_out.append(alloc, .{
                    .entity_index = @intCast(entity_idx),
                    .entity_generation = rec.generation,
                    .field_name = fn_dup,
                    .field_offset = 0,
                    .field_size = @intCast(col.stride),
                    .raw_bytes = raw_dup,
                }) catch return error.OutOfMemory;
            }
        }
    }

    const ef_slice = if (include_entity_fields)
        fields_out.toOwnedSlice(alloc) catch return error.OutOfMemory
    else
        @as([]EntityFieldDigest, &.{});
    return .{
        .archetype_id = @intCast(arch_idx),
        .comp_id = comp_id,
        .comp_name = cname,
        .column_hash = h.finish(),
        .entity_fields = ef_slice,
    };
}

pub fn captureSystemDigest(
    alloc: std.mem.Allocator,
    world: *const DynamicEcsWorld,
    sys_name: []const u8,
    comp_ids: []const u32,
    include_entity_fields: bool,
) ReplayError!SystemDigest {
    const name_dup = alloc.dupe(u8, sys_name) catch return error.OutOfMemory;
    errdefer alloc.free(name_dup);

    var cols: std.ArrayList(ColumnDigest) = .empty;
    errdefer {
        for (cols.items) |*c| c.deinit(alloc);
        cols.deinit(alloc);
    }

    var sh = StateHasher64{};
    sh.updateBytes(sys_name);
    for (world.archetypes.items, 0..) |*arch, arch_idx| {
        if (arch.chunks.items.len == 0) continue;
        for (comp_ids) |cid| {
            if (cid >= world.schemas.items.len) continue;
            if ((arch.mask & DynamicEcsWorld.maskFor(cid)) == 0) continue;
            var cd = try captureColumnDigest(alloc, world, arch_idx, cid, include_entity_fields);
            errdefer cd.deinit(alloc);
            sh.updateU32(cd.archetype_id);
            sh.updateU32(cd.comp_id);
            sh.updateU64(cd.column_hash);
            cols.append(alloc, cd) catch return error.OutOfMemory;
        }
    }

    return .{
        .name = name_dup,
        .system_hash = sh.finish(),
        .columns = cols.toOwnedSlice(alloc) catch return error.OutOfMemory,
    };
}

/// Capture an opt-in per-frame digest. Returns `null` with zero allocation when `mode == .none`.
pub fn captureFrameDigest(
    alloc: std.mem.Allocator,
    world: *const DynamicEcsWorld,
    frame_idx: u32,
    mode: ReplayDigestMode,
    stage_specs: []const StageCaptureSpec,
) ReplayError!?FrameDigest {
    if (mode == .none) return null;
    const fhash = world.stateHash();
    if (mode == .frame_hash) {
        return .{ .frame_idx = frame_idx, .frame_hash = fhash, .stages = &.{} };
    }

    var stages: std.ArrayList(StageDigest) = .empty;
    errdefer {
        for (stages.items) |*st| st.deinit(alloc);
        stages.deinit(alloc);
    }

    if (stage_specs.len > 0) {
        for (stage_specs) |spec| {
            const st_name = alloc.dupe(u8, spec.name) catch return error.OutOfMemory;
            errdefer alloc.free(st_name);
            var syss: std.ArrayList(SystemDigest) = .empty;
            errdefer {
                for (syss.items) |*s| s.deinit(alloc);
                syss.deinit(alloc);
            }
            var sth = StateHasher64{};
            sth.updateBytes(spec.name);
            for (spec.systems) |ss| {
                var sd = try captureSystemDigest(alloc, world, ss.name, ss.comp_ids, true);
                errdefer sd.deinit(alloc);
                sth.updateU64(sd.system_hash);
                syss.append(alloc, sd) catch return error.OutOfMemory;
            }
            stages.append(alloc, .{
                .name = st_name,
                .stage_hash = sth.finish(),
                .systems = syss.toOwnedSlice(alloc) catch return error.OutOfMemory,
            }) catch return error.OutOfMemory;
        }
    } else {
        // Default single stage covering all registered components across all non-empty archetypes.
        var all_cids: [64]u32 = undefined;
        const n_cids = @min(world.schemas.items.len, 64);
        for (0..n_cids) |i| all_cids[i] = @intCast(i);
        const st_name = alloc.dupe(u8, "Update") catch return error.OutOfMemory;
        errdefer alloc.free(st_name);
        var sd = try captureSystemDigest(alloc, world, "world", all_cids[0..n_cids], true);
        errdefer sd.deinit(alloc);
        const sth = StateHasher64.mix64(sd.system_hash ^ 0x5570_6461_7465_0001);
        const syss = alloc.alloc(SystemDigest, 1) catch return error.OutOfMemory;
        syss[0] = sd;
        stages.append(alloc, .{ .name = st_name, .stage_hash = sth, .systems = syss }) catch {
            syss[0].deinit(alloc);
            alloc.free(syss);
            return error.OutOfMemory;
        };
    }

    return .{
        .frame_idx = frame_idx,
        .frame_hash = fhash,
        .stages = stages.toOwnedSlice(alloc) catch return error.OutOfMemory,
    };
}

fn findFirstDiffBit(a: []const u8, b: []const u8) ?u32 {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        const x = a[i] ^ b[i];
        if (x != 0) return @intCast(i * 8 + @ctz(x));
    }
    if (a.len != b.len) return @intCast(n * 8);
    return null;
}

/// Compare two hierarchical `FrameDigest`s and report the exact first divergent field & bit.
pub fn findFirstDivergentField(a: *const FrameDigest, b: *const FrameDigest) ?DigestDivergence {
    if (a.frame_hash == b.frame_hash) return null;
    var out = DigestDivergence{
        .frame_idx = a.frame_idx,
        .frame_hash_a = a.frame_hash,
        .frame_hash_b = b.frame_hash,
    };
    const ns = @min(a.stages.len, b.stages.len);
    for (0..ns) |si| {
        const sa = &a.stages[si];
        const sb = &b.stages[si];
        if (sa.stage_hash == sb.stage_hash and std.mem.eql(u8, sa.name, sb.name)) continue;
        out.stage_name = sa.name;
        const ny = @min(sa.systems.len, sb.systems.len);
        for (0..ny) |yi| {
            const ya = &sa.systems[yi];
            const yb = &sb.systems[yi];
            if (ya.system_hash == yb.system_hash and std.mem.eql(u8, ya.name, yb.name)) continue;
            out.system_name = ya.name;
            const nc = @min(ya.columns.len, yb.columns.len);
            for (0..nc) |ci| {
                const ca = &ya.columns[ci];
                const cb = &yb.columns[ci];
                if (ca.column_hash == cb.column_hash) continue;
                out.archetype_id = ca.archetype_id;
                out.comp_id = ca.comp_id;
                out.comp_name = ca.comp_name;
                const ne = @min(ca.entity_fields.len, cb.entity_fields.len);
                for (0..ne) |ei| {
                    const ea = &ca.entity_fields[ei];
                    const eb = &cb.entity_fields[ei];
                    if (ea.entity_index == eb.entity_index and
                        ea.entity_generation == eb.entity_generation and
                        std.mem.eql(u8, ea.field_name, eb.field_name) and
                        std.mem.eql(u8, ea.raw_bytes, eb.raw_bytes))
                    {
                        continue;
                    }
                    out.entity_index = ea.entity_index;
                    out.entity_generation = ea.entity_generation;
                    out.field_name = ea.field_name;
                    out.field_offset = ea.field_offset;
                    out.field_size = ea.field_size;
                    out.value_a = ea.raw_bytes;
                    out.value_b = eb.raw_bytes;
                    out.first_diff_bit = findFirstDiffBit(ea.raw_bytes, eb.raw_bytes);
                    return out;
                }
                return out;
            }
            return out;
        }
        return out;
    }
    return out;
}

// ============================================================================
// Binary `.treplay` ("TSFGREP1") Codec
// ============================================================================
fn appendIntLE(alloc: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) ReplayError!void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    out.appendSlice(alloc, &buf) catch return error.OutOfMemory;
}

fn appendLenBytes(alloc: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) ReplayError!void {
    if (bytes.len > std.math.maxInt(u32)) return error.Overflow;
    try appendIntLE(alloc, out, u32, @intCast(bytes.len));
    if (bytes.len > 0) out.appendSlice(alloc, bytes) catch return error.OutOfMemory;
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *Reader, n: usize) ReplayError![]const u8 {
        if (n > self.bytes.len - self.pos) return error.CorruptReplay;
        const s = self.bytes[self.pos..][0..n];
        self.pos += n;
        return s;
    }

    fn readInt(self: *Reader, comptime T: type) ReplayError!T {
        const s = try self.take(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }

    fn readName(self: *Reader, alloc: std.mem.Allocator) ReplayError![]u8 {
        const len = try self.readInt(u32);
        if (len > MAX_NAME_LEN) return error.CorruptReplay;
        const raw = try self.take(len);
        return alloc.dupe(u8, raw) catch return error.OutOfMemory;
    }

    fn readBlob(self: *Reader, alloc: std.mem.Allocator) ReplayError![]u8 {
        const len = try self.readInt(u32);
        if (len > MAX_REPLAY_SECTION_BYTES) return error.CorruptReplay;
        const raw = try self.take(len);
        return alloc.dupe(u8, raw) catch return error.OutOfMemory;
    }
};

fn encodeEventsSection(alloc: std.mem.Allocator, events: []const ReplayEvent) ReplayError![]u8 {
    if (events.len == 0) return &.{};
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendIntLE(alloc, &out, u32, @intCast(events.len));
    for (events) |ev| {
        try appendIntLE(alloc, &out, u32, ev.frame_idx);
        try appendIntLE(alloc, &out, u16, @intFromEnum(ev.event_kind));
        try appendIntLE(alloc, &out, u16, 0);
        try appendIntLE(alloc, &out, u64, ev.key_or_id);
        try appendLenBytes(alloc, &out, ev.raw_bytes);
    }
    return out.toOwnedSlice(alloc) catch return error.OutOfMemory;
}

fn encodeDigestsSection(alloc: std.mem.Allocator, mode: ReplayDigestMode, digests: []const FrameDigest) ReplayError![]u8 {
    if (digests.len == 0 and mode == .none) return &.{};
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendIntLE(alloc, &out, u8, @intFromEnum(mode));
    out.appendSlice(alloc, &.{ 0, 0, 0 }) catch return error.OutOfMemory;
    try appendIntLE(alloc, &out, u32, @intCast(digests.len));
    for (digests) |fd| {
        try appendIntLE(alloc, &out, u32, fd.frame_idx);
        try appendIntLE(alloc, &out, u32, @intCast(fd.stages.len));
        try appendIntLE(alloc, &out, u64, fd.frame_hash);
        for (fd.stages) |st| {
            try appendLenBytes(alloc, &out, st.name);
            try appendIntLE(alloc, &out, u32, @intCast(st.systems.len));
            try appendIntLE(alloc, &out, u64, st.stage_hash);
            for (st.systems) |sy| {
                try appendLenBytes(alloc, &out, sy.name);
                try appendIntLE(alloc, &out, u32, @intCast(sy.columns.len));
                try appendIntLE(alloc, &out, u64, sy.system_hash);
                for (sy.columns) |col| {
                    try appendIntLE(alloc, &out, u32, col.archetype_id);
                    try appendIntLE(alloc, &out, u32, col.comp_id);
                    try appendLenBytes(alloc, &out, col.comp_name);
                    try appendIntLE(alloc, &out, u64, col.column_hash);
                    try appendIntLE(alloc, &out, u32, @intCast(col.entity_fields.len));
                    for (col.entity_fields) |ef| {
                        try appendIntLE(alloc, &out, u32, ef.entity_index);
                        try appendIntLE(alloc, &out, u32, ef.entity_generation);
                        try appendLenBytes(alloc, &out, ef.field_name);
                        try appendIntLE(alloc, &out, u32, ef.field_offset);
                        try appendLenBytes(alloc, &out, ef.raw_bytes);
                    }
                }
            }
        }
    }
    return out.toOwnedSlice(alloc) catch return error.OutOfMemory;
}

/// Encode a `ReplayTrace` into the compact binary `.treplay` (`"TSFGREP1"`) format.
pub fn encodeTReplay(alloc: std.mem.Allocator, rec: *const ReplayTrace) ReplayError![]u8 {
    if (rec.base_snapshot.len > MAX_REPLAY_SECTION_BYTES) return error.Overflow;
    const events_buf = try encodeEventsSection(alloc, rec.events);
    defer if (events_buf.len > 0) alloc.free(events_buf);
    const digests_buf = try encodeDigestsSection(alloc, rec.digest_mode, rec.digests);
    defer if (digests_buf.len > 0) alloc.free(digests_buf);
    if (events_buf.len > MAX_REPLAY_SECTION_BYTES or digests_buf.len > MAX_REPLAY_SECTION_BYTES) {
        return error.Overflow;
    }

    var flags: u32 = rec.flags;
    if (rec.base_snapshot.len > 0) flags |= TREPLAY_FLAG_HAS_BASE_SNAPSHOT;
    if (events_buf.len > 0) flags |= TREPLAY_FLAG_HAS_EVENTS;
    if (digests_buf.len > 0) flags |= TREPLAY_FLAG_HAS_DIGESTS;
    if (rec.digest_mode == .full_hierarchy) flags |= TREPLAY_FLAG_HAS_FULL_HIERARCHY;

    const total_len = TREPLAY_HEADER_SIZE + rec.base_snapshot.len + events_buf.len + digests_buf.len;
    var out = std.ArrayList(u8).initCapacity(alloc, total_len) catch return error.OutOfMemory;
    errdefer out.deinit(alloc);

    out.appendSliceAssumeCapacity(TREPLAY_MAGIC);
    try appendIntLE(alloc, &out, u32, TREPLAY_VERSION);
    try appendIntLE(alloc, &out, u32, flags);
    try appendIntLE(alloc, &out, u32, rec.start_frame);
    try appendIntLE(alloc, &out, u32, rec.frame_count);
    try appendIntLE(alloc, &out, u64, rec.world_seed);
    try appendIntLE(alloc, &out, u32, @intCast(rec.base_snapshot.len));
    try appendIntLE(alloc, &out, u32, @intCast(events_buf.len));
    try appendIntLE(alloc, &out, u32, @intCast(digests_buf.len));
    try appendIntLE(alloc, &out, u32, 0);
    out.appendSliceAssumeCapacity(rec.base_snapshot);
    out.appendSliceAssumeCapacity(events_buf);
    out.appendSliceAssumeCapacity(digests_buf);
    return out.toOwnedSlice(alloc) catch return error.OutOfMemory;
}

fn decodeSlice(comptime T: type, alloc: std.mem.Allocator, r: *Reader, count: u32, read_one: *const fn (std.mem.Allocator, *Reader) ReplayError!T) ReplayError![]T {
    if (count == 0) return &.{};
    if (count > MAX_REPLAY_ITEMS) return error.CorruptReplay;
    const out = alloc.alloc(T, count) catch return error.OutOfMemory;
    var built: usize = 0;
    errdefer {
        for (0..built) |i| out[i].deinit(alloc);
        alloc.free(out);
    }
    for (0..count) |i| {
        out[i] = try read_one(alloc, r);
        built += 1;
    }
    return out;
}

fn readOneEvent(alloc: std.mem.Allocator, r: *Reader) ReplayError!ReplayEvent {
    const frame_idx = try r.readInt(u32);
    const kind = ReplayEventKind.fromU16(try r.readInt(u16)) orelse return error.CorruptReplay;
    _ = try r.readInt(u16);
    const key_or_id = try r.readInt(u64);
    return .{ .frame_idx = frame_idx, .event_kind = kind, .key_or_id = key_or_id, .raw_bytes = try r.readBlob(alloc) };
}

fn decodeEventsSection(alloc: std.mem.Allocator, section: []const u8) ReplayError![]ReplayEvent {
    if (section.len == 0) return &.{};
    var r = Reader{ .bytes = section };
    const out = try decodeSlice(ReplayEvent, alloc, &r, try r.readInt(u32), &readOneEvent);
    errdefer deinitSlice(ReplayEvent, alloc, out);
    if (r.pos != r.bytes.len) return error.CorruptReplay;
    return out;
}

fn readOneEntityField(alloc: std.mem.Allocator, r: *Reader) ReplayError!EntityFieldDigest {
    const eidx = try r.readInt(u32);
    const egen = try r.readInt(u32);
    const fname = try r.readName(alloc);
    errdefer alloc.free(fname);
    const foff = try r.readInt(u32);
    const raw = try r.readBlob(alloc);
    return .{ .entity_index = eidx, .entity_generation = egen, .field_name = fname, .field_offset = foff, .field_size = @intCast(raw.len), .raw_bytes = raw };
}

fn readOneColumn(alloc: std.mem.Allocator, r: *Reader) ReplayError!ColumnDigest {
    const aid = try r.readInt(u32);
    const cid = try r.readInt(u32);
    const cname = try r.readName(alloc);
    errdefer alloc.free(cname);
    const chash = try r.readInt(u64);
    const efs = try decodeSlice(EntityFieldDigest, alloc, r, try r.readInt(u32), &readOneEntityField);
    return .{ .archetype_id = aid, .comp_id = cid, .comp_name = cname, .column_hash = chash, .entity_fields = efs };
}

fn readOneSystem(alloc: std.mem.Allocator, r: *Reader) ReplayError!SystemDigest {
    const name = try r.readName(alloc);
    errdefer alloc.free(name);
    const col_count = try r.readInt(u32);
    const shash = try r.readInt(u64);
    return .{ .name = name, .system_hash = shash, .columns = try decodeSlice(ColumnDigest, alloc, r, col_count, &readOneColumn) };
}

fn readOneStage(alloc: std.mem.Allocator, r: *Reader) ReplayError!StageDigest {
    const name = try r.readName(alloc);
    errdefer alloc.free(name);
    const sys_count = try r.readInt(u32);
    const sthash = try r.readInt(u64);
    return .{ .name = name, .stage_hash = sthash, .systems = try decodeSlice(SystemDigest, alloc, r, sys_count, &readOneSystem) };
}

fn readOneFrameDigest(alloc: std.mem.Allocator, r: *Reader) ReplayError!FrameDigest {
    const fidx = try r.readInt(u32);
    const st_count = try r.readInt(u32);
    const fhash = try r.readInt(u64);
    return .{ .frame_idx = fidx, .frame_hash = fhash, .stages = try decodeSlice(StageDigest, alloc, r, st_count, &readOneStage) };
}

fn decodeDigestsSection(alloc: std.mem.Allocator, section: []const u8) ReplayError!struct {
    mode: ReplayDigestMode,
    digests: []FrameDigest,
} {
    if (section.len == 0) return .{ .mode = .none, .digests = &.{} };
    var r = Reader{ .bytes = section };
    const mode = ReplayDigestMode.fromU32(try r.readInt(u8)) orelse return error.CorruptReplay;
    _ = try r.take(3);
    const out = try decodeSlice(FrameDigest, alloc, &r, try r.readInt(u32), &readOneFrameDigest);
    errdefer deinitSlice(FrameDigest, alloc, out);
    if (r.pos != r.bytes.len) return error.CorruptReplay;
    return .{ .mode = mode, .digests = out };
}

/// Strictly decode and validate a `.treplay` (`"TSFGREP1"`) binary archive.
pub fn decodeTReplay(alloc: std.mem.Allocator, bytes: []const u8) ReplayError!ReplayTrace {
    if (bytes.len < TREPLAY_HEADER_SIZE) return error.CorruptReplay;
    if (!std.mem.eql(u8, bytes[0..8], TREPLAY_MAGIC)) return error.InvalidMagic;
    const ver = std.mem.readInt(u32, bytes[8..12], .little);
    if (ver != TREPLAY_VERSION) return error.UnsupportedVersion;
    const flags = std.mem.readInt(u32, bytes[12..16], .little);
    const start_frame = std.mem.readInt(u32, bytes[16..20], .little);
    const frame_count = std.mem.readInt(u32, bytes[20..24], .little);
    const world_seed = std.mem.readInt(u64, bytes[24..32], .little);
    const base_len: usize = std.mem.readInt(u32, bytes[32..36], .little);
    const events_len: usize = std.mem.readInt(u32, bytes[36..40], .little);
    const digests_len: usize = std.mem.readInt(u32, bytes[40..44], .little);
    const reserved = std.mem.readInt(u32, bytes[44..48], .little);
    if (reserved != 0) return error.CorruptReplay;
    if (base_len > MAX_REPLAY_SECTION_BYTES or events_len > MAX_REPLAY_SECTION_BYTES or digests_len > MAX_REPLAY_SECTION_BYTES) {
        return error.CorruptReplay;
    }
    const expected = TREPLAY_HEADER_SIZE + base_len + events_len + digests_len;
    if (bytes.len != expected) return error.CorruptReplay;

    const base_slice = bytes[TREPLAY_HEADER_SIZE .. TREPLAY_HEADER_SIZE + base_len];
    const events_slice = bytes[TREPLAY_HEADER_SIZE + base_len .. TREPLAY_HEADER_SIZE + base_len + events_len];
    const digests_slice = bytes[TREPLAY_HEADER_SIZE + base_len + events_len .. expected];

    const base_dup = if (base_len > 0) alloc.dupe(u8, base_slice) catch return error.OutOfMemory else @as([]u8, &.{});
    errdefer if (base_dup.len > 0) alloc.free(base_dup);
    const events = try decodeEventsSection(alloc, events_slice);
    errdefer {
        for (events) |*ev| ev.deinit(alloc);
        if (events.len > 0) alloc.free(events);
    }
    const dec_dig = try decodeDigestsSection(alloc, digests_slice);

    return .{
        .allocator = alloc,
        .flags = flags,
        .start_frame = start_frame,
        .frame_count = frame_count,
        .world_seed = world_seed,
        .digest_mode = dec_dig.mode,
        .base_snapshot = base_dup,
        .events = events,
        .digests = dec_dig.digests,
    };
}

// ============================================================================
// Fixed-Capacity CoW `ReplayRing` (600-1,200 Frames, < 50 us/frame @ 100k)
// ============================================================================
const SlotEventMeta = struct {
    event_kind: ReplayEventKind,
    key_or_id: u64,
    byte_offset: u32,
    byte_len: u32,
};

const ReplaySlot = struct {
    valid: bool = false,
    frame_idx: u32 = 0,
    events: std.ArrayList(SlotEventMeta) = .empty,
    event_bytes: std.ArrayList(u8) = .empty,
    digest: ?FrameDigest = null,

    fn clear(self: *ReplaySlot, alloc: std.mem.Allocator) void {
        self.valid = false;
        self.frame_idx = 0;
        self.events.clearRetainingCapacity();
        self.event_bytes.clearRetainingCapacity();
        if (self.digest) |*fd| {
            fd.deinit(alloc);
            self.digest = null;
        }
    }

    fn deinit(self: *ReplaySlot, alloc: std.mem.Allocator) void {
        self.clear(alloc);
        self.events.deinit(alloc);
        self.event_bytes.deinit(alloc);
    }
};

const PendingEvent = struct {
    frame_idx: u32,
    event_kind: ReplayEventKind,
    key_or_id: u64,
    raw_bytes: []u8,

    fn deinit(self: *PendingEvent, alloc: std.mem.Allocator) void {
        if (self.raw_bytes.len > 0) alloc.free(self.raw_bytes);
    }
};

/// Bounded flight-recorder ring wrapping `cow.SnapshotRing`.
/// In default `digest_mode == .none`, `recordFrame()` runs in O(1) with zero allocations.
pub const ReplayRing = struct {
    allocator: std.mem.Allocator,
    snapshots: cow.SnapshotRing,
    slots: []ReplaySlot,
    capacity: usize,
    world_seed: u64 = 0,
    digest_mode: ReplayDigestMode = .none,
    base_snapshot: []u8 = &.{},
    pending_events: std.ArrayList(PendingEvent) = .empty,
    head_idx: usize = 0,
    valid_count: usize = 0,
    latest_frame: u32 = 0,
    has_latest_frame: bool = false,

    pub fn init(
        alloc: std.mem.Allocator,
        capacity: usize,
        world_seed: u64,
        digest_mode: ReplayDigestMode,
    ) ReplayError!ReplayRing {
        var snapshots = try cow.SnapshotRing.init(alloc, capacity);
        errdefer snapshots.deinit();
        const slots = alloc.alloc(ReplaySlot, capacity) catch return error.OutOfMemory;
        for (slots) |*s| s.* = .{};
        return .{
            .allocator = alloc,
            .snapshots = snapshots,
            .slots = slots,
            .capacity = capacity,
            .world_seed = world_seed,
            .digest_mode = digest_mode,
        };
    }

    pub fn deinit(self: *ReplayRing) void {
        if (self.base_snapshot.len > 0) self.allocator.free(self.base_snapshot);
        for (self.pending_events.items) |*pe| pe.deinit(self.allocator);
        self.pending_events.deinit(self.allocator);
        for (self.slots) |*s| s.deinit(self.allocator);
        self.allocator.free(self.slots);
        self.snapshots.deinit();
        self.* = undefined;
    }

    pub fn deinitWithWorld(self: *ReplayRing, world: *DynamicEcsWorld) void {
        self.snapshots.detach(world);
        self.deinit();
    }

    pub fn setDigestMode(self: *ReplayRing, mode: ReplayDigestMode) void {
        self.digest_mode = mode;
    }

    pub fn activeFrameCount(self: *const ReplayRing) usize {
        return self.valid_count;
    }

    pub fn captureBaseSnapshot(self: *ReplayRing, world: *const DynamicEcsWorld) EcsError!void {
        const snap = try world.serialize(self.allocator);
        if (self.base_snapshot.len > 0) self.allocator.free(self.base_snapshot);
        self.base_snapshot = snap;
    }

    fn findOffsetFromHead(self: *const ReplayRing, frame_idx: u32) ?usize {
        var off: usize = 0;
        while (off < self.valid_count) : (off += 1) {
            const idx = (self.head_idx + self.capacity - off) % self.capacity;
            if (self.slots[idx].valid and self.slots[idx].frame_idx == frame_idx) return off;
        }
        return null;
    }

    fn appendEventToSlot(self: *ReplayRing, slot: *ReplaySlot, ev: ReplayEventInput) ReplayError!void {
        if (ev.raw_bytes.len > std.math.maxInt(u32)) return error.Overflow;
        const off: u32 = @intCast(slot.event_bytes.items.len);
        if (ev.raw_bytes.len > 0) {
            slot.event_bytes.appendSlice(self.allocator, ev.raw_bytes) catch return error.OutOfMemory;
        }
        slot.events.append(self.allocator, .{
            .event_kind = ev.event_kind,
            .key_or_id = ev.key_or_id,
            .byte_offset = off,
            .byte_len = @intCast(ev.raw_bytes.len),
        }) catch return error.OutOfMemory;
    }

    /// Record a deterministic input/host-call event for `frame_idx`.
    /// Attaches directly to the active frame slot if `frame_idx` matches, else stages for `recordFrame`.
    pub fn recordEvent(self: *ReplayRing, frame_idx: u32, ev: ReplayEventInput) ReplayError!void {
        if (self.has_latest_frame and self.latest_frame == frame_idx and self.valid_count > 0) {
            return self.appendEventToSlot(&self.slots[self.head_idx], ev);
        }
        const raw_dup = if (ev.raw_bytes.len > 0)
            self.allocator.dupe(u8, ev.raw_bytes) catch return error.OutOfMemory
        else
            @as([]u8, &.{});
        errdefer if (raw_dup.len > 0) self.allocator.free(raw_dup);
        self.pending_events.append(self.allocator, .{
            .frame_idx = frame_idx,
            .event_kind = ev.event_kind,
            .key_or_id = ev.key_or_id,
            .raw_bytes = raw_dup,
        }) catch return error.OutOfMemory;
    }

    pub fn recordFrame(
        self: *ReplayRing,
        world: *DynamicEcsWorld,
        frame_idx: u32,
        frame_events: []const ReplayEventInput,
    ) ReplayError!void {
        return self.recordFrameWithSpecs(world, frame_idx, frame_events, &.{});
    }

    pub fn recordFrameWithSpecs(
        self: *ReplayRing,
        world: *DynamicEcsWorld,
        frame_idx: u32,
        frame_events: []const ReplayEventInput,
        stage_specs: []const StageCaptureSpec,
    ) ReplayError!void {
        if (self.has_latest_frame and frame_idx <= self.latest_frame) return error.NonMonotonicFrame;
        try self.snapshots.snapshot(world, @as(u64, frame_idx) + 1);

        const next_idx: usize = if (self.valid_count == 0) 0 else (self.head_idx + 1) % self.capacity;
        const slot = &self.slots[next_idx];
        slot.clear(self.allocator);
        slot.valid = true;
        slot.frame_idx = frame_idx;

        if (self.pending_events.items.len > 0) {
            var keep: usize = 0;
            for (self.pending_events.items) |pe| {
                if (pe.frame_idx == frame_idx) {
                    try self.appendEventToSlot(slot, .{
                        .event_kind = pe.event_kind,
                        .key_or_id = pe.key_or_id,
                        .raw_bytes = pe.raw_bytes,
                    });
                    if (pe.raw_bytes.len > 0) self.allocator.free(pe.raw_bytes);
                } else {
                    self.pending_events.items[keep] = pe;
                    keep += 1;
                }
            }
            self.pending_events.items.len = keep;
        }
        for (frame_events) |ev| {
            try self.appendEventToSlot(slot, ev);
        }

        if (self.digest_mode != .none) {
            slot.digest = try captureFrameDigest(self.allocator, world, frame_idx, self.digest_mode, stage_specs);
        }

        self.head_idx = next_idx;
        if (self.valid_count < self.capacity) self.valid_count += 1;
        self.latest_frame = frame_idx;
        self.has_latest_frame = true;
    }

    pub fn restoreFrame(self: *ReplayRing, world: *DynamicEcsWorld, frame_idx: u32) ReplayError!void {
        const off = self.findOffsetFromHead(frame_idx) orelse return error.FrameNotFound;
        try self.snapshots.restore(world, @as(u64, frame_idx) + 1);
        for (0..off) |k| {
            const idx = (self.head_idx + self.capacity - k) % self.capacity;
            self.slots[idx].clear(self.allocator);
        }
        self.head_idx = (self.head_idx + self.capacity - off) % self.capacity;
        self.valid_count -= off;
        self.latest_frame = frame_idx;
        self.has_latest_frame = self.valid_count > 0;
    }

    pub fn frameDigest(self: *const ReplayRing, frame_idx: u32) ?*const FrameDigest {
        const off = self.findOffsetFromHead(frame_idx) orelse return null;
        const idx = (self.head_idx + self.capacity - off) % self.capacity;
        if (self.slots[idx].digest) |*fd| return fd;
        return null;
    }

    pub fn toReplayTrace(self: *const ReplayRing, alloc: std.mem.Allocator) ReplayError!ReplayTrace {
        const base_dup = if (self.base_snapshot.len > 0)
            alloc.dupe(u8, self.base_snapshot) catch return error.OutOfMemory
        else
            @as([]u8, &.{});
        errdefer if (base_dup.len > 0) alloc.free(base_dup);

        var events_out: std.ArrayList(ReplayEvent) = .empty;
        errdefer {
            for (events_out.items) |*ev| ev.deinit(alloc);
            events_out.deinit(alloc);
        }
        var digests_out: std.ArrayList(FrameDigest) = .empty;
        errdefer {
            for (digests_out.items) |*fd| fd.deinit(alloc);
            digests_out.deinit(alloc);
        }

        var start_frame: u32 = 0;
        if (self.valid_count > 0) {
            const oldest_off = self.valid_count - 1;
            const oldest_idx = (self.head_idx + self.capacity - oldest_off) % self.capacity;
            start_frame = self.slots[oldest_idx].frame_idx;
            var k: usize = self.valid_count;
            while (k > 0) {
                k -= 1;
                const idx = (self.head_idx + self.capacity - k) % self.capacity;
                const slot = &self.slots[idx];
                for (slot.events.items) |em| {
                    const src = slot.event_bytes.items[em.byte_offset .. em.byte_offset + em.byte_len];
                    const raw_dup = if (src.len > 0) alloc.dupe(u8, src) catch return error.OutOfMemory else @as([]u8, &.{});
                    errdefer if (raw_dup.len > 0) alloc.free(raw_dup);
                    events_out.append(alloc, .{
                        .frame_idx = slot.frame_idx,
                        .event_kind = em.event_kind,
                        .key_or_id = em.key_or_id,
                        .raw_bytes = raw_dup,
                    }) catch return error.OutOfMemory;
                }
                if (slot.digest) |*fd| {
                    var cloned = try fd.clone(alloc);
                    errdefer cloned.deinit(alloc);
                    digests_out.append(alloc, cloned) catch return error.OutOfMemory;
                }
            }
        }

        var flags: u32 = 0;
        if (base_dup.len > 0) flags |= TREPLAY_FLAG_HAS_BASE_SNAPSHOT;
        if (events_out.items.len > 0) flags |= TREPLAY_FLAG_HAS_EVENTS;
        if (digests_out.items.len > 0) flags |= TREPLAY_FLAG_HAS_DIGESTS;
        if (self.digest_mode == .full_hierarchy) flags |= TREPLAY_FLAG_HAS_FULL_HIERARCHY;

        return .{
            .allocator = alloc,
            .flags = flags,
            .start_frame = start_frame,
            .frame_count = @intCast(self.valid_count),
            .world_seed = self.world_seed,
            .digest_mode = self.digest_mode,
            .base_snapshot = base_dup,
            .events = events_out.toOwnedSlice(alloc) catch return error.OutOfMemory,
            .digests = digests_out.toOwnedSlice(alloc) catch return error.OutOfMemory,
        };
    }

    pub fn exportTReplay(self: *const ReplayRing, alloc: std.mem.Allocator) ReplayError![]u8 {
        var trace = try self.toReplayTrace(alloc);
        defer trace.deinit();
        return encodeTReplay(alloc, &trace);
    }
};
