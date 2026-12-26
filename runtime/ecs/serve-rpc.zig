// SPDX-License-Identifier: MIT
//! Persistent `--serve` JSON-RPC Handler for `.tmeta` Dual-Layer Live Parameter Tweaking
//! (`method: "tweak_components"`) and Dynamic ECS Inspection / SIMD + AOT Stepping.
const std = @import("std");
const engine = @import("../tsfg-runtime.zig");
const platform = @import("../tsfg-platform.zig");

const ecs = engine.ecs;

const HeldLock = struct {
    col: *ecs.DynamicColumn,
    is_write: bool,
};

pub const ServeEcsState = struct {
    allocator: std.mem.Allocator,
    loaded_dlls: std.StringHashMapUnmanaged(platform.DynLibHandle) = .empty,
    held_locks: std.ArrayListUnmanaged(HeldLock) = .empty,
    system_ticks: ecs.SystemTickTracker = .{},

    pub fn init(allocator: std.mem.Allocator) ServeEcsState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ServeEcsState) void {
        self.system_ticks.deinit(self.allocator);
        self.releaseAllLocks();
        self.held_locks.deinit(self.allocator);
        var it = self.loaded_dlls.iterator();
        while (it.next()) |entry| {
            platform.closeLibrary(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.loaded_dlls.deinit(self.allocator);
    }

    pub fn releaseAllLocks(self: *ServeEcsState) void {
        var i = self.held_locks.items.len;
        while (i > 0) {
            i -= 1;
            const hl = self.held_locks.items[i];
            if (hl.is_write) hl.col.releaseWrite() else hl.col.releaseRead();
        }
        self.held_locks.clearRetainingCapacity();
    }

    fn getOrOpenDll(self: *ServeEcsState, dll_path: []const u8) !platform.DynLibHandle {
        if (self.loaded_dlls.get(dll_path)) |h| return h;
        const h = platform.openLibrary(self.allocator, dll_path) orelse return error.LibraryLoadFailed;
        errdefer platform.closeLibrary(h);
        const key = try self.allocator.dupe(u8, dll_path);
        errdefer self.allocator.free(key);
        try self.loaded_dlls.put(self.allocator, key, h);
        return h;
    }
};

fn appendJsonEscaped(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (c < 0x20) {
                    try out.print(allocator, "\\u{x:0>4}", .{c});
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

fn appendRpcPrefix(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, req_obj: std.json.ObjectMap, method: []const u8, ok: bool) !void {
    try out.append(allocator, '{');
    if (req_obj.get("jsonrpc") != null or req_obj.get("id") != null) {
        try out.appendSlice(allocator, "\"jsonrpc\":\"2.0\",");
        if (req_obj.get("id")) |id_val| {
            try out.appendSlice(allocator, "\"id\":");
            switch (id_val) {
                .integer => |iv| try out.print(allocator, "{d},", .{iv}),
                .string => |sv| {
                    try appendJsonEscaped(out, allocator, sv);
                    try out.append(allocator, ',');
                },
                else => try out.appendSlice(allocator, "null,"),
            }
        }
    }
    try out.print(allocator, "\"ok\":{s},\"method\":", .{if (ok) "true" else "false"});
    try appendJsonEscaped(out, allocator, method);
}

fn writeRpcError(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    req_obj: std.json.ObjectMap,
    method: []const u8,
    code: []const u8,
    reason: []const u8,
) !void {
    try appendRpcPrefix(out, allocator, req_obj, method, false);
    try out.appendSlice(allocator, ",\"code\":");
    try appendJsonEscaped(out, allocator, code);
    try out.appendSlice(allocator, ",\"error\":");
    try appendJsonEscaped(out, allocator, code);
    try out.appendSlice(allocator, ",\"reason\":");
    try appendJsonEscaped(out, allocator, reason);
    try out.appendSlice(allocator, ",\"applied\":0}\n");
}

fn jsonToRawTweakValue(val: std.json.Value) ecs.TweakRawValue {
    return switch (val) {
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .bool => |b| .{ .boolean = b },
        .number_string => |s| blk: {
            if (std.fmt.parseInt(i64, s, 10)) |iv| break :blk .{ .int = iv } else |_| {}
            if (std.fmt.parseInt(u64, s, 10)) |uv| break :blk .{ .uint = uv } else |_| {}
            if (std.fmt.parseFloat(f64, s)) |fv| break :blk .{ .float = fv } else |_| {}
            break :blk .invalid_type;
        },
        else => .invalid_type,
    };
}

fn jsonAsU64(val: std.json.Value) !u64 {
    return switch (val) {
        .integer => |i| if (i < 0) error.InvalidValue else @intCast(i),
        .number_string => |s| std.fmt.parseInt(u64, s, 10),
        else => error.InvalidValue,
    };
}

fn jsonAsF64(val: std.json.Value) !f64 {
    return switch (val) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s),
        else => error.InvalidValue,
    };
}

fn jsonAsI64(val: std.json.Value) !i64 {
    return switch (val) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i64, s, 10),
        else => error.InvalidValue,
    };
}

fn parseEntityHandle(val: std.json.Value) !ecs.EntityHandle {
    if (val != .object) return error.StaleEntity;
    const idx_v = val.object.get("index") orelse return error.StaleEntity;
    const gen_v = val.object.get("generation") orelse return error.StaleEntity;
    const idx_u64 = jsonAsU64(idx_v) catch return error.StaleEntity;
    const gen_u64 = jsonAsU64(gen_v) catch return error.StaleEntity;
    if (idx_u64 > std.math.maxInt(u32) or gen_u64 > std.math.maxInt(u32)) return error.StaleEntity;
    return .{ .index = @intCast(idx_u64), .generation = @intCast(gen_u64) };
}

fn parseFieldRef(val: std.json.Value) !ecs.FieldRef {
    return switch (val) {
        .array => |arr| blk: {
            if (arr.items.len < 2) return error.InvalidFieldRef;
            break :blk .{
                .access_idx = @intCast(try jsonAsU64(arr.items[0])),
                .field_idx = @intCast(try jsonAsU64(arr.items[1])),
            };
        },
        .object => |obj| blk: {
            const ai = obj.get("accessIndex") orelse obj.get("access_idx") orelse return error.InvalidFieldRef;
            const fi = obj.get("fieldIndex") orelse obj.get("field_idx") orelse return error.InvalidFieldRef;
            break :blk .{
                .access_idx = @intCast(try jsonAsU64(ai)),
                .field_idx = @intCast(try jsonAsU64(fi)),
            };
        },
        else => error.InvalidFieldRef,
    };
}

