// SPDX-License-Identifier: MIT
//! Published Call Contract & Static Schema Diff Engine for Native 3-Phase Hot-Reload (`tsfgc watch`).
//! Enforces signatureHash, captureLayoutHash, staticSchemaHash, and S2 effect subset invariants.
const std = @import("std");
const ju = @import("../json-util.zig");

pub const FnContract = struct {
    id: []u8,
    name: []u8,
    kind: []u8,
    fn_idx: u32,
    exported: bool,
    sig_hash: []u8,
    effect_hash: []u8,
    capture_layout_hash: []u8,
    effects: [][]u8 = &.{},
    markers: [][]u8 = &.{},

    pub fn deinit(self: *FnContract, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.kind);
        allocator.free(self.sig_hash);
        allocator.free(self.effect_hash);
        allocator.free(self.capture_layout_hash);
        for (self.effects) |e| allocator.free(e);
        if (self.effects.len > 0) allocator.free(self.effects);
        for (self.markers) |m| allocator.free(m);
        if (self.markers.len > 0) allocator.free(self.markers);
    }
};

pub const GlobalSlot = struct {
    name: []u8,
    slot: u32,
    type_name: []u8,

    pub fn deinit(self: *GlobalSlot, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.type_name);
    }
};

pub const ModuleSnapshot = struct {
    allocator: std.mem.Allocator,
    abi_hash: []u8,
    static_schema_hash: []u8,
    functions: []FnContract,
    globals: []GlobalSlot,
    init_fn_indices: []u32,

    pub fn deinit(self: *ModuleSnapshot) void {
        self.allocator.free(self.abi_hash);
        self.allocator.free(self.static_schema_hash);
        for (self.functions) |*f| f.deinit(self.allocator);
        self.allocator.free(self.functions);
        for (self.globals) |*g| g.deinit(self.allocator);
        self.allocator.free(self.globals);
        self.allocator.free(self.init_fn_indices);
        self.* = undefined;
    }

    pub fn findById(self: *const ModuleSnapshot, id: []const u8) ?*const FnContract {
        for (self.functions) |*f| {
            if (std.mem.eql(u8, f.id, id)) return f;
        }
        return null;
    }

    pub fn findByName(self: *const ModuleSnapshot, name: []const u8) ?*const FnContract {
        for (self.functions) |*f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }
};

pub const Rejection = struct {
    fn_name: []u8,
    hir_id: []u8,
    code: []u8,
    message: []u8,

    pub fn deinit(self: *Rejection, allocator: std.mem.Allocator) void {
        allocator.free(self.fn_name);
        allocator.free(self.hir_id);
        allocator.free(self.code);
        allocator.free(self.message);
    }
};

pub const PreserveSlot = struct {
    from_slot: u32,
    to_slot: u32,
};

pub const ChangedTarget = struct {
    hir_id: []u8,
    name: []u8,
    base_fn_idx: u32,
    patch_fn_idx: u32,
    sig_hash: []u8,
    effect_hash: []u8,
    capture_layout_hash: []u8,

    pub fn deinit(self: *ChangedTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.hir_id);
        allocator.free(self.name);
        allocator.free(self.sig_hash);
        allocator.free(self.effect_hash);
        allocator.free(self.capture_layout_hash);
    }
};

pub const ContractDiffResult = struct {
    allocator: std.mem.Allocator,
    static_schema_compatible: bool = true,
    changed: []ChangedTarget = &.{},
    rejections: []Rejection = &.{},
    preserve_slots: []PreserveSlot = &.{},

    pub fn deinit(self: *ContractDiffResult) void {
        for (self.changed) |*c| c.deinit(self.allocator);
        if (self.changed.len > 0) self.allocator.free(self.changed);
        for (self.rejections) |*r| r.deinit(self.allocator);
        if (self.rejections.len > 0) self.allocator.free(self.rejections);
        if (self.preserve_slots.len > 0) self.allocator.free(self.preserve_slots);
        self.* = undefined;
    }
};

fn strField(obj: std.json.ObjectMap, key: []const u8, fallback: []const u8) []const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return fallback;
}

