// SPDX-License-Identifier: MIT

const string_ops = @import("string-ops.zig");
const std = @import("std");
const r04_id = @import("../identity.zig");
const gc_mod = @import("../gen-gc.zig");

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
    InvalidHandle,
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
pub const TAG_SCRATCH_SPAN: u16 = 16;
pub const TAG_VEC2F: u16 = 17;
pub const TAG_VEC3F: u16 = 18;
pub const TAG_VEC4F: u16 = 19;
pub const TAG_QUATF: u16 = 20;
pub const TAG_MAT4F: u16 = 21;
pub const TAG_BYTE_READER: u16 = 22;
pub const TAG_BYTE_WRITER: u16 = 23;
pub const TAG_DELETED_SLOT: u16 = 0xFFFF;

pub const SCRATCH_ELEM_BOOL: u8 = 0;
pub const SCRATCH_ELEM_I8: u8 = 1;
pub const SCRATCH_ELEM_U8: u8 = 2;
pub const SCRATCH_ELEM_I16: u8 = 3;
pub const SCRATCH_ELEM_U16: u8 = 4;
pub const SCRATCH_ELEM_F16: u8 = 5;
pub const SCRATCH_ELEM_I32: u8 = 6;
pub const SCRATCH_ELEM_U32: u8 = 7;
pub const SCRATCH_ELEM_F32: u8 = 8;
pub const SCRATCH_ELEM_I64: u8 = 9;
pub const SCRATCH_ELEM_U64: u8 = 10;
pub const SCRATCH_ELEM_ISIZE: u8 = 11;
pub const SCRATCH_ELEM_USIZE: u8 = 12;
pub const SCRATCH_ELEM_F64: u8 = 13;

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

pub inline fn packMeta(tag: u16, flags: u16, aux: u32) u64 {
    return @as(u64, tag) | (@as(u64, flags) << 16) | (@as(u64, aux) << 32);
}

pub inline fn unpackVal(meta: u64, scalar_payload: u64, edge: ?*GcObject) TsfgVal {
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

pub fn hashBytes64(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0x9e3779b97f4a7c15, bytes);
}

