// SPDX-License-Identifier: MIT
//! `.tprefab` 16-Byte-Aligned Bulk SoA Chunk Loader & Writer.
//!
//! Format (`TPREFAB1` v1):
//!   - 112-byte header (multiple of 16 B): magic, version, flags, component/entity/relation counts,
//!     16B-aligned `payload_offset`, `payload_size`, `chunk_cap`, `schema_hash[32]`,
//!     `payload_sha256[32]`, `reserved`.
//!   - Metadata section (`[112 .. payload_offset]`): component table + field specs + relation table
//!     (local entity indices `0..entity_count-1`).
//!   - Bulk payload (`[payload_offset .. payload_offset + payload_size]`): 16B-aligned contiguous
//!     SoA column slabs directly copyable into `DynamicChunk.field_buffers` (or raw `col.data`).
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");
const fixed_blob = @import("fixed-blob-storage.zig");
const relations = @import("relations-hierarchy.zig");

const EcsError = legacy.EcsError;
const EntityHandle = legacy.EntityHandle;
const CHUNK_CAP = legacy.CHUNK_CAP;
const ComponentFieldKind = storage.ComponentFieldKind;
const ComponentFieldSpec = storage.ComponentFieldSpec;
const ComponentSchema = storage.ComponentSchema;
const DynamicEcsWorld = storage.DynamicEcsWorld;
const RelationStore = relations.RelationStore;

pub const PREFAB_MAGIC: *const [8]u8 = "TPREFAB1";
pub const PREFAB_VERSION: u32 = 1;
pub const PREFAB_HEADER_SIZE: usize = 112;
pub const PREFAB_ALIGN: usize = 16;

pub const PrefabError = EcsError || relations.RelationError || error{
    CorruptPrefab,
    UnalignedPayload,
    SchemaMismatch,
    UnsupportedPrefabVersion,
};

pub const PrefabComponentData = struct {
    comp_id: u32,
    /// For schemas with fields: one contiguous slice per field (`entity_count * fieldColStride`).
    /// For raw components (`fields.len == 0`): empty and `raw_bytes` holds `entity_count * stride`.
    field_slabs: []const []const u8 = &.{},
    raw_bytes: []const u8 = &.{},
};

pub const PrefabRelationEntry = struct {
    subject_local: u32,
    rel_id: u32,
    target_local: u32,
    flags: u32 = 0,
};

pub const PrefabWriteSpec = struct {
    world: *const DynamicEcsWorld,
    entity_count: u32,
    components: []const PrefabComponentData,
    relations: []const PrefabRelationEntry = &.{},
};

pub const PrefabLoadOptions = struct {
    require_aligned_base: bool = true,
    attach_prefab_of: bool = true,
    /// Optional explicit prefab root entity to attach via `Pair<PrefabOf, prefab_root>`.
    /// When null and `attach_prefab_of == true`, entity `0` becomes the `PrefabOf` root for entities `1..N-1`.
    prefab_root: ?EntityHandle = null,
};

pub const PrefabLoadResult = struct {
    allocator: std.mem.Allocator,
    entities: []EntityHandle,
    relations_attached: usize,
    bytes_copied: usize,

    pub fn deinit(self: *PrefabLoadResult) void {
        self.allocator.free(self.entities);
    }
};

fn computePrefabSchemaHash(world: *const DynamicEcsWorld, comps: []const PrefabComponentData) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("tsfg.tprefab.schema.v1\x00");
    var buf4: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf4, @intCast(comps.len), .little);
    h.update(&buf4);
    for (comps) |cd| {
        const sc = world.getSchema(cd.comp_id).?;
        h.update(&sc.schema_hash);
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), comptime T: type, v: T) PrefabError!void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    out.appendSlice(allocator, &buf) catch return error.OutOfMemory;
}

fn fieldRowStride(f: ComponentFieldSpec) usize {
    return if (f.kind == .fixed_blob)
        fixed_blob.colStride(f.byte_size, f.align_bytes)
    else
        f.kind.byteSize();
}

