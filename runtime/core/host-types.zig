// SPDX-License-Identifier: MIT
// C-ABI host interop structs, capability table, module registry, and boundary status types.

const std = @import("std");
const gc_mod = @import("../gen-gc.zig");
const values = @import("values.zig");

const CAotShadowFrame = gc_mod.CAotShadowFrame;
const RuntimeError = values.RuntimeError;
const TsfgVal = values.TsfgVal;

// ============================================================================
// 1. Value-Plane C-ABI Structs (`ArenaMark`, `ScratchSpan`, `StringView`)
// ============================================================================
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
        if (@sizeOf(StringView) != 16) @compileError("StringView size must be 16 bytes on 64-bit");
        if (@alignOf(StringView) != 8) @compileError("StringView align must be 8 bytes on 64-bit");
        if (@offsetOf(StringView, "ptr") != 0) @compileError("StringView.ptr offset must be 0");
        if (@offsetOf(StringView, "len") != 8) @compileError("StringView.len offset must be 8 on 64-bit");
    } else if (@sizeOf(usize) == 4) {
        if (@sizeOf(ArenaMark) != 24) @compileError("ArenaMark size must be 24 bytes on wasm32");
        if (@alignOf(ArenaMark) != 8) @compileError("ArenaMark align must be 8 bytes on wasm32");
        if (@offsetOf(ArenaMark, "offset") != 0) @compileError("ArenaMark.offset offset must be 0 on wasm32");
        if (@offsetOf(ArenaMark, "slot_count") != 4) @compileError("ArenaMark.slot_count offset must be 4 on wasm32");
        if (@offsetOf(ArenaMark, "reserved") != 8) @compileError("ArenaMark.reserved offset must be 8 on wasm32");
        if (@offsetOf(ArenaMark, "mark_gen") != 16) @compileError("ArenaMark.mark_gen offset must be 16 on wasm32");
        if (@sizeOf(StringView) != 8) @compileError("StringView size must be 8 bytes on wasm32");
        if (@alignOf(StringView) != 4) @compileError("StringView align must be 4 bytes on wasm32");
        if (@offsetOf(StringView, "ptr") != 0) @compileError("StringView.ptr offset must be 0 on wasm32");
        if (@offsetOf(StringView, "len") != 4) @compileError("StringView.len offset must be 4 on wasm32");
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

pub const StringView = extern struct {
    ptr: [*]const u8,
    len: usize,

    /// SWAR 8-byte helper: true iff any byte in `word` is zero (classic Mycroft zero-byte test).
    inline fn hasZeroByte64(word: u64) bool {
        return ((word -% 0x0101_0101_0101_0101) & ~word & 0x8080_8080_8080_8080) != 0;
    }

    /// SWAR 8-byte helper: true iff any byte in `word` is `"` (`0x22`), `\` (`0x5C`), `< 0x20`, or `>= 0x80`.
    inline fn hasJsonSpecialOrNonAscii8(word: u64) bool {
        const non_ascii = word & 0x8080_8080_8080_8080;
        const has_ctrl = (word -% 0x2020_2020_2020_2020) & ~word & 0x8080_8080_8080_8080;
        const xq = word ^ 0x2222_2222_2222_2222;
        const xbs = word ^ 0x5C5C_5C5C_5C5C_5C5C;
        return non_ascii != 0 or has_ctrl != 0 or hasZeroByte64(xq) or hasZeroByte64(xbs);
    }

    /// 32B/16B SIMD parallel ASCII prefix consumer (returns index of first byte >= 0x80 or `bytes.len`).
    pub inline fn consumeAsciiPrefixSimd(bytes: []const u8) usize {
        var i: usize = 0;
        const Vec32 = @Vector(32, u8);
        const hi32: Vec32 = @splat(0x80);
        const zero32: Vec32 = @splat(0);
        while (i + 32 <= bytes.len) : (i += 32) {
            const chunk: Vec32 = bytes[i..][0..32].*;
            const mask: u32 = @bitCast((chunk & hi32) != zero32);
            if (mask != 0) return i + @ctz(mask);
        }
        const Vec16 = @Vector(16, u8);
        const hi16: Vec16 = @splat(0x80);
        const zero16: Vec16 = @splat(0);
        while (i + 16 <= bytes.len) : (i += 16) {
            const chunk: Vec16 = bytes[i..][0..16].*;
            const mask: u16 = @bitCast((chunk & hi16) != zero16);
            if (mask != 0) return i + @ctz(mask);
        }
        if (i + 8 <= bytes.len) {
            const w = std.mem.readInt(u64, bytes[i..][0..8], .little);
            if ((w & 0x8080_8080_8080_8080) == 0) i += 8;
        }
        while (i < bytes.len and bytes[i] < 0x80) : (i += 1) {}
        return i;
    }

    /// 32B/16B SIMD + 8B SWAR JSON plain-string scanner: finds the first index `>= start`
    /// matching `"` (`0x22`), `\` (`0x5C`), or control byte `< 0x20`, or returns `self.len`.
    pub inline fn scanJsonPlainEndSimd(self: StringView, start: usize) usize {
        const bytes = self.ptr[0..self.len];
        var i: usize = start;
        const Vec32 = @Vector(32, u8);
        const q32: Vec32 = @splat('"');
        const bs32: Vec32 = @splat(0x5C);
        const ctrl32: Vec32 = @splat(0x20);
        while (i + 32 <= bytes.len) : (i += 32) {
            const chunk: Vec32 = bytes[i..][0..32].*;
            const hit = (chunk == q32) | (chunk == bs32) | (chunk < ctrl32);
            const mask: u32 = @bitCast(hit);
            if (mask != 0) return i + @ctz(mask);
        }
        const Vec16 = @Vector(16, u8);
        const q16: Vec16 = @splat('"');
        const bs16: Vec16 = @splat(0x5C);
        const ctrl16: Vec16 = @splat(0x20);
        while (i + 16 <= bytes.len) : (i += 16) {
            const chunk: Vec16 = bytes[i..][0..16].*;
            const hit = (chunk == q16) | (chunk == bs16) | (chunk < ctrl16);
            const mask: u16 = @bitCast(hit);
            if (mask != 0) return i + @ctz(mask);
        }
        if (i + 8 <= bytes.len) {
            const w = std.mem.readInt(u64, bytes[i..][0..8], .little);
            if (!hasJsonSpecialOrNonAscii8(w)) i += 8;
        }
        while (i < bytes.len) : (i += 1) {
            const c = bytes[i];
            if (c == '"' or c == 0x5C or c < 0x20) return i;
        }
        return bytes.len;
    }

    /// 32B/16B SIMD JSON whitespace skipper (`' '`, `'\t'`, `'\n'`, `'\r'`).
    pub inline fn skipJsonWhitespaceSimd(self: StringView, start: usize) usize {
        const bytes = self.ptr[0..self.len];
        var i: usize = start;
        const Vec32 = @Vector(32, u8);
        const sp32: Vec32 = @splat(0x20);
        const tb32: Vec32 = @splat(0x09);
        const lf32: Vec32 = @splat(0x0A);
        const cr32: Vec32 = @splat(0x0D);
        while (i + 32 <= bytes.len) : (i += 32) {
            const chunk: Vec32 = bytes[i..][0..32].*;
            const is_ws = (chunk == sp32) | (chunk == tb32) | (chunk == lf32) | (chunk == cr32);
            const mask: u32 = ~@as(u32, @bitCast(is_ws));
            if (mask != 0) return i + @ctz(mask);
        }
        const Vec16 = @Vector(16, u8);
        const sp16: Vec16 = @splat(0x20);
        const tb16: Vec16 = @splat(0x09);
        const lf16: Vec16 = @splat(0x0A);
        const cr16: Vec16 = @splat(0x0D);
        while (i + 16 <= bytes.len) : (i += 16) {
            const chunk: Vec16 = bytes[i..][0..16].*;
            const is_ws = (chunk == sp16) | (chunk == tb16) | (chunk == lf16) | (chunk == cr16);
            const mask: u16 = ~@as(u16, @bitCast(is_ws));
            if (mask != 0) return i + @ctz(mask);
        }
        while (i < bytes.len) : (i += 1) {
            const c = bytes[i];
            if (c != 0x20 and c != 0x09 and c != 0x0A and c != 0x0D) return i;
        }
        return bytes.len;
    }

    /// 32B/16B SIMD single-byte search (returns index of first `needle` >= `start`, or `bytes.len`).
    pub inline fn findByteSimd(bytes: []const u8, start: usize, needle: u8) usize {
        var i: usize = start;
        const Vec32 = @Vector(32, u8);
        const nv32: Vec32 = @splat(needle);
        while (i + 32 <= bytes.len) : (i += 32) {
            const chunk: Vec32 = bytes[i..][0..32].*;
            const mask: u32 = @bitCast(chunk == nv32);
            if (mask != 0) return i + @ctz(mask);
        }
        const Vec16 = @Vector(16, u8);
        const nv16: Vec16 = @splat(needle);
        while (i + 16 <= bytes.len) : (i += 16) {
            const chunk: Vec16 = bytes[i..][0..16].*;
            const mask: u16 = @bitCast(chunk == nv16);
            if (mask != 0) return i + @ctz(mask);
        }
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] == needle) return i;
        }
        return bytes.len;
    }

    /// Vectorized substring search using 32B/16B SIMD first-byte scan.
    pub fn findSubstrSimd(haystack: []const u8, needle: []const u8, start: usize) ?usize {
        if (needle.len == 0) return @min(start, haystack.len);
        if (start > haystack.len or needle.len > haystack.len - start) return null;
        const limit = haystack.len - needle.len;
        const first = needle[0];
        var i: usize = start;
        while (i <= limit) {
            const hit = findByteSimd(haystack[0 .. limit + 1], i, first);
            if (hit > limit) return null;
            if (needle.len == 1 or std.mem.eql(u8, haystack[hit + 1 .. hit + needle.len], needle[1..])) {
                return hit;
            }
            i = hit + 1;
        }
        return null;
    }

    pub fn fromStrictUtf8(bytes: []const u8) RuntimeError!StringView {
        const ascii_end = consumeAsciiPrefixSimd(bytes);
        if (ascii_end < bytes.len) {
            if (!std.unicode.utf8ValidateSlice(bytes[ascii_end..])) return error.InvalidUtf8;
        }
        return .{ .ptr = bytes.ptr, .len = bytes.len };
    }

    pub fn slice(self: StringView) []const u8 {
        return self.ptr[0..self.len];
    }
};