fn parseBatchOpKind(name: []const u8) !ecs.ChunkBatchOpKind {
    inline for (@typeInfo(ecs.ChunkBatchOpKind).@"enum".fields) |f| {
        if (std.mem.eql(u8, name, f.name)) return @enumFromInt(f.value);
    }
    return error.UnknownBatchOpKind;
}

pub const LoadTmetaResult = struct {
    registered: usize = 0,
    stripped: usize = 0,
};

fn registerComponentsArray(
    allocator: std.mem.Allocator,
    world: *ecs.DynamicEcsWorld,
    arr: []const std.json.Value,
) !LoadTmetaResult {
    var stats = LoadTmetaResult{};
    for (arr) |cv| {
        if (cv != .object) continue;
        const co = cv.object;
        const cname_v = co.get("name") orelse continue;
        if (cname_v != .string or cname_v.string.len == 0) continue;
        const f_arr_v = co.get("fields") orelse continue;
        if (f_arr_v != .array or f_arr_v.array.items.len == 0) continue;

        const is_stripped = if (co.get("stripped")) |sv| (sv == .bool and sv.bool) else false;
        if (world.findComponentByName(cname_v.string)) |existing_id| {
            try world.setComponentMetadataStripped(existing_id, is_stripped);
            if (is_stripped) stats.stripped += 1;
            continue;
        }

        const finits = try allocator.alloc(ecs.ComponentFieldInit, f_arr_v.array.items.len);
        defer allocator.free(finits);
        var all_scalar = true;
        for (f_arr_v.array.items, 0..) |fv, fi| {
            if (fv != .object) {
                all_scalar = false;
                break;
            }
            const fo = fv.object;
            const fname_v = fo.get("name") orelse {
                all_scalar = false;
                break;
            };
            const fkind_v = fo.get("kind") orelse fo.get("type") orelse {
                all_scalar = false;
                break;
            };
            if (fname_v != .string or fkind_v != .string) {
                all_scalar = false;
                break;
            }
            const kind = ecs.ComponentFieldKind.fromName(fkind_v.string) orelse {
                all_scalar = false;
                break;
            };
            const explicit_off: ?usize = if (fo.get("offset")) |ov| @intCast(try jsonAsU64(ov)) else null;
            finits[fi] = .{ .name = fname_v.string, .kind = kind, .offset = explicit_off };
        }
        if (!all_scalar) continue;
        _ = try world.registerComponentSchemaWithOptions(cname_v.string, finits, is_stripped);
        stats.registered += 1;
        if (is_stripped) stats.stripped += 1;
    }
    return stats;
}

pub fn loadTmetaBytesIntoWorld(
    allocator: std.mem.Allocator,
    eng: *engine.TsfgEngine,
    bytes: []const u8,
) !LoadTmetaResult {
    try engine.r04_protocols.validateTmetaEnvelope(allocator, bytes, null);
    var env_parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer env_parsed.deinit();
    if (env_parsed.value != .object) return error.MalformedJson;
    const payload_v = env_parsed.value.object.get("payload") orelse return error.MalformedJson;
    if (payload_v != .string) return error.MalformedJson;

    var pay_parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload_v.string, .{});
    defer pay_parsed.deinit();
    if (pay_parsed.value != .object) return error.MalformedJson;
    const types_v = pay_parsed.value.object.get("types") orelse return .{};
    if (types_v != .array) return error.MalformedJson;
    return registerComponentsArray(allocator, &eng.dynamic_world, types_v.array.items);
}

pub fn loadTmetaFileIntoWorld(
    allocator: std.mem.Allocator,
    io: std.Io,
    eng: *engine.TsfgEngine,
    tmeta_path: []const u8,
) !LoadTmetaResult {
    if (comptime @import("../tsfg-platform.zig").IS_WASM) return error.FileNotFound;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, tmeta_path, allocator, .limited(8 * 1024 * 1024));
    defer allocator.free(bytes);
    return loadTmetaBytesIntoWorld(allocator, eng, bytes);
}

fn appendBroadcastTweaks(
    allocator: std.mem.Allocator,
    world: *const ecs.DynamicEcsWorld,
    tweak_list: *std.ArrayListUnmanaged(ecs.ComponentFieldTweak),
    comp_name: ?[]const u8,
    comp_id_opt: ?u32,
    field_name: ?[]const u8,
    field_index: ?usize,
    raw_val: ecs.TweakRawValue,
) ecs.EcsError!void {
    const comp_id: u32 = if (comp_name) |cname|
        world.findComponentByName(cname) orelse return error.UnknownComponent
    else if (comp_id_opt) |cid| blk: {
        if (cid >= world.schemas.items.len) return error.UnknownComponent;
        break :blk cid;
    } else return error.UnknownComponent;

    const schema = &world.schemas.items[comp_id];
    if (field_name != null and schema.metadata_stripped) return error.StrippedMetadata;
    const field_idx: usize = if (field_name) |fname|
        schema.findField(fname) orelse return error.UnknownField
    else if (field_index) |fi| blk: {
        if (fi >= schema.fields.len) return error.UnknownField;
        break :blk fi;
    } else return error.UnknownField;

    // Validate type/range even if 0 entities currently hold this component.
    _ = try ecs.coerceTweakValue(schema.fields[field_idx].kind, raw_val);

    const bit = ecs.DynamicEcsWorld.maskFor(comp_id);
    for (world.records.items, 0..) |rec, idx| {
        if (!rec.alive) continue;
        if ((world.archetypes.items[rec.arch_idx].mask & bit) == 0) continue;
        tweak_list.append(allocator, .{
            .entity = .{ .index = @intCast(idx), .generation = rec.generation },
            .component_name = comp_name,
            .comp_id = if (comp_name == null) comp_id else null,
            .field_name = field_name,
            .field_index = if (field_name == null) field_idx else null,
            .value = raw_val,
        }) catch return error.OutOfMemory;
    }
}

