// SPDX-License-Identifier: MIT
//! Transactional Module Static-State Schema Migration (`ModuleReloadTx`) Coordinator
//! driving `migrate_begin` -> `migrate_stage` -> `migrate_commit` / `migrate_rollback`
//! over `tsfg-runtime --serve` JSON-RPC.
const std = @import("std");
const ju = @import("../json-util.zig");
const diff_mod = @import("hir-contract-diff.zig");

pub const TxOutcome = struct {
    committed: bool,
    phase: []const u8,
    static_epoch: u64,
    response_json: []u8,

    pub fn deinit(self: *TxOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.response_json);
    }
};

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
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"op\":\"migrate_stage\",\"bcPath\":");
    try ju.appendJsonString(&out, allocator, bc_path);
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

pub fn buildMigrateCommitJsonAlloc(allocator: std.mem.Allocator, new_snap: *const diff_mod.ModuleSnapshot) ![]u8 {
    const manifest = try diff_mod.buildRuntimeManifestJsonAlloc(allocator, new_snap);
    defer allocator.free(manifest);
    return std.fmt.allocPrint(allocator, "{{\"op\":\"migrate_commit\",\"functions\":{s}}}", .{manifest});
}

pub fn isRpcOk(allocator: std.mem.Allocator, resp_line: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp_line, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const okv = parsed.value.object.get("ok") orelse return false;
    return okv == .bool and okv.bool;
}