// ============================================================================
// 2. Host Capability Table & Resource Registry
// ============================================================================
pub const HostCallbackFn = *const fn (ctx: *anyopaque, arg0: i64, arg1: i64) i64;

pub const CapabilityGrant = struct {
    id: u32,
    name: []const u8,
    ctx: *anyopaque,
    callback: HostCallbackFn,
    call_count: u64 = 0,
    trip_check_ctx: ?*anyopaque = null,
    trip_check_fn: ?*const fn (ctx: *anyopaque) bool = null,
};

pub const CapabilityTable = struct {
    allocator: std.mem.Allocator,
    grants: std.ArrayList(CapabilityGrant) = .empty,

    pub fn init(allocator: std.mem.Allocator) CapabilityTable {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CapabilityTable) void {
        self.grants.deinit(self.allocator);
    }

    pub fn grant(self: *CapabilityTable, id: u32, name: []const u8, ctx: *anyopaque, callback: HostCallbackFn) RuntimeError!void {
        return self.grantWithTripCheck(id, name, ctx, callback, null, null);
    }

    pub fn grantWithTripCheck(
        self: *CapabilityTable,
        id: u32,
        name: []const u8,
        ctx: *anyopaque,
        callback: HostCallbackFn,
        trip_check_ctx: ?*anyopaque,
        trip_check_fn: ?*const fn (ctx: *anyopaque) bool,
    ) RuntimeError!void {
        for (self.grants.items) |*g| {
            if (g.id == id) {
                g.name = name;
                g.ctx = ctx;
                g.callback = callback;
                g.trip_check_ctx = trip_check_ctx;
                g.trip_check_fn = trip_check_fn;
                return;
            }
        }
        self.grants.append(self.allocator, .{
            .id = id,
            .name = name,
            .ctx = ctx,
            .callback = callback,
            .trip_check_ctx = trip_check_ctx,
            .trip_check_fn = trip_check_fn,
        }) catch return error.OutOfMemory;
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
                if (g.trip_check_fn) |check| {
                    if (check(g.trip_check_ctx orelse g.ctx)) return error.CapabilityDenied;
                }
                g.call_count += 1;
                const ret = g.callback(g.ctx, arg0, arg1);
                if (g.trip_check_fn) |check| {
                    if (check(g.trip_check_ctx orelse g.ctx)) return error.CapabilityDenied;
                }
                return ret;
            }
        }
        return error.CapabilityDenied;
    }
};

// ============================================================================
// 3. Module Lifecycle & Static State Blocks (Schema-Hashed)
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
    modules: std.ArrayList(StaticStateBlock) = .empty,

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

// ============================================================================
// 4. Host C-ABI Interop Tables & Diagnostics (`TsfgHostApi`, `TsfgTrapInfo`, `TsfgEngineStats`)
// ============================================================================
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

/// Zero-marshaling unboxed AOT entrypoint C-ABI signature (`__tsfg_ub_<symbol>`).
/// Reads scalars/refs directly from `scalars_base` (`Vec2f` stays inline 64-bit) and
/// 16B-aligned wide vectors (`Vec3f`/`Vec4f`/`Quatf` = 1 slot, `Mat4f` = 4 slots) from
/// `vregs_base`, returning `0` on success or non-zero matching `TsfgEngine` error state.
pub const TsfgUnboxedNativeFn = *const fn (
    eng: *anyopaque,
    scalars_base: ?[*]const u64,
    vregs_base: ?[*]const [4]f32,
    out_scalar: ?*u64,
    out_vreg: ?*align(16) [4]f32,
) callconv(.c) i32;

/// Static per-function metadata descriptor exported by AOT modules for `--hybrid-aot`
/// semantic-hash differential binding (`tsfg.tmeta` 1.5.0 `functionHashes` parity,
/// `48 B` on 64-bit / `40 B` on `wasm32`, matching `p5-compiler-aot` `tsfg_aot_fn_meta_table`).
pub const TsfgAotFnMetaEntry = extern struct {
    semantic_hash: u64 = 0,
    fn_index: u32 = 0,
    scalar_arg_count: u16 = 0,
    vreg_arg_count: u16 = 0,
    vreg_ret_slots: u8 = 0,
    flags: u8 = 0, // bit0 = has_unboxed, bit1 = is_exported
    reserved: u16 = 0,
    reserved2: u32 = 0,
    name: ?[*:0]const u8 = null,
    boxed_fn: ?TsfgHotNativeFn = null,
    unboxed_fn: ?TsfgUnboxedNativeFn = null,
};

comptime {
    if (@sizeOf(*anyopaque) == 8) {
        if (@sizeOf(TsfgAotFnMetaEntry) != 48) @compileError("TsfgAotFnMetaEntry must be 48 bytes on 64-bit");
        if (@offsetOf(TsfgAotFnMetaEntry, "semantic_hash") != 0) @compileError("TsfgAotFnMetaEntry.semantic_hash offset drift");
        if (@offsetOf(TsfgAotFnMetaEntry, "fn_index") != 8) @compileError("TsfgAotFnMetaEntry.fn_index offset drift");
        if (@offsetOf(TsfgAotFnMetaEntry, "scalar_arg_count") != 12) @compileError("TsfgAotFnMetaEntry.scalar_arg_count offset drift");
        if (@offsetOf(TsfgAotFnMetaEntry, "vreg_arg_count") != 14) @compileError("TsfgAotFnMetaEntry.vreg_arg_count offset drift");
        if (@offsetOf(TsfgAotFnMetaEntry, "vreg_ret_slots") != 16) @compileError("TsfgAotFnMetaEntry.vreg_ret_slots offset drift");
        if (@offsetOf(TsfgAotFnMetaEntry, "flags") != 17) @compileError("TsfgAotFnMetaEntry.flags offset drift");
        if (@offsetOf(TsfgAotFnMetaEntry, "name") != 24) @compileError("TsfgAotFnMetaEntry.name offset drift");
        if (@offsetOf(TsfgAotFnMetaEntry, "boxed_fn") != 32) @compileError("TsfgAotFnMetaEntry.boxed_fn offset drift");
        if (@offsetOf(TsfgAotFnMetaEntry, "unboxed_fn") != 40) @compileError("TsfgAotFnMetaEntry.unboxed_fn offset drift");
    } else if (@sizeOf(*anyopaque) == 4) {
        if (@sizeOf(TsfgAotFnMetaEntry) != 40) @compileError("TsfgAotFnMetaEntry must be 40 bytes on 32-bit/wasm32");
    }
}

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
    message: [256]u8 = @splat(0),
    file: ?[*:0]const u8 = null,
    frame_count: u32 = 0,
    reserved: u32 = 0,
    frames: [TSFG_MAX_TRAP_FRAMES]TsfgStackFrame = @splat(.{}),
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

