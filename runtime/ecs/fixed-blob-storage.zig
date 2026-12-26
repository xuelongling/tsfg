// SPDX-License-Identifier: MIT
//! Fixed-Blob SoA Storage Helpers & Unboxed `@value` Tagged-Union Column Pairing (`fixed_blob`).
//!
//! Supports `FixedArray<T, N>` (flattened into scalar SoA columns when expanded leaf count <= 32,
//! stored as a single 16B-aligned `ComponentFieldKind.fixed_blob` column when > 32) and unboxed
//! `@value` tagged unions (`discriminant: u8|u16` column paired with a `fixed_blob` payload column).
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");

const EcsError = legacy.EcsError;
const EntityHandle = legacy.EntityHandle;
const CHUNK_CAP = legacy.CHUNK_CAP;
const ComponentFieldKind = storage.ComponentFieldKind;
const ComponentFieldInit = storage.ComponentFieldInit;
const ComponentFieldSpec = storage.ComponentFieldSpec;
const DynamicColumn = storage.DynamicColumn;
const DynamicEcsWorld = storage.DynamicEcsWorld;

pub const DEFAULT_BLOB_ALIGN: u16 = 16;
pub const MAX_BLOB_ALIGN: u16 = 16;
pub const MAX_FLATTEN_FIXED_ARRAY_LEAVES: usize = 32;
pub const MAX_FIXED_ARRAY_LEN: usize = 65536;
pub const MAX_FIXED_BLOB_BYTES: u32 = 65536;

pub inline fn alignUp(val: usize, align_val: usize) usize {
    return (val + align_val - 1) & ~(align_val - 1);
}

/// Validate a `fixed_blob` field specification and return its effective power-of-two alignment.
/// `align_bytes == 0` selects the default 16-byte chunk column alignment.
pub fn validateBlobSpec(byte_size: u32, align_bytes: u16) EcsError!u16 {
    if (byte_size == 0 or byte_size > MAX_FIXED_BLOB_BYTES) return error.InvalidSchema;
    const eff: u16 = if (align_bytes == 0) DEFAULT_BLOB_ALIGN else align_bytes;
    if ((eff & (eff - 1)) != 0 or eff > MAX_BLOB_ALIGN) return error.InvalidSchema;
    return eff;
}

/// Effective byte alignment for a `ComponentFieldSpec` (`16` default for `.fixed_blob`).
pub inline fn effectiveAlign(align_bytes: u16) usize {
    return if (align_bytes == 0) DEFAULT_BLOB_ALIGN else align_bytes;
}

/// Row-to-row byte stride inside a 16B/64B-aligned SoA `field_buffers[fi]` column for `.fixed_blob`.
/// Guarantees every row start remains aligned to `align_bytes`, while AoS packed `col.data` keeps
/// the exact `byte_size` payload width.
pub inline fn colStride(byte_size: u32, align_bytes: u16) usize {
    const a = @min(effectiveAlign(align_bytes), @as(usize, MAX_BLOB_ALIGN));
    return alignUp(@as(usize, byte_size), a);
}

/// True iff a `FixedArray<T, N>` should be expanded into scalar SoA columns (`<= 32` leaves).
pub inline fn shouldFlattenFixedArray(leaf_scalar_count: usize) bool {
    return leaf_scalar_count > 0 and leaf_scalar_count <= MAX_FLATTEN_FIXED_ARRAY_LEAVES;
}

/// Validate `1 <= count <= 65536` and decide whether `FixedArray<T, N>` flattens or uses `fixed_blob`.
pub fn classifyFixedArray(elem_size: u32, elem_align: u16, leaf_count_per_elem: usize, count: usize) EcsError!union(enum) {
    flattened: usize,
    fixed_blob: struct { byte_size: u32, align_bytes: u16 },
} {
    if (count == 0 or count > MAX_FIXED_ARRAY_LEN or elem_size == 0) return error.InvalidSchema;
    const total_leaves = std.math.mul(usize, leaf_count_per_elem, count) catch return error.InvalidSchema;
    if (total_leaves > 0 and total_leaves <= MAX_FLATTEN_FIXED_ARRAY_LEAVES) {
        return .{ .flattened = total_leaves };
    }
    const total_bytes = std.math.mul(usize, @as(usize, elem_size), count) catch return error.InvalidSchema;
    if (total_bytes > MAX_FIXED_BLOB_BYTES) return error.InvalidSchema;
    const eff_align = try validateBlobSpec(@intCast(total_bytes), elem_align);
    return .{ .fixed_blob = .{
        .byte_size = @intCast(total_bytes),
        .align_bytes = eff_align,
    } };
}

