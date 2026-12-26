// SPDX-License-Identifier: MIT
//! Dual-Layer ECS `SoA + AoS` In-Place Schema Migration Engine (`DynamicEcsWorld`).
//!
//! Guarantees:
//!   1. Fail-closed schema diff classifier: permits field addition (zero or explicit default),
//!      removal, reordering, and lossless numeric widening; rejects incompatible type changes,
//!      duplicate/empty names, misaligned/overlapping offsets, layout overflows, and stripped schemas.
//!   2. Active borrow safety guard (`error.ActiveChunkBorrow`) evaluated BEFORE any allocation
//!      or mutation whenever ANY affected `DynamicChunk` has `hasActiveBorrows() == true`.
//!   3. Two-phase OOM-safe atomic dual-layer commit:
//!      - Phase 1 (Prepare/Stage): allocates every new 16B-aligned SoA `field_buffers` slice,
//!        every new `CHUNK_CAP * new_stride` AoS `col.data` buffer, and owned `ComponentFieldSpec`
//!        metadata across ALL affected chunks (including empty chunks to prevent dangling
//!        `field_specs` slices). Populates both layers bit-identically. Any OOM releases 100%
//!        of staged buffers via `errdefer`, leaving `DynamicEcsWorld` completely untouched.
//!      - Phase 2 (Commit — infallible): atomically swaps buffers, `field_specs`, `stride`,
//!        `schema_version`, `schema_hash`, and advances `last_changed_tick`, then frees old buffers.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");
const fixed_blob = @import("fixed-blob-storage.zig");
const tweak_tx = @import("tweak-tx.zig");

const CHUNK_CAP = legacy.CHUNK_CAP;
const ComponentFieldKind = storage.ComponentFieldKind;
const ComponentFieldSpec = storage.ComponentFieldSpec;
const ComponentSchema = storage.ComponentSchema;
const FieldValue = storage.FieldValue;
const DynamicColumn = storage.DynamicColumn;
const DynamicEcsWorld = storage.DynamicEcsWorld;

pub const MAX_FIELDS_PER_COMPONENT: usize = 128;
pub const MAX_COMPONENT_STRIDE: usize = 65536;

const CANONICAL_QNAN_F32: u32 = 0x7fc0_0000;
const CANONICAL_QNAN_F64: u64 = 0x7ff8_0000_0000_0000;

pub const MigrationError = error{
    ActiveChunkBorrow,
    UnknownComponent,
    InvalidSchema,
    DuplicateFieldName,
    IncompatibleFieldType,
    UnsupportedLayout,
    LayoutOverflow,
    StrippedMetadata,
    InvalidDefaultValue,
    DuplicateComponentInBatch,
    MalformedMetadata,
    OutOfMemory,
};

pub const TargetFieldSpec = struct {
    name: []const u8,
    kind: ComponentFieldKind,
    offset: ?usize = null,
    default_value: ?FieldValue = null,
    byte_size: u32 = 0,
    align_bytes: u16 = 0,
    default_blob: ?[]const u8 = null,
};

pub const TargetComponentSchema = struct {
    comp_id: ?u32 = null,
    component_name: ?[]const u8 = null,
    fields: []const TargetFieldSpec,
    expected_stride: ?usize = null,
    expected_alignment: ?usize = null,
};

pub const FieldDiffAction = enum(u8) {
    unchanged = 0,
    reordered = 1,
    widened = 2,
    added = 3,
    removed = 4,
    incompatible_type = 5,
    invalid_layout = 6,
};

pub const FieldDiffItem = struct {
    name: []const u8,
    action: FieldDiffAction,
    old_index: ?usize = null,
    new_index: ?usize = null,
    old_kind: ?ComponentFieldKind = null,
    new_kind: ?ComponentFieldKind = null,
};

pub const SchemaDiffResult = struct {
    migratable: bool,
    changed: bool,
    old_stride: usize,
    new_stride: usize,
    old_alignment: usize,
    new_alignment: usize,
    old_schema_hash: [32]u8,
    new_schema_hash: [32]u8,
    copied_count: usize = 0,
    reordered_count: usize = 0,
    widened_count: usize = 0,
    added_count: usize = 0,
    removed_count: usize = 0,
    incompatible_count: usize = 0,
    first_error: ?MigrationError = null,
    first_error_field: ?[]const u8 = null,
    entries: []FieldDiffItem = &.{},

    pub fn deinit(self: *SchemaDiffResult, allocator: std.mem.Allocator) void {
        if (self.entries.len > 0) allocator.free(self.entries);
        self.* = undefined;
    }
};

pub const MigrationStats = struct {
    components_migrated: usize = 0,
    components_unchanged: usize = 0,
    chunks_migrated: usize = 0,
    entities_migrated: usize = 0,
    fields_copied: usize = 0,
    fields_reordered: usize = 0,
    fields_widened: usize = 0,
    fields_added: usize = 0,
    fields_removed: usize = 0,
    commit_tick: u64 = 0,
    last_schema_version: u64 = 0,
    last_schema_hash: [32]u8 = [_]u8{0} ** 32,
};

/// Returns true iff `from -> to` is a strictly lossless numeric widening with zero precision/range loss.
pub fn isSafeWidening(from: ComponentFieldKind, to: ComponentFieldKind) bool {
    if (from == to) return false;
    return switch (from) {
        .i8 => to == .i16 or to == .i32 or to == .i64 or to == .f32 or to == .f64,
        .i16 => to == .i32 or to == .i64 or to == .f32 or to == .f64,
        .i32 => to == .i64 or to == .f64,
        .u8 => to == .u16 or to == .u32 or to == .u64 or to == .i16 or to == .i32 or to == .i64 or to == .f32 or to == .f64,
        .u16 => to == .u32 or to == .u64 or to == .i32 or to == .i64 or to == .f32 or to == .f64,
        .u32 => to == .u64 or to == .i64 or to == .f64,
        .f32 => to == .f64,
        .f64, .i64, .u64, .bool, .fixed_blob => false,
    };
}

pub fn computeSchemaHash(
    name: []const u8,
    stride: usize,
    alignment: usize,
    specs: []const ComponentFieldSpec,
) [32]u8 {
    return ComponentSchema.computeSchemaHash(name, stride, alignment, specs);
}

