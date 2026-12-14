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

pub const ARRAY_FLAG_PACKED_U8: u64 = 1;

pub inline fn isPackedByteArray(arr: *const GcObject) bool {
    return arr.kind == .array_backing and (arr.aux_u64 & ARRAY_FLAG_PACKED_U8) != 0;
}

pub fn allocArray(rt: *R06Runtime, initial_len: u32, initial_cap: u32) RuntimeError!*GcObject {
    const cap: usize = @max(@as(usize, initial_len), @max(@as(usize, initial_cap), 4));
    const obj = try rt.gc.allocFull(0, .array_backing, cap * 2, cap, 0);
    obj.aux_u32 = initial_len;
    obj.aux_u32_2 = 0; // active_borrows = 0
    obj.aux_u64 = 0;
    return obj;
}

/// Allocates a compact 1-byte-per-element `Array<u8>` backing object (zero GC edge slots).
pub fn allocByteArray(rt: *R06Runtime, initial_len: u32, initial_cap: u32) RuntimeError!*GcObject {
    const cap: usize = @max(@as(usize, initial_len), @max(@as(usize, initial_cap), 16));
    const obj = try rt.gc.allocFull(0, .array_backing, 0, 0, cap);
    obj.aux_u32 = initial_len;
    obj.aux_u32_2 = 0; // active_borrows = 0
    obj.aux_u64 = ARRAY_FLAG_PACKED_U8;
    return obj;
}

pub fn arrayLen(arr: *const GcObject) u32 {
    return arr.aux_u32;
}

pub fn arrayHasBorrows(arr: *const GcObject) bool {
    return arr.aux_u32_2 > 0;
}

pub fn arrayGet(arr: *const GcObject, idx: u32) RuntimeError!TsfgVal {
    if (arr.kind != .array_backing) return error.InvalidObject;
    if (idx >= arr.aux_u32) return error.IndexOutOfBounds;
    const i: usize = idx;
    if (isPackedByteArray(arr)) {
        return TsfgVal.fromU32(arr.bytes[i]);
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

fn writeArraySlot(rt: *R06Runtime, arr: *GcObject, idx: usize, val: TsfgVal) RuntimeError!void {
    if (isPackedByteArray(arr)) {
        arr.bytes[idx] = valToByte(val);
        return;
    }
    arr.scalars[2 * idx] = packMeta(val.tag, val.flags, val.aux);
    if (val.isManaged()) {
        const child = val.asGcPtr();
        arr.scalars[2 * idx + 1] = if (child) |c| c.id else 0;
        try rt.gc.writeEdge(arr, idx, child);
    } else {
        arr.scalars[2 * idx + 1] = val.payload;
        try rt.gc.writeEdge(arr, idx, null);
    }
}

fn ensureByteArrayCap(rt: *R06Runtime, arr_slot: *?*GcObject, min_cap: usize) RuntimeError!*GcObject {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    if (arr0.bytes.len >= min_cap) return arr0;
    var new_cap = @max(arr0.bytes.len *| 2, 16);
    while (new_cap < min_cap) {
        const doubled = new_cap *| 2;
        if (doubled <= new_cap) {
            new_cap = min_cap;
            break;
        }
        new_cap = doubled;
    }

    var pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = arr0 }};
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    _ = try rt.gc.resizePayload(&pin[0].ptr, 0, 0, new_cap);
    arr_slot.* = pin[0].ptr;
    return pin[0].ptr.?;
}

fn ensureArrayCap(rt: *R06Runtime, arr_slot: *?*GcObject, val_pin: *?*GcObject, min_cap: usize) RuntimeError!*GcObject {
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
    if (isPackedByteArray(arr0)) {
        if (idx == arr0.aux_u32) {
            if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
            const arr = try ensureByteArrayCap(rt, arr_slot, @as(usize, idx) + 1);
            arr.bytes[idx] = valToByte(val_in);
            arr.aux_u32 += 1;
        } else {
            arr0.bytes[idx] = valToByte(val_in);
        }
        return;
    }
    var val_gc: ?*GcObject = val_in.asGcPtr();
    if (idx == arr0.aux_u32) {
        // ADR-0020: forbid structural growth during active Span/ReadSpan borrow!
        if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
        const arr = try ensureArrayCap(rt, arr_slot, &val_gc, @as(usize, idx) + 1);
        const val = if (val_in.isManaged()) val_in.withGcPtr(val_gc) else val_in;
        try writeArraySlot(rt, arr, idx, val);
        arr.aux_u32 += 1;
    } else {
        try writeArraySlot(rt, arr0, idx, val_in);
    }
}

