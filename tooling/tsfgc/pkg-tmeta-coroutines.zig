// SPDX-License-Identifier: MIT
//! Canonical `tsfg.tmeta` 1.4.0 `coroutines` reflection section parsing, validation,
//! RFC 8785 JCS serialization, and Tier 1/2/3 quiescent hot-reload diff classification.
const std = @import("std");
const ju = @import("json-util.zig");

pub const STATE_CREATED: u16 = 0;
pub const MAX_SUSPEND_STATE: u16 = 65531;
pub const STATE_RUNNING: u16 = 65532;
pub const STATE_CANCELLED: u16 = 65533;
pub const STATE_COMPLETED: u16 = 65534;
pub const STATE_FAULTED: u16 = 65535;
pub const MAX_CORO_FRAME_BYTES: u64 = 65536;

fn coroSlotTypeByteSize(type_name: []const u8) u64 {
    if (std.mem.eql(u8, type_name, "bool") or std.mem.eql(u8, type_name, "u8") or std.mem.eql(u8, type_name, "i8")) return 1;
    if (std.mem.eql(u8, type_name, "u16") or std.mem.eql(u8, type_name, "i16") or std.mem.eql(u8, type_name, "f16")) return 2;
    if (std.mem.eql(u8, type_name, "i32") or std.mem.eql(u8, type_name, "u32") or std.mem.eql(u8, type_name, "f32") or std.mem.eql(u8, type_name, "fx32")) return 4;
    if (std.mem.eql(u8, type_name, "i64") or std.mem.eql(u8, type_name, "u64") or std.mem.eql(u8, type_name, "f64") or
        std.mem.eql(u8, type_name, "number") or std.mem.eql(u8, type_name, "fx64") or
        std.mem.eql(u8, type_name, "isize") or std.mem.eql(u8, type_name, "usize") or
        std.mem.eql(u8, type_name, "Vec2f") or std.mem.eql(u8, type_name, "Vec2fx") or
        std.mem.startsWith(u8, type_name, "Handle<") or std.mem.startsWith(u8, type_name, "ref:")) return 8;
    if (std.mem.eql(u8, type_name, "Vec3f") or std.mem.eql(u8, type_name, "Vec3fx") or std.mem.eql(u8, type_name, "YieldWait")) return 12;
    if (std.mem.eql(u8, type_name, "Vec4f") or std.mem.eql(u8, type_name, "Mat2f") or std.mem.eql(u8, type_name, "Quat") or
        std.mem.eql(u8, type_name, "Pcg32") or std.mem.eql(u8, type_name, "Xoroshiro128Plus")) return 16;
    if (std.mem.eql(u8, type_name, "Mat3f")) return 36;
    if (std.mem.eql(u8, type_name, "Mat4f")) return 64;
    if (type_name.len > "FixedArray<>".len and std.mem.startsWith(u8, type_name, "FixedArray<") and type_name[type_name.len - 1] == '>') {
        const inner = type_name["FixedArray<".len .. type_name.len - 1];
        if (std.mem.lastIndexOfScalar(u8, inner, ',')) |comma| {
            const elem = std.mem.trim(u8, inner[0..comma], " ");
            const cnt_s = std.mem.trim(u8, inner[comma + 1 ..], " ");
            if (std.fmt.parseInt(u64, cnt_s, 10)) |cnt| {
                return std.math.mul(u64, coroSlotTypeByteSize(elem), cnt) catch MAX_CORO_FRAME_BYTES + 1;
            } else |_| {}
        }
    }
    return 8;
}

pub const CoroLiveSlot = struct {
    name: []const u8,
    slot_offset: u64,
    type_name: []const u8,
};

pub const CoroSuspendPoint = struct {
    anchor_key: []const u8,
    live_slots: []const CoroLiveSlot,
    state_id: u16,
};

pub const CoroReflectionDesc = struct {
    coro_layout_hash: []const u8,
    is_value_coroutine: bool,
    state_count: u32,
    step_fn_id: []const u8,
    suspend_points: []const CoroSuspendPoint,
};

pub const CoroReloadTier = enum {
    tier1_inplace,
    tier2_migrate,
    tier3_incompatible,
};

pub const CoroReloadFallback = enum {
    reset_modified,
    trap,
    cancel,
};

