// SPDX-License-Identifier: MIT
//! R06 Unified Zig Runtime:
//!   - Value Plane: `ValueArena`, `ValueSpan<T>`, `StringView` (strict UTF-8)
//!   - Reference Plane: `GenGc` (moving young + pinned old + write barrier + incremental mark)
//!   - Unified Managed Heap Objects under `GenGc`:
//!       * Canonical WTF-8 `string` (`string_obj`, lossless lone UTF-16 surrogates, strict UTF-8 `StringView`)
//!       * Dense `Array<T>` (`array_backing`, borrow-checked structural mutation)
//!       * Frame-scoped `Span<T>` / `ReadSpan<T>` (`span_obj`)
//!       * Lexical `ClosureEnv` (`closure_env`) & `Closure` (`closure_obj`)
//!       * Hash-indexed `Map<K,V>` (`map_obj`) & `Set<T>` (`set_obj`)
//!       * Boxed `@value` / struct objects (`value_box`) & class instances (`class_instance`)
//!   - Unified 16-byte C-ABI `TsfgVal`
//!   - Generation-Checked `HandleTable` using canonical R04 `ResourceHandle { index: u32, generation: u32 }`
//!   - `CapabilityTable` & Host Resource Registry
//!   - `ModuleRegistry` (load/unload lifecycle, active-frame refcount, `StaticStateBlock` with schema hash)
//!   - ABI Exception Isolation (`BoundaryResult` — managed exceptions NEVER cross Zig/C ABI!)
const std = @import("std");
const r04_id = @import("identity.zig");
const gc_mod = @import("gen-gc.zig");
const profiler = @import("tsfg-profiler.zig");

pub const ResourceHandle = r04_id.ResourceHandle;
pub const GenGc = gc_mod.GenGc;
pub const GcObject = gc_mod.GcObject;
pub const ObjectKind = gc_mod.ObjectKind;
pub const RootFrame = gc_mod.RootFrame;
pub const RootSlot = gc_mod.RootSlot;
pub const RootKind = gc_mod.RootKind;
pub const CAotShadowFrame = gc_mod.CAotShadowFrame;

pub const RuntimeError = gc_mod.GcError || error{
    StaleHandle,
    HandleTypeMismatch,
    CapabilityDenied,
    InvalidUtf8,
    ModuleAlreadyLoaded,
    ModuleNotFound,
    ModuleBusy,
    StaticSchemaMismatch,
    ArenaOverflow,
    IndexOutOfBounds,
    BorrowConflict,
    SpanExpired,
    SpanReadOnly,
    InvalidEnvDepth,
    InvalidSlot,
};

// ============================================================================
// 0. Unified 16-byte C-ABI `TsfgVal` (matches `include/tsfg_runtime.h`)
// ============================================================================
pub const TAG_UNDEFINED: u16 = 0;
pub const TAG_NULL: u16 = 1;
pub const TAG_BOOL: u16 = 2;
pub const TAG_I32: u16 = 3;
pub const TAG_F64: u16 = 4;
pub const TAG_REF: u16 = 5;
pub const TAG_CLOSURE: u16 = 6;
pub const TAG_ARRAY: u16 = 7;
pub const TAG_SPAN: u16 = 8;
pub const TAG_STRING: u16 = 9;
pub const TAG_I64: u16 = 10;
pub const TAG_U32: u16 = 11;
pub const TAG_U64: u16 = 12;
pub const TAG_F32: u16 = 13;
pub const TAG_MAP: u16 = 14;
pub const TAG_SET: u16 = 15;
const TAG_DELETED_SLOT: u16 = 0xFFFF;

pub const CANON_NAN_F64_BITS: u64 = 0x7ff8000000000000;
pub const CANON_NAN_F32_BITS: u32 = 0x7fc00000;

pub const TsfgVal = extern struct {
    tag: u16 = TAG_UNDEFINED,
    flags: u16 = 0,
    aux: u32 = 0,
    payload: u64 = 0,

    pub fn undef() TsfgVal {
        return .{ .tag = TAG_UNDEFINED };
    }
    pub fn nullVal() TsfgVal {
        return .{ .tag = TAG_NULL };
    }
    pub fn fromBool(v: bool) TsfgVal {
        return .{ .tag = TAG_BOOL, .payload = if (v) 1 else 0 };
    }
    pub fn fromI32(v: i32) TsfgVal {
        return .{ .tag = TAG_I32, .payload = @as(u32, @bitCast(v)) };
    }
    pub fn fromU32(v: u32) TsfgVal {
        return .{ .tag = TAG_U32, .payload = v };
    }
    pub fn fromI64(v: i64) TsfgVal {
        return .{ .tag = TAG_I64, .payload = @bitCast(v) };
    }
    pub fn fromU64(v: u64) TsfgVal {
        return .{ .tag = TAG_U64, .payload = v };
    }
    pub fn fromF32Bits(bits: u32) TsfgVal {
        return .{ .tag = TAG_F32, .payload = bits };
    }
    pub fn fromF64Bits(bits: u64) TsfgVal {
        return .{ .tag = TAG_F64, .payload = bits };
    }
    pub fn fromManaged(tag: u16, obj: *GcObject) TsfgVal {
        return .{ .tag = tag, .payload = @intFromPtr(obj) };
    }
    pub fn isManaged(self: TsfgVal) bool {
        return gc_mod.isManagedValTag(self.tag);
    }
    pub fn asGcPtr(self: TsfgVal) ?*GcObject {
        if (!self.isManaged() or self.payload == 0) return null;
        return @ptrFromInt(@as(usize, @intCast(self.payload)));
    }
    pub fn withGcPtr(self: TsfgVal, ptr: ?*GcObject) TsfgVal {
        var copy = self;
        copy.payload = if (ptr) |p| @intFromPtr(p) else 0;
        return copy;
    }
    pub fn asI32(self: TsfgVal) i32 {
        return @bitCast(@as(u32, @truncate(self.payload)));
    }
    pub fn asU32(self: TsfgVal) u32 {
        return @truncate(self.payload);
    }
    pub fn asI64(self: TsfgVal) i64 {
        return switch (self.tag) {
            TAG_I64, TAG_U64 => @bitCast(self.payload),
            TAG_U32 => @intCast(self.asU32()),
            else => @intCast(self.asI32()),
        };
    }
    pub fn asF32(self: TsfgVal) f32 {
        return @bitCast(@as(u32, @truncate(self.payload)));
    }
    pub fn asF64(self: TsfgVal) f64 {
        return switch (self.tag) {
            TAG_F64 => @bitCast(self.payload),
            TAG_F32 => @floatCast(self.asF32()),
            TAG_I64 => @floatFromInt(self.asI64()),
            TAG_U64 => @floatFromInt(self.payload),
            TAG_U32 => @floatFromInt(self.asU32()),
            else => @floatFromInt(self.asI32()),
        };
    }
};

comptime {
    if (@sizeOf(TsfgVal) != 16) @compileError("TsfgVal size must be 16 bytes");
    if (@alignOf(TsfgVal) != 8) @compileError("TsfgVal align must be 8 bytes");
    if (@offsetOf(TsfgVal, "tag") != 0) @compileError("TsfgVal.tag offset must be 0");
    if (@offsetOf(TsfgVal, "flags") != 2) @compileError("TsfgVal.flags offset must be 2");
    if (@offsetOf(TsfgVal, "aux") != 4) @compileError("TsfgVal.aux offset must be 4");
    if (@offsetOf(TsfgVal, "payload") != 8) @compileError("TsfgVal.payload offset must be 8");
}

inline fn packMeta(tag: u16, flags: u16, aux: u32) u64 {
    return @as(u64, tag) | (@as(u64, flags) << 16) | (@as(u64, aux) << 32);
}

inline fn unpackVal(meta: u64, scalar_payload: u64, edge: ?*GcObject) TsfgVal {
    const tag: u16 = @truncate(meta);
    const flags: u16 = @truncate(meta >> 16);
    const aux: u32 = @truncate(meta >> 32);
    if (gc_mod.isManagedValTag(tag)) {
        return .{
            .tag = tag,
            .flags = flags,
            .aux = aux,
            .payload = if (edge) |p| @intFromPtr(p) else 0,
        };
    }
    return .{
        .tag = tag,
        .flags = flags,
        .aux = aux,
        .payload = scalar_payload,
    };
}

inline fn isNumericTag(tag: u16) bool {
    return switch (tag) {
        TAG_I32, TAG_F64, TAG_I64, TAG_U32, TAG_U64, TAG_F32 => true,
        else => false,
    };
}

fn hashBytes64(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0x9e3779b97f4a7c15, bytes);
}

fn hashU64(v: u64) u64 {
    var x = v ^ 0x9e3779b97f4a7c15;
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return x ^ (x >> 31);
}

fn normalizeFloatBitsForKey(f: f64) u64 {
    if (std.math.isNan(f)) return CANON_NAN_F64_BITS;
    if (f == 0.0) return 0; // SameValueZero: -0.0 === +0.0
    return @bitCast(f);
}

