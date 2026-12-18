// SPDX-License-Identifier: MIT
//! Static `.tmeta` `@component` Schema Diff & Hot-Migration Compatibility Pre-Check
//! (`tooling/tsfgc/watch/ecs-schema-diff.zig`).
//!
//! Consolidated onto `pkg-tmeta-policy.zig`'s canonical `tsfg.tmeta` envelope unwrapper,
//! `"size"`/`"align"` layout extraction, and full scalar widening table so CLI watch,
//! packager policy, and runtime `schema-migrate.zig` share one unified ruleset.
const std = @import("std");
const tmeta_policy = @import("../pkg-tmeta-policy.zig");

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

fn clampU64ToU32(v: u64) u32 {
    return if (v <= std.math.maxInt(u32)) @intCast(v) else std.math.maxInt(u32);
}

/// Extract component schemas from `.tmeta` JSON (unwraps `tsfg.tmeta` v1 envelopes and merges
/// both `types` (`isComponent: true`) and `components`, reading `"size"`/`"align"` canonically).
pub fn parseComponentSchemasFromTmeta(
    allocator: std.mem.Allocator,
    tmeta_json: []const u8,
) ![]ComponentSchemaDesc {
    if (tmeta_json.len == 0) return allocator.alloc(ComponentSchemaDesc, 0);
    var parsed = tmeta_policy.parseTmetaTypesAlloc(allocator, tmeta_json) catch return allocator.alloc(ComponentSchemaDesc, 0);
    defer parsed.deinit();

    var out: std.ArrayListUnmanaged(ComponentSchemaDesc) = .empty;
    errdefer {
        for (out.items) |*c| c.deinit(allocator);
        out.deinit(allocator);
    }

    for (parsed.types) |td| {
        if (!td.is_component) continue;
        if (td.name.len == 0) continue;

        var fields: std.ArrayListUnmanaged(ComponentFieldDesc) = .empty;
        errdefer {
            for (fields.items) |*f| f.deinit(allocator);
            fields.deinit(allocator);
        }
        for (td.fields) |tf| {
            try fields.append(allocator, .{
                .name = try allocator.dupe(u8, tf.name),
                .type_name = try allocator.dupe(u8, tf.type_name),
                .offset = clampU64ToU32(tf.offset),
                .byte_size = clampU64ToU32(tf.size),
                .alignment = clampU64ToU32(tf.alignment),
            });
        }
        const owned_name = try allocator.dupe(u8, td.name);
        errdefer allocator.free(owned_name);
        const hash_src = td.layout_hash orelse td.schema_hash orelse "";
        const owned_hash = try allocator.dupe(u8, hash_src);
        errdefer allocator.free(owned_hash);

        try out.append(allocator, .{
            .name = owned_name,
            .layout_hash = owned_hash,
            .fields = try fields.toOwnedSlice(allocator),
        });
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeComponentSchemas(allocator: std.mem.Allocator, schemas: []ComponentSchemaDesc) void {
    for (schemas) |*s| s.deinit(allocator);
    allocator.free(schemas);
}

pub fn isSafeNumericWidening(old_type: []const u8, new_type: []const u8) bool {
    return tmeta_policy.isSafeNumericWidening(old_type, new_type);
}

fn isSameCanonicalType(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, tmeta_policy.normalizeScalarTypeName(a), tmeta_policy.normalizeScalarTypeName(b));
}

/// Compare two `.tmeta` JSON payloads (raw or `tsfg.tmeta` envelopes) and classify `@component` evolution.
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
                if (isSameCanonicalType(of.type_name, nf.type_name)) {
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

test "ecs-schema-diff classifies unchanged, migratable add/remove/reorder/widen, envelopes, and breaking mutations" {
    const alloc = std.testing.allocator;
    const v1 =
        \\{"components":[{"name":"Velocity","layoutHash":"sha256:v1","fields":[{"name":"vx","type":"f32","offset":0,"size":4,"align":4},{"name":"vy","type":"f32","offset":4,"size":4,"align":4},{"name":"flags","type":"i32","offset":8,"size":4,"align":4},{"name":"tag","type":"u8","offset":12,"size":1,"align":1}]}]}
    ;
    const v2_mig =
        \\{"components":[{"name":"Velocity","layoutHash":"sha256:v2","fields":[{"name":"vy","type":"f64","offset":0,"size":8,"align":8},{"name":"vx","type":"f32","offset":8,"size":4,"align":4},{"name":"tag","type":"i32","offset":12,"size":4,"align":4},{"name":"vz","type":"f32","offset":16,"size":4,"align":4}]}]}
    ;
    const v3_break =
        \\{"components":[{"name":"Velocity","layoutHash":"sha256:v3","fields":[{"name":"vx","type":"Handle","offset":0,"size":8,"align":4},{"name":"vy","type":"f32","offset":8,"size":4,"align":4}]}]}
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

    // Envelope unwrapping + `number`<->`f64` + `u8`->`i32` widening + adversarial huge float/offset bounds safety
    const env_old =
        \\{"family":"tsfg.tmeta","version":1,"payload":"{\"types\":[{\"name\":\"Pos\",\"isComponent\":true,\"kind\":\"component\",\"fields\":[{\"name\":\"x\",\"type\":\"number\",\"offset\":0,\"size\":8,\"align\":8},{\"name\":\"b\",\"type\":\"boolean\",\"offset\":8,\"size\":1,\"align\":1}]}]}"}
    ;
    const env_new_ok =
        \\{"family":"tsfg.tmeta","version":1,"payload":"{\"types\":[{\"name\":\"Pos\",\"isComponent\":true,\"kind\":\"component\",\"fields\":[{\"name\":\"x\",\"type\":\"f64\",\"offset\":0,\"size\":8,\"align\":8},{\"name\":\"b\",\"type\":\"bool\",\"offset\":8,\"size\":1,\"align\":1}]}]}"}
    ;
    const env_new_brk =
        \\{"family":"tsfg.tmeta","version":1,"payload":"{\"types\":[{\"name\":\"Pos\",\"isComponent\":true,\"kind\":\"component\",\"fields\":[{\"name\":\"x\",\"type\":\"f32\",\"offset\":0,\"size\":4,\"align\":4}]}]}"}
    ;
    var env_same = try diffTmetaComponents(alloc, env_old, env_new_ok);
    defer env_same.deinit();
    try std.testing.expectEqual(MigrationClass.unchanged, env_same.classification);

    var env_brk = try diffTmetaComponents(alloc, env_old, env_new_brk);
    defer env_brk.deinit();
    try std.testing.expectEqual(MigrationClass.breaking, env_brk.classification);
    try std.testing.expect(env_brk.hasBreakingChanges());

    // Adversarial oversized float/integer must NOT panic in `@intFromFloat`/`@intCast`
    const adv_json =
        \\{"components":[{"name":"Adv","fields":[{"name":"x","type":"f32","offset":1e30,"fieldIndex":999999999999}]}]}
    ;
    const adv_comps = try parseComponentSchemasFromTmeta(alloc, adv_json);
    defer freeComponentSchemas(alloc, adv_comps);
}
