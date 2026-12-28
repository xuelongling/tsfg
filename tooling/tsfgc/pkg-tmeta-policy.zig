// SPDX-License-Identifier: MIT
//! Canonical `tsfg.tmeta` v1 ECS/Query metadata projection and project `effectPolicies`
//! enforcement for `tsfgc build` (matching `compiler/protocols.mjs` and `tooling/project/manifest.mjs`).
const std = @import("std");
const rt = @import("tsfg_runtime");
const ju = @import("json-util.zig");
const pkg_mod = @import("pkg-manager.zig");
pub const coroutines = @import("pkg-tmeta-coroutines.zig");

pub const EffectPolicy = struct {
    entry: []u8,
    forbid: [][]u8,

    pub fn deinit(self: *EffectPolicy, allocator: std.mem.Allocator) void {
        allocator.free(self.entry);
        for (self.forbid) |f| allocator.free(f);
        allocator.free(self.forbid);
        self.* = undefined;
    }
};

pub const ParsedPoliciesResult = union(enum) {
    ok: []EffectPolicy,
    err_msg: []u8,

    pub fn deinit(self: *ParsedPoliciesResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |items| {
                for (items) |*p| p.deinit(allocator);
                allocator.free(items);
            },
            .err_msg => |m| allocator.free(m),
        }
        self.* = undefined;
    }
};

fn isValidForbiddenEffect(eff: []const u8) bool {
    return std.mem.eql(u8, eff, "heap_alloc") or
        std.mem.eql(u8, eff, "gc_touch") or
        std.mem.eql(u8, eff, "host_io");
}

fn effectDiagCode(forbid_eff: []const u8) []const u8 {
    if (std.mem.eql(u8, forbid_eff, "heap_alloc")) return "r03-effect-no-alloc";
    if (std.mem.eql(u8, forbid_eff, "gc_touch")) return "r03-effect-no-gc";
    return "r03-effect-no-host-io";
}

fn sliceContainsStr(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn effectsViolateForbidden(effects: []const []const u8, forbid_eff: []const u8) bool {
    if (std.mem.eql(u8, forbid_eff, "heap_alloc")) {
        return sliceContainsStr(effects, "heap_alloc") or sliceContainsStr(effects, "alloc");
    }
    if (std.mem.eql(u8, forbid_eff, "gc_touch")) {
        return sliceContainsStr(effects, "gc_touch") or
            sliceContainsStr(effects, "heap_alloc") or
            sliceContainsStr(effects, "alloc");
    }
    if (std.mem.eql(u8, forbid_eff, "host_io")) {
        return sliceContainsStr(effects, "host_io") or sliceContainsStr(effects, "host_call");
    }
    return false;
}

/// Validate and normalize `tsfg.project.json`'s `effectPolicies` array.
pub fn parseEffectPoliciesAlloc(
    allocator: std.mem.Allocator,
    mf: std.json.ObjectMap,
) !ParsedPoliciesResult {
    const raw = mf.get("effectPolicies") orelse {
        return .{ .ok = try allocator.alloc(EffectPolicy, 0) };
    };
    if (raw == .null) {
        return .{ .ok = try allocator.alloc(EffectPolicy, 0) };
    }
    if (raw != .array) {
        return .{ .err_msg = try allocator.dupe(u8, "r12-invalid-effect-policy: effectPolicies must be an array") };
    }

    var policies: std.ArrayList(EffectPolicy) = .empty;
    errdefer {
        for (policies.items) |*p| p.deinit(allocator);
        policies.deinit(allocator);
    }

    for (raw.array.items, 0..) |item, idx| {
        if (item != .object) {
            for (policies.items) |*p| p.deinit(allocator);
            policies.deinit(allocator);
            return .{ .err_msg = try allocator.print(
                "r12-invalid-effect-policy: effectPolicies[{d}].entry must be a non-empty string",
                .{idx},
            ) };
        }
        const entry_v = item.object.get("entry");
        if (entry_v == null or entry_v.? != .string) {
            for (policies.items) |*p| p.deinit(allocator);
            policies.deinit(allocator);
            return .{ .err_msg = try allocator.print(
                "r12-invalid-effect-policy: effectPolicies[{d}].entry must be a non-empty string",
                .{idx},
            ) };
        }
        const entry_trimmed = std.mem.trim(u8, entry_v.?.string, " \t\r\n");
        if (entry_trimmed.len == 0) {
            for (policies.items) |*p| p.deinit(allocator);
            policies.deinit(allocator);
            return .{ .err_msg = try allocator.print(
                "r12-invalid-effect-policy: effectPolicies[{d}].entry must be a non-empty string",
                .{idx},
            ) };
        }
        const forbid_v = item.object.get("forbid");
        if (forbid_v == null or forbid_v.? != .array or forbid_v.?.array.items.len == 0) {
            for (policies.items) |*p| p.deinit(allocator);
            policies.deinit(allocator);
            return .{ .err_msg = try allocator.print(
                "r12-invalid-effect-policy: effectPolicies[{d}].forbid must be a non-empty array",
                .{idx},
            ) };
        }

        var forbid_list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (forbid_list.items) |f| allocator.free(f);
            forbid_list.deinit(allocator);
        }
        for (forbid_v.?.array.items) |fv| {
            if (fv != .string or !isValidForbiddenEffect(fv.string)) {
                for (forbid_list.items) |f| allocator.free(f);
                forbid_list.deinit(allocator);
                for (policies.items) |*p| p.deinit(allocator);
                policies.deinit(allocator);
                return .{ .err_msg = try allocator.print(
                    "r12-invalid-effect-policy: unsupported forbidden effect in effectPolicies[{d}] (expected heap_alloc|gc_touch|host_io)",
                    .{idx},
                ) };
            }
            var dup = false;
            for (forbid_list.items) |existing| {
                if (std.mem.eql(u8, existing, fv.string)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try forbid_list.append(allocator, try allocator.dupe(u8, fv.string));
        }

        try policies.append(allocator, .{
            .entry = try allocator.dupe(u8, entry_trimmed),
            .forbid = try forbid_list.toOwnedSlice(allocator),
        });
    }

    return .{ .ok = try policies.toOwnedSlice(allocator) };
}

/// Evaluate project `effectPolicies` against Core IR's `.tmeta` function effect sets.
/// Returns `null` when all policies pass, or an allocated diagnostic string when violated.
pub fn checkEffectPoliciesAlloc(
    allocator: std.mem.Allocator,
    policies: []const EffectPolicy,
    core_tmeta_bytes: []const u8,
) !?[]u8 {
    if (policies.len == 0) return null;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, core_tmeta_bytes, .{}) catch {
        return try allocator.dupe(u8, "r12-effect-policy-entry-missing: compiled metadata unavailable for effectPolicies");
    };
    if (parsed.value != .object) {
        return try allocator.dupe(u8, "r12-effect-policy-entry-missing: compiled metadata malformed for effectPolicies");
    }

    const FnInfo = struct {
        id: []const u8,
        name: []const u8,
        effects: []const []const u8,
    };
    var fns: std.ArrayList(FnInfo) = .empty;
    if (parsed.value.object.get("functions")) |fv| {
        if (fv == .array) {
            for (fv.array.items) |item| {
                if (item != .object) continue;
                const id_s = if (item.object.get("id")) |v| (if (v == .string) v.string else "") else "";
                const name_s = if (item.object.get("name")) |v| (if (v == .string) v.string else "") else "";
                var eff_list: std.ArrayList([]const u8) = .empty;
                if (item.object.get("effects")) |ev| {
                    if (ev == .array) {
                        for (ev.array.items) |e| {
                            if (e == .string and e.string.len > 0) try eff_list.append(a, e.string);
                        }
                    }
                }
                try fns.append(a, .{
                    .id = id_s,
                    .name = name_s,
                    .effects = try eff_list.toOwnedSlice(a),
                });
            }
        }
    }

    var msgs: std.ArrayList([]const u8) = .empty;
    for (policies) |pol| {
        var matched: ?FnInfo = null;
        for (fns.items) |f| {
            if (std.mem.eql(u8, f.id, pol.entry)) {
                matched = f;
                break;
            }
        }
        if (matched == null) {
            for (fns.items) |f| {
                if (std.mem.eql(u8, f.name, pol.entry)) {
                    matched = f;
                    break;
                }
            }
        }
        const fn_info = matched orelse {
            try msgs.append(a, try a.print(
                "r12-effect-policy-entry-missing: effectPolicies entry '{s}' not found in compiled program",
                .{pol.entry},
            ));
            continue;
        };
        for (pol.forbid) |forbid_eff| {
            if (effectsViolateForbidden(fn_info.effects, forbid_eff)) {
                const code = effectDiagCode(forbid_eff);
                try msgs.append(a, try a.print(
                    "{s}: entry '{s}' forbids '{s}' (call chain: {s} [{s}])",
                    .{ code, fn_info.name, forbid_eff, fn_info.name, forbid_eff },
                ));
            }
        }
    }

    if (msgs.items.len == 0) return null;
    const joined = try std.mem.join(allocator, "; ", msgs.items);
    return joined;
}

fn sortUniqueStrings(a: std.mem.Allocator, items: *std.ArrayList([]const u8)) ![][]const u8 {
    if (items.items.len == 0) return try a.alloc([]const u8, 0);
    std.mem.sort([]const u8, items.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    var dedup: std.ArrayList([]const u8) = .empty;
    for (items.items) |s| {
        if (dedup.items.len == 0 or !std.mem.eql(u8, dedup.items[dedup.items.len - 1], s)) {
            try dedup.append(a, s);
        }
    }
    return dedup.toOwnedSlice(a);
}

fn appendJsonStringArray(out: *std.ArrayList(u8), a: std.mem.Allocator, list: []const []const u8) !void {
    try out.append(a, '[');
    for (list, 0..) |s, i| {
        if (i > 0) try out.append(a, ',');
        try ju.appendJsonString(out, a, s);
    }
    try out.append(a, ']');
}

fn sharesWriteConflict(a_reads: []const []const u8, a_writes: []const []const u8, b_reads: []const []const u8, b_writes: []const []const u8) bool {
    for (a_writes) |w| {
        if (sliceContainsStr(b_reads, w) or sliceContainsStr(b_writes, w)) return true;
    }
    for (b_writes) |w| {
        if (sliceContainsStr(a_reads, w)) return true;
    }
    return false;
}

pub const TmetaDefaultValue = union(enum) {
    none,
    boolean: bool,
    int: i64,
    float: f64,
    string: []const u8,

    pub fn eql(a: TmetaDefaultValue, b: TmetaDefaultValue) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .none => true,
            .boolean => |v| v == b.boolean,
            .int => |v| v == b.int,
            .float => |v| @as(u64, @bitCast(v)) == @as(u64, @bitCast(b.float)),
            .string => |v| std.mem.eql(u8, v, b.string),
        };
    }
};