/// Stable SameValueZero hash invariant across moving young-gen GC.
pub fn hashTsfgVal(v: TsfgVal) u64 {
    if (v.tag == TAG_STRING) {
        if (v.asGcPtr()) |obj| return obj.aux_u64;
        return hashU64(TAG_STRING);
    }
    if (v.isManaged()) {
        if (v.asGcPtr()) |obj| return hashU64(obj.id ^ (@as(u64, v.tag) << 56));
        return hashU64(v.tag);
    }
    if (isNumericTag(v.tag)) {
        if (v.tag == TAG_I64) {
            const iv = v.asI64();
            if (iv >= -9007199254740992 and iv <= 9007199254740992) {
                return hashU64(normalizeFloatBitsForKey(@floatFromInt(iv)) ^ 0x1111_2222_3333_4444);
            }
            return hashU64(@as(u64, @bitCast(iv)) ^ 0xAAAA_BBBB_CCCC_DDDD);
        }
        if (v.tag == TAG_U64) {
            if (v.payload <= 9007199254740992) {
                return hashU64(normalizeFloatBitsForKey(@floatFromInt(v.payload)) ^ 0x1111_2222_3333_4444);
            }
            return hashU64(v.payload ^ 0xEEEE_FFFF_1111_2222);
        }
        return hashU64(normalizeFloatBitsForKey(v.asF64()) ^ 0x1111_2222_3333_4444);
    }
    return hashU64((@as(u64, v.tag) << 48) ^ v.payload);
}

/// SameValueZero equality for Map/Set keys (NaN == NaN, -0 == +0, WTF-8 string equality,
/// GC object identity via stable `obj.id`).
pub fn sameValueZero(a: TsfgVal, b: TsfgVal) bool {
    if (a.tag == TAG_STRING and b.tag == TAG_STRING) {
        const ao = a.asGcPtr() orelse return b.asGcPtr() == null;
        const bo = b.asGcPtr() orelse return false;
        return stringEquals(ao, bo);
    }
    if (isNumericTag(a.tag) and isNumericTag(b.tag)) {
        if (a.tag == TAG_I64 and b.tag == TAG_I64) return a.asI64() == b.asI64();
        if (a.tag == TAG_U64 and b.tag == TAG_U64) return a.payload == b.payload;
        if (a.tag == TAG_I64 and b.tag == TAG_U64) {
            const av = a.asI64();
            return av >= 0 and @as(u64, @intCast(av)) == b.payload;
        }
        if (a.tag == TAG_U64 and b.tag == TAG_I64) {
            const bv = b.asI64();
            return bv >= 0 and a.payload == @as(u64, @intCast(bv));
        }
        // Check exact 64-bit bounds when mixing i64/u64 with f64
        if (a.tag == TAG_I64 and (a.asI64() < -9007199254740992 or a.asI64() > 9007199254740992)) return false;
        if (b.tag == TAG_I64 and (b.asI64() < -9007199254740992 or b.asI64() > 9007199254740992)) return false;
        if (a.tag == TAG_U64 and a.payload > 9007199254740992) return false;
        if (b.tag == TAG_U64 and b.payload > 9007199254740992) return false;
        const af = a.asF64();
        const bf = b.asF64();
        if (std.math.isNan(af) and std.math.isNan(bf)) return true;
        return af == bf;
    }
    if (a.tag != b.tag) return false;
    if (a.tag == TAG_UNDEFINED or a.tag == TAG_NULL) return true;
    if (a.isManaged()) {
        const ao = a.asGcPtr() orelse return b.asGcPtr() == null;
        const bo = b.asGcPtr() orelse return false;
        return ao.id == bo.id;
    }
    return a.payload == b.payload;
}

// ============================================================================
// 1. Value Plane: Bump Arena, Typed ValueSpan, Strict UTF-8 StringView
// ============================================================================
pub const ValueArena = struct {
    buf: []u8,
    offset: usize = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) RuntimeError!ValueArena {
        const buf = allocator.alloc(u8, capacity) catch return error.OutOfMemory;
        return .{ .buf = buf, .offset = 0, .allocator = allocator };
    }

    pub fn deinit(self: *ValueArena) void {
        self.allocator.free(self.buf);
        self.* = undefined;
    }

    pub fn allocSlice(self: *ValueArena, comptime T: type, count: usize) RuntimeError![]T {
        const align_val = @alignOf(T);
        const start = std.mem.alignForward(usize, self.offset, align_val);
        const byte_len = count * @sizeOf(T);
        if (start + byte_len > self.buf.len) return error.ArenaOverflow;
        self.offset = start + byte_len;
        const slice: [*]T = @ptrCast(@alignCast(self.buf.ptr + start));
        return slice[0..count];
    }

    pub fn reset(self: *ValueArena) void {
        self.offset = 0;
    }
};

pub const StringView = extern struct {
    ptr: [*]const u8,
    len: usize,

    pub fn fromStrictUtf8(bytes: []const u8) RuntimeError!StringView {
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        return .{ .ptr = bytes.ptr, .len = bytes.len };
    }

    pub fn slice(self: StringView) []const u8 {
        return self.ptr[0..self.len];
    }
};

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

pub fn stringEquals(a: *const GcObject, b: *const GcObject) bool {
    if (a.id == b.id) return true;
    if (a.aux_u32 != b.aux_u32 or a.aux_u64 != b.aux_u64) return false;
    return std.mem.eql(u8, a.bytes, b.bytes);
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
    return StringView.fromStrictUtf8(str_obj.bytes);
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
    var out: std.ArrayListUnmanaged(u8) = .empty;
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

// ============================================================================
// 2. Generation-Checked Handle<T> Table (Zig NEVER holds raw GC pointers!)
// ============================================================================
const HandleSlot = struct {
    generation: u32 = 1,
    type_id: u64 = 0,
    object: ?*GcObject = null,
};

pub const HandleTable = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayListUnmanaged(HandleSlot) = .empty,
    free_list: std.ArrayListUnmanaged(u32) = .empty,

    pub fn init(allocator: std.mem.Allocator) HandleTable {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *HandleTable) void {
        self.slots.deinit(self.allocator);
        self.free_list.deinit(self.allocator);
    }

    pub fn attachToGc(self: *HandleTable, gc: *GenGc) RuntimeError!void {
        try gc.registerHandleHook(.{
            .ctx = self,
            .visit_fn = &visitRoots,
        });
    }

    fn visitRoots(ctx: *anyopaque, updater: *const fn (*GenGc, *?*GcObject) gc_mod.GcError!void, gc: *GenGc) gc_mod.GcError!void {
        const self: *HandleTable = @ptrCast(@alignCast(ctx));
        for (self.slots.items) |*slot| {
            if (slot.object != null) {
                try updater(gc, &slot.object);
            }
        }
    }

    pub fn create(self: *HandleTable, obj: *GcObject) RuntimeError!ResourceHandle {
        if (self.free_list.pop()) |idx| {
            const s = &self.slots.items[idx - 1];
            s.object = obj;
            s.type_id = obj.type_id;
            return .{ .index = idx, .generation = s.generation };
        }
        const idx: u32 = @intCast(self.slots.items.len + 1);
        self.slots.append(self.allocator, .{
            .generation = 1,
            .type_id = obj.type_id,
            .object = obj,
        }) catch return error.OutOfMemory;
        return .{ .index = idx, .generation = 1 };
    }

    pub fn resolve(self: *const HandleTable, h: ResourceHandle, expected_type_id: ?u64) RuntimeError!*GcObject {
        if (h.index == 0 or h.index > self.slots.items.len) return error.StaleHandle;
        const s = &self.slots.items[h.index - 1];
        if (s.generation != h.generation or s.object == null) return error.StaleHandle;
        if (expected_type_id) |tid| {
            if (s.type_id != tid) return error.HandleTypeMismatch;
        }
        return s.object.?;
    }

    pub fn release(self: *HandleTable, h: ResourceHandle) RuntimeError!void {
        if (h.index == 0 or h.index > self.slots.items.len) return error.StaleHandle;
        const s = &self.slots.items[h.index - 1];
        if (s.generation != h.generation or s.object == null) return error.StaleHandle;
        s.object = null;
        s.type_id = 0;
        s.generation +%= 1;
        if (s.generation == 0) s.generation = 1;
        self.free_list.append(self.allocator, h.index) catch return error.OutOfMemory;
    }

    pub fn liveCount(self: *const HandleTable) usize {
        var n: usize = 0;
        for (self.slots.items) |s| if (s.object != null) {
            n += 1;
        };
        return n;
    }
};

// ============================================================================
// 3. Host Capability Table & Resource Registry
// ============================================================================
pub const HostCallbackFn = *const fn (ctx: *anyopaque, arg0: i64, arg1: i64) i64;

pub const CapabilityGrant = struct {
    id: u32,
    name: []const u8,
    ctx: *anyopaque,
    callback: HostCallbackFn,
    call_count: u64 = 0,
};