/// Read the raw payload bytes for `row` in a `.fixed_blob` field column (zero copy).
pub fn readBlobRowConst(col: *const DynamicColumn, field_idx: usize, row: usize) EcsError![]const u8 {
    if (field_idx >= col.field_specs.len) return error.FieldOutOfBounds;
    const spec = col.field_specs[field_idx];
    if (spec.kind != .fixed_blob) return error.FieldTypeMismatch;
    if (row >= CHUNK_CAP) return error.FieldOutOfBounds;
    const stride = colStride(spec.byte_size, spec.align_bytes);
    const off = row * stride;
    return col.field_buffers[field_idx][off .. off + spec.byte_size];
}

/// Read a mutable payload slice for `row` in a `.fixed_blob` field column (zero copy).
pub fn readBlobRow(col: *DynamicColumn, field_idx: usize, row: usize) EcsError![]u8 {
    if (field_idx >= col.field_specs.len) return error.FieldOutOfBounds;
    const spec = col.field_specs[field_idx];
    if (spec.kind != .fixed_blob) return error.FieldTypeMismatch;
    if (row >= CHUNK_CAP) return error.FieldOutOfBounds;
    const stride = colStride(spec.byte_size, spec.align_bytes);
    const off = row * stride;
    return col.field_buffers[field_idx][off .. off + spec.byte_size];
}

/// Write `payload` (exact length `spec.byte_size`) into both SoA `field_buffers` and AoS `col.data`.
pub fn writeBlobRow(col: *DynamicColumn, field_idx: usize, row: usize, payload: []const u8) EcsError!void {
    if (field_idx >= col.field_specs.len) return error.FieldOutOfBounds;
    const spec = col.field_specs[field_idx];
    if (spec.kind != .fixed_blob) return error.FieldTypeMismatch;
    if (row >= CHUNK_CAP) return error.FieldOutOfBounds;
    if (payload.len != spec.byte_size) return error.FieldTypeMismatch;
    const stride = colStride(spec.byte_size, spec.align_bytes);
    const soa_off = row * stride;
    @memcpy(col.field_buffers[field_idx][soa_off .. soa_off + spec.byte_size], payload);
    const aos_off = row * col.stride + spec.offset;
    @memcpy(col.data[aos_off .. aos_off + spec.byte_size], payload);
}

/// Copy `live_rows` of a `.fixed_blob` SoA buffer supporting in-place growth (`new_byte_size >= old_byte_size`).
/// Tail bytes beyond `old_byte_size` are populated from `default_blob` (if provided) or zeroed.
pub fn copyOrGrowBlobColumn(
    dst: []u8,
    new_byte_size: u32,
    new_align_bytes: u16,
    src: []const u8,
    old_byte_size: u32,
    old_align_bytes: u16,
    live_rows: usize,
    default_blob: ?[]const u8,
) EcsError!void {
    if (new_byte_size < old_byte_size) return error.FieldTypeMismatch;
    const dst_stride = colStride(new_byte_size, new_align_bytes);
    const src_stride = colStride(old_byte_size, old_align_bytes);
    const n_sz: usize = new_byte_size;
    const o_sz: usize = old_byte_size;
    if (default_blob) |db| {
        if (db.len != n_sz) return error.InvalidSchema;
    }
    for (0..live_rows) |r| {
        const d_off = r * dst_stride;
        const s_off = r * src_stride;
        @memcpy(dst[d_off .. d_off + o_sz], src[s_off .. s_off + o_sz]);
        if (n_sz > o_sz) {
            if (default_blob) |db| {
                @memcpy(dst[d_off + o_sz .. d_off + n_sz], db[o_sz..n_sz]);
            } else {
                @memset(dst[d_off + o_sz .. d_off + n_sz], 0);
            }
        }
    }
}