pub const TmetaFieldDesc = struct {
    name: []const u8,
    type_name: []const u8,
    offset: u64,
    size: u64,
    alignment: u64,
    field_index: u32,
    optional: bool = false,
    readonly: bool = false,
    default_val: TmetaDefaultValue = .none,
};

pub const TmetaTypeDesc = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8,
    is_component: bool = false,
    is_abi: bool = false,
    component_id: ?[]const u8 = null,
    numeric_type_id: ?i64 = null,
    size: u64 = 0,
    stride: u64 = 0,
    alignment: u64 = 1,
    layout_hash: ?[]const u8 = null,
    schema_hash: ?[]const u8 = null,
    fields: []const TmetaFieldDesc = &.{},
};

pub const ParsedTmetaTypes = struct {
    arena: std.heap.ArenaAllocator,
    types: []const TmetaTypeDesc,

    pub fn deinit(self: *ParsedTmetaTypes) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findByName(self: *const ParsedTmetaTypes, name: []const u8) ?*const TmetaTypeDesc {
        for (self.types) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }
};

pub const FieldChangeKind = enum { unchanged, added, removed, reordered, widened, incompatible_type, invalid_layout };

pub const FieldDiffEntry = struct {
    name: []const u8,
    kind: FieldChangeKind,
    old_type: ?[]const u8 = null,
    new_type: ?[]const u8 = null,
    old_offset: ?u64 = null,
    new_offset: ?u64 = null,
};

pub const ComponentSchemaDiff = struct {
    name: []const u8,
    migratable: bool,
    changed: bool,
    old_schema_hash: ?[]const u8 = null,
    new_schema_hash: ?[]const u8 = null,
    fields: []const FieldDiffEntry,
    reason: ?[]const u8 = null,
};

pub const TmetaSchemaDiffReport = struct {
    arena: std.heap.ArenaAllocator,
    all_migratable: bool,
    has_changes: bool,
    components: []const ComponentSchemaDiff,

    pub fn deinit(self: *TmetaSchemaDiffReport) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findComponent(self: *const TmetaSchemaDiffReport, name: []const u8) ?*const ComponentSchemaDiff {
        for (self.components) |*c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }
};

pub fn normalizeScalarTypeName(raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, "number")) return "f64";
    if (std.mem.eql(u8, raw, "boolean")) return "bool";
    return raw;
}

pub fn defaultTypeSizeAlign(raw_type: []const u8) struct { size: u64, alignment: u64 } {
    var t = std.mem.trim(u8, raw_type, " \t\r\n");
    if (std.mem.startsWith(u8, t, "ro:")) t = t[3..];
    if (rt.ecs.ComponentFieldKind.fromName(t)) |fk| {
        return .{ .size = @intCast(fk.byteSize()), .alignment = @intCast(fk.alignment()) };
    }
    if (std.mem.eql(u8, t, "f16")) return .{ .size = 2, .alignment = 2 };
    if (std.mem.eql(u8, t, "isize") or std.mem.eql(u8, t, "usize")) return .{ .size = 8, .alignment = 8 };
    if (std.mem.eql(u8, t, "Vec2f") or std.mem.startsWith(u8, t, "Handle<")) return .{ .size = 8, .alignment = 4 };
    if (std.mem.eql(u8, t, "Vec3f")) return .{ .size = 12, .alignment = 4 };
    if (std.mem.eql(u8, t, "Vec4f")) return .{ .size = 16, .alignment = 4 };
    if (std.mem.eql(u8, t, "Mat4f")) return .{ .size = 64, .alignment = 4 };
    if (std.mem.startsWith(u8, t, "Span<") or std.mem.startsWith(u8, t, "ReadSpan<") or std.mem.eql(u8, t, "StringView")) return .{ .size = 16, .alignment = 8 };
    if (std.mem.eql(u8, t, "fixed_blob")) return .{ .size = 0, .alignment = 1 };
    return .{ .size = 8, .alignment = 8 };
}

pub fn isSafeNumericWidening(from_raw: []const u8, to_raw: []const u8) bool {
    const f = rt.ecs.ComponentFieldKind.fromName(normalizeScalarTypeName(from_raw)) orelse return false;
    const t = rt.ecs.ComponentFieldKind.fromName(normalizeScalarTypeName(to_raw)) orelse return false;
    if (f == t) return false;
    return switch (f) {
        .i8 => t == .i16 or t == .i32 or t == .i64 or t == .f32 or t == .f64,
        .i16 => t == .i32 or t == .i64 or t == .f32 or t == .f64,
        .i32 => t == .i64 or t == .f64,
        .u8 => t == .u16 or t == .u32 or t == .u64 or t == .i16 or t == .i32 or t == .i64 or t == .f32 or t == .f64,
        .u16 => t == .u32 or t == .u64 or t == .i32 or t == .i64 or t == .f32 or t == .f64,
        .u32 => t == .u64 or t == .i64 or t == .f64,
        .f32 => t == .f64,
        else => false,
    };
}

fn alignUpU64(val: u64, align_v: u64) u64 {
    if (align_v <= 1) return val;
    const rem = val % align_v;
    return if (rem == 0) val else val +| (align_v - rem);
}

fn jsonOptU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    return switch (obj.get(key) orelse return null) {
        .integer => |iv| if (iv >= 0) @intCast(iv) else null,
        .float => |fv| if (std.math.isFinite(fv) and fv >= 0.0 and fv < 18446744073709551616.0 and @trunc(fv) == fv) @intFromFloat(fv) else null,
        .number_string => |ns| std.fmt.parseInt(u64, ns, 10) catch null,
        else => null,
    };
}