pub fn hashU64(v: u64) u64 {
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
        return string_ops.stringEquals(ao, bo);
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
// 1. Value Plane: Epoch-Guarded Scratch Arena, Typed ScratchSpan, Strict UTF-8 StringView
// ============================================================================
threadlocal var tls_current_worker_arena: ?*ValueArena = null;

pub fn currentWorkerArena() ?*ValueArena {
    return tls_current_worker_arena;
}

pub fn setCurrentWorkerArena(arena: ?*ValueArena) ?*ValueArena {
    const prev = tls_current_worker_arena;
    tls_current_worker_arena = arena;
    return prev;
}

pub fn activeArena(fallback: *ValueArena) *ValueArena {
    return tls_current_worker_arena orelse fallback;
}

pub const ScratchSlotMeta = struct {
    generation: u64,
    byte_offset: u32,
    byte_len: u32,
    len: u32 = 0,
    elem_kind: u8 = 0,
    is_mut: u8 = 0,
};

pub const ArenaMark = extern struct {
    offset: usize,
    slot_count: u32,
    reserved: u32 = 0,
    mark_gen: u64,
};

pub const ScratchSpan = extern struct {
    slot_index: u32,
    len: u32,
    born_gen: u64,
    elem_tag: u16,
    is_mut: u16,
    reserved: u32 = 0,
};

comptime {
    if (@sizeOf(usize) == 8) {
        if (@sizeOf(ArenaMark) != 24) @compileError("ArenaMark size must be 24 bytes on 64-bit");
        if (@alignOf(ArenaMark) != 8) @compileError("ArenaMark align must be 8 bytes");
        if (@offsetOf(ArenaMark, "offset") != 0) @compileError("ArenaMark.offset offset must be 0");
        if (@offsetOf(ArenaMark, "slot_count") != 8) @compileError("ArenaMark.slot_count offset must be 8");
        if (@offsetOf(ArenaMark, "reserved") != 12) @compileError("ArenaMark.reserved offset must be 12");
        if (@offsetOf(ArenaMark, "mark_gen") != 16) @compileError("ArenaMark.mark_gen offset must be 16");
    }
    if (@sizeOf(ScratchSpan) != 24) @compileError("ScratchSpan size must be 24 bytes");
    if (@alignOf(ScratchSpan) != 8) @compileError("ScratchSpan align must be 8 bytes");
    if (@offsetOf(ScratchSpan, "slot_index") != 0) @compileError("ScratchSpan.slot_index offset must be 0");
    if (@offsetOf(ScratchSpan, "len") != 4) @compileError("ScratchSpan.len offset must be 4");
    if (@offsetOf(ScratchSpan, "born_gen") != 8) @compileError("ScratchSpan.born_gen offset must be 8");
    if (@offsetOf(ScratchSpan, "elem_tag") != 16) @compileError("ScratchSpan.elem_tag offset must be 16");
    if (@offsetOf(ScratchSpan, "is_mut") != 18) @compileError("ScratchSpan.is_mut offset must be 18");
    if (@offsetOf(ScratchSpan, "reserved") != 20) @compileError("ScratchSpan.reserved offset must be 20");
}

pub const ScratchElemLayout = struct {
    size: usize,
    align_val: usize,
};

pub inline fn scratchElemLayout(elem_tag: u16) RuntimeError!ScratchElemLayout {
    return switch (elem_tag) {
        TAG_BOOL => .{ .size = 1, .align_val = 1 },
        TAG_I32, TAG_U32, TAG_F32 => .{ .size = 4, .align_val = 4 },
        TAG_I64, TAG_U64, TAG_F64 => .{ .size = 8, .align_val = 8 },
        else => error.InvalidHandle,
    };
}

pub inline fn scratchElemKindLayout(elem_kind: u8) RuntimeError!ScratchElemLayout {
    return switch (elem_kind) {
        SCRATCH_ELEM_BOOL, SCRATCH_ELEM_I8, SCRATCH_ELEM_U8 => .{ .size = 1, .align_val = 1 },
        SCRATCH_ELEM_I16, SCRATCH_ELEM_U16, SCRATCH_ELEM_F16 => .{ .size = 2, .align_val = 2 },
        SCRATCH_ELEM_I32, SCRATCH_ELEM_U32, SCRATCH_ELEM_F32 => .{ .size = 4, .align_val = 4 },
        SCRATCH_ELEM_I64, SCRATCH_ELEM_U64, SCRATCH_ELEM_ISIZE, SCRATCH_ELEM_USIZE, SCRATCH_ELEM_F64 => .{ .size = 8, .align_val = 8 },
        else => error.InvalidHandle,
    };
}

pub inline fn scratchElemTagToKind(elem_tag: u16) RuntimeError!u8 {
    return switch (elem_tag) {
        TAG_BOOL => SCRATCH_ELEM_BOOL,
        TAG_I32 => SCRATCH_ELEM_I32,
        TAG_U32 => SCRATCH_ELEM_U32,
        TAG_F32 => SCRATCH_ELEM_F32,
        TAG_I64 => SCRATCH_ELEM_I64,
        TAG_U64 => SCRATCH_ELEM_U64,
        TAG_F64 => SCRATCH_ELEM_F64,
        else => error.InvalidHandle,
    };
}

pub const ValueArena = struct {
    buf: []align(16) u8,
    slots: []ScratchSlotMeta,
    offset: usize = 0,
    slot_count: u32 = 0,
    next_gen: u64 = 1,
    peak_bytes: usize = 0,
    active_marks: std.ArrayListUnmanaged(ArenaMark) = .empty,
    allocator: std.mem.Allocator,

    pub fn defaultSlotCapacity(capacity: usize) usize {
        if (capacity == 0) return 0;
        return std.math.clamp(capacity / 16, 64, 4096);
    }

    pub fn init(allocator: std.mem.Allocator, capacity: usize) RuntimeError!ValueArena {
        return initWithSlots(allocator, capacity, defaultSlotCapacity(capacity));
    }

    pub fn initWithSlots(allocator: std.mem.Allocator, capacity: usize, slot_capacity: usize) RuntimeError!ValueArena {
        const buf = allocator.alignedAlloc(u8, .@"16", capacity) catch return error.OutOfMemory;
        errdefer allocator.free(buf);
        const slots = allocator.alloc(ScratchSlotMeta, slot_capacity) catch return error.OutOfMemory;
        errdefer allocator.free(slots);
        @memset(slots, .{ .generation = 0, .byte_offset = 0, .byte_len = 0, .len = 0, .elem_kind = 0, .is_mut = 0 });
        var marks: std.ArrayListUnmanaged(ArenaMark) = .empty;
        marks.ensureTotalCapacity(allocator, 32) catch return error.OutOfMemory;
        return .{
            .buf = buf,
            .slots = slots,
            .offset = 0,
            .slot_count = 0,
            .next_gen = 1,
            .peak_bytes = 0,
            .active_marks = marks,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ValueArena) void {
        self.active_marks.deinit(self.allocator);
        self.allocator.free(self.slots);
        self.allocator.free(self.buf);
        self.* = undefined;
    }

    inline fn allocGen(self: *ValueArena) u64 {
        const g = self.next_gen;
        self.next_gen +%= 1;
        if (@as(u32, @truncate(self.next_gen)) == 0) self.next_gen +%= 1;
        if (self.next_gen == 0) self.next_gen = 1;
        return g;
    }

    pub fn usedBytes(self: *const ValueArena) usize {
        return self.offset;
    }

    pub fn peakBytes(self: *const ValueArena) usize {
        return self.peak_bytes;
    }

    pub fn capacityBytes(self: *const ValueArena) usize {
        return self.buf.len;
    }

    pub fn slotCapacity(self: *const ValueArena) usize {
        return self.slots.len;
    }

    pub fn allocSlice(self: *ValueArena, comptime T: type, count: usize) RuntimeError![]T {
        const align_val: usize = @alignOf(T);
        const align_mask: usize = align_val - 1;
        const raw_start = std.math.add(usize, self.offset, align_mask) catch return error.ArenaOverflow;
        const start = raw_start & ~align_mask;
        const byte_len = std.math.mul(usize, count, @sizeOf(T)) catch return error.ArenaOverflow;
        const end = std.math.add(usize, start, byte_len) catch return error.ArenaOverflow;
        if (end > self.buf.len) return error.ArenaOverflow;
        self.offset = end;
        if (self.offset > self.peak_bytes) self.peak_bytes = self.offset;
        const slice: [*]T = @ptrCast(@alignCast(self.buf.ptr + start));
        return slice[0..count];
    }

    pub fn mark(self: *ValueArena) RuntimeError!ArenaMark {
        const mg = self.allocGen();
        const m = ArenaMark{
            .offset = self.offset,
            .slot_count = self.slot_count,
            .reserved = 0,
            .mark_gen = mg,
        };
        self.active_marks.append(self.allocator, m) catch return error.OutOfMemory;
        return m;
    }

    pub fn rewindToMark(self: *ValueArena, m: ArenaMark) RuntimeError!void {
        if (m.mark_gen == 0 or m.reserved != 0) return error.SpanExpired;
        var found_idx: ?usize = null;
        var i = self.active_marks.items.len;
        while (i > 0) {
            i -= 1;
            const entry = self.active_marks.items[i];
            if (entry.offset == m.offset and
                entry.slot_count == m.slot_count and
                entry.mark_gen == m.mark_gen and
                entry.reserved == m.reserved)
            {
                found_idx = i;
                break;
            }
        }
        const k = found_idx orelse return error.SpanExpired;
        self.active_marks.items.len = k;
        self.offset = m.offset;
        self.slot_count = m.slot_count;
    }

    pub fn markGen(self: *ValueArena) RuntimeError!u64 {
        const m = try self.mark();
        return m.mark_gen;
    }

    pub fn rewindToMarkGen(self: *ValueArena, mark_gen: u64) RuntimeError!void {
        if (mark_gen == 0) return error.SpanExpired;
        var i = self.active_marks.items.len;
        while (i > 0) {
            i -= 1;
            const entry = self.active_marks.items[i];
            if (entry.mark_gen == mark_gen) {
                self.active_marks.items.len = i;
                self.offset = entry.offset;
                self.slot_count = entry.slot_count;
                return;
            }
        }
        return error.SpanExpired;
    }

    pub fn reset(self: *ValueArena) void {
        self.offset = 0;
        self.slot_count = 0;
        self.active_marks.clearRetainingCapacity();
        _ = self.allocGen();
    }

    pub fn allocScratchSpan(self: *ValueArena, elem_tag: u16, len: u32, is_mut: bool) RuntimeError!ScratchSpan {
        const elem_kind = try scratchElemTagToKind(elem_tag);
        const layout = try scratchElemLayout(elem_tag);
        if (self.slot_count >= self.slots.len) return error.ArenaOverflow;
        const elem_bytes = std.math.mul(usize, len, layout.size) catch return error.ArenaOverflow;
        const align_mask = layout.align_val - 1;
        const raw_start = std.math.add(usize, self.offset, align_mask) catch return error.ArenaOverflow;
        const aligned_start = raw_start & ~align_mask;
        const end = std.math.add(usize, aligned_start, elem_bytes) catch return error.ArenaOverflow;
        if (end > self.buf.len) return error.ArenaOverflow;
        if (aligned_start > std.math.maxInt(u32) or elem_bytes > std.math.maxInt(u32)) return error.ArenaOverflow;
        if (elem_bytes > 0) {
            @memset(self.buf[aligned_start..end], 0);
        }
        const slot_idx = self.slot_count;
        const gen = self.allocGen();
        self.slots[slot_idx] = .{
            .generation = gen,
            .byte_offset = @intCast(aligned_start),
            .byte_len = @intCast(elem_bytes),
            .len = len,
            .elem_kind = elem_kind,
            .is_mut = if (is_mut) 1 else 0,
        };
        self.slot_count = slot_idx + 1;
        self.offset = end;
        if (self.offset > self.peak_bytes) self.peak_bytes = self.offset;
        return .{
            .slot_index = slot_idx,
            .len = len,
            .born_gen = gen,
            .elem_tag = elem_tag,
            .is_mut = if (is_mut) 1 else 0,
            .reserved = 0,
        };
    }

    pub fn allocScratchHandle(self: *ValueArena, elem_kind: u8, len: u32, is_mut: bool) RuntimeError!u64 {
        const layout = try scratchElemKindLayout(elem_kind);
        if (self.slot_count >= self.slots.len) return error.ArenaOverflow;
        const elem_bytes = std.math.mul(usize, len, layout.size) catch return error.ArenaOverflow;
        const align_mask = layout.align_val - 1;
        const raw_start = std.math.add(usize, self.offset, align_mask) catch return error.ArenaOverflow;
        const aligned_start = raw_start & ~align_mask;
        const end = std.math.add(usize, aligned_start, elem_bytes) catch return error.ArenaOverflow;
        if (end > self.buf.len) return error.ArenaOverflow;
        if (aligned_start > std.math.maxInt(u32) or elem_bytes > std.math.maxInt(u32)) return error.ArenaOverflow;
        if (elem_bytes > 0) {
            @memset(self.buf[aligned_start..end], 0);
        }
        const slot_idx = self.slot_count;
        const gen = self.allocGen();
        self.slots[slot_idx] = .{
            .generation = gen,
            .byte_offset = @intCast(aligned_start),
            .byte_len = @intCast(elem_bytes),
            .len = len,
            .elem_kind = elem_kind,
            .is_mut = if (is_mut) 1 else 0,
        };
        self.slot_count = slot_idx + 1;
        self.offset = end;
        if (self.offset > self.peak_bytes) self.peak_bytes = self.offset;
        const gen32: u32 = @truncate(gen);
        return (@as(u64, gen32) << 32) | @as(u64, slot_idx);
    }

    pub fn validateScratchHandle(self: *const ValueArena, handle: u64) RuntimeError!ScratchSlotMeta {
        const slot_idx: u32 = @truncate(handle);
        const gen32: u32 = @truncate(handle >> 32);
        if (gen32 == 0 or slot_idx >= self.slot_count) return error.SpanExpired;
        const meta = self.slots[slot_idx];
        if (meta.generation == 0 or @as(u32, @truncate(meta.generation)) != gen32) return error.SpanExpired;
        const layout = try scratchElemKindLayout(meta.elem_kind);
        const expected_bytes = std.math.mul(usize, meta.len, layout.size) catch return error.SpanExpired;
        if (expected_bytes != meta.byte_len) return error.SpanExpired;
        const end = std.math.add(usize, meta.byte_offset, meta.byte_len) catch return error.SpanExpired;
        if (end > self.buf.len) return error.SpanExpired;
        return meta;
    }

    pub fn scratchHandleLen(self: *const ValueArena, handle: u64) RuntimeError!u32 {
        const meta = try self.validateScratchHandle(handle);
        return meta.len;
    }

    pub fn scratchHandleGet(self: *const ValueArena, handle: u64, idx: u32) RuntimeError!TsfgVal {
        const meta = try self.validateScratchHandle(handle);
        if (idx >= meta.len) return error.IndexOutOfBounds;
        const layout = try scratchElemKindLayout(meta.elem_kind);
        const off: usize = @as(usize, meta.byte_offset) + @as(usize, idx) * layout.size;
        return switch (meta.elem_kind) {
            SCRATCH_ELEM_BOOL => TsfgVal.fromBool(self.buf[off] != 0),
            SCRATCH_ELEM_I8 => TsfgVal.fromI32(@as(i32, @as(i8, @bitCast(self.buf[off])))),
            SCRATCH_ELEM_U8 => TsfgVal.fromU32(@as(u32, self.buf[off])),
            SCRATCH_ELEM_I16 => TsfgVal.fromI32(@as(i32, std.mem.readInt(i16, self.buf[off..][0..2], .little))),
            SCRATCH_ELEM_U16 => TsfgVal.fromU32(@as(u32, std.mem.readInt(u16, self.buf[off..][0..2], .little))),
            SCRATCH_ELEM_F16 => blk: {
                const bits = std.mem.readInt(u16, self.buf[off..][0..2], .little);
                const h: f16 = @bitCast(bits);
                const f: f32 = @floatCast(h);
                break :blk TsfgVal.fromF32Bits(if (std.math.isNan(f)) CANON_NAN_F32_BITS else @bitCast(f));
            },
            SCRATCH_ELEM_I32 => TsfgVal.fromI32(std.mem.readInt(i32, self.buf[off..][0..4], .little)),
            SCRATCH_ELEM_U32 => TsfgVal.fromU32(std.mem.readInt(u32, self.buf[off..][0..4], .little)),
            SCRATCH_ELEM_F32 => TsfgVal.fromF32Bits(std.mem.readInt(u32, self.buf[off..][0..4], .little)),
            SCRATCH_ELEM_I64, SCRATCH_ELEM_ISIZE => TsfgVal.fromI64(std.mem.readInt(i64, self.buf[off..][0..8], .little)),
            SCRATCH_ELEM_U64, SCRATCH_ELEM_USIZE => TsfgVal.fromU64(std.mem.readInt(u64, self.buf[off..][0..8], .little)),
            SCRATCH_ELEM_F64 => TsfgVal.fromF64Bits(std.mem.readInt(u64, self.buf[off..][0..8], .little)),
            else => error.InvalidHandle,
        };
    }

    fn writeElemRaw(self: *ValueArena, meta: ScratchSlotMeta, idx: u32, val: TsfgVal) RuntimeError!void {
        if (val.isManaged()) return error.InvalidHandle;
        if (idx >= meta.len) return error.IndexOutOfBounds;
        const layout = try scratchElemKindLayout(meta.elem_kind);
        const off: usize = @as(usize, meta.byte_offset) + @as(usize, idx) * layout.size;
        switch (meta.elem_kind) {
            SCRATCH_ELEM_BOOL => {
                if (val.tag != TAG_BOOL) return error.InvalidHandle;
                self.buf[off] = if (val.payload != 0) 1 else 0;
            },
            SCRATCH_ELEM_I8, SCRATCH_ELEM_U8 => {
                if (val.tag != TAG_I32 and val.tag != TAG_U32 and val.tag != TAG_I64 and val.tag != TAG_U64) return error.InvalidHandle;
                self.buf[off] = @truncate(val.payload);
            },
            SCRATCH_ELEM_I16, SCRATCH_ELEM_U16 => {
                if (val.tag != TAG_I32 and val.tag != TAG_U32 and val.tag != TAG_I64 and val.tag != TAG_U64) return error.InvalidHandle;
                std.mem.writeInt(u16, self.buf[off..][0..2], @truncate(val.payload), .little);
            },
            SCRATCH_ELEM_F16 => {
                const fv: f64 = switch (val.tag) {
                    TAG_F32 => @floatCast(val.asF32()),
                    TAG_F64 => val.asF64(),
                    else => return error.InvalidHandle,
                };
                const h: f16 = @floatCast(fv);
                const bits: u16 = @bitCast(h);
                std.mem.writeInt(u16, self.buf[off..][0..2], bits, .little);
            },
            SCRATCH_ELEM_I32, SCRATCH_ELEM_U32 => {
                if (val.tag != TAG_I32 and val.tag != TAG_U32 and val.tag != TAG_I64 and val.tag != TAG_U64) return error.InvalidHandle;
                std.mem.writeInt(u32, self.buf[off..][0..4], @truncate(val.payload), .little);
            },
            SCRATCH_ELEM_F32 => {
                if (val.tag != TAG_F32) return error.InvalidHandle;
                std.mem.writeInt(u32, self.buf[off..][0..4], @truncate(val.payload), .little);
            },
            SCRATCH_ELEM_I64, SCRATCH_ELEM_ISIZE, SCRATCH_ELEM_U64, SCRATCH_ELEM_USIZE => {
                if (val.tag != TAG_I64 and val.tag != TAG_U64 and val.tag != TAG_I32 and val.tag != TAG_U32) return error.InvalidHandle;
                const v64: u64 = if (val.tag == TAG_I32) @bitCast(@as(i64, val.asI32())) else if (val.tag == TAG_U32) @as(u64, val.asU32()) else val.payload;
                std.mem.writeInt(u64, self.buf[off..][0..8], v64, .little);
            },
            SCRATCH_ELEM_F64 => {
                if (val.tag != TAG_F64) return error.InvalidHandle;
                std.mem.writeInt(u64, self.buf[off..][0..8], val.payload, .little);
            },
            else => return error.InvalidHandle,
        }
    }

    pub fn scratchHandleSet(self: *ValueArena, handle: u64, idx: u32, val: TsfgVal) RuntimeError!void {
        const meta = try self.validateScratchHandle(handle);
        if (meta.is_mut == 0) return error.SpanReadOnly;
        try self.writeElemRaw(meta, idx, val);
    }

    pub fn scratchHandleSetInit(self: *ValueArena, handle: u64, idx: u32, val: TsfgVal) RuntimeError!void {
        const meta = try self.validateScratchHandle(handle);
        try self.writeElemRaw(meta, idx, val);
    }

    pub fn scratchHandleRawBytes(self: *const ValueArena, handle: u64) RuntimeError![]const u8 {
        const meta = try self.validateScratchHandle(handle);
        const start: usize = meta.byte_offset;
        const end: usize = start + meta.byte_len;
        return self.buf[start..end];
    }

    pub fn scratchHandleRawBytesMut(self: *ValueArena, handle: u64) RuntimeError![]u8 {
        const meta = try self.validateScratchHandle(handle);
        if (meta.is_mut == 0) return error.SpanReadOnly;
        const start: usize = meta.byte_offset;
        const end: usize = start + meta.byte_len;
        return self.buf[start..end];
    }

    fn validateScratchSpan(self: *const ValueArena, span: ScratchSpan) RuntimeError!struct { meta: ScratchSlotMeta, layout: ScratchElemLayout } {
        if (span.born_gen == 0 or span.reserved != 0 or span.is_mut > 1) return error.SpanExpired;
        if (span.slot_index >= self.slot_count) return error.SpanExpired;
        const meta = self.slots[span.slot_index];
        if (meta.generation == 0 or meta.generation != span.born_gen) return error.SpanExpired;
        const layout = try scratchElemLayout(span.elem_tag);
        const expected_bytes = std.math.mul(usize, span.len, layout.size) catch return error.SpanExpired;
        if (expected_bytes != meta.byte_len) return error.SpanExpired;
        const end = std.math.add(usize, meta.byte_offset, meta.byte_len) catch return error.SpanExpired;
        if (end > self.buf.len) return error.SpanExpired;
        return .{ .meta = meta, .layout = layout };
    }

    pub fn scratchSpanGet(self: *const ValueArena, span: ScratchSpan, idx: u32) RuntimeError!TsfgVal {
        const checked = try self.validateScratchSpan(span);
        if (idx >= span.len) return error.IndexOutOfBounds;
        const off: usize = @as(usize, checked.meta.byte_offset) + @as(usize, idx) * checked.layout.size;
        return switch (span.elem_tag) {
            TAG_BOOL => TsfgVal.fromBool(self.buf[off] != 0),
            TAG_I32 => TsfgVal.fromI32(std.mem.readInt(i32, self.buf[off..][0..4], .little)),
            TAG_U32 => TsfgVal.fromU32(std.mem.readInt(u32, self.buf[off..][0..4], .little)),
            TAG_I64 => TsfgVal.fromI64(std.mem.readInt(i64, self.buf[off..][0..8], .little)),
            TAG_U64 => TsfgVal.fromU64(std.mem.readInt(u64, self.buf[off..][0..8], .little)),
            TAG_F32 => TsfgVal.fromF32Bits(std.mem.readInt(u32, self.buf[off..][0..4], .little)),
            TAG_F64 => TsfgVal.fromF64Bits(std.mem.readInt(u64, self.buf[off..][0..8], .little)),
            else => error.InvalidHandle,
        };
    }

    pub fn scratchSpanSet(self: *ValueArena, span: ScratchSpan, idx: u32, val: TsfgVal) RuntimeError!void {
        const checked = try self.validateScratchSpan(span);
        if (span.is_mut == 0) return error.SpanReadOnly;
        if (val.isManaged() or val.tag != span.elem_tag) return error.InvalidHandle;
        if (idx >= span.len) return error.IndexOutOfBounds;
        const off: usize = @as(usize, checked.meta.byte_offset) + @as(usize, idx) * checked.layout.size;
        switch (span.elem_tag) {
            TAG_BOOL => self.buf[off] = if (val.payload != 0) 1 else 0,
            TAG_I32, TAG_U32, TAG_F32 => std.mem.writeInt(u32, self.buf[off..][0..4], @truncate(val.payload), .little),
            TAG_I64, TAG_U64, TAG_F64 => std.mem.writeInt(u64, self.buf[off..][0..8], val.payload, .little),
            else => return error.InvalidHandle,
        }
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


pub const TSFG_HOST_API_ABI_VERSION: u32 = 1;
pub const TSFG_LOAD_AUTO_INIT: u32 = 1;
pub const TSFG_HOT_MODULE_DESC_MAGIC: u32 = 0x54534647; // 'TSFG'
pub const TSFG_HOT_MODULE_DESC_VERSION: u32 = 1;

pub const TsfgHotNativeFn = *const fn (
    eng: ?*anyopaque,
    env_obj: ?*anyopaque,
    args: ?[*]const TsfgVal,
    argc: u32,
    out_val: ?*TsfgVal,
) callconv(.c) i32;

pub const TsfgHotExportEntry = extern struct {
    name: ?[*:0]const u8,
    fn_ptr: ?TsfgHotNativeFn,
};

pub const TsfgHotModuleDesc = extern struct {
    magic: u32,
    version: u32,
    export_count: u32,
    init_count: u32,
    exports: ?[*]const TsfgHotExportEntry,
    init_fns: ?[*]const TsfgHotNativeFn,
};

pub const TSFG_MAX_TRAP_FRAMES: usize = 8;

pub const TsfgStackFrame = extern struct {
    function_name: ?[*:0]const u8 = null,
    file: ?[*:0]const u8 = null,
    line: u32 = 0,
    column: u32 = 0,
    pc: u32 = 0,
    reserved: u32 = 0,
};

pub const TsfgTrapInfo = extern struct {
    trap_code: i32 = 0,
    pc: u32 = 0,
    line: u32 = 0,
    column: u32 = 0,
    trap_name: ?[*:0]const u8 = null,
    function_name: ?[*:0]const u8 = null,
    message: [256]u8 = [_]u8{0} ** 256,
    file: ?[*:0]const u8 = null,
    frame_count: u32 = 0,
    reserved: u32 = 0,
    frames: [TSFG_MAX_TRAP_FRAMES]TsfgStackFrame = [_]TsfgStackFrame{.{}} ** TSFG_MAX_TRAP_FRAMES,
};

pub const TsfgLogCallback = *const fn (
    engine: ?*anyopaque,
    level: i32,
    msg_utf8: [*]const u8,
    byte_len: u32,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const TsfgEngineStats = extern struct {
    gc_alloc_count: u64 = 0,
    gc_heap_bytes: u64 = 0,
    gc_collection_count: u64 = 0,
    scratch_peak_bytes: u64 = 0,
    loaded_module_count: u32 = 0,
    reserved: u32 = 0,
    total_fuel_consumed: u64 = 0,
};

comptime {
    if (@sizeOf(usize) == 8) {
        if (@sizeOf(TsfgHotExportEntry) != 16) @compileError("TsfgHotExportEntry size must be 16 bytes");
        if (@offsetOf(TsfgHotExportEntry, "name") != 0) @compileError("TsfgHotExportEntry.name offset must be 0");
        if (@offsetOf(TsfgHotExportEntry, "fn_ptr") != 8) @compileError("TsfgHotExportEntry.fn_ptr offset must be 8");
        if (@sizeOf(TsfgHotModuleDesc) != 32) @compileError("TsfgHotModuleDesc size must be 32 bytes");
        if (@offsetOf(TsfgHotModuleDesc, "magic") != 0) @compileError("TsfgHotModuleDesc.magic offset must be 0");
        if (@offsetOf(TsfgHotModuleDesc, "version") != 4) @compileError("TsfgHotModuleDesc.version offset must be 4");
        if (@offsetOf(TsfgHotModuleDesc, "export_count") != 8) @compileError("TsfgHotModuleDesc.export_count offset must be 8");
        if (@offsetOf(TsfgHotModuleDesc, "init_count") != 12) @compileError("TsfgHotModuleDesc.init_count offset must be 12");
        if (@offsetOf(TsfgHotModuleDesc, "exports") != 16) @compileError("TsfgHotModuleDesc.exports offset must be 16");
        if (@offsetOf(TsfgHotModuleDesc, "init_fns") != 24) @compileError("TsfgHotModuleDesc.init_fns offset must be 24");
        if (@sizeOf(TsfgStackFrame) != 32) @compileError("TsfgStackFrame size must be 32 bytes");
        if (@offsetOf(TsfgStackFrame, "function_name") != 0) @compileError("TsfgStackFrame.function_name offset must be 0");
        if (@offsetOf(TsfgStackFrame, "file") != 8) @compileError("TsfgStackFrame.file offset must be 8");
        if (@offsetOf(TsfgStackFrame, "line") != 16) @compileError("TsfgStackFrame.line offset must be 16");
        if (@offsetOf(TsfgStackFrame, "column") != 20) @compileError("TsfgStackFrame.column offset must be 20");
        if (@offsetOf(TsfgStackFrame, "pc") != 24) @compileError("TsfgStackFrame.pc offset must be 24");
        if (@sizeOf(TsfgTrapInfo) != 560) @compileError("TsfgTrapInfo size must be 560 bytes");
        if (@offsetOf(TsfgTrapInfo, "trap_name") != 16) @compileError("TsfgTrapInfo.trap_name offset must be 16");
        if (@offsetOf(TsfgTrapInfo, "function_name") != 24) @compileError("TsfgTrapInfo.function_name offset must be 24");
        if (@offsetOf(TsfgTrapInfo, "message") != 32) @compileError("TsfgTrapInfo.message offset must be 32");
        if (@offsetOf(TsfgTrapInfo, "file") != 288) @compileError("TsfgTrapInfo.file offset must be 288");
        if (@offsetOf(TsfgTrapInfo, "frame_count") != 296) @compileError("TsfgTrapInfo.frame_count offset must be 296");
        if (@offsetOf(TsfgTrapInfo, "frames") != 304) @compileError("TsfgTrapInfo.frames offset must be 304");
        if (@sizeOf(TsfgEngineStats) != 48) @compileError("TsfgEngineStats size must be 48 bytes");
        if (@offsetOf(TsfgEngineStats, "gc_alloc_count") != 0) @compileError("TsfgEngineStats.gc_alloc_count offset must be 0");
        if (@offsetOf(TsfgEngineStats, "gc_heap_bytes") != 8) @compileError("TsfgEngineStats.gc_heap_bytes offset must be 8");
        if (@offsetOf(TsfgEngineStats, "gc_collection_count") != 16) @compileError("TsfgEngineStats.gc_collection_count offset must be 16");
        if (@offsetOf(TsfgEngineStats, "scratch_peak_bytes") != 24) @compileError("TsfgEngineStats.scratch_peak_bytes offset must be 24");
        if (@offsetOf(TsfgEngineStats, "loaded_module_count") != 32) @compileError("TsfgEngineStats.loaded_module_count offset must be 32");
        if (@offsetOf(TsfgEngineStats, "total_fuel_consumed") != 40) @compileError("TsfgEngineStats.total_fuel_consumed offset must be 40");
    }
}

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
    arena_mark: *const fn (?*anyopaque) callconv(.c) ArenaMark,
    arena_rewind: *const fn (?*anyopaque, ArenaMark) callconv(.c) i32,
    arena_reset: *const fn (?*anyopaque) callconv(.c) void,
    arena_used_bytes: *const fn (?*anyopaque) callconv(.c) usize,
    arena_peak_bytes: *const fn (?*anyopaque) callconv(.c) usize,
    arena_alloc_span: *const fn (?*anyopaque, u16, u32, u32) callconv(.c) ScratchSpan,
    arena_span_get: *const fn (?*anyopaque, ScratchSpan, u32) callconv(.c) TsfgVal,
    arena_span_set: *const fn (?*anyopaque, ScratchSpan, u32, TsfgVal) callconv(.c) void,
    span_is_mutable: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) i32,
    span_get_unchecked: *const fn (?*anyopaque, ?*anyopaque, u32) callconv(.c) TsfgVal,
    span_set_unchecked: *const fn (?*anyopaque, ?*anyopaque, u32, TsfgVal) callconv(.c) void,
    scratch_mark_gen: *const fn (?*anyopaque) callconv(.c) u64,
    scratch_rewind_gen: *const fn (?*anyopaque, u64) callconv(.c) i32,
    scratch_alloc_span_h: *const fn (?*anyopaque, u32, u32, u32) callconv(.c) u64,
    scratch_alloc_read_span_h: *const fn (?*anyopaque, u32, ?*const TsfgVal) callconv(.c) u64,
    scratch_span_len_h: *const fn (?*anyopaque, u64) callconv(.c) u32,
    scratch_span_get_h: *const fn (?*anyopaque, u64, u32, ?*TsfgVal) callconv(.c) void,
    scratch_span_set_h: *const fn (?*anyopaque, u64, u32, ?*const TsfgVal) callconv(.c) void,
    vec_op: *const fn (?*anyopaque, u32, ?[*]const TsfgVal, u32, ?*TsfgVal) callconv(.c) void,
    vec_field_get: *const fn (?*anyopaque, u32, u32, ?*const TsfgVal, ?*TsfgVal) callconv(.c) void,
    byte_view_new: *const fn (?*anyopaque, ?*const TsfgVal, u32, ?*TsfgVal) callconv(.c) void,
    byte_view_release: *const fn (?*anyopaque, ?*const TsfgVal) callconv(.c) void,
    byte_op: *const fn (?*anyopaque, u32, ?*const TsfgVal, ?*const TsfgVal, ?*TsfgVal) callconv(.c) void,
    call_host_fn: *const fn (?*anyopaque, ?[*]const u8, usize, ?[*]const TsfgVal, u32, ?*TsfgVal) callconv(.c) i32,
    scratch_write_op: *const fn (?*anyopaque, u32, u64, u32, ?*const TsfgVal) callconv(.c) u32,
    record_aot_frame: *const fn (?*anyopaque, ?[*:0]const u8, u32, u32, ?[*:0]const u8) callconv(.c) void,
    alloc_byte_array: *const fn (?*anyopaque, u32) callconv(.c) ?*anyopaque,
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

