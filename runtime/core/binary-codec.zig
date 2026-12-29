// SPDX-License-Identifier: MIT
// Value-plane explicit-endian ByteReader / ByteWriter cursors and ReadScratchSpan copy helper.
// Shared single source of truth across Zig VM and LLVM AOT with zero GenGc heap allocations,
// exact bounds checks, and zero partial writes on OOB.

const std = @import("std");
const values = @import("values.zig");
const array_ops = @import("array-ops.zig");
const string_ops = @import("string-ops.zig");
const gc_mod = @import("../gen-gc.zig");
const core_rt = @import("../tsfg-core-runtime.zig");

pub const TsfgVal = values.TsfgVal;
pub const RuntimeError = values.RuntimeError;
pub const GcObject = values.GcObject;
pub const GenGc = values.GenGc;
pub const R06Runtime = core_rt.R06Runtime;

pub const BYTE_OP_OFFSET: u16 = 0;
pub const BYTE_OP_REMAINING: u16 = 1;
pub const BYTE_OP_SEEK: u16 = 2;
pub const BYTE_OP_READ_U8: u16 = 3;
pub const BYTE_OP_READ_I8: u16 = 4;
pub const BYTE_OP_READ_U16_LE: u16 = 5;
pub const BYTE_OP_READ_U16_BE: u16 = 6;
pub const BYTE_OP_READ_I16_LE: u16 = 7;
pub const BYTE_OP_READ_I16_BE: u16 = 8;
pub const BYTE_OP_READ_I32_LE: u16 = 9;
pub const BYTE_OP_READ_I32_BE: u16 = 10;
pub const BYTE_OP_READ_U32_LE: u16 = 11;
pub const BYTE_OP_READ_U32_BE: u16 = 12;
pub const BYTE_OP_READ_I64_LE: u16 = 13;
pub const BYTE_OP_READ_I64_BE: u16 = 14;
pub const BYTE_OP_READ_U64_LE: u16 = 15;
pub const BYTE_OP_READ_U64_BE: u16 = 16;
pub const BYTE_OP_READ_F32_LE: u16 = 17;
pub const BYTE_OP_READ_F32_BE: u16 = 18;
pub const BYTE_OP_READ_F64_LE: u16 = 19;
pub const BYTE_OP_READ_F64_BE: u16 = 20;
pub const BYTE_OP_WRITE_U8: u16 = 21;
pub const BYTE_OP_WRITE_I8: u16 = 22;
pub const BYTE_OP_WRITE_U16_LE: u16 = 23;
pub const BYTE_OP_WRITE_U16_BE: u16 = 24;
pub const BYTE_OP_WRITE_I16_LE: u16 = 25;
pub const BYTE_OP_WRITE_I16_BE: u16 = 26;
pub const BYTE_OP_WRITE_I32_LE: u16 = 27;
pub const BYTE_OP_WRITE_I32_BE: u16 = 28;
pub const BYTE_OP_WRITE_U32_LE: u16 = 29;
pub const BYTE_OP_WRITE_U32_BE: u16 = 30;
pub const BYTE_OP_WRITE_I64_LE: u16 = 31;
pub const BYTE_OP_WRITE_I64_BE: u16 = 32;
pub const BYTE_OP_WRITE_U64_LE: u16 = 33;
pub const BYTE_OP_WRITE_U64_BE: u16 = 34;
pub const BYTE_OP_WRITE_F32_LE: u16 = 35;
pub const BYTE_OP_WRITE_F32_BE: u16 = 36;
pub const BYTE_OP_WRITE_F64_LE: u16 = 37;
pub const BYTE_OP_WRITE_F64_BE: u16 = 38;
pub const BYTE_OP_WRITE_UTF8: u16 = 39;
pub const BYTE_OP_RESET: u16 = 40;

pub const SCRATCH_WRITE_OP_U8: u32 = 0;
pub const SCRATCH_WRITE_OP_U16_LE: u32 = 1;
pub const SCRATCH_WRITE_OP_U32_LE: u32 = 2;
pub const SCRATCH_WRITE_OP_U64_LE: u32 = 3;
pub const SCRATCH_WRITE_OP_F32_LE: u32 = 4;
pub const SCRATCH_WRITE_OP_F64_LE: u32 = 5;
pub const SCRATCH_WRITE_OP_UTF8: u32 = 6;
pub const SCRATCH_WRITE_OP_FMT_I64: u32 = 7;
pub const SCRATCH_WRITE_OP_FMT_U64: u32 = 8;
pub const SCRATCH_WRITE_OP_FMT_F64: u32 = 9;
pub const SCRATCH_WRITE_OP_FMT_F32: u32 = 10;
pub const SCRATCH_WRITE_OP_FMT_FX32: u32 = 11;
pub const SCRATCH_WRITE_OP_FMT_FX64: u32 = 12;
pub const SCRATCH_WRITE_OP_FMT_BOOL: u32 = 13;
pub const SCRATCH_WRITE_OP_FMT_STR_VIEW: u32 = 14;
pub const SCRATCH_WRITE_OP_SET_LEN_FREEZE: u32 = 15;

pub const BackingKind = enum(u8) {
    empty = 0,
    scratch_span = 1,
    gc_span = 2,
};

