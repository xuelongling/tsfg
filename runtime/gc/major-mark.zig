// SPDX-License-Identifier: MIT
//! Incremental tri-color major marking, SATB/generational write barrier, and non-moving old-gen sweep for `GenGc`.
const std = @import("std");
const gc_mod = @import("../gen-gc.zig");
const stackmap_roots = @import("stackmap-roots.zig");
const nursery_mod = @import("nursery.zig");

const GenGc = gc_mod.GenGc;
const GcObject = gc_mod.GcObject;
const GcError = gc_mod.GcError;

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

pub fn shadeOldGray(self: *GenGc, slot: *?*GcObject) GcError!void {
    const obj = slot.* orelse return;
    if (obj.generation == .old and obj.color == .white) {
        obj.color = .gray;
        self.gray_stack.append(self.allocator, obj) catch return error.OutOfMemory;
    }
}

fn markRootsForMajor(self: *GenGc) GcError!void {
    var f = self.root_frame_top;
    while (f) |frame| {
        for (frame.slots) |*slot| {
            if (slot.isTraceable()) try shadeOldGray(self, &slot.ptr);
        }
        f = frame.prev;
    }
    try stackmap_roots.visitAotShadowFrames(self, shadeOldGray, false);
    for (self.handle_hooks.items) |hook| {
        try hook.visit_fn(hook.ctx, &shadeOldGray, self);
    }
    for (self.young.items) |y| {
        for (y.edges) |*e| try shadeOldGray(self, e);
    }
}

pub fn beginMajorMark(self: *GenGc) GcError!void {
    if (self.major_marking_active) return;
    try stackmap_roots.validateAotShadowFrames(self);
    for (self.old.items) |o| o.color = .white;
    self.gray_stack.clearRetainingCapacity();
    self.major_marking_active = true;
    try markRootsForMajor(self);
}

pub fn incrementalMarkStep(self: *GenGc, work_budget: usize) GcError!bool {
    if (!self.major_marking_active) try beginMajorMark(self);
    var steps: usize = 0;
    while (steps < work_budget and self.gray_stack.items.len > 0) : (steps += 1) {
        const obj = self.gray_stack.pop().?;
        for (obj.edges) |*edge| {
            try shadeOldGray(self, edge);
        }
        obj.color = .black;
        self.stats.incremental_mark_steps += 1;
    }
    if (self.gray_stack.items.len == 0) {
        try finishMajorSweep(self);
        return true;
    }
    return false;
}

pub fn finishMajorSweep(self: *GenGc) GcError!void {
    try stackmap_roots.validateAotShadowFrames(self);
    const t0 = if (self.trace_recorder) |tr| tr.beginScope() else 0;
    try markRootsForMajor(self);
    while (self.gray_stack.items.len > 0) {
        const obj = self.gray_stack.pop().?;
        for (obj.edges) |*edge| try shadeOldGray(self, edge);
        obj.color = .black;
    }

    var survivors: std.ArrayListUnmanaged(*GcObject) = .empty;
    errdefer survivors.deinit(self.allocator);
    try survivors.ensureTotalCapacity(self.allocator, self.old.items.len);

    var swept_bytes: usize = 0;
    var swept_count: u64 = 0;
    for (self.old.items) |o| {
        if (o.color == .black) {
            o.color = .white;
            survivors.appendAssumeCapacity(o);
        } else {
            swept_bytes += o.approx_bytes;
            swept_count += 1;
            nursery_mod.freeObjectRaw(self.allocator, o);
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
    try beginMajorMark(self);
    while (!(try incrementalMarkStep(self, 64))) {}
}