fn handleTweakComponents(
    allocator: std.mem.Allocator,
    eng: *engine.TsfgEngine,
    req_obj: std.json.ObjectMap,
    params: std.json.ObjectMap,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    var tweak_list: std.ArrayListUnmanaged(ecs.ComponentFieldTweak) = .empty;
    defer tweak_list.deinit(allocator);

    if (params.get("tweaks")) |tweaks_v| {
        if (tweaks_v != .array) {
            try writeRpcError(out, allocator, req_obj, "tweak_components", "r09-tweak-type-range", "TweaksMustBeArray");
            return;
        }
        for (tweaks_v.array.items) |tv| {
            if (tv != .object) {
                try writeRpcError(out, allocator, req_obj, "tweak_components", "r09-tweak-type-range", "InvalidTweakEntry");
                return;
            }
            const to = tv.object;
            const comp_name: ?[]const u8 = if (to.get("component")) |cv| (if (cv == .string) cv.string else null) else null;
            const comp_id_opt: ?u32 = if (to.get("componentId") orelse to.get("compId")) |cid_v| blk: {
                const u = jsonAsU64(cid_v) catch {
                    try writeRpcError(out, allocator, req_obj, "tweak_components", "r09-tweak-unknown-component", "InvalidComponentId");
                    return;
                };
                break :blk if (u <= std.math.maxInt(u32)) @intCast(u) else null;
            } else null;
            const field_name: ?[]const u8 = if (to.get("field")) |fv| (if (fv == .string) fv.string else null) else null;
            const field_idx_opt: ?usize = if (to.get("fieldIndex")) |fi_v| blk: {
                const u = jsonAsU64(fi_v) catch {
                    try writeRpcError(out, allocator, req_obj, "tweak_components", "r09-tweak-unknown-field", "InvalidFieldIndex");
                    return;
                };
                break :blk @intCast(u);
            } else null;
            const raw_val: ecs.TweakRawValue = if (to.get("value")) |vv| jsonToRawTweakValue(vv) else .invalid_type;

            const is_broadcast = blk: {
                if (to.get("allEntities")) |ae| {
                    if (ae == .bool and ae.bool) break :blk true;
                }
                if (to.get("entity")) |ev| {
                    if (ev == .string and std.mem.eql(u8, ev.string, "*")) break :blk true;
                }
                break :blk false;
            };

            if (is_broadcast) {
                appendBroadcastTweaks(
                    allocator,
                    &eng.dynamic_world,
                    &tweak_list,
                    comp_name,
                    comp_id_opt,
                    field_name,
                    field_idx_opt,
                    raw_val,
                ) catch |err| {
                    try writeRpcError(out, allocator, req_obj, "tweak_components", ecs.tweakErrorCode(err), @errorName(err));
                    return;
                };
            } else {
                const ent_v = to.get("entity") orelse {
                    try writeRpcError(out, allocator, req_obj, "tweak_components", "r01-t-invalid-handle", "MissingEntityHandle");
                    return;
                };
                const handle = parseEntityHandle(ent_v) catch {
                    try writeRpcError(out, allocator, req_obj, "tweak_components", "r01-t-invalid-handle", "InvalidEntityHandle");
                    return;
                };
                try tweak_list.append(allocator, .{
                    .entity = handle,
                    .component_name = comp_name,
                    .comp_id = comp_id_opt,
                    .field_name = field_name,
                    .field_index = field_idx_opt,
                    .value = raw_val,
                });
            }
        }
    }

    if (params.get("components")) |comps_v| {
        if (comps_v != .object) {
            try writeRpcError(out, allocator, req_obj, "tweak_components", "r09-tweak-type-range", "ComponentsMustBeObject");
            return;
        }
        var cit = comps_v.object.iterator();
        while (cit.next()) |centry| {
            const cname = centry.key_ptr.*;
            if (centry.value_ptr.* != .object) {
                try writeRpcError(out, allocator, req_obj, "tweak_components", "r09-tweak-type-range", "ComponentFieldsMustBeObject");
                return;
            }
            var fit = centry.value_ptr.*.object.iterator();
            while (fit.next()) |fentry| {
                appendBroadcastTweaks(
                    allocator,
                    &eng.dynamic_world,
                    &tweak_list,
                    cname,
                    null,
                    fentry.key_ptr.*,
                    null,
                    jsonToRawTweakValue(fentry.value_ptr.*),
                ) catch |err| {
                    try writeRpcError(out, allocator, req_obj, "tweak_components", ecs.tweakErrorCode(err), @errorName(err));
                    return;
                };
            }
        }
    }

    if (params.get("tweaks") == null and params.get("components") == null) {
        try writeRpcError(out, allocator, req_obj, "tweak_components", "r09-tweak-type-range", "MissingTweaksOrComponents");
        return;
    }

    const tx = eng.dynamic_world.applyComponentTweaksWithStats(tweak_list.items) catch |err| {
        try writeRpcError(out, allocator, req_obj, "tweak_components", ecs.tweakErrorCode(err), @errorName(err));
        return;
    };

    try appendRpcPrefix(out, allocator, req_obj, "tweak_components", true);
    try out.print(
        allocator,
        ",\"applied\":{d},\"lockedColumns\":{d}}}\n",
        .{ tx.applied_count, tx.locked_columns },
    );
}

fn applyInitialFields(
    world: *ecs.DynamicEcsWorld,
    e: ecs.EntityHandle,
    comp_id: u32,
    val_node: std.json.Value,
) !void {
    const schema = world.getSchema(comp_id) orelse return error.InvalidSchema;
    switch (val_node) {
        .object => |fields_obj| {
            var it = fields_obj.iterator();
            while (it.next()) |entry| {
                const fname = entry.key_ptr.*;
                const fidx = schema.findField(fname) orelse return error.UnknownField;
                const val = try ecs.coerceTweakValue(schema.fields[fidx].kind, jsonToRawTweakValue(entry.value_ptr.*));
                try world.setFieldValue(e, comp_id, fidx, val);
            }
        },
        .array => |arr| {
            if (arr.items.len > schema.fields.len) return error.FieldOutOfBounds;
            for (arr.items, 0..) |item, fidx| {
                const val = try ecs.coerceTweakValue(schema.fields[fidx].kind, jsonToRawTweakValue(item));
                try world.setFieldValue(e, comp_id, fidx, val);
            }
        },
        else => {},
    }
}

