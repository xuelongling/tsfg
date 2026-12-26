// SPDX-License-Identifier: MIT
//! `.tmeta` Live ECS Parameter Tweak JSON-RPC 2.0 Client & Packet Normalizer (`tweak_components`).
const std = @import("std");
const ju = @import("../json-util.zig");

/// Normalize a user tweak JSON file (`[...]` array OR `{ "tweaks": ..., "components": ... }` object)
/// into a JSON-RPC 2.0 `tweak_components` request line for `tsfg-runtime --serve`.
pub fn buildTweakRpcLineAlloc(allocator: std.mem.Allocator, rpc_id: u64, raw_packet_json: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_packet_json, .{}) catch return error.InvalidTweakJson;
    defer parsed.deinit();

    var params: std.ArrayListUnmanaged(u8) = .empty;
    defer params.deinit(allocator);

    switch (parsed.value) {
        .array => {
            try params.appendSlice(allocator, "{\"tweaks\":");
            try ju.appendCanonicalJsonValue(&params, allocator, parsed.value);
            try params.append(allocator, '}');
        },
        .object => |obj| {
            try params.append(allocator, '{');
            var wrote = false;
            if (obj.get("tweaks")) |tv| {
                if (tv == .array) {
                    try params.appendSlice(allocator, "\"tweaks\":");
                    try ju.appendCanonicalJsonValue(&params, allocator, tv);
                    wrote = true;
                }
            }
            if (obj.get("components")) |cv| {
                if (cv == .object) {
                    if (wrote) try params.append(allocator, ',');
                    try params.appendSlice(allocator, "\"components\":");
                    try ju.appendCanonicalJsonValue(&params, allocator, cv);
                    wrote = true;
                }
            }
            if (!wrote) return error.InvalidTweakPacket;
            try params.append(allocator, '}');
        },
        else => return error.InvalidTweakPacket,
    }

    return std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tweak_components\",\"params\":{s}}}",
        .{ rpc_id, params.items },
    );
}

pub fn buildLoadTmetaRpcLineAlloc(allocator: std.mem.Allocator, rpc_id: u64, tmeta_path: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"ecs_load_tmeta\",\"params\":{{\"tmetaPath\":", .{rpc_id});
    try ju.appendJsonString(&out, allocator, tmeta_path);
    try out.appendSlice(allocator, "}}");
    return out.toOwnedSlice(allocator);
}

/// Format a `tweak_components` RPC response into a top-level `{"event":"tmeta-tweak",...}\n`
/// JSON line matching `tooling/cli/commands.mjs` (so `ok`, `applied`, `lockedColumns`, etc. sit
/// at top level alongside `response`).
pub fn formatTweakEventLineAlloc(allocator: std.mem.Allocator, rpc_resp_line: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, rpc_resp_line, " \t\r\n");
    if (trimmed.len >= 2 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') {
        const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
        if (inner.len > 0) {
            return std.fmt.allocPrint(allocator, "{{\"event\":\"tmeta-tweak\",{s}}}\n", .{inner});
        }
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"event\":\"tmeta-tweak\",\"ok\":false,\"raw\":");
    try ju.appendJsonString(&out, allocator, trimmed);
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

test "tweak-rpc handles array packets, rejects empty objects, and spreads event fields" {
    const alloc = std.testing.allocator;
    const arr_line = try buildTweakRpcLineAlloc(alloc, 3, "[{\"component\":\"Velocity\",\"field\":\"vx\",\"value\":4.5}]");
    defer alloc.free(arr_line);
    try std.testing.expect(std.mem.indexOf(u8, arr_line, "\"tweaks\":[") != null);

    try std.testing.expectError(error.InvalidTweakPacket, buildTweakRpcLineAlloc(alloc, 4, "{}"));

    const ev = try formatTweakEventLineAlloc(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tweak_components\",\"ok\":true,\"applied\":2,\"lockedColumns\":1}");
    defer alloc.free(ev);
    try std.testing.expect(std.mem.indexOf(u8, ev, "\"event\":\"tmeta-tweak\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ev, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, ev, "\"applied\":2") != null);
}
