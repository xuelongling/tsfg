// SPDX-License-Identifier: MIT
//! StackMap root descriptors, chained AOT Shadow Frames, wasm32 LinearShadowStack,
//! and multi-threaded Stop-The-World Safepoint Coordinator for `GenGc`.
const std = @import("std");
const proto = @import("../protocols.zig");
const platform = @import("../tsfg-platform.zig");
const gc_mod = @import("../gen-gc.zig");

const GenGc = gc_mod.GenGc;
const GcObject = gc_mod.GcObject;
const GcError = gc_mod.GcError;
const isManagedValTag = gc_mod.isManagedValTag;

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
pub const GlobalShadowSlot = if (platform.IS_WASM and !platform.IS_SHARED_WASM) struct {
    pub var top: u32 = 0;
} else struct {
    pub threadlocal var top: u32 = 0;
};

pub fn pushLinearShadowHead(top_slot: *u32, frame_ptr: u32) void {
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

pub fn popLinearShadowHead(top_slot: *u32) void {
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

pub fn parseRootKind(s: []const u8) GcError!RootKind {
    if (std.mem.eql(u8, s, "live_ref")) return .live_ref;
    if (std.mem.eql(u8, s, "nullable_ref")) return .nullable_ref;
    if (std.mem.eql(u8, s, "union_active_ref")) return .union_active_ref;
    if (std.mem.eql(u8, s, "derived_span")) return .derived_span;
    return error.InvalidStackMap;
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

pub fn lookupSafepoint(self: *const GenGc, code_id: u64, pc_offset: u32) GcError!OwnedSafepointEntry {
    const list = self.aot_stackmaps.get(code_id) orelse return error.InvalidStackMap;
    for (list.items) |e| {
        if (e.pc_offset == pc_offset) return e;
    }
    return error.InvalidStackMap;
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
pub fn validateAotShadowFrames(self: *const GenGc) GcError!void {
    var cur = self.aot_shadow_top;
    var aot_depth: u32 = 0;
    while (cur) |sf| : (cur = sf.prev) {
        if (aot_depth >= 65536) return error.InvalidStackMap;
        aot_depth += 1;
        const sp = try lookupSafepoint(self, sf.code_id, sf.pc_offset);
        try validateRawFrameWithSafepoint(sp, sf.frame_mem.len);
    }

    var c_cur = self.c_aot_shadow_top;
    var c_depth: u32 = 0;
    while (c_cur) |sf| : (c_cur = sf.prev) {
        if (c_depth >= 65536) return error.InvalidStackMap;
        c_depth += 1;
        if (sf.frame_mem == null or sf.frame_len == 0) continue;
        if (self.aot_stackmaps.contains(sf.code_id)) {
            const sp = try lookupSafepoint(self, sf.code_id, sf.pc_offset);
            try validateRawFrameWithSafepoint(sp, sf.frame_len);
        } else if (sf.code_id == 0 and (sf.frame_len % 16) == 0) {
            // Valid packed TsfgVal shadow frame mode.
        } else {
            return error.InvalidStackMap;
        }
    }

    try validateLinearShadowChain(self, self.gc_shadow_top, 0);
    const global_top = getGlobalLinearShadowTop();
    if (global_top != 0 and global_top != self.gc_shadow_top) {
        try validateLinearShadowChain(self, global_top, self.gc_shadow_top);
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
            if (!ownsHeapPtr(self, cand)) continue;
            var obj_ptr: ?*GcObject = cand;
            try updater(self, &obj_ptr);
            if (write_back) {
                slots_base[si] = if (obj_ptr) |p| @intCast(@intFromPtr(p)) else 0;
            }
        }
        cur_ptr = hdr.prev;
    }
}

pub fn visitAotShadowFrames(
    self: *GenGc,
    comptime updater: fn (*GenGc, *?*GcObject) GcError!void,
    write_back: bool,
) GcError!void {
    // 1. Zig AotShadowFrame chain
    var cur = self.aot_shadow_top;
    while (cur) |sf| : (cur = sf.prev) {
        const sp = try lookupSafepoint(self, sf.code_id, sf.pc_offset);
        try visitRawFrameWithSafepoint(self, sp, sf.frame_mem, updater, write_back);
    }

    // 2. C-ABI CAotShadowFrame chain
    var c_cur = self.c_aot_shadow_top;
    while (c_cur) |sf| : (c_cur = sf.prev) {
        const mem_ptr = sf.frame_mem orelse continue;
        if (sf.frame_len == 0) continue;
        const frame_bytes = mem_ptr[0..sf.frame_len];
        if (self.aot_stackmaps.contains(sf.code_id)) {
            const sp = try lookupSafepoint(self, sf.code_id, sf.pc_offset);
            try visitRawFrameWithSafepoint(self, sp, frame_bytes, updater, write_back);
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
    try visitLinearShadowChain(self, self.gc_shadow_top, 0, updater, write_back);
    const global_top = getGlobalLinearShadowTop();
    if (global_top != 0 and global_top != self.gc_shadow_top) {
        try visitLinearShadowChain(self, global_top, self.gc_shadow_top, updater, write_back);
    }
}

/// Walk the current AOT stack frame AND all chained caller `AotShadowFrame`s using
/// registered owned `SafepointEntry` tables, relocating ALL live young roots in place.
pub fn collectAtAotSafepoint(self: *GenGc, code_id: u64, pc_offset: u32, frame_mem: []align(8) u8) GcError!void {
    _ = try lookupSafepoint(self, code_id, pc_offset);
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

/// Multi-threaded Stop-The-World Safepoint Coordinator for concurrent mutators.
/// Uses a strict 2-phase barrier (`parked_count` + `in_barrier` + monotonic `epoch`)
/// so back-to-back STW pauses can NEVER deadlock or drop a mutator under OS preemption.
pub const SafepointCoordinator = struct {
    mutator_count: u32,
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    parked_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    in_barrier: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    epoch: platform.AtomicU64 = platform.AtomicU64.init(0),
    safepoints_hit: platform.AtomicU64 = platform.AtomicU64.init(0),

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

    var dummy_mem: [16]u8 = @splat(0);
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
    if (comptime platform.IS_LINUX and @import("builtin").target.cpu.arch == .x86_64) {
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
