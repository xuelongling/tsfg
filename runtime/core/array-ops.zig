// SPDX-License-Identifier: MIT

const std = @import("std");
const gc_mod = @import("../gen-gc.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const values = @import("values.zig");

const GcObject = gc_mod.GcObject;
const RootFrame = gc_mod.RootFrame;
const RootSlot = gc_mod.RootSlot;
const RuntimeError = values.RuntimeError;
const TsfgVal = values.TsfgVal;
const R06Runtime = core_rt.R06Runtime;
const TAG_UNDEFINED = values.TAG_UNDEFINED;
const packMeta = values.packMeta;
const unpackVal = values.unpackVal;

const numeric_ops = @import("numeric-ops.zig");

pub const ARRAY_FLAG_PACKED_U8: u64 = 1;
pub const MAX_PACKED_ARRAY_KIND: u32 = 11;
/// Monomorphic 8-byte reference array (`ClassRef[]` / `(ClassRef | null)[]`):
/// elements live exclusively in `arr.edges[0..cap]` (`scalars.len = 0, bytes.len = 0`),
/// where `null` represents `TAG_NULL` and non-null `*GcObject` represents `TAG_REF`.
pub const ARRAY_FLAG_PACKED_REF: u64 = 12;

pub const PackedArrayKind = enum(u8) {
    boxed = 0,
    u8 = 1,
    i8 = 2,
    bool = 3,
    i16 = 4,
    u16 = 5,
    i32 = 6,
    u32 = 7,
    f32 = 8,
    i64 = 9,
    u64 = 10,
    f64 = 11,

    pub inline fn fromU64(raw: u64) PackedArrayKind {
        return if (raw <= MAX_PACKED_ARRAY_KIND) @enumFromInt(@as(u8, @intCast(raw))) else .boxed;
    }

    pub inline fn elemSize(self: PackedArrayKind) usize {
        return switch (self) {
            .boxed => 0,
            .u8, .i8, .bool => 1,
            .i16, .u16 => 2,
            .i32, .u32, .f32 => 4,
            .i64, .u64, .f64 => 8,
        };
    }

    pub inline fn minCapElems(self: PackedArrayKind) usize {
        return switch (self) {
            .u8, .i8, .bool => 16,
            .i16, .u16 => 8,
            else => 4,
        };
    }
};

/// True strictly for packed `Array<u8>` (`kind == 1`, compatible with `tsfg_rt_byte_array_data`).
pub inline fn isPackedByteArray(arr: *const GcObject) bool {
    return arr.kind == .array_backing and arr.aux_u64 == ARRAY_FLAG_PACKED_U8;
}

/// True for any packed scalar array (`kind` in `1..11`, stored contiguously in `arr.bytes` with zero GC edges).
pub inline fn isPackedScalarArray(arr: *const GcObject) bool {
    return arr.kind == .array_backing and arr.aux_u64 >= 1 and arr.aux_u64 <= MAX_PACKED_ARRAY_KIND;
}

/// True for monomorphic 8-byte reference arrays (`aux_u64 == 12`, stored in `arr.edges` with zero `scalars`).
pub inline fn isPackedRefArray(arr: *const GcObject) bool {
    return arr.kind == .array_backing and arr.aux_u64 == ARRAY_FLAG_PACKED_REF;
}

pub inline fn readPackedRefElem(arr: *const GcObject, i: usize) TsfgVal {
    return if (arr.edges[i]) |o| TsfgVal.fromManaged(values.TAG_REF, o) else TsfgVal.nullVal();
}

pub fn allocArray(rt: *R06Runtime, initial_len: u32, initial_cap: u32) RuntimeError!*GcObject {
    const min_cap: usize = if (initial_len == 0 and initial_cap == 0) 10 else 4;
    const cap: usize = @max(@as(usize, initial_len), @max(@as(usize, initial_cap), min_cap));
    const obj = try rt.gc.allocFull(0, .array_backing, cap * 2, cap, 0);
    obj.aux_u32 = initial_len;
    obj.aux_u32_2 = 0; // active_borrows = 0
    obj.aux_u64 = 0;
    return obj;
}

/// Allocates a compact unboxed scalar array (`1..11`, in `obj.bytes`) or monomorphic reference array (`12`, in `obj.edges`).
pub fn allocPackedArray(rt: *R06Runtime, elem_kind: u32, initial_len: u32, initial_cap: u32) RuntimeError!*GcObject {
    if (elem_kind == ARRAY_FLAG_PACKED_REF) {
        const cap_elems: usize = @max(@as(usize, initial_len), @max(@as(usize, initial_cap), 10));
        const obj = try rt.gc.allocFull(0, .array_backing, 0, cap_elems, 0);
        obj.aux_u32 = initial_len;
        obj.aux_u32_2 = 0; // active_borrows = 0
        obj.aux_u64 = ARRAY_FLAG_PACKED_REF;
        return obj;
    }
    if (elem_kind == 0 or elem_kind > MAX_PACKED_ARRAY_KIND) {
        return allocArray(rt, initial_len, initial_cap);
    }
    const kind: PackedArrayKind = @enumFromInt(@as(u8, @intCast(elem_kind)));
    const cap_elems: usize = @max(@as(usize, initial_len), @max(@as(usize, initial_cap), kind.minCapElems()));
    const cap_bytes = std.math.mul(usize, cap_elems, kind.elemSize()) catch return error.OutOfMemory;
    const obj = try rt.gc.allocFull(0, .array_backing, 0, 0, cap_bytes);
    obj.aux_u32 = initial_len;
    obj.aux_u32_2 = 0; // active_borrows = 0
    obj.aux_u64 = elem_kind;
    return obj;
}

/// Allocates a compact 1-byte-per-element `Array<u8>` backing object (zero GC edge slots).
pub fn allocByteArray(rt: *R06Runtime, initial_len: u32, initial_cap: u32) RuntimeError!*GcObject {
    return allocPackedArray(rt, @intFromEnum(PackedArrayKind.u8), initial_len, initial_cap);
}

pub fn arrayLen(arr: *const GcObject) u32 {
    return arr.aux_u32;
}

pub fn arrayHasBorrows(arr: *const GcObject) bool {
    return arr.aux_u32_2 > 0;
}

pub inline fn readPackedElem(arr: *const GcObject, kind: PackedArrayKind, i: usize) TsfgVal {
    return switch (kind) {
        .boxed => unreachable,
        .u8 => TsfgVal.fromU32(arr.bytes[i]),
        .i8 => TsfgVal.fromI32(@as(i8, @bitCast(arr.bytes[i]))),
        .bool => TsfgVal.fromBool(arr.bytes[i] != 0),
        .i16 => TsfgVal.fromI32(std.mem.readInt(i16, arr.bytes[i * 2 ..][0..2], .little)),
        .u16 => TsfgVal.fromU32(std.mem.readInt(u16, arr.bytes[i * 2 ..][0..2], .little)),
        .i32 => TsfgVal.fromI32(std.mem.readInt(i32, arr.bytes[i * 4 ..][0..4], .little)),
        .u32 => TsfgVal.fromU32(std.mem.readInt(u32, arr.bytes[i * 4 ..][0..4], .little)),
        .f32 => TsfgVal.fromF32Bits(std.mem.readInt(u32, arr.bytes[i * 4 ..][0..4], .little)),
        .i64 => TsfgVal.fromI64(std.mem.readInt(i64, arr.bytes[i * 8 ..][0..8], .little)),
        .u64 => TsfgVal.fromU64(std.mem.readInt(u64, arr.bytes[i * 8 ..][0..8], .little)),
        .f64 => TsfgVal.fromF64Bits(std.mem.readInt(u64, arr.bytes[i * 8 ..][0..8], .little)),
    };
}

pub fn arrayGet(arr: *const GcObject, idx: u32) RuntimeError!TsfgVal {
    if (arr.kind != .array_backing) return error.InvalidObject;
    if (idx >= arr.aux_u32) return error.IndexOutOfBounds;
    const i: usize = idx;
    if (arr.aux_u64 == ARRAY_FLAG_PACKED_REF) {
        return readPackedRefElem(arr, i);
    }
    const kind = PackedArrayKind.fromU64(arr.aux_u64);
    if (kind != .boxed) {
        return readPackedElem(arr, kind, i);
    }
    return unpackVal(arr.scalars[2 * i], arr.scalars[2 * i + 1], arr.edges[i]);
}

inline fn valToByte(val: TsfgVal) u8 {
    return switch (val.tag) {
        values.TAG_F32 => blk: {
            const f = val.asF32();
            if (std.math.isNan(f)) break :blk 0;
            break :blk @truncate(@as(u32, @intFromFloat(@max(0.0, @min(255.0, f)))));
        },
        values.TAG_F64 => blk: {
            const f = val.asF64();
            if (std.math.isNan(f)) break :blk 0;
            break :blk @truncate(@as(u32, @intFromFloat(@max(0.0, @min(255.0, f)))));
        },
        else => @truncate(val.payload),
    };
}

inline fn valToI32Trunc(val: TsfgVal) i32 {
    return switch (val.tag) {
        values.TAG_F32 => blk: {
            const f = val.asF32();
            if (!std.math.isFinite(f)) break :blk 0;
            break :blk @intFromFloat(@max(-2147483648.0, @min(2147483520.0, @trunc(f))));
        },
        values.TAG_F64 => blk: {
            const f = val.asF64();
            if (!std.math.isFinite(f)) break :blk 0;
            break :blk @intFromFloat(@max(-2147483648.0, @min(2147483647.0, @trunc(f))));
        },
        else => val.asI32(),
    };
}

inline fn valToU32Trunc(val: TsfgVal) u32 {
    return switch (val.tag) {
        values.TAG_F32 => blk: {
            const f = val.asF32();
            if (!std.math.isFinite(f)) break :blk 0;
            break :blk @intFromFloat(@max(0.0, @min(4294967040.0, @trunc(f))));
        },
        values.TAG_F64 => blk: {
            const f = val.asF64();
            if (!std.math.isFinite(f)) break :blk 0;
            break :blk @intFromFloat(@max(0.0, @min(4294967295.0, @trunc(f))));
        },
        else => val.asU32(),
    };
}

pub inline fn writePackedElem(arr: *GcObject, kind: PackedArrayKind, idx: usize, val: TsfgVal) void {
    switch (kind) {
        .boxed => unreachable,
        .u8 => arr.bytes[idx] = valToByte(val),
        .i8 => arr.bytes[idx] = @bitCast(@as(i8, @truncate(valToI32Trunc(val)))),
        .bool => arr.bytes[idx] = if (val.payload != 0) 1 else 0,
        .i16 => std.mem.writeInt(i16, arr.bytes[idx * 2 ..][0..2], @truncate(valToI32Trunc(val)), .little),
        .u16 => std.mem.writeInt(u16, arr.bytes[idx * 2 ..][0..2], @truncate(valToU32Trunc(val)), .little),
        .i32 => std.mem.writeInt(i32, arr.bytes[idx * 4 ..][0..4], valToI32Trunc(val), .little),
        .u32 => std.mem.writeInt(u32, arr.bytes[idx * 4 ..][0..4], valToU32Trunc(val), .little),
        .f32 => {
            @setFloatMode(.strict);
            const f: f32 = if (val.tag == values.TAG_F32) val.asF32() else @floatCast(val.asF64());
            std.mem.writeInt(u32, arr.bytes[idx * 4 ..][0..4], numeric_ops.canonF32(f), .little);
        },
        .i64 => std.mem.writeInt(i64, arr.bytes[idx * 8 ..][0..8], val.asI64(), .little),
        .u64 => {
            const u: u64 = switch (val.tag) {
                values.TAG_U64, values.TAG_I64 => val.payload,
                values.TAG_U32 => val.asU32(),
                else => @bitCast(@as(i64, val.asI32())),
            };
            std.mem.writeInt(u64, arr.bytes[idx * 8 ..][0..8], u, .little);
        },
        .f64 => {
            @setFloatMode(.strict);
            std.mem.writeInt(u64, arr.bytes[idx * 8 ..][0..8], numeric_ops.canonF64(val.asF64()), .little);
        },
    }
}

inline fn canStoreInPackedRef(val: TsfgVal) bool {
    return val.tag == values.TAG_NULL or (val.tag == values.TAG_REF and val.payload != 0);
}

/// Transparently promotes an `ARRAY_FLAG_PACKED_REF (12)` array in place to `.boxed (0)`
/// if dynamic/untyped code ever stores a non-`TAG_REF`/non-`TAG_NULL` value (e.g. `undefined` or a primitive).
noinline fn promotePackedRefToBoxed(rt: *R06Runtime, arr_slot: *?*GcObject, val_pin: *?*GcObject, min_cap: usize) RuntimeError!*GcObject {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    var cap = @max(arr0.edges.len, @max(@as(usize, arr0.aux_u32), @max(min_cap, 4)));
    if (cap < min_cap) cap = min_cap;

    var pin = [_]RootSlot{
        .{ .kind = .live_ref, .ptr = arr0 },
        .{ .kind = .nullable_ref, .ptr = val_pin.* },
    };
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    _ = try rt.gc.resizePayload(&pin[0].ptr, cap * 2, cap, 0);
    const arr = pin[0].ptr.?;
    arr_slot.* = arr;
    val_pin.* = pin[1].ptr;

    const len: usize = arr.aux_u32;
    for (0..len) |k| {
        if (arr.edges[k]) |c| {
            arr.scalars[2 * k] = packMeta(values.TAG_REF, 0, 0);
            arr.scalars[2 * k + 1] = c.getExistingStableId();
        } else {
            arr.scalars[2 * k] = packMeta(values.TAG_NULL, 0, 0);
            arr.scalars[2 * k + 1] = 0;
        }
    }
    arr.aux_u64 = 0;
    return arr;
}

noinline fn ensureRefArrayCap(rt: *R06Runtime, arr_slot: *?*GcObject, val_pin: *?*GcObject, min_cap: usize) RuntimeError!*GcObject {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    if (arr0.edges.len >= min_cap) return arr0;
    var new_cap = @max(arr0.edges.len * 2, 10);
    while (new_cap < min_cap) new_cap *= 2;

    var pin = [_]RootSlot{
        .{ .kind = .live_ref, .ptr = arr0 },
        .{ .kind = .nullable_ref, .ptr = val_pin.* },
    };
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    _ = try rt.gc.resizePayload(&pin[0].ptr, 0, new_cap, 0);
    arr_slot.* = pin[0].ptr;
    val_pin.* = pin[1].ptr;
    return pin[0].ptr.?;
}

inline fn writeEdgeChecked(rt: *R06Runtime, parent: *GcObject, edge_idx: usize, child: ?*GcObject) RuntimeError!void {
    if (!rt.gc.writeEdgeFast(parent, edge_idx, child)) return error.OutOfMemory;
}

inline fn writeBoxedElemFast(rt: *R06Runtime, arr: *GcObject, idx: usize, val: TsfgVal) RuntimeError!void {
    arr.scalars[2 * idx] = packMeta(val.tag, val.flags, val.aux);
    if (val.isManaged()) {
        const child = val.asGcPtr();
        arr.scalars[2 * idx + 1] = if (child) |c| c.getExistingStableId() else 0;
        try writeEdgeChecked(rt, arr, idx, child);
    } else {
        arr.scalars[2 * idx + 1] = val.payload;
        if (arr.edges[idx] != null) try writeEdgeChecked(rt, arr, idx, null);
    }
}

fn writeArraySlot(rt: *R06Runtime, arr_slot: *?*GcObject, idx: usize, val: TsfgVal) RuntimeError!void {
    var arr = arr_slot.* orelse return error.InvalidObject;
    if (arr.aux_u64 == ARRAY_FLAG_PACKED_REF) {
        if (canStoreInPackedRef(val)) {
            const child = if (val.tag == values.TAG_REF) val.asGcPtr() else null;
            try writeEdgeChecked(rt, arr, idx, child);
            return;
        }
        var val_gc: ?*GcObject = val.asGcPtr();
        arr = try promotePackedRefToBoxed(rt, arr_slot, &val_gc, idx + 1);
        const migrated_val = if (val.isManaged()) val.withGcPtr(val_gc) else val;
        return writeArraySlot(rt, arr_slot, idx, migrated_val);
    }
    const kind = PackedArrayKind.fromU64(arr.aux_u64);
    if (kind != .boxed) {
        writePackedElem(arr, kind, idx, val);
        return;
    }
    try writeBoxedElemFast(rt, arr, idx, val);
}

noinline fn ensurePackedArrayCap(rt: *R06Runtime, arr_slot: *?*GcObject, kind: PackedArrayKind, min_elems: usize) RuntimeError!*GcObject {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    const stride = kind.elemSize();
    const min_bytes = std.math.mul(usize, min_elems, stride) catch return error.OutOfMemory;
    if (arr0.bytes.len >= min_bytes) return arr0;
    const floor_bytes = kind.minCapElems() * stride;
    var new_bytes = @max(arr0.bytes.len *| 2, floor_bytes);
    while (new_bytes < min_bytes) {
        const doubled = new_bytes *| 2;
        if (doubled <= new_bytes) {
            new_bytes = min_bytes;
            break;
        }
        new_bytes = doubled;
    }

    var pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = arr0 }};
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    _ = try rt.gc.resizePayload(&pin[0].ptr, 0, 0, new_bytes);
    arr_slot.* = pin[0].ptr;
    return pin[0].ptr.?;
}