fn handleEcsSpawn(
    allocator: std.mem.Allocator,
    eng: *engine.TsfgEngine,
    req_obj: std.json.ObjectMap,
    params: std.json.ObjectMap,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    var spawned: std.ArrayListUnmanaged(ecs.EntityHandle) = .empty;
    defer spawned.deinit(allocator);

    if (params.get("entities")) |ents_v| {
        if (ents_v != .array) {
            try writeRpcError(out, allocator, req_obj, "ecs_spawn", "InvalidEntities", "ExpectedArray");
            return;
        }
        for (ents_v.array.items) |ev| {
            if (ev != .object) continue;
            const cmap = if (ev.object.get("components")) |c| (if (c == .object) c.object else ev.object) else ev.object;
            var mask: u64 = 0;
            var it = cmap.iterator();
            while (it.next()) |entry| {
                const cid = eng.dynamic_world.findComponentByName(entry.key_ptr.*) orelse {
                    try writeRpcError(out, allocator, req_obj, "ecs_spawn", "r09-tweak-unknown-component", "UnknownComponent");
                    return;
                };
                mask |= ecs.DynamicEcsWorld.maskFor(cid);
            }
            const h = try eng.dynamic_world.spawn(mask);
            try spawned.append(allocator, h);
            var it2 = cmap.iterator();
            while (it2.next()) |entry| {
                const cid = eng.dynamic_world.findComponentByName(entry.key_ptr.*).?;
                if (entry.value_ptr.* == .object or entry.value_ptr.* == .array) {
                    applyInitialFields(&eng.dynamic_world, h, cid, entry.value_ptr.*) catch |err| {
                        try writeRpcError(out, allocator, req_obj, "ecs_spawn", ecs.tweakErrorCode(err), @errorName(err));
                        return;
                    };
                }
            }
        }
    } else {
        const count: usize = if (params.get("count")) |cv| @intCast(try jsonAsU64(cv)) else 1;
        const comps_v = params.get("components") orelse {
            try writeRpcError(out, allocator, req_obj, "ecs_spawn", "MissingComponents", "MissingComponents");
            return;
        };
        if (comps_v != .object) {
            try writeRpcError(out, allocator, req_obj, "ecs_spawn", "InvalidComponents", "ExpectedObject");
            return;
        }
        var mask: u64 = 0;
        var it = comps_v.object.iterator();
        while (it.next()) |entry| {
            const cid = eng.dynamic_world.findComponentByName(entry.key_ptr.*) orelse {
                try writeRpcError(out, allocator, req_obj, "ecs_spawn", "r09-tweak-unknown-component", "UnknownComponent");
                return;
            };
            mask |= ecs.DynamicEcsWorld.maskFor(cid);
        }
        for (0..count) |_| {
            const h = try eng.dynamic_world.spawn(mask);
            try spawned.append(allocator, h);
            var it2 = comps_v.object.iterator();
            while (it2.next()) |entry| {
                const cid = eng.dynamic_world.findComponentByName(entry.key_ptr.*).?;
                if (entry.value_ptr.* == .object or entry.value_ptr.* == .array) {
                    applyInitialFields(&eng.dynamic_world, h, cid, entry.value_ptr.*) catch |err| {
                        try writeRpcError(out, allocator, req_obj, "ecs_spawn", ecs.tweakErrorCode(err), @errorName(err));
                        return;
                    };
                }
            }
        }
    }

    try appendRpcPrefix(out, allocator, req_obj, "ecs_spawn", true);
    try out.print(allocator, ",\"spawned\":{d},\"liveCount\":{d},\"entities\":[", .{ spawned.items.len, eng.dynamic_world.live_count });
    for (spawned.items, 0..) |h, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.print(allocator, "{{\"index\":{d},\"generation\":{d}}}", .{ h.index, h.generation });
    }
    try out.appendSlice(allocator, "]}\n");
}

fn handleEcsLockUnlock(
    allocator: std.mem.Allocator,
    eng: *engine.TsfgEngine,
    state: *ServeEcsState,
    req_obj: std.json.ObjectMap,
    params: std.json.ObjectMap,
    method: []const u8,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    if (std.mem.eql(u8, method, "ecs_unlock_column")) {
        state.releaseAllLocks();
        try appendRpcPrefix(out, allocator, req_obj, method, true);
        try out.appendSlice(allocator, ",\"heldLocks\":0}\n");
        return;
    }

    const cname_v = params.get("component") orelse {
        try writeRpcError(out, allocator, req_obj, method, "r09-tweak-unknown-component", "MissingComponent");
        return;
    };
    if (cname_v != .string) {
        try writeRpcError(out, allocator, req_obj, method, "r09-tweak-unknown-component", "InvalidComponent");
        return;
    }
    const comp_id = eng.dynamic_world.findComponentByName(cname_v.string) orelse {
        try writeRpcError(out, allocator, req_obj, method, "r09-tweak-unknown-component", "UnknownComponent");
        return;
    };
    const is_write = if (params.get("mode")) |mv| (mv == .string and std.mem.eql(u8, mv.string, "write")) else false;
    var chunks: std.ArrayListUnmanaged(*ecs.DynamicChunk) = .empty;
    defer chunks.deinit(allocator);
    try eng.dynamic_world.queryChunks(ecs.DynamicEcsWorld.maskFor(comp_id), &chunks);
    const chunk_idx: usize = if (params.get("chunkIdx")) |cv| @intCast(try jsonAsU64(cv)) else 0;
    if (chunk_idx >= chunks.items.len) {
        try writeRpcError(out, allocator, req_obj, method, "InvalidChunkIdx", "ChunkOutOfBounds");
        return;
    }
    const col = chunks.items[chunk_idx].findColumn(comp_id) orelse {
        try writeRpcError(out, allocator, req_obj, method, "r09-tweak-unknown-component", "ColumnMissing");
        return;
    };
    if (is_write) {
        col.acquireWrite() catch |err| {
            try writeRpcError(out, allocator, req_obj, method, ecs.tweakErrorCode(err), @errorName(err));
            return;
        };
    } else {
        col.acquireRead() catch |err| {
            try writeRpcError(out, allocator, req_obj, method, ecs.tweakErrorCode(err), @errorName(err));
            return;
        };
    }
    try state.held_locks.append(allocator, .{ .col = col, .is_write = is_write });
    try appendRpcPrefix(out, allocator, req_obj, method, true);
    try out.print(allocator, ",\"heldLocks\":{d}}}\n", .{state.held_locks.items.len});
}

