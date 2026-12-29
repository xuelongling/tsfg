// SPDX-License-Identifier: MIT
//! R06 Incremental Generational Tracing GC facade with:
//!   - Bump-pointer young-generation nursery arena & single-block contiguous `GcObject` layout (`gc/nursery.zig`)
//!   - Moving young generation (copying To-Space evacuation; physical addresses genuinely relocate)
//!   - Non-moving old generation (promoted objects remain pinned at stable single-block addresses)
//!   - Old->Young write barrier + Remembered Set + incremental tri-color major marking (`gc/major-mark.zig`)
//!   - Explicit Interpreter Root Frames, Owned AOT StackMaps, Chained Shadow Frames, LinearShadowStack,
//!     and Multi-Threaded STW SafepointCoordinator (`gc/stackmap-roots.zig`)
const std = @import("std");
const proto = @import("protocols.zig");
const profiler = @import("tsfg-profiler.zig");

pub const nursery_mod = @import("gc/nursery.zig");
pub const major_mark = @import("gc/major-mark.zig");
pub const stackmap_roots = @import("gc/stackmap-roots.zig");

pub const Generation = enum(u8) {
    young = 0,
    old = 1,
};

pub const MarkColor = enum(u8) {
    white = 0,
    gray = 1,
    black = 2,
};

pub const GcError = error{
    OutOfMemory,
    InvalidObject,
    InvalidEdge,
    InvalidRoot,
    InvalidStackMap,
};

pub const ObjectKind = enum(u8) {
    class_instance = 0,
    closure_env = 1,
    array_backing = 2,
    string_obj = 3,
    closure_obj = 4,
    map_obj = 5,
    set_obj = 6,
    value_box = 7,
    span_obj = 8,
};

pub const AllocMode = enum(u8) {
    /// Header & initial interior payload slices reside inside a bump-pointer `NurseryChunk`.
    nursery = 0,
    /// Header & initial interior payload slices reside inside a single contiguous heap block.
    single_block = 1,
};

pub const DETACHED_SCALARS: u8 = 1 << 0;
pub const DETACHED_EDGES: u8 = 1 << 1;
pub const DETACHED_BYTES: u8 = 1 << 2;

/// Bit 63 of word 0 (`id` / `id_and_flag`) distinguishes 16-byte `CompactObj16` instances
/// from full 112-byte `GcObject` headers in O(1) while preserving a unique 64-bit identity at offset 0.
pub const COMPACT_OBJ_BIT: u64 = @as(u64, 1) << 63;
pub const COMPACT8_OBJ_BIT: u64 = @as(u64, 1) << 62;
pub const COMPACT8_TAG_MASK: u64 = COMPACT_OBJ_BIT | COMPACT8_OBJ_BIT;

pub const CompactObj8 = extern struct {
    type_id: u16 align(8),
    flags: u8,
    shape: u8,
    hi32: u32,

    pub const HI32_TAG_BITS: u32 = 0xC000_0000;
    pub const HI32_FWD_BIT: u32 = 0x0000_0001;
    pub const HI32_ID29_MASK: u32 = 0x3FFF_FFFE;
    pub const MAX_INLINE_ID29: u32 = 0x1FFF_FFFE;
    pub const EXT_ID29_SENTINEL: u32 = 0x1FFF_FFFF;

    pub inline fn packShape(num_scalars: u8, num_edges: u8) u8 {
        return ((num_edges & 0x0F) << 4) | (num_scalars & 0x0F);
    }

    pub inline fn getNumScalars(self: *const CompactObj8) u8 {
        return self.shape & 0x0F;
    }

    pub inline fn getNumEdges(self: *const CompactObj8) u8 {
        return self.shape >> 4;
    }

    pub inline fn getGeneration(self: *const CompactObj8) Generation {
        return if ((self.flags & 0x01) != 0) .old else .young;
    }

    pub inline fn getColor(self: *const CompactObj8) MarkColor {
        return switch ((self.flags >> 1) & 3) {
            1 => .gray,
            2 => .black,
            else => .white,
        };
    }

    pub inline fn setColor(self: *CompactObj8, col: MarkColor) void {
        self.flags = (self.flags & ~@as(u8, 0x06)) | ((@intFromEnum(col) & 3) << 1);
    }

    pub inline fn isInRememberedSet(self: *const CompactObj8) bool {
        return (self.flags & 0x08) != 0;
    }

    pub inline fn setInRememberedSet(self: *CompactObj8, v: bool) void {
        if (v) self.flags |= 0x08 else self.flags &= ~@as(u8, 0x08);
    }

    pub inline fn getAllocMode(self: *const CompactObj8) AllocMode {
        return if ((self.flags & 0x10) != 0) .single_block else .nursery;
    }

    pub inline fn getKind(self: *const CompactObj8) ObjectKind {
        return if ((self.flags & 0x20) != 0) .value_box else .class_instance;
    }

    pub inline fn isValueBox(self: *const CompactObj8) bool {
        return (self.flags & 0x20) != 0;
    }

    pub inline fn getAge(self: *const CompactObj8) u8 {
        return self.flags >> 6;
    }

    pub inline fn totalBlockBytes(self: *const CompactObj8) usize {
        const words = @max(@as(usize, 1), @as(usize, self.getNumScalars()) + @as(usize, self.getNumEdges()));
        return 8 + words * 8;
    }

    pub inline fn getScalarsMut(self: *CompactObj8) []u64 {
        const ns = self.getNumScalars();
        if (ns == 0) return &.{};
        const base: [*]align(8) u8 = @ptrCast(self);
        return @as([*]u64, @ptrCast(@alignCast(base + 8)))[0..ns];
    }

    pub inline fn getScalarsConst(self: *const CompactObj8) []const u64 {
        const ns = self.getNumScalars();
        if (ns == 0) return &.{};
        const base: [*]align(8) const u8 = @ptrCast(self);
        return @as([*]const u64, @ptrCast(@alignCast(base + 8)))[0..ns];
    }

    pub inline fn getEdgesMut(self: *CompactObj8) []?*GcObject {
        const ne = self.getNumEdges();
        if (ne == 0) return &.{};
        const base: [*]align(8) u8 = @ptrCast(self);
        const off: usize = 8 + @as(usize, self.getNumScalars()) * 8;
        return @as([*]?*GcObject, @ptrCast(@alignCast(base + off)))[0..ne];
    }

    pub inline fn getEdgesConst(self: *const CompactObj8) []const ?*GcObject {
        const ne = self.getNumEdges();
        if (ne == 0) return &.{};
        const base: [*]align(8) const u8 = @ptrCast(self);
        const off: usize = 8 + @as(usize, self.getNumScalars()) * 8;
        return @as([*]const ?*GcObject, @ptrCast(@alignCast(base + off)))[0..ne];
    }

    pub inline fn isForwarded(self: *const CompactObj8) bool {
        return (self.hi32 & HI32_FWD_BIT) != 0;
    }

    pub inline fn setForwarded(self: *CompactObj8, v: bool) void {
        if (v) self.hi32 |= HI32_FWD_BIT else self.hi32 &= ~HI32_FWD_BIT;
    }

    pub inline fn getForwardPtr(self: *const CompactObj8) ?*GcObject {
        if (!self.isForwarded()) return null;
        const base: [*]align(8) const u8 = @ptrCast(self);
        return @as(*const ?*GcObject, @ptrCast(@alignCast(base + 8))).*;
    }

    pub inline fn setForwardPtr(self: *CompactObj8, dst: *GcObject) void {
        const base: [*]align(8) u8 = @ptrCast(self);
        @as(*?*GcObject, @ptrCast(@alignCast(base + 8))).* = dst;
        self.hi32 |= HI32_FWD_BIT;
    }

    pub inline fn getInlineId29(self: *const CompactObj8) u32 {
        return (self.hi32 >> 1) & 0x1FFF_FFFF;
    }

    pub inline fn setInlineId29(self: *CompactObj8, id29: u32) void {
        self.hi32 = (self.hi32 & ~HI32_ID29_MASK) | ((id29 & 0x1FFF_FFFF) << 1);
    }
};

