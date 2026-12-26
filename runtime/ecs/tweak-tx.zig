// SPDX-License-Identifier: MIT
//! Transactional Dual-Layer Parameter Tweaking (`DynamicEcsWorld.applyComponentTweaks`).
//! Phase A: sort & deduplicate `(comp_id, arch_idx, chunk_idx)` targets, acquire `col.acquireWrite()`
//! on every affected `DynamicColumn`, and validate component/metadata/field/handle/type-range
//! before touching memory. On any error, release all locks with zero bytes written.
//! Phase B: write validated fixed-width scalar bytes into `col.field_buffers[field_idx]` AND call
//! `col.syncRowToPacked(row)` so 16-byte-aligned SoA SIMD buffers and packed AoS `col.data` stay
//! bit-exact in sync, then release all locks.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");

const EcsError = legacy.EcsError;
const EntityHandle = legacy.EntityHandle;
const ComponentFieldKind = storage.ComponentFieldKind;
const FieldValue = storage.FieldValue;
const DynamicColumn = storage.DynamicColumn;
const DynamicChunk = storage.DynamicChunk;
const DynamicEcsWorld = storage.DynamicEcsWorld;

pub const TweakRawValue = union(enum) {
    typed: FieldValue,
    float: f64,
    int: i64,
    uint: u64,
    boolean: bool,
    invalid_type: void,
};

pub const ComponentFieldTweak = struct {
    entity: EntityHandle,
    component_name: ?[]const u8 = null,
    comp_id: ?u32 = null,
    field_name: ?[]const u8 = null,
    field_index: ?usize = null,
    value: TweakRawValue,
};

pub const TweakTxStats = struct {
    applied_count: usize = 0,
    locked_columns: usize = 0,
    change_tick: u64 = 0,
};

pub fn tweakErrorCode(err: EcsError) []const u8 {
    return switch (err) {
        error.BorrowConflict => "r01-t-borrow-conflict",
        error.UnknownComponent, error.ComponentMissing => "r09-tweak-unknown-component",
        error.StrippedMetadata => "r09-tweak-stripped-metadata",
        error.UnknownField, error.FieldOutOfBounds => "r09-tweak-unknown-field",
        error.StaleEntity => "r01-t-invalid-handle",
        error.TweakTypeRange, error.FieldTypeMismatch => "r09-tweak-type-range",
        else => @errorName(err),
    };
}