pub const CapabilityTable = struct {
    allocator: std.mem.Allocator,
    grants: std.ArrayListUnmanaged(CapabilityGrant) = .empty,

    pub fn init(allocator: std.mem.Allocator) CapabilityTable {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CapabilityTable) void {
        self.grants.deinit(self.allocator);
    }

    pub fn grant(self: *CapabilityTable, id: u32, name: []const u8, ctx: *anyopaque, callback: HostCallbackFn) RuntimeError!void {
        for (self.grants.items) |*g| {
            if (g.id == id) {
                g.name = name;
                g.ctx = ctx;
                g.callback = callback;
                return;
            }
        }
        self.grants.append(self.allocator, .{ .id = id, .name = name, .ctx = ctx, .callback = callback }) catch return error.OutOfMemory;
    }

    pub fn revoke(self: *CapabilityTable, id: u32) void {
        for (self.grants.items, 0..) |g, i| {
            if (g.id == id) {
                _ = self.grants.swapRemove(i);
                return;
            }
        }
    }

    pub fn invoke(self: *CapabilityTable, id: u32, arg0: i64, arg1: i64) RuntimeError!i64 {
        for (self.grants.items) |*g| {
            if (g.id == id) {
                g.call_count += 1;
                return g.callback(g.ctx, arg0, arg1);
            }
        }
        return error.CapabilityDenied;
    }
};

// ============================================================================
// 4. Module Lifecycle & Static State Blocks (Schema-Hashed)
// ============================================================================
pub const StaticStateBlock = struct {
    module_id: [32]u8,
    schema_hash: [32]u8,
    code_version: u64,
    active_frames: u32 = 0,
    slots: []u64,
    slot_init: []bool,
};

pub const ModuleRegistry = struct {
    allocator: std.mem.Allocator,
    modules: std.ArrayListUnmanaged(StaticStateBlock) = .empty,

    pub fn init(allocator: std.mem.Allocator) ModuleRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ModuleRegistry) void {
        for (self.modules.items) |*m| {
            self.allocator.free(m.slots);
            self.allocator.free(m.slot_init);
        }
        self.modules.deinit(self.allocator);
    }

    pub fn loadModule(self: *ModuleRegistry, module_id: [32]u8, schema_hash: [32]u8, code_version: u64, slot_count: usize) RuntimeError!*StaticStateBlock {
        for (self.modules.items) |m| {
            if (std.mem.eql(u8, &m.module_id, &module_id)) return error.ModuleAlreadyLoaded;
        }
        const slots = self.allocator.alloc(u64, slot_count) catch return error.OutOfMemory;
        errdefer self.allocator.free(slots);
        @memset(slots, 0);
        const slot_init = self.allocator.alloc(bool, slot_count) catch return error.OutOfMemory;
        errdefer self.allocator.free(slot_init);
        @memset(slot_init, false);

        self.modules.append(self.allocator, .{
            .module_id = module_id,
            .schema_hash = schema_hash,
            .code_version = code_version,
            .active_frames = 0,
            .slots = slots,
            .slot_init = slot_init,
        }) catch return error.OutOfMemory;
        return &self.modules.items[self.modules.items.len - 1];
    }

    pub fn findModule(self: *ModuleRegistry, module_id: [32]u8) ?*StaticStateBlock {
        for (self.modules.items) |*m| {
            if (std.mem.eql(u8, &m.module_id, &module_id)) return m;
        }
        return null;
    }

    pub fn unloadModule(self: *ModuleRegistry, module_id: [32]u8) RuntimeError!void {
        for (self.modules.items, 0..) |*m, i| {
            if (std.mem.eql(u8, &m.module_id, &module_id)) {
                if (m.active_frames > 0) return error.ModuleBusy;
                self.allocator.free(m.slots);
                self.allocator.free(m.slot_init);
                _ = self.modules.swapRemove(i);
                return;
            }
        }
        return error.ModuleNotFound;
    }
};

/// Exact ECMA-262 7.1.12.1 Number::toString formatting for IEEE-754 f64 using Zig's
/// Dragonbox/Ryū shortest round-trip representation (ZERO `@intFromFloat` UB!).
pub fn formatF64Ecma(buf: []u8, f_in: f64) []const u8 {
    if (std.math.isNan(f_in)) return "NaN";
    if (std.math.isPositiveInf(f_in)) return "Infinity";
    if (std.math.isNegativeInf(f_in)) return "-Infinity";
    if (f_in == 0.0) return "0";

    const neg = f_in < 0.0;
    const abs_f = @abs(f_in);

    var sci_buf: [64]u8 = undefined;
    const sci = std.fmt.bufPrint(&sci_buf, "{e}", .{abs_f}) catch return "0";

    const e_pos = std.mem.indexOfScalar(u8, sci, 'e') orelse std.mem.indexOfScalar(u8, sci, 'E') orelse return sci;
    const mantissa = sci[0..e_pos];
    const exp_str = sci[e_pos + 1 ..];
    const exp10: i32 = std.fmt.parseInt(i32, exp_str, 10) catch 0;

    var digits: [32]u8 = undefined;
    var k: usize = 0;
    for (mantissa) |ch| {
        if (ch >= '0' and ch <= '9' and k < digits.len) {
            digits[k] = ch;
            k += 1;
        }
    }
    while (k > 1 and digits[k - 1] == '0') : (k -= 1) {}
    if (k == 0) return "0";

    const n: i32 = exp10 + 1;
    var pos: usize = 0;
    if (neg) {
        buf[pos] = '-';
        pos += 1;
    }

    const k_i32: i32 = @intCast(k);
    if (k_i32 <= n and n <= 21) {
        @memcpy(buf[pos .. pos + k], digits[0..k]);
        pos += k;
        const zeros: usize = @intCast(n - k_i32);
        @memset(buf[pos .. pos + zeros], '0');
        pos += zeros;
    } else if (0 < n and n <= 21) {
        const nu: usize = @intCast(n);
        @memcpy(buf[pos .. pos + nu], digits[0..nu]);
        pos += nu;
        buf[pos] = '.';
        pos += 1;
        const frac_len = k - nu;
        @memcpy(buf[pos .. pos + frac_len], digits[nu..k]);
        pos += frac_len;
    } else if (-6 < n and n <= 0) {
        buf[pos] = '0';
        buf[pos + 1] = '.';
        pos += 2;
        const zeros: usize = @intCast(-n);
        @memset(buf[pos .. pos + zeros], '0');
        pos += zeros;
        @memcpy(buf[pos .. pos + k], digits[0..k]);
        pos += k;
    } else {
        buf[pos] = digits[0];
        pos += 1;
        if (k > 1) {
            buf[pos] = '.';
            pos += 1;
            @memcpy(buf[pos .. pos + (k - 1)], digits[1..k]);
            pos += k - 1;
        }
        buf[pos] = 'e';
        pos += 1;
        const e_val: i32 = n - 1;
        if (e_val >= 0) {
            buf[pos] = '+';
            pos += 1;
            const es = std.fmt.bufPrint(buf[pos..], "{d}", .{e_val}) catch return "0";
            pos += es.len;
        } else {
            const es = std.fmt.bufPrint(buf[pos..], "{d}", .{e_val}) catch return "0";
            pos += es.len;
        }
    }
    return buf[0..pos];
}

pub const TSFG_HOST_API_ABI_VERSION: u32 = 1;