fn handleEcsStep(
    allocator: std.mem.Allocator,
    eng: *engine.TsfgEngine,
    state: *ServeEcsState,
    req_obj: std.json.ObjectMap,
    params: std.json.ObjectMap,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    const syss_v = params.get("systems") orelse {
        try writeRpcError(out, allocator, req_obj, "ecs_step", "MissingSystems", "MissingSystems");
        return;
    };
    if (syss_v != .array) {
        try writeRpcError(out, allocator, req_obj, "ecs_step", "InvalidSystems", "ExpectedArray");
        return;
    }
    const steps: usize = if (params.get("steps")) |sv| @intCast(try jsonAsU64(sv)) else 1;
    const deterministic: bool = if (params.get("deterministic")) |dv| (dv == .bool and dv.bool) else false;
    const workers: usize = if (params.get("workers")) |wv| @intCast(@max(1, try jsonAsU64(wv))) else 4;

    var sys_descs: std.ArrayListUnmanaged(ecs.SystemDesc) = .empty;
    defer sys_descs.deinit(allocator);
    var alloc_accesses: std.ArrayListUnmanaged([]ecs.ColumnAccess) = .empty;
    defer {
        for (alloc_accesses.items) |a| allocator.free(a);
        alloc_accesses.deinit(allocator);
    }
    var alloc_ops: std.ArrayListUnmanaged([]ecs.ChunkBatchOp) = .empty;
    defer {
        for (alloc_ops.items) |o| allocator.free(o);
        alloc_ops.deinit(allocator);
    }
    var alloc_f32s: std.ArrayListUnmanaged([]f32) = .empty;
    defer {
        for (alloc_f32s.items) |p| allocator.free(p);
        alloc_f32s.deinit(allocator);
    }
    var alloc_i32s: std.ArrayListUnmanaged([]i32) = .empty;
    defer {
        for (alloc_i32s.items) |p| allocator.free(p);
        alloc_i32s.deinit(allocator);
    }
    var alloc_filters: std.ArrayListUnmanaged([]u32) = .empty;
    defer {
        for (alloc_filters.items) |f| allocator.free(f);
        alloc_filters.deinit(allocator);
    }

    const active_isa_name = ecs.activeIsa().name();
    var resolved_isa_name: []const u8 = active_isa_name;
    for (syss_v.array.items) |sv| {
        if (sv != .object) {
            try writeRpcError(out, allocator, req_obj, "ecs_step", "InvalidSystem", "ExpectedObject");
            return;
        }
        const so = sv.object;
        const sname = if (so.get("name")) |nv| (if (nv == .string) nv.string else "sys") else "sys";
        const acc_v = so.get("accesses") orelse so.get("query") orelse {
            try writeRpcError(out, allocator, req_obj, "ecs_step", "MissingAccesses", "MissingAccesses");
            return;
        };
        if (acc_v != .array) {
            try writeRpcError(out, allocator, req_obj, "ecs_step", "InvalidAccesses", "ExpectedArray");
            return;
        }
        const accs = try allocator.alloc(ecs.ColumnAccess, acc_v.array.items.len);
        try alloc_accesses.append(allocator, accs);
        for (acc_v.array.items, 0..) |av, ai| {
            if (av != .object) {
                try writeRpcError(out, allocator, req_obj, "ecs_step", "InvalidAccess", "ExpectedObject");
                return;
            }
            const cid: u32 = if (av.object.get("componentId") orelse av.object.get("compId")) |idv| blk: {
                const u = try jsonAsU64(idv);
                if (u >= eng.dynamic_world.schemas.items.len) {
                    try writeRpcError(out, allocator, req_obj, "ecs_step", "r09-tweak-unknown-component", "UnknownComponentId");
                    return;
                }
                break :blk @intCast(u);
            } else if (av.object.get("component")) |cv| blk: {
                if (cv != .string) {
                    try writeRpcError(out, allocator, req_obj, "ecs_step", "r09-tweak-unknown-component", "InvalidComponent");
                    return;
                }
                break :blk eng.dynamic_world.findComponentByName(cv.string) orelse {
                    try writeRpcError(out, allocator, req_obj, "ecs_step", "r09-tweak-unknown-component", "UnknownComponent");
                    return;
                };
            } else {
                try writeRpcError(out, allocator, req_obj, "ecs_step", "r09-tweak-unknown-component", "MissingComponent");
                return;
            };
            const mode_s = if (av.object.get("access")) |mv| (if (mv == .string) mv.string else "read") else "read";
            const mode: ecs.AccessMode = if (std.mem.eql(u8, mode_s, "write")) .write else .read;
            accs[ai] = .{ .comp_id = cid, .access = mode };
        }

        var pf32: []f32 = &.{};
        if (so.get("paramsF32")) |pv| {
            if (pv == .array and pv.array.items.len > 0) {
                pf32 = try allocator.alloc(f32, pv.array.items.len);
                try alloc_f32s.append(allocator, pf32);
                for (pv.array.items, 0..) |x, pi| pf32[pi] = @floatCast(try jsonAsF64(x));
            }
        }
        var pi32: []i32 = &.{};
        if (so.get("paramsI32")) |pv| {
            if (pv == .array and pv.array.items.len > 0) {
                pi32 = try allocator.alloc(i32, pv.array.items.len);
                try alloc_i32s.append(allocator, pi32);
                for (pv.array.items, 0..) |x, pi| pi32[pi] = @intCast(try jsonAsI64(x));
            }
        }

        const kernel: ecs.SystemKernel = if (so.get("nativeDll")) |dll_v| blk: {
            if (dll_v != .string) {
                try writeRpcError(out, allocator, req_obj, "ecs_step", "InvalidNativeDll", "ExpectedString");
                return;
            }
            const sym_v = so.get("nativeSymbol") orelse {
                try writeRpcError(out, allocator, req_obj, "ecs_step", "MissingNativeSymbol", "MissingNativeSymbol");
                return;
            };
            if (sym_v != .string) {
                try writeRpcError(out, allocator, req_obj, "ecs_step", "InvalidNativeSymbol", "ExpectedString");
                return;
            }
            const kind_s = if (so.get("nativeKind")) |kv| (if (kv == .string) kv.string else "scale_add_1d") else "scale_add_1d";
            const hmod = state.getOrOpenDll(dll_v.string) catch {
                try writeRpcError(out, allocator, req_obj, "ecs_step", "LibraryLoadFailed", "LibraryLoadFailed");
                return;
            };
            const resolved = ecs.resolveKernelSymbol(allocator, hmod, sym_v.string) orelse {
                try writeRpcError(out, allocator, req_obj, "ecs_step", "SymbolNotFound", "SymbolNotFound");
                return;
            };
            resolved_isa_name = resolved.isa.name();
            const raw = resolved.ptr;
            if (std.mem.eql(u8, kind_s, "integrate_2d")) {
                const px = if (so.get("posX")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 0, .field_idx = 0 };
                const py = if (so.get("posY")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 0, .field_idx = 1 };
                const vx = if (so.get("velX")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 1, .field_idx = 0 };
                const vy = if (so.get("velY")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 1, .field_idx = 1 };
                break :blk .{ .native_aot_integrate_2d = .{
                    .func = @ptrCast(@alignCast(raw)),
                    .pos_x = px,
                    .pos_y = py,
                    .vel_x = vx,
                    .vel_y = vy,
                    .param_idx = 0,
                } };
            } else {
                const dst_r = if (so.get("dst")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 0, .field_idx = 0 };
                const src_r = if (so.get("src")) |v| try parseFieldRef(v) else ecs.FieldRef{ .access_idx = 1, .field_idx = 0 };
                break :blk .{ .native_aot_scale_add_1d = .{
                    .func = @ptrCast(@alignCast(raw)),
                    .dst = dst_r,
                    .src = src_r,
                    .param_idx = 0,
                } };
            }
        } else blk: {
            const ops_v = so.get("ops") orelse {
                try writeRpcError(out, allocator, req_obj, "ecs_step", "MissingOps", "MissingOps");
                return;
            };
            if (ops_v != .array) {
                try writeRpcError(out, allocator, req_obj, "ecs_step", "InvalidOps", "ExpectedArray");
                return;
            }
            const ops = try allocator.alloc(ecs.ChunkBatchOp, ops_v.array.items.len);
            try alloc_ops.append(allocator, ops);
            for (ops_v.array.items, 0..) |ov, oi| {
                if (ov != .object) {
                    try writeRpcError(out, allocator, req_obj, "ecs_step", "InvalidOp", "ExpectedObject");
                    return;
                }
                const oo = ov.object;
                const k_v = oo.get("kind") orelse {
                    try writeRpcError(out, allocator, req_obj, "ecs_step", "InvalidOpKind", "MissingKind");
                    return;
                };
                const k = parseBatchOpKind(k_v.string) catch {
                    try writeRpcError(out, allocator, req_obj, "ecs_step", "InvalidOpKind", "UnknownOpKind");
                    return;
                };
                const dst_r = try parseFieldRef(oo.get("dst") orelse return error.InvalidFieldRef);
                const a_r = try parseFieldRef(oo.get("a") orelse return error.InvalidFieldRef);
                const b_r = if (oo.get("b")) |bv| try parseFieldRef(bv) else ecs.FieldRef{ .access_idx = 0, .field_idx = 0 };
                const pidx: u16 = if (oo.get("param")) |pv| @intCast(try jsonAsU64(pv)) else 0;
                ops[oi] = .{ .kind = k, .dst = dst_r, .a = a_r, .b = b_r, .param_idx = pidx };
            }
            break :blk .{ .bytecode_ops = ops };
        };

        const with_ids = ecs.parseFilterComponentIdsJson(allocator, &eng.dynamic_world, so, "withComponents") catch |err| {
            try writeRpcError(out, allocator, req_obj, "ecs_step", ecs.tweakErrorCode(err), @errorName(err));
            return;
        };
        if (with_ids.len > 0) try alloc_filters.append(allocator, with_ids);
        const without_ids = ecs.parseFilterComponentIdsJson(allocator, &eng.dynamic_world, so, "withoutComponents") catch |err| {
            try writeRpcError(out, allocator, req_obj, "ecs_step", ecs.tweakErrorCode(err), @errorName(err));
            return;
        };
        if (without_ids.len > 0) try alloc_filters.append(allocator, without_ids);
        const changed_ids = ecs.parseFilterComponentIdsJson(allocator, &eng.dynamic_world, so, "changedComponents") catch |err| {
            try writeRpcError(out, allocator, req_obj, "ecs_step", ecs.tweakErrorCode(err), @errorName(err));
            return;
        };
        if (changed_ids.len > 0) try alloc_filters.append(allocator, changed_ids);

        try sys_descs.append(allocator, .{
            .name = sname,
            .accesses = accs,
            .kernel = kernel,
            .params_f32 = pf32,
            .params_i32 = pi32,
            .with_components = with_ids,
            .without_components = without_ids,
            .changed_components = changed_ids,
            .initial_last_seen_tick = state.system_ticks.get(sname),
        });
    }

    var sched = ecs.buildConflictGraphSchedule(allocator, sys_descs.items) catch |err| {
        try writeRpcError(out, allocator, req_obj, "ecs_step", ecs.tweakErrorCode(err), @errorName(err));
        return;
    };
    defer sched.deinit();

    var owned_det_pool: ?*ecs.PersistentThreadPool = null;
    defer if (owned_det_pool) |dp| dp.deinit();
    const pool: *ecs.PersistentThreadPool = if (deterministic) blk: {
        const dp = try ecs.PersistentThreadPool.createWithMode(allocator, workers, true);
        owned_det_pool = dp;
        break :blk dp;
    } else try eng.ensureThreadPool();

    var total_chunks: usize = 0;
    var total_skipped: usize = 0;
    var total_tasks: usize = 0;
    var total_stolen: usize = 0;
    var used_simd = false;
    var trapped = false;
    var first_trap_row: usize = 0;
    var waves_exec: usize = 0;

    for (0..steps) |_| {
        const st = ecs.executeSchedule(&eng.dynamic_world, pool, &sched, null) catch |err| {
            try writeRpcError(out, allocator, req_obj, "ecs_step", ecs.tweakErrorCode(err), @errorName(err));
            return;
        };
        waves_exec += st.waves_executed;
        total_chunks += st.chunks_processed;
        total_skipped += st.chunks_skipped_unchanged;
        total_tasks += st.tasks_completed;
        total_stolen += st.tasks_stolen;
        if (st.used_simd) used_simd = true;
        if (st.trapped) {
            trapped = true;
            first_trap_row = st.first_trap_row;
            break;
        }
    }
    for (sys_descs.items, 0..) |sd, si| {
        try state.system_ticks.set(state.allocator, sd.name, sched.getSystemLastSeenTick(si));
    }

    try appendRpcPrefix(out, allocator, req_obj, "ecs_step", true);
    try out.print(
        allocator,
        ",\"wavesExecuted\":{d},\"chunksProcessed\":{d},\"chunksSkippedUnchanged\":{d},\"changeTick\":{d},\"tasksCompleted\":{d},\"tasksStolen\":{d},\"usedSimd\":{s},\"activeIsa\":\"{s}\",\"resolvedIsa\":\"{s}\",\"trapped\":{s},\"firstTrapRow\":{d}}}\n",
        .{
            waves_exec,
            total_chunks,
            total_skipped,
            eng.dynamic_world.currentTick(),
            total_tasks,
            total_stolen,
            if (used_simd) "true" else "false",
            active_isa_name,
            resolved_isa_name,
            if (trapped) "true" else "false",
            first_trap_row,
        },
    );
}