fn alignUpChecked(val: usize, align_v: usize) MigrationError!usize {
    if (align_v == 0 or (align_v & (align_v - 1)) != 0) return error.InvalidSchema;
    const bumped = std.math.add(usize, val, align_v - 1) catch return error.LayoutOverflow;
    return bumped & ~(align_v - 1);
}

const FieldPlanKind = enum(u8) {
    copy,
    widen,
    add_default,
};

const FieldPlan = struct {
    kind: FieldPlanKind,
    old_index: usize = 0,
    old_kind: ComponentFieldKind = .u8,
    old_byte_size: u32 = 0,
    old_align_bytes: u16 = 0,
    new_kind: ComponentFieldKind = .u8,
    byte_size: u32 = 0,
    align_bytes: u16 = 0,
    new_offset: usize = 0,
    default_bytes: [8]u8 = [_]u8{0} ** 8,
    default_nonzero: bool = false,
    default_blob: ?[]const u8 = null,
};

const ComputedLayout = struct {
    stride: usize,
    alignment: usize,
    offsets: [MAX_FIELDS_PER_COMPONENT]usize = [_]usize{0} ** MAX_FIELDS_PER_COMPONENT,
    byte_sizes: [MAX_FIELDS_PER_COMPONENT]u32 = [_]u32{0} ** MAX_FIELDS_PER_COMPONENT,
    align_bytes: [MAX_FIELDS_PER_COMPONENT]u16 = [_]u16{0} ** MAX_FIELDS_PER_COMPONENT,
    default_bytes: [MAX_FIELDS_PER_COMPONENT][8]u8 = [_][8]u8{[_]u8{0} ** 8} ** MAX_FIELDS_PER_COMPONENT,
    default_nonzero: [MAX_FIELDS_PER_COMPONENT]bool = [_]bool{false} ** MAX_FIELDS_PER_COMPONENT,
    default_blobs: [MAX_FIELDS_PER_COMPONENT]?[]const u8 = [_]?[]const u8{null} ** MAX_FIELDS_PER_COMPONENT,
};

fn encodeDefaultBytes(kind: ComponentFieldKind, default_val: ?FieldValue, out: *[8]u8) MigrationError!bool {
    out.* = [_]u8{0} ** 8;
    const dv = default_val orelse return false;
    if (std.meta.activeTag(dv) != kind) return error.InvalidDefaultValue;
    if (kind == .fixed_blob) return false;
    var canonical_dv = dv;
    switch (canonical_dv) {
        .f32 => |v| {
            if (std.math.isNan(v)) canonical_dv = .{ .f32 = @bitCast(CANONICAL_QNAN_F32) };
        },
        .f64 => |v| {
            if (std.math.isNan(v)) canonical_dv = .{ .f64 = @bitCast(CANONICAL_QNAN_F64) };
        },
        else => {},
    }
    const sz = tweak_tx.encodeFieldValueBytes(canonical_dv, out);
    for (out[0..sz]) |b| {
        if (b != 0) return true;
    }
    return false;
}

fn validateAndComputeLayout(
    target_fields: []const TargetFieldSpec,
    expected_stride: ?usize,
    expected_alignment: ?usize,
) MigrationError!ComputedLayout {
    if (target_fields.len == 0) return error.InvalidSchema;
    if (target_fields.len > MAX_FIELDS_PER_COMPONENT) return error.UnsupportedLayout;

    var out = ComputedLayout{ .stride = 0, .alignment = 1 };
    var cursor: usize = 0;
    var max_align: usize = 1;

    for (target_fields, 0..) |fi, idx| {
        if (fi.name.len == 0) return error.InvalidSchema;
        for (target_fields[0..idx]) |prev| {
            if (std.mem.eql(u8, prev.name, fi.name)) return error.DuplicateFieldName;
        }
        var eff_byte_size: u32 = 0;
        var eff_align_bytes: u16 = 0;
        const f_align: usize = if (fi.kind == .fixed_blob) blk: {
            const ab = fixed_blob.validateBlobSpec(fi.byte_size, fi.align_bytes) catch return error.InvalidSchema;
            if (ab > 16) return error.UnsupportedLayout;
            eff_byte_size = fi.byte_size;
            eff_align_bytes = ab;
            break :blk ab;
        } else fi.kind.alignment();
        const f_size: usize = if (fi.kind == .fixed_blob) eff_byte_size else fi.kind.byteSize();
        const off = if (fi.offset) |explicit| blk: {
            if ((explicit % f_align) != 0) return error.InvalidSchema;
            if (explicit < cursor) return error.InvalidSchema;
            if (explicit > MAX_COMPONENT_STRIDE) return error.LayoutOverflow;
            break :blk explicit;
        } else try alignUpChecked(cursor, f_align);

        if (f_align > max_align) max_align = f_align;
        cursor = std.math.add(usize, off, f_size) catch return error.LayoutOverflow;
        if (cursor > MAX_COMPONENT_STRIDE) return error.LayoutOverflow;

        out.offsets[idx] = off;
        out.byte_sizes[idx] = eff_byte_size;
        out.align_bytes[idx] = eff_align_bytes;
        if (fi.kind == .fixed_blob) {
            const blob_def: ?[]const u8 = fi.default_blob orelse if (fi.default_value) |dv| blk: {
                if (dv != .fixed_blob) return error.InvalidDefaultValue;
                break :blk dv.fixed_blob;
            } else null;
            if (blob_def) |bd| {
                if (bd.len != eff_byte_size) return error.InvalidDefaultValue;
            }
            out.default_blobs[idx] = blob_def;
            out.default_nonzero[idx] = false;
        } else {
            out.default_nonzero[idx] = try encodeDefaultBytes(fi.kind, fi.default_value, &out.default_bytes[idx]);
        }
    }

    const stride = try alignUpChecked(cursor, max_align);
    if (stride == 0 or stride > MAX_COMPONENT_STRIDE) return error.LayoutOverflow;
    _ = std.math.mul(usize, CHUNK_CAP, stride) catch return error.LayoutOverflow;

    if (expected_alignment) |ea| {
        if (ea != max_align) return error.InvalidSchema;
    }
    if (expected_stride) |es| {
        if (es != stride) return error.InvalidSchema;
    }

    out.stride = stride;
    out.alignment = max_align;
    return out;
}