pub const TsfgHotNativeFn = *const fn (
    eng: ?*anyopaque,
    env_obj: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32;

/// Shared-host function-pointer table bound into hot-patch DLLs (`tsfg_hot_bind_host_api`)
/// so every patched native function allocates on the host's ONE `GenGc` heap and shares live globals!
pub const TsfgHostApi = extern struct {
    abi_version: u32,
    struct_size: u32,
    reset_call: *const fn (?*anyopaque, u64, u32) callconv(.c) void,
    get_fuel: *const fn (?*anyopaque) callconv(.c) u64,
    fuel_step: *const fn (?*anyopaque, u32) callconv(.c) i32,
    set_trap: *const fn (?*anyopaque, i32) callconv(.c) void,
    get_trap: *const fn (?*anyopaque) callconv(.c) i32,
    throw_val: *const fn (?*anyopaque, TsfgVal) callconv(.c) void,
    has_exc: *const fn (?*anyopaque) callconv(.c) i32,
    take_exc: *const fn (?*anyopaque) callconv(.c) TsfgVal,
    push_shadow_frame: *const fn (?*anyopaque, ?*CAotShadowFrame) callconv(.c) void,
    pop_shadow_frame: *const fn (?*anyopaque, ?*CAotShadowFrame) callconv(.c) void,
    gc_safepoint: *const fn (?*anyopaque) callconv(.c) void,
    alloc_obj: *const fn (?*anyopaque, u64, u32, u32) callconv(.c) ?*anyopaque,
    obj_type_id: *const fn (?*anyopaque) callconv(.c) u64,
    obj_get_scalar: *const fn (?*anyopaque, u32) callconv(.c) u64,
    obj_set_scalar: *const fn (?*anyopaque, u32, u64) callconv(.c) void,
    obj_get_ref: *const fn (?*anyopaque, u32) callconv(.c) ?*anyopaque,
    obj_set_ref: *const fn (?*anyopaque, ?*anyopaque, u32, ?*anyopaque) callconv(.c) void,
    alloc_array: *const fn (?*anyopaque, u32) callconv(.c) ?*anyopaque,
    array_len: *const fn (?*anyopaque) callconv(.c) u32,
    array_get: *const fn (?*anyopaque, ?*anyopaque, u32) callconv(.c) TsfgVal,
    array_set: *const fn (?*anyopaque, ?*anyopaque, u32, TsfgVal) callconv(.c) void,
    array_push: *const fn (?*anyopaque, ?*anyopaque, TsfgVal) callconv(.c) u32,
    array_pop: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) TsfgVal,
    array_resize: *const fn (?*anyopaque, ?*anyopaque, u32) callconv(.c) void,
    alloc_span: *const fn (?*anyopaque, ?*anyopaque, u32, u32, u32) callconv(.c) ?*anyopaque,
    span_release: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void,
    span_len: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) u32,
    span_get: *const fn (?*anyopaque, ?*anyopaque, u32) callconv(.c) TsfgVal,
    span_set: *const fn (?*anyopaque, ?*anyopaque, u32, TsfgVal) callconv(.c) void,
    alloc_string_u16: *const fn (?*anyopaque, ?[*]const u16, u32) callconv(.c) ?*anyopaque,
    string_len: *const fn (?*anyopaque) callconv(.c) u32,
    string_char_code_at: *const fn (?*anyopaque, ?*anyopaque, u32) callconv(.c) u32,
    string_concat: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque,
    string_slice: *const fn (?*anyopaque, ?*anyopaque, i32, i32) callconv(.c) ?*anyopaque,
    string_to_strict_view: *const fn (?*anyopaque, ?*anyopaque, ?*StringView) callconv(.c) i32,
    val_to_string_parts: *const fn (?*anyopaque, u16, u64) callconv(.c) ?*anyopaque,
    alloc_env: *const fn (?*anyopaque, u32, ?*anyopaque) callconv(.c) ?*anyopaque,
    alloc_closure: *const fn (?*anyopaque, u32, ?*anyopaque) callconv(.c) ?*anyopaque,
    alloc_map: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    map_get: *const fn (?*anyopaque, ?*anyopaque, TsfgVal) callconv(.c) TsfgVal,
    map_set: *const fn (?*anyopaque, ?*anyopaque, TsfgVal, TsfgVal) callconv(.c) void,
    map_has: *const fn (?*anyopaque, ?*anyopaque, TsfgVal) callconv(.c) i32,
    map_delete: *const fn (?*anyopaque, ?*anyopaque, TsfgVal) callconv(.c) i32,
    map_size: *const fn (?*anyopaque) callconv(.c) u32,
    alloc_set: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    set_add: *const fn (?*anyopaque, ?*anyopaque, TsfgVal) callconv(.c) void,
    set_has: *const fn (?*anyopaque, ?*anyopaque, TsfgVal) callconv(.c) i32,
    set_delete: *const fn (?*anyopaque, ?*anyopaque, TsfgVal) callconv(.c) i32,
    set_size: *const fn (?*anyopaque) callconv(.c) u32,
    global_get: *const fn (?*anyopaque, u32) callconv(.c) TsfgVal,
    global_set: *const fn (?*anyopaque, u32, TsfgVal) callconv(.c) void,
    div_i32: *const fn (?*anyopaque, i32, i32) callconv(.c) i32,
    rem_i32: *const fn (?*anyopaque, i32, i32) callconv(.c) i32,
    div_i64: *const fn (?*anyopaque, i64, i64) callconv(.c) i64,
    rem_i64: *const fn (?*anyopaque, i64, i64) callconv(.c) i64,
    shift_check: *const fn (?*anyopaque, i64, u32) callconv(.c) i32,
    register_hot_native: *const fn (?*anyopaque, u32, ?TsfgHotNativeFn) callconv(.c) i32,
    register_dynamic_hot_fn: *const fn (?*anyopaque, ?TsfgHotNativeFn) callconv(.c) u32,
    call_hot: *const fn (?*anyopaque, u32, ?*anyopaque, ?[*]const TsfgVal, u32, ?*TsfgVal) callconv(.c) i32,
    map_clear: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void,
    set_clear: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void,
    enter_nested_budget: *const fn (?*anyopaque, u64, u32) callconv(.c) u32,
    leave_nested_budget: *const fn (?*anyopaque, u32) callconv(.c) void,
    call_hot_local: *const fn (?*anyopaque, ?TsfgHotNativeFn, ?*anyopaque, ?[*]const TsfgVal, u32, ?*TsfgVal) callconv(.c) i32,
    string_to_case: *const fn (?*anyopaque, ?*anyopaque, i32) callconv(.c) ?*anyopaque,
    console_write: *const fn (?*anyopaque, ?*anyopaque, i32) callconv(.c) void,
    string_view_byte_len: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) u32,
    string_view_byte_at: *const fn (?*anyopaque, ?*anyopaque, i32) callconv(.c) u32,
    string_to_lossy_view: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque,
    map_entries: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque,
    set_values: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque,
    round_f16: *const fn (f64) callconv(.c) f32,
    f16_to_u16_bits: *const fn (f32) callconv(.c) u32,
    u16_bits_to_f16: *const fn (u32) callconv(.c) f32,
};

// ============================================================================
// 5. ABI Exception Isolation & Unified R06Runtime
// ============================================================================
pub const BoundaryStatus = enum(u8) {
    ok = 0,
    managed_exception = 1,
    trap = 2,
    execution_abort = 3,
};

pub const BoundaryResult = struct {
    status: BoundaryStatus,
    value_tag: u16 = 0,
    value_payload: u64 = 0,
    code: []const u8 = "",
    source_start: u32 = 0,
    source_end: u32 = 0,
    fuel_remaining: u64 = 0,
};