pub const TSFG_MAX_JOB_WORKER_SLOTS: u32 = 256;

pub const TsfgAllocFn = *const fn (
    user_data: ?*anyopaque,
    size: usize,
    alignment: usize,
) callconv(.c) ?*anyopaque;

pub const TsfgReallocFn = *const fn (
    user_data: ?*anyopaque,
    ptr: ?*anyopaque,
    old_size: usize,
    new_size: usize,
    alignment: usize,
) callconv(.c) ?*anyopaque;

pub const TsfgFreeFn = *const fn (
    user_data: ?*anyopaque,
    ptr: ?*anyopaque,
    size: usize,
    alignment: usize,
) callconv(.c) void;

pub const TsfgAllocatorDesc = extern struct {
    struct_size: u32 = @sizeOf(TsfgAllocatorDesc),
    reserved: u32 = 0,
    user_data: ?*anyopaque = null,
    alloc: ?TsfgAllocFn = null,
    realloc: ?TsfgReallocFn = null,
    free: ?TsfgFreeFn = null,
};

pub const TsfgParallelRangeFn = *const fn (
    task_ctx: ?*anyopaque,
    batch_index: u32,
    worker_slot: u32,
) callconv(.c) void;

pub const TsfgDispatchAndWaitFn = *const fn (
    host_user_data: ?*anyopaque,
    batch_count: u32,
    range_fn: TsfgParallelRangeFn,
    task_ctx: ?*anyopaque,
) callconv(.c) void;

pub const TsfgJobDispatcherDesc = extern struct {
    struct_size: u32 = @sizeOf(TsfgJobDispatcherDesc),
    max_worker_slots: u32 = 1,
    host_user_data: ?*anyopaque = null,
    dispatch_and_wait: ?TsfgDispatchAndWaitFn = null,
};

pub const TsfgBatchTaskFn = *const fn (
    user_ctx: ?*anyopaque,
    batch_index: u32,
    worker_slot: u32,
) callconv(.c) i32;

pub const TsfgEcsChunkView = extern struct {
    chunk_id: u64 = 0,
    row_count: u32 = 0,
    worker_slot: u32 = 0,
    comp_count: u32 = 0,
    reserved: u32 = 0,
    entities: ?[*]const values.ResourceHandle = null,
    comp_data: ?[*]const [*]u8 = null,
    comp_strides: ?[*]const usize = null,
    cmd_queue: ?*anyopaque = null,
};

pub const TsfgEcsChunkKernelFn = *const fn (
    engine: ?*anyopaque,
    chunk: *const TsfgEcsChunkView,
    user_ctx: ?*anyopaque,
) callconv(.c) i32;

pub const TSFG_GPU_BUFFER_READ: u32 = 0x01;
pub const TSFG_GPU_BUFFER_WRITE: u32 = 0x02;
pub const TSFG_GPU_BUFFER_UNIFORM: u32 = 0x04;

pub const TsfgVulkanQueueLockFn = *const fn (ctx: ?*anyopaque) callconv(.c) void;

pub const TsfgExternalVulkanDesc = extern struct {
    struct_size: u32 = @sizeOf(TsfgExternalVulkanDesc),
    queue_family_index: u32 = 0,
    vk_instance: ?*anyopaque = null,
    vk_physical_device: ?*anyopaque = null,
    vk_device: ?*anyopaque = null,
    vk_queue: ?*anyopaque = null,
    get_instance_proc_addr: ?*anyopaque = null,
    host_queue_lock_ctx: ?*anyopaque = null,
    lock_queue: ?TsfgVulkanQueueLockFn = null,
    unlock_queue: ?TsfgVulkanQueueLockFn = null,
};

pub const TsfgGpuExternalBufferBinding = extern struct {
    binding: u32 = 0,
    buffer_handle: u32 = 0,
    offset_bytes: u64 = 0,
    range_bytes: u64 = 0,
};

pub const TsfgGpuComputeDispatchDesc = extern struct {
    struct_size: u32 = @sizeOf(TsfgGpuComputeDispatchDesc),
    binding_count: u32 = 0,
    spirv_bytes: ?[*]const u8 = null,
    spirv_len: usize = 0,
    entry_point: ?[*:0]const u8 = null,
    bindings: ?[*]const TsfgGpuExternalBufferBinding = null,
    group_count_x: u32 = 1,
    group_count_y: u32 = 1,
    group_count_z: u32 = 1,
    push_constant_bytes: u32 = 0,
    push_constants: ?*const anyopaque = null,
    host_command_buffer: ?*anyopaque = null,
};

pub const TSFG_HOT_RELOAD_TIER_BYTECODE: u32 = 0;
pub const TSFG_HOT_RELOAD_TIER_NATIVE: u32 = 1;

pub const TSFG_HOT_RELOAD_OK: i32 = 0;
pub const TSFG_HOT_RELOAD_ERR_INVALID_ENG: i32 = -1;
pub const TSFG_HOT_RELOAD_ERR_INVALID_ARG: i32 = -2;
pub const TSFG_HOT_RELOAD_ERR_CONTRACT: i32 = -3;
pub const TSFG_HOT_RELOAD_ERR_OOM: i32 = -4;
pub const TSFG_HOT_RELOAD_ERR_VERIFY: i32 = -5;
pub const TSFG_HOT_RELOAD_ERR_STOPPED: i32 = -6;
pub const TSFG_HOT_RELOAD_ERR_BUSY: i32 = -7;
pub const TSFG_HOT_RELOAD_ERR_MIGRATION: i32 = -8;

pub const TsfgHotReloadFnEntry = extern struct {
    function_id: u32 = 0,
    patch_fn_idx: u32 = 0,
    code_version: u64 = 0,
    symbol_name: ?[*:0]const u8 = null,
    native_fn: ?TsfgHotNativeFn = null,
    signature_hash: ?[*:0]const u8 = null,
    effect_hash: ?[*:0]const u8 = null,
    capture_layout_hash: ?[*:0]const u8 = null,
    static_schema_hash: ?[*:0]const u8 = null,
};

pub const TsfgHotReloadBatchDesc = extern struct {
    struct_size: u32 = @sizeOf(TsfgHotReloadBatchDesc),
    tier: u32 = TSFG_HOT_RELOAD_TIER_BYTECODE,
    function_count: u32 = 0,
    module_count: u32 = 1,
    functions: ?[*]const TsfgHotReloadFnEntry = null,
    bytecode_ptr: ?[*]const u8 = null,
    bytecode_len: usize = 0,
    dll_path: ?[*:0]const u8 = null,
    dll_sha256: ?[*:0]const u8 = null,
    cell_map: ?[*]const u32 = null,
    cell_map_len: u32 = 0,
    reserved: u32 = 0,
    abi_hash: ?[*:0]const u8 = null,
    target_triple: ?[*:0]const u8 = null,
    tmeta_json_ptr: ?[*]const u8 = null,
    tmeta_json_len: usize = 0,
};

pub const TsfgHotReloadCommitStats = extern struct {
    struct_size: u32 = @sizeOf(TsfgHotReloadCommitStats),
    committed: u32 = 0,
    batch_id: u64 = 0,
    epoch_before: u64 = 0,
    epoch_after: u64 = 0,
    functions_committed: u32 = 0,
    modules_committed: u32 = 0,
    ecs_components_migrated: u32 = 0,
    reserved: u32 = 0,
    reclaimed_descriptors: u64 = 0,
    unloaded_dlls: u64 = 0,
    deferred_active: u64 = 0,
};

pub const TSFG_TPAK_MAGIC: u32 = 0x4B415054; // "TPAK"
pub const TSFG_TPAK_FORMAT_VERSION: u16 = 1;
pub const TSFG_TPAK_FLAG_HAS_BYTECODE: u16 = 0x0001;
pub const TSFG_TPAK_FLAG_HAS_METADATA: u16 = 0x0002;
pub const TSFG_TPAK_FLAG_HAS_NATIVE: u16 = 0x0004;
pub const TSFG_TPAK_PLATFORM_PC: u16 = 0x0100;
pub const TSFG_TPAK_PLATFORM_ANDROID: u16 = 0x0200;
pub const TSFG_TPAK_PLATFORM_IOS: u16 = 0x0400;
pub const TSFG_TPAK_PLATFORM_CONSOLE: u16 = 0x0800;
pub const TSFG_TPAK_NO_SLOT: u32 = 0xFFFF_FFFF;

