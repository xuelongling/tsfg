// SPDX-License-Identifier: MIT

const std = @import("std");
const gc_mod = @import("../gen-gc.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const values = @import("values.zig");
const numeric_ops = @import("numeric-ops.zig");

const GcObject = gc_mod.GcObject;
const RootFrame = gc_mod.RootFrame;
const RootSlot = gc_mod.RootSlot;
const RuntimeError = values.RuntimeError;
const StringView = values.StringView;
const TsfgVal = values.TsfgVal;
const R06Runtime = core_rt.R06Runtime;
const TAG_UNDEFINED = values.TAG_UNDEFINED;
const TAG_NULL = values.TAG_NULL;
const TAG_BOOL = values.TAG_BOOL;
const TAG_I32 = values.TAG_I32;
const TAG_U32 = values.TAG_U32;
const TAG_I64 = values.TAG_I64;
const TAG_U64 = values.TAG_U64;
const TAG_F32 = values.TAG_F32;
const TAG_F64 = values.TAG_F64;
const TAG_REF = values.TAG_REF;
const TAG_CLOSURE = values.TAG_CLOSURE;
const TAG_ARRAY = values.TAG_ARRAY;
const TAG_SPAN = values.TAG_SPAN;
const TAG_STRING = values.TAG_STRING;
const TAG_MAP = values.TAG_MAP;
const TAG_SET = values.TAG_SET;

// ============================================================================
// 1b. Canonical WTF-8 Managed String Helpers (ADR-0019)
// ============================================================================
fn encodeWtf8Len(units: []const u16) usize {
    var total: usize = 0;
    var i: usize = 0;
    while (i < units.len) {
        const u = units[i];
        if (u < 0x80) {
            total += 1;
            i += 1;
        } else if (u < 0x800) {
            total += 2;
            i += 1;
        } else if (u >= 0xD800 and u <= 0xDBFF and i + 1 < units.len and units[i + 1] >= 0xDC00 and units[i + 1] <= 0xDFFF) {
            total += 4;
            i += 2;
        } else {
            total += 3;
            i += 1;
        }
    }
    return total;
}

fn encodeWtf8Into(units: []const u16, out: []u8) usize {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < units.len) {
        const u = units[i];
        if (u < 0x80) {
            out[pos] = @intCast(u);
            pos += 1;
            i += 1;
        } else if (u < 0x800) {
            out[pos] = @intCast(0xC0 | (u >> 6));
            out[pos + 1] = @intCast(0x80 | (u & 0x3F));
            pos += 2;
            i += 1;
        } else if (u >= 0xD800 and u <= 0xDBFF and i + 1 < units.len and units[i + 1] >= 0xDC00 and units[i + 1] <= 0xDFFF) {
            const hi: u32 = u - 0xD800;
            const lo: u32 = units[i + 1] - 0xDC00;
            const cp: u32 = 0x10000 + (hi << 10) + lo;
            out[pos] = @intCast(0xF0 | (cp >> 18));
            out[pos + 1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
            out[pos + 2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
            out[pos + 3] = @intCast(0x80 | (cp & 0x3F));
            pos += 4;
            i += 2;
        } else {
            // BMP scalar OR lone surrogate -> 3-byte WTF-8 sequence
            out[pos] = @intCast(0xE0 | (u >> 12));
            out[pos + 1] = @intCast(0x80 | ((u >> 6) & 0x3F));
            out[pos + 2] = @intCast(0x80 | (u & 0x3F));
            pos += 3;
            i += 1;
        }
    }
    return pos;
}

const Wtf8Step = struct {
    cp: u21,
    byte_len: usize,
    u16_units: u32,
};

fn decodeWtf8Step(bytes: []const u8, pos: usize) Wtf8Step {
    const b0 = bytes[pos];
    if (b0 < 0x80) {
        return .{ .cp = b0, .byte_len = 1, .u16_units = 1 };
    } else if ((b0 & 0xE0) == 0xC0) {
        const b1 = bytes[pos + 1];
        const cp: u21 = (@as(u21, b0 & 0x1F) << 6) | @as(u21, b1 & 0x3F);
        return .{ .cp = cp, .byte_len = 2, .u16_units = 1 };
    } else if ((b0 & 0xF0) == 0xE0) {
        const b1 = bytes[pos + 1];
        const b2 = bytes[pos + 2];
        const cp: u21 = (@as(u21, b0 & 0x0F) << 12) | (@as(u21, b1 & 0x3F) << 6) | @as(u21, b2 & 0x3F);
        return .{ .cp = cp, .byte_len = 3, .u16_units = 1 };
    } else {
        const b1 = bytes[pos + 1];
        const b2 = bytes[pos + 2];
        const b3 = bytes[pos + 3];
        const cp: u21 = (@as(u21, b0 & 0x07) << 18) | (@as(u21, b1 & 0x3F) << 12) | (@as(u21, b2 & 0x3F) << 6) | @as(u21, b3 & 0x3F);
        return .{ .cp = cp, .byte_len = 4, .u16_units = 2 };
    }
}

fn trailingLoneHighSurrogate(bytes: []const u8) ?u16 {
    if (bytes.len < 3) return null;
    const b0 = bytes[bytes.len - 3];
    const b1 = bytes[bytes.len - 2];
    const b2 = bytes[bytes.len - 1];
    if (b0 == 0xED and b1 >= 0xA0 and b1 <= 0xAF and b2 >= 0x80 and b2 <= 0xBF) {
        return (@as(u16, b0 & 0x0F) << 12) | (@as(u16, b1 & 0x3F) << 6) | @as(u16, b2 & 0x3F);
    }
    return null;
}

fn leadingLoneLowSurrogate(bytes: []const u8) ?u16 {
    if (bytes.len < 3) return null;
    const b0 = bytes[0];
    const b1 = bytes[1];
    const b2 = bytes[2];
    if (b0 == 0xED and b1 >= 0xB0 and b1 <= 0xBF and b2 >= 0x80 and b2 <= 0xBF) {
        return (@as(u16, b0 & 0x0F) << 12) | (@as(u16, b1 & 0x3F) << 6) | @as(u16, b2 & 0x3F);
    }
    return null;
}

pub inline fn stringHash(s: *const GcObject) u64 {
    if (s.aux_u64 != 0) return s.aux_u64;
    const h = values.hashBytes64(s.bytes);
    @constCast(s).aux_u64 = h;
    return h;
}

pub fn stringEquals(a: *const GcObject, b: *const GcObject) bool {
    if (a == b or a.id == b.id) return true;
    if (a.aux_u32 != b.aux_u32) return false;
    if (a.aux_u64 != 0 and b.aux_u64 != 0 and a.aux_u64 != b.aux_u64) return false;
    const ab = a.bytes;
    const bb = b.bytes;
    if (ab.len != bb.len) return false;
    const len = ab.len;
    var i: usize = 0;
    // SSE2 16-byte chunk compare (x86-64-v2 safe: zero AVX/VEX/FMA).
    if (len >= 16) {
        const Vec16 = @Vector(16, u8);
        while (i + 16 <= len) : (i += 16) {
            const va: Vec16 = ab[i..][0..16].*;
            const vb: Vec16 = bb[i..][0..16].*;
            const ne_mask: u16 = @bitCast(va != vb);
            if (ne_mask != 0) return false;
        }
    }
    if (i + 8 <= len) {
        if (std.mem.readInt(u64, ab[i..][0..8], .little) != std.mem.readInt(u64, bb[i..][0..8], .little)) return false;
        i += 8;
    }
    if (i + 4 <= len) {
        if (std.mem.readInt(u32, ab[i..][0..4], .little) != std.mem.readInt(u32, bb[i..][0..4], .little)) return false;
        i += 4;
    }
    while (i < len) : (i += 1) {
        if (ab[i] != bb[i]) return false;
    }
    return true;
}

pub fn stringLenU16(str_obj: *const GcObject) u32 {
    return str_obj.aux_u32;
}

pub fn stringCharCodeAt(str_obj: *const GcObject, idx: u32) RuntimeError!u16 {
    if (str_obj.kind != .string_obj) return error.InvalidObject;
    if (idx >= str_obj.aux_u32) return error.IndexOutOfBounds;
    // O(1) ASCII fast path
    if (str_obj.bytes.len == str_obj.aux_u32) {
        return str_obj.bytes[idx];
    }
    var pos: usize = 0;
    var u16_pos: u32 = 0;
    while (pos < str_obj.bytes.len) {
        const step = decodeWtf8Step(str_obj.bytes, pos);
        if (idx < u16_pos + step.u16_units) {
            if (step.u16_units == 1) {
                return @intCast(step.cp);
            }
            const adj = step.cp - 0x10000;
            if (idx == u16_pos) {
                return @intCast(0xD800 + (adj >> 10));
            }
            return @intCast(0xDC00 + (adj & 0x3FF));
        }
        pos += step.byte_len;
        u16_pos += step.u16_units;
    }
    return error.IndexOutOfBounds;
}

/// Strict UTF-8 `StringView` over a canonical WTF-8 `string_obj`.
/// Rejects ANY lone UTF-16 surrogate with `error.InvalidUtf8` (ADR-0019).
pub fn stringToStrictView(str_obj: *const GcObject) RuntimeError!StringView {
    if (str_obj.kind != .string_obj) return error.InvalidObject;
    if (str_obj.bytes.len == str_obj.aux_u32 or str_obj.aux_u32_2 == 1) {
        return .{ .ptr = str_obj.bytes.ptr, .len = str_obj.bytes.len };
    }
    if (str_obj.aux_u32_2 == 2) return error.InvalidUtf8;
    const sv = StringView.fromStrictUtf8(str_obj.bytes) catch |err| {
        @constCast(str_obj).aux_u32_2 = 2;
        return err;
    };
    @constCast(str_obj).aux_u32_2 = 1;
    return sv;
}

pub fn stringViewByteLen(str_obj: *const GcObject) RuntimeError!u32 {
    if (str_obj.kind != .string_obj) return error.InvalidObject;
    return @intCast(str_obj.bytes.len);
}

pub fn stringViewByteAt(str_obj: *const GcObject, idx: u32) RuntimeError!u8 {
    if (str_obj.kind != .string_obj) return error.InvalidObject;
    if (idx >= str_obj.bytes.len) return error.IndexOutOfBounds;
    return str_obj.bytes[idx];
}

/// Vectorized 32B/16B JSON whitespace skipper over a `string_obj`.
pub fn stringSkipJsonWhitespace(str_obj: *const GcObject, start: u32) RuntimeError!u32 {
    if (str_obj.kind != .string_obj) return error.InvalidObject;
    const sv = StringView{ .ptr = str_obj.bytes.ptr, .len = str_obj.bytes.len };
    return @intCast(sv.skipJsonWhitespaceSimd(@min(@as(usize, start), str_obj.bytes.len)));
}

/// Vectorized 32B/16B + 8B SWAR JSON plain-string segment scanner over a `string_obj`.
pub fn stringScanJsonPlainEnd(str_obj: *const GcObject, start: u32) RuntimeError!u32 {
    if (str_obj.kind != .string_obj) return error.InvalidObject;
    const sv = StringView{ .ptr = str_obj.bytes.ptr, .len = str_obj.bytes.len };
    return @intCast(sv.scanJsonPlainEndSimd(@min(@as(usize, start), str_obj.bytes.len)));
}

/// Zero-copy `StringView` slice over a `string_obj` by UTF-16 code-unit bounds (no GC allocation).
/// Caller must ensure `str_obj` stays pinned / no GC occurs while the returned slice is dereferenced.
pub fn stringSliceView(str_obj: *const GcObject, start_i32: i32, end_i32: i32) RuntimeError!StringView {
    if (str_obj.kind != .string_obj) return error.InvalidObject;
    const len_i: i32 = @intCast(str_obj.aux_u32);
    var st = start_i32;
    var en = end_i32;
    if (st < 0) st = @max(len_i + st, 0);
    if (st > len_i) st = len_i;
    if (en < 0) en = @max(len_i + en, 0);
    if (en > len_i) en = len_i;
    if (en < st) en = st;
    const st_u: u32 = @intCast(st);
    const en_u: u32 = @intCast(en);
    if (st_u == en_u) return .{ .ptr = str_obj.bytes.ptr, .len = 0 };
    if (str_obj.bytes.len == str_obj.aux_u32) {
        return .{ .ptr = str_obj.bytes.ptr + st_u, .len = en_u - st_u };
    }
    var pos: usize = 0;
    var u16_pos: u32 = 0;
    var start_byte: usize = 0;
    var end_byte: usize = str_obj.bytes.len;
    var found_start = false;
    while (pos < str_obj.bytes.len) {
        if (!found_start and u16_pos == st_u) {
            start_byte = pos;
            found_start = true;
        }
        if (u16_pos == en_u) {
            end_byte = pos;
            break;
        }
        const step = decodeWtf8Step(str_obj.bytes, pos);
        if (step.u16_units == 2 and ((st_u == u16_pos + 1) or (en_u == u16_pos + 1))) {
            return error.InvalidUtf8;
        }
        pos += step.byte_len;
        u16_pos += step.u16_units;
    }
    if (!found_start) return error.IndexOutOfBounds;
    return .{ .ptr = str_obj.bytes.ptr + start_byte, .len = end_byte - start_byte };
}

pub fn stringDecodeU16Alloc(allocator: std.mem.Allocator, str_obj: *const GcObject) RuntimeError![]u16 {
    if (str_obj.kind != .string_obj) return error.InvalidObject;
    const out = allocator.alloc(u16, str_obj.aux_u32) catch return error.OutOfMemory;
    var out_i: usize = 0;
    var pos: usize = 0;
    while (pos < str_obj.bytes.len) {
        const step = decodeWtf8Step(str_obj.bytes, pos);
        if (step.u16_units == 1) {
            out[out_i] = @intCast(step.cp);
            out_i += 1;
        } else {
            const adj = step.cp - 0x10000;
            out[out_i] = @intCast(0xD800 + (adj >> 10));
            out[out_i + 1] = @intCast(0xDC00 + (adj & 0x3FF));
            out_i += 2;
        }
        pos += step.byte_len;
    }
    return out;
}

/// Lossy UTF-8 conversion replacing lone surrogates with U+FFFD (used for CLI JSON display).
pub fn stringToLossyUtf8Alloc(allocator: std.mem.Allocator, str_obj: *const GcObject) RuntimeError![]u8 {
    if (str_obj.kind != .string_obj) return error.InvalidObject;
    if (std.unicode.utf8ValidateSlice(str_obj.bytes)) {
        return allocator.dupe(u8, str_obj.bytes) catch return error.OutOfMemory;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pos: usize = 0;
    while (pos < str_obj.bytes.len) {
        const step = decodeWtf8Step(str_obj.bytes, pos);
        if (step.cp >= 0xD800 and step.cp <= 0xDFFF) {
            out.appendSlice(allocator, &.{ 0xEF, 0xBF, 0xBD }) catch return error.OutOfMemory;
        } else {
            out.appendSlice(allocator, str_obj.bytes[pos .. pos + step.byte_len]) catch return error.OutOfMemory;
        }
        pos += step.byte_len;
    }
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}


const IMMUTABLE_ASCII_BYTES: [128]u8 = blk: {
    var arr: [128]u8 = undefined;
    for (0..128) |i| arr[i] = @intCast(i);
    break :blk arr;
};

const IMMUTABLE_EMPTY_STR: GcObject = .{
    .id = 0x7FFF_FFFF_FFFF_0100,
    .type_id = 0,
    .kind = .string_obj,
    .generation = .old,
    .age = 255,
    .color = .black,
    .in_remembered_set = false,
    .alloc_mode = .nursery,
    .detached_mask = 0,
    .in_heap_backed_list = false,
    .scalars = &.{},
    .edges = &.{},
    .bytes = &.{},
    .aux_u32 = 0,
    .aux_u32_2 = 1,
    .aux_u64 = blk: {
        const h = std.hash.Wyhash.hash(0x9e3779b97f4a7c15, "");
        if (h == 0) @compileError("empty string Wyhash must be non-zero");
        break :blk h;
    },
    .approx_bytes = 0,
    .block_bytes = 0,
    .forward_ptr = null,
};

const IMMUTABLE_ASCII_CHARS: [128]GcObject = blk: {
    @setEvalBranchQuota(10000);
    var arr: [128]GcObject = undefined;
    for (0..128) |i| {
        const slice: []const u8 = IMMUTABLE_ASCII_BYTES[i .. i + 1];
        const h = std.hash.Wyhash.hash(0x9e3779b97f4a7c15, slice);
        if (h == 0) @compileError("ascii char Wyhash must be non-zero");
        arr[i] = .{
            .id = 0x7FFF_FFFF_FFFF_0000 + @as(u64, i),
            .type_id = 0,
            .kind = .string_obj,
            .generation = .old,
            .age = 255,
            .color = .black,
            .in_remembered_set = false,
            .alloc_mode = .nursery,
            .detached_mask = 0,
            .in_heap_backed_list = false,
            .scalars = &.{},
            .edges = &.{},
            .bytes = @constCast(slice),
            .aux_u32 = 1,
            .aux_u32_2 = 1,
            .aux_u64 = h,
            .approx_bytes = 0,
            .block_bytes = 0,
            .forward_ptr = null,
        };
    }
    break :blk arr;
};

pub fn allocStringU16(rt: *R06Runtime, units: []const u16) RuntimeError!*GcObject {
    if (units.len == 0) return @constCast(&IMMUTABLE_EMPTY_STR);
    if (units.len == 1 and units[0] < 128) return @constCast(&IMMUTABLE_ASCII_CHARS[units[0]]);
    const wtf8_len = encodeWtf8Len(units);
    const obj = try rt.gc.allocFull(0, .string_obj, 0, 0, wtf8_len);
    _ = encodeWtf8Into(units, obj.bytes);
    obj.aux_u32 = @intCast(units.len);
    if (wtf8_len == units.len) obj.aux_u32_2 = 1;
    obj.aux_u64 = 0; // lazy hash computed on first `stringHash`
    return obj;
}

pub fn allocStringUtf8(rt: *R06Runtime, utf8: []const u8) RuntimeError!*GcObject {
    if (utf8.len == 0) return @constCast(&IMMUTABLE_EMPTY_STR);
    if (utf8.len == 1 and utf8[0] < 128) return @constCast(&IMMUTABLE_ASCII_CHARS[utf8[0]]);
    // Single-pass SSE2 ASCII check avoids double-scanning UTF-8 validation + WTF-8 code unit counting.
    const ascii_end = StringView.consumeAsciiPrefixSimd(utf8);
    var u16_len: u32 = @intCast(ascii_end);
    if (ascii_end == utf8.len) {
        if (rt.gc.allocNurseryBytesFast(.string_obj, utf8)) |out_obj| {
            out_obj.aux_u32 = u16_len;
            out_obj.aux_u32_2 = 1;
            out_obj.aux_u64 = 0; // lazy hash computed on first `stringHash`
            return out_obj;
        }
    } else {
        if (!std.unicode.utf8ValidateSlice(utf8[ascii_end..])) return error.InvalidUtf8;
        var pos: usize = ascii_end;
        while (pos < utf8.len) {
            const step = decodeWtf8Step(utf8, pos);
            u16_len += step.u16_units;
            pos += step.byte_len;
        }
    }
    const obj = try rt.gc.allocFull(0, .string_obj, 0, 0, utf8.len);
    @memcpy(obj.bytes, utf8);
    obj.aux_u32 = u16_len;
    obj.aux_u32_2 = 1;
    obj.aux_u64 = 0; // lazy hash computed on first `stringHash`
    return obj;
}

/// Canonical value-to-string conversion shared identically by BOTH R05 VM & MLIR AOT.
pub fn formatValToStringObj(rt: *R06Runtime, val: TsfgVal) RuntimeError!*GcObject {
    if (val.tag == TAG_STRING) {
        if (val.asGcPtr()) |obj| {
            if (obj.kind == .string_obj) return obj;
        }
        return rt.allocStringUtf8("");
    }
    var buf: [128]u8 = undefined;
    const text: []const u8 = switch (val.tag) {
        TAG_UNDEFINED => "undefined",
        TAG_NULL => "null",
        TAG_BOOL => if (val.payload != 0) "true" else "false",
        TAG_I32 => std.fmt.bufPrint(&buf, "{d}", .{val.asI32()}) catch "0",
        TAG_U32 => std.fmt.bufPrint(&buf, "{d}", .{val.asU32()}) catch "0",
        TAG_I64 => std.fmt.bufPrint(&buf, "{d}", .{val.asI64()}) catch "0",
        TAG_U64 => std.fmt.bufPrint(&buf, "{d}", .{val.payload}) catch "0",
        TAG_F32, TAG_F64 => numeric_ops.formatF64Ecma(&buf, val.asF64()),
        TAG_CLOSURE => "[Function]",
        TAG_MAP => "[object Map]",
        TAG_SET => "[object Set]",
        TAG_ARRAY, TAG_SPAN => "[object Array]",
        TAG_REF => "[object Object]",
        else => "",
    };
    return rt.allocStringUtf8(text);
}

/// Concatenates two canonical WTF-8 `string_obj`s under GenGc (merges boundary high+low
/// lone surrogates into a canonical 4-byte supplementary scalar per WTF-8 spec).
/// Moving-GC safe: pins `a_slot` and `b_slot` across allocation.
pub fn stringConcat(rt: *R06Runtime, a_slot: *?*GcObject, b_slot: *?*GcObject) RuntimeError!*GcObject {
    const a0 = a_slot.* orelse return error.InvalidObject;
    const b0 = b_slot.* orelse return error.InvalidObject;
    if (a0.kind != .string_obj or b0.kind != .string_obj) return error.InvalidObject;

    // Immutable empty-operand fast path: zero allocation.
    if (a0.bytes.len == 0) return b0;
    if (b0.bytes.len == 0) return a0;

    // Zero-RootFrame nursery fast path for pure-ASCII concat.
    if (a0.bytes.len == a0.aux_u32 and b0.bytes.len == b0.aux_u32) {
        const out_len = a0.bytes.len + b0.bytes.len;
        if (rt.gc.allocNurseryFullFast(0, .string_obj, 0, 0, out_len)) |out_obj| {
            @memcpy(out_obj.bytes[0..a0.bytes.len], a0.bytes);
            @memcpy(out_obj.bytes[a0.bytes.len..], b0.bytes);
            out_obj.aux_u32 = a0.aux_u32 + b0.aux_u32;
            out_obj.aux_u32_2 = 1;
            out_obj.aux_u64 = 0; // lazy hash
            return out_obj;
        }
    }

    var pin = [_]RootSlot{
        .{ .kind = .live_ref, .ptr = a0 },
        .{ .kind = .live_ref, .ptr = b0 },
    };
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    const hi_opt = trailingLoneHighSurrogate(a0.bytes);
    const lo_opt = leadingLoneLowSurrogate(b0.bytes);
    const merge_boundary = (hi_opt != null and lo_opt != null);
    const out_byte_len = if (merge_boundary) a0.bytes.len + b0.bytes.len - 2 else a0.bytes.len + b0.bytes.len;
    const out_u16_len = a0.aux_u32 + b0.aux_u32;

    const out_obj = try rt.gc.allocFull(0, .string_obj, 0, 0, out_byte_len);
    const a = pin[0].ptr.?;
    const b = pin[1].ptr.?;
    a_slot.* = a;
    b_slot.* = b;

    if (merge_boundary) {
        const prefix_len = a.bytes.len - 3;
        if (prefix_len > 0) @memcpy(out_obj.bytes[0..prefix_len], a.bytes[0..prefix_len]);
        const cp: u32 = 0x10000 + (@as(u32, hi_opt.? - 0xD800) << 10) + @as(u32, lo_opt.? - 0xDC00);
        out_obj.bytes[prefix_len + 0] = @intCast(0xF0 | (cp >> 18));
        out_obj.bytes[prefix_len + 1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        out_obj.bytes[prefix_len + 2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out_obj.bytes[prefix_len + 3] = @intCast(0x80 | (cp & 0x3F));
        const suffix = b.bytes[3..];
        if (suffix.len > 0) @memcpy(out_obj.bytes[prefix_len + 4 ..], suffix);
    } else {
        if (a.bytes.len > 0) @memcpy(out_obj.bytes[0..a.bytes.len], a.bytes);
        if (b.bytes.len > 0) @memcpy(out_obj.bytes[a.bytes.len..], b.bytes);
    }
    out_obj.aux_u32 = out_u16_len;
    if (out_byte_len == out_u16_len or (!merge_boundary and a.aux_u32_2 == 1 and b.aux_u32_2 == 1)) {
        out_obj.aux_u32_2 = 1;
    }
    out_obj.aux_u64 = 0; // lazy hash
    return out_obj;
}

/// Slices a canonical WTF-8 `string_obj` by UTF-16 code-unit indices (handling negative
/// indices, clamping, and splitting supplementary surrogate pairs into lone surrogates).
pub fn stringSlice(rt: *R06Runtime, s_slot: *?*GcObject, start_i32: i32, end_i32: i32) RuntimeError!*GcObject {
    const s0 = s_slot.* orelse return error.InvalidObject;
    if (s0.kind != .string_obj) return error.InvalidObject;

    const len_i: i32 = @intCast(s0.aux_u32);
    var st = start_i32;
    var en = end_i32;
    if (st < 0) st = @max(len_i + st, 0);
    if (st > len_i) st = len_i;
    if (en < 0) en = @max(len_i + en, 0);
    if (en > len_i) en = len_i;
    if (en < st) en = st;

    const st_u: u32 = @intCast(st);
    const en_u: u32 = @intCast(en);
    const slice_u16_len: u32 = en_u - st_u;

    // Full-range slice of an immutable string returns `s0` with zero allocation.
    if (st_u == 0 and en_u == s0.aux_u32) return s0;

    // Zero-copy slice view backed by a pinned non-moving old-gen ASCII parent (<=4x retention, depth 1).
    if (s0.generation == .old and s0.edges.len == 0 and s0.bytes.len == s0.aux_u32 and
        slice_u16_len >= 64 and s0.bytes.len <= @as(usize, slice_u16_len) * 4)
    {
        var pin_old = [_]RootSlot{.{ .kind = .live_ref, .ptr = s0 }};
        var frame_old = RootFrame{ .slots = &pin_old };
        rt.gc.pushRootFrame(&frame_old);
        defer rt.gc.popRootFrame(&frame_old);

        const view_obj = try rt.gc.allocFull(0, .string_obj, 0, 1, 0);
        const parent = pin_old[0].ptr.?;
        s_slot.* = parent;
        view_obj.bytes = parent.bytes[st_u..en_u];
        view_obj.aux_u32 = slice_u16_len;
        view_obj.aux_u32_2 = 1;
        view_obj.aux_u64 = 0;
        if (!rt.gc.writeEdgeFast(view_obj, 0, parent)) return error.OutOfMemory;
        return view_obj;
    }

    // Zero-RootFrame single-pass Nursery fast-path for empty or pure-ASCII slices (`s0` cannot relocate!).
    if (slice_u16_len == 0) {
        return @constCast(&IMMUTABLE_EMPTY_STR);
    } else if (s0.bytes.len == s0.aux_u32) {
        if (slice_u16_len == 1) {
            return @constCast(&IMMUTABLE_ASCII_CHARS[s0.bytes[st_u]]);
        }
        const src_slice = s0.bytes[st_u..en_u];
        if (rt.gc.allocNurseryBytesFast(.string_obj, src_slice)) |out_obj| {
            out_obj.aux_u32 = slice_u16_len;
            out_obj.aux_u32_2 = 1;
            out_obj.aux_u64 = 0;
            return out_obj;
        }
    }

    var pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = s0 }};
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    // Fast ASCII path
    if (s0.bytes.len == s0.aux_u32) {
        const out_obj = try rt.gc.allocFull(0, .string_obj, 0, 0, slice_u16_len);
        const s = pin[0].ptr.?;
        s_slot.* = s;
        @memcpy(out_obj.bytes, s.bytes[st_u..en_u]);
        out_obj.aux_u32 = slice_u16_len;
        out_obj.aux_u32_2 = 1;
        out_obj.aux_u64 = 0;
        return out_obj;
    }

    // General WTF-8 path: decode slice code units and re-encode canonically
    var tmp_u16 = rt.allocator.alloc(u16, slice_u16_len) catch return error.OutOfMemory;
    defer rt.allocator.free(tmp_u16);
    var out_idx: usize = 0;
    var pos: usize = 0;
    var u16_pos: u32 = 0;
    while (pos < s0.bytes.len and u16_pos < en_u) {
        const step = decodeWtf8Step(s0.bytes, pos);
        if (step.u16_units == 1) {
            if (u16_pos >= st_u) {
                tmp_u16[out_idx] = @intCast(step.cp);
                out_idx += 1;
            }
        } else {
            const adj = step.cp - 0x10000;
            const hi: u16 = @intCast(0xD800 + (adj >> 10));
            const lo: u16 = @intCast(0xDC00 + (adj & 0x3FF));
            if (u16_pos >= st_u and u16_pos < en_u) {
                tmp_u16[out_idx] = hi;
                out_idx += 1;
            }
            if (u16_pos + 1 >= st_u and u16_pos + 1 < en_u) {
                tmp_u16[out_idx] = lo;
                out_idx += 1;
            }
        }
        pos += step.byte_len;
        u16_pos += step.u16_units;
    }
    const res = try rt.allocStringU16(tmp_u16[0..out_idx]);
    s_slot.* = pin[0].ptr;
    return res;
}

inline fn convertAsciiCase(dst: []u8, src: []const u8, to_upper: bool) void {
    var i: usize = 0;
    if (src.len >= 16) {
        const Vec16 = @Vector(16, u8);
        const lo: Vec16 = @splat(if (to_upper) 'a' else 'A');
        const hi: Vec16 = @splat(if (to_upper) 'z' else 'Z');
        const delta: Vec16 = @splat(32);
        const zero: Vec16 = @splat(0);
        while (i + 16 <= src.len) : (i += 16) {
            const v: Vec16 = src[i..][0..16].*;
            const in_range = (v >= lo) & (v <= hi);
            const adj = @select(u8, in_range, delta, zero);
            dst[i..][0..16].* = if (to_upper) v -% adj else v +% adj;
        }
    }
    while (i < src.len) : (i += 1) {
        const b = src[i];
        dst[i] = if (to_upper)
            (if (b >= 'a' and b <= 'z') b - 32 else b)
        else
            (if (b >= 'A' and b <= 'Z') b + 32 else b);
    }
}

/// Converts a canonical WTF-8 `string_obj` to uppercase or lowercase (ASCII + Latin-1 simple mapping),
/// preserving all non-cased code points and lone surrogates losslessly.
pub fn stringCaseConvert(rt: *R06Runtime, s_slot: *?*GcObject, to_upper: bool) RuntimeError!*GcObject {
    const s0 = s_slot.* orelse return error.InvalidObject;
    if (s0.kind != .string_obj) return error.InvalidObject;

    // Fast ASCII path (zero-RootFrame nursery allocation + lazy hash).
    if (s0.bytes.len == s0.aux_u32) {
        if (rt.gc.allocNurseryFullFast(0, .string_obj, 0, 0, s0.bytes.len)) |out_obj| {
            convertAsciiCase(out_obj.bytes, s0.bytes, to_upper);
            out_obj.aux_u32 = s0.aux_u32;
            out_obj.aux_u32_2 = 1;
            out_obj.aux_u64 = 0;
            return out_obj;
        }
    }

    var pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = s0 }};
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    // Fast ASCII path
    if (s0.bytes.len == s0.aux_u32) {
        const out_obj = try rt.gc.allocFull(0, .string_obj, 0, 0, s0.bytes.len);
        const s = pin[0].ptr.?;
        s_slot.* = s;
        convertAsciiCase(out_obj.bytes, s.bytes, to_upper);
        out_obj.aux_u32 = s.aux_u32;
        out_obj.aux_u32_2 = 1;
        out_obj.aux_u64 = 0;
        return out_obj;
    }

    // General WTF-8 path: map UTF-16 code units while preserving surrogate pairs
    const u16_len: usize = s0.aux_u32;
    var tmp_u16 = rt.allocator.alloc(u16, u16_len) catch return error.OutOfMemory;
    defer rt.allocator.free(tmp_u16);
    var out_idx: usize = 0;
    var pos: usize = 0;
    while (pos < s0.bytes.len) {
        const step = decodeWtf8Step(s0.bytes, pos);
        if (step.u16_units == 1) {
            var cu: u16 = @intCast(step.cp);
            if (to_upper) {
                if (cu >= 'a' and cu <= 'z') {
                    cu -= 32;
                } else if ((cu >= 0x00E0 and cu <= 0x00F6) or (cu >= 0x00F8 and cu <= 0x00FE)) {
                    cu -= 32;
                }
            } else {
                if (cu >= 'A' and cu <= 'Z') {
                    cu += 32;
                } else if ((cu >= 0x00C0 and cu <= 0x00D6) or (cu >= 0x00D8 and cu <= 0x00DE)) {
                    cu += 32;
                }
            }
            tmp_u16[out_idx] = cu;
            out_idx += 1;
        } else {
            const adj = step.cp - 0x10000;
            tmp_u16[out_idx] = @intCast(0xD800 + (adj >> 10));
            tmp_u16[out_idx + 1] = @intCast(0xDC00 + (adj & 0x3FF));
            out_idx += 2;
        }
        pos += step.byte_len;
    }
    const res = try rt.allocStringU16(tmp_u16[0..out_idx]);
    s_slot.* = pin[0].ptr;
    return res;
}

/// Lossy UTF-8 conversion: returns `s0` unchanged when already valid UTF-8, otherwise
/// replaces every 3-byte WTF-8 lone surrogate with U+FFFD (`EF BF BD`).
pub fn stringToLossyUtf8(rt: *R06Runtime, s_slot: *?*GcObject) RuntimeError!*GcObject {
    const s0 = s_slot.* orelse return error.InvalidObject;
    if (s0.kind != .string_obj) return error.InvalidObject;
    if (s0.bytes.len == s0.aux_u32 or s0.aux_u32_2 == 1) return s0;
    if (s0.aux_u32_2 == 0 and std.unicode.utf8ValidateSlice(s0.bytes)) {
        s0.aux_u32_2 = 1;
        return s0;
    }

    var pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = s0 }};
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    const out_obj = try rt.gc.allocFull(0, .string_obj, 0, 0, s0.bytes.len);
    const s = pin[0].ptr.?;
    s_slot.* = s;
    var pos: usize = 0;
    while (pos < s.bytes.len) {
        const step = decodeWtf8Step(s.bytes, pos);
        if (step.cp >= 0xD800 and step.cp <= 0xDFFF) {
            out_obj.bytes[pos + 0] = 0xEF;
            out_obj.bytes[pos + 1] = 0xBF;
            out_obj.bytes[pos + 2] = 0xBD;
        } else {
            @memcpy(out_obj.bytes[pos .. pos + step.byte_len], s.bytes[pos .. pos + step.byte_len]);
        }
        pos += step.byte_len;
    }
    out_obj.aux_u32 = s.aux_u32;
    out_obj.aux_u32_2 = 1;
    out_obj.aux_u64 = values.hashBytes64(out_obj.bytes);
    return out_obj;
}