fn strArrayAlloc(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![][]u8 {
    const v = obj.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    for (v.array.items) |it| {
        if (it == .string) try out.append(allocator, try allocator.dupe(u8, it.string));
    }
    return out.toOwnedSlice(allocator);
}

/// Extract a canonical `ModuleSnapshot` from unified `.tmeta` JSON bytes (emitted by `CoreIrBridge`).
pub fn parseModuleSnapshotFromTmeta(allocator: std.mem.Allocator, tmeta_json: []const u8) !ModuleSnapshot {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, tmeta_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidTmeta;
    const obj = parsed.value.object;

    const abi_hash = try allocator.dupe(u8, strField(obj, "abiHash", ""));
    errdefer allocator.free(abi_hash);
    const schema_hash = try allocator.dupe(u8, strField(obj, "staticSchemaHash", ""));
    errdefer allocator.free(schema_hash);

    var fns: std.ArrayListUnmanaged(FnContract) = .empty;
    errdefer {
        for (fns.items) |*f| f.deinit(allocator);
        fns.deinit(allocator);
    }
    if (obj.get("functions")) |fv| {
        if (fv == .array) {
            for (fv.array.items, 0..) |item, i| {
                if (item != .object) continue;
                const fo = item.object;
                const idx: u32 = if (fo.get("index")) |iv| (if (iv == .integer and iv.integer >= 0) @intCast(iv.integer) else @intCast(i)) else @intCast(i);
                const name = strField(fo, "name", "");
                const id = strField(fo, "id", name);
                const kind = strField(fo, "kind", "function");
                const exported = if (fo.get("exported")) |ev| (ev == .bool and ev.bool) else false;
                try fns.append(allocator, .{
                    .id = try allocator.dupe(u8, id),
                    .name = try allocator.dupe(u8, if (name.len > 0) name else id),
                    .kind = try allocator.dupe(u8, kind),
                    .fn_idx = idx,
                    .exported = exported,
                    .sig_hash = try allocator.dupe(u8, strField(fo, "signatureHash", "")),
                    .effect_hash = try allocator.dupe(u8, strField(fo, "effectHash", "")),
                    .capture_layout_hash = try allocator.dupe(u8, strField(fo, "captureLayoutHash", "")),
                    .effects = try strArrayAlloc(allocator, fo, "effects"),
                    .markers = try strArrayAlloc(allocator, fo, "markers"),
                });
            }
        }
    }

    var globs: std.ArrayListUnmanaged(GlobalSlot) = .empty;
    errdefer {
        for (globs.items) |*g| g.deinit(allocator);
        globs.deinit(allocator);
    }
    if (obj.get("globals")) |gv| {
        if (gv == .array) {
            for (gv.array.items, 0..) |item, i| {
                if (item != .object) continue;
                const go = item.object;
                const slot: u32 = if (go.get("slot")) |sv| (if (sv == .integer and sv.integer >= 0) @intCast(sv.integer) else @intCast(i)) else @intCast(i);
                try globs.append(allocator, .{
                    .name = try allocator.dupe(u8, strField(go, "name", "")),
                    .slot = slot,
                    .type_name = try allocator.dupe(u8, strField(go, "type", "unknown")),
                });
            }
        }
    }

    var inits: std.ArrayListUnmanaged(u32) = .empty;
    errdefer inits.deinit(allocator);
    if (obj.get("initFnIndices")) |iv| {
        if (iv == .array) {
            for (iv.array.items) |it| {
                if (it == .integer and it.integer >= 0) try inits.append(allocator, @intCast(it.integer));
            }
        }
    }

    return .{
        .allocator = allocator,
        .abi_hash = abi_hash,
        .static_schema_hash = schema_hash,
        .functions = try fns.toOwnedSlice(allocator),
        .globals = try globs.toOwnedSlice(allocator),
        .init_fn_indices = try inits.toOwnedSlice(allocator),
    };
}

fn effectSetContains(list: []const []u8, needle: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, needle)) return true;
    return false;
}

