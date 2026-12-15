// SPDX-License-Identifier: MIT
//! Transactional `BatchReloadTx` & `ModuleReloadTx` Planner and JSON-RPC Codec
//! (`tooling/tsfgc/watch/module-tx.zig`):
//!   - Single atomic `patch_batch_stage` RPC (verify `.tbc` ONCE) + `commit_pending_hot_reload`
//!   - Single atomic `patch_batch_native` RPC (`openLibrary` ONCE)
//!   - Full `migrate_begin` -> `migrate_stage` -> `migrate_commit` / `migrate_rollback`
//!     multi-module schema migration coordinator
//!   - Automatic Fast-Path vs Multi-Module Reload Plan vs Rejected classification
const std = @import("std");
const rt = @import("tsfg_runtime");
const ju = @import("../json-util.zig");
const diff_mod = @import("hir-contract-diff.zig");
const ecs_diff_mod = @import("ecs-schema-diff.zig");

pub const BatchReloadMode = enum(u8) {
    unchanged = 0,
    fast_path_slot_swap = 1,
    multi_module_reload_plan = 2,
    rejected = 3,
};

pub const BatchTargetRef = struct {
    hir_id: []const u8,
    name: []const u8,
    base_fn_idx: u32,
    patch_fn_idx: u32,
    sig_hash: []const u8,
    effect_hash: []const u8,
    capture_layout_hash: []const u8,
};

pub const TxOutcome = struct {
    committed: bool,
    phase: []const u8,
    static_epoch: u64,
    response_json: []u8,

    pub fn deinit(self: *TxOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.response_json);
    }
};

/// Classify an edit batch into Fast-Path Slot Swap, Multi-Module Schema Migration Plan,
/// Unchanged, or Fail-Closed Rejected.
pub fn classifyBatchReloadMode(
    diff: *const diff_mod.ContractDiffResult,
    ecs_diff: *const ecs_diff_mod.EcsSchemaDiffResult,
    allow_schema_migration: bool,
) BatchReloadMode {
    if (ecs_diff.hasBreakingChanges()) return .rejected;

    if (!diff.static_schema_compatible) {
        if (allow_schema_migration) return .multi_module_reload_plan;
        return .rejected;
    }

    if (diff.rejections.len > 0) return .rejected;

    if (ecs_diff.needsMigration()) {
        return .multi_module_reload_plan;
    }

    if (diff.changed.len == 0) return .unchanged;
    return .fast_path_slot_swap;
}

/// Build a SINGLE atomic `patch_batch_stage` RPC covering all changed functions in one `.tbc`
/// payload (the runtime verifies `.tbc` ONCE and stages all targets all-or-nothing!).
pub fn buildPatchBatchStageJsonAlloc(
    allocator: std.mem.Allocator,
    tx_id: u64,
    bc_path: []const u8,
    targets: []const BatchTargetRef,
    static_schema_hash: []const u8,
    abi_hash: []const u8,
    code_version: u64,
    module_count: u32,
    tmeta_path_opt: ?[]const u8,
    auto_commit: bool,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{{\"op\":\"patch_batch_stage\",\"txId\":{d},\"bcPath\":", .{tx_id});
    try ju.appendJsonString(&out, allocator, bc_path);
    if (tmeta_path_opt) |tp| {
        try out.appendSlice(allocator, ",\"tmetaPath\":");
        try ju.appendJsonString(&out, allocator, tp);
    }
    try out.appendSlice(allocator, ",\"staticSchemaHash\":");
    try ju.appendJsonString(&out, allocator, static_schema_hash);
    try out.appendSlice(allocator, ",\"abiHash\":");
    try ju.appendJsonString(&out, allocator, abi_hash);
    try out.print(allocator, ",\"targetTriple\":\"{s}\",\"codeVersion\":{d},\"moduleCount\":{d},\"autoCommit\":{s},\"targets\":[", .{
        rt.platform.TARGET_NAME,
        code_version,
        if (module_count == 0) @as(u32, 1) else module_count,
        if (auto_commit) "true" else "false",
    });
    for (targets, 0..) |t, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"hirId\":");
        try ju.appendJsonString(&out, allocator, t.hir_id);
        try out.print(allocator, ",\"fnIdx\":{d},\"patchFnIdx\":{d},\"sigHash\":", .{ t.base_fn_idx, t.patch_fn_idx });
        try ju.appendJsonString(&out, allocator, t.sig_hash);
        try out.appendSlice(allocator, ",\"effectHash\":");
        try ju.appendJsonString(&out, allocator, t.effect_hash);
        try out.appendSlice(allocator, ",\"captureLayoutHash\":");
        try ju.appendJsonString(&out, allocator, t.capture_layout_hash);
        try out.appendSlice(allocator, ",\"staticSchemaHash\":");
        try ju.appendJsonString(&out, allocator, static_schema_hash);
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}");
    return out.toOwnedSlice(allocator);
}