pub const ByteCursorSlot = extern struct {
    generation: u32 = 1,
    backing: BackingKind = .empty,
    is_writer: bool = false,
    pad0: u16 = 0,
    offset: u32 = 0,
    pad1: u32 = 0,
    scratch_handle: u64 = 0,
    gc_span: ?*GcObject = null,
};

pub const ByteCursorStore = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(ByteCursorSlot) = .empty,
    free_list: std.ArrayList(u32) = .empty,

    pub fn init(allocator: std.mem.Allocator) RuntimeError!ByteCursorStore {
        var slots: std.ArrayList(ByteCursorSlot) = .empty;
        slots.ensureTotalCapacity(allocator, 32) catch return error.OutOfMemory;
        var free_list: std.ArrayList(u32) = .empty;
        free_list.ensureTotalCapacity(allocator, 32) catch return error.OutOfMemory;
        return .{
            .allocator = allocator,
            .slots = slots,
            .free_list = free_list,
        };
    }

    pub fn deinit(self: *ByteCursorStore) void {
        self.slots.deinit(self.allocator);
        self.free_list.deinit(self.allocator);
    }

    pub fn attachToGc(self: *ByteCursorStore, gc: *GenGc) RuntimeError!void {
        try gc.registerHandleHook(.{
            .ctx = self,
            .visit_fn = &visitRoots,
        });
    }

    fn visitRoots(ctx: *anyopaque, updater: *const fn (*GenGc, *?*GcObject) gc_mod.GcError!void, gc: *GenGc) gc_mod.GcError!void {
        const self: *ByteCursorStore = @ptrCast(@alignCast(ctx));
        for (self.slots.items) |*slot| {
            if (slot.backing == .gc_span and slot.gc_span != null) {
                try updater(gc, &slot.gc_span);
            }
        }
    }

    pub fn allocSlot(self: *ByteCursorStore, backing: BackingKind, is_writer: bool, scratch_handle: u64, gc_span: ?*GcObject) RuntimeError!u64 {
        if (self.free_list.pop()) |idx| {
            const s = &self.slots.items[idx];
            s.backing = backing;
            s.is_writer = is_writer;
            s.offset = 0;
            s.scratch_handle = scratch_handle;
            s.gc_span = gc_span;
            return (@as(u64, s.generation) << 32) | @as(u64, idx);
        }
        const idx: u32 = @intCast(self.slots.items.len);
        self.slots.append(self.allocator, .{
            .generation = 1,
            .backing = backing,
            .is_writer = is_writer,
            .offset = 0,
            .scratch_handle = scratch_handle,
            .gc_span = gc_span,
        }) catch return error.OutOfMemory;
        return (@as(u64, 1) << 32) | @as(u64, idx);
    }

    pub fn resolve(self: *ByteCursorStore, handle: u64) RuntimeError!*ByteCursorSlot {
        const idx: u32 = @truncate(handle);
        const gen: u32 = @truncate(handle >> 32);
        if (gen == 0 or idx >= self.slots.items.len) return error.SpanExpired;
        const s = &self.slots.items[idx];
        if (s.backing == .empty or s.generation != gen) return error.SpanExpired;
        return s;
    }

    pub fn release(self: *ByteCursorStore, handle: u64) void {
        const idx: u32 = @truncate(handle);
        const gen: u32 = @truncate(handle >> 32);
        if (gen == 0 or idx >= self.slots.items.len) return;
        const s = &self.slots.items[idx];
        if (s.backing == .empty or s.generation != gen) return;
        s.backing = .empty;
        s.is_writer = false;
        s.offset = 0;
        s.scratch_handle = 0;
        s.gc_span = null;
        s.generation +%= 1;
        if (s.generation == 0) s.generation = 1;
        self.free_list.append(self.allocator, idx) catch {};
    }

    pub fn liveCount(self: *const ByteCursorStore) usize {
        var n: usize = 0;
        for (self.slots.items) |s| {
            if (s.backing != .empty) n += 1;
        }
        return n;
    }
};