pub fn parseCoroReloadFallback(raw: []const u8) ?CoroReloadFallback {
    if (std.mem.eql(u8, raw, "reset_modified")) return .reset_modified;
    if (std.mem.eql(u8, raw, "trap")) return .trap;
    if (std.mem.eql(u8, raw, "cancel")) return .cancel;
    return null;
}

/// Parse optional `"coroReloadFallback"` from a `tsfg.project.json` object (default: `.reset_modified`).
pub fn parseManifestCoroReloadFallback(mf: std.json.ObjectMap) !CoroReloadFallback {
    const v = mf.get("coroReloadFallback") orelse return .reset_modified;
    if (v != .string or v.string.len == 0) return error.InvalidCoroReloadFallback;
    return parseCoroReloadFallback(v.string) orelse error.InvalidCoroReloadFallback;
}

pub const CoroStateRemap = struct {
    old_state_id: u16,
    new_state_id: u16,
    anchor_key: []const u8,
};

pub const CoroReloadDiff = struct {
    step_fn_id: []const u8,
    tier: CoroReloadTier,
    remaps: []const CoroStateRemap,
    reason: ?[]const u8 = null,
};

pub const CoroReloadDiffReport = struct {
    arena: std.heap.ArenaAllocator,
    all_compatible: bool,
    entries: []const CoroReloadDiff,

    pub fn deinit(self: *CoroReloadDiffReport) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findByStepFnId(self: *const CoroReloadDiffReport, step_fn_id: []const u8) ?*const CoroReloadDiff {
        for (self.entries) |*e| {
            if (std.mem.eql(u8, e.step_fn_id, step_fn_id)) return e;
        }
        return null;
    }
};

fn jsonOptU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    return switch (obj.get(key) orelse return null) {
        .integer => |iv| if (iv >= 0) @intCast(iv) else null,
        .number_string => |ns| std.fmt.parseInt(u64, ns, 10) catch null,
        else => null,
    };
}

fn jsonOptBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn jsonOptStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

/// Extract optional `coroutines[]` reflection records from a decoded `.tmeta` root object.
/// Returned slices are sorted canonically by `step_fn_id`, `state_id`, and `slot_offset`/`name`.
pub fn extractCoroutinesAlloc(a: std.mem.Allocator, root: std.json.ObjectMap) ![]CoroReflectionDesc {
    const cv = root.get("coroutines") orelse return try a.alloc(CoroReflectionDesc, 0);
    if (cv == .null) return try a.alloc(CoroReflectionDesc, 0);
    if (cv != .array) return error.InvalidTmetaCoroutine;

    var list: std.ArrayListUnmanaged(CoroReflectionDesc) = .empty;
    for (cv.array.items) |item| {
        if (item != .object) return error.InvalidTmetaCoroutine;
        const co = item.object;
        const step_fn_id = jsonOptStr(co, "stepFnId") orelse return error.InvalidTmetaCoroutine;
        const layout_hash = jsonOptStr(co, "coroLayoutHash") orelse return error.InvalidTmetaCoroutine;
        const is_val = jsonOptBool(co, "isValueCoroutine") orelse false;
        const state_count_u64 = jsonOptU64(co, "stateCount") orelse return error.InvalidTmetaCoroutine;
        if (state_count_u64 > MAX_SUSPEND_STATE) return error.InvalidTmetaCoroutine;

        var sps: std.ArrayListUnmanaged(CoroSuspendPoint) = .empty;
        if (co.get("suspendPoints")) |spv| {
            if (spv != .array) return error.InvalidTmetaCoroutine;
            for (spv.array.items) |sp_item| {
                if (sp_item != .object) return error.InvalidTmetaCoroutine;
                const spo = sp_item.object;
                const sid_u64 = jsonOptU64(spo, "stateId") orelse return error.InvalidTmetaCoroutine;
                if (sid_u64 < 1 or sid_u64 > MAX_SUSPEND_STATE) return error.InvalidTmetaCoroutine;
                const anchor_key = jsonOptStr(spo, "anchorKey") orelse return error.InvalidTmetaCoroutine;

                var slots: std.ArrayListUnmanaged(CoroLiveSlot) = .empty;
                if (spo.get("liveSlots")) |lsv| {
                    if (lsv != .array) return error.InvalidTmetaCoroutine;
                    for (lsv.array.items) |ls_item| {
                        if (ls_item != .object) return error.InvalidTmetaCoroutine;
                        const lso = ls_item.object;
                        const sname = jsonOptStr(lso, "name") orelse return error.InvalidTmetaCoroutine;
                        const stype = jsonOptStr(lso, "type") orelse return error.InvalidTmetaCoroutine;
                        const soff = jsonOptU64(lso, "slotOffset") orelse return error.InvalidTmetaCoroutine;
                        try slots.append(a, .{
                            .name = try a.dupe(u8, sname),
                            .slot_offset = soff,
                            .type_name = try a.dupe(u8, stype),
                        });
                    }
                }
                std.mem.sort(CoroLiveSlot, slots.items, {}, struct {
                    fn lt(_: void, x: CoroLiveSlot, y: CoroLiveSlot) bool {
                        if (x.slot_offset != y.slot_offset) return x.slot_offset < y.slot_offset;
                        return std.mem.order(u8, x.name, y.name) == .lt;
                    }
                }.lt);
                try sps.append(a, .{
                    .anchor_key = try a.dupe(u8, anchor_key),
                    .live_slots = try slots.toOwnedSlice(a),
                    .state_id = @intCast(sid_u64),
                });
            }
        }
        std.mem.sort(CoroSuspendPoint, sps.items, {}, struct {
            fn lt(_: void, x: CoroSuspendPoint, y: CoroSuspendPoint) bool {
                return x.state_id < y.state_id;
            }
        }.lt);
        try list.append(a, .{
            .coro_layout_hash = try a.dupe(u8, layout_hash),
            .is_value_coroutine = is_val,
            .state_count = @intCast(state_count_u64),
            .step_fn_id = try a.dupe(u8, step_fn_id),
            .suspend_points = try sps.toOwnedSlice(a),
        });
    }

    std.mem.sort(CoroReflectionDesc, list.items, {}, struct {
        fn lt(_: void, x: CoroReflectionDesc, y: CoroReflectionDesc) bool {
            return std.mem.order(u8, x.step_fn_id, y.step_fn_id) == .lt;
        }
    }.lt);
    return list.toOwnedSlice(a);
}