/// Classify the diff between a live `ComponentSchema` and a candidate `TargetFieldSpec` slice.
/// Performs full layout validation and reports per-field actions without mutating the world.
pub fn diffComponentSchema(
    allocator: std.mem.Allocator,
    old_schema: *const ComponentSchema,
    target_fields: []const TargetFieldSpec,
) MigrationError!SchemaDiffResult {
    if (old_schema.metadata_stripped) return error.StrippedMetadata;
    if (old_schema.fields.len == 0) return error.UnsupportedLayout;

    const layout = try validateAndComputeLayout(target_fields, null, null);

    var temp_specs: [MAX_FIELDS_PER_COMPONENT]ComponentFieldSpec = undefined;
    for (target_fields, 0..) |tf, i| {
        temp_specs[i] = .{
            .name = tf.name,
            .kind = tf.kind,
            .offset = layout.offsets[i],
            .byte_size = layout.byte_sizes[i],
            .align_bytes = layout.align_bytes[i],
        };
    }
    const new_hash = computeSchemaHash(old_schema.name, layout.stride, layout.alignment, temp_specs[0..target_fields.len]);

    var entries_list: std.ArrayListUnmanaged(FieldDiffItem) = .empty;
    errdefer entries_list.deinit(allocator);

    var res = SchemaDiffResult{
        .migratable = true,
        .changed = (old_schema.stride != layout.stride or
            old_schema.alignment != layout.alignment or
            old_schema.fields.len != target_fields.len),
        .old_stride = old_schema.stride,
        .new_stride = layout.stride,
        .old_alignment = old_schema.alignment,
        .new_alignment = layout.alignment,
        .old_schema_hash = old_schema.schema_hash,
        .new_schema_hash = new_hash,
    };

    for (target_fields, 0..) |tf, new_idx| {
        if (old_schema.findField(tf.name)) |old_idx| {
            const old_f = old_schema.fields[old_idx];
            if (old_f.kind == tf.kind and tf.kind == .fixed_blob) {
                const same_blob = (old_f.byte_size == layout.byte_sizes[new_idx] and old_f.fieldAlignment() == layout.align_bytes[new_idx]);
                const same_pos = (old_idx == new_idx and old_f.offset == layout.offsets[new_idx]);
                if (same_blob) {
                    res.copied_count += 1;
                    if (!same_pos) {
                        res.changed = true;
                        res.reordered_count += 1;
                    }
                    entries_list.append(allocator, .{ .name = tf.name, .action = if (same_pos) .unchanged else .reordered, .old_index = old_idx, .new_index = new_idx, .old_kind = old_f.kind, .new_kind = tf.kind }) catch return error.OutOfMemory;
                } else if (layout.byte_sizes[new_idx] >= old_f.byte_size and old_f.fieldAlignment() == layout.align_bytes[new_idx]) {
                    res.changed = true;
                    res.widened_count += 1;
                    entries_list.append(allocator, .{ .name = tf.name, .action = .widened, .old_index = old_idx, .new_index = new_idx, .old_kind = old_f.kind, .new_kind = tf.kind }) catch return error.OutOfMemory;
                } else {
                    res.changed = true;
                    res.migratable = false;
                    res.incompatible_count += 1;
                    if (res.first_error == null) {
                        res.first_error = error.IncompatibleFieldType;
                        res.first_error_field = tf.name;
                    }
                    entries_list.append(allocator, .{ .name = tf.name, .action = .incompatible_type, .old_index = old_idx, .new_index = new_idx, .old_kind = old_f.kind, .new_kind = tf.kind }) catch return error.OutOfMemory;
                }
            } else if (old_f.kind == tf.kind) {
                const same_pos = (old_idx == new_idx and old_f.offset == layout.offsets[new_idx]);
                if (same_pos) {
                    res.copied_count += 1;
                    entries_list.append(allocator, .{
                        .name = tf.name,
                        .action = .unchanged,
                        .old_index = old_idx,
                        .new_index = new_idx,
                        .old_kind = old_f.kind,
                        .new_kind = tf.kind,
                    }) catch return error.OutOfMemory;
                } else {
                    res.changed = true;
                    res.copied_count += 1;
                    res.reordered_count += 1;
                    entries_list.append(allocator, .{
                        .name = tf.name,
                        .action = .reordered,
                        .old_index = old_idx,
                        .new_index = new_idx,
                        .old_kind = old_f.kind,
                        .new_kind = tf.kind,
                    }) catch return error.OutOfMemory;
                }
            } else if (isSafeWidening(old_f.kind, tf.kind)) {
                res.changed = true;
                res.widened_count += 1;
                entries_list.append(allocator, .{
                    .name = tf.name,
                    .action = .widened,
                    .old_index = old_idx,
                    .new_index = new_idx,
                    .old_kind = old_f.kind,
                    .new_kind = tf.kind,
                }) catch return error.OutOfMemory;
            } else {
                res.changed = true;
                res.migratable = false;
                res.incompatible_count += 1;
                if (res.first_error == null) {
                    res.first_error = error.IncompatibleFieldType;
                    res.first_error_field = tf.name;
                }
                entries_list.append(allocator, .{
                    .name = tf.name,
                    .action = .incompatible_type,
                    .old_index = old_idx,
                    .new_index = new_idx,
                    .old_kind = old_f.kind,
                    .new_kind = tf.kind,
                }) catch return error.OutOfMemory;
            }
        } else {
            res.changed = true;
            res.added_count += 1;
            entries_list.append(allocator, .{
                .name = tf.name,
                .action = .added,
                .new_index = new_idx,
                .new_kind = tf.kind,
            }) catch return error.OutOfMemory;
        }
    }

    for (old_schema.fields, 0..) |of, old_idx| {
        var kept = false;
        for (target_fields) |tf| {
            if (std.mem.eql(u8, of.name, tf.name)) {
                kept = true;
                break;
            }
        }
        if (!kept) {
            res.changed = true;
            res.removed_count += 1;
            entries_list.append(allocator, .{
                .name = of.name,
                .action = .removed,
                .old_index = old_idx,
                .old_kind = of.kind,
            }) catch return error.OutOfMemory;
        }
    }

    res.entries = entries_list.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return res;
}

