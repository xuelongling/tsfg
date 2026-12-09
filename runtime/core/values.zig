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
pub const TAG_DELETED_SLOT: u16 = 0xFFFF;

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

