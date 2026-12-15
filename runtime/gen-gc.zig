// SPDX-License-Identifier: MIT
//! R06 Incremental Generational Tracing GC with:
//!   - Moving young generation (copying evacuation; physical addresses genuinely relocate)
//!   - Non-moving old generation (promoted objects remain pinned at stable addresses)
//!   - Unified GC heap for ALL managed object kinds: class_instance, closure_env,
//!     array_backing, canonical WTF-8 string_obj, closure_obj, map_obj, set_obj,
//!     value_box, and span_obj
//!   - Old->Young write barrier + Remembered Set (updates old edges on young relocation)
//!   - Incremental tri-color (white/gray/black) major marking with SATB barrier & bounded work steps
//!   - Explicit Interpreter Root Frames + Owned Deep-Copied Multi-Function AOT StackMaps
//!   - Chained AOT Shadow Stack (`AotShadowFrame` & C-ABI `CAotShadowFrame`) so nested
//!     AOT->AOT calls relocate ALL caller frames
//!   - Strict OOM byte budget (including variable payloads/bytes & dynamic growth)
//!   - Multi-threaded Safepoint Coordinator + Real Profiler Instrumentation
const std = @import("std");
const proto = @import("protocols.zig");
const profiler = @import("tsfg-profiler.zig");
const platform = @import("tsfg-platform.zig");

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
/// old objects stay pinned at their allocated address until swept.
pub const GcObject = struct {
    id: u64,
    type_id: u64,
    kind: ObjectKind,
    generation: Generation,
    age: u8,
    color: MarkColor,
    in_remembered_set: bool,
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
    ///   array_backing: active Span/ReadSpan borrow count
    ///   map_obj / set_obj: allocated entry capacity
    aux_u32_2: u32 = 0,
    /// Kind-specific 64-bit metadata:
    ///   string_obj: cached 64-bit WTF-8 hash
    ///   closure_obj: owner VerifiedModule pointer (or 0 for C-ABI)
    ///   map_obj / set_obj: bucket count
    aux_u64: u64 = 0,
    approx_bytes: usize,
};

/// Tagged slot used by interpreter frames & AOT stack frames.
pub const RootKind = enum(u8) {
    scalar = 0,
    live_ref = 1,
    nullable_ref = 2,
    union_active_ref = 3,
    derived_span = 4,
};

pub const RootSlot = struct {
    kind: RootKind = .scalar,
    ptr: ?*GcObject = null,
    /// For union_active_ref, only trace `ptr` when `active_tag == expected_ref_tag` or managed.
    active_tag: u16 = 0,
    expected_ref_tag: u16 = 5,

    pub fn isTraceable(self: RootSlot) bool {
        return switch (self.kind) {
            .scalar => false,
            .live_ref, .nullable_ref, .derived_span => self.ptr != null,
            .union_active_ref => (self.active_tag == self.expected_ref_tag or isManagedValTag(self.active_tag)) and self.ptr != null,
        };
    }
};

/// Linked interpreter / native-bridge root frame.
pub const RootFrame = struct {
    slots: []RootSlot,
    prev: ?*RootFrame = null,
};

/// Owned deep-copied AOT stackmap entry so releasing the caller's JSON/arena parser
/// NEVER leaves dangling slices in `GenGc.aot_stackmaps`.
pub const OwnedRootDesc = struct {
    kind: RootKind,
    slot_offset: i32,
    tag_offset: i32,
};

pub const OwnedSafepointEntry = struct {
    frame_size: i32,
    pc_offset: u32,
    roots: []OwnedRootDesc,
};

/// Chained AOT Shadow Frame pushed by Zig native callers around safepoints/calls so nested
/// AOT -> AOT calls walk and relocate young GC pointers across ALL active native frames!
pub const AotShadowFrame = struct {
    code_id: u64,
    pc_offset: u32,
    frame_mem: []align(8) u8,
    prev: ?*AotShadowFrame = null,
};

/// C-ABI compatible chained AOT Shadow Frame matching `TsfgAotShadowFrame` in `include/tsfg_runtime.h`.
/// When `code_id != 0` (or a StackMap is registered for `code_id`), traces according to the
/// registered `OwnedSafepointEntry`. When `code_id == 0` and no StackMap is registered,
/// treats `frame_mem[0..frame_len]` as a packed array of 16-byte `TsfgVal` slots and traces/relocates
/// every slot whose `tag` satisfies `isManagedValTag(tag)` and `payload != 0`.
pub const CAotShadowFrame = extern struct {
    code_id: u64 = 0,
    pc_offset: u32 = 0,
    reserved: u32 = 0,
    frame_mem: ?[*]u8 = null,
    frame_len: usize = 0,
    prev: ?*CAotShadowFrame = null,
};

comptime {
    if (@sizeOf(usize) == 8) {
        if (@sizeOf(CAotShadowFrame) != 40) @compileError("CAotShadowFrame must be 40 bytes on 64-bit");
        if (@alignOf(CAotShadowFrame) != 8) @compileError("CAotShadowFrame align must be 8 bytes");
        if (@offsetOf(CAotShadowFrame, "code_id") != 0) @compileError("CAotShadowFrame.code_id offset mismatch");
        if (@offsetOf(CAotShadowFrame, "pc_offset") != 8) @compileError("CAotShadowFrame.pc_offset offset mismatch");
        if (@offsetOf(CAotShadowFrame, "reserved") != 12) @compileError("CAotShadowFrame.reserved offset mismatch");
        if (@offsetOf(CAotShadowFrame, "frame_mem") != 16) @compileError("CAotShadowFrame.frame_mem offset mismatch");
        if (@offsetOf(CAotShadowFrame, "frame_len") != 24) @compileError("CAotShadowFrame.frame_len offset mismatch");
        if (@offsetOf(CAotShadowFrame, "prev") != 32) @compileError("CAotShadowFrame.prev offset mismatch");
    } else if (@sizeOf(usize) == 4) {
        if (@sizeOf(CAotShadowFrame) != 32) @compileError("CAotShadowFrame must be 32 bytes on wasm32");
        if (@alignOf(CAotShadowFrame) != 8) @compileError("CAotShadowFrame align must be 8 bytes on wasm32");
        if (@offsetOf(CAotShadowFrame, "code_id") != 0) @compileError("CAotShadowFrame.code_id offset mismatch on wasm32");
        if (@offsetOf(CAotShadowFrame, "pc_offset") != 8) @compileError("CAotShadowFrame.pc_offset offset mismatch on wasm32");
        if (@offsetOf(CAotShadowFrame, "reserved") != 12) @compileError("CAotShadowFrame.reserved offset mismatch on wasm32");
        if (@offsetOf(CAotShadowFrame, "frame_mem") != 16) @compileError("CAotShadowFrame.frame_mem offset mismatch on wasm32");
        if (@offsetOf(CAotShadowFrame, "frame_len") != 20) @compileError("CAotShadowFrame.frame_len offset mismatch on wasm32");
        if (@offsetOf(CAotShadowFrame, "prev") != 24) @compileError("CAotShadowFrame.prev offset mismatch on wasm32");
    }
}