/// Initialize `live_rows` of a newly added `.fixed_blob` SoA buffer from an arbitrary-length `default_blob`.
pub fn initBlobDefaultRows(
    dst: []u8,
    byte_size: u32,
    align_bytes: u16,
    live_rows: usize,
    default_blob: ?[]const u8,
) EcsError!void {
    const db = default_blob orelse return;
    if (db.len != byte_size) return error.InvalidSchema;
    const stride = colStride(byte_size, align_bytes);
    const sz: usize = byte_size;
    for (0..live_rows) |r| {
        const d_off = r * stride;
        @memcpy(dst[d_off .. d_off + sz], db);
    }
}

// ============================================================================
// Unboxed `@value` Tagged-Union Column Pairing (`discriminant` + `fixed_blob`)
// ============================================================================
pub const DiscriminantKind = enum(u8) {
    u8_tag = 0,
    u16_tag = 1,

    pub fn fieldKind(self: DiscriminantKind) ComponentFieldKind {
        return switch (self) {
            .u8_tag => .u8,
            .u16_tag => .u16,
        };
    }
};

pub const TaggedUnionColumnSpec = struct {
    discriminant_name: []const u8 = "discriminant",
    discriminant_kind: DiscriminantKind = .u8_tag,
    payload_name: []const u8 = "payload",
    payload_byte_size: u32,
    payload_align_bytes: u16 = DEFAULT_BLOB_ALIGN,
};

pub const TaggedUnionValue = struct {
    discriminant: u16,
    payload: []const u8,
};

/// Register a component representing an unboxed `@value` tagged union:
/// field 0 = `discriminant` (`u8`/`u16` SoA column for SIMD mask filtering),
/// field 1 = `payload` (`.fixed_blob` SoA column, 16B-aligned by default).
pub fn registerTaggedUnionComponent(
    world: *DynamicEcsWorld,
    name: []const u8,
    spec: TaggedUnionColumnSpec,
) EcsError!u32 {
    const eff_align = try validateBlobSpec(spec.payload_byte_size, spec.payload_align_bytes);
    const fields = [_]ComponentFieldInit{
        .{ .name = spec.discriminant_name, .kind = spec.discriminant_kind.fieldKind() },
        .{
            .name = spec.payload_name,
            .kind = .fixed_blob,
            .byte_size = spec.payload_byte_size,
            .align_bytes = eff_align,
        },
    };
    return world.registerComponentSchema(name, &fields);
}

/// Write a tagged-union value into entity `e`, zeroing any inactive tail bytes beyond `active_payload.len`
/// so bitwise `===` equality and state hashing remain strictly deterministic (spec Ch. 3.2).
pub fn setTaggedUnionValue(
    world: *DynamicEcsWorld,
    e: EntityHandle,
    comp_id: u32,
    discriminant: u16,
    active_payload: []const u8,
) EcsError!void {
    const rec = try world.validateEntity(e);
    const chunk = world.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
    const col_idx = chunk.findColumnIndex(comp_id) orelse return error.ComponentMissing;
    const col = &chunk.columns[col_idx];
    if (col.field_specs.len < 2 or col.field_specs[1].kind != .fixed_blob) return error.FieldTypeMismatch;

    const d_spec = col.field_specs[0];
    const p_spec = col.field_specs[1];
    if (active_payload.len > p_spec.byte_size) return error.FieldTypeMismatch;
    if (d_spec.kind == .u8 and discriminant > std.math.maxInt(u8)) return error.TweakTypeRange;
    if (d_spec.kind != .u8 and d_spec.kind != .u16) return error.FieldTypeMismatch;
    if (col.isBorrowed()) return error.BorrowConflict;
    try world.notifyColWrite(chunk, col_idx);

    switch (d_spec.kind) {
        .u8 => {
            const b: u8 = @intCast(discriminant);
            col.field_buffers[0][rec.row] = b;
            col.data[rec.row * col.stride + d_spec.offset] = b;
        },
        .u16 => {
            var tmp: [2]u8 = undefined;
            std.mem.writeInt(u16, &tmp, discriminant, .little);
            @memcpy(col.field_buffers[0][rec.row * 2 .. rec.row * 2 + 2], &tmp);
            @memcpy(col.data[rec.row * col.stride + d_spec.offset .. rec.row * col.stride + d_spec.offset + 2], &tmp);
        },
        else => unreachable,
    }

    const p_stride = colStride(p_spec.byte_size, p_spec.align_bytes);
    const soa_off = rec.row * p_stride;
    const aos_off = rec.row * col.stride + p_spec.offset;
    const p_sz: usize = p_spec.byte_size;
    @memset(col.field_buffers[1][soa_off .. soa_off + p_sz], 0);
    @memset(col.data[aos_off .. aos_off + p_sz], 0);
    if (active_payload.len > 0) {
        @memcpy(col.field_buffers[1][soa_off .. soa_off + active_payload.len], active_payload);
        @memcpy(col.data[aos_off .. aos_off + active_payload.len], active_payload);
    }
    col.markChanged(world.nextTick());
}