fn appendFloatJson(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, v: f64) !void {
    if (std.math.isNan(v)) {
        try out.appendSlice(allocator, "\"NaN\"");
    } else if (std.math.isPositiveInf(v)) {
        try out.appendSlice(allocator, "\"Infinity\"");
    } else if (std.math.isNegativeInf(v)) {
        try out.appendSlice(allocator, "\"-Infinity\"");
    } else {
        try out.print(allocator, "{d}", .{v});
    }
}

fn appendFieldValueJson(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, fv: ecs.FieldValue) !void {
    switch (fv) {
        .f32 => |v| try appendFloatJson(out, allocator, @as(f64, v)),
        .f64 => |v| try appendFloatJson(out, allocator, v),
        .i32 => |v| try out.print(allocator, "{d}", .{v}),
        .u32 => |v| try out.print(allocator, "{d}", .{v}),
        .i64 => |v| try out.print(allocator, "{d}", .{v}),
        .u64 => |v| try out.print(allocator, "{d}", .{v}),
        .bool => |v| try out.appendSlice(allocator, if (v) "true" else "false"),
        .i8 => |v| try out.print(allocator, "{d}", .{v}),
        .u8 => |v| try out.print(allocator, "{d}", .{v}),
        .i16 => |v| try out.print(allocator, "{d}", .{v}),
        .u16 => |v| try out.print(allocator, "{d}", .{v}),
        .fixed_blob => |bytes| {
            try out.appendSlice(allocator, "\"0x");
            const hex = "0123456789abcdef";
            for (bytes) |b| {
                try out.append(allocator, hex[b >> 4]);
                try out.append(allocator, hex[b & 0x0f]);
            }
            try out.append(allocator, '"');
        },
    }
}