noinline fn ensureArrayCap(rt: *R06Runtime, arr_slot: *?*GcObject, val_pin: *?*GcObject, min_cap: usize) RuntimeError!*GcObject {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    if (arr0.edges.len >= min_cap) return arr0;
    var new_cap = @max(arr0.edges.len * 2, 4);
    while (new_cap < min_cap) new_cap *= 2;

    var pin = [_]RootSlot{
        .{ .kind = .live_ref, .ptr = arr0 },
        .{ .kind = .nullable_ref, .ptr = val_pin.* },
    };
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    _ = try rt.gc.resizePayload(&pin[0].ptr, new_cap * 2, new_cap, 0);
    arr_slot.* = pin[0].ptr;
    val_pin.* = pin[1].ptr;
    return pin[0].ptr.?;
}

pub fn arraySet(rt: *R06Runtime, arr_slot: *?*GcObject, idx: u32, val_in: TsfgVal) RuntimeError!void {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    if (arr0.kind != .array_backing) return error.InvalidObject;
    if (idx > arr0.aux_u32) return error.IndexOutOfBounds;
    if (arr0.aux_u64 == ARRAY_FLAG_PACKED_REF) {
        if (!canStoreInPackedRef(val_in)) {
            if (idx == arr0.aux_u32 and arr0.aux_u32_2 > 0) return error.BorrowConflict;
            var val_gc: ?*GcObject = val_in.asGcPtr();
            const arr = try promotePackedRefToBoxed(rt, arr_slot, &val_gc, @as(usize, idx) + 1);
            const val = if (val_in.isManaged()) val_in.withGcPtr(val_gc) else val_in;
            try writeBoxedElemFast(rt, arr, idx, val);
            if (idx == arr.aux_u32) arr.aux_u32 += 1;
            return;
        }
        var val_gc: ?*GcObject = if (val_in.tag == values.TAG_REF) val_in.asGcPtr() else null;
        if (idx == arr0.aux_u32) {
            if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
            const arr = if (@as(usize, idx) < arr0.edges.len)
                arr0
            else
                try ensureRefArrayCap(rt, arr_slot, &val_gc, @as(usize, idx) + 1);
            try writeEdgeChecked(rt, arr, idx, val_gc);
            arr.aux_u32 += 1;
        } else {
            try writeEdgeChecked(rt, arr0, idx, val_gc);
        }
        return;
    }
    const kind = PackedArrayKind.fromU64(arr0.aux_u64);
    if (kind != .boxed) {
        if (idx == arr0.aux_u32) {
            if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
            const min_bytes = std.math.mul(usize, @as(usize, idx) + 1, kind.elemSize()) catch return error.OutOfMemory;
            const arr = if (min_bytes <= arr0.bytes.len)
                arr0
            else
                try ensurePackedArrayCap(rt, arr_slot, kind, @as(usize, idx) + 1);
            writePackedElem(arr, kind, idx, val_in);
            arr.aux_u32 += 1;
        } else {
            writePackedElem(arr0, kind, idx, val_in);
        }
        return;
    }
    if (idx == arr0.aux_u32) {
        // ADR-0020: forbid structural growth during active Span/ReadSpan borrow!
        if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
        var val_gc: ?*GcObject = val_in.asGcPtr();
        const arr = if (@as(usize, idx) < arr0.edges.len)
            arr0
        else
            try ensureArrayCap(rt, arr_slot, &val_gc, @as(usize, idx) + 1);
        const val = if (val_in.isManaged()) val_in.withGcPtr(val_gc) else val_in;
        try writeBoxedElemFast(rt, arr, idx, val);
        arr.aux_u32 += 1;
    } else {
        try writeBoxedElemFast(rt, arr0, idx, val_in);
    }
}

