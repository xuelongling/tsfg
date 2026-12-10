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
                }
            }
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