/// R8 Tier-6 (T6-1) 16-byte compact object header for fixed-layout `class_instance` and `value_box`
/// heap objects. Scalars (`num_scalars * 8B`) reside at `base + 16`, followed immediately by
/// reference edges (`num_edges * 8B`) at `base + 16 + num_scalars * 8`.
/// Minimum block allocation is 24 bytes (`base + 16..24` holds the forwarding pointer in dead
/// From-Space during minor GC evacuation when `is_forwarded != 0`).
pub const CompactObj16 = extern struct {
    id_and_flag: u64 align(8),
    type_id: u32,
    num_scalars: u8,
    num_edges: u8,
    /// Packed GC state flags:
    ///   bit 0 (0x01): generation (0 = .young, 1 = .old)
    ///   bits 1..2 (0x06): color (0 = .white, 1 = .gray, 2 = .black)
    ///   bit 3 (0x08): in_remembered_set
    ///   bit 4 (0x10): alloc_mode (0 = .nursery, 1 = .single_block)
    ///   bit 5 (0x20): is_value_box (0 = .class_instance, 1 = .value_box)
    ///   bits 6..7 (0xC0): age (0..3)
    flags: u8,
    is_forwarded: u8 = 0,

    pub inline fn packFlags(
        gen: Generation,
        color: MarkColor,
        in_rem: bool,
        mode: AllocMode,
        is_vbox: bool,
        age: u8,
    ) u8 {
        const g: u8 = @as(u8, @intFromEnum(gen)) & 1;
        const c: u8 = (@as(u8, @intFromEnum(color)) & 3) << 1;
        const r: u8 = if (in_rem) 0x08 else 0;
        const m: u8 = (@as(u8, @intFromEnum(mode)) & 1) << 4;
        const v: u8 = if (is_vbox) 0x20 else 0;
        const a: u8 = @as(u8, @min(age, @as(u8, 3))) << 6;
        return g | c | r | m | v | a;
    }

    pub inline fn getGeneration(self: *const CompactObj16) Generation {
        return if ((self.flags & 0x01) != 0) .old else .young;
    }

    pub inline fn getColor(self: *const CompactObj16) MarkColor {
        return switch ((self.flags >> 1) & 3) {
            1 => .gray,
            2 => .black,
            else => .white,
        };
    }

    pub inline fn setColor(self: *CompactObj16, col: MarkColor) void {
        self.flags = (self.flags & ~@as(u8, 0x06)) | ((@intFromEnum(col) & 3) << 1);
    }

    pub inline fn isInRememberedSet(self: *const CompactObj16) bool {
        return (self.flags & 0x08) != 0;
    }

    pub inline fn setInRememberedSet(self: *CompactObj16, v: bool) void {
        if (v) self.flags |= 0x08 else self.flags &= ~@as(u8, 0x08);
    }

    pub inline fn getAllocMode(self: *const CompactObj16) AllocMode {
        return if ((self.flags & 0x10) != 0) .single_block else .nursery;
    }

    pub inline fn getKind(self: *const CompactObj16) ObjectKind {
        return if ((self.flags & 0x20) != 0) .value_box else .class_instance;
    }

    pub inline fn isValueBox(self: *const CompactObj16) bool {
        return (self.flags & 0x20) != 0;
    }

    pub inline fn getAge(self: *const CompactObj16) u8 {
        return self.flags >> 6;
    }

    pub inline fn totalBlockBytes(self: *const CompactObj16) usize {
        const words = @max(@as(usize, 1), @as(usize, self.num_scalars) + @as(usize, self.num_edges));
        return 16 + words * 8;
    }

    pub inline fn getScalarsMut(self: *CompactObj16) []u64 {
        if (self.num_scalars == 0) return &.{};
        const base: [*]align(8) u8 = @ptrCast(self);
        return @as([*]u64, @ptrCast(@alignCast(base + 16)))[0..self.num_scalars];
    }

    pub inline fn getScalarsConst(self: *const CompactObj16) []const u64 {
        if (self.num_scalars == 0) return &.{};
        const base: [*]align(8) const u8 = @ptrCast(self);
        return @as([*]const u64, @ptrCast(@alignCast(base + 16)))[0..self.num_scalars];
    }

    pub inline fn getEdgesMut(self: *CompactObj16) []?*GcObject {
        if (self.num_edges == 0) return &.{};
        const base: [*]align(8) u8 = @ptrCast(self);
        const off: usize = 16 + @as(usize, self.num_scalars) * 8;
        return @as([*]?*GcObject, @ptrCast(@alignCast(base + off)))[0..self.num_edges];
    }

    pub inline fn getEdgesConst(self: *const CompactObj16) []const ?*GcObject {
        if (self.num_edges == 0) return &.{};
        const base: [*]align(8) const u8 = @ptrCast(self);
        const off: usize = 16 + @as(usize, self.num_scalars) * 8;
        return @as([*]const ?*GcObject, @ptrCast(@alignCast(base + off)))[0..self.num_edges];
    }

    pub inline fn getForwardPtr(self: *const CompactObj16) ?*GcObject {
        if (self.is_forwarded == 0) return null;
        const base: [*]align(8) const u8 = @ptrCast(self);
        return @as(*const ?*GcObject, @ptrCast(@alignCast(base + 16))).*;
    }

    pub inline fn setForwardPtr(self: *CompactObj16, dst: *GcObject) void {
        const base: [*]align(8) u8 = @ptrCast(self);
        @as(*?*GcObject, @ptrCast(@alignCast(base + 16))).* = dst;
        self.is_forwarded = 1;
    }
};