pub fn coerceTweakValue(kind: ComponentFieldKind, raw: TweakRawValue) EcsError!FieldValue {
    switch (raw) {
        .typed => |fv| {
            if (std.meta.activeTag(fv) != kind) return error.TweakTypeRange;
            switch (fv) {
                .f32 => |v| if (!std.math.isFinite(v)) return error.TweakTypeRange,
                .f64 => |v| if (!std.math.isFinite(v)) return error.TweakTypeRange,
                else => {},
            }
            return fv;
        },
        .boolean => |b| {
            if (kind != .bool) return error.TweakTypeRange;
            return .{ .bool = b };
        },
        .float => |f| {
            if (kind == .bool) return error.TweakTypeRange;
            if (!std.math.isFinite(f)) return error.TweakTypeRange;
            switch (kind) {
                .f64 => return .{ .f64 = f },
                .f32 => {
                    if (@abs(f) > @as(f64, std.math.floatMax(f32))) return error.TweakTypeRange;
                    const v: f32 = @floatCast(f);
                    if (!std.math.isFinite(v)) return error.TweakTypeRange;
                    return .{ .f32 = v };
                },
                .i8 => {
                    if (@trunc(f) != f or f < -128.0 or f > 127.0) return error.TweakTypeRange;
                    return .{ .i8 = @intFromFloat(f) };
                },
                .u8 => {
                    if (@trunc(f) != f or f < 0.0 or f > 255.0) return error.TweakTypeRange;
                    return .{ .u8 = @intFromFloat(f) };
                },
                .i16 => {
                    if (@trunc(f) != f or f < -32768.0 or f > 32767.0) return error.TweakTypeRange;
                    return .{ .i16 = @intFromFloat(f) };
                },
                .u16 => {
                    if (@trunc(f) != f or f < 0.0 or f > 65535.0) return error.TweakTypeRange;
                    return .{ .u16 = @intFromFloat(f) };
                },
                .i32 => {
                    if (@trunc(f) != f or f < -2147483648.0 or f > 2147483647.0) return error.TweakTypeRange;
                    return .{ .i32 = @intFromFloat(f) };
                },
                .u32 => {
                    if (@trunc(f) != f or f < 0.0 or f > 4294967295.0) return error.TweakTypeRange;
                    return .{ .u32 = @intFromFloat(f) };
                },
                .i64 => {
                    if (@trunc(f) != f or f < -9223372036854775808.0 or f >= 9223372036854775808.0) {
                        return error.TweakTypeRange;
                    }
                    return .{ .i64 = @intFromFloat(f) };
                },
                .u64 => {
                    if (@trunc(f) != f or f < 0.0 or f >= 18446744073709551616.0) {
                        return error.TweakTypeRange;
                    }
                    return .{ .u64 = @intFromFloat(f) };
                },
                .bool => unreachable,
                .fixed_blob => return error.TweakTypeRange,
            }
        },
        .int => |iv| {
            return switch (kind) {
                .bool, .fixed_blob => error.TweakTypeRange,
                .i8 => if (iv < std.math.minInt(i8) or iv > std.math.maxInt(i8)) error.TweakTypeRange else .{ .i8 = @intCast(iv) },
                .u8 => if (iv < 0 or iv > std.math.maxInt(u8)) error.TweakTypeRange else .{ .u8 = @intCast(iv) },
                .i16 => if (iv < std.math.minInt(i16) or iv > std.math.maxInt(i16)) error.TweakTypeRange else .{ .i16 = @intCast(iv) },
                .u16 => if (iv < 0 or iv > std.math.maxInt(u16)) error.TweakTypeRange else .{ .u16 = @intCast(iv) },
                .i32 => if (iv < std.math.minInt(i32) or iv > std.math.maxInt(i32)) error.TweakTypeRange else .{ .i32 = @intCast(iv) },
                .u32 => if (iv < 0 or iv > std.math.maxInt(u32)) error.TweakTypeRange else .{ .u32 = @intCast(iv) },
                .i64 => .{ .i64 = iv },
                .u64 => if (iv < 0) error.TweakTypeRange else .{ .u64 = @intCast(iv) },
                .f32 => .{ .f32 = @floatFromInt(iv) },
                .f64 => .{ .f64 = @floatFromInt(iv) },
            };
        },
        .uint => |uv| {
            return switch (kind) {
                .bool, .fixed_blob => error.TweakTypeRange,
                .i8 => if (uv > std.math.maxInt(i8)) error.TweakTypeRange else .{ .i8 = @intCast(uv) },
                .u8 => if (uv > std.math.maxInt(u8)) error.TweakTypeRange else .{ .u8 = @intCast(uv) },
                .i16 => if (uv > std.math.maxInt(i16)) error.TweakTypeRange else .{ .i16 = @intCast(uv) },
                .u16 => if (uv > std.math.maxInt(u16)) error.TweakTypeRange else .{ .u16 = @intCast(uv) },
                .i32 => if (uv > std.math.maxInt(i32)) error.TweakTypeRange else .{ .i32 = @intCast(uv) },
                .u32 => if (uv > std.math.maxInt(u32)) error.TweakTypeRange else .{ .u32 = @intCast(uv) },
                .i64 => if (uv > std.math.maxInt(i64)) error.TweakTypeRange else .{ .i64 = @intCast(uv) },
                .u64 => .{ .u64 = uv },
                .f32 => .{ .f32 = @floatFromInt(uv) },
                .f64 => .{ .f64 = @floatFromInt(uv) },
            };
        },
        .invalid_type => return error.TweakTypeRange,
    }
}