/// Build a SINGLE atomic `patch_batch_native` RPC covering all changed functions in one
/// `hot-dll`/`hot-so` (the runtime calls `openLibrary` ONCE and binds host API/cellMap ONCE!).
pub fn buildPatchBatchNativeJsonAlloc(
    allocator: std.mem.Allocator,
    tx_id: u64,
    dll_path: []const u8,
    dll_sha: []const u8,
    cell_map: []const u32,
    targets: []const BatchTargetRef,
    static_schema_hash: []const u8,
    abi_hash: []const u8,
    code_version: u64,
    module_count: u32,
    tmeta_path_opt: ?[]const u8,
    defer_commit: bool,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{{\"op\":\"patch_batch_native\",\"txId\":{d},\"dllPath\":", .{tx_id});
    try ju.appendJsonString(&out, allocator, dll_path);
    try out.print(allocator, ",\"sha256\":\"{s}\"", .{dll_sha});
    if (tmeta_path_opt) |tp| {
        try out.appendSlice(allocator, ",\"tmetaPath\":");
        try ju.appendJsonString(&out, allocator, tp);
    }
    try out.appendSlice(allocator, ",\"cellMap\":[");
    for (cell_map, 0..) |entry, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.print(allocator, "{d}", .{entry});
    }
    try out.appendSlice(allocator, "],\"staticSchemaHash\":");
    try ju.appendJsonString(&out, allocator, static_schema_hash);
    try out.appendSlice(allocator, ",\"abiHash\":");
    try ju.appendJsonString(&out, allocator, abi_hash);
    try out.print(allocator, ",\"targetTriple\":\"{s}\",\"codeVersion\":{d},\"moduleCount\":{d},\"deferCommit\":{s},\"targets\":[", .{
        rt.platform.TARGET_NAME,
        code_version,
        if (module_count == 0) @as(u32, 1) else module_count,
        if (defer_commit) "true" else "false",
    });
    for (targets, 0..) |t, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"hirId\":");
        try ju.appendJsonString(&out, allocator, t.hir_id);
        try out.print(allocator, ",\"fnIdx\":{d},\"symbol\":\"tsfg_hot_fn_{d}\",\"sigHash\":", .{ t.base_fn_idx, t.patch_fn_idx });
        try ju.appendJsonString(&out, allocator, t.sig_hash);
        try out.appendSlice(allocator, ",\"effectHash\":");
        try ju.appendJsonString(&out, allocator, t.effect_hash);
        try out.appendSlice(allocator, ",\"captureLayoutHash\":");
        try ju.appendJsonString(&out, allocator, t.capture_layout_hash);
        try out.appendSlice(allocator, ",\"staticSchemaHash\":");
        try ju.appendJsonString(&out, allocator, static_schema_hash);
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}");
    return out.toOwnedSlice(allocator);
}

pub fn buildCommitPendingJsonAlloc(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(u8, "{\"op\":\"commit_pending_hot_reload\"}");
}

pub fn buildDiscardPendingJsonAlloc(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(u8, "{\"op\":\"discard_pending_hot_reload\"}");
}

pub fn buildMigrateBeginJsonAlloc(allocator: std.mem.Allocator, new_schema_hash: []const u8, to_epoch: u64) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"op\":\"migrate_begin\",\"staticSchemaHash\":");
    try ju.appendJsonString(&out, allocator, new_schema_hash);
    try out.print(allocator, ",\"toEpoch\":{d}}}", .{to_epoch});
    return out.toOwnedSlice(allocator);
}

pub fn buildMigrateStageJsonAlloc(
    allocator: std.mem.Allocator,
    bc_path: []const u8,
    preserve_slots: []const diff_mod.PreserveSlot,
    init_fn_indices: []const u32,
) ![]u8 {
    return buildMigrateStageWithTmetaJsonAlloc(allocator, bc_path, preserve_slots, init_fn_indices, null);
}