/// Returns true iff a `ValTag` numeric value holds a GC-managed `*GcObject` pointer.
/// Matches `r05-bytecode.ValTag` and `TsfgVal.tag`:
///   5=ref, 6=closure, 7=array, 8=span, 9=string, 14=map, 15=set
pub inline fn isManagedValTag(tag: u16) bool {
    return switch (tag) {
        5, 6, 7, 8, 9, 14, 15 => true,
        else => false,
    };
}

/// Managed heap object. Young objects are reallocated to a brand-new address on every minor GC;
/// old objects stay pinned at their allocated single-block address until swept.
pub const GcObject = struct {
    id: u64,
    type_id: u64,
    kind: ObjectKind,
    generation: Generation,
    age: u8,
    color: MarkColor,
    in_remembered_set: bool,
    alloc_mode: AllocMode = .single_block,
    detached_mask: u8 = 0,
    in_heap_backed_list: bool = false,
    scalars: []u64,
    edges: []?*GcObject,
    bytes: []u8 = &.{},
    /// Kind-specific compact metadata:
    ///   string_obj: utf16 code-unit length
    ///   array_backing: live element length
    ///   closure_env: slot count
    ///   closure_obj: fn_id
    ///   map_obj / set_obj: live entry count (size)
    aux_u32: u32 = 0,
    /// Kind-specific secondary metadata:
    ///   string_obj: strict UTF-8 validity cache (0 = unchecked, 1 = valid UTF-8, 2 = has lone surrogate)
    ///   array_backing: active Span/ReadSpan borrow count
    ///   map_obj / set_obj: allocated entry capacity
    aux_u32_2: u32 = 0,
    /// Kind-specific 64-bit metadata:
    ///   string_obj: cached 64-bit WTF-8 hash
    ///   closure_obj: owner VerifiedModule pointer (or 0 for C-ABI)
    ///   map_obj / set_obj: bucket count
    aux_u64: u64 = 0,
    approx_bytes: usize,
    /// Total allocated byte size when `alloc_mode == .single_block` (0 for `.nursery`).
    block_bytes: usize = 0,
    /// Intrusive forwarding pointer populated ONLY during active minor GC evacuation.
    forward_ptr: ?*GcObject = null,

    pub inline fn isCompact(self: *const GcObject) bool {
        @setRuntimeSafety(false);
        return (self.id & COMPACT_OBJ_BIT) != 0;
    }

    pub inline fn isCompact8(self: *const GcObject) bool {
        @setRuntimeSafety(false);
        return (self.id & COMPACT8_TAG_MASK) == COMPACT8_TAG_MASK;
    }

    pub inline fn isCompact16(self: *const GcObject) bool {
        @setRuntimeSafety(false);
        return (self.id & COMPACT8_TAG_MASK) == COMPACT_OBJ_BIT;
    }

    pub inline fn asCompact(self: *GcObject) *CompactObj16 {
        @setRuntimeSafety(false);
        return @ptrCast(@alignCast(self));
    }

    pub inline fn asCompactConst(self: *const GcObject) *const CompactObj16 {
        @setRuntimeSafety(false);
        return @ptrCast(@alignCast(self));
    }

    pub inline fn asCompact8(self: *GcObject) *CompactObj8 {
        @setRuntimeSafety(false);
        return @ptrCast(@alignCast(self));
    }

    pub inline fn asCompact8Const(self: *const GcObject) *const CompactObj8 {
        @setRuntimeSafety(false);
        return @ptrCast(@alignCast(self));
    }

    pub inline fn getExistingStableId(self: *const GcObject) u64 {
        @setRuntimeSafety(false);
        const w0 = self.id;
        if ((w0 & COMPACT8_TAG_MASK) != COMPACT8_TAG_MASK) return w0;
        const id_bits = w0 & 0x3FFF_FFFE_0000_0000;
        if (id_bits == 0) return 0;
        return COMPACT8_TAG_MASK | id_bits;
    }

    pub inline fn getTypeId(self: *const GcObject) u64 {
        if (self.isCompact8()) return self.asCompact8Const().type_id;
        return if (self.isCompact16()) self.asCompactConst().type_id else self.type_id;
    }

    pub inline fn getKind(self: *const GcObject) ObjectKind {
        if (self.isCompact8()) return self.asCompact8Const().getKind();
        return if (self.isCompact16()) self.asCompactConst().getKind() else self.kind;
    }

    pub inline fn getGeneration(self: *const GcObject) Generation {
        if (self.isCompact8()) return self.asCompact8Const().getGeneration();
        return if (self.isCompact16()) self.asCompactConst().getGeneration() else self.generation;
    }

    pub inline fn getColor(self: *const GcObject) MarkColor {
        if (self.isCompact8()) return self.asCompact8Const().getColor();
        return if (self.isCompact16()) self.asCompactConst().getColor() else self.color;
    }

    pub inline fn setColor(self: *GcObject, col: MarkColor) void {
        if (self.isCompact8()) self.asCompact8().setColor(col)
        else if (self.isCompact16()) self.asCompact().setColor(col)
        else self.color = col;
    }

    pub inline fn isInRememberedSet(self: *const GcObject) bool {
        if (self.isCompact8()) return self.asCompact8Const().isInRememberedSet();
        return if (self.isCompact16()) self.asCompactConst().isInRememberedSet() else self.in_remembered_set;
    }

    pub inline fn setInRememberedSet(self: *GcObject, v: bool) void {
        if (self.isCompact8()) self.asCompact8().setInRememberedSet(v)
        else if (self.isCompact16()) self.asCompact().setInRememberedSet(v)
        else self.in_remembered_set = v;
    }

    pub inline fn getAllocMode(self: *const GcObject) AllocMode {
        if (self.isCompact8()) return self.asCompact8Const().getAllocMode();
        return if (self.isCompact16()) self.asCompactConst().getAllocMode() else self.alloc_mode;
    }

    pub inline fn getApproxBytes(self: *const GcObject) usize {
        if (self.isCompact8()) return self.asCompact8Const().totalBlockBytes();
        return if (self.isCompact16()) self.asCompactConst().totalBlockBytes() else self.approx_bytes;
    }

    pub inline fn getScalars(self: *GcObject) []u64 {
        if (self.isCompact8()) return self.asCompact8().getScalarsMut();
        return if (self.isCompact16()) self.asCompact().getScalarsMut() else self.scalars;
    }

    pub inline fn getScalarsConst(self: *const GcObject) []const u64 {
        if (self.isCompact8()) return self.asCompact8Const().getScalarsConst();
        return if (self.isCompact16()) self.asCompactConst().getScalarsConst() else self.scalars;
    }

    pub inline fn getEdges(self: *GcObject) []?*GcObject {
        if (self.isCompact8()) return self.asCompact8().getEdgesMut();
        return if (self.isCompact16()) self.asCompact().getEdgesMut() else self.edges;
    }

    pub inline fn getEdgesConst(self: *const GcObject) []const ?*GcObject {
        if (self.isCompact8()) return self.asCompact8Const().getEdgesConst();
        return if (self.isCompact16()) self.asCompactConst().getEdgesConst() else self.edges;
    }
};