fn jsonOptI64(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn jsonOptBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn jsonOptStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

fn parseDefaultValue(v: std.json.Value) TmetaDefaultValue {
    return switch (v) {
        .bool => |b| .{ .boolean = b },
        .integer => |iv| .{ .int = iv },
        .float => |fv| if (std.math.isFinite(fv)) .{ .float = if (fv == 0.0) 0.0 else fv } else .none,
        .string => |s| .{ .string = s },
        .number_string => |ns| blk: {
            if (std.fmt.parseInt(i64, ns, 10)) |iv| break :blk .{ .int = iv } else |_| {}
            if (std.fmt.parseInt(u64, ns, 10)) |_| break :blk .{ .string = ns } else |_| {}
            if (std.fmt.parseFloat(f64, ns)) |fv| {
                if (std.math.isFinite(fv)) break :blk .{ .float = if (fv == 0.0) 0.0 else fv };
            } else |_| {}
            break :blk .none;
        },
        else => .none,
    };
}

fn appendJsonDefaultValue(out: *std.ArrayList(u8), a: std.mem.Allocator, dv: TmetaDefaultValue) !void {
    switch (dv) {
        .none => try out.appendSlice(a, "null"),
        .boolean => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .int => |iv| try out.print(a, "{d}", .{iv}),
        .float => |fv| {
            if (!std.math.isFinite(fv) or fv == 0.0) {
                try out.append(a, '0');
            } else if (@trunc(fv) == fv and @abs(fv) <= 9007199254740991.0) {
                try out.print(a, "{d}", .{@as(i64, @intFromFloat(fv))});
            } else {
                try out.print(a, "{d}", .{fv});
            }
        },
        .string => |s| try ju.appendJsonString(out, a, s),
    }
}

fn appendCanonicalFieldJson(out: *std.ArrayList(u8), a: std.mem.Allocator, f: TmetaFieldDesc, full: bool) !void {
    // Strict RFC 8785 JCS alphabetical key order:
    // align, [defaultVal], [fieldIndex], name, offset, [optional], [readonly], size, type
    try out.print(a, "{{\"align\":{d}", .{f.alignment});
    if (f.default_val != .none) {
        try out.appendSlice(a, ",\"defaultVal\":");
        try appendJsonDefaultValue(out, a, f.default_val);
    }
    if (full) try out.print(a, ",\"fieldIndex\":{d}", .{f.field_index});
    try out.appendSlice(a, ",\"name\":");
    try ju.appendJsonString(out, a, f.name);
    try out.print(a, ",\"offset\":{d}", .{f.offset});
    if (f.optional) try out.appendSlice(a, ",\"optional\":true");
    if (full) try out.print(a, ",\"readonly\":{s}", .{if (f.readonly) "true" else "false"});
    try out.print(a, ",\"size\":{d},\"type\":", .{f.size});
    try ju.appendJsonString(out, a, f.type_name);
    try out.append(a, '}');
}

fn computeTypeSchemaHashAlloc(a: std.mem.Allocator, t: TmetaTypeDesc) ![]const u8 {
    var basis: std.ArrayList(u8) = .empty;
    try basis.print(a, "{{\"align\":{d},\"fields\":[", .{t.alignment});
    for (t.fields, 0..) |f, i| {
        if (i > 0) try basis.append(a, ',');
        try appendCanonicalFieldJson(&basis, a, f, false);
    }
    try basis.print(a, "],\"isComponent\":{s},\"kind\":", .{if (t.is_component) "true" else "false"});
    try ju.appendJsonString(&basis, a, t.kind);
    try basis.appendSlice(a, ",\"name\":");
    try ju.appendJsonString(&basis, a, t.name);
    try basis.print(a, ",\"size\":{d},\"stride\":{d}}}", .{ t.size, t.stride });
    return ju.sha256PrefixedAlloc(a, basis.items);
}

fn isAbiTmetaType(t: TmetaTypeDesc) bool {
    return t.is_abi or std.mem.eql(u8, t.kind, "abi_struct");
}

fn appendCanonicalTypesJson(
    out: *std.ArrayList(u8),
    a: std.mem.Allocator,
    types: []const TmetaTypeDesc,
    stripped: bool,
) !void {
    try out.append(a, '[');
    for (types, 0..) |t, ti| {
        if (ti > 0) try out.append(a, ',');
        const strip_this = stripped and !isAbiTmetaType(t);
        // Strict JCS alphabetical order: align, [componentId], fields, id, isAbi, isComponent, kind, [layoutHash], name, [numericTypeId], [schemaHash], size, stride, [stripped]
        try out.print(a, "{{\"align\":{d}", .{t.alignment});
        if (t.component_id) |cid| {
            try out.appendSlice(a, ",\"componentId\":");
            try ju.appendJsonString(out, a, cid);
        }
        try out.appendSlice(a, ",\"fields\":[");
        for (t.fields, 0..) |f, fi| {
            if (fi > 0) try out.append(a, ',');
            if (strip_this) {
                const stripped_field = TmetaFieldDesc{
                    .name = try a.print("f{d}", .{fi}),
                    .type_name = f.type_name,
                    .offset = f.offset,
                    .size = f.size,
                    .alignment = f.alignment,
                    .field_index = @intCast(fi),
                    .optional = false,
                    .readonly = false,
                    .default_val = .none,
                };
                try appendCanonicalFieldJson(out, a, stripped_field, true);
            } else {
                try appendCanonicalFieldJson(out, a, f, true);
            }
        }
        try out.appendSlice(a, "],\"id\":");
        try ju.appendJsonString(out, a, t.id);
        try out.print(a, ",\"isAbi\":{s},\"isComponent\":{s},\"kind\":", .{
            if (t.is_abi) "true" else "false",
            if (t.is_component) "true" else "false",
        });
        try ju.appendJsonString(out, a, t.kind);
        if (t.layout_hash) |lh| {
            try out.appendSlice(a, ",\"layoutHash\":");
            try ju.appendJsonString(out, a, lh);
        }
        try out.appendSlice(a, ",\"name\":");
        try ju.appendJsonString(out, a, t.name);
        if (t.numeric_type_id) |ntid| try out.print(a, ",\"numericTypeId\":{d}", .{ntid});
        if (t.schema_hash) |sh| {
            try out.appendSlice(a, ",\"schemaHash\":");
            try ju.appendJsonString(out, a, sh);
        }
        if (strip_this) {
            try out.print(a, ",\"size\":{d},\"stride\":{d},\"stripped\":true}}", .{ t.size, t.stride });
        } else {
            try out.print(a, ",\"size\":{d},\"stride\":{d}}}", .{ t.size, t.stride });
        }
    }
    try out.append(a, ']');
}

fn parseTypeObjectAlloc(a: std.mem.Allocator, obj: std.json.ObjectMap, force_component: bool) !?TmetaTypeDesc {
    const name = jsonOptStr(obj, "name") orelse return null;
    const id_str = jsonOptStr(obj, "id") orelse name;
    const is_comp = force_component or (jsonOptBool(obj, "isComponent") orelse false) or
        if (jsonOptStr(obj, "kind")) |k| std.mem.eql(u8, k, "component") else false;
    const kind_str = jsonOptStr(obj, "kind") orelse (if (is_comp) "component" else "struct");
    const is_abi = (jsonOptBool(obj, "isAbi") orelse false) or (jsonOptBool(obj, "abi") orelse false);

    var fields_list: std.ArrayList(TmetaFieldDesc) = .empty;
    var cursor: u64 = 0;
    var max_align: u64 = 1;
    if (obj.get("fields")) |fv| if (fv == .array) {
        for (fv.array.items, 0..) |item, idx| {
            if (item != .object) continue;
            const fo = item.object;
            const fname = jsonOptStr(fo, "name") orelse continue;
            const ftype = jsonOptStr(fo, "type") orelse jsonOptStr(fo, "kind") orelse continue;
            const def_m = defaultTypeSizeAlign(ftype);
            const falign = jsonOptU64(fo, "align") orelse jsonOptU64(fo, "alignment") orelse jsonOptU64(fo, "alignBytes") orelse def_m.alignment;
            const fsize = jsonOptU64(fo, "size") orelse jsonOptU64(fo, "byteSize") orelse def_m.size;
            const foff = jsonOptU64(fo, "offset") orelse alignUpU64(cursor, falign);
            const fdef = if (fo.get("defaultVal")) |dv| parseDefaultValue(dv) else .none;
            const fidx_u32: u32 = if (jsonOptU64(fo, "fieldIndex")) |fi|
                (if (fi <= std.math.maxInt(u32)) @intCast(fi) else return error.InvalidTmetaJson)
            else
                std.math.cast(u32, idx) orelse return error.InvalidTmetaJson;
            if (falign > max_align) max_align = falign;
            cursor = @max(cursor, foff +| fsize);
            try fields_list.append(a, .{
                .name = try a.dupe(u8, fname),
                .type_name = try a.dupe(u8, ftype),
                .offset = foff,
                .size = fsize,
                .alignment = falign,
                .field_index = fidx_u32,
                .optional = jsonOptBool(fo, "optional") orelse false,
                .readonly = jsonOptBool(fo, "readonly") orelse false,
                .default_val = switch (fdef) {
                    .string => |s| .{ .string = try a.dupe(u8, s) },
                    else => fdef,
                },
            });
        }
    };

    const eff_align = jsonOptU64(obj, "align") orelse jsonOptU64(obj, "alignment") orelse max_align;
    const eff_size = jsonOptU64(obj, "size") orelse jsonOptU64(obj, "byteSize") orelse alignUpU64(cursor, eff_align);
    var desc = TmetaTypeDesc{
        .id = try a.dupe(u8, id_str),
        .name = try a.dupe(u8, name),
        .kind = try a.dupe(u8, kind_str),
        .is_component = is_comp,
        .is_abi = is_abi,
        .component_id = if (jsonOptStr(obj, "componentId")) |cid| try a.dupe(u8, cid) else if (is_comp) try a.dupe(u8, id_str) else null,
        .numeric_type_id = jsonOptI64(obj, "numericTypeId"),
        .size = eff_size,
        .stride = jsonOptU64(obj, "stride") orelse eff_size,
        .alignment = eff_align,
        .layout_hash = if (jsonOptStr(obj, "layoutHash")) |lh| try a.dupe(u8, lh) else null,
        .schema_hash = if (jsonOptStr(obj, "schemaHash")) |sh| try a.dupe(u8, sh) else null,
        .fields = try fields_list.toOwnedSlice(a),
    };
    if (desc.schema_hash == null) desc.schema_hash = try computeTypeSchemaHashAlloc(a, desc);
    return desc;
}

fn extractTypesFromRootObjectAlloc(a: std.mem.Allocator, root: std.json.ObjectMap) ![]TmetaTypeDesc {
    var list: std.ArrayList(TmetaTypeDesc) = .empty;
    if (root.get("types")) |tv| if (tv == .array) {
        for (tv.array.items) |item| {
            if (item == .object) if (try parseTypeObjectAlloc(a, item.object, false)) |td| try list.append(a, td);
        }
    };
    if (root.get("components")) |cv| if (cv == .array) {
        for (cv.array.items) |item| {
            if (item != .object) continue;
            const co = item.object;
            const cname = jsonOptStr(co, "name") orelse continue;
            const has_rich = co.get("fields") != null;
            var found_idx: ?usize = null;
            for (list.items, 0..) |ex, idx| if (std.mem.eql(u8, ex.name, cname)) {
                found_idx = idx;
                break;
            };
            if (found_idx) |idx| {
                list.items[idx].is_component = true;
                if (list.items[idx].component_id == null) {
                    list.items[idx].component_id = if (jsonOptStr(co, "componentId")) |cid| try a.dupe(u8, cid) else list.items[idx].id;
                }
                if (list.items[idx].fields.len == 0 and has_rich) {
                    if (try parseTypeObjectAlloc(a, co, true)) |rich| list.items[idx] = rich;
                }
            } else if (has_rich) {
                if (try parseTypeObjectAlloc(a, co, true)) |rich| try list.append(a, rich);
            }
        }
    };

    std.mem.sort(TmetaTypeDesc, list.items, {}, struct {
        fn lt(_: void, x: TmetaTypeDesc, y: TmetaTypeDesc) bool {
            const ord = std.mem.order(u8, x.name, y.name);
            return if (ord != .eq) ord == .lt else std.mem.order(u8, x.id, y.id) == .lt;
        }
    }.lt);
    return list.toOwnedSlice(a);
}

fn parseRootPayloadOrCoreObject(a: std.mem.Allocator, tmeta_bytes: []const u8) !std.json.ObjectMap {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, tmeta_bytes, .{});
    if (parsed.value != .object) return error.InvalidTmetaJson;
    const top = parsed.value.object;
    if (top.get("family")) |fv| if (fv == .string and std.mem.eql(u8, fv.string, "tsfg.tmeta")) {
        const pay_v = top.get("payload") orelse return error.InvalidTmetaJson;
        if (pay_v != .string) return error.InvalidTmetaJson;
        const inner = try std.json.parseFromSlice(std.json.Value, a, pay_v.string, .{});
        if (inner.value != .object) return error.InvalidTmetaJson;
        return inner.value.object;
    };
    return top;
}