fn widenColumnElements(
    dst: []u8,
    src: []const u8,
    len: usize,
    from_kind: ComponentFieldKind,
    to_kind: ComponentFieldKind,
) void {
    @setFloatMode(.strict);
    const src_sz = from_kind.byteSize();
    const dst_sz = to_kind.byteSize();
    for (0..len) |r| {
        const s = src[r * src_sz .. (r + 1) * src_sz];
        const d = dst[r * dst_sz .. (r + 1) * dst_sz];
        switch (from_kind) {
            .i8 => {
                const v: i8 = @bitCast(s[0]);
                switch (to_kind) {
                    .i16 => std.mem.writeInt(i16, d[0..2], v, .little),
                    .i32 => std.mem.writeInt(i32, d[0..4], v, .little),
                    .i64 => std.mem.writeInt(i64, d[0..8], v, .little),
                    .f32 => std.mem.writeInt(u32, d[0..4], @bitCast(@as(f32, @floatFromInt(v))), .little),
                    .f64 => std.mem.writeInt(u64, d[0..8], @bitCast(@as(f64, @floatFromInt(v))), .little),
                    else => unreachable,
                }
            },
            .i16 => {
                const v = std.mem.readInt(i16, s[0..2], .little);
                switch (to_kind) {
                    .i32 => std.mem.writeInt(i32, d[0..4], v, .little),
                    .i64 => std.mem.writeInt(i64, d[0..8], v, .little),
                    .f32 => std.mem.writeInt(u32, d[0..4], @bitCast(@as(f32, @floatFromInt(v))), .little),
                    .f64 => std.mem.writeInt(u64, d[0..8], @bitCast(@as(f64, @floatFromInt(v))), .little),
                    else => unreachable,
                }
            },
            .i32 => {
                const v = std.mem.readInt(i32, s[0..4], .little);
                switch (to_kind) {
                    .i64 => std.mem.writeInt(i64, d[0..8], v, .little),
                    .f64 => std.mem.writeInt(u64, d[0..8], @bitCast(@as(f64, @floatFromInt(v))), .little),
                    else => unreachable,
                }
            },
            .u8 => {
                const v: u8 = s[0];
                switch (to_kind) {
                    .u16 => std.mem.writeInt(u16, d[0..2], v, .little),
                    .u32 => std.mem.writeInt(u32, d[0..4], v, .little),
                    .u64 => std.mem.writeInt(u64, d[0..8], v, .little),
                    .i16 => std.mem.writeInt(i16, d[0..2], v, .little),
                    .i32 => std.mem.writeInt(i32, d[0..4], v, .little),
                    .i64 => std.mem.writeInt(i64, d[0..8], v, .little),
                    .f32 => std.mem.writeInt(u32, d[0..4], @bitCast(@as(f32, @floatFromInt(v))), .little),
                    .f64 => std.mem.writeInt(u64, d[0..8], @bitCast(@as(f64, @floatFromInt(v))), .little),
                    else => unreachable,
                }
            },
            .u16 => {
                const v = std.mem.readInt(u16, s[0..2], .little);
                switch (to_kind) {
                    .u32 => std.mem.writeInt(u32, d[0..4], v, .little),
                    .u64 => std.mem.writeInt(u64, d[0..8], v, .little),
                    .i32 => std.mem.writeInt(i32, d[0..4], v, .little),
                    .i64 => std.mem.writeInt(i64, d[0..8], v, .little),
                    .f32 => std.mem.writeInt(u32, d[0..4], @bitCast(@as(f32, @floatFromInt(v))), .little),
                    .f64 => std.mem.writeInt(u64, d[0..8], @bitCast(@as(f64, @floatFromInt(v))), .little),
                    else => unreachable,
                }
            },
            .u32 => {
                const v = std.mem.readInt(u32, s[0..4], .little);
                switch (to_kind) {
                    .u64 => std.mem.writeInt(u64, d[0..8], v, .little),
                    .i64 => std.mem.writeInt(i64, d[0..8], v, .little),
                    .f64 => std.mem.writeInt(u64, d[0..8], @bitCast(@as(f64, @floatFromInt(v))), .little),
                    else => unreachable,
                }
            },
            .f32 => {
                const fv: f32 = @bitCast(std.mem.readInt(u32, s[0..4], .little));
                const out_bits: u64 = if (std.math.isNan(fv))
                    CANONICAL_QNAN_F64
                else
                    @bitCast(@as(f64, @floatCast(fv)));
                std.mem.writeInt(u64, d[0..8], out_bits, .little);
            },
            else => unreachable,
        }
    }
}

const ValidatedTarget = struct {
    comp_id: u32,
    changed: bool,
    new_stride: usize,
    new_alignment: usize,
    field_count: usize,
    fields_copied: usize,
    fields_reordered: usize,
    fields_widened: usize,
    fields_added: usize,
    fields_removed: usize,
    plans: [MAX_FIELDS_PER_COMPONENT]FieldPlan = undefined,
};

const StagedChunkColumn = struct {
    col: *DynamicColumn,
    new_data: []u8,
    new_field_buffers: [][]align(16) u8,
    live_rows: usize,

    fn freeStaged(self: StagedChunkColumn, allocator: std.mem.Allocator) void {
        for (self.new_field_buffers) |fb| allocator.free(fb);
        if (self.new_field_buffers.len > 0) allocator.free(self.new_field_buffers);
        allocator.free(self.new_data);
    }
};

const StagedComponent = struct {
    comp_id: u32,
    is_noop: bool = false,
    new_stride: usize = 0,
    new_alignment: usize = 1,
    new_schema_hash: [32]u8 = [_]u8{0} ** 32,
    new_specs: []ComponentFieldSpec = &.{},
    chunks: []StagedChunkColumn = &.{},
    entities_migrated: usize = 0,

    fn freeStaged(self: StagedComponent, allocator: std.mem.Allocator) void {
        if (self.is_noop) return;
        for (self.chunks) |sc| sc.freeStaged(allocator);
        if (self.chunks.len > 0) allocator.free(self.chunks);
        for (self.new_specs) |f| allocator.free(f.name);
        if (self.new_specs.len > 0) allocator.free(self.new_specs);
    }
};

fn resolveTargetCompId(world: *const DynamicEcsWorld, target: TargetComponentSchema) MigrationError!u32 {
    if (target.comp_id) |cid| {
        if (cid >= world.schemas.items.len) return error.UnknownComponent;
        if (target.component_name) |cname| {
            if (!std.mem.eql(u8, world.schemas.items[cid].name, cname)) return error.UnknownComponent;
        }
        return cid;
    }
    if (target.component_name) |cname| {
        return world.findComponentByName(cname) orelse error.UnknownComponent;
    }
    return error.UnknownComponent;
}