pub fn arrayPush(rt: *R06Runtime, arr_slot: *?*GcObject, val_in: TsfgVal) RuntimeError!u32 {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    if (arr0.kind != .array_backing) return error.InvalidObject;
    if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
    const idx = arr0.aux_u32;
    if (arr0.aux_u64 == ARRAY_FLAG_PACKED_REF) {
        if (!canStoreInPackedRef(val_in)) {
            var val_gc: ?*GcObject = val_in.asGcPtr();
            const arr = try promotePackedRefToBoxed(rt, arr_slot, &val_gc, @as(usize, idx) + 1);
            const val = if (val_in.isManaged()) val_in.withGcPtr(val_gc) else val_in;
            try writeBoxedElemFast(rt, arr, idx, val);
            arr.aux_u32 = idx + 1;
            return arr.aux_u32;
        }
        var val_gc: ?*GcObject = if (val_in.tag == values.TAG_REF) val_in.asGcPtr() else null;
        const arr = if (@as(usize, idx) < arr0.edges.len)
            arr0
        else
            try ensureRefArrayCap(rt, arr_slot, &val_gc, @as(usize, idx) + 1);
        try writeEdgeChecked(rt, arr, idx, val_gc);
        arr.aux_u32 = idx + 1;
        return arr.aux_u32;
    }
    const kind = PackedArrayKind.fromU64(arr0.aux_u64);
    if (kind != .boxed) {
        const min_bytes = std.math.mul(usize, @as(usize, idx) + 1, kind.elemSize()) catch return error.OutOfMemory;
        const arr = if (min_bytes <= arr0.bytes.len)
            arr0
        else
            try ensurePackedArrayCap(rt, arr_slot, kind, @as(usize, idx) + 1);
        writePackedElem(arr, kind, idx, val_in);
        arr.aux_u32 = idx + 1;
        return arr.aux_u32;
    }
    if (@as(usize, idx) < arr0.edges.len) {
        try writeBoxedElemFast(rt, arr0, idx, val_in);
        arr0.aux_u32 = idx + 1;
        return arr0.aux_u32;
    }
    var val_gc: ?*GcObject = val_in.asGcPtr();
    const arr = try ensureArrayCap(rt, arr_slot, &val_gc, @as(usize, idx) + 1);
    const val = if (val_in.isManaged()) val_in.withGcPtr(val_gc) else val_in;
    try writeBoxedElemFast(rt, arr, idx, val);
    arr.aux_u32 = idx + 1;
    return arr.aux_u32;
}