/// Parse complete type/component field metadata from a canonical `tsfg.tmeta` envelope
/// or Core IR's `tsfg.unified-tmeta` JSON sidecar.
pub fn parseTmetaTypesAlloc(allocator: std.mem.Allocator, tmeta_bytes: []const u8) !ParsedTmetaTypes {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const root = try parseRootPayloadOrCoreObject(a, tmeta_bytes);
    return .{ .arena = arena, .types = try extractTypesFromRootObjectAlloc(a, root) };
}

fn validateTypeDesc(a: std.mem.Allocator, t: TmetaTypeDesc) !?[]const u8 {
    if (t.name.len == 0) return try a.dupe(u8, "r04-tmeta-invalid-type: empty type name");
    if (t.alignment == 0 or (t.alignment & (t.alignment - 1)) != 0) {
        return try a.print("r04-tmeta-invalid-align: type '{s}' alignment {d} invalid", .{ t.name, t.alignment });
    }
    var prev_end: u64 = 0;
    for (t.fields, 0..) |f, i| {
        if (f.name.len == 0) return try a.print("r04-tmeta-invalid-field: '{s}' field[{d}] empty name", .{ t.name, i });
        if (f.alignment == 0 or (f.alignment & (f.alignment - 1)) != 0) {
            return try a.print("r04-tmeta-invalid-align: '{s}.{s}' alignment {d} invalid", .{ t.name, f.name, f.alignment });
        }
        if ((f.offset % f.alignment) != 0) {
            return try a.print("r04-tmeta-misaligned-field: '{s}.{s}' offset {d} not aligned to {d}", .{ t.name, f.name, f.offset, f.alignment });
        }
        if (f.offset < prev_end) {
            return try a.print("r04-tmeta-overlapping-field: '{s}.{s}' offset {d} overlaps {d}", .{ t.name, f.name, f.offset, prev_end });
        }
        if (t.stride > 0 and f.offset +| f.size > t.stride) {
            return try a.print("r04-tmeta-field-oob: '{s}.{s}' exceeds stride {d}", .{ t.name, f.name, t.stride });
        }
        for (t.fields[0..i]) |prev| if (std.mem.eql(u8, prev.name, f.name)) {
            return try a.print("r04-tmeta-duplicate-field: '{s}' duplicate field '{s}'", .{ t.name, f.name });
        };
        prev_end = f.offset +| f.size;
    }
    return null;
}

/// Validate all type/component field layouts inside a `.tmeta` artifact.
pub fn validateTmetaTypesAlloc(allocator: std.mem.Allocator, tmeta_bytes: []const u8) !?[]u8 {
    var parsed = parseTmetaTypesAlloc(allocator, tmeta_bytes) catch {
        return try allocator.dupe(u8, "r04-tmeta-malformed: failed to parse .tmeta type descriptors");
    };
    defer parsed.deinit();
    const a = parsed.arena.allocator();
    for (parsed.types) |t| if (try validateTypeDesc(a, t)) |msg| return try allocator.dupe(u8, msg);
    return null;
}

fn findComponentDesc(types: []const TmetaTypeDesc, name: []const u8) ?*const TmetaTypeDesc {
    for (types) |*t| if (t.is_component and std.mem.eql(u8, t.name, name)) return t;
    return null;
}

/// Diff `@component` field schemas between old and new `.tmeta` payloads and classify hot-migratability.
pub fn diffTmetaComponentSchemasAlloc(
    allocator: std.mem.Allocator,
    old_tmeta_bytes: []const u8,
    new_tmeta_bytes: []const u8,
) !TmetaSchemaDiffReport {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const old_types = try extractTypesFromRootObjectAlloc(a, try parseRootPayloadOrCoreObject(a, old_tmeta_bytes));
    const new_types = try extractTypesFromRootObjectAlloc(a, try parseRootPayloadOrCoreObject(a, new_tmeta_bytes));

    var names_raw: std.ArrayList([]const u8) = .empty;
    for (old_types) |t| if (t.is_component) try names_raw.append(a, t.name);
    for (new_types) |t| if (t.is_component) try names_raw.append(a, t.name);
    const comp_names = try sortUniqueStrings(a, &names_raw);

    var diffs: std.ArrayList(ComponentSchemaDiff) = .empty;
    var all_migratable = true;
    var has_changes = false;

    for (comp_names) |cname| {
        const old_opt = findComponentDesc(old_types, cname);
        const new_opt = findComponentDesc(new_types, cname);

        if (old_opt != null and new_opt == null) {
            all_migratable = false;
            has_changes = true;
            try diffs.append(a, .{
                .name = cname, .migratable = false, .changed = true,
                .old_schema_hash = old_opt.?.schema_hash, .fields = &.{}, .reason = "component removed from new .tmeta",
            });
            continue;
        }
        const nt = new_opt.?;
        if (try validateTypeDesc(a, nt.*)) |verr| {
            all_migratable = false;
            has_changes = true;
            try diffs.append(a, .{
                .name = cname, .migratable = false, .changed = true,
                .old_schema_hash = if (old_opt) |ot| ot.schema_hash else null,
                .new_schema_hash = nt.schema_hash, .fields = &.{}, .reason = verr,
            });
            continue;
        }
        if (old_opt == null) {
            const fentries = try a.alloc(FieldDiffEntry, nt.fields.len);
            for (nt.fields, 0..) |f, i| fentries[i] = .{ .name = f.name, .kind = .added, .new_type = f.type_name, .new_offset = f.offset };
            has_changes = true;
            try diffs.append(a, .{ .name = cname, .migratable = true, .changed = true, .new_schema_hash = nt.schema_hash, .fields = fentries });
            continue;
        }

        const ot = old_opt.?;
        var entries: std.ArrayList(FieldDiffEntry) = .empty;
        var migratable = true;
        var changed = (ot.stride != nt.stride or ot.alignment != nt.alignment);
        var reason: ?[]const u8 = null;

        for (nt.fields, 0..) |nf, nidx| {
            var match_idx: ?usize = null;
            for (ot.fields, 0..) |of, oidx| if (std.mem.eql(u8, of.name, nf.name)) {
                match_idx = oidx;
                break;
            };
            if (match_idx) |oidx| {
                const of = ot.fields[oidx];
                const same_t = std.mem.eql(u8, normalizeScalarTypeName(of.type_name), normalizeScalarTypeName(nf.type_name));
                if (same_t) {
                    const same_pos = (oidx == nidx and of.offset == nf.offset and of.size == nf.size and of.alignment == nf.alignment);
                    if (!same_pos or !of.default_val.eql(nf.default_val)) changed = true;
                    try entries.append(a, .{ .name = nf.name, .kind = if (same_pos) .unchanged else .reordered, .old_type = of.type_name, .new_type = nf.type_name, .old_offset = of.offset, .new_offset = nf.offset });
                } else if (isSafeNumericWidening(of.type_name, nf.type_name)) {
                    changed = true;
                    try entries.append(a, .{ .name = nf.name, .kind = .widened, .old_type = of.type_name, .new_type = nf.type_name, .old_offset = of.offset, .new_offset = nf.offset });
                } else {
                    changed = true;
                    migratable = false;
                    if (reason == null) reason = try a.print("incompatible field type on '{s}.{s}': '{s}' -> '{s}'", .{ cname, nf.name, of.type_name, nf.type_name });
                    try entries.append(a, .{ .name = nf.name, .kind = .incompatible_type, .old_type = of.type_name, .new_type = nf.type_name, .old_offset = of.offset, .new_offset = nf.offset });
                }
            } else {
                changed = true;
                try entries.append(a, .{ .name = nf.name, .kind = .added, .new_type = nf.type_name, .new_offset = nf.offset });
            }
        }
        for (ot.fields) |of| {
            var exists = false;
            for (nt.fields) |nf| if (std.mem.eql(u8, of.name, nf.name)) {
                exists = true;
                break;
            };
            if (!exists) {
                changed = true;
                try entries.append(a, .{ .name = of.name, .kind = .removed, .old_type = of.type_name, .old_offset = of.offset });
            }
        }

        if (!migratable) all_migratable = false;
        if (changed) has_changes = true;
        try diffs.append(a, .{
            .name = cname, .migratable = migratable, .changed = changed,
            .old_schema_hash = ot.schema_hash, .new_schema_hash = nt.schema_hash,
            .fields = try entries.toOwnedSlice(a), .reason = reason,
        });
    }

    return .{ .arena = arena, .all_migratable = all_migratable, .has_changes = has_changes, .components = try diffs.toOwnedSlice(a) };
}