const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *Cursor, n: usize) PrefabError![]const u8 {
        if (n > self.bytes.len - self.pos) return error.CorruptPrefab;
        const s = self.bytes[self.pos..][0..n];
        self.pos += n;
        return s;
    }

    fn readInt(self: *Cursor, comptime T: type) PrefabError!T {
        const s = try self.take(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }
};

/// Serialize SoA component slabs and local entity relations into a 16B-aligned `.tprefab` image.
pub fn writePrefab(allocator: std.mem.Allocator, spec: PrefabWriteSpec) PrefabError![]align(PREFAB_ALIGN) u8 {
    if (spec.entity_count == 0 or spec.components.len == 0) return error.InvalidSchema;
    const ec: usize = spec.entity_count;

    // Validate caller inputs and build 16B-aligned payload slabs.
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);
    var meta: std.ArrayListUnmanaged(u8) = .empty;
    defer meta.deinit(allocator);

    var seen_mask: u64 = 0;
    for (spec.components) |cd| {
        const sc = spec.world.getSchema(cd.comp_id) orelse return error.UnknownComponent;
        const bit = DynamicEcsWorld.maskFor(cd.comp_id);
        if ((seen_mask & bit) != 0) return error.InvalidSchema;
        seen_mask |= bit;

        try appendInt(allocator, &meta, u32, std.math.cast(u32, sc.name.len) orelse return error.InvalidSchema);
        meta.appendSlice(allocator, sc.name) catch return error.OutOfMemory;
        try appendInt(allocator, &meta, u32, std.math.cast(u32, sc.stride) orelse return error.InvalidSchema);
        try appendInt(allocator, &meta, u32, std.math.cast(u32, sc.alignment) orelse return error.InvalidSchema);
        try appendInt(allocator, &meta, u32, std.math.cast(u32, sc.fields.len) orelse return error.InvalidSchema);
        meta.appendSlice(allocator, &sc.schema_hash) catch return error.OutOfMemory;

        if (sc.fields.len == 0) {
            const expected_len = std.math.mul(usize, ec, sc.stride) catch return error.InvalidSchema;
            if (cd.raw_bytes.len != expected_len) return error.InvalidChunkState;
            const pad = fixed_blob.alignUp(payload.items.len, PREFAB_ALIGN) - payload.items.len;
            payload.appendNTimes(allocator, 0, pad) catch return error.OutOfMemory;
            const data_off = std.math.cast(u32, payload.items.len) orelse return error.InvalidSchema;
            const data_len = std.math.cast(u32, expected_len) orelse return error.InvalidSchema;
            payload.appendSlice(allocator, cd.raw_bytes) catch return error.OutOfMemory;
            try appendInt(allocator, &meta, u32, data_off);
            try appendInt(allocator, &meta, u32, data_len);
        } else {
            if (cd.field_slabs.len != sc.fields.len) return error.InvalidChunkState;
            for (sc.fields, 0..) |f, fi| {
                const rstride = fieldRowStride(f);
                const expected_len = std.math.mul(usize, ec, rstride) catch return error.InvalidSchema;
                if (cd.field_slabs[fi].len != expected_len) return error.InvalidChunkState;
                const pad = fixed_blob.alignUp(payload.items.len, PREFAB_ALIGN) - payload.items.len;
                payload.appendNTimes(allocator, 0, pad) catch return error.OutOfMemory;
                const data_off = std.math.cast(u32, payload.items.len) orelse return error.InvalidSchema;
                const data_len = std.math.cast(u32, expected_len) orelse return error.InvalidSchema;
                payload.appendSlice(allocator, cd.field_slabs[fi]) catch return error.OutOfMemory;

                try appendInt(allocator, &meta, u8, @intFromEnum(f.kind));
                try appendInt(allocator, &meta, u8, 0);
                try appendInt(allocator, &meta, u16, f.align_bytes);
                try appendInt(allocator, &meta, u32, f.byte_size);
                try appendInt(allocator, &meta, u32, data_off);
                try appendInt(allocator, &meta, u32, data_len);
            }
        }
    }

    for (spec.relations) |rel| {
        if (rel.subject_local >= spec.entity_count or rel.target_local >= spec.entity_count or rel.rel_id == 0) {
            return error.InvalidSchema;
        }
        try appendInt(allocator, &meta, u32, rel.subject_local);
        try appendInt(allocator, &meta, u32, rel.rel_id);
        try appendInt(allocator, &meta, u32, rel.target_local);
        try appendInt(allocator, &meta, u32, rel.flags);
    }

    const meta_total = std.math.add(usize, PREFAB_HEADER_SIZE, meta.items.len) catch return error.InvalidSchema;
    const payload_offset = fixed_blob.alignUp(meta_total, PREFAB_ALIGN);
    const payload_offset_u32 = std.math.cast(u32, payload_offset) orelse return error.InvalidSchema;
    const comp_count_u32 = std.math.cast(u32, spec.components.len) orelse return error.InvalidSchema;
    const rel_count_u32 = std.math.cast(u32, spec.relations.len) orelse return error.InvalidSchema;
    const payload_size_u32 = std.math.cast(u32, payload.items.len) orelse return error.InvalidSchema;
    const total_size = std.math.add(usize, payload_offset, payload.items.len) catch return error.InvalidSchema;
    const out = allocator.alignedAlloc(u8, .@"16", total_size) catch return error.OutOfMemory;
    errdefer allocator.free(out);
    @memset(out, 0);

    const schema_hash = computePrefabSchemaHash(spec.world, spec.components);
    var payload_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload.items, &payload_sha, .{});

    @memcpy(out[0..8], PREFAB_MAGIC);
    std.mem.writeInt(u32, out[8..12], PREFAB_VERSION, .little);
    std.mem.writeInt(u32, out[12..16], 0, .little); // flags
    std.mem.writeInt(u32, out[16..20], comp_count_u32, .little);
    std.mem.writeInt(u32, out[20..24], spec.entity_count, .little);
    std.mem.writeInt(u32, out[24..28], rel_count_u32, .little);
    std.mem.writeInt(u32, out[28..32], payload_offset_u32, .little);
    std.mem.writeInt(u32, out[32..36], payload_size_u32, .little);
    std.mem.writeInt(u32, out[36..40], CHUNK_CAP, .little);
    @memcpy(out[40..72], &schema_hash);
    @memcpy(out[72..104], &payload_sha);
    std.mem.writeInt(u64, out[104..112], 0, .little);

    @memcpy(out[PREFAB_HEADER_SIZE .. PREFAB_HEADER_SIZE + meta.items.len], meta.items);
    @memcpy(out[payload_offset .. payload_offset + payload.items.len], payload.items);
    return out;
}