pub fn arrayPop(rt: *R06Runtime, arr: *GcObject) RuntimeError!TsfgVal {
    if (arr.kind != .array_backing) return error.InvalidObject;
    if (arr.aux_u32_2 > 0) return error.BorrowConflict;
    if (arr.aux_u32 == 0) return TsfgVal.undef();
    const last = arr.aux_u32 - 1;
    if (arr.aux_u64 == ARRAY_FLAG_PACKED_REF) {
        const out = readPackedRefElem(arr, last);
        if (arr.edges[last] != null) try writeEdgeChecked(rt, arr, last, null);
        arr.aux_u32 = last;
        return out;
    }
    const kind = PackedArrayKind.fromU64(arr.aux_u64);
    if (kind != .boxed) {
        const out = readPackedElem(arr, kind, last);
        const stride = kind.elemSize();
        @memset(arr.bytes[@as(usize, last) * stride ..][0..stride], 0);
        arr.aux_u32 = last;
        return out;
    }
    const out = unpackVal(arr.scalars[2 * last], arr.scalars[2 * last + 1], arr.edges[last]);
    arr.scalars[2 * last] = 0;
    arr.scalars[2 * last + 1] = 0;
    if (arr.edges[last] != null) try writeEdgeChecked(rt, arr, last, null);
    arr.aux_u32 = last;
    return out;
}