/// Build a canonical `tsfg.tmeta` v1 envelope populated with sorted `@component` names, complete
/// `"types"` field layout descriptors, and `@system` Read/Write/Conflict `queries`.
pub fn buildCanonicalTmetaEnvelopeFromCoreAlloc(
    allocator: std.mem.Allocator,
    project_name: []const u8,
    abi_hash: []const u8,
    core_tmeta_bytes: []const u8,
    target: []const u8,
) ![]u8 {
    return buildCanonicalTmetaEnvelopeFromCoreWithReflectionAlloc(
        allocator,
        project_name,
        abi_hash,
        core_tmeta_bytes,
        target,
        "full",
    );
}

/// Build a canonical `tsfg.tmeta` v1 envelope honoring `reflection_mode` (`"full"` | `"stripped"`).
/// In `"stripped"` mode, non-ABI type/component field names are anonymized (`f0`, `f1`, ...)
/// matching `compiler/protocols.mjs:normalizeTmetaType`.
pub fn buildCanonicalTmetaEnvelopeFromCoreWithReflectionAlloc(
    allocator: std.mem.Allocator,
    project_name: []const u8,
    abi_hash: []const u8,
    core_tmeta_bytes: []const u8,
    target: []const u8,
    reflection_mode: []const u8,
) ![]u8 {
    const is_stripped = std.mem.eql(u8, reflection_mode, "stripped");
    const abi_spec = try pkg_mod.resolveTargetAbiSpec(target);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const QueryEntry = struct {
        name: []const u8,
        reads: []const []const u8,
        writes: []const []const u8,
        conflicts_with: []const []const u8 = &.{},
    };

    var comp_raw: std.ArrayList([]const u8) = .empty;
    var queries_list: std.ArrayList(QueryEntry) = .empty;
    var extracted_types: []TmetaTypeDesc = &.{};
    var extracted_coros: []coroutines.CoroReflectionDesc = &.{};

    if (core_tmeta_bytes.len > 0) {
        if (std.json.parseFromSlice(std.json.Value, a, core_tmeta_bytes, .{})) |parsed| {
            if (parsed.value == .object) {
                const root = parsed.value.object;
                extracted_types = try extractTypesFromRootObjectAlloc(a, root);
                extracted_coros = coroutines.extractCoroutinesAlloc(a, root) catch &.{};
                for (extracted_types) |t| if (t.is_component and t.name.len > 0) try comp_raw.append(a, t.name);
                if (root.get("components")) |cv| if (cv == .array) {
                    for (cv.array.items) |ci| {
                        if (ci == .object) {
                            if (jsonOptStr(ci.object, "name")) |ns| try comp_raw.append(a, ns);
                        } else if (ci == .string and ci.string.len > 0) try comp_raw.append(a, ci.string);
                    }
                };
                if (root.get("ecsSystems")) |sv| if (sv == .array) {
                    for (sv.array.items) |si| {
                        if (si != .object) continue;
                        const sname = jsonOptStr(si.object, "name") orelse continue;
                        var reads_raw: std.ArrayList([]const u8) = .empty;
                        var writes_raw: std.ArrayList([]const u8) = .empty;
                        if (si.object.get("accesses")) |av| if (av == .array) {
                            for (av.array.items) |acc| {
                                if (acc != .object) continue;
                                const cn = jsonOptStr(acc.object, "component") orelse continue;
                                const mode = jsonOptStr(acc.object, "access") orelse continue;
                                if (std.mem.eql(u8, mode, "read")) try reads_raw.append(a, cn) else if (std.mem.eql(u8, mode, "write")) try writes_raw.append(a, cn);
                            }
                        };
                        try queries_list.append(a, .{
                            .name = sname,
                            .reads = try sortUniqueStrings(a, &reads_raw),
                            .writes = try sortUniqueStrings(a, &writes_raw),
                        });
                    }
                };
            }
        } else |_| {}
    }

    const components = try sortUniqueStrings(a, &comp_raw);
    std.mem.sort(QueryEntry, queries_list.items, {}, struct {
        fn lt(_: void, x: QueryEntry, y: QueryEntry) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);

    for (queries_list.items, 0..) |*qi, i| {
        var conf_raw: std.ArrayList([]const u8) = .empty;
        for (queries_list.items, 0..) |qj, j| {
            if (i != j and !std.mem.eql(u8, qi.name, qj.name) and sharesWriteConflict(qi.reads, qi.writes, qj.reads, qj.writes)) {
                try conf_raw.append(a, qj.name);
            }
        }
        qi.conflicts_with = try sortUniqueStrings(a, &conf_raw);
    }

    var comp_json: std.ArrayList(u8) = .empty;
    try appendJsonStringArray(&comp_json, a, components);

    var queries_json: std.ArrayList(u8) = .empty;
    try queries_json.append(a, '[');
    for (queries_list.items, 0..) |q, qi| {
        if (qi > 0) try queries_json.append(a, ',');
        var q_core: std.ArrayList(u8) = .empty;
        try q_core.appendSlice(a, "{\"conflictsWith\":");
        try appendJsonStringArray(&q_core, a, q.conflicts_with);
        try q_core.appendSlice(a, ",\"name\":");
        try ju.appendJsonString(&q_core, a, q.name);
        try q_core.appendSlice(a, ",\"reads\":");
        try appendJsonStringArray(&q_core, a, q.reads);
        try q_core.appendSlice(a, ",\"writes\":");
        try appendJsonStringArray(&q_core, a, q.writes);
        try q_core.append(a, '}');
        const q_digest = try ju.sha256PrefixedAlloc(a, q_core.items);

        try queries_json.appendSlice(a, "{\"conflictsWith\":");
        try appendJsonStringArray(&queries_json, a, q.conflicts_with);
        try queries_json.appendSlice(a, ",\"name\":");
        try ju.appendJsonString(&queries_json, a, q.name);
        try queries_json.appendSlice(a, ",\"queryTmetaDigest\":");
        try ju.appendJsonString(&queries_json, a, q_digest);
        try queries_json.appendSlice(a, ",\"reads\":");
        try appendJsonStringArray(&queries_json, a, q.reads);
        try queries_json.appendSlice(a, ",\"writes\":");
        try appendJsonStringArray(&queries_json, a, q.writes);
        try queries_json.append(a, '}');
    }
    try queries_json.append(a, ']');

    var types_json: std.ArrayList(u8) = .empty;
    try appendCanonicalTypesJson(&types_json, a, extracted_types, is_stripped);

    var coros_field: []const u8 = "";
    if (extracted_coros.len > 0) {
        var coros_buf: std.ArrayList(u8) = .empty;
        try coros_buf.appendSlice(a, ",\"coroutines\":");
        try coroutines.appendCanonicalCoroutinesJson(&coros_buf, a, extracted_coros);
        coros_field = coros_buf.items;
    }
    const fn_hashes_field = if (core_tmeta_bytes.len > 0) buildCanonicalFunctionHashesFieldAlloc(a, core_tmeta_bytes) catch "" else "";
    const acc_field = if (core_tmeta_bytes.len > 0) buildCanonicalAccumulateQueriesFieldAlloc(a, core_tmeta_bytes) catch "" else "";
    const dod_field = if (core_tmeta_bytes.len > 0) buildCanonicalDodLayoutsFieldAlloc(a, core_tmeta_bytes) catch "" else "";
    const gpu_field = if (core_tmeta_bytes.len > 0) buildCanonicalGpuKernelsFieldAlloc(a, core_tmeta_bytes) catch "" else "";

    const core_json = try a.print(
        "{{\"abiHash\":\"{s}\"{s},\"components\":{s}{s}{s}{s},\"functions\":[]{s},\"queries\":{s},\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":{d},\"target\":\"{s}\",\"triple\":\"{s}\"}},\"types\":{s}}}",
        .{ abi_hash, acc_field, comp_json.items, coros_field, dod_field, fn_hashes_field, gpu_field, queries_json.items, abi_spec.llvm_data_layout, abi_spec.pointer_bits, abi_spec.target, abi_spec.triple, types_json.items },
    );
    const refl = rt.r04_identity.reflectionDigestFromCanonical(core_json);
    const input_id = rt.r04_identity.sha256Parts(&.{ "input:", project_name });

    var pay: std.ArrayList(u8) = .empty;
    try pay.print(
        a,
        "{{\"abiHash\":\"{s}\"{s},\"components\":{s},\"contractSetId\":\"{s}\"{s}{s}{s},\"functions\":[]{s},\"inputIdentity\":\"{s}\",\"queries\":{s},\"reflectionDigest\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":{d},\"target\":\"{s}\",\"triple\":\"{s}\"}},\"types\":{s}}}",
        .{ abi_hash, acc_field, comp_json.items, rt.r04_identity.CURRENT_CONTRACT_SET_ID, coros_field, dod_field, fn_hashes_field, gpu_field, input_id, queries_json.items, refl, abi_spec.llvm_data_layout, abi_spec.pointer_bits, abi_spec.target, abi_spec.triple, types_json.items },
    );

    const p_hash = rt.r04_identity.payloadHash("tsfg.tmeta", "1", pay.items);
    var env: std.ArrayList(u8) = .empty;
    errdefer env.deinit(allocator);
    try env.appendSlice(allocator, "{\"family\":\"tsfg.tmeta\",\"payload\":");
    try ju.appendJsonString(&env, allocator, pay.items);
    try env.print(allocator, ",\"payloadHash\":\"{s}\",\"schemaHash\":\"{s}\",\"version\":1}}\n", .{ p_hash, rt.r04_identity.SCHEMA_TMETA });
    return env.toOwnedSlice(allocator);
}

test "S6 pkg-tmeta-policy preserves complete component/struct types, validates layout, and diffs schemas" {
    const alloc = std.testing.allocator;
    const abi_hash = "sha256:0000000000000000000000000000000000000000000000000000000000000001";
    const core_v1 =
        \\{"components":[{"id":"type:/src/a.ts:Transform","componentId":"type:/src/a.ts:Transform","name":"Transform","kind":"component","isComponent":true,"align":4,"size":16,"stride":16,"fields":[{"name":"x","type":"f32","offset":0,"size":4,"align":4,"fieldIndex":0,"readonly":false,"defaultVal":1.5},{"name":"y","type":"f32","offset":4,"size":4,"align":4,"fieldIndex":1,"readonly":false,"defaultVal":-2.25},{"name":"dropMe","type":"i32","offset":8,"size":4,"align":4,"fieldIndex":2,"readonly":false,"defaultVal":7},{"name":"flags","type":"u8","offset":12,"size":1,"align":1,"fieldIndex":3,"readonly":false,"defaultVal":3}]}],"types":[{"id":"type:/src/a.ts:Bounds","name":"Bounds","kind":"value","isComponent":false,"align":8,"size":16,"stride":16,"fields":[{"name":"min","type":"f64","offset":0,"size":8,"align":8,"fieldIndex":0},{"name":"max","type":"f64","offset":8,"size":8,"align":8,"fieldIndex":1}]}],"ecsSystems":[]}
    ;
    const core_v2 =
        \\{"components":[{"id":"type:/src/a.ts:Transform","componentId":"type:/src/a.ts:Transform","name":"Transform","kind":"component","isComponent":true,"align":8,"size":32,"stride":32,"fields":[{"name":"y","type":"f32","offset":0,"size":4,"align":4,"fieldIndex":0,"readonly":false,"defaultVal":-2.25},{"name":"x","type":"f64","offset":8,"size":8,"align":8,"fieldIndex":1,"readonly":false,"defaultVal":1.5},{"name":"flags","type":"u8","offset":16,"size":1,"align":1,"fieldIndex":2,"readonly":false,"defaultVal":3},{"name":"z","type":"f32","offset":20,"size":4,"align":4,"fieldIndex":3,"readonly":false,"defaultVal":-12.5}]}],"ecsSystems":[]}
    ;
    const core_bad =
        \\{"components":[{"id":"type:/src/a.ts:Transform","componentId":"type:/src/a.ts:Transform","name":"Transform","kind":"component","isComponent":true,"align":4,"size":8,"stride":8,"fields":[{"name":"x","type":"i32","offset":0,"size":4,"align":4,"fieldIndex":0},{"name":"y","type":"f32","offset":4,"size":4,"align":4,"fieldIndex":1}]}],"ecsSystems":[]}
    ;

    const env_v1 = try buildCanonicalTmetaEnvelopeFromCoreAlloc(alloc, "s6_demo", abi_hash, core_v1, rt.r04_identity.TARGET_NAME);
    defer alloc.free(env_v1);
    const env_v2 = try buildCanonicalTmetaEnvelopeFromCoreAlloc(alloc, "s6_demo", abi_hash, core_v2, rt.r04_identity.TARGET_NAME);
    defer alloc.free(env_v2);
    const env_bad = try buildCanonicalTmetaEnvelopeFromCoreAlloc(alloc, "s6_demo", abi_hash, core_bad, rt.r04_identity.TARGET_NAME);
    defer alloc.free(env_bad);

    // Non-Windows targets emit their actual target descriptor (including 32-bit pointerBits for wasm32-web)
    const env_mac = try buildCanonicalTmetaEnvelopeFromCoreAlloc(alloc, "s6_demo", abi_hash, core_v1, "macos-arm64");
    defer alloc.free(env_mac);
    try rt.r04_protocols.validateTmetaEnvelope(alloc, env_mac, abi_hash);
    try std.testing.expect(std.mem.indexOf(u8, env_mac, "aarch64-apple-macosx13.0.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_mac, "windows-x86_64-msvc") == null);

    const env_wasm = try buildCanonicalTmetaEnvelopeFromCoreAlloc(alloc, "s6_demo", abi_hash, core_v1, "wasm32-web");
    defer alloc.free(env_wasm);
    try rt.r04_protocols.validateTmetaEnvelope(alloc, env_wasm, abi_hash);
    try std.testing.expect(std.mem.indexOf(u8, env_wasm, "wasm32-unknown-unknown") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_wasm, "\\\"pointerBits\\\":32") != null);

    try rt.r04_protocols.validateTmetaEnvelope(alloc, env_v1, abi_hash);
    try rt.r04_protocols.validateTmetaEnvelope(alloc, env_v2, abi_hash);
    try std.testing.expect(!std.mem.eql(u8, env_v1, env_v2));
    try std.testing.expectEqual(@as(?[]u8, null), try validateTmetaTypesAlloc(alloc, env_v1));
    try std.testing.expectEqual(@as(?[]u8, null), try validateTmetaTypesAlloc(alloc, env_v2));

    var parsed_v1 = try parseTmetaTypesAlloc(alloc, env_v1);
    defer parsed_v1.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed_v1.types.len);
    const tf_v1 = parsed_v1.findByName("Transform") orelse return error.TestUnexpectedResult;
    try std.testing.expect(tf_v1.is_component);
    try std.testing.expectEqual(@as(usize, 4), tf_v1.fields.len);
    try std.testing.expectEqual(@as(u64, 16), tf_v1.stride);
    try std.testing.expectEqual(@as(f64, 1.5), tf_v1.fields[0].default_val.float);
    try std.testing.expectEqual(@as(i64, 7), tf_v1.fields[2].default_val.int);

    var diff_ok = try diffTmetaComponentSchemasAlloc(alloc, env_v1, env_v2);
    defer diff_ok.deinit();
    try std.testing.expect(diff_ok.all_migratable);
    try std.testing.expect(diff_ok.has_changes);
    const c_ok = diff_ok.findComponent("Transform") orelse return error.TestUnexpectedResult;
    try std.testing.expect(c_ok.migratable);
    try std.testing.expectEqual(@as(usize, 5), c_ok.fields.len);

    var diff_bad = try diffTmetaComponentSchemasAlloc(alloc, env_v1, env_bad);
    defer diff_bad.deinit();
    try std.testing.expect(!diff_bad.all_migratable);
    const c_bad = diff_bad.findComponent("Transform") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!c_bad.migratable);
    try std.testing.expect(c_bad.reason != null);

    const bad_align =
        \\{"types":[{"name":"Bad","kind":"component","isComponent":true,"align":4,"size":8,"stride":8,"fields":[{"name":"x","type":"f32","offset":2,"size":4,"align":4}]}]}
    ;
    const verr = try validateTmetaTypesAlloc(alloc, bad_align);
    try std.testing.expect(verr != null);
    defer alloc.free(verr.?);
    try std.testing.expect(std.mem.indexOf(u8, verr.?, "r04-tmeta-misaligned-field") != null);

    // Stripped reflection anonymizes non-ABI component/struct field names while preserving ABI structs
    const core_secret =
        \\{"components":[{"id":"type:/src/main.ts:SecretComp","componentId":"type:/src/main.ts:SecretComp","name":"SecretComp","kind":"component","isComponent":true,"align":4,"size":4,"stride":4,"fields":[{"name":"internalSecretField","type":"f32","offset":0,"size":4,"align":4,"fieldIndex":0,"defaultVal":1.0}]}],"types":[{"id":"type:/src/main.ts:WirePacket","name":"WirePacket","kind":"abi_struct","isAbi":true,"align":4,"size":4,"stride":4,"fields":[{"name":"publicHeader","type":"u32","offset":0,"size":4,"align":4,"fieldIndex":0}]}],"ecsSystems":[]}
    ;
    const env_stripped = try buildCanonicalTmetaEnvelopeFromCoreWithReflectionAlloc(
        alloc,
        "s3_strip_demo",
        abi_hash,
        core_secret,
        rt.r04_identity.TARGET_NAME,
        "stripped",
    );
    defer alloc.free(env_stripped);
    try rt.r04_protocols.validateTmetaEnvelope(alloc, env_stripped, abi_hash);
    try std.testing.expect(std.mem.indexOf(u8, env_stripped, "internalSecretField") == null);
    try std.testing.expect(std.mem.indexOf(u8, env_stripped, "\\\"f0\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_stripped, "\\\"stripped\\\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_stripped, "publicHeader") != null);
}

const TmetaFnHash = rt.r04_protocols.TmetaFunctionHash;
fn jsonOptU32(o: std.json.ObjectMap, key: []const u8) !?u32 {
    const v = o.get(key) orelse return null;
    return if (v == .integer and v.integer >= 0 and v.integer <= std.math.maxInt(u32)) @intCast(v.integer) else error.InvalidFunctionHash;
}

fn buildCanonicalFunctionHashesFieldAlloc(a: std.mem.Allocator, core_tmeta_bytes: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, core_tmeta_bytes, .{});
    const arr = if (parsed.value == .object) (parsed.value.object.get("functionHashes") orelse return "") else return "";
    if (arr != .array or arr.array.items.len == 0) return "";
    var list: std.ArrayList(TmetaFnHash) = .empty;
    for (arr.array.items) |item| {
        if (item != .object) return error.InvalidFunctionHash;
        const o = item.object;
        const fn_idx = (try jsonOptU32(o, "fnIndex")) orelse return error.InvalidFunctionHash;
        const name = jsonOptStr(o, "name") orelse return error.InvalidFunctionHash;
        const sem = jsonOptStr(o, "semanticHash") orelse return error.InvalidFunctionHash;
        if (name.len == 0 or !rt.r04_protocols.isValidSemanticHash16(sem)) return error.InvalidFunctionHash;
        var e: TmetaFnHash = .{ .fnIndex = fn_idx, .name = name, .semanticHash = sem,
            .scalarArgCount = try jsonOptU32(o, "scalarArgCount"), .vregArgCount = try jsonOptU32(o, "vregArgCount") };
        if (o.get("unboxedSymbol")) |v| e.unboxedSymbol = if (v == .string and v.string.len > 0) v.string else return error.InvalidFunctionHash;
        if (o.get("vregRetSlots")) |v| {
            if (v != .integer or v.integer < 0 or v.integer > std.math.maxInt(u8) or
                !rt.r04_protocols.isValidVregRetSlots(@intCast(v.integer))) return error.InvalidFunctionHash;
            e.vregRetSlots = @intCast(v.integer);
        }
        for (list.items) |prev| if (prev.fnIndex == e.fnIndex) return error.InvalidFunctionHash;
        try list.append(a, e);
    }
    std.mem.sort(TmetaFnHash, list.items, {}, struct { fn lt(_: void, x: TmetaFnHash, y: TmetaFnHash) bool { return x.fnIndex < y.fnIndex; } }.lt);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, ",\"functionHashes\":[");
    for (list.items, 0..) |e, i| {
        if (i > 0) try out.append(a, ',');
        try out.print(a, "{{\"fnIndex\":{d},\"name\":", .{e.fnIndex});
        try ju.appendJsonString(&out, a, e.name);
        if (e.scalarArgCount) |sc| try out.print(a, ",\"scalarArgCount\":{d}", .{sc});
        try out.print(a, ",\"semanticHash\":\"{s}\"", .{e.semanticHash});
        if (e.unboxedSymbol) |sym| { try out.appendSlice(a, ",\"unboxedSymbol\":"); try ju.appendJsonString(&out, a, sym); }
        if (e.vregArgCount) |vc| try out.print(a, ",\"vregArgCount\":{d}", .{vc});
        if (e.vregRetSlots) |vr| try out.print(a, ",\"vregRetSlots\":{d}", .{vr});
        try out.append(a, '}');
    }
    try out.append(a, ']');
    return out.items;
}

