// SPDX-License-Identifier: MIT
//! 2-Plane SoA VM Register File (`scalars` / `tags`, 9 B/slot), Active Frame Root Metadata,
//! Zero-Copy VM-to-VM Argument Transfer, and O(1) Pure-Scalar GC Frame Skipping (VM-4A).
//!
//! Replaces 3-plane (`17 B/slot`) and 24-byte fat AoS `TypedVal` stack slots with 2 contiguous planes:
//!   - `scalars: []align(16) u64` (8 B/slot — scalar bits OR `@intFromPtr(obj)` when `tags[r].isManagedRef()`)
//!   - `tags:    []ValTag`        (1 B/slot — exact runtime tag for unions, polymorphic ops & GC roots)
//!
//! Moving-GC / Zero-UAF Invariants:
//!   1. `getManagedObj(slot)` verifies `tags[slot].isManagedRef()` and non-zero pointer in `scalars[slot]`.
//!   2. Writing any non-managed value overwrites `tags[dst]` with a non-ref `ValTag` in 2 stores
//!      (zero `refs[dst] = null` branch or memory write!), so `visitRoots` never traces scalar slots.
//!   3. `visitRoots` scans ONLY `may_hold_ref` bits where `tags[r].isManagedRef() and scalars[r] != 0`,
//!      updating relocated `*GcObject` addresses directly in `scalars[base + r]` in place!

const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const predecode = @import("predecode.zig");
const types = @import("types.zig");

pub const ValTag = types.ValTag;
pub const TypedVal = types.TypedVal;
pub const RefBitSet = predecode.RefBitSet;
pub const DEFAULT_REG_STACK_SLOTS = types.DEFAULT_REG_STACK_SLOTS;

pub const VREG_INLINE_BIT: u64 = 1 << 63;
pub const VREG_INDEX_MASK: u64 = VREG_INLINE_BIT - 1;
pub const NO_VREG: u16 = 0xFFFF;
pub const DEFAULT_VREG_STACK_SLOTS: usize = 2048;

pub inline fn isWideVecTag(tag: ValTag) bool {
    return switch (tag) {
        .vec3f, .vec4f, .quatf, .mat4f => true,
        else => false,
    };
}

pub inline fn vregSlotCountForTag(tag: ValTag) u16 {
    return switch (tag) {
        .vec3f, .vec4f, .quatf => 1,
        .mat4f => 4,
        else => 0,
    };
}

pub inline fn isInlineVregRaw(raw: u64) bool {
    return (raw & VREG_INLINE_BIT) != 0;
}

pub inline fn inlineVregAbsIdx(raw: u64) usize {
    return @intCast(raw & VREG_INDEX_MASK);
}

pub inline fn packInlineVregRaw(abs_idx: usize) u64 {
    return VREG_INLINE_BIT | @as(u64, @intCast(abs_idx));
}

pub inline fn assertVregsAligned(vregs: []align(16) [4]f32) void {
    if (vregs.len > 0) {
        std.debug.assert((@intFromPtr(vregs.ptr) & 0xF) == 0);
    }
}

pub inline fn vregToVec4(slot: [4]f32) rt_mod.vec_math.Vec4f {
    return .{ .x = slot[0], .y = slot[1], .z = slot[2], .w = slot[3] };
}

pub inline fn vec4ToVreg(v: rt_mod.vec_math.Vec4f) [4]f32 {
    return .{ v.x, v.y, v.z, v.w };
}

/// Snapshot of a frame's live `vregs[0..vreg_stride]` slice for stackless coroutine suspend/resume.
pub const CoroVregSnapshot = struct {
    slots: []align(16) [4]f32 = &.{},

    pub fn deinit(self: *CoroVregSnapshot, allocator: std.mem.Allocator) void {
        if (self.slots.len > 0) allocator.free(self.slots);
        self.* = .{};
    }
};

pub inline fn ptrFromRaw(raw: u64) ?*gc_mod.GcObject {
    return if (raw == 0) null else @ptrFromInt(@as(usize, @intCast(raw)));
}

pub inline fn rawFromPtr(obj: ?*gc_mod.GcObject) u64 {
    return if (obj) |p| @intFromPtr(p) else 0;
}

/// 64-bit Canonical IEEE-754 NaN-Boxed Value Representation (Chapter 9.1 / R9 Item 5).
pub const NanBox64 = extern struct {
    bits: u64,

    pub const QNAN_CANON: u64 = 0x7ff8_0000_0000_0000;
    pub const TAG_BASE: u64 = 0xfff8_0000_0000_0000;
    pub const PAYLOAD_MASK_48: u64 = 0x0000_ffff_ffff_ffff;
    pub const REF_MARKER_BIT: u64 = 0x0004_0000_0000_0000;

    pub const PFX_UNDEF: u64 = 0xfff8_0000_0000_0000;
    pub const PFX_NULL: u64 = 0xfff8_0000_0000_0001;
    pub const PFX_BOOL: u64 = 0xfff8_0001_0000_0000;
    pub const PFX_I32: u64 = 0xfff9_0000_0000_0000;
    pub const PFX_U32: u64 = 0xfffa_0000_0000_0000;
    pub const PFX_F32: u64 = 0xfffb_0000_0000_0000;
    pub const PFX_PTR_REF: u64 = 0xfffc_0000_0000_0000;
    pub const PFX_PTR_STR: u64 = 0xfffd_0000_0000_0000;
    pub const PFX_PTR_ARR: u64 = 0xfffe_0000_0000_0000;
    pub const PFX_PTR_OTHER: u64 = 0xffff_0000_0000_0000;

    pub inline fn undef() NanBox64 { return .{ .bits = PFX_UNDEF }; }
    pub inline fn nil() NanBox64 { return .{ .bits = PFX_NULL }; }
    pub inline fn fromBool(b: bool) NanBox64 { return .{ .bits = PFX_BOOL | @as(u64, @intFromBool(b)) }; }
    pub inline fn fromI32(v: i32) NanBox64 { return .{ .bits = PFX_I32 | @as(u32, @bitCast(v)) }; }
    pub inline fn fromU32(v: u32) NanBox64 { return .{ .bits = PFX_U32 | v }; }
    pub inline fn fromF32Bits(b32: u32) NanBox64 { return .{ .bits = PFX_F32 | b32 }; }
    pub inline fn fromF64(v: f64) NanBox64 {
        const raw: u64 = @bitCast(v);
        if ((raw & 0x7ff0_0000_0000_0000) == 0x7ff0_0000_0000_0000 and (raw & 0x000f_ffff_ffff_ffff) != 0) {
            return .{ .bits = QNAN_CANON };
        }
        return .{ .bits = raw };
    }

    pub inline fn fromManagedPtr(tag: ValTag, obj: ?*gc_mod.GcObject) NanBox64 {
        const p = obj orelse return nil();
        const addr48: u64 = @intFromPtr(p) & PAYLOAD_MASK_48;
        const pfx: u64 = switch (tag) {
            .ref => PFX_PTR_REF,
            .string => PFX_PTR_STR,
            .array => PFX_PTR_ARR,
            else => PFX_PTR_OTHER,
        };
        return .{ .bits = pfx | addr48 };
    }

    pub inline fn isF64(self: NanBox64) bool {
        return self.bits < TAG_BASE;
    }

    pub inline fn isI32(self: NanBox64) bool {
        return (self.bits & 0xffff_0000_0000_0000) == PFX_I32;
    }

    pub inline fn asI32(self: NanBox64) i32 {
        return @bitCast(@as(u32, @truncate(self.bits)));
    }

    pub inline fn isManagedPtr(self: NanBox64) bool {
        return self.bits >= PFX_PTR_REF;
    }

    pub inline fn asManagedPtr(self: NanBox64) ?*gc_mod.GcObject {
        if (!self.isManagedPtr()) return null;
        const addr: usize = @intCast(self.bits & PAYLOAD_MASK_48);
        return if (addr == 0) null else @ptrFromInt(addr);
    }

    pub inline fn fromTypedVal(tv: TypedVal) NanBox64 {
        return switch (tv.tag) {
            .@"undefined" => undef(),
            .@"null" => nil(),
            .bool => fromBool(tv.payload != 0),
            .i32 => fromI32(@bitCast(@as(u32, @truncate(tv.payload)))),
            .u32 => fromU32(@truncate(tv.payload)),
            .f32 => fromF32Bits(@truncate(tv.payload)),
            .f64 => fromF64(@bitCast(tv.payload)),
            .ref, .string, .array, .map, .set, .closure, .span => fromManagedPtr(tv.tag, tv.obj_ptr),
            else => undef(),
        };
    }

    pub inline fn toTypedVal(self: NanBox64) TypedVal {
        if (self.isF64()) return .{ .tag = .f64, .payload = self.bits, .obj_ptr = null };
        if (self.bits == PFX_UNDEF) return TypedVal.undef();
        if (self.bits == PFX_NULL) return .{ .tag = .@"null", .payload = 0, .obj_ptr = null };
        const hi16: u64 = self.bits & 0xffff_0000_0000_0000;
        if (hi16 == PFX_I32) return .{ .tag = .i32, .payload = @as(u32, @truncate(self.bits)), .obj_ptr = null };
        if (hi16 == PFX_U32) return .{ .tag = .u32, .payload = @as(u32, @truncate(self.bits)), .obj_ptr = null };
        if (hi16 == PFX_F32) return .{ .tag = .f32, .payload = @as(u32, @truncate(self.bits)), .obj_ptr = null };
        if ((self.bits & 0xffff_ffff_0000_0000) == PFX_BOOL) return .{ .tag = .bool, .payload = self.bits & 1, .obj_ptr = null };
        if (self.asManagedPtr()) |obj| {
            const tag: ValTag = if (hi16 == PFX_PTR_REF) .ref else if (hi16 == PFX_PTR_STR) .string else if (hi16 == PFX_PTR_ARR) .array else switch (obj.getKind()) {
                .map_obj => .map,
                .set_obj => .set,
                .closure_obj, .closure_env => .closure,
                .span_obj => .span,
                .string_obj => .string,
                .array_backing => .array,
                else => .ref,
            };
            return .{ .tag = tag, .payload = obj.getExistingStableId(), .obj_ptr = obj };
        }
        return TypedVal.undef();
    }
};