pub fn arrayResize(rt: *R06Runtime, arr_slot: *?*GcObject, new_len: u32, fill_opt: ?TsfgVal) RuntimeError!void {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    if (arr0.kind != .array_backing) return error.InvalidObject;
    if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
    const old_len = arr0.aux_u32;
    if (arr0.aux_u64 == ARRAY_FLAG_PACKED_REF) {
        if (new_len > old_len) {
            const fill_in = fill_opt orelse return error.IndexOutOfBounds;
            if (!canStoreInPackedRef(fill_in)) {
                var fill_gc: ?*GcObject = fill_in.asGcPtr();
                const arr = try promotePackedRefToBoxed(rt, arr_slot, &fill_gc, new_len);
                const fill = if (fill_in.isManaged()) fill_in.withGcPtr(fill_gc) else fill_in;
                for (old_len..new_len) |i| {
                    try writeBoxedElemFast(rt, arr, i, fill);
                }
                arr.aux_u32 = new_len;
                return;
            }
            var fill_gc: ?*GcObject = if (fill_in.tag == values.TAG_REF) fill_in.asGcPtr() else null;
            const arr = try ensureRefArrayCap(rt, arr_slot, &fill_gc, new_len);
            for (old_len..new_len) |i| {
                try writeEdgeChecked(rt, arr, i, fill_gc);
            }
            arr.aux_u32 = new_len;
        } else if (new_len < old_len) {
            for (new_len..old_len) |i| {
                if (arr0.edges[i] != null) try writeEdgeChecked(rt, arr0, i, null);
            }
            arr0.aux_u32 = new_len;
        }
        return;
    }
    const kind = PackedArrayKind.fromU64(arr0.aux_u64);
    if (kind != .boxed) {
        if (new_len > old_len) {
            const fill_in = fill_opt orelse return error.IndexOutOfBounds;
            const arr = try ensurePackedArrayCap(rt, arr_slot, kind, new_len);
            if (kind == .u8) {
                @memset(arr.bytes[old_len..new_len], valToByte(fill_in));
            } else {
                for (old_len..new_len) |i| writePackedElem(arr, kind, i, fill_in);
            }
            arr.aux_u32 = new_len;
        } else if (new_len < old_len) {
            const stride = kind.elemSize();
            @memset(arr0.bytes[@as(usize, new_len) * stride .. @as(usize, old_len) * stride], 0);
            arr0.aux_u32 = new_len;
        }
        return;
    }
    if (new_len > old_len) {
        const fill_in = fill_opt orelse return error.IndexOutOfBounds;
        var fill_gc: ?*GcObject = fill_in.asGcPtr();
        const arr = try ensureArrayCap(rt, arr_slot, &fill_gc, new_len);
        const fill = if (fill_in.isManaged()) fill_in.withGcPtr(fill_gc) else fill_in;
        for (old_len..new_len) |i| {
            try writeBoxedElemFast(rt, arr, i, fill);
        }
        arr.aux_u32 = new_len;
    } else if (new_len < old_len) {
        for (new_len..old_len) |i| {
            arr0.scalars[2 * i] = 0;
            arr0.scalars[2 * i + 1] = 0;
            if (arr0.edges[i] != null) try writeEdgeChecked(rt, arr0, i, null);
        }
        arr0.aux_u32 = new_len;
    }
}