pub fn buildMigrateStageWithTmetaJsonAlloc(
    allocator: std.mem.Allocator,
    bc_path: []const u8,
    preserve_slots: []const diff_mod.PreserveSlot,
    init_fn_indices: []const u32,
    tmeta_path_opt: ?[]const u8,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"op\":\"migrate_stage\",\"bcPath\":");
    try ju.appendJsonString(&out, allocator, bc_path);
    if (tmeta_path_opt) |tp| {
        try out.appendSlice(allocator, ",\"tmetaPath\":");
        try ju.appendJsonString(&out, allocator, tp);
    }
    try out.appendSlice(allocator, ",\"preserveSlots\":[");
    for (preserve_slots, 0..) |ps, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.print(allocator, "{{\"fromSlot\":{d},\"toSlot\":{d}}}", .{ ps.from_slot, ps.to_slot });
    }
    try out.appendSlice(allocator, "],\"defaultValues\":[],\"initFnIndices\":[");
    for (init_fn_indices, 0..) |ii, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.print(allocator, "{d}", .{ii});
    }
    try out.appendSlice(allocator, "],\"failTransform\":false}");
    return out.toOwnedSlice(allocator);
}

pub fn buildMigrateCommitJsonAlloc(
    allocator: std.mem.Allocator,
    new_snap: *const diff_mod.ModuleSnapshot,
) ![]u8 {
    return buildMigrateCommitWithTmetaJsonAlloc(allocator, new_snap, null);
}

pub fn buildMigrateCommitWithTmetaJsonAlloc(
    allocator: std.mem.Allocator,
    new_snap: *const diff_mod.ModuleSnapshot,
    tmeta_path_opt: ?[]const u8,
) ![]u8 {
    const manifest = try diff_mod.buildRuntimeManifestJsonAlloc(allocator, new_snap);
    defer allocator.free(manifest);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"op\":\"migrate_commit\",\"functions\":");
    try out.appendSlice(allocator, manifest);
    if (tmeta_path_opt) |tp| {
        try out.appendSlice(allocator, ",\"tmetaPath\":");
        try ju.appendJsonString(&out, allocator, tp);
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

pub fn buildMigrateRollbackJsonAlloc(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(u8, "{\"op\":\"migrate_rollback\"}");
}

pub fn isRpcOk(allocator: std.mem.Allocator, resp_line: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp_line, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const okv = parsed.value.object.get("ok") orelse return false;
    return okv == .bool and okv.bool;
}

pub fn extractRpcU64Field(allocator: std.mem.Allocator, resp_line: []const u8, field_name: []const u8) ?u64 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp_line, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const v = parsed.value.object.get(field_name) orelse return null;
    if (v == .integer and v.integer >= 0) return @intCast(v.integer);
    return null;
}

pub fn extractRpcErrorAlloc(allocator: std.mem.Allocator, resp_line: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp_line, .{}) catch {
        return allocator.dupe(u8, std.mem.trim(u8, resp_line, " \t\r\n"));
    };
    defer parsed.deinit();
    if (parsed.value == .object) {
        if (parsed.value.object.get("error")) |ev| {
            if (ev == .string and ev.string.len > 0) {
                if (parsed.value.object.get("reason")) |rv| {
                    if (rv == .string and rv.string.len > 0) {
                        return std.fmt.allocPrint(allocator, "{s} ({s})", .{ ev.string, rv.string });
                    }
                }
                return allocator.dupe(u8, ev.string);
            }
        }
    }
    return allocator.dupe(u8, "runtime-rpc-rejected");
}

