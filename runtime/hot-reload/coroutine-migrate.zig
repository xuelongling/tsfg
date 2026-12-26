// SPDX-License-Identifier: MIT
//! Quiescent Frame-End Tier 1 / Tier 2 / Tier 3 Stackless Coroutine Hot-Reload Migration
//! driven by `.tmeta 1.4.0` `coroutines[]` reflection (`runtime/hot-reload/coroutine-migrate.zig`).
//!
//! Guarantees:
//!   1. Quiescent Guard: rejects migration with `error.ExecutionBusy` if ANY live coroutine
//!      is in `STATE_RUNNING (65532)`.
//!   2. Tier 1 (`tier1_inplace`): identical `coroLayoutHash` and matching `anchorKey`s preserve
//!      all live `ref_slots` / `val_slots` in-place (remapping `stateId` with 0-byte slot copy).
//!   3. Tier 2 (`tier2_migrate`): compatible `anchorKey`s migrate matching live slots by name,
//!      apply lossless numeric widenings (`schema_migrate.isSafeWidening`), zero added slots,
//!      and null removed `RefSlot`s cleanly via two-phase OOM-safe buffer staging.
//!   4. Tier 3 (`tier3_incompatible`):
//!      - `dev_hotreload`: honors `coroReloadFallback` (`reset_modified` default | `cancel` | `trap`).
//!      - `tpak_production`: strict fail-closed rollback leaving all coroutine frames untouched.
const std = @import("std");
const storage = @import("../ecs/archetype-storage.zig");
const schema_migrate = @import("../ecs/schema-migrate.zig");
const coro = @import("../ecs/coro-scheduler.zig");

pub const MAX_CORO_FRAME_BYTES: u32 = 65536;

pub const CoroMigrateError = error{
    ExecutionBusy,
    InvalidTmetaCoroutine,
    IncompatibleCoroutineMigration,
    InvalidFrameBuffer,
    OutOfMemory,
};

pub const CoroReloadFallback = enum(u8) {
    reset_modified = 0,
    trap = 1,
    cancel = 2,

    pub fn parse(s: []const u8) ?CoroReloadFallback {
        if (std.mem.eql(u8, s, "reset_modified")) return .reset_modified;
        if (std.mem.eql(u8, s, "trap")) return .trap;
        if (std.mem.eql(u8, s, "cancel")) return .cancel;
        return null;
    }
};

pub const CoroReloadMode = enum(u8) {
    dev_hotreload = 0,
    tpak_production = 1,
};

pub const CoroReloadTier = enum(u8) {
    tier1_inplace = 0,
    tier2_migrate = 1,
    tier3_incompatible = 2,
};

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