// ------------------------------------------------------------------------
// Managed Frame-Scoped `Span<T>` / `ReadSpan<T>` under GenGc (`.span_obj`)
// ------------------------------------------------------------------------
pub fn allocSpan(rt: *R06Runtime, arr_slot: *?*GcObject, start: u32, len: u32, is_mutable: bool) RuntimeError!*GcObject {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    if (arr0.kind != .array_backing) return error.InvalidObject;
    if (@as(u64, start) + @as(u64, len) > arr0.aux_u32) return error.IndexOutOfBounds;

    var pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = arr0 }};
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    const sp = try rt.gc.allocFull(0, .span_obj, 2, 1, 0);
    const arr = pin[0].ptr.?;
    arr_slot.* = arr;

    sp.scalars[0] = @as(u64, start) | (@as(u64, len) << 32);
    sp.scalars[1] = 1 | (if (is_mutable) @as(u64, 2) else @as(u64, 0));
    try rt.gc.writeEdge(sp, 0, arr);
    arr.aux_u32_2 += 1; // Increment active borrows on array
    return sp;
}

pub fn spanIsLive(sp: *const GcObject) bool {
    return sp.kind == .span_obj and sp.scalars.len >= 2 and (sp.scalars[1] & 1) != 0;
}

pub fn spanIsMutable(sp: *const GcObject) bool {
    return sp.kind == .span_obj and sp.scalars.len >= 2 and (sp.scalars[1] & 2) != 0;
}

