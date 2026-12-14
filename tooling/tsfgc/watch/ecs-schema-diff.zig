// SPDX-License-Identifier: MIT
//! Static `.tmeta` `@component` Schema Diff & Hot-Migration Compatibility Pre-Check
//! (`tooling/tsfgc/watch/ecs-schema-diff.zig`).
//!
//! Classifies ECS component layout changes between two `.tmeta` snapshots:
//!   - `.unchanged`: identical component fields, types, and offsets
//!   - `.migratable`: safe in-place dual-layer SoA+AoS migration (add field with default/zero,
//!     remove field, reorder fields, safe numeric widening `i32->i64`, `u32->u64`, `f32->f64`)
//!   - `.breaking`: incompatible field type mutation, narrowing (`f64->f32`, `i64->i32`), or
//!     removed component with live references — rejected fail-closed before staging!
const std = @import("std");

pub const MigrationClass = enum(u8) {
    unchanged = 0,
    migratable = 1,
    breaking = 2,
};

pub const FieldOp = enum(u8) {
    preserve = 0,
    widen = 1,
    added = 2,
    removed = 3,
    incompatible = 4,
};

pub const ComponentFieldDesc = struct {
    name: []u8,
    type_name: []u8,
    offset: u32 = 0,
    byte_size: u32 = 0,
    alignment: u32 = 0,

    pub fn deinit(self: *ComponentFieldDesc, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.type_name);
    }
};

pub const ComponentSchemaDesc = struct {
    name: []u8,
    layout_hash: []u8,
    fields: []ComponentFieldDesc,

    pub fn deinit(self: *ComponentSchemaDesc, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.layout_hash);
        for (self.fields) |*f| f.deinit(allocator);
        allocator.free(self.fields);
    }

    pub fn findField(self: *const ComponentSchemaDesc, fname: []const u8) ?*const ComponentFieldDesc {
        for (self.fields) |*f| {
            if (std.mem.eql(u8, f.name, fname)) return f;
        }
        return null;
    }
};

pub const FieldDiffEntry = struct {
    field_name: []u8,
    old_type: []u8,
    new_type: []u8,
    op: FieldOp,

    pub fn deinit(self: *FieldDiffEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.field_name);
        allocator.free(self.old_type);
        allocator.free(self.new_type);
    }
};

pub const ComponentDiffEntry = struct {
    component_name: []u8,
    classification: MigrationClass,
    fields: []FieldDiffEntry,

    pub fn deinit(self: *ComponentDiffEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.component_name);
        for (self.fields) |*f| f.deinit(allocator);
        allocator.free(self.fields);
    }
};

pub const SchemaRejection = struct {
    component_name: []u8,
    field_name: []u8,
    code: []u8,
    message: []u8,

    pub fn deinit(self: *SchemaRejection, allocator: std.mem.Allocator) void {
        allocator.free(self.component_name);
        allocator.free(self.field_name);
        allocator.free(self.code);
        allocator.free(self.message);
    }
};

pub const EcsSchemaDiffResult = struct {
    allocator: std.mem.Allocator,
    classification: MigrationClass = .unchanged,
    components: []ComponentDiffEntry = &.{},
    rejections: []SchemaRejection = &.{},

    pub fn deinit(self: *EcsSchemaDiffResult) void {
        for (self.components) |*c| c.deinit(self.allocator);
        if (self.components.len > 0) self.allocator.free(self.components);
        for (self.rejections) |*r| r.deinit(self.allocator);
        if (self.rejections.len > 0) self.allocator.free(self.rejections);
        self.* = undefined;
    }

    pub fn hasBreakingChanges(self: *const EcsSchemaDiffResult) bool {
        return self.classification == .breaking or self.rejections.len > 0;
    }

    pub fn needsMigration(self: *const EcsSchemaDiffResult) bool {
        return self.classification == .migratable;
    }
};

fn strField(obj: std.json.ObjectMap, key: []const u8, fallback: []const u8) []const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return fallback;
}

fn u32Field(obj: std.json.ObjectMap, key: []const u8) u32 {
    if (obj.get(key)) |v| {
        if (v == .integer and v.integer >= 0) return @intCast(v.integer);
    }
    return 0;
}

