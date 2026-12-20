// SPDX-License-Identifier: MIT
//! 3-Plane SoA VM Register File (`scalars` / `refs` / `tags`), Active Frame Root Metadata,
//! Zero-Copy VM-to-VM Argument Transfer, and O(1) Pure-Scalar GC Frame Skipping.
//!
//! Replaces 24-byte fat AoS `TypedVal` stack slots with 3 contiguous planes:
//!   - `scalars: []align(16) u64` (8 B/slot — 8 registers per 64 B cache line)
//!   - `refs:    []?*GcObject`    (8 B/slot — ALWAYS `null` for non-managed values)
//!   - `tags:    []ValTag`        (1 B/slot — exact runtime tag for unions & polymorphic ops)
//!
//! Moving-GC / Zero-UAF Invariants:
//!   1. `getManagedObj(slot)` verifies `tags[slot].isManagedRef() and refs[slot] != null`.
//!   2. Writing any non-managed value into a slot with `may_hold_ref.isSet(dst)` zeroes
//!      `refs[dst] = null` so stale pointers can never be dereferenced or traced by GC.
//!   3. For all stack slots `i >= sp`, `refs[i] == null`, so pure-scalar frames never touch
//!      `refs` on entry, execution, GC root scanning (O(1) skip), or exit.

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

/// 64-bit Canonical IEEE-754 NaN-Boxed Value Representation (Chapter 9.1 / R9 Item 5).
/// Encodes canonical `f64` values (`+qNaN = 0x7ff8_0000_0000_0000`) directly as raw 64-bit IEEE-754 bits,
/// and packs non-`f64` scalars (`i32`, `u32`, `f32`, `bool`, `null`, `undefined`) plus 48-bit canonical
/// x86-64 `*GcObject` pointers (`ref`, `closure`, `array`, `span`, `string`, `map`, `set`) into the
/// negative quiet-NaN tag space (`0xfff8_0000_0000_0000 .. 0xffff_ffff_ffff_ffff`).
pub const NanBox64 = extern struct {
    bits: u64,

    pub const QNAN_CANON: u64 = 0x7ff8_0000_0000_0000;
    pub const TAG_BASE: u64 = 0xfff8_0000_0000_0000;
    pub const PAYLOAD_MASK_48: u64 = 0x0000_ffff_ffff_ffff;
    pub const REF_MARKER_BIT: u64 = 0x0004_0000_0000_0000; // 0xfffc..0xffff reserved for managed refs & singletons

    // Non-ref scalar tag prefixes (bits 48..51 under 0xfff8..)
    pub const PFX_UNDEF: u64 = 0xfff8_0000_0000_0000;
    pub const PFX_NULL: u64 = 0xfff8_0000_0000_0001;
    pub const PFX_BOOL: u64 = 0xfff8_0001_0000_0000;
    pub const PFX_I32: u64 = 0xfff9_0000_0000_0000;
    pub const PFX_U32: u64 = 0xfffa_0000_0000_0000;
    pub const PFX_F32: u64 = 0xfffb_0000_0000_0000;
    // Managed 48-bit pointer prefixes (`0xfffc | (subtag << 48) | ptr48`)
    // subtag 0=ref, 1=string, 2=array, 3=map_or_set_or_closure_or_span (exact ValTag recovered from GcObject.kind when needed)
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
            return .{ .tag = tag, .payload = obj.id, .obj_ptr = obj };
        }
        return TypedVal.undef();
    }
};