fn validateSingleTarget(world: *const DynamicEcsWorld, target: TargetComponentSchema) MigrationError!ValidatedTarget {
    const comp_id = try resolveTargetCompId(world, target);
    const old_schema = &world.schemas.items[comp_id];
    if (old_schema.metadata_stripped) return error.StrippedMetadata;
    if (old_schema.fields.len == 0) return error.UnsupportedLayout;

    // Borrow Safety Guard BEFORE any allocation or mutation!
    if (world.hasActiveBorrowsForComponent(comp_id)) return error.ActiveChunkBorrow;

    const layout = try validateAndComputeLayout(
        target.fields,
        target.expected_stride,
        target.expected_alignment,
    );

    var vt = ValidatedTarget{
        .comp_id = comp_id,
        .changed = (old_schema.stride != layout.stride or
            old_schema.alignment != layout.alignment or
            old_schema.fields.len != target.fields.len),
        .new_stride = layout.stride,
        .new_alignment = layout.alignment,
        .field_count = target.fields.len,
        .fields_copied = 0,
        .fields_reordered = 0,
        .fields_widened = 0,
        .fields_added = 0,
        .fields_removed = 0,
    };

    for (target.fields, 0..) |tf, new_idx| {
        if (old_schema.findField(tf.name)) |old_idx| {
            const old_f = old_schema.fields[old_idx];
            if (old_f.kind == tf.kind and tf.kind == .fixed_blob) {
                const new_bs = layout.byte_sizes[new_idx];
                const new_ab = layout.align_bytes[new_idx];
                const same_blob = (old_f.byte_size == new_bs and old_f.fieldAlignment() == new_ab);
                if (same_blob) {
                    const same_pos = (old_idx == new_idx and old_f.offset == layout.offsets[new_idx]);
                    if (!same_pos) {
                        vt.changed = true;
                        vt.fields_reordered += 1;
                    }
                    vt.fields_copied += 1;
                    vt.plans[new_idx] = .{
                        .kind = .copy,
                        .old_index = old_idx,
                        .old_kind = old_f.kind,
                        .old_byte_size = old_f.byte_size,
                        .old_align_bytes = old_f.align_bytes,
                        .new_kind = tf.kind,
                        .byte_size = new_bs,
                        .align_bytes = new_ab,
                        .new_offset = layout.offsets[new_idx],
                    };
                } else if (new_bs >= old_f.byte_size and old_f.fieldAlignment() == new_ab) {
                    vt.changed = true;
                    vt.fields_widened += 1;
                    vt.plans[new_idx] = .{
                        .kind = .widen,
                        .old_index = old_idx,
                        .old_kind = old_f.kind,
                        .old_byte_size = old_f.byte_size,
                        .old_align_bytes = old_f.align_bytes,
                        .new_kind = tf.kind,
                        .byte_size = new_bs,
                        .align_bytes = new_ab,
                        .new_offset = layout.offsets[new_idx],
                        .default_blob = layout.default_blobs[new_idx],
                    };
                } else {
                    return error.IncompatibleFieldType;
                }
            } else if (old_f.kind == tf.kind) {
                const same_pos = (old_idx == new_idx and old_f.offset == layout.offsets[new_idx]);
                if (!same_pos) {
                    vt.changed = true;
                    vt.fields_reordered += 1;
                }
                vt.fields_copied += 1;
                vt.plans[new_idx] = .{
                    .kind = .copy,
                    .old_index = old_idx,
                    .old_kind = old_f.kind,
                    .new_kind = tf.kind,
                    .new_offset = layout.offsets[new_idx],
                };
            } else if (isSafeWidening(old_f.kind, tf.kind)) {
                vt.changed = true;
                vt.fields_widened += 1;
                vt.plans[new_idx] = .{
                    .kind = .widen,
                    .old_index = old_idx,
                    .old_kind = old_f.kind,
                    .new_kind = tf.kind,
                    .new_offset = layout.offsets[new_idx],
                };
            } else {
                return error.IncompatibleFieldType;
            }
        } else {
            vt.changed = true;
            vt.fields_added += 1;
            vt.plans[new_idx] = .{
                .kind = .add_default,
                .new_kind = tf.kind,
                .byte_size = layout.byte_sizes[new_idx],
                .align_bytes = layout.align_bytes[new_idx],
                .new_offset = layout.offsets[new_idx],
                .default_bytes = layout.default_bytes[new_idx],
                .default_nonzero = layout.default_nonzero[new_idx],
                .default_blob = layout.default_blobs[new_idx],
            };
        }
    }

    for (old_schema.fields) |of| {
        var kept = false;
        for (target.fields) |tf| {
            if (std.mem.eql(u8, of.name, tf.name)) {
                kept = true;
                break;
            }
        }
        if (!kept) {
            vt.changed = true;
            vt.fields_removed += 1;
        }
    }

    return vt;
}