fn appendComponentsFromArray(
    allocator: std.mem.Allocator,
    arr: []const std.json.Value,
    require_component_flag: bool,
    out: *std.ArrayListUnmanaged(ComponentSchemaDesc),
) !void {
    for (arr) |item| {
        if (item != .object) continue;
        const co = item.object;
        if (require_component_flag) {
            const is_comp = if (co.get("isComponent")) |v| (v == .bool and v.bool) else false;
            if (!is_comp) continue;
        }
        const cname = strField(co, "name", "");
        if (cname.len == 0) continue;

        // Avoid duplicating components that appear in both `components` and `types`.
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.name, cname)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;

        const fields_val = co.get("fields") orelse continue;
        if (fields_val != .array) continue;

        var fields: std.ArrayListUnmanaged(ComponentFieldDesc) = .empty;
        errdefer {
            for (fields.items) |*f| f.deinit(allocator);
            fields.deinit(allocator);
        }
        for (fields_val.array.items) |fv| {
            if (fv != .object) continue;
            const fo = fv.object;
            const fname = strField(fo, "name", "");
            const ftype = blk: {
                const t = strField(fo, "type", "");
                if (t.len > 0) break :blk t;
                break :blk strField(fo, "kind", "");
            };
            if (fname.len == 0 or ftype.len == 0) continue;
            try fields.append(allocator, .{
                .name = try allocator.dupe(u8, fname),
                .type_name = try allocator.dupe(u8, ftype),
                .offset = u32Field(fo, "offset"),
                .byte_size = u32Field(fo, "byteSize"),
                .alignment = u32Field(fo, "alignment"),
            });
        }
        const owned_name = try allocator.dupe(u8, cname);
        errdefer allocator.free(owned_name);
        const owned_hash = try allocator.dupe(u8, strField(co, "layoutHash", ""));
        errdefer allocator.free(owned_hash);

        try out.append(allocator, .{
            .name = owned_name,
            .layout_hash = owned_hash,
            .fields = try fields.toOwnedSlice(allocator),
        });
    }
}