/// Validate coroutine reflection invariants (unique `stepFnId`, `stateId` in `1..65531`,
/// unique `stateId` and `anchorKey`, valid `stateCount`, unique live slot names).
pub fn validateCoroutinesAlloc(a: std.mem.Allocator, coros: []const CoroReflectionDesc) !?[]const u8 {
    for (coros, 0..) |c, ci| {
        if (c.step_fn_id.len == 0) {
            return try a.dupe(u8, "r04-tmeta-coro-empty-step-fn: empty stepFnId");
        }
        if (c.coro_layout_hash.len == 0) {
            return try std.fmt.allocPrint(a, "r04-tmeta-coro-empty-hash: '{s}' missing coroLayoutHash", .{c.step_fn_id});
        }
        for (coros[0..ci]) |prev| {
            if (std.mem.eql(u8, prev.step_fn_id, c.step_fn_id)) {
                return try std.fmt.allocPrint(a, "r04-tmeta-coro-dup-fn: duplicate stepFnId '{s}'", .{c.step_fn_id});
            }
        }
        if (c.state_count < c.suspend_points.len) {
            return try std.fmt.allocPrint(
                a,
                "r04-tmeta-coro-state-count: '{s}' stateCount {d} < suspendPoints {d}",
                .{ c.step_fn_id, c.state_count, c.suspend_points.len },
            );
        }
        for (c.suspend_points, 0..) |sp, si| {
            if (sp.state_id < 1 or sp.state_id > MAX_SUSPEND_STATE) {
                return try std.fmt.allocPrint(
                    a,
                    "r04-tmeta-coro-state-range: '{s}' stateId {d} outside 1..65531",
                    .{ c.step_fn_id, sp.state_id },
                );
            }
            if (sp.anchor_key.len == 0) {
                return try std.fmt.allocPrint(
                    a,
                    "r04-tmeta-coro-empty-anchor: '{s}' stateId {d} empty anchorKey",
                    .{ c.step_fn_id, sp.state_id },
                );
            }
            for (c.suspend_points[0..si]) |prev| {
                if (prev.state_id == sp.state_id) {
                    return try std.fmt.allocPrint(
                        a,
                        "r04-tmeta-coro-dup-state: '{s}' duplicate stateId {d}",
                        .{ c.step_fn_id, sp.state_id },
                    );
                }
                if (std.mem.eql(u8, prev.anchor_key, sp.anchor_key)) {
                    return try std.fmt.allocPrint(
                        a,
                        "r04-tmeta-coro-dup-anchor: '{s}' duplicate anchorKey '{s}'",
                        .{ c.step_fn_id, sp.anchor_key },
                    );
                }
            }
            for (sp.live_slots, 0..) |slot, li| {
                if (slot.name.len == 0 or slot.type_name.len == 0) {
                    return try std.fmt.allocPrint(
                        a,
                        "r04-tmeta-coro-bad-slot: '{s}' stateId {d} slot[{d}] empty name/type",
                        .{ c.step_fn_id, sp.state_id, li },
                    );
                }
                const slot_end = std.math.add(u64, slot.slot_offset, coroSlotTypeByteSize(slot.type_name)) catch {
                    return try std.fmt.allocPrint(
                        a,
                        "r04-tmeta-coro-slot-bounds: '{s}' stateId {d} slot '{s}' offset {d} exceeds {d}",
                        .{ c.step_fn_id, sp.state_id, slot.name, slot.slot_offset, MAX_CORO_FRAME_BYTES },
                    );
                };
                if (slot_end > MAX_CORO_FRAME_BYTES) {
                    return try std.fmt.allocPrint(
                        a,
                        "r04-tmeta-coro-slot-bounds: '{s}' stateId {d} slot '{s}' end {d} exceeds {d}",
                        .{ c.step_fn_id, sp.state_id, slot.name, slot_end, MAX_CORO_FRAME_BYTES },
                    );
                }
                for (sp.live_slots[0..li]) |prev| {
                    if (std.mem.eql(u8, prev.name, slot.name)) {
                        return try std.fmt.allocPrint(
                            a,
                            "r04-tmeta-coro-dup-slot: '{s}' stateId {d} duplicate liveSlot '{s}'",
                            .{ c.step_fn_id, sp.state_id, slot.name },
                        );
                    }
                }
            }
        }
    }
    return null;
}

