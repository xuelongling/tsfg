// SPDX-License-Identifier: MIT
// Unified Zig 0.16 build graph for the native `tsfgc` Master CLI (`tooling/tsfgc/`).
// Isolation invariant: `tooling/tsfgc` imports `../../runtime/` modules one-way and may
// load/link `tsfg_core_ir`, while `runtime/build.zig` targets NEVER depend on `tooling/tsfgc`
// or `tsfg_core_ir`.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{
            .cpu_arch = .x86_64,
            .os_tag = .windows,
            .abi = .msvc,
            .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
        },
    });
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseSafe,
    });
    const flat = b.option(
        bool,
        "flat",
        "Install tsfgc directly into the prefix root without bin/ subdirectory",
    ) orelse false;
    const core_ir_lib_dir = b.option(
        []const u8,
        "core-ir-lib-dir",
        "Optional directory containing tsfg_core_ir import/shared library for direct link",
    );

    const is_linux = target.result.os.tag == .linux;
    const link_libc: ?bool = if (is_linux or core_ir_lib_dir != null) true else null;

    const build_opts = b.addOptions();
    build_opts.addOption(bool, "direct_link_core_ir", core_ir_lib_dir != null);
    const build_opts_mod = build_opts.createModule();

    const runtime_mod = b.createModule(.{
        .root_source_file = b.path("../../runtime/tsfg-runtime.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
    });

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
    });
    cli_mod.addImport("tsfg_runtime", runtime_mod);
    cli_mod.addImport("build_options", build_opts_mod);

    if (core_ir_lib_dir) |lib_dir| {
        cli_mod.addLibraryPath(.{ .cwd_relative = lib_dir });
        cli_mod.addIncludePath(b.path("../../include"));
        cli_mod.linkSystemLibrary("tsfg_core_ir", .{});
    }

    const exe = b.addExecutable(.{
        .name = "tsfgc",
        .root_module = cli_mod,
    });
    exe.lto = .none;

    if (flat) {
        b.getInstallStep().dependOn(&b.addInstallArtifact(exe, .{
            .dest_dir = .{ .override = .prefix },
            .pdb_dir = .disabled,
        }).step);
    } else {
        b.installArtifact(exe);
    }

    // Unit & integration test suite (`zig build test`)
    const test_step = b.step("test", "Run all tsfgc Master CLI Zig unit and integration tests");
    const host_target = b.graph.host;
    const host_is_linux = host_target.result.os.tag == .linux;
    const host_link_libc: ?bool = if (host_is_linux) true else null;

    const test_opts = b.addOptions();
    test_opts.addOption(bool, "direct_link_core_ir", false);
    const test_opts_mod = test_opts.createModule();

    const test_runtime_mod = b.createModule(.{
        .root_source_file = b.path("../../runtime/tsfg-runtime.zig"),
        .target = host_target,
        .optimize = .Debug,
        .link_libc = host_link_libc,
    });

    const test_mod = b.createModule(.{
        .root_source_file = b.path("tests.zig"),
        .target = host_target,
        .optimize = .Debug,
        .link_libc = host_link_libc,
    });
    test_mod.addImport("tsfg_runtime", test_runtime_mod);
    test_mod.addImport("build_options", test_opts_mod);

    const host_is_posix = host_target.result.os.tag != .windows;
    const unit_tests = b.addTest(.{
        .name = "test-tsfgc",
        .root_module = test_mod,
        .use_llvm = if (host_is_posix and host_target.result.cpu.arch == .x86_64) true else null,
    });
    const run_tests = b.addRunArtifact(unit_tests);
    test_step.dependOn(&run_tests.step);
}