fn handleEcsInspect(
    allocator: std.mem.Allocator,
    eng: *engine.TsfgEngine,
    req_obj: std.json.ObjectMap,
    params: std.json.ObjectMap,
    out: *std.ArrayListUnmanaged(u8),
) !void {
    const world = &eng.dynamic_world;
    const mismatches = ecs.countSoaPackedMismatches(world);

    var targets: std.ArrayListUnmanaged(ecs.EntityHandle) = .empty;
    defer targets.deinit(allocator);

    if (params.get("entities")) |ev| {
        if (ev == .array) {
            for (ev.array.items) |item| {
                const h = parseEntityHandle(item) catch {
                    try writeRpcError(out, allocator, req_obj, "ecs_inspect", "r01-t-invalid-handle", "InvalidEntityHandle");
                    return;
                };
                try targets.append(allocator, h);
            }
        }
    } else {
        const limit: usize = if (params.get("limit")) |lv| @intCast(try jsonAsU64(lv)) else 64;
        for (world.records.items, 0..) |rec, idx| {
            if (!rec.alive) continue;
            if (targets.items.len >= limit) break;
            try targets.append(allocator, .{ .index = @intCast(idx), .generation = rec.generation });
        }
    }

    try appendRpcPrefix(out, allocator, req_obj, "ecs_inspect", true);
    try out.print(
        allocator,
        ",\"liveCount\":{d},\"soaPackedMismatches\":{d},\"soaPackedBitExact\":{s},\"entities\":[",
        .{ world.live_count, mismatches, if (mismatches == 0) "true" else "false" },
    );

    for (targets.items, 0..) |h, ei| {
        if (ei > 0) try out.append(allocator, ',');
        const rec = world.validateEntity(h) catch {
            try out.print(allocator, "{{\"index\":{d},\"generation\":{d},\"alive\":false}}", .{ h.index, h.generation });
            continue;
        };
        const arch = &world.archetypes.items[rec.arch_idx];
        const chunk = arch.chunks.items[rec.chunk_idx];
        try out.print(allocator, "{{\"index\":{d},\"generation\":{d},\"alive\":true,\"components\":{{", .{ h.index, h.generation });
        var emitted_comp: usize = 0;
        for (world.schemas.items) |sc| {
            if ((arch.mask & ecs.DynamicEcsWorld.maskFor(sc.id)) == 0) continue;
            const col = chunk.findColumnConst(sc.id) orelse continue;
            if (emitted_comp > 0) try out.append(allocator, ',');
            emitted_comp += 1;
            try appendJsonEscaped(out, allocator, sc.name);
            try out.appendSlice(allocator, ":{\"fields\":{");
            for (sc.fields, 0..) |f, fi| {
                if (fi > 0) try out.append(allocator, ',');
                try appendJsonEscaped(out, allocator, f.name);
                try out.append(allocator, ':');
                const fv = try world.getFieldValue(h, sc.id, fi);
                try appendFieldValueJson(out, allocator, fv);
            }
            try out.appendSlice(allocator, "},\"valuesByIndex\":[");
            for (sc.fields, 0..) |_, fi| {
                if (fi > 0) try out.append(allocator, ',');
                const fv = try world.getFieldValue(h, sc.id, fi);
                try appendFieldValueJson(out, allocator, fv);
            }
            try out.appendSlice(allocator, "],\"packedHex\":\"");
            const packed_row = col.data[rec.row * col.stride .. (rec.row + 1) * col.stride];
            for (packed_row) |b| try out.print(allocator, "{x:0>2}", .{b});
            try out.appendSlice(allocator, "\"}");
        }
        try out.appendSlice(allocator, "}}");
    }
    try out.appendSlice(allocator, "]}\n");
}