/// Read the discriminant and full fixed-width payload slice for entity `e`.
pub fn getTaggedUnionValue(
    world: *const DynamicEcsWorld,
    e: EntityHandle,
    comp_id: u32,
) EcsError!TaggedUnionValue {
    const rec = try world.validateEntity(e);
    const chunk = world.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
    const col = chunk.findColumnConst(comp_id) orelse return error.ComponentMissing;
    if (col.field_specs.len < 2 or col.field_specs[1].kind != .fixed_blob) return error.FieldTypeMismatch;

    const d_spec = col.field_specs[0];
    const disc: u16 = switch (d_spec.kind) {
        .u8 => col.field_buffers[0][rec.row],
        .u16 => std.mem.readInt(u16, col.field_buffers[0][rec.row * 2 ..][0..2], .little),
        else => return error.FieldTypeMismatch,
    };
    const payload = try readBlobRowConst(col, 1, rec.row);
    return .{ .discriminant = disc, .payload = payload };
}

/// Collect row indices inside a tagged-union `DynamicColumn` matching `target_disc`.
pub fn filterRowsByDiscriminant(
    col: *const DynamicColumn,
    row_count: usize,
    target_disc: u16,
    out_rows: []usize,
) EcsError!usize {
    if (col.field_specs.len < 2 or col.field_specs[1].kind != .fixed_blob) return error.FieldTypeMismatch;
    const n = @min(row_count, CHUNK_CAP);
    var out_n: usize = 0;
    switch (col.field_specs[0].kind) {
        .u8 => {
            if (target_disc > std.math.maxInt(u8)) return 0;
            const t: u8 = @intCast(target_disc);
            const buf = col.field_buffers[0];
            for (0..n) |r| {
                if (buf[r] == t) {
                    if (out_n >= out_rows.len) break;
                    out_rows[out_n] = r;
                    out_n += 1;
                }
            }
        },
        .u16 => {
            const buf = col.field_buffers[0];
            for (0..n) |r| {
                const v = std.mem.readInt(u16, buf[r * 2 ..][0..2], .little);
                if (v == target_disc) {
                    if (out_n >= out_rows.len) break;
                    out_rows[out_n] = r;
                    out_n += 1;
                }
            }
        },
        else => return error.FieldTypeMismatch,
    }
    return out_n;
}

/// Equality check across two tagged-union values comparing ONLY `active_len` payload bytes
/// (strictly ignoring inactive trailing padding bytes per spec Ch. 3.2 / R01 5.1).
pub inline fn equalTaggedUnion(a: TaggedUnionValue, b: TaggedUnionValue, active_len: usize) bool {
    if (a.discriminant != b.discriminant) return false;
    if (active_len > a.payload.len or active_len > b.payload.len) return false;
    return std.mem.eql(u8, a.payload[0..active_len], b.payload[0..active_len]);
}