pub fn spanLen(sp: *const GcObject) RuntimeError!u32 {
    if (sp.kind != .span_obj) return error.InvalidObject;
    if (!spanIsLive(sp)) return error.SpanExpired;
    return @truncate(sp.scalars[0] >> 32);
}

pub fn spanGet(sp: *const GcObject, idx: u32) RuntimeError!TsfgVal {
    if (sp.kind != .span_obj) return error.InvalidObject;
    if (!spanIsLive(sp)) return error.SpanExpired;
    const start: u32 = @truncate(sp.scalars[0]);
    const len: u32 = @truncate(sp.scalars[0] >> 32);
    if (idx >= len) return error.IndexOutOfBounds;
    const arr = sp.edges[0] orelse return error.InvalidObject;
    return arrayGet(arr, start + idx);
}

pub fn spanSet(rt: *R06Runtime, sp: *GcObject, idx: u32, val: TsfgVal) RuntimeError!void {
    if (sp.kind != .span_obj) return error.InvalidObject;
    if (!spanIsLive(sp)) return error.SpanExpired;
    if (!spanIsMutable(sp)) return error.SpanReadOnly;
    const start: u32 = @truncate(sp.scalars[0]);
    const len: u32 = @truncate(sp.scalars[0] >> 32);
    if (idx >= len) return error.IndexOutOfBounds;
    var arr_opt: ?*GcObject = sp.edges[0] orelse return error.InvalidObject;
    if (arr_opt.?.aux_u64 == ARRAY_FLAG_PACKED_REF and !canStoreInPackedRef(val)) {
        var sp_pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = sp }};
        var frame = RootFrame{ .slots = &sp_pin };
        rt.gc.pushRootFrame(&frame);
        defer rt.gc.popRootFrame(&frame);
        try writeArraySlot(rt, &arr_opt, start + idx, val);
        try rt.gc.writeEdge(sp_pin[0].ptr.?, 0, arr_opt);
        return;
    }
    try writeArraySlot(rt, &arr_opt, start + idx, val);
}

/// Unchecked fast-path span read for statically bounds-elided loops where the preheader
/// already validated span liveness and `idx < len`.
pub inline fn spanGetUnchecked(sp: *const GcObject, idx: u32) TsfgVal {
    const start: u32 = @truncate(sp.scalars[0]);
    const arr = sp.edges[0].?;
    const i: usize = @as(usize, start) + @as(usize, idx);
    if (arr.aux_u64 == ARRAY_FLAG_PACKED_REF) {
        return readPackedRefElem(arr, i);
    }
    const kind = PackedArrayKind.fromU64(arr.aux_u64);
    if (kind != .boxed) {
        return readPackedElem(arr, kind, i);
    }
    return unpackVal(arr.scalars[2 * i], arr.scalars[2 * i + 1], arr.edges[i]);
}