pub const TSFG_TPAK_OK: i32 = 0;
pub const TSFG_TPAK_ERR_INVALID_ENG: i32 = -1;
pub const TSFG_TPAK_ERR_INVALID_ARG: i32 = -2;
pub const TSFG_TPAK_ERR_NO_PUBLIC_KEY: i32 = -3;
pub const TSFG_TPAK_ERR_FORMAT: i32 = -4;
pub const TSFG_TPAK_ERR_SIGNATURE: i32 = -5;
pub const TSFG_TPAK_ERR_BASE_HASH_MISMATCH: i32 = -6;
pub const TSFG_TPAK_ERR_DOWNGRADE: i32 = -7;
pub const TSFG_TPAK_ERR_DIGEST_MISMATCH: i32 = -8;
pub const TSFG_TPAK_ERR_VERIFY: i32 = -9;
pub const TSFG_TPAK_ERR_NOT_COLD_MOUNT: i32 = -10;
pub const TSFG_TPAK_ERR_WX_FORBIDDEN: i32 = -11;
pub const TSFG_TPAK_ERR_NO_ROLLBACK: i32 = -12;
pub const TSFG_TPAK_ERR_OOM: i32 = -13;
pub const TSFG_TPAK_ERR_ABI_VERSION: i32 = -14;
pub const TSFG_TPAK_ERR_SLOT_MISMATCH: i32 = -15;

pub const TsfgPatchRedirectEntry = extern struct {
    fn_id: u32 = 0,
    param_count: u32 = 0,
    sig_hash: u64 = 0,
    fn_name: ?[*:0]const u8 = null,
    original_fn_ptr: ?*anyopaque = null,
};

pub const TsfgTpakStatus = extern struct {
    struct_size: u32 = @sizeOf(TsfgTpakStatus),
    has_public_key: u32 = 0,
    has_active_tpak: u32 = 0,
    has_last_known_good: u32 = 0,
    active_epoch: u64 = 0,
    last_known_good_epoch: u64 = 0,
    active_entry_count: u32 = 0,
    active_redirect_slots: u32 = 0,
    mount_count: u32 = 0,
    rollback_count: u32 = 0,
    reject_count: u32 = 0,
    crash_sentinel_traps: u32 = 0,
    active_content_sha256: [32]u8 = @splat(0),
    pinned_base_build_hash: [32]u8 = @splat(0),
};

pub const TsfgStaticHotModuleBindV1 = extern struct {
    struct_size: u32 = @sizeOf(TsfgStaticHotModuleBindV1),
    reserved: u32 = 0,
    desc: ?*const TsfgHotModuleDesc = null,
    patch_redirect_table: ?[*]?*anyopaque = null,
    patch_redirect_descs: ?[*]const TsfgPatchRedirectEntry = null,
    patch_redirect_count: u32 = 0,
    companion_tbc_ptr: ?[*]const u8 = null,
    companion_tbc_len: usize = 0,
};

pub const TSFG_STATIC_HOT_MODULE_BIND_V1_SIZE: u32 = @sizeOf(TsfgStaticHotModuleBindV1);

pub const TsfgStaticHotModuleBind = extern struct {
    struct_size: u32 = @sizeOf(TsfgStaticHotModuleBind),
    reserved: u32 = 0,
    desc: ?*const TsfgHotModuleDesc = null,
    patch_redirect_table: ?[*]?*anyopaque = null,
    patch_redirect_descs: ?[*]const TsfgPatchRedirectEntry = null,
    patch_redirect_count: u32 = 0,
    companion_tbc_ptr: ?[*]const u8 = null,
    companion_tbc_len: usize = 0,
    module_name: ?[*:0]const u8 = null,
    aot_fn_count: u32 = 0,
    aot_fn_reserved: u32 = 0,
    aot_get_fn: ?*const fn (u32) callconv(.c) ?*anyopaque = null,
};