// Re-export all root, StackMap, ShadowFrame, LinearShadowStack, and STW types/functions
pub const RootKind = stackmap_roots.RootKind;
pub const RootSlot = stackmap_roots.RootSlot;
pub const RootFrame = stackmap_roots.RootFrame;
pub const OwnedRootDesc = stackmap_roots.OwnedRootDesc;
pub const OwnedSafepointEntry = stackmap_roots.OwnedSafepointEntry;
pub const AotShadowFrame = stackmap_roots.AotShadowFrame;
pub const CAotShadowFrame = stackmap_roots.CAotShadowFrame;
pub const RootFrameHeader = stackmap_roots.RootFrameHeader;
pub const LinearShadowDescriptor = stackmap_roots.LinearShadowDescriptor;
pub const pushGlobalLinearShadowFrame = stackmap_roots.pushGlobalLinearShadowFrame;
pub const popGlobalLinearShadowFrame = stackmap_roots.popGlobalLinearShadowFrame;
pub const getGlobalLinearShadowTop = stackmap_roots.getGlobalLinearShadowTop;
pub const SafepointCoordinator = stackmap_roots.SafepointCoordinator;
pub const NurseryArena = nursery_mod.NurseryArena;
pub const RegionArena = nursery_mod.RegionArena;
pub const RegionMark = nursery_mod.RegionMark;

/// External handle entry updated by GC whenever a young object relocates or an object is swept.
pub const HandleHook = struct {
    ctx: *anyopaque,
    visit_fn: *const fn (ctx: *anyopaque, updater: *const fn (gc: *GenGc, slot: *?*GcObject) GcError!void, gc: *GenGc) GcError!void,
};

/// Non-GC `VecStore` mark-sweep target callbacks wired by `VmInstance` / `TsfgEngine`.
pub const VecMarkHooks = struct {
    ctx: *anyopaque,
    begin_fn: *const fn (ctx: *anyopaque) bool,
    mark_val_fn: *const fn (ctx: *anyopaque, tag: u16, payload: u64) void,
    sweep_fn: *const fn (ctx: *anyopaque) void,
};

/// Root provider tracing live escaped `VecStore` handles (`Vec3f`/`Vec4f`/`Quatf`/`Mat4f`) after Major GC.
pub const VecRootHook = struct {
    ctx: *anyopaque,
    trace_fn: *const fn (ctx: *anyopaque, mark: VecMarkHooks) void,
    trace_compact_fn: ?*const fn (ctx: *anyopaque, obj: *const GcObject, mark: VecMarkHooks) void = null,
    has_compact_fn: ?*const fn (ctx: *anyopaque) bool = null,
};

pub const GcStats = struct {
    minor_collections: u64 = 0,
    major_collections: u64 = 0,
    objects_relocated: u64 = 0,
    objects_promoted: u64 = 0,
    objects_swept: u64 = 0,
    write_barriers_fired: u64 = 0,
    incremental_mark_steps: u64 = 0,
    live_bytes: usize = 0,
    young_count: usize = 0,
    old_count: usize = 0,
};

pub const DEFAULT_YOUNG_GC_THRESHOLD_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_ADAPTIVE_YOUNG_GC_THRESHOLD_BYTES: usize = 8 * 1024 * 1024;
pub const DEFAULT_YOUNG_GC_OBJECT_THRESHOLD: usize = 16384;