fn stageComponentMigration(
    world: *DynamicEcsWorld,
    target: TargetComponentSchema,
    vt: *const ValidatedTarget,
) MigrationError!StagedComponent {
    if (!vt.changed) {
        return .{ .comp_id = vt.comp_id, .is_noop = true };
    }

    const alloc = world.allocator;
    const comp_name = world.schemas.items[vt.comp_id].name;

    // 1. Allocate new owned `ComponentFieldSpec` array and field names
    const new_specs = alloc.alloc(ComponentFieldSpec, vt.field_count) catch return error.OutOfMemory;
    var specs_built: usize = 0;
    errdefer {
        for (0..specs_built) |k| alloc.free(new_specs[k].name);
        alloc.free(new_specs);
    }
    for (target.fields, 0..) |tf, fi| {
        const dup_name = alloc.dupe(u8, tf.name) catch return error.OutOfMemory;
        new_specs[fi] = .{
            .name = dup_name,
            .kind = tf.kind,
            .offset = vt.plans[fi].new_offset,
            .byte_size = vt.plans[fi].byte_size,
            .align_bytes = vt.plans[fi].align_bytes,
        };
        specs_built += 1;
    }
    const new_hash = computeSchemaHash(comp_name, vt.new_stride, vt.new_alignment, new_specs);

    // 2. Count EVERY chunk (including empty chunks) holding `comp_id` so ZERO stale `field_specs` survive
    const comp_bit = DynamicEcsWorld.maskFor(vt.comp_id);
    var chunk_total: usize = 0;
    for (world.archetypes.items) |*arch| {
        if ((arch.mask & comp_bit) != 0) {
            chunk_total += arch.chunks.items.len;
        }
    }

    var staged_chunks: []StagedChunkColumn = &.{};
    if (chunk_total > 0) {
        staged_chunks = alloc.alloc(StagedChunkColumn, chunk_total) catch return error.OutOfMemory;
    }
    var chunks_built: usize = 0;
    errdefer {
        for (0..chunks_built) |k| staged_chunks[k].freeStaged(alloc);
        if (staged_chunks.len > 0) alloc.free(staged_chunks);
    }

    var entities_migrated: usize = 0;
    for (world.archetypes.items) |*arch| {
        if ((arch.mask & comp_bit) == 0) continue;
        for (arch.chunks.items) |chunk| {
            const col = chunk.findColumn(vt.comp_id) orelse return error.UnsupportedLayout;

            // Allocate staged AoS `col.data` (`CHUNK_CAP * new_stride`)
            const new_data = alloc.alloc(u8, CHUNK_CAP * vt.new_stride) catch return error.OutOfMemory;
            errdefer alloc.free(new_data);
            @memset(new_data, 0);

            // Allocate staged 16B-aligned SoA `field_buffers`
            const new_fbufs = alloc.alloc([]align(16) u8, vt.field_count) catch return error.OutOfMemory;
            var fb_built: usize = 0;
            errdefer {
                for (0..fb_built) |fk| alloc.free(new_fbufs[fk]);
                alloc.free(new_fbufs);
            }

            const live_rows = chunk.len;
            for (0..vt.field_count) |fi| {
                const plan = vt.plans[fi];
                if ((plan.kind == .copy or plan.kind == .widen) and plan.old_index >= col.field_buffers.len) {
                    return error.UnsupportedLayout;
                }
                const fsz: usize = if (plan.new_kind == .fixed_blob)
                    fixed_blob.colStride(plan.byte_size, plan.align_bytes)
                else
                    plan.new_kind.byteSize();
                const fb = alloc.alignedAlloc(u8, .@"16", CHUNK_CAP * fsz) catch return error.OutOfMemory;
                @memset(fb, 0);

                if (live_rows > 0) {
                    if (plan.new_kind == .fixed_blob) {
                        switch (plan.kind) {
                            .copy, .widen => {
                                const old_fb = col.field_buffers[plan.old_index];
                                fixed_blob.copyOrGrowBlobColumn(
                                    fb,
                                    plan.byte_size,
                                    plan.align_bytes,
                                    old_fb,
                                    plan.old_byte_size,
                                    plan.old_align_bytes,
                                    live_rows,
                                    plan.default_blob,
                                ) catch return error.InvalidSchema;
                            },
                            .add_default => {
                                fixed_blob.initBlobDefaultRows(
                                    fb,
                                    plan.byte_size,
                                    plan.align_bytes,
                                    live_rows,
                                    plan.default_blob,
                                ) catch return error.InvalidDefaultValue;
                            },
                        }
                    } else switch (plan.kind) {
                        .copy => {
                            const old_fb = col.field_buffers[plan.old_index];
                            @memcpy(fb[0 .. live_rows * fsz], old_fb[0 .. live_rows * fsz]);
                        },
                        .widen => {
                            const old_fb = col.field_buffers[plan.old_index];
                            widenColumnElements(fb, old_fb, live_rows, plan.old_kind, plan.new_kind);
                        },
                        .add_default => {
                            if (plan.default_nonzero) {
                                for (0..live_rows) |row| {
                                    @memcpy(fb[row * fsz .. (row + 1) * fsz], plan.default_bytes[0..fsz]);
                                }
                            }
                        },
                    }
                }

                new_fbufs[fi] = fb;
                fb_built += 1;
            }

            // Populate AoS `new_data` identically from SoA `new_fbufs` for all live rows
            for (0..live_rows) |row| {
                const row_base = row * vt.new_stride;
                for (new_specs, 0..) |spec, fi| {
                    const fsz = spec.fieldByteSize();
                    const cstride = spec.fieldColStride();
                    @memcpy(
                        new_data[row_base + spec.offset .. row_base + spec.offset + fsz],
                        new_fbufs[fi][row * cstride .. row * cstride + fsz],
                    );
                }
            }

            staged_chunks[chunks_built] = .{
                .col = col,
                .new_data = new_data,
                .new_field_buffers = new_fbufs,
                .live_rows = live_rows,
            };
            chunks_built += 1;
            entities_migrated += live_rows;
        }
    }

    return .{
        .comp_id = vt.comp_id,
        .is_noop = false,
        .new_stride = vt.new_stride,
        .new_alignment = vt.new_alignment,
        .new_schema_hash = new_hash,
        .new_specs = new_specs,
        .chunks = staged_chunks,
        .entities_migrated = entities_migrated,
    };
}