pub const ParsedCoroTable = struct {
    arena: std.heap.ArenaAllocator,
    coroutines: []const CoroReflectionDesc,

    pub fn deinit(self: *ParsedCoroTable) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

// ============================================================================
// `.tmeta 1.4.0` `coroutines[]` Parsing & Validation (mirrors pkg-tmeta-coroutines.zig)
// ============================================================================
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

pub fn parseTmetaCoroutinesAlloc(allocator: std.mem.Allocator, tmeta_json: []const u8) CoroMigrateError!ParsedCoroTable {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    if (tmeta_json.len == 0) {
        return .{ .arena = arena, .coroutines = &.{} };
    }
    const parsed = std.json.parseFromSlice(std.json.Value, a, tmeta_json, .{}) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidTmetaCoroutine;
    };
    if (parsed.value != .object) return error.InvalidTmetaCoroutine;

    var root = parsed.value.object;
    if (root.get("family")) |fv| {
        if (fv == .string and std.mem.eql(u8, fv.string, "tsfg.tmeta")) {
            const pay_v = root.get("payload") orelse return error.InvalidTmetaCoroutine;
            if (pay_v != .string) return error.InvalidTmetaCoroutine;
            const inner = std.json.parseFromSlice(std.json.Value, a, pay_v.string, .{}) catch |err| {
                return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidTmetaCoroutine;
            };
            if (inner.value != .object) return error.InvalidTmetaCoroutine;
            root = inner.value.object;
        }
    }

    const cv = root.get("coroutines") orelse return .{ .arena = arena, .coroutines = &.{} };
    if (cv == .null) return .{ .arena = arena, .coroutines = &.{} };
    if (cv != .array) return error.InvalidTmetaCoroutine;

    var list: std.ArrayListUnmanaged(CoroReflectionDesc) = .empty;
    for (cv.array.items) |item| {
        if (item != .object) return error.InvalidTmetaCoroutine;
        const co = item.object;
        const step_fn_id = jsonOptStr(co, "stepFnId") orelse return error.InvalidTmetaCoroutine;
        const layout_hash = jsonOptStr(co, "coroLayoutHash") orelse return error.InvalidTmetaCoroutine;
        const is_val = jsonOptBool(co, "isValueCoroutine") orelse false;
        const state_count_u64 = jsonOptU64(co, "stateCount") orelse return error.InvalidTmetaCoroutine;
        if (state_count_u64 > coro.MAX_SUSPEND_STATE) return error.InvalidTmetaCoroutine;

        var sps: std.ArrayListUnmanaged(CoroSuspendPoint) = .empty;
        if (co.get("suspendPoints")) |spv| {
            if (spv != .array) return error.InvalidTmetaCoroutine;
            for (spv.array.items) |sp_item| {
                if (sp_item != .object) return error.InvalidTmetaCoroutine;
                const spo = sp_item.object;
                const sid_u64 = jsonOptU64(spo, "stateId") orelse return error.InvalidTmetaCoroutine;
                if (sid_u64 < 1 or sid_u64 > coro.MAX_SUSPEND_STATE) return error.InvalidTmetaCoroutine;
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
                        if (soff < @sizeOf(coro.CoroFrameHeader)) return error.InvalidTmetaCoroutine;
                        const sz = typeByteSize(stype);
                        if (soff > MAX_CORO_FRAME_BYTES or sz > MAX_CORO_FRAME_BYTES - @as(usize, @intCast(soff))) {
                            return error.InvalidTmetaCoroutine;
                        }
                        try slots.append(a, .{
                            .name = try a.dupe(u8, sname),
                            .slot_offset = soff,
                            .type_name = try a.dupe(u8, stype),
                        });
                    }
                }
                for (slots.items, 0..) |sl, li| {
                    for (slots.items[0..li]) |prev| {
                        if (std.mem.eql(u8, prev.name, sl.name)) return error.InvalidTmetaCoroutine;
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
        if (state_count_u64 < sps.items.len) return error.InvalidTmetaCoroutine;
        for (sps.items, 0..) |sp, si| {
            for (sps.items[0..si]) |prev| {
                if (prev.state_id == sp.state_id or std.mem.eql(u8, prev.anchor_key, sp.anchor_key)) {
                    return error.InvalidTmetaCoroutine;
                }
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
    for (list.items, 0..) |c, ci| {
        for (list.items[0..ci]) |prev| {
            if (std.mem.eql(u8, prev.step_fn_id, c.step_fn_id)) return error.InvalidTmetaCoroutine;
        }
    }
    std.mem.sort(CoroReflectionDesc, list.items, {}, struct {
        fn lt(_: void, x: CoroReflectionDesc, y: CoroReflectionDesc) bool {
            return std.mem.order(u8, x.step_fn_id, y.step_fn_id) == .lt;
        }
    }.lt);

    return .{ .arena = arena, .coroutines = try list.toOwnedSlice(a) };
}

// ============================================================================
// Type Size, Reference Classification, and Lossless Numeric Widening
// ============================================================================
pub fn isValueTypeName(type_name: []const u8) bool {
    if (storage.ComponentFieldKind.fromName(type_name) != null) return true;
    if (std.mem.startsWith(u8, type_name, "Handle<")) return true;
    if (std.mem.startsWith(u8, type_name, "FixedArray<")) return true;
    const vals = [_][]const u8{
        "isize", "usize", "f16", "fx32", "fx64",
        "Vec2f", "Vec3f", "Vec4f", "Vec2fx", "Vec3fx",
        "Mat2f", "Mat3f", "Mat4f", "Quat", "YieldWait",
        "Pcg32", "Xoroshiro128Plus",
    };
    for (vals) |v| if (std.mem.eql(u8, type_name, v)) return true;
    return false;
}

pub fn isRefTypeName(type_name: []const u8) bool {
    if (std.mem.startsWith(u8, type_name, "ref:")) return true;
    return !isValueTypeName(type_name);
}

pub fn typeByteSize(type_name: []const u8) usize {
    if (storage.ComponentFieldKind.fromName(type_name)) |k| return k.byteSize();
    if (std.mem.startsWith(u8, type_name, "Handle<")) return 8;
    if (std.mem.startsWith(u8, type_name, "ref:")) return 8;
    if (std.mem.eql(u8, type_name, "isize") or std.mem.eql(u8, type_name, "usize")) return 8;
    if (std.mem.eql(u8, type_name, "f16")) return 2;
    if (std.mem.eql(u8, type_name, "fx32")) return 4;
    if (std.mem.eql(u8, type_name, "fx64")) return 8;
    if (std.mem.eql(u8, type_name, "Vec2f") or std.mem.eql(u8, type_name, "Vec2fx")) return 8;
    if (std.mem.eql(u8, type_name, "Vec3f") or std.mem.eql(u8, type_name, "Vec3fx") or std.mem.eql(u8, type_name, "YieldWait")) return 12;
    if (std.mem.eql(u8, type_name, "Vec4f") or std.mem.eql(u8, type_name, "Mat2f") or std.mem.eql(u8, type_name, "Quat")) return 16;
    if (std.mem.eql(u8, type_name, "Pcg32") or std.mem.eql(u8, type_name, "Xoroshiro128Plus")) return 16;
    if (std.mem.eql(u8, type_name, "Mat3f")) return 36;
    if (std.mem.eql(u8, type_name, "Mat4f")) return 64;
    if (std.mem.startsWith(u8, type_name, "FixedArray<") and type_name[type_name.len - 1] == '>') {
        const inner = type_name["FixedArray<".len .. type_name.len - 1];
        if (std.mem.lastIndexOfScalar(u8, inner, ',')) |comma| {
            const elem = std.mem.trim(u8, inner[0..comma], " ");
            const cnt_s = std.mem.trim(u8, inner[comma + 1 ..], " ");
            if (std.fmt.parseInt(usize, cnt_s, 10)) |cnt| {
                return std.math.mul(usize, typeByteSize(elem), cnt) catch 8;
            } else |_| {}
        }
    }
    return 8;
}

pub fn isSafeWideningTypeName(from_t: []const u8, to_t: []const u8) bool {
    const fk = storage.ComponentFieldKind.fromName(from_t) orelse return false;
    const tk = storage.ComponentFieldKind.fromName(to_t) orelse return false;
    return schema_migrate.isSafeWidening(fk, tk);
}

fn copyWidenedScalar(
    dst: []u8,
    src: []const u8,
    from_k: storage.ComponentFieldKind,
    to_k: storage.ComponentFieldKind,
) void {
    const f_val: f64 = switch (from_k) {
        .i8 => @floatFromInt(@as(i8, @bitCast(src[0]))),
        .i16 => @floatFromInt(std.mem.readInt(i16, src[0..2], .little)),
        .i32 => @floatFromInt(std.mem.readInt(i32, src[0..4], .little)),
        .u8 => @floatFromInt(src[0]),
        .u16 => @floatFromInt(std.mem.readInt(u16, src[0..2], .little)),
        .u32 => @floatFromInt(std.mem.readInt(u32, src[0..4], .little)),
        .f32 => @floatCast(@as(f32, @bitCast(std.mem.readInt(u32, src[0..4], .little)))),
        else => 0.0,
    };
    switch (to_k) {
        .f32 => std.mem.writeInt(u32, dst[0..4], @bitCast(@as(f32, @floatCast(f_val))), .little),
        .f64 => std.mem.writeInt(u64, dst[0..8], @bitCast(f_val), .little),
        .i16, .i32, .i64 => {
            const iv: i64 = switch (from_k) {
                .i8 => @as(i8, @bitCast(src[0])),
                .i16 => std.mem.readInt(i16, src[0..2], .little),
                .i32 => std.mem.readInt(i32, src[0..4], .little),
                .u8 => src[0],
                .u16 => std.mem.readInt(u16, src[0..2], .little),
                .u32 => std.mem.readInt(u32, src[0..4], .little),
                else => 0,
            };
            switch (to_k) {
                .i16 => std.mem.writeInt(i16, dst[0..2], @intCast(iv), .little),
                .i32 => std.mem.writeInt(i32, dst[0..4], @intCast(iv), .little),
                .i64 => std.mem.writeInt(i64, dst[0..8], iv, .little),
                else => {},
            }
        },
        .u16, .u32, .u64 => {
            const uv: u64 = switch (from_k) {
                .u8 => src[0],
                .u16 => std.mem.readInt(u16, src[0..2], .little),
                .u32 => std.mem.readInt(u32, src[0..4], .little),
                else => 0,
            };
            switch (to_k) {
                .u16 => std.mem.writeInt(u16, dst[0..2], @intCast(uv), .little),
                .u32 => std.mem.writeInt(u32, dst[0..4], @intCast(uv), .little),
                .u64 => std.mem.writeInt(u64, dst[0..8], uv, .little),
                else => {},
            }
        },
        else => {},
    }
}

// ============================================================================
// Migration Plan Representation & Tier 1 / Tier 2 / Tier 3 Classification
// ============================================================================
pub const SlotOpKind = enum(u8) {
    copy = 0,
    widen = 1,
    add_zero = 2,
};

pub const SlotMigrationOp = struct {
    kind: SlotOpKind,
    old_offset: usize = 0,
    new_offset: usize = 0,
    old_size: usize = 0,
    new_size: usize = 0,
    old_kind: ?storage.ComponentFieldKind = null,
    new_kind: ?storage.ComponentFieldKind = null,
};

pub const StateMigrationPlan = struct {
    old_state_id: u16,
    new_state_id: u16,
    anchor_key: []const u8,
    slot_ops: []const SlotMigrationOp = &.{},
    removed_ref_offsets: []const usize = &.{},
    incompatible_reason: ?[]const u8 = null,
};

pub const CoroMigrationEntry = struct {
    step_fn_id: []const u8,
    tier: CoroReloadTier,
    is_value_coroutine: bool,
    new_min_frame_bytes: usize = @sizeOf(coro.CoroFrameHeader),
    new_ref_slot_count: u16 = 0,
    state_plans: []const StateMigrationPlan = &.{},
    reason: ?[]const u8 = null,

    pub fn findStatePlan(self: *const CoroMigrationEntry, old_state_id: u16) ?*const StateMigrationPlan {
        for (self.state_plans) |*sp| {
            if (sp.old_state_id == old_state_id) return sp;
        }
        return null;
    }
};

pub const CoroMigrationPlan = struct {
    arena: std.heap.ArenaAllocator,
    all_compatible: bool,
    entries: []const CoroMigrationEntry,

    pub fn deinit(self: *CoroMigrationPlan) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findByStepFnId(self: *const CoroMigrationPlan, step_fn_id: []const u8) ?*const CoroMigrationEntry {
        for (self.entries) |*e| {
            if (std.mem.eql(u8, e.step_fn_id, step_fn_id)) return e;
        }
        return null;
    }
};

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

fn computeCoroFrameBounds(desc: *const CoroReflectionDesc) struct { min_bytes: usize, ref_count: u16 } {
    var max_end: usize = @sizeOf(coro.CoroFrameHeader);
    var max_ref_end: usize = @sizeOf(coro.CoroFrameHeader);
    for (desc.suspend_points) |sp| {
        for (sp.live_slots) |ls| {
            const off: usize = @intCast(ls.slot_offset);
            const sz = typeByteSize(ls.type_name);
            const end = off + sz;
            if (end > max_end) max_end = end;
            if (!desc.is_value_coroutine and isRefTypeName(ls.type_name)) {
                if (end > max_ref_end) max_ref_end = end;
            }
        }
    }
    const aligned = (max_end + 7) & ~@as(usize, 7);
    const ref_bytes = max_ref_end - @sizeOf(coro.CoroFrameHeader);
    const ref_count: u16 = @intCast((ref_bytes + 7) / 8);
    return .{ .min_bytes = aligned, .ref_count = ref_count };
}

pub fn buildCoroMigrationPlan(
    allocator: std.mem.Allocator,
    old_coros: []const CoroReflectionDesc,
    new_coros: []const CoroReflectionDesc,
) CoroMigrateError!CoroMigrationPlan {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var entries: std.ArrayListUnmanaged(CoroMigrationEntry) = .empty;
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
                .is_value_coroutine = old_c.is_value_coroutine,
                .reason = try a.dupe(u8, "coroutine removed in new .tmeta"),
            });
            continue;
        };

        if (old_c.is_value_coroutine != new_c.is_value_coroutine) {
            all_compatible = false;
            try entries.append(a, .{
                .step_fn_id = try a.dupe(u8, old_c.step_fn_id),
                .tier = .tier3_incompatible,
                .is_value_coroutine = new_c.is_value_coroutine,
                .reason = try a.dupe(u8, "coroutine storage plane changed between managed and value"),
            });
            continue;
        }

        const bounds = computeCoroFrameBounds(new_c);

        // Tier 1: identical `coroLayoutHash` and every old `anchorKey` maps to a new `stateId`
        // with unchanged slot offsets and types (0-byte slot move, stateId remap only).
        if (std.mem.eql(u8, old_c.coro_layout_hash, new_c.coro_layout_hash)) {
            var t1_plans = try a.alloc(StateMigrationPlan, old_c.suspend_points.len);
            var is_t1 = true;
            for (old_c.suspend_points, 0..) |osp, i| {
                const nsp = findSuspendPointByAnchor(new_c.suspend_points, osp.anchor_key) orelse {
                    is_t1 = false;
                    break;
                };
                if (osp.live_slots.len != nsp.live_slots.len) {
                    is_t1 = false;
                    break;
                }
                for (osp.live_slots, 0..) |ols, li| {
                    const nls = nsp.live_slots[li];
                    if (ols.slot_offset != nls.slot_offset or
                        !std.mem.eql(u8, ols.name, nls.name) or
                        !std.mem.eql(u8, ols.type_name, nls.type_name))
                    {
                        is_t1 = false;
                        break;
                    }
                }
                if (!is_t1) break;
                t1_plans[i] = .{
                    .old_state_id = osp.state_id,
                    .new_state_id = nsp.state_id,
                    .anchor_key = try a.dupe(u8, osp.anchor_key),
                };
            }
            if (is_t1) {
                try entries.append(a, .{
                    .step_fn_id = try a.dupe(u8, old_c.step_fn_id),
                    .tier = .tier1_inplace,
                    .is_value_coroutine = new_c.is_value_coroutine,
                    .new_min_frame_bytes = bounds.min_bytes,
                    .new_ref_slot_count = bounds.ref_count,
                    .state_plans = t1_plans,
                });
                continue;
            }
        }

        // Tier 2 vs Tier 3 per suspend point
        var state_plans = try a.alloc(StateMigrationPlan, old_c.suspend_points.len);
        var coro_compatible = true;
        var first_reason: ?[]const u8 = null;

        for (old_c.suspend_points, 0..) |osp, si| {
            const nsp = findSuspendPointByAnchor(new_c.suspend_points, osp.anchor_key) orelse {
                coro_compatible = false;
                const msg = try std.fmt.allocPrint(a, "missing suspend anchor '{s}'", .{osp.anchor_key});
                if (first_reason == null) first_reason = msg;
                state_plans[si] = .{
                    .old_state_id = osp.state_id,
                    .new_state_id = coro.STATE_CREATED,
                    .anchor_key = try a.dupe(u8, osp.anchor_key),
                    .incompatible_reason = msg,
                };
                continue;
            };

            var ops: std.ArrayListUnmanaged(SlotMigrationOp) = .empty;
            var rem_refs: std.ArrayListUnmanaged(usize) = .empty;
            var sp_ok = true;
            var sp_reason: ?[]const u8 = null;

            for (nsp.live_slots) |nls| {
                const nsz = typeByteSize(nls.type_name);
                if (findLiveSlotByName(osp.live_slots, nls.name)) |ols| {
                    const osz = typeByteSize(ols.type_name);
                    if (std.mem.eql(u8, ols.type_name, nls.type_name)) {
                        try ops.append(a, .{
                            .kind = .copy,
                            .old_offset = @intCast(ols.slot_offset),
                            .new_offset = @intCast(nls.slot_offset),
                            .old_size = osz,
                            .new_size = nsz,
                        });
                    } else if (isSafeWideningTypeName(ols.type_name, nls.type_name)) {
                        try ops.append(a, .{
                            .kind = .widen,
                            .old_offset = @intCast(ols.slot_offset),
                            .new_offset = @intCast(nls.slot_offset),
                            .old_size = osz,
                            .new_size = nsz,
                            .old_kind = storage.ComponentFieldKind.fromName(ols.type_name),
                            .new_kind = storage.ComponentFieldKind.fromName(nls.type_name),
                        });
                    } else {
                        sp_ok = false;
                        sp_reason = try std.fmt.allocPrint(
                            a,
                            "incompatible live slot '{s}' at anchor '{s}': '{s}' -> '{s}'",
                            .{ nls.name, osp.anchor_key, ols.type_name, nls.type_name },
                        );
                        break;
                    }
                } else {
                    try ops.append(a, .{
                        .kind = .add_zero,
                        .new_offset = @intCast(nls.slot_offset),
                        .new_size = nsz,
                    });
                }
            }

            if (sp_ok and !old_c.is_value_coroutine) {
                for (osp.live_slots) |ols| {
                    if (findLiveSlotByName(nsp.live_slots, ols.name) == null and isRefTypeName(ols.type_name)) {
                        try rem_refs.append(a, @intCast(ols.slot_offset));
                    }
                }
            }

            if (!sp_ok) {
                coro_compatible = false;
                if (first_reason == null) first_reason = sp_reason;
            }
            state_plans[si] = .{
                .old_state_id = osp.state_id,
                .new_state_id = if (sp_ok) nsp.state_id else coro.STATE_CREATED,
                .anchor_key = try a.dupe(u8, osp.anchor_key),
                .slot_ops = if (sp_ok) try ops.toOwnedSlice(a) else &.{},
                .removed_ref_offsets = if (sp_ok) try rem_refs.toOwnedSlice(a) else &.{},
                .incompatible_reason = sp_reason,
            };
        }

        if (!coro_compatible) all_compatible = false;
        try entries.append(a, .{
            .step_fn_id = try a.dupe(u8, old_c.step_fn_id),
            .tier = if (coro_compatible) .tier2_migrate else .tier3_incompatible,
            .is_value_coroutine = new_c.is_value_coroutine,
            .new_min_frame_bytes = bounds.min_bytes,
            .new_ref_slot_count = bounds.ref_count,
            .state_plans = state_plans,
            .reason = first_reason,
        });
    }

    return .{
        .arena = arena,
        .all_compatible = all_compatible,
        .entries = try entries.toOwnedSlice(a),
    };
}

// ============================================================================
// Quiescent Frame Instance Two-Phase Atomic Apply
// ============================================================================
pub const CoroFrameSlot = struct {
    step_fn_id: []const u8,
    bytes: []u8,
    ref_slot_count: u16 = 0,
    cancelled: bool = false,
    trapped: bool = false,

    pub fn header(self: *const CoroFrameSlot) coro.CoroFrameHeader {
        return coro.CoroFrameHeader.readLe(self.bytes[0..@sizeOf(coro.CoroFrameHeader)]);
    }
};

pub const CoroMigrationStats = struct {
    tier1_remapped: usize = 0,
    tier2_migrated: usize = 0,
    tier2_slots_copied: usize = 0,
    tier2_slots_widened: usize = 0,
    tier2_slots_added_zeroed: usize = 0,
    tier2_refs_nulled: usize = 0,
    tier3_reset: usize = 0,
    tier3_cancelled: usize = 0,
    tier3_trapped: usize = 0,
    skipped_terminal: usize = 0,
};

pub const FrameCancelHook = struct {
    ctx: ?*anyopaque = null,
    cancel_fn: *const fn (ctx: ?*anyopaque, frame_idx: usize) void,
};

pub const ApplyOptions = struct {
    mode: CoroReloadMode = .dev_hotreload,
    fallback: CoroReloadFallback = .reset_modified,
    reject_any_tier3_in_tpak: bool = true,
    cancel_hook: ?FrameCancelHook = null,
};

const StagedFrameAction = union(enum) {
    skip_terminal,
    tier1_remap: struct {
        new_state_id: u16,
        new_ref_slot_count: u16,
    },
    tier2_swap: struct {
        new_state_id: u16,
        new_bytes: []u8,
        new_ref_slot_count: u16,
        copied: usize,
        widened: usize,
        added: usize,
        refs_nulled: usize,
        removed_ref_offsets: []const usize,
    },
    tier3_fallback,
};

/// Atomically apply `plan` across all live coroutine frames at a quiescent frame-end boundary.
/// Any error (`ExecutionBusy`, `IncompatibleCoroutineMigration`, `OutOfMemory`, `InvalidFrameBuffer`)
/// leaves every live frame in `frames` 100% untouched.
pub fn applyCoroMigrationPlan(
    allocator: std.mem.Allocator,
    plan: *const CoroMigrationPlan,
    frames: []CoroFrameSlot,
    opts: ApplyOptions,
) CoroMigrateError!CoroMigrationStats {
    // Phase 0: Quiescent check + buffer validation + `.tpak` fail-closed preflight
    for (frames) |*fr| {
        if (fr.bytes.len < @sizeOf(coro.CoroFrameHeader)) return error.InvalidFrameBuffer;
        if (fr.header().state == coro.STATE_RUNNING) return error.ExecutionBusy;
    }

    if (opts.mode == .tpak_production and opts.reject_any_tier3_in_tpak and !plan.all_compatible) {
        return error.IncompatibleCoroutineMigration;
    }

    const actions = allocator.alloc(StagedFrameAction, frames.len) catch return error.OutOfMemory;
    @memset(actions, .skip_terminal);
    var committed = false;
    defer {
        if (!committed) {
            for (actions) |act| {
                if (act == .tier2_swap) allocator.free(act.tier2_swap.new_bytes);
            }
        }
        allocator.free(actions);
    }

    // Phase 1: Stage every Tier 2 buffer & verify per-frame compatibility (OOM-safe)
    for (frames, 0..) |*fr, idx| {
        const hdr = fr.header();
        if (coro.isTerminalState(hdr.state) or hdr.state == coro.STATE_CREATED) {
            actions[idx] = .skip_terminal;
            continue;
        }
        const entry = plan.findByStepFnId(fr.step_fn_id) orelse {
            actions[idx] = .skip_terminal;
            continue;
        };
        if (entry.tier == .tier3_incompatible) {
            const sp_opt = entry.findStatePlan(hdr.state);
            if (sp_opt == null or sp_opt.?.incompatible_reason != null or entry.state_plans.len == 0) {
                if (opts.mode == .tpak_production) return error.IncompatibleCoroutineMigration;
                actions[idx] = .tier3_fallback;
                continue;
            }
        }

        const sp = entry.findStatePlan(hdr.state) orelse {
            if (opts.mode == .tpak_production) return error.IncompatibleCoroutineMigration;
            actions[idx] = .tier3_fallback;
            continue;
        };
        if (sp.incompatible_reason != null) {
            if (opts.mode == .tpak_production) return error.IncompatibleCoroutineMigration;
            actions[idx] = .tier3_fallback;
            continue;
        }

        if (entry.tier == .tier1_inplace) {
            actions[idx] = .{ .tier1_remap = .{
                .new_state_id = sp.new_state_id,
                .new_ref_slot_count = entry.new_ref_slot_count,
            } };
            continue;
        }

        const target_len = @max(fr.bytes.len, entry.new_min_frame_bytes);
        const new_buf = allocator.alloc(u8, target_len) catch return error.OutOfMemory;
        errdefer allocator.free(new_buf);
        @memset(new_buf, 0);
        @memcpy(new_buf[0..@sizeOf(coro.CoroFrameHeader)], fr.bytes[0..@sizeOf(coro.CoroFrameHeader)]);

        var copied: usize = 0;
        var widened: usize = 0;
        var added: usize = 0;
        for (sp.slot_ops) |op| {
            switch (op.kind) {
                .copy => {
                    if (op.old_offset + op.old_size > fr.bytes.len or op.new_offset + op.new_size > new_buf.len) {
                        return error.InvalidFrameBuffer;
                    }
                    const n = @min(op.old_size, op.new_size);
                    @memcpy(new_buf[op.new_offset .. op.new_offset + n], fr.bytes[op.old_offset .. op.old_offset + n]);
                    copied += 1;
                },
                .widen => {
                    if (op.old_offset + op.old_size > fr.bytes.len or op.new_offset + op.new_size > new_buf.len) {
                        return error.InvalidFrameBuffer;
                    }
                    const fk = op.old_kind orelse return error.InvalidFrameBuffer;
                    const tk = op.new_kind orelse return error.InvalidFrameBuffer;
                    copyWidenedScalar(
                        new_buf[op.new_offset .. op.new_offset + op.new_size],
                        fr.bytes[op.old_offset .. op.old_offset + op.old_size],
                        fk,
                        tk,
                    );
                    widened += 1;
                },
                .add_zero => {
                    if (op.new_offset + op.new_size > new_buf.len) return error.InvalidFrameBuffer;
                    @memset(new_buf[op.new_offset .. op.new_offset + op.new_size], 0);
                    added += 1;
                },
            }
        }

        actions[idx] = .{
            .tier2_swap = .{
                .new_state_id = sp.new_state_id,
                .new_bytes = new_buf,
                .new_ref_slot_count = entry.new_ref_slot_count,
                .copied = copied,
                .widened = widened,
                .added = added,
                .refs_nulled = sp.removed_ref_offsets.len,
                .removed_ref_offsets = sp.removed_ref_offsets,
            },
        };
    }

    // Phase 2: Infallible commit
    committed = true;
    var stats = CoroMigrationStats{};
    for (frames, 0..) |*fr, idx| {
        switch (actions[idx]) {
            .skip_terminal => stats.skipped_terminal += 1,
            .tier1_remap => |p| {
                var hdr = fr.header();
                hdr.state = p.new_state_id;
                if (p.new_ref_slot_count > 0) {
                    hdr.coro_flags |= coro.CORO_FLAG_HAS_REF_SLOTS;
                } else {
                    hdr.coro_flags &= ~@as(u8, coro.CORO_FLAG_HAS_REF_SLOTS);
                }
                hdr.writeLe(fr.bytes[0..@sizeOf(coro.CoroFrameHeader)]);
                fr.ref_slot_count = p.new_ref_slot_count;
                stats.tier1_remapped += 1;
            },
            .tier2_swap => |sw| {
                // Null removed RefSlots in the outgoing frame before releasing it so GC never retains dead refs.
                for (sw.removed_ref_offsets) |off| {
                    if (off + 8 <= fr.bytes.len) @memset(fr.bytes[off .. off + 8], 0);
                }
                var hdr = coro.CoroFrameHeader.readLe(sw.new_bytes[0..@sizeOf(coro.CoroFrameHeader)]);
                hdr.state = sw.new_state_id;
                if (sw.new_ref_slot_count > 0) {
                    hdr.coro_flags |= coro.CORO_FLAG_HAS_REF_SLOTS;
                } else {
                    hdr.coro_flags &= ~@as(u8, coro.CORO_FLAG_HAS_REF_SLOTS);
                }
                hdr.writeLe(sw.new_bytes[0..@sizeOf(coro.CoroFrameHeader)]);
                allocator.free(fr.bytes);
                fr.bytes = sw.new_bytes;
                fr.ref_slot_count = sw.new_ref_slot_count;
                stats.tier2_migrated += 1;
                stats.tier2_slots_copied += sw.copied;
                stats.tier2_slots_widened += sw.widened;
                stats.tier2_slots_added_zeroed += sw.added;
                stats.tier2_refs_nulled += sw.refs_nulled;
            },
            .tier3_fallback => {
                if (fr.bytes.len > @sizeOf(coro.CoroFrameHeader)) {
                    @memset(fr.bytes[@sizeOf(coro.CoroFrameHeader)..], 0);
                }
                fr.ref_slot_count = 0;
                switch (opts.fallback) {
                    .reset_modified => {
                        const hdr = coro.CoroFrameHeader{ .state = coro.STATE_CREATED };
                        hdr.writeLe(fr.bytes[0..@sizeOf(coro.CoroFrameHeader)]);
                        stats.tier3_reset += 1;
                    },
                    .cancel => {
                        if (opts.cancel_hook) |hook| hook.cancel_fn(hook.ctx, idx);
                        const hdr = coro.CoroFrameHeader{ .state = coro.STATE_CANCELLED };
                        hdr.writeLe(fr.bytes[0..@sizeOf(coro.CoroFrameHeader)]);
                        fr.cancelled = true;
                        stats.tier3_cancelled += 1;
                    },
                    .trap => {
                        const hdr = coro.CoroFrameHeader{ .state = coro.STATE_FAULTED };
                        hdr.writeLe(fr.bytes[0..@sizeOf(coro.CoroFrameHeader)]);
                        fr.trapped = true;
                        stats.tier3_trapped += 1;
                    },
                }
            },
        }
    }
    return stats;
}

/// Convenience helper for `.tpak` production fail-closed preflight hook plugged into `TpakManager`.
pub fn validateTpakCoroutineUpgrade(
    allocator: std.mem.Allocator,
    old_tmeta_json: ?[]const u8,
    new_tmeta_json: []const u8,
    live_frames: []const CoroFrameSlot,
) CoroMigrateError!void {
    for (live_frames) |*fr| {
        if (fr.bytes.len < @sizeOf(coro.CoroFrameHeader)) return error.InvalidFrameBuffer;
        if (fr.header().state == coro.STATE_RUNNING) return error.ExecutionBusy;
    }

    const old_json = old_tmeta_json orelse return;
    if (old_json.len == 0) return;

    var old_tbl = try parseTmetaCoroutinesAlloc(allocator, old_json);
    defer old_tbl.deinit();
    if (old_tbl.coroutines.len == 0) return;

    var new_tbl = try parseTmetaCoroutinesAlloc(allocator, new_tmeta_json);
    defer new_tbl.deinit();

    var plan = try buildCoroMigrationPlan(allocator, old_tbl.coroutines, new_tbl.coroutines);
    defer plan.deinit();

    if (!plan.all_compatible) {
        return error.IncompatibleCoroutineMigration;
    }
}

// ============================================================================
// Unit Tests
// ============================================================================
fn makeTestFrame(alloc: std.mem.Allocator, step_fn_id: []const u8, size: usize, state: u16, refs: u16) !CoroFrameSlot {
    const buf = try alloc.alloc(u8, size);
    @memset(buf, 0);
    (coro.CoroFrameHeader{ .state = state, .wait_kind = 1, .wake_param = 50 }).writeLe(buf[0..8]);
    return .{ .step_fn_id = step_fn_id, .bytes = buf, .ref_slot_count = refs };
}

test "coroutine-migrate Tier 1 identical hash remaps stateId in-place with zero byte move" {
    const alloc = std.testing.allocator;
    const old_json =
        \\{"coroutines":[{"stepFnId":"sha256:boss","coroLayoutHash":"sha256:lay1","isValueCoroutine":true,"stateCount":2,"suspendPoints":[{"stateId":1,"anchorKey":"b0:wait:1","liveSlots":[{"name":"dmg","type":"i32","slotOffset":8}]},{"stateId":2,"anchorKey":"b0:wait:2","liveSlots":[{"name":"dmg","type":"i32","slotOffset":8}]}]}]}
    ;
    const new_json =
        \\{"coroutines":[{"stepFnId":"sha256:boss","coroLayoutHash":"sha256:lay1","isValueCoroutine":true,"stateCount":3,"suspendPoints":[{"stateId":1,"anchorKey":"b0:wait:1","liveSlots":[{"name":"dmg","type":"i32","slotOffset":8}]},{"stateId":2,"anchorKey":"b0:wait:new_mid","liveSlots":[]},{"stateId":3,"anchorKey":"b0:wait:2","liveSlots":[{"name":"dmg","type":"i32","slotOffset":8}]}]}]}
    ;
    var old_t = try parseTmetaCoroutinesAlloc(alloc, old_json);
    defer old_t.deinit();
    var new_t = try parseTmetaCoroutinesAlloc(alloc, new_json);
    defer new_t.deinit();
    var plan = try buildCoroMigrationPlan(alloc, old_t.coroutines, new_t.coroutines);
    defer plan.deinit();
    try std.testing.expect(plan.all_compatible);
    try std.testing.expectEqual(CoroReloadTier.tier1_inplace, plan.findByStepFnId("sha256:boss").?.tier);

    var frames = [_]CoroFrameSlot{try makeTestFrame(alloc, "sha256:boss", 16, 2, 0)};
    defer alloc.free(frames[0].bytes);
    const orig_ptr = frames[0].bytes.ptr;
    std.mem.writeInt(i32, frames[0].bytes[8..12], 777, .little);

    const stats = try applyCoroMigrationPlan(alloc, &plan, &frames, .{});
    try std.testing.expectEqual(@as(usize, 1), stats.tier1_remapped);
    try std.testing.expectEqual(orig_ptr, frames[0].bytes.ptr);
    try std.testing.expectEqual(@as(u16, 3), frames[0].header().state);
    try std.testing.expectEqual(@as(i32, 777), std.mem.readInt(i32, frames[0].bytes[8..12], .little));
}

test "coroutine-migrate Tier 2 widens slots, zeroes new slots, and nulls removed RefSlots" {
    const alloc = std.testing.allocator;
    const old_json =
        \\{"family":"tsfg.tmeta","payload":"{\"coroutines\":[{\"stepFnId\":\"sha256:ai\",\"coroLayoutHash\":\"sha256:old\",\"isValueCoroutine\":false,\"stateCount\":1,\"suspendPoints\":[{\"stateId\":1,\"anchorKey\":\"b0:charge\",\"liveSlots\":[{\"name\":\"env\",\"type\":\"ref:env\",\"slotOffset\":8},{\"name\":\"dead_obj\",\"type\":\"BossRef\",\"slotOffset\":16},{\"name\":\"combo\",\"type\":\"i16\",\"slotOffset\":24}]}]}]}"}
    ;
    const new_json =
        \\{"coroutines":[{"stepFnId":"sha256:ai","coroLayoutHash":"sha256:new","isValueCoroutine":false,"stateCount":2,"suspendPoints":[{"stateId":1,"anchorKey":"b0:intro","liveSlots":[]},{"stateId":2,"anchorKey":"b0:charge","liveSlots":[{"name":"env","type":"ref:env","slotOffset":8},{"name":"combo","type":"i32","slotOffset":16},{"name":"rage","type":"f32","slotOffset":20}]}]}]}
    ;
    var old_t = try parseTmetaCoroutinesAlloc(alloc, old_json);
    defer old_t.deinit();
    var new_t = try parseTmetaCoroutinesAlloc(alloc, new_json);
    defer new_t.deinit();
    var plan = try buildCoroMigrationPlan(alloc, old_t.coroutines, new_t.coroutines);
    defer plan.deinit();
    try std.testing.expect(plan.all_compatible);
    try std.testing.expectEqual(CoroReloadTier.tier2_migrate, plan.findByStepFnId("sha256:ai").?.tier);

    var frames = [_]CoroFrameSlot{try makeTestFrame(alloc, "sha256:ai", 32, 1, 2)};
    defer alloc.free(frames[0].bytes);
    std.mem.writeInt(u64, frames[0].bytes[8..16], 0xCAFE_BABE_1122_3344, .little);
    std.mem.writeInt(u64, frames[0].bytes[16..24], 0xDEAD_BEEF_5566_7788, .little);
    std.mem.writeInt(i16, frames[0].bytes[24..26], -12, .little);

    const stats = try applyCoroMigrationPlan(alloc, &plan, &frames, .{});
    try std.testing.expectEqual(@as(usize, 1), stats.tier2_migrated);
    try std.testing.expectEqual(@as(usize, 1), stats.tier2_slots_copied);
    try std.testing.expectEqual(@as(usize, 1), stats.tier2_slots_widened);
    try std.testing.expectEqual(@as(usize, 1), stats.tier2_slots_added_zeroed);
    try std.testing.expectEqual(@as(usize, 1), stats.tier2_refs_nulled);
    try std.testing.expectEqual(@as(u16, 2), frames[0].header().state);
    try std.testing.expectEqual(@as(u64, 0xCAFE_BABE_1122_3344), std.mem.readInt(u64, frames[0].bytes[8..16], .little));
    try std.testing.expectEqual(@as(i32, -12), std.mem.readInt(i32, frames[0].bytes[16..20], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, frames[0].bytes[20..24], .little));
}

test "coroutine-migrate Tier 3 dev-hotreload reset/cancel/trap vs .tpak fail-closed rollback and running guard" {
    const alloc = std.testing.allocator;
    const old_json =
        \\{"coroutines":[{"stepFnId":"sha256:skill","coroLayoutHash":"sha256:v1","isValueCoroutine":true,"stateCount":2,"suspendPoints":[{"stateId":1,"anchorKey":"b0:windup","liveSlots":[{"name":"x","type":"i32","slotOffset":8}]},{"stateId":2,"anchorKey":"b0:strike","liveSlots":[{"name":"x","type":"i32","slotOffset":8}]}]}]}
    ;
    const new_json =
        \\{"coroutines":[{"stepFnId":"sha256:skill","coroLayoutHash":"sha256:v2","isValueCoroutine":true,"stateCount":1,"suspendPoints":[{"stateId":1,"anchorKey":"b0:windup","liveSlots":[{"name":"x","type":"i32","slotOffset":8}]}]}]}
    ;
    var old_t = try parseTmetaCoroutinesAlloc(alloc, old_json);
    defer old_t.deinit();
    var new_t = try parseTmetaCoroutinesAlloc(alloc, new_json);
    defer new_t.deinit();
    var plan = try buildCoroMigrationPlan(alloc, old_t.coroutines, new_t.coroutines);
    defer plan.deinit();
    try std.testing.expect(!plan.all_compatible);
    try std.testing.expectEqual(CoroReloadTier.tier3_incompatible, plan.findByStepFnId("sha256:skill").?.tier);

    // 1. Quiescent guard rejects STATE_RUNNING without mutating frames.
    var running_frames = [_]CoroFrameSlot{try makeTestFrame(alloc, "sha256:skill", 16, coro.STATE_RUNNING, 0)};
    defer alloc.free(running_frames[0].bytes);
    try std.testing.expectError(error.ExecutionBusy, applyCoroMigrationPlan(alloc, &plan, &running_frames, .{}));

    // 2. .tpak production mode fails closed and preserves old frame untouched!
    var prod_frames = [_]CoroFrameSlot{try makeTestFrame(alloc, "sha256:skill", 16, 2, 0)};
    defer alloc.free(prod_frames[0].bytes);
    std.mem.writeInt(i32, prod_frames[0].bytes[8..12], 999, .little);
    try std.testing.expectError(
        error.IncompatibleCoroutineMigration,
        applyCoroMigrationPlan(alloc, &plan, &prod_frames, .{ .mode = .tpak_production }),
    );
    try std.testing.expectError(
        error.IncompatibleCoroutineMigration,
        validateTpakCoroutineUpgrade(alloc, old_json, new_json, &prod_frames),
    );
    try std.testing.expectEqual(@as(u16, 2), prod_frames[0].header().state);
    try std.testing.expectEqual(@as(i32, 999), std.mem.readInt(i32, prod_frames[0].bytes[8..12], .little));

    // 3. dev-hotreload reset_modified resets affected instance to state 0 and preserves compatible sibling!
    var dev_frames = [_]CoroFrameSlot{
        try makeTestFrame(alloc, "sha256:skill", 16, 1, 0),
        try makeTestFrame(alloc, "sha256:skill", 16, 2, 0),
    };
    defer alloc.free(dev_frames[0].bytes);
    defer alloc.free(dev_frames[1].bytes);
    std.mem.writeInt(i32, dev_frames[0].bytes[8..12], 123, .little);
    std.mem.writeInt(i32, dev_frames[1].bytes[8..12], 456, .little);
    const st_reset = try applyCoroMigrationPlan(alloc, &plan, &dev_frames, .{
        .mode = .dev_hotreload,
        .fallback = .reset_modified,
    });
    try std.testing.expectEqual(@as(usize, 1), st_reset.tier2_migrated);
    try std.testing.expectEqual(@as(usize, 1), st_reset.tier3_reset);
    try std.testing.expectEqual(@as(u16, 1), dev_frames[0].header().state);
    try std.testing.expectEqual(@as(i32, 123), std.mem.readInt(i32, dev_frames[0].bytes[8..12], .little));
    try std.testing.expectEqual(coro.STATE_CREATED, dev_frames[1].header().state);
    try std.testing.expectEqual(@as(i32, 0), std.mem.readInt(i32, dev_frames[1].bytes[8..12], .little));

    // 4. dev-hotreload cancel & trap fallback policies.
    var cancel_called: usize = 0;
    const Hook = struct {
        fn onCancel(ctx: ?*anyopaque, _: usize) void {
            const p: *usize = @ptrCast(@alignCast(ctx.?));
            p.* += 1;
        }
    };
    var cancel_frames = [_]CoroFrameSlot{try makeTestFrame(alloc, "sha256:skill", 16, 2, 0)};
    defer alloc.free(cancel_frames[0].bytes);
    const st_cancel = try applyCoroMigrationPlan(alloc, &plan, &cancel_frames, .{
        .mode = .dev_hotreload,
        .fallback = .cancel,
        .cancel_hook = .{ .ctx = &cancel_called, .cancel_fn = &Hook.onCancel },
    });
    try std.testing.expectEqual(@as(usize, 1), st_cancel.tier3_cancelled);
    try std.testing.expectEqual(@as(usize, 1), cancel_called);
    try std.testing.expectEqual(coro.STATE_CANCELLED, cancel_frames[0].header().state);
    try std.testing.expect(cancel_frames[0].cancelled);

    var trap_frames = [_]CoroFrameSlot{try makeTestFrame(alloc, "sha256:skill", 16, 2, 0)};
    defer alloc.free(trap_frames[0].bytes);
    std.mem.writeInt(i32, trap_frames[0].bytes[8..12], 888, .little);
    trap_frames[0].ref_slot_count = 1;
    var trap_hdr = trap_frames[0].header();
    trap_hdr.coro_flags = coro.CORO_FLAG_HAS_REF_SLOTS;
    trap_hdr.writeLe(trap_frames[0].bytes[0..8]);
    const st_trap = try applyCoroMigrationPlan(alloc, &plan, &trap_frames, .{
        .mode = .dev_hotreload,
        .fallback = .trap,
    });
    try std.testing.expectEqual(@as(usize, 1), st_trap.tier3_trapped);
    try std.testing.expectEqual(coro.STATE_FAULTED, trap_frames[0].header().state);
    try std.testing.expectEqual(@as(u16, 0), trap_frames[0].ref_slot_count);
    try std.testing.expect(!trap_frames[0].header().hasRefSlots());
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, trap_frames[0].bytes[8..16], .little));
    try std.testing.expect(trap_frames[0].trapped);
}