comptime {
    if (@sizeOf(usize) == 8) {
        if (@sizeOf(TsfgStaticHotModuleBindV1) != 56) @compileError("TsfgStaticHotModuleBindV1 size must be 56 bytes on 64-bit");
        if (@sizeOf(TsfgStaticHotModuleBind) != 80) @compileError("TsfgStaticHotModuleBind size must be 80 bytes on 64-bit");
        if (@alignOf(TsfgStaticHotModuleBind) != 8) @compileError("TsfgStaticHotModuleBind align must be 8 bytes on 64-bit");
        if (@offsetOf(TsfgStaticHotModuleBind, "struct_size") != 0) @compileError("TsfgStaticHotModuleBind.struct_size offset must be 0");
        if (@offsetOf(TsfgStaticHotModuleBind, "reserved") != 4) @compileError("TsfgStaticHotModuleBind.reserved offset must be 4");
        if (@offsetOf(TsfgStaticHotModuleBind, "desc") != 8) @compileError("TsfgStaticHotModuleBind.desc offset must be 8");
        if (@offsetOf(TsfgStaticHotModuleBind, "patch_redirect_table") != 16) @compileError("TsfgStaticHotModuleBind.patch_redirect_table offset must be 16");
        if (@offsetOf(TsfgStaticHotModuleBind, "patch_redirect_descs") != 24) @compileError("TsfgStaticHotModuleBind.patch_redirect_descs offset must be 24");
        if (@offsetOf(TsfgStaticHotModuleBind, "patch_redirect_count") != 32) @compileError("TsfgStaticHotModuleBind.patch_redirect_count offset must be 32");
        if (@offsetOf(TsfgStaticHotModuleBind, "companion_tbc_ptr") != 40) @compileError("TsfgStaticHotModuleBind.companion_tbc_ptr offset must be 40");
        if (@offsetOf(TsfgStaticHotModuleBind, "companion_tbc_len") != 48) @compileError("TsfgStaticHotModuleBind.companion_tbc_len offset must be 48");
        if (@offsetOf(TsfgStaticHotModuleBind, "module_name") != 56) @compileError("TsfgStaticHotModuleBind.module_name offset must be 56");
        if (@offsetOf(TsfgStaticHotModuleBind, "aot_fn_count") != 64) @compileError("TsfgStaticHotModuleBind.aot_fn_count offset must be 64");
        if (@offsetOf(TsfgStaticHotModuleBind, "aot_fn_reserved") != 68) @compileError("TsfgStaticHotModuleBind.aot_fn_reserved offset must be 68");
        if (@offsetOf(TsfgStaticHotModuleBind, "aot_get_fn") != 72) @compileError("TsfgStaticHotModuleBind.aot_get_fn offset must be 72");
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
        if (@sizeOf(TsfgAllocatorDesc) != 40) @compileError("TsfgAllocatorDesc size must be 40 bytes");
        if (@alignOf(TsfgAllocatorDesc) != 8) @compileError("TsfgAllocatorDesc align must be 8 bytes");
        if (@offsetOf(TsfgAllocatorDesc, "struct_size") != 0) @compileError("TsfgAllocatorDesc.struct_size offset must be 0");
        if (@offsetOf(TsfgAllocatorDesc, "reserved") != 4) @compileError("TsfgAllocatorDesc.reserved offset must be 4");
        if (@offsetOf(TsfgAllocatorDesc, "user_data") != 8) @compileError("TsfgAllocatorDesc.user_data offset must be 8");
        if (@offsetOf(TsfgAllocatorDesc, "alloc") != 16) @compileError("TsfgAllocatorDesc.alloc offset must be 16");
        if (@offsetOf(TsfgAllocatorDesc, "realloc") != 24) @compileError("TsfgAllocatorDesc.realloc offset must be 24");
        if (@offsetOf(TsfgAllocatorDesc, "free") != 32) @compileError("TsfgAllocatorDesc.free offset must be 32");
        if (@sizeOf(TsfgJobDispatcherDesc) != 24) @compileError("TsfgJobDispatcherDesc size must be 24 bytes");
        if (@alignOf(TsfgJobDispatcherDesc) != 8) @compileError("TsfgJobDispatcherDesc align must be 8 bytes");
        if (@offsetOf(TsfgJobDispatcherDesc, "struct_size") != 0) @compileError("TsfgJobDispatcherDesc.struct_size offset must be 0");
        if (@offsetOf(TsfgJobDispatcherDesc, "max_worker_slots") != 4) @compileError("TsfgJobDispatcherDesc.max_worker_slots offset must be 4");
        if (@offsetOf(TsfgJobDispatcherDesc, "host_user_data") != 8) @compileError("TsfgJobDispatcherDesc.host_user_data offset must be 8");
        if (@offsetOf(TsfgJobDispatcherDesc, "dispatch_and_wait") != 16) @compileError("TsfgJobDispatcherDesc.dispatch_and_wait offset must be 16");
        if (@sizeOf(TsfgEcsChunkView) != 56) @compileError("TsfgEcsChunkView size must be 56 bytes");
        if (@alignOf(TsfgEcsChunkView) != 8) @compileError("TsfgEcsChunkView align must be 8 bytes");
        if (@offsetOf(TsfgEcsChunkView, "chunk_id") != 0) @compileError("TsfgEcsChunkView.chunk_id offset must be 0");
        if (@offsetOf(TsfgEcsChunkView, "row_count") != 8) @compileError("TsfgEcsChunkView.row_count offset must be 8");
        if (@offsetOf(TsfgEcsChunkView, "worker_slot") != 12) @compileError("TsfgEcsChunkView.worker_slot offset must be 12");
        if (@offsetOf(TsfgEcsChunkView, "comp_count") != 16) @compileError("TsfgEcsChunkView.comp_count offset must be 16");
        if (@offsetOf(TsfgEcsChunkView, "reserved") != 20) @compileError("TsfgEcsChunkView.reserved offset must be 20");
        if (@offsetOf(TsfgEcsChunkView, "entities") != 24) @compileError("TsfgEcsChunkView.entities offset must be 24");
        if (@offsetOf(TsfgEcsChunkView, "comp_data") != 32) @compileError("TsfgEcsChunkView.comp_data offset must be 32");
        if (@offsetOf(TsfgEcsChunkView, "comp_strides") != 40) @compileError("TsfgEcsChunkView.comp_strides offset must be 40");
        if (@offsetOf(TsfgEcsChunkView, "cmd_queue") != 48) @compileError("TsfgEcsChunkView.cmd_queue offset must be 48");
        if (@sizeOf(TsfgExternalVulkanDesc) != 72) @compileError("TsfgExternalVulkanDesc size must be 72 bytes");
        if (@alignOf(TsfgExternalVulkanDesc) != 8) @compileError("TsfgExternalVulkanDesc align must be 8 bytes");
        if (@offsetOf(TsfgExternalVulkanDesc, "struct_size") != 0) @compileError("TsfgExternalVulkanDesc.struct_size offset must be 0");
        if (@offsetOf(TsfgExternalVulkanDesc, "queue_family_index") != 4) @compileError("TsfgExternalVulkanDesc.queue_family_index offset must be 4");
        if (@offsetOf(TsfgExternalVulkanDesc, "vk_instance") != 8) @compileError("TsfgExternalVulkanDesc.vk_instance offset must be 8");
        if (@offsetOf(TsfgExternalVulkanDesc, "vk_physical_device") != 16) @compileError("TsfgExternalVulkanDesc.vk_physical_device offset must be 16");
        if (@offsetOf(TsfgExternalVulkanDesc, "vk_device") != 24) @compileError("TsfgExternalVulkanDesc.vk_device offset must be 24");
        if (@offsetOf(TsfgExternalVulkanDesc, "vk_queue") != 32) @compileError("TsfgExternalVulkanDesc.vk_queue offset must be 32");
        if (@offsetOf(TsfgExternalVulkanDesc, "get_instance_proc_addr") != 40) @compileError("TsfgExternalVulkanDesc.get_instance_proc_addr offset must be 40");
        if (@offsetOf(TsfgExternalVulkanDesc, "host_queue_lock_ctx") != 48) @compileError("TsfgExternalVulkanDesc.host_queue_lock_ctx offset must be 48");
        if (@offsetOf(TsfgExternalVulkanDesc, "lock_queue") != 56) @compileError("TsfgExternalVulkanDesc.lock_queue offset must be 56");
        if (@offsetOf(TsfgExternalVulkanDesc, "unlock_queue") != 64) @compileError("TsfgExternalVulkanDesc.unlock_queue offset must be 64");
        if (@sizeOf(TsfgGpuExternalBufferBinding) != 24) @compileError("TsfgGpuExternalBufferBinding size must be 24 bytes");
        if (@alignOf(TsfgGpuExternalBufferBinding) != 8) @compileError("TsfgGpuExternalBufferBinding align must be 8 bytes");
        if (@offsetOf(TsfgGpuExternalBufferBinding, "binding") != 0) @compileError("TsfgGpuExternalBufferBinding.binding offset must be 0");
        if (@offsetOf(TsfgGpuExternalBufferBinding, "buffer_handle") != 4) @compileError("TsfgGpuExternalBufferBinding.buffer_handle offset must be 4");
        if (@offsetOf(TsfgGpuExternalBufferBinding, "offset_bytes") != 8) @compileError("TsfgGpuExternalBufferBinding.offset_bytes offset must be 8");
        if (@offsetOf(TsfgGpuExternalBufferBinding, "range_bytes") != 16) @compileError("TsfgGpuExternalBufferBinding.range_bytes offset must be 16");
        if (@sizeOf(TsfgGpuComputeDispatchDesc) != 72) @compileError("TsfgGpuComputeDispatchDesc size must be 72 bytes");
        if (@alignOf(TsfgGpuComputeDispatchDesc) != 8) @compileError("TsfgGpuComputeDispatchDesc align must be 8 bytes");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "struct_size") != 0) @compileError("TsfgGpuComputeDispatchDesc.struct_size offset must be 0");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "binding_count") != 4) @compileError("TsfgGpuComputeDispatchDesc.binding_count offset must be 4");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "spirv_bytes") != 8) @compileError("TsfgGpuComputeDispatchDesc.spirv_bytes offset must be 8");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "spirv_len") != 16) @compileError("TsfgGpuComputeDispatchDesc.spirv_len offset must be 16");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "entry_point") != 24) @compileError("TsfgGpuComputeDispatchDesc.entry_point offset must be 24");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "bindings") != 32) @compileError("TsfgGpuComputeDispatchDesc.bindings offset must be 32");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "group_count_x") != 40) @compileError("TsfgGpuComputeDispatchDesc.group_count_x offset must be 40");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "group_count_y") != 44) @compileError("TsfgGpuComputeDispatchDesc.group_count_y offset must be 44");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "group_count_z") != 48) @compileError("TsfgGpuComputeDispatchDesc.group_count_z offset must be 48");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "push_constant_bytes") != 52) @compileError("TsfgGpuComputeDispatchDesc.push_constant_bytes offset must be 52");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "push_constants") != 56) @compileError("TsfgGpuComputeDispatchDesc.push_constants offset must be 56");
        if (@offsetOf(TsfgGpuComputeDispatchDesc, "host_command_buffer") != 64) @compileError("TsfgGpuComputeDispatchDesc.host_command_buffer offset must be 64");
        if (@sizeOf(TsfgHotReloadFnEntry) != 64) @compileError("TsfgHotReloadFnEntry size must be 64 bytes");
        if (@alignOf(TsfgHotReloadFnEntry) != 8) @compileError("TsfgHotReloadFnEntry align must be 8 bytes");
        if (@offsetOf(TsfgHotReloadFnEntry, "function_id") != 0) @compileError("TsfgHotReloadFnEntry.function_id offset must be 0");
        if (@offsetOf(TsfgHotReloadFnEntry, "patch_fn_idx") != 4) @compileError("TsfgHotReloadFnEntry.patch_fn_idx offset must be 4");
        if (@offsetOf(TsfgHotReloadFnEntry, "code_version") != 8) @compileError("TsfgHotReloadFnEntry.code_version offset must be 8");
        if (@offsetOf(TsfgHotReloadFnEntry, "symbol_name") != 16) @compileError("TsfgHotReloadFnEntry.symbol_name offset must be 16");
        if (@offsetOf(TsfgHotReloadFnEntry, "native_fn") != 24) @compileError("TsfgHotReloadFnEntry.native_fn offset must be 24");
        if (@offsetOf(TsfgHotReloadFnEntry, "signature_hash") != 32) @compileError("TsfgHotReloadFnEntry.signature_hash offset must be 32");
        if (@offsetOf(TsfgHotReloadFnEntry, "effect_hash") != 40) @compileError("TsfgHotReloadFnEntry.effect_hash offset must be 40");
        if (@offsetOf(TsfgHotReloadFnEntry, "capture_layout_hash") != 48) @compileError("TsfgHotReloadFnEntry.capture_layout_hash offset must be 48");
        if (@offsetOf(TsfgHotReloadFnEntry, "static_schema_hash") != 56) @compileError("TsfgHotReloadFnEntry.static_schema_hash offset must be 56");
        if (@sizeOf(TsfgHotReloadBatchDesc) != 104) @compileError("TsfgHotReloadBatchDesc size must be 104 bytes");
        if (@alignOf(TsfgHotReloadBatchDesc) != 8) @compileError("TsfgHotReloadBatchDesc align must be 8 bytes");
        if (@offsetOf(TsfgHotReloadBatchDesc, "struct_size") != 0) @compileError("TsfgHotReloadBatchDesc.struct_size offset must be 0");
        if (@offsetOf(TsfgHotReloadBatchDesc, "tier") != 4) @compileError("TsfgHotReloadBatchDesc.tier offset must be 4");
        if (@offsetOf(TsfgHotReloadBatchDesc, "function_count") != 8) @compileError("TsfgHotReloadBatchDesc.function_count offset must be 8");
        if (@offsetOf(TsfgHotReloadBatchDesc, "module_count") != 12) @compileError("TsfgHotReloadBatchDesc.module_count offset must be 12");
        if (@offsetOf(TsfgHotReloadBatchDesc, "functions") != 16) @compileError("TsfgHotReloadBatchDesc.functions offset must be 16");
        if (@offsetOf(TsfgHotReloadBatchDesc, "bytecode_ptr") != 24) @compileError("TsfgHotReloadBatchDesc.bytecode_ptr offset must be 24");
        if (@offsetOf(TsfgHotReloadBatchDesc, "bytecode_len") != 32) @compileError("TsfgHotReloadBatchDesc.bytecode_len offset must be 32");
        if (@offsetOf(TsfgHotReloadBatchDesc, "dll_path") != 40) @compileError("TsfgHotReloadBatchDesc.dll_path offset must be 40");
        if (@offsetOf(TsfgHotReloadBatchDesc, "dll_sha256") != 48) @compileError("TsfgHotReloadBatchDesc.dll_sha256 offset must be 48");
        if (@offsetOf(TsfgHotReloadBatchDesc, "cell_map") != 56) @compileError("TsfgHotReloadBatchDesc.cell_map offset must be 56");
        if (@offsetOf(TsfgHotReloadBatchDesc, "cell_map_len") != 64) @compileError("TsfgHotReloadBatchDesc.cell_map_len offset must be 64");
        if (@offsetOf(TsfgHotReloadBatchDesc, "reserved") != 68) @compileError("TsfgHotReloadBatchDesc.reserved offset must be 68");
        if (@offsetOf(TsfgHotReloadBatchDesc, "abi_hash") != 72) @compileError("TsfgHotReloadBatchDesc.abi_hash offset must be 72");
        if (@offsetOf(TsfgHotReloadBatchDesc, "target_triple") != 80) @compileError("TsfgHotReloadBatchDesc.target_triple offset must be 80");
        if (@offsetOf(TsfgHotReloadBatchDesc, "tmeta_json_ptr") != 88) @compileError("TsfgHotReloadBatchDesc.tmeta_json_ptr offset must be 88");
        if (@offsetOf(TsfgHotReloadBatchDesc, "tmeta_json_len") != 96) @compileError("TsfgHotReloadBatchDesc.tmeta_json_len offset must be 96");
        if (@sizeOf(TsfgHotReloadCommitStats) != 72) @compileError("TsfgHotReloadCommitStats size must be 72 bytes");
        if (@alignOf(TsfgHotReloadCommitStats) != 8) @compileError("TsfgHotReloadCommitStats align must be 8 bytes");
        if (@offsetOf(TsfgHotReloadCommitStats, "struct_size") != 0) @compileError("TsfgHotReloadCommitStats.struct_size offset must be 0");
        if (@offsetOf(TsfgHotReloadCommitStats, "committed") != 4) @compileError("TsfgHotReloadCommitStats.committed offset must be 4");
        if (@offsetOf(TsfgHotReloadCommitStats, "batch_id") != 8) @compileError("TsfgHotReloadCommitStats.batch_id offset must be 8");
        if (@offsetOf(TsfgHotReloadCommitStats, "epoch_before") != 16) @compileError("TsfgHotReloadCommitStats.epoch_before offset must be 16");
        if (@offsetOf(TsfgHotReloadCommitStats, "epoch_after") != 24) @compileError("TsfgHotReloadCommitStats.epoch_after offset must be 24");
        if (@offsetOf(TsfgHotReloadCommitStats, "functions_committed") != 32) @compileError("TsfgHotReloadCommitStats.functions_committed offset must be 32");
        if (@offsetOf(TsfgHotReloadCommitStats, "modules_committed") != 36) @compileError("TsfgHotReloadCommitStats.modules_committed offset must be 36");
        if (@offsetOf(TsfgHotReloadCommitStats, "ecs_components_migrated") != 40) @compileError("TsfgHotReloadCommitStats.ecs_components_migrated offset must be 40");
        if (@offsetOf(TsfgHotReloadCommitStats, "reserved") != 44) @compileError("TsfgHotReloadCommitStats.reserved offset must be 44");
        if (@offsetOf(TsfgHotReloadCommitStats, "reclaimed_descriptors") != 48) @compileError("TsfgHotReloadCommitStats.reclaimed_descriptors offset must be 48");
        if (@offsetOf(TsfgHotReloadCommitStats, "unloaded_dlls") != 56) @compileError("TsfgHotReloadCommitStats.unloaded_dlls offset must be 56");
        if (@offsetOf(TsfgHotReloadCommitStats, "deferred_active") != 64) @compileError("TsfgHotReloadCommitStats.deferred_active offset must be 64");
        if (@sizeOf(TsfgPatchRedirectEntry) != 32) @compileError("TsfgPatchRedirectEntry size must be 32 bytes");
        if (@alignOf(TsfgPatchRedirectEntry) != 8) @compileError("TsfgPatchRedirectEntry align must be 8 bytes");
        if (@offsetOf(TsfgPatchRedirectEntry, "fn_id") != 0) @compileError("TsfgPatchRedirectEntry.fn_id offset must be 0");
        if (@offsetOf(TsfgPatchRedirectEntry, "param_count") != 4) @compileError("TsfgPatchRedirectEntry.param_count offset must be 4");
        if (@offsetOf(TsfgPatchRedirectEntry, "sig_hash") != 8) @compileError("TsfgPatchRedirectEntry.sig_hash offset must be 8");
        if (@offsetOf(TsfgPatchRedirectEntry, "fn_name") != 16) @compileError("TsfgPatchRedirectEntry.fn_name offset must be 16");
        if (@offsetOf(TsfgPatchRedirectEntry, "original_fn_ptr") != 24) @compileError("TsfgPatchRedirectEntry.original_fn_ptr offset must be 24");
        if (@sizeOf(TsfgTpakStatus) != 120) @compileError("TsfgTpakStatus size must be 120 bytes");
        if (@alignOf(TsfgTpakStatus) != 8) @compileError("TsfgTpakStatus align must be 8 bytes");
        if (@offsetOf(TsfgTpakStatus, "struct_size") != 0) @compileError("TsfgTpakStatus.struct_size offset must be 0");
        if (@offsetOf(TsfgTpakStatus, "has_public_key") != 4) @compileError("TsfgTpakStatus.has_public_key offset must be 4");
        if (@offsetOf(TsfgTpakStatus, "has_active_tpak") != 8) @compileError("TsfgTpakStatus.has_active_tpak offset must be 8");
        if (@offsetOf(TsfgTpakStatus, "has_last_known_good") != 12) @compileError("TsfgTpakStatus.has_last_known_good offset must be 12");
        if (@offsetOf(TsfgTpakStatus, "active_epoch") != 16) @compileError("TsfgTpakStatus.active_epoch offset must be 16");
        if (@offsetOf(TsfgTpakStatus, "last_known_good_epoch") != 24) @compileError("TsfgTpakStatus.last_known_good_epoch offset must be 24");
        if (@offsetOf(TsfgTpakStatus, "active_entry_count") != 32) @compileError("TsfgTpakStatus.active_entry_count offset must be 32");
        if (@offsetOf(TsfgTpakStatus, "active_redirect_slots") != 36) @compileError("TsfgTpakStatus.active_redirect_slots offset must be 36");
        if (@offsetOf(TsfgTpakStatus, "mount_count") != 40) @compileError("TsfgTpakStatus.mount_count offset must be 40");
        if (@offsetOf(TsfgTpakStatus, "rollback_count") != 44) @compileError("TsfgTpakStatus.rollback_count offset must be 44");
        if (@offsetOf(TsfgTpakStatus, "reject_count") != 48) @compileError("TsfgTpakStatus.reject_count offset must be 48");
        if (@offsetOf(TsfgTpakStatus, "crash_sentinel_traps") != 52) @compileError("TsfgTpakStatus.crash_sentinel_traps offset must be 52");
        if (@offsetOf(TsfgTpakStatus, "active_content_sha256") != 56) @compileError("TsfgTpakStatus.active_content_sha256 offset must be 56");
        if (@offsetOf(TsfgTpakStatus, "pinned_base_build_hash") != 88) @compileError("TsfgTpakStatus.pinned_base_build_hash offset must be 88");
    } else if (@sizeOf(usize) == 4) {
        if (@sizeOf(TsfgHotExportEntry) != 8) @compileError("TsfgHotExportEntry size must be 8 bytes on wasm32");
        if (@alignOf(TsfgHotExportEntry) != 4) @compileError("TsfgHotExportEntry align must be 4 bytes on wasm32");
        if (@offsetOf(TsfgHotExportEntry, "name") != 0) @compileError("TsfgHotExportEntry.name offset must be 0 on wasm32");
        if (@offsetOf(TsfgHotExportEntry, "fn_ptr") != 4) @compileError("TsfgHotExportEntry.fn_ptr offset must be 4 on wasm32");
        if (@sizeOf(TsfgHotModuleDesc) != 24) @compileError("TsfgHotModuleDesc size must be 24 bytes on wasm32");
        if (@alignOf(TsfgHotModuleDesc) != 4) @compileError("TsfgHotModuleDesc align must be 4 bytes on wasm32");
        if (@offsetOf(TsfgHotModuleDesc, "exports") != 16) @compileError("TsfgHotModuleDesc.exports offset must be 16 on wasm32");
        if (@offsetOf(TsfgHotModuleDesc, "init_fns") != 20) @compileError("TsfgHotModuleDesc.init_fns offset must be 20 on wasm32");
        if (@sizeOf(TsfgStackFrame) != 24) @compileError("TsfgStackFrame size must be 24 bytes on wasm32");
        if (@alignOf(TsfgStackFrame) != 4) @compileError("TsfgStackFrame align must be 4 bytes on wasm32");
        if (@offsetOf(TsfgStackFrame, "function_name") != 0) @compileError("TsfgStackFrame.function_name offset must be 0 on wasm32");
        if (@offsetOf(TsfgStackFrame, "file") != 4) @compileError("TsfgStackFrame.file offset must be 4 on wasm32");
        if (@offsetOf(TsfgStackFrame, "line") != 8) @compileError("TsfgStackFrame.line offset must be 8 on wasm32");
        if (@offsetOf(TsfgStackFrame, "column") != 12) @compileError("TsfgStackFrame.column offset must be 12 on wasm32");
        if (@offsetOf(TsfgStackFrame, "pc") != 16) @compileError("TsfgStackFrame.pc offset must be 16 on wasm32");
        if (@sizeOf(TsfgTrapInfo) != 484) @compileError("TsfgTrapInfo size must be 484 bytes on wasm32");
        if (@alignOf(TsfgTrapInfo) != 4) @compileError("TsfgTrapInfo align must be 4 bytes on wasm32");
        if (@offsetOf(TsfgTrapInfo, "trap_name") != 16) @compileError("TsfgTrapInfo.trap_name offset must be 16 on wasm32");
        if (@offsetOf(TsfgTrapInfo, "function_name") != 20) @compileError("TsfgTrapInfo.function_name offset must be 20 on wasm32");
        if (@offsetOf(TsfgTrapInfo, "message") != 24) @compileError("TsfgTrapInfo.message offset must be 24 on wasm32");
        if (@offsetOf(TsfgTrapInfo, "file") != 280) @compileError("TsfgTrapInfo.file offset must be 280 on wasm32");
        if (@offsetOf(TsfgTrapInfo, "frame_count") != 284) @compileError("TsfgTrapInfo.frame_count offset must be 284 on wasm32");
        if (@offsetOf(TsfgTrapInfo, "frames") != 292) @compileError("TsfgTrapInfo.frames offset must be 292 on wasm32");
        if (@sizeOf(TsfgEngineStats) != 48) @compileError("TsfgEngineStats size must be 48 bytes on wasm32");
        if (@alignOf(TsfgEngineStats) != 8) @compileError("TsfgEngineStats align must be 8 bytes on wasm32");
        if (@offsetOf(TsfgEngineStats, "gc_alloc_count") != 0) @compileError("TsfgEngineStats.gc_alloc_count offset must be 0 on wasm32");
        if (@offsetOf(TsfgEngineStats, "total_fuel_consumed") != 40) @compileError("TsfgEngineStats.total_fuel_consumed offset must be 40 on wasm32");
        if (@sizeOf(TsfgAllocatorDesc) != 24) @compileError("TsfgAllocatorDesc size must be 24 bytes on wasm32");
        if (@alignOf(TsfgAllocatorDesc) != 4) @compileError("TsfgAllocatorDesc align must be 4 bytes on wasm32");
        if (@sizeOf(TsfgJobDispatcherDesc) != 16) @compileError("TsfgJobDispatcherDesc size must be 16 bytes on wasm32");
        if (@alignOf(TsfgJobDispatcherDesc) != 4) @compileError("TsfgJobDispatcherDesc align must be 4 bytes on wasm32");
        if (@sizeOf(TsfgEcsChunkView) != 40) @compileError("TsfgEcsChunkView size must be 40 bytes on wasm32");
        if (@alignOf(TsfgEcsChunkView) != 8) @compileError("TsfgEcsChunkView align must be 8 bytes on wasm32");
        if (@offsetOf(TsfgEcsChunkView, "entities") != 24) @compileError("TsfgEcsChunkView.entities offset must be 24 on wasm32");
        if (@offsetOf(TsfgEcsChunkView, "comp_data") != 28) @compileError("TsfgEcsChunkView.comp_data offset must be 28 on wasm32");
        if (@offsetOf(TsfgEcsChunkView, "comp_strides") != 32) @compileError("TsfgEcsChunkView.comp_strides offset must be 32 on wasm32");
        if (@offsetOf(TsfgEcsChunkView, "cmd_queue") != 36) @compileError("TsfgEcsChunkView.cmd_queue offset must be 36 on wasm32");
        if (@sizeOf(TsfgExternalVulkanDesc) != 40) @compileError("TsfgExternalVulkanDesc size must be 40 bytes on wasm32");
        if (@alignOf(TsfgExternalVulkanDesc) != 4) @compileError("TsfgExternalVulkanDesc align must be 4 bytes on wasm32");
        if (@sizeOf(TsfgGpuExternalBufferBinding) != 24) @compileError("TsfgGpuExternalBufferBinding size must be 24 bytes on wasm32");
        if (@alignOf(TsfgGpuExternalBufferBinding) != 8) @compileError("TsfgGpuExternalBufferBinding align must be 8 bytes on wasm32");
        if (@sizeOf(TsfgGpuComputeDispatchDesc) != 48) @compileError("TsfgGpuComputeDispatchDesc size must be 48 bytes on wasm32");
        if (@alignOf(TsfgGpuComputeDispatchDesc) != 4) @compileError("TsfgGpuComputeDispatchDesc align must be 4 bytes on wasm32");
        if (@sizeOf(TsfgHotReloadFnEntry) != 40) @compileError("TsfgHotReloadFnEntry size must be 40 bytes on wasm32");
        if (@alignOf(TsfgHotReloadFnEntry) != 8) @compileError("TsfgHotReloadFnEntry align must be 8 bytes on wasm32");
        if (@sizeOf(TsfgHotReloadBatchDesc) != 64) @compileError("TsfgHotReloadBatchDesc size must be 64 bytes on wasm32");
        if (@alignOf(TsfgHotReloadBatchDesc) != 4) @compileError("TsfgHotReloadBatchDesc align must be 4 bytes on wasm32");
        if (@sizeOf(TsfgHotReloadCommitStats) != 72) @compileError("TsfgHotReloadCommitStats size must be 72 bytes on wasm32");
        if (@alignOf(TsfgHotReloadCommitStats) != 8) @compileError("TsfgHotReloadCommitStats align must be 8 bytes on wasm32");
        if (@sizeOf(TsfgPatchRedirectEntry) != 24) @compileError("TsfgPatchRedirectEntry size must be 24 bytes on wasm32");
        if (@alignOf(TsfgPatchRedirectEntry) != 8) @compileError("TsfgPatchRedirectEntry align must be 8 bytes on wasm32");
        if (@sizeOf(TsfgTpakStatus) != 120) @compileError("TsfgTpakStatus size must be 120 bytes on wasm32");
        if (@alignOf(TsfgTpakStatus) != 8) @compileError("TsfgTpakStatus align must be 8 bytes on wasm32");
        if (@sizeOf(TsfgStaticHotModuleBindV1) != 32) @compileError("TsfgStaticHotModuleBindV1 size must be 32 bytes on wasm32");
        if (@sizeOf(TsfgStaticHotModuleBind) != 48) @compileError("TsfgStaticHotModuleBind size must be 48 bytes on wasm32");
        if (@alignOf(TsfgStaticHotModuleBind) != 4) @compileError("TsfgStaticHotModuleBind align must be 4 bytes on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "struct_size") != 0) @compileError("TsfgStaticHotModuleBind.struct_size offset must be 0 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "reserved") != 4) @compileError("TsfgStaticHotModuleBind.reserved offset must be 4 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "desc") != 8) @compileError("TsfgStaticHotModuleBind.desc offset must be 8 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "patch_redirect_table") != 12) @compileError("TsfgStaticHotModuleBind.patch_redirect_table offset must be 12 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "patch_redirect_descs") != 16) @compileError("TsfgStaticHotModuleBind.patch_redirect_descs offset must be 16 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "patch_redirect_count") != 20) @compileError("TsfgStaticHotModuleBind.patch_redirect_count offset must be 20 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "companion_tbc_ptr") != 24) @compileError("TsfgStaticHotModuleBind.companion_tbc_ptr offset must be 24 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "companion_tbc_len") != 28) @compileError("TsfgStaticHotModuleBind.companion_tbc_len offset must be 28 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "module_name") != 32) @compileError("TsfgStaticHotModuleBind.module_name offset must be 32 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "aot_fn_count") != 36) @compileError("TsfgStaticHotModuleBind.aot_fn_count offset must be 36 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "aot_fn_reserved") != 40) @compileError("TsfgStaticHotModuleBind.aot_fn_reserved offset must be 40 on wasm32");
        if (@offsetOf(TsfgStaticHotModuleBind, "aot_get_fn") != 44) @compileError("TsfgStaticHotModuleBind.aot_get_fn offset must be 44 on wasm32");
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
    alloc_packed_array: *const fn (?*anyopaque, u32, u32) callconv(.c) ?*anyopaque,
};