pub fn tryHandleLine(
    allocator: std.mem.Allocator,
    io: std.Io,
    eng: *engine.TsfgEngine,
    state: *ServeEcsState,
    line_bytes: []const u8,
    out: *std.ArrayListUnmanaged(u8),
) !bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, line_bytes, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const req_obj = parsed.value.object;
    const method_v = req_obj.get("method") orelse req_obj.get("op") orelse return false;
    if (method_v != .string) return false;
    const method = method_v.string;

    const params: std.json.ObjectMap = if (req_obj.get("params")) |pv|
        (if (pv == .object) pv.object else req_obj)
    else
        req_obj;

    if (std.mem.eql(u8, method, "tweak_components")) {
        try handleTweakComponents(allocator, eng, req_obj, params, out);
        return true;
    }
    if (std.mem.eql(u8, method, "ecs_load_tmeta")) {
        const res = if (params.get("tmetaPath")) |tp| blk: {
            if (tp != .string) {
                try writeRpcError(out, allocator, req_obj, method, "InvalidTmetaPath", "ExpectedString");
                return true;
            }
            break :blk loadTmetaFileIntoWorld(allocator, io, eng, tp.string) catch |err| {
                try writeRpcError(out, allocator, req_obj, method, "r04-tmeta-invalid", @errorName(err));
                return true;
            };
        } else if (params.get("tmetaBytesUtf8")) |tb| blk: {
            if (tb != .string) {
                try writeRpcError(out, allocator, req_obj, method, "InvalidTmetaBytes", "ExpectedString");
                return true;
            }
            break :blk loadTmetaBytesIntoWorld(allocator, eng, tb.string) catch |err| {
                try writeRpcError(out, allocator, req_obj, method, "r04-tmeta-invalid", @errorName(err));
                return true;
            };
        } else if (params.get("types")) |tv| blk: {
            if (tv != .array) {
                try writeRpcError(out, allocator, req_obj, method, "InvalidTypes", "ExpectedArray");
                return true;
            }
            break :blk registerComponentsArray(allocator, &eng.dynamic_world, tv.array.items) catch |err| {
                try writeRpcError(out, allocator, req_obj, method, "InvalidSchema", @errorName(err));
                return true;
            };
        } else {
            try writeRpcError(out, allocator, req_obj, method, "MissingTmeta", "MissingTmeta");
            return true;
        };
        try appendRpcPrefix(out, allocator, req_obj, method, true);
        try out.print(
            allocator,
            ",\"registered\":{d},\"stripped\":{d},\"schemaCount\":{d}}}\n",
            .{ res.registered, res.stripped, eng.dynamic_world.schemas.items.len },
        );
        return true;
    }
    if (std.mem.eql(u8, method, "ecs_register_components")) {
        const comps_v = params.get("components") orelse {
            try writeRpcError(out, allocator, req_obj, method, "MissingComponents", "MissingComponents");
            return true;
        };
        if (comps_v != .array) {
            try writeRpcError(out, allocator, req_obj, method, "InvalidComponents", "ExpectedArray");
            return true;
        }
        const res = registerComponentsArray(allocator, &eng.dynamic_world, comps_v.array.items) catch |err| {
            try writeRpcError(out, allocator, req_obj, method, "InvalidSchema", @errorName(err));
            return true;
        };
        try appendRpcPrefix(out, allocator, req_obj, method, true);
        try out.print(
            allocator,
            ",\"registered\":{d},\"stripped\":{d},\"schemaCount\":{d}}}\n",
            .{ res.registered, res.stripped, eng.dynamic_world.schemas.items.len },
        );
        return true;
    }
    if (std.mem.eql(u8, method, "ecs_spawn")) {
        try handleEcsSpawn(allocator, eng, req_obj, params, out);
        return true;
    }
    if (std.mem.eql(u8, method, "ecs_despawn")) {
        const ent_v = params.get("entity") orelse {
            try writeRpcError(out, allocator, req_obj, method, "r01-t-invalid-handle", "MissingEntity");
            return true;
        };
        const handle = parseEntityHandle(ent_v) catch {
            try writeRpcError(out, allocator, req_obj, method, "r01-t-invalid-handle", "InvalidEntity");
            return true;
        };
        eng.dynamic_world.despawn(handle) catch |err| {
            try writeRpcError(out, allocator, req_obj, method, ecs.tweakErrorCode(err), @errorName(err));
            return true;
        };
        try appendRpcPrefix(out, allocator, req_obj, method, true);
        try out.print(allocator, ",\"liveCount\":{d}}}\n", .{eng.dynamic_world.live_count});
        return true;
    }
    if (std.mem.eql(u8, method, "ecs_lock_column") or std.mem.eql(u8, method, "ecs_unlock_column")) {
        try handleEcsLockUnlock(allocator, eng, state, req_obj, params, method, out);
        return true;
    }
    if (std.mem.eql(u8, method, "ecs_step")) {
        try handleEcsStep(allocator, eng, state, req_obj, params, out);
        return true;
    }
    if (std.mem.eql(u8, method, "ecs_inspect")) {
        try handleEcsInspect(allocator, eng, req_obj, params, out);
        return true;
    }
    return false;
}