/// Heap-backed 2-plane register frame used ONLY when contiguous `VmRegFile` overflows.
pub const OverflowRegFrame = struct {
    scalars: []align(16) u64,
    tags: []ValTag,
    prev: ?*OverflowRegFrame = null,

    pub fn alloc(allocator: std.mem.Allocator, reg_count: usize) !OverflowRegFrame {
        const sc = try allocator.alignedAlloc(u64, .@"16", reg_count);
        errdefer allocator.free(sc);
        const tg = try allocator.alloc(ValTag, reg_count);
        errdefer allocator.free(tg);
        @memset(sc, 0);
        @memset(tg, .@"undefined");
        return .{ .scalars = sc, .tags = tg, .prev = null };
    }

    pub fn free(self: *OverflowRegFrame, allocator: std.mem.Allocator) void {
        allocator.free(self.scalars);
        allocator.free(self.tags);
    }
};

/// Active VM frame descriptor tracked for O(1) pure-scalar GC skip and `@ctz` sparse root scan.
pub const ActiveRegFrame = struct {
    base: usize,
    may_hold_ref: *const RefBitSet,
    overflow: ?*OverflowRegFrame = null,
    reg_count: u16,
    inline_mask_idx: u16 = 0xFFFF,
    is_pure_scalar_frame: bool,
    is_overflow: bool = false,
    vreg_base: usize = 0,
    vreg_stride: u16 = 0,
};

/// Instrumentation counters for GC VM root scanning (O(1) frame skip & slot-scan reduction).
pub const GcScanStats = struct {
    frames_visited: u64 = 0,
    frames_skipped_pure_scalar: u64 = 0,
    slots_scanned: u64 = 0,
    roots_updated: u64 = 0,
    total_live_slots: u64 = 0,
};

/// Zero-copy argument source for VM calls: direct 2-plane slice for VM-to-VM calls,
/// or `[]const TypedVal` at external C-ABI / eval_bytecode / hot-dispatch boundaries.
pub const CallArgs = union(enum) {
    typed: []const TypedVal,
    frame_slice: struct {
        scalars: [*]const u64,
        tags: [*]const ValTag,
        count: usize,
        is_pure_scalar_caller: bool = false,
        prepend_env: bool = false,
        env_obj: ?*gc_mod.GcObject = null,
    },
    unboxed_slice: struct {
        scalars: ?[*]const u64,
        scalar_count: usize,
        vregs: ?[*]const [4]f32,
        vreg_count: usize,
        param_count: usize,
        vreg_map: []const u16,
        param_tags: ?[*]const ValTag = null,
        param_ref_mask: u64 = 0,
        fallback_ref_mask: u64 = 0,
    },

    pub inline fn totalCount(self: CallArgs) usize {
        return switch (self) {
            .typed => |s| s.len,
            .frame_slice => |fs| fs.count + (if (fs.prepend_env) @as(usize, 1) else 0),
            .unboxed_slice => |us| us.param_count,
        };
    }
};

pub const EntryArgCopyResult = struct {
    entry_ref_mask: u64 = 0,
    has_high_ref: bool = false,
    copied: usize = 0,
};

pub const MaterializedArgs = struct {
    slice: []const TypedVal,
    heap: ?[]TypedVal = null,

    pub fn deinit(self: *MaterializedArgs, allocator: std.mem.Allocator) void {
        if (self.heap) |h| allocator.free(h);
        self.heap = null;
    }
};