const ParsedFieldRef = struct {
    data_off: usize,
    data_len: usize,
    row_stride: usize,
};

const ParsedCompRef = struct {
    comp_id: u32,
    is_raw: bool,
    raw_off: usize = 0,
    raw_len: usize = 0,
    fields: []ParsedFieldRef = &.{},
};

/// Validate and bulk-load a `.tprefab` image into `world` using direct chunk `memcpy`,
/// remapping local entity IDs and attaching internal relations + `PrefabOf` edges.
pub fn loadPrefab(
    world: *DynamicEcsWorld,
    rel_store: ?*RelationStore,
    bytes: []const u8,
    options: PrefabLoadOptions,
) PrefabError!PrefabLoadResult {
    if (bytes.len < PREFAB_HEADER_SIZE) return error.CorruptPrefab;
    if (!std.mem.eql(u8, bytes[0..8], PREFAB_MAGIC)) return error.CorruptPrefab;
    const version = std.mem.readInt(u32, bytes[8..12], .little);
    if (version != PREFAB_VERSION) return error.UnsupportedPrefabVersion;
    const flags = std.mem.readInt(u32, bytes[12..16], .little);
    if (flags != 0) return error.CorruptPrefab;

    const comp_count = std.mem.readInt(u32, bytes[16..20], .little);
    const entity_count = std.mem.readInt(u32, bytes[20..24], .little);
    const rel_count = std.mem.readInt(u32, bytes[24..28], .little);
    const payload_offset_u32 = std.mem.readInt(u32, bytes[28..32], .little);
    const payload_size_u32 = std.mem.readInt(u32, bytes[32..36], .little);
    const chunk_cap_u32 = std.mem.readInt(u32, bytes[36..40], .little);

    if (comp_count == 0 or comp_count > 64 or entity_count == 0 or chunk_cap_u32 != CHUNK_CAP) {
        return error.CorruptPrefab;
    }
    const payload_offset: usize = payload_offset_u32;
    const payload_size: usize = payload_size_u32;
    if (payload_offset < PREFAB_HEADER_SIZE) return error.CorruptPrefab;
    if ((payload_offset % PREFAB_ALIGN) != 0) return error.UnalignedPayload;
    const total_expected = std.math.add(usize, payload_offset, payload_size) catch return error.CorruptPrefab;
    if (bytes.len != total_expected) return error.CorruptPrefab;

    if (options.require_aligned_base) {
        if (((@intFromPtr(bytes.ptr) + payload_offset) % PREFAB_ALIGN) != 0) {
            return error.UnalignedPayload;
        }
    }

    const expected_schema_hash = bytes[40..72];
    const expected_payload_sha = bytes[72..104];
    const payload_bytes = bytes[payload_offset .. payload_offset + payload_size];

    var actual_payload_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload_bytes, &actual_payload_sha, .{});
    if (!std.mem.eql(u8, &actual_payload_sha, expected_payload_sha)) return error.CorruptPrefab;

    var cur = Cursor{ .bytes = bytes[PREFAB_HEADER_SIZE..payload_offset] };
    const alloc = world.allocator;
    const parsed_comps = alloc.alloc(ParsedCompRef, comp_count) catch return error.OutOfMemory;
    var comps_built: usize = 0;
    defer {
        for (0..comps_built) |ci| {
            if (parsed_comps[ci].fields.len > 0) alloc.free(parsed_comps[ci].fields);
        }
        alloc.free(parsed_comps);
    }

    var archetype_mask: u64 = 0;
    var schema_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    schema_hasher.update("tsfg.tprefab.schema.v1\x00");
    var buf4: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf4, comp_count, .little);
    schema_hasher.update(&buf4);

    const ec: usize = entity_count;
    for (0..comp_count) |ci| {
        const nlen = try cur.readInt(u32);
        if (nlen == 0 or nlen > 256) return error.CorruptPrefab;
        const cname = try cur.take(nlen);
        const stride = try cur.readInt(u32);
        const alignment = try cur.readInt(u32);
        const fcount = try cur.readInt(u32);
        const chash = try cur.take(32);

        const comp_id = world.findComponentByName(cname) orelse return error.SchemaMismatch;
        const bit = DynamicEcsWorld.maskFor(comp_id);
        if ((archetype_mask & bit) != 0) return error.CorruptPrefab;
        archetype_mask |= bit;

        const sc: *const ComponentSchema = world.getSchema(comp_id).?;
        if (sc.stride != stride or sc.alignment != alignment or sc.fields.len != fcount) {
            return error.SchemaMismatch;
        }
        if (!std.mem.eql(u8, &sc.schema_hash, chash)) return error.SchemaMismatch;
        schema_hasher.update(&sc.schema_hash);

        if (fcount == 0) {
            const d_off: usize = try cur.readInt(u32);
            const d_len: usize = try cur.readInt(u32);
            const exp_len = std.math.mul(usize, ec, sc.stride) catch return error.CorruptPrefab;
            if ((d_off % PREFAB_ALIGN) != 0) return error.UnalignedPayload;
            if (d_len != exp_len) return error.CorruptPrefab;
            const d_end = std.math.add(usize, d_off, d_len) catch return error.CorruptPrefab;
            if (d_end > payload_size) return error.CorruptPrefab;

            parsed_comps[ci] = .{
                .comp_id = comp_id,
                .is_raw = true,
                .raw_off = d_off,
                .raw_len = d_len,
            };
        } else {
            const frefs = alloc.alloc(ParsedFieldRef, fcount) catch return error.OutOfMemory;
            errdefer alloc.free(frefs);
            for (sc.fields, 0..) |f, fi| {
                const raw_k = try cur.readInt(u8);
                _ = try cur.readInt(u8);
                const ab = try cur.readInt(u16);
                const bs = try cur.readInt(u32);
                const d_off: usize = try cur.readInt(u32);
                const d_len: usize = try cur.readInt(u32);

                if (raw_k != @intFromEnum(f.kind) or ab != f.align_bytes or bs != f.byte_size) {
                    return error.SchemaMismatch;
                }
                const rstride = fieldRowStride(f);
                const exp_len = std.math.mul(usize, ec, rstride) catch return error.CorruptPrefab;
                if ((d_off % PREFAB_ALIGN) != 0) return error.UnalignedPayload;
                if (d_len != exp_len) return error.CorruptPrefab;
                const d_end = std.math.add(usize, d_off, d_len) catch return error.CorruptPrefab;
                if (d_end > payload_size) return error.CorruptPrefab;

                frefs[fi] = .{ .data_off = d_off, .data_len = d_len, .row_stride = rstride };
            }
            parsed_comps[ci] = .{
                .comp_id = comp_id,
                .is_raw = false,
                .fields = frefs,
            };
        }
        comps_built += 1;
    }

    var actual_schema_hash: [32]u8 = undefined;
    schema_hasher.final(&actual_schema_hash);
    if (!std.mem.eql(u8, &actual_schema_hash, expected_schema_hash)) return error.SchemaMismatch;

    if (rel_count > (cur.bytes.len - cur.pos) / 16) return error.CorruptPrefab;
    const rel_entries = alloc.alloc(PrefabRelationEntry, rel_count) catch return error.OutOfMemory;
    defer alloc.free(rel_entries);
    for (0..rel_count) |ri| {
        const subj = try cur.readInt(u32);
        const rid = try cur.readInt(u32);
        const targ = try cur.readInt(u32);
        const rflags = try cur.readInt(u32);
        if (subj >= entity_count or targ >= entity_count or rid == 0) return error.CorruptPrefab;
        rel_entries[ri] = .{
            .subject_local = subj,
            .rel_id = rid,
            .target_local = targ,
            .flags = rflags,
        };
    }

    // Trailing metadata bytes must be strictly zero padding.
    while (cur.pos < cur.bytes.len) {
        if ((try cur.readInt(u8)) != 0) return error.CorruptPrefab;
    }

    // Materialize entities and bulk-copy SoA slabs into destination chunks.
    const entities = alloc.alloc(EntityHandle, ec) catch return error.OutOfMemory;
    var spawned: usize = 0;
    errdefer {
        if (rel_store) |rs| {
            for (0..spawned) |k| rs.removeAllForEntity(entities[k]);
        }
        var k = spawned;
        while (k > 0) {
            k -= 1;
            world.despawn(entities[k]) catch {};
        }
        alloc.free(entities);
    }

    const tick = world.nextTick();
    var bytes_copied: usize = 0;
    var local_idx: usize = 0;
    while (local_idx < ec) {
        const h = try world.spawn(archetype_mask);
        entities[local_idx] = h;
        spawned += 1;

        const rec = world.records.items[h.index];
        const chunk = world.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
        const run_len = blk: {
            var count: usize = 1;
            while (local_idx + count < ec and rec.row + count < CHUNK_CAP) {
                const next_h = try world.spawn(archetype_mask);
                const next_rec = world.records.items[next_h.index];
                if (next_rec.arch_idx != rec.arch_idx or next_rec.chunk_idx != rec.chunk_idx or next_rec.row != rec.row + count) {
                    entities[local_idx + count] = next_h;
                    spawned += 1;
                    // Copy this stray single row separately via the next loop iteration after copying run_len rows.
                    break :blk count;
                }
                entities[local_idx + count] = next_h;
                spawned += 1;
                count += 1;
            }
            break :blk count;
        };

        // Direct bulk memcpy for contiguous rows `[rec.row .. rec.row + run_len)`.
        for (parsed_comps[0..comps_built]) |pc| {
            const col = chunk.findColumn(pc.comp_id) orelse return error.InvalidChunkState;
            if (pc.is_raw) {
                const src = payload_bytes[pc.raw_off + local_idx * col.stride ..][0 .. run_len * col.stride];
                @memcpy(col.data[rec.row * col.stride ..][0 .. run_len * col.stride], src);
                bytes_copied += src.len;
            } else {
                for (pc.fields, 0..) |fref, fi| {
                    const src = payload_bytes[fref.data_off + local_idx * fref.row_stride ..][0 .. run_len * fref.row_stride];
                    @memcpy(col.field_buffers[fi][rec.row * fref.row_stride ..][0 .. run_len * fref.row_stride], src);
                    bytes_copied += src.len;
                }
                for (0..run_len) |off| col.syncRowToPacked(rec.row + off);
            }
            col.markChanged(tick);
        }

        // If the speculative spawn landed in a different chunk, copy its single row now.
        if (spawned > local_idx + run_len) {
            const extra_idx = local_idx + run_len;
            const eh = entities[extra_idx];
            const erec = world.records.items[eh.index];
            const echunk = world.archetypes.items[erec.arch_idx].chunks.items[erec.chunk_idx];
            for (parsed_comps[0..comps_built]) |pc| {
                const ecol = echunk.findColumn(pc.comp_id) orelse return error.InvalidChunkState;
                if (pc.is_raw) {
                    const src = payload_bytes[pc.raw_off + extra_idx * ecol.stride ..][0..ecol.stride];
                    @memcpy(ecol.data[erec.row * ecol.stride ..][0..ecol.stride], src);
                    bytes_copied += src.len;
                } else {
                    for (pc.fields, 0..) |fref, fi| {
                        const src = payload_bytes[fref.data_off + extra_idx * fref.row_stride ..][0..fref.row_stride];
                        @memcpy(ecol.field_buffers[fi][erec.row * fref.row_stride ..][0..fref.row_stride], src);
                        bytes_copied += src.len;
                    }
                    ecol.syncRowToPacked(erec.row);
                }
                ecol.markChanged(tick);
            }
            local_idx = extra_idx + 1;
        } else {
            local_idx += run_len;
        }
    }

    var attached: usize = 0;
    if (rel_store) |rs| {
        for (rel_entries) |re| {
            try rs.addPair(world, entities[re.subject_local], re.rel_id, entities[re.target_local]);
            attached += 1;
        }
        if (options.attach_prefab_of) {
            if (options.prefab_root) |proot| {
                for (entities) |eh| {
                    try rs.addPair(world, eh, relations.REL_PREFAB_OF, proot);
                    attached += 1;
                }
            } else if (entities.len > 1) {
                const root_ent = entities[0];
                for (entities[1..]) |eh| {
                    try rs.addPair(world, eh, relations.REL_PREFAB_OF, root_ent);
                    attached += 1;
                }
            }
        }
    }

    return .{
        .allocator = alloc,
        .entities = entities,
        .relations_attached = attached,
        .bytes_copied = bytes_copied,
    };
}