/// Unchecked fast-path span write for statically bounds-elided loops where the preheader
/// already validated span liveness, mutability, and `idx < len`.
pub fn spanSetUnchecked(rt: *R06Runtime, sp: *GcObject, idx: u32, val: TsfgVal) RuntimeError!void {
    const start: u32 = @truncate(sp.scalars[0]);
    var arr_opt: ?*GcObject = sp.edges[0];
    const i: usize = @as(usize, start) + @as(usize, idx);
    if (arr_opt.?.aux_u64 == ARRAY_FLAG_PACKED_REF and !canStoreInPackedRef(val)) {
        var sp_pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = sp }};
        var frame = RootFrame{ .slots = &sp_pin };
        rt.gc.pushRootFrame(&frame);
        defer rt.gc.popRootFrame(&frame);
        try writeArraySlot(rt, &arr_opt, i, val);
        try rt.gc.writeEdge(sp_pin[0].ptr.?, 0, arr_opt);
        return;
    }
    try writeArraySlot(rt, &arr_opt, i, val);
}

pub fn spanRelease(sp: *GcObject) void {
    if (sp.kind != .span_obj or sp.scalars.len < 2) return;
    if ((sp.scalars[1] & 1) == 0) return;
    sp.scalars[1] &= ~@as(u64, 1);
    if (sp.edges.len > 0) {
        if (sp.edges[0]) |arr| {
            if (arr.aux_u32_2 > 0) arr.aux_u32_2 -= 1;
        }
    }
}

// ------------------------------------------------------------------------
// Managed Lexical `ClosureEnv` & `Closure` under GenGc
// ------------------------------------------------------------------------
pub fn allocEnv(rt: *R06Runtime, slot_count: u32, parent_slot: *?*GcObject) RuntimeError!*GcObject {
    var pin = [_]RootSlot{.{ .kind = .nullable_ref, .ptr = parent_slot.* }};
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    const n: usize = slot_count;
    const env = try rt.gc.allocFull(0, .closure_env, n * 2, 1 + n, 0);
    parent_slot.* = pin[0].ptr;
    env.aux_u32 = slot_count;
    try rt.gc.writeEdge(env, 0, pin[0].ptr);
    return env;
}

pub fn envGet(env: *const GcObject, depth: u16, slot_idx: u32) RuntimeError!TsfgVal {
    var cur: *const GcObject = env;
    var d: u16 = 0;
    while (d < depth) : (d += 1) {
        if (cur.kind != .closure_env or cur.edges.len == 0) return error.InvalidEnvDepth;
        cur = cur.edges[0] orelse return error.InvalidEnvDepth;
    }
    if (cur.kind != .closure_env or slot_idx >= cur.aux_u32) return error.InvalidSlot;
    const i: usize = slot_idx;
    return unpackVal(cur.scalars[2 * i], cur.scalars[2 * i + 1], cur.edges[1 + i]);
}

pub fn envSet(rt: *R06Runtime, env: *GcObject, depth: u16, slot_idx: u32, val: TsfgVal) RuntimeError!void {
    var cur: *GcObject = env;
    var d: u16 = 0;
    while (d < depth) : (d += 1) {
        if (cur.kind != .closure_env or cur.edges.len == 0) return error.InvalidEnvDepth;
        cur = cur.edges[0] orelse return error.InvalidEnvDepth;
    }
    if (cur.kind != .closure_env or slot_idx >= cur.aux_u32) return error.InvalidSlot;
    const i: usize = slot_idx;
    cur.scalars[2 * i] = packMeta(val.tag, val.flags, val.aux);
    if (val.isManaged()) {
        const child = val.asGcPtr();
        cur.scalars[2 * i + 1] = if (child) |c| c.getExistingStableId() else 0;
        try writeEdgeChecked(rt, cur, 1 + i, child);
    } else {
        cur.scalars[2 * i + 1] = val.payload;
        if (cur.edges[1 + i] != null) try writeEdgeChecked(rt, cur, 1 + i, null);
    }
}

pub fn allocClosure(rt: *R06Runtime, fn_id: u32, owner_mod_ptr: u64, env_slot: *?*GcObject) RuntimeError!*GcObject {
    var pin = [_]RootSlot{.{ .kind = .nullable_ref, .ptr = env_slot.* }};
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    const cl = try rt.gc.allocFull(0, .closure_obj, 2, 1, 0);
    env_slot.* = pin[0].ptr;
    cl.aux_u32 = fn_id;
    cl.scalars[0] = fn_id;
    cl.scalars[1] = owner_mod_ptr;
    try rt.gc.writeEdge(cl, 0, pin[0].ptr);
    return cl;
}