/// Zero-allocation, non-trapping lossy UTF-8 copy from a canonical WTF-8 `string_obj`.
/// Replaces any 3-byte WTF-8 lone surrogate with U+FFFD (`EF BF BD`), returns total UTF-8
/// byte length (always equal to `str_obj.bytes.len`), copies up to `out_cap` bytes if
/// `out_buf != null`, and NUL-terminates when `out_cap > total`.
pub fn stringCopyUtf8Lossy(str_obj: *const GcObject, out_buf: ?[*]u8, out_cap: usize) usize {
    if (str_obj.kind != .string_obj) {
        if (out_buf) |dst| {
            if (out_cap > 0) dst[0] = 0;
        }
        return 0;
    }
    const total = str_obj.bytes.len;
    const dst = out_buf orelse return total;
    if (out_cap == 0) return total;

    if (std.unicode.utf8ValidateSlice(str_obj.bytes)) {
        const to_copy = @min(total, out_cap);
        if (to_copy > 0) @memcpy(dst[0..to_copy], str_obj.bytes[0..to_copy]);
        if (out_cap > total) dst[total] = 0;
        return total;
    }

    var pos: usize = 0;
    while (pos < total and pos < out_cap) {
        const step = decodeWtf8Step(str_obj.bytes, pos);
        const rem = out_cap - pos;
        if (step.cp >= 0xD800 and step.cp <= 0xDFFF) {
            const repl = [3]u8{ 0xEF, 0xBF, 0xBD };
            const n = @min(repl.len, rem);
            @memcpy(dst[pos .. pos + n], repl[0..n]);
        } else {
            const n = @min(step.byte_len, rem);
            @memcpy(dst[pos .. pos + n], str_obj.bytes[pos .. pos + n]);
        }
        pos += step.byte_len;
    }
    if (out_cap > total) dst[total] = 0;
    return total;
}