/// Lightweight 2-plane register view bound to the active VM frame (9 B/slot),
/// plus optional handle to the lazy 3rd 16B `vregs[]` plane for escape/unbox boundaries.
pub const RegFrame = struct {
    scalars: [*]u64,
    tags: [*]ValTag,
    len: usize,
    may_hold_ref: *const RefBitSet,
    is_pure_scalar: bool,
    vreg_file: ?*VmRegFile = null,
    vreg_base: usize = 0,
    vreg_map: []const u16 = &.{},
    vec_store: ?*rt_mod.vec_math.VecStore = null,

    pub inline fn readRaw(self: RegFrame, slot: u16) u64 {
        return self.scalars[slot];
    }

    pub inline fn readTag(self: RegFrame, slot: u16) ValTag {
        return self.tags[slot];
    }

    pub inline fn readI32(self: RegFrame, slot: u16) i32 {
        return @bitCast(@as(u32, @truncate(self.scalars[slot])));
    }

    pub inline fn readU32(self: RegFrame, slot: u16) u32 {
        return @truncate(self.scalars[slot]);
    }

    pub inline fn readI64(self: RegFrame, slot: u16) i64 {
        const raw = self.scalars[slot];
        return switch (self.tags[slot]) {
            .i64, .u64 => @bitCast(raw),
            .u32 => @intCast(@as(u32, @truncate(raw))),
            else => @intCast(@as(i32, @bitCast(@as(u32, @truncate(raw))))),
        };
    }

    pub inline fn readU64(self: RegFrame, slot: u16) u64 {
        const raw = self.scalars[slot];
        return switch (self.tags[slot]) {
            .u64, .i64 => raw,
            .u32 => @as(u32, @truncate(raw)),
            else => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw)))))),
        };
    }

    pub inline fn readF32(self: RegFrame, slot: u16) f32 {
        return @bitCast(@as(u32, @truncate(self.scalars[slot])));
    }

    pub inline fn readF64(self: RegFrame, slot: u16) f64 {
        const raw = self.scalars[slot];
        return switch (self.tags[slot]) {
            .f64 => @bitCast(raw),
            .f32 => @floatCast(@as(f32, @bitCast(@as(u32, @truncate(raw))))),
            .i64 => @floatFromInt(@as(i64, @bitCast(raw))),
            .u64 => @floatFromInt(raw),
            .u32 => @floatFromInt(@as(u32, @truncate(raw))),
            else => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw))))),
        };
    }

    /// Strict UAF-safe managed reference getter: verifies BOTH `tag.isManagedRef()` and non-zero pointer.
    pub inline fn getManagedObj(self: RegFrame, slot: u16) ?*gc_mod.GcObject {
        if (!self.tags[slot].isManagedRef()) return null;
        return ptrFromRaw(self.scalars[slot]);
    }

    /// Strict UAF-safe managed reference getter requiring an exact `ValTag`.
    pub inline fn getManagedObjWithTag(self: RegFrame, slot: u16, expected: ValTag) ?*gc_mod.GcObject {
        if (self.tags[slot] != expected) return null;
        return ptrFromRaw(self.scalars[slot]);
    }

    /// Strict UAF-safe managed string getter.
    pub inline fn getStringObj(self: RegFrame, slot: u16) ?*gc_mod.GcObject {
        if (self.tags[slot] != .string) return null;
        const obj = ptrFromRaw(self.scalars[slot]) orelse return null;
        if (obj.isCompact() or obj.kind != .string_obj) return null;
        return obj;
    }

    /// Write any non-managed value (scalar/bool/null/undef/value-plane handle) in 2 branchless stores.
    pub inline fn writeScalar(self: RegFrame, dst: u16, tag: ValTag, bits: u64) void {
        std.debug.assert(!tag.isManagedRef());
        self.scalars[dst] = bits;
        self.tags[dst] = tag;
    }

    pub inline fn writeI32(self: RegFrame, dst: u16, v: i32) void {
        self.writeScalar(dst, .i32, @as(u32, @bitCast(v)));
    }

    pub inline fn writeU32(self: RegFrame, dst: u16, v: u32) void {
        self.writeScalar(dst, .u32, v);
    }

    pub inline fn writeI64(self: RegFrame, dst: u16, v: i64) void {
        self.writeScalar(dst, .i64, @bitCast(v));
    }

    pub inline fn writeU64(self: RegFrame, dst: u16, v: u64) void {
        self.writeScalar(dst, .u64, v);
    }

    pub inline fn writeBool(self: RegFrame, dst: u16, v: bool) void {
        self.writeScalar(dst, .bool, if (v) 1 else 0);
    }

    pub inline fn writeF32Bits(self: RegFrame, dst: u16, bits: u32) void {
        self.writeScalar(dst, .f32, bits);
    }

    pub inline fn writeF64Bits(self: RegFrame, dst: u16, bits: u64) void {
        self.writeScalar(dst, .f64, bits);
    }

    pub inline fn writeF64(self: RegFrame, dst: u16, v: f64) void {
        self.writeScalar(dst, .f64, @bitCast(v));
    }

    pub inline fn writeNull(self: RegFrame, dst: u16) void {
        self.writeScalar(dst, .@"null", 0);
    }

    pub inline fn writeUndef(self: RegFrame, dst: u16) void {
        self.writeScalar(dst, .@"undefined", 0);
    }

    /// Write a managed `GcObject*` directly into `scalars[dst]` as `@intFromPtr(obj)` (non-zero for truthiness).
    pub inline fn writeRef(self: RegFrame, dst: u16, tag: ValTag, obj: *gc_mod.GcObject) void {
        std.debug.assert(tag.isManagedRef());
        std.debug.assert(!self.is_pure_scalar and self.may_hold_ref.isSet(dst));
        self.scalars[dst] = @intFromPtr(obj);
        self.tags[dst] = tag;
    }

    /// Update an existing managed reference slot in place after a GC-relocating runtime call.
    pub inline fn updateRefPtr(self: RegFrame, slot: u16, obj: ?*gc_mod.GcObject) void {
        self.scalars[slot] = rawFromPtr(obj);
    }

    /// Copy register `src` into `dst` across both planes (and 16B `vregs[]` when wide vector).
    pub inline fn mov(self: RegFrame, dst: u16, src: u16) void {
        const tag = self.tags[src];
        if (isWideVecTag(tag) and isInlineVregRaw(self.scalars[src])) {
            if (self.vreg_file) |vf| {
                if (dst < self.vreg_map.len and self.vreg_map[dst] != NO_VREG) {
                    const src_abs = inlineVregAbsIdx(self.scalars[src]);
                    const dst_abs = self.vreg_base + self.vreg_map[dst];
                    const n = vregSlotCountForTag(tag);
                    if (src_abs + n <= vf.vregs.len and dst_abs + n <= vf.vregs.len) {
                        var k: usize = 0;
                        while (k < n) : (k += 1) vf.vregs[dst_abs + k] = vf.vregs[src_abs + k];
                        self.scalars[dst] = packInlineVregRaw(dst_abs);
                        self.tags[dst] = tag;
                        return;
                    }
                }
            }
        }
        self.scalars[dst] = self.scalars[src];
        self.tags[dst] = tag;
    }

    /// Materialize a boundary `TypedVal` from register `slot` (lazily flushing inline `vregs[]` into `vec_store`).
    pub inline fn toTypedVal(self: RegFrame, slot: u16) TypedVal {
        const tag = self.tags[slot];
        if (tag.isManagedRef()) {
            const p = ptrFromRaw(self.scalars[slot]);
            return .{
                .tag = tag,
                .payload = if (p) |o| o.getExistingStableId() else 0,
                .obj_ptr = p,
            };
        }
        const raw = self.scalars[slot];
        if (isWideVecTag(tag) and isInlineVregRaw(raw)) {
            if (self.vreg_file) |vf| {
                if (self.vec_store) |vs| {
                    const handle = vf.materializeInlineVecToStore(vs, tag, raw) catch 0;
                    return .{ .tag = tag, .payload = handle, .obj_ptr = null };
                }
            }
        }
        return .{
            .tag = tag,
            .payload = raw,
            .obj_ptr = null,
        };
    }

    /// Store a `TypedVal` into `dst` (unboxing wide vectors directly into `vregs[]` when mapped).
    pub inline fn fromTypedVal(self: RegFrame, dst: u16, val: TypedVal) void {
        if (val.tag.isManagedRef()) {
            if (val.obj_ptr) |obj| {
                self.writeRef(dst, val.tag, obj);
            } else {
                self.scalars[dst] = 0;
                self.tags[dst] = val.tag;
            }
            return;
        }
        if (isWideVecTag(val.tag)) {
            if (self.vreg_file) |vf| {
                if (dst < self.vreg_map.len and self.vreg_map[dst] != NO_VREG) {
                    const dst_abs = self.vreg_base + self.vreg_map[dst];
                    if (isInlineVregRaw(val.payload)) {
                        const src_abs = inlineVregAbsIdx(val.payload);
                        const n = vregSlotCountForTag(val.tag);
                        if (src_abs + n <= vf.vregs.len and dst_abs + n <= vf.vregs.len) {
                            var k: usize = 0;
                            while (k < n) : (k += 1) vf.vregs[dst_abs + k] = vf.vregs[src_abs + k];
                            self.writeScalar(dst, val.tag, packInlineVregRaw(dst_abs));
                            return;
                        }
                    } else if (self.vec_store) |vs| {
                        if (vf.unboxStoreVecInto(vs, val.tag, val.payload, dst_abs)) {
                            self.writeScalar(dst, val.tag, packInlineVregRaw(dst_abs));
                            return;
                        }
                    }
                }
            }
        }
        const bits: u64 = switch (val.tag) {
            .i32, .u32, .f32 => @as(u32, @truncate(val.payload)),
            else => val.payload,
        };
        self.writeScalar(dst, val.tag, bits);
    }

    /// Convert register `slot` directly to `rt_mod.TsfgVal` (lazily flushing inline `vregs[]` on escape).
    pub inline fn toTsfgVal(self: RegFrame, slot: u16) rt_mod.TsfgVal {
        const tag = self.tags[slot];
        if (tag.isManagedRef()) {
            const raw_ptr = self.scalars[slot];
            const p = ptrFromRaw(raw_ptr);
            return .{
                .tag = @intFromEnum(tag),
                .flags = 0,
                .aux = if (p) |o| (if (o.isCompact()) 0 else o.aux_u32) else 0,
                .payload = raw_ptr,
            };
        }
        const raw = self.scalars[slot];
        if (isWideVecTag(tag) and isInlineVregRaw(raw)) {
            if (self.vreg_file) |vf| {
                if (self.vec_store) |vs| {
                    const handle = vf.materializeInlineVecToStore(vs, tag, raw) catch 0;
                    return .{
                        .tag = @intFromEnum(tag),
                        .flags = 0,
                        .aux = 0,
                        .payload = handle,
                    };
                }
            }
        }
        return .{
            .tag = @intFromEnum(tag),
            .flags = 0,
            .aux = 0,
            .payload = raw,
        };
    }

    /// Store a `rt_mod.TsfgVal` directly into `dst` (unboxing wide vectors into `vregs[]` when mapped).
    pub inline fn fromTsfgVal(self: RegFrame, dst: u16, val: rt_mod.TsfgVal) void {
        const tag = std.enums.fromInt(ValTag, val.tag) orelse .@"undefined";
        if (tag.isManagedRef()) {
            if (val.asGcPtr()) |obj| {
                self.writeRef(dst, tag, obj);
            } else {
                self.scalars[dst] = 0;
                self.tags[dst] = tag;
            }
            return;
        }
        if (isWideVecTag(tag)) {
            if (self.vreg_file) |vf| {
                if (dst < self.vreg_map.len and self.vreg_map[dst] != NO_VREG) {
                    const dst_abs = self.vreg_base + self.vreg_map[dst];
                    if (isInlineVregRaw(val.payload)) {
                        const src_abs = inlineVregAbsIdx(val.payload);
                        const n = vregSlotCountForTag(tag);
                        if (src_abs + n <= vf.vregs.len and dst_abs + n <= vf.vregs.len) {
                            var k: usize = 0;
                            while (k < n) : (k += 1) vf.vregs[dst_abs + k] = vf.vregs[src_abs + k];
                            self.writeScalar(dst, tag, packInlineVregRaw(dst_abs));
                            return;
                        }
                    } else if (self.vec_store) |vs| {
                        if (vf.unboxStoreVecInto(vs, tag, val.payload, dst_abs)) {
                            self.writeScalar(dst, tag, packInlineVregRaw(dst_abs));
                            return;
                        }
                    }
                }
            }
        }
        const bits: u64 = switch (tag) {
            .i32, .u32, .f32 => @as(u32, @truncate(val.payload)),
            else => val.payload,
        };
        self.writeScalar(dst, tag, bits);
    }

    /// Build a zero-copy VM-to-VM `CallArgs` view referencing `[start .. start + count)`.
    pub inline fn asCallArgs(self: RegFrame, start: u16, count: u16) CallArgs {
        return .{ .frame_slice = .{
            .scalars = self.scalars + start,
            .tags = self.tags + start,
            .count = count,
            .is_pure_scalar_caller = self.is_pure_scalar,
        } };
    }

    /// Build a zero-copy closure `CallArgs` view referencing `[start .. start + count)` with optional prepended env.
    pub inline fn asClosureCallArgs(
        self: RegFrame,
        start: u16,
        count: u16,
        prepend_env: bool,
        env_obj: ?*gc_mod.GcObject,
    ) CallArgs {
        return .{ .frame_slice = .{
            .scalars = self.scalars + start,
            .tags = self.tags + start,
            .count = count,
            .is_pure_scalar_caller = self.is_pure_scalar and !prepend_env,
            .prepend_env = prepend_env,
            .env_obj = env_obj,
        } };
    }

    /// Cold boundary helper: materialize `[start .. start + count)` as `[]const TypedVal` ONLY for
    /// `HotDispatchHook` / `HostFnHook` / `patch_native`.
    pub fn materializeTypedArgs(
        self: RegFrame,
        start: u16,
        count: u16,
        stack_buf: []TypedVal,
        allocator: std.mem.Allocator,
    ) !MaterializedArgs {
        const n: usize = count;
        if (n == 0) return .{ .slice = &.{} };
        if (n <= stack_buf.len) {
            for (0..n) |i| {
                stack_buf[i] = self.toTypedVal(start + @as(u16, @intCast(i)));
            }
            return .{ .slice = stack_buf[0..n], .heap = null };
        }
        const heap = try allocator.alloc(TypedVal, n);
        for (0..n) |i| {
            heap[i] = self.toTypedVal(start + @as(u16, @intCast(i)));
        }
        return .{ .slice = heap, .heap = heap };
    }
};