/// Compact wasm32 linear-memory explicit `LinearShadowStack` frame header (`docs/tsfg-web-platform.md` §4.1).
/// Immediately followed in linear memory by `N` 32-bit managed object reference slots (`slots: [N]u32`).
pub const RootFrameHeader = extern struct {
    prev: u32 = 0,
    descriptor_id: u32 = 0,
};

comptime {
    if (@sizeOf(RootFrameHeader) != 8) @compileError("RootFrameHeader must be 8 bytes");
    if (@alignOf(RootFrameHeader) != 4) @compileError("RootFrameHeader align must be 4 bytes");
    if (@offsetOf(RootFrameHeader, "prev") != 0) @compileError("RootFrameHeader.prev offset must be 0");
    if (@offsetOf(RootFrameHeader, "descriptor_id") != 4) @compileError("RootFrameHeader.descriptor_id offset must be 4");
}

pub const LinearShadowDescriptor = struct {
    slot_count: u32 = 0,
};

/// Active global `LinearShadowStack` head (`u32` linear-memory pointer to `RootFrameHeader`)
/// used by `tsfg_web_gc_shadow_push` / `tsfg_web_gc_shadow_pop` on `wasm32-web`.
/// Uses genuine `threadlocal` storage on `+atomics` (`IS_SHARED_WASM`) and native builds.
const GlobalShadowSlot = if (platform.IS_WASM and !platform.IS_SHARED_WASM) struct {
    var top: u32 = 0;
} else struct {
    threadlocal var top: u32 = 0;
};

fn pushLinearShadowHead(top_slot: *u32, frame_ptr: u32) void {
    // Reject null or misaligned pointers cleanly instead of trapping in ReleaseSafe.
    if (frame_ptr == 0 or (frame_ptr & 3) != 0) return;
    const top = top_slot.*;
    if (frame_ptr == top) return;
    // Detect cycles across existing chain before mutating hdr.prev.
    var cur = top;
    var guard: u32 = 0;
    while (cur != 0 and guard < 65536) : (guard += 1) {
        if (cur == frame_ptr) return;
        if ((cur & 3) != 0) break;
        const chdr: *const RootFrameHeader = @ptrFromInt(@as(usize, cur));
        cur = chdr.prev;
    }
    const hdr: *RootFrameHeader = @ptrFromInt(@as(usize, frame_ptr));
    hdr.prev = top;
    top_slot.* = frame_ptr;
}

fn popLinearShadowHead(top_slot: *u32) void {
    const top = top_slot.*;
    if (top == 0 or (top & 3) != 0) {
        top_slot.* = 0;
        return;
    }
    const hdr: *RootFrameHeader = @ptrFromInt(@as(usize, top));
    const prev = hdr.prev;
    hdr.prev = 0;
    top_slot.* = if ((prev & 3) == 0 and prev != top) prev else 0;
}

pub fn pushGlobalLinearShadowFrame(frame_ptr: u32) void {
    pushLinearShadowHead(&GlobalShadowSlot.top, frame_ptr);
}

pub fn popGlobalLinearShadowFrame() void {
    popLinearShadowHead(&GlobalShadowSlot.top);
}

pub fn getGlobalLinearShadowTop() u32 {
    return GlobalShadowSlot.top;
}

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

fn parseRootKind(s: []const u8) GcError!RootKind {
    if (std.mem.eql(u8, s, "live_ref")) return .live_ref;
    if (std.mem.eql(u8, s, "nullable_ref")) return .nullable_ref;
    if (std.mem.eql(u8, s, "union_active_ref")) return .union_active_ref;
    if (std.mem.eql(u8, s, "derived_span")) return .derived_span;
    return error.InvalidStackMap;
}