/// Append canonical RFC 8785 JCS JSON array for `coroutines[]`.
/// Key order:
///   entry: coroLayoutHash, isValueCoroutine, stateCount, stepFnId, suspendPoints
///   suspendPoint: anchorKey, liveSlots, stateId
///   liveSlot: name, slotOffset, type
pub fn appendCanonicalCoroutinesJson(
    out: *std.ArrayListUnmanaged(u8),
    a: std.mem.Allocator,
    coros: []const CoroReflectionDesc,
) !void {
    try out.append(a, '[');
    for (coros, 0..) |c, ci| {
        if (ci > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"coroLayoutHash\":");
        try ju.appendJsonString(out, a, c.coro_layout_hash);
        try out.print(a, ",\"isValueCoroutine\":{s},\"stateCount\":{d},\"stepFnId\":", .{
            if (c.is_value_coroutine) "true" else "false",
            c.state_count,
        });
        try ju.appendJsonString(out, a, c.step_fn_id);
        try out.appendSlice(a, ",\"suspendPoints\":[");
        for (c.suspend_points, 0..) |sp, si| {
            if (si > 0) try out.append(a, ',');
            try out.appendSlice(a, "{\"anchorKey\":");
            try ju.appendJsonString(out, a, sp.anchor_key);
            try out.appendSlice(a, ",\"liveSlots\":[");
            for (sp.live_slots, 0..) |ls, li| {
                if (li > 0) try out.append(a, ',');
                try out.appendSlice(a, "{\"name\":");
                try ju.appendJsonString(out, a, ls.name);
                try out.print(a, ",\"slotOffset\":{d},\"type\":", .{ls.slot_offset});
                try ju.appendJsonString(out, a, ls.type_name);
                try out.append(a, '}');
            }
            try out.print(a, "],\"stateId\":{d}}}", .{sp.state_id});
        }
        try out.appendSlice(a, "]}");
    }
    try out.append(a, ']');
}

fn findSuspendPointByAnchor(sps: []const CoroSuspendPoint, anchor: []const u8) ?*const CoroSuspendPoint {
    for (sps) |*sp| {
        if (std.mem.eql(u8, sp.anchor_key, anchor)) return sp;
    }
    return null;
}