pub const GenGc = struct {
    allocator: std.mem.Allocator,
    max_heap_bytes: usize,
    promotion_age: u8 = 2,
    next_id: u64 = 1,
    next_c8_id: u32 = 1,
    next_ext_c8_id: u64 = 1,
    ext_c8_ids: std.AutoHashMapUnmanaged(usize, u64) = .empty,
    young_bytes: usize = 0,
    young_gc_threshold: usize = DEFAULT_YOUNG_GC_THRESHOLD_BYTES,
    young_gc_object_threshold: usize = DEFAULT_YOUNG_GC_OBJECT_THRESHOLD,
    gc_stress_mode: bool = false,
    eff_nursery_limit: usize = 0,
    nursery_synced_cursor: usize = 0,
    nursery: NurseryArena = .{},
    region: RegionArena = .{},
    young: std.ArrayList(*GcObject) = .empty,
    young_scratch: std.ArrayList(*GcObject) = .empty,
    young_heap_backed: std.ArrayList(*GcObject) = .empty,
    young_heap_backed_scratch: std.ArrayList(*GcObject) = .empty,
    old: std.ArrayList(*GcObject) = .empty,
    remembered: std.ArrayList(*GcObject) = .empty,
    remembered_scratch: std.ArrayList(*GcObject) = .empty,
    scan_queue: std.ArrayList(*GcObject) = .empty,
    has_uncommitted_minor: bool = false,
    gray_stack: std.ArrayList(*GcObject) = .empty,
    major_marking_active: bool = false,
    root_frame_top: ?*RootFrame = null,
    aot_shadow_top: ?*AotShadowFrame = null,
    c_aot_shadow_top: ?*CAotShadowFrame = null,
    /// Per-GC `LinearShadowStack` head (`u32` linear-memory pointer to `RootFrameHeader`).
    gc_shadow_top: u32 = 0,
    /// Optional static descriptor table mapping `RootFrameHeader.descriptor_id` -> slot count.
    linear_shadow_descriptors: std.AutoHashMapUnmanaged(u32, LinearShadowDescriptor) = .empty,
    /// Registered handle tables / VM root providers
    handle_hooks: std.ArrayList(HandleHook) = .empty,
    /// Optional non-GC `VecStore` mark-sweep target & root hooks
    vec_mark_target: ?VecMarkHooks = null,
    vec_root_hooks: std.ArrayList(VecRootHook) = .empty,
    /// Owned deep-copied AOT stackmaps by code_id (supports multiple functions per DLL!)
    aot_stackmaps: std.AutoHashMapUnmanaged(u64, std.ArrayList(OwnedSafepointEntry)) = .empty,
    trace_recorder: ?*profiler.TraceRecorder = null,
    stats: GcStats = .{},

    pub fn init(allocator: std.mem.Allocator, max_heap_bytes: usize) GenGc {
        const quarter = max_heap_bytes / 4;
        const young_thr = if (quarter >= DEFAULT_YOUNG_GC_THRESHOLD_BYTES)
            DEFAULT_YOUNG_GC_THRESHOLD_BYTES
        else if (quarter > 0)
            quarter
        else
            max_heap_bytes;
        return .{
            .allocator = allocator,
            .max_heap_bytes = max_heap_bytes,
            .young_gc_threshold = young_thr,
        };
    }

    pub fn deinit(self: *GenGc) void {
        if (self.has_uncommitted_minor) {
            for (self.scan_queue.items) |s| {
                if (s.getAllocMode() == .single_block) nursery_mod.freeObjectRaw(self.allocator, s);
            }
        }
        for (self.young_heap_backed.items) |obj| nursery_mod.freeObjectRaw(self.allocator, obj);
        self.nursery.deinit(self.allocator);
        self.region.deinit(self.allocator);
        self.ext_c8_ids.deinit(self.allocator);
        for (self.old.items) |obj| nursery_mod.freeObjectRaw(self.allocator, obj);
        self.young.deinit(self.allocator);
        self.young_scratch.deinit(self.allocator);
        self.young_heap_backed.deinit(self.allocator);
        self.young_heap_backed_scratch.deinit(self.allocator);
        self.old.deinit(self.allocator);
        self.remembered.deinit(self.allocator);
        self.remembered_scratch.deinit(self.allocator);
        self.scan_queue.deinit(self.allocator);
        self.gray_stack.deinit(self.allocator);
        self.linear_shadow_descriptors.deinit(self.allocator);
        self.handle_hooks.deinit(self.allocator);
        self.vec_root_hooks.deinit(self.allocator);
        var sm_it = self.aot_stackmaps.valueIterator();
        while (sm_it.next()) |list| {
            for (list.items) |e| self.allocator.free(e.roots);
            list.deinit(self.allocator);
        }
        self.aot_stackmaps.deinit(self.allocator);
    }

    pub fn registerLinearShadowDescriptor(self: *GenGc, descriptor_id: u32, slot_count: u32) GcError!void {
        self.linear_shadow_descriptors.put(self.allocator, descriptor_id, .{ .slot_count = slot_count }) catch
            return error.OutOfMemory;
    }

    pub fn pushLinearShadowFrame(self: *GenGc, frame_ptr: u32) void {
        stackmap_roots.pushLinearShadowHead(&self.gc_shadow_top, frame_ptr);
    }

    pub fn popLinearShadowFrame(self: *GenGc) void {
        stackmap_roots.popLinearShadowHead(&self.gc_shadow_top);
    }

    pub fn objectBytesFull(scalar_count: usize, edge_count: usize, byte_len: usize) usize {
        return @sizeOf(GcObject) + scalar_count * @sizeOf(u64) + edge_count * @sizeOf(?*GcObject) + byte_len;
    }

    pub inline fn flushAotNurseryAccounting(self: *GenGc) void {
        if (self.nursery.cursor > self.nursery_synced_cursor) {
            const delta = self.nursery.cursor - self.nursery_synced_cursor;
            self.young_bytes +|= delta;
            self.stats.live_bytes +|= delta;
        }
        self.nursery_synced_cursor = self.nursery.cursor;
        self.region.flushAccounting(self);
        self.stats.young_count = self.young.items.len;
    }

    pub inline fn refreshAotNurseryLimit(self: *GenGc) void {
        self.region.refreshLimit(self);
        if (self.gc_stress_mode or
            self.nursery.cur_base == null or
            self.max_heap_bytes < nursery_mod.NURSERY_MIN_CHUNK_BYTES or
            self.stats.live_bytes >= self.max_heap_bytes)
        {
            self.eff_nursery_limit = 0;
            return;
        }
        const rem_heap = self.max_heap_bytes - self.stats.live_bytes;
        self.eff_nursery_limit = @min(self.nursery.cap, self.nursery.cursor +| rem_heap);
    }

    pub inline fn syncAndRefreshAotNurseryLimit(self: *GenGc) void {
        self.nursery_synced_cursor = self.nursery.cursor;
        self.stats.young_count = self.young.items.len;
        self.refreshAotNurseryLimit();
    }

    pub inline fn shouldCollectMinor(self: *const GenGc) bool {
        return nursery_mod.shouldCollectMinor(self);
    }

    pub fn registerHandleHook(self: *GenGc, hook: HandleHook) GcError!void {
        self.handle_hooks.append(self.allocator, hook) catch return error.OutOfMemory;
    }

    pub fn unregisterHandleHook(self: *GenGc, ctx: *anyopaque) void {
        var i: usize = 0;
        while (i < self.handle_hooks.items.len) {
            if (self.handle_hooks.items[i].ctx == ctx) {
                _ = self.handle_hooks.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    pub fn setVecMarkTarget(self: *GenGc, target: VecMarkHooks) void {
        self.vec_mark_target = target;
    }

    pub fn registerVecRootHook(self: *GenGc, hook: VecRootHook) GcError!void {
        self.vec_root_hooks.append(self.allocator, hook) catch return error.OutOfMemory;
    }

    pub fn unregisterVecRootHook(self: *GenGc, ctx: *anyopaque) void {
        var i: usize = 0;
        while (i < self.vec_root_hooks.items.len) {
            if (self.vec_root_hooks.items[i].ctx == ctx) {
                _ = self.vec_root_hooks.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn traceObjVecHandles(self: *const GenGc, obj: *const GcObject, mark: VecMarkHooks, has_compact_hook: bool) void {
        if (obj.isCompact()) {
            if (obj.isCompact16()) {
                const c16 = obj.asCompactConst();
                if (c16.num_scalars >= 3 and (c16.num_scalars & 1) == 1) {
                    const sc = c16.getScalarsConst();
                    var i: usize = 0;
                    while (1 + 2 * i + 1 < sc.len) : (i += 1) {
                        mark.mark_val_fn(mark.ctx, @truncate(sc[1 + 2 * i]), sc[1 + 2 * i + 1]);
                    }
                }
            }
            if (!has_compact_hook) return;
            for (self.vec_root_hooks.items) |hook| {
                if (hook.trace_compact_fn) |cfn| cfn(hook.ctx, obj, mark);
            }
            return;
        }
        switch (obj.kind) {
            .class_instance, .value_box => {
                var i: usize = 0;
                while (1 + 2 * i + 1 < obj.scalars.len) : (i += 1) {
                    mark.mark_val_fn(mark.ctx, @truncate(obj.scalars[1 + 2 * i]), obj.scalars[1 + 2 * i + 1]);
                }
            },
            .array_backing => {
                if (obj.aux_u64 == 0) {
                    const n = @min(@as(usize, obj.aux_u32), obj.scalars.len / 2);
                    for (0..n) |i| {
                        mark.mark_val_fn(mark.ctx, @truncate(obj.scalars[2 * i]), obj.scalars[2 * i + 1]);
                    }
                }
            },
            .closure_env => {
                const n = @min(@as(usize, obj.aux_u32), obj.scalars.len / 2);
                for (0..n) |i| {
                    mark.mark_val_fn(mark.ctx, @truncate(obj.scalars[2 * i]), obj.scalars[2 * i + 1]);
                }
            },
            .map_obj => {
                const n = @min(@as(usize, obj.aux_u32_2), obj.scalars.len / 4);
                for (0..n) |i| {
                    const kt: u16 = @truncate(obj.scalars[4 * i]);
                    if (kt == 0xFFFF) continue;
                    mark.mark_val_fn(mark.ctx, kt, obj.scalars[4 * i + 1]);
                    mark.mark_val_fn(mark.ctx, @truncate(obj.scalars[4 * i + 2]), obj.scalars[4 * i + 3]);
                }
            },
            .set_obj => {
                const n = @min(@as(usize, obj.aux_u32_2), obj.scalars.len / 2);
                for (0..n) |i| {
                    const et: u16 = @truncate(obj.scalars[2 * i]);
                    if (et == 0xFFFF) continue;
                    mark.mark_val_fn(mark.ctx, et, obj.scalars[2 * i + 1]);
                }
            },
            .closure_obj, .string_obj, .span_obj => {},
        }
    }

    fn traceMappedShadowFrameVecs(
        self: *const GenGc,
        code_id: u64,
        pc_offset: u32,
        frame_bytes: []const u8,
        mark: VecMarkHooks,
    ) void {
        const sp = stackmap_roots.lookupSafepoint(self, code_id, pc_offset) catch return;
        for (sp.roots) |r| {
            if (r.kind != .union_active_ref or r.tag_offset < 0 or r.slot_offset < 0) continue;
            const toff: usize = @intCast(r.tag_offset);
            const off: usize = @intCast(r.slot_offset);
            if (toff + 2 > frame_bytes.len or off + @sizeOf(usize) > frame_bytes.len) continue;
            const tag_val = std.mem.readInt(u16, frame_bytes[toff..][0..2], .little);
            const payload: u64 = std.mem.readInt(usize, frame_bytes[off..][0..@sizeOf(usize)], .little);
            mark.mark_val_fn(mark.ctx, tag_val, payload);
        }
    }

    pub fn sweepVecStoreAfterMajorGc(self: *GenGc) void {
        const mark = self.vec_mark_target orelse return;
        if (!mark.begin_fn(mark.ctx)) return;

        var has_compact_hook = false;
        for (self.vec_root_hooks.items) |hook| {
            if (hook.trace_compact_fn != null) {
                if (hook.has_compact_fn) |hfn| {
                    if (hfn(hook.ctx)) has_compact_hook = true;
                } else {
                    has_compact_hook = true;
                }
            }
            hook.trace_fn(hook.ctx, mark);
        }

        // Mapped AOT shadow frames may hold escaped VM vectors in `union_active_ref` roots.
        var asf = self.aot_shadow_top;
        while (asf) |sf| : (asf = sf.prev) {
            self.traceMappedShadowFrameVecs(sf.code_id, sf.pc_offset, sf.frame_mem, mark);
        }
        // C-ABI shadow frames: mapped frames scan `union_active_ref`; unmapped `code_id == 0` hold packed 16B `TsfgVal` slots.
        var csf = self.c_aot_shadow_top;
        while (csf) |sf| : (csf = sf.prev) {
            const fm = sf.frame_mem orelse continue;
            if (self.aot_stackmaps.contains(sf.code_id)) {
                self.traceMappedShadowFrameVecs(sf.code_id, sf.pc_offset, fm[0..sf.frame_len], mark);
            } else if (sf.code_id == 0 and sf.frame_len >= 16) {
                const count = sf.frame_len / 16;
                for (0..count) |i| {
                    const slot_bytes = fm + i * 16;
                    const tag = std.mem.readInt(u16, slot_bytes[0..2], .little);
                    const payload = std.mem.readInt(u64, slot_bytes[8..16], .little);
                    mark.mark_val_fn(mark.ctx, tag, payload);
                }
            }
        }

        for (self.young.items) |obj| self.traceObjVecHandles(obj, mark, has_compact_hook);
        for (self.old.items) |obj| self.traceObjVecHandles(obj, mark, has_compact_hook);

        const rcount = self.region.active_chunks.items.len;
        for (self.region.active_chunks.items, 0..) |ch, ci| {
            const base_addr = @intFromPtr(ch.buf.ptr);
            const end_off: usize = if (ci + 1 < rcount)
                ch.used_bytes
            else blk: {
                const cur_addr = if (self.region.cur_ptr) |p| @intFromPtr(p) else base_addr;
                break :blk if (cur_addr >= base_addr) cur_addr - base_addr else 0;
            };
            var off: usize = 0;
            while (off < end_off) {
                const obj: *const GcObject = @ptrCast(@alignCast(ch.buf.ptr + off));
                const step: usize = if (obj.isCompact8())
                    obj.asCompact8Const().totalBlockBytes()
                else if (obj.isCompact16())
                    obj.asCompactConst().totalBlockBytes()
                else
                    obj.block_bytes;
                if (step == 0 or off + step > end_off) break;
                self.traceObjVecHandles(obj, mark, has_compact_hook);
                off += step;
            }
        }

        mark.sweep_fn(mark.ctx);
    }

    pub fn pushRootFrame(self: *GenGc, frame: *RootFrame) void {
        frame.prev = self.root_frame_top;
        self.root_frame_top = frame;
    }

    pub fn popRootFrame(self: *GenGc, frame: *RootFrame) void {
        std.debug.assert(self.root_frame_top == frame);
        self.root_frame_top = frame.prev;
        frame.prev = null;
    }

    pub fn pushAotShadowFrame(self: *GenGc, frame: *AotShadowFrame) void {
        frame.prev = self.aot_shadow_top;
        self.aot_shadow_top = frame;
    }

    pub fn popAotShadowFrame(self: *GenGc, frame: *AotShadowFrame) void {
        std.debug.assert(self.aot_shadow_top == frame);
        self.aot_shadow_top = frame.prev;
        frame.prev = null;
    }

    pub fn pushCAotShadowFrame(self: *GenGc, frame: *CAotShadowFrame) void {
        frame.prev = self.c_aot_shadow_top;
        self.c_aot_shadow_top = frame;
    }

    pub fn popCAotShadowFrame(self: *GenGc, frame: *CAotShadowFrame) void {
        if (self.c_aot_shadow_top == frame) {
            self.c_aot_shadow_top = frame.prev;
            frame.prev = null;
            return;
        }
        // Defensive unlink in case of non-LIFO pop across unwind boundaries
        var prev_ptr = &self.c_aot_shadow_top;
        while (prev_ptr.*) |cur| {
            if (cur == frame) {
                prev_ptr.* = cur.prev;
                frame.prev = null;
                return;
            }
            prev_ptr = &cur.prev;
        }
    }

    pub fn registerAotStackMap(self: *GenGc, code_id: u64, entries: []const proto.SafepointEntry) GcError!void {
        return stackmap_roots.registerAotStackMap(self, code_id, entries);
    }

    pub fn unregisterAotStackMap(self: *GenGc, code_id: u64) void {
        stackmap_roots.unregisterAotStackMap(self, code_id);
    }

    pub fn allocFull(
        self: *GenGc,
        type_id: u64,
        kind: ObjectKind,
        scalar_count: usize,
        edge_count: usize,
        byte_len: usize,
    ) GcError!*GcObject {
        return nursery_mod.allocFull(self, type_id, kind, scalar_count, edge_count, byte_len);
    }

    pub inline fn allocNurseryFullFast(self: *GenGc, type_id: u64, kind: ObjectKind, scalar_count: usize, edge_count: usize, byte_len: usize) ?*GcObject {
        return nursery_mod.allocNurseryFullFast(self, type_id, kind, scalar_count, edge_count, byte_len);
    }

    pub inline fn allocNurseryBytesFast(self: *GenGc, kind: ObjectKind, src_bytes: []const u8) ?*GcObject {
        return nursery_mod.allocNurseryBytesFast(self, kind, src_bytes);
    }

    pub inline fn allocNurseryObjectFast(self: *GenGc, type_id: u64, kind: ObjectKind, scalar_count: usize, edge_count: usize) ?*GcObject {
        return nursery_mod.allocNurseryObjectFast(self, type_id, kind, scalar_count, edge_count);
    }

    pub fn alloc(self: *GenGc, type_id: u64, kind: ObjectKind, scalar_count: usize, edge_count: usize) GcError!*GcObject {
        return nursery_mod.allocFull(self, type_id, kind, scalar_count, edge_count, 0);
    }

    pub fn allocCompact(self: *GenGc, type_id: u32, is_value_box: bool, scalar_count: u8, edge_count: u8) GcError!*GcObject {
        return nursery_mod.allocCompact(self, type_id, is_value_box, scalar_count, edge_count);
    }

    pub fn resizePayload(
        self: *GenGc,
        obj_slot: *?*GcObject,
        new_scalar_count: usize,
        new_edge_count: usize,
        new_byte_len: usize,
    ) GcError!*GcObject {
        return nursery_mod.resizePayload(self, obj_slot, new_scalar_count, new_edge_count, new_byte_len);
    }

    pub fn writeEdge(self: *GenGc, parent: *GcObject, edge_idx: usize, child: ?*GcObject) GcError!void {
        return major_mark.writeEdge(self, parent, edge_idx, child);
    }

    pub inline fn getExistingStableId(self: *const GenGc, obj: *const GcObject) u64 {
        @setRuntimeSafety(false);
        const w0 = obj.id;
        if ((w0 & COMPACT8_TAG_MASK) != COMPACT8_TAG_MASK) return w0;
        const id_bits = w0 & 0x3FFF_FFFE_0000_0000;
        if (id_bits == 0) return 0;
        const ext_bits = @as(u64, CompactObj8.EXT_ID29_SENTINEL) << 33;
        if (id_bits == ext_bits) {
            if (self.ext_c8_ids.get(@intFromPtr(obj))) |sid| return sid;
        }
        return COMPACT8_TAG_MASK | id_bits;
    }

    pub inline fn getOrAssignStableId(self: *GenGc, obj: *GcObject) u64 {
        @setRuntimeSafety(false);
        if (!obj.isCompact8()) {
            if (!obj.isCompact16() and obj.id == 0) {
                const assigned = self.next_id;
                self.next_id += 1;
                obj.id = assigned;
                return assigned;
            }
            return obj.id;
        }
        const c8 = obj.asCompact8();
        const id29 = c8.getInlineId29();
        if (id29 != 0) {
            if (id29 == CompactObj8.EXT_ID29_SENTINEL) {
                if (self.ext_c8_ids.get(@intFromPtr(obj))) |sid| return sid;
                const ext_id = COMPACT8_OBJ_BIT | self.next_ext_c8_id;
                self.ext_c8_ids.put(self.allocator, @intFromPtr(obj), ext_id) catch {
                    return COMPACT8_TAG_MASK | (@as(u64, CompactObj8.EXT_ID29_SENTINEL) << 33);
                };
                self.next_ext_c8_id += 1;
                return ext_id;
            }
            return COMPACT8_TAG_MASK | (@as(u64, id29) << 33);
        }
        if (self.next_c8_id <= CompactObj8.MAX_INLINE_ID29) {
            const assigned = self.next_c8_id;
            self.next_c8_id += 1;
            c8.setInlineId29(assigned);
            return COMPACT8_TAG_MASK | (@as(u64, assigned) << 33);
        }
        const ext_id = COMPACT8_OBJ_BIT | self.next_ext_c8_id;
        self.ext_c8_ids.put(self.allocator, @intFromPtr(obj), ext_id) catch {
            c8.setInlineId29(CompactObj8.EXT_ID29_SENTINEL);
            return COMPACT8_TAG_MASK | (@as(u64, CompactObj8.EXT_ID29_SENTINEL) << 33);
        };
        self.next_ext_c8_id += 1;
        c8.setInlineId29(CompactObj8.EXT_ID29_SENTINEL);
        return ext_id;
    }

    pub fn allocCompact8(self: *GenGc, type_id: u16, is_value_box: bool, scalar_count: u8, edge_count: u8) GcError!*GcObject {
        return nursery_mod.allocCompact8(self, type_id, is_value_box, scalar_count, edge_count);
    }

    pub fn allocRegionCompact8(self: *GenGc, type_id: u16, is_value_box: bool, scalar_count: u8, edge_count: u8) GcError!*GcObject {
        return nursery_mod.allocRegionCompact8(self, type_id, is_value_box, scalar_count, edge_count);
    }

    pub fn allocRegionCompact(self: *GenGc, type_id: u32, is_value_box: bool, scalar_count: u8, edge_count: u8) GcError!*GcObject {
        return nursery_mod.allocRegionCompact(self, type_id, is_value_box, scalar_count, edge_count);
    }

    pub fn allocRegionFull(self: *GenGc, type_id: u64, kind: ObjectKind, scalar_count: usize, edge_count: usize, byte_len: usize) GcError!*GcObject {
        return nursery_mod.allocRegionFull(self, type_id, kind, scalar_count, edge_count, byte_len);
    }

    pub fn allocRegionPackedArray(self: *GenGc, elem_kind: u32) GcError!*GcObject {
        return nursery_mod.allocRegionPackedArray(self, elem_kind);
    }

    pub fn allocRegionArray(self: *GenGc, initial_len: u32) GcError!*GcObject {
        return nursery_mod.allocRegionArray(self, initial_len);
    }

    pub fn reuseCompact8InPlace(self: *GenGc, dead_obj: ?*GcObject, type_id: u16, is_value_box: bool, scalar_count: u8, edge_count: u8, zero_scalars: bool) GcError!*GcObject {
        return nursery_mod.reuseCompact8InPlace(self, dead_obj, type_id, is_value_box, scalar_count, edge_count, zero_scalars);
    }

    pub inline fn writeEdgeFast(self: *GenGc, parent: *GcObject, edge_idx: usize, child: ?*GcObject) bool {
        @setRuntimeSafety(false);
        if (!parent.isCompact()) {
            if (edge_idx < parent.edges.len and !self.major_marking_active and (parent.generation == .young or child == null or parent.in_remembered_set)) {
                parent.edges[edge_idx] = child;
                return true;
            }
        } else if (parent.isCompact8()) {
            const c8 = parent.asCompact8();
            const ed = c8.getEdgesMut();
            if (edge_idx < ed.len and !self.major_marking_active and (c8.getGeneration() == .young or child == null or c8.isInRememberedSet())) {
                ed[edge_idx] = child;
                return true;
            }
        } else {
            const c = parent.asCompact();
            const ed = c.getEdgesMut();
            if (edge_idx < ed.len and !self.major_marking_active and (c.getGeneration() == .young or child == null or c.isInRememberedSet())) {
                ed[edge_idx] = child;
                return true;
            }
        }
        return self.writeEdgeSlow(parent, edge_idx, child);
    }

    pub noinline fn writeEdgeSlow(self: *GenGc, parent: *GcObject, edge_idx: usize, child: ?*GcObject) bool {
        major_mark.writeEdge(self, parent, edge_idx, child) catch return false;
        return true;
    }

    pub fn collectMinor(self: *GenGc) GcError!void {
        return nursery_mod.collectMinor(self);
    }

    pub fn beginMajorMark(self: *GenGc) GcError!void {
        return major_mark.beginMajorMark(self);
    }

    pub fn incrementalMarkStep(self: *GenGc, work_budget: usize) GcError!bool {
        return major_mark.incrementalMarkStep(self, work_budget);
    }

    pub fn collectMajorFull(self: *GenGc) GcError!void {
        return major_mark.collectMajorFull(self);
    }

    pub fn collectAtAotSafepoint(self: *GenGc, code_id: u64, pc_offset: u32, frame_mem: []align(8) u8) GcError!void {
        self.flushAotNurseryAccounting();
        defer self.syncAndRefreshAotNurseryLimit();
        return stackmap_roots.collectAtAotSafepoint(self, code_id, pc_offset, frame_mem);
    }
};

test {
    _ = nursery_mod;
    _ = major_mark;
    _ = stackmap_roots;
}