fn s2EffectDiagCode(eff: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, eff, "heap_alloc")) return "r03-effect-no-alloc";
    if (std.mem.eql(u8, eff, "gc_touch")) return "r03-effect-no-gc";
    if (std.mem.eql(u8, eff, "host_io")) return "r03-effect-no-host-io";
    return null;
}

/// Diff published baseline contracts against a candidate compiled module snapshot.
pub fn diffModuleContracts(
    allocator: std.mem.Allocator,
    old_snap: *const ModuleSnapshot,
    new_snap: *const ModuleSnapshot,
) !ContractDiffResult {
    const schema_ok = std.mem.eql(u8, old_snap.static_schema_hash, new_snap.static_schema_hash);
    var changed: std.ArrayListUnmanaged(ChangedTarget) = .empty;
    var rejections: std.ArrayListUnmanaged(Rejection) = .empty;
    var preserve: std.ArrayListUnmanaged(PreserveSlot) = .empty;
    errdefer {
        for (changed.items) |*c| c.deinit(allocator);
        changed.deinit(allocator);
        for (rejections.items) |*r| r.deinit(allocator);
        rejections.deinit(allocator);
        preserve.deinit(allocator);
    }

    for (new_snap.globals) |ng| {
        for (old_snap.globals) |og| {
            if (std.mem.eql(u8, og.name, ng.name) and std.mem.eql(u8, og.type_name, ng.type_name)) {
                try preserve.append(allocator, .{ .from_slot = og.slot, .to_slot = ng.slot });
                break;
            }
        }
    }

    if (!schema_ok) {
        try rejections.append(allocator, .{
            .fn_name = try allocator.dupe(u8, if (old_snap.functions.len > 0) old_snap.functions[0].name else "module"),
            .hir_id = try allocator.dupe(u8, if (old_snap.functions.len > 0) old_snap.functions[0].id else ""),
            .code = try allocator.dupe(u8, "r09-static-schema-mismatch"),
            .message = try std.fmt.allocPrint(allocator, "r09-static-schema-mismatch: staticSchemaHash changed ({s} -> {s})", .{ old_snap.static_schema_hash, new_snap.static_schema_hash }),
        });
        return .{
            .allocator = allocator,
            .static_schema_compatible = false,
            .changed = try changed.toOwnedSlice(allocator),
            .rejections = try rejections.toOwnedSlice(allocator),
            .preserve_slots = try preserve.toOwnedSlice(allocator),
        };
    }

    // Check removed exported functions
    for (old_snap.functions) |ofn| {
        if (!ofn.exported or std.mem.eql(u8, ofn.kind, "module_init")) continue;
        const nfn = new_snap.findById(ofn.id) orelse new_snap.findByName(ofn.name);
        if (nfn == null or !nfn.?.exported) {
            try rejections.append(allocator, .{
                .fn_name = try allocator.dupe(u8, ofn.name),
                .hir_id = try allocator.dupe(u8, ofn.id),
                .code = try allocator.dupe(u8, "r09-export-removed"),
                .message = try std.fmt.allocPrint(allocator, "r09-export-removed: exported function '{s}' was removed", .{ofn.name}),
            });
        }
    }

    // Check Published Call Contract per function
    for (new_snap.functions) |nfn| {
        if (std.mem.eql(u8, nfn.kind, "module_init")) continue;
        const ofn = old_snap.findById(nfn.id) orelse continue;
        if (!std.mem.eql(u8, ofn.sig_hash, nfn.sig_hash)) {
            try rejections.append(allocator, .{
                .fn_name = try allocator.dupe(u8, nfn.name),
                .hir_id = try allocator.dupe(u8, nfn.id),
                .code = try allocator.dupe(u8, "r09-signature-mismatch"),
                .message = try std.fmt.allocPrint(allocator, "r09-signature-mismatch: function '{s}' signature changed", .{nfn.name}),
            });
            continue;
        }
        if (!std.mem.eql(u8, ofn.capture_layout_hash, nfn.capture_layout_hash)) {
            try rejections.append(allocator, .{
                .fn_name = try allocator.dupe(u8, nfn.name),
                .hir_id = try allocator.dupe(u8, nfn.id),
                .code = try allocator.dupe(u8, "r09-capture-layout-mismatch"),
                .message = try std.fmt.allocPrint(allocator, "r09-capture-layout-mismatch: function '{s}' capture layout changed", .{nfn.name}),
            });
            continue;
        }
        // Effect subset check: new effects MUST be a subset of published effects
        if (nfn.effects.len > 0 or ofn.effects.len > 0) {
            var widened: ?[]const u8 = null;
            for (nfn.effects) |ne| {
                if (!effectSetContains(ofn.effects, ne)) {
                    widened = ne;
                    break;
                }
            }
            if (widened) |we| {
                const code = s2EffectDiagCode(we) orelse "r09-effect-mismatch";
                try rejections.append(allocator, .{
                    .fn_name = try allocator.dupe(u8, nfn.name),
                    .hir_id = try allocator.dupe(u8, nfn.id),
                    .code = try allocator.dupe(u8, code),
                    .message = try std.fmt.allocPrint(allocator, "{s}: hot-reload patch for '{s}' widens Published Call Contract into '{s}'", .{ code, nfn.name, we }),
                });
                continue;
            }
        } else if (!std.mem.eql(u8, ofn.effect_hash, nfn.effect_hash)) {
            try rejections.append(allocator, .{
                .fn_name = try allocator.dupe(u8, nfn.name),
                .hir_id = try allocator.dupe(u8, nfn.id),
                .code = try allocator.dupe(u8, "r09-effect-mismatch"),
                .message = try std.fmt.allocPrint(allocator, "r09-effect-mismatch: function '{s}' effect hash changed", .{nfn.name}),
            });
            continue;
        }

        try changed.append(allocator, .{
            .hir_id = try allocator.dupe(u8, nfn.id),
            .name = try allocator.dupe(u8, nfn.name),
            .base_fn_idx = ofn.fn_idx,
            .patch_fn_idx = nfn.fn_idx,
            .sig_hash = try allocator.dupe(u8, ofn.sig_hash),
            .effect_hash = try allocator.dupe(u8, ofn.effect_hash),
            .capture_layout_hash = try allocator.dupe(u8, ofn.capture_layout_hash),
        });
    }

    return .{
        .allocator = allocator,
        .static_schema_compatible = true,
        .changed = try changed.toOwnedSlice(allocator),
        .rejections = try rejections.toOwnedSlice(allocator),
        .preserve_slots = try preserve.toOwnedSlice(allocator),
    };
}