/// Allocate a `ReadScratchSpan<T>` in the active `ValueArena` and populate it from
/// a `ScratchSpan<T>` / `ReadScratchSpan<T>`, a GC `ReadSpan<T>` / `Span<T>`, or a GC `Array<T>`.
pub fn allocReadScratchSpanFromVal(rt: *R06Runtime, elem_kind: u8, src: TsfgVal) RuntimeError!u64 {
    const arena = rt.activeArena();
    switch (src.tag) {
        values.TAG_SCRATCH_SPAN => {
            const src_meta = try arena.validateScratchHandle(src.payload);
            if (src_meta.elem_kind != elem_kind) return error.InvalidHandle;
            const handle = try arena.allocScratchHandle(elem_kind, src_meta.len, false);
            if (src_meta.byte_len > 0) {
                const dst_meta = try arena.validateScratchHandle(handle);
                const src_start: usize = src_meta.byte_offset;
                const dst_start: usize = dst_meta.byte_offset;
                const nbytes: usize = src_meta.byte_len;
                @memcpy(arena.buf[dst_start .. dst_start + nbytes], arena.buf[src_start .. src_start + nbytes]);
            }
            return handle;
        },
        values.TAG_SPAN => {
            const sp = src.asGcPtr() orelse return error.InvalidHandle;
            const len = try array_ops.spanLen(sp);
            const handle = try arena.allocScratchHandle(elem_kind, len, false);
            const arr = if (sp.edges.len > 0) sp.edges[0] else null;
            if (elem_kind == values.SCRATCH_ELEM_U8 and len > 0 and arr != null and array_ops.isPackedByteArray(arr.?)) {
                const sp_start: usize = @as(u32, @truncate(sp.scalars[0]));
                if (sp_start + len > arr.?.bytes.len) return error.IndexOutOfBounds;
                const dst_meta = try arena.validateScratchHandle(handle);
                const dst_start: usize = dst_meta.byte_offset;
                @memcpy(arena.buf[dst_start .. dst_start + len], arr.?.bytes[sp_start .. sp_start + len]);
            } else {
                var i: u32 = 0;
                while (i < len) : (i += 1) {
                    const elem = try array_ops.spanGet(sp, i);
                    try arena.scratchHandleSetInit(handle, i, elem);
                }
            }
            return handle;
        },
        values.TAG_ARRAY => {
            const arr = src.asGcPtr() orelse return error.InvalidHandle;
            const len = array_ops.arrayLen(arr);
            const handle = try arena.allocScratchHandle(elem_kind, len, false);
            if (elem_kind == values.SCRATCH_ELEM_U8 and len > 0 and array_ops.isPackedByteArray(arr)) {
                if (len > arr.bytes.len) return error.IndexOutOfBounds;
                const dst_meta = try arena.validateScratchHandle(handle);
                const dst_start: usize = dst_meta.byte_offset;
                @memcpy(arena.buf[dst_start .. dst_start + len], arr.bytes[0..len]);
            } else {
                var i: u32 = 0;
                while (i < len) : (i += 1) {
                    const elem = try array_ops.arrayGet(arr, i);
                    try arena.scratchHandleSetInit(handle, i, elem);
                }
            }
            return handle;
        },
        else => return error.InvalidHandle,
    }
}

pub fn byteViewNew(rt: *R06Runtime, view: TsfgVal, is_writer: bool) RuntimeError!TsfgVal {
    switch (view.tag) {
        values.TAG_SCRATCH_SPAN => {
            const arena = rt.activeArena();
            const meta = try arena.validateScratchHandle(view.payload);
            if (meta.elem_kind != values.SCRATCH_ELEM_U8) return error.InvalidHandle;
            if (is_writer and meta.is_mut == 0) return error.SpanReadOnly;
            const handle = try rt.byte_cursors.allocSlot(.scratch_span, is_writer, view.payload, null);
            return .{
                .tag = if (is_writer) values.TAG_BYTE_WRITER else values.TAG_BYTE_READER,
                .payload = handle,
            };
        },
        values.TAG_SPAN => {
            const sp = view.asGcPtr() orelse return error.InvalidHandle;
            if (!array_ops.spanIsLive(sp)) return error.SpanExpired;
            if (is_writer and !array_ops.spanIsMutable(sp)) return error.SpanReadOnly;
            const handle = try rt.byte_cursors.allocSlot(.gc_span, is_writer, 0, sp);
            return .{
                .tag = if (is_writer) values.TAG_BYTE_WRITER else values.TAG_BYTE_READER,
                .payload = handle,
            };
        },
        else => return error.InvalidHandle,
    }
}

pub fn byteViewRelease(rt: *R06Runtime, cursor_val: TsfgVal) void {
    if (cursor_val.tag != values.TAG_BYTE_READER and cursor_val.tag != values.TAG_BYTE_WRITER) return;
    rt.byte_cursors.release(cursor_val.payload);
}

fn viewLen(rt: *R06Runtime, slot: *const ByteCursorSlot) RuntimeError!u32 {
    return switch (slot.backing) {
        .scratch_span => blk: {
            const arena = rt.activeArena();
            const meta = try arena.validateScratchHandle(slot.scratch_handle);
            if (meta.elem_kind != values.SCRATCH_ELEM_U8) return error.InvalidHandle;
            break :blk meta.len;
        },
        .gc_span => blk: {
            const sp = slot.gc_span orelse return error.SpanExpired;
            break :blk try array_ops.spanLen(sp);
        },
        .empty => error.SpanExpired,
    };
}

fn readBytesChecked(rt: *R06Runtime, slot: *ByteCursorSlot, comptime width: u32) RuntimeError![width]u8 {
    if (slot.backing == .scratch_span) {
        if (rt.activeArena().resolveScratchFast(slot.scratch_handle)) |view| {
            if (view.elem_kind == values.SCRATCH_ELEM_U8) {
                const off64: u64 = slot.offset;
                const end64: u64 = off64 + width;
                if (end64 <= view.len) {
                    var out_fast: [width]u8 = undefined;
                    @memcpy(&out_fast, (view.ptr + slot.offset)[0..width]);
                    slot.offset = @intCast(end64);
                    return out_fast;
                }
            }
        }
    }
    const total_len = try viewLen(rt, slot);
    const end = std.math.add(u32, slot.offset, width) catch return error.IndexOutOfBounds;
    if (end > total_len) return error.IndexOutOfBounds;
    var out: [width]u8 = undefined;
    switch (slot.backing) {
        .scratch_span => {
            const arena = rt.activeArena();
            const raw = try arena.scratchHandleRawBytes(slot.scratch_handle);
            @memcpy(&out, raw[slot.offset..end]);
        },
        .gc_span => {
            const sp = slot.gc_span orelse return error.SpanExpired;
            const arr = if (sp.edges.len > 0) sp.edges[0] else null;
            if (arr != null and array_ops.isPackedByteArray(arr.?)) {
                const sp_start: usize = @as(u32, @truncate(sp.scalars[0]));
                if (sp_start + end > arr.?.bytes.len) return error.IndexOutOfBounds;
                @memcpy(&out, arr.?.bytes[sp_start + slot.offset .. sp_start + end]);
            } else {
                var i: u32 = 0;
                while (i < width) : (i += 1) {
                    const elem = try array_ops.spanGet(sp, slot.offset + i);
                    out[i] = @truncate(elem.payload);
                }
            }
        },
        .empty => return error.SpanExpired,
    }
    slot.offset = end;
    return out;
}