// ============================================================================
// 5. ABI Exception Isolation & Boundary Result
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

// ============================================================================
// 6. Wave P4-4A: Pure-C 7-Function Zero-Embedded-RHI Compute Backend Delegate
// ============================================================================
pub const TSFG_GPU_BACKEND_UNKNOWN: u32 = 0;
pub const TSFG_GPU_BACKEND_VULKAN: u32 = 1;
pub const TSFG_GPU_BACKEND_D3D12: u32 = 2;
pub const TSFG_GPU_BACKEND_METAL: u32 = 3;
pub const TSFG_GPU_BACKEND_WEBGPU: u32 = 4;
pub const TSFG_GPU_BACKEND_GODOT_RD: u32 = 5;
pub const TSFG_GPU_BACKEND_MOCK: u32 = 6;

pub const TSFG_GPU_TARGET_SPIRV: u32 = 0;
pub const TSFG_GPU_TARGET_DXIL: u32 = 1;
pub const TSFG_GPU_TARGET_HLSL: u32 = 2;
pub const TSFG_GPU_TARGET_MSL: u32 = 3;
pub const TSFG_GPU_TARGET_WGSL: u32 = 4;

pub const TSFG_GPU_BUF_STORAGE: u32 = 0x01;
pub const TSFG_GPU_BUF_UNIFORM: u32 = 0x02;
pub const TSFG_GPU_BUF_INDIRECT: u32 = 0x04;
pub const TSFG_GPU_BUF_READBACK: u32 = 0x08;
pub const TSFG_GPU_BUF_UPLOAD: u32 = 0x10;