test "string-ops SSE2 stringEquals tail lengths 0..33 and non-ASCII UTF-8" {
    const rt = try R06Runtime.create(std.testing.allocator, 4 * 1024 * 1024, 4096);
    defer rt.destroy();

    const base_ascii = "abcdefghijklmnopqrstuvwxyz0123456789";
    var mut_buf: [64]u8 = undefined;
    for (0..34) |len| {
        const a = try allocStringUtf8(rt, base_ascii[0..len]);
        const b = try allocStringUtf8(rt, base_ascii[0..len]);
        try std.testing.expectEqual(@as(u32, 1), a.aux_u32_2);
        if (len >= 2) try std.testing.expectEqual(@as(u64, 0), a.aux_u64); // lazy hash
        try std.testing.expect(stringEquals(a, b));
        if (len > 0) {
            @memcpy(mut_buf[0..len], base_ascii[0..len]);
            for (0..len) |pos| {
                const orig = mut_buf[pos];
                mut_buf[pos] = orig ^ 0x01;
                const c = try allocStringUtf8(rt, mut_buf[0..len]);
                try std.testing.expect(!stringEquals(a, c));
                mut_buf[pos] = orig;
            }
        }
    }

    // Non-ASCII UTF-8 (\u{0080}, \u{0800}, \u{10000}+) validation, u16 length, and equality.
    const su1 = try allocStringUtf8(rt, "caf\u{00E9}-\u{0800}-\u{1F680}-tail0123456789");
    const su2 = try allocStringUtf8(rt, "caf\u{00E9}-\u{0800}-\u{1F680}-tail0123456789");
    const su3 = try allocStringUtf8(rt, "caf\u{00E9}-\u{0800}-\u{1F681}-tail0123456789");
    try std.testing.expectEqual(@as(u32, 1), su1.aux_u32_2);
    try std.testing.expectEqual(@as(u64, 0), su1.aux_u64);
    try std.testing.expectEqual(@as(u32, 24), su1.aux_u32);
    try std.testing.expect(stringEquals(su1, su2));
    try std.testing.expect(!stringEquals(su1, su3));

    // Invalid UTF-8 rejected.
    try std.testing.expectError(error.InvalidUtf8, allocStringUtf8(rt, &.{ 'o', 'k', 0xFF, 'x' }));
    try std.testing.expectError(error.InvalidUtf8, allocStringUtf8(rt, "0123456789abcdef\xC0\xAF"));
}

