// SPDX-License-Identifier: MIT
//! Debug Adapter Protocol (DAP) `Content-Length` stdio JSON-RPC framing & message builders.
const std = @import("std");
const ju = @import("../json-util.zig");

pub const MAX_DAP_FRAME_BYTES: usize = 32 * 1024 * 1024;
pub const DEFAULT_CAPABILITIES_JSON =
    "{\"supportsConfigurationDoneRequest\":true,\"supportsEvaluateForHovers\":true,\"supportsStepBack\":true,\"supportsTerminateRequest\":true,\"supportsDisassembleRequest\":true}";

pub fn buildStoppedEventBodyAlloc(allocator: std.mem.Allocator, reason: []const u8) ![]u8 {
    return allocator.print(
        "{{\"reason\":\"{s}\",\"threadId\":1,\"allThreadsStopped\":true}}",
        .{reason},
    );
}

pub fn encodeDapFrameAlloc(allocator: std.mem.Allocator, body_json: []const u8) ![]u8 {
    return allocator.print("Content-Length: {d}\r\n\r\n{s}", .{ body_json.len, body_json });
}

pub fn writeDapFrame(io: std.Io, file: std.Io.File, body_json: []const u8) !void {
    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "Content-Length: {d}\r\n\r\n", .{body_json.len}) catch return error.FormatError;
    try ju.writeAllFile(io, file, hdr);
    try ju.writeAllFile(io, file, body_json);
}

/// Read one `Content-Length` framed DAP JSON body from `file`. Returns `null` on clean EOF.
pub fn readDapFrameAlloc(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File) !?[]u8 {
    var hdr: std.ArrayList(u8) = .empty;
    defer hdr.deinit(allocator);

    var one: [1]u8 = undefined;
    while (true) {
        const n = try file.readStreaming(io, &.{&one});
        if (n == 0) {
            if (hdr.items.len == 0) return null;
            return error.UnexpectedEndOfStream;
        }
        try hdr.append(allocator, one[0]);
        if (hdr.items.len > 4096) return error.HeaderTooLarge;
        if (hdr.items.len >= 4 and std.mem.eql(u8, hdr.items[hdr.items.len - 4 ..], "\r\n\r\n")) {
            break;
        }
    }

    const content_len = parseContentLength(hdr.items) orelse return error.MissingContentLength;
    if (content_len > MAX_DAP_FRAME_BYTES) return error.FrameTooLarge;

    const body = try allocator.alloc(u8, content_len);
    errdefer allocator.free(body);
    var filled: usize = 0;
    while (filled < content_len) {
        const n = try file.readStreaming(io, &.{body[filled..]});
        if (n == 0) return error.UnexpectedEndOfStream;
        filled += n;
    }
    return body;
}

pub fn parseContentLength(header_block: []const u8) ?usize {
    var it = std.mem.splitSequence(u8, header_block, "\r\n");
    while (it.next()) |line| {
        const prefix = "content-length:";
        if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
            const num_s = std.mem.trim(u8, line[prefix.len..], " \t");
            return std.fmt.parseInt(usize, num_s, 10) catch null;
        }
    }
    return null;
}

pub fn buildResponseAlloc(
    allocator: std.mem.Allocator,
    seq: u64,
    request_seq: i64,
    command: []const u8,
    success: bool,
    body_json: []const u8,
    err_message: ?[]const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{{\"seq\":{d},\"type\":\"response\",\"request_seq\":{d},\"success\":{s},\"command\":", .{
        seq,
        request_seq,
        if (success) "true" else "false",
    });
    try ju.appendJsonString(&out, allocator, command);
    try out.appendSlice(allocator, ",\"body\":");
    try out.appendSlice(allocator, if (body_json.len > 0) body_json else "{}");
    if (err_message) |msg| {
        try out.appendSlice(allocator, ",\"message\":");
        try ju.appendJsonString(&out, allocator, msg);
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

pub fn buildEventAlloc(
    allocator: std.mem.Allocator,
    seq: u64,
    event_name: []const u8,
    body_json: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{{\"seq\":{d},\"type\":\"event\",\"event\":", .{seq});
    try ju.appendJsonString(&out, allocator, event_name);
    try out.appendSlice(allocator, ",\"body\":");
    try out.appendSlice(allocator, if (body_json.len > 0) body_json else "{}");
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}