test "tmeta 1.5.0 emits canonical functionHashes sorted by fnIndex" {
    const a = std.testing.allocator;
    const ah = "sha256:0000000000000000000000000000000000000000000000000000000000000002";
    const core = "{\"functionHashes\":[{\"fnIndex\":2,\"name\":\"b\",\"semanticHash\":\"fedcba9876543210\",\"unboxedSymbol\":\"__tsfg_ub_b\",\"scalarArgCount\":1,\"vregArgCount\":2,\"vregRetSlots\":1},{\"fnIndex\":0,\"name\":\"a\",\"semanticHash\":\"0123456789abcdef\"}],\"ecsSystems\":[]}";
    const env = try buildCanonicalTmetaEnvelopeFromCoreAlloc(a, "fh_demo", ah, core, rt.r04_identity.TARGET_NAME);
    defer a.free(env);
    try rt.r04_protocols.validateTmetaEnvelope(a, env, ah);
    try std.testing.expect(std.mem.indexOf(u8, env, "\\\"functionHashes\\\":[{\\\"fnIndex\\\":0,") != null and std.mem.indexOf(u8, env, "\\\"unboxedSymbol\\\":\\\"__tsfg_ub_b\\\"") != null);
}

fn buildCanonicalAccumulateQueriesFieldAlloc(a: std.mem.Allocator, core_tmeta_bytes: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, core_tmeta_bytes, .{});
    const arr = if (parsed.value == .object) (parsed.value.object.get("accumulateQueries") orelse return "") else return "";
    if (arr != .array or arr.array.items.len == 0) return "";
    var list: std.ArrayList(rt.r04_protocols.TmetaAccumulateQuery) = .empty;
    for (arr.array.items) |item| {
        if (item != .object) return error.InvalidAccumulateQuery;
        const o = item.object;
        const e: rt.r04_protocols.TmetaAccumulateQuery = .{
            .compName = jsonOptStr(o, "compName") orelse return error.InvalidAccumulateQuery,
            .fieldName = jsonOptStr(o, "fieldName") orelse return error.InvalidAccumulateQuery,
            .opKind = jsonOptStr(o, "opKind") orelse return error.InvalidAccumulateQuery,
            .systemName = jsonOptStr(o, "systemName") orelse return error.InvalidAccumulateQuery,
        };
        if (!rt.r04_protocols.isValidAccumulateOpKind(e.opKind)) return error.InvalidAccumulateQuery;
        for (list.items) |prev| {
            if (std.mem.eql(u8, prev.systemName, e.systemName) and std.mem.eql(u8, prev.compName, e.compName) and
                std.mem.eql(u8, prev.fieldName, e.fieldName) and std.mem.eql(u8, prev.opKind, e.opKind))
            {
                return error.InvalidAccumulateQuery;
            }
        }
        try list.append(a, e);
    }
    std.mem.sort(rt.r04_protocols.TmetaAccumulateQuery, list.items, {}, struct {
        fn lt(_: void, x: rt.r04_protocols.TmetaAccumulateQuery, y: rt.r04_protocols.TmetaAccumulateQuery) bool {
            const c1 = std.mem.order(u8, x.systemName, y.systemName);
            if (c1 != .eq) return c1 == .lt;
            const c2 = std.mem.order(u8, x.compName, y.compName);
            if (c2 != .eq) return c2 == .lt;
            const c3 = std.mem.order(u8, x.fieldName, y.fieldName);
            if (c3 != .eq) return c3 == .lt;
            return std.mem.order(u8, x.opKind, y.opKind) == .lt;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, ",\"accumulateQueries\":[");
    for (list.items, 0..) |e, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"compName\":");
        try ju.appendJsonString(&out, a, e.compName);
        try out.appendSlice(a, ",\"fieldName\":");
        try ju.appendJsonString(&out, a, e.fieldName);
        try out.appendSlice(a, ",\"opKind\":");
        try ju.appendJsonString(&out, a, e.opKind);
        try out.appendSlice(a, ",\"systemName\":");
        try ju.appendJsonString(&out, a, e.systemName);
        try out.append(a, '}');
    }
    try out.append(a, ']');
    return out.items;
}