/// Drive a full transactional `ModuleReloadTx` (`migrate_begin` -> `migrate_stage` -> `migrate_commit`,
/// issuing `migrate_rollback` automatically if staging fails) over any RPC connection implementing
/// `sendLineAlloc([]const u8) ![]u8`.
pub fn executeModuleReloadTx(
    allocator: std.mem.Allocator,
    conn: anytype,
    bc_path: []const u8,
    new_snap: *const diff_mod.ModuleSnapshot,
    preserve_slots: []const diff_mod.PreserveSlot,
    to_epoch: u64,
    tmeta_path_opt: ?[]const u8,
) !TxOutcome {
    const begin_rpc = try buildMigrateBeginJsonAlloc(allocator, new_snap.static_schema_hash, to_epoch);
    defer allocator.free(begin_rpc);
    const begin_resp = try conn.sendLineAlloc(begin_rpc);
    if (!isRpcOk(allocator, begin_resp)) {
        return .{
            .committed = false,
            .phase = "migrate_begin",
            .static_epoch = extractRpcU64Field(allocator, begin_resp, "staticEpoch") orelse (to_epoch -| 1),
            .response_json = begin_resp,
        };
    }
    allocator.free(begin_resp);

    const stage_rpc = try buildMigrateStageWithTmetaJsonAlloc(allocator, bc_path, preserve_slots, new_snap.init_fn_indices, tmeta_path_opt);
    defer allocator.free(stage_rpc);
    const stage_resp = try conn.sendLineAlloc(stage_rpc);
    if (!isRpcOk(allocator, stage_resp)) {
        const rb_rpc = try buildMigrateRollbackJsonAlloc(allocator);
        defer allocator.free(rb_rpc);
        if (conn.sendLineAlloc(rb_rpc)) |rb_resp| allocator.free(rb_resp) else |_| {}
        return .{
            .committed = false,
            .phase = "migrate_stage",
            .static_epoch = extractRpcU64Field(allocator, stage_resp, "staticEpoch") orelse (to_epoch -| 1),
            .response_json = stage_resp,
        };
    }
    allocator.free(stage_resp);

    const commit_rpc = try buildMigrateCommitWithTmetaJsonAlloc(allocator, new_snap, tmeta_path_opt);
    defer allocator.free(commit_rpc);
    const commit_resp = try conn.sendLineAlloc(commit_rpc);
    const ok = isRpcOk(allocator, commit_resp);
    return .{
        .committed = ok,
        .phase = "migrate_commit",
        .static_epoch = extractRpcU64Field(allocator, commit_resp, "staticEpoch") orelse to_epoch,
        .response_json = commit_resp,
    };
}

test "module-tx batch RPC JSON builders, classification, and error extraction" {
    const alloc = std.testing.allocator;
    const targets = [_]BatchTargetRef{
        .{
            .hir_id = "fn:a",
            .name = "a",
            .base_fn_idx = 0,
            .patch_fn_idx = 0,
            .sig_hash = "sha256:s1",
            .effect_hash = "sha256:e1",
            .capture_layout_hash = "sha256:c1",
        },
        .{
            .hir_id = "fn:b",
            .name = "b",
            .base_fn_idx = 1,
            .patch_fn_idx = 2,
            .sig_hash = "sha256:s2",
            .effect_hash = "sha256:e2",
            .capture_layout_hash = "sha256:c2",
        },
    };

    const stage_json = try buildPatchBatchStageJsonAlloc(alloc, 7, "/tmp/p.tbc", &targets, "sha256:ss", "sha256:ab", 3, 2, null, false);
    defer alloc.free(stage_json);
    try std.testing.expect(std.mem.indexOf(u8, stage_json, "\"op\":\"patch_batch_stage\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, stage_json, "\"txId\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, stage_json, "\"moduleCount\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, stage_json, "\"fn:a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, stage_json, "\"fn:b\"") != null);

    const native_json = try buildPatchBatchNativeJsonAlloc(alloc, 8, "/tmp/p.so", "sha256:dd", &.{ 0, 1 }, &targets, "sha256:ss", "sha256:ab", 4, 1, null, false);
    defer alloc.free(native_json);
    try std.testing.expect(std.mem.indexOf(u8, native_json, "\"op\":\"patch_batch_native\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, native_json, "\"symbol\":\"tsfg_hot_fn_2\"") != null);

    const commit_json = try buildCommitPendingJsonAlloc(alloc);
    defer alloc.free(commit_json);
    try std.testing.expectEqualStrings("{\"op\":\"commit_pending_hot_reload\"}", commit_json);

    const begin = try buildMigrateBeginJsonAlloc(alloc, "sha256:abc", 2);
    defer alloc.free(begin);
    try std.testing.expect(std.mem.indexOf(u8, begin, "\"op\":\"migrate_begin\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, begin, "\"toEpoch\":2") != null);

    const rb = try buildMigrateRollbackJsonAlloc(alloc);
    defer alloc.free(rb);
    try std.testing.expectEqualStrings("{\"op\":\"migrate_rollback\"}", rb);

    try std.testing.expect(isRpcOk(alloc, "{\"ok\":true,\"codeVersion\":2}"));
    try std.testing.expect(!isRpcOk(alloc, "{\"ok\":false,\"error\":\"r09-signature-mismatch\"}"));
    try std.testing.expectEqual(@as(?u64, 12), extractRpcU64Field(alloc, "{\"ok\":true,\"appliedCount\":12}", "appliedCount"));

    const err_s = try extractRpcErrorAlloc(alloc, "{\"ok\":false,\"error\":\"r09-target-mismatch\",\"reason\":\"TargetTripleMismatch\"}");
    defer alloc.free(err_s);
    try std.testing.expectEqualStrings("r09-target-mismatch (TargetTripleMismatch)", err_s);
}