test "coroutine-migrate shrinks ref slots, syncs HAS_REF_SLOTS, checks RUNNING with null old tmeta, and caps slotOffset" {
    const alloc = std.testing.allocator;

    // 1. Shrinking ref slots 2 -> 1 -> 0 updates ref_slot_count and CORO_FLAG_HAS_REF_SLOTS.
    const json_2ref =
        \\{"coroutines":[{"stepFnId":"sha256:shr","coroLayoutHash":"sha256:r2","isValueCoroutine":false,"stateCount":1,"suspendPoints":[{"stateId":1,"anchorKey":"b0:s","liveSlots":[{"name":"a","type":"ref:a","slotOffset":8},{"name":"b","type":"ref:b","slotOffset":16}]}]}]}
    ;
    const json_1ref =
        \\{"coroutines":[{"stepFnId":"sha256:shr","coroLayoutHash":"sha256:r1","isValueCoroutine":false,"stateCount":1,"suspendPoints":[{"stateId":1,"anchorKey":"b0:s","liveSlots":[{"name":"a","type":"ref:a","slotOffset":8},{"name":"scalar","type":"u64","slotOffset":16}]}]}]}
    ;
    const json_0ref =
        \\{"coroutines":[{"stepFnId":"sha256:shr","coroLayoutHash":"sha256:r0","isValueCoroutine":false,"stateCount":1,"suspendPoints":[{"stateId":1,"anchorKey":"b0:s","liveSlots":[{"name":"scalar","type":"u64","slotOffset":8}]}]}]}
    ;
    var t2 = try parseTmetaCoroutinesAlloc(alloc, json_2ref);
    defer t2.deinit();
    var t1 = try parseTmetaCoroutinesAlloc(alloc, json_1ref);
    defer t1.deinit();
    var t0 = try parseTmetaCoroutinesAlloc(alloc, json_0ref);
    defer t0.deinit();

    var plan_2_1 = try buildCoroMigrationPlan(alloc, t2.coroutines, t1.coroutines);
    defer plan_2_1.deinit();
    var frames = [_]CoroFrameSlot{try makeTestFrame(alloc, "sha256:shr", 24, 1, 2)};
    defer alloc.free(frames[0].bytes);
    _ = try applyCoroMigrationPlan(alloc, &plan_2_1, &frames, .{});
    try std.testing.expectEqual(@as(u16, 1), frames[0].ref_slot_count);
    try std.testing.expect(frames[0].header().hasRefSlots());

    var plan_1_0 = try buildCoroMigrationPlan(alloc, t1.coroutines, t0.coroutines);
    defer plan_1_0.deinit();
    _ = try applyCoroMigrationPlan(alloc, &plan_1_0, &frames, .{});
    try std.testing.expectEqual(@as(u16, 0), frames[0].ref_slot_count);
    try std.testing.expect(!frames[0].header().hasRefSlots());

    // 2. validateTpakCoroutineUpgrade checks STATE_RUNNING even when old_tmeta_json is null.
    var running = [_]CoroFrameSlot{try makeTestFrame(alloc, "sha256:shr", 16, coro.STATE_RUNNING, 0)};
    defer alloc.free(running[0].bytes);
    try std.testing.expectError(error.ExecutionBusy, validateTpakCoroutineUpgrade(alloc, null, json_0ref, &running));

    // 3. parseTmetaCoroutinesAlloc rejects slotOffset + size > MAX_CORO_FRAME_BYTES.
    const json_oob_off =
        \\{"coroutines":[{"stepFnId":"sha256:big","coroLayoutHash":"sha256:b","isValueCoroutine":true,"stateCount":1,"suspendPoints":[{"stateId":1,"anchorKey":"b0:s","liveSlots":[{"name":"x","type":"u32","slotOffset":65540}]}]}]}
    ;
    const json_oob_end =
        \\{"coroutines":[{"stepFnId":"sha256:big","coroLayoutHash":"sha256:b","isValueCoroutine":true,"stateCount":1,"suspendPoints":[{"stateId":1,"anchorKey":"b0:s","liveSlots":[{"name":"x","type":"u64","slotOffset":65532}]}]}]}
    ;
    try std.testing.expectError(error.InvalidTmetaCoroutine, parseTmetaCoroutinesAlloc(alloc, json_oob_off));
    try std.testing.expectError(error.InvalidTmetaCoroutine, parseTmetaCoroutinesAlloc(alloc, json_oob_end));
}