fn writeBytesChecked(rt: *R06Runtime, slot: *ByteCursorSlot, comptime width: u32, bytes: [width]u8) RuntimeError!void {
    if (!slot.is_writer) return error.SpanReadOnly;
    if (slot.backing == .scratch_span) {
        if (rt.activeArena().resolveScratchFast(slot.scratch_handle)) |view| {
            if (view.elem_kind == values.SCRATCH_ELEM_U8 and view.is_mut != 0) {
                const off64: u64 = slot.offset;
                const end64: u64 = off64 + width;
                if (end64 <= view.len) {
                    @memcpy((view.ptr + slot.offset)[0..width], &bytes);
                    slot.offset = @intCast(end64);
                    return;
                }
            }
        }
    }
    const total_len = try viewLen(rt, slot);
    const end = std.math.add(u32, slot.offset, width) catch return error.IndexOutOfBounds;
    if (end > total_len) return error.IndexOutOfBounds;
    switch (slot.backing) {
        .scratch_span => {
            const arena = rt.activeArena();
            const raw = try arena.scratchHandleRawBytesMut(slot.scratch_handle);
            @memcpy(raw[slot.offset..end], &bytes);
        },
        .gc_span => {
            const sp = slot.gc_span orelse return error.SpanExpired;
            if (!array_ops.spanIsMutable(sp)) return error.SpanReadOnly;
            const arr = if (sp.edges.len > 0) sp.edges[0] else null;
            if (arr != null and array_ops.isPackedByteArray(arr.?)) {
                const sp_start: usize = @as(u32, @truncate(sp.scalars[0]));
                if (sp_start + end > arr.?.bytes.len) return error.IndexOutOfBounds;
                @memcpy(arr.?.bytes[sp_start + slot.offset .. sp_start + end], &bytes);
            } else {
                var i: u32 = 0;
                while (i < width) : (i += 1) {
                    try array_ops.spanSet(rt, sp, slot.offset + i, TsfgVal.fromU32(bytes[i]));
                }
            }
        },
        .empty => return error.SpanExpired,
    }
    slot.offset = end;
}

fn argToU32(v: TsfgVal) RuntimeError!u32 {
    return switch (v.tag) {
        values.TAG_U32, values.TAG_I32, values.TAG_U64, values.TAG_I64 => @truncate(v.payload),
        else => error.InvalidHandle,
    };
}

fn argToU64(v: TsfgVal) RuntimeError!u64 {
    return switch (v.tag) {
        values.TAG_U64, values.TAG_I64 => v.payload,
        values.TAG_I32 => @bitCast(@as(i64, v.asI32())),
        values.TAG_U32 => @as(u64, v.asU32()),
        else => error.InvalidHandle,
    };
}

fn argToF32Bits(v: TsfgVal) RuntimeError!u32 {
    return switch (v.tag) {
        values.TAG_F32 => blk: {
            const f = v.asF32();
            break :blk if (std.math.isNan(f)) values.CANON_NAN_F32_BITS else @bitCast(f);
        },
        values.TAG_F64 => blk: {
            const f: f32 = @floatCast(v.asF64());
            break :blk if (std.math.isNan(f)) values.CANON_NAN_F32_BITS else @bitCast(f);
        },
        else => error.InvalidHandle,
    };
}

fn argToF64Bits(v: TsfgVal) RuntimeError!u64 {
    return switch (v.tag) {
        values.TAG_F64 => blk: {
            const f = v.asF64();
            break :blk if (std.math.isNan(f)) values.CANON_NAN_F64_BITS else @bitCast(f);
        },
        values.TAG_F32 => blk: {
            const f: f64 = @floatCast(v.asF32());
            break :blk if (std.math.isNan(f)) values.CANON_NAN_F64_BITS else @bitCast(f);
        },
        else => error.InvalidHandle,
    };
}