/// Extract component schemas from `.tmeta` JSON (supports both top-level `components` and `types` with `isComponent: true`).
pub fn parseComponentSchemasFromTmeta(
    allocator: std.mem.Allocator,
    tmeta_json: []const u8,
) ![]ComponentSchemaDesc {
    if (tmeta_json.len == 0) return allocator.alloc(ComponentSchemaDesc, 0);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, tmeta_json, .{}) catch return allocator.alloc(ComponentSchemaDesc, 0);
    defer parsed.deinit();
    if (parsed.value != .object) return allocator.alloc(ComponentSchemaDesc, 0);

    var out: std.ArrayListUnmanaged(ComponentSchemaDesc) = .empty;
    errdefer {
        for (out.items) |*c| c.deinit(allocator);
        out.deinit(allocator);
    }

    if (parsed.value.object.get("components")) |cv| {
        if (cv == .array) try appendComponentsFromArray(allocator, cv.array.items, false, &out);
    }
    if (parsed.value.object.get("types")) |tv| {
        if (tv == .array) try appendComponentsFromArray(allocator, tv.array.items, true, &out);
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeComponentSchemas(allocator: std.mem.Allocator, schemas: []ComponentSchemaDesc) void {
    for (schemas) |*s| s.deinit(allocator);
    allocator.free(schemas);
}

pub fn isSafeNumericWidening(old_type: []const u8, new_type: []const u8) bool {
    if (std.mem.eql(u8, old_type, "i32") and std.mem.eql(u8, new_type, "i64")) return true;
    if (std.mem.eql(u8, old_type, "u32") and std.mem.eql(u8, new_type, "u64")) return true;
    if (std.mem.eql(u8, old_type, "f32") and std.mem.eql(u8, new_type, "f64")) return true;
    return false;
}

/// Compare two `.tmeta` JSON payloads and classify `@component` schema evolution.
pub fn diffTmetaComponents(
    allocator: std.mem.Allocator,
    old_tmeta_json: []const u8,
    new_tmeta_json: []const u8,
) !EcsSchemaDiffResult {
    const old_comps = try parseComponentSchemasFromTmeta(allocator, old_tmeta_json);
    defer freeComponentSchemas(allocator, old_comps);
    const new_comps = try parseComponentSchemasFromTmeta(allocator, new_tmeta_json);
    defer freeComponentSchemas(allocator, new_comps);

    var comp_diffs: std.ArrayListUnmanaged(ComponentDiffEntry) = .empty;
    var rejections: std.ArrayListUnmanaged(SchemaRejection) = .empty;
    errdefer {
        for (comp_diffs.items) |*c| c.deinit(allocator);
        comp_diffs.deinit(allocator);
        for (rejections.items) |*r| r.deinit(allocator);
        rejections.deinit(allocator);
    }

    var overall: MigrationClass = .unchanged;

    for (old_comps) |*oc| {
        var found_new: ?*const ComponentSchemaDesc = null;
        for (new_comps) |*nc| {
            if (std.mem.eql(u8, oc.name, nc.name)) {
                found_new = nc;
                break;
            }
        }
        const nc = found_new orelse {
            overall = .breaking;
            try rejections.append(allocator, .{
                .component_name = try allocator.dupe(u8, oc.name),
                .field_name = try allocator.dupe(u8, ""),
                .code = try allocator.dupe(u8, "r10-ecs-component-removed"),
                .message = try std.fmt.allocPrint(allocator, "r10-ecs-component-removed: component '{s}' was removed", .{oc.name}),
            });
            continue;
        };

        var fdiffs: std.ArrayListUnmanaged(FieldDiffEntry) = .empty;
        errdefer {
            for (fdiffs.items) |*f| f.deinit(allocator);
            fdiffs.deinit(allocator);
        }

        var comp_class: MigrationClass = .unchanged;
        const order_or_count_changed = (oc.fields.len != nc.fields.len);
        var reordered = order_or_count_changed;

        for (nc.fields, 0..) |nf, ni| {
            if (oc.findField(nf.name)) |of| {
                if (!reordered and ni < oc.fields.len and !std.mem.eql(u8, oc.fields[ni].name, nf.name)) {
                    reordered = true;
                }
                if (std.mem.eql(u8, of.type_name, nf.type_name)) {
                    try fdiffs.append(allocator, .{
                        .field_name = try allocator.dupe(u8, nf.name),
                        .old_type = try allocator.dupe(u8, of.type_name),
                        .new_type = try allocator.dupe(u8, nf.type_name),
                        .op = .preserve,
                    });
                } else if (isSafeNumericWidening(of.type_name, nf.type_name)) {
                    if (comp_class == .unchanged) comp_class = .migratable;
                    try fdiffs.append(allocator, .{
                        .field_name = try allocator.dupe(u8, nf.name),
                        .old_type = try allocator.dupe(u8, of.type_name),
                        .new_type = try allocator.dupe(u8, nf.type_name),
                        .op = .widen,
                    });
                } else {
                    comp_class = .breaking;
                    try fdiffs.append(allocator, .{
                        .field_name = try allocator.dupe(u8, nf.name),
                        .old_type = try allocator.dupe(u8, of.type_name),
                        .new_type = try allocator.dupe(u8, nf.type_name),
                        .op = .incompatible,
                    });
                    try rejections.append(allocator, .{
                        .component_name = try allocator.dupe(u8, oc.name),
                        .field_name = try allocator.dupe(u8, nf.name),
                        .code = try allocator.dupe(u8, "r10-ecs-schema-incompatible"),
                        .message = try std.fmt.allocPrint(allocator, "r10-ecs-schema-incompatible: {s}.{s} changed incompatibly from '{s}' to '{s}'", .{ oc.name, nf.name, of.type_name, nf.type_name }),
                    });
                }
            } else {
                if (comp_class == .unchanged) comp_class = .migratable;
                try fdiffs.append(allocator, .{
                    .field_name = try allocator.dupe(u8, nf.name),
                    .old_type = try allocator.dupe(u8, ""),
                    .new_type = try allocator.dupe(u8, nf.type_name),
                    .op = .added,
                });
            }
        }

        for (oc.fields) |of| {
            if (nc.findField(of.name) == null) {
                if (comp_class == .unchanged) comp_class = .migratable;
                try fdiffs.append(allocator, .{
                    .field_name = try allocator.dupe(u8, of.name),
                    .old_type = try allocator.dupe(u8, of.type_name),
                    .new_type = try allocator.dupe(u8, ""),
                    .op = .removed,
                });
            }
        }

        if (reordered and comp_class == .unchanged) comp_class = .migratable;
        if (comp_class == .breaking) {
            overall = .breaking;
        } else if (comp_class == .migratable and overall == .unchanged) {
            overall = .migratable;
        }

        try comp_diffs.append(allocator, .{
            .component_name = try allocator.dupe(u8, oc.name),
            .classification = comp_class,
            .fields = try fdiffs.toOwnedSlice(allocator),
        });
    }

    return .{
        .allocator = allocator,
        .classification = overall,
        .components = try comp_diffs.toOwnedSlice(allocator),
        .rejections = try rejections.toOwnedSlice(allocator),
    };
}

test "ecs-schema-diff classifies unchanged, migratable add/remove/reorder/widen, and breaking mutations" {
    const alloc = std.testing.allocator;
    const v1 =
        \\{"components":[{"name":"Velocity","layoutHash":"sha256:v1","fields":[{"name":"vx","type":"f32","offset":0},{"name":"vy","type":"f32","offset":4},{"name":"flags","type":"i32","offset":8}]}]}
    ;
    const v2_mig =
        \\{"components":[{"name":"Velocity","layoutHash":"sha256:v2","fields":[{"name":"vy","type":"f64","offset":0},{"name":"vx","type":"f32","offset":8},{"name":"vz","type":"f32","offset":12}]}]}
    ;
    const v3_break =
        \\{"components":[{"name":"Velocity","layoutHash":"sha256:v3","fields":[{"name":"vx","type":"Handle","offset":0},{"name":"vy","type":"f32","offset":8}]}]}
    ;

    var same = try diffTmetaComponents(alloc, v1, v1);
    defer same.deinit();
    try std.testing.expectEqual(MigrationClass.unchanged, same.classification);
    try std.testing.expect(!same.hasBreakingChanges());

    var mig = try diffTmetaComponents(alloc, v1, v2_mig);
    defer mig.deinit();
    try std.testing.expectEqual(MigrationClass.migratable, mig.classification);
    try std.testing.expect(mig.needsMigration());
    try std.testing.expect(!mig.hasBreakingChanges());

    var brk = try diffTmetaComponents(alloc, v1, v3_break);
    defer brk.deinit();
    try std.testing.expectEqual(MigrationClass.breaking, brk.classification);
    try std.testing.expect(brk.hasBreakingChanges());
    try std.testing.expectEqual(@as(usize, 1), brk.rejections.len);
    try std.testing.expectEqualStrings("r10-ecs-schema-incompatible", brk.rejections[0].code);
}
