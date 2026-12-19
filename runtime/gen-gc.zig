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

/// External handle entry updated by GC whenever a young object relocates or an object is swept.
pub const HandleHook = struct {
    ctx: *anyopaque,
    visit_fn: *const fn (ctx: *anyopaque, updater: *const fn (gc: *GenGc, slot: *?*GcObject) GcError!void, gc: *GenGc) GcError!void,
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
pub const DEFAULT_YOUNG_GC_OBJECT_THRESHOLD: usize = 16384;

pub const GenGc = struct {
    allocator: std.mem.Allocator,
    max_heap_bytes: usize,
    promotion_age: u8 = 2,
    next_id: u64 = 1,
    young_bytes: usize = 0,
    young_gc_threshold: usize = DEFAULT_YOUNG_GC_THRESHOLD_BYTES,
    young_gc_object_threshold: usize = DEFAULT_YOUNG_GC_OBJECT_THRESHOLD,
    gc_stress_mode: bool = false,
    nursery: NurseryArena = .{},
    young: std.ArrayListUnmanaged(*GcObject) = .empty,
    young_scratch: std.ArrayListUnmanaged(*GcObject) = .empty,
    young_heap_backed: std.ArrayListUnmanaged(*GcObject) = .empty,
    young_heap_backed_scratch: std.ArrayListUnmanaged(*GcObject) = .empty,
    old: std.ArrayListUnmanaged(*GcObject) = .empty,
    remembered: std.ArrayListUnmanaged(*GcObject) = .empty,
    remembered_scratch: std.ArrayListUnmanaged(*GcObject) = .empty,
    scan_queue: std.ArrayListUnmanaged(*GcObject) = .empty,
    has_uncommitted_minor: bool = false,
    gray_stack: std.ArrayListUnmanaged(*GcObject) = .empty,
    major_marking_active: bool = false,
    root_frame_top: ?*RootFrame = null,
    aot_shadow_top: ?*AotShadowFrame = null,
    c_aot_shadow_top: ?*CAotShadowFrame = null,
    /// Per-GC `LinearShadowStack` head (`u32` linear-memory pointer to `RootFrameHeader`).
    gc_shadow_top: u32 = 0,
    /// Optional static descriptor table mapping `RootFrameHeader.descriptor_id` -> slot count.
    linear_shadow_descriptors: std.AutoHashMapUnmanaged(u32, LinearShadowDescriptor) = .empty,
    /// Registered handle tables / VM root providers
    handle_hooks: std.ArrayListUnmanaged(HandleHook) = .empty,
    /// Owned deep-copied AOT stackmaps by code_id (supports multiple functions per DLL!)
    aot_stackmaps: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(OwnedSafepointEntry)) = .empty,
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
                if (s.alloc_mode == .single_block) nursery_mod.freeObjectRaw(self.allocator, s);
            }
        }
        for (self.young_heap_backed.items) |obj| nursery_mod.freeObjectRaw(self.allocator, obj);
        self.nursery.deinit(self.allocator);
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

    pub inline fn allocNurseryObjectFast(self: *GenGc, type_id: u64, kind: ObjectKind, scalar_count: usize, edge_count: usize) ?*GcObject {
        return nursery_mod.allocNurseryObjectFast(self, type_id, kind, scalar_count, edge_count);
    }

    pub fn alloc(self: *GenGc, type_id: u64, kind: ObjectKind, scalar_count: usize, edge_count: usize) GcError!*GcObject {
        return nursery_mod.allocFull(self, type_id, kind, scalar_count, edge_count, 0);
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

    pub inline fn writeEdgeFast(self: *GenGc, parent: *GcObject, edge_idx: usize, child: ?*GcObject) bool {
        @setRuntimeSafety(false);
        if (edge_idx < parent.edges.len and !self.major_marking_active and (parent.generation == .young or child == null or parent.in_remembered_set)) {
            parent.edges[edge_idx] = child;
            return true;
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
        return stackmap_roots.collectAtAotSafepoint(self, code_id, pc_offset, frame_mem);
    }
};

test {
    _ = nursery_mod;
    _ = major_mark;
    _ = stackmap_roots;
}