pub fn arrayPush(rt: *R06Runtime, arr_slot: *?*GcObject, val_in: TsfgVal) RuntimeError!u32 {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    if (arr0.kind != .array_backing) return error.InvalidObject;
    if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
    const idx = arr0.aux_u32;
    if (isPackedByteArray(arr0)) {
        const arr = try ensureByteArrayCap(rt, arr_slot, @as(usize, idx) + 1);
        arr.bytes[idx] = valToByte(val_in);
        arr.aux_u32 = idx + 1;
        return arr.aux_u32;
    }
    var val_gc: ?*GcObject = val_in.asGcPtr();
    const arr = try ensureArrayCap(rt, arr_slot, &val_gc, @as(usize, idx) + 1);
    const val = if (val_in.isManaged()) val_in.withGcPtr(val_gc) else val_in;
    try writeArraySlot(rt, arr, idx, val);
    arr.aux_u32 = idx + 1;
    return arr.aux_u32;
}

pub fn arrayPop(rt: *R06Runtime, arr: *GcObject) RuntimeError!TsfgVal {
    if (arr.kind != .array_backing) return error.InvalidObject;
    if (arr.aux_u32_2 > 0) return error.BorrowConflict;
    if (arr.aux_u32 == 0) return TsfgVal.undef();
    const last = arr.aux_u32 - 1;
    if (isPackedByteArray(arr)) {
        const out = TsfgVal.fromU32(arr.bytes[last]);
        arr.bytes[last] = 0;
        arr.aux_u32 = last;
        return out;
    }
    const out = unpackVal(arr.scalars[2 * last], arr.scalars[2 * last + 1], arr.edges[last]);
    arr.scalars[2 * last] = 0;
    arr.scalars[2 * last + 1] = 0;
    try rt.gc.writeEdge(arr, last, null);
    arr.aux_u32 = last;
    return out;
}

pub fn arrayResize(rt: *R06Runtime, arr_slot: *?*GcObject, new_len: u32, fill_opt: ?TsfgVal) RuntimeError!void {
    const arr0 = arr_slot.* orelse return error.InvalidObject;
    if (arr0.kind != .array_backing) return error.InvalidObject;
    if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
    const old_len = arr0.aux_u32;
    if (isPackedByteArray(arr0)) {
        if (new_len > old_len) {
            const fill_in = fill_opt orelse return error.IndexOutOfBounds;
            const arr = try ensureByteArrayCap(rt, arr_slot, new_len);
            @memset(arr.bytes[old_len..new_len], valToByte(fill_in));
            arr.aux_u32 = new_len;
        } else if (new_len < old_len) {
            @memset(arr0.bytes[new_len..old_len], 0);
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
            try writeArraySlot(rt, arr, i, fill);
        }
        arr.aux_u32 = new_len;
    } else if (new_len < old_len) {
        for (new_len..old_len) |i| {
            arr0.scalars[2 * i] = 0;
            arr0.scalars[2 * i + 1] = 0;
            try rt.gc.writeEdge(arr0, i, null);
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
    const arr = sp.edges[0] orelse return error.InvalidObject;
    try writeArraySlot(rt, arr, start + idx, val);
}

/// Unchecked fast-path span read for statically bounds-elided loops where the preheader
/// already validated span liveness and `idx < len`.
pub inline fn spanGetUnchecked(sp: *const GcObject, idx: u32) TsfgVal {
    const start: u32 = @truncate(sp.scalars[0]);
    const arr = sp.edges[0].?;
    const i: usize = @as(usize, start) + @as(usize, idx);
    if (isPackedByteArray(arr)) {
        return TsfgVal.fromU32(arr.bytes[i]);
    }
    return unpackVal(arr.scalars[2 * i], arr.scalars[2 * i + 1], arr.edges[i]);
}

/// Unchecked fast-path span write for statically bounds-elided loops where the preheader
/// already validated span liveness, mutability, and `idx < len`.
pub fn spanSetUnchecked(rt: *R06Runtime, sp: *GcObject, idx: u32, val: TsfgVal) RuntimeError!void {
    const start: u32 = @truncate(sp.scalars[0]);
    const arr = sp.edges[0].?;
    const i: usize = @as(usize, start) + @as(usize, idx);
    try writeArraySlot(rt, arr, i, val);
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
        cur.scalars[2 * i + 1] = if (child) |c| c.id else 0;
        try rt.gc.writeEdge(cur, 1 + i, child);
    } else {
        cur.scalars[2 * i + 1] = val.payload;
        try rt.gc.writeEdge(cur, 1 + i, null);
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

