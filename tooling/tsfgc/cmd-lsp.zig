// SPDX-License-Identifier: MIT
//! Native `tsfgc lsp` supervisor launching `tsfg-frontend --lsp` directly over stdio
//! (zero Node.js bridge, zero 8 MiB SharedArrayBuffer cap).
const std = @import("std");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");

pub fn runLsp(allocator: std.mem.Allocator, io: std.Io, sdk: *const paths.SdkPaths) !u8 {
    const fe_exe = try sdk.resolveFrontendExeAlloc(null);
    defer allocator.free(fe_exe);

    var child = std.process.spawn(io, .{
        .argv = &.{ fe_exe, "--lsp" },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
        .create_no_window = false,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "tsfgc lsp: failed to launch '{s} --lsp': {s}\n", .{ fe_exe, @errorName(err) });
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    };

    const term = try child.wait(io);
    return switch (term) {
        .exited => |c| c,
        .signal => 2,
        .stopped => 2,
        .unknown => 2,
    };
}