/// Persistent 3-plane SoA register file owned by `VmInstance`:
///   - `scalars` + `tags` (`9 B/slot`, always allocated; `Vec2f` stays 64-bit inline here)
///   - `vregs` (`16 B/slot`, lazily allocated ONLY when a function has `vreg_stride > 0`;
///     holds `Vec3f`/`Vec4f`/`Quatf` in 1 slot and `Mat4f` in 4 contiguous column slots;
///     NEVER scanned by `GenGc.visitRoots`!).
pub const VmRegFile = struct {
    scalars: []align(16) u64,
    tags: []ValTag,
    sp: usize = 0,
    vregs: []align(16) [4]f32 = &.{},
    vreg_sp: usize = 0,
    frames: std.ArrayList(ActiveRegFrame) = .empty,
    inline_masks: std.ArrayList(RefBitSet) = .empty,
    gc_stats: GcScanStats = .{},

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !VmRegFile {
        const aligned_cap = (capacity + 1) & ~@as(usize, 1);
        const sc = try allocator.alignedAlloc(u64, .@"16", aligned_cap);
        errdefer allocator.free(sc);
        const tg = try allocator.alloc(ValTag, aligned_cap);
        errdefer allocator.free(tg);

        var frames: std.ArrayList(ActiveRegFrame) = .empty;
        errdefer frames.deinit(allocator);
        try frames.ensureTotalCapacity(allocator, 128);

        @memset(sc, 0);
        @memset(tg, .@"undefined");

        return .{
            .scalars = sc,
            .tags = tg,
            .sp = 0,
            .vregs = &.{},
            .vreg_sp = 0,
            .frames = frames,
            .inline_masks = .empty,
            .gc_stats = .{},
        };
    }

    pub fn deinit(self: *VmRegFile, allocator: std.mem.Allocator) void {
        self.frames.deinit(allocator);
        self.inline_masks.deinit(allocator);
        if (self.vregs.len > 0) allocator.free(self.vregs);
        allocator.free(self.scalars);
        allocator.free(self.tags);
    }

    /// Lazily allocate or grow the 16B-aligned vector plane (never breaks existing indices).
    pub noinline fn ensureVregCapacity(self: *VmRegFile, allocator: std.mem.Allocator, needed: usize) !void {
        if (needed <= self.vregs.len) {
            assertVregsAligned(self.vregs);
            return;
        }
        const grown = if (self.vregs.len == 0) DEFAULT_VREG_STACK_SLOTS else self.vregs.len * 2;
        const new_cap = @max(needed, grown);
        const new_buf = try allocator.alignedAlloc([4]f32, .@"16", new_cap);
        std.debug.assert((@intFromPtr(new_buf.ptr) & 0xF) == 0);
        const live = @min(self.vreg_sp, self.vregs.len);
        if (live > 0) @memcpy(new_buf[0..live], self.vregs[0..live]);
        @memset(new_buf[live..], .{ 0.0, 0.0, 0.0, 0.0 });
        if (self.vregs.len > 0) allocator.free(self.vregs);
        self.vregs = new_buf;
    }

    /// Snapshot `vregs[vreg_base .. vreg_base + vreg_stride]` on stackless coroutine suspend.
    pub fn snapshotVregs(
        self: *const VmRegFile,
        allocator: std.mem.Allocator,
        vreg_base: usize,
        vreg_stride: u16,
    ) !CoroVregSnapshot {
        if (vreg_stride == 0) return .{};
        assertVregsAligned(self.vregs);
        const end = vreg_base + vreg_stride;
        if (end > self.vregs.len) return error.OutOfMemory;
        const copy = try allocator.alignedAlloc([4]f32, .@"16", vreg_stride);
        std.debug.assert((@intFromPtr(copy.ptr) & 0xF) == 0);
        @memcpy(copy, self.vregs[vreg_base..end]);
        return .{ .slots = copy };
    }

    /// Restore a saved `CoroVregSnapshot` into `vregs[vreg_base .. vreg_base + vreg_stride]` on resume.
    pub fn restoreVregs(
        self: *VmRegFile,
        allocator: std.mem.Allocator,
        vreg_base: usize,
        vreg_stride: u16,
        snap: CoroVregSnapshot,
    ) !void {
        if (vreg_stride == 0) return;
        const end = vreg_base + vreg_stride;
        if (end > self.vregs.len) try self.ensureVregCapacity(allocator, end);
        assertVregsAligned(self.vregs);
        std.debug.assert(snap.slots.len == vreg_stride);
        @memcpy(self.vregs[vreg_base..end], snap.slots);
        if (end > self.vreg_sp) self.vreg_sp = end;
    }

    /// Materialize an inline `vregs[]` wide vector into `VecStore` ONLY at escape boundaries.
    pub fn materializeInlineVecToStore(
        self: *const VmRegFile,
        store: *rt_mod.vec_math.VecStore,
        tag: ValTag,
        raw: u64,
    ) rt_mod.vec_math.RuntimeError!u64 {
        if (!isInlineVregRaw(raw)) return raw;
        assertVregsAligned(self.vregs);
        const abs = inlineVregAbsIdx(raw);
        return switch (tag) {
            .vec3f => blk: {
                if (abs >= self.vregs.len) return error.InvalidHandle;
                const s = self.vregs[abs];
                break :blk store.storeVec4Pinned(.{ .x = s[0], .y = s[1], .z = s[2], .w = 0.0 });
            },
            .vec4f => blk: {
                if (abs >= self.vregs.len) return error.InvalidHandle;
                break :blk store.storeVec4Pinned(vregToVec4(self.vregs[abs]));
            },
            .quatf => blk: {
                if (abs >= self.vregs.len) return error.InvalidHandle;
                const s = self.vregs[abs];
                break :blk store.storeVec4Pinned(.{ .x = s[0], .y = s[1], .z = s[2], .w = s[3] });
            },
            .mat4f => blk: {
                if (abs + 4 > self.vregs.len) return error.InvalidHandle;
                break :blk store.storeMat4Pinned(.{
                    .c0 = vregToVec4(self.vregs[abs + 0]),
                    .c1 = vregToVec4(self.vregs[abs + 1]),
                    .c2 = vregToVec4(self.vregs[abs + 2]),
                    .c3 = vregToVec4(self.vregs[abs + 3]),
                });
            },
            else => error.InvalidHandle,
        };
    }

    /// Canonicalize f32 NaN to positive quiet NaN (`0x7FC0_0000`).
    inline fn canonF32(v: f32) f32 {
        return if (std.math.isNan(v)) @bitCast(@as(u32, 0x7FC0_0000)) else v;
    }

    /// Unpack a `VecStore` handle into contiguous `[4]f32` slots (`.vec3f` lane 3 cleared to `0.0`).
    pub fn unpackVecStoreToSlots(
        store: *rt_mod.vec_math.VecStore,
        tag: ValTag,
        handle: u64,
        dst: [*][4]f32,
    ) bool {
        return switch (tag) {
            .vec3f => blk: {
                const v = store.loadVec3(handle) catch break :blk false;
                dst[0] = .{ canonF32(v.x), canonF32(v.y), canonF32(v.z), 0.0 };
                break :blk true;
            },
            .vec4f => blk: {
                const v = store.loadVec4(handle) catch break :blk false;
                dst[0] = .{ canonF32(v.x), canonF32(v.y), canonF32(v.z), canonF32(v.w) };
                break :blk true;
            },
            .quatf => blk: {
                const q = store.loadQuat(handle) catch break :blk false;
                dst[0] = .{ canonF32(q.x), canonF32(q.y), canonF32(q.z), canonF32(q.w) };
                break :blk true;
            },
            .mat4f => blk: {
                const m = store.loadMat4(handle) catch break :blk false;
                dst[0] = .{ canonF32(m.c0.x), canonF32(m.c0.y), canonF32(m.c0.z), canonF32(m.c0.w) };
                dst[1] = .{ canonF32(m.c1.x), canonF32(m.c1.y), canonF32(m.c1.z), canonF32(m.c1.w) };
                dst[2] = .{ canonF32(m.c2.x), canonF32(m.c2.y), canonF32(m.c2.z), canonF32(m.c2.w) };
                dst[3] = .{ canonF32(m.c3.x), canonF32(m.c3.y), canonF32(m.c3.z), canonF32(m.c3.w) };
                break :blk true;
            },
            else => false,
        };
    }

    /// Pack contiguous `[4]f32` slots into a `VecStore` handle (`.vec3f` lane 3 cleared to `0.0`).
    pub fn storeVecSlotsToStore(
        store: *rt_mod.vec_math.VecStore,
        tag: ValTag,
        src: [*]const [4]f32,
    ) ?u64 {
        return switch (tag) {
            .vec3f => store.storeVec3(.{ .x = canonF32(src[0][0]), .y = canonF32(src[0][1]), .z = canonF32(src[0][2]), ._pad = 0.0 }) catch null,
            .vec4f => store.storeVec4(.{ .x = canonF32(src[0][0]), .y = canonF32(src[0][1]), .z = canonF32(src[0][2]), .w = canonF32(src[0][3]) }) catch null,
            .quatf => store.storeQuat(.{ .x = canonF32(src[0][0]), .y = canonF32(src[0][1]), .z = canonF32(src[0][2]), .w = canonF32(src[0][3]) }) catch null,
            .mat4f => store.storeMat4(.{
                .c0 = .{ .x = canonF32(src[0][0]), .y = canonF32(src[0][1]), .z = canonF32(src[0][2]), .w = canonF32(src[0][3]) },
                .c1 = .{ .x = canonF32(src[1][0]), .y = canonF32(src[1][1]), .z = canonF32(src[1][2]), .w = canonF32(src[1][3]) },
                .c2 = .{ .x = canonF32(src[2][0]), .y = canonF32(src[2][1]), .z = canonF32(src[2][2]), .w = canonF32(src[2][3]) },
                .c3 = .{ .x = canonF32(src[3][0]), .y = canonF32(src[3][1]), .z = canonF32(src[3][2]), .w = canonF32(src[3][3]) },
            }) catch null,
            else => null,
        };
    }

    /// Unbox a `VecStore` handle into `vregs[dst_abs ..]` (zero allocations).
    pub fn unboxStoreVecInto(
        self: *VmRegFile,
        store: *rt_mod.vec_math.VecStore,
        tag: ValTag,
        handle: u64,
        dst_abs: usize,
    ) bool {
        const n = vregSlotCountForTag(tag);
        if (n == 0 or dst_abs + n > self.vregs.len) return false;
        if (isInlineVregRaw(handle)) {
            const src_abs = inlineVregAbsIdx(handle);
            if (src_abs + n > self.vregs.len) return false;
            var k: usize = 0;
            while (k < n) : (k += 1) self.vregs[dst_abs + k] = self.vregs[src_abs + k];
            return true;
        }
        assertVregsAligned(self.vregs);
        return unpackVecStoreToSlots(store, tag, handle, self.vregs[dst_abs..].ptr);
    }

    /// Copy wide-vector arguments into callee `vregs[callee_vreg_base ..]` using `vreg_map`.
    /// Pure scalar / Vec2f-only callees (`vreg_stride == 0`) return immediately with zero work.
    pub fn copyOrUnboxVectorArgs(
        self: *VmRegFile,
        store: *rt_mod.vec_math.VecStore,
        c_vals: [*]u64,
        c_tags: [*]const ValTag,
        copied: usize,
        callee_vreg_base: usize,
        callee_vreg_map: []const u16,
        callee_vreg_param_mask: u64,
    ) void {
        if (copied == 0 or callee_vreg_map.len == 0) return;
        const lim = @min(copied, callee_vreg_map.len);
        if (lim <= 64 and callee_vreg_param_mask == 0) return;
        var k: usize = 0;
        while (k < lim) : (k += 1) {
            if (k < 64 and ((callee_vreg_param_mask >> @intCast(k)) & 1) == 0) continue;
            const dst_v = callee_vreg_map[k];
            if (dst_v == NO_VREG) continue;
            const tg = c_tags[k];
            if (!isWideVecTag(tg)) continue;
            const dst_abs = callee_vreg_base + dst_v;
            if (self.unboxStoreVecInto(store, tg, c_vals[k], dst_abs)) {
                c_vals[k] = packInlineVregRaw(dst_abs);
            }
        }
    }

    pub inline fn resetGcStats(self: *VmRegFile) void {
        self.gc_stats = .{};
    }

    pub inline fn maskPtrFor(self: *const VmRegFile, af: *const ActiveRegFrame) *const RefBitSet {
        return if (af.inline_mask_idx != 0xFFFF) &self.inline_masks.items[af.inline_mask_idx] else af.may_hold_ref;
    }

    pub inline fn maskPtrAt(self: *const VmRegFile, frame_idx: usize) *const RefBitSet {
        return self.maskPtrFor(&self.frames.items[frame_idx]);
    }

    pub noinline fn pushInlineMask(self: *VmRegFile, allocator: std.mem.Allocator, mask: RefBitSet) !u16 {
        const idx: u16 = @intCast(self.inline_masks.items.len);
        try self.inline_masks.append(allocator, mask);
        return idx;
    }

    pub inline fn popInlineMask(self: *VmRegFile, idx: u16) void {
        if (idx != 0xFFFF and idx < self.inline_masks.items.len) {
            self.inline_masks.shrinkRetainingCapacity(idx);
        }
    }

    /// Clear ONLY `may_hold_ref` tags on frame exit so no stale managed-ref tag persists above `sp`
    /// or across overlapped call windows. Pure-scalar frames execute zero writes (O(1) no-op).
    pub inline fn clearFrameRefsOnExit(frame: RegFrame) void {
        if (frame.is_pure_scalar) return;
        const word_bits: usize = @bitSizeOf(RefBitSet.MaskInt);
        if (frame.len <= word_bits) {
            var w = frame.may_hold_ref.masks[0];
            while (w != 0) {
                const bit: usize = @ctz(w);
                w &= w - 1;
                if (bit >= frame.len) return;
                frame.tags[bit] = .@"undefined";
            }
            return;
        }
        for (frame.may_hold_ref.masks, 0..) |word_init, wi| {
            if (wi * word_bits >= frame.len) return;
            var w = word_init;
            while (w != 0) {
                const bit: usize = @ctz(w);
                w &= w - 1;
                const r = wi * word_bits + bit;
                if (r >= frame.len) return;
                frame.tags[r] = .@"undefined";
            }
        }
    }

    /// Copy `call_args` into callee 2-plane frame (`scalars`, `tags`) with zero-copy `@memcpy`
    /// for VM-to-VM calls, recording which parameter slots received non-null managed references.
    pub fn copyCallArgsIntoFrame(
        dst_scalars: [*]u64,
        dst_tags: [*]ValTag,
        param_count: u16,
        call_args: CallArgs,
    ) EntryArgCopyResult {
        var res = EntryArgCopyResult{};
        const pcnt: usize = param_count;
        switch (call_args) {
            .typed => |args| {
                const n = @min(args.len, pcnt);
                for (0..n) |i| {
                    const a = args[i];
                    dst_tags[i] = a.tag;
                    if (a.tag.isManagedRef()) {
                        dst_scalars[i] = rawFromPtr(a.obj_ptr);
                        if (a.obj_ptr != null) {
                            if (i < 64) {
                                res.entry_ref_mask |= (@as(u64, 1) << @intCast(i));
                            } else {
                                res.has_high_ref = true;
                            }
                        }
                    } else {
                        dst_scalars[i] = a.payload;
                    }
                }
                res.copied = n;
            },
            .frame_slice => |fs| {
                var offset: usize = 0;
                if (fs.prepend_env and offset < pcnt) {
                    if (fs.env_obj) |env| {
                        dst_scalars[0] = @intFromPtr(env);
                        dst_tags[0] = .ref;
                        res.entry_ref_mask |= 1;
                    } else {
                        dst_scalars[0] = 0;
                        dst_tags[0] = .@"null";
                    }
                    offset = 1;
                }
                const avail = pcnt -| offset;
                const n = @min(fs.count, avail);
                if (n > 0) {
                    @memcpy(dst_scalars[offset .. offset + n], fs.scalars[0..n]);
                    @memcpy(dst_tags[offset .. offset + n], fs.tags[0..n]);
                    if (!fs.is_pure_scalar_caller) {
                        for (0..n) |k| {
                            const slot = offset + k;
                            if (dst_tags[slot].isManagedRef() and dst_scalars[slot] != 0) {
                                if (slot < 64) {
                                    res.entry_ref_mask |= (@as(u64, 1) << @intCast(slot));
                                } else {
                                    res.has_high_ref = true;
                                }
                            }
                        }
                    }
                }
                res.copied = offset + n;
            },
            .unboxed_slice => |us| {
                const n = @min(us.param_count, pcnt);
                var s_idx: usize = 0;
                const ref_mask = if (us.param_ref_mask != 0) us.param_ref_mask else us.fallback_ref_mask;
                for (0..n) |i| {
                    const ptag_opt: ?ValTag = if (us.param_tags) |pt| pt[i] else null;
                    const is_wide_param = if (ptag_opt) |tg| isWideVecTag(tg) else false;
                    const is_vreg = (i < us.vreg_map.len and us.vreg_map[i] != NO_VREG) or is_wide_param;
                    if (is_vreg) {
                        dst_tags[i] = ptag_opt orelse .vec4f;
                        dst_scalars[i] = 0;
                        continue;
                    }
                    const raw: u64 = if (us.scalars != null and s_idx < us.scalar_count) us.scalars.?[s_idx] else 0;
                    s_idx += 1;
                    dst_scalars[i] = raw;
                    if (ptag_opt) |tg| {
                        dst_tags[i] = tg;
                        if (tg.isManagedRef() and raw != 0) {
                            if (i < 64) {
                                res.entry_ref_mask |= (@as(u64, 1) << @intCast(i));
                            } else {
                                res.has_high_ref = true;
                            }
                        }
                    } else if (i < 64 and ((ref_mask >> @intCast(i)) & 1) != 0 and raw != 0) {
                        dst_tags[i] = .ref;
                        res.entry_ref_mask |= (@as(u64, 1) << @intCast(i));
                    } else {
                        dst_tags[i] = .i64;
                    }
                }
                res.copied = n;
            },
        }
        return res;
    }

    /// Transfer unboxed 16B `[4]f32` vector arguments directly into callee `vregs[]` when mapped,
    /// or box them into `store` (`VecStore`) when a wide-vector parameter has `NO_VREG` / `vreg_stride == 0`.
    pub fn copyUnboxedVectorArgsIntoFrame(
        self: *VmRegFile,
        store: *rt_mod.vec_math.VecStore,
        dst_scalars: [*]u64,
        dst_tags: [*]ValTag,
        copied: usize,
        callee_vreg_base: usize,
        callee_vreg_stride: u16,
        callee_vreg_map: []const u16,
        vregs_src: ?[*]const [4]f32,
        vreg_count: usize,
        param_tags: ?[*]const ValTag,
    ) bool {
        if (copied == 0 or vregs_src == null or vreg_count == 0) return true;
        const src = vregs_src.?;
        var v_cursor: usize = 0;
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            const v_idx: u16 = if (i < callee_vreg_map.len) callee_vreg_map[i] else NO_VREG;
            const ptag_opt: ?ValTag = if (param_tags) |pt| pt[i] else null;
            const is_wide_param = if (ptag_opt) |tg| isWideVecTag(tg) else false;
            if (v_idx == NO_VREG and !is_wide_param) continue;
            const tg: ValTag = ptag_opt orelse blk: {
                var next_v: u16 = callee_vreg_stride;
                var j: usize = i + 1;
                while (j < callee_vreg_map.len) : (j += 1) {
                    if (callee_vreg_map[j] != NO_VREG) {
                        next_v = callee_vreg_map[j];
                        break;
                    }
                }
                break :blk if (next_v >= v_idx + 4) .mat4f else .vec4f;
            };
            const slots = vregSlotCountForTag(tg);
            if (slots == 0) continue;
            if (v_cursor + slots > vreg_count) break;
            if (v_idx != NO_VREG and callee_vreg_stride > 0) {
                assertVregsAligned(self.vregs);
                const dst_abs = callee_vreg_base + v_idx;
                if (dst_abs + slots > self.vregs.len) break;
                var k: usize = 0;
                while (k < slots) : (k += 1) {
                    self.vregs[dst_abs + k] = src[v_cursor + k];
                }
                dst_scalars[i] = packInlineVregRaw(dst_abs);
                dst_tags[i] = tg;
            } else {
                const handle = storeVecSlotsToStore(store, tg, src + v_cursor) orelse return false;
                dst_scalars[i] = handle;
                dst_tags[i] = tg;
            }
            v_cursor += slots;
        }
        return true;
    }

    /// Fast packed `u64` tag-template initialization for pure-scalar frames (1-4 `u64` stores
    /// when `reg_count <= 32` and `overwrite_prefix` is true; preserves `0..copied` otherwise).
    pub inline fn initEntryTagsPacked(
        dst_tags: [*]ValTag,
        copied: usize,
        reg_count: usize,
        pre: *const predecode.PredecodedFunction,
        overwrite_prefix: bool,
    ) void {
        @setRuntimeSafety(false);
        const dst_u8: [*]u8 = @ptrCast(dst_tags);
        const u64_src = pre.entry_tags_u64;
        if (overwrite_prefix and reg_count <= 32 and u64_src.len * 8 >= reg_count) {
            const full_w = reg_count / 8;
            var wi: usize = 0;
            while (wi < full_w) : (wi += 1) {
                std.mem.writeInt(u64, (dst_u8 + wi * 8)[0..8], u64_src[wi], .little);
            }
            const base = full_w * 8;
            const rem = reg_count - base;
            if (rem > 0) {
                var w = u64_src[full_w];
                var bi: usize = 0;
                while (bi < rem) : (bi += 1) {
                    dst_u8[base + bi] = @truncate(w);
                    w >>= 8;
                }
            }
            return;
        }
        const et = pre.entry_tags;
        const copy_end = @min(reg_count, et.len);
        if (copied < copy_end) {
            const src_u8: [*]const u8 = @ptrCast(et.ptr);
            var ti: usize = copied;
            while (ti + 8 <= copy_end) : (ti += 8) {
                const w64 = std.mem.readInt(u64, @as(*const [8]u8, @ptrCast(src_u8 + ti)), .little);
                std.mem.writeInt(u64, @as(*[8]u8, @ptrCast(dst_u8 + ti)), w64, .little);
            }
            while (ti < copy_end) : (ti += 1) {
                dst_u8[ti] = src_u8[ti];
            }
        }
        var zi = copy_end;
        while (zi < reg_count) : (zi += 1) dst_u8[zi] = 0;
    }

    /// Initialize non-param register tags on fused frame entry using predecoded `entry_tags`,
    /// and clean any dead-on-entry static-scalar param slots (`i < copied` with `is_static_scalar`).
    pub inline fn initFusedEntryTags(
        dst_scalars: [*]u64,
        dst_tags: [*]ValTag,
        copied: usize,
        reg_count: usize,
        pre: *const predecode.PredecodedFunction,
        entry_ref_mask: *u64,
    ) void {
        if (copied < reg_count) {
            if (pre.has_uninit_scalars and (copied < pre.param_count or pre.has_uninit_nonparam_scalars)) {
                const word_bits: usize = @bitSizeOf(RefBitSet.MaskInt);
                const start_wi = copied / word_bits;
                const start_bit = copied % word_bits;
                var wi = start_wi;
                while (wi < pre.uninit_scalar_mask.masks.len) : (wi += 1) {
                    const base_r = wi * word_bits;
                    if (base_r >= reg_count) break;
                    var w = pre.uninit_scalar_mask.masks[wi];
                    if (wi == start_wi and start_bit > 0) {
                        w &= (~@as(RefBitSet.MaskInt, 0)) << @intCast(start_bit);
                    }
                    while (w != 0) {
                        const bit: usize = @ctz(w);
                        w &= w - 1;
                        const r = base_r + bit;
                        if (r >= reg_count) break;
                        dst_scalars[r] = 0;
                    }
                }
            }
            initEntryTagsPacked(dst_tags, copied, reg_count, pre, false);
        }
        if (copied > pre.param_count and pre.static_scalar_count > 0) {
            const limit = @min(copied, pre.entry_tags.len);
            const low_lim = @min(limit, 64);
            if (low_lim > 0) {
                const mask_cap: u64 = if (low_lim == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(low_lim)) - 1;
                var m: u64 = pre.is_static_scalar.masks[0] & mask_cap;
                entry_ref_mask.* &= ~m;
                while (m != 0) {
                    const i: usize = @ctz(m);
                    m &= m - 1;
                    dst_tags[i] = pre.entry_tags[i];
                }
            }
            if (limit > 64) {
                for (64..limit) |i| {
                    if (pre.is_static_scalar.isSet(i)) {
                        dst_tags[i] = pre.entry_tags[i];
                    }
                }
            }
        }
    }

    /// Dynamically promote `slot` (and its `.mov`/`.assert_non_null` closure) into `self.inline_masks`.
    pub noinline fn promoteSlotToRefInline(
        self: *VmRegFile,
        allocator: std.mem.Allocator,
        frame_idx: usize,
        func: *const bc.VerifiedFunction,
        slot: u16,
    ) *const RefBitSet {
        const active = &self.frames.items[frame_idx];
        if (active.inline_mask_idx == 0xFFFF) {
            const idx = self.pushInlineMask(allocator, active.may_hold_ref.*) catch return active.may_hold_ref;
            active.inline_mask_idx = idx;
        }
        const m = &self.inline_masks.items[active.inline_mask_idx];
        if (slot < bc.MAX_REGS) {
            m.set(slot);
            predecode.propagateRefClosure(func.unfused_ops, m);
        }
        active.is_pure_scalar_frame = false;
        return m;
    }

    /// Dynamically promote `slot` (and its `.mov`/`.assert_non_null` closure) when a call returns a managed ref.
    pub noinline fn promoteSlotToRef(
        self: *VmRegFile,
        allocator: std.mem.Allocator,
        frame_idx: usize,
        frame: *RegFrame,
        eff_mask: *RefBitSet,
        func: *const bc.VerifiedFunction,
        slot: u16,
    ) void {
        _ = eff_mask;
        const mptr = self.promoteSlotToRefInline(allocator, frame_idx, func, slot);
        frame.may_hold_ref = mptr;
        frame.is_pure_scalar = false;
    }

    /// Visit ONLY live managed-ref slots across active frames (`vregs[]` is NEVER scanned!):
    ///   - Pure-scalar frames (`is_pure_scalar_frame == true`): O(1) skipped (`0` slots scanned!).
    ///   - Mixed/ref frames: iterate ONLY set bits of `may_hold_ref` via `@ctz`, reading `*GcObject`
    ///     directly from `scalars[base + r]` when `tags[base + r].isManagedRef()` and updating
    ///     `scalars[base + r]` IN PLACE when moving GC relocates an object!
    pub fn visitRoots(
        self: *VmRegFile,
        gc: *gc_mod.GenGc,
        updater: *const fn (*gc_mod.GenGc, *?*gc_mod.GcObject) gc_mod.GcError!void,
    ) gc_mod.GcError!void {
        const word_bits: usize = @bitSizeOf(RefBitSet.MaskInt);
        for (self.frames.items, 0..) |*frame_meta, fi| {
            self.gc_stats.frames_visited += 1;
            self.gc_stats.total_live_slots += frame_meta.reg_count;
            if (frame_meta.is_pure_scalar_frame) {
                self.gc_stats.frames_skipped_pure_scalar += 1;
                continue;
            }
            const f_vals: [*]u64 = if (frame_meta.is_overflow)
                frame_meta.overflow.?.scalars.ptr
            else
                self.scalars.ptr + frame_meta.base;
            const f_tags: [*]const ValTag = if (frame_meta.is_overflow)
                frame_meta.overflow.?.tags.ptr
            else
                self.tags.ptr + frame_meta.base;
            var reg_count: usize = frame_meta.reg_count;
            if (!frame_meta.is_overflow and fi + 1 < self.frames.items.len) {
                const next_f = &self.frames.items[fi + 1];
                if (!next_f.is_overflow and next_f.base >= frame_meta.base and next_f.base < frame_meta.base + reg_count) {
                    reg_count = next_f.base - frame_meta.base;
                }
            }
            const mask = self.maskPtrFor(frame_meta);

            for (mask.masks, 0..) |word_init, wi| {
                if (wi * word_bits >= reg_count) break;
                var w = word_init;
                while (w != 0) {
                    const bit: usize = @ctz(w);
                    w &= w - 1;
                    const r = wi * word_bits + bit;
                    if (r >= reg_count) break;
                    self.gc_stats.slots_scanned += 1;
                    if (f_tags[r].isManagedRef() and f_vals[r] != 0) {
                        var obj_opt: ?*gc_mod.GcObject = @ptrFromInt(@as(usize, @intCast(f_vals[r])));
                        try updater(gc, &obj_opt);
                        f_vals[r] = rawFromPtr(obj_opt);
                        self.gc_stats.roots_updated += 1;
                    }
                }
            }
        }
    }
};