pub fn evalByteOp(rt: *R06Runtime, op_code: u32, cursor_val: TsfgVal, arg: TsfgVal) RuntimeError!TsfgVal {
    if (cursor_val.tag != values.TAG_BYTE_READER and cursor_val.tag != values.TAG_BYTE_WRITER) {
        return error.InvalidHandle;
    }
    const slot = try rt.byte_cursors.resolve(cursor_val.payload);
    const op: u16 = @truncate(op_code);
    switch (op) {
        BYTE_OP_OFFSET => {
            _ = try viewLen(rt, slot);
            return TsfgVal.fromU32(slot.offset);
        },
        BYTE_OP_REMAINING => {
            const total = try viewLen(rt, slot);
            return TsfgVal.fromU32(if (slot.offset <= total) total - slot.offset else 0);
        },
        BYTE_OP_SEEK => {
            const total = try viewLen(rt, slot);
            const target = try argToU32(arg);
            if (target > total) return error.IndexOutOfBounds;
            slot.offset = target;
            return TsfgVal.undef();
        },
        BYTE_OP_READ_U8 => {
            const b = try readBytesChecked(rt, slot, 1);
            return TsfgVal.fromU32(b[0]);
        },
        BYTE_OP_READ_I8 => {
            const b = try readBytesChecked(rt, slot, 1);
            return TsfgVal.fromI32(@as(i32, @as(i8, @bitCast(b[0]))));
        },
        BYTE_OP_READ_U16_LE => {
            const b = try readBytesChecked(rt, slot, 2);
            return TsfgVal.fromU32(std.mem.readInt(u16, &b, .little));
        },
        BYTE_OP_READ_U16_BE => {
            const b = try readBytesChecked(rt, slot, 2);
            return TsfgVal.fromU32(std.mem.readInt(u16, &b, .big));
        },
        BYTE_OP_READ_I16_LE => {
            const b = try readBytesChecked(rt, slot, 2);
            return TsfgVal.fromI32(@as(i32, std.mem.readInt(i16, &b, .little)));
        },
        BYTE_OP_READ_I16_BE => {
            const b = try readBytesChecked(rt, slot, 2);
            return TsfgVal.fromI32(@as(i32, std.mem.readInt(i16, &b, .big)));
        },
        BYTE_OP_READ_I32_LE => {
            const b = try readBytesChecked(rt, slot, 4);
            return TsfgVal.fromI32(std.mem.readInt(i32, &b, .little));
        },
        BYTE_OP_READ_I32_BE => {
            const b = try readBytesChecked(rt, slot, 4);
            return TsfgVal.fromI32(std.mem.readInt(i32, &b, .big));
        },
        BYTE_OP_READ_U32_LE => {
            const b = try readBytesChecked(rt, slot, 4);
            return TsfgVal.fromU32(std.mem.readInt(u32, &b, .little));
        },
        BYTE_OP_READ_U32_BE => {
            const b = try readBytesChecked(rt, slot, 4);
            return TsfgVal.fromU32(std.mem.readInt(u32, &b, .big));
        },
        BYTE_OP_READ_I64_LE => {
            const b = try readBytesChecked(rt, slot, 8);
            return TsfgVal.fromI64(std.mem.readInt(i64, &b, .little));
        },
        BYTE_OP_READ_I64_BE => {
            const b = try readBytesChecked(rt, slot, 8);
            return TsfgVal.fromI64(std.mem.readInt(i64, &b, .big));
        },
        BYTE_OP_READ_U64_LE => {
            const b = try readBytesChecked(rt, slot, 8);
            return TsfgVal.fromU64(std.mem.readInt(u64, &b, .little));
        },
        BYTE_OP_READ_U64_BE => {
            const b = try readBytesChecked(rt, slot, 8);
            return TsfgVal.fromU64(std.mem.readInt(u64, &b, .big));
        },
        BYTE_OP_READ_F32_LE, BYTE_OP_READ_F32_BE => {
            const b = try readBytesChecked(rt, slot, 4);
            const raw = std.mem.readInt(u32, &b, if (op == BYTE_OP_READ_F32_LE) .little else .big);
            const f: f32 = @bitCast(raw);
            return TsfgVal.fromF32Bits(if (std.math.isNan(f)) values.CANON_NAN_F32_BITS else raw);
        },
        BYTE_OP_READ_F64_LE, BYTE_OP_READ_F64_BE => {
            const b = try readBytesChecked(rt, slot, 8);
            const raw = std.mem.readInt(u64, &b, if (op == BYTE_OP_READ_F64_LE) .little else .big);
            const f: f64 = @bitCast(raw);
            return TsfgVal.fromF64Bits(if (std.math.isNan(f)) values.CANON_NAN_F64_BITS else raw);
        },
        BYTE_OP_WRITE_U8, BYTE_OP_WRITE_I8 => {
            const v: u8 = @truncate(try argToU32(arg));
            try writeBytesChecked(rt, slot, 1, .{v});
            return TsfgVal.undef();
        },
        BYTE_OP_WRITE_U16_LE, BYTE_OP_WRITE_I16_LE => {
            var b: [2]u8 = undefined;
            std.mem.writeInt(u16, &b, @truncate(try argToU32(arg)), .little);
            try writeBytesChecked(rt, slot, 2, b);
            return TsfgVal.undef();
        },
        BYTE_OP_WRITE_U16_BE, BYTE_OP_WRITE_I16_BE => {
            var b: [2]u8 = undefined;
            std.mem.writeInt(u16, &b, @truncate(try argToU32(arg)), .big);
            try writeBytesChecked(rt, slot, 2, b);
            return TsfgVal.undef();
        },
        BYTE_OP_WRITE_I32_LE, BYTE_OP_WRITE_U32_LE => {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, try argToU32(arg), .little);
            try writeBytesChecked(rt, slot, 4, b);
            return TsfgVal.undef();
        },
        BYTE_OP_WRITE_I32_BE, BYTE_OP_WRITE_U32_BE => {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, try argToU32(arg), .big);
            try writeBytesChecked(rt, slot, 4, b);
            return TsfgVal.undef();
        },
        BYTE_OP_WRITE_I64_LE, BYTE_OP_WRITE_U64_LE => {
            var b: [8]u8 = undefined;
            std.mem.writeInt(u64, &b, try argToU64(arg), .little);
            try writeBytesChecked(rt, slot, 8, b);
            return TsfgVal.undef();
        },
        BYTE_OP_WRITE_I64_BE, BYTE_OP_WRITE_U64_BE => {
            var b: [8]u8 = undefined;
            std.mem.writeInt(u64, &b, try argToU64(arg), .big);
            try writeBytesChecked(rt, slot, 8, b);
            return TsfgVal.undef();
        },
        BYTE_OP_WRITE_F32_LE, BYTE_OP_WRITE_F32_BE => {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, try argToF32Bits(arg), if (op == BYTE_OP_WRITE_F32_LE) .little else .big);
            try writeBytesChecked(rt, slot, 4, b);
            return TsfgVal.undef();
        },
        BYTE_OP_WRITE_F64_LE, BYTE_OP_WRITE_F64_BE => {
            var b: [8]u8 = undefined;
            std.mem.writeInt(u64, &b, try argToF64Bits(arg), if (op == BYTE_OP_WRITE_F64_LE) .little else .big);
            try writeBytesChecked(rt, slot, 8, b);
            return TsfgVal.undef();
        },
        BYTE_OP_WRITE_UTF8 => {
            if (!slot.is_writer) return error.SpanReadOnly;
            if (arg.tag != values.TAG_STRING) return error.InvalidHandle;
            const str_obj = arg.asGcPtr() orelse return error.InvalidHandle;
            if (str_obj.kind != .string_obj) return error.InvalidHandle;
            const total_len = try viewLen(rt, slot);
            const byte_len_usize = string_ops.stringCopyUtf8Lossy(str_obj, null, 0);
            if (byte_len_usize > std.math.maxInt(u32)) return error.IndexOutOfBounds;
            const byte_len: u32 = @intCast(byte_len_usize);
            const end = std.math.add(u32, slot.offset, byte_len) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            if (byte_len > 0) {
                switch (slot.backing) {
                    .scratch_span => {
                        const arena = rt.activeArena();
                        const raw = try arena.scratchHandleRawBytesMut(slot.scratch_handle);
                        _ = string_ops.stringCopyUtf8Lossy(str_obj, raw.ptr + slot.offset, byte_len);
                    },
                    .gc_span => {
                        const sp = slot.gc_span orelse return error.SpanExpired;
                        if (!array_ops.spanIsMutable(sp)) return error.SpanReadOnly;
                        const arr = if (sp.edges.len > 0) sp.edges[0] else null;
                        if (arr != null and array_ops.isPackedByteArray(arr.?)) {
                            const sp_start: usize = @as(u32, @truncate(sp.scalars[0]));
                            if (sp_start + end > arr.?.bytes.len) return error.IndexOutOfBounds;
                            _ = string_ops.stringCopyUtf8Lossy(str_obj, arr.?.bytes.ptr + sp_start + slot.offset, byte_len);
                        } else if (std.unicode.utf8ValidateSlice(str_obj.bytes)) {
                            var i: u32 = 0;
                            while (i < byte_len) : (i += 1) {
                                try array_ops.spanSet(rt, sp, slot.offset + i, TsfgVal.fromU32(str_obj.bytes[i]));
                            }
                        } else {
                            const full = try string_ops.stringToLossyUtf8Alloc(rt.allocator, str_obj);
                            defer rt.allocator.free(full);
                            var i: u32 = 0;
                            while (i < byte_len) : (i += 1) {
                                try array_ops.spanSet(rt, sp, slot.offset + i, TsfgVal.fromU32(full[i]));
                            }
                        }
                    },
                    .empty => return error.SpanExpired,
                }
            }
            slot.offset = end;
            return TsfgVal.fromU32(byte_len);
        },
        BYTE_OP_RESET => {
            _ = try viewLen(rt, slot);
            slot.offset = 0;
            return TsfgVal.undef();
        },
        else => return error.InvalidHandle,
    }
}