// ============================================================================
// Unit Tests
// ============================================================================
test "fixed_blob classification, 16B alignment, tagged union, and snapshot round-trip" {
    const allocator = std.testing.allocator;

    // Classification boundaries: <= 32 flattens, > 32 uses fixed_blob
    const small = try classifyFixedArray(4, 4, 1, 32);
    try std.testing.expectEqual(@as(usize, 32), small.flattened);
    const large = try classifyFixedArray(4, 16, 1, 64);
    try std.testing.expectEqual(@as(u32, 256), large.fixed_blob.byte_size);
    try std.testing.expectEqual(@as(u16, 16), large.fixed_blob.align_bytes);
    try std.testing.expectError(error.InvalidSchema, classifyFixedArray(4, 4, 1, 0));
    try std.testing.expectError(error.InvalidSchema, validateBlobSpec(16, 3)); // non-power-of-two

    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    // Unaligned byte_size (20B) with explicit 16B alignment -> colStride == 32B keeping every row 16B-aligned
    const cid = try world.registerComponentSchema("BlobComp", &.{
        .{ .name = "tag", .kind = .u32 },
        .{ .name = "bytes", .kind = .fixed_blob, .byte_size = 20, .align_bytes = 0 },
    });
    const m = DynamicEcsWorld.maskFor(cid);
    const e0 = try world.spawn(m);
    const e1 = try world.spawn(m);

    var p0: [20]u8 = @splat(0);
    var p1: [20]u8 = @splat(0);
    for (0..20) |i| {
        p0[i] = @intCast(i + 1);
        p1[i] = @intCast(200 - i);
    }
    try world.setFieldValue(e0, cid, 1, .{ .fixed_blob = &p0 });
    try world.setFieldValue(e1, cid, 1, .{ .fixed_blob = &p1 });

    // Verify 16B alignment of every SoA row address
    const rec1 = try world.validateEntity(e1);
    const chunk = world.archetypes.items[rec1.arch_idx].chunks.items[rec1.chunk_idx];
    const col = chunk.findColumn(cid).?;
    const r0 = try readBlobRowConst(col, 1, 0);
    const r1 = try readBlobRowConst(col, 1, 1);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(r0.ptr) % 16);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(r1.ptr) % 16);
    try std.testing.expectEqualSlices(u8, &p0, r0);
    try std.testing.expectEqualSlices(u8, &p1, r1);

    // Tagged-union column pairing & padding-free equality
    const u_cid = try registerTaggedUnionComponent(&world, "ShapeUnion", .{
        .discriminant_kind = .u8_tag,
        .payload_byte_size = 48,
        .payload_align_bytes = 16,
    });
    const ue0 = try world.spawn(DynamicEcsWorld.maskFor(u_cid));
    const ue1 = try world.spawn(DynamicEcsWorld.maskFor(u_cid));
    const ue2 = try world.spawn(DynamicEcsWorld.maskFor(u_cid));
    try setTaggedUnionValue(&world, ue0, u_cid, 1, &.{ 10, 20, 30, 40 });
    try setTaggedUnionValue(&world, ue1, u_cid, 1, &.{ 10, 20, 30, 40 });
    try setTaggedUnionValue(&world, ue2, u_cid, 2, &.{ 99, 88 });

    const vu0 = try getTaggedUnionValue(&world, ue0, u_cid);
    const vu1 = try getTaggedUnionValue(&world, ue1, u_cid);
    const vu2 = try getTaggedUnionValue(&world, ue2, u_cid);
    try std.testing.expect(equalTaggedUnion(vu0, vu1, 4));
    try std.testing.expect(!equalTaggedUnion(vu0, vu2, 2));

    // Filter rows by discriminant
    const u_rec = try world.validateEntity(ue0);
    const u_col = world.archetypes.items[u_rec.arch_idx].chunks.items[u_rec.chunk_idx].findColumnConst(u_cid).?;
    var matched: [8]usize = undefined;
    const mn = try filterRowsByDiscriminant(u_col, 3, 1, &matched);
    try std.testing.expectEqual(@as(usize, 2), mn);

    // Serialize / deserialize round-trip
    const snap = try world.serialize(allocator);
    defer allocator.free(snap);
    var restored = try DynamicEcsWorld.deserialize(allocator, snap);
    defer restored.deinit();
    try std.testing.expectEqual(world.live_count, restored.live_count);
    const re0 = EntityHandle{ .index = e0.index, .generation = 1 };
    const rfv = try restored.getFieldValue(re0, cid, 1);
    try std.testing.expectEqualSlices(u8, &p0, rfv.fixed_blob);
}