test "string-ops stringSlice empty/single/tails 0..33 and SSE2 stringCaseConvert" {
    const rt = try R06Runtime.create(std.testing.allocator, 4 * 1024 * 1024, 4096);
    defer rt.destroy();

    const full_src = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789!";
    var s_slot: ?*GcObject = try allocStringUtf8(rt, full_src);
    // Empty slice returns immutable empty string.
    const empty_sl = try stringSlice(rt, &s_slot, 5, 5);
    try std.testing.expectEqual(@as(usize, 0), empty_sl.bytes.len);
    try std.testing.expectEqual(@as(u32, 1), empty_sl.aux_u32_2);
    // Full slice returns same object.
    try std.testing.expectEqual(s_slot.?, try stringSlice(rt, &s_slot, 0, @intCast(full_src.len)));
    // Lengths 1..33
    for (1..34) |len| {
        const sl = try stringSlice(rt, &s_slot, 1, @intCast(1 + len));
        try std.testing.expectEqualSlices(u8, full_src[1 .. 1 + len], sl.bytes);
        try std.testing.expectEqual(@as(u32, 1), sl.aux_u32_2);
    }

    // SSE2 case conversion across lengths 0..33
    const expected_up = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!";
    const expected_lo = "abcdefghijklmnopqrstuvwxyz0123456789!";
    for (0..34) |len| {
        var sub_slot: ?*GcObject = try allocStringUtf8(rt, full_src[0..len]);
        const up = try stringCaseConvert(rt, &sub_slot, true);
        const lo = try stringCaseConvert(rt, &sub_slot, false);
        try std.testing.expectEqualSlices(u8, expected_up[0..len], up.bytes);
        try std.testing.expectEqualSlices(u8, expected_lo[0..len], lo.bytes);
        try std.testing.expectEqual(@as(u32, 1), up.aux_u32_2);
        try std.testing.expectEqual(@as(u32, 1), lo.aux_u32_2);
    }
    // Non-ASCII Latin-1 simple case mapping
    var l1_slot: ?*GcObject = try allocStringUtf8(rt, "\u{00E9}\u{00F1}z");
    const l1_up = try stringCaseConvert(rt, &l1_slot, true);
    try std.testing.expectEqualSlices(u8, "\u{00C9}\u{00D1}Z", l1_up.bytes);
}

// ------------------------------------------------------------------------
// Managed Dense `Array<T>` under GenGc (`.array_backing`)
