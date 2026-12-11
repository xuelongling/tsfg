// SPDX-License-Identifier: MIT
//! Canonical `tsfg.tmeta` v1 ECS/Query metadata projection and project `effectPolicies`
//! enforcement for `tsfgc build` (matching `compiler/protocols.mjs` and `tooling/project/manifest.mjs`).
const std = @import("std");
const rt = @import("tsfg_runtime");
const ju = @import("json-util.zig");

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

    var policies: std.ArrayListUnmanaged(EffectPolicy) = .empty;
    errdefer {
        for (policies.items) |*p| p.deinit(allocator);
        policies.deinit(allocator);
    }

    for (raw.array.items, 0..) |item, idx| {
        if (item != .object) {
            for (policies.items) |*p| p.deinit(allocator);
            policies.deinit(allocator);
            return .{ .err_msg = try std.fmt.allocPrint(
                allocator,
                "r12-invalid-effect-policy: effectPolicies[{d}].entry must be a non-empty string",
                .{idx},
            ) };
        }
        const entry_v = item.object.get("entry");
        if (entry_v == null or entry_v.? != .string) {
            for (policies.items) |*p| p.deinit(allocator);
            policies.deinit(allocator);
            return .{ .err_msg = try std.fmt.allocPrint(
                allocator,
                "r12-invalid-effect-policy: effectPolicies[{d}].entry must be a non-empty string",
                .{idx},
            ) };
        }
        const entry_trimmed = std.mem.trim(u8, entry_v.?.string, " \t\r\n");
        if (entry_trimmed.len == 0) {
            for (policies.items) |*p| p.deinit(allocator);
            policies.deinit(allocator);
            return .{ .err_msg = try std.fmt.allocPrint(
                allocator,
                "r12-invalid-effect-policy: effectPolicies[{d}].entry must be a non-empty string",
                .{idx},
            ) };
        }
        const forbid_v = item.object.get("forbid");
        if (forbid_v == null or forbid_v.? != .array or forbid_v.?.array.items.len == 0) {
            for (policies.items) |*p| p.deinit(allocator);
            policies.deinit(allocator);
            return .{ .err_msg = try std.fmt.allocPrint(
                allocator,
                "r12-invalid-effect-policy: effectPolicies[{d}].forbid must be a non-empty array",
                .{idx},
            ) };
        }

        var forbid_list: std.ArrayListUnmanaged([]u8) = .empty;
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
                return .{ .err_msg = try std.fmt.allocPrint(
                    allocator,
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
    var fns: std.ArrayListUnmanaged(FnInfo) = .empty;
    if (parsed.value.object.get("functions")) |fv| {
        if (fv == .array) {
            for (fv.array.items) |item| {
                if (item != .object) continue;
                const id_s = if (item.object.get("id")) |v| (if (v == .string) v.string else "") else "";
                const name_s = if (item.object.get("name")) |v| (if (v == .string) v.string else "") else "";
                var eff_list: std.ArrayListUnmanaged([]const u8) = .empty;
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

    var msgs: std.ArrayListUnmanaged([]const u8) = .empty;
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
            try msgs.append(a, try std.fmt.allocPrint(
                a,
                "r12-effect-policy-entry-missing: effectPolicies entry '{s}' not found in compiled program",
                .{pol.entry},
            ));
            continue;
        };
        for (pol.forbid) |forbid_eff| {
            if (effectsViolateForbidden(fn_info.effects, forbid_eff)) {
                const code = effectDiagCode(forbid_eff);
                try msgs.append(a, try std.fmt.allocPrint(
                    a,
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

fn sortUniqueStrings(a: std.mem.Allocator, items: *std.ArrayListUnmanaged([]const u8)) ![][]const u8 {
    if (items.items.len == 0) return try a.alloc([]const u8, 0);
    std.mem.sort([]const u8, items.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    var dedup: std.ArrayListUnmanaged([]const u8) = .empty;
    for (items.items) |s| {
        if (dedup.items.len == 0 or !std.mem.eql(u8, dedup.items[dedup.items.len - 1], s)) {
            try dedup.append(a, s);
        }
    }
    return dedup.toOwnedSlice(a);
}

fn appendJsonStringArray(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, list: []const []const u8) !void {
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

/// Build a canonical `tsfg.tmeta` v1 envelope populated with sorted `@component` names and
/// `@system` Read/Write/Conflict `queries` projected from Core IR's `tsfg.unified-tmeta` JSON.
/// Strictly RF-01 deterministic (zero filesystem paths) and safe under `--strip-reflection`.
pub fn buildCanonicalTmetaEnvelopeFromCoreAlloc(
    allocator: std.mem.Allocator,
    project_name: []const u8,
    abi_hash: []const u8,
    core_tmeta_bytes: []const u8,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const QueryEntry = struct {
        name: []const u8,
        reads: []const []const u8,
        writes: []const []const u8,
        conflicts_with: []const []const u8 = &.{},
    };

    var comp_raw: std.ArrayListUnmanaged([]const u8) = .empty;
    var queries_list: std.ArrayListUnmanaged(QueryEntry) = .empty;

    if (core_tmeta_bytes.len > 0) {
        if (std.json.parseFromSlice(std.json.Value, a, core_tmeta_bytes, .{})) |parsed| {
            if (parsed.value == .object) {
                const root = parsed.value.object;
                if (root.get("components")) |cv| {
                    if (cv == .array) {
                        for (cv.array.items) |ci| {
                            if (ci == .object) {
                                if (ci.object.get("name")) |nv| {
                                    if (nv == .string and nv.string.len > 0) try comp_raw.append(a, nv.string);
                                }
                            } else if (ci == .string and ci.string.len > 0) {
                                try comp_raw.append(a, ci.string);
                            }
                        }
                    }
                }
                if (root.get("ecsSystems")) |sv| {
                    if (sv == .array) {
                        for (sv.array.items) |si| {
                            if (si != .object) continue;
                            const name_v = si.object.get("name") orelse continue;
                            if (name_v != .string or name_v.string.len == 0) continue;
                            var reads_raw: std.ArrayListUnmanaged([]const u8) = .empty;
                            var writes_raw: std.ArrayListUnmanaged([]const u8) = .empty;
                            if (si.object.get("accesses")) |av| {
                                if (av == .array) {
                                    for (av.array.items) |acc| {
                                        if (acc != .object) continue;
                                        const cn = acc.object.get("component") orelse continue;
                                        const mode = acc.object.get("access") orelse continue;
                                        if (cn != .string or mode != .string or cn.string.len == 0) continue;
                                        if (std.mem.eql(u8, mode.string, "read")) {
                                            try reads_raw.append(a, cn.string);
                                        } else if (std.mem.eql(u8, mode.string, "write")) {
                                            try writes_raw.append(a, cn.string);
                                        }
                                    }
                                }
                            }
                            try queries_list.append(a, .{
                                .name = name_v.string,
                                .reads = try sortUniqueStrings(a, &reads_raw),
                                .writes = try sortUniqueStrings(a, &writes_raw),
                            });
                        }
                    }
                }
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
        var conf_raw: std.ArrayListUnmanaged([]const u8) = .empty;
        for (queries_list.items, 0..) |qj, j| {
            if (i == j or std.mem.eql(u8, qi.name, qj.name)) continue;
            if (sharesWriteConflict(qi.reads, qi.writes, qj.reads, qj.writes)) {
                try conf_raw.append(a, qj.name);
            }
        }
        qi.conflicts_with = try sortUniqueStrings(a, &conf_raw);
    }

    var comp_json: std.ArrayListUnmanaged(u8) = .empty;
    try appendJsonStringArray(&comp_json, a, components);

    var queries_json: std.ArrayListUnmanaged(u8) = .empty;
    try queries_json.append(a, '[');
    for (queries_list.items, 0..) |q, qi| {
        if (qi > 0) try queries_json.append(a, ',');
        // Compute deterministic queryTmetaDigest from canonical {conflictsWith,name,reads,writes}
        var q_core: std.ArrayListUnmanaged(u8) = .empty;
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

        // Emit query object in strict JCS alphabetical key order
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

    const core_json = try std.fmt.allocPrint(
        a,
        "{{\"abiHash\":\"{s}\",\"components\":{s},\"functions\":[],\"queries\":{s},\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"{s}\",\"triple\":\"{s}\"}},\"types\":[]}}",
        .{
            abi_hash,
            comp_json.items,
            queries_json.items,
            rt.r04_identity.WINDOWS_X64_DATALAYOUT,
            rt.r04_identity.TARGET_NAME,
            rt.r04_identity.TARGET_TRIPLE,
        },
    );
    const refl = rt.r04_identity.reflectionDigestFromCanonical(core_json);
    const input_id = rt.r04_identity.sha256Parts(&.{ "input:", project_name });

    var pay: std.ArrayListUnmanaged(u8) = .empty;
    try pay.print(
        a,
        "{{\"abiHash\":\"{s}\",\"components\":{s},\"contractSetId\":\"{s}\",\"functions\":[],\"inputIdentity\":\"{s}\",\"queries\":{s},\"reflectionDigest\":\"{s}\",\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":64,\"target\":\"{s}\",\"triple\":\"{s}\"}},\"types\":[]}}",
        .{
            abi_hash,
            comp_json.items,
            rt.r04_identity.CURRENT_CONTRACT_SET_ID,
            input_id,
            queries_json.items,
            refl,
            rt.r04_identity.WINDOWS_X64_DATALAYOUT,
            rt.r04_identity.TARGET_NAME,
            rt.r04_identity.TARGET_TRIPLE,
        },
    );

    const p_hash = rt.r04_identity.payloadHash("tsfg.tmeta", "1", pay.items);
    var env: std.ArrayListUnmanaged(u8) = .empty;
    errdefer env.deinit(allocator);
    try env.appendSlice(allocator, "{\"family\":\"tsfg.tmeta\",\"payload\":");
    try ju.appendJsonString(&env, allocator, pay.items);
    try env.print(
        allocator,
        ",\"payloadHash\":\"{s}\",\"schemaHash\":\"{s}\",\"version\":1}}\n",
        .{ p_hash, rt.r04_identity.SCHEMA_TMETA },
    );
    return env.toOwnedSlice(allocator);
}