fn findLiveSlotByName(slots: []const CoroLiveSlot, name: []const u8) ?*const CoroLiveSlot {
    for (slots) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

/// Classify hot-reload migration tier between old and new coroutine reflection tables.
pub fn diffCoroutinesAlloc(
    allocator: std.mem.Allocator,
    old_coros: []const CoroReflectionDesc,
    new_coros: []const CoroReflectionDesc,
    is_widening_fn: *const fn ([]const u8, []const u8) bool,
) !CoroReloadDiffReport {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var entries: std.ArrayListUnmanaged(CoroReloadDiff) = .empty;
    var all_compatible = true;

    for (old_coros) |old_c| {
        var found_new: ?*const CoroReflectionDesc = null;
        for (new_coros) |*nc| {
            if (std.mem.eql(u8, nc.step_fn_id, old_c.step_fn_id)) {
                found_new = nc;
                break;
            }
        }
        const new_c = found_new orelse {
            all_compatible = false;
            try entries.append(a, .{
                .step_fn_id = try a.dupe(u8, old_c.step_fn_id),
                .tier = .tier3_incompatible,
                .remaps = &.{},
                .reason = try a.dupe(u8, "coroutine removed in new .tmeta"),
            });
            continue;
        };

        if (std.mem.eql(u8, old_c.coro_layout_hash, new_c.coro_layout_hash) and
            old_c.is_value_coroutine == new_c.is_value_coroutine and
            old_c.suspend_points.len == new_c.suspend_points.len)
        {
            var remaps = try a.alloc(CoroStateRemap, old_c.suspend_points.len);
            var exact = true;
            for (old_c.suspend_points, 0..) |osp, i| {
                const nsp = new_c.suspend_points[i];
                if (osp.state_id != nsp.state_id or !std.mem.eql(u8, osp.anchor_key, nsp.anchor_key)) {
                    exact = false;
                    break;
                }
                remaps[i] = .{
                    .old_state_id = osp.state_id,
                    .new_state_id = nsp.state_id,
                    .anchor_key = try a.dupe(u8, osp.anchor_key),
                };
            }
            if (exact) {
                try entries.append(a, .{
                    .step_fn_id = try a.dupe(u8, old_c.step_fn_id),
                    .tier = .tier1_inplace,
                    .remaps = remaps,
                });
                continue;
            }
        }

        if (old_c.is_value_coroutine != new_c.is_value_coroutine) {
            all_compatible = false;
            try entries.append(a, .{
                .step_fn_id = try a.dupe(u8, old_c.step_fn_id),
                .tier = .tier3_incompatible,
                .remaps = &.{},
                .reason = try a.dupe(u8, "coroutine storage plane changed between managed and value"),
            });
            continue;
        }

        var remaps_list: std.ArrayListUnmanaged(CoroStateRemap) = .empty;
        var compatible = true;
        var reason: ?[]const u8 = null;

        for (old_c.suspend_points) |osp| {
            const nsp = findSuspendPointByAnchor(new_c.suspend_points, osp.anchor_key) orelse {
                compatible = false;
                reason = try std.fmt.allocPrint(a, "missing suspend anchor '{s}'", .{osp.anchor_key});
                break;
            };
            for (osp.live_slots) |ols| {
                const nls = findLiveSlotByName(nsp.live_slots, ols.name) orelse continue;
                if (!std.mem.eql(u8, ols.type_name, nls.type_name) and
                    !is_widening_fn(ols.type_name, nls.type_name))
                {
                    compatible = false;
                    reason = try std.fmt.allocPrint(
                        a,
                        "incompatible live slot '{s}' at anchor '{s}': '{s}' -> '{s}'",
                        .{ ols.name, osp.anchor_key, ols.type_name, nls.type_name },
                    );
                    break;
                }
            }
            if (!compatible) break;
            try remaps_list.append(a, .{
                .old_state_id = osp.state_id,
                .new_state_id = nsp.state_id,
                .anchor_key = try a.dupe(u8, osp.anchor_key),
            });
        }

        if (!compatible) all_compatible = false;
        try entries.append(a, .{
            .step_fn_id = try a.dupe(u8, old_c.step_fn_id),
            .tier = if (compatible) .tier2_migrate else .tier3_incompatible,
            .remaps = if (compatible) try remaps_list.toOwnedSlice(a) else &.{},
            .reason = reason,
        });
    }

    return .{
        .arena = arena,
        .all_compatible = all_compatible,
        .entries = try entries.toOwnedSlice(a),
    };
}

fn testWiden(from_t: []const u8, to_t: []const u8) bool {
    return (std.mem.eql(u8, from_t, "i16") and std.mem.eql(u8, to_t, "i32")) or
        (std.mem.eql(u8, from_t, "f32") and std.mem.eql(u8, to_t, "f64"));
}

test "pkg-tmeta-coroutines extracts, validates, serializes JCS, and classifies Tier 1/2/3 reloads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const v1_json =
        \\{"coroutines":[{"stepFnId":"sha256:aaa","coroLayoutHash":"sha256:111","isValueCoroutine":true,"stateCount":2,"suspendPoints":[{"stateId":2,"anchorKey":"block0:waitTicks:2","liveSlots":[{"name":"combo","type":"i16","slotOffset":12},{"name":"atk","type":"Handle<Entity>","slotOffset":8}]},{"stateId":1,"anchorKey":"block0:waitTicksOrSignal:1","liveSlots":[{"name":"atk","type":"Handle<Entity>","slotOffset":8}]}]}]}
    ;
    const v2_tier2_json =
        \\{"coroutines":[{"stepFnId":"sha256:aaa","coroLayoutHash":"sha256:222","isValueCoroutine":true,"stateCount":3,"suspendPoints":[{"stateId":1,"anchorKey":"block0:waitTicksOrSignal:1","liveSlots":[{"name":"atk","type":"Handle<Entity>","slotOffset":8}]},{"stateId":2,"anchorKey":"block0:waitTicks:extra","liveSlots":[]},{"stateId":3,"anchorKey":"block0:waitTicks:2","liveSlots":[{"name":"atk","type":"Handle<Entity>","slotOffset":8},{"name":"combo","type":"i32","slotOffset":16},{"name":"rage","type":"f32","slotOffset":20}]}]}]}
    ;
    const v3_bad_json =
        \\{"coroutines":[{"stepFnId":"sha256:aaa","coroLayoutHash":"sha256:333","isValueCoroutine":true,"stateCount":1,"suspendPoints":[{"stateId":1,"anchorKey":"block0:waitTicksOrSignal:1","liveSlots":[]}]}]}
    ;

    const p1 = try std.json.parseFromSlice(std.json.Value, a, v1_json, .{});
    const p2 = try std.json.parseFromSlice(std.json.Value, a, v2_tier2_json, .{});
    const p3 = try std.json.parseFromSlice(std.json.Value, a, v3_bad_json, .{});

    const c1 = try extractCoroutinesAlloc(a, p1.value.object);
    const c2 = try extractCoroutinesAlloc(a, p2.value.object);
    const c3 = try extractCoroutinesAlloc(a, p3.value.object);

    try std.testing.expectEqual(@as(?[]const u8, null), try validateCoroutinesAlloc(a, c1));
    try std.testing.expectEqual(@as(?[]const u8, null), try validateCoroutinesAlloc(a, c2));
    try std.testing.expectEqual(@as(?[]const u8, null), try validateCoroutinesAlloc(a, c3));

    // Verify canonical JCS output order (stateId sorted 1, 2; liveSlots sorted by slotOffset 8, 12)
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try appendCanonicalCoroutinesJson(&buf, a, c1);
    const expected =
        \\[{"coroLayoutHash":"sha256:111","isValueCoroutine":true,"stateCount":2,"stepFnId":"sha256:aaa","suspendPoints":[{"anchorKey":"block0:waitTicksOrSignal:1","liveSlots":[{"name":"atk","slotOffset":8,"type":"Handle<Entity>"}],"stateId":1},{"anchorKey":"block0:waitTicks:2","liveSlots":[{"name":"atk","slotOffset":8,"type":"Handle<Entity>"},{"name":"combo","slotOffset":12,"type":"i16"}],"stateId":2}]}]
    ;
    try std.testing.expectEqualStrings(expected, buf.items);

    // Tier 1: identical hash and anchors
    var d1 = try diffCoroutinesAlloc(std.testing.allocator, c1, c1, testWiden);
    defer d1.deinit();
    try std.testing.expect(d1.all_compatible);
    try std.testing.expectEqual(CoroReloadTier.tier1_inplace, d1.findByStepFnId("sha256:aaa").?.tier);

    // Tier 2: inserted suspend point, widened i16->i32, added slot
    var d2 = try diffCoroutinesAlloc(std.testing.allocator, c1, c2, testWiden);
    defer d2.deinit();
    try std.testing.expect(d2.all_compatible);
    const e2 = d2.findByStepFnId("sha256:aaa").?;
    try std.testing.expectEqual(CoroReloadTier.tier2_migrate, e2.tier);
    try std.testing.expectEqual(@as(u16, 2), e2.remaps[1].old_state_id);
    try std.testing.expectEqual(@as(u16, 3), e2.remaps[1].new_state_id);

    // Tier 3: deleted anchor
    var d3 = try diffCoroutinesAlloc(std.testing.allocator, c1, c3, testWiden);
    defer d3.deinit();
    try std.testing.expect(!d3.all_compatible);
    try std.testing.expectEqual(CoroReloadTier.tier3_incompatible, d3.findByStepFnId("sha256:aaa").?.tier);

    // Validation rejects duplicate stateId
    const bad_dup =
        \\{"coroutines":[{"stepFnId":"sha256:bbb","coroLayoutHash":"sha256:1","isValueCoroutine":false,"stateCount":2,"suspendPoints":[{"stateId":1,"anchorKey":"a","liveSlots":[]},{"stateId":1,"anchorKey":"b","liveSlots":[]}]}]}
    ;
    const pdup = try std.json.parseFromSlice(std.json.Value, a, bad_dup, .{});
    const cdup = try extractCoroutinesAlloc(a, pdup.value.object);
    const err_msg = (try validateCoroutinesAlloc(a, cdup)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, err_msg, "r04-tmeta-coro-dup-state") != null);

    // Validation rejects reserved stateId 65532 (STATE_RUNNING)
    const bad_res =
        \\{"coroutines":[{"stepFnId":"sha256:ccc","coroLayoutHash":"sha256:1","isValueCoroutine":false,"stateCount":1,"suspendPoints":[{"stateId":65532,"anchorKey":"a","liveSlots":[]}]}]}
    ;
    const pres = try std.json.parseFromSlice(std.json.Value, a, bad_res, .{});
    try std.testing.expectError(error.InvalidTmetaCoroutine, extractCoroutinesAlloc(a, pres.value.object));

    // Manifest `coroReloadFallback` defaults to reset_modified and parses trap/cancel strictly
    const mf_def = try std.json.parseFromSlice(std.json.Value, a, "{}", .{});
    try std.testing.expectEqual(CoroReloadFallback.reset_modified, try parseManifestCoroReloadFallback(mf_def.value.object));
    const mf_trap = try std.json.parseFromSlice(std.json.Value, a, "{\"coroReloadFallback\":\"trap\"}", .{});
    try std.testing.expectEqual(CoroReloadFallback.trap, try parseManifestCoroReloadFallback(mf_trap.value.object));
    const mf_cancel = try std.json.parseFromSlice(std.json.Value, a, "{\"coroReloadFallback\":\"cancel\"}", .{});
    try std.testing.expectEqual(CoroReloadFallback.cancel, try parseManifestCoroReloadFallback(mf_cancel.value.object));
    const mf_bad = try std.json.parseFromSlice(std.json.Value, a, "{\"coroReloadFallback\":\"explode\"}", .{});
    try std.testing.expectError(error.InvalidCoroReloadFallback, parseManifestCoroReloadFallback(mf_bad.value.object));

    // Validation rejects oversized slotOffset exceeding MAX_CORO_FRAME_BYTES (65536)
    const bad_off =
        \\{"coroutines":[{"stepFnId":"sha256:ddd","coroLayoutHash":"sha256:1","isValueCoroutine":true,"stateCount":1,"suspendPoints":[{"stateId":1,"anchorKey":"a","liveSlots":[{"name":"big","type":"i64","slotOffset":65532}]}]}]}
    ;
    const pbad_off = try std.json.parseFromSlice(std.json.Value, a, bad_off, .{});
    const cbad_off = try extractCoroutinesAlloc(a, pbad_off.value.object);
    const off_err = (try validateCoroutinesAlloc(a, cbad_off)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, off_err, "r04-tmeta-coro-slot-bounds") != null);
}