/// Heap-backed 3-plane register frame used ONLY when contiguous `VmRegFile` overflows.
pub const OverflowRegFrame = struct {
    scalars: []align(16) u64,
    refs: []?*gc_mod.GcObject,
    tags: []ValTag,
    prev: ?*OverflowRegFrame = null,

    pub fn alloc(allocator: std.mem.Allocator, reg_count: usize) !OverflowRegFrame {
        const sc = try allocator.alignedAlloc(u64, .@"16", reg_count);
        errdefer allocator.free(sc);
        const rf = try allocator.alloc(?*gc_mod.GcObject, reg_count);
        errdefer allocator.free(rf);
        const tg = try allocator.alloc(ValTag, reg_count);
        errdefer allocator.free(tg);
        @memset(rf, null);
        return .{ .scalars = sc, .refs = rf, .tags = tg, .prev = null };
    }

    pub fn free(self: *OverflowRegFrame, allocator: std.mem.Allocator) void {
        allocator.free(self.scalars);
        allocator.free(self.refs);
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
};

/// Instrumentation counters for GC VM root scanning (O(1) frame skip & slot-scan reduction).
pub const GcScanStats = struct {
    frames_visited: u64 = 0,
    frames_skipped_pure_scalar: u64 = 0,
    slots_scanned: u64 = 0,
    roots_updated: u64 = 0,
    total_live_slots: u64 = 0,
};

/// Zero-copy argument source for VM calls: direct 3-plane slice for VM-to-VM calls,
/// or `[]const TypedVal` at external C-ABI / eval_bytecode / hot-dispatch boundaries.
pub const CallArgs = union(enum) {
    typed: []const TypedVal,
    frame_slice: struct {
        scalars: [*]const u64,
        refs: [*]const ?*gc_mod.GcObject,
        tags: [*]const ValTag,
        count: usize,
        is_pure_scalar_caller: bool = false,
        prepend_env: bool = false,
        env_obj: ?*gc_mod.GcObject = null,
    },

    pub inline fn totalCount(self: CallArgs) usize {
        return switch (self) {
            .typed => |s| s.len,
            .frame_slice => |fs| fs.count + (if (fs.prepend_env) @as(usize, 1) else 0),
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

/// Lightweight 3-plane register view bound to the active VM frame.
pub const RegFrame = struct {
    scalars: [*]u64,
    refs: [*]?*gc_mod.GcObject,
    tags: [*]ValTag,
    len: usize,
    may_hold_ref: *const RefBitSet,
    is_pure_scalar: bool,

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

    /// Strict UAF-safe managed reference getter: verifies BOTH `tag.isManagedRef()` and non-null pointer.
    pub inline fn getManagedObj(self: RegFrame, slot: u16) ?*gc_mod.GcObject {
        if (!self.tags[slot].isManagedRef()) return null;
        return self.refs[slot];
    }

    /// Strict UAF-safe managed reference getter requiring an exact `ValTag`.
    pub inline fn getManagedObjWithTag(self: RegFrame, slot: u16, expected: ValTag) ?*gc_mod.GcObject {
        if (self.tags[slot] != expected) return null;
        return self.refs[slot];
    }

    /// Strict UAF-safe managed string getter.
    pub inline fn getStringObj(self: RegFrame, slot: u16) ?*gc_mod.GcObject {
        if (self.tags[slot] != .string) return null;
        const obj = self.refs[slot] orelse return null;
        if (obj.kind != .string_obj) return null;
        return obj;
    }

    /// Write any non-managed value (scalar/bool/null/undef/value-plane handle).
    /// Enforces zero-UAF invariant: clears `refs[dst] = null` whenever `dst` may hold a ref.
    pub inline fn writeScalar(self: RegFrame, dst: u16, tag: ValTag, bits: u64) void {
        std.debug.assert(!tag.isManagedRef());
        self.scalars[dst] = bits;
        self.tags[dst] = tag;
        if (!self.is_pure_scalar and self.may_hold_ref.isSet(dst)) {
            self.refs[dst] = null;
        }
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

    /// Write a managed `GcObject*` into `dst` (populates `scalars` with non-zero `obj.id` for truthiness).
    pub inline fn writeRef(self: RegFrame, dst: u16, tag: ValTag, obj: *gc_mod.GcObject) void {
        std.debug.assert(tag.isManagedRef());
        std.debug.assert(!self.is_pure_scalar and self.may_hold_ref.isSet(dst));
        self.scalars[dst] = obj.id;
        self.refs[dst] = obj;
        self.tags[dst] = tag;
    }

    /// Update an existing managed reference slot in place after a GC-relocating runtime call.
    pub inline fn updateRefPtr(self: RegFrame, slot: u16, obj: ?*gc_mod.GcObject) void {
        self.refs[slot] = obj;
        if (obj) |p| {
            self.scalars[slot] = p.id;
        }
    }

    /// Copy register `src` into `dst` across active planes while preserving zero-UAF ref clearing.
    pub inline fn mov(self: RegFrame, dst: u16, src: u16) void {
        self.scalars[dst] = self.scalars[src];
        self.tags[dst] = self.tags[src];
        if (!self.is_pure_scalar and self.may_hold_ref.isSet(dst)) {
            self.refs[dst] = if (self.may_hold_ref.isSet(src)) self.refs[src] else null;
        }
    }

    /// Materialize a boundary `TypedVal` from register `slot`.
    pub inline fn toTypedVal(self: RegFrame, slot: u16) TypedVal {
        const tag = self.tags[slot];
        if (tag.isManagedRef()) {
            const p = self.refs[slot];
            return .{
                .tag = tag,
                .payload = if (p) |o| o.id else 0,
                .obj_ptr = p,
            };
        }
        return .{
            .tag = tag,
            .payload = self.scalars[slot],
            .obj_ptr = null,
        };
    }

    /// Store a `TypedVal` into `dst` (caller ensures `may_hold_ref` covers `dst` if `val.tag.isManagedRef()`).
    pub inline fn fromTypedVal(self: RegFrame, dst: u16, val: TypedVal) void {
        if (val.tag.isManagedRef()) {
            if (val.obj_ptr) |obj| {
                self.writeRef(dst, val.tag, obj);
            } else {
                self.scalars[dst] = 0;
                self.tags[dst] = val.tag;
                if (!self.is_pure_scalar and self.may_hold_ref.isSet(dst)) {
                    self.refs[dst] = null;
                }
            }
            return;
        }
        self.writeScalar(dst, val.tag, val.payload);
    }

    /// Convert register `slot` directly to `rt_mod.TsfgVal` without intermediate `TypedVal`.
    pub inline fn toTsfgVal(self: RegFrame, slot: u16) rt_mod.TsfgVal {
        const tag = self.tags[slot];
        if (tag.isManagedRef()) {
            const p = self.refs[slot];
            return .{
                .tag = @intFromEnum(tag),
                .flags = 0,
                .aux = if (p) |o| o.aux_u32 else 0,
                .payload = if (p) |o| @intFromPtr(o) else 0,
            };
        }
        return .{
            .tag = @intFromEnum(tag),
            .flags = 0,
            .aux = 0,
            .payload = self.scalars[slot],
        };
    }

    /// Store a `rt_mod.TsfgVal` directly into `dst`.
    pub inline fn fromTsfgVal(self: RegFrame, dst: u16, val: rt_mod.TsfgVal) void {
        const tag = std.enums.fromInt(ValTag, val.tag) orelse .@"undefined";
        if (tag.isManagedRef()) {
            if (val.asGcPtr()) |obj| {
                self.writeRef(dst, tag, obj);
            } else {
                self.scalars[dst] = 0;
                self.tags[dst] = tag;
                if (!self.is_pure_scalar and self.may_hold_ref.isSet(dst)) {
                    self.refs[dst] = null;
                }
            }
            return;
        }
        self.writeScalar(dst, tag, val.payload);
    }

    /// Build a zero-copy VM-to-VM `CallArgs` view referencing `[start .. start + count)`.
    pub inline fn asCallArgs(self: RegFrame, start: u16, count: u16) CallArgs {
        return .{ .frame_slice = .{
            .scalars = self.scalars + start,
            .refs = self.refs + start,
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
            .refs = self.refs + start,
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

/// Persistent 3-plane SoA register file owned by `VmInstance`.
pub const VmRegFile = struct {
    scalars: []align(16) u64,
    refs: []?*gc_mod.GcObject,
    tags: []ValTag,
    sp: usize = 0,
    frames: std.ArrayListUnmanaged(ActiveRegFrame) = .empty,
    inline_masks: std.ArrayListUnmanaged(RefBitSet) = .empty,
    gc_stats: GcScanStats = .{},

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !VmRegFile {
        const aligned_cap = (capacity + 1) & ~@as(usize, 1);
        const sc = try allocator.alignedAlloc(u64, .@"16", aligned_cap);
        errdefer allocator.free(sc);
        const rf = try allocator.alloc(?*gc_mod.GcObject, aligned_cap);
        errdefer allocator.free(rf);
        const tg = try allocator.alloc(ValTag, aligned_cap);
        errdefer allocator.free(tg);

        var frames: std.ArrayListUnmanaged(ActiveRegFrame) = .empty;
        errdefer frames.deinit(allocator);
        try frames.ensureTotalCapacity(allocator, 128);

        @memset(sc, 0);
        @memset(rf, null);
        @memset(tg, .@"undefined");

        return .{
            .scalars = sc,
            .refs = rf,
            .tags = tg,
            .sp = 0,
            .frames = frames,
            .inline_masks = .empty,
            .gc_stats = .{},
        };
    }

    pub fn deinit(self: *VmRegFile, allocator: std.mem.Allocator) void {
        self.frames.deinit(allocator);
        self.inline_masks.deinit(allocator);
        allocator.free(self.scalars);
        allocator.free(self.refs);
        allocator.free(self.tags);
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

    /// Clear ONLY `may_hold_ref` slots in `refs` on frame exit so `refs[i] == null` holds for all `i >= sp`.
    /// Pure-scalar frames execute zero writes (O(1) no-op).
    pub inline fn clearFrameRefsOnExit(frame: RegFrame) void {
        if (frame.is_pure_scalar) return;
        const word_bits: usize = @bitSizeOf(RefBitSet.MaskInt);
        if (frame.len <= word_bits) {
            var w = frame.may_hold_ref.masks[0];
            while (w != 0) {
                const bit: usize = @ctz(w);
                w &= w - 1;
                if (bit >= frame.len) return;
                frame.refs[bit] = null;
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
                frame.refs[r] = null;
            }
        }
    }

    /// Copy `call_args` into callee frame planes (`scalars`, `refs`, `tags`) with zero-copy `@memcpy`
    /// for VM-to-VM calls, recording which parameter slots received non-null managed references.
    pub fn copyCallArgsIntoFrame(
        dst_scalars: [*]u64,
        dst_refs: [*]?*gc_mod.GcObject,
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
                    dst_scalars[i] = a.payload;
                    dst_tags[i] = a.tag;
                    if (a.tag.isManagedRef() and a.obj_ptr != null) {
                        dst_refs[i] = a.obj_ptr;
                        if (i < 64) {
                            res.entry_ref_mask |= (@as(u64, 1) << @intCast(i));
                        } else {
                            res.has_high_ref = true;
                        }
                    } else {
                        dst_refs[i] = null;
                    }
                }
                res.copied = n;
            },
            .frame_slice => |fs| {
                var offset: usize = 0;
                if (fs.prepend_env and offset < pcnt) {
                    if (fs.env_obj) |env| {
                        dst_scalars[0] = env.id;
                        dst_refs[0] = env;
                        dst_tags[0] = .ref;
                        res.entry_ref_mask |= 1;
                    } else {
                        dst_scalars[0] = 0;
                        dst_refs[0] = null;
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
                        @memcpy(dst_refs[offset .. offset + n], fs.refs[0..n]);
                        for (0..n) |k| {
                            const slot = offset + k;
                            if (dst_tags[slot].isManagedRef() and dst_refs[slot] != null) {
                                if (slot < 64) {
                                    res.entry_ref_mask |= (@as(u64, 1) << @intCast(slot));
                                } else {
                                    res.has_high_ref = true;
                                }
                            } else {
                                dst_refs[slot] = null;
                            }
                        }
                    }
                }
                res.copied = offset + n;
            },
        }
        return res;
    }

    /// Initialize non-param register tags on fused frame entry using predecoded `entry_tags`,
    /// and clean any dead-on-entry static-scalar param slots (`i < copied` with `is_static_scalar`).
    pub inline fn initFusedEntryTags(
        dst_scalars: [*]u64,
        dst_refs: [*]?*gc_mod.GcObject,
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
            const et = pre.entry_tags;
            const copy_end = @min(reg_count, et.len);
            const dst_u8: [*]u8 = @ptrCast(dst_tags);
            if (copied < copy_end) {
                const src_u8: [*]const u8 = @ptrCast(et.ptr);
                var ti: usize = copied;
                const Vec16 = @Vector(16, u8);
                while (ti + 16 <= copy_end) : (ti += 16) {
                    const v16: Vec16 = @as(*align(1) const Vec16, @ptrCast(src_u8 + ti)).*;
                    @as(*align(1) Vec16, @ptrCast(dst_u8 + ti)).* = v16;
                }
                if (ti + 8 <= copy_end) {
                    const w64 = std.mem.readInt(u64, @as(*const [8]u8, @ptrCast(src_u8 + ti)), .little);
                    std.mem.writeInt(u64, @as(*[8]u8, @ptrCast(dst_u8 + ti)), w64, .little);
                    ti += 8;
                }
                if (ti + 4 <= copy_end) {
                    const w32 = std.mem.readInt(u32, @as(*const [4]u8, @ptrCast(src_u8 + ti)), .little);
                    std.mem.writeInt(u32, @as(*[4]u8, @ptrCast(dst_u8 + ti)), w32, .little);
                    ti += 4;
                }
                while (ti < copy_end) : (ti += 1) {
                    dst_u8[ti] = src_u8[ti];
                }
            }
            if (copy_end < reg_count) {
                var zi: usize = copy_end;
                const Vec16 = @Vector(16, u8);
                const z16: Vec16 = @splat(0);
                while (zi + 16 <= reg_count) : (zi += 16) {
                    @as(*align(1) Vec16, @ptrCast(dst_u8 + zi)).* = z16;
                }
                if (zi + 8 <= reg_count) {
                    std.mem.writeInt(u64, @as(*[8]u8, @ptrCast(dst_u8 + zi)), 0, .little);
                    zi += 8;
                }
                while (zi < reg_count) : (zi += 1) {
                    dst_u8[zi] = 0;
                }
            }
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
                    dst_refs[i] = null;
                }
            }
            if (limit > 64) {
                for (64..limit) |i| {
                    if (pre.is_static_scalar.isSet(i)) {
                        dst_tags[i] = pre.entry_tags[i];
                        dst_refs[i] = null;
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

    /// Visit ONLY live managed-ref slots across active frames:
    ///   - Pure-scalar frames (`is_pure_scalar_frame == true`): O(1) skipped (`0` slots scanned!).
    ///   - Mixed/ref frames: iterate ONLY set bits of `may_hold_ref` via `@ctz`, updating
    ///     `refs[base + r]` IN PLACE when moving GC relocates an object!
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
            const f_refs: [*]?*gc_mod.GcObject = if (frame_meta.is_overflow)
                frame_meta.overflow.?.refs.ptr
            else
                self.refs.ptr + frame_meta.base;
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
                    if (f_tags[r].isManagedRef() and f_refs[r] != null) {
                        try updater(gc, &f_refs[r]);
                        self.gc_stats.roots_updated += 1;
                    }
                }
            }
        }
    }
};