pub const GenGc = struct {
    allocator: std.mem.Allocator,
    max_heap_bytes: usize,
    promotion_age: u8 = 2,
    next_id: u64 = 1,
    young: std.ArrayListUnmanaged(*GcObject) = .empty,
    old: std.ArrayListUnmanaged(*GcObject) = .empty,
    remembered: std.ArrayListUnmanaged(*GcObject) = .empty,
    gray_stack: std.ArrayListUnmanaged(*GcObject) = .empty,
    major_marking_active: bool = false,
    root_frame_top: ?*RootFrame = null,
    aot_shadow_top: ?*AotShadowFrame = null,
    c_aot_shadow_top: ?*CAotShadowFrame = null,
    /// Per-GC `LinearShadowStack` head (`u32` linear-memory pointer to `RootFrameHeader`).
    gc_shadow_top: u32 = 0,
    /// Optional static descriptor table mapping `RootFrameHeader.descriptor_id` -> slot count.
    linear_shadow_descriptors: std.AutoHashMapUnmanaged(u32, LinearShadowDescriptor) = .empty,
    /// Temporary evacuation map during minor GC: old_ptr -> new_ptr
    forwarding: std.AutoHashMapUnmanaged(usize, *GcObject) = .empty,
    /// Registered handle tables / VM root providers
    handle_hooks: std.ArrayListUnmanaged(HandleHook) = .empty,
    /// Owned deep-copied AOT stackmaps by code_id (supports multiple functions per DLL!)
    aot_stackmaps: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(OwnedSafepointEntry)) = .empty,
    trace_recorder: ?*profiler.TraceRecorder = null,
    stats: GcStats = .{},

    pub fn init(allocator: std.mem.Allocator, max_heap_bytes: usize) GenGc {
        return .{
            .allocator = allocator,
            .max_heap_bytes = max_heap_bytes,
        };
    }

    pub fn deinit(self: *GenGc) void {
        for (self.young.items) |obj| self.freeObjectRaw(obj);
        for (self.old.items) |obj| self.freeObjectRaw(obj);
        self.young.deinit(self.allocator);
        self.old.deinit(self.allocator);
        self.remembered.deinit(self.allocator);
        self.gray_stack.deinit(self.allocator);
        self.linear_shadow_descriptors.deinit(self.allocator);
        self.forwarding.deinit(self.allocator);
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
        pushLinearShadowHead(&self.gc_shadow_top, frame_ptr);
    }

    pub fn popLinearShadowFrame(self: *GenGc) void {
        popLinearShadowHead(&self.gc_shadow_top);
    }

    pub fn objectBytesFull(scalar_count: usize, edge_count: usize, byte_len: usize) usize {
        return @sizeOf(GcObject) + scalar_count * @sizeOf(u64) + edge_count * @sizeOf(?*GcObject) + byte_len;
    }

    fn freeObjectRaw(self: *GenGc, obj: *GcObject) void {
        if (obj.scalars.len > 0) self.allocator.free(obj.scalars);
        if (obj.edges.len > 0) self.allocator.free(obj.edges);
        if (obj.bytes.len > 0) self.allocator.free(obj.bytes);
        self.allocator.destroy(obj);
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

    /// Deep-copies and merges `entries` under `code_id` so multi-function DLLs never overwrite
    /// earlier functions' stackmaps and caller parse arenas can be freed immediately after publish.
    pub fn registerAotStackMap(self: *GenGc, code_id: u64, entries: []const proto.SafepointEntry) GcError!void {
        const gop = self.aot_stackmaps.getOrPut(self.allocator, code_id) catch return error.OutOfMemory;
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        }
        const list = gop.value_ptr;
        for (entries) |e| {
            const owned_roots = self.allocator.alloc(OwnedRootDesc, e.roots.len) catch return error.OutOfMemory;
            errdefer self.allocator.free(owned_roots);
            for (e.roots, 0..) |r, idx| {
                owned_roots[idx] = .{
                    .kind = try parseRootKind(r.kind),
                    .slot_offset = r.slotOffset,
                    .tag_offset = r.tagOffset,
                };
            }
            list.append(self.allocator, .{
                .frame_size = e.frameSize,
                .pc_offset = e.pcOffset,
                .roots = owned_roots,
            }) catch {
                self.allocator.free(owned_roots);
                return error.OutOfMemory;
            };
        }
    }

    pub fn unregisterAotStackMap(self: *GenGc, code_id: u64) void {
        if (self.aot_stackmaps.fetchRemove(code_id)) |kv| {
            var list = kv.value;
            for (list.items) |e| self.allocator.free(e.roots);
            list.deinit(self.allocator);
        }
    }

    fn lookupSafepoint(self: *const GenGc, code_id: u64, pc_offset: u32) GcError!OwnedSafepointEntry {
        const list = self.aot_stackmaps.get(code_id) orelse return error.InvalidStackMap;
        for (list.items) |e| {
            if (e.pc_offset == pc_offset) return e;
        }
        return error.InvalidStackMap;
    }

    fn visitRawFrameWithSafepoint(
        self: *GenGc,
        sp: OwnedSafepointEntry,
        frame_bytes: []u8,
        comptime updater: fn (*GenGc, *?*GcObject) GcError!void,
        write_back: bool,
    ) GcError!void {
        if (sp.frame_size < 0 or @as(usize, @intCast(sp.frame_size)) > frame_bytes.len) return error.InvalidStackMap;
        for (sp.roots) |r| {
            if (r.slot_offset < 0) return error.InvalidStackMap;
            const off: usize = @intCast(r.slot_offset);
            if (off + @sizeOf(usize) > frame_bytes.len) return error.InvalidStackMap;
            var is_active = true;
            if (r.kind == .union_active_ref and r.tag_offset >= 0) {
                const toff: usize = @intCast(r.tag_offset);
                if (toff + 2 > frame_bytes.len) return error.InvalidStackMap;
                const tag_val = std.mem.readInt(u16, frame_bytes[toff..][0..2], .little);
                is_active = isManagedValTag(tag_val);
            }
            if (!is_active) continue;
            const raw_ptr = std.mem.readInt(usize, frame_bytes[off..][0..@sizeOf(usize)], .little);
            var obj_ptr: ?*GcObject = if (raw_ptr == 0) null else @ptrFromInt(raw_ptr);
            if (obj_ptr != null) {
                try updater(self, &obj_ptr);
                if (write_back) {
                    const new_raw: usize = if (obj_ptr) |p| @intFromPtr(p) else 0;
                    std.mem.writeInt(usize, frame_bytes[off..][0..@sizeOf(usize)], new_raw, .little);
                }
            }
        }
    }

    fn ownsHeapPtr(self: *const GenGc, ptr: *const GcObject) bool {
        for (self.young.items) |y| {
            if (y == ptr) return true;
        }
        for (self.old.items) |o| {
            if (o == ptr) return true;
        }
        return false;
    }

    fn validateRawFrameWithSafepoint(sp: OwnedSafepointEntry, frame_len: usize) GcError!void {
        if (sp.frame_size < 0 or @as(usize, @intCast(sp.frame_size)) > frame_len) return error.InvalidStackMap;
        for (sp.roots) |r| {
            if (r.slot_offset < 0) return error.InvalidStackMap;
            const off: usize = @intCast(r.slot_offset);
            if (off + @sizeOf(usize) > frame_len) return error.InvalidStackMap;
            if (r.kind == .union_active_ref and r.tag_offset >= 0) {
                const toff: usize = @intCast(r.tag_offset);
                if (toff + 2 > frame_len) return error.InvalidStackMap;
            }
        }
    }

    fn validateLinearShadowChain(self: *const GenGc, head_ptr: u32, stop_at: u32) GcError!void {
        if (head_ptr == 0 or head_ptr == stop_at) return;
        var slow = head_ptr;
        var fast = head_ptr;
        var depth_guard: u32 = 0;
        while (slow != 0 and slow != stop_at) : (depth_guard += 1) {
            if (depth_guard >= 65536) return error.InvalidStackMap;
            if ((slow & 3) != 0) return error.InvalidStackMap;
            const hdr: *const RootFrameHeader = @ptrFromInt(@as(usize, slow));
            if (!self.linear_shadow_descriptors.contains(hdr.descriptor_id) and hdr.descriptor_id > 1024) {
                return error.InvalidStackMap;
            }
            slow = hdr.prev;
            if (fast != 0 and fast != stop_at) {
                if ((fast & 3) != 0) return error.InvalidStackMap;
                const f1: *const RootFrameHeader = @ptrFromInt(@as(usize, fast));
                fast = f1.prev;
                if (fast != 0 and fast != stop_at) {
                    if ((fast & 3) != 0) return error.InvalidStackMap;
                    const f2: *const RootFrameHeader = @ptrFromInt(@as(usize, fast));
                    fast = f2.prev;
                }
                if (fast != 0 and fast != stop_at and fast == slow) {
                    return error.InvalidStackMap;
                }
            }
        }
    }

    /// Read-only pre-pass validating EVERY chained AOT shadow frame and `LinearShadowStack`
    /// descriptor/alignment/acyclicity BEFORE mutating any heap or evacuating any young object.
    fn validateAotShadowFrames(self: *const GenGc) GcError!void {
        var cur = self.aot_shadow_top;
        var aot_depth: u32 = 0;
        while (cur) |sf| : (cur = sf.prev) {
            if (aot_depth >= 65536) return error.InvalidStackMap;
            aot_depth += 1;
            const sp = try self.lookupSafepoint(sf.code_id, sf.pc_offset);
            try validateRawFrameWithSafepoint(sp, sf.frame_mem.len);
        }

        var c_cur = self.c_aot_shadow_top;
        var c_depth: u32 = 0;
        while (c_cur) |sf| : (c_cur = sf.prev) {
            if (c_depth >= 65536) return error.InvalidStackMap;
            c_depth += 1;
            if (sf.frame_mem == null or sf.frame_len == 0) continue;
            if (self.aot_stackmaps.contains(sf.code_id)) {
                const sp = try self.lookupSafepoint(sf.code_id, sf.pc_offset);
                try validateRawFrameWithSafepoint(sp, sf.frame_len);
            } else if (sf.code_id == 0 and (sf.frame_len % 16) == 0) {
                // Valid packed TsfgVal shadow frame mode.
            } else {
                return error.InvalidStackMap;
            }
        }

        try self.validateLinearShadowChain(self.gc_shadow_top, 0);
        const global_top = getGlobalLinearShadowTop();
        if (global_top != 0 and global_top != self.gc_shadow_top) {
            try self.validateLinearShadowChain(global_top, self.gc_shadow_top);
        }
    }

    fn visitLinearShadowChain(
        self: *GenGc,
        head_ptr: u32,
        stop_at: u32,
        comptime updater: fn (*GenGc, *?*GcObject) GcError!void,
        write_back: bool,
    ) GcError!void {
        if (head_ptr == 0 or head_ptr == stop_at) return;
        // On 32-bit targets (wasm32), `RootFrameHeader` slots hold exact 32-bit linear-memory `*GcObject` pointers.
        if (comptime @sizeOf(usize) != 4) return;
        var cur_ptr = head_ptr;
        var depth_guard: u32 = 0;
        while (cur_ptr != 0 and cur_ptr != stop_at and depth_guard < 65536) : (depth_guard += 1) {
            if ((cur_ptr & 3) != 0) return error.InvalidStackMap;
            const hdr: *RootFrameHeader = @ptrFromInt(@as(usize, cur_ptr));
            const slot_count: u32 = if (self.linear_shadow_descriptors.get(hdr.descriptor_id)) |desc|
                desc.slot_count
            else if (hdr.descriptor_id <= 1024)
                hdr.descriptor_id
            else
                return error.InvalidStackMap;

            const slots_base: [*]u32 = @ptrFromInt(@as(usize, cur_ptr) + @sizeOf(RootFrameHeader));
            for (0..slot_count) |si| {
                const raw_slot = slots_base[si];
                if (raw_slot == 0 or (raw_slot % @alignOf(GcObject)) != 0) continue;
                const cand: *GcObject = @ptrFromInt(@as(usize, raw_slot));
                // Strictly scope to objects belonging to THIS GenGc heap so engB never
                // evacuates or marks engA's objects on a shared LinearShadowStack.
                if (!self.ownsHeapPtr(cand)) continue;
                var obj_ptr: ?*GcObject = cand;
                try updater(self, &obj_ptr);
                if (write_back) {
                    slots_base[si] = if (obj_ptr) |p| @intCast(@intFromPtr(p)) else 0;
                }
            }
            cur_ptr = hdr.prev;
        }
    }

    fn visitAotShadowFrames(
        self: *GenGc,
        comptime updater: fn (*GenGc, *?*GcObject) GcError!void,
        write_back: bool,
    ) GcError!void {
        // 1. Zig AotShadowFrame chain
        var cur = self.aot_shadow_top;
        while (cur) |sf| : (cur = sf.prev) {
            const sp = try self.lookupSafepoint(sf.code_id, sf.pc_offset);
            try self.visitRawFrameWithSafepoint(sp, sf.frame_mem, updater, write_back);
        }

        // 2. C-ABI CAotShadowFrame chain
        var c_cur = self.c_aot_shadow_top;
        while (c_cur) |sf| : (c_cur = sf.prev) {
            const mem_ptr = sf.frame_mem orelse continue;
            if (sf.frame_len == 0) continue;
            const frame_bytes = mem_ptr[0..sf.frame_len];
            if (self.aot_stackmaps.contains(sf.code_id)) {
                const sp = try self.lookupSafepoint(sf.code_id, sf.pc_offset);
                try self.visitRawFrameWithSafepoint(sp, frame_bytes, updater, write_back);
            } else if (sf.code_id == 0 and (sf.frame_len % 16) == 0) {
                // Packed TsfgVal (16-byte) shadow frame mode: tag at +0 (u16), payload/ptr at +8 (u64)
                var off: usize = 0;
                while (off + 16 <= frame_bytes.len) : (off += 16) {
                    const tag_val = std.mem.readInt(u16, frame_bytes[off..][0..2], .little);
                    if (!isManagedValTag(tag_val)) continue;
                    const raw_u64 = std.mem.readInt(u64, frame_bytes[off + 8 ..][0..8], .little);
                    if (raw_u64 == 0 or raw_u64 > std.math.maxInt(usize)) continue;
                    const raw_ptr: usize = @intCast(raw_u64);
                    if ((raw_ptr % @alignOf(GcObject)) != 0) continue;
                    var obj_ptr: ?*GcObject = @ptrFromInt(raw_ptr);
                    try updater(self, &obj_ptr);
                    if (write_back) {
                        const new_raw: usize = if (obj_ptr) |p| @intFromPtr(p) else 0;
                        std.mem.writeInt(u64, frame_bytes[off + 8 ..][0..8], @as(u64, new_raw), .little);
                    }
                }
            } else {
                return error.InvalidStackMap;
            }
        }

        // 3. Wasm32 LinearShadowStack chains (instance-local & thread-local `tsfg_web_gc_shadow_push` top)
        try self.visitLinearShadowChain(self.gc_shadow_top, 0, updater, write_back);
        const global_top = getGlobalLinearShadowTop();
        if (global_top != 0 and global_top != self.gc_shadow_top) {
            try self.visitLinearShadowChain(global_top, self.gc_shadow_top, updater, write_back);
        }
    }

    fn ensureBudget(self: *GenGc, additional_bytes: usize) GcError!void {
        if (additional_bytes > self.max_heap_bytes) return error.OutOfMemory;
        if (self.stats.live_bytes + additional_bytes > self.max_heap_bytes) {
            try self.collectMinor();
            if (self.stats.live_bytes + additional_bytes > self.max_heap_bytes) {
                try self.collectMajorFull();
            }
            if (self.stats.live_bytes + additional_bytes > self.max_heap_bytes) {
                return error.OutOfMemory;
            }
        }
    }

    /// Allocate a new object in the moving young generation with scalars, GC edges, and raw bytes,
    /// strictly enforcing `max_heap_bytes`.
    pub fn allocFull(
        self: *GenGc,
        type_id: u64,
        kind: ObjectKind,
        scalar_count: usize,
        edge_count: usize,
        byte_len: usize,
    ) GcError!*GcObject {
        const total_bytes = objectBytesFull(scalar_count, edge_count, byte_len);
        try self.ensureBudget(total_bytes);

        const obj = self.allocator.create(GcObject) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(obj);

        const scalars: []u64 = if (scalar_count > 0) blk: {
            const s = self.allocator.alloc(u64, scalar_count) catch return error.OutOfMemory;
            @memset(s, 0);
            break :blk s;
        } else &.{};
        errdefer if (scalars.len > 0) self.allocator.free(scalars);

        const edges: []?*GcObject = if (edge_count > 0) blk: {
            const e = self.allocator.alloc(?*GcObject, edge_count) catch return error.OutOfMemory;
            @memset(e, null);
            break :blk e;
        } else &.{};
        errdefer if (edges.len > 0) self.allocator.free(edges);

        const raw_bytes: []u8 = if (byte_len > 0) blk: {
            const b = self.allocator.alloc(u8, byte_len) catch return error.OutOfMemory;
            @memset(b, 0);
            break :blk b;
        } else &.{};
        errdefer if (raw_bytes.len > 0) self.allocator.free(raw_bytes);

        obj.* = .{
            .id = self.next_id,
            .type_id = type_id,
            .kind = kind,
            .generation = .young,
            .age = 0,
            .color = if (self.major_marking_active) .black else .white,
            .in_remembered_set = false,
            .scalars = scalars,
            .edges = edges,
            .bytes = raw_bytes,
            .approx_bytes = total_bytes,
        };
        self.young.append(self.allocator, obj) catch return error.OutOfMemory;
        self.next_id += 1;
        self.stats.live_bytes += total_bytes;
        self.stats.young_count = self.young.items.len;
        return obj;
    }

    /// Allocate a new object in the moving young generation, enforcing `max_heap_bytes`.
    pub fn alloc(self: *GenGc, type_id: u64, kind: ObjectKind, scalar_count: usize, edge_count: usize) GcError!*GcObject {
        return self.allocFull(type_id, kind, scalar_count, edge_count, 0);
    }

    /// Resize an existing GC object's `scalars`, `edges`, and/or `bytes` slices while strictly
    /// accounting for heap delta against `max_heap_bytes` and keeping `obj_slot.*` rooted
    /// across any triggered minor/major collection!
    pub fn resizePayload(
        self: *GenGc,
        obj_slot: *?*GcObject,
        new_scalar_count: usize,
        new_edge_count: usize,
        new_byte_len: usize,
    ) GcError!*GcObject {
        const cur0 = obj_slot.* orelse return error.InvalidObject;
        const old_approx = cur0.approx_bytes;
        const new_approx = objectBytesFull(new_scalar_count, new_edge_count, new_byte_len);
        const delta: usize = if (new_approx > old_approx) new_approx - old_approx else 0;

        if (delta > 0 and self.stats.live_bytes + delta > self.max_heap_bytes) {
            var pin_slots = [_]RootSlot{.{ .kind = .live_ref, .ptr = cur0 }};
            var pin_frame = RootFrame{ .slots = &pin_slots };
            self.pushRootFrame(&pin_frame);
            defer self.popRootFrame(&pin_frame);

            try self.ensureBudget(delta);
            obj_slot.* = pin_slots[0].ptr;
        }

        const obj = obj_slot.* orelse return error.InvalidObject;

        const new_scalars: []u64 = if (new_scalar_count == obj.scalars.len)
            obj.scalars
        else if (new_scalar_count > 0) blk: {
            const s = self.allocator.alloc(u64, new_scalar_count) catch return error.OutOfMemory;
            const copy_n = @min(obj.scalars.len, new_scalar_count);
            if (copy_n > 0) @memcpy(s[0..copy_n], obj.scalars[0..copy_n]);
            if (new_scalar_count > copy_n) @memset(s[copy_n..], 0);
            break :blk s;
        } else &.{};
        errdefer if (new_scalar_count != obj.scalars.len and new_scalars.len > 0) self.allocator.free(new_scalars);

        const new_edges: []?*GcObject = if (new_edge_count == obj.edges.len)
            obj.edges
        else if (new_edge_count > 0) blk: {
            const e = self.allocator.alloc(?*GcObject, new_edge_count) catch return error.OutOfMemory;
            const copy_n = @min(obj.edges.len, new_edge_count);
            if (copy_n > 0) @memcpy(e[0..copy_n], obj.edges[0..copy_n]);
            if (new_edge_count > copy_n) @memset(e[copy_n..], null);
            break :blk e;
        } else &.{};
        errdefer if (new_edge_count != obj.edges.len and new_edges.len > 0) self.allocator.free(new_edges);

        const new_bytes: []u8 = if (new_byte_len == obj.bytes.len)
            obj.bytes
        else if (new_byte_len > 0) blk: {
            const b = self.allocator.alloc(u8, new_byte_len) catch return error.OutOfMemory;
            const copy_n = @min(obj.bytes.len, new_byte_len);
            if (copy_n > 0) @memcpy(b[0..copy_n], obj.bytes[0..copy_n]);
            if (new_byte_len > copy_n) @memset(b[copy_n..], 0);
            break :blk b;
        } else &.{};

        // Commit swap cleanly (no error points remain)
        if (new_scalar_count != obj.scalars.len and obj.scalars.len > 0) self.allocator.free(obj.scalars);
        if (new_edge_count != obj.edges.len and obj.edges.len > 0) self.allocator.free(obj.edges);
        if (new_byte_len != obj.bytes.len and obj.bytes.len > 0) self.allocator.free(obj.bytes);

        obj.scalars = new_scalars;
        obj.edges = new_edges;
        obj.bytes = new_bytes;

        const actual_old = obj.approx_bytes;
        obj.approx_bytes = new_approx;
        if (new_approx >= actual_old) {
            self.stats.live_bytes += (new_approx - actual_old);
        } else {
            self.stats.live_bytes -|= (actual_old - new_approx);
        }
        return obj;
    }

    /// Write barrier: maintains both generational Remembered Set (old->young) and
    /// incremental SATB/Yuasa tri-color invariant (shading old target / new target gray).
    pub fn writeEdge(self: *GenGc, parent: *GcObject, edge_idx: usize, child: ?*GcObject) GcError!void {
        if (edge_idx >= parent.edges.len) return error.InvalidEdge;
        const prev = parent.edges[edge_idx];

        if (self.major_marking_active) {
            if (prev) |old_child| {
                if (old_child.generation == .old and old_child.color == .white) {
                    old_child.color = .gray;
                    self.gray_stack.append(self.allocator, old_child) catch return error.OutOfMemory;
                    self.stats.write_barriers_fired += 1;
                }
            }
            if (child) |new_child| {
                if (new_child.generation == .old and new_child.color == .white) {
                    new_child.color = .gray;
                    self.gray_stack.append(self.allocator, new_child) catch return error.OutOfMemory;
                    self.stats.write_barriers_fired += 1;
                }
            }
        }

        if (parent.generation == .old) {
            if (child) |c| {
                if (c.generation == .young and !parent.in_remembered_set) {
                    parent.in_remembered_set = true;
                    self.remembered.append(self.allocator, parent) catch {
                        parent.in_remembered_set = false;
                        return error.OutOfMemory;
                    };
                    self.stats.write_barriers_fired += 1;
                }
            }
        }

        parent.edges[edge_idx] = child;
    }

    fn evacuateYoungPtr(self: *GenGc, slot: *?*GcObject) GcError!void {
        const cur = slot.* orelse return;
        if (cur.generation == .old) return;

        const key = @intFromPtr(cur);
        if (self.forwarding.get(key)) |relocated| {
            slot.* = relocated;
            return;
        }

        const dst = self.allocator.create(GcObject) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(dst);
        const scalars: []u64 = if (cur.scalars.len > 0)
            self.allocator.dupe(u64, cur.scalars) catch return error.OutOfMemory
        else
            &.{};
        errdefer if (scalars.len > 0) self.allocator.free(scalars);
        const edges: []?*GcObject = if (cur.edges.len > 0)
            self.allocator.dupe(?*GcObject, cur.edges) catch return error.OutOfMemory
        else
            &.{};
        errdefer if (edges.len > 0) self.allocator.free(edges);
        const bytes: []u8 = if (cur.bytes.len > 0)
            self.allocator.dupe(u8, cur.bytes) catch return error.OutOfMemory
        else
            &.{};
        errdefer if (bytes.len > 0) self.allocator.free(bytes);

        const next_age = cur.age +| 1;
        const promote = next_age >= self.promotion_age;
        dst.* = .{
            .id = cur.id,
            .type_id = cur.type_id,
            .kind = cur.kind,
            .generation = if (promote) .old else .young,
            .age = next_age,
            .color = if (self.major_marking_active) .black else .white,
            .in_remembered_set = false,
            .scalars = scalars,
            .edges = edges,
            .bytes = bytes,
            .aux_u32 = cur.aux_u32,
            .aux_u32_2 = cur.aux_u32_2,
            .aux_u64 = cur.aux_u64,
            .approx_bytes = cur.approx_bytes,
        };

        self.forwarding.put(self.allocator, key, dst) catch {
            self.freeObjectRaw(dst);
            return error.OutOfMemory;
        };
        self.stats.objects_relocated += 1;
        if (promote) self.stats.objects_promoted += 1;
        slot.* = dst;
    }

    /// Minor GC: evacuates all reachable young objects to fresh addresses, promotes mature
    /// objects to pinned old gen, updates all interpreter frames + chained AOT shadow frames
    /// + external handle/VM hooks + remembered-set old->young edges, and sweeps dead young objects.
    pub fn collectMinor(self: *GenGc) GcError!void {
        const t0 = if (self.trace_recorder) |tr| tr.beginScope() else 0;
        const reloc_before = self.stats.objects_relocated;
        defer if (self.trace_recorder) |tr| tr.endScope(t0, "gc", "gc_minor", @intCast(self.stats.objects_relocated - reloc_before));

        // Read-only pre-pass: validate ALL shadow frames & LinearShadowStack descriptors/alignment/cycles
        // BEFORE evacuating any young object so `error.InvalidStackMap` NEVER corrupts the heap!
        try self.validateAotShadowFrames();

        if (self.young.items.len == 0) {
            self.stats.minor_collections += 1;
            return;
        }
        self.forwarding.clearRetainingCapacity();

        // 1. Evacuate roots from linked interpreter / bridge frames
        var f = self.root_frame_top;
        while (f) |frame| {
            for (frame.slots) |*slot| {
                if (slot.isTraceable()) {
                    try self.evacuateYoungPtr(&slot.ptr);
                }
            }
            f = frame.prev;
        }

        // 1b. Evacuate roots across ALL chained native AOT shadow frames (rewriting in place)
        try self.visitAotShadowFrames(evacuateYoungPtr, true);

        // 2. Evacuate external handle table & VM global/stack/exception/borrow roots
        for (self.handle_hooks.items) |hook| {
            try hook.visit_fn(hook.ctx, &evacuateYoungPtr, self);
        }

        // 3. Evacuate remembered set (old -> young edges)
        for (self.remembered.items) |old_parent| {
            for (old_parent.edges) |*edge| {
                try self.evacuateYoungPtr(edge);
            }
        }

        // 4. Cheney-style transitive scan of newly evacuated objects
        var scan_queue: std.ArrayListUnmanaged(*GcObject) = .empty;
        defer scan_queue.deinit(self.allocator);
        {
            var it = self.forwarding.valueIterator();
            while (it.next()) |val_ptr| {
                scan_queue.append(self.allocator, val_ptr.*) catch return error.OutOfMemory;
            }
        }
        var cursor: usize = 0;
        while (cursor < scan_queue.items.len) : (cursor += 1) {
            const obj = scan_queue.items[cursor];
            for (obj.edges) |*edge| {
                const before_count = self.forwarding.count();
                try self.evacuateYoungPtr(edge);
                if (self.forwarding.count() > before_count) {
                    if (edge.*) |newly| {
                        scan_queue.append(self.allocator, newly) catch return error.OutOfMemory;
                    }
                }
                // Preserve tri-color invariant if a young object promoted to old during active major mark
                if (self.major_marking_active and obj.generation == .old) {
                    try self.shadeOldGray(edge);
                }
            }
        }

        // 5. Partition survivors into next_young and promoted old; rebuild remembered set
        var next_young: std.ArrayListUnmanaged(*GcObject) = .empty;
        errdefer next_young.deinit(self.allocator);
        for (scan_queue.items) |survivor| {
            if (survivor.generation == .old) {
                self.old.append(self.allocator, survivor) catch return error.OutOfMemory;
            } else {
                next_young.append(self.allocator, survivor) catch return error.OutOfMemory;
            }
        }

        var swept_bytes: usize = 0;
        var swept_count: u64 = 0;
        for (self.young.items) |dead_or_copied| {
            const was_copied = self.forwarding.contains(@intFromPtr(dead_or_copied));
            if (!was_copied) {
                swept_bytes += dead_or_copied.approx_bytes;
                swept_count += 1;
            }
            self.freeObjectRaw(dead_or_copied);
        }
        self.young.deinit(self.allocator);
        self.young = next_young;

        var next_rem: std.ArrayListUnmanaged(*GcObject) = .empty;
        for (self.old.items) |old_obj| {
            var has_young = false;
            for (old_obj.edges) |e| {
                if (e) |child| if (child.generation == .young) {
                    has_young = true;
                    break;
                };
            }
            old_obj.in_remembered_set = has_young;
            if (has_young) {
                next_rem.append(self.allocator, old_obj) catch return error.OutOfMemory;
            }
        }
        self.remembered.deinit(self.allocator);
        self.remembered = next_rem;

        self.forwarding.clearRetainingCapacity();
        self.stats.live_bytes -|= swept_bytes;
        self.stats.objects_swept += swept_count;
        self.stats.young_count = self.young.items.len;
        self.stats.old_count = self.old.items.len;
        self.stats.minor_collections += 1;
    }

    fn shadeOldGray(self: *GenGc, slot: *?*GcObject) GcError!void {
        const obj = slot.* orelse return;
        if (obj.generation == .old and obj.color == .white) {
            obj.color = .gray;
            self.gray_stack.append(self.allocator, obj) catch return error.OutOfMemory;
        }
    }

    pub fn beginMajorMark(self: *GenGc) GcError!void {
        if (self.major_marking_active) return;
        try self.validateAotShadowFrames();
        for (self.old.items) |o| o.color = .white;
        self.gray_stack.clearRetainingCapacity();
        self.major_marking_active = true;

        var f = self.root_frame_top;
        while (f) |frame| {
            for (frame.slots) |*slot| {
                if (slot.isTraceable()) try self.shadeOldGray(&slot.ptr);
            }
            f = frame.prev;
        }
        try self.visitAotShadowFrames(shadeOldGray, false);
        for (self.handle_hooks.items) |hook| {
            try hook.visit_fn(hook.ctx, &shadeOldGray, self);
        }
        for (self.young.items) |y| {
            for (y.edges) |*e| try self.shadeOldGray(e);
        }
    }

    pub fn incrementalMarkStep(self: *GenGc, work_budget: usize) GcError!bool {
        if (!self.major_marking_active) try self.beginMajorMark();
        var steps: usize = 0;
        while (steps < work_budget and self.gray_stack.items.len > 0) : (steps += 1) {
            const obj = self.gray_stack.pop().?;
            for (obj.edges) |*edge| {
                try self.shadeOldGray(edge);
            }
            obj.color = .black;
            self.stats.incremental_mark_steps += 1;
        }
        if (self.gray_stack.items.len == 0) {
            try self.finishMajorSweep();
            return true;
        }
        return false;
    }

    fn finishMajorSweep(self: *GenGc) GcError!void {
        try self.validateAotShadowFrames();
        const t0 = if (self.trace_recorder) |tr| tr.beginScope() else 0;
        var f = self.root_frame_top;
        while (f) |frame| {
            for (frame.slots) |*slot| {
                if (slot.isTraceable()) try self.shadeOldGray(&slot.ptr);
            }
            f = frame.prev;
        }
        try self.visitAotShadowFrames(shadeOldGray, false);
        for (self.handle_hooks.items) |hook| {
            try hook.visit_fn(hook.ctx, &shadeOldGray, self);
        }
        for (self.young.items) |y| {
            for (y.edges) |*e| try self.shadeOldGray(e);
        }
        while (self.gray_stack.items.len > 0) {
            const obj = self.gray_stack.pop().?;
            for (obj.edges) |*edge| try self.shadeOldGray(edge);
            obj.color = .black;
        }

        var survivors: std.ArrayListUnmanaged(*GcObject) = .empty;
        errdefer survivors.deinit(self.allocator);
        var swept_bytes: usize = 0;
        var swept_count: u64 = 0;
        for (self.old.items) |o| {
            if (o.color == .black) {
                o.color = .white;
                survivors.append(self.allocator, o) catch return error.OutOfMemory;
            } else {
                swept_bytes += o.approx_bytes;
                swept_count += 1;
                self.freeObjectRaw(o);
            }
        }
        self.old.deinit(self.allocator);
        self.old = survivors;

        self.remembered.clearRetainingCapacity();
        for (self.old.items) |o| {
            var has_young = false;
            for (o.edges) |e| if (e) |c| if (c.generation == .young) {
                has_young = true;
                break;
            };
            o.in_remembered_set = has_young;
            if (has_young) {
                self.remembered.append(self.allocator, o) catch return error.OutOfMemory;
            }
        }

        self.major_marking_active = false;
        self.stats.live_bytes -|= swept_bytes;
        self.stats.objects_swept += swept_count;
        self.stats.old_count = self.old.items.len;
        self.stats.major_collections += 1;
        if (self.trace_recorder) |tr| tr.endScope(t0, "gc", "gc_major_sweep", @intCast(swept_count));
    }

    pub fn collectMajorFull(self: *GenGc) GcError!void {
        try self.collectMinor();
        try self.beginMajorMark();
        while (!(try self.incrementalMarkStep(64))) {}
    }

    /// Walk the current AOT stack frame AND all chained caller `AotShadowFrame`s using
    /// registered owned `SafepointEntry` tables, relocating ALL live young roots in place.
    pub fn collectAtAotSafepoint(self: *GenGc, code_id: u64, pc_offset: u32, frame_mem: []align(8) u8) GcError!void {
        _ = try self.lookupSafepoint(code_id, pc_offset);
        var leaf = AotShadowFrame{
            .code_id = code_id,
            .pc_offset = pc_offset,
            .frame_mem = frame_mem,
        };
        const already_pushed = if (self.aot_shadow_top) |top|
            (top.frame_mem.ptr == frame_mem.ptr and top.code_id == code_id)
        else
            false;
        if (!already_pushed) {
            self.pushAotShadowFrame(&leaf);
        }
        defer if (!already_pushed) self.popAotShadowFrame(&leaf);
        try self.collectMinor();
    }
};