fn buildCanonicalDodLayoutsFieldAlloc(a: std.mem.Allocator, core_tmeta_bytes: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, core_tmeta_bytes, .{});
    const arr = if (parsed.value == .object) (parsed.value.object.get("dodLayouts") orelse return "") else return "";
    if (arr != .array or arr.array.items.len == 0) return "";
    var list: std.ArrayList(rt.r04_protocols.TmetaDodLayout) = .empty;
    for (arr.array.items) |item| {
        if (item != .object) return error.InvalidDodLayout;
        const o = item.object;
        const tname = jsonOptStr(o, "typeName") orelse return error.InvalidDodLayout;
        const kind = jsonOptStr(o, "kind") orelse return error.InvalidDodLayout;
        const byte_size = jsonOptU64(o, "byteSize") orelse return error.InvalidDodLayout;
        const alignment = jsonOptU64(o, "alignment") orelse return error.InvalidDodLayout;
        const padding_bytes = jsonOptU64(o, "paddingBytes") orelse return error.InvalidDodLayout;
        const soa_cols = (try jsonOptU32(o, "soaCols")) orelse return error.InvalidDodLayout;
        if (!rt.r04_protocols.isValidDodLayoutKind(kind) or alignment == 0 or (alignment & (alignment - 1)) != 0 or padding_bytes > byte_size) {
            return error.InvalidDodLayout;
        }
        for (list.items) |prev| if (std.mem.eql(u8, prev.typeName, tname)) return error.InvalidDodLayout;
        try list.append(a, .{ .alignment = alignment, .byteSize = byte_size, .kind = kind, .paddingBytes = padding_bytes, .soaCols = soa_cols, .typeName = tname });
    }
    std.mem.sort(rt.r04_protocols.TmetaDodLayout, list.items, {}, struct {
        fn lt(_: void, x: rt.r04_protocols.TmetaDodLayout, y: rt.r04_protocols.TmetaDodLayout) bool {
            return std.mem.order(u8, x.typeName, y.typeName) == .lt;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, ",\"dodLayouts\":[");
    for (list.items, 0..) |e, i| {
        if (i > 0) try out.append(a, ',');
        try out.print(a, "{{\"alignment\":{d},\"byteSize\":{d},\"kind\":", .{ e.alignment, e.byteSize });
        try ju.appendJsonString(&out, a, e.kind);
        try out.print(a, ",\"paddingBytes\":{d},\"soaCols\":{d},\"typeName\":", .{ e.paddingBytes, e.soaCols });
        try ju.appendJsonString(&out, a, e.typeName);
        try out.append(a, '}');
    }
    try out.append(a, ']');
    return out.items;
}

fn buildCanonicalGpuKernelsFieldAlloc(a: std.mem.Allocator, core_tmeta_bytes: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, core_tmeta_bytes, .{});
    const arr = if (parsed.value == .object) (parsed.value.object.get("gpuKernels") orelse return "") else return "";
    if (arr != .array or arr.array.items.len == 0) return "";
    const KernelEntry = struct {
        name: []const u8,
        wg: [3]u32,
        push_bytes: u32,
        uses_subgroups: bool,
        indirect_dispatch: bool,
        webgpu_mega_buffer: bool,
        bindings: []const rt.r04_protocols.TmetaGpuBinding,
    };
    var list: std.ArrayList(KernelEntry) = .empty;
    for (arr.array.items) |item| {
        if (item != .object) return error.InvalidGpuKernel;
        const o = item.object;
        const kname = jsonOptStr(o, "name") orelse return error.InvalidGpuKernel;
        var wg: [3]u32 = .{ 1, 1, 1 };
        if (o.get("workgroupSize")) |wv| {
            if (wv == .array and wv.array.items.len == 3) {
                for (wv.array.items, 0..) |dv, di| {
                    if (dv != .integer or dv.integer < 1 or dv.integer > std.math.maxInt(u32)) return error.InvalidGpuKernel;
                    wg[di] = @intCast(dv.integer);
                }
            } else if (wv == .integer and wv.integer >= 1 and wv.integer <= std.math.maxInt(u32)) {
                wg = .{ @intCast(wv.integer), 1, 1 };
            } else return error.InvalidGpuKernel;
        }
        const push_bytes = (try jsonOptU32(o, "pushConstantBytes")) orelse 0;
        if (push_bytes > rt.r04_protocols.MAX_GPU_PUSH_CONSTANT_BYTES) return error.InvalidGpuKernel;
        var binds: std.ArrayList(rt.r04_protocols.TmetaGpuBinding) = .empty;
        if (o.get("bindings")) |bv| {
            if (bv != .array) return error.InvalidGpuKernel;
            for (bv.array.items) |bi| {
                if (bi != .object) return error.InvalidGpuKernel;
                const bo = bi.object;
                const bslot = (try jsonOptU32(bo, "binding")) orelse return error.InvalidGpuKernel;
                const bname = jsonOptStr(bo, "name") orelse return error.InvalidGpuKernel;
                var kind = jsonOptStr(bo, "kind");
                var access = jsonOptStr(bo, "access");
                if (kind == null or access == null) {
                    if (jsonOptStr(bo, "addressSpace")) |as_str| {
                        if (std.mem.eql(u8, as_str, "storage_readonly")) {
                            kind = kind orelse "storage_buffer";
                            access = access orelse "readonly";
                        } else if (std.mem.eql(u8, as_str, "storage_readwrite")) {
                            kind = kind orelse "storage_buffer";
                            access = access orelse "readwrite";
                        } else if (std.mem.eql(u8, as_str, "uniform")) {
                            kind = kind orelse "uniform_buffer";
                            access = access orelse "readonly";
                        }
                    }
                }
                const k_str = kind orelse return error.InvalidGpuKernel;
                const a_str = access orelse return error.InvalidGpuKernel;
                if (!rt.r04_protocols.isValidGpuBindingKind(k_str) or !rt.r04_protocols.isValidGpuBindingAccess(a_str)) {
                    return error.InvalidGpuKernel;
                }
                for (binds.items) |prev| if (prev.binding == bslot) return error.InvalidGpuKernel;
                try binds.append(a, .{
                    .access = a_str,
                    .binding = bslot,
                    .isBindless = jsonOptBool(bo, "isBindless") orelse false,
                    .kind = k_str,
                    .name = bname,
                    .nonUniformIndex = jsonOptBool(bo, "nonUniformIndex") orelse false,
                });
            }
        }
        std.mem.sort(rt.r04_protocols.TmetaGpuBinding, binds.items, {}, struct {
            fn lt(_: void, x: rt.r04_protocols.TmetaGpuBinding, y: rt.r04_protocols.TmetaGpuBinding) bool {
                return x.binding < y.binding;
            }
        }.lt);
        for (list.items) |prev| if (std.mem.eql(u8, prev.name, kname)) return error.InvalidGpuKernel;
        try list.append(a, .{
            .name = kname,
            .wg = wg,
            .push_bytes = push_bytes,
            .uses_subgroups = jsonOptBool(o, "usesSubgroups") orelse false,
            .indirect_dispatch = jsonOptBool(o, "indirectDispatch") orelse false,
            .webgpu_mega_buffer = jsonOptBool(o, "webgpuMegaBuffer") orelse false,
            .bindings = try binds.toOwnedSlice(a),
        });
    }
    std.mem.sort(KernelEntry, list.items, {}, struct {
        fn lt(_: void, x: KernelEntry, y: KernelEntry) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, ",\"gpuKernels\":[");
    for (list.items, 0..) |k, ki| {
        if (ki > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"bindings\":[");
        for (k.bindings, 0..) |b, bi| {
            if (bi > 0) try out.append(a, ',');
            try out.appendSlice(a, "{\"access\":");
            try ju.appendJsonString(&out, a, b.access);
            try out.print(a, ",\"binding\":{d},\"isBindless\":{s},\"kind\":", .{ b.binding, if (b.isBindless) "true" else "false" });
            try ju.appendJsonString(&out, a, b.kind);
            try out.appendSlice(a, ",\"name\":");
            try ju.appendJsonString(&out, a, b.name);
            try out.print(a, ",\"nonUniformIndex\":{s}}}", .{if (b.nonUniformIndex) "true" else "false"});
        }
        try out.print(a, "],\"indirectDispatch\":{s},\"name\":", .{if (k.indirect_dispatch) "true" else "false"});
        try ju.appendJsonString(&out, a, k.name);
        try out.print(a, ",\"pushConstantBytes\":{d},\"usesSubgroups\":{s},\"webgpuMegaBuffer\":{s},\"workgroupSize\":[{d},{d},{d}]}}", .{
            k.push_bytes,
            if (k.uses_subgroups) "true" else "false",
            if (k.webgpu_mega_buffer) "true" else "false",
            k.wg[0],
            k.wg[1],
            k.wg[2],
        });
    }
    try out.append(a, ']');
    return out.items;
}

test "tmeta 1.6.0 emits canonical gpuKernels, accumulateQueries, dodLayouts and normalizes legacy gpuKernels" {
    const a = std.testing.allocator;
    const ah = "sha256:0000000000000000000000000000000000000000000000000000000000000003";
    const core =
        \\{"accumulateQueries":[{"systemName":"zSys","compName":"Health","fieldName":"hp","opKind":"add"}],"dodLayouts":[{"typeName":"Health","kind":"component","byteSize":16,"alignment":8,"paddingBytes":4,"soaCols":2}],"gpuKernels":[{"name":"zLegacy","workgroupSize":64,"bindings":[{"binding":1,"name":"out","addressSpace":"storage_readwrite"},{"binding":0,"name":"in","addressSpace":"storage_readonly"}]},{"name":"aModern","workgroupSize":[32,2,1],"pushConstantBytes":16,"usesSubgroups":true,"indirectDispatch":true,"webgpuMegaBuffer":false,"bindings":[{"binding":0,"name":"bufs","kind":"bindless_buffer_array","access":"readwrite","isBindless":true,"nonUniformIndex":true}]}],"ecsSystems":[]}
    ;
    const env = try buildCanonicalTmetaEnvelopeFromCoreAlloc(a, "p4_demo", ah, core, rt.r04_identity.TARGET_NAME);
    defer a.free(env);
    try rt.r04_protocols.validateTmetaEnvelope(a, env, ah);
    try std.testing.expect(std.mem.indexOf(u8, env, "\\\"gpuKernels\\\":[{\\\"bindings\\\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, env, "\\\"workgroupSize\\\":[64,1,1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, env, "\\\"accumulateQueries\\\":[{\\\"compName\\\":\\\"Health\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, env, "\\\"dodLayouts\\\":[{\\\"alignment\\\":8") != null);
}