pub fn encodeFieldValueBytes(val: FieldValue, out: *[8]u8) usize {
    switch (val) {
        .f32 => |v| {
            std.mem.writeInt(u32, out[0..4], @bitCast(v), .little);
            return 4;
        },
        .f64 => |v| {
            std.mem.writeInt(u64, out[0..8], @bitCast(v), .little);
            return 8;
        },
        .i32 => |v| {
            std.mem.writeInt(i32, out[0..4], v, .little);
            return 4;
        },
        .u32 => |v| {
            std.mem.writeInt(u32, out[0..4], v, .little);
            return 4;
        },
        .i64 => |v| {
            std.mem.writeInt(i64, out[0..8], v, .little);
            return 8;
        },
        .u64 => |v| {
            std.mem.writeInt(u64, out[0..8], v, .little);
            return 8;
        },
        .bool => |v| {
            out[0] = if (v) 1 else 0;
            return 1;
        },
        .i8 => |v| {
            out[0] = @bitCast(v);
            return 1;
        },
        .u8 => |v| {
            out[0] = v;
            return 1;
        },
        .i16 => |v| {
            std.mem.writeInt(i16, out[0..2], v, .little);
            return 2;
        },
        .u16 => |v| {
            std.mem.writeInt(u16, out[0..2], v, .little);
            return 2;
        },
        .fixed_blob => return 0,
    }
}

const LockTarget = struct {
    comp_id: u32,
    arch_idx: usize,
    chunk_idx: usize,
    chunk: *DynamicChunk,
    col_idx: usize,
    col: *DynamicColumn,

    fn lessThan(_: void, a: LockTarget, b: LockTarget) bool {
        if (a.comp_id != b.comp_id) return a.comp_id < b.comp_id;
        if (a.arch_idx != b.arch_idx) return a.arch_idx < b.arch_idx;
        return a.chunk_idx < b.chunk_idx;
    }

    fn sameKey(a: LockTarget, b: LockTarget) bool {
        return a.comp_id == b.comp_id and a.arch_idx == b.arch_idx and a.chunk_idx == b.chunk_idx;
    }
};

const PendingWrite = struct {
    col: *DynamicColumn,
    row: usize,
    field_idx: usize,
    kind: ComponentFieldKind,
    raw_value: TweakRawValue,
    typed_value: FieldValue = .{ .u8 = 0 },
};

