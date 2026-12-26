// SPDX-License-Identifier: MIT

const std = @import("std");
const gc = @import("../gen-gc.zig");
const vm = @import("../tsfg-vm.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const platform = @import("../tsfg-platform.zig");
const numeric_ops = @import("../core/numeric-ops.zig");
const engine = @import("engine.zig");

const TsfgVal = engine.TsfgVal;
const TsfgStringView = engine.TsfgStringView;
const TRAP_NONE = engine.TRAP_NONE;
const TRAP_DIVIDE_ZERO = engine.TRAP_DIVIDE_ZERO;
const TRAP_BOUNDS = engine.TRAP_BOUNDS;
const TRAP_BORROW_CONFLICT = engine.TRAP_BORROW_CONFLICT;
const TRAP_SPAN_EXPIRED = engine.TRAP_SPAN_EXPIRED;
const TRAP_SPAN_READONLY = engine.TRAP_SPAN_READONLY;
const TRAP_TDZ = engine.TRAP_TDZ;
const TRAP_OOM = engine.TRAP_OOM;
const TRAP_INVALID_HANDLE = engine.TRAP_INVALID_HANDLE;
const TRAP_REMAINDER_ZERO = engine.TRAP_REMAINDER_ZERO;
const TRAP_SHIFT_COUNT = engine.TRAP_SHIFT_COUNT;
const TRAP_INVALID_UTF8 = engine.TRAP_INVALID_UTF8;
const unwrapEngine = engine.unwrapEngine;
const unwrapObj = engine.unwrapObj;

pub fn alloc_array(handle: ?*anyopaque, initial_len: u32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const arr = eng.rt.allocArray(initial_len, initial_len) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return arr;
}

pub fn alloc_byte_array(handle: ?*anyopaque, initial_len: u32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const arr = eng.rt.allocByteArray(initial_len, initial_len) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return arr;
}

pub fn alloc_packed_array(handle: ?*anyopaque, elem_kind: u32, initial_len: u32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const arr = eng.rt.allocPackedArray(elem_kind, initial_len, initial_len) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return arr;
}

pub fn array_len(arr_raw: ?*anyopaque) u32 {
    const arr = unwrapObj(arr_raw) orelse return 0;
    if (arr.getKind() == .array_backing) return core_rt.R06Runtime.arrayLen(arr);
    if (arr.getKind() == .span_obj) return core_rt.R06Runtime.spanLen(arr) catch 0;
    return 0;
}

pub fn array_get(handle: ?*anyopaque, arr_raw: ?*anyopaque, idx: u32) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const arr = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    if (arr.getKind() == .span_obj) {
        return core_rt.R06Runtime.spanGet(arr, idx) catch |err| {
            const tc = switch (err) {
                error.SpanExpired => TRAP_SPAN_EXPIRED,
                error.IndexOutOfBounds => TRAP_BOUNDS,
                else => TRAP_INVALID_HANDLE,
            };
            eng.aot.setTrap(tc);
            return TsfgVal.undef();
        };
    }
    return core_rt.R06Runtime.arrayGet(arr, idx) catch |err| {
        const tc = switch (err) {
            error.IndexOutOfBounds => TRAP_BOUNDS,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub fn array_set(handle: ?*anyopaque, arr_raw: ?*anyopaque, idx: u32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    if (arr_slot.?.getKind() == .span_obj) {
        eng.rt.spanSet(arr_slot.?, idx, val) catch |err| {
            const tc = switch (err) {
                error.SpanExpired => TRAP_SPAN_EXPIRED,
                error.SpanReadOnly => TRAP_SPAN_READONLY,
                error.IndexOutOfBounds => TRAP_BOUNDS,
                error.OutOfMemory => TRAP_OOM,
                else => TRAP_INVALID_HANDLE,
            };
            eng.aot.setTrap(tc);
        };
        return;
    }
    eng.rt.arraySet(&arr_slot, idx, val) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

pub fn array_push(handle: ?*anyopaque, arr_raw: ?*anyopaque, val: TsfgVal) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return eng.rt.arrayPush(&arr_slot, val) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return 0;
    };
}

pub fn array_pop(handle: ?*anyopaque, arr_raw: ?*anyopaque) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const arr = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return eng.rt.arrayPop(arr) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub fn array_resize(handle: ?*anyopaque, arr_raw: ?*anyopaque, new_len: u32) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.arrayResize(&arr_slot, new_len, null) catch |err| {
        const tc = switch (err) {
            error.BorrowConflict => TRAP_BORROW_CONFLICT,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

const EMPTY_PACKED_BYTES: [1]u8 = .{0};

/// Returns a direct zero-copy read-only byte pointer when `arr_raw` is a packed `Array<u8>`
/// or a live `Span<u8>` / `ReadSpan<u8>` viewing a packed `Array<u8>`.
/// Returns `null` for generic tagged `TsfgVal` arrays (callers fall back to `tsfg_rt_array_copy_u8`).
pub fn byte_array_data(arr_raw: ?*anyopaque, out_len: ?*u32) ?[*]const u8 {
    if (out_len) |lp| lp.* = 0;
    const obj = unwrapObj(arr_raw) orelse return null;
    if (obj.getKind() == .array_backing) {
        if (!core_rt.R06Runtime.isPackedByteArray(obj)) return null;
        const len = obj.aux_u32;
        if (len > obj.bytes.len) return null;
        if (out_len) |lp| lp.* = len;
        if (len == 0) return &EMPTY_PACKED_BYTES;
        return obj.bytes.ptr;
    }
    if (obj.getKind() == .span_obj) {
        if (!core_rt.R06Runtime.spanIsLive(obj)) return null;
        const backing = if (obj.edges.len > 0) (obj.edges[0] orelse return null) else return null;
        if (!core_rt.R06Runtime.isPackedByteArray(backing)) return null;
        const sp_start: u32 = @truncate(obj.scalars[0]);
        const sp_len: u32 = @truncate(obj.scalars[0] >> 32);
        const sp_end: u64 = @as(u64, sp_start) + @as(u64, sp_len);
        if (sp_end > backing.aux_u32 or sp_end > backing.bytes.len) return null;
        if (out_len) |lp| lp.* = sp_len;
        if (sp_len == 0) return &EMPTY_PACKED_BYTES;
        return backing.bytes.ptr + sp_start;
    }
    return null;
}

/// Fast native bulk copy of up to `out_cap` low-byte elements from a managed `Array<u8>` or live `Span<u8>`.
/// Uses a single `@memcpy` for packed byte arrays. Returns total element count. Zero GC allocations.
pub fn array_copy_u8(arr_raw: ?*anyopaque, out_buf: ?[*]u8, out_cap: usize) usize {
    const obj = unwrapObj(arr_raw) orelse return 0;
    var backing: *const gc.GcObject = undefined;
    var start: usize = 0;
    var total_len: usize = 0;

    if (obj.getKind() == .array_backing) {
        backing = obj;
        start = 0;
        total_len = obj.aux_u32;
    } else if (obj.getKind() == .span_obj) {
        if (!core_rt.R06Runtime.spanIsLive(obj)) return 0;
        backing = if (obj.edges.len > 0) (obj.edges[0] orelse return 0) else return 0;
        if (backing.getKind() != .array_backing) return 0;
        const sp_start: u32 = @truncate(obj.scalars[0]);
        const sp_len: u32 = @truncate(obj.scalars[0] >> 32);
        if (@as(u64, sp_start) + @as(u64, sp_len) > backing.aux_u32) return 0;
        start = sp_start;
        total_len = sp_len;
    } else {
        return 0;
    }

    const dst = out_buf orelse return total_len;
    const to_copy = @min(total_len, out_cap);
    if (to_copy == 0) return total_len;
    if (core_rt.R06Runtime.isPackedByteArray(backing)) {
        if (start + to_copy > backing.bytes.len) return 0;
        @memcpy(dst[0..to_copy], backing.bytes[start .. start + to_copy]);
        return total_len;
    }
    var i: usize = 0;
    while (i < to_copy) : (i += 1) {
        const slot = start + i;
        dst[i] = @truncate(backing.scalars[2 * slot + 1]);
    }
    return total_len;
}

// ----------------------------------------------------------------------------
// Managed Frame-Scoped Spans under GenGc (with Borrow Tracking)
// ----------------------------------------------------------------------------
pub fn alloc_span(handle: ?*anyopaque, arr_raw: ?*anyopaque, start: u32, len: u32, is_mut: u32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var arr_slot: ?*gc.GcObject = unwrapObj(arr_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    const sp = eng.rt.allocSpan(&arr_slot, start, len, is_mut != 0) catch |err| {
        const tc = switch (err) {
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return null;
    };
    return sp;
}

pub fn span_release(handle: ?*anyopaque, span_raw: ?*anyopaque) void {
    _ = unwrapEngine(handle) orelse return;
    const sp = unwrapObj(span_raw) orelse return;
    core_rt.R06Runtime.spanRelease(sp);
}

pub fn span_len(handle: ?*anyopaque, span_raw: ?*anyopaque) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return core_rt.R06Runtime.spanLen(sp) catch |err| {
        eng.aot.setTrap(if (err == error.SpanExpired) TRAP_SPAN_EXPIRED else TRAP_INVALID_HANDLE);
        return 0;
    };
}

pub fn span_get(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return core_rt.R06Runtime.spanGet(sp, idx) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
        return TsfgVal.undef();
    };
}

pub fn span_set(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.spanSet(sp, idx, val) catch |err| {
        const tc = switch (err) {
            error.SpanExpired => TRAP_SPAN_EXPIRED,
            error.SpanReadOnly => TRAP_SPAN_READONLY,
            error.IndexOutOfBounds => TRAP_BOUNDS,
            error.OutOfMemory => TRAP_OOM,
            else => TRAP_INVALID_HANDLE,
        };
        eng.aot.setTrap(tc);
    };
}

pub fn span_is_mutable(handle: ?*anyopaque, span_raw: ?*anyopaque) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const sp = unwrapObj(span_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    if (sp.getKind() != .span_obj) {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    }
    if (!core_rt.R06Runtime.spanIsLive(sp)) {
        eng.aot.setTrap(TRAP_SPAN_EXPIRED);
        return 0;
    }
    return if (core_rt.R06Runtime.spanIsMutable(sp)) 1 else 0;
}

pub fn span_get_unchecked(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32) TsfgVal {
    _ = handle;
    const sp = unwrapObj(span_raw) orelse return TsfgVal.undef();
    return core_rt.R06Runtime.spanGetUnchecked(sp, idx);
}

pub fn span_set_unchecked(handle: ?*anyopaque, span_raw: ?*anyopaque, idx: u32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    const sp = unwrapObj(span_raw) orelse return;
    eng.rt.spanSetUnchecked(sp, idx, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

// ----------------------------------------------------------------------------
// Managed Canonical WTF-8 Strings under GenGc
// ----------------------------------------------------------------------------
pub fn alloc_string_u16(handle: ?*anyopaque, units: ?[*]const u16, len: u32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const slice: []const u16 = if (len == 0 or units == null) &.{} else units.?[0..len];
    const obj = eng.rt.allocStringU16(slice) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub fn alloc_string_utf8(handle: ?*anyopaque, utf8: ?[*]const u8, byte_len: u32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const slice: []const u8 = if (byte_len == 0 or utf8 == null) &.{} else utf8.?[0..byte_len];
    const obj = eng.rt.allocStringUtf8(slice) catch |err| {
        eng.aot.setTrap(if (err == error.InvalidUtf8) TRAP_INVALID_UTF8 else TRAP_OOM);
        return null;
    };
    return obj;
}

fn copyBytesWithOptionalNul(src: []const u8, out_buf: ?[*]u8, out_cap: usize) usize {
    const total = src.len;
    const dst = out_buf orelse return total;
    if (out_cap == 0) return total;
    const to_copy = @min(total, out_cap);
    if (to_copy > 0) @memcpy(dst[0..to_copy], src[0..to_copy]);
    if (out_cap > total) dst[total] = 0;
    return total;
}

fn appendLossyStrIntoBuf(str_obj: *const gc.GcObject, dst: [*]u8, cap: usize, pos: *usize) void {
    const n = core_rt.stringCopyUtf8Lossy(str_obj, null, 0);
    if (pos.* < cap) {
        const avail = cap - pos.*;
        _ = core_rt.stringCopyUtf8Lossy(str_obj, dst + pos.*, @min(n, avail));
    }
    pos.* += n;
}

/// Zero-allocation exception formatter:
/// - `TAG_STRING`: lossy UTF-8 string bytes
/// - `TAG_REF` Error-like object (`edges[0]` name / `edges[1]` message string): `"Name: Message"` (or whichever is non-empty)
/// - Primitives / other objects: canonical `val_to_string` representation
/// Returns required byte count (excluding NUL); supports `out_buf == null` length query.
pub fn format_exception_utf8(handle: ?*anyopaque, exc: TsfgVal, out_buf: ?[*]u8, out_cap: usize) usize {
    _ = handle;
    if (exc.tag == core_rt.TAG_STRING) {
        if (exc.asGcPtr()) |sobj| {
            if (sobj.getKind() == .string_obj) {
                return core_rt.stringCopyUtf8Lossy(sobj, out_buf, out_cap);
            }
        }
        return copyBytesWithOptionalNul("", out_buf, out_cap);
    }

    if (exc.tag == core_rt.TAG_REF) {
        if (exc.asGcPtr()) |obj| {
            if (obj.getKind() == .class_instance) {
                const edges = obj.getEdgesConst();
                const s0: ?*const gc.GcObject = if (edges.len >= 1) blk: {
                    const e0 = edges[0] orelse break :blk null;
                    break :blk if (e0.getKind() == .string_obj and e0.bytes.len > 0) e0 else null;
                } else null;
                const s1: ?*const gc.GcObject = if (edges.len >= 2) blk: {
                    const e1 = edges[1] orelse break :blk null;
                    break :blk if (e1.getKind() == .string_obj and e1.bytes.len > 0) e1 else null;
                } else null;

                if (s0 != null and s1 != null) {
                    const len0 = core_rt.stringCopyUtf8Lossy(s0.?, null, 0);
                    const len1 = core_rt.stringCopyUtf8Lossy(s1.?, null, 0);
                    const total = len0 + 2 + len1;
                    const dst = out_buf orelse return total;
                    if (out_cap == 0) return total;
                    var pos: usize = 0;
                    appendLossyStrIntoBuf(s0.?, dst, out_cap, &pos);
                    const sep = ": ";
                    for (sep) |ch| {
                        if (pos < out_cap) dst[pos] = ch;
                        pos += 1;
                    }
                    appendLossyStrIntoBuf(s1.?, dst, out_cap, &pos);
                    if (out_cap > total) dst[total] = 0;
                    return total;
                }
                if (s1) |msg_obj| return core_rt.stringCopyUtf8Lossy(msg_obj, out_buf, out_cap);
                if (s0) |name_obj| return core_rt.stringCopyUtf8Lossy(name_obj, out_buf, out_cap);
            }
        }
    }

    var buf: [128]u8 = undefined;
    const text: []const u8 = switch (exc.tag) {
        core_rt.TAG_UNDEFINED => "undefined",
        core_rt.TAG_NULL => "null",
        core_rt.TAG_BOOL => if (exc.payload != 0) "true" else "false",
        core_rt.TAG_I32 => std.fmt.bufPrint(&buf, "{d}", .{exc.asI32()}) catch "0",
        core_rt.TAG_U32 => std.fmt.bufPrint(&buf, "{d}", .{exc.asU32()}) catch "0",
        core_rt.TAG_I64 => std.fmt.bufPrint(&buf, "{d}", .{exc.asI64()}) catch "0",
        core_rt.TAG_U64 => std.fmt.bufPrint(&buf, "{d}", .{exc.payload}) catch "0",
        core_rt.TAG_F32, core_rt.TAG_F64 => numeric_ops.formatF64Ecma(&buf, exc.asF64()),
        core_rt.TAG_CLOSURE => "[Function]",
        core_rt.TAG_MAP => "[object Map]",
        core_rt.TAG_SET => "[object Set]",
        core_rt.TAG_ARRAY, core_rt.TAG_SPAN => "[object Array]",
        core_rt.TAG_REF => "[object Object]",
        else => "",
    };
    return copyBytesWithOptionalNul(text, out_buf, out_cap);
}

pub fn string_len(str_raw: ?*anyopaque) u32 {
    const obj = unwrapObj(str_raw) orelse return 0;
    if (obj.getKind() != .string_obj) return 0;
    return core_rt.stringLenU16(obj);
}

pub fn string_char_code_at(handle: ?*anyopaque, str_raw: ?*anyopaque, idx: u32) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const cu = core_rt.stringCharCodeAt(obj, idx) catch {
        eng.aot.setTrap(TRAP_BOUNDS);
        return 0;
    };
    return cu;
}

pub fn string_concat(handle: ?*anyopaque, a_raw: ?*anyopaque, b_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var a_slot: ?*gc.GcObject = unwrapObj(a_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    var b_slot: ?*gc.GcObject = unwrapObj(b_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringConcat(&a_slot, &b_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn string_slice(handle: ?*anyopaque, s_raw: ?*anyopaque, start: i32, end: i32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(s_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringSlice(&s_slot, start, end) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn string_to_case(handle: ?*anyopaque, s_raw: ?*anyopaque, to_upper: i32) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(s_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringCaseConvert(&s_slot, to_upper != 0) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn console_write(handle: ?*anyopaque, str_raw: ?*anyopaque, level: i32) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    if (unwrapObj(str_raw)) |obj| {
        if (obj.getKind() == .string_obj) {
            eng.rt.writeLog(level, obj.bytes);
            return;
        }
    }
    eng.rt.writeLog(level, "");
}

pub fn string_to_strict_view(handle: ?*anyopaque, str_raw: ?*anyopaque, out_view: ?*TsfgStringView) i32 {
    const eng = unwrapEngine(handle) orelse return TRAP_INVALID_HANDLE;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TRAP_INVALID_HANDLE;
    };
    const sv = core_rt.stringToStrictView(obj) catch {
        eng.aot.setTrap(TRAP_INVALID_UTF8);
        return TRAP_INVALID_UTF8;
    };
    if (out_view) |dst| dst.* = sv;
    return TRAP_NONE;
}

pub fn string_to_lossy_view(handle: ?*anyopaque, str_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.stringToLossyUtf8(&s_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn string_copy_utf8_lossy(str_raw: ?*anyopaque, out_buf: ?[*]u8, out_cap: usize) usize {
    const obj = unwrapObj(str_raw) orelse {
        if (out_buf) |dst| {
            if (out_cap > 0) dst[0] = 0;
        }
        return 0;
    };
    return core_rt.stringCopyUtf8Lossy(obj, out_buf, out_cap);
}

pub fn string_view_byte_len(handle: ?*anyopaque, str_raw: ?*anyopaque) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return core_rt.stringViewByteLen(obj) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
}

pub fn string_view_byte_at(handle: ?*anyopaque, str_raw: ?*anyopaque, idx: i32) u32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const obj = unwrapObj(str_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    if (idx < 0) {
        eng.aot.setTrap(TRAP_BOUNDS);
        return 0;
    }
    const b = core_rt.stringViewByteAt(obj, @intCast(idx)) catch |err| {
        eng.aot.setTrap(if (err == error.IndexOutOfBounds) TRAP_BOUNDS else TRAP_INVALID_HANDLE);
        return 0;
    };
    return b;
}

pub fn map_entries(handle: ?*anyopaque, map_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var m_slot: ?*gc.GcObject = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.mapEntriesArray(&m_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn set_values(handle: ?*anyopaque, set_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var s_slot: ?*gc.GcObject = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return null;
    };
    return eng.rt.setValuesArray(&s_slot) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return null;
    };
}

pub fn round_f16(val: f64) f32 {
    return numeric_ops.roundF16(val);
}

pub fn f16_to_u16_bits(val: f32) u32 {
    return numeric_ops.f16ToU16Bits(val);
}

pub fn u16_bits_to_f16(bits: u32) f32 {
    return numeric_ops.u16BitsToF16(bits);
}

pub fn val_to_string_parts(handle: ?*anyopaque, tag: u16, payload: u64) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    const obj = eng.rt.formatValToStringObj(.{ .tag = tag, .payload = payload }) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return obj;
}

pub fn val_to_string(handle: ?*anyopaque, val: TsfgVal) ?*anyopaque {
    return val_to_string_parts(handle, val.tag, val.payload);
}

// ----------------------------------------------------------------------------
// Managed Lexical Environments, Closures, Maps, Sets, and Globals under GenGc
// ----------------------------------------------------------------------------
pub fn alloc_env(handle: ?*anyopaque, slot_count: u32, parent_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var parent_slot: ?*gc.GcObject = unwrapObj(parent_raw);
    const env = eng.rt.allocEnv(slot_count, &parent_slot) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    return env;
}

pub fn alloc_closure(handle: ?*anyopaque, fn_id: u32, env_raw: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    var env_slot: ?*gc.GcObject = unwrapObj(env_raw);
    const is_already_global = (fn_id & 0x8000_0000) != 0;
    const clean_id: u32 = fn_id & 0x7FFF_FFFF;
    const eff_id: u32 = if (!is_already_global and eng.aot.active_static_cell_base != 0) blk: {
        if (clean_id >= eng.aot.active_static_fn_count) {
            eng.aot.setTrap(TRAP_INVALID_HANDLE);
            return null;
        }
        break :blk eng.aot.active_static_cell_base + clean_id;
    } else clean_id;
    const cl = eng.rt.allocClosure(eff_id, 0, &env_slot) catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
    cl.scalars[0] = @as(u64, eff_id) | 0x8000_0000;
    return cl;
}

pub fn alloc_map(handle: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    return eng.rt.allocMap() catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
}

pub fn map_get(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return core_rt.collection_ops.mapGetGc(&eng.rt.gc, m, key) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
}

pub fn map_set(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var m_slot: ?*gc.GcObject = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.mapSet(&m_slot, key, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn map_get_i32(handle: ?*anyopaque, map_raw: ?*anyopaque, key_i32: i32) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return core_rt.R06Runtime.mapGetI32(m, key_i32) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
}

pub fn map_set_i32(handle: ?*anyopaque, map_raw: ?*anyopaque, key_i32: i32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var m_slot: ?*gc.GcObject = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.mapSetI32(&m_slot, key_i32, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn map_has_i32(handle: ?*anyopaque, map_raw: ?*anyopaque, key_i32: i32) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const found = core_rt.R06Runtime.mapHasI32(m, key_i32) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (found) 1 else 0;
}

pub fn map_get_ref(handle: ?*anyopaque, map_raw: ?*anyopaque, key_tag: u32, key_raw: ?*anyopaque) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    if (eng.aot.trap_code != TRAP_NONE) return TsfgVal.undef();
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
    return core_rt.collection_ops.mapGetRefGc(&eng.rt.gc, m, @truncate(key_tag), unwrapObj(key_raw)) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return TsfgVal.undef();
    };
}

pub fn map_set_ref(handle: ?*anyopaque, map_raw: ?*anyopaque, key_tag: u32, key_raw: ?*anyopaque, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var m_slot: ?*gc.GcObject = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.mapSetRef(&m_slot, @truncate(key_tag), unwrapObj(key_raw), val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn map_has_ref(handle: ?*anyopaque, map_raw: ?*anyopaque, key_tag: u32, key_raw: ?*anyopaque) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const found = core_rt.collection_ops.mapHasRefGc(&eng.rt.gc, m, @truncate(key_tag), unwrapObj(key_raw)) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (found) 1 else 0;
}

pub fn map_has(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const found = core_rt.collection_ops.mapHasGc(&eng.rt.gc, m, key) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (found) 1 else 0;
}

pub fn map_delete(handle: ?*anyopaque, map_raw: ?*anyopaque, key: TsfgVal) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const removed = eng.rt.mapDelete(m, key) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (removed) 1 else 0;
}

pub fn map_size(map_raw: ?*anyopaque) u32 {
    const m = unwrapObj(map_raw) orelse return 0;
    if (m.getKind() != .map_obj) return 0;
    return core_rt.R06Runtime.mapSize(m);
}

pub fn map_clear(handle: ?*anyopaque, map_raw: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    const m = unwrapObj(map_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.mapClear(m) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn alloc_set(handle: ?*anyopaque) ?*anyopaque {
    const eng = unwrapEngine(handle) orelse return null;
    if (eng.aot.trap_code != TRAP_NONE) return null;
    return eng.rt.allocSet() catch {
        eng.aot.setTrap(TRAP_OOM);
        return null;
    };
}

pub fn set_add(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var s_slot: ?*gc.GcObject = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.setAdd(&s_slot, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn set_add_i32(handle: ?*anyopaque, set_raw: ?*anyopaque, val_i32: i32) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var s_slot: ?*gc.GcObject = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.setAddI32(&s_slot, val_i32) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn set_has_i32(handle: ?*anyopaque, set_raw: ?*anyopaque, val_i32: i32) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const found = core_rt.R06Runtime.setHasI32(s, val_i32) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (found) 1 else 0;
}

pub fn set_add_ref(handle: ?*anyopaque, set_raw: ?*anyopaque, val_tag: u32, val_raw: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    var s_slot: ?*gc.GcObject = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.setAddRef(&s_slot, @truncate(val_tag), unwrapObj(val_raw)) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn set_has_ref(handle: ?*anyopaque, set_raw: ?*anyopaque, val_tag: u32, val_raw: ?*anyopaque) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const found = core_rt.collection_ops.setHasRefGc(&eng.rt.gc, s, @truncate(val_tag), unwrapObj(val_raw)) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (found) 1 else 0;
}

pub fn set_has(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const found = core_rt.collection_ops.setHasGc(&eng.rt.gc, s, val) catch {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (found) 1 else 0;
}

pub fn set_delete(handle: ?*anyopaque, set_raw: ?*anyopaque, val: TsfgVal) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (eng.aot.trap_code != TRAP_NONE) return 0;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return 0;
    };
    const removed = eng.rt.setDelete(s, val) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
        return 0;
    };
    return if (removed) 1 else 0;
}

pub fn set_size(set_raw: ?*anyopaque) u32 {
    const s = unwrapObj(set_raw) orelse return 0;
    if (s.getKind() != .set_obj) return 0;
    return core_rt.R06Runtime.setSize(s);
}

pub fn set_clear(handle: ?*anyopaque, set_raw: ?*anyopaque) void {
    const eng = unwrapEngine(handle) orelse return;
    if (eng.aot.trap_code != TRAP_NONE) return;
    const s = unwrapObj(set_raw) orelse {
        eng.aot.setTrap(TRAP_INVALID_HANDLE);
        return;
    };
    eng.rt.setClear(s) catch |err| {
        eng.aot.setTrap(if (err == error.OutOfMemory) TRAP_OOM else TRAP_INVALID_HANDLE);
    };
}

pub fn global_get(handle: ?*anyopaque, slot: u32) TsfgVal {
    const eng = unwrapEngine(handle) orelse return TsfgVal.undef();
    const d = engine.ModuleGlobalTable.decodeSlot(slot);
    if (d.block_idx == 0) {
        if (eng.aot.active_static_global_block_idx != 0) {
            const eff_slot = engine.ModuleGlobalTable.encodeSlot(eng.aot.active_static_global_block_idx, d.local_slot);
            return eng.cross_tier.globals.getEncoded(eff_slot) orelse {
                eng.aot.setTrap(TRAP_TDZ);
                return TsfgVal.undef();
            };
        }
        if (eng.hot.attached_vm) |vm_inst| {
            if (vm_inst.shared_globals) |sg| {
                return sg.get(d.local_slot) orelse {
                    eng.aot.setTrap(TRAP_TDZ);
                    return TsfgVal.undef();
                };
            }
            if (d.local_slot < vm_inst.globals.len) {
                if (d.local_slot >= vm_inst.global_init.len or !vm_inst.global_init[d.local_slot]) {
                    eng.aot.setTrap(TRAP_TDZ);
                    return TsfgVal.undef();
                }
                return vm_inst.globals[d.local_slot].toTsfgVal();
            }
            eng.aot.setTrap(TRAP_TDZ);
            return TsfgVal.undef();
        }
    }
    return eng.cross_tier.globals.getEncoded(slot) orelse {
        eng.aot.setTrap(TRAP_TDZ);
        return TsfgVal.undef();
    };
}

pub fn global_set(handle: ?*anyopaque, slot: u32, val: TsfgVal) void {
    const eng = unwrapEngine(handle) orelse return;
    const d = engine.ModuleGlobalTable.decodeSlot(slot);
    if (d.block_idx == 0) {
        if (eng.aot.active_static_global_block_idx != 0) {
            const eff_slot = engine.ModuleGlobalTable.encodeSlot(eng.aot.active_static_global_block_idx, d.local_slot);
            eng.cross_tier.globals.setEncoded(eff_slot, val) catch {
                eng.aot.setTrap(TRAP_OOM);
            };
            return;
        }
        if (eng.hot.attached_vm) |vm_inst| {
            if (vm_inst.shared_globals) |sg| {
                sg.set(eng.allocator, d.local_slot, val) catch {
                    eng.aot.setTrap(TRAP_OOM);
                };
                return;
            }
            if (d.local_slot < vm_inst.globals.len) {
                vm_inst.globals[d.local_slot] = vm.TypedVal.fromTsfgVal(val);
                vm_inst.global_init[d.local_slot] = true;
            }
            return;
        }
    }
    eng.cross_tier.globals.setEncoded(slot, val) catch {
        eng.aot.setTrap(TRAP_OOM);
    };
}

// ----------------------------------------------------------------------------
// Exact R01 Integer Division, Remainder, and Shift-Count Checks
// ----------------------------------------------------------------------------
pub fn div_i32(handle: ?*anyopaque, a: i32, b: i32) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    return numeric_ops.divI32(a, b) catch {
        eng.aot.setTrap(TRAP_DIVIDE_ZERO);
        return 0;
    };
}

pub fn rem_i32(handle: ?*anyopaque, a: i32, b: i32) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    return numeric_ops.remI32(a, b) catch {
        eng.aot.setTrap(TRAP_REMAINDER_ZERO);
        return 0;
    };
}

pub fn div_i64(handle: ?*anyopaque, a: i64, b: i64) i64 {
    const eng = unwrapEngine(handle) orelse return 0;
    return numeric_ops.divI64(a, b) catch {
        eng.aot.setTrap(TRAP_DIVIDE_ZERO);
        return 0;
    };
}

pub fn rem_i64(handle: ?*anyopaque, a: i64, b: i64) i64 {
    const eng = unwrapEngine(handle) orelse return 0;
    return numeric_ops.remI64(a, b) catch {
        eng.aot.setTrap(TRAP_REMAINDER_ZERO);
        return 0;
    };
}

pub fn shift_check(handle: ?*anyopaque, count: i64, bit_width: u32) i32 {
    const eng = unwrapEngine(handle) orelse return 0;
    if (!numeric_ops.isShiftCountValid(count, bit_width)) {
        eng.aot.setTrap(TRAP_SHIFT_COUNT);
        return 0;
    }
    return 1;
}