pub const TSFG_GPU_BARRIER_COMPUTE_TO_COMPUTE: u32 = 0x01;
pub const TSFG_GPU_BARRIER_COMPUTE_TO_INDIRECT: u32 = 0x02;
pub const TSFG_GPU_BARRIER_TRANSFER_TO_COMPUTE: u32 = 0x04;
pub const TSFG_GPU_BARRIER_COMPUTE_TO_TRANSFER: u32 = 0x08;

pub const TSFG_GPU_CAP_BINDLESS_BUFFERS: u32 = 0x01;
pub const TSFG_GPU_CAP_BINDLESS_TEXTURES: u32 = 0x02;
pub const TSFG_GPU_CAP_DISPATCH_INDIRECT: u32 = 0x04;
pub const TSFG_GPU_CAP_SUBGROUPS: u32 = 0x08;
pub const TSFG_GPU_CAP_FLOAT16: u32 = 0x10;

pub const TsfgGpuPipelineDesc = extern struct {
    struct_size: u32 = @sizeOf(TsfgGpuPipelineDesc),
    target_format: u32 = TSFG_GPU_TARGET_SPIRV,
    workgroup_size: [3]u32 = .{ 64, 1, 1 },
    push_constant_bytes: u32 = 0,
    binding_count: u32 = 0,
    flags: u32 = 0,
    entry_name: ?[*:0]const u8 = null,
    code_ptr: ?*const anyopaque = null,
    code_len: usize = 0,
};