pub fn applyComponentTweaksWithStats(
    world: *DynamicEcsWorld,
    tweaks: []const ComponentFieldTweak,
) EcsError!TweakTxStats {
    if (tweaks.len == 0) return .{};

    const alloc = world.allocator;
    const lock_targets = alloc.alloc(LockTarget, tweaks.len) catch return error.OutOfMemory;
    defer alloc.free(lock_targets);

    const pending = alloc.alloc(PendingWrite, tweaks.len) catch return error.OutOfMemory;
    defer alloc.free(pending);

    // Phase A.1: Validate schema, stripped metadata, field existence, and entity handle / column lookup
    // across EVERY entry before acquiring locks or mutating any byte.
    for (tweaks, 0..) |tw, i| {
        const comp_id: u32 = if (tw.component_name) |cname|
            world.findComponentByName(cname) orelse return error.UnknownComponent
        else if (tw.comp_id) |cid| blk: {
            if (cid >= world.schemas.items.len) return error.UnknownComponent;
            break :blk cid;
        } else return error.UnknownComponent;

        const schema = &world.schemas.items[comp_id];
        if (tw.field_name != null and schema.metadata_stripped) {
            return error.StrippedMetadata;
        }

        const field_idx: usize = if (tw.field_name) |fname|
            schema.findField(fname) orelse return error.UnknownField
        else if (tw.field_index) |fi| blk: {
            if (fi >= schema.fields.len) return error.UnknownField;
            break :blk fi;
        } else return error.UnknownField;

        const rec = try world.validateEntity(tw.entity);
        const chunk = world.archetypes.items[rec.arch_idx].chunks.items[rec.chunk_idx];
        const col_idx = chunk.findColumnIndex(comp_id) orelse return error.ComponentMissing;
        const col = &chunk.columns[col_idx];
        if (field_idx >= col.field_specs.len or field_idx >= col.field_buffers.len) {
            return error.UnknownField;
        }

        lock_targets[i] = .{
            .comp_id = comp_id,
            .arch_idx = rec.arch_idx,
            .chunk_idx = rec.chunk_idx,
            .chunk = chunk,
            .col_idx = col_idx,
            .col = col,
        };
        pending[i] = .{
            .col = col,
            .row = rec.row,
            .field_idx = field_idx,
            .kind = schema.fields[field_idx].kind,
            .raw_value = tw.value,
        };
    }

    // Phase A.2: Sort & deduplicate `(comp_id, arch_idx, chunk_idx)` lock targets canonically.
    std.mem.sort(LockTarget, lock_targets, {}, LockTarget.lessThan);
    var unique_count: usize = 0;
    for (lock_targets) |lt| {
        if (unique_count == 0 or !LockTarget.sameKey(lock_targets[unique_count - 1], lt)) {
            lock_targets[unique_count] = lt;
            unique_count += 1;
        }
    }
    const unique_locks = lock_targets[0..unique_count];

    // Phase A.3: Acquire `col.acquireWrite()` on every affected DynamicColumn.
    // On ANY BorrowConflict or subsequent validation failure, defer rolls back ALL acquired locks.
    var locked_count: usize = 0;
    defer {
        var k = locked_count;
        while (k > 0) {
            k -= 1;
            unique_locks[k].col.releaseWrite();
        }
    }
    for (unique_locks) |lt| {
        try lt.col.acquireWrite();
        locked_count += 1;
    }

    // Phase A.4: Validate & coerce EVERY scalar value type & fixed-width range while locks are held.
    // Any failure releases all locks via defer with ZERO bytes written!
    for (pending) |*pw| {
        pw.typed_value = try coerceTweakValue(pw.kind, pw.raw_value);
        if (pw.kind == .fixed_blob) {
            const spec = pw.col.field_specs[pw.field_idx];
            if (pw.typed_value.fixed_blob.len != spec.byte_size) return error.TweakTypeRange;
        }
    }

    // Notify CoW snapshot hook per target column before Phase B writes, temporarily releasing
    // the column write lock so `onColWriteHook` never self-conflicts while preserving lock balance.
    for (unique_locks, 0..) |lt, idx| {
        lt.col.releaseWrite();
        world.notifyColWrite(lt.chunk, lt.col_idx) catch |err| {
            lt.col.acquireWrite() catch {
                var k = locked_count;
                while (k > 0) {
                    k -= 1;
                    if (k != idx) unique_locks[k].col.releaseWrite();
                }
                locked_count = 0;
            };
            return err;
        };
        lt.col.acquireWrite() catch unreachable;
    }

    // Phase B: Atomic dual-layer commit (16-byte-aligned SoA field_buffers + packed AoS col.data)
    // and monotonic per-column change_tick advancement (only after Phase A validation succeeds!).
    const tweak_tick = world.nextTick();
    for (pending) |pw| {
        if (pw.kind == .fixed_blob) {
            const spec = pw.col.field_specs[pw.field_idx];
            const payload = pw.typed_value.fixed_blob;
            const fb = pw.col.field_buffers[pw.field_idx];
            const foff = pw.row * spec.fieldColStride();
            @memcpy(fb[foff .. foff + payload.len], payload);
            pw.col.syncRowToPacked(pw.row);
        } else {
            var tmp: [8]u8 = undefined;
            const fsz = encodeFieldValueBytes(pw.typed_value, &tmp);
            const fb = pw.col.field_buffers[pw.field_idx];
            const foff = pw.row * fsz;
            @memcpy(fb[foff .. foff + fsz], tmp[0..fsz]);
            pw.col.syncRowToPacked(pw.row);
        }
    }
    for (unique_locks) |lt| {
        lt.col.markChanged(tweak_tick);
    }

    return .{
        .applied_count = pending.len,
        .locked_columns = unique_count,
        .change_tick = tweak_tick,
    };
}

pub fn applyComponentTweaks(
    world: *DynamicEcsWorld,
    tweaks: []const ComponentFieldTweak,
) EcsError!void {
    _ = try applyComponentTweaksWithStats(world, tweaks);
}