pub const R06Runtime = struct {
    allocator: std.mem.Allocator,
    gc: GenGc,
    handles: HandleTable,
    arena: ValueArena,
    capabilities: CapabilityTable,
    modules: ModuleRegistry,
    trace: profiler.TraceRecorder,

    pub fn create(allocator: std.mem.Allocator, max_heap_bytes: usize, arena_bytes: usize) RuntimeError!*R06Runtime {
        const rt = allocator.create(R06Runtime) catch return error.OutOfMemory;
        errdefer allocator.destroy(rt);
        rt.* = .{
            .allocator = allocator,
            .gc = GenGc.init(allocator, max_heap_bytes),
            .handles = HandleTable.init(allocator),
            .arena = try ValueArena.init(allocator, arena_bytes),
            .capabilities = CapabilityTable.init(allocator),
            .modules = ModuleRegistry.init(allocator),
            .trace = profiler.TraceRecorder.init(allocator, false),
        };
        errdefer rt.gc.deinit();
        errdefer rt.handles.deinit();
        errdefer rt.arena.deinit();
        errdefer rt.capabilities.deinit();
        errdefer rt.modules.deinit();
        errdefer rt.trace.deinit();
        rt.gc.trace_recorder = &rt.trace;
        try rt.handles.attachToGc(&rt.gc);
        return rt;
    }

    pub fn destroy(self: *R06Runtime) void {
        self.gc.trace_recorder = null;
        self.modules.deinit();
        self.capabilities.deinit();
        self.arena.deinit();
        self.handles.deinit();
        self.gc.deinit();
        self.trace.deinit();
        self.allocator.destroy(self);
    }

    /// Allocate a GC object and immediately wrap it in a generation-checked `ResourceHandle`.
    pub fn allocManagedHandle(self: *R06Runtime, type_id: u64, kind: gc_mod.ObjectKind, scalars: usize, edges: usize) RuntimeError!ResourceHandle {
        const obj = try self.gc.alloc(type_id, kind, scalars, edges);
        return self.handles.create(obj);
    }

    // ------------------------------------------------------------------------
    // Managed Canonical WTF-8 Strings under GenGc
    // ------------------------------------------------------------------------
    pub fn allocStringU16(self: *R06Runtime, units: []const u16) RuntimeError!*GcObject {
        const wtf8_len = encodeWtf8Len(units);
        const obj = try self.gc.allocFull(0, .string_obj, 0, 0, wtf8_len);
        _ = encodeWtf8Into(units, obj.bytes);
        obj.aux_u32 = @intCast(units.len);
        obj.aux_u64 = hashBytes64(obj.bytes);
        return obj;
    }

    pub fn allocStringUtf8(self: *R06Runtime, utf8: []const u8) RuntimeError!*GcObject {
        if (!std.unicode.utf8ValidateSlice(utf8)) return error.InvalidUtf8;
        var u16_len: u32 = 0;
        var pos: usize = 0;
        while (pos < utf8.len) {
            const step = decodeWtf8Step(utf8, pos);
            u16_len += step.u16_units;
            pos += step.byte_len;
        }
        const obj = try self.gc.allocFull(0, .string_obj, 0, 0, utf8.len);
        if (utf8.len > 0) @memcpy(obj.bytes, utf8);
        obj.aux_u32 = u16_len;
        obj.aux_u64 = hashBytes64(obj.bytes);
        return obj;
    }

    /// Canonical value-to-string conversion shared identically by BOTH R05 VM & MLIR AOT.
    pub fn formatValToStringObj(self: *R06Runtime, val: TsfgVal) RuntimeError!*GcObject {
        if (val.tag == TAG_STRING) {
            if (val.asGcPtr()) |obj| {
                if (obj.kind == .string_obj) return obj;
            }
            return self.allocStringUtf8("");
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
            TAG_F32, TAG_F64 => formatF64Ecma(&buf, val.asF64()),
            TAG_CLOSURE => "[Function]",
            TAG_MAP => "[object Map]",
            TAG_SET => "[object Set]",
            TAG_ARRAY, TAG_SPAN => "[object Array]",
            TAG_REF => "[object Object]",
            else => "",
        };
        return self.allocStringUtf8(text);
    }

    /// Concatenates two canonical WTF-8 `string_obj`s under GenGc (merges boundary high+low
    /// lone surrogates into a canonical 4-byte supplementary scalar per WTF-8 spec).
    /// Moving-GC safe: pins `a_slot` and `b_slot` across allocation.
    pub fn stringConcat(self: *R06Runtime, a_slot: *?*GcObject, b_slot: *?*GcObject) RuntimeError!*GcObject {
        const a0 = a_slot.* orelse return error.InvalidObject;
        const b0 = b_slot.* orelse return error.InvalidObject;
        if (a0.kind != .string_obj or b0.kind != .string_obj) return error.InvalidObject;

        var pin = [_]RootSlot{
            .{ .kind = .live_ref, .ptr = a0 },
            .{ .kind = .live_ref, .ptr = b0 },
        };
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        const hi_opt = trailingLoneHighSurrogate(a0.bytes);
        const lo_opt = leadingLoneLowSurrogate(b0.bytes);
        const merge_boundary = (hi_opt != null and lo_opt != null);
        const out_byte_len = if (merge_boundary) a0.bytes.len + b0.bytes.len - 2 else a0.bytes.len + b0.bytes.len;
        const out_u16_len = a0.aux_u32 + b0.aux_u32;

        const out_obj = try self.gc.allocFull(0, .string_obj, 0, 0, out_byte_len);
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
        out_obj.aux_u64 = hashBytes64(out_obj.bytes);
        return out_obj;
    }

    /// Slices a canonical WTF-8 `string_obj` by UTF-16 code-unit indices (handling negative
    /// indices, clamping, and splitting supplementary surrogate pairs into lone surrogates).
    pub fn stringSlice(self: *R06Runtime, s_slot: *?*GcObject, start_i32: i32, end_i32: i32) RuntimeError!*GcObject {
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

        var pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = s0 }};
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        if (slice_u16_len == 0) {
            const empty_obj = try self.gc.allocFull(0, .string_obj, 0, 0, 0);
            s_slot.* = pin[0].ptr;
            empty_obj.aux_u32 = 0;
            empty_obj.aux_u64 = hashBytes64(&.{});
            return empty_obj;
        }

        // Fast ASCII path
        if (s0.bytes.len == s0.aux_u32) {
            const out_obj = try self.gc.allocFull(0, .string_obj, 0, 0, slice_u16_len);
            const s = pin[0].ptr.?;
            s_slot.* = s;
            @memcpy(out_obj.bytes, s.bytes[st_u..en_u]);
            out_obj.aux_u32 = slice_u16_len;
            out_obj.aux_u64 = hashBytes64(out_obj.bytes);
            return out_obj;
        }

        // General WTF-8 path: decode slice code units and re-encode canonically
        var tmp_u16 = self.allocator.alloc(u16, slice_u16_len) catch return error.OutOfMemory;
        defer self.allocator.free(tmp_u16);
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
        const res = try self.allocStringU16(tmp_u16[0..out_idx]);
        s_slot.* = pin[0].ptr;
        return res;
    }

    /// Converts a canonical WTF-8 `string_obj` to uppercase or lowercase (ASCII + Latin-1 simple mapping),
    /// preserving all non-cased code points and lone surrogates losslessly.
    pub fn stringCaseConvert(self: *R06Runtime, s_slot: *?*GcObject, to_upper: bool) RuntimeError!*GcObject {
        const s0 = s_slot.* orelse return error.InvalidObject;
        if (s0.kind != .string_obj) return error.InvalidObject;

        var pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = s0 }};
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        // Fast ASCII path
        if (s0.bytes.len == s0.aux_u32) {
            const out_obj = try self.gc.allocFull(0, .string_obj, 0, 0, s0.bytes.len);
            const s = pin[0].ptr.?;
            s_slot.* = s;
            for (s.bytes, 0..) |b, i| {
                out_obj.bytes[i] = if (to_upper)
                    (if (b >= 'a' and b <= 'z') b - 32 else b)
                else
                    (if (b >= 'A' and b <= 'Z') b + 32 else b);
            }
            out_obj.aux_u32 = s.aux_u32;
            out_obj.aux_u64 = hashBytes64(out_obj.bytes);
            return out_obj;
        }

        // General WTF-8 path: map UTF-16 code units while preserving surrogate pairs
        const u16_len: usize = s0.aux_u32;
        var tmp_u16 = self.allocator.alloc(u16, u16_len) catch return error.OutOfMemory;
        defer self.allocator.free(tmp_u16);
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
        const res = try self.allocStringU16(tmp_u16[0..out_idx]);
        s_slot.* = pin[0].ptr;
        return res;
    }

    /// Lossy UTF-8 conversion: returns `s0` unchanged when already valid UTF-8, otherwise
    /// replaces every 3-byte WTF-8 lone surrogate with U+FFFD (`EF BF BD`).
    pub fn stringToLossyUtf8(self: *R06Runtime, s_slot: *?*GcObject) RuntimeError!*GcObject {
        const s0 = s_slot.* orelse return error.InvalidObject;
        if (s0.kind != .string_obj) return error.InvalidObject;
        if (std.unicode.utf8ValidateSlice(s0.bytes)) return s0;

        var pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = s0 }};
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        const out_obj = try self.gc.allocFull(0, .string_obj, 0, 0, s0.bytes.len);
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
        out_obj.aux_u64 = hashBytes64(out_obj.bytes);
        return out_obj;
    }

    // ------------------------------------------------------------------------
    // Managed Dense `Array<T>` under GenGc (`.array_backing`)
    // ------------------------------------------------------------------------
    pub fn allocArray(self: *R06Runtime, initial_len: u32, initial_cap: u32) RuntimeError!*GcObject {
        const cap: usize = @max(@as(usize, initial_len), @max(@as(usize, initial_cap), 4));
        const obj = try self.gc.allocFull(0, .array_backing, cap * 2, cap, 0);
        obj.aux_u32 = initial_len;
        obj.aux_u32_2 = 0; // active_borrows = 0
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
        return unpackVal(arr.scalars[2 * i], arr.scalars[2 * i + 1], arr.edges[i]);
    }

    fn writeArraySlot(self: *R06Runtime, arr: *GcObject, idx: usize, val: TsfgVal) RuntimeError!void {
        arr.scalars[2 * idx] = packMeta(val.tag, val.flags, val.aux);
        if (val.isManaged()) {
            const child = val.asGcPtr();
            arr.scalars[2 * idx + 1] = if (child) |c| c.id else 0;
            try self.gc.writeEdge(arr, idx, child);
        } else {
            arr.scalars[2 * idx + 1] = val.payload;
            try self.gc.writeEdge(arr, idx, null);
        }
    }

    fn ensureArrayCap(self: *R06Runtime, arr_slot: *?*GcObject, val_pin: *?*GcObject, min_cap: usize) RuntimeError!*GcObject {
        const arr0 = arr_slot.* orelse return error.InvalidObject;
        if (arr0.edges.len >= min_cap) return arr0;
        var new_cap = @max(arr0.edges.len * 2, 4);
        while (new_cap < min_cap) new_cap *= 2;

        var pin = [_]RootSlot{
            .{ .kind = .live_ref, .ptr = arr0 },
            .{ .kind = .nullable_ref, .ptr = val_pin.* },
        };
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        _ = try self.gc.resizePayload(&pin[0].ptr, new_cap * 2, new_cap, 0);
        arr_slot.* = pin[0].ptr;
        val_pin.* = pin[1].ptr;
        return pin[0].ptr.?;
    }

    pub fn arraySet(self: *R06Runtime, arr_slot: *?*GcObject, idx: u32, val_in: TsfgVal) RuntimeError!void {
        const arr0 = arr_slot.* orelse return error.InvalidObject;
        if (arr0.kind != .array_backing) return error.InvalidObject;
        if (idx > arr0.aux_u32) return error.IndexOutOfBounds;
        var val_gc: ?*GcObject = val_in.asGcPtr();
        if (idx == arr0.aux_u32) {
            // ADR-0020: forbid structural growth during active Span/ReadSpan borrow!
            if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
            const arr = try self.ensureArrayCap(arr_slot, &val_gc, @as(usize, idx) + 1);
            const val = if (val_in.isManaged()) val_in.withGcPtr(val_gc) else val_in;
            try self.writeArraySlot(arr, idx, val);
            arr.aux_u32 += 1;
        } else {
            try self.writeArraySlot(arr0, idx, val_in);
        }
    }

    pub fn arrayPush(self: *R06Runtime, arr_slot: *?*GcObject, val_in: TsfgVal) RuntimeError!u32 {
        const arr0 = arr_slot.* orelse return error.InvalidObject;
        if (arr0.kind != .array_backing) return error.InvalidObject;
        if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
        var val_gc: ?*GcObject = val_in.asGcPtr();
        const idx = arr0.aux_u32;
        const arr = try self.ensureArrayCap(arr_slot, &val_gc, @as(usize, idx) + 1);
        const val = if (val_in.isManaged()) val_in.withGcPtr(val_gc) else val_in;
        try self.writeArraySlot(arr, idx, val);
        arr.aux_u32 = idx + 1;
        return arr.aux_u32;
    }

    pub fn arrayPop(self: *R06Runtime, arr: *GcObject) RuntimeError!TsfgVal {
        if (arr.kind != .array_backing) return error.InvalidObject;
        if (arr.aux_u32_2 > 0) return error.BorrowConflict;
        if (arr.aux_u32 == 0) return TsfgVal.undef();
        const last = arr.aux_u32 - 1;
        const out = unpackVal(arr.scalars[2 * last], arr.scalars[2 * last + 1], arr.edges[last]);
        arr.scalars[2 * last] = 0;
        arr.scalars[2 * last + 1] = 0;
        try self.gc.writeEdge(arr, last, null);
        arr.aux_u32 = last;
        return out;
    }

    pub fn arrayResize(self: *R06Runtime, arr_slot: *?*GcObject, new_len: u32, fill_opt: ?TsfgVal) RuntimeError!void {
        const arr0 = arr_slot.* orelse return error.InvalidObject;
        if (arr0.kind != .array_backing) return error.InvalidObject;
        if (arr0.aux_u32_2 > 0) return error.BorrowConflict;
        const old_len = arr0.aux_u32;
        if (new_len > old_len) {
            const fill_in = fill_opt orelse return error.IndexOutOfBounds;
            var fill_gc: ?*GcObject = fill_in.asGcPtr();
            const arr = try self.ensureArrayCap(arr_slot, &fill_gc, new_len);
            const fill = if (fill_in.isManaged()) fill_in.withGcPtr(fill_gc) else fill_in;
            for (old_len..new_len) |i| {
                try self.writeArraySlot(arr, i, fill);
            }
            arr.aux_u32 = new_len;
        } else if (new_len < old_len) {
            for (new_len..old_len) |i| {
                arr0.scalars[2 * i] = 0;
                arr0.scalars[2 * i + 1] = 0;
                try self.gc.writeEdge(arr0, i, null);
            }
            arr0.aux_u32 = new_len;
        }
    }

    // ------------------------------------------------------------------------
    // Managed Frame-Scoped `Span<T>` / `ReadSpan<T>` under GenGc (`.span_obj`)
    // ------------------------------------------------------------------------
    pub fn allocSpan(self: *R06Runtime, arr_slot: *?*GcObject, start: u32, len: u32, is_mutable: bool) RuntimeError!*GcObject {
        const arr0 = arr_slot.* orelse return error.InvalidObject;
        if (arr0.kind != .array_backing) return error.InvalidObject;
        if (@as(u64, start) + @as(u64, len) > arr0.aux_u32) return error.IndexOutOfBounds;

        var pin = [_]RootSlot{.{ .kind = .live_ref, .ptr = arr0 }};
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        const sp = try self.gc.allocFull(0, .span_obj, 2, 1, 0);
        const arr = pin[0].ptr.?;
        arr_slot.* = arr;

        sp.scalars[0] = @as(u64, start) | (@as(u64, len) << 32);
        sp.scalars[1] = 1 | (if (is_mutable) @as(u64, 2) else @as(u64, 0));
        try self.gc.writeEdge(sp, 0, arr);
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

    pub fn spanSet(self: *R06Runtime, sp: *GcObject, idx: u32, val: TsfgVal) RuntimeError!void {
        if (sp.kind != .span_obj) return error.InvalidObject;
        if (!spanIsLive(sp)) return error.SpanExpired;
        if (!spanIsMutable(sp)) return error.SpanReadOnly;
        const start: u32 = @truncate(sp.scalars[0]);
        const len: u32 = @truncate(sp.scalars[0] >> 32);
        if (idx >= len) return error.IndexOutOfBounds;
        const arr = sp.edges[0] orelse return error.InvalidObject;
        try self.writeArraySlot(arr, start + idx, val);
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
    pub fn allocEnv(self: *R06Runtime, slot_count: u32, parent_slot: *?*GcObject) RuntimeError!*GcObject {
        var pin = [_]RootSlot{.{ .kind = .nullable_ref, .ptr = parent_slot.* }};
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        const n: usize = slot_count;
        const env = try self.gc.allocFull(0, .closure_env, n * 2, 1 + n, 0);
        parent_slot.* = pin[0].ptr;
        env.aux_u32 = slot_count;
        try self.gc.writeEdge(env, 0, pin[0].ptr);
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

    pub fn envSet(self: *R06Runtime, env: *GcObject, depth: u16, slot_idx: u32, val: TsfgVal) RuntimeError!void {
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
            try self.gc.writeEdge(cur, 1 + i, child);
        } else {
            cur.scalars[2 * i + 1] = val.payload;
            try self.gc.writeEdge(cur, 1 + i, null);
        }
    }

    pub fn allocClosure(self: *R06Runtime, fn_id: u32, owner_mod_ptr: u64, env_slot: *?*GcObject) RuntimeError!*GcObject {
        var pin = [_]RootSlot{.{ .kind = .nullable_ref, .ptr = env_slot.* }};
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        const cl = try self.gc.allocFull(0, .closure_obj, 2, 1, 0);
        env_slot.* = pin[0].ptr;
        cl.aux_u32 = fn_id;
        cl.scalars[0] = fn_id;
        cl.scalars[1] = owner_mod_ptr;
        try self.gc.writeEdge(cl, 0, pin[0].ptr);
        return cl;
    }

    // ------------------------------------------------------------------------
    // Managed Hash-Indexed `Map<K,V>` under GenGc (`.map_obj`)
    // ------------------------------------------------------------------------
    const BUCKET_EMPTY: u32 = 0;
    const BUCKET_TOMB: u32 = 0xFFFFFFFF;

    inline fn readBucket(bytes: []const u8, idx: usize) u32 {
        return std.mem.readInt(u32, bytes[idx * 4 ..][0..4], .little);
    }
    inline fn writeBucket(bytes: []u8, idx: usize, val: u32) void {
        std.mem.writeInt(u32, bytes[idx * 4 ..][0..4], val, .little);
    }

    pub fn allocMap(self: *R06Runtime) RuntimeError!*GcObject {
        const init_cap: usize = 4;
        const init_buckets: usize = 8;
        const obj = try self.gc.allocFull(0, .map_obj, init_cap * 4, init_cap * 2, init_buckets * 4);
        obj.aux_u32 = 0; // live size
        obj.aux_u32_2 = 0; // entries_used
        obj.aux_u64 = 0; // tombstones
        return obj;
    }

    pub fn mapSize(map_obj: *const GcObject) u32 {
        return map_obj.aux_u32;
    }

    fn mapFindSlot(map_obj: *const GcObject, key: TsfgVal) ?usize {
        const bcount = map_obj.bytes.len / 4;
        if (bcount == 0 or map_obj.aux_u32 == 0) return null;
        const mask = bcount - 1;
        var h: usize = @intCast(hashTsfgVal(key) & mask);
        var probes: usize = 0;
        while (probes < bcount) : (probes += 1) {
            const b = readBucket(map_obj.bytes, h);
            if (b == BUCKET_EMPTY) return null;
            if (b != BUCKET_TOMB) {
                const slot: usize = b - 1;
                const k = unpackVal(map_obj.scalars[4 * slot], map_obj.scalars[4 * slot + 1], map_obj.edges[2 * slot]);
                if (k.tag != TAG_DELETED_SLOT and sameValueZero(k, key)) return slot;
            }
            h = (h + 1) & mask;
        }
        return null;
    }

    pub fn mapGet(map_obj: *const GcObject, key: TsfgVal) RuntimeError!TsfgVal {
        if (map_obj.kind != .map_obj) return error.InvalidObject;
        const slot = mapFindSlot(map_obj, key) orelse return TsfgVal.undef();
        return unpackVal(map_obj.scalars[4 * slot + 2], map_obj.scalars[4 * slot + 3], map_obj.edges[2 * slot + 1]);
    }

    pub fn mapHas(map_obj: *const GcObject, key: TsfgVal) RuntimeError!bool {
        if (map_obj.kind != .map_obj) return error.InvalidObject;
        return mapFindSlot(map_obj, key) != null;
    }

    pub fn mapDelete(self: *R06Runtime, map_obj: *GcObject, key: TsfgVal) RuntimeError!bool {
        if (map_obj.kind != .map_obj) return error.InvalidObject;
        const bcount = map_obj.bytes.len / 4;
        if (bcount == 0 or map_obj.aux_u32 == 0) return false;
        const mask = bcount - 1;
        var h: usize = @intCast(hashTsfgVal(key) & mask);
        var probes: usize = 0;
        while (probes < bcount) : (probes += 1) {
            const b = readBucket(map_obj.bytes, h);
            if (b == BUCKET_EMPTY) return false;
            if (b != BUCKET_TOMB) {
                const slot: usize = b - 1;
                const k = unpackVal(map_obj.scalars[4 * slot], map_obj.scalars[4 * slot + 1], map_obj.edges[2 * slot]);
                if (k.tag != TAG_DELETED_SLOT and sameValueZero(k, key)) {
                    writeBucket(map_obj.bytes, h, BUCKET_TOMB);
                    map_obj.scalars[4 * slot] = packMeta(TAG_DELETED_SLOT, 0, 0);
                    map_obj.scalars[4 * slot + 1] = 0;
                    map_obj.scalars[4 * slot + 2] = 0;
                    map_obj.scalars[4 * slot + 3] = 0;
                    try self.gc.writeEdge(map_obj, 2 * slot, null);
                    try self.gc.writeEdge(map_obj, 2 * slot + 1, null);
                    map_obj.aux_u32 -= 1;
                    map_obj.aux_u64 += 1;
                    return true;
                }
            }
            h = (h + 1) & mask;
        }
        return false;
    }

    pub fn mapClear(self: *R06Runtime, map_obj: *GcObject) RuntimeError!void {
        if (map_obj.kind != .map_obj) return error.InvalidObject;
        @memset(map_obj.bytes, 0);
        @memset(map_obj.scalars, 0);
        for (0..map_obj.edges.len) |i| {
            try self.gc.writeEdge(map_obj, i, null);
        }
        map_obj.aux_u32 = 0;
        map_obj.aux_u32_2 = 0;
        map_obj.aux_u64 = 0;
    }

    fn mapRehashAndGrow(self: *R06Runtime, map_slot: *?*GcObject, k_pin: *?*GcObject, v_pin: *?*GcObject) RuntimeError!*GcObject {
        const m0 = map_slot.* orelse return error.InvalidObject;
        const old_cap = m0.edges.len / 2;
        const live = m0.aux_u32;
        var new_cap = @max(old_cap, 4);
        if (live * 2 >= new_cap) new_cap *= 2;
        var new_buckets: usize = 8;
        while (new_buckets < new_cap * 2) new_buckets *= 2;

        var pin = [_]RootSlot{
            .{ .kind = .live_ref, .ptr = m0 },
            .{ .kind = .nullable_ref, .ptr = k_pin.* },
            .{ .kind = .nullable_ref, .ptr = v_pin.* },
        };
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        _ = try self.gc.resizePayload(&pin[0].ptr, new_cap * 4, new_cap * 2, new_buckets * 4);
        const m = pin[0].ptr.?;
        map_slot.* = m;
        k_pin.* = pin[1].ptr;
        v_pin.* = pin[2].ptr;

        // Compact live entries in-place & rebuild open-addressing hash buckets
        @memset(m.bytes, 0);
        const mask = new_buckets - 1;
        var write_slot: usize = 0;
        const old_used: usize = m.aux_u32_2;
        for (0..old_used) |r| {
            const k = unpackVal(m.scalars[4 * r], m.scalars[4 * r + 1], m.edges[2 * r]);
            if (k.tag == TAG_DELETED_SLOT) continue;
            if (write_slot != r) {
                m.scalars[4 * write_slot + 0] = m.scalars[4 * r + 0];
                m.scalars[4 * write_slot + 1] = m.scalars[4 * r + 1];
                m.scalars[4 * write_slot + 2] = m.scalars[4 * r + 2];
                m.scalars[4 * write_slot + 3] = m.scalars[4 * r + 3];
                const ke = m.edges[2 * r];
                const ve = m.edges[2 * r + 1];
                try self.gc.writeEdge(m, 2 * write_slot, ke);
                try self.gc.writeEdge(m, 2 * write_slot + 1, ve);
                m.scalars[4 * r] = 0;
                m.scalars[4 * r + 1] = 0;
                m.scalars[4 * r + 2] = 0;
                m.scalars[4 * r + 3] = 0;
                try self.gc.writeEdge(m, 2 * r, null);
                try self.gc.writeEdge(m, 2 * r + 1, null);
            }
            var h: usize = @intCast(hashTsfgVal(k) & mask);
            while (readBucket(m.bytes, h) != BUCKET_EMPTY) h = (h + 1) & mask;
            writeBucket(m.bytes, h, @intCast(write_slot + 1));
            write_slot += 1;
        }
        m.aux_u32 = @intCast(write_slot);
        m.aux_u32_2 = @intCast(write_slot);
        m.aux_u64 = 0;
        return m;
    }

    pub fn mapSet(self: *R06Runtime, map_slot: *?*GcObject, key_in: TsfgVal, val_in: TsfgVal) RuntimeError!void {
        var m = map_slot.* orelse return error.InvalidObject;
        if (m.kind != .map_obj) return error.InvalidObject;

        // Fast update if key already exists
        if (mapFindSlot(m, key_in)) |slot| {
            m.scalars[4 * slot + 2] = packMeta(val_in.tag, val_in.flags, val_in.aux);
            if (val_in.isManaged()) {
                const vc = val_in.asGcPtr();
                m.scalars[4 * slot + 3] = if (vc) |c| c.id else 0;
                try self.gc.writeEdge(m, 2 * slot + 1, vc);
            } else {
                m.scalars[4 * slot + 3] = val_in.payload;
                try self.gc.writeEdge(m, 2 * slot + 1, null);
            }
            return;
        }

        const cap = m.edges.len / 2;
        const bcount = m.bytes.len / 4;
        var k_gc = key_in.asGcPtr();
        var v_gc = val_in.asGcPtr();
        if (m.aux_u32_2 >= cap or (@as(u64, m.aux_u32) + m.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7) {
            m = try self.mapRehashAndGrow(map_slot, &k_gc, &v_gc);
        }
        const key = if (key_in.isManaged()) key_in.withGcPtr(k_gc) else key_in;
        const val = if (val_in.isManaged()) val_in.withGcPtr(v_gc) else val_in;

        const slot: usize = m.aux_u32_2;
        m.scalars[4 * slot + 0] = packMeta(key.tag, key.flags, key.aux);
        if (key.isManaged()) {
            const kc = key.asGcPtr();
            m.scalars[4 * slot + 1] = if (kc) |c| c.id else 0;
            try self.gc.writeEdge(m, 2 * slot, kc);
        } else {
            m.scalars[4 * slot + 1] = key.payload;
            try self.gc.writeEdge(m, 2 * slot, null);
        }
        m.scalars[4 * slot + 2] = packMeta(val.tag, val.flags, val.aux);
        if (val.isManaged()) {
            const vc = val.asGcPtr();
            m.scalars[4 * slot + 3] = if (vc) |c| c.id else 0;
            try self.gc.writeEdge(m, 2 * slot + 1, vc);
        } else {
            m.scalars[4 * slot + 3] = val.payload;
            try self.gc.writeEdge(m, 2 * slot + 1, null);
        }

        const cur_bcount = m.bytes.len / 4;
        const mask = cur_bcount - 1;
        var h: usize = @intCast(hashTsfgVal(key) & mask);
        while (true) {
            const b = readBucket(m.bytes, h);
            if (b == BUCKET_EMPTY or b == BUCKET_TOMB) {
                if (b == BUCKET_TOMB and m.aux_u64 > 0) m.aux_u64 -= 1;
                writeBucket(m.bytes, h, @intCast(slot + 1));
                break;
            }
            h = (h + 1) & mask;
        }
        m.aux_u32 += 1;
        m.aux_u32_2 += 1;
    }

    /// Snapshot live `Map<K,V>` entries in insertion order as a dense GC `Array<[K, V]>`.
    pub fn mapEntriesArray(self: *R06Runtime, map_slot: *?*GcObject) RuntimeError!*GcObject {
        const m0 = map_slot.* orelse return error.InvalidObject;
        if (m0.kind != .map_obj) return error.InvalidObject;

        var pin = [_]RootSlot{
            .{ .kind = .live_ref, .ptr = m0 },
            .{ .kind = .nullable_ref, .ptr = null }, // out_arr
            .{ .kind = .nullable_ref, .ptr = null }, // key_gc
            .{ .kind = .nullable_ref, .ptr = null }, // val_gc
            .{ .kind = .nullable_ref, .ptr = null }, // pair_arr
        };
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        const out0 = try self.allocArray(0, m0.aux_u32);
        pin[1].ptr = out0;

        const used: usize = pin[0].ptr.?.aux_u32_2;
        for (0..used) |r| {
            const m = pin[0].ptr.?;
            const k0 = unpackVal(m.scalars[4 * r], m.scalars[4 * r + 1], m.edges[2 * r]);
            if (k0.tag == TAG_DELETED_SLOT) continue;
            const v0 = unpackVal(m.scalars[4 * r + 2], m.scalars[4 * r + 3], m.edges[2 * r + 1]);
            pin[2].ptr = k0.asGcPtr();
            pin[3].ptr = v0.asGcPtr();

            const pair0 = try self.allocArray(0, 2);
            pin[4].ptr = pair0;
            const k1 = if (k0.isManaged()) k0.withGcPtr(pin[2].ptr) else k0;
            _ = try self.arrayPush(&pin[4].ptr, k1);
            const v1 = if (v0.isManaged()) v0.withGcPtr(pin[3].ptr) else v0;
            _ = try self.arrayPush(&pin[4].ptr, v1);

            const pair_val = TsfgVal.fromManaged(TAG_ARRAY, pin[4].ptr.?);
            _ = try self.arrayPush(&pin[1].ptr, pair_val);
            pin[2].ptr = null;
            pin[3].ptr = null;
            pin[4].ptr = null;
        }
        map_slot.* = pin[0].ptr;
        return pin[1].ptr.?;
    }

    // ------------------------------------------------------------------------
    // Managed Hash-Indexed `Set<T>` under GenGc (`.set_obj`)
    // ------------------------------------------------------------------------
    pub fn allocSet(self: *R06Runtime) RuntimeError!*GcObject {
        const init_cap: usize = 4;
        const init_buckets: usize = 8;
        const obj = try self.gc.allocFull(0, .set_obj, init_cap * 2, init_cap, init_buckets * 4);
        obj.aux_u32 = 0; // live size
        obj.aux_u32_2 = 0; // entries_used
        obj.aux_u64 = 0; // tombstones
        return obj;
    }

    pub fn setSize(set_obj: *const GcObject) u32 {
        return set_obj.aux_u32;
    }

    fn setFindSlot(set_obj: *const GcObject, val: TsfgVal) ?usize {
        const bcount = set_obj.bytes.len / 4;
        if (bcount == 0 or set_obj.aux_u32 == 0) return null;
        const mask = bcount - 1;
        var h: usize = @intCast(hashTsfgVal(val) & mask);
        var probes: usize = 0;
        while (probes < bcount) : (probes += 1) {
            const b = readBucket(set_obj.bytes, h);
            if (b == BUCKET_EMPTY) return null;
            if (b != BUCKET_TOMB) {
                const slot: usize = b - 1;
                const elem = unpackVal(set_obj.scalars[2 * slot], set_obj.scalars[2 * slot + 1], set_obj.edges[slot]);
                if (elem.tag != TAG_DELETED_SLOT and sameValueZero(elem, val)) return slot;
            }
            h = (h + 1) & mask;
        }
        return null;
    }

    pub fn setHas(set_obj: *const GcObject, val: TsfgVal) RuntimeError!bool {
        if (set_obj.kind != .set_obj) return error.InvalidObject;
        return setFindSlot(set_obj, val) != null;
    }

    pub fn setDelete(self: *R06Runtime, set_obj: *GcObject, val: TsfgVal) RuntimeError!bool {
        if (set_obj.kind != .set_obj) return error.InvalidObject;
        const bcount = set_obj.bytes.len / 4;
        if (bcount == 0 or set_obj.aux_u32 == 0) return false;
        const mask = bcount - 1;
        var h: usize = @intCast(hashTsfgVal(val) & mask);
        var probes: usize = 0;
        while (probes < bcount) : (probes += 1) {
            const b = readBucket(set_obj.bytes, h);
            if (b == BUCKET_EMPTY) return false;
            if (b != BUCKET_TOMB) {
                const slot: usize = b - 1;
                const elem = unpackVal(set_obj.scalars[2 * slot], set_obj.scalars[2 * slot + 1], set_obj.edges[slot]);
                if (elem.tag != TAG_DELETED_SLOT and sameValueZero(elem, val)) {
                    writeBucket(set_obj.bytes, h, BUCKET_TOMB);
                    set_obj.scalars[2 * slot] = packMeta(TAG_DELETED_SLOT, 0, 0);
                    set_obj.scalars[2 * slot + 1] = 0;
                    try self.gc.writeEdge(set_obj, slot, null);
                    set_obj.aux_u32 -= 1;
                    set_obj.aux_u64 += 1;
                    return true;
                }
            }
            h = (h + 1) & mask;
        }
        return false;
    }

    pub fn setClear(self: *R06Runtime, set_obj: *GcObject) RuntimeError!void {
        if (set_obj.kind != .set_obj) return error.InvalidObject;
        @memset(set_obj.bytes, 0);
        @memset(set_obj.scalars, 0);
        for (0..set_obj.edges.len) |i| {
            try self.gc.writeEdge(set_obj, i, null);
        }
        set_obj.aux_u32 = 0;
        set_obj.aux_u32_2 = 0;
        set_obj.aux_u64 = 0;
    }

    fn setRehashAndGrow(self: *R06Runtime, set_slot: *?*GcObject, v_pin: *?*GcObject) RuntimeError!*GcObject {
        const s0 = set_slot.* orelse return error.InvalidObject;
        const old_cap = s0.edges.len;
        const live = s0.aux_u32;
        var new_cap = @max(old_cap, 4);
        if (live * 2 >= new_cap) new_cap *= 2;
        var new_buckets: usize = 8;
        while (new_buckets < new_cap * 2) new_buckets *= 2;

        var pin = [_]RootSlot{
            .{ .kind = .live_ref, .ptr = s0 },
            .{ .kind = .nullable_ref, .ptr = v_pin.* },
        };
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        _ = try self.gc.resizePayload(&pin[0].ptr, new_cap * 2, new_cap, new_buckets * 4);
        const s = pin[0].ptr.?;
        set_slot.* = s;
        v_pin.* = pin[1].ptr;

        @memset(s.bytes, 0);
        const mask = new_buckets - 1;
        var write_slot: usize = 0;
        const old_used: usize = s.aux_u32_2;
        for (0..old_used) |r| {
            const elem = unpackVal(s.scalars[2 * r], s.scalars[2 * r + 1], s.edges[r]);
            if (elem.tag == TAG_DELETED_SLOT) continue;
            if (write_slot != r) {
                s.scalars[2 * write_slot + 0] = s.scalars[2 * r + 0];
                s.scalars[2 * write_slot + 1] = s.scalars[2 * r + 1];
                const ve = s.edges[r];
                try self.gc.writeEdge(s, write_slot, ve);
                s.scalars[2 * r] = 0;
                s.scalars[2 * r + 1] = 0;
                try self.gc.writeEdge(s, r, null);
            }
            var h: usize = @intCast(hashTsfgVal(elem) & mask);
            while (readBucket(s.bytes, h) != BUCKET_EMPTY) h = (h + 1) & mask;
            writeBucket(s.bytes, h, @intCast(write_slot + 1));
            write_slot += 1;
        }
        s.aux_u32 = @intCast(write_slot);
        s.aux_u32_2 = @intCast(write_slot);
        s.aux_u64 = 0;
        return s;
    }

    pub fn setAdd(self: *R06Runtime, set_slot: *?*GcObject, val_in: TsfgVal) RuntimeError!void {
        var s = set_slot.* orelse return error.InvalidObject;
        if (s.kind != .set_obj) return error.InvalidObject;
        if (setFindSlot(s, val_in) != null) return;

        const cap = s.edges.len;
        const bcount = s.bytes.len / 4;
        var v_gc = val_in.asGcPtr();
        if (s.aux_u32_2 >= cap or (@as(u64, s.aux_u32) + s.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7) {
            s = try self.setRehashAndGrow(set_slot, &v_gc);
        }
        const val = if (val_in.isManaged()) val_in.withGcPtr(v_gc) else val_in;

        const slot: usize = s.aux_u32_2;
        s.scalars[2 * slot + 0] = packMeta(val.tag, val.flags, val.aux);
        if (val.isManaged()) {
            const vc = val.asGcPtr();
            s.scalars[2 * slot + 1] = if (vc) |c| c.id else 0;
            try self.gc.writeEdge(s, slot, vc);
        } else {
            s.scalars[2 * slot + 1] = val.payload;
            try self.gc.writeEdge(s, slot, null);
        }

        const cur_bcount = s.bytes.len / 4;
        const mask = cur_bcount - 1;
        var h: usize = @intCast(hashTsfgVal(val) & mask);
        while (true) {
            const b = readBucket(s.bytes, h);
            if (b == BUCKET_EMPTY or b == BUCKET_TOMB) {
                if (b == BUCKET_TOMB and s.aux_u64 > 0) s.aux_u64 -= 1;
                writeBucket(s.bytes, h, @intCast(slot + 1));
                break;
            }
            h = (h + 1) & mask;
        }
        s.aux_u32 += 1;
        s.aux_u32_2 += 1;
    }

    /// Snapshot live `Set<T>` values in insertion order as a dense GC `Array<T>`.
    pub fn setValuesArray(self: *R06Runtime, set_slot: *?*GcObject) RuntimeError!*GcObject {
        const s0 = set_slot.* orelse return error.InvalidObject;
        if (s0.kind != .set_obj) return error.InvalidObject;

        var pin = [_]RootSlot{
            .{ .kind = .live_ref, .ptr = s0 },
            .{ .kind = .nullable_ref, .ptr = null }, // out_arr
        };
        var frame = RootFrame{ .slots = &pin };
        self.gc.pushRootFrame(&frame);
        defer self.gc.popRootFrame(&frame);

        const out0 = try self.allocArray(0, s0.aux_u32);
        pin[1].ptr = out0;

        const used: usize = pin[0].ptr.?.aux_u32_2;
        for (0..used) |r| {
            const s = pin[0].ptr.?;
            const elem = unpackVal(s.scalars[2 * r], s.scalars[2 * r + 1], s.edges[r]);
            if (elem.tag == TAG_DELETED_SLOT) continue;
            _ = try self.arrayPush(&pin[1].ptr, elem);
        }
        set_slot.* = pin[0].ptr;
        return pin[1].ptr.?;
    }

    // ------------------------------------------------------------------------
    // Managed Boxed `@value` / Struct Object under GenGc (`.value_box`)
    // ------------------------------------------------------------------------
    pub fn allocValueBox(self: *R06Runtime, type_id: u64, scalar_fields: usize, ref_fields: usize) RuntimeError!*GcObject {
        return self.gc.allocFull(type_id, .value_box, scalar_fields, ref_fields, 0);
    }
};