/// Atomically migrate one or more registered components in place across ALL archetypes and chunks
/// of `world`. All-or-nothing across the entire batch: any borrow conflict, incompatible schema,
/// or OOM during staging rolls back cleanly leaving `world` 100% untouched.
pub fn applyBatchSchemaMigrations(
    world: *DynamicEcsWorld,
    targets: []const TargetComponentSchema,
) MigrationError!MigrationStats {
    if (targets.len == 0) return .{};
    if (targets.len > 64) return error.UnsupportedLayout;

    // Heap-allocate `validated` so stack frame stays tiny even on 512 KB worker threads.
    const alloc = world.allocator;
    const validated = alloc.alloc(ValidatedTarget, targets.len) catch return error.OutOfMemory;
    defer alloc.free(validated);

    // Phase 0 (Pre-validation & Borrow Guard — ZERO mutations)
    var seen_mask: u64 = 0;
    var changed_mask: u64 = 0;
    var any_changed = false;

    for (targets, 0..) |t, i| {
        const vt = try validateSingleTarget(world, t);
        const bit = DynamicEcsWorld.maskFor(vt.comp_id);
        if ((seen_mask & bit) != 0) return error.DuplicateComponentInBatch;
        seen_mask |= bit;
        validated[i] = vt;
        if (vt.changed) {
            any_changed = true;
            changed_mask |= bit;
        }
    }

    if (!any_changed) {
        const last_cid = validated[targets.len - 1].comp_id;
        return .{
            .components_unchanged = targets.len,
            .commit_tick = world.currentTick(),
            .last_schema_version = world.schemas.items[last_cid].schema_version,
            .last_schema_hash = world.schemas.items[last_cid].schema_hash,
        };
    }

    // Acquire write borrows in deterministic canonical order across ALL affected columns
    // BEFORE reading/staging buffers and release via `defer` AFTER Phase 2 commits!
    var locked_cols: std.ArrayListUnmanaged(*DynamicColumn) = .empty;
    defer {
        var li = locked_cols.items.len;
        while (li > 0) {
            li -= 1;
            locked_cols.items[li].releaseWrite();
        }
        locked_cols.deinit(alloc);
    }
    for (world.archetypes.items) |*arch| {
        if ((arch.mask & changed_mask) == 0) continue;
        for (arch.chunks.items) |chunk| {
            for (0..world.schemas.items.len) |ci| {
                const cid: u32 = @intCast(ci);
                if ((changed_mask & DynamicEcsWorld.maskFor(cid)) == 0) continue;
                const col = chunk.findColumn(cid) orelse continue;
                col.acquireWrite() catch return error.ActiveChunkBorrow;
                locked_cols.append(alloc, col) catch {
                    col.releaseWrite();
                    return error.OutOfMemory;
                };
            }
        }
    }

    // Phase 1 (Prepare / Stage — ALL allocations occur here; 100% OOM rollback via `errdefer`)
    const staged = alloc.alloc(StagedComponent, targets.len) catch return error.OutOfMemory;
    var staged_built: usize = 0;
    var committed = false;
    errdefer if (!committed) {
        for (0..staged_built) |k| staged[k].freeStaged(alloc);
        alloc.free(staged);
    };

    for (targets, 0..) |t, i| {
        staged[i] = try stageComponentMigration(world, t, &validated[i]);
        staged_built += 1;
    }

    // Phase 2 (Commit — INFALLIBLE: zero allocations, zero error returns)
    committed = true;
    const commit_tick = world.nextTick();
    var stats = MigrationStats{ .commit_tick = commit_tick };

    for (staged, 0..) |sc, i| {
        const vt = validated[i];
        if (sc.is_noop) {
            stats.components_unchanged += 1;
            continue;
        }
        const schema = &world.schemas.items[sc.comp_id];
        const old_fields = schema.fields;

        schema.stride = sc.new_stride;
        schema.alignment = sc.new_alignment;
        schema.fields = sc.new_specs;
        schema.schema_version +|= 1;
        schema.schema_hash = sc.new_schema_hash;

        for (sc.chunks) |chunk_col| {
            const old_bufs = chunk_col.col.swapBuffersAtomic(
                sc.new_stride,
                chunk_col.new_data,
                sc.new_specs,
                chunk_col.new_field_buffers,
                commit_tick,
            );
            if (old_bufs.owns_field_buffers) {
                for (old_bufs.field_buffers) |old_fb| alloc.free(old_fb);
            }
            if (old_bufs.field_buffers.len > 0) alloc.free(old_bufs.field_buffers);
            if (old_bufs.owns_data) alloc.free(old_bufs.data);
        }

        for (old_fields) |of| alloc.free(of.name);
        if (old_fields.len > 0) alloc.free(old_fields);
        if (sc.chunks.len > 0) alloc.free(sc.chunks);

        stats.components_migrated += 1;
        stats.chunks_migrated += sc.chunks.len;
        stats.entities_migrated += sc.entities_migrated;
        stats.fields_copied += vt.fields_copied;
        stats.fields_reordered += vt.fields_reordered;
        stats.fields_widened += vt.fields_widened;
        stats.fields_added += vt.fields_added;
        stats.fields_removed += vt.fields_removed;
        stats.last_schema_version = schema.schema_version;
        stats.last_schema_hash = schema.schema_hash;
    }

    alloc.free(staged);
    return stats;
}

/// Migrate a single component by `comp_id` in place across all live entities & chunks.
pub fn migrateComponentInPlace(
    world: *DynamicEcsWorld,
    comp_id: u32,
    target_fields: []const TargetFieldSpec,
) MigrationError!MigrationStats {
    const single = [_]TargetComponentSchema{.{
        .comp_id = comp_id,
        .fields = target_fields,
    }};
    return applyBatchSchemaMigrations(world, &single);
}

/// Migrate a single component by registered name in place across all live entities & chunks.
pub fn migrateComponentByNameInPlace(
    world: *DynamicEcsWorld,
    component_name: []const u8,
    target_fields: []const TargetFieldSpec,
) MigrationError!MigrationStats {
    const single = [_]TargetComponentSchema{.{
        .component_name = component_name,
        .fields = target_fields,
    }};
    return applyBatchSchemaMigrations(world, &single);
}

fn jsonOptUsizeStrict(obj: std.json.ObjectMap, key: []const u8) MigrationError!?usize {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .null => null,
        .integer => |iv| if (iv >= 0) std.math.cast(usize, iv) orelse return error.MalformedMetadata else return error.MalformedMetadata,
        .number_string => |ns| std.fmt.parseInt(usize, ns, 10) catch return error.MalformedMetadata,
        else => return error.MalformedMetadata,
    };
}

fn jsonDefaultToFieldValue(kind: ComponentFieldKind, v: std.json.Value) MigrationError!?FieldValue {
    const raw: tweak_tx.TweakRawValue = switch (v) {
        .null => return null,
        .bool => |b| .{ .boolean = b },
        .integer => |iv| .{ .int = iv },
        .float => |fv| .{ .float = fv },
        .string => |s| blk: {
            if (kind == .u64 or kind == .u32 or kind == .u16 or kind == .u8) {
                if (std.fmt.parseInt(u64, s, 10)) |uv| break :blk .{ .uint = uv } else |_| {}
            }
            if (std.fmt.parseInt(i64, s, 10)) |iv| break :blk .{ .int = iv } else |_| {}
            if (std.fmt.parseInt(u64, s, 10)) |uv| break :blk .{ .uint = uv } else |_| {}
            return error.InvalidDefaultValue;
        },
        .number_string => |ns| blk: {
            if (std.fmt.parseInt(i64, ns, 10)) |iv| break :blk .{ .int = iv } else |_| {}
            if (std.fmt.parseInt(u64, ns, 10)) |uv| break :blk .{ .uint = uv } else |_| {}
            if (std.fmt.parseFloat(f64, ns)) |fv| break :blk .{ .float = fv } else |_| {}
            return error.InvalidDefaultValue;
        },
        else => return error.InvalidDefaultValue,
    };
    return tweak_tx.coerceTweakValue(kind, raw) catch return error.InvalidDefaultValue;
}