test "fixed_blob schema migration preserves bytes, applies >8B default blob, grows, and rejects shrink" {
    const allocator = std.testing.allocator;
    const schema_mig = @import("schema-migrate.zig");

    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const cid = try world.registerComponentSchema("Payload", &.{
        .{ .name = "id", .kind = .u32 },
        .{ .name = "data", .kind = .fixed_blob, .byte_size = 24, .align_bytes = 16 },
    });
    const e0 = try world.spawn(DynamicEcsWorld.maskFor(cid));
    var orig: [24]u8 = @splat(0);
    for (0..24) |i| orig[i] = @intCast(i * 3 + 5);
    try world.setFieldU32(e0, cid, 0, 42);
    try world.setFieldValue(e0, cid, 1, .{ .fixed_blob = &orig });

    // Grow `data` from 24B -> 40B with default tail bytes AND add new 32B blob field with default > 8B!
    var grow_default: [40]u8 = @splat(0xAA);
    var extra_default: [32]u8 = @splat(0);
    for (0..32) |i| extra_default[i] = @intCast(0x50 + i);

    _ = try schema_mig.migrateComponentInPlace(&world, cid, &.{
        .{ .name = "id", .kind = .u32 },
        .{ .name = "data", .kind = .fixed_blob, .byte_size = 40, .align_bytes = 16, .default_blob = &grow_default },
        .{ .name = "extra", .kind = .fixed_blob, .byte_size = 32, .align_bytes = 16, .default_blob = &extra_default },
    });

    const grown = (try world.getFieldValue(e0, cid, 1)).fixed_blob;
    try std.testing.expectEqual(@as(usize, 40), grown.len);
    try std.testing.expectEqualSlices(u8, &orig, grown[0..24]);
    for (grown[24..40]) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);

    const added = (try world.getFieldValue(e0, cid, 2)).fixed_blob;
    try std.testing.expectEqualSlices(u8, &extra_default, added);

    // Verify AoS & SoA stay strictly bit-identical
    const mismatches = @import("command-buffer.zig").countSoaPackedMismatches(&world);
    try std.testing.expectEqual(@as(usize, 0), mismatches);

    // Reject shrinking `data` 40B -> 16B cleanly without mutating live world!
    try std.testing.expectError(error.IncompatibleFieldType, schema_mig.migrateComponentInPlace(&world, cid, &.{
        .{ .name = "id", .kind = .u32 },
        .{ .name = "data", .kind = .fixed_blob, .byte_size = 16, .align_bytes = 16 },
        .{ .name = "extra", .kind = .fixed_blob, .byte_size = 32, .align_bytes = 16 },
    }));
    try std.testing.expectEqual(@as(u32, 42), try world.getFieldU32(e0, cid, 0));
    try std.testing.expectEqual(@as(usize, 40), (try world.getFieldValue(e0, cid, 1)).fixed_blob.len);
}

test "fixed_blob MAX_BLOB_ALIGN is 16 and setTaggedUnionValue enforces borrow guard and CoW detach" {
    const allocator = std.testing.allocator;
    const cow = @import("world-snapshot-cow.zig");

    try std.testing.expectEqual(@as(u16, 16), MAX_BLOB_ALIGN);
    try std.testing.expectError(error.InvalidSchema, validateBlobSpec(16, 32));

    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();

    const u_cid = try registerTaggedUnionComponent(&world, "Variant", .{
        .discriminant_kind = .u8_tag,
        .payload_byte_size = 16,
        .payload_align_bytes = 16,
    });
    const e0 = try world.spawn(DynamicEcsWorld.maskFor(u_cid));
    try setTaggedUnionValue(&world, e0, u_cid, 1, &.{ 1, 2, 3, 4 });

    var ring = try cow.SnapshotRing.init(allocator, 4);
    defer ring.deinitWithWorld(&world);
    const h0 = cow.worldStateHash(&world);
    try ring.snapshot(&world, 1);

    const col = world.archetypes.items[0].chunks.items[0].findColumn(u_cid).?;
    try col.acquireRead();
    try std.testing.expectError(error.BorrowConflict, setTaggedUnionValue(&world, e0, u_cid, 2, &.{ 9, 8 }));
    col.releaseRead();

    try setTaggedUnionValue(&world, e0, u_cid, 2, &.{ 9, 8, 7 });
    try std.testing.expectEqual(@as(u16, 2), (try getTaggedUnionValue(&world, e0, u_cid)).discriminant);

    try ring.restore(&world, 1);
    try std.testing.expectEqual(h0, cow.worldStateHash(&world));
    const restored = try getTaggedUnionValue(&world, e0, u_cid);
    try std.testing.expectEqual(@as(u16, 1), restored.discriminant);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, restored.payload[0..4]);
}