/// Build the JSON functions manifest array consumed by `tsfg-runtime --serve --functions-manifest`.
pub fn buildRuntimeManifestJsonAlloc(allocator: std.mem.Allocator, snap: *const ModuleSnapshot) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '[');
    for (snap.functions, 0..) |f, i| {
        if (i > 0) try out.append(allocator, ',');
        const kind_rt = if (std.mem.eql(u8, f.kind, "function") and !f.exported) "internal_helper" else f.kind;
        try out.print(allocator, "{{\"fnIdx\":{d},\"hirId\":", .{f.fn_idx});
        try ju.appendJsonString(&out, allocator, f.id);
        try out.appendSlice(allocator, ",\"name\":");
        try ju.appendJsonString(&out, allocator, f.name);
        try out.appendSlice(allocator, ",\"kind\":");
        try ju.appendJsonString(&out, allocator, kind_rt);
        try out.print(allocator, ",\"exported\":{s},\"sigHash\":", .{if (f.exported) "true" else "false"});
        try ju.appendJsonString(&out, allocator, f.sig_hash);
        try out.appendSlice(allocator, ",\"effectHash\":");
        try ju.appendJsonString(&out, allocator, f.effect_hash);
        try out.appendSlice(allocator, ",\"captureLayoutHash\":");
        try ju.appendJsonString(&out, allocator, f.capture_layout_hash);
        try out.appendSlice(allocator, ",\"staticSchemaHash\":");
        try ju.appendJsonString(&out, allocator, snap.static_schema_hash);
        try out.append(allocator, '}');
    }
    try out.append(allocator, ']');
    return out.toOwnedSlice(allocator);
}