fn appendTmetaTargetsFromArray(
    world: *const DynamicEcsWorld,
    a: std.mem.Allocator,
    items: []const std.json.Value,
    from_types: bool,
    seen_comp_mask: *u64,
    targets: *std.ArrayListUnmanaged(TargetComponentSchema),
) MigrationError!void {
    for (items) |item| {
        if (item != .object) continue;
        const obj = item.object;
        const name_v = obj.get("name") orelse continue;
        if (name_v != .string or name_v.string.len == 0) continue;

        const is_comp = (!from_types) or
            (if (obj.get("isComponent")) |v| (v == .bool and v.bool) else false) or
            (if (obj.get("kind")) |v| (v == .string and std.mem.eql(u8, v.string, "component")) else false) or
            (obj.get("componentId") != null);
        if (!is_comp) continue;

        const comp_id = world.findComponentByName(name_v.string) orelse continue;
        const comp_bit = DynamicEcsWorld.maskFor(comp_id);
        const fields_v = obj.get("fields") orelse {
            if (from_types or (seen_comp_mask.* & comp_bit) != 0) continue;
            return error.InvalidSchema;
        };
        if (fields_v != .array or fields_v.array.items.len == 0) {
            if ((seen_comp_mask.* & comp_bit) != 0) continue;
            return error.InvalidSchema;
        }
        if ((seen_comp_mask.* & comp_bit) != 0) continue;

        const tfields = a.alloc(TargetFieldSpec, fields_v.array.items.len) catch return error.OutOfMemory;
        for (fields_v.array.items, 0..) |fval, fi| {
            if (fval != .object) return error.MalformedMetadata;
            const fo = fval.object;
            const fname_v = fo.get("name") orelse return error.InvalidSchema;
            const ftype_v = fo.get("type") orelse fo.get("kind") orelse return error.InvalidSchema;
            if (fname_v != .string or ftype_v != .string) return error.InvalidSchema;
            const fkind = ComponentFieldKind.fromName(ftype_v.string) orelse return error.IncompatibleFieldType;
            const foff = try jsonOptUsizeStrict(fo, "offset");
            const fbsz = if (fkind == .fixed_blob) (try jsonOptUsizeStrict(fo, "byteSize")) orelse (try jsonOptUsizeStrict(fo, "byte_size")) orelse 0 else 0;
            const fab = if (fkind == .fixed_blob) (try jsonOptUsizeStrict(fo, "alignBytes")) orelse (try jsonOptUsizeStrict(fo, "align_bytes")) orelse 0 else 0;
            const fdef: ?FieldValue = if (fkind != .fixed_blob) (if (fo.get("defaultVal")) |dv| try jsonDefaultToFieldValue(fkind, dv) else null) else null;
            tfields[fi] = .{
                .name = fname_v.string,
                .kind = fkind,
                .offset = foff,
                .default_value = fdef,
                .byte_size = std.math.cast(u32, fbsz) orelse return error.LayoutOverflow,
                .align_bytes = std.math.cast(u16, fab) orelse return error.LayoutOverflow,
            };
        }

        const exp_stride = try jsonOptUsizeStrict(obj, "stride");
        const exp_align = (try jsonOptUsizeStrict(obj, "align")) orelse (try jsonOptUsizeStrict(obj, "alignment"));
        seen_comp_mask.* |= comp_bit;
        targets.append(a, .{
            .comp_id = comp_id,
            .component_name = name_v.string,
            .fields = tfields,
            .expected_stride = exp_stride,
            .expected_alignment = exp_align,
        }) catch return error.OutOfMemory;
    }
}

/// Parse a canonical `tsfg.tmeta` envelope (or `tsfg.unified-tmeta` JSON) and atomically migrate
/// every matching registered component in `world` using its reflected field layouts and defaults.
/// Merges BOTH `"types"` (`isComponent`) and `"components"` and fails closed if any registered
/// live component disappears from `.tmeta`.
pub fn applyTmetaSchemaMigrations(
    world: *DynamicEcsWorld,
    scratch_allocator: std.mem.Allocator,
    tmeta_bytes: []const u8,
) MigrationError!MigrationStats {
    var arena = std.heap.ArenaAllocator.init(scratch_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, tmeta_bytes, .{}) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedMetadata;
    };
    if (parsed.value != .object) return error.MalformedMetadata;

    var root = parsed.value.object;
    if (root.get("family")) |fv| {
        if (fv == .string and std.mem.eql(u8, fv.string, "tsfg.tmeta")) {
            const pay_v = root.get("payload") orelse return error.MalformedMetadata;
            if (pay_v != .string) return error.MalformedMetadata;
            const inner = std.json.parseFromSlice(std.json.Value, a, pay_v.string, .{}) catch |err| {
                return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedMetadata;
            };
            if (inner.value != .object) return error.MalformedMetadata;
            root = inner.value.object;
        }
    }

    var targets: std.ArrayListUnmanaged(TargetComponentSchema) = .empty;
    var seen_comp_mask: u64 = 0;
    var saw_section = false;

    if (root.get("types")) |tv| {
        if (tv != .array) return error.MalformedMetadata;
        saw_section = true;
        try appendTmetaTargetsFromArray(world, a, tv.array.items, true, &seen_comp_mask, &targets);
    }
    if (root.get("components")) |cv| {
        if (cv != .array) return error.MalformedMetadata;
        saw_section = true;
        try appendTmetaTargetsFromArray(world, a, cv.array.items, false, &seen_comp_mask, &targets);
    }
    if (!saw_section) return .{};

    // Fail closed if any live registered structured component disappeared from `.tmeta`!
    for (world.schemas.items, 0..) |sch, ci| {
        const cid: u32 = @intCast(ci);
        if (sch.fields.len == 0 or sch.metadata_stripped) continue;
        const bit = DynamicEcsWorld.maskFor(cid);
        if ((seen_comp_mask & bit) == 0) {
            return error.UnknownComponent;
        }
    }

    return applyBatchSchemaMigrations(world, targets.items);
}