pub const TsfgGpuBindingEntry = extern struct {
    binding: u32 = 0,
    kind: u32 = 0,
    access: u32 = 0,
    is_bindless: u32 = 0,
    buffer_handle: u64 = 0,
    offset: usize = 0,
    size: usize = 0,
};

pub const TsfgGpuBindGroupDesc = extern struct {
    struct_size: u32 = @sizeOf(TsfgGpuBindGroupDesc),
    binding_count: u32 = 0,
    push_constants_len: u32 = 0,
    reserved: u32 = 0,
    entries: ?[*]const TsfgGpuBindingEntry = null,
    push_constants_ptr: ?*const anyopaque = null,
};

pub const TsfgGpuCreatePipelineFn = *const fn (?*anyopaque, *const TsfgGpuPipelineDesc, *u64) callconv(.c) i32;
pub const TsfgGpuEnsureBufferFn = *const fn (?*anyopaque, u64, usize, u32, *u64) callconv(.c) i32;
pub const TsfgGpuUploadSliceFn = *const fn (?*anyopaque, ?*anyopaque, u64, usize, ?*const anyopaque, usize) callconv(.c) i32;
pub const TsfgGpuDispatch3DFn = *const fn (?*anyopaque, ?*anyopaque, u64, ?*const TsfgGpuBindGroupDesc, u32, u32, u32) callconv(.c) i32;
pub const TsfgGpuDispatchIndirectFn = *const fn (?*anyopaque, ?*anyopaque, u64, ?*const TsfgGpuBindGroupDesc, u64, usize) callconv(.c) i32;
pub const TsfgGpuMemoryBarrierFn = *const fn (?*anyopaque, ?*anyopaque, u32) callconv(.c) i32;
pub const TsfgGpuReadbackSliceFn = *const fn (?*anyopaque, ?*anyopaque, u64, usize, ?*anyopaque, usize) callconv(.c) i32;

pub const TsfgComputeBackendDesc = extern struct {
    struct_size: u32 = @sizeOf(TsfgComputeBackendDesc),
    backend_kind: u32 = TSFG_GPU_BACKEND_UNKNOWN,
    flags: u32 = 0,
    reserved: u32 = 0,
    user_ctx: ?*anyopaque = null,
    create_pipeline: ?TsfgGpuCreatePipelineFn = null,
    ensure_buffer: ?TsfgGpuEnsureBufferFn = null,
    upload_slice: ?TsfgGpuUploadSliceFn = null,
    dispatch_3d: ?TsfgGpuDispatch3DFn = null,
    dispatch_indirect: ?TsfgGpuDispatchIndirectFn = null,
    memory_barrier: ?TsfgGpuMemoryBarrierFn = null,
    readback_slice: ?TsfgGpuReadbackSliceFn = null,
};