/// Zero-allocation stateless binary writes into a mutable `ScratchSpan<u8>` at `offset`.
/// - `op_code` 0..5 (`u8`, `u16_le`, `u32_le`, `u64_le`, `f32_le`, `f64_le`): returns `offset + width`.
/// - `op_code` 6 (`utf8`): writes lossy UTF-8 bytes of `TAG_STRING` at `offset`, returns `bytes_written`.
/// Validates handle generation, `elem_kind == U8`, mutability, and bounds atomically (zero partial writes).
pub fn evalScratchWriteOp(
    rt: *R06Runtime,
    op_code: u32,
    span_h: u64,
    offset: u32,
    val: TsfgVal,
) RuntimeError!u32 {
    const arena = rt.activeArena();
    const meta = try arena.validateScratchHandle(span_h);
    if (meta.elem_kind != values.SCRATCH_ELEM_U8) return error.InvalidHandle;
    if (meta.is_mut == 0) return error.SpanReadOnly;
    const raw = arena.buf[@as(usize, meta.byte_offset) .. @as(usize, meta.byte_offset) + @as(usize, meta.byte_len)];
    const total_len: u32 = meta.len;

    switch (op_code) {
        SCRATCH_WRITE_OP_U8 => {
            const end = std.math.add(u32, offset, 1) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            raw[offset] = @truncate(try argToU32(val));
            return end;
        },
        SCRATCH_WRITE_OP_U16_LE => {
            const end = std.math.add(u32, offset, 2) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            const v: u16 = @truncate(try argToU32(val));
            std.mem.writeInt(u16, raw[offset..][0..2], v, .little);
            return end;
        },
        SCRATCH_WRITE_OP_U32_LE => {
            const end = std.math.add(u32, offset, 4) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            const v: u32 = try argToU32(val);
            std.mem.writeInt(u32, raw[offset..][0..4], v, .little);
            return end;
        },
        SCRATCH_WRITE_OP_U64_LE => {
            const end = std.math.add(u32, offset, 8) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            const v: u64 = try argToU64(val);
            std.mem.writeInt(u64, raw[offset..][0..8], v, .little);
            return end;
        },
        SCRATCH_WRITE_OP_F32_LE => {
            const end = std.math.add(u32, offset, 4) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            const bits = try argToF32Bits(val);
            std.mem.writeInt(u32, raw[offset..][0..4], bits, .little);
            return end;
        },
        SCRATCH_WRITE_OP_F64_LE => {
            const end = std.math.add(u32, offset, 8) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            const bits = try argToF64Bits(val);
            std.mem.writeInt(u64, raw[offset..][0..8], bits, .little);
            return end;
        },
        SCRATCH_WRITE_OP_UTF8 => {
            if (val.tag != values.TAG_STRING) return error.InvalidHandle;
            const str_obj = val.asGcPtr() orelse return error.InvalidHandle;
            if (str_obj.kind != .string_obj) return error.InvalidHandle;
            const byte_len_usize = string_ops.stringCopyUtf8Lossy(str_obj, null, 0);
            if (byte_len_usize > std.math.maxInt(u32)) return error.IndexOutOfBounds;
            const byte_len: u32 = @intCast(byte_len_usize);
            const end = std.math.add(u32, offset, byte_len) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            if (byte_len > 0) {
                _ = string_ops.stringCopyUtf8Lossy(str_obj, raw.ptr + offset, byte_len);
            }
            return byte_len;
        },
        SCRATCH_WRITE_OP_FMT_I64 => {
            const iv: i64 = switch (val.tag) {
                values.TAG_I32 => val.asI32(),
                values.TAG_U32 => @intCast(val.asU32()),
                values.TAG_I64 => @bitCast(val.payload),
                values.TAG_U64 => @bitCast(val.payload),
                else => return error.InvalidHandle,
            };
            var tmp: [32]u8 = undefined;
            const txt = std.fmt.bufPrint(&tmp, "{d}", .{iv}) catch return error.IndexOutOfBounds;
            const n: u32 = @intCast(txt.len);
            const end = std.math.add(u32, offset, n) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            @memcpy(raw[offset..end], txt);
            return end;
        },
        SCRATCH_WRITE_OP_FMT_U64 => {
            const uv: u64 = switch (val.tag) {
                values.TAG_U32 => val.asU32(),
                values.TAG_I32 => @as(u32, @bitCast(val.asI32())),
                values.TAG_U64, values.TAG_I64 => val.payload,
                else => return error.InvalidHandle,
            };
            var tmp: [32]u8 = undefined;
            const txt = std.fmt.bufPrint(&tmp, "{d}", .{uv}) catch return error.IndexOutOfBounds;
            const n: u32 = @intCast(txt.len);
            const end = std.math.add(u32, offset, n) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            @memcpy(raw[offset..end], txt);
            return end;
        },
        SCRATCH_WRITE_OP_FMT_F64 => {
            const fv: f64 = switch (val.tag) {
                values.TAG_F64 => @bitCast(val.payload),
                values.TAG_F32 => @floatCast(val.asF32()),
                else => return error.InvalidHandle,
            };
            var tmp: [64]u8 = undefined;
            const txt: []const u8 = if (std.math.isNan(fv))
                "NaN"
            else if (std.math.isPositiveInf(fv))
                "Infinity"
            else if (std.math.isNegativeInf(fv))
                "-Infinity"
            else if (fv == 0.0)
                "0"
            else
                std.fmt.bufPrint(&tmp, "{d}", .{fv}) catch return error.IndexOutOfBounds;
            const n: u32 = @intCast(txt.len);
            const end = std.math.add(u32, offset, n) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            @memcpy(raw[offset..end], txt);
            return end;
        },
        SCRATCH_WRITE_OP_FMT_F32 => {
            const fv: f32 = switch (val.tag) {
                values.TAG_F32 => val.asF32(),
                values.TAG_F64 => @floatCast(@as(f64, @bitCast(val.payload))),
                else => return error.InvalidHandle,
            };
            var tmp: [64]u8 = undefined;
            const txt: []const u8 = if (std.math.isNan(fv))
                "NaN"
            else if (std.math.isPositiveInf(fv))
                "Infinity"
            else if (std.math.isNegativeInf(fv))
                "-Infinity"
            else if (fv == 0.0)
                "0"
            else
                std.fmt.bufPrint(&tmp, "{d}", .{fv}) catch return error.IndexOutOfBounds;
            const n: u32 = @intCast(txt.len);
            const end = std.math.add(u32, offset, n) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            @memcpy(raw[offset..end], txt);
            return end;
        },
        SCRATCH_WRITE_OP_FMT_FX32 => {
            const q: i32 = switch (val.tag) {
                values.TAG_I32, values.TAG_U32, values.TAG_I64, values.TAG_U64 => @bitCast(@as(u32, @truncate(val.payload))),
                else => return error.InvalidHandle,
            };
            const neg = q < 0;
            const mag: u64 = if (neg) @intCast(-@as(i64, q)) else @intCast(q);
            var ip: u64 = mag >> 16;
            const rem: u64 = mag & 0xFFFF;
            var frac: u64 = (rem * 100_000 + 32_768) >> 16;
            if (frac >= 100_000) {
                ip += 1;
                frac -= 100_000;
            }
            var tmp: [32]u8 = undefined;
            const txt = if (frac == 0)
                std.fmt.bufPrint(&tmp, "{s}{d}", .{ if (neg and ip != 0) "-" else "", ip }) catch return error.IndexOutOfBounds
            else blk: {
                var frac_buf: [5]u8 = undefined;
                _ = std.fmt.bufPrint(&frac_buf, "{d:0>5}", .{frac}) catch return error.IndexOutOfBounds;
                var flen: usize = 5;
                while (flen > 0 and frac_buf[flen - 1] == '0') flen -= 1;
                break :blk std.fmt.bufPrint(&tmp, "{s}{d}.{s}", .{ if (neg) "-" else "", ip, frac_buf[0..flen] }) catch return error.IndexOutOfBounds;
            };
            const n: u32 = @intCast(txt.len);
            const end = std.math.add(u32, offset, n) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            @memcpy(raw[offset..end], txt);
            return end;
        },
        SCRATCH_WRITE_OP_FMT_FX64 => {
            const q: i64 = switch (val.tag) {
                values.TAG_I64, values.TAG_U64 => @bitCast(val.payload),
                values.TAG_I32 => val.asI32(),
                values.TAG_U32 => val.asU32(),
                else => return error.InvalidHandle,
            };
            const neg = q < 0;
            const mag: u64 = if (neg) 0 -% @as(u64, @bitCast(q)) else @bitCast(q);
            var ip: u64 = mag >> 32;
            const rem: u128 = mag & 0xFFFF_FFFF;
            var frac: u64 = @intCast((rem * 1_000_000 + (@as(u128, 1) << 31)) >> 32);
            if (frac >= 1_000_000) {
                ip += 1;
                frac -= 1_000_000;
            }
            var tmp: [40]u8 = undefined;
            const txt = if (frac == 0)
                std.fmt.bufPrint(&tmp, "{s}{d}", .{ if (neg and ip != 0) "-" else "", ip }) catch return error.IndexOutOfBounds
            else blk: {
                var frac_buf: [6]u8 = undefined;
                _ = std.fmt.bufPrint(&frac_buf, "{d:0>6}", .{frac}) catch return error.IndexOutOfBounds;
                var flen: usize = 6;
                while (flen > 0 and frac_buf[flen - 1] == '0') flen -= 1;
                break :blk std.fmt.bufPrint(&tmp, "{s}{d}.{s}", .{ if (neg) "-" else "", ip, frac_buf[0..flen] }) catch return error.IndexOutOfBounds;
            };
            const n: u32 = @intCast(txt.len);
            const end = std.math.add(u32, offset, n) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            @memcpy(raw[offset..end], txt);
            return end;
        },
        SCRATCH_WRITE_OP_FMT_BOOL => {
            if (val.tag != values.TAG_BOOL) return error.InvalidHandle;
            const txt: []const u8 = if (val.payload != 0) "true" else "false";
            const n: u32 = @intCast(txt.len);
            const end = std.math.add(u32, offset, n) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            @memcpy(raw[offset..end], txt);
            return end;
        },
        SCRATCH_WRITE_OP_FMT_STR_VIEW => {
            const src_bytes: []const u8 = switch (val.tag) {
                values.TAG_SCRATCH_SPAN => blk: {
                    if (val.payload == span_h) return error.InvalidHandle;
                    const sm = try arena.validateScratchHandle(val.payload);
                    if (sm.elem_kind != values.SCRATCH_ELEM_U8) return error.InvalidHandle;
                    const ss: usize = sm.byte_offset;
                    break :blk arena.buf[ss .. ss + @as(usize, sm.byte_len)];
                },
                values.TAG_STRING => blk: {
                    const str_obj = val.asGcPtr() orelse return error.InvalidHandle;
                    const sv = try string_ops.stringToStrictView(str_obj);
                    break :blk sv.ptr[0..sv.len];
                },
                else => return error.InvalidHandle,
            };
            if (src_bytes.len > std.math.maxInt(u32)) return error.IndexOutOfBounds;
            const n: u32 = @intCast(src_bytes.len);
            const end = std.math.add(u32, offset, n) catch return error.IndexOutOfBounds;
            if (end > total_len) return error.IndexOutOfBounds;
            if (n > 0) @memcpy(raw[offset..end], src_bytes);
            return end;
        },
        SCRATCH_WRITE_OP_SET_LEN_FREEZE => {
            if (offset > total_len) return error.IndexOutOfBounds;
            const slot_idx: u32 = @truncate(span_h);
            arena.slots[slot_idx].len = offset;
            arena.slots[slot_idx].byte_len = offset;
            arena.slots[slot_idx].is_mut = 0;
            return offset;
        },
        else => return error.InvalidHandle,
    }
}