// ============================================================================
// Unit Tests
// ============================================================================
test ".tprefab 16B-aligned bulk chunk round-trip, relation remapping, and corruption rejection" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();
    var rels = RelationStore.init(allocator);
    defer rels.deinit();

    const pos_id = try world.registerComponentSchema("PrefabPos", &.{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "y", .kind = .f32 },
    });
    const blob_id = try world.registerComponentSchema("PrefabBlob", &.{
        .{ .name = "data", .kind = .fixed_blob, .byte_size = 20, .align_bytes = 16 },
    });

    const N: usize = 70; // Spans multiple CHUNK_CAP=64 chunks!
    var xs: [N]f32 = undefined;
    var ys: [N]f32 = undefined;
    const blob_stride = fixed_blob.colStride(20, 16); // 32 B
    const blobs = try allocator.alloc(u8, N * blob_stride);
    defer allocator.free(blobs);
    @memset(blobs, 0);

    for (0..N) |i| {
        xs[i] = @floatFromInt(i * 2);
        ys[i] = -@as(f32, @floatFromInt(i));
        for (0..20) |b| blobs[i * blob_stride + b] = @intCast((i + b) & 0xff);
    }

    const rel_entries = [_]PrefabRelationEntry{
        .{ .subject_local = 1, .rel_id = relations.REL_CHILD_OF, .target_local = 0 },
        .{ .subject_local = 65, .rel_id = relations.REL_CHILD_OF, .target_local = 1 },
    };

    const comp_data = [_]PrefabComponentData{
        .{ .comp_id = pos_id, .field_slabs = &.{ std.mem.sliceAsBytes(&xs), std.mem.sliceAsBytes(&ys) } },
        .{ .comp_id = blob_id, .field_slabs = &.{blobs} },
    };

    const image = try writePrefab(allocator, .{
        .world = &world,
        .entity_count = N,
        .components = &comp_data,
        .relations = &rel_entries,
    });
    defer allocator.free(image);

    var loaded = try loadPrefab(&world, &rels, image, .{ .require_aligned_base = true, .attach_prefab_of = true });
    defer loaded.deinit();

    try std.testing.expectEqual(N, loaded.entities.len);
    try std.testing.expectEqual(N, world.live_count);
    try std.testing.expectEqual(@as(usize, 2 + (N - 1)), loaded.relations_attached);

    // Spot-check data across chunk boundary (0, 63, 64, 69)
    for ([_]usize{ 0, 1, 63, 64, 65, 69 }) |idx| {
        const h = loaded.entities[idx];
        try std.testing.expectEqual(xs[idx], try world.getFieldF32(h, pos_id, 0));
        try std.testing.expectEqual(ys[idx], try world.getFieldF32(h, pos_id, 1));
        const bv = (try world.getFieldValue(h, blob_id, 0)).fixed_blob;
        try std.testing.expectEqualSlices(u8, blobs[idx * blob_stride .. idx * blob_stride + 20], bv);
    }
    try std.testing.expectEqual(loaded.entities[0], rels.getParent(loaded.entities[1]).?);
    try std.testing.expectEqual(loaded.entities[1], rels.getParent(loaded.entities[65]).?);
    try std.testing.expect(rels.hasPair(loaded.entities[69], relations.REL_PREFAB_OF, loaded.entities[0]));
    try std.testing.expectEqual(@as(usize, 0), @import("command-buffer.zig").countSoaPackedMismatches(&world));

    // Corrupt checksum -> rejected cleanly
    const bad = try allocator.alignedAlloc(u8, .@"16", image.len);
    defer allocator.free(bad);
    @memcpy(bad, image);
    bad[image.len - 1] ^= 0xFF;
    try std.testing.expectError(error.CorruptPrefab, loadPrefab(&world, &rels, bad, .{}));

    // Truncated payload -> rejected cleanly
    try std.testing.expectError(error.CorruptPrefab, loadPrefab(&world, &rels, image[0 .. image.len - 4], .{}));

    // Unaligned base slice -> rejected cleanly
    const unaligned_buf = try allocator.alignedAlloc(u8, .@"16", image.len + 1);
    defer allocator.free(unaligned_buf);
    @memcpy(unaligned_buf[1..], image);
    try std.testing.expectError(error.UnalignedPayload, loadPrefab(&world, &rels, unaligned_buf[1..], .{ .require_aligned_base = true }));

    // Verify rec.row + count < CHUNK_CAP fills chunk 0 to full CHUNK_CAP=64 rows, leaving 6 in chunk 1.
    try std.testing.expectEqual(@as(usize, CHUNK_CAP), world.archetypes.items[0].chunks.items[0].len);
    try std.testing.expectEqual(@as(usize, N - CHUNK_CAP), world.archetypes.items[0].chunks.items[1].len);

    // Unaligned `payload_offset` header -> rejected cleanly
    const bad_off = try allocator.alignedAlloc(u8, .@"16", image.len);
    defer allocator.free(bad_off);
    @memcpy(bad_off, image);
    std.mem.writeInt(u32, bad_off[28..32], std.mem.readInt(u32, bad_off[28..32], .little) + 4, .little);
    try std.testing.expectError(error.UnalignedPayload, loadPrefab(&world, &rels, bad_off, .{}));

    // Inflated `rel_count` header -> rejected cleanly before allocating relation buffer.
    const bad_rel = try allocator.alignedAlloc(u8, .@"16", image.len);
    defer allocator.free(bad_rel);
    @memcpy(bad_rel, image);
    std.mem.writeInt(u32, bad_rel[24..28], 0x1000_0000, .little);
    try std.testing.expectError(error.CorruptPrefab, loadPrefab(&world, &rels, bad_rel, .{}));
}
