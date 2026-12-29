// SPDX-License-Identifier: MIT
//! Official Native Zig 0.17.1 Master CLI Entrypoint (`tsfgc` / `tsfgc.exe`).
//! Unifies check, build, run (in-process VM), aot, pkg, lsp, dap, watch/service, init, bench,
//! trace, inspect, and release audit with zero Node.js dependency.
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");
const compile_run = @import("cmd-compile-run.zig");
const aot_mod = @import("aot-linker.zig");
const pkg_mod = @import("pkg-manager.zig");
const lsp_mod = @import("cmd-lsp.zig");
const init_bench_trace = @import("cmd-init-bench-trace.zig");
const replay_diff = @import("cmd-replay-diff.zig");
const bindgen_mod = @import("bindgen.zig");
const cmd_test = @import("cmd-test.zig");
const audit_mod = @import("cmd-release-audit.zig");
const dap_server = @import("dap/dap-server.zig");
const watch_svc = @import("watch/hot-reload-service.zig");
const fe_mod = @import("frontend-client.zig");
const core_mod = @import("core-ir-bridge.zig");
const optimize_tbc = @import("cmd-optimize-tbc.zig");
const cmd_tpak = @import("cmd-tpak.zig");

fn runLegacyCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.LegacyOpts,
) !u8 {
    if (std.mem.eql(u8, opts.emit, "r05-run")) {
        return compile_run.runRunCommand(allocator, io, sdk, .{
            .input_file = opts.ts_file,
            .entry = opts.entry,
            .args = opts.args,
            .fuel = opts.fuel,
            .unfused = opts.unfused,
        });
    }
    if (std.mem.eql(u8, opts.emit, "aot-exe") or std.mem.eql(u8, opts.emit, "aot-dll") or std.mem.eql(u8, opts.emit, "aot-run")) {
        return aot_mod.runAotCommand(allocator, io, sdk, .{
            .ts_file = opts.ts_file,
            .entry = opts.entry,
            .args = opts.args,
            .mode = if (std.mem.eql(u8, opts.emit, "aot-dll")) "dll" else "exe",
            .profile = opts.profile,
            .out_path = opts.out_path,
            .run = std.mem.eql(u8, opts.emit, "aot-run"),
            .fuel = opts.fuel,
        });
    }
    if (std.mem.eql(u8, opts.emit, "r05-bytecode")) {
        const abs_in = try ju.resolvePathAlloc(allocator, io, opts.ts_file);
        defer allocator.free(abs_in);
        var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
        defer fe.deinit();
        fe.override_exe = opts.frontend;
        var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
        defer bridge.deinit();
        bridge.override_exe = opts.core;

        var fe_res = try fe.compile(.{
            .project_root = std.fs.path.dirname(abs_in),
            .root_file = abs_in,
            .prefer_binary_hir = true,
        });
        defer fe_res.deinit();
        if (!fe_res.ok) {
            try ju.writeStderr(io, fe_res.error_message);
            try ju.writeStderr(io, "\n");
            return 2;
        }
        var out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
            .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.RELEASE_O2,
            .bytecode_version = 3,
        });
        defer out.deinit();
        if (out.status != 0 or out.bytecode.len == 0) {
            try ju.writeStderr(io, if (out.error_utf8.len > 0) out.error_utf8 else "r05-bytecode emit failed\n");
            return 2;
        }
        if (opts.out_path) |op| {
            const abs_out = try ju.resolvePathAlloc(allocator, io, op);
            defer allocator.free(abs_out);
            try ju.writeFileBytes(io, abs_out, out.bytecode);
        } else {
            try ju.writeStdout(io, out.bytecode);
        }
        return 0;
    }
    try ju.writeStderr(io, "r05-cli-options: --ts requires --emit r05-run|r05-bytecode|aot-exe|aot-dll|aot-run\n");
    return 2;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const raw_z = try init.minimal.args.toSlice(arena);
    var arg_slices = try arena.alloc([]const u8, if (raw_z.len > 1) raw_z.len - 1 else 0);
    for (0..arg_slices.len) |i| {
        arg_slices[i] = raw_z[i + 1];
    }

    const cmd = try args_mod.parseArgs(arena, arg_slices);
    switch (cmd) {
        .version => {
            const msg = try arena.print(
                "{{\"name\":\"tsfgc\",\"version\":\"1.0.0\",\"target\":\"{s}\",\"contractSetId\":\"{s}\"}}\n",
                .{ rt.platform.TARGET_NAME, rt.r04_identity.CURRENT_CONTRACT_SET_ID },
            );
            try ju.writeStdout(io, msg);
            return;
        },
        .help => |h| {
            try ju.writeStdout(io, h.text);
            if (h.exit_code != 0) std.process.exit(h.exit_code);
            return;
        },
        .usage_error => |msg| {
            try ju.writeStderr(io, msg);
            try ju.writeStderr(io, "\n");
            std.process.exit(2);
        },
        else => {},
    }

    var sdk = try paths.SdkPaths.discover(allocator, io);
    defer sdk.deinit();

    const exit_code: u8 = switch (cmd) {
        .init => |o| try init_bench_trace.runInitCommand(allocator, io, &sdk, o),
        .check => |o| try compile_run.runCheckCommand(allocator, io, &sdk, o),
        .build => |o| try pkg_mod.runBuildCommand(allocator, io, &sdk, o),
        .run => |o| if (o.trace_perfetto != null)
            try init_bench_trace.runRunCommandWithPerfetto(allocator, io, &sdk, o)
        else
            try compile_run.runRunCommandCli(allocator, io, &sdk, o),
        .optimize_tbc => |o| try optimize_tbc.runOptimizeTbcCommand(allocator, io, o),
        .tpak_cli => |o| try cmd_tpak.runTpakCommand(allocator, io, o.subcmd, o.raw_args),
        .aot => |o| try aot_mod.runAotCommand(allocator, io, &sdk, o),
        .pkg => |o| try pkg_mod.runPkgCommand(allocator, io, &sdk, o),
        .bench => |o| try init_bench_trace.runBenchCommand(allocator, io, &sdk, o),
        .trace => |o| try init_bench_trace.runTraceCommand(allocator, io, &sdk, o),
        .replay_diff => |o| try replay_diff.runReplayDiffCommand(allocator, io, o),
        .inspect => |f| try compile_run.runInspectCommand(allocator, io, f),
        .lsp => try lsp_mod.runLsp(allocator, io, &sdk),
        .dap => try dap_server.runDapStdioServer(allocator, io, &sdk),
        .service => |o| try watch_svc.runWatchServiceCommand(allocator, io, &sdk, o),
        .bindgen => |o| try bindgen_mod.runBindgenCommand(allocator, io, o),
        .@"test" => |o| try cmd_test.runTestCommand(allocator, io, &sdk, o),
        .audit => |o| try audit_mod.runAuditCommand(allocator, io, &sdk, o),
        .legacy => |o| try runLegacyCommand(allocator, io, &sdk, o),
        .version, .help, .usage_error => unreachable,
    };

    if (exit_code != 0) std.process.exit(exit_code);
}