/// Multi-threaded Stop-The-World Safepoint Coordinator for concurrent mutators.
/// Uses a strict 2-phase barrier (`parked_count` + `in_barrier` + monotonic `epoch`)
/// so back-to-back STW pauses can NEVER deadlock or drop a mutator under OS preemption.
pub const SafepointCoordinator = struct {
    mutator_count: u32,
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    parked_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    in_barrier: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    epoch: @import("tsfg-platform.zig").AtomicU64 = @import("tsfg-platform.zig").AtomicU64.init(0),
    safepoints_hit: @import("tsfg-platform.zig").AtomicU64 = @import("tsfg-platform.zig").AtomicU64.init(0),

    pub fn init(mutator_count: u32) SafepointCoordinator {
        return .{ .mutator_count = mutator_count };
    }

    pub fn pollSafepoint(self: *SafepointCoordinator) void {
        if (!self.stop_requested.load(.acquire)) return;
        const my_epoch = self.epoch.load(.acquire);
        if (!self.stop_requested.load(.acquire)) return;
        _ = self.in_barrier.fetchAdd(1, .acq_rel);
        defer _ = self.in_barrier.fetchSub(1, .acq_rel);
        _ = self.safepoints_hit.fetchAdd(1, .monotonic);
        _ = self.parked_count.fetchAdd(1, .acq_rel);
        while (self.epoch.load(.acquire) == my_epoch) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn stopTheWorld(self: *SafepointCoordinator, ctx: anytype, comptime callback: fn (@TypeOf(ctx)) anyerror!void) !void {
        while (self.in_barrier.load(.acquire) > 0) {
            std.atomic.spinLoopHint();
        }
        self.parked_count.store(0, .release);
        self.stop_requested.store(true, .release);
        while (self.parked_count.load(.acquire) < self.mutator_count) {
            std.atomic.spinLoopHint();
        }
        defer {
            self.stop_requested.store(false, .release);
            _ = self.epoch.fetchAdd(1, .acq_rel);
            while (self.in_barrier.load(.acquire) > 0) {
                std.atomic.spinLoopHint();
            }
        }
        try callback(ctx);
    }
};

test "LinearShadowStack alignment rejection, cycle detection, and read-only pre-pass prevent heap corruption" {
    var gc = GenGc.init(std.testing.allocator, 1024 * 1024);
    defer gc.deinit();

    // 1. Misaligned frame pointers MUST be rejected cleanly without alignment traps
    GlobalShadowSlot.top = 0;
    defer GlobalShadowSlot.top = 0;
    pushGlobalLinearShadowFrame(0);
    pushGlobalLinearShadowFrame(1);
    pushGlobalLinearShadowFrame(2);
    pushGlobalLinearShadowFrame(3);
    try std.testing.expectEqual(@as(u32, 0), getGlobalLinearShadowTop());

    gc.pushLinearShadowFrame(1);
    gc.pushLinearShadowFrame(2);
    gc.pushLinearShadowFrame(3);
    try std.testing.expectEqual(@as(u32, 0), gc.gc_shadow_top);

    // 2. Read-only pre-pass on invalid CAotShadowFrame rejects BEFORE evacuating any young object
    const live_obj = try gc.alloc(1, .class_instance, 1, 0);
    var root_slots = [_]RootSlot{.{ .kind = .live_ref, .ptr = live_obj }};
    var rf = RootFrame{ .slots = &root_slots };
    gc.pushRootFrame(&rf);
    defer gc.popRootFrame(&rf);

    var dummy_mem: [16]u8 = [_]u8{0} ** 16;
    var bad_c_frame = CAotShadowFrame{
        .code_id = 0xDEAD_BEEF, // unregistered stackmap!
        .pc_offset = 0,
        .frame_mem = &dummy_mem,
        .frame_len = dummy_mem.len,
    };
    gc.pushCAotShadowFrame(&bad_c_frame);
    const orig_ptr = root_slots[0].ptr;
    const reloc_before = gc.stats.objects_relocated;
    try std.testing.expectError(error.InvalidStackMap, gc.collectMinor());
    // Heap and root slot MUST remain completely untouched (zero partial evacuation!)
    try std.testing.expectEqual(orig_ptr, root_slots[0].ptr);
    try std.testing.expectEqual(reloc_before, gc.stats.objects_relocated);
    gc.popCAotShadowFrame(&bad_c_frame);

    // 3. On Linux x86_64, test real 32-bit LinearShadowStack frames (cycle + invalid descriptor pre-pass)
    if (comptime platform.IS_LINUX and @import("builtin").cpu.arch == .x86_64) {
        const raw = std.os.linux.mmap(
            null,
            4096,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .@"32BIT" = true },
            -1,
            0,
        );
        if (@as(isize, @bitCast(raw)) > 0 and raw <= std.math.maxInt(u32)) {
            defer _ = std.os.linux.munmap(@ptrFromInt(raw), 4096);
            const addr_a: u32 = @intCast(raw);
            const addr_b: u32 = @intCast(raw + 64);
            const hdr_a: *RootFrameHeader = @ptrFromInt(raw);
            const hdr_b: *RootFrameHeader = @ptrFromInt(raw + 64);
            hdr_a.* = .{ .prev = 0, .descriptor_id = 0 };
            hdr_b.* = .{ .prev = 0, .descriptor_id = 0 };

            // Push A, attempt self-cycle push A -> ignored; push B, attempt cycle push A -> ignored!
            pushGlobalLinearShadowFrame(addr_a);
            try std.testing.expectEqual(addr_a, getGlobalLinearShadowTop());
            pushGlobalLinearShadowFrame(addr_a);
            try std.testing.expectEqual(@as(u32, 0), hdr_a.prev);
            pushGlobalLinearShadowFrame(addr_b);
            try std.testing.expectEqual(addr_b, getGlobalLinearShadowTop());
            pushGlobalLinearShadowFrame(addr_a);
            try std.testing.expectEqual(addr_b, getGlobalLinearShadowTop());

            // Corrupt external 2-node cycle A <-> B -> detected in read-only pre-pass BEFORE evacuation!
            hdr_a.prev = addr_b;
            const before_cycle_ptr = root_slots[0].ptr;
            const before_cycle_reloc = gc.stats.objects_relocated;
            try std.testing.expectError(error.InvalidStackMap, gc.collectMinor());
            try std.testing.expectEqual(before_cycle_ptr, root_slots[0].ptr);
            try std.testing.expectEqual(before_cycle_reloc, gc.stats.objects_relocated);

            // Break cycle, test unregistered descriptor_id > 1024 -> rejected cleanly before evacuation
            hdr_a.prev = 0;
            hdr_b.descriptor_id = 99999;
            try std.testing.expectError(error.InvalidStackMap, gc.collectMinor());
            try std.testing.expectEqual(before_cycle_ptr, root_slots[0].ptr);
            try std.testing.expectEqual(before_cycle_reloc, gc.stats.objects_relocated);

            // Pop both frames cleanly
            hdr_b.descriptor_id = 0;
            popGlobalLinearShadowFrame();
            try std.testing.expectEqual(addr_a, getGlobalLinearShadowTop());
            popGlobalLinearShadowFrame();
            try std.testing.expectEqual(@as(u32, 0), getGlobalLinearShadowTop());
        }
    }
}
